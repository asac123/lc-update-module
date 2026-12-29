// 入口：dylib 被 TweakLoader 加载时 constructor 自动执行
#import "LCTCore.h"
#include <stdlib.h>

void LCTInstallFloatingButton(void);

__attribute__((constructor))
static void LCTMainInit(void) {
    // 双份加载守卫：同一进程里 Tweaks 与 UIAddOns 各放一份时，
    // 第二份直接返回，避免按钮/定时器/弹窗全都双份。
    if (getenv("LCT_MODULE_LOADED")) {
        LCTLog(@"duplicate module load skipped (already loaded in this process)");
        return;
    }
    setenv("LCT_MODULE_LOADED", "1", 1);
    LCTLog(@"loaded into %@ (%@) guest=%d",
           NSBundle.mainBundle.bundleIdentifier,
           NSBundle.mainBundle.infoDictionary[@"CFBundleShortVersionString"],
           LCTIsGuestContext());
    // 客程序进程里直接不启动：不装按钮、不扫描、不弹窗，更新维护只在 LC 宿主跑。
    // 单任务同进程（宿主先加载、客程序后启动）靠各入口的 LCTIsGuestContext 动态拦截。
    if (LCTIsGuestContext()) return;
    LCTStartAutoUpdateCheck();
    // 等 App 界面起来再挂悬浮按钮
    [[NSNotificationCenter defaultCenter]
        addObserverForName:UIApplicationDidBecomeActiveNotification
                    object:nil queue:NSOperationQueue.mainQueue
                usingBlock:^(NSNotification *n) { LCTInstallFloatingButton(); }];
}
