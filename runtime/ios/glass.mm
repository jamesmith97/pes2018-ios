// See glass.h.
#import "glass.h"

UIColor* PESAccent(void) { return [UIColor colorWithRed:0.922 green:0.843 blue:0.651 alpha:1]; }
UIColor* PESGood(void) { return [UIColor colorWithRed:0.498 green:0.890 blue:0.647 alpha:1]; }
UIColor* PESInk(void) { return [UIColor colorWithRed:0.13 green:0.10 blue:0.04 alpha:1]; }

// The sheet of glass behind a view's content.
@interface PESGlassView : UIView
- (void)setTint:(UIColor*)tint;
@end

@implementation PESGlassView
{
    UIVisualEffectView* _glass;
    UIColor* _tint;
    // Before iOS 26: what the system's glass draws by itself.
    UIView* _fill;
    CAGradientLayer* _rim;
    CAShapeLayer* _rimShape;
}

- (instancetype)initWithFrame:(CGRect)frame
{
    if ((self = [super initWithFrame:frame])) {
        self.userInteractionEnabled = NO;
        self.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
        _glass = [[UIVisualEffectView alloc] initWithEffect:nil];
        [self addSubview:_glass];
        if (![self systemGlass]) {
            _glass.effect = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark];
            _fill = [UIView new];
            [_glass.contentView addSubview:_fill];
            _rim = [CAGradientLayer layer];
            _rim.colors = @[(id)[UIColor colorWithWhite:1 alpha:0.50].CGColor, (id)[UIColor colorWithWhite:1 alpha:0.10].CGColor,
                            (id)[UIColor colorWithWhite:1 alpha:0.24].CGColor];
            _rim.startPoint = CGPointMake(0.2, 0);
            _rim.endPoint = CGPointMake(0.8, 1);
            _rimShape = [CAShapeLayer layer];
            _rimShape.fillColor = nil;
            _rimShape.strokeColor = UIColor.blackColor.CGColor;
            _rimShape.lineWidth = 1;
            _rim.mask = _rimShape;
            [self.layer addSublayer:_rim];
        }
        [self setTint:nil];
    }
    return self;
}

- (BOOL)systemGlass
{
#if __IPHONE_OS_VERSION_MAX_ALLOWED >= 260000
    // The first betas of iOS 26 had no usable class, hence the second check.
    if (@available(iOS 26.0, *)) return NSClassFromString(@"UIGlassEffect") != nil;
#endif
    return NO;
}

- (void)setTint:(UIColor*)tint
{
    _tint = tint;
#if __IPHONE_OS_VERSION_MAX_ALLOWED >= 260000
    if (@available(iOS 26.0, *)) {
        if ([self systemGlass]) {
            UIGlassEffect* effect = [UIGlassEffect effectWithStyle:UIGlassEffectStyleRegular];
            effect.tintColor = tint;
            _glass.effect = effect;
        }
    }
#endif
    _fill.backgroundColor = tint ?: [UIColor colorWithWhite:1 alpha:0.05];
    [self setNeedsLayout];
}

- (void)layoutSubviews
{
    [super layoutSubviews];
    UIView* host = self.superview;
    if (host.subviews.firstObject != self) [host sendSubviewToBack:self];   // under a button's own title and picture
    const CGRect b = self.bounds;
    const CGFloat r = MIN(host.layer.cornerRadius, MIN(b.size.width, b.size.height) / 2.0);
    _glass.frame = b;
    BOOL shaped = NO;
#if __IPHONE_OS_VERSION_MAX_ALLOWED >= 260000
    if (@available(iOS 26.0, *)) {
        if ([self systemGlass]) {
            UICornerRadius* corner = [UICornerRadius fixedRadius:r];
            _glass.cornerConfiguration = [UICornerConfiguration configurationWithTopLeftRadius:corner topRightRadius:corner
                                                                              bottomLeftRadius:corner bottomRightRadius:corner];
            shaped = YES;
        }
    }
#endif
    if (!shaped) {
        _glass.layer.cornerRadius = r;
        _glass.layer.cornerCurve = kCACornerCurveContinuous;
        _glass.clipsToBounds = YES;
        _fill.frame = _glass.contentView.bounds;
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        _rim.frame = b;
        _rimShape.frame = b;
        _rimShape.path = [UIBezierPath bezierPathWithRoundedRect:CGRectInset(b, 0.5, 0.5) cornerRadius:MAX(0.0, r - 0.5)].CGPath;
        [CATransaction commit];
    }
    // Only a strong tint glows (PLAY, send): a veil over a card does not.
    CGFloat alpha = 0, brightness = 0;
    [_tint getHue:nil saturation:nil brightness:&brightness alpha:&alpha];
    const BOOL glow = _tint && brightness > 0.4 && alpha > 0.6;
    self.layer.shadowOpacity = glow ? 0.38f : 0.0f;
    if (glow) {
        self.layer.shadowColor = _tint.CGColor;
        self.layer.shadowRadius = 14;
        self.layer.shadowOffset = CGSizeMake(0, 5);
        self.layer.shadowPath = [UIBezierPath bezierPathWithRoundedRect:b cornerRadius:r].CGPath;
    }
}
@end

void PESGlass(UIView* view, UIColor* tint)
{
    view.backgroundColor = UIColor.clearColor;
    view.layer.borderWidth = 0;
    view.layer.shadowOpacity = 0;
    for (UIView* v in view.subviews)
        if ([v isKindOfClass:PESGlassView.class]) { [(PESGlassView*)v setTint:tint]; return; }
    PESGlassView* glass = [[PESGlassView alloc] initWithFrame:view.bounds];
    [glass setTint:tint];
    [view insertSubview:glass atIndex:0];
}

void PESGlassCard(UIView* view)
{
    PESGlass(view, [UIColor colorWithRed:0.03 green:0.06 blue:0.07 alpha:0.62]);
}

void PESGlassPage(UIView* page, UIImage* picture)
{
    page.backgroundColor = [UIColor colorWithRed:0.020 green:0.042 blue:0.048 alpha:1];
    if (!picture) return;
    UIImageView* back = [[UIImageView alloc] initWithImage:picture];
    back.contentMode = UIViewContentModeScaleAspectFill;
    back.clipsToBounds = YES;
    UIVisualEffectView* blur = [[UIVisualEffectView alloc]
        initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemMaterialDark]];
    UIView* veil = [UIView new];
    veil.backgroundColor = [UIColor colorWithRed:0.010 green:0.030 blue:0.035 alpha:0.45];
    NSInteger at = 0;
    for (UIView* v in @[back, blur, veil]) {
        v.frame = page.bounds;
        v.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        v.userInteractionEnabled = NO;
        [page insertSubview:v atIndex:at++];
    }
}

@interface PESShadeView : UIView
@end
@implementation PESShadeView
+ (Class)layerClass { return CAGradientLayer.class; }
@end

UIView* PESShade(void)
{
    PESShadeView* shade = [PESShadeView new];
    shade.userInteractionEnabled = NO;
    CAGradientLayer* layer = (CAGradientLayer*)shade.layer;
    layer.colors = @[(id)[UIColor colorWithWhite:0 alpha:0.58].CGColor, (id)[UIColor colorWithWhite:0 alpha:0.0].CGColor];
    layer.startPoint = CGPointMake(0, 0.5);
    layer.endPoint = CGPointMake(0.64, 0.5);
    return shade;
}

NSString* PESPlain(NSString* title)
{
    const NSRange space = [title rangeOfString:@" "];
    if (space.location == NSNotFound || space.location == 0 || space.location > 3) return title;
    return [[title substringFromIndex:space.location] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
}

void PESSymbol(UIButton* button, NSString* name, UIColor* colour)
{
    [button setImage:[UIImage systemImageNamed:name] forState:UIControlStateNormal];
    button.tintColor = colour;
    const BOOL alone = [button titleForState:UIControlStateNormal].length == 0;
    const CGFloat gap = alone ? 0.0 : 3.5;
    button.imageEdgeInsets = UIEdgeInsetsMake(0, -gap, 0, gap);
    button.titleEdgeInsets = UIEdgeInsetsMake(0, gap, 0, -gap);
    button.contentEdgeInsets = alone ? UIEdgeInsetsZero : UIEdgeInsetsMake(0, 6 + gap, 0, 6 + gap);
}

void PESSymbolSize(UIButton* button, CGFloat points)
{
    [button setPreferredSymbolConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:points
                                                                                            weight:UIImageSymbolWeightSemibold]
                            forImageInState:UIControlStateNormal];
}

@implementation PESStatusList
{
    NSArray<NSArray*>* _rows;
    CGFloat _scale;
    NSMutableArray<NSArray<UIView*>*>* _views;   // symbol, name, value, hairline
}

- (void)show:(NSArray<NSArray*>*)rows scale:(CGFloat)scale
{
    if (scale == _scale && [rows isEqualToArray:_rows]) return;
    _rows = [rows copy];
    _scale = scale;
    if (!_views) _views = [NSMutableArray array];
    while (_views.count < rows.count) {
        UIImageView* symbol = [UIImageView new];
        symbol.contentMode = UIViewContentModeCenter;
        symbol.tintColor = PESAccent();
        UILabel* name = [UILabel new];
        name.textColor = [UIColor colorWithWhite:0.96 alpha:1];
        UILabel* value = [UILabel new];
        value.textAlignment = NSTextAlignmentRight;
        value.adjustsFontSizeToFitWidth = YES;
        value.minimumScaleFactor = 0.65;
        UIView* line = [UIView new];
        line.backgroundColor = [UIColor colorWithWhite:1 alpha:0.13];
        NSArray<UIView*>* made = @[symbol, name, value, line];
        for (UIView* v in made) [self addSubview:v];
        [_views addObject:made];
    }
    const CGFloat size = MAX(10.0, 12.5 * scale);
    UIImageSymbolConfiguration* config = [UIImageSymbolConfiguration configurationWithPointSize:size weight:UIImageSymbolWeightMedium];
    [_views enumerateObjectsUsingBlock:^(NSArray<UIView*>* v, NSUInteger i, BOOL*) {
        const BOOL used = i < rows.count;
        for (UIView* one in v) one.hidden = !used;
        if (!used) return;
        ((UIImageView*)v[0]).image = [UIImage systemImageNamed:rows[i][0] withConfiguration:config];
        UILabel* name = (UILabel*)v[1];
        UILabel* value = (UILabel*)v[2];
        name.text = rows[i][1];
        name.font = [UIFont systemFontOfSize:size weight:UIFontWeightMedium];
        value.text = rows[i][2];
        value.textColor = rows[i][3];
        value.font = [UIFont systemFontOfSize:size weight:UIFontWeightSemibold];
        v[3].hidden = i + 1 >= rows.count;
    }];
    [self setNeedsLayout];
}

- (void)layoutSubviews
{
    [super layoutSubviews];
    if (!_rows.count) return;
    const CGFloat w = self.bounds.size.width;
    const CGFloat rowH = MIN(40.0 * _scale, self.bounds.size.height / CGFloat(_rows.count));
    const CGFloat icon = 18.0 * _scale, gap = 9.0 * _scale;
    const CGFloat hair = 1.0 / MAX(1.0, self.traitCollection.displayScale);
    for (NSUInteger i = 0; i < _rows.count && i < _views.count; ++i) {
        const CGFloat y = rowH * CGFloat(i);
        UILabel* name = (UILabel*)_views[i][1];
        const CGFloat nameW = MIN(w * 0.55, ceil([name sizeThatFits:CGSizeMake(w, rowH)].width));
        _views[i][0].frame = CGRectMake(0, y, icon, rowH);
        name.frame = CGRectMake(icon + gap, y, nameW, rowH);
        const CGFloat x = icon + gap + nameW + gap;
        _views[i][2].frame = CGRectMake(x, y, MAX(0.0, w - x), rowH);
        _views[i][3].frame = CGRectMake(0, y + rowH - hair, w, hair);
    }
}
@end
