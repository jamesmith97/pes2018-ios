#include "server_link.h"

#include <algorithm>
#include <atomic>
#include <cerrno>
#include <chrono>
#include <cstring>
#include <mutex>
#include <random>
#include <thread>
#include <utility>

#include <fcntl.h>
#include <poll.h>
#include <sys/socket.h>
#include <unistd.h>

namespace
{
    using Clock = std::chrono::steady_clock;
    using std::chrono::milliseconds;

    constexpr milliseconds kHelloWait{ 4000 };    // for the server's hello
    constexpr milliseconds kPingEvery{ 4000 };
    constexpr milliseconds kSilence{ 10000 };     // nothing at all for this long: the line is dead
    constexpr milliseconds kGiveUp{ 100000 };     // the server keeps a session for 120 s
    constexpr size_t kKeep = 1 << 20;             // unacknowledged bytes kept at most
    constexpr size_t kFrame = 16384;

    // A server that never answered the hello, remembered for the run so that the
    // next connections don't wait for it again.
    std::atomic<bool> g_plainServer{ false };

    void Put64(std::vector<uint8_t>& out, uint64_t v)
    {
        for (int k = 7; k >= 0; k--) out.push_back(uint8_t(v >> (8 * k)));
    }
    uint64_t Get64(const uint8_t* p)
    {
        uint64_t v = 0;
        for (int k = 0; k < 8; k++) v = v << 8 | p[k];
        return v;
    }

    class Link final : public gate::ServerLink
    {
    public:
        Link(int fd, Dial dial, Logger log) : fd_(fd), dial_(std::move(dial)), log_(std::move(log))
        {
            std::random_device random;
            for (uint8_t& b : token_) b = uint8_t(random());
        }

        void Send(const uint8_t* data, size_t length) override
        {
            std::lock_guard g(lock_);
            out_.insert(out_.end(), data, data + length);
        }
        std::vector<uint8_t> Take() override
        {
            std::lock_guard g(lock_);
            return std::exchange(in_, {});
        }
        void Close() override { closing_ = true; }
        bool Ended() const override { return ended_; }

        void Run()
        {
            Carry();
            ended_ = true;
        }

    private:
        void Carry()
        {
            Mode mode = g_plainServer ? Mode::Plain : Hello();
            if (mode == Mode::Unknown)
            {
                g_plainServer = true;
                log_("gate: the server can't carry a dropped line on; using the plain connection");
                Drop();
                fd_ = dial_();
                mode = Mode::Plain;
            }
            if (mode == Mode::Plain) RunPlain();
            else
            {
                Clock::time_point lost = Clock::now();
                bool up = mode == Mode::Carried;
                while (true)
                {
                    if (up)
                    {
                        if (!RunFrames()) break;
                        lost = Clock::now();
                        log_("gate: the line to the server dropped; opening it again");
                    }
                    Drop();
                    if (closing_) break;
                    if (Clock::now() - lost > kGiveUp) { log_("gate: the server stayed out of reach"); break; }
                    fd_ = dial_();
                    mode = fd_ >= 0 ? Hello() : Mode::Unknown;
                    up = mode == Mode::Carried;
                    if (mode == Mode::Gone) { log_("gate: the server no longer has this session"); break; }
                    if (up) log_("gate: the line to the server is back");
                    else std::this_thread::sleep_for(milliseconds(1000));
                }
            }
            Drop();
        }

        enum class Mode { Carried, Gone, Unknown, Plain };

        void Drop() { if (fd_ >= 0) ::close(fd_); fd_ = -1; }

        // All of `data`, or false when the line is dead.
        bool Write(const uint8_t* data, size_t length)
        {
            const auto until = Clock::now() + kSilence;
            for (size_t done = 0; done < length;)
            {
#ifdef MSG_NOSIGNAL
                const ssize_t n = ::send(fd_, data + done, length - done, MSG_NOSIGNAL);
#else
                const ssize_t n = ::send(fd_, data + done, length - done, 0);   // SO_NOSIGPIPE is set
#endif
                if (n > 0) { done += size_t(n); continue; }
                if (n < 0 && errno == EINTR) continue;
                if (n < 0 && errno != EAGAIN && errno != EWOULDBLOCK) return false;
                if (Clock::now() > until) return false;
                pollfd p{ fd_, POLLOUT, 0 };
                ::poll(&p, 1, 100);
            }
            return true;
        }
        bool WriteFrame(char type, const uint8_t* data, size_t length)
        {
            std::vector<uint8_t> frame{ uint8_t(type), uint8_t(length >> 8), uint8_t(length) };
            frame.insert(frame.end(), data, data + length);
            return Write(frame.data(), frame.size());
        }
        bool WriteCount(char type)
        {
            std::vector<uint8_t> count;
            Put64(count, received_);
            return WriteFrame(type, count.data(), count.size());
        }

        // Adds what has arrived to wire_, waiting up to `wait`; false when the line is dead.
        bool Read(milliseconds wait)
        {
            pollfd p{ fd_, POLLIN, 0 };
            if (::poll(&p, 1, int(wait.count())) <= 0) return true;
            uint8_t buffer[16384];
            const ssize_t n = ::recv(fd_, buffer, sizeof buffer, 0);
            if (n > 0) { wire_.insert(wire_.end(), buffer, buffer + n); return true; }
            return n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR);
        }

        // Everything before `count` has reached the server.
        void Forget(uint64_t count)
        {
            std::lock_guard g(lock_);
            if (count <= base_) return;
            const size_t n = size_t(std::min<uint64_t>(count - base_, out_.size()));
            out_.erase(out_.begin(), out_.begin() + n);
            base_ += n;
        }

        Mode Hello()
        {
            wire_.clear();
            std::vector<uint8_t> hello{ 'P', 'L', 'N', 'K' };
            hello.insert(hello.end(), token_, token_ + sizeof token_);
            Put64(hello, received_);
            if (fd_ < 0 || !Write(hello.data(), hello.size())) return Mode::Unknown;
            const auto until = Clock::now() + kHelloWait;
            while (wire_.size() < 13)
                if (!Read(milliseconds(100)) || Clock::now() > until) return Mode::Unknown;
            if (std::memcmp(wire_.data(), "PLNK", 4) != 0) return Mode::Unknown;
            const uint8_t answer = wire_[4];
            const uint64_t reached = Get64(&wire_[5]);
            wire_.erase(wire_.begin(), wire_.begin() + 13);
            // A "new" session where one had begun is another one: the title's is gone.
            if (answer == 0 || (answer == 1 && begun_)) return Mode::Gone;
            begun_ = true;
            Forget(reached);
            std::lock_guard g(lock_);
            sent_ = base_;
            return Mode::Carried;
        }

        // The frames in wire_; false on a line that makes no sense.
        bool Frames()
        {
            size_t at = 0;
            while (wire_.size() - at >= 3)
            {
                const char type = char(wire_[at]);
                const size_t length = size_t(wire_[at + 1]) << 8 | wire_[at + 2];
                if (wire_.size() - at < 3 + length) break;
                const uint8_t* data = wire_.data() + at + 3;
                if (type == 'D')
                {
                    received_ += length;
                    std::lock_guard g(lock_);
                    in_.insert(in_.end(), data, data + length);
                }
                else if ((type == 'P' || type == 'Q') && length == 8)
                {
                    Forget(Get64(data));
                    if (type == 'P' && !WriteCount('Q')) return false;
                }
                else return false;
                at += 3 + length;
            }
            wire_.erase(wire_.begin(), wire_.begin() + at);
            return true;
        }

        // Until the line drops (true) or there is no more to carry (false).
        bool RunFrames()
        {
            auto heard = Clock::now(), pinged = heard;
            if (!Frames()) return true;
            while (true)
            {
                std::vector<uint8_t> next;
                {
                    std::lock_guard g(lock_);
                    if (out_.size() > kKeep) return false;
                    const size_t from = size_t(sent_ - base_);
                    const size_t n = std::min(out_.size() - from, kFrame);
                    next.assign(out_.begin() + from, out_.begin() + from + n);
                }
                if (!next.empty())
                {
                    if (!WriteFrame('D', next.data(), next.size())) return true;
                    sent_ += next.size();
                    continue;
                }
                if (closing_) { WriteFrame('C', nullptr, 0); return false; }
                const auto now = Clock::now();
                if (now - pinged > kPingEvery)
                {
                    if (!WriteCount('P')) return true;
                    // Time that passed with the app suspended is not the server's silence.
                    if (now - pinged > 2 * kPingEvery) heard = now;
                    pinged = now;
                }
                const size_t before = wire_.size();
                if (!Read(milliseconds(15))) return true;
                if (wire_.size() != before) heard = Clock::now();
                if (!Frames()) return true;
                if (Clock::now() - heard > kSilence) return true;
            }
        }

        // The title's bytes as they are, for a server from before the hello.
        void RunPlain()
        {
            while (fd_ >= 0)
            {
                std::vector<uint8_t> next;
                {
                    std::lock_guard g(lock_);
                    next.swap(out_);
                }
                if (!next.empty() && !Write(next.data(), next.size())) break;
                if (next.empty() && closing_) return;
                if (!Read(milliseconds(15))) break;
                if (!wire_.empty())
                {
                    std::lock_guard g(lock_);
                    in_.insert(in_.end(), wire_.begin(), wire_.end());
                    wire_.clear();
                }
            }
            log_("gate: the server closed the connection");
        }

        int fd_ = -1;
        Dial dial_;
        Logger log_;
        uint8_t token_[16];
        bool begun_ = false;
        std::atomic<bool> closing_{ false }, ended_{ false };
        std::vector<uint8_t> wire_;               // read, not split into frames yet
        uint64_t received_ = 0;                   // of the server's bytes
        std::mutex lock_;                         // the next four
        std::vector<uint8_t> in_, out_;           // for the title; for the server, from base_ on
        uint64_t base_ = 0;                       // the server has everything before this
        uint64_t sent_ = 0;                       // written to the line up to here (the link's thread only)
    };
}

std::shared_ptr<gate::ServerLink> gate::ServerLink::Start(int fd, Dial dial, Logger log)
{
    auto link = std::make_shared<Link>(fd, std::move(dial), std::move(log));
    std::thread([link] { link->Run(); }).detach();   // ends after Close, or with the line for good
    return link;
}
