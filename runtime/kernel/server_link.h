#pragma once
// One of the title's connections to the shared game server, kept alive over a
// phone's network: when the line drops or goes silent (Wi-Fi to mobile data, a
// tunnel, the app in the background) it is opened again and carries on where it
// stopped, and the title never notices. Without this a silent line ended every
// online session with "an unexpected problem with the PES 2018 server".
//
// On the wire (the server's side is Line in pes18-server/server.py):
//   hello, both ways: "PLNK", then from the app: 16-byte token, be64 bytes received
//                     from the server: u8 1 = new, 2 = carried on, 0 = gone; be64 bytes received
//   then frames:      u8 type, be16 length, payload
//     'D' the title's or the server's bytes
//     'P' ping and 'Q' its answer, both with be64 bytes received (what the other may forget)
//     'C' the title closed the connection
// A server that doesn't know the hello stays silent; the plain bytes are used then.
#include <cstdint>
#include <functional>
#include <memory>
#include <vector>

namespace gate
{
    class ServerLink
    {
    public:
        using Dial = std::function<int()>;                 // opens a socket to the server, or -1
        using Logger = std::function<void(const char*)>;   // called on the link's thread

        // Takes over `fd`, an open socket to the server.
        static std::shared_ptr<ServerLink> Start(int fd, Dial dial, Logger log);
        virtual ~ServerLink() = default;

        virtual void Send(const uint8_t* data, size_t length) = 0;
        virtual std::vector<uint8_t> Take() = 0;   // what has arrived since the last call
        virtual bool Ended() const = 0;            // the session is over and not by Close: nothing more arrives
        virtual void Close() = 0;                  // sends what is waiting, then ends
    };
}
