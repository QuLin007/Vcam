// VCamMainViewController.m -- Companion app root control surface
#import "VCamMainViewController.h"
#import "VCamPerAppViewController.h"
#import "VCamDiagnosticsViewController.h"
#import "../Shared/VCamDiagnostics.h"
#import "../Shared/VCamConfig.h"
#import "../Shared/VCamHUDBridge.h"
#import "../Shared/VCamBootGuard.h"
#import "../Shared/VCamTypes.h"
#import "../Shared/VCamPaths.h"

#import <PhotosUI/PhotosUI.h>
#import <AVFoundation/AVFoundation.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

#include <spawn.h>
#include <unistd.h>
#include <sys/wait.h>

extern char **environ;

// -- Row model ------------------------------------------------------------
typedef NS_ENUM(NSInteger, VCamRowKind) {
    VCamRowSwitch,
    VCamRowSegment,
    VCamRowSlider,
    VCamRowDisclosure,
    VCamRowButton,
    VCamRowValue,
};

@interface VCamRow : NSObject
@property (nonatomic, assign) VCamRowKind kind;
@property (nonatomic, copy)   NSString   *title;
@property (nonatomic, copy)   NSString   *subtitle;
@property (nonatomic, copy)   NSArray    *segmentTitles;
@property (nonatomic, copy)   NSArray<NSNumber *> *segmentValues;
@property (nonatomic, assign) float       minValue;
@property (nonatomic, assign) float       maxValue;
@property (nonatomic, assign) BOOL        destructive;
@property (nonatomic, copy)   id        (^get)(void);
@property (nonatomic, copy)   void      (^set)(id value);
@property (nonatomic, copy)   void      (^action)(void);

+ (VCamRow *)switchRow:(NSString *)title
              subtitle:(NSString *)subtitle
                   get:(BOOL (^)(void))get
                   set:(void (^)(BOOL))set;

+ (VCamRow *)segmentRow:(NSString *)title
                 titles:(NSArray *)titles
                 values:(NSArray<NSNumber *> *)values
                    get:(NSInteger (^)(void))get
                    set:(void (^)(NSInteger))set;

+ (VCamRow *)sliderRow:(NSString *)title
                   min:(float)mn
                   max:(float)mx
                   get:(float (^)(void))get
                   set:(void (^)(float))set;

+ (VCamRow *)buttonRow:(NSString *)title
           destructive:(BOOL)destructive
                action:(void (^)(void))action;

+ (VCamRow *)disclosureRow:(NSString *)title
                     value:(NSString * (^)(void))value
                    action:(void (^)(void))action;

+ (VCamRow *)valueRow:(NSString *)title value:(NSString * (^)(void))value;
@end

@implementation VCamRow

+ (VCamRow *)switchRow:(NSString *)title
              subtitle:(NSString *)subtitle
                   get:(BOOL (^)(void))get
                   set:(void (^)(BOOL))set {
    VCamRow *r = [VCamRow new];
    r.kind = VCamRowSwitch;
    r.title = title;
    r.subtitle = subtitle;
    r.get = ^id { return @(get()); };
    r.set = ^(id v) { set([v boolValue]); };
    return r;
}

+ (VCamRow *)segmentRow:(NSString *)title
                 titles:(NSArray *)titles
                 values:(NSArray<NSNumber *> *)values
                    get:(NSInteger (^)(void))get
                    set:(void (^)(NSInteger))set {
    VCamRow *r = [VCamRow new];
    r.kind = VCamRowSegment;
    r.title = title;
    r.segmentTitles = titles;
    r.segmentValues = values;
    r.get = ^id { return @(get()); };
    r.set = ^(id v) { set([v integerValue]); };
    return r;
}

+ (VCamRow *)sliderRow:(NSString *)title
                   min:(float)mn
                   max:(float)mx
                   get:(float (^)(void))get
                   set:(void (^)(float))set {
    VCamRow *r = [VCamRow new];
    r.kind = VCamRowSlider;
    r.title = title;
    r.minValue = mn;
    r.maxValue = mx;
    r.get = ^id { return @(get()); };
    r.set = ^(id v) { set([v floatValue]); };
    return r;
}

+ (VCamRow *)buttonRow:(NSString *)title
           destructive:(BOOL)destructive
                action:(void (^)(void))action {
    VCamRow *r = [VCamRow new];
    r.kind = VCamRowButton;
    r.title = title;
    r.destructive = destructive;
    r.action = action;
    return r;
}

+ (VCamRow *)disclosureRow:(NSString *)title
                     value:(NSString * (^)(void))value
                    action:(void (^)(void))action {
    VCamRow *r = [VCamRow new];
    r.kind = VCamRowDisclosure;
    r.title = title;
    r.get = ^id { return value ? value() : nil; };
    r.action = action;
    return r;
}

+ (VCamRow *)valueRow:(NSString *)title value:(NSString * (^)(void))value {
    VCamRow *r = [VCamRow new];
    r.kind = VCamRowValue;
    r.title = title;
    r.get = ^id { return value ? value() : nil; };
    return r;
}

@end

// -- Section model --------------------------------------------------------
@interface VCamSection : NSObject
@property (nonatomic, copy) NSString *header;
@property (nonatomic, copy) NSString *footer;
@property (nonatomic, copy) NSArray<VCamRow *> *rows;

+ (VCamSection *)header:(NSString *)h footer:(NSString *)f rows:(NSArray *)rows;
@end

@implementation VCamSection
+ (VCamSection *)header:(NSString *)h footer:(NSString *)f rows:(NSArray *)rows {
    VCamSection *s = [VCamSection new];
    s.header = h; s.footer = f; s.rows = rows;
    return s;
}
@end

// -- View controller ------------------------------------------------------
@interface VCamMainViewController () <PHPickerViewControllerDelegate,
                                       UIDocumentPickerDelegate>
@property (nonatomic, copy) NSArray<VCamSection *> *sections;
@property (nonatomic, assign) BOOL pickingAudio;
@property (nonatomic, assign) BOOL importInFlight;   // Media row shows "Importing…"
@property (nonatomic, strong) UIView *bannerView;
@property (nonatomic, strong) UILabel *bannerLabel;

- (BOOL)spawnKillall:(const char *)processName;
- (void)alert:(NSString *)title message:(NSString *)message;
@end

@implementation VCamMainViewController {
    int _configToken;
}

- (instancetype)init {
    return [super initWithStyle:UITableViewStyleInsetGrouped];
}

- (void)viewDidLoad {
    [super viewDidLoad];

    self.title = @"虚拟摄像头";
    self.navigationController.navigationBar.prefersLargeTitles = YES;

    [[VCamConfig shared] load];

    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemRefresh
                                                      target:self
                                                      action:@selector(reloadEverything)];

    [self buildBanner];
    [self rebuildSections];

    // React to changes made from the HUD or from Settings.
    __weak typeof(self) weakSelf = self;
    _configToken = vcam_notify_observe(kVCamNotifyConfigChanged,
                                        dispatch_get_main_queue(), ^{
        [[VCamConfig shared] reload];
        [weakSelf rebuildSections];
    });

    [self probeHUD];
}

- (void)dealloc {
    vcam_notify_cancel(_configToken);
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [[VCamConfig shared] reload];
    [self rebuildSections];
    [self probeHUD];
}

- (void)reloadEverything {
    [[VCamConfig shared] reload];
    [self rebuildSections];
    [self probeHUD];
}

// -- HUD availability banner --------------------------------------------
- (void)buildBanner {
    self.bannerView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 0, 0)];
    self.bannerView.backgroundColor =
        [[UIColor systemOrangeColor] colorWithAlphaComponent:0.14];

    self.bannerLabel = [[UILabel alloc] init];
    self.bannerLabel.numberOfLines = 0;
    self.bannerLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
    self.bannerLabel.textColor = [UIColor labelColor];
    self.bannerLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [self.bannerView addSubview:self.bannerLabel];

    UILayoutGuide *g = self.bannerView.layoutMarginsGuide;
    [NSLayoutConstraint activateConstraints:@[
        [self.bannerLabel.leadingAnchor  constraintEqualToAnchor:g.leadingAnchor],
        [self.bannerLabel.trailingAnchor constraintEqualToAnchor:g.trailingAnchor],
        [self.bannerLabel.topAnchor      constraintEqualToAnchor:g.topAnchor
                                                         constant:8],
        [self.bannerLabel.bottomAnchor   constraintEqualToAnchor:g.bottomAnchor
                                                         constant:-8],
    ]];
}

- (void)probeHUD {
    __weak typeof(self) weakSelf = self;
    [[VCamHUDBridge shared] probeWithCompletion:^(VCamHUDAvailability a) {
        [weakSelf applyHUDAvailability:a];
    }];
}

- (void)applyHUDAvailability:(VCamHUDAvailability)a {
    NSString *text = [VCamHUDBridge shared].statusDescription;

    if (a == VCamHUDAvailabilityAvailable || !text) {
        self.tableView.tableHeaderView = nil;
    } else {
        self.bannerLabel.text = text;
        CGFloat width = self.tableView.bounds.size.width ?: UIScreen.mainScreen.bounds.size.width;
        CGSize fit = [self.bannerView systemLayoutSizeFittingSize:CGSizeMake(width, 0)
                                   withHorizontalFittingPriority:UILayoutPriorityRequired
                                         verticalFittingPriority:UILayoutPriorityFittingSizeLevel];
        self.bannerView.frame = CGRectMake(0, 0, width, MAX(fit.height, 52));
        self.tableView.tableHeaderView = self.bannerView;
    }

    [self rebuildSections];
}

// -- Section construction ------------------------------------------------
- (void)rebuildSections {
    VCamConfig *cfg = [VCamConfig shared];
    VCamHUDBridge *hud = [VCamHUDBridge shared];
    __weak typeof(self) weakSelf = self;

    NSMutableArray<VCamSection *> *s = [NSMutableArray array];

    // ---- Master -------------------------------------------------------
    [s addObject:[VCamSection
        header:@"虚拟摄像头"
        footer:@"开启后，所有 App 获取的摄像头画面都会替换成你选择的视频或图片。"
                "暂停可切回真实摄像头，设置不会丢失。"
          rows:@[
        [VCamRow switchRow:@"启用虚拟摄像头"
                  subtitle:nil
                       get:^BOOL { return cfg.enabled; }
                       set:^(BOOL v) {
                           cfg.enabled = v;
                           if (v) cfg.paused = NO;
                           [weakSelf rebuildSections];
                       }],
        [VCamRow switchRow:@"暂停（切回真实摄像头）"
                  subtitle:nil
                       get:^BOOL { return cfg.paused; }
                       set:^(BOOL v) { cfg.paused = v; [weakSelf rebuildSections]; }],
        [VCamRow valueRow:@"状态" value:^NSString * {
            if (!cfg.enabled)             return @"关闭";
            if (cfg.paused)               return @"已暂停";
            if (cfg.sourceType == VCamSourceNone) return @"未选择素材";

            // "Active" is a claim about the daemon, so check the daemon rather
            // than our own config. Frames flowing with none replaced is the one
            // symptom common to every way substitution silently fails.
            VCamDiagnostics d;
            vcam_diag_read(&d);
            uint64_t seen      = atomic_load(&d.framesSeen);
            uint64_t delivered = atomic_load(&d.framesReplaced) +
                                 atomic_load(&d.framesDriven);
            uint32_t pid       = atomic_load(&d.daemonPid);

            if (pid == 0)                 return @"进程未注入";
            if (seen > 0 && delivered == 0) return @"未在替换";
            if (delivered > 0)            return @"工作中";
            return @"等待摄像头";
        }],
        [VCamRow disclosureRow:@"诊断"
                         value:^NSString * {
            VCamDiagnostics d;
            vcam_diag_read(&d);
            uint32_t tier = atomic_load(&d.activeTier);
            if (atomic_load(&d.daemonPid) == 0) return @"进程未运行";
            return tier == VCamTierSinkHooks
                     ? nil
                     : [NSString stringWithFormat:@"层级 %u", tier];
        }
                        action:^{
            [weakSelf.navigationController
                pushViewController:[[VCamDiagnosticsViewController alloc] init]
                          animated:YES];
        }],
    ]]];

    // ---- Media --------------------------------------------------------
    NSString *mediaFooter =
        @"视频以 30fps 循环播放；图片作为静态画面输出。"
         "素材会复制到插件自己的目录，导入后从相册删除也没关系。";

    [s addObject:[VCamSection header:@"素材来源" footer:mediaFooter rows:@[
        [VCamRow disclosureRow:@"选择视频或图片"
                         value:^NSString * {
            if (weakSelf.importInFlight) return @"导入中…";
            NSString *p = cfg.sourcePath;
            if (!p.length) return @"无";
            return p.lastPathComponent;
        }
                        action:^{
            if (weakSelf.importInFlight) return;   // ignore taps mid-import
            [weakSelf presentMediaPicker];
        }],
        [VCamRow disclosureRow:@"从文件导入"
                         value:nil
                        action:^{ [weakSelf presentDocumentPickerForAudio:NO]; }],
        [VCamRow valueRow:@"识别类型" value:^NSString * {
            switch (cfg.sourceType) {
                case VCamSourceVideo: return @"视频";
                case VCamSourcePhoto: return @"图片";
                default:              return @"—";
            }
        }],
        [VCamRow buttonRow:@"清除素材"
               destructive:YES
                    action:^{ [weakSelf clearMedia]; }],
    ]]];

    // ---- Geometry -----------------------------------------------------
    [s addObject:[VCamSection
        header:@"画面调整"
        footer:@"「填充」会裁切素材铺满摄像头比例，不出现黑边；「适应」则保留完整画面加黑边。"
                "旋转在适配前生效，横屏素材在竖屏摄像头上建议用 90° 或 270°。"
          rows:@[
        [VCamRow segmentRow:@"适配模式"
                     titles:@[@"填充", @"适应", @"拉伸"]
                     values:@[@(VCamFitFill), @(VCamFitFit), @(VCamFitStretch)]
                        get:^NSInteger { return cfg.fitMode; }
                        set:^(NSInteger v) { cfg.fitMode = (VCamFitMode)v; }],
        [VCamRow segmentRow:@"旋转"
                     titles:@[@"0°", @"90°", @"180°", @"270°"]
                     values:@[@0, @90, @180, @270]
                        get:^NSInteger { return cfg.rotation; }
                        set:^(NSInteger v) { cfg.rotation = (VCamRotation)v; }],
        [VCamRow switchRow:@"水平镜像"
                  subtitle:@"匹配前置摄像头的镜像预览"
                       get:^BOOL { return cfg.mirrorH; }
                       set:^(BOOL v) { cfg.mirrorH = v; }],
        [VCamRow switchRow:@"垂直镜像"
                  subtitle:nil
                       get:^BOOL { return cfg.mirrorV; }
                       set:^(BOOL v) { cfg.mirrorV = v; }],
        [VCamRow sliderRow:@"缩放"
                       min:1.0f max:4.0f
                       get:^float { return cfg.zoom; }
                       set:^(float v) { cfg.zoom = v; }],
        [VCamRow sliderRow:@"左右偏移"
                       min:-1.0f max:1.0f
                       get:^float { return cfg.panX; }
                       set:^(float v) { cfg.panX = v; }],
        [VCamRow sliderRow:@"上下偏移"
                       min:-1.0f max:1.0f
                       get:^float { return cfg.panY; }
                       set:^(float v) { cfg.panY = v; }],
        [VCamRow buttonRow:@"重置画面"
               destructive:NO
                    action:^{
                        cfg.rotation = VCamRotation0;
                        cfg.mirrorH  = NO;
                        cfg.mirrorV  = NO;
                        cfg.zoom     = 1.0f;
                        cfg.panX     = 0.0f;
                        cfg.panY     = 0.0f;
                        cfg.fitMode  = VCamFitFill;
                        [weakSelf rebuildSections];
                    }],
    ]]];

    // ---- Camera -------------------------------------------------------
    [s addObject:[VCamSection
        header:@"摄像头"
        footer:@"选择替换哪个摄像头。部分 App（如 TikTok、抖音）的前置摄像头走特效链路，容易崩溃——"
                "遇到前置崩溃就限制为「后置」。高级注入覆盖录屏和麦克风音频；"
                "App 异常时可以关掉，预览画面替换仍会生效。"
          rows:@[
        [VCamRow segmentRow:@"替换范围"
                     titles:@[@"前后", @"后置", @"前置"]
                     values:@[@(VCamCameraBoth), @(VCamCameraBack), @(VCamCameraFront)]
                        get:^NSInteger { return cfg.cameraScope; }
                        set:^(NSInteger v) { cfg.cameraScope = (VCamCameraScope)v; }],
        [VCamRow switchRow:@"高级注入"
                  subtitle:@"录屏 + 麦克风音频"
                       get:^BOOL { return cfg.advancedHooks; }
                       set:^(BOOL v) { cfg.advancedHooks = v; }],
    ]]];

    // ---- Audio --------------------------------------------------------
    NSMutableArray<VCamRow *> *audioRows = [NSMutableArray arrayWithObject:
        [VCamRow segmentRow:@"声音"
                     titles:@[@"静音", @"视频原声", @"麦克风", @"自定义"]
                     values:@[@(VCamAudioNone), @(VCamAudioVideo),
                              @(VCamAudioMicrophone), @(VCamAudioCustom)]
                        get:^NSInteger { return cfg.audioMode; }
                        set:^(NSInteger v) {
            cfg.audioMode = (VCamAudioMode)v;
            [weakSelf rebuildSections];   // reveal mute / custom rows as needed
        }]];

    // Mute is only meaningful for the live microphone, and mirrors the HUD's
    // mute button.
    if (cfg.audioMode == VCamAudioMicrophone) {
        [audioRows addObject:
            [VCamRow switchRow:@"麦克风静音"
                      subtitle:@"与悬浮球静音按钮一致"
                           get:^BOOL { return cfg.audioMuted; }
                           set:^(BOOL v) { cfg.audioMuted = v; }]];
    }

    // The custom file only matters in Custom mode.
    if (cfg.audioMode == VCamAudioCustom) {
        [audioRows addObject:
            [VCamRow disclosureRow:@"自定义音频文件"
                             value:^NSString * {
                NSString *p = cfg.audioPath;
                return p.length ? p.lastPathComponent : @"选择…";
            }
                            action:^{ [weakSelf presentDocumentPickerForAudio:YES]; }]];
    }

    NSString *audioFooter;
    switch (cfg.audioMode) {
        case VCamAudioNone:
            audioFooter = @"App 和录屏得到静音。"; break;
        case VCamAudioVideo:
            audioFooter = @"App 和录屏使用导入视频自带的声音。"
                           "图片素材没有声音，此模式会静音。"; break;
        case VCamAudioMicrophone:
            audioFooter = @"App 看到的是你的素材，听到的是真实环境声。"
                           "可在此处或悬浮球里静音。"; break;
        case VCamAudioCustom:
            audioFooter = @"App 和录屏使用你选择的音频文件循环播放。"; break;
    }

    [s addObject:[VCamSection header:@"音频" footer:audioFooter rows:audioRows]];

    // ---- Targeting ----------------------------------------------------
    [s addObject:[VCamSection
        header:@"作用范围"
        footer:@"全局模式会替换所有 App 的摄像头。按 App 模式只替换你勾选的 App，"
                "其他 App 保持真实摄像头。"
          rows:@[
        [VCamRow switchRow:@"按 App 模式"
                  subtitle:@"关闭 = 全局生效"
                       get:^BOOL { return cfg.perAppEnabled; }
                       set:^(BOOL v) { cfg.perAppEnabled = v; [weakSelf rebuildSections]; }],
        [VCamRow disclosureRow:@"已启用 App"
                         value:^NSString * {
            NSUInteger n = cfg.perAppList.count;
            return n ? [NSString stringWithFormat:@"%lu", (unsigned long)n] : @"无";
        }
                        action:^{
            VCamPerAppViewController *vc = [[VCamPerAppViewController alloc] init];
            [weakSelf.navigationController pushViewController:vc animated:YES];
        }],
    ]]];

    // ---- HUD ----------------------------------------------------------
    NSString *hudFooter;
    switch (hud.availability) {
        case VCamHUDAvailabilityAvailable:
            hudFooter = @"桌面悬浮球正常响应，可在任意 App 上拖动开关。";
            break;
        case VCamHUDAvailabilityUnavailable:
            hudFooter = @"悬浮球没有响应，改由本 App 控制全部功能。下面仍可强制开关——"
                         "特殊越狱环境下检测可能误判，切换不会造成损害。";
            break;
        default:
            hudFooter = @"正在检测桌面悬浮球…";
            break;
    }

    [s addObject:[VCamSection header:@"桌面悬浮球" footer:hudFooter rows:@[
        [VCamRow valueRow:@"可用状态" value:^NSString * {
            switch ([VCamHUDBridge shared].availability) {
                case VCamHUDAvailabilityAvailable:   return @"响应正常";
                case VCamHUDAvailabilityUnavailable: return @"无响应";
                default:                             return @"检测中…";
            }
        }],
        [VCamRow switchRow:@"显示悬浮球"
                  subtitle:@"手动强制"
                       get:^BOOL { return cfg.hudEnabled; }
                       set:^(BOOL v) {
            cfg.hudEnabled = v;
            [[VCamHUDBridge shared] requestHUDVisible:v];
            [weakSelf rebuildSections];
        }],
        [VCamRow buttonRow:@"重新检测悬浮球"
               destructive:NO
                    action:^{ [weakSelf probeHUD]; }],
    ]]];

    // ---- Safety -------------------------------------------------------
    BOOL killed = vcam_bootguard_is_killed();
    [s addObject:[VCamSection
        header:@"安全"
        footer:@"如果摄像头进程连续崩溃三次，插件会自动停用以避免开机卡死。"
                "排除原因后可在这里解除熔断。"
          rows:@[
        [VCamRow valueRow:@"防卡死开关" value:^NSString * {
            return vcam_bootguard_is_killed() ? @"已触发" : @"正常";
        }],
        [VCamRow buttonRow:killed ? @"解除防卡死开关" : @"触发防卡死开关"
               destructive:!killed
                    action:^{
            if (vcam_bootguard_is_killed()) vcam_bootguard_clear_killed();
            else                            vcam_bootguard_set_killed();
            [weakSelf rebuildSections];
        }],
        [VCamRow buttonRow:@"重启摄像头进程"
               destructive:YES
                    action:^{ [weakSelf confirmRestartDaemon]; }],
    ]]];

    self.sections = s;
    [self.tableView reloadData];
}

// -- Media import --------------------------------------------------------
- (void)presentMediaPicker {
    PHPickerConfiguration *conf = [[PHPickerConfiguration alloc] init];
    conf.selectionLimit = 1;
    conf.filter = [PHPickerFilter anyFilterMatchingSubfilters:@[
        PHPickerFilter.videosFilter, PHPickerFilter.imagesFilter
    ]];
    if (@available(iOS 15.0, *)) {
        conf.preferredAssetRepresentationMode =
            PHPickerConfigurationAssetRepresentationModeCurrent;
    }

    PHPickerViewController *picker =
        [[PHPickerViewController alloc] initWithConfiguration:conf];
    picker.delegate = self;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)picker:(PHPickerViewController *)picker
didFinishPicking:(NSArray<PHPickerResult *> *)results {
    // Dismiss FIRST, and start the import only once the dismissal animation has
    // finished. The previous version showed a progress alert immediately after
    // requesting dismissal, so the alert's present and the import's background
    // completion could collide on the presentation controller -- which is the
    // "stuck on Importing" hang. Serialising through the dismiss completion
    // removes the race entirely.
    __weak typeof(self) weakSelf = self;
    NSArray<PHPickerResult *> *picked = results;

    [picker dismissViewControllerAnimated:YES completion:^{
        if (!picked.count) return;

        NSItemProvider *ip = picked.firstObject.itemProvider;
        BOOL isVideo = [ip hasItemConformingToTypeIdentifier:UTTypeMovie.identifier];
        NSString *typeID = isVideo ? UTTypeMovie.identifier : UTTypeImage.identifier;

        [weakSelf beginImportFromProvider:ip typeID:typeID isVideo:isVideo];
    }];
}

/// Runs the PHPicker file export with inline status and a watchdog, calling back
/// exactly once. The load's completion handler can run on any queue, so every
/// completion path funnels through -finishImport:... on the main queue, guarded
/// so the watchdog and the real result cannot both win.
- (void)beginImportFromProvider:(NSItemProvider *)ip
                         typeID:(NSString *)typeID
                        isVideo:(BOOL)isVideo {
    self.importInFlight = YES;
    [self rebuildSections];   // the Media row now reads "Importing…"

    __weak typeof(self) weakSelf = self;
    __block BOOL done = NO;

    void (^finish)(NSString *, NSString *) = ^(NSString *dest, NSString *errText) {
        dispatch_async(dispatch_get_main_queue(), ^{
            typeof(self) self2 = weakSelf;
            if (!self2 || done) return;   // first result wins; ignore the rest
            done = YES;
            self2.importInFlight = NO;
            if (dest) {
                VCamConfig *cfg = [VCamConfig shared];
                cfg.sourceType = isVideo ? VCamSourceVideo : VCamSourcePhoto;
                cfg.sourcePath = dest;
            }
            [self2 rebuildSections];
            if (errText) [self2 showError:errText];
        });
    };

    // Watchdog: a PHPicker export of an iCloud asset that never downloads can
    // leave the completion handler un-called forever. Cap it so the UI always
    // recovers with an explanation instead of hanging.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(90 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        finish(nil, @"导入超时。如果素材在 iCloud 里，请先在相册中下载到本机再试。");
    });

    [ip loadFileRepresentationForTypeIdentifier:typeID
                              completionHandler:^(NSURL *url, NSError *error) {
        if (!url || error) {
            finish(nil, error.localizedDescription ?: @"选择器没有返回文件。");
            return;
        }
        // File work on the background queue the handler already runs on.
        NSString *dest = [weakSelf importFileAtURL:url asVideo:isVideo audio:NO];
        finish(dest, dest ? nil
                          : @"无法把文件复制到插件目录。");
    }];
}

- (void)presentDocumentPickerForAudio:(BOOL)audio {
    self.pickingAudio = audio;
    NSArray<UTType *> *types = audio
        ? @[UTTypeAudio]
        : @[UTTypeMovie, UTTypeImage];

    UIDocumentPickerViewController *picker =
        [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:types
                                                                   asCopy:YES];
    picker.delegate = self;
    picker.allowsMultipleSelection = NO;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller
didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    if (!urls.count) return;
    NSURL *url = urls.firstObject;
    BOOL audio = self.pickingAudio;

    BOOL isVideo = NO;
    if (!audio) {
        NSString *ext = url.pathExtension.lowercaseString;
        isVideo = [@[@"mov", @"mp4", @"m4v"] containsObject:ext];
    }

    NSString *dest = [self importFileAtURL:url asVideo:isVideo audio:audio];
    if (!dest) {
        [self showError:@"无法复制该文件。"];
        return;
    }

    VCamConfig *cfg = [VCamConfig shared];
    if (audio) {
        // Choosing a custom audio file implies Custom mode.
        cfg.audioPath = dest;
        cfg.audioMode = VCamAudioCustom;
    } else {
        cfg.sourceType = isVideo ? VCamSourceVideo : VCamSourcePhoto;
        cfg.sourcePath = dest;
    }
    [self rebuildSections];
}

/// Copies a picked file into the tweak directory using write-to-temp +
/// atomic replace, so the daemon never opens a half-written file.
- (NSString *)importFileAtURL:(NSURL *)src asVideo:(BOOL)isVideo audio:(BOOL)audio {
    NSFileManager *fm = [NSFileManager defaultManager];
    // Under the jailbreak root and world-accessible: the camera daemon reads
    // these files as a different user. The path MUST match what the daemon
    // resolves, which is why both sides go through VCamPaths rather than a
    // literal -- a mismatch here is the daemon reading an empty directory.
    [fm createDirectoryAtPath:VCamLibraryDir()
  withIntermediateDirectories:YES
                   attributes:@{ NSFilePosixPermissions: @(0777) }
                        error:nil];

    NSString *ext = src.pathExtension.length ? src.pathExtension
                                              : (isVideo ? @"mov" : @"jpg");
    NSString *base = audio ? VCamAudioBasePath() : VCamMediaBasePath();
    NSString *dest = [base stringByAppendingPathExtension:ext];
    NSString *tmp  = [dest stringByAppendingPathExtension:@"part"];

    BOOL scoped = [src startAccessingSecurityScopedResource];

    [fm removeItemAtPath:tmp error:nil];
    NSError *err = nil;
    BOOL ok = [fm copyItemAtURL:src toURL:[NSURL fileURLWithPath:tmp] error:&err];

    if (scoped) [src stopAccessingSecurityScopedResource];

    if (!ok) {
        VCamLogE("import: copy failed: %{public}@", err);
        return nil;
    }

    // Remove any previously imported media with a different extension so the
    // daemon's extension probe cannot pick up a stale file.
    NSArray *allExts = audio
        ? @[@"m4a", @"mp3", @"wav", @"aac", @"caf"]
        : @[@"mov", @"mp4", @"m4v", @"jpg", @"jpeg", @"png", @"heic"];
    for (NSString *e in allExts) {
        NSString *old = [base stringByAppendingPathExtension:e];
        if (![old isEqualToString:dest]) [fm removeItemAtPath:old error:nil];
    }

    [fm removeItemAtPath:dest error:nil];
    if (![fm moveItemAtPath:tmp toPath:dest error:&err]) {
        VCamLogE("import: atomic move failed: %{public}@", err);
        return nil;
    }

    [fm setAttributes:@{ NSFilePosixPermissions: @(0644) }
         ofItemAtPath:dest error:nil];

    vcam_notify_post(kVCamNotifyMediaChanged);
    return dest;
}

- (void)clearMedia {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *base = VCamMediaBasePath();
    for (NSString *e in @[@"mov", @"mp4", @"m4v", @"jpg", @"jpeg", @"png", @"heic"]) {
        [fm removeItemAtPath:[base stringByAppendingPathExtension:e] error:nil];
    }
    VCamConfig *cfg = [VCamConfig shared];
    cfg.sourcePath = nil;
    cfg.sourceType = VCamSourceNone;
    vcam_notify_post(kVCamNotifyMediaChanged);
    [self rebuildSections];
}

// -- Daemon restart ------------------------------------------------------
- (void)confirmRestartDaemon {
    UIAlertController *a = [UIAlertController
        alertControllerWithTitle:@"重启摄像头进程"
                         message:@"正在使用摄像头的 App 会断开。"
                                  "如果进程似乎没收到修改，这是最快的生效方式。"
                  preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"取消"
                                          style:UIAlertActionStyleCancel
                                        handler:nil]];
    __weak typeof(self) weakSelf = self;
    [a addAction:[UIAlertAction actionWithTitle:@"重启"
                                          style:UIAlertActionStyleDestructive
                                        handler:^(UIAlertAction *x) {
        // Killing the daemon makes launchd respawn it, which re-runs injection.
        // posix_spawn rather than system(): system() is marked unavailable in
        // the iOS SDK and will not compile.
        //
        // Both are attempted deliberately -- which daemon hosts the capture
        // graph depends on the iOS version, and signalling the wrong one is
        // harmless. Separate statements rather than `||` so neither is
        // short-circuited away.
        BOOL killedCaptured = [weakSelf spawnKillall:"cameracaptured"];
        BOOL killedMediaserverd = [weakSelf spawnKillall:"mediaserverd"];
        if (!killedCaptured && !killedMediaserverd) {
            [weakSelf alert:@"无法重启"
                    message:@"无法从这里通知进程。把虚拟摄像头关一下再开，"
                             "或注销重启桌面（respring），效果一样。"];
        }
    }]];
    [self presentViewController:a animated:YES completion:nil];
}

/// Runs `killall -9 <name>`. Returns YES if the child was spawned and exited 0.
- (BOOL)spawnKillall:(const char *)processName {
    const char *killall = "/usr/bin/killall";
    if (access(killall, X_OK) != 0) {
        killall = "/var/jb/usr/bin/killall";          // rootless
        if (access(killall, X_OK) != 0) {
            killall = "/usr/bin/killall";             // roothide rewrites this
        }
    }

    char *const argv[] = { (char *)"killall", (char *)"-9",
                           (char *)processName, NULL };
    pid_t pid = 0;
    int rc = posix_spawn(&pid, killall, NULL, NULL, argv, environ);
    if (rc != 0) {
        VCamLogE("restart: posix_spawn(%{public}s) rc=%d", processName, rc);
        return NO;
    }

    int status = 0;
    waitpid(pid, &status, 0);
    return WIFEXITED(status) && WEXITSTATUS(status) == 0;
}

// -- Alerts / progress ---------------------------------------------------
- (void)showProgress:(NSString *)message {
    UIAlertController *a = [UIAlertController
        alertControllerWithTitle:nil message:message
                  preferredStyle:UIAlertControllerStyleAlert];
    [self presentViewController:a animated:YES completion:nil];
}

- (void)dismissProgressThen:(void (^)(void))then {
    UIViewController *presented = self.presentedViewController;
    if ([presented isKindOfClass:UIAlertController.class]) {
        [presented dismissViewControllerAnimated:YES completion:then];
    } else if (then) {
        then();
    }
}

- (void)showError:(NSString *)message {
    [self alert:@"导入失败" message:message];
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

// -- Table data source ---------------------------------------------------
- (NSInteger)numberOfSectionsInTableView:(UITableView *)tv {
    return self.sections.count;
}

- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)section {
    return self.sections[section].rows.count;
}

- (NSString *)tableView:(UITableView *)tv titleForHeaderInSection:(NSInteger)s {
    return self.sections[s].header;
}

- (NSString *)tableView:(UITableView *)tv titleForFooterInSection:(NSInteger)s {
    return self.sections[s].footer;
}

- (UITableViewCell *)tableView:(UITableView *)tv
         cellForRowAtIndexPath:(NSIndexPath *)ip {
    VCamRow *row = self.sections[ip.section].rows[ip.row];

    UITableViewCell *cell =
        [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1
                                reuseIdentifier:nil];
    cell.textLabel.text = row.title;
    cell.textLabel.numberOfLines = 0;
    cell.selectionStyle = UITableViewCellSelectionStyleNone;

    switch (row.kind) {
        case VCamRowSwitch: {
            UISwitch *sw = [[UISwitch alloc] init];
            sw.on = [row.get() boolValue];
            sw.tag = ip.section * 1000 + ip.row;
            [sw addTarget:self action:@selector(switchChanged:)
                forControlEvents:UIControlEventValueChanged];
            cell.accessoryView = sw;
            if (row.subtitle.length) cell.detailTextLabel.text = row.subtitle;
            break;
        }
        case VCamRowSegment: {
            UISegmentedControl *seg =
                [[UISegmentedControl alloc] initWithItems:row.segmentTitles];
            NSInteger current = [row.get() integerValue];
            NSUInteger idx = [row.segmentValues indexOfObject:@(current)];
            seg.selectedSegmentIndex = (idx == NSNotFound) ? 0 : idx;
            seg.tag = ip.section * 1000 + ip.row;
            [seg addTarget:self action:@selector(segmentChanged:)
                forControlEvents:UIControlEventValueChanged];

            cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault
                                          reuseIdentifier:nil];
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
            UILabel *label = [[UILabel alloc] init];
            label.text = row.title;
            label.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
            label.translatesAutoresizingMaskIntoConstraints = NO;
            seg.translatesAutoresizingMaskIntoConstraints = NO;
            [cell.contentView addSubview:label];
            [cell.contentView addSubview:seg];
            UILayoutGuide *g = cell.contentView.layoutMarginsGuide;
            [NSLayoutConstraint activateConstraints:@[
                [label.leadingAnchor constraintEqualToAnchor:g.leadingAnchor],
                [label.topAnchor     constraintEqualToAnchor:g.topAnchor],
                [seg.leadingAnchor   constraintEqualToAnchor:g.leadingAnchor],
                [seg.trailingAnchor  constraintEqualToAnchor:g.trailingAnchor],
                [seg.topAnchor       constraintEqualToAnchor:label.bottomAnchor
                                                    constant:8],
                [seg.bottomAnchor    constraintEqualToAnchor:g.bottomAnchor],
            ]];
            break;
        }
        case VCamRowSlider: {
            float value = [row.get() floatValue];
            UISlider *sl = [[UISlider alloc] init];
            sl.minimumValue = row.minValue;
            sl.maximumValue = row.maxValue;
            sl.value = value;
            sl.tag = ip.section * 1000 + ip.row;
            sl.continuous = YES;
            [sl addTarget:self action:@selector(sliderChanged:)
                forControlEvents:UIControlEventValueChanged];

            cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault
                                          reuseIdentifier:nil];
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
            UILabel *label = [[UILabel alloc] init];
            label.text = [NSString stringWithFormat:@"%@  %.2f", row.title, value];
            label.font = [UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline];
            label.textColor = [UIColor secondaryLabelColor];
            label.translatesAutoresizingMaskIntoConstraints = NO;
            sl.translatesAutoresizingMaskIntoConstraints = NO;
            [cell.contentView addSubview:label];
            [cell.contentView addSubview:sl];
            UILayoutGuide *g = cell.contentView.layoutMarginsGuide;
            [NSLayoutConstraint activateConstraints:@[
                [label.leadingAnchor constraintEqualToAnchor:g.leadingAnchor],
                [label.topAnchor     constraintEqualToAnchor:g.topAnchor],
                [sl.leadingAnchor    constraintEqualToAnchor:g.leadingAnchor],
                [sl.trailingAnchor   constraintEqualToAnchor:g.trailingAnchor],
                [sl.topAnchor        constraintEqualToAnchor:label.bottomAnchor
                                                    constant:4],
                [sl.bottomAnchor     constraintEqualToAnchor:g.bottomAnchor],
            ]];
            break;
        }
        case VCamRowDisclosure: {
            cell.accessoryType  = UITableViewCellAccessoryDisclosureIndicator;
            cell.selectionStyle = UITableViewCellSelectionStyleDefault;
            id v = row.get ? row.get() : nil;
            cell.detailTextLabel.text = [v isKindOfClass:NSString.class] ? v : nil;
            break;
        }
        case VCamRowButton: {
            cell.textLabel.textColor = row.destructive
                ? [UIColor systemRedColor]
                : [UIColor systemBlueColor];
            cell.selectionStyle = UITableViewCellSelectionStyleDefault;
            break;
        }
        case VCamRowValue: {
            id v = row.get ? row.get() : nil;
            cell.detailTextLabel.text = [v isKindOfClass:NSString.class] ? v : nil;
            cell.detailTextLabel.textColor = [UIColor secondaryLabelColor];
            break;
        }
    }

    return cell;
}

- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tv deselectRowAtIndexPath:ip animated:YES];
    VCamRow *row = self.sections[ip.section].rows[ip.row];
    if (row.action) row.action();
}

// -- Control targets -----------------------------------------------------
- (VCamRow *)rowForTag:(NSInteger)tag {
    NSInteger section = tag / 1000;
    NSInteger index   = tag % 1000;
    if (section >= (NSInteger)self.sections.count) return nil;
    NSArray *rows = self.sections[section].rows;
    if (index >= (NSInteger)rows.count) return nil;
    return rows[index];
}

- (void)switchChanged:(UISwitch *)sw {
    VCamRow *row = [self rowForTag:sw.tag];
    if (row.set) row.set(@(sw.isOn));
}

- (void)segmentChanged:(UISegmentedControl *)seg {
    VCamRow *row = [self rowForTag:seg.tag];
    if (!row) return;
    NSInteger idx = seg.selectedSegmentIndex;
    if (idx < 0 || idx >= (NSInteger)row.segmentValues.count) return;
    if (row.set) row.set(row.segmentValues[idx]);
}

- (void)sliderChanged:(UISlider *)sl {
    VCamRow *row = [self rowForTag:sl.tag];
    if (row.set) row.set(@(sl.value));

    // Live-update the label without rebuilding the whole table.
    UIView *v = sl;
    while (v && ![v isKindOfClass:UITableViewCell.class]) v = v.superview;
    UITableViewCell *cell = (UITableViewCell *)v;
    for (UIView *sub in cell.contentView.subviews) {
        if ([sub isKindOfClass:UILabel.class]) {
            ((UILabel *)sub).text =
                [NSString stringWithFormat:@"%@  %.2f", row.title, sl.value];
            break;
        }
    }
}

@end
