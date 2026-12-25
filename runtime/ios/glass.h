// The launcher's look: Liquid Glass on iOS 26 and later, dark blurred glass before
// that, champagne gold accents, and SF Symbols in the place of emoji.
//
// Live glass costs GPU time, so it belongs to the launcher and its cards only:
// whatever floats over the running game keeps a plain, see-through colour.
#pragma once
#import <UIKit/UIKit.h>

UIColor* PESAccent(void);   // champagne gold: icons, links, chosen things
UIColor* PESGood(void);     // mint: found, ready, valid
UIColor* PESInk(void);      // the text on gold

// Puts glass behind everything in the view and lets go of its own fill, border and
// shadow. It follows the view's size and layer.cornerRadius. A tint colours the
// glass and gives it a soft glow. Calling it again changes the tint.
void PESGlass(UIView* view, UIColor* tint);
// The same for a card with text on it: darker, so the words stay easy to read.
void PESGlassCard(UIView* view);
// A page's background: the picture out of focus under a dark veil.
void PESGlassPage(UIView* page, UIImage* picture);
// The dark edge on the left that the title and the menu stand on.
UIView* PESShade(void);

// The name of a button without the emoji it starts with ("🔑  กุญแจ" -> "กุญแจ").
NSString* PESPlain(NSString* title);
// A symbol before the button's title, or alone when the title is empty.
void PESSymbol(UIButton* button, NSString* name, UIColor* colour);
void PESSymbolSize(UIButton* button, CGFloat points);

// The game-status card's lines: a symbol, a name, and the value at the right end,
// with a hairline between them. Each row is @[symbol, name, value, value colour].
@interface PESStatusList : UIView
- (void)show:(NSArray<NSArray*>*)rows scale:(CGFloat)scale;
@end
