// Native UIKit Page-Sheet Settings Drawer modeled on nxnative/GameMenu & DmSettings.m.
#include <TargetConditionals.h>
#if TARGET_OS_IPHONE
#import "p2_settings_sheet.h"
#import "p2_game_setup.h"
#import "p2_layout.h"
#import "p2_haptics.h"
#import "p2_savestates_view.h"
#import "l4d2_lan_mp.h"
#include "game_ios.h"
#include "gyro_ios.h"
#include "metal_ios.h"
#include <math.h>
#include <string.h>

enum {
    P2SecActions = 0,
    P2SecDisplay = 1,
    P2SecControls = 2,
    P2SecSystem = 3,
    P2SecCount = 4,
};

@interface P2SettingsSheetVC : UITableViewController <UIAdaptivePresentationControllerDelegate>
@end

@implementation P2SettingsSheetVC

static BOOL is_l4d2_game(void) {
    return rt_ios_current_game()->layout == RT_IOS_LAYOUT_L4D2;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    BOOL l4d2 = is_l4d2_game();
    self.title = l4d2 ? @"Left 4 Dead 2 · Safe Room" : @"Portal 2 · Aperture OS";
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 52.0;
    self.view.tintColor = l4d2
        ? [UIColor colorWithRed:0.88 green:0.18 blue:0.18 alpha:1.0]
        : [UIColor colorWithRed:0.0 green:0.65 blue:1.0 alpha:1.0];
    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone
                                                      target:self
                                                      action:@selector(closeSheet)];
}

- (void)closeSheet {
    [self dismissViewControllerAnimated:YES completion:^{
        p2_controls_set_settings_open(NO);
    }];
}

- (void)presentationControllerDidDismiss:(UIPresentationController *)controller {
    (void)controller;
    p2_controls_set_settings_open(NO);
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    (void)tableView;
    return P2SecCount;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    (void)tableView;
    switch (section) {
        case P2SecActions:  return @"Quick Actions";
        case P2SecDisplay:  return @"Display & iPhone Duo Layout";
        case P2SecControls: return @"Controls, Gyro & Haptics";
        case P2SecSystem:   return @"Runtime Telemetry";
        default:            return nil;
    }
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    (void)tableView;
    switch (section) {
        case P2SecActions:  return 5;
        case P2SecDisplay:  return p2_viewport_custom_get() ? 7 : 4;
        case P2SecControls: return 7;
        case P2SecSystem:   return 1;
        default:            return 0;
    }
}

static UITableViewCell *make_slider_cell(NSString *title, NSString *valueText,
                                         float minVal, float maxVal, float value,
                                         NSInteger tag, id target, SEL action) {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    cell.selectionStyle = UITableViewCellSelectionStyleNone;

    UILabel *titleLbl = [UILabel new];
    titleLbl.text = title;
    titleLbl.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    titleLbl.translatesAutoresizingMaskIntoConstraints = NO;

    UILabel *valLbl = [UILabel new];
    valLbl.text = valueText;
    valLbl.tag = 900 + tag;
    valLbl.font = [UIFont monospacedDigitSystemFontOfSize:14.0 weight:UIFontWeightSemibold];
    valLbl.textColor = UIColor.secondaryLabelColor;
    valLbl.textAlignment = NSTextAlignmentRight;
    valLbl.translatesAutoresizingMaskIntoConstraints = NO;

    UISlider *slider = [UISlider new];
    slider.minimumValue = minVal;
    slider.maximumValue = maxVal;
    slider.value = value;
    slider.tag = tag;
    slider.continuous = YES;
    slider.translatesAutoresizingMaskIntoConstraints = NO;
    [slider addTarget:target action:action forControlEvents:UIControlEventValueChanged];

    UIView *cv = cell.contentView;
    [cv addSubview:titleLbl];
    [cv addSubview:valLbl];
    [cv addSubview:slider];

    [NSLayoutConstraint activateConstraints:@[
        [titleLbl.leadingAnchor constraintEqualToAnchor:cv.layoutMarginsGuide.leadingAnchor],
        [titleLbl.topAnchor constraintEqualToAnchor:cv.topAnchor constant:10.0],
        [valLbl.trailingAnchor constraintEqualToAnchor:cv.layoutMarginsGuide.trailingAnchor],
        [valLbl.centerYAnchor constraintEqualToAnchor:titleLbl.centerYAnchor],
        [valLbl.leadingAnchor constraintGreaterThanOrEqualToAnchor:titleLbl.trailingAnchor constant:8.0],
        [slider.leadingAnchor constraintEqualToAnchor:cv.layoutMarginsGuide.leadingAnchor],
        [slider.trailingAnchor constraintEqualToAnchor:cv.layoutMarginsGuide.trailingAnchor],
        [slider.topAnchor constraintEqualToAnchor:titleLbl.bottomAnchor constant:4.0],
        [slider.bottomAnchor constraintEqualToAnchor:cv.bottomAnchor constant:-10.0],
    ]];
    return cell;
}

static UITableViewCell *make_switch_cell(NSString *title, NSString *_Nullable detail,
                                         BOOL on, BOOL enabled, NSInteger tag, id target, SEL action) {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    cell.textLabel.text = title;
    cell.detailTextLabel.text = detail;
    cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
    cell.detailTextLabel.numberOfLines = 0;

    UISwitch *sw = [UISwitch new];
    sw.on = on;
    sw.enabled = enabled;
    sw.tag = tag;
    [sw addTarget:target action:action forControlEvents:UIControlEventValueChanged];
    cell.accessoryView = sw;
    return cell;
}

static UITableViewCell *make_segment_cell(NSString *title, NSArray<NSString *> *items,
                                          NSInteger selected, NSInteger tag, id target, SEL action) {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    cell.selectionStyle = UITableViewCellSelectionStyleNone;

    UILabel *lbl = [UILabel new];
    lbl.text = title;
    lbl.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    lbl.translatesAutoresizingMaskIntoConstraints = NO;

    UISegmentedControl *seg = [[UISegmentedControl alloc] initWithItems:items];
    seg.selectedSegmentIndex = selected;
    seg.tag = tag;
    seg.translatesAutoresizingMaskIntoConstraints = NO;
    [seg addTarget:target action:action forControlEvents:UIControlEventValueChanged];

    UIView *cv = cell.contentView;
    [cv addSubview:lbl];
    [cv addSubview:seg];

    [NSLayoutConstraint activateConstraints:@[
        [lbl.leadingAnchor constraintEqualToAnchor:cv.layoutMarginsGuide.leadingAnchor],
        [lbl.topAnchor constraintEqualToAnchor:cv.topAnchor constant:10.0],
        [seg.leadingAnchor constraintEqualToAnchor:cv.layoutMarginsGuide.leadingAnchor],
        [seg.trailingAnchor constraintEqualToAnchor:cv.layoutMarginsGuide.trailingAnchor],
        [seg.topAnchor constraintEqualToAnchor:lbl.bottomAnchor constant:8.0],
        [seg.bottomAnchor constraintEqualToAnchor:cv.bottomAnchor constant:-10.0],
    ]];
    return cell;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    (void)tableView;
    NSInteger sec = indexPath.section;
    NSInteger row = indexPath.row;

    if (sec == P2SecActions) {
        BOOL l4d2 = is_l4d2_game();
        if (l4d2) {
            UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
            cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
            if (row == 0) {
                cell.textLabel.text = @"Local Multiplayer (Squad)";
                int nearby = l4d2_lan_nearby_count();
                if (l4d2_lan_is_hosting()) {
                    cell.detailTextLabel.text = @"Hosting live LAN game — tap to manage or share QR";
                } else if (nearby > 0) {
                    cell.detailTextLabel.text = [NSString stringWithFormat:@"%d nearby friend %s on Wi-Fi — tap to join",
                                                 nearby, nearby == 1 ? "game" : "games"];
                } else {
                    cell.detailTextLabel.text = @"Host any campaign or join friends next to you";
                }
                cell.imageView.image = [UIImage systemImageNamed:@"person.3.fill"];
                cell.imageView.tintColor = [UIColor colorWithRed:0.16 green:0.78 blue:0.42 alpha:1.0];
            } else if (row == 1) {
                cell.textLabel.text = @"Quick Play · Dead Center (Solo)";
                cell.detailTextLabel.text = @"Jump straight into Hotel (c1m1_hotel) with bots";
                cell.imageView.image = [UIImage systemImageNamed:@"play.circle.fill"];
                cell.imageView.tintColor = [UIColor colorWithRed:0.88 green:0.18 blue:0.18 alpha:1.0];
            } else if (row == 2) {
                cell.textLabel.text = @"Toggle Pause Menu";
                cell.imageView.image = [UIImage systemImageNamed:@"pause.circle.fill"];
            } else if (row == 3) {
                cell.textLabel.text = @"Disconnect to Main Menu";
                cell.imageView.image = [UIImage systemImageNamed:@"rectangle.portrait.and.arrow.right"];
                cell.imageView.tintColor = [UIColor colorWithRed:0.96 green:0.62 blue:0.04 alpha:1.0];
            } else {
                cell.textLabel.text = @"Game Data & Steam Import";
                cell.imageView.image = [UIImage systemImageNamed:@"arrow.down.circle.fill"];
                cell.imageView.tintColor = [UIColor colorWithRed:0.10 green:0.64 blue:1.0 alpha:1.0];
            }
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
            return cell;
        }
        UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
        if (row == 0) {
            cell.textLabel.text = @"Save States";
            cell.imageView.image = [UIImage systemImageNamed:@"square.stack.3d.up.fill"];
            cell.imageView.tintColor = [UIColor colorWithRed:0.0 green:0.65 blue:1.0 alpha:1.0];
        } else if (row == 1) {
            cell.textLabel.text = @"Quick Save (F6)";
            cell.imageView.image = [UIImage systemImageNamed:@"arrow.down.doc.fill"];
            cell.imageView.tintColor = [UIColor colorWithRed:0.0 green:0.65 blue:1.0 alpha:1.0];
        } else if (row == 2) {
            cell.textLabel.text = @"Quick Load (F9)";
            cell.imageView.image = [UIImage systemImageNamed:@"arrow.clockwise.circle.fill"];
            cell.imageView.tintColor = [UIColor colorWithRed:1.0 green:0.48 blue:0.02 alpha:1.0];
        } else if (row == 3) {
            cell.textLabel.text = @"Toggle Portal 2 Pause Menu";
            cell.imageView.image = [UIImage systemImageNamed:@"pause.circle.fill"];
        } else {
            cell.textLabel.text = @"Game Data & Steam Import";
            cell.imageView.image = [UIImage systemImageNamed:@"arrow.down.circle.fill"];
            cell.imageView.tintColor = [UIColor colorWithRed:0.10 green:0.64 blue:1.0 alpha:1.0];
        }
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        return cell;
    }

    if (sec == P2SecDisplay) {
        if (row == 0) {
            const char *rot = p2_rotation_get();
            NSInteger idx = !strcmp(rot, "landscape") ? 1 : !strcmp(rot, "portrait") ? 2 : 0;
            return make_segment_cell(@"Orientation (DM_ROTATION)", @[@"Auto", @"Landscape", @"Portrait"],
                                     idx, 100, self, @selector(segmentChanged:));
        }
        if (row == 1) {
            return make_switch_cell(@"FPS Counter HUD", @"Corner readout with Metal / GL badge",
                                    p2_controls_fps_visible(), YES, 200, self, @selector(switchChanged:));
        }
        if (row == 2) {
            BOOL avail = p2_metal_hud_available() != 0;
            return make_switch_cell(@"Metal Performance HUD",
                                    avail ? @"Apple GPU frame time & memory overlay" : @"Available when rendering via Metal",
                                    avail && p2_metal_hud_enabled() != 0, avail, 201, self, @selector(switchChanged:));
        }
        if (row == 3) {
            return make_switch_cell(@"Custom Landscape Viewport",
                                    @"Scale & offset landscape picture clear of thumbs",
                                    p2_viewport_custom_get(), YES, 202, self, @selector(switchChanged:));
        }
        if (row == 4) {
            CGFloat sc = p2_viewport_scale_get();
            return make_slider_cell(@"Viewport Scale", [NSString stringWithFormat:@"%.0f%%", sc * 100.0],
                                    0.60f, 1.00f, (float)sc, 300, self, @selector(sliderChanged:));
        }
        if (row == 5) {
            CGFloat vx = p2_viewport_x_get();
            return make_slider_cell(@"Horizontal Offset", [NSString stringWithFormat:@"%+.0f%%", vx * 100.0],
                                    -1.0f, 1.0f, (float)vx, 301, self, @selector(sliderChanged:));
        }
        CGFloat vy = p2_viewport_y_get();
        return make_slider_cell(@"Vertical Offset", [NSString stringWithFormat:@"%+.0f%%", vy * 100.0],
                                -1.0f, 1.0f, (float)vy, 302, self, @selector(sliderChanged:));
    }

    if (sec == P2SecControls) {
        if (row == 0) {
            return make_segment_cell(@"Right-Half Aim Mode", @[@"Swipe Look", @"Virtual Stick"],
                                     p2_controls_trackpad_mode() ? 0 : 1, 101, self, @selector(segmentChanged:));
        }
        if (row == 1) {
            float spd = p2_controls_look_speed();
            return make_slider_cell(@"Look Sensitivity", [NSString stringWithFormat:@"%.2f×", spd],
                                    0.4f, 3.0f, spd, 303, self, @selector(sliderChanged:));
        }
        if (row == 2) {
            BOOL hw = p2_gyro_hardware_available() != 0;
            return make_switch_cell(@"Gyro Aiming (100 Hz)",
                                    hw ? @"View-aligned CoreMotion wrist aiming" : @"Motion sensors unavailable on simulator",
                                    hw && p2_gyro_is_enabled() != 0, hw, 203, self, @selector(switchChanged:));
        }
        if (row == 3) {
            float gspd = p2_gyro_speed_get();
            return make_slider_cell(@"Gyro Sensitivity", [NSString stringWithFormat:@"%.2f×", gspd],
                                    0.4f, 2.5f, gspd, 304, self, @selector(sliderChanged:));
        }
        if (row == 4) {
            BOOL l4d2 = is_l4d2_game();
            return make_switch_cell(l4d2 ? @"Tactical CoreHaptics" : @"Portal CoreHaptics",
                                    p2_haptics_supported()
                                        ? (l4d2 ? @"Distinct weapon fire & shove tactile impulses" : @"Distinct Blue & Orange portal fire impulses")
                                        : @"Taptic fallback",
                                    p2_haptics_enabled(), YES, 205, self, @selector(switchChanged:));
        }
        if (row == 5) {
            BOOL l4d2 = is_l4d2_game();
            return make_switch_cell(@"Tutorial Hints",
                                    l4d2 ? @"Show Left 4 Dead 2 Game Instructor prompts (off by default for touch)"
                                         : @"Show Portal 2 Game Instructor prompts (off by default for touch)",
                                    p2_controls_game_instructor(), YES, 206, self, @selector(switchChanged:));
        }
        return make_segment_cell(@"Virtual Gamepad", @[@"Auto", @"Always", @"Hidden"],
                                 p2_controls_visibility_mode(), 102, self, @selector(segmentChanged:));
    }

    // System status
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    cell.textLabel.font = [UIFont monospacedSystemFontOfSize:12.0 weight:UIFontWeightRegular];
    cell.textLabel.textColor = UIColor.secondaryLabelColor;
    cell.textLabel.numberOfLines = 0;
    cell.textLabel.text = p2_controls_status_summary();
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section != P2SecActions) return;
    NSInteger row = indexPath.row;
    BOOL l4d2 = is_l4d2_game();
    UIViewController *presenter = self.presentingViewController;
    [self dismissViewControllerAnimated:YES completion:^{
        p2_controls_set_settings_open(NO);
        if (l4d2) {
            if (row == 0) l4d2_lan_present(presenter);
            else if (row == 1) l4d2_lan_quick_solo_dead_center();
            else if (row == 2) p2_controls_trigger_pause();
            else if (row == 3) l4d2_lan_disconnect();
            else rt_ios_present_game_setup_from_settings();
        } else {
            if (row == 0) p2_savestates_present(NO);
            else if (row == 1) p2_controls_trigger_quicksave();
            else if (row == 2) p2_controls_trigger_quickload();
            else if (row == 3) p2_controls_trigger_pause();
            else rt_ios_present_game_setup_from_settings();
        }
    }];
}

- (void)segmentChanged:(UISegmentedControl *)seg {
    p2_haptics_click(0.35f);
    if (seg.tag == 100) {
        static const char *const modes[3] = {"auto", "landscape", "portrait"};
        NSInteger idx = MAX(0, MIN(2, seg.selectedSegmentIndex));
        p2_rotation_set(modes[idx]);
    } else if (seg.tag == 101) {
        p2_controls_set_trackpad_mode(seg.selectedSegmentIndex == 0);
    } else if (seg.tag == 102) {
        p2_controls_set_visibility_mode(seg.selectedSegmentIndex);
    }
    [self.tableView reloadSections:[NSIndexSet indexSetWithIndex:P2SecSystem] withRowAnimation:UITableViewRowAnimationNone];
}

- (void)switchChanged:(UISwitch *)sw {
    p2_haptics_click(0.4f);
    switch (sw.tag) {
        case 200: p2_controls_set_fps_visible(sw.on); break;
        case 201: p2_metal_set_hud_enabled(sw.on ? 1 : 0); break;
        case 202:
            p2_viewport_set(sw.on, p2_viewport_scale_get(), p2_viewport_x_get(), p2_viewport_y_get());
            [self.tableView reloadSections:[NSIndexSet indexSetWithIndex:P2SecDisplay]
                          withRowAnimation:UITableViewRowAnimationAutomatic];
            break;
        case 203: p2_gyro_set_enabled(sw.on ? 1 : 0); break;
        case 205: p2_haptics_set_enabled(sw.on); break;
        case 206: p2_controls_set_game_instructor(sw.on); break;
        default: break;
    }
}

- (void)sliderChanged:(UISlider *)slider {
    UILabel *valLbl = (UILabel *)[slider.superview viewWithTag:900 + slider.tag];
    switch (slider.tag) {
        case 300:
            p2_viewport_set(YES, slider.value, p2_viewport_x_get(), p2_viewport_y_get());
            if (valLbl) valLbl.text = [NSString stringWithFormat:@"%.0f%%", slider.value * 100.0f];
            break;
        case 301:
            p2_viewport_set(YES, p2_viewport_scale_get(), slider.value, p2_viewport_y_get());
            if (valLbl) valLbl.text = [NSString stringWithFormat:@"%+.0f%%", slider.value * 100.0f];
            break;
        case 302:
            p2_viewport_set(YES, p2_viewport_scale_get(), p2_viewport_x_get(), slider.value);
            if (valLbl) valLbl.text = [NSString stringWithFormat:@"%+.0f%%", slider.value * 100.0f];
            break;
        case 303:
            p2_controls_set_look_speed(slider.value);
            if (valLbl) valLbl.text = [NSString stringWithFormat:@"%.2f×", slider.value];
            break;
        case 304:
            p2_gyro_speed_set(slider.value);
            if (valLbl) valLbl.text = [NSString stringWithFormat:@"%.2f×", slider.value];
            break;
        default: break;
    }
}

@end

@interface P2SettingsNavController : UINavigationController
@end

@implementation P2SettingsNavController
- (UIInterfaceOrientationMask)supportedInterfaceOrientations {
    if (self.presentingViewController) {
        return self.presentingViewController.supportedInterfaceOrientations;
    }
    return UIInterfaceOrientationMaskAllButUpsideDown;
}
@end

void p2_settings_present(UIViewController *presenter) {
    if (!presenter || !presenter.view.window || presenter.presentedViewController) return;
    P2SettingsSheetVC *vc = [[P2SettingsSheetVC alloc] initWithStyle:UITableViewStyleInsetGrouped];
    P2SettingsNavController *nav = [[P2SettingsNavController alloc] initWithRootViewController:vc];
    nav.modalPresentationStyle = UIModalPresentationPageSheet;
    nav.preferredContentSize = CGSizeMake(440.0, 560.0);
    if (nav.sheetPresentationController) {
        nav.sheetPresentationController.detents = @[
            UISheetPresentationControllerDetent.mediumDetent,
            UISheetPresentationControllerDetent.largeDetent,
        ];
        nav.sheetPresentationController.prefersGrabberVisible = YES;
        if (presenter.view.bounds.size.height < 720.0) {
            nav.sheetPresentationController.selectedDetentIdentifier = UISheetPresentationControllerDetentIdentifierLarge;
        }
    }
    nav.presentationController.delegate = vc;
    p2_controls_set_settings_open(YES);
    [presenter presentViewController:nav animated:YES completion:nil];
}
#endif
