// Frosted-glass floating Save States dock over the live Portal 2 game viewport
// (iPhone, iPad & iPhone Duo DS Split). Matches DmSaveStatesView + present.metal
// ss_ripple_sample in look, proportions, animations, and touch + gamepad behavior.
#include <TargetConditionals.h>
#if TARGET_OS_IPHONE
#import <GameController/GameController.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>
#include <math.h>
#include <stdatomic.h>
#include <stdio.h>
#include <string.h>
#include <time.h>
#import "p2_haptics.h"
#import "p2_layout.h"
#import "p2_savestates.h"
#import "p2_savestates_view.h"

int rt_ios_game_ui_visible(void);            // game_state.c
extern _Atomic unsigned long rt_ios_frames;  // gl_ios.m / metal_ios.m

// ============================================================================
// 1. Prismatic Iridescent Load Ripple Overlay (verbatim ss_ripple_sample MSL)
// ============================================================================

static NSString *const kRippleShaderSource = @""
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"struct VOut { float4 pos [[position]]; float2 uv; };\n"
"struct Params { float4 fx; };\n" // fx.x = prog, fx.y = aspect, fx.z = hasPrev, fx.w = unused
"vertex VOut p2_ripple_vs(uint vid [[vertex_id]]) {\n"
"    const float2 pos[4] = { float2(-1,-1), float2(1,-1), float2(-1,1), float2(1,1) };\n"
"    const float2 uv[4]  = { float2(0,1),   float2(1,1),  float2(0,0),  float2(1,0) };\n"
"    VOut o; o.pos = float4(pos[vid], 0.0, 1.0); o.uv = uv[vid]; return o;\n"
"}\n"
"static float3 siri_palette(float a) {\n"
"    float3 c = 0.52 + 0.48 * cos(6.2831853 * (a + float3(0.00, 0.28, 0.58)));\n"
"    return pow(clamp(c, 0.0, 1.0), float3(0.85));\n"
"}\n"
"fragment float4 p2_ripple_fs(VOut in [[stage_in]],\n"
"                             texture2d<float> afterT [[texture(0)]],\n"
"                             texture2d<float> beforeT [[texture(1)]],\n"
"                             sampler s [[sampler(0)]],\n"
"                             constant Params &p [[buffer(0)]]) {\n"
"    float prog = p.fx.x;\n"
"    float aspect = max(p.fx.y, 0.5);\n"
"    float hasPrev = p.fx.z;\n"
"    if (prog <= 0.0001) {\n"
"        return float4((hasPrev > 0.5 ? beforeT.sample(s, in.uv).rgb : afterT.sample(s, in.uv).rgb), 1.0);\n"
"    }\n"
"    if (prog >= 0.9999) {\n"
"        return float4(afterT.sample(s, in.uv).rgb, 1.0);\n"
"    }\n"
"    float2 q = in.uv - float2(0.5, 0.5);\n"
"    float2 pa = float2(q.x * aspect, q.y);\n"
"    float dist = length(pa);\n"
"    float maxR = length(float2(0.5 * aspect, 0.5));\n"
"    float2 dir = (dist > 1e-4) ? (pa / dist) : float2(0.0, 0.0);\n"
"    float2 dirUV = float2(dir.x / aspect, dir.y);\n"
"    float ease = 1.0 - pow(1.0 - prog, 2.35);\n"
"    float waveR = ease * (maxR + 0.32);\n"
"    float rel = dist - waveR;\n"
"    float envFront = exp(-(rel * rel) / 0.016);\n"
"    float behindMask = smoothstep(0.04, -0.04, rel) * exp(-max(-rel, 0.0) * 3.4);\n"
"    float decay = smoothstep(1.0, 0.10, prog);\n"
"    float env = (envFront * 0.95 + behindMask * 0.55) * decay;\n"
"    float phase = rel * 38.0;\n"
"    float slope = cos(phase) * env;\n"
"    float wobble = sin(dist * 26.0 - prog * 24.0) * exp(-dist * 1.4) * (1.0 - prog) * (1.0 - prog) * 0.30;\n"
"    float disp = (slope * 0.036 + wobble * 0.014);\n"
"    float borderSafe = smoothstep(0.0, 0.06, min(min(in.uv.x, 1.0 - in.uv.x), min(in.uv.y, 1.0 - in.uv.y)));\n"
"    float2 offR = dirUV * (disp * 1.32) * borderSafe;\n"
"    float2 offG = dirUV * (disp * 1.00) * borderSafe;\n"
"    float2 offB = dirUV * (disp * 0.68) * borderSafe;\n"
"    float2 uR = clamp(in.uv + offR, float2(0.001), float2(0.999));\n"
"    float2 uG = clamp(in.uv + offG, float2(0.001), float2(0.999));\n"
"    float2 uB = clamp(in.uv + offB, float2(0.001), float2(0.999));\n"
"    float3 afterCol = float3(afterT.sample(s, uR).r, afterT.sample(s, uG).g, afterT.sample(s, uB).b);\n"
"    float3 col = afterCol;\n"
"    if (hasPrev > 0.5) {\n"
"        float2 pR = clamp(in.uv + offR * 1.15, float2(0.001), float2(0.999));\n"
"        float2 pG = clamp(in.uv + offG * 1.15, float2(0.001), float2(0.999));\n"
"        float2 pB = clamp(in.uv + offB * 1.15, float2(0.001), float2(0.999));\n"
"        float3 beforeCol = float3(beforeT.sample(s, pR).r, beforeT.sample(s, pG).g, beforeT.sample(s, pB).b);\n"
"        float reveal = smoothstep(waveR + 0.085, waveR - 0.065, dist);\n"
"        col = mix(beforeCol, afterCol, reveal);\n"
"    }\n"
"    float ang = atan2(pa.y, pa.x) / 6.2831853;\n"
"    float3 siriWave = siri_palette(ang * 1.35 + prog * 1.10 - dist * 0.45);\n"
"    float crest = pow(abs(slope), 1.35) * smoothstep(0.0, 0.14, prog);\n"
"    col = mix(col, 1.0 - (1.0 - col) * (1.0 - siriWave * 0.72), clamp(crest * 0.62, 0.0, 0.58));\n"
"    float2 eDist = min(in.uv, 1.0 - in.uv);\n"
"    float edgeProx = min(eDist.x * aspect, eDist.y);\n"
"    float edgePulse = sin(prog * 3.14159265) * smoothstep(1.0, 0.18, prog);\n"
"    float innerGlow = exp(-edgeProx * 12.5) * 0.52 * edgePulse;\n"
"    float rimGlow   = exp(-edgeProx * 38.0) * 0.78 * edgePulse;\n"
"    float3 siriEdge = siri_palette(ang * 1.15 - prog * 1.35 + sin(ang * 12.566 + prog * 6.0) * 0.06);\n"
"    float glowW = clamp(innerGlow + rimGlow, 0.0, 0.82);\n"
"    col = mix(col, 1.0 - (1.0 - col) * (1.0 - siriEdge), glowW * 0.68);\n"
"    col += siriEdge * (rimGlow * 0.26);\n"
"    return float4(clamp(col, 0.0, 1.0), 1.0);\n"
"}\n";

static id<MTLDevice> g_ripple_device;
static id<MTLCommandQueue> g_ripple_queue;
static id<MTLRenderPipelineState> g_ripple_pso;
static id<MTLSamplerState> g_ripple_sampler;
static BOOL g_ripple_init_tried;

static BOOL ensure_ripple_metal_pipeline(void) {
    if (g_ripple_pso) return YES;
    if (g_ripple_init_tried) return NO;
    g_ripple_init_tried = YES;

    g_ripple_device = MTLCreateSystemDefaultDevice();
    if (!g_ripple_device) return NO;
    g_ripple_queue = [g_ripple_device newCommandQueue];
    if (!g_ripple_queue) return NO;

    NSError *err = nil;
    id<MTLLibrary> lib = [g_ripple_device newLibraryWithSource:kRippleShaderSource options:nil error:&err];
    if (!lib) {
        fprintf(stderr, "[ios] savestates ripple MSL compile failed: %s\n", err.localizedDescription.UTF8String);
        return NO;
    }
    MTLRenderPipelineDescriptor *desc = [MTLRenderPipelineDescriptor new];
    desc.vertexFunction = [lib newFunctionWithName:@"p2_ripple_vs"];
    desc.fragmentFunction = [lib newFunctionWithName:@"p2_ripple_fs"];
    desc.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
    g_ripple_pso = [g_ripple_device newRenderPipelineStateWithDescriptor:desc error:&err];
    if (!g_ripple_pso) {
        fprintf(stderr, "[ios] savestates ripple PSO failed: %s\n", err.localizedDescription.UTF8String);
        return NO;
    }
    MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
    sd.minFilter = MTLSamplerMinMagFilterLinear;
    sd.magFilter = MTLSamplerMinMagFilterLinear;
    sd.sAddressMode = MTLSamplerAddressModeClampToEdge;
    sd.tAddressMode = MTLSamplerAddressModeClampToEdge;
    g_ripple_sampler = [g_ripple_device newSamplerStateWithDescriptor:sd];
    return g_ripple_sampler != nil;
}

static id<MTLTexture> _Nullable metal_texture_from_uiimage(UIImage *_Nullable img) {
    if (!img || !g_ripple_device) return nil;
    CGImageRef cg = img.CGImage;
    if (!cg) return nil;
    size_t w = CGImageGetWidth(cg);
    size_t h = CGImageGetHeight(cg);
    if (w == 0 || h == 0) return nil;
    // Clamp texture size to 768px wide so texture upload is instant (<1ms).
    if (w > 768) {
        h = (size_t)MAX(1.0, round((double)h * (768.0 / (double)w)));
        w = 768;
    }
    uint8_t *buf = (uint8_t *)calloc(w * h, 4);
    if (!buf) return nil;
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(buf, w, h, 8, w * 4, cs,
                                             (CGBitmapInfo)kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    if (ctx) {
        CGContextSetInterpolationQuality(ctx, kCGInterpolationMedium);
        CGContextDrawImage(ctx, CGRectMake(0, 0, (CGFloat)w, (CGFloat)h), cg);
        CGContextRelease(ctx);
    }
    CGColorSpaceRelease(cs);

    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                  width:w
                                                                                 height:h
                                                                              mipmapped:NO];
    td.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> tex = [g_ripple_device newTextureWithDescriptor:td];
    if (tex) {
        [tex replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0 withBytes:buf bytesPerRow:w * 4];
    }
    free(buf);
    return tex;
}

@interface P2LoadRippleView : UIView
- (void)startWithBefore:(UIImage *_Nullable)beforeImg
                  after:(UIImage *_Nullable)afterImg
           baselineFrames:(unsigned long)baseFrames;
@end

@implementation P2LoadRippleView {
    CAMetalLayer *_metalLayer;
    id<MTLTexture> _beforeTex;
    id<MTLTexture> _afterTex;
    BOOL _hasBefore;
    CADisplayLink *_displayLink;
    CFTimeInterval _startTime;
    CFTimeInterval _waveDoneAt;
    unsigned long _baseFrames;
    BOOL _sawLoadingUI;
    unsigned long _postLoadFrames;
    BOOL _fadingOut;
    UIImageView *_fallbackAfter;
    UIImageView *_fallbackBefore;
}

+ (Class)layerClass {
    return [CAMetalLayer class];
}

- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.userInteractionEnabled = NO;
    self.backgroundColor = UIColor.clearColor;
    self.opaque = NO;
    self.clipsToBounds = YES;
    _metalLayer = (CAMetalLayer *)self.layer;
    return self;
}

- (void)startWithBefore:(UIImage *_Nullable)beforeImg
                  after:(UIImage *_Nullable)afterImg
         baselineFrames:(unsigned long)baseFrames {
    _startTime = CACurrentMediaTime();
    _baseFrames = baseFrames;
    _sawLoadingUI = NO;
    _postLoadFrames = 0;
    _fadingOut = NO;

    BOOL useMetal = ensure_ripple_metal_pipeline();
    if (useMetal) {
        _afterTex = metal_texture_from_uiimage(afterImg ?: beforeImg);
        _beforeTex = metal_texture_from_uiimage(beforeImg);
        _hasBefore = (_beforeTex != nil);
        if (!_afterTex) useMetal = NO;
    }

    if (useMetal) {
        _metalLayer.device = g_ripple_device;
        _metalLayer.pixelFormat = MTLPixelFormatBGRA8Unorm;
        _metalLayer.framebufferOnly = YES;
        CGFloat scale = MIN(UIScreen.mainScreen.scale, 2.0);
        _metalLayer.contentsScale = scale;
        _metalLayer.drawableSize = CGSizeMake(MAX(1.0, round(self.bounds.size.width * scale)),
                                              MAX(1.0, round(self.bounds.size.height * scale)));
        [self renderMetalAtProgress:0.0f];
        _displayLink = [CADisplayLink displayLinkWithTarget:self selector:@selector(tickMetal:)];
        [_displayLink addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
    } else {
        // Graceful fallback if Metal isn't available
        _fallbackAfter = [[UIImageView alloc] initWithFrame:self.bounds];
        _fallbackAfter.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        _fallbackAfter.contentMode = UIViewContentModeScaleAspectFill;
        _fallbackAfter.image = afterImg;
        [self addSubview:_fallbackAfter];

        _fallbackBefore = [[UIImageView alloc] initWithFrame:self.bounds];
        _fallbackBefore.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        _fallbackBefore.contentMode = UIViewContentModeScaleAspectFill;
        _fallbackBefore.image = beforeImg;
        [self addSubview:_fallbackBefore];

        [UIView animateWithDuration:0.55 animations:^{
            self->_fallbackBefore.alpha = 0.0;
        }];
        _displayLink = [CADisplayLink displayLinkWithTarget:self selector:@selector(tickFallback:)];
        [_displayLink addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
    }
}

- (void)renderMetalAtProgress:(float)prog {
    if (!g_ripple_pso || !_afterTex) return;
    id<CAMetalDrawable> drawable = [_metalLayer nextDrawable];
    if (!drawable) return;

    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = drawable.texture;
    rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;

    id<MTLCommandBuffer> cb = [g_ripple_queue commandBuffer];
    id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
    [enc setRenderPipelineState:g_ripple_pso];
    [enc setFragmentTexture:_afterTex atIndex:0];
    [enc setFragmentTexture:(_beforeTex ?: _afterTex) atIndex:1];
    [enc setFragmentSamplerState:g_ripple_sampler atIndex:0];

    float aspect = self.bounds.size.height > 1.0 ? (float)(self.bounds.size.width / self.bounds.size.height) : 1.777f;
    float fx[4] = { prog, aspect, _hasBefore ? 1.0f : 0.0f, 0.0f };
    [enc setFragmentBytes:fx length:sizeof(fx) atIndex:0];
    [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
    [enc endEncoding];

    [cb presentDrawable:drawable];
    [cb commit];
}

- (void)checkFadeOutReadyAt:(CFTimeInterval)now waveDuration:(CFTimeInterval)waveDur {
    if (_fadingOut) return;
    CFTimeInterval elapsed = now - _startTime;
    BOOL uiVis = (rt_ios_game_ui_visible() != 0);
    if (uiVis) {
        _sawLoadingUI = YES;
        _postLoadFrames = 0;
    } else if (_sawLoadingUI) {
        unsigned long cur = atomic_load(&rt_ios_frames);
        if (_postLoadFrames == 0) _postLoadFrames = cur;
    }

    // Dismiss smoothly once the ripple finishes AND Portal 2 has exited any loading screen
    // (or after a 2.6s safety cap so it can never linger).
    BOOL loadSettled = NO;
    if (elapsed >= waveDur) {
        if (elapsed >= 2.6) {
            loadSettled = YES;
        } else if (!uiVis) {
            if (_sawLoadingUI) {
                loadSettled = (atomic_load(&rt_ios_frames) >= _postLoadFrames + 2);
            } else if (elapsed >= waveDur + 0.18 && atomic_load(&rt_ios_frames) >= _baseFrames + 4) {
                loadSettled = YES;
            }
        }
    }

    if (loadSettled) {
        _fadingOut = YES;
        [_displayLink invalidate];
        _displayLink = nil;
        [UIView animateWithDuration:0.22 delay:0.0 options:UIViewAnimationOptionCurveEaseOut animations:^{
            self.alpha = 0.0;
        } completion:^(BOOL finished) {
            (void)finished;
            [self removeFromSuperview];
        }];
    }
}

- (void)tickMetal:(CADisplayLink *)link {
    (void)link;
    const CFTimeInterval waveDur = 0.62;
    CFTimeInterval now = CACurrentMediaTime();
    float prog = (float)fmin(1.0, fmax(0.0, (now - _startTime) / waveDur));
    if (prog < 1.0f || _waveDoneAt == 0.0) {
        [self renderMetalAtProgress:prog];
        if (prog >= 1.0f) _waveDoneAt = now;
    }
    [self checkFadeOutReadyAt:now waveDuration:waveDur];
}

- (void)tickFallback:(CADisplayLink *)link {
    (void)link;
    [self checkFadeOutReadyAt:CACurrentMediaTime() waveDuration:0.62];
}

- (void)dealloc {
    [_displayLink invalidate];
    _displayLink = nil;
}
@end

// ============================================================================
// 2. Save Slot Model & Relative Timestamp Helper
// ============================================================================

@interface P2SaveSlotModel : NSObject
@property (nonatomic) NSInteger slotId;
@property (nonatomic) BOOL occupied;
@property (nonatomic) uint64_t timestampUnix;
@property (nonatomic, copy) NSString *levelName;
@property (nonatomic, copy) NSString *thumbPath;
@property (nonatomic, readonly) NSString *relativeTime;
@end

@implementation P2SaveSlotModel
+ (instancetype)modelFromInfo:(const P2SaveSlotInfo *)c {
    P2SaveSlotModel *m = [P2SaveSlotModel new];
    m.slotId = c->slot;
    m.occupied = c->occupied != 0;
    m.timestampUnix = c->timestamp_unix;
    m.levelName = c->level_name[0] ? [NSString stringWithUTF8String:c->level_name] : @"";
    m.thumbPath = c->thumb_path[0] ? [NSString stringWithUTF8String:c->thumb_path] : @"";
    return m;
}

- (NSString *)relativeTime {
    if (self.timestampUnix == 0) return @"Saved";
    double dt = fmax(0.0, (double)time(NULL) - (double)self.timestampUnix);
    if (dt < 10.0) return @"Just now";
    if (dt < 60.0) return [NSString stringWithFormat:@"%ds ago", (int)dt];
    if (dt < 3600.0) return [NSString stringWithFormat:@"%dm ago", (int)(dt / 60.0)];
    if (dt < 86400.0) return [NSString stringWithFormat:@"%dh ago", (int)(dt / 3600.0)];
    int days = (int)(dt / 86400.0);
    return days == 1 ? @"1d ago" : [NSString stringWithFormat:@"%dd ago", days];
}
@end

// ============================================================================
// 3. 16:9 Screenshot Slot Card (Matches SlotScreenshotCard pixel-for-pixel)
// ============================================================================

@class P2SlotCardView;
@protocol P2SlotCardDelegate <NSObject>
- (void)slotCardTapped:(P2SlotCardView *)card;
- (void)slotCardOverwrite:(P2SlotCardView *)card;
- (void)slotCardDelete:(P2SlotCardView *)card;
@end

@interface P2SlotCardView : UIView <UIContextMenuInteractionDelegate>
@property (nonatomic, strong) P2SaveSlotModel *slot;
@property (nonatomic, weak) id<P2SlotCardDelegate> delegate;
@property (nonatomic) BOOL focusedCard;
@property (nonatomic) BOOL flashed;
@property (nonatomic) BOOL busy;
@property (nonatomic) BOOL hiddenForLanding;
@property (nonatomic) BOOL landingPop;
- (void)configureWithSlot:(P2SaveSlotModel *)slot size:(CGSize)size;
- (void)refreshAppearanceAnimated:(BOOL)animated;
@end

@implementation P2SlotCardView {
    UIView *_clipWrap;
    UIImageView *_thumbView;
    CAGradientLayer *_fallbackGrad;
    UIImageView *_fallbackIcon;
    CAGradientLayer *_scrimGrad;
    UIView *_emptyBg;
    UIImageView *_plusIcon;
    UILabel *_badgeLabel;
    UILabel *_bottomLabel;
    UIView *_flashOverlay;
    UIView *_busyOverlay;
    UIActivityIndicatorView *_spinner;
    CAShapeLayer *_borderShape;
    UIView *_focusRing;
    UIContextMenuInteraction *_ctxMenu;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.backgroundColor = UIColor.clearColor;
    self.clipsToBounds = NO;

    // Luminous cyan-tinted white focus ring (2.5pt outset -2.5pt, matches matchedGeometryEffect ring)
    _focusRing = [[UIView alloc] initWithFrame:CGRectInset(self.bounds, -2.5, -2.5)];
    _focusRing.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _focusRing.userInteractionEnabled = NO;
    _focusRing.backgroundColor = UIColor.clearColor;
    _focusRing.layer.cornerRadius = 13.5;
    _focusRing.layer.cornerCurve = kCACornerCurveContinuous;
    _focusRing.layer.borderWidth = 2.5;
    _focusRing.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.98].CGColor;
    _focusRing.layer.shadowColor = [UIColor colorWithRed:0.55 green:0.85 blue:1.0 alpha:1.0].CGColor;
    _focusRing.layer.shadowOpacity = 0.82f;
    _focusRing.layer.shadowRadius = 10.0;
    _focusRing.layer.shadowOffset = CGSizeZero;
    _focusRing.hidden = YES;
    [self addSubview:_focusRing];

    _clipWrap = [[UIView alloc] initWithFrame:self.bounds];
    _clipWrap.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _clipWrap.layer.cornerRadius = 12.0;
    _clipWrap.layer.cornerCurve = kCACornerCurveContinuous;
    _clipWrap.clipsToBounds = YES;
    [self addSubview:_clipWrap];

    // Occupied fallback gradient + icon
    _fallbackGrad = [CAGradientLayer layer];
    _fallbackGrad.colors = @[
        (__bridge id)[UIColor colorWithRed:0.15 green:0.16 blue:0.20 alpha:1.0].CGColor,
        (__bridge id)[UIColor colorWithRed:0.07 green:0.075 blue:0.095 alpha:1.0].CGColor,
    ];
    _fallbackGrad.startPoint = CGPointMake(0, 0);
    _fallbackGrad.endPoint = CGPointMake(1, 1);
    [_clipWrap.layer addSublayer:_fallbackGrad];

    UIImageSymbolConfiguration *gcCfg = [UIImageSymbolConfiguration configurationWithPointSize:22.0 weight:UIImageSymbolWeightRegular];
    _fallbackIcon = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"gamecontroller.fill" withConfiguration:gcCfg]];
    _fallbackIcon.tintColor = [UIColor colorWithWhite:1.0 alpha:0.24];
    _fallbackIcon.contentMode = UIViewContentModeCenter;
    [_clipWrap addSubview:_fallbackIcon];

    // Occupied screenshot image
    _thumbView = [[UIImageView alloc] initWithFrame:self.bounds];
    _thumbView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _thumbView.contentMode = UIViewContentModeScaleAspectFill;
    _thumbView.clipsToBounds = YES;
    [_clipWrap addSubview:_thumbView];

    // Bottom legibility gradient (clear 0..0.42 -> black 0.80 at 1.0)
    _scrimGrad = [CAGradientLayer layer];
    _scrimGrad.colors = @[
        (__bridge id)UIColor.clearColor.CGColor,
        (__bridge id)UIColor.clearColor.CGColor,
        (__bridge id)[UIColor colorWithWhite:0.0 alpha:0.80].CGColor,
    ];
    _scrimGrad.locations = @[@0.0, @0.42, @1.0];
    _scrimGrad.startPoint = CGPointMake(0.5, 0.0);
    _scrimGrad.endPoint = CGPointMake(0.5, 1.0);
    [_clipWrap.layer addSublayer:_scrimGrad];

    // Empty card background + centered '+' icon
    _emptyBg = [[UIView alloc] initWithFrame:self.bounds];
    _emptyBg.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _emptyBg.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.065];
    [_clipWrap addSubview:_emptyBg];

    UIImageSymbolConfiguration *plusCfg = [UIImageSymbolConfiguration configurationWithPointSize:20.0 weight:UIImageSymbolWeightMedium];
    _plusIcon = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"plus" withConfiguration:plusCfg]];
    _plusIcon.tintColor = [UIColor colorWithWhite:1.0 alpha:0.72];
    _plusIcon.contentMode = UIViewContentModeCenter;
    [_clipWrap addSubview:_plusIcon];

    // Top-left capsule badge ("Slot N" or "New")
    _badgeLabel = [UILabel new];
    _badgeLabel.font = [UIFont systemFontOfSize:9.5 weight:UIFontWeightBold];
    _badgeLabel.textAlignment = NSTextAlignmentCenter;
    _badgeLabel.clipsToBounds = YES;
    [_clipWrap addSubview:_badgeLabel];

    // Bottom-left label (relative time or "Save State")
    _bottomLabel = [UILabel new];
    _bottomLabel.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightSemibold];
    _bottomLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    _bottomLabel.layer.shadowColor = UIColor.blackColor.CGColor;
    _bottomLabel.layer.shadowOpacity = 0.65f;
    _bottomLabel.layer.shadowRadius = 2.0;
    _bottomLabel.layer.shadowOffset = CGSizeMake(0, 1);
    [_clipWrap addSubview:_bottomLabel];

    // Tap flash overlay
    _flashOverlay = [[UIView alloc] initWithFrame:self.bounds];
    _flashOverlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _flashOverlay.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.32];
    _flashOverlay.alpha = 0.0;
    _flashOverlay.userInteractionEnabled = NO;
    [_clipWrap addSubview:_flashOverlay];

    // Busy spinner overlay
    _busyOverlay = [[UIView alloc] initWithFrame:self.bounds];
    _busyOverlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _busyOverlay.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.52];
    _busyOverlay.hidden = YES;
    _busyOverlay.userInteractionEnabled = NO;
    _spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    _spinner.color = UIColor.whiteColor;
    [_busyOverlay addSubview:_spinner];
    [_clipWrap addSubview:_busyOverlay];

    // Solid or dashed border overlay
    _borderShape = [CAShapeLayer layer];
    _borderShape.fillColor = UIColor.clearColor.CGColor;
    _borderShape.lineWidth = 1.0;
    [_clipWrap.layer addSublayer:_borderShape];

    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handleTap)];
    [self addGestureRecognizer:tap];

    _ctxMenu = [[UIContextMenuInteraction alloc] initWithDelegate:self];
    [self addInteraction:_ctxMenu];

    return self;
}

- (void)handleTap {
    [self.delegate slotCardTapped:self];
}

- (void)configureWithSlot:(P2SaveSlotModel *)slot size:(CGSize)size {
    _slot = slot;
    self.bounds = CGRectMake(0, 0, size.width, size.height);
    if (slot.occupied) {
        _emptyBg.hidden = YES;
        _plusIcon.hidden = YES;
        _scrimGrad.hidden = NO;
        UIImage *img = slot.thumbPath.length > 0 ? [UIImage imageWithContentsOfFile:slot.thumbPath] : nil;
        _thumbView.image = img;
        _thumbView.hidden = (img == nil);
        _fallbackGrad.hidden = (img != nil);
        _fallbackIcon.hidden = (img != nil);

        _badgeLabel.text = [NSString stringWithFormat:@"Slot %ld", (long)slot.slotId];
        _badgeLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.88];
        _badgeLabel.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.56];
        _bottomLabel.text = slot.relativeTime;
    } else {
        _emptyBg.hidden = NO;
        _plusIcon.hidden = NO;
        _thumbView.hidden = YES;
        _thumbView.image = nil;
        _fallbackGrad.hidden = YES;
        _fallbackIcon.hidden = YES;
        _scrimGrad.hidden = YES;

        _badgeLabel.text = @"New";
        _badgeLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.78];
        _badgeLabel.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.12];
        _bottomLabel.text = @"Save State";
    }
    [self setNeedsLayout];
    [self layoutIfNeeded];
    [self refreshAppearanceAnimated:NO];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect b = self.bounds;
    _focusRing.frame = CGRectInset(b, -2.5, -2.5);
    _clipWrap.frame = b;
    _fallbackGrad.frame = b;
    _fallbackIcon.frame = b;
    _scrimGrad.frame = b;
    _plusIcon.frame = CGRectOffset(b, 0, -4.0);
    _spinner.center = CGPointMake(CGRectGetMidX(b), CGRectGetMidY(b));

    CGSize badgeSz = [_badgeLabel sizeThatFits:CGSizeMake(b.size.width - 14.0, 20.0)];
    CGFloat bw = ceil(badgeSz.width) + 14.0;
    CGFloat bh = ceil(badgeSz.height) + 6.0;
    _badgeLabel.frame = CGRectMake(7.0, 7.0, bw, bh);
    _badgeLabel.layer.cornerRadius = bh * 0.5;

    CGFloat bottomH = 16.0;
    _bottomLabel.frame = CGRectMake(8.0, b.size.height - bottomH - 6.0, MAX(10.0, b.size.width - 16.0), bottomH);

    _borderShape.frame = b;
    UIBezierPath *bp = [UIBezierPath bezierPathWithRoundedRect:CGRectInset(b, 0.5, 0.5) cornerRadius:12.0];
    _borderShape.path = bp.CGPath;
}

- (void)refreshAppearanceAnimated:(BOOL)animated {
    BOOL occ = _slot.occupied;
    _borderShape.hidden = _focusedCard;
    if (!_focusedCard) {
        _borderShape.strokeColor = [UIColor colorWithWhite:1.0 alpha:(occ ? 0.20 : 0.24)].CGColor;
        _borderShape.lineDashPattern = occ ? nil : @[@5, @4];
    }
    _focusRing.hidden = !_focusedCard;

    _thumbView.alpha = _focusedCard ? 1.0 : 0.84;
    _plusIcon.tintColor = [UIColor colorWithWhite:1.0 alpha:(_focusedCard ? 0.98 : 0.72)];
    if (occ) {
        _bottomLabel.textColor = [UIColor colorWithWhite:1.0 alpha:(_focusedCard ? 0.98 : 0.84)];
        _bottomLabel.layer.shadowOpacity = 0.65f;
    } else {
        _bottomLabel.textColor = [UIColor colorWithWhite:1.0 alpha:(_focusedCard ? 0.92 : 0.56)];
        _bottomLabel.layer.shadowOpacity = 0.0f;
    }

    _busyOverlay.hidden = !_busy;
    if (_busy) [_spinner startAnimating];
    else [_spinner stopAnimating];

    CGFloat s = (_focusedCard ? 1.032 : 1.0) * (_landingPop ? 1.035 : 1.0) * (_flashed ? 0.955 : 1.0);
    CGAffineTransform targetT = CGAffineTransformMakeScale(s, s);
    CGFloat targetAlpha = _hiddenForLanding ? 0.0 : 1.0;
    CGFloat flashAlpha = _flashed ? 1.0 : 0.0;

    if (animated) {
        [UIView animateWithDuration:0.22 delay:0.0 usingSpringWithDamping:0.80 initialSpringVelocity:0.35
                            options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction
                         animations:^{
            self.transform = targetT;
            self.alpha = targetAlpha;
            self->_flashOverlay.alpha = flashAlpha;
        } completion:nil];
    } else {
        self.transform = targetT;
        self.alpha = targetAlpha;
        _flashOverlay.alpha = flashAlpha;
    }
}

#pragma mark - UIContextMenuInteractionDelegate

- (UIContextMenuConfiguration *)contextMenuInteraction:(UIContextMenuInteraction *)interaction
                        configurationForMenuAtLocation:(CGPoint)location {
    (void)interaction; (void)location;
    if (!_slot.occupied || _busy) return nil;
    __weak P2SlotCardView *weakSelf = self;
    return [UIContextMenuConfiguration configurationWithIdentifier:nil previewProvider:nil actionProvider:^UIMenu *(NSArray<UIMenuElement *> *suggested) {
        (void)suggested;
        UIAction *overwrite = [UIAction actionWithTitle:@"Overwrite"
                                                  image:[UIImage systemImageNamed:@"arrow.triangle.2.circlepath"]
                                             identifier:nil
                                                handler:^(__kindof UIAction *action) {
            (void)action;
            P2SlotCardView *strongSelf = weakSelf;
            if (strongSelf) [strongSelf.delegate slotCardOverwrite:strongSelf];
        }];
        UIAction *del = [UIAction actionWithTitle:@"Delete"
                                            image:[UIImage systemImageNamed:@"trash"]
                                       identifier:nil
                                          handler:^(__kindof UIAction *action) {
            (void)action;
            P2SlotCardView *strongSelf = weakSelf;
            if (strongSelf) [strongSelf.delegate slotCardDelete:strongSelf];
        }];
        del.attributes = UIMenuElementAttributesDestructive;
        return [UIMenu menuWithTitle:@"" children:@[overwrite, del]];
    }];
}

- (UITargetedPreview *)contextMenuInteraction:(UIContextMenuInteraction *)interaction
       previewForHighlightingMenuWithConfiguration:(UIContextMenuConfiguration *)configuration {
    (void)interaction; (void)configuration;
    UIPreviewParameters *params = [UIPreviewParameters new];
    params.visiblePath = [UIBezierPath bezierPathWithRoundedRect:_clipWrap.bounds cornerRadius:12.0];
    params.backgroundColor = UIColor.clearColor;
    return [[UITargetedPreview alloc] initWithView:_clipWrap parameters:params];
}

@end

// ============================================================================
// 4. Floating Save States Dock Overlay (Exact DmSaveStatesView Port)
// ============================================================================

typedef NS_OPTIONS(uint32_t, P2PadMask) {
    P2PadA     = 1u << 0,
    P2PadB     = 1u << 1,
    P2PadX     = 1u << 2,
    P2PadY     = 1u << 3,
    P2PadLeft  = 1u << 4,
    P2PadRight = 1u << 5,
    P2PadUp    = 1u << 6,
    P2PadDown  = 1u << 7,
};

@interface P2SaveStatesOverlayView : UIView <P2SlotCardDelegate>
@property (nonatomic) BOOL openedByGamepad;
- (instancetype)initWithFrame:(CGRect)frame openedByGamepad:(BOOL)byGamepad;
- (void)presentAnimated;
- (void)dismissAnimated;
@end

static P2SaveStatesOverlayView *g_dock_view = nil;

@implementation P2SaveStatesOverlayView {
    // Geometry / hit regions
    CGRect _gameRect;
    CGRect _dockFrame;
    CGRect _actionPillFrame;

    // UI layers & views
    UIView *_dismissBackdrop;
    CAGradientLayer *_bottomScrim;

    UIView *_actionPillShadow;
    UIVisualEffectView *_actionPillBlur;
    UIButton *_overwriteBtn;
    UIButton *_deleteBtn;

    UIView *_dockShadow;
    UIView *_dockClip;
    UIVisualEffectView *_dockBlur;
    UIView *_dockTint;
    UIView *_headerView;
    UILabel *_titleLabel;
    UILabel *_bannerLabel;
    UILabel *_hintLabel;
    UIButton *_headerSaveBtn;
    UIScrollView *_scrollView;
    UIView *_stripContent;

    // Data & UI state
    NSArray<P2SaveSlotModel *> *_slots;
    NSArray<P2SaveSlotModel *> *_displayItems;
    NSMutableArray<P2SlotCardView *> *_cardViews;
    NSInteger _busySlot;         // 0 = none
    NSString *_statusBanner;
    BOOL _statusError;
    NSInteger _focusIndex;       // -1 = no focus
    NSInteger _actionSlotId;     // 0 = closed
    NSInteger _actionSelection;  // 0 = Overwrite, 1 = Delete
    NSInteger _flashedSlotId;    // 0 = none
    NSInteger _hiddenLandingSlot;
    NSInteger _landedPopSlot;
    BOOL _appeared;
    BOOL _dismissing;

    // Gamepad polling state
    NSTimer *_padTimer;
    uint32_t _prevPad;
    BOOL _padInitialized;
    int _navDir;
    CFTimeInterval _navNextTime;
    CFTimeInterval _aDownTime;
    BOOL _aHoldFired;
}

- (instancetype)initWithFrame:(CGRect)frame openedByGamepad:(BOOL)byGamepad {
    if (!(self = [super initWithFrame:frame])) return nil;
    _openedByGamepad = byGamepad;
    _focusIndex = -1;
    _cardViews = [NSMutableArray array];
    self.backgroundColor = UIColor.clearColor;
    self.opaque = NO;
    self.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;

    // 1. Transparent tap-to-dismiss backdrop covering only gameRect
    _dismissBackdrop = [UIView new];
    _dismissBackdrop.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.001];
    UITapGestureRecognizer *dismissTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(backdropTapped)];
    [_dismissBackdrop addGestureRecognizer:dismissTap];
    [self addSubview:_dismissBackdrop];

    // 2. Subtle bottom gradient scrim anchored to live game viewport
    _bottomScrim = [CAGradientLayer layer];
    _bottomScrim.colors = @[
        (__bridge id)UIColor.clearColor.CGColor,
        (__bridge id)[UIColor colorWithWhite:0.0 alpha:0.44].CGColor,
    ];
    _bottomScrim.startPoint = CGPointMake(0.5, 0.0);
    _bottomScrim.endPoint = CGPointMake(0.5, 1.0);
    _bottomScrim.opacity = 0.0f;
    [self.layer addSublayer:_bottomScrim];

    // 3. Inline frosted Overwrite / Delete action pill above dock
    _actionPillShadow = [UIView new];
    _actionPillShadow.backgroundColor = UIColor.clearColor;
    _actionPillShadow.layer.shadowColor = UIColor.blackColor.CGColor;
    _actionPillShadow.layer.shadowOpacity = 0.45f;
    _actionPillShadow.layer.shadowRadius = 14.0;
    _actionPillShadow.layer.shadowOffset = CGSizeMake(0, 4);
    _actionPillShadow.hidden = YES;
    _actionPillShadow.alpha = 0.0;
    [self addSubview:_actionPillShadow];

    _actionPillBlur = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark]];
    _actionPillBlur.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    _actionPillBlur.clipsToBounds = YES;
    _actionPillBlur.layer.borderWidth = 1.0;
    _actionPillBlur.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.22].CGColor;
    [_actionPillShadow addSubview:_actionPillBlur];

    _overwriteBtn = [self makeActionPillButtonWithTitle:@"Overwrite" symbol:@"arrow.triangle.2.circlepath" action:@selector(actionOverwriteTapped)];
    _deleteBtn    = [self makeActionPillButtonWithTitle:@"Delete"    symbol:@"trash"                       action:@selector(actionDeleteTapped)];
    [_actionPillBlur.contentView addSubview:_overwriteBtn];
    [_actionPillBlur.contentView addSubview:_deleteBtn];

    // 4. Floating obsidian frosted-glass dock container
    _dockShadow = [UIView new];
    _dockShadow.backgroundColor = UIColor.clearColor;
    _dockShadow.layer.shadowColor = UIColor.blackColor.CGColor;
    _dockShadow.layer.shadowOpacity = 0.48f;
    _dockShadow.layer.shadowRadius = 22.0;
    _dockShadow.layer.shadowOffset = CGSizeMake(0, 8);
    _dockShadow.alpha = 0.0;
    [self addSubview:_dockShadow];

    _dockClip = [UIView new];
    _dockClip.clipsToBounds = YES;
    _dockClip.layer.cornerCurve = kCACornerCurveContinuous;
    _dockClip.layer.borderWidth = 1.0;
    _dockClip.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.22].CGColor;
    [_dockShadow addSubview:_dockClip];

    _dockBlur = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark]];
    _dockBlur.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    _dockBlur.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [_dockClip addSubview:_dockBlur];

    _dockTint = [UIView new];
    _dockTint.backgroundColor = [UIColor colorWithRed:0.07 green:0.075 blue:0.095 alpha:0.72];
    _dockTint.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _dockTint.userInteractionEnabled = NO;
    [_dockClip addSubview:_dockTint];

    // Header row
    _headerView = [UIView new];
    [_dockClip addSubview:_headerView];

    _titleLabel = [UILabel new];
    NSDictionary *titleAttrs = @{
        NSFontAttributeName: [UIFont systemFontOfSize:14.5 weight:UIFontWeightSemibold],
        NSForegroundColorAttributeName: [UIColor colorWithWhite:1.0 alpha:0.94],
        NSKernAttributeName: @(-0.25),
    };
    _titleLabel.attributedText = [[NSAttributedString alloc] initWithString:@"Save States" attributes:titleAttrs];
    [_headerView addSubview:_titleLabel];

    _bannerLabel = [UILabel new];
    _bannerLabel.font = [UIFont systemFontOfSize:11.0 weight:UIFontWeightSemibold];
    _bannerLabel.textAlignment = NSTextAlignmentCenter;
    _bannerLabel.clipsToBounds = YES;
    _bannerLabel.hidden = YES;
    [_headerView addSubview:_bannerLabel];

    _hintLabel = [UILabel new];
    _hintLabel.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightMedium];
    _hintLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.62];
    _hintLabel.textAlignment = NSTextAlignmentRight;
    _hintLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    _hintLabel.hidden = YES;
    [_headerView addSubview:_hintLabel];

    _headerSaveBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    UIImageSymbolConfiguration *sCfg = [UIImageSymbolConfiguration configurationWithPointSize:10.5 weight:UIImageSymbolWeightSemibold];
    [_headerSaveBtn setImage:[UIImage systemImageNamed:@"plus" withConfiguration:sCfg] forState:UIControlStateNormal];
    [_headerSaveBtn setTitle:@" Save" forState:UIControlStateNormal];
    _headerSaveBtn.titleLabel.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightSemibold];
    _headerSaveBtn.tintColor = [UIColor colorWithWhite:1.0 alpha:0.92];
    [_headerSaveBtn setTitleColor:[UIColor colorWithWhite:1.0 alpha:0.92] forState:UIControlStateNormal];
    _headerSaveBtn.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.14];
    _headerSaveBtn.clipsToBounds = YES;
    [_headerSaveBtn addTarget:self action:@selector(headerSaveTapped) forControlEvents:UIControlEventTouchUpInside];
    [_headerView addSubview:_headerSaveBtn];

    // Horizontal card strip
    _scrollView = [UIScrollView new];
    _scrollView.showsHorizontalScrollIndicator = NO;
    _scrollView.showsVerticalScrollIndicator = NO;
    _scrollView.alwaysBounceHorizontal = YES;
    _scrollView.clipsToBounds = NO;
    [_dockClip addSubview:_scrollView];

    _stripContent = [UIView new];
    [_scrollView addSubview:_stripContent];

    [self reloadSlots];
    if (byGamepad && _displayItems.count > 0) {
        _focusIndex = 0;
    }
    [self startGamepadTimer];
    return self;
}

- (void)dealloc {
    [_padTimer invalidate];
    _padTimer = nil;
}

- (UIButton *)makeActionPillButtonWithTitle:(NSString *)title symbol:(NSString *)symbol action:(SEL)action {
    UIButton *btn = [UIButton buttonWithType:UIButtonTypeCustom];
    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:11.5 weight:UIImageSymbolWeightSemibold];
    [btn setImage:[[UIImage systemImageNamed:symbol withConfiguration:cfg] imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate]
         forState:UIControlStateNormal];
    [btn setTitle:[NSString stringWithFormat:@" %@", title] forState:UIControlStateNormal];
    btn.titleLabel.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightSemibold];
    btn.clipsToBounds = YES;
    [btn addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return btn;
}

// ---- Hit-testing (exact SaveStatesPassthroughView rules!) ----

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if (_dismissing) return nil;
    if (CGRectContainsPoint(_dockFrame, point)) {
        return [super hitTest:point withEvent:event];
    }
    if (!CGRectIsEmpty(_actionPillFrame) && CGRectContainsPoint(_actionPillFrame, point)) {
        return [super hitTest:point withEvent:event];
    }
    CGRect g = (_gameRect.size.width > 40.0 && _gameRect.size.height > 40.0) ? _gameRect : self.bounds;
    BOOL isSplitDSMode = CGRectGetMaxY(g) < self.bounds.size.height - 60.0;
    if (isSplitDSMode) {
        if (point.y >= CGRectGetMaxY(g)) return nil; // Never block bottom DS gamepad!
    } else {
        BOOL inTouchSideBand = (point.y >= self.bounds.size.height * 0.36) &&
                               (point.x < self.bounds.size.width * 0.26 || point.x > self.bounds.size.width * 0.74);
        if (inTouchSideBand) return nil;
    }
    return [super hitTest:point withEvent:event];
}

// ---- Present & Dismiss ----

- (void)presentAnimated {
    [self setNeedsLayout];
    [self layoutIfNeeded];
    _dockShadow.transform = CGAffineTransformMakeTranslation(0, 32.0);
    _dockShadow.alpha = 0.0;
    _bottomScrim.opacity = 0.0f;
    [UIView animateWithDuration:0.32 delay:0.0 usingSpringWithDamping:0.86 initialSpringVelocity:0.35
                        options:UIViewAnimationOptionAllowUserInteraction
                     animations:^{
        self->_appeared = YES;
        self->_dockShadow.transform = CGAffineTransformIdentity;
        self->_dockShadow.alpha = 1.0;
        self->_bottomScrim.opacity = 1.0f;
    } completion:nil];
}

- (void)dismissAnimated {
    if (_dismissing) return;
    _dismissing = YES;
    [_padTimer invalidate];
    _padTimer = nil;
    if (g_dock_view == self) g_dock_view = nil;
    [UIView animateWithDuration:0.16 delay:0.0 options:UIViewAnimationOptionCurveEaseIn animations:^{
        self.alpha = 0.0;
    } completion:^(BOOL finished) {
        (void)finished;
        [self removeFromSuperview];
    }];
}

// ---- Data Model & Card Strip Sync ----

- (NSInteger)firstEmptySlotId {
    for (P2SaveSlotModel *m in _slots) {
        if (!m.occupied) return m.slotId;
    }
    return 0;
}

- (void)reloadSlots {
    P2SaveSlotInfo raw[P2_SS_MAX_SLOTS];
    int n = p2_ss_list_slots(raw, P2_SS_MAX_SLOTS);
    NSMutableArray<P2SaveSlotModel *> *all = [NSMutableArray arrayWithCapacity:(NSUInteger)n];
    NSMutableArray<P2SaveSlotModel *> *occupied = [NSMutableArray array];
    P2SaveSlotModel *firstEmpty = nil;
    for (int i = 0; i < n; i++) {
        P2SaveSlotModel *m = [P2SaveSlotModel modelFromInfo:&raw[i]];
        [all addObject:m];
        if (m.occupied) [occupied addObject:m];
        else if (!firstEmpty) firstEmpty = m;
    }
    _slots = all;
    if (firstEmpty) [occupied addObject:firstEmpty];
    _displayItems = occupied;

    if (_displayItems.count == 0) {
        _focusIndex = -1;
    } else if (_focusIndex >= (NSInteger)_displayItems.count) {
        _focusIndex = (NSInteger)_displayItems.count - 1;
    }

    // Rebuild / reuse card views cleanly and bind slot data + thumbnails once
    while (_cardViews.count > _displayItems.count) {
        P2SlotCardView *v = _cardViews.lastObject;
        [v removeFromSuperview];
        [_cardViews removeLastObject];
    }
    while (_cardViews.count < _displayItems.count) {
        P2SlotCardView *v = [P2SlotCardView new];
        v.delegate = self;
        [_stripContent addSubview:v];
        [_cardViews addObject:v];
    }
    for (NSUInteger i = 0; i < _cardViews.count && i < _displayItems.count; i++) {
        [_cardViews[i] configureWithSlot:_displayItems[i] size:_cardViews[i].bounds.size];
    }

    [self setNeedsLayout];
    [self layoutIfNeeded];
    [self syncVisualStatesAnimated:NO];
}

- (NSString *)currentHintText {
    if (_actionSlotId > 0) return @"A  Confirm   •   B  Back";
    if (_focusIndex >= 0 && _focusIndex < (NSInteger)_displayItems.count && !_displayItems[(NSUInteger)_focusIndex].occupied) {
        return @"A  Save   •   B  Close";
    }
    return @"A  Load   •   X  Save";
}

- (void)syncVisualStatesAnimated:(BOOL)animated {
    // Header status banner
    if (_statusBanner.length > 0) {
        _bannerLabel.hidden = NO;
        _bannerLabel.text = _statusBanner;
        if (_statusError) {
            _bannerLabel.textColor = [UIColor colorWithRed:1.0 green:0.46 blue:0.46 alpha:1.0];
            _bannerLabel.backgroundColor = [UIColor colorWithRed:0.88 green:0.18 blue:0.22 alpha:0.26];
        } else {
            _bannerLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.94];
            _bannerLabel.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.14];
        }
    } else {
        _bannerLabel.hidden = YES;
    }

    // Header right: gamepad hints OR "+ Save" capsule
    BOOL showHints = (_focusIndex >= 0 || _openedByGamepad || _actionSlotId > 0);
    _hintLabel.hidden = !showHints;
    if (showHints) _hintLabel.text = [self currentHintText];
    _headerSaveBtn.hidden = showHints || ([self firstEmptySlotId] == 0);

    // Inline Overwrite / Delete pill
    BOOL pillOpen = (_actionSlotId > 0);
    [self styleActionPillButtons];
    if (pillOpen && _actionPillShadow.hidden) {
        _actionPillShadow.hidden = NO;
        _actionPillShadow.alpha = 0.0;
        _actionPillShadow.transform = CGAffineTransformMakeScale(0.94, 0.94);
        [UIView animateWithDuration:0.22 delay:0 usingSpringWithDamping:0.85 initialSpringVelocity:0.3
                            options:UIViewAnimationOptionAllowUserInteraction
                         animations:^{
            self->_actionPillShadow.alpha = 1.0;
            self->_actionPillShadow.transform = CGAffineTransformIdentity;
        } completion:nil];
    } else if (!pillOpen && !_actionPillShadow.hidden) {
        [UIView animateWithDuration:0.14 delay:0 options:UIViewAnimationOptionCurveEaseOut animations:^{
            self->_actionPillShadow.alpha = 0.0;
            self->_actionPillShadow.transform = CGAffineTransformMakeScale(0.94, 0.94);
        } completion:^(BOOL finished) {
            (void)finished;
            if (self->_actionSlotId == 0) self->_actionPillShadow.hidden = YES;
        }];
    }

    // Cards
    for (NSUInteger i = 0; i < _cardViews.count && i < _displayItems.count; i++) {
        P2SlotCardView *card = _cardViews[i];
        P2SaveSlotModel *slot = _displayItems[i];
        card.focusedCard = (_focusIndex == (NSInteger)i);
        card.flashed = (_flashedSlotId == slot.slotId);
        card.busy = (_busySlot == slot.slotId);
        card.hiddenForLanding = (_hiddenLandingSlot == slot.slotId);
        card.landingPop = (_landedPopSlot == slot.slotId);
        [card refreshAppearanceAnimated:animated];
    }
    [self layoutHeaderSubviews];
}

- (void)styleActionPillButtons {
    if (_actionSelection == 0) {
        _overwriteBtn.backgroundColor = UIColor.whiteColor;
        _overwriteBtn.tintColor = UIColor.blackColor;
        [_overwriteBtn setTitleColor:UIColor.blackColor forState:UIControlStateNormal];

        _deleteBtn.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.14];
        UIColor *softRed = [UIColor colorWithRed:1.0 green:0.42 blue:0.42 alpha:1.0];
        _deleteBtn.tintColor = softRed;
        [_deleteBtn setTitleColor:softRed forState:UIControlStateNormal];
    } else {
        _overwriteBtn.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.14];
        _overwriteBtn.tintColor = UIColor.whiteColor;
        [_overwriteBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];

        _deleteBtn.backgroundColor = [UIColor colorWithRed:0.88 green:0.16 blue:0.20 alpha:1.0];
        _deleteBtn.tintColor = UIColor.whiteColor;
        [_deleteBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    }
}

// ---- Layout (exact DmSaveStatesView proportions) ----

- (void)layoutHeaderSubviews {
    CGRect hb = _headerView.bounds;
    if (CGRectIsEmpty(hb)) return;
    CGFloat sidePad = _dockFrame.size.width > 420.0 ? 16.0 : 12.0;

    CGSize tSz = [_titleLabel sizeThatFits:hb.size];
    _titleLabel.frame = CGRectMake(sidePad, floor((hb.size.height - tSz.height) * 0.5), ceil(tSz.width), ceil(tSz.height));

    CGFloat rightEdge = hb.size.width - sidePad;
    CGFloat leftLimit = CGRectGetMaxX(_titleLabel.frame) + 8.0;

    if (!_bannerLabel.hidden) {
        CGSize bSz = [_bannerLabel sizeThatFits:CGSizeMake(180.0, 22.0)];
        CGFloat bw = ceil(bSz.width) + 16.0;
        CGFloat bh = ceil(bSz.height) + 5.0;
        _bannerLabel.frame = CGRectMake(leftLimit, floor((hb.size.height - bh) * 0.5), bw, bh);
        _bannerLabel.layer.cornerRadius = bh * 0.5;
        leftLimit = CGRectGetMaxX(_bannerLabel.frame) + 8.0;
    }

    if (!_headerSaveBtn.hidden) {
        CGSize sSz = [_headerSaveBtn sizeThatFits:CGSizeMake(120.0, 24.0)];
        CGFloat sw = ceil(sSz.width) + 20.0;
        CGFloat sh = MAX(22.0, ceil(sSz.height) + 8.0);
        _headerSaveBtn.frame = CGRectMake(rightEdge - sw, floor((hb.size.height - sh) * 0.5), sw, sh);
        _headerSaveBtn.layer.cornerRadius = sh * 0.5;
    }

    if (!_hintLabel.hidden) {
        CGFloat avail = MAX(40.0, rightEdge - leftLimit);
        _hintLabel.frame = CGRectMake(leftLimit, 0.0, avail, hb.size.height);
    }
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect full = self.bounds;
    if (CGRectIsEmpty(full)) return;

    P2Layout lay = p2_scene_current_layout();
    CGRect gameRect = (lay.game.size.width > 40.0 && lay.game.size.height > 40.0) ? lay.game : full;
    _gameRect = gameRect;

    CGFloat horizMargin = gameRect.size.width > 500.0 ? 22.0 : 12.0;
    CGFloat maxDockW = MIN(gameRect.size.width - horizMargin * 2.0, 620.0);
    CGFloat targetDockW = MAX(MIN(gameRect.size.width - 16.0, 340.0), MIN(maxDockW, round(gameRect.size.width * 0.84)));
    CGFloat dockW = MIN(targetDockW, gameRect.size.width - 16.0);
    CGFloat sidePad = dockW > 420.0 ? 16.0 : 12.0;
    CGFloat cardGap = dockW > 420.0 ? 12.0 : 9.0;
    CGFloat innerW = dockW - sidePad * 2.0;
    CGFloat cardW = MAX(96.0, MIN(184.0, floor((innerW - cardGap * 2.0) / 3.0)));
    CGFloat cardH = round(cardW * 192.0 / 336.0);
    CGFloat cornerR = dockW > 420.0 ? 20.0 : 17.0;
    CGFloat headerH = 32.0;
    CGFloat scrollH = cardH + 20.0;
    CGFloat dockH = headerH + scrollH + 4.0;

    UIEdgeInsets sa = self.safeAreaInsets;
    CGFloat safeBottomLimit = full.size.height - MAX(sa.bottom, 10.0);
    CGFloat dockBottom = MIN(CGRectGetMaxY(gameRect) - 12.0, safeBottomLimit);
    CGFloat dockCenterX = CGRectGetMidX(gameRect);
    CGFloat dockY = MAX(CGRectGetMinY(gameRect) + 8.0, dockBottom - dockH);
    CGRect dockRect = CGRectMake(floor(dockCenterX - dockW * 0.5), floor(dockY), floor(dockW), floor(dockH));
    _dockFrame = dockRect;

    _dismissBackdrop.frame = gameRect;

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    CGFloat fadeH = MIN(gameRect.size.height * 0.50, dockH + 86.0);
    _bottomScrim.frame = CGRectMake(gameRect.origin.x, CGRectGetMaxY(gameRect) - fadeH, gameRect.size.width, fadeH);
    [CATransaction commit];

    // Action pill frame directly above dock
    CGFloat owW = ceil([_overwriteBtn sizeThatFits:CGSizeMake(160, 34)].width) + 26.0;
    CGFloat dlW = ceil([_deleteBtn sizeThatFits:CGSizeMake(160, 34)].width) + 26.0;
    CGFloat btnH = 30.0;
    CGFloat pillW = 5.0 + owW + 7.0 + dlW + 5.0;
    CGFloat pillH = btnH + 10.0;
    CGFloat pillY = MAX(CGRectGetMinY(gameRect) + 4.0, dockY - pillH - 6.0);
    CGRect pillRect = CGRectMake(floor(dockCenterX - pillW * 0.5), floor(pillY), floor(pillW), floor(pillH));
    _actionPillFrame = (_actionSlotId > 0) ? pillRect : CGRectZero;

    _actionPillShadow.bounds = CGRectMake(0, 0, pillRect.size.width, pillRect.size.height);
    _actionPillShadow.center = CGPointMake(CGRectGetMidX(pillRect), CGRectGetMidY(pillRect));
    _actionPillShadow.layer.shadowPath = [UIBezierPath bezierPathWithRoundedRect:_actionPillShadow.bounds cornerRadius:pillH * 0.5].CGPath;
    _actionPillBlur.frame = _actionPillShadow.bounds;
    _actionPillBlur.layer.cornerRadius = pillH * 0.5;
    _overwriteBtn.frame = CGRectMake(5.0, 5.0, owW, btnH);
    _overwriteBtn.layer.cornerRadius = btnH * 0.5;
    _deleteBtn.frame = CGRectMake(5.0 + owW + 7.0, 5.0, dlW, btnH);
    _deleteBtn.layer.cornerRadius = btnH * 0.5;

    // Dock frames (preserve transform during slide-in animation)
    CGAffineTransform savedT = _dockShadow.transform;
    _dockShadow.transform = CGAffineTransformIdentity;
    _dockShadow.frame = dockRect;
    _dockShadow.layer.shadowPath = [UIBezierPath bezierPathWithRoundedRect:_dockShadow.bounds cornerRadius:cornerR].CGPath;
    _dockShadow.transform = savedT;

    _dockClip.frame = _dockShadow.bounds;
    _dockClip.layer.cornerRadius = cornerR;
    _dockBlur.frame = _dockClip.bounds;
    _dockTint.frame = _dockClip.bounds;

    _headerView.frame = CGRectMake(0.0, 2.0, dockRect.size.width, headerH);
    [self layoutHeaderSubviews];

    _scrollView.frame = CGRectMake(0.0, 2.0 + headerH, dockRect.size.width, scrollH);

    // Card strip layout (centered when narrower than innerW)
    NSUInteger count = _displayItems.count;
    CGFloat cardsTotalW = count > 0 ? (count * cardW + (count - 1) * cardGap) : 0.0;
    CGFloat contentW = MAX(dockRect.size.width, cardsTotalW + sidePad * 2.0);
    _scrollView.contentSize = CGSizeMake(contentW, scrollH);
    _stripContent.frame = CGRectMake(0.0, 0.0, contentW, scrollH);

    CGFloat startX = (cardsTotalW < innerW)
        ? floor((dockRect.size.width - cardsTotalW) * 0.5)
        : sidePad;
    for (NSUInteger i = 0; i < _cardViews.count && i < count; i++) {
        P2SlotCardView *card = _cardViews[i];
        CGAffineTransform ct = card.transform;
        card.transform = CGAffineTransformIdentity;
        card.frame = CGRectMake(startX + i * (cardW + cardGap), 10.0, cardW, cardH);
        card.transform = ct;
    }
}

- (void)scrollFocusedCardIntoView {
    if (_focusIndex < 0 || _focusIndex >= (NSInteger)_cardViews.count) return;
    P2SlotCardView *card = _cardViews[(NSUInteger)_focusIndex];
    CGFloat targetX = CGRectGetMidX(card.frame) - _scrollView.bounds.size.width * 0.5;
    CGFloat maxX = MAX(0.0, _scrollView.contentSize.width - _scrollView.bounds.size.width);
    targetX = MAX(0.0, MIN(maxX, targetX));
    [_scrollView setContentOffset:CGPointMake(targetX, 0.0) animated:YES];
}

// ---- Actions & Animations ----

- (void)backdropTapped {
    if (_actionSlotId > 0) {
        _actionSlotId = 0;
        [self syncVisualStatesAnimated:YES];
        [self setNeedsLayout];
    } else {
        [self dismissAnimated];
    }
}

- (void)headerSaveTapped {
    NSInteger empty = [self firstEmptySlotId];
    if (empty > 0) [self saveSlot:empty];
}

- (void)actionOverwriteTapped {
    NSInteger slot = _actionSlotId;
    _actionSlotId = 0;
    [self syncVisualStatesAnimated:YES];
    [self setNeedsLayout];
    if (slot > 0) [self saveSlot:slot];
}

- (void)actionDeleteTapped {
    NSInteger slot = _actionSlotId;
    _actionSlotId = 0;
    [self syncVisualStatesAnimated:YES];
    [self setNeedsLayout];
    if (slot > 0) [self deleteSlot:slot];
}

- (void)triggerFlashForSlot:(NSInteger)slotId {
    _flashedSlotId = slotId;
    [self syncVisualStatesAnimated:YES];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.16 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (self->_flashedSlotId == slotId) {
            self->_flashedSlotId = 0;
            [self syncVisualStatesAnimated:YES];
        }
    });
}

- (void)slotCardTapped:(P2SlotCardView *)card {
    if (!card.slot || _busySlot > 0) return;
    [self triggerFlashForSlot:card.slot.slotId];
    if (card.slot.occupied) {
        [self loadSlot:card.slot.slotId];
    } else {
        [self saveSlot:card.slot.slotId];
    }
}

- (void)slotCardOverwrite:(P2SlotCardView *)card {
    if (card.slot) [self saveSlot:card.slot.slotId];
}

- (void)slotCardDelete:(P2SlotCardView *)card {
    if (card.slot) [self deleteSlot:card.slot.slotId];
}

typedef void (^P2SSBridgeBlock)(BOOL ok, NSString *msg);

static void p2_ss_objc_bridge_cb(int slot, int is_load, int ok, const char *msg, void *user) {
    (void)slot; (void)is_load;
    if (!user) return;
    P2SSBridgeBlock block = (__bridge_transfer P2SSBridgeBlock)user;
    NSString *text = msg ? [NSString stringWithUTF8String:msg] : (ok ? @"Done" : @"Failed");
    block(ok != 0, text);
}

- (CGRect)cardRectInWindowForSlot:(NSInteger)slotId {
    UIWindow *win = self.window;
    if (!win) return CGRectZero;
    for (NSUInteger i = 0; i < _cardViews.count && i < _displayItems.count; i++) {
        if (_displayItems[i].slotId == slotId) {
            P2SlotCardView *cv = _cardViews[i];
            CGAffineTransform saved = cv.transform;
            cv.transform = CGAffineTransformIdentity;
            CGRect r = [cv convertRect:cv.bounds toView:win];
            cv.transform = saved;
            return r;
        }
    }
    return CGRectZero;
}

- (void)playSaveScreenshotAnimationForSlot:(NSInteger)slotId thumbPath:(NSString *)thumbPath {
    UIWindow *win = self.window;
    CGRect destRect = [self cardRectInWindowForSlot:slotId];
    if (!win || CGRectIsEmpty(destRect)) {
        _hiddenLandingSlot = 0;
        [self syncVisualStatesAnimated:NO];
        return;
    }

    CGRect gameRect = (_gameRect.size.width > 40.0 && _gameRect.size.height > 40.0) ? _gameRect : win.bounds;
    UIImage *thumb = thumbPath.length > 0 ? [UIImage imageWithContentsOfFile:thumbPath] : nil;

    // 1. Crisp white shutter flash over gameRect
    UIView *flash = [[UIView alloc] initWithFrame:gameRect];
    flash.backgroundColor = UIColor.whiteColor;
    flash.alpha = 0.85;
    flash.userInteractionEnabled = NO;
    [win addSubview:flash];
    [UIView animateWithDuration:0.20 delay:0.0 options:UIViewAnimationOptionCurveEaseOut animations:^{
        flash.alpha = 0.0;
    } completion:^(BOOL finished) {
        (void)finished;
        [flash removeFromSuperview];
    }];

    // 2. Full-viewport screenshot lifts inward then swoops straight into the landing slot card!
    UIView *flyWrap = [[UIView alloc] initWithFrame:gameRect];
    flyWrap.userInteractionEnabled = NO;
    flyWrap.backgroundColor = UIColor.clearColor;
    flyWrap.layer.shadowColor = UIColor.blackColor.CGColor;
    flyWrap.layer.shadowOpacity = 0.0f;
    flyWrap.layer.shadowRadius = 18.0;
    flyWrap.layer.shadowOffset = CGSizeMake(0, 8);

    UIImageView *flyImg = [[UIImageView alloc] initWithFrame:flyWrap.bounds];
    flyImg.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    flyImg.contentMode = UIViewContentModeScaleAspectFill;
    flyImg.clipsToBounds = YES;
    flyImg.image = thumb;
    flyImg.backgroundColor = [UIColor colorWithWhite:0.10 alpha:1.0];
    flyImg.layer.cornerRadius = 0.0;
    flyImg.layer.cornerCurve = kCACornerCurveContinuous;
    flyImg.layer.borderColor = UIColor.whiteColor.CGColor;
    flyImg.layer.borderWidth = 3.0;
    [flyWrap addSubview:flyImg];
    [win addSubview:flyWrap];

    CGFloat insetX = MIN(18.0, gameRect.size.width * 0.04);
    CGFloat insetY = MIN(18.0, gameRect.size.height * 0.04);
    CGRect liftedRect = CGRectInset(gameRect, insetX, insetY);

    __weak P2SaveStatesOverlayView *weakSelf = self;
    [UIView animateWithDuration:0.13 delay:0.0 options:UIViewAnimationOptionCurveEaseOut animations:^{
        flyWrap.frame = liftedRect;
        flyWrap.layer.shadowOpacity = 0.42f;
        flyImg.layer.cornerRadius = 16.0;
    } completion:^(BOOL finished) {
        (void)finished;
        [UIView animateWithDuration:0.42 delay:0.03 usingSpringWithDamping:0.84 initialSpringVelocity:0.35
                            options:UIViewAnimationOptionCurveEaseInOut
                         animations:^{
            P2SaveStatesOverlayView *ss = weakSelf;
            CGRect target = ss ? [ss cardRectInWindowForSlot:slotId] : destRect;
            if (CGRectIsEmpty(target)) target = destRect;
            flyWrap.frame = target;
            flyWrap.layer.shadowRadius = 10.0;
            flyWrap.layer.shadowOffset = CGSizeMake(0, 4);
            flyImg.layer.cornerRadius = 12.0;
            flyImg.layer.borderWidth = 1.0;
            flyImg.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.24].CGColor;
        } completion:^(BOOL done) {
            (void)done;
            [flyWrap removeFromSuperview];
            P2SaveStatesOverlayView *ss = weakSelf;
            if (!ss) return;
            ss->_hiddenLandingSlot = 0;
            ss->_landedPopSlot = slotId;
            [ss syncVisualStatesAnimated:NO];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.02 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                if (ss->_landedPopSlot == slotId) {
                    ss->_landedPopSlot = 0;
                    [ss syncVisualStatesAnimated:YES];
                }
            });
        }];
    }];
}

- (void)saveSlot:(NSInteger)slotId {
    if (_busySlot > 0) return;
    _busySlot = slotId;
    _statusBanner = @"Saving…";
    _statusError = NO;
    [self syncVisualStatesAnimated:YES];

    __weak P2SaveStatesOverlayView *weakSelf = self;
    P2SSBridgeBlock blk = ^(BOOL ok, NSString *msg) {
        P2SaveStatesOverlayView *ss = weakSelf;
        if (!ss) return;
        ss->_busySlot = 0;
        ss->_statusBanner = ok ? nil : msg;
        ss->_statusError = !ok;
        [ss reloadSlots];
        if (ok) {
            NSInteger savedIdx = -1;
            for (NSUInteger i = 0; i < ss->_displayItems.count; i++) {
                if (ss->_displayItems[i].slotId == slotId) {
                    savedIdx = (NSInteger)i;
                    break;
                }
            }
            if (ss->_focusIndex >= 0 && savedIdx >= 0) {
                ss->_focusIndex = savedIdx;
            }
            if (savedIdx >= 0 && savedIdx < (NSInteger)ss->_cardViews.count) {
                P2SlotCardView *card = ss->_cardViews[(NSUInteger)savedIdx];
                CGFloat targetX = CGRectGetMidX(card.frame) - ss->_scrollView.bounds.size.width * 0.5;
                CGFloat maxX = MAX(0.0, ss->_scrollView.contentSize.width - ss->_scrollView.bounds.size.width);
                [ss->_scrollView setContentOffset:CGPointMake(MAX(0.0, MIN(maxX, targetX)), 0.0) animated:NO];
            }
            ss->_hiddenLandingSlot = slotId;
            [ss syncVisualStatesAnimated:NO];
            p2_haptics_quick_action();
            NSString *thumbPath = @"";
            for (P2SaveSlotModel *m in ss->_slots) {
                if (m.slotId == slotId) { thumbPath = m.thumbPath ?: @""; break; }
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                [ss playSaveScreenshotAnimationForSlot:slotId thumbPath:thumbPath];
            });
        } else {
            UINotificationFeedbackGenerator *gen = [UINotificationFeedbackGenerator new];
            [gen notificationOccurred:UINotificationFeedbackTypeError];
        }
    };

    void *ctx = (__bridge_retained void *)[blk copy];
    if (!p2_ss_request_save((int)slotId, p2_ss_objc_bridge_cb, ctx)) {
        CFRelease(ctx);
        _busySlot = 0;
        _statusBanner = @"Save already in progress";
        _statusError = YES;
        [self syncVisualStatesAnimated:YES];
    }
}

- (void)loadSlot:(NSInteger)slotId {
    if (_busySlot > 0) return;
    _busySlot = slotId;
    _statusBanner = nil;
    _statusError = NO;
    [self syncVisualStatesAnimated:YES];
    p2_haptics_click(0.55f);

    NSString *thumbPath = @"";
    for (P2SaveSlotModel *m in _slots) {
        if (m.slotId == slotId) { thumbPath = m.thumbPath ?: @""; break; }
    }
    UIImage *afterImg = thumbPath.length > 0 ? [UIImage imageWithContentsOfFile:thumbPath] : nil;
    UIWindow *win = self.window;
    CGRect gameRect = (_gameRect.size.width > 40.0 && _gameRect.size.height > 40.0) ? _gameRect : (win ? win.bounds : CGRectZero);

    // Capture live pre-load frame for the prismatic ripple transition, then dispatch native load!
    __weak P2SaveStatesOverlayView *weakSelf = self;
    p2_ss_capture_live_frame(^(UIImage *_Nullable beforeImg) {
        unsigned long baseFrames = atomic_load(&rt_ios_frames);
        P2SSBridgeBlock blk = ^(BOOL ok, NSString *msg) {
            P2SaveStatesOverlayView *ss = weakSelf;
            if (!ss) return;
            ss->_busySlot = 0;
            if (ok) {
                UINotificationFeedbackGenerator *gen = [UINotificationFeedbackGenerator new];
                [gen notificationOccurred:UINotificationFeedbackTypeSuccess];
                if (win && !CGRectIsEmpty(gameRect) && (beforeImg || afterImg)) {
                    P2LoadRippleView *ripple = [[P2LoadRippleView alloc] initWithFrame:gameRect];
                    [win addSubview:ripple];
                    [ripple startWithBefore:beforeImg after:afterImg baselineFrames:baseFrames];
                }
                [ss dismissAnimated];
            } else {
                ss->_statusBanner = msg;
                ss->_statusError = YES;
                [ss syncVisualStatesAnimated:YES];
                UINotificationFeedbackGenerator *gen = [UINotificationFeedbackGenerator new];
                [gen notificationOccurred:UINotificationFeedbackTypeError];
            }
        };
        void *ctx = (__bridge_retained void *)[blk copy];
        if (!p2_ss_request_load((int)slotId, p2_ss_objc_bridge_cb, ctx)) {
            CFRelease(ctx);
            P2SaveStatesOverlayView *ss = weakSelf;
            if (!ss) return;
            ss->_busySlot = 0;
            ss->_statusBanner = @"Slot unavailable";
            ss->_statusError = YES;
            [ss syncVisualStatesAnimated:YES];
        }
    });
}

- (void)deleteSlot:(NSInteger)slotId {
    p2_ss_delete_slot((int)slotId);
    p2_haptics_click(0.35f);
    _statusBanner = nil;
    _statusError = NO;
    [self reloadSlots];
}

// ---- Physical Gamepad (GCController) Navigation ----

- (void)startGamepadTimer {
    _padInitialized = NO;
    _navDir = 0;
    _aDownTime = 0.0;
    _aHoldFired = NO;
    __weak P2SaveStatesOverlayView *weakSelf = self;
    _padTimer = [NSTimer timerWithTimeInterval:1.0 / 60.0 repeats:YES block:^(NSTimer *t) {
        (void)t;
        [weakSelf pollGamepad];
    }];
    [NSRunLoop.mainRunLoop addTimer:_padTimer forMode:NSRunLoopCommonModes];
}

- (void)pollGamepad {
    uint32_t b = 0;
    float lx = 0.0f, ly = 0.0f;
    for (GCController *c in GCController.controllers) {
        GCExtendedGamepad *gp = c.extendedGamepad;
        if (!gp) continue;
        if (gp.buttonA.pressed) b |= P2PadA;
        if (gp.buttonB.pressed) b |= P2PadB;
        if (gp.buttonX.pressed) b |= P2PadX;
        if (gp.buttonY.pressed) b |= P2PadY;
        if (gp.dpad.left.pressed)  b |= P2PadLeft;
        if (gp.dpad.right.pressed) b |= P2PadRight;
        if (gp.dpad.up.pressed)    b |= P2PadUp;
        if (gp.dpad.down.pressed)  b |= P2PadDown;
        if (fabsf(gp.leftThumbstick.xAxis.value) > fabsf(lx)) lx = gp.leftThumbstick.xAxis.value;
        if (fabsf(gp.leftThumbstick.yAxis.value) > fabsf(ly)) ly = gp.leftThumbstick.yAxis.value;
    }

    CFTimeInterval now = CACurrentMediaTime();
    if (!_padInitialized) {
        _prevPad = b;
        _padInitialized = YES;
        return;
    }

    uint32_t pressed  = b & ~_prevPad;
    uint32_t released = ~b & _prevPad;
    _prevPad = b;

    if (_displayItems.count == 0) {
        if (pressed & P2PadB) [self dismissAnimated];
        return;
    }

    int hDir = 0;
    if ((b & P2PadLeft) || lx < -0.45f) hDir = -1;
    else if ((b & P2PadRight) || lx > 0.45f) hDir = 1;
    int vDir = 0;
    if ((b & P2PadUp) || ly > 0.45f) vDir = -1;
    else if ((b & P2PadDown) || ly < -0.45f) vDir = 1;

    // Inline Overwrite / Delete pill navigation
    if (_actionSlotId > 0) {
        int dir = hDir != 0 ? hDir : vDir;
        if (dir != 0) {
            if (dir != _navDir) {
                _navDir = dir;
                _navNextTime = now + 0.30;
                _actionSelection = (_actionSelection == 0) ? 1 : 0;
                p2_haptics_click(0.32f);
                [self syncVisualStatesAnimated:YES];
            } else if (now >= _navNextTime) {
                _navNextTime = now + 0.16;
                _actionSelection = (_actionSelection == 0) ? 1 : 0;
                p2_haptics_click(0.32f);
                [self syncVisualStatesAnimated:YES];
            }
        } else {
            _navDir = 0;
        }
        if (pressed & P2PadB) {
            _actionSlotId = 0;
            p2_haptics_click(0.32f);
            [self syncVisualStatesAnimated:YES];
            [self setNeedsLayout];
            return;
        }
        if (pressed & P2PadA) {
            NSInteger slot = _actionSlotId;
            NSInteger choice = _actionSelection;
            _actionSlotId = 0;
            [self syncVisualStatesAnimated:YES];
            [self setNeedsLayout];
            if (choice == 0) [self saveSlot:slot];
            else [self deleteSlot:slot];
            return;
        }
        return;
    }

    // Horizontal card strip focus glide
    if (hDir != 0) {
        if (_focusIndex < 0) {
            _focusIndex = 0;
            _navDir = hDir;
            _navNextTime = now + 0.32;
            p2_haptics_click(0.32f);
            [self syncVisualStatesAnimated:YES];
            [self scrollFocusedCardIntoView];
        } else if (hDir != _navDir) {
            _navDir = hDir;
            _navNextTime = now + 0.32;
            [self moveFocusBy:hDir];
        } else if (now >= _navNextTime) {
            _navNextTime = now + 0.14;
            [self moveFocusBy:hDir];
        }
    } else {
        _navDir = 0;
    }

    if (pressed & P2PadB) {
        [self dismissAnimated];
        return;
    }

    // X: Quick-Save into next empty slot (or open Overwrite/Delete if all 8 full)
    if (pressed & P2PadX) {
        if (_busySlot == 0) {
            NSInteger emptyId = [self firstEmptySlotId];
            if (emptyId > 0) {
                [self saveSlot:emptyId];
            } else {
                if (_focusIndex < 0) _focusIndex = 0;
                if (_focusIndex < (NSInteger)_displayItems.count && _displayItems[(NSUInteger)_focusIndex].occupied) {
                    [self openActionPillForSlot:_displayItems[(NSUInteger)_focusIndex].slotId];
                }
            }
        }
        return;
    }

    // Y: Open Overwrite / Delete on focused occupied card
    if (pressed & P2PadY) {
        if (_focusIndex < 0) _focusIndex = 0;
        if (_focusIndex < (NSInteger)_displayItems.count && _displayItems[(NSUInteger)_focusIndex].occupied) {
            [self openActionPillForSlot:_displayItems[(NSUInteger)_focusIndex].slotId];
        }
        return;
    }

    // A: immediate save on empty card, or short-press load / 0.42s hold for Overwrite/Delete
    if (pressed & P2PadA) {
        if (_focusIndex < 0) {
            _focusIndex = 0;
            p2_haptics_click(0.32f);
            [self syncVisualStatesAnimated:YES];
            return;
        }
        if (_focusIndex < (NSInteger)_displayItems.count) {
            P2SaveSlotModel *item = _displayItems[(NSUInteger)_focusIndex];
            if (!item.occupied) {
                [self triggerFlashForSlot:item.slotId];
                [self saveSlot:item.slotId];
                _aDownTime = 0.0;
                _aHoldFired = NO;
            } else {
                _aDownTime = now;
                _aHoldFired = NO;
            }
        }
    }

    if (_aDownTime > 0.0 && !_aHoldFired && (b & P2PadA)) {
        if (now - _aDownTime >= 0.42) {
            _aHoldFired = YES;
            _aDownTime = 0.0;
            if (_focusIndex >= 0 && _focusIndex < (NSInteger)_displayItems.count && _displayItems[(NSUInteger)_focusIndex].occupied) {
                [self openActionPillForSlot:_displayItems[(NSUInteger)_focusIndex].slotId];
            }
        }
    }

    if (released & P2PadA) {
        if (_aDownTime > 0.0 && !_aHoldFired) {
            _aDownTime = 0.0;
            if (_focusIndex >= 0 && _focusIndex < (NSInteger)_displayItems.count && _displayItems[(NSUInteger)_focusIndex].occupied) {
                NSInteger slotId = _displayItems[(NSUInteger)_focusIndex].slotId;
                [self triggerFlashForSlot:slotId];
                [self loadSlot:slotId];
            }
        }
        _aDownTime = 0.0;
        _aHoldFired = NO;
    }
}

- (void)moveFocusBy:(int)delta {
    NSInteger count = (NSInteger)_displayItems.count;
    if (count <= 0) return;
    NSInteger cur = _focusIndex >= 0 ? _focusIndex : 0;
    NSInteger next = MAX(0, MIN(count - 1, cur + delta));
    if (next != cur) {
        _focusIndex = next;
        p2_haptics_click(0.32f);
        [self syncVisualStatesAnimated:YES];
        [self scrollFocusedCardIntoView];
    }
}

- (void)openActionPillForSlot:(NSInteger)slotId {
    _actionSelection = 0;
    _actionSlotId = slotId;
    p2_haptics_click(0.55f);
    [self syncVisualStatesAnimated:YES];
    [self setNeedsLayout];
}

@end

// ============================================================================
// 5. Public Presentation API
// ============================================================================

void p2_savestates_present(BOOL openedByGamepad) {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIViewController *overlayVC = p2_scene_overlay_vc();
        UIView *host = p2_scene_overlay_view();
        if (!host) return;
        if (overlayVC && overlayVC.presentedViewController) return;
        if (g_dock_view && g_dock_view.superview) return;

        P2SaveStatesOverlayView *dock = [[P2SaveStatesOverlayView alloc] initWithFrame:host.bounds
                                                                       openedByGamepad:openedByGamepad];
        g_dock_view = dock;
        [host addSubview:dock];
        [host bringSubviewToFront:dock];
        [dock presentAnimated];
    });
}

void p2_savestates_toggle(BOOL openedByGamepad) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (g_dock_view && g_dock_view.superview) {
            [g_dock_view dismissAnimated];
        } else {
            p2_savestates_present(openedByGamepad);
        }
    });
}

void p2_savestates_dismiss(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (g_dock_view) [g_dock_view dismissAnimated];
    });
}

BOOL p2_savestates_is_open(void) {
    return g_dock_view != nil && g_dock_view.superview != nil;
}

void p2_savestates_relayout(void) {
    if (!g_dock_view || !g_dock_view.superview) return;
    UIView *host = p2_scene_overlay_view();
    if (host) {
        if (g_dock_view.superview != host) [host addSubview:g_dock_view];
        g_dock_view.frame = host.bounds;
        [host bringSubviewToFront:g_dock_view];
        [g_dock_view setNeedsLayout];
        [g_dock_view layoutIfNeeded];
    }
}

#endif // TARGET_OS_IPHONE
