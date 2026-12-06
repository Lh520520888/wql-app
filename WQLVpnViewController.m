//
//  WQLVpnViewController.m
//  注册成功后的主界面：北极星 VPN。
//
//  连接走真实的 NEPacketTunnelProvider（PlugIns/PolarisTunnel.appex），
//  线路 = 同一台隧道服务器的不同 UDP 端口；延迟为真实 UDP 探测结果，
//  流量统计读取系统 utun 接口计数。采集链路在 WQLViewController 里独立运行，
//  本页只负责建隧道，不参与采集。
//

#import "WQLVpnViewController.h"
#import "WQLLog.h"
#import <NetworkExtension/NetworkExtension.h>
#import <QuartzCore/QuartzCore.h>
#import <sys/socket.h>
#import <sys/select.h>
#import <netinet/in.h>
#import <arpa/inet.h>
#import <ifaddrs.h>
#import <net/if_var.h>
#import <unistd.h>
#import <string.h>
#import <stdlib.h>
#import <math.h>

// ===== 隧道配置（换服务器只改这三处）=====
static NSString * const kPolarisServerIP = @"38.76.169.26";
static NSString * const kPolarisTunnelBundleID = @"com.jqkj.app.tunnel";
static NSString * const kPolarisPSK =
    @"0c87926cca56e69b6bb9ee3947958cf8b71cb1a804c21037e58e02e6b9f6d90f";

static const uint16_t kPolarisBasePort = 51820;
static const int kPolarisNodeCount = 6;

typedef NS_ENUM(NSInteger, WQLVpnState) {
    WQLVpnStateIdle = 0,
    WQLVpnStateConnecting,
    WQLVpnStateConnected,
};

static UIColor *WQLRGB(uint32_t v) {
    return [UIColor colorWithRed:((v >> 16) & 0xFF) / 255.0
                           green:((v >> 8) & 0xFF) / 255.0
                            blue:(v & 0xFF) / 255.0
                           alpha:1.0];
}

static UIColor *WQLRGBA(uint32_t v, CGFloat a) {
    return [UIColor colorWithRed:((v >> 16) & 0xFF) / 255.0
                           green:((v >> 8) & 0xFF) / 255.0
                            blue:(v & 0xFF) / 255.0
                           alpha:a];
}

/// 真实 UDP 探测：发 PLR0 + 8 字节，等回执，返回毫秒；失败返回 -1
static double WQLProbeRTT(NSString *host, uint16_t port, NSTimeInterval timeout) {
    int fd = socket(AF_INET, SOCK_DGRAM, 0);
    if (fd < 0) return -1;

    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_port = htons(port);
    if (inet_pton(AF_INET, host.UTF8String, &addr.sin_addr) != 1) {
        close(fd);
        return -1;
    }

    uint8_t ping[12];
    memcpy(ping, "PLR0", 4);
    uint64_t now = (uint64_t)([NSDate date].timeIntervalSince1970 * 1000);
    for (int i = 0; i < 8; i++) ping[4 + i] = (uint8_t)(now >> (56 - 8 * i));

    NSTimeInterval t0 = [NSDate date].timeIntervalSince1970;
    if (sendto(fd, ping, sizeof(ping), 0, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
        close(fd);
        return -1;
    }

    fd_set set;
    FD_ZERO(&set);
    FD_SET(fd, &set);
    struct timeval tv;
    tv.tv_sec = (time_t)timeout;
    tv.tv_usec = (suseconds_t)((timeout - (time_t)timeout) * 1e6);

    double ms = -1;
    if (select(fd + 1, &set, NULL, NULL, &tv) > 0) {
        uint8_t buf[64];
        ssize_t n = recv(fd, buf, sizeof(buf), 0);
        if (n >= 12 && memcmp(buf, "PLR0", 4) == 0) {
            ms = ([NSDate date].timeIntervalSince1970 - t0) * 1000.0;
        }
    }
    close(fd);
    return ms;
}

#pragma mark - 线路模型

@interface WQLVpnServer : NSObject
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *code;
@property (nonatomic, copy) NSString *region;
@property (nonatomic, assign) uint16_t port;
@property (nonatomic, assign) double latency;       // -1 表示未测到
@property (nonatomic, assign) NSInteger load;
@end

@implementation WQLVpnServer
@end

#pragma mark - 线路行

@interface WQLVpnServerRow : UIControl
@property (nonatomic, strong) WQLVpnServer *server;
@property (nonatomic, strong) UILabel *nameLabel;
@property (nonatomic, strong) UILabel *codeLabel;
@property (nonatomic, strong) UILabel *latencyLabel;
@property (nonatomic, strong) UIView *loadTrack;
@property (nonatomic, strong) UIView *loadFill;
@property (nonatomic, strong) UIView *checkDot;
- (void)setSelectedStyle:(BOOL)selected;
- (void)refreshLatency;
@end

@implementation WQLVpnServerRow {
    UIView *_bg;
    NSLayoutConstraint *_fillWidth;
}

- (instancetype)initWithServer:(WQLVpnServer *)server {
    if (self = [super initWithFrame:CGRectZero]) {
        _server = server;
        self.translatesAutoresizingMaskIntoConstraints = NO;

        _bg = [UIView new];
        _bg.translatesAutoresizingMaskIntoConstraints = NO;
        _bg.backgroundColor = WQLRGBA(0xFFFFFF, 0.04);
        _bg.layer.cornerRadius = 14;
        _bg.layer.borderWidth = 1;
        _bg.layer.borderColor = WQLRGBA(0xFFFFFF, 0.06).CGColor;
        _bg.userInteractionEnabled = NO;
        [self addSubview:_bg];

        _nameLabel = [UILabel new];
        _nameLabel.translatesAutoresizingMaskIntoConstraints = NO;
        _nameLabel.text = server.name;
        _nameLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
        _nameLabel.textColor = WQLRGB(0xF2F5FB);
        [self addSubview:_nameLabel];

        _codeLabel = [UILabel new];
        _codeLabel.translatesAutoresizingMaskIntoConstraints = NO;
        _codeLabel.text = [NSString stringWithFormat:@"%@ · %@", server.code, server.region];
        _codeLabel.font = [UIFont systemFontOfSize:11 weight:UIFontWeightMedium];
        _codeLabel.textColor = WQLRGB(0x6B7793);
        [self addSubview:_codeLabel];

        _latencyLabel = [UILabel new];
        _latencyLabel.translatesAutoresizingMaskIntoConstraints = NO;
        _latencyLabel.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightMedium];
        _latencyLabel.textAlignment = NSTextAlignmentRight;
        [self addSubview:_latencyLabel];

        _loadTrack = [UIView new];
        _loadTrack.translatesAutoresizingMaskIntoConstraints = NO;
        _loadTrack.backgroundColor = WQLRGBA(0xFFFFFF, 0.07);
        _loadTrack.layer.cornerRadius = 2;
        [self addSubview:_loadTrack];

        _loadFill = [UIView new];
        _loadFill.translatesAutoresizingMaskIntoConstraints = NO;
        _loadFill.layer.cornerRadius = 2;
        [_loadTrack addSubview:_loadFill];

        _checkDot = [UIView new];
        _checkDot.translatesAutoresizingMaskIntoConstraints = NO;
        _checkDot.layer.cornerRadius = 5;
        _checkDot.layer.borderWidth = 1.5;
        _checkDot.layer.borderColor = WQLRGBA(0xFFFFFF, 0.22).CGColor;
        [self addSubview:_checkDot];

        _fillWidth = [_loadFill.widthAnchor constraintEqualToConstant:29];

        [NSLayoutConstraint activateConstraints:@[
            [_bg.topAnchor constraintEqualToAnchor:self.topAnchor],
            [_bg.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
            [_bg.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
            [_bg.bottomAnchor constraintEqualToAnchor:self.bottomAnchor],

            [_checkDot.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:14],
            [_checkDot.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
            [_checkDot.widthAnchor constraintEqualToConstant:10],
            [_checkDot.heightAnchor constraintEqualToConstant:10],

            [_nameLabel.leadingAnchor constraintEqualToAnchor:_checkDot.trailingAnchor constant:12],
            [_nameLabel.topAnchor constraintEqualToAnchor:self.topAnchor constant:13],

            [_codeLabel.leadingAnchor constraintEqualToAnchor:_nameLabel.leadingAnchor],
            [_codeLabel.topAnchor constraintEqualToAnchor:_nameLabel.bottomAnchor constant:2],
            [_codeLabel.bottomAnchor constraintEqualToAnchor:self.bottomAnchor constant:-13],

            [_latencyLabel.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-14],
            [_latencyLabel.centerYAnchor constraintEqualToAnchor:_nameLabel.centerYAnchor],
            [_latencyLabel.widthAnchor constraintEqualToConstant:58],

            [_loadTrack.trailingAnchor constraintEqualToAnchor:_latencyLabel.trailingAnchor],
            [_loadTrack.topAnchor constraintEqualToAnchor:_latencyLabel.bottomAnchor constant:5],
            [_loadTrack.widthAnchor constraintEqualToConstant:58],
            [_loadTrack.heightAnchor constraintEqualToConstant:4],

            [_loadFill.leadingAnchor constraintEqualToAnchor:_loadTrack.leadingAnchor],
            [_loadFill.topAnchor constraintEqualToAnchor:_loadTrack.topAnchor],
            [_loadFill.bottomAnchor constraintEqualToAnchor:_loadTrack.bottomAnchor],
            _fillWidth,
        ]];

        [self refreshLatency];
    }
    return self;
}

- (void)refreshLatency {
    if (self.server.latency < 0) {
        self.latencyLabel.text = @"-- ms";
        self.latencyLabel.textColor = WQLRGB(0x5B667E);
        _loadFill.backgroundColor = WQLRGB(0x3B7BFF);
        _fillWidth.constant = 0;
    } else {
        long v = (long)lround(self.server.latency);
        self.latencyLabel.text = [NSString stringWithFormat:@"%ld ms", v];
        self.latencyLabel.textColor = v < 80 ? WQLRGB(0x2EE6A8)
                                   : v < 180 ? WQLRGB(0x8FA0BD) : WQLRGB(0xFF9F43);
        NSInteger load = MIN(96, MAX(4, v / 3));
        self.server.load = load;
        _loadFill.backgroundColor = load > 70 ? WQLRGB(0xFF9F43) : WQLRGB(0x38E8FF);
        _fillWidth.constant = 58.0 * load / 100.0;
    }
    [_loadFill.superview setNeedsLayout];
}

- (void)setSelectedStyle:(BOOL)selected {
    _bg.backgroundColor = selected ? WQLRGBA(0x3B7BFF, 0.16) : WQLRGBA(0xFFFFFF, 0.04);
    _bg.layer.borderColor = (selected ? WQLRGBA(0x3B7BFF, 0.55) : WQLRGBA(0xFFFFFF, 0.06)).CGColor;
    _checkDot.layer.borderColor = (selected ? WQLRGB(0x38E8FF) : WQLRGBA(0xFFFFFF, 0.22)).CGColor;
    _checkDot.backgroundColor = selected ? WQLRGB(0x38E8FF) : [UIColor clearColor];
}

- (void)setHighlighted:(BOOL)highlighted {
    [super setHighlighted:highlighted];
    self.alpha = highlighted ? 0.7 : 1.0;
}

@end

#pragma mark - 主界面

@interface WQLVpnViewController ()
@property (nonatomic, assign) WQLVpnState state;
@property (nonatomic, strong) UIScrollView *scroll;
@property (nonatomic, strong) CAGradientLayer *bgLayer;

@property (nonatomic, strong) UIView *ringHost;
@property (nonatomic, strong) CAShapeLayer *trackLayer;
@property (nonatomic, strong) CAShapeLayer *progressLayer;
@property (nonatomic, strong) UIButton *powerButton;
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) UILabel *subStatusLabel;

@property (nonatomic, strong) UILabel *durationLabel;
@property (nonatomic, strong) UILabel *downLabel;
@property (nonatomic, strong) UILabel *upLabel;
@property (nonatomic, strong) UILabel *ipLabel;

@property (nonatomic, strong) NSMutableArray<WQLVpnServerRow *> *rows;
@property (nonatomic, strong) NSArray<WQLVpnServer *> *servers;
@property (nonatomic, strong) WQLVpnServer *current;

@property (nonatomic, strong) NETunnelProviderManager *manager;
@property (nonatomic, assign) BOOL busy;
@property (nonatomic, assign) BOOL probing;

@property (nonatomic, strong) NSTimer *ticker;
@property (nonatomic, assign) NSTimeInterval startedAt;
@property (nonatomic, assign) double downBytes;
@property (nonatomic, assign) double upBytes;
@property (nonatomic, assign) NSInteger seconds;
@property (nonatomic, copy) NSString *tunnelIP;
@end

@implementation WQLVpnViewController

- (UIStatusBarStyle)preferredStatusBarStyle {
    return UIStatusBarStyleLightContent;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = WQLRGB(0x05070F);
    self.state = WQLVpnStateIdle;

    [self buildServers];
    [self buildBackground];
    [self buildContent];
    [self restoreManager];
    [self probeAllNodes];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    [(UIScrollView *)self.scroll flashScrollIndicators];
}

- (void)dealloc {
    [_ticker invalidate];
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

#pragma mark - 数据

- (void)buildServers {
    NSArray *defs = @[
        @[@"香港", @"HK-01", @"亚太 · 港岛", @24],
        @[@"日本", @"JP-03", @"亚太 · 东京", @41],
        @[@"新加坡", @"SG-02", @"亚太 · 狮城", @33],
        @[@"美国", @"US-07", @"北美 · 洛杉矶", @62],
        @[@"德国", @"DE-04", @"欧洲 · 法兰克福", @47],
        @[@"英国", @"UK-01", @"欧洲 · 伦敦", @55],
    ];
    NSMutableArray *list = [NSMutableArray array];
    for (NSUInteger i = 0; i < defs.count && i < kPolarisNodeCount; i++) {
        NSArray *d = defs[i];
        WQLVpnServer *s = [WQLVpnServer new];
        s.name = d[0];
        s.code = d[1];
        s.region = d[2];
        s.port = (uint16_t)(kPolarisBasePort + i);
        s.latency = -1;
        s.load = [d[3] integerValue];
        [list addObject:s];
    }
    self.servers = list;

    NSInteger saved = [[NSUserDefaults standardUserDefaults] integerForKey:@"polaris.node"];
    if (saved < 0 || saved >= (NSInteger)list.count) saved = 0;
    self.current = list[saved];
    self.tunnelIP = [self computeTunnelIP];
}

/// 每台设备固定一个 10.66.x.y，避免多设备撞同一个内网地址
- (NSString *)computeTunnelIP {
    NSString *idfv = [UIDevice currentDevice].identifierForVendor.UUIDString ?: @"";
    unsigned long h = 5381;
    for (NSUInteger i = 0; i < idfv.length; i++) {
        h = ((h << 5) + h) + (unsigned long)[idfv characterAtIndex:i];
    }
    unsigned int c = (unsigned int)(h & 0xFFFF);
    unsigned int x = (c % 254) + 2;         // 2..255
    unsigned int y = ((c >> 8) % 254) + 2;
    return [NSString stringWithFormat:@"10.66.%u.%u", x, y];
}

#pragma mark - 背景

- (void)buildBackground {
    CAGradientLayer *bg = [CAGradientLayer layer];
    bg.colors = @[(id)WQLRGB(0x070C1A).CGColor,
                  (id)WQLRGB(0x0B1430).CGColor,
                  (id)WQLRGB(0x05070F).CGColor];
    bg.locations = @[@0.0, @0.45, @1.0];
    bg.startPoint = CGPointMake(0.1, 0.0);
    bg.endPoint = CGPointMake(0.9, 1.0);
    [self.view.layer insertSublayer:bg atIndex:0];
    self.bgLayer = bg;
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    self.bgLayer.frame = self.view.bounds;
    [self layoutRing];
}

#pragma mark - 界面

- (void)buildContent {
    UIScrollView *scroll = [UIScrollView new];
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    scroll.alwaysBounceVertical = YES;
    scroll.showsVerticalScrollIndicator = NO;
    [self.view addSubview:scroll];
    self.scroll = scroll;

    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [scroll.topAnchor constraintEqualToAnchor:safe.topAnchor],
        [scroll.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [scroll.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [scroll.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
    ]];

    UIView *content = [UIView new];
    content.translatesAutoresizingMaskIntoConstraints = NO;
    [scroll addSubview:content];
    [NSLayoutConstraint activateConstraints:@[
        [content.topAnchor constraintEqualToAnchor:scroll.topAnchor],
        [content.leadingAnchor constraintEqualToAnchor:scroll.leadingAnchor],
        [content.trailingAnchor constraintEqualToAnchor:scroll.trailingAnchor],
        [content.bottomAnchor constraintEqualToAnchor:scroll.bottomAnchor],
        [content.widthAnchor constraintEqualToAnchor:scroll.widthAnchor],
    ]];

    // ---- 顶部品牌栏 ----
    NSString *iconPath = [[NSBundle mainBundle] pathForResource:@"AppIcon1024" ofType:@"png"];
    UIImage *iconImg = iconPath ? [UIImage imageWithContentsOfFile:iconPath] : nil;
    UIImageView *logo = [[UIImageView alloc] initWithImage:iconImg];
    logo.translatesAutoresizingMaskIntoConstraints = NO;
    logo.layer.cornerRadius = 10;
    logo.clipsToBounds = YES;
    logo.contentMode = UIViewContentModeScaleAspectFill;
    logo.backgroundColor = WQLRGB(0x0B1430);
    [content addSubview:logo];

    UILabel *brand = [UILabel new];
    brand.translatesAutoresizingMaskIntoConstraints = NO;
    brand.text = @"北极星 VPN";
    brand.font = [UIFont systemFontOfSize:18 weight:UIFontWeightBold];
    brand.textColor = WQLRGB(0xF2F5FB);
    [content addSubview:brand];

    UILabel *brandSub = [UILabel new];
    brandSub.translatesAutoresizingMaskIntoConstraints = NO;
    brandSub.attributedText = [[NSAttributedString alloc]
        initWithString:@"POLARIS VPN"
            attributes:@{
                NSFontAttributeName: [UIFont systemFontOfSize:9 weight:UIFontWeightSemibold],
                NSForegroundColorAttributeName: WQLRGBA(0x38E8FF, 0.75),
                NSKernAttributeName: @2.0
            }];
    [content addSubview:brandSub];

    UIButton *gear = [UIButton buttonWithType:UIButtonTypeSystem];
    gear.translatesAutoresizingMaskIntoConstraints = NO;
    [gear setImage:[UIImage systemImageNamed:@"gearshape.fill"] forState:UIControlStateNormal];
    gear.tintColor = WQLRGBA(0xFFFFFF, 0.55);
    [gear addTarget:self action:@selector(onSettings) forControlEvents:UIControlEventTouchUpInside];
    [content addSubview:gear];

    // ---- 连接环 ----
    UIView *ringHost = [UIView new];
    ringHost.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:ringHost];
    self.ringHost = ringHost;

    UIButton *power = [UIButton buttonWithType:UIButtonTypeSystem];
    power.translatesAutoresizingMaskIntoConstraints = NO;
    UIImageSymbolConfiguration *symCfg =
        [UIImageSymbolConfiguration configurationWithPointSize:34 weight:UIImageSymbolWeightRegular];
    UIImage *powerImg = [UIImage systemImageNamed:@"power" withConfiguration:symCfg];
    [power setImage:powerImg forState:UIControlStateNormal];
    power.tintColor = WQLRGB(0xF2F5FB);
    power.backgroundColor = WQLRGBA(0xFFFFFF, 0.06);
    power.layer.cornerRadius = 44;
    power.layer.borderWidth = 1;
    power.layer.borderColor = WQLRGBA(0xFFFFFF, 0.12).CGColor;
    [power addTarget:self action:@selector(onPower) forControlEvents:UIControlEventTouchUpInside];
    [ringHost addSubview:power];
    self.powerButton = power;
    power.imageView.contentMode = UIViewContentModeScaleAspectFit;
    power.contentHorizontalAlignment = UIControlContentHorizontalAlignmentCenter;

    UILabel *status = [UILabel new];
    status.translatesAutoresizingMaskIntoConstraints = NO;
    status.text = @"未连接";
    status.font = [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];
    status.textColor = WQLRGB(0x9AA6BD);
    status.textAlignment = NSTextAlignmentCenter;
    [content addSubview:status];
    self.statusLabel = status;

    UILabel *subStatus = [UILabel new];
    subStatus.translatesAutoresizingMaskIntoConstraints = NO;
    subStatus.text = @"点击上方按钮开始连接";
    subStatus.font = [UIFont systemFontOfSize:12 weight:UIFontWeightRegular];
    subStatus.textColor = WQLRGB(0x5B667E);
    subStatus.textAlignment = NSTextAlignmentCenter;
    subStatus.numberOfLines = 2;
    [content addSubview:subStatus];
    self.subStatusLabel = subStatus;

    // ---- 统计卡 ----
    UIView *stats = [UIView new];
    stats.translatesAutoresizingMaskIntoConstraints = NO;
    stats.backgroundColor = WQLRGBA(0xFFFFFF, 0.035);
    stats.layer.cornerRadius = 16;
    stats.layer.borderWidth = 1;
    stats.layer.borderColor = WQLRGBA(0xFFFFFF, 0.07).CGColor;
    [content addSubview:stats];

    UILabel *durCap = [self captionLabel:@"连接时长"];
    UILabel *downCap = [self captionLabel:@"下载"];
    UILabel *upCap = [self captionLabel:@"上传"];
    [stats addSubview:durCap];
    [stats addSubview:downCap];
    [stats addSubview:upCap];

    self.durationLabel = [self valueLabel:@"00:00"];
    self.downLabel = [self valueLabel:@"0 KB"];
    self.upLabel = [self valueLabel:@"0 KB"];
    for (UILabel *l in @[self.durationLabel, self.downLabel, self.upLabel]) [stats addSubview:l];

    UIView *sep1 = [UIView new];
    sep1.translatesAutoresizingMaskIntoConstraints = NO;
    sep1.backgroundColor = WQLRGBA(0xFFFFFF, 0.06);
    [stats addSubview:sep1];
    UIView *sep2 = [UIView new];
    sep2.translatesAutoresizingMaskIntoConstraints = NO;
    sep2.backgroundColor = WQLRGBA(0xFFFFFF, 0.06);
    [stats addSubview:sep2];

    [NSLayoutConstraint activateConstraints:@[
        [logo.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:20],
        [logo.topAnchor constraintEqualToAnchor:content.topAnchor constant:6],
        [logo.widthAnchor constraintEqualToConstant:38],
        [logo.heightAnchor constraintEqualToConstant:38],

        [brand.leadingAnchor constraintEqualToAnchor:logo.trailingAnchor constant:10],
        [brand.topAnchor constraintEqualToAnchor:logo.topAnchor constant:1],

        [brandSub.leadingAnchor constraintEqualToAnchor:brand.leadingAnchor],
        [brandSub.topAnchor constraintEqualToAnchor:brand.bottomAnchor constant:1],

        [gear.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-18],
        [gear.centerYAnchor constraintEqualToAnchor:logo.centerYAnchor],
        [gear.widthAnchor constraintEqualToConstant:32],
        [gear.heightAnchor constraintEqualToConstant:32],

        [ringHost.topAnchor constraintEqualToAnchor:logo.bottomAnchor constant:22],
        [ringHost.centerXAnchor constraintEqualToAnchor:content.centerXAnchor],
        [ringHost.widthAnchor constraintEqualToConstant:252],
        [ringHost.heightAnchor constraintEqualToConstant:252],

        [power.centerXAnchor constraintEqualToAnchor:ringHost.centerXAnchor],
        [power.centerYAnchor constraintEqualToAnchor:ringHost.centerYAnchor],
        [power.widthAnchor constraintEqualToConstant:88],
        [power.heightAnchor constraintEqualToConstant:88],

        [status.topAnchor constraintEqualToAnchor:ringHost.bottomAnchor constant:6],
        [status.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:24],
        [status.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-24],

        [subStatus.topAnchor constraintEqualToAnchor:status.bottomAnchor constant:5],
        [subStatus.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:24],
        [subStatus.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-24],

        [stats.topAnchor constraintEqualToAnchor:subStatus.bottomAnchor constant:18],
        [stats.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:20],
        [stats.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-20],
        [stats.heightAnchor constraintEqualToConstant:78],
    ]];

    [NSLayoutConstraint activateConstraints:@[
        [durCap.leadingAnchor constraintEqualToAnchor:stats.leadingAnchor],
        [durCap.widthAnchor constraintEqualToAnchor:stats.widthAnchor multiplier:1.0 / 3.0],
        [downCap.leadingAnchor constraintEqualToAnchor:durCap.trailingAnchor],
        [downCap.widthAnchor constraintEqualToAnchor:stats.widthAnchor multiplier:1.0 / 3.0],
        [upCap.leadingAnchor constraintEqualToAnchor:downCap.trailingAnchor],
        [upCap.widthAnchor constraintEqualToAnchor:stats.widthAnchor multiplier:1.0 / 3.0],

        [durCap.topAnchor constraintEqualToAnchor:stats.topAnchor constant:16],
        [downCap.topAnchor constraintEqualToAnchor:durCap.topAnchor],
        [upCap.topAnchor constraintEqualToAnchor:durCap.topAnchor],

        [self.durationLabel.topAnchor constraintEqualToAnchor:durCap.bottomAnchor constant:6],
        [self.durationLabel.centerXAnchor constraintEqualToAnchor:durCap.centerXAnchor],
        [self.downLabel.topAnchor constraintEqualToAnchor:self.durationLabel.topAnchor],
        [self.downLabel.centerXAnchor constraintEqualToAnchor:downCap.centerXAnchor],
        [self.upLabel.topAnchor constraintEqualToAnchor:self.durationLabel.topAnchor],
        [self.upLabel.centerXAnchor constraintEqualToAnchor:upCap.centerXAnchor],

        [sep1.topAnchor constraintEqualToAnchor:stats.topAnchor constant:14],
        [sep1.bottomAnchor constraintEqualToAnchor:stats.bottomAnchor constant:-14],
        [sep1.centerXAnchor constraintEqualToAnchor:downCap.leadingAnchor],
        [sep1.widthAnchor constraintEqualToConstant:1],
        [sep2.topAnchor constraintEqualToAnchor:sep1.topAnchor],
        [sep2.bottomAnchor constraintEqualToAnchor:sep1.bottomAnchor],
        [sep2.centerXAnchor constraintEqualToAnchor:upCap.leadingAnchor],
        [sep2.widthAnchor constraintEqualToConstant:1],
    ]];

    // ---- 线路列表 ----
    UILabel *listTitle = [UILabel new];
    listTitle.translatesAutoresizingMaskIntoConstraints = NO;
    listTitle.attributedText = [[NSAttributedString alloc]
        initWithString:@"线路选择"
            attributes:@{
                NSFontAttributeName: [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold],
                NSForegroundColorAttributeName: WQLRGB(0x6B7793),
                NSKernAttributeName: @1.2
            }];
    [content addSubview:listTitle];

    UIStackView *stack = [UIStackView new];
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 8;
    [content addSubview:stack];

    self.rows = [NSMutableArray array];
    for (WQLVpnServer *s in self.servers) {
        WQLVpnServerRow *row = [[WQLVpnServerRow alloc] initWithServer:s];
        [row addTarget:self action:@selector(onRowTap:) forControlEvents:UIControlEventTouchUpInside];
        [stack addArrangedSubview:row];
        [row.heightAnchor constraintEqualToConstant:62].active = YES;
        [self.rows addObject:row];
    }

    UILabel *foot = [UILabel new];
    foot.translatesAutoresizingMaskIntoConstraints = NO;
    foot.text = @"连接后设备流量将经加密通道转发";
    foot.font = [UIFont systemFontOfSize:11 weight:UIFontWeightRegular];
    foot.textColor = WQLRGBA(0xFFFFFF, 0.22);
    foot.textAlignment = NSTextAlignmentCenter;
    foot.numberOfLines = 0;
    [content addSubview:foot];

    [NSLayoutConstraint activateConstraints:@[
        [listTitle.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:22],
        [listTitle.topAnchor constraintEqualToAnchor:stats.bottomAnchor constant:22],

        [stack.topAnchor constraintEqualToAnchor:listTitle.bottomAnchor constant:10],
        [stack.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:20],
        [stack.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-20],

        [foot.topAnchor constraintEqualToAnchor:stack.bottomAnchor constant:16],
        [foot.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:24],
        [foot.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-24],
        [foot.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-24],
    ]];

    [self updateRowSelection];
}

- (UILabel *)captionLabel:(NSString *)text {
    UILabel *l = [UILabel new];
    l.translatesAutoresizingMaskIntoConstraints = NO;
    l.text = text;
    l.font = [UIFont systemFontOfSize:10.5 weight:UIFontWeightMedium];
    l.textColor = WQLRGB(0x5B667E);
    l.textAlignment = NSTextAlignmentCenter;
    return l;
}

- (UILabel *)valueLabel:(NSString *)text {
    UILabel *l = [UILabel new];
    l.translatesAutoresizingMaskIntoConstraints = NO;
    l.text = text;
    l.font = [UIFont monospacedDigitSystemFontOfSize:15 weight:UIFontWeightSemibold];
    l.textColor = WQLRGB(0xE8EEF9);
    l.textAlignment = NSTextAlignmentCenter;
    return l;
}

#pragma mark - 连接环绘制

- (void)layoutRing {
    if (!self.ringHost || self.ringHost.bounds.size.width <= 0) return;

    if (!self.trackLayer) {
        CGRect b = self.ringHost.bounds;
        CGFloat lineW = 7.0;
        CGRect oval = CGRectInset(b, lineW / 2 + 6, lineW / 2 + 6);
        UIBezierPath *path = [UIBezierPath bezierPathWithOvalInRect:oval];

        CAShapeLayer *track = [CAShapeLayer layer];
        track.path = path.CGPath;
        track.fillColor = [UIColor clearColor].CGColor;
        track.strokeColor = WQLRGBA(0xFFFFFF, 0.08).CGColor;
        track.lineWidth = lineW;
        [self.ringHost.layer addSublayer:track];
        self.trackLayer = track;

        CAShapeLayer *prog = [CAShapeLayer layer];
        prog.path = path.CGPath;
        prog.fillColor = [UIColor clearColor].CGColor;
        prog.strokeColor = WQLRGB(0x38E8FF).CGColor;
        prog.lineWidth = lineW;
        prog.lineCap = kCALineCapRound;
        prog.strokeStart = 0;
        prog.strokeEnd = 0;
        CGAffineTransform rot = CGAffineTransformMakeRotation(-M_PI_2);
        prog.affineTransform = rot;
        prog.frame = b;
        [self.ringHost.layer addSublayer:prog];
        self.progressLayer = prog;

        CAShapeLayer *halo = [CAShapeLayer layer];
        halo.path = [UIBezierPath bezierPathWithOvalInRect:CGRectInset(b, 2, 2)].CGPath;
        halo.fillColor = [UIColor clearColor].CGColor;
        halo.strokeColor = WQLRGBA(0x3B7BFF, 0.18).CGColor;
        halo.lineWidth = 1;
        [self.ringHost.layer insertSublayer:halo below:track];
    }
}

#pragma mark - 隧道管理

- (void)restoreManager {
    __weak typeof(self) weakSelf = self;
    [NETunnelProviderManager loadAllFromPreferencesWithCompletionHandler:
        ^(NSArray<NETunnelProviderManager *> * _Nullable managers, NSError * _Nullable error) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;
        for (NETunnelProviderManager *m in managers) {
            if ([m.protocolConfiguration isKindOfClass:[NETunnelProviderProtocol class]]) {
                NETunnelProviderProtocol *p = (NETunnelProviderProtocol *)m.protocolConfiguration;
                if ([p.providerBundleIdentifier isEqualToString:kPolarisTunnelBundleID]) {
                    [self observeManager:m];
                    break;
                }
            }
        }
        [self reflectStatus];
    }];
}

- (void)observeManager:(NETunnelProviderManager *)m {
    [[NSNotificationCenter defaultCenter] removeObserver:self
                                                    name:NEVPNStatusDidChangeNotification
                                                  object:nil];
    self.manager = m;
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(onVPNStatusChanged:)
                                                 name:NEVPNStatusDidChangeNotification
                                               object:m.connection];
}

- (void)onVPNStatusChanged:(NSNotification *)note {
    [self reflectStatus];
}

- (void)reflectStatus {
    NEVPNStatus st = self.manager ? self.manager.connection.status : NEVPNStatusInvalid;
    switch (st) {
        case NEVPNStatusConnected:
            [self applyConnectedUI];
            break;
        case NEVPNStatusConnecting:
        case NEVPNStatusReasserting:
            [self applyConnectingUI];
            break;
        case NEVPNStatusDisconnecting:
            self.state = WQLVpnStateConnecting;
            self.statusLabel.text = @"正在断开…";
            self.statusLabel.textColor = WQLRGB(0xFF9F43);
            break;
        default:
            [self applyIdleUI:@"点击上方按钮开始连接"];
            break;
    }
}

- (void)startTunnelWithNode:(WQLVpnServer *)node completion:(void (^)(NSError *))completion {
    __weak typeof(self) weakSelf = self;
    [NETunnelProviderManager loadAllFromPreferencesWithCompletionHandler:
        ^(NSArray<NETunnelProviderManager *> * _Nullable managers, NSError * _Nullable error) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;
        if (error) { completion(error); return; }

        NETunnelProviderManager *target = nil;
        for (NETunnelProviderManager *m in managers) {
            if ([m.protocolConfiguration isKindOfClass:[NETunnelProviderProtocol class]]) {
                NETunnelProviderProtocol *p = (NETunnelProviderProtocol *)m.protocolConfiguration;
                if ([p.providerBundleIdentifier isEqualToString:kPolarisTunnelBundleID]) {
                    target = m;
                    break;
                }
            }
        }
        if (!target) target = [NETunnelProviderManager new];

        NETunnelProviderProtocol *proto = [NETunnelProviderProtocol new];
        proto.providerBundleIdentifier = kPolarisTunnelBundleID;
        proto.serverAddress = kPolarisServerIP;
        proto.providerConfiguration = @{
            @"server": kPolarisServerIP,
            @"port": @(node.port),
            @"tunIp": self.tunnelIP ?: @"10.66.2.2",
            @"psk": kPolarisPSK,
        };
        proto.disconnectOnSleep = NO;

        target.protocolConfiguration = proto;
        target.localizedDescription = @"北极星 VPN";
        target.enabled = YES;

        [target saveToPreferencesWithCompletionHandler:^(NSError * _Nullable e1) {
            if (e1) { completion(e1); return; }
            [target loadFromPreferencesWithCompletionHandler:^(NSError * _Nullable e2) {
                if (e2) { completion(e2); return; }
                NSError *se = nil;
                BOOL ok = [target.connection startVPNTunnelAndReturnError:&se];
                if (!ok) { completion(se ?: [NSError errorWithDomain:@"Polaris" code:10
                                                             userInfo:nil]); return; }
                [self observeManager:target];
                completion(nil);
            }];
        }];
    }];
}

#pragma mark - 状态 UI

- (void)onPower {
    if (self.busy) return;
    if (self.state == WQLVpnStateConnected || self.state == WQLVpnStateConnecting) {
        [self disconnectWithText:@"已断开连接"];
    } else {
        [self connect];
    }
}

- (void)connect {
    if (!self.current) return;
    self.busy = YES;
    [self applyConnectingUI];

    __weak typeof(self) weakSelf = self;
    [self startTunnelWithNode:self.current completion:^(NSError *error) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;
        self.busy = NO;
        if (error) {
            WQLLogLine(@"VPN 连接失败: %@", error.localizedDescription);
            [self applyIdleUI:@"连接失败，请重试"];
            [self showInfo:@"无法连接"
                   message:error.localizedDescription ?: @"隧道启动失败"];
            return;
        }
        WQLLogLine(@"VPN 隧道已请求启动: %@ %@", self.current.name, self.current.code);
    }];
}

- (void)disconnectWithText:(NSString *)text {
    self.busy = YES;
    [self.manager.connection stopVPNTunnel];
    [self applyIdleUI:text.length ? text : @"点击上方按钮开始连接"];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        self.busy = NO;
        [self reflectStatus];
    });
}

- (void)applyConnectingUI {
    self.state = WQLVpnStateConnecting;
    self.statusLabel.text = @"正在连接…";
    self.statusLabel.textColor = WQLRGB(0x38E8FF);
    self.subStatusLabel.text = [NSString stringWithFormat:@"%@ %@ · UDP %d · 建立加密隧道",
                                self.current.name, self.current.code, (int)self.current.port];
    self.powerButton.tintColor = WQLRGB(0x38E8FF);
    self.powerButton.layer.borderColor = WQLRGBA(0x38E8FF, 0.45).CGColor;
    self.progressLayer.strokeColor = WQLRGB(0x38E8FF).CGColor;

    [CATransaction begin];
    [CATransaction setCompletionBlock:^{
        if (self.state != WQLVpnStateConnecting) return;
        [self reflectStatus];
    }];
    CABasicAnimation *anim = [CABasicAnimation animationWithKeyPath:@"strokeEnd"];
    anim.fromValue = @0.0;
    anim.toValue = @1.0;
    anim.duration = 1.15;
    anim.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
    [self.progressLayer addAnimation:anim forKey:@"connect"];
    self.progressLayer.strokeEnd = 1.0;
    [CATransaction commit];
}

- (void)applyConnectedUI {
    self.state = WQLVpnStateConnected;
    if (self.startedAt <= 0) self.startedAt = [NSDate date].timeIntervalSince1970;
    self.statusLabel.text = @"已连接";
    self.statusLabel.textColor = WQLRGB(0x2EE6A8);
    self.subStatusLabel.text = [NSString stringWithFormat:@"%@ %@ · %@",
                                self.current.name, self.current.code, self.tunnelIP ?: kPolarisServerIP];
    self.powerButton.tintColor = WQLRGB(0x2EE6A8);
    self.powerButton.layer.borderColor = WQLRGBA(0x2EE6A8, 0.5).CGColor;
    self.powerButton.backgroundColor = WQLRGBA(0x2EE6A8, 0.10);
    self.progressLayer.strokeColor = WQLRGB(0x2EE6A8).CGColor;

    [self.progressLayer removeAnimationForKey:@"pulse"];
    CABasicAnimation *pulse = [CABasicAnimation animationWithKeyPath:@"opacity"];
    pulse.fromValue = @1.0;
    pulse.toValue = @0.45;
    pulse.duration = 1.6;
    pulse.autoreverses = YES;
    pulse.repeatCount = HUGE_VALF;
    [self.progressLayer addAnimation:pulse forKey:@"pulse"];

    [self startTicker];
}

- (void)applyIdleUI:(NSString *)text {
    self.state = WQLVpnStateIdle;
    self.startedAt = 0;
    [self stopTicker];
    [self.progressLayer removeAllAnimations];

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    self.progressLayer.strokeEnd = 0;
    [CATransaction commit];

    self.statusLabel.text = @"未连接";
    self.statusLabel.textColor = WQLRGB(0x9AA6BD);
    self.subStatusLabel.text = text;
    self.powerButton.tintColor = WQLRGB(0xF2F5FB);
    self.powerButton.layer.borderColor = WQLRGBA(0xFFFFFF, 0.12).CGColor;
    self.powerButton.backgroundColor = WQLRGBA(0xFFFFFF, 0.06);
    self.durationLabel.text = @"00:00";
    self.downLabel.text = @"0 KB";
    self.upLabel.text = @"0 KB";
}

#pragma mark - 线路

- (void)onRowTap:(WQLVpnServerRow *)row {
    BOOL active = (self.state != WQLVpnStateIdle);
    if (self.current == row.server) {
        if (!active) [self connect];
        return;
    }

    self.current = row.server;
    NSInteger idx = [self.servers indexOfObject:row.server];
    [[NSUserDefaults standardUserDefaults] setInteger:idx forKey:@"polaris.node"];
    [self updateRowSelection];

    if (active) {
        self.busy = YES;
        [self.manager.connection stopVPNTunnel];
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) self = weakSelf;
            if (!self) return;
            self.busy = NO;
            [self connect];
        });
    } else {
        self.subStatusLabel.text = [NSString stringWithFormat:@"已选择 %@ %@",
                                    row.server.name, row.server.code];
    }
}

- (void)updateRowSelection {
    for (WQLVpnServerRow *r in self.rows) {
        [r setSelectedStyle:(r.server == self.current)];
    }
}

#pragma mark - 延迟探测

- (void)probeAllNodes {
    if (self.probing) return;
    self.probing = YES;
    NSArray<WQLVpnServer *> *list = self.servers;
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        for (WQLVpnServer *s in list) {
            double best = -1;
            for (int i = 0; i < 2; i++) {
                double ms = WQLProbeRTT(kPolarisServerIP, s.port, 0.9);
                if (ms >= 0 && (best < 0 || ms < best)) best = ms;
                if (ms >= 0) break;
            }
            s.latency = best;
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) self = weakSelf;
            if (!self) return;
            self.probing = NO;
            for (WQLVpnServerRow *r in self.rows) [r refreshLatency];
        });
    });
}

#pragma mark - 计时与流量

- (void)startTicker {
    if (self.ticker) return;
    self.downBytes = 0;
    self.upBytes = 0;
    self.ticker = [NSTimer scheduledTimerWithTimeInterval:1.0
                                                   target:self
                                                 selector:@selector(onTick)
                                                 userInfo:nil
                                                  repeats:YES];
    [[NSRunLoop mainRunLoop] addTimer:self.ticker forMode:NSRunLoopCommonModes];
}

- (void)stopTicker {
    [self.ticker invalidate];
    self.ticker = nil;
    self.seconds = 0;
}

- (void)onTick {
    if (self.state != WQLVpnStateConnected) return;

    self.seconds = (NSInteger)([NSDate date].timeIntervalSince1970 - self.startedAt);
    NSInteger m = self.seconds / 60;
    NSInteger s = self.seconds % 60;
    self.durationLabel.text = [NSString stringWithFormat:@"%02ld:%02ld", (long)m, (long)s];

    uint64_t in = 0, out = 0;
    if ([self readTunnelCounters:&in sent:&out]) {
        self.downBytes = (double)in;
        self.upBytes = (double)out;
        self.downLabel.text = [self human:self.downBytes];
        self.upLabel.text = [self human:self.upBytes];
    }
}

/// 读 utun 接口的收发字节数（真实值）
- (BOOL)readTunnelCounters:(uint64_t *)inBytes sent:(uint64_t *)outBytes {
    struct ifaddrs *ifa0 = NULL;
    if (getifaddrs(&ifa0) != 0) return NO;

    BOOL found = NO;
    for (struct ifaddrs *ifa = ifa0; ifa; ifa = ifa->ifa_next) {
        if (!ifa->ifa_addr || ifa->ifa_addr->sa_family != AF_INET) continue;
        if (!ifa->ifa_data) continue;

        char ip[INET_ADDRSTRLEN] = {0};
        struct sockaddr_in *sin = (struct sockaddr_in *)ifa->ifa_addr;
        if (!inet_ntop(AF_INET, &sin->sin_addr, ip, sizeof(ip))) continue;
        if (self.tunnelIP && strcmp(ip, self.tunnelIP.UTF8String) != 0) continue;

        struct if_data *d = (struct if_data *)ifa->ifa_data;
        if (inBytes) *inBytes = d->ifi_ibytes;
        if (outBytes) *outBytes = d->ifi_obytes;
        found = YES;
        break;
    }
    freeifaddrs(ifa0);
    return found;
}

- (NSString *)human:(double)bytes {
    if (bytes < 1024) return [NSString stringWithFormat:@"%.0f B", bytes];
    if (bytes < 1024 * 1024) return [NSString stringWithFormat:@"%.0f KB", bytes / 1024];
    if (bytes < 1024.0 * 1024 * 1024) return [NSString stringWithFormat:@"%.1f MB", bytes / (1024 * 1024)];
    return [NSString stringWithFormat:@"%.2f GB", bytes / (1024.0 * 1024 * 1024)];
}

#pragma mark - 其它

- (void)onSettings {
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"POLARIS VPN"
                                                                  message:[NSString stringWithFormat:
                                                                          @"隧道 %@ · UDP %d-%d",
                                                                          kPolarisServerIP,
                                                                          (int)kPolarisBasePort,
                                                                          (int)(kPolarisBasePort + kPolarisNodeCount - 1)]
                                                           preferredStyle:UIAlertControllerStyleActionSheet];
    [sheet addAction:[UIAlertAction actionWithTitle:@"协议与加密" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        [self showInfo:@"协议与加密"
               message:@"隧道：IP-in-UDP\n加密：HMAC-SHA256 流加密 + 完整性校验\nDNS：隧道内解析"];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"关于" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        [self showInfo:@"北极星 VPN" message:@"版本 1.0.0 (Build 100)\n© 2026 Polaris Network"];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = self.view;
    sheet.popoverPresentationController.sourceRect = CGRectMake(self.view.bounds.size.width - 40, 60, 1, 1);
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)showInfo:(NSString *)title message:(NSString *)message {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:title
                                                               message:message
                                                        preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}

@end