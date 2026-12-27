<div align="center">

<img src="App/Assets.xcassets/BrandIcon.imageset/BrandIcon.png" width="112" height="112" alt="小浣熊阅读" />

# 小浣熊阅读

**搜书快一点，读书舒服一点。**

免费开源的 iOS / iPadOS 小说与电子书阅读器，兼容安卓「阅读（Legado）」书源

![iOS / iPadOS 15+](https://img.shields.io/badge/iOS%20%2F%20iPadOS-15%2B-315C50?style=flat-square)
![Swift / SwiftUI](https://img.shields.io/badge/Swift%20%2F%20SwiftUI-F05138?style=flat-square&logo=swift&logoColor=white)
[![TestFlight 公测安装](https://img.shields.io/badge/TestFlight-%E5%85%AC%E6%B5%8B%E5%AE%89%E8%A3%85-0D96F6?style=flat-square&logo=apple&logoColor=white)](https://testflight.apple.com/join/RSmhQ9Xn)
[![GPL v3](https://img.shields.io/badge/License-GPL%20v3-434d59?style=flat-square)](LICENSE)

[安装方法](#怎么安装到-iphone-和-ipad) · [主要功能](#平时拿它看什么) · [界面预览](#界面预览) · [常见问题](#常见问题) · [更新记录](CHANGELOG.md) · [English](README.en.md)

</div>

小浣熊阅读是给 iPhone 和 iPad 写的免费开源阅读器，无广告、没会员，基于原生 Swift / SwiftUI 开发。平时用来导书源看小说、读本地 TXT / EPUB 电子书、听书和播有声书、看漫画或者追 RSS 都很顺手。如果你之前在安卓上用「阅读（Legado / 开源阅读）」，或者在 iOS 上用过香色闺阁，换过来基本不用重新适应。

> **先说清楚**：小浣熊阅读只是一个阅读工具，**本身不提供、也不内置任何网络书源或在线书库**。看网文需要自己导入公开分享或自写的书源；如果只看本地 TXT / EPUB，装好就能直接导入阅读。

## 界面预览

<table>
  <tr>
    <td align="center"><a href="docs/images/bookshelf.png"><img src="docs/images/bookshelf.png" width="195" alt="小浣熊阅读书架界面" /></a><br /><sub>书架</sub></td>
    <td align="center"><a href="docs/images/search.png"><img src="docs/images/search.png" width="195" alt="小浣熊阅读多源搜书界面" /></a><br /><sub>多源搜书</sub></td>
    <td align="center"><a href="docs/images/reader.png"><img src="docs/images/reader.png" width="195" alt="小浣熊阅读日间纸色排版" /></a><br /><sub>日间阅读</sub></td>
    <td align="center"><a href="docs/images/reader-dark.png"><img src="docs/images/reader-dark.png" width="195" alt="小浣熊阅读夜间模式" /></a><br /><sub>夜间阅读</sub></td>
  </tr>
</table>

<details>
<summary>查看更多截图：书源管理、发现、阅读统计、我的、关于</summary>

<table>
  <tr>
    <td align="center"><a href="docs/images/sources.png"><img src="docs/images/sources.png" width="195" alt="小浣熊阅读书源管理" /></a><br /><sub>书源管理</sub></td>
    <td align="center"><a href="docs/images/explore.png"><img src="docs/images/explore.png" width="195" alt="小浣熊阅读发现页" /></a><br /><sub>发现</sub></td>
    <td align="center"><a href="docs/images/statistics.png"><img src="docs/images/statistics.png" width="195" alt="小浣熊阅读时长统计" /></a><br /><sub>阅读统计</sub></td>
    <td align="center"><a href="docs/images/profile.png"><img src="docs/images/profile.png" width="195" alt="小浣熊阅读我的页面" /></a><br /><sub>我的</sub></td>
  </tr>
</table>

点击任意截图可查看大图，演示书籍与正文均为自造示例数据。另附：[关于页面截图](docs/images/about.png)。

</details>

## 怎么安装到 iPhone 和 iPad

支持 **iOS / iPadOS 15.0 及以上**。没折腾过签名的话，直接用第一种方式最省事。

### 方式一：TestFlight 公测（推荐，不用自己签名）

**[点这里加入 TestFlight 公测安装](https://testflight.apple.com/join/RSmhQ9Xn)**

1. 先在 App Store 装上苹果官方的 [TestFlight](https://apps.apple.com/app/testflight/id899247664)。
2. 用同一台 iPhone 或 iPad 打开上面的公测链接，接受邀请并安装「小浣熊阅读」。
3. 以后有新版可以直接在 TestFlight 里一键更新。

### 方式二：SideStore / AltStore Classic（适合长期使用、自动收更新）

已经在用 SideStore 或 AltStore 的朋友，在客户端的 **Sources（源）** 里添加下面任意一个地址，就能直接安装并在发新版后刷新更新：

- 仓库应用源：`https://raw.githubusercontent.com/Aminark/legado-ios/main/docs/altstore.json`
- Release 固定源：`https://github.com/Aminark/legado-ios/releases/latest/download/source.json`

### 方式三：下载 IPA 自签 / 巨魔（TrollStore）安装

打开 [GitHub Releases](https://github.com/Aminark/legado-ios/releases)，展开最新版本的 **Assets**，下载 `.ipa` 结尾的文件（**注意别下成 `Source code`，那是源码包**），同页也附带了 `SHA256SUMS` 供校验。

- **巨魔安装**：支持 [TrollStore](https://github.com/opa334/TrollStore) 的设备可直接安装，系统要求以 TrollStore 说明为准。
- **自签安装**：可用自己常用的签名工具安装；免费 Apple ID 自签的有效期通常为 7 天，到期重新签名即可（见 [Apple 说明](https://developer.apple.com/help/account/basics/about-your-developer-account#enable-a-personal-team-in-xcode)）。
- **自己编译**：有 Mac 和 Xcode 的话也可以直接拉源码构建，步骤见[开发指南](docs/DEVELOPMENT.md)。

## 平时拿它看什么

### 导书源、搜小说、追更新

- **优先兼容安卓「阅读（Legado）」书源**：支持 JSON、本地文件、网址、二维码、`legado://` 链接和阅读口令导入，也能给书源分组、编辑、调试、填自定义登录表单以及批量测源。
- **搜书不干等**：多书源并发搜索，有结果就陆续显示；同一本书会自动合并多源，也能按来源数排序，重复搜过的词先出缓存。
- **追更和换源省心**：书架支持列表/网格布局、分组、智能筛选、书籍备注和长按换封面，也支持并发检查更新。正文加载失败时会自动帮你搜其他可用书源，先预览正文再决定换不换。
- 在书架右上角「更多」打开「显示未读章节数」，即可看到当前章之后还剩多少章。尚未打开的书显示总章数，目录未知时不显示。
- **支持本章评论与段评**：兼容提供评论规则的书源，看书时可以在章末或阅读菜单打开本章评论，支持段评卡片的书源也能直接在正文里点开看讨论。

> 实话实说：书源生态很杂，搜书快慢仍会受网络和目标站点本身影响。带复杂 JavaScript、登录态、验证码或 WebView 的规则在 iOS 上也难免有兼容差异，遇到不好用的书源欢迎带最小规则来提 Issue。

### 本地 TXT / EPUB 电子书、排版与划线笔记

- **纯本地也能当主力阅读器**：不导书源同样能用。TXT 支持自定义目录规则；EPUB 2/3 默认使用 Readium 引擎保留原书排版、插图、表格、多级目录和封面，想用来听书时也能随时切回纯文字模式。
- **顺手的阅读细节**：支持简繁转换（繁转简 / 简转繁）、本地自定义字体、分别给日间和夜间换背景图、配色随系统联动；提供仿真、覆盖、滑动翻页和上下滚动，支持音量键、外接键盘与蓝牙手柄翻页，也适配了 iPad 和双页、折叠分屏阅读。
- **正文划线、批注与一键净化**：长按正文可以多色划线、写批注、查词、搜本书、选段朗读或生成金句图；看到烦人的广告段落，划选一下就能直接新建净化规则。所有书签和划线笔记支持搜索，也能导出为 Markdown 或 JSON。
- **阅读热力图与时间轴**：自动记录每天的阅读时长，在统计页里可以看到阅读热力图、连续阅读天数和阅读时间轴。

### 听书、离线语音、多人朗读与有声书

- **四种文字听书方式**：系统自带语音、微软 Edge 在线朗读（内置 14 种中文音色）、**离线中文语音**（MeloTTS 或多音色语音包，支持后台连播），以及自定义 HTTP TTS 引擎。
- **多人朗读（按角色分音色）**：看对话多的小说时，可以自动区分旁白和书中不同人物，分别配不同声音，听起来没那么催眠；哪句角色认错了也能直接点一下纠正。
- **有声书源直接播放**：兼容有声书源，支持顺序播放、列表循环、单章循环、随机播放、倍速调节、跳过片头片尾和 LRC 字幕显示，锁屏后在后台自动切下一章。

### 漫画、离线缓存与 RSS

- **看漫画**：兼容阅读漫画书源，支持条漫滚动、左右翻页和日漫（从右到左）三种阅读模式，支持自动翻页和键盘/手柄翻页，单张图加载失败可以单独点重试，详细兼容说明见[漫画阅读文档](docs/COMIC_READER.md)。
- **离线看**：在线文字书和漫画都支持下载接下来 10 章或整本缓存，缺图可以单独补齐。
- **RSS 订阅**：内置 RSS 订阅源管理与文章阅读，想看资讯或博客也能放在一起。

### 从安卓「阅读」迁过来 / 换机备份

- **直接导入安卓阅读备份**：在「我的 → 其他设置 → 导入阅读备份」里直接导入安卓「阅读」导出的 ZIP 备份。
- **自动备份**：在「我的 → 其他设置 → 自动备份 → 存储位置」选择 WebDAV 或 iCloud Drive，可查看历史版本、预览合并恢复，并同步书架内在线文字书的单本阅读进度。支持应用专属目录的版本默认使用「iCloud Drive/Legado」。若提示选择文件夹，请在各设备选择同一个私人目录。与安卓「阅读」同步请选 WebDAV。
- **本机完整打包备份**：在「我的 → 其他设置 → 本机书库备份」导出整套书库，连本地 TXT / EPUB 文件也能一并带走。
- **换机带走阅读外观**。在本机导出或自动备份里打开「包含阅读外观和背景图」，再创建备份。新设备预览时勾选「恢复阅读外观和背景图」，然后确认合并。字号、间距、页眉页脚、配色和日夜背景图会一起恢复。两个开关默认关闭，自定义字体文件需另行导入。含外观的备份需要支持此功能的版本才能打开。

<details>
<summary>进阶玩法：常用入口、离线语音包、多人朗读与书评规则说明</summary>

- **导入本地书**：书架右上角「更多 → 本地书」，或「我的 → 文件管理 → 导入 TXT / EPUB」，也可以直接从其他 App 把 TXT 或书源 JSON 分享给小浣熊阅读。
- **EPUB 切换排版 / 听书模式**：默认走原书排版；如果想默认用文字模式方便听书，去「我的 → 阅读设置 → 默认 EPUB 阅读模式」改一下，阅读页的「更多」菜单里也可以临时切换。
- **离线多音色**可在朗读设置中下载 LL（5 种）、Fanchen C（187 种）或 Theresa（804 种）。每包约 148–151 MB，可试听、切换编号、设为全局或本书引擎。在多人朗读中选择角色的「离线」音源可单独指定编号。为减少内存占用，同一时间只保留一个模型，频繁跨包切换会增加等待时间。
- **下载 MeloTTS 离线语音**：在阅读页「设置 → 朗读」里下载约 75 MB 的语音模型，校验完成后切到「离线中文语音（MeloTTS）」就能断网朗读。
- **开启多人朗读**：在文字阅读页打开「设置 → 朗读 → 多人朗读」，可先听示例再打开开关。在「角色与音色」里可以给角色设别名（合并同一人的不同称呼）、调音调区分角色；在「本章台词」里可以试听和纠正单句归属，支持的设备上还可以用本机模型给未识别对白提供建议。使用自定义 HTTP TTS 时可用 `{{speakVoice}}` 传入角色声音 ID。
- **关闭自动找源**：如果不想在正文加载失败时自动搜源，可以在阅读设置中关闭「本章加载失败时自动查找其他书源」。
- **音量键翻页与配色联动**：文字阅读设置里可开「音量键翻页」（减音量向后翻，加音量回上一页）和「阅读配色与应用联动」。
- **评论规则适配**：支持通过 `ruleReview` 解析当前章评论，配置示例见[开发指南 · 本章评论](docs/DEVELOPMENT.md#本章评论)。

</details>

## 常见问题

**装好以后书架是空的，书源去哪里找？**

软件本身不自带书源和书城，需要自己去网上搜公开分享的「阅读（Legado）书源」（一般是一个网址、JSON 文本、文件、二维码或阅读口令），然后在 App 里进「我的 → 书源管理」导入。导入后回到书架点右上角放大镜就能搜书了。

**我之前一直用安卓「阅读（Legado）」，书源和进度能迁过来吗？**

可以。先在安卓「阅读」里做一次备份（ZIP），传到 iPhone 后进「我的 → 其他设置 → 导入阅读备份」导入就行；如果你平时用坚果云之类的 WebDAV 同步，在小浣熊阅读里填好同样的 WebDAV 配置，也能同步书架里在线书的阅读进度。

**我只想看自己下载的 TXT / EPUB 电子书，一定要找书源吗？**

不需要。不导入任何书源也能直接当本地电子书阅读器用，在「文件」App 里把 TXT 或 EPUB 分享给小浣熊阅读，或者在书架右上角直接导入就行。

**离线听书费流量吗？锁屏后能一直放吗？**

用系统语音或者下载好离线语音包之后，朗读完全在手机本地合成，不走流量、断网也能听，读完一章会在后台自动接下一章。如果用的是微软 Edge 在线声音或自定义 HTTP 语音，则会把正文发给对应服务来合成。

**TestFlight 满了或者想长期稳定用怎么办？**

可以在 GitHub Releases 下载未签名 `.ipa`，配合 SideStore / AltStore 添加应用源，或者在支持巨魔（TrollStore）的设备上直接安装。SideStore / AltStore 添加一次应用源后，以后发新版点刷新就能直接升级。

**这个软件收费吗？以后会加广告吗？**

不收费、没广告、没会员，也没有盈利计划。本身就是给自己日常看书顺手写的，开源出来给有同样需求的朋友一起用。

## 为什么写这个软件

我之前在 iPhone 上一直用香色闺阁看书，用得也挺习惯。但时间一长，搜书时转圈等待一直让我挺难受的，后来能用的书源也越来越少，就干脆自己动手折腾一个。

最开始的想法很简单：搜书快一点，导书源方便一点，找到书以后能舒舒服服看下去。

后来就这样边写边用、缺什么补什么，慢慢长成了现在的小浣熊阅读。想着可能还有不少朋友有同样的需求，就把它开源出来了，欢迎一起用、一起折腾。

## 书源与内容说明

小浣熊阅读仅提供书源解析、书籍管理与阅读功能，不提供、内置或分发任何网络书源。在线书籍正文、封面、简介与订阅内容均来自书源对应的第三方站点，版权归原作者及合法权利人所有。

请自行核实书源和内容来源，在获得授权或法律允许的范围内使用，遵守来源网站规则，支持正版阅读。

## 反馈、参与与许可

- **问题反馈与建议**：欢迎提交 [GitHub Issues](https://github.com/Aminark/legado-ios/issues)。反馈时顺手带上 App 版本、iOS 版本、机型和复现步骤；如果是书源兼容问题，尽量提供脱敏后的最小规则（记得去掉账号、Cookie 和 Token）。
- **参与贡献**：欢迎提 PR 修 Bug、补书源兼容用例或改文档，详见[贡献指南](CONTRIBUTING.md)与[开发指南](docs/DEVELOPMENT.md)。
- **开源许可**：采用 **GNU GPL v3** 许可（详见 [LICENSE](LICENSE)），第三方组件声明见 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。
- **社区交流**：[LINUX DO](https://linux.do/) —— 本项目的日常交流与反馈也常发布在这里，欢迎来聊。
