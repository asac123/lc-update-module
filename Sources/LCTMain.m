// 入口：dylib 被 TweakLoader 加载时 constructor 自动执行
#import "LCTCore.h"

void LCTInstallFloatingButton(void);

__attribute__((constructor))
static void LCTMainInit(void) {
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
