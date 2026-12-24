#import "remote_image.h"

#include "../../launcher/disc.h"
#include "../log.h"

#include <algorithm>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstring>
#include <map>
#include <memory>
#include <mutex>
#include <thread>
#include <vector>

#include <fcntl.h>
#include <unistd.h>

// The installer reads each file front to back in 8 MB pieces, so the reader
// fetches 16 MB blocks and keeps the next seven coming while one is used:
// eight requests in flight, since a free file host is slow per connection
// (2.8 MB/s with three), about 190 MB of memory at most while installing.
namespace
{
    constexpr uint64_t kBlock = 16ull << 20;
    constexpr int kReadAhead = 7;
    constexpr size_t kKeepBlocks = 4;
    constexpr int kAttempts = 6;

    struct Target
    {
        NSURL* url = nil;
        NSDictionary<NSString*, NSString*>* headers = nil;
        uint64_t size = 0;
    };

    std::mutex g_targetsLock;
    std::map<std::string, Target> g_targets;
    int g_nextTarget = 1;

    NSURLSession* Session()
    {
        static NSURLSession* session = [] {
            NSURLSessionConfiguration* config = NSURLSessionConfiguration.ephemeralSessionConfiguration;
            config.timeoutIntervalForRequest = 60;
            config.timeoutIntervalForResource = 600;
            config.HTTPMaximumConnectionsPerHost = 8;
            config.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
            config.URLCache = nil;
            return [NSURLSession sessionWithConfiguration:config];
        }();
        return session;
    }

    NSMutableURLRequest* RangeRequest(NSURL* url, NSDictionary<NSString*, NSString*>* headers,
                                      uint64_t from, uint64_t to)
    {
        NSMutableURLRequest* request = [NSMutableURLRequest requestWithURL:url];
        for (NSString* key in headers) [request setValue:headers[key] forHTTPHeaderField:key];
        [request setValue:[NSString stringWithFormat:@"bytes=%llu-%llu", from, to] forHTTPHeaderField:@"Range"];
        // A compressed answer would not be the bytes asked for.
        [request setValue:@"identity" forHTTPHeaderField:@"Accept-Encoding"];
        // The one-byte probe should answer fast; a host that sits on it is
        // better left for the single-stream path than waited on for a minute.
        if (from == 0 && to == 0) request.timeoutInterval = 15;
        return request;
    }

    // "bytes 0-0/9345646592" -> 9345646592, or 0.
    uint64_t TotalFromContentRange(NSString* value)
    {
        NSRange slash = [value rangeOfString:@"/" options:NSBackwardsSearch];
        if (slash.location == NSNotFound) return 0;
        NSString* total = [value substringFromIndex:slash.location + 1];
        return strtoull(total.UTF8String, nullptr, 10);
    }

    // One range, synchronously, with its status checked. False with `why`.
    bool Fetch(NSURL* url, NSDictionary<NSString*, NSString*>* headers, uint64_t from, uint64_t to,
               std::vector<uint8_t>& out, uint64_t* total, std::string& why,
               void (^onTask)(NSURLSessionDataTask* task, bool running) = nil)
    {
        __block NSData* body = nil;
        __block NSHTTPURLResponse* response = nil;
        __block NSError* failure = nil;
        dispatch_semaphore_t done = dispatch_semaphore_create(0);
        NSURLSessionDataTask* task = [Session() dataTaskWithRequest:RangeRequest(url, headers, from, to)
            completionHandler:^(NSData* data, NSURLResponse* answer, NSError* error) {
                body = data;
                response = [answer isKindOfClass:NSHTTPURLResponse.class] ? (NSHTTPURLResponse*)answer : nil;
                failure = error;
                dispatch_semaphore_signal(done);
            }];
        if (onTask) onTask(task, true);
        [task resume];
        dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
        if (onTask) onTask(task, false);
        if (failure) { why = failure.localizedDescription.UTF8String ?: "network error"; return false; }
        if (!response) { why = "no HTTP answer"; return false; }
        if (response.statusCode != 206)
        {
            why = "HTTP " + std::to_string(response.statusCode) +
                  (response.statusCode == 200 ? " (the server ignores ranges)" : "");
            return false;
        }
        const uint64_t want = to - from + 1;
        if (body.length != want)
        {
            why = "got " + std::to_string(body.length) + " of " + std::to_string(want) + " bytes";
            return false;
        }
        if (total)
        {
            NSString* range = response.allHeaderFields[@"Content-Range"];
            *total = range ? TotalFromContentRange(range) : 0;
        }
        out.assign(static_cast<const uint8_t*>(body.bytes), static_cast<const uint8_t*>(body.bytes) + body.length);
        return true;
    }

    class HttpAccess final : public install::RandomAccess
    {
    public:
        explicit HttpAccess(const Target& target) : target_(target) {}

        ~HttpAccess() override
        {
            std::unique_lock lock(lock_);
            closing_ = true;
            // Fetches in flight hold a pointer to this; wait them out.
            changed_.wait(lock, [this] { return inFlight_ == 0; });
        }

        uint64_t Size() const override { return target_.size; }
        bool Remote() const override { return true; }

        bool ReadAt(uint64_t at, void* out, size_t size) override
        {
            if (at > target_.size || size > target_.size - at) return false;
            auto* to = static_cast<uint8_t*>(out);
            while (size)
            {
                const uint64_t index = at / kBlock;
                std::shared_ptr<const std::vector<uint8_t>> block = Block(index);
                if (!block) return false;
                const uint64_t inBlock = at - index * kBlock;
                const size_t take = size_t(std::min<uint64_t>(size, block->size() - inBlock));
                std::memcpy(to, block->data() + inBlock, take);
                to += take; at += take; size -= take;
            }
            return true;
        }

    private:
        struct Slot
        {
            std::shared_ptr<const std::vector<uint8_t>> data;
            bool fetching = false;
            bool failed = false;
            uint64_t used = 0;
        };

        uint64_t Blocks() const { return (target_.size + kBlock - 1) / kBlock; }

        std::shared_ptr<const std::vector<uint8_t>> Block(uint64_t index)
        {
            std::unique_lock lock(lock_);
            for (int ahead = 0; ahead <= kReadAhead; ++ahead)
                if (index + ahead < Blocks()) StartLocked(index + ahead);
            Slot& slot = slots_[index];
            changed_.wait(lock, [&] { return !slot.fetching; });
            if (!slot.data)
            {
                // A block that failed all its attempts in the background gets
                // one more round here before the installer is told.
                slot.failed = false;
                StartLocked(index);
                changed_.wait(lock, [&] { return !slot.fetching; });
                if (!slot.data) return nullptr;
            }
            slot.used = ++clock_;
            auto data = slot.data;
            DropOldLocked(index);
            return data;
        }

        void StartLocked(uint64_t index)
        {
            Slot& slot = slots_[index];
            if (slot.data || slot.fetching || slot.failed || closing_) return;
            slot.fetching = true;
            ++inFlight_;
            const uint64_t from = index * kBlock;
            const uint64_t to = std::min(target_.size, from + kBlock) - 1;
            std::thread([this, index, from, to] {
                std::vector<uint8_t> bytes;
                std::string why;
                bool ok = false;
                for (int attempt = 0; attempt < kAttempts && !ok; ++attempt)
                {
                    if (attempt)
                    {
                        LOGW("remote: block %llu, attempt %d failed: %s", (unsigned long long)index, attempt,
                             why.c_str());
                        std::this_thread::sleep_for(std::chrono::seconds(1 << std::min(attempt, 4)));
                    }
                    @autoreleasepool { ok = Fetch(target_.url, target_.headers, from, to, bytes, nullptr, why); }
                }
                if (!ok)
                    LOGW("remote: block %llu gave up: %s", (unsigned long long)index, why.c_str());
                std::lock_guard lock(lock_);
                Slot& slot = slots_[index];
                slot.fetching = false;
                if (ok)
                {
                    slot.data = std::make_shared<const std::vector<uint8_t>>(std::move(bytes));
                    // Every 32 blocks (512 MB), the speed over them, for the log.
                    const auto now = std::chrono::steady_clock::now();
                    if (fetched_++ % 32 == 0)
                    {
                        if (fetched_ > 1)
                            LOGI("remote: %.1f MB/s over the last 512 MB, %d requests in flight",
                                 512.0 / std::chrono::duration<double>(now - since_).count(), inFlight_);
                        since_ = now;
                    }
                }
                else slot.failed = true;
                --inFlight_;
                changed_.notify_all();
            }).detach();
        }

        // Keeps the newest few blocks and the ones still on their way.
        void DropOldLocked(uint64_t current)
        {
            size_t held = 0;
            for (const auto& [index, slot] : slots_) if (slot.data) ++held;
            while (held > kKeepBlocks)
            {
                auto oldest = slots_.end();
                for (auto it = slots_.begin(); it != slots_.end(); ++it)
                    if (it->second.data && it->first != current && it->first <= current &&
                        (oldest == slots_.end() || it->second.used < oldest->second.used))
                        oldest = it;
                if (oldest == slots_.end()) break;
                slots_.erase(oldest);
                --held;
            }
        }

        Target target_;
        std::mutex lock_;
        std::condition_variable changed_;
        std::map<uint64_t, Slot> slots_;
        uint64_t clock_ = 0;
        uint64_t fetched_ = 0;
        std::chrono::steady_clock::time_point since_ = std::chrono::steady_clock::now();
        int inFlight_ = 0;
        bool closing_ = false;
    };

    std::unique_ptr<install::RandomAccess> Open(const std::string& name, std::string& error)
    {
        Target target;
        {
            std::lock_guard lock(g_targetsLock);
            auto it = g_targets.find(name);
            if (it == g_targets.end()) { error = "the download link is no longer known; open it again"; return nullptr; }
            target = it->second;
        }
        LOGI("remote: reading %s%s in ranges, %.2f GB", target.url.host.UTF8String ?: "?",
             target.url.path.UTF8String ?: "", double(target.size) / 1e9);
        return std::make_unique<HttpAccess>(target);
    }
}

bool ios::remote::Probe(NSURL* url, NSDictionary<NSString*, NSString*>* headers, uint64_t& size, std::string& why)
{
    std::vector<uint8_t> first;
    uint64_t total = 0;
    @autoreleasepool
    {
        if (!Fetch(url, headers, 0, 0, first, &total, why)) return false;
    }
    if (total == 0) { why = "no total size in Content-Range"; return false; }
    size = total;
    return true;
}

std::string ios::remote::Register(NSURL* url, NSDictionary<NSString*, NSString*>* headers, uint64_t size)
{
    std::lock_guard lock(g_targetsLock);
    const std::string name = "remote:" + std::to_string(g_nextTarget++);
    g_targets[name] = Target{ url, [headers copy] ?: @{}, size };
    return name;
}

std::unique_ptr<install::RandomAccess> ios::remote::Reader(NSURL* url, NSDictionary<NSString*, NSString*>* headers,
                                                          uint64_t size)
{
    return std::make_unique<HttpAccess>(Target{ url, [headers copy] ?: @{}, size });
}

void ios::remote::Install()
{
    install::SetRemoteOpener(&Open);
}

bool ios::remote::DownloadToFile(NSURL* url, NSDictionary<NSString*, NSString*>* headers,
                                 NSString* destPath, std::atomic<bool>* cancel,
                                 void (^progress)(uint64_t received, uint64_t total),
                                 std::string& why)
{
    // Only https, and only a server that answers range requests with a total
    // size (Probe does a bytes=0-0 fetch). When either is not true, return
    // false so the caller falls back to a plain single-stream download.
    if (![url.scheme.lowercaseString isEqualToString:@"https"]) { why = "not https"; return false; }
    uint64_t size = 0;
    // The first contact is where a phone's network fails most (a pooled connection gone
    // dead while the app slept, a slow DNS answer), so it gets three tries, each on a new
    // connection. An HTTP answer is final: asking again only gets the same one.
    for (int attempt = 1; !Probe(url, headers, size, why); ++attempt)
    {
        LOGI("patch-download: probe %d failed: %s", attempt, why.c_str());
        if (attempt == 3 || why.rfind("HTTP ", 0) == 0 || (cancel && cancel->load())) return false;
        dispatch_semaphore_t flushed = dispatch_semaphore_create(0);
        [Session() flushWithCompletionHandler:^{ dispatch_semaphore_signal(flushed); }];
        dispatch_semaphore_wait(flushed, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC));
        [NSThread sleepForTimeInterval:1.0];
        if (cancel && cancel->load()) return false;
    }
    if (size == 0) { why = "empty file"; return false; }
    LOGI("patch-download: %s, %.1f MB, ranges ok", url.host.UTF8String ?: "?", double(size) / 1048576.0);
    if (progress) progress(0, size);

    const char* path = destPath.fileSystemRepresentation;
    int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (fd < 0) { why = "cannot create the download file"; return false; }
    if (ftruncate(fd, off_t(size)) != 0) { close(fd); unlink(path); why = "cannot reserve space"; return false; }

    // 4 MB pieces (not the installer's 16 MB): the screen only moves when bytes
    // are counted, and a slow host took minutes to finish a first 16 MB piece.
    constexpr uint64_t kPiece = 4ull << 20;
    const uint64_t blocks = (size + kPiece - 1) / kPiece;
    std::atomic<uint64_t> next{ 0 };
    std::atomic<uint64_t> received{ 0 };
    std::atomic<bool> failed{ false };
    std::string failWhy;
    std::mutex failLock;
    // Blocks cannot capture a std::atomic/std::mutex by value, so capture
    // pointers; these locals outlive the workers (we wait on the group below).
    std::atomic<uint64_t>* nextP = &next;
    std::atomic<uint64_t>* recvP = &received;
    std::atomic<bool>* failedP = &failed;
    std::string* whyP = &failWhy;
    std::mutex* lockP = &failLock;
    // The requests in flight, so the loop below can count their bytes as they
    // arrive (live progress) and cancel them at once on cancel or a stall.
    NSMutableSet<NSURLSessionDataTask*>* live = [NSMutableSet set];
    void (^track)(NSURLSessionDataTask*, bool) = ^(NSURLSessionDataTask* task, bool running) {
        @synchronized(live) { if (running) [live addObject:task]; else [live removeObject:task]; }
    };

    // Eight connections: a free file host throttles hard per connection, so
    // parallel ranges are what saturates the link (same reason as the installer).
    // Four on other hosts: Pixeldrain answered 403 once a fifth range was open.
    // GitHub release assets (the patch store's own files) take all eight.
    NSString* host = url.host.lowercaseString ?: @"";
    const int kWorkers = ([host isEqualToString:@"github.com"] || [host hasSuffix:@".githubusercontent.com"]) ? 8 : 4;
    dispatch_group_t group = dispatch_group_create();
    dispatch_queue_t q = dispatch_get_global_queue(QOS_CLASS_UTILITY, 0);
    for (int w = 0; w < kWorkers; w++)
    {
        dispatch_group_async(group, q, ^{
            for (;;)
            {
                if (failedP->load() || (cancel && cancel->load())) return;
                const uint64_t idx = nextP->fetch_add(1);
                if (idx >= blocks) return;
                const uint64_t from = idx * kPiece;
                const uint64_t to = std::min(size, from + kPiece) - 1;
                std::vector<uint8_t> buf;
                std::string w2;
                bool ok = false;
                for (int attempt = 0; attempt < kAttempts && !ok; attempt++)
                {
                    if (failedP->load() || (cancel && cancel->load())) return;
                    @autoreleasepool { ok = Fetch(url, headers, from, to, buf, nullptr, w2, track); }
                    // Refused (403/429): retrying only gets refused again; stop so
                    // the caller switches to one stream at once.
                    if (!ok && (w2.rfind("HTTP 403", 0) == 0 || w2.rfind("HTTP 429", 0) == 0))
                    {
                        LOGW("patch-download: piece %llu refused: %s", (unsigned long long)idx, w2.c_str());
                        { std::lock_guard<std::mutex> g(*lockP); *whyP = w2; }
                        failedP->store(true);
                        return;
                    }
                    if (!ok)
                    {
                        LOGW("patch-download: piece %llu attempt %d: %s", (unsigned long long)idx, attempt + 1, w2.c_str());
                        [NSThread sleepForTimeInterval:0.5 * (attempt + 1)];
                    }
                }
                if (!ok)
                {
                    { std::lock_guard<std::mutex> g(*lockP); *whyP = w2; }
                    failedP->store(true);
                    return;
                }
                if (pwrite(fd, buf.data(), buf.size(), off_t(from)) != ssize_t(buf.size()))
                {
                    { std::lock_guard<std::mutex> g(*lockP); *whyP = "could not write the download"; }
                    failedP->store(true);
                    return;
                }
                recvP->fetch_add(buf.size());
            }
        });
    }

    // Watch: every half second report finished pieces plus the bytes already in
    // on the pieces still coming; cancel everything on cancel, and give up
    // (so the caller falls back to one stream) if nothing arrives for 30 s.
    auto cancelLive = [&] {
        @synchronized(live) { for (NSURLSessionDataTask* t in live) [t cancel]; }
    };
    uint64_t shown = 0, lastSeen = 0;
    auto lastMove = std::chrono::steady_clock::now();
    while (dispatch_group_wait(group, dispatch_time(DISPATCH_TIME_NOW, 500 * NSEC_PER_MSEC)) != 0)
    {
        if (cancel && cancel->load()) { cancelLive(); continue; }
        if (failed.load()) { cancelLive(); continue; }
        uint64_t inFlight = 0;
        @synchronized(live) { for (NSURLSessionDataTask* t in live) inFlight += uint64_t(std::max<int64_t>(0, t.countOfBytesReceived)); }
        const uint64_t now = std::min(size, received.load() + inFlight);
        if (now > shown) { shown = now; if (progress) progress(shown, size); }
        if (now != lastSeen) { lastSeen = now; lastMove = std::chrono::steady_clock::now(); }
        else if (std::chrono::steady_clock::now() - lastMove > std::chrono::seconds(30))
        {
            { std::lock_guard<std::mutex> g(failLock); if (failWhy.empty()) failWhy = "no data for 30 s"; }
            failed.store(true);
            cancelLive();
        }
    }
    close(fd);
    if (progress && !failed.load() && !(cancel && cancel->load())) progress(size, size);

    if (cancel && cancel->load()) { unlink(path); why = "cancelled"; return false; }
    if (failed.load())
    {
        unlink(path);
        std::lock_guard<std::mutex> g(failLock);
        why = failWhy;
        LOGW("patch-download: gave up: %s", why.c_str());
        return false;
    }
    LOGI("patch-download: done, %.1f MB", double(size) / 1048576.0);
    return true;
}
