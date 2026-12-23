// XNet / Winsock over host UDP sockets, enough for system link on one machine,
// or over the online service (online/service.h) when one is built in. Every
// call answers definitively rather than leave the title polling --
// single-player spins on XNetGetTitleXnAddr until the address stops being
// "pending".
//
// With a service, a player is the service's peer id. The console's XNADDR is
// opaque to the title, so the id travels inside it, and the title's sockets
// reach a peer through a stand-in address in 10.0.0.0/8 that XNetXnAddrToInAddr
// hands out, as the console's secure network layer hands out addresses of its
// own. The title's sockets are then the service's: nothing is bound on the
// host, so any number of copies can run on one machine. Datagrams to a stand-in
// address or to the broadcast address go to the service, and ones to this
// machine's own address come straight back.
#include <ppc_recomp_shared.h>
#include "kernel.h"
#include "objects.h"
#include "../guest.h"
#include "../log.h"
#include "../env.h"
#include "../platform.h"
#include "../diagnostics.h"
#include "../online/service.h"

#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <algorithm>
#include <array>
#include <deque>
#include <map>
#include <set>
#include <string>
#include <tuple>
#include "gate_server.h"
#include "objects.h"
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <mutex>
#include <thread>
#include <random>
#include <vector>
#include "trace.h"

#ifdef _WIN32
#  include <winsock2.h>
#  include <ws2tcpip.h>
   using socket_t = SOCKET;
#  define PES17_CLOSESOCKET closesocket
#else
#  include <sys/socket.h>
#  include <netinet/in.h>
#  include <arpa/inet.h>
#  include <unistd.h>
#  include <fcntl.h>
#  include <errno.h>
   using socket_t = int;
#  define INVALID_SOCKET (-1)
#  define PES17_CLOSESOCKET ::close
#endif

namespace
{
    // The title tests these as a bitfield.
    constexpr uint32_t XNET_GET_XNADDR_PENDING  = 0x00000000;
    constexpr uint32_t XNET_GET_XNADDR_STATIC   = 0x00000004;
    constexpr uint32_t XNET_GET_XNADDR_ETHERNET = 0x00000002;
    constexpr uint32_t XNET_GET_XNADDR_GATEWAY  = 0x00000020;
    constexpr uint32_t XNET_GET_XNADDR_DNS      = 0x00000040;
    constexpr uint32_t XNET_GET_XNADDR_ONLINE   = 0x00000080;

    constexpr uint32_t X_WSAENETDOWN = 10050;

    // The title's default net_port is 1000, and ports below 1024 need privileges
    // this process lacks. Everything it sends stays on the loopback, so shifting
    // the whole privileged range keeps it self-consistent.
    constexpr uint16_t kPrivilegedPortBase = 1024;
    constexpr uint16_t kPortShift = 30000;

    uint16_t ShiftPort(uint16_t networkOrderPort)
    {
        uint16_t host = ntohs(networkOrderPort);
        if (host == 0 || host >= kPrivilegedPortBase) return networkOrderPort;
        return htons(uint16_t(host + kPortShift));
    }

    uint16_t UnshiftPort(uint16_t networkOrderPort)
    {
        uint16_t host = ntohs(networkOrderPort);
        if (host < kPortShift || host >= kPortShift + kPrivilegedPortBase) return networkOrderPort;
        return htons(uint16_t(host - kPortShift));
    }

    // The title only ever hands back what it was given, so a small table keyed by
    // a synthetic descriptor is enough.
    struct Socket
    {
        socket_t host = socket_t(INVALID_SOCKET);
        uint16_t port = 0;   // the title's, as it bound it; 0 until then
        bool bound = false;
        bool datagram = false;
        uint32_t peer = 0;      // where a connected datagram socket sends, 0 for none
        uint16_t peerPort = 0;
        uint32_t event = 0;       // WSAEventSelect: the event to set, 0 for none
        uint32_t interest = 0;    // and for what, FD_*
        bool readNoted = false;   // told of what waits; again only after a receive
    };
    std::mutex g_socketLock;
    std::map<uint32_t, Socket> g_sockets;
    uint32_t g_nextSocket = 1;
    thread_local uint32_t t_lastError = 0;   // WSAGetLastError is per thread

    Socket FindSocket(uint32_t guestSocket)
    {
        std::lock_guard g(g_socketLock);
        auto it = g_sockets.find(guestSocket);
        return it == g_sockets.end() ? Socket{} : it->second;
    }

    socket_t HostSocket(uint32_t guestSocket) { return FindSocket(guestSocket).host; }

    // The guest is big-endian, so its sin_port and sin_addr already hold network
    // byte order -- copy those through untouched and translate only the address
    // family, which is a plain big-endian word.
    bool ReadSockAddr(uint32_t address, sockaddr_in& out)
    {
        auto* p = GuestPtr<uint8_t>(address);
        if (!p) return false;
        std::memset(&out, 0, sizeof out);
        out.sin_family = AF_INET;
        std::memcpy(&out.sin_port, p + 2, 2);
        out.sin_port = ShiftPort(out.sin_port);
        std::memcpy(&out.sin_addr, p + 4, 4);
        return true;
    }

    void WriteSockAddr(uint32_t address, const sockaddr_in& in)
    {
        auto* p = GuestPtr<uint8_t>(address);
        if (!p) return;
        *reinterpret_cast<be16*>(p) = AF_INET;
        uint16_t port = UnshiftPort(in.sin_port);
        std::memcpy(p + 2, &port, 2);
        std::memcpy(p + 4, &in.sin_addr, 4);
        std::memset(p + 8, 0, 8);
    }

    uint32_t LastHostError()
    {
#ifdef _WIN32
        return uint32_t(WSAGetLastError());
#else
        switch (errno)
        {
        case EWOULDBLOCK:  return 10035;   // WSAEWOULDBLOCK
        case EACCES:       return 10013;   // WSAEACCES
        case EADDRINUSE:   return 10048;   // WSAEADDRINUSE
        case EADDRNOTAVAIL:return 10049;   // WSAEADDRNOTAVAIL
        case ECONNREFUSED: return 10061;   // WSAECONNREFUSED
        case EBADF:
        case ENOTSOCK:     return 10038;   // WSAENOTSOCK
        case EINVAL:       return 10022;   // WSAEINVAL
        default:           return 10004;   // WSAEINTR
        }
#endif
    }


    struct XNADDR
    {
        be32 inaOnline;      // 0
        be32 ina;            // 4
        be16 wPortOnline;    // 8
        uint8_t abEnet[6];   // 10
        uint8_t abOnline[20];// 16
    };
    static_assert(sizeof(XNADDR) == 36, "XNADDR is 36 bytes on the console");

    constexpr uint32_t kLoopback = 0x7F000001;

    // This machine's address inside its own XNADDR while a service carries its
    // sockets: every phone would otherwise say 127.0.0.1, the same as its opponent.
    // 11.x, apart from the stand-ins (10.x) that name the others.
    uint32_t OwnAddress()
    {
        auto* service = online::Get();
        return service ? 0x0B000000 | (uint32_t(service->LocalId()) & 0x00FFFFFF) | 1 : kLoopback;
    }
    constexpr uint32_t kBroadcast = 0xFFFFFFFF;

    // A peer's id, in the part of the XNADDR the console fills in from Xbox
    // Live, behind a tag so an address that did not come from here is refused.
    constexpr uint8_t kPeerTag[4] = { 'M', 'W', '2', 'O' };

    void WritePeer(XNADDR& addr, uint64_t id)
    {
        std::memcpy(addr.abOnline, kPeerTag, 4);
        for (int i = 0; i < 8; i++) addr.abOnline[4 + i] = uint8_t(id >> (56 - 8 * i));
        // The title tells machines apart by their Ethernet address too.
        for (int i = 0; i < 6; i++) addr.abEnet[i] = uint8_t(id >> (40 - 8 * i));
        addr.abEnet[0] = (addr.abEnet[0] & 0xFE) | 0x02;   // locally administered, unicast
    }

    bool ReadPeer(const XNADDR& addr, uint64_t& id)
    {
        if (std::memcmp(addr.abOnline, kPeerTag, 4) != 0) return false;
        id = 0;
        for (int i = 0; i < 8; i++) id = (id << 8) | addr.abOnline[4 + i];
        return true;
    }

    // Every peer the title has been given an address for, both ways, and the
    // session key it named with it.
    struct Peers
    {
        std::mutex lock;
        std::map<uint64_t, uint32_t> address;
        std::map<uint32_t, uint64_t> peer;
        std::map<uint32_t, std::array<uint8_t, 8>> sessionId;
        uint32_t next = 1;
    };
    Peers g_peers;
    std::array<uint8_t, 8> g_sessionId{};   // the session this machine is in

    uint32_t StandIn(uint64_t id)
    {
        std::lock_guard g(g_peers.lock);
        auto it = g_peers.address.find(id);
        if (it != g_peers.address.end()) return it->second;
        const uint32_t address = 0x0A000000 | (g_peers.next++ & 0x00FFFFFF);
        g_peers.address[id] = address;
        g_peers.peer[address] = id;
        return address;
    }

    // PES17_TRACE_ONLINE: every datagram through the service, with the start of
    // its text -- the title's out-of-band packets begin FF FF FF FF and a word.
    void Trace(const char* what, uint64_t peer, uint16_t from, uint16_t to,
               const void* bytes, size_t size)
    {
        static const bool traced = diag::Flag("PES17_TRACE_ONLINE");
        if (!traced) return;
        char text[401];
        size_t n = 0;
        for (size_t i = 0; i < size && n + 1 < sizeof text; i++)
        {
            const uint8_t c = static_cast<const uint8_t*>(bytes)[i];
            text[n++] = (c >= 32 && c < 127) ? char(c) : '.';
        }
        text[n] = 0;
        LOGI("online: %s %012llx %u->%u %zu bytes '%s'", what, (unsigned long long)peer, from, to,
             size, text);
    }

    // What the title sends to itself while a service carries its sockets.
    struct ToSelf
    {
        std::mutex lock;
        std::map<uint16_t, std::deque<online::Datagram>> waiting;
    };
    ToSelf g_toSelf;
    constexpr size_t kSelfQueued = 512;

    // The first few datagrams each way of every pair of ports, for the log.
    void NoteDatagram(const char* what, uint32_t address, uint16_t from, uint16_t to, const void* bytes, size_t size)
    {
        if (!kernel::OnlineProbe()) return;
        static std::mutex lock;
        static std::map<std::tuple<std::string, uint32_t, uint16_t, uint16_t>, uint32_t> seen;
        uint32_t nth;
        {
            std::lock_guard g(lock);
            nth = ++seen[{ what, address, from, to }];
        }
        if (nth > 6 && nth % 5000) return;
        char line[240];
        int n = std::snprintf(line, sizeof line, "udp %s %u.%u.%u.%u %u->%u #%u, %zu bytes:", what, address >> 24,
                              (address >> 16) & 255, (address >> 8) & 255, address & 255, from, to, nth, size);
        for (size_t i = 0; i < size && i < 40; i++)
            n += std::snprintf(line + n, sizeof line - size_t(n), " %02x", static_cast<const uint8_t*>(bytes)[i]);
        kernel::ProbeLog(line);
    }

    bool PeerAt(uint32_t address, uint64_t& id)
    {
        std::lock_guard g(g_peers.lock);
        auto it = g_peers.peer.find(address);
        if (it == g_peers.peer.end()) return false;
        id = it->second;
        return true;
    }
}

void kernel::NoteSessionId(const void* id8)
{
    std::lock_guard g(g_peers.lock);
    std::memcpy(g_sessionId.data(), id8, 8);
}

// A resolved local address with no online component. Returning "pending"
// instead makes the title poll for one for ever.
void kernel::TitleXnAddr(void* out36)
{
    auto* addr = static_cast<XNADDR*>(out36);
    std::memset(addr, 0, sizeof(XNADDR));
    addr->ina = kLoopback;
    addr->inaOnline = 0;
    addr->abEnet[0] = 0x00; addr->abEnet[1] = 0x22; addr->abEnet[2] = 0x48;
    addr->abEnet[3] = 0x01; addr->abEnet[4] = 0x02; addr->abEnet[5] = 0x03;
    if (auto* service = online::Get())
    {
        WritePeer(*addr, service->LocalId());
        addr->ina = OwnAddress();
        if (kernel::OnlineProbe())
        {
            addr->inaOnline = OwnAddress();
            addr->wPortOnline = 3074;
        }
    }
}

// Signed in to Live, the address says so: the title's party refuses to add a
// player -- itself included -- whose address has no online part.
PPC_FUNC(__imp__NetDll_XNetGetTitleXnAddr)
{
    // NetDll entry points take the interface as r3.
    if (auto* addr = GuestPtr<XNADDR>(ctx.r4.u32)) kernel::TitleXnAddr(addr);
    ctx.r3.u64 = XNET_GET_XNADDR_STATIC | XNET_GET_XNADDR_ETHERNET |
                 (online::Live() || kernel::OnlineProbe() ? XNET_GET_XNADDR_GATEWAY | XNET_GET_XNADDR_DNS | XNET_GET_XNADDR_ONLINE : 0);
}

PPC_FUNC(__imp__XNetLogonGetTitleID) { ctx.r3.u64 = 0x41560817; }

PPC_FUNC(__imp__NetDll_XNetStartup)  { ctx.r3.u64 = 0; }
PPC_FUNC(__imp__NetDll_WSACleanup)   { ctx.r3.u64 = 0; }
PPC_FUNC(__imp__NetDll_WSAGetLastError) { ctx.r3.u64 = t_lastError; }

// The title reads the version words straight back out, so leaving the block
// untouched makes it report the nonsense it found there and restart itself.
PPC_FUNC(__imp__NetDll_WSAStartup)
{
#ifdef _WIN32
    // The host's Winsock too: without an online service the sockets below are
    // real ones, and every call fails until it is started.
    static const bool started = [] { WSADATA wsa; return WSAStartup(MAKEWORD(2, 2), &wsa) == 0; }();
    if (!started) { ctx.r3.u64 = X_WSAENETDOWN; return; }
#endif
    uint16_t requested = uint16_t(ctx.r4.u32);
    if (auto* data = GuestPtr<uint8_t>(ctx.r5.u32))
    {
        std::memset(data, 0, 400);
        *reinterpret_cast<be16*>(data + 0) = requested ? requested : 0x0202;   // wVersion
        *reinterpret_cast<be16*>(data + 2) = 0x0202;                           // wHighVersion
        std::snprintf(reinterpret_cast<char*>(data) + 4, 256, "pes17recomp sockets");
        std::snprintf(reinterpret_cast<char*>(data) + 261, 128, "Running");
        *reinterpret_cast<be16*>(data + 390) = 64;      // iMaxSockets
        *reinterpret_cast<be16*>(data + 392) = 1264;    // iMaxUdpDg
    }
    ctx.r3.u64 = 0;
}

// 0 means "no link", which the campaign handles: it never needs one. The
// multiplayer refuses to start any match without one -- "You must have an
// active network connection to play online or systemlink matches" -- and a
// system-link match is the only way it has of reaching a map, so that build
// reports a 100 Mb/s full-duplex link. PES17_NET_LINK=0|1 overrides either.
namespace
{
    bool EthernetLinkUp()
    {
        static const bool up = [] {
#ifdef PES17_TITLE_MP
            bool value = true;
#else
            bool value = false;
#endif
            if (env::Text("PES17_NET_LINK")) value = env::Flag("PES17_NET_LINK");
            return value;
        }();
        return up;
    }
    constexpr uint32_t XNET_ETHERNET_LINK_ACTIVE = 1, XNET_ETHERNET_LINK_100MBPS = 2,
                       XNET_ETHERNET_LINK_FULL_DUPLEX = 8;
}
PPC_FUNC(__imp__NetDll_XNetGetEthernetLinkStatus)
{
    ctx.r3.u64 = EthernetLinkUp()
        ? (XNET_ETHERNET_LINK_ACTIVE | XNET_ETHERNET_LINK_100MBPS | XNET_ETHERNET_LINK_FULL_DUPLEX) : 0;
}

PPC_FUNC(__imp__NetDll_XNetRandom)
{
    uint32_t length = ctx.r5.u32;
    if (auto* p = GuestPtr<uint8_t>(ctx.r4.u32))
    {
        thread_local std::mt19937 rng{ std::random_device{}() };
        for (uint32_t i = 0; i < length; i++) p[i] = uint8_t(rng());
    }
    ctx.r3.u64 = 0;
}

// (xnet, XNADDR*, XNKID*, IN_ADDR* out). How the title reaches a host it
// found: the address names the peer, and this machine's own is the loopback,
// which the host's sockets carry.
PPC_FUNC(__imp__NetDll_XNetXnAddrToInAddr)
{
    auto* service = online::Get();
    const auto* addr = GuestPtr<XNADDR>(ctx.r4.u32);
    auto* out = GuestPtr<be32>(ctx.r6.u32);
    uint64_t id;
    if (!service || !addr || !out || !ReadPeer(*addr, id))
    {
        kernel::ProbeLog("XNetXnAddrToInAddr: an address without a number of ours");
        ctx.r3.u64 = X_WSAENETDOWN;
        return;
    }
    const uint32_t address = id == service->LocalId() ? kLoopback : StandIn(id);
    if (const auto* kid = GuestPtr<uint8_t>(ctx.r5.u32))
    {
        std::lock_guard g(g_peers.lock);
        std::memcpy(g_peers.sessionId[address].data(), kid, 8);
    }
    *out = address;
    ctx.r3.u64 = 0;
    char line[96];
    std::snprintf(line, sizeof line, "XNetXnAddrToInAddr: %s is %08x", address == kLoopback ? "this phone" : "the other", address);
    kernel::ProbeLog(line);
}

// (xnet, IN_ADDR, XNADDR* out, XNKID* out). Who a datagram came from.
PPC_FUNC(__imp__NetDll_XNetInAddrToXnAddr)
{
    auto* service = online::Get();
    const uint32_t address = ctx.r4.u32;
    auto* addr = GuestPtr<XNADDR>(ctx.r5.u32);
    uint64_t id = 0;
    const bool self = address == kLoopback;
    if (!service || !addr || !(self || PeerAt(address, id))) { ctx.r3.u64 = X_WSAENETDOWN; return; }
    kernel::TitleXnAddr(addr);
    if (!self)
    {
        WritePeer(*addr, id);
        addr->ina = address;
    }
    if (auto* kid = GuestPtr<uint8_t>(ctx.r6.u32))
    {
        std::lock_guard g(g_peers.lock);
        auto it = g_peers.sessionId.find(address);
        std::memcpy(kid, it != g_peers.sessionId.end() ? it->second.data() : g_sessionId.data(), 8);
    }
    ctx.r3.u64 = 0;
}

// The service is already a connection to everyone it can name.
PPC_FUNC(__imp__NetDll_XNetConnect)
{
    ctx.r3.u64 = online::Get() ? 0 : X_WSAENETDOWN;
}
PPC_FUNC(__imp__NetDll_XNetGetConnectStatus)  { ctx.r3.u64 = 2; }   // XNET_CONNECT_STATUS_CONNECTED
PPC_FUNC(__imp__NetDll_XNetUnregisterInAddr)  { ctx.r3.u64 = 0; }

// Xbox Live's own servers, which nothing here stands in for.
// (xnc, ina, serviceId, out): the title names a Live service by number.
PPC_FUNC(__imp__NetDll_XNetServerToInAddr)
{
    char line[96];
    std::snprintf(line, sizeof line, "XNetServerToInAddr %08x service %08x", ctx.r4.u32, ctx.r5.u32);
    kernel::ProbeLog(line);
    if (kernel::OnlineProbe())
    {
        // The probe's stand-in title server: the address it is reached by is
        // the address itself, so the title goes on to connect and the connect
        // line in the log names the port.
        if (auto* out = GuestPtr<be32>(ctx.r6.u32)) *out = ctx.r4.u32;
        ctx.r3.u64 = 0;
        return;
    }
    ctx.r3.u64 = X_WSAENETDOWN;
}
PPC_FUNC(__imp__NetDll_XNetXnAddrToMachineId) { ctx.r3.u64 = X_WSAENETDOWN; }

// (xnet, flags, event, XNQOS** out). Signed in to Live, the title measures its
// line to Live's own service once it is told the connection is up; there is no
// such service, and nothing here stands between the players, so the answer is
// one probe, complete, with a short round trip and a wide line. Its opponents
// (XNetQosLookup) get the same.
//
// XNQOS { cxnqos, cxnqosPending, XNQOSINFO[1] }; XNQOSINFO { bFlags, bReserved,
// cProbesXmit, cProbesRecv, cbData, pbData, wRttMin, wRttMed, dwUpBps, dwDnBps }.
namespace
{
    // An answer for `count` lines, or 0 when the guest has no memory left.
    uint32_t GoodQos(uint32_t count, uint32_t event)
    {
        const uint32_t size = 8 + 24 * count;
        const uint32_t qos = kernel::AllocateGuest(size, 16);
        if (!qos) return 0;
        auto* p = GuestPtr<uint8_t>(qos);
        std::memset(p, 0, size);
        *reinterpret_cast<be32*>(p + 0) = count;                 // cxnqos
        for (uint32_t i = 0; i < count; i++)
        {
            uint8_t* info = p + 8 + 24 * i;
            info[0] = 0x01 | 0x02 | 0x10;                        // COMPLETE | TARGETCONTACTED | PARTIALCOMPLETE
            *reinterpret_cast<be16*>(info + 2) = 1;              // probes sent
            *reinterpret_cast<be16*>(info + 4) = 1;              // and answered
            *reinterpret_cast<be16*>(info + 12) = 10;            // ms
            *reinterpret_cast<be16*>(info + 14) = 10;
            *reinterpret_cast<be32*>(info + 16) = 100000000;     // bits a second, up
            *reinterpret_cast<be32*>(info + 20) = 100000000;     // and down
        }
        if (event)
            if (auto signal = kernel::LookupHandleAs<kernel::Event>(event)) signal->Set();
        return qos;
    }
}

// (xnet, count, XNADDR**, XNKID**, XNKEY**, servers, IN_ADDR*, serviceIds; on the
// stack: probes, bits a second, flags, event, XNQOS** out).
PPC_FUNC(__imp__NetDll_XNetQosLookup)
{
    const auto* stack = GuestPtr<uint8_t>(ctx.r1.u32 + 0x54);   // 8 bytes an argument
    const uint32_t count = ctx.r4.u32 + ctx.r8.u32;
    const uint32_t event = *reinterpret_cast<const be32*>(stack + 3 * 8);
    auto* out = GuestPtr<be32>(*reinterpret_cast<const be32*>(stack + 4 * 8));
    char line[96];
    std::snprintf(line, sizeof line, "XNetQosLookup of %u, event %08x", count, event);
    kernel::ProbeLog(line);
    const uint32_t qos = out && count && count <= 64 && online::Get() ? GoodQos(count, event) : 0;
    if (!qos) { ctx.r3.u64 = X_WSAENETDOWN; return; }
    *out = qos;
    ctx.r3.u64 = 0;
}

PPC_FUNC(__imp__NetDll_XNetQosServiceLookup)
{
    auto* out = GuestPtr<be32>(ctx.r6.u32);
    {
        char line[96];
        std::snprintf(line, sizeof line, "XNetQosServiceLookup flags %08x event %08x", ctx.r4.u32, ctx.r5.u32);
        kernel::ProbeLog(line);
    }
    if (!(online::Live() || kernel::OnlineProbe()) || !out) { ctx.r3.u64 = X_WSAENETDOWN; return; }
    const uint32_t qos = GoodQos(1, ctx.r5.u32);
    if (!qos) { ctx.r3.u64 = X_WSAENETDOWN; return; }
    *out = qos;
    ctx.r3.u64 = 0;
}

// (xnet, XNQOS*): what a lookup handed out.
PPC_FUNC(__imp__NetDll_XNetQosRelease)
{
    if (ctx.r4.u32) kernel::FreeGuest(ctx.r4.u32);
    ctx.r3.u64 = 0;
}
// A host offering its session's details to machines that probe it before
// joining. Nothing probes: invitations and the party's own join do not.
PPC_FUNC(__imp__NetDll_XNetQosListen)         { ctx.r3.u64 = 0; }

// Even offline single-player binds a local UDP port and talks to itself over
// it, and refuses to start if that fails.
PPC_FUNC(__imp__NetDll_socket)
{
    const bool stream = ctx.r5.u32 == 1;
    socket_t s = ::socket(AF_INET, stream ? SOCK_STREAM : SOCK_DGRAM, 0);
    if (s == socket_t(INVALID_SOCKET)) { t_lastError = LastHostError(); ctx.r3.u64 = uint32_t(-1); return; }

    std::lock_guard g(g_socketLock);
    uint32_t handle = g_nextSocket++;
    g_sockets[handle] = Socket{ s };
    g_sockets[handle].datagram = !stream;
    ctx.r3.u64 = handle;
}

PPC_FUNC(__imp__NetDll_closesocket)
{
    std::lock_guard g(g_socketLock);
    auto it = g_sockets.find(ctx.r4.u32);
    if (it != g_sockets.end()) { PES17_CLOSESOCKET(it->second.host); g_sockets.erase(it); }
    gate::Closed(ctx.r4.u32);
    ctx.r3.u64 = 0;
}

namespace
{
    // Probe sockets "connected" to a stand-in title server.
    std::mutex g_probeLock;
    std::set<uint32_t> g_probeSockets;
    void ProbeConnected(uint32_t socket) { std::lock_guard g(g_probeLock); g_probeSockets.insert(socket); }
    bool IsProbeSocket(uint32_t socket) { std::lock_guard g(g_probeLock); return g_probeSockets.count(socket) != 0; }
}

// A port for a socket that asked for none, with the service carrying them.
// Called with g_socketLock held.
namespace
{
    uint16_t FreePort()
    {
        static uint16_t next = 49152;
        const uint16_t port = next;
        next = next == 65535 ? 49152 : uint16_t(next + 1);
        return port;
    }
}

// (socket, address, length*): the title asks which port it got.
PPC_FUNC(__imp__NetDll_getsockname)
{
    const Socket socket = FindSocket(ctx.r4.u32);
    if (socket.host == socket_t(INVALID_SOCKET)) { t_lastError = 10038; ctx.r3.u64 = uint32_t(-1); return; }
    sockaddr_in name{};
    name.sin_family = AF_INET;
    if (online::Get() || IsProbeSocket(ctx.r4.u32))
    {
        name.sin_addr.s_addr = htonl(OwnAddress());
        name.sin_port = htons(socket.port);
    }
    else
    {
        socklen_t length = sizeof name;
        if (::getsockname(socket.host, reinterpret_cast<sockaddr*>(&name), &length) != 0)
        { t_lastError = LastHostError(); ctx.r3.u64 = uint32_t(-1); return; }
    }
    WriteSockAddr(ctx.r5.u32, name);
    if (auto* length = GuestPtr<be32>(ctx.r6.u32)) *length = 16;
    ctx.r3.u64 = 0;
}

PPC_FUNC(__imp__NetDll_bind)
{
    socket_t s = HostSocket(ctx.r4.u32);
    sockaddr_in addr{};
    if (s == socket_t(INVALID_SOCKET) || !ReadSockAddr(ctx.r5.u32, addr))
    { t_lastError = 10022; ctx.r3.u64 = uint32_t(-1); return; }

    bool bound = true;
    if (!online::Get() && ::bind(s, reinterpret_cast<sockaddr*>(&addr), sizeof addr) != 0)
    {
        t_lastError = LastHostError();
        // Another copy on this machine has the port, which no console ever
        // finds: the title takes a failed bind for a fatal error and starts
        // itself again, into the same failure. The socket stays unbound
        // instead, and this copy plays without a network: it hears nothing
        // sent to the port. Two copies on one machine need an online service
        // (lan), which gives each its own.
        if (t_lastError != 10048) { ctx.r3.u64 = uint32_t(-1); return; }
        LOGW("net: port %u is taken by another copy of the game on this machine; this copy has no network",
             unsigned(ntohs(UnshiftPort(addr.sin_port))));
        bound = false;
    }
    {
        std::lock_guard g(g_socketLock);
        Socket& socket = g_sockets[ctx.r4.u32];
        socket.port = ntohs(UnshiftPort(addr.sin_port));
        if (!socket.port && online::Get()) socket.port = FreePort();
        socket.bound = bound;
        if (socket.datagram && kernel::OnlineProbe())
        {
            char line[64];
            std::snprintf(line, sizeof line, "udp socket %u on port %u", ctx.r4.u32, socket.port);
            kernel::ProbeLog(line);
        }
    }
    ctx.r3.u64 = 0;
}

PPC_FUNC(__imp__NetDll_connect)
{
    socket_t s = HostSocket(ctx.r4.u32);
    sockaddr_in addr{};
    if (s == socket_t(INVALID_SOCKET) || !ReadSockAddr(ctx.r5.u32, addr))
    { t_lastError = 10022; ctx.r3.u64 = uint32_t(-1); return; }
    {
        const uint32_t ip = ntohl(addr.sin_addr.s_addr);
        char line[96];
        std::snprintf(line, sizeof line, "connect to %u.%u.%u.%u:%u", ip >> 24, (ip >> 16) & 255, (ip >> 8) & 255, ip & 255,
                      ntohs(addr.sin_port));
        kernel::ProbeLog(line);
        if (kernel::OnlineProbe())
        {
            // A probe stand-in title server (10.126.x.x): the connection
            // "succeeds" with nobody behind it, so the title goes on to send
            // its first message, which NetDll_send logs.
            if ((ip >> 16) == 0x0A7E && !FindSocket(ctx.r4.u32).datagram) { ProbeConnected(ctx.r4.u32); gate::Connected(ctx.r4.u32); ctx.r3.u64 = 0; return; }
            // A datagram socket only notes where it sends from now on.
            std::lock_guard g(g_socketLock);
            if (auto it = g_sockets.find(ctx.r4.u32); online::Get() && it != g_sockets.end() && it->second.datagram)
            {
                it->second.peer = ip;
                it->second.peerPort = ntohs(UnshiftPort(addr.sin_port));
                ctx.r3.u64 = 0;
                return;
            }
            t_lastError = 10061; ctx.r3.u64 = uint32_t(-1); return;   // refused: no servers
        }
    }
    // Only the socket for Xbox Live's servers connects, and there are none.
    if (online::Get()) { t_lastError = 10061; ctx.r3.u64 = uint32_t(-1); return; }
    ctx.r3.u64 = ::connect(s, reinterpret_cast<sockaddr*>(&addr), sizeof addr) == 0 ? 0 : uint32_t(-1);
    if (ctx.r3.u64) t_lastError = LastHostError();
}

PPC_FUNC(__imp__NetDll_ioctlsocket)
{
    // Only FIONBIO is used.
    socket_t s = HostSocket(ctx.r4.u32);
    if (s == socket_t(INVALID_SOCKET)) { t_lastError = 10038; ctx.r3.u64 = uint32_t(-1); return; }

    constexpr uint32_t kFionbio = 0x8004667E;
    if (ctx.r5.u32 == kFionbio)
    {
        uint32_t nonBlocking = 0;
        if (auto* p = GuestPtr<be32>(ctx.r6.u32)) nonBlocking = *p;
#ifdef _WIN32
        u_long value = nonBlocking;
        ioctlsocket(s, FIONBIO, &value);
#else
        int flags = fcntl(s, F_GETFL, 0);
        fcntl(s, F_SETFL, nonBlocking ? (flags | O_NONBLOCK) : (flags & ~O_NONBLOCK));
#endif
    }
    ctx.r3.u64 = 0;
}

PPC_FUNC(__imp__NetDll_setsockopt)
{
    // The title sets broadcast and buffer sizes; accepting them is enough.
    ctx.r3.u64 = 0;
}

// The title's datagrams with a service carrying its sockets.
namespace
{
    // Like UDP, a datagram that could not go is lost, not an error.
    void SendDatagram(uint32_t handle, uint32_t to, uint16_t port, const char* buffer, uint32_t size)
    {
        auto* service = online::Get();
        uint16_t from;
        {
            std::lock_guard g(g_socketLock);
            auto it = g_sockets.find(handle);
            if (it == g_sockets.end()) return;
            if (!it->second.port) { it->second.port = FreePort(); it->second.bound = true; }
            from = it->second.port;
        }
        uint64_t peer;
        if (to == kBroadcast)
        {
            service->Broadcast(from, port, buffer, size);
            Trace("broadcast", 0, from, port, buffer, size);
            NoteDatagram("broadcast", to, from, port, buffer, size);
        }
        else if (PeerAt(to, peer))
        {
            service->Send(peer, from, port, buffer, size);
            Trace("send", peer, from, port, buffer, size);
            NoteDatagram("to", to, from, port, buffer, size);
        }
        else if (to == kLoopback || to == OwnAddress())
        {
            online::Datagram datagram;
            datagram.fromPort = from;
            datagram.toPort = port;
            datagram.bytes.assign(buffer, buffer + size);
            std::lock_guard g(g_toSelf.lock);
            auto& queue = g_toSelf.waiting[port];
            if (queue.size() < kSelfQueued) queue.push_back(std::move(datagram));
        }
        else
        {
            Trace("dropped, no such peer", 0, from, port, buffer, size);
            NoteDatagram("to nobody", to, from, port, buffer, size);
        }
    }

    // The next one that arrived for a port of the title's; `self` when it was its own.
    bool NextDatagram(uint16_t port, online::Datagram& datagram, bool& self)
    {
        {
            std::lock_guard g(g_toSelf.lock);
            auto it = g_toSelf.waiting.find(port);
            if (it != g_toSelf.waiting.end() && !it->second.empty())
            {
                datagram = std::move(it->second.front());
                it->second.pop_front();
                self = true;
                return true;
            }
        }
        if (!port || !online::Get()->Receive(port, datagram)) return false;
        Trace("receive", datagram.from, datagram.fromPort, datagram.toPort, datagram.bytes.data(), datagram.bytes.size());
        NoteDatagram("from", StandIn(datagram.from), datagram.fromPort, datagram.toPort, datagram.bytes.data(),
                     datagram.bytes.size());
        return true;
    }

    // Whether NextDatagram has one for this socket.
    bool DatagramWaiting(uint32_t handle)
    {
        const Socket socket = FindSocket(handle);
        if (!socket.datagram || !socket.port || !online::Get()) return false;
        {
            std::lock_guard g(g_toSelf.lock);
            auto it = g_toSelf.waiting.find(socket.port);
            if (it != g_toSelf.waiting.end() && !it->second.empty()) return true;
        }
        return online::Get()->Waiting(socket.port);
    }

    // ---- Events set when a socket has something to read. The title's match
    // connection sleeps on them instead of asking select(). As in Winsock the
    // event is set once for what waits, and again only after a receive.
    constexpr uint32_t kFdRead = 1, kFdWrite = 2;
    std::condition_variable g_selected;   // with g_socketLock

    void ReceivedFrom(uint32_t handle)
    {
        std::lock_guard g(g_socketLock);
        if (auto it = g_sockets.find(handle); it != g_sockets.end()) it->second.readNoted = false;
    }

    void WatchSockets()
    {
        platform::SetThreadAffinity(platform::ThreadAffinityRole::PerformanceCore);
        std::vector<std::pair<uint32_t, uint32_t>> watched;   // socket, event
        for (;;)
        {
            watched.clear();
            bool any = false;
            {
                std::unique_lock g(g_socketLock);
                for (const auto& [handle, socket] : g_sockets)
                {
                    if (!socket.event || !(socket.interest & kFdRead)) continue;
                    any = true;
                    if (!socket.readNoted) watched.push_back({ handle, socket.event });
                }
                if (!any) { g_selected.wait(g); continue; }
            }
            for (const auto& [handle, event] : watched)
            {
                if (!(IsProbeSocket(handle) ? gate::Readable(handle) : DatagramWaiting(handle))) continue;
                {
                    std::lock_guard g(g_socketLock);
                    auto it = g_sockets.find(handle);
                    if (it == g_sockets.end() || it->second.event != event) continue;
                    it->second.readNoted = true;
                }
                if (auto object = kernel::LookupHandleAs<kernel::Event>(event)) object->Set("sockets");
            }
            std::this_thread::sleep_for(std::chrono::milliseconds(1));
        }
    }
}

// Manual-reset, as WSACreateEvent's are.
PPC_FUNC(__imp__NetDll_WSACreateEvent)
{
    ctx.r3.u64 = kernel::InsertHandle(std::make_shared<kernel::Event>(), "sockets", uint32_t(ctx.lr));
}

PPC_FUNC(__imp__NetDll_WSACloseEvent)
{
    const uint32_t event = ctx.r3.u32;
    {
        std::lock_guard g(g_socketLock);
        for (auto& [handle, socket] : g_sockets)
            if (socket.event == event) socket.event = socket.interest = 0;
    }
    ctx.r3.u64 = kernel::CloseHandle(event) ? 1 : 0;
}

PPC_FUNC(__imp__NetDll_WSAResetEvent)
{
    auto event = kernel::LookupHandleAs<kernel::Event>(ctx.r3.u32);
    if (event) event->Reset();
    ctx.r3.u64 = event ? 1 : 0;
}

// (xnc, socket, event, FD_* mask); a mask of 0 takes the event away.
PPC_FUNC(__imp__NetDll_WSAEventSelect)
{
    static std::once_flag started;
    std::call_once(started, [] { std::thread(WatchSockets).detach(); });
    const uint32_t handle = ctx.r4.u32, event = ctx.r5.u32, interest = ctx.r6.u32;
    {
        std::lock_guard g(g_socketLock);
        auto it = g_sockets.find(handle);
        if (it == g_sockets.end()) { t_lastError = 10038; ctx.r3.u64 = uint32_t(-1); return; }
        it->second.event = interest ? event : 0;
        it->second.interest = interest;
        it->second.readNoted = false;
    }
    g_selected.notify_all();
    // Every socket here can always take more to send.
    if (interest & kFdWrite)
        if (auto object = kernel::LookupHandleAs<kernel::Event>(event)) object->Set("sockets");
    if (kernel::OnlineProbe())
    {
        static std::atomic<uint32_t> logged{ 0 };
        if (logged++ < 24)
        {
            char line[80];
            std::snprintf(line, sizeof line, "socket %u: event %08x for %x", handle, event, interest);
            kernel::ProbeLog(line);
        }
    }
    ctx.r3.u64 = 0;
}

// (count, events, wait for all, milliseconds, alertable)
PPC_FUNC(__imp__NetDll_WSAWaitForMultipleEvents)
{
    const uint32_t count = ctx.r3.u32, milliseconds = ctx.r6.u32;
    const auto* events = GuestPtr<be32>(ctx.r4.u32);
    if (!count || count > 64 || !events) { t_lastError = 10022; ctx.r3.u64 = uint32_t(-1); return; }
    std::vector<std::shared_ptr<kernel::Event>> keep;
    std::vector<kernel::Dispatcher*> objects;
    for (uint32_t i = 0; i < count; i++)
    {
        auto event = kernel::LookupHandleAs<kernel::Event>(events[i]);
        if (!event) { t_lastError = 6; ctx.r3.u64 = uint32_t(-1); return; }   // WSA_INVALID_HANDLE
        objects.push_back(event.get());
        keep.push_back(std::move(event));
    }
    const int64_t timeout = -int64_t(milliseconds) * 10000;
    ctx.r3.u64 = kernel::Wait(objects.data(), count, ctx.r5.u32 != 0, milliseconds == 0xFFFFFFFF ? nullptr : &timeout);
}

PPC_FUNC(__imp__NetDll_WSASetLastError) { t_lastError = ctx.r3.u32; }

// (xnc, socket, address, length*): where a connected datagram socket sends.
PPC_FUNC(__imp__NetDll_getpeername)
{
    const Socket socket = FindSocket(ctx.r4.u32);
    if (IsProbeSocket(ctx.r4.u32)) { ctx.r3.u64 = 0; return; }   // the stand-in server: connected, no address
    if (!socket.peer) { t_lastError = 10057; ctx.r3.u64 = uint32_t(-1); return; }   // WSAENOTCONN
    sockaddr_in name{};
    name.sin_family = AF_INET;
    name.sin_addr.s_addr = htonl(socket.peer);
    name.sin_port = htons(socket.peerPort);
    WriteSockAddr(ctx.r5.u32, name);
    if (auto* length = GuestPtr<be32>(ctx.r6.u32)) *length = 16;
    ctx.r3.u64 = 0;
}

// (socket, buffer, length, flags, to, toLength)
PPC_FUNC(__imp__NetDll_sendto)
{
    const Socket socket = FindSocket(ctx.r4.u32);
    socket_t s = socket.host;
    sockaddr_in addr{};
    if (s == socket_t(INVALID_SOCKET) || !ReadSockAddr(ctx.r8.u32, addr))
    { t_lastError = 10022; ctx.r3.u64 = uint32_t(-1); return; }

    auto* buffer = GuestPtr<const char>(ctx.r5.u32);
    if (!socket.bound && !online::Get())
    {
        ctx.r3.u64 = ctx.r6.u32;
        return;
    }
    if (online::Get())
    {
        SendDatagram(ctx.r4.u32, ntohl(addr.sin_addr.s_addr), ntohs(UnshiftPort(addr.sin_port)), buffer, ctx.r6.u32);
        ctx.r3.u64 = ctx.r6.u32;
        return;
    }
    ssize_t sent = ::sendto(s, buffer, ctx.r6.u32, 0,
                            reinterpret_cast<sockaddr*>(&addr), sizeof addr);
    if (sent < 0) { t_lastError = LastHostError(); ctx.r3.u64 = uint32_t(-1); return; }
    ctx.r3.u64 = uint32_t(sent);
}

PPC_FUNC(__imp__NetDll_recvfrom)
{
    ReceivedFrom(ctx.r4.u32);
    const Socket socket = FindSocket(ctx.r4.u32);
    socket_t s = socket.host;
    if (s == socket_t(INVALID_SOCKET)) { t_lastError = 10038; ctx.r3.u64 = uint32_t(-1); return; }

    if (!socket.bound && !online::Get())
    {
        t_lastError = 10035;   // WSAEWOULDBLOCK: the socket is unbound, so no incoming data
        ctx.r3.u64 = uint32_t(-1);
        return;
    }

    if (online::Get())
    {
        online::Datagram datagram;
        bool self = false;
        if (!NextDatagram(socket.port, datagram, self))
        {
            t_lastError = 10035;   // WSAEWOULDBLOCK: the title's sockets never block
            ctx.r3.u64 = uint32_t(-1);
            return;
        }
        const uint32_t got = std::min<uint32_t>(uint32_t(datagram.bytes.size()), ctx.r6.u32);
        std::memcpy(GuestPtr<char>(ctx.r5.u32), datagram.bytes.data(), got);
        if (ctx.r8.u32)
        {
            sockaddr_in from{};
            from.sin_family = AF_INET;
            from.sin_addr.s_addr = htonl(self ? kLoopback : StandIn(datagram.from));
            from.sin_port = htons(datagram.fromPort);
            WriteSockAddr(ctx.r8.u32, from);
        }
        ctx.r3.u64 = got;
        return;
    }

    // Through a buffer of our own, as file reads are: the kernel fails a
    // receive into a page the GPU's shadow has made read-only.
    thread_local std::vector<char> bounce;
    if (bounce.size() < ctx.r6.u32) bounce.resize(ctx.r6.u32);
    sockaddr_in from{};
    socklen_t fromLength = sizeof from;
    ssize_t got = ::recvfrom(s, bounce.data(), ctx.r6.u32, 0,
                             reinterpret_cast<sockaddr*>(&from), &fromLength);
    if (got < 0) { t_lastError = LastHostError(); ctx.r3.u64 = uint32_t(-1); return; }
    std::memcpy(GuestPtr<char>(ctx.r5.u32), bounce.data(), size_t(got));
    if (ctx.r8.u32) WriteSockAddr(ctx.r8.u32, from);
    ctx.r3.u64 = uint32_t(got);
}

PPC_FUNC(__imp__NetDll_inet_addr)
{
    std::string text = GuestAnsi(ctx.r3.u32);
    in_addr addr{};
    if (text.empty() || inet_pton(AF_INET, text.c_str(), &addr) != 1)
    { ctx.r3.u64 = uint32_t(-1); return; }
    uint32_t network;
    std::memcpy(&network, &addr, 4);
    // The guest wants network byte order as a big-endian word, the same byte
    // sequence -- swap so the be32 store puts it back.
    ctx.r3.u64 = __builtin_bswap32(network);
}


// ---- TCP: only the online probe uses these. Without it they answer as the
// generated stubs did (0); with it, a socket connected to a stand-in title
// server takes everything sent (logged in hex and text), never has anything to
// read, and is always writable.

// (xnc, socket, buffer, length, flags)
PPC_FUNC(__imp__NetDll_send)
{
    const uint32_t socket = ctx.r4.u32, buffer = ctx.r5.u32, length = ctx.r6.u32;
    if (const Socket datagrams = FindSocket(socket); datagrams.peer && online::Get())
    {
        if (const char* p = GuestPtr<const char>(buffer)) SendDatagram(socket, datagrams.peer, datagrams.peerPort, p, length);
        ctx.r3.u64 = length;
        return;
    }
    if (!kernel::OnlineProbe() || !IsProbeSocket(socket)) { ctx.r3.u64 = 0; return; }
    if (const uint8_t* p = GuestPtr<const uint8_t>(buffer)) gate::Sent(socket, p, length);
    ctx.r3.u64 = length;
}

// (xnc, socket, buffer, length, flags)
PPC_FUNC(__imp__NetDll_recv)
{
    ReceivedFrom(ctx.r4.u32);
    if (const Socket datagrams = FindSocket(ctx.r4.u32); datagrams.peer && online::Get())
    {
        online::Datagram datagram;
        bool self = false;
        auto* to = GuestPtr<char>(ctx.r5.u32);
        if (!to || !NextDatagram(datagrams.port, datagram, self))
        { t_lastError = 10035; ctx.r3.u64 = uint32_t(-1); return; }
        const uint32_t got = std::min<uint32_t>(uint32_t(datagram.bytes.size()), ctx.r6.u32);
        std::memcpy(to, datagram.bytes.data(), got);
        ctx.r3.u64 = got;
        return;
    }
    if (!kernel::OnlineProbe() || !IsProbeSocket(ctx.r4.u32)) { ctx.r3.u64 = 0; return; }
    uint8_t* out = GuestPtr<uint8_t>(ctx.r5.u32);
    const int n = out ? gate::Receive(ctx.r4.u32, out, ctx.r6.u32) : -1;
    if (n < 0) { t_lastError = 10035; ctx.r3.u64 = uint32_t(-1); return; }   // WSAEWOULDBLOCK
    ctx.r3.u64 = uint32_t(n);
}

namespace
{
    // The console's fd_set: { u_int fd_count; SOCKET fd_array[64]; }, big-endian.
    uint32_t FdCount(uint32_t set) { return set ? uint32_t(*GuestPtr<be32>(set)) : 0; }
}

// (xnc, nfds, readfds, writefds, exceptfds, timeout)
PPC_FUNC(__imp__NetDll_select)
{
    if (!kernel::OnlineProbe()) { ctx.r3.u64 = 0; return; }
    const uint32_t readfds = ctx.r5.u32, writefds = ctx.r6.u32, exceptfds = ctx.r7.u32;
    // Readable: the probe sockets the stand-in server has an answer queued on, and
    // the datagram sockets the service has something for.
    uint32_t readable = 0;
    if (readfds)
    {
        const uint32_t count = std::min<uint32_t>(FdCount(readfds), 64);
        for (uint32_t i = 0; i < count; ++i)
        {
            const uint32_t socket = GuestPtr<be32>(readfds)[1 + i];
            if (IsProbeSocket(socket) ? gate::Readable(socket) : DatagramWaiting(socket)) GuestPtr<be32>(readfds)[1 + readable++] = socket;
        }
        *GuestPtr<be32>(readfds) = readable;
    }
    if (exceptfds) *GuestPtr<be32>(exceptfds) = 0;
    ctx.r3.u64 = FdCount(writefds) + readable;
}

// (socket, set)
PPC_FUNC(__imp__NetDll___WSAFDIsSet)
{
    const uint32_t socket = ctx.r3.u32, set = ctx.r4.u32;
    const uint32_t count = std::min<uint32_t>(FdCount(set), 64);
    uint32_t found = 0;
    for (uint32_t i = 0; i < count && !found; ++i)
        if (uint32_t(GuestPtr<be32>(set)[1 + i]) == socket) found = 1;
    ctx.r3.u64 = found;
}
