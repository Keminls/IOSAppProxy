//
//  YTProxySettingsViewController.m
//

#import "YTProxySettingsViewController.h"

#import <QuartzCore/QuartzCore.h>
#import <dispatch/dispatch.h>
#import <stdlib.h>

#import "YTProxyConfig.h"
#import "YTPGestureController.h"
#import "YTPHookConfig.h"
#import "YTPLocalProxy.h"
#import "YTPLog.h"
#import "YTPMediaRelay.h"
#import "YTPProbe.h"
#import "YTPRuntime.h"
#import "YTPSessionProxy.h"
#import "YTPTunnel.h"

#pragma mark - 左右布局的输入行

@interface YTPFieldCell : UITableViewCell
@property (nonatomic, strong) UILabel *nameLabel;
@property (nonatomic, strong) UITextField *field;
- (instancetype)initWithName:(NSString *)name placeholder:(NSString *)placeholder;
@end

@implementation YTPFieldCell

- (instancetype)initWithName:(NSString *)name placeholder:(NSString *)placeholder {
    if ((self = [super initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil])) {
        self.selectionStyle = UITableViewCellSelectionStyleNone;

        _nameLabel = [[UILabel alloc] initWithFrame:CGRectZero];
        _nameLabel.font = [UIFont systemFontOfSize:16];
        _nameLabel.textColor = UIColor.labelColor;
        _nameLabel.text = name;
        [self.contentView addSubview:_nameLabel];

        _field = [[UITextField alloc] initWithFrame:CGRectZero];
        _field.font = [UIFont systemFontOfSize:16];
        _field.placeholder = placeholder;
        _field.borderStyle = UITextBorderStyleNone;
        _field.clearButtonMode = UITextFieldViewModeWhileEditing;
        _field.autocapitalizationType = UITextAutocapitalizationTypeNone;
        _field.autocorrectionType = UITextAutocorrectionTypeNo;
        _field.spellCheckingType = UITextSpellCheckingTypeNo;
        _field.returnKeyType = UIReturnKeyDone;
        [self.contentView addSubview:_field];
    }
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect bounds = self.contentView.bounds;
    CGFloat padding = 16.0;
    self.nameLabel.frame = CGRectMake(padding, 0, 88.0, bounds.size.height);
    CGFloat originX = CGRectGetMaxX(self.nameLabel.frame) + 8.0;
    self.field.frame = CGRectMake(originX, 0, bounds.size.width - originX - padding, bounds.size.height);
}

@end

#pragma mark - 日志查看

@interface YTPLogViewController : UIViewController <UITableViewDataSource, UITableViewDelegate>
@property (nonatomic, strong) NSArray<NSString *> *lines;
@property (nonatomic, strong) NSMutableArray<NSNumber *> *heights;  // 每行高度，懒算一次后缓存
@end

// 一行日志一个 cell，可换行但行数有上限。
// 原来用 UITextView 塞整份 64KB 文本：TextKit 默认按「单词换行」断行是惰性的，
// 滚到 base64 那种几千字符无空格的长行时才算 line fragment，算法极慢 → 掉帧。
// 改成 cell 复用 + CharWrapping（逐字符断，无词汇搜索）+ 高度缓存，
// 滚动只布局看得见的那十几行，跟日志多长无关。
@interface YTPLogLineCell : UITableViewCell
@property (nonatomic, strong) UILabel *lineLabel;
@end

@implementation YTPLogLineCell

- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)reuseIdentifier {
    if ((self = [super initWithStyle:style reuseIdentifier:reuseIdentifier])) {
        self.selectionStyle = UITableViewCellSelectionStyleNone;
        UILabel *label = [[UILabel alloc] initWithFrame:CGRectZero];
        label.font = [UIFont fontWithName:@"Menlo" size:11] ?: [UIFont systemFontOfSize:11];
        label.numberOfLines = 0;
        // 关键：CharWrapping 逐字符断行。WordWrapping 遇到几千字符无空格的
        // base64 / URL 会做极慢的分词搜索，就是「拉几下就掉帧」的元凶。
        label.lineBreakMode = NSLineBreakByCharWrapping;
        [self.contentView addSubview:label];
        self.lineLabel = label;
    }
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    self.lineLabel.frame = CGRectMake(12, 4,
                                      self.contentView.bounds.size.width - 24,
                                      self.contentView.bounds.size.height - 8);
}

- (void)prepareForReuse {
    [super prepareForReuse];
    self.lineLabel.text = nil;
}

@end

typedef NS_ENUM(NSInteger, YTPSection) {
    YTPSectionSwitch = 0,
    YTPSectionServer,
    YTPSectionAdvanced,
    YTPSectionDiagnose,
    YTPSectionCount
};

static NSString *YTPHookScopeName(NSInteger scope) {
    switch (scope) {
        case YTP_SCOPE_OFF:  return @"关闭（不 hook）";
        case YTP_SCOPE_MAIN: return @"仅主程序";
        default:             return @"全部镜像";
    }
}

// 握手测试用中性目标：只做 CONNECT/TLS，不碰任何具体 App 的域名。
static NSString *const kYTPTestTargetHost = @"cp.cloudflare.com";
static const uint16_t kYTPTestTargetPort   = 443;

@interface YTProxySettingsViewController () <UITableViewDataSource, UITableViewDelegate, UITextFieldDelegate>

@property (nonatomic, strong) UITableView *tableView;

@property (nonatomic, strong) UISwitch *enabledSwitch;
@property (nonatomic, strong) UISwitch *quicSwitch;
@property (nonatomic, strong) UISwitch *videoSwitch;
@property (nonatomic, strong) UISwitch *videoAllSwitch;
@property (nonatomic, strong) UISwitch *noticeSwitch;

@property (nonatomic, strong) YTPFieldCell *hostCell;
@property (nonatomic, strong) YTPFieldCell *portCell;
@property (nonatomic, strong) YTPFieldCell *userCell;
@property (nonatomic, strong) YTPFieldCell *passCell;

@property (nonatomic, copy, nullable) NSString *testResult;
@property (nonatomic, copy, nullable) NSString *statusSummary;   // 顶部状态卡片的单行摘要
@property (nonatomic, assign) BOOL testing;
@property (nonatomic, assign) BOOL notifiedClose;

- (void)videoAllSwitchChanged:(UISwitch *)sender;
- (void)noticeSwitchChanged:(UISwitch *)sender;
- (void)logLevelTapped;
- (void)clearLogTapped;

@end

@implementation YTProxySettingsViewController

#pragma mark - 生命周期

- (void)viewDidLoad {
    [super viewDidLoad];

    self.title = @"代理设置";
    self.view.backgroundColor = UIColor.systemGroupedBackgroundColor;

    self.navigationItem.leftBarButtonItem =
        [[UIBarButtonItem alloc] initWithTitle:@"关闭"
                                         style:UIBarButtonItemStylePlain
                                        target:self
                                        action:@selector(closeTapped)];
    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithTitle:@"保存"
                                         style:UIBarButtonItemStyleDone
                                        target:self
                                        action:@selector(saveTapped)];

    [self buildTableView];
    [self buildControls];
    [self loadFromStore];

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(keyboardWillChange:)
                                                 name:UIKeyboardWillChangeFrameNotification
                                               object:nil];
}

- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    if (self.isBeingDismissed || self.navigationController.isBeingDismissed) {
        [self notifyCloseOnce];
    }
}

- (void)notifyCloseOnce {
    if (self.notifiedClose) return;
    self.notifiedClose = YES;
    if (self.onClose) self.onClose();
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

#pragma mark - 构建界面

- (void)buildTableView {
    UITableView *tableView = [[UITableView alloc] initWithFrame:self.view.bounds
                                                          style:UITableViewStyleInsetGrouped];
    tableView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    tableView.dataSource = self;
    tableView.delegate = self;
    tableView.keyboardDismissMode = UIScrollViewKeyboardDismissModeInteractive;
    [self.view addSubview:tableView];
    self.tableView = tableView;

    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self
                                                                         action:@selector(dismissKeyboard)];
    tap.cancelsTouchesInView = NO;
    [tableView addGestureRecognizer:tap];
}

- (void)buildControls {
    self.enabledSwitch = [[UISwitch alloc] initWithFrame:CGRectZero];
    [self.enabledSwitch addTarget:self
                           action:@selector(enabledSwitchChanged:)
                 forControlEvents:UIControlEventValueChanged];

    self.quicSwitch = [[UISwitch alloc] initWithFrame:CGRectZero];
    [self.quicSwitch addTarget:self
                        action:@selector(quicSwitchChanged:)
              forControlEvents:UIControlEventValueChanged];

    self.videoSwitch = [[UISwitch alloc] initWithFrame:CGRectZero];
    [self.videoSwitch addTarget:self
                         action:@selector(videoSwitchChanged:)
               forControlEvents:UIControlEventValueChanged];

    self.videoAllSwitch = [[UISwitch alloc] initWithFrame:CGRectZero];
    [self.videoAllSwitch addTarget:self
                            action:@selector(videoAllSwitchChanged:)
                  forControlEvents:UIControlEventValueChanged];

    self.noticeSwitch = [[UISwitch alloc] initWithFrame:CGRectZero];
    [self.noticeSwitch addTarget:self
                          action:@selector(noticeSwitchChanged:)
                forControlEvents:UIControlEventValueChanged];

    self.hostCell = [[YTPFieldCell alloc] initWithName:@"服务器" placeholder:@"IP 或域名，如 192.168.3.9"];
    self.hostCell.field.keyboardType = UIKeyboardTypeURL;
    self.hostCell.field.delegate = self;

    // 右侧「粘贴」：识别剪贴板里的 socks5://host:port / http://host:port，
    // 自动把协议、地址、端口分别填好，省得手抄。
    UIButton *paste = [UIButton buttonWithType:UIButtonTypeSystem];
    [paste setTitle:@"粘贴" forState:UIControlStateNormal];
    [paste.titleLabel setFont:[UIFont systemFontOfSize:14]];
    [paste addTarget:self action:@selector(pasteEndpointTapped) forControlEvents:UIControlEventTouchUpInside];
    [paste sizeToFit];
    CGRect pf = paste.frame;
    pf.size.width = MAX(44.0, pf.size.width + 8.0);
    paste.frame = pf;
    self.hostCell.field.rightView = paste;
    self.hostCell.field.rightViewMode = UITextFieldViewModeAlways;

    self.portCell = [[YTPFieldCell alloc] initWithName:@"端口" placeholder:@"7891"];
    self.portCell.field.keyboardType = UIKeyboardTypeNumberPad;
    self.portCell.field.delegate = self;
    self.portCell.field.inputAccessoryView = [self numberPadToolbar];

    self.userCell = [[YTPFieldCell alloc] initWithName:@"用户名" placeholder:@"可留空"];
    self.userCell.field.delegate = self;

    self.passCell = [[YTPFieldCell alloc] initWithName:@"密码" placeholder:@"可留空"];
    self.passCell.field.secureTextEntry = YES;
    self.passCell.field.delegate = self;
}

- (UIToolbar *)numberPadToolbar {
    UIToolbar *toolbar = [[UIToolbar alloc] initWithFrame:CGRectMake(0, 0, 320, 44)];
    toolbar.items = @[ [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemFlexibleSpace
                                                                   target:nil
                                                                   action:nil],
                       [[UIBarButtonItem alloc] initWithTitle:@"完成"
                                                        style:UIBarButtonItemStyleDone
                                                       target:self
                                                       action:@selector(dismissKeyboard)] ];
    [toolbar sizeToFit];
    return toolbar;
}

- (void)loadFromStore {
    YTProxyConfig *cfg = [YTProxyConfig shared];
    self.hostCell.field.text = cfg.host;
    self.portCell.field.text = [@(cfg.port) stringValue];
    self.userCell.field.text = cfg.username;
    self.passCell.field.text = cfg.password;
    self.enabledSwitch.on = cfg.enabled;
    self.quicSwitch.on = cfg.blockQUIC;
    self.videoSwitch.on = cfg.videoRelay;
    self.videoAllSwitch.on = cfg.videoRelayAll;
    self.noticeSwitch.on = cfg.launchNotice;
    [self.tableView reloadData];
}

#pragma mark - 交互

- (void)dismissKeyboard {
    [self.view endEditing:YES];
}

- (void)closeTapped {
    UIViewController *target = self.navigationController ?: self;
    [target dismissViewControllerAnimated:YES completion:nil];
}

- (void)enabledSwitchChanged:(UISwitch *)sender {
    YTProxyConfig *cfg = [YTProxyConfig shared];
    cfg.enabled = sender.isOn;
    [cfg save];
    YTPHookConfigPublish();
    if (sender.isOn) {
        YTPShowToast([NSString stringWithFormat:@"代理已开启 → %@", cfg.endpointDescription]);
    } else {
        YTPShowToast(@"代理已关闭，新连接直连");
    }
    [self.tableView reloadData];
}

- (void)quicSwitchChanged:(UISwitch *)sender {
    YTProxyConfig *cfg = [YTProxyConfig shared];
    cfg.blockQUIC = sender.isOn;
    [cfg save];
    YTPHookConfigPublish();
    YTPShowToast(sender.isOn ? @"已开启 QUIC 阻断" : @"已放行 QUIC（UDP 会直连）");
}

- (void)videoSwitchChanged:(UISwitch *)sender {
    YTProxyConfig *cfg = [YTProxyConfig shared];
    cfg.videoRelay = sender.isOn;
    [cfg save];
    YTPHookConfigPublish();
    // 改写发生在 asset 创建时、每次都重读配置，所以这一项不需要重启。
    YTPShowToast(sender.isOn ? @"视频转发已开（下一条视频即时生效）" : @"视频转发已关（视频会直连）");
    [self.tableView reloadData];
}

- (void)videoAllSwitchChanged:(UISwitch *)sender {
    YTProxyConfig *cfg = [YTProxyConfig shared];
    cfg.videoRelayAll = sender.isOn;
    [cfg save];
    YTPHookConfigPublish();
    YTPShowToast(sender.isOn
                 ? @"已开全量改写（地址看不出是媒体的 App 才需要）"
                 : @"已回到按后缀/CDN 判定（更稳）");
}

- (void)noticeSwitchChanged:(UISwitch *)sender {
    YTProxyConfig *cfg = [YTProxyConfig shared];
    cfg.launchNotice = sender.isOn;
    [cfg save];
    YTPHookConfigPublish();
    YTPShowToast(sender.isOn ? @"启动时会提示一次" : @"启动时不再提示");
}

- (void)logLevelTapped {
    YTProxyConfig *cfg = [YTProxyConfig shared];
    NSInteger current = cfg.logLevel;

    UIAlertController *sheet =
        [UIAlertController alertControllerWithTitle:@"日志等级"
                                            message:@"每写一行都会立刻落盘，量大了会拖慢 App。\n"
                                                    @"「无」：一行不写；「基本」：只记启动骨架和失败；"
                                                    @"「完整」：连每条转发、镜像扫描、自检都记。"
                                     preferredStyle:UIAlertControllerStyleActionSheet];

    NSArray<NSString *> *names  = @[ @"无（完全静默）",
                                     @"基本（推荐：只记骨架与异常）",
                                     @"完整（排查用，较慢）" ];
    NSArray<NSNumber *> *values = @[ @(YTPLogLevelNone), @(YTPLogLevelBasic), @(YTPLogLevelFull) ];

    __weak typeof(self) weakSelf = self;
    for (NSUInteger i = 0; i < names.count; i++) {
        NSInteger value = values[i].integerValue;
        NSString *title = names[i];
        if (value == current) title = [title stringByAppendingString:@"  ✓"];

        [sheet addAction:[UIAlertAction actionWithTitle:title
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *action) {
            YTProxyConfig *c = [YTProxyConfig shared];
            c.logLevel = value;
            [c save];
            YTPHookConfigPublish();      // publish 里会同步等级，立刻生效
            [weakSelf.tableView reloadData];
            YTPShowToast([NSString stringWithFormat:@"日志：%@",
                          YTPLogLevelName((YTPLogLevel)value)]);
        }]];
    }

    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];

    sheet.popoverPresentationController.sourceView = self.view;
    sheet.popoverPresentationController.sourceRect =
        CGRectMake(CGRectGetMidX(self.view.bounds), CGRectGetMidY(self.view.bounds), 1, 1);
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)saveTapped {
    [self.view endEditing:YES];

    NSString *host = [self trimmedText:self.hostCell.field.text];
    NSInteger port = [self.portCell.field.text integerValue];

    if (host.length == 0) {
        [self showAlertWithTitle:@"服务器不能为空" message:@"填一个 IP 或域名，例如 192.168.3.9"];
        return;
    }
    if (port < 1 || port > 65535) {
        [self showAlertWithTitle:@"端口无效" message:@"端口需要在 1–65535 之间"];
        return;
    }

    YTProxyConfig *cfg = [YTProxyConfig shared];
    cfg.host     = host;
    cfg.port     = (uint16_t)port;
    cfg.username = self.userCell.field.text ?: @"";
    cfg.password = self.passCell.field.text ?: @"";
    cfg.enabled  = self.enabledSwitch.isOn;
    cfg.blockQUIC = self.quicSwitch.isOn;
    cfg.videoRelay = self.videoSwitch.isOn;
    cfg.videoRelayAll = self.videoAllSwitch.isOn;
    cfg.launchNotice = self.noticeSwitch.isOn;
    [cfg save];
    YTPHookConfigPublish();

    [self.tableView reloadData];

    // 服务器地址 / 凭证这些改动对「已经建立的连接」无效：
    // NSURLSession 在 session 建立时就把代理字典固化了，运行期改不了。
    // 按约定：给一句提示，然后自动关掉 App，重新打开即生效，
    // 不用再手动上划杀进程。留 1.6 秒看清提示，期间点「取消」可反悔。
    [self promptRestartAfterSave];
}

/// 保存后提示并自动关闭 App。
/// iOS 没有公开 API 让 App 自己退出，exit(0) 是注入 tweak 里唯一可靠的办法：
/// 进程正常退出（不生成崩溃日志），配置已在上面 [cfg save] 同步落盘。
- (void)promptRestartAfterSave {
    __block BOOL cancelled = NO;
    UIAlertController *sheet =
        [UIAlertController alertControllerWithTitle:@"已保存"
                                            message:@"代理配置已更新，正在关闭 App，重新打开即可生效。"
                                     preferredStyle:UIAlertControllerStyleAlert];
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消"
                                              style:UIAlertActionStyleCancel
                                            handler:^(UIAlertAction *action) {
        cancelled = YES;
    }]];

    // 协议 / 范围是从 action sheet 里点进来的：等它 dismiss 完再 present，
    // 否则会出现「view not in window hierarchy」导致提示根本不显示。
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        [weakSelf presentViewController:sheet animated:YES completion:^{
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.6 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                if (!cancelled) exit(0);
            });
        }];
    });
}

/// 节点预设：点一个直接切换（会自动关 App 使新地址生效），
/// 或把当前填好的地址存成预设。删除走长按提示，避免误触。
- (void)presetsTapped {
    [self.view endEditing:YES];
    YTProxyConfig *cfg = [YTProxyConfig shared];
    NSArray<NSDictionary *> *presets = [cfg presets];

    UIAlertController *sheet =
        [UIAlertController alertControllerWithTitle:@"节点预设"
                                            message:@"选一个立即切换；切换后会自动关闭 App，重开生效。"
                                     preferredStyle:UIAlertControllerStyleActionSheet];

    __weak typeof(self) weakSelf = self;
    for (NSDictionary *p in presets) {
        NSString *name = [p[@"name"] description];
        NSString *ep = [NSString stringWithFormat:@"%@:%u（%@）",
                        [p[@"host"] description], [p[@"port"] unsignedShortValue],
                        [p[@"proxyType"] integerValue] == YTPProxyTypeHTTP ? @"HTTP" : @"SOCKS5"];
        [sheet addAction:[UIAlertAction actionWithTitle:[NSString stringWithFormat:@"%@ — %@", name, ep]
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *action) {
            YTProxyConfig *c = [YTProxyConfig shared];
            if (![c applyPresetNamed:name]) return;
            [c save];
            YTPHookConfigPublish();
            [weakSelf loadFromStore];
            [weakSelf promptRestartAfterSave];
        }]];
    }

    [sheet addAction:[UIAlertAction actionWithTitle:@"把当前地址存为预设…"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
        // 等 action sheet dismiss 完再 present，否则会报 view not in hierarchy
        dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf promptSavePreset]; });
    }]];

    if (presets.count > 0) {
        [sheet addAction:[UIAlertAction actionWithTitle:@"管理预设（删除）…"
                                                  style:UIAlertActionStyleDestructive
                                                handler:^(UIAlertAction *action) {
            dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf promptDeletePreset]; });
        }]];
    }

    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];

    sheet.popoverPresentationController.sourceView = self.view;
    sheet.popoverPresentationController.sourceRect =
        CGRectMake(CGRectGetMidX(self.view.bounds), CGRectGetMidY(self.view.bounds), 1, 1);
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)promptSavePreset {
    UIAlertController *alert =
        [UIAlertController alertControllerWithTitle:@"保存为预设"
                                            message:@"给当前服务器地址起个名字，比如「家里」「公司」。"
                                     preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.placeholder = @"预设名称";
    }];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"保存"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
        NSString *name = alert.textFields.firstObject.text;
        YTProxyConfig *c = [YTProxyConfig shared];
        // 以输入框里的当前值为准，不要求用户先点「保存」
        c.host = [weakSelf trimmedText:weakSelf.hostCell.field.text];
        c.port = (uint16_t)[weakSelf.portCell.field.text integerValue];
        c.username = weakSelf.userCell.field.text ?: @"";
        c.password = weakSelf.passCell.field.text ?: @"";
        if (c.host.length == 0 || c.port == 0) {
            [weakSelf showAlertWithTitle:@"地址不完整" message:@"先把服务器和端口填好，再存预设。"];
            return;
        }
        [c savePresetNamed:name];
        // present 会晚于 action sheet 的 dismiss，直接 reload 没问题；
        // toast 走的是独立 window，也不受影响。
        [weakSelf.tableView reloadData];
        YTPShowToast(@"预设已保存");
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)promptDeletePreset {
    NSArray<NSDictionary *> *presets = [[YTProxyConfig shared] presets];
    UIAlertController *sheet =
        [UIAlertController alertControllerWithTitle:@"删除预设"
                                            message:nil
                                     preferredStyle:UIAlertControllerStyleActionSheet];
    __weak typeof(self) weakSelf = self;
    for (NSDictionary *p in presets) {
        NSString *name = [p[@"name"] description];
        [sheet addAction:[UIAlertAction actionWithTitle:name
                                                  style:UIAlertActionStyleDestructive
                                                handler:^(UIAlertAction *action) {
            [[YTProxyConfig shared] deletePresetNamed:name];
            [weakSelf.tableView reloadData];
            YTPShowToast(@"预设已删除");
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = self.view;
    sheet.popoverPresentationController.sourceRect =
        CGRectMake(CGRectGetMidX(self.view.bounds), CGRectGetMidY(self.view.bounds), 1, 1);
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)protocolTapped {
    YTProxyConfig *cfg = [YTProxyConfig shared];
    NSInteger current = cfg.proxyType;

    UIAlertController *sheet =
        [UIAlertController alertControllerWithTitle:@"代理协议"
                                            message:@"SOCKS5 是通用隧道协议；HTTP 代理走 CONNECT 隧道，适合只提供 HTTP 代理的机场 / 内网代理。"
                                     preferredStyle:UIAlertControllerStyleActionSheet];

    NSArray<NSString *> *names  = @[ @"SOCKS5", @"HTTP" ];
    NSArray<NSNumber *> *values = @[ @(YTPProxyTypeSOCKS5), @(YTPProxyTypeHTTP) ];

    __weak typeof(self) weakSelf = self;
    for (NSUInteger i = 0; i < names.count; i++) {
        NSInteger value = values[i].integerValue;
        NSString *title = names[i];
        if (value == current) title = [title stringByAppendingString:@"  ✓"];

        [sheet addAction:[UIAlertAction actionWithTitle:title
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *action) {
            YTProxyConfig *c = [YTProxyConfig shared];
            c.proxyType = value;
            [c save];
            YTPHookConfigPublish();
            [weakSelf.tableView reloadData];
            // 协议改了，已有 session 的代理字典还是旧协议，必须重启才彻底生效
            [weakSelf promptRestartAfterSave];
        }]];
    }

    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];

    sheet.popoverPresentationController.sourceView = self.view;
    sheet.popoverPresentationController.sourceRect =
        CGRectMake(CGRectGetMidX(self.view.bounds), CGRectGetMidY(self.view.bounds), 1, 1);
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)scopeTapped {
    YTProxyConfig *cfg = [YTProxyConfig shared];
    NSInteger current = cfg.hookScope;

    UIAlertController *sheet =
        [UIAlertController alertControllerWithTitle:@"Hook 范围"
                                            message:@"代理要通过改写 App 的导入表才能生效。范围越大覆盖越全，但越容易和 App 本身的加固冲突；闪退时可以逐级收窄。"
                                     preferredStyle:UIAlertControllerStyleActionSheet];

    NSArray<NSString *> *names = @[ @"全部镜像（推荐）",
                                    @"仅主程序（更稳，可能拦不全）",
                                    @"关闭 hook（只留设置界面）" ];
    NSArray<NSNumber *> *values = @[ @(YTP_SCOPE_ALL), @(YTP_SCOPE_MAIN), @(YTP_SCOPE_OFF) ];

    __weak typeof(self) weakSelf = self;
    for (NSUInteger i = 0; i < names.count; i++) {
        NSInteger value = values[i].integerValue;
        NSString *title = names[i];
        if (value == current) title = [title stringByAppendingString:@"  ✓"];

        [sheet addAction:[UIAlertAction actionWithTitle:title
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *action) {
            YTProxyConfig *c = [YTProxyConfig shared];
            c.hookScope = value;
            [c save];
            YTPHookConfigPublish();
            YTPHookRescan();
            [weakSelf.tableView reloadData];
            // Rescan 只能加新槽位、撤不掉已经绑上的，收窄范围必须重启
            [weakSelf promptRestartAfterSave];
        }]];
    }

    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];

    sheet.popoverPresentationController.sourceView = self.view;
    sheet.popoverPresentationController.sourceRect =
        CGRectMake(CGRectGetMidX(self.view.bounds), CGRectGetMidY(self.view.bounds), 1, 1);
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)selfTestTapped {
    if (![YTProxyConfig shared].enabled) {
        [self showAlertWithTitle:@"代理没开" message:@"先把「启用代理」打开，自检才有意义。"];
        return;
    }
    // 自检不做任何假设，直接用当前已保存的配置，通过 NSURLSession 发真实请求。
    self.testResult = @"⏳ 正在做端到端自检（真实 HTTPS，最多约 30 秒）…";
    [self.tableView reloadData];

    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(6.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        strongSelf.testResult = @"自检已发起，完整结论在日志里（self: 开头的行）。\n"
                                @"如果每秒都刷不出内容，先看这条结论，再决定改协议还是改端口。";
        [strongSelf.tableView reloadData];
    });

    YTPProbeSelfTestNow();
}

- (void)testTapped {
    if (self.testing) return;
    [self.view endEditing:YES];

    NSString *host = [self trimmedText:self.hostCell.field.text];
    NSInteger port = [self.portCell.field.text integerValue];
    if (host.length == 0 || port < 1 || port > 65535) {
        [self showAlertWithTitle:@"先填好服务器" message:@"服务器和端口都填对了再测试"];
        return;
    }

    self.testing = YES;
    self.testResult = @"⏳ 正在连接代理并测出口…";
    self.statusSummary = @"正在测速…";
    [self.tableView reloadData];

    NSString *user = self.userCell.field.text ?: @"";
    NSString *password = self.passCell.field.text ?: @"";

    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        // ① 先量「到代理的握手」—— 这一步不依赖任何 App，能区分
        //    「代理本身连不上」和「连上了但数据过不去」。
        NSString *handshake = YTPRunProxyTest(host, (uint16_t)port, user, password,
                                              [YTProxyConfig shared].proxyType,
                                              kYTPTestTargetHost, kYTPTestTargetPort, 6.0);

        // 代理连不上时握手结果以 ❌ 开头。这时候不能再走第②步：
        // 那一步用代理字典发真实 HTTPS，代理不通会挂住甚至不回调，
        // 状态就永远停在「正在测速…」（用户报的 bug）。直接收尾。
        if ([handshake hasPrefix:@"✅"] == NO) {
            dispatch_async(dispatch_get_main_queue(), ^{
                __strong typeof(weakSelf) strongSelf = weakSelf;
                if (!strongSelf) return;
                strongSelf.testing = NO;
                strongSelf.testResult = handshake;
                strongSelf.statusSummary = handshake;
                [strongSelf.tableView reloadData];
            });
            return;
        }

        // ② 握手成功，再取出口信息。加 15 秒兜底：万一出口请求既不成功
        //    也不回调（某些代理会这样），也要强制收尾，不能卡在测速中。
        __block BOOL finished = NO;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(15 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf || finished) return;
            finished = YES;
            strongSelf.testing = NO;
            strongSelf.testResult = [NSString stringWithFormat:@"%@\n出口信息超时（代理可能不稳定）", handshake];
            strongSelf.statusSummary = strongSelf.testResult;
            [strongSelf.tableView reloadData];
        });

        YTPProbeFetchExitInfo(^(NSString *info) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf || finished) return;
            finished = YES;
            strongSelf.testing = NO;
            strongSelf.testResult = [NSString stringWithFormat:@"%@\n%@", handshake, info];
            // 卡片保留原始换行：第一行握手结果、第二行出口信息，完整可见不再被切半截。
            strongSelf.statusSummary = strongSelf.testResult.length > 0 ? strongSelf.testResult : @"测速完成";
            [strongSelf.tableView reloadData];
        });
    });
}

/// 从剪贴板解析代理地址。支持：
///   socks5://192.168.3.9:7891
///   http://user:pass@192.168.3.9:7890
///   192.168.3.9:7891
- (void)pasteEndpointTapped {
    NSString *text = [UIPasteboard generalPasteboard].string;
    text = [text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (text.length == 0) {
        [self showAlertWithTitle:@"剪贴板是空的" message:@"先复制一条代理地址再来粘贴。"];
        return;
    }

    NSInteger type = -1;
    NSString *rest = text;
    NSRange scheme = [text rangeOfString:@"://"];
    if (scheme.location != NSNotFound) {
        NSString *s = [[text substringToIndex:scheme.location] lowercaseString];
        if ([s isEqualToString:@"socks5"] || [s isEqualToString:@"socks"]) {
            type = YTPProxyTypeSOCKS5;
        } else if ([s isEqualToString:@"http"] || [s isEqualToString:@"https"]) {
            type = YTPProxyTypeHTTP;
        } else {
            [self showAlertWithTitle:@"不认识的地址" message:@"只支持 socks5:// 或 http:// 开头的代理地址。"];
            return;
        }
        rest = [text substringFromIndex:NSMaxRange(scheme)];
    }

    // 去掉 user:pass@ 前缀（凭证也一并填上，省得再手输）
    NSRange at = [rest rangeOfString:@"@" options:NSBackwardsSearch];
    if (at.location != NSNotFound) {
        NSString *cred = [rest substringToIndex:at.location];
        rest = [rest substringFromIndex:at.location + 1];
        NSRange colon = [cred rangeOfString:@":"];
        NSString *u = (colon.location != NSNotFound) ? [cred substringToIndex:colon.location] : cred;
        NSString *p = (colon.location != NSNotFound) ? [cred substringFromIndex:colon.location + 1] : @"";
        // 复制端对凭证做了百分号编码，这里解回来（普通凭证无 % 时是原样）
        self.userCell.field.text = [u stringByRemovingPercentEncoding] ?: u;
        self.passCell.field.text = [p stringByRemovingPercentEncoding] ?: p;
    }

    // 拆 host:port
    NSString *host = rest;
    NSString *port = nil;
    NSRange lastColon = [rest rangeOfString:@":" options:NSBackwardsSearch];
    if (lastColon.location != NSNotFound) {
        NSString *tail = [rest substringFromIndex:lastColon.location + 1];
        NSCharacterSet *digits = [NSCharacterSet decimalDigitCharacterSet];
        BOOL allDigits = tail.length > 0;
        for (NSUInteger i = 0; i < tail.length; i++) {
            if (![digits characterIsMember:[tail characterAtIndex:i]]) { allDigits = NO; break; }
        }
        if (allDigits) {
            host = [rest substringToIndex:lastColon.location];
            port = tail;
        }
    }
    if (host.length == 0 || port.length == 0) {
        [self showAlertWithTitle:@"地址格式不对" message:@"没识别出 host 和端口，请检查剪贴板内容。"];
        return;
    }

    self.hostCell.field.text = host;
    self.portCell.field.text = port;
    if (type >= 0) {
        // 只改内存，等用户点「保存」再统一落盘，避免粘贴了却没保存造成不一致
        [YTProxyConfig shared].proxyType = type;
    }
    [self.tableView reloadData];
    YTPShowToast([NSString stringWithFormat:@"已粘贴 %@:%@", host, port]);
}

/// 把当前填好的配置拼成一条可粘贴的代理链接，写进系统剪贴板。
/// 格式：socks5://user:pass@host:port（无凭证时省略 user:pass@）。
/// 用户在 A App 复制、到 B App 的「粘贴」按钮导入，配置即可跨 App 搬运。
- (void)copyEndpointTapped {
    [self.view endEditing:YES];
    NSString *host = [self trimmedText:self.hostCell.field.text];
    NSInteger port = [self.portCell.field.text integerValue];
    if (host.length == 0 || port < 1 || port > 65535) {
        [self showAlertWithTitle:@"地址不完整" message:@"先把服务器和端口填好，再复制。"];
        return;
    }

    // 以输入框里当前填的值为准（用户可能改了还没点保存）
    NSString *scheme = ([YTProxyConfig shared].proxyType == YTPProxyTypeHTTP) ? @"http" : @"socks5";
    NSString *user = [self trimmedText:self.userCell.field.text];
    NSString *pass = self.passCell.field.text ?: @"";
    NSString *authority = host;
    if (user.length > 0) {
        // 凭证里的 : @ / 做百分号转义，避免粘贴端把 @ 当成 host 分隔符
        NSString *encUser = [user stringByAddingPercentEncodingWithAllowedCharacters:
                             [NSCharacterSet alphanumericCharacterSet]];
        NSString *encPass = [pass stringByAddingPercentEncodingWithAllowedCharacters:
                             [NSCharacterSet alphanumericCharacterSet]];
        authority = (pass.length > 0)
            ? [NSString stringWithFormat:@"%@:%@@%@", encUser, encPass, host]
            : [NSString stringWithFormat:@"%@@%@", encUser, host];
    }

    NSString *link = [NSString stringWithFormat:@"%@://%@:%ld",
                      scheme, authority, (long)port];
    [UIPasteboard generalPasteboard].string = link;
    YTPShowToast(@"已复制代理链接，可在其他 App 里粘贴");
}

- (void)clearLogTapped {
    UIAlertController *sheet =
        [UIAlertController alertControllerWithTitle:@"清空日志"
                                            message:@"会把当前日志文件截断，之后继续往同一个文件写。"
                                     preferredStyle:UIAlertControllerStyleActionSheet];

    __weak typeof(self) weakSelf = self;
    [sheet addAction:[UIAlertAction actionWithTitle:@"清空"
                                              style:UIAlertActionStyleDestructive
                                            handler:^(UIAlertAction *action) {
        YTPLogClear();
        YTPShowToast(@"日志已清空");
        [weakSelf.tableView reloadData];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];

    sheet.popoverPresentationController.sourceView = self.view;
    sheet.popoverPresentationController.sourceRect =
        CGRectMake(CGRectGetMidX(self.view.bounds), CGRectGetMidY(self.view.bounds), 1, 1);
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)resetTapped {
    UIAlertController *sheet =
        [UIAlertController alertControllerWithTitle:@"恢复默认设置"
                                            message:[NSString stringWithFormat:
                                                     @"会把本 App 的配置还原成 %@:%u，"
                                                     @"代理 / QUIC / 视频转发全部关闭，"
                                                     @"Hook 范围回到「全部镜像」",
                                                     YTPDefaultHost, (unsigned int)YTPDefaultPort]
                                     preferredStyle:UIAlertControllerStyleActionSheet];

    __weak typeof(self) weakSelf = self;
    [sheet addAction:[UIAlertAction actionWithTitle:@"恢复默认"
                                              style:UIAlertActionStyleDestructive
                                            handler:^(UIAlertAction *action) {
        [[YTProxyConfig shared] resetToDefaults];
        YTPHookConfigPublish();
        [weakSelf loadFromStore];
        [weakSelf promptRestartAfterSave];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];

    sheet.popoverPresentationController.sourceView = self.view;
    sheet.popoverPresentationController.sourceRect =
        CGRectMake(CGRectGetMidX(self.view.bounds), CGRectGetMidY(self.view.bounds), 1, 1);
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)showLogTapped {
    YTPLogViewController *vc = [[YTPLogViewController alloc] init];
    [self.navigationController pushViewController:vc animated:YES];
}

- (NSString *)trimmedText:(NSString *)text {
    return [text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] ?: @"";
}

- (void)showAlertWithTitle:(NSString *)title message:(NSString *)message {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title
                                                                   message:message
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

#pragma mark - UITableViewDataSource

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return YTPSectionCount;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    switch (section) {
        case YTPSectionSwitch:   return 2;
        case YTPSectionServer:   return 7;
        case YTPSectionAdvanced: return 5;
        case YTPSectionDiagnose: return 6;
        default:                 return 0;
    }
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    switch (section) {
        case YTPSectionSwitch:   return @"开关";
        case YTPSectionServer:   return @"代理服务器";
        case YTPSectionAdvanced: return @"高级";
        case YTPSectionDiagnose: return @"诊断";
        default:                 return nil;
    }
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.section == YTPSectionSwitch) {
        if (indexPath.row == 0) {
            // 状态卡片：点一下测速，测完把结果压成一行显示在这里
            UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle
                                                           reuseIdentifier:nil];
            BOOL on = self.enabledSwitch.isOn;
            cell.textLabel.text = on ? @"● 代理已启用" : @"○ 代理已关闭（直连）";
            cell.textLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
            cell.textLabel.textColor = on ? UIColor.systemGreenColor : UIColor.secondaryLabelColor;
            cell.detailTextLabel.text = self.statusSummary ?: @"点按测速，查看延迟与出口";
            cell.detailTextLabel.font = [UIFont systemFontOfSize:12];
            cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
            // 之前 numberOfLines=1 + TruncatingTail：测速结果一长就被切掉半截，
            // 用户以为只测出「代理可用 94ms」。改成完整换行显示，行高按内容算。
            cell.detailTextLabel.numberOfLines = 0;
            cell.detailTextLabel.lineBreakMode = NSLineBreakByWordWrapping;
            if (self.testing) {
                UIActivityIndicatorView *spinner =
                    [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
                [spinner startAnimating];
                cell.accessoryView = spinner;
            } else {
                cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
            }
            return cell;
        }
        YTProxyConfig *cfg = [YTProxyConfig shared];
        NSString *detail = [NSString stringWithFormat:@"%@ · %@",
                            cfg.endpointDescription,
                            self.enabledSwitch.isOn ? @"已开启" : @"已关闭（直连）"];
        return [self switchCellWithTitle:@"启用代理" detail:detail toggle:self.enabledSwitch];
    }

    if (indexPath.section == YTPSectionServer) {
        if (indexPath.row == 0) {
            YTProxyConfig *cfg = [YTProxyConfig shared];
            NSArray *presets = [cfg presets];
            NSString *current = [NSString stringWithFormat:@"%@:%u", cfg.host, (unsigned int)cfg.port];
            NSString *matched = nil;
            for (NSDictionary *p in presets) {
                NSString *ep = [NSString stringWithFormat:@"%@:%u",
                                [p[@"host"] description], [p[@"port"] unsignedShortValue]];
                if ([ep isEqualToString:current]) { matched = p[@"name"]; break; }
            }
            UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1
                                                           reuseIdentifier:nil];
            cell.textLabel.font = [UIFont systemFontOfSize:16];
            cell.textLabel.text = @"节点预设";
            cell.detailTextLabel.text = matched ?: [NSString stringWithFormat:@"%lu 个已保存", (unsigned long)presets.count];
            cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
            return cell;
        }

        if (indexPath.row == 1) {
            YTProxyConfig *cfg = [YTProxyConfig shared];
            UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1
                                                           reuseIdentifier:nil];
            cell.textLabel.font = [UIFont systemFontOfSize:16];
            cell.textLabel.text = @"协议";
            cell.detailTextLabel.text = (cfg.proxyType == YTPProxyTypeHTTP) ? @"HTTP" : @"SOCKS5";
            cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
            return cell;
        }

        if (indexPath.row == 6) {
            // 复制代理链接：把当前配置拼成 socks5://user:pass@host:port，
            // 在另一个 App 里点「粘贴」即可原样导入（协议/地址/端口/凭证全带过去）。
            UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault
                                                           reuseIdentifier:nil];
            cell.textLabel.font = [UIFont systemFontOfSize:16];
            cell.textLabel.text = @"复制代理链接（给其他 App 用）";
            cell.textLabel.textColor = UIColor.systemBlueColor;
            cell.textLabel.textAlignment = NSTextAlignmentCenter;
            return cell;
        }

        switch (indexPath.row - 2) {
            case 0:  return self.hostCell;
            case 1:  return self.portCell;
            case 2:  return self.userCell;
            default: return self.passCell;
        }
    }

    if (indexPath.section == YTPSectionAdvanced) {
        if (indexPath.row == 0) {
            return [self switchCellWithTitle:@"阻断 QUIC"
                                      detail:@"拒掉 UDP 443，逼 App 回落 TCP"
                                      toggle:self.quicSwitch];
        }

        if (indexPath.row == 1) {
            return [self switchCellWithTitle:@"视频转发"
                                      detail:@"视频地址改走本机端口，由插件经代理取流"
                                      toggle:self.videoSwitch];
        }

        if (indexPath.row == 2) {
            return [self switchCellWithTitle:@"全量改写视频地址"
                                      detail:@"不看后缀/CDN，一律改写（仅当视频仍直连时开）"
                                      toggle:self.videoAllSwitch];
        }

        if (indexPath.row == 3) {
            return [self switchCellWithTitle:@"启动提示"
                                      detail:@"进入 App 时提示一次当前代理状态"
                                      toggle:self.noticeSwitch];
        }

        UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle
                                                       reuseIdentifier:nil];
        cell.textLabel.font = [UIFont systemFontOfSize:16];
        cell.textLabel.text = @"Hook 范围";
        cell.detailTextLabel.font = [UIFont systemFontOfSize:12];
        cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
        cell.detailTextLabel.numberOfLines = 2;
        cell.detailTextLabel.text = [NSString stringWithFormat:@"当前：%@",
                                     YTPHookScopeName([YTProxyConfig shared].hookScope)];
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        return cell;
    }

    if (indexPath.section == YTPSectionDiagnose) {
        if (indexPath.row == 0) {
            UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1
                                                           reuseIdentifier:nil];
            cell.textLabel.font = [UIFont systemFontOfSize:16];
            cell.textLabel.text = @"日志等级";
            cell.detailTextLabel.text = YTPLogLevelName((YTPLogLevel)[YTProxyConfig shared].logLevel);
            cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
            return cell;
        }

        UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault
                                                       reuseIdentifier:nil];
        cell.textLabel.font = [UIFont systemFontOfSize:16];

        if (indexPath.row == 1) {
            cell.textLabel.text = self.testing ? @"正在测速…" : @"测速与出口信息";
            cell.textLabel.textColor = self.view.tintColor;
            if (self.testing) {
                UIActivityIndicatorView *spinner =
                    [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
                [spinner startAnimating];
                cell.accessoryView = spinner;
            } else {
                cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
            }
        } else if (indexPath.row == 2) {
            cell.textLabel.text = @"端到端自检（真实 HTTPS）";
            cell.textLabel.textColor = self.view.tintColor;
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        } else if (indexPath.row == 3) {
            cell.textLabel.text = @"查看运行日志";
            cell.textLabel.textColor = self.view.tintColor;
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        } else if (indexPath.row == 4) {
            cell.textLabel.text = @"清空日志";
            cell.textLabel.textColor = self.view.tintColor;
        } else {
            cell.textLabel.text = @"恢复默认设置";
            cell.textLabel.textColor = UIColor.systemRedColor;
        }
        return cell;
    }

    return [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
}

- (UITableViewCell *)switchCellWithTitle:(NSString *)title detail:(NSString *)detail toggle:(UISwitch *)toggle {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle
                                                   reuseIdentifier:nil];
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    cell.textLabel.text = title;
    cell.textLabel.font = [UIFont systemFontOfSize:16];
    cell.detailTextLabel.text = detail;
    cell.detailTextLabel.font = [UIFont systemFontOfSize:12];
    cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
    cell.detailTextLabel.numberOfLines = 2;
    cell.accessoryView = toggle;
    return cell;
}

#pragma mark - UITableViewDelegate

- (CGFloat)tableView:(UITableView *)tableView heightForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.section == YTPSectionSwitch) {
        if (indexPath.row != 0) return 64.0;
        // 状态卡片：标题一行 + 摘要（可能两行），按实际内容撑高，不再固定 64 截断。
        NSString *summary = self.statusSummary ?: @"点按测速，查看延迟与出口";
        CGFloat width = MAX(160.0, tableView.bounds.size.width - 92.0);  // 减去左右边距与箭头
        CGRect rect = [summary boundingRectWithSize:CGSizeMake(width, CGFLOAT_MAX)
                                            options:NSStringDrawingUsesLineFragmentOrigin | NSStringDrawingUsesFontLeading
                                         attributes:@{ NSFontAttributeName: [UIFont systemFontOfSize:12] }
                                            context:nil];
        return MAX(64.0, ceil(rect.size.height) + 44.0);   // 标题 22 + 上下留白
    }
    if (indexPath.section == YTPSectionAdvanced) return indexPath.row == 4 ? 52.0 : 64.0;
    if (indexPath.section == YTPSectionDiagnose) return 52.0;
    return 52.0;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];

    if (indexPath.section == YTPSectionSwitch && indexPath.row == 0) {
        [self testTapped];
        return;
    }

    if (indexPath.section == YTPSectionServer) {
        if (indexPath.row == 0) {
            [self presetsTapped];
            return;
        }
        if (indexPath.row == 1) {
            [self protocolTapped];
            return;
        }
        if (indexPath.row == 6) {
            [self copyEndpointTapped];
            return;
        }
        UITableViewCell *cell = [tableView cellForRowAtIndexPath:indexPath];
        if ([cell isKindOfClass:[YTPFieldCell class]]) {
            [((YTPFieldCell *)cell).field becomeFirstResponder];
        }
        return;
    }

    if (indexPath.section == YTPSectionAdvanced && indexPath.row == 4) {
        [self scopeTapped];
        return;
    }

    if (indexPath.section == YTPSectionDiagnose) {
        if (indexPath.row == 0) {
            [self logLevelTapped];
            return;
        }
        if (indexPath.row == 1) {
            [self testTapped];
        } else if (indexPath.row == 2) {
            [self selfTestTapped];
        } else if (indexPath.row == 3) {
            [self showLogTapped];
        } else if (indexPath.row == 4) {
            [self clearLogTapped];
        } else if (indexPath.row == 5) {
            [self resetTapped];
        }
    }
}

#pragma mark - 分组说明文字

- (NSString *)footerTextForSection:(NSInteger)section {
    switch (section) {
        case YTPSectionSwitch: {
            NSString *summary = YTPHookSummary();
            BOOL dead = [summary containsString:@"安全模式"] || [summary containsString:@"未挂载"];
            int lpTotal = YTPLocalProxyTotalCount();
            NSString *lp = (lpTotal > 0)
                ? [NSString stringWithFormat:@"\n本机代理接管：累计 %d 条，当前 %d 条",
                   lpTotal, YTPLocalProxyActiveCount()]
                : @"";
            // 分层显示：会话层管首页 / 列表 / 缩略图（NSURLSession），
            // 视频转发管 AVFoundation 的媒体，隧道层管自己建 TCP 的连接。
            // 分开列，用户能一眼看出是哪一层没生效。
            NSString *layers = [NSString stringWithFormat:
                @"\n会话层（首页/列表）：%@\n隧道层（低级 CONNECT）：%@\n视频转发（AVFoundation）：%@\n系统代理层：%@\nconnect 命中：%d 次%@",
                (YTPSessionProxyInstalled() && [YTProxyConfig shared].enabled
                 && [YTProxyConfig shared].hookScope > YTP_SCOPE_OFF)
                    ? [NSString stringWithFormat:@"已启用（注入 %d 次 · 读字典 %d 次）",
                       YTPSessionProxyInjectCount(), YTPSessionProxyGetterReads()]
                    : @"未启用",
                dead ? @"未挂载" : [NSString stringWithFormat:@"已挂载（%@）", summary],
                ![YTProxyConfig shared].videoRelay
                    ? @"已关闭"
                    : (![YTProxyConfig shared].enabled
                        ? @"代理未启用，暂不生效"
                        : YTPMediaRelayStatusLine()),
                (YTPLocalProxyListenerPort() > 0)
                    ? [NSString stringWithFormat:@"127.0.0.1:%d（被查询 %d 次 · 收到 %d 条）",
                       YTPLocalProxyListenerPort(), YTPSystemProxyHitCount(),
                       YTPLocalProxyTotalCount()]
                    : @"尚未启动（视频请求过系统代理后才会起）",
                YTPConnectHitCount(),
                // 0 次很常见（CFNetwork 自建连接不走 connect），不解释一下会被当成故障
                (YTPConnectHitCount() == 0 && [YTProxyConfig shared].hookScope > YTP_SCOPE_OFF)
                    ? @"（很多 App 如此，属正常）" : @""];
            return [NSString stringWithFormat:
                    @"App：%@%@%@%@\n双指长按屏幕可再次打开本页，配置只在本 App 内生效",
                    YTPCurrentBundleID(), layers, lp,
                    dead ? @"\n⚠️ 隧道层没挂上：自己建 TCP 的连接拦不到；会话层与视频转发不受影响" : @""];
        }
        case YTPSectionServer:
            return [NSString stringWithFormat:@"协议：%@。服务器支持 IP 或域名；用户名、密码留空即无认证。\n「复制代理链接」把当前配置拼成 socks5://… 放进剪贴板，在另一个 App 点「粘贴」即可导入（含账号密码）。\n⚠️ 保存后会自动关闭 App：NSURLSession 的代理字典在 session 建立时就固定下来了，已存在的长连接不会切换，重开才生效。",
                    [YTProxyConfig shared].proxyType == YTPProxyTypeHTTP ? @"HTTP（CONNECT 隧道）" : @"SOCKS5"];
        case YTPSectionAdvanced: {
            NSString *video;
            if (![YTProxyConfig shared].videoRelay) {
                video = @"视频转发：已关闭 —— 视频会直连，国内网络下通常播不出来。";
            } else if (![YTProxyConfig shared].enabled) {
                video = @"视频转发：等代理启用后才生效。";
            } else {
                video = [NSString stringWithFormat:@"视频转发：%@", YTPMediaRelayStatusLine()];
            }
            return [NSString stringWithFormat:
                    @"阻断 QUIC：很多 App 默认走 HTTP/3（UDP 443），不拦会绕过代理直连。\n"
                    @"%@\n"
                    @"视频转发只改判定为媒体的地址（m3u8/mp4/ts 等后缀、常见媒体 CDN、"
                    @"含 /video/ 这类线索的路径），接口与图片不受影响；"
                    @"地址看不出是媒体时才需要开「全量改写」。\n"
                    @"Hook 范围：%@ —— 关掉之后代理一定不生效，只保留设置界面。",
                    video, YTPHookScopeName([YTProxyConfig shared].hookScope)];
        }
        case YTPSectionDiagnose:
            return self.testResult ?: [NSString stringWithFormat:
                    @"测速会先量到代理的握手，再用真实 HTTPS 取一条出口信息（经 %@:%u）。\n"
                    @"日志「基本」只写启动骨架和异常；排查时切到「完整」，平时用「基本」最流畅。",
                    kYTPTestTargetHost, (unsigned int)kYTPTestTargetPort];
        default:
            return nil;
    }
}

- (CGFloat)tableView:(UITableView *)tableView heightForFooterInSection:(NSInteger)section {
    NSString *text = [self footerTextForSection:section];
    if (text.length == 0) return 8.0;

    CGFloat width = tableView.bounds.size.width - 40.0;
    CGRect rect = [text boundingRectWithSize:CGSizeMake(width, CGFLOAT_MAX)
                                     options:NSStringDrawingUsesLineFragmentOrigin
                                  attributes:@{ NSFontAttributeName: [UIFont systemFontOfSize:12] }
                                     context:nil];
    return ceil(rect.size.height) + 18.0;
}

- (UIView *)tableView:(UITableView *)tableView viewForFooterInSection:(NSInteger)section {
    NSString *text = [self footerTextForSection:section];
    if (text.length == 0) return nil;

    UILabel *label = [[UILabel alloc] initWithFrame:CGRectZero];
    label.text = text;
    label.font = [UIFont systemFontOfSize:12];
    label.textColor = UIColor.secondaryLabelColor;
    label.numberOfLines = 0;
    label.textAlignment = NSTextAlignmentLeft;
    return label;
}

#pragma mark - UITextFieldDelegate

- (BOOL)textFieldShouldReturn:(UITextField *)textField {
    [textField resignFirstResponder];
    return YES;
}

#pragma mark - 键盘遮挡

- (void)keyboardWillChange:(NSNotification *)notification {
    NSDictionary *info = notification.userInfo;
    CGRect endFrame = [info[UIKeyboardFrameEndUserInfoKey] CGRectValue];
    NSTimeInterval duration = [info[UIKeyboardAnimationDurationUserInfoKey] doubleValue];

    CGRect converted = [self.view convertRect:endFrame fromView:nil];
    CGFloat overlap = MAX(0.0, CGRectGetMaxY(self.view.bounds) - CGRectGetMinY(converted));

    UIEdgeInsets inset = self.tableView.contentInset;
    inset.bottom = overlap;
    self.tableView.contentInset = inset;
    self.tableView.scrollIndicatorInsets = inset;

    [UIView animateWithDuration:duration animations:^{
        [self.view layoutIfNeeded];
    }];
}

@end

#pragma mark - 日志查看

@implementation YTPLogViewController

static const CGFloat kYTPLogRowMin   = 20.0;
static const CGFloat kYTPLogRowMax   = 88.0;   // 单行最多约 5 行，超长行点一下复制看全文

- (void)viewDidLoad {
    [super viewDidLoad];

    self.title = @"运行日志";
    self.view.backgroundColor = UIColor.systemBackgroundColor;

    self.lines = [[self logText] componentsSeparatedByString:@"\n"];
    // 0 = 还没算过。不能用「填满默认值」的做法，否则先滚到后面的行时
    // 前面的行会被填成默认值，之后再也不会算真实高度。
    NSMutableArray *h = [NSMutableArray arrayWithCapacity:self.lines.count];
    for (NSUInteger i = 0; i < self.lines.count; i++) [h addObject:@(0)];
    self.heights = h;

    UITableView *tv = [[UITableView alloc] initWithFrame:self.view.bounds
                                                   style:UITableViewStylePlain];
    tv.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    tv.dataSource = self;
    tv.delegate = self;
    tv.separatorStyle = UITableViewCellSeparatorStyleNone;
    tv.rowHeight = kYTPLogRowMin;
    tv.estimatedRowHeight = kYTPLogRowMin;
    [tv registerClass:[YTPLogLineCell class] forCellReuseIdentifier:@"YTPLogLine"];
    [self.view addSubview:tv];

    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithTitle:@"复制"
                                         style:UIBarButtonItemStylePlain
                                        target:self
                                        action:@selector(copyTapped)];
}

#pragma mark - 日志表格

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return self.lines.count;
}

- (CGFloat)tableView:(UITableView *)tableView heightForRowAtIndexPath:(NSIndexPath *)indexPath {
    NSUInteger i = (NSUInteger)indexPath.row;
    if (i >= self.heights.count) return kYTPLogRowMin;
    CGFloat cached = self.heights[i].doubleValue;
    if (cached > 0) return cached;              // O(1) 查表

    // 懒算一次：只有滚到可见区域的行才算，算完缓存，之后再滚不再重复。
    // 段落样式必须与 cell 的 CharWrapping 一致，否则算出来的高度和实际渲染对不上。
    CGFloat width = MAX(1.0, CGRectGetWidth(tableView.bounds) - 24.0);
    NSString *line = self.lines[i];
    NSMutableParagraphStyle *p = [[NSMutableParagraphStyle alloc] init];
    p.lineBreakMode = NSLineBreakByCharWrapping;
    CGRect r = [line boundingRectWithSize:CGSizeMake(width, CGFLOAT_MAX)
                                  options:NSStringDrawingUsesLineFragmentOrigin | NSStringDrawingUsesFontLeading
                               attributes:@{ NSFontAttributeName: ([UIFont fontWithName:@"Menlo" size:11]
                                                                    ?: [UIFont systemFontOfSize:11]),
                                              NSParagraphStyleAttributeName: p }
                                  context:nil];
    CGFloat h = MIN(kYTPLogRowMax, MAX(kYTPLogRowMin, ceil(r.size.height) + 8.0));
    self.heights[i] = @(h);
    return h;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    YTPLogLineCell *cell = [tableView dequeueReusableCellWithIdentifier:@"YTPLogLine"
                                                           forIndexPath:indexPath];
    cell.lineLabel.text = self.lines[(NSUInteger)indexPath.row];
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [UIPasteboard generalPasteboard].string = self.lines[(NSUInteger)indexPath.row];
    YTPShowToast(@"已复制这一行");
}

- (NSString *)logText {
    NSString *text = [NSString stringWithFormat:
        @"App：%@\n"
        @"引擎：%@\n"
        @"Hook 范围：%@\n"
        @"代理协议：%@\n"
        @"代理开关：%@\n"
        @"日志等级：%@\n"
        @"日志文件：%@\n"
        @"写失败的路径：\n%@\n"
        @"\n—— 日志 ——\n%@",
        YTPCurrentBundleID(),
        YTPHookSummary(),
        YTPHookScopeName([YTProxyConfig shared].hookScope),
        [YTProxyConfig shared].proxyType == YTPProxyTypeHTTP ? @"HTTP" : @"SOCKS5",
        [YTProxyConfig shared].enabled ? @"开" : @"关",
        YTPLogLevelName((YTPLogLevel)[YTProxyConfig shared].logLevel),
        YTPLogFilePath() ?: @"（一个都没写成功，下面是内存缓冲）",
        YTPLogPathAttempts(),
        [YTProxyConfig shared].logLevel == YTPLogLevelNone
            // 等级=无 时下面这段很可能是上次会话留下的内容，别让用户以为现在还在记
            ? @"（当前等级为「无」，不写新日志；下面是历史内容，切到「基本」或「完整」后才会继续追加）"
            : YTPLogTail(64 * 1024)];
    return text;
}

- (void)copyTapped {
    UIPasteboard.generalPasteboard.string = [self logText];
    YTPShowToast(@"日志已复制到剪贴板");
}

@end
