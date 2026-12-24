// VCamRootListController.m -- Settings pane (PreferenceLoader)
//
// A convenience surface only. The companion app is the authoritative UI and can
// do everything this pane can plus media import and per-app selection. This
// pane exists so the common toggles are reachable from Settings without
// leaving whatever the user was doing.

#import <Preferences/PSListController.h>
#import <Preferences/PSSpecifier.h>
#import <UIKit/UIKit.h>

#import "../Shared/VCamConfig.h"
#import "../Shared/VCamHUDBridge.h"
#import "../Shared/VCamBootGuard.h"
#import "../Shared/VCamTypes.h"

@interface VCamRootListController : PSListController
@end

@implementation VCamRootListController

- (NSArray *)specifiers {
    if (!_specifiers) {
        _specifiers = [self loadSpecifiersFromPlistName:@"Root" target:self];
    }
    return _specifiers;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    [[VCamConfig shared] load];
}

// -- Preference bridging -------------------------------------------------
- (id)readPreferenceValue:(PSSpecifier *)specifier {
    NSString *key = specifier.properties[@"key"] ?: specifier.identifier;
    if (!key) return specifier.properties[@"default"];

    id value = [[VCamConfig shared] objectForKey:key];
    return value ?: specifier.properties[@"default"];
}

- (void)setPreferenceValue:(id)value specifier:(PSSpecifier *)specifier {
    NSString *key = specifier.properties[@"key"] ?: specifier.identifier;
    if (!key) return;

    VCamConfig *cfg = [VCamConfig shared];
    [cfg setObject:value forKey:key];
    [cfg commit];   // writes the plist, republishes shared state, notifies

    // Media and audio paths need the daemon to reopen its reader.
    if ([key isEqualToString:@kVCamPrefSourcePath] ||
        [key isEqualToString:@kVCamPrefAudioPath]) {
        vcam_notify_post(kVCamNotifyMediaChanged);
    }

    // HUD visibility is a live request, not just a stored flag.
    if ([key isEqualToString:@kVCamPrefHUDEnabled]) {
        [[VCamHUDBridge shared] requestHUDVisible:[value boolValue]];
    }
}

// -- Actions -------------------------------------------------------------
- (void)checkHUD {
    __weak typeof(self) weakSelf = self;
    [[VCamHUDBridge shared] probeWithCompletion:^(VCamHUDAvailability a) {
        NSString *message;
        switch (a) {
            case VCamHUDAvailabilityAvailable:
                message = @"桌面悬浮球已安装并响应正常。";
                break;
            case VCamHUDAvailabilityUnavailable:
                message = @"悬浮球没有响应。完整功能都在「虚拟摄像头」App 里，打开 App 即可控制。";
                break;
            default:
                message = @"无法确定悬浮球状态。";
                break;
        }
        [weakSelf alert:@"悬浮球状态" message:message];
    }];
}

- (void)clearKillSwitch {
    if (!vcam_bootguard_is_killed()) {
        [self alert:@"防卡死开关"
            message:@"防卡死开关当前未触发，无需解除。"];
        return;
    }

    UIAlertController *a = [UIAlertController
        alertControllerWithTitle:@"解除防卡死开关"
                         message:@"解除后下次启动会重新注入摄像头进程。请确认导致崩溃的原因已排除再解除。"
                  preferredStyle:UIAlertControllerStyleAlert];

    [a addAction:[UIAlertAction actionWithTitle:@"取消"
                                          style:UIAlertActionStyleCancel
                                        handler:nil]];

    __weak typeof(self) weakSelf = self;
    [a addAction:[UIAlertAction actionWithTitle:@"解除"
                                          style:UIAlertActionStyleDestructive
                                        handler:^(UIAlertAction *x) {
        vcam_bootguard_clear_killed();
        [weakSelf alert:@"完成"
                message:@"防卡死开关已解除，注销或重启后生效。"];
    }]];

    [self presentViewController:a animated:YES completion:nil];
}

- (void)openApp {
    // PreferenceLoader bundles live inside Preferences, which cannot use
    // UIApplication openURL directly, so go through the shared-application
    // workspace the same way other Settings panes do.
    Class ws = NSClassFromString(@"LSApplicationWorkspace");
    if (ws) {
        id workspace = [ws performSelector:@selector(defaultWorkspace)];
        SEL open = NSSelectorFromString(@"openApplicationWithBundleID:");
        if ([workspace respondsToSelector:open]) {
            #pragma clang diagnostic push
            #pragma clang diagnostic ignored "-Warc-performSelector-leaks"
            [workspace performSelector:open
                            withObject:@"com.yiffysec.wambamvcam.app"];
            #pragma clang diagnostic pop
            return;
        }
    }
    [self alert:@"打开 App"
        message:@"请从主屏幕打开「虚拟摄像头」，在 App 里选择素材、勾选 App 和调整全部设置。"];
}

- (void)alert:(NSString *)title message:(NSString *)message {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIAlertController *a = [UIAlertController
            alertControllerWithTitle:title message:message
                      preferredStyle:UIAlertControllerStyleAlert];
        [a addAction:[UIAlertAction actionWithTitle:@"好"
                                              style:UIAlertActionStyleDefault
                                            handler:nil]];
        [self presentViewController:a animated:YES completion:nil];
    });
}

@end
