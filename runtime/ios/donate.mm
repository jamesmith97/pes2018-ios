// The support QR sheet (donate.h).
#import "donate.h"
#import "lang.h"

namespace
{
    UIColor* Lime() { return [UIColor colorWithRed:0.776 green:1.0 blue:0.239 alpha:1]; }
    NSURL* CacheFile()
    {
        NSURL* dir = [NSFileManager.defaultManager URLsForDirectory:NSCachesDirectory inDomains:NSUserDomainMask].firstObject;
        return [dir URLByAppendingPathComponent:@"donate-qr.jpg"];
    }
}

@implementation PESDonateViewController
{
    NSURL* _url;
    UIImageView* _image;
    UILabel* _note;
    UIButton* _save;
}

- (instancetype)initWithURL:(NSURL*)url
{
    if ((self = [super initWithNibName:nil bundle:nil])) {
        _url = url;
        self.modalPresentationStyle = UIModalPresentationOverFullScreen;
        self.modalTransitionStyle = UIModalTransitionStyleCrossDissolve;
    }
    return self;
}

- (void)viewDidLoad
{
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor colorWithWhite:0 alpha:0.7];

    UIView* card = [UIView new];
    card.translatesAutoresizingMaskIntoConstraints = NO;
    card.backgroundColor = [UIColor colorWithRed:0.07 green:0.09 blue:0.08 alpha:0.97];
    card.layer.cornerRadius = 18;
    card.layer.borderWidth = 1;
    card.layer.borderColor = [Lime() colorWithAlphaComponent:0.4].CGColor;
    [self.view addSubview:card];

    UILabel* title = [UILabel new];
    title.translatesAutoresizingMaskIntoConstraints = NO;
    title.text = PESTr(@"สนับสนุนผมได้ที่นี่ครับ ขอบคุณครับ❤️");
    title.textColor = UIColor.whiteColor;
    title.font = [UIFont systemFontOfSize:16 weight:UIFontWeightBold];
    title.textAlignment = NSTextAlignmentCenter;
    title.adjustsFontSizeToFitWidth = YES;
    title.minimumScaleFactor = 0.7;
    [card addSubview:title];

    _image = [UIImageView new];
    _image.translatesAutoresizingMaskIntoConstraints = NO;
    _image.contentMode = UIViewContentModeScaleAspectFit;
    _image.backgroundColor = UIColor.whiteColor;
    _image.layer.cornerRadius = 10;
    _image.clipsToBounds = YES;
    [card addSubview:_image];

    _note = [UILabel new];
    _note.translatesAutoresizingMaskIntoConstraints = NO;
    _note.text = PESTr(@"กำลังโหลด QR…");
    _note.textColor = [UIColor colorWithWhite:1 alpha:0.65];
    _note.font = [UIFont systemFontOfSize:12];
    _note.textAlignment = NSTextAlignmentCenter;
    _note.numberOfLines = 2;
    [card addSubview:_note];

    _save = [UIButton buttonWithType:UIButtonTypeSystem];
    _save.translatesAutoresizingMaskIntoConstraints = NO;
    [_save setTitle:PESTr(@"บันทึกรูป") forState:UIControlStateNormal];
    [_save setTitleColor:UIColor.blackColor forState:UIControlStateNormal];
    _save.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightBold];
    _save.backgroundColor = Lime();
    _save.layer.cornerRadius = 10;
    _save.enabled = NO;
    [_save addTarget:self action:@selector(saveTapped) forControlEvents:UIControlEventTouchUpInside];
    [card addSubview:_save];

    UIButton* close = [UIButton buttonWithType:UIButtonTypeSystem];
    close.translatesAutoresizingMaskIntoConstraints = NO;
    [close setTitle:PESTr(@"ปิด") forState:UIControlStateNormal];
    [close setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    close.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    close.backgroundColor = [UIColor colorWithWhite:1 alpha:0.1];
    close.layer.cornerRadius = 10;
    [close addTarget:self action:@selector(closeTapped) forControlEvents:UIControlEventTouchUpInside];
    [card addSubview:close];

    UILayoutGuide* safe = self.view.safeAreaLayoutGuide;
    NSLayoutConstraint* tall = [card.heightAnchor constraintEqualToAnchor:safe.heightAnchor constant:-24];
    tall.priority = UILayoutPriorityDefaultHigh;
    [NSLayoutConstraint activateConstraints:@[
        [card.centerXAnchor constraintEqualToAnchor:safe.centerXAnchor],
        [card.centerYAnchor constraintEqualToAnchor:safe.centerYAnchor],
        [card.heightAnchor constraintLessThanOrEqualToAnchor:safe.heightAnchor constant:-24],
        [card.widthAnchor constraintLessThanOrEqualToAnchor:safe.widthAnchor constant:-24],
        tall,
        [card.widthAnchor constraintEqualToConstant:320],
        [title.topAnchor constraintEqualToAnchor:card.topAnchor constant:14],
        [title.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:14],
        [title.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-14],
        [_image.topAnchor constraintEqualToAnchor:title.bottomAnchor constant:10],
        [_image.centerXAnchor constraintEqualToAnchor:card.centerXAnchor],
        [_image.widthAnchor constraintLessThanOrEqualToAnchor:card.widthAnchor constant:-28],
        [_note.topAnchor constraintEqualToAnchor:_image.bottomAnchor constant:8],
        [_note.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:14],
        [_note.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-14],
        [_save.topAnchor constraintEqualToAnchor:_note.bottomAnchor constant:10],
        [_save.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:14],
        [_save.heightAnchor constraintEqualToConstant:40],
        [close.topAnchor constraintEqualToAnchor:_save.topAnchor],
        [close.leadingAnchor constraintEqualToAnchor:_save.trailingAnchor constant:10],
        [close.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-14],
        [close.widthAnchor constraintEqualToAnchor:_save.widthAnchor],
        [close.heightAnchor constraintEqualToConstant:40],
        [close.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-14],
    ]];
    // The picture is about as tall as wide; keep it square-ish within the card.
    [_image.heightAnchor constraintEqualToAnchor:_image.widthAnchor multiplier:0.93].active = YES;
    NSLayoutConstraint* wide = [_image.widthAnchor constraintEqualToAnchor:card.widthAnchor constant:-28];
    wide.priority = UILayoutPriorityDefaultLow;
    wide.active = YES;

    [self.view addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(backgroundTapped:)]];

    UIImage* cached = [UIImage imageWithContentsOfFile:CacheFile().path];
    if (cached) [self show:cached];
    [self load];
}

- (void)show:(UIImage*)img
{
    _image.image = img;
    _note.text = PESTr(@"สแกนด้วยแอปธนาคาร หรือกดบันทึกรูปแล้วเลือกรูปในแอปธนาคาร");
    _save.enabled = YES;
}

- (void)load
{
    NSURLSessionConfiguration* cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    cfg.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
    cfg.timeoutIntervalForRequest = 15;
    __weak PESDonateViewController* weakSelf = self;
    [[[NSURLSession sessionWithConfiguration:cfg] dataTaskWithURL:_url
        completionHandler:^(NSData* data, NSURLResponse* resp, NSError* error) {
        const NSInteger status = [resp isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse*)resp).statusCode : 0;
        UIImage* img = (data && !error && status == 200) ? [UIImage imageWithData:data] : nil;
        if (img) [data writeToURL:CacheFile() atomically:YES];
        dispatch_async(dispatch_get_main_queue(), ^{
            PESDonateViewController* s = weakSelf;
            if (!s) return;
            if (img) [s show:img];
            else if (!s->_image.image) s->_note.text = PESTr(@"โหลด QR ไม่ได้ ต่ออินเทอร์เน็ตแล้วลองใหม่");
        });
    }] resume];
}

- (void)saveTapped
{
    if (!_image.image) return;
    UIImageWriteToSavedPhotosAlbum(_image.image, self, @selector(image:didFinishSavingWithError:contextInfo:), nil);
}

- (void)image:(UIImage*)image didFinishSavingWithError:(NSError*)error contextInfo:(void*)info
{
    _note.text = error ? PESTr(@"บันทึกไม่ได้ ลองอนุญาตการเข้าถึงรูปภาพในการตั้งค่า") : PESTr(@"บันทึกลงอัลบั้มแล้ว ขอบคุณครับ❤️");
}

- (void)backgroundTapped:(UITapGestureRecognizer*)tap
{
    UIView* hit = [self.view hitTest:[tap locationInView:self.view] withEvent:nil];
    if (hit == self.view) [self closeTapped];
}

- (void)closeTapped { [self dismissViewControllerAnimated:YES completion:nil]; }
@end
