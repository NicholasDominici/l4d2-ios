// Flat, non-skeuomorphic vector touch-control skin renderer for iOS & iPhone Duo.
// Crisp architectural vector geometry, flat matte surfaces, zero blur/bevels/shadows,
// generous negative space, and real controller labels for Left 4 Dead 2.
#include <TargetConditionals.h>
#if TARGET_OS_IPHONE
#import "p2_aperture_skin.h"
#import <CoreText/CoreText.h>
#include <math.h>

static UIColor *p2_cyan(CGFloat a)       { return [UIColor colorWithRed:0.00 green:0.66 blue:1.00 alpha:a]; }
static UIColor *p2_orange(CGFloat a)     { return [UIColor colorWithRed:1.00 green:0.48 blue:0.00 alpha:a]; }
static UIColor *p2_ink(CGFloat a)        { return [UIColor colorWithRed:0.05 green:0.07 blue:0.10 alpha:a]; }
// Left 4 Dead 2 palette: authentic HUD / Safe Room infected green + nocturnal obsidian charcoal + restrained crimson.
static UIColor *l4d2_green(CGFloat a)    { return [UIColor colorWithRed:0.46 green:0.80 blue:0.24 alpha:a]; }
static UIColor *l4d2_crimson(CGFloat a)  { return [UIColor colorWithRed:0.86 green:0.24 blue:0.24 alpha:a]; }
static UIColor *l4d2_torch(CGFloat a)    { return [UIColor colorWithRed:0.96 green:0.84 blue:0.48 alpha:a]; }
static UIColor *l4d2_btn_a(CGFloat a)    { return [UIColor colorWithRed:0.46 green:0.80 blue:0.24 alpha:a]; }
static UIColor *l4d2_btn_b(CGFloat a)    { return [UIColor colorWithRed:0.90 green:0.32 blue:0.30 alpha:a]; }
static UIColor *l4d2_btn_x(CGFloat a)    { return [UIColor colorWithRed:0.34 green:0.66 blue:0.96 alpha:a]; }
static UIColor *l4d2_btn_y(CGFloat a)    { return [UIColor colorWithRed:0.95 green:0.74 blue:0.28 alpha:a]; }

static CGImageRef render_flat(CGSize ptSize, CGFloat scale, void (^draw)(CGContextRef ctx, CGSize sz)) {
    CGFloat w = ceil(ptSize.width * scale);
    CGFloat h = ceil(ptSize.height * scale);
    if (w < 2 || h < 2) return NULL;
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(NULL, (size_t)w, (size_t)h, 8, (size_t)w * 4, cs,
                                             kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(cs);
    if (!ctx) return NULL;
    CGContextTranslateCTM(ctx, 0, h);
    CGContextScaleCTM(ctx, scale, -scale);
    CGContextSetAllowsAntialiasing(ctx, true);
    CGContextSetShouldAntialias(ctx, true);
    draw(ctx, ptSize);
    CGImageRef img = CGBitmapContextCreateImage(ctx);
    CGContextRelease(ctx);
    return img;
}

static void draw_label_fit(CGContextRef ctx, NSString *text, CGPoint center, CGFloat size,
                           CGFloat maxWidth, UIFontWeight weight, UIColor *color, CGFloat tracking) {
    if (!text.length || size < 4.0) return;
    CGFloat fitSize = size;
    CTLineRef line = NULL;
    double tw = 0;
    CGFloat asc = 0, desc = 0, lead = 0;
    for (int attempt = 0; attempt < 4; ++attempt) {
        UIFont *font = [UIFont systemFontOfSize:fitSize weight:weight];
        NSDictionary *attrs = @{
            NSFontAttributeName: font,
            NSForegroundColorAttributeName: color,
            NSKernAttributeName: @(tracking),
        };
        NSAttributedString *as = [[NSAttributedString alloc] initWithString:text attributes:attrs];
        if (line) CFRelease(line);
        line = CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)as);
        tw = CTLineGetTypographicBounds(line, &asc, &desc, &lead);
        if (maxWidth <= 0.0 || tw <= maxWidth || fitSize <= 5.5) break;
        fitSize = MAX(5.5, fitSize * (CGFloat)(maxWidth / MAX(tw, 1.0)) * 0.94);
    }
    if (!line) return;
    CGContextSaveGState(ctx);
    CGContextSetTextMatrix(ctx, CGAffineTransformMakeScale(1.0, -1.0));
    CGContextSetTextPosition(ctx, center.x - (CGFloat)tw * 0.5, center.y + (asc - desc) * 0.5);
    CTLineDraw(line, ctx);
    CGContextRestoreGState(ctx);
    CFRelease(line);
}

static void draw_label(CGContextRef ctx, NSString *text, CGPoint center, CGFloat size,
                       UIFontWeight weight, UIColor *color, CGFloat tracking) {
    draw_label_fit(ctx, text, center, size, 0.0, weight, color, tracking);
}

// Flat geometric portal oval glyph (iconic Portal 2 signage style, zero blur/glow).
static void draw_portal_oval(CGContextRef ctx, CGPoint c, CGFloat rx, CGFloat ry,
                             UIColor *stroke, CGFloat lineW) {
    CGContextSaveGState(ctx);
    CGContextSetStrokeColorWithColor(ctx, stroke.CGColor);
    CGContextSetLineWidth(ctx, lineW);
    CGRect r = CGRectMake(c.x - rx, c.y - ry, rx * 2.0, ry * 2.0);
    CGContextStrokeEllipseInRect(ctx, r);
    CGContextRestoreGState(ctx);
}

// Flat minimalist action glyphs (pure crisp strokes, zero gradients/shadows).
static void draw_action_icon(CGContextRef ctx, P2Btn btn, CGPoint c, CGFloat s, UIColor *fg) {
    CGContextSaveGState(ctx);
    CGContextSetStrokeColorWithColor(ctx, fg.CGColor);
    CGContextSetFillColorWithColor(ctx, fg.CGColor);
    CGContextSetLineCap(ctx, kCGLineCapRound);
    CGContextSetLineJoin(ctx, kCGLineJoinRound);
    CGFloat lw = MAX(1.8, s * 0.16);
    CGContextSetLineWidth(ctx, lw);

    switch (btn) {
        case P2_BTN_JUMP: {
            for (int k = 0; k < 2; k++) {
                CGFloat dy = (k == 0 ? -s * 0.22 : s * 0.22);
                CGContextMoveToPoint(ctx, c.x - s * 0.44, c.y + dy + s * 0.16);
                CGContextAddLineToPoint(ctx, c.x, c.y + dy - s * 0.24);
                CGContextAddLineToPoint(ctx, c.x + s * 0.44, c.y + dy + s * 0.16);
            }
            CGContextStrokePath(ctx);
            break;
        }
        case P2_BTN_CROUCH: {
            CGContextMoveToPoint(ctx, c.x - s * 0.42, c.y - s * 0.26);
            CGContextAddLineToPoint(ctx, c.x, c.y + s * 0.16);
            CGContextAddLineToPoint(ctx, c.x + s * 0.42, c.y - s * 0.26);
            CGContextMoveToPoint(ctx, c.x - s * 0.44, c.y + s * 0.42);
            CGContextAddLineToPoint(ctx, c.x + s * 0.44, c.y + s * 0.42);
            CGContextStrokePath(ctx);
            break;
        }
        case P2_BTN_USE: {
            CGFloat r = s * 0.50;
            CGFloat dx = r * 0.866;
            CGFloat dy = r * 0.50;
            CGPoint top = CGPointMake(c.x, c.y - r);
            CGPoint rt  = CGPointMake(c.x + dx, c.y - dy);
            CGPoint rb  = CGPointMake(c.x + dx, c.y + dy);
            CGPoint bot = CGPointMake(c.x, c.y + r);
            CGPoint lb  = CGPointMake(c.x - dx, c.y + dy);
            CGPoint lt  = CGPointMake(c.x - dx, c.y - dy);
            CGContextMoveToPoint(ctx, top.x, top.y);
            CGContextAddLineToPoint(ctx, rt.x, rt.y);
            CGContextAddLineToPoint(ctx, rb.x, rb.y);
            CGContextAddLineToPoint(ctx, bot.x, bot.y);
            CGContextAddLineToPoint(ctx, lb.x, lb.y);
            CGContextAddLineToPoint(ctx, lt.x, lt.y);
            CGContextClosePath(ctx);
            CGContextMoveToPoint(ctx, lt.x, lt.y);
            CGContextAddLineToPoint(ctx, c.x, c.y);
            CGContextAddLineToPoint(ctx, rt.x, rt.y);
            CGContextMoveToPoint(ctx, c.x, c.y);
            CGContextAddLineToPoint(ctx, bot.x, bot.y);
            CGContextStrokePath(ctx);
            break;
        }
        case P2_BTN_ZOOM: {
            CGFloat r = s * 0.36;
            CGContextStrokeEllipseInRect(ctx, CGRectMake(c.x - r, c.y - r, r * 2.0, r * 2.0));
            CGFloat t0 = r * 0.55, t1 = s * 0.56;
            CGContextMoveToPoint(ctx, c.x, c.y - t1); CGContextAddLineToPoint(ctx, c.x, c.y - t0);
            CGContextMoveToPoint(ctx, c.x, c.y + t0); CGContextAddLineToPoint(ctx, c.x, c.y + t1);
            CGContextMoveToPoint(ctx, c.x - t1, c.y); CGContextAddLineToPoint(ctx, c.x - t0, c.y);
            CGContextMoveToPoint(ctx, c.x + t0, c.y); CGContextAddLineToPoint(ctx, c.x + t1, c.y);
            CGContextStrokePath(ctx);
            break;
        }
        default:
            break;
    }
    CGContextRestoreGState(ctx);
}

// Flat geometric menu glyph (three crisp horizontal lines).
static void draw_flat_menu_icon(CGContextRef ctx, CGPoint c, CGFloat h, UIColor *fg) {
    CGContextSaveGState(ctx);
    CGContextSetStrokeColorWithColor(ctx, fg.CGColor);
    CGContextSetLineCap(ctx, kCGLineCapRound);
    CGFloat lw = MAX(1.5, h * 0.14);
    CGContextSetLineWidth(ctx, lw);
    CGFloat hw = h * 0.62;
    CGFloat dy = h * 0.34;
    for (int i = -1; i <= 1; i++) {
        CGFloat y = c.y + (CGFloat)i * dy;
        CGContextMoveToPoint(ctx, c.x - hw, y);
        CGContextAddLineToPoint(ctx, c.x + hw, y);
    }
    CGContextStrokePath(ctx);
    CGContextRestoreGState(ctx);
}

// Flat minimalist flashlight glyph (angled torch body + head + 3 short rays).
static void draw_flat_flashlight_icon(CGContextRef ctx, CGPoint c, CGFloat s, UIColor *fg) {
    CGContextSaveGState(ctx);
    CGContextTranslateCTM(ctx, c.x, c.y);
    CGContextRotateCTM(ctx, -M_PI * 0.20);
    CGContextSetFillColorWithColor(ctx, fg.CGColor);
    CGContextSetStrokeColorWithColor(ctx, fg.CGColor);
    CGContextSetLineCap(ctx, kCGLineCapRound);
    CGContextSetLineJoin(ctx, kCGLineJoinRound);

    // Tapered handle + flared lens head (single crisp flat silhouette)
    CGFloat bx0 = -s * 0.56, bx1 = s * 0.04;
    CGFloat bw = s * 0.16;
    CGFloat hx1 = s * 0.24, hw = s * 0.28;
    CGContextBeginPath(ctx);
    CGContextMoveToPoint(ctx, bx0, -bw);
    CGContextAddLineToPoint(ctx, bx1, -bw);
    CGContextAddLineToPoint(ctx, hx1, -hw);
    CGContextAddLineToPoint(ctx, hx1,  hw);
    CGContextAddLineToPoint(ctx, bx1,  bw);
    CGContextAddLineToPoint(ctx, bx0,  bw);
    CGContextClosePath(ctx);
    CGContextFillPath(ctx);

    // Three clean short beam rays
    CGFloat lw = MAX(1.25, s * 0.095);
    CGContextSetLineWidth(ctx, lw);
    CGFloat rx0 = hx1 + s * 0.14;
    CGFloat rx1 = hx1 + s * 0.36;
    CGContextMoveToPoint(ctx, rx0, 0.0);
    CGContextAddLineToPoint(ctx, rx1 + s * 0.04, 0.0);
    CGContextMoveToPoint(ctx, rx0, -s * 0.18);
    CGContextAddLineToPoint(ctx, rx1, -s * 0.29);
    CGContextMoveToPoint(ctx, rx0,  s * 0.18);
    CGContextAddLineToPoint(ctx, rx1,  s * 0.29);
    CGContextStrokePath(ctx);

    CGContextRestoreGState(ctx);
}

// Authentic Aperture Laboratories 8-blade camera shutter iris logo.
// Exact geometric construction: outer circle of radius R minus centered regular octagon
// (apothem a = 0.37*R) and 8 uniform constant-width tangent slits (width g = 0.068*R).
static void draw_flat_aperture_mark(CGContextRef ctx, CGPoint c, CGFloat r, UIColor *color) {
    if (r < 4.0) return;
    CGRect layerRect = CGRectMake(c.x - r - 2.0, c.y - r - 2.0, (r + 2.0) * 2.0, (r + 2.0) * 2.0);
    CGContextSaveGState(ctx);
    CGContextBeginTransparencyLayerWithRect(ctx, layerRect, NULL);

    CGContextSetFillColorWithColor(ctx, color.CGColor);
    CGContextFillEllipseInRect(ctx, CGRectMake(c.x - r, c.y - r, r * 2.0, r * 2.0));

    CGContextSetBlendMode(ctx, kCGBlendModeClear);
    const CGFloat a = r * 0.37;
    const CGFloat rIn = a / cos(M_PI / 8.0);
    const CGFloat g = r * 0.068;

    CGMutablePathRef oct = CGPathCreateMutable();
    for (int i = 0; i < 8; i++) {
        CGFloat ang = (CGFloat)i * (M_PI / 4.0) + (M_PI / 8.0);
        CGPoint pt = CGPointMake(c.x + cos(ang) * rIn, c.y + sin(ang) * rIn);
        if (i == 0) CGPathMoveToPoint(oct, NULL, pt.x, pt.y);
        else CGPathAddLineToPoint(oct, NULL, pt.x, pt.y);
    }
    CGPathCloseSubpath(oct);
    CGContextAddPath(ctx, oct);
    CGContextFillPath(ctx);
    CGPathRelease(oct);

    CGContextSetLineWidth(ctx, g);
    CGContextSetLineCap(ctx, kCGLineCapButt);
    for (int i = 0; i < 8; i++) {
        CGFloat theta = (CGFloat)i * (M_PI / 4.0) - M_PI_2;
        CGFloat nx = cos(theta), ny = sin(theta);
        CGFloat tx = -ny, ty = nx;
        CGFloat d = a - g * 0.5;
        CGFloat x0 = c.x + nx * d;
        CGFloat y0 = c.y + ny * d;
        CGFloat x1 = x0 + tx * (r * 1.25);
        CGFloat y1 = y0 + ty * (r * 1.25);
        CGContextMoveToPoint(ctx, x0, y0);
        CGContextAddLineToPoint(ctx, x1, y1);
    }
    CGContextStrokePath(ctx);

    CGContextEndTransparencyLayer(ctx);
    CGContextRestoreGState(ctx);
}

// Precision geometric Biohazard trefoil watermark for L4D2 (canonical Charles Baldwin 1966
// open-claw construction). Drawn 100% opaque inside the transparency layer with group alpha
// applied once on the layer itself so overlapping shapes have perfectly uniform opacity.
static void draw_flat_biohazard_mark(CGContextRef ctx, CGPoint c, CGFloat r, UIColor *color) {
    if (r < 6.0) return;
    CGFloat alpha = 1.0;
    [color getRed:NULL green:NULL blue:NULL alpha:&alpha];
    UIColor *opaque = [color colorWithAlphaComponent:1.0];

    CGRect layerRect = CGRectMake(c.x - r * 1.25, c.y - r * 1.25, r * 2.5, r * 2.5);
    CGContextSaveGState(ctx);
    CGContextSetAlpha(ctx, alpha);
    CGContextBeginTransparencyLayerWithRect(ctx, layerRect, NULL);
    CGContextSetAlpha(ctx, 1.0);

    // 1. Three outer trefoil discs + inner connecting ring (all 100% opaque -> zero overlap seams)
    CGContextSetFillColorWithColor(ctx, opaque.CGColor);
    const CGFloat outerDist = r * 0.41;
    const CGFloat outerRad  = r * 0.50;
    for (int i = 0; i < 3; i++) {
        CGFloat ang = -M_PI_2 + (CGFloat)i * (2.0 * M_PI / 3.0);
        CGFloat ox = c.x + cos(ang) * outerDist;
        CGFloat oy = c.y + sin(ang) * outerDist;
        CGContextFillEllipseInRect(ctx, CGRectMake(ox - outerRad, oy - outerRad, outerRad * 2.0, outerRad * 2.0));
    }
    CGContextSetStrokeColorWithColor(ctx, opaque.CGColor);
    CGContextSetLineWidth(ctx, r * 0.11);
    CGFloat ringR = r * 0.44;
    CGContextStrokeEllipseInRect(ctx, CGRectMake(c.x - ringR, c.y - ringR, ringR * 2.0, ringR * 2.0));

    // 2. Subtract shifted inner discs (crisp open claws), central void, and 3 radial slits
    CGContextSetBlendMode(ctx, kCGBlendModeClear);
    const CGFloat cutDist = r * 0.58;
    const CGFloat cutRad  = r * 0.39;
    for (int i = 0; i < 3; i++) {
        CGFloat ang = -M_PI_2 + (CGFloat)i * (2.0 * M_PI / 3.0);
        CGFloat cx0 = c.x + cos(ang) * cutDist;
        CGFloat cy0 = c.y + sin(ang) * cutDist;
        CGContextFillEllipseInRect(ctx, CGRectMake(cx0 - cutRad, cy0 - cutRad, cutRad * 2.0, cutRad * 2.0));
    }
    const CGFloat coreR = r * 0.155;
    CGContextFillEllipseInRect(ctx, CGRectMake(c.x - coreR, c.y - coreR, coreR * 2.0, coreR * 2.0));

    CGContextSetLineWidth(ctx, r * 0.068);
    CGContextSetLineCap(ctx, kCGLineCapButt);
    for (int i = 0; i < 3; i++) {
        CGFloat ang = M_PI_2 + (CGFloat)i * (2.0 * M_PI / 3.0);
        CGContextMoveToPoint(ctx, c.x, c.y);
        CGContextAddLineToPoint(ctx, c.x + cos(ang) * (r * 0.35), c.y + sin(ang) * (r * 0.35));
    }
    CGContextStrokePath(ctx);

    CGContextEndTransparencyLayer(ctx);
    CGContextRestoreGState(ctx);
}

// ---- Flat Sprite Builders ----

static CGImageRef make_flat_deck(P2FlatSkinGeometry g, CGFloat scale) {
    CGSize sz = g.deckRect.size;
    if (sz.width < 40 || sz.height < 40) return NULL;
    return render_flat(sz, scale, ^(CGContextRef ctx, CGSize s) {
        CGFloat u = g.unit;
        BOOL l4 = g.isL4D2;
        CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();

        // 1. Deep OLED-friendly matte wash (midnight-slate for Portal 2, nocturnal charcoal for L4D2)
        NSArray *baseColors = l4
            ? @[
                (__bridge id)[UIColor colorWithRed:0.042 green:0.048 blue:0.044 alpha:1.0].CGColor,
                (__bridge id)[UIColor colorWithRed:0.058 green:0.066 blue:0.061 alpha:1.0].CGColor,
                (__bridge id)[UIColor colorWithRed:0.036 green:0.041 blue:0.038 alpha:1.0].CGColor,
              ]
            : @[
                (__bridge id)[UIColor colorWithRed:0.048 green:0.058 blue:0.078 alpha:1.0].CGColor,
                (__bridge id)[UIColor colorWithRed:0.068 green:0.080 blue:0.106 alpha:1.0].CGColor,
                (__bridge id)[UIColor colorWithRed:0.045 green:0.052 blue:0.070 alpha:1.0].CGColor,
              ];
        const CGFloat baseLocs[3] = {0.0, 0.52, 1.0};
        CGGradientRef baseGrad = CGGradientCreateWithColors(cs, (__bridge CFArrayRef)baseColors, baseLocs);
        CGContextDrawLinearGradient(ctx, baseGrad, CGPointMake(0, 0), CGPointMake(0, s.height), 0);
        CGGradientRelease(baseGrad);

        // 2. Soft ambient mist (Cyan/Orange for Portal 2; restrained L4D2 HUD green glow for L4D2)
        CGFloat seamY = MAX(0.0, g.foldLineY - g.deckRect.origin.y);
        CGFloat mistR = MAX(s.width * 0.56, 220.0);
        const CGFloat mistLocs[2] = {0.0, 1.0};

        if (l4) {
            NSArray *centerMist = @[
                (__bridge id)l4d2_green(0.060).CGColor,
                (__bridge id)l4d2_green(0.0).CGColor,
            ];
            CGGradientRef mg = CGGradientCreateWithColors(cs, (__bridge CFArrayRef)centerMist, mistLocs);
            CGPoint mistC = CGPointMake(s.width * 0.5, seamY + s.height * 0.28);
            CGContextDrawRadialGradient(ctx, mg, mistC, 0, mistC, MAX(s.width * 0.62, 240.0), 0);
            CGGradientRelease(mg);
        } else {
            UIColor *leftAccent  = p2_cyan(1.0);
            UIColor *rightAccent = p2_orange(1.0);

            NSArray *leftMist = @[
                (__bridge id)[leftAccent colorWithAlphaComponent:0.085].CGColor,
                (__bridge id)[leftAccent colorWithAlphaComponent:0.0].CGColor,
            ];
            CGGradientRef cg = CGGradientCreateWithColors(cs, (__bridge CFArrayRef)leftMist, mistLocs);
            CGPoint leftMistC = CGPointMake(s.width * 0.14, seamY + s.height * 0.16);
            CGContextDrawRadialGradient(ctx, cg, leftMistC, 0, leftMistC, mistR, 0);
            CGGradientRelease(cg);

            NSArray *rightMist = @[
                (__bridge id)[rightAccent colorWithAlphaComponent:0.080].CGColor,
                (__bridge id)[rightAccent colorWithAlphaComponent:0.0].CGColor,
            ];
            CGGradientRef og = CGGradientCreateWithColors(cs, (__bridge CFArrayRef)rightMist, mistLocs);
            CGPoint rightMistC = CGPointMake(s.width * 0.86, seamY + s.height * 0.16);
            CGContextDrawRadialGradient(ctx, og, rightMistC, 0, rightMistC, mistR, 0);
            CGGradientRelease(og);
        }

        // 3. Whisper-quiet architectural dot field
        CGFloat step = MAX(22.0 * u, 18.0);
        CGFloat dotR = 0.85;
        CGFloat cx = s.width * 0.5;
        CGFloat cy = l4
            ? (seamY + (s.height - seamY) * 0.44)
            : (seamY + (s.height - seamY) * 0.52);
        CGFloat maxDist = hypot(s.width * 0.55, s.height * 0.55);
        for (CGFloat y = seamY + step; y < s.height - 10.0; y += step) {
            for (CGFloat x = step * 0.8; x < s.width - 10.0; x += step) {
                CGFloat d = hypot(x - cx, y - cy) / MAX(maxDist, 1.0);
                CGFloat a = MAX(0.0, (1.0 - d * 1.15)) * (l4 ? 0.068 : 0.085);
                if (a > 0.01) {
                    CGContextSetFillColorWithColor(ctx, [UIColor colorWithWhite:1.0 alpha:a].CGColor);
                    CGContextFillEllipseInRect(ctx, CGRectMake(x - dotR, y - dotR, dotR * 2.0, dotR * 2.0));
                }
            }
        }

        // 4. Center flat architectural watermark (Aperture iris for Portal 2, uniform Biohazard trefoil for L4D2)
        if (l4) {
            draw_flat_biohazard_mark(ctx, CGPointMake(cx, cy), MIN(50.0 * u, s.height * 0.155),
                                     l4d2_green(0.11));
        } else {
            draw_flat_aperture_mark(ctx, CGPointMake(cx, cy), MIN(54.0 * u, s.height * 0.17),
                                    [UIColor colorWithRed:0.88 green:0.94 blue:1.0 alpha:0.11]);
        }

        // 5. Razor-clean 1.5 pt fold seam (Cyan/Orange for Portal 2, L4D2 HUD green taper for L4D2)
        NSArray *seamColors = l4
            ? @[
                (__bridge id)l4d2_green(0.24).CGColor,
                (__bridge id)l4d2_green(0.68).CGColor,
                (__bridge id)l4d2_green(0.68).CGColor,
                (__bridge id)l4d2_green(0.24).CGColor,
              ]
            : @[
                (__bridge id)p2_cyan(0.82).CGColor,
                (__bridge id)p2_cyan(0.45).CGColor,
                (__bridge id)p2_orange(0.45).CGColor,
                (__bridge id)p2_orange(0.85).CGColor,
              ];
        const CGFloat seamLocs[4] = {0.0, 0.46, 0.54, 1.0};
        CGGradientRef sg = CGGradientCreateWithColors(cs, (__bridge CFArrayRef)seamColors, seamLocs);
        CGContextSaveGState(ctx);
        CGContextClipToRect(ctx, CGRectMake(0, seamY, s.width, 1.5));
        CGContextDrawLinearGradient(ctx, sg, CGPointMake(0, seamY), CGPointMake(s.width, seamY), 0);
        CGContextRestoreGState(ctx);
        CGGradientRelease(sg);

        CGColorSpaceRelease(cs);
    });
}

// Portal 2 flat round action button (icon + label).
static CGImageRef make_flat_round_button(P2Btn btn, NSString *label, CGFloat r, CGFloat scale,
                                         BOOL isDeck, BOOL isL4D2, BOOL pressed, BOOL latched) {
    CGFloat pad = 2.0;
    CGSize sz = CGSizeMake(r * 2.0 + pad * 2.0, r * 2.0 + pad * 2.0);
    return render_flat(sz, scale, ^(CGContextRef ctx, CGSize s) {
        CGPoint c = CGPointMake(s.width * 0.5, s.height * 0.5);
        CGRect rc = CGRectMake(c.x - r, c.y - r, r * 2.0, r * 2.0);

        UIColor *fill;
        UIColor *stroke;
        UIColor *fg;
        CGFloat lw = 1.4;
        UIColor *latchAccent = isL4D2 ? l4d2_green(1.0) : p2_cyan(1.0);

        if (pressed) {
            fill   = [UIColor colorWithWhite:0.95 alpha:0.96];
            stroke = [UIColor colorWithWhite:1.00 alpha:1.00];
            fg     = p2_ink(0.95);
            lw     = 1.6;
        } else if (latched) {
            fill   = [latchAccent colorWithAlphaComponent:(isDeck ? 0.24 : 0.30)];
            stroke = [latchAccent colorWithAlphaComponent:0.95];
            fg     = [UIColor colorWithWhite:0.98 alpha:0.98];
            lw     = 1.8;
        } else {
            fill   = isDeck ? [UIColor colorWithRed:0.135 green:0.158 blue:0.196 alpha:1.0]
                            : [UIColor colorWithRed:0.055 green:0.062 blue:0.075 alpha:0.44];
            stroke = [UIColor colorWithWhite:1.0 alpha:(isDeck ? 0.20 : 0.34)];
            fg     = [UIColor colorWithWhite:0.95 alpha:(isDeck ? 0.92 : 0.90)];
        }

        CGContextSetFillColorWithColor(ctx, fill.CGColor);
        CGContextFillEllipseInRect(ctx, rc);
        CGContextSetStrokeColorWithColor(ctx, stroke.CGColor);
        CGContextSetLineWidth(ctx, lw);
        CGContextStrokeEllipseInRect(ctx, CGRectInset(rc, lw * 0.5, lw * 0.5));

        draw_action_icon(ctx, btn, CGPointMake(c.x, c.y - r * 0.18), r * 0.60, fg);
        if (label.length) {
            draw_label_fit(ctx, label, CGPointMake(c.x, c.y + r * 0.42), MAX(r * 0.25, 6.4),
                           r * 1.42, UIFontWeightSemibold,
                           [fg colorWithAlphaComponent:(pressed ? 0.94 : 0.78)], 0.35);
        }
    });
}

// L4D2 flat round controller face button: crisp A / B / X / Y in Portal 2 flat matte style.
static CGImageRef make_flat_l4d2_face_button(P2Btn btn, CGFloat r, CGFloat scale,
                                             BOOL isDeck, BOOL pressed, BOOL latched) {
    NSString *letter = @"A";
    UIColor *tint = l4d2_btn_a(1.0);
    switch (btn) {
        case P2_BTN_JUMP:   letter = @"A"; tint = l4d2_btn_a(1.0); break;
        case P2_BTN_CROUCH: letter = @"B"; tint = l4d2_btn_b(1.0); break;
        case P2_BTN_USE:    letter = @"X"; tint = l4d2_btn_x(1.0); break;
        case P2_BTN_ZOOM:   letter = @"Y"; tint = l4d2_btn_y(1.0); break;
        default: break;
    }

    CGFloat pad = 2.0;
    CGSize sz = CGSizeMake(r * 2.0 + pad * 2.0, r * 2.0 + pad * 2.0);
    return render_flat(sz, scale, ^(CGContextRef ctx, CGSize s) {
        CGPoint c = CGPointMake(s.width * 0.5, s.height * 0.5);
        CGRect rc = CGRectMake(c.x - r, c.y - r, r * 2.0, r * 2.0);

        UIColor *fill;
        UIColor *stroke;
        UIColor *fg;
        CGFloat lw = 1.4;

        if (pressed) {
            fill   = [UIColor colorWithWhite:0.95 alpha:0.96];
            stroke = [UIColor colorWithWhite:1.00 alpha:1.00];
            fg     = p2_ink(0.95);
            lw     = 1.6;
        } else if (latched) {
            fill   = [tint colorWithAlphaComponent:(isDeck ? 0.24 : 0.32)];
            stroke = [tint colorWithAlphaComponent:0.95];
            fg     = [UIColor colorWithWhite:0.98 alpha:0.98];
            lw     = 1.8;
        } else {
            fill   = isDeck ? [UIColor colorWithRed:0.102 green:0.114 blue:0.108 alpha:1.0]
                            : [UIColor colorWithRed:0.048 green:0.056 blue:0.052 alpha:0.44];
            stroke = [tint colorWithAlphaComponent:(isDeck ? 0.34 : 0.44)];
            fg     = [tint colorWithAlphaComponent:(isDeck ? 0.96 : 0.94)];
        }

        CGContextSetFillColorWithColor(ctx, fill.CGColor);
        CGContextFillEllipseInRect(ctx, rc);
        CGContextSetStrokeColorWithColor(ctx, stroke.CGColor);
        CGContextSetLineWidth(ctx, lw);
        CGContextStrokeEllipseInRect(ctx, CGRectInset(rc, lw * 0.5, lw * 0.5));

        CGFloat fs = MAX(r * 0.78, 12.0);
        draw_label(ctx, letter, CGPointMake(c.x, c.y + 0.5), fs, UIFontWeightBold, fg, 0.0);
    });
}

// Portal 2 flat trigger pill (BLUE / ORANGE).
static CGImageRef make_flat_portal_trigger(BOOL isBlue, CGSize rectSize, CGFloat scale,
                                           BOOL isDeck, BOOL pressed) {
    CGFloat pad = 2.0;
    CGSize sz = CGSizeMake(rectSize.width + pad * 2.0, rectSize.height + pad * 2.0);
    return render_flat(sz, scale, ^(CGContextRef ctx, CGSize s) {
        (void)s;
        CGRect rc = CGRectMake(pad, pad, rectSize.width, rectSize.height);
        CGFloat cr = rc.size.height * 0.5;
        CGPathRef path = CGPathCreateWithRoundedRect(rc, cr, cr, NULL);

        UIColor *accent = isBlue ? p2_cyan(1.0) : p2_orange(1.0);
        UIColor *fill = pressed
            ? accent
            : (isBlue ? p2_cyan(isDeck ? 0.16 : 0.22) : p2_orange(isDeck ? 0.16 : 0.22));
        UIColor *baseDark = isDeck
            ? [UIColor colorWithRed:0.11 green:0.13 blue:0.17 alpha:1.0]
            : [UIColor colorWithRed:0.05 green:0.07 blue:0.09 alpha:0.38];
        UIColor *fg = pressed ? p2_ink(0.95) : [UIColor colorWithWhite:0.97 alpha:0.95];

        if (!pressed) {
            CGContextSetFillColorWithColor(ctx, baseDark.CGColor);
            CGContextAddPath(ctx, path);
            CGContextFillPath(ctx);
        }
        CGContextSetFillColorWithColor(ctx, fill.CGColor);
        CGContextAddPath(ctx, path);
        CGContextFillPath(ctx);

        CGFloat lw = pressed ? 1.8 : 1.5;
        CGContextSetStrokeColorWithColor(ctx, (pressed ? UIColor.whiteColor : accent).CGColor);
        CGContextSetLineWidth(ctx, lw);
        CGPathRef insetP = CGPathCreateWithRoundedRect(CGRectInset(rc, lw * 0.5, lw * 0.5),
                                                       MAX(cr - lw * 0.5, 1.0), MAX(cr - lw * 0.5, 1.0), NULL);
        CGContextAddPath(ctx, insetP);
        CGContextStrokePath(ctx);
        CGPathRelease(insetP);
        CGPathRelease(path);

        CGFloat ry = rc.size.height * 0.28;
        CGFloat rx = ry * 0.56;
        CGFloat ovalX = CGRectGetMinX(rc) + rc.size.height * 0.40;
        CGFloat midY  = CGRectGetMidY(rc);
        draw_portal_oval(ctx, CGPointMake(ovalX, midY), rx, ry,
                         pressed ? p2_ink(0.92) : accent, MAX(1.8, rc.size.height * 0.065));

        NSString *text = isBlue ? @"BLUE" : @"ORANGE";
        CGFloat textMidX = (ovalX + rx + 4.0 + CGRectGetMaxX(rc) - rc.size.height * 0.22) * 0.5;
        CGFloat fs = MIN(rc.size.height * 0.29, 11.0);
        draw_label(ctx, text, CGPointMake(textMidX, midY), fs, UIFontWeightBold, fg, 0.6);
    });
}

// L4D2 flat shoulder trigger capsule (matching clean hardware LT / RT pills).
static CGImageRef make_flat_l4d2_trigger(BOOL isLeft, CGSize rectSize, CGFloat scale,
                                         BOOL isDeck, BOOL pressed) {
    CGFloat pad = 2.0;
    CGSize sz = CGSizeMake(rectSize.width + pad * 2.0, rectSize.height + pad * 2.0);
    return render_flat(sz, scale, ^(CGContextRef ctx, CGSize s) {
        (void)s;
        CGRect rc = CGRectMake(pad, pad, rectSize.width, rectSize.height);
        CGFloat cr = rc.size.height * 0.5;
        CGPathRef path = CGPathCreateWithRoundedRect(rc, cr, cr, NULL);

        UIColor *fill = pressed
            ? l4d2_green(0.96)
            : (isDeck ? [UIColor colorWithRed:0.102 green:0.114 blue:0.108 alpha:1.0]
                      : [UIColor colorWithRed:0.048 green:0.056 blue:0.052 alpha:0.44]);
        UIColor *stroke = pressed
            ? UIColor.whiteColor
            : [UIColor colorWithWhite:1.0 alpha:(isDeck ? 0.22 : 0.34)];
        UIColor *fg = pressed ? p2_ink(0.95) : [UIColor colorWithWhite:0.95 alpha:0.94];

        CGContextSetFillColorWithColor(ctx, fill.CGColor);
        CGContextAddPath(ctx, path);
        CGContextFillPath(ctx);

        CGFloat lw = pressed ? 1.6 : 1.3;
        CGContextSetStrokeColorWithColor(ctx, stroke.CGColor);
        CGContextSetLineWidth(ctx, lw);
        CGPathRef insetP = CGPathCreateWithRoundedRect(CGRectInset(rc, lw * 0.5, lw * 0.5),
                                                       MAX(cr - lw * 0.5, 1.0), MAX(cr - lw * 0.5, 1.0), NULL);
        CGContextAddPath(ctx, insetP);
        CGContextStrokePath(ctx);
        CGPathRelease(insetP);
        CGPathRelease(path);

        CGFloat fs = MIN(rc.size.height * 0.44, 13.0);
        draw_label(ctx, isLeft ? @"LT" : @"RT",
                   CGPointMake(CGRectGetMidX(rc), CGRectGetMidY(rc) + 0.3),
                   fs, UIFontWeightBold, fg, 0.9);
    });
}

static CGImageRef make_flat_system_pill(NSString *label, CGSize rectSize, CGFloat scale,
                                        BOOL isDeck, BOOL pressed) {
    CGFloat pad = 2.0;
    CGSize sz = CGSizeMake(rectSize.width + pad * 2.0, rectSize.height + pad * 2.0);
    return render_flat(sz, scale, ^(CGContextRef ctx, CGSize s) {
        (void)s;
        CGRect rc = CGRectMake(pad, pad, rectSize.width, rectSize.height);
        CGFloat cr = rc.size.height * 0.5;
        CGPathRef path = CGPathCreateWithRoundedRect(rc, cr, cr, NULL);

        UIColor *fill = pressed
            ? [UIColor colorWithWhite:0.95 alpha:0.95]
            : (isDeck ? [UIColor colorWithRed:0.13 green:0.15 blue:0.19 alpha:1.0]
                      : [UIColor colorWithRed:0.055 green:0.070 blue:0.095 alpha:0.42]);
        UIColor *stroke = pressed
            ? UIColor.whiteColor
            : [UIColor colorWithWhite:1.0 alpha:(isDeck ? 0.18 : 0.30)];
        UIColor *fg = pressed ? p2_ink(0.95) : [UIColor colorWithWhite:0.93 alpha:0.88];

        CGContextSetFillColorWithColor(ctx, fill.CGColor);
        CGContextAddPath(ctx, path);
        CGContextFillPath(ctx);

        CGContextSetStrokeColorWithColor(ctx, stroke.CGColor);
        CGContextSetLineWidth(ctx, 1.2);
        CGPathRef insetP = CGPathCreateWithRoundedRect(CGRectInset(rc, 0.6, 0.6),
                                                       MAX(cr - 0.6, 1.0), MAX(cr - 0.6, 1.0), NULL);
        CGContextAddPath(ctx, insetP);
        CGContextStrokePath(ctx);
        CGPathRelease(insetP);
        CGPathRelease(path);

        CGFloat fs = MIN(rc.size.height * 0.38, 10.5);
        draw_label(ctx, label, CGPointMake(CGRectGetMidX(rc), CGRectGetMidY(rc)),
                   fs, UIFontWeightSemibold, fg, 0.7);
    });
}

// L4D2 flat CO-OP pill (Portal 2 system pill with clean status dot when hosting/nearby).
static CGImageRef make_flat_l4d2_coop_pill(BOOL hosting, int nearbyCount, CGSize rectSize,
                                           CGFloat scale, BOOL isDeck, BOOL pressed) {
    BOOL live = hosting || nearbyCount > 0;
    NSString *text = hosting ? @"HOST"
        : (nearbyCount > 0 ? [NSString stringWithFormat:@"LAN %d", nearbyCount] : @"CO-OP");

    CGFloat pad = 2.0;
    CGSize sz = CGSizeMake(rectSize.width + pad * 2.0, rectSize.height + pad * 2.0);
    return render_flat(sz, scale, ^(CGContextRef ctx, CGSize s) {
        (void)s;
        CGRect rc = CGRectMake(pad, pad, rectSize.width, rectSize.height);
        CGFloat cr = rc.size.height * 0.5;
        CGPathRef path = CGPathCreateWithRoundedRect(rc, cr, cr, NULL);

        UIColor *baseDark = isDeck
            ? [UIColor colorWithRed:0.102 green:0.114 blue:0.108 alpha:1.0]
            : [UIColor colorWithRed:0.048 green:0.056 blue:0.052 alpha:0.42];
        UIColor *fill = pressed
            ? [UIColor colorWithWhite:0.95 alpha:0.95]
            : (live ? l4d2_green(isDeck ? 0.16 : 0.22) : baseDark);
        UIColor *stroke = pressed
            ? UIColor.whiteColor
            : (live ? l4d2_green(0.76) : [UIColor colorWithWhite:1.0 alpha:(isDeck ? 0.18 : 0.30)]);
        UIColor *fg = pressed ? p2_ink(0.95) : [UIColor colorWithWhite:0.93 alpha:0.90];

        if (!pressed && live) {
            CGContextSetFillColorWithColor(ctx, baseDark.CGColor);
            CGContextAddPath(ctx, path);
            CGContextFillPath(ctx);
        }
        CGContextSetFillColorWithColor(ctx, fill.CGColor);
        CGContextAddPath(ctx, path);
        CGContextFillPath(ctx);

        CGContextSetStrokeColorWithColor(ctx, stroke.CGColor);
        CGContextSetLineWidth(ctx, 1.2);
        CGPathRef insetP = CGPathCreateWithRoundedRect(CGRectInset(rc, 0.6, 0.6),
                                                       MAX(cr - 0.6, 1.0), MAX(cr - 0.6, 1.0), NULL);
        CGContextAddPath(ctx, insetP);
        CGContextStrokePath(ctx);
        CGPathRelease(insetP);
        CGPathRelease(path);

        CGFloat midY = CGRectGetMidY(rc);
        CGFloat fs = MIN(rc.size.height * 0.38, 10.2);
        if (live) {
            CGFloat dr = 2.4;
            CGFloat dotX = CGRectGetMinX(rc) + rc.size.height * 0.42;
            CGContextSetFillColorWithColor(ctx, (pressed ? p2_ink(0.90) : l4d2_green(0.98)).CGColor);
            CGContextFillEllipseInRect(ctx, CGRectMake(dotX - dr, midY - dr, dr * 2.0, dr * 2.0));
            CGFloat textX = (dotX + dr + 3.0 + CGRectGetMaxX(rc) - rc.size.height * 0.24) * 0.5;
            draw_label_fit(ctx, text, CGPointMake(textX, midY), fs, rc.size.width * 0.64, UIFontWeightSemibold, fg, 0.6);
        } else {
            draw_label_fit(ctx, text, CGPointMake(CGRectGetMidX(rc), midY), fs, rc.size.width * 0.78, UIFontWeightSemibold, fg, 0.6);
        }
    });
}

// L4D2 flat Menu pill (clean ≡ icon only, zero action word).
static CGImageRef make_flat_l4d2_menu_pill(CGSize rectSize, CGFloat scale, BOOL isDeck, BOOL pressed) {
    CGFloat pad = 2.0;
    CGSize sz = CGSizeMake(rectSize.width + pad * 2.0, rectSize.height + pad * 2.0);
    return render_flat(sz, scale, ^(CGContextRef ctx, CGSize s) {
        (void)s;
        CGRect rc = CGRectMake(pad, pad, rectSize.width, rectSize.height);
        CGFloat cr = rc.size.height * 0.5;
        CGPathRef path = CGPathCreateWithRoundedRect(rc, cr, cr, NULL);

        UIColor *fill = pressed
            ? [UIColor colorWithWhite:0.95 alpha:0.95]
            : (isDeck ? [UIColor colorWithRed:0.102 green:0.114 blue:0.108 alpha:1.0]
                      : [UIColor colorWithRed:0.048 green:0.056 blue:0.052 alpha:0.42]);
        UIColor *stroke = pressed
            ? UIColor.whiteColor
            : [UIColor colorWithWhite:1.0 alpha:(isDeck ? 0.18 : 0.30)];
        UIColor *fg = pressed ? p2_ink(0.95) : [UIColor colorWithWhite:0.93 alpha:0.88];

        CGContextSetFillColorWithColor(ctx, fill.CGColor);
        CGContextAddPath(ctx, path);
        CGContextFillPath(ctx);

        CGContextSetStrokeColorWithColor(ctx, stroke.CGColor);
        CGContextSetLineWidth(ctx, 1.2);
        CGPathRef insetP = CGPathCreateWithRoundedRect(CGRectInset(rc, 0.6, 0.6),
                                                       MAX(cr - 0.6, 1.0), MAX(cr - 0.6, 1.0), NULL);
        CGContextAddPath(ctx, insetP);
        CGContextStrokePath(ctx);
        CGPathRelease(insetP);
        CGPathRelease(path);

        draw_flat_menu_icon(ctx, CGPointMake(CGRectGetMidX(rc), CGRectGetMidY(rc)),
                            MIN(rc.size.height * 0.42, 10.5), fg);
    });
}

// L4D2 flat loadout slot pill (1-5 + flashlight, floating cleanly with zero tray clutter).
static CGImageRef make_flat_l4d2_slot_pill(NSString *label, BOOL isFlashlight, CGSize rectSize,
                                           CGFloat scale, BOOL isDeck, BOOL pressed, BOOL lit) {
    CGFloat pad = 2.0;
    CGSize sz = CGSizeMake(rectSize.width + pad * 2.0, rectSize.height + pad * 2.0);
    return render_flat(sz, scale, ^(CGContextRef ctx, CGSize s) {
        (void)s;
        CGRect rc = CGRectMake(pad, pad, rectSize.width, rectSize.height);
        CGFloat cr = MIN(rc.size.height * 0.32, 8.0);
        CGPathRef path = CGPathCreateWithRoundedRect(rc, cr, cr, NULL);

        UIColor *baseDark = isDeck
            ? [UIColor colorWithRed:0.102 green:0.114 blue:0.108 alpha:1.0]
            : [UIColor colorWithRed:0.048 green:0.056 blue:0.052 alpha:0.42];
        UIColor *fill;
        UIColor *stroke;
        UIColor *fg;
        CGFloat lw = 1.2;

        if (pressed) {
            fill   = [UIColor colorWithWhite:0.95 alpha:0.96];
            stroke = UIColor.whiteColor;
            fg     = p2_ink(0.95);
            lw     = 1.4;
        } else if (lit) {
            fill   = l4d2_torch(isDeck ? 0.20 : 0.28);
            stroke = l4d2_torch(0.92);
            fg     = l4d2_torch(1.0);
            lw     = 1.5;
        } else {
            fill   = baseDark;
            stroke = [UIColor colorWithWhite:1.0 alpha:(isDeck ? 0.17 : 0.28)];
            fg     = [UIColor colorWithWhite:0.93 alpha:0.88];
        }

        if (!pressed && lit) {
            CGContextSetFillColorWithColor(ctx, baseDark.CGColor);
            CGContextAddPath(ctx, path);
            CGContextFillPath(ctx);
        }
        CGContextSetFillColorWithColor(ctx, fill.CGColor);
        CGContextAddPath(ctx, path);
        CGContextFillPath(ctx);

        CGContextSetStrokeColorWithColor(ctx, stroke.CGColor);
        CGContextSetLineWidth(ctx, lw);
        CGPathRef insetP = CGPathCreateWithRoundedRect(CGRectInset(rc, lw * 0.5, lw * 0.5),
                                                       MAX(cr - lw * 0.5, 1.0), MAX(cr - lw * 0.5, 1.0), NULL);
        CGContextAddPath(ctx, insetP);
        CGContextStrokePath(ctx);
        CGPathRelease(insetP);
        CGPathRelease(path);

        CGPoint center = CGPointMake(CGRectGetMidX(rc), CGRectGetMidY(rc));
        if (isFlashlight) {
            draw_flat_flashlight_icon(ctx, center, MIN(rc.size.width, rc.size.height) * 0.54, fg);
        } else {
            CGFloat fs = MIN(rc.size.height * 0.46, 12.5);
            draw_label(ctx, label, CGPointMake(center.x, center.y + 0.3), fs, UIFontWeightSemibold, fg, 0.2);
        }
    });
}

static CGImageRef make_flat_stick_ring(CGFloat ringR, CGFloat scale, BOOL isDeck, BOOL isL4D2, BOOL held) {
    CGFloat pad = 2.0;
    CGSize sz = CGSizeMake(ringR * 2.0 + pad * 2.0, ringR * 2.0 + pad * 2.0);
    return render_flat(sz, scale, ^(CGContextRef ctx, CGSize s) {
        CGPoint c = CGPointMake(s.width * 0.5, s.height * 0.5);
        CGRect rc = CGRectMake(c.x - ringR, c.y - ringR, ringR * 2.0, ringR * 2.0);
        UIColor *accent = isL4D2 ? l4d2_green(1.0) : p2_cyan(1.0);

        UIColor *fill = isDeck
            ? (isL4D2 ? [UIColor colorWithRed:0.062 green:0.072 blue:0.066 alpha:1.0]
                      : [UIColor colorWithRed:0.070 green:0.082 blue:0.105 alpha:1.0])
            : [UIColor colorWithWhite:0.04 alpha:0.22];
        UIColor *stroke = held
            ? [accent colorWithAlphaComponent:0.84]
            : [UIColor colorWithWhite:1.0 alpha:(isDeck ? 0.20 : 0.28)];

        CGContextSetFillColorWithColor(ctx, fill.CGColor);
        CGContextFillEllipseInRect(ctx, rc);

        CGFloat lw = held ? 1.6 : 1.25;
        CGContextSetStrokeColorWithColor(ctx, stroke.CGColor);
        CGContextSetLineWidth(ctx, lw);
        CGContextStrokeEllipseInRect(ctx, CGRectInset(rc, lw * 0.5, lw * 0.5));

        // 4 clean flat cardinal alignment ticks
        CGContextSetStrokeColorWithColor(ctx, (held ? [accent colorWithAlphaComponent:0.58] : [UIColor colorWithWhite:1.0 alpha:0.20]).CGColor);
        CGContextSetLineWidth(ctx, 1.2);
        CGFloat r0 = ringR * 0.85, r1 = ringR * 0.96;
        for (int i = 0; i < 4; i++) {
            CGFloat a = (CGFloat)i * M_PI_2;
            CGContextMoveToPoint(ctx, c.x + cos(a) * r0, c.y + sin(a) * r0);
            CGContextAddLineToPoint(ctx, c.x + cos(a) * r1, c.y + sin(a) * r1);
        }
        CGContextStrokePath(ctx);
    });
}

static CGImageRef make_flat_stick_knob(CGFloat knobR, CGFloat scale, BOOL isDeck, BOOL isL4D2, BOOL held) {
    CGFloat pad = 2.0;
    CGSize sz = CGSizeMake(knobR * 2.0 + pad * 2.0, knobR * 2.0 + pad * 2.0);
    return render_flat(sz, scale, ^(CGContextRef ctx, CGSize s) {
        CGPoint c = CGPointMake(s.width * 0.5, s.height * 0.5);
        CGRect rc = CGRectMake(c.x - knobR, c.y - knobR, knobR * 2.0, knobR * 2.0);
        UIColor *accent = isL4D2 ? l4d2_green(1.0) : p2_cyan(1.0);

        UIColor *fill = held
            ? (isL4D2 ? [UIColor colorWithRed:0.14 green:0.19 blue:0.14 alpha:(isDeck ? 1.0 : 0.84)]
                      : [UIColor colorWithRed:0.18 green:0.23 blue:0.30 alpha:(isDeck ? 1.0 : 0.82)])
            : (isDeck ? (isL4D2 ? [UIColor colorWithRed:0.125 green:0.140 blue:0.132 alpha:1.0]
                                : [UIColor colorWithRed:0.15 green:0.18 blue:0.23 alpha:1.0])
                      : [UIColor colorWithRed:0.08 green:0.09 blue:0.11 alpha:0.55]);
        UIColor *stroke = held ? [accent colorWithAlphaComponent:0.95] : [UIColor colorWithWhite:1.0 alpha:(isDeck ? 0.30 : 0.45)];
        CGFloat lw = held ? 2.0 : 1.5;

        CGContextSetFillColorWithColor(ctx, fill.CGColor);
        CGContextFillEllipseInRect(ctx, rc);
        CGContextSetStrokeColorWithColor(ctx, stroke.CGColor);
        CGContextSetLineWidth(ctx, lw);
        CGContextStrokeEllipseInRect(ctx, CGRectInset(rc, lw * 0.5, lw * 0.5));

        // Minimal flat center dot
        CGFloat dr = MAX(2.5, knobR * 0.11);
        CGContextSetFillColorWithColor(ctx, (held ? [accent colorWithAlphaComponent:0.95] : [UIColor colorWithWhite:1.0 alpha:0.35]).CGColor);
        CGContextFillEllipseInRect(ctx, CGRectMake(c.x - dr, c.y - dr, dr * 2.0, dr * 2.0));
    });
}

static CGImageRef make_flat_look_reticle(CGFloat r, CGFloat scale, BOOL isL4D2) {
    CGFloat pad = 2.0;
    CGSize sz = CGSizeMake(r * 2.0 + pad * 2.0, r * 2.0 + pad * 2.0);
    return render_flat(sz, scale, ^(CGContextRef ctx, CGSize s) {
        CGPoint c = CGPointMake(s.width * 0.5, s.height * 0.5);
        CGFloat ar = r - 1.5;
        CGContextSetLineCap(ctx, kCGLineCapRound);
        CGContextSetLineWidth(ctx, 2.0);

        CGContextSetStrokeColorWithColor(ctx, (isL4D2 ? l4d2_green(0.85) : p2_cyan(0.85)).CGColor);
        CGContextAddArc(ctx, c.x, c.y, ar, M_PI * 0.62, M_PI * 1.38, 0);
        CGContextStrokePath(ctx);

        CGContextSetStrokeColorWithColor(ctx, (isL4D2 ? l4d2_crimson(0.85) : p2_orange(0.85)).CGColor);
        CGContextAddArc(ctx, c.x, c.y, ar, -M_PI * 0.38, M_PI * 0.38, 0);
        CGContextStrokePath(ctx);
    });
}

static CGImageRef make_flat_look_dot(CGFloat r, CGFloat scale) {
    CGFloat pad = 2.0;
    CGSize sz = CGSizeMake(r * 2.0 + pad * 2.0, r * 2.0 + pad * 2.0);
    return render_flat(sz, scale, ^(CGContextRef ctx, CGSize s) {
        CGPoint c = CGPointMake(s.width * 0.5, s.height * 0.5);
        CGRect rc = CGRectMake(c.x - r, c.y - r, r * 2.0, r * 2.0);
        CGContextSetFillColorWithColor(ctx, [UIColor colorWithWhite:1.0 alpha:0.20].CGColor);
        CGContextFillEllipseInRect(ctx, rc);
        CGContextSetStrokeColorWithColor(ctx, [UIColor colorWithWhite:1.0 alpha:0.75].CGColor);
        CGContextSetLineWidth(ctx, 1.5);
        CGContextStrokeEllipseInRect(ctx, CGRectInset(rc, 0.75, 0.75));
    });
}

// ---- P2ApertureDSSkin Implementation ----

@implementation P2ApertureDSSkin {
    CALayer *_root;
    CALayer *_deckLayer;
    CALayer *_controlsLayer;

    CALayer *_moveRingLayer;
    CALayer *_moveKnobLayer;
    CALayer *_lookRingLayer;
    CALayer *_lookKnobLayer;
    CALayer *_btnLayer[P2_BTN_COUNT];
    CAShapeLayer *_saveHoldRing;

    CGImageRef _deckImg;
    CGImageRef _ringIdle;
    CGImageRef _ringHeld;
    CGImageRef _knobIdle;
    CGImageRef _knobHeld;
    CGImageRef _lookRingImg;
    CGImageRef _lookKnobImg;
    CGImageRef _btnIdle[P2_BTN_COUNT];
    CGImageRef _btnPressed[P2_BTN_COUNT];
    CGImageRef _crouchLatchedImg;
    CGImageRef _flashlightActiveImg;

    P2FlatSkinGeometry _geom;
    CGFloat _scale;
    BOOL _active;
    BOOL _hasSprites;
    uint32_t _lastMask;
    BOOL _lastMoveHeld;
    BOOL _lastCrouchLatched;
    BOOL _lastFlashlightOn;
}

- (instancetype)init {
    if (!(self = [super init])) return nil;
    _root = [CALayer layer];
    _root.hidden = YES;

    _deckLayer = [CALayer layer];
    [_root addSublayer:_deckLayer];

    _controlsLayer = [CALayer layer];
    [_root addSublayer:_controlsLayer];

    _moveRingLayer = [CALayer layer];
    [_controlsLayer addSublayer:_moveRingLayer];

    _moveKnobLayer = [CALayer layer];
    [_controlsLayer addSublayer:_moveKnobLayer];

    for (int i = 0; i < P2_BTN_COUNT; i++) {
        _btnLayer[i] = [CALayer layer];
        [_controlsLayer addSublayer:_btnLayer[i]];
    }

    _saveHoldRing = [CAShapeLayer layer];
    _saveHoldRing.fillColor = UIColor.clearColor.CGColor;
    _saveHoldRing.strokeColor = p2_orange(0.95).CGColor;
    _saveHoldRing.lineWidth = 2.0;
    _saveHoldRing.lineCap = kCALineCapRound;
    _saveHoldRing.strokeStart = 0.0;
    _saveHoldRing.strokeEnd = 0.0;
    _saveHoldRing.hidden = YES;
    [_controlsLayer addSublayer:_saveHoldRing];

    _lookRingLayer = [CALayer layer];
    _lookRingLayer.hidden = YES;
    [_controlsLayer addSublayer:_lookRingLayer];

    _lookKnobLayer = [CALayer layer];
    _lookKnobLayer.hidden = YES;
    [_controlsLayer addSublayer:_lookKnobLayer];

    return self;
}

- (void)releaseSprites {
    CGImageRelease(_deckImg); _deckImg = NULL;
    CGImageRelease(_ringIdle); _ringIdle = NULL;
    CGImageRelease(_ringHeld); _ringHeld = NULL;
    CGImageRelease(_knobIdle); _knobIdle = NULL;
    CGImageRelease(_knobHeld); _knobHeld = NULL;
    CGImageRelease(_lookRingImg); _lookRingImg = NULL;
    CGImageRelease(_lookKnobImg); _lookKnobImg = NULL;
    CGImageRelease(_crouchLatchedImg); _crouchLatchedImg = NULL;
    CGImageRelease(_flashlightActiveImg); _flashlightActiveImg = NULL;
    for (int i = 0; i < P2_BTN_COUNT; i++) {
        CGImageRelease(_btnIdle[i]); _btnIdle[i] = NULL;
        CGImageRelease(_btnPressed[i]); _btnPressed[i] = NULL;
    }
    _hasSprites = NO;
}

- (void)dealloc {
    [self releaseSprites];
}

- (CALayer *)rootLayer { return _root; }

- (void)attachToLayer:(CALayer *)parentLayer {
    if (_root.superlayer != parentLayer) {
        [parentLayer insertSublayer:_root atIndex:0];
    }
}

static void place_sprite(CALayer *layer, CGPoint center, CGImageRef img, CGFloat scale) {
    if (!img) return;
    CGFloat w = (CGFloat)CGImageGetWidth(img) / scale;
    CGFloat h = (CGFloat)CGImageGetHeight(img) / scale;
    layer.bounds = CGRectMake(0, 0, w, h);
    layer.position = center;
    layer.contents = (__bridge id)img;
    layer.contentsScale = scale;
}

- (void)rebuildSprites:(P2FlatSkinGeometry)g scale:(CGFloat)scale {
    [self releaseSprites];
    _scale = MAX(scale, 1.0);
    BOOL d = g.isDeck;
    BOOL l4 = g.isL4D2;

    if (d) _deckImg = make_flat_deck(g, _scale);
    _ringIdle = make_flat_stick_ring(g.moveRingR, _scale, d, l4, NO);
    _ringHeld = make_flat_stick_ring(g.moveRingR, _scale, d, l4, YES);
    _knobIdle = make_flat_stick_knob(g.moveKnobR, _scale, d, l4, NO);
    _knobHeld = make_flat_stick_knob(g.moveKnobR, _scale, d, l4, YES);
    _lookRingImg = make_flat_look_reticle(g.lookRingR, _scale, l4);
    _lookKnobImg = make_flat_look_dot(g.lookKnobR, _scale);

    if (l4) {
        // Flat Portal-2-grade controller buttons with real controller labels:
        // A (bottom), B (right, latchable), X (left), Y (top), LT / RT, CO-OP, ≡, 1-5 + flashlight.
        const P2Btn faceBtn[4] = { P2_BTN_JUMP, P2_BTN_CROUCH, P2_BTN_USE, P2_BTN_ZOOM };
        for (int i = 0; i < 4; i++) {
            _btnIdle[faceBtn[i]]    = make_flat_l4d2_face_button(faceBtn[i], g.faceR, _scale, d, NO,  NO);
            _btnPressed[faceBtn[i]] = make_flat_l4d2_face_button(faceBtn[i], g.faceR, _scale, d, YES, NO);
        }
        _crouchLatchedImg          = make_flat_l4d2_face_button(P2_BTN_CROUCH, g.faceR, _scale, d, NO, YES);

        _btnIdle[P2_BTN_BLUE]      = make_flat_l4d2_trigger(YES, g.blueRect.size,   _scale, d, NO);
        _btnPressed[P2_BTN_BLUE]   = make_flat_l4d2_trigger(YES, g.blueRect.size,   _scale, d, YES);
        _btnIdle[P2_BTN_ORANGE]    = make_flat_l4d2_trigger(NO,  g.orangeRect.size, _scale, d, NO);
        _btnPressed[P2_BTN_ORANGE] = make_flat_l4d2_trigger(NO,  g.orangeRect.size, _scale, d, YES);
        _btnIdle[P2_BTN_SAVE]      = make_flat_l4d2_coop_pill(g.squadHosting, g.squadNearbyCount, g.saveRect.size, _scale, d, NO);
        _btnPressed[P2_BTN_SAVE]   = make_flat_l4d2_coop_pill(g.squadHosting, g.squadNearbyCount, g.saveRect.size, _scale, d, YES);
        _btnIdle[P2_BTN_PAUSE]     = make_flat_l4d2_menu_pill(g.pauseRect.size, _scale, d, NO);
        _btnPressed[P2_BTN_PAUSE]  = make_flat_l4d2_menu_pill(g.pauseRect.size, _scale, d, YES);

        NSArray<NSString *> *slotLabels = @[@"1", @"2", @"3", @"4", @"5", @""];
        for (int s = 0; s < 6; s++) {
            int btn = P2_BTN_SLOT1 + s;
            BOOL isLight = (btn == P2_BTN_FLASHLIGHT);
            CGSize ssz = g.slotRects[s].size;
            if (ssz.width >= 8.0 && ssz.height >= 8.0) {
                _btnIdle[btn]    = make_flat_l4d2_slot_pill(slotLabels[s], isLight, ssz, _scale, d, NO,  NO);
                _btnPressed[btn] = make_flat_l4d2_slot_pill(slotLabels[s], isLight, ssz, _scale, d, YES, NO);
                if (isLight) {
                    _flashlightActiveImg = make_flat_l4d2_slot_pill(slotLabels[s], YES, ssz, _scale, d, NO, YES);
                }
            }
        }
    } else {
        _btnIdle[P2_BTN_JUMP]      = make_flat_round_button(P2_BTN_JUMP,   @"JUMP",   g.faceR, _scale, d, NO, NO,  NO);
        _btnPressed[P2_BTN_JUMP]   = make_flat_round_button(P2_BTN_JUMP,   @"JUMP",   g.faceR, _scale, d, NO, YES, NO);
        _btnIdle[P2_BTN_CROUCH]    = make_flat_round_button(P2_BTN_CROUCH, @"CROUCH", g.faceR, _scale, d, NO, NO,  NO);
        _btnPressed[P2_BTN_CROUCH] = make_flat_round_button(P2_BTN_CROUCH, @"CROUCH", g.faceR, _scale, d, NO, YES, NO);
        _crouchLatchedImg          = make_flat_round_button(P2_BTN_CROUCH, @"CROUCH", g.faceR, _scale, d, NO, NO,  YES);
        _btnIdle[P2_BTN_USE]       = make_flat_round_button(P2_BTN_USE,    @"USE",    g.faceR, _scale, d, NO, NO,  NO);
        _btnPressed[P2_BTN_USE]    = make_flat_round_button(P2_BTN_USE,    @"USE",    g.faceR, _scale, d, NO, YES, NO);
        _btnIdle[P2_BTN_ZOOM]      = make_flat_round_button(P2_BTN_ZOOM,   @"ZOOM",   g.faceR, _scale, d, NO, NO,  NO);
        _btnPressed[P2_BTN_ZOOM]   = make_flat_round_button(P2_BTN_ZOOM,   @"ZOOM",   g.faceR, _scale, d, NO, YES, NO);

        _btnIdle[P2_BTN_BLUE]      = make_flat_portal_trigger(YES, g.blueRect.size,   _scale, d, NO);
        _btnPressed[P2_BTN_BLUE]   = make_flat_portal_trigger(YES, g.blueRect.size,   _scale, d, YES);
        _btnIdle[P2_BTN_ORANGE]    = make_flat_portal_trigger(NO,  g.orangeRect.size, _scale, d, NO);
        _btnPressed[P2_BTN_ORANGE] = make_flat_portal_trigger(NO,  g.orangeRect.size, _scale, d, YES);
        _btnIdle[P2_BTN_SAVE]      = make_flat_system_pill(@"SAVE",  g.saveRect.size,  _scale, d, NO);
        _btnPressed[P2_BTN_SAVE]   = make_flat_system_pill(@"SAVE",  g.saveRect.size,  _scale, d, YES);
        _btnIdle[P2_BTN_PAUSE]     = make_flat_system_pill(@"PAUSE", g.pauseRect.size, _scale, d, NO);
        _btnPressed[P2_BTN_PAUSE]  = make_flat_system_pill(@"PAUSE", g.pauseRect.size, _scale, d, YES);
    }

    _hasSprites = YES;
}

static BOOL geom_same(P2FlatSkinGeometry a, P2FlatSkinGeometry b) {
    return a.isDeck == b.isDeck &&
           a.isL4D2 == b.isL4D2 &&
           a.squadHosting == b.squadHosting &&
           a.squadNearbyCount == b.squadNearbyCount &&
           fabs(a.unit - b.unit) < 0.002 &&
           CGRectEqualToRect(a.bounds, b.bounds) &&
           CGRectEqualToRect(a.deckRect, b.deckRect) &&
           CGRectEqualToRect(a.slotRects[0], b.slotRects[0]) &&
           CGPointEqualToPoint(a.moveCenter, b.moveCenter) &&
           CGPointEqualToPoint(a.faceCenter, b.faceCenter);
}

- (void)configureActive:(BOOL)active geometry:(P2FlatSkinGeometry)g scale:(CGFloat)scale {
    _active = active;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _root.hidden = !active;
    if (!active) {
        [CATransaction commit];
        return;
    }

    BOOL needRebuild = !_hasSprites || fabs(_scale - MAX(scale, 1.0)) > 0.05 || !geom_same(_geom, g);
    _geom = g;
    if (needRebuild) [self rebuildSprites:g scale:scale];

    _root.frame = _root.superlayer.bounds;
    _deckLayer.hidden = !g.isDeck;
    if (g.isDeck) {
        _deckLayer.frame = g.deckRect;
        _deckLayer.contents = (__bridge id)_deckImg;
        _deckLayer.contentsScale = _scale;
    }
    _controlsLayer.frame = _root.bounds;
    _controlsLayer.hidden = g.hideControls;

    place_sprite(_moveRingLayer, g.moveCenter, _ringIdle, _scale);
    place_sprite(_moveKnobLayer, g.moveCenter, _knobIdle, _scale);
    place_sprite(_lookRingLayer, g.lookCenter, _lookRingImg, _scale);
    place_sprite(_lookKnobLayer, g.lookCenter, _lookKnobImg, _scale);

    // Bottom = A (Jump), Right = B (Crouch), Left = X (Use), Top = Y (Reload / Zoom)
    CGPoint fPos[4] = {
        CGPointMake(g.faceCenter.x, g.faceCenter.y + g.faceGap),
        CGPointMake(g.faceCenter.x + g.faceGap, g.faceCenter.y),
        CGPointMake(g.faceCenter.x - g.faceGap, g.faceCenter.y),
        CGPointMake(g.faceCenter.x, g.faceCenter.y - g.faceGap),
    };
    for (int i = 0; i < 4; i++) place_sprite(_btnLayer[i], fPos[i], _btnIdle[i], _scale);

    place_sprite(_btnLayer[P2_BTN_BLUE],   CGPointMake(CGRectGetMidX(g.blueRect),   CGRectGetMidY(g.blueRect)),   _btnIdle[P2_BTN_BLUE],   _scale);
    place_sprite(_btnLayer[P2_BTN_ORANGE], CGPointMake(CGRectGetMidX(g.orangeRect), CGRectGetMidY(g.orangeRect)), _btnIdle[P2_BTN_ORANGE], _scale);
    place_sprite(_btnLayer[P2_BTN_SAVE],   CGPointMake(CGRectGetMidX(g.saveRect),   CGRectGetMidY(g.saveRect)),   _btnIdle[P2_BTN_SAVE],   _scale);
    place_sprite(_btnLayer[P2_BTN_PAUSE],  CGPointMake(CGRectGetMidX(g.pauseRect),  CGRectGetMidY(g.pauseRect)),  _btnIdle[P2_BTN_PAUSE],  _scale);

    for (int s = 0; s < 6; s++) {
        int btn = P2_BTN_SLOT1 + s;
        BOOL visible = g.isL4D2 && !CGRectIsEmpty(g.slotRects[s]) && _btnIdle[btn] != NULL;
        _btnLayer[btn].hidden = !visible;
        if (visible) {
            place_sprite(_btnLayer[btn],
                         CGPointMake(CGRectGetMidX(g.slotRects[s]), CGRectGetMidY(g.slotRects[s])),
                         _btnIdle[btn], _scale);
        }
    }

    // Quick-load hold progress outline around SAVE pill
    _saveHoldRing.frame = g.saveRect;
    CGFloat cr = g.saveRect.size.height * 0.5;
    CGPathRef sp = CGPathCreateWithRoundedRect(CGRectMake(0, 0, g.saveRect.size.width, g.saveRect.size.height), cr, cr, NULL);
    _saveHoldRing.path = sp;
    CGPathRelease(sp);

    _lastMask = ~0u;
    _lastMoveHeld = !g.hideControls;
    _lastCrouchLatched = !g.crouchLatched;
    _lastFlashlightOn = !g.flashlightOn;
    [CATransaction commit];
}

- (void)updateButtons:(uint32_t)buttonMask
     moveCenterOffset:(CGPoint)moveCenterOffset
           moveOffset:(CGPoint)moveOffset
             moveHeld:(BOOL)moveHeld
           lookCenter:(CGPoint)lookCenter
           lookOffset:(CGPoint)lookOffset
             lookHeld:(BOOL)lookHeld
       controlsHidden:(BOOL)controlsHidden
        crouchLatched:(BOOL)crouchLatched
     saveHoldProgress:(CGFloat)saveHoldProgress
         flashlightOn:(BOOL)flashlightOn {
    if (!_active || !_hasSprites) return;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];

    _controlsLayer.hidden = controlsHidden;
    if (!controlsHidden) {
        if (buttonMask != _lastMask || crouchLatched != _lastCrouchLatched || flashlightOn != _lastFlashlightOn) {
            for (int i = 0; i < P2_BTN_COUNT; i++) {
                if (!_btnIdle[i]) continue;
                BOOL on = ((buttonMask >> i) & 1u) != 0;
                CGImageRef img = on ? _btnPressed[i]
                    : (i == P2_BTN_CROUCH && crouchLatched ? _crouchLatchedImg
                       : (i == P2_BTN_FLASHLIGHT && flashlightOn && _flashlightActiveImg ? _flashlightActiveImg
                          : _btnIdle[i]));
                _btnLayer[i].contents = (__bridge id)img;
            }
            _lastMask = buttonMask;
            _lastCrouchLatched = crouchLatched;
            _lastFlashlightOn = flashlightOn;
        }

        CGPoint ringCenter = CGPointMake(_geom.moveCenter.x + moveCenterOffset.x,
                                         _geom.moveCenter.y + moveCenterOffset.y);
        _moveRingLayer.position = ringCenter;
        _moveKnobLayer.position = CGPointMake(ringCenter.x + moveOffset.x, ringCenter.y + moveOffset.y);
        if (moveHeld != _lastMoveHeld) {
            _moveRingLayer.contents = (__bridge id)(moveHeld ? _ringHeld : _ringIdle);
            _moveKnobLayer.contents = (__bridge id)(moveHeld ? _knobHeld : _knobIdle);
            _lastMoveHeld = moveHeld;
        }

        _lookRingLayer.hidden = !lookHeld;
        _lookKnobLayer.hidden = !lookHeld;
        if (lookHeld) {
            _lookRingLayer.position = lookCenter;
            _lookKnobLayer.position = CGPointMake(lookCenter.x + lookOffset.x, lookCenter.y + lookOffset.y);
        }

        BOOL showSaveRing = saveHoldProgress > 0.02;
        _saveHoldRing.hidden = !showSaveRing;
        if (showSaveRing) {
            _saveHoldRing.strokeEnd = fmin(1.0, fmax(0.0, saveHoldProgress));
        }
    }
    [CATransaction commit];
}

@end
#endif
