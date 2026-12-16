// Independent UIKit FPS + renderer pill overlay modeled on DmFPSOverlay.
#pragma once
#include <TargetConditionals.h>
#if TARGET_OS_IPHONE
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

typedef uint64_t (^P2FPSFrameCounter)(void);
typedef BOOL (^P2FPSMetalCheck)(void);

@interface P2FPSOverlay : UIControl
@property (nonatomic, readonly, getter=isCounterVisible) BOOL counterVisible;
- (instancetype)initWithFrameCounter:(P2FPSFrameCounter)counter
                          metalCheck:(P2FPSMetalCheck)metalCheck
                    initiallyVisible:(BOOL)visible;
- (void)setCounterVisible:(BOOL)visible persist:(BOOL)persist;
- (void)placeWithFrame:(CGRect)frame;
- (void)placeInBounds:(CGRect)bounds safeArea:(UIEdgeInsets)insets separated:(BOOL)separated;
@end

NS_ASSUME_NONNULL_END
#endif
