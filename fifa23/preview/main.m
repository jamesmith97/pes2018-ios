// Shows the launcher or the touch buttons in a simulator, with stand-ins for the parts of the host they call.
#import <UIKit/UIKit.h>
#import <GameController/GameController.h>
#include "front.h"
bool dm_show_launcher(void *view_controller, void (*done)(void));
UIView *dm_gamepad_view(CGRect frame);
static uint64_t g_buttons; static int32_t g_lx;
void dm_input_set(uint64_t b, int32_t lx, int32_t ly, int32_t rx, int32_t ry) { g_buttons = b; g_lx = lx; }
void dm_touch_set(const dm_touch *t, int n) {}
void dm_haptics_apple_controller(int player, GCController *controller) {}
// The container reader: the preview has no game files, so none of these is reached
int nxrom_probe_container(void) { return -1; }
int nxrom_keys_usable(void) { return -1; }
int nxrom_verify(void) { return -1; }
int nxrom_content_meta(void) { return -1; }
int nxrom_open_aoc(void) { return -1; }
int nxrom_validate_aoc(void) { return -1; }
void nxrom_close(void) {}
uint64_t nxrom_title(void) { return 0; }
static void done(void) {}
// Plays with the key editor the way fingers would, and logs whether the keys answer where they were put
@interface UIView (Pad)
- (CGPoint)posOf:(int)item;
- (CGFloat)radiusOf:(int)item;
- (void)barDone;
- (void)barHide;
@end
@interface Finger : UITouch
@property CGPoint at;
@end
@implementation Finger
- (CGPoint)locationInView:(UIView *)v { return self.at; }
- (UIView *)view { return nil; }
@end
static Finger *down(UIView *pad, CGPoint p) { Finger *f = [Finger new]; f.at = p; [pad touchesBegan:[NSSet setWithObject:f] withEvent:nil]; return f; }
static void move(UIView *pad, Finger *f, CGPoint p) { f.at = p; [pad touchesMoved:[NSSet setWithObject:f] withEvent:nil]; [pad layoutIfNeeded]; }
static void up(UIView *pad, Finger *f) { [pad touchesEnded:[NSSet setWithObject:f] withEvent:nil]; [pad layoutIfNeeded]; }
static uint64_t press(UIView *pad, CGPoint p) { Finger *f = down(pad, p); uint64_t b = g_buttons; up(pad, f); return b; }
static void expect(BOOL ok, NSString *what) { NSLog(@"%@: %@", ok ? @"PASS" : @"FAIL", what); }
enum { A = 0, B, X, Y, L = 6, STICK = 16, EDIT = 18 };
static void drag(UIView *pad, int item, CGFloat dx, CGFloat dy) {
    CGPoint p = [pad posOf:item]; Finger *f = down(pad, p); move(pad, f, CGPointMake(p.x + dx, p.y + dy)); up(pad, f);
}
static void testEditor(UIView *pad) {
    CGPoint a = [pad posOf:A], y = [pad posOf:Y], l = [pad posOf:L], stick = [pad posOf:STICK];
    expect(press(pad, a) == 1 << A && press(pad, l) == 1 << L, @"A and L answer where they came");
    CGPoint between = CGPointMake((a.x + [pad posOf:B].x) / 2, (a.y + [pad posOf:B].y) / 2);
    expect(press(pad, between) == (1 << A | 1 << B), @"between A and B presses both");
    press(pad, [pad posOf:EDIT]);
    expect(press(pad, [pad posOf:B]) == 0, @"while editing, the game is sent nothing");
    drag(pad, A, -260, -20); drag(pad, L, 90, 40); drag(pad, STICK, 60, -20);
    Finger *one = down(pad, [pad posOf:B]), *two = down(pad, CGPointMake(one.at.x, one.at.y - 60));
    CGFloat before = [pad radiusOf:B]; move(pad, two, CGPointMake(one.at.x, one.at.y - 84)); up(pad, two); up(pad, one);
    expect(fabs([pad radiusOf:B] / before - 1.4) < 0.01, @"two fingers size B");
    press(pad, [pad posOf:Y]); press(pad, [pad posOf:Y]);   // a double tap hides it
    if (getenv("PREVIEW_STAY")) { down(pad, [pad posOf:A]); return; }
    [pad barDone]; [pad layoutIfNeeded];
    expect(press(pad, a) == 0 && press(pad, [pad posOf:A]) == 1 << A, @"A answers only where it was put");
    expect(press(pad, [pad posOf:L]) == 1 << L, @"L answers where it was put");
    expect(press(pad, y) == 0, @"hidden Y does not answer");
    CGPoint s = [pad posOf:STICK]; Finger *f = down(pad, s); move(pad, f, CGPointMake(s.x + 70, s.y));
    expect(fabs(s.x - stick.x - 60) < 1 && g_lx > 20000, @"the stick works where it was put"); up(pad, f);
    UIView *again = dm_gamepad_view(pad.bounds); [pad.superview insertSubview:again atIndex:0]; [again layoutIfNeeded];
    expect(hypot([again posOf:A].x - [pad posOf:A].x, [again posOf:A].y - [pad posOf:A].y) < 1, @"the arrangement is kept"); [again removeFromSuperview];
}
@interface Root : UIViewController
@end
@implementation Root { BOOL _shown; }
- (UIInterfaceOrientationMask)supportedInterfaceOrientations { return UIInterfaceOrientationMaskLandscape; }
- (BOOL)prefersStatusBarHidden { return YES; }
- (void)viewDidAppear:(BOOL)a {
    [super viewDidAppear:a];
    if (_shown) return;
    _shown = YES;
    if (getenv("PREVIEW_PAD")) {
        [NSUserDefaults.standardUserDefaults removeObjectForKey:@"DmPadPlaces"];
        self.view.backgroundColor = [UIColor colorWithRed:0.18 green:0.45 blue:0.22 alpha:1];
        UIView *pad = dm_gamepad_view(self.view.bounds); [self.view addSubview:pad];
        NSLog(@"controllers: %lu, view: %@", (unsigned long)GCController.controllers.count, NSStringFromCGRect(pad.bounds));
        // The simulator may report a controller, which hides the touch buttons
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            [pad layoutIfNeeded];
            for (CALayer *l in pad.layer.sublayers) { NSLog(@"layer hidden: %d, controllers: %lu", l.hidden, (unsigned long)GCController.controllers.count); l.hidden = NO; }
            if (getenv("PREVIEW_EDIT")) { @try { [pad setValue:@NO forKey:@"padOff"]; testEditor(pad); } @catch (NSException *e) { NSLog(@"FAIL: %@", e); } }
        });
    } else if (!dm_show_launcher((__bridge void *)self, done)) NSLog(@"no launcher");
}
@end
@interface Delegate : UIResponder <UIApplicationDelegate>
@property (strong, nonatomic) UIWindow *window;
@end
@implementation Delegate
- (BOOL)application:(UIApplication *)app didFinishLaunchingWithOptions:(NSDictionary *)o {
    self.window = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    self.window.rootViewController = [Root new]; [self.window makeKeyAndVisible]; return YES;
}
@end
int main(int argc, char **argv) {
    if (!getenv("PREVIEW_MISSING")) {   // an app that holds its game files
        NSString *t = NSTemporaryDirectory(), *msl = [t stringByAppendingPathComponent:@"msl"];
        [NSFileManager.defaultManager createDirectoryAtPath:msl withIntermediateDirectories:YES attributes:nil error:nil];
        [NSData.data writeToFile:[msl stringByAppendingPathComponent:@"a.metallib"] atomically:YES];
        setenv("DM_ROMFS", t.fileSystemRepresentation, 1); setenv("DM_MSL_DIR", msl.fileSystemRepresentation, 1);
    } else setenv("DM_RESOURCE_BACKEND", "nsp", 1);
    @autoreleasepool { return UIApplicationMain(argc, argv, nil, @"Delegate"); }
}
