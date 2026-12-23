// See reports.h.
#import "reports.h"
#import "lang.h"
#import "license.h"
#include "../android/android.h"
#include <sys/utsname.h>

namespace
{
    NSString* g_logs = nil;
    const NSUInteger kTail = 400 * 1024;
    const NSUInteger kHead = 8 * 1024;

    NSString* Model()
    {
        struct utsname u;
        uname(&u);
        return [NSString stringWithUTF8String:u.machine] ?: @"?";
    }

    // The end of a log: what went wrong is at the bottom.
    NSString* Tail(NSString* path)
    {
        NSData* data = [NSData dataWithContentsOfFile:path options:NSDataReadingMappedIfSafe error:nil];
        if (!data.length) return nil;
        if (data.length > kTail) {
            // Cut at line ends, and keep the start of the last run too: the settings and the
            // memory the app was given are only written there.
            NSData* newline = [NSData dataWithBytes:"\n" length:1];
            NSUInteger from = data.length - kTail;
            NSRange nl = [data rangeOfData:newline options:0 range:NSMakeRange(from, kTail)];
            if (nl.location != NSNotFound) from = nl.location + 1;
            NSMutableData* cut = [NSMutableData data];
            NSData* mark = [@"===== new run" dataUsingEncoding:NSUTF8StringEncoding];
            NSRange run = [data rangeOfData:mark options:NSDataSearchBackwards range:NSMakeRange(0, data.length)];
            if (run.location != NSNotFound && run.location < from) {
                NSRange head = NSMakeRange(run.location, MIN(kHead, from - run.location));
                NSRange end = [data rangeOfData:newline options:NSDataSearchBackwards range:head];
                if (end.location != NSNotFound) {
                    [cut appendData:[data subdataWithRange:NSMakeRange(head.location, end.location + 1 - head.location)]];
                    [cut appendData:[@"...\n" dataUsingEncoding:NSUTF8StringEncoding]];
                }
            }
            [cut appendData:[data subdataWithRange:NSMakeRange(from, data.length - from)]];
            data = cut;
        }
        NSString* text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
        if (!text) text = [[NSString alloc] initWithData:data encoding:NSISOLatin1StringEncoding];
        return text;
    }

    void Upload(UIViewController* host, NSString* server, NSString* path, NSString* kind, NSString* note)
    {
        NSString* log = Tail(path);
        if (!log.length || !server.length) {
            UIAlertController* a = [UIAlertController alertControllerWithTitle:PESTr(@"ไม่พบไฟล์ log") message:nil
                                                                preferredStyle:UIAlertControllerStyleAlert];
            [a addAction:[UIAlertAction actionWithTitle:PESTr(@"ตกลง") style:UIAlertActionStyleDefault handler:nil]];
            [host presentViewController:a animated:YES completion:nil];
            return;
        }
        NSDictionary* body = @{
            @"device": PESKeyDeviceId() ?: @"", @"kind": kind, @"note": note ?: @"", @"log": log,
            @"build": [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleVersion"] ?: @"?",
            @"model": Model(), @"ios": UIDevice.currentDevice.systemVersion ?: @"?",
        };
        NSMutableURLRequest* req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:[server stringByAppendingString:@"/crash"]]];
        req.HTTPMethod = @"POST";
        req.timeoutInterval = 30;
        [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
        req.HTTPBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
        __weak UIViewController* weakHost = host;
        [[NSURLSession.sharedSession dataTaskWithRequest:req completionHandler:^(NSData* data, NSURLResponse* resp, NSError* error) {
            id obj = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
            const BOOL ok = [obj isKindOfClass:NSDictionary.class] && [obj[@"ok"] boolValue];
            NSString* reason = [obj isKindOfClass:NSDictionary.class] ? obj[@"reason"] : nil;
            NSString* number = ok ? [NSString stringWithFormat:@"#%@", obj[@"id"]] : @"";
            dispatch_async(dispatch_get_main_queue(), ^{
                UIViewController* h = weakHost;
                if (!h) return;
                NSString* title = ok ? PESTr(@"ส่งรายงานแล้ว ขอบคุณครับ 🙏")
                                     : [reason isEqual:@"slow"] ? PESTr(@"เพิ่งส่งไปเมื่อกี้ รอ 2 นาทีแล้วส่งใหม่ได้")
                                                                : PESTr(@"ส่งไม่สำเร็จ ตรวจสอบอินเทอร์เน็ตแล้วลองใหม่");
                UIAlertController* a = [UIAlertController alertControllerWithTitle:title
                    message:ok ? [NSString stringWithFormat:PESTr(@"เลขรายงาน %@ · แจ้งเลขนี้กับผู้พัฒนาได้"), number] : nil
                    preferredStyle:UIAlertControllerStyleAlert];
                [a addAction:[UIAlertAction actionWithTitle:PESTr(@"ตกลง") style:UIAlertActionStyleDefault handler:nil]];
                UIViewController* top = h;
                while (top.presentedViewController) top = top.presentedViewController;
                [top presentViewController:a animated:YES completion:nil];
            });
        }] resume];
    }
}

void PESReportsAtLaunch(NSString* logsFolder)
{
    g_logs = logsFolder;
    NSUserDefaults* ud = NSUserDefaults.standardUserDefaults;
    if (![ud boolForKey:@"game_session"]) return;
    [ud setBool:NO forKey:@"game_session"];
    NSString* log = [logsFolder stringByAppendingPathComponent:@"pes18.log"];
    NSString* kept = [logsFolder stringByAppendingPathComponent:@"crash-last.log"];
    NSFileManager* fm = NSFileManager.defaultManager;
    [fm removeItemAtPath:kept error:nil];
    if ([fm copyItemAtPath:log toPath:kept error:nil]) [ud setBool:YES forKey:@"crash_pending"];
}

void PESReportsGameRunning(bool running)
{
    [NSUserDefaults.standardUserDefaults setBool:running forKey:@"game_session"];
}

void PESReportsOfferCrash(UIViewController* host, NSString* server)
{
    NSUserDefaults* ud = NSUserDefaults.standardUserDefaults;
    if (![ud boolForKey:@"crash_pending"] || !server.length || !g_logs) return;
    [ud setBool:NO forKey:@"crash_pending"];
    NSString* path = [g_logs stringByAppendingPathComponent:@"crash-last.log"];
    UIAlertController* a = [UIAlertController alertControllerWithTitle:PESTr(@"ครั้งก่อนเกมปิดตัวไปกลางคัน")
        message:PESTr(@"ส่ง log ให้ผู้พัฒนาช่วยหาสาเหตุไหมครับ? (ส่งแค่ log ของเกม ไม่มีข้อมูลส่วนตัว)")
        preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:PESTr(@"ส่งรายงาน") style:UIAlertActionStyleDefault handler:^(UIAlertAction* x) {
        Upload(host, server, path, @"crash", nil);
    }]];
    [a addAction:[UIAlertAction actionWithTitle:PESTr(@"ไม่ส่ง") style:UIAlertActionStyleCancel handler:nil]];
    [host presentViewController:a animated:YES completion:nil];
}

void PESReportsSendLog(UIViewController* host, NSString* server)
{
    if (!g_logs) return;
    // Before a game has started, this run's log has only the launcher in it: what the
    // player wants to tell about is the run before.
    NSString* path = [g_logs stringByAppendingPathComponent:@"pes18.log"];
    if (!android::Started()) {
        NSString* before = [g_logs stringByAppendingPathComponent:@"pes18.prev.log"];
        for (NSString* one in @[ before, [g_logs stringByAppendingPathComponent:@"pes18.prev2.log"] ])
            if ([[NSFileManager.defaultManager attributesOfItemAtPath:one error:nil] fileSize] > 64 * 1024) { path = one; break; }
    }
    UIAlertController* a = [UIAlertController alertControllerWithTitle:PESTr(@"ส่ง log ให้ผู้พัฒนา")
        message:PESTr(@"เล่าสั้นๆ ว่าเกิดอะไรขึ้น (ไม่ใส่ก็ได้)") preferredStyle:UIAlertControllerStyleAlert];
    [a addTextFieldWithConfigurationHandler:^(UITextField* f) { f.placeholder = PESTr(@"เช่น ค้างตอนเข้าแมตช์"); }];
    __weak UIAlertController* weakAlert = a;
    [a addAction:[UIAlertAction actionWithTitle:PESTr(@"ส่ง") style:UIAlertActionStyleDefault handler:^(UIAlertAction* x) {
        Upload(host, server, path, @"manual", weakAlert.textFields.firstObject.text);
    }]];
    [a addAction:[UIAlertAction actionWithTitle:PESTr(@"ยกเลิก") style:UIAlertActionStyleCancel handler:nil]];
    [host presentViewController:a animated:YES completion:nil];
}
