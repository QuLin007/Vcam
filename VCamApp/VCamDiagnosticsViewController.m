// VCamDiagnosticsViewController.m -- What the daemon is actually doing
#import "VCamDiagnosticsViewController.h"
#import "../Shared/VCamDiagnostics.h"
#import "../Shared/VCamSharedState.h"
#import "../Shared/VCamConfig.h"
#import "../Shared/VCamTypes.h"
#import "../Shared/VCamPaths.h"

#include <signal.h>
#include <errno.h>

// -- A single displayed line ----------------------------------------------
@interface VCamDiagRow : NSObject
@property (nonatomic, copy) NSString *label;
@property (nonatomic, copy) NSString *value;
@property (nonatomic, copy) NSString *note;     // shown in a second line
@property (nonatomic, strong) UIColor *valueColor;
@end
@implementation VCamDiagRow
+ (VCamDiagRow *)label:(NSString *)l value:(NSString *)v {
    VCamDiagRow *r = [VCamDiagRow new];
    r.label = l; r.value = v;
    return r;
}
+ (VCamDiagRow *)label:(NSString *)l value:(NSString *)v
                  note:(NSString *)n color:(UIColor *)c {
    VCamDiagRow *r = [VCamDiagRow new];
    r.label = l; r.value = v; r.note = n; r.valueColor = c;
    return r;
}
@end

@interface VCamDiagSection : NSObject
@property (nonatomic, copy) NSString *header;
@property (nonatomic, copy) NSString *footer;
@property (nonatomic, copy) NSArray<VCamDiagRow *> *rows;
+ (VCamDiagSection *)header:(NSString *)h footer:(NSString *)f
                       rows:(NSArray *)rows;
@end
@implementation VCamDiagSection
+ (VCamDiagSection *)header:(NSString *)h footer:(NSString *)f
                       rows:(NSArray *)rows {
    VCamDiagSection *s = [VCamDiagSection new];
    s.header = h; s.footer = f; s.rows = rows;
    return s;
}
@end

// -- Hook table -----------------------------------------------------------
typedef struct { uint32_t bit; const char *name; const char *covers; } VCamHookInfo;

static const VCamHookInfo kHooks[] = {
    { kVCamHookEmit,         "BWNodeOutput",                     "所有帧；也是兜底路径" },
    { kVCamHookImageQueue,   "BWImageQueueSinkNode",             "进程内输出" },
    { kVCamHookRemoteQueue,  "BWRemoteQueueSinkNode",            "第三方 App" },
    { kVCamHookPhotoEncoder, "BWPhotoEncoderNode",               "拍照" },
    { kVCamHookStillImage,   "BWStillImageSampleBufferSinkNode", "静态图输出" },
    { kVCamHookStillScaler,  "BWStillImageScalerNode",           "图片缩放" },
    { kVCamHookVideoComp,    "BWVideoCompressorNode",            "录屏" },
    { kVCamHookAudioConv,    "BWAudioConverterNode",             "麦克风音频" },
    { kVCamHookDiscovered,   "discovered sinks",                 "运行时类发现" },
};

@interface VCamDiagnosticsViewController ()
@property (nonatomic, copy) NSArray<VCamDiagSection *> *sections;
@property (nonatomic, strong) NSTimer *refreshTimer;
@end

@implementation VCamDiagnosticsViewController

- (instancetype)init {
    return [super initWithStyle:UITableViewStyleInsetGrouped];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"诊断";
    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithTitle:@"复制"
                                         style:UIBarButtonItemStylePlain
                                        target:self
                                        action:@selector(copyReport)];
    [self rebuild];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    // Counters move at 30Hz; twice a second is plenty to watch them climb.
    self.refreshTimer =
        [NSTimer scheduledTimerWithTimeInterval:0.5
                                        repeats:YES
                                          block:^(NSTimer *t) { [self rebuild]; }];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self.refreshTimer invalidate];
    self.refreshTimer = nil;
}

// -- Model ---------------------------------------------------------------
- (void)rebuild {
    vcam_shm_open();

    VCamDiagnostics d;
    vcam_diag_read(&d);

    VCamSharedState st;
    vcam_shm_read(&st);

    uint32_t attempted = atomic_load(&d.hooksAttempted);
    uint32_t installed = atomic_load(&d.hooksInstalled);
    uint64_t seen      = atomic_load(&d.framesSeen);
    uint64_t replaced  = atomic_load(&d.framesReplaced);
    uint64_t driven    = atomic_load(&d.framesDriven);
    uint32_t tier      = atomic_load(&d.activeTier);
    uint32_t variants  = atomic_load(&d.variantCount);
    uint32_t renders   = atomic_load(&d.renders);
    uint32_t cacheHits = atomic_load(&d.cacheHits);
    uint32_t declined  = atomic_load(&d.declinedFormat);
    uint32_t iosVer    = atomic_load(&d.iosVersion);
    uint32_t lastErr   = atomic_load(&d.lastError);
    uint32_t pid       = atomic_load(&d.daemonPid);

    NSMutableArray<VCamDiagSection *> *out = [NSMutableArray array];

    // ---- Daemon ------------------------------------------------------
    BOOL daemonAlive = (pid != 0) && (kill((pid_t)pid, 0) == 0 || errno == EPERM);

    // The breadcrumb is the key to telling the failure modes apart. The daemon
    // drops it to a plain plist the moment its constructor runs -- before shared
    // memory, which is the thing most likely to fail. So:
    //   no breadcrumb        -> the dylib never loaded into cameracaptured
    //   breadcrumb step<live -> it loaded but stalled (step says where)
    // Unlike the live diagnostics, this survives a shared-memory failure,
    // because it does not live in shared memory.
    NSDictionary *crumb =
        [NSDictionary dictionaryWithContentsOfFile:VCamBreadcrumbPath()];
    NSString *crumbStep = crumb[@"step"];
    NSString *crumbProc = crumb[@"process"];
    NSTimeInterval crumbAge =
        crumb ? ([NSDate date].timeIntervalSince1970 - [crumb[@"at"] doubleValue]) : -1;

    NSString *loadState;
    UIColor  *loadColor;
    NSString *daemonFooter;
    if (daemonAlive) {
        loadState = @"是"; loadColor = UIColor.systemGreenColor;
        daemonFooter = nil;
    } else if (crumb) {
        // The dylib definitely loaded -- it wrote this. It just did not finish.
        loadState = [NSString stringWithFormat:@"已加载，停在“%@”",
                     crumbStep ?: @"?"];
        loadColor = UIColor.systemOrangeColor;
        if ([crumbStep isEqualToString:@"shm-failed"]) {
            daemonFooter = @"dylib 已注入摄像头进程，但打不开共享内存——这是共享文件的沙盒/权限问题，"
                            "不是注入失败。这一项正是「越狱根目录路径调整」要修的；如果还出现，说明进程完全访问不到那个文件。";
        } else if ([crumbStep isEqualToString:@"killswitch"]) {
            daemonFooter = @"dylib 已加载，但防卡死开关已触发。请到主页面的「安全」里解除。";
        } else {
            daemonFooter = @"dylib 已注入并启动，但没进入运行状态。上面的步骤就是它走到的位置。";
        }
    } else {
        loadState = @"否"; loadColor = UIColor.systemRedColor;
        daemonFooter = @"没有任何迹象显示 dylib 加载进了摄像头进程——既没有实时报告也没有启动记录。"
                        "打开相机 App 时进程会重新拉起；如果打开相机后这里仍是「否」，说明注入没有生效。"
                        "安装后做一次用户态重启（userspace reboot）通常能解决。";
    }

    NSMutableArray<VCamDiagRow *> *daemonRows = [NSMutableArray arrayWithObject:
        [VCamDiagRow label:@"dylib 已加载"
                     value:loadState
                      note:(crumb && !daemonAlive && crumbProc)
                             ? [NSString stringWithFormat:@"在 %@，%.0f 秒前",
                                 crumbProc, crumbAge]
                             : nil
                     color:loadColor]];

    [daemonRows addObjectsFromArray:@[
        [VCamDiagRow label:@"实时上报"
                     value:daemonAlive ? @"是" : @"否"
                      note:nil
                     color:daemonAlive ? UIColor.systemGreenColor : nil],
        [VCamDiagRow label:@"进程" value:pid ? [NSString stringWithFormat:@"%u", pid]
                                                : @"—"],
        [VCamDiagRow label:@"iOS"
                     value:iosVer ? [NSString stringWithFormat:@"%u.%u",
                                      iosVer >> 16, iosVer & 0xFFFF]
                                  : @"—"],
        [VCamDiagRow label:@"注入层级"
                     value:[NSString stringWithFormat:@"%u — %s",
                             tier, vcam_diag_tier_name(tier)]
                      note:tier == VCamTierSinkHooks
                             ? nil
                             : @"已从首选路径升级"
                     color:tier == VCamTierSinkHooks ? nil
                                                     : UIColor.systemOrangeColor],
        [VCamDiagRow label:@"最近错误"
                     value:[NSString stringWithFormat:@"%s",
                             vcam_diag_error_name(lastErr)]
                      note:nil
                     color:lastErr == VCamDiagErrorNone ? nil
                                                        : UIColor.systemRedColor],
    ]];

    [out addObject:[VCamDiagSection header:@"摄像头进程"
                                    footer:daemonFooter
                                      rows:daemonRows]];

    // ---- Frames ------------------------------------------------------
    // The headline numbers. Seen with nothing replaced AND nothing declined is
    // the symptom of a real interception failure; declined frames are a
    // deliberate, safe pass-through of a format we will not fake.
    uint64_t declinedCount = atomic_load(&d.framesDeclined);
    uint64_t delivered = replaced + driven;
    BOOL substituting  = delivered > 0;
    NSString *framesFooter;
    if (!st.enabled) {
        framesFooter = @"虚拟摄像头已关闭，不应有替换。";
    } else if (st.paused) {
        framesFooter = @"虚拟摄像头已暂停，当前走真实摄像头。";
    } else if (seen == 0) {
        framesFooter = @"还没看到任何摄像头帧。保持本页打开并打开一个相机 App，"
                        "计数应该会开始增长。";
    } else if (!substituting && declinedCount > 0) {
        framesFooter = @"这个 App 向摄像头请求了本插件不生成的像素格式（常见是 10-bit HDR 或景深格式），"
                        "帧会原样放行而不是伪造——所以它显示的是真实摄像头而不是崩溃。「已跳过」就是这类帧数。";
    } else if (!substituting) {
        framesFooter = @"有帧在流动，但既不是我们替换的也没被跳过——这是一次真正的拦截失败。"
                        "看下面哪些 hook 没装上。";
    } else {
        framesFooter = @"「已替换」= 在 sink 处替换的帧数；「已驱动」= 链路卡住时由本插件定时器推送的帧数；"
                        "「已跳过」= 故意放行的帧数。";
    }

    [out addObject:[VCamDiagSection header:@"帧计数" footer:framesFooter rows:@[
        [VCamDiagRow label:@"已看到"     value:[self formatCount:seen]],
        [VCamDiagRow label:@"已替换"
                     value:[self formatCount:replaced]
                      note:nil
                     color:substituting ? UIColor.systemGreenColor
                                        : (seen && st.enabled && !st.paused && !declinedCount
                                            ? UIColor.systemRedColor : nil)],
        [VCamDiagRow label:@"已驱动"   value:[self formatCount:driven]],
        [VCamDiagRow label:@"已跳过"
                     value:[self formatCount:declinedCount]
                      note:nil
                     color:declinedCount ? UIColor.systemOrangeColor : nil],
    ]]];

    // ---- Hooks -------------------------------------------------------
    NSMutableArray<VCamDiagRow *> *hookRows = [NSMutableArray array];
    int installedCount = 0, attemptedCount = 0;

    for (size_t i = 0; i < VCAM_ARRAY_SIZE(kHooks); i++) {
        BOOL wasAttempted = (attempted & kHooks[i].bit) != 0;
        BOOL isInstalled  = (installed & kHooks[i].bit) != 0;
        if (isInstalled)  installedCount++;
        if (wasAttempted) attemptedCount++;

        NSString *state;
        UIColor  *color;
        if (isInstalled)        { state = @"已安装"; color = UIColor.systemGreenColor; }
        else if (wasAttempted)  { state = @"失败";    color = UIColor.systemOrangeColor; }
        else                    { state = @"不存在";    color = UIColor.secondaryLabelColor; }

        [hookRows addObject:[VCamDiagRow label:@(kHooks[i].name)
                                         value:state
                                          note:@(kHooks[i].covers)
                                         color:color]];
    }

    // "4 of 6" is more useful than "4": the denominator is how many of these
    // classes exist on this iOS release at all.
    [out addObject:[VCamDiagSection
        header:[NSString stringWithFormat:@"Hook — 已安装 %d / %d",
                 installedCount, attemptedCount]
        footer:@"「不存在」表示这个 iOS 版本没有该类，部分 hook 缺失是正常的。"
                "「失败」表示类存在但方法签名对不上——这种情况值得反馈。"
          rows:hookRows]];

    // ---- Rendering ---------------------------------------------------
    NSString *declinedStr = @"无";
    if (declined) {
        char fourcc[5] = {
            (char)((declined >> 24) & 0xFF), (char)((declined >> 16) & 0xFF),
            (char)((declined >>  8) & 0xFF), (char)( declined        & 0xFF), 0
        };
        for (int i = 0; i < 4; i++) {
            if (fourcc[i] < 32 || fourcc[i] > 126) fourcc[i] = '?';
        }
        declinedStr = @(fourcc);
    }

    [out addObject:[VCamDiagSection
        header:@"渲染"
        footer:@"客户端请求的每种输出格式，每个源帧只渲染一次并缓存，所以缓存命中应远多于渲染次数。"
                "「不支持的格式」是我们生成不了的——可以反馈。"
          rows:@[
        [VCamDiagRow label:@"池化格式" value:[NSString stringWithFormat:@"%u", variants]],
        [VCamDiagRow label:@"渲染次数"       value:[self formatCount:renders]],
        [VCamDiagRow label:@"缓存命中"    value:[self formatCount:cacheHits]],
        [VCamDiagRow label:@"不支持的格式"
                     value:declinedStr
                      note:nil
                     color:declined ? UIColor.systemOrangeColor : nil],
    ]]];

    // ---- Configuration echo -----------------------------------------
    // Read back from shared memory rather than the plist, so this confirms what
    // the daemon is actually seeing rather than what the app believes.
    [out addObject:[VCamDiagSection
        header:@"进程看到的设置"
        footer:@"从共享内存读回，所以这是进程实际看到的，而不是本 App 以为自己设置的。"
          rows:@[
        [VCamDiagRow label:@"已启用"   value:st.enabled ? @"是" : @"否"],
        [VCamDiagRow label:@"已暂停"    value:st.paused  ? @"是" : @"否"],
        [VCamDiagRow label:@"素材"    value:st.sourceType == VCamSourceVideo ? @"视频"
                                            : st.sourceType == VCamSourcePhoto ? @"图片"
                                            : @"None"],
        [VCamDiagRow label:@"按 App 模式"   value:st.perAppEnabled ? @"是" : @"否"],
        [VCamDiagRow label:@"当前 App 被允许"
                     value:st.perAppEnabled ? (st.clientAllowed ? @"是" : @"否")
                                            : @"不适用（全局）"],
        [VCamDiagRow label:@"悬浮球在线" value:st.hudAlive ? @"是" : @"否"],
    ]]];

    // ---- Capture graph ----------------------------------------------
    // Nodes the daemon found. The ones flagged recording-related ([*]) and not
    // marked hooked are the candidates for why a recorded clip still captures
    // the real camera. Full list is in Copy.
    NSString *graph = [NSString stringWithContentsOfFile:VCamGraphDumpPath()
                                                encoding:NSUTF8StringEncoding
                                                   error:nil];
    if (graph.length) {
        NSMutableArray<VCamDiagRow *> *graphRows = [NSMutableArray array];
        NSUInteger total = 0;
        for (NSString *line in [graph componentsSeparatedByString:@"\n"]) {
            if (![line hasPrefix:@"["]) continue;   // skip comments/blanks
            total++;
            if (![line containsString:@"[*]"]) continue;   // show recording-ish
            // "[R][ ][*] BWSomeNode" -> flags + name
            NSRange sp = [line rangeOfString:@" "];
            if (sp.location == NSNotFound) continue;
            NSString *flags = [line substringToIndex:sp.location];
            NSString *name  = [[line substringFromIndex:sp.location + 1]
                               stringByTrimmingCharactersInSet:
                                   NSCharacterSet.whitespaceCharacterSet];
            BOOL nodeRenders = [flags hasPrefix:@"[R]"];
            [graphRows addObject:
                [VCamDiagRow label:name
                             value:nodeRenders ? @"render" : @"—"
                              note:nil
                             color:nodeRenders ? nil : UIColor.secondaryLabelColor]];
        }
        if (graphRows.count == 0) {
            [graphRows addObject:[VCamDiagRow label:@"没有录制相关的节点"
                                             value:@""]];
        }
        [out addObject:[VCamDiagSection
            header:[NSString stringWithFormat:@"摄像头链路 — %lu 个节点",
                     (unsigned long)total]
            footer:@"本机发现的录制相关节点。标着「render」且我们还没 hook 的节点，"
                    "很可能就是录屏仍显示真实摄像头的原因。完整节点列表点「复制」获取。"
              rows:graphRows]];
    }

    self.sections = out;
    [self.tableView reloadData];
}

- (NSString *)formatCount:(uint64_t)n {
    static NSNumberFormatter *f;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        f = [NSNumberFormatter new];
        f.numberStyle = NSNumberFormatterDecimalStyle;
    });
    return [f stringFromNumber:@(n)];
}

// -- Copy a report -------------------------------------------------------
- (void)copyReport {
    NSMutableString *s = [NSMutableString string];
    [s appendString:@"Wam Bam VCam 诊断信息\n"];
    [s appendFormat:@"App 版本 %@\n\n",
        NSBundle.mainBundle.infoDictionary[@"CFBundleShortVersionString"] ?: @"?"];

    for (VCamDiagSection *sec in self.sections) {
        [s appendFormat:@"== %@ ==\n", sec.header];
        for (VCamDiagRow *r in sec.rows) {
            [s appendFormat:@"  %-22s %@\n", r.label.UTF8String, r.value];
        }
        [s appendString:@"\n"];
    }

    // The full capture-graph dump -- every node, not just the recording-related
    // ones shown on screen -- so the whole graph can be read off one copy.
    NSString *graph = [NSString stringWithContentsOfFile:VCamGraphDumpPath()
                                                encoding:NSUTF8StringEncoding
                                                   error:nil];
    if (graph.length) {
        [s appendString:@"== 完整摄像头链路 ==\n"];
        [s appendString:graph];
        [s appendString:@"\n"];
    }

    UIPasteboard.generalPasteboard.string = s;

    UIAlertController *a = [UIAlertController
        alertControllerWithTitle:@"已复制"
                         message:@"诊断信息已复制到剪贴板，反馈问题时附上设备型号和越狱方式。"
                  preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"好"
                                          style:UIAlertActionStyleDefault
                                        handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}

// -- Table ---------------------------------------------------------------
- (NSInteger)numberOfSectionsInTableView:(UITableView *)tv {
    return self.sections.count;
}
- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)s {
    return self.sections[s].rows.count;
}
- (NSString *)tableView:(UITableView *)tv titleForHeaderInSection:(NSInteger)s {
    return self.sections[s].header;
}
- (NSString *)tableView:(UITableView *)tv titleForFooterInSection:(NSInteger)s {
    return self.sections[s].footer;
}

- (UITableViewCell *)tableView:(UITableView *)tv
         cellForRowAtIndexPath:(NSIndexPath *)ip {
    VCamDiagRow *row = self.sections[ip.section].rows[ip.row];

    UITableViewCell *cell = [[UITableViewCell alloc]
        initWithStyle:row.note.length ? UITableViewCellStyleSubtitle
                                      : UITableViewCellStyleValue1
      reuseIdentifier:nil];

    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    cell.textLabel.text = row.label;

    if (row.note.length) {
        // Subtitle style puts the note under the label, so the value goes in an
        // accessory label on the right.
        cell.detailTextLabel.text      = row.note;
        cell.detailTextLabel.font      =
            [UIFont preferredFontForTextStyle:UIFontTextStyleCaption1];
        cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
        cell.detailTextLabel.numberOfLines = 0;

        UILabel *v = [[UILabel alloc] init];
        v.text      = row.value;
        v.font      = [UIFont monospacedDigitSystemFontOfSize:14
                                                       weight:UIFontWeightMedium];
        v.textColor = row.valueColor ?: UIColor.secondaryLabelColor;
        [v sizeToFit];
        cell.accessoryView = v;
    } else {
        cell.detailTextLabel.text      = row.value;
        cell.detailTextLabel.font      =
            [UIFont monospacedDigitSystemFontOfSize:16 weight:UIFontWeightRegular];
        cell.detailTextLabel.textColor = row.valueColor ?: UIColor.secondaryLabelColor;
    }

    return cell;
}

@end
