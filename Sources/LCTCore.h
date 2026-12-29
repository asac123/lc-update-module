// LCTCore.h — 核心：日志、设置、UI 工具。功能只有一个：IPA 更新维护。
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

// 模组自身版本（发新版时改这里，build.sh 会同步进 framework Info.plist，
// 线上 module.json 的 version 必须与此一致或更高才会触发自更新提示）
#define LCT_VERSION @"1.3.0"

// 日志：NSLog + 文件（Documents/LCTweak.log），方便排查
void LCTLog(NSString *fmt, ...) NS_FORMAT_FUNCTION(1,2);

// 设置：NSUserDefaults 封装，key 自动加前缀
@interface LCTSettings : NSObject
+ (BOOL)boolForKey:(NSString *)key default:(BOOL)d;
+ (void)setBool:(BOOL)v forKey:(NSString *)key;
+ (NSString *)stringForKey:(NSString *)key default:(NSString *)d;
+ (void)setString:(NSString *)v forKey:(NSString *)key;
+ (id _Nullable)objectForKey:(NSString *)key;
+ (void)setObject:(id _Nullable)v forKey:(NSString *)key;
@end

// UI 工具
UIViewController * _Nullable LCTTopViewController(void);
void LCTShowAlert(NSString *title, NSString *msg);

// 唯一入口：悬浮胶囊点击滑出侧边菜单，菜单项再打开「IPA 更新」列表页
// （可更新项 / 检查更新 / 源管理 / 自动检查设置都在这一页）
void LCTShowIPAUpdates(void);
// 侧边菜单动作：0 IPA更新 1 检查更新 2 已装应用 3 源/GitHub绑定
// 4 下载管理 5 更新历史 6 模组更新 7 自动检查设置
void LCTShowIPAUpdatesAction(NSInteger action);
// 加载时调用：按开关+间隔自动检查，有更新弹窗
void LCTStartAutoUpdateCheck(void);
// 设置变更（开关/间隔）后调用：重排定时器，立即生效不用重启 LC
void LCTRescheduleAutoCheck(void);
// 当前是否在客程序上下文（客程序进程，或单任务同进程里客程序在前台）。
// 客程序里不装按钮、不扫描、不弹窗——更新维护只在 LC 宿主界面跑。
BOOL LCTIsGuestContext(void);
// 胶囊网速开关变更后调用，立即生效
void LCTRefreshCapsuleSpeed(void);
// 同步悬浮胶囊显隐：客程序前台藏、宿主界面露（单任务同进程切换无通知，靠轮询兜底）
void LCTSyncFloatingVisibility(void);

NS_ASSUME_NONNULL_END
