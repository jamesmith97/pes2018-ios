// See cloudsave.h.
#import "cloudsave.h"
#import "lang.h"
#import "license.h"

namespace
{
    const NSUInteger kPart = 1536 * 1024;
    const NSUInteger kMaxParts = 20;
    const uint32_t kMagic = 0x31564153;   // "SAV1"

    NSString* MakeCode()
    {
        static const char alphabet[] = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789";
        char out[13] = {};
        for (int i = 0; i < 12; i++) out[i] = alphabet[arc4random_uniform(32)];
        return [NSString stringWithUTF8String:out];
    }

    NSString* MyCode()
    {
        NSUserDefaults* ud = NSUserDefaults.standardUserDefaults;
        NSString* code = [ud stringForKey:@"cloud_save_code"];
        if (code.length != 12) { code = MakeCode(); [ud setObject:code forKey:@"cloud_save_code"]; }
        return code;
    }

    NSString* Pretty(NSString* code)
    {
        if (code.length != 12) return code;
        return [NSString stringWithFormat:@"%@-%@-%@", [code substringToIndex:4],
                [code substringWithRange:NSMakeRange(4, 4)], [code substringFromIndex:8]];
    }

    NSString* Clean(NSString* typed)
    {
        NSMutableString* out = [NSMutableString string];
        for (NSUInteger i = 0; i < typed.length; i++) {
            unichar c = [typed characterAtIndex:i];
            if (c >= 'a' && c <= 'z') c -= 32;
            if ((c >= 'A' && c <= 'Z') || (c >= '2' && c <= '9')) [out appendFormat:@"%C", c];
        }
        return out;
    }

    // [magic][count] then per file: [u16 name length][name][u32 size][bytes]; little-endian.
    NSData* Pack(NSString* folder, NSUInteger* files)
    {
        NSMutableData* out = [NSMutableData data];
        uint32_t magic = kMagic, count = 0;
        [out appendBytes:&magic length:4];
        [out appendBytes:&count length:4];
        NSDirectoryEnumerator* walk = [NSFileManager.defaultManager enumeratorAtPath:folder];
        for (NSString* rel in walk) {
            // .xcontent is the package's own record (kernel/content.cpp): the save is listed by it.
            NSString* leaf = rel.lastPathComponent;
            if (([leaf hasPrefix:@"."] && ![leaf isEqualToString:@".xcontent"]) || [rel containsString:@".bak"]) continue;
            NSString* full = [folder stringByAppendingPathComponent:rel];
            BOOL dir = NO;
            if (![NSFileManager.defaultManager fileExistsAtPath:full isDirectory:&dir] || dir) continue;
            NSData* data = [NSData dataWithContentsOfFile:full];
            NSData* name = [rel dataUsingEncoding:NSUTF8StringEncoding];
            if (!data || name.length > 0xFFFF) continue;
            uint16_t n = uint16_t(name.length);
            uint32_t size = uint32_t(data.length);
            [out appendBytes:&n length:2];
            [out appendData:name];
            [out appendBytes:&size length:4];
            [out appendData:data];
            count++;
        }
        [out replaceBytesInRange:NSMakeRange(4, 4) withBytes:&count];
        if (files) *files = count;
        return out;
    }

    // Writes the files into a new folder; NO if the blob is not a whole, valid pack.
    BOOL Unpack(NSData* blob, NSString* folder, NSUInteger* files)
    {
        const uint8_t* p = (const uint8_t*)blob.bytes;
        const uint8_t* end = p + blob.length;
        if (blob.length < 8) return NO;
        uint32_t magic, count;
        memcpy(&magic, p, 4); memcpy(&count, p + 4, 4); p += 8;
        if (magic != kMagic) return NO;
        NSFileManager* fm = NSFileManager.defaultManager;
        for (uint32_t i = 0; i < count; i++) {
            if (end - p < 2) return NO;
            uint16_t n; memcpy(&n, p, 2); p += 2;
            if (end - p < n + 4) return NO;
            NSString* rel = [[NSString alloc] initWithBytes:p length:n encoding:NSUTF8StringEncoding]; p += n;
            uint32_t size; memcpy(&size, p, 4); p += 4;
            if (!rel || [rel containsString:@".."] || [rel hasPrefix:@"/"] || (NSUInteger)(end - p) < size) return NO;
            NSString* full = [folder stringByAppendingPathComponent:rel];
            [fm createDirectoryAtPath:full.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil];
            if (![[NSData dataWithBytes:p length:size] writeToFile:full atomically:YES]) return NO;
            p += size;
        }
        if (files) *files = count;
        return YES;
    }

    void Show(UIViewController* host, NSString* title, NSString* message)
    {
        UIAlertController* a = [UIAlertController alertControllerWithTitle:title message:message preferredStyle:UIAlertControllerStyleAlert];
        [a addAction:[UIAlertAction actionWithTitle:PESTr(@"ตกลง") style:UIAlertActionStyleDefault handler:nil]];
        UIViewController* top = host;
        while (top.presentedViewController) top = top.presentedViewController;
        [top presentViewController:a animated:YES completion:nil];
    }

    UIAlertController* Busy(UIViewController* host, NSString* text)
    {
        UIAlertController* a = [UIAlertController alertControllerWithTitle:text message:@"\n" preferredStyle:UIAlertControllerStyleAlert];
        [host presentViewController:a animated:YES completion:nil];
        return a;
    }

    NSURLSession* Session()
    {
        NSURLSessionConfiguration* cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        cfg.timeoutIntervalForRequest = 60;
        return [NSURLSession sessionWithConfiguration:cfg];
    }

    // Synchronous helpers: run on a background queue only.
    NSData* Call(NSURLRequest* req, NSInteger* status)
    {
        __block NSData* out = nil;
        __block NSInteger code = 0;
        dispatch_semaphore_t done = dispatch_semaphore_create(0);
        [[Session() dataTaskWithRequest:req completionHandler:^(NSData* data, NSURLResponse* resp, NSError* error) {
            if (!error) { out = data; code = [(NSHTTPURLResponse*)resp statusCode]; }
            dispatch_semaphore_signal(done);
        }] resume];
        dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
        if (status) *status = code;
        return out;
    }

    BOOL PostJSON(NSString* url, NSDictionary* body)
    {
        NSMutableURLRequest* req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:url]];
        req.HTTPMethod = @"POST";
        [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
        req.HTTPBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
        NSInteger status = 0;
        NSData* data = Call(req, &status);
        id obj = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        return status == 200 && [obj isKindOfClass:NSDictionary.class] && [obj[@"ok"] boolValue];
    }

    void Backup(UIViewController* host, NSString* server, NSString* folder)
    {
        NSUInteger files = 0;
        NSData* blob = Pack(folder, &files);
        if (!files) { Show(host, PESTr(@"ยังไม่มีเซฟในเครื่อง"), PESTr(@"เล่นเกมจนมีเซฟก่อน แล้วค่อยสำรองขึ้นคลาวด์")); return; }
        const NSUInteger parts = (blob.length + kPart - 1) / kPart;
        if (parts > kMaxParts) { Show(host, PESTr(@"เซฟใหญ่เกินไป"), PESTr(@"สำรองได้ไม่เกิน 30 MB")); return; }
        NSString* code = MyCode();
        UIAlertController* busy = Busy(host, PESTr(@"กำลังสำรองเซฟ…"));
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            const long long upload = (long long)(NSDate.date.timeIntervalSince1970 * 1000);
            BOOL ok = YES;
            for (NSUInteger i = 0; i < parts && ok; i++) {
                NSData* piece = [blob subdataWithRange:NSMakeRange(i * kPart, MIN(kPart, blob.length - i * kPart))];
                ok = PostJSON([server stringByAppendingString:@"/save/part"], @{
                    @"code": code, @"upload": @(upload), @"part": @(i), @"parts": @(parts),
                    @"data": [piece base64EncodedStringWithOptions:0]});
            }
            if (ok) ok = PostJSON([server stringByAppendingString:@"/save/done"], @{
                @"code": code, @"upload": @(upload), @"parts": @(parts), @"size": @(blob.length), @"device": PESKeyDeviceId() ?: @""});
            dispatch_async(dispatch_get_main_queue(), ^{
                [busy dismissViewControllerAnimated:YES completion:^{
                    if (ok) {
                        [NSUserDefaults.standardUserDefaults setObject:NSDate.date forKey:@"cloud_save_at"];
                        Show(host, PESTr(@"สำรองเซฟขึ้นคลาวด์แล้ว ☁️"),
                             [NSString stringWithFormat:PESTr(@"%lu ไฟล์ · %.1f MB\nรหัสเซฟ: %@\nจดรหัสนี้ไว้ ใช้กู้เซฟบนเครื่องใหม่"),
                              (unsigned long)files, blob.length / 1048576.0, Pretty(code)]);
                    } else {
                        Show(host, PESTr(@"สำรองไม่สำเร็จ"), PESTr(@"ตรวจสอบอินเทอร์เน็ตแล้วลองใหม่ เซฟเดิมบนคลาวด์ (ถ้ามี) ยังอยู่ครบ"));
                    }
                }];
            });
        });
    }

    void Restore(UIViewController* host, NSString* server, NSString* folder, NSString* code)
    {
        UIAlertController* busy = Busy(host, PESTr(@"กำลังโหลดเซฟจากคลาวด์…"));
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            NSString* why = nil;
            NSUInteger files = 0;
            NSInteger status = 0;
            NSData* info = Call([NSURLRequest requestWithURL:[NSURL URLWithString:
                [NSString stringWithFormat:@"%@/save/info?code=%@", server, code]]], &status);
            id meta = info ? [NSJSONSerialization JSONObjectWithData:info options:0 error:nil] : nil;
            NSMutableData* blob = [NSMutableData data];
            if (status == 404) why = PESTr(@"ไม่พบเซฟของรหัสนี้บนคลาวด์");
            else if (![meta isKindOfClass:NSDictionary.class] || ![meta[@"ok"] boolValue]) why = PESTr(@"เชื่อมต่อไม่ได้ ตรวจสอบอินเทอร์เน็ตแล้วลองใหม่");
            const NSUInteger parts = why ? 0 : [meta[@"parts"] unsignedIntegerValue];
            for (NSUInteger i = 0; i < parts && !why; i++) {
                NSData* piece = Call([NSURLRequest requestWithURL:[NSURL URLWithString:
                    [NSString stringWithFormat:@"%@/save/part?code=%@&part=%lu", server, code, (unsigned long)i]]], &status);
                if (!piece || status != 200) why = PESTr(@"โหลดเซฟไม่ครบ ลองใหม่อีกครั้ง");
                else [blob appendData:piece];
            }
            if (!why) {
                // Into a new folder first; the current saves are kept beside it, never deleted.
                NSFileManager* fm = NSFileManager.defaultManager;
                NSString* docs = folder.stringByDeletingLastPathComponent;
                NSString* incoming = [docs stringByAppendingPathComponent:@".saves-from-cloud"];
                [fm removeItemAtPath:incoming error:nil];
                if (!Unpack(blob, incoming, &files)) why = PESTr(@"ไฟล์เซฟบนคลาวด์เสีย ลองสำรองใหม่จากเครื่องเดิม");
                else {
                    NSDateFormatter* f = [NSDateFormatter new];
                    f.dateFormat = @"yyyyMMdd-HHmmss";
                    NSString* keep = [docs stringByAppendingPathComponent:
                        [NSString stringWithFormat:@"saves-before-cloud-%@", [f stringFromDate:NSDate.date]]];
                    if ([fm fileExistsAtPath:folder] && ![fm moveItemAtPath:folder toPath:keep error:nil])
                        why = PESTr(@"ย้ายเซฟเดิมไม่ได้ ยกเลิกการกู้เซฟ");
                    else if (![fm moveItemAtPath:incoming toPath:folder error:nil]) {
                        [fm moveItemAtPath:keep toPath:folder error:nil];
                        why = PESTr(@"ติดตั้งเซฟไม่สำเร็จ เซฟเดิมยังอยู่");
                    }
                }
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                [busy dismissViewControllerAnimated:YES completion:^{
                    if (why) { Show(host, PESTr(@"กู้เซฟไม่สำเร็จ"), why); return; }
                    [NSUserDefaults.standardUserDefaults setObject:code forKey:@"cloud_save_code"];
                    Show(host, PESTr(@"กู้เซฟจากคลาวด์แล้ว ✓"),
                         [NSString stringWithFormat:PESTr(@"%lu ไฟล์ · เซฟเดิมเก็บไว้ในโฟลเดอร์ saves-before-cloud เปิดเกมได้เลย"), (unsigned long)files]);
                }];
            });
        });
    }

    void AskRestore(UIViewController* host, NSString* server, NSString* folder, NSString* code)
    {
        UIAlertController* a = [UIAlertController alertControllerWithTitle:PESTr(@"กู้เซฟจากคลาวด์?")
            message:[NSString stringWithFormat:PESTr(@"รหัส %@\nเซฟในเครื่องตอนนี้จะถูกเก็บไว้ในโฟลเดอร์ saves-before-cloud ไม่หาย"), Pretty(code)]
            preferredStyle:UIAlertControllerStyleAlert];
        [a addAction:[UIAlertAction actionWithTitle:PESTr(@"กู้เซฟ") style:UIAlertActionStyleDefault handler:^(UIAlertAction* x) {
            Restore(host, server, folder, code);
        }]];
        [a addAction:[UIAlertAction actionWithTitle:PESTr(@"ยกเลิก") style:UIAlertActionStyleCancel handler:nil]];
        [host presentViewController:a animated:YES completion:nil];
    }
}

void PESCloudSaveMenu(UIViewController* host, NSString* server, NSString* savesFolder)
{
    if (!server.length) { Show(host, PESTr(@"ยังไม่มีเซิร์ฟเวอร์"), PESTr(@"ต่ออินเทอร์เน็ตแล้วเปิดแอพใหม่อีกครั้ง")); return; }
    NSString* code = MyCode();
    NSDate* last = [NSUserDefaults.standardUserDefaults objectForKey:@"cloud_save_at"];
    NSString* when = PESTr(@"ยังไม่เคยสำรอง");
    if ([last isKindOfClass:NSDate.class]) {
        NSDateFormatter* f = [NSDateFormatter new];
        f.dateFormat = @"d/M/yyyy HH:mm";
        when = [NSString stringWithFormat:PESTr(@"สำรองล่าสุด %@"), [f stringFromDate:last]];
    }
    UIAlertController* sheet = [UIAlertController alertControllerWithTitle:PESTr(@"☁️ เซฟบนคลาวด์")
        message:[NSString stringWithFormat:PESTr(@"รหัสเซฟ: %@\n%@\nใช้รหัสนี้กู้เซฟบนเครื่องอื่นได้ จดเก็บไว้นะครับ"), Pretty(code), when]
        preferredStyle:UIAlertControllerStyleAlert];
    [sheet addAction:[UIAlertAction actionWithTitle:PESTr(@"⬆️ สำรองเซฟตอนนี้") style:UIAlertActionStyleDefault handler:^(UIAlertAction* x) {
        Backup(host, server, savesFolder);
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:PESTr(@"⬇️ กู้เซฟจากคลาวด์") style:UIAlertActionStyleDefault handler:^(UIAlertAction* x) {
        AskRestore(host, server, savesFolder, code);
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:PESTr(@"🔑 กู้ด้วยรหัสจากเครื่องเก่า") style:UIAlertActionStyleDefault handler:^(UIAlertAction* x) {
        UIAlertController* ask = [UIAlertController alertControllerWithTitle:PESTr(@"ใส่รหัสเซฟ") message:PESTr(@"รหัส 12 ตัว เช่น ABCD-EFGH-2345")
                                                              preferredStyle:UIAlertControllerStyleAlert];
        [ask addTextFieldWithConfigurationHandler:^(UITextField* f) {
            f.autocapitalizationType = UITextAutocapitalizationTypeAllCharacters;
            f.autocorrectionType = UITextAutocorrectionTypeNo;
        }];
        __weak UIAlertController* weakAsk = ask;
        [ask addAction:[UIAlertAction actionWithTitle:PESTr(@"ถัดไป") style:UIAlertActionStyleDefault handler:^(UIAlertAction* y) {
            NSString* typed = Clean(weakAsk.textFields.firstObject.text ?: @"");
            if (typed.length != 12) { Show(host, PESTr(@"รหัสไม่ถูกต้อง"), PESTr(@"รหัสเซฟมี 12 ตัว (A-Z และ 2-9)")); return; }
            AskRestore(host, server, savesFolder, typed);
        }]];
        [ask addAction:[UIAlertAction actionWithTitle:PESTr(@"ยกเลิก") style:UIAlertActionStyleCancel handler:nil]];
        [host presentViewController:ask animated:YES completion:nil];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:PESTr(@"📋 คัดลอกรหัสเซฟ") style:UIAlertActionStyleDefault handler:^(UIAlertAction* x) {
        UIPasteboard.generalPasteboard.string = Pretty(code);
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:PESTr(@"ปิด") style:UIAlertActionStyleCancel handler:nil]];
    [host presentViewController:sheet animated:YES completion:nil];
}
