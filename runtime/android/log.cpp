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

namespace
{
    constexpr const char* kTag = "pes17";
    constexpr size_t kKeptLines = 400;     // what the app's log screen shows

    std::mutex g_lock;
    std::FILE* g_file = nullptr;
    std::FILE* g_fileExt = nullptr;
    std::deque<std::string> g_tail;
    std::string g_status;

    constexpr uintmax_t kLauncherOnly = 64 * 1024;   // bytes; the launcher alone writes a few KB

    // pes18.log -> pes18.prev<number>.log
    std::string OlderName(const char* path, const std::string& number)
    {
        std::string name = path;
        const size_t dot = name.rfind('.');
        const size_t slash = name.rfind('/');
        if (dot != std::string::npos && (slash == std::string::npos || dot > slash)) name.insert(dot, ".prev" + number);
        else name += ".prev" + number;
        return name;
    }

    std::FILE* OpenSingleLog(const char* path)
    {
        if (!path || !*path) return nullptr;
        // One run per file: the last run is kept as <name>.prev.log, and up to four
        // older ones that reached the game as <name>.prev2.log to .prev5.log. A run
        // that never left the launcher writes a few lines and is not worth a place.
        const std::string prev = OlderName(path, "");
        std::error_code ignored;
        if (std::filesystem::file_size(prev, ignored) > kLauncherOnly && !ignored)
        {
            for (int n = 4; n >= 2; n--)
                std::rename(OlderName(path, std::to_string(n)).c_str(), OlderName(path, std::to_string(n + 1)).c_str());
            std::rename(prev.c_str(), OlderName(path, "2").c_str());
        }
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
    if (g_file)
    {
        std::fputs(text, g_file);
        std::fputc('\n', g_file);
    }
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
        android::LogLine(level, (line + suffix).c_str());
    }
}

#endif  // PES17_ANDROID
