// Independent UIKit FPS + renderer HUD pill modeled on DmFPSOverlay.m.
#include <TargetConditionals.h>
#if TARGET_OS_IPHONE
#import "p2_fps_overlay.h"
#import <QuartzCore/QuartzCore.h>
#include <math.h>
#include <stdio.h>

static NSString *const kP2ShowFPSKey = @"P2ShowFPS";

@interface P2FPSOverlay ()
@property (nonatomic, strong) UILabel *readout;
@property (nonatomic, strong) NSTimer *sampleTimer;
@property (nonatomic, copy) P2FPSFrameCounter counter;
@property (nonatomic, copy) P2FPSMetalCheck metalCheck;
@property (nonatomic) uint64_t previousFrames;
@property (nonatomic) CFTimeInterval previousTime;
@end

@implementation P2FPSOverlay

- (instancetype)initWithFrameCounter:(P2FPSFrameCounter)counter
                          metalCheck:(P2FPSMetalCheck)metalCheck
                    initiallyVisible:(BOOL)visible {
    if ((self = [super initWithFrame:CGRectZero])) {
        self.counter = counter;
        self.metalCheck = metalCheck;
        self.backgroundColor = UIColor.clearColor;
        self.isAccessibilityElement = YES;
        self.accessibilityTraits = UIAccessibilityTraitButton;
        self.exclusiveTouch = NO;

        self.readout = [UILabel new];
        self.readout.font = [UIFont monospacedDigitSystemFontOfSize:11.0 weight:UIFontWeightSemibold];
        self.readout.textColor = [UIColor colorWithWhite:0.96 alpha:1.0];
        self.readout.textAlignment = NSTextAlignmentCenter;
        self.readout.backgroundColor = [UIColor colorWithRed:0.06 green:0.08 blue:0.11 alpha:0.58];
        self.readout.layer.cornerRadius = 6.0;
        self.readout.layer.borderWidth = 0.75;
        self.readout.layer.borderColor = [UIColor colorWithRed:0.0 green:0.68 blue:1.0 alpha:0.35].CGColor;
        self.readout.layer.masksToBounds = YES;
        self.readout.adjustsFontSizeToFitWidth = YES;
        self.readout.minimumScaleFactor = 0.65;
        self.readout.userInteractionEnabled = NO;
        self.readout.text = @"-- fps";
        [self addSubview:self.readout];

        NSNumber *saved = [NSUserDefaults.standardUserDefaults objectForKey:kP2ShowFPSKey];
        self.readout.hidden = saved ? !saved.boolValue : !visible;
        [self updateAccessibility];
        [self addTarget:self action:@selector(toggleCounter) forControlEvents:UIControlEventTouchUpInside];

        self.previousFrames = counter ? counter() : 0;
        self.previousTime = CACurrentMediaTime();
        __weak P2FPSOverlay *weakSelf = self;
        self.sampleTimer = [NSTimer timerWithTimeInterval:0.5 repeats:YES block:^(NSTimer *timer) {
            (void)timer;
            [weakSelf sampleFrames];
        }];
        [NSRunLoop.mainRunLoop addTimer:self.sampleTimer forMode:NSRunLoopCommonModes];
    }
    return self;
}

- (void)dealloc {
    [_sampleTimer invalidate];
}

- (BOOL)isCounterVisible {
    return !self.readout.hidden;
}

- (void)setCounterVisible:(BOOL)visible persist:(BOOL)persist {
    self.readout.hidden = !visible;
    if (persist) {
        [NSUserDefaults.standardUserDefaults setBool:visible forKey:kP2ShowFPSKey];
    }
    [self updateAccessibility];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    self.readout.frame = self.bounds;
}

- (void)placeWithFrame:(CGRect)frame {
    self.frame = CGRectIntegral(frame);
}

- (void)placeInBounds:(CGRect)bounds safeArea:(UIEdgeInsets)insets separated:(BOOL)separated {
    CGRect safe = UIEdgeInsetsInsetRect(bounds, insets);
    CGFloat w = 88.0;
    CGFloat h = 22.0;
    if (separated) {
        // Place neatly in top-left of the upper game viewport, clear of controls below.
        self.frame = CGRectMake(floor(CGRectGetMinX(safe) + 8.0),
                                floor(CGRectGetMinY(safe) + 6.0), w, h);
    } else {
        // Place in free top stretch just right of L3 (matching nxnative's non-overlapping slot).
        CGFloat u = MIN(MIN(safe.size.height / 430.0, safe.size.width / 700.0), 1.3);
        u = MAX(u, 0.55);
        CGFloat x = floor(CGRectGetMinX(safe) + 138.0 * u);
        CGFloat y = floor(CGRectGetMinY(safe) + MAX(12.0, 24.0 * u - h * 0.5));
        if (x + w > CGRectGetMidX(safe) - 96.0 * u) {
            x = floor(CGRectGetMinX(safe) + 8.0);
            y = floor(CGRectGetMinY(safe) + 4.0);
        }
        self.frame = CGRectMake(x, y, w, h);
    }
}

- (void)updateAccessibility {
    self.accessibilityLabel = self.isCounterVisible ? @"Hide frame rate" : @"Show frame rate";
    self.accessibilityValue = self.isCounterVisible ? self.readout.text : @"Hidden";
}

- (void)toggleCounter {
    [self setCounterVisible:self.readout.hidden persist:YES];
    fprintf(stderr, "[ios] fps hud: %s\n", self.isCounterVisible ? "visible" : "hidden");
}

- (BOOL)accessibilityActivate {
    [self toggleCounter];
    return YES;
}

- (void)sampleFrames {
    uint64_t count = self.counter ? self.counter() : 0;
    CFTimeInterval now = CACurrentMediaTime();
    CFTimeInterval elapsed = now - self.previousTime;
    BOOL metal = self.metalCheck ? self.metalCheck() : NO;
    const char *tag = metal ? "MTL" : "GL";
    if (elapsed > 0.1 && elapsed < 1.5 && count >= self.previousFrames) {
        double fps = (double)(count - self.previousFrames) / elapsed;
        self.readout.text = [NSString stringWithFormat:@"%.0f fps · %s", fps, tag];
        self.readout.layer.borderColor = metal
            ? [UIColor colorWithRed:0.0 green:0.68 blue:1.0 alpha:0.45].CGColor
            : [UIColor colorWithRed:1.0 green:0.52 blue:0.05 alpha:0.45].CGColor;
    } else {
        self.readout.text = [NSString stringWithFormat:@"-- fps · %s", tag];
    }
    self.previousFrames = count;
    self.previousTime = now;
    [self updateAccessibility];
}

@end
#endif
