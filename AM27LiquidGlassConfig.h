//
//  AM27LiquidGlassConfig.h
//  AM27 Music — Liquid Glass floating mini-player constants (v0.9.14)
//
//  Every visual/geometry value from the Liquid Glass spec is centralised here so it can
//  be tweaked in one place. No iOS 26 API (UIGlassEffect / GlassEffectContainer) is used.
//

#ifndef AM27LiquidGlassConfig_h
#define AM27LiquidGlassConfig_h

#pragma mark - Positioning & size

#define AM27LG_WIDTH_RATIO              0.92
#define AM27LG_MAX_WIDTH                640.0
#define AM27LG_MARGIN_PORTRAIT          16.0
#define AM27LG_MARGIN_LANDSCAPE         24.0
#define AM27LG_HEIGHT                   64.0
#define AM27LG_HEIGHT_WITH_PROGRESS     72.0
#define AM27LG_MIN_HEIGHT               48.0
#define AM27LG_CORNER_RADIUS            32.0
#define AM27LG_BOTTOM_OFFSET            12.0
#define AM27LG_PADDING_H                12.0
#define AM27LG_PADDING_V                8.0

#pragma mark - Glass material (light / dark)

#define AM27LG_BLUR_RADIUS              22.0
#define AM27LG_BLUR_SATURATION          1.65
/// Private `_UICustomBlurEffect` is intentionally OFF by default (App Store/private API
/// risk). When 1, the bar attempts it behind @try and silently falls back to
/// UIBlurEffectStyleSystemUltraThinMaterial.
#define AM27LG_USE_PRIVATE_CUSTOM_BLUR  1

#define AM27LG_TINT_LIGHT_WHITE         1.0
#define AM27LG_TINT_LIGHT_ALPHA         0.16
#define AM27LG_TINT_DARK_R               0.1098039   // #1C1C1E
#define AM27LG_TINT_DARK_G               0.1098039
#define AM27LG_TINT_DARK_B               0.1176471
#define AM27LG_TINT_DARK_ALPHA           0.08

#define AM27LG_TOP_HIGHLIGHT_LIGHT_ALPHA 0.42
#define AM27LG_TOP_HIGHLIGHT_DARK_ALPHA  0.28
#define AM27LG_TOP_HIGHLIGHT_HEIGHT_RATIO 0.45
#define AM27LG_BOTTOM_REFLECTION_LIGHT   0.05
#define AM27LG_BOTTOM_REFLECTION_DARK    0.03

#define AM27LG_BORDER_WIDTH              1.0
#define AM27LG_REFRACTION_WIDTH          2.5
#define AM27LG_REFRACTION_ALPHA_LIGHT    0.55
#define AM27LG_REFRACTION_ALPHA_DARK     0.38
#define AM27LG_BORDER_TOP_LIGHT          0.60
#define AM27LG_BORDER_BOTTOM_LIGHT       0.15
#define AM27LG_BORDER_TOP_DARK           0.35
#define AM27LG_BORDER_BOTTOM_DARK        0.08
#define AM27LG_INNER_HIGHLIGHT_LIGHT     0.40
#define AM27LG_INNER_HIGHLIGHT_DARK      0.25

#define AM27LG_SHADOW_LARGE_OPACITY_LIGHT 0.18
#define AM27LG_SHADOW_LARGE_RADIUS_LIGHT  24.0
#define AM27LG_SHADOW_LARGE_OFFSET_Y_LIGHT 8.0
#define AM27LG_SHADOW_SMALL_OPACITY_LIGHT 0.08
#define AM27LG_SHADOW_SMALL_RADIUS_LIGHT  2.0
#define AM27LG_SHADOW_SMALL_OFFSET_Y_LIGHT 1.0
#define AM27LG_SHADOW_LARGE_OPACITY_DARK 0.45
#define AM27LG_SHADOW_LARGE_RADIUS_DARK  28.0
#define AM27LG_SHADOW_LARGE_OFFSET_Y_DARK 10.0
#define AM27LG_SHADOW_SMALL_OPACITY_DARK 0.08

#pragma mark - Artwork

#define AM27LG_ART_SIZE                 48.0
#define AM27LG_ART_MIN_SIZE             36.0
#define AM27LG_ART_RADIUS               10.0
#define AM27LG_ART_MIN_RADIUS           8.0
#define AM27LG_ART_LEFT                 12.0
#define AM27LG_ART_GAP                  12.0
#define AM27LG_ART_SHADOW_OPACITY        0.20
#define AM27LG_ART_SHADOW_RADIUS         6.0
#define AM27LG_ART_SHADOW_OFFSET_Y       2.0

#pragma mark - Typography

#define AM27LG_TITLE_SIZE               15.0
#define AM27LG_TITLE_LINE_HEIGHT        18.0
#define AM27LG_TITLE_TRACKING           -0.2
#define AM27LG_SUB_SIZE                 13.0
#define AM27LG_SUB_LINE_HEIGHT          16.0
#define AM27LG_SUB_ALPHA                0.60
#define AM27LG_TEXT_GAP                 2.0
#define AM27LG_CONTROL_RESERVE          150.0      // spec formula reserve

#pragma mark - Controls

#define AM27LG_ICON_TRANSPORT           20.0
#define AM27LG_ICON_PLAY                22.0
#define AM27LG_ICON_SECONDARY           18.0
#define AM27LG_HIT_TRANSPORT            40.0
#define AM27LG_HIT_PLAY                 44.0
#define AM27LG_HIT_SECONDARY            36.0
#define AM27LG_SPACING_TRANSPORT        4.0
#define AM27LG_SPACING_PLAY             6.0
#define AM27LG_SPACING_SECONDARY         2.0
#define AM27LG_CONTROLS_RIGHT           12.0
#define AM27LG_SECONDARY_ALPHA          0.70

#pragma mark - Progress

#define AM27LG_PROGRESS_HEIGHT          3.0
#define AM27LG_PROGRESS_RADIUS          1.5
#define AM27LG_PROGRESS_TOP_GAP         6.0
#define AM27LG_PROGRESS_SIDE           12.0
#define AM27LG_PROGRESS_TRACK_ALPHA     0.20
#define AM27LG_PROGRESS_FILL_ALPHA      0.90
#define AM27LG_PROGRESS_HIT_HEIGHT      24.0

#pragma mark - Motion

#define AM27LG_PRESS_SCALE              0.92
#define AM27LG_PRESS_DURATION           0.15
#define AM27LG_EXPAND_DAMPING           0.82
#define AM27LG_EXPAND_RESPONSE          0.35
#define AM27LG_MINIMIZE_DURATION        0.20
#define AM27LG_ART_CROSSFADE            0.25

#pragma mark - Optional optical extras (safe defaults)

/// Gyro highlight drift (±8 pt) and 1.04 background refraction are optional in the spec;
/// both are disabled by default to keep iPadOS 16.4.1 safe and deterministic.
#define AM27LG_GYRO_HIGHLIGHT_ENABLED   0
#define AM27LG_GYRO_SHIFT_RANGE         8.0
#define AM27LG_BG_REFRACTION_SCALE      1.04

#endif /* AM27LiquidGlassConfig_h */