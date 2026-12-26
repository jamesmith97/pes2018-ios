#pragma once
// "สนับสนุนผมได้ที่นี่ครับ": shows the owner's PromptPay QR. The picture is not in
// the app: its address is "donate_qr_url" in store/updates.json, so the owner can
// change or remove it without a new build. The last copy is kept in Caches.
#import <UIKit/UIKit.h>

@interface PESDonateViewController : UIViewController
// abroad: the owner's page for people without a Thai bank ("donate_url" in the same
// file), opened in the browser; nil leaves its button out.
- (instancetype)initWithURL:(NSURL*)url abroad:(NSURL*)abroad;
@end
