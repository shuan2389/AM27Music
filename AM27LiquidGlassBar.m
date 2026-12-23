//
//  AM27LiquidGlassBar.m
//  AM27 Music — iPadOS 26 Apple Music style Liquid Glass floating mini-player bar.
//
//  Pure UIKit simulation for iPadOS 16.4.1 (no UIGlassEffect / GlassEffectContainer).
//  Every numeric value lives in AM27LiquidGlassConfig.h.
//

#import "AM27LiquidGlassBar.h"
#import "AM27LiquidGlassConfig.h"
#import "AM27Common.h"
#import <MediaPlayer/MediaPlayer.h>
#import <AVKit/AVKit.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <math.h>

static char kAM27LGBarKey;
static char kAM27LGHiddenByBarKey;
static char kAM27LGHostOrigKey;
static char kAM27LGHostHiddenByBarKey;
static char kAM27LGAncestorBackdropKey;

static void AM27LGTuneBackdropRadius(UIVisualEffectView *fx, CGFloat radius);

#pragma mark - Small helpers

static UIColor *AM27LGWhite(CGFloat alpha) {
    return [UIColor colorWithWhite:1.0 alpha:alpha];
}
static UIColor *AM27LGBlack(CGFloat alpha) {
    return [UIColor colorWithWhite:0.0 alpha:alpha];
}
static BOOL AM27LGIsDark(UITraitCollection *tc) {
    return tc.userInterfaceStyle == UIUserInterfaceStyleDark;
}

static UIViewController *AM27LGViewControllerForView(UIView *v) {
    UIResponder *r = v ? v.nextResponder : nil;
    NSInteger depth = 0;
    while (r && depth++ < 32) {
        if ([r isKindOfClass:[UIViewController class]]) return (UIViewController *)r;
        r = r.nextResponder;
    }
    return nil;
}

static id AM27LGKVC(id obj, NSString *key) {
    if (!obj || key.length == 0) return nil;
    @try { return [obj valueForKey:key]; } @catch (NSException *e) { return nil; }
}

static UIImage *AM27LGImageFromLayer(CALayer *l, NSInteger depth) {
    if (!l || depth > 5) return nil;
    @try {
        id contents = l.contents;
        if (contents && CFGetTypeID((__bridge CFTypeRef)contents) == CGImageGetTypeID()) {
            return [UIImage imageWithCGImage:(__bridge CGImageRef)contents];
        }
    } @catch (NSException *e) { (void)e; }
    @try {
        for (CALayer *sub in l.sublayers) {
            UIImage *img = AM27LGImageFromLayer(sub, depth + 1);
            if (img) return img;
        }
    } @catch (NSException *e) { (void)e; }
    return nil;
}

/// Extract the actual cover from Music's own mini-player artwork view. Never falls back to
/// random button image views (the old largest-UIImageView heuristic picked reverseButton's
/// icon and showed a giant backward glyph instead of the album cover).
static UIImage *AM27LGImageFromArtworkView(UIView *v, NSInteger depth) {
    if (!v || depth > 5) return nil;
    if ([v isKindOfClass:[UIImageView class]]) {
        UIImage *img = ((UIImageView *)v).image;
        if (img) return img;
    }
    UIImage *layerImg = AM27LGImageFromLayer(v.layer, 0);
    if (layerImg) return layerImg;
    for (UIView *sub in v.subviews) {
        UIImage *img = AM27LGImageFromArtworkView(sub, depth + 1);
        if (img) return img;
    }
    return nil;
}

static BOOL AM27LGViewInsideControl(UIView *v) {
    UIView *p = v.superview;
    NSInteger depth = 0;
    while (p && depth++ < 8) {
        if ([p isKindOfClass:[UIControl class]]) return YES;
        p = p.superview;
    }
    return NO;
}

#pragma mark - Press-scale button

@interface AM27LGButton : UIButton
@end
@implementation AM27LGButton
- (void)am27lg_press:(BOOL)pressed {
    if (UIAccessibilityIsReduceMotionEnabled()) return;
    CGFloat s = pressed ? AM27LG_PRESS_SCALE : 1.0;
    [UIView animateWithDuration:AM27LG_PRESS_DURATION delay:0
                        options:UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionCurveEaseOut
                     animations:^{ self.transform = CGAffineTransformMakeScale(s, s); }
                     completion:nil];
}
- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [super touchesBegan:touches withEvent:event];
    [self am27lg_press:YES];
}
- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [super touchesEnded:touches withEvent:event];
    [self am27lg_press:NO];
}
- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [super touchesCancelled:touches withEvent:event];
    [self am27lg_press:NO];
}
@end

#pragma mark - Progress view (24 pt hit area, 3 pt track)

@interface AM27LGProgressView : UIView
@property (nonatomic, strong) UIView *trackView;
@property (nonatomic, strong) UIView *fillView;
@property (nonatomic, assign) CGFloat progress;
@property (nonatomic, copy) void (^onSeek)(CGFloat progress, BOOL ended);
@end
@implementation AM27LGProgressView
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = [UIColor clearColor];
        self.userInteractionEnabled = YES;
        _trackView = [[UIView alloc] init];
        _trackView.userInteractionEnabled = NO;
        _trackView.backgroundColor = AM27LGWhite(AM27LG_PROGRESS_TRACK_ALPHA);
        _trackView.layer.cornerRadius = AM27LG_PROGRESS_RADIUS;
        _trackView.layer.cornerCurve = kCACornerCurveContinuous;
        _trackView.clipsToBounds = YES;
        [self addSubview:_trackView];
        _fillView = [[UIView alloc] init];
        _fillView.userInteractionEnabled = NO;
        _fillView.backgroundColor = AM27LGWhite(AM27LG_PROGRESS_FILL_ALPHA);
        _fillView.layer.cornerRadius = AM27LG_PROGRESS_RADIUS;
        _fillView.layer.cornerCurve = kCACornerCurveContinuous;
        [_trackView addSubview:_fillView];
        UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handlePan:)];
        [self addGestureRecognizer:pan];
    }
    return self;
}
- (void)setProgress:(CGFloat)progress {
    _progress = MIN(1.0, MAX(0.0, progress));
    [self setNeedsLayout];
}
- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat h = AM27LG_PROGRESS_HEIGHT;
    CGFloat y = (self.bounds.size.height - h) * 0.5;
    self.trackView.frame = CGRectMake(0.0, y, self.bounds.size.width, h);
    CGFloat fw = self.trackView.bounds.size.width * self.progress;
    self.fillView.frame = CGRectMake(0.0, 0.0, fw, h);
}
- (void)handlePan:(UIPanGestureRecognizer *)pan {
    CGPoint p = [pan locationInView:self];
    CGFloat ratio = MIN(1.0, MAX(0.0, p.x / MAX(1.0, self.bounds.size.width)));
    self.progress = ratio;
    BOOL ended = (pan.state == UIGestureRecognizerStateEnded || pan.state == UIGestureRecognizerStateCancelled);
    if (self.onSeek) self.onSeek(ratio, ended);
}
@end

#pragma mark - Bar implementation

@interface AM27LiquidGlassBar () {
    BOOL _hasProgress;
    BOOL _seeking;
    BOOL _isPlaying;
    NSString *_currentTitle;
    NSString *_currentSubtitle;
    double _duration;
    double _elapsed;
    double _rate;
    double _lastRawElapsed;
    CFAbsoluteTime _lastSync;
    CFAbsoluteTime _lastTick;
    BOOL _backdropTuned;
    BOOL _manualPlaying;
    CFAbsoluteTime _manualPlayingUntil;
    BOOL _loggedPlayState;
    BOOL _hasRealArtwork;
    NSInteger _lastLoggedPlaying;
    BOOL _glassBackendNative;
    BOOL _glassBackendCustom;
}
@property (nonatomic, strong) UIView *shadowLargeView;
@property (nonatomic, strong) UIView *shadowSmallView;
@property (nonatomic, strong) UIView *contentView;
@property (nonatomic, strong) UIVisualEffectView *blurView;
@property (nonatomic, strong) UIView *tintView;
@property (nonatomic, strong) CAGradientLayer *tintGradientLayer;
@property (nonatomic, strong) CAGradientLayer *topHighlightLayer;
@property (nonatomic, strong) CAGradientLayer *bottomReflectionLayer;
@property (nonatomic, strong) CAShapeLayer *innerHighlightLayer;
@property (nonatomic, strong) CAGradientLayer *refractionRimLayer;
@property (nonatomic, strong) CAShapeLayer *refractionRimMask;
@property (nonatomic, strong) CAGradientLayer *borderGradientLayer;
@property (nonatomic, strong) CAShapeLayer *borderMaskLayer;

@property (nonatomic, strong) UIView *artworkWrapView;
@property (nonatomic, strong) UIImageView *artworkView;
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UILabel *subtitleLabel;
@property (nonatomic, strong) AM27LGProgressView *progressView;

@property (nonatomic, strong) AM27LGButton *prevButton;
@property (nonatomic, strong) AM27LGButton *playButton;
@property (nonatomic, strong) AM27LGButton *nextButton;
@property (nonatomic, strong) AM27LGButton *lyricsButton;
@property (nonatomic, strong) AM27LGButton *queueButton;
@property (nonatomic, strong) AVRoutePickerView *airplayView;

@property (nonatomic, weak) UIControl *nativePlayButton;
@property (nonatomic, weak) UIControl *nativePrevButton;
@property (nonatomic, weak) UIControl *nativeNextButton;
@property (nonatomic, weak) UIControl *nativeLyricsButton;
@property (nonatomic, weak) UIControl *nativeQueueButton;
@property (nonatomic, weak) UIControl *nativeExpandButton;
@property (nonatomic, weak) UISlider *nativeProgressSlider;
@property (nonatomic, weak) UILabel *nativeTitleLabel;
@property (nonatomic, weak) UILabel *nativeSubtitleLabel;
@property (nonatomic, weak) UIView *nativeArtworkView;

@property (nonatomic, strong) NSTimer *timer;
@property (nonatomic, assign) BOOL stopped;
- (void)reassertNativeHidden;
- (void)restoreNativeHidden;
- (void)am27lg_deferBringToFrontInWindow:(UIView *)window;
- (void)am27lg_applyNativeBackdropClear:(BOOL)clear;
- (BOOL)am27lg_inferPlaying;
- (void)am27lg_applyArtwork:(UIImage *)art;
- (void)am27lg_triggerControl:(UIControl *)c;
- (void)am27lg_runPlayerCommand:(void (^)(MPMusicPlayerController *p))command;
- (void)am27lg_openNowPlayingThenFind:(NSString *)kind;
- (BOOL)am27lg_presentNowPlaying;
- (BOOL)am27lg_findAndTapControlFor:(NSString *)kind;
- (void)scheduleRefreshAfter:(NSTimeInterval)delay;
- (void)tryExpandNative;
@end

@implementation AM27LiquidGlassBar

- (instancetype)initWithHostView:(UIView *)hostView {
    self = [super initWithFrame:CGRectZero];
    if (self) {
        _hostView = hostView;
        self.backgroundColor = [UIColor clearColor];
        self.opaque = NO;
        self.clipsToBounds = NO;
        self.userInteractionEnabled = YES;
        self.isAccessibilityElement = NO;
        self.layer.masksToBounds = NO;
        [self buildViews];
        [self updateTheme];
        [self updateAccessibility];
        [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(nowPlayingChanged:)
                                                     name:MPMusicPlayerControllerNowPlayingItemDidChangeNotification object:nil];
        [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(nowPlayingChanged:)
                                                     name:MPMusicPlayerControllerPlaybackStateDidChangeNotification object:nil];
        UISwipeGestureRecognizer *swipe = [[UISwipeGestureRecognizer alloc] initWithTarget:self action:@selector(handleSwipeUp:)];
        swipe.direction = UISwipeGestureRecognizerDirectionUp;
        [self addGestureRecognizer:swipe];
    }
    return self;
}

- (void)dealloc {
    [self stop];
    [self am27lg_applyNativeBackdropClear:NO];
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)buildViews {
    // Two shadow backers (large 0/8/24 + small 0/1/2), behind the clipped glass content.
    self.shadowLargeView = [[UIView alloc] initWithFrame:CGRectZero];
    self.shadowLargeView.backgroundColor = [UIColor clearColor];
    self.shadowLargeView.userInteractionEnabled = NO;
    self.shadowLargeView.layer.shadowColor = [UIColor blackColor].CGColor;
    [self addSubview:self.shadowLargeView];
    self.shadowSmallView = [[UIView alloc] initWithFrame:CGRectZero];
    self.shadowSmallView.backgroundColor = [UIColor clearColor];
    self.shadowSmallView.userInteractionEnabled = NO;
    self.shadowSmallView.layer.shadowColor = [UIColor blackColor].CGColor;
    [self addSubview:self.shadowSmallView];

    self.contentView = [[UIView alloc] initWithFrame:CGRectZero];
    self.contentView.backgroundColor = [UIColor clearColor];
    self.contentView.userInteractionEnabled = NO;
    self.contentView.clipsToBounds = YES;
    self.contentView.layer.cornerRadius = AM27LG_CORNER_RADIUS;
    self.contentView.layer.cornerCurve = kCACornerCurveContinuous;
    [self addSubview:self.contentView];

    self.blurView = [[UIVisualEffectView alloc] initWithEffect:[self makeBlurEffect]];
    self.blurView.userInteractionEnabled = NO;
    self.blurView.frame = self.contentView.bounds;
    self.blurView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self.contentView addSubview:self.blurView];
    AM27LGTuneBackdropRadius(self.blurView, AM27LG_BLUR_RADIUS);

    self.tintView = [[UIView alloc] initWithFrame:self.contentView.bounds];
    self.tintView.backgroundColor = [UIColor clearColor];
    self.tintView.userInteractionEnabled = NO;
    self.tintView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.tintGradientLayer = [CAGradientLayer layer];
    self.tintGradientLayer.startPoint = CGPointMake(0.5, 0.0);
    self.tintGradientLayer.endPoint = CGPointMake(0.5, 1.0);
    [self.tintView.layer addSublayer:self.tintGradientLayer];
    [self.contentView addSubview:self.tintView];

    self.topHighlightLayer = [CAGradientLayer layer];
    self.topHighlightLayer.startPoint = CGPointMake(0.5, 0.0);
    self.topHighlightLayer.endPoint = CGPointMake(0.5, 1.0);
    [self.contentView.layer addSublayer:self.topHighlightLayer];
    self.bottomReflectionLayer = [CAGradientLayer layer];
    self.bottomReflectionLayer.startPoint = CGPointMake(0.5, 0.0);
    self.bottomReflectionLayer.endPoint = CGPointMake(0.5, 1.0);
    [self.contentView.layer addSublayer:self.bottomReflectionLayer];
    self.innerHighlightLayer = [CAShapeLayer layer];
    self.innerHighlightLayer.fillColor = [UIColor clearColor].CGColor;
    self.innerHighlightLayer.lineWidth = 1.0;
    [self.contentView.layer addSublayer:self.innerHighlightLayer];

    // v0.9.19: faux lens bevel — a bright refracted band just inside the rim, strongest on the
    // top-left key-light side and fading around the glass edge (the optical signature of
    // Liquid Glass on iPadOS 26, synthesised here for iPadOS 16.4.1).
    self.refractionRimLayer = [CAGradientLayer layer];
    self.refractionRimLayer.startPoint = CGPointMake(0.0, 0.0);
    self.refractionRimLayer.endPoint = CGPointMake(1.0, 1.0);
    self.refractionRimMask = [CAShapeLayer layer];
    self.refractionRimMask.fillColor = [UIColor clearColor].CGColor;
    self.refractionRimMask.strokeColor = [UIColor whiteColor].CGColor;
    self.refractionRimMask.lineWidth = AM27LG_REFRACTION_WIDTH;
    self.refractionRimLayer.mask = self.refractionRimMask;
    [self.contentView.layer addSublayer:self.refractionRimLayer];

    self.borderGradientLayer = [CAGradientLayer layer];
    self.borderGradientLayer.startPoint = CGPointMake(0.5, 0.0);
    self.borderGradientLayer.endPoint = CGPointMake(0.5, 1.0);
    self.borderMaskLayer = [CAShapeLayer layer];
    self.borderMaskLayer.fillColor = [UIColor clearColor].CGColor;
    self.borderMaskLayer.strokeColor = [UIColor whiteColor].CGColor;
    self.borderMaskLayer.lineWidth = AM27LG_BORDER_WIDTH;
    self.borderGradientLayer.mask = self.borderMaskLayer;
    [self.layer addSublayer:self.borderGradientLayer];

    self.artworkWrapView = [[UIView alloc] initWithFrame:CGRectZero];
    self.artworkWrapView.backgroundColor = [UIColor clearColor];
    self.artworkWrapView.userInteractionEnabled = NO;
    self.artworkWrapView.layer.shadowColor = [UIColor blackColor].CGColor;
    self.artworkWrapView.layer.shadowOpacity = AM27LG_ART_SHADOW_OPACITY;
    self.artworkWrapView.layer.shadowRadius = AM27LG_ART_SHADOW_RADIUS;
    self.artworkWrapView.layer.shadowOffset = CGSizeMake(0.0, AM27LG_ART_SHADOW_OFFSET_Y);
    [self addSubview:self.artworkWrapView];
    self.artworkView = [[UIImageView alloc] initWithFrame:CGRectZero];
    self.artworkView.contentMode = UIViewContentModeScaleAspectFill;
    self.artworkView.clipsToBounds = YES;
    self.artworkView.backgroundColor = [UIColor colorWithWhite:0.25 alpha:0.55];
    self.artworkView.layer.cornerRadius = AM27LG_ART_RADIUS;
    self.artworkView.layer.cornerCurve = kCACornerCurveContinuous;
    self.artworkView.image = [UIImage systemImageNamed:@"music.note"];
    self.artworkView.tintColor = AM27LGWhite(0.75);
    self.artworkView.contentMode = UIViewContentModeCenter;
    [self.artworkWrapView addSubview:self.artworkView];

    self.titleLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    self.titleLabel.numberOfLines = 1;
    self.titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    self.titleLabel.backgroundColor = [UIColor clearColor];
    self.titleLabel.userInteractionEnabled = NO;
    [self addSubview:self.titleLabel];
    self.subtitleLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    self.subtitleLabel.numberOfLines = 1;
    self.subtitleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    self.subtitleLabel.backgroundColor = [UIColor clearColor];
    self.subtitleLabel.userInteractionEnabled = NO;
    [self addSubview:self.subtitleLabel];

    self.prevButton = [self makeButton:@"backward.end.fill" size:AM27LG_ICON_TRANSPORT weight:UIImageSymbolWeightSemibold action:@selector(prevTapped)];
    self.playButton = [self makeButton:@"play.fill" size:AM27LG_ICON_PLAY weight:UIImageSymbolWeightSemibold action:@selector(playTapped)];
    self.nextButton = [self makeButton:@"forward.end.fill" size:AM27LG_ICON_TRANSPORT weight:UIImageSymbolWeightSemibold action:@selector(nextTapped)];
    // v0.9.19: right-side secondary controls (AirPlay / lyrics / queue) removed per request;
    // the floating bar now only carries artwork + title/subtitle + prev/play/next.

    self.progressView = [[AM27LGProgressView alloc] initWithFrame:CGRectZero];
    __weak AM27LiquidGlassBar *wself = self;
    self.progressView.onSeek = ^(CGFloat p, BOOL ended) {
        AM27LiquidGlassBar *s = wself;
        if (!s) return;
        if (s->_duration > 0.0) s->_elapsed = p * s->_duration;
        s->_seeking = !ended;
        s->_lastSync = CACurrentMediaTime();
        if (ended) [s commitSeek];
    };
    [self addSubview:self.progressView];

    [self updateTheme];
    [self updateTextColors];
}

- (UIVisualEffect *)makeBlurEffect {
    // v0.9.19: prefer Apple's native Liquid Glass material when the OS has it (iOS/iPadOS 26+),
    // then fall back to a tuned private custom blur, then to the public ultra-thin material.
    @try {
        Class glassCls = NSClassFromString(@"UIGlassEffect");
        if (glassCls && [glassCls isSubclassOfClass:[UIVisualEffect class]]) {
            id eff = [[glassCls alloc] init];
            if ([eff isKindOfClass:[UIVisualEffect class]]) {
                @try { [eff setValue:@YES forKey:@"interactive"]; } @catch (NSException *e) { (void)e; }
                _glassBackendNative = YES;
                AM27Log(@"liquid bar glass backend=native UIGlassEffect");
                return (UIVisualEffect *)eff;
            }
        }
    } @catch (NSException *e) { AM27LogException(@"LiquidGlass.native", e); }

#if AM27LG_USE_PRIVATE_CUSTOM_BLUR
    // Private API risk: `_UICustomBlurEffect` is undocumented, wrapped defensively. Its
    // blurRadius is the Gaussian sigma in points; saturation matches iOS materials (~1.65).
    @try {
        Class c = NSClassFromString(@"_UICustomBlurEffect");
        if (c) {
            id eff = [[c alloc] init];
            NSInteger ok = 0;
            @try { [eff setValue:@(AM27LG_BLUR_RADIUS) forKey:@"blurRadius"]; ok++; } @catch (NSException *e) { (void)e; }
            @try { [eff setValue:@(AM27LG_BLUR_SATURATION) forKey:@"saturationDeltaFactor"]; ok++; } @catch (NSException *e) { (void)e; }
            @try { [eff setValue:@1.0 forKey:@"scale"]; ok++; } @catch (NSException *e) { (void)e; }
            // Almost-clear tint: Liquid Glass is a transparent lens, not a frosted slab.
            @try { [eff setValue:[UIColor whiteColor] forKey:@"colorTint"]; ok++; } @catch (NSException *e) { (void)e; }
            @try { [eff setValue:@0.03 forKey:@"colorTintAlpha"]; ok++; } @catch (NSException *e) { (void)e; }
            @try { [eff setValue:@0.0 forKey:@"grayscaleTintAlpha"]; ok++; } @catch (NSException *e) { (void)e; }
            @try { [eff setValue:@YES forKey:@"lightenGrayscaleWithSourceOver"]; ok++; } @catch (NSException *e) { (void)e; }
            if (ok >= 2 && [eff isKindOfClass:[UIVisualEffect class]]) {
                _glassBackendCustom = YES;
                AM27Log(@"liquid bar glass backend=custom _UICustomBlurEffect radius=%.1f sat=%.2f keys=%ld",
                        AM27LG_BLUR_RADIUS, AM27LG_BLUR_SATURATION, (long)ok);
                return (UIVisualEffect *)eff;
            }
        }
    } @catch (NSException *e) { AM27LogException(@"LiquidGlass.custom", e); }
#endif
    AM27Log(@"liquid bar glass backend=systemUltraThinMaterial (fallback)");
    return [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterial];
}

/// Optional safe radius tweak: only edits an existing gaussianBlur CAFilter on the system
/// backdrop, never installs private layers. Falls back silently to the material style.
static void AM27LGTuneBackdropRadius(UIVisualEffectView *fx, CGFloat radius) {
    if (!fx || radius <= 0.0) return;
    @try {
        NSMutableArray *stack = [NSMutableArray array];
        if (fx.layer) [stack addObject:fx.layer];
        NSInteger guard = 0;
        while (stack.count > 0 && guard++ < 80) {
            CALayer *l = stack.lastObject;
            [stack removeLastObject];
            NSArray *filters = nil;
            @try { filters = l.filters; } @catch (NSException *e) { filters = nil; }
            for (id f in filters) {
                @try {
                    id name = [f valueForKey:@"name"];
                    if ([name isKindOfClass:[NSString class]] && [name containsString:@"gaussianBlur"]) {
                        [f setValue:@(radius) forKey:@"inputRadius"];
                    }
                } @catch (NSException *e) { (void)e; }
            }
            @try { for (CALayer *sub in l.sublayers) [stack addObject:sub]; } @catch (NSException *e) { (void)e; }
        }
    } @catch (NSException *e) { /* ignore */ }
}

- (AM27LGButton *)makeButton:(NSString *)symbol size:(CGFloat)size weight:(UIImageSymbolWeight)weight action:(SEL)action {
    AM27LGButton *b = [AM27LGButton buttonWithType:UIButtonTypeCustom];
    b.backgroundColor = [UIColor clearColor];
    b.adjustsImageWhenHighlighted = NO;
    b.showsTouchWhenHighlighted = NO;
    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:size weight:weight];
    UIImage *img = [UIImage systemImageNamed:symbol withConfiguration:cfg];
    [b setImage:img forState:UIControlStateNormal];
    b.imageView.contentMode = UIViewContentModeCenter;
    [b addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    [self addSubview:b];
    return b;
}

#pragma mark - Theme / layout

- (void)traitCollectionDidChange:(UITraitCollection *)previousTraitCollection {
    [super traitCollectionDidChange:previousTraitCollection];
    [self updateTheme];
    [self updateTextColors];
}

- (void)updateTheme {
    BOOL dark = AM27LGIsDark(self.traitCollection);
    // v0.9.19: Liquid Glass is a transparent lens, not a solid slab. Use a very light
    // vertical gradient tint so the blurred, saturated page colours shine through.
    self.tintView.backgroundColor = [UIColor clearColor];
    CGFloat tA = dark ? AM27LG_TINT_DARK_ALPHA : AM27LG_TINT_LIGHT_ALPHA;
    self.tintGradientLayer.colors = @[
        (id)AM27LGWhite(tA * 1.9).CGColor,
        (id)AM27LGWhite(tA * 0.55).CGColor,
        (id)AM27LGWhite(tA * 1.15).CGColor
    ];
    self.tintGradientLayer.locations = @[@0.0, @0.46, @1.0];
    CGFloat topA = dark ? AM27LG_TOP_HIGHLIGHT_DARK_ALPHA : AM27LG_TOP_HIGHLIGHT_LIGHT_ALPHA;
    self.topHighlightLayer.colors = @[
        (id)AM27LGWhite(topA).CGColor,
        (id)AM27LGWhite(topA * 0.28).CGColor,
        (id)AM27LGWhite(0.0).CGColor
    ];
    self.topHighlightLayer.locations = @[@0.0, @0.45, @1.0];
    CGFloat bottomA = dark ? AM27LG_BOTTOM_REFLECTION_DARK : AM27LG_BOTTOM_REFLECTION_LIGHT;
    self.bottomReflectionLayer.colors = @[(id)AM27LGWhite(0.0).CGColor, (id)AM27LGWhite(bottomA).CGColor];
    self.bottomReflectionLayer.locations = @[@0.0, @1.0];
    CGFloat rimA = dark ? AM27LG_REFRACTION_ALPHA_DARK : AM27LG_REFRACTION_ALPHA_LIGHT;
    self.refractionRimLayer.colors = @[
        (id)AM27LGWhite(rimA).CGColor,
        (id)AM27LGWhite(rimA * 0.12).CGColor,
        (id)AM27LGWhite(rimA * 0.45).CGColor,
        (id)AM27LGWhite(rimA * 0.06).CGColor
    ];
    self.refractionRimLayer.locations = @[@0.0, @0.34, @0.66, @1.0];
    CGFloat topBorder = dark ? AM27LG_BORDER_TOP_DARK : AM27LG_BORDER_TOP_LIGHT;
    CGFloat bottomBorder = dark ? AM27LG_BORDER_BOTTOM_DARK : AM27LG_BORDER_BOTTOM_LIGHT;
    self.borderGradientLayer.colors = @[(id)AM27LGWhite(topBorder).CGColor, (id)AM27LGWhite((topBorder + bottomBorder) * 0.5).CGColor, (id)AM27LGWhite(bottomBorder).CGColor];
    self.borderGradientLayer.locations = @[@0.0, @0.55, @1.0];
    self.innerHighlightLayer.strokeColor = AM27LGWhite(dark ? AM27LG_INNER_HIGHLIGHT_DARK : AM27LG_INNER_HIGHLIGHT_LIGHT).CGColor;
    self.shadowLargeView.layer.shadowOpacity = dark ? AM27LG_SHADOW_LARGE_OPACITY_DARK : AM27LG_SHADOW_LARGE_OPACITY_LIGHT;
    self.shadowLargeView.layer.shadowRadius = dark ? AM27LG_SHADOW_LARGE_RADIUS_DARK : AM27LG_SHADOW_LARGE_RADIUS_LIGHT;
    self.shadowLargeView.layer.shadowOffset = CGSizeMake(0.0, dark ? AM27LG_SHADOW_LARGE_OFFSET_Y_DARK : AM27LG_SHADOW_LARGE_OFFSET_Y_LIGHT);
    self.shadowSmallView.layer.shadowOpacity = dark ? AM27LG_SHADOW_SMALL_OPACITY_DARK : AM27LG_SHADOW_SMALL_OPACITY_LIGHT;
    self.shadowSmallView.layer.shadowRadius = AM27LG_SHADOW_SMALL_RADIUS_LIGHT;
    self.shadowSmallView.layer.shadowOffset = CGSizeMake(0.0, AM27LG_SHADOW_SMALL_OFFSET_Y_LIGHT);
    UIColor *label = [UIColor labelColor];
    self.airplayView.tintColor = [label colorWithAlphaComponent:AM27LG_SECONDARY_ALPHA];
    self.airplayView.activeTintColor = [UIColor colorWithRed:0.36 green:0.58 blue:0.98 alpha:1.0];
}

- (void)updateTextColors {
    UIColor *label = [UIColor labelColor];
    if (self.titleLabel.attributedText.length > 0) {
        NSMutableAttributedString *m = [self.titleLabel.attributedText mutableCopy];
        [m addAttribute:NSForegroundColorAttributeName value:label range:NSMakeRange(0, m.length)];
        self.titleLabel.attributedText = m;
    }
    if (self.subtitleLabel.attributedText.length > 0) {
        NSMutableAttributedString *m = [self.subtitleLabel.attributedText mutableCopy];
        [m addAttribute:NSForegroundColorAttributeName value:[label colorWithAlphaComponent:AM27LG_SUB_ALPHA] range:NSMakeRange(0, m.length)];
        self.subtitleLabel.attributedText = m;
    }
    UIColor *primary = label;
    [self.prevButton setTintColor:primary];
    [self.playButton setTintColor:primary];
    [self.nextButton setTintColor:primary];
    UIColor *secondary = [label colorWithAlphaComponent:AM27LG_SECONDARY_ALPHA];
    [self.lyricsButton setTintColor:secondary];
    [self.queueButton setTintColor:secondary];
}

- (void)updateAccessibility {
    self.playButton.accessibilityLabel = _isPlaying ? @"暂停" : @"播放";
    self.prevButton.accessibilityLabel = @"上一首";
    self.nextButton.accessibilityLabel = @"下一首";
    self.lyricsButton.accessibilityLabel = @"歌词";
    self.queueButton.accessibilityLabel = @"待播";
    self.artworkView.accessibilityLabel = @"专辑封面";
}

- (void)updateFrameInWindow {
    UIView *sup = self.superview;
    if (!sup) return;
    CGRect b = sup.bounds;
    if (!isfinite(b.size.width) || !isfinite(b.size.height)) return;
    if (b.size.width < 1.0 || b.size.height < 1.0) return;
    // Stage Manager allows very small windows. Never compute negative / NaN geometry;
    // simply keep the bar inside the viewport (no layout loop, no UIKit constraint crash).
    UIEdgeInsets sa = sup.safeAreaInsets;
    BOOL landscape = b.size.width > b.size.height;
    CGFloat margin = landscape ? AM27LG_MARGIN_LANDSCAPE : AM27LG_MARGIN_PORTRAIT;
    CGFloat maxAvailable = MAX(24.0, b.size.width - margin * 2.0);
    CGFloat width = MIN(b.size.width * AM27LG_WIDTH_RATIO, AM27LG_MAX_WIDTH);
    width = MIN(width, maxAvailable);
    width = MAX(24.0, width);
    // Host height is the native bottom-bar height (often 84pt). Do NOT subtract the host's
    // bottom safe-area inset from the requested bar height, or a 64pt bar collapses to 52pt.
    CGFloat height = self.minimized ? AM27LG_MIN_HEIGHT : (_hasProgress ? AM27LG_HEIGHT_WITH_PROGRESS : AM27LG_HEIGHT);
    height = MIN(height, MAX(24.0, b.size.height));
    height = MAX(24.0, height);
    // Safe area is only used for the optical bottom gap, clamped inside the host.
    CGFloat y = b.size.height - sa.bottom - AM27LG_BOTTOM_OFFSET - height;
    if (!isfinite(y)) y = 0.0;
    y = MAX(0.0, y);
    CGFloat maxY = MAX(0.0, b.size.height - height);
    y = MIN(y, maxY);
    CGRect f = CGRectMake(round((b.size.width - width) * 0.5), round(y), round(width), round(height));
    if (isnan(f.origin.x) || isnan(f.origin.y) || isnan(f.size.width) || isnan(f.size.height)) return;
    if (!CGRectEqualToRect(self.frame, f)) {
        self.frame = f; // changing frame automatically triggers -layoutSubviews once
    }
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat W = self.bounds.size.width, H = self.bounds.size.height;
    if (!isfinite(W) || !isfinite(H) || W < 1.0 || H < 1.0) return;
    if (!isfinite(self.bounds.origin.x) || !isfinite(self.bounds.origin.y)) return;
    BOOL minimized = self.minimized;
    CGFloat radius = MIN(AM27LG_CORNER_RADIUS, H * 0.5);
    self.contentView.layer.cornerRadius = radius;
    self.contentView.frame = self.bounds;
    self.blurView.frame = self.contentView.bounds;
    self.tintView.frame = self.contentView.bounds;
    self.tintGradientLayer.frame = self.tintView.bounds;

    UIBezierPath *round = [UIBezierPath bezierPathWithRoundedRect:self.bounds cornerRadius:radius];
    self.shadowLargeView.frame = self.bounds;
    self.shadowLargeView.layer.shadowPath = round.CGPath;
    self.shadowSmallView.frame = self.bounds;
    self.shadowSmallView.layer.shadowPath = round.CGPath;

    CGFloat topH = H * AM27LG_TOP_HIGHLIGHT_HEIGHT_RATIO;
    [CATransaction begin]; [CATransaction setDisableActions:YES];
    self.topHighlightLayer.frame = CGRectMake(0.0, 0.0, W, topH);
    self.bottomReflectionLayer.frame = CGRectMake(0.0, H * 0.72, W, H * 0.28);
    UIBezierPath *inner = [UIBezierPath bezierPath];
    [inner moveToPoint:CGPointMake(MIN(radius, W * 0.5), 1.0)];
    [inner addLineToPoint:CGPointMake(MAX(W - radius, W * 0.5), 1.0)];
    self.innerHighlightLayer.frame = self.bounds;
    self.innerHighlightLayer.path = inner.CGPath;
    self.refractionRimLayer.frame = self.bounds;
    CGFloat rimInset = AM27LG_REFRACTION_WIDTH * 0.5 + AM27LG_BORDER_WIDTH;
    self.refractionRimMask.path = [UIBezierPath bezierPathWithRoundedRect:CGRectInset(self.bounds, rimInset, rimInset) cornerRadius:MAX(0.0, radius - rimInset)].CGPath;
    self.borderGradientLayer.frame = self.bounds;
    CGFloat inset = AM27LG_BORDER_WIDTH * 0.5;
    self.borderMaskLayer.path = [UIBezierPath bezierPathWithRoundedRect:CGRectInset(self.bounds, inset, inset) cornerRadius:MAX(0.0, radius - inset)].CGPath;
    [CATransaction commit];

    // v0.9.19: responsive compact metrics so Stage Manager small windows never crowd or
    // overlap: artwork + text + only the 3 transport buttons, scaled down as width shrinks.
    BOOL compact = (W < 420.0);
    BOOL tiny = (W < 320.0);
    CGFloat paddingV = compact ? 6.0 : AM27LG_PADDING_V;
    CGFloat sideInset = compact ? 8.0 : AM27LG_ART_LEFT;
    CGFloat progressSide = compact ? 8.0 : AM27LG_PROGRESS_SIDE;
    CGFloat progressH = AM27LG_PROGRESS_HIT_HEIGHT;
    BOOL showProgress = _hasProgress && !minimized;
    CGFloat mainH = showProgress ? (H - paddingV * 2.0 - (AM27LG_PROGRESS_TOP_GAP + AM27LG_PROGRESS_HEIGHT)) : (H - paddingV * 2.0);
    // The 24pt hit area is vertically centred on the 3pt optical track.
    CGFloat trackY = H - paddingV - AM27LG_PROGRESS_HEIGHT;
    self.progressView.hidden = !showProgress;
    self.progressView.frame = CGRectMake(progressSide, trackY + AM27LG_PROGRESS_HEIGHT * 0.5 - progressH * 0.5, W - progressSide * 2.0, progressH);

    CGFloat mainMidY = paddingV + mainH * 0.5;
    CGFloat artSize = minimized ? AM27LG_ART_MIN_SIZE : (tiny ? 32.0 : (compact ? 40.0 : AM27LG_ART_SIZE));
    CGFloat artRadius = minimized ? AM27LG_ART_MIN_RADIUS : (tiny ? 7.0 : (compact ? 9.0 : AM27LG_ART_RADIUS));
    if (compact) artSize = MIN(artSize, MAX(20.0, mainH));
    self.artworkWrapView.frame = CGRectMake(sideInset, mainMidY - artSize * 0.5, artSize, artSize);
    self.artworkView.frame = self.artworkWrapView.bounds;
    self.artworkView.layer.cornerRadius = artRadius;
    self.artworkWrapView.layer.shadowPath = [UIBezierPath bezierPathWithRoundedRect:self.artworkWrapView.bounds cornerRadius:artRadius].CGPath;

    CGFloat hitT = tiny ? 32.0 : (compact ? 36.0 : AM27LG_HIT_TRANSPORT);
    CGFloat hitP = tiny ? 36.0 : (compact ? 40.0 : AM27LG_HIT_PLAY);
    CGFloat spT = compact ? 2.0 : AM27LG_SPACING_TRANSPORT;
    CGFloat spP = compact ? 2.0 : AM27LG_SPACING_PLAY;
    CGFloat rightInset = compact ? 8.0 : AM27LG_CONTROLS_RIGHT;
    CGFloat gapLeft = compact ? 6.0 : 12.0;
    CGFloat transportW = hitT + spT + hitP + spP + hitT;
    CGFloat controlsX = MAX(sideInset, W - rightInset - transportW);
    CGFloat ctrlMidY = mainMidY;
    CGFloat x = controlsX;
    self.prevButton.frame = CGRectMake(x, ctrlMidY - hitT * 0.5, hitT, hitT);
    x += hitT + spT;
    self.playButton.frame = CGRectMake(x, ctrlMidY - hitP * 0.5, hitP, hitP);
    x += hitP + spP;
    self.nextButton.frame = CGRectMake(x, ctrlMidY - hitT * 0.5, hitT, hitT);
    // Secondary right-side buttons were removed in v0.9.19.
    self.airplayView.hidden = YES;
    self.lyricsButton.hidden = YES;
    self.queueButton.hidden = YES;

    CGFloat textX = sideInset + artSize + (compact ? 8.0 : AM27LG_ART_GAP);
    CGFloat textW = MAX(0.0, controlsX - gapLeft - textX);
    CGFloat titleH = AM27LG_TITLE_LINE_HEIGHT;
    CGFloat subH = AM27LG_SUB_LINE_HEIGHT;
    BOOL showText = textW >= 20.0;
    BOOL showSubtitle = showText && textW >= 70.0 && !minimized;
    self.titleLabel.hidden = !showText;
    self.subtitleLabel.hidden = !showSubtitle;
    CGFloat blockH = titleH + AM27LG_TEXT_GAP + subH;
    CGFloat blockY = (showSubtitle ? (mainMidY - blockH * 0.5) : (mainMidY - titleH * 0.5));
    self.titleLabel.frame = CGRectMake(textX, blockY, textW, titleH);
    self.subtitleLabel.frame = CGRectMake(textX, blockY + titleH + AM27LG_TEXT_GAP, textW, subH);
    self.contentView.frame = self.bounds;
    // v0.9.15: never call bringSubviewToFront: from -layoutSubviews. It schedules another
    // layout pass and freezes the app when Stage Manager resizes the window. Subviews are
    // already added in visual order in -buildViews.
}

#pragma mark - Host attachment

- (void)attachToHostWindow {
    UIView *host = self.hostView;
    if (!host) return;
    // v0.9.16: keep the floating bar INSIDE MiniPlayerViewController.view. Injecting the bar
    // directly into UIWindow and hiding the host root caused the whole Music window to go
    // blank / deadlock during Stage Manager layout. Staying inside the host is sufficient:
    // the host already spans the bottom bar area, so the 640pt centered bar still floats.
    if (self.superview != host) {
        [self removeFromSuperview];
        [host addSubview:self];
        [self am27lg_deferBringToFrontInWindow:host];
    }
    [self reassertNativeHidden];
    [self am27lg_applyNativeBackdropClear:YES];
    [self updateFrameInWindow];
    if (!self.timer) {
        self.timer = [NSTimer scheduledTimerWithTimeInterval:0.5 target:self selector:@selector(tick) userInfo:nil repeats:YES];
        [[NSRunLoop mainRunLoop] addTimer:self.timer forMode:NSRunLoopCommonModes];
    }
}

/// Never reorder sibling views synchronously: -bringSubviewToFront: schedules a layout pass,
/// which is dangerous when called from a host -viewDidLayoutSubviews / resize pass.
- (void)am27lg_deferBringToFrontInWindow:(UIView *)container {
    if (!container) return;
    __weak AM27LiquidGlassBar *wself = self;
    __weak UIView *wwin = container;
    dispatch_async(dispatch_get_main_queue(), ^{
        AM27LiquidGlassBar *s = wself;
        UIView *w = wwin;
        if (!s || !w || s.superview != w || w.subviews.lastObject == s) return;
        if (!s.hidden) [w bringSubviewToFront:s];
    });
}

/// v0.9.18: hide/clear the native full-width bottom-bar backdrop (PaletteContainerView or
/// its plain wrapper + background sibling views). Everything is saved per view and restored
/// when the bar is disabled, so v0.9.2 native bottom-bar behavior returns intact.
- (void)am27lg_applyNativeBackdropClear:(BOOL)clear {
    UIView *host = self.hostView;
    if (!host) return;
    UIView *v = host.superview;
    NSInteger depth = 0;
    while (v && depth++ < 8) {
        NSString *cn = NSStringFromClass([v class]) ?: @"";
        CGFloat w = v.bounds.size.width, h = v.bounds.size.height;
        // v0.9.19: only the real PaletteContainerView ends with "PaletteContainerView"; the
        // nested Swift wrapper `_TtCC...PaletteContainerView...ContainerView` only contains
        // that substring and must be processed as a normal wrapper.
        BOOL palette = [cn hasSuffix:@"PaletteContainerView"];
        BOOL wrapper = ![v isKindOfClass:[UIWindow class]] && h > 0.0 && h <= 140.0 && w >= 200.0;
        // PaletteContainerView itself is handled by AM27PaletteApply (called right after
        // attach) so both owners never save each other's already-hidden state as "original".
        if (palette) break;
        if (!wrapper) {
            if (h > 140.0) break;
            v = v.superview;
            continue;
        }
        NSMutableDictionary *st = objc_getAssociatedObject(v, &kAM27LGAncestorBackdropKey);
        if (!st) {
            st = [NSMutableDictionary dictionary];
            objc_setAssociatedObject(v, &kAM27LGAncestorBackdropKey, st, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        if (clear) {
            if ([v isKindOfClass:[UIVisualEffectView class]]) {
                UIVisualEffectView *fx = (UIVisualEffectView *)v;
                if (!st[@"effect"]) st[@"effect"] = fx.effect ?: (id)[NSNull null];
                if (fx.effect != nil) fx.effect = nil;
            }
            if (!st[@"bg"]) st[@"bg"] = v.backgroundColor ?: (id)[NSNull null];
            if (v.backgroundColor) v.backgroundColor = [UIColor clearColor];
            if (!st[@"lbg"]) st[@"lbg"] = v.layer.backgroundColor ? (id)[UIColor colorWithCGColor:v.layer.backgroundColor] : (id)[NSNull null];
            v.layer.backgroundColor = [UIColor clearColor].CGColor;
            for (NSString *key in @[@"backgroundView", @"gradientLayer", @"destOverLayer",
                                    @"$__lazy_storage_$_separator", @"separator"]) {
                id o = AM27LGKVC(v, key);
                NSString *hk = [@"h_" stringByAppendingString:key];
                if ([o isKindOfClass:[UIView class]]) {
                    UIView *ov = (UIView *)o;
                    if (!st[hk]) st[hk] = @(ov.hidden);
                    ov.hidden = YES;
                } else if ([o isKindOfClass:[CALayer class]]) {
                    CALayer *ol = (CALayer *)o;
                    if (!st[hk]) st[hk] = @(ol.hidden);
                    ol.hidden = YES;
                }
            }
            if (wrapper) {
                if (!st[@"siblings"]) st[@"siblings"] = [NSMutableArray array];
                for (UIView *sib in v.subviews) {
                    if (sib == host || sib == self) continue;
                    if ([sib isDescendantOfView:host] || [host isDescendantOfView:sib]) continue;
                    CGRect f = [sib convertRect:sib.bounds toView:v];
                    if (f.size.width >= w * 0.75 && f.size.height >= h * 0.5) {
                        BOOL already = NO;
                        for (NSDictionary *e in st[@"siblings"]) if (e[@"v"] == sib) { already = YES; break; }
                        if (!already) [st[@"siblings"] addObject:@{@"v": sib, @"h": @(sib.hidden)}];
                        sib.hidden = YES;
                    }
                }
            }
        } else {
            if ([v isKindOfClass:[UIVisualEffectView class]]) {
                UIVisualEffectView *fx = (UIVisualEffectView *)v;
                id orig = st[@"effect"];
                if (orig) fx.effect = (orig == [NSNull null]) ? nil : (UIVisualEffect *)orig;
            }
            id bg = st[@"bg"];
            if (bg) v.backgroundColor = (bg == [NSNull null]) ? nil : (UIColor *)bg;
            id lbg = st[@"lbg"];
            if (lbg) v.layer.backgroundColor = (lbg == [NSNull null]) ? NULL : ((UIColor *)lbg).CGColor;
            for (NSString *key in @[@"backgroundView", @"gradientLayer", @"destOverLayer",
                                    @"$__lazy_storage_$_separator", @"separator"]) {
                id o = AM27LGKVC(v, key);
                NSString *hk = [@"h_" stringByAppendingString:key];
                if (!st[hk]) continue;
                BOOL hidden = [st[hk] boolValue];
                if ([o isKindOfClass:[UIView class]]) ((UIView *)o).hidden = hidden;
                else if ([o isKindOfClass:[CALayer class]]) ((CALayer *)o).hidden = hidden;
            }
            for (NSDictionary *e in st[@"siblings"]) {
                UIView *sib = e[@"v"];
                if ([sib isKindOfClass:[UIView class]]) sib.hidden = [e[@"h"] boolValue];
            }
            [st removeAllObjects];
        }
        v = v.superview;
    }
}

/// Hide every native visual (both child controls and, once the bar lives on the window, the
/// host root itself). Re-asserted on layout so Music cannot quietly show its own bar again.
- (void)reassertNativeHidden {
    UIView *host = self.hostView;
    if (!host) return;
    for (UIView *sub in host.subviews) {
        if (sub == self) continue;
        if (objc_getAssociatedObject(sub, &kAM27LGHiddenByBarKey) == nil) {
            objc_setAssociatedObject(sub, &kAM27LGHiddenByBarKey, @(sub.hidden), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        if (!sub.hidden) sub.hidden = YES;
    }
    // v0.9.16: the host root is NEVER hidden (that blacked out the whole Music window and
    // crashed on resize). Only its existing native subviews are hidden; the host stays
    // visible and lays out normally, with our bar as its top subview.
}

- (void)restoreNativeHidden {
    UIView *host = self.hostView;
    if (!host) return;
    id origHidden = objc_getAssociatedObject(host, &kAM27LGHostHiddenByBarKey);
    if (origHidden != nil) {
        host.hidden = [origHidden boolValue];
        objc_setAssociatedObject(host, &kAM27LGHostHiddenByBarKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    for (UIView *sub in host.subviews) {
        if (sub == self) continue;
        id h = objc_getAssociatedObject(sub, &kAM27LGHiddenByBarKey);
        if (h) sub.hidden = [h boolValue];
        objc_setAssociatedObject(sub, &kAM27LGHiddenByBarKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
}

- (void)refreshFromHost {
    [self attachToHostWindow];
    [self captureNativeControls];
    [self refreshMetadata];
    [self updateFrameInWindow];
}

- (void)stop {
    _stopped = YES;
    [self.timer invalidate];
    self.timer = nil;
}

- (void)tick {
    if (_stopped) return;
    UIView *host = self.hostView;
    if (!host || !self.superview) { self.hidden = YES; return; }
    if (self.superview != host) [self attachToHostWindow];
    [self reassertNativeHidden];
    [self updateFrameInWindow];
    BOOL visible = [self hostIsVisible];
    if (self.hidden != !visible) self.hidden = !visible;
    if (self.hidden) return;
    [self refreshMetadata];
    [self updatePlayIcon];
}

- (BOOL)hostIsVisible {
    UIView *host = self.hostView;
    UIWindow *win = self.window;
    if (!host || !win || host.window != win) return NO;
    if (host.hidden || host.alpha < 0.05) return NO;
    // A full-screen presented controller (Now Playing, modals) covers the app chrome.
    UIViewController *top = win.rootViewController;
    UIViewController *p = top.presentedViewController;
    while (p && p.presentedViewController && !p.isBeingDismissed) p = p.presentedViewController;
    if (p && !p.isBeingDismissed && p.isViewLoaded && p.view.window == win &&
        !p.view.hidden && p.view.alpha > 0.05) {
        CGRect pr = [p.view convertRect:p.view.bounds toView:win];
        if (pr.size.width >= win.bounds.size.width * 0.75 && pr.size.height >= win.bounds.size.height * 0.5) return NO;
    }
    return YES;
}

static UIControl *AM27LGControlFromObject(id obj) {
    if ([obj isKindOfClass:[UIControl class]]) return (UIControl *)obj;
    if (![obj isKindOfClass:[UIView class]]) return nil;
    NSMutableArray<UIView *> *q = [NSMutableArray arrayWithObject:(UIView *)obj];
    NSUInteger qi = 0, guard = 0;
    while (qi < q.count && guard++ < 120) {
        UIView *v = q[qi++];
        if ([v isKindOfClass:[UIControl class]]) return (UIControl *)v;
        for (UIView *sub in v.subviews) [q addObject:sub];
    }
    return nil;
}

- (void)captureNativeControls {
    UIView *host = self.hostView;
    if (!host) return;
    __weak UIControl *bestPlay = nil, *bestPrev = nil, *bestNext = nil, *bestLyrics = nil, *bestQueue = nil, *bestExpand = nil;
    UISlider *slider = nil;
    UILabel *bestLabel = nil, *secondLabel = nil;
    CGFloat bestFont = 0.0, secondFont = 0.0;
    UIImageView *fallbackArt = nil;
    CGFloat bestArea = 0.0;
    NSMutableArray<UIView *> *q = [NSMutableArray arrayWithObject:host];
    NSUInteger qi = 0, guard = 0;
    while (qi < q.count && guard++ < 900) {
        UIView *v = q[qi++];
        if (v == self) continue; // never mirror our own bar controls as native
        for (UIView *sub in v.subviews) {
            if (sub != self) [q addObject:sub];
        }
        if ([v isKindOfClass:[UISlider class]]) {
            if (!slider) slider = (UISlider *)v;
            continue;
        }
        if ([v isKindOfClass:[UILabel class]]) {
            UILabel *l = (UILabel *)v;
            if (l.text.length > 0 && !AM27LGViewInsideControl(l)) {
                CGFloat fs = l.font.pointSize;
                if (fs > bestFont) {
                    secondFont = bestFont; secondLabel = bestLabel;
                    bestFont = fs; bestLabel = l;
                } else if (fs > secondFont && l != bestLabel) {
                    secondFont = fs; secondLabel = l;
                }
            }
        }
        if ([v isKindOfClass:[UIImageView class]] && ((UIImageView *)v).image && !AM27LGViewInsideControl(v)) {
            CGFloat w = v.bounds.size.width, h = v.bounds.size.height;
            CGFloat a = w * h;
            // A cover thumbnail is roughly square and >= 28pt; reject tiny button glyphs.
            if (w >= 28.0 && h >= 28.0 && fabs(w - h) <= MAX(w, h) * 0.35 && a > bestArea) {
                bestArea = a; fallbackArt = (UIImageView *)v;
            }
        }
        if ([v isKindOfClass:[UIControl class]]) {
            NSString *cn = [NSStringFromClass([v class]) lowercaseString] ?: @"";
            NSString *al = [[v accessibilityLabel] ?: @"" lowercaseString];
            NSString *ident = [[v accessibilityIdentifier] ?: @"" lowercaseString];
            NSString *sig = [NSString stringWithFormat:@"%@ %@ %@", cn, al, ident];
            UIControl *c = (UIControl *)v;
            if ([sig containsString:@"playpause"] || [sig containsString:@"play/pause"] ||
                [sig containsString:@"播放"] || [sig containsString:@"暂停"] ||
                ([sig containsString:@"play"] && ![sig containsString:@"airplay"] && ![sig containsString:@"display"])) {
                if (!bestPlay) bestPlay = c;
            } else if ([sig containsString:@"next"] || [sig containsString:@"forward"] ||
                       [sig containsString:@"下一"] || [sig containsString:@"快进"]) {
                if (!bestNext) bestNext = c;
            } else if ([sig containsString:@"previous"] || [sig containsString:@"prev"] || [sig containsString:@"backward"] ||
                       [sig containsString:@"上一"] || [sig containsString:@"快退"]) {
                if (!bestPrev) bestPrev = c;
            } else if ([sig containsString:@"lyric"] || [sig containsString:@"歌词"]) {
                if (!bestLyrics) bestLyrics = c;
            } else if ([sig containsString:@"queue"] || [sig containsString:@"up next"] || [sig containsString:@"待播"] ||
                       [sig containsString:@"队列"]) {
                if (!bestQueue) bestQueue = c;
            } else if ([sig containsString:@"now playing"] || [sig containsString:@"nowplaying"] ||
                       [sig containsString:@"expand"] || [sig containsString:@"正在播放"] || [sig containsString:@"展开"]) {
                if (!bestExpand) bestExpand = c;
            }
        }
    }

    // v0.9.18: Music's MiniPlayerViewController exposes its real views as stored properties.
    // Read them directly (KVC) instead of relying only on class-name/accessibility heuristics;
    // this fixes the giant "reverse" glyph as artwork, wrong subtitle and dead controls.
    UIViewController *vc = AM27LGViewControllerForView(host);
    NSString *vcn = NSStringFromClass([vc class]) ?: @"";
    if ([vcn containsString:@"MiniPlayer"]) {
        id artObj = AM27LGKVC(vc, @"artworkView");
        if ([artObj isKindOfClass:[UIView class]]) self.nativeArtworkView = (UIView *)artObj;
        id titleObj = AM27LGKVC(vc, @"nowPlayingItemTitleLabel");
        if ([titleObj isKindOfClass:[UILabel class]]) bestLabel = (UILabel *)titleObj;
        id subObj = AM27LGKVC(vc, @"nowPlayingItemSecondaryLabel");
        if ([subObj isKindOfClass:[UILabel class]]) secondLabel = (UILabel *)subObj;
        UIControl *play = AM27LGControlFromObject(AM27LGKVC(vc, @"playPauseButton"));
        if (play) bestPlay = play;
        UIControl *prev = AM27LGControlFromObject(AM27LGKVC(vc, @"reverseButton"));
        if (prev) bestPrev = prev;
        UIControl *next = AM27LGControlFromObject(AM27LGKVC(vc, @"skipButton"));
        if (next) bestNext = next;
    }
    if (!self.nativeArtworkView && fallbackArt) self.nativeArtworkView = fallbackArt;
    if (!bestLabel) bestLabel = nil;
    if (!secondLabel) secondLabel = nil;

    self.nativePlayButton = bestPlay;
    self.nativePrevButton = bestPrev;
    self.nativeNextButton = bestNext;
    self.nativeLyricsButton = bestLyrics;
    self.nativeQueueButton = bestQueue;
    self.nativeExpandButton = bestExpand;
    self.nativeProgressSlider = slider;
    self.nativeTitleLabel = bestLabel;
    self.nativeSubtitleLabel = secondLabel;

    if (!_loggedPlayState) {
        _loggedPlayState = YES;
        UIButton *pb = (UIButton *)bestPlay;
        AM27Log(@"liquid bar native refs: vc=%@ play=%@ label=%@ selected=%d art=%@ title=%@ sub=%@",
                vcn, bestPlay ? NSStringFromClass([bestPlay class]) : @"nil",
                bestPlay.accessibilityLabel ?: @"", [pb isKindOfClass:[UIButton class]] ? pb.selected : 0,
                self.nativeArtworkView ? NSStringFromClass([self.nativeArtworkView class]) : @"nil",
                bestLabel ? NSStringFromClass([bestLabel class]) : @"nil",
                secondLabel ? NSStringFromClass([secondLabel class]) : @"nil");
    }
}

#pragma mark - Metadata / progress

static NSAttributedString *AM27LGAttributed(NSString *text, UIFont *font, CGFloat lineHeight, CGFloat kern, UIColor *color) {
    NSMutableParagraphStyle *ps = [[NSMutableParagraphStyle alloc] init];
    ps.minimumLineHeight = lineHeight;
    ps.maximumLineHeight = lineHeight;
    ps.lineBreakMode = NSLineBreakByTruncatingTail;
    NSMutableDictionary *attrs = [NSMutableDictionary dictionary];
    attrs[NSFontAttributeName] = font;
    attrs[NSParagraphStyleAttributeName] = ps;
    attrs[NSForegroundColorAttributeName] = color;
    if (kern != 0.0) attrs[NSKernAttributeName] = @(kern);
    return [[NSAttributedString alloc] initWithString:text ?: @"" attributes:attrs];
}

- (BOOL)am27lg_inferPlaying {
    if (_manualPlayingUntil > 0.0 && CACurrentMediaTime() < _manualPlayingUntil) return _manualPlaying;
    NSDictionary *info = MPNowPlayingInfoCenter.defaultCenter.nowPlayingInfo;
    if ([info isKindOfClass:[NSDictionary class]]) {
        id r = info[MPNowPlayingInfoPropertyPlaybackRate];
        if ([r respondsToSelector:@selector(doubleValue)]) return ([r doubleValue] > 0.01);
    }
    // No rate in now-playing info: inspect the real native play/pause button locally.
    UIControl *c = self.nativePlayButton;
    NSString *sig = [NSString stringWithFormat:@"%@ %@ %@",
                     c.accessibilityLabel ?: @"", c.accessibilityValue ?: @"", c.accessibilityHint ?: @""];
    BOOL saysPause = [sig containsString:@"暂停"] || [sig containsString:@"pause"];
    BOOL saysPlay = [sig containsString:@"播放"] || [sig containsString:@"play"];
    if (saysPause && !saysPlay) return YES;
    if (saysPlay && !saysPause) return NO;
    if ([c isKindOfClass:[UIButton class]]) {
        UIButton *b = (UIButton *)c;
        if (b.selected) return YES;
        UIImage *img = b.currentImage ?: [b imageForState:UIControlStateNormal];
        NSString *il = img.accessibilityLabel ?: @"";
        if ([il containsString:@"暂停"] || [il localizedCaseInsensitiveContainsString:@"pause"]) return YES;
        if ([il containsString:@"播放"] || [il localizedCaseInsensitiveContainsString:@"play"]) return NO;
    }
    return _isPlaying;
}

- (void)am27lg_applyArtwork:(UIImage *)art {
    if (!self.artworkView) return;
    if (art) {
        if (self.artworkView.image != art) {
            if (!_hasRealArtwork) {
                self.artworkView.contentMode = UIViewContentModeScaleAspectFill;
                self.artworkView.image = art;
            } else {
                [UIView transitionWithView:self.artworkView duration:AM27LG_ART_CROSSFADE
                                   options:UIViewAnimationOptionTransitionCrossDissolve | UIViewAnimationOptionAllowUserInteraction
                                animations:^{
                    self.artworkView.contentMode = UIViewContentModeScaleAspectFill;
                    self.artworkView.image = art;
                } completion:nil];
            }
        }
        _hasRealArtwork = YES;
    } else if (_hasRealArtwork || self.artworkView.image == nil) {
        _hasRealArtwork = NO;
        self.artworkView.contentMode = UIViewContentModeCenter;
        self.artworkView.image = [UIImage systemImageNamed:@"music.note"];
        self.artworkView.tintColor = AM27LGWhite(0.75);
    }
}

- (void)refreshMetadata {
    NSDictionary *info = MPNowPlayingInfoCenter.defaultCenter.nowPlayingInfo;
    NSString *title = nil, *sub = nil;
    UIImage *art = nil;
    double duration = 0.0, elapsed = 0.0, rate = 0.0;
    if ([info isKindOfClass:[NSDictionary class]]) {
        id t = info[MPMediaItemPropertyTitle];
        if ([t isKindOfClass:[NSString class]]) title = t;
        id artist = info[MPMediaItemPropertyArtist];
        id album = info[MPMediaItemPropertyAlbumTitle];
        NSString *artistStr = [artist isKindOfClass:[NSString class]] ? (NSString *)artist : nil;
        NSString *albumStr = [album isKindOfClass:[NSString class]] ? (NSString *)album : nil;
        if (artistStr.length && albumStr.length && ![artistStr isEqualToString:albumStr]) {
            sub = [NSString stringWithFormat:@"%@ — %@", artistStr, albumStr];
        } else if (artistStr.length) sub = artistStr;
        else if (albumStr.length) sub = albumStr;
        id a = info[MPMediaItemPropertyArtwork];
        if ([a respondsToSelector:@selector(imageWithSize:)]) {
            @try { art = [(MPMediaItemArtwork *)a imageWithSize:CGSizeMake(96.0, 96.0)]; } @catch (NSException *e) { art = nil; }
        }
        id d = info[MPMediaItemPropertyPlaybackDuration];
        if ([d respondsToSelector:@selector(doubleValue)]) duration = [d doubleValue];
        id e = info[MPNowPlayingInfoPropertyElapsedPlaybackTime];
        if ([e respondsToSelector:@selector(doubleValue)]) elapsed = [e doubleValue];
        id r = info[MPNowPlayingInfoPropertyPlaybackRate];
        if ([r respondsToSelector:@selector(doubleValue)]) rate = [r doubleValue];
    }
    // Fallback to mirrored native mini-player labels / artwork.
    if (title.length == 0 && self.nativeTitleLabel.text.length > 0) title = self.nativeTitleLabel.text;
    if (sub.length == 0 && self.nativeSubtitleLabel.text.length > 0) sub = self.nativeSubtitleLabel.text;
    if (!art) art = AM27LGImageFromArtworkView(self.nativeArtworkView, 0);
    if (duration <= 0.0) duration = self.nativeProgressSlider.maximumValue;
    // v0.9.17: NEVER read MPMusicPlayerController.playbackState here (synchronous XPC).
    // v0.9.18: use local rate / explicit playPauseButton state instead.
    BOOL inferredPlaying = [self am27lg_inferPlaying];
    if (rate <= 0.01 && inferredPlaying) rate = 1.0;
    if (title.length == 0) title = @"未在播放";
    if (sub.length == 0) sub = @"Apple Music";
    BOOL titleChanged = ![title isEqualToString:_currentTitle ?: @""];
    BOOL subChanged = ![sub isEqualToString:_currentSubtitle ?: @""];
    BOOL durationChanged = fabs(duration - _duration) > 0.05;
    if (titleChanged || subChanged) {
        UIFont *tf = [UIFont systemFontOfSize:AM27LG_TITLE_SIZE weight:UIFontWeightSemibold];
        UIFont *sf = [UIFont systemFontOfSize:AM27LG_SUB_SIZE weight:UIFontWeightRegular];
        self.titleLabel.attributedText = AM27LGAttributed(title, tf, AM27LG_TITLE_LINE_HEIGHT, AM27LG_TITLE_TRACKING, [UIColor labelColor]);
        self.subtitleLabel.attributedText = AM27LGAttributed(sub, sf, AM27LG_SUB_LINE_HEIGHT, 0.0, [[UIColor labelColor] colorWithAlphaComponent:AM27LG_SUB_ALPHA]);
        _currentTitle = [title copy];
        _currentSubtitle = [sub copy];
    }
    [self am27lg_applyArtwork:art];
    CFAbsoluteTime now = CACurrentMediaTime();
    if (titleChanged || durationChanged) {
        _duration = duration;
        _elapsed = elapsed;
        _lastRawElapsed = elapsed;
        _lastSync = now;
        _lastTick = now;
    } else {
        double dt = MAX(0.0, now - _lastTick);
        _lastTick = now;
        if (!_seeking) {
            if (fabs(elapsed - _lastRawElapsed) > 0.08) {
                _elapsed = elapsed;
                _lastRawElapsed = elapsed;
                _lastSync = now;
            } else if (rate > 0.01) {
                _elapsed = MIN(_duration > 0.0 ? _duration : 1.0e9, _elapsed + dt * rate);
            }
        }
    }
    _rate = rate;
    _isPlaying = inferredPlaying || rate > 0.01;
    if (_lastLoggedPlaying == -1 || _lastLoggedPlaying != (NSInteger)_isPlaying) {
        _lastLoggedPlaying = (NSInteger)_isPlaying;
        AM27Log(@"liquid bar playing=%d label=%@ selected=%d",
                _isPlaying ? 1 : 0, self.nativePlayButton.accessibilityLabel ?: @"",
                [self.nativePlayButton isKindOfClass:[UIButton class]] ? ((UIButton *)self.nativePlayButton).selected : 0);
    }
    BOOL newHasProgress = (_duration > 0.5) && !self.minimized;
    if (newHasProgress != _hasProgress) {
        _hasProgress = newHasProgress;
        [self updateFrameInWindow];
        [self setNeedsLayout];
    }
    CGFloat prog = (_duration > 0.01) ? (CGFloat)(_elapsed / _duration) : 0.0;
    self.progressView.progress = prog;
    self.progressView.hidden = !_hasProgress;
}

- (void)updatePlayIcon {
    NSString *name = _isPlaying ? @"pause.fill" : @"play.fill";
    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:AM27LG_ICON_PLAY weight:UIImageSymbolWeightSemibold];
    UIImage *img = [UIImage systemImageNamed:name withConfiguration:cfg];
    if (img) [self.playButton setImage:img forState:UIControlStateNormal];
    self.playButton.accessibilityLabel = _isPlaying ? @"暂停" : @"播放";
    [self updateTextColors];
}

- (void)am27lg_runPlayerCommand:(void (^)(MPMusicPlayerController *p))command {
    if (!command) return;
    // v0.9.17/18: keep every MediaPlayer command OFF the main thread. Even if the system
    // service is slow, only this serial background queue waits; the UI never hits watchdog.
    static dispatch_queue_t q;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        q = dispatch_queue_create("com.am27.music.player-command", DISPATCH_QUEUE_SERIAL);
    });
    dispatch_async(q, ^{
        @try {
            MPMusicPlayerController *p = [MPMusicPlayerController systemMusicPlayer];
            command(p);
        } @catch (NSException *e) {
            AM27LogException(@"PlayerCommand", e);
        }
    });
}

- (void)commitSeek {
    if (self.nativeProgressSlider) {
        self.nativeProgressSlider.value = (float)_elapsed;
        [self.nativeProgressSlider sendActionsForControlEvents:UIControlEventValueChanged];
    } else {
        double t = _elapsed;
        [self am27lg_runPlayerCommand:^(MPMusicPlayerController *p) { p.currentPlaybackTime = t; }];
    }
    _lastRawElapsed = _elapsed;
    _lastSync = CACurrentMediaTime();
}

#pragma mark - Actions

- (void)nowPlayingChanged:(NSNotification *)note {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.stopped) return;
        [self refreshMetadata];
        [self updatePlayIcon];
    });
}

- (void)am27lg_triggerControl:(UIControl *)c {
    if (!c) return;
    @try {
        if (c.allTargets.count == 0) {
            [c sendActionsForControlEvents:UIControlEventPrimaryActionTriggered];
        } else {
            [c sendActionsForControlEvents:UIControlEventTouchUpInside];
            // Some Swift buttons register only primaryAction; harmless if not received twice.
            if (c.allTargets.count == 0) [c sendActionsForControlEvents:UIControlEventPrimaryActionTriggered];
        }
    } @catch (NSException *e) {
        AM27LogException(@"TriggerControl", e);
    }
}

- (void)sendNative:(UIControl *)c fallback:(void (^)(void))fallback {
    if (c) {
        NSUInteger before = c.allTargets.count;
        [self am27lg_triggerControl:c];
        if (before > 0) return;
    }
    if (fallback) fallback();
}

- (void)prevTapped {
    [self am27lg_runPlayerCommand:^(MPMusicPlayerController *p) { [p skipToPreviousItem]; }];
    [self scheduleRefreshAfter:0.25];
}

- (void)nextTapped {
    [self am27lg_runPlayerCommand:^(MPMusicPlayerController *p) { [p skipToNextItem]; }];
    [self scheduleRefreshAfter:0.25];
}

- (void)scheduleRefreshAfter:(NSTimeInterval)delay {
    __weak AM27LiquidGlassBar *wself = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        AM27LiquidGlassBar *s = wself;
        if (!s || s.stopped) return;
        [s refreshMetadata];
        [s updatePlayIcon];
    });
}

- (void)playTapped {
    BOOL wasPlaying = [self am27lg_inferPlaying];
    BOOL next = !wasPlaying;
    _manualPlaying = next;
    _manualPlayingUntil = CACurrentMediaTime() + 1.5;
    [self am27lg_runPlayerCommand:^(MPMusicPlayerController *p) {
        if (next) [p play]; else [p pause];
    }];
    _isPlaying = next;
    [self updatePlayIcon];
    [self scheduleRefreshAfter:0.35];
}

- (void)lyricsTapped {
    if (self.nativeLyricsButton) {
        [self am27lg_triggerControl:self.nativeLyricsButton];
        return;
    }
    [self am27lg_openNowPlayingThenFind:@"lyrics"];
}

- (void)queueTapped {
    if (self.nativeQueueButton) {
        [self am27lg_triggerControl:self.nativeQueueButton];
        return;
    }
    [self am27lg_openNowPlayingThenFind:@"queue"];
}

- (BOOL)am27lg_presentNowPlaying {
    UIView *host = self.hostView;
    if (!host) return NO;
    // Preferred: activate the native mini-player's own presentation interaction.
    UIView *v = host;
    NSInteger depth = 0;
    while (v && depth++ < 8) {
        for (id inter in v.interactions) {
            NSString *cn = NSStringFromClass([inter class]) ?: @"";
            if (![cn containsString:@"PalettePresentationInteraction"]) continue;
            SEL sel = NSSelectorFromString(@"tapGestureRecognized:");
            if ([inter respondsToSelector:sel]) {
                id gr = AM27LGKVC(inter, @"tapGestureRecognizer");
                if (gr) {
                    @try {
                        ((void (*)(id, SEL, id))objc_msgSend)(inter, sel, gr);
                        AM27Log(@"liquid bar open NowPlaying via PalettePresentationInteraction");
                        return YES;
                    } @catch (NSException *e) { (void)e; }
                }
            }
        }
        v = v.superview;
    }
    // Fallback: UIKit accessibility activation on the bar host (opens Now Playing in Music).
    @try {
        if ([host respondsToSelector:sel_registerName("accessibilityActivate")]) {
            BOOL ok = ((BOOL (*)(id, SEL))objc_msgSend)(host, sel_registerName("accessibilityActivate"));
            if (ok) {
                AM27Log(@"liquid bar open NowPlaying via accessibilityActivate");
                return YES;
            }
        }
    } @catch (NSException *e) { (void)e; }
    return NO;
}

- (BOOL)am27lg_findAndTapControlFor:(NSString *)kind {
    if (![NSThread isMainThread]) return NO;
    NSArray<NSString *> *keys = [kind isEqualToString:@"queue"]
        ? @[@"待播", @"播放队列", @"队列", @"queue", @"up next"]
        : @[@"歌词", @"lyrics", @"lyric"];
    __weak AM27LiquidGlassBar *wself = self;
    NSMutableArray<UIView *> *roots = [NSMutableArray array];
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        for (UIWindow *w in ((UIWindowScene *)scene).windows) [roots addObject:w];
    }
    for (UIWindow *w in UIApplication.sharedApplication.windows) [roots addObject:w];
    NSMutableArray<UIView *> *q = [roots mutableCopy];
    NSUInteger qi = 0, guard = 0;
    while (qi < q.count && guard++ < 2500) {
        UIView *v = q[qi++];
        if (v == wself) continue; // never tap our own bar
        for (UIView *sub in v.subviews) if (sub != wself) [q addObject:sub];
        if (![v isKindOfClass:[UIControl class]] || !v.window || v.hidden || v.alpha < 0.05) continue;
        NSString *lab = [v accessibilityLabel] ?: @"";
        NSString *ident = [v accessibilityIdentifier] ?: @"";
        NSString *hint = [v accessibilityHint] ?: @"";
        NSString *sig2 = [NSString stringWithFormat:@"%@ %@ %@", lab, ident, hint];
        NSString *lower = sig2.lowercaseString;
        for (NSString *k in keys) {
            if ([sig2 containsString:k] || [lower containsString:k.lowercaseString]) {
                AM27Log(@"liquid bar %@ tapped native control %@ label=%@", kind, NSStringFromClass([v class]), v.accessibilityLabel ?: @"");
                [wself am27lg_triggerControl:(UIControl *)v];
                return YES;
            }
        }
    }
    return NO;
}

- (void)am27lg_openNowPlayingThenFind:(NSString *)kind {
    if (![NSThread isMainThread]) return;
    if ([self am27lg_findAndTapControlFor:kind]) return;
    [self am27lg_presentNowPlaying];
    __weak AM27LiquidGlassBar *wself = self;
    const NSTimeInterval delays[] = {0.35, 0.75, 1.25};
    for (NSUInteger i = 0; i < sizeof(delays) / sizeof(delays[0]); i++) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delays[i] * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            AM27LiquidGlassBar *s = wself;
            if (!s || s.stopped) return;
            [s am27lg_findAndTapControlFor:kind];
        });
    }
}

- (void)handleSwipeUp:(UISwipeGestureRecognizer *)g {
    if (g.state != UIGestureRecognizerStateEnded) return;
    if (UIAccessibilityIsReduceMotionEnabled()) { [self tryExpandNative]; return; }
    [UIView animateWithDuration:AM27LG_EXPAND_RESPONSE delay:0
         usingSpringWithDamping:AM27LG_EXPAND_DAMPING initialSpringVelocity:0.0
                        options:UIViewAnimationOptionAllowUserInteraction
                     animations:^{ self.transform = CGAffineTransformMakeScale(1.03, 1.03); }
                     completion:^(BOOL finished) {
        [UIView animateWithDuration:0.18 animations:^{ self.transform = CGAffineTransformIdentity; } completion:^(BOOL f2) {
            [self tryExpandNative];
        }];
    }];
}

- (void)tryExpandNative {
    if (self.nativeExpandButton) {
        [self am27lg_triggerControl:self.nativeExpandButton];
        return;
    }
    [self am27lg_presentNowPlaying];
}

#pragma mark - Minimize

- (void)setMinimized:(BOOL)minimized animated:(BOOL)animated {
    if (_minimized == minimized) return;
    _minimized = minimized;
    void (^changes)(void) = ^{
        if (minimized) {
            self.airplayView.alpha = 0.0;
            self.lyricsButton.alpha = 0.0;
            self.queueButton.alpha = 0.0;
        }
        [self updateFrameInWindow];
        [self setNeedsLayout];
        [self layoutIfNeeded];
        if (!minimized) {
            self.airplayView.alpha = 1.0;
            self.lyricsButton.alpha = 1.0;
            self.queueButton.alpha = 1.0;
        }
    };
    if (animated && !UIAccessibilityIsReduceMotionEnabled()) {
        [UIView animateWithDuration:AM27LG_MINIMIZE_DURATION delay:0 options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction animations:changes completion:nil];
    } else {
        changes();
    }
}

@end

#pragma mark - Host integration

static NSString *AM27LGAncestorSummary(UIView *host) {
    NSMutableString *ms = [NSMutableString string];
    UIView *v = host;
    NSInteger depth = 0;
    while (v && depth++ < 9) {
        [ms appendFormat:@"%@[%.0fx%.0f]%@", NSStringFromClass([v class]), v.bounds.size.width, v.bounds.size.height,
         v.superview ? @" <- " : @""];
        v = v.superview;
    }
    return ms;
}

static void AM27LiquidBarApplyNow(UIView *miniPlayerView);

/// Public entry: ALWAYS deferred to the next main-queue turn and coalesced per host view.
/// This guarantees we never mutate the view hierarchy inside Music's own viewWillAppear /
/// addSubview / layout callbacks (the crash log showed `_addSubview -> viewWillAppear ->
/// AM27LiquidBarApply`, a re-entrant mount while UIKit was already appearing the view).
void AM27LiquidBarApply(UIView *miniPlayerView) {
    if (!miniPlayerView) return;
    if (![NSThread isMainThread]) {
        __weak UIView *wv = miniPlayerView;
        dispatch_async(dispatch_get_main_queue(), ^{ UIView *v = wv; if (v) AM27LiquidBarApply(v); });
        return;
    }
    static char kAM27LGApplyQueuedKey;
    if (objc_getAssociatedObject(miniPlayerView, &kAM27LGApplyQueuedKey) != nil) return;
    objc_setAssociatedObject(miniPlayerView, &kAM27LGApplyQueuedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    __weak UIView *wv = miniPlayerView;
    dispatch_async(dispatch_get_main_queue(), ^{
        UIView *v = wv;
        if (!v) return;
        objc_setAssociatedObject(v, &kAM27LGApplyQueuedKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        AM27LiquidBarApplyNow(v);
    });
}

static void AM27LiquidBarApplyNow(UIView *miniPlayerView) {
    if (!miniPlayerView) return;
    if (![NSThread isMainThread]) {
        __weak UIView *wv = miniPlayerView;
        dispatch_async(dispatch_get_main_queue(), ^{ UIView *v = wv; if (v) AM27LiquidBarApply(v); });
        return;
    }
    @try {
        AM27Settings *s = AM27Settings.shared;
        BOOL active = s.enabled && !s.safeMode && s.liquidBarEnabled;
        AM27LiquidGlassBar *bar = objc_getAssociatedObject(miniPlayerView, &kAM27LGBarKey);
        NSDictionary *orig = objc_getAssociatedObject(miniPlayerView, &kAM27LGHostOrigKey);
        if (!active) {
            AM27LiquidBarUpdateBottomBackdrop(miniPlayerView, NO);
            if (bar) {
                [bar am27lg_applyNativeBackdropClear:NO];
                [bar stop];
                [bar removeFromSuperview];
                objc_setAssociatedObject(miniPlayerView, &kAM27LGBarKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
            if (orig) {
                miniPlayerView.backgroundColor = (orig[@"bg"] == [NSNull null]) ? nil : (UIColor *)orig[@"bg"];
                CGColorRef lbg = (orig[@"layerBg"] == [NSNull null]) ? NULL : ((UIColor *)orig[@"layerBg"]).CGColor;
                miniPlayerView.layer.backgroundColor = lbg;
                miniPlayerView.clipsToBounds = [orig[@"clips"] boolValue];
                objc_setAssociatedObject(miniPlayerView, &kAM27LGHostOrigKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
            if (bar) [bar restoreNativeHidden];
            else {
                for (UIView *sub in miniPlayerView.subviews) {
                    id h = objc_getAssociatedObject(sub, &kAM27LGHiddenByBarKey);
                    if (h) sub.hidden = [h boolValue];
                    objc_setAssociatedObject(sub, &kAM27LGHiddenByBarKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                }
            }
            id origHidden = objc_getAssociatedObject(miniPlayerView, &kAM27LGHostHiddenByBarKey);
            if (origHidden != nil) {
                miniPlayerView.hidden = [origHidden boolValue];
                objc_setAssociatedObject(miniPlayerView, &kAM27LGHostHiddenByBarKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
            return;
        }
        if (!orig) {
            NSMutableDictionary *d = [NSMutableDictionary dictionary];
            d[@"bg"] = miniPlayerView.backgroundColor ?: (id)[NSNull null];
            d[@"layerBg"] = miniPlayerView.layer.backgroundColor ? (id)[UIColor colorWithCGColor:miniPlayerView.layer.backgroundColor] : (id)[NSNull null];
            d[@"clips"] = @(miniPlayerView.clipsToBounds);
            orig = d;
            objc_setAssociatedObject(miniPlayerView, &kAM27LGHostOrigKey, d, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        if (!bar) {
            bar = [[AM27LiquidGlassBar alloc] initWithHostView:miniPlayerView];
            objc_setAssociatedObject(miniPlayerView, &kAM27LGBarKey, bar, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            AM27Log(@"liquid glass floating bar created for %@", NSStringFromClass([miniPlayerView class]));
        }
        bar.hostView = miniPlayerView;
        // Hide native mini-player visuals (still alive and able to receive forwarded actions).
        // Re-assert on every apply and in the bar tick so Music cannot re-show them.
        [bar reassertNativeHidden];
        miniPlayerView.backgroundColor = [UIColor clearColor];
        miniPlayerView.layer.backgroundColor = [UIColor clearColor].CGColor;
        miniPlayerView.clipsToBounds = NO;
        [bar attachToHostWindow];
        AM27LiquidBarUpdateBottomBackdrop(miniPlayerView, YES);
        AM27Log(@"liquid bar attached host=%@ hostFrame=%@ window=%@ super=%@ barFrame=%@ ancestors=%@",
                NSStringFromClass([miniPlayerView class]), NSStringFromCGRect(miniPlayerView.bounds),
                NSStringFromClass([miniPlayerView.window class]), NSStringFromClass([bar.superview class]),
                NSStringFromCGRect(bar.frame), AM27LGAncestorSummary(miniPlayerView));
        [bar refreshFromHost];
        AM27Log(@"liquid bar apply done hostHidden=%d barHidden=%d nativeSubviews=%lu",
                miniPlayerView.hidden ? 1 : 0, bar.hidden ? 1 : 0,
                (unsigned long)miniPlayerView.subviews.count);
    } @catch (NSException *e) {
        AM27LogException(@"LiquidBarApply", e);
    }
}

/// Lightweight, layout-safe entry point for MiniPlayerViewController -viewDidLayoutSubviews.
/// Never performs BFS / metadata refresh; just re-attaches and keeps native UI hidden.
void AM27LiquidBarReassert(UIView *miniPlayerView) {
    if (!miniPlayerView) return;
    if (![NSThread isMainThread]) {
        __weak UIView *wv = miniPlayerView;
        dispatch_async(dispatch_get_main_queue(), ^{ UIView *v = wv; if (v) AM27LiquidBarReassert(v); });
        return;
    }
    @try {
        AM27Settings *s = AM27Settings.shared;
        if (!(s.enabled && !s.safeMode && s.liquidBarEnabled)) return;
        AM27LiquidGlassBar *bar = objc_getAssociatedObject(miniPlayerView, &kAM27LGBarKey);
        if (!bar) {
            static char kAM27LGScheduledKey;
            if (objc_getAssociatedObject(miniPlayerView, &kAM27LGScheduledKey) == nil) {
                objc_setAssociatedObject(miniPlayerView, &kAM27LGScheduledKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                __weak UIView *wv = miniPlayerView;
                dispatch_async(dispatch_get_main_queue(), ^{
                    UIView *v = wv;
                    if (!v) return;
                    objc_setAssociatedObject(v, &kAM27LGScheduledKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                    AM27LiquidBarApply(v);
                });
            }
            return;
        }
        if (bar.hostView != miniPlayerView) bar.hostView = miniPlayerView;
        if (bar.superview != miniPlayerView) {
            // Re-attachment is deferred out of the layout callback (no hierarchy mutation
            // inside -viewDidLayoutSubviews). Coalesce with the existing pending key.
            static char kAM27LGRelayoutKey;
            if (objc_getAssociatedObject(miniPlayerView, &kAM27LGRelayoutKey) == nil) {
                objc_setAssociatedObject(miniPlayerView, &kAM27LGRelayoutKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                __weak UIView *wh = miniPlayerView;
                dispatch_async(dispatch_get_main_queue(), ^{
                    UIView *h = wh;
                    if (!h) return;
                    objc_setAssociatedObject(h, &kAM27LGRelayoutKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                    AM27LiquidBarApply(h);
                });
            }
        } else {
            [bar reassertNativeHidden];
            [bar updateFrameInWindow];
        }
    } @catch (NSException *e) {
        AM27LogException(@"LiquidBarReassert", e);
    }
}
