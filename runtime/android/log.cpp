// The log on Android: logcat, and a file when the app asks for one.
//
// Nothing reads a process's stderr on Android -- it goes to /dev/null unless
// the device is set up for it -- so the log lines the desktop build prints
// have to be handed to the platform's logger instead. The app shows the tail
// of the same lines on its own screen, which is what a player attaches to a
// bug report.
#ifdef PES17_ANDROID

#include "android.h"
#include "../log.h"

#ifdef PES17_IOS
#include <os/log.h>
#else
#include <android/log.h>
#endif

#include <cerrno>
#include <chrono>
#include <cstdarg>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <deque>
#include <filesystem>
#include <mutex>
#include <pthread.h>
#include <string>
#include <unistd.h>
#include <vector>

namespace
{
    constexpr const char* kTag = "pes17";
    constexpr size_t kKeptLines = 400;     // what the app's log screen shows

    std::mutex g_lock;
    std::FILE* g_file = nullptr;
    std::FILE* g_fileExt = nullptr;
    std::string g_path;                    // of g_file
    size_t g_bytes = 0;                    // in g_file
    std::deque<std::string> g_tail;
    std::string g_status;

    constexpr uintmax_t kLauncherOnly = 64 * 1024;   // bytes; the launcher alone writes a few KB

    // A run's log is held to kMostBytes: past it the middle goes, and the start (the settings, the
    // memory the app was given) and the latest part stay. A player's phone wrote 18.8 GB in a night.
    constexpr size_t kMostBytes = 8 * 1024 * 1024;
    constexpr size_t kKeptStart = 256 * 1024;
    constexpr size_t kKeptEnd = 3 * 1024 * 1024;

    // Cuts the middle out of the file; says what is left. The file is read before it is emptied and
    // written in place, so this works on a full disk too.
    size_t CutMiddle(const std::string& path)
    {
        std::error_code failed;
        const uintmax_t size = std::filesystem::file_size(path, failed);
        if (failed) return 0;
        if (size <= kKeptStart + kKeptEnd) return size_t(size);
        std::vector<char> start(kKeptStart), end(kKeptEnd);
        std::FILE* f = std::fopen(path.c_str(), "rb");
        if (!f) return size_t(size);
        start.resize(std::fread(start.data(), 1, start.size(), f));
        end.resize(fseeko(f, off_t(size - kKeptEnd), SEEK_SET) == 0 ? std::fread(end.data(), 1, end.size(), f) : 0);
        std::fclose(f);
        // Whole lines only.
        while (!start.empty() && start.back() != '\n') start.pop_back();
        size_t from = 0;
        while (from < end.size() && end[from] != '\n') from++;
        from = from < end.size() ? from + 1 : 0;
        f = std::fopen(path.c_str(), "wb");
        if (!f) return size_t(size);
        std::fwrite(start.data(), 1, start.size(), f);
        std::fprintf(f, "[i] log: %llu KB left out here to keep this file small\n",
                     (unsigned long long)((size - start.size() - (end.size() - from)) / 1024));
        std::fwrite(end.data() + from, 1, end.size() - from, f);
        const off_t left = ftello(f);
        std::fclose(f);
        return left > 0 ? size_t(left) : 0;
    }

    // Holds g_lock.
    void WriteToFile(const char* text)
    {
        if (!g_file) return;
        std::fputs(text, g_file);
        std::fputc('\n', g_file);
        g_bytes += std::strlen(text) + 1;
        if (g_bytes <= kMostBytes) return;
        std::fclose(g_file);
        g_bytes = CutMiddle(g_path);
        g_file = std::fopen(g_path.c_str(), "a");
        if (g_file) std::setvbuf(g_file, nullptr, _IOLBF, 0);
    }

    // The most lines a second of one kind (log.h, Shape). Repeat folds the first hundred and
    // twenty-eight kinds only; any other could be written thousands of times a second.
    constexpr uint32_t kLinesASecond = 100;

    bool Flood(const std::string& line, uint32_t& before)
    {
        struct Kind { size_t shape; int64_t second; uint32_t lines; };
        static std::mutex lock;
        static Kind kinds[256] = {};
        const size_t shape = std::hash<std::string>{}(pes17log::Shape(line));
        const int64_t second = std::chrono::duration_cast<std::chrono::seconds>(
            std::chrono::steady_clock::now().time_since_epoch()).count();
        std::lock_guard guard(lock);
        Kind& kind = kinds[shape % 256];
        before = 0;
        if (kind.shape != shape || kind.second != second)
        {
            if (kind.shape == shape && kind.lines > kLinesASecond) before = kind.lines - kLinesASecond;
            kind = { shape, second, 0 };
        }
        return ++kind.lines > kLinesASecond;
    }

    // pes18.log -> pes18.prev.log
    std::string OlderName(const char* path)
    {
        std::string name = path;
        const size_t dot = name.rfind('.');
        const size_t slash = name.rfind('/');
        if (dot != std::string::npos && (slash == std::string::npos || dot > slash)) name.insert(dot, ".prev");
        else name += ".prev";
        return name;
    }

    std::FILE* OpenSingleLog(const char* path)
    {
        if (!path || !*path) return nullptr;
        // Two files: this run, and the last one that reached the game as <name>.prev.log.
        // A run that never left the launcher writes a few lines and does not push that one
        // out, however often the app is opened and closed.
        const std::string prev = OlderName(path);
        std::error_code ignored;
        const uintmax_t size = std::filesystem::file_size(path, ignored);
        if (!ignored && (size > kLauncherOnly || !std::filesystem::exists(prev, ignored)))
            std::rename(path, prev.c_str());
        std::FILE* f = std::fopen(path, "w");
        if (!f) return nullptr;
        std::setvbuf(f, nullptr, _IOLBF, 0);
        std::fprintf(f, "\n===== new run, pid %d =====\n", int(getpid()));
        std::fflush(f);
        return f;
    }
}

void android::OpenLogFile(const char* path)
{
    if (!path || !*path) return;
    std::lock_guard lock(g_lock);
    if (g_file) { std::fclose(g_file); g_file = nullptr; }
    if (g_fileExt) { std::fclose(g_fileExt); g_fileExt = nullptr; }

    g_file = OpenSingleLog(path);
    g_path = path;
    g_bytes = 0;

#ifndef PES17_IOS   // on iOS the logs folder is in the app's documents: a copy would be the same file twice
    const auto& ext = android::GetPaths().external;
    if (!ext.empty())
    {
        const char* slash = std::strrchr(path, '/');
        const std::string extPath = ext + "/" + (slash ? slash + 1 : "game.log");
        if (extPath != path)
        {
            g_fileExt = OpenSingleLog(extPath.c_str());
        }
    }
#endif
}

void android::TidyLogs(const char* folder, const char* oldCopies)
{
    std::error_code ignored;
    // Older builds kept up to seven logs and the player database in this folder.
    const std::filesystem::path in = folder;
    const std::filesystem::path prev = in / "pes18.prev.log", second = in / "pes18.prev2.log";
    const uintmax_t size = std::filesystem::file_size(prev, ignored);
    if ((ignored || size <= kLauncherOnly) && std::filesystem::exists(second, ignored))
        std::filesystem::rename(second, prev, ignored);
    for (const char* name : { "pes18.prev2.log", "pes18.prev3.log", "pes18.prev4.log", "pes18.prev5.log",
                              "crash-last.log", "pes18-db.bin" })
        std::filesystem::remove(in / name, ignored);

    std::vector<std::filesystem::path> big, copies;
    for (const auto& entry : std::filesystem::directory_iterator(folder, ignored))
        if (entry.path().extension() == ".log" && entry.file_size(ignored) > kMostBytes) big.push_back(entry.path());
    for (const auto& entry : std::filesystem::directory_iterator(oldCopies, ignored))
        if (entry.path().extension() == ".log" && entry.path().filename().string().rfind("pes18.", 0) == 0)
            copies.push_back(entry.path());
    // The copies first: on a full phone they are what makes room.
    for (const auto& path : copies) std::filesystem::remove(path, ignored);
    for (const auto& path : big) CutMiddle(path.string());
}

// ---- whatever the runtime prints rather than logs -------------------------
//
// crash.cpp writes the guest's backtrace to stderr, as it does on a desktop,
// and so do abort(), assert() and the C++ runtime on an uncaught exception.
// On Android none of that goes anywhere: an app's stdout and stderr are
// /dev/null unless the device has been told otherwise. So the two are
// replaced with a pipe and read back into this log, which is the difference
// between "it crashed" and a stack trace naming the guest function.
namespace
{
    int g_capture[2] = { -1, -1 };

    void* DrainStandardStreams(void*)
    {
        std::string line;
        char buffer[512];
        for (;;)
        {
            const ssize_t got = read(g_capture[0], buffer, sizeof buffer);
            if (got <= 0)
            {
                if (got < 0 && errno == EINTR) continue;
                break;
            }
            for (ssize_t i = 0; i < got; i++)
            {
                if (buffer[i] == '\n')
                {
                    if (!line.empty()) android::LogLine('E', line.c_str());
                    line.clear();
                }
                else if (line.size() < 2000)
                {
                    line.push_back(buffer[i]);
                }
            }
        }
        return nullptr;
    }
}

void android::CaptureStandardStreams()
{
    if (g_capture[0] >= 0) return;
    if (pipe(g_capture) != 0) return;

    // Unbuffered, so a crash handler's last words are not still sitting in
    // a buffer when the process dies.
    std::setvbuf(stdout, nullptr, _IONBF, 0);
    std::setvbuf(stderr, nullptr, _IONBF, 0);
    dup2(g_capture[1], STDOUT_FILENO);
    dup2(g_capture[1], STDERR_FILENO);

    pthread_t reader;
    if (pthread_create(&reader, nullptr, &DrainStandardStreams, nullptr) == 0)
    {
        pthread_detach(reader);
    }
}

void android::LogLine(char level, const char* text)
{
#ifdef PES17_IOS
    // The unified log (Console.app, or Xcode's console), as logcat is on Android.
    (void)kTag;
    os_log_with_type(OS_LOG_DEFAULT, level == 'E' ? OS_LOG_TYPE_ERROR : OS_LOG_TYPE_DEFAULT,
                     "pes17: %{public}s", text);
#else
    const int priority = level == 'E' ? ANDROID_LOG_ERROR
                       : level == 'w' ? ANDROID_LOG_WARN
                                      : ANDROID_LOG_INFO;
    __android_log_write(priority, kTag, text);
#endif

    std::lock_guard lock(g_lock);
    WriteToFile(text);
    if (g_fileExt)
    {
        std::fputs(text, g_fileExt);
        std::fputc('\n', g_fileExt);
    }
    // Warnings and errors are what a player is asked for; the rest of the
    // tail is context around them.
    g_tail.emplace_back(text);
    if (g_tail.size() > kKeptLines) g_tail.pop_front();
}

void android::SetStatus(const char* text)
{
    if (!text) return;
    std::lock_guard lock(g_lock);
    g_status = text;
}

std::string android::Status()
{
    std::lock_guard lock(g_lock);
    return g_status;
}

namespace android::detail
{
    std::string LogTail()
    {
        std::lock_guard lock(g_lock);
        std::string all;
        for (const std::string& line : g_tail) { all += line; all += '\n'; }
        return all;
    }
}

// The printf side, called by the macros in log.h.
namespace pes17log
{
    void AndroidWrite(char level, const char* format, ...)
    {
        va_list arguments;
        va_start(arguments, format);
        const std::string& line = Line(level, format, arguments);
        va_end(arguments);

        // Counted here against the same rule as the desktop build (log.h,
        // Repeat), because this is the log the app's own screen shows and the
        // player shares: a phone is where a line that repeats four hundred
        // times costs the most to read.
        const char* suffix = Repeat(line);
        if (!suffix) return;
        uint32_t before = 0;
        if (Flood(line, before)) return;
        std::string whole = line + suffix;
        if (before) whole += "  (" + std::to_string(before) + " more like it left out)";
        android::LogLine(level, whole.c_str());
    }
}

#endif  // PES17_ANDROID
