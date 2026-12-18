// LCTUpdateModule — 自动维护当前安装的 IPA 更新
// 扫描 LC 已安装应用 -> 对照软件源(JSON) + GitHub Releases 绑定 -> 列出可更新
// -> 一键下载 IPA 并用 livecontainer://install?url= 交接 LC 安装流程
#import "../LCTCore.h"
#include <dlfcn.h>
#include <fcntl.h>
#include <unistd.h>

void LCTSetUpdateBadge(NSInteger count);
// 开源版不内置任何软件源：首次使用请在「源 / GitHub 绑定 -> 添加源 URL」
// 填入你自己的 AltStore/SideStore JSON 源地址（可添加多个，版本取最高）。
// 例：https://example.com/apps.json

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
// 版本规范化：只取第一组点分数字段，去掉一切后缀。
// 源版本常带后缀（0.7.1-1 / 5.0.9-2 / 4.0.0-zh1 / 1.8.4-ios27），
// 已装 Info.plist 的 CFBundleShortVersionString 通常是纯数字（0.7.1）。
// 旧逻辑把 "-1" 当第四段数字，装完仍判源更新 -> 永远显示有更新。
// 规范化后：0.7.1-1 -> [0,7,1]，2.3.9 (123) -> [2,3,9]，
// 5.0.0b6 -> [5,0,0]，root-andarium-1.2 -> [1,2]，v1.2 -> [1,2]。
static NSArray<NSNumber *> *LCTNormalizeVersion(NSString *v) {
    if (![v isKindOfClass:NSString.class]) return @[];
    NSUInteger i = 0, len = v.length;
    while (i < len && ![NSCharacterSet.decimalDigitCharacterSet
           characterIsMember:[v characterAtIndex:i]]) i++;
    NSMutableArray<NSNumber *> *parts = [NSMutableArray array];
    while (i < len) {
        NSUInteger start = i;
        while (i < len && [NSCharacterSet.decimalDigitCharacterSet
               characterIsMember:[v characterAtIndex:i]]) i++;
        if (i == start) break;
        [parts addObject:@([[v substringWithRange:NSMakeRange(start, i - start)] integerValue])];
        if (i < len && [v characterAtIndex:i] == '.') i++; else break;
    }
    return parts;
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
static void LCTFetchJSON(NSString *urlStr, BOOL force,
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
    const NSTimeInterval TTL = 1800; // 30 分钟
    if (!force && cached && meta &&
        NSDate.date.timeIntervalSince1970 - ([meta[@"time"] respondsToSelector:@selector(doubleValue)] ? [meta[@"time"] doubleValue] : 0) < TTL) {
        NSError *err = nil;
        id json = [NSJSONSerialization JSONObjectWithData:cached options:0 error:&err];
        if (json) { LCTLog(@"cache hit %@", urlStr); done(json, nil); return; }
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
    } else if (cached && [meta[@"etag"] isKindOfClass:NSString.class]) {
        [req setValue:meta[@"etag"] forHTTPHeaderField:@"If-None-Match"];
    }
    [[LCTSession() dataTaskWithRequest:req
        completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
            NSHTTPURLResponse *http = (NSHTTPURLResponse *)resp;
            if (!err && http.statusCode == 304 && cached) {
                id json = [NSJSONSerialization JSONObjectWithData:cached options:0 error:nil];
                if (json) {
                    NSMutableDictionary *m = [meta mutableCopy] ?: [NSMutableDictionary dictionary];
                    m[@"time"] = @(NSDate.date.timeIntervalSince1970);
                    [m writeToFile:metaPath atomically:YES];
                    LCTLog(@"cache 304 %@", urlStr);
                    done(json, nil); return;
                }
                // 缓存已损坏：删掉当没缓存，落到下面按失败处理
                [NSFileManager.defaultManager removeItemAtPath:dataPath error:nil];
                cached = nil;
            }
            // 非 2xx（GitHub 403 限流 / 404 / 5xx）绝不能缓存错误 JSON 毒化 30 分钟，
            // 也不能当成功解析成"无更新"。退回旧缓存，没有就报 HTTP 错误码。
            if (err || !data || http.statusCode < 200 || http.statusCode >= 300) {
                NSError *fail = err ?: [NSError errorWithDomain:@"LCTHTTP"
                    code:http.statusCode userInfo:nil];
                if (cached) {
                    id json = [NSJSONSerialization JSONObjectWithData:cached options:0 error:nil];
                    // 退回旧缓存保住更新列表，但把失败一起报上去：调用方要记
                    // 「拉取失败、用缓存」，不能把旧数据当新鲜结果（新应用
                    // 检测会据此误判在不在源里，摘要也会假装一切正常）。
                    if (json) { LCTLog(@"fetch failed (%ld), stale cache %@", (long)http.statusCode, urlStr); done(json, fail); return; }
                }
                LCTLog(@"fetch failed %@ status=%ld err=%@", urlStr, (long)http.statusCode, err);
                done(nil, fail);
                return;
            }
            // 先解析再落缓存：200 但内容不是 JSON（门户页/截断）时
            // 不能把坏数据缓存 30 分钟毒化后续检查。
            id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:&err];
            if (!json) {
                LCTLog(@"fetch %@ returned non-JSON (%lu bytes)", urlStr,
                       (unsigned long)data.length);
                done(nil, err ?: [NSError errorWithDomain:@"LCT" code:3 userInfo:nil]);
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
    id ver = info[@"CFBundleShortVersionString"] ?: info[@"CFBundleVersion"];
    app.version = [ver isKindOfClass:NSString.class] ? ver
                : [ver respondsToSelector:@selector(stringValue)] ? [ver stringValue] : @"0";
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
    return @[]; // 开源版默认无源，用户自行添加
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
    if (!s) return LCTDefaultSources();
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    if ([s isKindOfClass:NSArray.class])
        for (id v in s)
            if ([v isKindOfClass:NSString.class] && [v length] && ![out containsObject:v])
                [out addObject:v];
    return out;
}
static NSDictionary<NSString *, NSString *> *LCTGitHubBindings(void) {
    id b = [LCTSettings objectForKey:@"githubBindings"];
    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    if ([b isKindOfClass:NSDictionary.class])
        [b enumerateKeysAndObjectsUsingBlock:^(id k, id v, BOOL *stop) {
            if ([k isKindOfClass:NSString.class] && [v isKindOfClass:NSString.class] &&
                [v containsString:@"/"]) out[k] = v;
        }];
    return out;
}

// ---------- 检查更新 ----------
@interface LCTUpdateChecker : NSObject
// progress 在主队列回调：状态文字 + 当前已发现的可更新项（增量刷新）
+ (void)checkForce:(BOOL)force
          progress:(void (^ _Nullable)(NSString *status, NSArray<LCTUpdateItem *> *partial))progress
        completion:(void (^)(NSArray<LCTUpdateItem *> *items, NSString *summary))done;
@end

@implementation LCTUpdateChecker
+ (void)checkForce:(BOOL)force
          progress:(void (^)(NSString *, NSArray<LCTUpdateItem *> *))progress
        completion:(void (^)(NSArray<LCTUpdateItem *> *, NSString *))done {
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
            completion:^(NSArray<LCTUpdateItem *> *items, NSString *summary) {
            NSArray *pending, *pendingForce;
            @synchronized (self) {
                pending = [waiters copy]; waiters = nil;
                pendingForce = [forceWaiters copy]; forceWaiters = nil;
                if (!pendingForce.count) running = NO;
                // 有强制待办时 running 保持 YES，下面重查一轮
            }
            done(items, summary);
            for (void (^w)(NSArray *, NSString *) in pending) w(items, summary);
            if (pendingForce.count) {
                // 多个强制请求合并成一轮重查，结果分发给全部
                NSDictionary *first = pendingForce[0];
                id prog = first[@"progress"];
                dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                    [self checkForceInternal:YES
                        progress:([prog isKindOfClass:NSNull.class] ? nil : prog)
                        completion:^(NSArray<LCTUpdateItem *> *items2, NSString *summary2) {
                        NSArray *more, *moreForce;
                        @synchronized (self) {
                            more = [waiters copy]; waiters = nil;
                            moreForce = [forceWaiters copy]; forceWaiters = nil;
                            running = NO;
                        }
                        for (NSDictionary *w in pendingForce) {
                            void (^d)(NSArray *, NSString *) = w[@"done"];
                            d(items2, summary2);
                        }
                        for (void (^w)(NSArray *, NSString *) in more) w(items2, summary2);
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
        completion:(void (^)(NSArray<LCTUpdateItem *> *, NSString *))done {
    NSDate *t0 = NSDate.date;
    NSArray<LCTInstalledApp *> *installed = LCTScanInstalledApps();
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
        LCTFetchJSON(src, force, ^(id json, NSError *err) {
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
                        // 只认版本和下载链接都齐全的条目，最高版没链接时退到次高版
                        if (![v[@"version"] isKindOfClass:NSString.class] ||
                            ![v[@"downloadURL"] isKindOfClass:NSString.class]) continue;
                        if (!ver || LCTCompareVersion(v[@"version"], ver) == NSOrderedDescending) {
                            ver = v[@"version"]; dl = v[@"downloadURL"];
                            notes = [v[@"localizedDescription"] isKindOfClass:NSString.class]
                                ? v[@"localizedDescription"]
                                : [v[@"description"] isKindOfClass:NSString.class]
                                    ? v[@"description"] : nil;
                        }
                    }
                }
                if (!ver && [entry[@"version"] isKindOfClass:NSString.class] &&
                    [entry[@"downloadURL"] isKindOfClass:NSString.class]) {
                    ver = entry[@"version"]; dl = entry[@"downloadURL"];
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
                    if (![an isKindOfClass:NSString.class] ||
                        ![asset[@"browser_download_url"] isKindOfClass:NSString.class]) continue;
                    if (![an.lowercaseString hasSuffix:@".ipa"]) continue;
                    // 避开模拟器包，优先真机包
                    if ([an.lowercaseString containsString:@"simulator"]) {
                        if (!dlFallback) dlFallback = asset[@"browser_download_url"];
                        continue;
                    }
                    dl = asset[@"browser_download_url"]; break;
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
        done(final, summary);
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
    // 版本号/bundleId 里可能有 / 等字符，直接拼路径会写到别处或失败
    NSMutableString *out = [NSMutableString string];
    for (NSUInteger i = 0; i < v.length; i++) {
        unichar c = [v characterAtIndex:i];
        BOOL ok = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
                  (c >= '0' && c <= '9') || c == '.' || c == '-' || c == '_';
        [out appendFormat:@"%C", (unichar)(ok ? c : '_')];
    }
    return out.length ? out : @"app";
}
static NSString *LCTDownloadedPath(LCTUpdateItem *item) {
    return [LCTDownloadDir() stringByAppendingPathComponent:
        [NSString stringWithFormat:@"%@-%@.ipa",
            LCTSafeFileComponent(item.app.bundleID),
            LCTSafeFileComponent(item.latestVersion)]];
}
// 校验留底文件真是 IPA（zip 魔数 PK + 大小），错误页/截断文件不算已下载
static BOOL LCTIsValidIPAFile(NSString *path) {
    NSDictionary *attrs = [NSFileManager.defaultManager attributesOfItemAtPath:path error:nil];
    if ([attrs[NSFileSize] unsignedLongLongValue] < 1024) return NO;
    NSFileHandle *fh = [NSFileHandle fileHandleForReadingAtPath:path];
    NSData *head = [fh readDataOfLength:2];
    [fh closeFile];
    return head.length == 2 && ((const char *)head.bytes)[0] == 'P' &&
           ((const char *)head.bytes)[1] == 'K';
}
// 清掉同 App 旧版本留底，下载目录不无限涨
static void LCTPruneOldDownloads(LCTUpdateItem *keep) {
    NSString *prefix = [LCTSafeFileComponent(keep.app.bundleID) stringByAppendingString:@"-"];
    NSString *keepName = LCTDownloadedPath(keep).lastPathComponent;
    for (NSString *name in [NSFileManager.defaultManager
             contentsOfDirectoryAtPath:LCTDownloadDir() error:nil])
        if ([name hasPrefix:prefix] && ![name isEqualToString:keepName])
            [NSFileManager.defaultManager removeItemAtPath:
                [LCTDownloadDir() stringByAppendingPathComponent:name] error:nil];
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
        if (LCTIsValidIPAFile(dest)) {
            item.downloaded = YES; item.progress = 1;
            LCTLog(@"already downloaded %@", dest);
            dispatch_async(dispatch_get_main_queue(), ^{ done(YES, dest); });
            return;
        }
        LCTLog(@"removing invalid leftover %@", dest); // 错误页/截断残留，删掉重下
        [NSFileManager.defaultManager removeItemAtPath:dest error:nil];
        item.downloaded = NO;
    }
    NSURL *url = [NSURL URLWithString:item.downloadURL];
    if (!url) { dispatch_async(dispatch_get_main_queue(), ^{ done(NO, nil); }); return; }
    // 同一文件已排队/在下载（连点/自动+手动并发）：挂等待回调，不重复下、
    // 不竞态写同一文件。登记必须在入队时就做——旧版等占到并发槽位建了
    // job 才登记，前 3 个占满时第 4 个同文件请求会再排一份重复下载。
    @synchronized (_jobs) {
        NSMutableArray *waiters = _pending[dest];
        if (waiters) {
            [waiters addObject:@{@"item": item, @"done": done}];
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
    dispatch_async(dispatch_get_main_queue(), ^{ progress(p); });
}
- (void)URLSession:(NSURLSession *)session downloadTask:(NSURLSessionDownloadTask *)task
didFinishDownloadingToURL:(NSURL *)tmp {
    NSDictionary *job;
    @synchronized (_jobs) { job = _jobs[@(task.taskIdentifier)]; }
    if (!job) return;
    NSString *dest = job[@"dest"];
    LCTUpdateItem *item = job[@"item"];
    // HTTP 非 2xx 下载到的是错误页，不能当 IPA 留底
    NSInteger status = [(NSHTTPURLResponse *)task.response statusCode];
    NSError *err = nil;
    BOOL ok = NO;
    if (status >= 200 && status < 300) {
        [NSFileManager.defaultManager removeItemAtPath:dest error:nil];
        ok = [NSFileManager.defaultManager moveItemAtPath:tmp.path toPath:dest error:&err] &&
             LCTIsValidIPAFile(dest);
        if (!ok) [NSFileManager.defaultManager removeItemAtPath:dest error:nil];
    } else {
        err = [NSError errorWithDomain:@"LCTHTTP" code:status userInfo:nil];
    }
    item.downloading = NO; item.downloaded = ok; item.progress = ok ? 1 : -1;
    if (ok) LCTPruneOldDownloads(item);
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
        [err.domain isEqualToString:NSURLErrorDomain]) {
        LCTLog(@"download %@ retry after %@", item.app.name, err);
        NSMutableDictionary *retryJob = [job mutableCopy];
        retryJob[@"retries"] = @1;
        NSURLSessionDownloadTask *retry =
            [_session downloadTaskWithURL:[NSURL URLWithString:item.downloadURL]];
        @synchronized (_jobs) {
            [_jobs removeObjectForKey:@(task.taskIdentifier)];
            _jobs[@(retry.taskIdentifier)] = retryJob;
        }
        [retry resume];
        return;
    }
    item.downloading = NO; item.progress = -1;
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
// 读历史并逐条验类型：文件损坏/字段类型不对就丢掉那条，绝不崩
static NSArray<NSDictionary *> *LCTLoadHistory(void) {
    @synchronized (LCTHistoryLock()) {
        id raw = [NSArray arrayWithContentsOfFile:LCTHistoryPath()];
        if (![raw isKindOfClass:NSArray.class]) return @[];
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
        return [out sortedArrayUsingComparator:
            ^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
                return [b[@"date"] compare:a[@"date"]]; // 时间倒序
            }];
    }
}
static void LCTRecordHistory(LCTUpdateItem *item) {
    if (!item.app.bundleID.length || !item.latestVersion.length) return;
    @synchronized (LCTHistoryLock()) {
        NSMutableArray *hist = [LCTLoadHistory() mutableCopy];
        // 同一应用同一新版 10 分钟内重复交接（连点/交接失败重试）只记一条
        NSDictionary *last = hist.firstObject;
        if ([last[@"bundleID"] isEqualToString:item.app.bundleID] &&
            [last[@"newVersion"] isEqualToString:item.latestVersion] &&
            -[last[@"date"] timeIntervalSinceNow] < 600) return;
        [hist insertObject:@{
            @"name": item.app.name ?: item.app.bundleID,
            @"bundleID": item.app.bundleID,
            @"oldVersion": item.app.version ?: @"",
            @"newVersion": item.latestVersion,
            @"date": NSDate.date,
            @"status": @"已交接",
            // 更新日志随历史持久保存，更新完也能从历史点开看详情
            @"notes": item.notes.length > 20000
                ? [item.notes substringToIndex:20000] : (item.notes ?: @""),
            @"origin": item.origin ?: @""} atIndex:0];
        while (hist.count > 200) [hist removeLastObject];
        BOOL ok = [hist writeToFile:LCTHistoryPath() atomically:YES];
        LCTLog(@"history record %@ %@ -> %@ (%@)", item.app.name,
               item.app.version, item.latestVersion, ok ? @"saved" : @"WRITE FAILED");
    }
}
static void LCTClearHistory(void) {
    @synchronized (LCTHistoryLock()) {
        [NSFileManager.defaultManager removeItemAtPath:LCTHistoryPath() error:nil];
    }
    LCTLog(@"history cleared");
}

// 交接 LC 安装（不能静默装，LC 会弹确认）
static void LCTHandOffInstall(LCTUpdateItem *item) {
    NSMutableCharacterSet *allowed = [NSMutableCharacterSet alphanumericCharacterSet];
    [allowed addCharactersInString:@"-._~"];
    NSString *enc = [item.downloadURL stringByAddingPercentEncodingWithAllowedCharacters:allowed];
    NSURL *install = [NSURL URLWithString:
        [NSString stringWithFormat:@"livecontainer://install?url=%@", enc]];
    LCTLog(@"hand off install %@", install);
    [UIApplication.sharedApplication openURL:install options:@{} completionHandler:^(BOOL ok) {
        if (ok) LCTRecordHistory(item); // 交接成功即记入更新历史（标注已交接）
        if (!ok) LCTShowAlert(@"交接失败",
            [NSString stringWithFormat:@"IPA 已下载到 Documents/LCTweakDownloads/%@，请在 LiveContainer 里手动导入安装",
             LCTDownloadedPath(item).lastPathComponent]);
    }];
}
static void LCTDownloadAndInstall(LCTUpdateItem *item, void (^progress)(double)) {
    [[LCTDownloader shared] downloadItem:item progress:progress done:^(BOOL ok, NSString *path) {
        if (!ok) { LCTShowAlert(@"下载失败",
            [NSString stringWithFormat:@"%@ %@ 下载失败，检查网络后重试（详情见 Documents/LCTweak.log）",
             item.app.name, item.latestVersion]); return; }
        LCTHandOffInstall(item);
    }];
}

// ---------- 模组自更新 ----------
// 线上版本清单：{"version":"x.y.z","url":"https://…/LCTweakTemplate.dylib","notes":"…"}
// 发现新版 -> 下载新 dylib 替换 Tweaks 文件夹里的自己（旧版备份 .bak）
// -> 提示去模块页点签名 + 完全退出重开。签名这步是 iOS 机制，省不掉：
// 替换后的文件没有当前证书的签名，不签 LC 加载时会报 missing code signature。
// 模组自更新清单地址：开源版默认不配置（不检查自更新）。
// 维护者可在「源 / GitHub 绑定 -> 设置模组更新地址」填入自己的 module.json
// 地址，格式 {"version":"x.y.z","url":"https://…/LCTweakTemplate.dylib","notes":"…"}
static NSString *LCTModuleJSONURL(void) {
    return [LCTSettings stringForKey:@"moduleJSONURL" default:@""];
}
static NSString *lctModuleLatestVersion = nil;
static NSString *lctModuleLatestURL = nil;
static NSString *lctModuleNotes = nil;
static BOOL lctModuleChecking = NO;
static NSDate *lctModuleLastCheck = nil;

static BOOL LCTModuleHasUpdate(void) {
    return lctModuleLatestVersion &&
        LCTCompareVersion(lctModuleLatestVersion, LCT_VERSION) == NSOrderedDescending;
}
// 查线上版本。throttle=YES 时 10 分钟内不重复拉（页面刷新顺带查用）。
// completion 在主队列：hasUpdate / error（nil 表示查成功）
static void LCTCheckModuleUpdate(BOOL throttle,
                                 void (^ _Nullable done)(BOOL hasUpdate, NSError * _Nullable err)) {
    if (lctModuleChecking) { if (done) done(LCTModuleHasUpdate(), nil); return; }
    if (throttle && lctModuleLastCheck &&
        -lctModuleLastCheck.timeIntervalSinceNow < 600) {
        if (done) done(LCTModuleHasUpdate(), nil);
        return;
    }
    lctModuleChecking = YES;
    if (!LCTModuleJSONURL().length) { if (done) done(NO, nil); return; }
    LCTFetchJSON(LCTModuleJSONURL(), YES, ^(id json, NSError *err) { // force 拉新，别拿缓存判版本
        lctModuleChecking = NO;
        lctModuleLastCheck = NSDate.date;
        // err 非空说明是拉取失败退回的旧缓存：模组版本判断不吃旧数据，
        // 免得拿已撤回/过期的清单弹窗，手动检查也会如实报失败。
        BOOL ok = !err && [json isKindOfClass:NSDictionary.class] &&
            [json[@"version"] isKindOfClass:NSString.class] &&
            [json[@"url"] isKindOfClass:NSString.class];
        if (ok) {
            lctModuleLatestVersion = json[@"version"];
            lctModuleLatestURL = json[@"url"];
            lctModuleNotes = [json[@"notes"] isKindOfClass:NSString.class] ? json[@"notes"] : nil;
            LCTLog(@"module self-check: current=%@ latest=%@ update=%d",
                   LCT_VERSION, lctModuleLatestVersion, LCTModuleHasUpdate());
        } else {
            LCTLog(@"module self-check failed: %@", err);
            if (!err) err = [NSError errorWithDomain:@"LCT" code:2 userInfo:nil];
        }
        if (done) dispatch_async(dispatch_get_main_queue(), ^{
            done(LCTModuleHasUpdate(), ok ? nil : err);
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
    for (NSString *rel in @[@"LCTweakTemplate.dylib",
                            @"LCTweakTemplate.framework/LCTweakTemplate"]) {
        NSString *p = [tweaks stringByAppendingPathComponent:rel];
        if ([NSFileManager.defaultManager fileExistsAtPath:p]) return p;
    }
    return nil;
}
// 验下载内容真是 arm64 Mach-O dylib：魔数 + 大小，错误页/截断不替换
static BOOL LCTIsValidDylibData(NSData *data) {
    if (data.length < 10 * 1024 || data.length > 50 * 1024 * 1024) return NO;
    const unsigned char *b = data.bytes;
    // MH_MAGIC_64 小端 cf fa ed fe；FAT ca fe ba be
    BOOL magic = (b[0] == 0xcf && b[1] == 0xfa && b[2] == 0xed && b[3] == 0xfe) ||
                 (b[0] == 0xca && b[1] == 0xfe && b[2] == 0xba && b[3] == 0xbe);
    return magic;
}
// 下载新版并替换自己。completion 主队列：ok / 失败原因
static void LCTPerformModuleUpdate(void (^done)(BOOL ok, NSString * _Nullable why)) {
    NSString *selfPath = LCTSelfPath();
    NSURL *url = [NSURL URLWithString:lctModuleLatestURL ?: @""];
    if (!selfPath) { done(NO, @"找不到模组自身文件（不在 Tweaks 文件夹里？）"); return; }
    if (!url || ![url.scheme isEqualToString:@"https"]) {
        done(NO, @"更新地址无效"); return;
    }
    LCTLog(@"module self-update: %@ -> %@ (%@)", LCT_VERSION, lctModuleLatestVersion, url);
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    req.cachePolicy = NSURLRequestReloadIgnoringLocalAndRemoteCacheData;
    [req setValue:@"no-cache" forHTTPHeaderField:@"Cache-Control"];
    [[LCTSession() dataTaskWithRequest:req
        completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        NSInteger status = [(NSHTTPURLResponse *)resp statusCode];
        NSString *why = nil;
        if (err || status < 200 || status >= 300)
            why = [NSString stringWithFormat:@"下载失败（HTTP %ld）", (long)status];
        else if (!LCTIsValidDylibData(data))
            why = @"下载内容不是有效的 dylib，已取消替换";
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
        dispatch_async(dispatch_get_main_queue(), ^{ done(why == nil, why); });
    }] resume];
}
// 弹窗询问是否更新模组（顶层已有弹窗时稍后重试，上限防死循环）
static BOOL lctModulePromptActive = NO;
static void LCTPromptModuleUpdateRetry(int retries) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (LCTIsGuestContext()) return;
        if (retries == 0 && lctModulePromptActive) return; // 已在弹/排队，不叠加
        lctModulePromptActive = YES;
        UIViewController *top = LCTTopViewController();
        if (!top || [top isKindOfClass:UIAlertController.class]) {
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
                    @"1. 去 LC 模块页点右上角签名按钮\n"
                    @"2. 完全退出 LC 再打开\n"
                    @"旧版备份为 .bak，出问题可改回。");
                else LCTShowAlert(@"模组更新失败", why ?: @"未知错误");
            });
        }]];
        [a addAction:[UIAlertAction actionWithTitle:@"稍后" style:UIAlertActionStyleCancel
            handler:^(UIAlertAction *_) { lctModulePromptActive = NO; }]];
        [top presentViewController:a animated:YES completion:nil];
    });
}
static void LCTPromptModuleUpdate(void) { LCTPromptModuleUpdateRetry(0); }
// 自动检查顺带查模组新版：同一版本只弹窗一次，之后在更新页「模组更新」行手动处理
static void LCTAutoCheckModuleUpdate(void) {
    LCTCheckModuleUpdate(YES, ^(BOOL hasUpdate, NSError *err) {
        if (!hasUpdate) return;
        NSString *notified = [LCTSettings stringForKey:@"notifiedModuleVersion" default:@""];
        if ([notified isEqualToString:lctModuleLatestVersion]) return;
        [LCTSettings setString:lctModuleLatestVersion forKey:@"notifiedModuleVersion"];
        LCTPromptModuleUpdate();
    });
}

// ---------- 新安装应用检测：提示添加更新源 ----------
// 每次扫描与上次已装清单比对，新增且不在任何源里、无 GitHub 绑定的应用弹窗询问。
// 首次运行只建基线不弹窗；同一 bundleID 只提示一次：弹窗排队前先把
// promptedNewApps 持久化落盘，点关闭/取消/忽略、呈现失败或进程被杀都不再弹
// （旧版只在绑定/加源/忽略时才记已知，稍后只压 24 小时，取消后下次扫描立刻
// 再弹，安装期间多次触发扫描还会排队连弹同一应用）。卸载后记录清掉，重装再提示。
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
                NSArray *parts = [repo componentsSeparatedByString:@"/"];
                if (parts.count != 2 || ![parts[0] length] || ![parts[1] length] ||
                    [repo containsString:@" "]) {
                    LCTShowAlert(@"绑定无效", @"仓库格式为 owner/repo");
                    finish(); return;
                }
                NSMutableDictionary *b = [LCTGitHubBindings() mutableCopy];
                b[app.bundleID] = repo;
                [LCTSettings setObject:b forKey:@"githubBindings"];
                LCTMarkAppKnown(app.bundleID);
                LCTLog(@"new app %@ bound to github %@", app.bundleID, repo);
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
    // 已卸载的从已知/已提示清单清掉（重装会重新提示）
    NSMutableSet *kept = [NSMutableSet setWithSet:known];
    [kept intersectSet:current];
    [prompted intersectSet:current];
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
    // 逐个弹窗
    __block void (^next)(NSUInteger);
    __weak void (^weakNext)(NSUInteger);
    next = ^(NSUInteger i) {
        if (i >= fresh.count) return;
        void (^n)(NSUInteger) = weakNext;
        LCTPromptAddSourceForApp(fresh[i], ^{ if (n) n(i + 1); });
    };
    weakNext = next;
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
// 按段落/行切分，每段不超过 limit 字符（单行超长再硬切）
static NSArray<NSString *> *LCTSplitForTranslation(NSString *text, NSUInteger limit) {
    NSMutableArray<NSString *> *chunks = [NSMutableArray array];
    NSMutableString *cur = [NSMutableString string];
    for (NSString *line in [text componentsSeparatedByString:@"\n"]) {
        NSString *piece = line;
        while (piece.length > limit) {
            if (cur.length) { [chunks addObject:[cur copy]]; [cur setString:@""]; }
            [chunks addObject:[piece substringToIndex:limit]];
            piece = [piece substringFromIndex:limit];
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
    NSString *q = [chunk stringByAddingPercentEncodingWithAllowedCharacters:
        NSCharacterSet.URLQueryAllowedCharacterSet];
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
        NSString *q = [sub stringByAddingPercentEncodingWithAllowedCharacters:
            NSCharacterSet.URLQueryAllowedCharacterSet];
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
                        id rd = json[@"responseData"];
                        if ([rd isKindOfClass:NSDictionary.class] &&
                            [rd[@"translatedText"] isKindOfClass:NSString.class] &&
                            [rd[@"translatedText"] length])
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
    NSString *cachePath = LCTTranslationCachePath(text);
    NSString *cached = [NSString stringWithContentsOfFile:cachePath
        encoding:NSUTF8StringEncoding error:nil];
    if (cached.length) { done(cached); return; }
    // 超长日志只翻前 8000 字，余下附原文，避免几十段请求拖慢
    NSString *body = text, *tail = @"";
    if (text.length > 8000) {
        body = [text substringToIndex:8000];
        tail = [@"\n\n——以下为原文——\n" stringByAppendingString:
            [text substringFromIndex:8000]];
    }
    NSArray<NSString *> *chunks = LCTSplitForTranslation(body, 1000);
    NSMutableArray *outs = [NSMutableArray arrayWithCapacity:chunks.count];
    for (NSUInteger i = 0; i < chunks.count; i++) [outs addObject:[NSNull null]];
    __block NSUInteger okCount = 0;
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
        NSString *chunkCache = LCTTranslationCachePath(chunk);
        NSString *hit = [NSString stringWithContentsOfFile:chunkCache
            encoding:NSUTF8StringEncoding error:nil];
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
        // 顺序：微软 -> Google（失败重试一次）-> MyMemory
        LCTTranslateChunkMicrosoft(chunk, ^(NSString *ms) {
            if (ms.length) { finish(ms); return; }
            LCTTranslateChunkGoogle(chunk, ^(NSString *g) {
                if (g.length) { finish(g); return; }
                LCTTranslateChunkGoogle(chunk, ^(NSString *g2) {
                    if (g2.length) { finish(g2); return; }
                    LCTTranslateChunkMyMemory(chunk, finish);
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
        if (joined.length)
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
    NSString *t = self.item.downloaded ? @"已下载，点按安装"
        : self.item.downloading
            ? [NSString stringWithFormat:@"下载中 %.0f%%", self.item.progress * 100]
            : [NSString stringWithFormat:@"下载并安装 %@", self.item.latestVersion];
    [_installBtn setTitle:t forState:UIControlStateNormal];
}
- (void)install {
    __weak typeof(self) weak = self;
    LCTDownloadAndInstall(self.item, ^(double p) { [weak refreshInstallTitle]; });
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
    for (NSString *name in [NSFileManager.defaultManager
             contentsOfDirectoryAtPath:dir error:nil]) {
        if (![name.lowercaseString hasSuffix:@".ipa"]) continue;
        NSString *path = [dir stringByAppendingPathComponent:name];
        NSDictionary *attrs = [NSFileManager.defaultManager
            attributesOfItemAtPath:path error:nil];
        if (!attrs) continue;
        NSString *base = [name stringByDeletingPathExtension];
        NSRange dash = [base rangeOfString:@"-" options:NSBackwardsSearch];
        NSString *bid = dash.location == NSNotFound ? base
            : [base substringToIndex:dash.location];
        NSString *ver = dash.location == NSNotFound ? @""
            : [base substringFromIndex:dash.location + 1];
        [out addObject:@{@"name": name, @"path": path, @"bundleID": bid,
            @"version": ver, @"size": attrs[NSFileSize] ?: @0,
            @"date": attrs[NSFileModificationDate] ?: NSDate.distantPast}];
    }
    return [out sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [b[@"date"] compare:a[@"date"]]; // 新的在前
    }];
}
@interface LCTDownloadManagerVC : UITableViewController
@property NSArray<NSDictionary *> *files;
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
    self.files = LCTDownloadedFiles();
    [self.tableView reloadData];
}
- (unsigned long long)totalSize {
    unsigned long long t = 0;
    for (NSDictionary *f in self.files) t += [f[@"size"] unsignedLongLongValue];
    return t;
}
- (NSString *)displayNameFor:(NSDictionary *)f {
    for (LCTInstalledApp *app in LCTLastInstalledSnapshot())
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
@interface LCTUpdateListVC : UITableViewController
@property NSArray<LCTUpdateItem *> *items;
@property NSString *summary;
@property NSString *status;
@property BOOL checking;
@property BOOL updatingAll;
@property NSString *updateAllStatus;
@property BOOL pendingForceRefresh; // 检查中改了源：等当前检查完再强制重查，不丢
@end

@implementation LCTUpdateListVC {
    BOOL _appeared;
    NSDate *_lastRefresh;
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
    return [super initWithStyle:UITableViewStyleInsetGrouped];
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
    [self refresh];
}
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self refreshMeta]; // 从下载管理/历史/详情回来，统计立刻跟上
    if (_appeared) [self refresh]; // 首次由 viewDidLoad 触发，之后每次回来都刷新
    _appeared = YES;
}
- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}
- (void)done { [self dismissViewControllerAnimated:YES completion:nil]; }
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
    [LCTUpdateChecker checkForce:YES progress:^(NSString *status, NSArray<LCTUpdateItem *> *partial) {
        weak.status = status;
        if (partial.count) weak.items = partial;   // 增量刷新，先到的先显示
        [weak.tableView reloadData];
    } completion:^(NSArray<LCTUpdateItem *> *items, NSString *summary) {
        weak.checking = NO;
        [weak refreshMeta];
        weak.items = items; weak.summary = summary; weak.status = nil;
        weak.navigationItem.leftBarButtonItem = nil;
        LCTSetUpdateBadge(items.count);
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
    return s == 2 ? 4 : 6;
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
        if (ip.row == (NSInteger)self.items.count) { // 一键更新全部
            cell.textLabel.text = [NSString stringWithFormat:@"一键更新全部（%lu 个）",
                (unsigned long)self.items.count];
            cell.detailTextLabel.text = self.updatingAll
                ? self.updateAllStatus : @"并行下载全部，下载完逐个交接安装";
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
            return cell;
        }
        LCTUpdateItem *it = self.items[ip.row];
        cell.textLabel.text = [NSString stringWithFormat:@"%@  %@ → %@", it.app.name, it.app.version, it.latestVersion];
        if (it.downloading)
            cell.detailTextLabel.text = [NSString stringWithFormat:@"下载中 %.0f%% · %@", it.progress * 100, it.origin];
        else if (it.downloaded)
            cell.detailTextLabel.text = [NSString stringWithFormat:@"已下载，点按安装 · %@", it.origin];
        else
            cell.detailTextLabel.text = it.origin;
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        return cell;
    }
    if (ip.section == 1) {
        cell.textLabel.text = @[@"检查更新", @"已装应用", @"源 / GitHub 绑定管理", @"下载管理", @"更新历史", @"模组更新"][ip.row];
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
        if (ip.row < (NSInteger)self.items.count) {
            // 点开看更新日志，详情页里下载安装
            LCTUpdateDetailVC *vc = [LCTUpdateDetailVC new];
            vc.item = self.items[ip.row];
            [self.navigationController pushViewController:vc animated:YES];
        } else if (self.items.count) {
            [self updateAll];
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
        else [self checkModuleUpdateManual];
    } else if (ip.row == 1) {
        [self promptInterval];
    }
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
    void (^updateStatus)(void) = ^{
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
            weak.updatingAll = NO;
            weak.updateAllStatus = nil;
            [weak refreshMeta]; // 下载留底变了，统计跟上
            [weak.tableView reloadData];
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
            [weak promptInstallQueue:[ordered mutableCopy] total:ordered.count];
        }];
    }
}
// 逐个弹窗：安装 -> 交接 LC -> 弹下一个；跳过 -> 下一个；稍后 -> 停
- (void)promptInstallQueue:(NSMutableArray<LCTUpdateItem *> *)queue total:(NSUInteger)total {
    if (!queue.count) return;
    LCTUpdateItem *it = queue[0];
    [queue removeObjectAtIndex:0];
    NSUInteger idx = total - queue.count;
    UIAlertController *a = [UIAlertController
        alertControllerWithTitle:[NSString stringWithFormat:@"安装更新（%lu/%lu）",
            (unsigned long)idx, (unsigned long)total]
        message:[NSString stringWithFormat:@"%@ %@ → %@ 已下载好，交接 LiveContainer 安装确认",
            it.app.name, it.app.version, it.latestVersion]
        preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weak = self;
    [a addAction:[UIAlertAction actionWithTitle:@"安装" style:UIAlertActionStyleDefault
        handler:^(UIAlertAction *_) {
        LCTHandOffInstall(it);
        // 等 LC 安装确认界面处理完再弹下一个，顶层是弹窗时延后
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)),
            dispatch_get_main_queue(), ^{
            [weak promptInstallQueue:queue total:total];
        });
    }]];
    if (queue.count)
        [a addAction:[UIAlertAction actionWithTitle:@"跳过" style:UIAlertActionStyleDefault
            handler:^(UIAlertAction *_) {
            [weak promptInstallQueue:queue total:total];
        }]];
    [a addAction:[UIAlertAction actionWithTitle:@"稍后" style:UIAlertActionStyleCancel handler:nil]];
    UIViewController *top = LCTTopViewController();
    if (top && ![top isKindOfClass:UIAlertController.class])
        [top presentViewController:a animated:YES completion:nil];
    else
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)),
            dispatch_get_main_queue(), ^{
            NSMutableArray *retry = [queue mutableCopy];
            [retry insertObject:it atIndex:0];
            [weak promptInstallQueue:retry total:total];
        });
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
// 源与 GitHub 绑定管理：添加/替换/删除
- (void)manageSources {
    NSArray<NSString *> *sources = LCTSources();
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"源 / GitHub 绑定"
        message:[NSString stringWithFormat:@"当前源:\n%@\n绑定:\n%@",
            sources.count ? [sources componentsJoinedByString:@"\n"] : @"（无，点「添加源 URL」填入你的软件源）",
            LCTGitHubBindings().count ? [LCTGitHubBindings() description] : @"（无）"]
        preferredStyle:UIAlertControllerStyleActionSheet];
    __weak typeof(self) weak = self;
    [sheet addAction:[UIAlertAction actionWithTitle:@"添加源 URL" style:UIAlertActionStyleDefault
        handler:^(UIAlertAction *_) { [weak promptAddSource]; }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"添加 GitHub 绑定" style:UIAlertActionStyleDefault
        handler:^(UIAlertAction *_) { [weak promptAddBinding]; }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"设置模组更新地址" style:UIAlertActionStyleDefault
        handler:^(UIAlertAction *_) { [weak promptModuleURL]; }]];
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
            [LCTSettings setObject:nil forKey:@"updateSources"];
            LCTLog(@"sources reset to default");
            [weak refreshForce:YES];
        }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = self.view;
    sheet.popoverPresentationController.sourceRect = CGRectMake(self.view.bounds.size.width/2, 80, 1, 1);
    [self presentViewController:sheet animated:YES completion:nil];
}
- (void)promptModuleURL {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"模组更新地址"
        message:@"module.json 地址，留空则不检查模组自更新" preferredStyle:UIAlertControllerStyleAlert];
    [a addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.text = [LCTSettings stringForKey:@"moduleJSONURL" default:@""];
        tf.placeholder = @"https://example.com/module.json";
        tf.keyboardType = UIKeyboardTypeURL;
        tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
        tf.autocorrectionType = UITextAutocorrectionTypeNo;
        tf.clearButtonMode = UITextFieldViewModeWhileEditing;
    }];
    [a addAction:[UIAlertAction actionWithTitle:@"保存" style:UIAlertActionStyleDefault handler:^(UIAlertAction *_) {
        NSString *t = [a.textFields[0].text stringByTrimmingCharactersInSet:
            NSCharacterSet.whitespaceAndNewlineCharacterSet];
        [LCTSettings setString:t ?: @"" forKey:@"moduleJSONURL"];
        LCTShowAlert(@"已保存", t.length ? t : @"已清空，不再检查模组自更新");
    }]];
    [a addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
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
        NSArray *parts = [repo componentsSeparatedByString:@"/"];
        if (!bid.length || parts.count != 2 || ![parts[0] length] || ![parts[1] length] ||
            [repo containsString:@" "]) {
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
static NSTimer *lctPollTimer = nil;

static NSArray<NSString *> *LCTAppsRoots(void) {
    NSMutableArray *roots = [NSMutableArray arrayWithObject:
        [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/Applications"]];
    NSString *shared = LCTSharedAppsRoot(nil);
    if (shared) [roots addObject:shared];
    return roots;
}
static NSString *LCTAppsDirSignature(void) {
    NSMutableArray *parts = [NSMutableArray array];
    for (NSString *root in LCTAppsRoots()) {
        NSArray *names = [[NSFileManager.defaultManager
            contentsOfDirectoryAtPath:root error:nil] ?: @[]
            sortedArrayUsingSelector:@selector(compare:)];
        [parts addObject:[NSString stringWithFormat:@"%@:%@",
            root.lastPathComponent, [names componentsJoinedByString:@","]]];
    }
    return [parts componentsJoinedByString:@"|"];
}
static void LCTTriggerNewAppScan(NSString *reason) {
    if (LCTIsGuestContext()) return;
    if (UIApplication.sharedApplication.applicationState != UIApplicationStateActive) return;
    LCTLog(@"new app scan trigger (%@)", reason);
    // 走完整检查：扫描 + 对照源，完成后 LCTDetectNewApps 弹窗；
    // 与自动/手动检查单飞合并，不重复拉源
    [LCTUpdateChecker checkForce:NO progress:nil
        completion:^(NSArray<LCTUpdateItem *> *items, NSString *summary) {
        LCTSetUpdateBadge(items.count);
    }];
}
static void LCTScheduleDebouncedScan(NSString *reason) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (lctDebounceBlock) dispatch_block_cancel(lctDebounceBlock);
        lctDebounceBlock = dispatch_block_create(0, ^{
            NSString *sig = LCTAppsDirSignature();
            if ([sig isEqualToString:lctAppsSignature]) return; // 只是临时文件变化
            lctAppsSignature = sig;
            LCTTriggerNewAppScan(reason);
        });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), lctDebounceBlock);
    });
}
static void LCTStartNewAppWatcher(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        lctAppsSignature = LCTAppsDirSignature();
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
        // 兜底轮询：前台每 10 秒比对目录条目签名（只列目录名，开销很小）
        lctPollTimer = [NSTimer scheduledTimerWithTimeInterval:10 repeats:YES
            block:^(NSTimer *t) {
            LCTSyncFloatingVisibility(); // 客程序前台藏胶囊（网速关时无 1 秒 tick 兜底）
            if (LCTIsGuestContext()) return;
            if (UIApplication.sharedApplication.applicationState !=
                UIApplicationStateActive) return;
            if (![LCTAppsDirSignature() isEqualToString:lctAppsSignature])
                LCTScheduleDebouncedScan(@"poll");
        }];
        // 回前台立即扫一次（防抖 1 秒，等界面稳定；签名没变也扫，
        // 覆盖后台期间装的应用——检测靠已知清单比对，不会误报）
        [[NSNotificationCenter defaultCenter]
            addObserverForName:UIApplicationDidBecomeActiveNotification
                        object:nil queue:NSOperationQueue.mainQueue
                    usingBlock:^(NSNotification *n) {
            if (LCTIsGuestContext()) return;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1 * NSEC_PER_SEC)),
                dispatch_get_main_queue(), ^{
                lctAppsSignature = LCTAppsDirSignature();
                LCTTriggerNewAppScan(@"foreground");
            });
        }];
        LCTLog(@"new app watcher started (%lu dirs)",
               (unsigned long)lctWatchSources.count);
    });
}

// ---------- 入口 ----------
void LCTShowIPAUpdates(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIViewController *top = LCTTopViewController();
        if (!top) return;
        // 已打开更新页就别再叠一层（连点悬浮按钮）
        UIViewController *check = top;
        if ([check isKindOfClass:UINavigationController.class])
            check = [(UINavigationController *)check topViewController];
        if ([check isKindOfClass:LCTUpdateListVC.class]) return;
        if ([top isKindOfClass:UIAlertController.class]) return;
        UINavigationController *nav = [[UINavigationController alloc]
            initWithRootViewController:[LCTUpdateListVC new]];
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
        completion:^(NSArray<LCTUpdateItem *> *items, NSString *summary) {
        lctChecking = NO;
        [LCTSettings setString:@(NSDate.date.timeIntervalSince1970).stringValue
                        forKey:@"lastUpdateCheck"];
        LCTLog(@"auto check done: %@", summary);
        LCTSetUpdateBadge(items.count);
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
        LCTSaveStringSetSetting(@"notifiedUpdateKeys", currentKeys);
        if (!fresh.count) {
            LCTLog(@"auto check: %lu updates already notified, badge only",
                   (unsigned long)items.count);
            return;
        }
        items = fresh;
        BOOL autoDL = [LCTSettings boolForKey:@"autoDownloadUpdates" default:YES];
        if (!autoDL) {
            NSMutableArray *names = [NSMutableArray array];
            for (LCTUpdateItem *it in items)
                [names addObject:[NSString stringWithFormat:@"%@ %@ → %@", it.app.name, it.app.version, it.latestVersion]];
            LCTShowAlert(@"有 IPA 可更新", [names componentsJoinedByString:@"\n"]);
            return;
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
                        handler:^(UIAlertAction *_) { LCTHandOffInstall(r); }]];
                }
                [a addAction:[UIAlertAction actionWithTitle:@"稍后" style:UIAlertActionStyleCancel handler:nil]];
                UIViewController *top = LCTTopViewController();
                if (top) [top presentViewController:a animated:YES completion:nil];
                else LCTLog(@"no top VC to present update alert; badge only");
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
                completion:^(NSArray<LCTUpdateItem *> *items, NSString *summary) {
                lctChecking = NO;
                LCTLog(@"foreground rescan done: %@", summary);
                LCTSetUpdateBadge(items.count);
            }];
        }
    }];
    });
}
