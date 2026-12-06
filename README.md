# 包子阅读 · iOS 自用版（BaozimhSelf）

**是什么**：完全独立的 iPhone 原生 App（SwiftUI），v1.1.0 起为多源架构（包子漫画 + 漫画蜂）。零广告、零内购、零激励视频、无 PC 依赖。

## v1.6.0 变更（2026-12-06）

UI 与功能移植：上一版只搬了「源」，这一版按开源阅读器的交互模型重做界面层（Aidoku 的阅读器/书架是 UIKit 实现，无法直接拷贝，按同一交互用 SwiftUI 重写）。

- **阅读器 v2**（新文件 `ReaderV2.swift`）
  - 左右翻页模式（`连续竖滑` / `左右翻页` 可切换），不再只有一路竖滑
  - 阅读方向 `从左到右` / `从右到左（日漫）`，RTL 由 layoutDirection 翻转实现
  - 底部页码 + 可拖动进度条，拖动直接跳页（连续模式用 ScrollViewReader 定位）
  - 双击任意页进入全屏缩放层（双指缩放 1–4 倍、双击放大/复位），用 UIScrollView 包装避免与翻页手势打架
  - 工具栏点按自动隐藏（可关），阅读时全屏看图
  - 独立「阅读设置」面板：翻页方式、阅读方向、页面间距、点击隐藏，全部持久化
- **详情页目录增强**：正序/倒序切换（最新在前）、已读章节打勾并置灰、顶部显示「已读 N」
- **书架增强**：横滑卡片 / 网格视图切换、排序（最近阅读 / 书名 / 添加顺序）、进度用橙色高亮
- **跨源搜索**（新文件 `GlobalSearchView.swift`）：一个关键词并发搜全部 6 个源，按源分组展示，有结果的源排前面，点封面直接进对应源的详情 —— 解决「单源搜不到书」的问题

## v1.5.0 变更（2026-12-06）

开源移植：源码来自 [suiyuran/aidoku-zh-sources](https://github.com/suiyuran/aidoku-zh-sources)（Aidoku 中文图源集，Rust 编写、持续维护），逐个实测后翻成 Swift 直连源，不引入任何第三方 App 依赖。

- **新增「漫客栈」源**：列表/搜索/详情/章节/阅读全部走官方 JSON API（comic.mkzcdn.com），无 HTML 解析；实测风起苍岚 796 话、章节页图可下载。阅读接口带上游客户端 sign。
- **新增「再漫画」源**：列表/搜索/详情/章节/阅读全 JSON API、无需签名；详情一次返回全书信息与全量章节（含话/卷/番外多分组自动合并）。实测图片直连可下载。
- **移除「野人漫画」**：上游已关站（aidoku-zh-sources 亦标记失效），实测首页仅 9 本、多书仅 1 话且封面缺失，保留文件不再注册。
- 现役源共 6 个：包子漫画 / 看漫画 / 极速漫画 / 咚漫 / 漫客栈 / 再漫画。
- 探测结论（记录在案，暂不接入）：漫画人移动 API 需 gsn 签名且上游密钥已轮换（返回「签名错误」）；G站漫画阅读接口返回 410；动漫狂/漫画DB/古风/嗨皮/Komiic/拷贝/巴卡/韩漫库 本站直连被断（Cloudflare/停放域名）。

## v1.4.1 变更（2026-12-06）

- **修复包子图床重试 bug**：v1.3.0 引入的「边缘域优先」两次尝试都打同一边缘域、原始域名从未尝试；现改为第 1 次走边缘域（实测更快）、第 2 次回原始域名兜底，消除部分图 404。
- **修复「一话只能看 1/3」**：包子把超长话拆成 section 0/1/2 多段，目录里同名话连排多条，旧版只加载被点的那一段。现阅读器自动把后续同名分页的图接成整话连续阅读，翻话时直接跳到下一话。
- **极速漫画 404 自愈**：1kkk 签名图 URL 带 t 参数、当日到期（如 2026-12-06 00:00），跨零点阅读整话图全 404。现阅读器监测到 ≥3 张 404 时自动绕缓存重拉本话拿新签名（包子源同样支持，cookie 失效场景一并受益）。

## v1.4.0 变更（2026-12-06）

- **移除漫画蜂**：上游全 IP 段被 ParkLogic 广告墙劫持，确认无解（真机/PC/真浏览器均被拦截）。
- **新源：咚漫 dongmanmanhua.cn**（WEBTOON 官方中文，全直连）：首页/搜索/详情/阅读页全服务端渲染，图床 cdn.dongmanmanhua.cn 无防盗链；注意网页端每本书仅开放部分免费话数。
- **看漫画章节修复**：PC/m 站章节 URL 已改版为纯数字格式 `/17745/1004.html`（旧正则强制要求 name-ts 带横杠格式，漏掉 580+ 章）；title 属性改在整个 `<a>` 标签上取；特殊页（最终话排行等）按链接名过滤；首页并入 `/api/getsortlist/` 热门榜 25 本。
- **极速漫画章节修复**：适配纯文本 chapteritem 模板（如坂本 DAYS 271 话）；两套模板解析合并、按话数序号排序；已下架/版权屏蔽的书（如海贼王）识别为 blocked，提示「已被上游下架或版权屏蔽」而非「解析失败」。
- 野人漫画 v1.3.1 已修封面协议相对地址归一化（真机封面刷不出属旧版问题）；「只有 1 话」的书经抽查多为真实短篇（App 正则抓全 140/58/166 话的书记录在案）。

## v1.3.0 变更（2026-12-06）

- **新源：极速漫画 1kkk.com**（全直连）：搜索 `/search?title=` 服务端渲染；详情页内嵌全量章节 `/ch{N}-{cid}/`；章节页 Dean Edwards packed JS 解包得 `newImgs` 全量签名图；图床 `*.cdndm5.com` 防盗链要求 Referer 为章节页 URL 且 CID 匹配（已在 imageReferer 动态构造）。
- **野人漫画修复**：首页解析放宽（title 属性缺失变体页兜底）+ `/comiclists/` 分类页二重兜底；boot 只验证可达性。
- **图片按顺序加载**：阅读器图片改串行 FIFO 单并发队列，严格按页序逐张出现（v1.2.0 三并发时大图会被小图超车导致跳图）；封面/缩略图另走 3 并发队列。预取窗口 6→10。
- **包子源提速**：图床 `*.bzcdn.net` 优先走 CDN 边缘改写域名（`-ogsm1-uspho.bzcdn.net`），失败再回原域名。
- 漫画百分百（manbaifen.com）未接入：全站 301 到 715g.com，章节页为 maccms 加密播放器壳站（图片不在静态 HTML、无 AJAX 接口可直连），暂放弃；gugu5 章节页 403。
- 现役五源：包子 / 野人 / 看漫画 / 极速 / 漫画蜂。

## 工作原理（关键设计）

1. **过反爬**：上游有 JS 挑战（`__gatekeeper`），App 启动时用内嵌 WKWebView 静默访问一次首页——真实浏览器引擎自动通过挑战 → 收割 clearance cookie → 同步给原生 URLSession。全程无感（首次启动多等 2~5 秒，cookie 会持续存在）。
2. **解析**：首页卡片/详情/章节/图片列表全部用已验证的正则解析（与 PC 版解析器同源）。
3. **图源直连**：`*.bzcdn.net` 证书有效，App 直接加载，不代理。
4. **防域名漂移**：内置 `cn.bzmgcn.com` / `cn.cnbzmg.com` 双线路探测，启动时自动选活线路；上游换域名改 `BZSource.swift` 里 `candidates` 两行即可。
5. **流畅**：图片内存缓存 + 章节前 6 张预加载，无广告 SDK 拖累（官方卡顿根源）。
6. **多源（v1.1.0）**：`ComicSource` 协议 + `SourceCenter` 源中心。漫画蜂（maofly.com）走页面级 `GateWebView` 抓取：URLSession 直连优先，遇 ParkLogic 广告墙回退 WebView 真实过门（广告链自动回拉 + 轮询 + cookie 同步）。

## 漫画蜂过门取证结论（2026-12-06）

- maofly.com 存活，但全站 HTML 被 ParkLogic 广告墙包裹：门页 JS POST 指纹到 `router.parklogic.com`，响应 100% 为广告跳转 URL（PC 宽带 IP 实测 15/15 + 桌面 Chromium 真实过门均被劫持，链尽头 pushub/tiktok/backtorr）。
- 路由决策疑似按 IP 段配置：**手机蜂窝网络可能与宽带不同**，真机过门值得一试。
- 过门失败时 App 如实显示"过门失败：广告墙持续拦截"，可在启动页一键切回包子源。
- 解析器为通用模板正则（防御式多级回退），首次真机过门后建议用黄金样张复核校准（取证脚本在 `逆向取证/tools/probe_maofly_*.py`）。

## 构建流程（Windows 无 Mac，走云构建）

### 第 1 步：推送代码到 GitHub

方式 A（推荐，我来推）：在本机装 GitHub CLI 并登录一次——
```
winget install GitHub.cli
gh auth login
```
然后在这个对话里说「推 iOS 工程」，我执行 git push。

方式 B（你自己推）：GitHub 网页新建仓库（Public，名字随意如 `baozimh-self`），然后：
```
cd <本目录>
git init && git add . && git commit -m init
git remote add origin https://github.com/<你的用户名>/baozimh-self.git
git push -u origin main
```

### 第 2 步：云构建出 ipa

推上去后 GitHub Actions 自动跑（`.github/workflows/build.yml`，macOS 14 runner + XcodeGen 生成工程 + xcodebuild 无签名构建）：
- 仓库页 → Actions → 等 3~6 分钟 → 点开最新一次运行 → 底部 **Artifacts** 下载 `BaozimhSelf-ipa`（zip，内含 `BaozimhSelf-unsigned.ipa`）

### 第 3 步：重签装机（7 天证书）

1. PC 装 **爱思助手**（或 Sideloadly）
2. 数据线连 iPhone → 爱思 → 应用游戏 → 正版应用 → 底部「签名功能」/ 自签
3. 用你的 Apple ID 对 `BaozimhSelf-unsigned.ipa` 签名 → 安装
4. 手机：设置 → 通用 → VPN与设备管理 → 信任你的开发者证书
5. **7 天后过期**：重开爱思重签一次即可（数据不丢）；用 SideStore 可自动续签

### 第 4 步：首次启动

打开 App → 看到「正在连接漫画源…」约 3~8 秒（过挑战）→ 进入首页（书架/搜索/最新上架）→ 任意漫画 → 开始阅读。

## 已知限制（诚实清单）

- 最新 1 话上游发占位假图 → App 内提示「本话网页端暂未开放」，看前一话无碍
- 上游若封 App 的 UA/挑战升级 → boot 会失败，需要我更新代码对策
- 代码未经 Xcode 实机编译验证（本机无 Mac）——**首次云构建可能报少量编译错**，把 Actions 的红色日志发我，我修（通常 1~2 轮内通过）

## 文件结构

```
BaozimhSelf/
├── project.yml                      # XcodeGen 工程定义
├── .github/workflows/build.yml      # 云构建（macOS runner）
└── BaozimhSelf/
    ├── BaozimhSelfApp.swift         # 入口 + 路由 + 启动页（含换源逃生门）
    ├── ComicSource.swift            # v1.1.0 多源架构：协议 + SourceCenter + 解析工具
    ├── BZSource.swift               # 包子源：挑战收割 cookie + URLSession 解析层
    ├── MaoflySource.swift           # 漫画蜂源：GateWebView 过广告墙 + 页面抓取解析
    ├── BZModels.swift               # 模型（带 source 字段）+ 书架/进度存储
    └── Views.swift                  # 首页（源菜单）/详情/阅读器 + 预加载
```
