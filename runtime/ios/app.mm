// The iOS app: what the Kotlin app and jni.cpp are on Android.
//
// UIKit owns the main thread, so -- as on Android -- the game runs on a thread
// of its own with a large stack (the recompiled PowerPC nests deeply on the host
// stack), and talks to the app only through the android:: seam:
//
//   the view      a CAMetalLayer, handed to the presenter (window.cpp)
//   the pads      GCController, polled every display frame into input.cpp
//   the touches   the on-screen controls (touch.mm)
//   the files     Documents/Game, visible in Files as On My iPhone/PES2018/Game
//
// There is no installer screen: the extracted disc (default.xex, every .cpk,
// nxeart) is copied into Documents/Game with the Files app, and the app starts
// the game once default.xex is there.
#if defined(PES17_ANDROID) && defined(PES17_IOS)
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <QuartzCore/QuartzCore.h>
#import <GameController/GameController.h>
#import <WebKit/WebKit.h>

#include "../frame_rate.h"
#include "../android/android.h"
#include "../gpu/gpu.h"
#include "../apu/audio.h"
#include "../gpu/vulkan/renderer.h"
#include "../gpu/vulkan/live_settings.h"
#include "../install/install.h"
#include "../../launcher/disc.h"
#include "../install/crypto.h"
#include "../install/patches.h"
#include "../install/unzip.h"
#include "../log.h"
#include "../run.h"
#include "ios.h"
#include "finder.h"
#include "l10n.h"
#import "touch.h"
#import "download.h"
#import "remote_image.h"
#import "license.h"
#import "chat.h"
#import "lang.h"
#import "reports.h"
#import "cloudsave.h"
#import "donate.h"
#import "updater.h"
#import "glass.h"

#include <filesystem>
#include <pthread.h>
#include <sys/utsname.h>
#include <unistd.h>
#include <mach/mach.h>
#include <mach/mach_host.h>
#include <mach/task_info.h>
#include <mach/vm_statistics.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <netdb.h>

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <functional>
#include <fstream>
#include <mutex>
#include <string>
#include <thread>

namespace android::detail { std::string LogTail(); }
namespace pes { std::string CurrentProcedure(); bool ReplaySkippable(); void SkipReplay();
                bool TakePlanChanged(); }

// ---- what jni.cpp holds on Android ------------------------------------------
namespace
{
    android::Paths g_paths;
    std::mutex g_statsLock;
    android::Stats g_stats;
    std::atomic<bool> g_started{ false };
    std::string g_gameFolder;
    std::string g_downloadsFolder;
    std::string g_modsFolder;
    std::string g_logsFolder;

    // iOS thermal state is forwarded to the renderer's existing live dynamic-scale
    // controller. Values follow Android's 0..6 thermal-status scale:
    // nominal=0, fair=1, serious=3, critical=4.
    id g_thermalObserver = nil;

    void UpdateThermalStatus()
    {
        const NSProcessInfoThermalState state = NSProcessInfo.processInfo.thermalState;
        int status = 0;
        switch (state)
        {
            case NSProcessInfoThermalStateFair:     status = 1; break;
            case NSProcessInfoThermalStateSerious:  status = 3; break;
            case NSProcessInfoThermalStateCritical: status = 4; break;
            case NSProcessInfoThermalStateNominal:
            default:                                status = 0; break;
        }
        // A disabled protection mode must not trigger thermal scaling.
        if ([NSUserDefaults.standardUserDefaults boolForKey:@"thermal_protection"])
            vk::renderer::SetThermalStatus(status);
        else
            vk::renderer::SetThermalStatus(0);
        const bool hot = status >= 3 && [NSUserDefaults.standardUserDefaults boolForKey:@"thermal_protection"];
        if (frame_rate::Hot().exchange(hot) != hot)
            LOGW("ios: %s", hot ? "the phone is hot; holding the game to 30 fps until it cools"
                                : "the phone has cooled; back to the chosen frame rate");
    }

    void ObserveThermalState()
    {
        UpdateThermalStatus();
        if (g_thermalObserver) return;
        g_thermalObserver = [NSNotificationCenter.defaultCenter
            addObserverForName:NSProcessInfoThermalStateDidChangeNotification
                        object:nil queue:NSOperationQueue.mainQueue
                    usingBlock:^(NSNotification*) { UpdateThermalStatus(); }];
    }

    // ---- installing from a disc image on the phone ---------------------------
    // The port's own installer (install::InstallFrom, the Android app's) reads
    // an Xbox 360 .iso directly and copies only what the game uses -- default.xex,
    // the .cpk archives and nxeart -- checking default.xex against the one this
    // build was made from. The source image is removed after a successful install.
    std::atomic<bool> g_installing{ false };
    std::atomic<bool> g_installFailed{ false };
    std::atomic<bool> g_importingDisc{ false };
    // Prefer the exact disc image the player just selected over older imports.
    std::string g_selectedDiscImage;
    std::mutex g_installLock;
    std::string g_installText;
    // Unpacking CON-wrapped patch archives (a few hundred MB each) runs off the
    // main thread; the game must not start until it finishes, or it would read a
    // container as a .cpk and hang on the loading screen.
    std::atomic<bool> g_repairingPatches{ false };
    std::mutex g_repairLock;
    std::string g_repairText;

    bool RemoveInstalledDiscImage(const std::string& image)
    {
        if (image.empty()) return false;
        NSString* path = [NSString stringWithUTF8String:image.c_str()];
        NSError* error = nil;
        if (![NSFileManager.defaultManager removeItemAtPath:path error:&error])
        {
            LOGW("ios: install succeeded but source ISO cleanup failed: %s (%s)",
                 image.c_str(), error.localizedDescription.UTF8String ?: "unknown error");
            return false;
        }
        LOGI("ios: installed successfully; source ISO removed: %s", image.c_str());
        return true;
    }

    void InstallReport(const char* file, uint64_t done, uint64_t total, void*)
    {
        char text[512];
        // Bytes a second over the last few seconds, for installs from the
        // network where this is the download speed.
        static double lastTime = 0, speed = 0;
        static uint64_t lastDone = 0;
        const double now = CACurrentMediaTime();
        if (done < lastDone || lastTime == 0) { lastDone = done; lastTime = now; speed = 0; }
        else if (now - lastTime >= 1.0)
        {
            const double sample = double(done - lastDone) / (now - lastTime);
            speed = speed > 0 ? 0.7 * speed + 0.3 * sample : sample;
            lastDone = done; lastTime = now;
        }
        if (total)
        {
            // "ไฟล์ 3/41 · dt34_x36.cpk · 42.1% · 3.10/7.36 GB · 12.3 MB/s"
            char rate[48] = "";
            if (speed > 0) std::snprintf(rate, sizeof rate, " · %.1f MB/s", speed / 1e6);
            std::snprintf(text, sizeof text, "%s · %.1f%% · %.2f/%.2f GB%s",
                          file && file[0] ? file : "ติดตั้ง",
                          100.0 * double(done) / double(total),
                          double(done) / 1e9, double(total) / 1e9, rate);
        }
        else
            std::snprintf(text, sizeof text, "⏳ %s", file && file[0] ? file : "กำลังเตรียมการติดตั้ง");
        {
            std::lock_guard lock(g_installLock);
            g_installText = text;
        }
        // InstallFrom runs on a worker thread. Publish each callback on the
        // main queue so the launcher can update its visible status/progress bar.
        const double fraction = total
            ? std::max(0.0, std::min(1.0, double(done) / double(total))) : -1.0;
        NSString *message = [NSString stringWithUTF8String:text] ?: PESTr(@"กำลังติดตั้งไฟล์ ISO…");
        dispatch_async(dispatch_get_main_queue(), ^{
            [NSNotificationCenter.defaultCenter postNotificationName:@"PESInstallProgressDidChange"
                object:nil userInfo:@{@"text": message, @"fraction": @(fraction)}];
        });
    }

    // Prefer the explicitly selected image, then the newest launcher download.
    // If no launcher download exists, use the newest manually imported ISO/XISO.
    // Directory enumeration order is unspecified, so never return the first match.
    std::string FindDiscImage()
    {
        if (!g_selectedDiscImage.empty() && access(g_selectedDiscImage.c_str(), F_OK) == 0)
            return g_selectedDiscImage;

        NSFileManager* fm = NSFileManager.defaultManager;
        NSString* bestPath = nil;
        NSDate* bestDate = nil;
        BOOL bestIsLauncherDownload = NO;
        for (const std::string& folder : { g_downloadsFolder, g_paths.external, g_gameFolder })
        {
            NSString* folderPath = [NSString stringWithUTF8String:folder.c_str()];
            NSArray<NSString*>* names = [fm contentsOfDirectoryAtPath:folderPath error:nil];
            for (NSString* name in names)
            {
                NSString* lower = name.lowercaseString;
                NSString* candidate = [folderPath stringByAppendingPathComponent:name];
                std::vector<std::filesystem::path> pieces;
                const bool splitImage = install::SplitImageParts(
                    std::filesystem::path(candidate.fileSystemRepresentation), pieces);
                if (![lower hasSuffix:@".iso"] && ![lower hasSuffix:@".xiso"] && !splitImage)
                    continue;

                NSDictionary* attributes = [fm attributesOfItemAtPath:candidate error:nil];
                if (![attributes[NSFileType] isEqualToString:NSFileTypeRegular])
                    continue;
                NSDate* modified = attributes[NSFileModificationDate] ?: [NSDate dateWithTimeIntervalSince1970:0];
                BOOL isLauncherDownload = [name hasPrefix:@"PES2018-"] && [lower hasSuffix:@".iso"];
                if (!bestPath ||
                    (isLauncherDownload && !bestIsLauncherDownload) ||
                    (isLauncherDownload == bestIsLauncherDownload && [modified compare:bestDate] == NSOrderedDescending))
                {
                    bestPath = candidate;
                    bestDate = modified;
                    bestIsLauncherDownload = isLauncherDownload;
                }
            }
        }
        return bestPath ? std::string(bestPath.fileSystemRepresentation) : std::string();
    }

    // An XEX alone is not an installed game. The launcher must not offer
    // PLAY until at least one non-empty CPK archive is present as well.
    bool IsGameInstalled()
    {
        // A previous install may have stopped halfway through. The installer
        // leaves this guard until all XEX/CPK files have been committed.
        const std::string guard = g_gameFolder + "/.installing";
        if (access(guard.c_str(), F_OK) == 0 && !g_installing.load())
        {
            // An install from a link that stopped keeps its guard and its
            // .part files, to resume. If the player then copied the files in
            // with the Files app, each .part has a finished file beside it:
            // drop those leftovers, and once none is left the guard goes too
            // (the checks below still need a good XEX and a CPK).
            namespace fs = std::filesystem;
            std::error_code ec;
            int dropped = 0, left = 0;
            for (const auto& entry : fs::recursive_directory_iterator(g_gameFolder, ec))
            {
                const fs::path part = entry.path();
                if (part.extension() != ".part" || !entry.is_regular_file(ec)) continue;
                fs::path done = part;
                done.replace_extension();
                std::error_code sizeError;
                if (fs::is_regular_file(done, sizeError) && fs::file_size(done, sizeError) > 0 && !sizeError)
                {
                    if (fs::remove(part, sizeError)) dropped++;
                }
                else
                    left++;
            }
            if (!ec && left == 0)
            {
                std::error_code removeError;
                fs::remove(guard, removeError);
                LOGI("install: an install that stopped was finished by hand (%d leftover .part file(s) removed); "
                     "the folder is checked as a whole game now", dropped);
            }
            else
                LOGI("install: an install that stopped is unfinished (%d file(s) still partly downloaded)", left);
        }
        if (access(guard.c_str(), F_OK) == 0) return false;

        const std::string xex = g_gameFolder + "/default.xex";
        struct stat info{};
        if (stat(xex.c_str(), &info) != 0 || !S_ISREG(info.st_mode) || info.st_size <= 0)
            return false;

        // A stale or mismatched executable must not make the launcher report
        // "ready": the runtime will reject it later, after the player taps Play.
        std::ifstream executable(xex, std::ios::binary);
        if (!executable) return false;
        install::crypto::Sha256 digest;
        char buffer[64 << 10];
        while (executable)
        {
            executable.read(buffer, sizeof(buffer));
            const std::streamsize count = executable.gcount();
            if (count > 0) digest.Update(buffer, size_t(count));
        }
        if (!executable.eof() || digest.FinalHex() != PES17_XEX_SHA256_SP)
            return false;

        // CPK archives may live in nested folders on extracted disc images.
        // Enumerate recursively, but never follow symlinks or accept directories.
        NSString* folder = [NSString stringWithUTF8String:g_gameFolder.c_str()];
        NSDirectoryEnumerator<NSURL*>* enumerator =
            [NSFileManager.defaultManager enumeratorAtURL:[NSURL fileURLWithPath:folder isDirectory:YES]
                               includingPropertiesForKeys:@[NSURLIsRegularFileKey, NSURLIsSymbolicLinkKey, NSURLFileSizeKey]
                                                  options:0
                                             errorHandler:^BOOL(NSURL*, NSError*) { return YES; }];
        for (NSURL* url in enumerator)
        {
            NSNumber* isRegular = nil;
            NSNumber* isSymlink = nil;
            NSNumber* fileSize = nil;
            if (![url getResourceValue:&isRegular forKey:NSURLIsRegularFileKey error:nil] ||
                ![url getResourceValue:&isSymlink forKey:NSURLIsSymbolicLinkKey error:nil] ||
                ![url getResourceValue:&fileSize forKey:NSURLFileSizeKey error:nil])
                continue;
            if (isSymlink.boolValue || !isRegular.boolValue || fileSize.unsignedLongLongValue == 0)
                continue;
            if ([url.lastPathComponent.lowercaseString hasSuffix:@".cpk"])
                return true;
        }
        return false;
    }

    void* GameThread(void*)
    {
        android::perf::PinToBigCores();
        const std::string image = g_gameFolder + "/default.xex";
        char imageArg[1024], rootArg[1024], program[] = "pes17";
        std::snprintf(imageArg, sizeof imageArg, "%s", image.c_str());
        std::snprintf(rootArg, sizeof rootArg, "%s", g_gameFolder.c_str());
        char* argv[] = { program, imageArg, rootArg, nullptr };
        LOGI("ios: starting the game from %s", imageArg);
        const int result = pes17::Run(3, argv);
        LOGI("ios: the run ended with %d", result);
        ios::detail::SetRunning(false);
        g_started.store(false);
        PESReportsGameRunning(false);
        return nullptr;
    }

    bool StartGameThread()
    {
        pthread_attr_t attributes;
        pthread_attr_init(&attributes);
        // 64 MB of address space, backed only as the stack grows (jni.cpp).
        pthread_attr_setstacksize(&attributes, 64u << 20);
        pthread_attr_setdetachstate(&attributes, PTHREAD_CREATE_DETACHED);
        pthread_t thread{};
        const int error = pthread_create(&thread, &attributes, &GameThread, nullptr);
        pthread_attr_destroy(&attributes);
        if (error != 0) LOGE("ios: the game thread would not start (%d)", error);
        return error == 0;
    }

    std::string Folder(NSSearchPathDirectory which)
    {
        NSArray<NSString*>* found = NSSearchPathForDirectoriesInDomains(which, NSUserDomainMask, YES);
        return found.count ? std::string(found.firstObject.UTF8String) : std::string();
    }

    void MakeFolder(const std::string& path)
    {
        [[NSFileManager defaultManager] createDirectoryAtPath:[NSString stringWithUTF8String:path.c_str()]
                                  withIntermediateDirectories:YES attributes:nil error:nil];
    }

    // Never delete an existing disc image or MOD before a replacement has
    // been copied successfully. Keep both imports by choosing a free filename.
    NSString* UniqueImportDestination(NSString* folder, NSString* filename)
    {
        NSFileManager* fm = NSFileManager.defaultManager;
        NSString* candidate = [folder stringByAppendingPathComponent:filename];
        if (![fm fileExistsAtPath:candidate]) return candidate;
        NSString* stem = filename.stringByDeletingPathExtension;
        NSString* ext = filename.pathExtension;
        for (NSUInteger n = 2; n < NSUIntegerMax; ++n)
        {
            NSString* numbered = ext.length
                ? [NSString stringWithFormat:@"%@-%lu.%@", stem, (unsigned long)n, ext]
                : [NSString stringWithFormat:@"%@-%lu", filename, (unsigned long)n];
            candidate = [folder stringByAppendingPathComponent:numbered];
            if (![fm fileExistsAtPath:candidate]) return candidate;
        }
        return [folder stringByAppendingPathComponent:
            [NSString stringWithFormat:@"%@-%@", NSUUID.UUID.UUIDString, filename]];
    }

    // What the inbox is for, where a player looking at it in Files will see it.
    void WriteInboxReadme(const std::string& inbox)
    {
        MakeFolder(inbox);
        const std::string path = inbox + "/README.txt";
        if (access(path.c_str(), F_OK) == 0) return;
        if (FILE* f = std::fopen(path.c_str(), "w"))
        {
            std::fputs(
                "วางไฟล์แพทช์ไว้ในโฟลเดอร์นี้ (PES2018/Inbox) แล้วปิดเกมสนิทและเปิดใหม่\n"
                "แพทช์ต้องเป็นของเวอร์ชัน Xbox 360 เท่านั้น\n"
                "Drop patch files in this folder (PES2018/Inbox), then close the game fully\n"
                "and open it again. Patches must be for the Xbox 360 version.\n\n"
                "* An Xbox 360 save package (CON/LIVE/PIRS file), e.g. an edit / option file with\n"
                "  player names, teams and kits: unpacked into saves/<its name>/.\n"
                "  Keep the package's original file name - it is the name the game looks for.\n"
                "  A save already there under that name is kept as saves/<name>.bak.\n"
                "* Any other file, e.g. dt80_x36.cpk: moved to PES2018/Mods and read instead of\n"
                "  the disc's file with the same name.\n"
                "* A folder: its contents are merged into PES2018/Mods, keeping their paths.\n"
                "* A .zip: unpacked and its files merged into PES2018/Mods (a single wrapper\n"
                "  folder inside is stepped into automatically).\n\n"
                "You can also organise mods yourself: make your own folders inside PES2018/Mods\n"
                "(e.g. a folder per mod) and put the .cpk files inside. The game reads one level\n"
                "of folders, so keep each file name unique across folders.\n\n"
                "What was imported is listed in imported.txt; the originals go to done/.\n"
                "To undo a mod, delete it from PES2018/Mods.\n", f);
            std::fclose(f);
        }
    }

    // ---- the Settings app page (cmake/ios/Settings.bundle) -------------------
    // The graphics presets (Settings > Performance > preset): each writes the
    // settings it stands for. Choosing any of those settings by hand turns the
    // preset to "custom".
    void ApplyQualityPreset(NSString* preset)
    {
        NSDictionary* values = @{
            @"low": @{ @"resolution": @"performance", @"aa_level": @"off", @"fxaa": @NO, @"shadow_quality": @"normal",
                       @"texture_detail": @"normal", @"crowd": @"reduced", @"dynamic_res": @NO, @"aniso": @"4",
                       @"framerate": @"30" },
            @"medium": @{ @"resolution": @"native", @"aa_level": @"on", @"fxaa": @NO, @"shadow_quality": @"normal",
                          @"texture_detail": @"normal", @"crowd": @YES, @"dynamic_res": @NO, @"aniso": @"8",
                          @"framerate": @"60" },
            @"high": @{ @"resolution": @"sharp", @"aa_level": @"4", @"fxaa": @YES, @"shadow_quality": @"sharp",
                        @"texture_detail": @"sharp", @"crowd": @YES, @"dynamic_res": @NO, @"aniso": @"16",
                        @"framerate": @"60" },
        }[preset];
        if (!values) return;
        NSUserDefaults* d = NSUserDefaults.standardUserDefaults;
        [values enumerateKeysAndObjectsUsingBlock:^(NSString* key, id value, BOOL*) { [d setObject:value forKey:key]; }];
        [d setObject:preset forKey:@"quality_preset"];
    }

    // The first launch picks a preset for the phone: A16 and newer (iPhone 14 Pro
    // and later) high, A15 medium, older low; iPads with an M chip high. Only when
    // nothing was set by hand yet.
    void AutoQualityPreset()
    {
        NSUserDefaults* d = NSUserDefaults.standardUserDefaults;
        if ([d objectForKey:@"auto_preset_v1"]) return;
        NSDictionary* mine = [d persistentDomainForName:NSBundle.mainBundle.bundleIdentifier ?: @""];
        struct utsname u;
        uname(&u);
        NSString* model = [NSString stringWithUTF8String:u.machine] ?: @"";
        int major = 0, minor = 0;
        NSString* tier = @"medium";
        if (sscanf(u.machine, "iPhone%d,%d", &major, &minor) == 2)
            tier = major >= 15 ? @"high" : major == 14 ? @"medium" : @"low";
        else if (sscanf(u.machine, "iPad%d,%d", &major, &minor) == 2)
            tier = (major >= 14 || (major == 13 && minor >= 4)) ? @"high" : major >= 13 ? @"medium" : @"low";
        if (NSProcessInfo.processInfo.physicalMemory < 3500ull * 1024 * 1024) tier = @"low";
        const bool untouched = !mine[@"resolution"] && !mine[@"aa_level"] && !mine[@"framerate"] && !mine[@"quality_preset"];
        if (untouched) ApplyQualityPreset(tier);
        [d setObject:untouched ? tier : @"kept" forKey:@"auto_preset_v1"];
        LOGI("ios: first-launch graphics preset for %s: %s", model.UTF8String, untouched ? tier.UTF8String : "kept the player's settings");
    }

    // Read once as the app starts, into the PES17_ switches the runtime reads.
    // Set without overwriting, before perf.cpp's defaults (which also do not
    // overwrite) -- and Documents/env_override, which does overwrite, still
    // has the last word for testing.
    // The app was signed without increased-memory-limit (set below): 720p is the most it gets.
    bool g_memoryLocked = false;
    // 1350p (an 11-inch iPad screen's own size) has the biggest surfaces: only where iOS lets the
    // app have about 4.5 GB or more (iPads and iPhones with 8 GB of RAM).
    bool g_roomFor1350 = false;

    void ApplyUserSettings()
    {
        NSUserDefaults* d = NSUserDefaults.standardUserDefaults;
        // Clear optional switches so repeated launcher edits cannot leave stale runtime values.
        const char* optionalKeys[] = { "PES17_UPSCALER", "PES17_SCALE", "PES17_FPS_LIMIT",
                                         "PES17_DYNAMIC_SCALE", "PES17_HEAT_SCALE", "PES17_LOAD_SCALE", "PES17_SCENE_SCALE", "PES17_NO_CROWD", "PES17_CROWD_REDUCED",
                                         "PES17_NO_MSAA", "PES17_MSAA", "PES17_BC_ASTC",
                                         "PES17_FXAA", "PES17_SHADOW_SCALE", "PES17_FORCE_ANISO", "PES17_LOD_BIAS",
                                         "PES17_TEXTURE_STORE", "PES17_TEXTURE_STORE_MB", "PES17_ASPECT", "PES17_FRAMEGEN",
                                         "PES17_RESOLVE_COPIES", "PES17_IMAGE_BLOCK_MB", "MVK_CONFIG_SHADER_COMPRESSION_ALGORITHM",
                                         "PES18_ONLINE_PROBE", "PES18_ONLINE_SERVER" };
        for (const char* key : optionalKeys) unsetenv(key);
        // Settings.bundle's DefaultValues only reach NSUserDefaults once the
        // page has been opened, so the same defaults are registered here.
        // One-time migration: older installs persisted full_pad=NO, which overrides registerDefaults.
        // The Xbox gamepad is now the requested first-launch layout.
        if (![d boolForKey:@"pes17_full_pad_default_v1"]) {
            [d setBool:YES forKey:@"full_pad"];
            [d setBool:YES forKey:@"pes17_full_pad_default_v1"];
        }
        [d registerDefaults:@{ @"resolution": @"native", @"widescreen": @YES, @"framerate": @"60", @"thermal_protection": @YES,
                               @"manual_pass": @NO, @"full_pad": @YES, @"pad_player2": @NO,
                               @"backups_kept": @"5", @"astc": @YES, @"gesture_ms": @"500", @"swipe_distance": @"medium",
                               @"msaa": @YES, @"aniso": @"16", @"fsr_sharpness": @"0.2", @"colour": @"natural",
                               @"brightness": @"normal", @"ball_size": @"1", @"show_fps": @YES, @"show_ball": @YES, @"fps_top_right": @NO, @"hud_fps_size": @13, @"hud_thermal_thickness": @5,
                               @"hud_scale": @"0.75", @"hud_alpha": @"0.7",
                               @"opacity": @"0.8", @"set_piece_button": @YES, @"pause_on_leave": @YES,
                               @"finder": @NO, @"auto_labels": @YES, @"dynamic_res": @NO, @"crowd": @YES, @"launcher_music": @YES, @"quality_preset": @"medium",
                               @"fxaa": @NO, @"chat_match_banner": @YES, @"chat_in_match": @YES, @"app_language": @"th", @"shadow_quality": @"normal", @"texture_detail": @"normal",
                               @"ring_always": @YES, @"stick_fixed": @NO, @"my_team": @"home", @"button_type": @"type1" }];

        AutoQualityPreset();
        // Builds 98-101 turned dynamic resolution on with the low preset. Nobody asked
        // for it there (touching the setting by hand makes the preset "custom").
        if (![d boolForKey:@"low_preset_fixed_res_v1"])
        {
            if ([[d stringForKey:@"quality_preset"] isEqualToString:@"low"]) [d setBool:NO forKey:@"dynamic_res"];
            [d setBool:YES forKey:@"low_preset_fixed_res_v1"];
        }
        // The FPS row got its own switch: it starts where the old HUD switch was left.
        if (![d objectForKey:@"hud_fps"]) [d setBool:[d boolForKey:@"show_fps"] forKey:@"hud_fps"];
        // Individual Settings.bundle controls are authoritative. Do not apply a
        // hidden quality_preset here: Root.plist exposes per-setting controls,
        // and rewriting them at every launch silently discards the player's choices.

        NSString* resolution = [d stringForKey:@"resolution"] ?: @"native";
        // A phone whose app was signed without increased-memory-limit gets about
        // 57% of its RAM (~2.35 GB on a 4 GB iPhone). Crash reports from build 98
        // showed such phones ending at 2.3 GB with the texture budget already at
        // its floor, so the extra cost of the heavier settings is what tips them
        // over. Run them at the lightest picture whatever the settings say,
        // without rewriting the settings: once the player re-signs with the
        // entitlement, their choices come back.
        const uint32_t launchAllowedMB = android::perf::AvailableMemoryMB();
        const uint32_t launchTotalMB = android::perf::TotalMemoryMB();
        const bool lockedMemory = launchAllowedMB < 3500 && launchTotalMB > 0 &&
                                  launchAllowedMB * 100u < launchTotalMB * 68u;
        g_memoryLocked = lockedMemory;
        g_roomFor1350 = launchAllowedMB >= 4500;
        if ([resolution isEqualToString:@"fsr1350"] && !g_roomFor1350)
        {
            LOGI("ios: 1350p needs 4500 MB, %u MB allowed; 1080p for this run", launchAllowedMB);
            resolution = @"fsr1080";
        }
        if (lockedMemory)
        {
            if (![resolution isEqualToString:@"native"] && ![resolution isEqualToString:@"performance"])
                resolution = @"native";   // 720p: a higher choice must not end up below "native"
            setenv("PES17_NO_MSAA", "1", 1);
            setenv("PES17_SHADOW_SCALE", "1", 1);
            setenv("PES17_LOD_BIAS", "0", 1);
            setenv("PES17_FORCE_ANISO", "0", 1);
            if (![[d objectForKey:@"crowd"] isEqual:@NO]) setenv("PES17_CROWD_REDUCED", "1", 1);
            LOGI("ios: memory not increased (%u of %u MB allowed); lightest picture for this run",
                 launchAllowedMB, launchTotalMB);
        }
        // HD (PES17_SCALE=2, 1440p) was dropped: its render targets filled the
        // texture budget and the players and crowd went black. A phone left on
        // it moves to the 1080p scene-scale mode, which is lighter.
        if ([resolution isEqualToString:@"hd"])
        {
            resolution = @"fsr1080";
            [d setObject:resolution forKey:@"resolution"];
        }
        // 1080p is the heaviest mode: it needs the lighter texture format and
        // the load-driven scaler, set further down, to stay stable (see below).
        // 1350p is the same with a larger scene.
        const bool heavy1350 = [resolution isEqualToString:@"fsr1350"];
        const bool heavy1080 = heavy1350 || [resolution isEqualToString:@"fsr1080"];
        if ([resolution isEqualToString:@"performance"])
            setenv("PES17_SCENE_SCALE", "0.75", 0);
        else if ([resolution isEqualToString:@"sharp"])
        {
            setenv("PES17_SCENE_SCALE", "1", 0);
            setenv("PES17_UPSCALER", "fsr", 0);
        }
        else if ([resolution isEqualToString:@"ss125"])
        {
            // Supersampling: the scene drawn at 1.25x (1600x900) and taken to the
            // screen by FSR. Between Sharp and 1080p for heat.
            setenv("PES17_SCENE_SCALE", "1.25", 0);
            setenv("PES17_UPSCALER", "fsr", 0);
        }
        else if (heavy1080)
        {
            // Draw the scene at a real 1920x1080 (1.5x) and let FSR take it the
            // rest of the way to the screen. Between Sharp and HD for heat.
            // 1350p is 1.875x (2400x1350): about one drawn pixel for each of an iPad's.
            setenv("PES17_SCENE_SCALE", heavy1350 ? "1.875" : "1.5", 0);
            setenv("PES17_UPSCALER", "fsr", 0);
            // The load scaler used to be forced on here. The owner's rule: a
            // resolution the player picks stays put unless they turn on dynamic
            // resolution themselves (players saw 1080p sink to 640x360). The
            // memory side is covered by the compressed textures forced below.
        }
        else
            setenv("PES17_SCENE_SCALE", "1", 0);

        // Widescreen: the cameras see as wide as the screen is (main.cpp, Widen).
        // The whole panel, not the safe area: the picture runs under the
        // corners and the island, as the system's own games do.
        if ([d boolForKey:@"widescreen"])
        {
            const CGRect bounds = UIScreen.mainScreen.nativeBounds;
            const double longSide = std::max(bounds.size.width, bounds.size.height);
            const double shortSide = std::min(bounds.size.width, bounds.size.height);
            if (shortSide > 0)
            {
                char text[32];
                std::snprintf(text, sizeof text, "%.4f", std::min(longSide / shortSide, 3.0));
                setenv("PES17_ASPECT", text, 0);
            }
        }

        // Compressed textures: the disc's BC1-3 textures, which the A16 cannot
        // sample, converted to ASTC 4x4 (which it can) instead of decoded to
        // RGBA8 -- a quarter of the memory -- and the conversions kept on disk
        // so the next session reads them back instead of doing them again
        // (docs/textures.md). The store is capped at 512 MB of the phone.
        // A phone that lets this app have under 3.5 GB (4 GB iPhones such as
        // the iPhone 11) always gets them: RGBA8 textures are what runs such a
        // phone out of memory first, and the setting is easy to miss.
        const uint32_t allowedMB = android::perf::AvailableMemoryMB();
        // The player can ask for the same on a phone with more ("memory_saver").
        const bool memorySaver = [d boolForKey:@"memory_saver"];
        const bool lowMemory = allowedMB < 3500 || memorySaver;
        if (lowMemory && ![d boolForKey:@"astc"])
            LOGI("ios: %u MB allowed; compressed textures on regardless of the setting", allowedMB);

        // Low-RAM profile (4 GB iPhones: 11/12/13, ~2 GB app budget). These phones
        // play a match fine but the system kills the app at full time, when the
        // result/stats screen loads kits and faces on top of the match's own
        // memory (jetsam, no warning first). Lower the baseline so that spike
        // fits: a smaller texture cache and upload arena than the default
        // (budget/6, 192 MB), plus dynamic scene scaling so load drops resolution
        // instead of pushing memory. A16/6 GB+ phones are untouched. perf.cpp sets
        // these with setenv(,0) (no overwrite), so setting them here wins.
        if (lowMemory)
        {
            // Without the entitlement, a tenth: those phones hit the ceiling with
            // a 289 MB budget (crash reports, build 98).
            const uint32_t tightTexMB = lockedMemory ? std::clamp(allowedMB / 10, 160u, 224u)
                                                     : std::clamp(allowedMB / 8, 224u, 320u);
            char buf[16];
            std::snprintf(buf, sizeof buf, "%u", tightTexMB);
            setenv("PES17_TEXTURE_BUDGET_MB", buf, 1);
            setenv("PES17_ARENA_MB", "128", 1);
            setenv("PES17_NO_SHADOW", "1", 1);
            // None of these changes the picture: one image for each surface the title copies
            // instead of three, smaller blocks for textures, and the text of the compiled
            // shaders, which MoltenVK keeps to write its cache, compressed (LZFSE).
            setenv("PES17_RESOLVE_COPIES", "1", 0);
            setenv("PES17_IMAGE_BLOCK_MB", "4", 0);
            setenv("MVK_CONFIG_SHADER_COMPRESSION_ALGORITHM", "1", 0);
            // No forced dynamic resolution: the resolution only moves when the
            // player turns that setting on (owner's rule, 2026-12-22).
            LOGI("ios: low-RAM profile (%u MB allowed%s): textures %u MB, arena 128 MB,"
                 " no vertex shadow, one resolve copy, 4 MB texture blocks",
                 allowedMB, memorySaver ? ", asked for by the player" : "", tightTexMB);
        }
        // 1080p decoded to RGBA8 is four times the texture memory of ASTC, and
        // that is what tipped a 6 GB A16 into repeated iOS memory warnings: the
        // budget was cut to a quarter, textures thrashed (evicted ~600 MB a
        // pass), and the churn ended in a GPU page fault that lost the device.
        // ASTC (near-lossless) keeps 1080p inside the budget, so force it there
        // whatever the setting, the same way the low-RAM path does.
        if (heavy1080 && !lowMemory && ![d boolForKey:@"astc"])
            LOGI("ios: 1080p or 1350p mode; compressed textures on regardless of the setting");
        if (lowMemory || heavy1080 || [d boolForKey:@"astc"])
        {
            setenv("PES17_BC_ASTC", "1", 0);
            const std::string files = android::GetPaths().files;
            if (!files.empty())
            {
                setenv("PES17_TEXTURE_STORE", (files + "/texture_store.bin").c_str(), 0);
                setenv("PES17_TEXTURE_STORE_MB", "512", 0);
            }
        }

        // Picture: anti-aliasing (the title's own MSAA, which perf.cpp turns
        // off unless told), texture filtering, FSR's sharpness, colour,
        // brightness and the ball's size.
        // Anti-aliasing: off, the title's own (2x), or 4x. The old on/off switch
        // is read until the new one has been set.
        NSString* aa = [d stringForKey:@"aa_level"] ?: ([d boolForKey:@"msaa"] ? @"on" : @"off");
        setenv("PES17_NO_MSAA", [aa isEqualToString:@"off"] ? "1" : "0", 0);
        if ([aa isEqualToString:@"4"]) setenv("PES17_MSAA", "4", 0);
        // FXAA on the finished frame, with or without the MSAA above (upscaler.cpp).
        if ([d boolForKey:@"fxaa"]) setenv("PES17_FXAA", "1", 0);
        // Sharper shadows: the sun's shadow map drawn at 2x each way (renderer_state.h).
        NSString* shadowQuality = [d stringForKey:@"shadow_quality"] ?: @"normal";
        if ([shadowQuality isEqualToString:@"sharp"]) setenv("PES17_SHADOW_SCALE", "2", 0);
        // Sharper distant textures: full anisotropic filtering where the title asks
        // for 2:1, and the mip level moved towards the sharper ones.
        NSString* textureDetail = [d stringForKey:@"texture_detail"] ?: @"normal";
        if (![textureDetail isEqualToString:@"normal"])
        {
            setenv("PES17_FORCE_ANISO", "1", 0);
            setenv("PES17_LOD_BIAS", [textureDetail isEqualToString:@"ultra"] ? "-0.6" : "-0.3", 0);
        }
        // Online test: report Live sign-in and log the title's server calls (kernel/net_probe.cpp).
        if ([d boolForKey:@"online_probe"]) setenv("PES18_ONLINE_PROBE", "1", 0);
        // The shared server from updates.json; without one the app answers itself (gate_server.cpp).
        NSString* onlineServer = [d stringForKey:@"online_server"];
        if (onlineServer.length) setenv("PES18_ONLINE_SERVER", onlineServer.UTF8String, 0);
        // Thermal protection is user-controllable in Settings.bundle.
        // When disabled, do not feed a non-nominal thermal status to the renderer.
        if ([d boolForKey:@"thermal_protection"])
            setenv("PES17_HEAT_SCALE", "1", 0);
        else
            setenv("PES17_HEAT_SCALE", "0", 1);
        // Dynamic resolution is the GPU-time rule only. Keep it independent from
        // thermal protection so the thermal toggle remains authoritative.
        if ([d boolForKey:@"dynamic_res"]) setenv("PES17_LOAD_SCALE", "1", 0);
        // Crowd: off saves the GPU (the stands stay, empty).
        // crowd: YES (full), "reduced" (about half the spectators) or NO.
        if ([[d objectForKey:@"crowd"] isEqual:@"reduced"]) setenv("PES17_CROWD_REDUCED", "1", 0);
        else if (![d boolForKey:@"crowd"]) setenv("PES17_NO_CROWD", "1", 0);
        setenv("PES17_MAX_ANISO", ([d stringForKey:@"aniso"] ?: @"16").UTF8String, 0);
        setenv("PES17_FSR_SHARPNESS", ([d stringForKey:@"fsr_sharpness"] ?: @"0.2").UTF8String, 0);
        NSString* colour = [d stringForKey:@"colour"] ?: @"natural";
        setenv("PES17_VIVID", [colour isEqualToString:@"extra"] ? "0.7" : [colour isEqualToString:@"vivid"] ? "0.35" : "0", 0);
        NSString* brightness = [d stringForKey:@"brightness"] ?: @"normal";
        setenv("PES17_GAMMA", [brightness isEqualToString:@"darker"] ? "1.12" : [brightness isEqualToString:@"brighter"] ? "0.88" : "1", 0);
        setenv("PES17_BALL_SCALE", ([d stringForKey:@"ball_size"] ?: @"1").UTF8String, 0);

        // Only expose and honour the two supported frame-rate modes.
        // Repair stale or manually edited preferences instead of silently
        // running uncapped when an unknown value was persisted.
        NSString* rate = [d stringForKey:@"framerate"] ?: @"60";
        // Three modes: 60 native; 30 = the title capped at 30 and shown as
        // drawn (least heat and battery); 30fg = capped at 30 with a generated
        // frame between each pair, shown at 60 Hz. The old 45 becomes 30.
        if ([rate isEqualToString:@"45"])
        {
            rate = @"30";
            [d setObject:rate forKey:@"framerate"];
        }
        if (![rate isEqualToString:@"30"] && ![rate isEqualToString:@"30fg"] && ![rate isEqualToString:@"60"])
        {
            rate = @"60";
            [d setObject:rate forKey:@"framerate"];
        }
        const bool frameGeneration = [rate isEqualToString:@"30fg"];
        if ([rate isEqualToString:@"60"])
            unsetenv("PES17_FPS_LIMIT");
        else
            setenv("PES17_FPS_LIMIT", "30", 1);
        if (frameGeneration)
            setenv("PES17_FRAMEGEN", "1", 1);
        else
            unsetenv("PES17_FRAMEGEN");
        LOGI("ios: frame rate %s, frame generation %s", rate.UTF8String,
             frameGeneration ? "on (30 to 60)" : "off");

        // Thermal load is handled by the renderer's live controller. Do not
        // force a lower scene-scale ceiling or overwrite FPS/MSAA/crowd choices
        // here: those launch-time overrides would remain after the phone cooled
        // and prevent the controller from restoring the player's selected quality.
        const NSProcessInfoThermalState thermal = NSProcessInfo.processInfo.thermalState;
        if ([d boolForKey:@"thermal_protection"] && thermal >= NSProcessInfoThermalStateSerious)
            LOGW("ios: serious thermal state at launch; renderer will lower scene scale and recover after cooling");
        else if ([d boolForKey:@"thermal_protection"] && thermal == NSProcessInfoThermalStateFair)
            LOGI("ios: fair thermal state at launch; monitoring live thermal status");
        LOGI("ios: settings: resolution %s, widescreen %s (aspect %s), frame rate %s, compressed textures %d, "
             "anti-aliasing %s, dynamic resolution %d, crowd %d, filtering %sx, sharpness %s, colour %s, brightness %s, ball %s, "
             "manual pass %d, full pad %d, fxaa %d, shadows %s, distant textures %s",
             resolution.UTF8String, [d boolForKey:@"widescreen"] ? "on" : "off",
             std::getenv("PES17_ASPECT") ?: "-", rate.UTF8String, int([d boolForKey:@"astc"]),
             aa.UTF8String, int([d boolForKey:@"dynamic_res"]), int([d boolForKey:@"crowd"]),
             std::getenv("PES17_MAX_ANISO") ?: "-",
             std::getenv("PES17_FSR_SHARPNESS") ?: "-", colour.UTF8String, brightness.UTF8String,
             std::getenv("PES17_BALL_SCALE") ?: "-",
             int([d boolForKey:@"manual_pass"]), int([d boolForKey:@"full_pad"]), int([d boolForKey:@"fxaa"]),
             shadowQuality.UTF8String, textureDetail.UTF8String);
    }

    // ---- save backups ------------------------------------------------------------
    // Documents/saves copied to Documents/backups/<date time>/ as the app
    // starts, the newest `backups_kept` kept. Skipped when nothing in saves/
    // changed since the last copy, so opening the app five times does not push
    // a real backup out.
    void BackupSaves(const std::string& saves, const std::string& backups)
    {
        NSFileManager* fm = NSFileManager.defaultManager;
        NSUserDefaults* d = NSUserDefaults.standardUserDefaults;
        const NSInteger keep = [[d stringForKey:@"backups_kept"] integerValue];
        if (keep <= 0) return;
        NSString* from = [NSString stringWithUTF8String:saves.c_str()];
        NSString* root = [NSString stringWithUTF8String:backups.c_str()];

        // What saves/ holds now: every file's path, size and time.
        unsigned long long bytes = 0;
        double newest = 0;
        NSUInteger files = 0;
        NSDirectoryEnumerator* walk = [fm enumeratorAtPath:from];
        for (NSString* name in walk)
        {
            NSDictionary* a = walk.fileAttributes;
            if (![a[NSFileType] isEqual:NSFileTypeRegular]) continue;
            files++;
            bytes += [a[NSFileSize] unsignedLongLongValue];
            newest = std::max(newest, [a[NSFileModificationDate] timeIntervalSince1970]);
        }
        if (!files) return;
        NSString* print = [NSString stringWithFormat:@"%lu:%llu:%.0f", (unsigned long)files, bytes, newest];
        if ([[d stringForKey:@"last_backup_print"] isEqualToString:print]) return;

        [fm createDirectoryAtPath:root withIntermediateDirectories:YES attributes:nil error:nil];
        NSDateFormatter* f = [NSDateFormatter new];
        f.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
        f.dateFormat = @"yyyy-MM-dd HH.mm.ss";
        NSString* to = [root stringByAppendingPathComponent:[f stringFromDate:NSDate.date]];
        NSError* error = nil;
        // copyItemAtPath makes the copy, not the folders above it.
        if (![fm createDirectoryAtPath:to withIntermediateDirectories:YES attributes:nil error:&error] ||
            ![fm copyItemAtPath:from toPath:[to stringByAppendingPathComponent:@"saves"] error:&error])
        {
            LOGW("ios: the save backup failed: %s", error.localizedDescription.UTF8String);
            return;
        }
        [d setObject:print forKey:@"last_backup_print"];
        LOGI("ios: saves backed up to %s (%lu files, %llu bytes)", to.UTF8String, (unsigned long)files, bytes);

        // The names sort by date; the oldest beyond `keep` go.
        NSArray<NSString*>* all = [[fm contentsOfDirectoryAtPath:root error:nil]
            sortedArrayUsingSelector:@selector(compare:)];
        NSMutableArray<NSString*>* dated = [NSMutableArray array];
        for (NSString* name in all)
            if (name.length == 19 && [name characterAtIndex:4] == '-') [dated addObject:name];
        for (NSInteger i = 0; i + keep < NSInteger(dated.count); i++)
            [fm removeItemAtPath:[root stringByAppendingPathComponent:dated[i]] error:nil];
    }
}

void android::SetPaths(const Paths& paths) { g_paths = paths; }
bool android::Started() { return g_started.load(); }
const android::Paths& android::GetPaths() { return g_paths; }
void android::PublishStats(const Stats& stats)
{
    std::lock_guard lock(g_statsLock);
    g_stats = stats;
}
android::Stats android::GetStats()
{
    std::lock_guard lock(g_statsLock);
    return g_stats;
}

// XamShowKeyboardUI: the system keyboard in an alert, answered on the main thread.
static __weak UIAlertController* g_keyboardAlert;
void android::ui::HideKeyboard()
{
    // Not animated: the title may ask for another one at once.
    dispatch_async(dispatch_get_main_queue(), ^{
        UIAlertController* alert = g_keyboardAlert;
        if (alert.presentingViewController) [alert dismissViewControllerAnimated:NO completion:nil];
    });
}
void android::ui::ShowKeyboard(const std::string& title, const std::string& description, const std::string& initial,
                               uint32_t maxChars, std::function<void(bool, const std::string&)> done)
{
    auto callback = std::make_shared<std::function<void(bool, const std::string&)>>(std::move(done));
    NSString* titleText = [NSString stringWithUTF8String:title.c_str()];
    NSString* message = [NSString stringWithUTF8String:description.c_str()];
    NSString* start = [NSString stringWithUTF8String:initial.c_str()];
    dispatch_async(dispatch_get_main_queue(), ^{
        UIAlertController* alert = [UIAlertController alertControllerWithTitle:titleText
                                                                       message:message
                                                                preferredStyle:UIAlertControllerStyleAlert];
        [alert addTextFieldWithConfigurationHandler:^(UITextField* field) { field.text = start; }];
        [alert addAction:[UIAlertAction actionWithTitle:ios::l10n::Tr(ios::l10n::msg::kCancel) style:UIAlertActionStyleCancel
                                                handler:^(UIAlertAction*) { (*callback)(false, ""); }]];
        [alert addAction:[UIAlertAction actionWithTitle:ios::l10n::Tr(ios::l10n::msg::kOK) style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction*) {
            std::string text = alert.textFields.firstObject.text.UTF8String ?: "";
            if (maxChars && text.size() > maxChars) text.resize(maxChars);
            (*callback)(true, text);
        }]];
        UIViewController* top = UIApplication.sharedApplication.delegate.window.rootViewController;
        while (top.presentedViewController) top = top.presentedViewController;
        g_keyboardAlert = alert;
        if (top) [top presentViewController:alert animated:YES completion:nil];
        else (*callback)(false, "");
    });
}

// ---- the view the game draws into ---------------------------------------------
// The accent colour, champagne gold (glass.h). The name is from the time it was lime.
static UIColor* PESLime() { return PESAccent(); }
static UIColor* PESThemeBG() { return [UIColor colorWithRed:0.030 green:0.055 blue:0.060 alpha:1]; }
static UIColor* PESCardBG() { return [UIColor colorWithWhite:1 alpha:0.09]; }
// The Christmas launcher (snow, bulbs, red PLAY) until 4 January 2027 00:00 in
// Bangkok; after that the usual one comes back without a new build. Counted in
// seconds since 1970, so the phone's calendar (Buddhist or not) does not matter.
static UIColor* PESChristmasRed() { return [UIColor colorWithRed:0.80 green:0.13 blue:0.15 alpha:1]; }
static BOOL PESChristmas() { return NSDate.date.timeIntervalSince1970 < 1798995600.0; }
static UIColor* PESCardBorder() { return [UIColor colorWithWhite:1 alpha:0.15]; }
static void PESStyleClose(UIButton* b)
{
    [b setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
    b.layer.cornerRadius = 100;   // a capsule: the glass keeps to half its height
    PESGlass(b, nil);
}

@interface PESGameView : UIView
@property (nonatomic, assign) BOOL onExternal;   // this view is the TV's, not the phone's
@end

@implementation PESGameView
+ (Class)layerClass { return CAMetalLayer.class; }

- (void)layoutSubviews
{
    [super layoutSubviews];
    UIScreen* screen = self.window ? self.window.screen : UIScreen.mainScreen;
    const CGFloat scale = screen.nativeScale;
    self.contentScaleFactor = scale;
    CAMetalLayer* layer = (CAMetalLayer*)self.layer;
    const CGSize size = CGSizeMake(self.bounds.size.width * scale, self.bounds.size.height * scale);
    if (size.width < 1 || size.height < 1) return;
    layer.drawableSize = size;
    // 60 Hz: the title's pacing is the console's, a frame a 60 Hz blank. The
    // Info.plist no longer opts in to ProMotion's 120 Hz, so the panel runs at
    // 60 for this app; the presenter is told so even where the screen could go
    // higher, and the 30 FPS cap gives the renderer a longer frame budget.
    const double most = double(screen.maximumFramesPerSecond);
    const double hz = most > 0 ? std::min(most, 60.0) : 60.0;
    if (_onExternal)
        ios::detail::SetExternalLayer((__bridge void*)layer, uint32_t(size.width), uint32_t(size.height), hz);
    else
        ios::detail::SetLayer((__bridge void*)layer, uint32_t(size.width), uint32_t(size.height), hz);
}
@end

// The window shown on a connected TV: nothing but the game, at the TV's own
// size. The phone keeps the touch controls and plays the part of the gamepad.
@interface PESExternalViewController : UIViewController
@end

@implementation PESExternalViewController
- (void)viewDidLoad
{
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.blackColor;
    PESGameView* game = [[PESGameView alloc] initWithFrame:self.view.bounds];
    game.onExternal = YES;
    game.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self.view addSubview:game];
}
@end

// In-app download popup. Hosts such as GoFile and Google Drive require JavaScript,
// cookies and user interaction; a WKWebView keeps that flow inside the launcher.
@interface PESDownloadWebViewController : UIViewController <WKNavigationDelegate, WKUIDelegate>
@property(nonatomic, copy) void (^onDirectURL)(NSURL* url, NSDictionary<NSString *, NSString *> *headers);
@property(nonatomic, strong) WKWebView* webView;
@property(nonatomic, strong) UILabel* hintLabel;
@property(nonatomic, copy) NSString* resolvedUserAgent;
@end

@implementation PESDownloadWebViewController
- (void)loadView {
    UIView* root = [UIView new];
    root.backgroundColor = PESThemeBG();
    self.view = root;
    WKWebViewConfiguration* config = [WKWebViewConfiguration new];
    self.webView = [[WKWebView alloc] initWithFrame:CGRectZero configuration:config];
    self.webView.navigationDelegate = self;
    self.webView.UIDelegate = self;
    self.webView.translatesAutoresizingMaskIntoConstraints = NO;
    self.webView.backgroundColor = UIColor.blackColor;
    [root addSubview:self.webView];
    UIButton* close = [UIButton buttonWithType:UIButtonTypeSystem];
    [close setTitle:PESTr(@"ปิด") forState:UIControlStateNormal];
    [close setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    close.translatesAutoresizingMaskIntoConstraints = NO;
    [close addTarget:self action:@selector(closePopup) forControlEvents:UIControlEventTouchUpInside];
    self.hintLabel = [UILabel new];
    self.hintLabel.text = PESTr(@"เปิดหน้าดาวน์โหลดภายในแอป แล้วกดปุ่ม Download บนเว็บไซต์");
    self.hintLabel.textColor = UIColor.whiteColor;
    self.hintLabel.font = [UIFont systemFontOfSize:13];
    self.hintLabel.numberOfLines = 2;
    self.hintLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [root addSubview:self.hintLabel]; [root addSubview:close];
    [NSLayoutConstraint activateConstraints:@[
        [close.topAnchor constraintEqualToAnchor:root.safeAreaLayoutGuide.topAnchor constant:8],
        [close.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-16],
        [close.heightAnchor constraintEqualToConstant:40],
        [self.hintLabel.topAnchor constraintEqualToAnchor:close.bottomAnchor constant:4],
        [self.hintLabel.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:14],
        [self.hintLabel.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-14],
        [self.hintLabel.heightAnchor constraintGreaterThanOrEqualToConstant:34],
        [self.webView.topAnchor constraintEqualToAnchor:self.hintLabel.bottomAnchor constant:8],
        [self.webView.leadingAnchor constraintEqualToAnchor:root.leadingAnchor],
        [self.webView.trailingAnchor constraintEqualToAnchor:root.trailingAnchor],
        [self.webView.bottomAnchor constraintEqualToAnchor:root.bottomAnchor]
    ]];
}
- (void)loadShareURL:(NSURL*)url { [self loadViewIfNeeded]; [self.webView loadRequest:[NSURLRequest requestWithURL:url]]; }
- (void)closePopup { [self dismissViewControllerAnimated:YES completion:nil]; }
- (WKWebView*)webView:(WKWebView*)webView createWebViewWithConfiguration:(WKWebViewConfiguration*)configuration
 forNavigationAction:(WKNavigationAction*)navigationAction windowFeatures:(WKWindowFeatures*)windowFeatures
{
    // GoFile and Google Drive may open the actual download in target=_blank.
    // Keep that navigation inside this popup instead of silently dropping it
    // or handing it to Safari.
    if (!navigationAction.targetFrame || !navigationAction.targetFrame.isMainFrame) {
        LOGI("download page: new window for %s%s", navigationAction.request.URL.host.UTF8String ?: "?",
             navigationAction.request.URL.path.UTF8String ?: "");
        [webView loadRequest:navigationAction.request];
    }
    return nil;
}
- (void)webView:(WKWebView*)webView decidePolicyForNavigationAction:(WKNavigationAction*)navigationAction
 decisionHandler:(void (^)(WKNavigationActionPolicy))decisionHandler {
    // A link with the HTML download attribute (Pixeldrain's Download button) is
    // dropped by WKWebView unless the delegate takes it as a WKDownload. Load
    // it as an ordinary navigation instead, so the response check below sees
    // the file and hands it to the background download manager.
    if (@available(iOS 14.5, *)) {
        if (navigationAction.shouldPerformDownload) {
            LOGI("download page: download link to %s%s", navigationAction.request.URL.host.UTF8String ?: "?",
                 navigationAction.request.URL.path.UTF8String ?: "");
            decisionHandler(WKNavigationActionPolicyCancel);
            NSMutableURLRequest *request = [navigationAction.request mutableCopy];
            dispatch_async(dispatch_get_main_queue(), ^{ [webView loadRequest:request]; });
            return;
        }
    }
    decisionHandler(WKNavigationActionPolicyAllow);
}
- (void)webView:(WKWebView*)webView decidePolicyForNavigationResponse:(WKNavigationResponse*)navigationResponse decisionHandler:(void (^)(WKNavigationResponsePolicy))decisionHandler {
    NSURLResponse* response = navigationResponse.response;
    NSString* mime = response.MIMEType.lowercaseString ?: @"";
    NSString* path = response.URL.path.lowercaseString ?: @"";
    NSHTTPURLResponse* httpResponse = [response isKindOfClass:NSHTTPURLResponse.class]
        ? (NSHTTPURLResponse*)response : nil;
    BOOL successfulHTTPS = [response.URL.scheme.lowercaseString isEqualToString:@"https"] &&
        response.URL.host.length > 0 && httpResponse &&
        httpResponse.statusCode >= 200 && httpResponse.statusCode < 300;
    LOGI("download page: response %ld %s from %s%s (%s frame, %s)", (long)(httpResponse ? httpResponse.statusCode : 0),
         mime.UTF8String, response.URL.host.UTF8String ?: "?", response.URL.path.UTF8String ?: "",
         navigationResponse.isForMainFrame ? "main" : "sub",
         navigationResponse.canShowMIMEType ? "shown" : "not shown");
    BOOL likelyFile = ![mime containsString:@"html"] &&
        ([path hasSuffix:@".iso"] || [path hasSuffix:@".xiso"] || [path hasSuffix:@".zip"] ||
         [mime containsString:@"octet-stream"] || [mime containsString:@"application/zip"]);
    // Do not hijack HTTP errors, redirects, or non-HTTPS responses as downloads.
    // Let the provider page render its own error/login/challenge response.
    if (successfulHTTPS && (navigationResponse.canShowMIMEType == NO || likelyFile)) {
        NSURL* directURL = response.URL;
        decisionHandler(WKNavigationResponsePolicyCancel);
        if (directURL && self.onDirectURL) {
            self.hintLabel.text = PESTr(@"พบลิงก์ไฟล์โดยตรงแล้ว กำลังเตรียม Session เพื่อดาวน์โหลด…");
            [webView.configuration.websiteDataStore.httpCookieStore getAllCookies:^(NSArray<NSHTTPCookie *> *cookies) {
                NSMutableArray<NSString *> *pairs = [NSMutableArray array];
                NSString *host = directURL.host.lowercaseString ?: @"";
                NSString *requestPath = directURL.path.length ? directURL.path : @"/";
                BOOL isHTTPS = [directURL.scheme.lowercaseString isEqualToString:@"https"];
                NSDate *now = [NSDate date];
                for (NSHTTPCookie *cookie in cookies) {
                    NSString *domain = cookie.domain.lowercaseString;
                    while ([domain hasPrefix:@"."]) domain = [domain substringFromIndex:1];
                    BOOL domainMatches = domain.length && ([host isEqualToString:domain] ||
                        [host hasSuffix:[@"." stringByAppendingString:domain]]);
                    NSString *cookiePath = cookie.path.length ? cookie.path : @"/";
                    BOOL pathMatches = [requestPath hasPrefix:cookiePath] &&
                        ((requestPath.length == cookiePath.length) ||
                         [cookiePath hasSuffix:@"/"] ||
                         [requestPath characterAtIndex:cookiePath.length] == '/');
                    BOOL notExpired = !cookie.expiresDate || [cookie.expiresDate compare:now] == NSOrderedDescending;
                    if (domainMatches && pathMatches && notExpired && (!cookie.isSecure || isHTTPS))
                        [pairs addObject:[NSString stringWithFormat:@"%@=%@", cookie.name, cookie.value]];
                }
                NSMutableDictionary<NSString *, NSString *> *headers = [NSMutableDictionary dictionary];
                if (pairs.count) headers[@"Cookie"] = [pairs componentsJoinedByString:@"; "];
                // Referer is the page that initiated the download, not the file URL itself.
                if (webView.URL.absoluteString.length) headers[@"Referer"] = webView.URL.absoluteString;
                NSString *userAgent = self.resolvedUserAgent ?: webView.customUserAgent;
                if (userAgent.length) headers[@"User-Agent"] = userAgent;
                dispatch_async(dispatch_get_main_queue(), ^{
                    self.onDirectURL(directURL, headers);
                    [self dismissViewControllerAnimated:YES completion:nil];
                });
            }];
        } else {
            self.hintLabel.text = PESTr(@"เว็บไซต์ส่งไฟล์ที่ไม่รองรับ กรุณาลองปุ่มดาวน์โหลดบนหน้าเว็บอีกครั้ง");
        }
        return;
    }
    decisionHandler(WKNavigationResponsePolicyAllow);
}
- (void)webView:(WKWebView*)webView didStartProvisionalNavigation:(WKNavigation*)navigation {
    self.hintLabel.text = PESTr(@"กำลังเปิดหน้าดาวน์โหลด…");
}
- (void)webView:(WKWebView*)webView didFinishNavigation:(WKNavigation*)navigation {
    self.hintLabel.text = PESTr(@"กดปุ่ม Download บนเว็บไซต์เพื่อเริ่มดาวน์โหลด หากมีหน้าต่างยืนยันให้ดำเนินการภายในหน้านี้");
    // NSURLSession does not inherit WKWebView's default Safari user agent.
    // Capture it after the provider page loads so browser-gated CDNs receive
    // the same UA as the in-app page that initiated the download.
    [webView evaluateJavaScript:@"navigator.userAgent" completionHandler:^(id result, NSError *error) {
        if ([result isKindOfClass:NSString.class] && [result length] > 0)
            self.resolvedUserAgent = (NSString *)result;
    }];
}
- (void)webView:(WKWebView*)webView didFailProvisionalNavigation:(WKNavigation*)navigation withError:(NSError*)error {
    LOGW("download page: load failed: %s %ld: %s", error.domain.UTF8String, (long)error.code,
         error.localizedDescription.UTF8String ?: "");
    if (error.code == NSURLErrorCancelled) return;
    self.hintLabel.text = [NSString stringWithFormat:PESTr(@"เปิดหน้าเว็บไม่สำเร็จ: %@ · ตรวจสอบอินเทอร์เน็ตแล้วลองใหม่"), error.localizedDescription ?: PESTr(@"ข้อผิดพลาดเครือข่าย")];
}
- (void)webView:(WKWebView*)webView didFailNavigation:(WKNavigation*)navigation withError:(NSError*)error {
    LOGW("download page: load failed: %s %ld: %s", error.domain.UTF8String, (long)error.code,
         error.localizedDescription.UTF8String ?: "");
    if (error.code == NSURLErrorCancelled) return;
    self.hintLabel.text = [NSString stringWithFormat:PESTr(@"โหลดหน้าเว็บไม่สำเร็จ: %@"), error.localizedDescription ?: PESTr(@"ข้อผิดพลาดเครือข่าย")];
}
- (void)webViewWebContentProcessDidTerminate:(WKWebView*)webView {
    self.hintLabel.text = PESTr(@"หน้าเว็บหยุดทำงาน กำลังโหลดใหม่…");
    [webView reload];
}
@end

// What the HUD shows: the frame-rate row ("hud_fps") and the details under it
// ("show_fps", its old name: it used to be the switch for the whole HUD).
static BOOL PESHudShowsFPS() { return [NSUserDefaults.standardUserDefaults boolForKey:@"hud_fps"]; }
static BOOL PESHudShowsDetails() { return [NSUserDefaults.standardUserDefaults boolForKey:@"show_fps"]; }
// Height of the HUD in its 220-wide design: the FPS row is 25 points, the details 61.
static CGFloat PESHudDesignHeight() {
    if (!PESHudShowsDetails()) return 29.0;
    return PESHudShowsFPS() ? 86.0 : 61.0;
}

// In-game performance HUD: frame rate, frame time, app memory, available RAM and iOS thermal state.
@interface PESThermalHUD : UIView
@property(nonatomic, strong) UILabel *fpsLabel;
@property(nonatomic, strong) UILabel *frameTimeLabel;
@property(nonatomic, strong) UILabel *memoryLabel;
@property(nonatomic, strong) UILabel *availableLabel;
@property(nonatomic, strong) UILabel *thermalLabel;
@property(nonatomic, strong) UIView *thermalDot;
@property(nonatomic, strong) UIView *batteryBody;   // outline of the battery
@property(nonatomic, strong) UIView *batteryNub;    // the little tip
@property(nonatomic, strong) UIView *batteryFill;   // how full, by width
@property(nonatomic, strong) UIImageView *batteryBolt; // ⚡ in the middle of the battery while charging
@property(nonatomic, strong) UILabel *batteryLabel; // "แบต 85%"
@property(nonatomic, strong) UILabel *clockLabel;   // "เวลา 23:48", right of the battery
- (void)updateFPS:(double)fps thermalState:(NSProcessInfoThermalState)state;
- (void)applySettings;
@end

@implementation PESThermalHUD
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (!self) return nil;
    self.backgroundColor = [UIColor colorWithWhite:0.02 alpha:0.42];
    self.layer.cornerRadius = 8.0;
    self.layer.borderWidth = 0.5;
    self.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.10].CGColor;
    self.clipsToBounds = YES;

    self.fpsLabel = [UILabel new];
    self.fpsLabel.font = [UIFont monospacedDigitSystemFontOfSize:18 weight:UIFontWeightBold];
    self.fpsLabel.textColor = UIColor.whiteColor;
    self.fpsLabel.textAlignment = NSTextAlignmentRight;
    [self addSubview:self.fpsLabel];

    self.frameTimeLabel = [UILabel new];
    self.frameTimeLabel.font = [UIFont monospacedDigitSystemFontOfSize:15 weight:UIFontWeightMedium];
    self.frameTimeLabel.textColor = [UIColor colorWithWhite:1 alpha:0.62];
    self.frameTimeLabel.textAlignment = NSTextAlignmentLeft;
    [self addSubview:self.frameTimeLabel];

    self.memoryLabel = [UILabel new];
    self.memoryLabel.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightSemibold];
    self.memoryLabel.textColor = UIColor.whiteColor;
    [self addSubview:self.memoryLabel];

    self.availableLabel = [UILabel new];
    self.availableLabel.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightMedium];
    self.availableLabel.textColor = UIColor.whiteColor;
    [self addSubview:self.availableLabel];

    self.thermalDot = [UIView new];
    self.thermalDot.layer.cornerRadius = 5.5;
    [self addSubview:self.thermalDot];

    self.thermalLabel = [UILabel new];
    self.thermalLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
    [self addSubview:self.thermalLabel];

    // Battery: a drawn battery outline whose inner bar shows the charge, plus a
    // "แบต NN%" label. The device only reports the level once monitoring is on.
    UIDevice.currentDevice.batteryMonitoringEnabled = YES;
    self.batteryBody = [UIView new];
    self.batteryBody.layer.borderWidth = 1.0;
    self.batteryBody.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.85].CGColor;
    self.batteryBody.layer.cornerRadius = 2.0;
    [self addSubview:self.batteryBody];
    self.batteryFill = [UIView new];
    self.batteryFill.layer.cornerRadius = 1.0;
    [self.batteryBody addSubview:self.batteryFill];
    self.batteryBolt = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"bolt.fill"]];
    self.batteryBolt.tintColor = UIColor.whiteColor;
    self.batteryBolt.contentMode = UIViewContentModeScaleAspectFit;
    self.batteryBolt.layer.shadowColor = UIColor.blackColor.CGColor;
    self.batteryBolt.layer.shadowOpacity = 0.9;
    self.batteryBolt.layer.shadowRadius = 1.0;
    self.batteryBolt.layer.shadowOffset = CGSizeZero;
    self.batteryBolt.hidden = YES;
    [self.batteryBody addSubview:self.batteryBolt];
    self.batteryNub = [UIView new];
    self.batteryNub.backgroundColor = [UIColor colorWithWhite:1 alpha:0.85];
    self.batteryNub.layer.cornerRadius = 0.5;
    [self addSubview:self.batteryNub];
    self.batteryLabel = [UILabel new];
    self.batteryLabel.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightSemibold];
    self.batteryLabel.textColor = UIColor.whiteColor;
    [self addSubview:self.batteryLabel];
    self.clockLabel = [UILabel new];
    self.clockLabel.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightSemibold];
    self.clockLabel.textColor = UIColor.whiteColor;
    [self addSubview:self.clockLabel];

    [self applySettings];
    return self;
}
- (void)applySettings {
    // "hud_alpha" fades the whole HUD (frame, text and dot) so it covers less of the pitch.
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    double alpha = [d objectForKey:@"hud_alpha"] ? [d doubleForKey:@"hud_alpha"] : 0.7;
    if (!std::isfinite(alpha)) alpha = 0.7;
    alpha = MIN(1.0, MAX(0.15, alpha));
    self.alpha = alpha;
    self.backgroundColor = [UIColor colorWithWhite:0.02 alpha:alpha < 0.5 ? 0.25 : 0.42];
    self.layer.borderColor = [UIColor colorWithWhite:1 alpha:alpha < 0.5 ? 0.0 : 0.10].CGColor;
    [self setNeedsLayout];
}
- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat width = CGRectGetWidth(self.bounds);
    CGFloat height = CGRectGetHeight(self.bounds);
    const BOOL showFPS = PESHudShowsFPS(), showDetails = PESHudShowsDetails();
    CGFloat scale = MIN(width / 220.0, height / PESHudDesignHeight());
    self.fpsLabel.hidden = self.frameTimeLabel.hidden = !showFPS;
    for (UIView *v in @[self.memoryLabel, self.availableLabel, self.batteryBody, self.batteryNub,
                        self.batteryLabel, self.clockLabel, self.thermalDot, self.thermalLabel])
        v.hidden = !showDetails;
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    CGFloat preferredFPS = [d objectForKey:@"hud_fps_size"] ? [d doubleForKey:@"hud_fps_size"] : 11.0;
    self.fpsLabel.font = [UIFont monospacedDigitSystemFontOfSize:MIN(20.0, MAX(15.0, preferredFPS + 7.0)) * scale weight:UIFontWeightBold];
    self.frameTimeLabel.font = [UIFont monospacedDigitSystemFontOfSize:15.0 * scale weight:UIFontWeightMedium];
    self.memoryLabel.font = [UIFont monospacedDigitSystemFontOfSize:12.0 * scale weight:UIFontWeightSemibold];
    self.availableLabel.font = [UIFont monospacedDigitSystemFontOfSize:12.0 * scale weight:UIFontWeightMedium];
    self.thermalLabel.font = [UIFont systemFontOfSize:12.0 * scale weight:UIFontWeightSemibold];
    self.batteryLabel.font = [UIFont monospacedDigitSystemFontOfSize:12.0 * scale weight:UIFontWeightSemibold];
    self.clockLabel.font = [UIFont monospacedDigitSystemFontOfSize:12.0 * scale weight:UIFontWeightSemibold];
    CGFloat inset = 11.0 * scale;
    CGFloat topRowY = 3.0 * scale;
    self.fpsLabel.frame = CGRectMake(inset, topRowY, width * 0.57 - inset, 23.0 * scale);
    self.frameTimeLabel.frame = CGRectMake(width * 0.60, topRowY, width * 0.36, 23.0 * scale);
    // Without the FPS row the details move up into its place.
    const CGFloat detailsY = (showFPS ? 28.0 : 3.0) * scale;
    self.memoryLabel.frame = CGRectMake(inset, detailsY, width * 0.49, 19.0 * scale);
    self.availableLabel.frame = CGRectMake(width * 0.51, detailsY, width * 0.45, 19.0 * scale);
    // Battery row: the drawn battery, then "แบต NN%".
    CGFloat batY = detailsY + 20.0 * scale;
    CGFloat batBodyW = 22.0 * scale, batBodyH = 11.0 * scale;
    self.batteryBody.layer.borderWidth = MAX(0.75, 1.0 * scale);
    self.batteryBody.layer.cornerRadius = 2.0 * scale;
    self.batteryBody.frame = CGRectMake(inset + 2.0 * scale, batY, batBodyW, batBodyH);
    self.batteryNub.layer.cornerRadius = 0.5 * scale;
    self.batteryNub.frame = CGRectMake(CGRectGetMaxX(self.batteryBody.frame), batY + batBodyH * 0.3,
                                       2.0 * scale, batBodyH * 0.4);
    self.batteryLabel.frame = CGRectMake(inset + 2.0 * scale + batBodyW + 8.0 * scale, batY - 3.0 * scale,
                                         width * 0.51 - inset - batBodyW - 12.0 * scale, 18.0 * scale);
    // Clock on the same row, lined up with the "ว่าง" column above.
    self.clockLabel.frame = CGRectMake(width * 0.51, batY - 3.0 * scale, width * 0.45, 18.0 * scale);
    self.thermalDot.layer.cornerRadius = 5.5 * scale;
    self.thermalDot.frame = CGRectMake(inset + 2.0 * scale, height - 19.0 * scale, 11.0 * scale, 11.0 * scale);
    self.thermalLabel.frame = CGRectMake(inset + 23.0 * scale, height - 22.0 * scale, width - inset - 34.0 * scale, 18.0 * scale);
    [self layoutBatteryFill];
}

// Fill width tracks the charge; the inset keeps it inside the 1px border.
- (void)layoutBatteryFill {
    const float level = UIDevice.currentDevice.batteryLevel; // 0..1, or -1 unknown
    const CGRect inner = CGRectInset(self.batteryBody.bounds, 1.5, 1.5);
    const CGFloat frac = level < 0 ? 0.0 : MIN(1.0f, MAX(0.0f, level));
    self.batteryFill.frame = CGRectMake(inner.origin.x, inner.origin.y,
                                        inner.size.width * frac, inner.size.height);
    // The bolt sits in the middle of the battery, a little taller than the body.
    const CGRect body = self.batteryBody.bounds;
    const CGFloat boltH = body.size.height * 1.1;
    self.batteryBolt.frame = CGRectMake(CGRectGetMidX(body) - boltH * 0.35, CGRectGetMidY(body) - boltH * 0.5,
                                        boltH * 0.7, boltH);
}
- (void)updateFPS:(double)fps thermalState:(NSProcessInfoThermalState)state {
    const double safeFPS = std::isfinite(fps) && fps > 0.0 ? fps : 0.0;
    self.fpsLabel.text = [NSString stringWithFormat:@"%.0f FPS", safeFPS];
    self.frameTimeLabel.text = safeFPS > 0.0
        ? [NSString stringWithFormat:@"%.1f ms", 1000.0 / safeFPS] : @"— ms";

    // Physical footprint, the figure iOS ends apps by (it counts GPU memory).
    task_vm_info_data_t taskInfo = {};
    mach_msg_type_number_t taskCount = TASK_VM_INFO_COUNT;
    kern_return_t taskResult = task_info(mach_task_self(), TASK_VM_INFO,
        (task_info_t)&taskInfo, &taskCount);
    if (taskResult == KERN_SUCCESS) {
        const double appUsedGB = (double)taskInfo.phys_footprint / (1024.0 * 1024.0 * 1024.0);
        self.memoryLabel.text = [NSString stringWithFormat:PESTr(@"แรมแอป %.2f GB"), appUsedGB];
    } else {
        self.memoryLabel.text = PESTr(@"แรมแอป —");
    }

    vm_statistics64_data_t vmStats = {};
    mach_msg_type_number_t vmCount = HOST_VM_INFO64_COUNT;
    kern_return_t vmResult = host_statistics64(mach_host_self(), HOST_VM_INFO64,
        (host_info64_t)&vmStats, &vmCount);
    if (vmResult == KERN_SUCCESS) {
        const uint64_t availablePages = (uint64_t)vmStats.free_count
            + (uint64_t)vmStats.inactive_count + (uint64_t)vmStats.speculative_count;
        const double availableGB = (double)availablePages * (double)vm_page_size
            / (1024.0 * 1024.0 * 1024.0);
        self.availableLabel.text = [NSString stringWithFormat:PESTr(@"ว่าง %.2f GB"), availableGB];
    } else {
        self.availableLabel.text = PESTr(@"ว่าง —");
    }

    UIColor *thermalColor = UIColor.systemGreenColor;
    NSString *thermalText = PESTr(@"อุณหภูมิ: ปกติ");
    switch (state) {
        case NSProcessInfoThermalStateFair:
            thermalColor = UIColor.systemYellowColor; thermalText = PESTr(@"อุณหภูมิ: อุ่น"); break;
        case NSProcessInfoThermalStateSerious:
            thermalColor = UIColor.systemOrangeColor; thermalText = PESTr(@"อุณหภูมิ: ร้อน"); break;
        case NSProcessInfoThermalStateCritical:
            thermalColor = UIColor.systemRedColor; thermalText = PESTr(@"อุณหภูมิ: ร้อนมาก"); break;
        case NSProcessInfoThermalStateNominal:
        default: break;
    }
    self.thermalDot.backgroundColor = thermalColor;
    self.thermalLabel.text = thermalText;
    self.thermalLabel.textColor = thermalColor;

    // Battery: colour the fill by how much is left (green > 20%, amber ≤ 20%,
    // red ≤ 10%; green while charging), show the percentage, and a ⚡ in the
    // middle of the battery while plugged in.
    UIDevice *dev = UIDevice.currentDevice;
    const float level = dev.batteryLevel;          // 0..1, -1 when unknown
    const UIDeviceBatteryState bState = dev.batteryState;
    const BOOL charging = (bState == UIDeviceBatteryStateCharging || bState == UIDeviceBatteryStateFull);
    if (level < 0.0f) {
        self.batteryLabel.text = PESTr(@"แบต —");
        self.batteryFill.backgroundColor = [UIColor colorWithWhite:1 alpha:0.5];
        self.batteryBolt.hidden = YES;
    } else {
        self.batteryBolt.hidden = !charging;
        const int pct = (int)std::lround(level * 100.0);
        self.batteryLabel.text = [NSString stringWithFormat:PESTr(@"แบต %d%%"), pct];
        UIColor *fillColor = UIColor.systemGreenColor;
        if (!charging && level <= 0.10f)      fillColor = UIColor.systemRedColor;
        else if (!charging && level <= 0.20f) fillColor = UIColor.systemYellowColor;
        self.batteryFill.backgroundColor = fillColor;
    }

    // Clock: the phone's local time, 24-hour.
    static NSDateFormatter *clockFormat = [] {
        NSDateFormatter *f = [NSDateFormatter new];
        f.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
        f.dateFormat = @"HH:mm";
        return f;
    }();
    self.clockLabel.text = [NSString stringWithFormat:PESTr(@"เวลา %@"), [clockFormat stringFromDate:NSDate.date]];
    [self layoutBatteryFill];
}
@end

// ---- the floating quick-control ball --------------------------------------------
// A small round "⚽" button that floats over the game. Drag it anywhere; tap it
// to open a little panel with: HUD on/off, the control buttons' opacity, and the
// ball's own opacity. Its position and the ball opacity are remembered.
@interface PESQuickBall : UIView
@property(nonatomic, copy) void (^onHudToggle)(void);
@property(nonatomic, copy) void (^onControlOpacity)(CGFloat a);
@property(nonatomic, copy) void (^onHudOpacity)(CGFloat a);
@property(nonatomic, copy) void (^onBugReport)(void);
@end

@implementation PESQuickBall {
    UILabel* _face;
    UIView* _panel;
    __weak UISegmentedControl* _sharpness;   // on the picture page; greyed out without FSR
    __weak UILabel* _pictureHint;   // the page's last line; also says why a resolution is locked
    CGPoint _grabOffset;
    BOOL _dragged;
}
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (!self) return nil;
    self.backgroundColor = UIColor.clearColor;
    _face = [[UILabel alloc] initWithFrame:self.bounds];
    _face.text = @"⚽";
    _face.textAlignment = NSTextAlignmentCenter;
    _face.font = [UIFont systemFontOfSize:frame.size.width * 0.74];
    _face.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _face.layer.shadowColor = UIColor.blackColor.CGColor;
    _face.layer.shadowOpacity = 0.55;
    _face.layer.shadowRadius = 3.0;
    _face.layer.shadowOffset = CGSizeMake(0, 1);
    // The ball never changes shape, so cache it as a bitmap. Without this a layer
    // shadow with no shadowPath is re-rendered off-screen every time the ball moves,
    // which makes dragging stutter; rasterising makes a drag just blit the cache.
    _face.layer.shouldRasterize = YES;
    _face.layer.rasterizationScale = UIScreen.mainScreen.scale;
    [self addSubview:_face];

    UIPanGestureRecognizer* pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(onPan:)];
    [self addGestureRecognizer:pan];
    UITapGestureRecognizer* tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(onTap:)];
    [self addGestureRecognizer:tap];

    NSUserDefaults* d = NSUserDefaults.standardUserDefaults;
    const CGFloat ba = [d objectForKey:@"ball_alpha"]
        ? std::clamp<CGFloat>([d doubleForKey:@"ball_alpha"], 0.2, 1.0) : 0.85;
    self.alpha = ba;
    return self;
}

- (void)onPan:(UIPanGestureRecognizer*)g {
    UIView* parent = self.superview;
    if (!parent) return;
    if (g.state == UIGestureRecognizerStateBegan) { _dragged = YES; [self hidePanel]; }
    CGPoint t = [g translationInView:parent];
    [g setTranslation:CGPointZero inView:parent];
    CGPoint c = self.center;
    c.x += t.x; c.y += t.y;
    const CGFloat r = self.bounds.size.width * 0.5;
    c.x = std::clamp<CGFloat>(c.x, r, parent.bounds.size.width - r);
    c.y = std::clamp<CGFloat>(c.y, r, parent.bounds.size.height - r);
    self.center = c;
    if (g.state == UIGestureRecognizerStateEnded || g.state == UIGestureRecognizerStateCancelled) {
        NSUserDefaults* d = NSUserDefaults.standardUserDefaults;
        if (parent.bounds.size.width > 0 && parent.bounds.size.height > 0) {
            [d setDouble:double(c.x / parent.bounds.size.width) forKey:@"ball_x"];
            [d setDouble:double(c.y / parent.bounds.size.height) forKey:@"ball_y"];
        }
    }
}

- (void)onTap:(UITapGestureRecognizer*)g {
    if (_panel) [self hidePanel]; else [self showPanel];
}

- (void)applyBallOpacity:(CGFloat)a {
    a = std::clamp<CGFloat>(a, 0.2, 1.0);
    self.alpha = a;
    [NSUserDefaults.standardUserDefaults setDouble:double(a) forKey:@"ball_alpha"];
}

- (void)hidePanel { [_panel removeFromSuperview]; _panel = nil; }

- (UISlider*)sliderValue:(CGFloat)v action:(SEL)sel {
    UISlider* s = [[UISlider alloc] init];
    s.minimumValue = 0.2f; s.maximumValue = 1.0f; s.value = float(v);
    s.minimumTrackTintColor = PESLime();
    [s addTarget:self action:sel forControlEvents:UIControlEventValueChanged];
    return s;
}

- (UILabel*)caption:(NSString*)text {
    UILabel* l = [UILabel new];
    l.text = text;
    l.textColor = UIColor.whiteColor;
    l.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    return l;
}

- (void)showPanel {
    UIView* parent = self.superview;
    if (!parent) return;
    NSUserDefaults* d = NSUserDefaults.standardUserDefaults;

    const CGFloat W = 250, H = 342, pad = 14;
    UIView* p = [[UIView alloc] initWithFrame:CGRectMake(0, 0, W, H)];
    p.backgroundColor = [PESThemeBG() colorWithAlphaComponent:0.96];
    p.layer.cornerRadius = 16;
    p.layer.borderWidth = 1;
    p.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.16].CGColor;

    UILabel* title = [self caption:PESTr(@"เมนูด่วน")];
    title.font = [UIFont systemFontOfSize:15 weight:UIFontWeightBold];
    title.frame = CGRectMake(pad, 10, W - pad * 2, 20);
    [p addSubview:title];

    UIButton* picture = [UIButton buttonWithType:UIButtonTypeSystem];
    [picture setTitle:PESTr(@"🎨 ภาพ ›") forState:UIControlStateNormal];
    [picture setTitleColor:PESLime() forState:UIControlStateNormal];
    picture.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightBold];
    picture.contentHorizontalAlignment = UIControlContentHorizontalAlignmentRight;
    picture.frame = CGRectMake(W - pad - 110, 4, 110, 32);
    [picture addTarget:self action:@selector(showPicturePanel) forControlEvents:UIControlEventTouchUpInside];
    [p addSubview:picture];

    // HUD on/off
    UILabel* hudL = [self caption:PESTr(@"แสดง HUD")];
    hudL.frame = CGRectMake(pad, 40, 120, 26);
    [p addSubview:hudL];
    UISwitch* hud = [[UISwitch alloc] init];
    hud.on = [d objectForKey:@"show_fps"] ? [d boolForKey:@"show_fps"] : YES;
    hud.onTintColor = PESLime();
    hud.transform = CGAffineTransformMakeScale(0.82, 0.82);
    hud.frame = CGRectMake(W - pad - 52, 38, 52, 30);
    [hud addTarget:self action:@selector(hudChanged:) forControlEvents:UIControlEventValueChanged];
    [p addSubview:hud];

    // Frame rate on/off, separate from the rest of the HUD
    UILabel* fpsL = [self caption:PESTr(@"แสดง FPS")];
    fpsL.frame = CGRectMake(pad, 76, 120, 26);
    [p addSubview:fpsL];
    UISwitch* fps = [[UISwitch alloc] init];
    fps.on = PESHudShowsFPS();
    fps.onTintColor = PESLime();
    fps.transform = CGAffineTransformMakeScale(0.82, 0.82);
    fps.frame = CGRectMake(W - pad - 52, 74, 52, 30);
    [fps addTarget:self action:@selector(fpsChanged:) forControlEvents:UIControlEventValueChanged];
    [p addSubview:fps];

    // The 💬 over the game, on/off
    UILabel* chatL = [self caption:PESTr(@"แชทในเกม 💬")];
    chatL.frame = CGRectMake(pad, 112, 140, 26);
    [p addSubview:chatL];
    UISwitch* chat = [[UISwitch alloc] init];
    chat.on = [d boolForKey:@"chat_in_match"];
    chat.onTintColor = PESLime();
    chat.transform = CGAffineTransformMakeScale(0.82, 0.82);
    chat.frame = CGRectMake(W - pad - 52, 110, 52, 30);
    [chat addTarget:self action:@selector(chatChanged:) forControlEvents:UIControlEventValueChanged];
    [p addSubview:chat];

    // Control-buttons opacity
    UILabel* c1 = [self caption:PESTr(@"ความทึบปุ่มบังคับ")];
    c1.frame = CGRectMake(pad, 150, W - pad * 2, 18);
    [p addSubview:c1];
    const CGFloat opac = [d objectForKey:@"opacity"]
        ? std::clamp<CGFloat>([[d stringForKey:@"opacity"] doubleValue], 0.2, 1.0) : 0.8;
    UISlider* s1 = [self sliderValue:opac action:@selector(controlOpacityChanged:)];
    s1.frame = CGRectMake(pad, 170, W - pad * 2, 24);
    [p addSubview:s1];

    // Ball opacity
    UILabel* c2 = [self caption:PESTr(@"ความทึบปุ่มลอย")];
    c2.frame = CGRectMake(pad, 198, W - pad * 2, 18);
    [p addSubview:c2];
    UISlider* s2 = [self sliderValue:self.alpha action:@selector(ballOpacityChanged:)];
    s2.frame = CGRectMake(pad, 218, W - pad * 2, 24);
    [p addSubview:s2];

    // HUD opacity (the same "hud_alpha" as Settings -> ความทึบ HUD)
    UILabel* c3 = [self caption:PESTr(@"ความทึบ HUD")];
    c3.frame = CGRectMake(pad, 246, W - pad * 2, 18);
    [p addSubview:c3];
    double hudA = [d objectForKey:@"hud_alpha"] ? [d doubleForKey:@"hud_alpha"] : 0.7;
    if (!std::isfinite(hudA)) hudA = 0.7;
    UISlider* s3 = [self sliderValue:std::clamp<CGFloat>(hudA, 0.2, 1.0) action:@selector(hudOpacityChanged:)];
    s3.frame = CGRectMake(pad, 266, W - pad * 2, 24);
    [p addSubview:s3];

    // The launcher's bug form, without leaving the game: this run's log goes with it.
    UIButton* bug = [UIButton buttonWithType:UIButtonTypeSystem];
    [bug setTitle:PESTr(@"🐞  แจ้งบัค") forState:UIControlStateNormal];
    [bug setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    bug.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightBold];
    bug.backgroundColor = [UIColor colorWithWhite:1 alpha:0.12];
    bug.layer.cornerRadius = 10;
    bug.frame = CGRectMake(pad, 298, W - pad * 2, 34);
    [bug addTarget:self action:@selector(bugTapped) forControlEvents:UIControlEventTouchUpInside];
    [p addSubview:bug];

    [self placePanel:p];
}

// Beside the ball, clamped to the parent.
- (void)placePanel:(UIView*)p {
    UIView* parent = self.superview;
    const CGFloat W = p.bounds.size.width, H = p.bounds.size.height;
    CGFloat px = self.frame.origin.x + self.frame.size.width + 8;
    if (px + W > parent.bounds.size.width) px = self.frame.origin.x - W - 8;
    if (px < 8) px = 8;
    CGFloat py = self.center.y - H * 0.5;
    py = std::max<CGFloat>(8, std::min<CGFloat>(py, parent.bounds.size.height - H - 8));
    p.frame = CGRectMake(px, py, W, H);
    [parent addSubview:p];
    _panel = p;
}

// ---- the picture page of the quick menu ----
// The settings that can change while the game draws (gpu/vulkan/live_settings.h). They are
// the launcher's own keys and values, so both pages always say the same.
- (NSArray<NSString*>*)resolutionValues {
    return @[@"performance", @"native", @"sharp", @"ss125", @"fsr1080", @"fsr1350"];
}

// Why a resolution can't be chosen in this run, with what to do about it; nil when it can.
- (NSString*)resolutionLock:(NSString*)value {
    const bool screen = [value isEqualToString:@"fsr1350"];
    const bool full = screen || [value isEqualToString:@"fsr1080"];
    if (!full && ![value isEqualToString:@"ss125"]) return nil;
    if (g_memoryLocked) return PESTr(@"900p+ และ 1080p+ ต้องเพิ่มแรมให้แอพก่อน แล้วเปิดเกมใหม่");
    if (screen && !g_roomFor1350) return PESTr(@"1350p+ ใช้ได้กับเครื่องแรม 8 GB ขึ้นไป");
    // 1080p and 1350p need the compressed textures, which are chosen when the game starts.
    if (full && !std::getenv("PES17_BC_ASTC"))
        return PESTr(@"1080p+ และ 1350p+ ใช้ได้เมื่อเปิด \"บีบอัด Texture\" ในตั้งค่า > กราฟิก แล้วเปิดเกมใหม่");
    return nil;
}

- (NSString*)liveResolution {
    NSString* now = [NSUserDefaults.standardUserDefaults stringForKey:@"resolution"] ?: @"native";
    return [[self resolutionValues] containsObject:now] && ![self resolutionLock:now] ? now : @"native";
}

- (UISegmentedControl*)segments:(NSArray<NSString*>*)titles selected:(NSUInteger)index action:(SEL)sel {
    UISegmentedControl* s = [[UISegmentedControl alloc] initWithItems:titles];
    s.selectedSegmentIndex = index < titles.count ? (NSInteger)index : UISegmentedControlNoSegment;
    s.selectedSegmentTintColor = PESLime();
    s.backgroundColor = [UIColor colorWithWhite:1 alpha:0.10];
    UIFont* font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
    [s setTitleTextAttributes:@{ NSFontAttributeName: font, NSForegroundColorAttributeName: UIColor.whiteColor }
                     forState:UIControlStateNormal];
    [s setTitleTextAttributes:@{ NSFontAttributeName: font, NSForegroundColorAttributeName: UIColor.blackColor }
                     forState:UIControlStateSelected];
    [s addTarget:self action:sel forControlEvents:UIControlEventValueChanged];
    return s;
}

- (void)showPicturePanel {
    [self hidePanel];
    if (!self.superview) return;
    NSUserDefaults* d = NSUserDefaults.standardUserDefaults;
    const CGFloat W = 330, H = 290, pad = 14;
    UIView* p = [[UIView alloc] initWithFrame:CGRectMake(0, 0, W, H)];
    p.backgroundColor = [PESThemeBG() colorWithAlphaComponent:0.96];
    p.layer.cornerRadius = 16;
    p.layer.borderWidth = 1;
    p.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.16].CGColor;

    UIButton* back = [UIButton buttonWithType:UIButtonTypeSystem];
    [back setTitle:PESTr(@"‹ เมนูด่วน") forState:UIControlStateNormal];
    [back setTitleColor:PESLime() forState:UIControlStateNormal];
    back.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightBold];
    back.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
    back.frame = CGRectMake(pad, 4, 130, 32);
    [back addTarget:self action:@selector(backToMenu) forControlEvents:UIControlEventTouchUpInside];
    [p addSubview:back];

    __block CGFloat y = 40;
    UILabel* (^label)(NSString*) = ^UILabel*(NSString* text) {
        UILabel* l = [self caption:text];
        l.frame = CGRectMake(pad, y, W - pad * 2, 18);
        [p addSubview:l];
        return l;
    };
    void (^place)(UISegmentedControl*) = ^(UISegmentedControl* s) {
        s.frame = CGRectMake(pad, y + 20, W - pad * 2, 30);
        [p addSubview:s];
    };

    label(PESTr(@"ความละเอียด"));
    NSArray<NSString*>* values = [self resolutionValues];
    NSDictionary<NSString*, NSString*>* names = @{ @"performance": @"540p", @"native": @"720p", @"sharp": @"720p+",
                                                 @"ss125": @"900p+", @"fsr1080": @"1080p+", @"fsr1350": @"1350p+" };
    NSMutableArray<NSString*>* titles = [NSMutableArray array];
    for (NSString* v in values) [titles addObject:names[v]];
    NSString* resolution = [self liveResolution];
    UISegmentedControl* resolutions = [self segments:titles selected:[values indexOfObject:resolution]
                                              action:@selector(resolutionChanged:)];
    place(resolutions);
    // A locked choice stays in sight, faint; a clear button over it takes the tap and says why.
    [resolutions setTitleTextAttributes:@{ NSFontAttributeName: [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold],
                                           NSForegroundColorAttributeName: [UIColor colorWithWhite:1 alpha:0.35] }
                               forState:UIControlStateDisabled];
    const CGFloat segment = resolutions.frame.size.width / values.count;
    for (NSUInteger i = 0; i < values.count; ++i) {
        if (![self resolutionLock:values[i]]) continue;
        [resolutions setEnabled:NO forSegmentAtIndex:i];
        UIButton* why = [UIButton buttonWithType:UIButtonTypeCustom];
        why.frame = CGRectMake(pad + segment * i, y + 20, segment, 30);
        why.tag = (NSInteger)i;
        why.accessibilityLabel = titles[i];
        [why addTarget:self action:@selector(lockedResolutionTapped:) forControlEvents:UIControlEventTouchUpInside];
        [p addSubview:why];
    }

    y += 58;
    label(PESTr(@"ผู้ชมในสนาม"));
    id crowd = [d objectForKey:@"crowd"];
    const NSUInteger crowdIndex = [crowd isEqual:@"reduced"] ? 1 : [d boolForKey:@"crowd"] ? 0 : 2;
    place([self segments:@[PESTr(@"เต็ม"), PESTr(@"ครึ่งเดียว"), PESTr(@"ปิด")] selected:crowdIndex action:@selector(crowdChanged:)]);

    y += 58;
    label(PESTr(@"ความคมชัด FSR (เฉพาะโหมดที่มี +)"));
    NSString* sharp = [d stringForKey:@"fsr_sharpness"] ?: @"0.2";
    UISegmentedControl* sharpness = [self segments:@[PESTr(@"นุ่ม"), PESTr(@"ปานกลาง"), PESTr(@"คม"), PESTr(@"คมสูงสุด")]
                                          selected:[@[@"0.8", @"0.4", @"0.2", @"0"] indexOfObject:sharp]
                                            action:@selector(sharpnessChanged:)];
    sharpness.enabled = ![resolution isEqualToString:@"native"] && ![resolution isEqualToString:@"performance"];
    place(sharpness);
    _sharpness = sharpness;

    y += 60;
    UILabel* fxaaL = label(PESTr(@"FXAA ลบขอบหยัก"));
    fxaaL.frame = CGRectMake(pad, y, 200, 26);
    UISwitch* fxaa = [[UISwitch alloc] init];
    fxaa.on = [d boolForKey:@"fxaa"];
    fxaa.onTintColor = PESLime();
    fxaa.transform = CGAffineTransformMakeScale(0.82, 0.82);
    fxaa.frame = CGRectMake(W - pad - 52, y - 2, 52, 30);
    [fxaa addTarget:self action:@selector(fxaaChanged:) forControlEvents:UIControlEventValueChanged];
    [p addSubview:fxaa];

    y += 32;
    UILabel* hint = label(PESTr(@"ความละเอียดเปลี่ยนเมื่อภาพสนามขึ้น · เงาและ AA ตั้งนอกเกม"));
    hint.font = [UIFont systemFontOfSize:11];
    hint.textColor = [UIColor colorWithWhite:1 alpha:0.6];
    hint.adjustsFontSizeToFitWidth = YES;
    _pictureHint = hint;

    [self placePanel:p];
}

- (void)lockedResolutionTapped:(UIButton*)b {
    NSArray<NSString*>* values = [self resolutionValues];
    if (b.tag < 0 || (NSUInteger)b.tag >= values.count) return;
    NSString* why = [self resolutionLock:values[(NSUInteger)b.tag]];
    if (!why || !_pictureHint) return;
    CGRect f = _pictureHint.frame;
    f.size.height = 34;
    _pictureHint.frame = f;
    _pictureHint.numberOfLines = 2;
    _pictureHint.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
    _pictureHint.textColor = PESLime();
    _pictureHint.text = why;
}

- (void)bugTapped { [self hidePanel]; if (self.onBugReport) self.onBugReport(); }
- (void)backToMenu { [self hidePanel]; [self showPanel]; }

- (void)keepPicture:(id)value forKey:(NSString*)key {
    NSUserDefaults* d = NSUserDefaults.standardUserDefaults;
    [d setObject:value forKey:key];
    if (![key isEqualToString:@"fsr_sharpness"]) [d setObject:@"custom" forKey:@"quality_preset"];
}

- (void)resolutionChanged:(UISegmentedControl*)s {
    NSArray<NSString*>* values = [self resolutionValues];
    if (s.selectedSegmentIndex < 0 || (NSUInteger)s.selectedSegmentIndex >= values.count) return;
    NSString* value = values[(NSUInteger)s.selectedSegmentIndex];
    if ([self resolutionLock:value]) return;
    [self keepPicture:value forKey:@"resolution"];
    const int sixteenths = [value isEqualToString:@"performance"] ? 12 : [value isEqualToString:@"ss125"] ? 20
                         : [value isEqualToString:@"fsr1080"] ? 24 : [value isEqualToString:@"fsr1350"] ? 30 : 16;
    const bool fsr = ![value isEqualToString:@"performance"] && ![value isEqualToString:@"native"];
    vk::live::fsr = fsr ? 1 : 0;
    vk::live::sceneSixteenths = sixteenths;
    _sharpness.enabled = fsr;
    LOGI("ios: quick menu: resolution %s", value.UTF8String);
}

- (void)crowdChanged:(UISegmentedControl*)s {
    const NSInteger i = s.selectedSegmentIndex;
    [self keepPicture:i == 0 ? (id)@YES : i == 1 ? (id)@"reduced" : (id)@NO forKey:@"crowd"];
    vk::live::crowd = i == 0 ? vk::live::kCrowdFull : i == 1 ? vk::live::kCrowdReduced : vk::live::kCrowdOff;
    LOGI("ios: quick menu: crowd %d", int(i));
}

- (void)sharpnessChanged:(UISegmentedControl*)s {
    NSArray<NSString*>* values = @[@"0.8", @"0.4", @"0.2", @"0"];
    if (s.selectedSegmentIndex < 0 || (NSUInteger)s.selectedSegmentIndex >= values.count) return;
    NSString* value = values[(NSUInteger)s.selectedSegmentIndex];
    [self keepPicture:value forKey:@"fsr_sharpness"];
    vk::live::sharpness = value.floatValue;
}

- (void)fxaaChanged:(UISwitch*)sw {
    [self keepPicture:@(sw.on) forKey:@"fxaa"];
    vk::live::fxaa = sw.on ? 1 : 0;
}

- (void)hudChanged:(UISwitch*)sw {
    [NSUserDefaults.standardUserDefaults setBool:sw.on forKey:@"show_fps"];
    if (self.onHudToggle) self.onHudToggle();
}
- (void)fpsChanged:(UISwitch*)sw {
    [NSUserDefaults.standardUserDefaults setBool:sw.on forKey:@"hud_fps"];
    if (self.onHudToggle) self.onHudToggle();
}
- (void)chatChanged:(UISwitch*)sw {   // the frame tick shows or hides the button
    [NSUserDefaults.standardUserDefaults setBool:sw.on forKey:@"chat_in_match"];
}
- (void)controlOpacityChanged:(UISlider*)s {
    if (self.onControlOpacity) self.onControlOpacity(s.value);
}
- (void)ballOpacityChanged:(UISlider*)s {
    [self applyBallOpacity:s.value];
}
- (void)hudOpacityChanged:(UISlider*)s {
    // Stored as text, like the Settings page's choices ("0.7").
    [NSUserDefaults.standardUserDefaults setObject:[NSString stringWithFormat:@"%.2f", s.value] forKey:@"hud_alpha"];
    if (self.onHudOpacity) self.onHudOpacity(s.value);
}
@end

// ---- the screen -----------------------------------------------------------------
// ---- online ranking --------------------------------------------------------------
// The shared online server (updates.json online_server, "host" or "host:port") answers
// plain HTTP on its game port: GET /ranking gives the players by division, season points
// and wins. A bare socket rather than NSURLSession: the server has no TLS, and App
// Transport Security refuses plain http for URL loading.
// GET /me and /name (with this phone's account) show and name its own player.
static NSDictionary* PESServerGet(NSString* server, NSString* path)
{
    std::string host = server.UTF8String, port = "27000";
    const size_t colon = host.rfind(':');
    if (colon != std::string::npos && host.find(':') == colon) { port = host.substr(colon + 1); host.resize(colon); }
    addrinfo hints{}, *found = nullptr;
    hints.ai_socktype = SOCK_STREAM;
    if (getaddrinfo(host.c_str(), port.c_str(), &hints, &found) != 0 || !found) return nil;
    int fd = -1;
    for (addrinfo* a = found; a && fd < 0; a = a->ai_next)
    {
        fd = socket(a->ai_family, a->ai_socktype, a->ai_protocol);
        if (fd < 0) continue;
        timeval timeout{ 6, 0 };
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof timeout);
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof timeout);
        int on = 1;
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof on);
        if (connect(fd, a->ai_addr, a->ai_addrlen) != 0) { close(fd); fd = -1; }
    }
    freeaddrinfo(found);
    if (fd < 0) return nil;
    const std::string request = "GET " + std::string(path.UTF8String) + " HTTP/1.0\r\nHost: " + host + "\r\n\r\n";
    send(fd, request.data(), request.size(), 0);
    std::string reply;
    char buffer[8192];
    for (ssize_t n; (n = recv(fd, buffer, sizeof buffer, 0)) > 0 && reply.size() < (4u << 20);)
        reply.append(buffer, size_t(n));
    close(fd);
    const size_t body = reply.find("\r\n\r\n");
    if (reply.rfind("HTTP/1.0 200", 0) != 0 || body == std::string::npos) return nil;
    NSData* json = [NSData dataWithBytes:reply.data() + body + 4 length:reply.size() - body - 4];
    id parsed = [NSJSONSerialization JSONObjectWithData:json options:0 error:nil];
    return [parsed isKindOfClass:NSDictionary.class] ? parsed : nil;
}

// The username the title signs in to the server with: the first profile's number
// (signin.cpp, saves/profiles.txt) as an online XUID. nil before the first start of the game.
static NSString* PESOnlineAccount()
{
    NSString* docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    std::ifstream in([docs stringByAppendingPathComponent:@"saves/profiles.txt"].fileSystemRepresentation);
    for (std::string line; std::getline(in, line);)
        if (line.rfind("first ", 0) == 0)
            if (const uint64_t id = std::strtoull(line.c_str() + 6, nullptr, 16))
                return [NSString stringWithFormat:@"%llx", 0x0009000000000000ull | (id & 0xFFFFFFFFFFFFull)];
    return nil;
}

@interface PESRankingViewController : UIViewController
@end

@implementation PESRankingViewController
{
    UIStackView* _rows;
    UILabel* _note;
    UILabel* _me;
    UIButton* _rename;
    NSString* _myName;
}

- (void)viewDidLoad
{
    [super viewDidLoad];
    self.view.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    self.view.tintColor = PESLime();
    self.view.backgroundColor = UIColor.clearColor;
    UIVisualEffectView* back = [[UIVisualEffectView alloc]
        initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemMaterialDark]];   // the launcher, out of focus
    back.frame = self.view.bounds;
    back.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self.view addSubview:back];
    self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    UILabel* title = [UILabel new];
    title.text = PESTr(@"🏆 อันดับออนไลน์");
    title.font = [UIFont systemFontOfSize:22 weight:UIFontWeightHeavy];
    title.textColor = UIColor.whiteColor;
    UIButton* close = [UIButton buttonWithType:UIButtonTypeSystem];
    [close setTitle:PESTr(@"ปิด") forState:UIControlStateNormal];
    close.titleLabel.font = [UIFont systemFontOfSize:17 weight:UIFontWeightBold];
    [close addTarget:self action:@selector(done) forControlEvents:UIControlEventTouchUpInside];
    UIButton* reload = [UIButton buttonWithType:UIButtonTypeSystem];
    [reload setTitle:PESTr(@"รีเฟรช") forState:UIControlStateNormal];
    reload.titleLabel.font = [UIFont systemFontOfSize:17 weight:UIFontWeightBold];
    [reload addTarget:self action:@selector(load) forControlEvents:UIControlEventTouchUpInside];
    UIStackView* top = [[UIStackView alloc] initWithArrangedSubviews:@[ title, [UIView new], reload, close ]];
    top.spacing = 18;
    _note = [UILabel new];
    _note.textColor = [UIColor colorWithWhite:1 alpha:0.6];
    _note.font = [UIFont systemFontOfSize:13];
    _note.numberOfLines = 0;
    // This phone's own player, and the way to name it.
    _me = [UILabel new];
    _me.textColor = PESLime();
    _me.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    _me.numberOfLines = 0;
    _rename = [UIButton buttonWithType:UIButtonTypeSystem];
    [_rename setTitle:PESTr(@"✏️ ตั้งชื่อ") forState:UIControlStateNormal];
    _rename.titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightBold];
    _rename.hidden = YES;
    [_rename setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [_rename setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [_rename addTarget:self action:@selector(askName) forControlEvents:UIControlEventTouchUpInside];
    UIStackView* mine = [[UIStackView alloc] initWithArrangedSubviews:@[ _me, _rename ]];
    mine.spacing = 12;
    _rows = [UIStackView new];
    _rows.axis = UILayoutConstraintAxisVertical;
    _rows.spacing = 4;
    UIScrollView* scroll = [UIScrollView new];
    [scroll addSubview:_rows];
    UIStackView* page = [[UIStackView alloc] initWithArrangedSubviews:@[ top, mine, _note, scroll ]];
    page.axis = UILayoutConstraintAxisVertical;
    page.spacing = 10;
    page.translatesAutoresizingMaskIntoConstraints = NO;
    _rows.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:page];
    UILayoutGuide* safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [page.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:20],
        [page.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-20],
        [page.topAnchor constraintEqualToAnchor:safe.topAnchor constant:14],
        [page.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-10],
        [_rows.leadingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.leadingAnchor],
        [_rows.trailingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.trailingAnchor],
        [_rows.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor],
        [_rows.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor],
        [_rows.widthAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.widthAnchor],
    ]];
    [self load];
}

- (void)done { [self dismissViewControllerAnimated:YES completion:nil]; }

- (UILabel*)cell:(NSString*)text width:(CGFloat)width bold:(BOOL)bold colour:(UIColor*)colour
{
    UILabel* label = [UILabel new];
    label.text = text;
    label.textColor = colour;
    label.font = bold ? [UIFont systemFontOfSize:15 weight:UIFontWeightBold] : [UIFont monospacedDigitSystemFontOfSize:15 weight:UIFontWeightRegular];
    label.lineBreakMode = NSLineBreakByTruncatingTail;
    if (width > 0) [label.widthAnchor constraintEqualToConstant:width].active = YES;
    return label;
}

- (void)addRow:(NSArray<NSString*>*)cells header:(BOOL)header highlight:(UIColor*)highlight
{
    const CGFloat widths[] = { 44, 0, 74, 62, 120, 72 };
    NSMutableArray* views = [NSMutableArray array];
    UIColor* colour = header ? [UIColor colorWithWhite:1 alpha:0.55] : UIColor.whiteColor;
    for (NSUInteger i = 0; i < cells.count && i < 6; i++)
        [views addObject:[self cell:cells[i] width:widths[i] bold:(header || i == 1) colour:(i == 0 && highlight) ? highlight : colour]];
    UIStackView* row = [[UIStackView alloc] initWithArrangedSubviews:views];
    row.spacing = 10;
    row.layoutMargins = UIEdgeInsetsMake(6, 10, 6, 10);
    row.layoutMarginsRelativeArrangement = YES;
    row.backgroundColor = header ? UIColor.clearColor : [UIColor colorWithWhite:1 alpha:0.08];
    row.layer.cornerRadius = 12;
    [_rows addArrangedSubview:row];
}

- (void)load
{
    for (UIView* v in _rows.arrangedSubviews) [v removeFromSuperview];
    _note.text = PESTr(@"กำลังโหลด…");
    NSString* server = [NSUserDefaults.standardUserDefaults stringForKey:@"online_server"];
    if (!server.length) { _note.text = PESTr(@"ยังไม่มีเซิร์ฟเวอร์ออนไลน์"); return; }
    __weak PESRankingViewController* weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSDictionary* result = PESServerGet(server, @"/ranking");
        NSString* account = PESOnlineAccount();
        NSDictionary* mine = result && account ? PESServerGet(server, [@"/me?account=" stringByAppendingString:account]) : nil;
        dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf show:result]; [weakSelf showMine:mine account:account]; });
    });
}

- (void)showMine:(NSDictionary*)reply account:(NSString*)account
{
    if (!account) { _me.text = PESTr(@"เปิดเกมสักครั้งก่อน แล้วค่อยกลับมาตั้งชื่อที่นี่"); _rename.hidden = YES; return; }
    _rename.hidden = reply == nil;   // no answer, or a server too old to know names
    NSDictionary* p = [reply[@"player"] isKindOfClass:NSDictionary.class] ? reply[@"player"] : nil;
    _myName = [p[@"name"] isKindOfClass:NSString.class] ? p[@"name"] : nil;
    if (!reply) _me.text = nil;
    else if (!p) _me.text = PESTr(@"คุณยังไม่มีชื่อออนไลน์");
    else _me.text = [NSString stringWithFormat:PESTr(@"คุณ: %@ · ดิวิชั่น %@ · %@ แต้ม · GP %@ · เหรียญ %@"),
                     _myName ?: @"-", p[@"division"] ?: @10, p[@"points"] ?: @0, p[@"gp"] ?: @0, p[@"coins"] ?: @0];
}

- (void)askName
{
    UIAlertController* alert = [UIAlertController alertControllerWithTitle:PESTr(@"ตั้งชื่อออนไลน์")
        message:PESTr(@"ภาษาอังกฤษหรือตัวเลข 3-15 ตัว ชื่อนี้ขึ้นในเกมและหน้าอันดับ") preferredStyle:UIAlertControllerStyleAlert];
    NSString* now = [_myName hasPrefix:@"PES Player"] ? nil : _myName;
    [alert addTextFieldWithConfigurationHandler:^(UITextField* field) {
        field.text = now;
        field.placeholder = @"ToTo99";
        field.keyboardType = UIKeyboardTypeASCIICapable;
        field.autocorrectionType = UITextAutocorrectionTypeNo;
    }];
    __weak UIAlertController* weakAlert = alert;
    __weak PESRankingViewController* weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:PESTr(@"ยกเลิก") style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:PESTr(@"ตกลง") style:UIAlertActionStyleDefault handler:^(UIAlertAction*) {
        [weakSelf sendName:weakAlert.textFields.firstObject.text ?: @""];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)sendName:(NSString*)name
{
    NSString* server = [NSUserDefaults.standardUserDefaults stringForKey:@"online_server"];
    NSString* account = PESOnlineAccount();
    NSString* safe = [name stringByAddingPercentEncodingWithAllowedCharacters:NSCharacterSet.alphanumericCharacterSet];
    if (!server.length || !account || !safe) return;
    _rename.enabled = NO;
    __weak PESRankingViewController* weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSDictionary* reply = PESServerGet(server, [NSString stringWithFormat:@"/name?account=%@&name=%@", account, safe]);
        dispatch_async(dispatch_get_main_queue(), ^{
            PESRankingViewController* me = weakSelf;
            if (!me) return;
            me->_rename.enabled = YES;
            NSString* error = [reply[@"error"] isKindOfClass:NSString.class] ? reply[@"error"] : nil;
            if (reply && !error.length) { [me load]; return; }
            NSString* why = !reply ? PESTr(@"ต่อเซิร์ฟเวอร์ไม่ได้ ลองใหม่อีกครั้ง")
                : [error isEqualToString:@"taken"] ? PESTr(@"ชื่อนี้มีคนใช้แล้ว ลองชื่ออื่น")
                : PESTr(@"ชื่อใช้ไม่ได้ ใช้ภาษาอังกฤษหรือตัวเลข 3-15 ตัว");
            UIAlertController* alert = [UIAlertController alertControllerWithTitle:PESTr(@"ตั้งชื่อออนไลน์") message:why
                                                                    preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:PESTr(@"ตกลง") style:UIAlertActionStyleDefault handler:nil]];
            [me presentViewController:alert animated:YES completion:nil];
        });
    });
}

- (void)show:(NSDictionary*)result
{
    NSArray* players = [result[@"players"] isKindOfClass:NSArray.class] ? result[@"players"] : nil;
    if (!players) { _note.text = PESTr(@"ต่อเซิร์ฟเวอร์ไม่ได้ ลองใหม่อีกครั้ง"); return; }
    _note.text = [NSString stringWithFormat:PESTr(@"ออนไลน์ตอนนี้ %@ คน · ดิวิชั่น 1 สูงสุด · ฤดูกาลละ %@ แมตช์ · ชนะ 3 เสมอ 1 แต้ม"),
                  result[@"online"] ?: @0, result[@"season_matches"] ?: @10];
    [self addRow:@[ PESTr(@"อันดับ"), PESTr(@"ชื่อ"), PESTr(@"ดิวิชั่น"), PESTr(@"แต้ม"), PESTr(@"ชนะ-เสมอ-แพ้"), PESTr(@"ได้-เสีย") ] header:YES highlight:nil];
    if (players.count == 0) { _note.text = [_note.text stringByAppendingString:PESTr(@"\nยังไม่มีใครลงแข่ง")]; return; }
    for (NSDictionary* p in players)
    {
        if (![p isKindOfClass:NSDictionary.class]) continue;
        const long rank = [p[@"rank"] longValue];
        UIColor* medal = rank == 1 ? [UIColor colorWithRed:1 green:0.82 blue:0.2 alpha:1]
                       : rank == 2 ? [UIColor colorWithWhite:0.82 alpha:1]
                       : rank == 3 ? [UIColor colorWithRed:0.85 green:0.55 blue:0.3 alpha:1] : nil;
        [self addRow:@[ [NSString stringWithFormat:@"%ld", rank], [NSString stringWithFormat:@"%@", p[@"name"] ?: @"-"],
                        [NSString stringWithFormat:@"%@", p[@"division"] ?: @"-"], [NSString stringWithFormat:@"%@", p[@"points"] ?: @0],
                        [NSString stringWithFormat:@"%@-%@-%@", p[@"win"] ?: @0, p[@"draw"] ?: @0, p[@"lose"] ?: @0],
                        [NSString stringWithFormat:@"%@-%@", p[@"goals"] ?: @0, p[@"conceded"] ?: @0] ]
                header:NO highlight:medal];
    }
}
@end

@interface PESViewController : UIViewController <UIDocumentPickerDelegate, UITextFieldDelegate>
- (void)showLauncherSettingsCategory:(NSString*)category;
- (void)showLauncherSettingChoice:(NSDictionary*)item category:(NSString*)category;
- (void)startGameDownload:(NSURL*)url;
- (void)startGameDownload:(NSURL*)url headers:(NSDictionary<NSString *, NSString *> *)headers;
- (void)openDownloadPopup:(NSURL*)url;
- (void)downloadMainGame;
- (void)downloadCustomURL;
- (void)pauseGameDownload;
- (void)resumeGameDownload;
- (void)cancelGameDownload;
@end

@implementation PESViewController
{
    PESGameView* _game;
    PESTouchControls* _touch;
    UILabel* _status;
    PESThermalHUD* _thermalHUD;
    double _fpsShown;
    // End-of-match summary: frame rate and heat over the match (Match/* procedures).
    bool _matchOn;
    double _matchStart, _matchFpsSum, _matchFpsMin;
    int _matchFpsCount, _matchLowCount;
    NSProcessInfoThermalState _matchHottest;
    float _matchBatteryStart;
    UILabel* _matchSummary;
    CADisplayLink* _tick;
    NSTimer* _waitForFiles;
    bool _statusGone;
    bool _padConnected[4];
    bool _padSkipSeen[4], _padSkipHeld[4];   // the pad's skip button: down, and taken as a skip
    UIButton* _chooseISO;
    UIView* _launcher;
    UIImageView* _poster;
    UIView* _posterShade;
    UILabel* _brand;
    UIButton* _playButton;
    UIButton* _settingsButton;
    UIButton* _aboutButton;
    UIButton* _heartButton;    // ❤️ for the maker, counted by the stats worker
    UIButton* _langButton;     // 🌐 TH / EN at the top right: the launcher's language
    UIButton* _rankButton;     // 🏆, draggable: the online ranking (shown when updates.json names a server)
    bool _rankDragging;
    UIButton* _chatButton;     // floating 💬: the players' chat room (chat.mm); the player can drag it
    bool _chatDragging;
    UILabel* _chatBadge;       // red count of unread chat messages on the 💬
    UILabel* _saveReminder;    // over the game for a few seconds, after the game plan was changed
    int _saveReminders;
    UILabel* _chatToast;       // the newest unread message, shown for a few seconds
    UILabel* _chatBanner;      // the same over the game during a match
    UIButton* _gameChatButton; // 💬 over the running game, on/off in the ⚽ quick menu ("chat_in_match")
    UILabel* _gameChatBadge;   // its unread count
    bool _gameChatDragging, _gameChatShown;
    UIButton* _skipReplay;     // "ข้าม ⏭", up only while a replay or a goal celebration can be skipped
    bool _skipDragging;
    NSTimer* _chatTimer;       // checks the chat every 20 s while the launcher shows
    bool _chatChecking;
    UILabel* _playersLabel;    // how many devices have opened the app
    NSString* _statsURL;       // updates.json "stats_url" (a Cloudflare Worker)
    NSTimer* _presenceTimer;   // POST /ping every minute while the app is open (chat's online count)
    UILabel* _contactHint;     // "ติดต่อสอบถาม ›" after the credit; both open contact_url
    UIButton* _donateButton;   // "สนับสนุนผมได้ที่นี่ครับ": the owner's QR (donate_qr_url, donate.mm)
    UIButton* _modsButton;
    bool _playRequested;
    bool _pickingMods;
    bool _pickingKey;
    bool _swappingPage;   // a settings page is replacing another: show it without a slide
    bool _keyOnlineChecked;  // set for the one PLAY that follows a passed online key check
    bool _keyTimeChecked;    // set for the one PLAY that follows a passed network-time check
    bool _pickingSaves;     // the document picker is choosing save / option files
    UIButton* _saveButton;  // "install save file" button on the launcher
    UIButton* _keyButton;   // key manager (JPCPhone.key details)
    UIButton* _filesButton;
    PESDownloadManager* _downloadManager;
    UIButton* _downloadControlsButton;
    UIButton* _bugReportButton;
    UIView* _downloadPanel;
    UIButton* _downloadMainButton;
    UIButton* _downloadURLButton;
    UIButton* _downloadBackupButton;
    UIProgressView* _downloadProgress;
    UILabel* _downloadInfo;
    UILabel* _downloadStatus;
    UIButton* _pauseButton;
    UIButton* _resumeButton;
    UIButton* _cancelButton;
    UIViewController* _settingsController;
    UIButton* _pickISOButton;       // install page: choose the ISO (or its pieces) in Files
    UITextField* _linkField;        // install page: the player's own link to their backup
    UIButton* _linkGoButton;
    UIButton* _airdropButton;
    UIView* _tvNote;        // shown on the phone while the game is on the TV
    bool _onTV;             // an external display is driving the game
    PESQuickBall* _ball;    // floating quick-control ball
    AVAudioPlayer* _launcherMusic; // background song on the launcher (Documents/Music)
    NSTimeInterval _launcherMusicAt; // where the song was stopped, to go on from there
    UIButton* _musicButton;          // plays / stops that song, beside PLAY
    UIView* _snow;                   // the Christmas snowfall, behind everything on the launcher
    CFTimeInterval _transferSeen;    // when an install last told how far it is
    bool _ballShown;        // last tick's ball visibility, to bring to front only on change
    bool _wasRepairing;     // last tick's patch-unpack state, to resume start when it ends
    UIButton* _updateButton;      // manual "check for update" button on the launcher
    UIView* _updateCheckOverlay;  // centered "checking for update" notice
    bool _updateChecking;         // a check is already in flight
    UIButton* _patchStoreButton;  // "download patch" button on the launcher
    NSArray<NSDictionary*>* _storePatches;  // store/patches.json, fetched when the store opens
    NSArray<NSDictionary*>* _storeSaves;    // store/saves.json
}

// The match is the title's Match/* procedures (MatchSetup, MatchIdle, replays, pause).
// Twice a second while one runs, the frame rate and the phone's heat are noted; when the
// title moves on, a summary shows over the game for a few seconds and goes to the log.
- (void)trackMatchSummary
{
    const double now = CACurrentMediaTime();
    static double lastSample = 0;
    if (now - lastSample < 0.5) return;
    lastSample = now;
    const std::string procedure = pes::CurrentProcedure();
    const bool inMatch = procedure.rfind("Match/", 0) == 0;
    const NSProcessInfoThermalState thermal = NSProcessInfo.processInfo.thermalState;
    if (inMatch && !_matchOn)
    {
        _matchOn = true;
        _matchStart = now;
        _matchFpsSum = 0;
        _matchFpsMin = 1e9;
        _matchFpsCount = _matchLowCount = 0;
        _matchHottest = thermal;
        _matchBatteryStart = UIDevice.currentDevice.batteryLevel;
        return;
    }
    if (inMatch)
    {
        // Setup and the first seconds load the stadium; only gameplay counts.
        if (procedure == "Match/MatchSetup" || now - _matchStart < 5.0) return;
        const double fps = android::GetStats().fps;
        if (std::isfinite(fps) && fps > 0)
        {
            _matchFpsSum += fps;
            _matchFpsCount++;
            _matchFpsMin = std::min(_matchFpsMin, fps);
            const double target = frame_rate::Limit() ? double(std::min(frame_rate::Limit(), 60u)) : 60.0;
            if (fps < target * 0.85) _matchLowCount++;
        }
        if (thermal > _matchHottest) _matchHottest = thermal;
        return;
    }
    if (!_matchOn) return;
    _matchOn = false;
    if (_matchFpsCount < 20 || now - _matchStart < 60.0) return;   // a short visit, not a match

    const double average = _matchFpsSum / _matchFpsCount;
    const int minutes = int((now - _matchStart) / 60.0);
    NSString* heat = PESTr(@"ปกติ");
    UIColor* heatColour = UIColor.systemGreenColor;
    switch (_matchHottest)
    {
        case NSProcessInfoThermalStateFair: heat = PESTr(@"อุ่น"); heatColour = UIColor.systemYellowColor; break;
        case NSProcessInfoThermalStateSerious: heat = PESTr(@"ร้อน"); heatColour = UIColor.systemOrangeColor; break;
        case NSProcessInfoThermalStateCritical: heat = PESTr(@"ร้อนมาก"); heatColour = UIColor.systemRedColor; break;
        default: break;
    }
    const float batteryNow = UIDevice.currentDevice.batteryLevel;
    NSString* battery = (_matchBatteryStart >= 0 && batteryNow >= 0 && batteryNow <= _matchBatteryStart)
        ? [NSString stringWithFormat:PESTr(@"  ·  แบตลด %d%%"), int(std::lround((_matchBatteryStart - batteryNow) * 100))] : @"";
    const int lowShare = int(std::lround(100.0 * _matchLowCount / _matchFpsCount));
    NSString* advice = _matchHottest >= NSProcessInfoThermalStateSerious || lowShare > 20
        ? PESTr(@"\nเฟรมตกหรือเครื่องร้อน ลองลดความละเอียดหรือปิดเงาคมพิเศษ")
        : PESTr(@"\nเครื่องไหวสบาย ตั้งค่าภาพนี้ใช้ต่อได้");
    NSString* text = [NSString stringWithFormat:
        PESTr(@"สรุปแมตช์ (%d นาที)\nเฟรมเฉลี่ย %.0f FPS  ·  ต่ำสุด %.0f  ·  เฟรมตก %d%% ของเวลา\nอุณหภูมิสูงสุด: %@%@%@"),
        minutes, average, _matchFpsMin, lowShare, heat, battery, advice];
    LOGI("ios: match summary: %d min, average %.1f fps, lowest %.1f, below target %d%%, hottest %d, battery %.0f%% -> %.0f%%",
         minutes, average, _matchFpsMin, lowShare, int(_matchHottest), _matchBatteryStart * 100.0, batteryNow * 100.0);

    if (!_matchSummary)
    {
        _matchSummary = [UILabel new];
        _matchSummary.numberOfLines = 0;
        _matchSummary.textAlignment = NSTextAlignmentCenter;
        _matchSummary.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
        _matchSummary.textColor = UIColor.whiteColor;
        _matchSummary.backgroundColor = [UIColor colorWithWhite:0 alpha:0.78];
        _matchSummary.layer.cornerRadius = 14;
        _matchSummary.layer.masksToBounds = YES;
        _matchSummary.userInteractionEnabled = NO;
    }
    NSMutableAttributedString* styled = [[NSMutableAttributedString alloc] initWithString:text];
    const NSRange heatRange = [text rangeOfString:[PESTr(@"อุณหภูมิสูงสุด: ") stringByAppendingString:heat]];
    if (heatRange.location != NSNotFound)
        [styled addAttribute:NSForegroundColorAttributeName value:heatColour range:heatRange];
    [styled addAttribute:NSFontAttributeName value:[UIFont systemFontOfSize:17 weight:UIFontWeightBold]
                   range:NSMakeRange(0, [text rangeOfString:@"\n"].location)];
    _matchSummary.attributedText = styled;
    const CGSize area = _game.bounds.size;
    const CGFloat width = MIN(area.width - 40, 460);
    const CGSize fit = [_matchSummary sizeThatFits:CGSizeMake(width - 28, CGFLOAT_MAX)];
    _matchSummary.frame = CGRectMake((area.width - width) / 2, area.height * 0.16, width, fit.height + 26);
    _matchSummary.alpha = 0;
    [_game addSubview:_matchSummary];
    [_game bringSubviewToFront:_matchSummary];
    UILabel* label = _matchSummary;
    [UIView animateWithDuration:0.3 animations:^{ label.alpha = 1; } completion:^(BOOL) {
        [UIView animateWithDuration:0.5 delay:9.0 options:0 animations:^{ label.alpha = 0; }
                         completion:^(BOOL finished) { if (finished) [label removeFromSuperview]; }];
    }];
}

- (void)loadView
{
    _game = [[PESGameView alloc] initWithFrame:UIScreen.mainScreen.bounds];
    _game.backgroundColor = UIColor.blackColor;
    self.view = _game;
    // Attach to the process-wide coordinator before observing restoration events.
    // Otherwise a task restored at launch can notify while this ivar is still nil.
    _downloadManager = [PESDownloadManager sharedManager];

    _touch = [[PESTouchControls alloc] initWithFrame:_game.bounds];
    _touch.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _touch.hidden = YES;
    [_game addSubview:_touch];

    _launcher = [[UIView alloc] initWithFrame:_game.bounds];
    _launcher.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _launcher.backgroundColor = [UIColor colorWithRed:0.015 green:0.025 blue:0.055 alpha:1];
    [_game addSubview:_launcher];

    NSString* posterPath = PESChristmas()
        ? [[NSBundle mainBundle] pathForResource:@"pes2018-launcher-xmas" ofType:@"jpg"] : nil;
    if (!posterPath) posterPath = [[NSBundle mainBundle] pathForResource:@"pes2018-launcher" ofType:@"jpg"];
    if (posterPath) {
        _poster = [[UIImageView alloc] initWithImage:[UIImage imageWithContentsOfFile:posterPath]];
        _poster.frame = _launcher.bounds;
        _poster.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        _poster.contentMode = UIViewContentModeScaleAspectFill;
        _poster.clipsToBounds = YES;
        [_launcher addSubview:_poster];
    }

    _posterShade = PESShade();
    [_launcher addSubview:_posterShade];
    if (PESChristmas()) [self addSnow];

    _brand = [[UILabel alloc] initWithFrame:CGRectZero];
    _brand.text = @"PES 2018";
    _brand.textColor = UIColor.whiteColor;
    _brand.font = [UIFont systemFontOfSize:38 weight:UIFontWeightBlack];
    _brand.adjustsFontSizeToFitWidth = YES;
    _brand.minimumScaleFactor = 0.65;
    [_launcher addSubview:_brand];

    // The build number, above the title, so any screenshot of the launcher shows it.
    UILabel* buildTag = [[UILabel alloc] initWithFrame:CGRectZero];
    buildTag.text = [NSString stringWithFormat:@"Build %@",
        [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleVersion"] ?: @"?"];
    buildTag.textColor = PESLime();
    buildTag.tag = 1707;
    [_launcher addSubview:buildTag];

    UILabel* subtitle = [[UILabel alloc] initWithFrame:CGRectZero];
    subtitle.text = PESTr(@"Xbox 360 · iOS Native Port · ภาษาไทย");
    subtitle.textColor = [UIColor colorWithWhite:1 alpha:0.75];
    subtitle.font = [UIFont systemFontOfSize:12 weight:UIFontWeightBold];
    subtitle.tag = 1702;
    [_launcher addSubview:subtitle];

    UILabel* version = [[UILabel alloc] initWithFrame:CGRectZero];
    version.text = @"PES2018 Launcher v1.0.0 (Thai) · iOS";
    version.textColor = [UIColor colorWithWhite:1 alpha:0.6];
    version.font = [UIFont systemFontOfSize:11 weight:UIFontWeightSemibold];
    version.textAlignment = NSTextAlignmentLeft;
    version.tag = 1703;
    [_launcher addSubview:version];

    UILabel* credit = [[UILabel alloc] initWithFrame:CGRectZero];
    credit.text = @"by JPCPhone";
    credit.textColor = PESLime();
    credit.font = [UIFont systemFontOfSize:11 weight:UIFontWeightBold];
    credit.textAlignment = NSTextAlignmentLeft;
    credit.tag = 1706;
    credit.userInteractionEnabled = YES;
    [credit addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(contactTapped)]];
    [_launcher addSubview:credit];

    // Right after the credit: tapping either opens the owner's page (contact_url
    // in store/updates.json, cached so it works offline). Hidden until a link is known.
    _contactHint = [UILabel new];
    _contactHint.text = [@"·  " stringByAppendingString:
        [PESTr(@"ติดต่อสอบถาม 👇") stringByReplacingOccurrencesOfString:@"👇" withString:@"›"]];
    _contactHint.textColor = PESLime();
    _contactHint.userInteractionEnabled = YES;
    [_contactHint addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(contactTapped)]];
    _contactHint.hidden = ![self contactURL];
    [_launcher addSubview:_contactHint];

    _donateButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_donateButton setTitle:PESTr(@"สนับสนุนผมได้ที่นี่ครับ ขอบคุณครับ❤️") forState:UIControlStateNormal];
    [_donateButton setTitleColor:PESLime() forState:UIControlStateNormal];
    PESGlass(_donateButton, nil);
    _donateButton.titleLabel.adjustsFontSizeToFitWidth = YES;
    _donateButton.titleLabel.minimumScaleFactor = 0.6;
    _donateButton.contentEdgeInsets = UIEdgeInsetsMake(0, 10, 0, 10);
    [_donateButton addTarget:self action:@selector(donateTapped) forControlEvents:UIControlEventTouchUpInside];
    _donateButton.hidden = ![self donateURL];
    [_launcher addSubview:_donateButton];

    // Memory-unlock status: whether the re-signed app kept the increased-memory
    // entitlement (4 GB phones crash at full time without it). Tapping it explains.
    UIButton* mem = [UIButton buttonWithType:UIButtonTypeSystem];
    mem.tag = 1705;
    [mem addTarget:self action:@selector(showMemoryInfo) forControlEvents:UIControlEventTouchUpInside];
    [self styleGlassButton:mem];
    [_launcher addSubview:mem];
    [self refreshMemoryBadge:mem];

    _filesButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_filesButton setTitle:PESPlain(PESTr(@"📁  ไฟล์เกม")) forState:UIControlStateNormal];
    PESSymbol(_filesButton, @"folder", PESLime());
    [_filesButton addTarget:self action:@selector(showGameManager) forControlEvents:UIControlEventTouchUpInside];
    [self styleGlassButton:_filesButton];
    [_launcher addSubview:_filesButton];

    _settingsButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_settingsButton setTitle:PESPlain(PESTr(@"⚙  ตั้งค่า")) forState:UIControlStateNormal];
    PESSymbol(_settingsButton, @"gearshape", PESLime());
    [_settingsButton addTarget:self action:@selector(showLauncherSettings) forControlEvents:UIControlEventTouchUpInside];
    [self styleGlassButton:_settingsButton];
    [_launcher addSubview:_settingsButton];

    _aboutButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_aboutButton setTitle:PESPlain(PESTr(@"ⓘ  เกี่ยวกับ")) forState:UIControlStateNormal];
    PESSymbol(_aboutButton, @"info.circle", PESLime());
    [_aboutButton addTarget:self action:@selector(showAbout) forControlEvents:UIControlEventTouchUpInside];
    [self styleGlassButton:_aboutButton];
    [_launcher addSubview:_aboutButton];

    _langButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_langButton setTitle:PESEnglish() ? @"English" : @"ภาษาไทย" forState:UIControlStateNormal];
    PESSymbol(_langButton, @"globe", PESLime());
    [_langButton addTarget:self action:@selector(languageTapped) forControlEvents:UIControlEventTouchUpInside];
    [self styleGlassButton:_langButton];
    [_launcher addSubview:_langButton];

    _heartButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_heartButton addTarget:self action:@selector(heartTapped) forControlEvents:UIControlEventTouchUpInside];
    [self styleGlassButton:_heartButton];
    _heartButton.hidden = YES;   // shown once the counter answers
    [_launcher addSubview:_heartButton];

    // The online ranking: a round trophy beside PLAY; the player can drag it anywhere.
    _rankButton = [UIButton buttonWithType:UIButtonTypeSystem];
    PESSymbol(_rankButton, @"trophy", PESLime());
    _rankButton.accessibilityLabel = PESPlain(PESTr(@"🏆 อันดับออนไลน์"));
    [self styleGlassButton:_rankButton];
    [_rankButton addTarget:self action:@selector(openRanking) forControlEvents:UIControlEventTouchUpInside];
    [_rankButton addGestureRecognizer:[[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(rankDragged:)]];
    [_launcher addSubview:_rankButton];

    // The players' chat: a round 💬 floating in the bottom-right corner.
    _chatButton = [UIButton buttonWithType:UIButtonTypeSystem];
    PESSymbol(_chatButton, @"message.fill", PESLime());
    [self styleGlassButton:_chatButton];
    [_chatButton addTarget:self action:@selector(openChat) forControlEvents:UIControlEventTouchUpInside];
    [_chatButton addGestureRecognizer:[[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(chatDragged:)]];
    [_launcher addSubview:_chatButton];
    _chatBadge = [UILabel new];
    _chatBadge.backgroundColor = UIColor.systemRedColor;
    _chatBadge.textColor = UIColor.whiteColor;
    _chatBadge.textAlignment = NSTextAlignmentCenter;
    _chatBadge.font = [UIFont systemFontOfSize:12 weight:UIFontWeightBold];
    _chatBadge.clipsToBounds = YES;
    _chatBadge.hidden = YES;
    _chatBadge.userInteractionEnabled = NO;
    [_chatButton addSubview:_chatBadge];
    _chatToast = [UILabel new];
    _chatToast.backgroundColor = [UIColor colorWithRed:0.07 green:0.09 blue:0.08 alpha:0.95];
    _chatToast.textColor = UIColor.whiteColor;
    _chatToast.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    _chatToast.layer.borderWidth = 1;
    _chatToast.layer.borderColor = PESCardBorder().CGColor;
    _chatToast.layer.cornerRadius = 12;
    _chatToast.clipsToBounds = YES;
    _chatToast.alpha = 0;
    _chatToast.userInteractionEnabled = YES;
    [_chatToast addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(openChat)]];
    [_launcher addSubview:_chatToast];
    _chatTimer = [NSTimer timerWithTimeInterval:20.0 target:self selector:@selector(checkChat) userInfo:nil repeats:YES];
    [NSRunLoop.mainRunLoop addTimer:_chatTimer forMode:NSRunLoopCommonModes];
    _playersLabel = [UILabel new];
    _playersLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.6];
    _playersLabel.adjustsFontSizeToFitWidth = YES;
    _playersLabel.minimumScaleFactor = 0.7;
    [_launcher addSubview:_playersLabel];
    [self applyCommunityStats:nil];

    _bugReportButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_bugReportButton setTitle:PESPlain(PESTr(@"🐞  แจ้งบัค")) forState:UIControlStateNormal];
    PESSymbol(_bugReportButton, @"ladybug", PESLime());
    [_bugReportButton addTarget:self action:@selector(showBugReport) forControlEvents:UIControlEventTouchUpInside];
    [self styleGlassButton:_bugReportButton];
    [_launcher addSubview:_bugReportButton];

    _updateButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_updateButton setTitle:PESPlain(PESTr(@"⟳  อัพเดท")) forState:UIControlStateNormal];
    PESSymbol(_updateButton, @"arrow.clockwise", PESLime());
    [_updateButton addTarget:self action:@selector(checkForUpdateTapped) forControlEvents:UIControlEventTouchUpInside];
    [self styleGlassButton:_updateButton];
    [_launcher addSubview:_updateButton];

    _patchStoreButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_patchStoreButton setTitle:PESPlain(PESTr(@"🧩  แพทช์")) forState:UIControlStateNormal];
    PESSymbol(_patchStoreButton, @"puzzlepiece.extension", PESLime());
    [_patchStoreButton addTarget:self action:@selector(showPatchStore) forControlEvents:UIControlEventTouchUpInside];
    [self styleGlassButton:_patchStoreButton];
    [_launcher addSubview:_patchStoreButton];

    _saveButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_saveButton setTitle:PESPlain(PESTr(@"💾  เซฟ")) forState:UIControlStateNormal];
    PESSymbol(_saveButton, @"square.and.arrow.down", PESLime());
    [_saveButton addTarget:self action:@selector(showSaveStore) forControlEvents:UIControlEventTouchUpInside];
    [self styleGlassButton:_saveButton];
    [_launcher addSubview:_saveButton];

    _keyButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_keyButton setTitle:PESPlain(PESTr(@"🔑  กุญแจ")) forState:UIControlStateNormal];
    PESSymbol(_keyButton, @"key", PESLime());
    [_keyButton addTarget:self action:@selector(showKeyManager) forControlEvents:UIControlEventTouchUpInside];
    [self styleGlassButton:_keyButton];
    [_launcher addSubview:_keyButton];

    _playButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_playButton setTitle:PESPlain(PESTr(@"▶  เล่นเกม")) forState:UIControlStateNormal];
    PESSymbol(_playButton, @"play.fill", PESInk());
    [_playButton addTarget:self action:@selector(playGame) forControlEvents:UIControlEventTouchUpInside];
    _playButton.hidden = YES; // shown only after a complete game install is verified
    [self stylePlayButton:_playButton];
    if (PESChristmas()) {
        [_playButton setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
        _playButton.tintColor = UIColor.whiteColor;
        PESGlass(_playButton, PESChristmasRed());
    }

    // Plays and stops the launcher's song, right on the first screen.
    _musicButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_musicButton addTarget:self action:@selector(musicTapped) forControlEvents:UIControlEventTouchUpInside];
    [self styleGlassButton:_musicButton];
    [_launcher addSubview:_musicButton];
    [self refreshMusicButton];

    _downloadPanel = [[UIView alloc] initWithFrame:CGRectZero];
    PESGlass(_downloadPanel, nil);
    [_launcher addSubview:_downloadPanel];
    // PLAY sits on the left, under the title; the panel on the right never overlaps it.
    [_launcher addSubview:_playButton];

    UILabel* gameTitle = [[UILabel alloc] initWithFrame:CGRectZero];
    gameTitle.text = PESTr(@"สถานะเกม");
    gameTitle.textColor = UIColor.whiteColor;
    gameTitle.font = [UIFont systemFontOfSize:21 weight:UIFontWeightBold];
    gameTitle.tag = 1710;
    [_downloadPanel addSubview:gameTitle];

    _downloadInfo = [[UILabel alloc] initWithFrame:CGRectZero];
    _downloadInfo.text = PESTr(@"ISO ของคุณเองผ่านแอป Files");
    _downloadInfo.textColor = [UIColor colorWithWhite:1 alpha:0.7];
    _downloadInfo.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    _downloadInfo.numberOfLines = 2;
    [_downloadPanel addSubview:_downloadInfo];

    _downloadMainButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_downloadMainButton setTitle:PESTr(@"⬇  ดาวน์โหลดเกม (ลิงก์หลัก) · GoFile") forState:UIControlStateNormal];
    [_downloadMainButton addTarget:self action:@selector(downloadMainGame) forControlEvents:UIControlEventTouchUpInside];
    [self styleLauncherButton:_downloadMainButton primary:YES];
    _downloadMainButton.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightBold];
    [_downloadPanel addSubview:_downloadMainButton];
    _downloadMainButton.hidden = YES;   // PES 2018: no game download links; the player adds their own ISO in Files

    _downloadURLButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_downloadURLButton setTitle:PESTr(@"⬇  ดาวน์โหลดสำรอง 2 · Pixeldrain") forState:UIControlStateNormal];
    [_downloadURLButton addTarget:self action:@selector(downloadBackupGame) forControlEvents:UIControlEventTouchUpInside];
    [self styleLauncherButton:_downloadURLButton primary:NO];
    _downloadURLButton.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    [_downloadPanel addSubview:_downloadURLButton];
    _downloadURLButton.hidden = YES;   // PES 2018: no game download links; the player adds their own ISO in Files

    _downloadBackupButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_downloadBackupButton setTitle:PESTr(@"⬇  ดาวน์โหลดสำรอง 3 · Google Drive") forState:UIControlStateNormal];
    [_downloadBackupButton addTarget:self action:@selector(downloadCustomURL) forControlEvents:UIControlEventTouchUpInside];
    [self styleLauncherButton:_downloadBackupButton primary:NO];
    _downloadBackupButton.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    [_downloadPanel addSubview:_downloadBackupButton];
    _downloadBackupButton.hidden = YES;   // PES 2018: no game download links; the player adds their own ISO in Files

    PESStatusList* statusRows = [[PESStatusList alloc] initWithFrame:CGRectZero];
    statusRows.tag = 1720;
    [_downloadPanel addSubview:statusRows];

    // ---- install page (shown until the game is installed) ----
    _pickISOButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_pickISOButton setTitle:PESPlain(PESTr(@"📁  เลือก ISO จาก Files")) forState:UIControlStateNormal];
    PESSymbol(_pickISOButton, @"folder.fill", PESInk());
    [_pickISOButton addTarget:self action:@selector(chooseGameImage) forControlEvents:UIControlEventTouchUpInside];
    [self stylePanelButton:_pickISOButton];
    _pickISOButton.backgroundColor = PESLime();
    [_pickISOButton setTitleColor:PESInk() forState:UIControlStateNormal];
    [_downloadPanel addSubview:_pickISOButton];

    UILabel* orLabel = [UILabel new];
    orLabel.text = PESTr(@"หรือ  ·  ดาวน์โหลดจากลิงก์ของคุณเอง");
    orLabel.textColor = [UIColor colorWithWhite:1 alpha:0.7];
    orLabel.tag = 1721;
    [_downloadPanel addSubview:orLabel];

    _linkField = [UITextField new];
    _linkField.placeholder = PESTr(@"วางลิงก์ไฟล์สำรองของคุณ…");
    _linkField.attributedPlaceholder = [[NSAttributedString alloc] initWithString:PESTr(@"วางลิงก์ไฟล์สำรองของคุณ…")
        attributes:@{NSForegroundColorAttributeName: [UIColor colorWithWhite:1 alpha:0.42]}];
    _linkField.textColor = UIColor.whiteColor;
    _linkField.backgroundColor = [UIColor colorWithWhite:0 alpha:0.35];
    _linkField.layer.cornerRadius = 10;
    _linkField.layer.borderWidth = 1;
    _linkField.layer.borderColor = PESCardBorder().CGColor;
    _linkField.leftView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 12, 10)];
    _linkField.leftViewMode = UITextFieldViewModeAlways;
    _linkField.keyboardType = UIKeyboardTypeURL;
    _linkField.autocapitalizationType = UITextAutocapitalizationTypeNone;
    _linkField.autocorrectionType = UITextAutocorrectionTypeNo;
    _linkField.returnKeyType = UIReturnKeyGo;
    _linkField.clearButtonMode = UITextFieldViewModeWhileEditing;
    _linkField.delegate = self;
    _linkField.text = [NSUserDefaults.standardUserDefaults stringForKey:@"own_game_link"];
    [_downloadPanel addSubview:_linkField];

    _linkGoButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_linkGoButton setTitle:PESTr(@"ดาวน์โหลด") forState:UIControlStateNormal];
    [_linkGoButton setTitleColor:PESLime() forState:UIControlStateNormal];
    _linkGoButton.backgroundColor = [PESLime() colorWithAlphaComponent:0.18];
    [_linkGoButton addTarget:self action:@selector(downloadOwnLink) forControlEvents:UIControlEventTouchUpInside];
    [_downloadPanel addSubview:_linkGoButton];

    UILabel* linkHint = [UILabel new];
    linkHint.text = PESTr(@"ลิงก์ตรง, Google Drive หรือหน้าแชร์ GoFile · ISO ไฟล์เดียว · พักและต่อได้");
    linkHint.textColor = [UIColor colorWithWhite:1 alpha:0.55];
    linkHint.adjustsFontSizeToFitWidth = YES;
    linkHint.minimumScaleFactor = 0.7;
    linkHint.tag = 1722;
    [_downloadPanel addSubview:linkHint];

    _airdropButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_airdropButton setTitle:PESPlain(PESTr(@"💻  โอนจากคอมผ่าน AirDrop / Finder (วิธีทำ)")) forState:UIControlStateNormal];
    PESSymbol(_airdropButton, @"laptopcomputer", PESLime());
    [_airdropButton addTarget:self action:@selector(showTransferHelp) forControlEvents:UIControlEventTouchUpInside];
    [self stylePanelButton:_airdropButton];
    [_downloadPanel addSubview:_airdropButton];

    // The install steps, on the left in PLAY's place until the game is installed.
    UILabel* steps = [UILabel new];
    steps.numberOfLines = 0;
    steps.tag = 1730;
    [_launcher addSubview:steps];

    _status = [[UILabel alloc] initWithFrame:CGRectZero];
    _status.numberOfLines = 1;
    _status.textColor = UIColor.whiteColor;
    _status.adjustsFontSizeToFitWidth = YES;
    _status.minimumScaleFactor = 0.65;
    _status.text = PESPlain(PESTr(@"🔴 ตรวจไม่พบไฟล์เกม · เลือกดาวน์โหลดหรือนำเข้า ISO"));
    [_downloadPanel addSubview:_status];

    _downloadStatus = [[UILabel alloc] initWithFrame:CGRectZero];
    _downloadStatus.numberOfLines = 1;
    _downloadStatus.textColor = [UIColor colorWithWhite:0.92 alpha:1.0];
    _downloadStatus.font = [UIFont monospacedDigitSystemFontOfSize:13 weight:UIFontWeightSemibold];
    _downloadStatus.text = PESTr(@"พร้อมดาวน์โหลด");
    _downloadStatus.adjustsFontSizeToFitWidth = YES;
    _downloadStatus.minimumScaleFactor = 0.6;
    [_downloadPanel addSubview:_downloadStatus];

    _downloadProgress = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleDefault];
    _downloadProgress.progressTintColor = PESLime();
    _downloadProgress.trackTintColor = [UIColor colorWithWhite:1 alpha:0.18];
    _downloadProgress.progress = 0;
    [_downloadPanel addSubview:_downloadProgress];

    _pauseButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_pauseButton setTitle:PESPlain(PESTr(@"Ⅱ พัก")) forState:UIControlStateNormal];
    PESSymbol(_pauseButton, @"pause.fill", PESLime());
    [_pauseButton addTarget:self action:@selector(pauseGameDownload) forControlEvents:UIControlEventTouchUpInside];
    [self stylePanelButton:_pauseButton];
    [_downloadPanel addSubview:_pauseButton];

    _resumeButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_resumeButton setTitle:PESPlain(PESTr(@"▶ ต่อ")) forState:UIControlStateNormal];
    PESSymbol(_resumeButton, @"play.fill", PESLime());
    [_resumeButton addTarget:self action:@selector(resumeGameDownload) forControlEvents:UIControlEventTouchUpInside];
    [self stylePanelButton:_resumeButton];
    [_downloadPanel addSubview:_resumeButton];

    _cancelButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_cancelButton setTitle:PESPlain(PESTr(@"✕ ยกเลิก")) forState:UIControlStateNormal];
    PESSymbol(_cancelButton, @"xmark", PESLime());
    [_cancelButton addTarget:self action:@selector(cancelGameDownload) forControlEvents:UIControlEventTouchUpInside];
    [self stylePanelButton:_cancelButton];
    [_downloadPanel addSubview:_cancelButton];

    _downloadControlsButton = [UIButton buttonWithType:UIButtonTypeSystem];
    _downloadControlsButton.hidden = YES;

    _chooseISO = [UIButton buttonWithType:UIButtonTypeSystem];
    _chooseISO.hidden = YES;
    _modsButton = [UIButton buttonWithType:UIButtonTypeSystem];
    _modsButton.hidden = YES;

    __weak typeof(self) weakSelf = self;
    [NSNotificationCenter.defaultCenter addObserverForName:PESDownloadStateDidChangeNotification
        object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
            __strong typeof(weakSelf) self = weakSelf;
            if (!self || note.object != self->_downloadManager) return;
            BOOL paused = [note.userInfo[@"paused"] boolValue];
            BOOL running = [note.userInfo[@"running"] boolValue];
            self->_pauseButton.enabled = running && !paused;
            self->_resumeButton.enabled = paused && !running;
            self->_cancelButton.enabled = running || paused;
            self->_downloadMainButton.enabled = !running && !paused;
            self->_downloadURLButton.enabled = !running && !paused;
            self->_downloadBackupButton.enabled = !running && !paused;
            int64_t received = [note.userInfo[@"received"] longLongValue];
            int64_t expected = [note.userInfo[@"expected"] longLongValue];
            if (expected > 0) {
                double fraction = std::max(0.0, std::min(1.0, double(received) / double(expected)));
                self->_downloadProgress.progress = (float)fraction;
                // Safari-style: amount, speed and time left, the speed smoothed so
                // the estimate does not jump with every callback.
                static double smoothedSpeed = 0;
                const double speed = [note.userInfo[@"speed"] doubleValue];
                if (speed > 0) smoothedSpeed = smoothedSpeed > 0 ? 0.8 * smoothedSpeed + 0.2 * speed : speed;
                NSString *rate = @"";
                if (smoothedSpeed > 0) {
                    const double left = double(expected - received) / smoothedSpeed;
                    NSString *eta = left >= 3600 ? [NSString stringWithFormat:PESTr(@"เหลือ %d ชม. %d นาที"), int(left / 3600), int(fmod(left, 3600) / 60)]
                                  : left >= 60 ? [NSString stringWithFormat:PESTr(@"เหลือ %d นาที"), int(left / 60) + 1]
                                               : PESTr(@"เหลือไม่ถึง 1 นาที");
                    rate = [NSString stringWithFormat:@"  ·  %.1f MB/s  ·  %@", smoothedSpeed / 1e6, eta];
                }
                self->_downloadStatus.text = [NSString stringWithFormat:PESTr(@"กำลังดาวน์โหลด  %.1f%%  ·  %.2f / %.2f GB%@"),
                    100.0 * fraction, double(received) / 1e9, double(expected) / 1e9, rate];
            } else if ([note.userInfo[@"restored"] boolValue]) {
                self->_downloadStatus.text = PESTr(@"กู้คืนรายการดาวน์โหลดแล้ว · กำลังตรวจสอบข้อมูล…");
            }
            if (paused) self->_downloadStatus.text = PESTr(@"พักดาวน์โหลดแล้ว · สามารถกด ต่อ เพื่อดาวน์โหลดต่อ");
        }];
    [NSNotificationCenter.defaultCenter addObserverForName:@"PESInstallProgressDidChange"
        object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
            NSString *message = note.userInfo[@"text"];
            self->_transferSeen = CACurrentMediaTime();
            [self refreshTransferControls];
            double fraction = [note.userInfo[@"fraction"] doubleValue];
            if (fraction >= 0.0) {
                self->_downloadProgress.progress = (float)fraction;
                // InstallReport already formats a compact percentage. Do not
                // prepend a second percentage or duplicate the whole message.
                self->_downloadStatus.text = message.length ? message :
                    [NSString stringWithFormat:PESTr(@"ติดตั้ง %.1f%%"), 100.0 * fraction];
            } else {
                self->_downloadProgress.progress = 0.0f;
                self->_downloadStatus.text = message.length ? message : PESTr(@"กำลังเตรียมติดตั้ง ISO…");
            }
            self->_downloadStatus.hidden = NO;
            [self->_downloadPanel bringSubviewToFront:self->_downloadStatus];
            self->_downloadMainButton.enabled = NO;
            self->_downloadURLButton.enabled = NO;
            self->_downloadBackupButton.enabled = NO;
        }];

    // Replay the manager snapshot in case background-task enumeration finished
    // before this view controller registered its observer.
    [_downloadManager publishCurrentState];

    _thermalHUD = [[PESThermalHUD alloc] initWithFrame:CGRectMake(0, 0, 220, 86)];
    _thermalHUD.hidden = YES;
    _thermalHUD.userInteractionEnabled = NO;
    [_game addSubview:_thermalHUD];

    // The floating quick-control ball: HUD on/off and the two opacities, always
    // reachable during a match without opening the settings page.
    _ball = [[PESQuickBall alloc] initWithFrame:CGRectMake(0, 0, 58, 58)];
    __weak __typeof__(self) bugHost = self;
    _ball.onBugReport = ^{ [bugHost openGameBugReport]; };
    _ball.hidden = YES;
    _ball.onControlOpacity = ^(CGFloat a) {
        PESViewController* s = weakSelf; if (s) [s->_touch setControlOpacity:a];
    };
    _ball.onHudOpacity = ^(CGFloat) {
        PESViewController* s = weakSelf; if (s) [s->_thermalHUD applySettings];
    };
    _ball.onHudToggle = ^{
        PESViewController* s = weakSelf;
        if (!s) return;
        s->_thermalHUD.hidden = !(g_started.load() && (PESHudShowsFPS() || PESHudShowsDetails()));
        [s viewDidLayoutSubviews];   // the frame's height follows what is shown
    };
    [_game addSubview:_ball];

    // The chat over the running game: a 💬 of its own, dragged anywhere.
    _gameChatButton = [UIButton buttonWithType:UIButtonTypeSystem];
    PESSymbol(_gameChatButton, @"message.fill", PESLime());
    PESSymbolSize(_gameChatButton, 17.0);
    // Over the game: a plain colour, as live glass would cost frames.
    _gameChatButton.backgroundColor = [UIColor colorWithRed:0.05 green:0.08 blue:0.09 alpha:0.7];
    _gameChatButton.layer.borderWidth = 1;
    _gameChatButton.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.35].CGColor;
    _gameChatButton.layer.cornerRadius = 22;
    _gameChatButton.bounds = CGRectMake(0, 0, 44, 44);
    _gameChatButton.hidden = YES;
    [_gameChatButton addTarget:self action:@selector(openGameChat) forControlEvents:UIControlEventTouchUpInside];
    [_gameChatButton addGestureRecognizer:[[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(gameChatDragged:)]];
    _gameChatBadge = [UILabel new];
    _gameChatBadge.backgroundColor = UIColor.systemRedColor;
    _gameChatBadge.textColor = UIColor.whiteColor;
    _gameChatBadge.textAlignment = NSTextAlignmentCenter;
    _gameChatBadge.font = [UIFont systemFontOfSize:12 weight:UIFontWeightBold];
    _gameChatBadge.layer.cornerRadius = 10;
    _gameChatBadge.clipsToBounds = YES;
    _gameChatBadge.hidden = YES;
    [_gameChatButton addSubview:_gameChatBadge];
    [_game addSubview:_gameChatButton];

    _skipReplay = [UIButton buttonWithType:UIButtonTypeSystem];
    [_skipReplay setTitle:PESTr(@"ข้าม ⏭") forState:UIControlStateNormal];
    [_skipReplay setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    _skipReplay.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightBold];
    _skipReplay.backgroundColor = [UIColor colorWithRed:0.07 green:0.09 blue:0.08 alpha:0.75];
    _skipReplay.layer.borderWidth = 1;
    _skipReplay.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.35].CGColor;
    _skipReplay.layer.cornerRadius = 19;
    _skipReplay.hidden = YES;
    [_skipReplay addTarget:self action:@selector(skipReplayTapped) forControlEvents:UIControlEventTouchUpInside];
    [_skipReplay addGestureRecognizer:[[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(skipReplayDragged:)]];
    [_game addSubview:_skipReplay];

    // When a TV is plugged in over HDMI, the game moves to the TV and the phone
    // becomes the gamepad: keep the touch controls, and cover the (now blank)
    // game view with a "playing on TV" note.
    extern NSString* const kPESExternalDisplayChanged;
    [NSNotificationCenter.defaultCenter addObserverForName:kPESExternalDisplayChanged
        object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification* note) {
            self->_onTV = [note.object boolValue];
            [self showTVNote:self->_onTV];
        }];
    // An external display may already be connected at launch.
    if (@available(iOS 16.0, *)) {
        for (UIScene* s in UIApplication.sharedApplication.connectedScenes) {
            if ([s.session.role isEqualToString:UIWindowSceneSessionRoleExternalDisplayNonInteractive]) {
                _onTV = YES; break;
            }
        }
        if (_onTV) [self showTVNote:YES];
    }
}

// Cover (or uncover) the game view on the phone with a "playing on TV" note.
- (void)showTVNote:(BOOL)on
{
    if (!on) { _tvNote.hidden = YES; return; }
    if (!_tvNote) {
        _tvNote = [[UIView alloc] initWithFrame:_game.bounds];
        _tvNote.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        _tvNote.backgroundColor = [UIColor colorWithRed:0.015 green:0.025 blue:0.055 alpha:1];
        _tvNote.userInteractionEnabled = NO;   // touch passes through to the controls

        UILabel* label = [[UILabel alloc] initWithFrame:_tvNote.bounds];
        label.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        label.numberOfLines = 0;
        label.textAlignment = NSTextAlignmentCenter;
        label.textColor = UIColor.whiteColor;
        label.font = [UIFont systemFontOfSize:22 weight:UIFontWeightSemibold];
        label.text = PESTr(@"📺 กำลังเล่นบนทีวี\n\nใช้มือถือเป็นจอยควบคุม");
        [_tvNote addSubview:label];
        // Below the touch controls, so the buttons stay usable on top.
        [_game insertSubview:_tvNote belowSubview:_touch];
    }
    _tvNote.frame = _game.bounds;
    _tvNote.hidden = NO;
    [_game insertSubview:_tvNote belowSubview:_touch];
}

- (void)viewDidLayoutSubviews
{
    [super viewDidLayoutSubviews];

    // Responsive landscape layout: preserve the same composition on every
    // iPhone size while allowing the background to bleed to every screen edge.
    const CGRect bounds = _launcher.bounds;
    const CGFloat w = CGRectGetWidth(bounds), h = CGRectGetHeight(bounds);
    if (w < 1 || h < 1) return;

    const UIEdgeInsets safe = self.view.safeAreaInsets;
    const CGFloat referenceScale = MIN(w / 896.0, h / 414.0);
    const CGFloat scale = MIN(1.45, MAX(0.72, referenceScale));
    const BOOL compact = (h < 350 || w < 700);

    // Keep controls inside the usable landscape area; the artwork itself stays
    // full-bleed behind the safe areas.
    const CGFloat edgeX = MAX(10.0 * scale, safe.left + 7.0 * scale);
    const CGFloat edgeRight = MAX(10.0 * scale, safe.right + 7.0 * scale);
    const CGFloat edgeTop = MAX(7.0 * scale, safe.top + 5.0 * scale);
    const CGFloat edgeBottom = MAX(7.0 * scale, safe.bottom + 5.0 * scale);
    const CGFloat usableW = MAX(1.0, w - edgeX - edgeRight);

    _poster.frame = bounds;
    _posterShade.frame = bounds;
    if (_snow) {
        _snow.frame = bounds;
        CAEmitterLayer* flakes = (CAEmitterLayer*)_snow.layer.sublayers.firstObject;
        flakes.frame = bounds;
        flakes.emitterPosition = CGPointMake(w / 2.0, -12.0);
        flakes.emitterSize = CGSizeMake(w * 1.1, 1.0);
    }
    {
        // "hud_scale" shrinks the HUD frame (and everything in it) so it covers less of the game.
        double hudScale = [NSUserDefaults.standardUserDefaults objectForKey:@"hud_scale"]
            ? [NSUserDefaults.standardUserDefaults doubleForKey:@"hud_scale"] : 0.75;
        if (!std::isfinite(hudScale)) hudScale = 0.75;
        hudScale = MIN(1.0, MAX(0.4, hudScale));
        const CGFloat hudW = 220.0 * scale * hudScale, hudH = PESHudDesignHeight() * scale * hudScale;
        _thermalHUD.frame = CGRectMake([NSUserDefaults.standardUserDefaults boolForKey:@"fps_top_right"]
            ? w - safe.right - hudW - 8.0 * scale : MAX(4.0 * scale, safe.left - 18.0 * scale),
            edgeTop + 2.0 * scale, hudW, hudH);
    }
    [_thermalHUD applySettings];

    // Place the floating ball from its saved spot (fraction of the view), or
    // the right edge, midway down, the first time.
    {
        NSUserDefaults* dd = NSUserDefaults.standardUserDefaults;
        const CGFloat ballD = MAX(48.0, 58.0 * scale);
        const CGFloat fx = [dd objectForKey:@"ball_x"] ? std::clamp<CGFloat>([dd doubleForKey:@"ball_x"], 0.0, 1.0) : 0.94;
        const CGFloat fy = [dd objectForKey:@"ball_y"] ? std::clamp<CGFloat>([dd doubleForKey:@"ball_y"], 0.0, 1.0) : 0.48;
        _ball.bounds = CGRectMake(0, 0, ballD, ballD);
        CGFloat cx = std::clamp<CGFloat>(w * fx, ballD * 0.5, w - ballD * 0.5);
        CGFloat cy = std::clamp<CGFloat>(h * fy, ballD * 0.5, h - ballD * 0.5);
        _ball.center = CGPointMake(cx, cy);
    }
    // Where the player dragged it, or under the top row of buttons, in the middle.
    if (!_skipDragging) {
        NSUserDefaults* dd = NSUserDefaults.standardUserDefaults;
        _skipReplay.bounds = CGRectMake(0, 0, _skipReplay.currentImage ? 128.0 : 96.0, 38.0);
        _skipReplay.center = [self skipReplayClamp:[dd objectForKey:@"skip_x"] && [dd objectForKey:@"skip_y"]
            ? CGPointMake([dd doubleForKey:@"skip_x"] * w, [dd doubleForKey:@"skip_y"] * h)
            : CGPointMake(w / 2.0, h * 0.24 + 19.0)];
    }
    // The game's 💬: where the player left it, or the left edge between the
    // shoulder buttons and the stick, which no control uses.
    if (!_gameChatDragging) {
        NSUserDefaults* dd = NSUserDefaults.standardUserDefaults;
        const CGPoint c = [dd objectForKey:@"game_chat_x"] && [dd objectForKey:@"game_chat_y"]
            ? CGPointMake([dd doubleForKey:@"game_chat_x"] * w, [dd doubleForKey:@"game_chat_y"] * h)
            : CGPointMake(0, h * 0.42);
        _gameChatButton.center = [self gameChatClamp:c];
    }

    // Two columns: title, PLAY and the menu on the left; the game-status card on the right.
    const CGFloat colGap = 18.0 * scale;
    const CGFloat panelW = MIN(330.0 * scale, usableW * 0.38);
    const CGFloat leftW = usableW - panelW - colGap;
    const CGFloat leftX = edgeX + 14.0 * scale;

    _brand.font = [UIFont systemFontOfSize:MIN(64.0, MAX(34.0, 54.0 * scale)) weight:UIFontWeightBlack];
    _brand.frame = CGRectMake(leftX, edgeTop + 22.0 * scale, leftW * 0.92, 58.0 * scale);
    UILabel* buildTag = (UILabel*)[_launcher viewWithTag:1707];
    buildTag.font = [UIFont systemFontOfSize:MAX(11.0, 14.0 * scale) weight:UIFontWeightBold];
    buildTag.frame = CGRectMake(leftX + 2.0 * scale, edgeTop + 3.0 * scale, leftW * 0.5, 19.0 * scale);
    UILabel* subtitle = (UILabel*)[_launcher viewWithTag:1702];
    subtitle.font = [UIFont systemFontOfSize:MAX(9.0, 12.0 * scale) weight:UIFontWeightMedium];
    subtitle.frame = CGRectMake(leftX + 2.0 * scale, CGRectGetMaxY(_brand.frame) + 3.0 * scale, leftW * 0.92, 18.0 * scale);
    // What the buttons and lines of the left column may take.
    const CGFloat columnW = leftW - 14.0 * scale;
    // Memory-unlock badge (tap explains), under the subtitle.
    UIButton* mem = (UIButton*)[_launcher viewWithTag:1705];
    {
        const CGFloat memH = 23.0 * scale;
        mem.titleLabel.font = [UIFont systemFontOfSize:MAX(8.5, 10.5 * scale) weight:UIFontWeightSemibold];
        PESSymbolSize(mem, MAX(8.0, 10.0 * scale));
        mem.frame = CGRectMake(leftX, CGRectGetMaxY(subtitle.frame) + 5.0 * scale,
                               MIN(columnW, ceil(mem.intrinsicContentSize.width) + 8.0), memH);
        mem.layer.cornerRadius = memH / 2.0;
    }

    // From the bottom up: the small print, the two thank-you pills, then the free space.
    const CGFloat lineH = 16.0 * scale, lineY = h - edgeBottom - lineH;
    {
        // One line: version, credit, contact, players. Each takes what it needs, the last the rest.
        UILabel* version = (UILabel*)[_launcher viewWithTag:1703];
        UILabel* credit = (UILabel*)[_launcher viewWithTag:1706];
        CGFloat x = leftX + 1.0 * scale;
        const CGFloat right = leftX + columnW;
        for (UILabel* one in @[version, credit, _contactHint, _playersLabel]) {
            const BOOL gold = one == credit || one == _contactHint;
            one.font = [UIFont systemFontOfSize:MAX(8.0, 10.0 * scale) weight:gold ? UIFontWeightBold : UIFontWeightMedium];
            if (one.hidden || !one.text.length) { one.frame = CGRectZero; continue; }
            const CGFloat need = ceil([one sizeThatFits:CGSizeMake(columnW, lineH)].width);
            one.frame = CGRectMake(x, lineY, MAX(0.0, MIN(need, right - x)), lineH);
            x = CGRectGetMaxX(one.frame) + (one == credit ? 5.0 : 11.0) * scale;
        }
    }
    const CGFloat pillH = 28.0 * scale, pillY = lineY - pillH - 6.0 * scale;
    {
        CGFloat x = leftX;
        for (UIButton* pill in @[_donateButton, _heartButton]) {
            pill.titleLabel.font = [UIFont systemFontOfSize:MAX(9.0, 11.0 * scale) weight:UIFontWeightSemibold];
            pill.titleLabel.adjustsFontSizeToFitWidth = YES;
            pill.titleLabel.minimumScaleFactor = 0.6;
            pill.layer.cornerRadius = pillH / 2.0;
            if (pill.hidden) continue;
            const CGFloat need = ceil([pill.titleLabel sizeThatFits:CGSizeMake(columnW, pillH)].width) + 26.0 * scale;
            pill.frame = CGRectMake(x, pillY, MIN(need, pill == _donateButton ? columnW * 0.55 : leftX + columnW - x), pillH);
            x = CGRectGetMaxX(pill.frame) + 9.0 * scale;
        }
    }

    // PLAY, with the song and the ranking as round buttons beside it.
    const CGFloat playW = MIN(250.0 * scale, leftW * 0.56);
    const CGFloat playH = (compact ? 48.0 : 54.0) * scale;
    const CGFloat playY = MAX(CGRectGetMaxY(mem.frame) + 12.0 * scale, h * 0.42);
    _playButton.frame = CGRectMake(leftX, playY, playW, playH);
    _playButton.titleLabel.font = [UIFont systemFontOfSize:MAX(15.0, 20.0 * scale) weight:UIFontWeightBold];
    PESSymbolSize(_playButton, MAX(13.0, 17.0 * scale));
    _playButton.layer.cornerRadius = playH / 2.0;

    // The menu: two rows of four. It sits under PLAY; on the install page it stands on the
    // pills at the bottom, which leaves PLAY's place to the steps.
    const CGFloat menuGap = 9.0 * scale;
    const CGFloat menuH = (compact ? 35.0 : 38.0) * scale;
    const CGFloat menuW = MIN(112.0 * scale, (columnW - menuGap * 3.0) / 4.0);
    const CGFloat menuTop = _playButton.hidden ? pillY - 12.0 * scale - menuH * 2.0 - menuGap
                                               : CGRectGetMaxY(_playButton.frame) + 12.0 * scale;
    // settings, files, about, bug; then update, patches, saves, key.
    NSArray<UIButton*>* menu = @[_settingsButton, _filesButton, _aboutButton, _bugReportButton,
                                 _updateButton, _patchStoreButton, _saveButton, _keyButton];
    for (NSUInteger i = 0; i < menu.count; i++) {
        const NSUInteger col = i % 4, row = i / 4;
        menu[i].frame = CGRectMake(leftX + (menuW + menuGap) * col, menuTop + (menuH + menuGap) * row, menuW, menuH);
        menu[i].titleLabel.font = [UIFont systemFontOfSize:MAX(10.0, 12.0 * scale) weight:UIFontWeightSemibold];
        menu[i].titleLabel.adjustsFontSizeToFitWidth = YES;
        menu[i].titleLabel.minimumScaleFactor = 0.7;
        PESSymbolSize(menu[i], MAX(10.0, 12.5 * scale));
        menu[i].layer.cornerRadius = menuH / 2.0;
    }

    NSUserDefaults* places = NSUserDefaults.standardUserDefaults;
    const CGFloat chatD = 46.0 * scale;
    const CGPoint chatHome = CGPointMake(w - edgeRight - chatD / 2.0, h - edgeBottom - chatD / 2.0);
    {
        const BOOL installPage = _playButton.hidden;
        const CGFloat d = installPage ? chatD : playH;
        // Beside PLAY; on the install page at the right end, clear of the steps.
        const CGFloat x = installPage ? leftX + menuW * 4.0 + menuGap * 3.0 - d * 2.0 - 10.0 * scale
                                      : CGRectGetMaxX(_playButton.frame) + 10.0 * scale;
        const CGFloat y = installPage ? CGRectGetMinY(mem.frame) : playY;
        _musicButton.frame = CGRectMake(x, y, d, d);
        _musicButton.layer.cornerRadius = d / 2.0;
        PESSymbolSize(_musicButton, 18.0 * scale);
        // The 💬 floats in the bottom right corner, or where the player last dropped it, kept
        // as fractions of the screen so it survives rotation.
        if (!_chatDragging) {
            _chatButton.bounds = CGRectMake(0, 0, chatD, chatD);
            _chatButton.center = [places objectForKey:@"chat_button_x"] && [places objectForKey:@"chat_button_y"]
                ? [self chatButtonClamp:CGPointMake([places doubleForKey:@"chat_button_x"] * w,
                                                    [places doubleForKey:@"chat_button_y"] * h) snap:NO]
                : chatHome;
        }
        _chatButton.layer.cornerRadius = chatD / 2.0;
        PESSymbolSize(_chatButton, 18.0 * scale);
        if (!_rankDragging) {
            _rankButton.bounds = CGRectMake(0, 0, d, d);
            _rankButton.center = [places objectForKey:@"rank_button_x"] && [places objectForKey:@"rank_button_y"]
                ? [self chatButtonClamp:CGPointMake([places doubleForKey:@"rank_button_x"] * w,
                                                    [places doubleForKey:@"rank_button_y"] * h) snap:NO]
                : CGPointMake(CGRectGetMaxX(_musicButton.frame) + 10.0 * scale + d / 2.0, CGRectGetMidY(_musicButton.frame));
        }
        _rankButton.layer.cornerRadius = d / 2.0;
        PESSymbolSize(_rankButton, 18.0 * scale);
        _rankButton.hidden = [places stringForKey:@"online_server"].length == 0;
        [self layoutChatBadge];
        [_launcher bringSubviewToFront:_rankButton];
        [_launcher bringSubviewToFront:_chatButton];
    }
    {
        // The language pill, left of the 💬 or in its corner when the 💬 was dragged away.
        _langButton.titleLabel.font = [UIFont systemFontOfSize:MAX(9.0, 11.0 * scale) weight:UIFontWeightSemibold];
        PESSymbolSize(_langButton, MAX(9.0, 11.5 * scale));
        const CGFloat langH = 30.0 * scale, langW = 100.0 * scale;
        CGRect lang = CGRectMake(w - edgeRight - langW, chatHome.y - langH / 2.0, langW, langH);
        const CGRect chat = CGRectMake(_chatButton.center.x - chatD / 2.0, _chatButton.center.y - chatD / 2.0, chatD, chatD);
        if (CGRectIntersectsRect(lang, CGRectInset(chat, -4.0, -4.0))) lang.origin.x = CGRectGetMinX(chat) - langW - 10.0 * scale;
        _langButton.frame = lang;
        _langButton.layer.cornerRadius = langH / 2.0;
    }

    // ---- the card on the right
    const CGFloat panelTop = edgeTop + 16.0 * scale;
    const CGFloat panelH = MIN(400.0 * scale, MAX(150.0 * scale, chatHome.y - chatD / 2.0 - 9.0 * scale - panelTop));
    _downloadPanel.frame = CGRectMake(w - edgeRight - panelW, panelTop, panelW, panelH);
    _downloadPanel.layer.cornerRadius = 25.0 * scale;

    const BOOL installed = !_playButton.hidden;
    const BOOL busy = [self transferBusy];
    const CGFloat pad = (compact ? 13.0 : 17.0) * scale;
    const CGFloat innerW = MAX(1.0, panelW - pad * 2.0);
    UILabel* heading = (UILabel*)[_downloadPanel viewWithTag:1710];
    heading.text = installed ? PESTr(@"สถานะเกม") : PESTr(@"เลือกวิธีใส่เกม");
    heading.font = [UIFont systemFontOfSize:MAX(12.0, 17.5 * scale) weight:UIFontWeightBold];
    heading.frame = CGRectMake(pad, 11.0 * scale, innerW, 25.0 * scale);
    // Under the heading: how it stands. The install page has a line of explanation first.
    CGFloat y = CGRectGetMaxY(heading.frame);
    _downloadInfo.hidden = installed;
    _downloadInfo.text = PESTr(@"ISO ไฟล์เดียว หรือไฟล์ที่หั่นเป็นหลายส่วน (เช่น Game18-1…5)");
    _downloadInfo.font = [UIFont systemFontOfSize:MAX(8.0, 10.5 * scale) weight:UIFontWeightMedium];
    _downloadInfo.frame = CGRectMake(pad, y, innerW, 28.0 * scale);
    if (!installed) y = CGRectGetMaxY(_downloadInfo.frame);
    _status.font = [UIFont systemFontOfSize:MAX(8.5, 11.5 * scale) weight:UIFontWeightMedium];
    _status.numberOfLines = 1;
    _status.frame = CGRectMake(pad, y, innerW, 19.0 * scale);
    const CGFloat actionY = CGRectGetMaxY(_status.frame) + (installed ? 5.0 : 6.0) * scale;

    // While something downloads or installs, the bottom of the card shows it.
    const CGFloat controlH = 30.0 * scale, controlGap = 7.0 * scale;
    const CGFloat controlsY = panelH - controlH - 13.0 * scale;
    const CGFloat controlW = (innerW - controlGap * 2.0) / 3.0;
    NSArray<UIButton*>* controls = @[_pauseButton, _resumeButton, _cancelButton];
    for (NSUInteger i = 0; i < controls.count; i++) {
        controls[i].frame = CGRectMake(pad + (controlW + controlGap) * i, controlsY, controlW, controlH);
        controls[i].titleLabel.font = [UIFont systemFontOfSize:MAX(9.0, 11.5 * scale) weight:UIFontWeightSemibold];
        controls[i].titleLabel.adjustsFontSizeToFitWidth = YES;
        controls[i].titleLabel.minimumScaleFactor = 0.7;
        PESSymbolSize(controls[i], MAX(8.0, 10.0 * scale));
        controls[i].layer.cornerRadius = controlH / 2.0;
    }
    _downloadStatus.font = [UIFont monospacedDigitSystemFontOfSize:MAX(8.5, 11.0 * scale) weight:UIFontWeightSemibold];
    _downloadStatus.frame = CGRectMake(pad, controlsY - 34.0 * scale, innerW, 17.0 * scale);
    // A thicker bar than UIProgressView's hairline: its height is fixed, so
    // it is laid out plain and then stretched about its centre.
    _downloadProgress.transform = CGAffineTransformIdentity;
    _downloadProgress.frame = CGRectMake(pad, controlsY - 12.0 * scale, innerW, 4.0 * scale);
    _downloadProgress.transform = CGAffineTransformMakeScale(1.0, 1.6);
    _downloadProgress.layer.cornerRadius = 2.0 * scale;
    _downloadProgress.clipsToBounds = YES;
    [self refreshTransferControls];

    PESStatusList* statusRows = (PESStatusList*)[_downloadPanel viewWithTag:1720];
    statusRows.frame = CGRectMake(pad, actionY, innerW, MAX(1.0, (busy ? controlsY - 38.0 * scale : panelH - 8.0 * scale) - actionY));
    statusRows.hidden = !installed;
    [self refreshStatusRows:statusRows scale:scale];

    // Not installed: the card is the install page and the left column shows the steps.
    {
        UILabel* orLabel = (UILabel*)[_downloadPanel viewWithTag:1721];
        UILabel* linkHint = (UILabel*)[_downloadPanel viewWithTag:1722];
        for (UIView* v in @[_pickISOButton, orLabel, _linkField, _linkGoButton, linkHint, _airdropButton])
        {
            v.hidden = installed;
            if ([v isKindOfClass:UIControl.class]) ((UIControl*)v).enabled = !busy;
            v.alpha = busy ? 0.45 : 1.0;
        }
        if (busy) linkHint.hidden = _airdropButton.hidden = YES;   // the download's bar is there
        const CGFloat rowH = (compact ? 34.0 : 38.0) * scale;
        y = actionY;
        _pickISOButton.frame = CGRectMake(pad, y, innerW, rowH + 4.0 * scale);
        _pickISOButton.titleLabel.font = [UIFont systemFontOfSize:MAX(12.0, 14.5 * scale) weight:UIFontWeightBold];
        PESSymbolSize(_pickISOButton, MAX(11.0, 13.5 * scale));
        _pickISOButton.layer.cornerRadius = _pickISOButton.frame.size.height / 2.0;
        y = CGRectGetMaxY(_pickISOButton.frame) + 7.0 * scale;
        orLabel.font = [UIFont systemFontOfSize:MAX(9.0, 11.0 * scale) weight:UIFontWeightSemibold];
        orLabel.frame = CGRectMake(pad, y, innerW, 15.0 * scale);
        y = CGRectGetMaxY(orLabel.frame) + 5.0 * scale;
        const CGFloat goW = 84.0 * scale;
        _linkField.frame = CGRectMake(pad, y, innerW - goW - 7.0 * scale, rowH);
        _linkField.font = [UIFont systemFontOfSize:MAX(10.0, 12.0 * scale)];
        _linkField.layer.cornerRadius = rowH / 2.0;
        _linkGoButton.frame = CGRectMake(pad + innerW - goW, y, goW, rowH);
        _linkGoButton.titleLabel.font = [UIFont systemFontOfSize:MAX(10.0, 13.0 * scale) weight:UIFontWeightBold];
        _linkGoButton.layer.cornerRadius = rowH / 2.0;
        y = CGRectGetMaxY(_linkField.frame) + 4.0 * scale;
        linkHint.font = [UIFont systemFontOfSize:MAX(8.0, 10.0 * scale)];
        linkHint.frame = CGRectMake(pad, y, innerW, 14.0 * scale);
        y = CGRectGetMaxY(linkHint.frame) + 7.0 * scale;
        _airdropButton.frame = CGRectMake(pad, y, innerW, rowH - 4.0 * scale);
        _airdropButton.titleLabel.font = [UIFont systemFontOfSize:MAX(9.0, 11.0 * scale) weight:UIFontWeightSemibold];
        _airdropButton.titleLabel.adjustsFontSizeToFitWidth = YES;
        _airdropButton.titleLabel.minimumScaleFactor = 0.7;
        PESSymbolSize(_airdropButton, MAX(9.0, 11.0 * scale));
        _airdropButton.layer.cornerRadius = (rowH - 4.0 * scale) / 2.0;
    }
    UILabel* steps = (UILabel*)[_launcher viewWithTag:1730];
    steps.hidden = installed;
    if (!installed)
    {
        const CGFloat stepsTop = CGRectGetMaxY(mem.frame) + 8.0 * scale;
        steps.frame = CGRectMake(CGRectGetMinX(_playButton.frame), stepsTop, CGRectGetWidth(_playButton.frame) * 1.3,
                                 MAX(1.0, CGRectGetMinY(_settingsButton.frame) - stepsTop - 8.0 * scale));
        const BOOL found = !FindDiscImage().empty();
        const int active = g_installing.load() ? 3 : (found || g_importingDisc.load()) ? 2 : 1;
        NSArray<NSString*>* names = @[PESTr(@"ได้รับไฟล์เกม"), PESTr(@"ตรวจรุ่น default.xex"), PESTr(@"แตกไฟล์เกม"), PESTr(@"พร้อมเล่น")];
        NSMutableAttributedString* text = [NSMutableAttributedString new];
        NSMutableParagraphStyle* para = [NSMutableParagraphStyle new];
        para.paragraphSpacing = 5.0 * scale;
        UIFont* font = [UIFont systemFontOfSize:MAX(11.0, 13.5 * scale) weight:UIFontWeightSemibold];
        for (NSUInteger i = 0; i < names.count; i++)
        {
            const int n = int(i) + 1;
            const BOOL done = n < active, now = n == active;
            NSString* mark = done ? @"✓" : now ? @"●" : @"○";
            if (text.length) [text appendAttributedString:[[NSAttributedString alloc] initWithString:@"\n"]];
            [text appendAttributedString:[[NSAttributedString alloc]
                initWithString:[NSString stringWithFormat:@"%@  %d. %@", mark, n, names[i]]
                attributes:@{NSFontAttributeName: font,
                             NSForegroundColorAttributeName: (done || now) ? (done ? PESGood() : UIColor.whiteColor)
                                                                          : [UIColor colorWithWhite:1 alpha:0.45]}]];
        }
        [text addAttribute:NSParagraphStyleAttributeName value:para range:NSMakeRange(0, text.length)];
        if (![steps.attributedText isEqualToAttributedString:text]) steps.attributedText = text;
    }

    _chooseISO.frame = CGRectZero;
    _modsButton.frame = CGRectZero;
}

// A download, an install, or the pieces of a disc being copied: the card then shows its bar.
- (BOOL)transferBusy
{
    return g_installing.load() || g_importingDisc.load() || _downloadManager.isRunning || _downloadManager.isPaused ||
           (_transferSeen > 0 && CACurrentMediaTime() - _transferSeen < 3.0);
}

// Called at every tick of the launcher: does nothing until the answer changes.
- (void)refreshTransferControls
{
    const BOOL idle = ![self transferBusy];
    const BOOL changed = _pauseButton.hidden != idle;
    for (UIView* v in @[_pauseButton, _resumeButton, _cancelButton, _downloadProgress, _downloadStatus])
        if (v.hidden != idle) v.hidden = idle;
    if (changed) [self.view setNeedsLayout];
}

// One line per check, value at the right end: xex, CPKs, saves, picture, controller, key.
- (void)refreshStatusRows:(PESStatusList*)list scale:(CGFloat)scale
{
    if (!list || list.hidden) return;
    // Layout runs often (settings, rotation, polls): look at the files at most once a second.
    static CFAbsoluteTime last = 0;
    static CGFloat lastScale = 0;
    const CFAbsoluteTime t = CFAbsoluteTimeGetCurrent();
    if (t - last < 1.0 && scale == lastScale) return;
    last = t; lastScale = scale;
    NSFileManager* fm = NSFileManager.defaultManager;
    NSString* root = [NSString stringWithUTF8String:g_gameFolder.c_str()];
    NSUInteger cpk = 0; BOOL hasXex = NO;
    for (NSString* name in [fm contentsOfDirectoryAtPath:root error:nil] ?: @[]) {
        NSString* lower = name.lowercaseString;
        if ([lower hasSuffix:@".cpk"]) cpk++;
        if ([lower isEqualToString:@"default.xex"]) hasXex = YES;
    }
    NSString* docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    BOOL hasSaves = [[fm contentsOfDirectoryAtPath:[docs stringByAppendingPathComponent:@"saves"] error:nil] count] > 0;
    NSUserDefaults* d = NSUserDefaults.standardUserDefaults;
    NSString* res = [d stringForKey:@"resolution"] ?: @"native";
    NSString* resName = [res isEqualToString:@"sharp"] ? @"Sharp 720p+FSR" : [res isEqualToString:@"ss125"] ? @"SS 900p+FSR" : [res isEqualToString:@"fsr1080"] ? @"Sharp 1080p+FSR" : [res isEqualToString:@"fsr1350"] ? @"Ultra 1350p+FSR" : [res isEqualToString:@"performance"] ? PESTr(@"ประหยัด 540p") : @"Native 720p";
    NSString* rate = [d stringForKey:@"framerate"] ?: @"60";
    const BOOL pad = GCController.controllers.count > 0;
    const BOOL hasKey = PESHasValidKey(nil, nil);

    UIColor* good = PESGood();
    UIColor* plain = [UIColor colorWithWhite:0.96 alpha:1];
    UIColor* dim = [UIColor colorWithWhite:1 alpha:0.5];
    [list show:@[
        @[@"checkmark.seal", @"default.xex", hasXex ? PESPlain(PESTr(@"✓ พบแล้ว")) : PESTr(@"ยังไม่พบ"), hasXex ? good : dim],
        @[@"shippingbox", PESTr(@"ไฟล์ CPK"), cpk ? [NSString stringWithFormat:PESTr(@"%lu ไฟล์"), (unsigned long)cpk] : PESTr(@"ยังไม่พบ"), cpk ? good : dim],
        @[@"square.and.arrow.down", PESTr(@"เซฟเกม"), hasSaves ? PESTr(@"มีเซฟ") : PESTr(@"ยังไม่มี"), hasSaves ? good : dim],
        @[@"tv", PESTr(@"ความละเอียด"), [NSString stringWithFormat:@"%@ · %@ fps", resName, rate], plain],
        @[@"gamecontroller", PESTr(@"จอย"), pad ? PESTr(@"เชื่อมต่อแล้ว") : PESTr(@"ไม่ได้เชื่อมต่อ"), pad ? good : dim],
        @[@"key", PESTr(@"กุญแจ"), hasKey ? PESPlain(PESTr(@"✓ ใช้ได้")) : PESTr(@"ยังไม่มี"), hasKey ? good : dim],
    ] scale:scale];
}

- (void)downloadOwnLink
{
    [_linkField resignFirstResponder];
    NSString* text = [_linkField.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSURL* url = text.length ? [NSURL URLWithString:text] : nil;
    if (!url || ![url.scheme.lowercaseString isEqualToString:@"https"]) {
        _status.text = PESTr(@"ใส่ลิงก์ที่ขึ้นต้นด้วย https:// ของไฟล์สำรองของคุณ");
        _status.hidden = NO;
        return;
    }
    [NSUserDefaults.standardUserDefaults setObject:text forKey:@"own_game_link"];
    [self openDownloadPopup:url];
}

- (BOOL)textFieldShouldReturn:(UITextField*)textField
{
    if (textField == _linkField) [self downloadOwnLink];
    return NO;
}

- (void)showTransferHelp
{
    UIAlertController* alert = [UIAlertController alertControllerWithTitle:PESTr(@"โอนไฟล์เกมจากคอม")
        message:PESTr(@"Mac: เปิด Finder เลือก iPhone → แท็บ Files → ลากไฟล์ ISO (หรือ Game18-1…5 ทุกส่วน) ไปวางในโฟลเดอร์ PES2018\n\n"
                @"AirDrop: ส่งไฟล์มาที่ iPhone แล้วเลือกบันทึกลง Files → On My iPhone → PES2018\n\n"
                @"Windows: ใช้แอป Apple Devices / iTunes → File Sharing → PES2018\n\n"
                @"เสร็จแล้วเปิดแอปใหม่ แอปจะเจอไฟล์และติดตั้งให้เอง")
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:PESTr(@"เข้าใจแล้ว") style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

// 🌐: choose Thai or English. Most launcher text is set when it is built, so the
// change shows in full after the app reopens; it offers to close the app now
// unless a download or an install would be cut off.
- (void)languageTapped
{
    UIAlertController* sheet = [UIAlertController alertControllerWithTitle:@"ภาษา / Language" message:nil
                                                            preferredStyle:UIAlertControllerStyleActionSheet];
    sheet.popoverPresentationController.sourceView = _langButton;
    sheet.popoverPresentationController.sourceRect = _langButton.bounds;
    for (NSArray* choice in @[ @[ @"🇹🇭 ภาษาไทย", @"th" ], @[ @"🇬🇧 English", @"en" ] ]) {
        NSString* code = choice[1];
        [sheet addAction:[UIAlertAction actionWithTitle:choice[0] style:UIAlertActionStyleDefault handler:^(UIAlertAction* a) {
            if ([code isEqualToString:PESEnglish() ? @"en" : @"th"]) return;
            [NSUserDefaults.standardUserDefaults setObject:code forKey:@"app_language"];
            [NSUserDefaults.standardUserDefaults synchronize];
            [self->_langButton setTitle:PESEnglish() ? @"English" : @"ภาษาไทย" forState:UIControlStateNormal];
            const bool busy = g_installing.load() || self->_downloadManager.isRunning;
            UIAlertController* done = [UIAlertController alertControllerWithTitle:PESTr(@"เปลี่ยนภาษาแล้ว")
                message:busy ? PESTr(@"บางหน้าจะเปลี่ยนภาษาหลังเปิดแอพใหม่")
                             : PESTr(@"ปิดแอพแล้วเปิดใหม่เพื่อเปลี่ยนภาษาทุกหน้า")
                preferredStyle:UIAlertControllerStyleAlert];
            if (!busy)
                [done addAction:[UIAlertAction actionWithTitle:PESTr(@"ปิดแอพตอนนี้") style:UIAlertActionStyleDestructive
                                                       handler:^(UIAlertAction* b) { exit(0); }]];
            [done addAction:[UIAlertAction actionWithTitle:PESTr(@"ภายหลัง") style:UIAlertActionStyleCancel handler:nil]];
            [self presentViewController:done animated:YES completion:nil];
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:PESTr(@"ยกเลิก") style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:sheet animated:YES completion:nil];
}

// The launcher's own buttons: a sheet of glass that gives a little under the finger.
- (void)styleGlassButton:(UIButton*)button
{
    [button setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    button.adjustsImageWhenHighlighted = NO;
    PESGlass(button, nil);
    [button addTarget:self action:@selector(launcherButtonDown:) forControlEvents:UIControlEventTouchDown];
    [button addTarget:self action:@selector(launcherButtonUp:)
     forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];
}

- (void)stylePlayButton:(UIButton*)button
{
    [self styleGlassButton:button];
    [button setTitleColor:PESInk() forState:UIControlStateNormal];
    PESGlass(button, [PESLime() colorWithAlphaComponent:0.92]);
}

// On the card, which is glass itself: a plain light fill, as glass does not go on glass.
- (void)stylePanelButton:(UIButton*)button
{
    [button setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    button.backgroundColor = [UIColor colorWithWhite:1 alpha:0.12];
    button.adjustsImageWhenHighlighted = NO;
}

- (void)launcherButtonDown:(UIButton*)button
{
    [UIView animateWithDuration:0.09 delay:0 options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction animations:^{
        button.transform = CGAffineTransformMakeScale(0.96, 0.96);
    } completion:nil];
}

- (void)launcherButtonUp:(UIButton*)button
{
    [UIView animateWithDuration:0.22 delay:0 usingSpringWithDamping:0.52 initialSpringVelocity:0.7 options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction animations:^{
        button.transform = CGAffineTransformIdentity;
    } completion:^(BOOL) {
        // A layout while it was pressed measured it small.
        [self.view setNeedsLayout];
    }];
}

// A 4 GB phone without the increased-memory-limit entitlement is given only
// ~57% of its RAM; with it (or on a bigger phone), noticeably more. We judge
// "unlocked / enough" from the share of RAM iOS actually allows this app --
// which is also what decides whether it survives the match-end memory spike --
// so there is no need to read the signed entitlement (which would pull in the
// Security framework and force a cold rebuild).
- (BOOL)memoryIsUnlocked
{
    const uint32_t allowedMB = android::perf::AvailableMemoryMB();
    const uint32_t totalMB = android::perf::TotalMemoryMB();
    if (allowedMB >= 3500) return YES;                       // plenty on its own
    return totalMB > 0 && allowedMB * 100u >= totalMB * 68u; // >=68% of RAM = entitlement granted
}

// Crash reports from build 98 were all 4 GB phones signed without the
// increased-memory-limit entitlement, ending at ~2.3 GB. Say so at launch,
// until the player turns the reminder off.
- (void)warnIfMemoryLocked
{
    if (g_started.load() || self.presentedViewController || [self memoryIsUnlocked]) return;
    NSUserDefaults* d = NSUserDefaults.standardUserDefaults;
    if ([d boolForKey:@"mem_warn_off"]) return;
    const uint32_t allowedMB = android::perf::AvailableMemoryMB();
    const uint32_t totalMB = android::perf::TotalMemoryMB();
    NSString* body = [NSString stringWithFormat:
        PESTr(@"แอพได้ใช้แรมแค่ %u จาก %u MB จึงอาจเด้งระหว่างเตะหรือตอนแก้ไขนักเตะ\n\n"
         "แก้ได้โดยเซ็นแอพใหม่แบบเปิดตัวเลือกเพิ่มหน่วยความจำ (increased memory limit) "
         "เช่น AltStore Classic 2.2+ หรือ ESign แล้วป้ายมุมจอจะขึ้นว่า \"เพิ่มแรมแล้ว\"\n\n"
         "ระหว่างนี้แอพจะใช้ภาพแบบเบาที่สุดให้อัตโนมัติ เพื่อลดการเด้ง"),
        allowedMB, totalMB];
    UIAlertController* a = [UIAlertController alertControllerWithTitle:PESTr(@"⚠ ยังไม่ได้เพิ่มแรม")
        message:body preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:PESTr(@"ไม่ต้องเตือนอีก") style:UIAlertActionStyleDefault
                                        handler:^(UIAlertAction*) { [d setBool:YES forKey:@"mem_warn_off"]; }]];
    [a addAction:[UIAlertAction actionWithTitle:PESTr(@"ตกลง") style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}

- (void)refreshMemoryBadge:(UIButton*)mem
{
    if (!mem) mem = (UIButton*)[_launcher viewWithTag:1705];
    if (!mem) return;
    const uint32_t allowedMB = android::perf::AvailableMemoryMB();
    const uint32_t totalMB = android::perf::TotalMemoryMB();
    const BOOL ok = [self memoryIsUnlocked];
    UIColor* colour = ok ? PESGood() : [UIColor colorWithRed:1.0 green:0.76 blue:0.36 alpha:1];
    [mem setTitle:PESPlain(ok ? [NSString stringWithFormat:PESTr(@"🔓 เพิ่มแรมแล้ว · %u MB"), allowedMB]
                              : [NSString stringWithFormat:PESTr(@"🔒 ยังไม่เพิ่มแรม (เสี่ยงเด้ง) · %u/%u MB · แตะ"), allowedMB, totalMB])
         forState:UIControlStateNormal];
    [mem setTitleColor:colour forState:UIControlStateNormal];
    PESSymbol(mem, ok ? @"lock.open" : @"lock", colour);
}

- (void)showMemoryInfo
{
    if (!self.isViewLoaded || !self.view.window || self.presentedViewController) return;
    const uint32_t allowedMB = android::perf::AvailableMemoryMB();
    const uint32_t totalMB = android::perf::TotalMemoryMB();
    const BOOL ok = [self memoryIsUnlocked];
    NSString* head = ok ? PESTr(@"✓ หน่วยความจำพร้อมใช้งาน")
                        : PESTr(@"⚠ แอพได้หน่วยความจำน้อยกว่าที่ควร");
    NSString* body = [NSString stringWithFormat:
        PESTr(@"%@\n\nเครื่องนี้: แรม %u MB · แอพใช้ได้ %u MB\n\n"
         "ถ้าได้น้อยและเครื่องแรมน้อย (4GB) อาจเด้งตอนจบเกม แก้โดยเซ็น/ติดตั้งใหม่ด้วย "
         "AltStore Classic 2.2+ หรือ ESign ที่เปิดตัวเลือก entitlement เพิ่มหน่วยความจำ "
         "(increased memory limit) แล้วแรมที่แอพใช้ได้จะเพิ่มขึ้น"),
        head, totalMB, allowedMB];
    UIAlertController* a = [UIAlertController alertControllerWithTitle:PESTr(@"สถานะหน่วยความจำ")
        message:body preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:PESTr(@"ตกลง") style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}

- (void)styleLauncherButton:(UIButton*)button primary:(BOOL)primary
{
    [self stylePanelButton:button];
    if (primary) button.backgroundColor = [PESLime() colorWithAlphaComponent:0.25];
}

// --- Launcher background music ----------------------------------------------
// The first song in Documents/Music (PES2017/Music in Files: mp3, m4a, aac,
// wav), looped quietly while the launcher is up; it fades out when the game
// starts. Without one, the song the build ships (launcher-music.mp3). The button
// beside PLAY plays and stops it and is remembered in launcher_music.
- (void)refreshMusicButton
{
    const BOOL playing = _launcherMusic.playing;
    PESSymbol(_musicButton, playing ? @"pause.fill" : @"music.note", PESLime());
    _musicButton.accessibilityLabel = PESPlain(playing ? PESTr(@"⏸  หยุดเพลง") : PESTr(@"🎵  เล่นเพลง"));
}

- (void)musicTapped
{
    if (g_started.load()) return;   // the game is coming up: its own sound takes over
    const BOOL play = !_launcherMusic.playing;
    [NSUserDefaults.standardUserDefaults setBool:play forKey:@"launcher_music"];
    if (play) [self startLauncherMusic]; else [self stopLauncherMusic];
}

// A few small, slow, half-transparent flakes. Under every label and button, and
// never in the way of a touch; gone for good once the game is on screen.
- (void)addSnow
{
    if (UIAccessibilityIsReduceMotionEnabled()) return;
    UIGraphicsImageRenderer* renderer = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(16, 16)];
    UIImage* flake = [renderer imageWithActions:^(UIGraphicsImageRendererContext* context) {
        NSArray* colors = @[(id)[UIColor colorWithWhite:1 alpha:1].CGColor, (id)[UIColor colorWithWhite:1 alpha:0].CGColor];
        const CGFloat stops[] = {0.25, 1.0};
        CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
        CGGradientRef gradient = CGGradientCreateWithColors(space, (__bridge CFArrayRef)colors, stops);
        CGContextDrawRadialGradient(context.CGContext, gradient, CGPointMake(8, 8), 0, CGPointMake(8, 8), 8,
                                    kCGGradientDrawsBeforeStartLocation);
        CGGradientRelease(gradient);
        CGColorSpaceRelease(space);
    }];
    // size (of 16 pt), fall in pt/s, flakes per second, opacity: far, middle, near
    const CGFloat kinds[3][4] = {{0.16, 20, 1.6, 0.40}, {0.26, 28, 1.1, 0.55}, {0.40, 38, 0.5, 0.65}};
    NSMutableArray<CAEmitterCell*>* cells = [NSMutableArray array];
    for (const auto& k : kinds) {
        CAEmitterCell* cell = [CAEmitterCell emitterCell];
        cell.contents = (id)flake.CGImage;
        cell.contentsScale = flake.scale;
        cell.scale = k[0];
        cell.scaleRange = k[0] * 0.3;
        cell.velocity = k[1];
        cell.velocityRange = k[1] * 0.25;
        cell.birthRate = float(k[2]);
        cell.lifetime = float(520.0 / k[1]);   // long enough to cross a phone's height
        cell.emissionLongitude = M_PI;         // from a line emitter: downwards
        cell.emissionRange = 0.35;
        cell.color = [UIColor colorWithWhite:1 alpha:k[3]].CGColor;
        [cells addObject:cell];
    }
    CAEmitterLayer* flakes = [CAEmitterLayer layer];
    flakes.emitterShape = kCAEmitterLayerLine;
    flakes.emitterCells = cells;
    _snow = [[UIView alloc] initWithFrame:_launcher.bounds];
    _snow.userInteractionEnabled = NO;
    _snow.clipsToBounds = YES;
    [_snow.layer addSublayer:flakes];
    [_launcher addSubview:_snow];
}

- (NSURL*)launcherSongURL
{
    NSURL* docs = [NSFileManager.defaultManager URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].firstObject;
    NSURL* folder = [docs URLByAppendingPathComponent:@"Music" isDirectory:YES];
    [NSFileManager.defaultManager createDirectoryAtURL:folder withIntermediateDirectories:YES attributes:nil error:nil];
    NSURL* readme = [folder URLByAppendingPathComponent:@"README.txt"];
    if (![NSFileManager.defaultManager fileExistsAtPath:readme.path])
        [PESTr(@"ใส่ไฟล์เพลง (.mp3 .m4a .aac .wav) ในโฟลเดอร์นี้ เพื่อเล่นเป็นเพลงพื้นหลังหน้าเมนู (เล่นเพลงแรกตามชื่อไฟล์)\n"
          "Put a song (.mp3 .m4a .aac .wav) here to play it behind the launcher (the first by name).\n")
            writeToURL:readme atomically:YES encoding:NSUTF8StringEncoding error:nil];
    NSArray<NSURL*>* items = [NSFileManager.defaultManager contentsOfDirectoryAtURL:folder
        includingPropertiesForKeys:nil options:NSDirectoryEnumerationSkipsHiddenFiles error:nil];
    NSArray<NSURL*>* sorted = [items sortedArrayUsingComparator:^NSComparisonResult(NSURL* a, NSURL* b) {
        return [a.lastPathComponent localizedStandardCompare:b.lastPathComponent];
    }];
    for (NSURL* url in sorted)
    {
        NSString* ext = url.pathExtension.lowercaseString;
        if ([@[@"mp3", @"m4a", @"aac", @"wav", @"caf", @"aiff"] containsObject:ext]) return url;
    }
    // No song of the player's own: the one the build ships (CI copies it in from
    // the private build repo; a build without it plays nothing).
    return [NSBundle.mainBundle URLForResource:@"launcher-music" withExtension:@"mp3"];
}

- (void)startLauncherMusic
{
    if (g_started.load() || _launcherMusic.playing) return;
    NSUserDefaults* d = NSUserDefaults.standardUserDefaults;
    if ([d objectForKey:@"launcher_music"] && ![d boolForKey:@"launcher_music"]) return;
    NSURL* song = [self launcherSongURL];
    if (!song) return;
    // Ambient: mixes with other apps and follows the silent switch.
    [[AVAudioSession sharedInstance] setCategory:AVAudioSessionCategoryAmbient error:nil];
    [[AVAudioSession sharedInstance] setActive:YES error:nil];
    NSError* error = nil;
    if (_launcherMusic) _launcherMusicAt = _launcherMusic.currentTime;   // paused by a call or another app
    _launcherMusic = [[AVAudioPlayer alloc] initWithContentsOfURL:song error:&error];
    if (!_launcherMusic) { LOGW("ios: launcher music %s: %s", song.lastPathComponent.UTF8String, error.localizedDescription.UTF8String ?: "?"); return; }
    _launcherMusic.numberOfLoops = -1;
    _launcherMusic.volume = 0.0f;
    if (_launcherMusicAt > 0 && _launcherMusicAt < _launcherMusic.duration) _launcherMusic.currentTime = _launcherMusicAt;
    [_launcherMusic play];
    // The shipped song is mastered about 5 dB quieter than most.
    [_launcherMusic setVolume:[song.path hasPrefix:NSBundle.mainBundle.bundlePath] ? 0.8f : 0.5f fadeDuration:1.5];
    [self refreshMusicButton];
    LOGI("ios: launcher music %s", song.lastPathComponent.UTF8String);
}

- (void)stopLauncherMusic
{
    AVAudioPlayer* player = _launcherMusic;
    if (player) _launcherMusicAt = player.currentTime;
    _launcherMusic = nil;
    [self refreshMusicButton];
    if (!player.playing) return;
    [player setVolume:0.0f fadeDuration:0.6];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, int64_t(0.65 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [player stop];
    });
}

- (void)launcherMusicSettingChanged
{
    dispatch_async(dispatch_get_main_queue(), ^{
        NSUserDefaults* d = NSUserDefaults.standardUserDefaults;
        const BOOL on = ![d objectForKey:@"launcher_music"] || [d boolForKey:@"launcher_music"];
        if (!on) [self stopLauncherMusic];
        else if (!g_started.load()) [self startLauncherMusic];
    });
}

- (void)playGame
{
    if (g_installing.load() || g_started.load()) return;
    if (g_repairingPatches.load())
    {
        // Patch archives are still being unpacked; starting now would read a
        // container as a .cpk and hang. Remember the intent and start when done.
        _playRequested = true;
        _wasRepairing = true;
        std::lock_guard lock(g_repairLock);
        _status.hidden = NO;
        _status.text = [NSString stringWithUTF8String:(g_repairText + " · กรุณารอสักครู่").c_str()];
        [_downloadPanel bringSubviewToFront:_status];
        return;
    }
    NSString* why = nil, * expires = nil;
    if (!PESHasValidKeyAt(nil, &why, nil, &expires)) { [self askForKey:why]; return; }
    if (![expires isEqualToString:@"never"] && !_keyTimeChecked) {
        // A key with an expiry date is judged by the network's time, not the phone's.
        _status.text = PESTr(@"🔑 กำลังตรวจวันหมดอายุของกุญแจกับอินเทอร์เน็ต…");
        _status.hidden = NO;
        PESNetworkTime(^(NSDate* now) {
            NSString* reason = nil;
            if (!now) {
                self->_status.text = PESTr(@"ต่ออินเทอร์เน็ตก่อนเล่นครับ (กุญแจที่มีวันหมดอายุต้องตรวจเวลาจากเน็ตทุกครั้งที่เปิดเกม)");
            } else if (!PESHasValidKeyAt(nil, &reason, now, nil)) {
                [self askForKey:reason];
            } else {
                self->_keyTimeChecked = true;
                [self playGame];
            }
        });
        return;
    }
    if (!_keyOnlineChecked) {
        // The owner's server says whether this key is still allowed here (revoked, or
        // used on too many devices). Offline, a key checked in the last 7 days still plays.
        NSString* keyId = nil, * holder = nil;
        PESValidKeyId(&keyId, &holder);
        NSUserDefaults* ud = NSUserDefaults.standardUserDefaults;
        NSString* server = _statsURL.length ? _statsURL : [ud stringForKey:@"stats_url"];
        NSString* okKey = [@"key_online_ok_" stringByAppendingString:keyId ?: @""];
        void (^go)(void) = ^{ self->_keyOnlineChecked = true; [self playGame]; };
        void (^offline)(void) = ^{
            NSDate* last = [ud objectForKey:okKey];
            if ([last isKindOfClass:NSDate.class] && -[last timeIntervalSinceNow] < 7 * 86400) go();
            else {
                self->_status.text = PESTr(@"ต่ออินเทอร์เน็ตก่อนเล่นครับ (ต้องตรวจกุญแจกับเซิร์ฟเวอร์อย่างน้อยทุก 7 วัน)");
                self->_status.hidden = NO;
            }
        };
        if (!keyId || server.length == 0) { offline(); return; }
        _status.text = PESTr(@"🔑 กำลังตรวจกุญแจกับเซิร์ฟเวอร์…");
        _status.hidden = NO;
        PESOnlineKeyCheck(server, keyId, holder, ^(int result, NSString* reason) {
            if (result == 1 || result == 2) {
                if (result == 1) [ud setObject:[NSDate date] forKey:okKey];
                go();
            } else if (result == 0) {
                [ud removeObjectForKey:okKey];
                [self askForKey:reason];
            } else offline();
        });
        return;
    }
    _keyOnlineChecked = false;
    _keyTimeChecked = false;
    _playRequested = true;
    ApplyUserSettings(); // Apply the latest launcher choices before the renderer starts.
    [self startWhenFilesAreThere];
}

// --- Patch store: download a patch and install it through the normal import
// path (install::ImportPatches on the Inbox, then RepairModPackages to unpack
// any CON-wrapped archives). Reuses PESDownloadManager. Entries are the patches
// confirmed to load on device; the 2019/2020 pack is held back until its loader
// hang is fixed. ---
// The patch, save and update lists live in the public repository's store/
// folder, so new entries need no new build. The last good copy of each list is
// kept, so the store still opens offline.
static NSString* const kStoreBase = @"https://raw.githubusercontent.com/jamesmith97/pes2018-ios/main/store/";

- (void)fetchStoreList:(NSString*)file then:(void (^)(NSArray<NSDictionary*>* list))done
{
    NSString* cacheKey = [@"store_cache_" stringByAppendingString:file];
    NSURL* url = [NSURL URLWithString:[kStoreBase stringByAppendingString:file]];
    NSURLSessionConfiguration* cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    cfg.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
    cfg.timeoutIntervalForRequest = 10.0;
    [[[NSURLSession sessionWithConfiguration:cfg] dataTaskWithURL:url
        completionHandler:^(NSData* data, NSURLResponse* response, NSError* error) {
            NSArray* list = nil;
            const NSInteger status = [response isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse*)response).statusCode : 0;
            if (data && !error && status == 200) {
                id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
                if ([obj isKindOfClass:NSArray.class]) list = obj;
                else if ([obj isKindOfClass:NSDictionary.class] && [obj[@"items"] isKindOfClass:NSArray.class]) list = obj[@"items"];
            }
            NSMutableArray<NSDictionary*>* clean = [NSMutableArray array];
            for (id item in list ?: @[]) {
                if (![item isKindOfClass:NSDictionary.class]) continue;
                NSDictionary* d = item;
                const BOOL hasURL = [d[@"url"] isKindOfClass:NSString.class] && [d[@"url"] hasPrefix:@"https://"];
                const BOOL hasFiles = [d[@"files"] isKindOfClass:NSArray.class] && [d[@"files"] count] > 0;
                if ([d[@"id"] isKindOfClass:NSString.class] && [d[@"name"] isKindOfClass:NSString.class] && (hasURL || hasFiles))
                    [clean addObject:d];
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                NSUserDefaults* ud = NSUserDefaults.standardUserDefaults;
                if (list) [ud setObject:[NSJSONSerialization dataWithJSONObject:clean options:0 error:nil] forKey:cacheKey];
                NSArray* out = clean;
                if (!list) {
                    NSData* cached = [ud dataForKey:cacheKey];
                    id old = cached ? [NSJSONSerialization JSONObjectWithData:cached options:0 error:nil] : nil;
                    out = [old isKindOfClass:NSArray.class] ? old : @[];
                }
                done(out);
            });
        }] resume];
}

// How often each store file was downloaded, from GitHub's own release counters
// (public API, no token). An entry with several files counts its most
// downloaded one; the count is added to the entry's description.
- (void)annotateDownloads:(NSArray<NSDictionary*>*)list then:(void (^)(NSArray<NSDictionary*>* list))done
{
    NSURL* api = [NSURL URLWithString:@"https://api.github.com/repos/jamesmith97/pes2018-ios/releases?per_page=100"];
    NSURLSessionConfiguration* cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    cfg.timeoutIntervalForRequest = 6.0;
    [[[NSURLSession sessionWithConfiguration:cfg] dataTaskWithURL:api
        completionHandler:^(NSData* data, NSURLResponse* response, NSError* error) {
            NSMutableDictionary<NSString*, NSNumber*>* counts = [NSMutableDictionary dictionary];
            id releases = (data && !error) ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
            if ([releases isKindOfClass:NSArray.class])
                for (NSDictionary* r in releases) {
                    if (![r isKindOfClass:NSDictionary.class] || ![r[@"assets"] isKindOfClass:NSArray.class]) continue;
                    for (NSDictionary* a in r[@"assets"])
                        if ([a isKindOfClass:NSDictionary.class] && [a[@"browser_download_url"] isKindOfClass:NSString.class])
                            counts[a[@"browser_download_url"]] = a[@"download_count"];
                }
            NSMutableArray<NSDictionary*>* out = [NSMutableArray array];
            for (NSDictionary* d in list) {
                long n = -1;
                if ([d[@"url"] isKindOfClass:NSString.class] && counts[d[@"url"]]) n = [counts[d[@"url"]] longValue];
                if ([d[@"files"] isKindOfClass:NSArray.class])
                    for (NSDictionary* f in d[@"files"])
                        if ([f isKindOfClass:NSDictionary.class] && [f[@"url"] isKindOfClass:NSString.class] && counts[f[@"url"]])
                            n = MAX(n, [counts[f[@"url"]] longValue]);
                if (n < 0) { [out addObject:d]; continue; }
                NSMutableDictionary* m = [d mutableCopy];
                NSString* desc = [d[@"desc"] isKindOfClass:NSString.class] ? d[@"desc"] : @"";
                m[@"desc"] = [NSString stringWithFormat:PESTr(@"%@%@⬇ โหลดแล้ว %ld ครั้ง"), desc, desc.length ? @" · " : @"", n];
                [out addObject:m];
            }
            dispatch_async(dispatch_get_main_queue(), ^{ done(out); });
        }] resume];
}

- (NSArray<NSDictionary*>*)patchCatalog
{
    return _storePatches ?: @[];
}

// What is in Mods and what the player did to it, kept from one start to the next: a
// patch that is gone without having been deleted in the mod manager is named in the log
// and on the launcher, instead of the game just coming up without it.
static NSString* const kModsSeen = @"mods_seen";
static NSString* const kModsHistory = @"mods_history";
static std::mutex g_modsSeenLock;
static std::vector<std::string> g_modsGone;   // found at this start, for the launcher

static void PESModNote(NSString* what)   // g_modsSeenLock held
{
    NSUserDefaults* const settings = NSUserDefaults.standardUserDefaults;
    NSDateFormatter* when = [NSDateFormatter new];
    when.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    when.dateFormat = @"yyyy-MM-dd HH:mm";
    NSMutableArray* history = [[settings stringArrayForKey:kModsHistory] ?: @[] mutableCopy];
    [history addObject:[NSString stringWithFormat:@"%@ %@", [when stringFromDate:NSDate.date], what]];
    while (history.count > 20) [history removeObjectAtIndex:0];
    [settings setObject:history forKey:kModsHistory];
}

// The player did this in the mod manager. A deleted mod is not missed at the next start.
static void PESModChanged(NSString* name, const char* what)
{
    std::lock_guard lock(g_modsSeenLock);
    NSUserDefaults* const settings = NSUserDefaults.standardUserDefaults;
    if (!strcmp(what, "deleted")) {
        NSMutableArray* seen = [[settings stringArrayForKey:kModsSeen] ?: @[] mutableCopy];
        [seen removeObject:name];
        [settings setObject:seen forKey:kModsSeen];
    }
    PESModNote([NSString stringWithFormat:@"%s in the mod manager: %@", what, name]);
}

static void PESModsTakeStock(bool atStart)
{
    std::lock_guard lock(g_modsSeenLock);
    NSFileManager* const fm = NSFileManager.defaultManager;
    NSUserDefaults* const settings = NSUserDefaults.standardUserDefaults;
    NSString* const mods = [NSString stringWithUTF8String:g_modsFolder.c_str()];
    NSError* error = nil;
    NSArray<NSString*>* const on = [fm contentsOfDirectoryAtPath:mods error:&error];
    if (!on) { LOGW("mods: could not list Mods: %s", error.localizedDescription.UTF8String); return; }
    NSArray<NSString*>* const off = [fm contentsOfDirectoryAtPath:[mods stringByAppendingPathComponent:@".disabled"] error:nil] ?: @[];
    NSMutableSet<NSString*>* const now = [NSMutableSet set];
    int counts[2] = {};
    for (int k = 0; k < 2; k++)
        for (NSString* name in k ? off : on) {
            // The app's own: the joined list, its links and skip.txt.
            if ([name hasPrefix:@"."] || [name hasPrefix:@"TOP "] || [name isEqualToString:@"DpFileList.bin"] ||
                [name.pathExtension.lowercaseString isEqualToString:@"txt"]) continue;
            [now addObject:name];
            counts[k]++;
            if (k && atStart) LOGI("mods: switched off: %s", name.UTF8String);
        }
    for (NSString* name in [settings stringArrayForKey:kModsSeen] ?: @[]) {
        if ([now containsObject:name]) continue;
        LOGW("mods: %s was there before and is gone; the app did not delete it", name.UTF8String);
        PESModNote([NSString stringWithFormat:@"gone: %@", name]);
        if (atStart) g_modsGone.push_back(name.UTF8String);
    }
    [settings setObject:[now.allObjects sortedArrayUsingSelector:@selector(compare:)] forKey:kModsSeen];
    if (!atStart) return;
    LOGI("mods: %d on, %d off", counts[0], counts[1]);
    for (NSString* line in [settings stringArrayForKey:kModsHistory] ?: @[]) LOGI("mods: earlier: %s", line.UTF8String);
}

// Named on the launcher once, behind the other notices.
- (void)tellOfMissingMods:(int)tries
{
    if (g_repairingPatches.load()) {
        if (tries > 0) [self whenLauncherIsFree:2 tries:90 run:^{ [self tellOfMissingMods:tries - 1]; }];
        return;
    }
    std::vector<std::string> gone;
    { std::lock_guard lock(g_modsSeenLock); gone.swap(g_modsGone); }
    if (gone.empty()) return;
    NSMutableArray<NSString*>* names = [NSMutableArray array];
    for (size_t k = 0; k < gone.size() && k < 5; k++) [names addObject:[NSString stringWithUTF8String:gone[k].c_str()] ?: @""];
    if (gone.size() > 5) [names addObject:@"…"];
    [self patchAlert:PESTr(@"มีมอดหายไป")
             message:[NSString stringWithFormat:PESTr(@"ครั้งก่อนยังมีไฟล์นี้ แต่ตอนนี้ไม่พบแล้ว\n%@\n\nโหลดหรือนำเข้าใหม่ได้จากเมนูแพทช์"),
                      [names componentsJoinedByString:@"\n"]]];
}

- (void)patchAlert:(NSString*)title message:(NSString*)msg
{
    UIAlertController* a = [UIAlertController alertControllerWithTitle:title message:msg
        preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:PESTr(@"ตกลง") style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}

// --- Save files: pick an option file (EDIT00000000, a CON package, or a .zip
// holding one) in Files and install it into saves/ right away, through the same
// import the Inbox uses (install::ImportPatches files it by name or by package).
- (void)chooseSaves
{
    if (!self.isViewLoaded || !self.view.window || self.presentedViewController) return;
    if (g_started.load()) {
        [self patchAlert:PESTr(@"เกมกำลังเล่นอยู่") message:PESTr(@"ปิดเกมให้สนิทแล้วเปิดแอพใหม่ ก่อนติดตั้งไฟล์เซฟนะครับ")];
        return;
    }
    if (_downloadManager.isRunning || g_installing.load()) {
        [self patchAlert:PESTr(@"กำลังดาวน์โหลดอื่นอยู่") message:PESTr(@"รอให้ดาวน์โหลด/ติดตั้งที่ค้างอยู่เสร็จก่อนนะครับ")];
        return;
    }
    _pickingSaves = true;
    UIDocumentPickerViewController* picker = [[UIDocumentPickerViewController alloc]
        initWithDocumentTypes:@[@"public.data", @"public.item"] inMode:UIDocumentPickerModeImport];
    picker.delegate = self;
    picker.allowsMultipleSelection = YES;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)installPickedSaves:(NSArray<NSURL*>*)urls
{
    std::filesystem::path ext = std::filesystem::path(g_modsFolder).parent_path();
    // A scratch inbox of its own, so nothing else waiting in PatchInbox or Inbox
    // is swept in with the save.
    std::filesystem::path inbox = ext / "SaveInbox";
    std::filesystem::path savesP = ext / "saves";
    std::error_code ec;
    std::filesystem::create_directories(inbox, ec);
    std::filesystem::create_directories(savesP, ec);
    NSFileManager* fm = NSFileManager.defaultManager;
    NSUInteger copied = 0;
    for (NSURL* url in urls) {
        BOOL scoped = [url startAccessingSecurityScopedResource];
        NSString* dest = [NSString stringWithUTF8String:(inbox / url.lastPathComponent.UTF8String).c_str()];
        [fm removeItemAtPath:dest error:nil];
        NSError* err = nil;
        if ([fm copyItemAtURL:url toURL:[NSURL fileURLWithPath:dest] error:&err]) copied++;
        else LOGW("ios: could not copy save %s: %s", url.lastPathComponent.UTF8String,
                  err.localizedDescription.UTF8String);
        if (scoped) [url stopAccessingSecurityScopedResource];
    }
    if (!copied) { [self patchAlert:PESTr(@"ติดตั้งไม่สำเร็จ") message:PESTr(@"คัดลอกไฟล์ที่เลือกไม่ได้")]; return; }

    UIAlertController* inst = [UIAlertController alertControllerWithTitle:PESTr(@"กำลังติดตั้งไฟล์เซฟ…")
        message:nil preferredStyle:UIAlertControllerStyleAlert];
    [self presentViewController:inst animated:YES completion:nil];
    const std::string inboxS = inbox.string(), modsS = g_modsFolder, savesS = savesP.string();
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        std::string report;
        install::PatchFolders folders{ inboxS, modsS, savesS };
        const int imported = install::ImportPatches(folders, report);
        LOGI("saves: imported %d; report:\n%s", imported, report.c_str());
        // What went where, one line per save folder written.
        std::string saved, other;
        size_t at = 0;
        while (at < report.size()) {
            size_t end = report.find('\n', at);
            if (end == std::string::npos) end = report.size();
            const std::string line = report.substr(at, end - at);
            at = end + 1;
            const size_t s = line.find("saves/");
            if (s == std::string::npos || line.find(".bak") != std::string::npos) {
                if (const size_t m = line.find("mods/"); m != std::string::npos)
                    other += line.substr(m, line.find(' ', m) - m) + "\n";
                continue;
            }
            std::string where = line.substr(s);
            if (const size_t sp = where.find(' '); sp != std::string::npos) where.resize(sp);
            if (saved.find(where) == std::string::npos) saved += where + "\n";
        }
        NSString* savedN = [NSString stringWithUTF8String:saved.c_str()] ?: @"";
        NSString* otherN = [NSString stringWithUTF8String:other.c_str()] ?: @"";
        NSString* reportN = [NSString stringWithUTF8String:report.substr(0, 600).c_str()] ?: @"";
        dispatch_async(dispatch_get_main_queue(), ^{
            [inst dismissViewControllerAnimated:YES completion:^{
                if (savedN.length) {
                    NSString* msg = [NSString stringWithFormat:PESTr(@"%@\nเซฟเดิม (ถ้ามี) เก็บไว้เป็น .bak\nเปิดเกมได้เลย"), savedN];
                    if (otherN.length) msg = [msg stringByAppendingFormat:PESTr(@"\n\nไฟล์อื่นลง Mods:\n%@"), otherN];
                    if ([reportN containsString:@"cut short"])
                        msg = [msg stringByAppendingString:PESTr(@"\n\n⚠️ ไฟล์เซฟไม่ครบ (ขาดท้ายไฟล์) แอพเติมส่วนที่ขาดให้แล้ว ถ้าเกมบอกว่าเซฟเสีย ให้หาไฟล์ที่ครบมาใส่ใหม่")];
                    [self patchAlert:PESTr(@"ติดตั้งไฟล์เซฟแล้ว ✓") message:msg];
                } else if (imported > 0) {
                    [self patchAlert:PESTr(@"ไม่พบไฟล์เซฟ")
                        message:[NSString stringWithFormat:PESTr(@"ไฟล์ที่เลือกถูกลงใน Mods แทน:\n%@\nไฟล์เซฟต้องชื่อ EDIT00000000 หรือเป็นแพ็กเกจเซฟ Xbox 360"), otherN]];
                } else {
                    NSString* why = reportN.length ? reportN : PESTr(@"ดูรายละเอียดใน PES2018/SaveInbox/imported.txt");
                    if ([reportN containsString:@"cut short"])
                        why = [PESTr(@"ไฟล์ไม่ครบ (น่าจะโหลดหรือคัดลอกมาไม่สุด) ลองโหลดไฟล์ใหม่อีกครั้ง\n\n") stringByAppendingString:reportN];
                    [self patchAlert:PESTr(@"ติดตั้งไม่สำเร็จ") message:why];
                }
            }];
        });
    });
}

- (void)showPatchStore
{
    if (!self.isViewLoaded || !self.view.window || self.presentedViewController) return;
    if (_downloadManager.isRunning || g_installing.load()) {
        [self patchAlert:PESTr(@"กำลังดาวน์โหลดอื่นอยู่") message:PESTr(@"รอให้การดาวน์โหลด/ติดตั้งที่ค้างอยู่เสร็จก่อนนะครับ")];
        return;
    }
    [self fetchStoreList:@"patches.json" then:^(NSArray<NSDictionary*>* list) {
        [self annotateDownloads:list then:^(NSArray<NSDictionary*>* shown) {
            self->_storePatches = shown;
            [self presentPatchStore];
        }];
    }];
}

- (void)presentPatchStore
{
    if (!self.isViewLoaded || !self.view.window || self.presentedViewController) return;
    // Full-screen catalogue: long Thai patch names wrap instead of being cut off
    // by the narrow UIAlertController action sheet.
    UIViewController* page = [UIViewController new];
    page.modalPresentationStyle = UIModalPresentationOverFullScreen;
    page.modalTransitionStyle = UIModalTransitionStyleCrossDissolve;
    page.view.opaque = YES;
    PESGlassPage(page.view, _poster.image);
    UIStackView* root = [UIStackView new];
    root.axis = UILayoutConstraintAxisVertical; root.spacing = 12; root.translatesAutoresizingMaskIntoConstraints = NO;
    [page.view addSubview:root];
    [NSLayoutConstraint activateConstraints:@[
        [root.leadingAnchor constraintEqualToAnchor:page.view.safeAreaLayoutGuide.leadingAnchor constant:18],
        [root.trailingAnchor constraintEqualToAnchor:page.view.safeAreaLayoutGuide.trailingAnchor constant:-18],
        [root.topAnchor constraintEqualToAnchor:page.view.safeAreaLayoutGuide.topAnchor constant:18],
        [root.bottomAnchor constraintEqualToAnchor:page.view.safeAreaLayoutGuide.bottomAnchor constant:-14]
    ]];
    UILabel* title = [UILabel new]; title.text = PESTr(@"คลังดาวน์โหลดแพทช์");
    title.textColor = UIColor.whiteColor; title.font = [UIFont systemFontOfSize:25 weight:UIFontWeightBold];
    [root addArrangedSubview:title];
    UILabel* hint = [UILabel new]; hint.text = PESTr(@"เลือกแพทช์ที่ต้องการ ระบบจะดาวน์โหลดและติดตั้งให้อัตโนมัติ");
    hint.textColor = [UIColor colorWithWhite:0.78 alpha:1]; hint.font = [UIFont systemFontOfSize:14];
    hint.numberOfLines = 0; [root addArrangedSubview:hint];
    UIScrollView* scroll = [UIScrollView new]; scroll.alwaysBounceVertical = YES; scroll.translatesAutoresizingMaskIntoConstraints = NO;
    [root addArrangedSubview:scroll];
    UIStackView* rows = [UIStackView new]; rows.axis = UILayoutConstraintAxisVertical; rows.spacing = 10;
    rows.translatesAutoresizingMaskIntoConstraints = NO; [scroll addSubview:rows];
    [NSLayoutConstraint activateConstraints:@[
        [rows.leadingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.leadingAnchor],
        [rows.trailingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.trailingAnchor],
        [rows.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor],
        [rows.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor],
        [rows.widthAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.widthAnchor]
    ]];
    NSUserDefaults* ud = NSUserDefaults.standardUserDefaults;
    for (NSDictionary* patch in [self patchCatalog]) {
        NSString* key = [@"installed_patch_" stringByAppendingString:patch[@"id"]];
        BOOL installed = [ud boolForKey:key];
        NSString* prefix = installed ? PESTr(@"✓  ติดตั้งแล้ว · โหลดซ้ำได้") : PESTr(@"⬇  ดาวน์โหลดและติดตั้ง");
        NSString* text = [NSString stringWithFormat:@"%@\n%@\n%@", prefix, patch[@"name"], patch[@"desc"] ?: @""];
        UIButton* button = [UIButton buttonWithType:UIButtonTypeSystem];
        button.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
        button.titleLabel.numberOfLines = 0; button.titleLabel.lineBreakMode = NSLineBreakByWordWrapping;
        button.titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
        button.contentEdgeInsets = UIEdgeInsetsMake(14, 16, 14, 16);
        button.backgroundColor = PESCardBG();
        button.layer.cornerRadius = 18; button.layer.borderWidth = 1;
        button.layer.borderColor = PESCardBorder().CGColor;
        [button setTitle:text forState:UIControlStateNormal]; [button setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
        [button addAction:[UIAction actionWithHandler:^(__kindof UIAction* action) {
            [page dismissViewControllerAnimated:YES completion:^{ [self choosePatch:patch]; }];
        }] forControlEvents:UIControlEventTouchUpInside];
        [rows addArrangedSubview:button]; [button.heightAnchor constraintGreaterThanOrEqualToConstant:76].active = YES;
    }
    if ([self patchCatalog].count == 0) {
        UILabel* none = [UILabel new]; none.numberOfLines = 0;
        none.text = PESTr(@"ยังไม่มีแพทช์สำหรับ PES 2018 ในคลังตอนนี้\nระหว่างนี้ลงแพทช์เองได้ที่ ไฟล์เกม › นำเข้า MOD / PATCH");
        none.textColor = [UIColor colorWithWhite:0.78 alpha:1]; none.font = [UIFont systemFontOfSize:16 weight:UIFontWeightMedium];
        [rows addArrangedSubview:none];
    }
    UIButton* close = [UIButton buttonWithType:UIButtonTypeSystem];
    [close setTitle:PESTr(@"ปิด") forState:UIControlStateNormal]; [close setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    PESStyleClose(close);
    [close.heightAnchor constraintEqualToConstant:48].active = YES;
    [close addAction:[UIAction actionWithHandler:^(__kindof UIAction* action) {
        [page dismissViewControllerAnimated:YES completion:nil];
    }] forControlEvents:UIControlEventTouchUpInside];
    [root addArrangedSubview:close];
    [self presentViewController:page animated:YES completion:nil];
}

- (void)showSaveStore
{
    if (!self.isViewLoaded || !self.view.window || self.presentedViewController) return;
    [self fetchStoreList:@"saves.json" then:^(NSArray<NSDictionary*>* list) {
        [self annotateDownloads:list then:^(NSArray<NSDictionary*>* shown) {
            self->_storeSaves = shown;
            [self presentSaveStore];
        }];
    }];
}

- (void)presentSaveStore
{
    if (!self.isViewLoaded || !self.view.window || self.presentedViewController) return;
    if (g_started.load()) {
        [self patchAlert:PESTr(@"เกมกำลังเล่นอยู่") message:PESTr(@"ปิดเกมให้สนิทแล้วเปิดแอพใหม่ ก่อนติดตั้งไฟล์เซฟนะครับ")];
        return;
    }
    if (_downloadManager.isRunning || g_installing.load()) {
        [self patchAlert:PESTr(@"กำลังดาวน์โหลดอื่นอยู่") message:PESTr(@"รอให้ดาวน์โหลด/ติดตั้งที่ค้างอยู่เสร็จก่อนนะครับ")];
        return;
    }
    UIViewController* page = [UIViewController new];
    page.modalPresentationStyle = UIModalPresentationOverFullScreen;
    page.modalTransitionStyle = UIModalTransitionStyleCrossDissolve;
    page.view.opaque = YES;
    PESGlassPage(page.view, _poster.image);
    UIStackView* root = [UIStackView new]; root.axis = UILayoutConstraintAxisVertical; root.spacing = 12;
    root.translatesAutoresizingMaskIntoConstraints = NO; [page.view addSubview:root];
    [NSLayoutConstraint activateConstraints:@[
        [root.leadingAnchor constraintEqualToAnchor:page.view.safeAreaLayoutGuide.leadingAnchor constant:20],
        [root.trailingAnchor constraintEqualToAnchor:page.view.safeAreaLayoutGuide.trailingAnchor constant:-20],
        [root.centerYAnchor constraintEqualToAnchor:page.view.centerYAnchor]
    ]];
    UILabel* title = [UILabel new]; title.text = PESTr(@"ดาวน์โหลด / ติดตั้งไฟล์เซฟ");
    title.textColor = UIColor.whiteColor; title.font = [UIFont systemFontOfSize:24 weight:UIFontWeightBold];
    [root addArrangedSubview:title];
    UILabel* detail = [UILabel new]; detail.text = PESTr(@"ไฟล์เซฟ / Option File สำหรับ PES 2018 จะติดตั้งลงโฟลเดอร์ saves อัตโนมัติ");
    detail.textColor = [UIColor colorWithWhite:0.78 alpha:1]; detail.font = [UIFont systemFontOfSize:14];
    detail.numberOfLines = 0; [root addArrangedSubview:detail];
    for (NSDictionary* savePatch in _storeSaves ?: @[]) {
        UIButton* download = [UIButton buttonWithType:UIButtonTypeSystem];
        download.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
        download.contentEdgeInsets = UIEdgeInsetsMake(16, 16, 16, 16); download.titleLabel.numberOfLines = 0;
        download.titleLabel.font = [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];
        [download setTitle:[NSString stringWithFormat:@"⬇  %@\n%@", savePatch[@"name"],
            [savePatch[@"desc"] isKindOfClass:NSString.class] ? savePatch[@"desc"] : PESTr(@"ดาวน์โหลดแล้วติดตั้งให้อัตโนมัติ")] forState:UIControlStateNormal];
        [download setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
        download.backgroundColor = PESCardBG(); download.layer.cornerRadius = 18;
        download.layer.borderWidth = 1; download.layer.borderColor = PESCardBorder().CGColor;
        [download.heightAnchor constraintGreaterThanOrEqualToConstant:76].active = YES;
        // Keep the original save file name (e.g. EDIT00000000): ImportPatches derives
        // the save slot from it and installs a raw file as saves/<name>/data.bin.
        [download addAction:[UIAction actionWithHandler:^(__kindof UIAction* action) {
            [page dismissViewControllerAnimated:YES completion:^{ [self startPatchDownload:savePatch]; }];
        }] forControlEvents:UIControlEventTouchUpInside];
        [root addArrangedSubview:download];
    }
    if (!_storeSaves.count) {
        UILabel* none = [UILabel new]; none.numberOfLines = 0;
        none.text = PESTr(@"ยังไม่มีไฟล์เซฟ PES 2018 ในคลังตอนนี้ · เลือกไฟล์เซฟของคุณเองได้ด้านล่าง");
        none.textColor = [UIColor colorWithWhite:0.78 alpha:1]; none.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];
        [root addArrangedSubview:none];
    }
    UIButton* local = [UIButton buttonWithType:UIButtonTypeSystem];
    [local setTitle:PESTr(@"เลือกไฟล์เซฟจากแอป Files") forState:UIControlStateNormal];
    [local setTitleColor:UIColor.whiteColor forState:UIControlStateNormal]; local.backgroundColor = PESCardBG(); local.layer.borderWidth = 1; local.layer.borderColor = PESCardBorder().CGColor;
    local.layer.cornerRadius = 24; [local.heightAnchor constraintEqualToConstant:48].active = YES;
    [local addAction:[UIAction actionWithHandler:^(__kindof UIAction* action) {
        [page dismissViewControllerAnimated:YES completion:^{ [self chooseSaves]; }];
    }] forControlEvents:UIControlEventTouchUpInside];
    [root addArrangedSubview:local];
    UIButton* cloud = [UIButton buttonWithType:UIButtonTypeSystem];
    [cloud setTitle:PESTr(@"☁️  สำรอง / กู้เซฟบนคลาวด์") forState:UIControlStateNormal];
    [cloud setTitleColor:UIColor.whiteColor forState:UIControlStateNormal]; cloud.backgroundColor = PESCardBG(); cloud.layer.borderWidth = 1; cloud.layer.borderColor = PESCardBorder().CGColor;
    cloud.layer.cornerRadius = 24; [cloud.heightAnchor constraintEqualToConstant:48].active = YES;
    [cloud addAction:[UIAction actionWithHandler:^(__kindof UIAction* action) {
        [page dismissViewControllerAnimated:YES completion:^{
            NSString* server = self->_statsURL.length ? self->_statsURL : [NSUserDefaults.standardUserDefaults stringForKey:@"stats_url"];
            NSString* docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
            PESCloudSaveMenu(self, server, [docs stringByAppendingPathComponent:@"saves"]);
        }];
    }] forControlEvents:UIControlEventTouchUpInside];
    [root addArrangedSubview:cloud];
    UIButton* close = [UIButton buttonWithType:UIButtonTypeSystem];
    [close setTitle:PESTr(@"ปิด") forState:UIControlStateNormal]; PESStyleClose(close);
    [close.heightAnchor constraintEqualToConstant:44].active = YES;
    [close addAction:[UIAction actionWithHandler:^(__kindof UIAction* action) {
        [page dismissViewControllerAnimated:YES completion:nil];
    }] forControlEvents:UIControlEventTouchUpInside];
    [root addArrangedSubview:close];
    [self presentViewController:page animated:YES completion:nil];
}

// ---- a patch's second home ----------------------------------------------------------
// Catalog entry: @"mirror": @"https://gofile.io/d/..." beside @"files". A phone whose DNS
// profile blocks GitHub opens that page in the app; the player presses its Download button
// and the file is taken from there. A zip is unpacked while it downloads (install/unzip.h);
// files that are not zipped are taken one at a time. What GitHub already gave is kept.
static NSURL* PESPatchMirror(NSDictionary* p)
{
    NSString* text = [p[@"mirror"] isKindOfClass:NSString.class] ? p[@"mirror"] : nil;
    if (![text hasPrefix:@"https://"] || ![p[@"files"] isKindOfClass:NSArray.class]) return nil;
    return [NSURL URLWithString:text];
}

// ---- the save a patch belongs with ---------------------------------------------------
// Catalog entry: @"save": @{ @"id", @"name", @"file": @"EDIT00000000", @"url" }, the id being
// the same save's in saves.json. A data pack renumbers the players, so without its save the
// faces and the names do not belong together. It goes in after the patch, by itself.
static NSDictionary* PESPatchSave(NSDictionary* p)
{
    NSDictionary* save = [p[@"save"] isKindOfClass:NSDictionary.class] ? p[@"save"] : nil;
    for (NSString* key in @[@"id", @"name", @"file", @"url"])
        if (![save[key] isKindOfClass:NSString.class]) return nil;
    if (![save[@"url"] hasPrefix:@"https://"] || ![save[@"file"] length] || [save[@"file"] containsString:@"/"]) return nil;
    return save;
}

// Installed from the store before and still there: it may hold the player's own edits since,
// so it is left alone.
static bool PESHasPatchSave(NSDictionary* save)
{
    if (![NSUserDefaults.standardUserDefaults boolForKey:[@"installed_patch_" stringByAppendingString:save[@"id"]]]) return false;
    std::error_code ec;
    return std::filesystem::exists(std::filesystem::path(g_modsFolder).parent_path() / "saves" /
                                   [save[@"file"] UTF8String] / "data.bin", ec);
}

// A patch that is in already, without its save: offers the save alone, not the whole patch again.
- (void)choosePatch:(NSDictionary*)p
{
    NSDictionary* save = PESPatchSave(p);
    const BOOL installed = [NSUserDefaults.standardUserDefaults boolForKey:[@"installed_patch_" stringByAppendingString:p[@"id"]]];
    if (!save || !installed || PESHasPatchSave(save) || g_started.load()) { [self startPatchDownload:p]; return; }
    UIAlertController* a = [UIAlertController alertControllerWithTitle:p[@"name"]
        message:PESTr(@"ลงแพทช์นี้แล้ว แต่ยังไม่ได้ลงเซฟที่ใช้คู่กัน หน้ากับชื่อนักเตะอาจไม่ตรงกัน")
        preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:PESTr(@"ลงเฉพาะเซฟ") style:UIAlertActionStyleDefault
        handler:^(UIAlertAction*) { [self installSaveOfPatch:p]; }]];
    [a addAction:[UIAlertAction actionWithTitle:PESTr(@"โหลดแพทช์ใหม่ทั้งชุด") style:UIAlertActionStyleDefault
        handler:^(UIAlertAction*) { [self startPatchDownload:p]; }]];
    [a addAction:[UIAlertAction actionWithTitle:PESTr(@"ยกเลิก") style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}

- (void)patchInstalled:(NSDictionary*)p
{
    NSDictionary* save = PESPatchSave(p);
    if (save && !PESHasPatchSave(save) && !g_started.load()) { [self installSaveOfPatch:p]; return; }
    NSString* text = PESTr(@"เปิดเกมได้เลย ถ้าเกมเปิดอยู่ให้ปิดแล้วเปิดใหม่");
    if (save && !PESHasPatchSave(save))
        text = [text stringByAppendingFormat:PESTr(@"\n\nยังไม่ได้ลง %@ เพราะเกมเปิดอยู่ ปิดเกมแล้วลงได้ที่เมนูเซฟ"), save[@"name"]];
    [self patchAlert:PESTr(@"ติดตั้งแพทช์เสร็จแล้ว ✓") message:text];
}

// The patch is in by now, so whatever happens here never undoes it.
- (void)installSaveOfPatch:(NSDictionary*)p
{
    NSDictionary* save = PESPatchSave(p);
    if (!save) return;
    const std::filesystem::path ext = std::filesystem::path(g_modsFolder).parent_path();
    const std::filesystem::path inbox = ext / "SaveInbox", saves = ext / "saves";
    std::error_code dirError;
    std::filesystem::create_directories(inbox, dirError);
    std::filesystem::create_directories(saves, dirError);
    const std::string name = [save[@"file"] UTF8String];
    const std::string modsS = g_modsFolder;
    NSURL* url = [NSURL URLWithString:save[@"url"]];

    auto cancel = std::make_shared<std::atomic<bool>>(false);
    UIAlertController* prog = [UIAlertController
        alertControllerWithTitle:[NSString stringWithFormat:PESTr(@"กำลังลงเซฟให้อัตโนมัติ\n%@"), save[@"name"]]
        message:PESTr(@"เริ่มดาวน์โหลด…") preferredStyle:UIAlertControllerStyleAlert];
    [prog addAction:[UIAlertAction actionWithTitle:PESTr(@"ข้าม") style:UIAlertActionStyleCancel
        handler:^(UIAlertAction*) { cancel->store(true); }]];
    [self presentViewController:prog animated:YES completion:nil];

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        // Outside SaveInbox until it is whole: the import takes everything in there.
        const std::string part = (std::filesystem::path(NSTemporaryDirectory().UTF8String) /
                                  (std::string(NSUUID.UUID.UUIDString.UTF8String) + ".part")).string();
        const std::filesystem::path target = saves / name / "data.bin";
        std::string why, report;
        std::error_code ec;
        bool ok = url && ios::remote::DownloadToFile(url, @{}, [NSString stringWithUTF8String:part.c_str()], cancel.get(),
            ^(uint64_t got, uint64_t total) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (total) prog.message = [NSString stringWithFormat:@"%.0f%%", 100.0 * double(got) / double(total)];
                });
            }, why);
        const bool skipped = cancel->load();
        const bool hadSave = std::filesystem::exists(target, ec);
        if (ok && !skipped) {
            std::filesystem::remove(inbox / name, ec);
            std::filesystem::rename(part, inbox / name, ec);
            ok = !ec;
            if (ec) why = ec.message();
            if (ok) {
                install::PatchFolders folders{ inbox.string(), modsS, saves.string() };
                ok = install::ImportPatches(folders, report) > 0 && std::filesystem::exists(target, ec);
                if (!ok) why = "the import did not take it";
            }
        }
        std::filesystem::remove(part, ec);
        LOGI("patch-store: save %s: %s %s\n%s", name.c_str(), skipped ? "skipped" : ok ? "installed" : "failed",
             why.c_str(), report.c_str());
        dispatch_async(dispatch_get_main_queue(), ^{
            void (^finish)(void) = ^{
                if (ok && !skipped) {
                    [NSUserDefaults.standardUserDefaults setBool:YES
                        forKey:[@"installed_patch_" stringByAppendingString:save[@"id"]]];
                    NSString* text = PESTr(@"แพทช์และเซฟพร้อมเล่นแล้ว\n\nถ้าเล่น Master League หรือ Become a Legend ค้างไว้ ให้เริ่มใหม่ หน้ากับชื่อนักเตะถึงจะตรงกัน");
                    if (hadSave) text = [text stringByAppendingString:PESTr(@"\n\nข้อมูลทีมที่แก้ไว้เดิม เก็บเป็น .bak ในโฟลเดอร์ saves")];
                    [self patchAlert:PESTr(@"ติดตั้งแพทช์และเซฟแล้ว ✓") message:text];
                    return;
                }
                UIAlertController* a = [UIAlertController
                    alertControllerWithTitle:PESTr(@"ลงแพทช์แล้ว แต่ยังไม่ได้ลงเซฟ")
                    message:[NSString stringWithFormat:PESTr(@"ถ้าไม่ลง %@ หน้ากับชื่อนักเตะอาจไม่ตรงกัน ลงทีหลังได้ที่เมนูเซฟ"), save[@"name"]]
                    preferredStyle:UIAlertControllerStyleAlert];
                [a addAction:[UIAlertAction actionWithTitle:PESTr(@"ลองใหม่") style:UIAlertActionStyleDefault
                    handler:^(UIAlertAction*) { [self installSaveOfPatch:p]; }]];
                [a addAction:[UIAlertAction actionWithTitle:PESTr(@"ภายหลัง") style:UIAlertActionStyleCancel handler:nil]];
                [self presentViewController:a animated:YES completion:nil];
            };
            // Its own button has closed the alert when the player skipped.
            if (!prog.presentingViewController) finish();
            else [prog dismissViewControllerAnimated:YES completion:finish];
        });
    });
}

- (void)patchFailed:(NSDictionary*)p message:(NSString*)message
{
    UIAlertController* a = [UIAlertController alertControllerWithTitle:PESTr(@"ดาวน์โหลดไม่สำเร็จ") message:message
        preferredStyle:UIAlertControllerStyleAlert];
    if (PESPatchMirror(p))
        [a addAction:[UIAlertAction actionWithTitle:PESTr(@"ใช้ลิงก์สำรอง") style:UIAlertActionStyleDefault
            handler:^(UIAlertAction*) { [self openPatchMirror:p]; }]];
    [a addAction:[UIAlertAction actionWithTitle:PESTr(@"ตกลง") style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}

- (NSArray<NSString*>*)missingPatchFiles:(NSDictionary*)p
{
    const std::filesystem::path inbox = std::filesystem::path(g_modsFolder).parent_path() / "PatchInbox";
    NSMutableArray<NSString*>* missing = [NSMutableArray array];
    std::error_code ec;
    for (NSDictionary* f in p[@"files"]) {
        NSString* name = f[@"name"];
        if (!std::filesystem::exists(inbox / name.UTF8String, ec)) [missing addObject:name];
    }
    return missing;
}

- (void)openPatchMirror:(NSDictionary*)p
{
    NSURL* page = PESPatchMirror(p);
    if (!page || g_started.load()) return;
    PESDownloadWebViewController* popup = [PESDownloadWebViewController new];
    popup.modalPresentationStyle = UIModalPresentationFormSheet;
    popup.preferredContentSize = CGSizeMake(900, 620);
    popup.onDirectURL = ^(NSURL* url, NSDictionary<NSString*, NSString*>* headers) {
        // The page closes itself after this returns; the progress alert waits for that.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            [self takePatch:p from:url headers:headers ?: @{}];
        });
    };
    [self presentViewController:popup animated:YES completion:^{ [popup loadShareURL:page]; }];
}

- (void)takePatch:(NSDictionary*)p from:(NSURL*)url headers:(NSDictionary<NSString*, NSString*>*)headers
{
    const std::filesystem::path inbox = std::filesystem::path(g_modsFolder).parent_path() / "PatchInbox";
    std::error_code ec; std::filesystem::create_directories(inbox, ec);
    NSArray<NSString*>* missing = [self missingPatchFiles:p];
    NSString* given = url.lastPathComponent ?: @"";
    LOGI("patch-mirror: %s from %s, %lu files to get", given.UTF8String, url.host.UTF8String ?: "?", (unsigned long)missing.count);

    auto cancel = std::make_shared<std::atomic<bool>>(false);
    UIAlertController* prog = [UIAlertController
        alertControllerWithTitle:[NSString stringWithFormat:PESTr(@"กำลังดาวน์โหลด\n%@"), p[@"name"]]
        message:PESTr(@"กำลังเปิดไฟล์จากลิงก์สำรอง…") preferredStyle:UIAlertControllerStyleAlert];
    [prog addAction:[UIAlertAction actionWithTitle:PESTr(@"ยกเลิก") style:UIAlertActionStyleCancel
        handler:^(UIAlertAction* _){ cancel->store(true); }]];
    [self presentViewController:prog animated:YES completion:nil];

    // Told from the worker, shown twice a second.
    __block CFAbsoluteTime lastT = CFAbsoluteTimeGetCurrent();
    __block uint64_t lastB = 0;
    void (^show)(NSString*, uint64_t, uint64_t) = ^(NSString* name, uint64_t got, uint64_t total) {
        const CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        if (now - lastT < 0.5) return;
        const double speed = got > lastB ? double(got - lastB) / (now - lastT) : 0;
        lastT = now; lastB = got;
        NSString* text = [NSString stringWithFormat:@"%@\n%.0f%% · %@ / %@ · %.1f MB/s", name,
            total ? 100.0 * double(got) / double(total) : 0,
            [NSByteCountFormatter stringFromByteCount:int64_t(got) countStyle:NSByteCountFormatterCountStyleFile],
            [NSByteCountFormatter stringFromByteCount:int64_t(total) countStyle:NSByteCountFormatterCountStyleFile],
            speed / 1048576.0];
        dispatch_async(dispatch_get_main_queue(), ^{ prog.message = text; });
    };

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSString* failure = nil;
        std::string why;
        uint64_t size = 0;
        bool loose = false;
        // Unfinished files carry the name the next start clears away.
        const std::filesystem::path part = inbox / ("patch-" + std::string(NSUUID.UUID.UUIDString.UTF8String) + ".part");
        std::error_code fec;
        if (!ios::remote::Probe(url, headers, size, why))
            failure = PESTr(@"เปิดไฟล์จากลิงก์สำรองไม่ได้ ลองใหม่อีกครั้ง");
        else
        {
            uint8_t magic[4] = {};
            std::vector<install::ZipEntry> take;
            uint64_t packed = 0, unpacked = 0;
            {
                const auto zip = ios::remote::Reader(url, headers, size);
                std::vector<install::ZipEntry> entries;
                if (size < 4 || !zip->ReadAt(0, magic, 4)) { why = "no first bytes"; failure = PESTr(@"เปิดไฟล์จากลิงก์สำรองไม่ได้ ลองใหม่อีกครั้ง"); }
                else if (std::memcmp(magic, "PK\x03\x04", 4) != 0) loose = [missing containsObject:given];
                else if (!install::ReadZipDirectory(*zip, entries, why)) failure = PESTr(@"ไฟล์ zip เสียหรือโหลดมาไม่ครบ ลองใหม่อีกครั้ง");
                else
                    for (const install::ZipEntry& e : entries)
                    {
                        NSString* base = [NSString stringWithUTF8String:std::filesystem::path(e.name).filename().c_str()];
                        if (!base || ![missing containsObject:base]) continue;
                        take.push_back(e);
                        packed += e.packed; unpacked += e.size;
                    }
                if (!failure && !loose && take.empty())
                {
                    why = "nothing of the patch in it";
                    failure = PESTr(@"ไฟล์นี้ไม่มีไฟล์ของแพทช์ หรือเป็นชนิดที่แอพแตกไม่ได้ (รองรับ .zip เท่านั้น)");
                }
                NSNumber* room = nil;
                [[NSURL fileURLWithPath:[NSString stringWithUTF8String:inbox.c_str()]] getResourceValue:&room
                    forKey:NSURLVolumeAvailableCapacityForImportantUsageKey error:nil];
                const uint64_t need = (loose ? size : unpacked) + (300ull << 20);
                if (!failure && room.unsignedLongLongValue && room.unsignedLongLongValue < need)
                {
                    why = "not enough space";
                    failure = [NSString stringWithFormat:PESTr(@"พื้นที่ว่างไม่พอ ต้องมีอย่างน้อย %@"),
                        [NSByteCountFormatter stringFromByteCount:int64_t(need) countStyle:NSByteCountFormatterCountStyleFile]];
                }
                uint64_t before = 0;
                for (const install::ZipEntry& e : take)
                {
                    if (failure || cancel->load()) break;
                    const std::string base = std::filesystem::path(e.name).filename().string();
                    NSString* shown = [NSString stringWithUTF8String:base.c_str()];
                    const bool ok = install::ExtractZipEntry(*zip, e, part, [&](uint64_t done) {
                        show(shown, before + done, packed);
                        return !cancel->load();
                    }, why);
                    if (ok) std::filesystem::rename(part, inbox / base, fec);
                    if (!ok || fec)
                    {
                        if (fec) why = fec.message();
                        failure = [NSString stringWithFormat:PESTr(@"%@\nโหลดหรือแตกไฟล์ไม่สำเร็จ ลองใหม่จะต่อจากไฟล์นี้"), shown];
                    }
                    else before += e.packed;
                }
            }
            if (loose && !failure && !cancel->load())
            {
                const bool ok = ios::remote::DownloadToFile(url, headers, [NSString stringWithUTF8String:part.c_str()], cancel.get(),
                    ^(uint64_t got, uint64_t total) { show(given, got, total); }, why);
                if (ok) std::filesystem::rename(part, inbox / given.UTF8String, fec);
                if (!ok || fec) failure = [NSString stringWithFormat:PESTr(@"%@\nโหลดหรือแตกไฟล์ไม่สำเร็จ ลองใหม่จะต่อจากไฟล์นี้"), given];
            }
        }
        const bool stopped = cancel->load();
        std::filesystem::remove(part, fec);
        if (failure && !stopped) LOGW("patch-mirror: %s", why.c_str());
        dispatch_async(dispatch_get_main_queue(), ^{
            if (stopped) return;   // the button closed the alert already
            [prog dismissViewControllerAnimated:YES completion:^{
                if (failure) { [self patchFailed:p message:failure]; return; }
                NSArray<NSString*>* rest = [self missingPatchFiles:p];
                LOGI("patch-mirror: %lu files still missing", (unsigned long)rest.count);
                if (!loose || !rest.count) { [self startPatchFiles:p index:0]; return; }   // installs, or gets what the zip lacked
                UIAlertController* more = [UIAlertController alertControllerWithTitle:PESTr(@"โหลดไฟล์ถัดไป")
                    message:[NSString stringWithFormat:PESTr(@"ได้ %@ แล้ว เหลืออีก %lu ไฟล์\nไฟล์ถัดไป: %@"), given,
                        (unsigned long)rest.count, rest.firstObject]
                    preferredStyle:UIAlertControllerStyleAlert];
                [more addAction:[UIAlertAction actionWithTitle:PESTr(@"เปิดหน้าดาวน์โหลด") style:UIAlertActionStyleDefault
                    handler:^(UIAlertAction*) { [self openPatchMirror:p]; }]];
                [more addAction:[UIAlertAction actionWithTitle:PESTr(@"ภายหลัง") style:UIAlertActionStyleCancel handler:nil]];
                [self presentViewController:more animated:YES completion:nil];
            }];
        });
    });
}

- (void)startPatchDownload:(NSDictionary*)p
{
    if ([p[@"files"] isKindOfClass:NSArray.class]) { [self startPatchFiles:p index:0]; return; }
    NSURL* url = [NSURL URLWithString:p[@"url"]];
    if (!url) { [self patchAlert:PESTr(@"ลิงก์ไม่ถูกต้อง") message:p[@"name"]]; return; }
    if (!_downloadManager) _downloadManager = [PESDownloadManager sharedManager];

    // The download folder (PatchInbox — iOS forbids the app writing Documents/Inbox).
    std::filesystem::path pinbox = std::filesystem::path(g_modsFolder).parent_path() / "PatchInbox";
    std::error_code ec; std::filesystem::create_directories(pinbox, ec);
    NSString* tmpPath = [NSString stringWithUTF8String:
        (pinbox / [NSString stringWithFormat:@"patch-%@.part", NSUUID.UUID.UUIDString].UTF8String).c_str()];

    auto cancel = std::make_shared<std::atomic<bool>>(false);
    UIAlertController* prog = [UIAlertController
        alertControllerWithTitle:[NSString stringWithFormat:PESTr(@"กำลังดาวน์โหลด\n%@"), p[@"name"]]
        message:PESTr(@"เริ่มดาวน์โหลด… (หลายสาย)") preferredStyle:UIAlertControllerStyleAlert];
    [prog addAction:[UIAlertAction actionWithTitle:PESTr(@"ยกเลิก") style:UIAlertActionStyleCancel
        handler:^(UIAlertAction* _){ cancel->store(true); [self->_downloadManager cancel]; }]];
    [self presentViewController:prog animated:YES completion:nil];

    // Try the fast path first: up to 8 parallel range connections, which saturate
    // a per-connection-throttled host. If the server will not do ranges, fall
    // back to the plain single-stream download.
    __block CFAbsoluteTime lastT = CFAbsoluteTimeGetCurrent();
    __block uint64_t lastB = 0;
    NSDictionary* pc = p;
    // As many ranges as DownloadToFile opens for this host (remote_image.mm).
    NSString* streamHost = url.host.lowercaseString ?: @"";
    const int streams = ([streamHost isEqualToString:@"github.com"] ||
                         [streamHost hasSuffix:@".githubusercontent.com"]) ? 8 : 4;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        std::string why;
        bool ok = ios::remote::DownloadToFile(url, @{}, tmpPath, cancel.get(),
            ^(uint64_t received, uint64_t total) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (!prog.presentingViewController) return;
                    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
                    double dt = now - lastT;
                    double speed = dt > 0.3 ? double(received - lastB) / dt : 0;
                    if (dt > 0.3) { lastT = now; lastB = received; }
                    NSString* got = [NSByteCountFormatter stringFromByteCount:int64_t(received) countStyle:NSByteCountFormatterCountStyleFile];
                    NSString* tot = [NSByteCountFormatter stringFromByteCount:int64_t(total) countStyle:NSByteCountFormatterCountStyleFile];
                    double pct = total ? 100.0 * double(received) / double(total) : 0;
                    if (speed > 0)
                        prog.message = [NSString stringWithFormat:PESTr(@"%.0f%% · %@ / %@ · %.1f MB/s (%d สาย)"),
                            pct, got, tot, speed / 1048576.0, streams];
                    else
                        prog.message = [NSString stringWithFormat:PESTr(@"%.0f%% · %@ / %@ (%d สาย)"), pct, got, tot, streams];
                });
            }, why);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (cancel->load()) { [prog dismissViewControllerAnimated:YES completion:nil]; return; }
            if (ok) {
                NSString* finalPath = [self finalizePatchFile:tmpPath];
                [prog dismissViewControllerAnimated:YES completion:^{
                    [self installDownloadedPatch:pc fileURL:[NSURL fileURLWithPath:finalPath]];
                }];
            } else {
                LOGI("patch-store: parallel download fell back to single stream: %s", why.c_str());
                [NSFileManager.defaultManager removeItemAtPath:tmpPath error:nil];
                [prog dismissViewControllerAnimated:YES completion:^{
                    [self startPatchDownloadSingle:pc];
                }];
            }
        });
    });
}

// A patch made of several files (a big one: each .cpk is its own download, as
// hosts cap a file at 2 GB and the in-app unzip has no zip64). Catalog entry:
// @"files": @[ @{ @"name": @"Version Kits.cpk", @"url": @"https://..." }, ... ].
// Each lands in PatchInbox under its own name -- DpFileList.bin asks for the
// archives by name -- one after another. A file already there is a finished
// earlier download (the name is only given once a download completes), so an
// interrupted patch resumes with the next file. The import runs once at the end.
- (void)startPatchFiles:(NSDictionary*)p index:(NSUInteger)index
{
    NSArray<NSDictionary*>* files = p[@"files"];
    std::filesystem::path pinbox = std::filesystem::path(g_modsFolder).parent_path() / "PatchInbox";
    std::error_code ec; std::filesystem::create_directories(pinbox, ec);
    NSString* inboxPath = [NSString stringWithUTF8String:pinbox.c_str()];
    NSFileManager* fm = NSFileManager.defaultManager;
    while (index < files.count &&
           [fm fileExistsAtPath:[inboxPath stringByAppendingPathComponent:files[index][@"name"]]])
        index++;
    if (index >= files.count) {
        NSString* first = [inboxPath stringByAppendingPathComponent:files.firstObject[@"name"]];
        [self installDownloadedPatch:p fileURL:[NSURL fileURLWithPath:first]];
        return;
    }
    NSDictionary* f = files[index];
    NSURL* url = [NSURL URLWithString:f[@"url"]];
    NSString* name = f[@"name"];
    if (!url || name.length == 0 || [name containsString:@"/"]) {
        [self patchAlert:PESTr(@"ลิงก์ไม่ถูกต้อง") message:name ?: p[@"name"]];
        return;
    }
    if (!_downloadManager) _downloadManager = [PESDownloadManager sharedManager];
    NSString* finalPath = [inboxPath stringByAppendingPathComponent:name];
    NSString* tmpPath = [finalPath stringByAppendingString:@".part"];
    [fm removeItemAtPath:tmpPath error:nil];

    auto cancel = std::make_shared<std::atomic<bool>>(false);
    UIAlertController* prog = [UIAlertController
        alertControllerWithTitle:[NSString stringWithFormat:PESTr(@"กำลังดาวน์โหลด %@\nไฟล์ %lu/%lu · %@"),
            p[@"name"], (unsigned long)(index + 1), (unsigned long)files.count, name]
        message:PESTr(@"เริ่มดาวน์โหลด…") preferredStyle:UIAlertControllerStyleAlert];
    [prog addAction:[UIAlertAction actionWithTitle:PESTr(@"ยกเลิก") style:UIAlertActionStyleCancel
        handler:^(UIAlertAction* _){ cancel->store(true); [self->_downloadManager cancel]; }]];
    if (PESPatchMirror(p))
        [prog addAction:[UIAlertAction actionWithTitle:PESTr(@"ใช้ลิงก์สำรอง") style:UIAlertActionStyleDefault
            handler:^(UIAlertAction* _){ cancel->store(true); [self openPatchMirror:p]; }]];
    [self presentViewController:prog animated:YES completion:nil];

    __block CFAbsoluteTime lastT = CFAbsoluteTimeGetCurrent();
    __block uint64_t lastB = 0;
    NSDictionary* pc = p;
    // As many ranges as DownloadToFile opens for this host (remote_image.mm).
    NSString* streamHost = url.host.lowercaseString ?: @"";
    const int streams = ([streamHost isEqualToString:@"github.com"] ||
                         [streamHost hasSuffix:@".githubusercontent.com"]) ? 8 : 4;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        std::string why;
        bool ok = ios::remote::DownloadToFile(url, @{}, tmpPath, cancel.get(),
            ^(uint64_t received, uint64_t total) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (!prog.presentingViewController) return;
                    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
                    double dt = now - lastT;
                    double speed = dt > 0.3 ? double(received - lastB) / dt : 0;
                    if (dt > 0.3) { lastT = now; lastB = received; }
                    NSString* got = [NSByteCountFormatter stringFromByteCount:int64_t(received) countStyle:NSByteCountFormatterCountStyleFile];
                    NSString* tot = [NSByteCountFormatter stringFromByteCount:int64_t(total) countStyle:NSByteCountFormatterCountStyleFile];
                    double pct = total ? 100.0 * double(received) / double(total) : 0;
                    prog.message = speed > 0
                        ? [NSString stringWithFormat:PESTr(@"%.0f%% · %@ / %@ · %.1f MB/s (%d สาย)"), pct, got, tot, speed / 1048576.0, streams]
                        : [NSString stringWithFormat:PESTr(@"%.0f%% · %@ / %@ (%d สาย)"), pct, got, tot, streams];
                });
            }, why);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (cancel->load()) {
                [NSFileManager.defaultManager removeItemAtPath:tmpPath error:nil];
                [prog dismissViewControllerAnimated:YES completion:nil];
                return;
            }
            NSError* mvErr = nil;
            bool done = ok;  // `ok` is captured by the block, so read-only here
            if (done) {
                [NSFileManager.defaultManager removeItemAtPath:finalPath error:nil];
                done = [NSFileManager.defaultManager moveItemAtPath:tmpPath toPath:finalPath error:&mvErr];
            }
            if (!done) {
                LOGW("patch-store: %s failed: %s; trying a single stream", name.UTF8String, why.c_str());
                [NSFileManager.defaultManager removeItemAtPath:tmpPath error:nil];
                [prog dismissViewControllerAnimated:YES completion:^{
                    [self startPatchFileSingle:pc index:index savingTo:finalPath];
                }];
                return;
            }
            [prog dismissViewControllerAnimated:YES completion:^{
                [self startPatchFiles:pc index:index + 1];
            }];
        });
    });
}

// One file of such a patch through the background download manager, when the parallel
// ranges could not be had. It also says why when a DNS profile or VPN is in the way.
- (void)startPatchFileSingle:(NSDictionary*)p index:(NSUInteger)index savingTo:(NSString*)finalPath
{
    NSArray<NSDictionary*>* files = p[@"files"];
    NSString* name = files[index][@"name"];
    UIAlertController* prog = [UIAlertController
        alertControllerWithTitle:[NSString stringWithFormat:PESTr(@"กำลังดาวน์โหลด %@\nไฟล์ %lu/%lu · %@"),
            p[@"name"], (unsigned long)(index + 1), (unsigned long)files.count, name]
        message:PESTr(@"เริ่มดาวน์โหลด…") preferredStyle:UIAlertControllerStyleAlert];
    [prog addAction:[UIAlertAction actionWithTitle:PESTr(@"ยกเลิก") style:UIAlertActionStyleCancel
        handler:^(UIAlertAction* _){ [self->_downloadManager cancel]; }]];
    if (PESPatchMirror(p))
        [prog addAction:[UIAlertAction actionWithTitle:PESTr(@"ใช้ลิงก์สำรอง") style:UIAlertActionStyleDefault
            handler:^(UIAlertAction* _){ [self->_downloadManager cancel]; [self openPatchMirror:p]; }]];
    void (^begin)(void) = ^{
        [self->_downloadManager startPatchURL:[NSURL URLWithString:files[index][@"url"]]
            progress:^(int64_t received, int64_t expected, double speed) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (!prog.presentingViewController || expected <= 0) return;
                    prog.message = [NSString stringWithFormat:@"%.0f%% · %@ / %@ · %.1f MB/s",
                        100.0 * double(received) / double(expected),
                        [NSByteCountFormatter stringFromByteCount:received countStyle:NSByteCountFormatterCountStyleFile],
                        [NSByteCountFormatter stringFromByteCount:expected countStyle:NSByteCountFormatterCountStyleFile],
                        speed / 1048576.0];
                });
            } completion:^(NSURL* fileURL, NSString* sha256, NSError* error) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    NSError* moveError = nil;
                    BOOL done = fileURL && !error;
                    if (done) {
                        [NSFileManager.defaultManager removeItemAtPath:finalPath error:nil];
                        done = [NSFileManager.defaultManager moveItemAtPath:fileURL.path toPath:finalPath error:&moveError];
                    }
                    [prog dismissViewControllerAnimated:YES completion:^{
                        if (done) { [self startPatchFiles:p index:index + 1]; return; }
                        NSError* why = error ?: moveError;
                        LOGW("patch-store: %s failed on a single stream too: %s", name.UTF8String,
                             why.localizedDescription.UTF8String ?: "");
                        [self patchFailed:p message:[NSString stringWithFormat:
                            PESTr(@"%@\n%@\n\nกดโหลดแพทช์นี้อีกครั้ง จะต่อจากไฟล์ที่ค้าง ไฟล์ที่เสร็จแล้วไม่ต้องโหลดใหม่"),
                            name, why.localizedDescription ?: @""]];
                    }];
                });
            }];
    };
    // Begun once the alert is up, so a failure at once can take it down again.
    [self presentViewController:prog animated:YES completion:begin];
}

// The first 4 bytes decide the extension so the importer names it right; a zip
// is still detected by magic even if this leaves it, so a rename failure is safe.
- (NSString*)finalizePatchFile:(NSString*)tmpPath
{
    NSString* ext = @"bin";
    NSFileHandle* fh = [NSFileHandle fileHandleForReadingAtPath:tmpPath];
    NSData* head = [fh readDataOfLength:4];
    [fh closeFile];
    if (head.length == 4) {
        const unsigned char* m = (const unsigned char*)head.bytes;
        if (m[0]=='P'&&m[1]=='K'&&m[2]==3&&m[3]==4) ext=@"zip";
        else if ((m[0]=='C'&&m[1]=='O'&&m[2]=='N'&&m[3]==' ') ||
                 (m[0]=='L'&&m[1]=='I'&&m[2]=='V'&&m[3]=='E') ||
                 (m[0]=='P'&&m[1]=='I'&&m[2]=='R'&&m[3]=='S')) ext=@"con";
        else if (m[0]=='C'&&m[1]=='P'&&m[2]=='K'&&m[3]==' ') ext=@"cpk";
    }
    NSString* finalPath = [tmpPath.stringByDeletingLastPathComponent stringByAppendingPathComponent:
        [NSString stringWithFormat:@"patch-%@.%@", NSUUID.UUID.UUIDString, ext]];
    [NSFileManager.defaultManager removeItemAtPath:finalPath error:nil];
    if (![NSFileManager.defaultManager moveItemAtPath:tmpPath toPath:finalPath error:nil]) return tmpPath;
    return finalPath;
}

- (void)startPatchDownloadSingle:(NSDictionary*)p
{
    NSURL* url = [NSURL URLWithString:p[@"url"]];
    if (!url) { [self patchAlert:PESTr(@"ลิงก์ไม่ถูกต้อง") message:p[@"name"]]; return; }
    if (!_downloadManager) _downloadManager = [PESDownloadManager sharedManager];

    UIAlertController* prog = [UIAlertController
        alertControllerWithTitle:[NSString stringWithFormat:PESTr(@"กำลังดาวน์โหลด\n%@"), p[@"name"]]
        message:PESTr(@"เริ่มดาวน์โหลด…") preferredStyle:UIAlertControllerStyleAlert];
    [prog addAction:[UIAlertAction actionWithTitle:PESTr(@"ยกเลิก") style:UIAlertActionStyleCancel
        handler:^(UIAlertAction* _){ [self->_downloadManager cancel]; }]];
    [self presentViewController:prog animated:YES completion:nil];

    [_downloadManager startPatchURL:url progress:^(int64_t received, int64_t expected, double speed) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!prog.presentingViewController) return;
            NSString* got = [NSByteCountFormatter stringFromByteCount:received countStyle:NSByteCountFormatterCountStyleFile];
            if (expected > 0) {
                double pct = 100.0 * double(received) / double(expected);
                NSString* tot = [NSByteCountFormatter stringFromByteCount:expected countStyle:NSByteCountFormatterCountStyleFile];
                prog.message = [NSString stringWithFormat:@"%.0f%% · %@ / %@ · %.1f MB/s",
                    pct, got, tot, speed / 1048576.0];
            } else {
                prog.message = [NSString stringWithFormat:@"%@ · %.1f MB/s", got, speed / 1048576.0];
            }
        });
    } completion:^(NSURL* fileURL, NSString* sha256, NSError* error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [prog dismissViewControllerAnimated:YES completion:^{
                if (error || !fileURL) {
                    [self patchAlert:PESTr(@"ดาวน์โหลดไม่สำเร็จ")
                        message:(error.localizedDescription ?: PESTr(@"ไม่พบไฟล์ที่ดาวน์โหลด"))];
                    return;
                }
                [self installDownloadedPatch:p fileURL:fileURL];
            }];
        });
    }];
}

- (void)installDownloadedPatch:(NSDictionary*)p fileURL:(NSURL*)fileURL
{
    std::filesystem::path ext = std::filesystem::path(g_modsFolder).parent_path();
    // NOT "Inbox": iOS reserves Documents/Inbox and forbids the app from writing
    // there. download.mm patch mode lands the file in Documents/PatchInbox, so
    // import from the same app-owned folder.
    std::filesystem::path inbox = ext / "PatchInbox";
    std::filesystem::path savesP = ext / "saves";
    std::error_code ec; std::filesystem::create_directories(inbox, ec);

    NSFileManager* fm = NSFileManager.defaultManager;
    NSString* inboxPath = [NSString stringWithUTF8String:inbox.c_str()];
    // The patch download already lands inside PatchInbox (download.mm patch mode),
    // so only move a file that came from somewhere else — never remove+move onto
    // itself, which would delete the download.
    if (![fileURL.path hasPrefix:[inboxPath stringByAppendingString:@"/"]]) {
        NSString* origName = fileURL.lastPathComponent;
        if (origName.length == 0 || [origName rangeOfString:@"."].location == NSNotFound)
            origName = [NSString stringWithFormat:@"%@.patch", p[@"id"]];   // import detects zip/CON by magic
        NSString* destPath = [NSString stringWithUTF8String:(inbox / origName.UTF8String).c_str()];
        [fm removeItemAtPath:destPath error:nil];
        NSError* mvErr = nil;
        if (![fm moveItemAtPath:fileURL.path toPath:destPath error:&mvErr])
            [fm copyItemAtPath:fileURL.path toPath:destPath error:&mvErr];
    }

    UIAlertController* inst = [UIAlertController alertControllerWithTitle:PESTr(@"กำลังแกะและติดตั้งแพทช์…")
        message:p[@"name"] preferredStyle:UIAlertControllerStyleAlert];
    [self presentViewController:inst animated:YES completion:nil];

    const std::string inboxS = inbox.string(), modsS = g_modsFolder, savesS = savesP.string();
    NSString* pid = p[@"id"];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        std::string report;
        install::PatchFolders folders{ inboxS, modsS, savesS };
        int imported = install::ImportPatches(folders, report);
        LOGI("patch-store: imported %d; report:\n%s", imported, report.c_str());
        std::string repairReport;
        install::RepairModPackages(modsS, savesS, repairReport);
        // Several mods may each ship a DpFileList.bin: join them into one.
        install::MergeDpFileLists(modsS, repairReport);
        PESModsTakeStock(false);
        LOGI("patch-store: repair report:\n%s", repairReport.c_str());
        dispatch_async(dispatch_get_main_queue(), ^{
            [inst dismissViewControllerAnimated:YES completion:^{
                if (imported > 0) {
                    [NSUserDefaults.standardUserDefaults setBool:YES
                        forKey:[@"installed_patch_" stringByAppendingString:pid]];
                    [self patchInstalled:p];
                } else {
                    [self patchAlert:PESTr(@"ติดตั้งไม่สำเร็จ")
                        message:PESTr(@"ไฟล์ที่ดาวน์โหลดมาไม่ใช่แพทช์ที่นำเข้าได้ (ลองใหม่อีกครั้ง)")];
                }
            }];
        });
    });
}

- (void)showAbout
{
    if (!self.isViewLoaded || !self.view.window || self.presentedViewController) return;
    // Only who made it and which build this is (the owner dropped the
    // changelog, 2026-12-18). CFBundleVersion is the CI run number, the N of
    // the pes18-build-N release.
    NSString* build = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleVersion"] ?: @"?";
    NSString* message = [NSString stringWithFormat:
        @"PES2018 Launcher v1.0.0 (Thai) · Native iOS Port\n"
         @"by JPCPhone\n\n"
         @"Build %@", build];
    UIAlertController* alert = [UIAlertController alertControllerWithTitle:PESTr(@"เกี่ยวกับ PES2018")
        message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:PESTr(@"ปิด") style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)showBugReport
{
    PESReportsShowForm(self, _statsURL.length ? _statsURL : [NSUserDefaults.standardUserDefaults stringForKey:@"stats_url"]);
}

- (void)openDiscordCommunity
{
    NSURL* url = [NSURL URLWithString:@"https://discord.gg/mgdzhVtR"];
    if (url) [UIApplication.sharedApplication openURL:url options:@{} completionHandler:nil];
}

- (void)pauseGameDownload
{
    if (!_downloadManager || !_downloadManager.isRunning || _downloadManager.isPaused) {
        _status.text = PESTr(@"ไม่มีรายการดาวน์โหลดที่กำลังทำงาน");
        return;
    }
    [_downloadManager pause];
    _status.text = PESTr(@"กำลังพักดาวน์โหลดและบันทึกจุดดาวน์โหลด…");
    _pauseButton.enabled = NO;
    _resumeButton.enabled = NO; // Resume is enabled only after resume data is safely written.
}

- (void)resumeGameDownload
{
    if (!_downloadManager || !_downloadManager.isPaused) {
        _status.text = PESTr(@"ไม่มีรายการดาวน์โหลดที่พักไว้");
        return;
    }
    [_downloadManager resume];
    if (_downloadManager.isRunning) {
        _status.text = PESTr(@"กำลังดาวน์โหลดต่อ…");
        _pauseButton.enabled = YES;
        _resumeButton.enabled = NO;
    } else {
        _status.text = PESTr(@"ดาวน์โหลดต่อไม่ได้ · ข้อมูล Resume อาจหมดอายุหรือเซิร์ฟเวอร์ไม่รองรับ");
    }
}

- (void)cancelGameDownload
{
    if (!_downloadManager || (!_downloadManager.isRunning && !_downloadManager.isPaused)) {
        _status.text = PESTr(@"ไม่มีรายการดาวน์โหลดให้ยกเลิก");
        _cancelButton.enabled = NO;
        return;
    }
    [_downloadManager cancel];
    _downloadProgress.progress = 0;
    _status.text = PESTr(@"ยกเลิกการดาวน์โหลดแล้ว");
    _downloadMainButton.enabled = YES;
    _downloadURLButton.enabled = YES;
    _downloadBackupButton.enabled = YES;
    _pauseButton.enabled = NO;
    _resumeButton.enabled = NO;
    _cancelButton.enabled = NO;
}

- (void)showGameManager
{
    NSFileManager* fm = NSFileManager.defaultManager;
    NSString* root = [NSString stringWithUTF8String:g_gameFolder.c_str()];
    NSArray<NSString*>* names = [fm contentsOfDirectoryAtPath:root error:nil] ?: @[];
    unsigned long long total = 0;
    NSUInteger cpk = 0;
    BOOL hasXex = NO, hasNxeart = NO;
    NSUInteger fileCount = 0;
    // Scan the game folder for the summary only -- the per-file list is not shown.
    for (NSString* name in names) {
    NSString* full = [root stringByAppendingPathComponent:name]; BOOL directory = NO;
    if (![fm fileExistsAtPath:full isDirectory:&directory] || directory) continue;
    unsigned long long size = [[[fm attributesOfItemAtPath:full error:nil] objectForKey:NSFileSize] unsignedLongLongValue];
    total += size; fileCount++; NSString* lower = name.lowercaseString;
    if ([lower hasSuffix:@".cpk"]) cpk++; if ([lower isEqualToString:@"default.xex"]) hasXex = YES; if ([lower isEqualToString:@"nxeart"]) hasNxeart = YES;
    }
    NSString* detail = fileCount == 0 ? PESTr(@"ยังไม่มีไฟล์เกม · ติดตั้งจาก ISO ได้ที่ปุ่มด้านล่าง") :
        [NSString stringWithFormat:PESTr(@"สถานะ: %@\ndefault.xex: %@ · CPK: %lu ไฟล์\nทั้งหมด %lu ไฟล์ · %.2f GB"),
        (hasXex && cpk > 0 && hasNxeart) ? PESTr(@"✓ ไฟล์เกมครบ") : PESTr(@"ไฟล์เกมยังไม่ครบ"), hasXex ? PESTr(@"พบ") : PESTr(@"ไม่พบ"), (unsigned long)cpk,
        (unsigned long)fileCount, double(total) / (1024.0 * 1024.0 * 1024.0)];
    UIAlertController* alert = [UIAlertController alertControllerWithTitle:PESTr(@"จัดการไฟล์เกม PES 2018") message:detail preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:PESTr(@"นำเข้า / ติดตั้ง ISO") style:UIAlertActionStyleDefault handler:^(UIAlertAction*) { [self chooseGameImage]; }]];
    [alert addAction:[UIAlertAction actionWithTitle:PESTr(@"นำเข้า MOD / PATCH") style:UIAlertActionStyleDefault handler:^(UIAlertAction*) { [self chooseMods]; }]];
    [alert addAction:[UIAlertAction actionWithTitle:PESTr(@"จัดการมอด (ดู เปิด/ปิด ลบ)") style:UIAlertActionStyleDefault handler:^(UIAlertAction*) { [self showModManager]; }]];
    [alert addAction:[UIAlertAction actionWithTitle:PESTr(@"ปิด") style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

// Mods the game reads: files straight in Mods and folders one level down.
// A mod is switched off by moving it into Mods/.disabled -- the game skips
// folders whose name starts with a dot (kernel/files.cpp ResolveForReading).
static unsigned long long PESModSize(NSString* path)
{
    NSFileManager* fm = NSFileManager.defaultManager; BOOL dir = NO;
    if (![fm fileExistsAtPath:path isDirectory:&dir]) return 0;
    if (!dir) return [[[fm attributesOfItemAtPath:path error:nil] objectForKey:NSFileSize] unsignedLongLongValue];
    unsigned long long total = 0;
    NSDirectoryEnumerator* en = [fm enumeratorAtPath:path];
    for (NSString* sub in en) {
        NSDictionary* a = en.fileAttributes;
        if ([a[NSFileType] isEqualToString:NSFileTypeRegular]) total += [a[NSFileSize] unsignedLongLongValue];
        (void)sub;
    }
    return total;
}

static NSString* PESSizeText(unsigned long long n)
{
    if (n >= 1024ull * 1024 * 1024) return [NSString stringWithFormat:@"%.2f GB", n / (1024.0 * 1024 * 1024)];
    if (n >= 1024ull * 1024) return [NSString stringWithFormat:@"%.0f MB", n / (1024.0 * 1024)];
    return [NSString stringWithFormat:@"%.0f KB", n / 1024.0];
}

- (void)showModManager
{
    if (!self.isViewLoaded || !self.view.window || self.presentedViewController) return;
    NSFileManager* fm = NSFileManager.defaultManager;
    NSString* mods = [NSString stringWithUTF8String:g_modsFolder.c_str()];
    NSString* off = [mods stringByAppendingPathComponent:@".disabled"];
    NSMutableArray<NSString*>* on = [NSMutableArray array], *disabled = [NSMutableArray array];
    for (NSString* n in [[fm contentsOfDirectoryAtPath:mods error:nil] ?: @[] sortedArrayUsingSelector:@selector(localizedStandardCompare:)]) {
        NSString* l = n.lowercaseString;
        if ([n hasPrefix:@"."] || ([l hasPrefix:@"skip"] && [l hasSuffix:@".txt"])) continue;
        [on addObject:n];
    }
    for (NSString* n in [[fm contentsOfDirectoryAtPath:off error:nil] ?: @[] sortedArrayUsingSelector:@selector(localizedStandardCompare:)])
        if (![n hasPrefix:@"."]) [disabled addObject:n];
    NSString* msg = (on.count + disabled.count) == 0 ? PESTr(@"ยังไม่มีมอด · นำเข้าได้จากปุ่ม นำเข้า MOD / PATCH หรือเมนูแพทช์") :
        [NSString stringWithFormat:PESTr(@"เปิดอยู่ %lu · ปิดอยู่ %lu\nแตะชื่อมอดเพื่อเปิด/ปิด หรือลบ\nมอดที่ปิดจะไม่ถูกโหลดในเกม"),
            (unsigned long)on.count, (unsigned long)disabled.count];
    UIAlertController* alert = [UIAlertController alertControllerWithTitle:PESTr(@"จัดการมอด") message:msg preferredStyle:UIAlertControllerStyleAlert];
    for (NSString* n in on) {
        NSString* full = [mods stringByAppendingPathComponent:n]; BOOL dir = NO; [fm fileExistsAtPath:full isDirectory:&dir];
        NSString* title = [NSString stringWithFormat:@"✓ %@%@ · %@", dir ? @"📁 " : @"", n, PESSizeText(PESModSize(full))];
        [alert addAction:[UIAlertAction actionWithTitle:title style:UIAlertActionStyleDefault handler:^(UIAlertAction*) { [self modActions:n path:full enabled:YES]; }]];
    }
    for (NSString* n in disabled) {
        NSString* full = [off stringByAppendingPathComponent:n]; BOOL dir = NO; [fm fileExistsAtPath:full isDirectory:&dir];
        NSString* title = [NSString stringWithFormat:PESTr(@"○ %@%@ · %@ (ปิด)"), dir ? @"📁 " : @"", n, PESSizeText(PESModSize(full))];
        [alert addAction:[UIAlertAction actionWithTitle:title style:UIAlertActionStyleDefault handler:^(UIAlertAction*) { [self modActions:n path:full enabled:NO]; }]];
    }
    [alert addAction:[UIAlertAction actionWithTitle:PESTr(@"ปิด") style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)modActions:(NSString*)name path:(NSString*)path enabled:(BOOL)enabled
{
    NSString* mods = [NSString stringWithUTF8String:g_modsFolder.c_str()];
    NSString* off = [mods stringByAppendingPathComponent:@".disabled"];
    UIAlertController* alert = [UIAlertController alertControllerWithTitle:name
        message:enabled ? PESTr(@"มอดนี้เปิดอยู่ เกมจะโหลดไฟล์นี้แทนไฟล์เดิม") : PESTr(@"มอดนี้ปิดอยู่ เกมใช้ไฟล์เดิมของเกม")
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:enabled ? PESTr(@"ปิดมอดนี้") : PESTr(@"เปิดมอดนี้") style:UIAlertActionStyleDefault handler:^(UIAlertAction*) {
        NSFileManager* fm = NSFileManager.defaultManager;
        NSString* destDir = enabled ? off : mods;
        [fm createDirectoryAtPath:destDir withIntermediateDirectories:YES attributes:nil error:nil];
        NSString* dest = [destDir stringByAppendingPathComponent:name];
        NSError* err = nil;
        if ([fm fileExistsAtPath:dest]) {
            UIAlertController* a = [UIAlertController alertControllerWithTitle:PESTr(@"มีชื่อนี้อยู่แล้ว")
                message:PESTr(@"มีมอดชื่อเดียวกันอีกฝั่ง ลบตัวใดตัวหนึ่งก่อน") preferredStyle:UIAlertControllerStyleAlert];
            [a addAction:[UIAlertAction actionWithTitle:PESTr(@"ตกลง") style:UIAlertActionStyleCancel handler:^(UIAlertAction*) { [self showModManager]; }]];
            [self presentViewController:a animated:YES completion:nil];
            return;
        }
        if (![fm moveItemAtPath:path toPath:dest error:&err]) LOGW("mods: could not move %s: %s", name.UTF8String, err.localizedDescription.UTF8String);
        else {
            LOGI("mods: %s %s", enabled ? "disabled" : "enabled", name.UTF8String);
            PESModChanged(name, enabled ? "switched off" : "switched on");
        }
        [self showModManager];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:PESTr(@"ลบมอดนี้") style:UIAlertActionStyleDestructive handler:^(UIAlertAction*) {
        UIAlertController* c = [UIAlertController alertControllerWithTitle:PESTr(@"ลบมอด?")
            message:[NSString stringWithFormat:PESTr(@"%@ จะถูกลบออกจากเครื่อง กู้คืนไม่ได้"), name] preferredStyle:UIAlertControllerStyleAlert];
        [c addAction:[UIAlertAction actionWithTitle:PESTr(@"ลบ") style:UIAlertActionStyleDestructive handler:^(UIAlertAction*) {
            NSError* err = nil;
            if (![NSFileManager.defaultManager removeItemAtPath:path error:&err]) LOGW("mods: could not delete %s: %s", name.UTF8String, err.localizedDescription.UTF8String);
            else {
                LOGI("mods: deleted %s", name.UTF8String);
                PESModChanged(name, "deleted");
            }
            [self showModManager];
        }]];
        [c addAction:[UIAlertAction actionWithTitle:PESTr(@"ยกเลิก") style:UIAlertActionStyleCancel handler:^(UIAlertAction*) { [self showModManager]; }]];
        [self presentViewController:c animated:YES completion:nil];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:PESTr(@"กลับ") style:UIAlertActionStyleCancel handler:^(UIAlertAction*) { [self showModManager]; }]];
    [self presentViewController:alert animated:YES completion:nil];
}



- (void)downloadMainGame
{
    // GoFile's contents API requires an account token. Do not call it from the
    // public iOS client or embed a secret in the IPA. Start from the public share
    // page instead; PESDownloadManager resolves supported HTTPS landing-page
    // links in-app and reports a clear error if GoFile requires browser-only JS.
    NSURL* url = nil;   // PES 2018 has no download link: the player supplies their own disc image
    if (url) [self openDownloadPopup:url];
}

- (void)downloadBackupGame
{
    // Open the Pixeldrain share page inside the in-app web popup. The page may
    // require a user gesture before it exposes the final file response; do not
    // bypass the popup with a raw API URL that can fail or lose session state.
    NSURL* url = nil;   // PES 2018 has no download link: the player supplies their own disc image
    if (url) [self openDownloadPopup:url];
}

- (void)downloadCustomURL
{
    // Open the Google Drive share page in the same in-app WKWebView flow as
    // GoFile. Drive may require a confirmation page, cookies, or an explicit
    // user gesture before it returns the actual file response; starting a
    // background URLSession request against the download endpoint directly
    // can save an HTML interstitial or fail on the confirmation redirect.
    // The popup captures only the final HTTPS file response and its scoped
    // session headers before handing it to PESDownloadManager.
    NSURL* url = nil;   // PES 2018 has no download link: the player supplies their own disc image
    if (url) [self openDownloadPopup:url];
}


- (void)openDownloadPopup:(NSURL*)url
{
    if (g_started.load() || g_installing.load() || _downloadManager.isRunning) {
        UIAlertController* alert = [UIAlertController alertControllerWithTitle:PESTr(@"ยังไม่สามารถเปิดดาวน์โหลดได้")
            message:PESTr(@"กรุณารอให้การติดตั้งหรือดาวน์โหลดปัจจุบันเสร็จ หรือยกเลิกงานเดิมก่อน") preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:PESTr(@"ตกลง") style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];
        return;
    }
    PESDownloadWebViewController* popup = [PESDownloadWebViewController new];
    popup.modalPresentationStyle = UIModalPresentationFormSheet;
    popup.preferredContentSize = CGSizeMake(900, 620);
    __weak typeof(self) weakSelf = self;
    popup.onDirectURL = ^(NSURL* directURL, NSDictionary<NSString *, NSString *> *headers) {
        __strong typeof(weakSelf) self = weakSelf;
        if (self) [self streamOrDownloadGame:directURL headers:headers];
    };
    [self presentViewController:popup animated:YES completion:^{
        [popup loadShareURL:url];
    }];
}

// Install as it downloads when the server can send parts of the file: the
// image is read in ranges and only the game's files are written, so the
// phone needs room for the installed game (about 7 GB) rather than the image
// and the game together (about 16 GB). The app has to stay open for it. A
// server that cannot send ranges gets the ordinary background download.
- (void)streamOrDownloadGame:(NSURL*)url headers:(NSDictionary<NSString *, NSString *> *)headers
{
    if (g_started.load() || g_installing.load()) return;
    _launcher.hidden = NO;
    _status.text = PESTr(@"กำลังตรวจว่าเซิร์ฟเวอร์รองรับการติดตั้งระหว่างดาวน์โหลดไหม…");
    _downloadMainButton.enabled = NO;
    _downloadURLButton.enabled = NO;
    _downloadBackupButton.enabled = NO;
    NSDictionary<NSString *, NSString *> *sent = headers ?: @{};
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        uint64_t size = 0;
        std::string why;
        const bool ranges = ios::remote::Probe(url, sent, size, why);
        if (ranges)
            LOGI("ios: %s sends ranges (%.2f GB): installing while downloading", url.host.UTF8String ?: "?", size / 1e9);
        else
            LOGI("ios: %s cannot send ranges (%s): downloading the image first", url.host.UTF8String ?: "?", why.c_str());
        const std::string name = ranges ? ios::remote::Register(url, sent, size) : std::string();
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) self = weakSelf;
            if (!self) return;
            if (ranges) [self installStreaming:name];
            else [self startGameDownload:url headers:sent];
        });
    });
}

- (void)installStreaming:(const std::string&)name
{
    if (g_started.load() || g_installing.load()) return;
    g_installFailed.store(false);
    g_installing.store(true);
    {
        std::lock_guard lock(g_installLock);
        g_installText = "กำลังดาวน์โหลดและติดตั้งไปพร้อมกัน · เปิดแอปค้างไว้จนเสร็จ";
    }
    _status.text = PESTr(@"กำลังดาวน์โหลดและติดตั้งไปพร้อมกัน · เปิดแอปค้างไว้จนเสร็จ (จอจะไม่ดับเอง)");
    _downloadProgress.progress = 0.0f;
    _downloadStatus.hidden = NO;
    _downloadStatus.text = PESTr(@"กำลังเริ่ม…");
    [_downloadPanel bringSubviewToFront:_downloadStatus];
    [UIApplication.sharedApplication setIdleTimerDisabled:YES];
    // A few seconds more if the player switches away: enough to finish the
    // piece being written. The rest carries on from there next time.
    __block UIBackgroundTaskIdentifier backgroundTask = UIBackgroundTaskInvalid;
    backgroundTask = [UIApplication.sharedApplication
        beginBackgroundTaskWithName:@"PES2018 install" expirationHandler:^{
            install::CancelInstall();
            [UIApplication.sharedApplication endBackgroundTask:backgroundTask];
            backgroundTask = UIBackgroundTaskInvalid;
        }];
    void (^endBackground)(void) = ^{
        if (backgroundTask == UIBackgroundTaskInvalid) return;
        [UIApplication.sharedApplication endBackgroundTask:backgroundTask];
        backgroundTask = UIBackgroundTaskInvalid;
    };
    __strong typeof(self) strongSelf = self;
    std::thread([name, strongSelf, endBackground] {
        std::string errorText;
        const bool ok = install::InstallFrom(name, errorText, &InstallReport, nullptr);
        if (!ok)
        {
            std::lock_guard lock(g_installLock);
            g_installText = errorText == "cancelled"
                ? std::string("หยุดติดตั้งเพราะออกจากแอป · กดดาวน์โหลดลิงก์เดิมอีกครั้งเพื่อทำต่อจากที่ค้างไว้")
                : std::string("ดาวน์โหลดและติดตั้งไม่สำเร็จ: ") + errorText +
                  " · กดดาวน์โหลดอีกครั้งเพื่อทำต่อจากที่ค้างไว้";
        }
        g_installing.store(false);
        if (!ok) g_installFailed.store(true);
        dispatch_async(dispatch_get_main_queue(), ^{
            [UIApplication.sharedApplication setIdleTimerDisabled:NO];
            endBackground();
            strongSelf->_status.text = ok ? PESTr(@"ดาวน์โหลดและติดตั้งเกมสำเร็จ · กดเริ่มเกมได้เลย")
                                          : [NSString stringWithUTF8String:g_installText.c_str()];
            strongSelf->_downloadMainButton.enabled = YES;
            strongSelf->_downloadURLButton.enabled = YES;
            strongSelf->_downloadBackupButton.enabled = YES;
            [strongSelf startWhenFilesAreThere];
        });
    }).detach();
}

- (void)startGameDownload:(NSURL*)url
{
    [self startGameDownload:url headers:@{}];
}

- (void)startGameDownload:(NSURL*)url headers:(NSDictionary<NSString *, NSString *> *)headers
{
    if (g_started.load() || g_installing.load()) return;
    if (!_downloadManager) _downloadManager = [PESDownloadManager sharedManager];
    _launcher.hidden = NO;
    _status.text = PESTr(@"กำลังเชื่อมต่อเซิร์ฟเวอร์…");
    _downloadProgress.progress = 0;
    _downloadMainButton.enabled = NO;
    _downloadURLButton.enabled = NO;
    _downloadBackupButton.enabled = NO;
    [_downloadManager startURL:url headers:headers ?: @{} progress:^(int64_t received, int64_t expected, double speed) {
        double mb = double(received) / (1024.0 * 1024.0);
        double mbps = speed / (1024.0 * 1024.0);
        self->_pauseButton.enabled = self->_downloadManager.isRunning && !self->_downloadManager.isPaused;
        self->_resumeButton.enabled = self->_downloadManager.isPaused && !self->_downloadManager.isRunning;
        self->_cancelButton.enabled = YES;
        if (expected > 0) {
            double percent = 100.0 * double(received) / double(expected);
            self->_downloadProgress.progress = (float)std::max(0.0, std::min(1.0, double(received) / double(expected)));
            const double remaining = speed > 0 ? double(expected - received) / speed : 0;
            self->_downloadStatus.text = [NSString stringWithFormat:PESTr(@"%.1f%%  ·  %.2f / %.2f GB  ·  %.2f MB/s  ·  เหลือ %.0f วินาที"),
                percent, double(received) / 1e9, double(expected) / 1e9, mbps, remaining];
        } else {
            self->_downloadStatus.text = [NSString stringWithFormat:PESTr(@"กำลังดาวน์โหลด %.1f MB  ·  %.2f MB/s"), mb, mbps];
        }
    } completion:^(NSURL* fileURL, NSString* sha256, NSError* error) {
        if (error || !fileURL) {
            self->_status.text = [NSString stringWithFormat:PESTr(@"ดาวน์โหลดไม่สำเร็จ\n%@"), error.localizedDescription ?: PESTr(@"ไม่พบไฟล์ที่ดาวน์โหลด")];
            self->_downloadMainButton.enabled = YES;
            self->_downloadURLButton.enabled = YES;
            self->_downloadBackupButton.enabled = YES;
            self->_pauseButton.enabled = NO;
            self->_resumeButton.enabled = NO;
            self->_cancelButton.enabled = NO;
            return;
        }
        self->_downloadMainButton.enabled = YES;
        self->_downloadURLButton.enabled = YES;
        self->_downloadBackupButton.enabled = YES;
        self->_pauseButton.enabled = NO;
        self->_resumeButton.enabled = NO;
        self->_cancelButton.enabled = NO;
        self->_downloadProgress.progress = 0.0f;
        self->_downloadStatus.hidden = NO;
        self->_downloadStatus.text = PESTr(@"ดาวน์โหลดเสร็จแล้ว · กำลังเตรียมติดตั้ง ISO…");
        [self->_downloadPanel bringSubviewToFront:self->_downloadStatus];
        g_installFailed.store(false);
        g_installing.store(true);
        const std::string image = fileURL.path.UTF8String ?: "";
        __strong typeof(self) strongSelf = self;
        std::thread([image, strongSelf] {
            std::string errorText;
            LOGI("ios: installing downloaded ISO %s", image.c_str());
            const bool ok = install::InstallFrom(image, errorText, &InstallReport, nullptr);
            if (ok) {
                LOGI("ios: downloaded ISO passed installer validation");
                RemoveInstalledDiscImage(image);
            } else {
                std::lock_guard lock(g_installLock);
                g_installText = std::string("ติดตั้งจากไฟล์ดาวน์โหลดไม่สำเร็จ: ") + errorText;
            }
            g_installing.store(false);
            if (!ok) g_installFailed.store(true);
            dispatch_async(dispatch_get_main_queue(), ^{
                strongSelf->_status.text = ok ? PESTr(@"ตรวจสอบและติดตั้งเกมสำเร็จ · กลับไปกดเริ่มเกมได้เลย")
                                        : [NSString stringWithUTF8String:g_installText.c_str()];
                strongSelf->_downloadMainButton.enabled = YES;
                strongSelf->_downloadURLButton.enabled = YES;
                strongSelf->_downloadBackupButton.enabled = YES;
                [strongSelf startWhenFilesAreThere];
            });
        }).detach();
    }];
}

- (void)showDownloadControls
{
    if (!_downloadManager) return;
    UIAlertController* alert = [UIAlertController alertControllerWithTitle:PESTr(@"ควบคุมการดาวน์โหลด")
        message:(_downloadManager.isPaused ? PESTr(@"ดาวน์โหลดถูกพักไว้") : PESTr(@"กำลังดาวน์โหลด PES 2018"))
        preferredStyle:UIAlertControllerStyleActionSheet];
    if (_downloadManager.isPaused && _downloadManager.isRunning) {
        // Resume data is still being produced; do not offer Resume until pause completes.
        alert.message = PESTr(@"กำลังพักดาวน์โหลดและบันทึกข้อมูลสำหรับดาวน์โหลดต่อ…");
    } else if (_downloadManager.isPaused) {
        [alert addAction:[UIAlertAction actionWithTitle:PESTr(@"ดาวน์โหลดต่อ") style:UIAlertActionStyleDefault handler:^(UIAlertAction*) {
            [self->_downloadManager resume];
            if (self->_downloadManager.isRunning) {
                self->_status.text = PESTr(@"กำลังดาวน์โหลดต่อ…");
                [self->_downloadControlsButton setTitle:PESTr(@"พัก / ยกเลิกดาวน์โหลด") forState:UIControlStateNormal];
            } else {
                self->_status.text = PESTr(@"ไม่สามารถดาวน์โหลดต่อได้ ข้อมูล Resume อาจหมดอายุหรือเซิร์ฟเวอร์ไม่รองรับ");
            }
        }]];
    } else if (_downloadManager.isRunning) {
        [alert addAction:[UIAlertAction actionWithTitle:PESTr(@"พักดาวน์โหลด") style:UIAlertActionStyleDefault handler:^(UIAlertAction*) {
            [self->_downloadManager pause];
            self->_status.text = PESTr(@"กำลังพักดาวน์โหลด…");
            [self->_downloadControlsButton setTitle:PESTr(@"ดาวน์โหลดต่อ / ยกเลิก") forState:UIControlStateNormal];
        }]];
    }
    [alert addAction:[UIAlertAction actionWithTitle:PESTr(@"ยกเลิกดาวน์โหลด") style:UIAlertActionStyleDestructive handler:^(UIAlertAction*) {
        [self->_downloadManager cancel];
        self->_downloadControlsButton.hidden = YES;
        self->_status.text = PESTr(@"ยกเลิกการดาวน์โหลดแล้ว");
        self->_status.hidden = NO;
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:PESTr(@"ปิด") style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (NSArray<NSDictionary*>*)launcherSettingItemsForCategory:(NSString*)category
{
    NSArray<NSDictionary*>* items = @[];
    NSString* heading = PESTr(@"การตั้งค่า");
    if ([category isEqualToString:@"display"]) {
        heading = PESTr(@"การแสดงผล");
        items = @[
            @{@"key":@"resolution", @"title":PESTr(@"ความละเอียด"), @"options":@[
                @{@"title":PESTr(@"ประหยัด · 960 × 540"), @"value":@"performance"},
                @{@"title":@"Native · 1280 × 720", @"value":@"native"},
                @{@"title":@"Sharp · 720p + FSR", @"value":@"sharp"},
                @{@"title":@"Supersampling 1.25× · 900p + FSR", @"value":@"ss125"},
                @{@"title":@"Sharp · 1080p + FSR", @"value":@"fsr1080"},
                @{@"title":PESTr(@"คมสุด · 1350p + FSR (แรม 8 GB ขึ้นไป)"), @"value":@"fsr1350"}]},
            @{@"key":@"widescreen", @"title":PESTr(@"อัตราส่วนเต็มจอ"), @"options":@[
                @{@"title":PESTr(@"เปิด"), @"value":@YES}, @{@"title":PESTr(@"ปิด"), @"value":@NO}]},
            @{@"key":@"app_language", @"title":PESTr(@"ภาษา / Language"), @"options":@[
                @{@"title":PESTr(@"ภาษาไทย"), @"value":@"th"}, @{@"title":@"English", @"value":@"en"}]},
            @{@"key":@"chat_in_match", @"title":PESTr(@"แชทในเกม 💬"), @"options":@[
                @{@"title":PESTr(@"เปิด"), @"value":@YES}, @{@"title":PESTr(@"ปิด"), @"value":@NO}]},
            @{@"key":@"chat_match_banner", @"title":PESTr(@"แจ้งเตือนแชทระหว่างเตะ"), @"options":@[
                @{@"title":PESTr(@"เปิด"), @"value":@YES}, @{@"title":PESTr(@"ปิด"), @"value":@NO}]}
        ];
    } else if ([category isEqualToString:@"graphics"]) {
        heading = PESTr(@"กราฟิก");
        items = @[
            @{@"key":@"aa_level", @"title":@"Anti-aliasing", @"options":@[
                @{@"title":PESTr(@"ปิด"), @"value":@"off"}, @{@"title":@"2×", @"value":@"on"},
                @{@"title":@"4×", @"value":@"4"}]},
            @{@"key":@"fxaa", @"title":PESTr(@"FXAA ลบขอบหยักเพิ่ม (ใช้คู่กับ 4× ได้)"), @"options":@[
                @{@"title":PESTr(@"เปิด"), @"value":@YES}, @{@"title":PESTr(@"ปิด"), @"value":@NO}]},
            @{@"key":@"shadow_quality", @"title":PESTr(@"คุณภาพเงา"), @"options":@[
                @{@"title":PESTr(@"ปกติ"), @"value":@"normal"}, @{@"title":PESTr(@"คมพิเศษ · กินแรงขึ้น"), @"value":@"sharp"}]},
            @{@"key":@"texture_detail", @"title":PESTr(@"พื้นผิวระยะไกล"), @"options":@[
                @{@"title":PESTr(@"ปกติ"), @"value":@"normal"}, @{@"title":PESTr(@"คมขึ้น"), @"value":@"sharp"},
                @{@"title":PESTr(@"คมมาก"), @"value":@"ultra"}]},
            @{@"key":@"dynamic_res", @"title":PESTr(@"ปรับความละเอียดอัตโนมัติ"), @"options":@[
                @{@"title":PESTr(@"เปิด"), @"value":@YES}, @{@"title":PESTr(@"ปิด"), @"value":@NO}]},
            @{@"key":@"crowd", @"title":PESTr(@"ผู้ชมในสนาม"), @"options":@[
                @{@"title":PESTr(@"เต็ม"), @"value":@YES}, @{@"title":PESTr(@"ลดจำนวน · ครึ่งหนึ่ง"), @"value":@"reduced"},
                @{@"title":PESTr(@"ปิด · เพิ่มประสิทธิภาพ"), @"value":@NO}]},
            @{@"key":@"aniso", @"title":@"Texture filtering", @"options":@[
                @{@"title":@"4×", @"value":@"4"}, @{@"title":@"8×", @"value":@"8"},
                @{@"title":@"16×", @"value":@"16"}]},
            @{@"key":@"fsr_sharpness", @"title":PESTr(@"ความคมชัด FSR"), @"options":@[
                @{@"title":PESTr(@"นุ่ม"), @"value":@"0.8"}, @{@"title":PESTr(@"ปานกลาง"), @"value":@"0.4"},
                @{@"title":PESTr(@"คม"), @"value":@"0.2"}, @{@"title":PESTr(@"คมสูงสุด"), @"value":@"0"}]},
            @{@"key":@"colour", @"title":PESTr(@"สี"), @"options":@[
                @{@"title":PESTr(@"ธรรมชาติ"), @"value":@"natural"}, @{@"title":PESTr(@"สด"), @"value":@"vivid"},
                @{@"title":PESTr(@"สดมาก"), @"value":@"extra"}]},
            @{@"key":@"brightness", @"title":PESTr(@"ความสว่าง"), @"options":@[
                @{@"title":PESTr(@"มืดลง"), @"value":@"darker"}, @{@"title":PESTr(@"ปกติ"), @"value":@"normal"},
                @{@"title":PESTr(@"สว่างขึ้น"), @"value":@"brighter"}]},
            @{@"key":@"ball_size", @"title":PESTr(@"ขนาดลูกฟุตบอล"), @"options":@[
                @{@"title":PESTr(@"ปกติ"), @"value":@"1"}, @{@"title":PESTr(@"ใหญ่"), @"value":@"1.25"},
                @{@"title":PESTr(@"ใหญ่ขึ้น"), @"value":@"1.5"}, @{@"title":PESTr(@"ใหญ่มาก"), @"value":@"2"}]},
            @{@"key":@"astc", @"title":PESTr(@"บีบอัด Texture"), @"options":@[
                @{@"title":PESTr(@"เปิด"), @"value":@YES}, @{@"title":PESTr(@"ปิด"), @"value":@NO}]}
        ];
    } else if ([category isEqualToString:@"performance"]) {
        heading = PESTr(@"ประสิทธิภาพ");
        items = @[
            @{@"key":@"quality_preset", @"title":PESTr(@"พรีเซ็ตคุณภาพกราฟิก"), @"options":@[
                @{@"title":PESTr(@"ต่ำ · เครื่องสเปกไม่แรง"), @"value":@"low"},
                @{@"title":PESTr(@"กลาง · สมดุล"), @"value":@"medium"},
                @{@"title":PESTr(@"สูง · เน้นภาพสวย"), @"value":@"high"},
                @{@"title":PESTr(@"กำหนดเอง"), @"value":@"custom"}]},
            @{@"key":@"framerate", @"title":PESTr(@"อัตราเฟรม"), @"options":@[
                @{@"title":PESTr(@"60 FPS · ลื่นไหล"), @"value":@"60"},
                @{@"title":PESTr(@"30 FPS · ประหยัดแบต เย็นที่สุด"), @"value":@"30"},
                @{@"title":PESTr(@"30 FPS + สร้างเฟรมเพิ่ม · ภาพลื่นแบบ 60"), @"value":@"30fg"}]},
            @{@"key":@"memory_saver", @"title":PESTr(@"ประหยัดแรม (เปิดเกมใหม่จึงมีผล)"), @"options":@[
                @{@"title":PESTr(@"อัตโนมัติ · เปิดเองในเครื่องแรมน้อย"), @"value":@NO},
                @{@"title":PESTr(@"เปิดเสมอ"), @"value":@YES}]},
            @{@"key":@"thermal_protection", @"title":PESTr(@"ระบบป้องกันความร้อนอัตโนมัติ"), @"options":@[
                @{@"title":PESTr(@"เปิด · ลดภาระเมื่อเครื่องร้อน"), @"value":@YES},
                @{@"title":PESTr(@"ปิด · ใช้ค่ากราฟิกตามปกติ"), @"value":@NO}]},
            @{@"key":@"online_probe", @"title":PESTr(@"ทดสอบออนไลน์ (เก็บ log)"), @"options":@[
                @{@"title":PESTr(@"ปิด · เล่นปกติ"), @"value":@NO},
                @{@"title":PESTr(@"เปิด · ให้เกมลองต่อเซิร์ฟเวอร์ แล้วเก็บ log"), @"value":@YES}]},
            @{@"key":@"hud_fps", @"title":PESTr(@"แสดง FPS"), @"options":@[
                @{@"title":PESTr(@"เปิด"), @"value":@YES}, @{@"title":PESTr(@"ปิด"), @"value":@NO}]},
            @{@"key":@"show_fps", @"title":PESTr(@"แสดง HUD"), @"options":@[
                @{@"title":PESTr(@"เปิด"), @"value":@YES}, @{@"title":PESTr(@"ปิด"), @"value":@NO}]},
            @{@"key":@"show_ball", @"title":PESTr(@"ปุ่มลูกบอลลอย ⚽"), @"options":@[
                @{@"title":PESTr(@"เปิด · แสดงระหว่างเล่น"), @"value":@YES}, @{@"title":PESTr(@"ปิด · ซ่อนลูกบอล"), @"value":@NO}]},
            @{@"key":@"fps_top_right", @"title":PESTr(@"ตำแหน่งตัวเลข FPS"), @"options":@[
                @{@"title":PESTr(@"มุมซ้ายบน"), @"value":@NO}, @{@"title":PESTr(@"มุมขวาบน"), @"value":@YES}]},
            @{@"key":@"hud_fps_size", @"title":PESTr(@"ขนาดตัวอักษร FPS"), @"options":@[
                @{@"title":PESTr(@"เล็ก 10"), @"value":@10}, @{@"title":PESTr(@"ปกติ 11"), @"value":@11},
                @{@"title":PESTr(@"ใหญ่ 12"), @"value":@12}, @{@"title":PESTr(@"ใหญ่สุด 13"), @"value":@13}]},
            @{@"key":@"hud_thermal_thickness", @"title":PESTr(@"ความหนาแถบความร้อน"), @"options":@[
                @{@"title":PESTr(@"บาง 2"), @"value":@2}, @{@"title":PESTr(@"ปกติ 5"), @"value":@5},
                @{@"title":PESTr(@"หนา 8"), @"value":@8}, @{@"title":PESTr(@"หนามาก 11"), @"value":@11}]},
            @{@"key":@"hud_scale", @"title":PESTr(@"ขนาดกรอบ HUD"), @"options":@[
                @{@"title":PESTr(@"เล็กมาก 50%"), @"value":@"0.5"}, @{@"title":PESTr(@"เล็ก 65%"), @"value":@"0.65"},
                @{@"title":PESTr(@"กลาง 75%"), @"value":@"0.75"}, @{@"title":PESTr(@"ใหญ่ 100%"), @"value":@"1.0"}]},
            @{@"key":@"hud_alpha", @"title":PESTr(@"ความทึบ HUD"), @"options":@[
                @{@"title":PESTr(@"จางมาก 30%"), @"value":@"0.3"}, @{@"title":PESTr(@"จาง 50%"), @"value":@"0.5"},
                @{@"title":PESTr(@"ปกติ 70%"), @"value":@"0.7"}, @{@"title":PESTr(@"ทึบ 100%"), @"value":@"1.0"}]}
        ];
    } else {
        heading = PESTr(@"การควบคุม");
        items = @[
            @{@"key":@"manual_pass", @"title":PESTr(@"ส่งบอลแบบกำหนดทิศทาง"), @"options":@[
                @{@"title":PESTr(@"เปิด"), @"value":@YES}, @{@"title":PESTr(@"ปิด"), @"value":@NO}]},
            @{@"key":@"full_pad", @"title":PESTr(@"แสดงปุ่มควบคุมเต็มรูปแบบ"), @"options":@[
                @{@"title":PESTr(@"เปิด"), @"value":@YES}, @{@"title":PESTr(@"ปิด"), @"value":@NO}]},
            @{@"key":@"pad_player2", @"title":PESTr(@"เล่น 2 คน (ปุ่มบนจอ + จอย)"), @"options":@[
                @{@"title":PESTr(@"ปิด · จอยแทนปุ่มบนจอ"), @"value":@NO},
                @{@"title":PESTr(@"เปิด · จอยเป็นผู้เล่น 2"), @"value":@YES}]},
            @{@"key":@"pause_on_leave", @"title":PESTr(@"พักเกมเมื่อสลับแอป"), @"options":@[
                @{@"title":PESTr(@"เปิด"), @"value":@YES}, @{@"title":PESTr(@"ปิด"), @"value":@NO}]}
        ];
    }

    return items;
}

// Moving between two settings pages: closing one and opening the next slid
// the launcher into view between them. Cover the screen with a picture of the
// old page, swap the pages underneath without animation, then fade it out.
// The launcher changes shape when the game is installed, a key is added and
// so on. Cross-fade into the new layout instead of jumping to it.
- (void)relayoutSmoothly
{
    [self.view setNeedsLayout];
    if (!_launcher || _launcher.hidden || !self.view.window) return;
    [UIView transitionWithView:_launcher duration:0.28
        options:UIViewAnimationOptionTransitionCrossDissolve | UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionAllowAnimatedContent
        animations:^{ [self.view layoutIfNeeded]; } completion:nil];
}

- (void)swapPage:(UIViewController*)page to:(void (^)(void))next
{
    UIWindow* window = self.view.window;
    UIView* cover = [page.view snapshotViewAfterScreenUpdates:NO];
    if (cover && window) { cover.frame = window.bounds; [window addSubview:cover]; }
    [page dismissViewControllerAnimated:NO completion:^{
        self->_swappingPage = true;
        next();
        self->_swappingPage = false;
        [UIView animateWithDuration:0.25 delay:0 options:UIViewAnimationOptionCurveEaseOut
            animations:^{ cover.alpha = 0; } completion:^(BOOL) { [cover removeFromSuperview]; }];
    }];
}

- (void)showLauncherSettings
{
    UIViewController* page = [UIViewController new];
    page.modalPresentationStyle = UIModalPresentationOverFullScreen;
    page.modalTransitionStyle = UIModalTransitionStyleCrossDissolve;
    PESGlassPage(page.view, _poster.image); page.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    const CGFloat scale = MIN(1.12, MAX(0.86, MIN(self.view.bounds.size.width, self.view.bounds.size.height) / 390.0));
    _settingsController = page;
    UIStackView* root = [UIStackView new];
    root.axis = UILayoutConstraintAxisVertical; root.spacing = 8 * scale; root.translatesAutoresizingMaskIntoConstraints = NO;
    [page.view addSubview:root];
    [NSLayoutConstraint activateConstraints:@[
        [root.leadingAnchor constraintEqualToAnchor:page.view.safeAreaLayoutGuide.leadingAnchor constant:16],
        [root.trailingAnchor constraintEqualToAnchor:page.view.safeAreaLayoutGuide.trailingAnchor constant:-16],
        [root.topAnchor constraintEqualToAnchor:page.view.safeAreaLayoutGuide.topAnchor constant:10],
        [root.bottomAnchor constraintEqualToAnchor:page.view.safeAreaLayoutGuide.bottomAnchor constant:-10]
    ]];
    UILabel* title = [UILabel new]; title.text = PESTr(@"การตั้งค่า PES 2018");
    title.font = [UIFont systemFontOfSize:23 * scale weight:UIFontWeightBold]; title.textColor = UIColor.labelColor;
    [root addArrangedSubview:title];
    UILabel* hint = [UILabel new]; hint.text = PESTr(@"ปรับทุกหมวดได้ในหน้าเดียว · แตะรายการเพื่อเลือกค่า");
    hint.font = [UIFont systemFontOfSize:13 * scale]; hint.textColor = UIColor.secondaryLabelColor;
    [root addArrangedSubview:hint];
    UIScrollView* scroll = [UIScrollView new]; scroll.translatesAutoresizingMaskIntoConstraints = NO; scroll.alwaysBounceVertical = YES;
    [root addArrangedSubview:scroll];
    UIStackView* rows = [UIStackView new]; rows.axis = UILayoutConstraintAxisVertical; rows.spacing = 7;
    rows.translatesAutoresizingMaskIntoConstraints = NO; [scroll addSubview:rows];
    [NSLayoutConstraint activateConstraints:@[
        [rows.leadingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.leadingAnchor],
        [rows.trailingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.trailingAnchor],
        [rows.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor],
        [rows.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor],
        [rows.widthAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.widthAnchor]
    ]];
    NSArray* categories = @[
        @{@"title":PESTr(@"การแสดงผล"), @"key":@"display"},
        @{@"title":PESTr(@"กราฟิก"), @"key":@"graphics"},
        @{@"title":PESTr(@"ประสิทธิภาพ"), @"key":@"performance"},
        @{@"title":PESTr(@"การควบคุม"), @"key":@"controls"}
    ];
    for (NSDictionary* category in categories) {
        UILabel* section = [UILabel new]; section.text = category[@"title"];
        section.font = [UIFont systemFontOfSize:17 * scale weight:UIFontWeightBold];
        section.textColor = PESLime();
        [rows addArrangedSubview:section];
        for (NSDictionary* item in [self launcherSettingItemsForCategory:category[@"key"]]) {
            id current = [NSUserDefaults.standardUserDefaults objectForKey:item[@"key"]];
            NSString* selectedTitle = PESTr(@"ยังไม่กำหนด");
            for (NSDictionary* option in item[@"options"])
                if (current && [current isEqual:option[@"value"]]) { selectedTitle = option[@"title"]; break; }
            UIButton* button = [UIButton buttonWithType:UIButtonTypeSystem];
            button.accessibilityIdentifier = item[@"key"];
            button.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
            button.backgroundColor = PESCardBG();
            button.layer.cornerRadius = 15;
            button.contentEdgeInsets = UIEdgeInsetsMake(8 * scale, 12, 8 * scale, 12);
            button.titleLabel.numberOfLines = 2;
            button.titleLabel.font = [UIFont systemFontOfSize:14 * scale weight:UIFontWeightMedium];
            [button setTitle:[NSString stringWithFormat:PESTr(@"%@\nปัจจุบัน: %@   ›"), item[@"title"], selectedTitle] forState:UIControlStateNormal];
            [button setTitleColor:UIColor.labelColor forState:UIControlStateNormal];
            [button addAction:[UIAction actionWithHandler:^(__kindof UIAction* action) {
                UIAlertController* picker = [UIAlertController alertControllerWithTitle:item[@"title"]
                    message:PESTr(@"เลือกค่าที่ต้องการ") preferredStyle:UIAlertControllerStyleActionSheet];
                for (NSDictionary* option in item[@"options"]) {
                    NSString* optionTitle = option[@"title"];
                    id optionValue = option[@"value"];
                    [picker addAction:[UIAlertAction actionWithTitle:optionTitle style:UIAlertActionStyleDefault handler:^(UIAlertAction* choice) {
                        [self applyLauncherSettingValue:optionValue item:item category:category[@"key"]];
                        // A preset can change several settings at once. Refresh every
                        // visible row from defaults without dismissing or rebuilding the page.
                        NSUserDefaults* updatedDefaults = NSUserDefaults.standardUserDefaults;
                        for (NSDictionary* refreshCategory in categories) {
                            for (NSDictionary* refreshItem in [self launcherSettingItemsForCategory:refreshCategory[@"key"]]) {
                                id refreshedValue = [updatedDefaults objectForKey:refreshItem[@"key"]];
                                NSString* refreshedTitle = PESTr(@"ยังไม่กำหนด");
                                for (NSDictionary* refreshedOption in refreshItem[@"options"]) {
                                    if (refreshedValue && [refreshedValue isEqual:refreshedOption[@"value"]]) {
                                        refreshedTitle = refreshedOption[@"title"];
                                        break;
                                    }
                                }
                                for (UIView* candidate in rows.arrangedSubviews) {
                                    if (![candidate isKindOfClass:UIButton.class]) continue;
                                    UIButton* visibleRow = (UIButton*)candidate;
                                    if ([visibleRow.accessibilityIdentifier isEqualToString:refreshItem[@"key"]]) {
                                        [visibleRow setTitle:[NSString stringWithFormat:PESTr(@"%@\nปัจจุบัน: %@   ›"),
                                            refreshItem[@"title"], refreshedTitle] forState:UIControlStateNormal];
                                        break;
                                    }
                                }
                            }
                        }
                    }]];
                }
                [picker addAction:[UIAlertAction actionWithTitle:PESTr(@"ยกเลิก") style:UIAlertActionStyleCancel handler:nil]];
                if (picker.popoverPresentationController) {
                    picker.popoverPresentationController.sourceView = button;
                    picker.popoverPresentationController.sourceRect = button.bounds;
                }
                [page presentViewController:picker animated:YES completion:nil];
            }] forControlEvents:UIControlEventTouchUpInside];
            [rows addArrangedSubview:button];
            [button.heightAnchor constraintGreaterThanOrEqualToConstant:48 * scale].active = YES;
        }
    }
    UIButton* close = [UIButton buttonWithType:UIButtonTypeSystem];
    [close setTitle:PESTr(@"ปิด") forState:UIControlStateNormal];
    [close setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    PESStyleClose(close);
    [close.heightAnchor constraintEqualToConstant:42].active = YES;
    [close addAction:[UIAction actionWithHandler:^(__kindof UIAction* action) {
        [page dismissViewControllerAnimated:YES completion:nil];
    }] forControlEvents:UIControlEventTouchUpInside];
    [root addArrangedSubview:close];
    [self presentViewController:page animated:!_swappingPage completion:nil];
}

- (void)showLauncherSettingsCategory:(NSString*)category
{
    NSArray<NSDictionary*>* items = @[];
    NSString* heading = PESTr(@"การตั้งค่า");
    if ([category isEqualToString:@"display"]) {
        heading = PESTr(@"การแสดงผล");
        items = @[
            @{@"key":@"resolution", @"title":PESTr(@"ความละเอียด"), @"options":@[
                @{@"title":PESTr(@"ประหยัด · 960 × 540"), @"value":@"performance"},
                @{@"title":@"Native · 1280 × 720", @"value":@"native"},
                @{@"title":@"Sharp · 720p + FSR", @"value":@"sharp"},
                @{@"title":@"Supersampling 1.25× · 900p + FSR", @"value":@"ss125"},
                @{@"title":@"Sharp · 1080p + FSR", @"value":@"fsr1080"},
                @{@"title":PESTr(@"คมสุด · 1350p + FSR (แรม 8 GB ขึ้นไป)"), @"value":@"fsr1350"}]},
            @{@"key":@"widescreen", @"title":PESTr(@"อัตราส่วนเต็มจอ"), @"options":@[
                @{@"title":PESTr(@"เปิด"), @"value":@YES}, @{@"title":PESTr(@"ปิด"), @"value":@NO}]},
            @{@"key":@"app_language", @"title":PESTr(@"ภาษา / Language"), @"options":@[
                @{@"title":PESTr(@"ภาษาไทย"), @"value":@"th"}, @{@"title":@"English", @"value":@"en"}]},
            @{@"key":@"chat_in_match", @"title":PESTr(@"แชทในเกม 💬"), @"options":@[
                @{@"title":PESTr(@"เปิด"), @"value":@YES}, @{@"title":PESTr(@"ปิด"), @"value":@NO}]},
            @{@"key":@"chat_match_banner", @"title":PESTr(@"แจ้งเตือนแชทระหว่างเตะ"), @"options":@[
                @{@"title":PESTr(@"เปิด"), @"value":@YES}, @{@"title":PESTr(@"ปิด"), @"value":@NO}]}
        ];
    } else if ([category isEqualToString:@"graphics"]) {
        heading = PESTr(@"กราฟิก");
        items = @[
            @{@"key":@"aa_level", @"title":@"Anti-aliasing", @"options":@[
                @{@"title":PESTr(@"ปิด"), @"value":@"off"}, @{@"title":@"2×", @"value":@"on"},
                @{@"title":@"4×", @"value":@"4"}]},
            @{@"key":@"fxaa", @"title":PESTr(@"FXAA ลบขอบหยักเพิ่ม (ใช้คู่กับ 4× ได้)"), @"options":@[
                @{@"title":PESTr(@"เปิด"), @"value":@YES}, @{@"title":PESTr(@"ปิด"), @"value":@NO}]},
            @{@"key":@"shadow_quality", @"title":PESTr(@"คุณภาพเงา"), @"options":@[
                @{@"title":PESTr(@"ปกติ"), @"value":@"normal"}, @{@"title":PESTr(@"คมพิเศษ · กินแรงขึ้น"), @"value":@"sharp"}]},
            @{@"key":@"texture_detail", @"title":PESTr(@"พื้นผิวระยะไกล"), @"options":@[
                @{@"title":PESTr(@"ปกติ"), @"value":@"normal"}, @{@"title":PESTr(@"คมขึ้น"), @"value":@"sharp"},
                @{@"title":PESTr(@"คมมาก"), @"value":@"ultra"}]},
            @{@"key":@"dynamic_res", @"title":PESTr(@"ปรับความละเอียดอัตโนมัติ"), @"options":@[
                @{@"title":PESTr(@"เปิด"), @"value":@YES}, @{@"title":PESTr(@"ปิด"), @"value":@NO}]},
            @{@"key":@"crowd", @"title":PESTr(@"ผู้ชมในสนาม"), @"options":@[
                @{@"title":PESTr(@"เต็ม"), @"value":@YES}, @{@"title":PESTr(@"ลดจำนวน · ครึ่งหนึ่ง"), @"value":@"reduced"},
                @{@"title":PESTr(@"ปิด · เพิ่มประสิทธิภาพ"), @"value":@NO}]},
            @{@"key":@"aniso", @"title":@"Texture filtering", @"options":@[
                @{@"title":@"4×", @"value":@"4"}, @{@"title":@"8×", @"value":@"8"},
                @{@"title":@"16×", @"value":@"16"}]},
            @{@"key":@"fsr_sharpness", @"title":PESTr(@"ความคมชัด FSR"), @"options":@[
                @{@"title":PESTr(@"นุ่ม"), @"value":@"0.8"}, @{@"title":PESTr(@"ปานกลาง"), @"value":@"0.4"},
                @{@"title":PESTr(@"คม"), @"value":@"0.2"}, @{@"title":PESTr(@"คมสูงสุด"), @"value":@"0"}]},
            @{@"key":@"colour", @"title":PESTr(@"สี"), @"options":@[
                @{@"title":PESTr(@"ธรรมชาติ"), @"value":@"natural"}, @{@"title":PESTr(@"สด"), @"value":@"vivid"},
                @{@"title":PESTr(@"สดมาก"), @"value":@"extra"}]},
            @{@"key":@"brightness", @"title":PESTr(@"ความสว่าง"), @"options":@[
                @{@"title":PESTr(@"มืดลง"), @"value":@"darker"}, @{@"title":PESTr(@"ปกติ"), @"value":@"normal"},
                @{@"title":PESTr(@"สว่างขึ้น"), @"value":@"brighter"}]},
            @{@"key":@"ball_size", @"title":PESTr(@"ขนาดลูกฟุตบอล"), @"options":@[
                @{@"title":PESTr(@"ปกติ"), @"value":@"1"}, @{@"title":PESTr(@"ใหญ่"), @"value":@"1.25"},
                @{@"title":PESTr(@"ใหญ่ขึ้น"), @"value":@"1.5"}, @{@"title":PESTr(@"ใหญ่มาก"), @"value":@"2"}]},
            @{@"key":@"astc", @"title":PESTr(@"บีบอัด Texture"), @"options":@[
                @{@"title":PESTr(@"เปิด"), @"value":@YES}, @{@"title":PESTr(@"ปิด"), @"value":@NO}]}
        ];
    } else if ([category isEqualToString:@"performance"]) {
        heading = PESTr(@"ประสิทธิภาพ");
        items = @[
            @{@"key":@"quality_preset", @"title":PESTr(@"พรีเซ็ตคุณภาพกราฟิก"), @"options":@[
                @{@"title":PESTr(@"ต่ำ · เครื่องสเปกไม่แรง"), @"value":@"low"},
                @{@"title":PESTr(@"กลาง · สมดุล"), @"value":@"medium"},
                @{@"title":PESTr(@"สูง · เน้นภาพสวย"), @"value":@"high"},
                @{@"title":PESTr(@"กำหนดเอง"), @"value":@"custom"}]},
            @{@"key":@"framerate", @"title":PESTr(@"อัตราเฟรม"), @"options":@[
                @{@"title":PESTr(@"60 FPS · ลื่นไหล"), @"value":@"60"},
                @{@"title":PESTr(@"30 FPS · ประหยัดแบต เย็นที่สุด"), @"value":@"30"},
                @{@"title":PESTr(@"30 FPS + สร้างเฟรมเพิ่ม · ภาพลื่นแบบ 60"), @"value":@"30fg"}]},
            @{@"key":@"memory_saver", @"title":PESTr(@"ประหยัดแรม (เปิดเกมใหม่จึงมีผล)"), @"options":@[
                @{@"title":PESTr(@"อัตโนมัติ · เปิดเองในเครื่องแรมน้อย"), @"value":@NO},
                @{@"title":PESTr(@"เปิดเสมอ"), @"value":@YES}]},
            @{@"key":@"thermal_protection", @"title":PESTr(@"ระบบป้องกันความร้อนอัตโนมัติ"), @"options":@[
                @{@"title":PESTr(@"เปิด · ลดภาระเมื่อเครื่องร้อน"), @"value":@YES},
                @{@"title":PESTr(@"ปิด · ใช้ค่ากราฟิกตามปกติ"), @"value":@NO}]},
            @{@"key":@"online_probe", @"title":PESTr(@"ทดสอบออนไลน์ (เก็บ log)"), @"options":@[
                @{@"title":PESTr(@"ปิด · เล่นปกติ"), @"value":@NO},
                @{@"title":PESTr(@"เปิด · ให้เกมลองต่อเซิร์ฟเวอร์ แล้วเก็บ log"), @"value":@YES}]},
            @{@"key":@"hud_fps", @"title":PESTr(@"แสดง FPS"), @"options":@[
                @{@"title":PESTr(@"เปิด"), @"value":@YES}, @{@"title":PESTr(@"ปิด"), @"value":@NO}]},
            @{@"key":@"show_fps", @"title":PESTr(@"แสดง HUD"), @"options":@[
                @{@"title":PESTr(@"เปิด"), @"value":@YES}, @{@"title":PESTr(@"ปิด"), @"value":@NO}]},
            @{@"key":@"show_ball", @"title":PESTr(@"ปุ่มลูกบอลลอย ⚽"), @"options":@[
                @{@"title":PESTr(@"เปิด · แสดงระหว่างเล่น"), @"value":@YES}, @{@"title":PESTr(@"ปิด · ซ่อนลูกบอล"), @"value":@NO}]},
            @{@"key":@"fps_top_right", @"title":PESTr(@"ตำแหน่งตัวเลข FPS"), @"options":@[
                @{@"title":PESTr(@"มุมซ้ายบน"), @"value":@NO}, @{@"title":PESTr(@"มุมขวาบน"), @"value":@YES}]},
            @{@"key":@"hud_fps_size", @"title":PESTr(@"ขนาดตัวอักษร FPS"), @"options":@[
                @{@"title":PESTr(@"เล็ก 10"), @"value":@10}, @{@"title":PESTr(@"ปกติ 11"), @"value":@11},
                @{@"title":PESTr(@"ใหญ่ 12"), @"value":@12}, @{@"title":PESTr(@"ใหญ่สุด 13"), @"value":@13}]},
            @{@"key":@"hud_thermal_thickness", @"title":PESTr(@"ความหนาแถบความร้อน"), @"options":@[
                @{@"title":PESTr(@"บาง 2"), @"value":@2}, @{@"title":PESTr(@"ปกติ 5"), @"value":@5},
                @{@"title":PESTr(@"หนา 8"), @"value":@8}, @{@"title":PESTr(@"หนามาก 11"), @"value":@11}]},
            @{@"key":@"hud_scale", @"title":PESTr(@"ขนาดกรอบ HUD"), @"options":@[
                @{@"title":PESTr(@"เล็กมาก 50%"), @"value":@"0.5"}, @{@"title":PESTr(@"เล็ก 65%"), @"value":@"0.65"},
                @{@"title":PESTr(@"กลาง 75%"), @"value":@"0.75"}, @{@"title":PESTr(@"ใหญ่ 100%"), @"value":@"1.0"}]},
            @{@"key":@"hud_alpha", @"title":PESTr(@"ความทึบ HUD"), @"options":@[
                @{@"title":PESTr(@"จางมาก 30%"), @"value":@"0.3"}, @{@"title":PESTr(@"จาง 50%"), @"value":@"0.5"},
                @{@"title":PESTr(@"ปกติ 70%"), @"value":@"0.7"}, @{@"title":PESTr(@"ทึบ 100%"), @"value":@"1.0"}]}
        ];
    } else {
        heading = PESTr(@"การควบคุม");
        items = @[
            @{@"key":@"manual_pass", @"title":PESTr(@"ส่งบอลแบบกำหนดทิศทาง"), @"options":@[
                @{@"title":PESTr(@"เปิด"), @"value":@YES}, @{@"title":PESTr(@"ปิด"), @"value":@NO}]},
            @{@"key":@"full_pad", @"title":PESTr(@"แสดงปุ่มควบคุมเต็มรูปแบบ"), @"options":@[
                @{@"title":PESTr(@"เปิด"), @"value":@YES}, @{@"title":PESTr(@"ปิด"), @"value":@NO}]},
            @{@"key":@"pad_player2", @"title":PESTr(@"เล่น 2 คน (ปุ่มบนจอ + จอย)"), @"options":@[
                @{@"title":PESTr(@"ปิด · จอยแทนปุ่มบนจอ"), @"value":@NO},
                @{@"title":PESTr(@"เปิด · จอยเป็นผู้เล่น 2"), @"value":@YES}]},
            @{@"key":@"pause_on_leave", @"title":PESTr(@"พักเกมเมื่อสลับแอป"), @"options":@[
                @{@"title":PESTr(@"เปิด"), @"value":@YES}, @{@"title":PESTr(@"ปิด"), @"value":@NO}]}
        ];
    }

    UIViewController* page = [UIViewController new];
    page.modalPresentationStyle = UIModalPresentationOverFullScreen;
    page.modalTransitionStyle = UIModalTransitionStyleCrossDissolve;
    PESGlassPage(page.view, _poster.image); page.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    const CGFloat shortSide = MIN(self.view.bounds.size.width, self.view.bounds.size.height);
    const CGFloat uiScale = MIN(1.12, MAX(0.86, shortSide / 390.0)); _settingsController = page;
    UIStackView* root = [[UIStackView alloc] initWithFrame:CGRectZero];
    root.axis = UILayoutConstraintAxisVertical; root.spacing = 9 * uiScale; root.translatesAutoresizingMaskIntoConstraints = NO;
    [page.view addSubview:root];
    [NSLayoutConstraint activateConstraints:@[
        [root.leadingAnchor constraintEqualToAnchor:page.view.safeAreaLayoutGuide.leadingAnchor constant:18 * uiScale],
        [root.trailingAnchor constraintEqualToAnchor:page.view.safeAreaLayoutGuide.trailingAnchor constant:-18 * uiScale],
        [root.topAnchor constraintEqualToAnchor:page.view.safeAreaLayoutGuide.topAnchor constant:12 * uiScale],
        [root.bottomAnchor constraintEqualToAnchor:page.view.safeAreaLayoutGuide.bottomAnchor constant:-12 * uiScale]
    ]];
    UIButton* back = [UIButton buttonWithType:UIButtonTypeSystem];
    [back setTitle:PESTr(@"‹  ตั้งค่า") forState:UIControlStateNormal]; back.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
    [back setTitleColor:PESLime() forState:UIControlStateNormal];
    [back addAction:[UIAction actionWithHandler:^(__kindof UIAction* action) {
        [self swapPage:page to:^{ [self showLauncherSettings]; }];
    }] forControlEvents:UIControlEventTouchUpInside];
    [root addArrangedSubview:back];
    UILabel* title = [UILabel new]; title.text = heading; title.font = [UIFont systemFontOfSize:24 weight:UIFontWeightBold];
    title.textColor = UIColor.labelColor; title.font = [UIFont systemFontOfSize:22 * uiScale weight:UIFontWeightBold]; [root addArrangedSubview:title];
    UIScrollView* scroll = [UIScrollView new]; scroll.translatesAutoresizingMaskIntoConstraints = NO; [root addArrangedSubview:scroll];
    UIStackView* rows = [[UIStackView alloc] initWithFrame:CGRectZero];
    rows.axis = UILayoutConstraintAxisVertical; rows.spacing = 7; rows.translatesAutoresizingMaskIntoConstraints = NO;
    [scroll addSubview:rows];
    [NSLayoutConstraint activateConstraints:@[
        [rows.leadingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.leadingAnchor],
        [rows.trailingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.trailingAnchor],
        [rows.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor],
        [rows.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor],
        [rows.widthAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.widthAnchor]
    ]];
    NSUserDefaults* defaults = NSUserDefaults.standardUserDefaults;
    for (NSDictionary* item in items) {
        id current = [defaults objectForKey:item[@"key"]]; NSString* valueTitle = PESTr(@"ยังไม่กำหนด");
        for (NSDictionary* option in item[@"options"]) if (current && [current isEqual:option[@"value"]]) { valueTitle = option[@"title"]; break; }
        UIButton* row = [UIButton buttonWithType:UIButtonTypeSystem];
        row.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
        row.backgroundColor = PESCardBG(); row.layer.cornerRadius = 15;
        row.contentEdgeInsets = UIEdgeInsetsMake(10 * uiScale, 12 * uiScale, 10 * uiScale, 12 * uiScale);
        [row setTitle:[NSString stringWithFormat:@"%@\n%@", item[@"title"], valueTitle] forState:UIControlStateNormal];
        [row setTitleColor:UIColor.labelColor forState:UIControlStateNormal];
        row.titleLabel.numberOfLines = 2; row.titleLabel.font = [UIFont systemFontOfSize:16 * uiScale weight:UIFontWeightMedium];
        [row addAction:[UIAction actionWithHandler:^(__kindof UIAction* action) {
            UIAlertController* picker = [UIAlertController alertControllerWithTitle:item[@"title"]
                message:PESTr(@"เลือกค่าที่ต้องการ ระบบจะบันทึกให้อัตโนมัติ")
                preferredStyle:UIAlertControllerStyleActionSheet];
            for (NSDictionary* option in item[@"options"]) {
                id optionValue = option[@"value"];
                NSString* optionTitle = option[@"title"];
                NSString* displayTitle = (current && [current isEqual:optionValue])
                    ? [NSString stringWithFormat:@"✓ %@", optionTitle] : optionTitle;
                [picker addAction:[UIAlertAction actionWithTitle:displayTitle style:UIAlertActionStyleDefault handler:^(UIAlertAction* choice) {
                    [self applyLauncherSettingValue:optionValue item:item category:category];
                    [row setTitle:[NSString stringWithFormat:@"%@\n%@", item[@"title"], optionTitle]
                         forState:UIControlStateNormal];
                }]];
            }
            [picker addAction:[UIAlertAction actionWithTitle:PESTr(@"ยกเลิก") style:UIAlertActionStyleCancel handler:nil]];
            picker.popoverPresentationController.sourceView = row;
            picker.popoverPresentationController.sourceRect = row.bounds;
            [page presentViewController:picker animated:YES completion:nil];
        }] forControlEvents:UIControlEventTouchUpInside];
        [rows addArrangedSubview:row]; [row.heightAnchor constraintGreaterThanOrEqualToConstant:54 * uiScale].active = YES;
    }
    UIButton* close = [UIButton buttonWithType:UIButtonTypeSystem];
    [close setTitle:PESTr(@"ปิด") forState:UIControlStateNormal]; PESStyleClose(close);
    [close.heightAnchor constraintEqualToConstant:42].active = YES;
    [close addAction:[UIAction actionWithHandler:^(__kindof UIAction* action) { [page dismissViewControllerAnimated:YES completion:nil]; }] forControlEvents:UIControlEventTouchUpInside];
    [root addArrangedSubview:close];
    [self presentViewController:page animated:!_swappingPage completion:nil];
}

- (void)applyLauncherSettingValue:(id)value item:(NSDictionary*)item category:(NSString*)category
{
    NSString* key = item[@"key"];
    NSUserDefaults* defaults = NSUserDefaults.standardUserDefaults;
    [defaults setObject:value forKey:key];
    NSSet<NSString*>* profileKeys = [NSSet setWithArray:@[
        @"resolution", @"aa_level", @"dynamic_res", @"crowd", @"aniso", @"astc", @"framerate",
        @"fxaa", @"shadow_quality", @"texture_detail"
    ]];
    if ([profileKeys containsObject:key]) [defaults setObject:@"custom" forKey:@"quality_preset"];
    if ([key isEqualToString:@"quality_preset"]) ApplyQualityPreset(value);
    ApplyUserSettings();
    if ([key isEqualToString:@"thermal_protection"])
        UpdateThermalStatus(); // apply the current iOS thermal state immediately, without waiting for another notification
    if ([key isEqualToString:@"manual_pass"] ||
        [key isEqualToString:@"full_pad"] || [key isEqualToString:@"button_type"])
        [_touch reloadSettings];
    if ([key isEqualToString:@"hud_fps_size"] || [key isEqualToString:@"hud_thermal_thickness"] ||
        [key isEqualToString:@"hud_alpha"])
        [_thermalHUD applySettings];
    if ([key isEqualToString:@"fps_top_right"] || [key isEqualToString:@"show_fps"] || [key isEqualToString:@"hud_fps"] ||
        [key isEqualToString:@"hud_fps_size"] || [key isEqualToString:@"hud_thermal_thickness"] ||
        [key isEqualToString:@"hud_scale"] || [key isEqualToString:@"hud_alpha"])
        [self viewDidLayoutSubviews];
    if ([key isEqualToString:@"app_language"]) {
        UIAlertController* note = [UIAlertController alertControllerWithTitle:PESTr(@"เปลี่ยนภาษาแล้ว")
            message:PESTr(@"บางหน้าจะเปลี่ยนภาษาหลังเปิดแอพใหม่") preferredStyle:UIAlertControllerStyleAlert];
        [note addAction:[UIAlertAction actionWithTitle:PESTr(@"ตกลง") style:UIAlertActionStyleDefault handler:nil]];
        UIViewController* top = self;
        while (top.presentedViewController) top = top.presentedViewController;
        [top presentViewController:note animated:YES completion:nil];
    }
    // The unified settings page refreshes itself after the selection; do not open a second screen here.
}

- (void)showLauncherSettingChoice:(NSDictionary*)item category:(NSString*)category
{
    UIViewController* page = [UIViewController new];
    page.modalPresentationStyle = UIModalPresentationOverFullScreen;
    page.modalTransitionStyle = UIModalTransitionStyleCrossDissolve;
    PESGlassPage(page.view, _poster.image); page.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    const CGFloat shortSide = MIN(self.view.bounds.size.width, self.view.bounds.size.height);
    const CGFloat uiScale = MIN(1.12, MAX(0.86, shortSide / 390.0));
    _settingsController = page;
    UIStackView* root = [[UIStackView alloc] initWithFrame:CGRectZero];
    root.axis = UILayoutConstraintAxisVertical; root.spacing = 9 * uiScale; root.translatesAutoresizingMaskIntoConstraints = NO;
    [page.view addSubview:root];
    [NSLayoutConstraint activateConstraints:@[
        [root.leadingAnchor constraintEqualToAnchor:page.view.safeAreaLayoutGuide.leadingAnchor constant:18 * uiScale],
        [root.trailingAnchor constraintEqualToAnchor:page.view.safeAreaLayoutGuide.trailingAnchor constant:-18 * uiScale],
        [root.topAnchor constraintEqualToAnchor:page.view.safeAreaLayoutGuide.topAnchor constant:12 * uiScale],
        [root.bottomAnchor constraintEqualToAnchor:page.view.safeAreaLayoutGuide.bottomAnchor constant:-12 * uiScale]
    ]];
    UIButton* back = [UIButton buttonWithType:UIButtonTypeSystem];
    [back setTitle:PESTr(@"‹  กลับไปหมวดเดิม") forState:UIControlStateNormal];
    back.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
    [back setTitleColor:PESLime() forState:UIControlStateNormal];
    [back addAction:[UIAction actionWithHandler:^(__kindof UIAction* action) {
        [self swapPage:page to:^{ [self showLauncherSettingsCategory:category]; }];
    }] forControlEvents:UIControlEventTouchUpInside];
    [root addArrangedSubview:back];
    UILabel* title = [UILabel new]; title.text = item[@"title"];
    title.font = [UIFont systemFontOfSize:23 * uiScale weight:UIFontWeightBold]; title.textColor = UIColor.labelColor;
    [root addArrangedSubview:title];
    UILabel* hint = [UILabel new]; hint.text = PESTr(@"เลือกค่าที่ต้องการ ระบบจะบันทึกให้อัตโนมัติ");
    hint.font = [UIFont systemFontOfSize:14 * uiScale]; hint.textColor = UIColor.secondaryLabelColor;
    [root addArrangedSubview:hint];
    UIScrollView* scroll = [UIScrollView new]; scroll.translatesAutoresizingMaskIntoConstraints = NO;
    [root addArrangedSubview:scroll];
    UIStackView* rows = [[UIStackView alloc] initWithFrame:CGRectZero];
    rows.axis = UILayoutConstraintAxisVertical; rows.spacing = 8; rows.translatesAutoresizingMaskIntoConstraints = NO;
    [scroll addSubview:rows];
    [NSLayoutConstraint activateConstraints:@[
        [rows.leadingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.leadingAnchor],
        [rows.trailingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.trailingAnchor],
        [rows.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor],
        [rows.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor],
        [rows.widthAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.widthAnchor]
    ]];
    id current = [NSUserDefaults.standardUserDefaults objectForKey:item[@"key"]];
    for (NSDictionary* option in item[@"options"]) {
        id value = option[@"value"];
        BOOL selected = current && [current isEqual:value];
        UIButton* row = [UIButton buttonWithType:UIButtonTypeSystem];
        row.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
        row.backgroundColor = selected ? [PESLime() colorWithAlphaComponent:0.22] : [UIColor colorWithWhite:1 alpha:0.07];
        row.layer.cornerRadius = 16; row.contentEdgeInsets = UIEdgeInsetsMake(12 * uiScale, 14 * uiScale, 12 * uiScale, 14 * uiScale);
        [row setTitle:[NSString stringWithFormat:@"%@  %@", selected ? @"✓" : @"○", option[@"title"]] forState:UIControlStateNormal];
        [row setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
        row.titleLabel.font = [UIFont systemFontOfSize:17 * uiScale weight:selected ? UIFontWeightBold : UIFontWeightMedium];
        [row addAction:[UIAction actionWithHandler:^(__kindof UIAction* action) {
            [page dismissViewControllerAnimated:YES completion:^{
                [self applyLauncherSettingValue:value item:item category:category];
            }];
        }] forControlEvents:UIControlEventTouchUpInside];
        [rows addArrangedSubview:row]; [row.heightAnchor constraintGreaterThanOrEqualToConstant:54 * uiScale].active = YES;
    }
    UIButton* close = [UIButton buttonWithType:UIButtonTypeSystem];
    [close setTitle:PESTr(@"ปิด") forState:UIControlStateNormal]; PESStyleClose(close);
    [close.heightAnchor constraintEqualToConstant:42].active = YES;
    [close addAction:[UIAction actionWithHandler:^(__kindof UIAction* action) {
        [page dismissViewControllerAnimated:YES completion:nil];
    }] forControlEvents:UIControlEventTouchUpInside];
    [root addArrangedSubview:close];
    [self presentViewController:page animated:!_swappingPage completion:nil];
}

// The key manager: who the key is for, when it runs out and how many days are left,
// judged by network time when the key expires (device clock when offline).
- (void)showKeyManager
{
    if (!self.isViewLoaded || !self.view.window || self.presentedViewController) return;
    NSString* docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    NSString* path = nil, * holder = nil, * why = nil, * expires = nil;
    for (NSString* p in PESKeyCandidates()) {
        NSString* h = nil, * e = nil, * w = nil;
        if (PESCheckKeyFileAt(p, &h, &w, NSDate.distantPast, &e)) { path = p; holder = h; expires = e; break; }
        if (!why || [why hasPrefix:PESTr(@"ไม่พบ")]) why = w;
    }
    if (!path) {   // nothing usable on the phone
        UIAlertController* alert = [UIAlertController alertControllerWithTitle:PESTr(@"🔑 จัดการกุญแจ")
            message:[NSString stringWithFormat:PESTr(@"%@\n\nใส่ไฟล์ JPCPhone.key หรือวางโค้ด PES18- ที่ได้รับจาก JPCPhone"), why ?: PESTr(@"ไม่พบไฟล์กุญแจ")]
            preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:PESTr(@"วางโค้ดกุญแจ") style:UIAlertActionStyleDefault
            handler:^(UIAlertAction*) { [self pasteKeyCode]; }]];
        [alert addAction:[UIAlertAction actionWithTitle:PESTr(@"เลือกไฟล์กุญแจ") style:UIAlertActionStyleDefault
            handler:^(UIAlertAction*) { [self chooseKey]; }]];
        [alert addAction:[UIAlertAction actionWithTitle:PESTr(@"ปิด") style:UIAlertActionStyleCancel handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];
        return;
    }
    NSString* place = [path hasPrefix:docs] ? [PESTr(@"ใน Files › PES2018") stringByAppendingString:
        [[path substringFromIndex:docs.length] stringByDeletingLastPathComponent]] : path;
    void (^show)(NSDate*) = ^(NSDate* netNow) {
        if (self.presentedViewController) return;
        NSDate* now = netNow ?: [NSDate date];
        NSString* expiryLine = PESTr(@"ไม่มีวันหมดอายุ ♾️");
        NSString* daysLine = PESTr(@"ใช้ได้ตลอด");
        BOOL ok = YES;
        if (![expires isEqualToString:@"never"]) {
            NSDateFormatter* f = [NSDateFormatter new];
            f.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
            f.calendar = [NSCalendar calendarWithIdentifier:NSCalendarIdentifierGregorian];
            f.dateFormat = @"yyyy-MM-dd";
            NSDate* end = [[f dateFromString:expires] dateByAddingTimeInterval:86400];   // usable all of that day
            NSDateFormatter* th = [NSDateFormatter new];
            th.locale = [NSLocale localeWithLocaleIdentifier:@"th_TH"];
            th.calendar = [NSCalendar calendarWithIdentifier:NSCalendarIdentifierBuddhist];
            th.dateFormat = @"d MMMM yyyy";
            expiryLine = [NSString stringWithFormat:@"%@ (%@)", [th stringFromDate:[f dateFromString:expires]], expires];
            const double left = end ? [end timeIntervalSinceDate:now] : -1;
            ok = left > 0;
            if (!ok) daysLine = PESTr(@"หมดอายุแล้ว ❌");
            else if (left < 86400) daysLine = PESTr(@"วันนี้เป็นวันสุดท้าย ⚠️");
            else daysLine = [NSString stringWithFormat:PESTr(@"เหลืออีก %ld วัน%@"), (long)ceil(left / 86400.0),
                             left < 7 * 86400 ? @" ⚠️" : @""];
        }
        NSString* message = [NSString stringWithFormat:
            PESTr(@"สถานะ: %@\nเจ้าของ: %@\nหมดอายุ: %@\nวันใช้งาน: %@\nเวลาที่ใช้ตรวจ: %@\nที่เก็บไฟล์: %@\n\nกุญแจออกโดย JPCPhone"),
            ok ? PESTr(@"✓ ใช้งานได้") : PESTr(@"✗ ใช้ไม่ได้"), holder, expiryLine, daysLine,
            netNow ? PESTr(@"เวลาอินเทอร์เน็ต") : PESTr(@"นาฬิกาเครื่อง (ออฟไลน์)"), place];
        UIAlertController* alert = [UIAlertController alertControllerWithTitle:PESTr(@"🔑 จัดการกุญแจ")
            message:message preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:PESTr(@"วางโค้ดกุญแจใหม่") style:UIAlertActionStyleDefault
            handler:^(UIAlertAction*) { [self pasteKeyCode]; }]];
        [alert addAction:[UIAlertAction actionWithTitle:PESTr(@"เลือกไฟล์กุญแจใหม่") style:UIAlertActionStyleDefault
            handler:^(UIAlertAction*) { [self chooseKey]; }]];
        [alert addAction:[UIAlertAction actionWithTitle:PESTr(@"ลบกุญแจออกจากเครื่อง") style:UIAlertActionStyleDestructive
            handler:^(UIAlertAction*) { [self confirmDeleteKey]; }]];
        [alert addAction:[UIAlertAction actionWithTitle:PESTr(@"ปิด") style:UIAlertActionStyleCancel handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];
    };
    if ([expires isEqualToString:@"never"]) show(nil);
    else PESNetworkTime(show);
}

- (void)confirmDeleteKey
{
    UIAlertController* alert = [UIAlertController alertControllerWithTitle:PESTr(@"ลบกุญแจ?")
        message:PESTr(@"ไฟล์ JPCPhone.key จะถูกลบออกจากเครื่อง ต้องใส่กุญแจใหม่ถึงจะเล่นเกมได้")
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:PESTr(@"ลบ") style:UIAlertActionStyleDestructive handler:^(UIAlertAction*) {
        for (NSString* p in PESKeyCandidates()) [NSFileManager.defaultManager removeItemAtPath:p error:nil];
        self->_status.text = PESTr(@"🔑 ลบกุญแจแล้ว");
        self->_status.hidden = NO;
        [self relayoutSmoothly];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:PESTr(@"ยกเลิก") style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

// PLAY needs JPCPhone.key (license.h). Without a good one, say why and offer to add it.
- (void)askForKey:(NSString*)why
{
    if (self.presentedViewController) return;
    UIAlertController* alert = [UIAlertController alertControllerWithTitle:PESTr(@"ต้องใช้ไฟล์กุญแจ")
        message:[NSString stringWithFormat:PESTr(@"%@\n\nใส่ไฟล์ JPCPhone.key ที่ได้รับจากผู้พัฒนา แล้วกดเล่นเกมอีกครั้ง"), why ?: PESTr(@"ไม่พบไฟล์กุญแจ")]
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:PESTr(@"วางโค้ดกุญแจ") style:UIAlertActionStyleDefault
        handler:^(UIAlertAction*) { [self pasteKeyCode]; }]];
    [alert addAction:[UIAlertAction actionWithTitle:PESTr(@"เลือกไฟล์กุญแจ") style:UIAlertActionStyleDefault
        handler:^(UIAlertAction*) { [self chooseKey]; }]];
    [alert addAction:[UIAlertAction actionWithTitle:PESTr(@"ปิด") style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)pasteKeyCode
{
    UIAlertController* alert = [UIAlertController alertControllerWithTitle:PESTr(@"วางโค้ดกุญแจ")
        message:PESTr(@"วางโค้ดที่ขึ้นต้นด้วย PES18- ที่ได้รับจากผู้พัฒนา") preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField* field) {
        field.placeholder = @"PES18-…";
        field.autocapitalizationType = UITextAutocapitalizationTypeNone;
        field.autocorrectionType = UITextAutocorrectionTypeNo;
        if ([UIPasteboard.generalPasteboard.string hasPrefix:@"PES18-"]) field.text = UIPasteboard.generalPasteboard.string;
    }];
    __weak UIAlertController* weakAlert = alert;
    [alert addAction:[UIAlertAction actionWithTitle:PESTr(@"ตกลง") style:UIAlertActionStyleDefault handler:^(UIAlertAction*) {
        NSString* holder = nil, * why = nil;
        if (PESSaveKeyCode(weakAlert.textFields.firstObject.text ?: @"", &holder, &why))
            self->_status.text = [NSString stringWithFormat:PESTr(@"🔑 ใส่กุญแจแล้ว · ของ %@ · กดเล่นเกมได้เลย"), holder];
        else
            self->_status.text = why ?: PESTr(@"โค้ดกุญแจไม่ถูกต้อง");
        self->_status.hidden = NO;
        [self relayoutSmoothly];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:PESTr(@"ยกเลิก") style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)chooseKey
{
    _pickingKey = true;
    UIDocumentPickerViewController* picker = [[UIDocumentPickerViewController alloc]
        initWithDocumentTypes:@[@"public.data", @"public.text"] inMode:UIDocumentPickerModeImport];
    picker.delegate = self;
    picker.allowsMultipleSelection = NO;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)chooseMods
{
    if (g_started.load() || g_installing.load()) return;
    _pickingMods = true;
    UIDocumentPickerViewController* picker = [[UIDocumentPickerViewController alloc]
        initWithDocumentTypes:@[@"public.data"] inMode:UIDocumentPickerModeImport];
    picker.delegate = self;
    picker.allowsMultipleSelection = YES;
    [self presentViewController:picker animated:YES completion:nil];
}

- (BOOL)prefersStatusBarHidden { return YES; }
- (BOOL)prefersHomeIndicatorAutoHidden { return YES; }
- (UIRectEdge)preferredScreenEdgesDeferringSystemGestures { return UIRectEdgeAll; }
- (UIInterfaceOrientationMask)supportedInterfaceOrientations { return UIInterfaceOrientationMaskLandscape; }

// Runs the block after a delay once nothing is presented over the launcher, looking
// again every 2 seconds; dropped when the game starts.
- (void)whenLauncherIsFree:(double)delay tries:(int)tries run:(void (^)(void))block
{
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, int64_t(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (g_started.load()) return;
        if (!self.presentedViewController && !self->_updateChecking) { block(); return; }
        if (tries > 0) [self whenLauncherIsFree:2 tries:tries - 1 run:block];
    });
}

- (void)viewDidAppear:(BOOL)animated
{
    [super viewDidAppear:animated];
    // This runs again whenever a full-screen page (settings, file picker) is
    // closed. Fading the launcher in each time made it flash, and a second
    // display link doubled every tick: do both only the first time.
    if (_tick) { [self startWhenFilesAreThere]; return; }
    _tick = [CADisplayLink displayLinkWithTarget:self selector:@selector(tick)];
    if (!_launcher.hidden) {
        _launcher.alpha = 0.0; _launcher.transform = CGAffineTransformMakeScale(1.015, 1.015);
        [UIView animateWithDuration:0.55 delay:0 usingSpringWithDamping:0.88 initialSpringVelocity:0.25 options:UIViewAnimationOptionAllowUserInteraction animations:^{ self->_launcher.alpha = 1.0; self->_launcher.transform = CGAffineTransformIdentity; } completion:nil];
    }
    if (@available(iOS 15.0, *)) _tick.preferredFrameRateRange = CAFrameRateRangeMake(60, 60, 60);
    [_tick addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
    [self startLauncherMusic];
    // Back from a call or another app: go on with the song if the player had it on.
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(launcherMusicSettingChanged)
                                               name:UIApplicationDidBecomeActiveNotification object:nil];
    // Each waits its turn behind the announcement and the update notice.
    [self whenLauncherIsFree:1.5 tries:90 run:^{
        PESReportsOfferCrash(self, [NSUserDefaults.standardUserDefaults stringForKey:@"stats_url"]);
    }];
    [self whenLauncherIsFree:4 tries:90 run:^{ [self warnIfMemoryLocked]; }];
    [self whenLauncherIsFree:5 tries:90 run:^{ [self tellOfMissingMods:90]; }];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(launcherMusicSettingChanged)
                                               name:NSUserDefaultsDidChangeNotification object:nil];
    [self startWhenFilesAreThere];
    [self checkForUpdateOnce];
}

// ---- in-app update check ---------------------------------------------------------
// On launch, read a small public manifest (updates.json) and, if it names a build
// newer than this one, offer it. iOS cannot replace the app's own signed code, so the
// player's signing app does the installing; updater.h fetches the IPA and hands it over.
- (void)checkForUpdateOnce
{
    static BOOL done = NO;
    if (done) return;
    done = YES;
    [self checkForUpdate:NO];   // automatic launch check: silent unless an update exists
    [self loadCommunityStats];
}

// ---- community counters (❤️ and players) -------------------------------------
// A Cloudflare Worker (tools/stats-worker) counts hearts and devices. Its address
// comes from store/updates.json ("stats_url"), so it can move without a build.
// The only thing sent is a random id this app made once; nothing personal.
- (NSString*)statsDeviceId
{
    NSUserDefaults* ud = NSUserDefaults.standardUserDefaults;
    NSString* id_ = [ud stringForKey:@"stats_device_id"];
    if (id_.length != 32) {
        id_ = [[[NSUUID UUID].UUIDString stringByReplacingOccurrencesOfString:@"-" withString:@""] lowercaseString];
        [ud setObject:id_ forKey:@"stats_device_id"];
    }
    return id_;
}

- (void)applyCommunityStats:(NSDictionary*)st
{
    NSUserDefaults* ud = NSUserDefaults.standardUserDefaults;
    if ([st isKindOfClass:NSDictionary.class] && st[@"hearts"]) {
        [ud setObject:st forKey:@"stats_last"];
    } else {
        st = [ud dictionaryForKey:@"stats_last"];
    }
    if (!st) { _heartButton.hidden = YES; _playersLabel.text = @""; return; }
    const long hearts = [st[@"hearts"] longValue], players = [st[@"players"] longValue];
    const BOOL hearted = [ud boolForKey:@"stats_hearted"];
    NSString* title = hearted ? [NSString stringWithFormat:PESTr(@"❤️ ขอบคุณที่ให้กำลังใจ · %ld"), hearts]
                              : [NSString stringWithFormat:PESTr(@"❤️ ให้กำลังใจคนทำ · %ld"), hearts];
    [_heartButton setTitle:title forState:UIControlStateNormal];
    _heartButton.hidden = NO;
    _playersLabel.text = players > 0 ? PESPlain([NSString stringWithFormat:PESTr(@"👥 ผู้เล่น %ld คน"), players]) : @"";
    [self.view setNeedsLayout];   // the pill and the bottom line fit their words
}

// Keeps the 💬 centre inside the safe area; snap pulls it to the nearer side edge.
- (CGPoint)chatButtonClamp:(CGPoint)c snap:(BOOL)snap
{
    const CGRect b = _launcher.bounds;
    const UIEdgeInsets safe = _launcher.safeAreaInsets;
    const CGFloat r = _chatButton.bounds.size.width / 2.0, gap = 8.0;
    const CGFloat minX = safe.left + r + gap, maxX = b.size.width - safe.right - r - gap;
    const CGFloat minY = safe.top + r + gap, maxY = b.size.height - safe.bottom - r - gap;
    if (snap) c.x = (c.x < CGRectGetMidX(b)) ? minX : maxX;
    c.x = MAX(minX, MIN(maxX, c.x));
    c.y = MAX(minY, MIN(maxY, c.y));
    return c;
}

- (void)chatDragged:(UIPanGestureRecognizer*)pan
{
    UIView* host = _chatButton.superview;
    if (pan.state == UIGestureRecognizerStateBegan) _chatDragging = true;
    const CGPoint t = [pan translationInView:host];
    _chatButton.center = CGPointMake(_chatButton.center.x + t.x, _chatButton.center.y + t.y);
    [pan setTranslation:CGPointZero inView:host];
    if (pan.state == UIGestureRecognizerStateEnded || pan.state == UIGestureRecognizerStateCancelled ||
        pan.state == UIGestureRecognizerStateFailed) {
        const CGPoint end = [self chatButtonClamp:_chatButton.center snap:YES];
        [UIView animateWithDuration:0.25 delay:0 usingSpringWithDamping:0.75 initialSpringVelocity:0.5
                            options:UIViewAnimationOptionAllowUserInteraction
                         animations:^{ self->_chatButton.center = end; } completion:nil];
        const CGSize size = host.bounds.size;
        if (size.width > 0 && size.height > 0) {
            NSUserDefaults* d = NSUserDefaults.standardUserDefaults;
            [d setDouble:end.x / size.width forKey:@"chat_button_x"];
            [d setDouble:end.y / size.height forKey:@"chat_button_y"];
        }
        _chatDragging = false;
    }
}

// Unlike the 💬, the 🏆 stays exactly where it is dropped.
- (void)rankDragged:(UIPanGestureRecognizer*)pan
{
    UIView* host = _rankButton.superview;
    if (pan.state == UIGestureRecognizerStateBegan) _rankDragging = true;
    const CGPoint t = [pan translationInView:host];
    [pan setTranslation:CGPointZero inView:host];
    _rankButton.center = [self chatButtonClamp:CGPointMake(_rankButton.center.x + t.x, _rankButton.center.y + t.y) snap:NO];
    if (pan.state == UIGestureRecognizerStateEnded || pan.state == UIGestureRecognizerStateCancelled ||
        pan.state == UIGestureRecognizerStateFailed) {
        const CGSize size = host.bounds.size;
        if (size.width > 0 && size.height > 0) {
            NSUserDefaults* d = NSUserDefaults.standardUserDefaults;
            [d setDouble:_rankButton.center.x / size.width forKey:@"rank_button_x"];
            [d setDouble:_rankButton.center.y / size.height forKey:@"rank_button_y"];
        }
        _rankDragging = false;
    }
}

- (void)layoutChatBadge
{
    const CGFloat d = 20.0;
    const CGFloat w = MAX(d, ceil([_chatBadge sizeThatFits:CGSizeMake(60, d)].width) + 10.0);
    _chatBadge.frame = CGRectMake(_chatButton.bounds.size.width - w + 6.0, -6.0, w, d);
    _chatBadge.layer.cornerRadius = d / 2.0;
}

// While the launcher shows, asks the chat for messages newer than the last one
// read (chat_last_seen, kept by chat.mm), and puts their count on the 💬 with
// the newest one in a toast. The player's own messages don't count.
- (void)checkChat
{
    if (_chatChecking || !_launcher || self.presentedViewController ||
        UIApplication.sharedApplication.applicationState != UIApplicationStateActive) return;
    // Over the game: a count on the game's own 💬, and a banner if those are on.
    const BOOL inMatch = _launcher.hidden;
    if (inMatch && !(g_started.load() && [NSUserDefaults.standardUserDefaults boolForKey:@"chat_in_match"])) return;
    const BOOL banner = inMatch && PESChatNotifyOn() && [NSUserDefaults.standardUserDefaults boolForKey:@"chat_match_banner"];
    NSString* server = _statsURL.length ? _statsURL : [NSUserDefaults.standardUserDefaults stringForKey:@"stats_url"];
    if (!server.length) return;
    NSUserDefaults* ud = NSUserDefaults.standardUserDefaults;
    const long long seen = (long long)[ud doubleForKey:@"chat_last_seen"];
    NSURL* url = [NSURL URLWithString:[NSString stringWithFormat:@"%@/chat?after=%lld", server, seen]];
    if (!url) return;
    _chatChecking = true;
    NSURLSessionConfiguration* cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    cfg.timeoutIntervalForRequest = 8;
    __weak PESViewController* weakSelf = self;
    [[[NSURLSession sessionWithConfiguration:cfg] dataTaskWithURL:url
        completionHandler:^(NSData* data, NSURLResponse*, NSError* error) {
        id obj = (data && !error) ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            PESViewController* s = weakSelf;
            if (!s) return;
            s->_chatChecking = false;
            NSArray* list = [obj isKindOfClass:NSDictionary.class] ? obj[@"messages"] : nil;
            if (![list isKindOfClass:NSArray.class] || !list.count) return;
            if (s.presentedViewController) return;   // the chat was opened meanwhile
            if (!inMatch || banner) {
                NSArray<NSDictionary*>* fresh = PESChatTakeUnnotified(list);   // so the background doesn't repeat them
                if (banner && fresh.count) [s showChatBanner:fresh.lastObject count:fresh.count];
            }
            long long newest = seen;
            NSDictionary* last = nil;
            NSInteger unread = 0;
            NSString* me = [ud stringForKey:@"chat_name"];
            for (NSDictionary* m in list) {
                if (![m isKindOfClass:NSDictionary.class]) continue;
                newest = MAX(newest, [m[@"id"] longLongValue]);
                if (me.length && [m[@"name"] isEqual:me]) continue;
                unread++;
                last = m;
            }
            if (seen == 0) {   // first check on this phone: start counting from now
                [ud setDouble:(double)newest forKey:@"chat_last_seen"];
                return;
            }
            if (!unread) { [ud setDouble:(double)newest forKey:@"chat_last_seen"]; return; }
            if (inMatch) [s showGameChatUnread:unread];
            else [s showChatUnread:unread newest:last];
        });
    }] resume];
}

// A banner at the top of the game for chat messages that arrive during a match.
// It takes no touches, so the controls under it keep working.
- (void)showChatBanner:(NSDictionary*)m count:(NSUInteger)count
{
    if (!_chatBanner) {
        _chatBanner = [UILabel new];
        _chatBanner.backgroundColor = [UIColor colorWithRed:0.07 green:0.09 blue:0.08 alpha:0.9];
        _chatBanner.textColor = UIColor.whiteColor;
        _chatBanner.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
        _chatBanner.layer.borderWidth = 1;
        _chatBanner.layer.borderColor = PESCardBorder().CGColor;
        _chatBanner.layer.cornerRadius = 14;
        _chatBanner.clipsToBounds = YES;
        _chatBanner.lineBreakMode = NSLineBreakByTruncatingTail;
        _chatBanner.userInteractionEnabled = NO;
        _chatBanner.alpha = 0;
    }
    if (_chatBanner.superview != self.view) [self.view addSubview:_chatBanner];
    NSString* name = [m[@"name"] isKindOfClass:NSString.class] ? m[@"name"] : @"";
    NSString* text = [m[@"text"] isKindOfClass:NSString.class] ? m[@"text"] : @"";
    if (!text.length && [m[@"image"] isKindOfClass:NSNumber.class]) text = PESTr(@"📷 ส่งรูป");
    if (!text.length && [m[@"file"] isKindOfClass:NSNumber.class]) text = PESTr(@"📎 ส่งไฟล์");
    NSString* more = count > 1 ? [NSString stringWithFormat:@"  (+%lu)", (unsigned long)(count - 1)] : @"";
    _chatBanner.text = [NSString stringWithFormat:@"   💬 %@: %@%@   ", name, text, more];
    const CGRect b = self.view.bounds;
    const CGFloat maxW = MIN(b.size.width * 0.6, 460.0);
    const CGFloat w = MIN(maxW, [_chatBanner sizeThatFits:CGSizeMake(maxW, 30)].width), h = 30.0;
    _chatBanner.frame = CGRectMake((b.size.width - w) / 2.0, self.view.safeAreaInsets.top + 6.0, w, h);
    [self.view bringSubviewToFront:_chatBanner];
    [_chatBanner.layer removeAllAnimations];
    _chatBanner.transform = CGAffineTransformMakeTranslation(0, -20);
    [UIView animateWithDuration:0.25 animations:^{
        self->_chatBanner.alpha = 1;
        self->_chatBanner.transform = CGAffineTransformIdentity;
    }];
    [UIView animateWithDuration:0.4 delay:4.5 options:0 animations:^{ self->_chatBanner.alpha = 0; } completion:nil];
}

- (void)showChatUnread:(NSInteger)unread newest:(NSDictionary*)m
{
    _chatBadge.text = unread > 99 ? @"99+" : [NSString stringWithFormat:@"%ld", (long)unread];
    const BOOL wasHidden = _chatBadge.hidden;
    _chatBadge.hidden = NO;
    [self layoutChatBadge];
    if (!m) return;
    NSString* name = [m[@"name"] isKindOfClass:NSString.class] ? m[@"name"] : @"";
    NSString* text = [m[@"text"] isKindOfClass:NSString.class] ? m[@"text"] : @"";
    if (!text.length && [m[@"image"] isKindOfClass:NSNumber.class]) text = PESTr(@"📷 ส่งรูป");
    NSString* key = [NSString stringWithFormat:@"%@", m[@"id"]];
    if (!wasHidden && [_chatToast.accessibilityIdentifier isEqual:key]) return;   // already shown
    _chatToast.accessibilityIdentifier = key;
    _chatToast.text = [NSString stringWithFormat:@"   💬 %@: %@   ", name, text];
    const CGRect b = _launcher.bounds;
    const CGFloat maxW = MIN(b.size.width * 0.6, 420.0);
    const CGSize fit = [_chatToast sizeThatFits:CGSizeMake(maxW, 30)];
    const CGFloat w = MIN(maxW, fit.width), h = 30.0;
    CGFloat x = _chatButton.center.x < CGRectGetMidX(b) ? CGRectGetMaxX(_chatButton.frame) + 8.0
                                                         : _chatButton.frame.origin.x - 8.0 - w;
    x = MAX(_launcher.safeAreaInsets.left + 4.0, MIN(b.size.width - w - 4.0, x));
    _chatToast.frame = CGRectMake(x, _chatButton.center.y - h / 2.0, w, h);
    _chatToast.lineBreakMode = NSLineBreakByTruncatingTail;
    [_launcher bringSubviewToFront:_chatToast];
    [UIView animateWithDuration:0.25 animations:^{ self->_chatToast.alpha = 1; }];
    [UIView animateWithDuration:0.4 delay:5.0 options:UIViewAnimationOptionAllowUserInteraction
                     animations:^{ self->_chatToast.alpha = 0; } completion:nil];
    UIImpactFeedbackGenerator* tap = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
    [tap impactOccurred];
}

- (void)openRanking
{
    if (self.presentedViewController) return;
    PESRankingViewController* page = [PESRankingViewController new];
    page.modalPresentationStyle = UIModalPresentationOverFullScreen;
    [self presentViewController:page animated:YES completion:nil];
}

- (void)skipReplayTapped
{
    pes::SkipReplay();
}

- (CGPoint)skipReplayClamp:(CGPoint)c
{
    const CGRect b = _game.bounds;
    const UIEdgeInsets safe = _game.safeAreaInsets;
    const CGFloat rx = _skipReplay.bounds.size.width / 2.0 + 6.0, ry = 19.0 + 6.0;
    c.x = MAX(safe.left + rx, MIN(b.size.width - safe.right - rx, c.x));
    c.y = MAX(ry, MIN(b.size.height - ry, c.y));
    return c;
}

- (void)skipReplayDragged:(UIPanGestureRecognizer*)pan
{
    if (pan.state == UIGestureRecognizerStateBegan) _skipDragging = true;
    const CGPoint t = [pan translationInView:_game];
    [pan setTranslation:CGPointZero inView:_game];
    _skipReplay.center = [self skipReplayClamp:CGPointMake(_skipReplay.center.x + t.x, _skipReplay.center.y + t.y)];
    if (pan.state == UIGestureRecognizerStateEnded || pan.state == UIGestureRecognizerStateCancelled ||
        pan.state == UIGestureRecognizerStateFailed) {
        const CGSize size = _game.bounds.size;
        if (size.width > 0 && size.height > 0) {
            NSUserDefaults* d = NSUserDefaults.standardUserDefaults;
            [d setDouble:_skipReplay.center.x / size.width forKey:@"skip_x"];
            [d setDouble:_skipReplay.center.y / size.height forKey:@"skip_y"];
        }
        _skipDragging = false;
    }
}

// ---- the chat over the running game -------------------------------------------------
- (CGPoint)gameChatClamp:(CGPoint)c
{
    const CGRect b = _game.bounds;
    const UIEdgeInsets safe = _game.safeAreaInsets;
    const CGFloat r = 22.0 + 6.0;
    c.x = MAX(safe.left + r, MIN(b.size.width - safe.right - r, c.x));
    c.y = MAX(r, MIN(b.size.height - r, c.y));
    return c;
}

- (void)gameChatDragged:(UIPanGestureRecognizer*)pan
{
    if (pan.state == UIGestureRecognizerStateBegan) _gameChatDragging = true;
    const CGPoint t = [pan translationInView:_game];
    [pan setTranslation:CGPointZero inView:_game];
    _gameChatButton.center = [self gameChatClamp:CGPointMake(_gameChatButton.center.x + t.x, _gameChatButton.center.y + t.y)];
    if (pan.state == UIGestureRecognizerStateEnded || pan.state == UIGestureRecognizerStateCancelled ||
        pan.state == UIGestureRecognizerStateFailed) {
        const CGSize size = _game.bounds.size;
        if (size.width > 0 && size.height > 0) {
            NSUserDefaults* d = NSUserDefaults.standardUserDefaults;
            [d setDouble:_gameChatButton.center.x / size.width forKey:@"game_chat_x"];
            [d setDouble:_gameChatButton.center.y / size.height forKey:@"game_chat_y"];
        }
        _gameChatDragging = false;
    }
}

- (void)showGameChatUnread:(NSInteger)unread
{
    _gameChatBadge.text = unread > 99 ? @"99+" : [NSString stringWithFormat:@"%ld", (long)unread];
    const CGFloat w = MAX(20.0, ceil([_gameChatBadge sizeThatFits:CGSizeMake(60, 20)].width) + 10.0);
    _gameChatBadge.frame = CGRectMake(44.0 - w + 6.0, -6.0, w, 20.0);
    _gameChatBadge.hidden = NO;
}

// "Save before you leave": the title keeps a changed game plan only when it saves, and it does
// that by itself only when a day begins.
- (void)showSaveReminder
{
    if (!_saveReminder) {
        _saveReminder = [UILabel new];
        _saveReminder.backgroundColor = [UIColor colorWithRed:0.07 green:0.09 blue:0.08 alpha:0.9];
        _saveReminder.textColor = UIColor.whiteColor;
        _saveReminder.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
        _saveReminder.textAlignment = NSTextAlignmentCenter;
        _saveReminder.adjustsFontSizeToFitWidth = YES;
        _saveReminder.layer.cornerRadius = 12;
        _saveReminder.clipsToBounds = YES;
        _saveReminder.userInteractionEnabled = NO;
        [_game addSubview:_saveReminder];
    }
    _saveReminder.text = PESTr(@"💾 เปลี่ยนแผนแล้ว เซฟก่อนออกจากโหมด ไม่งั้นแผนจะกลับเป็นแบบเดิม");
    const CGFloat w = MIN([_saveReminder sizeThatFits:CGSizeMake(900, 34)].width + 32, _game.bounds.size.width - 40);
    _saveReminder.frame = CGRectMake((_game.bounds.size.width - w) / 2.0, 14, w, 34);
    _saveReminder.alpha = 0;
    [_game bringSubviewToFront:_saveReminder];
    [UIView animateWithDuration:0.25 animations:^{ self->_saveReminder.alpha = 1; }];
    [UIView animateWithDuration:0.4 delay:6.0 options:UIViewAnimationOptionBeginFromCurrentState
                     animations:^{ self->_saveReminder.alpha = 0; } completion:nil];
}

// The chat beside the picture. With the ball in play the game is put on its own
// pause menu first, as when the player leaves the app (see
// applicationWillResignActive for why only then).
- (void)openGameChat
{
    if (self.presentedViewController) return;
    NSString* server = _statsURL.length ? _statsURL : [NSUserDefaults.standardUserDefaults stringForKey:@"stats_url"];
    if (!server.length) return;
    _gameChatBadge.hidden = YES;
    if ([NSUserDefaults.standardUserDefaults boolForKey:@"pause_on_leave"] && ios::possession::Mine(true) >= 0)
        [PESTouchControls tapStart];
    PESChatViewController* chat = [[PESChatViewController alloc] initWithServer:server device:PESKeyDeviceId()];
    chat.overGame = YES;
    [self presentViewController:chat animated:YES completion:nil];
}

// The bug form over the game, on the game's own pause menu like the chat.
- (void)openGameBugReport
{
    if (self.presentedViewController) return;
    if ([NSUserDefaults.standardUserDefaults boolForKey:@"pause_on_leave"] && ios::possession::Mine(true) >= 0)
        [PESTouchControls tapStart];
    [self showBugReport];
}

- (void)openChat
{
    if (self.presentedViewController) return;
    _chatBadge.hidden = YES;
    _chatToast.alpha = 0;
    NSString* server = _statsURL.length ? _statsURL : [NSUserDefaults.standardUserDefaults stringForKey:@"stats_url"];
    if (server.length == 0) {
        _status.text = PESTr(@"ต่ออินเทอร์เน็ตก่อน แล้วเปิดแชทอีกครั้ง");
        _status.hidden = NO;
        return;
    }
    [self presentViewController:[[PESChatViewController alloc] initWithServer:server device:PESKeyDeviceId()]
                       animated:YES completion:nil];
}

- (void)postStats:(NSString*)path then:(void (^)(NSDictionary* st))done
{
    if (_statsURL.length == 0) { if (done) done(nil); return; }
    NSURL* url = [NSURL URLWithString:[_statsURL stringByAppendingString:path]];
    if (!url) { if (done) done(nil); return; }
    NSMutableURLRequest* req = [NSMutableURLRequest requestWithURL:url];
    req.HTTPMethod = @"POST";
    [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    req.HTTPBody = [NSJSONSerialization dataWithJSONObject:@{ @"id": [self statsDeviceId] } options:0 error:nil];
    NSURLSessionConfiguration* cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    cfg.timeoutIntervalForRequest = 10.0;
    [[[NSURLSession sessionWithConfiguration:cfg] dataTaskWithRequest:req
        completionHandler:^(NSData* data, NSURLResponse* response, NSError* error) {
            const NSInteger status = [response isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse*)response).statusCode : 0;
            id obj = (data && !error && status == 200) ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
            dispatch_async(dispatch_get_main_queue(), ^{
                if (done) done([obj isKindOfClass:NSDictionary.class] ? obj : nil);
            });
        }] resume];
}

- (void)loadCommunityStats
{
    NSURL* manifest = [NSURL URLWithString:[kStoreBase stringByAppendingString:@"updates.json"]];
    NSURLSessionConfiguration* cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    cfg.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
    cfg.timeoutIntervalForRequest = 10.0;
    __weak PESViewController* weakSelf = self;
    [[[NSURLSession sessionWithConfiguration:cfg] dataTaskWithURL:manifest
        completionHandler:^(NSData* data, NSURLResponse* response, NSError* error) {
            id obj = (data && !error) ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
            NSString* stats = [obj isKindOfClass:NSDictionary.class] && [obj[@"stats_url"] isKindOfClass:NSString.class] ? obj[@"stats_url"] : nil;
            NSString* contact = [obj isKindOfClass:NSDictionary.class] && [obj[@"contact_url"] isKindOfClass:NSString.class] ? obj[@"contact_url"] : nil;
            dispatch_async(dispatch_get_main_queue(), ^{
                PESViewController* s = weakSelf;
                if (s && obj) {
                    NSUserDefaults* ud = NSUserDefaults.standardUserDefaults;
                    if ([contact hasPrefix:@"https://"]) [ud setObject:contact forKey:@"contact_url"];
                    else [ud removeObjectForKey:@"contact_url"];
                    const BOOL hide = ![s contactURL];
                    if (s->_contactHint.hidden != hide) { s->_contactHint.hidden = hide; [s.view setNeedsLayout]; }
                    NSString* donate = [obj[@"donate_qr_url"] isKindOfClass:NSString.class] ? obj[@"donate_qr_url"] : nil;
                    if ([donate hasPrefix:@"https://"]) [ud setObject:donate forKey:@"donate_qr_url"];
                    else [ud removeObjectForKey:@"donate_qr_url"];
                    NSString* abroad = [obj[@"donate_url"] isKindOfClass:NSString.class] ? obj[@"donate_url"] : nil;
                    if ([abroad hasPrefix:@"https://"]) [ud setObject:abroad forKey:@"donate_url"];
                    else [ud removeObjectForKey:@"donate_url"];
                    // The shared online server ("host" or "host:port", tools/pes18-server),
                    // used by the online test on the next PLAY.
                    NSString* online = [obj[@"online_server"] isKindOfClass:NSString.class] ? obj[@"online_server"] : nil;
                    if (online.length) [ud setObject:online forKey:@"online_server"];
                    else [ud removeObjectForKey:@"online_server"];
                    const BOOL hideDonate = ![s donateURL];
                    if (s->_donateButton.hidden != hideDonate) { s->_donateButton.hidden = hideDonate; [s.view setNeedsLayout]; }
                }
                if (!s || ![stats hasPrefix:@"https://"]) return;
                s->_statsURL = [stats hasSuffix:@"/"] ? [stats substringToIndex:stats.length - 1] : stats;
                [NSUserDefaults.standardUserDefaults setObject:s->_statsURL forKey:@"stats_url"];
                [s postStats:@"/open" then:^(NSDictionary* st) { if (st) [weakSelf applyCommunityStats:st]; }];
                [s startPresence];
            });
        }] resume];
}

// Tells the worker this install is open, once a minute, in the launcher and in matches,
// so the chat can show how many players are online. Skipped while in the background.
- (void)startPresence
{
    if (_presenceTimer) return;
    [self sendPresence];
    _presenceTimer = [NSTimer timerWithTimeInterval:60.0 target:self selector:@selector(sendPresence) userInfo:nil repeats:YES];
    [NSRunLoop.mainRunLoop addTimer:_presenceTimer forMode:NSRunLoopCommonModes];
}

- (void)sendPresence
{
    if (UIApplication.sharedApplication.applicationState == UIApplicationStateBackground) return;
    [self postStats:@"/ping" then:nil];
}

- (NSURL*)contactURL
{
    NSString* u = [NSUserDefaults.standardUserDefaults stringForKey:@"contact_url"];
    return [u hasPrefix:@"https://"] ? [NSURL URLWithString:u] : nil;
}

- (NSURL*)donateURL
{
    NSString* u = [NSUserDefaults.standardUserDefaults stringForKey:@"donate_qr_url"];
    return [u hasPrefix:@"https://"] ? [NSURL URLWithString:u] : nil;
}

- (void)donateTapped
{
    NSURL* url = [self donateURL];
    if (!url || self.presentedViewController) return;
    NSString* abroad = [NSUserDefaults.standardUserDefaults stringForKey:@"donate_url"];
    [self presentViewController:[[PESDonateViewController alloc] initWithURL:url
        abroad:[abroad hasPrefix:@"https://"] ? [NSURL URLWithString:abroad] : nil] animated:YES completion:nil];
}

// "by JPCPhone" / "👈 ติดต่อสอบถาม": open the owner's page (the Facebook app takes
// facebook.com links itself when it is installed).
- (void)contactTapped
{
    NSURL* url = [self contactURL];
    if (!url) return;
    [UIView animateWithDuration:0.1 animations:^{ self->_contactHint.alpha = 0.4; }
                     completion:^(BOOL) { [UIView animateWithDuration:0.15 animations:^{ self->_contactHint.alpha = 1.0; }]; }];
    [UIApplication.sharedApplication openURL:url options:@{} completionHandler:nil];
}

- (void)heartTapped
{
    NSUserDefaults* ud = NSUserDefaults.standardUserDefaults;
    if ([ud boolForKey:@"stats_hearted"]) {
        [UIView animateWithDuration:0.12 animations:^{ self->_heartButton.transform = CGAffineTransformMakeScale(1.08, 1.08); }
                         completion:^(BOOL) { [UIView animateWithDuration:0.12 animations:^{ self->_heartButton.transform = CGAffineTransformIdentity; }]; }];
        return;
    }
    _heartButton.enabled = NO;
    [self postStats:@"/heart" then:^(NSDictionary* st) {
        self->_heartButton.enabled = YES;
        if (!st) {
            [self patchAlert:PESTr(@"ส่งหัวใจไม่สำเร็จ") message:PESTr(@"ตรวจสอบอินเทอร์เน็ตแล้วลองใหม่อีกครั้งนะครับ")];
            return;
        }
        [ud setBool:YES forKey:@"stats_hearted"];
        [self applyCommunityStats:st];
        [UIView animateWithDuration:0.15 animations:^{ self->_heartButton.transform = CGAffineTransformMakeScale(1.12, 1.12); }
                         completion:^(BOOL) { [UIView animateWithDuration:0.2 animations:^{ self->_heartButton.transform = CGAffineTransformIdentity; }]; }];
    }];
}

// Tapped the launcher's "⟳ อัพเดท" button.
- (void)checkForUpdateTapped
{
    [self checkForUpdate:YES];  // manual check: always report the result to the player
}

// Show / hide a centered "checking for update" notice over the current screen.
- (void)showUpdateCheckingNotice:(BOOL)show
{
    if (show) {
        if (_updateCheckOverlay) return;
        UIView* host = self.view;
        UIView* box = [[UIView alloc] initWithFrame:CGRectZero];
        box.layer.cornerRadius = 26;
        PESGlassCard(box);
        box.alpha = 0.0;

        UIActivityIndicatorView* spin = [[UIActivityIndicatorView alloc]
            initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
        spin.color = UIColor.whiteColor;
        [spin startAnimating];

        UILabel* label = [UILabel new];
        label.text = PESTr(@"กำลังตรวจสอบอัพเดทล่าสุด…");
        label.textColor = UIColor.whiteColor;
        label.font = [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];

        UIStackView* stack = [[UIStackView alloc] initWithArrangedSubviews:@[spin, label]];
        stack.axis = UILayoutConstraintAxisHorizontal;
        stack.alignment = UIStackViewAlignmentCenter;
        stack.spacing = 12;
        stack.translatesAutoresizingMaskIntoConstraints = NO;
        [box addSubview:stack];
        box.translatesAutoresizingMaskIntoConstraints = NO;
        [host addSubview:box];
        [NSLayoutConstraint activateConstraints:@[
            [box.centerXAnchor constraintEqualToAnchor:host.centerXAnchor],
            [box.centerYAnchor constraintEqualToAnchor:host.centerYAnchor],
            [stack.leadingAnchor constraintEqualToAnchor:box.leadingAnchor constant:22],
            [stack.trailingAnchor constraintEqualToAnchor:box.trailingAnchor constant:-22],
            [stack.topAnchor constraintEqualToAnchor:box.topAnchor constant:16],
            [stack.bottomAnchor constraintEqualToAnchor:box.bottomAnchor constant:-16],
        ]];
        _updateCheckOverlay = box;
        [UIView animateWithDuration:0.2 animations:^{ box.alpha = 1.0; }];
    } else {
        UIView* box = _updateCheckOverlay;
        _updateCheckOverlay = nil;
        if (!box) return;
        [UIView animateWithDuration:0.2 animations:^{ box.alpha = 0.0; }
                         completion:^(BOOL f){ [box removeFromSuperview]; }];
    }
}

- (void)checkForUpdate:(BOOL)manual
{
    if (_updateChecking) return;
    _updateChecking = true;
    [self showUpdateCheckingNotice:YES];
    NSURL* manifest = [NSURL URLWithString:
        [kStoreBase stringByAppendingString:@"updates.json"]];
    if (!manifest) {
        _updateChecking = false;
        [self showUpdateCheckingNotice:NO];
        if (manual) [self showUpdateResultMessage:PESTr(@"ตรวจสอบอัพเดทไม่สำเร็จ ลองใหม่อีกครั้ง")];
        return;
    }
    NSURLSessionConfiguration* cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    cfg.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
    cfg.timeoutIntervalForRequest = 12.0;
    NSURLSession* session = [NSURLSession sessionWithConfiguration:cfg];
    __weak PESViewController* weakSelf = self;
    NSURLSessionDataTask* task = [session dataTaskWithURL:manifest
        completionHandler:^(NSData* data, NSURLResponse* response, NSError* error) {
            // Parse off the network thread, then act on the main thread.
            NSInteger latest = 0;
            NSString* ver = @"", *notes = @"", *url = @"", *ipa = @"", *sha256 = @"";
            NSDictionary* announcement = nil;
            BOOL ok = NO;
            if (data && !error) {
                id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
                if ([obj isKindOfClass:NSDictionary.class]) {
                    NSDictionary* m = (NSDictionary*)obj;
                    latest = [m[@"latest_build"] integerValue];
                    ver = [m[@"version"] isKindOfClass:NSString.class] ? m[@"version"] : @"";
                    notes = [m[@"notes"] isKindOfClass:NSString.class] ? m[@"notes"] : @"";
                    url = [m[@"url"] isKindOfClass:NSString.class] ? m[@"url"] : @"";
                    ipa = [m[@"ipa_url"] isKindOfClass:NSString.class] ? m[@"ipa_url"] : @"";
                    sha256 = [m[@"ipa_sha256"] isKindOfClass:NSString.class] ? m[@"ipa_sha256"] : @"";
                    announcement = [m[@"announcement"] isKindOfClass:NSDictionary.class] ? m[@"announcement"] : nil;
                    ok = (latest > 0);
                }
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                PESViewController* s = weakSelf;
                if (!s) return;
                s->_updateChecking = false;
                [s showUpdateCheckingNotice:NO];
                if (!ok) {
                    if (manual) [s showUpdateResultMessage:PESTr(@"ตรวจสอบอัพเดทไม่สำเร็จ ตรวจสอบอินเทอร์เน็ตแล้วลองใหม่")];
                    return;
                }
                void (^tellUpdate)(void) = ^{
                    PESViewController* v = weakSelf;
                    if (!v) return;
                    const NSInteger current = [[NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleVersion"] integerValue];
                    if (latest <= current) {
                        [PESUpdater removeDownloads];
                        if (manual) [v showUpdateResultMessage:PESTr(@"คุณใช้เวอร์ชันล่าสุดแล้ว ✓")];
                        return;
                    }
                    if (!manual) {
                        NSString* skip = [NSUserDefaults.standardUserDefaults stringForKey:@"update_skip_build"];
                        if (skip && skip.integerValue == latest) return;  // honoured only for the silent launch check
                    }
                    [v showUpdateAlertForBuild:latest version:ver notes:notes url:url ipa:ipa sha256:sha256];
                };
                // The owner's announcement comes first, then the update notice.
                if (manual || ![s showAnnouncement:announcement then:tellUpdate]) tellUpdate();
            });
        }];
    [task resume];
}

// The owner's announcement: updates.json "announcement" { id, title, text, and
// optionally title_en, text_en }. Shown at every launch until the player mutes it; a
// new id shows it again. "{ram}" in the text becomes what this app may use on this
// phone. Returns NO, without calling `next`, when there is nothing to show.
- (BOOL)showAnnouncement:(NSDictionary*)news then:(void (^)(void))next
{
    NSString* (^field)(NSString*) = ^NSString*(NSString* key) {
        NSString* english = [key stringByAppendingString:@"_en"];
        if (PESEnglish() && [news[english] isKindOfClass:NSString.class] && [news[english] length]) return news[english];
        return [news[key] isKindOfClass:NSString.class] ? news[key] : @"";
    };
    NSString* text = field(@"text");
    NSString* newsId = [news[@"id"] isKindOfClass:NSString.class] ? news[@"id"] : @"";
    if (!text.length || !newsId.length || g_started.load()) return NO;
    NSUserDefaults* d = NSUserDefaults.standardUserDefaults;
    if ([[d stringForKey:@"announcement_muted"] isEqualToString:newsId]) return NO;
    NSString* ram = [NSString stringWithFormat:PESTr(@"เครื่องนี้แอพใช้แรมได้ %u MB"), android::perf::AvailableMemoryMB()];
    ram = [([self memoryIsUnlocked] ? @"✅ " : @"⚠️ ") stringByAppendingString:ram];
    text = [text stringByReplacingOccurrencesOfString:@"{ram}" withString:ram];
    NSString* title = field(@"title");
    UIAlertController* a = [UIAlertController alertControllerWithTitle:title.length ? title : PESTr(@"📢 ประกาศ")
                                                              message:text
                                                       preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:PESTr(@"ไม่ต้องแสดงอีก") style:UIAlertActionStyleDefault
        handler:^(UIAlertAction*) { [d setObject:newsId forKey:@"announcement_muted"]; next(); }]];
    [a addAction:[UIAlertAction actionWithTitle:PESTr(@"รับทราบ") style:UIAlertActionStyleCancel
        handler:^(UIAlertAction*) { next(); }]];
    UIViewController* top = self;
    while (top.presentedViewController) top = top.presentedViewController;
    [top presentViewController:a animated:YES completion:nil];
    return YES;
}

// A small informational alert for the manual check (up to date / failed).
- (void)showUpdateResultMessage:(NSString*)message
{
    UIAlertController* a = [UIAlertController alertControllerWithTitle:PESTr(@"ตรวจสอบอัพเดท")
                                                              message:message
                                                       preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:PESTr(@"ตกลง") style:UIAlertActionStyleDefault handler:nil]];
    UIViewController* top = self;
    while (top.presentedViewController) top = top.presentedViewController;
    [top presentViewController:a animated:YES completion:nil];
}

- (void)showUpdateAlertForBuild:(NSInteger)build version:(NSString*)version notes:(NSString*)notes url:(NSString*)url
                            ipa:(NSString*)ipa sha256:(NSString*)sha256
{
    NSString* head = version.length ? [NSString stringWithFormat:PESTr(@"เวอร์ชัน %@ (build %ld)"), version, (long)build]
                                    : [NSString stringWithFormat:@"build %ld", (long)build];
    NSString* message = notes.length ? [NSString stringWithFormat:@"%@\n\n%@", head, notes] : head;
    UIAlertController* a = [UIAlertController alertControllerWithTitle:PESTr(@"มีอัพเดทใหม่ 🎉")
                                                              message:message
                                                       preferredStyle:UIAlertControllerStyleAlert];
    NSURL* link = url.length ? [NSURL URLWithString:url] : nil;
    NSURL* direct = ipa.length ? [NSURL URLWithString:ipa] : nil;
    if (link || direct) {
        __weak PESViewController* weakSelf = self;
        [a addAction:[UIAlertAction actionWithTitle:PESTr(@"อัพเดท") style:UIAlertActionStyleDefault
            handler:^(UIAlertAction* _) {
                PESViewController* s = weakSelf;
                if (s) [PESUpdater offerBuild:build page:link ipa:direct sha256:sha256 from:s];
            }]];
    }
    [a addAction:[UIAlertAction actionWithTitle:PESTr(@"ข้ามเวอร์ชันนี้") style:UIAlertActionStyleDestructive
        handler:^(UIAlertAction* _) {
            [NSUserDefaults.standardUserDefaults setObject:[NSString stringWithFormat:@"%ld", (long)build]
                                                    forKey:@"update_skip_build"];
        }]];
    [a addAction:[UIAlertAction actionWithTitle:PESTr(@"ภายหลัง") style:UIAlertActionStyleCancel handler:nil]];

    UIViewController* top = self;
    while (top.presentedViewController) top = top.presentedViewController;
    [top presentViewController:a animated:YES completion:nil];
}

- (void)chooseGameImage
{
    if (g_installing.load() || g_importingDisc.load() || g_started.load()) return;
    // Keep a previous installation error visible if the picker is cancelled.
    // A newly copied ISO clears the flag in documentPicker:didPickDocumentsAtURLs:.
    _playRequested = false;
    UIDocumentPickerViewController* picker = [[UIDocumentPickerViewController alloc]
        initWithDocumentTypes:@[@"public.iso-image", @"public.data"]
        inMode:UIDocumentPickerModeImport];
    picker.delegate = self;
    picker.allowsMultipleSelection = YES;   // the pieces of a split image are picked together
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController*)controller didPickDocumentsAtURLs:(NSArray<NSURL*>*)urls
{
    if (_pickingKey)
    {
        _pickingKey = false;
        NSURL* picked = urls.firstObject;
        NSString* holder = nil, * why = nil;
        if (picked && PESCheckKeyFile(picked.path, &holder, &why)) {
            NSString* target = PESKeyCandidates().firstObject;   // Documents/JPCPhone.key
            [NSFileManager.defaultManager removeItemAtPath:target error:nil];
            [NSFileManager.defaultManager copyItemAtPath:picked.path toPath:target error:nil];
            _status.text = [NSString stringWithFormat:PESTr(@"🔑 ใส่ไฟล์กุญแจแล้ว · ของ %@"), holder];
            [self relayoutSmoothly];
        } else {
            _status.text = why ?: PESTr(@"ไฟล์กุญแจไม่ถูกต้อง");
        }
        _status.hidden = NO;
        return;
    }
    if (_pickingSaves)
    {
        _pickingSaves = false;
        // The picker is still dismissing; present the progress alert after it.
        dispatch_async(dispatch_get_main_queue(), ^{ [self installPickedSaves:urls]; });
        return;
    }
    if (_pickingMods)
    {
        _pickingMods = false;
        // Picked mods go through the same import as the patch store: a .zip or an
        // Xbox CON package is unpacked into Mods, a plain .cpk is moved there.
        std::filesystem::path ext = std::filesystem::path(g_modsFolder).parent_path();
        const std::string inbox = (ext / "PatchInbox").string(), saves = (ext / "saves").string();
        const std::string mods = g_modsFolder;
        MakeFolder(inbox); MakeFolder(mods); MakeFolder(saves);
        NSFileManager* fm = NSFileManager.defaultManager;
        NSUInteger copied = 0;
        for (NSURL* modURL in urls)
        {
            BOOL scoped = [modURL startAccessingSecurityScopedResource];
            NSString* target = UniqueImportDestination([NSString stringWithUTF8String:inbox.c_str()],
                                                       modURL.lastPathComponent);
            NSError* copyError = nil;
            if ([fm moveItemAtURL:modURL toURL:[NSURL fileURLWithPath:target] error:&copyError] ||
                [fm copyItemAtURL:modURL toURL:[NSURL fileURLWithPath:target] error:&copyError]) copied++;
            else LOGW("ios: could not import MOD %s: %s", modURL.lastPathComponent.UTF8String,
                     copyError.localizedDescription.UTF8String);
            if (scoped) [modURL stopAccessingSecurityScopedResource];
        }
        if (!copied) return;
        UIAlertController* busy = [UIAlertController alertControllerWithTitle:PESTr(@"กำลังแตกไฟล์และติดตั้ง MOD…")
            message:[NSString stringWithFormat:PESTr(@"%lu ไฟล์ · ไฟล์ใหญ่อาจใช้เวลาสักครู่"), (unsigned long)copied]
            preferredStyle:UIAlertControllerStyleAlert];
        dispatch_async(dispatch_get_main_queue(), ^{ [self presentViewController:busy animated:YES completion:nil]; });
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            std::string report;
            install::PatchFolders folders{ inbox, mods, saves };
            const int imported = install::ImportPatches(folders, report);
            std::string repairReport;
            install::RepairModPackages(mods, saves, repairReport);
            install::MergeDpFileLists(mods, repairReport);
            PESModsTakeStock(false);
            LOGI("ios: mod picker imported %d:\n%s%s", imported, report.c_str(), repairReport.c_str());
            dispatch_async(dispatch_get_main_queue(), ^{
                [busy dismissViewControllerAnimated:YES completion:^{
                    if (imported > 0)
                        [self patchAlert:PESTr(@"ติดตั้ง MOD / PATCH แล้ว ✓")
                                 message:PESTr(@"เก็บไว้ที่ PES2018/Mods · ถ้าเกมเปิดอยู่ให้ปิดแอปสนิทแล้วเปิดใหม่")];
                    else
                        [self patchAlert:PESTr(@"นำเข้าไม่สำเร็จ")
                                 message:PESTr(@"ไฟล์ที่เลือกไม่ใช่ MOD / PATCH ที่นำเข้าได้ (.cpk, .zip หรือแพ็กเกจ Xbox)")];
                }];
            });
        });
        return;
    }
    NSURL* source = urls.firstObject;
    if (urls.count > 1) {
        // The pieces of a split image: move the imported copies side by side into Downloads
        // (a rename, not a copy) and install from piece 1. They are read as one image.
        NSFileManager* fm = NSFileManager.defaultManager;
        NSString* folder = [NSString stringWithUTF8String:g_downloadsFolder.c_str()];
        [fm createDirectoryAtPath:folder withIntermediateDirectories:YES attributes:nil error:nil];
        source = nil;
        for (NSURL* piece in urls) {
            NSString* target = [folder stringByAppendingPathComponent:piece.lastPathComponent];
            [fm removeItemAtPath:target error:nil];
            if (![fm moveItemAtPath:piece.path toPath:target error:nil]) continue;
            std::vector<std::filesystem::path> pieces;
            if (install::SplitImageParts(std::filesystem::path(target.fileSystemRepresentation), pieces))
                source = [NSURL fileURLWithPath:target];
        }
        if (!source) {
            _status.text = PESTr(@"ไฟล์ที่เลือกไม่ครบชุด: ต้องมีส่วนที่ 1 และทุกส่วนเรียงเลขต่อกัน");
            _status.hidden = NO;
            return;
        }
    }
    if (!source || g_importingDisc.exchange(true)) return;
    _playRequested = false; // importing a disc installs it; PLAY GAME starts it later
    g_installFailed.store(false);

    // UIDocumentPickerModeImport has already placed an app-owned copy in the
    // document import area. Use that URL directly: copying it again into
    // Documents/Downloads duplicates a multi-GB ISO and needlessly exhausts
    // the app container. The installer reads this imported copy in place.
    NSString* sourcePath = source.path;
    BOOL regularFile = NO;
    BOOL exists = [[NSFileManager defaultManager] fileExistsAtPath:sourcePath isDirectory:&regularFile];
    if (!exists || regularFile) {
        g_importingDisc.store(false);
        _status.text = PESTr(@"ไม่พบไฟล์ ISO ที่เลือก หรือไฟล์ไม่ถูกต้อง");
        _status.hidden = NO;
        [_game bringSubviewToFront:_status];
        return;
    }
    g_selectedDiscImage = sourcePath.UTF8String ?: "";
    g_installFailed.store(false);
    _status.text = [NSString stringWithFormat:PESTr(@"เลือก %@ แล้ว\\nกำลังตรวจสอบและติดตั้งโดยไม่คัดลอก ISO ซ้ำ…"), source.lastPathComponent];
    _status.hidden = NO;
    [_game bringSubviewToFront:_status];
    g_importingDisc.store(false);
    [self startWhenFilesAreThere];
}

- (void)documentPickerWasCancelled:(UIDocumentPickerViewController*)controller
{
    // Reset the MOD-picker mode on cancellation. Otherwise the next ISO
    // selection is incorrectly routed through the MOD import branch.
    _pickingKey = false;
    _pickingSaves = false;
    if (_pickingMods) {
        _pickingMods = false;
        _status.text = PESTr(@"ยกเลิกการเลือกไฟล์ MOD แล้ว");
        _status.hidden = NO;
        [_game bringSubviewToFront:_status];
    }
}

// The console's whole 4 GB address space is reserved in one piece (guest_memory.cpp). iOS
// gives an app on a device with 3 GB of RAM or less (iPhone XR) too little address space for
// that, unless it is signed with extended-virtual-addressing; the game then ended at once
// without a word. This is address space, not RAM: trying it costs nothing.
- (BOOL)hasRoomForTheGame
{
    constexpr size_t space = size_t(1) << 32;
    void* at = mmap(nullptr, space, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON | MAP_NORESERVE, -1, 0);
    if (at == MAP_FAILED) return NO;
    munmap(at, space);
    return YES;
}

- (void)tellNoRoomForTheGame
{
    LOGW("ios: no 4 GB of address space (%u MB of RAM); signed without extended-virtual-addressing?",
         android::perf::TotalMemoryMB());
    UIAlertController* a = [UIAlertController alertControllerWithTitle:PESTr(@"เครื่องนี้ยังเริ่มเกมไม่ได้")
        message:PESTr(@"เครื่องแรม 3 GB (เช่น iPhone XR) ต้องเซ็นแอพใหม่โดยเปิด 2 ตัวเลือกนี้\n\n"
            "• extended virtual addressing (จำเป็น)\n• increased memory limit (ช่วยลดการเด้ง)\n\n"
            "ใบเซ็นต้องรองรับด้วย ถ้าเซ็นแล้วยังขึ้นข้อความนี้ ให้ถามร้านที่ออกใบเซ็น\n\n"
            "เกมแนะนำแรม 4 GB ขึ้นไป เครื่องแรม 3 GB เข้าเกมได้แล้วก็ยังอาจเด้ง")
        preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:PESTr(@"ตกลง") style:UIAlertActionStyleDefault handler:nil]];
    if (!self.presentedViewController) [self presentViewController:a animated:YES completion:nil];
}

- (void)startWhenFilesAreThere
{
    // Do not auto-install an older image or replace launcher state while a
    // multi-gigabyte document-picker import is still copying in the background.
    if (g_importingDisc.load()) return;
    // Hold game start while patch archives are being unpacked (tick() refreshes
    // the notice and calls here again once g_repairingPatches clears).
    if (g_repairingPatches.load())
    {
        // Set here too: the patches can be done before the first tick sees them being
        // prepared, and nothing would call back (the launcher then never found the game).
        _wasRepairing = true;
        _launcher.hidden = NO;
        _touch.hidden = YES;
        std::lock_guard lock(g_repairLock);
        _status.hidden = NO;
        _status.text = [NSString stringWithUTF8String:g_repairText.c_str()];
        [_downloadPanel bringSubviewToFront:_status];
        return;
    }
    if (IsGameInstalled())
    {
        if (!_playRequested)
        {
            _launcher.hidden = NO;
            _touch.hidden = YES;
            _chooseISO.hidden = YES;
            _downloadMainButton.hidden = YES;
            _downloadBackupButton.hidden = YES;
            _downloadURLButton.hidden = YES;
            if (_playButton.hidden) { _playButton.hidden = NO; [self relayoutSmoothly]; }
            [_waitForFiles invalidate]; _waitForFiles = nil;
            _status.text = PESPlain(PESTr(@"🟢 ไฟล์เกมพร้อมแล้ว · กด PLAY GAME เพื่อเริ่ม"));
            _status.textColor = PESGood();
            _status.hidden = NO;
            [_downloadPanel bringSubviewToFront:_status];
            return;
        }
        if (![self hasRoomForTheGame])
        {
            _playRequested = false;
            [self startWhenFilesAreThere];   // back to "press PLAY"
            [self tellNoRoomForTheGame];
            return;
        }
        // Keep the launcher visible while the renderer boots. Hiding it here
        // exposed the CAMetalLayer's black clear colour whenever Vulkan/XEX
        // startup stalled, leaving the player with no feedback and no way back.
        // The first confirmed presenter status ("Running on ...") hides it in tick().
        _launcher.hidden = NO;
        _touch.hidden = YES;
        _chooseISO.hidden = YES;
        [_waitForFiles invalidate];
        _waitForFiles = nil;
        _status.text = ios::l10n::Tr(ios::l10n::msg::kLoading);
        _status.hidden = NO;
        [self stopLauncherMusic];
        if (!g_started.exchange(true))
        {
            _statusGone = false;
            android::SetStatus("Starting game...");
            if (!StartGameThread())
            {
                g_started.store(false);
                _status.text = ios::l10n::Tr(ios::l10n::msg::kThreadFail);
            }
            else PESReportsGameRunning(true);
        }
        return;
    }
    if (g_installFailed.load())
    {
        std::lock_guard lock(g_installLock);
        _launcher.hidden = NO; _touch.hidden = YES; _chooseISO.hidden = NO;
        _status.hidden = NO;
        _status.text = [NSString stringWithUTF8String:g_installText.c_str()];
        [_game bringSubviewToFront:_status];
        return;
    }
    if (g_installing.load())
    {
        std::lock_guard lock(g_installLock);
        // The status label belongs to the launcher download panel. Never hide
        // its parent during installation: doing so leaves the CAMetalLayer's
        // black background as the only visible content (the original black
        // screen on cold launch when an ISO is present).
        _launcher.hidden = NO;
        _touch.hidden = YES;
        _downloadStatus.hidden = NO;
        _downloadStatus.text = [NSString stringWithUTF8String:g_installText.c_str()];
        [_downloadPanel bringSubviewToFront:_downloadStatus];
        LOGI("ios: launcher kept visible during ISO installation");
        return;
    }
    const std::string image = FindDiscImage();
    if (!image.empty())
    {
        g_installing.store(true);
        {
            std::lock_guard lock(g_installLock);
            g_installText = ios::l10n::T(ios::l10n::msg::kInstalling);
        }
        // Show the launcher while auto-installing. The progress/status view
        // is nested inside _downloadPanel, which itself is inside _launcher.
        // Hiding _launcher here made startup appear completely black.
        _launcher.hidden = NO;
        _touch.hidden = YES;
        _downloadProgress.progress = 0.0f;
        _downloadStatus.hidden = NO;
        _downloadStatus.text = PESTr(@"กำลังเตรียมติดตั้งไฟล์ ISO…");
        [_downloadPanel bringSubviewToFront:_downloadStatus];
        LOGI("ios: auto-install started; launcher remains visible");
        if (!_waitForFiles)
            _waitForFiles = [NSTimer scheduledTimerWithTimeInterval:0.5 target:self
                                                           selector:@selector(startWhenFilesAreThere)
                                                           userInfo:nil repeats:YES];
        [UIApplication.sharedApplication setIdleTimerDisabled:YES];
        std::thread([image] {
            std::string error;
            LOGI("ios: installing from %s", image.c_str());
            const bool ok = install::InstallFrom(image, error, &InstallReport, nullptr);
            // Remove the imported ISO only after the installer reports success.
            if (ok) {
                RemoveInstalledDiscImage(image);
                g_selectedDiscImage.clear();
            }
            else
            {
                std::lock_guard lock(g_installLock);
                g_installText = std::string(ios::l10n::T(ios::l10n::msg::kInstallFailed)) + error +
                                ios::l10n::T(ios::l10n::msg::kInstallFailedTail);
            }
            // Success: the next check finds default.xex and starts the game.
            // Failure: the message stays, and the image is not tried again until the app restarts.
            g_installing.store(false);
            if (!ok) g_installFailed.store(true);
        }).detach();
        _downloadStatus.text = PESTr(@"กำลังเตรียมติดตั้งไฟล์ ISO…");
        return;
    }
    _launcher.hidden = NO;
    _touch.hidden = YES;
    _chooseISO.hidden = YES;
    // PES 2018 has no download links: these stay hidden (the install page is in the panel).
    _downloadMainButton.hidden = YES;
    _downloadBackupButton.hidden = YES;
    _downloadURLButton.hidden = YES;
    // This runs on every poll while no game is found: relayout only when PLAY changes,
    // or the launcher is redrawn twice a second and flickers.
    if (!_playButton.hidden) { _playButton.hidden = YES; [self relayoutSmoothly]; }
    _status.text = PESPlain(PESTr(@"🔴 ตรวจไม่พบไฟล์เกม · เลือกดาวน์โหลดหรือนำเข้า ISO"));
    _status.textColor = UIColor.whiteColor;
    _status.hidden = NO;
    [_downloadPanel bringSubviewToFront:_status];
    if (!_waitForFiles)
        _waitForFiles = [NSTimer scheduledTimerWithTimeInterval:2.0 target:self
                                                       selector:@selector(startWhenFilesAreThere)
                                                       userInfo:nil repeats:YES];
}

// Once a display frame: the pads, and the status line until the game draws.
- (void)tick
{
    [self pollControllers];
    // While patch archives unpack on the background thread, keep the notice fresh
    // on the launcher; the moment it finishes, pick up where startup left off
    // (show PLAY, or start the game if the player already tapped PLAY).
    {
        const bool repairing = g_repairingPatches.load();
        if (repairing)
        {
            std::lock_guard lock(g_repairLock);
            _launcher.hidden = NO;
            _status.hidden = NO;
            _status.text = [NSString stringWithUTF8String:g_repairText.c_str()];
            [_downloadPanel bringSubviewToFront:_status];
            _wasRepairing = true;
            return;
        }
        if (_wasRepairing)
        {
            _wasRepairing = false;
            [self startWhenFilesAreThere];
        }
    }
    if (_thermalHUD) _thermalHUD.hidden = !(g_started.load() && (PESHudShowsFPS() || PESHudShowsDetails()));
    // The floating ball rides along during a running match and sits on top.
    if (_ball) {
        const BOOL showBall = g_started.load() && _playRequested && _statusGone &&
                              [NSUserDefaults.standardUserDefaults boolForKey:@"show_ball"];
        if (_ball.hidden != !showBall) _ball.hidden = !showBall;
        // Only reorder the view on the hidden->shown change, not every frame:
        // a per-frame bringSubviewToFront dirties the layer tree 60x/s and makes
        // dragging the ball stutter.
        if (showBall && !_ballShown) [_game bringSubviewToFront:_ball];
        _ballShown = showBall;
    }
    if (g_started.load() && pes::TakePlanChanged() && _saveReminders < 3) {
        ++_saveReminders;
        [self showSaveReminder];
    }
    if (_skipReplay) {
        const BOOL show = g_started.load() && _statusGone && pes::ReplaySkippable();
        if (_skipReplay.hidden != !show) {
            _skipReplay.hidden = !show;
            if (show) {
                // With a pad: the picture of the button that does the same (pollControllers).
                NSString* symbol = nil;
                for (GCController* c in GCController.controllers)
                    if (GCExtendedGamepad* g = c.extendedGamepad) {
                        GCControllerButtonInput* skip = g.buttonOptions ?: g.rightThumbstickButton;
                        symbol = skip.sfSymbolsName;
                        if (symbol) break;
                    }
                [_skipReplay setImage:symbol ? [UIImage systemImageNamed:symbol] : nil forState:UIControlStateNormal];
                _skipReplay.tintColor = UIColor.whiteColor;
                _skipReplay.bounds = CGRectMake(0, 0, _skipReplay.currentImage ? 128.0 : 96.0, 38.0);
                _skipReplay.center = [self skipReplayClamp:_skipReplay.center];
                [_game bringSubviewToFront:_skipReplay];
            }
        }
    }
    if (_gameChatButton) {
        const BOOL show = g_started.load() && _playRequested && _statusGone &&
                          [NSUserDefaults.standardUserDefaults boolForKey:@"chat_in_match"];
        if (_gameChatButton.hidden != !show) _gameChatButton.hidden = !show;
        if (show && !_gameChatShown) {
            // Under the ball, so its open menu is never covered.
            [_game insertSubview:_gameChatButton belowSubview:_ball];
            [self checkChat];
        }
        _gameChatShown = show;
        if (_ball && _gameChatButton.alpha != _ball.alpha) _gameChatButton.alpha = _ball.alpha;   // one opacity for both
    }
    if (_thermalHUD && g_started.load() && CACurrentMediaTime() - _fpsShown > 0.5)
    {
        _fpsShown = CACurrentMediaTime();
        const android::Stats stats = android::GetStats();
        // Refresh performance and memory readings twice per second.
        [_thermalHUD updateFPS:stats.fps thermalState:NSProcessInfo.processInfo.thermalState];
        [_game bringSubviewToFront:_thermalHUD];
    }
    if (g_started.load()) [self trackMatchSummary];
    if (_statusGone) return;
    [self refreshTransferControls];
    const std::string status = android::Status();
    if (status.rfind("Game frame ready:", 0) == 0)
    {
        // Do not reveal a blank surface: the presenter sets this only after
        // vkQueuePresentKHR accepts the first real game image.
        _launcher.hidden = YES;
        [_snow removeFromSuperview];
        _snow = nil;
        _touch.hidden = NO;
        _status.hidden = YES;
        _statusGone = true;
        LOGI("ios: first game frame confirmed; launcher dismissed");
    }
    else if (!status.empty())
    {
        _status.hidden = NO;
        _status.text = [NSString stringWithUTF8String:status.c_str()];
        [_game bringSubviewToFront:_status];
    }
}

- (void)pollControllers
{
    NSArray<GCController*>* controllers = GCController.controllers;
    // Two players on one phone: with "pad_player2" on, the touch controls
    // stay player 1 and the first controller is player 2 (the game's
    // controller 2), so it can pick the other team. Off, a controller takes
    // over from the touch controls as player 1. Two controllers are always
    // players 1 and 2.
    const bool padIsPlayer2 = [NSUserDefaults.standardUserDefaults boolForKey:@"pad_player2"];
    const uint32_t first = padIsPlayer2 ? 1 : 0;
    uint32_t user = first;
    for (GCController* controller in controllers)
    {
        GCExtendedGamepad* g = controller.extendedGamepad;
        if (!g || user >= 4) continue;
        android::input::Pad pad;
        namespace b = android::input;
        auto set = [&](bool on, uint16_t bit) { if (on) pad.buttons |= bit; };
        set(g.buttonA.pressed, b::kA);
        set(g.buttonB.pressed, b::kB);
        set(g.buttonX.pressed, b::kX);
        set(g.buttonY.pressed, b::kY);
        set(g.leftShoulder.pressed, b::kLeftShoulder);
        set(g.rightShoulder.pressed, b::kRightShoulder);
        set(g.dpad.up.pressed, b::kDpadUp);
        set(g.dpad.down.pressed, b::kDpadDown);
        set(g.dpad.left.pressed, b::kDpadLeft);
        set(g.dpad.right.pressed, b::kDpadRight);
        set(g.buttonMenu.pressed, b::kStart);
        set(g.buttonOptions && g.buttonOptions.pressed, b::kBack);
        set(g.leftThumbstickButton && g.leftThumbstickButton.pressed, b::kLeftThumb);
        set(g.rightThumbstickButton && g.rightThumbstickButton.pressed, b::kRightThumb);
        // View / Create / Select does what the skip button on the screen does while that is up
        // (the right stick's click on a pad without one). The title does not see that press.
        const uint16_t skipBit = g.buttonOptions ? b::kBack : b::kRightThumb;
        const bool skipDown = (pad.buttons & skipBit) != 0;
        if (skipDown && !_padSkipHeld[user] && !_padSkipSeen[user] && pes::ReplaySkippable()) {
            _padSkipHeld[user] = true;
            pes::SkipReplay();
        }
        _padSkipSeen[user] = skipDown;
        if (!skipDown) _padSkipHeld[user] = false;
        else if (_padSkipHeld[user]) pad.buttons &= uint16_t(~skipBit);
        auto axis = [](float v) { return int16_t(std::lround(std::max(-1.0f, std::min(1.0f, v)) * 32767.0f)); };
        pad.leftX = axis(g.leftThumbstick.xAxis.value);
        pad.leftY = axis(g.leftThumbstick.yAxis.value);
        pad.rightX = axis(g.rightThumbstick.xAxis.value);
        pad.rightY = axis(g.rightThumbstick.yAxis.value);
        pad.leftTrigger = uint8_t(std::lround(g.leftTrigger.value * 255.0f));
        pad.rightTrigger = uint8_t(std::lround(g.rightTrigger.value * 255.0f));
        android::input::SetHardwarePad(user, pad);
        user++;
    }
    // Connected or not is only told on a change: input.cpp logs every call,
    // and once a display frame filled the log with "pad gone" lines.
    for (uint32_t u = 0; u < 4; u++)
    {
        const bool connected = u >= first && u < user;
        if (connected != _padConnected[u])
        {
            _padConnected[u] = connected;
            android::input::SetHardwarePadConnected(u, connected);
        }
    }
    // The on-screen controls give way to a real pad.
    // Keep them hidden on the launcher and until the first real game frame is presented.
    // A connected hardware controller still hides the touch controls — except
    // while the game is on a TV, where the phone itself is the gamepad.
    const BOOL hide = (!padIsPlayer2 && user > 0 && !_onTV) || !_playRequested || !g_started.load() || !_statusGone;
    if (_touch.hidden != hide) _touch.hidden = hide;
}
@end

// ---- the application ------------------------------------------------------------
@interface PESAppDelegate : UIResponder <UIApplicationDelegate>
@property (nonatomic, strong) UIWindow* window;
@end

@implementation PESAppDelegate
- (BOOL)application:(UIApplication*)application didFinishLaunchingWithOptions:(NSDictionary*)options
{
    // Documents is what the Files app shows: the game, the log, the switches.
    // Application Support holds the caches; Caches is scratch.
    android::Paths paths;
    paths.external = Folder(NSDocumentDirectory);
    paths.files = Folder(NSApplicationSupportDirectory) + "/pes18";
    paths.cache = Folder(NSCachesDirectory);
    MakeFolder(paths.files);
    // Documents is exposed by iOS as On My iPhone/PES2018 when file sharing
    // is enabled. Keep all user-managed content in this visible root.
    const std::string legacyGame = paths.external + "/game";
    g_gameFolder = paths.external + "/Game";
    g_downloadsFolder = paths.external + "/Downloads";
    g_modsFolder = paths.external + "/Mods";
    g_logsFolder = paths.external + "/Logs";
    MakeFolder(paths.external);
    MakeFolder(g_downloadsFolder);
    MakeFolder(g_modsFolder);
    MakeFolder(g_logsFolder);
    // The skip list shipped in the app (mod-pack entries that hang a match,
    // cpk_watch.cpp) goes into Mods/skip.txt when there is none: one the player
    // put there or edited is never replaced.
    if (NSString* bundled = [NSBundle.mainBundle pathForResource:@"skip" ofType:@"txt"]) {
        NSString* dest = [NSString stringWithUTF8String:(g_modsFolder + "/skip.txt").c_str()];
        NSFileManager* sfm = NSFileManager.defaultManager;
        if (![sfm fileExistsAtPath:dest]) {
            NSError* skipError = nil;
            if ([sfm copyItemAtPath:bundled toPath:dest error:&skipError]) LOGI("ios: installed Mods/skip.txt from the app");
            else LOGW("ios: could not install Mods/skip.txt: %s", skipError.localizedDescription.UTF8String);
        }
    }
    // The game reads the mod overlay from PES17_MOD_DIR (files.cpp ModDir); without
    // this it fell back to Game/mods while every import wrote to PES2017/Mods, so no
    // patch ever applied. Point the overlay at the folder the imports fill.
    setenv("PES17_MOD_DIR", g_modsFolder.c_str(), 1);
    // Migrate the previous lowercase Game directory without overwriting data.
    NSFileManager* fm = NSFileManager.defaultManager;
    BOOL isDirectory = NO;
    NSString* legacyPath = [NSString stringWithUTF8String:legacyGame.c_str()];
    NSString* gamePath = [NSString stringWithUTF8String:g_gameFolder.c_str()];
    if ([fm fileExistsAtPath:legacyPath isDirectory:&isDirectory] && isDirectory &&
        ![fm fileExistsAtPath:gamePath]) {
        NSError* migrationError = nil;
        if (![fm moveItemAtPath:legacyPath toPath:gamePath error:&migrationError])
            LOGW("ios: legacy Game folder migration failed: %s", migrationError.localizedDescription.UTF8String);
    }
    MakeFolder(g_gameFolder);
    android::SetPaths(paths);

    // Chat notifications while the app is in the background (chat.h).
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    [application setMinimumBackgroundFetchInterval:UIApplicationBackgroundFetchIntervalMinimum];
#pragma clang diagnostic pop
    android::TidyLogs(g_logsFolder.c_str(), paths.external.c_str());
    // A game that died in front of the player last time: keep its log before this run overwrites it.
    PESReportsAtLaunch([NSString stringWithUTF8String:g_logsFolder.c_str()]);
    android::OpenLogFile((g_logsFolder + "/pes18.log").c_str());
    android::CaptureStandardStreams();
    LOGI("ios: documents %s", paths.external.c_str());

    // Saves are written relative to the working directory (jni.cpp does the same).
    if (chdir(paths.external.c_str()) != 0) LOGW("ios: could not change directory to the documents");
    install::SetGameFolder(g_gameFolder);
    ios::remote::Install();

    // Patches the player drops into PES2017/Inbox: a content package (an edit
    // save) becomes a save, anything else (a .cpk, DpFileList.bin, a folder) goes
    // into PES2017/Mods, which the game now reads (PES17_MOD_DIR set above).
    // Older builds advertised Mods/Inbox and scanned Documents/patches, so sweep
    // those too -- so a patch already dropped there is not stranded.
    {
        const std::string inbox = paths.external + "/Inbox";
        const std::string saves = paths.external + "/saves";
        MakeFolder(saves);
        MakeFolder(inbox);
        WriteInboxReadme(inbox);
        std::string report;
        int imported = 0;
        NSFileManager* ifm = NSFileManager.defaultManager;
        // A .zip picked with "import MOD" by an earlier build was copied into Mods
        // as-is, where the game cannot read it: hand it to the importer now.
        {
            NSString* modsDir = [NSString stringWithUTF8String:g_modsFolder.c_str()];
            for (NSString* name in [ifm contentsOfDirectoryAtPath:modsDir error:nil] ?: @[])
                if ([name.pathExtension.lowercaseString isEqualToString:@"zip"])
                    [ifm moveItemAtPath:[modsDir stringByAppendingPathComponent:name]
                                 toPath:[[NSString stringWithUTF8String:inbox.c_str()] stringByAppendingPathComponent:name] error:nil];
        }
        // The coach pictures the app carries go in as a mod, once for each version of them:
        // one the player switched off or deleted since stays that way.
        constexpr NSInteger kCoachPictures = 4;
        NSUserDefaults* const settings = NSUserDefaults.standardUserDefaults;
        NSString* const coachArchive = [NSString stringWithUTF8String:(g_modsFolder + "/dt81_coach_x36.cpk").c_str()];
        bool addingCoaches = false;
        std::string coachFolder;
        if ([settings integerForKey:@"bundled_coach_pictures"] < kCoachPictures) {
            NSString* bundled = [NSBundle.mainBundle pathForResource:@"coach-pictures" ofType:@"zip"];
            const bool switchedOff =
                [ifm fileExistsAtPath:[NSString stringWithUTF8String:(g_modsFolder + "/.disabled/dt81_coach_x36.cpk").c_str()]] ||
                [ifm fileExistsAtPath:[NSString stringWithUTF8String:(g_modsFolder + "/.disabled/Coach Pictures").c_str()]];
            if (switchedOff) [settings setInteger:kCoachPictures forKey:@"bundled_coach_pictures"];
            else if (bundled) {
                // By way of a folder of the app's own: on one player's phone the copy into
                // Inbox failed at every start, and iOS lets no app write to Documents/Inbox.
                coachFolder = std::string([NSTemporaryDirectory() stringByAppendingPathComponent:@"coach-pictures"].UTF8String);
                NSString* dest = [NSString stringWithUTF8String:(coachFolder + "/coach-pictures.zip").c_str()];
                NSError* copyError = nil;
                [ifm removeItemAtPath:dest.stringByDeletingLastPathComponent error:nil];
                MakeFolder(coachFolder);
                addingCoaches = [ifm copyItemAtPath:bundled toPath:dest error:&copyError];
                if (!addingCoaches) LOGW("ios: could not add the coach pictures (in the app: %d, folder: %d): %s",
                                         int([ifm fileExistsAtPath:bundled]),
                                         int([ifm fileExistsAtPath:dest.stringByDeletingLastPathComponent]),
                                         copyError.localizedDescription.UTF8String);
            }
        }
        for (const std::string& from : { inbox, g_modsFolder + "/Inbox", paths.external + "/patches", coachFolder })
        {
            if (from.empty()) continue;
            if (![ifm fileExistsAtPath:[NSString stringWithUTF8String:from.c_str()]]) continue;
            install::PatchFolders folders{ from, g_modsFolder, saves };
            std::string one;
            imported += install::ImportPatches(folders, one);  // clears its own report
            report += one;
        }
        if (addingCoaches && [ifm fileExistsAtPath:coachArchive]) {
            [settings setInteger:kCoachPictures forKey:@"bundled_coach_pictures"];
            [ifm removeItemAtPath:[NSString stringWithUTF8String:coachFolder.c_str()] error:nil];
            LOGI("ios: coach pictures version %d added to Mods", int(kCoachPictures));
        }
        // The stale Mods/Inbox (README, imported.txt, done/) would otherwise list
        // among the mod archives now that the game reads PES2017/Mods -- remove it.
        [ifm removeItemAtPath:[NSString stringWithUTF8String:(g_modsFolder + "/Inbox").c_str()] error:nil];
        if (imported) LOGI("ios: %d patch item(s) imported:\n%s", imported, report.c_str());

        // Repair installs where patch archives are CON-wrapped: an Xbox patch ships
        // its .cpk (and DpFileList.bin) inside CON containers, and a folder import
        // copied those in raw. Unpack any still sitting in the mod tree so the game
        // reads the files inside them, not the container. This reads a few hundred
        // MB per archive, so it runs on a background thread; the game start is
        // gated on g_repairingPatches (tick / startWhenFilesAreThere) until done.
        g_repairingPatches.store(true);
        {
            std::lock_guard lock(g_repairLock);
            g_repairText = "กำลังเตรียมแพทช์…";
        }
        const std::string modsFolder = g_modsFolder;
        const std::string savesFolder = saves;
        std::thread([modsFolder, savesFolder] {
            // Unfinished patch downloads (patch-*.part, full size but partly
            // empty) left by a killed or failed download: in PatchInbox, and
            // ones an older build swept into Mods. They are never a patch.
            {
                namespace fs = std::filesystem;
                const fs::path mods(modsFolder);
                for (const fs::path& dir : { mods.parent_path() / "PatchInbox", mods })
                {
                    std::error_code dec;
                    for (const auto& e : fs::directory_iterator(dir, dec))
                    {
                        const std::string n = e.path().filename().string();
                        if (n.rfind("patch-", 0) == 0 && e.path().extension() == ".part")
                        {
                            std::error_code rec;
                            if (fs::remove(e.path(), rec)) LOGI("patches: removed unfinished download %s", n.c_str());
                        }
                    }
                }
            }
            std::string repairReport;
            auto progress = [](int done, int total, const std::string& name) {
                std::lock_guard lock(g_repairLock);
                if (total <= 0) { g_repairText = "กำลังเตรียมแพทช์…"; return; }
                char buf[192];
                std::snprintf(buf, sizeof buf, "กำลังแกะแพทช์ %d/%d%s%s", done + (done < total ? 1 : 0), total,
                              name.empty() ? "" : " · ", name.c_str());
                g_repairText = buf;
            };
            const int repaired = install::RepairModPackages(modsFolder, savesFolder, repairReport, progress);
            if (repaired) LOGI("ios: repaired %d stray content package(s):\n%s", repaired, repairReport.c_str());
            // Several mods may each ship a DpFileList.bin (the extra data packs
            // to load); only one would be read, so join them before the game starts.
            std::string mergeReport;
            install::MergeDpFileLists(modsFolder, mergeReport);
            @autoreleasepool { PESModsTakeStock(true); }
            g_repairingPatches.store(false);
        }).detach();
    }
    // Retain the download coordinator from process launch so background-session
    // restoration can be wired here without tying its lifetime to a view controller.
    [PESDownloadManager sharedManager];

    ApplyUserSettings();   // first: it registers the defaults BackupSaves reads
    ObserveThermalState(); // live iOS thermal updates feed dynamic resolution during play
    BackupSaves(paths.external + "/saves", paths.external + "/backups");
    android::perf::ApplyMemoryDefaults();
    ios::detail::SetRunning(true);

    // The window is made by the scene (PESSceneDelegate): iOS 27 stops an app
    // built with its SDK at launch if it has no scene, before any of this runs.
    application.idleTimerDisabled = YES;
    return YES;
}

// iOS calls this when a background URLSession has events to deliver after
// the process was suspended or relaunched. Retain the completion until the
// session delegate confirms that all queued events have been delivered.
- (void)application:(UIApplication *)application
handleEventsForBackgroundURLSession:(NSString *)identifier
  completionHandler:(void (^)(void))completionHandler
{
    if ([identifier isEqualToString:@"com.jpc.pes2018.game-download"]) {
        [[PESDownloadManager sharedManager] setBackgroundEventsCompletionHandler:completionHandler];
    } else if (completionHandler) {
        completionHandler();
    }
}

- (UISceneConfiguration*)application:(UIApplication*)application
    configurationForConnectingSceneSession:(UISceneSession*)session
                                   options:(UISceneConnectionOptions*)options
{
    // A TV plugged in over HDMI (or AirPlay) connects as an external-display
    // scene: give it its own delegate that shows only the game on the TV.
    BOOL external = [session.role isEqualToString:UIWindowSceneSessionRoleExternalDisplayNonInteractive];
    if (@available(iOS 16.0, *)) {} else
        external = external || [session.role isEqualToString:@"UIWindowSceneSessionRoleExternalDisplay"];
    UISceneConfiguration* config = [[UISceneConfiguration alloc] initWithName:(external ? @"External" : @"Default")
                                                                  sessionRole:session.role];
    config.delegateClass = NSClassFromString(external ? @"PESExternalSceneDelegate" : @"PESSceneDelegate");
    return config;
}

- (void)applicationWillResignActive:(UIApplication*)application
{
    // Closing the app from the app switcher can end it here, before it is ever in the
    // background; the next launch then called that a crash (report 78).
    PESReportsGameRunning(false);
    // Pause on leave (Settings): START first, so a notification or Control
    // Centre does not cost a goal, then hold the frames once the game has
    // had a few to see it. Only while the ball is in play (the possession
    // tracker knows who has it): START during a match's walk-out skips the
    // intro, and a skip in the middle of its loading left the pitch empty with
    // the spinner turning for good. Anywhere else the frames are just held.
    if ([NSUserDefaults.standardUserDefaults boolForKey:@"pause_on_leave"] && android::Started() &&
        ios::possession::Mine(true) >= 0)
    {
        LOGI("ios: leaving during play: START, then pause");
        [PESTouchControls tapStart];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, int64_t(0.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (UIApplication.sharedApplication.applicationState != UIApplicationStateActive)
            {
                ios::detail::SetPaused(true);
                android::audio::SetMuted(true);
            }
        });
        return;
    }
    ios::detail::SetPaused(true);
    android::audio::SetMuted(true);
}

// Into the background: pause at once whatever the leave path above chose,
// and let the batch the GPU thread is in finish, so nothing is sent to the GPU
// once the app is in the background (iOS takes the device away for that).
// Background fetch: iOS wakes the app now and then (it picks when) to look
// for chat messages, which become local notifications (chat.mm).
- (void)application:(UIApplication*)application
    performFetchWithCompletionHandler:(void (^)(UIBackgroundFetchResult))completionHandler
{
    PESChatBackgroundCheck(^(BOOL newData) {
        completionHandler(newData ? UIBackgroundFetchResultNewData : UIBackgroundFetchResultNoData);
    });
}

- (void)applicationDidEnterBackground:(UIApplication*)application
{
    PESReportsGameRunning(false);   // iOS may end a backgrounded app: that's no crash
    ios::detail::SetPaused(true);
    android::audio::SetMuted(true);
    for (int i = 0; i < 40 && !gpu::Quiet(); i++) usleep(5000);
}

- (void)applicationDidBecomeActive:(UIApplication*)application
{
    if (android::Started()) PESReportsGameRunning(true);
    ios::detail::SetPaused(false);
    android::audio::SetMuted(false);
    android::perf::RestoreMemory();
    UpdateThermalStatus(); // refresh after returning from background
}

- (void)applicationDidReceiveMemoryWarning:(UIApplication*)application
{
    android::perf::TrimMemory(15);
}
@end

// ---- the scene: the window, and the leave/return events ---------------------------
// With a scene iOS sends these here instead of to the application delegate, so
// they are passed on to the handlers above.
@interface PESSceneDelegate : UIResponder <UIWindowSceneDelegate>
@property (nonatomic, strong) UIWindow* window;
@end

@implementation PESSceneDelegate
- (PESAppDelegate*)app { return (PESAppDelegate*)UIApplication.sharedApplication.delegate; }

- (void)scene:(UIScene*)scene willConnectToSession:(UISceneSession*)session
      options:(UISceneConnectionOptions*)options
{
    if (![scene isKindOfClass:UIWindowScene.class]) return;
    if (self.app.window)   // one game: a second scene (iPad) just shows the first
    {
        self.window = self.app.window;
        return;
    }
    self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene*)scene];
    self.window.rootViewController = [PESViewController new];
    self.app.window = self.window;
    [self.window makeKeyAndVisible];
}

- (void)sceneWillResignActive:(UIScene*)scene { [self.app applicationWillResignActive:UIApplication.sharedApplication]; }
- (void)sceneDidEnterBackground:(UIScene*)scene { [self.app applicationDidEnterBackground:UIApplication.sharedApplication]; }
- (void)sceneDidBecomeActive:(UIScene*)scene { [self.app applicationDidBecomeActive:UIApplication.sharedApplication]; }
@end

// The TV's scene. It puts the game on the external screen and tells the phone's
// view controller to switch to "playing on TV" (keep the touch controls, show a
// note where the game was). Unplugging restores the phone.
NSString* const kPESExternalDisplayChanged = @"PESExternalDisplayChanged";

@interface PESExternalSceneDelegate : UIResponder <UIWindowSceneDelegate>
@property (nonatomic, strong) UIWindow* window;
@end

@implementation PESExternalSceneDelegate
- (void)scene:(UIScene*)scene willConnectToSession:(UISceneSession*)session
      options:(UISceneConnectionOptions*)options
{
    if (![scene isKindOfClass:UIWindowScene.class]) return;
    UIWindowScene* windowScene = (UIWindowScene*)scene;
    self.window = [[UIWindow alloc] initWithWindowScene:windowScene];
    self.window.rootViewController = [PESExternalViewController new];
    self.window.hidden = NO;
    LOGI("ios: external display connected (%g x %g)",
         windowScene.screen.bounds.size.width, windowScene.screen.bounds.size.height);
    [NSNotificationCenter.defaultCenter postNotificationName:kPESExternalDisplayChanged
                                                      object:@YES];
}

- (void)sceneDidDisconnect:(UIScene*)scene
{
    self.window = nil;
    ios::detail::ClearExternalLayer();
    LOGI("ios: external display disconnected");
    [NSNotificationCenter.defaultCenter postNotificationName:kPESExternalDisplayChanged
                                                      object:@NO];
}
@end

int main(int argc, char* argv[])
{
    @autoreleasepool
    {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass(PESAppDelegate.class));
    }
}
#endif  // PES17_ANDROID && PES17_IOS
