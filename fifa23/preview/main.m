// Shows the launcher or the touch buttons in a simulator, with stand-ins for the parts of the host they call.
#import <UIKit/UIKit.h>
#import <GameController/GameController.h>
#include "front.h"
bool dm_show_launcher(void *view_controller, void (*done)(void));
UIView *dm_gamepad_view(CGRect frame);
void dm_input_set(uint64_t b, int32_t lx, int32_t ly, int32_t rx, int32_t ry) {}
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
        self.view.backgroundColor = [UIColor colorWithRed:0.18 green:0.45 blue:0.22 alpha:1];
        UIView *pad = dm_gamepad_view(self.view.bounds); [self.view addSubview:pad];
        NSLog(@"controllers: %lu, view: %@", (unsigned long)GCController.controllers.count, NSStringFromCGRect(pad.bounds));
        // The simulator may report a controller, which hides the touch buttons
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            for (CALayer *l in pad.layer.sublayers) { NSLog(@"layer hidden: %d, controllers: %lu", l.hidden, (unsigned long)GCController.controllers.count); l.hidden = NO; }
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
