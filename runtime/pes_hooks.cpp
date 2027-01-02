// Hooks that make PES 2017 behave on a phone (as opposed to pes_debug.cpp's probes).
#include <ppc_recomp_shared.h>
#include "title.h"
#include "guest.h"
#include "log.h"
#include "crash.h"
#include "kernel/kernel.h"
#include "kernel/gate_server.h"
#include "online/service.h"
#include "cpk_watch.h"
#include "pc_model.h"
#include "guest_memory.h"
#include "run.h"
#include <ppc_config.h>
#include <algorithm>
#include <cmath>
#include <cstring>
#include <cstdio>
#include <filesystem>
#include <fstream>
#include <mutex>
#include <set>
#include <unordered_map>
#include <string>
#include <vector>
#include "gpu/gpu.h"
#include <atomic>
#include <chrono>
#include <thread>

// D3D's fence poll (sub_82417C38; r3 -> { device, ?, last-seen retired, time }).
// It answers "still waiting" (1) until the word at [*(device+11024)] -- written by
// the command processor's end-of-pipe event -- reaches the fence, and the caller
// loops straight back into it. On the console that spin is free; here it ran the
// main thread at 100% of a big core, 40% of it in clock_gettime for the title's
// own timeout arithmetic, to wait out the 16 ms the GPU needs for a frame. When
// the answer is "still waiting", give the processor away first: the GPU thread
// that will move the word gets it, and the phone stays cool.
GUEST_HOOK(82417C38)
{
    GUEST_ORIG(82417C38)(ctx, base);
    if (ctx.r3.u32 == 1)
    {
        // A yield costs a syscall; a very short sleep lets the core idle. Short
        // enough that the frame is not delayed by it (the fence moves in ms).
        std::this_thread::sleep_for(std::chrono::microseconds(100));
    }
}

// zlib's inflate (r3 -> z_stream { next_in, avail_in, total_in, next_out, avail_out,
// total_out }), as the title's file loader calls it, in one go for the whole file. The
// 26/27 pack has some seventy player models saved for the PC; the title read their
// little-endian tables as its own, wrote vertices far past their block, and crashed a
// little later in whatever had been there (player reports 25, 26, 34 and 36). They are
// turned into the title's byte order here, before anything reads them.
GUEST_HOOK(8257A3B8)
{
    const uint32_t stream = ctx.r3.u32;
    GUEST_ORIG(8257A3B8)(ctx, base);
    if (ctx.r3.s32 != 1) return;   // Z_STREAM_END
    const uint32_t size = *GuestPtr<be32>(stream + 20);
    const uint32_t data = *GuestPtr<be32>(stream + 12) - size;
    if (size < 0x50 || std::memcmp(GuestPtr<uint8_t>(data), "MODEL", 6) != 0) return;
    const PcModel result = ConvertPcModel(GuestPtr<uint8_t>(data), size);
    if (result == PcModel::NotOne) return;
    static std::atomic<int> told{ 0 };
    if (told++ < 100)
        LOGI("model: a PC model of %u bytes %s", size,
             result == PcModel::Converted ? "converted" : "is damaged and was left as it is");
}

// Intro/ProcInstall, the step after the first-run language screens, is a four-state
// machine (object+88). It asks the install manager (a global, sub_831BB030) whether a
// job is running: if there is one it goes to state 3, which sends the "proceed" event
// and the flow carries on to the data-pack steps and the main menu; if there is none it
// goes 0 -> 1 -> 2, and state 2 sets the main loop's exit flag -- the title ends itself.
// No install job is ever started here, so every first run quit to the launcher and the
// next one began at the first-run screens again (nothing is saved). Starting at state 3
// skips the quit and reaches TopMenu.
GUEST_HOOK(82FDDB20)
{
    const uint32_t self = ctx.r3.u32;
    if (*GuestPtr<be32>(self + 88) == 0) *GuestPtr<be32>(self + 88) = 3;
    GUEST_ORIG(82FDDB20)(ctx, base);
}

// The first-run flow reaches Intro/ProcInstall without ever running
// FirstFlow/ProcSystemDataSave, so no system data is created and the flow repeats on
// every launch. On the console the install step is where the title ends and is run
// again; here the procedure that makes the save is asked for in its place, once.
// (Its save is data.tmp, renamed to data.bin: NtSetInformationFile's rename.) The next
// launch then finds the package by enumerating (XamContentCreateEnumerator).
namespace
{
    std::string GuestString16(uint32_t address)
    {
        if (!address) return {};
        const uint32_t size = *GuestPtr<be32>(address + 16), capacity = *GuestPtr<be32>(address + 20);
        if (size > 256) return {};
        const uint32_t data = capacity >= 16 ? uint32_t(*GuestPtr<be32>(address)) : address;
        return std::string(reinterpret_cast<const char*>(guest::Base() + data), size);
    }
}

// The procedure the title last asked for, for the app's end-of-match summary (app.mm).
namespace
{
    std::mutex g_procedureLock;
    std::string g_procedure;
}
namespace pes
{
    std::string CurrentProcedure()
    {
        std::lock_guard<std::mutex> lock(g_procedureLock);
        return g_procedure;
    }
}

// ---- Master League: does the squad and the game plan stay as the player left them? --------
// Players report that a plan is back to what it was after leaving the screen, and that a
// youth player who was signed and paid for never comes (reports 67 and 69; 62 and 63 for a
// bought one). Nothing in a log showed it. So what the title keeps for the team is looked at
// when its game plan screen closes and at every step after that, and a change is logged with
// the step it came in. It only reads.
namespace
{
    uint32_t U32At(uint32_t address) { return *GuestPtr<be32>(address); }

    struct TeamKept
    {
        uint32_t team = 0, data = 0;
        std::vector<uint8_t> plan;      // the three plans and the line-up
        std::vector<uint32_t> squad;    // player ids
        std::string step;               // the last one that ran
    };
    std::mutex g_teamLock;
    TeamKept g_team;
    std::atomic<bool> g_teamWatched{ false };
    std::atomic<bool> g_planChanged{ false };   // since the app last asked (pes::TakePlanChanged)
    std::atomic<int> g_teamLogged{ 0 };

    // The title's own record of the team; false when there is none.
    bool ReadTeam(const PPCContext& ctx, uint8_t* base, uint32_t team, TeamKept& out)
    {
        PPCContext call = ctx;
        sub_831CB940(call, base);                       // the title's databases
        if (!call.r3.u32) return false;
        const uint32_t data = U32At(call.r3.u32 + 48);
        if (!data) return false;
        call = ctx;
        call.r3.u64 = data; call.r4.u64 = team;
        sub_831D1BD0(call, base);                       // the team, as the plan screen finds it
        const uint32_t record = call.r3.u32;
        if (!record) return false;
        call = ctx;
        call.r3.u64 = data; call.r4.u64 = *GuestPtr<be64>(record + 504);
        sub_831D1C58(call, base);                       // its plan
        const uint32_t plan = call.r3.u32;
        if (!plan) return false;
        out.team = team;
        out.data = data;
        const uint8_t* bytes = GuestPtr<uint8_t>(plan);
        out.plan.assign(bytes + 104, bytes + 631);
        const uint32_t count = std::min<uint32_t>(*GuestPtr<be16>(record + 808) & 0x7F, 32);
        out.squad.clear();
        for (uint32_t i = 0; i < count; i++) out.squad.push_back(uint32_t(*GuestPtr<be64>(record + 248 + i * 8)));
        return true;
    }

    uint32_t PlanMark(const std::vector<uint8_t>& plan)
    {
        uint32_t h = 2166136261u;
        for (const uint8_t b : plan) h = (h ^ b) * 16777619u;
        return h;
    }

    // The team the player runs in the mode, as the plan screen's task (82FC5D08) asks for it;
    // 0 when no such mode is loaded.
    uint32_t PlayersTeam(const PPCContext& ctx, uint8_t* base)
    {
        PPCContext call = ctx;
        sub_831CB940(call, base);
        const uint32_t data = call.r3.u32 ? U32At(call.r3.u32 + 48) : 0;
        if (!data) return 0;
        call = ctx;
        call.r3.u64 = data + 0xC30000u + 14036u;
        sub_831DDF58(call, base);
        const uint32_t index = call.r3.u32 & 0xFFFF;
        if (index == 0xFFFF) return 0;
        call = ctx;
        call.r3.u64 = data; call.r4.u64 = index;
        sub_831D2210(call, base);
        return call.r3.u32 ? U32At(call.r3.u32 + 12) : 0;
    }

    // What the team is at the steps a save is written or read at, and when the player goes
    // back to the top menu: a plan that is gone the next time was either never written, or
    // written and not read back (player BB, 2026-12-30: "gone after saving and coming back").
    void NoteTeamAtSaves(const PPCContext& ctx, uint8_t* base, const std::string& next)
    {
        static std::atomic<bool> loaded{ false };
        static std::atomic<int> logged{ 0 };
        const bool after = loaded.exchange(next == "Common/CmnPostLoadModeCheck");
        if (!after && next != "Common/AutoSave/ProcIdleFlow" && next != "Common/CmnSaveIdle" &&
            next != "Common/CmnPostLoadModeCheck" && next != "TopMenu/TopMenu") return;
        if (logged >= 200) return;
        TeamKept now;
        // Going to the top menu the mode's data may be on its way out: what was seen last.
        if (next == "TopMenu/TopMenu")
        {
            std::lock_guard<std::mutex> lock(g_teamLock);
            if (!g_teamWatched) return;
            now = g_team;
        }
        else
        {
            const uint32_t team = PlayersTeam(ctx, base);
            if (!team || !ReadTeam(ctx, base, team, now)) return;
        }
        logged++;
        LOGW("team: %08X at '%s': plan %08X, %zu players%s", now.team, next.c_str(), PlanMark(now.plan), now.squad.size(),
             after || next == "Common/CmnPostLoadModeCheck" ? " (a save was loaded)" : "");
        if (!after) return;
        std::lock_guard<std::mutex> lock(g_teamLock);
        now.step = next;
        g_team = std::move(now);
        g_teamWatched = true;
    }

    void WatchTeam(const PPCContext& ctx, uint8_t* base, const std::string& next)
    {
        NoteTeamAtSaves(ctx, base, next);
        if (!g_teamWatched.load(std::memory_order_relaxed)) return;
        std::lock_guard<std::mutex> lock(g_teamLock);
        TeamKept now;
        // Out of the mode: the databases are another save's from here on.
        const bool in = next.rfind("Common/", 0) == 0 || next.rfind("ML/", 0) == 0;
        if (!in || !ReadTeam(ctx, base, g_team.team, now) || now.data != g_team.data)
        {
            g_teamWatched = false;
            return;
        }
        if (g_teamLogged < 300)
        {
            if (now.plan != g_team.plan)
            {
                size_t differ = 0;
                for (size_t i = 0; i < now.plan.size(); i++) differ += now.plan[i] != g_team.plan[i];
                g_teamLogged++;
                LOGW("team: the game plan of %08X changed during '%s' (before '%s'): %08X -> %08X, %zu bytes",
                     now.team, g_team.step.c_str(), next.c_str(), PlanMark(g_team.plan), PlanMark(now.plan), differ);
            }
            if (now.squad != g_team.squad)
            {
                std::string come, gone;
                for (const uint32_t id : now.squad)
                    if (std::find(g_team.squad.begin(), g_team.squad.end(), id) == g_team.squad.end()) come += " " + std::to_string(id);
                for (const uint32_t id : g_team.squad)
                    if (std::find(now.squad.begin(), now.squad.end(), id) == now.squad.end()) gone += " " + std::to_string(id);
                g_teamLogged++;
                LOGW("team: the squad of %08X changed during '%s' (before '%s'): %zu -> %zu players; came:%s; left:%s",
                     now.team, g_team.step.c_str(), next.c_str(), g_team.squad.size(), now.squad.size(),
                     come.empty() ? " nobody" : come.c_str(), gone.empty() ? " nobody" : gone.c_str());
            }
        }
        now.step = next;
        g_team = std::move(now);
    }
}

// ---- Master League: plans past the 601st are lost when a career is loaded ------------------
// A career keeps up to 850 game plans, each found by its number. The save writes as many as the
// title counted, but loading (83131298) brings back the first 601 only, and the count (831CD7D0)
// looks at the first 603. The club the player runs gets its plan last, after every other team's,
// so when the data has more teams than the title shipped with its number is past the end:
// the plan is kept until the save is loaded, and after that the title finds no record, shows the
// standard plan and silently drops every change (player BB, reports 86 and 87).
namespace
{
    constexpr uint32_t kPlanRows = 850, kPlanSize = 632, kTeamRows = 603, kTeamSize = 1312;
    constexpr uint32_t kTeams = 0x481BE0, kPlans = 0x56B070, kPlanCount = 0x5EECA4;   // in the career's data
    constexpr uint32_t kSavedPlans = 0xC0870;                                       // in the unpacked save

    uint64_t PlanIdAt(uint32_t row) { return *GuestPtr<be64>(row + 44); }   // number (16 bits), 16 unused, whose it is (32)
    bool PlanIs(uint32_t row, uint32_t number, uint32_t whose)
    {
        const uint64_t id = PlanIdAt(row);
        return uint32_t(id >> 48) == number && uint32_t(id) == whose;
    }

    // The number of plans in use, by the last one: a count by 603 leaves the rest out of the save.
    void CountPlans(uint32_t data)
    {
        uint32_t last = U32At(data + kPlanCount);
        for (uint32_t i = last; i < kPlanRows; i++)
        {
            const uint64_t id = PlanIdAt(data + kPlans + i * kPlanSize);
            if (uint32_t(id >> 48) == i && uint32_t(id) != 0xFFFFFFFFu) last = i + 1;
        }
        *GuestPtr<be32>(data + kPlanCount) = last;
    }
}

GUEST_HOOK(831CD7D0)
{
    const uint32_t data = ctx.r3.u32;
    GUEST_ORIG(831CD7D0)(ctx, base);
    if (data) CountPlans(data);
}

GUEST_HOOK(83131298)
{
    const uint32_t save = ctx.r3.u32;
    PPCContext call = ctx;
    GUEST_ORIG(83131298)(ctx, base);
    sub_831CB940(call, base);
    const uint32_t data = call.r3.u32 ? U32At(call.r3.u32 + 48) : 0;
    if (!save || !data) return;
    uint32_t back = 0, made = 0, highest = 0;
    for (uint32_t t = 0; t < kTeamRows; t++)
    {
        const uint32_t team = data + kTeams + t * kTeamSize;
        if (U32At(team) >> 18 != t) continue;                   // not in use
        const uint64_t id = *GuestPtr<be64>(team + 504);
        const uint32_t number = uint32_t(id >> 48), whose = uint32_t(id);
        if (number >= kPlanRows || whose == 0xFFFFFFFFu) continue;
        highest = std::max(highest, number);
        const uint32_t row = data + kPlans + number * kPlanSize;
        if (PlanIs(row, number, whose) || uint32_t(PlanIdAt(row)) != 0xFFFFFFFFu) continue;
        const uint32_t saved = save + kSavedPlans + number * kPlanSize;
        if (PlanIs(saved, number, whose))
        {
            std::memcpy(GuestPtr<uint8_t>(row), GuestPtr<uint8_t>(saved), kPlanSize);
            back++;
        }
        else
        {
            // A save written after such a load: its plan is gone, but a new one can be kept again.
            *GuestPtr<be16>(row + 44) = uint16_t(number);
            *GuestPtr<be32>(row + 48) = whose;
            made++;
        }
        LOGW("team: plan %u of %08X was not loaded: %s", number, U32At(team), PlanIs(saved, number, whose) ? "taken from the save" : "not in the save, made anew");
    }
    CountPlans(data);
    LOGW("team: career loaded: %u plans, the highest in use %u, %u brought back, %u made anew", U32At(data + kPlanCount), highest, back, made);
}

// True once after a game plan was changed in a mode with a save of its own. The title writes
// that save when a day begins or when the player asks, not here, so a player who leaves the
// mode now comes back to the old plan (report 67): the app reminds them (app.mm).
namespace pes { bool TakePlanChanged() { return g_planChanged.exchange(false); } }

// The game plan screen closes (r3 the plans, r4 the side): what was set goes into the team's
// record, unless the screen is in one of two states that keep nothing.
GUEST_HOOK(83ABA5A8)
{
    const uint32_t plans = ctx.r3.u32, side = ctx.r4.u32;
    const uint32_t state = U32At(plans + 4), team = side < 2 ? U32At(plans + (side + 886) * 4) : 0;
    const std::string step = pes::CurrentProcedure();
    // Only the mode's own team: the main menu's plan, side 0.
    const bool mine = side == 0 && step == "Common/CmnModeMainMenuGamePlanRelease";
    TeamKept before, after;
    const bool had = mine && ReadTeam(ctx, base, team, before);
    GUEST_ORIG(83ABA5A8)(ctx, base);
    if (!mine) return;
    const bool has = had && ReadTeam(ctx, base, team, after);
    if (g_teamLogged < 300)
    {
        g_teamLogged++;
        if (has)
            LOGW("team: the plan screen closed (state %u) for %08X: plan %08X -> %08X, %zu players",
                 state, team, PlanMark(before.plan), PlanMark(after.plan), after.squad.size());
        else
            LOGW("team: the plan screen closed (state %u) for %08X: the title has no record to keep it in", state, team);
    }
    if (!has) return;
    if (before.plan != after.plan) g_planChanged = true;
    std::lock_guard<std::mutex> lock(g_teamLock);
    after.step = step;
    g_team = std::move(after);
    g_teamWatched = true;
}

GUEST_HOOK(82F9CCE8)
{
    static std::atomic<int> once{ 0 }, logged{ 0 };
    const std::string name = GuestString16(ctx.r5.u32);
    {
        std::lock_guard<std::mutex> lock(g_procedureLock);
        g_procedure = name;
    }
    if (logged++ < 400)
        LOGW("procedure: %s (from %08X on '%s')", name.c_str(), uint32_t(ctx.lr), crash::CurrentThreadName());
    WatchTeam(ctx, base, name);
    if (name == "Intro/ProcInstall" && once++ == 0)
    {
        const char text[] = "FirstFlow/ProcSystemDataSave";
        const uint32_t buffer = kernel::AllocateGuest(64, 16);
        std::memcpy(guest::Base() + buffer, text, sizeof text);
        *GuestPtr<be32>(ctx.r5.u32 + 0) = buffer;
        *GuestPtr<be32>(ctx.r5.u32 + 16) = uint32_t(sizeof text - 1);
        *GuestPtr<be32>(ctx.r5.u32 + 20) = 63;
    }
    GUEST_ORIG(82F9CCE8)(ctx, base);
}


// DIAGNOSTIC (build 185): the DLC / data-pack loader is a thread pool whose
// routine is 832A4678 (thread 2 is named SystemDlcManager; the rest are its
// workers). On an "additional data pack" patch -- one that ships its own
// DpFileList.bin declaring new LP-style slots -- the pool deadlocks before the
// intro: the manager dispatches a few jobs then waits on a semaphore that is
// never released, and the workers spin forever. To see the pool's shared
// state, record each pool thread's start context (r3) and dump its first words
// here; renderer_resolve's once-a-second poll then re-dumps the same blocks
// while the scene is frozen, so a stuck count / empty queue / held lock shows.
extern "C" { std::atomic<uint32_t> g_dlcCtx[8] = {}; }   // distinct 832A4678 start contexts, dumped by renderer_resolve (C linkage so renderer_resolve's namespace can reach it)
GUEST_HOOK(832A4678)
{
    const uint32_t arg = ctx.r3.u32;
    static std::atomic<int> logged{ 0 };
    bool known = false;
    for (int i = 0; i < 8; i++) if (g_dlcCtx[i].load() == arg) { known = true; break; }
    if (!known && arg)
        for (int i = 0; i < 8; i++) { uint32_t z = 0; if (g_dlcCtx[i].compare_exchange_strong(z, arg)) break; }
    if (logged++ < 40)
    {
        auto w = [&](uint32_t a) -> uint32_t { return a ? uint32_t(*GuestPtr<be32>(a)) : 0; };
        LOGW("dlc-pool-start: ctx %08X on '%s' [ctx..]= %08X %08X %08X %08X %08X %08X %08X %08X %08X %08X %08X %08X",
             arg, crash::CurrentThreadName(),
             w(arg), w(arg + 4), w(arg + 8), w(arg + 12), w(arg + 16), w(arg + 20),
             w(arg + 24), w(arg + 28), w(arg + 32), w(arg + 36), w(arg + 40), w(arg + 44));
    }
    GUEST_ORIG(832A4678)(ctx, base);
}

// D3D's ring kicks (they store CP_RB_WPTR). See gpu::WaitAfterKick: while kits
// are being composed, the CPU waits for the command processor after each kick,
// so a resolve's write-back lands before the title reuses its memory.
GUEST_HOOK(824164B8)
{
    GUEST_ORIG(824164B8)(ctx, base);
    gpu::WaitAfterKick();
}
GUEST_HOOK(8242CCF8)
{
    GUEST_ORIG(8242CCF8)(ctx, base);
    gpu::WaitAfterKick();
}

// The title's heap is dlmalloc (free is sub_825B9178: r3 the mstate, r4 the
// block). With the Thai text and the Elite Soccer packs together, something
// writes past the end of a block and the next free or malloc walks a broken
// chunk header (a crash in free, or malloc looping for ever with the heap lock
// held). Check each block as it is freed: its own header, and the header of the
// block after it, which is where an overrun lands. When one is broken, log the
// bytes around it once or a few times: the text that ran over is in there.
namespace
{
    std::atomic<int> g_heapReports{ 0 };

    void DumpGuestBytes(const char* what, uint32_t from, uint32_t length)
    {
        LOGW("heap-check: %s %08X..%08X", what, from, from + length);
        for (uint32_t row = 0; row < length; row += 16)
        {
            char hex[16 * 3 + 1] = {}, text[17] = {};
            for (uint32_t i = 0; i < 16; i++)
            {
                const uint8_t b = *GuestPtr<uint8_t>(from + row + i);
                std::snprintf(hex + i * 3, 4, "%02X ", b);
                text[i] = (b >= 0x20 && b < 0x7F) ? char(b) : '.';
            }
            LOGW("heap-check:   %08X  %s %s", from + row, hex, text);
        }
    }

    bool PlausibleChunk(uint32_t head, uint32_t p)
    {
        const uint32_t size = head & ~7u;
        return (head & 2) && size >= 16 && size < 0x10000000u && (size & 7) == 0
            && uint64_t(p) + size < 0xFFFF0000ull;
    }
}

// Small blocks get 8 spare bytes at their end. With the Thai text and the
// Elite Soccer packs together, a few strings run a few bytes past their
// blocks ("_2" written over the next block's header showed it), which broke
// the heap and crashed or hung a match. The spare bytes take the overrun
// instead. (Build 50 also remembered who allocated each block and named any
// that overran; the matches then played clean, so that bookkeeping, a lock
// on every small allocation, is gone.)
namespace
{
    constexpr uint32_t kPad = 8;
    constexpr uint32_t kPadUpTo = 64;
}

GUEST_HOOK(825B49C8)
{
    const uint32_t size = ctx.r4.u32;
    if (size > 0 && size <= kPadUpTo) ctx.r4.u64 = size + kPad;
    GUEST_ORIG(825B49C8)(ctx, base);
}

GUEST_HOOK(825B9178)
{
    const uint32_t mem = ctx.r4.u32;
    if (mem >= 0x10000 && mem < 0xFFFF0000u && g_heapReports.load(std::memory_order_relaxed) < 4)
    {
        const uint32_t p = mem - 8;
        const uint32_t head = *GuestPtr<be32>(p + 4);
        const char* problem = nullptr;
        uint32_t next = 0;
        if ((head & 3) == 0) {}   // a block the heap mapped on its own: no neighbour to check
        else if (!PlausibleChunk(head, p)) problem = "the freed block's own header is broken";
        else
        {
            next = p + (head & ~7u);
            const uint32_t nextHead = *GuestPtr<be32>(next + 4);
            // The block after an in-use block must say its predecessor is in use,
            // and have a sane size unless it is the top chunk (any size is fine there).
            if (!(nextHead & 1)) problem = "the next block says this one is free";
            else if ((nextHead & ~7u) > 0x10000000u) problem = "the next block's size is broken";
        }
        if (problem && g_heapReports.fetch_add(1) < 4)
        {
            LOGW("heap-check: free(%08X) from %08X: %s (head %08X, mstate %08X)", mem, uint32_t(ctx.lr),
                 problem, head, ctx.r3.u32);
            char line[300]; int at = std::snprintf(line, sizeof line, "%08X", uint32_t(ctx.lr));
            uint32_t frame = ctx.r1.u32;
            for (int i = 0; i < 12 && frame; i++)
            {
                const uint32_t up = *GuestPtr<be32>(frame);
                if (!up || up <= frame) break;
                at += std::snprintf(line + at, sizeof line - at, " <- %08X", uint32_t(*GuestPtr<be32>(up - 8)));
                frame = up;
            }
            LOGW("heap-check: callers %s", line);
            DumpGuestBytes("before and at the freed block", p - 160, 192);
            if (next && (head & ~7u) <= 4096)
                DumpGuestBytes("the freed block's end and the next header", next - 64, 96);
        }
    }
    GUEST_ORIG(825B9178)(ctx, base);
}

// The CRT's heap (sub_82438F58 = RtlAllocateHeap: r3 the heap, r5 the size). Three
// phones crashed here in builds 98-103 following a free block whose links had become
// FFFFFFFF: something wrote over memory after it was freed. A free list is a ring of
// { next, previous } through the free blocks, 128 of them at heap+180: list n for blocks
// of n*16 bytes, list 0 for bigger ones. Before the title walks a list, check the blocks
// it will visit; a list with a broken one is mended without it (that block is lost) and
// the damage logged, so the match goes on and the log names the owner.
namespace
{
    constexpr uint32_t kHeapLists = 0x180, kHeapListBits = 0x160, kHeapFlags = 0x14, kHeapLock = 0x580;

    bool GoodLinks(uint32_t node)
    {
        const auto fits = [](uint32_t p) { return p >= 0x20000000u && p < 0xC0000000u && !(p & 3); };
        if (!fits(node)) return false;
        const uint32_t next = GuestPtr<be32>(node)[0], previous = GuestPtr<be32>(node)[1];
        return fits(next) && fits(previous) && GuestPtr<be32>(next)[1] == node && GuestPtr<be32>(previous)[0] == node;
    }

    // The first broken block the allocation would meet in list `n`, or 0.
    uint32_t BrokenBlock(uint32_t heap, uint32_t n, uint32_t units)
    {
        const uint32_t head = heap + kHeapLists + n * 8;
        uint32_t node = GuestPtr<be32>(head)[n ? 1 : 0];   // the small lists are taken from the back
        if (n) return node == head || GoodLinks(node) ? 0 : node;
        const uint32_t last = GuestPtr<be32>(head)[1];
        if (last != head && !GoodLinks(last)) return last;
        for (uint32_t steps = 0; node != head && steps < 4096; steps++)
        {
            if (!GoodLinks(node)) return node;
            if (*GuestPtr<be16>(node - 8) >= units) break;   // the block it takes
            node = GuestPtr<be32>(node)[0];
        }
        return 0;
    }

    // `taken` is the block the title will take, or 0 when it has to commit more memory.
    bool HeapListsGood(uint32_t heap, uint32_t units, uint32_t& list, uint32_t& block, uint32_t& taken)
    {
        taken = 0;
        if (units < 0x80)
            for (uint32_t n = units; n < 0x80; n++)
            {
                const uint32_t head = heap + kHeapLists + n * 8;
                if (GuestPtr<be32>(head)[1] == head) continue;   // empty
                block = BrokenBlock(heap, n, units);
                list = n;
                if (!block) taken = GuestPtr<be32>(head)[1];
                return block == 0;
            }
        list = 0;
        block = BrokenBlock(heap, 0, units);
        if (block) return false;
        const uint32_t head = heap + kHeapLists;
        uint32_t node = GuestPtr<be32>(head)[0];
        for (uint32_t steps = 0; node != head && steps < 4096; steps++)
        {
            if (!(node >= 0x20000000u && node < 0xC0000000u)) break;   // changed under an unlocked look
            if (*GuestPtr<be16>(node - 8) >= units) { taken = node; break; }
            node = GuestPtr<be32>(node)[0];
        }
        return true;
    }

    // A block's header, 8 bytes in front of its memory: its size and the one before's (both
    // in 16 bytes), then the segment and the flags.
    constexpr uint8_t kBlockBusy = 1, kBlockLast = 0x10;

    // Free with broken links: what the title crashes on when it merges the block into a neighbour.
    bool BrokenFree(uint32_t header)
    {
        if (header < 0x20000000u || header >= 0xC0000000u) return false;
        return !(*GuestPtr<uint8_t>(header + 5) & kBlockBusy) && !GoodLinks(header + 8);
    }

    // The block after `header`, when that one is free and broken, or 0. The title merges it
    // with what is left of a block it splits (loc_824394E0).
    uint32_t BrokenAfter(uint32_t header, uint32_t units)
    {
        if (!units || (*GuestPtr<uint8_t>(header + 5) & kBlockLast)) return 0;
        const uint32_t next = header + units * 16;
        return BrokenFree(next) ? next : 0;
    }

    // Joins what still hangs together of list `n` from the front to what does from the back,
    // leaving out the broken blocks between (heap lock held).
    void MendList(uint32_t heap, uint32_t n)
    {
        const uint32_t head = heap + kHeapLists + n * 8;
        const auto walk = [&](int way) {   // 0 follows next, 1 previous
            uint32_t node = head;
            for (uint32_t steps = 0; steps < 1000000; steps++)
            {
                const uint32_t to = GuestPtr<be32>(node)[way];
                if (to == head) return node == head ? head : node;
                if (to < 0x20000000u || to >= 0xC0000000u || (to & 3) || GuestPtr<be32>(to)[1 - way] != node) return node;
                node = to;
            }
            return head;
        };
        const uint32_t front = walk(0);
        if (GuestPtr<be32>(front)[0] == head && GuestPtr<be32>(head)[1] == front) return;   // whole
        const uint32_t back = walk(1);
        GuestPtr<be32>(front)[0] = back;
        GuestPtr<be32>(back)[1] = front;
        if (n && GuestPtr<be32>(head)[0] == head)
        {
            auto* const bits = GuestPtr<be32>(heap + kHeapListBits + (n >> 5) * 4);
            *bits = *bits & ~(1u << (n & 31));
        }
    }

    // Takes a broken free block out of use (heap lock held): marked busy, nothing merges it
    // again, and no list leads to it.
    void SetAside(uint32_t heap, uint32_t header, const char* when)
    {
        static std::atomic<int> told{ 0 };
        if (told++ < 20)
        {
            LOGW("heap-check: heap %08X: free block %08X has broken links; set aside (%s)", heap, header, when);
            DumpGuestBytes("the block", header - 32, 128);
            LOGW("heap-check: owners %s", kernel::OwnersOf(header).c_str());
        }
        for (uint32_t n = 0; n < 0x80; n++) MendList(heap, n);
        *GuestPtr<uint8_t>(header + 5) |= kBlockBusy;
    }
}

// RtlpCoalesceFreeBlocks (r3 the heap, r4 the block, r5 its size), lock held: the title
// unlinks the free blocks on both sides without checking them, where two phones crashed.
GUEST_HOOK(82437710)
{
    const uint32_t heap = ctx.r3.u32, block = ctx.r4.u32, units = *GuestPtr<be32>(ctx.r5.u32);
    const uint32_t before = block - *GuestPtr<be16>(block + 2) * 16u;
    if (before != block && BrokenFree(before)) SetAside(heap, before, "before a freed block");
    if (const uint32_t after = BrokenAfter(block, units)) SetAside(heap, after, "after a freed block");
    GUEST_ORIG(82437710)(ctx, base);
}

GUEST_HOOK(82438F58)
{
    const uint32_t heap = ctx.r3.u32, size = ctx.r5.u32;
    const uint32_t units = ((size ? size : 1u) + 0x1Fu) >> 4;
    uint32_t list = 0, block = 0, taken = 0;
    const auto lookGood = [&] { return HeapListsGood(heap, units, list, block, taken); };
    const auto brokenAfterTaken = [&] { return taken ? BrokenAfter(taken - 8, *GuestPtr<be16>(taken - 8)) : 0u; };
    // Unlocked first: another thread mid-change only costs the second, locked look.
    if (size < 0x7F000 && heap >= 0x20000000u && heap < 0xA0000000u && (!lookGood() || brokenAfterTaken()))
    {
        PPCContext saved = ctx;
        const bool serialised = !(*GuestPtr<be32>(heap + kHeapFlags) & 1);
        const uint32_t lock = *GuestPtr<be32>(heap + kHeapLock);
        if (serialised) { ctx.r3.u64 = lock; __imp__RtlEnterCriticalSection(ctx, base); }
        for (int tries = 0; tries < 8 && !lookGood(); tries++)
        {
            static std::atomic<int> told{ 0 };
            if (told++ < 20)
            {
                LOGW("heap-check: heap %08X list %u: free block %08X has broken links; left out of it (asked %u bytes)",
                     heap, list, block, size);
                if (block >= 0x20000040u && block < 0xBFFFFF00u)
                {
                    DumpGuestBytes("the block", block - 32, 96);
                    LOGW("heap-check: owners %s", kernel::OwnersOf(block).c_str());
                }
            }
            MendList(heap, list);
        }
        // Setting one aside can change the list, and then the title takes another block.
        for (int tries = 0; tries < 8 && lookGood(); tries++)
        {
            const uint32_t after = brokenAfterTaken();
            if (!after) break;
            SetAside(heap, after, "after the block to allocate");
        }
        if (serialised) { ctx.r3.u64 = lock; __imp__RtlLeaveCriticalSection(ctx, base); }
        ctx = saved;
    }
    GUEST_ORIG(82438F58)(ctx, base);
}

// Online probe: the title's game-server traffic is Blowfish (tables at 83D85BF0).
// sub_839DB290 is the key schedule (r3 the context, r4 the key, r5 its length);
// sub_839DB858 encrypts and sub_839DB9C8 decrypts (r3 context, r4 in, r5 out,
// r6 length). With "ทดสอบออนไลน์" on, the key goes to the stand-in server
// (kernel/gate_server.cpp), which decodes and logs every message itself.
GUEST_HOOK(839DB290)
{
    if (kernel::OnlineProbe())
    {
        const uint32_t len = ctx.r5.u32;
        if (len && len <= 56) gate::SetKey(GuestPtr<const uint8_t>(ctx.r4.u32), len);
    }
    GUEST_ORIG(839DB290)(ctx, base);
}

GUEST_HOOK(839DB9C8)
{
    const uint32_t out = ctx.r5.u32, length = ctx.r6.u32;
    GUEST_ORIG(839DB9C8)(ctx, base);
    if (kernel::OnlineProbe())
    {
        char line[200];
        int at = std::snprintf(line, sizeof line, "gate: the title decrypted %u bytes: ", length);
        for (uint32_t i = 0; i < length && i < 48 && at < int(sizeof line) - 3; i++)
            at += std::snprintf(line + at, sizeof line - at, "%02x", uint8_t(*GuestPtr<uint8_t>(out + i)));
        kernel::ProbeLog(line);
    }
}

// The online login is a chain of tasks (OnlineLogin/OnlineLoginTask*.cpp,
// table at 8214E470: id, factory, name). When one fails it reports its source
// file and line through sub_82EFC9B0 (r4 message, r5 file, r6 line; both
// strings are MSVC std::string) and sets an error code with sub_82DE5008
// (r3 task, r4 code). With "ทดสอบออนไลน์" on, log all three so the log says
// which task stops the flow after the GATE server.
namespace
{
    std::string GuestString(uint32_t at)
    {
        if (!at) return {};
        const uint32_t size = *GuestPtr<be32>(at + 0x10), cap = *GuestPtr<be32>(at + 0x14);
        const uint32_t data = cap >= 16 ? uint32_t(*GuestPtr<be32>(at)) : at;
        if (!data || size > 512) return {};
        return std::string(GuestPtr<const char>(data), size);
    }

    void LoginTask(const char* name)
    {
        if (!kernel::OnlineProbe()) return;
        char line[120];
        std::snprintf(line, sizeof line, "login: task %s", name);
        kernel::ProbeLog(line);
    }
}

GUEST_HOOK(82EFC9B0)
{
    if (kernel::OnlineProbe())
    {
        std::string file = GuestString(ctx.r5.u32);
        const size_t slash = file.find_last_of("\\/");
        if (slash != std::string::npos) file = file.substr(slash + 1);
        char line[400];
        std::snprintf(line, sizeof line, "login: report %s:%u '%s'", file.c_str(), ctx.r6.u32,
                      GuestString(ctx.r4.u32).c_str());
        kernel::ProbeLog(line);
    }
    GUEST_ORIG(82EFC9B0)(ctx, base);
}

// The search for an opponent, step by step (Online/Quick/QuickProcessStartSearching).
// First the wait for the relay quality test (state +0x58, 30 s at most, 7 = failed),
// then OnlineModeTaskQuickMatching (state +0x48: 1 = matching starts at once, 2 = a
// pause, 4 = the Xbox session is made (*(+0x60), its own state at +0x48), 0xC on =
// START_MATCHING is sent, 0x1E/0x29/0x2B = giving up). Only the changes are logged.
namespace
{
    void MatchingStep(const char* what, uint32_t before, uint32_t after, uint32_t session)
    {
        char line[120];
        if (session)
            std::snprintf(line, sizeof line, "matching: %s %u -> %u (session state %u)", what, before, after,
                          uint32_t(*GuestPtr<be32>(session + 0x48)));
        else
            std::snprintf(line, sizeof line, "matching: %s %u -> %u", what, before, after);
        kernel::ProbeLog(line);
    }
}

GUEST_HOOK(8310D358)
{
    const uint32_t self = ctx.r3.u32, before = *GuestPtr<be32>(self + 0x58);
    GUEST_ORIG(8310D358)(ctx, base);
    const uint32_t after = *GuestPtr<be32>(self + 0x58);
    if (after != before && kernel::OnlineProbe()) MatchingStep("start search", before, after, 0);
}

GUEST_HOOK(82EDF140)
{
    const uint32_t self = ctx.r3.u32, before = *GuestPtr<be32>(self + 0x48);
    GUEST_ORIG(82EDF140)(ctx, base);
    const uint32_t after = *GuestPtr<be32>(self + 0x48);
    if (after != before && kernel::OnlineProbe()) MatchingStep("quick match", before, after, *GuestPtr<be32>(self + 0x60));
}

// The search screen (netMatching.bin). 82BC2FF8 fills the panel of one side (r4) with
// the name of the member who has it, out of the list at +0x210 of the matching state
// (*(+0x6C); 392 bytes each: name +4, pid +0x20, side +0x70). In a quick match that is
// all it shows. The same panel can show a team, its emblem and its name (82CA5CB0),
// which the title does in myClub: here it is asked to for a quick match too. This
// phone's team is in the online team data (id +0, name +4) of the match setup; the
// opponent's comes from their phone (online::Service::Introduce).
namespace
{
    std::string GuestStdString(uint32_t at)
    {
        const uint32_t size = *GuestPtr<be32>(at + 16), room = *GuestPtr<be32>(at + 20);
        if (size > 64) return "?";
        const uint32_t text = room >= 16 ? uint32_t(*GuestPtr<be32>(at)) : at;
        return text ? std::string(GuestPtr<char>(text), size) : std::string();
    }

    struct TeamOfSide { uint32_t id = 0; std::string name; };

    TeamOfSide OnlineTeam()
    {
        const uint32_t root = *GuestPtr<be32>(0x83E1F41Cu);         // what 831CB940 returns
        const uint32_t setup = root ? uint32_t(*GuestPtr<be32>(root + 48)) : 0;
        if (!setup) return {};
        const uint32_t team = setup + 0xE71038u;
        char name[71]{};
        std::memcpy(name, GuestPtr<char>(team + 4), 70);
        return { *GuestPtr<be32>(team), name };
    }

    // "team <id> <name>", from one phone to the other.
    std::string TeamWords(const TeamOfSide& team) { return "team " + std::to_string(team.id) + " " + team.name; }
    TeamOfSide TeamFromWords(const std::string& words)
    {
        unsigned id = 0;
        int used = 0;
        if (std::sscanf(words.c_str(), "team %u%n", &id, &used) != 1 || size_t(used) >= words.size()) return {};
        std::string name = words.substr(size_t(used) + 1, 70);
        for (char& c : name) if (uint8_t(c) < 0x20) c = ' ';
        return { id, name };
    }

    // Which mode the title is in (831B49F0, +40): myClub shows its teams itself, and the
    // online divisions leave this screen by themselves.
    bool QuickMatchScreen()
    {
        const uint32_t modes = *GuestPtr<be32>(0x83E1E5E4u);
        if (!modes) return false;
        const uint32_t mode = *GuestPtr<be32>(modes + 40);
        return mode != 45 && mode != 55 && mode != 63 && mode != 80 && mode != 86 && mode != 90;
    }

    // The sides whose name is up and whose team is not. Only the menus' thread is here.
    struct { uint32_t screen = 0; bool waiting[2]{}; } g_matchUp;

    // 82CA5CB0 (screen, side*, team*): shows the side's team in its panel. The team:
    // id +0, name +4 (a std::string), four numbers for the chart of play styles +32, the
    // country +48 (its number, 0xFFFF for none, and two std::strings: its code, and what
    // to write when the code is no country's, 82CA5998) and a vector of the last matches
    // +108, empty here. The team takes the place of the player's name on the panel, so the
    // name goes beside the team's; when the two are too long for that line, in the
    // country's line at the bottom, which says "-" otherwise.
    void ShowTeam(PPCContext& ctx, uint8_t* base, uint32_t screen, uint32_t side, const TeamOfSide& team,
                  std::string player)
    {
        PPCContext call = ctx;
        call.r1.u32 = (ctx.r1.u32 - 0x280) & ~15u;
        const uint32_t frame = call.r1.u32, info = frame + 0x80, text = frame + 0x100, which = frame + 0x150,
                       nameText = frame + 0x180;
        std::memset(GuestPtr<uint8_t>(frame), 0, 0x1D0);
        *GuestPtr<be32>(frame) = ctx.r1.u32;
        if (player.size() > 63)
        {
            size_t cut = 63;                                       // not inside a character
            while (cut && (uint8_t(player[cut]) & 0xC0) == 0x80) --cut;
            player.resize(cut);
        }
        std::string name = team.name.substr(0, 70);
        if (!player.empty() && name.size() + player.size() <= 32)
        {
            name += " - " + player;
            player.clear();
        }
        std::memcpy(GuestPtr<char>(text), name.c_str(), name.size() + 1);
        *GuestPtr<be32>(info) = team.id;
        *GuestPtr<be32>(info + 4) = text;
        *GuestPtr<be32>(info + 4 + 16) = uint32_t(name.size());
        *GuestPtr<be32>(info + 4 + 20) = 79;                       // room: 16 or more is text elsewhere
        *GuestPtr<be32>(info + 48) = 0xFFFF;
        *GuestPtr<be32>(info + 48 + 4 + 20) = 15;
        std::memcpy(GuestPtr<char>(nameText), player.c_str(), player.size() + 1);
        *GuestPtr<be32>(info + 48 + 32) = nameText;
        *GuestPtr<be32>(info + 48 + 32 + 16) = uint32_t(player.size());
        *GuestPtr<be32>(info + 48 + 32 + 20) = 79;
        *GuestPtr<be32>(which) = side;
        call.r3.u64 = screen;
        call.r4.u64 = which;
        call.r5.u64 = info;
        call.r6.u64 = 0;
        GUEST_FUNC(82CA5CB0)(call, base);
        ctx.fpscr = call.fpscr;
    }

    void ShowWaitingTeams(PPCContext& ctx, uint8_t* base)
    {
        const uint32_t screen = g_matchUp.screen, state = *GuestPtr<be32>(screen + 0x6C);
        if (!state) return;
        PPCContext call = ctx;
        GUEST_FUNC(82DF29A8)(call, base);
        const uint32_t me = call.r3.u32;
        const uint32_t first = *GuestPtr<be32>(state + 0x210), end = *GuestPtr<be32>(state + 0x214);
        for (uint32_t at = first, k = 0; at + 392 <= end && k < 2; at += 392, ++k)
        {
            uint32_t side = *GuestPtr<be32>(at + 0x70);
            // As 82BC2FF8 has it: a lone player is at home.
            if (end - first == 392) side = 0;
            if (side > 1 || !g_matchUp.waiting[side]) continue;
            TeamOfSide team;
            if (*GuestPtr<be32>(at + 0x20) == me) team = OnlineTeam();
            else if (auto* service = online::Get()) team = TeamFromWords(service->Introduction());
            if (team.id == 0 || team.id > 0x3FFFF || team.name.empty()) continue;
            g_matchUp.waiting[side] = false;
            ShowTeam(ctx, base, screen, side, team, GuestStdString(at + 4));
            if (kernel::OnlineProbe())
            {
                char line[160];
                std::snprintf(line, sizeof line, "matching: side %u shows team %u '%s'", side, team.id, team.name.c_str());
                kernel::ProbeLog(line);
            }
        }
    }
}

// A team's data copied from r4 to r3, by the menus too: who handles which team, once each.
GUEST_HOOK(82BE9E60)
{
    if (kernel::OnlineProbe())
    {
        static std::mutex lock;
        static std::set<std::pair<uint32_t, uint32_t>> seen;
        const uint32_t from = ctx.r4.u32, id = *GuestPtr<be32>(from), by = uint32_t(ctx.lr);
        std::lock_guard guard(lock);
        if (seen.size() < 80 && seen.emplace(id, by).second)
        {
            char name[71]{}, line[180];
            std::memcpy(name, GuestPtr<char>(from + 4), 70);
            std::snprintf(line, sizeof line, "matching: team %08X '%s' copied from %08X by %08X", id, name, from, by);
            kernel::ProbeLog(line);
        }
    }
    GUEST_ORIG(82BE9E60)(ctx, base);
}

GUEST_HOOK(82BC2FF8)
{
    if (kernel::OnlineProbe())
    {
        const uint32_t self = ctx.r3.u32, side = ctx.r4.u32, state = *GuestPtr<be32>(self + 0x6C);
        const uint32_t first = *GuestPtr<be32>(state + 0x210), end = *GuestPtr<be32>(state + 0x214);
        const uint32_t count = (end - first) / 392;
        char line[240];
        int n = std::snprintf(line, sizeof line, "matching: panel %u, widget %08X, %u member(s)", side,
                              side < 2 ? uint32_t(*GuestPtr<be32>(self + 0x7C + side * 4)) : 0, count);
        for (uint32_t k = 0; k < count && k < 2; ++k)
        {
            const uint32_t at = first + k * 392;
            n += std::snprintf(line + n, sizeof line - n, "; pid %u side %u '%s'", uint32_t(*GuestPtr<be32>(at + 0x20)),
                               uint32_t(*GuestPtr<be32>(at + 0x70)), GuestStdString(at + 4).c_str());
        }
        kernel::ProbeLog(line);
    }
    const uint32_t screen = ctx.r3.u32, side = ctx.r4.u32;
    GUEST_ORIG(82BC2FF8)(ctx, base);
    if (side > 1 || !QuickMatchScreen()) return;
    if (auto* service = online::Get())
        if (const TeamOfSide mine = OnlineTeam(); mine.id) service->Introduce(TeamWords(mine));
    if (g_matchUp.screen != screen) g_matchUp = { screen, {} };
    g_matchUp.waiting[side] = true;
}

// The search screen, once a frame: the opponent's team may come after their name.
GUEST_HOOK(82BC3860)
{
    const uint32_t screen = ctx.r3.u32;
    GUEST_ORIG(82BC3860)(ctx, base);
    if (screen == g_matchUp.screen && (g_matchUp.waiting[0] || g_matchUp.waiting[1])) ShowWaitingTeams(ctx, base);
}

// (names, string, account): the name Live has for an account, out of what XUserFindUsers
// answered (24 bytes each: the account, the name), written over the one the game server
// sent. There is no Live here and every answer is empty, which left players nameless on
// the search screen: the server's name stays then.
GUEST_HOOK(82F74060)
{
    const uint32_t list = *GuestPtr<be32>(ctx.r3.u32 + 72), count = *GuestPtr<be32>(ctx.r3.u32 + 76);
    for (uint32_t k = 0; list && k < count && k < 1000; ++k)
    {
        if (*GuestPtr<be64>(list + k * 24) != ctx.r5.u64) continue;
        if (*GuestPtr<uint8_t>(list + k * 24 + 8)) break;
        ctx.r3.u64 = 0;
        return;
    }
    GUEST_ORIG(82F74060)(ctx, base);
}

// The session object's own step, once a frame: state +0x48 (1 = being made,
// 2 = being joined, 7 = ready, 0xC = failed), step of that state's list +0x50.
GUEST_HOOK(82F25DA8)
{
    const uint32_t self = ctx.r3.u32, state = *GuestPtr<be32>(self + 0x48), step = *GuestPtr<be32>(self + 0x50);
    GUEST_ORIG(82F25DA8)(ctx, base);
    const uint32_t now = *GuestPtr<be32>(self + 0x48);
    if (now == state || !kernel::OnlineProbe()) return;
    char line[120];
    std::snprintf(line, sizeof line, "matching: session %u -> %u at step %u", state, now, step);
    kernel::ProbeLog(line);
}

GUEST_HOOK(82DE5008)
{
    if (kernel::OnlineProbe())
    {
        char line[120];
        std::snprintf(line, sizeof line, "login: task %08X failed with code %d", ctx.r3.u32, ctx.r4.s32);
        kernel::ProbeLog(line);
    }
    GUEST_ORIG(82DE5008)(ctx, base);
}

// The connection manager's server table (list at +0x128, 0x40-byte entries:
// svrtype string, svraddr string at +0x1C, port at +0x38) only ever holds the
// GATE entry from the title's config; the ACCOUNT and MENU servers of our
// SVRLIST answer never reach it, so TaskConnectAccount found no server
// (OnlineLoginTaskConnectAccount.cpp:174). The address there is not what the
// socket uses (that comes from the title-server list, all our stand-in), so in
// probe mode answer any other server type with the GATE entry.
// sub_82F3B0F8: count servers of a type (r4 name). sub_82F3B180: address string
// of the index-th (r5) one, or 0. sub_82F3B230: its port.
namespace
{
    constexpr uint32_t kGuestGateName = 0x8219A3C4; // "GATE" in the image

    bool ProbeServerFallback(PPCContext& ctx, uint32_t& name, uint32_t& index)
    {
        if (!kernel::OnlineProbe() || ctx.r3.u32 != 0) return false;
        if (std::strcmp(GuestPtr<const char>(name), "GATE") == 0) return false;
        name = kGuestGateName;
        index = 0;
        return true;
    }
}

GUEST_HOOK(82F3B0F8)
{
    const uint32_t list = ctx.r3.u32;
    uint32_t name = ctx.r4.u32, index = 0;
    GUEST_ORIG(82F3B0F8)(ctx, base);
    if (ProbeServerFallback(ctx, name, index))
    {
        ctx.r3.u64 = list; ctx.r4.u64 = name;
        GUEST_ORIG(82F3B0F8)(ctx, base);
    }
}

GUEST_HOOK(82F3B180)
{
    const uint32_t list = ctx.r3.u32;
    uint32_t name = ctx.r4.u32, index = ctx.r5.u32;
    const std::string type = kernel::OnlineProbe() ? std::string(GuestPtr<const char>(name)) : std::string();
    GUEST_ORIG(82F3B180)(ctx, base);
    bool stood_in = false;
    if (ProbeServerFallback(ctx, name, index))
    {
        ctx.r3.u64 = list; ctx.r4.u64 = name; ctx.r5.u64 = index;
        GUEST_ORIG(82F3B180)(ctx, base);
        stood_in = true;
    }
    if (kernel::OnlineProbe())
    {
        char line[160];
        std::snprintf(line, sizeof line, "login: server %s -> %s%s", type.c_str(),
                      ctx.r3.u32 ? GuestPtr<const char>(ctx.r3.u32) : "(none)", stood_in ? " (GATE's entry)" : "");
        kernel::ProbeLog(line);
    }
}

GUEST_HOOK(82F3B230)
{
    const uint32_t list = ctx.r3.u32;
    uint32_t name = ctx.r4.u32, index = ctx.r5.u32;
    GUEST_ORIG(82F3B230)(ctx, base);
    if (ProbeServerFallback(ctx, name, index))
    {
        ctx.r3.u64 = list; ctx.r4.u64 = name; ctx.r5.u64 = index;
        GUEST_ORIG(82F3B230)(ctx, base);
    }
}

// sub_82F5F020 steps the server-move machine (state at +0x48, server type
// +0x60, index +0x64); log each change of state.
GUEST_HOOK(82F5F020)
{
    const uint32_t self = ctx.r3.u32;
    const uint32_t before = *GuestPtr<be32>(self + 0x48);
    GUEST_ORIG(82F5F020)(ctx, base);
    const uint32_t after = *GuestPtr<be32>(self + 0x48);
    if (before != after && kernel::OnlineProbe())
    {
        char line[160];
        std::snprintf(line, sizeof line, "login: connection state %u -> %u (server type %u #%u, failed %u)",
                      before, after, uint32_t(*GuestPtr<be32>(self + 0x60)), uint32_t(*GuestPtr<be32>(self + 0x64)),
                      unsigned(*GuestPtr<uint8_t>(self + 0x50)));
        kernel::ProbeLog(line);
    }
}

// sub_82DEAA58 (TaskCheckEula): true when the EULA version the save agreed to
// differs from the server's, which sends the login to TaskGetEula. That task
// fetches the agreement text from a URL the URL list must name (type looked up
// by a name we can't serve), fails at OnlineLoginTaskGetEula.cpp:120 and ends the
// login with "ไม่สามารถส่งหรือรับข้อมูลได้". The stand-in server has no EULA to
// show, so in probe mode answer "already agreed" and go on to TaskConnectAccount.
GUEST_HOOK(82DEAA58)
{
    if (kernel::OnlineProbe())
    {
        kernel::ProbeLog("login: EULA check answered 'already agreed'");
        ctx.r3.u64 = 0;
        return;
    }
    GUEST_ORIG(82DEAA58)(ctx, base);
}

// Live Update (LiveDataSetFlow.cpp, step function sub_83A12680, state at
// +0x64): state 1 sends CmdGetLivedataList, an HTTP fetch from the "pes_web"
// title server the stand-in doesn't serve, so it failed at line 358 ("ไม่สามารถ
// นำข้อมูล Live Update ไปใช้ได้") and the login into myClub with it. In probe
// mode skip the fetch: go straight to state 28, the flow's normal finish.
GUEST_HOOK(83A12680)
{
    if (kernel::OnlineProbe() && uint32_t(*GuestPtr<be32>(ctx.r3.u32 + 0x64)) == 1)
    {
        kernel::ProbeLog("login: Live Update list skipped (no pes_web server)");
        *GuestPtr<be32>(ctx.r3.u32 + 0x64) = 0x1C;
    }
    GUEST_ORIG(83A12680)(ctx, base);
}

#define PES18_LOGIN_TASK(addr, name) GUEST_HOOK(addr) { LoginTask(name); GUEST_ORIG(addr)(ctx, base); }
PES18_LOGIN_TASK(82DEC540, "ConnectGate")
PES18_LOGIN_TASK(82DEBF10, "GetCommonInformation")
PES18_LOGIN_TASK(82DEBA50, "GetGlobalInformationList")
PES18_LOGIN_TASK(82DEACD8, "GetGlobalInformationBodyText")
PES18_LOGIN_TASK(82DEABD8, "CheckEula")
PES18_LOGIN_TASK(82DE6AB8, "ApplyLiveUpdate")
PES18_LOGIN_TASK(82DE4CD8, "WarningManner")
PES18_LOGIN_TASK(82DE49A0, "WarningNat")
PES18_LOGIN_TASK(82DE43C8, "QualityTest")
PES18_LOGIN_TASK(82DE3F88, "GetPrivateInformationList")
PES18_LOGIN_TASK(82DE3C20, "GetPrivateInformationBodyText")
PES18_LOGIN_TASK(82DE2C58, "SaveSystemData")
PES18_LOGIN_TASK(82DE1DC8, "Error")
PES18_LOGIN_TASK(82DE15D8, "FinishLoginSucceeded")
PES18_LOGIN_TASK(82DE15F0, "FinishLoginFailed")
PES18_LOGIN_TASK(82DEB618, "MenuInformationList")
PES18_LOGIN_TASK(82DE39C0, "GlobalInfoNotice")
PES18_LOGIN_TASK(82DEA560, "GetEura")
PES18_LOGIN_TASK(82DEA260, "MenuAgreement")
PES18_LOGIN_TASK(82DE8C98, "ConnectAccount")
PES18_LOGIN_TASK(82DE83D0, "ConnectAccount2")
PES18_LOGIN_TASK(82DE72C8, "ConnectMenu")
PES18_LOGIN_TASK(82DE5218, "ConnectMenu2")
PES18_LOGIN_TASK(82DE3A68, "PrivateInfoNotice")
PES18_LOGIN_TASK(82DE2790, "End")
#undef PES18_LOGIN_TASK

// The handler table at 83D5DE00 (UI messages) points into the middle of
// sub_83353288 at 83353368, which the function bounds left without a function
// of its own, so the call was skipped with r3 still holding the message
// pointer -- a "handled" answer the caller never meant. The formation screen
// sends it hundreds of times a second while a man is dragged. The handler is
// tiny: message ids 0x947, 0x92C, 0x92B, 0x4E6, 0x4E2 and 0x480 go on to
// sub_833521E0 with r4 = 0x1D, every other id answers -4. Splitting the whole
// table into functions (2c0e6fc) hung matches, so only this entry is filled.
PPC_FUNC(pes_handler_83353368)
{
    const uint32_t id = uint16_t(*GuestPtr<be16>(ctx.r3.u32 + 8));
    switch (id)
    {
    case 0x947: case 0x92C: case 0x92B: case 0x4E6: case 0x4E2: case 0x480:
        ctx.r4.u64 = 0x1D;
        sub_833521E0(ctx, base);
        return;
    default:
        ctx.r3.s64 = -4;
        return;
    }
}

void pes17::FillHandlerSlots(uint8_t* base)
{
    *(PPCFunc**)(base + guest::FunctionSlotOffset(0x83353368u, uint32_t(PPC_CODE_BASE))) = pes_handler_83353368;
}

// ---- the player database, for the online server -------------------------------
// sub_82F9A590 keeps a table the title has read and unpacked from
// common/etc/pesdb. By the first one the packs are in, which is when the coaches
// with a picture are looked up for the server.
namespace
{
    // Which coaches have a picture (the others show a grey head): to the log, so the
    // server can offer those. Once a run, off the game's threads.
    void LogCoachPictures()
    {
        for (const auto& folder : { kernel::GameRoot(), kernel::SaveRoot().parent_path() / "Mods" })
        {
            std::error_code error;
            for (std::filesystem::recursive_directory_iterator it(folder, error), end; !error && it != end; it.increment(error))
            {
                if (it->path().extension() != ".cpk") continue;
                // One line an archive: the log folds lines that differ only in numbers.
                std::string line;
                for (const auto& name : cpk_watch::NamesIn(it->path(), "common/render/symbol/coach"))
                    line += ' ' + name.substr(0, name.find('.'));
                if (!line.empty()) LOGI("db: coach pictures in %s:%s", it->path().filename().string().c_str(), line.c_str());
            }
        }
    }
}

GUEST_HOOK(82F9A590)
{
    static std::once_flag once;
    if (kernel::OnlineProbe()) std::call_once(once, [] { std::thread(LogCoachPictures).detach(); });
    GUEST_ORIG(82F9A590)(ctx, base);
}

// ---- coach pictures ------------------------------------------------------------
// 82DC0B88 makes the path of a coach's picture. It looks for coach_<id>.png only for
// coaches the database marks as having one, or when the request says so (byte 7), and
// gives the grey head to the rest without looking. A mod can add a picture for any
// coach, so the file is always looked for; without one the grey head stays. Requests
// with a team (byte 6) take the team's picture and are left alone.
GUEST_HOOK(82DC0B88)
{
    uint8_t* request = GuestPtr<uint8_t>(ctx.r4.u32);
    const uint8_t before = request[7];
    if (!request[6]) request[7] = 1;
    GUEST_ORIG(82DC0B88)(ctx, base);
    request[7] = before;
}

// ---- skipping replays ---------------------------------------------------------
// The replays after goals and chances run from a director object (step function
// 83A17958). Once its fade is over it asks 83A1A5C8 every frame "does the player
// want to skip?"; a yes makes it take its own way out: the closing fade, next cut
// = 0x10 (none), and back to the match. The title's own answer never came to yes
// on a phone, whatever was pressed: it can be held back by an option (the byte
// 83A1A310 tests, at +0x36C) and otherwise reads one button of its own pad object.
// So the answer is given here, from the app's skip button. Not from the pad: the
// highlights shown after a match use A (next) and START (back) themselves.
// Highlights have a director of their own, which asks 83A1EFA8 and honours the
// "skip" flag at +0x11.
namespace
{
    std::atomic<int64_t> g_skipAsked{ 0 };     // when the player asked (ms, 0: not)
    std::atomic<int64_t> g_skippableAt{ 0 };   // when a director last took the question
    int64_t NowMs()
    {
        return std::chrono::duration_cast<std::chrono::milliseconds>(
            std::chrono::steady_clock::now().time_since_epoch()).count();
    }
    bool SkipAsked()
    {
        const int64_t at = g_skipAsked.load(std::memory_order_relaxed);
        return at && NowMs() - at < 3000;
    }
    // *(83D29A18) is the title's online session. Signed out it is not null but a stand-in
    // at 83D29A44 (83AA1900 puts it back), which answers every question with "no".
    // A match online is stepped by both phones together: one of them leaving a scene
    // alone would put them out of step, so nothing is skipped from here then.
    bool PlayingOnline()
    {
        const uint32_t session = uint32_t(*GuestPtr<be32>(0x83D29A18));
        return session && session != 0x83D29A44;
    }
}
namespace pes
{
    bool ReplaySkippable() { return NowMs() - g_skippableAt.load(std::memory_order_relaxed) < 400; }
    void SkipReplay() { if (ReplaySkippable()) g_skipAsked.store(NowMs(), std::memory_order_relaxed); }
}

GUEST_HOOK(83A1A5C8)
{
    const uint32_t self = ctx.r3.u32;
    // Cut type 10 is the replay opened from the pause menu: the player works that
    // one with the pad and leaves it by its own menu. Online: see PlayingOnline.
    const bool own = *GuestPtr<uint8_t>(self + 0x0A) == 10 || PlayingOnline();
    const int64_t now = NowMs();
    if (!own && now - g_skippableAt.exchange(now, std::memory_order_relaxed) > 1000)
        LOGI("replay: starts, cut %u, controller %u, reads %s", *GuestPtr<uint8_t>(self + 0x0A),
             *GuestPtr<uint8_t>(self + 0x09), *GuestPtr<uint8_t>(self + 0x3C8) ? "one pad" : "any pad");
    GUEST_ORIG(83A1A5C8)(ctx, base);
    if (own) return;
    if (ctx.r3.u8) { LOGI("replay: skipped by the title itself"); g_skipAsked.store(0); return; }
    if (!SkipAsked()) return;
    // Not while a fade runs: the title doesn't take a skip then either.
    sub_838E1860(ctx, base);                       // the fade manager
    ctx.r4.u64 = *GuestPtr<be32>(self + 0x2C);     // this director's fade
    sub_838E1B38(ctx, base);                       // is it still?
    const bool still = ctx.r3.u8 != 0;
    ctx.r3.u64 = still ? 1 : 0;
    if (still)
    {
        g_skipAsked.store(0);
        LOGI("replay: skipped by the player");
    }
}

GUEST_HOOK(83A1EFA8)
{
    if (PlayingOnline()) { GUEST_ORIG(83A1EFA8)(ctx, base); return; }
    const uint32_t self = ctx.r3.u32;
    g_skippableAt.store(NowMs(), std::memory_order_relaxed);
    uint8_t& flag = *GuestPtr<uint8_t>(self + 0x11);
    const uint8_t before = flag;
    const bool asked = SkipAsked();
    if (asked) flag = 1;
    GUEST_ORIG(83A1EFA8)(ctx, base);
    if (!asked) return;
    if (ctx.r3.u8) { g_skipAsked.store(0); LOGI("replay: highlight skipped by the player"); }
    else flag = before;   // not yet (a fade): ask again next frame
}

// ---- the end of an online match --------------------------------------------------
// After full time each phone closes the match on its own (Online/Match/ProcEnd) and
// then hangs up. The one that is a moment later sees the line go before it has
// finished, and takes the match for a broken one: "disconnected" (82E208B0, GNCX331)
// though the result is in (2026-12-24 logs, an iPhone and an iPad). 82EF7578 is "has
// the other phone gone?": during that step the answer waits, for this phone to finish.
// Past the wait the title goes its own way, as before.
GUEST_HOOK(82EF7578)
{
    static std::atomic<int64_t> s_gone{ 0 };
    GUEST_ORIG(82EF7578)(ctx, base);
    if (!ctx.r3.u8 || pes::CurrentProcedure() != "Online/Match/ProcEnd") return;
    constexpr int64_t kWait = 4000;
    const int64_t now = NowMs();
    int64_t since = s_gone.load();
    if (!since || now - since > 60000)
    {
        s_gone.store(since = now);
        kernel::ProbeLog("the match is over and the other phone hung up first; finishing here");
    }
    if (now - since < kWait) ctx.r3.u64 = 0;
}

// ---- skipping the celebration after a goal ---------------------------------------
// The match has a manager of its scenes (its step is 82645A68): +0x1C10 the state
// (2: a scene is being got ready while the scorer runs about, 14 and 15: it plays,
// 17: called off), +0x10544 the scene, whose first word is its id (3xxxx: a goal).
// 82645348 is its one gate for leaving a scene early, asked every frame with "does
// a player want to skip?" in r4, and takes the scene down in order. The title fills
// r4 from the pads (826431C8), but after a goal only from the pad of the scorer's
// side, so the other side's celebration, the computer's too, could not be skipped.
// The app's skip button answers here. Not online: the two phones have to agree.
namespace
{
    uint32_t Word(uint32_t at) { return uint32_t(*GuestPtr<be32>(at)); }

    // The title does not call off a scene still being got ready within a second of
    // the goal, or while the scorer is in the middle of an action (kind 0x51) or off
    // the pitch: same conditions here.
    bool ScorerCanStop(const PPCContext& now, uint8_t* base, uint32_t manager)
    {
        const uint32_t match = Word(0x83DDF890);
        const uint32_t rules = Word(match + 292), limits = Word(match + 6112);
        const uint32_t holder = Word(manager + 0x1054C);
        if (!rules || !limits || !holder) return false;
        PPCContext ctx = now;
        sub_83846F80(ctx, base);                       // frames in a second
        if (Word(rules + 4492) <= ctx.r3.u32) return false;   // just scored
        ctx.r3.u64 = Word(holder);
        ctx.r4.u64 = uint64_t(Word(rules + 5480)) << 32 | Word(rules + 5484);
        sub_82A83BE0(ctx, base);                       // the scorer's number, 0-21
        const int32_t player = ctx.r3.s32;
        if (player < 0 || player >= 22) return true;
        ctx.r3.u64 = match; ctx.r4.s64 = player;
        sub_82A64490(ctx, base);                       // what they are doing
        if ((Word(ctx.r3.u32) & 0xFF000000u) == 0x51000000u) return false;
        ctx.r3.u64 = match; ctx.r4.s64 = player;
        sub_82A644B8(ctx, base);                       // where they are
        const auto number = [](uint32_t at) { const uint32_t v = Word(at); float f; std::memcpy(&f, &v, 4); return f; };
        return std::fabs(number(ctx.r3.u32 + 1360)) < number(limits) &&
               std::fabs(number(ctx.r3.u32 + 1368)) < number(limits + 4);
    }

    bool GoalSceneCanEnd(const PPCContext& ctx, uint8_t* base, uint32_t manager)
    {
        const uint32_t scene = Word(manager + 0x10544);
        if (!scene) return false;
        const uint32_t ids = Word(scene + 4);
        if (!ids || ids == Word(scene + 8) || Word(ids) >> 16 != 3) return false;
        // The phases of a match in which the gate honours r4.
        const uint32_t phase = Word(manager + (*GuestPtr<uint8_t>(manager + 884) + 201u) * 4);
        if (!((phase >= 4 && phase <= 8) || phase == 44 || phase == 47 || phase == 49 || phase == 52)) return false;
        const uint32_t state = Word(manager + 0x1C10);
        if (state != 2 && state != 14 && state != 15) return false;
        if (PlayingOnline()) return false;
        return state != 2 || ScorerCanStop(ctx, base, manager);
    }
}

GUEST_HOOK(82645348)
{
    const uint32_t manager = ctx.r3.u32;
    bool asked = false;
    uint32_t state = 0;
    if (GoalSceneCanEnd(ctx, base, manager))
    {
        const int64_t now = NowMs();
        state = Word(manager + 0x1C10);
        if (now - g_skippableAt.exchange(now, std::memory_order_relaxed) > 1000)
            LOGI("goal scene: can be skipped, scene %X, state %u", Word(Word(Word(manager + 0x10544) + 4)), state);
        asked = SkipAsked();
        if (asked) ctx.r4.u64 = 1;
    }
    GUEST_ORIG(82645348)(ctx, base);
    if (asked && ctx.r3.u8)
    {
        g_skipAsked.store(0);
        LOGI("goal scene: skipped by the player, state %u -> %u", state, Word(manager + 0x1C10));
    }
}

// ---- a Master League news item that never finds its second player ----------------
// sub_8307B5D0 picks a player of a team for a news item (r3 -> where his id goes, r5 the
// team, r6 out of how many of its best). An item about two players (sub_83076440 and its
// like) asks again until the second differs from the first, without end. After a skipped
// match a team can have a single one that fits: every answer is the same then, and the
// loading after the match never finished (player reports 39, 65 and 68). When the same
// place in the code gets the same answer that often in a row, chance is ruled out, and
// another player of the same team is given instead.
GUEST_HOOK(8307B5D0)
{
    struct Asked { uint32_t lr, sp, team; uint64_t answer; uint32_t times; };
    static thread_local Asked last{};
    constexpr uint32_t kPatience = 64;      // of three players, 64 times the same by chance: 1 in 10^30

    const uint32_t out = ctx.r3.u32, team = ctx.r5.u32, best = ctx.r6.u32;
    const uint32_t lr = uint32_t(ctx.lr), sp = ctx.r1.u32;
    GUEST_ORIG(8307B5D0)(ctx, base);
    const uint64_t answer = *GuestPtr<be64>(out);
    if (last.lr != lr || last.sp != sp || last.team != team || last.answer != answer)
    {
        last = { lr, sp, team, answer, 1 };
        return;
    }
    if (++last.times < kPatience) return;

    // A player's id is its first 16 bits and its last 32; what lies between is padding.
    const auto same = [](uint64_t a, uint64_t b) { return (a >> 48) == (b >> 48) && uint32_t(a) == uint32_t(b); };
    const uint64_t nobody = *GuestPtr<be64>(0x83D7B61C);
    PPCContext call = ctx;                  // the answer in ctx stays as it is
    sub_831CB940(call, base);               // the title's databases
    call.r3.u64 = Word(call.r3.u32 + 48);
    call.r4.u64 = team;
    sub_831D1F58(call, base);               // the team: up to 32 ids at 248, their number at 808
    const uint32_t record = call.r3.u32;
    const uint32_t count = record ? std::min<uint32_t>(*GuestPtr<be16>(record + 808) & 0x7F, 32) : 0;
    uint64_t other = nobody;
    // Further down the list each time, should the caller turn this one away too.
    for (uint32_t i = 0; i < count; i++)
    {
        const uint64_t id = *GuestPtr<be64>(record + 248 + (last.times + i) % count * 8);
        if (same(id, answer) || same(id, nobody)) continue;
        other = id;
        break;
    }
    *GuestPtr<be64>(out) = other;
    if (last.times == kPatience)
        LOGW("news: team %08X has one player for this item (best of %u, %u in the squad), asked from %08X; another one is taken",
             team, best, count, lr);
}
