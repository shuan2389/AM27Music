//
//  Tweak.m
//  AM27 Music — v0.2.0 (M1 theme layer + M2 cover-colour page backdrop).
//
//  M1 (0.1.0):
//    [1] Blue accent colour  (window tint, sidebar, mini player, Now Playing, nav bars)
//    [2] Appearance surfaces (glass / tinted) on PaletteContainerView, MiniPlayerViewController,
//        MusicApplication.NavigationBar
//  M2 (0.2.0):
//    [3] Full-page artwork-derived backdrop (cover colour wash + blurred artwork) on
//        Album / Playlist detail (generic ContainerDetailViewController subclasses),
//        catalog artist / JS pages (JSDrivenViewController) and Library pages
//        (LibraryRecentlyAddedViewController, LibraryViewController).
//        Colour is analysed from the largest visible artwork image in the page
//        (MPArtworkColorAnalyzer if available, else our own 16x16 average fallback).
//
//  Everything is:
//    - gated by per-feature switches in com.am27.music.plist
//    - hooked dynamically by runtime class-name string + MSHookMessageEx
//    - wrapped in @try/@catch; any failure falls back to the original UI
//    - logged with the [AM27] prefix
//

#import "AM27Common.h"
#import "AM27LiquidGlassBar.h"
#import <objc/runtime.h>
#import <objc/message.h>
#import <substrate.h>
#import <os/log.h>
#import <CoreImage/CoreImage.h>
#import <AVFoundation/AVFoundation.h>
#import <string.h>
#import <stdlib.h>
#import <dlfcn.h>
#import <malloc/malloc.h>
#import <mach/mach.h>
#import <mach/vm_region.h>

#pragma mark - Globals

static int gAM27HooksInstalled = 0;
static int gAM27ActiveCoverPages = 0;

// Page-derived chrome colours: top nav bar and bottom mini-player bar follow the
// currently visible cover page so no bar looks detached from the main backdrop.
static __weak UIViewController *gAM27CurrentCoverVC = nil;
// v0.9.7: the single visible artist page currently owning the transparent nav bar.
static __weak UIViewController *gAM27ArtistNavOwner = nil;
static __weak UINavigationBar *gAM27ArtistNavBar = nil;
// v0.9.8: YES only while the hero cover is actually visible underneath the nav bar.
static BOOL gAM27ArtistNavCoverVisible = NO;
static CFAbsoluteTime gAM27ArtistNavResizeHoldUntil = 0.0;
static NSUInteger gAM27ArtistNavResizeGen = 0;
static CGFloat gAM27ArtistNavLastBarW = 0.0;
static UIColor *gAM27PageTopColor = nil;
static UIColor *gAM27PageBottomColor = nil;
// v0.9.7: last adopted cover colour, used as the transition placeholder so a pushed cover
// page never presents its factory-white root for the frames before its own colour is known.
static UIColor *gAM27LastCoverBaseColor = nil;
static CFAbsoluteTime gAM27LastCoverColorAt = 0.0;
// v0.9.21: stable native bottom-bar backdrop. The native PaletteContainerView blur used to
// sample scrolling artwork/text underneath it, making the bottom bar's colour jump while
// scrolling. We keep the native UIVisualEffectView material but place an opaque, page-matched
// colour behind it (recomputed only when the page itself changes, never during scroll).
static UIColor *gAM27StableBottomGradient = nil;   // gradient bottom stop of active page
static UIColor *gAM27StableBottomImgAvg = nil;     // average colour of blurred artwork layer
static CGFloat gAM27StableBottomArtOpacity = 0.0;  // opacity of artwork wash on the page
static __weak UIViewController *gAM27StableBottomOwner = nil;
static void AM27RefreshBottomBarStableColor(void);

static char kAM27SurfaceOverlayKey;
static char kAM27SurfaceStyleKey;
static char kAM27SurfaceColorKey;
static char kAM27OrigValuesKey;
static char kAM27NavSigKey;
static char kAM27NavBgOrigHiddenKey;
static char kAM27WindowSigKey;
static char kAM27PageStateKey;
static char kAM27PageOwnerKey;
static char kAM27ArtistStickyKey;
static char kAM27ArtistHostKey;
static char kAM27ArtistInsetKey;
static char kAM27LastHeavyApplyKey;
static char kAM27DeferredHeavyKey;
static char kAM27PinTitleKey;
static char kAM27PageCacheKeyResolved;
static char kAM27CellOwnerKey;
static char kAM27HeroCatalogKey;
static char kAM27HeroCatalogMissKey;
static char kAM27ArtistHeroViewKey;
static char kAM27ArtistHeroMissKey;

#pragma mark - Small helpers

static Class AM27FindClass(NSArray<NSString *> *names) {
    for (NSString *n in names) {
        Class c = objc_getClass(n.UTF8String);
        if (c) return c;
    }
    return Nil;
}

static id AM27Get(id obj, NSString *selName) {
    if (!obj) return nil;
    SEL sel = NSSelectorFromString(selName);
    if (![obj respondsToSelector:sel]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(obj, sel);
}

/// Safe colour alpha: some dynamic / pattern UIColors can transiently have a null CGColor.
static CGFloat AM27ColorAlpha(UIColor *c) {
    if (![c isKindOfClass:[UIColor class]]) return 0.0;
    CGColorRef cg = NULL;
    @try { cg = c.CGColor; } @catch (NSException *e) { cg = NULL; }
    return cg ? CGColorGetAlpha(cg) : 0.0;
}

static NSInteger AM27ColorSignature(UIColor *c) {
    if (![c isKindOfClass:[UIColor class]]) return 0;
    CGFloat r = 0, g = 0, b = 0, a = 0;
    if (![c getRed:&r green:&g blue:&b alpha:&a]) return 0;
    return (NSInteger)(((int)round(r * 255.0) << 24) | ((int)round(g * 255.0) << 16) |
                       ((int)round(b * 255.0) << 8) | (int)round(a * 255.0));
}

/// Read an object-typed ivar by name (walks superclasses). Safe: only '@' encodings.
static id AM27Ivar(id obj, const char *name) {
    if (!obj) return nil;
    Class cls = object_getClass(obj);
    Ivar iv = NULL;
    while (cls && !(iv = class_getInstanceVariable(cls, name))) {
        cls = class_getSuperclass(cls);
    }
    if (!iv) return nil;
    const char *enc = ivar_getTypeEncoding(iv);
    if (!enc || enc[0] != '@') return nil;
    @try {
        return object_getIvar(obj, iv);
    } @catch (NSException *e) {
        return nil;
    }
}

static NSMutableDictionary *AM27OrigDict(id obj) {
    NSMutableDictionary *d = objc_getAssociatedObject(obj, &kAM27OrigValuesKey);
    if (!d) {
        d = [NSMutableDictionary dictionary];
        objc_setAssociatedObject(obj, &kAM27OrigValuesKey, d, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return d;
}

#pragma mark - Background memory (for restoring original backgrounds)

static void AM27RememberAndSetBackground(UIView *v, UIColor *newColor, NSString *slot) {
    if (!v) return;
    @try {
        NSMutableDictionary *d = AM27OrigDict(v);
        if (!d[slot]) {
            UIColor *orig = v.backgroundColor;
            d[slot] = orig ?: (id)[NSNull null];
        }
        if (v.backgroundColor != newColor && ![v.backgroundColor isEqual:newColor]) {
            v.backgroundColor = newColor;
        }
    } @catch (NSException *e) {
        AM27LogException(@"RememberAndSetBackground", e);
    }
}

static void AM27RestoreBackground(UIView *v, NSString *slot) {
    if (!v) return;
    @try {
        NSMutableDictionary *d = objc_getAssociatedObject(v, &kAM27OrigValuesKey);
        id orig = d[slot];
        if (!orig) return;
        UIColor *c = (orig == [NSNull null]) ? nil : (UIColor *)orig;
        if (v.backgroundColor != c && ![v.backgroundColor isEqual:c]) {
            v.backgroundColor = c;
        }
    } @catch (NSException *e) {
        AM27LogException(@"RestoreBackground", e);
    }
}

#pragma mark - Surface overlay (glass / tinted)  [M1]

static UIView *AM27CreateSurfaceOverlay(AM27AppearanceStyle style) {
    if (style == AM27AppearanceStyleTint) {
        UIView *v = [[UIView alloc] init];
        v.backgroundColor = AM27TintSurfaceColor();
        v.userInteractionEnabled = NO;
        v.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        v.isAccessibilityElement = NO;
        return v;
    }
    UIVisualEffectView *fx = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark]];
    fx.userInteractionEnabled = NO;
    fx.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    fx.isAccessibilityElement = NO;
    return fx;
}

static void AM27ApplySurfaceColored(UIView *host, NSString *slot, BOOL clearHost, UIColor *solidColor) {
    if (!host) return;
    if (![NSThread isMainThread]) {
        __weak UIView *weakHost = host;
        dispatch_async(dispatch_get_main_queue(), ^{
            UIView *h = weakHost;
            if (h) AM27ApplySurfaceColored(h, slot, clearHost, solidColor);
        });
        return;
    }
    @try {
        AM27Settings *s = AM27Settings.shared;
        BOOL active = s.enabled && !s.safeMode && s.appearanceEnabled;
        UIView *overlay = objc_getAssociatedObject(host, &kAM27SurfaceOverlayKey);
        NSNumber *curStyle = objc_getAssociatedObject(host, &kAM27SurfaceStyleKey);
        NSNumber *curColor = objc_getAssociatedObject(host, &kAM27SurfaceColorKey);

        if (!active) {
            if (overlay) overlay.hidden = YES;
            if (clearHost) AM27RestoreBackground(host, slot);
            return;
        }

        // A cover-colour page is visible: use one solid colour for the palette bar instead of
        // a dark/blur material, so the bottom bar matches the page background exactly.
        NSInteger wantedStyle = solidColor ? -1 : (NSInteger)s.appearanceStyle;
        NSInteger wantedColorSig = solidColor ? AM27ColorSignature(solidColor) : 0;
        BOOL styleChanged = overlay && curStyle && curStyle.integerValue != wantedStyle;
        BOOL colorChanged = overlay && solidColor && (!curColor || curColor.integerValue != wantedColorSig);
        if (styleChanged || colorChanged) {
            [overlay removeFromSuperview];
            objc_setAssociatedObject(host, &kAM27SurfaceOverlayKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            overlay = nil;
        }
        if (!overlay) {
            if (solidColor) {
                overlay = [[UIView alloc] init];
                overlay.backgroundColor = solidColor;
                overlay.userInteractionEnabled = NO;
                overlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
                overlay.isAccessibilityElement = NO;
            } else {
                overlay = AM27CreateSurfaceOverlay(s.appearanceStyle);
            }
            overlay.frame = host.bounds;
            [host insertSubview:overlay atIndex:0];
            objc_setAssociatedObject(host, &kAM27SurfaceOverlayKey, overlay, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            objc_setAssociatedObject(host, &kAM27SurfaceStyleKey, @(wantedStyle), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            objc_setAssociatedObject(host, &kAM27SurfaceColorKey, @(wantedColorSig), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            AM27Log(@"surface overlay added to %@ (style=%@, frame=%@)", NSStringFromClass([host class]),
                    solidColor ? @"page-colour" : (s.appearanceStyle == AM27AppearanceStyleTint ? @"tint" : @"glass"),
                    NSStringFromCGRect(host.bounds));
        }
        overlay.hidden = NO;
        if (!CGRectEqualToRect(overlay.frame, host.bounds)) {
            overlay.frame = host.bounds;
        }
        if (clearHost) AM27RememberAndSetBackground(host, [UIColor clearColor], slot);
    } @catch (NSException *e) {
        AM27LogException(@"ApplySurface", e);
    }
}

static void AM27ApplySurface(UIView *host, NSString *slot, BOOL clearHost) {
    AM27ApplySurfaceColored(host, slot, clearHost, nil);
}

/// v0.9.19: clear/restore UIVisualEffectView backdrops inside a bottom PaletteContainerView.
/// The native bottom bar keeps MiniPlayerViewController.view inside a UIVisualEffectView's
/// contentView, so the effect view must stay visible (it hosts us) but have `effect = nil`.
static void AM27PaletteApplyEffectViews(UIView *root, NSMutableDictionary *d, BOOL clear) {
    if (!root) return;
    NSMutableArray *stack = [NSMutableArray arrayWithObject:root];
    NSInteger guard = 0;
    Class glassBarCls = NSClassFromString(@"AM27LiquidGlassBar");
    while (stack.count > 0 && guard++ < 200) {
        UIView *v = stack.lastObject; [stack removeLastObject];
        // Never touch our own floating bar's glass blur view, which lives inside the host.
        if (glassBarCls && [v isKindOfClass:glassBarCls]) continue;
        for (UIView *sub in v.subviews) [stack addObject:sub];
        if (![v isKindOfClass:[UIVisualEffectView class]]) continue;
        UIVisualEffectView *fx = (UIVisualEffectView *)v;
        NSString *ek = [NSString stringWithFormat:@"palette_liquid_fxEffect_%p", fx];
        if (clear) {
            if (!d[ek]) d[ek] = fx.effect ?: (id)[NSNull null];
            if (fx.effect != nil) fx.effect = nil;
        } else if (d[ek]) {
            id orig = d[ek];
            fx.effect = (orig == [NSNull null]) ? nil : (UIVisualEffect *)orig;
            [d removeObjectForKey:ek];
        }
    }
}

static UIColor *AM27StableBottomEffectiveColor(void) {
    if (!gAM27StableBottomGradient) return nil;
    if (!gAM27StableBottomImgAvg || gAM27StableBottomArtOpacity <= 0.001) return gAM27StableBottomGradient;
    CGFloat br=0,bg=0,bb=0,ba=1,ir=0,ig=0,ib=0,ia=1;
    if (![gAM27StableBottomGradient getRed:&br green:&bg blue:&bb alpha:&ba]) return gAM27StableBottomGradient;
    if (![gAM27StableBottomImgAvg getRed:&ir green:&ig blue:&ib alpha:&ia]) return gAM27StableBottomGradient;
    CGFloat t = MIN(1.0, MAX(0.0, gAM27StableBottomArtOpacity));
    return [UIColor colorWithRed:br*(1.0-t)+ir*t green:bg*(1.0-t)+ig*t blue:bb*(1.0-t)+ib*t alpha:1.0];
}

/// Restore the native palette's own stable-background tweaks (called when leaving native mode
/// or when the active cover page is gone).
static void AM27PaletteRestoreStableNative(UIView *v, NSMutableDictionary *d, UIView *bgView) {
    if (!v) return;
    AM27RestoreBackground(v, @"palette_stable_bg");
    if (bgView && d[@"palette_stable_bgSaved"]) {
        AM27RestoreBackground(bgView, @"palette_stable_bgInner");
        // remove marker so a new page stores the true original again
        [d removeObjectForKey:@"palette_stable_bgSaved"];
    }
    for (NSString *key in @[@"gradientLayer", @"destOverLayer"]) {
        id layerObj = AM27Ivar(v, key.UTF8String);
        if (![layerObj isKindOfClass:[CALayer class]]) continue;
        CALayer *l = (CALayer *)layerObj;
        NSString *slot = [@"palette_stable_layerHidden_" stringByAppendingString:key];
        if (d[slot]) { l.hidden = [d[slot] boolValue]; [d removeObjectForKey:slot]; }
    }
}

static void AM27PaletteApply(UIView *v) {
    if (!v) return;
    @try {
        // v0.9.2: top/bottom bars keep their native appearance by default.
        UIView *overlay = objc_getAssociatedObject(v, &kAM27SurfaceOverlayKey);
        if (overlay) overlay.hidden = YES;
        NSMutableDictionary *d = AM27OrigDict(v);
        id bg = AM27Ivar(v, "backgroundView");
        UIView *bgView = [bg isKindOfClass:[UIView class]] ? (UIView *)bg : nil;
        AM27Settings *s = AM27Settings.shared;
        BOOL liquid = s.enabled && !s.safeMode && s.liquidBarEnabled;
        if (liquid) {
            // Leaving native mode: restore any stable-native tweaks first.
            AM27PaletteRestoreStableNative(v, d, bgView);
            // v0.9.18: the floating Liquid Glass bar replaces the native full-width bar.
            // Hide the palette's own frosted/gradient backdrop so only the 640pt pill remains.
            AM27RememberAndSetBackground(v, [UIColor clearColor], @"palette_bg");
            if (bgView) {
                if (!d[@"palette_liquid_bgHidden"]) d[@"palette_liquid_bgHidden"] = @(bgView.hidden);
                bgView.hidden = YES;
                AM27RememberAndSetBackground(bgView, [UIColor clearColor], @"palette_bg_inner");
            }
            for (NSString *key in @[@"gradientLayer", @"destOverLayer"]) {
                id layerObj = AM27Ivar(v, key.UTF8String);
                if (![layerObj isKindOfClass:[CALayer class]]) continue;
                CALayer *l = (CALayer *)layerObj;
                NSString *slot = [@"palette_liquid_layerHidden_" stringByAppendingString:key];
                if (!d[slot]) d[slot] = @(l.hidden);
                l.hidden = YES;
            }
            for (NSString *key in @[@"$__lazy_storage_$_separator", @"separator"]) {
                id sep = AM27Ivar(v, key.UTF8String);
                if (![sep isKindOfClass:[UIView class]]) continue;
                UIView *sv = (UIView *)sep;
                NSString *slot = [@"palette_liquid_sepHidden_" stringByAppendingString:key];
                if (!d[slot]) d[slot] = @(sv.hidden);
                sv.hidden = YES;
            }
            // v0.9.19: kill the UIVisualEffectView backdrop itself (it stays in the hierarchy
            // because MiniPlayerViewController.view lives inside its contentView).
            AM27PaletteApplyEffectViews(v, d, YES);
            return;
        }
        // Leave Liquid Glass mode: restore anything we hid for the floating bar first.
        AM27PaletteApplyEffectViews(v, d, NO);
        if (bgView && d[@"palette_liquid_bgHidden"]) {
            bgView.hidden = [d[@"palette_liquid_bgHidden"] boolValue];
            [d removeObjectForKey:@"palette_liquid_bgHidden"];
        }
        for (NSString *key in @[@"gradientLayer", @"destOverLayer"]) {
            id layerObj = AM27Ivar(v, key.UTF8String);
            if (![layerObj isKindOfClass:[CALayer class]]) continue;
            CALayer *l = (CALayer *)layerObj;
            NSString *slot = [@"palette_liquid_layerHidden_" stringByAppendingString:key];
            if (d[slot]) { l.hidden = [d[slot] boolValue]; [d removeObjectForKey:slot]; }
        }
        for (NSString *key in @[@"$__lazy_storage_$_separator", @"separator"]) {
            id sep = AM27Ivar(v, key.UTF8String);
            if (![sep isKindOfClass:[UIView class]]) continue;
            UIView *sv = (UIView *)sep;
            NSString *slot = [@"palette_liquid_sepHidden_" stringByAppendingString:key];
            if (d[slot]) { sv.hidden = [d[slot] boolValue]; [d removeObjectForKey:slot]; }
        }
        // v0.9.2: restore the palette's native background / gradient layers.
        AM27RestoreBackground(v, @"palette_bg");
        if (bgView) AM27RestoreBackground(bgView, @"palette_bg_inner");
        for (NSString *key in @[@"gradientLayer", @"destOverLayer"]) {
            id layerObj = AM27Ivar(v, key.UTF8String);
            if (![layerObj isKindOfClass:[CALayer class]]) continue;
            CALayer *l = (CALayer *)layerObj;
            NSString *slot = [@"palette_hidden_" stringByAppendingString:key];
            if (d[slot]) l.hidden = [d[slot] boolValue];
        }
        // v0.9.21: native frosted-glass bar stability. Keep the native UIVisualEffectView
        // material, but paint an opaque page-matched colour on the palette container behind
        // it, so the blur no longer samples scrolling content (no colour jumping).
        UIColor *stable = (s.enabled && !s.safeMode && s.coverBackground && v.window != nil)
                          ? AM27StableBottomEffectiveColor() : nil;
        if (stable) {
            if (bgView && ![bgView isKindOfClass:[UIVisualEffectView class]]) {
                if (!d[@"palette_stable_bgSaved"]) d[@"palette_stable_bgSaved"] = @YES;
                AM27RememberAndSetBackground(bgView, [UIColor clearColor], @"palette_stable_bgInner");
            }
            AM27RememberAndSetBackground(v, stable, @"palette_stable_bg");
            for (NSString *key in @[@"gradientLayer", @"destOverLayer"]) {
                id layerObj = AM27Ivar(v, key.UTF8String);
                if (![layerObj isKindOfClass:[CALayer class]]) continue;
                CALayer *l = (CALayer *)layerObj;
                NSString *slot = [@"palette_stable_layerHidden_" stringByAppendingString:key];
                if (!d[slot]) d[slot] = @(l.hidden);
                if (!l.hidden) l.hidden = YES;
            }
        } else {
            AM27PaletteRestoreStableNative(v, d, bgView);
        }
    } @catch (NSException *e) {
        AM27LogException(@"PaletteApply", e);
    }
}

/// v0.9.21: recompute the native bottom palette's stable page-matched backing colour.
static void AM27RefreshBottomBarStableColor(void) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ AM27RefreshBottomBarStableColor(); });
        return;
    }
    @try {
        NSMutableArray<UIView *> *all = [NSMutableArray array];
        for (UIScene *sc in UIApplication.sharedApplication.connectedScenes) {
            if (![sc isKindOfClass:[UIWindowScene class]]) continue;
            for (UIWindow *w in ((UIWindowScene *)sc).windows) if (w) [all addObject:w];
        }
        if (all.count == 0) for (UIWindow *w in UIApplication.sharedApplication.windows) [all addObject:w];
        NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithArray:all];
        NSInteger guard = 0;
        while (stack.count > 0 && guard++ < 4000) {
            UIView *v = stack.lastObject; [stack removeLastObject];
            NSString *cn = NSStringFromClass([v class]) ?: @"";
            if ([cn hasSuffix:@"PaletteContainerView"]) {
                AM27PaletteApply(v);
                continue;
            }
            for (UIView *sub in v.subviews) [stack addObject:sub];
        }
    } @catch (NSException *e) { (void)e; }
}

/// Called by AM27LiquidGlassBar when the bar attaches/detaches. Finds the bottom palette
/// ancestor and re-applies it so the native mask disappears immediately (not only on the
/// next global refresh walk).
void AM27LiquidBarUpdateBottomBackdrop(UIView *hostView, BOOL active) {
    if (!hostView) return;
    if (![NSThread isMainThread]) {
        __weak UIView *wv = hostView;
        dispatch_async(dispatch_get_main_queue(), ^{ UIView *v = wv; if (v) AM27LiquidBarUpdateBottomBackdrop(v, active); });
        return;
    }
    @try {
        UIView *v = hostView.superview;
        NSInteger depth = 0;
        while (v && depth++ < 8) {
            NSString *cn = NSStringFromClass([v class]) ?: @"";
            // v0.9.19: match the real MusicApplication.PaletteContainerView only. The host is
            // wrapped in a nested `_TtCC...PaletteContainerView...ContainerView` whose name also
            // contains "PaletteContainer"; matching that wrapper broke the backdrop clear.
            if ([cn hasSuffix:@"PaletteContainerView"]) {
                AM27PaletteApply(v);
                return;
            }
            v = v.superview;
        }
    } @catch (NSException *e) { (void)e; }
}

static void AM27MiniPlayerApply(UIView *v) {
    // v0.9.14: the old custom glass overlay was removed; the bottom playback bar is now
    // the floating Liquid Glass bar implemented in AM27LiquidGlassBar.m.
    AM27LiquidBarApply(v);
}

#pragma mark - Accent helpers  [M1]

static void AM27ApplyAccentToView(UIView *v) {
    if (!v) return;
    @try {
        AM27Settings *s = AM27Settings.shared;
        if (!(s.enabled && !s.safeMode && s.accentBlue)) return;
        v.tintColor = AM27AccentBlueColor();
    } @catch (NSException *e) {
        AM27LogException(@"ApplyAccentToView", e);
    }
}

#pragma mark - Navigation bar appearance  [M1]

/// v0.9.7: hide / restore the Music nav bar's own frosted background views without touching
/// bar button content. Used only while a visible artist page owns the bar; every original
/// hidden flag is remembered per view and restored when the artist page goes away.
static BOOL AM27NavBarSubtreeHasInteractive(UIView *v) {
    if (!v) return NO;
    NSMutableArray<UIView *> *q = [NSMutableArray arrayWithObject:v];
    NSUInteger qi = 0;
    while (qi < q.count && qi < 40) {
        UIView *x = q[qi++];
        if ([x isKindOfClass:[UIControl class]]) return YES;
        NSString *cn = NSStringFromClass([x class]) ?: @"";
        if ([cn containsString:@"Button"] || [cn containsString:@"Label"]) return YES;
        for (UIView *sub in x.subviews) [q addObject:sub];
    }
    return NO;
}

static char kAM27NavBgOrigAlphaKey;
static char kAM27NavBgOrigEffectKey;
static char kAM27NavBgTargetTransKey;
static BOOL gAM27NavApplyImmediateOnce = NO;
static BOOL AM27ArtistNavIsResizing(void);
static void AM27NoteArtistPageResize(UIViewController *vc);

/// Collect exactly the Music-owned background containers that used to be toggled with
/// `hidden`: the partial background view plus the bar's frosted background subtree roots.
static NSArray<UIView *> *AM27NavBarBackgroundViews(UINavigationBar *bar, UIView **outPartial) {
    NSMutableArray<UIView *> *out = [NSMutableArray array];
    UIView *partial = nil;
    if (!bar) return out;
    partial = AM27Ivar(bar, "musicPartialBackgroundView");
    if ([partial isKindOfClass:[UIView class]] && !AM27NavBarSubtreeHasInteractive(partial)) {
        [out addObject:partial];
    } else {
        partial = nil;
    }
    if (outPartial) *outPartial = partial;
    NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:bar];
    NSInteger guard = 0;
    while (stack.count > 0 && guard++ < 96) {
        UIView *v = stack.lastObject;
        [stack removeLastObject];
        for (UIView *sub in v.subviews) {
            if (sub != partial && sub != bar) {
                NSString *cn = NSStringFromClass([sub class]) ?: @"";
                BOOL isBg = [sub isKindOfClass:[UIVisualEffectView class]] ||
                            [cn containsString:@"NavigationBarBackground"] ||
                            [cn containsString:@"UIBarBackground"];
                if (isBg && !AM27NavBarSubtreeHasInteractive(sub) && ![out containsObject:sub]) {
                    [out addObject:sub];
                }
            }
            if (sub.subviews.count) [stack addObject:sub];
        }
    }
    return out;
}

/// v0.9.11: fade the frosted mask instead of hard `hidden` toggles, so scrolling the cover
/// under / away from the bar never pops. Target state is stored per view and re-asserted
/// (not restarted) on every scroll tick, which still repairs Music's own re-showing of the
/// background without causing animation thrash.
static void AM27NavBarSetArtistTransparentLook(UINavigationBar *bar, BOOL transparent, BOOL animated) {
    if (!bar) return;
    @try {
        NSArray<UIView *> *views = AM27NavBarBackgroundViews(bar, NULL);
        BOOL hasState = NO;
        for (UIView *v in views) {
            if (objc_getAssociatedObject(v, &kAM27NavBgOrigHiddenKey) ||
                objc_getAssociatedObject(v, &kAM27NavBgTargetTransKey)) { hasState = YES; break; }
        }
        if (!hasState) animated = NO;
        if (gAM27NavApplyImmediateOnce) { gAM27NavApplyImmediateOnce = NO; animated = NO; }
        for (UIView *sub in views) {
            id prevH = objc_getAssociatedObject(sub, &kAM27NavBgOrigHiddenKey);
            id prevA = objc_getAssociatedObject(sub, &kAM27NavBgOrigAlphaKey);
            if (!prevH) {
                prevH = @(sub.hidden);
                prevA = @(sub.alpha);
                objc_setAssociatedObject(sub, &kAM27NavBgOrigHiddenKey, prevH, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                objc_setAssociatedObject(sub, &kAM27NavBgOrigAlphaKey, prevA, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                if ([sub isKindOfClass:[UIVisualEffectView class]]) {
                    UIVisualEffect *eff = ((UIVisualEffectView *)sub).effect;
                    objc_setAssociatedObject(sub, &kAM27NavBgOrigEffectKey, eff ?: (id)[NSNull null], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                }
            }
            CGFloat origAlpha = prevA ? [prevA doubleValue] : 1.0;
            // v0.9.12: at a native scroll edge Music may have hidden / zero-alphaed its own
            // frosted background before we first touched it. Restoring that snapshot left the
            // bar transparent over the page gradient (screenshots 1/2). While this page owns
            // the bar, the opaque state must always be the native frosted background: force
            // hidden=NO and a visible alpha (using the native 1.0 when the snapshot was 0).
            CGFloat targetAlpha = origAlpha > 0.02 ? origAlpha : 1.0;
            if ([sub isKindOfClass:[UIVisualEffectView class]] && ((UIVisualEffectView *)sub).effect == nil) {
                id eff = objc_getAssociatedObject(sub, &kAM27NavBgOrigEffectKey);
                if (eff && eff != [NSNull null]) ((UIVisualEffectView *)sub).effect = (UIVisualEffect *)eff;
            }
            NSNumber *oldTarget = objc_getAssociatedObject(sub, &kAM27NavBgTargetTransKey);
            BOOL sameTarget = oldTarget && (oldTarget.boolValue == transparent);
            objc_setAssociatedObject(sub, &kAM27NavBgTargetTransKey, @(transparent), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            BOOL animating = sub.layer.animationKeys.count > 0;
            if (transparent) {
                if (sameTarget) {
                    // Repair only if Music re-showed the background on its own.
                    if (!animating && (!sub.hidden && sub.alpha > 0.01)) {
                        if (animated) {
                            __weak UIView *wv = sub;
                            [UIView animateWithDuration:0.16 delay:0 options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionAllowAnimatedContent animations:^{
                                UIView *sv = wv; if (sv) sv.alpha = 0.0;
                            } completion:^(BOOL finished) {
                                UIView *sv = wv; if (!sv) return;
                                NSNumber *t = objc_getAssociatedObject(sv, &kAM27NavBgTargetTransKey);
                                if (t && t.boolValue) sv.hidden = YES;
                            }];
                        } else {
                            sub.alpha = 0.0;
                            sub.hidden = YES;
                        }
                    }
                    continue;
                }
                if (!animated) {
                    [sub.layer removeAllAnimations];
                    sub.hidden = YES;
                    sub.alpha = 0.0;
                } else {
                    sub.hidden = NO;
                    [sub.layer removeAllAnimations];
                    __weak UIView *wv = sub;
                    [UIView animateWithDuration:0.16 delay:0 options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionAllowAnimatedContent animations:^{
                        UIView *sv = wv; if (sv) sv.alpha = 0.0;
                    } completion:^(BOOL finished) {
                        UIView *sv = wv; if (!sv) return;
                        NSNumber *t = objc_getAssociatedObject(sv, &kAM27NavBgTargetTransKey);
                        if (t && t.boolValue) sv.hidden = YES;
                    }];
                }
            } else {
                if (sameTarget) {
                    if (!animating && (sub.hidden || sub.alpha < targetAlpha - 0.01)) {
                        sub.hidden = NO;
                        sub.alpha = targetAlpha;
                    }
                    continue;
                }
                if (!animated) {
                    [sub.layer removeAllAnimations];
                    sub.hidden = NO;
                    sub.alpha = targetAlpha;
                } else {
                    sub.hidden = NO;
                    [sub.layer removeAllAnimations];
                    __weak UIView *wv = sub;
                    [UIView animateWithDuration:0.16 delay:0 options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionAllowAnimatedContent animations:^{
                        UIView *sv = wv; if (sv) sv.alpha = targetAlpha;
                    } completion:^(BOOL finished) {
                        UIView *sv = wv; if (!sv) return;
                        NSNumber *t = objc_getAssociatedObject(sv, &kAM27NavBgTargetTransKey);
                        if (t && !t.boolValue) sv.hidden = NO;
                    }];
                }
            }
        }
    } @catch (NSException *e) { /* ignore */ }
}

/// Leaving the page restores the native mask at once (no fade ghost during pop/push).
static void AM27NavBarRestoreBackgroundsImmediate(UINavigationBar *bar) {
    if (!bar) return;
    @try {
        for (UIView *sub in AM27NavBarBackgroundViews(bar, NULL)) {
            id prevH = objc_getAssociatedObject(sub, &kAM27NavBgOrigHiddenKey);
            id prevA = objc_getAssociatedObject(sub, &kAM27NavBgOrigAlphaKey);
            [sub.layer removeAllAnimations];
            if (prevH) sub.hidden = [prevH boolValue];
            if (prevA) sub.alpha = [prevA doubleValue];
            objc_setAssociatedObject(sub, &kAM27NavBgOrigHiddenKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            objc_setAssociatedObject(sub, &kAM27NavBgOrigAlphaKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            objc_setAssociatedObject(sub, &kAM27NavBgOrigEffectKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            objc_setAssociatedObject(sub, &kAM27NavBgTargetTransKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
    } @catch (NSException *e) { /* ignore */ }
}

static void AM27TryAdoptCoverNavOwner(UINavigationBar *bar);

static void AM27ApplyNavigationBar(UINavigationBar *bar) {
    if (!bar) return;
    if (![NSThread isMainThread]) {
        __weak UINavigationBar *weakBar = bar;
        dispatch_async(dispatch_get_main_queue(), ^{
            UINavigationBar *b = weakBar;
            if (b) AM27ApplyNavigationBar(b);
        });
        return;
    }
    @try {
        AM27Settings *s = AM27Settings.shared;
        BOOL enabled = s.enabled && !s.safeMode;
        BOOL accent = enabled && s.accentBlue;
        // v0.9.2: keep the native top bar look. v0.9.8: only hide/restore the frosted
        // background views while the visible artist cover is underneath; never touch
        // standardAppearance / scrollEdgeAppearance / compactAppearance, so Music keeps its
        // own button/title styling (Back, star, More all stay visible) and no layout loop.
        // v0.9.31: self-heal cover nav ownership. Hiding/collapsing the iPad sidebar can
        // release the owner or replace the detail column's navigation bar; when a Music nav
        // bar lays out without a live owner, re-adopt the visible album/artist/playlist page
        // for this bar so all cover pages share the same mask remove/restore logic.
        if (enabled && s.coverBackground) AM27TryAdoptCoverNavOwner(bar);
        if (enabled && s.coverBackground && gAM27ArtistNavOwner && gAM27ArtistNavBar == bar) {
            // v0.9.34: bar width changes track sidebar collapse/expand. Start the resize hold
            // before deciding the mask state so intermediate animation frames never flash it.
            CGFloat bw = bar.bounds.size.width;
            if (gAM27ArtistNavLastBarW > 1.0 && fabs(bw - gAM27ArtistNavLastBarW) > 1.0) {
                AM27NoteArtistPageResize(gAM27ArtistNavOwner);
            }
            gAM27ArtistNavLastBarW = bw;
        }
        BOOL transparent = NO;
        UIViewController *navOwner = gAM27ArtistNavOwner;
        if (enabled && navOwner && gAM27ArtistNavBar == bar) {
            BOOL ownerUsable = navOwner.isViewLoaded && navOwner.view.window != nil;
            BOOL covered = NO;
            UINavigationController *nav = navOwner.navigationController;
            UIViewController *top = nav.topViewController;
            if (top && top != navOwner && !(top.isViewLoaded && [navOwner.view isDescendantOfView:top.view])) covered = YES;
            UIViewController *presented = navOwner.presentedViewController;
            if (presented && presented.isViewLoaded && presented.view.window) covered = YES;
            if (covered && AM27ArtistNavIsResizing() && ownerUsable &&
                navOwner.view.window == bar.window && !navOwner.view.hidden && navOwner.view.alpha > 0.01) {
                covered = NO;
            }
            if (ownerUsable && !covered && gAM27ArtistNavCoverVisible) transparent = YES;
        }
        BOOL owned = (enabled && navOwner && gAM27ArtistNavBar == bar);
        // While the sidebar animates, suppress the 0.16s fade so Music re-showing its own
        // frosted background is hidden on the same frame instead of flashing white.
        if (transparent && AM27ArtistNavIsResizing()) gAM27NavApplyImmediateOnce = YES;
        AM27NavBarSetArtistTransparentLook(bar, transparent, owned);
        NSInteger sig = (accent ? 1 : 0) | (transparent ? (1 << 16) : 0);
        NSNumber *prev = objc_getAssociatedObject(bar, &kAM27NavSigKey);
        // v0.9.12: re-assert the accent tint on every layout / state change. Music resets
        // the bar (and its Back / star / More controls) to red when it flips its own
        // transparent/opaque appearance; returning early on an unchanged signature used to
        // leave those controls red. Always write tintColor before the early return.
        NSMutableDictionary *orig = AM27OrigDict(bar);
        if (!orig[@"tintColor"]) {
            orig[@"tintColor"] = bar.tintColor ?: (id)[NSNull null];
        }
        if (accent) {
            UIColor *blue = AM27AccentBlueColor();
            if (!bar.tintColor || ![bar.tintColor isEqual:blue]) bar.tintColor = blue;
        } else if (!(prev && prev.integerValue == sig)) {
            id t = orig[@"tintColor"];
            bar.tintColor = (t == [NSNull null] || !t) ? nil : (UIColor *)t;
        }
        if (prev && prev.integerValue == sig) return;
        objc_setAssociatedObject(bar, &kAM27NavSigKey, @(sig), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        AM27Log(@"navbar styled: %@ (accent=%d transparent=%d)",
                NSStringFromClass([bar class]), accent, transparent);
    } @catch (NSException *e) {
        AM27LogException(@"ApplyNavigationBar", e);
    }
}

#pragma mark - Window accent  [M1]

static void AM27ApplyWindow(UIWindow *w) {
    if (!w) return;
    @try {
        AM27Settings *s = AM27Settings.shared;
        BOOL active = s.enabled && !s.safeMode && s.accentBlue;
        NSInteger sig = active ? 1 : 0;
        NSNumber *prev = objc_getAssociatedObject(w, &kAM27WindowSigKey);
        if (active) {
            UIColor *blue = AM27AccentBlueColor();
            if (!w.tintColor || ![w.tintColor isEqual:blue]) w.tintColor = blue;
        }
        if (prev && prev.integerValue == sig) return;

        NSMutableDictionary *orig = AM27OrigDict(w);
        if (!orig[@"tintColor"]) {
            orig[@"tintColor"] = w.tintColor ?: (id)[NSNull null];
        }
        if (!active) {
            id t = orig[@"tintColor"];
            w.tintColor = (t == [NSNull null]) ? nil : (UIColor *)t;
        }
        objc_setAssociatedObject(w, &kAM27WindowSigKey, @(sig), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        AM27Log(@"window accent %@ on %@", active ? @"applied" : @"restored", NSStringFromClass([w class]));
    } @catch (NSException *e) {
        AM27LogException(@"ApplyWindow", e);
    }
}

#pragma mark - M2: artwork-derived page backdrop

/// Backdrop is drawn with CALayers inserted behind every subview layer of the page's
/// root view. Using layers (instead of a backdrop subview) keeps the VC's `subviews`
/// array untouched, so container VCs that rely on subview order are not disturbed.
@interface AM27PageOwner : NSObject
@property (nonatomic, weak) UIViewController *vc;
@end
@implementation AM27PageOwner
@end

@interface AM27WeakObject : NSObject
@property (nonatomic, weak) id obj;
@end
@implementation AM27WeakObject
@end

@interface AM27PageState : NSObject
@property (nonatomic, strong) NSTimer *refreshTimer;
@property (nonatomic, assign) BOOL refreshScheduled;
@property (nonatomic, strong) CAGradientLayer *gradLayer;
@property (nonatomic, strong) CALayer *artLayer;
@property (nonatomic, strong) NSNumber *lastImageIdent;
@property (nonatomic, strong) NSNumber *pendingIdent;
@property (nonatomic, strong) UIColor *baseColor;
@property (nonatomic, strong) UIImage *blurredImage;
@property (nonatomic, assign) NSInteger styleApplied; // -1 unknown, 0 light, 1 dark
@property (nonatomic, assign) NSInteger retryCount;
@property (nonatomic, strong) NSMutableDictionary *jsOrigBgs; // key: "%p" of VC -> original UIColor or NSNull
@property (nonatomic, assign) BOOL deepCleared;
@property (nonatomic, assign) CGSize deepClearSize;
@property (nonatomic, assign) CFAbsoluteTime lastArtworkScan;
@property (nonatomic, assign) CFAbsoluteTime lastNativeCatalogScan;
@property (nonatomic, assign) CFAbsoluteTime lastScrollPulse;
@property (nonatomic, assign) BOOL thumbRequested;
@property (nonatomic, assign) CFAbsoluteTime lastMaintainLog;
@property (nonatomic, assign) BOOL maintainScheduled;
@property (nonatomic, assign) NSUInteger maintainGen;
@property (nonatomic, assign) CGSize lastLayoutSize;
@property (nonatomic, assign) BOOL didInitialMaintenance;
@property (nonatomic, assign) BOOL didSyncRootClear;
@property (nonatomic, assign) BOOL usedCachedColor;
@property (nonatomic, assign) BOOL placeholderApplied;
@property (nonatomic, assign) BOOL fullMaintainScheduled;
@property (nonatomic, assign) NSUInteger fullMaintainGen;
@property (nonatomic, strong) NSArray<UIView *> *cachedLists;
// v0.9.35: sidebar open/close transition smoothing (split-view backdrop + post-resize dissolve).
@property (nonatomic, strong) UIView *resizeSnapView;
@property (nonatomic, assign) NSUInteger resizeSnapGen;
@property (nonatomic, assign) CGFloat lastResizeWidth;
@end

@implementation AM27PageState
- (instancetype)init {
    self = [super init];
    if (self) {
        _styleApplied = -1;
        _jsOrigBgs = [NSMutableDictionary dictionary];
    }
    return self;
}
@end

/// Fallback average colour: draw image into a 16x16 RGBA bitmap and average opaque pixels.
static UIColor *AM27AverageColorFromImage(UIImage *image) {
    if (!image) return nil;
    @try {
        CGImageRef cg = image.CGImage;
        if (!cg) return nil;
        const int N = 16;
        unsigned char px[N * N * 4];
        memset(px, 0, sizeof(px));
        CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
        CGContextRef ctx = CGBitmapContextCreate(px, N, N, 8, N * 4, cs,
                                                 kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
        if (!ctx) {
            CGColorSpaceRelease(cs);
            return nil;
        }
        CGContextSetInterpolationQuality(ctx, kCGInterpolationMedium);
        CGContextDrawImage(ctx, CGRectMake(0, 0, N, N), cg);
        CGContextRelease(ctx);
        CGColorSpaceRelease(cs);
        double r = 0, g = 0, b = 0, w = 0;
        for (int i = 0; i < N * N; i++) {
            unsigned char a = px[i * 4 + 3];
            if (a == 0) continue;
            r += px[i * 4 + 0] * (a / 255.0);
            g += px[i * 4 + 1] * (a / 255.0);
            b += px[i * 4 + 2] * (a / 255.0);
            w += (a / 255.0);
        }
        if (w <= 0.0) return nil;
        return [UIColor colorWithRed:(r / w) / 255.0 green:(g / w) / 255.0 blue:(b / w) / 255.0 alpha:1.0];
    } @catch (NSException *e) {
        AM27LogException(@"AverageColorFromImage", e);
        return nil;
    }
}

/// Cover base colour: vibrant dominant colour (Apple Music-style). Samples a 24x24
/// image, ignores near-black / pure-white pixels, weights saturated mid-tones and picks
/// the strongest hue cluster (with neighbours), then clamps saturation/value so the
/// resulting page wash stays coordinated with the artwork without turning muddy.
static void AM27RGBToHSV(double r, double g, double b, double *hOut, double *sOut, double *vOut) {
    double mx = MAX(r, MAX(g, b));
    double mn = MIN(r, MIN(g, b));
    double v = mx;
    double d = mx - mn;
    double sat = (mx <= 0.0001) ? 0.0 : d / mx;
    double h = 0.0;
    if (d > 0.0001) {
        if (mx == r) h = (g - b) / d + (g < b ? 6.0 : 0.0);
        else if (mx == g) h = (b - r) / d + 2.0;
        else h = (r - g) / d + 4.0;
        h /= 6.0;
    }
    if (hOut) *hOut = h;
    if (sOut) *sOut = sat;
    if (vOut) *vOut = v;
}

/// Artwork colour, tuned to the current system Music pages: the overall artwork luminance
/// drives brightness (dark covers stay dark), coloured covers use the strongest hue cluster,
/// and black/white covers stay neutral gray instead of being pushed into a red/pink hue.
static UIColor *AM27DominantColorFromImage(UIImage *image) {
    if (!image) return nil;
    @try {
        CGImageRef cg = image.CGImage;
        if (!cg) return nil;
        const int N = 24;
        unsigned char px[N * N * 4];
        memset(px, 0, sizeof(px));
        CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
        if (!cs) return AM27AverageColorFromImage(image);
        CGContextRef ctx = CGBitmapContextCreate(px, N, N, 8, N * 4, cs,
                                                 kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
        CGColorSpaceRelease(cs);
        if (!ctx) return AM27AverageColorFromImage(image);
        CGContextSetInterpolationQuality(ctx, kCGInterpolationMedium);
        CGContextDrawImage(ctx, CGRectMake(0, 0, N, N), cg);
        CGContextRelease(ctx);

        const int BINS = 24;
        double hueW[BINS];
        double hueR[BINS], hueG[BINS], hueB[BINS];
        memset(hueW, 0, sizeof(hueW));
        memset(hueR, 0, sizeof(hueR));
        memset(hueG, 0, sizeof(hueG));
        memset(hueB, 0, sizeof(hueB));
        double sumR = 0, sumG = 0, sumB = 0, sumW = 0;
        double satAll = 0;
        for (int i = 0; i < N * N; i++) {
            unsigned char a = px[i * 4 + 3];
            if (a < 32) continue;
            double r = px[i * 4 + 0] / 255.0;
            double g = px[i * 4 + 1] / 255.0;
            double b = px[i * 4 + 2] / 255.0;
            sumR += r; sumG += g; sumB += b; sumW += 1.0;
            double h = 0, sat = 0, v = 0;
            AM27RGBToHSV(r, g, b, &h, &sat, &v);
            satAll += sat;
            if (v < 0.08) continue;
            if (sat < 0.06 && v > 0.86) continue;   // paper white
            if (sat < 0.06 && v < 0.22) continue;   // deep black
            int bin = (int)floor(h * BINS);
            if (bin < 0) bin = 0;
            if (bin >= BINS) bin -= BINS;
            double mid = 1.0 - fabs(v - 0.52) / 0.52;
            if (mid < 0.0) mid = 0.0;
            double weight = (0.12 + sat) * (0.35 + mid * 0.65) * (a / 255.0);
            hueW[bin] += weight;
            hueR[bin] += r * weight;
            hueG[bin] += g * weight;
            hueB[bin] += b * weight;
        }
        if (sumW <= 0.0) return nil;
        double avgR = sumR / sumW, avgG = sumG / sumW, avgB = sumB / sumW;
        double avgH = 0, avgS = 0, avgV = 0;
        AM27RGBToHSV(avgR, avgG, avgB, &avgH, &avgS, &avgV);
        double meanPixelSat = satAll / sumW;

        int best = -1;
        double bestScore = 0.0;
        for (int i = 0; i < BINS; i++) {
            double sc = hueW[i] + 0.45 * (hueW[(i + BINS - 1) % BINS] + hueW[(i + 1) % BINS]);
            if (sc > bestScore) { bestScore = sc; best = i; }
        }
        // Achromatic artwork (black & white covers, gray stone, etc.): keep hue irrelevant and
        // saturation near zero so the page becomes a neutral gray wash, never red/pink.
        if (best < 0 || bestScore <= 0.0001 || meanPixelSat < 0.075 || avgS < 0.035) {
            double ns = MIN(MAX(avgS * 0.6, 0.015), 0.055);
            double nv = MIN(MAX(avgV, 0.16), 0.86);
            return [UIColor colorWithHue:avgH saturation:ns brightness:nv alpha:1.0];
        }

        double sumCW = 0, sr = 0, sg = 0, sb = 0;
        for (int k = -1; k <= 1; k++) {
            int i = (best + k + BINS) % BINS;
            if (i < 0 || i >= BINS) i = (i + BINS) % BINS;
            double wk = hueW[i] * (k == 0 ? 1.0 : 0.55);
            if (wk <= 0) continue;
            sumCW += wk; sr += hueR[i] * (k == 0 ? 1.0 : 0.55);
            sg += hueG[i] * (k == 0 ? 1.0 : 0.55);
            sb += hueB[i] * (k == 0 ? 1.0 : 0.55);
        }
        if (sumCW <= 0.0001) return [UIColor colorWithRed:avgR green:avgG blue:avgB alpha:1.0];
        double dh = 0, ds = 0, dv = 0;
        AM27RGBToHSV(sr / sumCW, sg / sumCW, sb / sumCW, &dh, &ds, &dv);
        double s = avgS * 0.45 + ds * 0.55;
        s = MIN(MAX(s, 0.16), 0.62);
        // Dark artwork must remain dark: never lift brightness to a pastel value. Very dark
        // covers are also muted so a tiny warm highlight cannot turn a black banner tan.
        double v = MIN(MAX(avgV * 1.02, 0.16), 0.82);
        if (avgV < 0.22) s = MIN(s, 0.38);
        return [UIColor colorWithHue:dh saturation:s brightness:v alpha:1.0];
    } @catch (NSException *e) {
        AM27LogException(@"DominantColorFromImage", e);
        return AM27AverageColorFromImage(image);
    }
}
/// Downscale -> CoreImage Gaussian blur. Uses CoreGraphics/CoreImage only (no UIKit drawing
/// on the background queue), which is faster and avoids rare UIKit threading crashes.
static UIImage *AM27BlurredImage(UIImage *image) {
    if (!image || !image.CGImage) return nil;
    @try {
        CGFloat w = image.size.width, h = image.size.height;
        if (w <= 0 || h <= 0) return nil;
        const CGFloat side = 64.0;
        CGFloat scale = side / MAX(w, h);
        size_t sw = (size_t)MAX(1.0, round(w * scale));
        size_t sh = (size_t)MAX(1.0, round(h * scale));
        CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
        if (!cs) return nil;
        CGContextRef ctx = CGBitmapContextCreate(NULL, sw, sh, 8, sw * 4, cs,
                                                 kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
        CGColorSpaceRelease(cs);
        if (!ctx) return nil;
        CGContextSetInterpolationQuality(ctx, kCGInterpolationLow);
        CGContextDrawImage(ctx, CGRectMake(0, 0, sw, sh), image.CGImage);
        CGImageRef smallCG = CGBitmapContextCreateImage(ctx);
        CGContextRelease(ctx);
        if (!smallCG) return nil;
        CIImage *ci = [[CIImage alloc] initWithCGImage:smallCG];
        if (!ci) { CGImageRelease(smallCG); return image; }
        CIFilter *f = [CIFilter filterWithName:@"CIGaussianBlur"];
        UIImage *fallback = [UIImage imageWithCGImage:smallCG];
        if (!f) { CGImageRelease(smallCG); return fallback; }
        [f setValue:ci forKey:kCIInputImageKey];
        [f setValue:@(10.0) forKey:kCIInputRadiusKey];
        CIImage *out = f.outputImage;
        if (!out) { CGImageRelease(smallCG); return fallback; }
        static CIContext *ciCtx = nil;
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            ciCtx = [CIContext contextWithOptions:@{kCIContextUseSoftwareRenderer: @NO}];
        });
        CGImageRef cg = [ciCtx createCGImage:out fromRect:CGRectMake(0, 0, sw, sh)];
        CGImageRelease(smallCG);
        if (!cg) return fallback;
        UIImage *res = [UIImage imageWithCGImage:cg];
        CGImageRelease(cg);
        return res ?: fallback;
    } @catch (NSException *e) {
        AM27LogException(@"BlurredImage", e);
        return nil;
    }
}

static void AM27ChromeColorsDidChange(UIViewController *vc, NSArray<UIColor *> *cols);
static void AM27ChromeColorsClearForPage(UIViewController *vc);

static BOOL AM27IsDarkStyle(UIViewController *vc) {
    // Treat "unspecified" as dark: Music's own UI is dark-first on this setup.
    return vc.traitCollection.userInterfaceStyle != UIUserInterfaceStyleLight;
}

/// Build a 3-stop gradient from the cover base colour.
static NSArray<UIColor *> *AM27GradientForBase(UIColor *base, BOOL dark) {
    CGFloat h = 0.0, s = 0.0, v = 0.35, a = 1.0;
    if (base) {
        if (![base getHue:&h saturation:&s brightness:&v alpha:&a]) {
            h = 0.0; s = 0.02; v = 0.35;
        }
    }
    // Never force saturation on an achromatic base: grayscale art must stay neutral gray.
    BOOL neutral = (s < 0.065);
    if (neutral) s = MIN(s, 0.055);
    if (dark) {
        CGFloat topS = neutral ? s : MIN(MAX(s * (0.80 + 0.45 * v), 0.16), 0.72);
        CGFloat topV = MIN(MAX(0.22 + 0.58 * v, 0.20), 0.62);
        return @[
            [UIColor colorWithHue:h saturation:topS brightness:topV alpha:1.0],
            [UIColor colorWithHue:h saturation:topS * 0.94 brightness:MAX(0.10, topV * 0.56) alpha:1.0],
            [UIColor colorWithHue:h saturation:topS * 0.86 brightness:MAX(0.07, topV * 0.28) alpha:1.0],
        ];
    } else {
        // Light UI: keep the artwork's hue and a compressed version of its brightness at the
        // top (so a black cover gives a dark gray header, not pink/tan) and rapidly fade to a
        // pale tint below so system dark labels stay legible.
        CGFloat topS = neutral ? s : MIN(MAX(s * (0.45 + 0.35 * v), 0.10), 0.55);
        CGFloat topV = MIN(MAX(0.36 + 0.52 * v, 0.40), 0.86);
        CGFloat midV = MIN(0.94, topV + 0.30);
        CGFloat botV = MIN(0.97, midV + 0.08);
        return @[
            [UIColor colorWithHue:h saturation:topS brightness:topV alpha:1.0],
            [UIColor colorWithHue:h saturation:topS * 0.86 brightness:midV alpha:1.0],
            [UIColor colorWithHue:h saturation:topS * 0.72 brightness:botV alpha:1.0],
        ];
    }
}
static UIColor *AM27AverageColorOfImage(UIImage *image) {
    if (!image || !image.CGImage) return nil;
    @try {
        CGImageRef cg = image.CGImage;
        size_t w = CGImageGetWidth(cg), h = CGImageGetHeight(cg);
        if (!w || !h) return nil;
        unsigned char px[4] = {0,0,0,0};
        CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
        CGContextRef ctx = CGBitmapContextCreate(px, 1, 1, 8, 4, cs, kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
        CGColorSpaceRelease(cs);
        if (!ctx) return nil;
        CGContextSetInterpolationQuality(ctx, kCGInterpolationMedium);
        CGContextDrawImage(ctx, CGRectMake(0, 0, 1, 1), cg);
        CGContextRelease(ctx);
        if (px[3] == 0) return nil;
        CGFloat a = px[3] / 255.0;
        return [UIColor colorWithRed:(px[0]/255.0)/a green:(px[1]/255.0)/a blue:(px[2]/255.0)/a alpha:1.0];
    } @catch (NSException *e) { return nil; }
}

static void AM27ApplyBackdropColorsWithBase(AM27PageState *st, UIViewController *vc, UIColor *base) {
    if (!st.gradLayer || !base) return;
    BOOL dark = AM27IsDarkStyle(vc);
    NSArray<UIColor *> *cols = AM27GradientForBase(base, dark);
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    if (st.artLayer) st.artLayer.opacity = dark ? 0.40f : 0.22f;
    st.gradLayer.colors = @[(id)cols[0].CGColor, (id)cols[1].CGColor, (id)cols[2].CGColor];
    [CATransaction commit];
    st.styleApplied = dark ? 1 : 0;
    // v0.9.21: feed the native bottom bar stable backdrop (only for a page on screen).
    if (vc.isViewLoaded && vc.view.window != nil && !vc.isMovingFromParentViewController) {
        gAM27StableBottomOwner = vc;
        gAM27StableBottomGradient = cols[2];
        gAM27StableBottomArtOpacity = dark ? 0.40 : 0.22;
        gAM27StableBottomImgAvg = st.blurredImage ? AM27AverageColorOfImage(st.blurredImage) : nil;
        AM27RefreshBottomBarStableColor();
    }
}

static void AM27ApplyBackdropColors(AM27PageState *st, UIViewController *vc) {
    if (!st.gradLayer || !st.baseColor) return;
    AM27ApplyBackdropColorsWithBase(st, vc, st.baseColor);
}

/// Only plain UIImageView artwork is read. We deliberately never inspect `layer.contents`
/// with CFGetTypeID: ArtworkComponentVideoView (video artwork) hosts a non-CF layer
/// contents object and that probe crashed the app when opening such an album.
static UIImage *AM27ImageFromArtworkView(UIView *v) {
    if (!v) return nil;
    @try {
        if ([v isKindOfClass:[UIImageView class]]) {
            return ((UIImageView *)v).image;
        }
    } @catch (NSException *e) {
        AM27LogException(@"ImageFromArtworkView", e);
    }
    return nil;
}

/// Find the largest visible artwork image in the page (skip our own backdrop and chrome).
static UIImage *AM27FindHeroArtworkImage(UIView *root) {
    if (!root) return nil;
    UIView *bestView = nil;
    CGFloat bestScore = 0;
    NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:root];
    NSInteger guard = 0;
    while (stack.count > 0 && guard++ < 4000) {
        UIView *v = stack.lastObject;
        [stack removeLastObject];
        NSString *cn = NSStringFromClass([v class]);
        if ([cn containsString:@"NavigationBar"] || [cn containsString:@"MiniPlayer"] ||
            [cn containsString:@"PaletteContainer"] || [cn containsString:@"Video"] ||
            [cn containsString:@"AM27Artist"]) {
            continue;
        }
        if (!v.hidden && v.alpha >= 0.05 && v.window != nil) {
            CGRect fb = v.bounds;
            if (fb.size.width >= 64.0 && fb.size.height >= 64.0 && [v isKindOfClass:[UIImageView class]]) {
                UIImage *img = ((UIImageView *)v).image;
                if (img && img.CGImage &&
                    img.size.width >= 64.0 && img.size.height >= 64.0) {
                    CGRect fr = [v convertRect:fb toView:root];
                    if (CGRectGetMinY(fr) < root.bounds.size.height * 0.75) {
                        CGFloat area = fb.size.width * fb.size.height;
                        CGFloat midY = CGRectGetMinY(fr) + fr.size.height * 0.5;
                        if (midY < root.bounds.size.height * 0.55) area *= 1.15; // prefer header/hero cover
                        if (area > bestScore) {
                            bestScore = area;
                            bestView = v;
                        }
                    }
                }
            }
        }
        for (UIView *s in v.subviews) {
            [stack addObject:s];
        }
    }
    if (bestView) {
        return ((UIImageView *)bestView).image;
    }
    return nil;
}

static void AM27CollectDescendantVCs(UIViewController *vc, NSMutableArray<UIViewController *> *out, NSInteger *guard) {
    if (!vc || *guard > 64) return;
    (*guard)++;
    for (UIViewController *c in vc.childViewControllers) {
        [out addObject:c];
        AM27CollectDescendantVCs(c, out, guard);
    }
    if (vc.presentedViewController) {
        // Do not treat presented controllers as part of the page background.
    }
}

/// v0.9.21: dark-mode artist wordmark header exposed an opaque system-background block
/// behind PageHeaderContentView (the black band behind Justin Bieber's logo). Clear only the
/// header's own container/background views; never touch artwork, labels, controls or our logo.
static void AM27ClearRawOwnBackground(UIView *v, NSString *slot);
static void AM27ClearVisualEffect(UIVisualEffectView *ve, NSString *slot);
static void AM27ClearHeaderBackdropSubtree(UIView *root) {
    if (!root) return;
    NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:root];
    NSInteger guard = 0;
    CGFloat rootW = MAX(1.0, root.bounds.size.width);
    while (stack.count > 0 && guard++ < 220) {
        UIView *v = stack.lastObject; [stack removeLastObject];
        NSString *cn = NSStringFromClass([v class]) ?: @"";
        if ([cn containsString:@"AM27Artist"]) continue;
        if ([v isKindOfClass:[UIVisualEffectView class]]) {
            AM27ClearVisualEffect((UIVisualEffectView *)v, @"cover_header_bg");
            continue;
        }
        BOOL skipSelf = [v isKindOfClass:[UIImageView class]] || [v isKindOfClass:[UILabel class]] ||
                        [v isKindOfClass:[UIControl class]] || [v isKindOfClass:[UITextView class]] ||
                        [v isKindOfClass:[UITextField class]];
        if (!skipSelf) {
            BOOL significant = (v == root) ||
                [cn containsString:@"PageHeader"] || [cn containsString:@"HeaderContent"] ||
                [cn containsString:@"Container"] || [cn containsString:@"Background"] ||
                v.bounds.size.width >= rootW * 0.5;
            if (significant) AM27ClearRawOwnBackground(v, @"cover_header_bg");
        }
        for (UIView *sub in v.subviews) [stack addObject:sub];
    }
}

static void AM27RestoreCoverSlotsRecursive(UIView *root) {
    if (!root) return;
    NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:root];
    NSInteger guard = 0;
    while (stack.count > 0 && guard++ < 4000) {
        UIView *v = stack.lastObject;
        [stack removeLastObject];
        AM27RestoreBackground(v, @"cover_root_bg");
        AM27RestoreBackground(v, @"cover_container_bg");
        AM27RestoreBackground(v, @"cover_scroll_bg");
        AM27RestoreBackground(v, @"cover_child_bg");
        AM27RestoreBackground(v, @"cover_header_bg");
        @try {
            NSMutableDictionary *d = objc_getAssociatedObject(v, &kAM27OrigValuesKey);
            id origLayer = d[@"cover_layer_bg"];
            if ([origLayer isKindOfClass:[UIColor class]]) {
                [CATransaction begin];
                [CATransaction setDisableActions:YES];
                v.layer.backgroundColor = ((UIColor *)origLayer).CGColor;
                [CATransaction commit];
            }
            id origGrad = d[@"cover_gradient_colors"];
            if (origGrad && origGrad != [NSNull null] && [v.layer isKindOfClass:[CAGradientLayer class]]) {
                [CATransaction begin];
                [CATransaction setDisableActions:YES];
                ((CAGradientLayer *)v.layer).colors = (NSArray *)origGrad;
                [CATransaction commit];
            }
            id origEffect = d[@"cover_effect"];
            if (origEffect && [v isKindOfClass:[UIVisualEffectView class]]) {
                UIVisualEffect *eff = (origEffect == [NSNull null]) ? nil : (UIVisualEffect *)origEffect;
                if (((UIVisualEffectView *)v).effect != eff) ((UIVisualEffectView *)v).effect = eff;
            }
        } @catch (NSException *e) { (void)e; }
        for (UIView *s in v.subviews) [stack addObject:s];
    }
}

/// Clear / restore the JS page's own background color via its public-ish setViewBackgroundColor:.
static void AM27ClearJSBackground(UIViewController *vc, AM27PageState *st, BOOL active) {
    if (!vc || !st) return;
    NSString *jcn = NSStringFromClass([vc class]) ?: @"";
    if ([jcn containsString:@"PromotionalParallax"] || [jcn containsString:@"PageHeaderContent"] ||
        [jcn containsString:@"Artwork"]) return;
    SEL setSel = NSSelectorFromString(@"setViewBackgroundColor:");
    if (![vc respondsToSelector:setSel]) return;
    NSString *key = [NSString stringWithFormat:@"%p", vc];
    if (active) {
        if (st.jsOrigBgs[key]) return; // already cleared once
        SEL getSel = NSSelectorFromString(@"viewBackgroundColor");
        id cur = [vc respondsToSelector:getSel] ? ((id (*)(id, SEL))objc_msgSend)(vc, getSel) : nil;
        st.jsOrigBgs[key] = [cur isKindOfClass:[UIColor class]] ? cur : (id)[NSNull null];
        @try {
            ((void (*)(id, SEL, id))objc_msgSend)(vc, setSel, [UIColor clearColor]);
            AM27Log(@"cleared JS viewBackgroundColor on %@", NSStringFromClass([vc class]));
        } @catch (NSException *e) {
            AM27LogException(@"ClearJSBackground", e);
        }
    } else {
        id orig = st.jsOrigBgs[key];
        if (!orig) return;
        [st.jsOrigBgs removeObjectForKey:key];
        UIColor *c = (orig == [NSNull null]) ? [UIColor clearColor] : (UIColor *)orig;
        @try {
            ((void (*)(id, SEL, id))objc_msgSend)(vc, setSel, c);
        } @catch (NSException *e) {
            AM27LogException(@"RestoreJSBackground", e);
        }
    }
}

static BOOL AM27ShouldSkipClearTarget(UIView *v, UIView *root);
static NSMutableDictionary<NSString *, NSNumber *> *gAM27ProbeCounts = nil;
static int gAM27ProbeTotal = 0;
static double gAM27LastBackdropAt = 0;

static void AM27ProbeDarkViews(UIView *root, const char *tag) {
    if (!root || gAM27ProbeTotal >= 70) return;
    if (!gAM27ProbeCounts) gAM27ProbeCounts = [NSMutableDictionary dictionary];
    NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:root];
    NSInteger guard = 0;
    while (stack.count > 0 && guard++ < 1500 && gAM27ProbeTotal < 70) {
        UIView *v = stack.lastObject;
        [stack removeLastObject];
        for (UIView *c in v.subviews) [stack addObject:c];
        if (v == root || v.hidden || v.alpha < 0.05) continue;
        if (v.bounds.size.width < 24.0 || v.bounds.size.height < 24.0) continue;
        BOOL darkBg = NO;
        UIColor *bg = v.backgroundColor;
        if (bg) {
            CGFloat r = 0, g = 0, bl = 0, a = 0;
            if ([bg getRed:&r green:&g blue:&bl alpha:&a] && a >= 0.6 && (r + g + bl) / 3.0 < 0.25) darkBg = YES;
        }
        CGColorRef lbg = v.layer.backgroundColor;
        BOOL darkLayer = NO;
        if (lbg && CGColorGetAlpha(lbg) >= 0.6) {
            UIColor *c = [UIColor colorWithCGColor:lbg];
            CGFloat r = 0, g = 0, bl = 0, a = 0;
            if (c && [c getRed:&r green:&g blue:&bl alpha:&a] && (r + g + bl) / 3.0 < 0.25) darkLayer = YES;
        }
        BOOL isEffect = [v isKindOfClass:[UIVisualEffectView class]];
        BOOL darkSub = NO;
        NSInteger subCount = v.layer.sublayers.count;
        if (!darkBg && !darkLayer && subCount > 0 && subCount <= 8) {
            for (CALayer *sl in v.layer.sublayers) {
                if ([sl.delegate isKindOfClass:[UIView class]]) continue; // subview layer, handled as a view
                CGColorRef sbg = sl.backgroundColor;
                if (sbg && CGColorGetAlpha(sbg) >= 0.6) {
                    UIColor *c = [UIColor colorWithCGColor:sbg];
                    CGFloat r = 0, g = 0, bl = 0, a = 0;
                    if (c && [c getRed:&r green:&g blue:&bl alpha:&a] && (r + g + bl) / 3.0 < 0.25) {
                        darkSub = YES;
                        break;
                    }
                }
                if ([sl isKindOfClass:[CAShapeLayer class]] || [sl isKindOfClass:[CAGradientLayer class]]) {
                    NSString *lcn = NSStringFromClass([sl class]);
                    if ([lcn containsString:@"Shape"] || [lcn containsString:@"Gradient"] || [lcn containsString:@"Fill"]) {
                        // conservative: report class only, could be artwork overlay
                    }
                }
            }
        }
        if ((darkBg || darkLayer || darkSub || isEffect) && v.window) {
            NSString *cn = NSStringFromClass([v class]);
            NSInteger n = [gAM27ProbeCounts[cn] integerValue];
            if (n >= 4) continue;
            gAM27ProbeCounts[cn] = @(n + 1);
            BOOL skip = AM27ShouldSkipClearTarget(v, root);
            NSMutableString *subs = [NSMutableString string];
            NSInteger si = 0;
            for (CALayer *sl in v.layer.sublayers) {
                if (si++ >= 4) break;
                [subs appendFormat:@"%@ ", NSStringFromClass([sl class])];
            }
            AM27Log(@"darkprobe[%s] %@ frame=%@ bg=%@ darkBg=%d darkLayer=%d darkSub=%d effect=%d skip=%d layerOpaque=%d subs=[%@]",
                    tag, cn, NSStringFromCGRect([v convertRect:v.bounds toView:root]),
                    bg, darkBg, darkLayer, darkSub, isEffect, skip, v.layer.opaque, subs);
            gAM27ProbeTotal++;
        }
    }
}

static BOOL AM27ShouldSkipClearTarget(UIView *v, UIView *root) {
    if (!v || v == root) return YES;
    if ([v isKindOfClass:[UILabel class]]) return YES;
    if ([v isKindOfClass:[UITextView class]]) return YES;
    if ([v isKindOfClass:[UITextField class]]) return YES;
    if ([v isKindOfClass:[UIControl class]]) return YES;
    if ([v isKindOfClass:[UINavigationBar class]]) return YES;
    if ([v isKindOfClass:[UIToolbar class]]) return YES;
    if ([v isKindOfClass:[UITabBar class]]) return YES;
    if ([v isKindOfClass:[UIVisualEffectView class]]) return YES;
    NSString *cn = NSStringFromClass([v class]);
    if (!cn) return YES;
    static NSArray<NSString *> *skipKeys = nil;
    static NSMutableDictionary<NSString *, NSNumber *> *cache = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        skipKeys = @[@"NavigationBar", @"MiniPlayer", @"PaletteContainer", @"Sidebar", @"TabBar",
                     @"StatusBar", @"ScrollIndicator", @"Video", @"NowPlaying", @"Lyrics",
                     @"Marquee", @"Cursor", @"Alert", @"Keyboard", @"TextField", @"AM27Pin", @"AM27Artist",
                     @"PromotionalParallax", @"PromotionalImagery", @"PageHeaderContent", @"Parallax", @"Artwork"];
        cache = [NSMutableDictionary dictionary];
    });
    NSNumber *cached = cache[cn];
    if (cached) return cached.boolValue;
    BOOL skip = NO;
    for (NSString *k in skipKeys) {
        if ([cn containsString:k]) { skip = YES; break; }
    }
    cache[cn] = @(skip);
    return skip;
}

static BOOL AM27ArtistNavIsResizing(void);
static void AM27NoteArtistPageResize(UIViewController *vc);
static BOOL AM27IsCoverPageVC(UIViewController *vc);
static void AM27ReleaseArtistNavForVC(UIViewController *vc);
static BOOL AM27PageIsTopVisible(UIViewController *vc);
static void AM27UpdateArtistNavCoverState(UIViewController *vc);
static void AM27ApplyArtistNavTransparency(UIViewController *vc);

static BOOL AM27ArtistNavIsResizing(void) {
    return CACurrentMediaTime() < gAM27ArtistNavResizeHoldUntil;
}

/// v0.9.34: sidebar collapse/expand (and Stage Manager column resizes) animate the page width
/// through several intermediate layouts. During that settle window the hero can temporarily
/// report no visible frame / the bar can be rebuilt. Never flip the mask back on for those
/// transient frames: hold the pre-resize mask state, then re-evaluate once geometry is stable.
static void AM27NoteArtistPageResize(UIViewController *vc) {
    gAM27ArtistNavResizeHoldUntil = CACurrentMediaTime() + 0.50;
    UIViewController *target = gAM27ArtistNavOwner;
    if (!target) target = vc;
    if (!target) return;
    NSUInteger gen = ++gAM27ArtistNavResizeGen;
    __weak UIViewController *wt = target;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.54 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (gen != gAM27ArtistNavResizeGen) return;
        UIViewController *v = wt;
        if (v && gAM27ArtistNavOwner == v) AM27UpdateArtistNavCoverState(v);
    });
}

#pragma mark - v0.9.35 sidebar transition polish (backdrop fill + post-resize dissolve)

static __weak UIView *gAM27ResizeBackdropView = nil;
static NSUInteger gAM27ResizeBackdropGen = 0;

static void AM27ClearResizeSnap(UIViewController *vc) {
    if (!vc) return;
    AM27PageState *st = objc_getAssociatedObject(vc, &kAM27PageStateKey);
    if (!st) return;
    st.resizeSnapGen++;
    UIView *snap = st.resizeSnapView;
    st.resizeSnapView = nil;
    if (snap) {
        [snap.layer removeAllAnimations];
        [snap removeFromSuperview];
    }
}

static void AM27RestoreResizeBackdrop(void) {
    gAM27ResizeBackdropGen++;
    UIView *v = gAM27ResizeBackdropView;
    gAM27ResizeBackdropView = nil;
    if (v) AM27RestoreBackground(v, @"resize_backdrop");
}

/// The split view's own background is what shows through the trailing gap while the detail
/// column slides right (UISplitViewController already applied the destination width while it
/// translates the column). Filling it with the page's base colour removes the white flash.
static UIView *AM27ResizeSplitBackgroundView(UIViewController *vc) {
    if (!vc) return nil;
    UIViewController *cur = vc;
    for (int i = 0; i < 16 && cur; i++) {
        NSString *cn = NSStringFromClass([cur class]) ?: @"";
        if ([cn containsString:@"SplitViewController"] || [cur isKindOfClass:[UISplitViewController class]]) {
            return cur.isViewLoaded ? cur.view : nil;
        }
        cur = cur.parentViewController;
    }
    UIViewController *root = vc.isViewLoaded ? vc.view.window.rootViewController : nil;
    if (root) {
        NSString *rcn = NSStringFromClass([root class]) ?: @"";
        if ([rcn containsString:@"SplitViewController"] || [root isKindOfClass:[UISplitViewController class]]) {
            return root.isViewLoaded ? root.view : nil;
        }
    }
    return nil;
}

static void AM27ShowResizeBackdrop(UIViewController *vc) {
    if (!vc || !vc.isViewLoaded) return;
    AM27Settings *s = AM27Settings.shared;
    if (!(s.enabled && !s.safeMode && s.coverBackground)) return;
    AM27PageState *st = objc_getAssociatedObject(vc, &kAM27PageStateKey);
    if (!st || !st.baseColor) return;
    UIView *host = AM27ResizeSplitBackgroundView(vc);
    if (!host) return;
    if (gAM27ResizeBackdropView && gAM27ResizeBackdropView != host) {
        AM27RestoreBackground(gAM27ResizeBackdropView, @"resize_backdrop");
    }
    AM27RememberAndSetBackground(host, st.baseColor, @"resize_backdrop");
    gAM27ResizeBackdropView = host;
    NSUInteger gen = ++gAM27ResizeBackdropGen;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.80 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (gen != gAM27ResizeBackdropGen) return;
        UIView *v = gAM27ResizeBackdropView;
        gAM27ResizeBackdropView = nil;
        if (v) AM27RestoreBackground(v, @"resize_backdrop");
    });
}

/// UISplitViewController finishes its sidebar-open reflow ~0.5s after the slide visually
/// settles (the hero header grows ~64pt in one frame, shifting the whole page). Dissolve that
/// last snap from a snapshot taken while the transition was steady instead of showing a jump.
static void AM27StartOpenResizeSnap(UIViewController *vc) {
    if (!vc || !vc.isViewLoaded) return;
    if (UIAccessibilityIsReduceMotionEnabled()) return;
    AM27Settings *s = AM27Settings.shared;
    if (!(s.enabled && !s.safeMode && s.coverBackground)) return;
    AM27PageState *st = objc_getAssociatedObject(vc, &kAM27PageStateKey);
    if (!st) return;
    AM27ClearResizeSnap(vc);
    NSUInteger gen = ++st.resizeSnapGen;
    __weak UIViewController *wvc = vc;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.40 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        UIViewController *v = wvc;
        if (!v || !v.isViewLoaded || !v.view.window) return;
        AM27PageState *s2 = objc_getAssociatedObject(v, &kAM27PageStateKey);
        if (!s2 || s2.resizeSnapGen != gen) return;
        if (s2.resizeSnapView) return;
        UIView *snap = [v.view snapshotViewAfterScreenUpdates:NO];
        if (!snap) return;
        snap.frame = v.view.bounds;
        snap.autoresizingMask = UIViewAutoresizingNone;
        snap.userInteractionEnabled = NO;
        snap.accessibilityElementsHidden = YES;
        [v.view addSubview:snap];
        s2.resizeSnapView = snap;
        AM27Log(@"resize dissolve snapshot armed on %@ bounds=%@",
                NSStringFromClass([v class]), NSStringFromCGRect(v.view.bounds));
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            if (s2.resizeSnapGen != gen || s2.resizeSnapView != snap) return;
            [UIView animateWithDuration:0.22 delay:0.0
                                options:UIViewAnimationOptionCurveEaseOut |
                                        UIViewAnimationOptionAllowUserInteraction |
                                        UIViewAnimationOptionBeginFromCurrentState
                             animations:^{
                snap.alpha = 0.0;
            } completion:^(BOOL finished) {
                if (s2.resizeSnapView == snap) s2.resizeSnapView = nil;
                [snap removeFromSuperview];
            }];
        });
    });
}

static void AM27BeginResizeVisuals(UIViewController *vc, BOOL opening) {
    if (!vc || !vc.isViewLoaded) return;
    AM27PageState *st = objc_getAssociatedObject(vc, &kAM27PageStateKey);
    if (!st) return;
    if (!opening) {
        // Collapse animates the column width smoothly; only drop any stale open-transition cover.
        AM27ClearResizeSnap(vc);
        AM27RestoreResizeBackdrop();
        return;
    }
    AM27ShowResizeBackdrop(vc);
    if (AM27ArtistNavIsResizing()) AM27StartOpenResizeSnap(vc);
}

static void AM27ClearRawOwnBackground(UIView *v, NSString *slot) {
    if (!v) return;
    @try {
        UIColor *bg = v.backgroundColor;
        if (bg && AM27ColorAlpha(bg) >= 0.6) {
            AM27RememberAndSetBackground(v, [UIColor clearColor], slot);
            v.layer.opaque = NO;
        }
        CGColorRef lbg = v.layer.backgroundColor;
        if (lbg && CGColorGetAlpha(lbg) >= 0.6) {
            NSMutableDictionary *d = AM27OrigDict(v);
            if (!d[@"cover_layer_bg"]) {
                UIColor *oc = [UIColor colorWithCGColor:lbg];
                d[@"cover_layer_bg"] = oc ?: (id)[NSNull null];
            }
            [CATransaction begin];
            [CATransaction setDisableActions:YES];
            v.layer.backgroundColor = [UIColor clearColor].CGColor;
            [CATransaction commit];
            v.layer.opaque = NO;
        }
    } @catch (NSException *e) { (void)e; }
}

static void AM27ClearPublicBackground(UIView *v, NSString *slot) {
    if (!v) return;
    if ([v isKindOfClass:[UIImageView class]] || [v isKindOfClass:[UILabel class]] ||
        [v isKindOfClass:[UIControl class]] || [v isKindOfClass:[UIVisualEffectView class]] ||
        [v isKindOfClass:[UITextView class]] || [v isKindOfClass:[UITextField class]]) return;
    if (AM27ShouldSkipClearTarget(v, nil)) return;
    AM27ClearRawOwnBackground(v, slot);
}

/// Neutralise system material backgrounds (`UIVisualEffectView`) that sit behind list rows,
/// artist About cards and shelf columns. These are not UIViews painted via backgroundColor,
/// so the old view-only clearing left crisp white cards even after every plain view was clear.
/// The original effect is stored and restored when the page leaves cover-background mode.
static void AM27ClearVisualEffect(UIVisualEffectView *ve, NSString *slot) {
    if (!ve || !ve.window || ve.hidden || ve.alpha < 0.05) return;
    @try {
        CGRect b = ve.bounds;
        if (b.size.width < 12.0 || b.size.height < 12.0) return;
        UIView *anc = ve.superview;
        for (int i = 0; i < 4 && anc; i++) {
            if ([anc isKindOfClass:[UIControl class]]) return;
            anc = anc.superview;
        }
        NSMutableDictionary *d = AM27OrigDict(ve);
        if (!d[@"cover_effect"]) {
            UIVisualEffect *eff = ve.effect;
            d[@"cover_effect"] = eff ?: (id)[NSNull null];
        }
        if (ve.effect) ve.effect = nil;
        AM27ClearRawOwnBackground(ve, slot);
        id cv = AM27Get(ve, @"contentView");
        if ([cv isKindOfClass:[UIView class]] && cv != ve) {
            AM27ClearRawOwnBackground((UIView *)cv, slot);
        }
    } @catch (NSException *e) { (void)e; }
}
/// Clear the private `_UISystemBackgroundView` painting subtree (but never artwork/labels/controls).
static void AM27ClearSystemBackgroundShell(UIView *v, int depth) {
    if (!v || depth > 3 || v.hidden || v.alpha < 0.05) return;
    @try {
        NSString *cn = NSStringFromClass([v class]) ?: @"";
        NSString *pcn = v.superview ? (NSStringFromClass([v.superview class]) ?: @"") : @"";
        BOOL related = [cn containsString:@"SystemBackground"] || [cn containsString:@"BackgroundView"] ||
                       [pcn containsString:@"SystemBackground"];
        if (related) {
            AM27ClearPublicBackground(v, @"cover_container_bg");
        }
        if (depth >= 3) return;
        for (UIView *s in v.subviews) {
            if (s.hidden || s.alpha < 0.05) continue;
            NSString *scn = NSStringFromClass([s class]) ?: @"";
            if ([s isKindOfClass:[UIVisualEffectView class]]) {
                AM27ClearVisualEffect((UIVisualEffectView *)s, @"cover_container_bg");
                continue;
            }
            if ([s isKindOfClass:[UIImageView class]] || [s isKindOfClass:[UILabel class]] ||
                [s isKindOfClass:[UIControl class]] ||
                [scn containsString:@"Artwork"] || [scn containsString:@"AM27"]) continue;
            if (related || depth == 0) AM27ClearSystemBackgroundShell(s, depth + 1);
        }
    } @catch (NSException *e) { (void)e; }
}

/// v0.9.6: list cells on iPadOS 16 paint their row fill through `UIBackgroundConfiguration`
/// (a `_UISystemBackgroundView`) rather than `cell.backgroundColor`. The system's `SongCell`
/// keeps a white configuration when it is dequeued off-tree (our config hook could not find
/// the cover page yet), so clearing `backgroundColor`/`backgroundView` alone left whole white
/// rows during fast scrolling. Neutralise the configuration itself whenever a cell is visited.
static void AM27ClearBackgroundConfiguration(UIView *v) {
    if (!v) return;
    SEL getSel = NSSelectorFromString(@"backgroundConfiguration");
    SEL setSel = NSSelectorFromString(@"setBackgroundConfiguration:");
    if (![v respondsToSelector:getSel] || ![v respondsToSelector:setSel]) return;
    @try {
        id cfg = ((id (*)(id, SEL))objc_msgSend)(v, getSel);
        if (!cfg) return;
        id bg = AM27Get(cfg, @"backgroundColor");
        if (![bg isKindOfClass:[UIColor class]] || AM27ColorAlpha((UIColor *)bg) < 0.05) return;
        if (![cfg respondsToSelector:@selector(copy)]) return;
        id c2 = ((id (*)(id, SEL))objc_msgSend)(cfg, @selector(copy));
        SEL setBg = NSSelectorFromString(@"setBackgroundColor:");
        if (!c2 || ![c2 respondsToSelector:setBg]) return;
        ((void (*)(id, SEL, id))objc_msgSend)(c2, setBg, [UIColor clearColor]);
        ((void (*)(id, SEL, id))objc_msgSend)(v, setSel, c2);
    } @catch (NSException *e) {
        (void)e;
    }
}

static int AM27ClearContainerShell(UIView *v) {
    if (!v || !v.window || v.hidden || v.alpha < 0.05) return 0;
    int n = 0;
    AM27ClearPublicBackground(v, @"cover_container_bg"); n++;
    @try {
        id cv = AM27Get(v, @"contentView");
        if ([cv isKindOfClass:[UIView class]] && cv != v) {
            AM27ClearPublicBackground((UIView *)cv, @"cover_container_bg"); n++;
            AM27ClearSystemBackgroundShell((UIView *)cv, 0);
        }
        SEL bvSel = NSSelectorFromString(@"backgroundView");
        if ([v respondsToSelector:bvSel]) {
            id bv = ((id (*)(id, SEL))objc_msgSend)(v, bvSel);
            if ([bv isKindOfClass:[UIView class]] && bv != v) {
                AM27ClearPublicBackground((UIView *)bv, @"cover_container_bg"); n++;
                AM27ClearSystemBackgroundShell((UIView *)bv, 0);
            }
        }
        AM27ClearSystemBackgroundShell(v, 0);
    } @catch (NSException *e) { (void)e; }
    AM27ClearBackgroundConfiguration(v);
    return n;
}

/// v0.9.5: bounded deep clear for a single cell / header / footer. This keeps inner white
/// cards, row highlights and material chips transparent as soon as the cell enters the
/// hierarchy or is recycled, without walking the whole page or touching layout.
static void AM27ClearSubtreeDeep(UIView *v, int depth, int *budget) {
    if (!v || depth > 6 || !budget || *budget <= 0) return;
    (*budget)--;
    if (v.hidden || v.alpha < 0.05) return;
    NSString *cn = NSStringFromClass([v class]) ?: @"";
    if ([cn containsString:@"NavigationBar"] || [cn containsString:@"MiniPlayer"] ||
        [cn containsString:@"PaletteContainer"] || [cn containsString:@"Sidebar"] ||
        [cn containsString:@"TabBar"] || [cn containsString:@"StatusBar"] ||
        [cn containsString:@"NowPlaying"] || [cn containsString:@"Lyrics"] ||
        [cn containsString:@"AM27Pin"] || [cn containsString:@"AM27Artist"] ||
        [cn containsString:@"AM27Backdrop"] || [cn containsString:@"ArtworkComponent"] ||
        [cn containsString:@"Video"] || [cn containsString:@"VisualEffectBackdrop"] ||
        [cn containsString:@"EffectBackdrop"] || [cn containsString:@"PromotionalParallax"] ||
        [cn hasPrefix:@"AM27"]) {
        return;
    }
    if ([v isKindOfClass:[UIVisualEffectView class]]) {
        AM27ClearVisualEffect((UIVisualEffectView *)v, @"cover_container_bg");
        return;
    }
    if (![v isKindOfClass:[UIImageView class]] && ![v isKindOfClass:[UILabel class]] &&
        ![v isKindOfClass:[UIControl class]] && ![v isKindOfClass:[UITextView class]] &&
        ![v isKindOfClass:[UITextField class]]) {
        if (depth > 0 && AM27ColorAlpha(v.backgroundColor) >= 0.05) {
            AM27ClearPublicBackground(v, @"cover_container_bg");
        }
        if (depth == 0 || [cn containsString:@"SystemBackground"] || [cn containsString:@"BackgroundView"]) {
            AM27ClearSystemBackgroundShell(v, 0);
        }
    }
    for (UIView *s in v.subviews) {
        AM27ClearSubtreeDeep(s, depth + 1, budget);
        if (*budget <= 0) break;
    }
}

static void AM27ClearCellSubtree(UIView *cell) {
    if (!cell) return;
    @try {
        int budget = 240;
        AM27ClearSubtreeDeep(cell, 0, &budget);
    } @catch (NSException *e) { (void)e; }
}

/// Remember which cover page owns a recycled cell. The cell is configured by the data source
/// while detached from the hierarchy (cover VC unreachable via superviews), so its
/// `setBackgroundConfiguration:` call can only be neutralised if the owner is remembered here.
static void AM27AssociateReusableCell(UIView *cell, UIViewController *vc) {
    if (!cell || !vc) return;
    @try {
        AM27PageOwner *owner = objc_getAssociatedObject(cell, &kAM27CellOwnerKey);
        if (![owner isKindOfClass:[AM27PageOwner class]]) {
            owner = [[AM27PageOwner alloc] init];
            objc_setAssociatedObject(cell, &kAM27CellOwnerKey, owner, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        if (owner.vc != vc) owner.vc = vc;
    } @catch (NSException *e) { (void)e; }
}

/// Lightweight, main-thread-only transparency maintenance. Runs asynchronously after layout /
/// resize / scroll settles (never inside -layoutSubviews or property setters), so UIKit's own
/// layout/configuration passes are never re-entered. `full` also clears arbitrary opaque page
/// containers and narrow gradient strips (album/playlist header, artist shelf gaps).
static void AM27MaintainTransparency(UIViewController *vc, BOOL full) {
    if (!vc || !vc.isViewLoaded) return;
    if (![NSThread isMainThread]) return;
    AM27Settings *s = AM27Settings.shared;
    if (!(s.enabled && !s.safeMode && s.coverBackground)) return;
    AM27PageState *st = objc_getAssociatedObject(vc, &kAM27PageStateKey);
    if (!st) return;
    if (!st.baseColor) return; // never reveal a half-built transparent page before colour is known
    if (!AM27IsCoverPageVC(vc)) return;
    UIView *root = vc.view;
    if (!root || !root.window) return;
    if (!AM27PageIsTopVisible(vc)) return;
    if (gAM27ArtistNavOwner == vc) {
        AM27UpdateArtistNavCoverState(vc);
    } else if (!gAM27ArtistNavOwner || !gAM27ArtistNavBar || !gAM27ArtistNavBar.window) {
        // v0.9.31: a transient sibling appearance (e.g. sidebar toggle) may have released
        // nav ownership; reclaim it from the maintenance tick so the mask state is repaired.
        AM27ApplyArtistNavTransparency(vc);
    }
    if (root.bounds.size.width < 50.0 || root.bounds.size.height < 50.0) return;

    // Scroll fast path: reuse the list/scroll containers cached during the last full pass,
    // clear only their visible cells + visible supplementary/reusable views. This keeps
    // scrolling maintenance O(visible cells) instead of walking the whole page tree.
    if (!full && st.cachedLists.count > 0) {
        @try {
            BOOL stale = NO;
            for (UIView *lv in st.cachedLists) {
                if (!lv.window) { stale = YES; break; }
                AM27ClearPublicBackground(lv, @"cover_scroll_bg");
                SEL bvSel = NSSelectorFromString(@"backgroundView");
                if ([lv respondsToSelector:bvSel]) {
                    id bv = ((id (*)(id, SEL))objc_msgSend)(lv, bvSel);
                    if ([bv isKindOfClass:[UIView class]] && bv != lv) {
                        AM27ClearPublicBackground((UIView *)bv, @"cover_container_bg");
                        AM27ClearSystemBackgroundShell((UIView *)bv, 0);
                    }
                }
                if ([lv isKindOfClass:[UICollectionView class]]) {
                    UICollectionView *cv = (UICollectionView *)lv;
                    for (UICollectionViewCell *cell in cv.visibleCells) {
                        if ([cell isKindOfClass:[UIView class]]) {
                            AM27AssociateReusableCell(cell, vc);
                            AM27ClearContainerShell(cell);
                            AM27ClearCellSubtree(cell);
                        }
                    }
                } else if ([lv isKindOfClass:[UITableView class]]) {
                    UITableView *tv = (UITableView *)lv;
                    for (UITableViewCell *cell in tv.visibleCells) {
                        if ([cell isKindOfClass:[UIView class]]) {
                            AM27AssociateReusableCell(cell, vc);
                            AM27ClearContainerShell(cell);
                            AM27ClearCellSubtree(cell);
                        }
                    }
                }
                // Visible supplementary/header/footer views (album/playlist header, artist shelves).
                NSMutableArray<UIView *> *subs = [NSMutableArray arrayWithArray:lv.subviews];
                NSInteger guard = 0;
                while (subs.count > 0 && guard++ < 220) {
                    UIView *sv = subs.lastObject;
                    [subs removeLastObject];
                    if (!sv.window || sv.hidden || sv.alpha < 0.05) continue;
                    if ([sv isKindOfClass:[UICollectionViewCell class]] || [sv isKindOfClass:[UITableViewCell class]]) {
                        continue; // cells handled via visibleCells
                    }
                    if ([sv isKindOfClass:[UICollectionReusableView class]] ||
                        [sv isKindOfClass:[UITableViewHeaderFooterView class]]) {
                        AM27ClearContainerShell(sv);
                        AM27ClearCellSubtree(sv);
                        continue;
                    }
                    for (UIView *child in sv.subviews) [subs addObject:child];
                }
            }
            if (!stale) return;
            st.cachedLists = nil;
        } @catch (NSException *e) {
            AM27LogException(@"MaintainTransparencyFast", e);
        }
    }

    __block BOOL doFull = full;
    NSMutableArray<UIView *> *foundLists = [NSMutableArray array];
    @try {
        AM27ClearPublicBackground(root, @"cover_root_bg");
        NSMutableArray<UIViewController *> *vcs = [NSMutableArray array];
        NSInteger g = 0;
        AM27CollectDescendantVCs(vc, vcs, &g);
        AM27ClearJSBackground(vc, st, YES);
        for (UIViewController *c in vcs) {
            NSString *ccn = NSStringFromClass([c class]) ?: @"";
            BOOL isPromo = [ccn containsString:@"PromotionalParallax"] ||
                            [ccn containsString:@"PageHeaderContent"] || [ccn containsString:@"Artwork"];
            if (c.isViewLoaded && c.view && !isPromo && ![ccn containsString:@"AM27"]) {
                AM27ClearPublicBackground(c.view, @"cover_child_bg");
            }
            AM27ClearJSBackground(c, st, YES);
        }

        NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:root];
        NSInteger guard = 0;
        int cleared = 0;
        while (stack.count > 0 && guard++ < 4500) {
            UIView *v = stack.lastObject;
            [stack removeLastObject];
            if (v != root) {
                if (v.hidden || v.alpha < 0.05) continue;
                NSString *cn = NSStringFromClass([v class]) ?: @"";
                if ([cn containsString:@"PageHeaderContent"]) {
                    // v0.9.21: clear header container background (dark mode black block) then
                    // keep skipping the rest of the header's artwork/title subtree.
                    if (![cn containsString:@"AM27"]) AM27ClearHeaderBackdropSubtree(v);
                    continue;
                }
                if ([cn containsString:@"NavigationBar"] || [cn containsString:@"MiniPlayer"] ||
                    [cn containsString:@"PaletteContainer"] || [cn containsString:@"Sidebar"] ||
                    [cn containsString:@"TabBar"] || [cn containsString:@"StatusBar"] ||
                    [cn containsString:@"NowPlaying"] || [cn containsString:@"Lyrics"] ||
                    [cn containsString:@"AM27Pin"] || [cn containsString:@"AM27Artist"] ||
                    [cn containsString:@"AM27Backdrop"] || [cn containsString:@"ArtworkComponent"] ||
                    [cn containsString:@"Video"] || [cn containsString:@"VisualEffectBackdrop"] ||
                    [cn containsString:@"EffectBackdrop"] || [cn containsString:@"PromotionalParallax"] ||
                    [cn containsString:@"PageHeaderContent"] || [cn containsString:@"Artwork"] ||
                    [cn containsString:@"Parallax"]) {
                    continue;
                }
                BOOL isCell = [v isKindOfClass:[UICollectionViewCell class]] || [v isKindOfClass:[UITableViewCell class]];
                BOOL isReusable = [v isKindOfClass:[UICollectionReusableView class]] ||
                                  [v isKindOfClass:[UITableViewHeaderFooterView class]];
                BOOL isList = [v isKindOfClass:[UICollectionView class]] || [v isKindOfClass:[UITableView class]];
                BOOL isScroll = [v isKindOfClass:[UIScrollView class]];
                if (isList || isScroll) [foundLists addObject:v];
                if (isCell || isReusable) {
                    if (isCell) AM27AssociateReusableCell(v, vc);
                    cleared += AM27ClearContainerShell(v);
                    // still descend into header/content only for system background shell (done above),
                    // no need to walk deep content in visible mode.
                    if (!doFull) continue;
                } else if (isList || isScroll) {
                    AM27ClearPublicBackground(v, @"cover_scroll_bg");
                    @try {
                        SEL bvSel = NSSelectorFromString(@"backgroundView");
                        if ([v respondsToSelector:bvSel]) {
                            id bv = ((id (*)(id, SEL))objc_msgSend)(v, bvSel);
                            if ([bv isKindOfClass:[UIView class]] && bv != v) {
                                AM27ClearPublicBackground((UIView *)bv, @"cover_container_bg");
                                AM27ClearSystemBackgroundShell((UIView *)bv, 0);
                            }
                        }
                    } @catch (NSException *e) { (void)e; }
                    cleared++;
                } else if ([v isKindOfClass:[UIVisualEffectView class]]) {
                    AM27ClearVisualEffect((UIVisualEffectView *)v, @"cover_container_bg");
                    cleared++;
                } else if (![v isKindOfClass:[UIImageView class]] && ![v isKindOfClass:[UILabel class]] &&
                           ![v isKindOfClass:[UIControl class]] && ![v isKindOfClass:[UITextView class]] &&
                           ![v isKindOfClass:[UITextField class]] && ![v isKindOfClass:[UIVisualEffectView class]]) {
                    CGRect vb = v.bounds;
                    if (vb.size.width >= 1.0 && vb.size.height >= 1.0) {
                        BOOL narrowStrip = (vb.size.width <= 110.0 && vb.size.height >= 100.0);
                        BOOL sysBg = [cn containsString:@"SystemBackground"] || [cn containsString:@"BackgroundView"];
                        if (doFull || narrowStrip || sysBg) {
                            if (AM27ColorAlpha(v.backgroundColor) >= 0.6) {
                                AM27ClearPublicBackground(v, @"cover_container_bg");
                                cleared++;
                            }
                            if ([v.layer isKindOfClass:[CAGradientLayer class]] && narrowStrip) {
                                CAGradientLayer *gl = (CAGradientLayer *)v.layer;
                                NSArray *cols = gl.colors;
                                BOOL hasVisible = NO;
                                for (id c in cols) {
                                    CGColorRef cg = (__bridge CGColorRef)c;
                                    if (cg && CGColorGetAlpha(cg) >= 0.05) { hasVisible = YES; break; }
                                }
                                if (hasVisible) {
                                    NSMutableDictionary *d = AM27OrigDict(v);
                                    if (!d[@"cover_gradient_colors"]) d[@"cover_gradient_colors"] = cols ?: (id)[NSNull null];
                                    [CATransaction begin];
                                    [CATransaction setDisableActions:YES];
                                    gl.colors = @[(id)[UIColor clearColor].CGColor, (id)[UIColor clearColor].CGColor];
                                    [CATransaction commit];
                                    cleared++;
                                }
                            }
                            if (doFull) AM27ClearPublicBackground(v, @"cover_container_bg");
                        }
                    }
                }
            }
            for (UIView *sub in v.subviews) [stack addObject:sub];
        }
        if (doFull) st.cachedLists = [foundLists copy];
        if (doFull && cleared > 0) {
            CFAbsoluteTime nowLog = CACurrentMediaTime();
            if (nowLog - st.lastMaintainLog >= 0.8) {
                st.lastMaintainLog = nowLog;
                AM27Log(@"transparency maintained on %@: %d", NSStringFromClass([vc class]), cleared);
            }
        }
    } @catch (NSException *e) {
        AM27LogException(@"MaintainTransparency", e);
    }
}

static void AM27ScheduleMaintenance(UIViewController *vc, NSTimeInterval delay, BOOL debounce, BOOL full) {
    if (!vc) return;
    if (![NSThread isMainThread]) {
        __weak UIViewController *wvc = vc;
        dispatch_async(dispatch_get_main_queue(), ^{
            UIViewController *v = wvc;
            if (v) AM27ScheduleMaintenance(v, delay, debounce, full);
        });
        return;
    }
    AM27PageState *st = objc_getAssociatedObject(vc, &kAM27PageStateKey);
    if (!st) return;
    if (!debounce && st.maintainScheduled) return;
    if (debounce) st.maintainGen++;
    st.maintainScheduled = YES;
    NSUInteger gen = st.maintainGen;
    __weak UIViewController *wvc = vc;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(MAX(0.0, delay) * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        UIViewController *v = wvc;
        if (!v) return;
        AM27PageState *s2 = objc_getAssociatedObject(v, &kAM27PageStateKey);
        if (!s2 || s2.maintainGen != gen) return;
        s2.maintainScheduled = NO;
        if (!v.view.window) return;
        AM27MaintainTransparency(v, full);
    });
}

/// Full-page scanning uses its own debounce channel so it can run after scrolling settles
/// without suppressing the lightweight visible-cell pass during active scrolling.
static void AM27ScheduleFullMaintenance(UIViewController *vc, NSTimeInterval delay, BOOL debounce) {
    if (!vc) return;
    if (![NSThread isMainThread]) {
        __weak UIViewController *wvc = vc;
        dispatch_async(dispatch_get_main_queue(), ^{
            UIViewController *v = wvc;
            if (v) AM27ScheduleFullMaintenance(v, delay, debounce);
        });
        return;
    }
    AM27PageState *st = objc_getAssociatedObject(vc, &kAM27PageStateKey);
    if (!st) return;
    if (!debounce && st.fullMaintainScheduled) return;
    if (debounce) st.fullMaintainGen++;
    st.fullMaintainScheduled = YES;
    NSUInteger gen = st.fullMaintainGen;
    __weak UIViewController *wvc = vc;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(MAX(0.0, delay) * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        UIViewController *v = wvc;
        if (!v) return;
        AM27PageState *s2 = objc_getAssociatedObject(v, &kAM27PageStateKey);
        if (!s2 || s2.fullMaintainGen != gen) return;
        s2.fullMaintainScheduled = NO;
        if (!v.view.window) return;
        AM27MaintainTransparency(v, YES);
    });
}

static void AM27ScheduleDelayedMaintenance(UIViewController *vc, NSTimeInterval delay, BOOL full) {
    if (!vc) return;
    __weak UIViewController *wvc = vc;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(MAX(0.0, delay) * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        UIViewController *v = wvc;
        if (!v || !v.isViewLoaded || !v.view.window) return;
        AM27MaintainTransparency(v, full);
    });
}

/// Clear backgrounds that would otherwise hide the backdrop (root / containers / cells / headers).
static void AM27ApplyCoverContainers(UIViewController *vc, AM27PageState *st, BOOL active) {
    UIView *root = vc.view;
    if (!root) return;
    @try {
        if (!active) {
            AM27RestoreCoverSlotsRecursive(root);
            NSMutableArray<UIViewController *> *vcs = [NSMutableArray array];
            NSInteger g = 0;
            AM27CollectDescendantVCs(vc, vcs, &g);
            AM27ClearJSBackground(vc, st, NO);
            for (UIViewController *c in vcs) {
                if (c.view) AM27RestoreCoverSlotsRecursive(c.view);
                AM27ClearJSBackground(c, st, NO);
            }
            return;
        }
        // Active clearing is always deferred so it never runs inside a UIKit layout/config pass.
        AM27ScheduleFullMaintenance(vc, 0.0, NO);
    } @catch (NSException *e) {
        AM27LogException(@"ApplyCoverContainers", e);
    }
}

static void AM27PageRestore(UIViewController *vc, AM27PageState *st) {
    if (!vc || !st) return;
    @try {
        AM27ReleaseArtistNavForVC(vc);
        AM27ClearResizeSnap(vc);
        if (gAM27ResizeBackdropView && vc.isViewLoaded &&
            vc.view.window && gAM27ResizeBackdropView.window == vc.view.window) {
            AM27RestoreResizeBackdrop();
        }
        st.lastResizeWidth = 0;
        if (st.refreshTimer) {
            [st.refreshTimer invalidate];
            st.refreshTimer = nil;
        }
        UIView *rootV = vc.view;
        AM27PageOwner *owner = rootV ? objc_getAssociatedObject(rootV, &kAM27PageOwnerKey) : nil;
        if ([owner isKindOfClass:[AM27PageOwner class]] && owner.vc) {
            owner.vc = nil;
            if (gAM27ActiveCoverPages > 0) gAM27ActiveCoverPages--;
        }
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        if (st.gradLayer) {
            st.gradLayer.hidden = YES;
            [st.gradLayer removeFromSuperlayer];
        }
        if (st.artLayer) {
            st.artLayer.hidden = YES;
            [st.artLayer removeFromSuperlayer];
        }
        [CATransaction commit];
        st.lastImageIdent = nil;
        st.pendingIdent = nil;
        st.baseColor = nil;
        st.blurredImage = nil;
        st.styleApplied = -1;
        st.retryCount = 0;
        st.placeholderApplied = NO;
        st.deepCleared = NO;
        st.deepClearSize = CGSizeZero;
        st.lastArtworkScan = 0;
        st.lastNativeCatalogScan = 0;
        st.lastScrollPulse = 0;
        st.thumbRequested = NO;
        st.lastMaintainLog = 0;
        st.maintainScheduled = NO;
        st.maintainGen++;
        st.fullMaintainScheduled = NO;
        st.fullMaintainGen++;
        st.lastLayoutSize = CGSizeZero;
        st.didInitialMaintenance = NO;
        st.didSyncRootClear = NO;
        st.usedCachedColor = NO;
        st.cachedLists = nil;
        AM27ApplyCoverContainers(vc, st, NO);
        if (gAM27StableBottomOwner == vc) {
            gAM27StableBottomOwner = nil;
            gAM27StableBottomGradient = nil;
            gAM27StableBottomImgAvg = nil;
            gAM27StableBottomArtOpacity = 0.0;
            AM27RefreshBottomBarStableColor();
        }
    } @catch (NSException *e) {
        AM27LogException(@"PageRestore", e);
    }
}

/// (Re)attach the two backdrop layers behind every subview layer of `root` and keep their
/// frame in sync with the root view. Layer-only: the view hierarchy (subviews order) is untouched.
static void AM27EnsureBackdropLayers(AM27PageState *st, UIView *root) {
    if (!st || !root) return;
    if (!st.gradLayer) {
        CAGradientLayer *gl = [CAGradientLayer layer];
        gl.startPoint = CGPointMake(0.5, 0.0);
        gl.endPoint = CGPointMake(0.5, 1.0);
        gl.locations = @[@0.0, @0.45, @1.0];
        gl.hidden = YES;
        st.gradLayer = gl;
    }
    if (!st.artLayer) {
        CALayer *al = [CALayer layer];
        al.contentsGravity = kCAGravityResizeAspectFill;
        al.masksToBounds = YES;
        al.opacity = 0.40f;
        al.hidden = YES;
        st.artLayer = al;
    }
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    st.gradLayer.hidden = NO;
    st.artLayer.hidden = NO;

    CALayer *host = root.layer;
    NSArray<CALayer *> *subs = host.sublayers;
    NSUInteger gi = [subs indexOfObjectIdenticalTo:st.gradLayer];
    if (gi == NSNotFound || gi != 0) {
        [st.gradLayer removeFromSuperlayer];
        [host insertSublayer:st.gradLayer atIndex:0];
    }
    NSArray<CALayer *> *subs2 = host.sublayers;
    NSUInteger ai = [subs2 indexOfObjectIdenticalTo:st.artLayer];
    if (ai == NSNotFound || ai != 1) {
        [st.artLayer removeFromSuperlayer];
        [host insertSublayer:st.artLayer above:st.gradLayer];
    }
    CGRect b = root.bounds;
    if (!CGRectEqualToRect(st.gradLayer.frame, b)) st.gradLayer.frame = b;
    if (!CGRectEqualToRect(st.artLayer.frame, b)) st.artLayer.frame = b;
    [CATransaction commit];
}

static BOOL gAM27InPageApply = NO;

static void AM27PageApply(UIViewController *vc, BOOL force);
static void AM27PinnedOnPageApply(UIViewController *vc);
static void AM27PinnedTeardown(UIViewController *vc);
static void AM27RefreshPinnedUI(void);
static void AM27ArtistOnPageApply(UIViewController *vc);
static void AM27ArtistTeardown(UIViewController *vc);
static BOOL AM27IsCoverPageVC(UIViewController *vc);
static NSString *AM27PinTypeForVC(UIViewController *vc);
static void AM27ApplyArtistNavTransparency(UIViewController *vc);
static void AM27ReleaseArtistNavForVC(UIViewController *vc);
static BOOL AM27PageIsTopVisible(UIViewController *vc);

static NSString *AM27TrimmedText(NSString *s);
static NSString *AM27ExtractPinTitle(UIViewController *vc, NSString *type, BOOL allowFallback);
static NSString *AM27PageHeaderTitleFromVC(UIViewController *vc);
static NSString *AM27ArtistFindArtistNameFromHeader(UIViewController *vc);
static NSString *AM27ModelTitleFromVC(UIViewController *vc, NSString *type);
static id AM27HeroArtworkCatalogFromVC(UIViewController *vc);
static NSString *AM27CatalogStableID(id cat);
static UIImage *AM27M7ImageFromRepresentation(id rep);
static UIColor *AM27NativeCatalogColorFromVC(UIViewController *vc, NSString *type);
static void AM27RequestCatalogThumbnailColor(UIViewController *vc, NSString *type, AM27PageState *st);
static UIColor *AM27NativeAnalyzerColorFromImage(UIImage *image, UIColor *localBase);

static NSMutableDictionary<NSString *, UIColor *> *gAM27PageColorCache = nil;
static NSString *gAM27PageColorCachePath = nil;
static BOOL gAM27PageColorCacheLoaded = NO;

static NSString *AM27PageColorCachePathResolve(void) {
    if (gAM27PageColorCachePath) return gAM27PageColorCachePath;
    NSArray<NSString *> *cands = @[
        @"/var/jb/var/mobile/Library/Preferences/com.am27.music.covercolors.plist",
        @"/var/mobile/Library/Preferences/com.am27.music.covercolors.plist",
        [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Preferences/com.am27.music.covercolors.plist"],
        [NSTemporaryDirectory() stringByAppendingPathComponent:@"com.am27.music.covercolors.plist"],
    ];
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *p in cands) {
        BOOL ok = [fm fileExistsAtPath:p] ? [fm isWritableFileAtPath:p]
                                          : [fm isWritableFileAtPath:[p stringByDeletingLastPathComponent]];
        if (ok) { gAM27PageColorCachePath = p; break; }
    }
    AM27Log(@"cover colour cache path=%@", gAM27PageColorCachePath ?: @"(none)");
    return gAM27PageColorCachePath;
}

static NSString *AM27HexFromColor(UIColor *c) {
    if (![c isKindOfClass:[UIColor class]]) return nil;
    CGFloat r = 0, g = 0, b = 0, a = 1;
    if (![c getRed:&r green:&g blue:&b alpha:&a]) return nil;
    return [NSString stringWithFormat:@"%02x%02x%02x", (int)round(MIN(MAX(r, 0), 1) * 255.0),
            (int)round(MIN(MAX(g, 0), 1) * 255.0), (int)round(MIN(MAX(b, 0), 1) * 255.0)];
}

static UIColor *AM27ColorFromHex(NSString *hex) {
    if (![hex isKindOfClass:[NSString class]] || hex.length < 6) return nil;
    unsigned int v = 0;
    NSScanner *sc = [NSScanner scannerWithString:[hex substringToIndex:6]];
    if (![sc scanHexInt:&v]) return nil;
    return [UIColor colorWithRed:((v >> 16) & 0xFF) / 255.0
                           green:((v >> 8) & 0xFF) / 255.0
                            blue:(v & 0xFF) / 255.0 alpha:1.0];
}

static void AM27EnsurePageColorCacheLoaded(void) {
    if (gAM27PageColorCacheLoaded) return;
    gAM27PageColorCacheLoaded = YES;
    if (!gAM27PageColorCache) gAM27PageColorCache = [NSMutableDictionary dictionary];
    NSString *path = AM27PageColorCachePathResolve();
    if (!path) return;
    NSDictionary *disk = [NSDictionary dictionaryWithContentsOfFile:path];
    if (![disk isKindOfClass:[NSDictionary class]]) return;
    NSUInteger n = 0;
    for (id k in disk) {
        if (![k isKindOfClass:[NSString class]]) continue;
        UIColor *c = AM27ColorFromHex(disk[k]);
        if (c) { gAM27PageColorCache[k] = c; n++; }
    }
    AM27Log(@"cover colour cache loaded %lu entries", (unsigned long)n);
}

static void AM27SavePageColorCache(void) {
    AM27EnsurePageColorCacheLoaded();
    NSString *path = AM27PageColorCachePathResolve();
    if (!path) return;
    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    for (NSString *k in gAM27PageColorCache) {
        NSString *hex = AM27HexFromColor(gAM27PageColorCache[k]);
        if (hex) out[k] = hex;
    }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        @try {
            NSData *data = [NSPropertyListSerialization dataWithPropertyList:out format:NSPropertyListBinaryFormat_v1_0 options:0 error:nil];
            if (data) [data writeToFile:path atomically:YES];
        } @catch (NSException *e) { (void)e; }
    });
}

static void AM27PageColorCacheStore(NSString *key, UIColor *color) {
    if (!key.length || !color) return;
    AM27EnsurePageColorCacheLoaded();
    gAM27PageColorCache[key] = color;
    if (gAM27PageColorCache.count > 400) {
        NSArray *all = [gAM27PageColorCache.allKeys sortedArrayUsingSelector:@selector(compare:)];
        for (NSUInteger i = 0; i + 300 < all.count; i++) [gAM27PageColorCache removeObjectForKey:all[i]];
    }
    AM27SavePageColorCache();
}

static NSString *AM27PageColorCacheKey(UIViewController *vc) {
    if (!vc) return nil;
    NSString *resolved = objc_getAssociatedObject(vc, &kAM27PageCacheKeyResolved);
    NSString *type = AM27PinTypeForVC(vc);
    if (![type isKindOfClass:[NSString class]] || type.length == 0) return nil;
    // Prefer the artwork's own stable identity over page titles: detail-page -title/header
    // labels can be a curator or a "More by ..." shelf heading, which made cache keys drift
    // and prevented album/playlist pages from ever getting a cache hit on re-entry.
    id heroCat = AM27HeroArtworkCatalogFromVC(vc);
    NSString *assetID = AM27CatalogStableID(heroCat);
    if (assetID.length) {
        NSString *akey = [NSString stringWithFormat:@"%@|asset:%@", type, assetID];
        if (![resolved isKindOfClass:[NSString class]] || ![resolved isEqualToString:akey]) {
            objc_setAssociatedObject(vc, &kAM27PageCacheKeyResolved, [akey copy], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        return akey;
    }
    if ([resolved isKindOfClass:[NSString class]] && resolved.length) return resolved;
    NSString *title = objc_getAssociatedObject(vc, &kAM27PinTitleKey);
    if (![title isKindOfClass:[NSString class]] || title.length == 0) {
        if ([type isEqualToString:@"artist"]) {
            title = nil;
            @try {
                if ([vc respondsToSelector:@selector(title)]) {
                    id t = [vc title];
                    NSString *s = AM27TrimmedText([t isKindOfClass:[NSString class]] ? t : nil);
                    if (s.length && ![s isEqualToString:@"音乐"] && ![s isEqualToString:@"Music"]) title = s;
                }
            } @catch (NSException *e) { title = nil; }
            if (!title.length) title = AM27ArtistFindArtistNameFromHeader(vc);
            if (!title.length) title = AM27PageHeaderTitleFromVC(vc);
        } else {
            title = AM27ModelTitleFromVC(vc, type);
            if (!title.length) title = AM27PageHeaderTitleFromVC(vc);
        }
    }
    title = AM27TrimmedText([title isKindOfClass:[NSString class]] ? title : nil);
    if (!title.length) return nil;
    NSString *key = [NSString stringWithFormat:@"%@|%@", type, title.lowercaseString];
    objc_setAssociatedObject(vc, &kAM27PageCacheKeyResolved, [key copy], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return key;
}

/// v0.9.7: give a newly pushed cover page a neutral / previous-cover placeholder backdrop as
/// soon as its view exists. The page's own colour replaces it milliseconds later (cache) or
/// when the hero artwork resolves; the factory-white root never reaches the screen.
static void AM27ApplyPlaceholderBackdrop(UIViewController *vc, AM27PageState *st) {
    if (!vc || !st || st.baseColor || st.placeholderApplied) return;
    if (!vc.isViewLoaded || !vc.view) return;
    @try {
        st.placeholderApplied = YES;
        UIColor *fb = nil;
        // If this exact page was visited before, start directly with its cached colour.
        NSString *ck = AM27PageColorCacheKey(vc);
        if (ck.length) {
            AM27EnsurePageColorCacheLoaded();
            UIColor *cached = gAM27PageColorCache[ck];
            if ([cached isKindOfClass:[UIColor class]]) fb = cached;
        }
        if (!fb && gAM27LastCoverBaseColor && (CACurrentMediaTime() - gAM27LastCoverColorAt < 45.0)) {
            fb = gAM27LastCoverBaseColor;
        }
        if (!fb) {
            BOOL dark = AM27IsDarkStyle(vc);
            fb = dark ? [UIColor colorWithWhite:0.10 alpha:1.0] : [UIColor colorWithWhite:0.955 alpha:1.0];
        }
        if (!st.gradLayer) AM27EnsureBackdropLayers(st, vc.view);
        AM27ApplyBackdropColorsWithBase(st, vc, fb);
        UIView *root = vc.view;
        AM27ClearPublicBackground(root, @"cover_root_bg");
        for (UIView *sub in root.subviews) {
            if ([sub isKindOfClass:[UIScrollView class]] || [sub isKindOfClass:[UICollectionView class]] ||
                [sub isKindOfClass:[UITableView class]]) {
                AM27ClearPublicBackground(sub, @"cover_scroll_bg");
            }
        }
    } @catch (NSException *e) {
        AM27LogException(@"ApplyPlaceholderBackdrop", e);
    }
}

/// Adopt the one and only final colour for this page: apply gradient first, then reveal the
/// transparent page underneath. This order prevents a frame of empty/white window showing
/// through between "root cleared" and "gradient has colours".
static void AM27AdoptPageBaseColor(UIViewController *vc, AM27PageState *st, UIColor *base, NSString *source) {
    if (!vc || !st || !base) return;
    st.baseColor = base;
    gAM27LastCoverBaseColor = base;
    gAM27LastCoverColorAt = CACurrentMediaTime();
    st.didSyncRootClear = YES;
    AM27ApplyBackdropColors(st, vc);
    NSString *ck = AM27PageColorCacheKey(vc);
    if (ck) {
        AM27EnsurePageColorCacheLoaded();
        UIColor *old = gAM27PageColorCache[ck];
        NSString *newHex = AM27HexFromColor(base);
        NSString *oldHex = AM27HexFromColor(old);
        if (!oldHex || ![oldHex isEqualToString:newHex]) AM27PageColorCacheStore(ck, base);
    }
    UIView *root = vc.view;
    if (root) {
        AM27ClearPublicBackground(root, @"cover_root_bg");
        for (UIView *sub in root.subviews) {
            if ([sub isKindOfClass:[UIScrollView class]] || [sub isKindOfClass:[UICollectionView class]] ||
                [sub isKindOfClass:[UITableView class]]) {
                AM27ClearPublicBackground(sub, @"cover_scroll_bg");
            }
        }
        if (root.window) AM27ScheduleFullMaintenance(vc, 0.0, NO);
    }
    AM27ApplyArtistNavTransparency(vc);
    AM27Log(@"cover colours set on %@: base=%@ style=%@ source=%@",
            NSStringFromClass([vc class]), base, AM27IsDarkStyle(vc) ? @"dark" : @"light", source ?: @"unknown");
}

static void AM27PageApplyInner(UIViewController *vc, BOOL force) {
    AM27Settings *s = AM27Settings.shared;
    // Heavy sub-features are throttled during live window resizing (layout fires every frame);
    // a deferred apply guarantees the final geometry is updated once the drag settles.
    CFAbsoluteTime nowHeavy = CACurrentMediaTime();
    NSNumber *lastHeavy = objc_getAssociatedObject(vc, &kAM27LastHeavyApplyKey);
    BOOL allowHeavy = force || !lastHeavy || (nowHeavy - lastHeavy.doubleValue >= 0.08);
    if (allowHeavy) {
        objc_setAssociatedObject(vc, &kAM27LastHeavyApplyKey, @(nowHeavy), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(vc, &kAM27DeferredHeavyKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        // M3 pinned UI works independently of the M2 cover-background switch.
        if (s.enabled && !s.safeMode && s.pinnedEnabled) {
            AM27PinnedOnPageApply(vc);
        } else {
            AM27PinnedTeardown(vc);
        }
        // M4 artist-page overlay is independent too.
        if (s.enabled && !s.safeMode && s.artistPageEnabled) {
            AM27ArtistOnPageApply(vc);
        } else {
            AM27ArtistTeardown(vc);
        }
    } else {
        // v0.9.7: during a live window resize, keep the artist logo glued to its header on
        // every layout pass (cheap: cached image + frame only) instead of stepping at 0.08s.
        if (s.enabled && !s.safeMode && s.artistPageEnabled &&
            objc_getAssociatedObject(vc, &kAM27ArtistStickyKey)) {
            AM27ArtistOnPageApply(vc);
        }
        if (!objc_getAssociatedObject(vc, &kAM27DeferredHeavyKey)) {
            objc_setAssociatedObject(vc, &kAM27DeferredHeavyKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            __weak UIViewController *wvc = vc;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.10 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                UIViewController *v = wvc;
                if (!v) return;
                objc_setAssociatedObject(v, &kAM27DeferredHeavyKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                if (v.isViewLoaded && v.view.window) AM27PageApply(v, NO);
            });
        }
    }

    BOOL active = s.enabled && !s.safeMode && s.coverBackground && AM27IsCoverPageVC(vc);
    AM27PageState *st = objc_getAssociatedObject(vc, &kAM27PageStateKey);
    if (!active) {
        if (st) AM27PageRestore(vc, st);
        return;
    }
    UIView *root = vc.view;
    if (!root) return;
    if (!st) {
        st = [[AM27PageState alloc] init];
        objc_setAssociatedObject(vc, &kAM27PageStateKey, st, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    AM27PageOwner *owner = objc_getAssociatedObject(root, &kAM27PageOwnerKey);
    if (!owner) {
        owner = [[AM27PageOwner alloc] init];
        objc_setAssociatedObject(root, &kAM27PageOwnerKey, owner, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (!owner.vc) gAM27ActiveCoverPages++;
    owner.vc = vc;
    if (!st.gradLayer || st.gradLayer.hidden) {
        st.styleApplied = -1;
        AM27EnsureBackdropLayers(st, root);
        gAM27LastBackdropAt = CACurrentMediaTime();
        AM27Log(@"cover backdrop created on %@ (frame=%@)", NSStringFromClass([vc class]), NSStringFromCGRect(root.bounds));
    } else {
        AM27EnsureBackdropLayers(st, root);
    }
    if (!st.baseColor) AM27ApplyPlaceholderBackdrop(vc, st);

    // v0.9.35: detect the sidebar/column size change BEFORE claiming nav transparency so the
    // resize hold is active for this first layout pass (previously the first claim logged
    // keep=0 and briefly reverted the mask). Also arms the split-backdrop fill / settle dissolve.
    CGSize curSize = root.bounds.size;
    CGFloat oldW = st.lastLayoutSize.width;
    BOOL sizeChanged = oldW > 1.0 && !CGSizeEqualToSize(st.lastLayoutSize, curSize);
    st.lastLayoutSize = curSize;
    if (sizeChanged) {
        AM27Log(@"resize detected on %@ oldW=%.1f newW=%.1f opening=%d",
                NSStringFromClass([vc class]), oldW, curSize.width, (int)(oldW > curSize.width + 1.0));
        AM27NoteArtistPageResize(vc);
        AM27BeginResizeVisuals(vc, oldW > curSize.width + 1.0);
    }

    if (st.baseColor) AM27ApplyArtistNavTransparency(vc);

    // Transparency maintenance is asynchronous and debounced:
    //  - initial page layout: a short sequence of passes as header/cells settle;
    //  - live resize: one pass 0.14s after the size stops changing;
    //  - scroll: throttled visible-cell maintenance from the scroll hooks.

    // Returning to a page already seen (including after an app relaunch): apply its cached
    // artwork colour before clearing anything, so the very first visible frame already has
    // the final gradient and there is no empty window / placeholder-colour step.
    NSString *cacheKey = AM27PageColorCacheKey(vc);
    if (cacheKey && !st.baseColor && !st.lastImageIdent) {
        AM27EnsurePageColorCacheLoaded();
        UIColor *cached = gAM27PageColorCache[cacheKey];
        if (cached) {
            st.usedCachedColor = YES;
            AM27AdoptPageBaseColor(vc, st, cached, @"cache");
        }
    }
    if (cacheKey && st.baseColor) {
        AM27EnsurePageColorCacheLoaded();
        if (!gAM27PageColorCache[cacheKey] && AM27HexFromColor(st.baseColor)) {
            AM27PageColorCacheStore(cacheKey, st.baseColor);
        }
    }
    // If the page's native artwork catalog already carries an analysis (Apple Music bgColor),
    // adopt it as the authoritative base before downloading/analysing the big hero image.
    if (!st.baseColor && !st.lastImageIdent) {
        CFAbsoluteTime nowNC = CACurrentMediaTime();
        if (nowNC - st.lastNativeCatalogScan >= 0.12) {
            st.lastNativeCatalogScan = nowNC;
            NSString *tp = AM27PinTypeForVC(vc);
            UIColor *nativeCat = AM27NativeCatalogColorFromVC(vc, tp);
            if (nativeCat) {
                AM27AdoptPageBaseColor(vc, st, nativeCat, @"native-catalog");
            } else if (!st.thumbRequested) {
                // Fast first-paint path: ask the catalog for a tiny artwork thumbnail (100–200px)
                // instead of waiting for the multi-thousand-pixel hero download.
                AM27RequestCatalogThumbnailColor(vc, tp, st);
            }
        }
    }
    if (!st.didSyncRootClear && st.baseColor) {
        st.didSyncRootClear = YES;
        AM27ClearPublicBackground(root, @"cover_root_bg");
        for (UIView *sub in root.subviews) {
            if ([sub isKindOfClass:[UIScrollView class]] ||
                [sub isKindOfClass:[UICollectionView class]] ||
                [sub isKindOfClass:[UITableView class]]) {
                AM27ClearPublicBackground(sub, @"cover_scroll_bg");
            }
        }
    }
    if (!st.didInitialMaintenance) {
        st.didInitialMaintenance = YES;
        AM27ScheduleDelayedMaintenance(vc, 0.01, YES);
        AM27ScheduleDelayedMaintenance(vc, 0.16, YES);
        AM27ScheduleDelayedMaintenance(vc, 0.42, YES);
        AM27ScheduleDelayedMaintenance(vc, 0.80, YES);
        AM27ScheduleDelayedMaintenance(vc, 1.30, YES);
        AM27ScheduleDelayedMaintenance(vc, 2.0, YES);
    } else if (force) {
        AM27ScheduleFullMaintenance(vc, 0.0, NO);
    } else if (sizeChanged) {
        AM27ScheduleFullMaintenance(vc, 0.10, YES);
    } else {
        AM27ScheduleFullMaintenance(vc, 0.08, NO);
    }

    // Artwork is locked to the first hero image found for this page. Returning from the player
    // or resizing the window will never re-pick a smaller/different image and change the wash.
    CFAbsoluteTime nowScan = CACurrentMediaTime();
    CGFloat scanGap = (st.retryCount < 18) ? 0.05 : 0.18;
    BOOL needScan = (!st.lastImageIdent && !st.pendingIdent &&
                     (force || nowScan - st.lastArtworkScan >= scanGap));
    UIImage *img = nil;
    if (needScan) {
        st.lastArtworkScan = nowScan;
        img = AM27FindHeroArtworkImage(root);
    }
    if (img) {
        NSNumber *ident = @((uintptr_t)(__bridge void *)img);
        if (!st.lastImageIdent) {
            st.lastImageIdent = ident;
            st.pendingIdent = nil;
            st.retryCount = 0;
            AM27Log(@"cover artwork picked on %@: image=%@", NSStringFromClass([vc class]), NSStringFromCGSize(img.size));
            // Compute the base colour synchronously: prefer Apple's own precomputed colour
            // analysis (same MPArtworkColorAnalyzer / catalog analysis the system uses), and
            // only fall back to our 24x24 dominant-hue sampler when native returns nothing or
            // an obviously unusable white fallback.
            if (!st.baseColor) {
                UIColor *local = AM27DominantColorFromImage(img) ?: [UIColor colorWithWhite:0.35 alpha:1.0];
                UIColor *native = AM27NativeAnalyzerColorFromImage(img, local);
                UIColor *base = native ?: local;
                AM27AdoptPageBaseColor(vc, st, base, native ? @"native-analyzer" : @"local-dominant");
            }
            // Blur only feeds the translucent artwork layer; it never changes the chosen colour.
            __weak UIViewController *wvc = vc;
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                @autoreleasepool {
                @try {
                    UIImage *blur = AM27BlurredImage(img);
                    if (!blur) return;
                    dispatch_async(dispatch_get_main_queue(), ^{
                        @try {
                            UIViewController *v = wvc;
                            if (!v) return;
                            AM27PageState *s2 = objc_getAssociatedObject(v, &kAM27PageStateKey);
                            if (!s2 || ![s2.lastImageIdent isEqual:ident]) return;
                            AM27Settings *set = AM27Settings.shared;
                            if (!(set.enabled && !set.safeMode && set.coverBackground)) return;
                            s2.blurredImage = blur;
                            CGImageRef cg = blur.CGImage;
                            if (cg && s2.artLayer) {
                                [CATransaction begin];
                                [CATransaction setDisableActions:YES];
                                s2.artLayer.contents = (__bridge id)cg;
                                [CATransaction commit];
                            }
                            if (gAM27StableBottomOwner == v) {
                                gAM27StableBottomImgAvg = AM27AverageColorOfImage(blur);
                                AM27RefreshBottomBarStableColor();
                            }
                        } @catch (NSException *e) {
                            AM27LogException(@"PageBlurApply", e);
                        }
                    });
                } @catch (NSException *e) {
                    AM27LogException(@"PageBlurCompute", e);
                }
                }
            });
        }
    } else if (needScan && !st.lastImageIdent && !st.pendingIdent && st.retryCount < 48) {
        st.retryCount++;
        CGFloat retryDelay = (st.retryCount <= 18) ? 0.06 : 0.20;
        __weak UIViewController *wvc = vc;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(retryDelay * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            UIViewController *v = wvc;
            if (!v || !v.view.window) return;
            AM27PageState *s2 = objc_getAssociatedObject(v, &kAM27PageStateKey);
            if (!s2 || s2.lastImageIdent || s2.pendingIdent) return;
            AM27Settings *set = AM27Settings.shared;
            if (!(set.enabled && !set.safeMode && set.coverBackground)) return;
            AM27PageApply(v, NO);
        });
    }
    // Style changed (light/dark) -> rebuild page gradient.
    if (st.baseColor && st.gradLayer) {
        NSInteger style = AM27IsDarkStyle(vc) ? 1 : 0;
        if (st.styleApplied != style) AM27ApplyBackdropColors(st, vc);
    }
}

/// Main entry: build / update / restore the cover backdrop for a cover page VC.
/// Re-entrancy guarded: clearing a background or touching layers can trigger another layout
/// pass, which re-enters this function; the nested call is ignored.
static void AM27PageApply(UIViewController *vc, BOOL force) {
    if (!vc) return;
    if (![NSThread isMainThread]) {
        __weak UIViewController *wvc = vc;
        dispatch_async(dispatch_get_main_queue(), ^{
            UIViewController *v = wvc;
            if (v) AM27PageApply(v, force);
        });
        return;
    }
    if (gAM27InPageApply) return;
    gAM27InPageApply = YES;
    @try {
        AM27PageApplyInner(vc, force);
    } @catch (NSException *e) {
        AM27LogException(@"PageApply", e);
    }
    gAM27InPageApply = NO;
}

#pragma mark - M3 (0.3.0): Pinned items (pin button + self-drawn pinned shelf)

static NSArray<UIWindow *> *AM27AllWindows(void);

static char kAM27PinButtonKey;
static char kAM27PinTargetKey;
static char kAM27PinnedBarKey;
static char kAM27PinnedBarSigKey;
static char kAM27PinTitleTryKey;
static char kAM27PinTitleTryCountKey;
static char kAM27PinnedInsetOrigKey;
static char kAM27PinHostWidthKey;
static char kAM27PinRootSizeKey;
static char kAM27PinDesiredYKey;

static NSString *AM27PinsFilePath(void) {
    static NSString *path = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSArray<NSString *> *cands = @[
            @"/var/jb/var/mobile/Library/Preferences/com.am27.music.pins.plist",
            @"/var/mobile/Library/Preferences/com.am27.music.pins.plist",
            [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Preferences/com.am27.music.pins.plist"],
            [NSTemporaryDirectory() stringByAppendingPathComponent:@"com.am27.music.pins.plist"],
        ];
        NSFileManager *fm = [NSFileManager defaultManager];
        for (NSString *p in cands) {
            BOOL ok = NO;
            if ([fm fileExistsAtPath:p]) {
                ok = [fm isWritableFileAtPath:p];
            } else {
                ok = [fm isWritableFileAtPath:[p stringByDeletingLastPathComponent]];
            }
            if (ok) { path = p; break; }
        }
        AM27Log(@"pinned store path=%@", path ?: @"(none)");
    });
    return path;
}

static NSMutableArray<NSMutableDictionary *> *AM27PinsLoad(void) {
    NSMutableArray<NSMutableDictionary *> *out = [NSMutableArray array];
    @try {
        NSString *p = AM27PinsFilePath();
        if (!p) return out;
        NSArray *raw = [NSArray arrayWithContentsOfFile:p];
        if (![raw isKindOfClass:[NSArray class]]) return out;
        for (id item in raw) {
            if (![item isKindOfClass:[NSDictionary class]]) continue;
            id t = item[@"type"];
            id ti = item[@"title"];
            if ([t isKindOfClass:[NSString class]] && [ti isKindOfClass:[NSString class]] &&
                ((NSString *)ti).length > 0) {
                [out addObject:[@{@"type": t, @"title": ti} mutableCopy]];
            }
        }
    } @catch (NSException *e) {
        AM27LogException(@"Pinned.load", e);
    }
    return out;
}

static BOOL AM27PinsSave(NSArray *pins) {
    @try {
        NSString *p = AM27PinsFilePath();
        if (!p) return NO;
        BOOL ok = [pins writeToFile:p atomically:YES];
        AM27Log(@"pinned save ok=%d count=%lu path=%@", ok, (unsigned long)pins.count, p);
        return ok;
    } @catch (NSException *e) {
        AM27LogException(@"Pinned.save", e);
        return NO;
    }
}

static BOOL AM27PinContains(NSString *type, NSString *title) {
    if (!type.length || !title.length) return NO;
    NSArray<NSDictionary *> *pins = AM27PinsLoad();
    for (NSDictionary *d in pins) {
        if ([d[@"type"] isEqualToString:type] && [d[@"title"] isEqualToString:title]) return YES;
    }
    return NO;
}

static BOOL AM27PinToggle(NSString *type, NSString *title) {
    if (!type.length || !title.length) return NO;
    NSMutableArray<NSMutableDictionary *> *pins = AM27PinsLoad();
    NSInteger idx = NSNotFound;
    for (NSUInteger i = 0; i < pins.count; i++) {
        NSDictionary *d = pins[i];
        if ([d[@"type"] isEqualToString:type] && [d[@"title"] isEqualToString:title]) {
            idx = (NSInteger)i;
            break;
        }
    }
    BOOL nowPinned = NO;
    if (idx == NSNotFound) {
        [pins addObject:[@{@"type": type, @"title": title} mutableCopy]];
        nowPinned = YES;
    } else {
        [pins removeObjectAtIndex:(NSUInteger)idx];
    }
    AM27PinsSave(pins);
    AM27Log(@"pin %@ type=%@ title=%@ total=%lu", nowPinned ? @"added" : @"removed",
            type, title, (unsigned long)pins.count);
    return nowPinned;
}

static NSString *AM27TrimmedText(NSString *s) {
    if (![s isKindOfClass:[NSString class]]) return nil;
    NSString *t = [s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    return t.length ? t : nil;
}

/// Read a model's display name/title from ivars of the VC and its child VCs.
static NSString *AM27ModelTitleFromVC(UIViewController *vc, NSString *type) {
    if (!vc || !type.length) return nil;
    NSString *want = [type isEqualToString:@"playlist"] ? @"MPModelPlaylist" :
                     ([type isEqualToString:@"album"] ? @"MPModelAlbum" : @"MPModelArtist");
    // Container detail pages keep the MPModel inside containerResponse.results (MPSectionedCollection).
    NSMutableArray<UIViewController *> *vcq = [NSMutableArray arrayWithObject:vc];
    NSUInteger vqi = 0;
    while (vqi < vcq.count && vqi < 24) {
        UIViewController *cur = vcq[vqi++];
        for (UIViewController *c in cur.childViewControllers) [vcq addObject:c];
        Class cls = object_getClass(cur);
        int guard = 0;
        while (cls && guard++ < 20) {
            unsigned int n = 0;
            Ivar *ivars = class_copyIvarList(cls, &n);
            for (unsigned int i = 0; i < n; i++) {
                Ivar iv = ivars[i];
                const char *nm = ivar_getName(iv);
                const char *tp = ivar_getTypeEncoding(iv);
                if (!nm || !tp) continue;
                NSString *nms = [NSString stringWithUTF8String:nm] ?: @"";
                NSString *tps = [NSString stringWithUTF8String:tp] ?: @"";
                BOOL looksResp = [nms containsString:@"Response"] && [tps containsString:@"@"];
                if (!looksResp) continue;
                id resp = nil;
                @try { resp = object_getIvar(cur, iv); } @catch (NSException *e) { resp = nil; }
                if (!resp) continue;
                id results = nil;
                @try {
                    if ([resp respondsToSelector:@selector(results)]) {
                        results = ((id (*)(id, SEL))objc_msgSend)(resp, @selector(results));
                    }
                } @catch (NSException *e) { results = nil; }
                if (!results) continue;
                NSArray *items = nil;
                @try {
                    if ([results respondsToSelector:@selector(allItems)]) {
                        id a = ((id (*)(id, SEL))objc_msgSend)(results, @selector(allItems));
                        if ([a isKindOfClass:[NSArray class]]) items = (NSArray *)a;
                    }
                } @catch (NSException *e) { items = nil; }
                NSUInteger limit = MIN(items.count, (NSUInteger)24);
                for (NSUInteger k = 0; k < limit; k++) {
                    id item = items[k];
                    NSString *cn = NSStringFromClass([item class]) ?: @"";
                    BOOL match = [cn containsString:want] ||
                                 [nms.lowercaseString containsString:type];
                    if (!match) continue;
                    for (NSString *seln in @[@"name", @"title"]) {
                        SEL sel = NSSelectorFromString(seln);
                        if ([item respondsToSelector:sel]) {
                            id r = ((id (*)(id, SEL))objc_msgSend)(item, sel);
                            NSString *tt = AM27TrimmedText([r isKindOfClass:[NSString class]] ? r : nil);
                            if (tt.length) { free(ivars); return tt; }
                        }
                    }
                }
            }
            free(ivars);
            cls = class_getSuperclass(cls);
        }
    }
    NSMutableArray<UIViewController *> *queue = [NSMutableArray arrayWithObject:vc];
    NSUInteger qi = 0;
    while (qi < queue.count && qi < 24) {
        UIViewController *cur = queue[qi++];
        for (UIViewController *c in cur.childViewControllers) [queue addObject:c];
        Class cls = object_getClass(cur);
        int guard = 0;
        while (cls && guard++ < 20) {
            unsigned int n = 0;
            Ivar *ivars = class_copyIvarList(cls, &n);
            NSString *found = nil;
            for (unsigned int i = 0; i < n && !found; i++) {
                Ivar iv = ivars[i];
                const char *nm = ivar_getName(iv);
                const char *tp = ivar_getTypeEncoding(iv);
                if (!nm || !tp) continue;
                NSString *nms = [NSString stringWithUTF8String:nm] ?: @"";
                NSString *tps = [NSString stringWithUTF8String:tp] ?: @"";
                if (![tps containsString:@"@"]) continue;
                BOOL looksModel = [tps containsString:want] ||
                                  [nms localizedCaseInsensitiveContainsString:type];
                if (!looksModel) continue;
                id val = nil;
                @try { val = object_getIvar(cur, iv); } @catch (NSException *e) { val = nil; }
                if (!val) continue;
                for (NSString *seln in @[@"name", @"title"]) {
                    SEL sel = NSSelectorFromString(seln);
                    if ([val respondsToSelector:sel]) {
                        id r = ((id (*)(id, SEL))objc_msgSend)(val, sel);
                        NSString *tt = AM27TrimmedText([r isKindOfClass:[NSString class]] ? r : nil);
                        if (tt.length) { found = tt; break; }
                    }
                }
            }
            free(ivars);
            if (found.length) return found;
            cls = class_getSuperclass(cls);
        }
    }
    return nil;
}

/// v0.9.5: native Apple Music colour source #1 — the same MPArtworkColorAnalyzer that
/// MediaPlayer exposes. Returns nil when the analyzer is unavailable or produces its known
/// white fallback on a clearly coloured cover, so our local sampler stays as a safe fallback.
static UIColor *AM27NativeAnalyzerColorFromImage(UIImage *image, UIColor *localBase) {
    if (!image || !image.CGImage) return nil;
    @try {
        Class cls = NSClassFromString(@"MPArtworkColorAnalyzer");
        SEL initSel = NSSelectorFromString(@"initWithImage:algorithm:");
        SEL analyzeSel = NSSelectorFromString(@"analyze");
        if (!cls || ![cls instancesRespondToSelector:initSel] ||
            ![cls instancesRespondToSelector:analyzeSel]) {
            return nil;
        }
        UIImage *sample = image;
        @try {
            CGFloat w = image.size.width, h = image.size.height;
            if (w > 160.0 || h > 160.0) {
                const CGFloat side = 128.0;
                CGFloat sc = side / MAX(w, h);
                size_t sw = (size_t)MAX(1.0, round(w * sc));
                size_t sh = (size_t)MAX(1.0, round(h * sc));
                CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
                if (cs) {
                    CGContextRef ctx = CGBitmapContextCreate(NULL, sw, sh, 8, sw * 4, cs,
                                                             kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
                    CGColorSpaceRelease(cs);
                    if (ctx) {
                        CGContextSetInterpolationQuality(ctx, kCGInterpolationMedium);
                        CGContextDrawImage(ctx, CGRectMake(0, 0, sw, sh), image.CGImage);
                        CGImageRef cg = CGBitmapContextCreateImage(ctx);
                        CGContextRelease(ctx);
                        if (cg) {
                            UIImage *small = [UIImage imageWithCGImage:cg];
                            CGImageRelease(cg);
                            if (small) sample = small;
                        }
                    }
                }
            }
        } @catch (NSException *e) { sample = image; }

        CGFloat lh = 0, ls = 0, lv = 0, la = 1;
        BOOL haveLocal = localBase && [localBase getHue:&lh saturation:&ls brightness:&lv alpha:&la];
        for (NSInteger algo = 0; algo <= 2; algo++) {
            id analyzer = ((id (*)(id, SEL, id, NSInteger))objc_msgSend)([cls alloc], initSel, sample, algo);
            if (!analyzer) continue;
            id analysis = ((id (*)(id, SEL))objc_msgSend)(analyzer, analyzeSel);
            if (!analysis) continue;
            id bgObj = AM27Get(analysis, @"backgroundColor");
            if (![bgObj isKindOfClass:[UIColor class]]) continue;
            UIColor *bg = (UIColor *)bgObj;
            CGFloat nh = 0, ns = 0, nv = 0, na = 1;
            if (![bg getHue:&nh saturation:&ns brightness:&nv alpha:&na]) continue;
            BOOL isLight = NO;
            SEL lightSel = NSSelectorFromString(@"isBackgroundColorLight");
            if ([analysis respondsToSelector:lightSel]) {
                @try { isLight = ((BOOL (*)(id, SEL))objc_msgSend)(analysis, lightSel); } @catch (NSException *e) { isLight = NO; }
            }
            AM27Log(@"native colour analyzer algo=%ld bg=(%.3f,%.3f,%.3f) light=%d", (long)algo, nh, ns, nv, isLight ? 1 : 0);
            BOOL badWhite = (ns < 0.045 && nv > 0.965);
            BOOL badBlack = (ns < 0.045 && nv < 0.045);
            if (badWhite && haveLocal && (ls > 0.08 || lv < 0.86)) continue;
            if (badBlack && haveLocal && lv > 0.16) continue;
            if (haveLocal && ls > 0.12 && ns > 0.08) {
                CGFloat dh = fabs(nh - lh);
                if (dh > 0.5) dh = 1.0 - dh;
                if (dh > 0.17) continue; // clearly a different hue from the artwork dominant
            }
            if (haveLocal && ls > 0.12 && ns < 0.055) continue; // don't wash a coloured cover to gray
            if (haveLocal && ls < 0.075 && ns > 0.12) continue; // don't tint a B&W cover
            if (haveLocal && lv < 0.25 && nv > 0.30) continue; // don't lift dark art to tan/brown
            if (haveLocal && lv > 0.70 && nv < 0.35) continue;
            if (haveLocal && fabs(nv - lv) > 0.58) continue;
            return bg;
        }
    } @catch (NSException *e) {
        AM27LogException(@"NativeColorAnalyzer", e);
    }
    return nil;
}

static id AM27ModelObjectFromVC(UIViewController *vc, NSString *type) {
    if (!vc || !type.length) return nil;
    NSString *want = [type isEqualToString:@"playlist"] ? @"MPModelPlaylist" :
                     ([type isEqualToString:@"album"] ? @"MPModelAlbum" : @"MPModelArtist");
    Class wantCls = NSClassFromString(want);
    NSMutableArray<UIViewController *> *vcq = [NSMutableArray arrayWithObject:vc];
    NSUInteger vqi = 0;
    while (vqi < vcq.count && vqi < 24) {
        UIViewController *cur = vcq[vqi++];
        for (UIViewController *c in cur.childViewControllers) [vcq addObject:c];
        Class cls = object_getClass(cur);
        int guard = 0;
        while (cls && guard++ < 20) {
            unsigned int n = 0;
            Ivar *ivars = class_copyIvarList(cls, &n);
            for (unsigned int i = 0; i < n; i++) {
                Ivar iv = ivars[i];
                const char *nm = ivar_getName(iv);
                const char *tp = ivar_getTypeEncoding(iv);
                if (!nm || !tp || tp[0] != '@') continue;
                NSString *nms = [NSString stringWithUTF8String:nm] ?: @"";
                BOOL looksResp = [nms containsString:@"Response"];
                BOOL looksModel = [nms localizedCaseInsensitiveContainsString:type] ||
                                  [[NSString stringWithUTF8String:tp] containsString:want];
                if (!looksResp && !looksModel) continue;
                id val = nil;
                @try { val = object_getIvar(cur, iv); } @catch (NSException *e) { val = nil; }
                if (!val) continue;
                if (wantCls && [val isKindOfClass:wantCls]) { free(ivars); return val; }
                if (!looksResp) continue;
                id results = AM27Get(val, @"results");
                if (!results) continue;
                id all = AM27Get(results, @"allItems");
                if (![all isKindOfClass:[NSArray class]]) continue;
                NSArray *items = (NSArray *)all;
                NSUInteger limit = MIN(items.count, (NSUInteger)32);
                for (NSUInteger k = 0; k < limit; k++) {
                    id item = items[k];
                    NSString *icn = NSStringFromClass([item class]) ?: @"";
                    if (wantCls && [item isKindOfClass:wantCls]) { free(ivars); return item; }
                    if ([icn containsString:want] && [item respondsToSelector:NSSelectorFromString(@"artworkCatalog")]) {
                        free(ivars);
                        return item;
                    }
                }
            }
            free(ivars);
            cls = class_getSuperclass(cls);
        }
    }
    return nil;
}

static NSString *AM27FNV1aHex(NSString *s) {
    if (!s.length) return nil;
    NSData *data = [s dataUsingEncoding:NSUTF8StringEncoding];
    if (!data.length) return nil;
    const uint8_t *p = (const uint8_t *)data.bytes;
    uint64_t h = 1469598103934665603ULL;
    for (NSUInteger i = 0; i < data.length; i++) {
        h ^= (uint64_t)p[i];
        h *= 1099511628211ULL;
    }
    return [NSString stringWithFormat:@"%016llx", (unsigned long long)h];
}

static id AM27SafeObjectIvar(id obj, const char *name) {
    if (!obj || !name) return nil;
    Class cls = object_getClass(obj);
    Ivar iv = class_getInstanceVariable(cls, name);
    if (!iv) return nil;
    const char *enc = ivar_getTypeEncoding(iv);
    if (enc && enc[0] == '@') {
        @try { return object_getIvar(obj, iv); } @catch (NSException *e) { return nil; }
    }
    // Swift stored properties can be exposed with a non-'@' encoding; read a pointer-sized
    // slot, strip arm64e PAC bits and validate before bridging (same guard as M7).
    @try {
        uintptr_t u = *(uintptr_t *)((char *)(__bridge void *)obj + ivar_getOffset(iv));
        u &= 0x0000FFFFFFFFFFFFULL;
        if (u < 0x100000000UL || u > 0x0000000300000000UL || (u & 7ULL)) return nil;
        return (__bridge id)(void *)u;
    } @catch (NSException *e) {
        return nil;
    }
}

/// v0.9.8: include child view controllers' views that are not subviews of the page root
/// (some JSDriven pages host their content in a sibling/child view hierarchy).
static void AM27AppendChildVCViews(UIViewController *vc, UIView *root, NSMutableArray<UIView *> *queue) {
    if (!vc || !root || !queue) return;
    NSMutableArray<UIViewController *> *vq = [NSMutableArray arrayWithObject:vc];
    NSUInteger qi = 0;
    while (qi < vq.count && qi < 40) {
        UIViewController *cur = vq[qi++];
        for (UIViewController *c in cur.childViewControllers) {
            [vq addObject:c];
            if (c.isViewLoaded && c.view && c.view.window && ![c.view isDescendantOfView:root]) {
                [queue addObject:c.view];
            }
        }
    }
}

/// The page's hero image view (album header / artist promotional header) owns a Swift
/// `Artwork.Component`; its `_internalImageCatalog` is the very same MPArtworkCatalog the
/// native page uses, available before the multi-thousand-pixel image finishes downloading.
static id AM27ArtworkCatalogFromView(UIView *v) {
    if (!v) return nil;
    id comp = AM27Ivar(v, "artworkComponent");
    if (!comp) comp = AM27Ivar(v, "component");
    id inner = AM27Ivar(v, "imageView");
    if (!inner) inner = AM27SafeObjectIvar(v, "imageView");
    if (!comp && inner) comp = AM27Ivar(inner, "artworkComponent");
    if (!comp && inner) comp = AM27SafeObjectIvar(inner, "artworkComponent");
    if (!comp) comp = AM27SafeObjectIvar(v, "artworkComponent");
    id cat = nil;
    if (comp) {
        for (NSString *n in @[@"_internalImageCatalog", @"internalImageCatalog", @"imageCatalog", @"artworkCatalog", @"catalog"]) {
            cat = AM27Ivar(comp, n.UTF8String);
            if (!cat) cat = AM27Get(comp, n);
            if (!cat) cat = AM27SafeObjectIvar(comp, n.UTF8String);
            if (cat) break;
        }
    }
    if (!cat) {
        for (NSString *n in @[@"_internalImageCatalog", @"imageCatalog", @"artworkCatalog"]) {
            cat = AM27Ivar(v, n.UTF8String);
            if (!cat) cat = AM27SafeObjectIvar(v, n.UTF8String);
            if (cat) break;
        }
    }
    if (!cat) return nil;
    @try {
        NSString *cn = NSStringFromClass([cat class]) ?: @"";
        if (![cn containsString:@"ArtworkCatalog"]) return nil;
        if (![cat respondsToSelector:NSSelectorFromString(@"requestImageWithCompletionHandler:")]) return nil;
        return cat;
    } @catch (NSException *e) {
        return nil;
    }
}

/// Find the largest artwork component image view in the top part of the page (skipping small
/// song-cell covers). The found catalog is cached on the VC so later passes are O(1).
/// v0.9.7: breadth-first scan with a larger budget — the old depth-first walk exhausted its
/// 2200-node budget inside decoration subtrees before ever reaching the hero header, so the
/// 160px thumbnail path never fired in v0.9.6.
static id AM27HeroArtworkCatalogFromVC(UIViewController *vc) {
    if (!vc) return nil;
    id cached = objc_getAssociatedObject(vc, &kAM27HeroCatalogKey);
    if (cached) {
        @try {
            NSString *cn = NSStringFromClass([cached class]) ?: @"";
            if ([cn containsString:@"ArtworkCatalog"]) return cached;
        } @catch (NSException *e) { (void)e; }
    }
    if (!vc.isViewLoaded || !vc.view) return nil;
    UIView *root = vc.view;
    CGRect rb = root.bounds;
    if (rb.size.width < 50.0 || rb.size.height < 50.0) return nil;
    id best = nil;
    CGFloat bestScore = 0.0;
    NSMutableArray<UIView *> *queue = [NSMutableArray arrayWithObject:root];
    AM27AppendChildVCViews(vc, root, queue);
    NSUInteger qi = 0, scanned = 0;
    while (qi < queue.count && scanned++ < 7000) {
        UIView *v = queue[qi++];
        if (v != root && (v.hidden || v.alpha < 0.05)) continue;
        for (UIView *sub in v.subviews) [queue addObject:sub];
        if (v == root) continue;
        NSString *cn = NSStringFromClass([v class]) ?: @"";
        BOOL candidate = NO;
        if ([cn containsString:@"Artwork"] && ![cn containsString:@"Accessibility"]) {
            candidate = [cn containsString:@"ArtworkComponentImageView"] ||
                        ([cn containsString:@"View"]) ||
                        (AM27Ivar(v, "artworkComponent") != nil);
        }
        if (!candidate) continue;
        UIView *anc = v.superview;
        BOOL inCell = NO;
        for (int i = 0; i < 8 && anc; i++) {
            if ([anc isKindOfClass:[UICollectionViewCell class]] || [anc isKindOfClass:[UITableViewCell class]]) {
                inCell = YES;
                break;
            }
            anc = anc.superview;
        }
        if (inCell) continue;
        CGRect r = [v convertRect:v.bounds toView:root];
        if (r.size.width < 48.0 || r.size.height < 48.0) continue;
        if (r.origin.y > rb.size.height * 0.90 || r.origin.y + r.size.height < 0.0) continue;
        id cat = AM27ArtworkCatalogFromView(v);
        if (!cat) continue;
        CGFloat topBias = 1.35 - MIN(1.0, MAX(0.0, r.origin.y / MAX(1.0, rb.size.height)));
        CGFloat score = r.size.width * r.size.height * topBias;
        if (score > bestScore) {
            bestScore = score;
            best = cat;
        }
    }
    if (best) {
        objc_setAssociatedObject(vc, &kAM27HeroCatalogKey, best, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        AM27Log(@"hero artwork catalog picked on %@: %@ (scanned=%lu)", NSStringFromClass([vc class]),
                NSStringFromClass([best class]), (unsigned long)MIN(scanned, queue.count));
    } else if (!objc_getAssociatedObject(vc, &kAM27HeroCatalogMissKey)) {
        objc_setAssociatedObject(vc, &kAM27HeroCatalogMissKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        AM27Log(@"hero artwork catalog miss on %@ (scanned=%lu nodes)", NSStringFromClass([vc class]), (unsigned long)scanned);
    }
    return best;
}

static NSString *AM27CatalogStableID(id cat) {
    if (!cat) return nil;
    @try {
        NSString *s = nil;
        id token = AM27Get(cat, @"token");
        id urlObj = token ? AM27Get(token, @"artworkURL") : nil;
        if ([urlObj isKindOfClass:[NSURL class]]) s = [(NSURL *)urlObj absoluteString];
        else if ([urlObj isKindOfClass:[NSString class]]) s = (NSString *)urlObj;
        if (!s.length && token) {
            id info = AM27Get(token, @"imageArtworkInfo");
            for (NSString *seln in @[@"artworkURL", @"url", @"imageURL", @"urlString", @"template"]) {
                if (!info) break;
                id v = AM27Get(info, seln);
                if ([v isKindOfClass:[NSURL class]]) { s = [(NSURL *)v absoluteString]; break; }
                if ([v isKindOfClass:[NSString class]] && [(NSString *)v length]) { s = (NSString *)v; break; }
            }
        }
        if (!s.length && token) {
            id sr = AM27Get(token, @"stringRepresentation");
            if ([sr isKindOfClass:[NSString class]]) s = (NSString *)sr;
        }
        if (!s.length) {
            id vid = AM27Get(cat, @"visualIdenticalityIdentifier");
            if ([vid isKindOfClass:[NSString class]] && [(NSString *)vid length]) s = (NSString *)vid;
        }
        if (!s.length) {
            id cid = AM27Get(cat, @"cacheIdentifier");
            if ([cid isKindOfClass:[NSString class]] && [(NSString *)cid length]) s = (NSString *)cid;
        }
        s = AM27TrimmedText(s);
        if (!s.length) return nil;
        return AM27FNV1aHex(s);
    } @catch (NSException *e) {
        return nil;
    }
}

static UIColor *AM27NativeCatalogColorFromVC(UIViewController *vc, NSString *type) {
    if (!vc || !type.length) return nil;
    @try {
        id model = nil;
        id catalog = AM27HeroArtworkCatalogFromVC(vc);
        if (!catalog) {
            model = AM27ModelObjectFromVC(vc, type);
            if (!model) return nil;
            catalog = AM27Get(model, @"artworkCatalog");
            if (!catalog) catalog = AM27Get(model, @"editorialArtworkCatalog");
        }
        if (!catalog) return nil;
        SEL existingSel = NSSelectorFromString(@"existingColorAnalysisWithAlgorithm:");
        if (![catalog respondsToSelector:existingSel]) return nil;
        for (NSInteger algo = 0; algo <= 2; algo++) {
            id analysis = ((id (*)(id, SEL, NSInteger))objc_msgSend)(catalog, existingSel, algo);
            if (!analysis) continue;
            id bgObj = AM27Get(analysis, @"backgroundColor");
            if (![bgObj isKindOfClass:[UIColor class]]) continue;
            UIColor *bg = (UIColor *)bgObj;
            CGFloat ch = 0, cs = 0, cv = 0, ca = 1;
            if ([bg getHue:&ch saturation:&cs brightness:&cv alpha:&ca]) {
                // Use the catalog's precomputed colour only when it is a real chromatic value.
                // Neutral/white/black fallbacks wait for the image so B&W artwork stays neutral
                // and a fallback white can never win before the cover is inspected.
                if (cs < 0.045 || cv > 0.95 || cv < 0.05) continue;
            }
            AM27Log(@"native catalog colour model=%@ algo=%ld bg=%@",
                    model ? NSStringFromClass([model class]) : @"page-artwork", (long)algo, bg);
            return bg;
        }
    } @catch (NSException *e) {
        AM27LogException(@"NativeCatalogColor", e);
    }
    return nil;
}

/// Fast first-paint path: use the catalog token's templated artwork URL to fetch a 160px
/// thumbnail (tiny compared with the 2000px hero the page downloads) and derive the base
/// colour from it. Same artwork, same sampling rules — just hundreds of ms earlier.
static void AM27RequestCatalogThumbnailColor(UIViewController *vc, NSString *type, AM27PageState *st) {
    if (!vc || !type.length || !st) return;
    @try {
        id catalog = AM27HeroArtworkCatalogFromVC(vc);
        if (!catalog) {
            id model = AM27ModelObjectFromVC(vc, type);
            if (!model) return;
            if ([type isEqualToString:@"artist"]) {
                catalog = AM27Get(model, @"editorialArtworkCatalog");
                if (!catalog) catalog = AM27Get(model, @"artworkCatalog");
            } else {
                catalog = AM27Get(model, @"artworkCatalog");
                if (!catalog) catalog = AM27Get(model, @"editorialArtworkCatalog");
            }
        }
        if (!catalog) return;
        __weak UIViewController *wvc = vc;
        void (^applyImage)(UIImage *, NSString *) = ^(UIImage *img, NSString *src) {
            if (!img || !img.CGImage) return;
            dispatch_async(dispatch_get_main_queue(), ^{
                @try {
                    UIViewController *v = wvc;
                    if (!v || !v.isViewLoaded) return;
                    if (!v.view.window && !v.parentViewController) return;
                    AM27PageState *s2 = objc_getAssociatedObject(v, &kAM27PageStateKey);
                    if (!s2 || s2.baseColor) return;
                    AM27Settings *set = AM27Settings.shared;
                    if (!(set.enabled && !set.safeMode && set.coverBackground)) return;
                    if (!AM27IsCoverPageVC(v)) return;
                    UIColor *local = AM27DominantColorFromImage(img) ?: [UIColor colorWithWhite:0.35 alpha:1.0];
                    UIColor *native = AM27NativeAnalyzerColorFromImage(img, local);
                    NSString *source = native ? [@"native-" stringByAppendingString:src] : [@"local-" stringByAppendingString:src];
                    AM27AdoptPageBaseColor(v, s2, native ?: local, source);
                } @catch (NSException *e) {
                    AM27LogException(@"CatalogThumbApply", e);
                }
            });
        };
        // If the data source already has the artwork on disk, use it immediately.
        id diskImg = AM27Get(catalog, @"bestImageFromDisk");
        if ([diskImg isKindOfClass:[UIImage class]] && ((UIImage *)diskImg).CGImage) {
            st.thumbRequested = YES;
            AM27Log(@"catalog disk image type=%@ size=%@", type, NSStringFromCGSize(((UIImage *)diskImg).size));
            applyImage((UIImage *)diskImg, @"disk");
            return;
        }
        id token = AM27Get(catalog, @"token");
        id dataSource = AM27Get(catalog, @"dataSource");
        Class catCls = object_getClass(catalog);
        SEL initSel = NSSelectorFromString(@"initWithToken:dataSource:");
        if (token && catCls && class_getInstanceMethod(catCls, initSel) != NULL) {
            // Build a separate 160px catalog clone so the native hero's fittingSize is untouched.
            id thumbCat = ((id (*)(id, SEL, id, id))objc_msgSend)([catCls alloc], initSel, token, dataSource);
            if (thumbCat) {
                SEL kindsSel = NSSelectorFromString(@"setRepresentationKinds:");
                SEL fitSel = NSSelectorFromString(@"setFittingSize:");
                SEL scaleSel = NSSelectorFromString(@"setDestinationScale:");
                SEL reqSel = NSSelectorFromString(@"requestImageWithCompletionHandler:");
                if ([thumbCat respondsToSelector:kindsSel]) ((void (*)(id, SEL, unsigned long long))objc_msgSend)(thumbCat, kindsSel, 1ULL);
                if ([thumbCat respondsToSelector:fitSel]) ((void (*)(id, SEL, CGSize))objc_msgSend)(thumbCat, fitSel, CGSizeMake(160.0, 160.0));
                if ([thumbCat respondsToSelector:scaleSel]) ((void (*)(id, SEL, double))objc_msgSend)(thumbCat, scaleSel, 1.0);
                if ([thumbCat respondsToSelector:reqSel]) {
                    st.thumbRequested = YES;
                    AM27Log(@"catalog thumbnail request type=%@ via=catalog160 token=%@", type, token ? NSStringFromClass([token class]) : @"nil");
                    ((void (*)(id, SEL, id))objc_msgSend)(thumbCat, reqSel, ^(id rep) {
                        UIImage *im = AM27M7ImageFromRepresentation(rep);
                        applyImage(im, @"thumb");
                    });
                    return;
                }
            }
        }
        // Fallback: templated store artwork URL at 160px.
        id urlObj = token ? AM27Get(token, @"artworkURL") : nil;
        if (!urlObj) urlObj = AM27Get(catalog, @"artworkURL");
        NSString *urlStr = nil;
        if ([urlObj isKindOfClass:[NSURL class]]) urlStr = [(NSURL *)urlObj absoluteString];
        else if ([urlObj isKindOfClass:[NSString class]]) urlStr = (NSString *)urlObj;
        if (!urlStr.length) return;
        if ([urlStr rangeOfString:@"{w}"].location == NSNotFound &&
            [urlStr rangeOfString:@"{h}"].location == NSNotFound) return;
        NSString *u = [urlStr stringByReplacingOccurrencesOfString:@"{w}" withString:@"160"];
        u = [u stringByReplacingOccurrencesOfString:@"{h}" withString:@"160"];
        u = [u stringByReplacingOccurrencesOfString:@"{c}" withString:@"bb"];
        u = [u stringByReplacingOccurrencesOfString:@"{f}" withString:@"jpg"];
        if ([u rangeOfString:@"{w}"].location != NSNotFound ||
            [u rangeOfString:@"{h}"].location != NSNotFound) return;
        NSURL *url = [NSURL URLWithString:u];
        if (!url) return;
        st.thumbRequested = YES;
        AM27Log(@"catalog thumbnail request type=%@ via=url url=%@", type, u);
        NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url
                                                           cachePolicy:NSURLRequestReturnCacheDataElseLoad
                                                       timeoutInterval:2.5];
        NSURLSessionDataTask *task = [[NSURLSession sharedSession]
            dataTaskWithRequest:req
              completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
            if (!data.length || data.length > 900000) return;
            UIImage *img = [UIImage imageWithData:data];
            applyImage(img, @"thumb");
        }];
        [task resume];
    } @catch (NSException *e) {
        AM27LogException(@"CatalogThumbHTTP", e);
    }
}

static NSString *AM27IvarStringForObject(id obj, NSString *ivarName) {
    if (!obj || !ivarName.length) return nil;
    @try {
        Class cls = object_getClass(obj);
        int guard = 0;
        while (cls && guard++ < 20) {
            Ivar iv = class_getInstanceVariable(cls, ivarName.UTF8String);
            if (iv) {
                const char *tp = ivar_getTypeEncoding(iv);
                if (tp && tp[0] == '@') {
                    id val = object_getIvar(obj, iv);
                    if ([val isKindOfClass:[NSString class]]) return AM27TrimmedText((NSString *)val);
                    if ([val isKindOfClass:[NSAttributedString class]]) {
                        return AM27TrimmedText(((NSAttributedString *)val).string);
                    }
                }
                return nil;
            }
            cls = class_getSuperclass(cls);
        }
    } @catch (NSException *e) {
        // ignore
    }
    return nil;
}

static NSString *AM27PageHeaderTitleFromContentObject(id obj) {
    if (!obj) return nil;
    NSString *cn = NSStringFromClass([obj class]) ?: @"";
    if ([cn containsString:@"PageHeaderContentViewController"]) {
        NSString *t = AM27IvarStringForObject(obj, @"pageTitle");
        if (t.length) return t;
        id cv = nil;
        Ivar iv = class_getInstanceVariable(object_getClass(obj), "pageHeaderContentView");
        if (iv && ivar_getTypeEncoding(iv)[0] == '@') cv = object_getIvar(obj, iv);
        t = AM27IvarStringForObject(cv, @"title");
        if (t.length) return t;
    }
    if ([cn containsString:@"PageHeaderContentView"] || [cn containsString:@"PageHeaderContentContainer"]) {
        NSString *t = AM27IvarStringForObject(obj, @"title");
        if (t.length) return t;
        id cv = nil;
        Ivar iv = class_getInstanceVariable(object_getClass(obj), "pageHeaderContentView");
        if (iv && ivar_getTypeEncoding(iv)[0] == '@') cv = object_getIvar(obj, iv);
        t = AM27IvarStringForObject(cv, @"title");
        if (t.length) return t;
    }
    return nil;
}

/// Read the page header title from Music's PageHeaderContentViewController / PageHeaderContentView.
/// Album / playlist detail pages put the real item name there (or in a pageHeader* ivar),
/// while the container VC's `-title` is only the artist/curator subtitle.
static NSString *AM27PageHeaderTitleFromVC(UIViewController *vc) {
    if (!vc) return nil;
    @try {
        NSMutableArray<UIViewController *> *q = [NSMutableArray arrayWithObject:vc];
        NSUInteger qi = 0;
        while (qi < q.count && qi < 40) {
            UIViewController *cur = q[qi++];
            for (UIViewController *c in cur.childViewControllers) [q addObject:c];
            NSString *t = AM27PageHeaderTitleFromContentObject(cur);
            if (t.length) return t;
            // The detail VC usually keeps pageHeaderContentViewController / pageHeaderContentView
            // in an ivar that is NOT necessarily registered as a child view controller.
            Class cls = object_getClass(cur);
            int guard = 0;
            while (cls && guard++ < 20) {
                unsigned int n = 0;
                Ivar *ivs = class_copyIvarList(cls, &n);
                for (unsigned int i = 0; i < n; i++) {
                    const char *nm = ivar_getName(ivs[i]);
                    if (!nm) continue;
                    NSString *nms = [NSString stringWithUTF8String:nm] ?: @"";
                    if (![nms containsString:@"pageHeader"] && ![nms containsString:@"PageHeader"]) continue;
                    const char *tp = ivar_getTypeEncoding(ivs[i]);
                    if (!tp || tp[0] != '@') continue;
                    id val = nil;
                    @try { val = object_getIvar(cur, ivs[i]); } @catch (NSException *e) { val = nil; }
                    t = AM27PageHeaderTitleFromContentObject(val);
                    if (t.length) { free(ivs); return t; }
                }
                free(ivs);
                cls = class_getSuperclass(cls);
            }
        }
        // Last resort: PageHeaderContentView may only be reachable through the view tree.
        NSMutableArray<UIView *> *vq = [NSMutableArray array];
        if (vc.isViewLoaded && vc.view) [vq addObject:vc.view];
        NSUInteger vi = 0, visited = 0;
        while (vi < vq.count && visited++ < 1800) {
            UIView *v = vq[vi++];
            NSString *vcn = NSStringFromClass([v class]) ?: @"";
            if ([vcn containsString:@"PageHeaderContent"]) {
                NSString *t = AM27PageHeaderTitleFromContentObject(v);
                if (t.length) return t;
            }
            for (UIView *sub in v.subviews) [vq addObject:sub];
        }
    } @catch (NSException *e) {
        AM27LogException(@"Pinned.pageHeaderTitle", e);
    }
    return nil;
}

static void AM27PinScanView(UIView *v, UIView *root, int depth, NSInteger *visited,
                            NSString **best, CGFloat *bestScore) {
    if (!v || depth > 40 || *visited > 2200) return;
    (*visited)++;
    @try {
        if (!v.hidden && v.alpha >= 0.05) {
            CGRect r = [v convertRect:v.bounds toView:root];
            CGFloat maxY = root.bounds.size.height * 0.60;
            if (r.size.width >= 1.0 && r.size.height >= 1.0 && r.size.height <= root.bounds.size.height &&
                r.origin.y >= -30.0 && r.origin.y <= maxY &&
                r.origin.x >= -20.0 && r.origin.x <= root.bounds.size.width) {
                NSString *cn = NSStringFromClass([v class]) ?: @"";
                if ([v isKindOfClass:[UILabel class]]) {
                    UILabel *l = (UILabel *)v;
                    NSString *t = AM27TrimmedText(l.text);
                    if (t.length > 0 && t.length <= 90 &&
                        ![t isEqualToString:@"音乐"] && ![t isEqualToString:@"Music"]) {
                        CGFloat score = l.font.pointSize * 3.0 + MIN((CGFloat)t.length, 24.0) * 0.3;
                        if (score > *bestScore) {
                            *bestScore = score;
                            *best = t;
                        }
                    }
                } else if (![v isKindOfClass:[UIControl class]] &&
                           ![cn containsString:@"Button"] &&
                           ![cn containsString:@"NavigationBar"] &&
                           ![cn containsString:@"TabBar"]) {
                    NSString *al = AM27TrimmedText(v.accessibilityLabel);
                    if (al.length > 0 && al.length <= 90 &&
                        ![al isEqualToString:@"音乐"] && ![al isEqualToString:@"Music"]) {
                        BOOL hint = [cn containsString:@"Header"] || [cn containsString:@"Title"] ||
                                    [cn containsString:@"Promotional"] || [cn containsString:@"Parallax"] ||
                                    [cn containsString:@"Biography"] || [cn containsString:@"Hero"] ||
                                    [cn containsString:@"Text"];
                        CGFloat score = hint ? 42.0 : 12.0;
                        if (score > *bestScore) {
                            *bestScore = score;
                            *best = al;
                        }
                    }
                }
            }
        }
        for (UIView *sub in v.subviews) {
            AM27PinScanView(sub, root, depth + 1, visited, best, bestScore);
        }
    } @catch (NSException *e) {
        // scanning is best effort only
    }
}

static NSString *AM27ExtractPinTitle(UIViewController *vc, NSString *type, BOOL allowFallback) {
    if (!vc) return nil;
    // Playlist / album details: -title can hold the curator / artist subtitle (e.g. "A shuan"
    // or "Terence Lam"), so prefer the model's own name/title, then Music's page header title
    // (`PageHeaderContentViewController.pageTitle`), which is the actual album/playlist name.
    // Artist pages expose the artist name via -title.
    if ([type isEqualToString:@"playlist"] || [type isEqualToString:@"album"]) {
        NSString *m = AM27ModelTitleFromVC(vc, type);
        if (m.length) return m;
        NSString *h = AM27PageHeaderTitleFromVC(vc);
        if (h.length) {
            AM27Log(@"pin title from page header on %@ type=%@ title=%@", NSStringFromClass([vc class]), type, h);
            return h;
        }
        // Header/model not ready yet (or unavailable): wait for a later retry instead of
        // immediately caching the artist/curator name from -title. Only after several tries
        // allow the weak fallbacks below.
        if (!allowFallback) return nil;
        UIView *root0 = vc.view;
        if (root0) {
            NSString *best0 = nil;
            CGFloat bestScore0 = 0;
            NSInteger visited0 = 0;
            AM27PinScanView(root0, root0, 0, &visited0, &best0, &bestScore0);
            if (best0.length) {
                AM27Log(@"pin title from header label on %@ type=%@ title=%@", NSStringFromClass([vc class]), type, best0);
                return best0;
            }
        }
    }
    @try {
        if ([vc respondsToSelector:@selector(title)]) {
            id t = [vc title];
            NSString *s = AM27TrimmedText([t isKindOfClass:[NSString class]] ? t : nil);
            if (s.length && ![s isEqualToString:@"音乐"] && ![s isEqualToString:@"Music"]) return s;
        }
    } @catch (NSException *e) { /* ignore */ }
    NSString *h = AM27PageHeaderTitleFromVC(vc);
    if (h.length) return h;
    NSString *m = AM27ModelTitleFromVC(vc, type);
    if (m.length) return m;
    UIView *root = vc.view;
    if (root) {
        NSString *best = nil;
        CGFloat bestScore = 0;
        NSInteger visited = 0;
        AM27PinScanView(root, root, 0, &visited, &best, &bestScore);
        if (best.length) return best;
    }
    return nil;
}

static BOOL AM27JSDrivenIsArtistPage(UIViewController *vc) {
    if (!vc) return NO;
    Ivar iv = class_getInstanceVariable(object_getClass(vc), "isArtistPromotionalLayoutStyle");
    if (iv) {
        @try {
            uint8_t *base = (uint8_t *)(__bridge void *)vc;
            BOOL flag = *((BOOL *)(base + ivar_getOffset(iv)));
            if (flag) return YES;
        } @catch (NSException *e) { /* ignore */ }
    }
    for (UIViewController *c in vc.childViewControllers) {
        NSString *cn = NSStringFromClass([c class]) ?: @"";
        if ([cn containsString:@"PromotionalParallaxViewController"] ||
            [cn containsString:@"PageHeaderContentViewController"]) {
            return YES;
        }
    }
    return NO;
}

static BOOL AM27ArtistPageSticky(UIViewController *vc) {
    if (!vc) return NO;
    NSString *cn = NSStringFromClass([vc class]) ?: @"";
    if (![cn isEqualToString:@"MusicApplication.JSDrivenViewController"]) return NO;
    if (objc_getAssociatedObject(vc, &kAM27ArtistStickyKey)) return YES;
    if (AM27JSDrivenIsArtistPage(vc)) {
        objc_setAssociatedObject(vc, &kAM27ArtistStickyKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return YES;
    }
    return NO;
}

static NSString *AM27PinTypeForVC(UIViewController *vc) {
    if (!vc) return nil;
    NSString *cn = NSStringFromClass([vc class]) ?: @"";
    if ([cn containsString:@"PlaylistDetailViewController"]) return @"playlist";
    if ([cn containsString:@"AlbumDetailViewController"]) return @"album";
    // Only the top-level JSDriven page controller (not its child JSDriven subclasses such as
    // JSShelfViewController / JSVerticalStackViewController / JSParagraphViewController) may
    // create the artist pin button; otherwise nested child VCs add duplicate floating pins.
    if ([cn isEqualToString:@"MusicApplication.JSDrivenViewController"] &&
        AM27ArtistPageSticky(vc)) {
        return @"artist";
    }
    return nil;
}

static UIImage *AM27PinSymbol(NSString *name, CGFloat pt) {
    UIImageSymbolConfiguration *cfg =
        [UIImageSymbolConfiguration configurationWithPointSize:pt weight:UIImageSymbolWeightSemibold];
    UIImage *img = [UIImage systemImageNamed:name withConfiguration:cfg];
    if (!img) img = [UIImage systemImageNamed:name];
    return img;
}

static UIImage *AM27PinTypeSymbol(NSString *type, CGFloat pt) {
    if ([type isEqualToString:@"playlist"]) return AM27PinSymbol(@"music.note.list", pt);
    if ([type isEqualToString:@"album"]) return AM27PinSymbol(@"square.stack.fill", pt);
    return AM27PinSymbol(@"person.fill", pt);
}

static NSString *AM27PinTypeLabel(NSString *type) {
    if ([type isEqualToString:@"playlist"]) return @"歌单";
    if ([type isEqualToString:@"album"]) return @"专辑";
    return @"艺人";
}

@interface AM27PinButton : UIButton
@end
@implementation AM27PinButton
@end

@interface AM27PinnedBarView : UIView
@end
@implementation AM27PinnedBarView
@end

@interface AM27PinnedChipButton : UIButton
@end
@implementation AM27PinnedChipButton
@end

static UIViewController *AM27TopViewController(void) {
    for (UIWindow *w in AM27AllWindows()) {
        if (!w.isKeyWindow) continue;
        UIViewController *vc = w.rootViewController;
        while (vc.presentedViewController && !vc.presentedViewController.isBeingDismissed) {
            vc = vc.presentedViewController;
        }
        if (vc) return vc;
    }
    return nil;
}

static void AM27RefreshPinnedButtonsAndBars(void);
static void AM27SchedulePageRefresh(UIViewController *vc);
static UIScrollView *AM27PinnedMainScrollView(UIView *root);

#pragma mark - M3.1 (0.3.4): pinned chip direct reopen

/// Pinned items keep a strong reference to the original detail VC for the lifetime
/// of this app session. Tapping a pinned chip pushes that same VC back onto the
/// detail navigation stack, so the page (and its data/scroll state) returns without
/// rebuilding anything or touching the app's model database.
static NSString *AM27PinKey(NSString *type, NSString *title) {
    return [NSString stringWithFormat:@"%@\n%@", type ?: @"", title ?: @""];
}

static NSMutableDictionary<NSString *, UIViewController *> *AM27RetainedPinVCStore(void) {
    static NSMutableDictionary<NSString *, UIViewController *> *store = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        store = [NSMutableDictionary dictionary];
    });
    return store;
}

static void AM27PinnedRememberVC(UIViewController *vc, NSString *type, NSString *title) {
    if (!vc || !type.length || !title.length) return;
    @try {
        NSMutableDictionary<NSString *, UIViewController *> *store = AM27RetainedPinVCStore();
        NSString *key = AM27PinKey(type, title);
        UIViewController *old = store[key];
        if (old == vc) return;
        store[key] = vc;
        AM27Log(@"pin retained vc on %@ type=%@ title=%@ (hadOld=%d)",
                NSStringFromClass([vc class]), type, title, old != nil);
    } @catch (NSException *e) {
        AM27LogException(@"Pinned.rememberVC", e);
    }
}

static void AM27PinnedForgetVC(NSString *type, NSString *title) {
    if (!type.length || !title.length) return;
    @try {
        NSMutableDictionary<NSString *, UIViewController *> *store = AM27RetainedPinVCStore();
        NSString *key = AM27PinKey(type, title);
        UIViewController *old = store[key];
        if (old) {
            [store removeObjectForKey:key];
            AM27Log(@"pin released retained vc on %@ type=%@ title=%@",
                    NSStringFromClass([old class]), type, title);
        }
    } @catch (NSException *e) {
        AM27LogException(@"Pinned.forgetVC", e);
    }
}

static void AM27PinnedReleaseAllRetainedVCs(void) {
    @try {
        NSMutableDictionary<NSString *, UIViewController *> *store = AM27RetainedPinVCStore();
        if (store.count) {
            AM27Log(@"pin released all retained vcs count=%lu", (unsigned long)store.count);
            [store removeAllObjects];
        }
    } @catch (NSException *e) {
        // ignore
    }
}

static void AM27CollectNavControllers(UIViewController *vc, NSMutableArray<UINavigationController *> *out) {
    if (!vc) return;
    if ([vc isKindOfClass:[UINavigationController class]]) [out addObject:(UINavigationController *)vc];
    for (UIViewController *c in vc.childViewControllers) AM27CollectNavControllers(c, out);
}

/// Pick the visible detail navigation controller (the largest one on the key window;
/// in the split layout this is the right-hand detail column, not the 420pt sidebar).
static UINavigationController *AM27VisibleDetailNavController(void) {
    UIWindow *keyWin = nil;
    for (UIWindow *w in AM27AllWindows()) {
        if (w.isKeyWindow) { keyWin = w; break; }
    }
    if (!keyWin) return nil;
    NSMutableArray<UINavigationController *> *navs = [NSMutableArray array];
    AM27CollectNavControllers(keyWin.rootViewController, navs);
    UINavigationController *best = nil;
    CGFloat bestArea = 0;
    for (UINavigationController *nav in navs) {
        @try {
            if (!nav.isViewLoaded || !nav.view.window || nav.view.hidden || nav.view.alpha < 0.05) continue;
            if (!nav.viewControllers.count) continue;
            UIViewController *top = nav.topViewController;
            if (!top) continue;
            NSString *topCN = NSStringFromClass([top class]) ?: @"";
            if ([top isKindOfClass:[UIAlertController class]] || [topCN containsString:@"Alert"]) continue;
            CGRect r = [nav.view convertRect:nav.view.bounds toView:nil];
            CGFloat area = r.size.width * r.size.height;
            if (area > bestArea) { bestArea = area; best = nav; }
        } @catch (NSException *e) {
            // skip this nav
        }
    }
    return best;
}

static void AM27PinnedResetScrollToTop(UIViewController *vc) {
    if (!vc) return;
    @try {
        UIScrollView *sc = AM27PinnedMainScrollView(vc.view);
        if (!sc) return;
        CGFloat top = -sc.adjustedContentInset.top;
        CGPoint old = sc.contentOffset;
        CGPoint want = CGPointMake(0.0, top);
        if (fabs(old.y - top) > 0.5) {
            sc.contentOffset = want;
        }
        id del = sc.delegate;
        if (del && [del respondsToSelector:@selector(scrollViewDidScroll:)]) {
            [(id<UIScrollViewDelegate>)del scrollViewDidScroll:sc];
        }
        [sc setNeedsLayout];
        [vc.view setNeedsLayout];
        AM27Log(@"pinned direct open scroll reset on %@ sc=%@ fromY=%.1f toY=%.1f",
                NSStringFromClass([vc class]), NSStringFromClass([sc class]), old.y, sc.contentOffset.y);
    } @catch (NSException *e) {
        AM27LogException(@"Pinned.resetScroll", e);
    }
}

/// Try to reopen the original page for a pinned item.
/// Returns YES when a retained VC was pushed/popped into view.
static BOOL AM27PinnedTryOpenOriginal(NSString *type, NSString *title) {
    if (!type.length || !title.length) return NO;
    @try {
        NSMutableDictionary<NSString *, UIViewController *> *store = AM27RetainedPinVCStore();
        UIViewController *vc = store[AM27PinKey(type, title)];
        if (!vc) {
            AM27Log(@"pinned direct open miss type=%@ title=%@ reason=no-retained-vc", type, title);
            return NO;
        }
        UINavigationController *nav = AM27VisibleDetailNavController();
        if (!nav) {
            AM27Log(@"pinned direct open miss type=%@ title=%@ reason=no-detail-nav", type, title);
            return NO;
        }
        NSString *navCN = NSStringFromClass([nav class]) ?: @"";
        NSString *topCN = NSStringFromClass([nav.topViewController class]) ?: @"";
        AM27Log(@"pinned direct open attempt type=%@ title=%@ vc=%@ nav=%@ top=%@",
                type, title, NSStringFromClass([vc class]), navCN, topCN);
        if (vc.navigationController == nav) {
            if (nav.topViewController == vc) {
                AM27Log(@"pinned direct open ok type=%@ title=%@ alreadyTop=1", type, title);
                return YES;
            }
            BOOL ok = [nav popToViewController:vc animated:YES] != nil;
            AM27Log(@"pinned direct open ok=%d type=%@ title=%@ mode=popTo", ok, type, title);
            if (ok) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                                   AM27PinnedResetScrollToTop(vc);
                                   AM27SchedulePageRefresh(vc);
                               });
            }
            return ok;
        }
        if (vc.navigationController || vc.parentViewController || vc.presentingViewController) {
            AM27Log(@"pinned direct open miss type=%@ title=%@ reason=vc-busy nav=%@ parent=%@",
                    type, title, vc.navigationController ? @"yes" : @"no",
                    vc.parentViewController ? @"yes" : @"no");
            return NO;
        }
        // Re-pushing the exact original VC instance. Its view is still loaded; UIKit runs
        // viewWillAppear/viewDidAppear and the app's own layout hooks refresh the page.
        // Artist pages keep their scroll offset from the previous visit; without a reset
        // the page can show both the inline nav title and the large header title at once.
        Ivar resetIv = class_getInstanceVariable(object_getClass(vc), "needsContentOffsetResetOnViewDidAppear");
        if (resetIv) {
            @try {
                uint8_t *base = (uint8_t *)(__bridge void *)vc;
                *((uint8_t *)(base + ivar_getOffset(resetIv))) = 1;
            } @catch (NSException *e) { /* ignore */ }
        }
        [vc.view setNeedsLayout];
        [nav pushViewController:vc animated:YES];
        BOOL nowTop = (nav.topViewController == vc);
        AM27Log(@"pinned direct open ok=%d type=%@ title=%@ mode=push nav=%@ vc=%@",
                nowTop, type, title, navCN, NSStringFromClass([vc class]));
        if (nowTop) {
            AM27PinnedResetScrollToTop(vc);
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                               AM27PinnedResetScrollToTop(vc);
                               [vc.view setNeedsLayout];
                               [vc.view layoutIfNeeded];
                               AM27SchedulePageRefresh(vc);
                           });
        }
        return nowTop;
    } @catch (NSException *e) {
        AM27LogException(@"Pinned.openOriginal", e);
        return NO;
    }
}

@interface AM27PinButtonTarget : NSObject
@property (nonatomic, weak) UIViewController *vc;
@property (nonatomic, weak) UIButton *button;
@property (nonatomic, copy) NSString *type;
@property (nonatomic, copy) NSString *title;
- (void)refresh;
- (void)tapped:(UIButton *)sender;
@end
@implementation AM27PinButtonTarget
- (void)refresh {
    @try {
        UIButton *b = self.button;
        if (!b) return;
        BOOL pinned = AM27PinContains(self.type, self.title);
        b.hidden = !(self.title.length > 0 && self.type.length > 0);
        [b setImage:AM27PinSymbol(pinned ? @"pin.fill" : @"pin", 16.0) forState:UIControlStateNormal];
        b.tintColor = pinned ? AM27AccentBlueColor() : [UIColor colorWithWhite:1.0 alpha:0.92];
        b.backgroundColor = pinned ? [UIColor colorWithWhite:1.0 alpha:0.92] : [UIColor colorWithWhite:0.0 alpha:0.38];
        b.accessibilityLabel = pinned ? [NSString stringWithFormat:@"取消置顶%@", self.title]
                                      : [NSString stringWithFormat:@"置顶%@", self.title];
    } @catch (NSException *e) {
        AM27LogException(@"PinButton.refresh", e);
    }
}
- (void)tapped:(UIButton *)sender {
    (void)sender;
    @try {
        if (!self.type.length || !self.title.length) return;
        BOOL now = AM27PinToggle(self.type, self.title);
        if (now && self.vc) AM27PinnedRememberVC(self.vc, self.type, self.title);
        else if (!now) AM27PinnedForgetVC(self.type, self.title);
        UIImpactFeedbackGenerator *h = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
        [h impactOccurred];
        AM27Log(@"pin button tapped type=%@ title=%@ nowPinned=%d", self.type, self.title, now);
        AM27RefreshPinnedButtonsAndBars();
    } @catch (NSException *e) {
        AM27LogException(@"PinButton.tap", e);
    }
}
@end

@interface AM27PinRemoveTarget : NSObject
@property (nonatomic, copy) NSString *type;
@property (nonatomic, copy) NSString *title;
- (void)tapped:(UIButton *)sender;
@end
@implementation AM27PinRemoveTarget
- (void)tapped:(UIButton *)sender {
    (void)sender;
    @try {
        if (!self.type.length || !self.title.length) return;
        if (AM27PinContains(self.type, self.title)) {
            AM27PinToggle(self.type, self.title);
            AM27PinnedForgetVC(self.type, self.title);
        }
        AM27RefreshPinnedButtonsAndBars();
    } @catch (NSException *e) {
        AM27LogException(@"PinRemove.tap", e);
    }
}
@end

@interface AM27PinChipTarget : NSObject
@property (nonatomic, copy) NSString *type;
@property (nonatomic, copy) NSString *title;
- (void)tapped:(UIButton *)sender;
@end
@implementation AM27PinChipTarget
- (void)tapped:(UIButton *)sender {
    (void)sender;
    @try {
        if (!self.type.length || !self.title.length) return;
        UIViewController *top = AM27TopViewController();
        if (!top) return;
        AM27Log(@"pinned chip tapped type=%@ title=%@", self.type, self.title);
        if (AM27PinnedTryOpenOriginal(self.type, self.title)) {
            UIImpactFeedbackGenerator *h = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
            [h impactOccurred];
            return;
        }
        // App was restarted (no retained VC) or the page instance is unavailable:
        // fall back to the previous action sheet, with a short note explaining why.
        UIAlertController *ac = [UIAlertController alertControllerWithTitle:self.title
                                                                   message:[NSString stringWithFormat:@"已置顶的%@（重启后需先进入该页面一次，之后即可点击直达）", AM27PinTypeLabel(self.type)]
                                                            preferredStyle:UIAlertControllerStyleAlert];
        __weak AM27PinChipTarget *ws = self;
        [ac addAction:[UIAlertAction actionWithTitle:@"取消置顶" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
            (void)a;
            AM27PinChipTarget *ss = ws;
            if (ss && ss.type.length && ss.title.length) {
                if (AM27PinContains(ss.type, ss.title)) AM27PinToggle(ss.type, ss.title);
                AM27PinnedForgetVC(ss.type, ss.title);
                AM27RefreshPinnedButtonsAndBars();
            }
        }]];
        [ac addAction:[UIAlertAction actionWithTitle:@"关闭" style:UIAlertActionStyleCancel handler:nil]];
        [top presentViewController:ac animated:YES completion:nil];
    } @catch (NSException *e) {
        AM27LogException(@"PinChip.tap", e);
    }
}
@end

/// Find the page's MusicApplication.NavigationBar inside `root` and return its frame in root coordinates.
/// Returns CGRectNull when the nav bar is not part of this view subtree.
static CGRect AM27PinnedNavBarFrame(UIView *root) {
    if (!root) return CGRectNull;
    NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:root];
    NSUInteger guard = 0;
    while (stack.count && guard++ < 900) {
        UIView *v = stack.lastObject;
        [stack removeLastObject];
        NSString *cn = NSStringFromClass([v class]) ?: @"";
        if ([v isKindOfClass:[UINavigationBar class]] && [cn containsString:@"NavigationBar"]) {
            CGRect r = [v convertRect:v.bounds toView:root];
            if (r.size.width > 100.0 && r.size.height >= 28.0 && r.size.height <= 130.0 &&
                r.origin.y > -r.size.height && r.origin.y < 140.0) {
                return r;
            }
        }
        for (UIView *sub in v.subviews) [stack addObject:sub];
    }
    return CGRectNull;
}

/// Find the main vertical scroll view (vertical stack / collection view) of a page.
static UIScrollView *AM27PinnedMainScrollView(UIView *root) {
    if (!root) return nil;
    NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:root];
    UIScrollView *best = nil;
    CGFloat bestArea = 0;
    NSUInteger guard = 0;
    while (stack.count && guard++ < 1200) {
        UIView *v = stack.lastObject;
        [stack removeLastObject];
        if ([v isKindOfClass:[UIScrollView class]]) {
            UIScrollView *sc = (UIScrollView *)v;
            NSString *cn = NSStringFromClass([v class]) ?: @"";
            if (![cn containsString:@"AM27Pin"]) {
                CGRect r = [v convertRect:v.bounds toView:root];
                CGFloat minW = root.bounds.size.width * 0.55;
                CGFloat minH = root.bounds.size.height * 0.50;
                if (r.size.width >= minW && r.size.height >= minH && sc.scrollEnabled) {
                    // Exclude purely horizontal shelves (very wide content, low height).
                    BOOL vertical = (sc.contentSize.height > sc.bounds.size.height * 0.9) ||
                                    [v isKindOfClass:[UICollectionView class]] ||
                                    [v isKindOfClass:[UITableView class]];
                    if (vertical) {
                        CGFloat area = r.size.width * r.size.height;
                        BOOL isPageStack = [cn containsString:@"VerticalStack"];
                        if (isPageStack) area += 1e9; // prefer the page's outer vertical scroll view
                        if (area > bestArea) { bestArea = area; best = sc; }
                    }
                }
            }
        }
        for (UIView *sub in v.subviews) [stack addObject:sub];
    }
    return best;
}


static void AM27PinnedMigrateLegacyTitle(NSString *type, NSString *oldTitle, NSString *newTitle) {
    if (!type.length || !oldTitle.length || !newTitle.length || [oldTitle isEqualToString:newTitle]) return;
    @try {
        NSMutableArray<NSMutableDictionary *> *pins = AM27PinsLoad();
        NSInteger oldIdx = NSNotFound;
        BOOL hasNew = NO;
        for (NSUInteger i = 0; i < pins.count; i++) {
            NSDictionary *d = pins[i];
            if (![d[@"type"] isEqualToString:type]) continue;
            if ([d[@"title"] isEqualToString:newTitle]) hasNew = YES;
            if ([d[@"title"] isEqualToString:oldTitle]) oldIdx = (NSInteger)i;
        }
        if (oldIdx == NSNotFound || hasNew) return;
        NSMutableDictionary *d = pins[(NSUInteger)oldIdx];
        d[@"title"] = newTitle;
        BOOL ok = AM27PinsSave(pins);
        // Keep the in-session retained VC indexed under the corrected title as well.
        NSMutableDictionary<NSString *, UIViewController *> *store = AM27RetainedPinVCStore();
        UIViewController *vc = store[AM27PinKey(type, oldTitle)];
        if (vc) {
            store[AM27PinKey(type, newTitle)] = vc;
            [store removeObjectForKey:AM27PinKey(type, oldTitle)];
        }
        AM27Log(@"pinned migrated legacy title ok=%d type=%@ old=%@ new=%@",
                ok, type, oldTitle, newTitle);
    } @catch (NSException *e) {
        AM27LogException(@"Pinned.migrateTitle", e);
    }
}

static void AM27PinnedEnsurePinButton(UIViewController *vc, NSString *type, NSString *title) {
    UIView *root = vc.view;
    if (!root) return;
    AM27PinButton *btn = objc_getAssociatedObject(vc, &kAM27PinButtonKey);
    AM27PinButtonTarget *target = objc_getAssociatedObject(vc, &kAM27PinTargetKey);
    if (!btn) {
        btn = [AM27PinButton buttonWithType:UIButtonTypeSystem];
        btn.frame = CGRectMake(MAX(8.0, root.bounds.size.width - 134.0), 14.0, 38.0, 38.0);
        btn.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin;
        btn.layer.cornerRadius = 19.0;
        btn.layer.masksToBounds = YES;
        btn.layer.borderWidth = 1.0;
        btn.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.22].CGColor;
        btn.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.38];
        target = [[AM27PinButtonTarget alloc] init];
        target.vc = vc;
        target.button = btn;
        [btn addTarget:target action:@selector(tapped:) forControlEvents:UIControlEventTouchUpInside];
        objc_setAssociatedObject(vc, &kAM27PinButtonKey, btn, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(vc, &kAM27PinTargetKey, target, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        AM27Log(@"pin button created on %@ type=%@ title=%@", NSStringFromClass([vc class]), type, title ?: @"");
    }
    target.type = type ?: @"";
    target.title = title ?: @"";
    [target refresh];
    if (type.length && title.length && AM27PinContains(type, title)) {
        // Re-entering an already pinned page refreshes the retained instance used for direct reopen.
        AM27PinnedRememberVC(vc, type, title);
    }
    // Repair pins saved by older builds where album/playlist -title was the artist/curator name.
    if ((type.length && title.length) &&
        ([type isEqualToString:@"album"] || [type isEqualToString:@"playlist"])) {
        NSString *legacy = nil;
        @try {
            if ([vc respondsToSelector:@selector(title)]) {
                id t = [vc title];
                legacy = AM27TrimmedText([t isKindOfClass:[NSString class]] ? t : nil);
            }
        } @catch (NSException *e) { legacy = nil; }
        if (legacy.length && ![legacy isEqualToString:title]) {
            AM27PinnedMigrateLegacyTitle(type, legacy, title);
        }
    }
    btn.hidden = !(title.length > 0);
    CGFloat w = root.bounds.size.width;
    CGRect navFrame = AM27PinnedNavBarFrame(root);
    CGFloat y = 12.0;
    if (!CGRectIsNull(navFrame)) {
        // Align vertically with the app's own circular nav-bar buttons (share / favourite / more).
        y = MAX(4.0, navFrame.origin.y + (navFrame.size.height - 38.0) / 2.0);
    } else {
        CGFloat safeTop = root.safeAreaInsets.top;
        y = (safeTop > 20.0 ? safeTop : 0.0) + 12.0;
    }
    // Put the button INSIDE the page's main scroll view (in content coordinates) so it is a
    // normal page element: fixed under the "..." button at first, and scrolls away with the
    // page instead of floating over the foreground.
    // Once attached to a scroll view, keep that host (do not re-search while scrolling) so
    // the button never re-anchors / jumps to a different position mid-scroll.
    UIView *curSuper = btn.superview;
    UIScrollView *hostScroll = nil;
    if ([curSuper isKindOfClass:[UIScrollView class]] && curSuper != root) {
        hostScroll = (UIScrollView *)curSuper;
    } else {
        hostScroll = AM27PinnedMainScrollView(root);
    }
    UIView *host = hostScroll ?: root;
    // Stable top-anchored position inside the page scroll view:
    //   contentY is always derived for the page's top (independent of the current contentOffset),
    //   so attaching while the page is scrolled cannot pin the button down in the middle of content.
    //   contentX tracks the host viewport width so window resize / split view never shifts it left.
    CGFloat desiredRootY = y;
    if (btn.superview != host) {
        [btn removeFromSuperview];
        if (hostScroll) {
            UIView *sp = hostScroll.superview ?: root;
            CGRect hostInRoot = [sp convertRect:hostScroll.frame toView:root];
            CGFloat contentY = (desiredRootY - hostInRoot.origin.y) - hostScroll.adjustedContentInset.top;
            CGFloat contentX = hostScroll.bounds.size.width - 54.0;
            btn.frame = CGRectMake(MAX(8.0, contentX), contentY, 38.0, 38.0);
            btn.autoresizingMask = UIViewAutoresizingNone;
            objc_setAssociatedObject(btn, &kAM27PinHostWidthKey,
                                     @(hostScroll.bounds.size.width), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            objc_setAssociatedObject(btn, &kAM27PinRootSizeKey,
                                     [NSValue valueWithCGSize:root.bounds.size], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            objc_setAssociatedObject(btn, &kAM27PinDesiredYKey,
                                     @(desiredRootY), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        } else {
            btn.frame = CGRectMake(MAX(8.0, w - 54.0), y, 38.0, 38.0);
            btn.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin;
            objc_setAssociatedObject(btn, &kAM27PinHostWidthKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            objc_setAssociatedObject(btn, &kAM27PinRootSizeKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            objc_setAssociatedObject(btn, &kAM27PinDesiredYKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        [host addSubview:btn];
        AM27Log(@"pin button added on %@ host=%@ frame=%@ title=%@",
                NSStringFromClass([vc class]), hostScroll ? NSStringFromClass([hostScroll class]) : @"root",
                NSStringFromCGRect(btn.frame), title ?: @"");
    } else if (hostScroll) {
        NSValue *oldRootSize = objc_getAssociatedObject(btn, &kAM27PinRootSizeKey);
        NSNumber *oldW = objc_getAssociatedObject(btn, &kAM27PinHostWidthKey);
        CGSize curRootSize = root.bounds.size;
        CGFloat curHostW = hostScroll.bounds.size.width;
        BOOL rootResized = oldRootSize && !CGSizeEqualToSize(oldRootSize.CGSizeValue, curRootSize);
        BOOL hostResized = oldW && fabs(curHostW - oldW.doubleValue) > 0.5;
        if (rootResized || hostResized) {
            CGRect f = btn.frame;
            f.origin.x = MAX(8.0, curHostW - 54.0);
            if (rootResized) {
                // Re-evaluate the nav-bar anchor for the new window geometry (never uses contentOffset).
                CGRect nav2 = AM27PinnedNavBarFrame(root);
                CGFloat newDesiredY = 12.0;
                if (!CGRectIsNull(nav2)) {
                    newDesiredY = MAX(4.0, nav2.origin.y + (nav2.size.height - 38.0) / 2.0);
                } else {
                    CGFloat st = root.safeAreaInsets.top;
                    newDesiredY = (st > 20.0 ? st : 0.0) + 12.0;
                }
                UIView *sp = hostScroll.superview ?: root;
                CGRect hostInRoot = [sp convertRect:hostScroll.frame toView:root];
                f.origin.y = (newDesiredY - hostInRoot.origin.y) - hostScroll.adjustedContentInset.top;
                objc_setAssociatedObject(btn, &kAM27PinDesiredYKey, @(newDesiredY), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                objc_setAssociatedObject(btn, &kAM27PinRootSizeKey,
                                         [NSValue valueWithCGSize:curRootSize], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
            btn.frame = f;
            objc_setAssociatedObject(btn, &kAM27PinHostWidthKey, @(curHostW), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            AM27Log(@"pin button repositioned on %@ root=%@ hostW=%.1f frame=%@",
                    NSStringFromClass([vc class]), NSStringFromCGSize(curRootSize), curHostW, NSStringFromCGRect(f));
        }
    } else {
        // Root fallback: keep it in the corner below the nav bar.
        btn.frame = CGRectMake(MAX(8.0, w - 54.0), y, 38.0, 38.0);
    }
    [host bringSubviewToFront:btn];
}

static void AM27PinnedRebuildBar(UIViewController *vc, AM27PinnedBarView *bar, NSArray<NSDictionary *> *pins) {
    UIScrollView *sc = nil;
    for (UIView *sub in bar.subviews) {
        if ([sub isKindOfClass:[UIScrollView class]]) { sc = (UIScrollView *)sub; break; }
    }
    if (!sc) return;
    for (UIView *sub in sc.subviews.copy) [sub removeFromSuperview];
    CGFloat x = 10.0;
    CGFloat h = 34.0;
    CGFloat y = (bar.bounds.size.height - h) / 2.0;
    UIFont *font = [UIFont systemFontOfSize:15.0 weight:UIFontWeightSemibold];
    for (NSDictionary *p in pins) {
        NSString *type = p[@"type"];
        NSString *title = p[@"title"];
        if (!type.length || !title.length) continue;
        NSAttributedString *attr = [[NSAttributedString alloc]
            initWithString:title attributes:@{NSFontAttributeName: font}];
        CGFloat tw = ceil([attr size].width);
        tw = MIN(tw, 220.0);
        CGFloat chipW = 10.0 + 16.0 + 6.0 + tw + 6.0 + 22.0 + 8.0;
        AM27PinnedChipButton *chip = [AM27PinnedChipButton buttonWithType:UIButtonTypeCustom];
        chip.frame = CGRectMake(x, y, chipW, h);
        chip.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.16];
        chip.layer.cornerRadius = 12.0;
        chip.layer.masksToBounds = YES;

        UIImageView *icon = [[UIImageView alloc] initWithImage:AM27PinTypeSymbol(type, 13.0)];
        icon.tintColor = [UIColor colorWithWhite:1.0 alpha:0.9];
        icon.contentMode = UIViewContentModeScaleAspectFit;
        icon.frame = CGRectMake(10.0, (h - 16.0) / 2.0, 16.0, 16.0);
        icon.userInteractionEnabled = NO;
        [chip addSubview:icon];

        UILabel *lab = [[UILabel alloc] initWithFrame:CGRectMake(32.0, 0, tw, h)];
        lab.text = title;
        lab.font = font;
        lab.textColor = [UIColor whiteColor];
        lab.lineBreakMode = NSLineBreakByTruncatingTail;
        lab.userInteractionEnabled = NO;
        [chip addSubview:lab];

        AM27PinRemoveTarget *rem = [[AM27PinRemoveTarget alloc] init];
        rem.type = type;
        rem.title = title;
        UIButton *xbtn = [UIButton buttonWithType:UIButtonTypeSystem];
        xbtn.frame = CGRectMake(chipW - 30.0, (h - 28.0) / 2.0, 28.0, 28.0);
        [xbtn setImage:AM27PinSymbol(@"xmark", 10.0) forState:UIControlStateNormal];
        xbtn.tintColor = [UIColor colorWithWhite:1.0 alpha:0.82];
        xbtn.accessibilityLabel = [NSString stringWithFormat:@"取消置顶%@", title];
        [xbtn addTarget:rem action:@selector(tapped:) forControlEvents:UIControlEventTouchUpInside];
        [chip addSubview:xbtn];

        AM27PinChipTarget *ct = [[AM27PinChipTarget alloc] init];
        ct.type = type;
        ct.title = title;
        [chip addTarget:ct action:@selector(tapped:) forControlEvents:UIControlEventTouchUpInside];
        chip.accessibilityLabel = [NSString stringWithFormat:@"已置顶%@ %@", AM27PinTypeLabel(type), title];
        objc_setAssociatedObject(chip, "am27.chipTarget", ct, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(chip, "am27.removeTarget", rem, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [sc addSubview:chip];
        x += chipW + 8.0;
    }
    sc.contentSize = CGSizeMake(x, h);
}

/// Reserve space at the top of Listen Now's main scroll view so the pinned bar
/// sits in its own strip and never blurs/covers the first section heading.
/// The scroll view's original top inset is remembered on the scroll view itself.
static void AM27PinnedApplyListInset(UIViewController *vc, CGFloat extraTop) {
    UIView *root = vc.view;
    if (!root) return;
    UIScrollView *sc = AM27PinnedMainScrollView(root);
    if (!sc) return;
    NSNumber *orig = objc_getAssociatedObject(sc, &kAM27PinnedInsetOrigKey);
    if (extraTop > 0.0) {
        if (!orig) {
            orig = @(sc.contentInset.top);
            objc_setAssociatedObject(sc, &kAM27PinnedInsetOrigKey, orig, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            AM27Log(@"pinned bar inset base on %@: top=%.1f (+%.1f)", NSStringFromClass([vc class]),
                    orig.doubleValue, extraTop);
        }
        CGFloat want = orig.doubleValue + extraTop;
        UIEdgeInsets ins = sc.contentInset;
        if (fabs(ins.top - want) > 0.5) {
            ins.top = want;
            sc.contentInset = ins;
        }
    } else if (orig) {
        UIEdgeInsets ins = sc.contentInset;
        if (fabs(ins.top - orig.doubleValue) > 0.5) {
            ins.top = orig.doubleValue;
            sc.contentInset = ins;
            AM27Log(@"pinned bar inset restored on %@: top=%.1f", NSStringFromClass([vc class]), orig.doubleValue);
        }
        objc_setAssociatedObject(sc, &kAM27PinnedInsetOrigKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
}

static void AM27PinnedEnsureBar(UIViewController *vc) {
    UIView *root = vc.view;
    if (!root) return;
    AM27PinnedBarView *bar = objc_getAssociatedObject(vc, &kAM27PinnedBarKey);
    if (!bar) {
        bar = [[AM27PinnedBarView alloc] initWithFrame:CGRectMake(12.0, 8.0, MAX(120.0, root.bounds.size.width - 24.0), 44.0)];
        bar.autoresizingMask = UIViewAutoresizingFlexibleWidth;
        bar.layer.cornerRadius = 16.0;
        bar.layer.masksToBounds = YES;
        bar.backgroundColor = [UIColor colorWithWhite:0.06 alpha:0.42];
        UIVisualEffectView *glass = [[UIVisualEffectView alloc] initWithEffect:
            [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark]];
        glass.frame = bar.bounds;
        glass.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        glass.userInteractionEnabled = NO;
        [bar addSubview:glass];
        UIScrollView *sc = [[UIScrollView alloc] initWithFrame:bar.bounds];
        sc.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        sc.showsHorizontalScrollIndicator = NO;
        sc.showsVerticalScrollIndicator = NO;
        sc.alwaysBounceVertical = NO;
        sc.backgroundColor = [UIColor clearColor];
        [bar addSubview:sc];
        objc_setAssociatedObject(vc, &kAM27PinnedBarKey, bar, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        AM27Log(@"pinned bar created on %@", NSStringFromClass([vc class]));
    }
    if (!bar.superview) {
        [root addSubview:bar];
        AM27Log(@"pinned bar added on %@", NSStringFromClass([vc class]));
    }
    CGFloat y = 8.0;
    CGRect navFrame = AM27PinnedNavBarFrame(root);
    if (!CGRectIsNull(navFrame)) {
        CGFloat bottom = navFrame.origin.y + navFrame.size.height;
        if (bottom > y && bottom < root.bounds.size.height * 0.25) y = bottom + 6.0;
    } else {
        CGFloat safeTop = root.safeAreaInsets.top;
        if (safeTop > 20.0) y = safeTop + 4.0;
    }
    bar.frame = CGRectMake(12.0, y, MAX(120.0, root.bounds.size.width - 24.0), 44.0);
    NSArray<NSDictionary *> *pins = AM27PinsLoad();
    AM27PinnedApplyListInset(vc, pins.count > 0 ? 58.0 : 0.0);
    NSMutableString *sig = [NSMutableString string];
    for (NSDictionary *p in pins) {
        [sig appendFormat:@"%@|%@;", p[@"type"] ?: @"", p[@"title"] ?: @""];
    }
    NSString *oldSig = objc_getAssociatedObject(vc, &kAM27PinnedBarSigKey);
    if (![oldSig isEqualToString:sig]) {
        objc_setAssociatedObject(vc, &kAM27PinnedBarSigKey, [sig copy], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        AM27PinnedRebuildBar(vc, bar, pins);
        AM27Log(@"pinned bar rebuilt on %@ count=%lu", NSStringFromClass([vc class]), (unsigned long)pins.count);
    }
    bar.hidden = (pins.count == 0);
    [root bringSubviewToFront:bar];
}

static void AM27PinnedOnPageApply(UIViewController *vc) {
    if (!vc || !vc.isViewLoaded) return;
    @try {
        NSString *cn = NSStringFromClass([vc class]) ?: @"";
        if ([cn containsString:@"JSListenNowTabViewController"]) {
            AM27PinnedEnsureBar(vc);
        }
        NSString *type = AM27PinTypeForVC(vc);
        if (type.length) {
            NSString *title = objc_getAssociatedObject(vc, &kAM27PinTitleKey);
            if (!title.length) {
                NSNumber *lastTry = objc_getAssociatedObject(vc, &kAM27PinTitleTryKey);
                CFTimeInterval now = CACurrentMediaTime();
                if (!lastTry || now - lastTry.doubleValue >= 0.8) {
                    objc_setAssociatedObject(vc, &kAM27PinTitleTryKey, @(now), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                    NSInteger tries = [objc_getAssociatedObject(vc, &kAM27PinTitleTryCountKey) integerValue] + 1;
                    objc_setAssociatedObject(vc, &kAM27PinTitleTryCountKey, @(tries), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                    title = AM27ExtractPinTitle(vc, type, tries >= 6);
                    if (title.length) {
                        objc_setAssociatedObject(vc, &kAM27PinTitleKey, [title copy], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                        AM27Log(@"pin title resolved on %@ type=%@ title=%@ tries=%ld", cn, type, title, (long)tries);
                    } else {
                        AM27Log(@"pin title pending on %@ type=%@ tries=%ld", cn, type, (long)tries);
                    }
                }
            }
            if (title.length) AM27PinnedEnsurePinButton(vc, type, title);
        }
    } @catch (NSException *e) {
        AM27LogException(@"Pinned.pageApply", e);
    }
}

static void AM27PinnedTeardown(UIViewController *vc) {
    if (!vc || !vc.isViewLoaded) return;
    @try {
        UIButton *btn = objc_getAssociatedObject(vc, &kAM27PinButtonKey);
        if (btn && btn.superview) { [btn removeFromSuperview]; }
        AM27PinnedBarView *bar = objc_getAssociatedObject(vc, &kAM27PinnedBarKey);
        if (bar && bar.superview) { [bar removeFromSuperview]; }
    } @catch (NSException *e) {
        // ignore
    }
}

static void AM27PinnedWalkVC(UIViewController *vc) {
    if (!vc) return;
    @try {
        AM27PinButtonTarget *target = objc_getAssociatedObject(vc, &kAM27PinTargetKey);
        if (target) [target refresh];
        if (vc.isViewLoaded && objc_getAssociatedObject(vc, &kAM27PinnedBarKey)) {
            AM27PinnedEnsureBar(vc);
        }
        for (UIViewController *c in vc.childViewControllers) AM27PinnedWalkVC(c);
        if (vc.presentedViewController) AM27PinnedWalkVC(vc.presentedViewController);
    } @catch (NSException *e) {
        // ignore
    }
}

static void AM27RefreshPinnedButtonsAndBars(void) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ AM27RefreshPinnedButtonsAndBars(); });
        return;
    }
    @try {
        AM27Settings *s = AM27Settings.shared;
        BOOL on = s.enabled && !s.safeMode && s.pinnedEnabled;
        if (!on) AM27PinnedReleaseAllRetainedVCs();
        for (UIWindow *w in AM27AllWindows()) {
            if (on) {
                AM27PinnedWalkVC(w.rootViewController);
            } else {
                // tear down on disabled
                NSMutableArray<UIViewController *> *stack = [NSMutableArray array];
                if (w.rootViewController) [stack addObject:w.rootViewController];
                while (stack.count) {
                    UIViewController *v = stack.lastObject;
                    [stack removeLastObject];
                    AM27PinnedTeardown(v);
                    for (UIViewController *c in v.childViewControllers) [stack addObject:c];
                    if (v.presentedViewController) [stack addObject:v.presentedViewController];
                }
            }
        }
    } @catch (NSException *e) {
        AM27LogException(@"Pinned.refreshUI", e);
    }
}

static void AM27RefreshPinnedUI(void) {
    AM27RefreshPinnedButtonsAndBars();
}

#pragma mark - M4 (0.4.5): real Apple Music artist logo (artistLogo) + left aligned native header

static char kAM27ArtistLogoViewKey;
static char kAM27ArtistLogoOrigTitleKey;
static char kAM27ArtistLogoTitleStoredKey;
static char kAM27ArtistLogoSigKey;
static char kAM27ArtistLogoHasFrameKey;

@interface AM27ArtistLogoView : UIView
@property (nonatomic, strong) UIImageView *imageView;
@property (nonatomic, strong) UILabel *label;
@end
@implementation AM27ArtistLogoView
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = [UIColor clearColor];
        self.userInteractionEnabled = NO;
        _imageView = [[UIImageView alloc] initWithFrame:CGRectZero];
        _imageView.contentMode = UIViewContentModeScaleAspectFit;
        _imageView.backgroundColor = [UIColor clearColor];
        _imageView.userInteractionEnabled = NO;
        [self addSubview:_imageView];
        _label = [[UILabel alloc] initWithFrame:CGRectZero];
        _label.backgroundColor = [UIColor clearColor];
        _label.numberOfLines = 1;
        _label.textAlignment = NSTextAlignmentLeft;
        _label.lineBreakMode = NSLineBreakByClipping;
        _label.adjustsFontSizeToFitWidth = YES;
        _label.minimumScaleFactor = 0.55;
        _label.textColor = [UIColor colorWithWhite:1.0 alpha:1.0];
        _label.font = [UIFont systemFontOfSize:40.0 weight:UIFontWeightBold];
        _label.userInteractionEnabled = NO;
        [self addSubview:_label];
    }
    return self;
}
@end

static NSMutableDictionary<NSString *, UIImage *> *gAM27ArtistLogoImages = nil;
static NSMutableSet<NSString *> *gAM27ArtistLogoNoLogo = nil;
static NSMutableSet<NSString *> *gAM27ArtistLogoLoading = nil;
static NSString *const kAM27ArtistLogoDir = @"AM27ArtistLogoCache2";

static NSString *AM27ArtistLogoCacheKey(NSString *name) {
    unsigned long long h = 1469598103934665603ULL;
    const char *u = name.UTF8String ?: "";
    while (*u) { h ^= (unsigned char)*u++; h *= 1099511628211ULL; }
    return [NSString stringWithFormat:@"%016llx", h];
}

static NSString *AM27ArtistLogoCachePath(NSString *name, BOOL noLogo) {
    NSString *dir = [NSTemporaryDirectory() stringByAppendingPathComponent:kAM27ArtistLogoDir];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    return [dir stringByAppendingPathComponent:[NSString stringWithFormat:@"%@.%@", AM27ArtistLogoCacheKey(name), noLogo ? @"none" : @"png"]];
}

static id AM27ArtistIvarObject(id obj, NSString *name) {
    if (!obj || !name.length) return nil;
    @try {
        Class cls = object_getClass(obj);
        int guard = 0;
        while (cls && guard++ < 20) {
            Ivar iv = class_getInstanceVariable(cls, name.UTF8String);
            if (iv) {
                const char *tp = ivar_getTypeEncoding(iv);
                if (tp && tp[0] == '@') return object_getIvar(obj, iv);
                return nil;
            }
            cls = class_getSuperclass(cls);
        }
    } @catch (NSException *e) { /* ignore */ }
    return nil;
}

static UIView *AM27ArtistFindHeaderContentView(UIViewController *vc) {
    if (!vc) return nil;
    @try {
        AM27WeakObject *cached = objc_getAssociatedObject(vc, &kAM27ArtistHostKey);
        if ([cached isKindOfClass:[AM27WeakObject class]] && [cached.obj isKindOfClass:[UIView class]]) {
            UIView *hw = (UIView *)cached.obj;
            if (hw.window != nil || hw.superview != nil) return hw;
        }
        NSMutableArray<UIViewController *> *q = [NSMutableArray arrayWithObject:vc];
        NSUInteger qi = 0;
        while (qi < q.count && qi < 40) {
            UIViewController *cur = q[qi++];
            for (UIViewController *c in cur.childViewControllers) [q addObject:c];
            Class cls = object_getClass(cur);
            int guard = 0;
            while (cls && guard++ < 20) {
                unsigned int n = 0;
                Ivar *ivs = class_copyIvarList(cls, &n);
                for (unsigned int i = 0; i < n; i++) {
                    const char *nm = ivar_getName(ivs[i]);
                    if (!nm) continue;
                    NSString *nms = [NSString stringWithUTF8String:nm] ?: @"";
                    if (![nms containsString:@"pageHeader"] && ![nms containsString:@"PageHeader"]) continue;
                    const char *tp = ivar_getTypeEncoding(ivs[i]);
                    if (!tp || tp[0] != '@') continue;
                    id val = nil;
                    @try { val = object_getIvar(cur, ivs[i]); } @catch (NSException *e) { val = nil; }
                    if (!val) continue;
                    NSString *vcn = NSStringFromClass([val class]) ?: @"";
                    if ([vcn containsString:@"PageHeaderContentView"]) {
                        free(ivs);
                        AM27WeakObject *box = [[AM27WeakObject alloc] init]; box.obj = (UIView *)val;
                        objc_setAssociatedObject(vc, &kAM27ArtistHostKey, box, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                        return (UIView *)val;
                    }
                    if ([vcn containsString:@"PageHeaderContentViewController"]) {
                        id cv = AM27ArtistIvarObject(val, @"pageHeaderContentView");
                        if ([cv isKindOfClass:[UIView class]]) {
                            free(ivs);
                            AM27WeakObject *box = [[AM27WeakObject alloc] init]; box.obj = (UIView *)cv;
                            objc_setAssociatedObject(vc, &kAM27ArtistHostKey, box, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                            return (UIView *)cv;
                        }
                    }
                }
                free(ivs);
                cls = class_getSuperclass(cls);
            }
        }
        NSMutableArray<UIView *> *vq = [NSMutableArray array];
        if (vc.isViewLoaded && vc.view) [vq addObject:vc.view];
        NSUInteger vi = 0, visited = 0;
        while (vi < vq.count && visited++ < 2200) {
            UIView *v = vq[vi++];
            NSString *vcn = NSStringFromClass([v class]) ?: @"";
            if ([vcn containsString:@"PageHeaderContentView"]) {
                AM27WeakObject *box = [[AM27WeakObject alloc] init]; box.obj = v;
                objc_setAssociatedObject(vc, &kAM27ArtistHostKey, box, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                return v;
            }
            for (UIView *sub in v.subviews) [vq addObject:sub];
        }
    } @catch (NSException *e) {
        AM27LogException(@"Artist.findHeaderView", e);
    }
    return nil;
}

static NSString *AM27ArtistFindArtistNameFromHeader(UIViewController *vc) {
    UIView *host = AM27ArtistFindHeaderContentView(vc);
    NSString *t = nil;
    @try {
        if (host && [host respondsToSelector:@selector(title)]) {
            id v = [host valueForKey:@"title"];
            if ([v isKindOfClass:[NSString class]]) t = AM27TrimmedText((NSString *)v);
        }
    } @catch (NSException *e) { t = nil; }
    if (t.length) return t;
    return AM27PageHeaderTitleFromVC(vc);
}

static NSData *AM27ArtistSyncHTTP(NSURL *url, NSTimeInterval timeout) {
    if (!url) return nil;
    __block NSData *out = nil;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:timeout];
    [req setValue:@"Mozilla/5.0 (iPad; CPU OS 16_4 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.4 Mobile/15E148 Safari/604.1" forHTTPHeaderField:@"User-Agent"];
    NSURLSessionDataTask *task = [[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        if ([resp isKindOfClass:[NSHTTPURLResponse class]] && ((NSHTTPURLResponse *)resp).statusCode >= 200 && ((NSHTTPURLResponse *)resp).statusCode < 400) out = data;
        dispatch_semaphore_signal(sem);
    }];
    [task resume];
    if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)((timeout + 2.0) * NSEC_PER_SEC))) != 0) {
        [task cancel];
        return nil;
    }
    return out;
}

static NSString *AM27ArtistFirstMatch(NSString *s, NSString *pattern, NSUInteger group) {
    if (!s.length || !pattern.length) return nil;
    NSError *err = nil;
    NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:pattern options:NSRegularExpressionCaseInsensitive error:&err];
    if (!re) return nil;
    NSTextCheckingResult *m = [re firstMatchInString:s options:0 range:NSMakeRange(0, s.length)];
    if (!m || m.numberOfRanges <= group) return nil;
    NSRange r = [m rangeAtIndex:group];
    if (r.location == NSNotFound) return nil;
    return [s substringWithRange:r];
}

/// Fetch public Apple Music artist page -> extract the artist-uploaded wordmark
/// (`artistLogo`) from the page's server JSON, then download the transparent PNG.
static UIImage *AM27ArtistFetchLogoBlocking(NSString *name) {
    if (!name.length) return nil;
    @try {
        NSString *q = [name stringByAddingPercentEncodingWithAllowedCharacters:[NSCharacterSet URLQueryAllowedCharacterSet]];
        NSString *searchURLStr = [NSString stringWithFormat:@"https://music.apple.com/cn/search?term=%@", q];
        NSData *searchData = AM27ArtistSyncHTTP([NSURL URLWithString:searchURLStr], 10.0);
        NSString *searchHTML = searchData ? [[NSString alloc] initWithData:searchData encoding:NSUTF8StringEncoding] : nil;
        if (!searchHTML.length) {
            searchHTML = searchData ? [[NSString alloc] initWithData:searchData encoding:NSISOLatin1StringEncoding] : nil;
        }
        if (!searchHTML.length) { AM27Log(@"artist logo fetch miss (search) name=%@", name); return nil; }
        // first artist result URL: https://music.apple.com/cn/artist/<slug>/<id>
        NSString *artistURL = AM27ArtistFirstMatch(searchHTML, @"https://music\\.apple\\.com/[a-z]{2}/artist/[^\"<>\\s]+/[0-9]{3,}", 0);
        if (!artistURL.length) { AM27Log(@"artist logo fetch miss (artist url) name=%@", name); return nil; }
        NSData *pageData = AM27ArtistSyncHTTP([NSURL URLWithString:artistURL], 10.0);
        NSString *pageHTML = pageData ? [[NSString alloc] initWithData:pageData encoding:NSUTF8StringEncoding] : nil;
        if (!pageHTML.length) { AM27Log(@"artist logo fetch miss (page) name=%@", name); return nil; }
        // Strictly require artistLogo as an object (not `"artistLogo":null`, which is followed
        // by circleArtwork portrait URL and must NOT be mistaken for a wordmark).
        NSRange lr = [pageHTML rangeOfString:@"\"artistLogo\"\\s*:\\s*\\{" options:NSRegularExpressionSearch];
        if (lr.location == NSNotFound || lr.location > pageHTML.length) {
            AM27Log(@"artist logo fetch none (artist has no logo) name=%@", name);
            return nil;
        }
        NSUInteger start = lr.location;
        NSUInteger len = MIN((NSUInteger)1200, pageHTML.length - start);
        NSString *frag = [pageHTML substringWithRange:NSMakeRange(start, len)];
        NSString *tpl = AM27ArtistFirstMatch(frag, @"\"url\"\\s*:\\s*\"([^\"]+)\"", 1);
        if (!tpl.length) { AM27Log(@"artist logo fetch miss (url field) name=%@", name); return nil; }
        tpl = [tpl stringByReplacingOccurrencesOfString:@"\\/" withString:@"/"];
        NSString *w = AM27ArtistFirstMatch(frag, @"\"width\"\\s*:\\s*([0-9]+)", 1);
        NSString *h = AM27ArtistFirstMatch(frag, @"\"height\"\\s*:\\s*([0-9]+)", 1);
        NSString *crop = AM27ArtistFirstMatch(frag, @"\"cropStyle\"\\s*:\\s*\"([^\"]+)\"", 1) ?: @"bb";
        CGFloat iw = w.length ? [w doubleValue] : 3000.0;
        CGFloat ih = h.length ? [h doubleValue] : 1200.0;
        CGFloat reqW = 1200.0;
        CGFloat reqH = (iw > 1.0) ? MAX(1.0, round(reqW * ih / iw)) : 480.0;
        NSString *imgURLStr = tpl;
        if ([imgURLStr rangeOfString:@"{w}"].location != NSNotFound) {
            imgURLStr = [imgURLStr stringByReplacingOccurrencesOfString:@"{w}" withString:[NSString stringWithFormat:@"%d", (int)reqW]];
            imgURLStr = [imgURLStr stringByReplacingOccurrencesOfString:@"{h}" withString:[NSString stringWithFormat:@"%d", (int)reqH]];
            imgURLStr = [imgURLStr stringByReplacingOccurrencesOfString:@"{c}" withString:crop];
            imgURLStr = [imgURLStr stringByReplacingOccurrencesOfString:@"{f}" withString:@"png"];
        }
        NSData *imgData = AM27ArtistSyncHTTP([NSURL URLWithString:imgURLStr], 12.0);
        UIImage *img = imgData ? [UIImage imageWithData:imgData] : nil;
        if (img && img.CGImage) {
            AM27Log(@"artist logo fetch ok name=%@ size=%@ url=%@", name, NSStringFromCGSize(img.size), artistURL);
            return img;
        }
        AM27Log(@"artist logo fetch miss (image) name=%@", name);
    } @catch (NSException *e) {
        AM27LogException(@"Artist.fetchLogo", e);
    }
    return nil;
}

static void AM27ArtistEnsureLogoLoaded(NSString *name) {
    if (!name.length) return;
    if (!gAM27ArtistLogoImages) gAM27ArtistLogoImages = [NSMutableDictionary dictionary];
    if (!gAM27ArtistLogoNoLogo) gAM27ArtistLogoNoLogo = [NSMutableSet set];
    if (!gAM27ArtistLogoLoading) gAM27ArtistLogoLoading = [NSMutableSet set];
    if (gAM27ArtistLogoImages[name] || [gAM27ArtistLogoNoLogo containsObject:name] || [gAM27ArtistLogoLoading containsObject:name]) return;
    // Disk cache first.
    NSString *path = AM27ArtistLogoCachePath(name, NO);
    UIImage *diskImg = [UIImage imageWithContentsOfFile:path];
    if (diskImg && diskImg.CGImage) {
        gAM27ArtistLogoImages[name] = diskImg;
        return;
    }
    NSString *nonePath = AM27ArtistLogoCachePath(name, YES);
    if ([[NSFileManager defaultManager] fileExistsAtPath:nonePath]) {
        [gAM27ArtistLogoNoLogo addObject:name];
        return;
    }
    [gAM27ArtistLogoLoading addObject:name];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        UIImage *img = AM27ArtistFetchLogoBlocking(name);
        NSString *key = AM27ArtistLogoCacheKey(name);
        NSString *dir = [NSTemporaryDirectory() stringByAppendingPathComponent:kAM27ArtistLogoDir];
        [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
        NSString *outPath = [dir stringByAppendingPathComponent:[key stringByAppendingString:@".png"]];
        NSString *noneOut = [dir stringByAppendingPathComponent:[key stringByAppendingString:@".none"]];
        BOOL saved = NO;
        if (img) {
            NSData *png = UIImagePNGRepresentation(img);
            if (png.length) saved = [png writeToFile:outPath atomically:YES];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            [gAM27ArtistLogoLoading removeObject:name];
            if (img && saved) {
                gAM27ArtistLogoImages[name] = img;
            } else {
                [gAM27ArtistLogoNoLogo addObject:name];
                if (!img) [[NSData data] writeToFile:noneOut atomically:YES];
            }
        });
    });
}

static void AM27ArtistRestoreTitleOnHost(UIView *host, UIViewController *vc) {
    NSString *orig = objc_getAssociatedObject(vc, &kAM27ArtistLogoOrigTitleKey);
    if (host && orig && [host respondsToSelector:@selector(setTitle:)]) {
        @try {
            id cur = [host valueForKey:@"title"];
            if (![cur isKindOfClass:[NSString class]] || ![(NSString *)cur isEqualToString:orig]) {
                [host setValue:orig forKey:@"title"];
            }
        } @catch (NSException *e) { /* ignore */ }
    }
    objc_setAssociatedObject(vc, &kAM27ArtistLogoOrigTitleKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(vc, &kAM27ArtistLogoTitleStoredKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static CGFloat AM27ArtistHeaderLeadingInset(UIView *host, UIViewController *vc) {
    NSNumber *cachedInset = objc_getAssociatedObject(vc, &kAM27ArtistInsetKey);
    if (cachedInset) return cachedInset.doubleValue;
    CGFloat inset = 0.0;
    @try {
        if (host && vc.view) {
            // Prefer the actual x of the native "Latest Release" section heading.
            NSMutableArray<UIView *> *q = [NSMutableArray array];
            [q addObject:vc.view];
            NSUInteger i = 0, n = 0;
            while (i < q.count && n++ < 2400) {
                UIView *v = q[i++];
                if ([v isKindOfClass:[UILabel class]]) {
                    UILabel *lb = (UILabel *)v;
                    NSString *t = AM27TrimmedText(lb.text);
                    if (t.length && ([t isEqualToString:@"Latest Release"] || [t isEqualToString:@"最新发行"])) {
                        CGPoint pt = [(v.superview ?: v) convertPoint:CGPointZero toView:host];
                        if (pt.x >= 12.0 && pt.x < 160.0) { inset = pt.x; break; }
                    }
                }
                for (UIView *c in v.subviews) [q addObject:c];
            }
        }
    } @catch (NSException *e) { /* ignore */ }
    if (inset <= 0.0) {
        CGFloat lm = host.layoutMargins.left;
        inset = (lm >= 24.0 && lm <= 80.0) ? lm : 44.0;
    }
    CGFloat rounded = round(inset);
    objc_setAssociatedObject(vc, &kAM27ArtistInsetKey, @(rounded), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return rounded;
}

static void AM27ArtistOnPageApply(UIViewController *vc) {
    if (!vc || !vc.isViewLoaded) return;
    @try {
        if (![AM27PinTypeForVC(vc) isEqualToString:@"artist"]) {
            AM27ArtistTeardown(vc);
            return;
        }
        UIView *host = AM27ArtistFindHeaderContentView(vc);
        if (!host) {
            AM27Log(@"artist logo miss: PageHeaderContentView not found on %@", NSStringFromClass([vc class]));
            return;
        }
        AM27ArtistLogoView *logo = objc_getAssociatedObject(vc, &kAM27ArtistLogoViewKey);
        if (!logo) {
            logo = [[AM27ArtistLogoView alloc] initWithFrame:CGRectZero];
            logo.tag = 2740;
            logo.hidden = YES;
            objc_setAssociatedObject(vc, &kAM27ArtistLogoViewKey, logo, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        if (logo.superview && logo.superview != host) {
            UIView *oldHost = logo.superview;
            AM27ArtistRestoreTitleOnHost(oldHost, vc);
            [logo removeFromSuperview];
            objc_setAssociatedObject(vc, &kAM27ArtistLogoHasFrameKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            logo.hidden = YES;
        }
        NSString *origTitle = objc_getAssociatedObject(vc, &kAM27ArtistLogoOrigTitleKey);
        if (!origTitle) {
            NSString *curTitle = nil;
            @try {
                if ([host respondsToSelector:@selector(title)]) {
                    id v = [host valueForKey:@"title"];
                    if ([v isKindOfClass:[NSString class]]) curTitle = (NSString *)v;
                }
            } @catch (NSException *e) { curTitle = nil; }
            origTitle = curTitle ?: @"";
            objc_setAssociatedObject(vc, &kAM27ArtistLogoOrigTitleKey, origTitle, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            objc_setAssociatedObject(vc, &kAM27ArtistLogoTitleStoredKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        NSString *name = AM27TrimmedText(origTitle);
        if (!name.length || [name isEqualToString:@"音乐"] || [name isEqualToString:@"Music"]) {
            name = AM27ArtistFindArtistNameFromHeader(vc);
        }
        if (!name.length || [name isEqualToString:@"音乐"] || [name isEqualToString:@"Music"]) {
            AM27Log(@"artist logo miss: empty artist name on %@", NSStringFromClass([vc class]));
            return;
        }
        static NSString *const kBlank = @"\u00A0";
        NSString *cur = nil;
        @try {
            id v = [host valueForKey:@"title"];
            if ([v isKindOfClass:[NSString class]]) cur = (NSString *)v;
        } @catch (NSException *e) { cur = nil; }
        if (![cur isEqualToString:kBlank]) {
            @try { [host setValue:kBlank forKey:@"title"]; } @catch (NSException *e) { /* ignore */ }
        }
        if (logo.superview != host) [host addSubview:logo];
        [host bringSubviewToFront:logo];
        AM27ArtistEnsureLogoLoaded(name);
        UIImage *realLogo = gAM27ArtistLogoImages[name];
        CGFloat hostW = host.bounds.size.width;
        CGFloat hostH = host.bounds.size.height;
        // v0.9.5: never lay the logo out against a 0x0 / not-yet-attached header. The old code
        // first placed it at y=0 on viewDidLoad (host 0x0), then re-laid it at y=-32 once the
        // real header arrived — that was the visible entry "jump". Keep it hidden until the
        // host has a real, in-window geometry, then set the final frame in one non-animated step.
        if (host.window == nil || hostW < 80.0 || hostH < 24.0) {
            if (!objc_getAssociatedObject(vc, &kAM27ArtistLogoHasFrameKey)) logo.hidden = YES;
            return;
        }
        CGFloat inset = AM27ArtistHeaderLeadingInset(host, vc);
        CGFloat availW = MAX(80.0, hostW - inset - 96.0);
        __block NSString *state = nil;
        __block BOOL hasFrame = NO;
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        [UIView performWithoutAnimation:^{
        if (realLogo && realLogo.CGImage) {
            logo.label.hidden = YES;
            logo.imageView.hidden = NO;
            if (logo.imageView.image != realLogo) logo.imageView.image = realLogo;
            CGFloat ratio = realLogo.size.width / MAX(1.0, realLogo.size.height);
            CGFloat h = MAX(60.0, MIN(112.0, hostH * 1.45));
            CGFloat w = h * ratio;
            if (w > availW) { w = availW; h = w / MAX(0.01, ratio); }
            if (host.clipsToBounds) { h = MIN(h, hostH); w = h * ratio; }
            CGFloat x = inset;
            CGFloat y = hostH - h; // bottom aligned to header / above Latest Release
            if (host.clipsToBounds && y + h > hostH) y = hostH - h;
            logo.frame = CGRectMake(floor(x), floor(y), ceil(w), ceil(h));
            logo.imageView.frame = logo.bounds;
            logo.label.frame = CGRectZero;
            hasFrame = YES;
            state = @"apple-artist-logo";
        } else {
            BOOL loading = gAM27ArtistLogoLoading && [gAM27ArtistLogoLoading containsObject:name];
            BOOL noLogo = gAM27ArtistLogoNoLogo && [gAM27ArtistLogoNoLogo containsObject:name];
            if (loading || !noLogo) {
                // Never flash the plain bold name before the real artist logo arrives.
                logo.imageView.hidden = YES;
                logo.label.hidden = YES;
                logo.frame = CGRectZero;
                logo.label.frame = CGRectZero;
                logo.imageView.frame = CGRectZero;
                state = loading ? @"loading-logo" : @"pending-logo";
            } else {
                // Artist has no uploaded Apple Music artist logo: native bold text fallback.
                logo.imageView.hidden = YES;
                logo.label.hidden = NO;
                if (![logo.label.text isEqualToString:name]) logo.label.text = name;
                UIFont *font = [UIFont systemFontOfSize:40.0 weight:UIFontWeightBold];
                if (logo.label.font != font) logo.label.font = font;
                CGSize fit = [name sizeWithAttributes:@{NSFontAttributeName: font}];
                CGFloat lw = MIN(ceil(fit.width) + 8.0, availW);
                CGFloat lh = MIN(ceil(font.lineHeight) + 4.0, MIN(hostH, 112.0));
                CGFloat ly = floor((hostH - lh) * 0.5);
                logo.frame = CGRectMake(floor(inset), floor(ly), ceil(lw), ceil(lh));
                logo.label.frame = logo.bounds;
                logo.imageView.frame = CGRectZero;
                hasFrame = YES;
                state = @"native-text-no-logo";
            }
        }
        logo.hidden = !hasFrame;
        }];
        [CATransaction commit];
        objc_setAssociatedObject(vc, &kAM27ArtistLogoHasFrameKey, @(hasFrame), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        NSString *sig = [NSString stringWithFormat:@"%@|%@|%@|%@", name, state, NSStringFromCGRect(logo.frame), NSStringFromCGRect(host.bounds)];
        if (![sig isEqualToString:objc_getAssociatedObject(vc, &kAM27ArtistLogoSigKey)]) {
            objc_setAssociatedObject(vc, &kAM27ArtistLogoSigKey, sig, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            AM27Log(@"artist logo applied on %@ host=%@ name=%@ source=%@ frame=%@ hostBounds=%@ inset=%.1f",
                    NSStringFromClass([vc class]), NSStringFromClass([host class]), name, state,
                    NSStringFromCGRect(logo.frame), NSStringFromCGRect(host.bounds), inset);
        }
    } @catch (NSException *e) {
        AM27LogException(@"Artist.pageApply", e);
    }
}

static void AM27ArtistTeardown(UIViewController *vc) {
    if (!vc) return;
    @try {
        UIView *logo = objc_getAssociatedObject(vc, &kAM27ArtistLogoViewKey);
        UIView *host = logo.superview;
        if (logo && host) {
            AM27ArtistRestoreTitleOnHost(host, vc);
            [logo removeFromSuperview];
            AM27Log(@"artist logo removed on %@", NSStringFromClass([vc class]));
        } else {
            objc_setAssociatedObject(vc, &kAM27ArtistLogoOrigTitleKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            objc_setAssociatedObject(vc, &kAM27ArtistLogoTitleStoredKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        objc_setAssociatedObject(vc, &kAM27ArtistLogoSigKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(vc, &kAM27ArtistLogoHasFrameKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    } @catch (NSException *e) { /* ignore */ }
}

/// Walk up the superview chain to find if `v` lives inside a cover page's root view.
static UIViewController *AM27CoverVCForView(UIView *v) {
    UIView *cur = v;
    int depth = 0;
    while (cur && depth++ < 48) {
        id owner = objc_getAssociatedObject(cur, &kAM27PageOwnerKey);
        if ([owner isKindOfClass:[AM27PageOwner class]]) {
            UIViewController *vc = ((AM27PageOwner *)owner).vc;
            if (vc) return vc;
        }
        cur = cur.superview;
    }
    return nil;
}

static UIViewController *AM27CoverPageContainingVC(UIViewController *vc) {
    if (!vc) return nil;
    UIViewController *cur = vc;
    int depth = 0;
    while (cur && depth++ < 16) {
        if (AM27IsCoverPageVC(cur) && objc_getAssociatedObject(cur, &kAM27PageStateKey)) return cur;
        cur = cur.parentViewController;
    }
    if (vc.isViewLoaded && vc.view) {
        UIViewController *owner = AM27CoverVCForView(vc.view.superview ?: vc.view);
        if (owner && AM27IsCoverPageVC(owner) && objc_getAssociatedObject(owner, &kAM27PageStateKey)) return owner;
    }
    return nil;
}

/// Synchronous cheap clear when a cell/header/footer enters the window inside an active cover
/// page. Only background properties of that single container subtree are touched; no layout,
/// no superview mutation, no global setter hooks.
static void AM27HandleContainerBecameVisible(UIView *v) {
    if (!v || gAM27ActiveCoverPages <= 0 || ![NSThread isMainThread]) return;
    @try {
        UIViewController *vc = AM27CoverVCForView(v);
        if (!vc) return;
        AM27Settings *s = AM27Settings.shared;
        if (!(s.enabled && !s.safeMode && s.coverBackground)) return;
        AM27PageState *st = objc_getAssociatedObject(vc, &kAM27PageStateKey);
        if (!st || !st.baseColor) return;
        AM27ClearContainerShell(v);
        AM27ClearCellSubtree(v);
        AM27ScheduleMaintenance(vc, 0.02, NO, NO);
        AM27ScheduleFullMaintenance(vc, 0.06, NO);
    } @catch (NSException *e) {
        AM27LogException(@"ContainerBecameVisible", e);
    }
}

/// Coalesced refresh: at most one pending AM27PageApply per page per main-queue turn.
/// Used by scroll / lazy-view events so newly created or re-styled cells get re-cleared.
static void AM27SchedulePageRefresh(UIViewController *vc) {
    if (!vc) return;
    if (![NSThread isMainThread]) {
        __weak UIViewController *wvc = vc;
        dispatch_async(dispatch_get_main_queue(), ^{
            UIViewController *v = wvc;
            if (v) AM27SchedulePageRefresh(v);
        });
        return;
    }
    AM27PageState *st = objc_getAssociatedObject(vc, &kAM27PageStateKey);
    if (!st || st.refreshScheduled) return;
    st.refreshScheduled = YES;
    __weak UIViewController *wvc = vc;
    dispatch_async(dispatch_get_main_queue(), ^{
        UIViewController *v = wvc;
        if (!v) return;
        AM27PageState *s2 = objc_getAssociatedObject(v, &kAM27PageStateKey);
        if (s2) s2.refreshScheduled = NO;
        AM27PageApply(v, NO);
    });
}

static BOOL AM27IsCoverPageVC(UIViewController *vc) {
    if (!vc) return NO;
    NSString *cn = NSStringFromClass([vc class]);
    if (!cn) return NO;
    // v0.9.2: page cover colour is only for album / playlist detail and artist pages.
    // Listen Now, Browse, Search, Library etc. keep the native system background.
    if ([cn isEqualToString:@"MusicApplication.JSDrivenViewController"]) {
        return AM27ArtistPageSticky(vc);
    }
    if ([cn hasPrefix:@"_TtGC16MusicApplication29ContainerDetailViewController"]) return YES;
    if ([cn isEqualToString:@"MusicApplication.AlbumDetailViewController"]) return YES;
    if ([cn isEqualToString:@"MusicApplication.PlaylistDetailViewController"]) return YES;
    return NO;
}

/// True only for the page actually on top of its navigation stack (and not covered by a
/// presented player/modal). Underlying cover pages stay untouched in the background instead
/// of fighting for maintenance during scroll / resize / return transitions.
static BOOL AM27PageIsTopVisible(UIViewController *vc) {
    if (!vc || !vc.isViewLoaded) return NO;
    UIView *root = vc.view;
    if (!root || !root.window || root.hidden || root.alpha < 0.01) return NO;
    UINavigationController *nav = vc.navigationController;
    UIViewController *top = nav.topViewController;
    if (top && top != vc) {
        if (!(top.isViewLoaded && [root isDescendantOfView:top.view])) return NO;
    }
    UIViewController *pres = vc.presentedViewController;
    if (pres && pres.isViewLoaded && pres.view.window) return NO;
    return YES;
}

/// Find the visible top navigation bar that belongs to `vc`'s window/column.
static UINavigationBar *AM27FindArtistNavBar(UIViewController *vc) {
    if (!vc || !vc.isViewLoaded) return nil;
    UINavigationController *nav = vc.navigationController;
    if (nav.navigationBar && nav.navigationBar.window) return nav.navigationBar;
    UIWindow *win = vc.view.window;
    if (!win) return nil;
    CGRect vr = [vc.view convertRect:vc.view.bounds toView:win];
    NSMutableArray<UIView *> *q = [NSMutableArray arrayWithObject:win];
    NSUInteger qi = 0, scanned = 0;
    UINavigationBar *best = nil;
    CGFloat bestScore = 0.0;
    while (qi < q.count && scanned++ < 3200) {
        UIView *v = q[qi++];
        if (v != win && (v.hidden || v.alpha < 0.05)) continue;
        if ([v isKindOfClass:[UINavigationBar class]] && v.window) {
            CGRect r = [v convertRect:v.bounds toView:win];
            CGFloat overlapX = MIN(CGRectGetMaxX(r), CGRectGetMaxX(vr)) - MAX(CGRectGetMinX(r), CGRectGetMinX(vr));
            CGFloat minW = MIN(CGRectGetWidth(r), CGRectGetWidth(vr));
            if (CGRectIntersectsRect(r, win.bounds) && r.size.height > 8.0 && r.size.height < 220.0 &&
                minW > 0.0 && overlapX > minW * 0.5) {
                NSString *bcn = NSStringFromClass([v class]) ?: @"";
                CGFloat score = overlapX * r.size.height * ([bcn containsString:@"MusicApplication.NavigationBar"] ? 2.0 : 1.0);
                if (score > bestScore) { bestScore = score; best = (UINavigationBar *)v; }
            }
        }
        for (UIView *sub in v.subviews) [q addObject:sub];
    }
    return best;
}

/// A real hero cover scrolls with the page inside a scroll view. Full-page/static
/// "background artwork" views (or backdrop layers) must not be mistaken for the cover,
/// otherwise the geometry test never crosses the nav bar and the mask never restores.
static BOOL AM27HeroCandidateInScroll(UIView *v) {
    UIView *p = v.superview;
    int d = 0;
    BOOL inScroll = NO;
    while (p && d++ < 24) {
        NSString *pcn = NSStringFromClass([p class]) ?: @"";
        if ([pcn containsString:@"Backdrop"] || [pcn containsString:@"Background"]) {
            // Album / playlist headers wrap the artwork in a header container whose class may
            // contain "Background"; the header content itself is a real scrollable hero.
            if (![pcn containsString:@"PageHeaderContent"] && ![pcn containsString:@"Promotional"]) return NO;
        }
        if ([p isKindOfClass:[UIScrollView class]]) inScroll = YES;
        p = p.superview;
    }
    return inScroll;
}

/// True when the view and every ancestor are not hidden / transparent. A cached hero can
/// survive a sidebar rebuild as a hidden old header view; that must not shadow the new hero.
static BOOL AM27HeroViewIsDisplayable(UIView *v) {
    if (!v || v.hidden || v.alpha < 0.05) return NO;
    UIView *p = v.superview;
    int d = 0;
    while (p && d++ < 24) {
        if (p.hidden || p.alpha < 0.05) return NO;
        p = p.superview;
    }
    return YES;
}

/// Find (and weakly cache) the artist page's hero cover view: the largest artwork/image
/// view in the top header area, ignoring cells, nav bar, mini player and our own AM27 views.
static UIView *AM27ArtistHeroView(UIViewController *vc) {
    if (!vc || !vc.isViewLoaded || !vc.view) return nil;
    @try {
        UIView *rootBoundsView = vc.view;
        // v0.9.33: the artist hero is a full-width 16:9 image. With the sidebar hidden the
        // page expands (e.g. 1068 -> 1389pt) and the hero backing height becomes ~80% of
        // the window height, which the old 0.74 cap rejected (coverVisible stayed 0).
        // Allow up to 0.92 for the artist hero; a full-window static backdrop still exceeds it.
        NSString *ptPre = AM27PinTypeForVC(vc);
        CGFloat maxHeroFrac = [ptPre isEqualToString:@"artist"] ? 0.92 : 0.74;
        CGFloat maxHeroH = rootBoundsView.bounds.size.height * maxHeroFrac;
        AM27WeakObject *box = objc_getAssociatedObject(vc, &kAM27ArtistHeroViewKey);
        if ([box isKindOfClass:[AM27WeakObject class]] && [box.obj isKindOfClass:[UIView class]]) {
            UIView *cached = (UIView *)box.obj;
            NSString *ptCache = ptPre;
            CGFloat cacheFrac = [ptCache isEqualToString:@"artist"] ? 0.24 : 0.11;
            CGFloat minW = vc.view.bounds.size.width * cacheFrac;
            if ((cached.window || cached.superview) && cached.bounds.size.width >= minW &&
                cached.bounds.size.height >= 60.0 && cached.bounds.size.height <= maxHeroH &&
                AM27HeroViewIsDisplayable(cached) &&
                AM27HeroCandidateInScroll(cached)) return cached;
        }
        NSNumber *missAt = objc_getAssociatedObject(vc, &kAM27ArtistHeroMissKey);
        if ([missAt isKindOfClass:[NSNumber class]] &&
            (CACurrentMediaTime() - missAt.doubleValue) < 0.18) return nil;
        UIView *root = vc.view;
        UIView *best = nil;
        CGFloat bestScore = 0.0;
        NSMutableArray<UIView *> *q = [NSMutableArray arrayWithObject:root];
        AM27AppendChildVCViews(vc, root, q);
        NSUInteger qi = 0, scanned = 0;
        while (qi < q.count && scanned++ < 4500) {
            UIView *v = q[qi++];
            if (v != root && (v.hidden || v.alpha < 0.05)) continue;
            for (UIView *sub in v.subviews) [q addObject:sub];
            if (v == root) continue;
            NSString *cn = NSStringFromClass([v class]) ?: @"";
            if ([cn containsString:@"NavigationBar"] || [cn containsString:@"MiniPlayer"] ||
                [cn containsString:@"PaletteContainer"] || [cn containsString:@"PageHeaderContent"] ||
                [cn containsString:@"Backdrop"] || [cn containsString:@"Background"] ||
                [cn containsString:@"AM27"]) continue;
            BOOL isImg = [v isKindOfClass:[UIImageView class]] && ((UIImageView *)v).image != nil;
            BOOL isArt = [cn containsString:@"Artwork"] && [cn containsString:@"View"];
            if (!isImg && !isArt) continue;
            if (v.window == nil) continue;
            UIView *anc = v.superview;
            BOOL inCell = NO, isOurs = NO;
            for (int i = 0; i < 8 && anc; i++) {
                NSString *acn = NSStringFromClass([anc class]) ?: @"";
                if ([acn containsString:@"AM27"]) { isOurs = YES; break; }
                if ([anc isKindOfClass:[UICollectionViewCell class]] || [anc isKindOfClass:[UITableViewCell class]]) {
                    inCell = YES; break;
                }
                anc = anc.superview;
            }
            if (inCell || isOurs) continue;
            if (!AM27HeroCandidateInScroll(v)) continue;
            CGRect r = [v convertRect:v.bounds toView:root];
            NSString *pt = AM27PinTypeForVC(vc);
            CGFloat scanFrac = [pt isEqualToString:@"artist"] ? 0.30 : 0.15;
            if (r.size.width < MAX(84.0, root.bounds.size.width * scanFrac) || r.size.height < 60.0) continue;
            if (r.size.height > root.bounds.size.height * maxHeroFrac) continue;
            if (r.origin.y > root.bounds.size.height * 0.75) continue;
            CGFloat bias = 1.35 - MIN(1.0, MAX(0.0, r.origin.y / MAX(1.0, root.bounds.size.height)));
            CGFloat score = r.size.width * r.size.height * bias;
            if (score > bestScore) { bestScore = score; best = v; }
        }
        if (best) {
            AM27WeakObject *b = [[AM27WeakObject alloc] init];
            b.obj = best;
            objc_setAssociatedObject(vc, &kAM27ArtistHeroViewKey, b, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            objc_setAssociatedObject(vc, &kAM27ArtistHeroMissKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            AM27Log(@"hero view picked on %@: %@ size=%@ rootW=%.1f",
                    NSStringFromClass([vc class]), NSStringFromClass([best class]),
                    NSStringFromCGSize(best.bounds.size), root.bounds.size.width);
            return best;
        }
        objc_setAssociatedObject(vc, &kAM27ArtistHeroMissKey, @(CACurrentMediaTime()), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    } @catch (NSException *e) {
        AM27LogException(@"ArtistHeroView", e);
    }
    return nil;
}

/// The hero view's frame can extend beyond the scroll viewport (image/parallax layers often
/// keep a large backing frame while clipped by their ancestor). Intersect the hero rect with
/// every clipping ancestor (scroll views and clipsToBounds/masksToBounds views) in window
/// coordinates, so "cover visible" means pixels actually on screen under the bar.
static CGRect AM27ArtistHeroVisibleFrameInWindow(UIView *hero) {
    if (!hero || !hero.window || hero.hidden || hero.alpha < 0.05) return CGRectNull;
    CGRect r = [hero convertRect:hero.bounds toView:hero.window];
    if (CGRectIsNull(r) || CGRectIsEmpty(r)) return CGRectNull;
    UIView *p = hero.superview;
    int d = 0;
    while (p && d++ < 28) {
        if (p.hidden || p.alpha < 0.05) return CGRectNull;
        if ([p isKindOfClass:[UIScrollView class]] || p.clipsToBounds || p.layer.masksToBounds) {
            CGRect pr = [p convertRect:p.bounds toView:hero.window];
            r = CGRectIntersection(r, pr);
            if (CGRectIsNull(r) || CGRectIsEmpty(r)) return CGRectNull;
        }
        if ([p isKindOfClass:[UIWindow class]]) break;
        p = p.superview;
    }
    return r;
}

/// YES only when the hero cover is actually visible underneath the navigation bar.
/// Scrolled below the cover (bio / shelves / albums), geometry no longer overlaps the bar
/// and the native frosted mask is restored for readability.
static BOOL AM27ArtistCoverUnderNav(UIViewController *vc) {
    if (!vc || !vc.isViewLoaded || !vc.view.window) return NO;
    @try {
        UINavigationBar *bar = (gAM27ArtistNavBar && gAM27ArtistNavBar.window) ? gAM27ArtistNavBar
                                                                               : AM27FindArtistNavBar(vc);
        UIView *hero = AM27ArtistHeroView(vc);
        if (hero && bar && hero.window && bar.window) {
            CGRect hf = [hero convertRect:hero.bounds toView:hero.window];
            CGRect hr = AM27ArtistHeroVisibleFrameInWindow(hero);
            CGRect br = [bar convertRect:bar.bounds toView:bar.window];
            if (CGRectGetHeight(br) > 8.0 && !CGRectIsNull(hf) && CGRectGetWidth(hf) > 1.0) {
                if (CGRectIsNull(hr) || CGRectIsEmpty(hr)) return NO;
                CGFloat barW = CGRectGetWidth(br);
                CGFloat barH = CGRectGetHeight(br);
                CGFloat fullW = CGRectGetWidth(hf);
                CGFloat visW = CGRectGetWidth(hr);
                CGFloat xOverlap = MIN(CGRectGetMaxX(hr), CGRectGetMaxX(br)) - MAX(CGRectGetMinX(hr), CGRectGetMinX(br));
                CGFloat yOverlap = MIN(CGRectGetMaxY(hr), CGRectGetMaxY(br)) - MAX(CGRectGetMinY(hr), CGRectGetMinY(br));
                // v0.9.34: geometric hysteresis. While the mask is already removed, require the
                // hero to be clearly gone before restoring, and when restored require it to be
                // clearly present again. Small scroll jitter around the threshold no longer
                // flaps the frosted mask on/off.
                BOOL stickyVisible = gAM27ArtistNavCoverVisible;
                CGFloat coverFrac = stickyVisible ? 0.45 : 0.55;
                // Width is measured against the hero itself (album / playlist covers are a
                // centred or inset square, much narrower than the iPad bar) while full-bleed
                // artist heroes still need to cover most of the bar.
                CGFloat needW = MIN(fullW, barW) * coverFrac;
                BOOL xCovered = visW >= needW && xOverlap > MIN(visW, fullW) * coverFrac;
                BOOL visible = xCovered && yOverlap > barH * (stickyVisible ? 0.06 : 0.22);
                if (visible) return YES;
                // Cover is on screen right at the top of the page (just below the bar):
                // remove the mask as soon as the cover is present, album/playlist included.
                // v0.9.31: album cover, artist hero and playlist cover all share one rule:
                // as soon as the cover is visible in the top header zone the mask is removed.
                CGFloat topSlack = stickyVisible ? 320.0 : 260.0;
                if (xCovered && hr.origin.y >= br.origin.y - 20.0 &&
                    hr.origin.y <= CGRectGetMaxY(br) + topSlack &&
                    CGRectGetMaxY(hr) > CGRectGetMaxY(br) + 20.0) {
                    return YES;
                }
                return NO;
            }
        }
        // No detectable hero cover on screen yet (still loading / header-only page):
        // keep the native frosted mask rather than guessing from scroll offset.
        return NO;
    } @catch (NSException *e) { /* ignore */ }
    return NO;
}

/// Collect all view controllers reachable from the window's root (including split-view
/// children and presented controllers) so nav self-healing never depends on a single column.
static void AM27CollectAllVCs(UIViewController *vc, NSMutableArray<UIViewController *> *out, NSInteger depth) {
    if (!vc || depth > 18) return;
    [out addObject:vc];
    for (UIViewController *c in vc.childViewControllers) AM27CollectAllVCs(c, out, depth + 1);
    if (vc.presentedViewController && !vc.presentedViewController.isBeingDismissed) {
        AM27CollectAllVCs(vc.presentedViewController, out, depth + 1);
    }
}

/// Find the top visible album / artist / playlist page that belongs to `bar`.
static UIViewController *AM27VisibleCoverOwnerForBar(UINavigationBar *bar) {
    if (!bar || !bar.window) return nil;
    UIViewController *root = bar.window.rootViewController;
    if (!root) return nil;
    NSMutableArray<UIViewController *> *all = [NSMutableArray array];
    AM27CollectAllVCs(root, all, 0);
    UIViewController *best = nil;
    for (UIViewController *vc in all) {
        if (!AM27IsCoverPageVC(vc) || !vc.isViewLoaded || !vc.view) continue;
        if (vc.view.window != bar.window) continue;
        if (vc.isBeingDismissed || vc.isMovingFromParentViewController) continue;
        if (!AM27PageIsTopVisible(vc)) continue;
        if (vc.view.hidden || vc.view.alpha < 0.05) continue;
        NSString *pt = AM27PinTypeForVC(vc);
        if (!pt.length) continue;
        UINavigationController *nav = vc.navigationController;
        if (nav) {
            if (nav.navigationBar != bar) continue;
            if (nav.topViewController && nav.topViewController != vc) continue;
        } else if (AM27FindArtistNavBar(vc) != bar) {
            continue;
        }
        // A modal player on top of this page means the page is not interactively visible.
        UIViewController *pres = vc.presentedViewController;
        if (pres && pres.isViewLoaded && pres.view.window && !pres.isBeingDismissed) continue;
        best = vc;
    }
    return best;
}

static BOOL gAM27AdoptingCoverNav = NO;
static void AM27TryAdoptCoverNavOwner(UINavigationBar *bar) {
    if (!bar || !bar.window || gAM27AdoptingCoverNav) return;
    gAM27AdoptingCoverNav = YES;
    @try {
        UIViewController *oldOwner = gAM27ArtistNavOwner;
        UINavigationBar *oldBar = gAM27ArtistNavBar;
        if (oldOwner && oldBar == bar && oldOwner.isViewLoaded &&
            oldOwner.view.window == bar.window && AM27PageIsTopVisible(oldOwner)) return;
        UIViewController *vc = nil;
        // v0.9.34: sidebar collapse/expand rebuilds the detail column's navigation bar. If the
        // bar being laid out is now the cover page's own current bar, keep that same owner and
        // carry its mask state across immediately instead of flashing an unowned opaque bar.
        if (oldOwner && oldBar != bar && oldOwner.isViewLoaded &&
            oldOwner.view.window == bar.window && AM27IsCoverPageVC(oldOwner) &&
            (AM27PageIsTopVisible(oldOwner) ||
             (AM27ArtistNavIsResizing() && !oldOwner.view.hidden && oldOwner.view.alpha > 0.01)) &&
            AM27FindArtistNavBar(oldOwner) == bar) {
            vc = oldOwner;
        }
        if (!vc) vc = AM27VisibleCoverOwnerForBar(bar);
        if (!vc) return;
        // In a two-column layout another cover page may still legitimately own its own bar;
        // never steal a bar that is still visibly hosted in the same window. The same page
        // moving to a replacement bar (sidebar collapse rebuild) is allowed.
        if (oldOwner && oldBar && oldBar != bar && oldBar.window &&
            oldOwner.isViewLoaded && oldOwner.view.window && vc != oldOwner) return;
        if (oldBar && oldBar != bar) {
            AM27NavBarRestoreBackgroundsImmediate(oldBar);
            if (oldBar.window) AM27ApplyNavigationBar(oldBar);
        }
        BOOL holdVisible = (oldOwner == vc && gAM27ArtistNavCoverVisible && AM27ArtistNavIsResizing());
        gAM27ArtistNavOwner = nil;
        gAM27ArtistNavCoverVisible = NO;
        gAM27ArtistNavBar = nil;
        gAM27ArtistNavOwner = vc;
        gAM27ArtistNavBar = bar;
        gAM27ArtistNavCoverVisible = holdVisible ? YES : AM27ArtistCoverUnderNav(vc);
        gAM27ArtistNavLastBarW = bar.bounds.size.width;
        gAM27NavApplyImmediateOnce = YES;
        if (holdVisible) AM27NoteArtistPageResize(vc);
        AM27Log(@"cover nav adopted on %@ bar=%@ coverVisible=%d hold=%d",
                NSStringFromClass([vc class]), NSStringFromClass([bar class]),
                gAM27ArtistNavCoverVisible ? 1 : 0, holdVisible ? 1 : 0);
    } @catch (NSException *e) {
        AM27LogException(@"TryAdoptCoverNavOwner", e);
    }
    gAM27AdoptingCoverNav = NO;
}

static UIViewController *gAM27ArtistNavPendingVC = nil;
static BOOL gAM27ArtistNavPendingVisible = NO;
static CFAbsoluteTime gAM27ArtistNavPendingAt = 0.0;

/// Fast, layout-only toggle used by the scroll hook / maintenance while the user scrolls.
static void AM27UpdateArtistNavCoverStateInternal(UIViewController *vc, BOOL fromScroll) {
    if (!vc || gAM27ArtistNavOwner != vc) return;
    UINavigationBar *bar = gAM27ArtistNavBar;
    if (!bar) return;
    BOOL resizing = AM27ArtistNavIsResizing() && !fromScroll;
    BOOL visible = AM27ArtistCoverUnderNav(vc);
    // v0.9.34: during sidebar collapse/expand, hold the current transparent state while
    // layout frames are transient. Reassert it immediately so Music cannot flash its own
    // frosted background over the hero; the resize settle pass will re-evaluate afterwards.
    if (resizing && gAM27ArtistNavCoverVisible && !visible) {
        gAM27ArtistNavPendingVC = nil;
        AM27NavBarSetArtistTransparentLook(bar, YES, NO);
        return;
    }
    if (visible == gAM27ArtistNavCoverVisible) {
        // Music can unhide/rebuild its frosted background during a scroll without a layout
        // pass; re-assert the hidden/restored state on every scroll/maintenance tick so the
        // mask never gets stuck or flips back on when returning to the cover.
        gAM27ArtistNavPendingVC = nil;
        AM27NavBarSetArtistTransparentLook(bar, visible, !fromScroll || visible);
        return;
    }
    CFAbsoluteTime now = CACurrentMediaTime();
    // v0.9.34: scroll-driven updates have no sidebar animation to wait through, so the mask
    // must return within ~2 frames as soon as the cover leaves the bar; otherwise page text
    // scrolls visibly over the title/icons. Layout-driven updates use a small debounce and
    // rely on the resize hold above for sidebar transitions.
    BOOL restoring = (gAM27ArtistNavCoverVisible && !visible);
    CGFloat settle = fromScroll ? 0.03 : (restoring ? 0.06 : 0.05);
    if (gAM27ArtistNavPendingVC != vc || gAM27ArtistNavPendingVisible != visible) {
        gAM27ArtistNavPendingVC = vc;
        gAM27ArtistNavPendingVisible = visible;
        gAM27ArtistNavPendingAt = now;
        __weak UIViewController *wvc = vc;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(settle * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            UIViewController *v = wvc;
            if (!v || gAM27ArtistNavOwner != v) return;
            AM27UpdateArtistNavCoverStateInternal(v, fromScroll);
        });
        return;
    }
    if (now - gAM27ArtistNavPendingAt < settle - 0.005) return;
    gAM27ArtistNavPendingVC = nil;
    gAM27ArtistNavCoverVisible = visible;
    if (fromScroll && restoring) gAM27NavApplyImmediateOnce = YES;
    AM27ApplyNavigationBar(bar);
    AM27NavBarSetArtistTransparentLook(bar, visible, fromScroll ? visible : YES);
    AM27Log(@"cover nav mask %@ on %@ (%@)", visible ? @"removed" : @"restored",
            NSStringFromClass([vc class]), fromScroll ? @"scroll" : @"layout");
}

static void AM27UpdateArtistNavCoverState(UIViewController *vc) {
    AM27UpdateArtistNavCoverStateInternal(vc, NO);
}

static void AM27UpdateArtistNavCoverStateFromScroll(UIViewController *vc) {
    AM27UpdateArtistNavCoverStateInternal(vc, YES);
}

static void AM27ReleaseArtistNavForVC(UIViewController *vc) {
    if (!vc || gAM27ArtistNavOwner != vc) return;
    gAM27ArtistNavOwner = nil;
    gAM27ArtistNavCoverVisible = NO;
    gAM27ArtistNavPendingVC = nil;
    gAM27ArtistNavLastBarW = 0.0;
    UINavigationBar *bar = gAM27ArtistNavBar;
    gAM27ArtistNavBar = nil;
    if (bar) {
        AM27NavBarRestoreBackgroundsImmediate(bar);
        AM27ApplyNavigationBar(bar);
    }
}

/// Called from PageApply / colour adoption / viewWillAppear. Only the single visible artist
/// page may set the bar transparent, and leaving it restores the native appearance at once.
static void AM27ApplyArtistNavTransparency(UIViewController *vc) {
    if (!vc) return;
    if (![NSThread isMainThread]) {
        __weak UIViewController *wvc = vc;
        dispatch_async(dispatch_get_main_queue(), ^{
            UIViewController *v = wvc;
            if (v) AM27ApplyArtistNavTransparency(v);
        });
        return;
    }
    @try {
        AM27Settings *s = AM27Settings.shared;
        AM27PageState *st = objc_getAssociatedObject(vc, &kAM27PageStateKey);
        NSString *pinType = AM27PinTypeForVC(vc);
        BOOL navPage = [pinType isEqualToString:@"artist"] || [pinType isEqualToString:@"album"] ||
                       [pinType isEqualToString:@"playlist"];
        // v0.9.32: only the actually visible top cover page may own the bar. Underlying
        // AlbumDetail pages in the same navigation stack stay in the window and used to
        // steal ownership during sidebar layout, causing the mask to jump on/off.
        BOOL want = s.enabled && !s.safeMode && s.coverBackground && st && st.baseColor &&
                    vc.isViewLoaded && vc.view.window && AM27IsCoverPageVC(vc) && navPage &&
                    AM27PageIsTopVisible(vc);
        if (!want) {
            if (gAM27ArtistNavOwner == vc) {
                // v0.9.34: during a sidebar/window resize the page can transiently fail the
                // top-visible alpha check while its view stays in the window. Keep ownership
                // briefly instead of restoring the frosted mask and re-claiming it mid-animation.
                if (AM27ArtistNavIsResizing() && vc.isViewLoaded && vc.view.window &&
                    !vc.view.hidden && vc.view.alpha > 0.01) return;
                AM27ReleaseArtistNavForVC(vc);
            }
            return;
        }
        UINavigationBar *bar = AM27FindArtistNavBar(vc);
        if (!bar) {
            if (gAM27ArtistNavOwner == vc && !gAM27ArtistNavBar) return;
            return;
        }
        UIViewController *oldOwner = gAM27ArtistNavOwner;
        UINavigationBar *oldBar = gAM27ArtistNavBar;
        BOOL sameOwner = (oldOwner == vc);
        BOOL savedState = gAM27ArtistNavCoverVisible;
        // A different page starts from the strict (mask-restored) thresholds; sticky
        // hysteresis from the previous page must not make the new cover look closer to the bar.
        if (!sameOwner) gAM27ArtistNavCoverVisible = NO;
        BOOL coverVisible = AM27ArtistCoverUnderNav(vc);
        if (!sameOwner) gAM27ArtistNavCoverVisible = savedState;
        if (oldOwner == vc && oldBar == bar) {
            if (gAM27ArtistNavCoverVisible != coverVisible) {
                // Go through the debounced state updater so a transient geometry frame
                // during sidebar collapse/expand cannot flip the mask immediately.
                AM27UpdateArtistNavCoverState(vc);
            } else {
                AM27ApplyNavigationBar(bar);
            }
            return;
        }
        BOOL keepVisible = (oldOwner == vc && gAM27ArtistNavCoverVisible && AM27ArtistNavIsResizing());
        gAM27ArtistNavOwner = nil;
        gAM27ArtistNavCoverVisible = NO;
        gAM27ArtistNavBar = nil;
        if (oldBar && oldBar != bar) {
            AM27NavBarRestoreBackgroundsImmediate(oldBar);
            AM27ApplyNavigationBar(oldBar);
        }
        gAM27ArtistNavOwner = vc;
        gAM27ArtistNavBar = bar;
        gAM27ArtistNavCoverVisible = keepVisible ? YES : coverVisible;
        gAM27ArtistNavLastBarW = bar.bounds.size.width;
        gAM27NavApplyImmediateOnce = YES;
        if (keepVisible) AM27NoteArtistPageResize(vc);
        AM27ApplyNavigationBar(bar);
        AM27Log(@"cover nav claimed on %@ bar=%@ coverVisible=%d keep=%d",
                NSStringFromClass([vc class]), NSStringFromClass([bar class]),
                gAM27ArtistNavCoverVisible ? 1 : 0, keepVisible ? 1 : 0);
    } @catch (NSException *e) {
        AM27LogException(@"ApplyArtistNavTransparency", e);
    }
}


#pragma mark - M7 (0.7.0): native-architecture full-bleed player + real animated artwork

//  iOS 27 landscape Music player architecture (mirrors Apple's own Now Playing stack):
//    NowPlayingViewController
//      backgroundView / animatedBackgroundView / backdropView  -> full-screen artwork ambience
//      containerView
//        controlsViewController.artworkView                    -> live Artwork.Component (image + videoLooper)
//        controls (title / transport)                          -> overlaid on the artwork
//        NowPlayingLyricsViewController                        -> transparent lyrics overlay
//  We never replace the native artwork loader: we take over its geometry, strip the card
//  decoration, and let the native Artwork.Component videoLooper supply animated covers.

static char kAM27M6StateKey;
static char kAM27M6LyricsStateKey;
static BOOL gAM27M6InApply = NO;
static __weak UIViewController *gAM27M7LastLyricsVC = nil;
static void AM27M6ControlsApply(UIViewController *vc);
static BOOL AM27Hook(NSString *label, NSArray<NSString *> *classNames, NSString *selName,
                     IMP replacement, IMP *origSlot, BOOL verbose);

@interface AM27M7BackdropView : UIView
@property (nonatomic, strong) UIImageView *imageView;
@property (nonatomic, strong) CAGradientLayer *rightShade;
@property (nonatomic, strong) CAGradientLayer *bottomShade;
@end
@implementation AM27M7BackdropView
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.userInteractionEnabled = NO;
        self.clipsToBounds = YES;
        self.backgroundColor = [UIColor blackColor];
        _imageView = [[UIImageView alloc] initWithFrame:frame];
        _imageView.contentMode = UIViewContentModeScaleAspectFill;
        _imageView.clipsToBounds = YES;
        [self addSubview:_imageView];
        _rightShade = [CAGradientLayer layer];
        _rightShade.startPoint = CGPointMake(0.0, 0.5);
        _rightShade.endPoint = CGPointMake(1.0, 0.5);
        _rightShade.colors = @[
            (id)[UIColor colorWithWhite:0.0 alpha:0.02].CGColor,
            (id)[UIColor colorWithWhite:0.0 alpha:0.14].CGColor,
            (id)[UIColor colorWithWhite:0.0 alpha:0.30].CGColor,
        ];
        _rightShade.locations = @[@0.0, @0.55, @1.0];
        [self.layer addSublayer:_rightShade];
        _bottomShade = [CAGradientLayer layer];
        _bottomShade.startPoint = CGPointMake(0.5, 0.0);
        _bottomShade.endPoint = CGPointMake(0.5, 1.0);
        _bottomShade.colors = @[
            (id)[UIColor colorWithWhite:0.0 alpha:0.0].CGColor,
            (id)[UIColor colorWithWhite:0.0 alpha:0.0].CGColor,
            (id)[UIColor colorWithWhite:0.0 alpha:0.16].CGColor,
            (id)[UIColor colorWithWhite:0.0 alpha:0.34].CGColor,
        ];
        _bottomShade.locations = @[@0.0, @0.50, @0.80, @1.0];
        [self.layer addSublayer:_bottomShade];
    }
    return self;
}
- (void)layoutSubviews {
    [super layoutSubviews];
    [CATransaction begin]; [CATransaction setDisableActions:YES];
    CGRect b = self.bounds;
    self.imageView.frame = CGRectInset(b, -36.0, -36.0);
    self.rightShade.frame = b;
    self.bottomShade.frame = b;
    [CATransaction commit];
}
@end

@interface AM27M6ScrimView : UIView
@property (nonatomic, strong) CAGradientLayer *grad;
@end
@implementation AM27M6ScrimView
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.userInteractionEnabled = NO;
        self.backgroundColor = [UIColor clearColor];
        _grad = [CAGradientLayer layer];
        _grad.startPoint = CGPointMake(0.0, 0.5);
        _grad.endPoint = CGPointMake(1.0, 0.5);
        _grad.colors = @[
            (id)[UIColor colorWithWhite:0.0 alpha:0.16].CGColor,
            (id)[UIColor colorWithWhite:0.0 alpha:0.34].CGColor,
            (id)[UIColor colorWithWhite:0.0 alpha:0.50].CGColor,
        ];
        _grad.locations = @[@0.0, @0.38, @1.0];
        [self.layer addSublayer:_grad];
    }
    return self;
}
- (void)layoutSubviews {
    [super layoutSubviews];
    [CATransaction begin]; [CATransaction setDisableActions:YES];
    self.grad.frame = self.bounds;
    [CATransaction commit];
}
@end

static UIImage *AM27M6ImageFromArt(UIView *art) {
    if (!art) return nil;
    @try {
        if ([art isKindOfClass:[UIImageView class]]) {
            UIImage *img = ((UIImageView *)art).image;
            if (img && img.CGImage) return img;
        }
        CGSize sz = art.bounds.size;
        if (sz.width < 10.0 || sz.height < 10.0) return nil;
        UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
        fmt.scale = 0.5; fmt.opaque = NO;
        UIGraphicsImageRenderer *ren = [[UIGraphicsImageRenderer alloc] initWithSize:sz format:fmt];
        return [ren imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
            [art drawViewHierarchyInRect:CGRectMake(0, 0, sz.width, sz.height) afterScreenUpdates:NO];
        }];
    } @catch (NSException *e) { AM27LogException(@"M7Image", e); }
    return nil;
}

static UIView *AM27M6FindArt(UIView *searchRoot) {
    if (!searchRoot) return nil;
    CGRect wb = searchRoot.bounds;
    UIView *best = nil; UIView *bestVideo = nil; CGFloat bestArea = 0.0;
    NSMutableArray<UIView *> *q = [NSMutableArray arrayWithObject:searchRoot];
    NSUInteger i = 0, guard = 0;
    while (i < q.count && guard++ < 4000) {
        UIView *v = q[i++];
        NSString *cn = NSStringFromClass([v class]);
        BOOL isVideo = [cn containsString:@"ArtworkComponentVideoView"];
        BOOL isImg = [cn containsString:@"ArtworkComponentImageView"];
        if ((isVideo || isImg) && !v.hidden && v.alpha >= 0.1 && v.window && ![cn containsString:@"Accessibility"]) {
            CGRect fr = [v convertRect:v.bounds toView:searchRoot];
            CGFloat ratio = fr.size.width / MAX(1.0, fr.size.height);
            if (fr.size.width >= 180.0 && fr.size.width <= wb.size.width * 0.62 &&
                fr.size.height >= 180.0 && ratio >= 0.78 && ratio <= 1.28 &&
                fr.origin.x >= -20.0 && fr.origin.x < wb.size.width * 0.35 &&
                fr.origin.y >= -20.0 && fr.origin.y < wb.size.height * 0.45) {
                CGFloat area = fr.size.width * fr.size.height;
                if (isVideo) {
                    if (area > bestArea || !bestVideo) { bestVideo = v; bestArea = MAX(bestArea, area); }
                } else if (!bestVideo && area > bestArea) {
                    bestArea = area; best = v;
                }
            }
        }
        for (UIView *c in v.subviews) [q addObject:c];
    }
    return bestVideo ?: best;
}

static UIImage *AM27M7BlurredImage(UIImage *src, CGFloat radius) {
    if (!src || !src.CGImage) return nil;
    @try {
        CIImage *in = [CIImage imageWithCGImage:src.CGImage];
        if (!in) return nil;
        CGAffineTransform t = CGAffineTransformMakeScale(0.5, 0.5);
        in = [in imageByApplyingTransform:t];
        CIFilter *f = [CIFilter filterWithName:@"CIGaussianBlur"];
        if (!f) return nil;
        [f setValue:in forKey:kCIInputImageKey];
        [f setValue:@(radius) forKey:kCIInputRadiusKey];
        CIImage *out = f.outputImage;
        CGRect ext = in.extent;
        if (!out || CGRectIsEmpty(ext)) return nil;
        out = [out imageByCroppingToRect:ext];
        static CIContext *ctx = nil;
        static dispatch_once_t once;
        dispatch_once(&once, ^{ ctx = [CIContext contextWithOptions:@{kCIContextUseSoftwareRenderer:@NO}]; });
        CGImageRef cg = [ctx createCGImage:out fromRect:ext];
        if (!cg) return nil;
        UIImage *img = [UIImage imageWithCGImage:cg scale:MAX(1.0, src.scale * 0.5) orientation:src.imageOrientation];
        CGImageRelease(cg);
        return img;
    } @catch (NSException *e) { AM27LogException(@"M7Blur", e); }
    return nil;
}

static UIImage *AM27M7ArtImage(UIView *art) {
    if (!art) return nil;
    __block UIImage *found = nil;
    __block UIImage *anyImage = nil;
    NSMutableArray<UIView *> *q = [NSMutableArray arrayWithObject:art];
    NSUInteger i = 0, guard = 0;
    while (i < q.count && guard++ < 1500) {
        UIView *v = q[i++];
        NSString *cn = NSStringFromClass([v class]);
        if ([v isKindOfClass:[UIImageView class]] && [cn containsString:@"ArtworkComponentImage"]) {
            UIImage *im = ((UIImageView *)v).image;
            if (im && im.CGImage) {
                if (!anyImage) anyImage = im;
                if (!v.hidden) { found = im; break; }
            }
        }
        for (UIView *c in v.subviews) [q addObject:c];
    }
    if (!found) found = anyImage;
    if (!found) {
        UIImage *im = AM27M6ImageFromArt(art);
        if (im && im.CGImage) found = im;
    }
    return found;
}

static AVPlayerLayer *AM27M7FindPlayerLayer(CALayer *layer, int depth) {
    if (!layer || depth > 12) return nil;
    if ([layer isKindOfClass:[AVPlayerLayer class]]) return (AVPlayerLayer *)layer;
    for (CALayer *l in layer.sublayers) {
        AVPlayerLayer *r = AM27M7FindPlayerLayer(l, depth + 1);
        if (r) return r;
    }
    return nil;
}

static void AM27M7RememberView(NSMutableDictionary *st, UIView *v) {
    if (!v) return;
    NSMutableSet *seen = st[@"touched"];
    if (!seen) { seen = [NSMutableSet set]; st[@"touched"] = seen; }
    if ([seen containsObject:v]) return;
    NSMutableDictionary *rec = [NSMutableDictionary dictionary];
    rec[@"v"] = v;
    rec[@"clips"] = @(v.clipsToBounds);
    rec[@"cr"] = @(v.layer.cornerRadius);
    rec[@"mtb"] = @(v.layer.masksToBounds);
    rec[@"bw"] = @(v.layer.borderWidth);
    rec[@"so"] = @(v.layer.shadowOpacity);
    rec[@"bg"] = v.backgroundColor ?: (id)[NSNull null];
    UIColor *lbc = nil;
    if (v.layer.backgroundColor) {
        @try { lbc = [UIColor colorWithCGColor:v.layer.backgroundColor]; } @catch (NSException *e) { lbc = nil; }
    }
    rec[@"lbg"] = lbc ?: (id)[NSNull null];
    [seen addObject:v];
    NSMutableArray *recs = st[@"records"];
    if (!recs) { recs = [NSMutableArray array]; st[@"records"] = recs; }
    [recs addObject:rec];
}

static void AM27M7ClearDecoration(NSMutableDictionary *st, UIView *v, BOOL clearBackground) {
    if (!v) return;
    AM27M7RememberView(st, v);
    v.clipsToBounds = NO;
    CALayer *l = v.layer;
    l.cornerRadius = 0.0;
    l.masksToBounds = NO;
    l.borderWidth = 0.0;
    l.shadowOpacity = 0.0;
    l.shadowRadius = 0.0;
    if (clearBackground) {
        v.backgroundColor = [UIColor clearColor];
        l.backgroundColor = [UIColor clearColor].CGColor;
    }
}

static void AM27M7StripArtworkDecor(NSMutableDictionary *st, UIView *container, UIView *root) {
    if (!container || !root) return;
    UIView *p = container.superview;
    int depth = 0;
    while (p && depth++ < 12) {
        AM27M7ClearDecoration(st, p, NO);
        if (p == root) break;
        p = p.superview;
    }
    NSMutableArray<UIView *> *q = [NSMutableArray arrayWithObject:container];
    NSUInteger i = 0, guard = 0;
    while (i < q.count && guard++ < 1200) {
        UIView *v = q[i++];
        if ([v isKindOfClass:[UIImageView class]] && [NSStringFromClass([v class]) containsString:@"ArtworkComponentImage"]) {
            v.layer.masksToBounds = YES;
        } else {
            AM27M7ClearDecoration(st, v, v == container);
        }
        for (UIView *c in v.subviews) [q addObject:c];
    }
}

static UIView *AM27M7ArtContainer(UIViewController *vc) {
    UIView *candidate = nil;
    @try {
        id obj = [vc valueForKey:@"artworkView"];
        if ([obj isKindOfClass:[UIView class]]) candidate = (UIView *)obj;
    } @catch (NSException *e) { (void)e; }
    if (candidate && candidate.window && candidate != vc.view &&
        candidate.bounds.size.width >= 80.0 && candidate.bounds.size.height >= 80.0) {
        NSString *cn = NSStringFromClass([candidate class]);
        if ([cn containsString:@"ArtworkComponentImage"] || [cn containsString:@"ArtworkComponentVideo"]) {
            return candidate.superview ?: candidate;
        }
        return candidate;
    }
    UIView *art = nil;
    @try { art = AM27M6FindArt(vc.view); } @catch (NSException *e) { (void)e; }
    return art ? (art.superview ?: art) : nil;
}

@interface AM27M7VideoHostView : UIView
@end
@implementation AM27M7VideoHostView
+ (Class)layerClass { return [AVPlayerLayer class]; }
@end

static __weak id gAM27M7LastImageCatalog = nil;
static NSTimeInterval gAM27M7LastImageCatalogAt = 0.0;
static CGFloat gAM27M7LastImageCatalogFit = 0.0;
static NSMutableArray *gAM27M7CapturedCatalogs = nil;
static IMP gOrig_MPArtworkCatalog_reqImgHandler = NULL;
static IMP gOrig_MPArtworkCatalog_reqImg = NULL;
static void AM27M7RememberCatalog(id catalog) {
    if (!catalog) return;
    NSTimeInterval now = [NSDate date].timeIntervalSince1970;
    CGFloat fw = 0.0;
    @try {
        SEL fsSel = NSSelectorFromString(@"fittingSize");
        if ([catalog respondsToSelector:fsSel]) {
            CGSize fs = ((CGSize(*)(id,SEL))objc_msgSend)(catalog, fsSel);
            fw = MAX(fs.width, fs.height);
        }
    } @catch (NSException *e) { fw = 0.0; }
    BOOL accept = (gAM27M7LastImageCatalog == nil);
    if (fw >= 180.0 && fw >= gAM27M7LastImageCatalogFit * 0.85) accept = YES;
    if (fw < 1.0 && now - gAM27M7LastImageCatalogAt > 30.0) accept = YES;
    // Always keep a short recent list for the video fallback chain (newest first).
    if (!gAM27M7CapturedCatalogs) gAM27M7CapturedCatalogs = [NSMutableArray array];
    NSMutableIndexSet *drop = [NSMutableIndexSet indexSet];
    for (NSUInteger i = 0; i < gAM27M7CapturedCatalogs.count; i++) {
        NSDictionary *d = gAM27M7CapturedCatalogs[i];
        id c = d[@"c"];
        if (c == catalog) [drop addIndex:i];
        else if (now - [d[@"t"] doubleValue] > 90.0) [drop addIndex:i];
    }
    [gAM27M7CapturedCatalogs removeObjectsAtIndexes:drop];
    [gAM27M7CapturedCatalogs insertObject:@{@"c": catalog, @"t": @(now), @"f": @(fw)} atIndex:0];
    while (gAM27M7CapturedCatalogs.count > 8) [gAM27M7CapturedCatalogs removeLastObject];
    if (accept) {
        gAM27M7LastImageCatalog = catalog;
        gAM27M7LastImageCatalogAt = now;
        gAM27M7LastImageCatalogFit = fw;
    }
}
static void am27_MPArtworkCatalog_reqImgHandler(id self, SEL _cmd, id handler) {
    AM27M7RememberCatalog(self);
    if (gOrig_MPArtworkCatalog_reqImgHandler) ((void(*)(id,SEL,id))gOrig_MPArtworkCatalog_reqImgHandler)(self, _cmd, handler);
}
static void am27_MPArtworkCatalog_reqImg(id self, SEL _cmd, id handler) {
    AM27M7RememberCatalog(self);
    if (gOrig_MPArtworkCatalog_reqImg) ((void(*)(id,SEL,id))gOrig_MPArtworkCatalog_reqImg)(self, _cmd, handler);
}

static UIViewController *AM27M7FindLyricsInVC(UIViewController *vc) {
    if (!vc) return nil;
    if ([NSStringFromClass([vc class]) containsString:@"NowPlayingLyricsViewController"]) return vc;
    for (UIViewController *c in vc.childViewControllers) {
        UIViewController *r = AM27M7FindLyricsInVC(c);
        if (r) return r;
    }
    if (vc.presentedViewController) return AM27M7FindLyricsInVC(vc.presentedViewController);
    return nil;
}

static UIViewController *AM27M7FindLyricsAnywhere(void) {
    UIViewController *found = nil;
    @try {
        for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if (![scene isKindOfClass:[UIWindowScene class]]) continue;
            for (UIWindow *w in ((UIWindowScene *)scene).windows) {
                found = AM27M7FindLyricsInVC(w.rootViewController);
                if (found) return found;
            }
        }
        for (UIWindow *w in UIApplication.sharedApplication.windows) {
            found = AM27M7FindLyricsInVC(w.rootViewController);
            if (found) return found;
        }
    } @catch (NSException *e) { (void)e; }
    return found;
}

static BOOL AM27M7ClassLooksLikeSong(id obj) {
    if (!obj) return NO;
    NSString *cn = NSStringFromClass([obj class]);
    if ([cn containsString:@"MPModelSong"]) return YES;
    return [obj respondsToSelector:NSSelectorFromString(@"artworkCatalog")] &&
           [obj respondsToSelector:NSSelectorFromString(@"hasVideo")];
}

static id AM27M7ExtractSong(id obj, int depth) {
    if (!obj || depth > 6) return nil;
    if ([obj isKindOfClass:[NSArray class]] || [obj isKindOfClass:[NSSet class]]) {
        NSUInteger n = 0;
        for (id it in obj) {
            id f = AM27M7ExtractSong(it, depth + 1);
            if (f) return f;
            if (++n > 40) break;
        }
        return nil;
    }
    if ([obj isKindOfClass:[NSDictionary class]]) {
        NSUInteger n = 0;
        for (id k in (NSDictionary *)obj) {
            id f = AM27M7ExtractSong(((NSDictionary *)obj)[k], depth + 1);
            if (f) return f;
            if (++n > 40) break;
        }
        return nil;
    }
    if (AM27M7ClassLooksLikeSong(obj)) return obj;
    // MPSectionedCollection / MPModelResponse wrappers
    for (NSString *selName in @[@"allItems", @"results", @"firstItem", @"lastItem", @"song", @"playingItem",
                                 @"nowPlayingItem", @"track", @"modelObject", @"item", @"response",
                                 @"tracklist", @"metadataObject", @"innermostModelObject", @"genericObject", @"anyObject"]) {
        SEL sel = NSSelectorFromString(selName);
        if ([obj respondsToSelector:sel]) {
            id v = nil;
            @try {
                v = ((id(*)(id,SEL))objc_msgSend)(obj, sel);
            } @catch (NSException *e) { v = nil; }
            if (v && v != obj) {
                id f = AM27M7ExtractSong(v, depth + 1);
                if (f) return f;
            }
        }
    }
    // Shallow ObjC object ivar scan for response/item wrappers
    if (depth <= 2) {
        unsigned int count = 0;
        Ivar *ivars = class_copyIvarList([obj class], &count);
        if (ivars) {
            for (unsigned int i = 0; i < count && i < 80; i++) {
                Ivar iv = ivars[i];
                const char *enc = ivar_getTypeEncoding(iv);
                if (!enc || enc[0] != '@') continue;
                const char *nm = ivar_getName(iv);
                if (!nm) continue;
                NSString *ns = [NSString stringWithUTF8String:nm];
                if ([ns containsString:@"delegate"] || [ns containsString:@"observer"] || [ns containsString:@"handler"] ||
                    [ns containsString:@"queue"] || [ns containsString:@"request"] || [ns containsString:@"token"]) continue;
                id v = nil;
                @try { v = object_getIvar(obj, iv); } @catch (NSException *e) { v = nil; }
                if (v && v != obj) {
                    id f = AM27M7ExtractSong(v, depth + 1);
                    if (f) { free(ivars); return f; }
                }
            }
            free(ivars);
        }
    }
    return nil;
}

static id AM27M7CurrentSong(UIViewController *vc) {
    UIViewController *lvc = gAM27M7LastLyricsVC;
    if (!lvc || !lvc.isViewLoaded || !lvc.view.window) lvc = AM27M7FindLyricsAnywhere();
    id song = nil;
    // 1) MusicNowPlayingLyricsViewController.response (ObjC getter exists)
    if (lvc) {
        @try {
            if ([lvc respondsToSelector:NSSelectorFromString(@"response")]) {
                id resp = ((id(*)(id,SEL))objc_msgSend)(lvc, NSSelectorFromString(@"response"));
                song = AM27M7ExtractSong(resp, 0);
            }
        } @catch (NSException *e) { song = nil; }
        if (!song) {
            @try { song = AM27M7ExtractSong([lvc valueForKey:@"song"], 0); } @catch (NSException *e) { song = nil; }
        }
    }
    // 2) Controls VC accessibility response helpers (ObjC methods returning playing item / response)
    if (!song && vc) {
        for (NSString *selName in @[@"_accessibilityResponseTracklistPlayingItem", @"accessibilityNowPlayingResponse",
                                     @"_accessibilityResponseForViewController", @"accessibilityResponseTracklistPlayingItem",
                                     @"accessibilityResponseForViewController"]) {
            SEL sel = NSSelectorFromString(selName);
            if (![vc respondsToSelector:sel]) continue;
            @try {
                id v = ((id(*)(id,SEL))objc_msgSend)(vc, sel);
                song = AM27M7ExtractSong(v, 0);
                static NSMutableSet *loggedSels;
                static dispatch_once_t onceT;
                dispatch_once(&onceT, ^{ loggedSels = [NSMutableSet set]; });
                if (![loggedSels containsObject:selName]) {
                    [loggedSels addObject:selName];
                    AM27Log(@"M7 dbg song probe %@ -> %@", selName, v ? NSStringFromClass([v class]) : @"nil");
                }
            } @catch (NSException *e) { song = nil; }
            if (song) break;
        }
    }
    // 3) NowPlayingViewController via window hierarchy response methods
    if (!song && vc) {
        @try {
            for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
                if (![scene isKindOfClass:[UIWindowScene class]]) continue;
                for (UIWindow *w in ((UIWindowScene *)scene).windows) {
                    UIViewController *cur = w.rootViewController;
                    int d = 0;
                    while (cur && !song && d++ < 12) {
                        for (NSString *selName in @[@"_accessibilityResponseTracklistPlayingItem", @"accessibilityNowPlayingResponse"]) {
                            SEL sel = NSSelectorFromString(selName);
                            if ([cur respondsToSelector:sel]) {
                                id v = ((id(*)(id,SEL))objc_msgSend)(cur, sel);
                                song = AM27M7ExtractSong(v, 0);
                                if (song) break;
                            }
                        }
                        if (song) break;
                        for (UIViewController *child in cur.childViewControllers) {
                            for (NSString *selName in @[@"_accessibilityResponseTracklistPlayingItem", @"accessibilityNowPlayingResponse"]) {
                                SEL sel = NSSelectorFromString(selName);
                                if ([child respondsToSelector:sel]) {
                                    id v = ((id(*)(id,SEL))objc_msgSend)(child, sel);
                                    song = AM27M7ExtractSong(v, 0);
                                    if (song) break;
                                }
                            }
                            if (song) break;
                        }
                        cur = cur.presentedViewController;
                    }
                    if (song) break;
                }
                if (song) break;
            }
        } @catch (NSException *e) { (void)e; }
    }
    if (!song && lvc) {
        // dump ivars once for later diagnosis
        static BOOL logged = NO;
        if (!logged) {
            logged = YES;
            NSMutableString *ms = [NSMutableString stringWithString:@"M7 dbg lyric ivars:"];
            unsigned int cnt = 0; Ivar *ivs = class_copyIvarList([lvc class], &cnt);
            for (unsigned i = 0; i < cnt && i < 30; i++) {
                const char *nm = ivar_getName(ivs[i]); const char *en = ivar_getTypeEncoding(ivs[i]);
                if (nm) [ms appendFormat:@" %s(%s)", nm, en ? en : "?"];
            }
            if (ivs) free(ivs);
            AM27Log(@"%@", ms);
        }
    }
    static __weak UIViewController *lastLoggedLVC = nil;
    static __weak id lastLoggedSong = nil;
    if (lastLoggedLVC != lvc || lastLoggedSong != song) {
        lastLoggedLVC = lvc;
        lastLoggedSong = song;
        AM27Log(@"M7 dbg lyricsVC=%@ song=%@ hasVideo=%@", lvc ? NSStringFromClass([lvc class]) : @"nil",
                song ? NSStringFromClass([song class]) : @"nil",
                (song && [song respondsToSelector:NSSelectorFromString(@"hasVideo")]) ?
                    @(((BOOL(*)(id,SEL))objc_msgSend)(song, NSSelectorFromString(@"hasVideo"))) : @"?");
    }
    return song;
}

static void AM27M7StopVideo(NSMutableDictionary *st) {
    if (!st) return;
    @try {
        id obs = st[@"videoEndObserver"];
        if (obs && obs != [NSNull null]) [[NSNotificationCenter defaultCenter] removeObserver:obs];
        st[@"videoEndObserver"] = nil;
        id obsF = st[@"videoFailObserver"];
        if (obsF && obsF != [NSNull null]) [[NSNotificationCenter defaultCenter] removeObserver:obsF];
        st[@"videoFailObserver"] = nil;
        NSTimer *vt = st[@"videoTimer"];
        if ([vt isKindOfClass:[NSTimer class]]) [vt invalidate];
        st[@"videoTimer"] = nil;
        AVPlayer *q = st[@"videoQueue"];
        if ([q isKindOfClass:[AVPlayer class]]) [q pause];
        UIView *host = st[@"videoHost"];
        [host removeFromSuperview];
        st[@"videoHost"] = nil;
        st[@"videoQueue"] = nil;
        st[@"videoLooperObj"] = nil;
        st[@"videoAsset"] = nil;
        st[@"catalogVideoActive"] = @NO;
        st[@"hlsActive"] = @NO;
        st[@"hlsKey"] = nil;
    } @catch (NSException *e) { (void)e; }
}

static void AM27M7RestartCatalogPlayer(AVPlayer *pq) {
    if (!pq || !pq.currentItem) return;
    [pq seekToTime:kCMTimeZero toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero completionHandler:^(BOOL finished) {
        [pq play];
    }];
}

static void AM27M7StartCatalogVideo(AVAsset *asset, UIView *container, NSMutableDictionary *st) {
    if (!asset || !container || !st) return;
    @try {
        if (![asset isKindOfClass:[AVAsset class]]) return;
        // Native Artwork.Component video wins when it is already active; never stack two videos.
        if ([st[@"nativeVideoActive"] boolValue]) return;
        AM27M7StopVideo(st);
        st[@"videoHost"] = nil;
        AVPlayerItem *item = [AVPlayerItem playerItemWithAsset:asset];
        item.preferredForwardBufferDuration = 2.0;
        AVPlayer *q = [AVPlayer playerWithPlayerItem:item];
        q.muted = YES;
        q.volume = 0.0;
        q.actionAtItemEnd = AVPlayerActionAtItemEndNone;
        q.automaticallyWaitsToMinimizeStalling = YES;
        AM27M7VideoHostView *host = [[AM27M7VideoHostView alloc] initWithFrame:container.bounds];
        host.userInteractionEnabled = NO;
        host.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        host.clipsToBounds = YES;
        host.backgroundColor = [UIColor clearColor];
        AVPlayerLayer *pl = (AVPlayerLayer *)host.layer;
        pl.player = q;
        pl.videoGravity = AVLayerVideoGravityResizeAspectFill;
        pl.backgroundColor = [UIColor clearColor].CGColor;
        pl.masksToBounds = YES;
        [container addSubview:host];
        __weak AVPlayer *wq = q;
        void (^loopBlock)(NSNotification *) = ^(NSNotification *n) {
            AVPlayer *pq = wq; if (!pq) return;
            AM27M7RestartCatalogPlayer(pq);
        };
        id obs1 = [[NSNotificationCenter defaultCenter] addObserverForName:AVPlayerItemDidPlayToEndTimeNotification object:item queue:[NSOperationQueue mainQueue] usingBlock:loopBlock];
        id obs2 = [[NSNotificationCenter defaultCenter] addObserverForName:AVPlayerItemFailedToPlayToEndTimeNotification object:item queue:[NSOperationQueue mainQueue] usingBlock:loopBlock];
        st[@"videoHost"] = host;
        st[@"videoQueue"] = q;
        st[@"videoEndObserver"] = obs1 ?: (id)[NSNull null];
        st[@"videoFailObserver"] = obs2 ?: (id)[NSNull null];
        st[@"videoSong"] = st[@"videoSong"] ?: (id)[NSNull null];
        st[@"videoAsset"] = asset;
        st[@"catalogVideoActive"] = @YES;
        __weak AVPlayer *wtq = q;
        NSTimer *watchdog = [NSTimer scheduledTimerWithTimeInterval:0.5 repeats:YES block:^(NSTimer *t) {
            AVPlayer *pq = wtq;
            if (!pq) { [t invalidate]; return; }
            @try {
                AVPlayerItem *it = pq.currentItem;
                if (!it) return;
                // Animated artwork should loop on the Now Playing screen regardless of the
                // music transport state, and without any nowPlayingInfo XPC read on the main thread.
                if (pq.rate <= 0.001) [pq play];
                CMTime dur = it.duration;
                if (CMTIME_IS_NUMERIC(dur)) {
                    double d = CMTimeGetSeconds(dur);
                    double cur = CMTimeGetSeconds(pq.currentTime);
                    if (d > 0.5 && cur >= d - 0.08) AM27M7RestartCatalogPlayer(pq);
                }
            } @catch (NSException *e) { (void)e; }
        }];
        if (watchdog) { watchdog.tolerance = 0.2; st[@"videoTimer"] = watchdog; }
        [q play];
        AM27Log(@"M7 dynamic cover: catalog loop started asset=%@ host=%@ size=%.0fx%.0f", NSStringFromClass([asset class]),
                NSStringFromClass([host class]), container.bounds.size.width, container.bounds.size.height);
    } @catch (NSException *e) { AM27LogException(@"M7StartVideo", e); }
}

static Ivar AM27M7FindIvar(id obj, const char *name) {
    if (!obj || !name) return NULL;
    Class c = [obj class];
    int d = 0;
    while (c && d++ < 12) {
        Ivar iv = class_getInstanceVariable(c, name);
        if (iv) return iv;
        c = class_getSuperclass(c);
    }
    return NULL;
}

static id AM27M7SafeIvar(id obj, const char *name) {
    if (!obj) return nil;
    Ivar iv = AM27M7FindIvar(obj, name);
    if (!iv) return nil;
    const char *enc = ivar_getTypeEncoding(iv);
    if (!enc || enc[0] != '@') return nil;
    id v = nil;
    @try { v = object_getIvar(obj, iv); } @catch (NSException *e) { v = nil; }
    return v;
}

static NSArray *AM27M7AllCandidateSongs(UIViewController *lvc, UIViewController *vc) {
    NSMutableArray *out = [NSMutableArray array];
    void (^addSong)(id) = ^(id song) {
        if (!song) return;
        for (id s in out) if (s == song) return;
        [out addObject:song];
    };
    if (lvc) {
        @try {
            SEL rsel = NSSelectorFromString(@"response");
            if ([lvc respondsToSelector:rsel]) {
                id resp = ((id(*)(id,SEL))objc_msgSend)(lvc, rsel);
                addSong(AM27M7ExtractSong(resp, 1));
            }
        } @catch (NSException *e) { (void)e; }
    }
    if (out.count == 0) addSong(AM27M7CurrentSong(vc));
    return out;
}

// v0.9.25: Stay strictly on documented ObjC runtime + VM mapping checks. v0.9.24's raw
// pointer/malloc_zone memory scan could touch an unmapped address and crash the player.
// We now only inspect real objects (views / Artwork.Component) using runtime ivar metadata,
// verify that any Swift field pointer lies in readable memory before bridging, and never scan
// arbitrary fields or call private allocator symbols.
static BOOL AM27M7ClassIsRegistered(Class c) {
    if (!c) return NO;
    static NSMutableSet<NSNumber *> *classes = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        classes = [NSMutableSet set];
        int n = objc_getClassList(NULL, 0);
        if (n > 0) {
            Class *buf = (Class *)malloc(sizeof(Class) * (size_t)n);
            if (buf) {
                int got = objc_getClassList(buf, n);
                for (int i = 0; i < got; i++) {
                    [classes addObject:@((uintptr_t)(__bridge void *)buf[i])];
                }
                free(buf);
            }
        }
    });
    return [classes containsObject:@((uintptr_t)(__bridge void *)c)];
}

extern int mach_vm_region(mach_port_t target_task, uint64_t *address, uint64_t *size,
                          int flavor, int *info, unsigned int *info_count,
                          mach_port_t *object_name) __attribute__((weak_import));

static int AM27M7ProbeReadableAPI(uintptr_t addr, size_t len) {
    if (addr < 0x10000UL || len == 0) return -1;
    BOOL apiSucceeded = NO;
    vm_region_basic_info_data_64_t info;
    mach_msg_type_number_t count;
    mach_port_t objectName;

    if (mach_vm_region) {
        uint64_t a = (uint64_t)addr, size = 0;
        memset(&info, 0, sizeof(info));
        count = VM_REGION_BASIC_INFO_COUNT_64;
        objectName = MACH_PORT_NULL;
        int kr = mach_vm_region(mach_task_self(), &a, &size, VM_REGION_BASIC_INFO_64,
                                (int *)&info, &count, &objectName);
        if (objectName != MACH_PORT_NULL) mach_port_deallocate(mach_task_self(), objectName);
        if (kr == 0) {
            apiSucceeded = YES;
            if (a <= (uint64_t)addr && (uint64_t)addr + len <= a + size &&
                (info.protection & VM_PROT_READ)) return 1;
        }
    }

    // vm_region_64 with legacy basic flavor (auto-converted to 64-bit by XNU).
    {
        vm_address_t va = (vm_address_t)addr;
        vm_size_t vs = 0;
        memset(&info, 0, sizeof(info));
        count = VM_REGION_BASIC_INFO_COUNT;
        objectName = MACH_PORT_NULL;
        int kr = vm_region_64(mach_task_self(), &va, &vs, VM_REGION_BASIC_INFO,
                              (vm_region_info_t)&info, &count, &objectName);
        if (objectName != MACH_PORT_NULL) mach_port_deallocate(mach_task_self(), objectName);
        if (kr == 0) {
            apiSucceeded = YES;
            if (va <= (vm_address_t)addr && (uintptr_t)addr + len <= (uintptr_t)va + (uintptr_t)vs &&
                (info.protection & VM_PROT_READ)) return 1;
        }
    }

    // Submap recursion is allowed in the app's own task and often works where vm_region_64
    // flavor negotiation fails.
    {
        vm_address_t va = (vm_address_t)addr;
        vm_size_t vs = 0;
        natural_t depth = 0;
        vm_region_submap_info_data_64_t sub;
        memset(&sub, 0, sizeof(sub));
        mach_msg_type_number_t subCount = VM_REGION_SUBMAP_INFO_COUNT_64;
        int kr = vm_region_recurse_64(mach_task_self(), &va, &vs, &depth,
                                      (vm_region_recurse_info_t)&sub, &subCount);
        if (kr == 0) {
            apiSucceeded = YES;
            if (va <= (vm_address_t)addr && (uintptr_t)addr + len <= (uintptr_t)va + (uintptr_t)vs &&
                (sub.protection & VM_PROT_READ)) return 1;
        }
    }
    // 0 = query succeeded and address is NOT readable; -1 = all query APIs failed
    // (on some jailbreaks/OS builds own-task VM queries are denied).
    return apiSucceeded ? 0 : -1;
}

static BOOL AM27M7AddressIsReadable(uintptr_t addr, size_t len) {
    return AM27M7ProbeReadableAPI(addr, len) == 1;
}

static NSString *AM27M7SafeClassName(id obj) {
    if (!obj) return nil;
    @try {
        Class c = object_getClass(obj);
        if (!c) return nil;
        // Pure Swift classes (e.g. _TtCV...Artwork9Component) are not always present in
        // objc_getClassList, so v0.9.25's registered-class whitelist wrongly rejected them.
        // Verify the class metadata pointer is readable before asking for its name instead.
        if (AM27M7ProbeReadableAPI((uintptr_t)(__bridge void *)c, sizeof(void *)) == 0) return nil;
        const char *nm = class_getName(c);
        return nm ? [NSString stringWithUTF8String:nm] : nil;
    } @catch (NSException *e) { return nil; }
}

// Read an object stored in an ivar without assuming its encoding is '@'. Swift stored
// properties often expose an empty/'?' encoding. Ivar offsets come straight from the runtime
// class layout, so they are authoritative even when class_getInstanceSize under-reports the
// Swift tail; we only require the pointed-to bytes to be readable before bridging.
static id AM27M7ObjectFromIvar(id obj, Ivar iv, NSString *requiredClassA, NSString *requiredClassB) {
    if (!obj || !iv) return nil;
    @try {
        ptrdiff_t off = ivar_getOffset(iv);
        if (off < 0) return nil;
        const char *enc = ivar_getTypeEncoding(iv);
        id cand = nil;
        uintptr_t u = 0;
        if (enc && enc[0] == '@') {
            cand = object_getIvar(obj, iv);
        }
        if (!cand) {
            u = *(volatile uintptr_t *)((char *)(__bridge void *)obj + off);
            u &= 0x0000FFFFFFFFFFFFULL;
            if (u < 0x100000000UL || u > 0x0000000300000000UL || (u & 7ULL)) return nil;
            int mapRes = AM27M7ProbeReadableAPI(u, sizeof(uintptr_t));
            if (mapRes == 0) return nil; // explicitly outside readable mappings
            // mapRes == -1 means all VM query APIs were denied; this is a known named object
            // ivar (artworkComponent/_internalVideoCatalog), so allow the range/alignment-checked
            // pointer (nil/zero was already rejected above).
            cand = (__bridge id)(void *)u;
        }
        if (!cand) return nil;
        NSString *cn = AM27M7SafeClassName(cand);
        if (!cn.length) return nil;
        if (requiredClassA.length && [cn rangeOfString:requiredClassA].location == NSNotFound) return nil;
        if (requiredClassB.length && [cn rangeOfString:requiredClassB].location == NSNotFound) return nil;
        return cand;
    } @catch (NSException *e) { return nil; }
}

static Ivar AM27M7FindIvarOnChain(id obj, NSString *name);

static void AM27M7LogArtworkProbeOnce(id obj) {
    if (!obj) return;
    static NSUInteger logged = 0;
    NSUInteger key = (NSUInteger)(__bridge void *)obj;
    if (logged == key) return;
    logged = key;
    @try {
        Ivar iv = AM27M7FindIvarOnChain(obj, @"artworkComponent");
        if (!iv) { AM27Log(@"M7 probe: no artworkComponent ivar on %@", NSStringFromClass([obj class])); return; }
        ptrdiff_t off = ivar_getOffset(iv);
        const char *enc = ivar_getTypeEncoding(iv);
        uintptr_t raw = 0;
        if (off >= 0) raw = *(volatile uintptr_t *)((char *)(__bridge void *)obj + off);
        raw &= 0x0000FFFFFFFFFFFFULL;
        int mapRes = (raw >= 0x100000000UL && raw <= 0x0000000300000000UL && !(raw & 7ULL)) ?
                     AM27M7ProbeReadableAPI(raw, sizeof(uintptr_t)) : -1;
        BOOL usable = (mapRes != 0 && raw >= 0x100000000UL && raw <= 0x0000000300000000UL && !(raw & 7ULL));
        id cand = usable ? (__bridge id)(void *)raw : nil;
        NSString *cn = cand ? AM27M7SafeClassName(cand) : nil;
        AM27Log(@"M7 probe: artworkComponent off=%td enc=%s raw=0x%lx map=%d class=%@ size=%lu",
                off, enc ?: "?", (unsigned long)raw, mapRes, cn ?: @"nil",
                (unsigned long)class_getInstanceSize(object_getClass(obj)));
    } @catch (NSException *e) { (void)e; }
}

static Ivar AM27M7FindIvarOnChain(id obj, NSString *name) {
    if (!obj || !name.length) return NULL;
    Class c = object_getClass(obj);
    int depth = 0;
    while (c && depth++ < 12) {
        Ivar iv = class_getInstanceVariable(c, name.UTF8String);
        if (iv) return iv;
        c = class_getSuperclass(c);
    }
    return NULL;
}

static id AM27M7ObjectIvarByName(id obj, NSString *name, NSString *needA, NSString *needB) {
    Ivar iv = AM27M7FindIvarOnChain(obj, name);
    if (!iv) return nil;
    return AM27M7ObjectFromIvar(obj, iv, needA, needB);
}

static id AM27M7ArtworkComponentFromObject(id obj) {
    if (!obj) return nil;
    AM27M7LogArtworkProbeOnce(obj);
    // Direct known property names first (KVC if the Swift property is bridged to ObjC).
    for (NSString *n in @[@"artworkComponent", @"component"]) {
        id v = nil;
        @try { v = [obj valueForKey:n]; } @catch (NSException *e) { v = nil; }
        NSString *vcn = v ? AM27M7SafeClassName(v) : nil;
        // nil KVC result must fall through to the runtime ivar path — messaging nil for
        // NSRange yields {0,0}, whose location is NOT NSNotFound and previously returned nil
        // here before the Swift ivar was ever read.
        if (v && vcn.length && [vcn containsString:@"Artwork"] && [vcn containsString:@"Component"]) return v;
        v = AM27M7ObjectIvarByName(obj, n, @"Artwork", @"Component");
        if (v) return v;
    }
    // Enumerate real runtime ivars whose names mention artwork/component.
    Class c = object_getClass(obj);
    int depth = 0;
    while (c && depth++ < 6) {
        unsigned int cnt = 0;
        Ivar *ivs = class_copyIvarList(c, &cnt);
        if (ivs) {
            for (unsigned int i = 0; i < cnt; i++) {
                const char *nm = ivar_getName(ivs[i]);
                if (!nm) continue;
                NSString *low = [[NSString stringWithUTF8String:nm] lowercaseString];
                if ([low rangeOfString:@"artwork"].location == NSNotFound &&
                    [low rangeOfString:@"component"].location == NSNotFound) continue;
                id v = AM27M7ObjectFromIvar(obj, ivs[i], @"Artwork", @"Component");
                if (v) { free(ivs); return v; }
            }
            free(ivs);
        }
        c = class_getSuperclass(c);
    }
    return nil;
}

static void AM27M7CollectCatalogsFromComponent(id comp, NSMutableArray *cats, NSMutableSet *seen) {
    if (!comp || !cats) return;
    NSArray<NSString *> *names = @[@"_internalVideoCatalog", @"internalVideoCatalog", @"videoCatalog",
                                   @"_internalImageCatalog", @"internalImageCatalog", @"artworkCatalog", @"catalog"];
    for (NSString *n in names) {
        id cat = AM27M7ObjectIvarByName(comp, n, @"ArtworkCatalog", nil);
        if (!cat) continue;
        NSNumber *pk = @((uintptr_t)(__bridge void *)cat);
        if ([seen containsObject:pk]) continue;
        [seen addObject:pk];
        [cats addObject:cat];
    }
    // Enumerate any remaining catalog-named ivars (Swift layout may keep the same names).
    Class c = object_getClass(comp);
    int depth = 0;
    while (c && depth++ < 6) {
        unsigned int cnt = 0;
        Ivar *ivs = class_copyIvarList(c, &cnt);
        if (ivs) {
            for (unsigned int i = 0; i < cnt; i++) {
                const char *nm = ivar_getName(ivs[i]);
                if (!nm) continue;
                NSString *low = [[NSString stringWithUTF8String:nm] lowercaseString];
                if ([low rangeOfString:@"catalog"].location == NSNotFound) continue;
                id cat = AM27M7ObjectFromIvar(comp, ivs[i], @"ArtworkCatalog", nil);
                if (!cat) continue;
                NSNumber *pk = @((uintptr_t)(__bridge void *)cat);
                if ([seen containsObject:pk]) continue;
                [seen addObject:pk];
                [cats addObject:cat];
            }
            free(ivs);
        }
        c = class_getSuperclass(c);
    }
}

static id AM27M7VideoArtworkInfoFromToken(id token) {
    if (!token) return nil;
    id vi = nil;
    @try {
        SEL vsel = NSSelectorFromString(@"videoArtworkInfo");
        if ([token respondsToSelector:vsel]) vi = ((id(*)(id,SEL))objc_msgSend)(token, vsel);
    } @catch (NSException *e) { vi = nil; }
    if (!vi) { @try { vi = [token valueForKey:@"videoArtworkInfo"]; } @catch (NSException *e) { vi = nil; } }
    if (vi) return vi;
    // Swift-backed tokens may not expose videoArtworkInfo as KVC: inspect named ivars safely.
    Class c = object_getClass(token);
    int depth = 0;
    while (c && depth++ < 6) {
        unsigned int cnt = 0;
        Ivar *ivs = class_copyIvarList(c, &cnt);
        if (ivs) {
            for (unsigned int i = 0; i < cnt; i++) {
                const char *nm = ivar_getName(ivs[i]);
                if (!nm) continue;
                NSString *low = [[NSString stringWithUTF8String:nm] lowercaseString];
                if ([low rangeOfString:@"video"].location == NSNotFound) continue;
                id cand = AM27M7ObjectFromIvar(token, ivs[i], @"Video", @"Artwork");
                if (cand) { free(ivs); return cand; }
            }
            free(ivs);
        }
        c = class_getSuperclass(c);
    }
    return nil;
}

static void AM27M7LogViewIvarsOnce(id obj, const char *tag) {
    if (!obj) return;
    static NSUInteger logged = 0;
    NSUInteger key = (NSUInteger)(__bridge void *)object_getClass(obj);
    if (logged == key) return;
    logged = key;
    NSMutableString *ms = [NSMutableString string];
    @try {
        Class c = object_getClass(obj);
        unsigned int cnt = 0;
        Ivar *ivs = class_copyIvarList(c, &cnt);
        if (ivs) {
            for (unsigned int i = 0; i < cnt && i < 32; i++) {
                const char *nm = ivar_getName(ivs[i]);
                const char *enc = ivar_getTypeEncoding(ivs[i]);
                if (i) [ms appendString:@","];
                [ms appendFormat:@"%s@%td:%s", nm ?: "?", (ptrdiff_t)ivar_getOffset(ivs[i]), enc ?: "?"];
            }
            free(ivs);
        }
        AM27Log(@"%s class=%@ ivars=[%@]", tag, NSStringFromClass(c), ms);
    } @catch (NSException *e) { (void)e; }
}

static NSString *AM27M7CatalogVideoInfo(id cat, id *videoInfoOut) {
    id token = nil;
    @try {
        SEL tsel = NSSelectorFromString(@"token");
        if ([cat respondsToSelector:tsel]) token = ((id(*)(id,SEL))objc_msgSend)(cat, tsel);
    } @catch (NSException *e) { token = nil; }
    id vi = AM27M7VideoArtworkInfoFromToken(token);
    if (videoInfoOut) *videoInfoOut = vi;
    return [NSString stringWithFormat:@"%@ vid=%@", token ? NSStringFromClass([token class]) : @"notoken",
            vi ? NSStringFromClass([vi class]) : @"nil"];
}

static void AM27M7PrepareCatalog(id cat) {
    if (!cat) return;
    @try {
        SEL kinds = NSSelectorFromString(@"setRepresentationKinds:");
        if ([cat respondsToSelector:kinds]) ((void(*)(id,SEL,unsigned long long))objc_msgSend)(cat, kinds, 3ULL);
        SEL fit = NSSelectorFromString(@"setFittingSize:");
        if ([cat respondsToSelector:fit]) ((void(*)(id,SEL,CGSize))objc_msgSend)(cat, fit, CGSizeMake(1400.0, 1400.0));
        SEL sc = NSSelectorFromString(@"setDestinationScale:");
        if ([cat respondsToSelector:sc]) ((void(*)(id,SEL,double))objc_msgSend)(cat, sc, 2.0);
    } @catch (NSException *e) { (void)e; }
}

static id AM27M7UnsafeSwiftField(id base, ptrdiff_t off) {
    if (!base) return nil;
    void *p = *(void * volatile *)((char *)(__bridge void *)base + off);
    uintptr_t u = (uintptr_t)p;
    // arm64e pointers may carry PAC bits in the top 16 bits; user-space addresses are <= 48-bit.
    u &= 0x0000FFFFFFFFFFFFULL;
    if (u < 0x100000000UL || u > 0x0000000300000000UL || (u & 7ULL)) return nil;
    return (__bridge id)(void *)u;
}

static id AM27M7ValidCatalogFromField(id base, ptrdiff_t off, const char *label) {
    id obj = AM27M7UnsafeSwiftField(base, off);
    if (!obj) return nil;
    @try {
        Class c = object_getClass(obj);
        if (!c) return nil;
        NSString *cn = NSStringFromClass(c);
        if (![cn containsString:@"ArtworkCatalog"]) return nil;
        AM27Log(@"M7 comp: %s -> %@", label, cn);
        return obj;
    } @catch (NSException *e) { return nil; }
}

static NSArray *AM27M7NativeArtCatalogs(UIView *art) {
    if (!art) return @[];
    NSMutableArray *arr = [NSMutableArray array];
    NSMutableSet *seenCats = [NSMutableSet set];
    id comp = AM27M7ArtworkComponentFromObject(art);
    AM27M7LogViewIvarsOnce(art, "M7 view ivars");

    // Safe fallback: inspect artwork-related views and their runtime artworkComponent ivars.
    if (!comp) {
        NSMutableArray<UIView *> *q = [NSMutableArray arrayWithObject:art];
        NSUInteger i = 0, guard = 0;
        while (i < q.count && guard++ < 300 && !comp) {
            UIView *v = q[i++];
            NSString *cn = NSStringFromClass([v class]) ?: @"";
            if ([cn containsString:@"Artwork"] || [cn containsString:@"NowPlayingContent"]) {
                comp = AM27M7ArtworkComponentFromObject(v);
                if (comp) break;
                // v0.9.23 legacy fixed offsets, bounded by instance size & VM readability.
                if ([cn containsString:@"ArtworkComponentImage"]) {
                    Class vc = object_getClass(v);
                    if (class_getInstanceSize(vc) >= 496) {
                        Ivar dummy = NULL; (void)dummy;
                        uintptr_t u = 0;
                        @try { u = *(volatile uintptr_t *)((char *)(__bridge void *)v + 488); } @catch (NSException *e) { u = 0; }
                        u &= 0x0000FFFFFFFFFFFFULL;
                        if (u >= 0x100000000UL && u <= 0x0000000300000000UL && !(u & 7ULL) &&
                            AM27M7AddressIsReadable(u, sizeof(uintptr_t))) {
                            id cand = (__bridge id)(void *)u;
                            NSString *ccn = AM27M7SafeClassName(cand);
                            if ([ccn containsString:@"Artwork"] && [ccn containsString:@"Component"]) comp = cand;
                        }
                    }
                }
            }
            for (UIView *sub in v.subviews) [q addObject:sub];
        }
    }
    if (comp) {
        AM27M7LogViewIvarsOnce(comp, "M7 comp ivars");
        AM27M7CollectCatalogsFromComponent(comp, arr, seenCats);
    }
    // Prefer catalogs whose token carries videoArtworkInfo.
    if (arr.count > 1) {
        [arr sortUsingComparator:^NSComparisonResult(id a, id b) {
            id ta = nil, tb = nil;
            @try { ta = [a respondsToSelector:NSSelectorFromString(@"token")] ? ((id(*)(id,SEL))objc_msgSend)(a, NSSelectorFromString(@"token")) : nil; } @catch (NSException *e) { ta = nil; }
            @try { tb = [b respondsToSelector:NSSelectorFromString(@"token")] ? ((id(*)(id,SEL))objc_msgSend)(b, NSSelectorFromString(@"token")) : nil; } @catch (NSException *e) { tb = nil; }
            id viA = AM27M7VideoArtworkInfoFromToken(ta);
            id viB = AM27M7VideoArtworkInfoFromToken(tb);
            if (viA && !viB) return NSOrderedAscending;
            if (!viA && viB) return NSOrderedDescending;
            return NSOrderedSame;
        }];
    }
    NSMutableString *names = [NSMutableString string];
    for (id cat in arr) {
        if (names.length) [names appendString:@","];
        [names appendString:NSStringFromClass([cat class]) ?: @"?"];
    }
    static NSUInteger loggedArt = 0;
    NSUInteger artKey = (NSUInteger)(__bridge void *)art;
    if (loggedArt != artKey || arr.count > 0) {
        loggedArt = artKey;
        if (!comp) AM27Log(@"M7 comp: still unavailable on %@", NSStringFromClass([art class]));
        else AM27Log(@"M7 comp: found %@ catalogs=%lu [%@]", AM27M7SafeClassName(comp) ?: @"?",
                     (unsigned long)arr.count, names.length ? names : @"none");
    }
    return arr;
}

static id AM27M7ExtractVideoAssetDepth(id obj, int depth) {
    if (!obj || depth > 4) return nil;
    if ([obj isKindOfClass:[AVAsset class]]) return obj;
    if ([obj isKindOfClass:[NSURL class]]) {
        NSString *ext = [(NSURL *)obj pathExtension].lowercaseString;
        if ([ext isEqualToString:@"mp4"] || [ext isEqualToString:@"mov"] || [ext isEqualToString:@"m4v"] ||
            [ext isEqualToString:@"m3u8"]) return [AVURLAsset URLAssetWithURL:(NSURL *)obj options:nil];
        return nil;
    }
    if ([obj isKindOfClass:[NSDictionary class]]) {
        for (id k in (NSDictionary *)obj) {
            id r = AM27M7ExtractVideoAssetDepth(((NSDictionary *)obj)[k], depth + 1);
            if (r) return r;
        }
        return nil;
    }
    if ([obj isKindOfClass:[NSArray class]]) {
        for (id it in (NSArray *)obj) {
            id r = AM27M7ExtractVideoAssetDepth(it, depth + 1);
            if (r) return r;
        }
        return nil;
    }
    for (NSString *key in @[@"video", @"videoAsset", @"asset", @"movie", @"videoRepresentation", @"media", @"value"]) {
        @try {
            id v = [obj valueForKey:key];
            id r = AM27M7ExtractVideoAssetDepth(v, depth + 1);
            if (r) return r;
        } @catch (NSException *e) { (void)e; }
    }
    // Shallow ivar scan: MPArtworkRepresentation stores AVAsset in a private field on some OS builds.
    if (depth <= 2) {
        unsigned int cnt = 0;
        Ivar *ivs = class_copyIvarList([obj class], &cnt);
        if (ivs) {
            for (unsigned int i = 0; i < cnt && i < 32; i++) {
                const char *enc = ivar_getTypeEncoding(ivs[i]);
                if (!enc || enc[0] != '@') continue;
                id v = nil;
                @try { v = object_getIvar(obj, ivs[i]); } @catch (NSException *e) { v = nil; }
                if (!v || v == obj) continue;
                id r = AM27M7ExtractVideoAssetDepth(v, depth + 1);
                if (r) { free(ivs); return r; }
            }
            free(ivs);
        }
    }
    return nil;
}

static NSURL *AM27M7ExtractVideoURLFromInfo(id obj, int depth) {
    if (!obj || depth > 4) return nil;
    if ([obj isKindOfClass:[NSURL class]]) {
        NSString *ext = [(NSURL *)obj pathExtension].lowercaseString;
        NSString *s = [(NSURL *)obj absoluteString] ?: @"";
        if ([ext isEqualToString:@"mp4"] || [ext isEqualToString:@"mov"] || [ext isEqualToString:@"m4v"] ||
            [ext isEqualToString:@"m3u8"] || [s rangeOfString:@".m3u8"].location != NSNotFound ||
            [s rangeOfString:@".mp4"].location != NSNotFound) return (NSURL *)obj;
        return nil;
    }
    if ([obj isKindOfClass:[NSString class]]) {
        NSString *s = (NSString *)obj;
        if ([s hasPrefix:@"http://"] || [s hasPrefix:@"https://"]) {
            if ([s rangeOfString:@".m3u8"].location != NSNotFound || [s rangeOfString:@".mp4"].location != NSNotFound ||
                [s rangeOfString:@"video"].location != NSNotFound) return [NSURL URLWithString:s];
        }
        return nil;
    }
    if ([obj isKindOfClass:[NSDictionary class]]) {
        NSDictionary *d = (NSDictionary *)obj;
        for (NSString *k in @[@"hlsPlaylistURL", @"hlsURL", @"videoURL", @"videoUrl", @"url", @"URL", @"playlistURL", @"previewURL", @"src"]) {
            id v = d[k];
            if (v) { NSURL *r = AM27M7ExtractVideoURLFromInfo(v, depth + 1); if (r) return r; }
        }
        for (id k in d) {
            NSURL *r = AM27M7ExtractVideoURLFromInfo(d[k], depth + 1);
            if (r) return r;
        }
        return nil;
    }
    if ([obj isKindOfClass:[NSArray class]]) {
        for (id it in (NSArray *)obj) {
            NSURL *r = AM27M7ExtractVideoURLFromInfo(it, depth + 1);
            if (r) return r;
        }
        return nil;
    }
    for (NSString *key in @[@"hlsPlaylistURL", @"hlsURL", @"videoURL", @"url", @"URL", @"playlistURL", @"video", @"videoDictionary", @"dictionary", @"value"]) {
        @try {
            id v = [obj valueForKey:key];
            if (v && v != obj) { NSURL *r = AM27M7ExtractVideoURLFromInfo(v, depth + 1); if (r) return r; }
        } @catch (NSException *e) { (void)e; }
    }
    if (depth <= 2) {
        unsigned int cnt = 0;
        Ivar *ivs = class_copyIvarList([obj class], &cnt);
        if (ivs) {
            for (unsigned int i = 0; i < cnt && i < 24; i++) {
                const char *enc = ivar_getTypeEncoding(ivs[i]);
                if (!enc || enc[0] != '@') continue;
                id v = nil;
                @try { v = object_getIvar(obj, ivs[i]); } @catch (NSException *e) { v = nil; }
                if (!v || v == obj) continue;
                NSURL *r = AM27M7ExtractVideoURLFromInfo(v, depth + 1);
                if (r) { free(ivs); return r; }
            }
            free(ivs);
        }
    }
    return nil;
}

static id AM27M7ExtractVideoAsset(id rep) {
    return AM27M7ExtractVideoAssetDepth(rep, 0);
}

static id AM27M7ExtractVideoAsset(id rep);

static void AM27M7TryCatalogBackground(UIViewController *lvc, __weak UIView *wcontainer, NSMutableDictionary *st,
                                       NSArray *cats, NSUInteger idx, id key) {
    if (idx >= cats.count) {
        dispatch_async(dispatch_get_main_queue(), ^{
            st[@"videoBusy"] = nil;
            st[@"videoCooldownUntil"] = @([NSDate date].timeIntervalSince1970 + 15.0);
            if (st[@"videoSong"] == key) st[@"videoSong"] = nil;
            AM27Log(@"M7 dynamic cover: no animated artwork in %lu catalogs, keeping static (retry in 15s)", (unsigned long)cats.count);
        });
        return;
    }
    id cat = cats[idx];
    AM27M7PrepareCatalog(cat);
    id vi = nil; NSString *ti = AM27M7CatalogVideoInfo(cat, &vi);
    AM27Log(@"M7 catalog: try[%lu/%lu] %@ %@", (unsigned long)idx + 1, (unsigned long)cats.count,
            NSStringFromClass([cat class]), ti);
    void (^handler)(id) = ^(id rep) {
        id asset = AM27M7ExtractVideoAsset(rep);
        AM27Log(@"M7 catalog: try[%lu] response=%@ asset=%@", (unsigned long)idx + 1,
                rep ? NSStringFromClass([rep class]) : @"nil", asset ? NSStringFromClass([asset class]) : @"nil");
        if (!asset && vi) {
            NSURL *vurl = AM27M7ExtractVideoURLFromInfo(vi, 0);
            if (vurl) {
                asset = [AVURLAsset URLAssetWithURL:vurl options:nil];
                AM27Log(@"M7 catalog: fallback videoURL=%@", vurl.absoluteString);
            }
        }
        if (asset) {
            dispatch_async(dispatch_get_main_queue(), ^{
                st[@"videoBusy"] = nil;
                st[@"videoCooldownUntil"] = nil;
                UIView *c = wcontainer;
                if (c && c.window) {
                    AM27M7StartCatalogVideo((AVAsset *)asset, c, st);
                }
            });
        } else {
            AM27M7TryCatalogBackground(lvc, wcontainer, st, cats, idx + 1, key);
        }
    };
    SEL vsel = NSSelectorFromString(@"requestVideoWithCompletionHandler:");
    if ([cat respondsToSelector:vsel]) {
        @try { ((void(*)(id,SEL,id))objc_msgSend)(cat, vsel, handler); return; }
        @catch (NSException *e) { AM27LogException(@"M7RequestVideo", e); }
    }
    AM27M7TryCatalogBackground(lvc, wcontainer, st, cats, idx + 1, key);
}

static void AM27M7RequestCatalogVideo(UIViewController *vc, UIView *container, NSMutableDictionary *st) {
    if (!vc || !container || !st) return;
    @try {
        // Native Artwork.Component video is authoritative when it is actually playing/looped.
        UIView *nativeVid = st[@"videoView"];
        if ([st[@"nativeVideoActive"] boolValue] && [nativeVid isKindOfClass:[UIView class]] && nativeVid.window) return;
        UIView *ownHost = st[@"videoHost"];
        if ([st[@"hlsActive"] boolValue] && [ownHost isKindOfClass:[UIView class]] && ownHost.window) return;
        NSTimeInterval now = [NSDate date].timeIntervalSince1970;
        if ([st[@"videoCooldownUntil"] doubleValue] > now) return;
        if (st[@"videoBusy"]) return;
        UIViewController *lvc = gAM27M7LastLyricsVC;
        if (!lvc || !lvc.isViewLoaded || !lvc.view.window) lvc = AM27M7FindLyricsAnywhere();
        NSArray *songs = AM27M7AllCandidateSongs(lvc, vc);
        if (songs.count) st[@"songs"] = songs;
        NSMutableArray *cats = [NSMutableArray array];
        NSMutableSet *seenCats = [NSMutableSet set];
        void (^addCat)(id) = ^(id cat) {
            if (!cat) return;
            NSNumber *pk = @((uintptr_t)(__bridge void *)cat);
            if ([seenCats containsObject:pk]) return;
            [seenCats addObject:pk];
            [cats addObject:cat];
        };
        for (id c in AM27M7NativeArtCatalogs(st[@"art"])) addCat(c);
        for (id song in songs) {
            id cat = nil;
            @try {
                SEL asel = NSSelectorFromString(@"artworkCatalog");
                if ([song respondsToSelector:asel]) cat = ((id(*)(id,SEL))objc_msgSend)(song, asel);
            } @catch (NSException *e) { cat = nil; }
            addCat(cat);
        }
        if (gAM27M7CapturedCatalogs) {
            NSInteger n = 0;
            for (NSDictionary *d in [gAM27M7CapturedCatalogs copy]) {
                if (now - [d[@"t"] doubleValue] > 60.0) continue;
                addCat(d[@"c"]);
                if (++n >= 4) break;
            }
        }
        if (cats.count == 0) {
            st[@"videoCooldownUntil"] = @(now + 15.0);
            static NSTimeInterval lastNoCatLog = 0;
            if (now - lastNoCatLog > 10.0) {
                lastNoCatLog = now;
                AM27Log(@"M7 catalog: no candidate catalog (songs=%lu, lvc=%@)", (unsigned long)songs.count,
                        lvc ? NSStringFromClass([lvc class]) : @"nil");
            }
            return;
        }
        id key = songs.firstObject ?: cats.firstObject;
        if (st[@"videoHost"] && st[@"videoSong"] == key) return;
        AM27M7StopVideo(st);
        st[@"videoSong"] = key;
        st[@"videoBusy"] = @YES;
        AM27Log(@"M7 catalog: start chain songs=%lu catalogs=%lu (background)", (unsigned long)songs.count, (unsigned long)cats.count);
        UIView *sq = container;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            __weak UIView *wsq = sq;
            AM27M7TryCatalogBackground(lvc, wsq, st, [cats copy], 0, key);
        });
    } @catch (NSException *e) { st[@"videoBusy"] = nil; AM27LogException(@"M7Catalog", e); }
}

static void AM27M7EnsureNativeVideo(UIViewController *vc, UIView *container, NSMutableDictionary *st) {
    (void)vc;
    if (!container || !st) return;
    @try {
        UIView *searchRoot = [st[@"art"] isKindOfClass:[UIView class]] ? (UIView *)st[@"art"] : container;
        UIView *imgView = nil;
        UIView *vv = nil;
        NSMutableArray<UIView *> *q = [NSMutableArray arrayWithObject:searchRoot];
        NSUInteger i = 0, guard = 0;
        while (i < q.count && guard++ < 1200) {
            UIView *v = q[i++];
            NSString *cn = NSStringFromClass([v class]);
            if ([cn containsString:@"ArtworkComponentImage"] && [v isKindOfClass:[UIImageView class]] && !imgView) imgView = v;
            if ([cn containsString:@"ArtworkComponentVideoView"] && ![cn containsString:@"Accessibility"] && !vv) vv = v;
            for (UIView *c in v.subviews) [q addObject:c];
        }
        // If we already re-parented the native video view into our stage it is no longer in
        // `searchRoot`; keep using it unless a newer native video view has appeared.
        UIView *existing = st[@"videoView"];
        if (!vv && [existing isKindOfClass:[UIView class]] && ((UIView *)existing).superview == container) vv = existing;
        if (!vv && vc.isViewLoaded) {
            // Some OS builds host the video view outside NowPlayingContentView. Find the
            // largest visible native ArtworkComponentVideoView in the player, skipping our own
            // overlay and the mini player.
            NSMutableArray<UIView *> *wq = [NSMutableArray arrayWithObject:vc.view];
            NSUInteger wi = 0, wg = 0;
            CGFloat bestArea = 0.0;
            while (wi < wq.count && wg++ < 2500) {
                UIView *v = wq[wi++];
                NSString *cn = NSStringFromClass([v class]) ?: @"";
                if ([cn containsString:@"AM27"] || [cn containsString:@"MiniPlayer"]) continue;
                if ([cn containsString:@"ArtworkComponentVideoView"] && ![cn containsString:@"Accessibility"] &&
                    v.window && !v.hidden && v.alpha > 0.05) {
                    CGRect r = [v convertRect:v.bounds toView:vc.view];
                    CGFloat area = r.size.width * r.size.height;
                    if (area > bestArea && r.size.width >= 80.0 && r.size.height >= 80.0) {
                        bestArea = area;
                        vv = v;
                    }
                }
                for (UIView *c in v.subviews) [wq addObject:c];
            }
        }
        // Safe KVC only: never write Swift stored properties by raw offset.
        id comp = nil;
        NSString *allowStr = @"?";
        if (imgView) {
            @try { comp = [imgView valueForKey:@"artworkComponent"]; } @catch (NSException *e) { comp = nil; }
        }
        if (!comp) {
            @try { comp = [searchRoot valueForKey:@"artworkComponent"]; } @catch (NSException *e) { comp = nil; }
        }
        if (comp) {
            @try {
                id av = [comp valueForKey:@"isVideoArtworkAllowed"];
                if (av) allowStr = [av boolValue] ? @"1" : @"0";
            } @catch (NSException *e) { (void)e; }
            if (!vv) {
                @try {
                    id o = [comp valueForKey:@"videoView"];
                    if ([o isKindOfClass:[UIView class]]) vv = (UIView *)o;
                } @catch (NSException *e) { (void)e; }
            }
        }
        AVPlayerLayer *pl = nil;
        if (vv) pl = AM27M7FindPlayerLayer(vv.layer, 0);
        if (!pl) pl = AM27M7FindPlayerLayer(searchRoot.layer, 0);
        AVPlayer *player = pl.player;
        if (player && st[@"videoQueue"] && player == st[@"videoQueue"]) player = nil;
        if (!player && comp) {
            @try {
                id looper = [comp valueForKey:@"videoLooper"];
                if (looper) {
                    id lp = [looper valueForKey:@"player"];
                    if ([lp isKindOfClass:[AVPlayer class]]) player = (AVPlayer *)lp;
                }
            } @catch (NSException *e) { (void)e; }
        }
        BOOL attached = NO;
        BOOL active = NO;
        if (player && player.currentItem && pl && vv && (!st[@"videoQueue"] || player != st[@"videoQueue"])) {
            UIView *oldAttached = st[@"videoView"];
            if (oldAttached && oldAttached != vv && oldAttached.superview == container) [oldAttached removeFromSuperview];
            if (vv.superview != container) {
                if (!st[@"videoOrigSuper"]) {
                    st[@"videoOrigSuper"] = vv.superview ?: (id)[NSNull null];
                    st[@"videoOrigFrame"] = NSStringFromCGRect(vv.frame);
                }
                [vv removeFromSuperview];
                [container addSubview:vv];
            }
            vv.frame = container.bounds;
            vv.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
            vv.hidden = NO;
            vv.alpha = 1.0;
            vv.userInteractionEnabled = NO;
            vv.clipsToBounds = YES;
            pl.videoGravity = AVLayerVideoGravityResizeAspectFill;
            pl.masksToBounds = YES;
            [container bringSubviewToFront:vv];
            AM27M7ClearDecoration(st, vv, NO);
            st[@"videoView"] = vv;
            attached = YES;
            active = YES;
            BOOL wasNativeActive = [st[@"nativeVideoActive"] boolValue];
            BOOL wasSameView = (oldAttached == vv);
            st[@"nativeVideoActive"] = @YES;
            if (player.rate <= 0.001) [player play];
            if (!wasNativeActive || !wasSameView) {
                AM27Log(@"M7 dynamic cover: native Artwork.Component video looping view=%@ size=%.0fx%.0f",
                        NSStringFromClass([vv class]), container.bounds.size.width, container.bounds.size.height);
            }
            // Native video artwork is authoritative. Never stack our fallback catalog
            // player on top of it: doing so can cover or stall the native loop.
            if (st[@"videoHost"] || st[@"videoQueue"]) AM27M7StopVideo(st);
        } else {
            st[@"nativeVideoActive"] = @NO;
            if (!vv && [st[@"videoView"] isKindOfClass:[UIView class]]) {
                UIView *oldAttached = st[@"videoView"];
                if (oldAttached.superview == container) [oldAttached removeFromSuperview];
                st[@"videoView"] = nil;
            }
        }
        NSString *sig = [NSString stringWithFormat:@"allow=%@ comp=%@ img=%@ vv=%@ player=%@ attached=%d active=%d",
                         allowStr, comp ? NSStringFromClass([comp class]) : @"nil",
                         imgView ? NSStringFromClass([imgView class]) : @"nil",
                         vv ? NSStringFromClass([vv class]) : @"nil",
                         player ? @"yes" : @"nil", attached, active];
        if (![sig isEqualToString:st[@"videoSig"] ?: @""]) {
            st[@"videoSig"] = sig;
            AM27Log(@"M7 video: %@", sig);
        }
    } @catch (NSException *e) { AM27LogException(@"M7Video", e); }
}

static BOOL AM27M7IsControlLike(UIView *v) {
    if (!v) return NO;
    Class c = [v class];
    if ([v isKindOfClass:[UIControl class]] || [v isKindOfClass:[UILabel class]]) return YES;
    NSString *cn = NSStringFromClass(c);
    if ([cn containsString:@"Button"] || [cn containsString:@"Slider"] ||
        [cn containsString:@"TimeControl"] || [cn containsString:@"Transport"] ||
        [cn containsString:@"Marquee"] || [cn containsString:@"Volume"] ||
        [cn containsString:@"Grabber"] || [cn containsString:@"Indicator"]) return YES;
    return NO;
}

static void AM27M7RaiseControlsAboveArt(UIView *root, UIView *art, NSMutableDictionary *st) {
    if (!root || !art || !st) return;
    NSMutableArray<UIView *> *artChain = [NSMutableArray array];
    UIView *p = art;
    int g = 0;
    while (p && g++ < 20) {
        [artChain addObject:p];
        if (p == root) break;
        p = p.superview;
    }
    NSMutableArray<UIView *> *controls = [NSMutableArray array];
    NSMutableArray<UIView *> *q = [NSMutableArray arrayWithObject:root];
    NSUInteger i = 0, guard = 0;
    while (i < q.count && guard++ < 4000) {
        UIView *v = q[i++];
        if (v == art) continue; // skip artwork subtree
        if (AM27M7IsControlLike(v)) [controls addObject:v];
        for (UIView *c in v.subviews) [q addObject:c];
    }
    NSMutableSet<UIView *> *raised = st[@"zRaised"];
    if (!raised) { raised = [NSMutableSet set]; st[@"zRaised"] = raised; }
    NSMutableArray *zViews = st[@"zViews"];
    NSMutableArray *zVals = st[@"zVals"];
    if (!zViews) { zViews = [NSMutableArray array]; st[@"zViews"] = zViews; }
    if (!zVals) { zVals = [NSMutableArray array]; st[@"zVals"] = zVals; }
    NSMutableSet<UIView *> *seenBranch = [NSMutableSet set];
    for (UIView *c in controls) {
        UIView *cur = c;
        int d = 0;
        while (cur && ![artChain containsObject:cur] && d++ < 20) cur = cur.superview;
        if (!cur) continue;
        if (cur == c) {
            // Control is an ancestor of the artwork; raise the control itself above its siblings.
            if (![seenBranch containsObject:c]) {
                [seenBranch addObject:c];
                if (![raised containsObject:c]) {
                    [raised addObject:c]; [zViews addObject:c]; [zVals addObject:@(c.layer.zPosition)];
                }
                c.layer.zPosition = MAX(c.layer.zPosition, 20.0);
            }
            continue;
        }
        UIView *branch = c;
        int d2 = 0;
        while (branch.superview && branch.superview != cur && d2++ < 20) branch = branch.superview;
        if (!branch || branch.superview != cur || branch == art) continue;
        if ([seenBranch containsObject:branch]) continue;
        [seenBranch addObject:branch];
        if (![raised containsObject:branch]) {
            [raised addObject:branch];
            [zViews addObject:branch];
            [zVals addObject:@(branch.layer.zPosition)];
        }
        branch.layer.zPosition = MAX(branch.layer.zPosition, 20.0);
    }
}

static void AM27M6ControlsTeardown(UIViewController *vc) {
    if (!vc) return;
    @try {
        NSMutableDictionary *st = objc_getAssociatedObject(vc, &kAM27M6StateKey);
        if (!st) return;
        UIView *art = st[@"art"];
        if (art) {
            [CATransaction begin]; [CATransaction setDisableActions:YES];
            art.layer.transform = CATransform3DIdentity;
            id om = st[@"origMask"];
            @try { art.layer.mask = (om == nil || om == [NSNull null]) ? nil : (CALayer *)om; } @catch (NSException *e) { (void)e; }
            [CATransaction commit];
        }
        UIView *shade = st[@"shadeLayerView"];
        (void)shade;
        CALayer *shadeLayer = st[@"shadeLayer"];
        if (shadeLayer) [shadeLayer removeFromSuperlayer];
        NSArray<NSDictionary *> *records = st[@"records"];
        for (NSDictionary *rec in records) {
            @try {
                UIView *v = rec[@"v"];
                if (!v) continue;
                v.clipsToBounds = [rec[@"clips"] boolValue];
                v.layer.cornerRadius = [rec[@"cr"] doubleValue];
                v.layer.masksToBounds = [rec[@"mtb"] boolValue];
                v.layer.borderWidth = [rec[@"bw"] doubleValue];
                v.layer.shadowOpacity = [rec[@"so"] floatValue];
                id bg = rec[@"bg"];
                v.backgroundColor = (bg == [NSNull null]) ? nil : (UIColor *)bg;
                id lbg = rec[@"lbg"];
                v.layer.backgroundColor = (lbg == [NSNull null] || !lbg) ? NULL : ((UIColor *)lbg).CGColor;
            } @catch (NSException *e) { (void)e; }
        }
        AM27M7StopVideo(st);
        UIView *qov = st[@"queueOverlay"];
        if (qov) { [qov removeFromSuperview]; st[@"queueOverlay"] = nil; }
        for (UIView *hv in st[@"queueArtifactViews"]) { hv.layer.hidden = NO; hv.layer.opacity = 1.0; }
        st[@"queueArtifactViews"] = nil;
        for (CALayer *hl in st[@"queueArtifactLayers"]) hl.hidden = NO;
        st[@"queueArtifactLayers"] = nil;
        UIView *cover = st[@"cover"];
        if (cover) {
            [cover.layer removeAllAnimations];
            [cover removeFromSuperview];
        }
        // Restore artwork layer we neutralized behind the overlay.
        UIView *art0 = st[@"art"];
        if (art0) {
            [CATransaction begin]; [CATransaction setDisableActions:YES];
            art0.layer.transform = CATransform3DIdentity;
            id om = st[@"origMask"];
            art0.layer.mask = (om == nil || om == [NSNull null]) ? nil : (CALayer *)om;
            [CATransaction commit];
        }
        for (UIView *hv in st[@"layerHiddenViews"]) { hv.layer.hidden = NO; hv.layer.opacity = 1.0; }
        st[@"layerHiddenViews"] = nil;
        NSTimer *timer = st[@"timer"];
        if ([timer isKindOfClass:[NSTimer class]]) [timer invalidate];
        st[@"timer"] = nil;
        NSArray<UIView *> *zViews = st[@"zViews"];
        NSArray<NSNumber *> *zVals = st[@"zVals"];
        for (NSUInteger zi = 0; zi < zViews.count && zi < zVals.count; zi++) {
            zViews[zi].layer.zPosition = [zVals[zi] doubleValue];
        }
        UIView *backdrop = st[@"backdrop"];
        [backdrop removeFromSuperview];
        UIView *scrim = st[@"scrim"];
        [scrim removeFromSuperview];
        UIView *vv = st[@"videoView"];
        if (vv) {
            id origSuper = st[@"videoOrigSuper"];
            if (origSuper && origSuper != [NSNull null] && [(UIView *)origSuper window]) {
                [vv removeFromSuperview];
                NSString *fr = st[@"videoOrigFrame"];
                if (fr) vv.frame = CGRectFromString(fr);
                [(UIView *)origSuper addSubview:vv];
            }
        }
        UIView *root = vc.view;
        if (root) {
            id bg = st[@"rootBg"];
            if (bg) root.backgroundColor = (bg == [NSNull null]) ? nil : (UIColor *)bg;
            id lbg = st[@"rootLayerBg"];
            if (lbg) root.layer.backgroundColor = (lbg == [NSNull null]) ? NULL : ((UIColor *)lbg).CGColor;
        }
        objc_setAssociatedObject(vc, &kAM27M6StateKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        AM27Log(@"M7 player layout restored on %@", NSStringFromClass([vc class]));
    } @catch (NSException *e) { AM27LogException(@"M7ControlsTeardown", e); }
}

static BOOL AM27M7ViewIsVisibleInWindow(UIView *v, CGRect *rectInRoot, UIView *root) {
    if (!v || !v.window || v.hidden || v.alpha < 0.05) return NO;
    CGRect b = v.bounds;
    if (b.size.width < 80.0 || b.size.height < 120.0) return NO;
    if (v.window != root.window) return NO;
    CGRect r = [v convertRect:b toView:root];
    if (r.size.width < 80.0 || r.size.height < 120.0) return NO;
    CGRect inter = CGRectIntersection(r, root.bounds);
    if (CGRectIsNull(inter) || inter.size.width < 100.0 || inter.size.height < 150.0) return NO;
    if (rectInRoot) *rectInRoot = inter;
    return YES;
}

static UIView *AM27M7FindPanelView(UIViewController *vc, NSString *classNeedle, UIView *root, CGRect *outRect) {
    NSMutableArray<UIViewController *> *stack = [NSMutableArray array];
    if (vc) [stack addObject:vc];
    @try {
        for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if (![scene isKindOfClass:[UIWindowScene class]]) continue;
            for (UIWindow *w in ((UIWindowScene *)scene).windows) {
                if (w.rootViewController) [stack addObject:w.rootViewController];
            }
        }
    } @catch (NSException *e) { (void)e; }
    NSMutableSet *seen = [NSMutableSet set];
    NSUInteger idx = 0, guard = 0;
    while (idx < stack.count && guard++ < 600) {
        UIViewController *c = stack[idx++];
        NSNumber *pk = @((uintptr_t)(__bridge void *)c);
        if ([seen containsObject:pk]) continue;
        [seen addObject:pk];
        NSString *cn = NSStringFromClass([c class]);
        if ([cn containsString:classNeedle] && c.isViewLoaded) {
            CGRect r = CGRectZero;
            if (AM27M7ViewIsVisibleInWindow(c.view, &r, root)) {
                if (outRect) *outRect = r;
                return c.view;
            }
        }
        for (UIViewController *ch in c.childViewControllers) [stack addObject:ch];
        if (c.presentedViewController) [stack addObject:c.presentedViewController];
    }
    return nil;
}

static CGFloat AM27M7TransportCenterX(UIViewController *vc, UIView *root) {
    UIView *found = nil;
    @try {
        id tv = [vc valueForKey:@"transportControlsStackView"];
        if ([tv isKindOfClass:[UIView class]]) found = (UIView *)tv;
    } @catch (NSException *e) { found = nil; }
    if (!found && vc.isViewLoaded) {
        NSMutableArray<UIView *> *q = [NSMutableArray arrayWithObject:vc.view];
        NSUInteger i = 0, g = 0;
        while (i < q.count && g++ < 1200 && !found) {
            UIView *v = q[i++];
            NSString *cn = NSStringFromClass([v class]);
            if ([cn containsString:@"TransportControlStackView"] && v.bounds.size.width > 80.0) { found = v; break; }
            for (UIView *c in v.subviews) [q addObject:c];
        }
    }
    if (found) {
        CGPoint p = [found convertPoint:CGPointMake(found.bounds.size.width * 0.5, found.bounds.size.height * 0.5) toView:root];
        if (isfinite(p.x) && p.x > 0.0 && p.x < root.bounds.size.width) return p.x;
    }
    return root.bounds.size.width * 0.5;
}

static BOOL AM27M7ViewInsideCell(UIView *v, UIView *stop) {
    UIView *p = v;
    while (p && p != stop) {
        if ([p isKindOfClass:[UICollectionViewCell class]] || [p isKindOfClass:[UITableViewCell class]]) return YES;
        p = p.superview;
    }
    return NO;
}

static void AM27M7HideQueueBottomArtifacts(UIView *qv, NSMutableDictionary *st) {
    if (!qv || !st) return;
    NSMutableArray *hiddenViews = st[@"queueArtifactViews"];
    if (!hiddenViews) { hiddenViews = [NSMutableArray array]; st[@"queueArtifactViews"] = hiddenViews; }
    NSMutableArray *stack = [NSMutableArray arrayWithObject:qv];
    while (stack.count) {
        UIView *v = [stack lastObject];
        [stack removeLastObject];
        for (UIView *c in v.subviews) {
            if ([c isKindOfClass:[UICollectionViewCell class]] || [c isKindOfClass:[UITableViewCell class]]) continue;
            if (!AM27M7ViewInsideCell(c, qv)) {
                CGRect r = [c convertRect:c.bounds toView:qv];
                CGFloat W = qv.bounds.size.width, H = qv.bounds.size.height;
                BOOL nearBottom = CGRectGetMaxY(r) > H * 0.72;
                BOOL nearSide = (CGRectGetMinX(r) < W * 0.13) || (CGRectGetMaxX(r) > W * 0.87);
                BOOL sizeOK = (r.size.width >= 16.0 && r.size.width <= 100.0 && r.size.height >= 28.0 && r.size.height <= 170.0);
                NSString *cn = NSStringFromClass([c class]);
                BOOL generic = ![c isKindOfClass:[UICollectionView class]] && ![c isKindOfClass:[UIScrollView class]] &&
                               ![cn containsString:@"Cell"] && ![cn containsString:@"Image"] && ![cn containsString:@"Label"];
                if (nearBottom && nearSide && sizeOK && generic && c.alpha > 0.01) {
                    if (![hiddenViews containsObject:c]) [hiddenViews addObject:c];
                    c.layer.hidden = YES;
                    c.layer.opacity = 0.0;
                }
            }
            [stack addObject:c];
        }
    }
    NSMutableArray *hiddenLayers = st[@"queueArtifactLayers"];
    if (!hiddenLayers) { hiddenLayers = [NSMutableArray array]; st[@"queueArtifactLayers"] = hiddenLayers; }
    NSMutableArray *lstack = [NSMutableArray arrayWithObject:qv.layer];
    while (lstack.count) {
        CALayer *l = [lstack lastObject];
        [lstack removeLastObject];
        for (CALayer *sub in [l.sublayers copy]) {
            if ([sub isKindOfClass:[CAGradientLayer class]]) {
                CGRect r = [qv.layer convertRect:sub.bounds fromLayer:sub];
                CGFloat W = qv.bounds.size.width, H = qv.bounds.size.height;
                BOOL nearBottom = CGRectGetMaxY(r) > H * 0.72;
                BOOL nearSide = (CGRectGetMinX(r) < W * 0.13) || (CGRectGetMaxX(r) > W * 0.87);
                BOOL sizeOK = (r.size.width >= 16.0 && r.size.width <= 100.0 && r.size.height >= 28.0 && r.size.height <= 170.0);
                NSString *nm = sub.name ?: @"";
                if (nearBottom && nearSide && sizeOK && ![nm containsString:@"AM27M7"] && !sub.hidden) {
                    if (![hiddenLayers containsObject:sub]) [hiddenLayers addObject:sub];
                    sub.hidden = YES;
                }
            }
            [lstack addObject:sub];
        }
    }
}

static void AM27M7UpdateQueueBottomOverlay(CGRect queueRect, UIView *root, NSMutableDictionary *st) {
    if (!root || !st) return;
    UIView *ov = st[@"queueOverlay"];
    if (CGRectIsNull(queueRect) || queueRect.size.width < 80.0 || queueRect.size.height < 120.0) {
        if (ov) { [ov removeFromSuperview]; st[@"queueOverlay"] = nil; }
        return;
    }
    UIWindow *win = root.window;
    if (!win) return;
    if (!ov || ov.superview != win) {
        [ov removeFromSuperview];
        ov = [[UIView alloc] initWithFrame:CGRectZero];
        ov.userInteractionEnabled = NO;
        ov.backgroundColor = [UIColor clearColor];
        CAGradientLayer *gl = [CAGradientLayer layer];
        gl.name = @"AM27M7QueueOverlayGradient";
        gl.startPoint = CGPointMake(0.5, 0.0);
        gl.endPoint = CGPointMake(0.5, 1.0);
        gl.colors = @[
            (id)[UIColor colorWithWhite:0.0 alpha:0.0].CGColor,
            (id)[UIColor colorWithWhite:0.0 alpha:0.0].CGColor,
            (id)[UIColor colorWithWhite:0.0 alpha:0.18].CGColor,
            (id)[UIColor colorWithWhite:0.0 alpha:0.72].CGColor,
            (id)[UIColor colorWithWhite:0.0 alpha:1.0].CGColor,
            (id)[UIColor colorWithWhite:0.0 alpha:1.0].CGColor,
        ];
        gl.locations = @[@0.0, @0.58, @0.68, @0.77, @0.83, @1.0];
        [ov.layer addSublayer:gl];
        [win addSubview:ov];
        st[@"queueOverlay"] = ov;
    }
    CGRect qr = [root convertRect:queueRect toView:win];
    CGRect rootWin = [root convertRect:root.bounds toView:win];
    CGFloat bottom = MAX(CGRectGetMaxY(qr), CGRectGetMaxY(rootWin));
    if (bottom > CGRectGetMaxY(qr)) qr.size.height = bottom - qr.origin.y;
    ov.frame = qr;
    ov.layer.zPosition = 10000.0;
    [win bringSubviewToFront:ov];
    for (CALayer *l in ov.layer.sublayers) {
        if ([l.name isEqualToString:@"AM27M7QueueOverlayGradient"]) {
            [CATransaction begin]; [CATransaction setDisableActions:YES];
            l.frame = ov.bounds;
            [CATransaction commit];
            break;
        }
    }
}

static UIImage *AM27M7ExtendedFullscreenImage(UIImage *img, CGSize screen) {
    (void)screen;
    // Seamless full-screen cover: let the image view aspect-fill the whole screen (no side paste/seam).
    return img;
}

static NSString *AM27M7StoreIDFromSong(id song) {
    if (!song) return nil;
    NSArray *idsObjs = @[];
    @try { id ids = [song valueForKey:@"identifiers"]; if (ids) idsObjs = @[ids]; } @catch (NSException *e) { (void)e; }
    @try {
        id album = [song valueForKey:@"album"];
        id aids = album ? [album valueForKey:@"identifiers"] : nil;
        if (aids) idsObjs = [idsObjs arrayByAddingObject:aids];
    } @catch (NSException *e) { (void)e; }
    for (id ids in idsObjs) {
        for (NSString *k in @[@"storeAdamID", @"adamID", @"subscriptionAdamID", @"purchasedAdamID"]) {
            @try {
                id v = [ids valueForKey:k];
                long long n = [v longLongValue];
                if (n > 0) return [NSString stringWithFormat:@"%lld", n];
            } @catch (NSException *e) { (void)e; }
        }
    }
    return nil;
}

static UIImage *AM27M7ImageFromRepresentation(id rep) {
    if (!rep) return nil;
    if ([rep isKindOfClass:[UIImage class]]) return rep;
    @try {
        id im = [rep valueForKey:@"image"];
        if ([im isKindOfClass:[UIImage class]]) return im;
    } @catch (NSException *e) { (void)e; }
    return nil;
}

static void AM27M7FetchITunesHiRes(NSString *storeID, void (^done)(UIImage *)) {
    if (!storeID.length) { done(nil); return; }
    NSString *lookupStr = [NSString stringWithFormat:@"https://itunes.apple.com/lookup?id=%@&entity=song&country=us", storeID];
    NSURL *lookupURL = [NSURL URLWithString:lookupStr];
    if (!lookupURL) { done(nil); return; }
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:lookupURL];
    req.timeoutInterval = 12.0;
    [[[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        (void)resp; (void)err;
        if (!data) { done(nil); return; }
        NSString *artURL = nil;
        @try {
            id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
            if ([obj isKindOfClass:[NSDictionary class]]) {
                id results = ((NSDictionary *)obj)[@"results"];
                if ([results isKindOfClass:[NSArray class]]) {
                    for (id it in (NSArray *)results) {
                        if (![it isKindOfClass:[NSDictionary class]]) continue;
                        NSString *u = ((NSDictionary *)it)[@"artworkUrl100"];
                        if ([u isKindOfClass:[NSString class]] && u.length > 10) { artURL = u; break; }
                    }
                }
            }
        } @catch (NSException *e) { artURL = nil; }
        if (!artURL) { done(nil); return; }
        NSString *hi = artURL;
        if ([hi rangeOfString:@"100x100bb"].location != NSNotFound) {
            hi = [hi stringByReplacingOccurrencesOfString:@"100x100bb" withString:@"3000x3000bb"];
        } else {
            // Generic replacement of the trailing NxN crop spec with the largest source variant.
            NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:@"[0-9]+x[0-9]+bb" options:0 error:nil];
            hi = [re stringByReplacingMatchesInString:hi options:0 range:NSMakeRange(0, hi.length) withTemplate:@"3000x3000bb"];
        }
        NSURL *imgURL = [NSURL URLWithString:hi];
        if (!imgURL) { done(nil); return; }
        NSMutableURLRequest *ireq = [NSMutableURLRequest requestWithURL:imgURL];
        ireq.timeoutInterval = 20.0;
        [[[NSURLSession sharedSession] dataTaskWithRequest:ireq completionHandler:^(NSData *idata, NSURLResponse *iresp, NSError *ierr) {
            (void)iresp; (void)ierr;
            UIImage *im = idata ? [UIImage imageWithData:idata] : nil;
            done(im);
        }] resume];
    }] resume];
}

static NSString *AM27M7SongKey(id song) {
    if (!song) return @"none";
    NSString *sid = AM27M7StoreIDFromSong(song);
    if (sid.length) return [@"id:" stringByAppendingString:sid];
    NSString *title = @"", *artist = @"";
    @try { id t = [song valueForKey:@"title"]; if ([t isKindOfClass:[NSString class]]) title = t; } @catch (NSException *e) { (void)e; }
    @try {
        id ar = [song valueForKey:@"artist"];
        id nm = [ar valueForKey:@"name"];
        if ([nm isKindOfClass:[NSString class]]) artist = nm;
    } @catch (NSException *e) { (void)e; }
    if (title.length || artist.length) return [NSString stringWithFormat:@"txt:%@|%@", artist, title];
    return [NSString stringWithFormat:@"ptr-%p", (__bridge void *)song];
}

// v0.9.29: iOS 16 Now Playing never populates Artwork.Component._internalVideoCatalog,
// so MPArtworkCatalog has no video representation to hand out. The same Motion Artwork
// HLS stream that the native Music app / album page uses is included in the public
// Apple Music album page as <amp-ambient-video src="...m3u8">. We resolve it from the
// current song's store / album metadata and play it muted in our transparent stage.
// Network and parsing always run off the main thread; failures leave the static cover.

static NSCache *gAM27MotionURLCache = nil;
static dispatch_once_t gAM27MotionCacheOnce;

static NSString *AM27M7AlbumStoreIDFromSong(id song) {
    if (!song) return nil;
    @try {
        id album = [song valueForKey:@"album"];
        id ids = album ? [album valueForKey:@"identifiers"] : nil;
        if (ids) {
            for (NSString *k in @[@"storeAdamID", @"adamID", @"subscriptionAdamID", @"purchasedAdamID"]) {
                @try {
                    id v = [ids valueForKey:k];
                    long long n = [v longLongValue];
                    if (n > 0) return [NSString stringWithFormat:@"%lld", n];
                } @catch (NSException *e) { (void)e; }
            }
        }
    } @catch (NSException *e) { (void)e; }
    return nil;
}

static NSString *AM27M7SongStringField(id song, NSArray<NSString *> *keys) {
    if (!song) return nil;
    for (NSString *k in keys) {
        @try {
            id v = [song valueForKey:k];
            if ([v isKindOfClass:[NSString class]] && ((NSString *)v).length) return (NSString *)v;
        } @catch (NSException *e) { (void)e; }
    }
    return nil;
}

static NSString *AM27M7SongArtistName(id song) {
    if (!song) return nil;
    @try {
        id ar = [song valueForKey:@"artist"];
        if ([ar isKindOfClass:[NSString class]]) return (NSString *)ar;
        if (ar) {
            id nm = [ar valueForKey:@"name"];
            if ([nm isKindOfClass:[NSString class]] && ((NSString *)nm).length) return (NSString *)nm;
        }
    } @catch (NSException *e) { (void)e; }
    return AM27M7SongStringField(song, @[@"artistName"]);
}

static NSString *AM27M7SongAlbumTitle(id song) {
    if (!song) return nil;
    @try {
        id album = [song valueForKey:@"album"];
        if (album) {
            id t = [album valueForKey:@"title"];
            if ([t isKindOfClass:[NSString class]] && ((NSString *)t).length) return (NSString *)t;
        }
    } @catch (NSException *e) { (void)e; }
    return AM27M7SongStringField(song, @[@"albumTitle"]);
}

static NSData *AM27M7HTTPGetData(NSURL *url, NSTimeInterval timeout) {
    if (!url) return nil;
    NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    cfg.timeoutIntervalForRequest = timeout;
    cfg.timeoutIntervalForResource = timeout + 3.0;
    cfg.HTTPAdditionalHeaders = @{
        @"User-Agent": @"Mozilla/5.0 (iPad; CPU OS 16_4 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.4 Mobile/15E148 Safari/604.1",
        @"Accept-Language": @"zh-CN,zh;q=0.9",
    };
    NSURLSession *session = [NSURLSession sessionWithConfiguration:cfg];
    __block NSData *result = nil;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    NSURLSessionDataTask *task = [session dataTaskWithURL:url completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        (void)resp; (void)err;
        result = data;
        dispatch_semaphore_signal(sem);
    }];
    [task resume];
    dispatch_time_t wait = dispatch_time(DISPATCH_TIME_NOW, (int64_t)((timeout + 2.0) * NSEC_PER_SEC));
    if (dispatch_semaphore_wait(sem, wait) != 0) {
        [task cancel];
        [session invalidateAndCancel];
        return nil;
    }
    [session finishTasksAndInvalidate];
    return result;
}

static NSString *AM27M7ExtractAmbientVideoURL(NSString *html) {
    if (!html.length) return nil;
    NSRange r = [html rangeOfString:@"<amp-ambient-video" options:NSLiteralSearch];
    if (r.location == NSNotFound) return nil;
    NSUInteger start = r.location;
    NSUInteger end = MIN(html.length, start + 1400);
    NSString *tag = [html substringWithRange:NSMakeRange(start, end - start)];
    NSRange sr = [tag rangeOfString:@"src=\""];
    if (sr.location == NSNotFound) return nil;
    NSUInteger s = NSMaxRange(sr);
    NSRange er = [tag rangeOfString:@"\"" options:0 range:NSMakeRange(s, tag.length - s)];
    if (er.location == NSNotFound) return nil;
    NSString *u = [tag substringWithRange:NSMakeRange(s, er.location - s)];
    u = [u stringByReplacingOccurrencesOfString:@"&amp;" withString:@"&"];
    if ([u hasPrefix:@"https://"] && [u rangeOfString:@".m3u8"].location != NSNotFound) return u;
    return nil;
}

static NSString *AM27M7SelectHLSVariant(NSString *master, NSURL *masterURL) {
    if (!master.length) return nil;
    NSArray<NSString *> *lines = [master componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]];
    NSString *best = nil;
    NSInteger bestScore = -1;
    for (NSUInteger i = 0; i + 1 < lines.count; i++) {
        NSString *line = [lines[i] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (![line hasPrefix:@"#EXT-X-STREAM-INF"]) continue;
        NSUInteger j = i + 1;
        NSString *uri = nil;
        while (j < lines.count) {
            NSString *cand = [lines[j] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (cand.length && ![cand hasPrefix:@"#"]) { uri = cand; break; }
            j++;
        }
        if (!uri.length) continue;
        BOOL avc = [line rangeOfString:@"avc1" options:NSCaseInsensitiveSearch].location != NSNotFound;
        NSInteger res = 0;
        NSRange rr = [line rangeOfString:@"RESOLUTION="];
        if (rr.location != NSNotFound) {
            NSString *tail = [line substringFromIndex:NSMaxRange(rr)];
            NSRange xr = [tail rangeOfString:@"x"];
            if (xr.location != NSNotFound) res = [[tail substringToIndex:xr.location] integerValue];
        }
        NSInteger score = avc ? 60 : 20;
        if (res >= 1000 && res <= 1080) score += 100;
        else if (res >= 900) score += 90;
        else if (res >= 700) score += 70;
        else if (res >= 480) score += 50;
        else if (res > 0) score += 20;
        if ([line rangeOfString:@"hvc1" options:NSCaseInsensitiveSearch].location != NSNotFound && !avc) score -= 5;
        if (score > bestScore) {
            bestScore = score;
            NSURL *abs = [NSURL URLWithString:uri relativeToURL:masterURL];
            best = abs.absoluteString ?: uri;
        }
    }
    if (!best.length) return nil;
    return best;
}

static NSString *AM27M7PercentEncode(NSString *s) {
    if (!s.length) return @"";
    NSMutableCharacterSet *allowed = [[NSCharacterSet alphanumericCharacterSet] mutableCopy];
    [allowed addCharactersInString:@"-._~"];
    return [s stringByAddingPercentEncodingWithAllowedCharacters:allowed] ?: @"";
}

static NSString *AM27M7CollectionIDFromLookup(NSDictionary *json) {
    if (![json isKindOfClass:[NSDictionary class]]) return nil;
    id results = ((NSDictionary *)json)[@"results"];
    if (![results isKindOfClass:[NSArray class]]) return nil;
    for (id it in (NSArray *)results) {
        if (![it isKindOfClass:[NSDictionary class]]) continue;
        id cid = ((NSDictionary *)it)[@"collectionId"];
        if ([cid isKindOfClass:[NSNumber class]] || [cid isKindOfClass:[NSString class]]) {
            long long n = [cid longLongValue];
            if (n > 0) return [NSString stringWithFormat:@"%lld", n];
        }
    }
    return nil;
}

static NSString *AM27M7ResolveMotionHLS(NSString *albumID, NSString *songID, NSString *title, NSString *artist, NSString *albumTitle) {
    (void)albumTitle;
    if (!albumID.length && songID.length) {
        NSURL *lookupURL = [NSURL URLWithString:[NSString stringWithFormat:@"https://itunes.apple.com/lookup?id=%@&entity=song&country=us", songID]];
        NSData *d = AM27M7HTTPGetData(lookupURL, 7.0);
        if (d.length) {
            id json = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
            albumID = AM27M7CollectionIDFromLookup(json);
        }
    }
    if (!albumID.length && title.length) {
        NSString *term = [NSString stringWithFormat:@"%@ %@", artist ?: @"", title];
        NSURL *searchURL = [NSURL URLWithString:[NSString stringWithFormat:@"https://itunes.apple.com/search?term=%@&entity=song&limit=6&country=us",
                                                 AM27M7PercentEncode(term)]];
        NSData *d = AM27M7HTTPGetData(searchURL, 7.0);
        if (d.length) {
            id json = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
            if ([json isKindOfClass:[NSDictionary class]]) {
                id results = ((NSDictionary *)json)[@"results"];
                if ([results isKindOfClass:[NSArray class]]) {
                    for (id it in (NSArray *)results) {
                        if (![it isKindOfClass:[NSDictionary class]]) continue;
                        NSString *tn = ((NSDictionary *)it)[@"trackName"] ?: @"";
                        NSString *an = ((NSDictionary *)it)[@"artistName"] ?: @"";
                        if (![tn isKindOfClass:[NSString class]]) tn = @"";
                        if (![an isKindOfClass:[NSString class]]) an = @"";
                        BOOL titleOK = [tn caseInsensitiveCompare:title] == NSOrderedSame ||
                                       [tn.lowercaseString containsString:title.lowercaseString] ||
                                       [title.lowercaseString containsString:tn.lowercaseString];
                        BOOL artistOK = !artist.length || !an.length ||
                                        [an.lowercaseString containsString:artist.lowercaseString] ||
                                        [artist.lowercaseString containsString:an.lowercaseString];
                        if (!titleOK || !artistOK) continue;
                        id cid = ((NSDictionary *)it)[@"collectionId"];
                        long long n = [cid longLongValue];
                        if (n > 0) { albumID = [NSString stringWithFormat:@"%lld", n]; break; }
                    }
                }
            }
        }
    }
    if (!albumID.length) return nil;
    NSURL *pageURL = [NSURL URLWithString:[NSString stringWithFormat:@"https://music.apple.com/cn/album/%@", albumID]];
    NSData *pageData = AM27M7HTTPGetData(pageURL, 8.0);
    if (!pageData.length) return nil;
    NSString *html = [[NSString alloc] initWithData:pageData encoding:NSUTF8StringEncoding];
    if (!html.length) html = [[NSString alloc] initWithData:pageData encoding:NSISOLatin1StringEncoding];
    NSString *masterURLString = AM27M7ExtractAmbientVideoURL(html);
    if (!masterURLString.length) return nil;
    NSURL *masterURL = [NSURL URLWithString:masterURLString];
    if (!masterURL) return nil;
    NSData *mData = AM27M7HTTPGetData(masterURL, 6.0);
    if (mData.length) {
        NSString *master = [[NSString alloc] initWithData:mData encoding:NSUTF8StringEncoding];
        NSString *variant = AM27M7SelectHLSVariant(master, masterURL);
        if (variant.length) return variant;
    }
    return masterURLString;
}

static void AM27M7StartMotionHLS(NSURL *url, UIView *container, NSMutableDictionary *st, id songKey, NSString *keyString) {
    if (!url || !container || !st) return;
    if ([st[@"nativeVideoActive"] boolValue]) return;
    UIView *vh = st[@"videoHost"];
    if ([vh isKindOfClass:[UIView class]] && vh.window) return;
    if (!container.window) return;
    st[@"videoKey"] = keyString ?: @"";
    st[@"videoSong"] = songKey ?: (id)[NSNull null];
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url options:nil];
    AM27M7StartCatalogVideo(asset, container, st);
    // AM27M7StartCatalogVideo calls AM27M7StopVideo internally; mark HLS ownership after it.
    if ([st[@"videoHost"] isKindOfClass:[UIView class]]) {
        st[@"hlsActive"] = @YES;
        st[@"hlsKey"] = keyString;
        st[@"videoSong"] = songKey ?: (id)[NSNull null];
        AM27Log(@"M7 hls: motion cover started key=%@ url=%@", keyString ?: @"?", url.absoluteString);
    }
}

static void AM27M7RequestHLSVideo(UIViewController *vc, UIView *container, NSMutableDictionary *st) {
    if (!vc || !container || !st) return;
    if (![NSThread isMainThread]) {
        __weak UIViewController *wvc = vc; __weak UIView *wc = container; __weak NSMutableDictionary *wst = st;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (wvc && wc && wst) AM27M7RequestHLSVideo(wvc, wc, wst);
        });
        return;
    }
    @try {
        if ([st[@"nativeVideoActive"] boolValue]) return;
        UIView *vh = st[@"videoHost"];
        if ([vh isKindOfClass:[UIView class]] && vh.window) return;
        NSTimeInterval now = [NSDate date].timeIntervalSince1970;
        if ([st[@"hlsCooldownUntil"] doubleValue] > now) return;
        if (st[@"hlsBusy"]) return;
        id song = AM27M7CurrentSong(vc);
        if (!song) return;
        NSString *key = AM27M7SongKey(song);
        if (!key.length || [key isEqualToString:@"none"]) return;
        NSString *albumID = AM27M7AlbumStoreIDFromSong(song);
        NSString *songID = AM27M7StoreIDFromSong(song);
        NSString *title = AM27M7SongStringField(song, @[@"title"]) ?: @"";
        NSString *artist = AM27M7SongArtistName(song) ?: @"";
        NSString *albumTitle = AM27M7SongAlbumTitle(song) ?: @"";
        if (!albumID.length && !songID.length && !title.length) return;

        dispatch_once(&gAM27MotionCacheOnce, ^{
            gAM27MotionURLCache = [[NSCache alloc] init];
            gAM27MotionURLCache.countLimit = 64;
        });
        NSString *cached = [gAM27MotionURLCache objectForKey:key];
        if ([cached isKindOfClass:[NSString class]] && cached.length) {
            AM27M7StartMotionHLS([NSURL URLWithString:cached], container, st, song, key);
            return;
        }
        st[@"hlsBusy"] = @YES;
        st[@"hlsKey"] = key;
        __weak UIView *wcontainer = container;
        __weak NSMutableDictionary *wst = st;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            NSString *variant = AM27M7ResolveMotionHLS(albumID, songID, title, artist, albumTitle);
            if (variant.length) [gAM27MotionURLCache setObject:variant forKey:key];
            dispatch_async(dispatch_get_main_queue(), ^{
                NSMutableDictionary *sst = wst;
                UIView *c = wcontainer;
                if (!sst) return;
                sst[@"hlsBusy"] = nil;
                if (![sst[@"hlsKey"] isEqualToString:key]) return;
                if (!variant.length) {
                    sst[@"hlsCooldownUntil"] = @([NSDate date].timeIntervalSince1970 + 20.0);
                    AM27Log(@"M7 hls: no motion artwork album=%@ song=%@ title=%@", albumID ?: @"nil", songID ?: @"nil", title ?: @"");
                    return;
                }
                if (!c || !c.window) return;
                if ([sst[@"nativeVideoActive"] boolValue]) return;
                UIView *host = sst[@"videoHost"];
                if ([host isKindOfClass:[UIView class]] && host.window) return;
                AM27M7StartMotionHLS([NSURL URLWithString:variant], c, sst, song, key);
            });
        });
    } @catch (NSException *e) { st[@"hlsBusy"] = nil; AM27LogException(@"M7HLS", e); }
}

static void AM27M7EnsureHiResArtwork(UIViewController *vc, NSMutableDictionary *st, id song, UIImage *nativeImg) {
    if (!vc || !st) return;
    NSString *sid = AM27M7StoreIDFromSong(song);
    NSString *key = AM27M7SongKey(song);
    if ([st[@"hiresImage"] isKindOfClass:[UIImage class]]) return;
    if ([st[@"hiresPending"] isKindOfClass:[NSString class]] && [st[@"hiresPending"] isEqualToString:key]) return;
    if (!song && !nativeImg) return;
    st[@"hiresKey"] = key;
    st[@"hiresPending"] = key;
    if (song) st[@"songs"] = @[song];
    id cat = nil;
    @try {
        SEL asel = NSSelectorFromString(@"artworkCatalog");
        if ([song respondsToSelector:asel]) cat = ((id(*)(id,SEL))objc_msgSend)(song, asel);
    } @catch (NSException *e) { cat = nil; }
    NSUInteger nativeW = (NSUInteger)nativeImg.size.width;
    AM27Log(@"M7 hires: request song=%@ storeID=%@ native=%.0f", song ? NSStringFromClass([song class]) : @"nil", sid ?: @"nil", (double)nativeImg.size.width);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        __weak UIViewController *wvc = vc;
        void (^finish)(UIImage *, NSString *) = ^(UIImage *im, NSString *src) {
            dispatch_async(dispatch_get_main_queue(), ^{
                NSMutableDictionary *sst = st;
                UIViewController *svc = wvc;
                if (!sst) return;
                sst[@"hiresPending"] = nil;
                if (!im || im.size.width < 300.0) {
                    AM27Log(@"M7 hires: failed src=%@", src);
                    return;
                }
                if (im.size.width * im.scale < nativeW * 1.05 && nativeW > 0) {
                    AM27Log(@"M7 hires: not larger src=%@ %.0fx%.0f native=%.0f", src, (double)(im.size.width * im.scale), (double)(im.size.height * im.scale), (double)nativeW);
                    return;
                }
                sst[@"hiresImage"] = im;
                AM27Log(@"M7 hires: got %@ %.0fx%.0f (native=%.0f)", src, (double)(im.size.width * im.scale), (double)(im.size.height * im.scale), (double)nativeW);
                if (svc && svc.isViewLoaded && svc.view.window) {
                    @try { AM27M6ControlsApply(svc); } @catch (NSException *e) { (void)e; }
                }
            });
        };
        void (^tryCatalog)(void) = ^{
            if (!cat) { finish(nil, @"none"); return; }
            @try {
                SEL ksel = NSSelectorFromString(@"setRepresentationKinds:");
                if ([cat respondsToSelector:ksel]) ((void(*)(id,SEL,unsigned long long))objc_msgSend)(cat, ksel, 1ULL);
                SEL fsel = NSSelectorFromString(@"setFittingSize:");
                if ([cat respondsToSelector:fsel]) ((void(*)(id,SEL,CGSize))objc_msgSend)(cat, fsel, CGSizeMake(3000.0, 3000.0));
                SEL ssel = NSSelectorFromString(@"setDestinationScale:");
                if ([cat respondsToSelector:ssel]) ((void(*)(id,SEL,double))objc_msgSend)(cat, ssel, 1.0);
                SEL rsel = NSSelectorFromString(@"requestImageWithCompletionHandler:");
                if ([cat respondsToSelector:rsel]) {
                    ((void(*)(id,SEL,id))objc_msgSend)(cat, rsel, ^(id rep) {
                        UIImage *im = AM27M7ImageFromRepresentation(rep);
                        finish(im, @"catalog");
                    });
                } else {
                    finish(nil, @"catalog-nosel");
                }
            } @catch (NSException *e) { finish(nil, @"catalog-ex"); }
        };
        if (sid.length) {
            AM27M7FetchITunesHiRes(sid, ^(UIImage *im) {
                if (im) finish(im, @"itunes");
                else tryCatalog();
            });
        } else {
            tryCatalog();
        }
    });
}

static void AM27M6ControlsApply(UIViewController *vc) {
    if (gAM27M6InApply) return;
    if (!vc || !vc.isViewLoaded) return;
    gAM27M6InApply = YES;
    @try {
        AM27Settings *s = AM27Settings.shared;
        UIView *root = vc.view;
        UIWindow *win = root.window;
        CGRect sb = win ? win.bounds : root.bounds;
        BOOL landscape = sb.size.width > sb.size.height * 1.12 && sb.size.width >= 600.0;
        if (!(s.enabled && !s.safeMode && s.lyricsLandscapeEnabled) || !win || !landscape) {
            AM27M6ControlsTeardown(vc);
            return;
        }
        NSMutableDictionary *st = objc_getAssociatedObject(vc, &kAM27M6StateKey);
        UIView *art = nil;
        if (st[@"art"] && ((UIView *)st[@"art"]).window && ((UIView *)st[@"art"]).superview) {
            art = st[@"art"];
        } else {
            art = AM27M7ArtContainer(vc);
        }
        if (!art) return;
        if (!st) {
            NSMutableDictionary *m = [NSMutableDictionary dictionary];
            m[@"art"] = art;
            m[@"touched"] = [NSMutableSet set];
            m[@"records"] = [NSMutableArray array];
            CALayer *origMask = art.layer.mask;
            m[@"origMask"] = origMask ?: (id)[NSNull null];
            m[@"rootBg"] = root.backgroundColor ?: (id)[NSNull null];
            CGColorRef rootLbg = root.layer.backgroundColor;
            UIColor *rootLbgColor = nil;
            if (rootLbg) { @try { rootLbgColor = [UIColor colorWithCGColor:rootLbg]; } @catch (NSException *e) { rootLbgColor = nil; } }
            m[@"rootLayerBg"] = rootLbgColor ?: (id)[NSNull null];
            objc_setAssociatedObject(vc, &kAM27M6StateKey, m, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            st = m;
            root.backgroundColor = [UIColor clearColor];
            root.layer.backgroundColor = [UIColor clearColor].CGColor;
            // Native full-screen ambience layer at the bottom of the controls stack.
            AM27M7BackdropView *bd = [[AM27M7BackdropView alloc] initWithFrame:root.bounds];
            bd.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
            [root insertSubview:bd atIndex:0];
            st[@"backdrop"] = bd;
        } else if (st[@"art"] != art) {
            // Native rebuilt the artwork view: drop our transform/mask from the old one, keep backdrop.
            UIView *old = st[@"art"];
            if (old) {
                [CATransaction begin]; [CATransaction setDisableActions:YES];
                old.layer.transform = CATransform3DIdentity;
                id om = st[@"origMask"];
                @try { old.layer.mask = (om == nil || om == [NSNull null]) ? nil : (CALayer *)om; } @catch (NSException *e) { (void)e; }
                [CATransaction commit];
                NSArray<NSDictionary *> *records = st[@"records"];
                for (NSDictionary *rec in records) {
                    UIView *v = rec[@"v"];
                    if (!v || v == old) continue;
                    v.clipsToBounds = [rec[@"clips"] boolValue];
                    v.layer.cornerRadius = [rec[@"cr"] doubleValue];
                    v.layer.masksToBounds = [rec[@"mtb"] boolValue];
                    v.layer.borderWidth = [rec[@"bw"] doubleValue];
                    v.layer.shadowOpacity = [rec[@"so"] floatValue];
                }
            }
            st[@"records"] = [NSMutableArray array];
            st[@"touched"] = [NSMutableSet set];
            CALayer *origMask = art.layer.mask;
            st[@"origMask"] = origMask ?: (id)[NSNull null];
            st[@"art"] = art;
            st[@"baseFrame"] = nil;
        }
        if (!st[@"dbgStrip"]) {
            st[@"dbgStrip"] = @YES;
            AM27Log(@"M7 dbg strip art=%@ class=%@ frame=%@ super=%@", NSStringFromClass([art class]),
                    NSStringFromClass([art.superview class]) ?: @"nil", NSStringFromCGRect([art convertRect:art.bounds toView:root]),
                    NSStringFromClass([art.superview class]) ?: @"nil");
        }
        [CATransaction begin]; [CATransaction setDisableActions:YES];
        AM27M7StripArtworkDecor(st, art, root);
        [CATransaction commit];
        // Native artwork loader: keep its Artwork.Component (image + videoLooper) alive.
        // Its video view is mounted into the visible video stage below, once layout is known.
        if (!st[@"dbgVideo"]) { st[@"dbgVideo"] = @YES; AM27Log(@"M7 dbg video done"); }
        // Snapshot the live artwork for the blurred full-screen background.
        AM27M7BackdropView *bd = st[@"backdrop"];
        UIImage *nativeImg = AM27M7ArtImage(art);
        id curSong = AM27M7CurrentSong(vc);
        if (!curSong) {
            NSArray *ss = st[@"songs"];
            if ([ss isKindOfClass:[NSArray class]] && ss.count) curSong = ss[0];
        }
        NSString *curKey = AM27M7SongKey(curSong);
        // v0.9.22: song changed -> drop previous animated-cover player/retry state.
        if (![curKey isEqualToString:st[@"videoKey"] ?: @""]) {
            st[@"videoKey"] = curKey;
            AM27M7StopVideo(st);
            st[@"videoSong"] = nil;
            st[@"videoBusy"] = nil;
            st[@"videoCooldownUntil"] = nil;
            st[@"hlsActive"] = @NO;
            st[@"hlsBusy"] = nil;
            st[@"hlsKey"] = nil;
            st[@"hlsCooldownUntil"] = nil;
        }
        NSString *hiKey = st[@"hiresKey"];
        if ([hiKey isKindOfClass:[NSString class]] && ![hiKey isEqualToString:curKey]) {
            st[@"hiresImage"] = nil;
            st[@"hiresPending"] = nil;
            st[@"hiresKey"] = nil;
            st[@"imgPtr"] = nil;
        }
        UIImage *img = nativeImg;
        UIImage *hiImg = st[@"hiresImage"];
        if ([hiImg isKindOfClass:[UIImage class]] && hiImg.size.width >= img.size.width) img = hiImg;
        if (img && bd) {
            NSValue *last = st[@"imgPtr"];
            if (!last || last.pointerValue != (__bridge void *)img) {
                st[@"imgPtr"] = [NSValue valueWithPointer:(__bridge void *)img];
                UIImage *blur = AM27M7BlurredImage(img, 44.0);
                bd.imageView.image = blur ?: img;
                if (!st[@"imgLogged"]) {
                    st[@"imgLogged"] = @YES;
                    AM27Log(@"M7 backdrop sourced from native artwork %@ %.0fx%.0f (blur=%@)",
                            NSStringFromClass([art class]), img.size.width, img.size.height, blur ? @"yes" : @"no");
                }
            }
        }
        if (!st[@"dbgImg"]) { st[@"dbgImg"] = @YES; AM27Log(@"M7 dbg image done img=%@", img ? @"yes" : @"nil"); }
        // Fixed full-screen overlay: one unfeathered image layer + one full-width bottom fade.
        // Native artwork is hidden behind it, so pause/play layout cannot duplicate or shrink it.
        CGRect rb = root.bounds;
        if (rb.size.width < 100.0 || rb.size.height < 100.0) return;
        // Determine visible right-side panels (lyrics / up-next queue) and layout mode.
        CGRect lyricsRect = CGRectZero, queueRect = CGRectZero;
        UIView *lyricsPanelView = AM27M7FindPanelView(vc, @"NowPlayingLyricsViewController", root, &lyricsRect);
        UIView *queuePanelView = AM27M7FindPanelView(vc, @"NowPlayingQueueViewController", root, &queueRect);
        BOOL lyricsVisible = (lyricsPanelView != nil && lyricsRect.size.width > rb.size.width * 0.22);
        BOOL queueVisible = (queuePanelView != nil && queueRect.size.width > rb.size.width * 0.22);
        AM27M7UpdateQueueBottomOverlay(queueVisible ? queueRect : CGRectNull, root, st);
        if (queueVisible && queuePanelView) AM27M7HideQueueBottomArtifacts(queuePanelView, st);
        BOOL fullBleedImage = (!lyricsVisible && !queueVisible);
        BOOL centeredLayout = (!lyricsVisible && queueVisible);
        CGFloat side = MIN(rb.size.height * 0.88, rb.size.width * 0.64);
        CGFloat originX = 0.0;
        if (queueVisible) {
            CGFloat paneW = MIN(MAX(queueRect.origin.x, rb.size.width * 0.35), rb.size.width * 0.72);
            side = MIN(rb.size.height * 0.84, paneW * 0.92);
            CGFloat ccx = AM27M7TransportCenterX(vc, root);
            if (ccx > paneW * 0.75 || ccx < paneW * 0.25) ccx = paneW * 0.5;
            originX = MAX(0.0, MIN(ccx - side * 0.5, paneW - side));
        }
        UIView *artHost = art.superview ?: root;
        CGRect coverFrame = [root convertRect:CGRectMake(0.0, 0.0, rb.size.width, rb.size.height) toView:artHost];
        UIView *cover = st[@"cover"];
        UIView *square = st[@"square"];
        UIImageView *coverIV = st[@"coverImage"];
        if (!cover || cover.superview != artHost) {
            [cover removeFromSuperview];
            cover = [[UIView alloc] initWithFrame:coverFrame];
            cover.backgroundColor = [UIColor clearColor];
            cover.clipsToBounds = NO;
            cover.userInteractionEnabled = NO;
            cover.layer.zPosition = art.layer.zPosition;
            square = [[UIView alloc] initWithFrame:CGRectMake(0.0, 0.0, side, side)];
            square.backgroundColor = [UIColor clearColor];
            square.clipsToBounds = NO;
            square.userInteractionEnabled = NO;
            coverIV = [[UIImageView alloc] initWithFrame:square.bounds];
            coverIV.contentMode = UIViewContentModeScaleAspectFill;
            coverIV.clipsToBounds = YES;
            coverIV.userInteractionEnabled = NO;
            coverIV.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
            [square addSubview:coverIV];
            [cover addSubview:square];
            [artHost insertSubview:cover aboveSubview:art];
            st[@"cover"] = cover;
            st[@"square"] = square;
            st[@"coverImage"] = coverIV;
            st[@"mask"] = nil;
            st[@"shadeLayer"] = nil;
            st[@"imgPtr"] = nil;
        }
        cover.frame = coverFrame;
        CGRect squareRootRect = CGRectMake(originX, 0.0, side, side);
        square.frame = [root convertRect:squareRootRect toView:cover];
        coverIV.frame = square.bounds;
        // Full-bleed (lyrics hidden): horizontally extended artwork fills the whole screen (no side bands).
        UIImageView *extIV = st[@"extImage"];
        if (!extIV) {
            extIV = [[UIImageView alloc] initWithFrame:cover.bounds];
            extIV.contentMode = UIViewContentModeScaleAspectFill;
            extIV.clipsToBounds = YES;
            extIV.userInteractionEnabled = NO;
            extIV.hidden = YES;
            if (square.superview == cover) [cover insertSubview:extIV belowSubview:square];
            else [cover addSubview:extIV];
            st[@"extImage"] = extIV;
        }
        extIV.frame = cover.bounds;
        CAGradientLayer *vignette = st[@"sideVignette"];
        if (!vignette) {
            vignette = [CAGradientLayer layer];
            vignette.name = @"AM27M7SideVignette";
            vignette.startPoint = CGPointMake(0.0, 0.5);
            vignette.endPoint = CGPointMake(1.0, 0.5);
            vignette.colors = @[
                (id)[UIColor colorWithWhite:0.0 alpha:0.34].CGColor,
                (id)[UIColor colorWithWhite:0.0 alpha:0.0].CGColor,
                (id)[UIColor colorWithWhite:0.0 alpha:0.0].CGColor,
                (id)[UIColor colorWithWhite:0.0 alpha:0.34].CGColor,
            ];
            vignette.locations = @[@0.0, @0.10, @0.90, @1.0];
            vignette.zPosition = 2.0;
            [cover.layer addSublayer:vignette];
            st[@"sideVignette"] = vignette;
        }
        vignette.frame = cover.bounds;
        BOOL useExtended = NO;
        if (fullBleedImage && img) {
            UIImage *ext = AM27M7ExtendedFullscreenImage(img, rb.size);
            if (ext) {
                if (extIV.image != ext) extIV.image = ext;
                useExtended = YES;
            }
        }
        extIV.hidden = !useExtended;
        vignette.hidden = YES;
        square.hidden = useExtended;
        // v0.9.22: visible stage for animated album artwork. Native Artwork.Component video
        // or the catalog video fallback is mounted here above the static cover; when no
        // animated artwork exists the stage stays empty and the static cover remains visible.
        UIView *videoStage = st[@"videoStage"];
        if (![videoStage isKindOfClass:[UIView class]]) {
            videoStage = [[UIView alloc] initWithFrame:CGRectZero];
            videoStage.backgroundColor = [UIColor clearColor];
            videoStage.userInteractionEnabled = NO;
            videoStage.clipsToBounds = YES;
            st[@"videoStage"] = videoStage;
        }
        UIView *stageParent = useExtended ? cover : square;
        if (videoStage.superview != stageParent) {
            [videoStage removeFromSuperview];
            [stageParent addSubview:videoStage];
        }
        videoStage.frame = useExtended ? cover.bounds : square.bounds;
        videoStage.hidden = NO;
        videoStage.alpha = 1.0;
        [stageParent bringSubviewToFront:videoStage];
        AM27M7EnsureNativeVideo(vc, videoStage, st);
        cover.layer.zPosition = art.layer.zPosition;
        if (cover.superview == artHost && cover.superview == art.superview) {
            NSUInteger ai = [artHost.subviews indexOfObject:art];
            NSUInteger ci = [artHost.subviews indexOfObject:cover];
            if (ai != NSNotFound && ci != NSNotFound && ci != ai + 1) [artHost insertSubview:cover atIndex:ai + 1];
        }
        CAGradientLayer *mask = st[@"mask"];
        if (!mask) {
            mask = [CAGradientLayer layer];
            mask.startPoint = CGPointMake(0.0, 0.5);
            mask.endPoint = CGPointMake(1.0, 0.5);
            mask.colors = @[
                (id)[UIColor colorWithWhite:0.0 alpha:1.0].CGColor,
                (id)[UIColor colorWithWhite:0.0 alpha:1.0].CGColor,
                (id)[UIColor colorWithWhite:0.0 alpha:0.62].CGColor,
                (id)[UIColor colorWithWhite:0.0 alpha:0.24].CGColor,
                (id)[UIColor colorWithWhite:0.0 alpha:0.0].CGColor,
            ];
            mask.locations = @[@0.0, @0.42, @0.56, @0.70, @0.82];
            st[@"mask"] = mask;
        }
        if (!useExtended && centeredLayout && originX > 1.0) {
            mask.colors = @[
                (id)[UIColor colorWithWhite:0.0 alpha:0.0].CGColor,
                (id)[UIColor colorWithWhite:0.0 alpha:0.50].CGColor,
                (id)[UIColor colorWithWhite:0.0 alpha:0.88].CGColor,
                (id)[UIColor colorWithWhite:0.0 alpha:1.0].CGColor,
                (id)[UIColor colorWithWhite:0.0 alpha:0.62].CGColor,
                (id)[UIColor colorWithWhite:0.0 alpha:0.24].CGColor,
                (id)[UIColor colorWithWhite:0.0 alpha:0.0].CGColor,
            ];
            mask.locations = @[@0.0, @0.08, @0.16, @0.32, @0.56, @0.70, @0.82];
        } else {
            mask.colors = @[
                (id)[UIColor colorWithWhite:0.0 alpha:1.0].CGColor,
                (id)[UIColor colorWithWhite:0.0 alpha:1.0].CGColor,
                (id)[UIColor colorWithWhite:0.0 alpha:0.62].CGColor,
                (id)[UIColor colorWithWhite:0.0 alpha:0.24].CGColor,
                (id)[UIColor colorWithWhite:0.0 alpha:0.0].CGColor,
            ];
            mask.locations = @[@0.0, @0.42, @0.56, @0.70, @0.82];
        }
        mask.frame = square.bounds;
        if (square.layer.mask != mask) square.layer.mask = mask;
        if (cover.layer.mask) cover.layer.mask = nil;
        if (img && coverIV.image != img) coverIV.image = img;
        if (![st[@"nativeVideoActive"] boolValue]) {
            AM27M7RequestCatalogVideo(vc, videoStage, st);
            AM27M7RequestHLSVideo(vc, videoStage, st);
        }
        AM27M7EnsureHiResArtwork(vc, st, curSong, nativeImg);
        // Hide only the native inner image layer: no UIKit hidden/KVO callbacks, no second cover.
        NSMutableArray<UIView *> *lh = st[@"layerHiddenViews"];
        if (!lh) { lh = [NSMutableArray array]; st[@"layerHiddenViews"] = lh; }
        NSMutableArray<UIView *> *aq = [NSMutableArray arrayWithObject:art];
        NSUInteger aqi = 0, ag = 0;
        while (aqi < aq.count && ag++ < 800) {
            UIView *av = aq[aqi++];
            if ([av isKindOfClass:[UIImageView class]] && [NSStringFromClass([av class]) containsString:@"ArtworkComponentImage"]) {
                av.layer.hidden = YES;
                if (av.layer.opacity > 0.02) av.layer.opacity = 0.0;
                if (![lh containsObject:av]) [lh addObject:av];
            }
            for (UIView *c in av.subviews) [aq addObject:c];
        }
        // Keep native transform/mask neutralized as well.
        [CATransaction begin]; [CATransaction setDisableActions:YES];
        if (bd) bd.layer.zPosition = 0.0;
        art.layer.transform = CATransform3DIdentity;
        id om = st[@"origMask"];
        if (art.layer.mask && art.layer.mask != ((om == [NSNull null]) ? nil : (CALayer *)om)) {
            art.layer.mask = (om == nil || om == [NSNull null]) ? nil : (CALayer *)om;
        }
        AM27M7RaiseControlsAboveArt(root, art, st);
        if (!st[@"dbgZ"]) {
            st[@"dbgZ"] = @YES;
            AM27Log(@"M7 dbg zorder artZ=%.0f coverZ=%.0f cover=%@ square=%@ raised=%lu rootSubs=%lu hidden=%d alpha=%.2f",
                    art.layer.zPosition, cover.layer.zPosition, NSStringFromCGRect(cover.frame), NSStringFromCGRect(square.frame),
                    (unsigned long)[st[@"zViews"] count], (unsigned long)root.subviews.count,
                    art.hidden, art.alpha);
        }
        // Full-width bottom shade ends at the screen edge -> no horizontal seam under the volume slider.
        CAGradientLayer *shade = st[@"shadeLayer"];
        if (!shade) {
            shade = [CAGradientLayer layer];
            shade.startPoint = CGPointMake(0.5, 0.0);
            shade.endPoint = CGPointMake(0.5, 1.0);
            shade.colors = @[
                (id)[UIColor colorWithWhite:0.0 alpha:0.0].CGColor,
                (id)[UIColor colorWithWhite:0.0 alpha:0.0].CGColor,
                (id)[UIColor colorWithWhite:0.0 alpha:0.03].CGColor,
                (id)[UIColor colorWithWhite:0.0 alpha:0.10].CGColor,
                (id)[UIColor colorWithWhite:0.0 alpha:0.22].CGColor,
                (id)[UIColor colorWithWhite:0.0 alpha:0.34].CGColor,
                (id)[UIColor colorWithWhite:0.0 alpha:0.44].CGColor,
                (id)[UIColor colorWithWhite:0.0 alpha:0.50].CGColor,
            ];
            shade.locations = @[@0.0, @0.50, @0.62, @0.72, @0.80, @0.88, @0.94, @1.0];
            shade.zPosition = 10.0;
            st[@"shadeLayer"] = shade;
        }
        shade.frame = cover.bounds;
        if (shade.superlayer != cover.layer) [cover.layer addSublayer:shade];
        if (bd) bd.frame = root.bounds;
        [CATransaction commit];
        UIView *vhost = st[@"videoHost"];
        UIView *vstage = st[@"videoStage"];
        if (vhost && vstage) {
            if (vhost.superview != vstage) [vstage addSubview:vhost];
            if (!CGRectEqualToRect(vhost.frame, vstage.bounds)) vhost.frame = vstage.bounds;
            [vstage bringSubviewToFront:vhost];
        }
        UIView *nvid = st[@"videoView"];
        if (nvid && vstage && nvid.superview == vstage && !CGRectEqualToRect(nvid.frame, vstage.bounds)) {
            nvid.frame = vstage.bounds;
        }
        if (!st[@"timer"]) {
            __weak UIViewController *wvc = vc;
            __weak NSMutableDictionary *wst = st;
            NSTimer *t = [NSTimer scheduledTimerWithTimeInterval:0.12 repeats:YES block:^(NSTimer *tt) {
                UIViewController *svc = wvc;
                if (!svc || !svc.isViewLoaded || !svc.view.window) return;
                NSMutableDictionary *sst = wst;
                if (!sst) return;
                @try { AM27M6ControlsApply(svc); } @catch (NSException *e) { (void)e; }
            }];
            st[@"timer"] = t;
        }
        UIView *scrim = st[@"scrim"];
        if (scrim) scrim.frame = root.bounds;
        NSString *logSig = [NSString stringWithFormat:@"%@|%@|%.0fx%.0f|%.0f|%@",
                            NSStringFromClass([vc class]), NSStringFromClass([art class]),
                            sb.size.width, sb.size.height, side, NSStringFromClass([art.superview class]) ?: @"nil"];
        if (![logSig isEqualToString:st[@"sig"] ?: @""]) {
            st[@"sig"] = logSig;
            AM27Log(@"M7 full-bleed player applied on %@ art=%@ side=%.0f originX=%.0f mode=%@ lyrics=%d queue=%d ext=%d square=%@ screen=%.0fx%.0f",
                    NSStringFromClass([vc class]), NSStringFromClass([art class]), side, originX,
                    (useExtended ? @"fullbleed-ext" : (centeredLayout ? @"centered" : @"left")), lyricsVisible, queueVisible,
                    useExtended, NSStringFromCGRect(square.frame), sb.size.width, sb.size.height);
        }
    } @catch (NSException *e) { AM27LogException(@"M7ControlsApply", e); }
    @finally { gAM27M6InApply = NO; }
}

static void AM27M6LyricsTeardown(UIViewController *vc) {
    if (!vc) return;
    @try {
        NSDictionary *st = objc_getAssociatedObject(vc, &kAM27M6LyricsStateKey);
        if (!st) return;
        UIView *scrim = st[@"scrim"];
        [scrim removeFromSuperview];
        UIView *root = vc.view;
        if (root) {
            id bg = st[@"bg"];
            if (bg) root.backgroundColor = (bg == [NSNull null]) ? nil : (UIColor *)bg;
            id lbg = st[@"layerBg"];
            if (lbg) root.layer.backgroundColor = (lbg == [NSNull null]) ? NULL : ((UIColor *)lbg).CGColor;
            root.layer.cornerRadius = [st[@"cornerRadius"] doubleValue];
            root.layer.masksToBounds = [st[@"masksToBounds"] boolValue];
            root.layer.borderWidth = [st[@"borderWidth"] doubleValue];
            NSArray<UIView *> *hv = st[@"hiddenViews"];
            NSArray<NSNumber *> *hvals = st[@"hiddenVals"];
            for (NSUInteger i = 0; i < hv.count && i < hvals.count; i++) hv[i].hidden = hvals[i].boolValue;
            NSArray<CALayer *> *hl = st[@"hiddenLayers"];
            NSArray<NSNumber *> *hlv = st[@"hiddenLayerVals"];
            for (NSUInteger i = 0; i < hl.count && i < hlv.count; i++) hl[i].opacity = hlv[i].floatValue;
        }
        objc_setAssociatedObject(vc, &kAM27M6LyricsStateKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        AM27Log(@"M7 transparent lyrics restored on %@", NSStringFromClass([vc class]));
    } @catch (NSException *e) { AM27LogException(@"M7LyricsTeardown", e); }
}

static void AM27M6LyricsApply(UIViewController *vc) {
    if (!vc || !vc.isViewLoaded) return;
    @try {
        if ([NSStringFromClass([vc class]) containsString:@"NowPlayingLyricsViewController"]) gAM27M7LastLyricsVC = vc;
        AM27Settings *s = AM27Settings.shared;
        UIView *root = vc.view;
        UIWindow *win = root.window;
        if (!(s.enabled && !s.safeMode && s.lyricsLandscapeEnabled) || !win) { AM27M6LyricsTeardown(vc); return; }
        CGRect sb = win.bounds;
        BOOL landscape = sb.size.width > sb.size.height * 1.12 && sb.size.width >= 600.0;
        CGRect pr = [root convertRect:root.bounds toView:win];
        BOOL rightPanel = landscape && pr.origin.x > sb.size.width * 0.20 &&
                          pr.size.width > sb.size.width * 0.25 && pr.size.width < sb.size.width * 0.75 &&
                          pr.size.height > sb.size.height * 0.45;
        if (!rightPanel) { AM27M6LyricsTeardown(vc); return; }
        NSDictionary *st = objc_getAssociatedObject(vc, &kAM27M6LyricsStateKey);
        if (!st) {
            NSMutableSet<UIView *> *contentViews = [NSMutableSet set];
            for (UIViewController *c in vc.childViewControllers) {
                if (c.isViewLoaded && c.view) [contentViews addObject:c.view];
            }
            NSMutableArray<UIView *> *hv = [NSMutableArray array];
            NSMutableArray<NSNumber *> *hvals = [NSMutableArray array];
            for (UIView *sv in root.subviews) {
                if ([contentViews containsObject:sv]) continue;
                BOOL full = sv.frame.size.width >= root.bounds.size.width * 0.85 && sv.frame.size.height >= root.bounds.size.height * 0.85;
                if (full) {
                    [hv addObject:sv]; [hvals addObject:@(sv.hidden)]; sv.hidden = YES;
                }
            }
            NSMutableArray<CALayer *> *hl = [NSMutableArray array];
            NSMutableArray<NSNumber *> *hlv = [NSMutableArray array];
            for (CALayer *l in [root.layer.sublayers copy]) {
                id del = l.delegate;
                BOOL backingView = [del isKindOfClass:[UIView class]] && ((UIView *)del).layer == l;
                if (backingView) continue;
                if (l.bounds.size.width >= root.bounds.size.width * 0.85 &&
                    l.bounds.size.height >= root.bounds.size.height * 0.85 && l.opacity > 0.05) {
                    [hl addObject:l]; [hlv addObject:@(l.opacity)]; l.opacity = 0.0;
                }
            }
            CGColorRef lbgRef = root.layer.backgroundColor;
            UIColor *lbgColor = lbgRef ? [UIColor colorWithCGColor:lbgRef] : nil;
            NSMutableDictionary *m = [NSMutableDictionary dictionary];
            m[@"bg"] = root.backgroundColor ?: (id)[NSNull null];
            m[@"layerBg"] = lbgColor ?: (id)[NSNull null];
            m[@"cornerRadius"] = @(root.layer.cornerRadius);
            m[@"masksToBounds"] = @(root.layer.masksToBounds);
            m[@"borderWidth"] = @(root.layer.borderWidth);
            m[@"hiddenViews"] = hv; m[@"hiddenVals"] = hvals;
            m[@"hiddenLayers"] = hl; m[@"hiddenLayerVals"] = hlv;
            objc_setAssociatedObject(vc, &kAM27M6LyricsStateKey, m, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            st = m;
            root.backgroundColor = [UIColor clearColor];
            root.layer.backgroundColor = [UIColor clearColor].CGColor;
            root.layer.cornerRadius = 0.0;
            root.layer.masksToBounds = NO;
            root.layer.borderWidth = 0.0;
            AM27M6ScrimView *scrim = [[AM27M6ScrimView alloc] initWithFrame:root.bounds];
            scrim.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
            [root insertSubview:scrim atIndex:0];
            m[@"scrim"] = scrim;
            AM27Log(@"M7 transparent lyrics applied on %@ panel=%@ screen=%.0fx%.0f",
                    NSStringFromClass([vc class]), NSStringFromCGRect(pr), sb.size.width, sb.size.height);
        }
        UIView *scrim = st[@"scrim"];
        if (scrim) scrim.frame = root.bounds;
    } @catch (NSException *e) { AM27LogException(@"M7LyricsApply", e); }
}

// v0.9.23: native Now Playing page animated artwork (also when 横屏歌词/全屏播放页 is off
// or in portrait). Native Music already owns an Artwork.Component video view when the
// song has animated artwork; if it does not, we fetch the same MPArtworkCatalog video on
// top of the existing artwork container and keep the static cover underneath as fallback.
static char kAM27AnimatedCoverStateKey;

static UIView *AM27AnimatedCoverFindArt(UIViewController *vc) {
    if (!vc || !vc.isViewLoaded) return nil;
    UIView *root = vc.view;
    UIView *best = nil;
    CGFloat bestArea = 0.0;
    NSMutableArray<UIView *> *q = [NSMutableArray arrayWithObject:root];
    NSUInteger i = 0, guard = 0;
    while (i < q.count && guard++ < 3500) {
        UIView *v = q[i++];
        NSString *cn = NSStringFromClass([v class]) ?: @"";
        if ([cn containsString:@"MiniPlayer"] || [cn containsString:@"AM27"] || [v isKindOfClass:[UIWindow class]]) continue;
        BOOL isArt = [cn containsString:@"ArtworkComponentImage"] || [cn containsString:@"ArtworkComponentVideoView"] ||
                     [cn containsString:@"NowPlayingContentView"];
        if (isArt && v.window && !v.hidden && v.alpha > 0.05 && [cn rangeOfString:@"Accessibility"].location == NSNotFound) {
            CGRect r = [v convertRect:v.bounds toView:root];
            CGFloat w = r.size.width, h = r.size.height;
            CGFloat ratio = w / MAX(1.0, h);
            if (w >= 120.0 && h >= 120.0 && ratio >= 0.62 && ratio <= 1.60) {
                CGFloat area = w * h;
                if (area > bestArea) {
                    bestArea = area;
                    best = v;
                }
            }
        }
        for (UIView *c in v.subviews) [q addObject:c];
    }
    if (!best) best = AM27M7ArtContainer(vc);
    if (!best) return nil;
    NSString *bcn = NSStringFromClass([best class]) ?: @"";
    if ([bcn containsString:@"ArtworkComponentImage"] || [bcn containsString:@"ArtworkComponentVideoView"]) {
        return best.superview ?: best;
    }
    return best;
}

static UIView *AM27AnimatedCoverNativeVideoView(UIView *art) {
    if (!art) return nil;
    UIView *found = nil;
    NSMutableArray<UIView *> *q = [NSMutableArray arrayWithObject:art];
    NSUInteger i = 0, guard = 0;
    while (i < q.count && guard++ < 1500) {
        UIView *v = q[i++];
        NSString *cn = NSStringFromClass([v class]) ?: @"";
        if ([cn containsString:@"ArtworkComponentVideoView"] && [cn rangeOfString:@"Accessibility"].location == NSNotFound &&
            v.window && !v.hidden && v.alpha > 0.05) {
            AVPlayerLayer *pl = AM27M7FindPlayerLayer(v.layer, 0);
            if (pl.player && pl.player.currentItem) { found = v; break; }
        }
        for (UIView *c in v.subviews) [q addObject:c];
    }
    return found;
}

static void AM27AnimatedCoverTeardown(UIViewController *vc) {
    if (!vc) return;
    @try {
        NSMutableDictionary *st = objc_getAssociatedObject(vc, &kAM27AnimatedCoverStateKey);
        if (!st) return;
        NSTimer *t = st[@"timer"];
        if ([t isKindOfClass:[NSTimer class]]) [t invalidate];
        st[@"timer"] = nil;
        AM27M7StopVideo(st);
        UIView *stage = st[@"stage"];
        [stage removeFromSuperview];
        objc_setAssociatedObject(vc, &kAM27AnimatedCoverStateKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        AM27Log(@"M7 animated cover: overlay removed on %@", NSStringFromClass([vc class]));
    } @catch (NSException *e) { AM27LogException(@"M7AnimatedCoverTeardown", e); }
}

static void AM27AnimatedCoverApply(UIViewController *vc) {
    if (!vc || !vc.isViewLoaded) return;
    @try {
        AM27Settings *s = AM27Settings.shared;
        UIView *root = vc.view;
        UIWindow *win = root.window;
        if (!(s.enabled && !s.safeMode)) { AM27AnimatedCoverTeardown(vc); return; }
        // Custom full-bleed landscape player (M7) already manages its own video stage.
        if (objc_getAssociatedObject(vc, &kAM27M6StateKey)) {
            AM27AnimatedCoverTeardown(vc);
            return;
        }
        NSMutableDictionary *st = objc_getAssociatedObject(vc, &kAM27AnimatedCoverStateKey);
        // v0.9.30: interactive sheet drag temporarily detaches the view from its window
        // (and fires viewWillDisappear / viewDidAppear on cancel). Never tear down the
        // overlay or restart the AVPlayer during that transient state; only a real
        // viewDidDisappear dismisses it. The same player keeps its current time while the
        // sheet is being dragged, just like scrolling the album page does not reset it.
        if (!win) return;
        UIView *art = nil;
        UIView *existingArt = st[@"art"];
        if ([existingArt isKindOfClass:[UIView class]] &&
            ([existingArt isDescendantOfView:root] || existingArt == root)) {
            art = existingArt;
        }
        if (!art) art = AM27AnimatedCoverFindArt(vc);
        if (!art) {
            // Keep the live overlay attached to its old artwork while hierarchy settles.
            if (st[@"stage"] && [st[@"stage"] isKindOfClass:[UIView class]] &&
                ((UIView *)st[@"stage"]).superview) return;
            return;
        }
        if (!st) {
            st = [NSMutableDictionary dictionary];
            objc_setAssociatedObject(vc, &kAM27AnimatedCoverStateKey, st, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            AM27Log(@"M7 animated cover: overlay activated on %@ art=%@ frame=%@",
                    NSStringFromClass([vc class]), NSStringFromClass([art class]),
                    NSStringFromCGRect([art convertRect:art.bounds toView:root]));
        }
        if (st[@"art"] != art) {
            st[@"art"] = art;
            st[@"videoKey"] = nil;
            st[@"videoSong"] = nil;
            st[@"videoBusy"] = nil;
            st[@"videoCooldownUntil"] = nil;
            st[@"hlsActive"] = @NO;
            st[@"hlsBusy"] = nil;
            st[@"hlsKey"] = nil;
            st[@"hlsCooldownUntil"] = nil;
            AM27M7StopVideo(st);
            st[@"stage"] = nil;
            st[@"nativeVideoLogged"] = nil;
        }
        UIView *stage = st[@"stage"];
        if (![stage isKindOfClass:[UIView class]] || stage.superview != art) {
            [stage removeFromSuperview];
            stage = [[UIView alloc] initWithFrame:CGRectZero];
            stage.backgroundColor = [UIColor clearColor];
            stage.userInteractionEnabled = NO;
            stage.clipsToBounds = YES;
            [art addSubview:stage];
            st[@"stage"] = stage;
        }
        stage.frame = art.bounds;
        stage.hidden = NO;
        stage.alpha = 1.0;
        // Match native artwork corner rounding (most OS builds round the inner image view).
        CGFloat radius = art.layer.cornerRadius;
        if (radius <= 0.5) {
            NSMutableArray<UIView *> *rq = [NSMutableArray arrayWithObject:art];
            NSUInteger ri = 0, rg = 0;
            while (ri < rq.count && rg++ < 400) {
                UIView *rv = rq[ri++];
                NSString *rcn = NSStringFromClass([rv class]) ?: @"";
                if ([rcn containsString:@"ArtworkComponentImage"] || [rcn containsString:@"ArtworkComponentVideoView"]) {
                    if (rv.layer.cornerRadius > 0.5) { radius = rv.layer.cornerRadius; break; }
                }
                for (UIView *c in rv.subviews) [rq addObject:c];
            }
        }
        stage.layer.cornerRadius = radius;
        stage.layer.masksToBounds = YES;
        [art bringSubviewToFront:stage];

        // If native Music already loaded its own Artwork.Component video, keep it visible
        // and don't stack a second player / static overlay.
        UIView *nativeVV = AM27AnimatedCoverNativeVideoView(art);
        if (nativeVV) {
            if (st[@"videoHost"] || st[@"videoQueue"]) AM27M7StopVideo(st);
            st[@"nativeVideoActive"] = @YES;
            if (!st[@"nativeVideoLogged"]) {
                st[@"nativeVideoLogged"] = @YES;
                AM27Log(@"M7 animated cover: native Artwork.Component video already active on %@ view=%@",
                        NSStringFromClass([vc class]), NSStringFromClass([nativeVV class]));
            }
            return;
        }
        st[@"nativeVideoActive"] = @NO;
        id curSong = AM27M7CurrentSong(vc);
        NSString *curKey = AM27M7SongKey(curSong);
        if (![curKey isEqualToString:st[@"videoKey"] ?: @""]) {
            st[@"videoKey"] = curKey;
            AM27M7StopVideo(st);
            st[@"videoSong"] = nil;
            st[@"videoBusy"] = nil;
            st[@"videoCooldownUntil"] = nil;
            st[@"hlsActive"] = @NO;
            st[@"hlsBusy"] = nil;
            st[@"hlsKey"] = nil;
            st[@"hlsCooldownUntil"] = nil;
        }
        AM27M7RequestCatalogVideo(vc, stage, st);
        AM27M7RequestHLSVideo(vc, stage, st);
        UIView *vhost = st[@"videoHost"];
        if (vhost) {
            if (vhost.superview != stage) [stage addSubview:vhost];
            if (!CGRectEqualToRect(vhost.frame, stage.bounds)) vhost.frame = stage.bounds;
            [stage bringSubviewToFront:vhost];
        }
        if (!st[@"timer"]) {
            __weak UIViewController *wvc = vc;
            __weak NSMutableDictionary *wst = st;
            NSTimer *timer = [NSTimer scheduledTimerWithTimeInterval:0.65 repeats:YES block:^(NSTimer *tt) {
                UIViewController *svc = wvc;
                NSMutableDictionary *sst = wst;
                if (!svc || !sst) { [tt invalidate]; return; }
                if (!svc.isViewLoaded) { AM27AnimatedCoverTeardown(svc); return; }
                // Dragging the sheet can temporarily clear view.window; keep the player
                // alive so releasing the gesture continues from the same frame.
                if (!svc.view.window) return;
                @try { AM27AnimatedCoverApply(svc); } @catch (NSException *e) { (void)e; }
            }];
            st[@"timer"] = timer;
        }
    } @catch (NSException *e) { AM27LogException(@"M7AnimatedCoverApply", e); }
}

static void (*gOrig_M6_LyricsLayout)(id, SEL);
static void am27_M6_LyricsLayout(id self, SEL _cmd) {
    if (gOrig_M6_LyricsLayout) gOrig_M6_LyricsLayout(self, _cmd);
    @try { AM27M6LyricsApply((UIViewController *)self); } @catch (NSException *e) { (void)e; }
}
static void (*gOrig_M6_LyricsAppear)(id, SEL, BOOL);
static void am27_M6_LyricsAppear(id self, SEL _cmd, BOOL animated) {
    if (gOrig_M6_LyricsAppear) gOrig_M6_LyricsAppear(self, _cmd, animated);
    @try { AM27M6LyricsApply((UIViewController *)self); } @catch (NSException *e) { (void)e; }
}
static void (*gOrig_M6_LyricsDisappear)(id, SEL, BOOL);
static void am27_M6_LyricsDisappear(id self, SEL _cmd, BOOL animated) {
    if (gOrig_M6_LyricsDisappear) gOrig_M6_LyricsDisappear(self, _cmd, animated);
}

static void (*gOrig_M6_CtlLayout)(id, SEL);
static void am27_M6_CtlLayout(id self, SEL _cmd) {
    if (gOrig_M6_CtlLayout) gOrig_M6_CtlLayout(self, _cmd);
    @try { AM27M6ControlsApply((UIViewController *)self); } @catch (NSException *e) { (void)e; }
    @try { AM27AnimatedCoverApply((UIViewController *)self); } @catch (NSException *e) { (void)e; }
}
static void (*gOrig_M6_CtlAppear)(id, SEL, BOOL);
static void am27_M6_CtlAppear(id self, SEL _cmd, BOOL animated) {
    if (gOrig_M6_CtlAppear) gOrig_M6_CtlAppear(self, _cmd, animated);
    @try {
        NSMutableDictionary *st = objc_getAssociatedObject((UIViewController *)self, &kAM27AnimatedCoverStateKey);
        if (st) {
            st[@"pendingDisappear"] = nil;
            AM27Log(@"M7 animated cover: reappear kept existing player=%@", st[@"videoHost"] ? @"1" : @"0");
        }
    } @catch (NSException *e) { (void)e; }
    @try { AM27M6ControlsApply((UIViewController *)self); } @catch (NSException *e) { (void)e; }
    @try { AM27AnimatedCoverApply((UIViewController *)self); } @catch (NSException *e) { (void)e; }
}
static void (*gOrig_M6_CtlDisappear)(id, SEL, BOOL);
static void am27_M6_CtlDisappear(id self, SEL _cmd, BOOL animated) {
    if (gOrig_M6_CtlDisappear) gOrig_M6_CtlDisappear(self, _cmd, animated);
    // v0.9.30: viewWillDisappear also fires when an interactive sheet drag begins and is
    // cancelled. Keep the animated cover player alive here; real teardown is deferred to
    // viewDidDisappear: so releasing the drag continues the same playback position.
    @try {
        NSMutableDictionary *st = objc_getAssociatedObject((UIViewController *)self, &kAM27AnimatedCoverStateKey);
        if (st) st[@"pendingDisappear"] = @YES;
    } @catch (NSException *e) { (void)e; }
}
static void (*gOrig_M6_CtlDidDisappear)(id, SEL, BOOL);
static void am27_M6_CtlDidDisappear(id self, SEL _cmd, BOOL animated) {
    if (gOrig_M6_CtlDidDisappear) gOrig_M6_CtlDidDisappear(self, _cmd, animated);
    @try { AM27AnimatedCoverTeardown((UIViewController *)self); } @catch (NSException *e) { (void)e; }
}

static BOOL gAM27M6HooksInstalled = NO;
static void AM27InstallM5Hooks(BOOL verbose) {
    if (gAM27M6HooksInstalled) return;
    NSArray *lyricsNames = @[@"MusicNowPlayingLyricsViewController", @"MusicApplication.MusicNowPlayingLyricsViewController"];
    NSArray *ctlNames = @[@"MusicNowPlayingControlsViewController", @"MusicApplication.MusicNowPlayingControlsViewController"];
    int ok = 0, ok2 = 0;
    ok += AM27Hook(@"M6 Lyrics.layout", lyricsNames, @"viewDidLayoutSubviews", (IMP)am27_M6_LyricsLayout, (IMP *)&gOrig_M6_LyricsLayout, verbose);
    ok += AM27Hook(@"M6 Lyrics.appear", lyricsNames, @"viewDidAppear:", (IMP)am27_M6_LyricsAppear, (IMP *)&gOrig_M6_LyricsAppear, verbose);
    ok += AM27Hook(@"M6 Lyrics.disappear", lyricsNames, @"viewWillDisappear:", (IMP)am27_M6_LyricsDisappear, (IMP *)&gOrig_M6_LyricsDisappear, verbose);
    ok2 += AM27Hook(@"M6 Controls.layout", ctlNames, @"viewDidLayoutSubviews", (IMP)am27_M6_CtlLayout, (IMP *)&gOrig_M6_CtlLayout, verbose);
    ok2 += AM27Hook(@"M6 Controls.appear", ctlNames, @"viewDidAppear:", (IMP)am27_M6_CtlAppear, (IMP *)&gOrig_M6_CtlAppear, verbose);
    ok2 += AM27Hook(@"M6 Controls.disappear", ctlNames, @"viewWillDisappear:", (IMP)am27_M6_CtlDisappear, (IMP *)&gOrig_M6_CtlDisappear, verbose);
    ok2 += AM27Hook(@"M6 Controls.didDisappear", ctlNames, @"viewDidDisappear:", (IMP)am27_M6_CtlDidDisappear, (IMP *)&gOrig_M6_CtlDidDisappear, verbose);
    AM27Hook(@"APCatalog.imageHandler", @[@"MPArtworkCatalog"], @"requestImageWithCompletionHandler:",
             (IMP)am27_MPArtworkCatalog_reqImgHandler, &gOrig_MPArtworkCatalog_reqImgHandler, verbose);
    AM27Hook(@"APCatalog.image", @[@"MPArtworkCatalog"], @"requestImageWithCompletion:",
             (IMP)am27_MPArtworkCatalog_reqImg, &gOrig_MPArtworkCatalog_reqImg, verbose);
    if (ok >= 1 || ok2 >= 1) {
        gAM27M6HooksInstalled = YES;
        AM27Log(@"M6 hooks installed: lyrics=%d controls=%d", ok, ok2);
    } else if (verbose) {
        AM27Log(@"M6 hooks skipped: classes not found");
    }
}

#pragma mark - Refresh (settings reload / after hooks installed)

static NSArray<UIWindow *> *AM27AllWindows(void) {
    NSMutableArray<UIWindow *> *arr = [NSMutableArray array];
    @try {
        for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if ([scene isKindOfClass:[UIWindowScene class]]) {
                for (UIWindow *w in ((UIWindowScene *)scene).windows) {
                    [arr addObject:w];
                }
            }
        }
        if (arr.count == 0) {
            for (UIWindow *w in UIApplication.sharedApplication.windows) {
                [arr addObject:w];
            }
        }
    } @catch (NSException *e) {
        AM27LogException(@"AllWindows", e);
    }
    return arr;
}

static void AM27WalkChromeViews(UIView *v) {
    if (!v) return;
    @try {
        NSString *cn = NSStringFromClass([v class]);
        if ([v isKindOfClass:[UINavigationBar class]] && [cn containsString:@"NavigationBar"]) {
            AM27ApplyNavigationBar((UINavigationBar *)v);
        } else if ([cn containsString:@"PaletteContainerView"]) {
            AM27PaletteApply(v);
        } else if ([cn containsString:@"MiniPlayerViewController"]) {
            AM27MiniPlayerApply(v);
        }
        for (UIView *sub in v.subviews) AM27WalkChromeViews(sub);
    } @catch (NSException *e) { (void)e; }
}

static void AM27RefreshChromeUI(void) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ AM27RefreshChromeUI(); });
        return;
    }
    for (UIWindow *w in AM27AllWindows()) {
        AM27WalkChromeViews(w);
    }
}

static void AM27ChromeColorsDidChange(UIViewController *vc, NSArray<UIColor *> *cols) {
    if (!vc || cols.count < 2) return;
    if (![NSThread isMainThread]) {
        NSArray<UIColor *> *copy = [cols copy];
        __weak UIViewController *wvc = vc;
        dispatch_async(dispatch_get_main_queue(), ^{
            UIViewController *v = wvc;
            if (v) AM27ChromeColorsDidChange(v, copy);
        });
        return;
    }
    if (!vc.view.window) return;
    gAM27CurrentCoverVC = vc;
    gAM27PageTopColor = cols.firstObject;
    gAM27PageBottomColor = cols.lastObject;
    AM27RefreshChromeUI();
}

static void AM27ChromeColorsClearForPage(UIViewController *vc) {
    if (!vc || gAM27CurrentCoverVC != vc) return;
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ AM27ChromeColorsClearForPage(vc); });
        return;
    }
    gAM27CurrentCoverVC = nil;
    gAM27PageTopColor = nil;
    gAM27PageBottomColor = nil;
    AM27RefreshChromeUI();
}

static void AM27WalkViews(UIView *v) {
    if (!v) return;
    @try {
        NSString *cn = NSStringFromClass([v class]);
        if ([v isKindOfClass:[UINavigationBar class]] && [cn containsString:@"NavigationBar"]) {
            AM27ApplyNavigationBar((UINavigationBar *)v);
        }
        if ([cn containsString:@"PaletteContainerView"]) {
            AM27PaletteApply(v);
        }
        if ([cn containsString:@"MiniPlayerViewController"]) {
            AM27MiniPlayerApply(v);
        }
        for (UIView *sub in v.subviews) {
            AM27WalkViews(sub);
        }
    } @catch (NSException *e) {
        AM27LogException(@"WalkViews", e);
    }
}

static void AM27WalkVC(UIViewController *vc) {
    if (!vc) return;
    @try {
        NSString *cn = NSStringFromClass([vc class]);
        if ([cn containsString:@"MiniPlayerViewController"]) {
            AM27MiniPlayerApply(vc.view);
            AM27ApplyAccentToView(vc.view);
        }
        if ([cn containsString:@"MusicNowPlayingControlsViewController"] ||
            [cn containsString:@"NowPlayingViewController"]) {
            AM27ApplyAccentToView(vc.view);
        }
        if ([cn containsString:@"MusicNowPlayingControlsViewController"]) {
            AM27M6ControlsApply(vc);
        }
        if ([cn containsString:@"NowPlayingLyricsViewController"]) {
            AM27M6LyricsApply(vc);
        }
        if (AM27IsCoverPageVC(vc) || objc_getAssociatedObject(vc, &kAM27PageStateKey)) {
            AM27PageApply(vc, YES);
        }
        for (UIViewController *c in vc.childViewControllers) {
            AM27WalkVC(c);
        }
        if (vc.presentedViewController) {
            AM27WalkVC(vc.presentedViewController);
        }
    } @catch (NSException *e) {
        AM27LogException(@"WalkVC", e);
    }
}

/// v0.9.15: find MiniPlayerViewController even when it is not in the root VC child tree
/// at the moment RefreshAll runs (startup race in Stage Manager). Cheap, bounded traversal.
static void AM27EnsureMiniPlayerInVC(UIViewController *vc, NSInteger depth) {
    if (!vc || depth > 20) return;
    @try {
        NSString *cn = NSStringFromClass([vc class]) ?: @"";
        if ([cn containsString:@"MiniPlayerViewController"] && vc.isViewLoaded && vc.view.window) {
            AM27MiniPlayerApply(vc.view);
        }
        for (UIViewController *c in vc.childViewControllers) AM27EnsureMiniPlayerInVC(c, depth + 1);
        if (vc.presentedViewController) AM27EnsureMiniPlayerInVC(vc.presentedViewController, depth + 1);
    } @catch (NSException *e) { (void)e; }
}

static void AM27EnsureMiniPlayerApplied(void) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ AM27EnsureMiniPlayerApplied(); });
        return;
    }
    @try {
        AM27Settings *s = AM27Settings.shared;
        if (!(s.enabled && !s.safeMode && s.liquidBarEnabled)) return;
        for (UIWindow *w in AM27AllWindows()) {
            if (w.rootViewController) AM27EnsureMiniPlayerInVC(w.rootViewController, 0);
        }
    } @catch (NSException *e) { (void)e; }
}

void AM27RefreshAll(void) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ AM27RefreshAll(); });
        return;
    }
    @try {
        AM27Log(@"refresh: %@", [AM27Settings.shared summary]);
        for (UIWindow *w in AM27AllWindows()) {
            AM27ApplyWindow(w);
            AM27WalkViews(w);
            AM27WalkVC(w.rootViewController);
        }
        AM27EnsureMiniPlayerApplied();
        AM27RefreshPinnedUI();
    } @catch (NSException *e) {
        AM27LogException(@"RefreshAll", e);
    }
}

/// Startup timing differs between launches; retry a few times until the mini-player VC exists.
static void AM27ScheduleMiniPlayerApplyRetries(void) {
    const NSTimeInterval delays[] = {0.15, 0.55, 1.30, 2.60};
    for (NSUInteger i = 0; i < sizeof(delays) / sizeof(delays[0]); i++) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delays[i] * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ AM27EnsureMiniPlayerApplied(); });
    }
}

#pragma mark - Hook replacements (M1)

// ---- 1. UIWindow -setTintColor: (accent blue) ----
static void (*gOrig_UIWindow_setTintColor)(id, SEL, UIColor *);
static void am27_UIWindow_setTintColor(id self, SEL _cmd, UIColor *color) {
    @try {
        AM27Settings *s = AM27Settings.shared;
        if (s.enabled && !s.safeMode && s.accentBlue) {
            color = AM27AccentBlueColor();
        }
    } @catch (NSException *e) {
        AM27LogException(@"UIWindow.setTintColor", e);
    }
    if (gOrig_UIWindow_setTintColor) gOrig_UIWindow_setTintColor(self, _cmd, color);
}

// ---- 1b. UINavigationBar -setTintColor: (keep Music's bar controls blue) ----
static void (*gOrig_UINavBar_setTintColor)(id, SEL, UIColor *);
static void am27_UINavBar_setTintColor(id self, SEL _cmd, UIColor *color) {
    @try {
        AM27Settings *s = AM27Settings.shared;
        if (s.enabled && !s.safeMode && s.accentBlue) color = AM27AccentBlueColor();
    } @catch (NSException *e) { (void)e; }
    if (gOrig_UINavBar_setTintColor) gOrig_UINavBar_setTintColor(self, _cmd, color);
}

// ---- 2. MusicApplication.Window -layoutSubviews (ensure tint) ----
static void (*gOrig_MusicWindow_layoutSubviews)(id, SEL);
static void am27_MusicWindow_layoutSubviews(id self, SEL _cmd) {
    if (gOrig_MusicWindow_layoutSubviews) gOrig_MusicWindow_layoutSubviews(self, _cmd);
    @try {
        if ([self isKindOfClass:[UIWindow class]]) {
            UIWindow *win = (UIWindow *)self;
            AM27ApplyWindow(win);
            // v0.9.31: sidebar collapse/expand and split-view resizes lay out the window.
            // Re-run nav bar appearance (self-healing owner adoption) at most every 0.12s
            // so cover pages keep their mask removed/restored without waiting for a scroll.
            AM27Settings *s = AM27Settings.shared;
            if (s.enabled && !s.safeMode && s.coverBackground) {
                static CFAbsoluteTime lastNavScan = 0.0;
                CFAbsoluteTime now = CACurrentMediaTime();
                if (now - lastNavScan >= 0.12) {
                    lastNavScan = now;
                    if (gAM27ArtistNavOwner && gAM27ArtistNavBar && gAM27ArtistNavBar.window) {
                        AM27UpdateArtistNavCoverState(gAM27ArtistNavOwner);
                    }
                    NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:win];
                    NSInteger guard = 0;
                    while (stack.count && guard++ < 700) {
                        UIView *v = stack.lastObject; [stack removeLastObject];
                        if ([v isKindOfClass:[UINavigationBar class]] && v.window == win) {
                            AM27ApplyNavigationBar((UINavigationBar *)v);
                        }
                        for (UIView *sub in v.subviews) [stack addObject:sub];
                    }
                }
            }
        }
    } @catch (NSException *e) {
        AM27LogException(@"MusicWindow.layoutSubviews", e);
    }
}

// ---- 3. MusicApplication.SidebarMenuViewController -viewDidLoad (accent) ----
static void (*gOrig_Sidebar_viewDidLoad)(id, SEL);
static void am27_Sidebar_viewDidLoad(id self, SEL _cmd) {
    if (gOrig_Sidebar_viewDidLoad) gOrig_Sidebar_viewDidLoad(self, _cmd);
    @try {
        UIViewController *vc = (UIViewController *)self;
        AM27ApplyAccentToView(vc.view);
        id cv = AM27Ivar(self, "collectionView");
        if (!cv) cv = AM27Get(self, @"collectionView");
        if (!cv) {
            @try { cv = [self valueForKey:@"collectionView"]; } @catch (NSException *e) { (void)e; }
        }
        if ([cv isKindOfClass:[UIView class]]) {
            AM27ApplyAccentToView((UIView *)cv);
        }
        AM27Log(@"sidebar viewDidLoad styled");
    } @catch (NSException *e) {
        AM27LogException(@"Sidebar.viewDidLoad", e);
    }
}

// ---- 4. MusicApplication.MiniPlayerViewController -viewDidLoad ----
static void (*gOrig_MiniPlayer_viewDidLoad)(id, SEL);
static void am27_MiniPlayer_viewDidLoad(id self, SEL _cmd) {
    if (gOrig_MiniPlayer_viewDidLoad) gOrig_MiniPlayer_viewDidLoad(self, _cmd);
    @try {
        UIViewController *vc = (UIViewController *)self;
        UIView *v = vc.view;
        AM27ApplyAccentToView(v);
        for (NSString *sel in @[@"playPauseButton", @"skipButton", @"reverseButton"]) {
            id b = AM27Get(self, sel);
            if ([b isKindOfClass:[UIView class]]) {
                AM27ApplyAccentToView((UIView *)b);
            }
        }
        AM27MiniPlayerApply(v);
        AM27Log(@"mini player viewDidLoad styled");
    } @catch (NSException *e) {
        AM27LogException(@"MiniPlayer.viewDidLoad", e);
    }
}

// ---- 4a. MusicApplication.MiniPlayerViewController -viewWillAppear: ----
static void (*gOrig_MiniPlayer_viewWillAppear)(id, SEL, BOOL);
static void am27_MiniPlayer_viewWillAppear(id self, SEL _cmd, BOOL animated) {
    if (gOrig_MiniPlayer_viewWillAppear) gOrig_MiniPlayer_viewWillAppear(self, _cmd, animated);
    @try {
        UIViewController *vc = (UIViewController *)self;
        if (vc.isViewLoaded && vc.view) {
            AM27MiniPlayerApply(vc.view);
            AM27ApplyAccentToView(vc.view);
            AM27Log(@"mini player viewWillAppear apply (window=%@)", NSStringFromClass(vc.view.window.class));
        }
    } @catch (NSException *e) {
        AM27LogException(@"MiniPlayer.viewWillAppear", e);
    }
}

// ---- 4b. MusicApplication.MiniPlayerViewController -viewDidLayoutSubviews ----
// Lightweight reassert only (never a BFS): keeps the floating bar attached and the native
// mini-player hidden across window resizes, rotations and Stage Manager layout passes.
static void (*gOrig_MiniPlayer_viewDidLayoutSubviews)(id, SEL);
static void am27_MiniPlayer_viewDidLayoutSubviews(id self, SEL _cmd) {
    if (gOrig_MiniPlayer_viewDidLayoutSubviews) gOrig_MiniPlayer_viewDidLayoutSubviews(self, _cmd);
    @try {
        UIViewController *vc = (UIViewController *)self;
        if (vc.isViewLoaded && vc.view) AM27LiquidBarReassert(vc.view);
    } @catch (NSException *e) {
        AM27LogException(@"MiniPlayer.viewDidLayoutSubviews", e);
    }
}

// ---- 5. MusicApplication.PaletteContainerView -layoutSubviews (surface) ----
static void (*gOrig_Palette_layoutSubviews)(id, SEL);
static void am27_Palette_layoutSubviews(id self, SEL _cmd) {
    if (gOrig_Palette_layoutSubviews) gOrig_Palette_layoutSubviews(self, _cmd);
    @try {
        if ([self isKindOfClass:[UIView class]]) {
            AM27PaletteApply((UIView *)self);
        }
    } @catch (NSException *e) {
        AM27LogException(@"Palette.layoutSubviews", e);
    }
}

// ---- 6. MusicApplication.NavigationBar -layoutSubviews (accent + appearance) ----
static void (*gOrig_NavBar_layoutSubviews)(id, SEL);
static void am27_NavBar_layoutSubviews(id self, SEL _cmd) {
    if (gOrig_NavBar_layoutSubviews) gOrig_NavBar_layoutSubviews(self, _cmd);
    @try {
        if ([self isKindOfClass:[UINavigationBar class]]) {
            AM27ApplyNavigationBar((UINavigationBar *)self);
        }
    } @catch (NSException *e) {
        AM27LogException(@"NavBar.layoutSubviews", e);
    }
}

// ---- 7. MusicApplication.NowPlayingViewController -viewDidLoad (accent) ----
static void (*gOrig_NowPlaying_viewDidLoad)(id, SEL);
static void am27_NowPlaying_viewDidLoad(id self, SEL _cmd) {
    if (gOrig_NowPlaying_viewDidLoad) gOrig_NowPlaying_viewDidLoad(self, _cmd);
    @try {
        AM27ApplyAccentToView([(UIViewController *)self view]);
        AM27Log(@"now playing viewDidLoad styled");
    } @catch (NSException *e) {
        AM27LogException(@"NowPlaying.viewDidLoad", e);
    }
}

// ---- 8. MusicNowPlayingControlsViewController -viewDidLoad (accent) ----
static void (*gOrig_NowPlayingControls_viewDidLoad)(id, SEL);
static void am27_NowPlayingControls_viewDidLoad(id self, SEL _cmd) {
    if (gOrig_NowPlayingControls_viewDidLoad) gOrig_NowPlayingControls_viewDidLoad(self, _cmd);
    @try {
        AM27ApplyAccentToView([(UIViewController *)self view]);
        AM27Log(@"now playing controls viewDidLoad styled");
    } @catch (NSException *e) {
        AM27LogException(@"NowPlayingControls.viewDidLoad", e);
    }
}

#pragma mark - Hook replacements (M2: cover-page VCs)

#define AM27_DEFINE_PAGE_HOOKS(TAG) \
    static void (*gOrig_##TAG##_viewDidLoad)(id, SEL); \
    static void (*gOrig_##TAG##_viewDidLayoutSubviews)(id, SEL); \
    static void am27_##TAG##_viewDidLoad(id self, SEL _cmd) { \
        if (gOrig_##TAG##_viewDidLoad) gOrig_##TAG##_viewDidLoad(self, _cmd); \
        @try { \
            if ([self isKindOfClass:[UIViewController class]]) AM27PageApply((UIViewController *)self, NO); \
        } @catch (NSException *e) { \
            AM27LogException(@#TAG ".viewDidLoad", e); \
        } \
    } \
    static void am27_##TAG##_viewDidLayoutSubviews(id self, SEL _cmd) { \
        if (gOrig_##TAG##_viewDidLayoutSubviews) gOrig_##TAG##_viewDidLayoutSubviews(self, _cmd); \
        @try { \
            if ([self isKindOfClass:[UIViewController class]]) AM27PageApply((UIViewController *)self, NO); \
        } @catch (NSException *e) { \
            AM27LogException(@#TAG ".viewDidLayoutSubviews", e); \
        } \
    }

AM27_DEFINE_PAGE_HOOKS(JSDriven)

// ---- Generic Swift specialisations: _TtGC16MusicApplication29ContainerDetailViewController... ----
static NSMutableDictionary<NSString *, NSValue *> *gAM27ContainerOrigIMPs = nil;
static NSMutableSet<NSString *> *gAM27ContainerHookedClasses = nil;
static int gAM27ContainerHookMethods = 0;

static void am27_Container_viewDidLoad(id self, SEL _cmd);
static void am27_Container_viewDidLayoutSubviews(id self, SEL _cmd);

static IMP AM27ContainerOrigIMP(id self, NSString *selName) {
    Class c = object_getClass(self);
    while (c) {
        NSString *key = [NSString stringWithFormat:@"%s|%@", class_getName(c), selName];
        NSValue *v = gAM27ContainerOrigIMPs[key];
        if (v) {
            IMP imp = (IMP)[v pointerValue];
            if (imp && imp != (IMP)am27_Container_viewDidLoad && imp != (IMP)am27_Container_viewDidLayoutSubviews) {
                return imp;
            }
        }
        c = class_getSuperclass(c);
    }
    // Fallback: the Swift generic specialisations share one ObjC method list, so the
    // original IMP may only be recorded under the sibling specialisation's class name.
    NSString *suffix = [@"|" stringByAppendingString:selName];
    for (NSString *k in gAM27ContainerOrigIMPs) {
        if ([k hasSuffix:suffix]) {
            IMP imp = (IMP)[gAM27ContainerOrigIMPs[k] pointerValue];
            if (imp && imp != (IMP)am27_Container_viewDidLoad && imp != (IMP)am27_Container_viewDidLayoutSubviews) {
                return imp;
            }
        }
    }
    return NULL;
}

static void am27_Container_viewDidLoad(id self, SEL _cmd) {
    IMP orig = AM27ContainerOrigIMP(self, @"viewDidLoad");
    if (orig && orig != (IMP)am27_Container_viewDidLoad) {
        ((void (*)(id, SEL))orig)(self, _cmd);
    } else if (orig) {
        AM27Log(@"WARN Container.viewDidLoad orig IMP is our own replacement on %@ (skipped to avoid recursion)", NSStringFromClass(object_getClass(self)));
    } else {
        AM27Log(@"WARN Container.viewDidLoad orig IMP missing on %@", NSStringFromClass(object_getClass(self)));
    }
    @try {
        if ([self isKindOfClass:[UIViewController class]]) {
            // Do not touch the page hierarchy while the VC is still inside its own viewDidLoad;
            // run on the next main-queue turn instead.
            __weak UIViewController *wvc = (UIViewController *)self;
            dispatch_async(dispatch_get_main_queue(), ^{
                UIViewController *v = wvc;
                if (v) AM27PageApply(v, NO);
            });
        }
    } @catch (NSException *e) {
        AM27LogException(@"Container.viewDidLoad", e);
    }
}

static void am27_Container_viewDidLayoutSubviews(id self, SEL _cmd) {
    IMP orig = AM27ContainerOrigIMP(self, @"viewDidLayoutSubviews");
    if (orig && orig != (IMP)am27_Container_viewDidLayoutSubviews) {
        ((void (*)(id, SEL))orig)(self, _cmd);
    } else if (orig) {
        AM27Log(@"WARN Container.viewDidLayoutSubviews orig IMP is our own replacement on %@ (skipped)", NSStringFromClass(object_getClass(self)));
    } else {
        AM27Log(@"WARN Container.viewDidLayoutSubviews orig IMP missing on %@", NSStringFromClass(object_getClass(self)));
    }
    @try {
        if ([self isKindOfClass:[UIViewController class]]) AM27PageApply((UIViewController *)self, NO);
    } @catch (NSException *e) {
        AM27LogException(@"Container.viewDidLayoutSubviews", e);
    }
}

/// Replace a method that is defined directly on `c` using the ObjC runtime method list
/// (method_setImplementation). We do NOT use MSHookMessageEx here: for the two Swift generic
/// specialisations it returned our own replacement as the "original" IMP for the Album class
/// (0.2.1: infinite recursion crash; 0.2.2: original viewDidLoad skipped -> blank album page).
static IMP AM27SwizzleOwnMethod(Class c, SEL sel, IMP repl) {
    if (!c || !sel || !repl) return NULL;
    unsigned int count = 0;
    IMP old = NULL;
    BOOL ownFound = NO;
    Method *list = class_copyMethodList(c, &count);
    if (list) {
        for (unsigned int i = 0; i < count; i++) {
            SEL name = method_getName(list[i]);
            if (name == sel || sel_isEqual(name, sel)) {
                old = method_getImplementation(list[i]);
                ownFound = YES;
                if (old != repl) method_setImplementation(list[i], repl);
                break;
            }
        }
        free(list);
    }
    if (!ownFound) {
        Method inherited = class_getInstanceMethod(c, sel);
        if (!inherited) return NULL;
        old = method_getImplementation(inherited);
        if (old != repl) {
            const char *types = method_getTypeEncoding(inherited);
            if (types) class_addMethod(c, sel, repl, types);
        }
    }
    return old;
}

static void AM27HookContainerDetailClasses(BOOL verbose) {
    if (!gAM27ContainerOrigIMPs) gAM27ContainerOrigIMPs = [NSMutableDictionary dictionary];
    if (!gAM27ContainerHookedClasses) gAM27ContainerHookedClasses = [NSMutableSet set];
    int count = objc_getClassList(NULL, 0);
    if (count <= 0) return;
    Class *classes = (Class *)malloc(sizeof(Class) * count);
    if (!classes) return;
    count = objc_getClassList(classes, count);
    static const char *kPrefix = "_TtGC16MusicApplication29ContainerDetailViewController";
    size_t plen = strlen(kPrefix);
    for (int i = 0; i < count; i++) {
        Class c = classes[i];
        const char *cn = class_getName(c);
        if (!cn || strncmp(cn, kPrefix, plen) != 0) continue;
        NSString *name = [NSString stringWithUTF8String:cn];
        if (!name || [gAM27ContainerHookedClasses containsObject:name]) continue;
        [gAM27ContainerHookedClasses addObject:name];
        int methodCount = 0;
        for (NSString *selName in @[@"viewDidLoad", @"viewDidLayoutSubviews"]) {
            SEL sel = NSSelectorFromString(selName);
            if (!class_getInstanceMethod(c, sel)) continue;
            IMP old = NULL;
            IMP repl = [selName isEqualToString:@"viewDidLoad"] ? (IMP)am27_Container_viewDidLoad
                                                               : (IMP)am27_Container_viewDidLayoutSubviews;
            @try {
                old = AM27SwizzleOwnMethod(c, sel, repl);
            } @catch (NSException *e) {
                AM27LogException(@"ContainerHook", e);
            }
            if (old == repl) {
                // Shared Swift generic method list: the real original IMP was recorded for the
                // sibling specialisation; reuse it for this class key too.
                NSString *suffix = [@"|" stringByAppendingString:selName];
                for (NSString *k in gAM27ContainerOrigIMPs) {
                    if ([k hasSuffix:suffix]) {
                        IMP siblingOrig = (IMP)[gAM27ContainerOrigIMPs[k] pointerValue];
                        if (siblingOrig && siblingOrig != repl) {
                            old = siblingOrig;
                            break;
                        }
                    }
                }
            }
            if (old && old != repl) {
                gAM27ContainerOrigIMPs[[NSString stringWithFormat:@"%@|%@", name, selName]] = [NSValue valueWithPointer:old];
                gAM27ContainerHookMethods++;
                methodCount++;
                AM27Log(@"hooked generic ContainerDetail class %@ %@ orig=%p repl=%p", name, selName, old, repl);
            } else {
                AM27Log(@"WARN ContainerDetail %@ %@ orig IMP unavailable", name, selName);
            }
        }
        AM27Log(@"hooked generic ContainerDetail class %@ (methods=%d)", name, methodCount);
    }
    free(classes);
    if (verbose && gAM27ContainerHookedClasses.count == 0) {
        AM27Log(@"hook NOT installed: no _TtGC16MusicApplication29ContainerDetailViewController class found");
    }
}

#pragma mark - Hook installation

static BOOL AM27Hook(NSString *label, NSArray<NSString *> *classNames, NSString *selName,
                     IMP replacement, IMP *origSlot, BOOL verbose) {
    if (origSlot && *origSlot) return YES; // already installed
    Class cls = AM27FindClass(classNames);
    if (!cls) {
        if (verbose) AM27Log(@"hook NOT installed %@: class not found (%@)", label, classNames.firstObject);
        return NO;
    }
    SEL sel = NSSelectorFromString(selName);
    if (!class_getInstanceMethod(cls, sel)) {
        if (verbose) AM27Log(@"hook NOT installed %@: method %@ not found on %s", label, selName, class_getName(cls));
        return NO;
    }
    IMP old = NULL;
    @try {
        MSHookMessageEx(cls, sel, replacement, &old);
    } @catch (NSException *e) {
        AM27LogException([@"MSHookMessageEx " stringByAppendingString:label], e);
        return NO;
    }
    if (!old) {
        if (verbose) AM27Log(@"hook NOT installed %@: MSHookMessageEx returned no original", label);
        return NO;
    }
    if (origSlot) *origSlot = old;
    gAM27HooksInstalled++;
    AM27Log(@"hooked %@ -> %s %@", label, class_getName(cls), selName);
    return YES;
}

static BOOL AM27ClassOwnsMethod(Class c, SEL sel) {
    if (!c || !sel) return NO;
    unsigned int n = 0;
    Method *list = class_copyMethodList(c, &n);
    BOOL own = NO;
    if (list) {
        for (unsigned int i = 0; i < n; i++) {
            if (sel_isEqual(method_getName(list[i]), sel)) { own = YES; break; }
        }
        free(list);
    }
    return own;
}

/// Optional hook: install only when the method is implemented on this exact class. This avoids
/// MSHookMessageEx swizzling an inherited UIView method globally (which would recreate the
/// v0.9.2 global-didMoveToWindow crash surface). Returns YES even when safely skipped so the
/// install pass completes; skipped hooks are logged once.
static BOOL AM27HookOwned(NSString *label, NSArray<NSString *> *classNames, NSString *selName,
                         IMP replacement, IMP *origSlot, BOOL verbose) {
    if (origSlot && *origSlot) return YES;
    Class cls = AM27FindClass(classNames);
    SEL sel = NSSelectorFromString(selName);
    if (!cls || !class_getInstanceMethod(cls, sel)) {
        if (verbose) AM27Log(@"hook skipped %@: method/class missing", label);
        return YES;
    }
    if (!AM27ClassOwnsMethod(cls, sel)) {
        AM27Log(@"hook skipped %@: %@ is inherited on %s (global superclass hook avoided)", label, selName, class_getName(cls));
        return YES;
    }
    return AM27Hook(label, classNames, selName, replacement, origSlot, verbose);
}

// ---- 9/10. Lightweight scroll-maintenance scheduler (UIScrollView subclasses only) ----
// Never mutates UIKit during the scroll callback; just coalesces a cheap visible-cell pass.
static void (*gOrig_ScrollView_setContentOffset)(id, SEL, CGPoint);
static void am27_ScrollView_setContentOffset(id self, SEL _cmd, CGPoint point) {
    if (gOrig_ScrollView_setContentOffset) gOrig_ScrollView_setContentOffset(self, _cmd, point);
    @try {
        if (gAM27ActiveCoverPages <= 0 || ![NSThread isMainThread]) return;
        if (![self isKindOfClass:[UIView class]]) return;
        UIView *v = (UIView *)self;
        if (![v isKindOfClass:[UIScrollView class]]) return;
        UIViewController *vc = AM27CoverVCForView(v);
        if (!vc) return;
        AM27Settings *s = AM27Settings.shared;
        if (!(s.enabled && !s.safeMode && s.coverBackground)) return;
        if (gAM27ArtistNavOwner == vc) AM27UpdateArtistNavCoverStateFromScroll(vc);
        AM27ScheduleMaintenance(vc, 0.03, NO, NO);
        AM27ScheduleFullMaintenance(vc, 0.08, NO);
        AM27PageState *pst = objc_getAssociatedObject(vc, &kAM27PageStateKey);
        if (pst) {
            CFAbsoluteTime tNow = CACurrentMediaTime();
            if (tNow - pst.lastScrollPulse >= 0.35) {
                pst.lastScrollPulse = tNow;
                // Post-scroll tail passes: JS/About child views often load lazily after the
                // scroll decelerates, so keep a few coalesced passes queued (no new hooks).
                AM27ScheduleDelayedMaintenance(vc, 0.12, YES);
                AM27ScheduleDelayedMaintenance(vc, 0.32, YES);
                AM27ScheduleDelayedMaintenance(vc, 0.62, YES);
                AM27ScheduleDelayedMaintenance(vc, 1.05, YES);
            }
        }
    } @catch (NSException *e) { (void)e; }
}

static void (*gOrig_ScrollView_setContentOffsetAnimated)(id, SEL, CGPoint, BOOL);
static void am27_ScrollView_setContentOffsetAnimated(id self, SEL _cmd, CGPoint point, BOOL animated) {
    if (gOrig_ScrollView_setContentOffsetAnimated) gOrig_ScrollView_setContentOffsetAnimated(self, _cmd, point, animated);
    @try {
        if (gAM27ActiveCoverPages <= 0 || ![NSThread isMainThread]) return;
        if (![self isKindOfClass:[UIView class]]) return;
        UIView *v = (UIView *)self;
        if (![v isKindOfClass:[UIScrollView class]]) return;
        UIViewController *vc = AM27CoverVCForView(v);
        if (!vc) return;
        AM27Settings *s = AM27Settings.shared;
        if (!(s.enabled && !s.safeMode && s.coverBackground)) return;
        if (gAM27ArtistNavOwner == vc) AM27UpdateArtistNavCoverStateFromScroll(vc);
        AM27ScheduleMaintenance(vc, 0.03, NO, NO);
        AM27ScheduleFullMaintenance(vc, 0.08, NO);
        AM27PageState *pst = objc_getAssociatedObject(vc, &kAM27PageStateKey);
        if (pst) {
            CFAbsoluteTime tNow = CACurrentMediaTime();
            if (tNow - pst.lastScrollPulse >= 0.35) {
                pst.lastScrollPulse = tNow;
                // Post-scroll tail passes: JS/About child views often load lazily after the
                // scroll decelerates, so keep a few coalesced passes queued (no new hooks).
                AM27ScheduleDelayedMaintenance(vc, 0.12, YES);
                AM27ScheduleDelayedMaintenance(vc, 0.32, YES);
                AM27ScheduleDelayedMaintenance(vc, 0.62, YES);
                AM27ScheduleDelayedMaintenance(vc, 1.05, YES);
            }
        }
    } @catch (NSException *e) { (void)e; }
}

// ---- 12-14. Reusable container appears: clear its shell/subtree before the first frame ----
static void (*gOrig_CollectionReusable_didMoveToWindow)(id, SEL);
static void am27_CollectionReusable_didMoveToWindow(id self, SEL _cmd) {
    if (gOrig_CollectionReusable_didMoveToWindow) gOrig_CollectionReusable_didMoveToWindow(self, _cmd);
    @try {
        if ([self isKindOfClass:[UIView class]]) AM27HandleContainerBecameVisible((UIView *)self);
    } @catch (NSException *e) { (void)e; }
}

static void (*gOrig_TableCell_didMoveToWindow)(id, SEL);
static void am27_TableCell_didMoveToWindow(id self, SEL _cmd) {
    if (gOrig_TableCell_didMoveToWindow) gOrig_TableCell_didMoveToWindow(self, _cmd);
    @try {
        if ([self isKindOfClass:[UIView class]]) AM27HandleContainerBecameVisible((UIView *)self);
    } @catch (NSException *e) { (void)e; }
}

static void (*gOrig_TableHeaderFooter_didMoveToWindow)(id, SEL);
static void am27_TableHeaderFooter_didMoveToWindow(id self, SEL _cmd) {
    if (gOrig_TableHeaderFooter_didMoveToWindow) gOrig_TableHeaderFooter_didMoveToWindow(self, _cmd);
    @try {
        if ([self isKindOfClass:[UIView class]]) AM27HandleContainerBecameVisible((UIView *)self);
    } @catch (NSException *e) { (void)e; }
}

// ---- 15-16. Lazy child view controllers (About / JSBiography / JSLoading) become visible ----
static void (*gOrig_VC_addChildViewController)(id, SEL, UIViewController *);
static void am27_VC_addChildViewController(id self, SEL _cmd, UIViewController *child) {
    if (gOrig_VC_addChildViewController) gOrig_VC_addChildViewController(self, _cmd, child);
    @try {
        if (gAM27ActiveCoverPages <= 0 || ![NSThread isMainThread]) return;
        if (![self isKindOfClass:[UIViewController class]] || ![child isKindOfClass:[UIViewController class]]) return;
        AM27Settings *s = AM27Settings.shared;
        if (!(s.enabled && !s.safeMode && s.coverBackground)) return;
        UIViewController *cover = AM27CoverPageContainingVC((UIViewController *)self);
        if (!cover) cover = AM27CoverPageContainingVC(child.parentViewController);
        if (!cover || cover == child) return;
        if (child.isViewLoaded && child.view) {
            AM27PageState *st = objc_getAssociatedObject(cover, &kAM27PageStateKey);
            if (st && st.baseColor) {
                NSString *ccn = NSStringFromClass([child class]) ?: @"";
                if (![ccn containsString:@"PromotionalParallax"] && ![ccn containsString:@"PageHeaderContent"] &&
                    ![ccn containsString:@"Artwork"] && ![ccn containsString:@"AM27"]) {
                    AM27ClearPublicBackground(child.view, @"cover_child_bg");
                }
                AM27ClearJSBackground(child, st, YES);
            }
        }
        if (objc_getAssociatedObject(cover, &kAM27PageStateKey)) {
            AM27ScheduleFullMaintenance(cover, 0.0, NO);
            AM27ScheduleDelayedMaintenance(cover, 0.10, YES);
            AM27ScheduleDelayedMaintenance(cover, 0.35, YES);
        }
    } @catch (NSException *e) { (void)e; }
}

static void (*gOrig_VC_viewWillAppear)(id, SEL, BOOL);
static BOOL AM27VCIsDescendantOf(UIViewController *vc, UIViewController *anc) {
    UIViewController *cur = vc;
    int depth = 0;
    while (cur && depth++ < 24) {
        if (cur == anc) return YES;
        cur = cur.parentViewController;
    }
    return NO;
}

static void am27_VC_viewWillAppear(id self, SEL _cmd, BOOL animated) {
    if (gOrig_VC_viewWillAppear) gOrig_VC_viewWillAppear(self, _cmd, animated);
    @try {
        if (![NSThread isMainThread]) return;
        if (![self isKindOfClass:[UIViewController class]]) return;
        UIViewController *vc = (UIViewController *)self;
        NSString *vcCN = NSStringFromClass([vc class]) ?: @"";
        // v0.9.15: MiniPlayerViewController may appear after the startup RefreshAll pass;
        // apply whenever it appears, independent of the cover-background switch.
        if ([vcCN containsString:@"MiniPlayerViewController"]) {
            AM27MiniPlayerApply(vc.view);
            AM27ApplyAccentToView(vc.view);
        }
        // v0.9.7: leaving an artist page (push, player, modal) hands the nav bar back to the
        // native appearance immediately; the artist page itself re-claims it on return.
        if (gAM27ArtistNavOwner) {
            UIViewController *owner = gAM27ArtistNavOwner;
            NSString *cn = NSStringFromClass([vc class]) ?: @"";
            BOOL isPlayer = [cn containsString:@"NowPlaying"];
            BOOL isAux = [cn containsString:@"MiniPlayer"] || [cn containsString:@"PaletteContainer"] ||
                         [cn containsString:@"Queue"] || [cn containsString:@"Lyrics"];
            // v0.9.31: SidebarMenuViewController appearing alongside the detail column must
            // NOT release the detail page's nav ownership (iPad sidebar show/hide toggles
            // are not a navigation push and the cover page stays visible).
            BOOL isPage = isPlayer || AM27IsCoverPageVC(vc) ||
                          ([cn containsString:@"Search"] && [cn containsString:@"View"]) ||
                          ([cn containsString:@"Browse"] && [cn containsString:@"View"]) ||
                          (vc.navigationController != nil && vc.navigationController.topViewController == vc);
            if (!isAux && vc != owner && isPage && !AM27VCIsDescendantOf(vc, owner)) {
                BOOL keepDuringResize = AM27ArtistNavIsResizing() && owner.isViewLoaded &&
                                        owner.view.window && AM27PageIsTopVisible(owner);
                if (!keepDuringResize) {
                    UINavigationBar *oldBar = gAM27ArtistNavBar;
                    gAM27ArtistNavOwner = nil;
                    gAM27ArtistNavBar = nil;
                    if (oldBar) AM27ApplyNavigationBar(oldBar);
                }
            }
        }
        AM27Settings *s = AM27Settings.shared;
        if (!(s.enabled && !s.safeMode && s.coverBackground)) return;
        // v0.9.7: returning to a cover page (pop / dismiss player / tab switch) re-applies its
        // backdrop, header layout, artist logo and nav-bar state after the transition settles.
        if (AM27IsCoverPageVC(vc)) {
            AM27PageState *st0 = objc_getAssociatedObject(vc, &kAM27PageStateKey);
            if (!st0) {
                st0 = [[AM27PageState alloc] init];
                objc_setAssociatedObject(vc, &kAM27PageStateKey, st0, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
            if (vc.isViewLoaded && vc.view) {
                if (!st0.baseColor) AM27ApplyPlaceholderBackdrop(vc, st0);
            }
            if (st0.baseColor) AM27ApplyArtistNavTransparency(vc);
            if (vc.isViewLoaded && vc.view) {
                __weak UIViewController *wvc = vc;
                dispatch_async(dispatch_get_main_queue(), ^{
                    UIViewController *v = wvc;
                    if (!v) return;
                    AM27PageState *st0 = objc_getAssociatedObject(v, &kAM27PageStateKey);
                    if (st0 && v.isViewLoaded && v.view.window) {
                        AM27PageApply(v, YES);
                        AM27ScheduleFullMaintenance(v, 0.08, NO);
                    }
                });
            }
            return;
        }
        if (gAM27ActiveCoverPages <= 0) return;
        UIViewController *cover = AM27CoverPageContainingVC(vc.parentViewController ?: vc);
        if (!cover || cover == vc) return;
        AM27PageState *st = objc_getAssociatedObject(cover, &kAM27PageStateKey);
        if (!st || !st.baseColor) return;
        if (vc.isViewLoaded && vc.view) {
            NSString *ccn = NSStringFromClass([vc class]) ?: @"";
            if (![ccn containsString:@"PromotionalParallax"] && ![ccn containsString:@"PageHeaderContent"] &&
                ![ccn containsString:@"Artwork"] && ![ccn containsString:@"Parallax"] && ![ccn containsString:@"AM27"]) {
                AM27ClearPublicBackground(vc.view, @"cover_child_bg");
                AM27ClearSystemBackgroundShell(vc.view, 0);
            }
            AM27ClearJSBackground(vc, st, YES);
        }
        AM27ScheduleFullMaintenance(cover, 0.0, NO);
        AM27ScheduleDelayedMaintenance(cover, 0.08, YES);
        AM27ScheduleDelayedMaintenance(cover, 0.30, YES);
    } @catch (NSException *e) { (void)e; }
}

// ---- 11. UICollectionViewCell / UITableViewCell -setBackgroundConfiguration: neutralize the
// configuration's fill BEFORE calling the original (no global background setter hooks).
static UIViewController *AM27CellCoverVC(id cell) {
    if (!cell || ![cell isKindOfClass:[UIView class]]) return nil;
    UIViewController *vc = AM27CoverVCForView((UIView *)cell);
    if (!vc) {
        AM27PageOwner *owner = objc_getAssociatedObject(cell, &kAM27CellOwnerKey);
        if ([owner isKindOfClass:[AM27PageOwner class]]) vc = owner.vc;
    }
    if (!vc || !AM27IsCoverPageVC(vc)) return nil;
    AM27PageState *st = objc_getAssociatedObject(vc, &kAM27PageStateKey);
    if (!st || !st.baseColor) return nil;
    return vc;
}

static int gAM27BgConfigLogs = 0;
static void AM27CellSetBgConfigCommon(id self, SEL _cmd, id cfg,
                                      void (*orig)(id, SEL, id), const char *tag) {
    UIViewController *vc = nil;
    BOOL changed = NO;
    @try {
        if (cfg && gAM27ActiveCoverPages > 0 && [NSThread isMainThread] && [self isKindOfClass:[UIView class]]) {
            vc = AM27CellCoverVC(self);
            if (vc) {
                AM27Settings *s = AM27Settings.shared;
                if (s.enabled && !s.safeMode && s.coverBackground) {
                    id bg = AM27Get(cfg, @"backgroundColor");
                    BOOL alreadyClear = [bg isKindOfClass:[UIColor class]] && AM27ColorAlpha((UIColor *)bg) < 0.05;
                    if (!alreadyClear) {
                        SEL copySel = NSSelectorFromString(@"copy");
                        SEL setBgSel = NSSelectorFromString(@"setBackgroundColor:");
                        id c2 = [cfg respondsToSelector:copySel]
                                     ? ((id (*)(id, SEL))objc_msgSend)(cfg, copySel) : nil;
                        if (c2 && [c2 respondsToSelector:setBgSel]) {
                            ((void (*)(id, SEL, id))objc_msgSend)(c2, setBgSel, [UIColor clearColor]);
                            cfg = c2;
                            changed = YES;
                            if (gAM27BgConfigLogs < 6) {
                                gAM27BgConfigLogs++;
                                AM27Log(@"bgconfig cleared on %@ (root=%@, %s)",
                                        NSStringFromClass([self class]), NSStringFromClass([vc class]), tag);
                            }
                        }
                    }
                }
            }
        }
    } @catch (NSException *e) { (void)e; }
    if (orig) orig(self, _cmd, cfg);
    if (changed) {
        @try {
            AM27ClearPublicBackground((UIView *)self, @"cover_container_bg");
            AM27ScheduleMaintenance(vc, 0.02, NO, NO);
        } @catch (NSException *e) { (void)e; }
    }
}

static void (*gOrig_CollectionCell_setBgConfig)(id, SEL, id);
static void am27_CollectionCell_setBgConfig(id self, SEL _cmd, id cfg) {
    AM27CellSetBgConfigCommon(self, _cmd, cfg, gOrig_CollectionCell_setBgConfig, "collection");
}

static void (*gOrig_TableCell_setBgConfig)(id, SEL, id);
static void am27_TableCell_setBgConfig(id self, SEL _cmd, id cfg) {
    AM27CellSetBgConfigCommon(self, _cmd, cfg, gOrig_TableCell_setBgConfig, "table");
}

// ---- 11b. Dequeue hook: data sources configure cells while they are still off-tree, where
// `AM27CoverVCForView(cell)` cannot find the page. Remember the cover VC on the dequeued cell
// (and clear its stale fill) before returning it, so the config hook above can neutralise the
// new configuration and the very first frame of every newly scrolled-in row is transparent.
static void AM27PrepareDequeuedCell(id list, id cell) {
    if (!list || !cell || gAM27ActiveCoverPages <= 0 || ![NSThread isMainThread]) return;
    if (![list isKindOfClass:[UIView class]] || ![cell isKindOfClass:[UIView class]]) return;
    @try {
        AM27Settings *s = AM27Settings.shared;
        if (!(s.enabled && !s.safeMode && s.coverBackground)) return;
        UIViewController *vc = AM27CoverVCForView((UIView *)list);
        if (!vc || !AM27IsCoverPageVC(vc)) return;
        AM27PageState *st = objc_getAssociatedObject(vc, &kAM27PageStateKey);
        if (!st || !st.baseColor) return;
        AM27AssociateReusableCell((UIView *)cell, vc);
        AM27ClearContainerShell((UIView *)cell);
        AM27ClearCellSubtree((UIView *)cell);
        AM27ScheduleMaintenance(vc, 0.02, NO, NO);
    } @catch (NSException *e) {
        (void)e;
    }
}

static id (*gOrig_Collection_dequeueIndexPath)(id, SEL, NSString *, NSIndexPath *);
static id am27_Collection_dequeueIndexPath(id self, SEL _cmd, NSString *ident, NSIndexPath *ip) {
    id cell = gOrig_Collection_dequeueIndexPath(self, _cmd, ident, ip);
    AM27PrepareDequeuedCell(self, cell);
    return cell;
}

static id (*gOrig_Table_dequeueIndexPath)(id, SEL, NSString *, NSIndexPath *);
static id am27_Table_dequeueIndexPath(id self, SEL _cmd, NSString *ident, NSIndexPath *ip) {
    id cell = gOrig_Table_dequeueIndexPath(self, _cmd, ident, ip);
    AM27PrepareDequeuedCell(self, cell);
    return cell;
}

#define AM27_SPECIFIC_HOOKS 21 // 8 (M1) + 2 (JSDriven VC) + 2 (UIScrollView offset) + 2 (collection/table cell backgroundConfiguration) + 2 (collection/table dequeue) + 3 (reusable/table cell didMoveToWindow) + 2 (child VC add / viewWillAppear)

static int AM27InstallHooksPass(BOOL verbose) {
    int ok = 0;
    NSArray *nowPlayingCtlNames = @[@"MusicNowPlayingControlsViewController",
                                    @"MusicApplication.MusicNowPlayingControlsViewController"];

    // --- M1 ---
    ok += AM27Hook(@"UIWindow.setTintColor:", @[@"UIWindow"], @"setTintColor:",
                   (IMP)am27_UIWindow_setTintColor, (IMP *)&gOrig_UIWindow_setTintColor, verbose);
    ok += AM27Hook(@"UINavigationBar.setTintColor:", @[@"UINavigationBar"], @"setTintColor:",
                   (IMP)am27_UINavBar_setTintColor, (IMP *)&gOrig_UINavBar_setTintColor, verbose);
    ok += AM27Hook(@"Window.layoutSubviews", @[@"MusicApplication.Window"], @"layoutSubviews",
                   (IMP)am27_MusicWindow_layoutSubviews, (IMP *)&gOrig_MusicWindow_layoutSubviews, verbose);
    ok += AM27Hook(@"Sidebar.viewDidLoad", @[@"MusicApplication.SidebarMenuViewController"], @"viewDidLoad",
                   (IMP)am27_Sidebar_viewDidLoad, (IMP *)&gOrig_Sidebar_viewDidLoad, verbose);
    ok += AM27Hook(@"MiniPlayer.viewDidLoad", @[@"MusicApplication.MiniPlayerViewController"], @"viewDidLoad",
                   (IMP)am27_MiniPlayer_viewDidLoad, (IMP *)&gOrig_MiniPlayer_viewDidLoad, verbose);
    ok += AM27Hook(@"MiniPlayer.viewDidLayoutSubviews", @[@"MusicApplication.MiniPlayerViewController"], @"viewDidLayoutSubviews",
                   (IMP)am27_MiniPlayer_viewDidLayoutSubviews, (IMP *)&gOrig_MiniPlayer_viewDidLayoutSubviews, verbose);
    ok += AM27Hook(@"MiniPlayer.viewWillAppear", @[@"MusicApplication.MiniPlayerViewController"], @"viewWillAppear:",
                   (IMP)am27_MiniPlayer_viewWillAppear, (IMP *)&gOrig_MiniPlayer_viewWillAppear, verbose);
    ok += AM27Hook(@"PaletteContainer.layoutSubviews", @[@"MusicApplication.PaletteContainerView"], @"layoutSubviews",
                   (IMP)am27_Palette_layoutSubviews, (IMP *)&gOrig_Palette_layoutSubviews, verbose);
    ok += AM27Hook(@"NavigationBar.layoutSubviews", @[@"MusicApplication.NavigationBar"], @"layoutSubviews",
                   (IMP)am27_NavBar_layoutSubviews, (IMP *)&gOrig_NavBar_layoutSubviews, verbose);
    ok += AM27Hook(@"NowPlaying.viewDidLoad", @[@"MusicApplication.NowPlayingViewController"], @"viewDidLoad",
                   (IMP)am27_NowPlaying_viewDidLoad, (IMP *)&gOrig_NowPlaying_viewDidLoad, verbose);
    ok += AM27Hook(@"NowPlayingControls.viewDidLoad", nowPlayingCtlNames, @"viewDidLoad",
                   (IMP)am27_NowPlayingControls_viewDidLoad, (IMP *)&gOrig_NowPlayingControls_viewDidLoad, verbose);

    // --- M2: JS pages / library pages ---
    ok += AM27Hook(@"JSDriven.viewDidLoad", @[@"MusicApplication.JSDrivenViewController"], @"viewDidLoad",
                   (IMP)am27_JSDriven_viewDidLoad, (IMP *)&gOrig_JSDriven_viewDidLoad, verbose);
    ok += AM27Hook(@"JSDriven.viewDidLayoutSubviews", @[@"MusicApplication.JSDrivenViewController"], @"viewDidLayoutSubviews",
                   (IMP)am27_JSDriven_viewDidLayoutSubviews, (IMP *)&gOrig_JSDriven_viewDidLayoutSubviews, verbose);

    // --- M2: generic ContainerDetail specialisations (album / playlist detail) ---
    AM27HookContainerDetailClasses(verbose);

    // --- M2: lightweight asynchronous maintenance triggers (no mutation inside UIKit callbacks) ---
    ok += AM27Hook(@"ScrollView.setContentOffset:", @[@"UIScrollView"], @"setContentOffset:",
                   (IMP)am27_ScrollView_setContentOffset, (IMP *)&gOrig_ScrollView_setContentOffset, verbose);
    ok += AM27Hook(@"ScrollView.setContentOffset:animated:", @[@"UIScrollView"], @"setContentOffset:animated:",
                   (IMP)am27_ScrollView_setContentOffsetAnimated, (IMP *)&gOrig_ScrollView_setContentOffsetAnimated, verbose);
    ok += AM27Hook(@"CollectionCell.setBackgroundConfiguration:", @[@"UICollectionViewCell"], @"setBackgroundConfiguration:",
                   (IMP)am27_CollectionCell_setBgConfig, (IMP *)&gOrig_CollectionCell_setBgConfig, verbose);
    ok += AM27HookOwned(@"TableCell.setBackgroundConfiguration:", @[@"UITableViewCell"], @"setBackgroundConfiguration:",
                   (IMP)am27_TableCell_setBgConfig, (IMP *)&gOrig_TableCell_setBgConfig, verbose);
    ok += AM27HookOwned(@"CollectionView.dequeueCell", @[@"UICollectionView"], @"dequeueReusableCellWithReuseIdentifier:forIndexPath:",
                   (IMP)am27_Collection_dequeueIndexPath, (IMP *)&gOrig_Collection_dequeueIndexPath, verbose);
    ok += AM27HookOwned(@"TableView.dequeueCell", @[@"UITableView"], @"dequeueReusableCellWithIdentifier:forIndexPath:",
                   (IMP)am27_Table_dequeueIndexPath, (IMP *)&gOrig_Table_dequeueIndexPath, verbose);
    ok += AM27HookOwned(@"CollectionReusable.didMoveToWindow", @[@"UICollectionReusableView"], @"didMoveToWindow",
                   (IMP)am27_CollectionReusable_didMoveToWindow, (IMP *)&gOrig_CollectionReusable_didMoveToWindow, verbose);
    ok += AM27HookOwned(@"TableCell.didMoveToWindow", @[@"UITableViewCell"], @"didMoveToWindow",
                   (IMP)am27_TableCell_didMoveToWindow, (IMP *)&gOrig_TableCell_didMoveToWindow, verbose);
    ok += AM27HookOwned(@"TableHeaderFooter.didMoveToWindow", @[@"UITableViewHeaderFooterView"], @"didMoveToWindow",
                   (IMP)am27_TableHeaderFooter_didMoveToWindow, (IMP *)&gOrig_TableHeaderFooter_didMoveToWindow, verbose);
    ok += AM27Hook(@"VC.addChildViewController:", @[@"UIViewController"], @"addChildViewController:",
                   (IMP)am27_VC_addChildViewController, (IMP *)&gOrig_VC_addChildViewController, verbose);
    ok += AM27Hook(@"VC.viewWillAppear:", @[@"UIViewController"], @"viewWillAppear:",
                   (IMP)am27_VC_viewWillAppear, (IMP *)&gOrig_VC_viewWillAppear, verbose);
    return ok;
}

#define AM27_ALL_HOOKS_READY(ok) ((ok) >= AM27_SPECIFIC_HOOKS && gAM27ContainerHookMethods >= 2)

static void AM27ScheduleInstall(int attempt) {
    @try {
        BOOL verbose = (attempt >= 30);
        AM27Settings *s = AM27Settings.shared;
        if (!s.enabled || s.safeMode) {
            AM27Log(@"install aborted: disabled/safeMode");
            return;
        }
        int ok = AM27InstallHooksPass(verbose);
        if (AM27_ALL_HOOKS_READY(ok)) {
            AM27Log(@"all hooks ready after %d attempt(s): specific=%d/%d genericContainerMethods=%d",
                    attempt + 1, ok, AM27_SPECIFIC_HOOKS, gAM27ContainerHookMethods);
            AM27InstallM5Hooks(verbose);
            AM27RefreshAll();
            AM27ScheduleMiniPlayerApplyRetries();
            return;
        }
        if (attempt >= 30) {
            AM27Log(@"hook install gave up after 31 attempts: specific=%d/%d genericContainerMethods=%d (missing points skipped, original UI kept)",
                    ok, AM27_SPECIFIC_HOOKS, gAM27ContainerHookMethods);
            AM27InstallM5Hooks(YES);
            AM27RefreshAll();
            AM27ScheduleMiniPlayerApplyRetries();
            return;
        }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            AM27ScheduleInstall(attempt + 1);
        });
    } @catch (NSException *e) {
        AM27LogException(@"ScheduleInstall", e);
    }
}

#pragma mark - Boot

// M8: live settings refresh from the PreferenceBundle (Settings app).
static void AM27PrefsChangedCallback(CFNotificationCenterRef center, void *observer,
                                     CFNotificationName name, const void *object,
                                     CFDictionaryRef userInfo) {
    @autoreleasepool {
        @try {
            AM27Log(@"prefs changed notification received (Darwin)");
            dispatch_async(dispatch_get_main_queue(), ^{
                @try {
                    [AM27Settings.shared reload];
                    AM27RefreshAll();
                    AM27Log(@"settings reloaded live: %@", [AM27Settings.shared summary]);
                } @catch (NSException *e) {
                    AM27LogException(@"PrefsChanged", e);
                }
            });
        } @catch (NSException *e) {
            AM27LogException(@"PrefsChanged.cb", e);
        }
    }
}

__attribute__((constructor)) static void AM27Init(void) {
    @autoreleasepool {
        @try {
            AM27Settings *s = AM27Settings.shared;
            AM27Log(@"==================================================");
            AM27Log(@"AM27 Music %s loaded. %@", AM27_VERSION_STRING, [s summary]);
            if (!s.enabled || s.safeMode) {
                AM27Log(@"disabled by settings (enabled=%d safeMode=%d): no hooks installed, original UI untouched.", s.enabled, s.safeMode);
                return;
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                @try {
                    [[NSNotificationCenter defaultCenter]
                        addObserverForName:UIApplicationDidBecomeActiveNotification
                                    object:nil
                                     queue:[NSOperationQueue mainQueue]
                                usingBlock:^(NSNotification *note) {
                        @try {
                            [AM27Settings.shared reload];
                            AM27RefreshAll();
                            AM27ScheduleMiniPlayerApplyRetries();
                        } @catch (NSException *e) {
                            AM27LogException(@"DidBecomeActive", e);
                        }
                    }];
                    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                                    NULL,
                                                    AM27PrefsChangedCallback,
                                                    CFSTR("com.am27.music.prefsChanged"),
                                                    NULL,
                                                    CFNotificationSuspensionBehaviorDeliverImmediately);
                    AM27ScheduleInstall(0);
                } @catch (NSException *e) {
                    AM27LogException(@"Init.main", e);
                }
            });
        } @catch (NSException *e) {
            AM27LogException(@"Init", e);
        }
    }
}