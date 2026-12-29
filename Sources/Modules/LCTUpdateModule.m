// LCTUpdateModule — 自动维护当前安装的 IPA 更新
// 扫描 LC 已安装应用 -> 对照软件源(JSON) + GitHub Releases 绑定 -> 列出可更新
// -> 一键下载 IPA 并用 InstallAppNotification 交接 LC 安装流程（1.2.17 起）
#import "../LCTCore.h"
#import <CommonCrypto/CommonDigest.h>
#include <dlfcn.h>
#include <string.h>
#include <fcntl.h>
#include <unistd.h>
#include <sys/stat.h>
#include <zlib.h>

// 应用目录变化（装/更新/删）扫描完成后广播，打开着的更新列表直接用结果刷新，
// 不等用户点开/手动检查。userInfo: items / summary
static NSString * const kLCTAppsChangedNotification = @"LCTAppsChangedNotification";
// 交接安装后安排一串复查（实现在目录监听段）：安装完成时机不可知，
// 靠版本图变化触发与点开列表同等的强制检查，不等用户点进去。
static void LCTSchedulePostInstallRechecks(void);
// 装完自动删留底 IPA（实现在下载段）：已装版本 >= 留底版本才删，
// 待更新的（留底更新）保留。扫描/启动/安装后复查都调。
static void LCTCleanupInstalledDownloads(NSDictionary<NSString *, NSString *> *installedVersions);
// 更新历史（实现在下载段之后）：清理时作台账兜底，识别旧版留底
static NSArray<NSDictionary *> *LCTLoadHistory(void);
// 下载段前置声明（检查器回填已下载状态、清理旧留底查台账用）
@class LCTUpdateItem;
static NSString *LCTDownloadedPath(LCTUpdateItem *item);
static BOOL LCTValidateIPAFile(NSString *path, NSString * _Nullable expectedBundleID);
static BOOL LCTDownloadIsActive(NSString *path);
static NSMutableArray<NSDictionary *> *LCTLoadRegistry(void);
static void LCTSaveRegistry(NSArray<NSDictionary *> *entries);
static NSObject *LCTRegistryLock(void);

void LCTSetUpdateBadge(NSInteger count);
// 默认源：VPS 直链（零缓存）；GitHub raw 作备用源条目保留（VPS 挂了还能查，
// 两边内容同源、版本取最高，raw 的 CDN 缓存延迟不会把直链的新版压下去）。
static NSString * const kDefaultSource = @"https://example.com/apps.json";
static NSString * const kBackupSource = @"https://example.com/apps.json";
// 旧版默认源（就是现在的备用源），设置迁移时识别用
static NSString * const kLegacyDefaultSource = @"https://example.com/apps.json";

// ---------- 数据模型 ----------
@interface LCTInstalledApp : NSObject
@property NSString *name, *bundleID, *version, *path;
@property BOOL shared; // 共享应用（AppGroup）还是私有应用（本容器）
@end
@implementation LCTInstalledApp @end

@interface LCTUpdateItem : NSObject
@property LCTInstalledApp *app;
@property NSString *latestVersion, *downloadURL, *origin; // origin: 源名或 GitHub 仓库
@property NSString *notes; // 更新日志（源 localizedDescription/description 或 GitHub release body）
@property double progress;      // 0~1，-1 未开始
@property BOOL downloading, downloaded;
@end
@implementation LCTUpdateItem @end

// 留底文件已在本地时回填已下载状态：每轮检查新建 item 默认未下载，
// 自动下载完再打开列表仍显示「下载并安装」，点了才发现已下载。
static void LCTMarkDownloadedIfPresent(LCTUpdateItem *item) {
    NSString *path = LCTDownloadedPath(item);
    if ([NSFileManager.defaultManager fileExistsAtPath:path] &&
        LCTValidateIPAFile(path, item.app.bundleID)) {
        item.downloaded = YES;
        item.progress = 1;
    }
}

// 新应用检测（实现在自更新段之后，检查器完成时调用）
static void LCTDetectNewApps(NSArray<LCTInstalledApp *> *installed,
                             NSSet<NSString *> *sourceIDs,
                             NSDictionary *bindings, BOOL sourcesOK);

// 最近一次扫描/检查结果，供「已装应用」列表核对。
// 扫描在后台线程写、UI 在主线程读：全部经 @synchronized 存取快照，
// 列表页只用自己 init 时拿到的副本，避免数据源中途被换导致越界闪退。
static NSArray<LCTInstalledApp *> *lctLastInstalled = nil;
static NSSet<NSString *> *lctLastSourceIDs = nil;
static NSString *lctLastScanNote = nil;
static NSObject *LCTSnapshotLock(void) {
    static NSObject *lock; static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSObject new]; });
    return lock;
}
static NSArray<LCTInstalledApp *> *LCTLastInstalledSnapshot(void) {
    @synchronized (LCTSnapshotLock()) { return [lctLastInstalled copy] ?: @[]; }
}
static NSSet<NSString *> *LCTLastSourceIDsSnapshot(void) {
    @synchronized (LCTSnapshotLock()) { return [lctLastSourceIDs copy] ?: [NSSet set]; }
}
static NSString *LCTLastScanNoteSnapshot(void) {
    @synchronized (LCTSnapshotLock()) { return [lctLastScanNote copy]; }
}

// ---------- 工具 ----------
// 版本规范化：取点分段最多的那组数字，去掉一切前后缀。
// 源版本常带后缀（0.7.1-1 / 5.0.9-2 / 4.0.0-zh1 / 1.8.4-ios27），
// 已装 Info.plist 的 CFBundleShortVersionString 通常是纯数字（0.7.1）。
// 旧逻辑把 "-1" 当第四段数字，装完仍判源更新 -> 永远显示有更新；
// 只取第一组时 ios27-1.8.4 又会误取 [27]。改取段数最多的组（同段数取先出现的）：
// 0.7.1-1 -> [0,7,1]，ios27-1.8.4 -> [1,8,4]，2.3.9 (123) -> [2,3,9]，
// 5.0.0b6 -> [5,0,0]，root-andarium-1.2 -> [1,2]，v1.2 -> [1,2]。
// 后缀-only 更新（4.0.0-zh1 -> zh2）规范化后相等、不提示，是已知取舍，不改。
static NSArray<NSNumber *> *LCTNormalizeVersion(NSString *v) {
    if (![v isKindOfClass:NSString.class]) return @[];
    NSUInteger len = v.length;
    NSArray<NSNumber *> *best = @[];
    NSUInteger i = 0;
    while (i < len) {
        if (![NSCharacterSet.decimalDigitCharacterSet
              characterIsMember:[v characterAtIndex:i]]) { i++; continue; }
        NSMutableArray<NSNumber *> *parts = [NSMutableArray array];
        while (i < len) {
            NSUInteger start = i;
            while (i < len && [NSCharacterSet.decimalDigitCharacterSet
                   characterIsMember:[v characterAtIndex:i]]) i++;
            [parts addObject:@([[v substringWithRange:
                NSMakeRange(start, i - start)] integerValue])];
            // '.' 后必须跟数字才算下一段（尾随句点不算）
            if (i + 1 < len && [v characterAtIndex:i] == '.' &&
                [NSCharacterSet.decimalDigitCharacterSet
                 characterIsMember:[v characterAtIndex:i + 1]]) i++;
            else break;
        }
        if (parts.count > best.count) best = parts;
    }
    return best;
}
// 已装版本号：短版本号为空字符串/类型不对时回退 CFBundleVersion，
// 否则空版本与任何源版本比都判有更新，装完也消不掉。
static NSString *LCTInfoVersionString(NSDictionary *info) {
    for (NSString *key in @[@"CFBundleShortVersionString", @"CFBundleVersion"]) {
        id v = info[key];
        NSString *s = [v isKindOfClass:NSString.class] ? v
            : [v respondsToSelector:@selector(stringValue)] ? [v stringValue] : nil;
        s = [s stringByTrimmingCharactersInSet:
            NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (s.length) return s;
    }
    return nil;
}
// 下载地址校验：trim 后必须 http/https 且有 host，返回 trim 后的地址或 nil
static NSString *LCTValidDownloadURLString(NSString *raw) {
    if (![raw isKindOfClass:NSString.class]) return nil;
    NSString *s = [raw stringByTrimmingCharactersInSet:
        NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSURL *u = s.length ? [NSURL URLWithString:s] : nil;
    if (!u || !u.host.length ||
        !([u.scheme isEqualToString:@"http"] ||
          [u.scheme isEqualToString:@"https"])) return nil;
    return s;
}
static NSString *LCTNormalizedVersionString(NSString *v) {
    return [[LCTNormalizeVersion(v) valueForKey:@"stringValue"] componentsJoinedByString:@"."];
}
static NSComparisonResult LCTCompareVersion(NSString *a, NSString *b) {
    NSArray<NSNumber *> *pa = LCTNormalizeVersion(a);
    NSArray<NSNumber *> *pb = LCTNormalizeVersion(b);
    NSUInteger n = MAX(pa.count, pb.count);
    for (NSUInteger i = 0; i < n; i++) {
        NSInteger va = i < pa.count ? pa[i].integerValue : 0;
        NSInteger vb = i < pb.count ? pb[i].integerValue : 0;
        if (va != vb) return va > vb ? NSOrderedDescending : NSOrderedAscending;
    }
    return NSOrderedSame;
}

// 专用 session：同 host 并发拉满、短超时、走缓存
static NSURLSession *LCTSession(void) {
    static NSURLSession *session;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSURLSessionConfiguration *cfg = NSURLSessionConfiguration.defaultSessionConfiguration;
        cfg.HTTPMaximumConnectionsPerHost = 6;
        cfg.timeoutIntervalForRequest = 15;
        cfg.timeoutIntervalForResource = 30;
        cfg.requestCachePolicy = NSURLRequestUseProtocolCachePolicy;
        cfg.URLCache = [[NSURLCache alloc] initWithMemoryCapacity:8<<20 diskCapacity:32<<20 diskPath:nil];
        session = [NSURLSession sessionWithConfiguration:cfg];
    });
    return session;
}

// 源 JSON 本地缓存：Documents/LCTweakCache/<hash>.json + .meta(ETag/时间)
// TTL 内直接用缓存；过期带 If-None-Match，304 复用缓存。force=YES 跳过 TTL（手动检查）。
static NSString *LCTCacheDir(void) {
    NSString *dir = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/LCTweakCache"];
    [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    return dir;
}
static NSString *LCTCacheKey(NSString *url) {
    unsigned long h = 5381;
    for (NSUInteger i = 0; i < url.length; i++) h = h * 33 + [url characterAtIndex:i];
    return [NSString stringWithFormat:@"%lx", h];
}
// 源 JSON 语义校验：顶层字典含 apps 数组，且至少一条有效条目
// （字典 + 非空 bundleIdentifier）；合法空源必须有明确结构
// （apps 为空数组且带 name 字符串）。200 但语义不对（门户页 JSON、
// 字段改名、空对象）按拉取失败处理，绝不落缓存毒化好缓存。
static BOOL LCTIsValidSourceJSON(id json) {
    if (![json isKindOfClass:NSDictionary.class]) return NO;
    id apps = json[@"apps"];
    if (![apps isKindOfClass:NSArray.class]) return NO;
    if (![apps count])
        return [json[@"name"] isKindOfClass:NSString.class] &&
               [json[@"name"] length] > 0;
    for (id e in apps)
        if ([e isKindOfClass:NSDictionary.class] &&
            [e[@"bundleIdentifier"] isKindOfClass:NSString.class] &&
            [e[@"bundleIdentifier"] length]) return YES;
    return NO;
}
// validator 非空时，缓存命中/304/新响应/旧缓存兜底都要过语义校验，
// 过不了按拉取失败处理且不覆盖已有好缓存。
static void LCTFetchJSONOnce(NSString *urlStr, BOOL force, BOOL retried,
                         BOOL (^ _Nullable validator)(id json),
                         void (^done)(id _Nullable json, NSError * _Nullable err)) {
    if (![urlStr isKindOfClass:NSString.class] || !urlStr.length) {
        done(nil, [NSError errorWithDomain:@"LCT" code:1 userInfo:nil]); return;
    }
    NSURL *url = [NSURL URLWithString:urlStr];
    if (!url || !([url.scheme isEqualToString:@"http"] || [url.scheme isEqualToString:@"https"])) {
        done(nil, [NSError errorWithDomain:@"LCT" code:1 userInfo:nil]); return;
    }
    NSString *key = LCTCacheKey(urlStr);
    NSString *dataPath = [LCTCacheDir() stringByAppendingPathComponent:[key stringByAppendingString:@".json"]];
    NSString *metaPath = [LCTCacheDir() stringByAppendingPathComponent:[key stringByAppendingString:@".meta"]];
    NSDictionary *meta = [NSDictionary dictionaryWithContentsOfFile:metaPath];
    __block NSData *cached = [NSData dataWithContentsOfFile:dataPath];
    const NSUInteger kMaxResponseBytes = 20 << 20; // 源/清单响应上限 20MB
    if (cached.length > kMaxResponseBytes) {
        LCTLog(@"cached response too large (%lu bytes), ignoring cache %@",
               (unsigned long)cached.length, urlStr);
        cached = nil;
    }
    // 旧缓存先过语义校验：历史上毒化过的缓存不能再被当好数据用/兜底
    __block id cachedJSON = nil;
    if (cached) {
        id j = [NSJSONSerialization JSONObjectWithData:cached options:0 error:nil];
        if (j && (!validator || validator(j))) cachedJSON = j;
        else LCTLog(@"cached response failed validation, ignoring cache %@", urlStr);
    }
    const NSTimeInterval TTL = 1800; // 30 分钟
    NSTimeInterval cacheAge = NSDate.date.timeIntervalSince1970 -
        ([meta[@"time"] respondsToSelector:@selector(doubleValue)] ? [meta[@"time"] doubleValue] : 0);
    // cacheAge 为负是系统时钟回拨/meta 时间在未来，不能当新鲜缓存一直命中
    if (!force && cachedJSON && meta && cacheAge >= 0 && cacheAge < TTL) {
        LCTLog(@"cache hit %@", urlStr); done(cachedJSON, nil); return;
    }
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    [req setValue:@"LCTweakTemplate" forHTTPHeaderField:@"User-Agent"];
    if ([url.host isEqualToString:@"api.github.com"])
        [req setValue:@"application/vnd.github+json" forHTTPHeaderField:@"Accept"];
    if (force) {
        // 手动检查强制拉新：绕过本地缓存与 URLCache，不带 ETag，
        // 避免 CDN/缓存里的旧源数据让已更新的应用仍显示有更新。
        req.cachePolicy = NSURLRequestReloadIgnoringLocalAndRemoteCacheData;
        [req setValue:@"no-cache" forHTTPHeaderField:@"Cache-Control"];
    } else if (cachedJSON && [meta[@"etag"] isKindOfClass:NSString.class]) {
        [req setValue:meta[@"etag"] forHTTPHeaderField:@"If-None-Match"];
    }
    [[LCTSession() dataTaskWithRequest:req
        completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
            // cast 前验类型：非 HTTP 响应直接强转读 statusCode 会崩/读到垃圾
            NSHTTPURLResponse *http =
                [resp isKindOfClass:NSHTTPURLResponse.class]
                    ? (NSHTTPURLResponse *)resp : nil;
            NSInteger status = http ? http.statusCode : 0;
            if (!err && status == 304) {
                if (cachedJSON) {
                    NSMutableDictionary *m = [meta mutableCopy] ?: [NSMutableDictionary dictionary];
                    m[@"time"] = @(NSDate.date.timeIntervalSince1970);
                    [m writeToFile:metaPath atomically:YES];
                    LCTLog(@"cache 304 %@", urlStr);
                    done(cachedJSON, nil); return;
                }
                // 收到 304 却没有可用缓存（数据损坏/被删/语义毒化，meta 里的
                // ETag 还在）：数据+meta 一起清掉，去 ETag 强制重拉一次。
                [NSFileManager.defaultManager removeItemAtPath:dataPath error:nil];
                [NSFileManager.defaultManager removeItemAtPath:metaPath error:nil];
                cached = nil; cachedJSON = nil;
                if (!retried) {
                    LCTLog(@"cache 304 without usable cache, refetch %@", urlStr);
                    LCTFetchJSONOnce(urlStr, YES, YES, validator, done);
                    return;
                }
            }
            // 响应大小上限：超 20MB 拒绝处理（不解析、不落缓存），按失败兜底旧缓存
            BOOL tooLarge = data.length > kMaxResponseBytes;
            if (tooLarge)
                LCTLog(@"response too large (%lu bytes > 20MB), rejected %@",
                       (unsigned long)data.length, urlStr);
            // 非 2xx（GitHub 403 限流 / 404 / 5xx）绝不能缓存错误 JSON 毒化 30 分钟，
            // 也不能当成功解析成"无更新"。退回旧缓存，没有就报 HTTP 错误码。
            if (err || !data || tooLarge || status < 200 || status >= 300) {
                NSError *fail = err ?: [NSError errorWithDomain:tooLarge ? @"LCT" : @"LCTHTTP"
                    code:tooLarge ? 4 : status userInfo:nil];
                if (cachedJSON) {
                    // 退回旧缓存保住更新列表，但把失败一起报上去：调用方要记
                    // 「拉取失败、用缓存」，不能把旧数据当新鲜结果。
                    LCTLog(@"fetch failed (%ld), stale cache %@", (long)status, urlStr);
                    done(cachedJSON, fail); return;
                }
                LCTLog(@"fetch failed %@ status=%ld err=%@", urlStr, (long)status, err);
                done(nil, fail);
                return;
            }
            // 先解析+验语义再落缓存：200 但内容不是 JSON/结构不对
            // （门户页/截断/字段改名）时不能把坏数据缓存毒化后续检查，
            // 也不覆盖已有好缓存。
            id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:&err];
            if (!json || (validator && !validator(json))) {
                LCTLog(@"fetch %@ returned %@ (%lu bytes)", urlStr,
                       json ? @"semantically invalid JSON" : @"non-JSON",
                       (unsigned long)data.length);
                NSError *fail = err ?: [NSError errorWithDomain:@"LCT" code:3 userInfo:nil];
                if (cachedJSON) { done(cachedJSON, fail); return; }
                done(nil, fail);
                return;
            }
            [data writeToFile:dataPath atomically:YES];
            NSMutableDictionary *m = [NSMutableDictionary dictionary];
            m[@"time"] = @(NSDate.date.timeIntervalSince1970);
            // ETag 头大小写不保证（ETag/Etag），逐个比对取
            for (NSString *k in http.allHeaderFields)
                if ([k caseInsensitiveCompare:@"ETag"] == NSOrderedSame &&
                    [http.allHeaderFields[k] isKindOfClass:NSString.class])
                    m[@"etag"] = http.allHeaderFields[k];
            [m writeToFile:metaPath atomically:YES];
            done(json, nil);
        }] resume];
}
static void LCTFetchJSON(NSString *urlStr, BOOL force,
                         void (^done)(id _Nullable json, NSError * _Nullable err)) {
    LCTFetchJSONOnce(urlStr, force, NO, nil, done);
}
// 软件源专用：带语义校验的拉取（GitHub/模组清单结构不同，走通用版）
static void LCTFetchSourceJSON(NSString *urlStr, BOOL force,
                         void (^done)(id _Nullable json, NSError * _Nullable err)) {
    LCTFetchJSONOnce(urlStr, force, NO,
        ^BOOL(id json) { return LCTIsValidSourceJSON(json); }, done);
}

// ---------- 扫描已安装应用 ----------
// LC 宿主进程里 NSHomeDirectory 是 LC 容器；客程序里经 LC 路径重定向一般也能到。
// 扫描 Documents 下所有 .app 的 Info.plist（跳过 Tweaks/Downloads）。
static void LCTAddAppAtPath(NSString *appPath, BOOL shared,
                            NSMutableDictionary<NSString *, LCTInstalledApp *> *byID) {
  @try {
    if (!appPath.length || !byID) return;
    NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:
        [appPath stringByAppendingPathComponent:@"Info.plist"]];
    if (!info) { LCTLog(@"scan skip (no Info.plist): %@", appPath); return; }
    NSString *bid = nil;
    NSString *lcPath = [appPath stringByAppendingPathComponent:@"LCAppInfo.plist"];
    if ([NSFileManager.defaultManager fileExistsAtPath:lcPath]) {
        id v = [NSDictionary dictionaryWithContentsOfFile:lcPath][@"LCOrignalBundleIdentifier"];
        if ([v isKindOfClass:NSString.class] && [v length]) bid = v;
    }
    if (!bid && [info[@"CFBundleIdentifier"] isKindOfClass:NSString.class])
        bid = info[@"CFBundleIdentifier"];
    if (!bid.length) { LCTLog(@"scan skip (no bundle id): %@", appPath); return; }
    LCTInstalledApp *app = [LCTInstalledApp new];
    app.bundleID = bid;
    app.shared = shared;
    id nm = info[@"CFBundleDisplayName"] ?: info[@"CFBundleName"];
    app.name = [nm isKindOfClass:NSString.class] && [nm length] ? nm : appPath.lastPathComponent;
    app.version = LCTInfoVersionString(info) ?: @"0";
    app.path = appPath;
    LCTInstalledApp *old = byID[bid];
    if (old) {
        LCTLog(@"duplicate %@ %@ (%@) vs %@ (%@)", bid, old.version, old.path, app.version, app.path);
        if (LCTCompareVersion(app.version, old.version) != NSOrderedDescending) return;
    }
    byID[bid] = app;
  } @catch (NSException *e) {
    LCTLog(@"scan skip (exception %@ %@): %@", e.name, e.reason, appPath);
  }
}
// AppGroup 路径：LC 的 group id 带 Team ID 后缀
// （group.com.SideStore.SideStore.<TEAMID>，见 LCSharedUtils.appGroupID），
// 裸 group id 取不到容器——旧版就栽在这，共享应用一个都扫不到。
// 宿主进程里直接反射调用 LC 自己的 LCSharedUtils.appGroupPath 最准。
static NSString *LCTSharedAppsRoot(NSString **how) {
    if (how) *how = nil;
    // 反射调用 LC 内部方法必须全兜底：LC 的 appGroupID 内部在
    // teamIdentifier 为 nil 时会 stringByAppendingPathExtension:nil 抛异常，
    // 且 dispatch_once 里抛异常会毒化后续调用——2026-12-15 闪退疑似于此。
    // 任何异常/类型不对都降级到裸 group id，再不行只扫私有，绝不崩。
    @try {
        Class cls = NSClassFromString(@"LCSharedUtils");
        SEL sel = NSSelectorFromString(@"appGroupPath");
        if (cls && [cls respondsToSelector:sel]) {
            NSMethodSignature *sig = [cls methodSignatureForSelector:sel];
            const char *ret = sig ? sig.methodReturnType : NULL;
            if (ret && ret[0] == '@') { // 只认返回对象的方法
                id g = nil;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
                g = [cls performSelector:sel];
#pragma clang diagnostic pop
                NSString *path = nil;
                if ([g isKindOfClass:NSURL.class]) path = [(NSURL *)g path];
                else if ([g isKindOfClass:NSString.class]) path = g;
                if (path.length) {
                    if (how) *how = @"LCSharedUtils.appGroupPath";
                    return [path stringByAppendingPathComponent:@"LiveContainer/Applications"];
                }
                LCTLog(@"LCSharedUtils.appGroupPath returned %@ (%@)", g,
                       g ? NSStringFromClass([g class]) : @"nil");
            } else {
                LCTLog(@"LCSharedUtils.appGroupPath unexpected signature, skipped");
            }
        } else {
            LCTLog(@"LCSharedUtils class/method not found (not LC host?)");
        }
    } @catch (NSException *e) {
        LCTLog(@"LCSharedUtils.appGroupPath threw %@: %@ (degrading to private-only scan)",
               e.name, e.reason);
    }
    @try {
        for (NSString *gid in @[@"group.com.SideStore.SideStore", @"group.com.rileytestut.AltStore"]) {
            NSURL *g = [NSFileManager.defaultManager containerURLForSecurityApplicationGroupIdentifier:gid];
            if (g.path.length) {
                if (how) *how = gid;
                return [g.path stringByAppendingPathComponent:@"LiveContainer/Applications"];
            }
        }
    } @catch (NSException *e) {
        LCTLog(@"containerURLForSecurityApplicationGroupIdentifier threw %@: %@", e.name, e.reason);
    }
    return nil;
}
static NSArray<LCTInstalledApp *> *LCTScanInstalledAppsImpl(void) {
    NSDate *t0 = NSDate.date;
    NSMutableDictionary<NSString *, LCTInstalledApp *> *byID = [NSMutableDictionary dictionary];
    NSString *docs = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents"];
    NSMutableArray<NSDictionary *> *roots = [NSMutableArray array];
    [roots addObject:@{@"label": @"私有", @"path": [docs stringByAppendingPathComponent:@"Applications"],
                       @"shared": @NO}];
    NSString *how = nil;
    NSString *sharedRoot = LCTSharedAppsRoot(&how);
    NSMutableArray<NSString *> *notes = [NSMutableArray array];
    if (sharedRoot) {
        [roots addObject:@{@"label": @"共享", @"path": sharedRoot, @"shared": @YES}];
        LCTLog(@"shared apps root via %@: %@", how, sharedRoot);
    } else {
        LCTLog(@"shared apps root NOT accessible (app group container nil)");
        [notes addObject:@"共享应用目录读不到（AppGroup 容器取不到），共享应用未计入；多开 LC2/LC3 的私有应用也不在本容器内"];
    }
    NSUInteger privateCount = 0, sharedCount = 0;
    for (NSDictionary *root in roots) {
        NSString *path = root[@"path"];
        NSError *err = nil;
        NSArray<NSString *> *names = [NSFileManager.defaultManager
            contentsOfDirectoryAtPath:path error:&err];
        NSUInteger before = byID.count, folders = 0;
        for (NSString *name in names)
            if ([name.pathExtension isEqualToString:@"app"]) {
                folders++;
                LCTAddAppAtPath([path stringByAppendingPathComponent:name],
                                [root[@"shared"] boolValue], byID);
            }
        NSUInteger added = byID.count - before;
        if ([root[@"shared"] boolValue]) sharedCount = added; else privateCount = added;
        LCTLog(@"scan root [%@] %@ -> %lu folders, +%lu apps%@",
               root[@"label"], path, (unsigned long)folders, (unsigned long)added,
               err ? [NSString stringWithFormat:@" (error %@)", err] : @"");
        if (err && [root[@"shared"] boolValue])
            [notes addObject:@"共享应用目录读取失败，共享应用未计入"];
    }
    if (!byID.count) {
        LCTLog(@"scan fallback: recursive Documents");
        NSDirectoryEnumerator *en = [NSFileManager.defaultManager enumeratorAtPath:docs];
        for (NSString *rel in en) {
            if ([rel isEqualToString:@"Data"] || [rel isEqualToString:@"Tweaks"] ||
                [rel isEqualToString:@"LCTweakDownloads"] || [rel isEqualToString:@"LCTweakCache"]) {
                [en skipDescendants]; continue;
            }
            if (![rel.pathExtension isEqualToString:@"app"]) continue;
            [en skipDescendants];
            LCTAddAppAtPath([docs stringByAppendingPathComponent:rel], NO, byID);
        }
        privateCount = byID.count;
    }
    NSArray<LCTInstalledApp *> *result = [byID.allValues sortedArrayUsingComparator:
        ^NSComparisonResult(LCTInstalledApp *a, LCTInstalledApp *b) {
            return [a.name localizedCompare:b.name];
        }];
    @synchronized (LCTSnapshotLock()) {
        lctLastInstalled = result;
        lctLastScanNote = [NSString stringWithFormat:@"私有 %lu 个 · 共享 %lu 个%@",
            (unsigned long)privateCount, (unsigned long)sharedCount,
            notes.count ? [@"\n" stringByAppendingString:[notes componentsJoinedByString:@"\n"]] : @""];
    }
    LCTLog(@"scanned %lu installed apps (private %lu, shared %lu) in %.0fms: %@",
           (unsigned long)result.count, (unsigned long)privateCount,
           (unsigned long)sharedCount, -t0.timeIntervalSinceNow * 1000,
           [[result valueForKey:@"bundleID"] componentsJoinedByString:@","]);
    return result;
}

// 扫描总兜底：任何异常都返回上次结果/空数组，绝不让自动检查把 LC 带崩
static NSArray<LCTInstalledApp *> *LCTScanInstalledApps(void) {
    @try {
        return LCTScanInstalledAppsImpl() ?: @[];
    } @catch (NSException *e) {
        LCTLog(@"scan threw %@: %@ (returning last snapshot)", e.name, e.reason);
        return LCTLastInstalledSnapshot();
    }
}

// ---------- 源与绑定（存设置） ----------
// 源列表持久化语义（旧版 bug：删掉唯一默认源后存 nil，读取时又回退默认，
// 源永远删不掉/替换不了；添加源时又把隐含的默认源物化进列表，旧源一直留着）：
//   key 不存在（nil）= 从未设置 -> 用默认源（直链 + GitHub 备用）；
//   key 是数组（包括空数组）= 用户明确的列表，原样用，删光也不复活默认源。
static NSArray<NSString *> *LCTDefaultSources(void) {
    return @[kDefaultSource, kBackupSource];
}
static void LCTSaveSources(NSArray<NSString *> *sources) {
    // 显式存数组（空也存），和"从未设置"的 nil 区分开
    [LCTSettings setObject:sources ?: @[] forKey:@"updateSources"];
    LCTLog(@"sources saved: %@", sources.count ? [sources componentsJoinedByString:@","] : @"(empty)");
}
// 规范化用户输入的源地址：去空白/引号，没写 scheme 自动补 https://
// 返回 nil 表示无效
static NSString *LCTNormalizeSourceURL(NSString *input) {
    NSString *url = [input stringByTrimmingCharactersInSet:
        NSCharacterSet.whitespaceAndNewlineCharacterSet];
    url = [url stringByTrimmingCharactersInSet:
        [NSCharacterSet characterSetWithCharactersInString:@"\"'<>"]];
    if (!url.length) return nil;
    if (![url containsString:@"://"]) url = [@"https://" stringByAppendingString:url];
    NSURL *u = [NSURL URLWithString:url];
    if (!u || !u.host.length ||
        !([u.scheme isEqualToString:@"http"] || [u.scheme isEqualToString:@"https"]))
        return nil;
    return url;
}
static NSArray<NSString *> *LCTSources(void) {
    id s = [LCTSettings objectForKey:@"updateSources"];
    if (!s) {
        // 从未设置：直接用新默认源，无需迁移；标记置位，
        // 免得之后用户删直链只留备用源时被迁移逻辑塞回直链。
        if (![LCTSettings boolForKey:@"sourceMigrationV2Done" default:NO])
            [LCTSettings setBool:YES forKey:@"sourceMigrationV2Done"];
        return LCTDefaultSources();
    }
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    if ([s isKindOfClass:NSArray.class])
        for (id v in s)
            if ([v isKindOfClass:NSString.class] && [v length] && ![out containsObject:v])
                [out addObject:v];
    // 一次性迁移：存的是旧默认地址（GitHub raw）且没有新直链时，
    // 原地换成新直链，旧地址挪到末尾作备用。迁移标记防重复：
    // 之后用户再删直链只留 GitHub，也不会被迁移逻辑把直链塞回来。
    if (![LCTSettings boolForKey:@"sourceMigrationV2Done" default:NO]) {
        [LCTSettings setBool:YES forKey:@"sourceMigrationV2Done"];
        if ([out containsObject:kLegacyDefaultSource] &&
            ![out containsObject:kDefaultSource]) {
            [out removeObject:kLegacyDefaultSource];
            [out insertObject:kDefaultSource atIndex:0];
            [out addObject:kLegacyDefaultSource]; // 备用源条目保留
            LCTSaveSources(out);
            LCTLog(@"sources migrated to direct link, github kept as backup");
        }
    }
    return out;
}
// owner/repo 合法性：两段非空、只含 GitHub 允许的字符。
// 旧版只查含 "/"， "../x" 这类能拼进 api.github.com 路径里串到别的接口。
static BOOL LCTIsValidGitHubRepo(NSString *repo) {
    if (![repo isKindOfClass:NSString.class]) return NO;
    NSArray *parts = [repo componentsSeparatedByString:@"/"];
    if (parts.count != 2) return NO;
    static NSCharacterSet *bad; static dispatch_once_t once;
    dispatch_once(&once, ^{
        bad = [[NSCharacterSet characterSetWithCharactersInString:
            @"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-"]
            invertedSet];
    });
    for (NSString *part in parts)
        if (!part.length || [part rangeOfCharacterFromSet:bad].location != NSNotFound ||
            [part isEqualToString:@"."] || [part isEqualToString:@".."])
            return NO;
    return YES;
}
static NSDictionary<NSString *, NSString *> *LCTGitHubBindings(void) {
    id b = [LCTSettings objectForKey:@"githubBindings"];
    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    if ([b isKindOfClass:NSDictionary.class])
        [b enumerateKeysAndObjectsUsingBlock:^(id k, id v, BOOL *stop) {
            if ([k isKindOfClass:NSString.class] && LCTIsValidGitHubRepo(v))
                out[k] = v;
        }];
    return out;
}

// ---------- 检查更新 ----------
@interface LCTUpdateChecker : NSObject
// progress 在主队列回调：状态文字 + 当前已发现的可更新项（增量刷新）
// completion 带 sourceFailed：有源拉取失败且 items 为空时调用方保留旧徽章，
 // 不能把「拉不到源」误报成「没有更新」清零徽章。
+ (void)checkForce:(BOOL)force
          progress:(void (^ _Nullable)(NSString *status, NSArray<LCTUpdateItem *> *partial))progress
        completion:(void (^)(NSArray<LCTUpdateItem *> *items, NSString *summary, BOOL sourceFailed))done;
@end

@implementation LCTUpdateChecker
+ (void)checkForce:(BOOL)force
          progress:(void (^)(NSString *, NSArray<LCTUpdateItem *> *))progress
        completion:(void (^)(NSArray<LCTUpdateItem *> *, NSString *, BOOL))done {
    static BOOL running = NO;
    static NSMutableArray *waiters = nil;      // 普通请求：共享在跑检查的结果
    static NSMutableArray *forceWaiters = nil; // 强制请求：跑完再重查一轮
    @synchronized (self) {
        if (running) {
            // 已有检查在跑（可能用的是改源前的旧列表）：
            // 普通请求共享结果不重复拉源；强制请求（手动/改源后）不能拿旧结果，
            // 排队等当前跑完再用最新源列表重查一轮。
            if (force) {
                if (!forceWaiters) forceWaiters = [NSMutableArray array];
                [forceWaiters addObject:@{@"done": done,
                    @"progress": (id)progress ?: [NSNull null]}];
                LCTLog(@"force check queued after in-flight check");
            } else {
                if (!waiters) waiters = [NSMutableArray array];
                [waiters addObject:done];
                LCTLog(@"check joined in-flight check");
            }
            return;
        }
        running = YES;
    }
    // 扫描是同步文件 IO，放后台队列，别卡主线程 UI
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [self checkForceInternal:force progress:progress
            completion:^(NSArray<LCTUpdateItem *> *items, NSString *summary, BOOL sourceFailed) {
            NSArray *pending, *pendingForce;
            @synchronized (self) {
                pending = [waiters copy]; waiters = nil;
                pendingForce = [forceWaiters copy]; forceWaiters = nil;
                if (!pendingForce.count) running = NO;
                // 有强制待办时 running 保持 YES，下面重查一轮
            }
            done(items, summary, sourceFailed);
            for (void (^w)(NSArray *, NSString *, BOOL) in pending)
                w(items, summary, sourceFailed);
            if (pendingForce.count) {
                // 多个强制请求合并成一轮重查，结果分发给全部
                NSDictionary *first = pendingForce[0];
                id prog = first[@"progress"];
                dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                    [self checkForceInternal:YES
                        progress:([prog isKindOfClass:NSNull.class] ? nil : prog)
                        completion:^(NSArray<LCTUpdateItem *> *items2, NSString *summary2, BOOL sourceFailed2) {
                        NSArray *more, *moreForce;
                        @synchronized (self) {
                            more = [waiters copy]; waiters = nil;
                            moreForce = [forceWaiters copy]; forceWaiters = nil;
                            running = NO;
                        }
                        for (NSDictionary *w in pendingForce) {
                            void (^d)(NSArray *, NSString *, BOOL) = w[@"done"];
                            d(items2, summary2, sourceFailed2);
                        }
                        for (void (^w)(NSArray *, NSString *, BOOL) in more)
                            w(items2, summary2, sourceFailed2);
                        // 重查期间又来了强制请求：再排一轮（走正常入口，running 已清）
                        for (NSDictionary *w in moreForce) {
                            id p = w[@"progress"];
                            [self checkForce:YES
                                progress:([p isKindOfClass:NSNull.class] ? nil : p)
                                completion:w[@"done"]];
                        }
                    }];
                });
            }
        }];
    });
}
+ (void)checkForceInternal:(BOOL)force
          progress:(void (^)(NSString *, NSArray<LCTUpdateItem *> *))progress
        completion:(void (^)(NSArray<LCTUpdateItem *> *, NSString *, BOOL))done {
    NSDate *t0 = NSDate.date;
    NSArray<LCTInstalledApp *> *installed = LCTScanInstalledApps();
    {   // 扫描顺带清存量：已装版本 >= 留底 IPA 版本的删掉（装完自动删），
        // 留底比已装新的（待更新未装）保留。客程序在清理函数内拦截。
        NSMutableDictionary<NSString *, NSString *> *verMap = [NSMutableDictionary dictionary];
        for (LCTInstalledApp *a in installed)
            if (a.bundleID.length && a.version.length) verMap[a.bundleID] = a.version;
        LCTCleanupInstalledDownloads(verMap);
    }
    NSArray<NSString *> *sources = LCTSources();
    NSDictionary *bindings = LCTGitHubBindings();
    NSMutableArray<LCTUpdateItem *> *items = [NSMutableArray array];
    NSMutableArray<NSString *> *notes = [NSMutableArray array];
    __block NSUInteger totalTasks = sources.count, doneTasks = 0, sourceFailures = 0;
    void (^report)(void) = ^{
        if (!progress) return;
        NSMutableDictionary *best = [NSMutableDictionary dictionary];
        @synchronized (items) {
            for (LCTUpdateItem *it in items) {
                LCTUpdateItem *old = best[it.app.bundleID];
                if (!old || LCTCompareVersion(it.latestVersion, old.latestVersion) == NSOrderedDescending)
                    best[it.app.bundleID] = it;
            }
        }
        NSArray *partial = [best.allValues sortedArrayUsingComparator:^NSComparisonResult(LCTUpdateItem *a, LCTUpdateItem *b) {
            return [a.app.name compare:b.app.name];
        }];
        NSUInteger doneSnap;
        @synchronized (notes) { doneSnap = doneTasks; }
        NSString *status = [NSString stringWithFormat:@"已扫 %lu 个应用 · 源 %lu/%lu · 已发现 %lu 个可更新",
            (unsigned long)installed.count, (unsigned long)doneSnap,
            (unsigned long)totalTasks, (unsigned long)partial.count];
        dispatch_async(dispatch_get_main_queue(), ^{ progress(status, partial); });
    };
    NSMutableDictionary<NSString *, LCTInstalledApp *> *byID = [NSMutableDictionary dictionary];
    for (LCTInstalledApp *a in installed) byID[a.bundleID] = a;
    for (NSString *bid in bindings) if (byID[bid]) totalTasks++;
    NSMutableSet<NSString *> *freshSourceIDs = [NSMutableSet set];

    dispatch_group_t group = dispatch_group_create();
    report();

    // 1) 软件源（AltStore/SideStore JSON 格式）
    for (NSString *src in sources) {
        dispatch_group_enter(group);
        LCTFetchSourceJSON(src, force, ^(id json, NSError *err) {
            if (![json isKindOfClass:NSDictionary.class]) {
                LCTLog(@"source fetch failed %@: %@", src, err);
                NSString *why = [err.domain isEqualToString:@"LCTHTTP"]
                    ? [NSString stringWithFormat:@"HTTP %ld", (long)err.code] : @"网络错误";
                @synchronized (notes) { sourceFailures++;
                    [notes addObject:[NSString stringWithFormat:@"源拉取失败(%@): %@", why, src]]; }
                @synchronized (notes) { doneTasks++; } report(); dispatch_group_leave(group); return;
            }
            if (err) { // 拉取失败退回的旧缓存：列表照用，但记失败
                NSString *why = [err.domain isEqualToString:@"LCTHTTP"]
                    ? [NSString stringWithFormat:@"HTTP %ld", (long)err.code] : @"网络错误";
                @synchronized (notes) { sourceFailures++;
                    [notes addObject:[NSString stringWithFormat:
                        @"源拉取失败(%@)，显示缓存结果: %@", why, src]]; }
            }
            if (![json[@"apps"] isKindOfClass:NSArray.class]) {
                // 语义毒化兜底：apps 缺失/类型错误按源拉取失败计，
                // 不能当「源里没有应用」把更新列表和徽章打空。
                LCTLog(@"source %@ missing/invalid apps field", src);
                @synchronized (notes) { sourceFailures++;
                    [notes addObject:[NSString stringWithFormat:
                        @"源数据结构异常(无 apps): %@", src]]; }
                @synchronized (notes) { doneTasks++; } report();
                dispatch_group_leave(group); return;
            }
            NSString *srcName = [json[@"name"] isKindOfClass:NSString.class] ? json[@"name"] : src;
            {
                // 本轮源 ID 集合从零收集（旧版在上轮快照上只增不减，
                // 源里删掉的应用永远显示「在源里」、新装检测也不再提示）。
                // 全部源都拉成功才在收尾替换快照；有失败保留上轮好数据。
                NSMutableSet *ids = [NSMutableSet set];
                for (NSDictionary *e in ([json[@"apps"] isKindOfClass:NSArray.class] ? json[@"apps"] : @[]))
                    if ([e isKindOfClass:NSDictionary.class] &&
                        [e[@"bundleIdentifier"] isKindOfClass:NSString.class])
                        [ids addObject:e[@"bundleIdentifier"]];
                @synchronized (freshSourceIDs) { [freshSourceIDs unionSet:ids]; }
            }
            NSArray *entries = [json[@"apps"] isKindOfClass:NSArray.class] ? json[@"apps"] : @[];
            LCTLog(@"source %@ (%@): %lu entries", srcName, src, (unsigned long)entries.count);
            for (NSDictionary *entry in entries) {
                if (![entry isKindOfClass:NSDictionary.class]) continue;
                if (![entry[@"bundleIdentifier"] isKindOfClass:NSString.class]) continue;
                LCTInstalledApp *app = byID[entry[@"bundleIdentifier"]];
                if (!app) continue;
                // 新格式 versions[] / 旧格式 version+downloadURL
                NSString *ver = nil, *dl = nil, *notes = nil;
                NSArray *versions = entry[@"versions"];
                if ([versions isKindOfClass:NSArray.class] && versions.count) {
                    for (NSDictionary *v in versions) {
                        if (![v isKindOfClass:NSDictionary.class]) continue;
                        // 只认版本齐全且下载链接合法（trim 后 http/https+host）
                        // 的条目：最高版链接不合法时自动退到次高版。
                        NSString *vdl = LCTValidDownloadURLString(v[@"downloadURL"]);
                        if (![v[@"version"] isKindOfClass:NSString.class] ||
                            ![v[@"version"] length] || !vdl) continue;
                        if (!ver || LCTCompareVersion(v[@"version"], ver) == NSOrderedDescending) {
                            ver = v[@"version"]; dl = vdl;
                            notes = [v[@"localizedDescription"] isKindOfClass:NSString.class]
                                ? v[@"localizedDescription"]
                                : [v[@"description"] isKindOfClass:NSString.class]
                                    ? v[@"description"] : nil;
                        }
                    }
                }
                if (!ver && [entry[@"version"] isKindOfClass:NSString.class] &&
                    [entry[@"version"] length] &&
                    LCTValidDownloadURLString(entry[@"downloadURL"])) {
                    ver = entry[@"version"];
                    dl = LCTValidDownloadURLString(entry[@"downloadURL"]);
                }
                if (!notes.length)
                    notes = [entry[@"localizedDescription"] isKindOfClass:NSString.class]
                        ? entry[@"localizedDescription"]
                        : [entry[@"description"] isKindOfClass:NSString.class]
                            ? entry[@"description"] : nil;
                LCTLog(@"matched %@ installed=%@ (norm %@) source=%@ (norm %@) update=%d",
                       app.bundleID, app.version, LCTNormalizedVersionString(app.version),
                       ver, LCTNormalizedVersionString(ver ?: @""),
                       ver && LCTCompareVersion(ver, app.version) == NSOrderedDescending);
                if (ver && dl && LCTCompareVersion(ver, app.version) == NSOrderedDescending) {
                    LCTUpdateItem *it = [LCTUpdateItem new];
                    it.app = app; it.latestVersion = ver; it.downloadURL = dl; it.origin = srcName;
                    it.notes = notes;
                    LCTMarkDownloadedIfPresent(it);
                    @synchronized (items) { [items addObject:it]; }
                }
            }
            @synchronized (notes) { doneTasks++; } report();
            dispatch_group_leave(group);
        });
    }

    // 2) GitHub Releases 绑定：bundleID -> "owner/repo"
    [bindings enumerateKeysAndObjectsUsingBlock:^(NSString *bid, NSString *repo, BOOL *stop) {
        LCTInstalledApp *app = byID[bid];
        if (!app) return;
        dispatch_group_enter(group);
        NSString *api = [NSString stringWithFormat:@"https://api.github.com/repos/%@/releases/latest", repo];
        LCTFetchJSON(api, force, ^(id json, NSError *err) {
            if ([json isKindOfClass:NSDictionary.class] &&
                [json[@"tag_name"] isKindOfClass:NSString.class]) {
                if (err) // 旧缓存结果：照用但在摘要里标明拉取失败
                    @synchronized (notes) { [notes addObject:[NSString stringWithFormat:
                        @"GitHub 拉取失败，显示缓存结果: %@", repo]]; }
                NSString *tag = json[@"tag_name"];
                NSString *ver = [tag hasPrefix:@"v"] ? [tag substringFromIndex:1] : tag;
                NSString *dl = nil, *dlFallback = nil;
                NSArray *assets = [json[@"assets"] isKindOfClass:NSArray.class] ? json[@"assets"] : @[];
                for (NSDictionary *asset in assets) {
                    if (![asset isKindOfClass:NSDictionary.class]) continue;
                    NSString *an = asset[@"name"];
                    NSString *assetURL =
                        LCTValidDownloadURLString(asset[@"browser_download_url"]);
                    if (![an isKindOfClass:NSString.class] || !assetURL) continue;
                    if (![an.lowercaseString hasSuffix:@".ipa"]) continue;
                    // 避开模拟器包，优先真机包
                    if ([an.lowercaseString containsString:@"simulator"]) {
                        if (!dlFallback) dlFallback = assetURL;
                        continue;
                    }
                    dl = assetURL; break;
                }
                if (!dl) dl = dlFallback;
                LCTLog(@"matched %@ installed=%@ (norm %@) github=%@ (norm %@) update=%d",
                       app.bundleID, app.version, LCTNormalizedVersionString(app.version),
                       ver, LCTNormalizedVersionString(ver ?: @""),
                       ver && LCTCompareVersion(ver, app.version) == NSOrderedDescending);
                if (ver && dl && LCTCompareVersion(ver, app.version) == NSOrderedDescending) {
                    LCTUpdateItem *it = [LCTUpdateItem new];
                    it.app = app; it.latestVersion = ver; it.downloadURL = dl;
                    it.origin = [NSString stringWithFormat:@"GitHub %@", repo];
                    it.notes = [json[@"body"] isKindOfClass:NSString.class] ? json[@"body"] : nil;
                    LCTMarkDownloadedIfPresent(it);
                    @synchronized (items) { [items addObject:it]; }
                }
            } else {
                NSString *why = err.code == 403 || err.code == 429 ? @"GitHub 限流，稍后再试"
                    : [err.domain isEqualToString:@"LCTHTTP"]
                        ? [NSString stringWithFormat:@"HTTP %ld", (long)err.code] : @"网络错误";
                @synchronized (notes) { [notes addObject:[NSString stringWithFormat:@"GitHub 拉取失败(%@): %@", why, repo]]; }
            }
            @synchronized (notes) { doneTasks++; } report();
            dispatch_group_leave(group);
        });
    }];

    dispatch_group_notify(group, dispatch_get_main_queue(), ^{
        // 源全部拉成功（含删光源的空集合）才用本轮集合替换快照，
        // 源里已删的应用随之退出「在源里」；有源失败则保留上轮好数据。
        if (sourceFailures == 0)
            @synchronized (LCTSnapshotLock()) {
                lctLastSourceIDs = [freshSourceIDs copy];
            }
        // 同一 App 多来源只留版本最高的
        NSMutableDictionary *best = [NSMutableDictionary dictionary];
        for (LCTUpdateItem *it in items) {
            LCTUpdateItem *old = best[it.app.bundleID];
            if (!old || LCTCompareVersion(it.latestVersion, old.latestVersion) == NSOrderedDescending)
                best[it.app.bundleID] = it;
        }
        NSArray *final = [best.allValues sortedArrayUsingComparator:^NSComparisonResult(LCTUpdateItem *a, LCTUpdateItem *b) {
            return [a.app.name compare:b.app.name];
        }];
        NSString *summary = [NSString stringWithFormat:@"%@已装 %lu 个（%@），可更新 %lu 个%@",
            installed.count ? @"" : @"未扫描到已装应用（检查模块是否在 LC 宿主里运行）\n",
            (unsigned long)installed.count, LCTLastScanNoteSnapshot() ?: @"",
            (unsigned long)final.count,
            notes.count ? [@"\n" stringByAppendingString:[notes componentsJoinedByString:@"\n"]] : @""];
        LCTLog(@"update check %.0fms: %@", -t0.timeIntervalSinceNow * 1000, summary);
        done(final, summary, sourceFailures > 0);
        // 新安装应用检测：源全部拉取成功才判（拉失败时 sourceIDs 不全会误报）
        LCTDetectNewApps(installed, LCTLastSourceIDsSnapshot(), bindings,
                         sourceFailures == 0);
    });
}
@end

// ---------- 下载 + 交接安装 ----------
static NSString *LCTDownloadDir(void) {
    NSString *dir = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/LCTweakDownloads"];
    [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    return dir;
}
static NSString *LCTSafeFileComponent(NSString *v) {
    // 版本号/bundleId 里可能有 / 等字符，直接拼路径会写到别处或失败。
    // 不安全字符编码成 %XX（% 本身也编码）而不是统一变 _：旧版 "1.2/3"
    // 与 "1.2_3" 撞同一留底文件，会把别的版本误判为已下载。
    NSMutableString *out = [NSMutableString string];
    for (NSUInteger i = 0; i < v.length; i++) {
        unichar c = [v characterAtIndex:i];
        BOOL ok = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
                  (c >= '0' && c <= '9') || c == '.' || c == '-' || c == '_';
        if (ok) [out appendFormat:@"%C", c];
        else [out appendFormat:@"%%%02X", c];
    }
    return out.length ? out : @"app";
}
static NSString *LCTDownloadedPath(LCTUpdateItem *item) {
    return [LCTDownloadDir() stringByAppendingPathComponent:
        [NSString stringWithFormat:@"%@-%@.ipa",
            LCTSafeFileComponent(item.app.bundleID),
            LCTSafeFileComponent(item.latestVersion)]];
}
// 校验留底文件真是 IPA：解析 zip 中央目录，必须有
// Payload/<App>.app/Info.plist；给了目标 bundleId 时尽量提取
// Info.plist（stored 直接读，deflate 用 libz inflate）核对
// CFBundleIdentifier 一致。提取/解析失败时只要 Payload 结构通过
// 就放行并打日志（加密条目/怪 zip 不误杀），但提取出 ID 且不一致
// 必须拒绝——串包/下错应用的包绝不能交接安装。
static uint16_t LCTZipLE16(const unsigned char *b, NSUInteger off) {
    uint16_t v; memcpy(&v, b + off, 2); return v;
}
static uint32_t LCTZipLE32(const unsigned char *b, NSUInteger off) {
    uint32_t v; memcpy(&v, b + off, 4); return v;
}
static uint64_t LCTZipLE64(const unsigned char *b, NSUInteger off) {
    uint64_t v; memcpy(&v, b + off, 8); return v;
}
static NSData *LCTReadFileRange(NSFileHandle *fh, unsigned long long off,
                                NSUInteger len) {
    @try {
        [fh seekToFileOffset:off];
        NSData *d = [fh readDataOfLength:len];
        return d.length == len ? d : nil;
    } @catch (NSException *e) { return nil; }
}
// 提取中央目录条目内容；失败返回 nil（调用方降级为结构校验放行）
static NSData *LCTZipExtractEntry(NSFileHandle *fh, unsigned long long fileSize,
                                  uint16_t method, uint16_t flags,
                                  unsigned long long compSize,
                                  unsigned long long uncompSize,
                                  unsigned long long localOffset) {
    if (flags & 0x1) return nil; // 加密条目提不了
    if (uncompSize > 10ULL << 20) return nil; // Info.plist 不该超过 10MB
    if (localOffset + 30 > fileSize) return nil;
    NSData *lh = LCTReadFileRange(fh, localOffset, 30);
    if (!lh || LCTZipLE32(lh.bytes, 0) != 0x04034b50) return nil;
    unsigned long long dataOff = localOffset + 30 +
        LCTZipLE16(lh.bytes, 26) + LCTZipLE16(lh.bytes, 28);
    if (dataOff + compSize > fileSize || compSize > 10ULL << 20) return nil;
    NSData *comp = LCTReadFileRange(fh, dataOff, (NSUInteger)compSize);
    if (!comp) return nil;
    if (method == 0) return comp.length == uncompSize ? comp : nil;
    if (method != 8) return nil; // 只认 stored/deflate
    NSMutableData *out = [NSMutableData dataWithLength:(NSUInteger)uncompSize];
    z_stream zs; memset(&zs, 0, sizeof(zs));
    zs.next_in = (Bytef *)comp.bytes;
    zs.avail_in = (uInt)comp.length;
    zs.next_out = out.mutableBytes;
    zs.avail_out = (uInt)out.length;
    if (inflateInit2(&zs, -MAX_WBITS) != Z_OK) return nil;
    int rc = inflate(&zs, Z_FINISH);
    unsigned long produced = zs.total_out;
    inflateEnd(&zs);
    if ((rc != Z_STREAM_END && rc != Z_OK) || produced != uncompSize)
        return nil;
    return out;
}
static BOOL LCTValidateIPAFile(NSString *path, NSString *expectedBundleID) {
    NSDictionary *attrs = [NSFileManager.defaultManager attributesOfItemAtPath:path error:nil];
    unsigned long long size = [attrs[NSFileSize] unsignedLongLongValue];
    if (size < 1024) return NO;
    NSFileHandle *fh = [NSFileHandle fileHandleForReadingAtPath:path];
    if (!fh) return NO;
    BOOL ok = NO;
    @try {
        NSData *head = LCTReadFileRange(fh, 0, 4);
        if (!head || LCTZipLE32(head.bytes, 0) != 0x04034b50) return NO;
        // 尾部找 EOCD（22 字节 + 最长 64K 注释），从尾往前找签名且
        // 注释长度与剩余字节吻合，防文件内容里碰巧出现签名误判。
        unsigned long long tailLen = MIN(size, 22ULL + 65536ULL);
        NSData *tail = LCTReadFileRange(fh, size - tailLen, (NSUInteger)tailLen);
        if (!tail || tail.length < 22) return NO;
        const unsigned char *tb = tail.bytes;
        NSInteger eocd = -1;
        for (NSInteger i = (NSInteger)tail.length - 22; i >= 0; i--) {
            if (LCTZipLE32(tb, (NSUInteger)i) == 0x06054b50 &&
                i + 22 + LCTZipLE16(tb, (NSUInteger)i + 20) == (NSInteger)tail.length) {
                eocd = i; break;
            }
        }
        if (eocd < 0) return NO;
        unsigned long long cdSize = LCTZipLE32(tb, eocd + 12);
        unsigned long long cdOffset = LCTZipLE32(tb, eocd + 16);
        unsigned long long entries = LCTZipLE16(tb, eocd + 10);
        if (cdSize == 0xFFFFFFFFULL || cdOffset == 0xFFFFFFFFULL ||
            entries == 0xFFFFULL) {
            // ZIP64：EOCD 前 20 字节是 locator，指向 ZIP64 EOCD 记录
            if (eocd < 20 || LCTZipLE32(tb, eocd - 20) != 0x07064b50) {
                LCTLog(@"IPA validate: zip64 without locator, structure-only pass %@",
                       path.lastPathComponent);
                return YES;
            }
            unsigned long long recOff = LCTZipLE64(tb, eocd - 20 + 8);
            NSData *rec = LCTReadFileRange(fh, recOff, 56);
            if (!rec || LCTZipLE32(rec.bytes, 0) != 0x06064b50) {
                LCTLog(@"IPA validate: zip64 record unreadable, structure-only pass %@",
                       path.lastPathComponent);
                return YES;
            }
            entries = LCTZipLE64(rec.bytes, 32);
            cdSize = LCTZipLE64(rec.bytes, 40);
            cdOffset = LCTZipLE64(rec.bytes, 48);
        }
        if (!entries || entries > 200000 || cdOffset + cdSize > size ||
            cdSize > 64ULL << 20) return NO;
        NSData *cd = LCTReadFileRange(fh, cdOffset, (NSUInteger)cdSize);
        if (!cd) return NO;
        const unsigned char *b = cd.bytes;
        NSUInteger off = 0;
        BOOL foundInfoPlist = NO;
        for (unsigned long long n = 0; n < entries; n++) {
            if (off + 46 > cd.length ||
                LCTZipLE32(b, off) != 0x02014b50) return NO;
            uint16_t flags = LCTZipLE16(b, off + 8);
            uint16_t method = LCTZipLE16(b, off + 10);
            unsigned long long compSize = LCTZipLE32(b, off + 20);
            unsigned long long uncompSize = LCTZipLE32(b, off + 24);
            uint16_t nameLen = LCTZipLE16(b, off + 28);
            uint16_t extraLen = LCTZipLE16(b, off + 30);
            uint16_t commentLen = LCTZipLE16(b, off + 32);
            unsigned long long localOffset = LCTZipLE32(b, off + 42);
            if (off + 46 + nameLen + extraLen + commentLen > cd.length)
                return NO;
            // ZIP64 扩展字段（0x0001）：尺寸/偏移为 0xFFFFFFFF 时从 extra 取
            if (compSize == 0xFFFFFFFFULL || uncompSize == 0xFFFFFFFFULL ||
                localOffset == 0xFFFFFFFFULL) {
                NSUInteger eo = off + 46 + nameLen, eEnd = eo + extraLen;
                while (eo + 4 <= eEnd) {
                    uint16_t tag = LCTZipLE16(b, eo);
                    uint16_t len = LCTZipLE16(b, eo + 2);
                    if (eo + 4 + len > eEnd) break;
                    if (tag == 0x0001) {
                        NSUInteger vo = eo + 4;
                        if (uncompSize == 0xFFFFFFFFULL && vo + 8 <= eo + 4 + len) {
                            uncompSize = LCTZipLE64(b, vo); vo += 8;
                        }
                        if (compSize == 0xFFFFFFFFULL && vo + 8 <= eo + 4 + len) {
                            compSize = LCTZipLE64(b, vo); vo += 8;
                        }
                        if (localOffset == 0xFFFFFFFFULL && vo + 8 <= eo + 4 + len)
                            localOffset = LCTZipLE64(b, vo);
                    }
                    eo += 4 + len;
                }
            }
            NSString *name = [[NSString alloc]
                initWithBytes:b + off + 46 length:nameLen
                     encoding:NSUTF8StringEncoding];
            NSArray<NSString *> *parts = [name componentsSeparatedByString:@"/"];
            if (parts.count == 3 && [parts[0] isEqualToString:@"Payload"] &&
                [parts[1].lowercaseString hasSuffix:@".app"] &&
                [parts[2] isEqualToString:@"Info.plist"]) {
                foundInfoPlist = YES;
                if (expectedBundleID.length) {
                    NSData *plistData = LCTZipExtractEntry(
                        fh, size, method, flags, compSize, uncompSize, localOffset);
                    id plist = plistData
                        ? [NSPropertyListSerialization
                              propertyListWithData:plistData options:0
                                            format:nil error:nil] : nil;
                    NSString *bid = [plist isKindOfClass:NSDictionary.class] &&
                        [plist[@"CFBundleIdentifier"] isKindOfClass:NSString.class]
                        ? plist[@"CFBundleIdentifier"] : nil;
                    if (bid.length) {
                        if (![bid isEqualToString:expectedBundleID]) {
                            LCTLog(@"IPA validate: bundle id mismatch %@ != %@ (%@)",
                                   bid, expectedBundleID, path.lastPathComponent);
                            return NO;
                        }
                    } else {
                        LCTLog(@"IPA validate: Info.plist extract failed, "
                               @"Payload structure pass (%@)",
                               path.lastPathComponent);
                    }
                }
                break;
            }
            off += 46 + nameLen + extraLen + commentLen;
        }
        ok = foundInfoPlist;
        if (!ok)
            LCTLog(@"IPA validate: no Payload/*.app/Info.plist in %@",
                   path.lastPathComponent);
        return ok;
    } @catch (NSException *e) {
        LCTLog(@"IPA validate threw %@: %@ (%@)", e.name, e.reason,
               path.lastPathComponent);
        return NO;
    } @finally {
        [fh closeFile];
    }
}
// 台账 pending 字段验类型：plist 被改坏/旧版写错类型时
// 直接 boolValue 可能崩或误判，只认 NSNumber。
static BOOL LCTRegistryPending(NSDictionary *entry) {
    id v = entry[@"pending"];
    return [v isKindOfClass:NSNumber.class] ? [v boolValue] : NO;
}
// 清掉同 App 旧版本留底，下载目录不无限涨。
// 不能只按 safe(bundleID)+"-" 前缀删：com.foo 会匹配 com.foo-bar 的
// 留底（另一个 App 待安装的包）。只删台账按 bundleID 精确对应的，
// 无台账文件不猜删。正在下载、
// 刚交接安装（LC 可能还在读包）的跳过；删文件同步删台账条目。
static void LCTPruneOldDownloads(LCTUpdateItem *keep) {
    NSString *prefix = [LCTSafeFileComponent(keep.app.bundleID) stringByAppendingString:@"-"];
    NSString *keepName = LCTDownloadedPath(keep).lastPathComponent;
    NSString *dir = LCTDownloadDir();
    @synchronized (LCTRegistryLock()) {
        NSMutableArray<NSDictionary *> *entries = LCTLoadRegistry();
        NSMutableDictionary<NSString *, NSDictionary *> *byName =
            [NSMutableDictionary dictionary];
        for (NSDictionary *e in entries) byName[e[@"name"]] = e;
        NSMutableSet<NSString *> *prunedNames = [NSMutableSet set];
        for (NSString *name in [NSFileManager.defaultManager
                 contentsOfDirectoryAtPath:dir error:nil]) {
            if (![name hasPrefix:prefix] || [name isEqualToString:keepName])
                continue;
            NSDictionary *entry = byName[name];
            // 只删台账登记过的文件：无台账的不靠文件名猜测删除，
            // 用户自己放进目录的包不是模组的，不能动。
            if (!entry) continue;
            if (![entry[@"bundleID"] isEqualToString:keep.app.bundleID])
                continue; // 前缀撞上的别的 App，绝不删
            NSDate *handoff = [entry[@"handoffTime"] isKindOfClass:NSDate.class]
                ? entry[@"handoffTime"] : nil;
            // pending 包交接后 300 秒内不删：LC 可能还在读包安装，
            // handoffTime 缺失时无法证明已过 300 秒，同样保留。
            if (LCTRegistryPending(entry) &&
                (!handoff || -handoff.timeIntervalSinceNow < 300))
                continue;
            NSString *path = [dir stringByAppendingPathComponent:name];
            if (LCTDownloadIsActive(path)) continue;
            if ([NSFileManager.defaultManager removeItemAtPath:path error:nil]) {
                [prunedNames addObject:name];
                LCTLog(@"pruned old download %@", name);
            }
        }
        if (prunedNames.count) {
            NSMutableArray *kept = [NSMutableArray array];
            for (NSDictionary *e in entries)
                if (![prunedNames containsObject:e[@"name"]]) [kept addObject:e];
            LCTSaveRegistry(kept);
        }
    }
}
// 正在下载的留底路径：清理时跳过，绝不删下载中的文件
static NSMutableSet<NSString *> *lctActiveDownloads = nil;
static NSObject *LCTActiveDownloadsLock(void) {
    static NSObject *lock; static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSObject new]; });
    return lock;
}
static void LCTMarkDownloadActive(NSString *path, BOOL active) {
    if (!path.length) return;
    @synchronized (LCTActiveDownloadsLock()) {
        if (!lctActiveDownloads) lctActiveDownloads = [NSMutableSet set];
        if (active) [lctActiveDownloads addObject:path];
        else [lctActiveDownloads removeObject:path];
    }
}
static BOOL LCTDownloadIsActive(NSString *path) {
    @synchronized (LCTActiveDownloadsLock()) {
        return [lctActiveDownloads containsObject:path];
    }
}

// ---------- 下载台账（1.2.15） ----------
// 1.2.14 只靠文件名反推 bundleID+版本判删：版本以字母开头
// （root-andarium-1.3）、源版本与已装短版本号对不齐、60 秒保护
// 窗口内装完且复查点已过等任一情况，留底就永远删不掉（真机实证）。
// 改为下载完成/交接安装时登记台账（文件名+bundleID+目标版本+旧版本
// +交接时间），清理按台账精确对应删除，不再猜文件名；旧留底无台账
// 时退回文件名解析，并用更新历史（交接记录）兜底识别。
static NSString *LCTRegistryPath(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:
        @"Documents/LCTweakDownloadRegistry.plist"];
}
static NSObject *LCTRegistryLock(void) {
    static NSObject *lock; static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSObject new]; });
    return lock;
}
static NSMutableArray<NSDictionary *> *LCTLoadRegistry(void) {
    id raw = [NSArray arrayWithContentsOfFile:LCTRegistryPath()];
    NSMutableArray *out = [NSMutableArray array];
    if ([raw isKindOfClass:NSArray.class])
        for (id e in (NSArray *)raw)
            if ([e isKindOfClass:NSDictionary.class] &&
                [e[@"name"] isKindOfClass:NSString.class] &&
                [e[@"bundleID"] isKindOfClass:NSString.class] &&
                [e[@"version"] isKindOfClass:NSString.class] &&
                [e[@"name"] isEqualToString:[e[@"name"] lastPathComponent]] &&
                [[e[@"name"] lowercaseString] hasSuffix:@".ipa"]) {
                // 可选字段逐个验类型，类型不对的剔掉该字段不丢整条
                NSMutableDictionary *clean = [e mutableCopy];
                if (![clean[@"pending"] isKindOfClass:NSNumber.class])
                    [clean removeObjectForKey:@"pending"];
                if (![clean[@"handoffTime"] isKindOfClass:NSDate.class])
                    [clean removeObjectForKey:@"handoffTime"];
                if (![clean[@"time"] isKindOfClass:NSDate.class])
                    [clean removeObjectForKey:@"time"];
                if (![clean[@"oldVersion"] isKindOfClass:NSString.class])
                    [clean removeObjectForKey:@"oldVersion"];
                [out addObject:clean];
            }
    return out;
}
static void LCTSaveRegistry(NSArray<NSDictionary *> *entries) {
    [entries writeToFile:LCTRegistryPath() atomically:YES];
}
// 下载完成（pending=NO）/交接安装（pending=YES）时登记或更新台账
static void LCTRegisterDownload(LCTUpdateItem *item, BOOL pending) {
    if (!item.app.bundleID.length || !item.latestVersion.length) return;
    NSString *name = LCTDownloadedPath(item).lastPathComponent;
    @synchronized (LCTRegistryLock()) {
        NSMutableArray *entries = LCTLoadRegistry();
        NSMutableDictionary *entry = nil;
        for (NSDictionary *e in entries)
            if ([e[@"name"] isEqualToString:name]) { entry = [e mutableCopy]; break; }
        if (!entry) entry = [NSMutableDictionary dictionary];
        entry[@"name"] = name;
        entry[@"bundleID"] = item.app.bundleID;
        entry[@"version"] = item.latestVersion;
        entry[@"oldVersion"] = item.app.version ?: @"";
        if (!entry[@"time"]) entry[@"time"] = NSDate.date;
        if (pending) {
            entry[@"pending"] = @YES;
            entry[@"handoffTime"] = NSDate.date;
        }
        // 先按文件名剔除旧条目再加回，保证一条文件一条台账
        NSMutableArray *kept = [NSMutableArray array];
        for (NSDictionary *e in entries)
            if (![e[@"name"] isEqualToString:name]) [kept addObject:e];
        [kept addObject:entry];
        while (kept.count > 200) [kept removeObjectAtIndex:0];
        LCTSaveRegistry(kept);
        LCTLog(@"registry %@ %@ %@ pending=%d", name, item.app.bundleID,
               item.latestVersion, pending);
    }
}
// 装完自动删：只删台账登记、且已装版本 >= 留底目标版本的文件；
// 留底比已装新 = 待更新未装，保留。无台账文件只报告不删
// （用户自己放进目录的包不是模组的）。防误删：
// - 版本比较走现有规范化（后缀 -zh1/-ios27 等不影响判定），
//   任一版本规范化为空（读不到版本号）不删；
// - pending 包交接后 300 秒内不删；客程序上下文不跑；
//   正在下载的不删；刚下载完 120 秒内的不删，后续复查会补删。
static void LCTCleanupInstalledDownloadsImpl(NSDictionary<NSString *, NSString *> *installedVersions) {
    if (!installedVersions.count) return;
    if (LCTIsGuestContext()) {
        static NSDate *lastGuestLog = nil;
        @synchronized (LCTRegistryLock()) {
            if (!lastGuestLog || -lastGuestLog.timeIntervalSinceNow > 300) {
                lastGuestLog = NSDate.date;
                LCTLog(@"cleanup skipped (guest context)");
            }
        }
        return;
    }
    @try {
        NSString *dir = LCTDownloadDir();
        NSUInteger removed = 0;
        unsigned long long freed = 0;
        NSMutableDictionary<NSString *, NSNumber *> *keptReasons =
            [NSMutableDictionary dictionary];
        void (^noteKept)(NSString *) = ^(NSString *why) {
            keptReasons[why] = @(keptReasons[why].integerValue + 1);
        };
        NSMutableSet<NSString *> *handledNames = [NSMutableSet set];
        // 台账优先：精确对应 bundleID+目标版本，不猜文件名。
        // 判删：已装 >= 目标版本；或已交接安装、已装版本已从旧版本
        // 变掉且不低于旧版本、交接已过 20 秒（源版本与已装短版本号
        // 对不齐时，版本变化本身证明新版已装上）。未装/待更新保留。
        @synchronized (LCTRegistryLock()) {
            NSMutableArray *entries = LCTLoadRegistry();
            NSMutableArray *keptEntries = [NSMutableArray array];
            BOOL registryChanged = NO;
            for (NSDictionary *e in entries) {
                NSString *name = e[@"name"];
                NSString *path = [dir stringByAppendingPathComponent:name];
                if (![NSFileManager.defaultManager fileExistsAtPath:path]) {
                    registryChanged = YES; // 文件已不在，台账条目清掉
                    continue;
                }
                [handledNames addObject:name];
                NSString *installedVer = installedVersions[e[@"bundleID"]];
                BOOL pending = LCTRegistryPending(e);
                NSDate *handoff = [e[@"handoffTime"] isKindOfClass:NSDate.class]
                    ? e[@"handoffTime"] : nil;
                BOOL versionReached = installedVer.length &&
                    LCTNormalizeVersion(installedVer).count &&
                    LCTNormalizeVersion(e[@"version"]).count &&
                    LCTCompareVersion(installedVer, e[@"version"]) != NSOrderedAscending;
                NSString *oldVer = [e[@"oldVersion"] isKindOfClass:NSString.class]
                    ? e[@"oldVersion"] : @"";
                BOOL changedAfterHandoff = pending && installedVer.length &&
                    oldVer.length && ![installedVer isEqualToString:oldVer] &&
                    LCTCompareVersion(installedVer, oldVer) != NSOrderedAscending &&
                    handoff && -handoff.timeIntervalSinceNow > 20;
                NSDate *regTime = [e[@"time"] isKindOfClass:NSDate.class]
                    ? e[@"time"] : nil;
                BOOL justDownloaded = !pending && regTime &&
                    -regTime.timeIntervalSinceNow < 120;
                // pending 包交接后 300 秒内绝不删（LC 可能还在读包），
                // 即使版本已装上也等满 300 秒，后续复查/轮询会补删；
                // handoffTime 缺失无法证明已过 300 秒，同样保留。
                BOOL pendingProtected = pending &&
                    (!handoff || -handoff.timeIntervalSinceNow < 300);
                if ((versionReached || changedAfterHandoff) &&
                    !justDownloaded && !pendingProtected &&
                    !LCTDownloadIsActive(path)) {
                    NSDictionary *attrs = [NSFileManager.defaultManager
                        attributesOfItemAtPath:path error:nil];
                    NSError *err = nil;
                    if ([NSFileManager.defaultManager removeItemAtPath:path error:&err]) {
                        removed++;
                        freed += [attrs[NSFileSize] unsignedLongLongValue];
                        registryChanged = YES;
                        LCTLog(@"cleanup registry IPA %@ (installed %@, target %@, pending %d)",
                               name, installedVer, e[@"version"], pending);
                        continue;
                    }
                    LCTLog(@"cleanup registry IPA failed %@: %@", name, err);
                }
                noteKept(pendingProtected && (versionReached || changedAfterHandoff)
                             ? @"registry-pending-handoff-300s"
                         : justDownloaded && versionReached
                             ? @"registry-just-downloaded-120s"
                         : !installedVer.length ? @"registry-app-not-installed"
                         : pending ? @"registry-pending-not-installed-yet"
                                   : @"registry-downloaded-not-installed");
                [keptEntries addObject:e];
            }
            if (registryChanged) LCTSaveRegistry(keptEntries);
        }
        // 只删台账登记文件：无台账的 IPA 不靠文件名/历史猜测删除
        // （用户自己放进目录的包不是模组的），只计数报告。
        for (NSString *name in [NSFileManager.defaultManager
                 contentsOfDirectoryAtPath:dir error:nil]) {
            if (![name.lowercaseString hasSuffix:@".ipa"]) continue;
            if ([handledNames containsObject:name]) continue;
            noteKept(@"unregistered-not-deleted");
        }
        // 汇总日志：删了必报；没删但有保留的，保留构成变化才报，
        // 轮询每 15 秒调一次也不能刷爆日志。真机看这行就知卡在哪。
        NSMutableArray *keptParts = [NSMutableArray array];
        for (NSString *why in [keptReasons.allKeys
                 sortedArrayUsingSelector:@selector(compare:)])
            [keptParts addObject:[NSString stringWithFormat:@"%@=%@",
                                  why, keptReasons[why]]];
        NSString *summary = [NSString stringWithFormat:
            @"removed %lu, freed %llu bytes, kept [%@]",
            (unsigned long)removed, freed,
            [keptParts componentsJoinedByString:@", "]];
        static NSString *lastCleanupSummary = nil;
        @synchronized (LCTRegistryLock()) {
            if (removed || (keptParts.count &&
                ![summary isEqualToString:lastCleanupSummary])) {
                LCTLog(@"cleanup installed downloads: %@", summary);
                lastCleanupSummary = summary;
            }
        }
    } @catch (NSException *e) {
        LCTLog(@"cleanup installed downloads threw %@: %@", e.name, e.reason);
    }
}
// 清理合并去重：轮询/回前台/安装后复查/检查扫描都会触发，
// 已有一轮在跑就跳过（下一轮触发会补），不并发删同一批文件。
static void LCTCleanupInstalledDownloads(NSDictionary<NSString *, NSString *> *installedVersions) {
    static BOOL running = NO;
    static NSObject *lock; static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSObject new]; });
    @synchronized (lock) {
        if (running) return;
        running = YES;
    }
    @try {
        LCTCleanupInstalledDownloadsImpl(installedVersions);
    } @finally {
        @synchronized (lock) { running = NO; }
    }
}
// 并发下载器：最多 3 个同时下，进度回调主队列
@interface LCTDownloader : NSObject <NSURLSessionDownloadDelegate>
+ (instancetype)shared;
- (void)downloadItem:(LCTUpdateItem *)item
            progress:(void (^ _Nullable)(double p))progress
                done:(void (^)(BOOL ok, NSString *path))done;
@end
@implementation LCTDownloader {
    NSURLSession *_session;
    NSOperationQueue *_queue;                 // 限并发 3
    NSMutableDictionary *_jobs;               // taskIdentifier -> @{item,progress,done,dest}
    NSMutableDictionary *_pending;            // dest -> 等待者[{item,done}]，入队即登记
}
+ (instancetype)shared {
    static LCTDownloader *d; static dispatch_once_t once;
    dispatch_once(&once, ^{ d = [LCTDownloader new]; });
    return d;
}
- (instancetype)init {
    if ((self = [super init])) {
        _jobs = [NSMutableDictionary dictionary];
        _pending = [NSMutableDictionary dictionary];
        _queue = [NSOperationQueue new];
        _queue.maxConcurrentOperationCount = 3;
        NSURLSessionConfiguration *cfg = NSURLSessionConfiguration.defaultSessionConfiguration;
        cfg.HTTPMaximumConnectionsPerHost = 3;
        cfg.timeoutIntervalForResource = 600;
        _session = [NSURLSession sessionWithConfiguration:cfg delegate:self delegateQueue:nil];
    }
    return self;
}
- (void)downloadItem:(LCTUpdateItem *)item
            progress:(void (^)(double))progress
                done:(void (^)(BOOL, NSString *))done {
    NSString *dest = LCTDownloadedPath(item);
    if ([NSFileManager.defaultManager fileExistsAtPath:dest]) {
        if (LCTValidateIPAFile(dest, item.app.bundleID)) {
            LCTRegisterDownload(item, NO); // 旧留底补登记台账
            item.downloaded = YES; item.progress = 1;
            LCTLog(@"already downloaded %@", dest);
            dispatch_async(dispatch_get_main_queue(), ^{ done(YES, dest); });
            return;
        }
        LCTLog(@"removing invalid leftover %@", dest); // 错误页/截断残留，删掉重下
        [NSFileManager.defaultManager removeItemAtPath:dest error:nil];
        item.downloaded = NO;
    }
    NSString *dlURL = LCTValidDownloadURLString(item.downloadURL);
    NSURL *url = dlURL ? [NSURL URLWithString:dlURL] : nil;
    if (!url) {
        LCTLog(@"download rejected (bad url): %@", item.downloadURL);
        dispatch_async(dispatch_get_main_queue(), ^{ done(NO, nil); }); return;
    }
    LCTMarkDownloadActive(dest, YES); // 清理跳过下载中的留底
    // 同一文件已排队/在下载（连点/自动+手动并发）：挂等待回调，不重复下、
    // 不竞态写同一文件。登记必须在入队时就做——旧版等占到并发槽位建了
    // job 才登记，前 3 个占满时第 4 个同文件请求会再排一份重复下载。
    @synchronized (_jobs) {
        NSMutableArray *waiters = _pending[dest];
        if (waiters) {
            [waiters addObject:@{@"item": item, @"done": done,
                @"progress": progress ?: ^(double p){}}];
            item.downloading = YES;
            LCTLog(@"download joined pending %@", dest);
            return;
        }
        _pending[dest] = [NSMutableArray array];
    }
    [_queue addOperationWithBlock:^{
        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        item.downloading = YES; item.progress = 0;
        LCTLog(@"downloading %@ %@ from %@", item.app.name, item.latestVersion, item.downloadURL);
        NSURLSessionDownloadTask *task = [_session downloadTaskWithURL:url];
        @synchronized (_jobs) {
            _jobs[@(task.taskIdentifier)] = [@{@"item": item, @"dest": dest, @"sem": sem,
                @"progress": progress ?: ^(double p){}, @"done": done,
                @"retries": @0} mutableCopy];
        }
        [task resume];
        dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER); // 占住并发槽位
    }];
}
// 取走并清除某 dest 的等待者（下载收尾时调用，之后同文件请求可重新入队）
- (NSArray *)takeWaitersForDest:(NSString *)dest {
    @synchronized (_jobs) {
        NSArray *waiters = [_pending[dest] copy] ?: @[];
        [_pending removeObjectForKey:dest];
        return waiters;
    }
}
- (void)URLSession:(NSURLSession *)session downloadTask:(NSURLSessionDownloadTask *)task
      didWriteData:(int64_t)written totalBytesWritten:(int64_t)total
totalBytesExpectedToWrite:(int64_t)expected {
    NSDictionary *job;
    @synchronized (_jobs) { job = _jobs[@(task.taskIdentifier)]; }
    if (!job || expected <= 0) return;
    double p = (double)total / expected;
    LCTUpdateItem *item = job[@"item"];
    if (p - item.progress < 0.01 && p < 1) return; // 节流，别刷爆 UI
    item.progress = p;
    void (^progress)(double) = job[@"progress"];
    NSArray *waiters;
    @synchronized (_jobs) { waiters = [_pending[job[@"dest"]] copy] ?: @[]; }
    dispatch_async(dispatch_get_main_queue(), ^{
        progress(p);
        for (NSDictionary *w in waiters) {
            void (^wp)(double) = w[@"progress"];
            if (wp) wp(p);
        }
    });
}
- (void)URLSession:(NSURLSession *)session downloadTask:(NSURLSessionDownloadTask *)task
didFinishDownloadingToURL:(NSURL *)tmp {
    NSDictionary *job;
    @synchronized (_jobs) { job = _jobs[@(task.taskIdentifier)]; }
    if (!job) return;
    NSString *dest = job[@"dest"];
    LCTUpdateItem *item = job[@"item"];
    // HTTP 非 2xx 下载到的是错误页，不能当 IPA 留底；
    // cast 前验类型，非 HTTP 响应按失败处理
    NSInteger status = [task.response isKindOfClass:NSHTTPURLResponse.class]
        ? ((NSHTTPURLResponse *)task.response).statusCode : 0;
    NSError *err = nil;
    BOOL ok = NO;
    if (status >= 200 && status < 300) {
        [NSFileManager.defaultManager removeItemAtPath:dest error:nil];
        ok = [NSFileManager.defaultManager moveItemAtPath:tmp.path toPath:dest error:&err] &&
             LCTValidateIPAFile(dest, item.app.bundleID);
        if (!ok) [NSFileManager.defaultManager removeItemAtPath:dest error:nil];
    } else {
        err = [NSError errorWithDomain:@"LCTHTTP" code:status userInfo:nil];
    }
    item.downloading = NO; item.downloaded = ok; item.progress = ok ? 1 : -1;
    LCTMarkDownloadActive(dest, NO);
    if (ok) { LCTRegisterDownload(item, NO); LCTPruneOldDownloads(item); }
    LCTLog(@"download %@ %@ -> %@ (%@)", item.app.name, item.latestVersion,
           ok ? dest : @"FAILED", err ?: @"ok");
    void (^done)(BOOL, NSString *) = job[@"done"];
    NSArray *waiters = [self takeWaitersForDest:dest];
    for (NSDictionary *w in waiters) { // 等待者自己的条目状态也同步
        LCTUpdateItem *wi = w[@"item"];
        wi.downloading = NO; wi.downloaded = ok; wi.progress = ok ? 1 : -1;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        done(ok, ok ? dest : nil);
        for (NSDictionary *w in waiters) {
            void (^wd)(BOOL, NSString *) = w[@"done"];
            wd(ok, ok ? dest : nil);
        }
    });
    dispatch_semaphore_signal(job[@"sem"]);
    @synchronized (_jobs) { [_jobs removeObjectForKey:@(task.taskIdentifier)]; }
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task
didCompleteWithError:(NSError *)err {
    if (!err) return; // 成功已在 didFinish 处理
    NSDictionary *job;
    @synchronized (_jobs) { job = _jobs[@(task.taskIdentifier)]; }
    if (!job) return;
    LCTUpdateItem *item = job[@"item"];
    // 网络类错误自动重试一次（占位信号量不释放，并发槽位保持）
    if ([job[@"retries"] intValue] < 1 &&
        [err.domain isEqualToString:NSURLErrorDomain] &&
        err.code != NSURLErrorCancelled) { // 被取消的不重试
        LCTLog(@"download %@ retry after %@", item.app.name, err);
        NSMutableDictionary *retryJob = [job mutableCopy];
        retryJob[@"retries"] = @1;
        NSString *retryURL = LCTValidDownloadURLString(item.downloadURL);
        if (!retryURL) {
            item.downloading = NO; item.progress = -1;
            LCTMarkDownloadActive(job[@"dest"], NO);
            void (^failDone)(BOOL, NSString *) = job[@"done"];
            NSArray *failWaiters = [self takeWaitersForDest:job[@"dest"]];
            dispatch_async(dispatch_get_main_queue(), ^{
                failDone(NO, nil);
                for (NSDictionary *w in failWaiters) {
                    void (^wd)(BOOL, NSString *) = w[@"done"];
                    wd(NO, nil);
                }
            });
            dispatch_semaphore_signal(job[@"sem"]);
            @synchronized (_jobs) { [_jobs removeObjectForKey:@(task.taskIdentifier)]; }
            return;
        }
        NSURLSessionDownloadTask *retry =
            [_session downloadTaskWithURL:[NSURL URLWithString:retryURL]];
        @synchronized (_jobs) {
            [_jobs removeObjectForKey:@(task.taskIdentifier)];
            _jobs[@(retry.taskIdentifier)] = retryJob;
        }
        // 隔 2 秒再重试：网络刚抖/切网时立刻重试多半再失败一次，
        // 并发槽位靠信号量继续占着，不会被别的下载抢走。
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)),
            dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            [retry resume];
        });
        return;
    }
    item.downloading = NO; item.progress = -1;
    LCTMarkDownloadActive(job[@"dest"], NO);
    LCTLog(@"download %@ FAILED %@", item.app.name, err);
    void (^done)(BOOL, NSString *) = job[@"done"];
    NSArray *waiters = [self takeWaitersForDest:job[@"dest"]];
    for (NSDictionary *w in waiters) {
        LCTUpdateItem *wi = w[@"item"];
        wi.downloading = NO; wi.progress = -1;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        done(NO, nil);
        for (NSDictionary *w in waiters) {
            void (^wd)(BOOL, NSString *) = w[@"done"];
            wd(NO, nil);
        }
    });
    dispatch_semaphore_signal(job[@"sem"]);
    @synchronized (_jobs) { [_jobs removeObjectForKey:@(task.taskIdentifier)]; }
}
@end
static void LCTDownloadItem(LCTUpdateItem *item, void (^done)(BOOL ok, NSString *path)) {
    [[LCTDownloader shared] downloadItem:item progress:nil done:done];
}
// 截前 limit 字符但退到组合字符边界：直接 substringToIndex 可能劈开
// emoji 代理对，半个代理对写 plist/进 JSON 会整段失败。
static NSString *LCTSafePrefix(NSString *text, NSUInteger limit) {
    if (text.length <= limit) return text;
    NSRange r = [text rangeOfComposedCharacterSequencesForRange:
        NSMakeRange(0, limit)];
    return r.length ? [text substringWithRange:r]
                    : [text substringToIndex:limit];
}

// ---------- 更新历史（交接安装时记一条，存 Documents 持久化） ----------
// 每条：name/bundleID/oldVersion/newVersion/date/status。最新在前，上限 200 条。
static NSString *LCTHistoryPath(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:
        @"Documents/LCTweakHistory.plist"];
}
static NSObject *LCTHistoryLock(void) {
    static NSObject *lock; static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSObject new]; });
    return lock;
}
static NSArray<NSDictionary *> *lctHistoryCache = nil;
// 读历史并逐条验类型：文件损坏/字段类型不对就丢掉那条，绝不崩。
// 解析结果进程内缓存（记录/清空时失效）：更新页每次出现都要数条数，
// 旧版每次全量解析最多 200 条带 20K 日志的 plist，纯浪费。
// 调用方只读（记录时 mutableCopy），可直接返回缓存数组。
static NSArray<NSDictionary *> *LCTLoadHistory(void) {
    @synchronized (LCTHistoryLock()) {
        if (lctHistoryCache) return lctHistoryCache;
        id raw = [NSArray arrayWithContentsOfFile:LCTHistoryPath()];
        if (![raw isKindOfClass:NSArray.class]) {
            lctHistoryCache = @[];
            return lctHistoryCache;
        }
        NSMutableArray *out = [NSMutableArray array];
        for (id e in (NSArray *)raw) {
            if (![e isKindOfClass:NSDictionary.class]) continue;
            NSDictionary *d = e;
            if (![d[@"name"] isKindOfClass:NSString.class] ||
                ![d[@"bundleID"] isKindOfClass:NSString.class] ||
                ![d[@"oldVersion"] isKindOfClass:NSString.class] ||
                ![d[@"newVersion"] isKindOfClass:NSString.class] ||
                ![d[@"date"] isKindOfClass:NSDate.class]) continue;
            [out addObject:@{
                @"name": d[@"name"], @"bundleID": d[@"bundleID"],
                @"oldVersion": d[@"oldVersion"], @"newVersion": d[@"newVersion"],
                @"date": d[@"date"],
                @"status": [d[@"status"] isKindOfClass:NSString.class]
                    ? d[@"status"] : @"已交接",
                @"notes": [d[@"notes"] isKindOfClass:NSString.class]
                    ? d[@"notes"] : @"",
                @"origin": [d[@"origin"] isKindOfClass:NSString.class]
                    ? d[@"origin"] : @""}];
        }
        lctHistoryCache = [out sortedArrayUsingComparator:
            ^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
                return [b[@"date"] compare:a[@"date"]]; // 时间倒序
            }];
        return lctHistoryCache;
    }
}
static void LCTRecordHistory(LCTUpdateItem *item) {
    if (!item.app.bundleID.length || !item.latestVersion.length) return;
    @synchronized (LCTHistoryLock()) {
        NSMutableArray *hist = [LCTLoadHistory() mutableCopy];
        // 同一应用同一新版 10 分钟内重复交接（连点/交接失败重试）只记一条。
        // 不能只看最新一条：一键更新全部时 A、B 交替交接，A 的重复交接
        // 隔着 B 就漏过去了。扫最近 20 条足够覆盖一轮批量交接。
        NSUInteger scan = MIN(hist.count, 20);
        for (NSUInteger i = 0; i < scan; i++) {
            NSDictionary *e = hist[i];
            if ([e[@"bundleID"] isEqualToString:item.app.bundleID] &&
                [e[@"newVersion"] isEqualToString:item.latestVersion] &&
                fabs([e[@"date"] timeIntervalSinceNow]) < 600) return; // fabs 防时钟回拨
        }
        [hist insertObject:@{
            @"name": item.app.name ?: item.app.bundleID,
            @"bundleID": item.app.bundleID,
            @"oldVersion": item.app.version ?: @"",
            @"newVersion": item.latestVersion,
            @"date": NSDate.date,
            @"status": @"已交接",
            // 更新日志随历史持久保存，更新完也能从历史点开看详情
            @"notes": LCTSafePrefix(item.notes ?: @"", 20000),
            @"origin": item.origin ?: @""} atIndex:0];
        while (hist.count > 200) [hist removeLastObject];
        BOOL ok = [hist writeToFile:LCTHistoryPath() atomically:YES];
        lctHistoryCache = nil; // 下次读重新解析（顺序/去重以落盘为准）
        LCTLog(@"history record %@ %@ -> %@ (%@)", item.app.name,
               item.app.version, item.latestVersion, ok ? @"saved" : @"WRITE FAILED");
    }
}
static void LCTClearHistory(void) {
    @synchronized (LCTHistoryLock()) {
        [NSFileManager.defaultManager removeItemAtPath:LCTHistoryPath() error:nil];
        lctHistoryCache = nil;
    }
    LCTLog(@"history cleared");
}

// 交接 LC 安装（不能静默装，LC 会弹替换确认）。
// 1.2.17 修「下载完不跳安装」：LC 3.8.18（上游 c557dd3 把应用列表
// 改 UIKit 网格）起，安装替换确认走 LCAppListPrompts.choose()，
// presenter 已有 presentedViewController 时直接 return nil，安装被
// 当成用户取消静默吞掉。模组更新页是 modal 盖在 LC 界面上的，旧版
// openURL livecontainer://install 交接后 LC 的确认弹窗正好被模组页
// 挡住/吞掉。修法两条一起：
// 1. 交接前先关掉模组自己的页面/弹窗，让 LC 确认弹窗能正常呈现；
// 2. 改走 LC 官方 add-on（SourceManager）同款进程内通知
//    InstallAppNotification 交接，并传本地已下载好的 IPA 文件 URL，
//    LC 直接装本地包，不再按远程地址重下一遍。
// 同一应用同一版本 10 秒内只交接一次：详情页连点、自动下载弹窗与
// 手动安装撞车都会重复交接。
static BOOL LCTIsModuleViewController(UIViewController *vc) {
    static NSArray<Class> *classes; static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableArray<Class> *cs = [NSMutableArray array];
        for (NSString *name in @[@"LCTUpdateListVC", @"LCTUpdateDetailVC",
                                 @"LCTInstalledListVC", @"LCTDownloadManagerVC",
                                 @"LCTHistoryVC"]) {
            Class c = NSClassFromString(name);
            if (c) [cs addObject:c];
        }
        classes = cs;
    });
    for (Class c in classes) if ([vc isKindOfClass:c]) return YES;
    if ([vc isKindOfClass:UINavigationController.class]) {
        for (UIViewController *child in
             [(UINavigationController *)vc viewControllers])
            if (LCTIsModuleViewController(child)) return YES;
    }
    return NO;
}
// 关掉模组自己的 modal（更新页/队列弹窗/自动下载弹窗）再回调。
// 只动模组自己的界面：LC 自己的 sheet 不碰。找不到模组界面
// （用户已手动关页）直接回调。
static void LCTDismissModuleUIThen(void (^done)(void)) {
    dispatch_async(dispatch_get_main_queue(), ^{
        // 复用 LCTTopViewController 的窗口挑选，再沿 presenting 链回根部
        UIViewController *root = LCTTopViewController();
        while (root.presentingViewController)
            root = root.presentingViewController;
        // 沿 presented 链找最靠下的一层模组界面，关它连带上面的弹窗一起关。
        // UIAlertController 也算：交接只可能从模组自己的弹窗/页面触发，
        // 链上出现弹窗时它就是模组的（自动下载/队列弹窗）。
        UIViewController *target = nil;
        for (UIViewController *vc = root.presentedViewController; vc;
             vc = vc.presentedViewController) {
            if (LCTIsModuleViewController(vc) ||
                [vc isKindOfClass:UIAlertController.class]) {
                target = vc;
                break;
            }
        }
        if (!target) { done(); return; }
        LCTLog(@"dismiss module UI before install handoff: %@",
               NSStringFromClass(target.class));
        if (target.isBeingDismissed) {
            // 弹窗按钮 handler 里触发时弹窗已在关闭动画中，再调 dismiss
            // completion 可能不回调；等动画走完直接交接。
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                (int64_t)(0.6 * NSEC_PER_SEC)),
                dispatch_get_main_queue(), done);
            return;
        }
        [target.presentingViewController
            dismissViewControllerAnimated:YES completion:done];
    });
}
static void LCTHandOffInstall(LCTUpdateItem *item) {
    if (!item || LCTIsGuestContext()) {
        LCTLog(@"hand off skipped (%@)", item ? @"guest context" : @"no item");
        return;
    }
    static NSMutableSet<NSString *> *inFlight; static dispatch_once_t once;
    dispatch_once(&once, ^{ inFlight = [NSMutableSet set]; });
    NSString *key = [NSString stringWithFormat:@"%@@%@",
                     item.app.bundleID ?: @"", item.latestVersion ?: @""];
    @synchronized (inFlight) {
        if ([inFlight containsObject:key]) {
            LCTLog(@"hand off deduped %@", key);
            return;
        }
        [inFlight addObject:key];
    }
    void (^releaseKey)(NSTimeInterval) = ^(NSTimeInterval delay) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
            (int64_t)(delay * NSEC_PER_SEC)),
            dispatch_get_main_queue(), ^{
            @synchronized (inFlight) { [inFlight removeObject:key]; }
        });
    };
    // 优先交本地已下载好的包，交接前再验一遍（结构+bundleId）；
    // 本地包无效就删掉坏包改走远程地址让 LC 自己下，别把坏包交出去。
    NSString *localPath = LCTDownloadedPath(item);
    NSURL *installURL = nil;
    if ([NSFileManager.defaultManager fileExistsAtPath:localPath]) {
        if (LCTValidateIPAFile(localPath, item.app.bundleID)) {
            installURL = [NSURL fileURLWithPath:localPath];
        } else {
            LCTLog(@"hand off: local IPA invalid, removing and using remote %@",
                   localPath.lastPathComponent);
            [NSFileManager.defaultManager removeItemAtPath:localPath error:nil];
            item.downloaded = NO;
        }
    }
    if (!installURL) {
        NSString *remote = LCTValidDownloadURLString(item.downloadURL);
        if (remote) installURL = [NSURL URLWithString:remote];
    }
    if (!installURL) {
        releaseKey(0);
        LCTShowAlert(@"交接失败", @"下载地址无效，请重新检查更新后再试");
        return;
    }
    LCTDismissModuleUIThen(^{
        // 等 LC 切到应用页、列表界面出现后再发通知（官方 add-on 同款延时），
        // 免得安装请求赶在界面就绪前被 LC 的呈现守卫吞掉。
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
            (int64_t)(0.5 * NSEC_PER_SEC)),
            dispatch_get_main_queue(), ^{
            // 延时期间切到客程序：不发通知，释放去重键，
            // 回宿主后还能重新交接（包已下载留底，不丢）。
            if (LCTIsGuestContext()) {
                LCTLog(@"hand off aborted (guest context before notify) %@", key);
                releaseKey(0);
                return;
            }
            LCTLog(@"hand off install %@", installURL);
            [[NSNotificationCenter defaultCenter]
                postNotificationName:@"InstallAppNotification"
                              object:@{@"url": installURL}];
            releaseKey(10); // LC 安装确认界面还在，短时间内不重复交接
            LCTRegisterDownload(item, YES); // 台账标待安装，装完按台账删
            LCTRecordHistory(item); // 交接成功即记入更新历史（标注已交接）
            LCTSchedulePostInstallRechecks(); // 装完自动刷新角标/列表，不等点开
        });
    });
}
static void LCTDownloadAndInstall(LCTUpdateItem *item, void (^progress)(double),
                                  void (^ _Nullable done)(void)) {
    [[LCTDownloader shared] downloadItem:item progress:progress done:^(BOOL ok, NSString *path) {
        if (done) done(); // 让详情页按钮标题跟上（已下载/失败后恢复）
        if (!ok) { LCTShowAlert(@"下载失败",
            [NSString stringWithFormat:@"%@ %@ 下载失败，检查网络后重试（详情见 Documents/LCTweak.log）",
             item.app.name, item.latestVersion]); return; }
        LCTHandOffInstall(item);
    }];
}
// 呈现带自定义按钮的弹窗：顶层已是弹窗时 present 会静默失败，
// 延后重试（上限约 20 秒），别让「已下载」提示无声丢失。
static void LCTPresentAlertRetry(UIAlertController *a, int retries) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (LCTIsGuestContext()) { LCTLog(@"alert dropped (guest): %@", a.title); return; }
        UIViewController *top = LCTTopViewController();
        if (top && ![top isKindOfClass:UIAlertController.class]) {
            [top presentViewController:a animated:YES completion:nil];
        } else if (retries < 10) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)),
                dispatch_get_main_queue(), ^{ LCTPresentAlertRetry(a, retries + 1); });
        } else {
            LCTLog(@"alert dropped after retries: %@", a.title);
        }
    });
}

// 逐个弹窗交接队列（一键更新全部/自动下载共用）：安装 -> 交接 LC ->
// 等确认界面处理完再弹下一个；跳过 -> 下一个；稍后 -> 停。
// 交接后下一个弹窗首等 8 秒给 LC 确认弹窗呈现，期间顶层有弹窗继续等，
// 最长等约 180 秒；耗尽不静默丢，弹提示剩余包已下载可手动装。
static void LCTPromptInstallQueueRetry(NSMutableArray<LCTUpdateItem *> *queue,
                                       NSUInteger total, int retries);
static void LCTPromptInstallQueueDelayed(NSMutableArray<LCTUpdateItem *> *queue,
                                         NSUInteger total, NSTimeInterval delay) {
    if (!queue.count) return;
    if (delay > 0) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
            (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            LCTPromptInstallQueueRetry(queue, total, 0);
        });
    } else {
        LCTPromptInstallQueueRetry(queue, total, 0);
    }
}
// 队列耗尽提示：顶层弹窗占着时自己重试呈现，别静默丢
static void LCTPresentQueueExhaustedNotice(NSUInteger remaining, int retries) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (LCTIsGuestContext()) {
            LCTLog(@"install queue exhausted notice dropped (guest), %lu downloaded",
                   (unsigned long)remaining);
            return;
        }
        UIViewController *top = LCTTopViewController();
        if (top && ![top isKindOfClass:UIAlertController.class] && top.view.window) {
            UIAlertController *a = [UIAlertController
                alertControllerWithTitle:@"还有更新未交接"
                message:[NSString stringWithFormat:
                    @"等待安装确认超时，还有 %lu 个更新包已下载好，"
                    @"可在 IPA 更新列表里逐个点按手动安装。",
                    (unsigned long)remaining]
                preferredStyle:UIAlertControllerStyleAlert];
            [a addAction:[UIAlertAction actionWithTitle:@"好"
                style:UIAlertActionStyleDefault handler:nil]];
            [top presentViewController:a animated:YES completion:nil];
        } else if (retries < 60) { // 再等约 180 秒
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                (int64_t)(3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                LCTPresentQueueExhaustedNotice(remaining, retries + 1);
            });
        } else {
            LCTLog(@"install queue exhausted notice dropped after retries, "
                   @"%lu downloaded", (unsigned long)remaining);
        }
    });
}
static void LCTPromptInstallQueueRetry(NSMutableArray<LCTUpdateItem *> *queue,
                                       NSUInteger total, int retries) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!queue.count) return;
        // 入口/每次重试都查客程序：客程序里不弹窗，包已下载留底，
        // 回宿主后可在列表手动装。
        if (LCTIsGuestContext()) {
            LCTLog(@"install queue dropped (guest context), %lu downloaded",
                   (unsigned long)queue.count);
            return;
        }
        UIViewController *top = LCTTopViewController();
        if (!top || [top isKindOfClass:UIAlertController.class] ||
            !top.view.window) {
            // LC 安装确认弹窗还占着顶层：继续等，上限约 180 秒（90 次 x 2 秒）
            if (retries < 90) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                    (int64_t)(2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    LCTPromptInstallQueueRetry(queue, total, retries + 1);
                });
            } else {
                LCTLog(@"install queue wait exhausted (%lu left, already downloaded)",
                       (unsigned long)queue.count);
                LCTPresentQueueExhaustedNotice(queue.count, 0);
            }
            return;
        }
        LCTUpdateItem *it = queue[0];
        [queue removeObjectAtIndex:0];
        NSUInteger idx = total - queue.count;
        UIAlertController *a = [UIAlertController
            alertControllerWithTitle:[NSString stringWithFormat:@"安装更新（%lu/%lu）",
                (unsigned long)idx, (unsigned long)total]
            message:[NSString stringWithFormat:@"%@ %@ → %@ 已下载好，交接 LiveContainer 安装确认",
                it.app.name, it.app.version, it.latestVersion]
            preferredStyle:UIAlertControllerStyleAlert];
        [a addAction:[UIAlertAction actionWithTitle:@"安装"
            style:UIAlertActionStyleDefault handler:^(UIAlertAction *_) {
            LCTHandOffInstall(it);
            // 首等 8 秒给 LC 确认弹窗呈现，之后顶层有弹窗继续等（见上）
            LCTPromptInstallQueueDelayed(queue, total, 8);
        }]];
        if (queue.count)
            [a addAction:[UIAlertAction actionWithTitle:@"跳过"
                style:UIAlertActionStyleDefault handler:^(UIAlertAction *_) {
                LCTPromptInstallQueueDelayed(queue, total, 0);
            }]];
        [a addAction:[UIAlertAction actionWithTitle:@"稍后"
            style:UIAlertActionStyleCancel handler:nil]];
        [top presentViewController:a animated:YES completion:nil];
    });
}

// ---------- 模组自更新 ----------
// 线上版本清单：{"version":"x.y.z","url":"https://…/LCTweakTemplate.dylib","notes":"…"}
// 发现新版 -> 下载新 dylib 替换 Tweaks 文件夹里的自己（旧版备份 .bak）
// -> 提示去模块页点签名 + 完全退出重开。签名这步是 iOS 机制，省不掉：
// 替换后的文件没有当前证书的签名，不签 LC 加载时会报 missing code signature。
static NSString * const kModuleJSONURL = @"";
static NSString *lctModuleLatestVersion = nil;
static NSString *lctModuleLatestURL = nil;
static NSString *lctModuleLatestSHA256 = nil; // 清单可选字段，有则必验
static NSString *lctModuleNotes = nil;
static BOOL lctModuleChecking = NO;
static BOOL lctModuleUpdating = NO;
static NSMutableArray *lctModuleCheckWaiters = nil; // 检查在途时排队等结果
static NSDate *lctModuleLastCheck = nil;

static BOOL LCTModuleHasUpdate(void) {
    return lctModuleLatestVersion &&
        LCTCompareVersion(lctModuleLatestVersion, LCT_VERSION) == NSOrderedDescending;
}
// 查线上版本。throttle=YES 时 10 分钟内不重复拉（页面刷新顺带查用）。
// completion 在主队列：hasUpdate / error（nil 表示查成功）
static void LCTCheckModuleUpdate(BOOL throttle,
                                 void (^ _Nullable done)(BOOL hasUpdate, NSError * _Nullable err)) {
    // 状态只在主队列读写、completion 统一主队列回调（调用方都拿它
    // 刷 UI/弹窗）。旧版 completion 在 session 队列写状态、主线程读，
    // 且检查在途时手动检查直接拿旧结果冒充成功报「已是最新」。
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{
            LCTCheckModuleUpdate(throttle, done);
        });
        return;
    }
    if (lctModuleChecking) {
        // 在途就排队等这一轮的真实结果，不返回旧值
        if (done) {
            if (!lctModuleCheckWaiters) lctModuleCheckWaiters = [NSMutableArray array];
            [lctModuleCheckWaiters addObject:done];
        }
        return;
    }
    if (throttle && lctModuleLastCheck &&
        -lctModuleLastCheck.timeIntervalSinceNow < 600) {
        if (done) dispatch_async(dispatch_get_main_queue(), ^{
            done(LCTModuleHasUpdate(), nil);
        });
        return;
    }
    lctModuleChecking = YES;
    LCTFetchJSON(kModuleJSONURL, YES, ^(id json, NSError *err) { // force 拉新，别拿缓存判版本
        dispatch_async(dispatch_get_main_queue(), ^{
            lctModuleChecking = NO;
            lctModuleLastCheck = NSDate.date;
            // err 非空说明是拉取失败退回的旧缓存：模组版本判断不吃旧数据，
            // 免得拿已撤回/过期的清单弹窗，手动检查也会如实报失败。
            BOOL ok = !err && [json isKindOfClass:NSDictionary.class] &&
                [json[@"version"] isKindOfClass:NSString.class] &&
                [json[@"url"] isKindOfClass:NSString.class];
            NSError *finalErr = nil;
            if (ok) {
                lctModuleLatestVersion = json[@"version"];
                lctModuleLatestURL = json[@"url"];
                lctModuleLatestSHA256 =
                    [json[@"sha256"] isKindOfClass:NSString.class]
                        ? json[@"sha256"] : nil;
                lctModuleNotes = [json[@"notes"] isKindOfClass:NSString.class] ? json[@"notes"] : nil;
                LCTLog(@"module self-check: current=%@ latest=%@ update=%d",
                       LCT_VERSION, lctModuleLatestVersion, LCTModuleHasUpdate());
            } else {
                LCTLog(@"module self-check failed: %@", err);
                finalErr = err ?: [NSError errorWithDomain:@"LCT" code:2 userInfo:nil];
            }
            NSArray *waiters = [lctModuleCheckWaiters copy];
            lctModuleCheckWaiters = nil;
            BOOL hasUpdate = LCTModuleHasUpdate();
            if (done) done(hasUpdate, finalErr);
            for (void (^w)(BOOL, NSError *) in waiters) w(hasUpdate, finalErr);
        });
    });
}
// 自身文件路径：dladdr 拿当前 dylib/framework 可执行文件的实际位置，
// 兜底 Documents/Tweaks 下的两种形态
static NSString *LCTSelfPath(void) {
    Dl_info info;
    if (dladdr((const void *)LCTSelfPath, &info) && info.dli_fname) {
        NSString *p = @(info.dli_fname);
        if ([p containsString:@"/Tweaks/"] &&
            [NSFileManager.defaultManager fileExistsAtPath:p]) return p;
        LCTLog(@"module self path via dladdr not in Tweaks: %@", p);
    }
    NSString *tweaks = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/Tweaks"];
    // LC 3.8.18 起模组在 Tweaks/UIAddOns，先查 UIAddOns 下两种形态，
    // 再查 Tweaks 根（旧位置），别替换错一份。
    for (NSString *rel in @[@"UIAddOns/LCTweakTemplate.dylib",
                            @"UIAddOns/LCTweakTemplate.framework/LCTweakTemplate",
                            @"LCTweakTemplate.dylib",
                            @"LCTweakTemplate.framework/LCTweakTemplate"]) {
        NSString *p = [tweaks stringByAppendingPathComponent:rel];
        if ([NSFileManager.defaultManager fileExistsAtPath:p]) return p;
    }
    return nil;
}
// 验下载内容真是 arm64 Mach-O dylib：魔数 + cputype + filetype +
// load commands 不越界（FAT 验有 arm64 切片且切片范围在文件内）。
// 只看魔数时 x86_64/截断文件也能替换掉正在用的模组，下次启动
// 加载失败且自更新入口随之消失，只能手动改回 .bak。
static uint32_t LCTReadLE32(const unsigned char *b, NSUInteger off) {
    uint32_t v; memcpy(&v, b + off, 4); return v; // arm64 小端
}
static uint32_t LCTReadBE32(const unsigned char *b, NSUInteger off) {
    return ((uint32_t)b[off] << 24) | ((uint32_t)b[off+1] << 16) |
           ((uint32_t)b[off+2] << 8) | b[off+3];
}
static BOOL LCTIsValidDylibData(NSData *data) {
    if (data.length < 10 * 1024 || data.length > 50 * 1024 * 1024) return NO;
    const unsigned char *b = data.bytes;
    const uint32_t kCPUArm64 = 0x0100000C;
    if (b[0] == 0xcf && b[1] == 0xfa && b[2] == 0xed && b[3] == 0xfe) {
        // MH_MAGIC_64：cputype@4 filetype@12 ncmds@16 sizeofcmds@20
        if (LCTReadLE32(b, 4) != kCPUArm64) return NO;
        if (LCTReadLE32(b, 12) != 6) return NO; // MH_DYLIB
        uint32_t ncmds = LCTReadLE32(b, 16);
        uint32_t sizeofcmds = LCTReadLE32(b, 20);
        if (!ncmds || ncmds > 200) return NO;
        if (32ULL + sizeofcmds > data.length) return NO; // 截断
        return YES;
    }
    if (b[0] == 0xca && b[1] == 0xfe && b[2] == 0xba && b[3] == 0xbe) {
        // FAT：nfat_arch@4（大端），每 arch 20 字节
        uint32_t nfat = LCTReadBE32(b, 4);
        if (!nfat || nfat > 8) return NO;
        if (8ULL + (uint64_t)nfat * 20 > data.length) return NO;
        for (uint32_t i = 0; i < nfat; i++) {
            NSUInteger off = 8 + i * 20;
            uint32_t cputype = LCTReadBE32(b, off);
            uint32_t sliceOff = LCTReadBE32(b, off + 8);
            uint32_t sliceSize = LCTReadBE32(b, off + 12);
            if ((uint64_t)sliceOff + sliceSize > data.length) return NO;
            if (cputype == kCPUArm64 && sliceSize >= 32 &&
                b[sliceOff] == 0xcf && b[sliceOff+1] == 0xfa &&
                b[sliceOff+2] == 0xed && b[sliceOff+3] == 0xfe)
                return YES;
        }
        return NO; // 没有 arm64 切片
    }
    return NO;
}
// 下载新版并替换自己。completion 主队列：ok / 失败原因
static void LCTPerformModuleUpdate(void (^done)(BOOL ok, NSString * _Nullable why)) {
    NSString *selfPath = LCTSelfPath();
    // 启动时捕获局部副本：下载期间并发检查改写全局清单，
    // 不能拿新清单的 SHA 去验旧清单下载的内容（或反之）。
    NSString *targetVersion = [lctModuleLatestVersion copy];
    NSString *expectedSHA256 = [lctModuleLatestSHA256 copy];
    NSURL *url = [NSURL URLWithString:[lctModuleLatestURL copy] ?: @""];
    if (!selfPath) { done(NO, @"找不到模组自身文件（不在 Tweaks 文件夹里？）"); return; }
    if (!url || ![url.scheme isEqualToString:@"https"]) {
        done(NO, @"更新地址无效"); return;
    }
    // 并发保护：两轮更新共用同一 .bak/.new 路径，后一轮会把新版
    // 拷成 .bak 污染回滚备份。调用方都在主队列，标志主队列读写。
    if (lctModuleUpdating) { done(NO, @"模组更新正在进行中"); return; }
    lctModuleUpdating = YES;
    LCTLog(@"module self-update: %@ -> %@ (%@)", LCT_VERSION, targetVersion, url);
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    req.cachePolicy = NSURLRequestReloadIgnoringLocalAndRemoteCacheData;
    [req setValue:@"no-cache" forHTTPHeaderField:@"Cache-Control"];
    [[LCTSession() dataTaskWithRequest:req
        completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        NSInteger status = [resp isKindOfClass:NSHTTPURLResponse.class]
            ? ((NSHTTPURLResponse *)resp).statusCode : 0;
        NSString *why = nil;
        if (err || status < 200 || status >= 300)
            why = [NSString stringWithFormat:@"下载失败（HTTP %ld）", (long)status];
        else if (!LCTIsValidDylibData(data))
            why = @"下载内容不是有效的 dylib，已取消替换";
        else if (expectedSHA256.length) {
            // 清单带 sha256 就必验：下载被截断/串包时魔数校验挡不住
            unsigned char digest[CC_SHA256_DIGEST_LENGTH];
            CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
            NSMutableString *hex = [NSMutableString string];
            for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++)
                [hex appendFormat:@"%02x", digest[i]];
            if (![hex isEqualToString:expectedSHA256.lowercaseString])
                why = @"下载内容校验不通过，已取消替换";
        }
        if (!why) {
            NSFileManager *fm = NSFileManager.defaultManager;
            NSString *bak = [selfPath stringByAppendingString:@".bak"];
            [fm removeItemAtPath:bak error:nil];
            // .bak 后缀 TweakLoader 不加载（只认 .dylib/.framework），留作回滚
            if (![fm copyItemAtPath:selfPath toPath:bak error:nil])
                LCTLog(@"module self-update: backup failed (continuing)");
            NSString *tmp = [selfPath stringByAppendingString:@".new"];
            [fm removeItemAtPath:tmp error:nil];
            NSError *werr = nil;
            if (![data writeToFile:tmp options:NSDataWritingAtomic error:&werr]) {
                why = [NSString stringWithFormat:@"写入失败：%@", werr.localizedDescription];
            } else {
                // 正在运行的 dylib 已映射进内存，替换磁盘文件不影响当前进程
                NSError *rerr = nil;
                NSURL *result = nil;
                BOOL replaced = [fm replaceItemAtURL:[NSURL fileURLWithPath:selfPath]
                    withItemAtURL:[NSURL fileURLWithPath:tmp]
                    backupItemName:nil options:0 resultingItemURL:&result error:&rerr];
                if (!replaced) {
                    // 兜底：直接覆盖写
                    replaced = [data writeToFile:selfPath options:NSDataWritingAtomic error:&rerr];
                    [fm removeItemAtPath:tmp error:nil];
                }
                if (!replaced)
                    why = [NSString stringWithFormat:@"替换失败：%@", rerr.localizedDescription];
                else
                    LCTLog(@"module self-update done: %@ (%lu bytes), backup %@",
                           selfPath, (unsigned long)data.length, bak);
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            lctModuleUpdating = NO;
            done(why == nil, why);
        });
    }] resume];
}
// 弹窗询问是否更新模组（顶层已有弹窗时稍后重试，上限防死循环）
static BOOL lctModulePromptActive = NO;
static void LCTPromptModuleUpdateRetry(int retries) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (LCTIsGuestContext()) {
            // 重试期间切到客程序：清标志，否则回宿主后自动弹窗被永久挡住；
            // 已提示也不落盘，下一轮自动检查还会再弹
            lctModulePromptActive = NO;
            return;
        }
        if (retries == 0 && lctModulePromptActive) return; // 已在弹/排队，不叠加
        lctModulePromptActive = YES;
        UIViewController *top = LCTTopViewController();
        if (!top || [top isKindOfClass:UIAlertController.class] ||
            !top.view.window) { // 转场中 present 会静默失败，延后重试
            if (retries < 5)
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)),
                    dispatch_get_main_queue(), ^{ LCTPromptModuleUpdateRetry(retries + 1); });
            else lctModulePromptActive = NO;
            return;
        }
        NSString *msg = [NSString stringWithFormat:@"当前 %@ → 新版 %@%@",
            LCT_VERSION, lctModuleLatestVersion,
            lctModuleNotes.length ? [@"\n" stringByAppendingString:lctModuleNotes] : @""];
        UIAlertController *a = [UIAlertController alertControllerWithTitle:@"模组有新版"
            message:msg preferredStyle:UIAlertControllerStyleAlert];
        [a addAction:[UIAlertAction actionWithTitle:@"更新" style:UIAlertActionStyleDefault
            handler:^(UIAlertAction *_) {
            lctModulePromptActive = NO;
            LCTPerformModuleUpdate(^(BOOL ok, NSString *why) {
                if (ok) LCTShowAlert(@"模组已更新",
                    @"新版已替换好。还差两步（iOS 机制省不掉）：\n"
                    @"1. 去 LC 模块页，先点进 UIAddOns 文件夹，"
                    @"再点右上角签名按钮（签名只签当前层，不递归子文件夹）\n"
                    @"2. 完全退出 LC 再打开\n"
                    @"旧版备份为 .bak，出问题可改回。");
                else LCTShowAlert(@"模组更新失败", why ?: @"未知错误");
            });
        }]];
        [a addAction:[UIAlertAction actionWithTitle:@"稍后" style:UIAlertActionStyleCancel
            handler:^(UIAlertAction *_) { lctModulePromptActive = NO; }]];
        // present 成功回调里才记已提示：弹窗没真正呈现出来
        // 这一版就不能落盘，否则永远不再自动提示。
        NSString *promptedVersion = [lctModuleLatestVersion copy];
        [top presentViewController:a animated:YES completion:^{
            if (a.presentingViewController && promptedVersion.length)
                [LCTSettings setString:promptedVersion
                                forKey:@"notifiedModuleVersion"];
            else
                LCTLog(@"module update prompt not presented, will re-prompt");
        }];
    });
}
static void LCTPromptModuleUpdate(void) { LCTPromptModuleUpdateRetry(0); }
// 自动检查顺带查模组新版：同一版本只弹窗一次，之后在更新页「模组更新」行手动处理
static void LCTAutoCheckModuleUpdate(void) {
    LCTCheckModuleUpdate(YES, ^(BOOL hasUpdate, NSError *err) {
        // 清单拉取失败时不拿旧版本弹窗（可能是已撤回的版本）
        if (err) { LCTLog(@"module auto-check failed, no prompt: %@", err); return; }
        if (!hasUpdate) return;
        NSString *notified = [LCTSettings stringForKey:@"notifiedModuleVersion" default:@""];
        if ([notified isEqualToString:lctModuleLatestVersion]) return;
        // 已提示在弹窗真正呈现时才落盘（见 LCTPromptModuleUpdateRetry）
        LCTPromptModuleUpdate();
    });
}

// ---------- 新安装应用检测：提示添加更新源 ----------
// 每次扫描与上次已装清单比对，新增且不在任何源里、无 GitHub 绑定的应用弹窗询问。
// 首次运行只建基线不弹窗；同一 bundleID 只提示一次：弹窗排队前先把
// promptedNewApps 持久化落盘，点关闭/取消/忽略、呈现失败或进程被杀都不再弹
// （旧版只在绑定/加源/忽略时才记已知，稍后只压 24 小时，取消后下次扫描立刻
// 再弹，安装期间多次触发扫描还会排队连弹同一应用）。已提示记录不修剪，防扫描缺失误清后重复弹窗。
// 手动从「已装应用」列表点按添加源不受此限。
static NSMutableSet<NSString *> *LCTStringSetSetting(NSString *key) {
    id v = [LCTSettings objectForKey:key];
    NSMutableSet *out = [NSMutableSet set];
    if ([v isKindOfClass:NSArray.class])
        for (id s in v) if ([s isKindOfClass:NSString.class]) [out addObject:s];
    return out;
}
static void LCTSaveStringSetSetting(NSString *key, NSSet<NSString *> *set) {
    [LCTSettings setObject:set.allObjects forKey:key];
}
static void LCTMarkAppKnown(NSString *bid) {
    NSMutableSet *known = LCTStringSetSetting(@"knownInstalledIDs");
    [known addObject:bid];
    LCTSaveStringSetSetting(@"knownInstalledIDs", known);
}
// 加源/绑定成功后触发强制检查（与管理页 refreshForce:YES 一致）：
// 新源立刻生效刷徽章/列表，不等下次自动检查。standalone 场景没有
// 列表 VC，走检查器 + 通知，打开着的列表页收到通知直接刷新。
static void LCTTriggerForceCheckAfterSourceChange(void) {
    [LCTUpdateChecker checkForce:YES progress:nil
        completion:^(NSArray<LCTUpdateItem *> *items, NSString *summary, BOOL sourceFailed) {
        if (!(sourceFailed && !items.count)) LCTSetUpdateBadge(items.count);
        else LCTLog(@"badge kept (source fetch failed, empty result)");
        dispatch_async(dispatch_get_main_queue(), ^{
            [[NSNotificationCenter defaultCenter]
                postNotificationName:kLCTAppsChangedNotification object:nil
                userInfo:@{@"items": items ?: @[], @"summary": summary ?: @"",
                           @"sourceFailed": @(sourceFailed)}];
        });
    }];
}
// 添加源弹窗（新应用检测和已装列表共用）：绑定 / 源地址 / 忽略 / 稍后
static void LCTPromptAddSourceForApp(LCTInstalledApp *app, void (^ _Nullable done)(void));
static void LCTPromptAddSourceRetry(LCTInstalledApp *app, void (^done)(void), int retries) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (LCTIsGuestContext()) { if (done) done(); return; }
        UIViewController *top = LCTTopViewController();
        if (!top || [top isKindOfClass:UIAlertController.class]) {
            if (retries < 10)
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)),
                    dispatch_get_main_queue(), ^{
                    LCTPromptAddSourceRetry(app, done, retries + 1);
                });
            else if (done) done();
            return;
        }
        UIAlertController *sheet = [UIAlertController
            alertControllerWithTitle:[NSString stringWithFormat:@"检测到新应用 %@", app.name]
            message:[NSString stringWithFormat:@"%@ %@ 不在任何更新源里，是否添加更新源？",
                app.name, app.version]
            preferredStyle:UIAlertControllerStyleActionSheet];
        void (^finish)(void) = ^{ if (done) done(); };
        [sheet addAction:[UIAlertAction actionWithTitle:@"添加 GitHub 绑定"
            style:UIAlertActionStyleDefault handler:^(UIAlertAction *_) {
            UIAlertController *a = [UIAlertController alertControllerWithTitle:@"添加 GitHub 绑定"
                message:[NSString stringWithFormat:@"%@ 的 GitHub 仓库（owner/repo）", app.name]
                preferredStyle:UIAlertControllerStyleAlert];
            [a addTextFieldWithConfigurationHandler:^(UITextField *tf) {
                tf.placeholder = @"owner/repo";
                tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
                tf.autocorrectionType = UITextAutocorrectionTypeNo;
            }];
            [a addAction:[UIAlertAction actionWithTitle:@"添加" style:UIAlertActionStyleDefault
                handler:^(UIAlertAction *_) {
                NSString *repo = [a.textFields[0].text
                    stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
                if (!LCTIsValidGitHubRepo(repo)) {
                    LCTShowAlert(@"绑定无效", @"仓库格式为 owner/repo");
                    finish(); return;
                }
                NSMutableDictionary *b = [LCTGitHubBindings() mutableCopy];
                b[app.bundleID] = repo;
                [LCTSettings setObject:b forKey:@"githubBindings"];
                LCTMarkAppKnown(app.bundleID);
                LCTLog(@"new app %@ bound to github %@", app.bundleID, repo);
                LCTTriggerForceCheckAfterSourceChange();
                LCTShowAlert(@"已添加绑定",
                    [NSString stringWithFormat:@"%@ 将对照 %@ 检查更新", app.name, repo]);
                finish();
            }]];
            [a addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel
                handler:^(UIAlertAction *_) { finish(); }]];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)),
                dispatch_get_main_queue(), ^{
                UIViewController *t = LCTTopViewController();
                if (t && ![t isKindOfClass:UIAlertController.class])
                    [t presentViewController:a animated:YES completion:nil];
                else finish();
            });
        }]];
        [sheet addAction:[UIAlertAction actionWithTitle:@"添加源地址"
            style:UIAlertActionStyleDefault handler:^(UIAlertAction *_) {
            UIAlertController *a = [UIAlertController alertControllerWithTitle:@"添加源"
                message:@"AltStore/SideStore JSON 源地址" preferredStyle:UIAlertControllerStyleAlert];
            [a addTextFieldWithConfigurationHandler:^(UITextField *tf) {
                tf.placeholder = @"https://…/apps.json";
                tf.keyboardType = UIKeyboardTypeURL;
                tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
                tf.autocorrectionType = UITextAutocorrectionTypeNo;
            }];
            [a addAction:[UIAlertAction actionWithTitle:@"添加" style:UIAlertActionStyleDefault
                handler:^(UIAlertAction *_) {
                NSString *url = LCTNormalizeSourceURL(a.textFields[0].text ?: @"");
                if (!url) {
                    LCTShowAlert(@"源地址无效", @"请输入 JSON 源地址");
                    finish(); return;
                }
                NSMutableArray *s = [LCTSources() mutableCopy];
                if (![s containsObject:url]) { [s addObject:url]; LCTSaveSources(s); }
                LCTMarkAppKnown(app.bundleID);
                LCTLog(@"new app %@ source added %@", app.bundleID, url);
                LCTTriggerForceCheckAfterSourceChange();
                LCTShowAlert(@"已添加源", url);
                finish();
            }]];
            [a addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel
                handler:^(UIAlertAction *_) { finish(); }]];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)),
                dispatch_get_main_queue(), ^{
                UIViewController *t = LCTTopViewController();
                if (t && ![t isKindOfClass:UIAlertController.class])
                    [t presentViewController:a animated:YES completion:nil];
                else finish();
            });
        }]];
        [sheet addAction:[UIAlertAction actionWithTitle:@"忽略此应用"
            style:UIAlertActionStyleDestructive handler:^(UIAlertAction *_) {
            NSMutableSet *ignored = LCTStringSetSetting(@"ignoredNewApps");
            [ignored addObject:app.bundleID];
            LCTSaveStringSetSetting(@"ignoredNewApps", ignored);
            LCTMarkAppKnown(app.bundleID);
            LCTLog(@"new app %@ ignored", app.bundleID);
            finish();
        }]];
        [sheet addAction:[UIAlertAction actionWithTitle:@"关闭"
            style:UIAlertActionStyleCancel handler:^(UIAlertAction *_) {
            // 自动检测弹窗在排队前已记 promptedNewApps，关闭后不再弹；
            // 手动从已装列表打开的关闭只是收起，不写记录。
            LCTLog(@"new app %@ prompt closed", app.bundleID);
            finish();
        }]];
        sheet.popoverPresentationController.sourceView = top.view;
        sheet.popoverPresentationController.sourceRect =
            CGRectMake(top.view.bounds.size.width / 2, 80, 1, 1);
        [top presentViewController:sheet animated:YES completion:nil];
    });
}
static void LCTPromptAddSourceForApp(LCTInstalledApp *app, void (^done)(void)) {
    LCTPromptAddSourceRetry(app, done, 0);
}
static void LCTDetectNewApps(NSArray<LCTInstalledApp *> *installed,
                             NSSet<NSString *> *sourceIDs,
                             NSDictionary *bindings, BOOL sourcesOK) {
    if (LCTIsGuestContext() || !installed.count) return;
    NSMutableSet<NSString *> *current = [NSMutableSet set];
    for (LCTInstalledApp *a in installed) [current addObject:a.bundleID];
    if (![LCTSettings boolForKey:@"knownBaselineDone" default:NO]) {
        // 首次运行只建基线不弹窗（升级上来的存量应用不算新装）
        LCTSaveStringSetSetting(@"knownInstalledIDs", current);
        [LCTSettings setBool:YES forKey:@"knownBaselineDone"];
        LCTLog(@"new app baseline built: %lu apps", (unsigned long)current.count);
        return;
    }
    if (!sourcesOK) {
        LCTLog(@"new app detection skipped (source fetch failed)");
        return; // 源没拉全时判不了在不在源里，下次检查再判，基线不更新
    }
    NSMutableSet<NSString *> *known = LCTStringSetSetting(@"knownInstalledIDs");
    NSSet<NSString *> *ignored = LCTStringSetSetting(@"ignoredNewApps");
    NSMutableSet<NSString *> *prompted = LCTStringSetSetting(@"promptedNewApps");
    // 旧版「稍后」过的应用已经弹过，迁入已提示名单，升级后不再补弹一次
    NSDictionary *snoozed = [[LCTSettings objectForKey:@"snoozedNewApps"]
        isKindOfClass:NSDictionary.class]
        ? [LCTSettings objectForKey:@"snoozedNewApps"] : @{};
    for (id bid in snoozed) if ([bid isKindOfClass:NSString.class]) [prompted addObject:bid];
    [prompted unionSet:ignored];
    NSMutableArray<LCTInstalledApp *> *fresh = [NSMutableArray array];
    NSMutableSet<NSString *> *freshIDs = [NSMutableSet set];
    for (LCTInstalledApp *a in installed) {
        if ([freshIDs containsObject:a.bundleID]) continue; // 私有+共享同 ID 去重
        if ([known containsObject:a.bundleID]) continue;
        if ([prompted containsObject:a.bundleID]) { [known addObject:a.bundleID]; continue; }
        if ([sourceIDs containsObject:a.bundleID] || bindings[a.bundleID]) {
            [known addObject:a.bundleID]; continue; // 已有更新渠道，不提示
        }
        [fresh addObject:a];
        [freshIDs addObject:a.bundleID];
    }
    // 已卸载的从已知清单清掉。已提示清单不做交集修剪：共享目录一时
    // 读不到、或应用更新安装中途文件夹短暂消失，一次扫描缺失就会把
    // 它移出已提示名单，下轮回来被当新应用重复弹窗。已提示条目数
    // 有界（提示过的应用数），保留不修剪；重装不再自动提示，
    // 需要时从已装应用列表手动添加源。
    NSMutableSet *kept = [NSMutableSet setWithSet:known];
    [kept intersectSet:current];
    // 弹窗排队前先持久化：已提示 + 已知一起落盘。之后无论用户点关闭/取消、
    // 弹窗呈现失败还是进程被杀，这个 bundleID 都不会再弹第二次；安装期间
    // 目录监听/回前台/自动检查多次触发扫描，第二次起直接被名单挡掉。
    for (LCTInstalledApp *a in fresh) {
        [prompted addObject:a.bundleID];
        [kept addObject:a.bundleID];
    }
    LCTSaveStringSetSetting(@"promptedNewApps", prompted);
    LCTSaveStringSetSetting(@"knownInstalledIDs", kept);
    if (!fresh.count) return;
    LCTLog(@"new apps detected: %@",
           [[fresh valueForKey:@"bundleID"] componentsJoinedByString:@","]);
    // 逐个弹窗：next 必须 __block 强持有自身递归，
    // __weak 时函数返回后 block 被释放，链在第二个就断了。
    __block void (^next)(NSUInteger);
    next = ^(NSUInteger i) {
        if (i >= fresh.count) { next = nil; return; } // 走完释放自引用
        LCTPromptAddSourceForApp(fresh[i], ^{ if (next) next(i + 1); });
    };
    next(0);
}

// ---------- 已装应用列表（核对扫到哪些、缺哪些、是否在源里） ----------
@interface LCTInstalledListVC : UITableViewController
@property NSArray<LCTInstalledApp *> *apps;   // init 时的快照，扫描刷新不影响本页
@property NSSet<NSString *> *sourceIDs;
@property NSDictionary *bindings;             // 同上缓存，免得每行都读一遍设置
@property NSString *scanNote;
@end
@implementation LCTInstalledListVC
- (instancetype)init {
    if ((self = [super initWithStyle:UITableViewStyleInsetGrouped])) {
        _apps = LCTLastInstalledSnapshot();
        _sourceIDs = LCTLastSourceIDsSnapshot();
        _bindings = LCTGitHubBindings();
        _scanNote = LCTLastScanNoteSnapshot();
    }
    return self;
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = [NSString stringWithFormat:@"已装应用（%lu）",
                  (unsigned long)self.apps.count];
}
- (NSString *)tableView:(UITableView *)tv titleForFooterInSection:(NSInteger)s {
    return self.scanNote;
}
- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)s {
    return MAX((NSInteger)self.apps.count, 1);
}
- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    UITableViewCell *cell = [tv dequeueReusableCellWithIdentifier:@"i"] ?:
        [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"i"];
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    if (!self.apps.count || ip.row < 0 || ip.row >= (NSInteger)self.apps.count) {
        cell.textLabel.text = @"未扫描到已装应用";
        cell.detailTextLabel.text = nil;
        cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
        return cell;
    }
    LCTInstalledApp *app = self.apps[ip.row];
    BOOL inSource = app.bundleID && [self.sourceIDs containsObject:app.bundleID];
    BOOL bound = app.bundleID && self.bindings[app.bundleID] != nil;
    cell.textLabel.text = [NSString stringWithFormat:@"%@  %@", app.name, app.version];
    cell.detailTextLabel.text = [NSString stringWithFormat:@"%@ · %@ · %@",
        app.bundleID, app.shared ? @"共享" : @"私有",
        inSource ? @"在源里" : bound ? @"已绑 GitHub" : @"不在源里，长按加入源"];
    cell.detailTextLabel.textColor = (inSource || bound)
        ? UIColor.secondaryLabelColor : UIColor.systemOrangeColor;
    if (!inSource && !bound) {
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
        cell.accessoryType = UITableViewCellAccessoryDetailButton;
    } else {
        cell.accessoryType = UITableViewCellAccessoryNone;
    }
    return cell;
}
- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tv deselectRowAtIndexPath:ip animated:YES];
    if (ip.row >= (NSInteger)self.apps.count) return;
    LCTInstalledApp *app = self.apps[ip.row];
    if ([self.sourceIDs containsObject:app.bundleID] ||
        self.bindings[app.bundleID]) return;
    __weak typeof(self) weak = self;
    LCTPromptAddSourceForApp(app, ^{
        weak.bindings = LCTGitHubBindings(); // 刚加的绑定立刻反映到列表
        [weak.tableView reloadData];
    });
}
- (void)tableView:(UITableView *)tv accessoryButtonTappedForRowWithIndexPath:(NSIndexPath *)ip {
    [self tableView:tv didSelectRowAtIndexPath:ip];
}
// 长按 App 弹出菜单「加入源」，走与点按/新装检测共用的添加源流程；
// 已在源里/已绑 GitHub 的显示禁用项。context menu 不影响点按进添加源。
- (UIContextMenuConfiguration *)tableView:(UITableView *)tv
    contextMenuConfigurationForRowAtIndexPath:(NSIndexPath *)ip
    point:(CGPoint)point {
    if (ip.row < 0 || ip.row >= (NSInteger)self.apps.count) return nil;
    LCTInstalledApp *app = self.apps[ip.row];
    BOOL inSource = app.bundleID && [self.sourceIDs containsObject:app.bundleID];
    BOOL bound = app.bundleID && self.bindings[app.bundleID] != nil;
    __weak typeof(self) weak = self;
    return [UIContextMenuConfiguration
        configurationWithIdentifier:nil previewProvider:nil
        actionProvider:^UIMenu *(NSArray<UIMenuElement *> *_) {
            UIAction *action;
            if (inSource || bound) {
                action = [UIAction
                    actionWithTitle:inSource ? @"已在源里" : @"已绑 GitHub"
                    image:[UIImage systemImageNamed:@"checkmark.circle"]
                    identifier:nil handler:^(__kindof UIAction *_) {}];
                action.attributes = UIMenuElementAttributesDisabled;
            } else {
                action = [UIAction
                    actionWithTitle:@"加入源"
                    image:[UIImage systemImageNamed:@"plus.circle"]
                    identifier:nil handler:^(__kindof UIAction *_) {
                        LCTPromptAddSourceForApp(app, ^{
                            weak.bindings = LCTGitHubBindings();
                            [weak.tableView reloadData];
                        });
                    }];
            }
            return [UIMenu menuWithTitle:app.name ?: @"" children:@[action]];
        }];
}
@end


// ---------- 更新日志翻译（英文 -> 中文） ----------
// 微软 Edge 翻译优先，失败退 Google（重试一次），再退 MyMemory，再失败显示原文。
// 已是中文不翻；长文本分段；结果按原文 hash 缓存到 Documents，避免重复请求。
static BOOL LCTNotesIsChinese(NSString *text) {
    NSUInteger cjk = 0, latin = 0;
    for (NSUInteger i = 0; i < text.length; i++) {
        unichar c = [text characterAtIndex:i];
        if ((c >= 0x4E00 && c <= 0x9FFF) || (c >= 0x3400 && c <= 0x4DBF)) cjk++;
        else if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')) latin++;
    }
    if (!latin) return YES;                 // 没有英文，不用翻
    if (!cjk) return NO;                    // 纯英文，要翻
    return (double)cjk / (double)(cjk + latin) > 0.25; // 中文占大头视为已是中文
}
// 翻译毒化判定：供应商原样返回英文/返回无中文的英文，判失败不写缓存，
// 换下一家。原文含中文的段落不判（中英混排返回原文可能是对的）。
static BOOL LCTTranslationLooksPoisoned(NSString *original, NSString *translated) {
    if (!original.length || !translated.length) return YES;
    NSUInteger oCJK = 0, oLatin = 0, tCJK = 0;
    for (NSUInteger i = 0; i < original.length; i++) {
        unichar c = [original characterAtIndex:i];
        if ((c >= 0x4E00 && c <= 0x9FFF) || (c >= 0x3400 && c <= 0x4DBF)) oCJK++;
        else if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')) oLatin++;
    }
    if (oCJK > 0 || oLatin == 0) return NO; // 含中文/无字母，不误杀
    for (NSUInteger i = 0; i < translated.length; i++) {
        unichar c = [translated characterAtIndex:i];
        if ((c >= 0x4E00 && c <= 0x9FFF) || (c >= 0x3400 && c <= 0x4DBF)) tCJK++;
    }
    NSString *o = [original stringByTrimmingCharactersInSet:
        NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSString *t = [translated stringByTrimmingCharactersInSet:
        NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if ([o caseInsensitiveCompare:t] == NSOrderedSame) return YES;
    // 英文长句译文不含中文：供应商没真翻
    if (oLatin >= 20 && tCJK == 0) return YES;
    return NO;
}
static NSString *LCTTranslationCachePath(NSString *text) {
    // FNV-1a 64 位 hash + 长度，够区分不同日志
    unsigned long long h = 1469598103934665603ULL;
    NSData *d = [text dataUsingEncoding:NSUTF8StringEncoding];
    const unsigned char *bytes = d.bytes;
    for (NSUInteger i = 0; i < d.length; i++) { h ^= bytes[i]; h *= 1099511628211ULL; }
    NSString *dir = [LCTCacheDir() stringByAppendingPathComponent:@"translations"];
    [NSFileManager.defaultManager createDirectoryAtPath:dir
        withIntermediateDirectories:YES attributes:nil error:nil];
    return [dir stringByAppendingPathComponent:
        [NSString stringWithFormat:@"%016llx-%lu.txt", h, (unsigned long)text.length]];
}
// 翻译缓存只增不减会慢慢堆满：每进程清一次，删 30 天前的，
// 总数超 300 再按修改时间删最旧的。后台跑，不挡翻译。
static void LCTPruneTranslationCache(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_BACKGROUND, 0), ^{
            NSString *dir = [LCTCacheDir() stringByAppendingPathComponent:@"translations"];
            NSFileManager *fm = NSFileManager.defaultManager;
            NSMutableArray<NSDictionary *> *files = [NSMutableArray array];
            NSDate *cutoff = [NSDate dateWithTimeIntervalSinceNow:-30 * 86400];
            for (NSString *name in [fm contentsOfDirectoryAtPath:dir error:nil]) {
                NSString *path = [dir stringByAppendingPathComponent:name];
                NSDictionary *attrs = [fm attributesOfItemAtPath:path error:nil];
                NSDate *mtime = attrs[NSFileModificationDate];
                if (!mtime) continue;
                if ([mtime compare:cutoff] == NSOrderedAscending) {
                    [fm removeItemAtPath:path error:nil];
                } else {
                    [files addObject:@{@"path": path, @"date": mtime}];
                }
            }
            if (files.count > 300) {
                [files sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
                    return [a[@"date"] compare:b[@"date"]]; // 旧的在前
                }];
                NSUInteger excess = files.count - 300;
                for (NSUInteger i = 0; i < excess; i++)
                    [fm removeItemAtPath:files[i][@"path"] error:nil];
                LCTLog(@"translation cache pruned %lu old files", (unsigned long)excess);
            }
        });
    });
}
// 查询参数编码：URLQueryAllowedCharacterSet 放行 & = +，日志里带这些字符时
// q 参数会被截断/串参数（+ 还会被服务端解成空格），译文缺斤少两。
// 只放行 RFC 3986 unreserved，其余全编码。
static NSString *LCTQueryEncode(NSString *s) {
    static NSCharacterSet *allowed; static dispatch_once_t once;
    dispatch_once(&once, ^{
        allowed = [NSCharacterSet characterSetWithCharactersInString:
            @"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"];
    });
    return [s stringByAddingPercentEncodingWithAllowedCharacters:allowed] ?: @"";
}
// 按段落/行切分，每段不超过 limit 字符（单行超长再硬切）
static NSArray<NSString *> *LCTSplitForTranslation(NSString *text, NSUInteger limit) {
    NSMutableArray<NSString *> *chunks = [NSMutableArray array];
    NSMutableString *cur = [NSMutableString string];
    for (NSString *line in [text componentsSeparatedByString:@"\n"]) {
        NSString *piece = line;
        while (piece.length > limit) {
            if (cur.length) { [chunks addObject:[cur copy]]; [cur setString:@""]; }
            // 硬切点退到组合字符边界，别把 emoji/组合字劈成半个代理对
            // （半个代理对进 JSON/URL 编码会整段失败）。
            NSRange r = [piece rangeOfComposedCharacterSequencesForRange:
                NSMakeRange(0, limit)];
            if (!r.length) r = NSMakeRange(0, limit);
            [chunks addObject:[piece substringWithRange:r]];
            piece = [piece substringFromIndex:NSMaxRange(r)];
        }
        if (cur.length && cur.length + 1 + piece.length > limit) {
            [chunks addObject:[cur copy]]; [cur setString:@""];
        }
        if (cur.length) [cur appendString:@"\n"];
        [cur appendString:piece];
    }
    if (cur.length || !chunks.count) [chunks addObject:[cur copy]];
    return chunks;
}
// 微软 Edge 翻译（免 key，国内网络可达性好）作主力
static void LCTTranslateChunkMicrosoft(NSString *chunk,
                                       void (^done)(NSString * _Nullable)) {
    NSURL *url = [NSURL URLWithString:
        @"https://edge.microsoft.com/translate/translatetext?from=en&to=zh-Hans"];
    NSData *body = [NSJSONSerialization dataWithJSONObject:@[chunk]
        options:0 error:nil];
    if (!url || !body) { done(nil); return; }
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    req.HTTPMethod = @"POST";
    req.HTTPBody = body;
    req.timeoutInterval = 8;
    [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    [req setValue:@"Mozilla/5.0" forHTTPHeaderField:@"User-Agent"];
    [[LCTSession() dataTaskWithRequest:req
        completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
            NSString *out = nil;
            NSInteger code = [resp isKindOfClass:NSHTTPURLResponse.class]
                ? ((NSHTTPURLResponse *)resp).statusCode : 0;
            if (!err && data && code >= 200 && code < 300) {
                id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
                // 结构: [ { translations: [ { text: 译文 } ] } ]
                if ([json isKindOfClass:NSArray.class] && [json count] &&
                    [json[0] isKindOfClass:NSDictionary.class]) {
                    id trs = json[0][@"translations"];
                    if ([trs isKindOfClass:NSArray.class] && [trs count] &&
                        [trs[0] isKindOfClass:NSDictionary.class] &&
                        [trs[0][@"text"] isKindOfClass:NSString.class] &&
                        [trs[0][@"text"] length])
                        out = trs[0][@"text"];
                }
            }
            done(out);
        }] resume];
}
static void LCTTranslateChunkGoogle(NSString *chunk,
                                    void (^done)(NSString * _Nullable)) {
    NSString *q = LCTQueryEncode(chunk);
    NSString *urlStr = [NSString stringWithFormat:
        @"https://translate.googleapis.com/translate_a/single?client=gtx&sl=auto&tl=zh-CN&dt=t&q=%@", q];
    NSURL *url = [NSURL URLWithString:urlStr];
    if (!url) { done(nil); return; }
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    req.timeoutInterval = 8;
    [req setValue:@"Mozilla/5.0" forHTTPHeaderField:@"User-Agent"];
    [[LCTSession() dataTaskWithRequest:req
        completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
            NSString *out = nil;
            NSInteger code = [resp isKindOfClass:NSHTTPURLResponse.class]
                ? ((NSHTTPURLResponse *)resp).statusCode : 0;
            if (!err && data && code >= 200 && code < 300) {
                id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
                // 结构: [ [ [译文, 原文, ...], ... ], ... ]
                if ([json isKindOfClass:NSArray.class] && [json count] &&
                    [json[0] isKindOfClass:NSArray.class]) {
                    NSMutableString *m = [NSMutableString string];
                    for (id seg in json[0])
                        if ([seg isKindOfClass:NSArray.class] && [seg count] &&
                            [seg[0] isKindOfClass:NSString.class])
                            [m appendString:seg[0]];
                    if (m.length) out = m;
                }
            }
            done(out);
        }] resume];
}
static void LCTTranslateChunkMyMemory(NSString *chunk,
                                      void (^done)(NSString * _Nullable)) {
    // MyMemory 单次上限约 500 字符，切小段后并行翻（串行太慢）
    NSArray<NSString *> *subs = LCTSplitForTranslation(chunk, 450);
    NSMutableArray *outs = [NSMutableArray arrayWithCapacity:subs.count];
    for (NSUInteger i = 0; i < subs.count; i++) [outs addObject:[NSNull null]];
    __block BOOL failed = NO;
    dispatch_group_t group = dispatch_group_create();
    [subs enumerateObjectsUsingBlock:^(NSString *sub, NSUInteger idx, BOOL *stop) {
        if (!sub.length) { outs[idx] = @""; return; }
        NSString *q = LCTQueryEncode(sub);
        NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:
            @"https://api.mymemory.translated.net/get?q=%@&langpair=en|zh-CN", q]];
        if (!url) { failed = YES; return; }
        NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
        req.timeoutInterval = 5;
        dispatch_group_enter(group);
        [[LCTSession() dataTaskWithRequest:req
            completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
                NSString *out = nil;
                NSInteger code = [resp isKindOfClass:NSHTTPURLResponse.class]
                    ? ((NSHTTPURLResponse *)resp).statusCode : 0;
                if (!err && data && code >= 200 && code < 300) {
                    id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
                    if ([json isKindOfClass:NSDictionary.class]) {
                        // 配额耗尽/语言对无效时 HTTP 仍是 200，translatedText
                        // 是 "MYMEMORY WARNING: ..." 警告文本。只验非空会把
                        // 警告当译文写进段缓存+整篇缓存，之后永远命中。
                        id rs = json[@"responseStatus"];
                        NSInteger rsCode =
                            [rs respondsToSelector:@selector(integerValue)]
                                ? [rs integerValue] : 0;
                        id rd = json[@"responseData"];
                        if (rsCode == 200 &&
                            [rd isKindOfClass:NSDictionary.class] &&
                            [rd[@"translatedText"] isKindOfClass:NSString.class] &&
                            [rd[@"translatedText"] length] &&
                            ![[rd[@"translatedText"] uppercaseString]
                                hasPrefix:@"MYMEMORY WARNING"])
                            out = rd[@"translatedText"];
                    }
                }
                @synchronized (outs) {
                    if (out) outs[idx] = out; else failed = YES;
                }
                dispatch_group_leave(group);
            }] resume];
    }];
    dispatch_group_notify(group, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        done(failed ? nil : [outs componentsJoinedByString:@"\n"]);
    });
}
// 翻译整段日志：缓存命中直接回；否则分段并行翻（微软优先，Google/MyMemory 兜底），
// 每段完成即回调 progress（已翻段译文+未翻段原文），不用等全部翻完；
// 单段失败回退该段原文，不拖垮整篇；每段结果单独缓存。
static void LCTTranslateNotes(NSString *text,
                              void (^progress)(NSString *partial),
                              void (^done)(NSString * _Nullable)) {
    LCTPruneTranslationCache();
    NSString *cachePath = LCTTranslationCachePath(text);
    NSString *cached = [NSString stringWithContentsOfFile:cachePath
        encoding:NSUTF8StringEncoding error:nil];
    if (cached.length && !LCTTranslationLooksPoisoned(text, cached)) {
        done(cached); return;
    }
    if (cached.length) { // 历史毒化缓存清掉重翻
        LCTLog(@"translation cache poisoned, discarding");
        [NSFileManager.defaultManager removeItemAtPath:cachePath error:nil];
    }
    // 超长日志只翻前 8000 字，余下附原文，避免几十段请求拖慢
    NSString *body = text, *tail = @"";
    if (text.length > 8000) {
        body = LCTSafePrefix(text, 8000);
        tail = [@"\n\n——以下为原文——\n" stringByAppendingString:
            [text substringFromIndex:body.length]];
    }
    NSArray<NSString *> *chunks = LCTSplitForTranslation(body, 1000);
    NSMutableArray *outs = [NSMutableArray arrayWithCapacity:chunks.count];
    for (NSUInteger i = 0; i < chunks.count; i++) [outs addObject:[NSNull null]];
    __block NSUInteger okCount = 0, needCount = 0;
    dispatch_group_t group = dispatch_group_create();
    void (^emitProgress)(void) = ^{
        if (!progress) return;
        NSMutableArray *parts = [NSMutableArray arrayWithCapacity:chunks.count];
        @synchronized (outs) {
            for (NSUInteger i = 0; i < chunks.count; i++)
                [parts addObject:[outs[i] isKindOfClass:NSString.class]
                    ? outs[i] : chunks[i]];
        }
        progress([[parts componentsJoinedByString:@"\n"]
            stringByAppendingString:tail]);
    };
    [chunks enumerateObjectsUsingBlock:^(NSString *chunk, NSUInteger idx, BOOL *stop) {
        if (!chunk.length) { outs[idx] = @""; return; }
        needCount++;
        NSString *chunkCache = LCTTranslationCachePath(chunk);
        NSString *hit = [NSString stringWithContentsOfFile:chunkCache
            encoding:NSUTF8StringEncoding error:nil];
        if (hit.length && LCTTranslationLooksPoisoned(chunk, hit)) {
            [NSFileManager.defaultManager removeItemAtPath:chunkCache error:nil];
            hit = nil;
        }
        if (hit.length) {
            @synchronized (outs) { outs[idx] = hit; okCount++; }
            return;
        }
        dispatch_group_enter(group);
        void (^finish)(NSString * _Nullable) = ^(NSString *r) {
            @synchronized (outs) {
                if (r.length) {
                    outs[idx] = r; okCount++;
                    [r writeToFile:chunkCache atomically:YES
                        encoding:NSUTF8StringEncoding error:nil];
                } else outs[idx] = chunk; // 单段失败回退原文
            }
            emitProgress();
            dispatch_group_leave(group);
        };
        // 顺序：微软 -> Google（失败重试一次）-> MyMemory。
        // 每家结果先验毒化（原样返回英文/无中文），毒化判该家失败
        // 换下一家，绝不写进段缓存。
        BOOL (^usable)(NSString *) = ^BOOL(NSString *r) {
            if (!r.length) return NO;
            if (LCTTranslationLooksPoisoned(chunk, r)) {
                LCTLog(@"translation poisoned result discarded (chunk %lu chars)",
                       (unsigned long)chunk.length);
                return NO;
            }
            return YES;
        };
        LCTTranslateChunkMicrosoft(chunk, ^(NSString *ms) {
            if (usable(ms)) { finish(ms); return; }
            LCTTranslateChunkGoogle(chunk, ^(NSString *g) {
                if (usable(g)) { finish(g); return; }
                LCTTranslateChunkGoogle(chunk, ^(NSString *g2) {
                    if (usable(g2)) { finish(g2); return; }
                    LCTTranslateChunkMyMemory(chunk, ^(NSString *mm) {
                        finish(usable(mm) ? mm : nil);
                    });
                });
            });
        });
    }];
    dispatch_group_notify(group, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        if (!okCount) { done(nil); return; }
        NSMutableArray *parts = [NSMutableArray array];
        @synchronized (outs) { [parts addObjectsFromArray:outs]; }
        NSString *joined = [[parts componentsJoinedByString:@"\n"]
            stringByAppendingString:tail];
        // 只有全部段都翻成功才写整篇缓存：部分段失败时 joined 里混着
        // 原文，缓存下来之后打开永远命中半成品，失败段再没机会重试
        // （成功段已有各自的段缓存，下次只补翻失败段）。
        if (joined.length && okCount >= needCount)
            [joined writeToFile:cachePath atomically:YES
                encoding:NSUTF8StringEncoding error:nil];
        done(joined.length ? joined : nil);
    });
}

// ---------- 更新详情（更新日志 + 下载安装） ----------
@interface LCTUpdateDetailVC : UIViewController
@property LCTUpdateItem *item;
@property BOOL readonlyHistory; // 从更新历史打开：只看日志，不显示安装按钮
@end
@implementation LCTUpdateDetailVC {
    UITextView *_text;
    UIButton *_installBtn;
    NSTimer *_btnTimer; // 可见期间 1 秒刷新按钮状态，下载完成自动恢复可点
    NSString *_validatedPath;   // 留底校验缓存（路径+大小+mtime 不变不重验）
    unsigned long long _validatedSize;
    NSDate *_validatedMtime;
    BOOL _validatedOK;
    UISegmentedControl *_langSeg; // 原文 / 译文（英文日志才显示）
    NSString *_translated;        // 翻译结果，nil = 还没翻完/失败
    BOOL _translateFailed;
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = self.item.app.name;
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    UILabel *head = [UILabel new];
    head.numberOfLines = 0;
    head.font = [UIFont preferredFontForTextStyle:UIFontTextStyleHeadline];
    head.text = [NSString stringWithFormat:@"%@ %@ → %@\n来源：%@",
        self.item.app.name, self.item.app.version,
        self.item.latestVersion, self.item.origin];
    _text = [UITextView new];
    _text.editable = NO;
    _text.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    _text.text = self.item.notes.length ? self.item.notes : @"暂无更新日志";
    // 英文日志自动翻译成中文，可切换原文/译文；已是中文不翻、不显示切换
    _langSeg = [[UISegmentedControl alloc] initWithItems:@[@"原文", @"译文"]];
    _langSeg.selectedSegmentIndex = 1;
    [_langSeg addTarget:self action:@selector(langChanged)
        forControlEvents:UIControlEventValueChanged];
    BOOL needTranslate = self.item.notes.length &&
        !LCTNotesIsChinese(self.item.notes);
    _langSeg.hidden = !needTranslate;
    if (needTranslate) {
        // 先显示原文，译文好了自动切换——别让用户对着「翻译中…」干等
        _text.text = [@"翻译中，先看原文…\n\n" stringByAppendingString:self.item.notes];
        NSString *notes = self.item.notes;
        __weak typeof(self) weak = self;
        LCTTranslateNotes(notes, ^(NSString *partial) {
            // 分段译文逐段替换，不等全部翻完
            dispatch_async(dispatch_get_main_queue(), ^{
                typeof(self) self2 = weak;
                if (!self2 || self2->_translated.length) return;
                if (self2->_langSeg.selectedSegmentIndex == 1)
                    self2->_text.text = [@"翻译中…\n\n"
                        stringByAppendingString:partial];
            });
        }, ^(NSString *translated) {
            dispatch_async(dispatch_get_main_queue(), ^{
                typeof(self) self2 = weak;
                if (!self2) return;
                if (translated.length) self2->_translated = translated;
                else self2->_translateFailed = YES;
                [self2 langChanged];
            });
        });
    }
    _installBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    _installBtn.hidden = self.readonlyHistory;
    _installBtn.titleLabel.font = [UIFont boldSystemFontOfSize:17];
    [self refreshInstallTitle];
    [_installBtn addTarget:self action:@selector(install)
        forControlEvents:UIControlEventTouchUpInside];
    UIStackView *stack = [[UIStackView alloc]
        initWithArrangedSubviews:@[head, _langSeg, _text, _installBtn]];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 12;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:stack];
    UILayoutGuide *g = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:g.topAnchor constant:16],
        [stack.leadingAnchor constraintEqualToAnchor:g.leadingAnchor constant:16],
        [stack.trailingAnchor constraintEqualToAnchor:g.trailingAnchor constant:-16],
        [stack.bottomAnchor constraintEqualToAnchor:g.bottomAnchor constant:-16],
        [_installBtn.heightAnchor constraintEqualToConstant:50],
    ]];
}
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self refreshInstallTitle];
    [_btnTimer invalidate];
    __weak typeof(self) weak = self;
    _btnTimer = [NSTimer scheduledTimerWithTimeInterval:1.0 repeats:YES
        block:^(NSTimer *t) { [weak refreshInstallTitle]; }];
    _btnTimer.tolerance = 0.2;
}
- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [_btnTimer invalidate];
    _btnTimer = nil;
}
- (void)dealloc { [_btnTimer invalidate]; }
- (void)langChanged {
    if (_langSeg.selectedSegmentIndex == 0) {
        _text.text = self.item.notes;
    } else if (_translated.length) {
        _text.text = _translated;
    } else if (_translateFailed) {
        _text.text = [@"翻译失败，显示原文\n\n"
            stringByAppendingString:self.item.notes ?: @""];
    } else {
        _text.text = [@"翻译中，先看原文…\n\n"
            stringByAppendingString:self.item.notes ?: @""];
    }
}
- (void)refreshInstallTitle {
    // 下载可能从别处（一键/自动）发起，item 状态不一定同步：
    // 以下载器活跃表 + 留底文件实测为准，下载完按钮自动恢复可点，
    // 不用退出详情页重进。
    if (!self.readonlyHistory && self.item.app.bundleID.length) {
        NSString *path = LCTDownloadedPath(self.item);
        if (LCTDownloadIsActive(path)) {
            self.item.downloading = YES;
        } else if (self.item.downloading || !self.item.downloaded) {
            NSDictionary *attrs = [NSFileManager.defaultManager
                attributesOfItemAtPath:path error:nil];
            BOOL present = NO;
            if (attrs) {
                if ([_validatedPath isEqualToString:path] &&
                    _validatedSize == [attrs[NSFileSize] unsignedLongLongValue] &&
                    [_validatedMtime isEqualToDate:attrs[NSFileModificationDate]]) {
                    present = _validatedOK;
                } else {
                    present = LCTValidateIPAFile(path, self.item.app.bundleID);
                    _validatedPath = path;
                    _validatedSize = [attrs[NSFileSize] unsignedLongLongValue];
                    _validatedMtime = attrs[NSFileModificationDate];
                    _validatedOK = present;
                }
            }
            self.item.downloading = NO;
            if (present) { self.item.downloaded = YES; self.item.progress = 1; }
        }
    }
    NSString *t = self.item.downloaded ? @"已下载，点按安装"
        : self.item.downloading
            ? (self.item.progress >= 0
                ? [NSString stringWithFormat:@"下载中 %.0f%%", self.item.progress * 100]
                : @"下载中…")
            : [NSString stringWithFormat:@"下载并安装 %@", self.item.latestVersion];
    [_installBtn setTitle:t forState:UIControlStateNormal];
    _installBtn.enabled = !self.item.downloading; // 下载中防连点重复交接
}
- (void)install {
    __weak typeof(self) weak = self;
    LCTDownloadAndInstall(self.item, ^(double p) { [weak refreshInstallTitle]; },
                          ^{ [weak refreshInstallTitle]; });
    [self refreshInstallTitle];
}
@end

// ---------- 下载管理（已下载 IPA 列表/删除/清理旧版本/总占用） ----------
static NSString *LCTHumanSize(unsigned long long bytes) {
    return [NSByteCountFormatter stringFromByteCount:(long long)bytes
        countStyle:NSByteCountFormatterCountStyleFile];
}
static NSArray<NSDictionary *> *LCTDownloadedFiles(void) {
    NSMutableArray *out = [NSMutableArray array];
    NSString *dir = LCTDownloadDir();
    // 台账有精确 bundleID+版本，优先用；靠最后一个 "-" 切文件名会把
    // 4.0.0-zh1 这类带后缀版本切错，显示名对不上、清理旧版本分组失效。
    NSMutableDictionary<NSString *, NSDictionary *> *registryByName =
        [NSMutableDictionary dictionary];
    for (NSDictionary *e in LCTLoadRegistry()) registryByName[e[@"name"]] = e;
    for (NSString *name in [NSFileManager.defaultManager
             contentsOfDirectoryAtPath:dir error:nil]) {
        if (![name.lowercaseString hasSuffix:@".ipa"]) continue;
        NSString *path = [dir stringByAppendingPathComponent:name];
        NSDictionary *attrs = [NSFileManager.defaultManager
            attributesOfItemAtPath:path error:nil];
        if (!attrs) continue;
        NSDictionary *entry = registryByName[name];
        NSString *bid, *ver;
        if (entry) {
            bid = entry[@"bundleID"];
            ver = entry[@"version"];
        } else {
            NSString *base = [name stringByDeletingPathExtension];
            NSRange dash = [base rangeOfString:@"-" options:NSBackwardsSearch];
            bid = dash.location == NSNotFound ? base
                : [base substringToIndex:dash.location];
            ver = dash.location == NSNotFound ? @""
                : [base substringFromIndex:dash.location + 1];
        }
        [out addObject:@{@"name": name, @"path": path, @"bundleID": bid,
            @"version": ver, @"size": attrs[NSFileSize] ?: @0,
            @"active": @(LCTDownloadIsActive(path)),
            @"date": attrs[NSFileModificationDate] ?: NSDate.distantPast}];
    }
    return [out sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [b[@"date"] compare:a[@"date"]]; // 新的在前
    }];
}
@interface LCTDownloadManagerVC : UITableViewController
@property NSArray<NSDictionary *> *files;
@property NSArray<LCTInstalledApp *> *installed; // reload 时取一次，免得每行复制快照
@end
@implementation LCTDownloadManagerVC
- (instancetype)init {
    return [super initWithStyle:UITableViewStyleInsetGrouped];
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"下载管理";
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
        initWithTitle:@"清理旧版本" style:UIBarButtonItemStylePlain
        target:self action:@selector(cleanOldVersions)];
    [self reload];
}
- (void)reload {
    // 打开下载管理先清已装留底，列表看到的就是清理后的结果
    NSMutableDictionary *verMap = [NSMutableDictionary dictionary];
    for (LCTInstalledApp *a in LCTLastInstalledSnapshot())
        if (a.bundleID.length && a.version.length) verMap[a.bundleID] = a.version;
    if (verMap.count) LCTCleanupInstalledDownloads(verMap);
    self.files = LCTDownloadedFiles();
    self.installed = LCTLastInstalledSnapshot();
    [self.tableView reloadData];
}
- (unsigned long long)totalSize {
    unsigned long long t = 0;
    for (NSDictionary *f in self.files) t += [f[@"size"] unsignedLongLongValue];
    return t;
}
- (NSString *)displayNameFor:(NSDictionary *)f {
    for (LCTInstalledApp *app in self.installed)
        if ([app.bundleID isEqualToString:f[@"bundleID"]])
            return [NSString stringWithFormat:@"%@ %@", app.name, f[@"version"]];
    return [NSString stringWithFormat:@"%@ %@", f[@"bundleID"], f[@"version"]];
}
- (NSString *)tableView:(UITableView *)tv titleForFooterInSection:(NSInteger)s {
    return [NSString stringWithFormat:@"共 %lu 个 IPA，占用 %@\n左滑可删除单个",
        (unsigned long)self.files.count, LCTHumanSize([self totalSize])];
}
- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)s {
    return MAX((NSInteger)self.files.count, 1);
}
- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    UITableViewCell *cell = [tv dequeueReusableCellWithIdentifier:@"d"] ?:
        [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"d"];
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    if (!self.files.count || ip.row >= (NSInteger)self.files.count) {
        cell.textLabel.text = @"暂无已下载 IPA";
        cell.detailTextLabel.text = nil;
        return cell;
    }
    NSDictionary *f = self.files[ip.row];
    static NSDateFormatter *fmt; static dispatch_once_t once;
    dispatch_once(&once, ^{
        fmt = [NSDateFormatter new]; fmt.dateFormat = @"yyyy-MM-dd HH:mm";
    });
    cell.textLabel.text = [self displayNameFor:f];
    cell.detailTextLabel.text = [NSString stringWithFormat:@"%@ · %@",
        LCTHumanSize([f[@"size"] unsignedLongLongValue]),
        [fmt stringFromDate:f[@"date"]]];
    return cell;
}
- (BOOL)tableView:(UITableView *)tv canEditRowAtIndexPath:(NSIndexPath *)ip {
    return ip.row < (NSInteger)self.files.count;
}
- (void)tableView:(UITableView *)tv commitEditingStyle:(UITableViewCellEditingStyle)style
    forRowAtIndexPath:(NSIndexPath *)ip {
    if (style != UITableViewCellEditingStyleDelete ||
        ip.row >= (NSInteger)self.files.count) return;
    NSDictionary *f = self.files[ip.row];
    // 删除时复查活跃表，不用列表加载时的旧标记
    if (LCTDownloadIsActive(f[@"path"])) {
        LCTShowAlert(@"正在下载", @"这个 IPA 还在下载中，下载完再删");
        [self reload];
        return;
    }
    NSError *err = nil;
    if ([NSFileManager.defaultManager removeItemAtPath:f[@"path"] error:&err]) {
        LCTLog(@"download manager deleted %@", f[@"name"]);
        [self reload];
    } else {
        LCTShowAlert(@"删除失败", err.localizedDescription ?: f[@"name"]);
    }
}
// 每个 App 只留最高版本（同版本留最新下载的），其余删掉
- (void)cleanOldVersions {
    NSMutableDictionary<NSString *, NSDictionary *> *keep = [NSMutableDictionary dictionary];
    for (NSDictionary *f in self.files) {
        NSDictionary *old = keep[f[@"bundleID"]];
        if (!old || LCTCompareVersion(f[@"version"], old[@"version"]) == NSOrderedDescending ||
            (LCTCompareVersion(f[@"version"], old[@"version"]) == NSOrderedSame &&
             [f[@"date"] compare:old[@"date"]] == NSOrderedDescending))
            keep[f[@"bundleID"]] = f;
    }
    NSUInteger removed = 0;
    unsigned long long freed = 0;
    for (NSDictionary *f in self.files) {
        if (keep[f[@"bundleID"]] == f) continue;
        if (LCTDownloadIsActive(f[@"path"])) continue; // 清理时复查，下载中的不删
        if ([NSFileManager.defaultManager removeItemAtPath:f[@"path"] error:nil]) {
            removed++; freed += [f[@"size"] unsignedLongLongValue];
        }
    }
    LCTLog(@"download manager cleaned %lu old files, freed %@",
           (unsigned long)removed, LCTHumanSize(freed));
    [self reload];
    LCTShowAlert(@"清理完成", removed
        ? [NSString stringWithFormat:@"删了 %lu 个旧版本，释放 %@",
           (unsigned long)removed, LCTHumanSize(freed)]
        : @"没有旧版本可清理");
}
@end

// ---------- 更新历史（交接安装记录，时间倒序，可清空） ----------
@interface LCTHistoryVC : UITableViewController
@property NSArray<NSDictionary *> *entries;
@end
@implementation LCTHistoryVC
- (instancetype)init {
    return [super initWithStyle:UITableViewStyleInsetGrouped];
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"更新历史";
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
        initWithTitle:@"清空" style:UIBarButtonItemStylePlain
        target:self action:@selector(clearHistory)];
    [self reload];
}
- (void)reload {
    self.entries = LCTLoadHistory();
    self.navigationItem.rightBarButtonItem.enabled = self.entries.count > 0;
    [self.tableView reloadData];
}
- (void)clearHistory {
    if (!self.entries.count) return;
    UIAlertController *a = [UIAlertController
        alertControllerWithTitle:@"清空更新历史？"
        message:[NSString stringWithFormat:@"共 %lu 条记录，清空后无法恢复",
                 (unsigned long)self.entries.count]
        preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weak = self;
    [a addAction:[UIAlertAction actionWithTitle:@"清空"
        style:UIAlertActionStyleDestructive handler:^(UIAlertAction *_) {
            LCTClearHistory();
            [weak reload];
        }]];
    [a addAction:[UIAlertAction actionWithTitle:@"取消"
        style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}
- (NSString *)tableView:(UITableView *)tv titleForFooterInSection:(NSInteger)s {
    return self.entries.count
        ? [NSString stringWithFormat:@"共 %lu 条（交接 LiveContainer 安装时记录）",
           (unsigned long)self.entries.count]
        : @"通过模组下载并交接安装的更新会记在这里";
}
- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)s {
    return MAX((NSInteger)self.entries.count, 1);
}
- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    UITableViewCell *cell = [tv dequeueReusableCellWithIdentifier:@"h"] ?:
        [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"h"];
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    cell.accessoryType = UITableViewCellAccessoryNone;
    if (!self.entries.count || ip.row >= (NSInteger)self.entries.count) {
        cell.textLabel.text = @"暂无更新历史";
        cell.detailTextLabel.text = nil;
        return cell;
    }
    NSDictionary *e = self.entries[ip.row];
    static NSDateFormatter *fmt; static dispatch_once_t once;
    dispatch_once(&once, ^{
        fmt = [NSDateFormatter new]; fmt.dateFormat = @"yyyy-MM-dd HH:mm";
    });
    cell.textLabel.text = [NSString stringWithFormat:@"%@  %@ → %@",
        e[@"name"], e[@"oldVersion"], e[@"newVersion"]];
    cell.detailTextLabel.text = [NSString stringWithFormat:@"%@ · %@ · %@",
        [fmt stringFromDate:e[@"date"]], e[@"status"], e[@"bundleID"]];
    if ([e[@"notes"] length])
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    return cell;
}
- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tv deselectRowAtIndexPath:ip animated:YES];
    if (ip.row >= (NSInteger)self.entries.count) return;
    NSDictionary *e = self.entries[ip.row];
    if (![e[@"notes"] length]) {
        UIAlertController *a = [UIAlertController
            alertControllerWithTitle:@"暂无更新日志"
            message:@"这条是旧版本记录的，当时没保存更新日志；之后的更新都会保存，可点开看详情。"
            preferredStyle:UIAlertControllerStyleAlert];
        [a addAction:[UIAlertAction actionWithTitle:@"好"
            style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:a animated:YES completion:nil];
        return;
    }
    LCTInstalledApp *app = [LCTInstalledApp new];
    app.name = e[@"name"]; app.bundleID = e[@"bundleID"];
    app.version = e[@"oldVersion"];
    LCTUpdateItem *item = [LCTUpdateItem new];
    item.app = app; item.latestVersion = e[@"newVersion"];
    item.notes = e[@"notes"];
    item.origin = [e[@"origin"] length] ? e[@"origin"] : @"更新历史";
    LCTUpdateDetailVC *vc = [LCTUpdateDetailVC new];
    vc.item = item; vc.readonlyHistory = YES;
    [self.navigationController pushViewController:vc animated:YES];
}
@end

// ---------- 更新列表 UI（唯一页面：可更新项/检查/源管理/自动检查设置都在这） ----------

// 更新日志摘要：取首个非空行截断，列表/批量预览用
static NSString *LCTNotesSnippet(NSString *notes, NSUInteger maxLen) {
    if (!notes.length) return @"暂无更新日志";
    for (NSString *line in [notes componentsSeparatedByCharactersInSet:
         NSCharacterSet.newlineCharacterSet]) {
        NSString *t = [line stringByTrimmingCharactersInSet:
            NSCharacterSet.whitespaceCharacterSet];
        t = [t stringByTrimmingCharactersInSet:
            [NSCharacterSet characterSetWithCharactersInString:@"#-*•> "]];
        if (!t.length) continue;
        return t.length > maxLen
            ? [[t substringToIndex:maxLen] stringByAppendingString:@"…"] : t;
    }
    return @"暂无更新日志";
}

@interface LCTUpdateListVC : UITableViewController
@property NSArray<LCTUpdateItem *> *items;
@property NSString *summary;
@property NSString *status;
@property BOOL checking;
@property BOOL updatingAll;
@property NSString *updateAllStatus;
@property BOOL pendingForceRefresh; // 检查中改了源：等当前检查完再强制重查，不丢
@property NSInteger pendingMenuAction; // 侧边菜单选的动作，页面出现后执行一次；-1 无
- (void)performMenuAction:(NSInteger)action;
@end

@implementation LCTUpdateListVC {
    BOOL _appeared;
    NSDate *_lastRefresh;
    NSDate *_lastForceRefresh;
    // 操作区三行的统计缓存：cellForRow 在每次 reloadData（检查进度/
    // 下载进度都会触发）时被调用，旧版每次都扫下载目录+读历史 plist
    // +复制已装快照，纯浪费。统计只在刷新/回页面/下载完成时重算。
    NSUInteger _installedCount;
    NSString *_downloadSummary;
    NSUInteger _historyCount;
}
- (void)refreshMeta {
    _installedCount = LCTLastInstalledSnapshot().count;
    NSArray *files = LCTDownloadedFiles();
    unsigned long long total = 0;
    for (NSDictionary *f in files) total += [f[@"size"] unsignedLongLongValue];
    _downloadSummary = [NSString stringWithFormat:@"%lu 个 IPA · %@",
        (unsigned long)files.count, LCTHumanSize(total)];
    _historyCount = LCTLoadHistory().count;
}
- (instancetype)init {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    if (self) _pendingMenuAction = -1;
    return self;
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"IPA 更新";
    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone
            target:self action:@selector(done)];
    // 从安装交接回来/回前台自动重新扫描刷新，不等下次检查
    [[NSNotificationCenter defaultCenter] addObserver:self
        selector:@selector(refresh)
        name:UIApplicationDidBecomeActiveNotification object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
        selector:@selector(appsChanged:)
        name:kLCTAppsChangedNotification object:nil];
    [self refresh];
}
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self refreshMeta]; // 从下载管理/历史/详情回来，统计立刻跟上
    // 每次回来都刷新：从详情页/安装交接回来时 10 秒节流会把
    // 「刚更新完」这一次刷新吞掉，列表还显示有更新（1.2.11 bug）。
    // 但强制拉源 90 秒内只做一次：非强制检查照样新鲜扫描已装版本
    // （装完的 App 照样从列表消失），只是源 JSON 用缓存；在详情和
    // 列表间来回几次就把 GitHub 未授权 60 次/小时限流打满不值得。
    // 手动检查/改源/版本变化仍走强制拉源。
    if (_appeared)
        [self refreshForce:!_lastForceRefresh ||
            -_lastForceRefresh.timeIntervalSinceNow >= 90];
    _appeared = YES;
}
- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    if (_pendingMenuAction >= 0) { // 侧边菜单直达动作，只执行一次
        NSInteger action = _pendingMenuAction;
        _pendingMenuAction = -1;
        [self performMenuAction:action];
    }
}
- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}
- (void)done { [self dismissViewControllerAnimated:YES completion:nil]; }
// 侧边菜单动作，入口与本页操作区一一对应（0 IPA更新 1 检查更新
// 2 已装应用 3 源/GitHub绑定 4 下载管理 5 更新历史 6 模组更新 7 自动检查设置）
- (void)performMenuAction:(NSInteger)action {
    if (self.navigationController.viewControllers.count > 1)
        [self.navigationController popToRootViewControllerAnimated:NO];
    switch (action) {
        case 1: [self refreshForce:YES]; break;
        case 2:
            [self.navigationController pushViewController:[LCTInstalledListVC new]
                                                 animated:YES];
            break;
        case 3: [self manageSources]; break;
        case 4:
            [self.navigationController pushViewController:[LCTDownloadManagerVC new]
                                                 animated:YES];
            break;
        case 5:
            [self.navigationController pushViewController:[LCTHistoryVC new]
                                                 animated:YES];
            break;
        case 6: [self checkModuleUpdateManual]; break;
        case 7:
            [self.tableView scrollToRowAtIndexPath:
                [NSIndexPath indexPathForRow:0 inSection:2]
                atScrollPosition:UITableViewScrollPositionTop animated:YES];
            break;
        default: break; // 0：停在 IPA 更新列表
    }
}
- (void)appsChanged:(NSNotification *)n {
    // 目录监听扫完的结果直接落到列表，不再等点开/手动检查；
    // 正在检查时不覆盖，但那轮可能是安装前启动的旧扫描，
    // 记待办让它完成后强制重查，不能把新结果直接丢掉。
    if (self.checking) { self.pendingForceRefresh = YES; return; }
    NSArray *items = n.userInfo[@"items"];
    if (![items isKindOfClass:NSArray.class]) return;
    _lastRefresh = NSDate.date;
    self.items = items;
    self.summary = n.userInfo[@"summary"];
    self.status = nil;
    [self refreshMeta];
    if (!([n.userInfo[@"sourceFailed"] boolValue] && !items.count))
        LCTSetUpdateBadge(items.count);
    else LCTLog(@"badge kept (source fetch failed, empty result)");
    [self.tableView reloadData];
    LCTLog(@"update list refreshed from dir watcher: %lu items",
           (unsigned long)items.count);
}
- (void)refresh { [self refreshForce:NO]; }
- (void)refreshForce:(BOOL)force {
    if (self.checking) {
        // 检查中改了源/绑定：当前检查用的是旧源列表，结果不能算数，
        // 记一笔待办，检查完立刻强制重查（旧版直接 return，改源像没生效）。
        if (force) self.pendingForceRefresh = YES;
        return;
    }
    // 回前台通知和 viewWillAppear 会连着触发，10 秒内不重复全量检查；
    // force（手动检查/改源后）不受节流限制。
    if (!force && _lastRefresh && -_lastRefresh.timeIntervalSinceNow < 10) return;
    _lastRefresh = NSDate.date;
    if (force) _lastForceRefresh = NSDate.date;
    // 顺带查模组新版（内部 10 分钟节流），结果刷到「模组更新」行
    __weak typeof(self) weakSelf = self;
    LCTCheckModuleUpdate(YES, ^(BOOL hasUpdate, NSError *err) {
        [weakSelf.tableView reloadData];
    });
    self.checking = YES;
    self.status = @"扫描已装应用…";
    UIActivityIndicatorView *spin = [[UIActivityIndicatorView alloc]
        initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    [spin startAnimating];
    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithCustomView:spin];
    [self.tableView reloadData];
    __weak typeof(self) weak = self;
    // force 必须透传：旧版写死 YES，refreshForce:NO 也绕过缓存全量拉源
    [LCTUpdateChecker checkForce:force progress:^(NSString *status, NSArray<LCTUpdateItem *> *partial) {
        weak.status = status;
        if (partial.count) weak.items = partial;   // 增量刷新，先到的先显示
        [weak.tableView reloadData];
    } completion:^(NSArray<LCTUpdateItem *> *items, NSString *summary, BOOL sourceFailed) {
        weak.checking = NO;
        [weak refreshMeta];
        weak.items = items; weak.summary = summary; weak.status = nil;
        weak.navigationItem.leftBarButtonItem = nil;
        // 源拉取失败且结果为空：保留旧徽章，别把拉不到源误报成没更新
        if (!(sourceFailed && !items.count)) LCTSetUpdateBadge(items.count);
        else LCTLog(@"badge kept (source fetch failed, empty result)");
        [weak.tableView reloadData];
        if (weak.pendingForceRefresh) {
            weak.pendingForceRefresh = NO;
            [weak refreshForce:YES];
        }
    }];
}
// 分区：0 可更新项 / 1 操作 / 2 自动检查设置
- (NSInteger)numberOfSectionsInTableView:(UITableView *)tv { return 3; }
- (NSString *)tableView:(UITableView *)tv titleForHeaderInSection:(NSInteger)s {
    return @[@"可更新", @"", @"自动检查"][s];
}
- (NSString *)tableView:(UITableView *)tv titleForFooterInSection:(NSInteger)s {
    if (s == 0) return self.status ?: self.summary;
    if (s == 1) return [NSString stringWithFormat:@"模组版本 %@", LCT_VERSION];
    return nil;
}
- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)s {
    if (s == 0) return self.items.count ? (NSInteger)self.items.count + 1 : 1; // +1 一键更新全部
    return s == 2 ? 4 : 7;
}
- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    UITableViewCell *cell = [tv dequeueReusableCellWithIdentifier:@"u"] ?:
        [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"u"];
    cell.accessoryView = nil;
    cell.accessoryType = UITableViewCellAccessoryNone;
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    cell.detailTextLabel.text = nil;
    cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
    if (ip.section == 0) {
        if (!self.items.count) {
            if (!self.summary) cell.textLabel.text = @"检查中…";
            else if ([self.summary containsString:@"未扫描到"])
                cell.textLabel.text = @"未扫描到已装应用";
            else if ([self.summary containsString:@"拉取失败"])
                cell.textLabel.text = @"检查失败（见下方说明），点「检查更新」重试";
            else cell.textLabel.text = @"已是最新，没有可更新的 IPA";
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
            return cell;
        }
        if (ip.row == 0) { // 批量更新置顶（1.2.19）
            cell.textLabel.text = [NSString stringWithFormat:@"一键更新全部（%lu 个）",
                (unsigned long)self.items.count];
            cell.detailTextLabel.text = self.updatingAll
                ? self.updateAllStatus : @"并行下载全部，下载完逐个交接安装";
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
            return cell;
        }
        LCTUpdateItem *it = self.items[ip.row - 1];
        cell.textLabel.text = [NSString stringWithFormat:@"%@  %@ → %@", it.app.name, it.app.version, it.latestVersion];
        if (it.downloading)
            cell.detailTextLabel.text = [NSString stringWithFormat:@"下载中 %.0f%% · %@", it.progress * 100, it.origin];
        else if (it.downloaded)
            cell.detailTextLabel.text = [NSString stringWithFormat:@"已下载，点按安装 · %@", it.origin];
        else
            cell.detailTextLabel.text = [NSString stringWithFormat:@"%@ · %@",
                it.origin, LCTNotesSnippet(it.notes, 40)];
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        return cell;
    }
    if (ip.section == 1) {
        cell.textLabel.text = @[@"检查更新", @"已装应用", @"源 / GitHub 绑定管理", @"下载管理", @"更新历史", @"模组更新", @"添加 App 到软件源"][ip.row];
        if (ip.row == 1)
            cell.detailTextLabel.text = [NSString stringWithFormat:@"扫到 %lu 个，点开核对",
                (unsigned long)_installedCount];
        if (ip.row == 3)
            cell.detailTextLabel.text = _downloadSummary ?: @"—";
        if (ip.row == 4)
            cell.detailTextLabel.text = _historyCount
                ? [NSString stringWithFormat:@"%lu 条交接安装记录",
                   (unsigned long)_historyCount]
                : @"暂无记录";
        if (ip.row == 5) {
            if (LCTModuleHasUpdate())
                cell.detailTextLabel.text = [NSString stringWithFormat:@"当前 %@，有新版 %@，点按更新",
                    LCT_VERSION, lctModuleLatestVersion];
            else if (lctModuleLastCheck)
                cell.detailTextLabel.text = [NSString stringWithFormat:@"当前 %@，已是最新", LCT_VERSION];
            else
                cell.detailTextLabel.text = [NSString stringWithFormat:@"当前 %@，点按检查", LCT_VERSION];
            cell.detailTextLabel.textColor = LCTModuleHasUpdate()
                ? UIColor.systemOrangeColor : UIColor.secondaryLabelColor;
        }
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        return cell;
    }
    // 自动检查设置
    if (ip.row == 3) {
        cell.textLabel.text = @"胶囊显示网速";
        cell.detailTextLabel.text = @"悬浮胶囊上显示实时上下行网速";
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        UISwitch *sw = [UISwitch new];
        sw.on = [LCTSettings boolForKey:@"showNetSpeed" default:YES];
        [sw addTarget:self action:@selector(toggleNetSpeed:) forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = sw;
        return cell;
    }
    if (ip.row == 2) {
        cell.textLabel.text = @"发现更新自动下载";
        cell.detailTextLabel.text = @"下载留底后弹窗交接安装（不能静默安装）";
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        UISwitch *sw = [UISwitch new];
        sw.on = [LCTSettings boolForKey:@"autoDownloadUpdates" default:YES];
        [sw addTarget:self action:@selector(toggleAutoDownload:) forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = sw;
        return cell;
    }
    if (ip.row == 0) {
        cell.textLabel.text = @"自动检查 IPA 更新";
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        UISwitch *sw = [UISwitch new];
        sw.on = [LCTSettings boolForKey:@"autoCheckUpdates" default:YES];
        [sw addTarget:self action:@selector(toggleAutoCheck:) forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = sw;
    } else {
        double h = [LCTSettings stringForKey:@"updateIntervalHours" default:@"12"].doubleValue;
        cell.textLabel.text = [NSString stringWithFormat:@"检查间隔：每 %.0f 小时", h];
        cell.detailTextLabel.text = @"点按修改（有更新时弹窗提醒）";
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    }
    return cell;
}
- (void)toggleNetSpeed:(UISwitch *)sw {
    [LCTSettings setBool:sw.on forKey:@"showNetSpeed"];
    LCTLog(@"showNetSpeed = %d", sw.on);
    LCTRefreshCapsuleSpeed(); // 立即生效
}
- (void)toggleAutoDownload:(UISwitch *)sw {
    [LCTSettings setBool:sw.on forKey:@"autoDownloadUpdates"];
    LCTLog(@"autoDownloadUpdates = %d", sw.on);
}
- (void)toggleAutoCheck:(UISwitch *)sw {
    [LCTSettings setBool:sw.on forKey:@"autoCheckUpdates"];
    LCTLog(@"autoCheckUpdates = %d", sw.on);
    LCTRescheduleAutoCheck(); // 立即生效，不用重启 LC
}
- (void)promptInterval {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"检查间隔"
        message:@"自动检查的间隔小时数" preferredStyle:UIAlertControllerStyleAlert];
    [a addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.keyboardType = UIKeyboardTypeNumberPad;
        tf.text = [LCTSettings stringForKey:@"updateIntervalHours" default:@"12"];
    }];
    __weak typeof(self) weak = self;
    [a addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:^(UIAlertAction *_) {
        double h = a.textFields[0].text.doubleValue;
        h = MIN(MAX(h, 1), 168); // 钳在 1 小时 ~ 7 天
        [LCTSettings setString:@(h).stringValue forKey:@"updateIntervalHours"];
        LCTRescheduleAutoCheck();
        [weak.tableView reloadData];
    }]];
    [a addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}
- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tv deselectRowAtIndexPath:ip animated:YES];
    if (ip.section == 0) {
        if (ip.row == 0 && self.items.count) {
            [self confirmUpdateAll]; // 先预览各 App 更新日志再批量
        } else if (ip.row >= 1 && ip.row <= (NSInteger)self.items.count) {
            LCTUpdateDetailVC *vc = [LCTUpdateDetailVC new];
            vc.item = self.items[ip.row - 1];
            [self.navigationController pushViewController:vc animated:YES];
        }
    } else if (ip.section == 1) {
        if (ip.row == 0) [self refreshForce:YES];
        else if (ip.row == 1)
            [self.navigationController pushViewController:[LCTInstalledListVC new] animated:YES];
        else if (ip.row == 2) [self manageSources];
        else if (ip.row == 3)
            [self.navigationController pushViewController:[LCTDownloadManagerVC new] animated:YES];
        else if (ip.row == 4)
            [self.navigationController pushViewController:[LCTHistoryVC new] animated:YES];
        else if (ip.row == 5) [self checkModuleUpdateManual];
        else [self promptAddToSource];
    } else if (ip.row == 1) {
        [self promptInterval];
    }
}

// 批量更新前预览：逐个列版本+日志摘要，确认后才下载（1.2.19）
- (void)confirmUpdateAll {
    if (self.updatingAll || !self.items.count) return;
    NSMutableString *msg = [NSMutableString string];
    for (LCTUpdateItem *it in self.items)
        [msg appendFormat:@"%@ %@ → %@\n%@\n\n", it.app.name,
         it.app.version, it.latestVersion, LCTNotesSnippet(it.notes, 80)];
    if (msg.length > 1800)
        msg = [[[msg substringToIndex:1800]
            stringByAppendingString:@"\n…（其余点开单个查看）"] mutableCopy];
    UIAlertController *a = [UIAlertController
        alertControllerWithTitle:[NSString stringWithFormat:
            @"批量更新 %lu 个 App？", (unsigned long)self.items.count]
        message:msg preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weak = self;
    [a addAction:[UIAlertAction actionWithTitle:@"全部更新"
        style:UIAlertActionStyleDefault
        handler:^(UIAlertAction *_) { [weak updateAll]; }]];
    [a addAction:[UIAlertAction actionWithTitle:@"取消"
        style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}
// 一键更新全部：并行下载（下载器限并发 3），进度汇总，下载完逐个弹窗交接安装
- (void)updateAll {
    if (self.updatingAll || !self.items.count) return;
    self.updatingAll = YES;
    NSArray<LCTUpdateItem *> *items = [self.items copy];
    __block NSUInteger remaining = items.count, finished = 0;
    NSMutableArray<LCTUpdateItem *> *ready = [NSMutableArray array];
    NSMutableArray<NSString *> *failed = [NSMutableArray array];
    __weak typeof(self) weak = self;
    // 下载期间强持有 VC：旧版收尾走 weak，下载中关掉列表页，
    // 下载照常完成但逐个交接安装的弹窗队列静默消失
    __strong typeof(self) strongSelf = self;
    __block NSDate *lastStatusRefresh = nil;
    void (^updateStatus)(void) = ^{
        // 节流：每项每涨 1% 都全表 reloadData 太密，0.3 秒刷一次足够；
        // 收尾分支自己会 reload，不靠这里的最后一次。
        if (lastStatusRefresh &&
            -lastStatusRefresh.timeIntervalSinceNow < 0.3) return;
        lastStatusRefresh = NSDate.date;
        double sum = 0;
        for (LCTUpdateItem *it in items)
            sum += it.downloaded ? 1 : MAX(it.progress, 0);
        weak.updateAllStatus = [NSString stringWithFormat:@"下载中 %lu/%lu · 总进度 %.0f%%",
            (unsigned long)finished, (unsigned long)items.count,
            items.count ? sum / items.count * 100 : 0];
        [weak.tableView reloadData];
    };
    updateStatus();
    LCTLog(@"update all start: %lu items", (unsigned long)items.count);
    for (LCTUpdateItem *it in items) {
        [[LCTDownloader shared] downloadItem:it progress:^(double p) {
            updateStatus();
        } done:^(BOOL ok, NSString *path) {
            finished++;
            if (ok) [ready addObject:it]; else [failed addObject:it.app.name];
            updateStatus();
            if (--remaining > 0) return;
            strongSelf.updatingAll = NO;
            strongSelf.updateAllStatus = nil;
            [strongSelf refreshMeta]; // 下载留底变了，统计跟上
            [strongSelf.tableView reloadData];
            LCTLog(@"update all downloaded: %lu ready, %lu failed",
                   (unsigned long)ready.count, (unsigned long)failed.count);
            if (failed.count)
                LCTShowAlert(@"部分下载失败",
                    [NSString stringWithFormat:@"%@ 下载失败，其余已下载好，逐个交接安装",
                     [failed componentsJoinedByString:@"、"]]);
            // 按列表顺序逐个弹窗交接（不能静默安装）
            NSArray *ordered = [items filteredArrayUsingPredicate:
                [NSPredicate predicateWithBlock:^BOOL(LCTUpdateItem *it, NSDictionary *b) {
                    return [ready containsObject:it];
                }]];
            [strongSelf promptInstallQueue:[ordered mutableCopy] total:ordered.count];
        }];
    }
}
// 逐个弹窗交接（实现见 LCTPromptInstallQueueDelayed，自动下载共用）
- (void)promptInstallQueue:(NSMutableArray<LCTUpdateItem *> *)queue total:(NSUInteger)total {
    LCTPromptInstallQueueDelayed(queue, total, 0);
}
// 手动查模组新版（更新页「模组更新」行）
- (void)checkModuleUpdateManual {
    __weak typeof(self) weak = self;
    LCTCheckModuleUpdate(NO, ^(BOOL hasUpdate, NSError *err) {
        [weak.tableView reloadData];
        if (err) {
            LCTShowAlert(@"模组更新检查失败",
                @"拉不到线上版本清单，检查网络后重试（详情见 Documents/LCTweak.log）");
        } else if (hasUpdate) {
            LCTPromptModuleUpdate();
        } else {
            LCTShowAlert(@"模组已是最新",
                [NSString stringWithFormat:@"当前版本 %@", LCT_VERSION]);
        }
    });
}

// 添加 App 到软件源（1.2.19 骨架）：填 GitHub 仓库或 IPA 直链提交。
// 添加源接口需自行配置 addSourceEndpoint，未配置时存本地待提交队列。

- (void)submitAddSourcePayload:(NSDictionary *)payload {
    NSString *endpoint = [LCTSettings stringForKey:@"addSourceEndpoint" default:@""];
    if (!endpoint.length) {
        NSMutableArray *q = [[LCTSettings objectForKey:@"pendingAddSource"]
            mutableCopy] ?: [NSMutableArray array];
        [q addObject:payload];
        [LCTSettings setObject:q forKey:@"pendingAddSource"];
        LCTLog(@"add-to-source queued (no endpoint): %@", payload[@"value"]);
        LCTShowAlert(@"已存待提交",
            @"服务端添加接口还没上线，这条已存本地队列，接口好了自动补交。");
        return;
    }
    NSMutableURLRequest *req = [NSMutableURLRequest
        requestWithURL:[NSURL URLWithString:endpoint]];
    req.HTTPMethod = @"POST";
    [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    req.HTTPBody = [NSJSONSerialization dataWithJSONObject:payload options:0 error:nil];
    [[[NSURLSession sharedSession] dataTaskWithRequest:req
        completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        dispatch_async(dispatch_get_main_queue(), ^{
            NSInteger code = [(NSHTTPURLResponse *)resp statusCode];
            if (!err && code >= 200 && code < 300)
                LCTShowAlert(@"已提交", @"源生成器同步后两源都会出现，稍后检查更新。");
            else
                LCTShowAlert(@"提交失败", [NSString stringWithFormat:@"HTTP %ld %@",
                    (long)code, err.localizedDescription ?: @""]);
        });
    }] resume];
}
// 按 App 名/bundleId 搜 GitHub 仓库，列候选选（无 token 限流 60/时，失败提示手动填）
- (void)searchGitHubRepo:(NSString *)query name:(NSString *)name {
    NSString *q = [query stringByAddingPercentEncodingWithAllowedCharacters:
        NSCharacterSet.URLQueryAllowedCharacterSet];
    NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:
        @"https://api.github.com/search/repositories?q=%@&per_page=8", q]];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    [req setValue:@"application/vnd.github+json" forHTTPHeaderField:@"Accept"];
    __weak typeof(self) weak = self;
    [[[NSURLSession sharedSession] dataTaskWithRequest:req
        completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        dispatch_async(dispatch_get_main_queue(), ^{
            NSInteger code = [(NSHTTPURLResponse *)resp statusCode];
            NSDictionary *json = data ? [NSJSONSerialization
                JSONObjectWithData:data options:0 error:nil] : nil;
            NSArray *items = [json[@"items"] isKindOfClass:NSArray.class]
                ? json[@"items"] : nil;
            if (err || code != 200 || !items.count) {
                LCTShowAlert(@"搜索失败",
                    code == 403 ? @"GitHub API 限流（无 token 每小时 60 次），稍后再试或手动填 owner/repo"
                    : @"没搜到仓库，手动填 owner/repo 或 IPA 直链");
                return;
            }
            UIAlertController *sheet = [UIAlertController
                alertControllerWithTitle:@"选 GitHub 仓库" message:query
                preferredStyle:UIAlertControllerStyleActionSheet];
            for (NSDictionary *it in items) {
                NSString *full = it[@"full_name"];
                if (![full isKindOfClass:NSString.class]) continue;
                NSString *title = [NSString stringWithFormat:@"%@ ★%@",
                    full, it[@"stargazers_count"] ?: @0];
                [sheet addAction:[UIAlertAction actionWithTitle:title
                    style:UIAlertActionStyleDefault handler:^(UIAlertAction *_) {
                    [weak submitAddSourcePayload:@{@"type": @"github",
                        @"value": full, @"name": name ?: @"",
                        @"from": @"lc-module", @"version": LCT_VERSION}];
                }]];
            }
            [sheet addAction:[UIAlertAction actionWithTitle:@"取消"
                style:UIAlertActionStyleCancel handler:nil]];
            UIViewController *top = LCTTopViewController() ?: weak;
            sheet.popoverPresentationController.sourceView = top.view;
            [top presentViewController:sheet animated:YES completion:nil];
        });
    }] resume];
}
- (void)promptAddToSource {
    UIAlertController *a = [UIAlertController
        alertControllerWithTitle:@"添加 App 到软件源"
        message:@"填 GitHub 仓库（owner/repo）或 IPA 直链，提交后由源生成器同步 LC+SS 两源"
        preferredStyle:UIAlertControllerStyleAlert];
    [a addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = @"owner/repo 或 https://…/xxx.ipa";
        tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
        tf.autocorrectionType = UITextAutocorrectionTypeNo;
    }];
    [a addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = @"App 名称 / bundleId（搜仓库用）";
    }];
    __weak typeof(self) weak = self;
    [a addAction:[UIAlertAction actionWithTitle:@"搜索 GitHub 仓库"
        style:UIAlertActionStyleDefault handler:^(UIAlertAction *_) {
        NSString *name = [a.textFields[1].text
            stringByTrimmingCharactersInSet:
                NSCharacterSet.whitespaceAndNewlineCharacterSet];
        NSString *input = [a.textFields[0].text
            stringByTrimmingCharactersInSet:
                NSCharacterSet.whitespaceAndNewlineCharacterSet];
        NSString *query = name.length ? name : input;
        if (!query.length) {
            LCTShowAlert(@"先填 App 名", @"在名称栏填 App 名或 bundleId 再搜");
            return;
        }
        [weak searchGitHubRepo:query name:name];
    }]];
    [a addAction:[UIAlertAction actionWithTitle:@"提交"
        style:UIAlertActionStyleDefault handler:^(UIAlertAction *_) {
        NSString *input = [a.textFields[0].text
            stringByTrimmingCharactersInSet:
                NSCharacterSet.whitespaceAndNewlineCharacterSet];
        NSString *name = a.textFields[1].text ?: @"";
        if (!input.length) {
            LCTShowAlert(@"没填内容", @"请输入 GitHub 仓库或 IPA 直链，或填名称搜仓库");
            return;
        }
        BOOL isIPA = [input.lowercaseString hasSuffix:@".ipa"] ||
                     [input hasPrefix:@"http"];
        [weak submitAddSourcePayload:@{@"type": isIPA ? @"ipa" : @"github",
            @"value": input, @"name": name,
            @"from": @"lc-module", @"version": LCT_VERSION}];
    }]];
    [a addAction:[UIAlertAction actionWithTitle:@"取消"
        style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}
// 源与 GitHub 绑定管理：添加/替换/删除
- (void)manageSources {
    NSArray<NSString *> *sources = LCTSources();
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"源 / GitHub 绑定"
        message:[NSString stringWithFormat:@"当前源:\n%@\n绑定:\n%@",
            sources.count ? [sources componentsJoinedByString:@"\n"] : @"（无，点「恢复默认源」或添加）",
            LCTGitHubBindings().count ? [LCTGitHubBindings() description] : @"（无）"]
        preferredStyle:UIAlertControllerStyleActionSheet];
    __weak typeof(self) weak = self;
    [sheet addAction:[UIAlertAction actionWithTitle:@"添加源 URL" style:UIAlertActionStyleDefault
        handler:^(UIAlertAction *_) { [weak promptAddSource]; }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"添加 GitHub 绑定" style:UIAlertActionStyleDefault
        handler:^(UIAlertAction *_) { [weak promptAddBinding]; }]];
    for (NSString *src in sources) {
        [sheet addAction:[UIAlertAction
            actionWithTitle:[NSString stringWithFormat:@"替换源 %@", src]
            style:UIAlertActionStyleDefault handler:^(UIAlertAction *_) {
                [weak promptReplaceSource:src];
            }]];
        [sheet addAction:[UIAlertAction
            actionWithTitle:[NSString stringWithFormat:@"删除源 %@", src]
            style:UIAlertActionStyleDestructive handler:^(UIAlertAction *_) {
                NSMutableArray *arr = [LCTSources() mutableCopy];
                [arr removeObject:src];
                LCTSaveSources(arr); // 空数组也存，删光不复活默认源
                [weak refreshForce:YES];
            }]];
    }
    for (NSString *bid in LCTGitHubBindings()) {
        [sheet addAction:[UIAlertAction
            actionWithTitle:[NSString stringWithFormat:@"删除绑定 %@ (%@)", bid, LCTGitHubBindings()[bid]]
            style:UIAlertActionStyleDestructive handler:^(UIAlertAction *_) {
                NSMutableDictionary *b = [LCTGitHubBindings() mutableCopy];
                [b removeObjectForKey:bid];
                [LCTSettings setObject:b forKey:@"githubBindings"];
                [weak refreshForce:YES];
            }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"恢复默认源" style:UIAlertActionStyleDestructive
        handler:^(UIAlertAction *_) {
            // nil = 从未设置，读取时回默认源（直链 + GitHub 备用）
            [LCTSettings setObject:nil forKey:@"updateSources"];
            [LCTSettings setBool:YES forKey:@"sourceMigrationV2Done"];
            LCTLog(@"sources reset to default");
            [weak refreshForce:YES];
        }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = self.view;
    sheet.popoverPresentationController.sourceRect = CGRectMake(self.view.bounds.size.width/2, 80, 1, 1);
    [self presentViewController:sheet animated:YES completion:nil];
}
- (void)promptAddSource {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"添加源"
        message:@"AltStore/SideStore JSON 源地址" preferredStyle:UIAlertControllerStyleAlert];
    [a addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = @"https://…/apps.json";
        tf.keyboardType = UIKeyboardTypeURL;
        tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
        tf.autocorrectionType = UITextAutocorrectionTypeNo;
    }];
    __weak typeof(self) weak = self;
    [a addAction:[UIAlertAction actionWithTitle:@"添加" style:UIAlertActionStyleDefault handler:^(UIAlertAction *_) {
        NSString *url = LCTNormalizeSourceURL(a.textFields[0].text ?: @"");
        if (!url) {
            LCTShowAlert(@"源地址无效", @"请输入 JSON 源地址，如 https://example.com/apps.json"); return;
        }
        NSMutableArray *s = [LCTSources() mutableCopy];
        if ([s containsObject:url]) {
            LCTShowAlert(@"源已存在", url); return;
        }
        [s addObject:url];
        LCTSaveSources(s);
        [weak refreshForce:YES]; // 改源后强制拉新，不受 10 秒节流/缓存影响
    }]];
    [a addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}
- (void)promptReplaceSource:(NSString *)oldSource {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"替换源"
        message:[NSString stringWithFormat:@"把 %@ 换成新地址", oldSource]
        preferredStyle:UIAlertControllerStyleAlert];
    [a addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.text = oldSource;
        tf.placeholder = @"https://…/apps.json";
        tf.keyboardType = UIKeyboardTypeURL;
        tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
        tf.autocorrectionType = UITextAutocorrectionTypeNo;
        tf.clearButtonMode = UITextFieldViewModeWhileEditing;
    }];
    __weak typeof(self) weak = self;
    [a addAction:[UIAlertAction actionWithTitle:@"替换" style:UIAlertActionStyleDefault handler:^(UIAlertAction *_) {
        NSString *url = LCTNormalizeSourceURL(a.textFields[0].text ?: @"");
        if (!url) {
            LCTShowAlert(@"源地址无效", @"请输入 JSON 源地址，如 https://example.com/apps.json"); return;
        }
        NSMutableArray *s = [LCTSources() mutableCopy];
        NSUInteger idx = [s indexOfObject:oldSource];
        if (idx == NSNotFound) [s addObject:url];
        else if ([url isEqualToString:oldSource]) { /* 没改，不动 */ }
        else {
            [s replaceObjectAtIndex:idx withObject:url];
            // 新地址若和列表里已有条目重复，去掉后面的重复项
            for (NSInteger i = (NSInteger)s.count - 1; i > (NSInteger)idx; i--)
                if ([s[i] isEqualToString:url]) [s removeObjectAtIndex:i];
        }
        LCTSaveSources(s);
        [weak refreshForce:YES];
    }]];
    [a addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}
- (void)promptAddBinding {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"添加 GitHub 绑定"
        message:@"Bundle ID 与 owner/repo" preferredStyle:UIAlertControllerStyleAlert];
    [a addTextFieldWithConfigurationHandler:^(UITextField *tf) { tf.placeholder = @"com.example.app"; }];
    [a addTextFieldWithConfigurationHandler:^(UITextField *tf) { tf.placeholder = @"owner/repo"; }];
    __weak typeof(self) weak = self;
    [a addAction:[UIAlertAction actionWithTitle:@"添加" style:UIAlertActionStyleDefault handler:^(UIAlertAction *_) {
        NSString *bid = [a.textFields[0].text
            stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        NSString *repo = [a.textFields[1].text
            stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (!bid.length || !LCTIsValidGitHubRepo(repo)) {
            LCTShowAlert(@"绑定无效", @"Bundle ID 不能为空，仓库格式为 owner/repo"); return;
        }
        NSMutableDictionary *b = [LCTGitHubBindings() mutableCopy];
        b[bid] = repo;
        [LCTSettings setObject:b forKey:@"githubBindings"];
        [weak refreshForce:YES];
    }]];
    [a addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}
@end

// ---------- 新应用实时监听 ----------
// LC 前台时监听私有/共享 Applications 目录变化（dispatch_source VNODE），
// 10 秒轻量轮询目录条目作兜底（共享目录 fd 可能拿不到/失效）。
// 安装过程目录会多次变化：防抖，稳定 3 秒后才触发一次扫描+检测，
// 不等下次自动检查；回前台也立即扫一次。
static NSMutableArray *lctWatchSources = nil;
static NSString *lctAppsSignature = nil;
static dispatch_block_t lctDebounceBlock = nil;
static dispatch_source_t lctPollTimer = nil;
// 上次确认过的「bundleID -> 已装版本」图。1.2.12 真机仍不刷新：
// 自动路径全靠目录签名门控，签名不变（LC 保留 Info.plist 时间戳、
// 版本号等长时大小也不变）或触发时被客程序/非活跃状态吞掉且签名
// 已被消费，之后轮询永远判定没变化；点开列表走的是无条件强制
// 重扫，所以点进去才刷新。改法：轮询直接比版本图本身，版本一变
// 就跑与点开列表同等的 checkForce:YES，不再让签名当唯一门卫。
static NSDictionary<NSString *, NSString *> *lctVersionMap = nil;

static NSArray<NSString *> *LCTAppsRoots(void) {
    // 共享根找到后进程内缓存：3 秒轮询每轮都要根目录，旧版每轮反射调
    // LCSharedUtils.appGroupPath 两次（签名一遍、版本图一遍）。
    // 只缓存"已找到共享根"的结果——启动早期取不到时不缓存，后续轮询
    // 还能补上。轮询已移后台队列，缓存加锁防主/后台竞态。
    static NSArray<NSString *> *cachedRoots = nil;
    static NSObject *lock; static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSObject new]; });
    @synchronized (lock) {
        if (cachedRoots.count > 1) return cachedRoots;
        NSMutableArray *roots = [NSMutableArray arrayWithObject:
            [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/Applications"]];
        NSString *shared = LCTSharedAppsRoot(nil);
        if (shared) {
            [roots addObject:shared];
            cachedRoots = [roots copy];
            return cachedRoots;
        }
        return roots;
    }
}
// plist 解析串行后台队列：3 秒轮询/安装后复查/回前台/防抖扫描的
// LCTAppsState 都在这里跑，主线程只做版本图比对、触发与 UI。
// 旧版每 3 秒在主队列全量解析全部已装应用 Info.plist，卡 UI 又耗电。
static dispatch_queue_t LCTAppsStateQueue(void) {
    static dispatch_queue_t q; static dispatch_once_t once;
    dispatch_once(&once, ^{
        q = dispatch_queue_create("lct.appsstate", DISPATCH_QUEUE_SERIAL);
    });
    return q;
}
// 一遍扫出目录签名 + 已装版本图。旧版签名、版本图各读一遍全部
// Info.plist，3 秒轮询每轮重复解析两遍（几十个应用纯浪费电）。
// 签名必须含每个 .app 的 Info.plist 修改时间+大小+版本号：更新安装是
// 同名目录原地替换，只比文件夹名签名不变；mtime 可能被 LC 保留、
// 等长版本号大小也不变，只靠 mtime+size 会漏掉真更新（1.2.11/1.2.12
// 真机实证）。版本图只读 bundleID+版本，重复 bundleID（私有/共享）
// 留版本高的，与正式扫描一致。wantMap/wantSig 按需，单要签名时
// 不读 LCAppInfo.plist。
static void LCTAppsState(BOOL wantMap, BOOL wantSig,
                         NSDictionary<NSString *, NSString *> **mapOut,
                         NSString **sigOut) {
    NSMutableDictionary *map = wantMap ? [NSMutableDictionary dictionary] : nil;
    NSMutableArray *parts = wantSig ? [NSMutableArray array] : nil;
    // 整段 @try：单个应用 plist 损坏/反射异常不能带崩宿主，
    // 异常时返回已扫到的部分结果（或空），调用方照常回调。
    @try {
    for (NSString *root in LCTAppsRoots()) {
        NSArray *names = [[NSFileManager.defaultManager
            contentsOfDirectoryAtPath:root error:nil] ?: @[]
            sortedArrayUsingSelector:@selector(compare:)];
        NSMutableArray *entries = wantSig ? [NSMutableArray array] : nil;
        for (NSString *name in names) {
            if (![name.pathExtension isEqualToString:@"app"]) {
                if (entries) [entries addObject:name];
                continue;
            }
            NSString *appPath = [root stringByAppendingPathComponent:name];
            NSString *plist = [appPath stringByAppendingPathComponent:@"Info.plist"];
            NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:plist];
            NSString *verStr = LCTInfoVersionString(info);
            if (entries) {
                struct stat st;
                if (stat(plist.fileSystemRepresentation, &st) == 0)
                    [entries addObject:[NSString stringWithFormat:@"%@:%@:%lld.%09ld:%lld",
                        name, verStr ?: @"?", (long long)st.st_mtimespec.tv_sec,
                        (long)st.st_mtimespec.tv_nsec, (long long)st.st_size]];
                else
                    [entries addObject:[NSString stringWithFormat:@"%@:%@:?",
                        name, verStr ?: @"?"]];
            }
            if (!map || !info) continue;
            NSString *bid = nil;
            NSString *lcPath = [appPath stringByAppendingPathComponent:@"LCAppInfo.plist"];
            if ([NSFileManager.defaultManager fileExistsAtPath:lcPath]) {
                id v = [NSDictionary dictionaryWithContentsOfFile:lcPath][@"LCOrignalBundleIdentifier"];
                if ([v isKindOfClass:NSString.class] && [v length]) bid = v;
            }
            if (!bid && [info[@"CFBundleIdentifier"] isKindOfClass:NSString.class])
                bid = info[@"CFBundleIdentifier"];
            if (!bid.length) continue;
            NSString *v2 = verStr ?: @"0";
            NSString *old = map[bid];
            if (!old || LCTCompareVersion(v2, old) == NSOrderedDescending)
                map[bid] = v2;
        }
        if (parts)
            [parts addObject:[NSString stringWithFormat:@"%@:%@",
                root.lastPathComponent, [entries componentsJoinedByString:@","]]];
    }
    } @catch (NSException *e) {
        LCTLog(@"apps state scan threw %@: %@ (returning partial/empty)",
               e.name, e.reason);
    }
    if (mapOut) *mapOut = map ?: @{};
    if (sigOut) *sigOut = parts ? [parts componentsJoinedByString:@"|"] : @"";
}
static NSString *LCTAppsDirSignature(void) {
    NSString *sig = nil;
    LCTAppsState(NO, YES, nil, &sig);
    return sig;
}
static NSDictionary<NSString *, NSString *> *LCTInstalledVersionMap(void) {
    NSDictionary *map = nil;
    LCTAppsState(YES, NO, &map, nil);
    return map;
}
// 返回是否真的触发了检查。被客程序/非活跃挡下时返回 NO，调用方
// 不得消费签名/版本图，否则这次变化永远不会再被重试（旧 bug 一环）。
static BOOL LCTTriggerNewAppScan(NSString *reason) {
    if (LCTIsGuestContext()) {
        LCTLog(@"new app scan blocked guest (%@), will retry", reason);
        return NO;
    }
    if (UIApplication.sharedApplication.applicationState != UIApplicationStateActive) {
        LCTLog(@"new app scan blocked inactive (%@), will retry", reason);
        return NO;
    }
    LCTLog(@"new app scan trigger (%@)", reason);
    // 与点开更新列表同等的强制检查：新鲜扫描 + 绕缓存拉源。
    // 旧版自动路径用 checkForce:NO 且被签名门控，点进去才刷新。
    // force 请求在已有检查在跑时会排队重查一轮，不拿安装前的旧结果。
    [LCTUpdateChecker checkForce:YES progress:nil
        completion:^(NSArray<LCTUpdateItem *> *items, NSString *summary, BOOL sourceFailed) {
        LCTLog(@"new app scan done (%@): badge=%lu %@", reason,
               (unsigned long)items.count, summary);
        if (!(sourceFailed && !items.count)) LCTSetUpdateBadge(items.count);
        else LCTLog(@"badge kept (source fetch failed, empty result)");
        // 打开着的更新列表立刻用这份结果刷新（更新完的 App 当场消失）
        dispatch_async(dispatch_get_main_queue(), ^{
            [[NSNotificationCenter defaultCenter]
                postNotificationName:kLCTAppsChangedNotification object:nil
                userInfo:@{@"items": items ?: @[], @"summary": summary ?: @"",
                           @"sourceFailed": @(sourceFailed)}];
        });
    }];
    return YES;
}
// 交接安装后 5/15/30/60/120 秒各比一次版本图：变了就强制复查刷新
// 角标/列表。轮询本身也覆盖，这里保证安装耗时长时仍有明确复查点，
// 且每次都打日志，真机日志能证明触发链哪一环断了。
static void LCTSchedulePostInstallRechecks(void) {
    for (NSNumber *delay in @[@5, @15, @30, @60, @120, @180, @300]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
            (int64_t)(delay.doubleValue * NSEC_PER_SEC)),
            LCTAppsStateQueue(), ^{
            NSDictionary *map = LCTInstalledVersionMap();
            // 装完自动删：已装版本与留底一致（或更新）即删留底 IPA；
            // 同版本重装时版本图不变，也要在这里清，不能只靠扫描触发。
            LCTCleanupInstalledDownloads(map);
            dispatch_async(dispatch_get_main_queue(), ^{
                if ([map isEqualToDictionary:lctVersionMap ?: @{}]) {
                    LCTLog(@"post-install recheck %@s: version map unchanged", delay);
                    return;
                }
                LCTLog(@"post-install recheck %@s: version map changed", delay);
                if (LCTTriggerNewAppScan(
                        [NSString stringWithFormat:@"post-install %@s", delay]))
                    lctVersionMap = map;
            });
        });
    }
}
static void LCTScheduleDebouncedScan(NSString *reason) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (lctDebounceBlock) dispatch_block_cancel(lctDebounceBlock);
        lctDebounceBlock = dispatch_block_create(0, ^{
            dispatch_async(LCTAppsStateQueue(), ^{
                NSString *sig = LCTAppsDirSignature();
                dispatch_async(dispatch_get_main_queue(), ^{
                    if ([sig isEqualToString:lctAppsSignature]) return; // 只是临时文件变化
                    // 触发被挡下就不消费签名，轮询下轮还会重试
                    if (LCTTriggerNewAppScan(reason)) lctAppsSignature = sig;
                });
            });
        });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), lctDebounceBlock);
    });
}
static void LCTStartNewAppWatcher(void) {
    // constructor 线程不保证是主线程：旧版 NSTimer 在当前 runloop 上
    // 排程，若加载发生在无 runloop 的线程，轮询永远不触发。统一切主队列。
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ LCTStartNewAppWatcher(); });
        return;
    }
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        // 基线一遍扫出签名+版本图（旧版分两次全扫）
        NSDictionary *baseMap = nil;
        NSString *baseSig = nil;
        LCTAppsState(YES, YES, &baseMap, &baseSig);
        lctAppsSignature = baseSig;
        lctVersionMap = baseMap;
        LCTLog(@"version map baseline: %lu apps",
               (unsigned long)lctVersionMap.count);
        // 启动清存量已装留底放后台，不挡启动
        dispatch_async(LCTAppsStateQueue(), ^{
            LCTCleanupInstalledDownloads(baseMap);
        });
        lctWatchSources = [NSMutableArray array];
        for (NSString *root in LCTAppsRoots()) {
            int fd = open(root.fileSystemRepresentation, O_EVTONLY);
            if (fd < 0) {
                LCTLog(@"watch open failed %@: %s", root, strerror(errno));
                continue;
            }
            dispatch_source_t src = dispatch_source_create(
                DISPATCH_SOURCE_TYPE_VNODE, fd,
                DISPATCH_VNODE_WRITE | DISPATCH_VNODE_DELETE |
                DISPATCH_VNODE_RENAME | DISPATCH_VNODE_EXTEND |
                DISPATCH_VNODE_ATTRIB,
                dispatch_get_main_queue());
            dispatch_source_set_event_handler(src, ^{
                LCTScheduleDebouncedScan(@"dir change");
            });
            dispatch_source_set_cancel_handler(src, ^{ close(fd); });
            dispatch_resume(src);
            [lctWatchSources addObject:src];
            LCTLog(@"watching apps dir %@", root);
        }
        // 兜底轮询：dispatch_source 定时器挂主队列（不依赖 runloop 模式，
        // 弹窗/滚动期间也触发）。每 3 秒直接比版本图：任一已装版本变了
        // 就跑点开列表同等的强制检查刷角标/列表；签名只作第二道。
        // 被客程序/非活跃挡下时不更新基线，回宿主前台下轮自动补触发。
        lctPollTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER,
            0, 0, dispatch_get_main_queue());
        dispatch_source_set_timer(lctPollTimer,
            dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)),
            (uint64_t)(3 * NSEC_PER_SEC), (uint64_t)(1 * NSEC_PER_SEC));
        dispatch_source_set_event_handler(lctPollTimer, ^{
            LCTSyncFloatingVisibility(); // 客程序前台藏胶囊（网速关时无 1 秒 tick 兜底）
            if (LCTIsGuestContext()) return;
            if (UIApplication.sharedApplication.applicationState !=
                UIApplicationStateActive) return;
            // plist 解析+清理在后台串行队列，主线程只比对/触发；
            // 上一轮还没扫完就跳过本轮，不在队列里堆积
            static BOOL pollInFlight = NO;
            if (pollInFlight) return;
            pollInFlight = YES;
            dispatch_async(LCTAppsStateQueue(), ^{
            @try {
            NSDictionary *map = nil;
            NSString *sig = nil;
            LCTAppsState(YES, YES, &map, &sig); // 一遍扫出版本图+签名
            // 装完自动删不只靠版本变化触发：每 15 秒按台账/留底清一遍，
            // 同版本重装、复查点错过、60 秒保护过期后都能补删。
            static NSUInteger pollTicks = 0;
            if (++pollTicks % 5 == 0) LCTCleanupInstalledDownloads(map);
            dispatch_async(dispatch_get_main_queue(), ^{
            pollInFlight = NO;
            if (LCTIsGuestContext()) return; // 扫描期间切了客程序，下轮再比
            if (![map isEqualToDictionary:lctVersionMap ?: @{}]) {
                // 打出具体哪个 App 版本变了，真机日志可核对
                NSMutableArray *diffs = [NSMutableArray array];
                for (NSString *bid in map)
                    if (![map[bid] isEqualToString:lctVersionMap[bid] ?: @""])
                        [diffs addObject:[NSString stringWithFormat:@"%@ %@->%@",
                            bid, lctVersionMap[bid] ?: @"(new)", map[bid]]];
                for (NSString *bid in lctVersionMap)
                    if (!map[bid])
                        [diffs addObject:[NSString stringWithFormat:@"%@ %@->(removed)",
                            bid, lctVersionMap[bid]]];
                LCTLog(@"poll version map changed: %@",
                       [diffs componentsJoinedByString:@", "]);
                if (LCTTriggerNewAppScan(@"poll version change"))
                    lctVersionMap = map;
                return;
            }
            if (![sig isEqualToString:lctAppsSignature])
                LCTScheduleDebouncedScan(@"poll");
            }); // main: compare/trigger
            } @catch (NSException *e) {
                // 异常路径也要清 pollInFlight，否则轮询永久停摆
                LCTLog(@"poll scan threw %@: %@", e.name, e.reason);
                dispatch_async(dispatch_get_main_queue(), ^{
                    pollInFlight = NO;
                });
            }
            }); // bg: scan/cleanup
        });
        dispatch_resume(lctPollTimer);
        // 回前台扫一次（防抖 1 秒，等界面稳定）。目录签名变了说明后台期间
        // 装/删了应用，立刻扫；签名没变且 10 分钟内刚扫过就跳过——
        // 每次切回 LC 都全量扫描+拉源纯浪费，角标另有静默重扫兜底。
        [[NSNotificationCenter defaultCenter]
            addObserverForName:UIApplicationDidBecomeActiveNotification
                        object:nil queue:NSOperationQueue.mainQueue
                    usingBlock:^(NSNotification *n) {
            if (LCTIsGuestContext()) return;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1 * NSEC_PER_SEC)),
                LCTAppsStateQueue(), ^{
                NSString *sig = nil;
                NSDictionary *map = nil;
                LCTAppsState(YES, YES, &map, &sig);
                LCTCleanupInstalledDownloads(map); // 回前台先清已装留底
                dispatch_async(dispatch_get_main_queue(), ^{
                    static NSDate *lastForegroundScan = nil;
                    BOOL changed = ![sig isEqualToString:lctAppsSignature] ||
                        ![map isEqualToDictionary:lctVersionMap ?: @{}];
                    if (!changed && lastForegroundScan &&
                        -lastForegroundScan.timeIntervalSinceNow < 600) {
                        LCTLog(@"foreground scan skipped (dir unchanged, scanned recently)");
                        return;
                    }
                    // 触发成功才消费签名/版本图并记时间；被挡下留给轮询重试
                    if (LCTTriggerNewAppScan(@"foreground")) {
                        lctAppsSignature = sig;
                        lctVersionMap = map;
                        lastForegroundScan = NSDate.date;
                    }
                });
            });
        }];
        LCTLog(@"new app watcher started (%lu dirs)",
               (unsigned long)lctWatchSources.count);
    });
}

// ---------- 入口 ----------
void LCTShowIPAUpdates(void) { LCTShowIPAUpdatesAction(0); }
void LCTShowIPAUpdatesAction(NSInteger action) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (LCTIsGuestContext()) {
            LCTLog(@"show IPA updates dropped (guest context, action %ld)",
                   (long)action);
            return;
        }
        UIViewController *top = LCTTopViewController();
        if (!top) return;
        if ([top isKindOfClass:UIAlertController.class]) return;
        // 更新页已打开（可能停在子页）：复用它执行菜单动作，别再叠一层
        if ([top isKindOfClass:UINavigationController.class]) {
            for (UIViewController *vc in
                 [(UINavigationController *)top viewControllers]) {
                if ([vc isKindOfClass:LCTUpdateListVC.class]) {
                    [(LCTUpdateListVC *)vc performMenuAction:action];
                    return;
                }
            }
        }
        if ([top isKindOfClass:LCTUpdateListVC.class]) {
            [(LCTUpdateListVC *)top performMenuAction:action];
            return;
        }
        LCTUpdateListVC *list = [LCTUpdateListVC new];
        list.pendingMenuAction = action;
        UINavigationController *nav = [[UINavigationController alloc]
            initWithRootViewController:list];
        [top presentViewController:nav animated:YES completion:nil];
    });
}

// ---------- 自动更新 ----------
static BOOL lctChecking = NO;
static NSTimer *lctTimer = nil;

static void LCTRunAutoCheck(NSString *reason) {
    if (LCTIsGuestContext()) { LCTLog(@"auto check skipped (guest context)"); return; }
    if (![LCTSettings boolForKey:@"autoCheckUpdates" default:YES]) return;
    if (lctChecking) { LCTLog(@"auto check skipped (already running)"); return; }
    lctChecking = YES;
    LCTLog(@"auto check start (%@)", reason);
    LCTAutoCheckModuleUpdate(); // 顺带查模组自身新版，有新版弹窗（同版本只弹一次）
    [LCTUpdateChecker checkForce:NO progress:nil
        completion:^(NSArray<LCTUpdateItem *> *items, NSString *summary, BOOL sourceFailed) {
        lctChecking = NO;
        [LCTSettings setString:@(NSDate.date.timeIntervalSince1970).stringValue
                        forKey:@"lastUpdateCheck"];
        LCTLog(@"auto check done: %@", summary);
        if (!(sourceFailed && !items.count)) LCTSetUpdateBadge(items.count);
        else LCTLog(@"badge kept (source fetch failed, empty result)");
        if (!items.count) return;
        // 同一批更新只弹窗一次：每次启动都自动检查，未去重会反复弹同一批。
        // 以 bundleID@版本 为键持久化已提示集合，只对新出现的更新弹窗/下载；
        // 集合只保留当前仍可更新的键，装完自动清掉。
        NSMutableSet *notified = LCTStringSetSetting(@"notifiedUpdateKeys");
        NSMutableArray<LCTUpdateItem *> *fresh = [NSMutableArray array];
        NSMutableSet *currentKeys = [NSMutableSet set];
        for (LCTUpdateItem *it in items) {
            NSString *key = [NSString stringWithFormat:@"%@@%@",
                it.app.bundleID, it.latestVersion];
            [currentKeys addObject:key];
            if (![notified containsObject:key]) [fresh addObject:it];
        }
        if (!fresh.count) {
            LCTSaveStringSetSetting(@"notifiedUpdateKeys", currentKeys);
            LCTLog(@"auto check: %lu updates already notified, badge only",
                   (unsigned long)items.count);
            return;
        }
        items = fresh;
        BOOL autoDL = [LCTSettings boolForKey:@"autoDownloadUpdates" default:YES];
        if (!autoDL) {
            LCTSaveStringSetSetting(@"notifiedUpdateKeys", currentKeys);
            NSMutableArray *names = [NSMutableArray array];
            for (LCTUpdateItem *it in items)
                [names addObject:[NSString stringWithFormat:@"%@ %@ → %@", it.app.name, it.app.version, it.latestVersion]];
            LCTShowAlert(@"有 IPA 可更新", [names componentsJoinedByString:@"\n"]);
            return;
        }
        // 自动下载的先不记已提示：下载失败/进程被杀后下一轮自动检查
        // 还要重试。旧版下载前就落盘，失败后永远只亮角标不重试。
        // 先存「当前可更新里已提示过的」部分，下载成功的收尾再补记。
        {
            NSMutableSet *kept = [NSMutableSet setWithSet:currentKeys];
            for (LCTUpdateItem *it in items)
                [kept removeObject:[NSString stringWithFormat:@"%@@%@",
                    it.app.bundleID, it.latestVersion]];
            LCTSaveStringSetSetting(@"notifiedUpdateKeys", kept);
        }
        // 自动下载全部更新留底，下载完弹窗逐个交接安装（不能静默安装）
        __block NSUInteger remaining = items.count;
        NSMutableArray<LCTUpdateItem *> *ready = [NSMutableArray array];
        for (LCTUpdateItem *it in items) {
            LCTDownloadItem(it, ^(BOOL ok, NSString *path) {
                if (ok) [ready addObject:it];
                if (--remaining > 0) return;
                LCTLog(@"auto download finished: %lu/%lu ready",
                       (unsigned long)ready.count, (unsigned long)items.count);
                // 下载成功的才记已提示；失败的不记，下一轮自动重试
                if (ready.count) {
                    NSMutableSet *n = LCTStringSetSetting(@"notifiedUpdateKeys");
                    for (LCTUpdateItem *r in ready)
                        [n addObject:[NSString stringWithFormat:@"%@@%@",
                            r.app.bundleID, r.latestVersion]];
                    LCTSaveStringSetSetting(@"notifiedUpdateKeys", n);
                }
                if (!ready.count) {
                    LCTShowAlert(@"IPA 更新下载失败", @"点悬浮按钮手动重试，详情见 Documents/LCTweak.log");
                    return;
                }
                UIAlertController *a = [UIAlertController
                    alertControllerWithTitle:@"IPA 更新已下载"
                    message:@"已自动下载留底。iOS 不能静默安装，点下面逐个交接 LiveContainer 安装确认。"
                    preferredStyle:UIAlertControllerStyleAlert];
                for (LCTUpdateItem *r in ready) {
                    [a addAction:[UIAlertAction
                        actionWithTitle:[NSString stringWithFormat:@"安装 %@ %@", r.app.name, r.latestVersion]
                        style:UIAlertActionStyleDefault
                        handler:^(UIAlertAction *_) {
                            LCTHandOffInstall(r);
                            // 其余已下载的进队列逐个交接，别选一个就丢下剩下的；
                            // 首等 8 秒给 LC 确认弹窗呈现
                            NSMutableArray *rest = [ready mutableCopy];
                            [rest removeObject:r];
                            if (rest.count)
                                LCTPromptInstallQueueDelayed(rest, rest.count, 8);
                        }]];
                }
                [a addAction:[UIAlertAction actionWithTitle:@"稍后" style:UIAlertActionStyleCancel handler:nil]];
                LCTPresentAlertRetry(a, 0);
            });
        }
    }];
}

void LCTRescheduleAutoCheck(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        [lctTimer invalidate]; lctTimer = nil;
        if (![LCTSettings boolForKey:@"autoCheckUpdates" default:YES]) {
            LCTLog(@"auto check disarmed by setting");
            return;
        }
        double intervalH = [LCTSettings stringForKey:@"updateIntervalHours" default:@"12"].doubleValue;
        intervalH = MIN(MAX(intervalH, 1), 168);
        lctTimer = [NSTimer scheduledTimerWithTimeInterval:intervalH * 3600 repeats:YES
            block:^(NSTimer *t) { LCTRunAutoCheck(@"timer"); }];
        LCTLog(@"auto check armed: every %.0fh", intervalH);
    });
}

void LCTStartAutoUpdateCheck(void) {
    // LC 启动后立即检查一次（不等间隔），之后按间隔定时检查。
    // 不依赖悬浮按钮/页面打开。每次启动都查，间隔只管启动后的重复检查。
    // observer/timer 无条件装好，开关在触发时判断——启动时关着、之后打开也立即生效。
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        LCTStartNewAppWatcher(); // 新装 IPA 实时检测，不等自动检查
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ LCTRunAutoCheck(@"launch"); });
        LCTRescheduleAutoCheck();
    // 回到前台：超间隔走完整自动检查（下载+弹窗）；
    // 否则静默重新扫描只刷新角标——刚装完更新回来，角标/列表要立刻消掉，
    // 不能等下次间隔检查。静默检查不下载不弹窗。
    [[NSNotificationCenter defaultCenter]
        addObserverForName:UIApplicationDidBecomeActiveNotification
                    object:nil queue:NSOperationQueue.mainQueue
                usingBlock:^(NSNotification *n) {
        if (LCTIsGuestContext()) return; // 客程序前台不扫描不弹窗
        if (![LCTSettings boolForKey:@"autoCheckUpdates" default:YES]) return;
        double intervalH = [LCTSettings stringForKey:@"updateIntervalHours" default:@"12"].doubleValue;
        double last = [LCTSettings stringForKey:@"lastUpdateCheck" default:@"0"].doubleValue;
        if (NSDate.date.timeIntervalSince1970 - last >= intervalH * 3600) {
            LCTRunAutoCheck(@"foreground");
        } else if (!lctChecking) {
            static NSDate *lastSilent = nil;
            if (lastSilent && -lastSilent.timeIntervalSinceNow < 60) return;
            lastSilent = NSDate.date;
            lctChecking = YES;
            LCTLog(@"foreground silent rescan");
            [LCTUpdateChecker checkForce:NO progress:nil
                completion:^(NSArray<LCTUpdateItem *> *items, NSString *summary, BOOL sourceFailed) {
                lctChecking = NO;
                LCTLog(@"foreground rescan done: %@", summary);
                if (!(sourceFailed && !items.count)) LCTSetUpdateBadge(items.count);
                else LCTLog(@"badge kept (source fetch failed, empty result)");
            }];
        }
    }];
    });
}
