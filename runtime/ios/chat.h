#pragma once
// The launcher's chat room: players type to each other through the stats
// worker (tools/stats-worker, GET/POST /chat). Opened from the floating 💬.
#import <UIKit/UIKit.h>

@interface PESChatViewController : UIViewController <UITableViewDataSource, UITableViewDelegate, UITextFieldDelegate,
                                                 UIImagePickerControllerDelegate, UINavigationControllerDelegate,
                                                 UIDocumentPickerDelegate, UIGestureRecognizerDelegate>
// The worker's address without a trailing slash, and this device's id (32 hex).
- (instancetype)initWithServer:(NSString*)server device:(NSString*)device;
// Opened during a match: a panel on the right that leaves the picture in view.
@property(nonatomic) BOOL overGame;
@end

// Chat notifications. Sideloaded apps can't get real push (that needs a paid
// Apple account and the same signature on every phone), so:
//  - in a match the app keeps checking and shows a banner on top of the game;
//  - in the background iOS wakes the app now and then (background fetch, iOS
//    picks when) and new messages become local notifications.
// Turned off with the 🔔 in the chat window (NSUserDefaults chat_notify_off).
bool PESChatNotifyOn();
void PESChatAskNotifyPermission();
// Fetches messages newer than the last one notified (chat_notified) from
// NSUserDefaults stats_url and posts them as local notifications.
void PESChatBackgroundCheck(void (^done)(BOOL newData));
// Messages newer than chat_notified, not the player's own; marks them notified.
NSArray<NSDictionary*>* PESChatTakeUnnotified(NSArray* list);

// Fits a photo into maxSide pixels and compresses it to a JPEG under maxBytes (nil when it cannot).
NSData* PESPhotoJPEG(UIImage* image, CGFloat maxSide, NSUInteger maxBytes);
