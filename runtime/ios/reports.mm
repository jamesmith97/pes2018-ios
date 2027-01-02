// See reports.h.
#import "reports.h"
#import "chat.h"
#import "lang.h"
#import "glass.h"
#import "license.h"
#include "../android/android.h"
#include <sys/utsname.h>

namespace
{
    NSString* g_logs = nil;
    const NSUInteger kTail = 380 * 1024;
    const NSUInteger kHead = 8 * 1024;
    const NSUInteger kSteps = 80 * 1024;   // with the other two, within the 512 KB the worker keeps

    // The lines that tell what the player did, out of a stretch of log too long to send whole.
    // A few minutes of thread lists fill the tail, and report 81 (a Master League plan that did
    // not stay) came without one line about Master League.
    NSData* Steps(NSData* log, NSRange part)
    {
        static const char* const kWords[] = { "procedure: ", "team: ", "content: mounted", "content: there is no",
                                              "content: refused", "data.tmp to ", "kits: the composition",
                                              "stuck: ", "ios: resumed", "ios: match summary" };
        NSMutableData* out = [NSMutableData data];
        const char* at = (const char*)log.bytes + part.location;
        const char* const end = at + part.length;
        int threads = 0;    // a dozen thread lines show what hangs; a long run writes thousands
        while (at < end) {
            const char* nl = (const char*)memchr(at, '\n', size_t(end - at));
            const char* const next = nl ? nl + 1 : end;
            for (const char* word : kWords)
                if (memmem(at, size_t(next - at), word, strlen(word))) {
                    if (!strcmp(word, "stuck: ") && ++threads > 12) break;
                    [out appendBytes:at length:NSUInteger(next - at)];
                    break;
                }
            at = next;
        }
        if (out.length <= kSteps) return out;
        NSData* newest = [out subdataWithRange:NSMakeRange(out.length - kSteps, kSteps)];
        const char* nl = (const char*)memchr(newest.bytes, '\n', newest.length);
        const NSUInteger skip = nl ? NSUInteger(nl + 1 - (const char*)newest.bytes) : 0;
        return [newest subdataWithRange:NSMakeRange(skip, newest.length - skip)];
    }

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
                    [cut appendData:[@"... what the player did in between:\n" dataUsingEncoding:NSUTF8StringEncoding]];
                    const NSUInteger done = end.location + 1;
                    [cut appendData:Steps(data, NSMakeRange(done, from - done))];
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

    UIColor* Lime() { return PESAccent(); }

    void Tell(UIViewController* host, NSString* title, NSString* message)
    {
        UIAlertController* a = [UIAlertController alertControllerWithTitle:title message:message
                                                            preferredStyle:UIAlertControllerStyleAlert];
        [a addAction:[UIAlertAction actionWithTitle:PESTr(@"ตกลง") style:UIAlertActionStyleDefault handler:nil]];
        UIViewController* top = host;
        while (top.presentedViewController && !top.presentedViewController.isBeingDismissed) top = top.presentedViewController;
        [top presentViewController:a animated:YES completion:nil];
    }

    // Why a report was not taken, for the player.
    NSString* Failure(NSString* reason)
    {
        return [reason isEqual:@"slow"] ? PESTr(@"เพิ่งส่งไปเมื่อกี้ รอ 2 นาทีแล้วส่งใหม่ได้")
                                        : PESTr(@"ส่งไม่สำเร็จ ตรวจสอบอินเทอร์เน็ตแล้วลองใหม่");
    }

    // Sends the log at path with a note and pictures. done runs on the main queue: reply is the
    // worker's answer { ok, id, images } or nil when there was none.
    void Upload(NSString* server, NSString* path, NSString* kind, NSString* note, NSArray<UIImage*>* images,
                void (^done)(NSDictionary* reply))
    {
        NSString* ios = UIDevice.currentDevice.systemVersion ?: @"?";
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            NSMutableArray<NSString*>* pictures = [NSMutableArray array];
            for (UIImage* image in images) {
                NSData* jpg = PESPhotoJPEG(image, 1280, 250 * 1024);
                if (jpg) [pictures addObject:[jpg base64EncodedStringWithOptions:0]];
            }
            NSString* log = path ? Tail(path) : nil;
            NSDictionary* body = @{
                @"device": PESKeyDeviceId() ?: @"", @"kind": kind, @"note": note ?: @"",
                @"log": log.length ? log : @"(no log on this device)", @"images": pictures,
                @"build": [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleVersion"] ?: @"?",
                @"model": Model(), @"ios": ios,
            };
            NSURL* url = [NSURL URLWithString:[(server ?: @"") stringByAppendingString:@"/crash"]];
            if (!server.length || !url) { dispatch_async(dispatch_get_main_queue(), ^{ done(nil); }); return; }
            NSMutableURLRequest* req = [NSMutableURLRequest requestWithURL:url];
            req.HTTPMethod = @"POST";
            req.timeoutInterval = 60;
            [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
            req.HTTPBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
            [[NSURLSession.sharedSession dataTaskWithRequest:req completionHandler:^(NSData* data, NSURLResponse*, NSError*) {
                id obj = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
                dispatch_async(dispatch_get_main_queue(), ^{ done([obj isKindOfClass:NSDictionary.class] ? obj : nil); });
            }] resume];
        });
    }

    void TellSent(UIViewController* host, NSDictionary* reply, NSUInteger pictures)
    {
        NSString* message = [NSString stringWithFormat:PESTr(@"เลขรายงาน %@ · แจ้งเลขนี้กับผู้พัฒนาได้"),
                                                       [NSString stringWithFormat:@"#%@", reply[@"id"]]];
        if ([reply[@"images"] unsignedIntegerValue] < pictures)
            message = [message stringByAppendingFormat:@"\n%@", PESTr(@"ข้อความกับ log ถึงแล้ว แต่รูปบางรูปส่งไม่ผ่าน")];
        Tell(host, PESTr(@"ส่งรายงานแล้ว ขอบคุณครับ 🙏"), message);
    }

    // The log a bug report is about. Before a game has started, this run's log has only the
    // launcher in it: what the player wants to tell about is the run before.
    NSString* LogToSend()
    {
        if (!g_logs) return nil;
        if (!android::Started()) {
            NSString* last = [g_logs stringByAppendingPathComponent:@"pes18.prev.log"];
            if ([[NSFileManager.defaultManager attributesOfItemAtPath:last error:nil] fileSize] > 64 * 1024) return last;
        }
        return [g_logs stringByAppendingPathComponent:@"pes18.log"];
    }
}

// The 🐞 button's form: a message, up to three pictures, send.
@interface PESBugReportViewController : UIViewController <UITextViewDelegate, UIImagePickerControllerDelegate,
                                                          UINavigationControllerDelegate>
- (instancetype)initWithServer:(NSString*)server;
@end

@implementation PESBugReportViewController
{
    NSString* _server;
    UITextView* _text;
    UILabel* _hint;
    UILabel* _note;
    UIButton* _close;
    UIButton* _send;
    NSMutableArray<UIImage*>* _pictures;
    NSArray<UIButton*>* _tiles;   // one per picture; the first empty one adds the next
    BOOL _sending;
}

static const NSUInteger kPictures = 3;
static const NSUInteger kNote = 2000;   // the worker keeps this many characters

- (instancetype)initWithServer:(NSString*)server
{
    if ((self = [super initWithNibName:nil bundle:nil])) {
        _server = [server copy];
        _pictures = [NSMutableArray array];
        self.modalPresentationStyle = UIModalPresentationOverFullScreen;
        self.modalTransitionStyle = UIModalTransitionStyleCrossDissolve;
    }
    return self;
}

- (void)viewDidLoad
{
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor colorWithWhite:0 alpha:0.45];

    UIView* card = [UIView new];
    card.translatesAutoresizingMaskIntoConstraints = NO;
    card.layer.cornerRadius = 28;
    PESGlassCard(card);
    [self.view addSubview:card];

    UILabel* title = [UILabel new];
    title.translatesAutoresizingMaskIntoConstraints = NO;
    title.text = PESPlain(PESTr(@"🐞  แจ้งบัค"));
    title.textColor = UIColor.whiteColor;
    title.font = [UIFont systemFontOfSize:18 weight:UIFontWeightBold];
    [card addSubview:title];
    UIImageView* bug = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"ladybug"]];
    bug.translatesAutoresizingMaskIntoConstraints = NO;
    bug.tintColor = Lime();
    bug.contentMode = UIViewContentModeScaleAspectFit;
    [card addSubview:bug];

    _close = [UIButton buttonWithType:UIButtonTypeSystem];
    _close.translatesAutoresizingMaskIntoConstraints = NO;
    PESSymbol(_close, @"xmark", UIColor.whiteColor);
    PESSymbolSize(_close, 14);
    _close.backgroundColor = [UIColor colorWithWhite:1 alpha:0.13];
    _close.layer.cornerRadius = 18;
    _close.accessibilityLabel = PESTr(@"ปิด");
    [_close addTarget:self action:@selector(closeTapped) forControlEvents:UIControlEventTouchUpInside];
    [card addSubview:_close];

    _text = [UITextView new];
    _text.translatesAutoresizingMaskIntoConstraints = NO;
    _text.backgroundColor = [UIColor colorWithWhite:1 alpha:0.08];
    _text.textColor = UIColor.whiteColor;
    _text.tintColor = Lime();
    _text.font = [UIFont systemFontOfSize:15];
    _text.keyboardAppearance = UIKeyboardAppearanceDark;
    _text.layer.cornerRadius = 18;
    _text.textContainerInset = UIEdgeInsetsMake(11, 10, 11, 10);
    _text.delegate = self;
    [card addSubview:_text];

    _hint = [UILabel new];
    _hint.translatesAutoresizingMaskIntoConstraints = NO;
    _hint.text = PESTr(@"เกิดอะไรขึ้น ตอนทำอะไรอยู่ เช่น ค้างตอนเข้าแมตช์");
    _hint.textColor = [UIColor colorWithWhite:1 alpha:0.4];
    _hint.font = _text.font;
    _hint.adjustsFontSizeToFitWidth = YES;
    _hint.minimumScaleFactor = 0.7;
    _hint.userInteractionEnabled = NO;
    [card addSubview:_hint];

    _note = [UILabel new];
    _note.translatesAutoresizingMaskIntoConstraints = NO;
    _note.font = [UIFont systemFontOfSize:12];
    _note.adjustsFontSizeToFitWidth = YES;
    _note.minimumScaleFactor = 0.7;
    [card addSubview:_note];

    UIStackView* row = [UIStackView new];
    row.translatesAutoresizingMaskIntoConstraints = NO;
    row.spacing = 8;
    [card addSubview:row];
    NSMutableArray<UIButton*>* tiles = [NSMutableArray array];
    for (NSUInteger i = 0; i < kPictures; ++i) {
        UIButton* tile = [UIButton buttonWithType:UIButtonTypeCustom];
        tile.tag = (NSInteger)i;
        tile.imageView.contentMode = UIViewContentModeScaleAspectFill;
        tile.backgroundColor = [UIColor colorWithWhite:1 alpha:0.08];
        tile.layer.cornerRadius = 16;
        tile.tintColor = Lime();
        tile.clipsToBounds = YES;
        [tile.widthAnchor constraintEqualToConstant:64].active = YES;
        [tile.heightAnchor constraintEqualToConstant:52].active = YES;
        [tile addTarget:self action:@selector(tileTapped:) forControlEvents:UIControlEventTouchUpInside];
        [row addArrangedSubview:tile];
        [tiles addObject:tile];
    }
    _tiles = tiles;

    _send = [UIButton buttonWithType:UIButtonTypeSystem];
    _send.translatesAutoresizingMaskIntoConstraints = NO;
    [_send setTitle:PESTr(@"ส่ง") forState:UIControlStateNormal];
    [_send setTitleColor:PESInk() forState:UIControlStateNormal];
    _send.titleLabel.font = [UIFont systemFontOfSize:17 weight:UIFontWeightBold];
    _send.backgroundColor = Lime();
    _send.layer.cornerRadius = 23;
    [_send addTarget:self action:@selector(sendTapped) forControlEvents:UIControlEventTouchUpInside];
    [card addSubview:_send];

    UILayoutGuide* safe = self.view.safeAreaLayoutGuide;
    NSLayoutConstraint* tall = [card.heightAnchor constraintEqualToConstant:320];
    tall.priority = UILayoutPriorityDefaultHigh;
    NSLayoutConstraint* wide = [card.widthAnchor constraintEqualToConstant:560];
    wide.priority = UILayoutPriorityDefaultHigh;
    NSLayoutConstraint* middle = [card.centerYAnchor constraintEqualToAnchor:safe.centerYAnchor];
    middle.priority = UILayoutPriorityDefaultLow;   // the keyboard pushes the card up
    [NSLayoutConstraint activateConstraints:@[
        tall, wide, middle,
        [card.centerXAnchor constraintEqualToAnchor:safe.centerXAnchor],
        [card.widthAnchor constraintLessThanOrEqualToAnchor:safe.widthAnchor constant:-24],
        [card.topAnchor constraintGreaterThanOrEqualToAnchor:safe.topAnchor constant:8],
        [card.bottomAnchor constraintLessThanOrEqualToAnchor:safe.bottomAnchor constant:-8],
        [card.bottomAnchor constraintLessThanOrEqualToAnchor:self.view.keyboardLayoutGuide.topAnchor constant:-8],
        [title.topAnchor constraintEqualToAnchor:card.topAnchor constant:16],
        [bug.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:22],
        [bug.centerYAnchor constraintEqualToAnchor:title.centerYAnchor],
        [bug.widthAnchor constraintEqualToConstant:20],
        [bug.heightAnchor constraintEqualToConstant:20],
        [title.leadingAnchor constraintEqualToAnchor:bug.trailingAnchor constant:9],
        [_close.centerYAnchor constraintEqualToAnchor:title.centerYAnchor],
        [_close.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-18],
        [_close.widthAnchor constraintEqualToConstant:36],
        [_close.heightAnchor constraintEqualToConstant:36],
        [_text.topAnchor constraintEqualToAnchor:title.bottomAnchor constant:13],
        [_text.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:18],
        [_text.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-18],
        [_hint.topAnchor constraintEqualToAnchor:_text.topAnchor constant:11],
        [_hint.leadingAnchor constraintEqualToAnchor:_text.leadingAnchor constant:15],
        [_hint.trailingAnchor constraintLessThanOrEqualToAnchor:_text.trailingAnchor constant:-15],
        [_note.topAnchor constraintEqualToAnchor:_text.bottomAnchor constant:4],
        [_note.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:22],
        [_note.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-22],
        [_note.heightAnchor constraintEqualToConstant:16],
        [row.topAnchor constraintEqualToAnchor:_note.bottomAnchor constant:6],
        [row.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:18],
        [row.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-16],
        [_send.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-18],
        [_send.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [_send.widthAnchor constraintEqualToConstant:120],
        [_send.heightAnchor constraintEqualToConstant:46],
    ]];
    [self say:nil];
    [self refresh];
}

// What goes with the message, or what went wrong.
- (void)say:(NSString*)problem
{
    _note.textColor = problem ? [UIColor colorWithRed:1.0 green:0.55 blue:0.4 alpha:1] : [UIColor colorWithWhite:1 alpha:0.6];
    _note.text = problem ?: [NSString stringWithFormat:PESTr(@"แนบ log ให้อัตโนมัติ · %@ · iOS %@ · รูปได้ไม่เกิน 3 รูป แตะรูปเพื่อเอาออก"),
                                                       Model(), UIDevice.currentDevice.systemVersion];
}

- (void)refresh
{
    [_tiles enumerateObjectsUsingBlock:^(UIButton* tile, NSUInteger i, BOOL*) {
        const BOOL filled = i < self->_pictures.count;
        tile.hidden = i > self->_pictures.count;
        tile.enabled = !self->_sending;
        // A picture fills its tile; the symbol of an empty one stays in the middle.
        [tile setImage:filled ? self->_pictures[i] : [UIImage systemImageNamed:@"photo.badge.plus"] forState:UIControlStateNormal];
        tile.imageView.contentMode = filled ? UIViewContentModeScaleAspectFill : UIViewContentModeCenter;
        tile.contentHorizontalAlignment = filled ? UIControlContentHorizontalAlignmentFill : UIControlContentHorizontalAlignmentCenter;
        tile.contentVerticalAlignment = filled ? UIControlContentVerticalAlignmentFill : UIControlContentVerticalAlignmentCenter;
        tile.accessibilityLabel = filled ? PESTr(@"เอารูปออก") : PESTr(@"เพิ่มรูป");
    }];
    NSString* text = [_text.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    _hint.hidden = _text.text.length > 0;
    _text.editable = !_sending;
    _close.enabled = !_sending;
    _send.enabled = !_sending && (text.length || _pictures.count);
    _send.alpha = _send.enabled ? 1.0 : 0.45;
    [_send setTitle:_sending ? PESTr(@"กำลังส่ง…") : PESTr(@"ส่ง") forState:UIControlStateNormal];
}

- (void)textViewDidChange:(UITextView*)view { [self refresh]; }

- (void)tileTapped:(UIButton*)tile
{
    const NSUInteger i = (NSUInteger)tile.tag;
    if (i < _pictures.count) {
        [_pictures removeObjectAtIndex:i];
        [self refresh];
        return;
    }
    if (![UIImagePickerController isSourceTypeAvailable:UIImagePickerControllerSourceTypePhotoLibrary]) return;
    [_text resignFirstResponder];
    UIImagePickerController* picker = [UIImagePickerController new];
    picker.sourceType = UIImagePickerControllerSourceTypePhotoLibrary;
    picker.delegate = self;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)imagePickerControllerDidCancel:(UIImagePickerController*)picker
{
    [picker dismissViewControllerAnimated:YES completion:nil];
}

- (void)imagePickerController:(UIImagePickerController*)picker didFinishPickingMediaWithInfo:(NSDictionary<UIImagePickerControllerInfoKey, id>*)info
{
    UIImage* image = info[UIImagePickerControllerOriginalImage];
    [picker dismissViewControllerAnimated:YES completion:nil];
    if (!image || _pictures.count >= kPictures) return;
    // Kept small from here on: the form may be over a running game, and a photo from the
    // camera takes some 50 MB once it is drawn. 1280 is what is sent.
    const CGFloat longest = MAX(image.size.width, image.size.height) * image.scale;
    if (longest > 1280) {
        const CGFloat by = 1280 / longest * image.scale;
        const CGSize size = CGSizeMake(MAX(1, round(image.size.width * by)), MAX(1, round(image.size.height * by)));
        UIGraphicsImageRendererFormat* format = [UIGraphicsImageRendererFormat preferredFormat];
        format.scale = 1;
        format.opaque = YES;
        @autoreleasepool {
            image = [[[UIGraphicsImageRenderer alloc] initWithSize:size format:format]
                imageWithActions:^(UIGraphicsImageRendererContext*) { [image drawInRect:CGRectMake(0, 0, size.width, size.height)]; }];
        }
    }
    [_pictures addObject:image];
    [self refresh];
}

- (void)sendTapped
{
    NSString* text = [_text.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (text.length > kNote) {
        [self say:[NSString stringWithFormat:PESTr(@"ข้อความยาวเกินไป (%lu จาก 2000 ตัว)"), (unsigned long)text.length]];
        return;
    }
    [_text resignFirstResponder];
    _sending = YES;
    [self say:nil];
    [self refresh];
    const NSUInteger pictures = _pictures.count;
    Upload(_server, LogToSend(), @"manual", text, [_pictures copy], ^(NSDictionary* reply) {
        self->_sending = NO;
        if (![reply[@"ok"] boolValue]) {   // the message and the pictures stay, to try again
            [self say:Failure(reply[@"reason"])];
            [self refresh];
            return;
        }
        UIViewController* host = self.presentingViewController;
        [self dismissViewControllerAnimated:YES completion:^{ if (host) TellSent(host, reply, pictures); }];
    });
}

- (void)closeTapped { [self dismissViewControllerAnimated:YES completion:nil]; }
@end

void PESReportsAtLaunch(NSString* logsFolder)
{
    g_logs = logsFolder;
    NSUserDefaults* ud = NSUserDefaults.standardUserDefaults;
    if (![ud boolForKey:@"game_session"]) return;
    [ud setBool:NO forKey:@"game_session"];
    NSString* log = [logsFolder stringByAppendingPathComponent:@"pes18.log"];
    NSString* kept = [logsFolder stringByAppendingPathComponent:@"pes18.prev.log"];
    NSFileManager* fm = NSFileManager.defaultManager;
    if (![fm fileExistsAtPath:log]) return;
    // The run before, however short: a game that dies at once writes little.
    [fm removeItemAtPath:kept error:nil];
    if ([fm moveItemAtPath:log toPath:kept error:nil]) [ud setBool:YES forKey:@"crash_pending"];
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
    NSString* path = [g_logs stringByAppendingPathComponent:@"pes18.prev.log"];
    UIAlertController* a = [UIAlertController alertControllerWithTitle:PESTr(@"ครั้งก่อนเกมปิดตัวไปกลางคัน")
        message:PESTr(@"ส่ง log ให้ผู้พัฒนาช่วยหาสาเหตุไหมครับ? (ส่งแค่ log ของเกม ไม่มีข้อมูลส่วนตัว)")
        preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:PESTr(@"ส่งรายงาน") style:UIAlertActionStyleDefault handler:^(UIAlertAction* x) {
        __weak UIViewController* weakHost = host;
        Upload(server, path, @"crash", nil, @[], ^(NSDictionary* reply) {
            UIViewController* h = weakHost;
            if (!h) return;
            if ([reply[@"ok"] boolValue]) TellSent(h, reply, 0);
            else Tell(h, Failure(reply[@"reason"]), nil);
        });
    }]];
    [a addAction:[UIAlertAction actionWithTitle:PESTr(@"ไม่ส่ง") style:UIAlertActionStyleCancel handler:nil]];
    [host presentViewController:a animated:YES completion:nil];
}

void PESReportsShowForm(UIViewController* host, NSString* server)
{
    [host presentViewController:[[PESBugReportViewController alloc] initWithServer:server] animated:YES completion:nil];
}
