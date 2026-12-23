// Matches between two phones, through the shared server: a UDP port beside the
// game server (PES18_ONLINE_SERVER, its port + 1) passes datagrams between the
// two phones the server has matched. Most phone networks let nobody in from
// outside, so the phones do not talk to each other directly.
//
// The title learns how to reach the opponent from the game server, which hands
// on the XNADDR each phone sent it; the number this makes up travels in there
// (kernel/net.cpp, WritePeer). A secret only the server hears keeps another
// phone from taking the number. Everything is in network byte order:
//
//   phone -> server  "P18R" 1 number(8) secret(16) stamp(8)    hello, again and again
//   server -> phone  "P18R" 2 stamp(8)                         heard
//   both ways        "P18R" 3 other's number(8) from(2) to(2)  a datagram, the title's ports
//   server -> phone  "P18R" 4                                  say hello first
//
// Only with the launcher's online setting on; without it no service starts.
#include "service.h"
#include "../log.h"
#include "../signin.h"
#include "../kernel/kernel.h"
#include "../platform.h"

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <map>
#include <mutex>
#include <random>
#include <thread>
#include <vector>

#include <fcntl.h>
#include <netdb.h>
#include <netinet/in.h>
#include <poll.h>
#include <sys/socket.h>
#include <unistd.h>

namespace
{
    using Clock = std::chrono::steady_clock;
    using std::chrono::milliseconds;

    constexpr char kMagic[4] = { 'P', '1', '8', 'R' };
    constexpr uint8_t kHello = 1, kHeard = 2, kData = 3, kUnknown = 4;
    constexpr size_t kDataHead = 17;
    constexpr size_t kLargest = 1400;             // bytes of one of the title's datagrams
    constexpr uint16_t kWords = 0;                // no port of the title's: Introduce()
    constexpr size_t kQueued = 512;               // waiting for a port nobody reads
    constexpr milliseconds kHelloEvery{ 5000 };   // also keeps the phone network's way back open
    constexpr milliseconds kSilence{ 17000 };     // three hellos unanswered: open the socket again

    void Put(uint8_t* p, uint64_t v, int bytes)
    {
        for (int k = 0; k < bytes; k++) p[k] = uint8_t(v >> (8 * (bytes - 1 - k)));
    }
    uint64_t Take(const uint8_t* p, int bytes)
    {
        uint64_t v = 0;
        for (int k = 0; k < bytes; k++) v = v << 8 | p[k];
        return v;
    }

    class Relay final : public online::Service
    {
    public:
        ~Relay() override
        {
            stop_ = true;
            if (thread_.joinable()) thread_.join();
        }

        bool Start() override
        {
            const char* setting = std::getenv("PES18_ONLINE_SERVER");
            if (!kernel::OnlineProbe() || !setting || !*setting) return false;
            host_ = setting;
            int port = 27000;
            if (const size_t colon = host_.rfind(':'); colon != std::string::npos && host_.find(':') == colon)
            {
                port = std::atoi(host_.c_str() + colon + 1);
                host_.resize(colon);
            }
            port_ = std::to_string(port + 1);
            std::random_device random;
            while (!id_) id_ = uint64_t(random()) << 32 | random();
            for (uint8_t& b : secret_) b = uint8_t(random());
            thread_ = std::thread([this] { Run(); });
            return true;
        }

        uint64_t LocalId() override { return id_; }
        uint64_t Account() override { return signin::First().id; }
        std::string LocalName() override { return {}; }

        bool Send(uint64_t peer, uint16_t fromPort, uint16_t toPort, const void* bytes, size_t size) override
        {
            if (size > kLargest) return false;
            if (peer != opponent_)
            {
                std::lock_guard g(wordsLock_);
                opponent_ = peer;
                introductions_ = 0;
                introduced_ = {};
            }
            if (toPort != kWords) SayWords(peer);
            uint8_t packet[kDataHead + kLargest];
            std::memcpy(packet, kMagic, 4);
            packet[4] = kData;
            Put(packet + 5, peer, 8);
            Put(packet + 13, fromPort, 2);
            Put(packet + 15, toPort, 2);
            std::memcpy(packet + kDataHead, bytes, size);
            std::lock_guard g(socketLock_);
            return socket_ >= 0 && ::send(socket_, packet, kDataHead + size, 0) >= 0;
        }

        // Nobody is found by broadcasting: the game server pairs the players.
        bool Broadcast(uint16_t, uint16_t, const void*, size_t) override { return false; }

        bool Receive(uint16_t port, online::Datagram& out) override
        {
            std::lock_guard g(lock_);
            auto it = waiting_.find(port);
            if (it == waiting_.end() || it->second.empty()) return false;
            out = std::move(it->second.front());
            it->second.pop_front();
            return true;
        }

        bool Waiting(uint16_t port) override
        {
            std::lock_guard g(lock_);
            auto it = waiting_.find(port);
            return it != waiting_.end() && !it->second.empty();
        }

        void Introduce(const std::string& words) override
        {
            std::lock_guard g(wordsLock_);
            words_ = words.substr(0, 200);
            introductions_ = 0;
        }

        std::string Introduction() override
        {
            std::lock_guard g(wordsLock_);
            // Not what they said before the last match: their team may be another now.
            const bool now = heardFrom_ && heardFrom_ == opponent_ && Clock::now() - heardAt_ < std::chrono::seconds(60);
            return now ? heardWords_ : std::string();
        }

    private:
        // Once a second for the first half minute with an opponent: a datagram may be
        // lost, and the other phone may not have been told to listen yet.
        void SayWords(uint64_t peer)
        {
            std::string words;
            {
                std::lock_guard g(wordsLock_);
                const auto now = Clock::now();
                if (words_.empty() || introductions_ >= 30 || now - introduced_ < milliseconds(1000)) return;
                introduced_ = now;
                introductions_++;
                words = words_;
            }
            Send(peer, kWords, kWords, words.data(), words.size());
        }

        void Log(const char* text) { kernel::ProbeLog((std::string("relay: ") + text).c_str()); }

        // Resolved anew each time: a phone that went from Wi-Fi to mobile data may
        // need the server's address in another form (IPv6-only networks).
        bool Open()
        {
            addrinfo hints{}, *found = nullptr;
            hints.ai_family = AF_UNSPEC;
            hints.ai_socktype = SOCK_DGRAM;
            int fd = -1;
            if (getaddrinfo(host_.c_str(), port_.c_str(), &hints, &found) == 0)
            {
                for (addrinfo* a = found; a && fd < 0; a = a->ai_next)
                {
                    fd = ::socket(a->ai_family, a->ai_socktype, a->ai_protocol);
                    if (fd >= 0 && ::connect(fd, a->ai_addr, a->ai_addrlen) != 0) { ::close(fd); fd = -1; }
                }
                freeaddrinfo(found);
            }
            if (fd >= 0) fcntl(fd, F_SETFL, fcntl(fd, F_GETFL, 0) | O_NONBLOCK);
#ifdef SO_NET_SERVICE_TYPE
            // Ahead of downloads and updates on the phone's own Wi-Fi.
            const int type = NET_SERVICE_TYPE_RD;            // "responsive data", such as games
            if (fd >= 0) setsockopt(fd, SOL_SOCKET, SO_NET_SERVICE_TYPE, &type, sizeof type);
#endif
            std::lock_guard g(socketLock_);
            if (socket_ >= 0) ::close(socket_);
            socket_ = fd;
            return fd >= 0;
        }

        uint64_t Stamp() const
        {
            return uint64_t(std::chrono::duration_cast<std::chrono::microseconds>(Clock::now().time_since_epoch()).count());
        }

        void Hello()
        {
            uint8_t packet[37];
            std::memcpy(packet, kMagic, 4);
            packet[4] = kHello;
            Put(packet + 5, id_, 8);
            std::memcpy(packet + 13, secret_, 16);
            Put(packet + 29, Stamp(), 8);
            std::lock_guard g(socketLock_);
            if (socket_ >= 0) (void)::send(socket_, packet, sizeof packet, 0);
        }

        // How the line does during a match, twice a minute: what a delay the player
        // feels is made of. Quiet while no datagrams come.
        void NoteArrival(Clock::time_point now)
        {
            if (arrived_ != Clock::time_point{})
            {
                const auto gap = std::chrono::duration_cast<milliseconds>(now - arrived_).count();
                if (gap < 5000)
                {
                    longest_ = std::max(longest_, unsigned(gap));
                    if (gap > 100) late_++;
                }
            }
            arrived_ = now;
            arrivals_++;
        }
        void Report(Clock::time_point now)
        {
            if (now - reported_ < milliseconds(30000)) return;
            if (arrivals_ && !trips_.empty())
            {
                std::sort(trips_.begin(), trips_.end());
                char line[200];
                std::snprintf(line, sizeof line, "%u datagrams in %u s; longest wait %u ms, %u over 100 ms; server round trip %u-%u ms, middle %u",
                              arrivals_, unsigned(std::chrono::duration_cast<std::chrono::seconds>(now - reported_).count()),
                              longest_, late_, trips_.front(), trips_.back(), trips_[trips_.size() / 2]);
                Log(line);
            }
            reported_ = now;
            arrivals_ = longest_ = late_ = 0;
            trips_.clear();
        }

        void Run()
        {
            platform::SetThreadName("relay");
            platform::SetThreadAffinity(platform::ThreadAffinityRole::PerformanceCore);   // a late datagram is a late move
            reported_ = Clock::now();
            Clock::time_point heard{}, said{};
            bool reached = false;
            while (!stop_)
            {
                const auto now = Clock::now();
                if (socket_ < 0 || now - heard > kSilence)
                {
                    if (reached) Log("the server went quiet; opening the socket again");
                    reached = false;
                    heard = now;
                    if (!Open()) { std::this_thread::sleep_for(milliseconds(3000)); continue; }
                    said = {};
                }
                if (now - said >= kHelloEvery) { Hello(); said = now; }
                Report(now);
                // Only this thread replaces the socket, so it may read it unlocked.
                pollfd p{ socket_, POLLIN, 0 };
                if (::poll(&p, 1, 250) <= 0) continue;
                uint8_t packet[2048];
                ssize_t got;
                while ((got = ::recv(socket_, packet, sizeof packet, 0)) >= 0)
                {
                    if (got < 5 || std::memcmp(packet, kMagic, 4) != 0) continue;
                    if (packet[4] == kHeard && got == 13)
                    {
                        heard = Clock::now();
                        const unsigned trip = unsigned((Stamp() - Take(packet + 5, 8)) / 1000);
                        trips_.push_back(trip);
                        if (!reached)
                        {
                            char line[80];
                            std::snprintf(line, sizeof line, "the server answers in %u ms", trip);
                            Log(line);
                        }
                        reached = true;
                    }
                    else if (packet[4] == kUnknown) said = {};
                    else if (packet[4] == kData && size_t(got) >= kDataHead)
                    {
                        heard = Clock::now();
                        NoteArrival(heard);
                        online::Datagram datagram;
                        datagram.from = Take(packet + 5, 8);
                        datagram.fromPort = uint16_t(Take(packet + 13, 2));
                        datagram.toPort = uint16_t(Take(packet + 15, 2));
                        datagram.bytes.assign(packet + kDataHead, packet + got);
                        if (datagram.toPort == kWords)
                        {
                            std::lock_guard g(wordsLock_);
                            heardFrom_ = datagram.from;
                            heardAt_ = heard;
                            heardWords_.assign(datagram.bytes.begin(), datagram.bytes.end());
                            continue;
                        }
                        std::lock_guard g(lock_);
                        auto& queue = waiting_[datagram.toPort];
                        if (queue.size() >= kQueued) queue.pop_front();
                        queue.push_back(std::move(datagram));
                    }
                }
                // Nothing left (EAGAIN), or an error such as a server that is not there:
                // the wait above would come straight back, so give it a moment.
                if (p.revents & (POLLERR | POLLHUP | POLLNVAL)) std::this_thread::sleep_for(milliseconds(200));
            }
            std::lock_guard g(socketLock_);
            if (socket_ >= 0) ::close(socket_);
            socket_ = -1;
        }

        std::string host_, port_;
        uint64_t id_ = 0;
        uint8_t secret_[16]{};
        std::atomic<bool> stop_{ false };
        std::thread thread_;

        // Only the thread's own, for Report().
        Clock::time_point arrived_{}, reported_{};
        unsigned arrivals_ = 0, longest_ = 0, late_ = 0;      // milliseconds for longest_
        std::vector<unsigned> trips_;                         // milliseconds

        std::mutex wordsLock_;
        std::atomic<uint64_t> opponent_{ 0 };
        std::string words_, heardWords_;
        uint64_t heardFrom_ = 0;
        Clock::time_point introduced_{}, heardAt_{};
        int introductions_ = 0;

        std::mutex socketLock_;
        int socket_ = -1;
        std::mutex lock_;
        std::map<uint16_t, std::deque<online::Datagram>> waiting_;   // by the title's port
    };
}

std::unique_ptr<online::Service> online::MakeRelay() { return std::make_unique<Relay>(); }
