# LC Update Module（LiveContainer 更新模组）

一个 LiveContainer 全局模块（tweak dylib/framework）：小胶囊入口，扫描已安装应用，
对照你配置的软件源（AltStore/SideStore JSON 源）和 GitHub Releases 检查更新，
一键下载 IPA 并交接 LiveContainer 安装。

## 功能

- 扫描已装应用，对照软件源 + GitHub 绑定查新版，启动自动检查（可开关/设间隔）
- 更新日志查看，英文日志自动翻译成中文（微软翻译优先，Google/MyMemory 备用，可切换原文/译文）
- 一键更新全部、下载管理、更新历史
- 新装 IPA 检测：发现未入源的应用可一键加源/绑 GitHub 仓库
- 已装应用列表核对（在源/不在源）
- 胶囊入口带网速显示；客程序内不触发，只在 LiveContainer 宿主界面工作
- 模组自更新（可选）：配置自己的 module.json 后可在线更新模组本身

## 配置软件源（首次必做）

开源版**不内置任何软件源**。安装后点胶囊进入更新页，打开「源 / GitHub 绑定」：

1. 「添加源 URL」填入你的 AltStore/SideStore JSON 源地址，如 `https://example.com/apps.json`（可添加多个，版本取最高）
2. 没有源的应用可用「添加 GitHub 绑定」按 Bundle ID 绑定 `owner/repo`，直接对照 GitHub Releases
3. 模组自更新（可选）：「设置模组更新地址」填入你托管的 module.json 地址，留空则不检查。格式：
   `{"version":"1.2.9","url":"https://example.com/LCTweakTemplate.dylib","notes":"更新说明"}`

## 安装

1. 把 `LCTweakTemplate.framework`（或 .dylib）导入 LiveContainer 的全局模块（Tweaks）
2. 打开模块开关，点签名，然后**完全退出 LiveContainer 再重开**
3. 设置里「向 LiveContainer 加载模块」须开启

> **坑**：全局模块里只有一个条目时 LiveContainer 会跳过加载（TweakLoader 自己占一个，
> 总数 ≤1 时不加载）。用 .framework 形态导入是一个目录条目，加上 TweakLoader 共 2 个即可生效；
> 若用裸 .dylib 导入，需再保留任意第二个模块条目凑数。两种形态都要开开关 + 点签名 + 完全退出重开。

## 编译

无需 Mac，用 xtool 的 Darwin SDK 在 Linux 上交叉编译 arm64 iOS dylib：

```bash
./build.sh
```

要点（build.sh 已处理）：

- clang `-target arm64-apple-ios16.0` + Darwin SDK，链接器用 ld64.lld
- **必须加** `-Wl,-platform_version,ios,16.0,27.1`，否则产物在新系统上加载异常
- 产物 `LCTweakTemplate.dylib`，并打包成 `LCTweakTemplate.framework` + zip
- 版本号单一来源：`Sources/LCTCore.h` 的 `LCT_VERSION`，build.sh 同步进 Info.plist
- xtool 路径默认 `~/workspace/xtool`，按你的环境改 build.sh 顶部的 `XT`

## 结构

- `Sources/LCTMain.m` — 入口
- `Sources/LCTCore.h/.m` — 日志、设置、UI 工具
- `Sources/LCTFloatingButton.m` — 胶囊入口
- `Sources/Modules/LCTUpdateModule.m` — 更新检查/下载/翻译/源管理全部逻辑

## License

MIT，见 [LICENSE](LICENSE)。选 MIT 是为了让社区能自由使用、修改和分发（含闭源衍生），
降低 LiveContainer 用户的接入门槛；如需更强的回馈约束可自行换 AGPL。

## FAQ

**装了没反应、胶囊不出现？**
先查三件事：全局模块开关开了吗、点签名了吗、完全退出 LiveContainer 重开了吗。再查第二条目坑（见安装一节）：全局模块只有一个条目时会被跳过加载。另外设置里「向 LiveContainer 加载模块」必须开启，客程序（被 LiveContainer 打开的应用）内不会触发，只在宿主界面工作。

**为什么查不到更新？**
开源版不内置软件源。先在「源 / GitHub 绑定」添加你的 AltStore/SideStore JSON 源 URL，或按 Bundle ID 绑定 GitHub 仓库。源里应用的 bundleIdentifier 必须与已装应用一致，否则匹配不上。

**更新日志翻译失败？**
翻译顺序为微软翻译 → Google（超时重试）→ MyMemory，任一成功即显示；全部失败时回退显示原文，可在原文/译文间切换。网络不通或接口限流时稍后再试，已翻译结果会缓存。

**下载后能静默安装吗？**
不能。模组下载 IPA 后交接 LiveContainer 安装，需要你确认，这是系统与 LiveContainer 的限制。

**模组自更新怎么开？**
「设置模组更新地址」填入你自己托管的 module.json 地址（格式见配置一节），留空则不检查自更新。更新后同样需要点签名并完全退出重开。

## 致谢

感谢 LiveContainer 社区与所有开源侧载工具作者。本项目为通用框架，不内置任何软件源与个人配置。
