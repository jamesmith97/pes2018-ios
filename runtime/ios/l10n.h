// Thai text for the iOS shell: the on-screen controls (touch.mm) and the
// first-run messages (app.mm).
//
// Thai is used when the phone's first preferred language is Thai, the same
// test the Settings app makes for Settings.bundle/th.lproj. Anything with no
// entry here stays English, so a missing line costs a word, not a crash.
//
// The English text is both the key and the fallback. Strings that more than one
// place needs live in `msg` so the key and the text cannot drift apart. The
// control names that touch.mm uses as ids (SWITCH, EDIT, ...) are not changed:
// only what is drawn goes through Tr().
//
// Thai letters need a font that has them. A CATextLayer given a plain font does
// not fall back to another one, so touch.mm draws Thai in Thonburi (an iOS
// system font); see Put() there. UILabel falls back by itself.
#pragma once

#import <Foundation/Foundation.h>

#include <string>
#include <unordered_map>

namespace ios::l10n
{
    namespace msg
    {
        // app.mm: the status line before the game draws.
        inline constexpr const char* kLoading = "Loading…";
        inline constexpr const char* kThreadFail = "The game thread would not start.";
        inline constexpr const char* kInstalling = "Installing from the disc image…";
        inline constexpr const char* kInstallingFile = "Installing from the disc image…\n%s";
        inline constexpr const char* kInstallingPercent = "Installing from the disc image… %.0f%%\n%s\n\n"
                                                          "Keep the app open until it finishes.";
        inline constexpr const char* kInstallFailed = "The install from the disc image failed:\n";
        inline constexpr const char* kInstallFailedTail = "\n\nThe image was left where it is. Remove it to stop this message.";
        inline constexpr const char* kNeedFiles =
            "PES 2018 needs your game files.\n\n"
            "Copy your Xbox 360 disc (Europe) into the app with the Files app or Apple Devices "
            "(On My iPhone → PES 2018):\n\n"
            "• the disc image (.iso) itself, anywhere in that folder — the game is installed from it "
            "(about 6.5 GB more) and the image is kept, or\n"
            "• the extracted files in the game folder: default.xex, every .cpk file and nxeart.\n\n"
            "The game starts by itself once they are there.";
        inline constexpr const char* kCancel = "Cancel";
        inline constexpr const char* kOK = "OK";
        // touch.mm: the edit banner.
        inline constexpr const char* kEditBanner =
            "EDIT · drag to move · tap one, then SIZE − / + (or pinch) · double tap to hide or show · "
            "STICK = joystick, LOCK = it stays there, SKILLS = swipe area";
    }

    inline bool Thai()
    {
        static const bool thai = [] {
            NSString* first = NSLocale.preferredLanguages.firstObject;
            return first != nil && [first hasPrefix:@"th"];
        }();
        return thai;
    }

    inline const std::unordered_map<std::string, const char*>& Table()
    {
        static const std::unordered_map<std::string, const char*> table = {
            // ---- touch.mm: the buttons ------------------------------------------
            { "SWITCH", "สลับ" },
            // The full pad's shoulders, under LB LT RB RT.
            { "SPRINT", "วิ่งเร็ว" },
            { "SPECIAL", "ท่าพิเศษ" },
            { "MODIFIER", "ปุ่มเสริม" },
            { "MANUAL", "แมนนวล" },
            { "CHANGE PLAYER", "เปลี่ยนตัว" },
            { "CANCEL", "ยกเลิก" },
            { "TACTICS", "แท็กติก" },
            { "BACK", "กลับ" },
            { "START", "เริ่ม" },
            { "PAD", "จอย" },
            { "EDIT", "แก้ไข" },
            { "DONE", "เสร็จ" },
            { "GEST", "ท่าปัด" },
            { "RESET", "รีเซ็ต" },
            { "SIZE −", "ขนาด -" },
            { "SIZE +", "ขนาด +" },
            { "STICK", "สติ๊ก" },
            { "LOCK", "ล็อกสติ๊ก" },
            { "LOCKED", "ล็อกแล้ว" },
            { "SKILLS", "สกิล" },
            { "SET", "ตั้งเตะ" },
            { "PLAY", "เล่น" },
            { "SIDE", "ฝั่ง" },
            { "ATTACK", "บุก" },
            { "DEFEND", "รับ" },
            { "SKILLS · swipe", "สกิล - ปัด" },
            { "OFF THE BALL · swipe", "ไม่มีบอล - ปัด" },
            // the set piece extras
            { "TAKER", "ผู้เตะ" },
            { "GUIDE", "ไกด์" },
            { "FIX", "ตรึง" },
            { "MOD", "ปรับ" },
            { "CAM", "กล้อง" },
            { "CHARGE", "พุ่งใส่" },
            { "MIXED", "ผสม" },
            { "MAN", "ประกบ" },
            { "ZONAL", "โซน" },
            { "STAY DOWN", "ไม่กระโดด" },
            { "NEAR POST", "เสาใกล้" },
            { "JUMP", "กระโดด" },
            // ---- touch.mm: PASS, THROUGH, SHOOT and their options ---------------
            { "PASS", "ส่งบอล" },
            { "THROUGH", "ทะลุช่อง" },
            { "SHOOT", "ยิง" },
            { "SHORT", "สั้น" },
            { "LOFTED / CROSS", "โด่ง / ครอส" },
            { "LFT PASS / CROSS", "โด่ง / ครอส" },
            { "LOW CROSS", "ครอสต่ำ" },
            { "L CROSS", "ครอสต่ำ" },
            { "GROUND CROSS", "ครอสเรียด" },
            { "G CROSS", "ครอสเรียด" },
            { "ONE-TWO", "วันทู" },
            { "1-2", "วันทู" },
            { "LOFTED THRU", "ทะลุโด่ง" },
            { "LFT THR", "ทะลุโด่ง" },
            { "THRU", "ทะลุ" },
            { "SHOT", "ยิง" },
            { "LOW SHOT", "ยิงต่ำ" },
            { "L SHOT", "ยิงต่ำ" },
            { "PLACED", "ยิงมุม" },
            { "FNSSE", "ยิงมุม" },
            { "CHIP", "ชิพ" },
            { "FAKE", "หลอกยิง" },
            { "CROSS / LONG", "ครอส / ยาว" },
            { "CROSS", "ครอส" },
            { "KNUCKLE / DIP", "น็อกเคิล / ตก" },
            { "KNUCKLE", "น็อกเคิล" },
            // what each does without the ball (blue)
            { "PRESS", "เพรส" },
            { "SLIDE", "สไลด์" },
            { "KEEPER OUT", "ผู้รักษาประตูออก" },
            { "KEEPER", "ผู้รักษาประตู" },
            { "TEAM PRESS", "ทีมเพรส" },
            { "TEAM", "ทีมเพรส" },
            // ---- the banners and messages ---------------------------------------
            { msg::kEditBanner,
              "แก้ไข · ลากเพื่อย้าย · แตะปุ่มหนึ่งแล้วกด ขนาด - / + (หรือใช้สองนิ้วบีบ) · แตะสองครั้งเพื่อซ่อนหรือแสดง · "
              "สติ๊ก = จอยสติ๊ก, ล็อกสติ๊ก = ให้อยู่กับที่, สกิล = พื้นที่ปัด" },
            { msg::kLoading, "กำลังโหลด…" },
            { msg::kThreadFail, "เริ่มเธรดของเกมไม่ได้" },
            { msg::kInstalling, "กำลังติดตั้งจากดิสก์อิมเมจ…" },
            { msg::kInstallingFile, "กำลังติดตั้งจากดิสก์อิมเมจ…\n%s" },
            { msg::kInstallingPercent,
              "กำลังติดตั้งจากดิสก์อิมเมจ… %.0f%%\n%s\n\nเปิดแอปค้างไว้จนกว่าจะเสร็จ" },
            { msg::kInstallFailed, "ติดตั้งจากดิสก์อิมเมจไม่สำเร็จ:\n" },
            { msg::kInstallFailedTail,
              "\n\nไฟล์อิมเมจยังอยู่ที่เดิม ลบออกเพื่อไม่ให้ข้อความนี้ขึ้นอีก" },
            { msg::kNeedFiles,
              "PES 2018 ต้องใช้ไฟล์เกมของคุณ\n\n"
              "คัดลอกแผ่น Xbox 360 (ยุโรป) ของคุณเข้าไปในแอปด้วยแอปไฟล์หรือ Apple Devices "
              "(บน iPhone ของฉัน → PES 2018):\n\n"
              "• ตัวดิสก์อิมเมจ (.iso) เอง วางตรงไหนในโฟลเดอร์นั้นก็ได้ เกมจะติดตั้งจากไฟล์นี้ "
              "(ใช้พื้นที่เพิ่มราว 6.5 GB) และเก็บอิมเมจไว้ หรือ\n"
              "• ไฟล์ที่แตกแล้วในโฟลเดอร์ game: default.xex, ไฟล์ .cpk ทุกไฟล์ และ nxeart\n\n"
              "เกมจะเริ่มเองเมื่อไฟล์พร้อม" },
            { msg::kCancel, "ยกเลิก" },
            { msg::kOK, "ตกลง" },
        };
        return table;
    }

    // The text to show: Thai when the phone is set to Thai and there is a line
    // for it, else the English as given. UTF-8; the returned pointer lives for
    // the whole run (it is a literal), so it is safe to use as a printf format.
    inline const char* T(const char* english)
    {
        if (!english || !Thai()) return english;
        const auto& table = Table();
        const auto it = table.find(english);
        return it == table.end() ? english : it->second;
    }

    inline NSString* Tr(const char* english)
    {
        const char* text = T(english);
        return [NSString stringWithUTF8String:text ? text : ""] ?: @"";
    }

    // Whether the string has any Thai letters (U+0E00 to U+0E7F).
    inline bool HasThai(NSString* s)
    {
        for (NSUInteger i = 0, n = s.length; i < n; i++)
        {
            const unichar c = [s characterAtIndex:i];
            if (c >= 0x0E00 && c <= 0x0E7F) return true;
        }
        return false;
    }
}
