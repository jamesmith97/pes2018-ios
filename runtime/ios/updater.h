// Fetches a new IPA inside the app and hands it to whatever the player signs with
// (ESign, Feather, AltStore, Files, ...) through the share sheet. iOS does not let an
// app replace its own signed code, so signing and installing stay with that app.
#pragma once
#import <UIKit/UIKit.h>

@interface PESUpdater : NSObject
// Asks how to update: download here (only when `ipa` is an https link straight to the
// file), open `page` in the browser, or copy the link. `sha256` (hex) may be empty.
+ (void)offerBuild:(NSInteger)build page:(NSURL*)page ipa:(NSURL*)ipa sha256:(NSString*)sha256
              from:(UIViewController*)host;
// Deletes a downloaded IPA once this app is up to date.
+ (void)removeDownloads;
@end
