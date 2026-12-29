// 悬浮按钮：独立 UIWindow，可拖动贴边，点击直接打开「IPA 更新」页（唯一入口）
// 外观：横向小胶囊，液态玻璃/毛玻璃质感，SF Symbol 图标；
// 无更新时只显示图标，有更新时胶囊展开显示图标+可更新数，图标/边框变红提示。
#import "LCTCore.h"
#import <QuartzCore/QuartzCore.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <net/if_dl.h>
#include <sys/socket.h>

static const CGFloat kLCTBtnH = 34;       // 胶囊高度
static const CGFloat kLCTBtnMinW = 46;    // 无更新时胶囊宽度（只图标）
static const CGFloat kLCTEdgeInset = 8;   // 贴边留白

@interface LCTFloatWindow : UIWindow @end
@implementation LCTFloatWindow
- (BOOL)pointInside:(CGPoint)p withEvent:(UIEvent *)e {
    for (UIView *v in self.subviews)
        if (!v.hidden && v.alpha > 0.01 && CGRectContainsPoint(v.frame, p)) return YES;
    return NO; // 其余区域透传，不挡 App 操作（隐藏的侧边菜单遮罩不挡触摸）
}
@end

@interface LCTFloatingButton : NSObject
+ (instancetype)shared;
- (void)install;
- (void)setBadgeCount:(NSInteger)count;
- (void)syncVisibility;
- (void)startSpeedTimer;
@end

@implementation LCTFloatingButton {
    LCTFloatWindow *_window;
    UIButton *_button;
    UIVisualEffectView *_glass;      // 毛玻璃底
    CAGradientLayer *_sheen;         // 顶部高光，营造液态玻璃感
    UIImageView *_icon;              // SF Symbol 图标
    UILabel *_countLabel;            // 可更新数（有更新时显示，胶囊随之展开）
    UILabel *_speedLabel;            // 实时网速 ↓下行 ↑上行（可开关）
    NSTimer *_speedTimer;
    unsigned long long _lastIn, _lastOut;
    NSTimeInterval _lastSpeedTime;
    UIView *_dot;                    // 红色状态点（有更新时显示）
    NSInteger _badgeCount;
    BOOL _dragged;          // 本次触摸拖动过 -> 松手不算点击
    CGPoint _panStart;
    UIView *_dimView;       // 侧边菜单遮罩（点按关闭）
    UIView *_drawer;        // 侧边展开菜单
    NSArray<UIButton *> *_drawerButtons;
    UILabel *_drawerBadge;  // 菜单「IPA 更新」项的可更新数
    BOOL _drawerOpen;
    BOOL _hiddenForAlert; // 因顶层弹窗临时隐藏，弹窗消失后恢复
    BOOL _drawerAnimating;
    BOOL _drawerFromLeft;   // 从胶囊所在一侧滑出
}
+ (instancetype)shared {
    static LCTFloatingButton *s; static dispatch_once_t t;
    dispatch_once(&t, ^{ s = [LCTFloatingButton new]; });
    return s;
}

- (BOOL)speedEnabled {
    return [LCTSettings boolForKey:@"showNetSpeed" default:YES];
}
// 当前状态下胶囊应有的宽度
- (CGFloat)capsuleWidth {
    CGFloat w = 11 + 18; // 左留白 + 图标
    if (_badgeCount > 0) {
        [_countLabel sizeToFit];
        w += 6 + _countLabel.bounds.size.width + 5 + 6; // 间距+数字+间距+红点
    }
    if ([self speedEnabled] && _speedLabel.text.length) {
        [_speedLabel sizeToFit];
        w += 6 + _speedLabel.bounds.size.width;
    }
    w += 10; // 右留白
    return MAX(w, kLCTBtnMinW);
}

// 胶囊内部布局：图标（+数字+红点）（+网速）居中排布
- (void)layoutCapsuleContent {
    CGFloat w = _button.bounds.size.width, h = _button.bounds.size.height;
    _glass.frame = _button.bounds;
    _sheen.frame = _button.bounds;
    [_countLabel sizeToFit];
    [_speedLabel sizeToFit];
    CGFloat countW = _badgeCount > 0 ? _countLabel.bounds.size.width : 0;
    BOOL showSpeed = [self speedEnabled] && _speedLabel.text.length;
    CGFloat speedW = showSpeed ? _speedLabel.bounds.size.width : 0;
    CGFloat total = 18
        + (_badgeCount > 0 ? 6 + countW + 5 + 6 : 0)
        + (showSpeed ? 6 + speedW : 0);
    CGFloat x = (w - total) / 2;
    _icon.frame = CGRectMake(x, (h - 18) / 2, 18, 18);
    x += 18;
    if (_badgeCount > 0) {
        _countLabel.frame = CGRectMake(x + 6, (h - 16) / 2, countW, 16);
        _countLabel.hidden = NO;
        _dot.frame = CGRectMake(x + 6 + countW + 5, (h - 6) / 2, 6, 6);
        _dot.layer.cornerRadius = 3;
        _dot.hidden = NO;
        x += 6 + countW + 5 + 6;
    } else {
        _countLabel.hidden = YES;
        _dot.hidden = YES;
    }
    if (showSpeed) {
        _speedLabel.frame = CGRectMake(x + 6, (h - 14) / 2, speedW, 14);
        _speedLabel.hidden = NO;
    } else {
        _speedLabel.hidden = YES;
    }
}

// 按有无更新刷新配色，并动画调整胶囊宽度（保持中心不跳，钳回屏内）
- (void)applyAppearanceAnimated:(BOOL)animated {
    BOOL hasUpdate = _badgeCount > 0;
    _icon.tintColor = hasUpdate ? UIColor.systemRedColor
                                : [UIColor.whiteColor colorWithAlphaComponent:0.95];
    _countLabel.textColor = UIColor.whiteColor;
    _button.layer.borderColor = hasUpdate
        ? [UIColor.systemRedColor colorWithAlphaComponent:0.85].CGColor
        : [UIColor.whiteColor colorWithAlphaComponent:0.45].CGColor;
    _button.layer.shadowColor = (hasUpdate ? UIColor.systemRedColor
                                           : UIColor.blackColor).CGColor;
    _button.layer.shadowOpacity = hasUpdate ? 0.45 : 0.35;
    _button.layer.shadowRadius = hasUpdate ? 11 : 9;
    _button.layer.shadowOffset = CGSizeMake(0, 3);

    CGFloat targetW = [self capsuleWidth];
    if (fabs(_button.bounds.size.width - targetW) < 0.5) {
        [self layoutCapsuleContent];
        return;
    }
    CGPoint center = _button.center;
    CGRect wb = _window.bounds;
    center.x = MIN(MAX(center.x, targetW / 2 + 2),
                   MAX(wb.size.width - targetW / 2 - 2, targetW / 2 + 2));
    void (^changes)(void) = ^{
        self->_button.bounds = CGRectMake(0, 0, targetW, kLCTBtnH);
        self->_button.center = center;
        [self layoutCapsuleContent];
    };
    if (animated) {
        [UIView animateWithDuration:0.3
                              delay:0
             usingSpringWithDamping:0.85
              initialSpringVelocity:0
                            options:UIViewAnimationOptionCurveEaseOut
                         animations:changes completion:nil];
    } else {
        changes();
    }
}

// 顶层已是弹窗（LC 安装确认/模组弹窗）时胶囊必须让开，别盖住确认界面
- (BOOL)topIsAlert {
    return [LCTTopViewController() isKindOfClass:UIAlertController.class];
}
- (void)install {
    if (LCTIsGuestContext()) { [self closeDrawerAnimated:NO completion:nil]; _window.hidden = YES; [_speedTimer invalidate]; _speedTimer = nil; return; } // 客程序里不显示
    if (_window) {
        _hiddenForAlert = [self topIsAlert];
        _window.hidden = _hiddenForAlert;
        [self startSpeedTimer]; return;
    }
    UIWindowScene *scene = nil;
    for (UIScene *s in UIApplication.sharedApplication.connectedScenes)
        if ([s isKindOfClass:UIWindowScene.class]) { scene = (UIWindowScene *)s; break; }
    if (!scene) { // scene 还没就绪，稍后重试
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ [self install]; });
        return;
    }
    _window = [[LCTFloatWindow alloc] initWithWindowScene:scene];
    _window.windowLevel = UIWindowLevelStatusBar - 1; // 高于 App 内容、低于系统弹窗，别盖安装确认
    _window.backgroundColor = UIColor.clearColor;
    _window.hidden = NO;

    CGFloat x = [LCTSettings stringForKey:@"btnX" default:@"-1"].doubleValue;
    CGFloat y = [LCTSettings stringForKey:@"btnY" default:@"300"].doubleValue;
    CGRect bounds = scene.coordinateSpace.bounds;
    if (x < 0) x = bounds.size.width - kLCTBtnMinW - kLCTEdgeInset;
    // 保存坐标可能因旋转/换设备落到屏外，钳回可见区
    x = MIN(MAX(x, 0), MAX(bounds.size.width - kLCTBtnMinW, 0));
    y = MIN(MAX(y, 40), MAX(bounds.size.height - kLCTBtnH - 40, 40));

    _button = [UIButton buttonWithType:UIButtonTypeCustom];
    _button.frame = CGRectMake(x, y, kLCTBtnMinW, kLCTBtnH);
    _button.backgroundColor = UIColor.clearColor;
    _button.layer.cornerRadius = kLCTBtnH / 2;
    _button.layer.borderWidth = 0.8;
    _button.accessibilityLabel = @"IPA 更新";
    // 注意：按钮本身不 clipsToBounds，否则阴影被裁；毛玻璃子视图自己裁圆角

    // 毛玻璃底（深色超薄材质，半透明）
    UIBlurEffect *blur = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark];
    _glass = [[UIVisualEffectView alloc] initWithEffect:blur];
    _glass.frame = _button.bounds;
    _glass.layer.cornerRadius = kLCTBtnH / 2;
    _glass.clipsToBounds = YES;
    _glass.userInteractionEnabled = NO;
    [_button addSubview:_glass];

    // 玻璃高光：上亮下暗的细腻渐变 + 一层淡淡的深色压底保证图标可读
    _sheen = [CAGradientLayer layer];
    _sheen.frame = _button.bounds;
    _sheen.cornerRadius = kLCTBtnH / 2;
    _sheen.colors = @[(id)[UIColor.whiteColor colorWithAlphaComponent:0.28].CGColor,
                      (id)[UIColor.whiteColor colorWithAlphaComponent:0.06].CGColor,
                      (id)[UIColor.blackColor colorWithAlphaComponent:0.18].CGColor];
    _sheen.locations = @[@0.0, @0.45, @1.0];
    _sheen.startPoint = CGPointMake(0.5, 0);
    _sheen.endPoint = CGPointMake(0.5, 1);
    [_glass.contentView.layer addSublayer:_sheen];

    // SF Symbol 图标代替文字
    UIImageSymbolConfiguration *cfg =
        [UIImageSymbolConfiguration configurationWithPointSize:16
                                                        weight:UIImageSymbolWeightSemibold];
    UIImage *img = [UIImage systemImageNamed:@"arrow.triangle.2.circlepath"
                           withConfiguration:cfg];
    if (!img) img = [UIImage systemImageNamed:@"arrow.down.circle" withConfiguration:cfg];
    _icon = [[UIImageView alloc] initWithImage:img];
    _icon.contentMode = UIViewContentModeCenter;
    _icon.userInteractionEnabled = NO;
    if (img) {
        [_button addSubview:_icon];
    } else { // 极端兜底：符号取不到才退回文字
        [_button setTitle:@"更新" forState:UIControlStateNormal];
        _button.titleLabel.font = [UIFont boldSystemFontOfSize:13];
    }

    // 可更新数 + 红色状态点（无更新时隐藏，胶囊只剩图标）
    _countLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _countLabel.font = [UIFont boldSystemFontOfSize:13];
    _countLabel.textColor = UIColor.whiteColor;
    _countLabel.hidden = YES;
    _countLabel.userInteractionEnabled = NO;
    [_button addSubview:_countLabel];

    _dot = [[UIView alloc] initWithFrame:CGRectZero];
    _dot.backgroundColor = UIColor.systemRedColor;
    _dot.hidden = YES;
    _dot.userInteractionEnabled = NO;
    [_button addSubview:_dot];

    // 实时网速（↓下行 ↑上行），等宽数字防抖动
    _speedLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _speedLabel.font = [UIFont monospacedDigitSystemFontOfSize:10
                                                        weight:UIFontWeightMedium];
    _speedLabel.textColor = [UIColor.whiteColor colorWithAlphaComponent:0.9];
    _speedLabel.hidden = YES;
    _speedLabel.userInteractionEnabled = NO;
    [_button addSubview:_speedLabel];

    [_button addTarget:self action:@selector(tap) forControlEvents:UIControlEventTouchUpInside];
    [_button addTarget:self action:@selector(pressDown)
      forControlEvents:UIControlEventTouchDown];
    [_button addTarget:self action:@selector(pressUp)
      forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside |
                       UIControlEventTouchCancel];
    [_button addGestureRecognizer:[[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(pan:)]];
    [_window addSubview:_button];

    [self setBadgeCount:_badgeCount];
    // 网速刷新：1 秒一次；进后台停、回前台续（省电）
    [NSNotificationCenter.defaultCenter addObserver:self
        selector:@selector(appDidBecomeActive)
        name:UIApplicationDidBecomeActiveNotification object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self
        selector:@selector(appWillResignActive)
        name:UIApplicationWillResignActiveNotification object:nil];
    [self startSpeedTimer];
    LCTLog(@"floating button installed");
}
// 读所有物理接口（Wi-Fi en* / 蜂窝 pdp_ip*）累计字节
- (void)readInterfaceBytesIn:(unsigned long long *)inBytes
                         out:(unsigned long long *)outBytes {
    unsigned long long inSum = 0, outSum = 0;
    struct ifaddrs *list = NULL;
    if (getifaddrs(&list) == 0) {
        for (struct ifaddrs *ifa = list; ifa; ifa = ifa->ifa_next) {
            if (!ifa->ifa_addr || ifa->ifa_addr->sa_family != AF_LINK) continue;
            NSString *name = @(ifa->ifa_name ?: "");
            if (![name hasPrefix:@"en"] && ![name hasPrefix:@"pdp_ip"]) continue;
            struct if_data *data = (struct if_data *)ifa->ifa_data;
            if (!data) continue;
            inSum += data->ifi_ibytes;
            outSum += data->ifi_obytes;
        }
        freeifaddrs(list);
    }
    *inBytes = inSum; *outBytes = outSum;
}
static NSString *LCTFormatSpeed(double bytesPerSec) {
    if (bytesPerSec < 1024) return [NSString stringWithFormat:@"%.0fB", bytesPerSec];
    if (bytesPerSec < 1024 * 1024)
        return [NSString stringWithFormat:@"%.0fK", bytesPerSec / 1024];
    if (bytesPerSec < 1024 * 1024 * 1024)
        return [NSString stringWithFormat:@"%.1fM", bytesPerSec / 1024 / 1024];
    return [NSString stringWithFormat:@"%.1fG", bytesPerSec / 1024 / 1024 / 1024];
}
- (void)speedTick {
    if (!_button) return;
    // 单任务同进程切到客程序前台时没有 DidBecomeActive 通知，
    // 靠这 1 秒 tick 把胶囊藏起来，回宿主界面再露出来，
    // 免得悬浮窗盖在客程序上（客程序里不装按钮的规矩）。
    if (LCTIsGuestContext()) { [self closeDrawerAnimated:NO completion:nil]; _window.hidden = YES; return; }
    // 轮询兜底：顶层弹窗出现就藏胶囊，消失就恢复（syncVisibility 同理）
    _hiddenForAlert = [self topIsAlert];
    _window.hidden = _hiddenForAlert;
    if (_hiddenForAlert) return;
    if (![self speedEnabled]) return;
    unsigned long long inB = 0, outB = 0;
    [self readInterfaceBytesIn:&inB out:&outB];
    NSTimeInterval now = NSDate.date.timeIntervalSince1970;
    if (_lastSpeedTime > 0 && now > _lastSpeedTime &&
        inB >= _lastIn && outB >= _lastOut) {
        double dt = now - _lastSpeedTime;
        NSString *text = [NSString stringWithFormat:@"↓%@ ↑%@",
            LCTFormatSpeed((inB - _lastIn) / dt),
            LCTFormatSpeed((outB - _lastOut) / dt)];
        if (![text isEqualToString:_speedLabel.text]) {
            _speedLabel.text = text;
            [self applyAppearanceAnimated:NO];
        }
    }
    _lastIn = inB; _lastOut = outB; _lastSpeedTime = now;
}
- (void)startSpeedTimer {
    [_speedTimer invalidate];
    _speedTimer = nil;
    _lastSpeedTime = 0; // 重置基线，避免后台期间流量摊成尖峰
    if (![self speedEnabled]) {
        _speedLabel.text = nil;
        [self applyAppearanceAnimated:NO];
        return;
    }
    [self speedTick]; // 先采基线
    _speedTimer = [NSTimer scheduledTimerWithTimeInterval:1.0
        target:self selector:@selector(speedTick) userInfo:nil repeats:YES];
    _speedTimer.tolerance = 0.2; // 容忍合并唤醒，省电
}
- (void)syncVisibility {
    if (!_window) return;
    BOOL guest = LCTIsGuestContext();
    if (guest) [self closeDrawerAnimated:NO completion:nil];
    // 顶层是弹窗（LC 安装确认等）时隐藏胶囊窗，弹窗消失后下轮轮询恢复
    _hiddenForAlert = !guest && [self topIsAlert];
    _window.hidden = guest || _hiddenForAlert;
    if (guest || _hiddenForAlert || !_button) return;
    if (_drawerOpen && !_drawerAnimating) { // 旋转/分屏后侧边栏贴回边缘
        CGRect wb = _window.bounds;
        CGFloat w = [self drawerWidth];
        _dimView.frame = wb;
        _drawer.frame = CGRectMake(_drawerFromLeft ? 0 : wb.size.width - w,
                                   0, w, wb.size.height);
        [self layoutDrawerContent];
    }
    // 旋转/分屏后胶囊可能落到屏外，顺手钳回可见区
    CGRect b = _window.bounds;
    if (b.size.width > 0 && b.size.height > 0) {
        CGFloat halfW = _button.bounds.size.width / 2;
        CGPoint c = _button.center;
        c.x = MIN(MAX(c.x, halfW + 2), MAX(b.size.width - halfW - 2, halfW + 2));
        c.y = MIN(MAX(c.y, 40), MAX(b.size.height - 40, 40));
        if (!CGPointEqualToPoint(c, _button.center)) _button.center = c;
    }
    // 客程序期间定时器可能已被停掉（install 客程序分支/进后台），
    // 回宿主露面时补启动，否则网速冻结、1 秒显隐 tick 也没了。
    if ([self speedEnabled] && !_speedTimer) [self startSpeedTimer];
}
- (void)appDidBecomeActive {
    // 不看 hidden：客程序前台时 tick 自己会藏窗；若因 hidden 跳过启动，
    // 之后切回宿主（同进程无通知）网速定时器就再也起不来了。
    if (_window) [self startSpeedTimer];
}
- (void)appWillResignActive {
    [_speedTimer invalidate];
    _speedTimer = nil;
}
- (void)setBadgeCount:(NSInteger)count {
    BOOL changed = (count != _badgeCount);
    _badgeCount = count;
    if (!_button) return;
    _countLabel.text = count > 99 ? @"99+" : @(count).stringValue;
    _button.accessibilityLabel = count > 0
        ? [NSString stringWithFormat:@"IPA 更新，%ld 个可更新", (long)count]
        : @"IPA 更新";
    if (_drawerOpen) [self layoutDrawerContent]; // 菜单开着时角标跟上
    [self applyAppearanceAnimated:changed];
}
- (void)pressDown {
    [UIView animateWithDuration:0.15 animations:^{
        self->_button.transform = CGAffineTransformMakeScale(0.94, 0.94);
    }];
}
- (void)pressUp {
    [UIView animateWithDuration:0.2 animations:^{
        self->_button.transform = CGAffineTransformIdentity;
    }];
}
- (void)tap {
    if (_dragged) return; // 刚拖完松手触发的 TouchUpInside 不是点击
    if (_drawerOpen) [self closeDrawerAnimated:YES completion:nil];
    else [self openDrawer];
}

// ---------- 侧边展开菜单 ----------
// 点胶囊从胶囊所在一侧滑出；入口与原更新页操作区一一对应，不增删功能。
- (void)buildDrawerIfNeeded {
    if (_drawer) return;
    _dimView = [[UIView alloc] initWithFrame:_window.bounds];
    _dimView.backgroundColor = [UIColor.blackColor colorWithAlphaComponent:0.38];
    _dimView.alpha = 0;
    _dimView.hidden = YES;
    [_dimView addGestureRecognizer:[[UITapGestureRecognizer alloc]
        initWithTarget:self action:@selector(dimTapped)]];
    [_window addSubview:_dimView];

    _drawer = [[UIView alloc] initWithFrame:CGRectZero];
    _drawer.hidden = YES;
    _drawer.layer.shadowColor = UIColor.blackColor.CGColor;
    _drawer.layer.shadowOpacity = 0.35;
    _drawer.layer.shadowRadius = 18;
    _drawer.layer.shadowOffset = CGSizeMake(0, 0);
    [_window addSubview:_drawer];

    UIBlurEffect *blur = [UIBlurEffect
        effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark];
    UIVisualEffectView *glass = [[UIVisualEffectView alloc] initWithEffect:blur];
    glass.tag = 100;
    glass.clipsToBounds = YES;
    [_drawer addSubview:glass];

    UILabel *title = [[UILabel alloc] initWithFrame:CGRectZero];
    title.tag = 101;
    title.text = @"IPA 更新";
    title.font = [UIFont boldSystemFontOfSize:22];
    title.textColor = UIColor.whiteColor;
    [_drawer addSubview:title];

    UILabel *sub = [[UILabel alloc] initWithFrame:CGRectZero];
    sub.tag = 102;
    sub.text = [NSString stringWithFormat:@"模组版本 %@", LCT_VERSION];
    sub.font = [UIFont systemFontOfSize:13];
    sub.textColor = [UIColor.whiteColor colorWithAlphaComponent:0.65];
    [_drawer addSubview:sub];

    NSArray<NSString *> *titles = @[@"IPA 更新", @"检查更新", @"已装应用",
        @"源 / GitHub 绑定管理", @"下载管理", @"更新历史", @"模组更新",
        @"自动检查设置"];
    NSArray<NSString *> *icons = @[@"arrow.triangle.2.circlepath",
        @"arrow.clockwise", @"iphone", @"link", @"arrow.down.circle",
        @"clock.arrow.circlepath", @"sparkles", @"gearshape"];
    NSMutableArray<UIButton *> *buttons = [NSMutableArray array];
    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration
        configurationWithPointSize:17 weight:UIImageSymbolWeightMedium];
    for (NSUInteger i = 0; i < titles.count; i++) {
        UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
        b.tag = (NSInteger)i; // tag 即 LCTShowIPAUpdatesAction 的动作号
        b.backgroundColor = [UIColor.whiteColor colorWithAlphaComponent:0.09];
        b.layer.cornerRadius = 13;
        b.tintColor = UIColor.whiteColor;
        [b setTitle:titles[i] forState:UIControlStateNormal];
        [b setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
        b.titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightMedium];
        UIImage *img = [UIImage systemImageNamed:icons[i] withConfiguration:cfg];
        if (img) [b setImage:img forState:UIControlStateNormal];
        b.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
        // 未用 UIButtonConfiguration，旧内边距在 iOS 27 仍生效且外观可控
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        b.contentEdgeInsets = UIEdgeInsetsMake(0, 16, 0, 12);
        b.imageEdgeInsets = UIEdgeInsetsMake(0, 0, 0, 12);
        b.titleEdgeInsets = UIEdgeInsetsMake(0, 12, 0, 0);
#pragma clang diagnostic pop
        b.accessibilityLabel = titles[i];
        [b addTarget:self action:@selector(drawerItemTapped:)
            forControlEvents:UIControlEventTouchUpInside];
        [_drawer addSubview:b];
        [buttons addObject:b];
    }
    _drawerButtons = buttons;

    _drawerBadge = [[UILabel alloc] initWithFrame:CGRectZero];
    _drawerBadge.font = [UIFont boldSystemFontOfSize:13];
    _drawerBadge.textColor = UIColor.whiteColor;
    _drawerBadge.backgroundColor = UIColor.systemRedColor;
    _drawerBadge.textAlignment = NSTextAlignmentCenter;
    _drawerBadge.clipsToBounds = YES;
    _drawerBadge.hidden = YES;
    [_drawer addSubview:_drawerBadge];

    // 向滑出方向反向滑动关闭
    for (NSNumber *dir in @[@(UISwipeGestureRecognizerDirectionLeft),
                            @(UISwipeGestureRecognizerDirectionRight)]) {
        UISwipeGestureRecognizer *sw = [[UISwipeGestureRecognizer alloc]
            initWithTarget:self action:@selector(drawerSwiped:)];
        sw.direction = (UISwipeGestureRecognizerDirection)dir.unsignedIntegerValue;
        [_drawer addGestureRecognizer:sw];
    }
}
- (CGFloat)drawerWidth {
    return MIN(288, _window.bounds.size.width * 0.8);
}
- (void)layoutDrawerContent {
    CGFloat w = _drawer.bounds.size.width, h = _drawer.bounds.size.height;
    UIView *glass = [_drawer viewWithTag:100];
    glass.frame = _drawer.bounds;
    // 只圆内侧两角，贴边一侧保持直角
    glass.layer.cornerRadius = 22;
    glass.layer.maskedCorners = _drawerFromLeft
        ? (kCALayerMaxXMinYCorner | kCALayerMaxXMaxYCorner)
        : (kCALayerMinXMinYCorner | kCALayerMinXMaxYCorner);
    BOOL compact = h < 620; // 横屏/小屏压缩间距，8 个入口一屏放得下
    CGFloat top = compact ? 20 : MAX(_window.safeAreaInsets.top, 44) + 28;
    [_drawer viewWithTag:101].frame = CGRectMake(22, top, w - 44, 30);
    [_drawer viewWithTag:102].frame = CGRectMake(22, top + 32, w - 44, 18);
    CGFloat itemH = compact ? 40 : 52;
    CGFloat y = top + (compact ? 58 : 72);
    for (UIButton *b in _drawerButtons) {
        b.frame = CGRectMake(16, y, w - 32, itemH);
        y += itemH + (compact ? 5 : 8);
    }
    if (_drawerButtons.count && _badgeCount > 0) {
        _drawerBadge.text = _badgeCount > 99 ? @"99+" : @(_badgeCount).stringValue;
        [_drawerBadge sizeToFit];
        CGFloat bw = MAX(_drawerBadge.bounds.size.width + 14, 24);
        CGRect first = _drawerButtons[0].frame;
        _drawerBadge.frame = CGRectMake(CGRectGetMaxX(first) - bw - 12,
            CGRectGetMidY(first) - 11, bw, 22);
        _drawerBadge.layer.cornerRadius = 11;
        _drawerBadge.hidden = NO;
    } else {
        _drawerBadge.hidden = YES;
    }
}
- (void)openDrawer {
    if (_drawerAnimating || LCTIsGuestContext()) return;
    [self buildDrawerIfNeeded];
    CGRect b = _window.bounds;
    _drawerFromLeft = _button.center.x < b.size.width / 2;
    CGFloat w = [self drawerWidth];
    _dimView.frame = b;
    _dimView.hidden = NO;
    _drawer.hidden = NO;
    _drawer.frame = CGRectMake(_drawerFromLeft ? -w : b.size.width, 0, w, b.size.height);
    [self layoutDrawerContent];
    [_window bringSubviewToFront:_dimView];
    [_window bringSubviewToFront:_drawer];
    _drawerOpen = YES;
    _drawerAnimating = YES;
    [UIView animateWithDuration:0.34 delay:0
        usingSpringWithDamping:0.88 initialSpringVelocity:0
        options:UIViewAnimationOptionCurveEaseOut animations:^{
        self->_dimView.alpha = 1;
        CGRect f = self->_drawer.frame;
        f.origin.x = self->_drawerFromLeft ? 0 : b.size.width - w;
        self->_drawer.frame = f;
    } completion:^(BOOL finished) {
        self->_drawerAnimating = NO;
    }];
}
- (void)closeDrawerAnimated:(BOOL)animated completion:(void (^)(void))completion {
    if (!_drawer || (!_drawerOpen && _drawer.hidden)) {
        if (completion) completion();
        return;
    }
    _drawerOpen = NO;
    CGRect b = _window.bounds;
    CGFloat w = _drawer.bounds.size.width;
    __block BOOL doneCalled = NO; // 动画被打断时 completion 只跑一次
    void (^done)(void) = ^{
        if (doneCalled) return;
        doneCalled = YES;
        self->_dimView.hidden = YES;
        self->_dimView.alpha = 0;
        self->_drawer.hidden = YES;
        self->_drawerAnimating = NO;
        if (completion) completion();
    };
    if (!animated) {
        CGRect f = _drawer.frame;
        f.origin.x = _drawerFromLeft ? -w : b.size.width;
        _drawer.frame = f;
        done();
        return;
    }
    _drawerAnimating = YES;
    [UIView animateWithDuration:0.28 delay:0
        options:UIViewAnimationOptionCurveEaseIn animations:^{
        self->_dimView.alpha = 0;
        CGRect f = self->_drawer.frame;
        f.origin.x = self->_drawerFromLeft ? -w : b.size.width;
        self->_drawer.frame = f;
    } completion:^(BOOL finished) { done(); }];
}
- (void)dimTapped {
    [self closeDrawerAnimated:YES completion:nil];
}
- (void)drawerSwiped:(UISwipeGestureRecognizer *)g {
    BOOL closing = _drawerFromLeft
        ? g.direction == UISwipeGestureRecognizerDirectionLeft
        : g.direction == UISwipeGestureRecognizerDirectionRight;
    if (closing) [self closeDrawerAnimated:YES completion:nil];
}
- (void)drawerItemTapped:(UIButton *)b {
    NSInteger action = b.tag;
    // 先收起菜单再打开页面，避免侧边栏盖在更新页上
    [self closeDrawerAnimated:YES completion:^{
        LCTShowIPAUpdatesAction(action);
    }];
}
- (void)pan:(UIPanGestureRecognizer *)g {
    if (g.state == UIGestureRecognizerStateBegan) {
        _dragged = NO; _panStart = _button.center;
        [self pressUp]; // 拖动时恢复大小，避免缩放状态下贴边坐标偏移
    }
    CGPoint t = [g translationInView:_window];
    _button.center = CGPointMake(_button.center.x + t.x, _button.center.y + t.y);
    [g setTranslation:CGPointZero inView:_window];
    if (g.state == UIGestureRecognizerStateEnded ||
        g.state == UIGestureRecognizerStateCancelled) {
        _dragged = hypot(_button.center.x - _panStart.x,
                         _button.center.y - _panStart.y) > 10;
        CGRect b = _window.bounds; // 贴边（按胶囊当前宽度算）
        CGFloat halfW = _button.bounds.size.width / 2;
        CGFloat x = (_button.center.x < b.size.width/2)
            ? halfW + kLCTEdgeInset
            : b.size.width - halfW - kLCTEdgeInset;
        CGFloat y = MIN(MAX(_button.center.y, 80), MAX(b.size.height - 80, 80));
        [UIView animateWithDuration:0.25
                              delay:0
             usingSpringWithDamping:0.8
              initialSpringVelocity:0
                            options:UIViewAnimationOptionCurveEaseOut
                         animations:^{
            self->_button.center = CGPointMake(x, y);
        } completion:nil];
        // 保存贴边后的坐标（动画前 frame 是错的，下次启动会飘回未贴边位置）
        [LCTSettings setString:@(x - halfW).stringValue forKey:@"btnX"];
        [LCTSettings setString:@(y - kLCTBtnH / 2).stringValue forKey:@"btnY"];
        // TouchUpInside 在手势结束后紧接着触发，延后清标志
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ self->_dragged = NO; });
    }
}
@end

// 供入口调用
void LCTInstallFloatingButton(void) {
    dispatch_async(dispatch_get_main_queue(), ^{ [[LCTFloatingButton shared] install]; });
}
void LCTSetUpdateBadge(NSInteger count) {
    dispatch_async(dispatch_get_main_queue(), ^{
        [[LCTFloatingButton shared] setBadgeCount:count];
    });
}

void LCTRefreshCapsuleSpeed(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        [[LCTFloatingButton shared] startSpeedTimer];
    });
}
void LCTSyncFloatingVisibility(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        [[LCTFloatingButton shared] syncVisibility];
    });
}
