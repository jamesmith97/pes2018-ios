// In-app IPA download and hand-over (updater.h).
#import "updater.h"
#import "lang.h"
#import <CommonCrypto/CommonDigest.h>
#import <QuartzCore/QuartzCore.h>
#include "../log.h"

namespace
{
    NSURL* Folder()
    {
        NSURL* caches = [NSFileManager.defaultManager URLsForDirectory:NSCachesDirectory inDomains:NSUserDomainMask].firstObject;
        return [caches URLByAppendingPathComponent:@"Updates" isDirectory:YES];
    }

    UIViewController* Top(UIViewController* host)
    {
        while (host.presentedViewController && !host.presentedViewController.isBeingDismissed) host = host.presentedViewController;
        return host;
    }

    // An IPA is a zip file. A host that answers with a web page fails here even without a
    // sha256 to compare with.
    BOOL LooksRight(NSURL* file, NSString* sha256)
    {
        NSInputStream* in = [NSInputStream inputStreamWithURL:file];
        [in open];
        CC_SHA256_CTX sum;
        CC_SHA256_Init(&sum);
        NSMutableData* buffer = [NSMutableData dataWithLength:1 << 18];
        uint8_t* bytes = (uint8_t*)buffer.mutableBytes;
        uint8_t head[4] = {};
        size_t total = 0;
        NSInteger got;
        while ((got = [in read:bytes maxLength:buffer.length]) > 0) {
            for (size_t i = 0; i < (size_t)got && total + i < 4; ++i) head[total + i] = bytes[i];
            CC_SHA256_Update(&sum, bytes, (CC_LONG)got);
            total += (size_t)got;
        }
        [in close];
        if (got < 0 || head[0] != 'P' || head[1] != 'K' || head[2] != 3 || head[3] != 4) return NO;
        if (!sha256.length) return YES;
        uint8_t digest[CC_SHA256_DIGEST_LENGTH];
        CC_SHA256_Final(digest, &sum);
        NSMutableString* hex = [NSMutableString string];
        for (uint8_t b : digest) [hex appendFormat:@"%02x", b];
        return [hex caseInsensitiveCompare:sha256] == NSOrderedSame;
    }
}

@interface PESUpdater () <NSURLSessionDownloadDelegate>
@end

@implementation PESUpdater
{
    __weak UIViewController* _host;
    NSInteger _build;
    NSURL* _page;
    NSURL* _ipa;
    NSString* _sha256;
    NSURL* _file;              // where the finished IPA lives
    NSURLSession* _session;
    NSURLSessionDownloadTask* _task;
    NSData* _resume;           // what a dropped connection left behind
    UIAlertController* _progress;
    CFTimeInterval _shownAt;   // session queue only
    BOOL _stored, _badFile;    // set on the session queue, read after it is done
    BOOL _cancelled;
}

static PESUpdater* s_current;   // one update at a time; keeps it alive while it runs

+ (void)removeDownloads
{
    [NSFileManager.defaultManager removeItemAtURL:Folder() error:nil];
}

+ (void)offerBuild:(NSInteger)build page:(NSURL*)page ipa:(NSURL*)ipa sha256:(NSString*)sha256
              from:(UIViewController*)host
{
    PESUpdater* u = [PESUpdater new];
    u->_host = host;
    u->_build = build;
    u->_page = page;
    u->_ipa = [ipa.scheme.lowercaseString isEqualToString:@"https"] ? ipa : nil;
    u->_sha256 = [sha256 copy];
    u->_file = [Folder() URLByAppendingPathComponent:[NSString stringWithFormat:@"PES2018v1.0.0b%ld.ipa", (long)build]];
    s_current = u;
    [u chooseWay];
}

- (void)present:(UIViewController*)controller
{
    UIViewController* host = _host;
    if (host) [Top(host) presentViewController:controller animated:YES completion:nil];
}

- (NSString*)sameSignerNote
{
    return [NSString stringWithFormat:
        PESTr(@"⚠️ เซ็นด้วยใบเซ็นเดิมและ bundle id เดิม แล้วติดตั้งทับ เซฟและไฟล์เกมจะอยู่ครบ\n\nbundle id ของเครื่องนี้:\n%@\n\nอย่าลบแอพเก่าก่อนติดตั้ง"),
        NSBundle.mainBundle.bundleIdentifier ?: @"?"];
}

- (void)chooseWay
{
    UIAlertController* a = [UIAlertController alertControllerWithTitle:PESTr(@"เลือกวิธีอัพเดท")
                                                              message:[self sameSignerNote]
                                                       preferredStyle:UIAlertControllerStyleAlert];
    if (_ipa) {
        const BOOL have = [NSFileManager.defaultManager fileExistsAtPath:_file.path];
        [a addAction:[UIAlertAction actionWithTitle:have ? PESTr(@"ส่งไฟล์ที่โหลดไว้ไปแอพเซ็น") : PESTr(@"โหลดในแอพ")
                                              style:UIAlertActionStyleDefault
            handler:^(UIAlertAction*) { if (have) [self share]; else [self start]; }]];
    }
    if (_page) {
        [a addAction:[UIAlertAction actionWithTitle:PESTr(@"เปิดหน้าดาวน์โหลด") style:UIAlertActionStyleDefault
            handler:^(UIAlertAction*) {
                [UIApplication.sharedApplication openURL:self->_page options:@{} completionHandler:nil];
            }]];
        [a addAction:[UIAlertAction actionWithTitle:PESTr(@"คัดลอกลิงก์") style:UIAlertActionStyleDefault
            handler:^(UIAlertAction*) { UIPasteboard.generalPasteboard.string = self->_page.absoluteString; }]];
    }
    [a addAction:[UIAlertAction actionWithTitle:PESTr(@"ยกเลิก") style:UIAlertActionStyleCancel handler:nil]];
    [self present:a];
}

// ---- download ----------------------------------------------------------------------
- (void)start
{
    _stored = _badFile = _cancelled = NO;
    _shownAt = 0;
    NSURLSessionConfiguration* cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    cfg.timeoutIntervalForRequest = 45.0;
    cfg.waitsForConnectivity = NO;
    _session = [NSURLSession sessionWithConfiguration:cfg delegate:self delegateQueue:nil];
    _task = _resume ? [_session downloadTaskWithResumeData:_resume] : [_session downloadTaskWithURL:_ipa];
    _resume = nil;

    _progress = [UIAlertController alertControllerWithTitle:PESTr(@"กำลังโหลดอัพเดท…")
                                                   message:PESTr(@"กำลังเชื่อมต่อ… เปิดแอพค้างไว้จนโหลดเสร็จ")
                                            preferredStyle:UIAlertControllerStyleAlert];
    [_progress addAction:[UIAlertAction actionWithTitle:PESTr(@"ยกเลิก") style:UIAlertActionStyleCancel
        handler:^(UIAlertAction*) {
            self->_cancelled = YES;
            [self->_task cancel];
        }]];
    LOGI("update: downloading build %ld", (long)_build);
    // Started once the alert is up: a failure at once could not take it down otherwise.
    UIViewController* host = _host;
    NSURLSessionDownloadTask* task = _task;
    [Top(host) presentViewController:_progress animated:YES completion:^{ [task resume]; }];
}

- (void)URLSession:(NSURLSession*)session downloadTask:(NSURLSessionDownloadTask*)task
      didWriteData:(int64_t)written totalBytesWritten:(int64_t)done totalBytesExpectedToWrite:(int64_t)total
{
    const CFTimeInterval now = CACurrentMediaTime();
    if (now - _shownAt < 0.2 && done != total) return;
    _shownAt = now;
    NSString* text;
    if (total > 0) {
        const int percent = (int)(done * 100 / total), filled = percent / 5;
        NSString* bar = [[@"" stringByPaddingToLength:filled withString:@"█" startingAtIndex:0]
            stringByPaddingToLength:20 withString:@"░" startingAtIndex:0];
        text = [NSString stringWithFormat:@"%@\n%d%%  ·  %.1f / %.1f MB", bar, percent, done / 1e6, total / 1e6];
    } else {
        text = [NSString stringWithFormat:@"%.1f MB", done / 1e6];
    }
    dispatch_async(dispatch_get_main_queue(), ^{ self->_progress.message = text; });
}

- (void)URLSession:(NSURLSession*)session downloadTask:(NSURLSessionDownloadTask*)task
    didFinishDownloadingToURL:(NSURL*)location
{
    // The file at `location` goes away when this returns.
    const NSInteger status = [task.response isKindOfClass:NSHTTPURLResponse.class]
        ? ((NSHTTPURLResponse*)task.response).statusCode : 0;
    if (status != 200 && status != 206) {
        _badFile = YES;
        LOGI("update: the server answered %ld", (long)status);
        return;
    }
    if (!LooksRight(location, _sha256)) {
        _badFile = YES;
        LOGI("update: what came is not the expected IPA");
        return;
    }
    NSFileManager* fm = NSFileManager.defaultManager;
    [PESUpdater removeDownloads];   // an older build's
    [fm createDirectoryAtURL:Folder() withIntermediateDirectories:YES attributes:nil error:nil];
    NSError* error = nil;
    _stored = [fm moveItemAtURL:location toURL:_file error:&error];
    if (!_stored) LOGI("update: could not keep the file (%ld)", (long)error.code);
}

- (void)URLSession:(NSURLSession*)session task:(NSURLSessionTask*)task didCompleteWithError:(NSError*)error
{
    NSData* resume = error.userInfo[NSURLSessionDownloadTaskResumeData];
    if (error) LOGI("update: download ended with error %ld", (long)error.code);
    dispatch_async(dispatch_get_main_queue(), ^{
        self->_resume = resume;
        [self->_session finishTasksAndInvalidate];   // the session holds its delegate until then
        self->_session = nil;
        self->_task = nil;
        if (self->_cancelled) return;                // the button closed the alert already
        void (^next)(void) = ^{
            self->_progress = nil;
            if (self->_stored) [self tellReady]; else [self tellFailed];
        };
        UIViewController* shown = self->_progress;
        if (shown.presentingViewController) [shown dismissViewControllerAnimated:YES completion:next];
        else next();
    });
}

- (void)tellFailed
{
    UIAlertController* a = [UIAlertController alertControllerWithTitle:PESTr(@"โหลดอัพเดทไม่สำเร็จ")
        message:_badFile ? PESTr(@"ไฟล์ที่ได้มาไม่ถูกต้อง ลองใหม่ หรือใช้หน้าดาวน์โหลดแทน")
                         : PESTr(@"ตรวจสอบอินเทอร์เน็ตและพื้นที่ว่างในเครื่อง แล้วลองใหม่")
        preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:PESTr(@"ลองใหม่") style:UIAlertActionStyleDefault
        handler:^(UIAlertAction*) { [self start]; }]];
    if (_page) {
        [a addAction:[UIAlertAction actionWithTitle:PESTr(@"เปิดหน้าดาวน์โหลด") style:UIAlertActionStyleDefault
            handler:^(UIAlertAction*) {
                [UIApplication.sharedApplication openURL:self->_page options:@{} completionHandler:nil];
            }]];
    }
    [a addAction:[UIAlertAction actionWithTitle:PESTr(@"ยกเลิก") style:UIAlertActionStyleCancel handler:nil]];
    [self present:a];
}

// ---- hand-over ---------------------------------------------------------------------
- (void)tellReady
{
    LOGI("update: build %ld is ready to hand over", (long)_build);
    NSString* how = PESTr(@"เลือกแอพที่ใช้เซ็น เช่น ESign, Feather หรือ AltStore ถ้าไม่มีให้เลือก กด \"บันทึกไปยังไฟล์\" แล้วเปิดจากแอพเซ็น");
    UIAlertController* a = [UIAlertController alertControllerWithTitle:PESTr(@"โหลดเสร็จแล้ว ✓")
        message:[NSString stringWithFormat:@"%@\n\n%@", how, [self sameSignerNote]]
        preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:PESTr(@"ส่งไปแอพเซ็น") style:UIAlertActionStyleDefault
        handler:^(UIAlertAction*) { [self share]; }]];
    [a addAction:[UIAlertAction actionWithTitle:PESTr(@"ภายหลัง") style:UIAlertActionStyleCancel handler:nil]];
    [self present:a];
}

- (void)share
{
    UIViewController* host = _host;
    if (!host) return;
    UIActivityViewController* sheet = [[UIActivityViewController alloc] initWithActivityItems:@[ _file ] applicationActivities:nil];
    UIView* view = Top(host).view;   // the iPad shows the sheet as a popover and needs an anchor
    sheet.popoverPresentationController.sourceView = view;
    sheet.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(view.bounds), CGRectGetMidY(view.bounds), 1, 1);
    sheet.popoverPresentationController.permittedArrowDirections = (UIPopoverArrowDirection)0;
    [self present:sheet];
}
@end
