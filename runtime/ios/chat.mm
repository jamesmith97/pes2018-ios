// The launcher's chat room (chat.h). Messages come from the stats worker:
//   GET  /chat?after=<id>  -> { messages: [{ id, name, text, at }] }  (the last 60 when after=0)
//   POST /chat { device, name, text, image? } -> { ok, reason? }
//        image = a base64 JPEG (at most ~250 KB, resized here to 800 px)
//   GET  /chat/img?id=<n>  -> the JPEG of a message whose "image" is n
//   GET  /chat?...&from=<oldest id>&device=<id> also -> reactions [{message, emoji, n}], mine [{message, emoji}]
//   POST /chat/react { device, id, emoji } -> one reaction per device and message, Facebook style
//   POST /chat { ..., file, file_name } -> a file of at most 1 MB; GET /chat/file?id=<n> fetches it
// A long press on a message opens the emoji bar with "copy" (and "save photo" / "open file").
// Dev mode: a long press on the title asks for the worker's ADMIN_KEY (kept on this phone only).
// Then this phone's messages show a red name with DEV, and the long-press menu can delete a
// message, ban its sender or clear the chat (POST /chat/admin).
// The list is polled every 4 s while the room is open. Nicknames are the player's
// own choice, kept on the phone; the worker keeps the device id only to block
// a spammer (chat_bans) and to hold each device to one message every 3 s.
#import "chat.h"
#import "lang.h"
#import "glass.h"
#import <UserNotifications/UserNotifications.h>

namespace
{
    UIColor* Lime() { return PESAccent(); }
    NSString* const kNameKey = @"chat_name";
    NSString* const kAdminKey = @"chat_admin_key";
    UIColor* DevRed() { return [UIColor colorWithRed:1.0 green:0.27 blue:0.27 alpha:1]; }
    NSArray<NSString*>* Emoji() { return @[ @"👍", @"❤️", @"😂", @"😮", @"😢", @"😡" ]; }
    const NSUInteger kMaxFile = 1024 * 1024;
}

NSData* PESPhotoJPEG(UIImage* image, CGFloat maxSide, NSUInteger maxBytes)
{
    for (CGFloat side = maxSide; side >= 320; side *= 0.75) {
        const CGSize in = image.size;
        const CGFloat k = MIN(1.0, side / MAX(in.width, in.height));
        const CGSize out = CGSizeMake(floor(in.width * k), floor(in.height * k));
        UIGraphicsImageRendererFormat* fmt = [UIGraphicsImageRendererFormat preferredFormat];
        fmt.scale = 1;
        fmt.opaque = YES;
        UIImage* small = [[[UIGraphicsImageRenderer alloc] initWithSize:out format:fmt]
            imageWithActions:^(UIGraphicsImageRendererContext*) { [image drawInRect:CGRectMake(0, 0, out.width, out.height)]; }];
        for (CGFloat q = 0.65; q >= 0.3; q -= 0.12) {
            NSData* jpg = UIImageJPEGRepresentation(small, q);
            if (jpg.length && jpg.length <= maxBytes) return jpg;
        }
    }
    return nil;
}

// Full-screen view of one chat photo; a tap anywhere closes it.
@interface PESChatPhotoViewController : UIViewController
@property(nonatomic, strong) UIImage* image;
@end

@implementation PESChatPhotoViewController
- (void)viewDidLoad
{
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor colorWithWhite:0 alpha:0.92];
    UIImageView* iv = [[UIImageView alloc] initWithImage:self.image];
    iv.contentMode = UIViewContentModeScaleAspectFit;
    iv.frame = self.view.bounds;
    iv.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self.view addSubview:iv];
    [self.view addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(close)]];
}
- (void)close { [self dismissViewControllerAnimated:YES completion:nil]; }
@end

@implementation PESChatViewController
{
    NSString* _server;
    NSString* _device;
    NSMutableArray<NSDictionary*>* _messages;
    long long _lastId;
    UITableView* _table;
    UITextField* _field;
    UIButton* _send;
    UIButton* _photo;
    UIButton* _attach;
    // Reactions of the messages shown: message id -> { emoji -> count }, and this device's own.
    NSDictionary<NSNumber*, NSDictionary<NSString*, NSNumber*>*>* _reactions;
    NSDictionary<NSNumber*, NSString*>* _mine;
    UIView* _menu;          // the long-press emoji bar and its dimmed backdrop
    UIButton* _bell;        // chat notifications on/off
    NSDictionary* _replyTo; // the message being answered (long press > ตอบกลับ)
    UIButton* _replyBar;    // "↩️ ตอบกลับ name: text  ✕" above the text field
    NSCache<NSNumber*, UIImage*>* _images;
    NSMutableSet<NSNumber*>* _imageLoading;
    UILabel* _note;
    UILabel* _online;
    NSTimer* _timer;
    bool _loading;
    bool _jumping;          // older messages are being fetched to show the one answered
    NSUInteger _keep;       // how many messages stay loaded
    long long _flash;       // the message lit up after a jump to it
    CGPoint _touchAt;       // where the list was last touched, in its own coordinates
    bool _toEnd;            // this phone just posted: show the end after the next load
    NSLayoutConstraint* _bottom;
}

- (instancetype)initWithServer:(NSString*)server device:(NSString*)device
{
    if ((self = [super initWithNibName:nil bundle:nil])) {
        _server = server;
        _device = device;
        _messages = [NSMutableArray array];
        _keep = 200;
        _images = [NSCache new];
        _images.countLimit = 60;
        _imageLoading = [NSMutableSet set];
        self.modalPresentationStyle = UIModalPresentationOverFullScreen;
    }
    return self;
}

- (void)viewDidLoad
{
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor colorWithWhite:0 alpha:_overGame ? 0.0 : 0.4];
    if (_overGame) {   // a tap on the picture closes the panel
        UIButton* outside = [UIButton buttonWithType:UIButtonTypeCustom];
        outside.frame = self.view.bounds;
        outside.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [outside addTarget:self action:@selector(outsideTapped) forControlEvents:UIControlEventTouchUpInside];
        [self.view addSubview:outside];
    }

    UIView* card = [UIView new];
    card.translatesAutoresizingMaskIntoConstraints = NO;
    card.layer.cornerRadius = _overGame ? 22 : 28;
    if (_overGame) {   // a plain colour: live glass over the game would cost frames
        card.backgroundColor = [UIColor colorWithRed:0.05 green:0.08 blue:0.09 alpha:0.88];
        card.layer.borderWidth = 1;
        card.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.18].CGColor;
    } else PESGlassCard(card);
    [self.view addSubview:card];

    UILabel* title = [UILabel new];
    title.translatesAutoresizingMaskIntoConstraints = NO;
    title.text = PESPlain(PESTr(@"💬 แชทผู้เล่น"));
    title.textColor = UIColor.whiteColor;
    title.font = [UIFont systemFontOfSize:17 weight:UIFontWeightBold];
    title.userInteractionEnabled = YES;
    [title addGestureRecognizer:[[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(titlePressed:)]];
    [card addSubview:title];

    _online = [UILabel new];
    _online.translatesAutoresizingMaskIntoConstraints = NO;
    _online.textColor = [UIColor colorWithWhite:1 alpha:0.7];
    _online.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    // On the narrow panel over the game this gives way before the buttons do.
    [_online setContentCompressionResistancePriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];
    [card addSubview:_online];

    UIButton* nameButton = [UIButton buttonWithType:UIButtonTypeSystem];
    nameButton.translatesAutoresizingMaskIntoConstraints = NO;
    [nameButton setTitle:PESTr(@"เปลี่ยนชื่อ") forState:UIControlStateNormal];
    [nameButton setTitleColor:Lime() forState:UIControlStateNormal];
    [nameButton addTarget:self action:@selector(askName) forControlEvents:UIControlEventTouchUpInside];
    [card addSubview:nameButton];

    _bell = [UIButton buttonWithType:UIButtonTypeSystem];
    _bell.translatesAutoresizingMaskIntoConstraints = NO;
    _bell.titleLabel.font = [UIFont systemFontOfSize:18];
    [_bell addTarget:self action:@selector(bellTapped) forControlEvents:UIControlEventTouchUpInside];
    [card addSubview:_bell];
    [self showBell];
    if (PESChatNotifyOn()) PESChatAskNotifyPermission();

    UIButton* close = [UIButton buttonWithType:UIButtonTypeSystem];
    close.translatesAutoresizingMaskIntoConstraints = NO;
    [close setTitle:PESTr(@"ปิด") forState:UIControlStateNormal];
    [close setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    [close addTarget:self action:@selector(closeTapped) forControlEvents:UIControlEventTouchUpInside];
    [card addSubview:close];

    _table = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStylePlain];
    _table.translatesAutoresizingMaskIntoConstraints = NO;
    _table.backgroundColor = UIColor.clearColor;
    _table.separatorStyle = UITableViewCellSeparatorStyleNone;
    _table.dataSource = self;
    _table.rowHeight = UITableViewAutomaticDimension;
    _table.estimatedRowHeight = 44;
    _table.delegate = self;   // a tap on a photo opens it full screen
    [_table registerClass:UITableViewCell.class forCellReuseIdentifier:@"m"];
    UILongPressGestureRecognizer* press = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(longPressed:)];
    press.delegate = self;   // it sees every touch first, and notes where it was
    [_table addGestureRecognizer:press];
    [card addSubview:_table];

    _note = [UILabel new];
    _note.translatesAutoresizingMaskIntoConstraints = NO;
    _note.textColor = [UIColor colorWithWhite:1 alpha:0.6];
    _note.font = [UIFont systemFontOfSize:12];
    _note.textAlignment = NSTextAlignmentCenter;
    _note.text = PESTr(@"กำลังโหลดข้อความ…");
    [card addSubview:_note];

    _replyBar = [UIButton buttonWithType:UIButtonTypeCustom];
    _replyBar.translatesAutoresizingMaskIntoConstraints = NO;
    _replyBar.backgroundColor = [UIColor colorWithRed:0.13 green:0.16 blue:0.18 alpha:1];
    _replyBar.layer.cornerRadius = 12;
    _replyBar.titleLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
    _replyBar.titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    [_replyBar setTitleColor:Lime() forState:UIControlStateNormal];
    _replyBar.hidden = YES;
    [_replyBar addTarget:self action:@selector(replyBarTapped:event:) forControlEvents:UIControlEventTouchUpInside];
    _replyBar.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    _replyBar.contentEdgeInsets = UIEdgeInsetsMake(0, 12, 0, 48);
#pragma clang diagnostic pop
    UILabel* drop = [UILabel new];   // its place in the bar decides (replyBarTapped)
    drop.translatesAutoresizingMaskIntoConstraints = NO;
    drop.text = @"✕";
    drop.textColor = Lime();
    drop.font = [UIFont systemFontOfSize:14 weight:UIFontWeightBold];
    [_replyBar addSubview:drop];
    [NSLayoutConstraint activateConstraints:@[
        [drop.centerYAnchor constraintEqualToAnchor:_replyBar.centerYAnchor],
        [drop.trailingAnchor constraintEqualToAnchor:_replyBar.trailingAnchor constant:-18],
    ]];
    [card addSubview:_replyBar];

    _field = [UITextField new];
    _field.translatesAutoresizingMaskIntoConstraints = NO;
    _field.placeholder = PESTr(@"พิมพ์ข้อความ…");
    _field.textColor = UIColor.whiteColor;
    _field.backgroundColor = [UIColor colorWithWhite:1 alpha:0.08];
    _field.layer.cornerRadius = 19;
    _field.leftView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 14, 10)];
    _field.leftViewMode = UITextFieldViewModeAlways;
    _field.returnKeyType = UIReturnKeySend;
    _field.delegate = self;
    _field.attributedPlaceholder = [[NSAttributedString alloc] initWithString:PESTr(@"พิมพ์ข้อความ…")
        attributes:@{NSForegroundColorAttributeName: [UIColor colorWithWhite:1 alpha:0.4]}];
    [card addSubview:_field];

    _photo = [UIButton buttonWithType:UIButtonTypeSystem];
    _photo.translatesAutoresizingMaskIntoConstraints = NO;
    PESSymbol(_photo, @"photo", Lime());
    PESSymbolSize(_photo, 16);
    _photo.backgroundColor = [UIColor colorWithWhite:1 alpha:0.08];
    _photo.layer.cornerRadius = 19;
    [_photo addTarget:self action:@selector(photoTapped) forControlEvents:UIControlEventTouchUpInside];
    [card addSubview:_photo];

    _attach = [UIButton buttonWithType:UIButtonTypeSystem];
    _attach.translatesAutoresizingMaskIntoConstraints = NO;
    PESSymbol(_attach, @"paperclip", Lime());
    PESSymbolSize(_attach, 16);
    _attach.backgroundColor = [UIColor colorWithWhite:1 alpha:0.08];
    _attach.layer.cornerRadius = 19;
    [_attach addTarget:self action:@selector(attachTapped) forControlEvents:UIControlEventTouchUpInside];
    [card addSubview:_attach];

    _send = [UIButton buttonWithType:UIButtonTypeSystem];
    _send.translatesAutoresizingMaskIntoConstraints = NO;
    [_send setTitle:PESTr(@"ส่ง") forState:UIControlStateNormal];
    [_send setTitleColor:PESInk() forState:UIControlStateNormal];
    _send.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightBold];
    _send.backgroundColor = Lime();
    _send.layer.cornerRadius = 19;
    [_send addTarget:self action:@selector(sendTapped) forControlEvents:UIControlEventTouchUpInside];
    [card addSubview:_send];

    UILayoutGuide* safe = self.view.safeAreaLayoutGuide;
    // The card reaches the bottom of the screen unless the keyboard is in the way.
    // The system's own guide says where the keyboard is; the notifications below
    // alone were seen to leave the text field underneath it.
    _bottom = [card.bottomAnchor constraintLessThanOrEqualToAnchor:safe.bottomAnchor constant:-8];
    NSLayoutConstraint* fill = [card.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-8];
    fill.priority = UILayoutPriorityDefaultHigh;
    fill.active = YES;
    if (@available(iOS 15.0, *))
        [card.bottomAnchor constraintLessThanOrEqualToAnchor:self.view.keyboardLayoutGuide.topAnchor constant:-8].active = YES;
    [NSLayoutConstraint activateConstraints:@[
        [card.topAnchor constraintEqualToAnchor:safe.topAnchor constant:8],
        _bottom,
        _overGame ? [card.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-4]
                  : [card.centerXAnchor constraintEqualToAnchor:safe.centerXAnchor],
        [card.widthAnchor constraintEqualToAnchor:safe.widthAnchor multiplier:_overGame ? 0.55 : 0.7],
        [title.topAnchor constraintEqualToAnchor:card.topAnchor constant:12],
        [title.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:16],
        [_online.leadingAnchor constraintEqualToAnchor:title.trailingAnchor constant:12],
        [_online.lastBaselineAnchor constraintEqualToAnchor:title.lastBaselineAnchor],
        [_online.trailingAnchor constraintLessThanOrEqualToAnchor:_bell.leadingAnchor constant:-8],
        [close.centerYAnchor constraintEqualToAnchor:title.centerYAnchor],
        [close.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-16],
        [nameButton.centerYAnchor constraintEqualToAnchor:title.centerYAnchor],
        [nameButton.trailingAnchor constraintEqualToAnchor:close.leadingAnchor constant:-16],
        [_bell.centerYAnchor constraintEqualToAnchor:title.centerYAnchor],
        [_bell.trailingAnchor constraintEqualToAnchor:nameButton.leadingAnchor constant:-12],
        [_table.topAnchor constraintEqualToAnchor:title.bottomAnchor constant:8],
        [_table.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:8],
        [_table.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-8],
        [_note.topAnchor constraintEqualToAnchor:_table.bottomAnchor constant:2],
        [_note.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:12],
        [_note.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-12],
        [_field.topAnchor constraintEqualToAnchor:_note.bottomAnchor constant:4],
        [_replyBar.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:12],
        [_replyBar.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-12],
        [_replyBar.centerYAnchor constraintEqualToAnchor:_note.centerYAnchor],
        [_replyBar.heightAnchor constraintEqualToConstant:24],
        [_attach.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:12],
        [_attach.centerYAnchor constraintEqualToAnchor:_field.centerYAnchor],
        [_attach.widthAnchor constraintEqualToConstant:44],
        [_attach.heightAnchor constraintEqualToConstant:38],
        [_photo.leadingAnchor constraintEqualToAnchor:_attach.trailingAnchor constant:8],
        [_photo.centerYAnchor constraintEqualToAnchor:_field.centerYAnchor],
        [_photo.widthAnchor constraintEqualToConstant:44],
        [_photo.heightAnchor constraintEqualToConstant:38],
        [_field.leadingAnchor constraintEqualToAnchor:_photo.trailingAnchor constant:8],
        [_field.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-12],
        [_field.heightAnchor constraintEqualToConstant:38],
        [_send.leadingAnchor constraintEqualToAnchor:_field.trailingAnchor constant:8],
        [_send.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-12],
        [_send.centerYAnchor constraintEqualToAnchor:_field.centerYAnchor],
        [_send.widthAnchor constraintEqualToConstant:64],
        [_send.heightAnchor constraintEqualToConstant:38],
    ]];

    for (NSNotificationName name in @[ UIKeyboardWillChangeFrameNotification, UIKeyboardDidShowNotification ])
        [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(keyboardChanged:) name:name object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(keyboardHides:)
                                               name:UIKeyboardWillHideNotification object:nil];
}

- (void)viewDidAppear:(BOOL)animated
{
    [super viewDidAppear:animated];
    [self load];
    _timer = [NSTimer scheduledTimerWithTimeInterval:4.0 target:self selector:@selector(load) userInfo:nil repeats:YES];
    if (![NSUserDefaults.standardUserDefaults stringForKey:kNameKey].length) [self askName];
}

- (void)viewWillDisappear:(BOOL)animated
{
    [super viewWillDisappear:animated];
    [_timer invalidate];
    _timer = nil;
}

// The first tap puts the keyboard away, the next one closes the chat.
- (void)outsideTapped
{
    if (_field.isFirstResponder) [_field resignFirstResponder];
    else [self closeTapped];
}

- (void)closeTapped
{
    [_field resignFirstResponder];
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)keyboardChanged:(NSNotification*)n
{
    const CGRect end = [n.userInfo[UIKeyboardFrameEndUserInfoKey] CGRectValue];
    if (CGRectIsEmpty(end)) return;   // says nothing about where the keyboard is
    const CGFloat overlap = MAX(0.0, CGRectGetMaxY(self.view.bounds) - [self.view convertRect:end fromView:nil].origin.y
                                     - self.view.safeAreaInsets.bottom);
    [self liftCard:overlap];
}

- (void)keyboardHides:(NSNotification*)n { [self liftCard:0]; }

// Someone reading the newest messages keeps seeing them as the list gets shorter.
- (void)liftCard:(CGFloat)overlap
{
    UITableView* t = _table;
    const bool atEnd = t.contentOffset.y + t.bounds.size.height - t.adjustedContentInset.bottom >= t.contentSize.height - 80;
    _bottom.constant = -8 - overlap;
    [UIView animateWithDuration:0.25 animations:^{
        [self.view layoutIfNeeded];
        const NSInteger rows = [t numberOfRowsInSection:0];
        if (atEnd && rows > 0)
            [t scrollToRowAtIndexPath:[NSIndexPath indexPathForRow:rows - 1 inSection:0]
                     atScrollPosition:UITableViewScrollPositionBottom animated:NO];
    }];
}

- (void)askName
{
    UIAlertController* alert = [UIAlertController alertControllerWithTitle:PESTr(@"ชื่อในแชท")
        message:PESTr(@"ตั้งชื่อที่จะให้คนอื่นเห็น (2–20 ตัวอักษร)") preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField* f) {
        f.text = [NSUserDefaults.standardUserDefaults stringForKey:kNameKey];
        f.placeholder = PESTr(@"ชื่อเล่น");
    }];
    __weak UIAlertController* weak = alert;
    [alert addAction:[UIAlertAction actionWithTitle:PESTr(@"ตกลง") style:UIAlertActionStyleDefault handler:^(UIAlertAction*) {
        NSString* name = [weak.textFields.firstObject.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (name.length >= 2) [NSUserDefaults.standardUserDefaults setObject:[name substringToIndex:MIN(name.length, (NSUInteger)20)] forKey:kNameKey];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:PESTr(@"ยกเลิก") style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)load
{
    if (_loading) return;
    _loading = true;
    const long long from = _messages.count ? [_messages.firstObject[@"id"] longLongValue] : 0;
    NSURL* url = [NSURL URLWithString:from
        ? [NSString stringWithFormat:@"%@/chat?after=%lld&from=%lld&device=%@", _server, _lastId, from, _device ?: @""]
        : [NSString stringWithFormat:@"%@/chat?after=%lld", _server, _lastId]];
    NSURLSessionConfiguration* cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    cfg.timeoutIntervalForRequest = 8;
    __weak PESChatViewController* weakSelf = self;
    [[[NSURLSession sessionWithConfiguration:cfg] dataTaskWithURL:url
        completionHandler:^(NSData* data, NSURLResponse*, NSError* error) {
        id obj = (data && !error) ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            PESChatViewController* s = weakSelf;
            if (!s) return;
            s->_loading = false;
            NSArray* list = [obj isKindOfClass:NSDictionary.class] ? obj[@"messages"] : nil;
            if (![list isKindOfClass:NSArray.class]) {
                if (!s->_messages.count) s->_note.text = PESTr(@"เชื่อมต่อแชทไม่ได้ ลองใหม่ภายหลัง");
                return;
            }
            id on = obj[@"online"];
            if ([on isKindOfClass:NSNumber.class])
                s->_online.text = [NSString stringWithFormat:PESTr(@"🟢 ออนไลน์ %ld คน"), MAX(1L, (long)[on longValue])];
            // Where to be afterwards. Opening: at the first message not read yet, or
            // at the newest. Later: follow new messages only from the end, so
            // someone reading older ones stays where they are.
            const bool opening = s->_lastId == 0;
            const long long seen = (long long)[NSUserDefaults.standardUserDefaults doubleForKey:@"chat_last_seen"];
            UITableView* t = s->_table;
            const bool atEnd = t.contentOffset.y + t.bounds.size.height - t.adjustedContentInset.bottom >= t.contentSize.height - 80;
            for (NSDictionary* m in list) {
                if (![m isKindOfClass:NSDictionary.class]) continue;
                const long long mid = [m[@"id"] longLongValue];
                if (mid <= s->_lastId) continue;
                s->_lastId = mid;
                [s->_messages addObject:m];
            }
            while (s->_messages.count > s->_keep) [s->_messages removeObjectAtIndex:0];
            // Read up to here: the launcher's 💬 badge counts from this id.
            if (s->_lastId > [NSUserDefaults.standardUserDefaults doubleForKey:@"chat_last_seen"])
                [NSUserDefaults.standardUserDefaults setDouble:(double)s->_lastId forKey:@"chat_last_seen"];
            s->_note.text = s->_messages.count ? PESTr(@"สุภาพกันนะครับ · กดค้างที่ข้อความเพื่อรีแอ็กหรือก๊อป") : PESTr(@"ยังไม่มีข้อความ เริ่มทักทายได้เลย");
            BOOL reactionsChanged = NO;
            if ([obj[@"reactions"] isKindOfClass:NSArray.class]) {
                NSMutableDictionary* all = [NSMutableDictionary dictionary];
                for (NSDictionary* r in obj[@"reactions"]) {
                    if (![r isKindOfClass:NSDictionary.class] || ![r[@"emoji"] isKindOfClass:NSString.class]) continue;
                    NSNumber* mid = @([r[@"message"] longLongValue]);
                    NSMutableDictionary* one = all[mid] ?: [NSMutableDictionary dictionary];
                    one[r[@"emoji"]] = @([r[@"n"] longValue]);
                    all[mid] = one;
                }
                NSMutableDictionary* mine = [NSMutableDictionary dictionary];
                for (NSDictionary* r in [obj[@"mine"] isKindOfClass:NSArray.class] ? obj[@"mine"] : @[]) {
                    if ([r isKindOfClass:NSDictionary.class] && [r[@"emoji"] isKindOfClass:NSString.class])
                        mine[@([r[@"message"] longLongValue])] = r[@"emoji"];
                }
                reactionsChanged = ![all isEqualToDictionary:s->_reactions ?: @{}] || ![mine isEqualToDictionary:s->_mine ?: @{}];
                s->_reactions = all;
                s->_mine = mine;
            }
            if ([obj[@"hidden"] isKindOfClass:NSArray.class] && [obj[@"hidden"] count]) {
                NSSet* gone = [NSSet setWithArray:[obj[@"hidden"] valueForKey:@"longLongValue"]];
                NSIndexSet* drop = [s->_messages indexesOfObjectsPassingTest:^BOOL(NSDictionary* m, NSUInteger i, BOOL* stop) {
                    return [gone containsObject:@([m[@"id"] longLongValue])];
                }];
                if (drop.count) {
                    [s->_messages removeObjectsAtIndexes:drop];
                    reactionsChanged = YES;
                }
            }
            if (reactionsChanged && !list.count) [s->_table reloadData];
            if (list.count) {
                [t reloadData];
                const NSUInteger count = s->_messages.count;
                NSUInteger row = count;   // the first unread one, when opening
                if (opening && seen > 0)
                    row = [s->_messages indexOfObjectPassingTest:^BOOL(NSDictionary* m, NSUInteger, BOOL*) {
                        return [m[@"id"] longLongValue] > seen;
                    }];
                const bool unread = row < count;   // NSNotFound is past the end
                if (count && (opening || atEnd || s->_toEnd)) {
                    NSIndexPath* path = [NSIndexPath indexPathForRow:unread ? row : count - 1 inSection:0];
                    const UITableViewScrollPosition where = unread ? UITableViewScrollPositionTop : UITableViewScrollPositionBottom;
                    // Rows measure themselves as they appear, so the first jump
                    // lands by estimate; the second one lands exactly.
                    for (int i = 0; i < 2; i++) {
                        [t scrollToRowAtIndexPath:path atScrollPosition:where animated:NO];
                        [t layoutIfNeeded];
                    }
                }
                s->_toEnd = false;
            }
        });
    }] resume];
}

- (BOOL)textFieldShouldReturn:(UITextField*)textField
{
    [self sendTapped];
    return NO;
}

- (void)sendTapped
{
    NSString* name = [NSUserDefaults.standardUserDefaults stringForKey:kNameKey];
    if (name.length < 2) { [self askName]; return; }
    NSString* text = [_field.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!text.length) return;
    if (text.length > 200) text = [text substringToIndex:200];
    [self post:@{@"device": _device ?: @"", @"name": name, @"text": text}];
}

- (void)photoTapped
{
    if ([NSUserDefaults.standardUserDefaults stringForKey:kNameKey].length < 2) { [self askName]; return; }
    if (![UIImagePickerController isSourceTypeAvailable:UIImagePickerControllerSourceTypePhotoLibrary]) return;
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
    if (!image) return;
    NSString* name = [NSUserDefaults.standardUserDefaults stringForKey:kNameKey];
    NSString* text = [_field.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (text.length > 200) text = [text substringToIndex:200];
    _note.text = PESTr(@"กำลังส่งรูป…");
    _send.enabled = NO;
    _photo.enabled = NO;
    NSString* device = _device ?: @"";
    __weak PESChatViewController* weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSData* jpg = PESPhotoJPEG(image, 800, 250 * 1024);
        dispatch_async(dispatch_get_main_queue(), ^{
            PESChatViewController* s = weakSelf;
            if (!s) return;
            if (!jpg) { s->_send.enabled = YES; s->_photo.enabled = YES; s->_note.text = PESTr(@"รูปใหญ่เกินไป ลองรูปอื่น"); return; }
            [s post:@{@"device": device, @"name": name ?: @"", @"text": text ?: @"",
                      @"image": [jpg base64EncodedStringWithOptions:0]}];
        });
    });
}

- (void)post:(NSDictionary*)body
{
    _send.enabled = NO;
    _photo.enabled = NO;
    _attach.enabled = NO;
    NSMutableURLRequest* req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:[_server stringByAppendingString:@"/chat"]]];
    req.HTTPMethod = @"POST";
    req.timeoutInterval = (body[@"image"] || body[@"file"]) ? 40 : 8;
    [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    NSString* adminKey = [NSUserDefaults.standardUserDefaults stringForKey:kAdminKey];
    if (adminKey.length || _replyTo) {
        NSMutableDictionary* more = [body mutableCopy];
        if (adminKey.length) more[@"admin"] = adminKey;
        if (_replyTo) more[@"reply_to"] = @([_replyTo[@"id"] longLongValue]);
        body = more;
    }
    req.HTTPBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
    __weak PESChatViewController* weakSelf = self;
    [[NSURLSession.sharedSession dataTaskWithRequest:req completionHandler:^(NSData* data, NSURLResponse*, NSError* error) {
        id obj = (data && !error) ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            PESChatViewController* s = weakSelf;
            if (!s) return;
            s->_send.enabled = YES;
            s->_photo.enabled = YES;
            s->_attach.enabled = YES;
            const BOOL ok = [obj isKindOfClass:NSDictionary.class] && [obj[@"ok"] boolValue];
            if (ok) { s->_field.text = @""; [s cancelReply]; s->_toEnd = true; [s load]; return; }
            NSString* reason = [obj isKindOfClass:NSDictionary.class] ? obj[@"reason"] : nil;
            if ([reason isEqual:@"slow"]) s->_note.text = PESTr(@"ส่งถี่เกินไป รอสักครู่แล้วส่งใหม่");
            else if ([reason isEqual:@"slow_image"]) s->_note.text = PESTr(@"ส่งรูปได้ทุก 30 วินาที รอสักครู่นะครับ");
            else if ([reason isEqual:@"big"]) s->_note.text = PESTr(@"รูปใหญ่เกินไป ลองรูปอื่น");
            else if ([reason isEqual:@"big_file"]) s->_note.text = PESTr(@"ไฟล์ต้องไม่เกิน 1 MB");
            else if ([reason isEqual:@"file_type"]) s->_note.text = PESTr(@"ส่งไฟล์ชนิดนี้ไม่ได้ (ไฟล์เกม/ไฟล์บีบอัด)");
            else if ([reason isEqual:@"slow_file"]) s->_note.text = PESTr(@"ส่งไฟล์ได้นาทีละ 1 ไฟล์ รอสักครู่นะครับ");
            else if ([reason isEqual:@"banned"]) s->_note.text = PESTr(@"เครื่องนี้ถูกปิดการส่งข้อความ");
            else if ([reason isEqual:@"name_taken"]) s->_note.text = PESTr(@"ชื่อนี้เป็นของผู้พัฒนา กด \"เปลี่ยนชื่อ\" แล้วใช้ชื่ออื่นนะครับ");
            else s->_note.text = PESTr(@"ส่งไม่สำเร็จ ลองใหม่อีกครั้ง");
        });
    }] resume];
}

- (NSInteger)tableView:(UITableView*)tableView numberOfRowsInSection:(NSInteger)section { return _messages.count; }

- (UITableViewCell*)tableView:(UITableView*)tableView cellForRowAtIndexPath:(NSIndexPath*)indexPath
{
    UITableViewCell* cell = [tableView dequeueReusableCellWithIdentifier:@"m" forIndexPath:indexPath];
    NSDictionary* m = _messages[indexPath.row];
    cell.backgroundColor = _flash && [m[@"id"] longLongValue] == _flash ? [Lime() colorWithAlphaComponent:0.22] : UIColor.clearColor;
    NSString* name = [m[@"name"] isKindOfClass:NSString.class] ? m[@"name"] : @"?";
    NSString* text = [m[@"text"] isKindOfClass:NSString.class] ? m[@"text"] : @"";
    NSDateFormatter* f = [NSDateFormatter new];
    f.dateFormat = @"HH:mm";
    NSString* time = [f stringFromDate:[NSDate dateWithTimeIntervalSince1970:[m[@"at"] doubleValue] / 1000.0]];
    const BOOL dev = [m[@"dev"] isKindOfClass:NSNumber.class] && [m[@"dev"] boolValue];
    NSMutableAttributedString* s = [[NSMutableAttributedString alloc] initWithString:[NSString stringWithFormat:@"%@  ", name]
        attributes:@{NSForegroundColorAttributeName: dev ? DevRed() : Lime(), NSFontAttributeName: [UIFont systemFontOfSize:14 weight:UIFontWeightBold]}];
    if (dev)
        [s appendAttributedString:[[NSAttributedString alloc] initWithString:@" DEV " attributes:@{
            NSForegroundColorAttributeName: UIColor.whiteColor, NSBackgroundColorAttributeName: DevRed(),
            NSFontAttributeName: [UIFont systemFontOfSize:10 weight:UIFontWeightHeavy]}]];
    if (dev) [s appendAttributedString:[[NSAttributedString alloc] initWithString:@"  "]];
    [s appendAttributedString:[[NSAttributedString alloc] initWithString:[NSString stringWithFormat:@"%@\n", time]
        attributes:@{NSForegroundColorAttributeName: [UIColor colorWithWhite:1 alpha:0.4], NSFontAttributeName: [UIFont systemFontOfSize:11]}]];
    NSDictionary* body = @{NSForegroundColorAttributeName: UIColor.whiteColor, NSFontAttributeName: [UIFont systemFontOfSize:15]};
    if ([m[@"reply_to"] isKindOfClass:NSNumber.class] && [m[@"reply_to"] longLongValue] > 0) {
        NSString* rn = [m[@"reply_name"] isKindOfClass:NSString.class] ? m[@"reply_name"] : @"";
        NSString* rt = [m[@"reply_text"] isKindOfClass:NSString.class] && [m[@"reply_text"] length] ? m[@"reply_text"] : PESTr(@"(รูป/ไฟล์ หรือข้อความที่ถูกลบ)");
        if (rt.length > 50) rt = [[rt substringToIndex:50] stringByAppendingString:@"…"];
        [s appendAttributedString:[[NSAttributedString alloc] initWithString:[NSString stringWithFormat:@"↩️ %@: %@\n", rn, rt] attributes:@{
            NSForegroundColorAttributeName: [UIColor colorWithWhite:1 alpha:0.5],
            NSFontAttributeName: [UIFont italicSystemFontOfSize:12]}]];
    }
    NSNumber* imageId = [self imageIdOf:m];
    if (imageId) {
        UIImage* img = [_images objectForKey:imageId];
        if (img) {
            NSTextAttachment* a = [NSTextAttachment new];
            a.image = img;
            const CGFloat k = MIN(1.0, MIN(220.0 / MAX(1.0, img.size.width), 160.0 / MAX(1.0, img.size.height)));
            a.bounds = CGRectMake(0, 0, floor(img.size.width * k), floor(img.size.height * k));
            [s appendAttributedString:[NSAttributedString attributedStringWithAttachment:a]];
        } else {
            [s appendAttributedString:[[NSAttributedString alloc] initWithString:PESTr(@"📷 กำลังโหลดรูป…") attributes:body]];
            [self loadImage:imageId];
        }
        if (text.length) [s appendAttributedString:[[NSAttributedString alloc] initWithString:@"\n" attributes:body]];
    }
    [s appendAttributedString:[[NSAttributedString alloc] initWithString:text attributes:body]];
    if ([m[@"file"] isKindOfClass:NSNumber.class] && [m[@"file"] longLongValue] > 0) {
        NSString* fileName = [m[@"file_name"] isKindOfClass:NSString.class] ? m[@"file_name"] : PESTr(@"ไฟล์");
        const double kb = [m[@"file_size"] doubleValue] / 1024.0;
        NSString* line = [NSString stringWithFormat:PESTr(@"%@📎 %@ (%@) · แตะเพื่อเปิด"), text.length ? @"\n" : @"", fileName,
                          kb >= 1024 ? [NSString stringWithFormat:@"%.1f MB", kb / 1024.0] : [NSString stringWithFormat:@"%.0f KB", MAX(1.0, kb)]];
        [s appendAttributedString:[[NSAttributedString alloc] initWithString:line
            attributes:@{NSForegroundColorAttributeName: Lime(), NSFontAttributeName: [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold],
                         NSUnderlineStyleAttributeName: @(NSUnderlineStyleSingle)}]];
    }
    NSNumber* mid = @([m[@"id"] longLongValue]);
    NSDictionary<NSString*, NSNumber*>* counts = _reactions[mid];
    if (counts.count) {
        NSMutableString* line = [NSMutableString stringWithString:@"\n"];
        for (NSString* e in Emoji()) if (counts[e].longValue > 0) [line appendFormat:@"%@ %ld   ", e, counts[e].longValue];
        NSString* mine = _mine[mid];
        [s appendAttributedString:[[NSAttributedString alloc] initWithString:line attributes:@{
            NSForegroundColorAttributeName: mine ? Lime() : [UIColor colorWithWhite:1 alpha:0.75],
            NSFontAttributeName: [UIFont systemFontOfSize:13 weight:mine ? UIFontWeightBold : UIFontWeightRegular]}]];
    }
    cell.textLabel.attributedText = s;
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    cell.textLabel.numberOfLines = 0;
    return cell;
}

- (NSNumber*)imageIdOf:(NSDictionary*)m
{
    id v = m[@"image"];
    return ([v isKindOfClass:NSNumber.class] && [v longLongValue] > 0) ? v : nil;
}

- (void)loadImage:(NSNumber*)imageId
{
    if ([_imageLoading containsObject:imageId]) return;
    [_imageLoading addObject:imageId];
    NSURL* url = [NSURL URLWithString:[NSString stringWithFormat:@"%@/chat/img?id=%lld", _server, imageId.longLongValue]];
    __weak PESChatViewController* weakSelf = self;
    [[NSURLSession.sharedSession dataTaskWithURL:url completionHandler:^(NSData* data, NSURLResponse* resp, NSError* error) {
        UIImage* img = (data && !error && [(NSHTTPURLResponse*)resp statusCode] == 200) ? [UIImage imageWithData:data] : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            PESChatViewController* s = weakSelf;
            if (!s || !img) return;   // left in _imageLoading on failure so it isn't fetched every redraw
            [s->_images setObject:img forKey:imageId];
            [s->_imageLoading removeObject:imageId];
            for (NSIndexPath* ip in s->_table.indexPathsForVisibleRows) {
                if (ip.row < (NSInteger)s->_messages.count && [[s imageIdOf:s->_messages[ip.row]] isEqual:imageId])
                    [s->_table reloadRowsAtIndexPaths:@[ip] withRowAnimation:UITableViewRowAnimationNone];
            }
        });
    }] resume];
}

- (void)tableView:(UITableView*)tableView didSelectRowAtIndexPath:(NSIndexPath*)indexPath
{
    [tableView deselectRowAtIndexPath:indexPath animated:NO];
    NSDictionary* m = _messages[indexPath.row];
    const BOOL hasFile = [m[@"file"] isKindOfClass:NSNumber.class] && [m[@"file"] longLongValue] > 0;
    if ([m[@"reply_to"] isKindOfClass:NSNumber.class] && [m[@"reply_to"] longLongValue] > 0) {
        // An answer leads to the message it answers. One with a photo or a file of its own
        // does so from its first two lines, the name and the ↩️ quote, and opens that below them.
        const CGFloat down = _touchAt.y - CGRectGetMinY([tableView rectForRowAtIndexPath:indexPath]);
        if ((!hasFile && ![self imageIdOf:m]) || down < 48) { [self showMessage:[m[@"reply_to"] longLongValue]]; return; }
    }
    if (hasFile) {
        [self openFile:m from:[tableView cellForRowAtIndexPath:indexPath]];
        return;
    }
    NSNumber* imageId = [self imageIdOf:m];
    UIImage* img = imageId ? [_images objectForKey:imageId] : nil;
    if (!img) return;
    PESChatPhotoViewController* vc = [PESChatPhotoViewController new];
    vc.image = img;
    vc.modalPresentationStyle = UIModalPresentationOverFullScreen;
    vc.modalTransitionStyle = UIModalTransitionStyleCrossDissolve;
    [self presentViewController:vc animated:YES completion:nil];
}

// ---- dev mode -------------------------------------------------------------------
- (void)titlePressed:(UILongPressGestureRecognizer*)g
{
    if (g.state != UIGestureRecognizerStateBegan || self.presentedViewController) return;
    NSUserDefaults* ud = NSUserDefaults.standardUserDefaults;
    if ([ud stringForKey:kAdminKey].length) {
        UIAlertController* a = [UIAlertController alertControllerWithTitle:PESTr(@"โหมด dev") message:nil
                                                            preferredStyle:UIAlertControllerStyleAlert];
        [a addAction:[UIAlertAction actionWithTitle:PESTr(@"🧹 ล้างแชททั้งหมด") style:UIAlertActionStyleDestructive handler:^(UIAlertAction*) {
            UIAlertController* sure = [UIAlertController alertControllerWithTitle:PESTr(@"ล้างแชททั้งหมด?")
                message:PESTr(@"ข้อความทุกข้อความจะหายจากทุกเครื่อง") preferredStyle:UIAlertControllerStyleAlert];
            [sure addAction:[UIAlertAction actionWithTitle:PESTr(@"ล้างเลย") style:UIAlertActionStyleDestructive handler:^(UIAlertAction*) {
                [self admin:@{@"action": @"clear"} done:PESTr(@"ล้างแชทแล้ว")];
            }]];
            [sure addAction:[UIAlertAction actionWithTitle:PESTr(@"ยกเลิก") style:UIAlertActionStyleCancel handler:nil]];
            [self presentViewController:sure animated:YES completion:nil];
        }]];
        [a addAction:[UIAlertAction actionWithTitle:PESTr(@"ยกเลิกแบนทุกคน") style:UIAlertActionStyleDefault handler:^(UIAlertAction*) {
            [self admin:@{@"action": @"unban_all"} done:PESTr(@"ยกเลิกแบนทุกคนแล้ว")];
        }]];
        [a addAction:[UIAlertAction actionWithTitle:PESTr(@"ออกจากโหมด dev") style:UIAlertActionStyleDefault handler:^(UIAlertAction*) {
            [ud removeObjectForKey:kAdminKey];
            self->_note.text = PESTr(@"ออกจากโหมด dev แล้ว");
        }]];
        [a addAction:[UIAlertAction actionWithTitle:PESTr(@"ปิด") style:UIAlertActionStyleCancel handler:nil]];
        [self presentViewController:a animated:YES completion:nil];
        return;
    }
    UIAlertController* a = [UIAlertController alertControllerWithTitle:PESTr(@"โหมด dev") message:PESTr(@"ใส่รหัส ADMIN_KEY")
                                                        preferredStyle:UIAlertControllerStyleAlert];
    [a addTextFieldWithConfigurationHandler:^(UITextField* f) { f.secureTextEntry = YES; }];
    [a addAction:[UIAlertAction actionWithTitle:PESTr(@"ยกเลิก") style:UIAlertActionStyleCancel handler:nil]];
    __weak UIAlertController* weakAlert = a;
    [a addAction:[UIAlertAction actionWithTitle:PESTr(@"เข้า") style:UIAlertActionStyleDefault handler:^(UIAlertAction*) {
        NSString* key = weakAlert.textFields.firstObject.text ?: @"";
        [self admin:@{@"action": @"check", @"admin": key} done:nil];
    }]];
    [self presentViewController:a animated:YES completion:nil];
}

// Sends one dev action. "check" stores the key when the worker accepts it.
- (void)admin:(NSDictionary*)action done:(NSString*)doneText
{
    NSMutableDictionary* body = [action mutableCopy];
    if (!body[@"admin"]) body[@"admin"] = [NSUserDefaults.standardUserDefaults stringForKey:kAdminKey] ?: @"";
    NSMutableURLRequest* req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:[_server stringByAppendingString:@"/chat/admin"]]];
    req.HTTPMethod = @"POST";
    req.timeoutInterval = 10;
    [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    req.HTTPBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
    const BOOL check = [action[@"action"] isEqual:@"check"];
    __weak PESChatViewController* weakSelf = self;
    [[NSURLSession.sharedSession dataTaskWithRequest:req completionHandler:^(NSData* data, NSURLResponse* resp, NSError* error) {
        id obj = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        const BOOL ok = [obj isKindOfClass:NSDictionary.class] && [obj[@"ok"] boolValue];
        dispatch_async(dispatch_get_main_queue(), ^{
            PESChatViewController* s = weakSelf;
            if (!s) return;
            if (check) {
                if (ok) [NSUserDefaults.standardUserDefaults setObject:body[@"admin"] forKey:kAdminKey];
                s->_note.text = ok ? PESTr(@"เข้าโหมด dev แล้ว · ข้อความใหม่ของคุณจะเป็นชื่อสีแดง")
                                   : (error ? PESTr(@"เชื่อมต่อไม่ได้ ลองใหม่") : PESTr(@"รหัสไม่ถูกต้อง"));
                return;
            }
            if (!ok) { s->_note.text = error ? PESTr(@"เชื่อมต่อไม่ได้ ลองใหม่") : PESTr(@"ทำไม่สำเร็จ (รหัส dev อาจเปลี่ยน)"); return; }
            s->_note.text = doneText ?: PESTr(@"เรียบร้อย");
            [s load];
        });
    }] resume];
}

- (void)adminHideTapped:(UIButton*)b
{
    NSDictionary* m = [self messageForTag:b.tag];
    [self closeMenu];
    if (m) [self admin:@{@"action": @"hide", @"id": m[@"id"] ?: @0} done:PESTr(@"ลบข้อความแล้ว")];
}

- (void)adminBanTapped:(UIButton*)b
{
    NSDictionary* m = [self messageForTag:b.tag];
    [self closeMenu];
    if (!m) return;
    NSString* name = [m[@"name"] isKindOfClass:NSString.class] ? m[@"name"] : @"";
    UIAlertController* sure = [UIAlertController alertControllerWithTitle:[NSString stringWithFormat:PESTr(@"แบน %@?"), name]
        message:PESTr(@"เครื่องนี้จะส่งข้อความไม่ได้อีก และข้อความทั้งหมดของเขาจะหายไป") preferredStyle:UIAlertControllerStyleAlert];
    [sure addAction:[UIAlertAction actionWithTitle:PESTr(@"แบน") style:UIAlertActionStyleDestructive handler:^(UIAlertAction*) {
        [self admin:@{@"action": @"ban", @"id": m[@"id"] ?: @0} done:[NSString stringWithFormat:PESTr(@"แบน %@ แล้ว"), name]];
    }]];
    [sure addAction:[UIAlertAction actionWithTitle:PESTr(@"ยกเลิก") style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:sure animated:YES completion:nil];
}

// ---- notifications ----------------------------------------------------------------
- (void)showBell
{
    PESSymbol(_bell, PESChatNotifyOn() ? @"bell.fill" : @"bell.slash", Lime());
    PESSymbolSize(_bell, 15);
}

- (void)bellTapped
{
    const bool on = !PESChatNotifyOn();
    [NSUserDefaults.standardUserDefaults setBool:!on forKey:@"chat_notify_off"];
    [self showBell];
    _note.text = on ? PESTr(@"เปิดแจ้งเตือนแชทแล้ว") : PESTr(@"ปิดแจ้งเตือนแชทแล้ว");
    if (on) PESChatAskNotifyPermission();
}

// ---- files ----------------------------------------------------------------------
- (void)attachTapped
{
    if ([NSUserDefaults.standardUserDefaults stringForKey:kNameKey].length < 2) { [self askName]; return; }
    UIDocumentPickerViewController* picker = [[UIDocumentPickerViewController alloc]
        initWithDocumentTypes:@[ @"public.item", @"public.data", @"public.content" ] inMode:UIDocumentPickerModeImport];
    picker.delegate = self;
    picker.allowsMultipleSelection = NO;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController*)controller didPickDocumentsAtURLs:(NSArray<NSURL*>*)urls
{
    NSURL* url = urls.firstObject;
    if (!url) return;
    const BOOL scoped = [url startAccessingSecurityScopedResource];
    NSNumber* size = nil;
    [url getResourceValue:&size forKey:NSURLFileSizeKey error:nil];
    NSData* data = (size && size.unsignedLongLongValue <= kMaxFile) ? [NSData dataWithContentsOfURL:url] : nil;
    if (scoped) [url stopAccessingSecurityScopedResource];
    if (!data || data.length > kMaxFile || data.length == 0) { _note.text = PESTr(@"ไฟล์ต้องไม่เกิน 1 MB"); return; }
    NSString* name = [NSUserDefaults.standardUserDefaults stringForKey:kNameKey];
    NSString* text = [_field.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (text.length > 200) text = [text substringToIndex:200];
    _note.text = PESTr(@"กำลังส่งไฟล์…");
    [self post:@{@"device": _device ?: @"", @"name": name ?: @"", @"text": text ?: @"",
                 @"file": [data base64EncodedStringWithOptions:0], @"file_name": url.lastPathComponent ?: @"file"}];
}

- (void)documentPickerWasCancelled:(UIDocumentPickerViewController*)controller {}

// Fetches a message's file into a temporary folder under its own name and offers the share sheet
// (Save to Files, AirDrop, open in another app).
- (void)openFile:(NSDictionary*)m from:(UIView*)source
{
    NSString* name = [m[@"file_name"] isKindOfClass:NSString.class] && [m[@"file_name"] length] ? m[@"file_name"] : @"file";
    name = [name stringByReplacingOccurrencesOfString:@"/" withString:@"_"];
    NSURL* url = [NSURL URLWithString:[NSString stringWithFormat:@"%@/chat/file?id=%lld", _server, [m[@"file"] longLongValue]]];
    _note.text = PESTr(@"กำลังโหลดไฟล์…");
    __weak PESChatViewController* weakSelf = self;
    [[NSURLSession.sharedSession dataTaskWithURL:url completionHandler:^(NSData* data, NSURLResponse* resp, NSError* error) {
        NSURL* saved = nil;
        if (data && !error && [(NSHTTPURLResponse*)resp statusCode] == 200) {
            NSURL* dir = [NSFileManager.defaultManager.temporaryDirectory URLByAppendingPathComponent:NSUUID.UUID.UUIDString isDirectory:YES];
            [NSFileManager.defaultManager createDirectoryAtURL:dir withIntermediateDirectories:YES attributes:nil error:nil];
            saved = [dir URLByAppendingPathComponent:name];
            if (![data writeToURL:saved atomically:YES]) saved = nil;
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            PESChatViewController* s = weakSelf;
            if (!s) return;
            if (!saved) { s->_note.text = PESTr(@"โหลดไฟล์ไม่สำเร็จ ลองใหม่อีกครั้ง"); return; }
            s->_note.text = PESTr(@"สุภาพกันนะครับ · กดค้างที่ข้อความเพื่อรีแอ็กหรือก๊อป");
            UIActivityViewController* share = [[UIActivityViewController alloc] initWithActivityItems:@[ saved ] applicationActivities:nil];
            share.popoverPresentationController.sourceView = source ?: s.view;
            share.popoverPresentationController.sourceRect = source ? source.bounds : CGRectMake(s.view.bounds.size.width / 2, s.view.bounds.size.height / 2, 1, 1);
            [s presentViewController:share animated:YES completion:nil];
        });
    }] resume];
}

// ---- long press: emoji bar, copy --------------------------------------------------
- (void)longPressed:(UILongPressGestureRecognizer*)g
{
    if (g.state != UIGestureRecognizerStateBegan || _menu) return;
    NSIndexPath* ip = [_table indexPathForRowAtPoint:[g locationInView:_table]];
    if (!ip || ip.row >= (NSInteger)_messages.count) return;
    NSDictionary* m = _messages[ip.row];
    UIImpactFeedbackGenerator* tick = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium];
    [tick impactOccurred];

    UIButton* backdrop = [UIButton buttonWithType:UIButtonTypeCustom];
    backdrop.frame = self.view.bounds;
    backdrop.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    backdrop.backgroundColor = [UIColor colorWithWhite:0 alpha:0.25];
    [backdrop addTarget:self action:@selector(closeMenu) forControlEvents:UIControlEventTouchUpInside];

    // The emoji row, a pill like Facebook's.
    UIStackView* emojiRow = [UIStackView new];
    emojiRow.spacing = 4;
    NSString* mine = _mine[@([m[@"id"] longLongValue])];
    for (NSString* e in Emoji()) {
        UIButton* b = [UIButton buttonWithType:UIButtonTypeSystem];
        [b setTitle:e forState:UIControlStateNormal];
        b.titleLabel.font = [UIFont systemFontOfSize:30];
        b.layer.cornerRadius = 22;
        b.backgroundColor = [e isEqualToString:mine] ? [Lime() colorWithAlphaComponent:0.35] : UIColor.clearColor;
        [b.widthAnchor constraintEqualToConstant:46].active = YES;
        [b.heightAnchor constraintEqualToConstant:46].active = YES;
        b.tag = ip.row;
        [b addTarget:self action:@selector(emojiTapped:) forControlEvents:UIControlEventTouchUpInside];
        [emojiRow addArrangedSubview:b];
    }
    UIView* pill = [UIView new];
    pill.backgroundColor = [UIColor colorWithRed:0.13 green:0.16 blue:0.18 alpha:1];
    pill.layer.cornerRadius = 30;
    pill.layer.borderWidth = 1;
    pill.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.18].CGColor;
    emojiRow.translatesAutoresizingMaskIntoConstraints = NO;
    [pill addSubview:emojiRow];
    [NSLayoutConstraint activateConstraints:@[
        [emojiRow.leadingAnchor constraintEqualToAnchor:pill.leadingAnchor constant:8],
        [emojiRow.trailingAnchor constraintEqualToAnchor:pill.trailingAnchor constant:-8],
        [emojiRow.topAnchor constraintEqualToAnchor:pill.topAnchor constant:7],
        [emojiRow.bottomAnchor constraintEqualToAnchor:pill.bottomAnchor constant:-7],
    ]];

    // Copy, and save photo / open file where the message has one.
    NSMutableArray<UIButton*>* actions = [NSMutableArray array];
    [actions addObject:[self menuButton:PESTr(@"↩️ ตอบกลับ") action:@selector(replyTapped:) row:ip.row]];
    NSString* text = [m[@"text"] isKindOfClass:NSString.class] ? m[@"text"] : @"";
    if (text.length) [actions addObject:[self menuButton:PESTr(@"📋 คัดลอกข้อความ") action:@selector(copyTapped:) row:ip.row]];
    if ([self imageIdOf:m] && [_images objectForKey:[self imageIdOf:m]])
        [actions addObject:[self menuButton:PESTr(@"💾 บันทึกรูป") action:@selector(saveImageTapped:) row:ip.row]];
    if ([m[@"file"] isKindOfClass:NSNumber.class] && [m[@"file"] longLongValue] > 0)
        [actions addObject:[self menuButton:PESTr(@"📎 เปิดไฟล์") action:@selector(openFileTapped:) row:ip.row]];
    if ([NSUserDefaults.standardUserDefaults stringForKey:kAdminKey].length) {
        UIButton* del = [self menuButton:PESTr(@"🗑 ลบข้อความนี้") action:@selector(adminHideTapped:) row:ip.row];
        [del setTitleColor:DevRed() forState:UIControlStateNormal];
        [actions addObject:del];
        if (!([m[@"dev"] isKindOfClass:NSNumber.class] && [m[@"dev"] boolValue])) {
            UIButton* ban = [self menuButton:PESTr(@"⛔ แบนคนนี้ + ลบข้อความทั้งหมดของเขา") action:@selector(adminBanTapped:) row:ip.row];
            [ban setTitleColor:DevRed() forState:UIControlStateNormal];
            [actions addObject:ban];
        }
    }
    UIStackView* menu = [[UIStackView alloc] initWithArrangedSubviews:[@[ pill ] arrayByAddingObjectsFromArray:actions]];
    menu.axis = UILayoutConstraintAxisVertical;
    menu.alignment = UIStackViewAlignmentCenter;
    menu.spacing = 8;
    const CGSize size = [menu systemLayoutSizeFittingSize:UILayoutFittingCompressedSize];
    const CGRect cell = [_table convertRect:[_table rectForRowAtIndexPath:ip] toView:self.view];
    CGFloat y = CGRectGetMinY(cell) - size.height - 6;
    if (y < self.view.safeAreaInsets.top + 6) y = CGRectGetMaxY(cell) + 6;
    y = MIN(y, self.view.bounds.size.height - size.height - 10);
    menu.frame = CGRectMake((self.view.bounds.size.width - size.width) / 2, y, size.width, size.height);
    [backdrop addSubview:menu];
    menu.transform = CGAffineTransformMakeScale(0.6, 0.6);
    menu.alpha = 0;
    [self.view addSubview:backdrop];
    _menu = backdrop;
    [UIView animateWithDuration:0.22 delay:0 usingSpringWithDamping:0.7 initialSpringVelocity:0.5 options:0
                     animations:^{ menu.transform = CGAffineTransformIdentity; menu.alpha = 1; } completion:nil];
}

- (UIButton*)menuButton:(NSString*)title action:(SEL)action row:(NSInteger)row
{
    UIButton* b = [UIButton buttonWithType:UIButtonTypeSystem];
    [b setTitle:title forState:UIControlStateNormal];
    [b setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    b.backgroundColor = [UIColor colorWithRed:0.13 green:0.16 blue:0.18 alpha:1];
    b.layer.cornerRadius = 18;
    b.contentEdgeInsets = UIEdgeInsetsMake(9, 18, 9, 18);
    b.tag = row;
    [b addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return b;
}

- (void)closeMenu
{
    UIView* menu = _menu;
    _menu = nil;
    [UIView animateWithDuration:0.15 animations:^{ menu.alpha = 0; } completion:^(BOOL finished) { [menu removeFromSuperview]; }];
}

- (NSDictionary*)messageForTag:(NSInteger)row
{
    return (row >= 0 && row < (NSInteger)_messages.count) ? _messages[row] : nil;
}

- (void)replyTapped:(UIButton*)b
{
    NSDictionary* m = [self messageForTag:b.tag];
    [self closeMenu];
    if (!m) return;
    _replyTo = m;
    NSString* name = [m[@"name"] isKindOfClass:NSString.class] ? m[@"name"] : @"";
    NSString* text = [m[@"text"] isKindOfClass:NSString.class] && [m[@"text"] length] ? m[@"text"] : @"📷/📎";
    [_replyBar setTitle:[NSString stringWithFormat:PESTr(@"↩️ ตอบกลับ %@: %@"), name, text] forState:UIControlStateNormal];
    _replyBar.hidden = NO;
    [_field becomeFirstResponder];
}

// The bar shows whom the answer goes to: its ✕ end drops the answer, the rest shows that message.
- (void)replyBarTapped:(UIButton*)bar event:(UIEvent*)event
{
    UITouch* touch = [event touchesForView:bar].anyObject;
    if (!_replyTo || !touch || [touch locationInView:bar].x > bar.bounds.size.width - 56) { [self cancelReply]; return; }
    [self showMessage:[_replyTo[@"id"] longLongValue]];
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer*)g shouldReceiveTouch:(UITouch*)touch
{
    _touchAt = [touch locationInView:_table];
    return YES;
}

// ---- to the message an answer is about ---------------------------------------------
- (void)showMessage:(long long)wanted
{
    if ([self scrollToMessage:wanted] || _jumping) return;
    // Older than what is loaded: everything from it on is fetched, a hundred at a time.
    _jumping = true;
    _note.text = PESTr(@"กำลังหาข้อความนั้น…");
    [self fetchFrom:wanted after:wanted - 1 found:[NSMutableArray array] pages:0];
}

- (void)fetchFrom:(long long)wanted after:(long long)after found:(NSMutableArray<NSDictionary*>*)found pages:(int)pages
{
    constexpr int kMostPages = 20;
    NSMutableURLRequest* req = [NSMutableURLRequest requestWithURL:
        [NSURL URLWithString:[NSString stringWithFormat:@"%@/chat?after=%lld", _server, after]]];
    req.timeoutInterval = 8;
    __weak PESChatViewController* weakSelf = self;
    [[NSURLSession.sharedSession dataTaskWithRequest:req completionHandler:^(NSData* data, NSURLResponse*, NSError* error) {
        id obj = (data && !error) ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            PESChatViewController* s = weakSelf;
            if (!s) return;
            NSArray* list = [obj isKindOfClass:NSDictionary.class] ? obj[@"messages"] : nil;
            const long long first = s->_messages.count ? [s->_messages.firstObject[@"id"] longLongValue] : 0;
            if (![list isKindOfClass:NSArray.class] || !first) {
                s->_jumping = false;
                s->_note.text = PESTr(@"เชื่อมต่อไม่ได้ ลองใหม่");
                return;
            }
            long long last = after;
            for (NSDictionary* m in list) {
                if (![m isKindOfClass:NSDictionary.class]) continue;
                last = [m[@"id"] longLongValue];
                if (last < first) [found addObject:m];
            }
            // A deleted one is not in the answer; there is nothing to go to then.
            const BOOL there = found.count && [found.firstObject[@"id"] longLongValue] == wanted;
            if (!there || (last < first && last > after && pages + 1 >= kMostPages)) {
                s->_jumping = false;
                s->_note.text = there ? PESTr(@"ข้อความนั้นเก่าเกินไป") : PESTr(@"ข้อความนั้นถูกลบไปแล้ว");
                return;
            }
            if (last < first && last > after) {
                [s fetchFrom:wanted after:last found:found pages:pages + 1];
                return;
            }
            s->_jumping = false;
            [s->_messages insertObjects:found atIndexes:[NSIndexSet indexSetWithIndexesInRange:NSMakeRange(0, found.count)]];
            s->_keep = MAX(s->_keep, s->_messages.count + 200);
            [s->_table reloadData];
            [s scrollToMessage:wanted];
            s->_note.text = PESTr(@"สุภาพกันนะครับ · กดค้างที่ข้อความเพื่อรีแอ็กหรือก๊อป");
        });
    }] resume];
}

- (NSInteger)rowOfMessage:(long long)wanted
{
    for (NSUInteger i = 0; i < _messages.count; i++)
        if ([_messages[i][@"id"] longLongValue] == wanted) return (NSInteger)i;
    return -1;
}

// Puts a loaded message in the middle of the list and lights it up for a moment.
- (BOOL)scrollToMessage:(long long)wanted
{
    const NSInteger row = [self rowOfMessage:wanted];
    if (row < 0) return NO;
    NSIndexPath* path = [NSIndexPath indexPathForRow:row inSection:0];
    _flash = wanted;
    // Rows measure themselves as they appear: the second jump lands exactly.
    for (int i = 0; i < 2; i++) {
        [_table scrollToRowAtIndexPath:path atScrollPosition:UITableViewScrollPositionMiddle animated:NO];
        [_table layoutIfNeeded];
    }
    [_table cellForRowAtIndexPath:path].backgroundColor = [Lime() colorWithAlphaComponent:0.22];
    __weak PESChatViewController* weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, int64_t(1.4 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        PESChatViewController* s = weakSelf;
        if (!s || s->_flash != wanted) return;
        s->_flash = 0;
        const NSInteger now = [s rowOfMessage:wanted];
        UITableViewCell* cell = now < 0 ? nil : [s->_table cellForRowAtIndexPath:[NSIndexPath indexPathForRow:now inSection:0]];
        [UIView animateWithDuration:0.4 animations:^{ cell.backgroundColor = UIColor.clearColor; }];
    });
    return YES;
}

- (void)cancelReply
{
    _replyTo = nil;
    _replyBar.hidden = YES;
}

- (void)copyTapped:(UIButton*)b
{
    NSDictionary* m = [self messageForTag:b.tag];
    if ([m[@"text"] isKindOfClass:NSString.class]) UIPasteboard.generalPasteboard.string = m[@"text"];
    [self closeMenu];
    _note.text = PESTr(@"คัดลอกข้อความแล้ว");
}

- (void)saveImageTapped:(UIButton*)b
{
    NSDictionary* m = [self messageForTag:b.tag];
    UIImage* img = m ? [_images objectForKey:[self imageIdOf:m] ?: @0] : nil;
    [self closeMenu];
    if (!img) return;
    UIActivityViewController* share = [[UIActivityViewController alloc] initWithActivityItems:@[ img ] applicationActivities:nil];
    share.popoverPresentationController.sourceView = self.view;
    share.popoverPresentationController.sourceRect = CGRectMake(self.view.bounds.size.width / 2, self.view.bounds.size.height / 2, 1, 1);
    [self presentViewController:share animated:YES completion:nil];
}

- (void)openFileTapped:(UIButton*)b
{
    NSDictionary* m = [self messageForTag:b.tag];
    [self closeMenu];
    if (m) [self openFile:m from:nil];
}

- (void)emojiTapped:(UIButton*)b
{
    NSDictionary* m = [self messageForTag:b.tag];
    NSString* emoji = [b titleForState:UIControlStateNormal];
    [self closeMenu];
    if (!m || !emoji.length || _device.length == 0) return;
    // Shown at once; the next poll brings everyone's counts.
    NSNumber* mid = @([m[@"id"] longLongValue]);
    NSMutableDictionary* mine = [_mine mutableCopy] ?: [NSMutableDictionary dictionary];
    NSMutableDictionary* all = [_reactions mutableCopy] ?: [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString*, NSNumber*>* counts = [all[mid] mutableCopy] ?: [NSMutableDictionary dictionary];
    NSString* had = mine[mid];
    if (had) counts[had] = @(MAX(0L, counts[had].longValue - 1));
    if ([had isEqualToString:emoji]) [mine removeObjectForKey:mid];
    else { mine[mid] = emoji; counts[emoji] = @(counts[emoji].longValue + 1); }
    all[mid] = counts;
    _mine = mine;
    _reactions = all;
    [_table reloadRowsAtIndexPaths:@[[NSIndexPath indexPathForRow:b.tag inSection:0]] withRowAnimation:UITableViewRowAnimationNone];
    NSMutableURLRequest* req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:[_server stringByAppendingString:@"/chat/react"]]];
    req.HTTPMethod = @"POST";
    req.timeoutInterval = 8;
    [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    req.HTTPBody = [NSJSONSerialization dataWithJSONObject:@{@"device": _device, @"id": mid, @"emoji": emoji} options:0 error:nil];
    [[NSURLSession.sharedSession dataTaskWithRequest:req completionHandler:^(NSData* d, NSURLResponse* r, NSError* e) {}] resume];
}

- (void)dealloc
{
    [NSNotificationCenter.defaultCenter removeObserver:self];
}
@end

// ---- notifications (see chat.h) -----------------------------------------------------
bool PESChatNotifyOn()
{
    return ![NSUserDefaults.standardUserDefaults boolForKey:@"chat_notify_off"];
}

void PESChatAskNotifyPermission()
{
    [UNUserNotificationCenter.currentNotificationCenter
        requestAuthorizationWithOptions:(UNAuthorizationOptionAlert | UNAuthorizationOptionSound | UNAuthorizationOptionBadge)
                      completionHandler:^(BOOL granted, NSError* error) { (void)granted; (void)error; }];
}

NSArray<NSDictionary*>* PESChatTakeUnnotified(NSArray* list)
{
    NSUserDefaults* ud = NSUserDefaults.standardUserDefaults;
    // Messages already read in the chat window never notify.
    const long long done = (long long)MAX([ud doubleForKey:@"chat_notified"], [ud doubleForKey:@"chat_last_seen"]);
    NSString* me = [ud stringForKey:@"chat_name"];
    NSMutableArray* out = [NSMutableArray array];
    long long newest = done;
    for (NSDictionary* m in [list isKindOfClass:NSArray.class] ? list : @[]) {
        if (![m isKindOfClass:NSDictionary.class]) continue;
        const long long mid = [m[@"id"] longLongValue];
        if (mid <= done) continue;
        newest = MAX(newest, mid);
        if (me.length && [m[@"name"] isEqual:me]) continue;
        [out addObject:m];
    }
    if (newest > done) [ud setDouble:(double)newest forKey:@"chat_notified"];
    // The first look on this phone only sets the starting point.
    return done > 0 ? out : @[];
}

static NSString* ChatPreview(NSDictionary* m)
{
    NSString* text = [m[@"text"] isKindOfClass:NSString.class] ? m[@"text"] : @"";
    if (text.length) return text;
    if ([m[@"image"] isKindOfClass:NSNumber.class]) return PESTr(@"📷 ส่งรูป");
    if ([m[@"file"] isKindOfClass:NSNumber.class])
        return [NSString stringWithFormat:@"📎 %@", [m[@"file_name"] isKindOfClass:NSString.class] ? m[@"file_name"] : PESTr(@"ไฟล์")];
    return PESTr(@"ข้อความใหม่");
}

void PESChatBackgroundCheck(void (^done)(BOOL newData))
{
    NSUserDefaults* ud = NSUserDefaults.standardUserDefaults;
    NSString* server = [ud stringForKey:@"stats_url"];
    const long long after = (long long)MAX([ud doubleForKey:@"chat_notified"], [ud doubleForKey:@"chat_last_seen"]);
    if (!PESChatNotifyOn() || !server.length) { done(NO); return; }
    NSURL* url = [NSURL URLWithString:[NSString stringWithFormat:@"%@/chat?after=%lld", server, after]];
    NSURLSessionConfiguration* cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    cfg.timeoutIntervalForRequest = 15;
    [[[NSURLSession sessionWithConfiguration:cfg] dataTaskWithURL:url
        completionHandler:^(NSData* data, NSURLResponse* resp, NSError* error) {
        id obj = (data && !error) ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            NSArray* list = [obj isKindOfClass:NSDictionary.class] ? obj[@"messages"] : nil;
            NSArray<NSDictionary*>* fresh = PESChatTakeUnnotified(list);
            // A few one by one; more than that as one summary.
            NSArray<NSDictionary*>* shown = fresh.count > 3 ? @[ fresh.lastObject ] : fresh;
            for (NSDictionary* m in shown) {
                UNMutableNotificationContent* c = [UNMutableNotificationContent new];
                NSString* name = [m[@"name"] isKindOfClass:NSString.class] ? m[@"name"] : PESTr(@"แชท");
                c.title = fresh.count > 3 ? [NSString stringWithFormat:PESTr(@"💬 แชท PES 2018 · %lu ข้อความใหม่"), (unsigned long)fresh.count]
                                          : [NSString stringWithFormat:@"💬 %@", name];
                c.body = fresh.count > 3 ? [NSString stringWithFormat:@"%@: %@", name, ChatPreview(m)] : ChatPreview(m);
                c.sound = UNNotificationSound.defaultSound;
                c.threadIdentifier = @"pes2018-chat";
                NSString* ident = [NSString stringWithFormat:@"pes2018-chat-%@", m[@"id"]];
                [UNUserNotificationCenter.currentNotificationCenter
                    addNotificationRequest:[UNNotificationRequest requestWithIdentifier:ident content:c trigger:nil]
                     withCompletionHandler:nil];
            }
            done(fresh.count > 0);
        });
    }] resume];
}
