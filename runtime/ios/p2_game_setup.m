// Native iOS Liquid Glass Portal 2 Setup UI:
// - Passwordless Steam Mobile App / QR sign-in + username/password fallback
// - Automatic download of BOTH Portal 2 game files and Steam Linux build (depot 661)
// - On-device ELF module preparation (p2_elfprep) and Files app folder importer
#include <TargetConditionals.h>
#if TARGET_OS_IPHONE
#import <CoreImage/CoreImage.h>
#import <UIKit/UIKit.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#include <stdatomic.h>
#include <stdio.h>
#include <sys/stat.h>
#import "p2_game_setup.h"
#import "p2_steam_client.h"
#include "p2_elfprep.h"
#include "game_ios.h"
#include "scene_ios.h"

extern UIViewController *p2_scene_overlay_vc(void); // scene_ios.m
extern UIWindow *p2_scene_bootstrap_window(void);  // scene_ios.m
extern void p2_scene_set_setup_orientation_override(BOOL allow_all); // scene_ios.m

@interface P2SetupNavController : UINavigationController
@end

@implementation P2SetupNavController
- (UIInterfaceOrientationMask)supportedInterfaceOrientations {
    return UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad
        ? UIInterfaceOrientationMaskAll
        : UIInterfaceOrientationMaskAllButUpsideDown;
}
- (BOOL)shouldAutorotate { return YES; }
- (BOOL)prefersStatusBarHidden { return YES; }
@end

// ---- Game data inspection & smart folder import helpers ----

static BOOL dir_exists(NSString *path) {
    BOOL isDir = NO;
    return [NSFileManager.defaultManager fileExistsAtPath:path isDirectory:&isDir] && isDir;
}

static BOOL file_exists(NSString *path) {
    BOOL isDir = NO;
    return [NSFileManager.defaultManager fileExistsAtPath:path isDirectory:&isDir] && !isDir;
}

static BOOL is_l4d2_game(NSString *gid) {
    return gid.length && [gid isEqualToString:@"l4d2"];
}

static BOOL has_game_files_for(NSString *gid, NSString *dir) {
    if (is_l4d2_game(gid)) {
        return dir_exists([dir stringByAppendingPathComponent:@"left4dead2"]) &&
               (file_exists([dir stringByAppendingPathComponent:@"left4dead2/pak01_dir.vpk"]) ||
                dir_exists([dir stringByAppendingPathComponent:@"left4dead2/maps"]));
    }
    return dir_exists([dir stringByAppendingPathComponent:@"portal2"]) &&
           (file_exists([dir stringByAppendingPathComponent:@"portal2/pak01_dir.vpk"]) ||
            dir_exists([dir stringByAppendingPathComponent:@"portal2/maps"]));
}

static BOOL has_linux_files_for(NSString *gid, NSString *dir) {
    struct stat est, cst;
    if (is_l4d2_game(gid)) {
        if (!file_exists([dir stringByAppendingPathComponent:@"hl2_linux"]) ||
            !file_exists([dir stringByAppendingPathComponent:@"bin/libtier0.so"])) {
            return NO;
        }
        NSString *ep = [dir stringByAppendingPathComponent:@"bin/engine.so"];
        NSString *cp = [dir stringByAppendingPathComponent:@"left4dead2/bin/client.so"];
        if (stat(ep.fileSystemRepresentation, &est) != 0 || est.st_size != 10440514) return NO;
        if (stat(cp.fileSystemRepresentation, &cst) != 0 || cst.st_size != 15246611) return NO;
        return YES;
    }
    if (!file_exists([dir stringByAppendingPathComponent:@"portal2_linux"]) ||
        !file_exists([dir stringByAppendingPathComponent:@"bin/linux32/libtier0.so"])) {
        return NO;
    }
    NSString *ep = [dir stringByAppendingPathComponent:@"bin/linux32/engine.so"];
    NSString *cp = [dir stringByAppendingPathComponent:@"portal2/bin/linux32/client.so"];
    if (stat(ep.fileSystemRepresentation, &est) != 0 || est.st_size != 10355224) return NO;
    if (stat(cp.fileSystemRepresentation, &cst) != 0 || cst.st_size != 26277100) return NO;
    return YES;
}

static NSString *depot_cmd_for(NSString *gid) {
    return is_l4d2_game(gid)
        ? @"download_depot 550 554 6727840828467256899"
        : @"download_depot 620 661 8940703274703023246";
}

static NSString *linux_depot_label_for(NSString *gid) {
    return is_l4d2_game(gid) ? @"depot 554" : @"depot 661";
}

static void exclude_dir_from_backup(NSString *path) {
    if (!dir_exists(path)) return;
    NSURL *u = [NSURL fileURLWithPath:path isDirectory:YES];
    [u setResourceValue:@YES forKey:NSURLIsExcludedFromBackupKey error:nil];
}

static BOOL copy_tree_with_progress(NSString *src,
                                    NSString *dst,
                                    _Atomic int *cancelled,
                                    void (^progress)(NSString *file, uint64_t bytes)) {
    NSFileManager *fm = NSFileManager.defaultManager;
    [fm createDirectoryAtPath:dst withIntermediateDirectories:YES attributes:nil error:nil];
    NSDirectoryEnumerator<NSString *> *en = [fm enumeratorAtPath:src];
    NSString *rel = nil;
    uint64_t totalBytes = 0;
    CFAbsoluteTime lastEmit = 0;
    while ((rel = [en nextObject]) != nil) {
        if (cancelled && atomic_load(cancelled)) return NO;
        NSString *sp = [src stringByAppendingPathComponent:rel];
        NSString *dp = [dst stringByAppendingPathComponent:rel];
        BOOL isDir = NO;
        if (![fm fileExistsAtPath:sp isDirectory:&isDir]) continue;
        if (isDir) {
            [fm createDirectoryAtPath:dp withIntermediateDirectories:YES attributes:nil error:nil];
            continue;
        }
        [fm createDirectoryAtPath:dp.stringByDeletingLastPathComponent
      withIntermediateDirectories:YES
                       attributes:nil
                            error:nil];
        [fm removeItemAtPath:dp error:nil];
        NSError *copyErr = nil;
        if (![fm copyItemAtPath:sp toPath:dp error:&copyErr]) return NO;
        NSDictionary *attrs = [fm attributesOfItemAtPath:dp error:nil];
        totalBytes += [attrs[NSFileSize] unsignedLongLongValue];
        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        if (progress && now - lastEmit > 0.15) {
            lastEmit = now;
            progress(rel.lastPathComponent, totalBytes);
        }
    }
    if (progress) progress(@"Done", totalBytes);
    return YES;
}

static NSString *fmt_bytes(uint64_t b) {
    if (b >= 1024ULL * 1024ULL * 1024ULL) {
        return [NSString stringWithFormat:@"%.2f GB", (double)b / (1024.0 * 1024.0 * 1024.0)];
    }
    if (b >= 1024ULL * 1024ULL) {
        return [NSString stringWithFormat:@"%.1f MB", (double)b / (1024.0 * 1024.0)];
    }
    if (b >= 1024ULL) {
        return [NSString stringWithFormat:@"%.0f KB", (double)b / 1024.0];
    }
    return [NSString stringWithFormat:@"%llu B", (unsigned long long)b];
}

static UIImage *make_qr_image(NSString *text, CGFloat sizePx) {
    if (!text.length) return nil;
    NSData *data = [text dataUsingEncoding:NSUTF8StringEncoding];
    CIFilter *filter = [CIFilter filterWithName:@"CIQRCodeGenerator"];
    [filter setValue:data forKey:@"inputMessage"];
    [filter setValue:@"M" forKey:@"inputCorrectionLevel"];
    CIImage *ci = filter.outputImage;
    if (!ci) return nil;
    CGFloat scale = sizePx / MAX(1.0, ci.extent.size.width);
    CIImage *scaled = [ci imageByApplyingTransform:CGAffineTransformMakeScale(scale, scale)];
    CIContext *ctx = [CIContext contextWithOptions:nil];
    CGImageRef cg = [ctx createCGImage:scaled fromRect:scaled.extent];
    if (!cg) return nil;
    UIImage *img = [UIImage imageWithCGImage:cg];
    CGImageRelease(cg);
    return img;
}

// ---- Native Liquid Glass Helpers ----

static UIVisualEffectView *make_glass_card(CGFloat cornerRadius) {
    UIVisualEffect *effect = nil;
#if __has_include(<UIKit/UIGlassEffect.h>)
    if (@available(iOS 26.0, *)) {
        UIGlassEffect *g = [UIGlassEffect effectWithStyle:UIGlassEffectStyleRegular];
        g.tintColor = [UIColor colorWithWhite:1.0 alpha:0.04];
        effect = g;
    }
#endif
    if (!effect) {
        effect = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemChromeMaterialDark];
    }
    UIVisualEffectView *vev = [[UIVisualEffectView alloc] initWithEffect:effect];
    vev.translatesAutoresizingMaskIntoConstraints = NO;
    vev.layer.cornerRadius = cornerRadius;
    vev.layer.cornerCurve = kCACornerCurveContinuous;
    vev.clipsToBounds = YES;
    return vev;
}

static UIButton *make_glass_button(NSString *title,
                                   NSString *_Nullable symbol,
                                   BOOL prominent,
                                   UIColor *_Nullable tint,
                                   id target,
                                   SEL action) {
    UIButtonConfiguration *cfg = nil;
#if __has_include(<UIKit/UIGlassEffect.h>)
    if (@available(iOS 26.0, *)) {
        cfg = prominent ? [UIButtonConfiguration prominentGlassButtonConfiguration]
                        : [UIButtonConfiguration glassButtonConfiguration];
    }
#endif
    if (!cfg) {
        cfg = prominent ? [UIButtonConfiguration filledButtonConfiguration]
                        : [UIButtonConfiguration tintedButtonConfiguration];
        cfg.cornerStyle = UIButtonConfigurationCornerStyleCapsule;
    }
    cfg.title = title;
    if (tint) cfg.baseBackgroundColor = tint;
    cfg.baseForegroundColor = UIColor.whiteColor;
    cfg.contentInsets = NSDirectionalEdgeInsetsMake(12, 18, 12, 18);
    cfg.titleLineBreakMode = NSLineBreakByTruncatingTail;
    cfg.titleTextAttributesTransformer = ^NSDictionary<NSAttributedStringKey, id> *(NSDictionary<NSAttributedStringKey, id> *inAttr) {
        NSMutableDictionary *d = [inAttr mutableCopy];
        d[NSFontAttributeName] = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
        return d;
    };
    if (symbol.length) {
        UIImageSymbolConfiguration *sc = [UIImageSymbolConfiguration configurationWithPointSize:14 weight:UIImageSymbolWeightSemibold];
        cfg.image = [UIImage systemImageNamed:symbol withConfiguration:sc];
        cfg.imagePadding = 8;
    }
    UIButton *b = [UIButton buttonWithConfiguration:cfg primaryAction:nil];
    b.translatesAutoresizingMaskIntoConstraints = NO;
    [b addTarget:target action:action forControlEvents:UIControlEventTouchUpInside];
    [b.heightAnchor constraintGreaterThanOrEqualToConstant:46].active = YES;
    return b;
}

// Soft atmospheric dark canvas so iOS 26/27 Liquid Glass has subtle depth to refract
@interface P2GlassCanvasView : UIView
@property (nonatomic, strong) CAGradientLayer *baseGrad;
@property (nonatomic, strong) CAGradientLayer *blueMist;
@property (nonatomic, strong) CAGradientLayer *orangeMist;
@end

@implementation P2GlassCanvasView
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        _baseGrad = [CAGradientLayer layer];
        _baseGrad.colors = @[
            (__bridge id)[UIColor colorWithRed:0.06 green:0.08 blue:0.12 alpha:1.0].CGColor,
            (__bridge id)[UIColor colorWithRed:0.04 green:0.05 blue:0.08 alpha:1.0].CGColor,
        ];
        _baseGrad.startPoint = CGPointMake(0.2, 0.0);
        _baseGrad.endPoint = CGPointMake(0.8, 1.0);
        [self.layer addSublayer:_baseGrad];

        _blueMist = [CAGradientLayer layer];
        _blueMist.type = kCAGradientLayerRadial;
        _blueMist.colors = @[
            (__bridge id)[UIColor colorWithRed:0.08 green:0.46 blue:0.88 alpha:0.22].CGColor,
            (__bridge id)[UIColor colorWithRed:0.08 green:0.46 blue:0.88 alpha:0.0].CGColor,
        ];
        _blueMist.startPoint = CGPointMake(0.18, 0.20);
        _blueMist.endPoint = CGPointMake(0.75, 0.85);
        [self.layer addSublayer:_blueMist];

        _orangeMist = [CAGradientLayer layer];
        _orangeMist.type = kCAGradientLayerRadial;
        _orangeMist.colors = @[
            (__bridge id)[UIColor colorWithRed:0.85 green:0.42 blue:0.12 alpha:0.12].CGColor,
            (__bridge id)[UIColor colorWithRed:0.85 green:0.42 blue:0.12 alpha:0.0].CGColor,
        ];
        _orangeMist.startPoint = CGPointMake(0.85, 0.82);
        _orangeMist.endPoint = CGPointMake(0.25, 0.25);
        [self.layer addSublayer:_orangeMist];
    }
    return self;
}
- (void)layoutSubviews {
    [super layoutSubviews];
    self.baseGrad.frame = self.bounds;
    self.blueMist.frame = self.bounds;
    self.orangeMist.frame = self.bounds;
}
@end

@interface P2StatusLine : UIView
@property (nonatomic, strong) UIImageView *iconView;
@property (nonatomic, strong) UIActivityIndicatorView *spinner;
@property (nonatomic, strong) UILabel *titleLbl;
@property (nonatomic, strong) UILabel *stateLbl;
@property (nonatomic, strong) UIProgressView *bar;
- (void)setReady:(BOOL)ready stateText:(NSString *)text;
- (void)setActiveWithText:(NSString *)text progress:(float)progress;
@end

@implementation P2StatusLine
- (instancetype)initWithTitle:(NSString *)title {
    self = [super initWithFrame:CGRectZero];
    if (self) {
        self.translatesAutoresizingMaskIntoConstraints = NO;

        UIView *badgeSlot = [UIView new];
        badgeSlot.translatesAutoresizingMaskIntoConstraints = NO;
        _iconView = [UIImageView new];
        _iconView.translatesAutoresizingMaskIntoConstraints = NO;
        _iconView.contentMode = UIViewContentModeScaleAspectFit;

        _spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
        _spinner.translatesAutoresizingMaskIntoConstraints = NO;
        _spinner.color = UIColor.systemBlueColor;
        _spinner.transform = CGAffineTransformMakeScale(0.75, 0.75);
        _spinner.hidesWhenStopped = YES;

        [badgeSlot addSubview:_iconView];
        [badgeSlot addSubview:_spinner];

        _titleLbl = [UILabel new];
        _titleLbl.text = title;
        _titleLbl.font = [UIFont systemFontOfSize:14 weight:UIFontWeightMedium];
        _titleLbl.textColor = [UIColor colorWithWhite:0.92 alpha:1.0];

        _stateLbl = [UILabel new];
        _stateLbl.font = [UIFont monospacedDigitSystemFontOfSize:13 weight:UIFontWeightRegular];
        _stateLbl.textAlignment = NSTextAlignmentRight;
        _stateLbl.lineBreakMode = NSLineBreakByTruncatingTail;
        [_stateLbl setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
        [_stateLbl setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];

        UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[badgeSlot, _titleLbl, _stateLbl]];
        row.axis = UILayoutConstraintAxisHorizontal;
        row.alignment = UIStackViewAlignmentCenter;
        row.spacing = 8;

        _bar = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleDefault];
        _bar.progressTintColor = UIColor.systemBlueColor;
        _bar.trackTintColor = [UIColor colorWithWhite:1.0 alpha:0.12];
        _bar.hidden = YES;

        UIStackView *outer = [[UIStackView alloc] initWithArrangedSubviews:@[row, _bar]];
        outer.translatesAutoresizingMaskIntoConstraints = NO;
        outer.axis = UILayoutConstraintAxisVertical;
        outer.spacing = 6;
        [self addSubview:outer];
        [NSLayoutConstraint activateConstraints:@[
            [badgeSlot.widthAnchor constraintEqualToConstant:18],
            [badgeSlot.heightAnchor constraintEqualToConstant:18],
            [_iconView.centerXAnchor constraintEqualToAnchor:badgeSlot.centerXAnchor],
            [_iconView.centerYAnchor constraintEqualToAnchor:badgeSlot.centerYAnchor],
            [_iconView.widthAnchor constraintEqualToConstant:16],
            [_iconView.heightAnchor constraintEqualToConstant:16],
            [_spinner.centerXAnchor constraintEqualToAnchor:badgeSlot.centerXAnchor],
            [_spinner.centerYAnchor constraintEqualToAnchor:badgeSlot.centerYAnchor],
            [outer.topAnchor constraintEqualToAnchor:self.topAnchor constant:3],
            [outer.bottomAnchor constraintEqualToAnchor:self.bottomAnchor constant:-3],
            [outer.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
            [outer.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
        ]];
        [self setReady:NO stateText:@"Not installed"];
    }
    return self;
}
- (void)setReady:(BOOL)ready stateText:(NSString *)text {
    [self.spinner stopAnimating];
    self.iconView.hidden = NO;
    self.bar.hidden = YES;
    self.stateLbl.text = text;
    if (ready) {
        self.iconView.image = [UIImage systemImageNamed:@"checkmark.circle.fill"];
        self.iconView.tintColor = UIColor.systemGreenColor;
        self.stateLbl.textColor = UIColor.systemGreenColor;
    } else {
        self.iconView.image = [UIImage systemImageNamed:@"circle"];
        self.iconView.tintColor = [UIColor colorWithWhite:1.0 alpha:0.35];
        self.stateLbl.textColor = [UIColor colorWithWhite:1.0 alpha:0.50];
    }
}
- (void)setActiveWithText:(NSString *)text progress:(float)progress {
    self.iconView.hidden = YES;
    [self.spinner startAnimating];
    self.stateLbl.text = text;
    self.stateLbl.textColor = UIColor.systemBlueColor;
    if (progress >= 0.0f) {
        self.bar.hidden = NO;
        self.bar.progress = fminf(fmaxf(progress, 0.0f), 1.0f);
    } else {
        self.bar.hidden = YES;
    }
}
@end

// ---- Main Liquid Glass Setup View Controller ----

@interface P2GameSetupViewController : UIViewController <UIDocumentPickerDelegate, UITextFieldDelegate> {
    _Atomic int _importCancelled;
}
@property (nonatomic, copy) NSString *appName;
@property (nonatomic, copy) NSString *gameID;
@property (nonatomic, copy) NSString *documentsDir;
@property (nonatomic, assign) BOOL blockingLaunchMode;
@property (nonatomic, copy, nullable) void (^onReadyToLaunch)(void);

@property (nonatomic, strong) P2SteamClient *steamClient;
@property (nonatomic, copy, nullable) NSString *qrChallengeURL;
@property (nonatomic, assign) BOOL busy;
@property (nonatomic, assign) BOOL usePasswordAuth;
@property (nonatomic, assign) BOOL qrActive;
@property (nonatomic, assign) BOOL pollingAuth;

@property (nonatomic, strong) UIScrollView *scrollView;
@property (nonatomic, strong) UIStackView *outerStack;
@property (nonatomic, strong) UIStackView *leftCol;
@property (nonatomic, strong) UIStackView *headerCol;
@property (nonatomic, strong) UIView *leftDivider;
@property (nonatomic, strong) UIStackView *statusCol;
@property (nonatomic, strong) UIStackView *rightCol;
@property (nonatomic, assign) NSInteger appliedLayoutMode; // 0=unset, 1=portrait, 2=landscape
@property (nonatomic, strong) NSLayoutConstraint *outerTopC;
@property (nonatomic, strong) NSLayoutConstraint *outerBottomC;
@property (nonatomic, strong) NSLayoutConstraint *outerLeadingC;
@property (nonatomic, strong) NSLayoutConstraint *outerTrailingC;
@property (nonatomic, strong) NSLayoutConstraint *outerPrefWidthC;

// Left summary & Play CTA
@property (nonatomic, strong) P2StatusLine *gameRow;
@property (nonatomic, strong) P2StatusLine *linuxRow;
@property (nonatomic, strong) UIButton *launchBtn;

// Auth card vs collapsed "Logged in as:" glass bar
@property (nonatomic, strong) UIVisualEffectView *authCard;
@property (nonatomic, strong) UIVisualEffectView *signedInCard;
@property (nonatomic, strong) UILabel *signedInLbl;
@property (nonatomic, strong) UILabel *bgDownloadNoteLbl;
@property (nonatomic, strong) UIButton *signedInActionBtn;
@property (nonatomic, strong) UIButton *retryDownloadBtn;
@property (nonatomic, assign) BOOL downloadingFromSteam;

// Segmented switcher (Steam | Files)
@property (nonatomic, strong) UISegmentedControl *sourceSeg;
@property (nonatomic, strong) UIView *steamPane;
@property (nonatomic, strong) UIView *importPane;

// QR / Steam App sign-in pane
@property (nonatomic, strong) UIView *qrSection;
@property (nonatomic, strong) UIView *qrFrameView;
@property (nonatomic, strong) UIImageView *qrImageView;
@property (nonatomic, strong) UIActivityIndicatorView *qrSpinner;
@property (nonatomic, strong) UIButton *switchToPasswordBtn;

// Password sign-in pane
@property (nonatomic, strong) UIView *passwordSection;
@property (nonatomic, strong) UITextField *userField;
@property (nonatomic, strong) UITextField *passField;
@property (nonatomic, strong) UIButton *pwEyeBtn;
@property (nonatomic, strong) UIButton *steamBtn;
@property (nonatomic, strong) UIButton *switchToQRBtn;

// Steam Guard inline box
@property (nonatomic, strong) UIView *guardBox;
@property (nonatomic, strong) UIActivityIndicatorView *guardSpinner;
@property (nonatomic, strong) UILabel *guardHintLbl;
@property (nonatomic, strong) UITextField *guardCodeField;
@property (nonatomic, strong) UIButton *guardVerifyBtn;

// Download / import progress glass card
@property (nonatomic, strong) UIVisualEffectView *progressCard;
@property (nonatomic, strong) UILabel *progressStageLbl;
@property (nonatomic, strong) UILabel *progressPctLbl;
@property (nonatomic, strong) UILabel *progressDetailLbl;
@property (nonatomic, strong) UIProgressView *progressBar;
@property (nonatomic, strong) UIButton *cancelBtn;

// Status / error message
@property (nonatomic, strong) UILabel *messageLbl;
@property (nonatomic, weak, nullable) UITextField *activeField;

// Files Importer controls
@property (nonatomic, strong) UIButton *importBtn;
@property (nonatomic, strong) UIButton *cmdCopyBtn;
@property (nonatomic, strong) UIButton *refreshBtn;
@end

@implementation P2GameSetupViewController

- (UITextField *)makeGlassFieldWithPlaceholder:(NSString *)ph secure:(BOOL)secure {
    UITextField *tf = [UITextField new];
    tf.translatesAutoresizingMaskIntoConstraints = NO;
    tf.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.08];
    tf.textColor = UIColor.whiteColor;
    tf.tintColor = UIColor.systemBlueColor;
    tf.font = [UIFont systemFontOfSize:15 weight:UIFontWeightRegular];
    tf.attributedPlaceholder = [[NSAttributedString alloc]
        initWithString:ph
            attributes:@{NSForegroundColorAttributeName: [UIColor colorWithWhite:1.0 alpha:0.38]}];
    tf.autocorrectionType = UITextAutocorrectionTypeNo;
    tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
    tf.spellCheckingType = UITextSpellCheckingTypeNo;
    tf.secureTextEntry = secure;
    tf.layer.cornerRadius = 12;
    tf.layer.cornerCurve = kCACornerCurveContinuous;
    tf.layer.borderWidth = 1.0;
    tf.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.10].CGColor;
    tf.leftView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 14, 1)];
    tf.leftViewMode = UITextFieldViewModeAlways;
    tf.delegate = self;
    [tf.heightAnchor constraintEqualToConstant:44].active = YES;
    return tf;
}

- (void)loadView {
    self.view = [[P2GlassCanvasView alloc] initWithFrame:UIScreen.mainScreen.bounds];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    self.steamClient = [P2SteamClient new];

    UINavigationBarAppearance *navApp = [UINavigationBarAppearance new];
    [navApp configureWithTransparentBackground];
    self.navigationController.navigationBar.standardAppearance = navApp;
    self.navigationController.navigationBar.scrollEdgeAppearance = navApp;

    if (!self.blockingLaunchMode) {
        self.navigationItem.rightBarButtonItem =
            [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone
                                                          target:self
                                                          action:@selector(closeTapped)];
    }

    UITapGestureRecognizer *dismissKB = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(endEditingTap)];
    dismissKB.cancelsTouchesInView = NO;
    [self.view addGestureRecognizer:dismissKB];

    self.scrollView = [UIScrollView new];
    self.scrollView.translatesAutoresizingMaskIntoConstraints = NO;
    self.scrollView.alwaysBounceVertical = YES;
    self.scrollView.keyboardDismissMode = UIScrollViewKeyboardDismissModeInteractive;
    self.scrollView.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    [self.view addSubview:self.scrollView];

    UIView *contentWrap = [UIView new];
    contentWrap.translatesAutoresizingMaskIntoConstraints = NO;
    [self.scrollView addSubview:contentWrap];

    self.outerStack = [UIStackView new];
    self.outerStack.translatesAutoresizingMaskIntoConstraints = NO;
    self.outerStack.axis = UILayoutConstraintAxisVertical;
    self.outerStack.spacing = 28;
    [contentWrap addSubview:self.outerStack];

    self.leftCol = [UIStackView new];
    self.leftCol.axis = UILayoutConstraintAxisVertical;
    self.leftCol.spacing = 16;

    self.headerCol = [UIStackView new];
    self.headerCol.axis = UILayoutConstraintAxisVertical;
    self.headerCol.spacing = 8;

    self.statusCol = [UIStackView new];
    self.statusCol.axis = UILayoutConstraintAxisVertical;
    self.statusCol.spacing = 12;

    self.rightCol = [UIStackView new];
    self.rightCol.axis = UILayoutConstraintAxisVertical;
    self.rightCol.spacing = 12;

    self.outerTopC = [self.outerStack.topAnchor constraintGreaterThanOrEqualToAnchor:contentWrap.topAnchor constant:24];
    self.outerBottomC = [self.outerStack.bottomAnchor constraintLessThanOrEqualToAnchor:contentWrap.bottomAnchor constant:-24];
    self.outerLeadingC = [self.outerStack.leadingAnchor constraintGreaterThanOrEqualToAnchor:contentWrap.leadingAnchor constant:36];
    self.outerTrailingC = [self.outerStack.trailingAnchor constraintLessThanOrEqualToAnchor:contentWrap.trailingAnchor constant:-36];
    self.outerPrefWidthC = [self.outerStack.widthAnchor constraintEqualToAnchor:contentWrap.widthAnchor constant:-72];
    self.outerPrefWidthC.priority = UILayoutPriorityDefaultHigh;

    NSLayoutConstraint *wrapIdealH = [contentWrap.heightAnchor constraintEqualToAnchor:self.scrollView.frameLayoutGuide.heightAnchor];
    wrapIdealH.priority = UILayoutPriorityDefaultLow;
    NSLayoutConstraint *outerCenterY = [self.outerStack.centerYAnchor constraintEqualToAnchor:contentWrap.centerYAnchor];
    outerCenterY.priority = UILayoutPriorityDefaultHigh;

    [NSLayoutConstraint activateConstraints:@[
        [self.scrollView.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [self.scrollView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.scrollView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [self.scrollView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],

        [contentWrap.topAnchor constraintEqualToAnchor:self.scrollView.contentLayoutGuide.topAnchor],
        [contentWrap.leadingAnchor constraintEqualToAnchor:self.scrollView.contentLayoutGuide.leadingAnchor],
        [contentWrap.trailingAnchor constraintEqualToAnchor:self.scrollView.contentLayoutGuide.trailingAnchor],
        [contentWrap.bottomAnchor constraintEqualToAnchor:self.scrollView.contentLayoutGuide.bottomAnchor],
        [contentWrap.widthAnchor constraintEqualToAnchor:self.scrollView.frameLayoutGuide.widthAnchor],
        [contentWrap.heightAnchor constraintGreaterThanOrEqualToAnchor:self.scrollView.frameLayoutGuide.heightAnchor],
        wrapIdealH,

        [self.outerStack.centerXAnchor constraintEqualToAnchor:contentWrap.centerXAnchor],
        outerCenterY,
        self.outerTopC,
        self.outerBottomC,
        [self.outerStack.widthAnchor constraintLessThanOrEqualToConstant:760],
        self.outerLeadingC,
        self.outerTrailingC,
        self.outerPrefWidthC,
    ]];

    self.usePasswordAuth = YES;
    [self buildLeftColumn];
    [self buildRightColumn];
    [self updateResponsiveLayout:self.view.bounds.size];
    [self refreshStatusAndAutoPrep:YES];
    if (!self.busy && [self.steamClient hasPendingBackgroundDownloadInDocuments:self.documentsDir]) {
        [self resumePendingSteamDownload];
    }

    [NSNotificationCenter.defaultCenter addObserver:self
                                           selector:@selector(appDidBecomeActive)
                                               name:UIApplicationDidBecomeActiveNotification
                                             object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self
                                           selector:@selector(keyboardWillChangeFrame:)
                                               name:UIKeyboardWillChangeFrameNotification
                                             object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self
                                           selector:@selector(keyboardWillHide:)
                                               name:UIKeyboardWillHideNotification
                                             object:nil];
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (void)scrollActiveFieldIntoView:(BOOL)animated {
    UITextField *tf = self.activeField;
    if (!tf) return;
    CGRect rect = [tf convertRect:tf.bounds toView:self.scrollView];
    // Include extra headroom below the field so the Sign in / Verify button stays visible above the keyboard
    rect.size.height += 84.0;
    [self.scrollView scrollRectToVisible:rect animated:animated];
}

- (void)keyboardWillChangeFrame:(NSNotification *)note {
    NSDictionary *info = note.userInfo;
    CGRect endScreen = [info[UIKeyboardFrameEndUserInfoKey] CGRectValue];
    CGRect endInView = [self.view convertRect:endScreen fromView:nil];
    CGRect overlap = CGRectIntersection(self.scrollView.frame, endInView);
    CGFloat kbH = CGRectIsNull(overlap) ? 0.0 : overlap.size.height;
    double dur = [info[UIKeyboardAnimationDurationUserInfoKey] doubleValue];
    UIEdgeInsets insets = UIEdgeInsetsMake(0, 0, kbH + (kbH > 0 ? 16.0 : 0.0), 0);
    [UIView animateWithDuration:dur > 0 ? dur : 0.25 animations:^{
        self.scrollView.contentInset = insets;
        self.scrollView.verticalScrollIndicatorInsets = insets;
        if (kbH > 0) [self scrollActiveFieldIntoView:NO];
    }];
}

- (void)keyboardWillHide:(NSNotification *)note {
    double dur = [note.userInfo[UIKeyboardAnimationDurationUserInfoKey] doubleValue];
    [UIView animateWithDuration:dur > 0 ? dur : 0.25 animations:^{
        self.scrollView.contentInset = UIEdgeInsetsZero;
        self.scrollView.verticalScrollIndicatorInsets = UIEdgeInsetsZero;
    }];
}

- (void)appDidBecomeActive {
    // Returning from the Steam Mobile App: wake PollAuthSessionStatus immediately!
    [self.steamClient wakeAuthPoll];
    if (!self.downloadingFromSteam && !self.busy) {
        [self refreshStatusAndAutoPrep:NO];
        if ([self.steamClient hasPendingBackgroundDownloadInDocuments:self.documentsDir]) {
            [self resumePendingSteamDownload];
            return;
        }
    }
    if (!self.usePasswordAuth && !self.qrActive && !self.busy && self.sourceSeg.selectedSegmentIndex == 0 && !self.steamClient.isAuthenticated) {
        [self startQRAuthSession];
    }
}

- (UIInterfaceOrientationMask)supportedInterfaceOrientations {
    return UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad
        ? UIInterfaceOrientationMaskAll
        : UIInterfaceOrientationMaskAllButUpsideDown;
}

- (BOOL)shouldAutorotate {
    return YES;
}

- (BOOL)prefersStatusBarHidden {
    return YES;
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    p2_scene_set_setup_orientation_override(YES);
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    if (self.isBeingDismissed || self.navigationController.isBeingDismissed) {
        [self.steamClient detachUI];
    }
}

- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    if (self.isBeingDismissed || self.navigationController.isBeingDismissed) {
        p2_scene_set_setup_orientation_override(NO);
    }
}

- (void)viewSafeAreaInsetsDidChange {
    [super viewSafeAreaInsetsDidChange];
    [self updateResponsiveLayout:self.view.bounds.size];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    [self updateResponsiveLayout:self.view.bounds.size];
}

- (void)updateResponsiveLayout:(CGSize)size {
    BOOL wide = size.width >= 640.0;
    NSInteger mode = wide ? 2 : 1;
    if (self.appliedLayoutMode != mode) {
        self.appliedLayoutMode = mode;
        for (UIView *v in [self.outerStack.arrangedSubviews copy]) {
            [self.outerStack removeArrangedSubview:v];
            [v removeFromSuperview];
        }
        for (UIView *v in [self.leftCol.arrangedSubviews copy]) {
            [self.leftCol removeArrangedSubview:v];
            [v removeFromSuperview];
        }
        if (wide) {
            self.leftDivider.hidden = NO;
            [self.leftCol addArrangedSubview:self.headerCol];
            [self.leftCol addArrangedSubview:self.leftDivider];
            [self.leftCol addArrangedSubview:self.statusCol];
            [self.outerStack addArrangedSubview:self.leftCol];
            [self.outerStack addArrangedSubview:self.rightCol];
            self.outerStack.axis = UILayoutConstraintAxisHorizontal;
            self.outerStack.alignment = UIStackViewAlignmentCenter;
            self.outerStack.distribution = UIStackViewDistributionFillEqually;
            self.outerStack.spacing = 32.0;
        } else {
            self.leftDivider.hidden = YES;
            // Portrait: clean Portal 2 header up top (clearing corner camera dot),
            // Steam / Files Liquid Glass card right above, and Portal 2 + Linux
            // runtime status + Play button anchored at the bottom.
            [self.outerStack addArrangedSubview:self.headerCol];
            [self.outerStack addArrangedSubview:self.rightCol];
            [self.outerStack addArrangedSubview:self.statusCol];
            self.outerStack.axis = UILayoutConstraintAxisVertical;
            self.outerStack.alignment = UIStackViewAlignmentFill;
            self.outerStack.distribution = UIStackViewDistributionFill;
            self.outerStack.spacing = 18.0;
        }
    }

    // Keep horizontal margins symmetric so asymmetric hardware safe areas
    // (such as a corner camera cutout or landscape Dynamic Island) never shove
    // the layout toward one side of the display.
    UIEdgeInsets safe = self.view.safeAreaInsets;
    CGFloat maxSideSafe = MAX(safe.left, safe.right);
    CGFloat hMargin;
    if (!wide) {
        hMargin = MAX(22.0, MIN(maxSideSafe, 32.0));
    } else if (size.height >= 435.0) {
        // Tall landscape displays (e.g. unfolded Duo, iPad): any camera dot sits
        // in the top corner above the vertically-centered columns, so use clean
        // balanced margins rather than the full hardware corner inset.
        hMargin = 36.0;
    } else {
        // Standard landscape iPhones where the Dynamic Island sits mid-edge.
        hMargin = MAX(32.0, MIN(maxSideSafe, 56.0));
    }

    CGFloat topMargin = MAX(20.0, wide ? safe.top : (safe.top + 8.0));
    CGFloat bottomMargin = MAX(20.0, safe.bottom + 4.0);

    self.outerLeadingC.constant = hMargin;
    self.outerTrailingC.constant = -hMargin;
    self.outerPrefWidthC.constant = -(hMargin * 2.0);
    self.outerTopC.constant = topMargin;
    self.outerBottomC.constant = -bottomMargin;
}

// ---- Left Column: Clean Title, Honest Subtitle, Status, Liquid Glass Play ----

- (void)buildLeftColumn {
    NSString *displayTitle = self.appName.length ? self.appName : @"Portal 2";
    UILabel *titleLbl = [UILabel new];
    titleLbl.text = displayTitle;
    titleLbl.font = [UIFont systemFontOfSize:32 weight:UIFontWeightBold];
    titleLbl.textColor = UIColor.whiteColor;
    [self.headerCol addArrangedSubview:titleLbl];

    UILabel *lead = [UILabel new];
    lead.text = [NSString stringWithFormat:@"Sign in with Steam to download %@ and its Linux build, or import files from your device.", displayTitle];
    lead.font = [UIFont systemFontOfSize:14 weight:UIFontWeightRegular];
    lead.textColor = [UIColor colorWithWhite:1.0 alpha:0.68];
    lead.numberOfLines = 0;
    [self.headerCol addArrangedSubview:lead];

    self.leftDivider = [UIView new];
    self.leftDivider.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.10];
    [self.leftDivider.heightAnchor constraintEqualToConstant:1].active = YES;

    self.gameRow = [[P2StatusLine alloc] initWithTitle:displayTitle];
    self.linuxRow = [[P2StatusLine alloc] initWithTitle:@"Linux runtime"];
    UIStackView *checks = [[UIStackView alloc] initWithArrangedSubviews:@[self.gameRow, self.linuxRow]];
    checks.axis = UILayoutConstraintAxisVertical;
    checks.spacing = 6;
    [self.statusCol addArrangedSubview:checks];

    self.launchBtn = make_glass_button(@"Play", @"play.fill", YES, UIColor.systemGreenColor, self, @selector(launchTapped));
    [self.statusCol addArrangedSubview:self.launchBtn];
}

// ---- Right Column: Native Liquid Glass Card (Steam QR / Password | Files) ----

- (void)buildRightColumn {
    // --- Collapsed "Logged in as:" Liquid Glass card (shown once authenticated) ---
    self.signedInCard = make_glass_card(20);
    self.signedInCard.hidden = YES;
    UIStackView *siOuter = [UIStackView new];
    siOuter.translatesAutoresizingMaskIntoConstraints = NO;
    siOuter.axis = UILayoutConstraintAxisVertical;
    siOuter.spacing = 12;
    [self.signedInCard.contentView addSubview:siOuter];
    [NSLayoutConstraint activateConstraints:@[
        [siOuter.topAnchor constraintEqualToAnchor:self.signedInCard.contentView.topAnchor constant:14],
        [siOuter.leadingAnchor constraintEqualToAnchor:self.signedInCard.contentView.leadingAnchor constant:16],
        [siOuter.trailingAnchor constraintEqualToAnchor:self.signedInCard.contentView.trailingAnchor constant:-16],
        [siOuter.bottomAnchor constraintEqualToAnchor:self.signedInCard.contentView.bottomAnchor constant:-14],
    ]];

    UIImageView *siIcon = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"checkmark.circle.fill"]];
    siIcon.tintColor = UIColor.systemGreenColor;
    siIcon.contentMode = UIViewContentModeScaleAspectFit;
    siIcon.translatesAutoresizingMaskIntoConstraints = NO;
    [siIcon.widthAnchor constraintEqualToConstant:18].active = YES;
    [siIcon.heightAnchor constraintEqualToConstant:18].active = YES;

    self.signedInLbl = [UILabel new];
    self.signedInLbl.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
    self.signedInLbl.textColor = UIColor.whiteColor;
    self.signedInLbl.lineBreakMode = NSLineBreakByTruncatingTail;

    self.signedInActionBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    self.signedInActionBtn.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    [self.signedInActionBtn setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [self.signedInActionBtn addTarget:self action:@selector(signedInActionTapped) forControlEvents:UIControlEventTouchUpInside];

    UIStackView *siRow = [[UIStackView alloc] initWithArrangedSubviews:@[siIcon, self.signedInLbl, self.signedInActionBtn]];
    siRow.axis = UILayoutConstraintAxisHorizontal;
    siRow.alignment = UIStackViewAlignmentCenter;
    siRow.spacing = 10;
    [siOuter addArrangedSubview:siRow];

    self.bgDownloadNoteLbl = [UILabel new];
    self.bgDownloadNoteLbl.text = @"Downloads continue in the background — safe to lock your phone or switch apps.";
    self.bgDownloadNoteLbl.font = [UIFont systemFontOfSize:12 weight:UIFontWeightRegular];
    self.bgDownloadNoteLbl.textColor = [UIColor colorWithWhite:1.0 alpha:0.62];
    self.bgDownloadNoteLbl.numberOfLines = 0;
    self.bgDownloadNoteLbl.hidden = YES;
    [siOuter addArrangedSubview:self.bgDownloadNoteLbl];

    self.retryDownloadBtn = make_glass_button(@"Resume Download", @"arrow.clockwise", YES, UIColor.systemBlueColor, self, @selector(retryDownloadTapped));
    self.retryDownloadBtn.hidden = YES;
    [siOuter addArrangedSubview:self.retryDownloadBtn];
    [self.rightCol addArrangedSubview:self.signedInCard];

    UIVisualEffectView *glassCard = make_glass_card(26);
    self.authCard = glassCard;
    UIStackView *ps = [UIStackView new];
    ps.translatesAutoresizingMaskIntoConstraints = NO;
    ps.axis = UILayoutConstraintAxisVertical;
    ps.spacing = 16;
    [glassCard.contentView addSubview:ps];
    [NSLayoutConstraint activateConstraints:@[
        [ps.topAnchor constraintEqualToAnchor:glassCard.contentView.topAnchor constant:20],
        [ps.leadingAnchor constraintEqualToAnchor:glassCard.contentView.leadingAnchor constant:20],
        [ps.trailingAnchor constraintEqualToAnchor:glassCard.contentView.trailingAnchor constant:-20],
        [ps.bottomAnchor constraintEqualToAnchor:glassCard.contentView.bottomAnchor constant:-20],
    ]];

    self.sourceSeg = [[UISegmentedControl alloc] initWithItems:@[@"Steam", @"Files"]];
    self.sourceSeg.selectedSegmentIndex = 0;
    [self.sourceSeg addTarget:self action:@selector(sourceSegmentChanged:) forControlEvents:UIControlEventValueChanged];
    [ps addArrangedSubview:self.sourceSeg];

    // --- Steam Pane (QR / Steam App primary, Password fallback) ---
    self.steamPane = [UIView new];
    UIStackView *sp = [UIStackView new];
    sp.translatesAutoresizingMaskIntoConstraints = NO;
    sp.axis = UILayoutConstraintAxisVertical;
    sp.spacing = 12;
    [self.steamPane addSubview:sp];
    [NSLayoutConstraint activateConstraints:@[
        [sp.topAnchor constraintEqualToAnchor:self.steamPane.topAnchor],
        [sp.leadingAnchor constraintEqualToAnchor:self.steamPane.leadingAnchor],
        [sp.trailingAnchor constraintEqualToAnchor:self.steamPane.trailingAnchor],
        [sp.bottomAnchor constraintEqualToAnchor:self.steamPane.bottomAnchor],
    ]];

    // 1. Secondary QR code section (for scanning with Steam Mobile App on a second device)
    self.qrSection = [UIView new];
    self.qrSection.hidden = YES;
    UIStackView *qs = [UIStackView new];
    qs.translatesAutoresizingMaskIntoConstraints = NO;
    qs.axis = UILayoutConstraintAxisVertical;
    qs.alignment = UIStackViewAlignmentCenter;
    qs.spacing = 12;
    [self.qrSection addSubview:qs];
    [NSLayoutConstraint activateConstraints:@[
        [qs.topAnchor constraintEqualToAnchor:self.qrSection.topAnchor],
        [qs.leadingAnchor constraintEqualToAnchor:self.qrSection.leadingAnchor],
        [qs.trailingAnchor constraintEqualToAnchor:self.qrSection.trailingAnchor],
        [qs.bottomAnchor constraintEqualToAnchor:self.qrSection.bottomAnchor],
    ]];

    self.qrFrameView = [UIView new];
    self.qrFrameView.translatesAutoresizingMaskIntoConstraints = NO;
    self.qrFrameView.backgroundColor = UIColor.whiteColor;
    self.qrFrameView.layer.cornerRadius = 16;
    self.qrFrameView.layer.cornerCurve = kCACornerCurveContinuous;
    [self.qrFrameView.widthAnchor constraintEqualToConstant:168].active = YES;
    [self.qrFrameView.heightAnchor constraintEqualToConstant:168].active = YES;

    self.qrImageView = [UIImageView new];
    self.qrImageView.translatesAutoresizingMaskIntoConstraints = NO;
    self.qrImageView.contentMode = UIViewContentModeScaleAspectFit;
    self.qrImageView.layer.magnificationFilter = kCAFilterNearest;
    [self.qrFrameView addSubview:self.qrImageView];

    self.qrSpinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    self.qrSpinner.translatesAutoresizingMaskIntoConstraints = NO;
    self.qrSpinner.color = UIColor.darkGrayColor;
    [self.qrFrameView addSubview:self.qrSpinner];

    [NSLayoutConstraint activateConstraints:@[
        [self.qrImageView.topAnchor constraintEqualToAnchor:self.qrFrameView.topAnchor constant:12],
        [self.qrImageView.bottomAnchor constraintEqualToAnchor:self.qrFrameView.bottomAnchor constant:-12],
        [self.qrImageView.leadingAnchor constraintEqualToAnchor:self.qrFrameView.leadingAnchor constant:12],
        [self.qrImageView.trailingAnchor constraintEqualToAnchor:self.qrFrameView.trailingAnchor constant:-12],
        [self.qrSpinner.centerXAnchor constraintEqualToAnchor:self.qrFrameView.centerXAnchor],
        [self.qrSpinner.centerYAnchor constraintEqualToAnchor:self.qrFrameView.centerYAnchor],
    ]];
    [qs addArrangedSubview:self.qrFrameView];

    UILabel *qrCaption = [UILabel new];
    qrCaption.text = @"Scan with the Steam Mobile App on another device to approve sign-in.";
    qrCaption.font = [UIFont systemFontOfSize:12 weight:UIFontWeightRegular];
    qrCaption.textColor = [UIColor colorWithWhite:1.0 alpha:0.65];
    qrCaption.textAlignment = NSTextAlignmentCenter;
    qrCaption.numberOfLines = 0;
    [qs addArrangedSubview:qrCaption];

    self.switchToPasswordBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.switchToPasswordBtn setTitle:@"Use username & password" forState:UIControlStateNormal];
    self.switchToPasswordBtn.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    self.switchToPasswordBtn.tintColor = [UIColor colorWithWhite:1.0 alpha:0.68];
    [self.switchToPasswordBtn addTarget:self action:@selector(showPasswordAuthTapped) forControlEvents:UIControlEventTouchUpInside];
    [qs addArrangedSubview:self.switchToPasswordBtn];
    [sp addArrangedSubview:self.qrSection];

    // 2. Primary Username & Password section (supports iOS Passwords / Face ID AutoFill)
    self.passwordSection = [UIView new];
    self.passwordSection.hidden = NO;
    UIStackView *pw = [UIStackView new];
    pw.translatesAutoresizingMaskIntoConstraints = NO;
    pw.axis = UILayoutConstraintAxisVertical;
    pw.spacing = 12;
    [self.passwordSection addSubview:pw];
    [NSLayoutConstraint activateConstraints:@[
        [pw.topAnchor constraintEqualToAnchor:self.passwordSection.topAnchor],
        [pw.leadingAnchor constraintEqualToAnchor:self.passwordSection.leadingAnchor],
        [pw.trailingAnchor constraintEqualToAnchor:self.passwordSection.trailingAnchor],
        [pw.bottomAnchor constraintEqualToAnchor:self.passwordSection.bottomAnchor],
    ]];

    self.userField = [self makeGlassFieldWithPlaceholder:@"Steam username" secure:NO];
    self.userField.textContentType = UITextContentTypeUsername;
    self.userField.returnKeyType = UIReturnKeyNext;
    self.passField = [self makeGlassFieldWithPlaceholder:@"Password" secure:YES];
    self.passField.textContentType = UITextContentTypePassword;
    self.passField.returnKeyType = UIReturnKeyGo;

    self.pwEyeBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    self.pwEyeBtn.frame = CGRectMake(0, 0, 38, 44);
    self.pwEyeBtn.tintColor = [UIColor colorWithWhite:1.0 alpha:0.55];
    UIImageSymbolConfiguration *eyeCfg = [UIImageSymbolConfiguration configurationWithPointSize:13 weight:UIImageSymbolWeightMedium];
    [self.pwEyeBtn setImage:[UIImage systemImageNamed:@"eye" withConfiguration:eyeCfg] forState:UIControlStateNormal];
    [self.pwEyeBtn addTarget:self action:@selector(togglePasswordVisibility) forControlEvents:UIControlEventTouchUpInside];
    self.passField.rightView = self.pwEyeBtn;
    self.passField.rightViewMode = UITextFieldViewModeAlways;

    self.steamBtn = make_glass_button(@"Sign in", nil, YES, UIColor.systemBlueColor, self, @selector(steamSignInTapped));

    // Inline Steam Guard box
    self.guardBox = [UIView new];
    self.guardBox.hidden = YES;
    self.guardBox.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.06];
    self.guardBox.layer.cornerRadius = 14;
    self.guardBox.layer.cornerCurve = kCACornerCurveContinuous;
    UIStackView *gs = [UIStackView new];
    gs.translatesAutoresizingMaskIntoConstraints = NO;
    gs.axis = UILayoutConstraintAxisVertical;
    gs.spacing = 10;
    [self.guardBox addSubview:gs];
    [NSLayoutConstraint activateConstraints:@[
        [gs.topAnchor constraintEqualToAnchor:self.guardBox.topAnchor constant:12],
        [gs.leadingAnchor constraintEqualToAnchor:self.guardBox.leadingAnchor constant:12],
        [gs.trailingAnchor constraintEqualToAnchor:self.guardBox.trailingAnchor constant:-12],
        [gs.bottomAnchor constraintEqualToAnchor:self.guardBox.bottomAnchor constant:-12],
    ]];
    self.guardSpinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    self.guardHintLbl = [UILabel new];
    self.guardHintLbl.font = [UIFont systemFontOfSize:13];
    self.guardHintLbl.textColor = [UIColor colorWithWhite:0.90 alpha:1.0];
    self.guardHintLbl.numberOfLines = 0;
    UIStackView *gRow = [[UIStackView alloc] initWithArrangedSubviews:@[self.guardSpinner, self.guardHintLbl]];
    gRow.axis = UILayoutConstraintAxisHorizontal;
    gRow.alignment = UIStackViewAlignmentCenter;
    gRow.spacing = 8;
    [gs addArrangedSubview:gRow];

    self.guardCodeField = [self makeGlassFieldWithPlaceholder:@"Steam Guard code" secure:NO];
    self.guardCodeField.textContentType = UITextContentTypeOneTimeCode;
    self.guardCodeField.autocapitalizationType = UITextAutocapitalizationTypeAllCharacters;
    self.guardCodeField.font = [UIFont monospacedSystemFontOfSize:17 weight:UIFontWeightSemibold];
    self.guardCodeField.textAlignment = NSTextAlignmentCenter;
    self.guardCodeField.leftView = nil;
    self.guardCodeField.leftViewMode = UITextFieldViewModeNever;
    [gs addArrangedSubview:self.guardCodeField];

    self.guardVerifyBtn = make_glass_button(@"Confirm Code", nil, YES, UIColor.systemBlueColor, self, @selector(verifyGuardCodeTapped));
    [gs addArrangedSubview:self.guardVerifyBtn];

    self.switchToQRBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.switchToQRBtn setTitle:@"Scan QR code from another device" forState:UIControlStateNormal];
    self.switchToQRBtn.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    self.switchToQRBtn.tintColor = [UIColor colorWithWhite:1.0 alpha:0.68];
    [self.switchToQRBtn addTarget:self action:@selector(showQRAuthTapped) forControlEvents:UIControlEventTouchUpInside];

    [pw addArrangedSubview:self.userField];
    [pw addArrangedSubview:self.passField];
    [pw addArrangedSubview:self.steamBtn];
    [pw addArrangedSubview:self.guardBox];
    [pw addArrangedSubview:self.switchToQRBtn];
    [sp addArrangedSubview:self.passwordSection];

    [ps addArrangedSubview:self.steamPane];

    // --- Files Pane ---
    self.importPane = [UIView new];
    self.importPane.hidden = YES;
    UIStackView *ip = [UIStackView new];
    ip.translatesAutoresizingMaskIntoConstraints = NO;
    ip.axis = UILayoutConstraintAxisVertical;
    ip.spacing = 12;
    [self.importPane addSubview:ip];
    [NSLayoutConstraint activateConstraints:@[
        [ip.topAnchor constraintEqualToAnchor:self.importPane.topAnchor],
        [ip.leadingAnchor constraintEqualToAnchor:self.importPane.leadingAnchor],
        [ip.trailingAnchor constraintEqualToAnchor:self.importPane.trailingAnchor],
        [ip.bottomAnchor constraintEqualToAnchor:self.importPane.bottomAnchor],
    ]];

    NSString *displayTitle = self.appName.length ? self.appName : @"Portal 2";
    UILabel *impCopy = [UILabel new];
    impCopy.text = [NSString stringWithFormat:@"Select your %@ folder or Steam Linux build (%@) from Files. On Windows or Mac, fetch the Linux build in the Steam console:", displayTitle, linux_depot_label_for(self.gameID)];
    impCopy.font = [UIFont systemFontOfSize:13];
    impCopy.textColor = [UIColor colorWithWhite:1.0 alpha:0.72];
    impCopy.numberOfLines = 0;
    [ip addArrangedSubview:impCopy];

    UIView *cmdRow = [UIView new];
    cmdRow.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.07];
    cmdRow.layer.cornerRadius = 12;
    cmdRow.layer.cornerCurve = kCACornerCurveContinuous;
    UILabel *cmdLbl = [UILabel new];
    cmdLbl.translatesAutoresizingMaskIntoConstraints = NO;
    cmdLbl.text = depot_cmd_for(self.gameID);
    cmdLbl.font = [UIFont monospacedSystemFontOfSize:12 weight:UIFontWeightMedium];
    cmdLbl.adjustsFontSizeToFitWidth = YES;
    cmdLbl.minimumScaleFactor = 0.8;
    cmdLbl.textColor = [UIColor colorWithWhite:0.92 alpha:1.0];

    self.cmdCopyBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    self.cmdCopyBtn.translatesAutoresizingMaskIntoConstraints = NO;
    [self.cmdCopyBtn setTitle:@"Copy" forState:UIControlStateNormal];
    self.cmdCopyBtn.titleLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
    self.cmdCopyBtn.tintColor = UIColor.systemBlueColor;
    [self.cmdCopyBtn addTarget:self action:@selector(copyDepotCommandTapped) forControlEvents:UIControlEventTouchUpInside];

    [cmdRow addSubview:cmdLbl];
    [cmdRow addSubview:self.cmdCopyBtn];
    [NSLayoutConstraint activateConstraints:@[
        [cmdLbl.leadingAnchor constraintEqualToAnchor:cmdRow.leadingAnchor constant:12],
        [cmdLbl.topAnchor constraintEqualToAnchor:cmdRow.topAnchor constant:11],
        [cmdLbl.bottomAnchor constraintEqualToAnchor:cmdRow.bottomAnchor constant:-11],
        [self.cmdCopyBtn.trailingAnchor constraintEqualToAnchor:cmdRow.trailingAnchor constant:-12],
        [self.cmdCopyBtn.centerYAnchor constraintEqualToAnchor:cmdRow.centerYAnchor],
        [self.cmdCopyBtn.leadingAnchor constraintGreaterThanOrEqualToAnchor:cmdLbl.trailingAnchor constant:8],
    ]];
    [ip addArrangedSubview:cmdRow];

    self.importBtn = make_glass_button(@"Choose Folder from Files", @"folder", YES, UIColor.systemBlueColor, self, @selector(importFolderTapped));
    [ip addArrangedSubview:self.importBtn];

    self.refreshBtn = make_glass_button(@"Rescan Files", @"arrow.clockwise", NO, nil, self, @selector(refreshTapped));
    [ip addArrangedSubview:self.refreshBtn];

    [ps addArrangedSubview:self.importPane];
    [self.rightCol addArrangedSubview:glassCard];

    // --- Liquid Glass Progress Card ---
    self.progressCard = make_glass_card(20);
    self.progressCard.hidden = YES;
    UIStackView *pr = [UIStackView new];
    pr.translatesAutoresizingMaskIntoConstraints = NO;
    pr.axis = UILayoutConstraintAxisVertical;
    pr.spacing = 8;
    [self.progressCard.contentView addSubview:pr];
    [NSLayoutConstraint activateConstraints:@[
        [pr.topAnchor constraintEqualToAnchor:self.progressCard.contentView.topAnchor constant:14],
        [pr.leadingAnchor constraintEqualToAnchor:self.progressCard.contentView.leadingAnchor constant:16],
        [pr.trailingAnchor constraintEqualToAnchor:self.progressCard.contentView.trailingAnchor constant:-16],
        [pr.bottomAnchor constraintEqualToAnchor:self.progressCard.contentView.bottomAnchor constant:-14],
    ]];

    self.progressStageLbl = [UILabel new];
    self.progressStageLbl.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    self.progressStageLbl.textColor = UIColor.whiteColor;
    self.progressPctLbl = [UILabel new];
    self.progressPctLbl.font = [UIFont monospacedDigitSystemFontOfSize:13 weight:UIFontWeightSemibold];
    self.progressPctLbl.textColor = UIColor.systemBlueColor;
    self.progressPctLbl.textAlignment = NSTextAlignmentRight;
    [self.progressPctLbl setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    UIStackView *prTop = [[UIStackView alloc] initWithArrangedSubviews:@[self.progressStageLbl, self.progressPctLbl]];
    prTop.axis = UILayoutConstraintAxisHorizontal;
    [pr addArrangedSubview:prTop];

    self.progressBar = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleDefault];
    self.progressBar.progressTintColor = UIColor.systemBlueColor;
    self.progressBar.trackTintColor = [UIColor colorWithWhite:1.0 alpha:0.12];
    [pr addArrangedSubview:self.progressBar];

    self.progressDetailLbl = [UILabel new];
    self.progressDetailLbl.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightRegular];
    self.progressDetailLbl.textColor = [UIColor colorWithWhite:1.0 alpha:0.65];
    self.progressDetailLbl.numberOfLines = 2;
    [pr addArrangedSubview:self.progressDetailLbl];

    self.cancelBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.cancelBtn setTitle:@"Cancel" forState:UIControlStateNormal];
    self.cancelBtn.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    self.cancelBtn.tintColor = UIColor.systemRedColor;
    self.cancelBtn.contentHorizontalAlignment = UIControlContentHorizontalAlignmentRight;
    [self.cancelBtn addTarget:self action:@selector(cancelOperationTapped) forControlEvents:UIControlEventTouchUpInside];
    [pr addArrangedSubview:self.cancelBtn];

    [self.rightCol addArrangedSubview:self.progressCard];

    self.messageLbl = [UILabel new];
    self.messageLbl.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    self.messageLbl.numberOfLines = 0;
    self.messageLbl.hidden = YES;
    [self.rightCol addArrangedSubview:self.messageLbl];
}

// ---- Segment & Auth Mode Switching ----

- (void)sourceSegmentChanged:(UISegmentedControl *)seg {
    [self.view endEditing:YES];
    BOOL isSteam = (seg.selectedSegmentIndex == 0);
    self.steamPane.hidden = !isSteam;
    self.importPane.hidden = isSteam;
    if (isSteam && !self.usePasswordAuth && !self.qrActive && !self.busy) {
        [self startQRAuthSession];
    }
}

- (void)showPasswordAuthTapped {
    [self.steamClient cancel];
    self.qrActive = NO;
    self.pollingAuth = NO;
    self.usePasswordAuth = YES;
    self.qrSection.hidden = YES;
    self.passwordSection.hidden = NO;
    [self showMessage:nil isError:NO];
}

- (void)showQRAuthTapped {
    [self.view endEditing:YES];
    [self.steamClient cancel];
    self.pollingAuth = NO;
    self.usePasswordAuth = NO;
    self.passwordSection.hidden = YES;
    self.qrSection.hidden = NO;
    [self showMessage:nil isError:NO];
    [self startQRAuthSession];
}

- (void)startQRAuthSession {
    if (self.busy || self.usePasswordAuth) return;
    self.qrActive = YES;
    self.qrChallengeURL = nil;
    self.qrImageView.image = nil;
    [self.qrSpinner startAnimating];

    __weak typeof(self) weakSelf = self;
    [self.steamClient beginQRLoginWithCompletion:^(NSString *challengeURL, NSError *err) {
        __strong typeof(weakSelf) s = weakSelf;
        if (!s || s.usePasswordAuth) return;
        [s.qrSpinner stopAnimating];
        if (err || !challengeURL.length) {
            s.qrActive = NO;
            [s showMessage:err.localizedDescription ?: @"Could not load Steam QR code. You can sign in with password instead." isError:YES];
            return;
        }
        s.qrChallengeURL = challengeURL;
        s.qrImageView.image = make_qr_image(challengeURL, 320);

        // Background poll for QR approval from another device
        [s.steamClient pollUntilAuthenticatedWithStatus:nil
                                       challengeRefresh:^(NSString *newURL) {
            __strong typeof(weakSelf) s2 = weakSelf;
            if (!s2 || s2.usePasswordAuth) return;
            s2.qrChallengeURL = newURL;
            s2.qrImageView.image = make_qr_image(newURL, 320);
        } completion:^(NSError *pollErr) {
            __strong typeof(weakSelf) s2 = weakSelf;
            if (!s2 || s2.usePasswordAuth) return;
            s2.qrActive = NO;
            if (pollErr) {
                if (pollErr.code != -999) {
                    [s2 showMessage:pollErr.localizedDescription isError:YES];
                }
                return;
            }
            [s2 startSteamDownload];
        }];
    }];
}

- (void)copyDepotCommandTapped {
    UIPasteboard.generalPasteboard.string = depot_cmd_for(self.gameID);
    [self.cmdCopyBtn setTitle:@"Copied" forState:UIControlStateNormal];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self.cmdCopyBtn setTitle:@"Copy" forState:UIControlStateNormal];
    });
}

- (void)togglePasswordVisibility {
    self.passField.secureTextEntry = !self.passField.secureTextEntry;
    NSString *img = self.passField.secureTextEntry ? @"eye" : @"eye.slash";
    UIImageSymbolConfiguration *eyeCfg = [UIImageSymbolConfiguration configurationWithPointSize:13 weight:UIImageSymbolWeightMedium];
    [self.pwEyeBtn setImage:[UIImage systemImageNamed:img withConfiguration:eyeCfg] forState:UIControlStateNormal];
}

- (void)textFieldDidBeginEditing:(UITextField *)tf {
    self.activeField = tf;
    tf.layer.borderColor = UIColor.systemBlueColor.CGColor;
    [self scrollActiveFieldIntoView:YES];
}

- (void)textFieldDidEndEditing:(UITextField *)tf {
    if (self.activeField == tf) self.activeField = nil;
    tf.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.10].CGColor;
}

- (void)endEditingTap { [self.view endEditing:YES]; }

- (BOOL)textFieldShouldReturn:(UITextField *)tf {
    if (tf == self.userField) { [self.passField becomeFirstResponder]; return NO; }
    if (tf == self.passField) { [tf resignFirstResponder]; [self steamSignInTapped]; return NO; }
    if (tf == self.guardCodeField) { [tf resignFirstResponder]; [self verifyGuardCodeTapped]; return NO; }
    return YES;
}

- (void)showMessage:(nullable NSString *)msg isError:(BOOL)isError {
    if (!msg.length) {
        self.messageLbl.hidden = YES;
        return;
    }
    self.messageLbl.text = msg;
    self.messageLbl.textColor = isError ? UIColor.systemRedColor : UIColor.systemGreenColor;
    self.messageLbl.hidden = NO;
}

- (void)setBusyState:(BOOL)busy {
    self.busy = busy;
    self.steamBtn.enabled = !busy;
    self.importBtn.enabled = !busy;
    self.refreshBtn.enabled = !busy;
    self.userField.enabled = !busy;
    self.passField.enabled = !busy;
    // When downloading from Steam, progress lives cleanly inline on the Portal 2 & Linux runtime rows.
    self.progressCard.hidden = !busy || self.downloadingFromSteam;
    if (!busy) [self.guardSpinner stopAnimating];
    [self syncSignedInCard];
}

- (void)syncSignedInCard {
    BOOL authed = self.steamClient.isAuthenticated;
    BOOL hasPending = [self.steamClient hasPendingBackgroundDownloadInDocuments:self.documentsDir];
    BOOL showCard = authed || self.downloadingFromSteam || hasPending;
    self.authCard.hidden = showCard;
    self.signedInCard.hidden = !showCard;
    if (!showCard) return;

    if (authed) {
        NSString *acct = self.steamClient.accountName.length ? self.steamClient.accountName : @"Steam";
        self.signedInLbl.text = [NSString stringWithFormat:@"Logged in as: %@", acct];
    } else if (self.downloadingFromSteam) {
        self.signedInLbl.text = @"Downloading from Steam";
    } else {
        self.signedInLbl.text = @"Download paused";
    }
    self.bgDownloadNoteLbl.hidden = !self.downloadingFromSteam;
    if (self.downloadingFromSteam) {
        [self.signedInActionBtn setTitle:@"Cancel" forState:UIControlStateNormal];
        self.signedInActionBtn.tintColor = UIColor.systemRedColor;
        self.retryDownloadBtn.hidden = YES;
    } else {
        [self.signedInActionBtn setTitle:(authed ? @"Sign out" : @"Clear") forState:UIControlStateNormal];
        self.signedInActionBtn.tintColor = [UIColor colorWithWhite:1.0 alpha:0.65];
        NSString *gameDir = [self.documentsDir stringByAppendingPathComponent:@"game"];
        NSString *linuxDir = [self.documentsDir stringByAppendingPathComponent:@"linux"];
        NSString *prepDir = [self.documentsDir stringByAppendingPathComponent:@"prep"];
        const char *gid = self.gameID.length ? self.gameID.UTF8String : "portal2";
        BOOL allReady = has_game_files_for(self.gameID, gameDir) && has_linux_files_for(self.gameID, linuxDir) &&
                        p2_elfprep_is_ready(gid, prepDir.fileSystemRepresentation);
        self.retryDownloadBtn.hidden = allReady;
    }
}

- (void)retryDownloadTapped {
    if ([self.steamClient hasPendingBackgroundDownloadInDocuments:self.documentsDir]) {
        [self resumePendingSteamDownload];
    } else {
        [self startSteamDownload];
    }
}

- (void)signedInActionTapped {
    if (self.downloadingFromSteam) {
        [self cancelOperationTapped];
        return;
    }
    [self.steamClient signOut];
    self.downloadingFromSteam = NO;
    [self showMessage:nil isError:NO];
    [self syncSignedInCard];
    if (!self.usePasswordAuth && self.sourceSeg.selectedSegmentIndex == 0) {
        [self startQRAuthSession];
    }
}

- (void)refreshStatusAndAutoPrep:(BOOL)autoPrep {
    NSString *gameDir = [self.documentsDir stringByAppendingPathComponent:@"game"];
    NSString *linuxDir = [self.documentsDir stringByAppendingPathComponent:@"linux"];
    NSString *prepDir = [self.documentsDir stringByAppendingPathComponent:@"prep"];
    const char *gid = self.gameID.length ? self.gameID.UTF8String : "portal2";

    BOOL hasGame = has_game_files_for(self.gameID, gameDir);
    BOOL hasLinux = has_linux_files_for(self.gameID, linuxDir);
    BOOL hasPrep = p2_elfprep_is_ready(gid, prepDir.fileSystemRepresentation) != 0;

    if (autoPrep && hasLinux && !hasPrep && !self.busy) {
        NSString *displayTitle = self.appName.length ? self.appName : @"Portal 2";
        [self setBusyState:YES];
        self.progressStageLbl.text = @"Preparing Linux runtime...";
        self.progressPctLbl.text = @"50%";
        self.progressDetailLbl.text = [NSString stringWithFormat:@"Relocating %@ Linux libraries", displayTitle];
        self.progressBar.progress = 0.5f;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            char err[512] = "";
            int rc = p2_elfprep_prepare(gid, linuxDir.fileSystemRepresentation,
                                        prepDir.fileSystemRepresentation,
                                        NULL, NULL, err, sizeof(err));
            exclude_dir_from_backup(prepDir);
            NSString *errText = err[0] ? [NSString stringWithUTF8String:err] : @"unknown error";
            dispatch_async(dispatch_get_main_queue(), ^{
                [self setBusyState:NO];
                if (rc != 0) {
                    [self showMessage:[NSString stringWithFormat:@"Could not prepare Linux runtime: %@", errText] isError:YES];
                } else {
                    [self showMessage:[NSString stringWithFormat:@"%@ is ready to play.", displayTitle] isError:NO];
                }
                [self refreshStatusAndAutoPrep:NO];
            });
        });
        return;
    }

    [self.gameRow setReady:hasGame stateText:hasGame ? @"Ready" : @"Not installed"];
    [self.linuxRow setReady:(hasLinux && hasPrep) stateText:(hasLinux && hasPrep) ? @"Ready" : (hasLinux ? @"Preparing" : @"Not installed")];

    BOOL allReady = hasGame && hasLinux && hasPrep;
    self.launchBtn.enabled = allReady && !self.busy;
}

// ---- Steam Password Login Flow ----

- (void)steamSignInTapped {
    [self.view endEditing:YES];
    [self showMessage:nil isError:NO];
    self.guardBox.hidden = YES;
    [self setBusyState:YES];
    self.progressStageLbl.text = @"Signing in...";
    self.progressPctLbl.text = @"5%";
    self.progressDetailLbl.text = @"Connecting to Steam";
    self.progressBar.progress = 0.05f;

    __weak typeof(self) weakSelf = self;
    [self.steamClient beginLoginWithUsername:self.userField.text ?: @""
                                    password:self.passField.text ?: @""
                                  completion:^(P2SteamAuthChallenge *ch, NSError *err) {
        __strong typeof(weakSelf) s = weakSelf;
        if (!s) return;
        if (err) {
            [s setBusyState:NO];
            [s showMessage:err.localizedDescription isError:YES];
            return;
        }
        if (ch.mode == P2SteamGuardModeNone) {
            [s pollAndDownload];
            return;
        }
        s.guardHintLbl.text = ch.detailMessage;
        s.guardCodeField.hidden = !ch.acceptsCodeFallback;
        s.guardVerifyBtn.hidden = !ch.acceptsCodeFallback;
        s.guardBox.hidden = NO;
        if (ch.mode == P2SteamGuardModeMobileApp) {
            [s.guardSpinner startAnimating];
            [s pollAndDownload];
        } else {
            [s setBusyState:NO];
            [s.guardCodeField becomeFirstResponder];
        }
    }];
}

- (void)verifyGuardCodeTapped {
    [self.view endEditing:YES];
    [self showMessage:nil isError:NO];
    self.guardVerifyBtn.enabled = NO;
    [self setBusyState:YES];
    [self.guardSpinner startAnimating];
    self.progressStageLbl.text = @"Verifying code...";
    self.progressPctLbl.text = @"8%";
    self.progressDetailLbl.text = @"Checking Steam Guard code";
    self.progressBar.progress = 0.08f;

    __weak typeof(self) weakSelf = self;
    [self.steamClient submitGuardCode:self.guardCodeField.text ?: @"" completion:^(NSError *err) {
        __strong typeof(weakSelf) s = weakSelf;
        if (!s) return;
        s.guardVerifyBtn.enabled = YES;
        if (err) {
            if (!s.pollingAuth) [s setBusyState:NO];
            [s showMessage:err.localizedDescription isError:YES];
            return;
        }
        s.progressDetailLbl.text = @"Code accepted — signing in...";
        if (!s.pollingAuth) {
            [s pollAndDownload];
        } else {
            [s.steamClient wakeAuthPoll];
        }
    }];
}

- (void)pollAndDownload {
    self.pollingAuth = YES;
    [self setBusyState:YES];
    self.progressStageLbl.text = @"Waiting for Steam approval...";
    self.progressPctLbl.text = @"10%";
    self.progressDetailLbl.text = @"Approve this sign-in in the Steam Mobile App";

    __weak typeof(self) weakSelf = self;
    [self.steamClient pollUntilAuthenticatedWithStatus:^(NSString *status) {
        weakSelf.progressDetailLbl.text = status;
    } challengeRefresh:nil completion:^(NSError *err) {
        __strong typeof(weakSelf) s = weakSelf;
        if (!s) return;
        s.pollingAuth = NO;
        if (err) {
            [s setBusyState:NO];
            if (err.code != -999) {
                [s showMessage:err.localizedDescription isError:YES];
            }
            return;
        }
        [s.guardSpinner stopAnimating];
        s.guardBox.hidden = YES;
        s.passField.text = @"";
        s.guardCodeField.text = @"";
        [s startSteamDownload];
    }];
}

- (void)applySteamDownloadProgress:(P2SteamDownloadProgress *)p {
    if (p.phase == P2SteamDownloadPhaseConnecting) {
        [self.gameRow setActiveWithText:p.stage progress:-1.0f];
    } else if (p.phase == P2SteamDownloadPhaseGame) {
        if (p.phaseFraction >= 1.0) {
            [self.gameRow setReady:YES stateText:@"Ready"];
        } else {
            NSString *speed = p.bytesPerSecond > 1024 ? [NSString stringWithFormat:@" · %@/s", fmt_bytes((uint64_t)p.bytesPerSecond)] : @"";
            NSString *txt = p.phaseBytesTotal > 0
                ? [NSString stringWithFormat:@"%.0f%% · %@ / %@%@",
                   p.phaseFraction * 100.0, fmt_bytes(p.phaseBytesDone), fmt_bytes(p.phaseBytesTotal), speed]
                : [NSString stringWithFormat:@"%.0f%%", p.phaseFraction * 100.0];
            [self.gameRow setActiveWithText:txt progress:(float)p.phaseFraction];
        }
    } else if (p.phase == P2SteamDownloadPhaseLinux) {
        [self.gameRow setReady:YES stateText:@"Ready"];
        if (p.phaseFraction >= 1.0) {
            [self.linuxRow setActiveWithText:@"Preparing..." progress:-1.0f];
        } else {
            NSString *speed = p.bytesPerSecond > 1024 ? [NSString stringWithFormat:@" · %@/s", fmt_bytes((uint64_t)p.bytesPerSecond)] : @"";
            NSString *txt = p.phaseBytesTotal > 0
                ? [NSString stringWithFormat:@"%.0f%% · %@ / %@%@",
                   p.phaseFraction * 100.0, fmt_bytes(p.phaseBytesDone), fmt_bytes(p.phaseBytesTotal), speed]
                : [NSString stringWithFormat:@"%.0f%%", p.phaseFraction * 100.0];
            [self.linuxRow setActiveWithText:txt progress:(float)p.phaseFraction];
        }
    } else if (p.phase == P2SteamDownloadPhasePrep) {
        [self.gameRow setReady:YES stateText:@"Ready"];
        if (p.phaseFraction >= 1.0) {
            [self.linuxRow setReady:YES stateText:@"Ready"];
        } else {
            [self.linuxRow setActiveWithText:@"Preparing..." progress:-1.0f];
        }
    }
}

- (void)finishSteamDownloadWithError:(nullable NSError *)err {
    self.downloadingFromSteam = NO;
    [self setBusyState:NO];
    [self refreshStatusAndAutoPrep:NO];
    [self syncSignedInCard];
    if (err) {
        if (err.code != -999) {
            [self showMessage:err.localizedDescription isError:YES];
        }
    } else {
        NSString *displayTitle = self.appName.length ? self.appName : @"Portal 2";
        [self showMessage:[NSString stringWithFormat:@"%@ and its Linux runtime are ready to play.", displayTitle] isError:NO];
    }
}

- (void)resumePendingSteamDownload {
    [self.view endEditing:YES];
    self.downloadingFromSteam = YES;
    [self setBusyState:YES];
    [self showMessage:nil isError:NO];
    [self.gameRow setActiveWithText:@"Resuming..." progress:-1.0f];
    [self.linuxRow setReady:NO stateText:@"Queued"];
    __weak typeof(self) weakSelf = self;
    [self.steamClient resumePendingBackgroundDownloadInDocuments:self.documentsDir
                                                        progress:^(P2SteamDownloadProgress *p) {
        [weakSelf applySteamDownloadProgress:p];
    } completion:^(NSError *err) {
        [weakSelf finishSteamDownloadWithError:err];
    }];
}

- (void)startSteamDownload {
    [self.view endEditing:YES];
    self.downloadingFromSteam = YES;
    [self setBusyState:YES];
    [self showMessage:nil isError:NO];
    [self.gameRow setActiveWithText:@"Connecting..." progress:-1.0f];
    [self.linuxRow setReady:NO stateText:@"Queued"];
    __weak typeof(self) weakSelf = self;
    [self.steamClient downloadPortal2ToDocuments:self.documentsDir
                                        progress:^(P2SteamDownloadProgress *p) {
        [weakSelf applySteamDownloadProgress:p];
    } completion:^(NSError *err) {
        [weakSelf finishSteamDownloadWithError:err];
    }];
}

// ---- Files App Folder Importer ----

- (void)importFolderTapped {
    [self showMessage:nil isError:NO];
    UIDocumentPickerViewController *picker =
        [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[UTTypeFolder]];
    picker.delegate = self;
    picker.allowsMultipleSelection = NO;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    (void)controller;
    NSURL *picked = urls.firstObject;
    if (!picked) return;

    NSString *displayTitle = self.appName.length ? self.appName : @"Portal 2";
    NSString *gameIDStr = self.gameID.length ? self.gameID : @"portal2";
    atomic_store(&_importCancelled, 0);
    [self setBusyState:YES];
    self.progressStageLbl.text = [NSString stringWithFormat:@"Importing %@...", displayTitle];
    self.progressPctLbl.text = @"5%";
    self.progressDetailLbl.text = [NSString stringWithFormat:@"Scanning %@", picked.lastPathComponent];
    self.progressBar.progress = 0.05f;

    NSString *docs = self.documentsDir;
    const char *gid = gameIDStr.UTF8String;

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        BOOL scoped = [picked startAccessingSecurityScopedResource];
        NSString *src = picked.path;
        NSString *gameDst = [docs stringByAppendingPathComponent:@"game"];
        NSString *linuxDst = [docs stringByAppendingPathComponent:@"linux"];
        NSString *prepDst = [docs stringByAppendingPathComponent:@"prep"];
        NSFileManager *fm = NSFileManager.defaultManager;

        BOOL importedGame = NO, importedLinux = NO, importedPrep = NO;
        NSString *errMsg = nil;

        void (^report)(NSString *, NSString *, float) = ^(NSString *st, NSString *det, float prog) {
            dispatch_async(dispatch_get_main_queue(), ^{
                self.progressStageLbl.text = st;
                self.progressPctLbl.text = [NSString stringWithFormat:@"%.0f%%", prog * 100.0f];
                self.progressDetailLbl.text = det;
                self.progressBar.progress = prog;
            });
        };

        BOOL hasSubGame = has_game_files_for(gameIDStr, [src stringByAppendingPathComponent:@"game"]);
        BOOL hasSubLinux = has_linux_files_for(gameIDStr, [src stringByAppendingPathComponent:@"linux"]);
        BOOL hasSubPrep = p2_elfprep_is_ready(gid, [src stringByAppendingPathComponent:@"prep"].fileSystemRepresentation) != 0;

        if (hasSubGame || hasSubLinux || hasSubPrep) {
            if (hasSubGame) {
                report(@"Importing game files...", @"Copying game/", 0.15f);
                importedGame = copy_tree_with_progress([src stringByAppendingPathComponent:@"game"], gameDst, &self->_importCancelled,
                                                       ^(NSString *f, uint64_t b) { report(@"Importing game files...", [NSString stringWithFormat:@"%@ (%@)", f, fmt_bytes(b)], 0.45f); });
            }
            if (hasSubLinux && !atomic_load(&self->_importCancelled)) {
                report(@"Importing Linux build...", @"Copying linux/", 0.72f);
                importedLinux = copy_tree_with_progress([src stringByAppendingPathComponent:@"linux"], linuxDst, &self->_importCancelled,
                                                        ^(NSString *f, uint64_t b) { report(@"Importing Linux build...", [NSString stringWithFormat:@"%@ (%@)", f, fmt_bytes(b)], 0.82f); });
            }
            if (hasSubPrep && !atomic_load(&self->_importCancelled)) {
                report(@"Importing runtime modules...", @"Copying prep/", 0.90f);
                importedPrep = copy_tree_with_progress([src stringByAppendingPathComponent:@"prep"], prepDst, &self->_importCancelled, nil);
            }
        } else {
            if (has_game_files_for(gameIDStr, src)) {
                NSArray<NSString *> *subtrees = is_l4d2_game(gameIDStr)
                    ? @[@"left4dead2", @"left4dead2_dlc1", @"left4dead2_dlc2", @"left4dead2_dlc3", @"hl2", @"platform", @"update", @"bin"]
                    : @[@"portal2", @"portal2_dlc1", @"portal2_dlc2", @"platform", @"update", @"bin"];
                [fm createDirectoryAtPath:gameDst withIntermediateDirectories:YES attributes:nil error:nil];
                for (NSUInteger i = 0; i < subtrees.count && !atomic_load(&self->_importCancelled); ++i) {
                    NSString *sub = subtrees[i];
                    NSString *sp = [src stringByAppendingPathComponent:sub];
                    if (!dir_exists(sp)) continue;
                    float frac = 0.10f + 0.60f * ((float)i / (float)subtrees.count);
                    report(@"Importing game files...", [NSString stringWithFormat:@"Copying %@/", sub], frac);
                    copy_tree_with_progress(sp, [gameDst stringByAppendingPathComponent:sub], &self->_importCancelled,
                                            ^(NSString *f, uint64_t b) { report(@"Importing game files...", [NSString stringWithFormat:@"%@/%@ (%@)", sub, f, fmt_bytes(b)], frac); });
                }
                importedGame = has_game_files_for(gameIDStr, gameDst);
            }
            if (has_linux_files_for(gameIDStr, src) && !atomic_load(&self->_importCancelled)) {
                [fm createDirectoryAtPath:linuxDst withIntermediateDirectories:YES attributes:nil error:nil];
                if (is_l4d2_game(gameIDStr)) {
                    report(@"Importing Linux build...", @"Copying hl2_linux & L4D2 Linux libraries", 0.78f);
                    NSString *exeSrc = [src stringByAppendingPathComponent:@"hl2_linux"];
                    NSString *exeDst = [linuxDst stringByAppendingPathComponent:@"hl2_linux"];
                    [fm removeItemAtPath:exeDst error:nil];
                    [fm copyItemAtPath:exeSrc toPath:exeDst error:nil];
                    if (dir_exists([src stringByAppendingPathComponent:@"bin"])) {
                        copy_tree_with_progress([src stringByAppendingPathComponent:@"bin"],
                                                [linuxDst stringByAppendingPathComponent:@"bin"],
                                                &self->_importCancelled, nil);
                    }
                    if (dir_exists([src stringByAppendingPathComponent:@"left4dead2/bin"])) {
                        copy_tree_with_progress([src stringByAppendingPathComponent:@"left4dead2/bin"],
                                                [linuxDst stringByAppendingPathComponent:@"left4dead2/bin"],
                                                &self->_importCancelled, nil);
                    }
                } else {
                    report(@"Importing Linux build...", @"Copying portal2_linux & linux32 libraries", 0.78f);
                    NSString *exeSrc = [src stringByAppendingPathComponent:@"portal2_linux"];
                    NSString *exeDst = [linuxDst stringByAppendingPathComponent:@"portal2_linux"];
                    [fm removeItemAtPath:exeDst error:nil];
                    [fm copyItemAtPath:exeSrc toPath:exeDst error:nil];
                    if (dir_exists([src stringByAppendingPathComponent:@"bin/linux32"])) {
                        copy_tree_with_progress([src stringByAppendingPathComponent:@"bin/linux32"],
                                                [linuxDst stringByAppendingPathComponent:@"bin/linux32"],
                                                &self->_importCancelled, nil);
                    }
                    if (dir_exists([src stringByAppendingPathComponent:@"portal2/bin/linux32"])) {
                        copy_tree_with_progress([src stringByAppendingPathComponent:@"portal2/bin/linux32"],
                                                [linuxDst stringByAppendingPathComponent:@"portal2/bin/linux32"],
                                                &self->_importCancelled, nil);
                    }
                }
                importedLinux = has_linux_files_for(gameIDStr, linuxDst);
            }
        }

        if (scoped) [picked stopAccessingSecurityScopedResource];

        if (atomic_load(&self->_importCancelled)) {
            errMsg = @"Import cancelled.";
        } else if (!importedGame && !importedLinux && !importedPrep) {
            errMsg = is_l4d2_game(gameIDStr)
                ? @"No Left 4 Dead 2 game files (left4dead2/pak01_dir.vpk) or Linux build (hl2_linux, depot 554) found in that folder."
                : @"No Portal 2 game files (portal2/pak01_dir.vpk) or Linux build (portal2_linux) found in that folder.";
        } else if (has_linux_files_for(gameIDStr, linuxDst) && !p2_elfprep_is_ready(gid, prepDst.fileSystemRepresentation)) {
            report(@"Preparing Linux runtime...", [NSString stringWithFormat:@"Relocating %@ libraries", displayTitle], 0.94f);
            char perr[512] = "";
            if (p2_elfprep_prepare(gid, linuxDst.fileSystemRepresentation, prepDst.fileSystemRepresentation,
                                   NULL, NULL, perr, sizeof(perr)) != 0) {
                errMsg = [NSString stringWithFormat:@"Linux build imported, but preparation failed: %s", perr[0] ? perr : "unknown error"];
            } else {
                importedPrep = YES;
            }
        }

        exclude_dir_from_backup(gameDst);
        exclude_dir_from_backup(linuxDst);
        exclude_dir_from_backup(prepDst);

        dispatch_async(dispatch_get_main_queue(), ^{
            [self setBusyState:NO];
            [self refreshStatusAndAutoPrep:NO];
            if (errMsg) {
                [self showMessage:errMsg isError:YES];
            } else if (has_game_files_for(gameIDStr, gameDst) && has_linux_files_for(gameIDStr, linuxDst) &&
                       p2_elfprep_is_ready(gid, prepDst.fileSystemRepresentation)) {
                [self showMessage:[NSString stringWithFormat:@"%@ imported and ready to play.", displayTitle] isError:NO];
            } else if (importedGame && !has_linux_files_for(gameIDStr, linuxDst)) {
                [self showMessage:[NSString stringWithFormat:@"Game files imported. Sign in with Steam or import your Linux build (%@) next.", linux_depot_label_for(gameIDStr)] isError:NO];
            } else if (importedLinux && !has_game_files_for(gameIDStr, gameDst)) {
                [self showMessage:[NSString stringWithFormat:@"Linux runtime ready. Next, import your %@ game folder.", displayTitle] isError:NO];
            }
        });
    });
}

- (void)cancelOperationTapped {
    atomic_store(&_importCancelled, 1);
    [self.steamClient cancel];
}

- (void)refreshTapped {
    [self showMessage:nil isError:NO];
    [self refreshStatusAndAutoPrep:YES];
}

- (void)launchTapped {
    [self.steamClient detachUI];
    if (self.onReadyToLaunch) self.onReadyToLaunch();
    if (!self.blockingLaunchMode) [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)closeTapped {
    [self.steamClient detachUI];
    [self dismissViewControllerAnimated:YES completion:nil];
}

@end

// ---- C Bridge entrypoints ----

void rt_ios_present_game_setup_blocking(const char *app_name,
                                        const char *game_id,
                                        const char *documents_dir) {
    if (![NSThread isMainThread]) return;
    // Wait cleanly if launched headless in background before a foreground UIWindowScene connects
    while (!p2_scene_bootstrap_window() || !p2_scene_bootstrap_window().rootViewController) {
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 1.0, true);
    }
    UIWindow *win = p2_scene_bootstrap_window();
    if (!win || !win.rootViewController) return;

    NSString *gidNS = (game_id && *game_id) ? [NSString stringWithUTF8String:game_id] : @"portal2";
    NSString *docsNS = (documents_dir && *documents_dir) ? [NSString stringWithUTF8String:documents_dir] : NSHomeDirectory();
    if (has_game_files_for(gidNS, [docsNS stringByAppendingPathComponent:@"game"]) &&
        has_linux_files_for(gidNS, [docsNS stringByAppendingPathComponent:@"linux"]) &&
        p2_elfprep_is_ready(gidNS.UTF8String, [docsNS stringByAppendingPathComponent:@"prep"].fileSystemRepresentation)) {
        // Finished downloading & prepping in the background while asleep — go straight into the game!
        return;
    }

    P2GameSetupViewController *vc = [P2GameSetupViewController new];
    vc.appName = (app_name && *app_name) ? [NSString stringWithUTF8String:app_name] : @"Portal 2";
    vc.gameID = gidNS;
    vc.documentsDir = docsNS;
    vc.blockingLaunchMode = YES;

    __block BOOL done = NO;
    vc.onReadyToLaunch = ^{ done = YES; };

    P2SetupNavController *nav = [[P2SetupNavController alloc] initWithRootViewController:vc];
    nav.modalPresentationStyle = UIModalPresentationFullScreen;
    nav.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;

    p2_scene_set_setup_orientation_override(YES);
    [win.rootViewController presentViewController:nav animated:NO completion:nil];
    while (!done) {
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.5, true);
    }
    p2_scene_set_setup_orientation_override(NO);
    [win.rootViewController dismissViewControllerAnimated:YES completion:nil];
    for (int i = 0; i < 8; ++i) {
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.04, true);
    }
}

void rt_ios_present_game_setup_from_settings(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIViewController *root = p2_scene_overlay_vc();
        if (!root) return;
        UIViewController *top = root;
        while (top.presentedViewController) top = top.presentedViewController;

        const rt_ios_game *game = rt_ios_current_game();
        const char *home = getenv("HOME");
        NSString *docs = home ? [[NSString stringWithUTF8String:home] stringByAppendingPathComponent:@"Documents"]
                              : [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];

        P2GameSetupViewController *vc = [P2GameSetupViewController new];
        vc.appName = !strcmp(game->name, "l4d2") ? @"Left 4 Dead 2"
                   : !strcmp(game->name, "hl2") ? @"Half-Life 2"
                   : !strcmp(game->name, "portal1") ? @"Portal" : @"Portal 2";
        vc.gameID = [NSString stringWithUTF8String:game->name];
        vc.documentsDir = docs;
        vc.blockingLaunchMode = NO;

        P2SetupNavController *nav = [[P2SetupNavController alloc] initWithRootViewController:vc];
        nav.modalPresentationStyle = UIModalPresentationPageSheet;
        nav.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
        p2_scene_set_setup_orientation_override(YES);
        [top presentViewController:nav animated:YES completion:nil];
    });
}
#endif
