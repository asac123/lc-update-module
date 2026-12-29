#import "LCTCore.h"

void LCTLog(NSString *fmt, ...) {
    va_list ap; va_start(ap, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    NSLog(@"[LCTweak] %@", msg);
    // 串行队列写文件防多线程竞态；日志超 1MB 截断保留后半，防无限增长吃磁盘
    static dispatch_queue_t q; static dispatch_once_t once;
    dispatch_once(&once, ^{ q = dispatch_queue_create("lct.log", DISPATCH_QUEUE_SERIAL); });
    dispatch_async(q, ^{
        NSString *path = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/LCTweak.log"];
        NSString *line = [NSString stringWithFormat:@"%@ %@\n", [NSDate date], msg];
        NSDictionary *attrs = [NSFileManager.defaultManager attributesOfItemAtPath:path error:nil];
        if ([attrs[NSFileSize] unsignedLongLongValue] > 1 << 20) {
            NSData *tail = [NSData dataWithContentsOfFile:path];
            if (tail.length > (512 << 10)) {
                // 截断点对齐到下一行行首：任意字节切会劈开 UTF-8 多字节
                // 字符，日志文件开头变成乱码/非法编码。
                NSUInteger start = tail.length - (512 << 10);
                const unsigned char *b = tail.bytes;
                while (start < tail.length && b[start] != '\n') start++;
                if (start < tail.length) start++; // 跳过换行本身
                [[tail subdataWithRange:NSMakeRange(start, tail.length - start)]
                    writeToFile:path atomically:YES];
            }
        }
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
        if (!fh) { [line writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil]; }
        else { [fh seekToEndOfFile]; [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding]]; [fh closeFile]; }
    });
}

BOOL LCTIsGuestContext(void) {
    // LC 启动客程序时会把 NSBundle.mainBundle 覆写成客程序的 bundle，
    // 且 NSUserDefaults(LiveContainer) 类别的 guestAppInfo 被赋值（宿主界面为 nil）。
    // 两条都查：任一命中即客程序上下文。类别方法用运行时反射调，不硬链接 LC 私有符号。
    NSString *path = NSBundle.mainBundle.bundlePath ?: @"";
    if ([path containsString:@"/Documents/Applications/"] ||
        [path containsString:@"/LiveContainer/Applications/"]) return YES;
    SEL sel = NSSelectorFromString(@"guestAppInfo");
    @try {
    if ([NSUserDefaults respondsToSelector:sel]) {
        // 反射前验签名：只认返回对象的方法，LC 改签名时降级只用路径判定
        NSMethodSignature *sig = [NSUserDefaults methodSignatureForSelector:sel];
        const char *ret = sig ? sig.methodReturnType : NULL;
        if (!ret || ret[0] != '@') return NO;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
        id info = [NSUserDefaults performSelector:sel];
#pragma clang diagnostic pop
        if (![info isKindOfClass:NSDictionary.class]) return NO;
        if ([info count]) {
            // LC 3.8.18 起，UIAddOns 插件注入 LC 自身时 guestAppInfo 只带
            // LCTweakFolder=UIAddOns，这仍是宿主界面，不能当客程序拦截。
            NSMutableDictionary *rest = [info mutableCopy];
            [rest removeObjectForKey:@"LCTweakFolder"];
            if ([rest count]) return YES;
        }
    }
    } @catch (NSException *e) {
        // 反射异常降级：只用上面的路径判定（已查过，未命中），绝不崩宿主
        static BOOL logged = NO;
        if (!logged) { logged = YES;
            LCTLog(@"guestAppInfo threw %@: %@ (path-only guest check)",
                   e.name, e.reason); }
    }
    return NO;
}

@implementation LCTSettings
+ (NSString *)k:(NSString *)key { return [@"LCTweak." stringByAppendingString:key]; }
+ (BOOL)boolForKey:(NSString *)key default:(BOOL)d {
    id v = [[NSUserDefaults standardUserDefaults] objectForKey:[self k:key]];
    return [v respondsToSelector:@selector(boolValue)] ? [v boolValue] : d;
}
+ (void)setBool:(BOOL)v forKey:(NSString *)key {
    [[NSUserDefaults standardUserDefaults] setBool:v forKey:[self k:key]];
    [self flush];
}
+ (NSString *)stringForKey:(NSString *)key default:(NSString *)d {
    return [[NSUserDefaults standardUserDefaults] stringForKey:[self k:key]] ?: d;
}
+ (void)setString:(NSString *)v forKey:(NSString *)key {
    if (v) [[NSUserDefaults standardUserDefaults] setObject:v forKey:[self k:key]];
    else [[NSUserDefaults standardUserDefaults] removeObjectForKey:[self k:key]];
    [self flush];
}
+ (id)objectForKey:(NSString *)key {
    return [[NSUserDefaults standardUserDefaults] objectForKey:[self k:key]];
}
+ (void)setObject:(id)v forKey:(NSString *)key {
    if (v) [[NSUserDefaults standardUserDefaults] setObject:v forKey:[self k:key]];
    else [[NSUserDefaults standardUserDefaults] removeObjectForKey:[self k:key]];
    [self flush];
}
// 改完设置立刻落盘：模组生效靠完全退出 LC 重开，用户改完源马上杀进程时
// 不能丢（NSUserDefaults 默认是异步刷盘的）。
+ (void)flush {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    [[NSUserDefaults standardUserDefaults] synchronize];
#pragma clang diagnostic pop
}
@end

UIViewController *LCTTopViewController(void) {
    UIWindow *win = nil;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        if (scene.activationState != UISceneActivationStateForegroundActive &&
            scene.activationState != UISceneActivationStateForegroundInactive) continue;
        for (UIWindow *w in ((UIWindowScene *)scene).windows) {
            // 跳过悬浮按钮窗（无 rootViewController）和隐藏窗，别把弹窗呈到它上面
            if (w.hidden || !w.rootViewController) continue;
            if (w.isKeyWindow) { win = w; break; }
            if (!win || w.windowLevel < win.windowLevel) win = w;
        }
        if (win && win.isKeyWindow) break;
    }
    UIViewController *vc = win.rootViewController;
    while (vc.presentedViewController) vc = vc.presentedViewController;
    return vc;
}

static void LCTShowAlertRetry(NSString *title, NSString *msg, int retries) {
    dispatch_async(dispatch_get_main_queue(), ^{
        // 入口+每次重试都查客程序：重试等待期间切到客程序就丢弃，
        // 弹窗绝不能出现在客程序界面上。
        if (LCTIsGuestContext()) {
            LCTLog(@"alert dropped (guest context): %@", title); return;
        }
        UIViewController *top = LCTTopViewController();
        if (!top) { LCTLog(@"alert dropped (no top VC): %@", title); return; }
        if ([top isKindOfClass:UIAlertController.class]) {
            // 顶层已是弹窗时 present 会失败静默丢，稍后重试（上限 5 次防死循环）
            if (retries >= 5) { LCTLog(@"alert dropped (busy): %@", title); return; }
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{ LCTShowAlertRetry(title, msg, retries + 1); });
            return;
        }
        UIAlertController *a = [UIAlertController alertControllerWithTitle:title message:msg
            preferredStyle:UIAlertControllerStyleAlert];
        [a addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
        [top presentViewController:a animated:YES completion:nil];
    });
}
void LCTShowAlert(NSString *title, NSString *msg) {
    if (LCTIsGuestContext()) {
        LCTLog(@"alert dropped (guest context): %@", title); return;
    }
    LCTShowAlertRetry(title, msg, 0);
}

