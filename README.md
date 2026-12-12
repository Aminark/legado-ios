<div align="center">

<img src="App/Assets.xcassets/BrandIcon.imageset/BrandIcon.png" width="128" height="128" alt="小浣熊阅读" />

# 小浣熊阅读

**搜书快一点，读书舒服一点。**

一款优先兼容阅读书源的 iOS 阅读器

![iOS 15+](https://img.shields.io/badge/iOS-15%2B-315C50)
![Swift](https://img.shields.io/badge/Swift-F05138?logo=swift&logoColor=white)
[![GPL v3](https://img.shields.io/badge/License-GPL%20v3-blue)](LICENSE)
[![TestFlight 公测](https://img.shields.io/badge/TestFlight-Beta-0D96F6?logo=apple&logoColor=white)](https://testflight.apple.com/join/RSmhQ9Xn)

[下载安装](#下载安装) · [主要功能](#主要功能) · [应用截图](#应用截图) · [书源说明](#书源说明) · [问题反馈](https://github.com/Aminark/legado-ios/issues)

</div>

小浣熊阅读是一款 iOS 阅读器，由 [Aminark](https://github.com/Aminark) 维护，优先兼容阅读书源。希望从导入书源、搜索书籍到打开阅读，都能方便、顺手一些。

项目仍在边用边改，书源兼容和阅读体验会继续完善。

**小浣熊阅读不提供书源或在线书库。** 书源需由用户自行从网络公开分享获取，或自行编写后导入；也可以直接阅读本地 TXT / EPUB。

## 下载安装

支持 **iOS / iPadOS 15.0 及以上**。

### TestFlight 公测（推荐）

**[点击加入小浣熊阅读 TestFlight 公测](https://testflight.apple.com/join/RSmhQ9Xn)**

1. 在 iPhone 或 iPad 上安装 Apple 官方的 [TestFlight](https://apps.apple.com/app/testflight/id899247664)。
2. 使用同一台设备打开上方公测链接，按页面提示接受邀请并安装「小浣熊阅读」。
3. 后续可在 TestFlight 中获取测试版更新，也欢迎通过 TestFlight 或 [GitHub Issues](https://github.com/Aminark/legado-ios/issues) 反馈问题。

通过 TestFlight 安装无需自行签名。

### SideStore 与 AltStore Classic

在客户端的「Sources（源）」中添加[小浣熊阅读应用源](https://raw.githubusercontent.com/Aminark/legado-ios/main/docs/altstore.json)，即可安装应用并在发布新版后刷新更新。也可以复制 [Release 的固定订阅地址](https://github.com/Aminark/legado-ios/releases/latest/download/source.json) 添加。

### IPA 与源码安装

**IPA 下载见 [GitHub Releases](https://github.com/Aminark/legado-ios/releases)，需要自行签名安装。** 请下载附件中的 `.ipa` 文件；`Source code` 是源码压缩包。

- **自行签名安装**：使用自己的签名工具安装 IPA。免费 Apple 账号自签的描述文件有效期通常为 7 天，到期需要重新签名安装，见 [Apple 说明](https://developer.apple.com/help/account/basics/about-your-developer-account#enable-a-personal-team-in-xcode)。
- **巨魔安装**：已支持 [TrollStore](https://github.com/opa334/TrollStore) 的设备可自行尝试安装，具体系统兼容范围以 TrollStore 项目说明为准。
- **源码构建**：有 macOS 和 Xcode 的朋友也可以自行编译，见 [开发指南](docs/DEVELOPMENT.md)。

这个项目主要是自己使用和分享，没有盈利计划。

## 主要功能

| 功能 | 说明 |
| --- | --- |
| 阅读书源 | 支持 JSON、文件、URL 和二维码导入，以及书源分组、编辑、调试和自定义登录表单。批量测源优先使用书源测试词，可选中书源继续检查目录和正文 |
| 快速搜书 | 多书源并发搜索，结果陆续展示；重复搜索可先显示有效缓存，同书多源合并 |
| 书库备份 | 在「我的 → 其他设置 → 本机书库备份」导出或合并恢复，可携带本地 TXT / EPUB。安卓阅读 ZIP 使用同页的「导入阅读备份」。 |
| 书架管理 | 列表、网格、分组、并发追更和换源。已入架的在线文字书可用 WebDAV 与安卓阅读同步单本进度 |
| 阅读排版 | 字号、间距、边距、日夜主题、滚动与分页阅读、目录和书签 |
| 本章评论 | 点击章末或阅读菜单中的「本章评论」查看书源提供的评论。支持分页和重试，有评论网页的书源可直接在应用内打开。支持段评卡片的书源还可以在正文中点按卡片查看讨论 |
| 本地 TXT / EPUB | TXT 自定义目录规则；EPUB 2/3 原书排版、封面、内嵌图表、目录与续读 |
| 语音朗读 | 系统朗读、微软 Edge 在线语音、MeloTTS 离线中文语音、自定义 HTTP TTS，支持分角色朗读和断流重连 |
| 阅读工具 | 跳回查阅前的阅读位置、查看本章净化改动、按书停用规则、阅读记录和时长统计 |
| 离线阅读 | 在线文字书和漫画可下载接下来 10 章或全书，缺失的图片可单独补齐 |
| RSS 订阅 | 订阅源管理与内容阅读 |

搜书速度是我比较在意的部分，目前做了并发调度、有效书源优先和结果缓存等优化。实际体验仍会受到网络和书源网站响应的影响。

兼容阅读书源不代表所有书源都能直接使用。复杂 JavaScript、登录、验证码和 WebView 规则仍可能存在平台差异，遇到问题欢迎反馈。

起点和番茄的书源可以通过 `ruleReview` 提供当前章的评论。如果书源只提供可识别的官方章节地址，评论面板会给出该章的官方入口。番茄的「章末讨论」需在番茄 App 的对应章节查看。书源配置示例见[开发指南](docs/DEVELOPMENT.md#本章评论)。

## 应用截图

<table>
  <tr>
    <td align="center"><strong>书架</strong><br /><a href="docs/images/bookshelf.png"><img src="docs/images/bookshelf.png" width="230" alt="小浣熊阅读书架" /></a></td>
    <td align="center"><strong>搜书</strong><br /><a href="docs/images/search.png"><img src="docs/images/search.png" width="230" alt="小浣熊阅读搜索结果与缓存展示" /></a></td>
    <td align="center"><strong>书源管理</strong><br /><a href="docs/images/sources.png"><img src="docs/images/sources.png" width="230" alt="小浣熊阅读书源管理" /></a></td>
  </tr>
  <tr>
    <td align="center"><strong>日间阅读</strong><br /><a href="docs/images/reader.png"><img src="docs/images/reader.png" width="230" alt="小浣熊阅读纸色主题" /></a></td>
    <td align="center"><strong>夜间阅读</strong><br /><a href="docs/images/reader-dark.png"><img src="docs/images/reader-dark.png" width="230" alt="小浣熊阅读夜间主题" /></a></td>
    <td align="center"><strong>我的</strong><br /><a href="docs/images/profile.png"><img src="docs/images/profile.png" width="230" alt="小浣熊阅读个人中心" /></a></td>
  </tr>
</table>

<details>
<summary>查看更多截图：发现、阅读统计、关于</summary>

<table>
  <tr>
    <td align="center"><strong>发现</strong><br /><a href="docs/images/explore.png"><img src="docs/images/explore.png" width="230" alt="小浣熊阅读发现页面" /></a></td>
    <td align="center"><strong>阅读统计</strong><br /><a href="docs/images/statistics.png"><img src="docs/images/statistics.png" width="230" alt="小浣熊阅读统计页面" /></a></td>
    <td align="center"><strong>关于</strong><br /><a href="docs/images/about.png"><img src="docs/images/about.png" width="230" alt="小浣熊阅读关于页面" /></a></td>
  </tr>
</table>

</details>

截图使用演示书籍、书源和正文，点击可查看大图。

## 开始使用

1. 自行准备你有权使用的阅读书源，安装后进入「我的 → 书源管理」导入。
2. 在书架点击搜索，输入书名或作者，打开书籍详情后开始阅读。
3. 将书籍加入书架，方便下次继续阅读；也可以从书架直接导入本地 TXT 或 EPUB。

4. 在阅读页调整排版、主题、书签和朗读设置。文字阅读设置里可开启音量键翻页，减音量向后读，加音量回到上一页。开启「阅读配色与应用联动」可让阅读页跟随应用切换日夜配色。

EPUB 导入入口：书架 → 更多 → 本地书，或「我的 → 文件管理 → 导入 TXT / EPUB」。自 v0.1.13 起使用 Readium 显示无 DRM EPUB 2/3，保留原书 XHTML、CSS、SVG 封面、内嵌插图和表格，支持目录、书签、翻页／滚动、主题与字号设置，并保存原排版阅读位置。已导入但缺封面的书会自动尝试补回封面。

EPUB 默认使用原书排版。习惯朗读的读者可以在「我的 → 阅读设置 → 默认 EPUB 阅读模式」选择「文字阅读与朗读」。阅读时也可以在「更多」菜单切换模式，这次选择只对当前阅读生效。

在阅读页的朗读设置中下载 MeloTTS 语音模型（约 75 MB）。下载并校验完成后，可在全局或本书朗读引擎中选择「离线中文语音（MeloTTS）」，朗读在设备上合成。

应用支持 `legado://` 规则导入链接。来源网站改版或停止服务时，书源规则可能需要更新。

### 多人朗读

在文字阅读页打开「设置 → 朗读 → 多人朗读」，可先听一段示例，再打开书名旁的开关，回到正文点「朗读」。默认在本机识别整章，按旁白、人物和未识别对白分别配音。同一句对白跨页时会保持说话人。

- 在「角色与音色」里点人名，选择音源并试听。试听不会改变已选音色。角色较多时，可以按姓名或别名搜索。例如把「阿秋」设为「林秋」的别名，两种称呼就会共用一个声音。系统中文声音较少时，可以调节音调来区分角色。
- 在「本章台词」点播放键可试听单句，点角色名可纠正归属，也可以只看未识别的对白。朗读中点播放器上的角色名，可以直接修改刚才读到的台词。角色设置按书保存在本机，单句修改保留最近编辑过的 100 章，正文变化后不套用旧位置。
- 当设备支持中文本机模型且模型可用时，可在「本章台词」请求建议。每次最多分析 24 句有角色线索的未识别对白，逐句采纳后生效。
- 使用 Edge 或自定义在线语音时，相应台词会发送到所选服务。自定义 HTTP 引擎可用 `{{speakVoice}}` 读取角色的声音 ID。临时断流最多重试 3 次，恢复时尽量接着上次的位置播放。多人模式下，某个音色不可用时会临时用系统声音读完该句。

### 追更和换源

书架追更最多同时检查 4 本，遵守各书源的并发限制，检查过程中可以看进度或停止。在线书籍加载正文失败时，默认用书名搜索已启用的同类型书源。找到可读的同章后，先预览再确认换源。可在阅读设置中关闭「本章加载失败时自动查找其他书源」。

## 书源说明

小浣熊阅读仅提供书源解析、书籍管理和阅读功能，**不提供、内置或分发网络书源**。用户使用的书源来自网络公开分享，或由用户自行编写、导入。

在线书籍正文、封面、简介及订阅内容由书源对应的第三方网站提供，版权归原作者或合法权利人所有。网络公开分享、书源可导入或内容可访问，不代表已获得内容授权。

请自行核实书源和内容的来源，在获得授权或法律允许的范围内使用，遵守来源网站的使用规则，支持正版阅读。第三方网站或书源失效时，需要更新规则或更换来源。

## 为什么做这个

我之前一直用香色闺阁看书，也用得挺习惯。不过在自己的使用过程中，搜书等待时间一直让我比较难受。后来能用的书源越来越少，就想着干脆自己折腾一个。

最开始只是打算自己用：搜书快一点，导入书源方便一点，找到书以后能舒舒服服地看下去。

后来就这样边写边用、缺什么补什么，慢慢成了现在的小浣熊阅读。既然可能还有朋友有同样的需求，就把它开源出来，欢迎一起折腾。

## 反馈与贡献

遇到问题或有功能建议，欢迎提交 [Issue](https://github.com/Aminark/legado-ios/issues)。反馈时请附上应用版本、系统版本、设备和复现步骤；书源问题尽量提供最小规则。

请先去掉日志和规则中的账号、Cookie、Token 等个人信息。欢迎提交代码、兼容用例和文档改进，具体见 [贡献指南](CONTRIBUTING.md)。

## 开源许可

本项目采用 **GNU GPL v3**，详见 [LICENSE](LICENSE)。

第三方材料的版权与许可见 [第三方声明](THIRD_PARTY_NOTICES.md)。

请遵守书源网站的使用规则和内容授权，支持正版阅读。

## 友情链接

[LINUX DO](https://linux.do/) —— 真诚分享、友好讨论的技术社区，本项目的交流与反馈也发布于此
