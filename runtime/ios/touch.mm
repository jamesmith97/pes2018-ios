// The on-screen controls for playing without a pad.
//
// Like the Android overlay, this sends an absolute pad state (SetTouchPad),
// recomputed every display frame, so a lost event cannot leave a button held.
// Each finger belongs to the control it first touched until it lifts.
//
// The look follows the pziOS touch patch: dark round buttons with a white rim,
// red while held, and radial buttons whose options open as pills around them.
//
// The classic Xbox full-pad layout is the default; no gesture-layout toggle is shown.
//
// Optional gesture layout, for two thumbs, laid out like FIFA Mobile's:
//   left half       a floating stick; pushed past its rim it also holds RB
//                   (sprint)
//   PASS, THROUGH,  radial buttons. Press and hold for power; a swipe up,
//   SHOOT           down, left or right as the thumb lands picks the option
//                   (no diagonals), and the options open as pills on those
//                   four sides, the chosen one in red. Each names what it
//                   does with the ball (white) and without it (blue): the
//                   buttons are the pad's own, and the game reads them by the
//                   situation.
//                     PASS     tap     A           pass / press
//                              up      B           lofted pass, cross / slide tackle
//                              right   B, B        low lofted pass, low cross
//                              left    B, B, B     ground cross
//                              down    LB + A      one-two (pass and go)
//                     THROUGH  tap     Y           through ball / keeper out
//                              up      LB + Y      lofted through ball
//                     SHOOT    tap     X           shot / teammates press
//                              down    RT + X      controlled (placed) shot
//                              up      LB + X      chip
//                              left    X, A        fake shot
//                              right   X, X        low shot (second X on release)
//                   A double tap of PASS is two As (a lunge when defending).
//   skill area      the upper right is a swipe area, not a stick: the swipe's
//                   direction is held on the right stick while the finger
//                   moves. A double tap there and swipe holds LB too (a
//                   teammate's run).
//   SWITCH (LB), CANCEL (RB+RT), TACTICS (shows the d-pad), BACK, START, PAD,
//   EDIT
//
// FULL PAD: the classic Xbox layout, for the menus.
//
// EDIT: drag a button to move it, pinch with a second finger to resize the
// one last touched; RESET puts them all back. Kept in NSUserDefaults
// ("touch_layout": label -> x, y as fractions of the screen, and a size).
//
// LAYOUTS 1 2 3: three small buttons switch between three saved layouts,
// each with its own placements and its own pad mode (full pad or gestures).
// Layout 1 is "touch_layout", so what players had before stays as layout 1;
// 2 and 3 are "touch_layout_2" and "_3", and start as a copy of the layout
// in use when first picked. The three buttons stay where the player put them
// in every layout.
//
// Every gesture is decided within the gesture window (Settings, 50 ms by
// default) or as soon as the thumb moves the swipe distance (Settings: a
// share of the button's radius), and modifiers go down a
// couple of frames before the face button, as a player's fingers would. The
// buttons follow the game's Button Configuration (Roles: Type 1, Type 2 or custom).
// Manual passing (Settings) adds LT. The view hides itself while a game
// controller is connected (app.mm).
#if defined(PES17_ANDROID) && defined(PES17_IOS)
#import "touch.h"
#import <QuartzCore/QuartzCore.h>
#include "finder.h"
#include "l10n.h"
#include "../android/android.h"
#include "../log.h"

#include <algorithm>
#include <cmath>
#include <cstring>
#include <map>
#include <string>
#include <vector>

namespace
{
    using Pad = android::input::Pad;
    namespace bits = android::input;

    constexpr uint16_t kLB = bits::kLeftShoulder;

    // Timing, in seconds. The gesture window itself is a setting.
    constexpr double kLead = 0.035;     // modifiers go down this long before the face button
    constexpr double kTap = 0.06;       // a synthetic tap
    constexpr double kGap = 0.05;       // between synthetic taps
    constexpr double kMinHold = 0.09;   // the shortest press the game is sure to see (and some power)

    double Now() { return CACurrentMediaTime(); }

    // The pziOS look.
    CGColorRef Idle() { return [UIColor colorWithWhite:0.1 alpha:0.45].CGColor; }
    CGColorRef Held() { return [UIColor colorWithRed:0.9 green:0.3 blue:0.2 alpha:0.75].CGColor; }
    CGColorRef Rim() { return [UIColor colorWithWhite:1.0 alpha:0.6].CGColor; }
    CGColorRef Picked() { return [UIColor colorWithRed:1.0 green:0.85 blue:0.3 alpha:1.0].CGColor; }

    // Distinct Xbox face-button colours, matching the requested controller look.
    CGColorRef ControlRim(const char* label)
    {
        if (!label) return Rim();
        if (std::strcmp(label, "A") == 0) return [UIColor colorWithRed:0.28 green:0.88 blue:0.55 alpha:0.95].CGColor;
        if (std::strcmp(label, "B") == 0) return [UIColor colorWithRed:0.95 green:0.38 blue:0.38 alpha:0.95].CGColor;
        if (std::strcmp(label, "X") == 0) return [UIColor colorWithRed:0.35 green:0.65 blue:1.0 alpha:0.95].CGColor;
        if (std::strcmp(label, "Y") == 0) return [UIColor colorWithRed:1.0 green:0.82 blue:0.28 alpha:0.95].CGColor;
        if (std::strcmp(label, "LB") == 0 || std::strcmp(label, "LT") == 0)
            return [UIColor colorWithRed:0.35 green:0.78 blue:1.0 alpha:0.9].CGColor;
        if (std::strcmp(label, "RB") == 0 || std::strcmp(label, "RT") == 0)
            return [UIColor colorWithRed:0.3 green:0.85 blue:0.58 alpha:0.9].CGColor;
        return Rim();
    }

    struct Press
    {
        uint16_t buttons = 0;
        bool lt = false, rt = false;
        void Add(const Press& o) { buttons |= o.buttons; lt |= o.lt; rt |= o.rt; }
    };

    // Which pad button each game action is on: the game's Button Configuration
    // (Personal Data / Settings), mirrored by Settings > Button type here.
    //   Type 1 (PES):  A pass, X shoot, B lofted, Y through; RB sprint, RT
    //                  special controls, LB modifier (one-two, chip, lofted
    //                  through, teammate run), LT manual
    //   Type 2 (FIFA): A pass, B shoot, X lofted, Y through; RT sprint, RB
    //                  special controls, LB modifier, LT manual (from guides,
    //                  not checked on the game's screen)
    //   Custom:        any of them (Settings > Button type > Custom buttons)
    struct Roles
    {
        uint16_t pass = bits::kA, shoot = bits::kX, lob = bits::kB, through = bits::kY;
        Press sprint, special, modifier, manual;
    };
    Roles g_roles;

    uint16_t FaceOf(NSString* name, uint16_t fallback)
    {
        if ([name isEqualToString:@"A"]) return bits::kA;
        if ([name isEqualToString:@"B"]) return bits::kB;
        if ([name isEqualToString:@"X"]) return bits::kX;
        if ([name isEqualToString:@"Y"]) return bits::kY;
        return fallback;
    }

    Press ShoulderOf(NSString* name, const char* fallback)
    {
        if (!name) name = @(fallback);
        Press p;
        if ([name isEqualToString:@"LB"]) p.buttons = bits::kLeftShoulder;
        else if ([name isEqualToString:@"RB"]) p.buttons = bits::kRightShoulder;
        else if ([name isEqualToString:@"LT"]) p.lt = true;
        else if ([name isEqualToString:@"RT"]) p.rt = true;
        else return ShoulderOf(nil, fallback);
        return p;
    }

    void LoadRoles(NSUserDefaults* d)
    {
        NSString* type = [d stringForKey:@"button_type"] ?: @"type1";
        Roles r;
        if ([type isEqualToString:@"type2"])
        {
            r.pass = bits::kA; r.shoot = bits::kB; r.lob = bits::kX; r.through = bits::kY;
            r.sprint = ShoulderOf(@"RT", "RT");
            r.special = ShoulderOf(@"RB", "RB");
            r.manual = ShoulderOf(@"LT", "LT");
        }
        else
        {
            r.sprint = ShoulderOf(@"RB", "RB");
            r.special = ShoulderOf(@"RT", "RT");
            r.manual = ShoulderOf(@"LT", "LT");
        }
        r.modifier = ShoulderOf(@"LB", "LB");
        if ([type isEqualToString:@"custom"])
        {
            r.pass = FaceOf([d stringForKey:@"btn_pass"], bits::kA);
            r.shoot = FaceOf([d stringForKey:@"btn_shoot"], bits::kX);
            r.lob = FaceOf([d stringForKey:@"btn_lob"], bits::kB);
            r.through = FaceOf([d stringForKey:@"btn_through"], bits::kY);
            r.sprint = ShoulderOf([d stringForKey:@"btn_sprint"], "RB");
            r.special = ShoulderOf([d stringForKey:@"btn_special"], "RT");
            r.modifier = ShoulderOf([d stringForKey:@"btn_modifier"], "LB");
            r.manual = ShoulderOf([d stringForKey:@"btn_manual"], "LT");
        }
        g_roles = r;
        auto name = [](uint16_t b) { return b == bits::kA ? "A" : b == bits::kB ? "B" : b == bits::kX ? "X" : "Y"; };
        auto shoulder = [](const Press& p) {
            return p.lt ? "LT" : p.rt ? "RT" : p.buttons == bits::kLeftShoulder ? "LB" : "RB";
        };
        LOGI("touch: buttons %s: pass %s, shoot %s, lofted %s, through %s; sprint %s, special %s, modifier %s, manual %s",
             type.UTF8String, name(r.pass), name(r.shoot), name(r.lob), name(r.through), shoulder(r.sprint),
             shoulder(r.special), shoulder(r.modifier), shoulder(r.manual));
    }

    // A press the controls make by themselves, for a time.
    struct Pulse
    {
        Press press;
        double from, to;
    };

    // The four ways a thumb can swipe, clockwise from up; None is a still thumb.
    enum class Sector { Up, Right, Down, Left, None };
    constexpr int kSectors = 4;

    // The way a thumb moved, screen up being up.
    Sector SectorOf(CGFloat dx, CGFloat dy)
    {
        if (std::fabs(dy) >= std::fabs(dx)) return dy < 0 ? Sector::Up : Sector::Down;
        return dx > 0 ? Sector::Right : Sector::Left;
    }

    enum class Kind { Pass, Through, Shoot };

    struct Gesture
    {
        bool exists = false;
        const char* name = "";      // with the ball
        const char* defence = "";   // without it
        Press modifiers;            // held from the moment it is decided
        uint16_t before[2] = {};    // taps before the held press (crosses, the fake shot)
        int tapsBefore = 0;
        uint16_t face = 0;          // held from just after, until the thumb lifts
        int tapsAfter = 0;          // taps of `face` after the thumb lifts (the low shot)
    };

    // Every action a swipe can be given (Settings > Swipe actions). The taps
    // are fixed: PASS passes, THROUGH plays a through ball, SHOOT shoots.
    enum class Act { None, Pass, Lofted, LowCross, GroundCross, OneTwo, Through, LoftedThrough,
                     Shot, Placed, Chip, Fake, LowShot, Count };

    // The Settings value of each, in Act's order.
    const char* const kActIds[] = { "none", "pass", "lofted", "lowcross", "groundcross", "onetwo", "through",
                                     "loftedthrough", "shot", "placed", "chip", "fake", "lowshot" };

    Act ActOf(NSString* id)
    {
        if (!id) return Act::Count;
        for (int i = 0; i < int(Act::Count); i++)
            if ([id isEqualToString:@(kActIds[i])]) return Act(i);
        return Act::Count;
    }

    // An action as the pad's buttons. `setPiece`: names for dead balls.
    Gesture Make(Act act, bool setPiece)
    {
        Gesture g;
        g.exists = true;
        switch (act)
        {
        case Act::None:
        case Act::Count: g.exists = false; break;
        case Act::Pass: g.name = setPiece ? "SHORT" : "PASS"; g.defence = "PRESS"; g.face = g_roles.pass; break;
        case Act::Lofted: g.name = setPiece ? "CROSS / LONG" : "LOFTED / CROSS"; g.defence = "SLIDE"; g.face = g_roles.lob; break;
        case Act::LowCross: g.name = "LOW CROSS"; g.face = g_roles.lob; g.before[0] = g_roles.lob; g.tapsBefore = 1; break;
        case Act::GroundCross: g.name = "GROUND CROSS"; g.face = g_roles.lob; g.before[0] = g.before[1] = g_roles.lob; g.tapsBefore = 2; break;
        case Act::OneTwo: g.name = "ONE-TWO"; g.modifiers = g_roles.modifier; g.face = g_roles.pass; break;
        case Act::Through: g.name = "THROUGH"; g.defence = "KEEPER OUT"; g.face = g_roles.through; break;
        case Act::LoftedThrough: g.name = "LOFTED THRU"; g.modifiers = g_roles.modifier; g.face = g_roles.through; break;
        case Act::Shot: g.name = "SHOOT"; g.defence = "TEAM PRESS"; g.face = g_roles.shoot; break;
        // RT with the shot: a placed shot in play, a knuckle or dipping shot from
        // a free kick.
        case Act::Placed: g.name = setPiece ? "KNUCKLE / DIP" : "PLACED"; g.modifiers = g_roles.special; g.face = g_roles.shoot; break;
        case Act::Chip: g.name = "CHIP"; g.modifiers = g_roles.modifier; g.face = g_roles.shoot; break;
        // The fake shot: shoot, then pass while the power gauge is up.
        case Act::Fake: g.name = "FAKE"; g.before[0] = g_roles.shoot; g.before[1] = g_roles.pass; g.tapsBefore = 2; break;
        case Act::LowShot: g.name = "LOW SHOT"; g.face = g_roles.shoot; g.tapsAfter = 1; break;
        }
        return g;
    }

    // What each button does out of the box: FIFA Mobile's directions where PES
    // has the same action. [kind][sector], sectors clockwise from up.
    const Act kDefaultMap[3][4] = {
        { Act::Lofted, Act::LowCross, Act::OneTwo, Act::GroundCross },   // PASS
        { Act::LoftedThrough, Act::None, Act::None, Act::None },         // THROUGH
        { Act::Chip, Act::LowShot, Act::Placed, Act::Fake },             // SHOOT
    };
    const Act kTapOf[3] = { Act::Pass, Act::Through, Act::Shot };

    // Dead balls: one SET button. The game kicks with the open-play buttons
    // (pass, lofted, through, shoot) at every set piece, so with our ball they
    // stay as they are, swipes and all, and only the few extras the control
    // box names appear (taker, guides, fix, modifier, camera, the d-pad for
    // strategies). With theirs, the big buttons become the wall's controls.
    enum class Sit { Play, Set, Count };
    const char* const kSitChip[] = { "", "SET" };
    constexpr unsigned Bit(Sit s) { return 1u << unsigned(s); }

    struct Dead
    {
        bool normal = false;        // nothing special on this side: the open-play buttons
        const char* name = "";      // "" for a button with nothing to do here
        Press mods;
        uint16_t face = 0;
    };

    Dead DeadBall(Sit s, bool defend, Kind k)
    {
        auto is = [](const char* name, uint16_t face) { Dead d; d.name = name; d.face = face; return d; };
        const int i = int(k);   // PASS, THROUGH, SHOOT
        // Their free kick or corner: the wall and the keeper, held until the
        // kick (Konami's manual; the game shows no box for the defending side).
        if (s == Sit::Set && defend)
            return i == 0 ? is("STAY DOWN", g_roles.pass) : i == 1 ? is("NEAR POST", g_roles.through) : is("JUMP", g_roles.lob);
        Dead d;
        d.normal = true;
        return d;
    }
    const char* const kKindIds[3] = { "pass", "through", "shoot" };
    const char* const kSectorIds[4] = { "up", "right", "down", "left" };

    // The ring's words: short, to fit a quarter of a ring.
    const char* Short(const char* name)
    {
        static const std::pair<const char*, const char*> kShort[] = {
            { "LOFTED / CROSS", "LFT PASS / CROSS" }, { "LOW CROSS", "L CROSS" }, { "GROUND CROSS", "G CROSS" },
            { "ONE-TWO", "1-2" }, { "LOFTED THRU", "LFT THR" }, { "THROUGH", "THRU" }, { "SHOOT", "SHOT" },
            { "LOW SHOT", "L SHOT" }, { "PLACED", "FNSSE" }, { "KEEPER OUT", "KEEPER" }, { "TEAM PRESS", "TEAM" },
            { "CROSS / LONG", "CROSS" }, { "KNUCKLE / DIP", "KNUCKLE" },
        };
        for (const auto& [from, to] : kShort)
            if (std::strcmp(name, from) == 0) return to;
        return name;
    }

    // One pill of a radial: the option's names, attack over defence.
    struct Pill
    {
        CALayer* box = nil;         // the whole view's size: holds the segment and its word
        CAShapeLayer* arc = nil;    // a quarter of the ring round the button
        CGPoint fitAt{};            // where its word goes, the room it has, its size
        CGFloat fitWidth = 0, fitSize = 12;
        CATextLayer* attack = nil;
        CATextLayer* defence = nil;
        bool used = false;
    };

    // PASS, THROUGH and SHOOT.
    struct Radial
    {
        Kind kind = Kind::Pass;
        const char* label = "";
        CGPoint centre = CGPointZero;
        CGFloat radius = 0;
        CAShapeLayer* shape = nil;
        CATextLayer* text = nil;
        CATextLayer* sub = nil;         // its defence name, under the label
        Pill pills[kSectors];           // clockwise from up
        UITouch* owner = nil;
        CGPoint start = CGPointZero;
        double began = 0;
        bool decided = false;
        Sector sector = Sector::None;
        Gesture gesture;
        double modifiersFrom = 0, faceFrom = 0;
    };

    enum class Action { Press, Tactics, FullPad, Edit, Reset, SetPiece, Finder, Situation, Side, Sequence, Grow, Shrink, StickHome, StickLock, SkillArea, Slot };

    // The layout switch buttons, and where each layout is kept.
    const char* const kSlotLabels[] = { "1", "2", "3" };
    NSString* SlotKey(int slot) { return slot <= 1 ? @"touch_layout" : [NSString stringWithFormat:@"touch_layout_%d", slot]; }

    // Everything else: plain buttons.
    struct Control
    {
        const char* label;
        Press press;
        Action action;
        bool inGestures, inFullPad, dpad, editOnly;
        bool inSet;             // also shown in the set-piece layout
        int code;               // Finder: group * 16 + label, 0xFF clears both
        CGPoint centre;
        CGFloat radius;
        CAShapeLayer* shape;
        CATextLayer* text;
        UITouch* owner;
        // A dead ball's extra button: the situations it shows in, with the ball
        // and without it, and the row it sits in (0 the actions, 1 strategies).
        unsigned attackIn = 0, defendIn = 0;
        int row = 0;
        Press then;             // Sequence: pressed after `press` (d-pad ◀, then a direction)
        // The full pad's A B X Y: what the button does, in the player's
        // language, under its letter, and its defending action smaller below.
        CATextLayer* word = nil;
        CATextLayer* defWord = nil;
    };

    // Where the player moved a control, and how big he made it.
    struct Placement
    {
        CGFloat x = -1, y = -1;     // fractions of the view; -1: where it was laid out
        CGFloat size = 1;
        bool hidden = false;        // hidden in EDIT with a double tap
    };

    // A layer's words. Thai goes in Thonburi, an iOS system font that has the
    // Thai letters: a CATextLayer given the plain system font does not fall back
    // to another font for letters it lacks. Everything else stays in the system
    // font, so the English look is unchanged.
    void Put(CATextLayer* t, NSString* words)
    {
        static UIFont* const latin = [UIFont boldSystemFontOfSize:14];
        static UIFont* const thai = [UIFont fontWithName:@"Thonburi-Bold" size:14] ?: latin;
        t.string = words;
        t.font = (__bridge CFTypeRef)(ios::l10n::HasThai(words) ? thai : latin);
    }

    // `string` is English; it is shown in Thai when the phone is set to Thai.
    CATextLayer* Text(CALayer* parent, const char* string, CGFloat alpha)
    {
        CATextLayer* t = [CATextLayer layer];
        t.alignmentMode = kCAAlignmentCenter;
        t.foregroundColor = [UIColor colorWithWhite:1.0 alpha:alpha].CGColor;
        t.contentsScale = UIScreen.mainScreen.scale;
        Put(t, ios::l10n::Tr(string));
        t.fontSize = 14;
        [parent addSublayer:t];
        return t;
    }

    CAShapeLayer* Shape(CALayer* parent)
    {
        CAShapeLayer* s = [CAShapeLayer layer];
        s.fillColor = Idle();
        s.strokeColor = Rim();
        s.lineWidth = 2;
        [parent addSublayer:s];
        return s;
    }

    void PlaceText(CATextLayer* t, CGPoint centre, CGFloat width, CGFloat size)
    {
        t.fontSize = size;
        t.frame = CGRectMake(centre.x - width * 0.5, centre.y - size * 0.62, width, size * 1.3);
    }

    // A word that has to fit a space: one line, the font made smaller until
    // it fits (down to 7.5 pt); only a word too long even then wraps to two.
    void FitText(CATextLayer* t, CGPoint centre, CGFloat width, CGFloat size)
    {
        NSString* text = [t.string isKindOfClass:NSString.class] ? (NSString*)t.string : @"";
        const CGFloat measured = [text sizeWithAttributes:@{ NSFontAttributeName: [UIFont boldSystemFontOfSize:size] }].width;
        CGFloat fitted = measured > width - 2 && measured > 0 ? size * (width - 2) / measured : size;
        const bool wrap = fitted < 7.5;
        fitted = std::max<CGFloat>(fitted, 7.5);
        t.wrapped = wrap;
        t.fontSize = fitted;
        const CGFloat lines = wrap ? 2.0 : 1.0;
        t.frame = CGRectMake(centre.x - width * 0.5, centre.y - fitted * 0.62 * lines, width, fitted * 1.3 * lines);
    }
}

@class PESTouchControls;
static __weak PESTouchControls* g_controls;   // for +tapStart

@interface PESTouchControls ()
- (void)releaseAll;
- (void)showLayout;
- (void)drawState;
@end

@implementation PESTouchControls
{
    std::vector<Control> _controls;
    Radial _pass, _through, _shoot;
    std::vector<Pulse> _pulses;
    bool _fullPad, _tactics, _manual, _setPiece, _finder;
    Sit _sit;                   // the dead ball picked with the chips, Play for none
    bool _sitDefend;            // the other side's
    double _sitEndAt;           // back to open play after the kick
    bool _autoLabels, _home;    // Settings > Automatic labels, My team
    bool _ringAlways;           // Settings > Always show swipe rings
    int _possession;            // 1 ours, 0 theirs, -1 not known (ios::possession)
    int _possessionTicks;
    Act _map[3][4];
    CGFloat _opacity;
    CATextLayer* _finderText;
    double _finderShown;
    NSString* _lastEditTap;
    double _lastEditTapAt;
    double _decide, _swipe;
    CADisplayLink* _tick;

    // The floating left stick.
    UITouch* _stickTouch;
    CGPoint _stickOrigin, _stickAt;
    CGFloat _stickRadius;
    CGPoint _stickHome;         // the stick's spot (EDIT moves and sizes it)
    bool _stickFixed;           // EDIT's LOCK button: it stays at its spot, whatever the thumb does
    CAShapeLayer* _stickBase;
    CAShapeLayer* _stickKnob;

    // The skill swipe area, upper right.
    CGRect _skillArea;
    CAShapeLayer* _skillOutline;
    CATextLayer* _skillText;
    CAShapeLayer* _skillTrail;
    UITouch* _skillTouch;
    CGPoint _skillOrigin, _skillAt;
    CGFloat _skillReach;
    bool _skillWithLB;
    double _skillLastEnd;
    CGPoint _skillLastAt;

    // Editing.
    bool _editing;
    int _slot;                  // the layout in use, 1 to 3
    std::map<std::string, Placement> _placed;
    std::string _selected;
    UITouch* _dragTouch;
    CGPoint _dragOffset;
    UITouch* _pinchTouch;
    CGFloat _pinchFrom, _pinchSizeFrom;
    CATextLayer* _editBanner;
}

- (instancetype)initWithFrame:(CGRect)frame
{
    if (!(self = [super initWithFrame:frame])) return nil;
    self.multipleTouchEnabled = YES;
    self.backgroundColor = UIColor.clearColor;
    self.opaque = NO;

    NSUserDefaults* d = NSUserDefaults.standardUserDefaults;
    _fullPad = [d objectForKey:@"full_pad"] ? [d boolForKey:@"full_pad"] : YES;
    _manual = [d boolForKey:@"manual_pass"];
    const NSInteger ms = [d objectForKey:@"gesture_ms"] ? [[d stringForKey:@"gesture_ms"] integerValue] : 500;
    // 200-800 ms, 500 by default: a thumb that pauses to think before it
    // swipes is still a swipe (a still press starts pressing once this has passed).
    _decide = std::clamp<double>(double(ms), 20.0, 800.0) / 1000.0;
    _ringAlways = [d objectForKey:@"ring_always"] ? [d boolForKey:@"ring_always"] : YES;
    _stickFixed = [d boolForKey:@"stick_fixed"];
    // The swipe that picks an option, as a share of the button's radius:
    // about 2, 3 or 4 mm on SHOOT at its default size.
    NSString* swipe = [d stringForKey:@"swipe_distance"] ?: @"medium";
    _swipe = [swipe isEqualToString:@"short"] ? 0.25 : [swipe isEqualToString:@"long"] ? 0.5 : 0.35;
    _tactics = false;
    LoadRoles(d);
    _setPiece = false;
    _sit = Sit::Play;
    _sitDefend = false;
    _sitEndAt = 0;
    // The situation finder's buttons (build 23-28) are gone; what it found
    // about possession lives on in ios::possession.
    _finder = false;
    _autoLabels = [d objectForKey:@"auto_labels"] ? [d boolForKey:@"auto_labels"] : YES;
    _home = ![[d stringForKey:@"my_team"] isEqualToString:@"away"];
    _possession = -1;
    _opacity = [d objectForKey:@"opacity"] ? std::clamp<CGFloat>([[d stringForKey:@"opacity"] doubleValue], 0.2, 1.0) : 0.8;
    for (int k = 0; k < 3; k++)
        for (int i = 0; i < 4; i++)
        {
            NSString* key = [NSString stringWithFormat:@"map_%s_%s", kKindIds[k], kSectorIds[i]];
            const Act a = ActOf([d stringForKey:key]);
            _map[k][i] = a == Act::Count ? kDefaultMap[k][i] : a;
        }
    _skillLastEnd = -1;
    _slot = int(std::clamp<NSInteger>([d integerForKey:@"touch_slot"], 1, 3));
    [self loadPlacements];

    // The skill area under everything else.
    _skillOutline = [CAShapeLayer layer];
    _skillOutline.fillColor = [UIColor colorWithWhite:1.0 alpha:0.03].CGColor;
    _skillOutline.strokeColor = [UIColor colorWithWhite:1.0 alpha:0.18].CGColor;
    _skillOutline.lineWidth = 1.5;
    _skillOutline.lineDashPattern = @[ @6, @6 ];
    [self.layer addSublayer:_skillOutline];
    _skillText = Text(self.layer, "SKILLS · swipe", 0.3);
    _skillTrail = [CAShapeLayer layer];
    _skillTrail.strokeColor = [UIColor colorWithWhite:1.0 alpha:0.55].CGColor;
    _skillTrail.fillColor = UIColor.clearColor.CGColor;
    _skillTrail.lineWidth = 4;
    _skillTrail.lineCap = kCALineCapRound;
    [self.layer addSublayer:_skillTrail];

    auto add = [&](const char* label, Press press, Action action, bool gestures, bool full, bool dpad, bool editOnly,
                   bool inSet = false, int code = 0) {
        Control c{ label, press, action, gestures, full, dpad, editOnly, inSet, code, CGPointZero, 0, Shape(self.layer),
                   Text(self.layer, label, 0.9), nil };
        _controls.push_back(c);
    };
    auto button = [](uint16_t b) { Press p; p.buttons = b; return p; };
    Press lt; lt.lt = true;
    Press rt; rt.rt = true;
    Press cancel = g_roles.sprint;   // super cancel: sprint and special together
    cancel.Add(g_roles.special);

    // The full pad.
    add("A", button(bits::kA), Action::Press, false, true, false, false);
    add("B", button(bits::kB), Action::Press, false, true, false, false);
    add("X", button(bits::kX), Action::Press, false, true, false, false);
    add("Y", button(bits::kY), Action::Press, false, true, false, false);
    // The shoulders also show for set pieces (changing the taker, the wall).
    add("LB", button(kLB), Action::Press, false, true, false, false, true);
    add("LT", lt, Action::Press, false, true, false, false, true);
    add("RB", button(bits::kRightShoulder), Action::Press, false, true, false, false, true);
    add("RT", rt, Action::Press, false, true, false, false, true);
    // The gestures' own small buttons.
    add("SWITCH", button(kLB), Action::Press, true, false, false, false);
    add("CANCEL", cancel, Action::Press, true, false, false, false);
    add("TACTICS", Press{}, Action::Tactics, true, false, false, false);
    // Both.
    add("BACK", button(bits::kBack), Action::Press, true, true, false, false);
    add("START", button(bits::kStart), Action::Press, true, true, false, false);
    add("EDIT", Press{}, Action::Edit, true, true, false, false);
    add("RESET", Press{}, Action::Reset, true, true, false, true);
    for (int i = 0; i < 3; i++) add(kSlotLabels[i], Press{}, Action::Slot, true, true, false, false, false, i + 1);
    // EDIT's size buttons, for the selected control (pinching works too), and
    // the stick's own spot: where a fixed stick sits, and how big it is.
    add("SIZE −", Press{}, Action::Shrink, true, true, false, true);
    add("SIZE +", Press{}, Action::Grow, true, true, false, true);
    add("STICK", Press{}, Action::StickHome, true, true, false, true);
    add("LOCK", Press{}, Action::StickLock, true, true, false, true);   // the stick stays at its spot, or follows the thumb
    add("SKILLS", Press{}, Action::SkillArea, true, true, false, true);   // the skill swipe area's handle
    // Dead balls: SET (Settings > Set piece button hides it), and the side,
    // which follows possession when SET is pressed and can be turned over.
    add("SET", Press{}, Action::Situation, true, true, false, false, false, int(Sit::Set));
    add("SIDE", Press{}, Action::Side, true, true, false, false);
    // SET's extras, as the game's control box names them.
    auto extra = [&](const char* label, Press press, bool attack, bool defend, int row = 0, Press then = {}) {
        add(label, press, (then.buttons || then.lt || then.rt) ? Action::Sequence : Action::Press, true, true, false, false);
        _controls.back().attackIn = attack ? Bit(Sit::Set) : 0;
        _controls.back().defendIn = defend ? Bit(Sit::Set) : 0;
        _controls.back().row = row;
        _controls.back().then = then;
    };
    extra("TAKER", button(bits::kBack), true, false);       // set piece taker / thrower
    extra("GUIDE", g_roles.sprint, true, false);            // display help guides
    extra("FIX", g_roles.special, true, false);             // fix direction and trajectory
    extra("MOD", g_roles.modifier, true, false);            // short corner, position shift; with ▲▼ the FK setup
    extra("CAM", button(bits::kRightThumb), true, false);   // camera
    extra("CHARGE", button(g_roles.shoot), false, true);
    // Their marking: ◀ on the d-pad opens the strategies, a direction picks one.
    const Press left = button(bits::kDpadLeft);
    extra("MIXED", left, false, true, 1, button(bits::kDpadUp));
    extra("MAN", left, false, true, 1, button(bits::kDpadLeft));
    extra("ZONAL", left, false, true, 1, button(bits::kDpadRight));
    add("▲", button(bits::kDpadUp), Action::Press, false, true, true, false);
    add("▼", button(bits::kDpadDown), Action::Press, false, true, true, false);
    add("◀", button(bits::kDpadLeft), Action::Press, false, true, true, false);
    add("▶", button(bits::kDpadRight), Action::Press, false, true, true, false);

    // Now that every button exists, give the full pad's face and shoulder
    // buttons (A B X Y, LB LT RB RT) their action words.
    for (Control& c : _controls)
        if (c.inFullPad && !c.inGestures && c.action == Action::Press && !c.dpad)
        {
            c.word = Text(self.layer, "", 1.0);
            c.defWord = Text(self.layer, "", 0.0);
            c.defWord.foregroundColor = [UIColor colorWithRed:0.55 green:0.8 blue:1.0 alpha:0.9].CGColor;
        }

    auto radial = [&](Radial& r, Kind kind, const char* label, const char* defence) {
        r.kind = kind;
        r.label = label;
        r.shape = Shape(self.layer);
        r.text = Text(self.layer, label, 0.95);
        r.sub = Text(self.layer, defence, 0.0);
        r.sub.foregroundColor = [UIColor colorWithRed:0.55 green:0.8 blue:1.0 alpha:0.9].CGColor;
        for (int i = 0; i < kSectors; i++)
        {
            Pill& p = r.pills[i];
            const Gesture g = [self option:kind sector:Sector(i)];
            p.used = g.exists;
            p.box = [CALayer layer];
            p.box.hidden = YES;
            [self.layer addSublayer:p.box];
            p.arc = [CAShapeLayer layer];
            p.arc.fillColor = [UIColor colorWithWhite:0.08 alpha:0.82].CGColor;
            p.arc.strokeColor = Rim();
            p.arc.lineWidth = 1.5;
            [p.box addSublayer:p.arc];
            p.attack = Text(p.box, g.name, 1.0);
            p.defence = Text(p.box, g.defence, 0.0);
            p.defence.foregroundColor = [UIColor colorWithRed:0.55 green:0.8 blue:1.0 alpha:1.0].CGColor;
        }
    };
    radial(_shoot, Kind::Shoot, "SHOOT", "TEAM PRESS");
    radial(_through, Kind::Through, "THROUGH", "KEEPER");
    radial(_pass, Kind::Pass, "PASS", "PRESS");

    _finderText = Text(self.layer, "", 0.95);
    _finderText.backgroundColor = [UIColor colorWithWhite:0.1 alpha:0.7].CGColor;
    _finderText.cornerRadius = 6;
    _finderText.hidden = !_finder;
    self.alpha = _opacity;
    g_controls = self;

    _stickBase = [CAShapeLayer layer];
    _stickBase.fillColor = [UIColor colorWithWhite:0.1 alpha:0.3].CGColor;
    _stickBase.strokeColor = Rim();
    _stickBase.lineWidth = 2;
    _stickBase.hidden = YES;
    _stickKnob = [CAShapeLayer layer];
    _stickKnob.fillColor = [UIColor colorWithWhite:1.0 alpha:0.55].CGColor;
    _stickKnob.hidden = YES;
    [self.layer addSublayer:_stickBase];
    [self.layer addSublayer:_stickKnob];

    _editBanner = Text(self.layer, ios::l10n::msg::kEditBanner, 0.95);
    _editBanner.backgroundColor = [UIColor colorWithWhite:0.1 alpha:0.78].CGColor;
    _editBanner.cornerRadius = 8;
    _editBanner.hidden = YES;

    _tick = [CADisplayLink displayLinkWithTarget:self selector:@selector(tick)];
    if (@available(iOS 15.0, *)) _tick.preferredFrameRateRange = CAFrameRateRangeMake(60, 60, 60);
    [_tick addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
    [self showLayout];
    return self;
}

// Apply the control settings changed in the launcher's own Settings page.
- (void)setControlOpacity:(CGFloat)opacity
{
    _opacity = std::clamp<CGFloat>(opacity, 0.2, 1.0);
    self.alpha = _opacity;
    NSUserDefaults* d = NSUserDefaults.standardUserDefaults;
    [d setObject:[NSString stringWithFormat:@"%.3f", double(_opacity)] forKey:@"opacity"];
}

- (void)reloadSettings
{
    NSUserDefaults* d = NSUserDefaults.standardUserDefaults;
    [self releaseAll];
    _opacity = [d objectForKey:@"opacity"] ? std::clamp<CGFloat>([[d stringForKey:@"opacity"] doubleValue], 0.2, 1.0) : 0.8;
    self.alpha = _opacity;

    _fullPad = [d objectForKey:@"full_pad"] ? [d boolForKey:@"full_pad"] : YES;
    _tactics = false;
    _manual = [d boolForKey:@"manual_pass"];
    LoadRoles(d);
    [self layOut];
    [self showLayout];
    [self drawState];
}

// ---- what the buttons do -------------------------------------------------------------
- (Gesture)option:(Kind)kind sector:(Sector)sector
{
    const int k = int(kind);
    if (_sit != Sit::Play)
    {
        const Dead d = DeadBall(_sit, _sitDefend, kind);
        if (!d.normal)
        {
            Gesture g;
            g.exists = d.face != 0;
            g.name = d.name;
            g.modifiers = d.mods;
            g.face = d.face;
            return g;
        }
    }
    const Act act = sector == Sector::None ? kTapOf[k] : _map[k][int(sector)];
    return Make(act, false);
}

// A dead ball's own layout is up (not a side with nothing special to do).
- (bool)deadLayout
{
    return _sit != Sit::Play && !DeadBall(_sit, _sitDefend, Kind::Pass).normal;
}

- (void)setSit:(Sit)sit
{
    _sit = sit;
    _sitEndAt = 0;
    _tactics = false;
    // The side follows possession; not known, it is ours.
    if (sit != Sit::Play) _sitDefend = _possession == 0;
    LOGI("touch: %s%s", sit == Sit::Play ? "open play" : kSitChip[int(sit)],
         sit == Sit::Play ? "" : _sitDefend ? ", defending" : ", attacking");
    [self relabel];
    [self layOut];
    [self showLayout];
}

// The pills' and buttons' words for the layout in use.
- (void)relabel
{
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    // With the ball the attacking names, without it the defending ones where
    // a button has one (the rest dimmed), and both while it is not known.
    const bool dead = [self deadLayout];
    const int who = dead ? 1 : _sit != Sit::Play ? (_sitDefend ? 0 : 1) : _possession;
    auto words = [who, dead](const Gesture& g, CATextLayer* main, CATextLayer* second, CGFloat full) {
        if (dead)
        {
            // The dead ball's own words; a button with nothing to do here dims.
            Put(main, g.exists ? ios::l10n::Tr(g.name) : @"–");
            main.opacity = g.exists ? 1.0f : 0.4f;
            Put(second, @"");
            main.foregroundColor = [UIColor colorWithRed:1.0 green:0.85 blue:0.3 alpha:full].CGColor;
            return;
        }
        const bool defending = who == 0;
        const bool hasDefence = g.defence[0] != 0;
        Put(main, ios::l10n::Tr(defending && hasDefence ? g.defence : g.name));
        main.opacity = defending && !hasDefence ? 0.4f : 1.0f;
        Put(second, ios::l10n::Tr(who < 0 ? g.defence : ""));
        main.foregroundColor = (defending && hasDefence ? [UIColor colorWithRed:0.55 green:0.8 blue:1.0 alpha:full]
                                                        : [UIColor colorWithWhite:1.0 alpha:full]).CGColor;
    };
    for (Radial* r : { &_shoot, &_through, &_pass })
    {
        words([self option:r->kind sector:Sector::None], r->text, r->sub, 0.95);
        for (int i = 0; i < kSectors; i++)
        {
            // The ring: one short word, the defending one without the ball.
            const Gesture g = [self option:r->kind sector:Sector(i)];
            Pill& p = r->pills[i];
            const bool defending = !dead && who == 0;
            const bool hasDefence = g.defence[0] != 0;
            Put(p.attack, ios::l10n::Tr(Short(defending && hasDefence ? g.defence : g.name)));
            p.attack.opacity = defending && !hasDefence ? 0.4f : 1.0f;
            p.attack.foregroundColor = (defending && hasDefence ? [UIColor colorWithRed:0.55 green:0.8 blue:1.0 alpha:1.0]
                                                                : [UIColor colorWithWhite:1.0 alpha:1.0]).CGColor;
            Put(p.defence, @"");
            if (p.fitWidth > 0) FitText(p.attack, p.fitAt, p.fitWidth, p.fitSize);
        }
    }
    if (Control* c = [self control:"SIDE"]) Put(c->text, ios::l10n::Tr(_sitDefend ? "DEFEND" : "ATTACK"));
    if (Control* c = [self control:"SET"]) Put(c->text, ios::l10n::Tr(_sit == Sit::Play ? "SET" : "PLAY"));
    Put(_skillText, ios::l10n::Tr(_sit != Sit::Play && !_sitDefend ? "OFF THE BALL · swipe" : "SKILLS · swipe"));
    [CATransaction commit];
}

// START pressed and let go, for pausing when the app is left.
+ (void)tapStart
{
    PESTouchControls* controls = g_controls;
    if (controls && !controls.hidden)
    {
        Press start;
        start.buttons = bits::kStart;
        const double now = Now();
        controls->_pulses.push_back({ start, now, now + 0.12 });
        [controls send:now];
        return;
    }
    Pad pad;
    pad.buttons = bits::kStart;
    android::input::SetTouchPad(pad);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, int64_t(0.12 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        android::input::SetTouchPad(Pad{});
    });
}

// ---- placements ----------------------------------------------------------------
- (void)loadPlacements
{
    _placed.clear();
    NSDictionary* saved = [NSUserDefaults.standardUserDefaults dictionaryForKey:SlotKey(_slot)];
    for (NSString* key in saved)
    {
        NSArray* v = saved[key];
        if (![v isKindOfClass:NSArray.class] || v.count < 3) continue;
        Placement p;
        p.x = [v[0] doubleValue];
        p.y = [v[1] doubleValue];
        p.size = std::clamp<CGFloat>([v[2] doubleValue], 0.5, 2.5);
        p.hidden = v.count > 3 && [v[3] doubleValue] != 0;
        _placed[key.UTF8String] = p;
    }
}

- (void)savePlacements
{
    NSMutableDictionary* out = [NSMutableDictionary dictionary];
    for (const auto& [key, p] : _placed)
        out[[NSString stringWithUTF8String:key.c_str()]] = @[ @(p.x), @(p.y), @(p.size), @(p.hidden ? 1 : 0) ];
    out[@"_pad"] = @(_fullPad);   // not an array, so loadPlacements passes over it
    [NSUserDefaults.standardUserDefaults setObject:out forKey:SlotKey(_slot)];
}

// Switch to layout 1, 2 or 3: its placements and its pad mode. One never
// used starts as a copy of the one in use. The switch buttons keep their
// places.
- (void)useSlot:(int)slot
{
    if (slot == _slot || slot < 1 || slot > 3) return;
    NSUserDefaults* d = NSUserDefaults.standardUserDefaults;
    [self releaseAll];
    [self savePlacements];
    std::map<std::string, Placement> keep;
    for (const char* k : kSlotLabels)
        if (auto it = _placed.find(k); it != _placed.end()) keep[k] = it->second;
    NSDictionary* there = [d dictionaryForKey:SlotKey(slot)];
    _slot = slot;
    [d setInteger:slot forKey:@"touch_slot"];
    if (there)
    {
        [self loadPlacements];
        NSNumber* pad = there[@"_pad"];
        if ([pad isKindOfClass:NSNumber.class]) _fullPad = pad.boolValue;
    }
    for (const auto& [k, p] : keep) _placed[k] = p;
    [d setBool:_fullPad forKey:@"full_pad"];
    [self savePlacements];
    _tactics = false;
    _selected.clear();
    [self layOut];
}

- (Control*)control:(const char*)label
{
    for (Control& c : _controls)
        if (std::strcmp(c.label, label) == 0) return &c;
    return nullptr;
}

- (bool)hiddenByPlayer:(const char*)label
{
    auto it = _placed.find(label);
    if (it != _placed.end() && it->second.hidden) return true;
    // Settings > Set piece buttons: the chips.
    bool chip = std::strcmp(label, "SIDE") == 0;
    for (int i = 1; i < int(Sit::Count); i++) chip |= std::strcmp(label, kSitChip[i]) == 0;
    if (chip &&
        [NSUserDefaults.standardUserDefaults objectForKey:@"set_piece_button"] &&
        ![NSUserDefaults.standardUserDefaults boolForKey:@"set_piece_button"])
        return true;
    return false;
}

// Shown at all, by the layout (EDIT also shows the ones the player hid).
- (bool)inLayout:(const Control&)c
{
    if (c.editOnly) return _editing;
    if (c.action == Action::Finder) return true;
    if (c.action == Action::Situation) return true;
    if (c.action == Action::Side) return _sit != Sit::Play;
    if (c.attackIn || c.defendIn) return _sit != Sit::Play && ((_sitDefend ? c.defendIn : c.attackIn) & Bit(_sit));
    if (c.dpad) return _fullPad || _tactics || _editing || (_sit != Sit::Play && !_sitDefend);   // strategies
    return _fullPad ? c.inFullPad : c.inGestures;
}

- (bool)visible:(const Control&)c
{
    if (![self inLayout:c]) return false;
    return _editing || ![self hiddenByPlayer:c.label];
}

- (void)layoutSubviews
{
    [super layoutSubviews];
    [self layOut];
}

// A pill wide enough for its words in bold 13 pt.
- (CGFloat)pillWidth:(const char*)words
{
    return std::max<CGFloat>(62, CGFloat(std::strlen(words)) * 8.4 + 24);
}

// The controls where they go by default, then where the player put them.
- (void)layOut
{
    const CGRect b = self.bounds;
    const UIEdgeInsets safe = self.safeAreaInsets;
    const CGFloat w = b.size.width, h = b.size.height;
    if (w <= 0 || h <= 0) return;
    const CGFloat unit = std::min(w, h);
    const CGFloat face = unit * 0.085;
    _stickRadius = unit * 0.16;
    _skillReach = unit * 0.1;

    auto place = [&](const char* label, CGFloat x, CGFloat y, CGFloat r) {
        if (Control* c = [self control:label]) { c->centre = CGPointMake(x, y); c->radius = r; }
    };

    // The full pad: the Xbox diamond, shoulders in the top corners.
    const CGFloat gap = face * 2.25;
    const CGPoint diamond = CGPointMake(w - safe.right - gap * 1.25 - face, h - safe.bottom - gap * 1.25 - face * 0.6);
    place("A", diamond.x, diamond.y + gap * 0.62, face);
    place("B", diamond.x + gap * 0.62, diamond.y, face);
    place("X", diamond.x - gap * 0.62, diamond.y, face);
    place("Y", diamond.x, diamond.y - gap * 0.62, face);
    const CGFloat shoulder = face * 0.8;
    const CGFloat top = safe.top + shoulder + 10;
    place("LT", safe.left + shoulder + 18, top, shoulder);
    place("LB", safe.left + shoulder * 3.4 + 18, top, shoulder);
    place("RT", w - safe.right - shoulder - 18, top, shoulder);
    place("RB", w - safe.right - shoulder * 3.4 - 18, top, shoulder);

    // The gestures, as FIFA Mobile lays them out (without its sprint button:
    // that is the stick's rim here): SHOOT where the right thumb rests, PASS
    // to its left, THROUGH above between them. Each sits far enough in that
    // its pills fit on all four sides.
    const CGFloat pillH = 34, pillGap = 6;
    _shoot.radius = face * 1.4;
    _pass.radius = face * 1.3;
    _through.radius = face * 1.2;   // build 20's 1.05 was easy to miss
    const CGFloat lowShotPill = [self pillWidth:"LOW SHOT"];
    _shoot.centre = CGPointMake(w - safe.right - 6 - lowShotPill - pillGap - _shoot.radius,
                                h - safe.bottom - 4 - pillH - pillGap - _shoot.radius);
    _pass.centre = CGPointMake(_shoot.centre.x - _shoot.radius - _pass.radius - face * 1.3,
                               h - safe.bottom - 4 - pillH - pillGap - _pass.radius);
    _through.centre = CGPointMake((_shoot.centre.x + _pass.centre.x) * 0.5 - face * 0.15,
                                  std::min(_shoot.centre.y, _pass.centre.y) - _shoot.radius - _through.radius - face * 0.5);
    const CGFloat smallR = face * 0.62;
    place("SWITCH", _pass.centre.x - _pass.radius * 1.15, _pass.centre.y - _pass.radius - smallR * 1.6, smallR);
    place("CANCEL", _shoot.centre.x + _shoot.radius * 0.95, _shoot.centre.y - _shoot.radius - smallR * 1.6, smallR);

    // The top middle: BACK, START, and the layout buttons. An iPad's sides are tall for
    // their width, so the row is drawn in where it would run under LB and RB: EDIT and RB
    // stood on one spot there, and EDIT could hardly be pressed.
    const CGFloat side = std::max(safe.left, safe.right) + 18 + shoulder * 4.4 + smallR + 10;
    const CGFloat step = std::clamp<CGFloat>((w * 0.5 - side) / 9.0, smallR * 0.6, smallR);
    place("TACTICS", w * 0.5 - step * 5.4, top, smallR);
    place("BACK", w * 0.5 - step * 1.8, top, smallR);
    place("START", w * 0.5 + step * 1.8, top, smallR);
    place("PAD", w * 0.5 + step * 5.4, top, smallR);
    place("EDIT", w * 0.5 + step * 9.0, top, smallR);
    place("RESET", w * 0.5 - step * 9.0, top, smallR);
    place("SIZE −", w * 0.5 - smallR * 2.6, top + smallR * 2.8, smallR);
    place("SIZE +", w * 0.5 + smallR * 2.6, top + smallR * 2.8, smallR);
    place("LOCK", w * 0.5, top + smallR * 2.8, smallR);
    // The layout switch, a row of three small buttons under the top row,
    // clear of SIZE − and SIZE + while editing.
    for (int i = 0; i < 3; i++) place(kSlotLabels[i], w * 0.5 - smallR * (9.0 - 2.0 * i), top + smallR * 2.8, smallR * 0.75);
    // The stick's spot: low on the left, clear of the corner.
    place("STICK", safe.left + std::max<CGFloat>(_stickRadius * 1.6, w * 0.16), h - safe.bottom - _stickRadius * 1.5, _stickRadius);
    // SET beside the PASS button, over the gap towards the stick; the side
    // above it while SET is up.
    place("SET", _pass.centre.x - _pass.radius * 2.35, _pass.centre.y - _pass.radius * 0.2, smallR);
    place("SIDE", _pass.centre.x - _pass.radius * 2.35, _pass.centre.y - _pass.radius * 0.2 - smallR * 2.4, smallR);
    _finderText.fontSize = 11;
    _finderText.frame = CGRectMake(safe.left + 18, h - safe.bottom - 24, w * 0.5, 18);
    // A dead ball's extra buttons: two rows across the top right, the actions
    // then the strategies, packed for the situation in hand.
    CGFloat extrasBottom = 0;
    {
        const CGFloat r = smallR * 0.95, step = r * 2.5;
        const CGFloat y0 = top + shoulder + 16 + r;
        int used[2] = {};
        for (Control& c : _controls)
        {
            if (!c.attackIn && !c.defendIn) continue;
            const bool here = _sit != Sit::Play && ((_sitDefend ? c.defendIn : c.attackIn) & Bit(_sit));
            const int slot = here ? used[c.row]++ : 0;
            c.centre = CGPointMake(w - safe.right - 12 - r - slot * step, y0 + c.row * r * 2.4);
            c.radius = r;
            if (here) extrasBottom = std::max(extrasBottom, c.centre.y + r);
        }
    }

    // The d-pad, small and low in the middle-left.
    const CGFloat pad = face * 0.55;
    const CGPoint dpad = CGPointMake(w * 0.40, h - safe.bottom - pad * 2.6);
    place("▲", dpad.x, dpad.y - pad * 1.7, pad);
    place("▼", dpad.x, dpad.y + pad * 1.7, pad);
    place("◀", dpad.x - pad * 1.7, dpad.y, pad);
    place("▶", dpad.x + pad * 1.7, dpad.y, pad);

    // Where the player put them.
    auto apply = [&](const char* label, CGPoint& centre, CGFloat& radius) {
        auto it = _placed.find(label);
        if (it == _placed.end()) return;
        if (it->second.x >= 0) centre = CGPointMake(it->second.x * w, it->second.y * h);
        radius *= it->second.size;
    };
    for (Control& c : _controls)
        if ((!c.editOnly || c.action == Action::StickHome) && std::strcmp(c.label, "EDIT") != 0) apply(c.label, c.centre, c.radius);
    if (Control* c = [self control:"STICK"])
    {
        _stickHome = c->centre;
        _stickRadius = c->radius;
    }
    apply(_shoot.label, _shoot.centre, _shoot.radius);
    apply(_through.label, _through.centre, _through.radius);
    apply(_pass.label, _pass.centre, _pass.radius);

    // The skill area: the upper right, down to just above the buttons there.
    CGFloat buttonsTop = h;
    for (Radial* r : { &_shoot, &_through, &_pass })
        if (r->centre.x > w * 0.5) buttonsTop = std::min(buttonsTop, r->centre.y - r->radius - pillH - pillGap);
    for (const char* label : { "SWITCH", "CANCEL" })
        if (Control* c = [self control:label])
            if (c->centre.x > w * 0.5) buttonsTop = std::min(buttonsTop, c->centre.y - c->radius);
    const CGFloat areaTop = std::max(top + shoulder + 12, extrasBottom + 10);
    const CGFloat areaBottom = std::max(areaTop + 60, buttonsTop - 10);
    _skillArea = CGRectMake(w * 0.55, areaTop, w - safe.right - 12 - w * 0.55, areaBottom - areaTop);
    // Where the player put it, and how big (EDIT: the SKILLS handle in its
    // middle moves it; SIZE -/+ or a pinch on the handle scales it).
    {
        auto it = _placed.find("SKILLS");
        if (it != _placed.end())
        {
            const CGFloat k = it->second.size;
            const CGPoint mid = it->second.x >= 0 ? CGPointMake(it->second.x * w, it->second.y * h)
                                                  : CGPointMake(CGRectGetMidX(_skillArea), CGRectGetMidY(_skillArea));
            const CGFloat aw = std::min<CGFloat>(_skillArea.size.width * k, w * 0.9);
            const CGFloat ah = std::min<CGFloat>(_skillArea.size.height * k, h * 0.9);
            CGRect a = CGRectMake(mid.x - aw * 0.5, mid.y - ah * 0.5, aw, ah);
            a.origin.x = std::clamp<CGFloat>(a.origin.x, 0, w - aw);
            a.origin.y = std::clamp<CGFloat>(a.origin.y, 0, h - ah);
            _skillArea = a;
        }
        if (Control* c = [self control:"SKILLS"])
        {
            c->centre = CGPointMake(CGRectGetMidX(_skillArea), CGRectGetMidY(_skillArea));
            c->radius = smallR;
        }
    }

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _skillOutline.path = [UIBezierPath bezierPathWithRoundedRect:_skillArea cornerRadius:18].CGPath;
    PlaceText(_skillText, CGPointMake(CGRectGetMidX(_skillArea), CGRectGetMidY(_skillArea)), _skillArea.size.width, 13);
    for (Control& c : _controls)
    {
        const CGRect circle = CGRectMake(c.centre.x - c.radius, c.centre.y - c.radius, c.radius * 2, c.radius * 2);
        c.shape.path = [UIBezierPath bezierPathWithOvalInRect:circle].CGPath;
        if (c.word) c.shape.shadowPath = c.shape.path;   // a glow without measuring the layer each frame
        const size_t length = std::strlen(c.label);
        const CGFloat size = length > 4 ? c.radius * 0.36 : length > 2 ? c.radius * 0.5 : c.radius * 0.75;
        if (!c.word)
        {
            PlaceText(c.text, c.centre, c.radius * 2.4, size);
            continue;
        }
        // A B X Y: the letter small on top, the action in the middle, the
        // defending action below, following the game's Button Configuration.
        const uint16_t bit = c.press.buttons;
        auto same = [&](const Press& role) { return role.buttons == c.press.buttons && role.lt == c.press.lt && role.rt == c.press.rt; };
        Gesture g = std::strlen(c.label) != 1 ? Gesture{} : Make(bit == g_roles.pass ? Act::Pass : bit == g_roles.shoot ? Act::Shot
                             : bit == g_roles.lob ? Act::Lofted : bit == g_roles.through ? Act::Through : Act::None, false);
        if (std::strlen(c.label) != 1)
        {
            // The shoulders: sprint, special, modifier (which changes the
            // player when defending) and manual, wherever the type puts them.
            g.exists = true;
            g.defence = "";
            if (same(g_roles.sprint)) g.name = "SPRINT";
            else if (same(g_roles.special)) g.name = "SPECIAL";
            else if (same(g_roles.modifier)) { g.name = "MODIFIER"; g.defence = "CHANGE PLAYER"; }
            else if (same(g_roles.manual)) g.name = "MANUAL";
            else g.exists = false;
        }
        Put(c.word, g.exists ? ios::l10n::Tr(g.name) : @"");
        Put(c.defWord, g.exists ? ios::l10n::Tr(g.defence) : @"");
        PlaceText(c.text, CGPointMake(c.centre.x, c.centre.y - c.radius * 0.5), c.radius * 2, c.radius * 0.34);
        c.text.foregroundColor = ControlRim(c.label);   // the letter in its Xbox colour
        FitText(c.word, CGPointMake(c.centre.x, c.centre.y + c.radius * 0.02), c.radius * 1.75, c.radius * 0.4);
        FitText(c.defWord, CGPointMake(c.centre.x, c.centre.y + c.radius * 0.5), c.radius * 1.6, c.radius * 0.22);
    }
    for (Radial* r : { &_shoot, &_through, &_pass })
    {
        const CGRect circle = CGRectMake(r->centre.x - r->radius, r->centre.y - r->radius, r->radius * 2, r->radius * 2);
        r->shape.path = [UIBezierPath bezierPathWithOvalInRect:circle].CGPath;
        PlaceText(r->text, CGPointMake(r->centre.x, r->centre.y - r->radius * 0.12), r->radius * 2, r->radius * 0.32);
        PlaceText(r->sub, CGPointMake(r->centre.x, r->centre.y + r->radius * 0.3), r->radius * 2, r->radius * 0.2);
        r->sub.foregroundColor = [UIColor colorWithRed:0.55 green:0.8 blue:1.0 alpha:0.85].CGColor;
        // The ring: four quarters hugging the button, each with a short word,
        // shown while the thumb is down. Compact, so it covers little else.
        const CGFloat inner = r->radius * 1.04, outer = r->radius * 1.95;
        const CGFloat gapAngle = 4.0 * M_PI / 180.0;
        for (int i = 0; i < kSectors; i++)
        {
            Pill& p = r->pills[i];
            p.box.frame = b;
            if (!p.used) continue;
            const CGFloat mid = (Sector(i) == Sector::Up ? -0.5 : Sector(i) == Sector::Right ? 0.0
                                 : Sector(i) == Sector::Down ? 0.5 : 1.0) * M_PI;
            const CGFloat a0 = mid - M_PI_4 + gapAngle, a1 = mid + M_PI_4 - gapAngle;
            UIBezierPath* path = [UIBezierPath bezierPathWithArcCenter:r->centre radius:outer startAngle:a0 endAngle:a1 clockwise:YES];
            [path addArcWithCenter:r->centre radius:inner startAngle:a1 endAngle:a0 clockwise:NO];
            [path closePath];
            p.arc.path = path.CGPath;
            const CGFloat along = (inner + outer) * 0.5;
            const CGPoint at = CGPointMake(r->centre.x + std::cos(mid) * along, r->centre.y + std::sin(mid) * along);
            const bool side = Sector(i) == Sector::Left || Sector(i) == Sector::Right;
            const CGFloat size = std::clamp<CGFloat>(r->radius * 0.25, 9.5, 13.0);
            p.fitAt = at;
            p.fitWidth = side ? (outer - inner) + 4 : outer * 1.05;
            p.fitSize = size;
            FitText(p.attack, p.fitAt, p.fitWidth, p.fitSize);
        }
    }
    _editBanner.fontSize = 13;
    _editBanner.frame = CGRectMake(w * 0.12, top + shoulder + 14, w * 0.76, 22);
    [CATransaction commit];
    [self drawState];
}

- (void)showLayout
{
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    for (Control& c : _controls)
    {
        const bool on = [self visible:c];
        c.shape.hidden = c.text.hidden = !on;
        if (c.word) c.word.hidden = c.defWord.hidden = !on;
        if (!on) c.owner = nil;
        // In EDIT, what the player hid shows faintly, to be shown again.
        const float faint = _editing && [self hiddenByPlayer:c.label] ? 0.35f : 1.0f;
        c.shape.opacity = c.text.opacity = faint;
        if (c.word) c.word.opacity = c.defWord.opacity = faint;
    }
    if (Control* c = [self control:"PAD"]) Put(c->text, ios::l10n::Tr(_fullPad ? "GEST" : "PAD"));
    if (Control* c = [self control:"LOCK"]) Put(c->text, ios::l10n::Tr(_stickFixed ? "LOCKED" : "LOCK"));
    if (Control* c = [self control:"EDIT"]) Put(c->text, ios::l10n::Tr(_editing ? "DONE" : "EDIT"));
    for (Radial* r : { &_shoot, &_through, &_pass })
    {
        const bool hiddenByPlayer = [self hiddenByPlayer:r->label];
        const bool off = _fullPad || (hiddenByPlayer && !_editing);
        r->shape.hidden = r->text.hidden = r->sub.hidden = off;
        const float faint = _editing && hiddenByPlayer ? 0.35f : 1.0f;
        r->shape.opacity = r->text.opacity = r->sub.opacity = faint;
        if (off) [self dropRadial:*r];
    }
    _finderText.hidden = !_finder;
    self.alpha = _editing ? 1.0 : _opacity;
    // Hidden in EDIT with a double tap on its handle: no skill area at all.
    const bool skillOff = _placed.count("SKILLS") && _placed["SKILLS"].hidden;
    _skillOutline.hidden = _skillText.hidden = _fullPad || (skillOff && !_editing);
    _editBanner.hidden = !_editing;
    [CATransaction commit];
}

- (Control*)controlAt:(CGPoint)p
{
    Control* best = nullptr;
    CGFloat bestDistance = 0;
    for (Control& c : _controls)
    {
        if (![self visible:c]) continue;
        const CGFloat d = std::hypot(p.x - c.centre.x, p.y - c.centre.y);
        if (d <= c.radius * 1.35 && (!best || d < bestDistance)) { best = &c; bestDistance = d; }
    }
    return best;
}

- (Radial*)radialAt:(CGPoint)p
{
    if (_fullPad) return nullptr;
    Radial* best = nullptr;
    CGFloat bestDistance = 0;
    for (Radial* r : { &_shoot, &_through, &_pass })
    {
        if (!_editing && [self hiddenByPlayer:r->label]) continue;
        const CGFloat d = std::hypot(p.x - r->centre.x, p.y - r->centre.y);
        if (d <= r->radius * 1.3 && (!best || d < bestDistance)) { best = r; bestDistance = d; }
    }
    return best;
}

// ---- SHOOT and PASS ------------------------------------------------------------
- (void)decide:(Radial&)r sector:(Sector)sector at:(double)now
{
    r.decided = true;
    // A swipe a button has no option for is a plain press.
    Gesture g = [self option:r.kind sector:sector];
    if (!g.exists || [self deadLayout])
    {
        sector = Sector::None;
        g = [self option:r.kind sector:sector];
    }
    r.sector = sector;
    r.gesture = g;
    if (_manual) r.gesture.modifiers.Add(g_roles.manual);
    const Press& m = r.gesture.modifiers;
    r.modifiersFrom = now;
    double t = now + ((m.buttons || m.lt || m.rt) ? kLead : 0.0);
    for (int i = 0; i < r.gesture.tapsBefore; i++)
    {
        Press tap = m;
        tap.buttons |= r.gesture.before[i];
        _pulses.push_back({ tap, t, t + kTap });
        t += kTap + kGap;
    }
    r.faceFrom = t;
    // One line a press, for checking that a touch became what it should.
    LOGI("touch: %s %s -> buttons %04X%s%s, face %04X after %d tap(s), at %+.0f ms", r.label,
         sector == Sector::None ? "tap" : sector == Sector::Up ? "up" : sector == Sector::Down ? "down"
                                    : sector == Sector::Left ? "left" : "right",
         unsigned(m.buttons), m.lt ? " LT" : "", m.rt ? " RT" : "", unsigned(r.gesture.face),
         r.gesture.tapsBefore, (now - r.began) * 1000.0);
}

- (void)releaseRadial:(Radial&)r at:(double)now
{
    if (!r.decided) [self decide:r sector:Sector::None at:now];
    // What was still to be held goes on as pulses, so a quick tap still
    // reaches the game as a whole press.
    const double end = std::max(now, r.faceFrom + kMinHold);
    // The kick taken (or the wall's press let go): open play again shortly.
    if (_sit != Sit::Play && r.gesture.face) _sitEndAt = end + 0.6;
    _pulses.push_back({ r.gesture.modifiers, r.modifiersFrom, end });
    Press face;
    face.buttons = r.gesture.face;
    _pulses.push_back({ face, r.faceFrom, end });
    double t = end + kGap;
    for (int i = 0; i < r.gesture.tapsAfter; i++)
    {
        _pulses.push_back({ face, t, t + kTap });
        t += kTap + kGap;
    }
    [self dropRadial:r];
}

- (void)dropRadial:(Radial&)r
{
    r.owner = nil;
    r.decided = false;
    r.sector = Sector::None;
}

- (Press)heldBy:(const Radial&)r at:(double)now
{
    Press p;
    if (!r.owner || !r.decided) return p;
    if (now >= r.modifiersFrom) p.Add(r.gesture.modifiers);
    if (now >= r.faceFrom) p.buttons |= r.gesture.face;
    return p;
}

// ---- once a display frame ----------------------------------------------------
- (void)tick
{
    if (self.hidden) return;
    const double now = Now();
    bool changed = false;
    for (Radial* r : { &_shoot, &_through, &_pass })
        if (r->owner && !r->decided && now - r->began >= _decide)
        {
            [self decide:*r sector:Sector::None at:now];
            changed = true;
        }
    if (_sitEndAt > 0 && now >= _sitEndAt) [self setSit:Sit::Play];
    [self send:now];
    // Who has the ball, a few times a second (finder.h): the labels follow.
    if (_autoLabels && ++_possessionTicks % 6 == 0)
    {
        const int who = ios::possession::Mine(_home);
        if (who != _possession)
        {
            _possession = who;
            [self relabel];
            [self layOut];
        }
    }
    if (_finder && now - _finderShown > 0.5)
    {
        _finderShown = now;
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        _finderText.string = @(ios::finder::Status().c_str());
        [CATransaction commit];
    }
    _pulses.erase(std::remove_if(_pulses.begin(), _pulses.end(),
                                 [now](const Pulse& p) { return p.to <= now; }),
                  _pulses.end());
    if (changed) [self drawState];
}

- (void)send:(double)now
{
    Pad pad;
    if (_editing)
    {
        android::input::SetTouchPad(pad);
        return;
    }
    Press press;
    bool sprint = false;
    for (const Control& c : _controls)
        if (c.owner && c.action == Action::Press) press.Add(c.press);
    press.Add([self heldBy:_shoot at:now]);
    press.Add([self heldBy:_through at:now]);   // (missing before build 38: THROUGH only pressed once let go)
    press.Add([self heldBy:_pass at:now]);
    for (const Pulse& p : _pulses)
        if (now >= p.from && now < p.to) press.Add(p.press);

    if (_stickTouch)
    {
        CGFloat dx = (_stickAt.x - _stickOrigin.x) / _stickRadius;
        CGFloat dy = (_stickAt.y - _stickOrigin.y) / _stickRadius;
        const CGFloat length = std::hypot(dx, dy);
        // Pushed past the rim: sprint, so no shoulder button is needed.
        sprint = !_fullPad && length > 1.08;
        if (length > 1.0) { dx /= length; dy /= length; }
        // Up the screen is up on the stick: XInput's Y grows upwards.
        pad.leftX = int16_t(std::lround(std::clamp(dx, -1.0, 1.0) * 32767.0));
        pad.leftY = int16_t(std::lround(std::clamp(-dy, -1.0, 1.0) * 32767.0));
    }
    if (_skillTouch)
    {
        // The swipe's direction, full deflection once it is a swipe at all.
        const CGFloat dx = _skillAt.x - _skillOrigin.x, dy = _skillAt.y - _skillOrigin.y;
        const CGFloat length = std::hypot(dx, dy);
        if (length >= 14)
        {
            const CGFloat k = std::min<CGFloat>(1.0, length / _skillReach) / length;
            pad.rightX = int16_t(std::lround(std::clamp(dx * k, -1.0, 1.0) * 32767.0));
            pad.rightY = int16_t(std::lround(std::clamp(-dy * k, -1.0, 1.0) * 32767.0));
        }
        // At our own dead ball the swipe is the off-the-ball controls (modifier
        // + right stick in the control box).
        if (_skillWithLB || (_sit != Sit::Play && !_sitDefend)) press.Add(g_roles.modifier);
    }
    if (sprint) press.Add(g_roles.sprint);
    pad.buttons = press.buttons;
    pad.leftTrigger = press.lt ? 255 : 0;
    pad.rightTrigger = press.rt ? 255 : 0;
    android::input::SetTouchPad(pad);
}

- (void)drawState
{
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    const bool dead = [self deadLayout];
    for (Control& c : _controls)
    {
        const bool active = (c.action == Action::Situation && c.code == int(_sit)) || (c.action == Action::Slot && c.code == _slot) ||
                            (c.action == Action::StickLock && _stickFixed);
        c.shape.fillColor = c.owner ? Held()
                          : active ? [UIColor colorWithRed:0.95 green:0.7 blue:0.15 alpha:0.8].CGColor
                          : (c.attackIn || c.defendIn) ? [UIColor colorWithRed:0.35 green:0.28 blue:0.05 alpha:0.6].CGColor
                          : Idle();
        const bool picked = _editing && _selected == c.label;
        c.shape.strokeColor = picked ? Picked() : ControlRim(c.label);
        c.shape.lineWidth = picked ? 3 : 2;
        if (c.word && !picked)
        {
            // The full pad's buttons look lit: a dark fill tinted with the
            // button's colour and a soft glow round the rim, both brighter
            // while held.
            CGFloat red = 1, green = 1, blue = 1, alpha = 1;
            [[UIColor colorWithCGColor:ControlRim(c.label)] getRed:&red green:&green blue:&blue alpha:&alpha];
            const bool held = c.owner != nil;
            c.shape.fillColor = held ? [UIColor colorWithRed:red green:green blue:blue alpha:0.55].CGColor
                                     : [UIColor colorWithRed:red * 0.16 green:green * 0.16 blue:blue * 0.16 alpha:0.6].CGColor;
            c.shape.lineWidth = held ? 3 : 2.5;
            c.shape.shadowColor = ControlRim(c.label);
            c.shape.shadowOffset = CGSizeZero;
            c.shape.shadowOpacity = held ? 0.95f : 0.5f;
            c.shape.shadowRadius = held ? 10 : 5;
        }
        else if (c.word)
            c.shape.shadowOpacity = 0;
    }
    for (Radial* r : { &_shoot, &_through, &_pass })
    {
        r->shape.fillColor = r->owner ? Held() : Idle();
        const bool picked = _editing && _selected == r->label;
        r->shape.strokeColor = picked ? Picked() : Rim();
        r->shape.lineWidth = picked ? 3 : 2;
        // The ring is open while the thumb is down, the chosen option in red.
        const bool open = r->owner != nil;
        for (int i = 0; i < kSectors; i++)
        {
            Pill& p = r->pills[i];
            // Held: the ring in full. Otherwise, with Always show swipe rings,
            // a faint one, so the options can be read before pressing.
            p.box.hidden = (!open && !(_ringAlways && !_editing)) || !p.used || dead || _fullPad;
            p.box.opacity = 1.0f;   // as solid as the buttons (Button opacity covers both)
            const bool hot = r->decided && r->sector == Sector(i);
            // Resting: the buttons' own fill; held: darker, so the ring reads
            // over the pitch; chosen: red.
            p.arc.fillColor = hot ? [UIColor colorWithRed:0.9 green:0.3 blue:0.2 alpha:0.92].CGColor
                            : open ? [UIColor colorWithWhite:0.08 alpha:0.82].CGColor
                                   : Idle();
            p.arc.strokeColor = hot ? [UIColor colorWithWhite:1.0 alpha:0.95].CGColor : Rim();
        }
        // A still press has no pill of its own: the button turns red.
    }
    // A fixed stick is always drawn, at rest in the middle; a floating one
    // only under the thumb.
    const bool showStick = _stickTouch || (_stickFixed && !_editing);
    _stickBase.hidden = _stickKnob.hidden = !showStick;
    if (showStick && !_stickTouch) _stickOrigin = _stickAt = _stickHome;
    if (showStick)
    {
        const CGFloat r = _stickRadius;
        _stickBase.path = [UIBezierPath bezierPathWithOvalInRect:CGRectMake(_stickOrigin.x - r, _stickOrigin.y - r, r * 2, r * 2)].CGPath;
        CGFloat dx = _stickAt.x - _stickOrigin.x, dy = _stickAt.y - _stickOrigin.y;
        const CGFloat length = std::hypot(dx, dy);
        const bool sprint = !_fullPad && length > r * 1.08;
        if (length > r) { dx *= r / length; dy *= r / length; }
        const CGFloat k = r * 0.42;
        _stickKnob.path = [UIBezierPath bezierPathWithOvalInRect:CGRectMake(_stickOrigin.x + dx - k, _stickOrigin.y + dy - k, k * 2, k * 2)].CGPath;
        _stickKnob.fillColor = sprint ? Held() : [UIColor colorWithWhite:1.0 alpha:0.55].CGColor;
    }
    // The skill swipe: a line from where it began, blue with LB held.
    _skillTrail.hidden = (_skillTouch == nil);
    if (_skillTouch)
    {
        UIBezierPath* line = [UIBezierPath bezierPath];
        [line moveToPoint:_skillOrigin];
        [line addLineToPoint:_skillAt];
        _skillTrail.path = line.CGPath;
        _skillTrail.strokeColor = (_skillWithLB ? [UIColor colorWithRed:0.55 green:0.8 blue:1.0 alpha:0.8]
                                                : [UIColor colorWithWhite:1.0 alpha:0.55]).CGColor;
    }
    _skillOutline.fillColor = [UIColor colorWithWhite:1.0 alpha:(_skillTouch ? 0.08 : 0.03)].CGColor;
    [CATransaction commit];
}

// ---- editing -----------------------------------------------------------------------
// The control, or radial, under a point, by its label.
- (const char*)itemAt:(CGPoint)p
{
    if (Radial* r = [self radialAt:p]) return r->label;
    if (Control* c = [self controlAt:p]) return c->label;
    return nullptr;
}

- (bool)centreOf:(const std::string&)label centre:(CGPoint&)centre
{
    for (Radial* r : { &_shoot, &_through, &_pass })
        if (label == r->label) { centre = r->centre; return true; }
    for (const Control& c : _controls)
        if (label == c.label) { centre = c.centre; return true; }
    return false;
}

- (void)setEditing:(bool)on
{
    _editing = on;
    _selected.clear();
    _dragTouch = nil;
    _pinchTouch = nil;
    if (!on) [self savePlacements];
    [self showLayout];
    [self drawState];
}

- (void)editBegan:(UITouch*)touch at:(CGPoint)p
{
    if (_dragTouch && !_pinchTouch && !_selected.empty())
    {
        // A second finger: pinch the selected control.
        _pinchTouch = touch;
        _pinchFrom = std::max<CGFloat>(20, std::hypot(p.x - [_dragTouch locationInView:self].x,
                                                       p.y - [_dragTouch locationInView:self].y));
        _pinchSizeFrom = _placed.count(_selected) ? _placed[_selected].size : 1.0;
        return;
    }
    const char* label = [self itemAt:p];
    if (!label) return;
    if (Control* c = [self control:label])
    {
        if (c->action == Action::Edit) { [self setEditing:false]; return; }
        if (c->action == Action::Grow || c->action == Action::Shrink)
        {
            // The selected control, a step bigger or smaller.
            if (!_selected.empty())
            {
                Placement& place = _placed[_selected];
                place.size = std::clamp<CGFloat>(place.size * (c->action == Action::Grow ? 1.1 : 1.0 / 1.1), 0.5, 2.5);
                [self savePlacements];
                [self layOut];
                [self drawState];
            }
            return;
        }
        if (c->action == Action::StickLock)
        {
            _stickFixed = !_stickFixed;
            [NSUserDefaults.standardUserDefaults setBool:_stickFixed forKey:@"stick_fixed"];
            LOGI("touch: the stick %s", _stickFixed ? "stays at its spot" : "follows the thumb");
            [self showLayout];
            [self drawState];
            return;
        }
        if (c->action == Action::Reset)
        {
            _placed.clear();
            [self savePlacements];
            [self layOut];
            return;
        }
    }
    // A double tap hides the control, or shows it again.
    NSString* name = @(label);
    const double now = Now();
    if ([_lastEditTap isEqualToString:name] && now - _lastEditTapAt < 0.35)
    {
        _placed[label].hidden = !_placed[label].hidden;
        _lastEditTap = nil;
        [self showLayout];
        [self drawState];
        return;
    }
    _lastEditTap = name;
    _lastEditTapAt = now;
    _selected = label;
    _dragTouch = touch;
    CGPoint centre = CGPointZero;
    [self centreOf:_selected centre:centre];
    _dragOffset = CGPointMake(centre.x - p.x, centre.y - p.y);
    [self drawState];
}

- (void)editMoved
{
    if (_selected.empty() || !_dragTouch) return;
    const CGSize size = self.bounds.size;
    Placement& place = _placed[_selected];
    if (_pinchTouch)
    {
        const CGPoint a = [_dragTouch locationInView:self], b = [_pinchTouch locationInView:self];
        place.size = std::clamp<CGFloat>(_pinchSizeFrom * std::hypot(a.x - b.x, a.y - b.y) / _pinchFrom, 0.5, 2.5);
    }
    else
    {
        const CGPoint p = [_dragTouch locationInView:self];
        place.x = std::clamp<CGFloat>((p.x + _dragOffset.x) / size.width, 0.02, 0.98);
        place.y = std::clamp<CGFloat>((p.y + _dragOffset.y) / size.height, 0.03, 0.97);
    }
    [self layOut];
}

- (void)editEnded:(UITouch*)touch
{
    if (touch == _pinchTouch) _pinchTouch = nil;
    if (touch == _dragTouch)
    {
        _dragTouch = nil;
        _pinchTouch = nil;
    }
}

// ---- touches -------------------------------------------------------------------
- (void)touchesBegan:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event
{
    const double now = Now();
    if (_editing)
    {
        for (UITouch* touch in touches) [self editBegan:touch at:[touch locationInView:self]];
        return;
    }
    const CGSize size = self.bounds.size;
    bool relayout = false;
    for (UITouch* touch in touches)
    {
        const CGPoint p = [touch locationInView:self];
        if (Radial* r = [self radialAt:p])
        {
            if (r->owner) LOGW("touch: %s is already held; a second finger on it is ignored", r->label);
            if (!r->owner)
            {
                r->owner = touch;
                r->start = p;
                r->began = now;
                r->decided = false;
                // Its ring over everything else while it is held.
                for (int i = 0; i < kSectors; i++) [self.layer addSublayer:r->pills[i].box];
            }
            continue;
        }
        if (Control* c = [self controlAt:p])
        {
            if (c->owner) continue;
            switch (c->action)
            {
            case Action::Press: c->owner = touch; break;
            case Action::Tactics: _tactics = !_tactics; relayout = true; break;
            case Action::FullPad: _fullPad = !_fullPad; _tactics = false; relayout = true; break;
            case Action::Edit:
                [self releaseAll];
                [self setEditing:true];
                return;
            case Action::Reset: case Action::Grow: case Action::Shrink: case Action::StickHome:
            case Action::StickLock: case Action::SkillArea: break;
            case Action::SetPiece: break;
            case Action::Slot:
                [self useSlot:c->code];
                [self showLayout];
                [self drawState];
                return;
            case Action::Situation:
                [self setSit:c->code == int(_sit) ? Sit::Play : Sit(c->code)];
                break;
            case Action::Side:
                _sitDefend = !_sitDefend;
                _sitEndAt = 0;
                [self relabel];
                [self layOut];
                relayout = true;
                break;
            case Action::Sequence:
                // ◀ to open the strategies, then the direction that picks one.
                _pulses.push_back({ c->press, now, now + 0.09 });
                _pulses.push_back({ c->then, now + 0.25, now + 0.34 });
                LOGI("touch: %s", c->label);
                break;
            case Action::Finder:
                if (c->code == 0xFF)
                {
                    ios::finder::Clear(ios::finder::kPossession);
                    ios::finder::Clear(ios::finder::kSituation);
                }
                else
                    ios::finder::Mark(ios::finder::Group(c->code >> 4), c->code & 0xF);
                c->shape.fillColor = Held();
                break;
            }
            continue;
        }
        if (!_fullPad && !(_placed.count("SKILLS") && _placed["SKILLS"].hidden) && CGRectContainsPoint(_skillArea, p))
        {
            if (!_skillTouch)
            {
                // A second touch soon after the last, near it, holds LB too:
                // a teammate's run.
                _skillTouch = touch;
                _skillOrigin = _skillAt = p;
                _skillWithLB = _skillLastEnd > 0 && now - _skillLastEnd < 0.3 &&
                               std::hypot(p.x - _skillLastAt.x, p.y - _skillLastAt.y) < 80;
            }
            continue;
        }
        if (p.x < size.width * 0.5)
        {
            // Anywhere else on the left half is the stick, centred under the thumb.
            if (!_stickTouch)
            {
                _stickTouch = touch;
                // Fixed: always from its spot; floating: under the thumb.
                _stickOrigin = _stickFixed ? _stickHome : p;
                _stickAt = p;
            }
        }
        else if (_fullPad && !_skillTouch)
        {
            // The full pad's right stick: the rest of the right half.
            _skillTouch = touch;
            _skillOrigin = _skillAt = p;
            _skillWithLB = false;
        }
    }
    if (relayout) [self showLayout];
    [self send:now];
    [self drawState];
}

- (void)touchesMoved:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event
{
    if (_editing)
    {
        [self editMoved];
        return;
    }
    const double now = Now();
    for (UITouch* touch in touches)
    {
        const CGPoint p = [touch locationInView:self];
        for (Radial* r : { &_shoot, &_through, &_pass })
        {
            if (r->owner != touch || r->decided) continue;
            const CGFloat dx = p.x - r->start.x, dy = p.y - r->start.y;
            if (std::hypot(dx, dy) >= std::max<CGFloat>(10.0, r->radius * _swipe))
                [self decide:*r sector:SectorOf(dx, dy) at:now];
        }
        if (touch == _stickTouch)
        {
            _stickAt = p;
            // A thumb that runs past the edge drags the centre with it, so
            // turning back responds at once.
            const CGFloat dx = _stickAt.x - _stickOrigin.x, dy = _stickAt.y - _stickOrigin.y;
            const CGFloat length = std::hypot(dx, dy), slack = _stickRadius * 1.25;
            if (length > slack && !_stickFixed)
            {
                _stickOrigin.x += dx * (length - slack) / length;
                _stickOrigin.y += dy * (length - slack) / length;
            }
        }
        if (touch == _skillTouch)
        {
            _skillAt = p;
            // The swipe is read from where it last turned, not where it
            // began, so a second flick the other way registers at once.
            const CGFloat dx = _skillAt.x - _skillOrigin.x, dy = _skillAt.y - _skillOrigin.y;
            const CGFloat length = std::hypot(dx, dy), slack = _skillReach * 1.2;
            if (length > slack)
            {
                _skillOrigin.x += dx * (length - slack) / length;
                _skillOrigin.y += dy * (length - slack) / length;
            }
        }
    }
    [self send:now];
    [self drawState];
}

- (void)releaseTouches:(NSSet<UITouch*>*)touches
{
    if (_editing)
    {
        for (UITouch* touch in touches) [self editEnded:touch];
        return;
    }
    const double now = Now();
    for (UITouch* touch in touches)
    {
        if (touch == _stickTouch) _stickTouch = nil;
        if (touch == _skillTouch)
        {
            _skillTouch = nil;
            _skillLastEnd = _skillWithLB ? -1 : now;   // a third tap does not chain
            _skillLastAt = _skillAt;
            _skillWithLB = false;
        }
        for (Radial* r : { &_shoot, &_through, &_pass })
            if (r->owner == touch) [self releaseRadial:*r at:now];
        for (Control& c : _controls)
            if (c.owner == touch) c.owner = nil;
    }
    [self send:now];
    [self drawState];
}

- (void)touchesEnded:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event { [self releaseTouches:touches]; }
- (void)touchesCancelled:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event { [self releaseTouches:touches]; }

- (void)releaseAll
{
    _stickTouch = nil;
    _skillTouch = nil;
    _skillWithLB = false;
    _pulses.clear();
    for (Control& c : _controls) c.owner = nil;
    [self dropRadial:_shoot];
    [self dropRadial:_through];
    [self dropRadial:_pass];
    android::input::SetTouchPad(Pad{});
}

- (void)setHidden:(BOOL)hidden
{
    [super setHidden:hidden];
    if (hidden)
    {
        if (_editing) [self setEditing:false];
        [self releaseAll];
        [self drawState];
    }
}
@end
#endif  // PES17_ANDROID && PES17_IOS
