#import "download.h"
#import "lang.h"
#include "network_safety.h"
#if defined(PES17_IOS_LIVE_ACTIVITY)
#import "PESLiveActivity-Swift.h"
#endif

// Keep the download manager independent of the optional WidgetKit extension.
// The normal IPA uses system notifications and in-app progress only.
static inline void PESStartDownloadLiveActivity(NSString *name) {
#if defined(PES17_IOS_LIVE_ACTIVITY)
    [PESLiveActivityManager startWithFileName:name received:0 expected:0 paused:NO];
#endif
}
static inline void PESUpdateDownloadLiveActivity(NSString *name, int64_t received, int64_t expected, BOOL paused) {
#if defined(PES17_IOS_LIVE_ACTIVITY)
    [PESLiveActivityManager updateWithFileName:name received:received expected:expected paused:paused];
#endif
}
static inline void PESEndDownloadLiveActivity(NSString *name, BOOL success) {
#if defined(PES17_IOS_LIVE_ACTIVITY)
    [PESLiveActivityManager endWithFileName:name success:success];
#endif
}

#import <UserNotifications/UserNotifications.h>

// Like Safari: progress lives in the app, and the system only says when a
// download has finished or failed. Local notifications need no extension or
// entitlement, so the IPA still installs with every sideloading tool. iOS does
// not show them while the app is in front, where the launcher's own progress is.
static NSString * const PESDownloadNotificationIdentifier = @"pes2018-game-download-result";

static void PESRequestDownloadNotifications() {
    [UNUserNotificationCenter.currentNotificationCenter
        requestAuthorizationWithOptions:(UNAuthorizationOptionAlert | UNAuthorizationOptionSound)
                      completionHandler:^(BOOL granted, NSError *error) { (void)granted; (void)error; }];
}

static void PESPostDownloadResultNotification(BOOL success, NSError *error) {
    UNMutableNotificationContent *content = [UNMutableNotificationContent new];
    if (success) {
        content.title = PESTr(@"ดาวน์โหลด PES 2018 เสร็จแล้ว");
        content.body = PESTr(@"แตะเพื่อเปิดแอปและติดตั้งเกม");
    } else {
        content.title = PESTr(@"ดาวน์โหลด PES 2018 ไม่สำเร็จ");
        content.body = error.localizedDescription.length ? error.localizedDescription
                                                         : PESTr(@"เปิดแอปเพื่อลองดาวน์โหลดอีกครั้ง");
    }
    content.sound = UNNotificationSound.defaultSound;
    UNNotificationRequest *request = [UNNotificationRequest requestWithIdentifier:PESDownloadNotificationIdentifier
                                                                          content:content trigger:nil];
    [UNUserNotificationCenter.currentNotificationCenter addNotificationRequest:request withCompletionHandler:nil];
}

#include "../log.h"
#include <sys/stat.h>
#include <arpa/inet.h>
#include <netdb.h>
#include <algorithm>
#include <cstdio>
#include <fstream>

// Host and path only: query strings can carry download tokens.
static const char *PESLogURL(NSURL *url) {
    return [NSString stringWithFormat:@"%@%@", url.host ?: @"?", url.path ?: @""].UTF8String ?: "?";
}

// Free space as iOS counts it for something the user asked for: Settings'
// "available" figure, which includes purgeable space iOS frees on demand.
// NSFileSystemFreeSize leaves that out and on a full-ish phone can read
// several GB lower, which stopped multi-GB downloads that would have fit.
static unsigned long long PESAvailableBytes(NSError **error) {
    NSURL *documents = [NSFileManager.defaultManager URLsForDirectory:NSDocumentDirectory
                                                            inDomains:NSUserDomainMask].firstObject;
    NSNumber *important = nil;
    if (documents) [documents getResourceValue:&important forKey:NSURLVolumeAvailableCapacityForImportantUsageKey error:nil];
    NSString *cachePath = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject;
    NSDictionary *attrs = [NSFileManager.defaultManager attributesOfFileSystemForPath:cachePath error:error];
    const unsigned long long plain = [attrs[NSFileSystemFreeSize] unsignedLongLongValue];
    const unsigned long long best = MAX(plain, important.unsignedLongLongValue);
    if (best > 0 && error) *error = nil;
    return best;
}

static NSString * const PESDownloadErrorDomain = @"com.jpc.pes2018.download";
NSNotificationName const PESDownloadStateDidChangeNotification = @"PESDownloadStateDidChangeNotification";
static constexpr uint64_t kMaximumDownloadBytes = 20ull * 1024ull * 1024ull * 1024ull;

static NSString * const PESDownloadIdentifierDefaultsKey = @"PES2018ActiveDownloadIdentifier";
static NSString * const PESLegacyDownloadTaskTag = @"pes2018-game-download";
static NSString *PESDownloadTaskTag(NSString *identifier) {
    return identifier.length ? [@"pes2018-game-download:" stringByAppendingString:identifier] : PESLegacyDownloadTaskTag;
}
static NSString *PESRedirectCountKey(NSString *identifier) {
    return [@"PES2018RedirectCount_" stringByAppendingString:identifier ?: @""];
}
static NSString *PESRedirectURLsKey(NSString *identifier) {
    return [@"PES2018RedirectURLs_" stringByAppendingString:identifier ?: @""];
}
static constexpr NSUInteger kMaximumLandingPageRedirects = 5;

// Compare complete origins before forwarding credentials across redirects.
// Host-only comparison would also forward cookies to a different port.
static NSString *PESOriginKey(NSURL *url) {
    NSString *scheme = url.scheme.lowercaseString ?: @"";
    NSString *host = url.host.lowercaseString ?: @"";
    if (!scheme.length || !host.length) return @"";
    NSInteger port = url.port.integerValue;
    if (port <= 0) port = [scheme isEqualToString:@"https"] ? 443 :
                          ([scheme isEqualToString:@"http"] ? 80 : -1);
    if (port < 0) return @"";
    return [NSString stringWithFormat:@"%@://%@:%ld", scheme, host, (long)port];
}

// Keep resume data out of NSTemporaryDirectory, which iOS may purge while suspended.
static NSURL *PESResumeDataURL(void) {
    NSURL *support = [NSFileManager.defaultManager URLsForDirectory:NSApplicationSupportDirectory
                                                          inDomains:NSUserDomainMask].firstObject;
    NSURL *directory = [support URLByAppendingPathComponent:@"PES2018" isDirectory:YES];
    [NSFileManager.defaultManager createDirectoryAtURL:directory
                           withIntermediateDirectories:YES attributes:nil error:nil];
    return [directory URLByAppendingPathComponent:@"download.resume"];
}

@interface PESDownloadManager () <NSURLSessionDownloadDelegate, NSURLSessionTaskDelegate>
@property(nonatomic, strong) NSURLSession *session;
@property(nonatomic, strong) NSURLSessionDownloadTask *task;
@property(nonatomic, copy) PESDownloadProgress progressBlock;
@property(nonatomic, copy) PESDownloadCompletion completionBlock;
@property(nonatomic, strong) NSURL *destination;
@property(nonatomic, readwrite, getter=isPaused) BOOL paused;
@property(nonatomic) CFAbsoluteTime lastSampleTime;
@property(nonatomic) int64_t lastSampleBytes;
@property(nonatomic) NSUInteger generation;
@property(nonatomic, readwrite, getter=isRunning) BOOL running;
@property(nonatomic, copy) void (^backgroundEventsCompletion)(void);
@property(nonatomic) BOOL backgroundEventsFinished;
@property(nonatomic, strong) NSMutableSet<NSNumber *> *ignoredTaskIdentifiers;
@property(nonatomic, copy) NSString *downloadIdentifier;
@property(nonatomic) NSUInteger redirectCount;
@property(nonatomic, strong) NSMutableSet<NSString *> *visitedRedirectURLs;
@property(nonatomic, copy) NSDictionary<NSString *, NSString *> *requestHeaders;
@property(nonatomic, copy) NSString *initialRequestHost;
// One-shot: when YES, skip the XDVDFS image check for this download (patch
// archives are not Xbox ISOs). Reset to NO at the start of every download.
@property(nonatomic) BOOL skipImageValidation;
@property(nonatomic) BOOL receivedAny;   // any byte since this download started (stall watchdog)
@end

@implementation PESDownloadManager

+ (instancetype)sharedManager {
    static PESDownloadManager *manager;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ manager = [PESDownloadManager new]; });
    return manager;
}

- (instancetype)init {
    self = [super init];
    if (!self) return nil;
    self.ignoredTaskIdentifiers = [NSMutableSet set];
    self.downloadIdentifier = [NSUserDefaults.standardUserDefaults stringForKey:PESDownloadIdentifierDefaultsKey];
    self.redirectCount = [[NSUserDefaults.standardUserDefaults objectForKey:PESRedirectCountKey(self.downloadIdentifier)] unsignedIntegerValue];
    self.visitedRedirectURLs = [NSMutableSet setWithArray:[NSUserDefaults.standardUserDefaults stringArrayForKey:PESRedirectURLsKey(self.downloadIdentifier)] ?: @[]];
    // No system notifications or permission prompts; background URLSession handles transfer continuity.
    [self createBackgroundSession];
    return self;
}

- (void)createBackgroundSession {
    if (self.session) return;
    NSURLSessionConfiguration *configuration =
        [NSURLSessionConfiguration backgroundSessionConfigurationWithIdentifier:@"com.jpc.pes2018.game-download"];
    configuration.sessionSendsLaunchEvents = YES;
    configuration.discretionary = NO;
    configuration.waitsForConnectivity = YES;
    configuration.allowsCellularAccess = YES;
    configuration.timeoutIntervalForRequest = 60;
    configuration.timeoutIntervalForResource = 24 * 60 * 60;
    // Tune the session for high-throughput transfers without changing the
    // single-task background download state machine. This is a connection
    // ceiling, not HTTP Range segmentation: URLSession may still use one
    // connection for a single download task, depending on the origin server.
    // Keep background pause/resume and relaunch recovery intact until a
    // separately validated multi-range coordinator is available.
    configuration.HTTPMaximumConnectionsPerHost = 8;
    NSOperationQueue *delegateQueue = [NSOperationQueue new];
    delegateQueue.name = @"com.pes2018.download.delegate";
    delegateQueue.maxConcurrentOperationCount = 1;
    // Handle progress and redirect callbacks promptly without doing file work
    // on this queue.
    delegateQueue.qualityOfService = NSQualityOfServiceUserInitiated;
    self.session = [NSURLSession sessionWithConfiguration:configuration delegate:self delegateQueue:delegateQueue];
    __weak PESDownloadManager *weakSelf = self;
    [self.session getTasksWithCompletionHandler:^(NSArray<NSURLSessionDataTask *> *dataTasks,
                                                  NSArray<NSURLSessionUploadTask *> *uploadTasks,
                                                  NSArray<NSURLSessionDownloadTask *> *downloadTasks) {
        dispatch_async(dispatch_get_main_queue(), ^{
            PESDownloadManager *strongSelf = weakSelf;
            if (!strongSelf || strongSelf.task || downloadTasks.count == 0) return;
            // Adopt only the task created by this launcher. The background
            // session has a dedicated identifier, but filtering the marker also
            // prevents stale/foreign tasks from controlling the UI.
            NSString *identifier = strongSelf.downloadIdentifier;
            NSURLSessionDownloadTask *restored = nil;
            NSMutableArray<NSURLSessionDownloadTask *> *duplicates = [NSMutableArray array];
            for (NSURLSessionDownloadTask *candidate in downloadTasks) {
                BOOL matches = identifier.length
                    ? [candidate.taskDescription isEqualToString:PESDownloadTaskTag(identifier)]
                    : [candidate.taskDescription isEqualToString:PESLegacyDownloadTaskTag];
                if (!matches) continue;
                if (!restored) restored = candidate;
                else [duplicates addObject:candidate];
            }
            if (!restored) return;
            // Migrate one legacy task; never adopt an ambiguous set.
            if (!identifier.length) {
                if (duplicates.count) {
                    // Multiple legacy tasks cannot be distinguished safely.
                    // Cancel every matching task rather than leave one orphaned.
                    [restored cancel];
                    for (NSURLSessionDownloadTask *duplicate in duplicates) [duplicate cancel];
                    return;
                }
                identifier = NSUUID.UUID.UUIDString;
                strongSelf.downloadIdentifier = identifier;
                [NSUserDefaults.standardUserDefaults setObject:identifier forKey:PESDownloadIdentifierDefaultsKey];
                restored.taskDescription = PESDownloadTaskTag(identifier);
            }
            for (NSURLSessionDownloadTask *duplicate in duplicates) [duplicate cancel];
            strongSelf.task = restored;
            strongSelf.running = restored.state == NSURLSessionTaskStateRunning;
            strongSelf.paused = restored.state == NSURLSessionTaskStateSuspended;
            int64_t received = restored.countOfBytesReceived;
            int64_t expected = restored.countOfBytesExpectedToReceive;
            [NSNotificationCenter.defaultCenter postNotificationName:PESDownloadStateDidChangeNotification
                object:strongSelf userInfo:@{@"restored": @YES,
                                             @"running": @(strongSelf.running),
                                             @"paused": @(strongSelf.paused),
                                             @"received": @(received),
                                             @"expected": @(expected)}];
        });
    }];
}

- (void)setBackgroundEventsCompletionHandler:(void (^)(void))completion {
    if (!completion) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        // Be defensive about callback ordering: if the session has already
        // drained its queued events, the app-delegate completion must still run.
        if (self.backgroundEventsFinished) {
            self.backgroundEventsFinished = NO;
            completion();
        } else {
            self.backgroundEventsCompletion = [completion copy];
        }
    });
}

- (void)URLSessionDidFinishEventsForBackgroundURLSession:(NSURLSession *)session {
    dispatch_async(dispatch_get_main_queue(), ^{
        void (^completion)(void) = self.backgroundEventsCompletion;
        self.backgroundEventsCompletion = nil;
        self.backgroundEventsFinished = YES;
        if (completion) {
            self.backgroundEventsFinished = NO;
            completion();
        }
    });
}

- (void)ignoreDownloadTask:(NSURLSessionTask *)task {
    if (!task) return;
    @synchronized (self) {
        [self.ignoredTaskIdentifiers addObject:@(task.taskIdentifier)];
    }
}

- (BOOL)isCurrentDownloadTask:(NSURLSessionTask *)candidate {
    if (!candidate) return NO;
    @synchronized (self) {
        if ([self.ignoredTaskIdentifiers containsObject:@(candidate.taskIdentifier)]) return NO;
    }
    // The task may already have been adopted by getTasksWithCompletionHandler.
    // Accept that exact object even if iOS did not retain taskDescription.
    if (self.task == candidate) return YES;
    // If a delegate callback beats task enumeration after relaunch, only adopt
    // our explicitly tagged task; never mistake another session task for PES.
    NSString *expectedTag = PESDownloadTaskTag(self.downloadIdentifier);
    if (!self.task && [candidate.taskDescription isEqualToString:expectedTag]) {
        self.task = (NSURLSessionDownloadTask *)candidate;
        return YES;
    }
    return NO;
}

- (NSError *)error:(NSInteger)code text:(NSString *)text {
    return [NSError errorWithDomain:PESDownloadErrorDomain code:code
                            userInfo:@{NSLocalizedDescriptionKey:text}];
}

- (BOOL)isSafeHTTPSURL:(NSURL *)url {
    if (![[url.scheme lowercaseString] isEqualToString:@"https"] || !url.host.length) return NO;
    NSString *host = url.host.lowercaseString;
    if ([host isEqualToString:@"localhost"] || [host hasSuffix:@".localhost"] ||
        [host hasSuffix:@".local"]) return NO;
    // GitHub, where the patch store's files live, is trusted by name: VPN and
    // ad-blocking apps answer its DNS with "fake" private addresses
    // (198.18.x.x and the like) and route the traffic themselves, which the
    // address check below would refuse.
    if ([host isEqualToString:@"github.com"] || [host hasSuffix:@".github.com"] ||
        [host hasSuffix:@".githubusercontent.com"]) return YES;

    // Apply one shared policy to literal addresses and every DNS answer. This
    // also covers IPv4-mapped IPv6, shared-address space and reserved ranges.
    struct in_addr v4;
    if (inet_pton(AF_INET, host.UTF8String, &v4) == 1 &&
        pes17::ios::net::IsNonPublicIPv4Address(ntohl(v4.s_addr))) return NO;

    struct in6_addr v6;
    if (inet_pton(AF_INET6, host.UTF8String, &v6) == 1 &&
        pes17::ios::net::IsNonPublicIPv6Address(v6)) return NO;

    // Reject the hostname if even one advertised address is non-public. This
    // check is repeated for each redirect target before URLSession follows it.
    struct addrinfo hints{};
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    struct addrinfo *addresses = nullptr;
    if (getaddrinfo(host.UTF8String, nullptr, &hints, &addresses) != 0) return NO;

    BOOL found = NO;
    BOOL safe = YES;
    for (struct addrinfo *entry = addresses; entry; entry = entry->ai_next) {
        if (entry->ai_family == AF_INET) {
            found = YES;
            const auto *address = reinterpret_cast<const struct sockaddr_in*>(entry->ai_addr);
            if (pes17::ios::net::IsNonPublicIPv4Address(ntohl(address->sin_addr.s_addr)))
                safe = NO;
        } else if (entry->ai_family == AF_INET6) {
            found = YES;
            const auto *address = reinterpret_cast<const struct sockaddr_in6*>(entry->ai_addr);
            if (pes17::ios::net::IsNonPublicIPv6Address(address->sin6_addr))
                safe = NO;
        }
    }
    freeaddrinfo(addresses);
    return found && safe;
}

- (void)startURL:(NSURL *)url progress:(PESDownloadProgress)progress
      completion:(PESDownloadCompletion)completion {
    [self startURL:url headers:@{} progress:progress completion:completion];
}

- (void)startPatchURL:(NSURL *)url progress:(PESDownloadProgress)progress
           completion:(PESDownloadCompletion)completion {
    // -startURL: resets skipImageValidation to NO, so set it afterwards. Both
    // run synchronously before the download completes and the sniff reads it.
    [self startURL:url headers:@{} progress:progress completion:completion];
    self.skipImageValidation = YES;
}

- (void)startURL:(NSURL *)url headers:(NSDictionary<NSString *, NSString *> *)headers
        progress:(PESDownloadProgress)progress completion:(PESDownloadCompletion)completion {
    [self cancel];
    self.skipImageValidation = NO;
    PESRequestDownloadNotifications();
    LOGI("download: start %s (%u headers)", PESLogURL(url), (unsigned)headers.count);
    NSUInteger generation = ++self.generation;
    self.downloadIdentifier = NSUUID.UUID.UUIDString;
    self.redirectCount = 0;
    self.visitedRedirectURLs = [NSMutableSet setWithObject:url.absoluteString ?: @""];
    self.requestHeaders = [headers copy] ?: @{};
    self.initialRequestHost = PESOriginKey(url);
    [NSUserDefaults.standardUserDefaults setObject:self.downloadIdentifier forKey:PESDownloadIdentifierDefaultsKey];
    [NSUserDefaults.standardUserDefaults setInteger:0 forKey:PESRedirectCountKey(self.downloadIdentifier)];
    [NSUserDefaults.standardUserDefaults setObject:self.visitedRedirectURLs.allObjects forKey:PESRedirectURLsKey(self.downloadIdentifier)];
    self.progressBlock = progress;
    self.completionBlock = completion;
    if (generation != self.generation) return;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        BOOL safe = [self isSafeHTTPSURL:url];
        dispatch_async(dispatch_get_main_queue(), ^{
                if (generation != self.generation) return;
                if (!safe) {
                    [self finish:nil digest:nil error:[self error:1 text:PESTr(@"ลิงก์ต้องเป็น HTTPS และต้องชี้ไปยัง IP สาธารณะเท่านั้น")]];
                    return;
                }
                NSError *spaceError = nil;
                unsigned long long freeBytes = PESAvailableBytes(&spaceError);
                if (spaceError || freeBytes < (512ull * 1024ull * 1024ull)) {
                    [self finish:nil digest:nil error:[self error:2 text:PESTr(@"พื้นที่ว่างในเครื่องไม่เพียงพอสำหรับเริ่มดาวน์โหลด")]];
                    return;
                }
                [self createBackgroundSession];
                self.lastSampleTime = CFAbsoluteTimeGetCurrent();
                self.lastSampleBytes = 0;
                self.running = YES;
                NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:60];
                [headers enumerateKeysAndObjectsUsingBlock:^(NSString *key, NSString *value, BOOL *stop) {
                    if (key.length && value.length && ![key.lowercaseString isEqualToString:@"host"] &&
                        ![key.lowercaseString isEqualToString:@"content-length"])
                        [request setValue:value forHTTPHeaderField:key];
                }];
                self.task = [self.session downloadTaskWithRequest:request];
                self.task.taskDescription = PESDownloadTaskTag(self.downloadIdentifier);
                self.paused = NO;
                self.receivedAny = NO;

                [self.task resume];
                // waitsForConnectivity lets a task wait forever when DNS never
                // answers (DNS profiles that block GitHub's file servers): give
                // up after 45 s without a single byte and say why.
                NSURLSessionDownloadTask *started = self.task;
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(45 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    if (generation != self.generation || self.task != started || !self.running || self.paused ||
                        self.receivedAny) return;
                    LOGW("download: no data after 45 s; giving up (DNS or VPN blocking the file server?)");
                    [self ignoreDownloadTask:started];
                    [started cancel];
                    [self finish:nil digest:nil error:[self error:17 text:
                        PESTr(@"เชื่อมต่อเซิร์ฟเวอร์ไฟล์ไม่ได้ (45 วินาทีแล้วยังไม่ได้ข้อมูล)\n"
                        @"ถ้าเครื่องติดโปรไฟล์ DNS (เช่น Security DNS DoH), VPN หรือแอปบล็อกโฆษณา ลองปิดชั่วคราว "
                        @"หรือโหลดไฟล์ผ่าน Safari แล้วแชร์เข้าแอป")]];
                });
        });
    });
}

- (void)pause {
    NSURLSessionDownloadTask *task = self.task;
    if (!task || !self.running || self.paused) return;
    // Mark the task paused before asking NSURLSession for resume data so its
    // cancellation callback cannot be mistaken for a user cancellation.
    self.paused = YES;
    NSString *activityName = task.originalRequest.URL.lastPathComponent ?: @"PES2018.iso";

    [self ignoreDownloadTask:task];
    [task cancelByProducingResumeData:^(NSData *resumeData) {
        // NSURLSession may invoke this completion on a private queue. Serialize
        // identity checking, persistence and state changes on main so a late
        // pause callback cannot overwrite resume data for a newer download.
        dispatch_async(dispatch_get_main_queue(), ^{
            if (task != self.task) return;
            NSURL *resumeURL = PESResumeDataURL();
            NSError *writeError = nil;
            BOOL saved = resumeData.length &&
                [resumeData writeToURL:resumeURL options:NSDataWritingAtomic error:&writeError];
            if (saved) {
                self.running = NO;
                self.paused = YES;
                self.task = nil;
                [NSNotificationCenter.defaultCenter postNotificationName:PESDownloadStateDidChangeNotification
                    object:self userInfo:@{@"paused": @YES, @"running": @NO}];
            } else {
                self.running = NO;
                self.paused = NO;
                self.task = nil;
                NSError *error = writeError ?: [self error:11 text:PESTr(@"เซิร์ฟเวอร์ไม่รองรับการพักดาวน์โหลด หรือไม่สามารถบันทึกข้อมูล Resume ได้")];
                [self finish:nil digest:nil error:error];
            }
        });
    }];
}

- (void)resume {
    if (!self.paused || self.running || !self.session) return;
    // A task restored by the background session is resumed directly. Tasks
    // paused by this manager instead use the persisted NSURLSession resume data.
    if (self.task && self.task.state == NSURLSessionTaskStateSuspended) {
        self.running = YES;
        self.paused = NO;
        NSString *activityName = self.task.originalRequest.URL.lastPathComponent ?: @"PES2018.iso";

        [self.task resume];
        [NSNotificationCenter.defaultCenter postNotificationName:PESDownloadStateDidChangeNotification
            object:self userInfo:@{@"paused": @NO, @"running": @YES}];
        return;
    }
    NSURL *resumeURL = PESResumeDataURL();
    NSData *resumeData = [NSData dataWithContentsOfURL:resumeURL];
    if (!resumeData.length) {
        self.paused = NO;
        [self finish:nil digest:nil error:[self error:12 text:PESTr(@"ไม่พบข้อมูลดาวน์โหลดต่อ ข้อมูล Resume อาจหมดอายุแล้ว")]];
        return;
    }
    self.running = YES;
    self.paused = NO;
    self.task = [self.session downloadTaskWithResumeData:resumeData];

    self.task.taskDescription = PESDownloadTaskTag(self.downloadIdentifier);
    [NSFileManager.defaultManager removeItemAtURL:resumeURL error:nil];
    [self.task resume];
}

- (void)cancel {
    self.generation++;
    self.completionBlock = nil;
    self.progressBlock = nil;
    NSURLSessionDownloadTask *cancelledTask = self.task;
    if (cancelledTask || self.paused) {

    }
    [self ignoreDownloadTask:cancelledTask];
    [cancelledTask cancel];
    self.task = nil;
    self.running = NO;
    self.paused = NO;
    [NSUserDefaults.standardUserDefaults removeObjectForKey:PESRedirectCountKey(self.downloadIdentifier)];
    [NSUserDefaults.standardUserDefaults removeObjectForKey:PESRedirectURLsKey(self.downloadIdentifier)];
    self.downloadIdentifier = nil;
    self.requestHeaders = nil;
    self.initialRequestHost = nil;
    [NSUserDefaults.standardUserDefaults removeObjectForKey:PESDownloadIdentifierDefaultsKey];
    self.redirectCount = 0;
    [self.visitedRedirectURLs removeAllObjects];
    // Do not invalidate a background session: it is a process-lifetime
    // coordinator and must remain available for iOS relaunch callbacks.
    NSURL *resume = PESResumeDataURL();
    [NSFileManager.defaultManager removeItemAtURL:resume error:nil];
    [NSNotificationCenter.defaultCenter postNotificationName:PESDownloadStateDidChangeNotification
        object:self userInfo:@{@"running": @NO, @"paused": @NO, @"received": @0, @"expected": @0}];
}

- (void)publishCurrentState {
    dispatch_async(dispatch_get_main_queue(), ^{
        NSURLSessionDownloadTask *task = self.task;
        BOOL hasResumeData = [NSFileManager.defaultManager fileExistsAtPath:PESResumeDataURL().path];
        BOOL running = task ? task.state == NSURLSessionTaskStateRunning : self.running;
        BOOL paused = task ? task.state == NSURLSessionTaskStateSuspended : (self.paused || hasResumeData);
        int64_t received = task ? task.countOfBytesReceived : 0;
        int64_t expected = task ? task.countOfBytesExpectedToReceive : 0;
        NSMutableDictionary *state = [@{@"running": @(running), @"paused": @(paused),
                                             @"received": @(received), @"expected": @(expected)} mutableCopy];
        if (running || paused) state[@"restored"] = @YES;
        [NSNotificationCenter.defaultCenter postNotificationName:PESDownloadStateDidChangeNotification
            object:self userInfo:state];
    });
}

- (void)URLSession:(NSURLSession *)session downloadTask:(NSURLSessionDownloadTask *)downloadTask
      didWriteData:(int64_t)bytesWritten totalBytesWritten:(int64_t)totalBytesWritten
 totalBytesExpectedToWrite:(int64_t)totalBytesExpectedToWrite {
    if (![self isCurrentDownloadTask:downloadTask]) return;
    self.receivedAny = YES;
    if (totalBytesExpectedToWrite > (int64_t)kMaximumDownloadBytes ||
        totalBytesWritten > (int64_t)kMaximumDownloadBytes) {
        [downloadTask cancel];
        [self finish:nil digest:nil error:[self error:8 text:PESTr(@"ไฟล์มีขนาดเกินขีดจำกัด 20 GB")]];
        return;
    }
    {
        NSError *spaceError = nil;
        unsigned long long freeBytes = PESAvailableBytes(&spaceError);
        // Keep at least 512 MB free for iOS and the launcher after the transfer.
        // Some providers omit Content-Length; in that case stop before the
        // download consumes the device's remaining safety reserve.
        unsigned long long remaining = totalBytesExpectedToWrite > 0
            ? (unsigned long long)MAX((int64_t)0, totalBytesExpectedToWrite - totalBytesWritten) : 0;
        unsigned long long required = remaining + (512ull * 1024ull * 1024ull);
        if (spaceError || freeBytes < required) {
            [downloadTask cancel];
            LOGW("download: %.2f GB free, %.2f GB needed", freeBytes / 1e9, required / 1e9);
            [self finish:nil digest:nil error:[self error:10 text:[NSString stringWithFormat:
                PESTr(@"พื้นที่ว่างไม่พอ: ต้องใช้ %.1f GB (ไฟล์ที่เหลือ + สำรองระบบ 512 MB) แต่เครื่องว่าง %.1f GB"),
                required / 1e9, freeBytes / 1e9]]];
            return;
        }
    }
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    double elapsed = now - self.lastSampleTime;
    double speed = elapsed > 0.05 ? (totalBytesWritten - self.lastSampleBytes) / elapsed : 0;
    if (elapsed > 0.5) {
        self.lastSampleTime = now;
        self.lastSampleBytes = totalBytesWritten;
    }
    PESDownloadProgress progress = self.progressBlock;
    int64_t received = totalBytesWritten;
    int64_t expected = totalBytesExpectedToWrite;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.task != downloadTask) return;
        // Notifications keep the launcher progress current after a relaunch,
        // even when the original view-controller completion block no longer exists.
        [NSNotificationCenter.defaultCenter postNotificationName:PESDownloadStateDidChangeNotification
            object:self userInfo:@{@"running": @YES, @"paused": @NO,
                                   @"received": @(received), @"expected": @(expected),
                                   @"speed": @(speed)}];

        if (progress == self.progressBlock && progress) progress(received, expected, speed);
    });
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task
willPerformHTTPRedirection:(NSHTTPURLResponse *)response newRequest:(NSURLRequest *)request
 completionHandler:(void (^)(NSURLRequest * _Nullable))completionHandler {
    if (![self isCurrentDownloadTask:task]) { completionHandler(nil); return; }
    NSURL *target = request.URL;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        BOOL safe = [self isSafeHTTPSURL:target];
        dispatch_async(dispatch_get_main_queue(), ^{
            NSMutableURLRequest *redirect = [request mutableCopy];
            NSURL *sourceURL = task.currentRequest.URL ?: task.originalRequest.URL;
            NSString *sourceOrigin = PESOriginKey(sourceURL);
            NSString *targetOrigin = PESOriginKey(request.URL);
            if (!sourceOrigin.length || ![sourceOrigin isEqualToString:targetOrigin]) {
                [redirect setValue:nil forHTTPHeaderField:@"Cookie"];
                [redirect setValue:nil forHTTPHeaderField:@"Authorization"];
            }
            completionHandler((safe && task == self.task) ? redirect : nil);
        });
    });
}

- (void)URLSession:(NSURLSession *)session downloadTask:(NSURLSessionDownloadTask *)downloadTask
 didFinishDownloadingToURL:(NSURL *)location {
    if (![self isCurrentDownloadTask:downloadTask]) return;
    NSHTTPURLResponse *response = (NSHTTPURLResponse *)downloadTask.response;
    NSString *mime = response.MIMEType.lowercaseString ?: @"";
    LOGI("download: response %ld %s from %s", (long)([response isKindOfClass:NSHTTPURLResponse.class] ? response.statusCode : 0),
         mime.UTF8String, PESLogURL(response.URL));
    // URLSession follows HTTP 30x redirects automatically. Some hosts (notably
    // Drive share/confirmation pages) first return HTML containing the actual
    // file URL. Resolve that landing page and resume the same download flow.
    if ([mime containsString:@"text/html"] || [mime containsString:@"application/xhtml"]) {
        NSNumber *htmlSize = nil;
        [location getResourceValue:&htmlSize forKey:NSURLFileSizeKey error:nil];
        if (htmlSize.unsignedLongLongValue > 3 * 1024 * 1024) {
            [self finish:nil digest:nil error:[self error:13 text:PESTr(@"ปลายทางส่งหน้าเว็บแทนไฟล์ดาวน์โหลด และหน้าเว็บมีขนาดใหญ่เกินตรวจสอบ")]]; return;
        }
        NSData *htmlData = [NSData dataWithContentsOfURL:location];
        NSString *html = htmlData ? [[NSString alloc] initWithData:htmlData encoding:NSUTF8StringEncoding] : nil;
        if (!html) html = htmlData ? [[NSString alloc] initWithData:htmlData encoding:NSISOLatin1StringEncoding] : nil;
        NSMutableArray<NSString*> *candidates = [NSMutableArray array];
        if (html.length) {
            NSArray<NSString*> *patterns = @[
                @"(?i)href\\s*=\\s*[\"'](https?://[^\"'<> ]+)[\"']",
                @"(?i)(?:window\\.location(?:\\.href)?|location\\.replace)\\s*\\(?\\s*[\"'](https?://[^\"']+)[\"']",
                @"(?i)content\\s*=\\s*[\"'][^;\"']*;\\s*url=(https?://[^\"']+)",
                // Some hosts embed the direct file URL in JSON/script data rather
                // than an href or location assignment. Scan absolute URLs too.
                @"(?i)(https?://[^\"'<>\\s]+)"
            ];
            for (NSString *pattern in patterns) {
                NSRegularExpression *regex = [NSRegularExpression regularExpressionWithPattern:pattern options:0 error:nil];
                for (NSTextCheckingResult *match in [regex matchesInString:html options:0 range:NSMakeRange(0, html.length)]) {
                    if (match.numberOfRanges < 2) continue;
                    NSString *value = [[html substringWithRange:[match rangeAtIndex:1]] stringByReplacingOccurrencesOfString:@"&amp;" withString:@"&"];
                    // Normalize JSON-escaped URL separators before NSURL parsing.
                    value = [value stringByReplacingOccurrencesOfString:@"\\/" withString:@"/"];
                    value = [value stringByReplacingOccurrencesOfString:@"\\u0026" withString:@"&"];
                    NSString *lower = value.lowercaseString;
                    if ([lower containsString:@".iso"] || [lower containsString:@".xiso"] ||
                        [lower containsString:@".zip"] || [lower containsString:@"drive.usercontent.google.com/download"] ||
                        [lower containsString:@"gofile.io/download"] ||
                        [lower containsString:@"pixeldrain.com/api/file/"] ||
                        ([lower containsString:@"store"] && [lower containsString:@"gofile"])) {
                        if (![candidates containsObject:value]) [candidates addObject:value];
                    }
                }
            }
        }
        [NSFileManager.defaultManager removeItemAtURL:location error:nil];
        if (candidates.count == 0) {
            [self finish:nil digest:nil error:[self error:14 text:PESTr(@"เปิดหน้าเว็บปลายทางแล้ว แต่ยังไม่พบลิงก์ไฟล์โดยตรงอัตโนมัติ ลิงก์นี้อาจต้องผ่าน JavaScript หรือยืนยันสิทธิ์บนหน้าเว็บ")]]; return;
        }
        // Bound HTML landing-page resolution and reject loops/repeated URLs. These
        // values are persisted so relaunching the app cannot reset the limit.
        if (self.redirectCount >= kMaximumLandingPageRedirects) {
            [self finish:nil digest:nil error:[self error:17 text:PESTr(@"ปลายทางเปลี่ยนเส้นทางหลายครั้งเกินกำหนด")]]; return;
        }
        NSURL *nextURL = nil;
        for (NSString *candidate in candidates) {
            NSURL *parsed = [NSURL URLWithString:candidate];
            if (parsed && parsed.host.length && ![self.visitedRedirectURLs containsObject:parsed.absoluteString]) {
                nextURL = parsed;
                break;
            }
        }
        if (!nextURL) {
            [self finish:nil digest:nil error:[self error:18 text:PESTr(@"ไม่พบลิงก์ไฟล์ใหม่ หรือพบการเปลี่ยนเส้นทางวนซ้ำ")]]; return;
        }
        self.redirectCount++;
        [self.visitedRedirectURLs addObject:nextURL.absoluteString];
        [NSUserDefaults.standardUserDefaults setInteger:self.redirectCount forKey:PESRedirectCountKey(self.downloadIdentifier)];
        [NSUserDefaults.standardUserDefaults setObject:self.visitedRedirectURLs.allObjects forKey:PESRedirectURLsKey(self.downloadIdentifier)];
        NSUInteger generation = self.generation;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            BOOL safe = [self isSafeHTTPSURL:nextURL];
            dispatch_async(dispatch_get_main_queue(), ^{
                if (generation != self.generation || downloadTask != self.task) return;
                if (!safe) { [self finish:nil digest:nil error:[self error:16 text:PESTr(@"ลิงก์ไฟล์ปลายทางไม่ปลอดภัยหรือไม่ใช่ HTTPS")]]; return; }
                self.lastSampleTime = CFAbsoluteTimeGetCurrent(); self.lastSampleBytes = 0;
                NSMutableURLRequest *nextRequest = [NSMutableURLRequest requestWithURL:nextURL cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:60];
                // Static manager properties are lost if iOS relaunches the app
                // for a background-session callback. Recover only the headers
                // belonging to this exact task; never use a global cookie jar.
                NSDictionary<NSString *, NSString *> *savedHeaders =
                    self.requestHeaders ?: downloadTask.originalRequest.allHTTPHeaderFields ?: @{};
                NSString *originKey = self.initialRequestHost.length
                    ? self.initialRequestHost : PESOriginKey(downloadTask.originalRequest.URL);
                BOOL sameOrigin = originKey.length && [PESOriginKey(nextURL) isEqualToString:originKey];
                [savedHeaders enumerateKeysAndObjectsUsingBlock:^(NSString *key, NSString *value, BOOL *stop) {
                    NSString *lowerKey = key.lowercaseString;
                    if (!key.length || !value.length || [lowerKey isEqualToString:@"host"] ||
                        [lowerKey isEqualToString:@"content-length"] ||
                        (!sameOrigin && ([lowerKey isEqualToString:@"cookie"] || [lowerKey isEqualToString:@"authorization"]))) return;
                    [nextRequest setValue:value forHTTPHeaderField:key];
                }];
                if (downloadTask.response.URL.absoluteString.length)
                    [nextRequest setValue:downloadTask.response.URL.absoluteString forHTTPHeaderField:@"Referer"];
                self.task = [self.session downloadTaskWithRequest:nextRequest];
                self.task.taskDescription = PESDownloadTaskTag(self.downloadIdentifier);
                [self.task resume];
            });
        });
        return;
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
        // The refusal's own reason (Pixeldrain answers JSON with "value" and
        // "message", e.g. a file rate-limited until a captcha is solved).
        NSString *reason = nil;
        NSFileHandle *fh = [NSFileHandle fileHandleForReadingFromURL:location error:nil];
        NSData *body = [fh readDataOfLength:4096];
        [fh closeFile];
        if (body.length) {
            id json = [NSJSONSerialization JSONObjectWithData:body options:0 error:nil];
            if ([json isKindOfClass:NSDictionary.class]) {
                id value = json[@"value"], message = json[@"message"];
                reason = [NSString stringWithFormat:@"%@%@%@",
                    [value isKindOfClass:NSString.class] ? value : @"",
                    ([value isKindOfClass:NSString.class] && [message isKindOfClass:NSString.class]) ? @": " : @"",
                    [message isKindOfClass:NSString.class] ? message : @""];
            }
        }
        LOGW("download: HTTP %ld from %s%s%s", (long)response.statusCode,
             response.URL.host.UTF8String ?: "?", reason.length ? " -- " : "", reason.UTF8String ?: "");
        NSString *text = [NSString stringWithFormat:PESTr(@"เซิร์ฟเวอร์ตอบกลับ HTTP %ld"), (long)response.statusCode];
        const BOOL pixeldrain = [response.URL.host.lowercaseString hasSuffix:@"pixeldrain.com"];
        if (pixeldrain && (response.statusCode == 403 || response.statusCode == 429))
            text = [text stringByAppendingString:
                PESTr(@"\n\nPixeldrain จำกัดการโหลดไฟล์นี้ชั่วคราว (มักเพราะมีคนโหลดเยอะหรือโหลดจากเน็ตเดียวกันหลายรอบ) "
                 "ลองใหม่ภายหลัง หรือเปิดลิงก์ใน Safari ยืนยันตัวตนแล้วโหลดเอง แล้วเอาไฟล์ใส่โฟลเดอร์ Inbox ของเกม")];
        if (reason.length) text = [text stringByAppendingFormat:@"\n(%@)", reason];
        [self finish:nil digest:nil error:[self error:3 text:text]];
        return;
    }
    // Sniff the XDVDFS volume descriptor before hashing or exposing the file
    // to the installer. MIME type and filename are not trustworthy: several
    // hosts return an HTML/error payload as application/octet-stream.
    // Keep the exact sector/base candidates supported by launcher/disc.cpp.
    if (!self.skipImageValidation) {
        std::ifstream probe(location.path.UTF8String, std::ios::binary);
        bool hasXDVDFS = false;
        constexpr uint64_t sector = 2048;
        constexpr char magic[] = "MICROSOFT*XBOX*MEDIA";
        if (probe) {
            for (uint64_t base : { 0x0ull, 0xFD90000ull, 0x2080000ull, 0x18300000ull, 0x18310000ull }) {
                char signature[sizeof(magic) - 1] = {};
                probe.clear();
                probe.seekg(std::streamoff(base + 32 * sector), std::ios::beg);
                probe.read(signature, sizeof(signature));
                if (probe.gcount() == std::streamsize(sizeof(signature)) &&
                    std::memcmp(signature, magic, sizeof(signature)) == 0) {
                    hasXDVDFS = true;
                    break;
                }
            }
        }
        if (!hasXDVDFS) {
            [self finish:nil digest:nil error:[self error:19 text:PESTr(@"ไฟล์ที่ได้รับไม่ใช่ภาพแผ่น Xbox 360/XDVDFS ที่รองรับ หรือเซิร์ฟเวอร์ส่งหน้าเว็บ/ไฟล์ผิดพลาดมาแทน")]]; 
            return;
        }
    }
    NSNumber *size = nil;
    [location getResourceValue:&size forKey:NSURLFileSizeKey error:nil];
    if (!size || size.unsignedLongLongValue == 0 ||
        size.unsignedLongLongValue > kMaximumDownloadBytes) {
        [self finish:nil digest:nil error:[self error:4 text:PESTr(@"ขนาดไฟล์ไม่ถูกต้องหรือเกินขีดจำกัด 20 GB")]];
        return;
    }
    // Avoid reading the entire multi-GB ISO a second time just to calculate
    // an informational digest that is not used to authenticate the image.
    // The installer performs authoritative XDVDFS, PES executable SHA-256,
    // and required CPK validation before it commits any game files.
    if (![NSFileManager.defaultManager isReadableFileAtPath:location.path]) {
        [self finish:nil digest:nil error:[self error:5 text:PESTr(@"เปิดไฟล์ดาวน์โหลดเพื่อตรวจสอบไม่ได้")]];
        return;
    }
    NSString *digest = nil;
    // Keep the completed ISO in Documents, not Caches: iOS may purge Caches
    // while the app is suspended or before the user relaunches it. The existing
    // launcher scanner already searches imported disc images in this folder,
    // so a relaunch can hand the file to the installer without a lost callback.
    NSURL *documents = [NSFileManager.defaultManager URLsForDirectory:NSDocumentDirectory
                                                            inDomains:NSUserDomainMask].firstObject;
    // A patch download must NOT land in Documents/Downloads as PES2017-*.iso:
    // that is exactly the folder/name the game-ISO scanner claims, so it would
    // race the patch importer for the file. Put patches straight in the import
    // Inbox with a content-typed name (sniffed magic) so ImportPatches picks
    // them up by extension, and the game pipeline never touches them.
    NSString *name;
    NSURL *targetDir;
    NSString *dirErrText;
    if (self.skipImageValidation) {
        // NOT "Inbox": iOS reserves Documents/Inbox for inter-app "Open in"
        // imports and forbids the app from creating or writing files there
        // (NSFileWriteNoPermission). Use an app-owned folder instead.
        targetDir = [documents URLByAppendingPathComponent:@"PatchInbox" isDirectory:YES];
        dirErrText = PESTr(@"สร้างโฟลเดอร์ PES2018/PatchInbox ไม่สำเร็จ");
        const char *ext = "bin";
        std::ifstream peek(location.path.UTF8String, std::ios::binary);
        char m[4] = {};
        if (peek && peek.read(m, 4)) {
            if (std::memcmp(m, "PK\x03\x04", 4) == 0) ext = "zip";
            else if (std::memcmp(m, "CON ", 4) == 0 || std::memcmp(m, "LIVE", 4) == 0 ||
                     std::memcmp(m, "PIRS", 4) == 0) ext = "con";
            else if (std::memcmp(m, "CPK ", 4) == 0) ext = "cpk";
        }
        name = [NSString stringWithFormat:@"patch-%@.%s", NSUUID.UUID.UUIDString, ext];
    } else {
        // Keep the completed ISO in Documents, not Caches: iOS may purge Caches
        // while the app is suspended or before the user relaunches it. The
        // launcher scanner searches imported disc images in this folder, so a
        // relaunch can hand the file to the installer without a lost callback.
        targetDir = [documents URLByAppendingPathComponent:@"Downloads" isDirectory:YES];
        dirErrText = PESTr(@"สร้างโฟลเดอร์ PES2018/Downloads ไม่สำเร็จ");
        name = [NSString stringWithFormat:@"PES2018-%@.iso", NSUUID.UUID.UUIDString];
    }
    NSError *directoryError = nil;
    if (![NSFileManager.defaultManager createDirectoryAtURL:targetDir
                                withIntermediateDirectories:YES attributes:nil error:&directoryError]) {
        [self finish:nil digest:nil error:directoryError ?: [self error:7 text:dirErrText]];
        return;
    }
    NSURL *target = [targetDir URLByAppendingPathComponent:name];
    NSError *moveError = nil;
    if (![NSFileManager.defaultManager moveItemAtURL:location toURL:target error:&moveError]) {
        [self finish:nil digest:nil error:moveError ?: [self error:7 text:PESTr(@"ย้ายไฟล์ดาวน์โหลดเข้า Documents ไม่สำเร็จ")]];
        return;
    }
    // Large game images are user content, but should not inflate device backups.
    [target setResourceValue:@YES forKey:NSURLIsExcludedFromBackupKey error:nil];
    [self finish:target digest:digest error:nil];
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task
 didCompleteWithError:(NSError *)error {
    if (![self isCurrentDownloadTask:task]) return;
    if (error && error.code != NSURLErrorCancelled) [self finish:nil digest:nil error:error];
    else if (error && !self.paused && self.completionBlock) [self finish:nil digest:nil error:[self error:9 text:PESTr(@"ดาวน์โหลดถูกยกเลิก")]];
}

- (void)finish:(NSURL *)url digest:(NSString *)digest error:(NSError *)error {
    if (error)
        LOGW("download: failed: %s %ld: %s", error.domain.UTF8String, (long)error.code,
             error.localizedDescription.UTF8String ?: "");
    else
        LOGI("download: finished %s", url ? url.lastPathComponent.UTF8String : "(no file)");
    // A terminal result must leave the manager in one unambiguous idle state.
    // Clear the task before invalidating the session so late delegate callbacks
    // from this transfer cannot update the next download's UI.
    self.running = NO;
    self.paused = NO;
    self.task = nil;
    [NSUserDefaults.standardUserDefaults removeObjectForKey:PESRedirectCountKey(self.downloadIdentifier)];
    [NSUserDefaults.standardUserDefaults removeObjectForKey:PESRedirectURLsKey(self.downloadIdentifier)];
    self.downloadIdentifier = nil;
    self.requestHeaders = nil;
    self.initialRequestHost = nil;
    [NSUserDefaults.standardUserDefaults removeObjectForKey:PESDownloadIdentifierDefaultsKey];
    self.redirectCount = 0;
    [self.visitedRedirectURLs removeAllObjects];

    PESDownloadCompletion completion = self.completionBlock;
    self.completionBlock = nil;
    self.progressBlock = nil;

    NSURL *resumeURL = PESResumeDataURL();
    [NSFileManager.defaultManager removeItemAtURL:resumeURL error:nil];

    // Keep the background session alive for subsequent transfers and iOS
    // background-event delivery. Only the individual task has completed.
    // Publish the terminal idle state even after a relaunch, when the original
    // view-controller completion block no longer exists.
    [NSNotificationCenter.defaultCenter postNotificationName:PESDownloadStateDidChangeNotification
        object:self userInfo:@{@"running": @NO, @"paused": @NO,
                               @"received": @0, @"expected": @0,
                               @"finished": @(url != nil), @"failed": @(error != nil)}];
    // A user's own cancel (error 9, or a cancelled task) is not news.
    const BOOL cancelled = error && ((error.code == 9 && [error.domain isEqualToString:PESDownloadErrorDomain]) ||
                                     (error.code == NSURLErrorCancelled && [error.domain isEqualToString:NSURLErrorDomain]));
    if ((url || error) && !cancelled) PESPostDownloadResultNotification(url != nil, error);

    if (completion) {
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(url, digest, error);
        });
    }
}

@end
