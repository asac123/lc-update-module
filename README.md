# LC Update Module（LiveContainer 更新模组）

LiveContainer 全局模块：小胶囊入口，扫描已安装应用，对照你配置的软件源
（AltStore/SideStore JSON 源）和 GitHub Releases 检查更新，一键下载 IPA
并交接 LiveContainer 安装。只更新 IPA，不切换应用。

当前版本：**1.3.0**，适配新版 LiveContainer（nightly / 3.8.x，UIAddOns 加载）。

## 功能

- 扫描已装应用，对照软件源 + GitHub 绑定查新版，启动自动检查（可开关/设间隔）
- **批量更新**：可更新区第一行一键更新全部，点按先预览每个 App 的版本变化和更新日志摘要，确认后并行下载、逐个交接安装
- **更新日志预览**：列表每行显示日志首行摘要，点进详情看全文，英文日志自动翻译成中文（可切换原文/译文）
- **添加 App 到软件源**：填 GitHub `owner/repo` 或 IPA 直链提交；也可填 App 名/Bundle ID **自动搜 GitHub 仓库**，从候选列表（带星数）点选。提交接口 `addSourceEndpoint` 需自己配置（见下），未配置时存本地待提交队列并明确提示
- 新装 IPA 检测、已装应用列表核对（在源/不在源）、下载管理、更新历史
- 胶囊入口带网速显示；只在 LiveContainer 宿主界面工作，客程序内不触发
- 模组自更新（可选）：配置自己的 module.json 后可在线更新模组本身

## 安装（新版 LiveContainer）

1. 下载 Release 附件 `LCTweakTemplate-1.3.0.dylib`（裸 dylib，一步导入，不要解压）
2. 打开 LiveContainer → Tweaks（全局模块）→ 导入，选这个 dylib
3. 新版 LC 宿主注入模块放在 `Tweaks/UIAddOns`：导入后确认文件在 UIAddOns 里；若手动放文件，放进 UIAddOns，不要放 Tweaks 根目录（根目录新版不加载宿主模块）
4. 打开模块开关，点「签名」——**在 UIAddOns 这一层签名**，签名只覆盖当前文件夹层，子文件夹里的文件要单独签
5. 设置里「向 LiveContainer 加载模块」须开启
6. **完全退出 LiveContainer 再重开**（划掉后台），胶囊入口出现即加载成功

> 旧版 LC 全局模块只有一个条目时会跳过加载，需保留第二个条目；新版 TweakLoader 已无此要求，单个 dylib 放 Tweaks/UIAddOns 即可。

## 配置软件源（首次必做）

开源版**不内置任何软件源**。点胶囊进入更新页，打开「源 / GitHub 绑定」：

1. 「添加源 URL」填你的 AltStore/SideStore JSON 源，如 `https://example.com/apps.json`（可加多个，版本取最高）
2. 没有源的应用用「添加 GitHub 绑定」按 Bundle ID 绑定 `owner/repo`，直接对照 GitHub Releases
3. 模组自更新（可选）：「设置模组更新地址」填你托管的 module.json，留空不检查。格式：
   `{"version":"1.3.0","url":"https://example.com/LCTweakTemplate.dylib","notes":"更新说明"}`

## 更新 IPA / 批量更新 / 日志预览

- 单个更新：列表点 App → 看更新日志全文（自动翻译）→ 点更新，下载完交接 LC 安装确认
- 批量更新：可更新区第一行「批量更新」→ 预览弹窗逐个显示版本变化+日志摘要 → 确认后并行下载、逐个交接安装，安装确认逐个点
- 日志预览：列表副标题是日志首行摘要；详情页看全文，翻译分段显示、缓存复用
- 下载的 IPA 安装成功后自动清理；取消/失败保留文件可重试，不用重新下载

## 添加 App 到软件源

入口：更新页操作区「添加 App 到软件源」。

1. 直接填：GitHub `owner/repo` 或 IPA 直链，提交
2. 自动搜：填 App 名或 Bundle ID 点搜索，走 GitHub API 列 8 个候选（带星数），点选后提交。无 token 时 GitHub API 限流 60 次/小时，报 403 时稍后再试或手动填 `owner/repo`
3. 提交接口自己配：设置 `addSourceEndpoint` 填你自己的服务端地址（POST JSON `{type:"github"|"ipa", value, name}`，服务端负责解析最新 Release/IPA、写入你的源并同步）。**开源版不内置任何 endpoint**；未配置时提交存本地待提交队列并提示，不会假装成功
4. 加入源后，源同步检测到新版，模组列表里就会出现更新，可批量更新

## 常见问题

- **不加载/没胶囊**：文件放错位置（新版要 UIAddOns 不是根目录）、开关没开、「向 LiveContainer 加载模块」没开、没完全退出重开。逐个核
- **签名失败/缺签名**：在文件所在文件夹层点签名；签名只覆盖当前层。证书过期先在 SideStore/AltStore 续签 LC 本体
- **重启失效**：正常。模块靠 LC 注入，重启手机后打开 LC 即重新加载，不用重装；源和设置都在
- **查不到更新**：源地址填错/源挂了会明确报失败（不会假装无更新）；手动下拉刷新绕过缓存。版本带后缀（如 `-1`）已归一化比较
- **更新装完还显示有更新**：回前台稍等几秒自动重扫；还不行手动刷新列表
- **批量更新卡住**：逐个安装确认没点完；取消的那个保留下载文件，单独点可重试
- **搜 GitHub 报 403**：API 限流，等一小时或手动填仓库
- **客程序里弹出模块界面**：不应该发生，模块只在 LC 宿主工作；遇到请提 Issue 附 LC 版本和模块版本

## 编译

无需 Mac，Linux 上用 xtool Darwin SDK 交叉编译 arm64 iOS dylib：

```bash
./build.sh
```

- clang `-target arm64-apple-ios16.0`，ld64.lld，必须加 `-Wl,-platform_version,ios,16.0,27.1`
- 产物 `LCTweakTemplate.dylib` + `LCTweakTemplate.framework`
- 版本号单一来源 `Sources/LCTCore.h` 的 `LCT_VERSION`
- xtool 路径默认 `~/workspace/xtool`，按环境改 build.sh 顶部 `XT`

## 结构

- `Sources/LCTMain.m` — 入口
- `Sources/LCTCore.h/.m` — 日志、设置、UI 工具
- `Sources/LCTFloatingButton.m` — 胶囊入口
- `Sources/Modules/LCTUpdateModule.m` — 更新检查/下载/翻译/源管理/批量更新/添加源

## License

见 LICENSE。
