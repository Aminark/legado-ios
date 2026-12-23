# 开发与验证

## 环境

- macOS；支持 Swift 6 的 Xcode，当前开发环境为 Xcode 26.1。
- App 最低 iOS 15.0；核心包也可在 macOS 14+ 测试。
- Swift Package Manager 依赖由 `Package.resolved` 锁定，初次解析需要网络。
- 运行脚本需 Python 3 和 `rg`（ripgrep）。

在独立仓库根目录打开 `Legado.xcodeproj`，选择 `Legado` Scheme。真机运行需要自行设置签名团队；请勿将证书或描述文件提交到仓库。

## iCloud Drive 自动目录

默认构建兼容无 iCloud 权限的签名，用户可通过系统目录选择器授权。需要让 TestFlight 用户直接使用「iCloud Drive/Legado」时，发布团队应为 App ID 启用 iCloud Documents，在开发者账户关联容器 `iCloud.com.epiboly.legado`，并为归档构建设置 `LEGADO_CLOUD_ENTITLEMENTS=App/LegadoCloud.entitlements`。确认签名描述文件包含对应权限。若使用其他容器，请同步调整 entitlements、Info.plist 中的 NSUbiquitousContainers 和 DriveFolder.containerID。

首次选择 iCloud Drive 时，应用检查容器是否可用。系统将容器内的 `Documents` 显示为 Legado，备份和进度分别位于其下的 `LegadoBackups` 和 `bookProgress`。首次写入后在「文件」中确认。已授权的自选目录继续使用，原文件不会自动迁移。自动目录暂时不可用时会报告错误，避免静默写到其他位置。

## 阅读外观备份

本机和自动备份共用 `LibraryBackupArchive`。关闭「包含阅读外观和背景图」时继续写入版本 1。开启后写入版本 2，`snapshot.preferences` 保存允许迁移的排版及配色，`backgrounds/` 只接受内置预设的日间和夜间 JPEG，每张最多 16 MiB。外观与本地电子书的开关独立。旧版应用无法打开版本 2 的备份。

恢复时先校验附件，再由用户在该份备份的预览中选择是否恢复外观。勾选后先检查配色并准备背景图，书库合并成功后才替换对应的本机设置。自定义字体路径、设备亮度、云备份配置和文件夹授权均不迁移。

## 代码结构

| 路径 | 用途 |
| --- | --- |
| `App/` | SwiftUI 页面、UIKit 阅读器、应用入口与资源 |
| `Sources/LegadoCore/` | 书源、规则引擎、网络、持久化、搜索、阅读及 RSS 等核心逻辑 |
| `Tests/LegadoCoreTests/` | 核心行为与书源兼容测试 |
| `Tests/LegadoAppModelsTests/` | 页面模型回归 |
| `Tests/LegadoReaderTests/` | iOS 阅读器与网页桥接测试 |
| `Tests/LegadoReaderUITests/` | 模拟器 UI 与阅读链路测试 |
| `App/Resources/` | 默认 TXT 目录规则、HTTP TTS 配置和第三方许可证 |
| `scripts/` | 自检与源码导出 |

## 本章评论

在书源编辑器的「评论」里填写当前章的评论地址和解析规则。下例适用于评论接口返回 `{"comments":[{"id":"c1","author":"读者","body":"留言"}],"next":"/comments?p=2"}` 的书源。

```json
{
  "ruleReview": {
    "reviewUrl": "{{chapter.url}}/comments",
    "reviewList": "$.comments",
    "idRule": "$.id",
    "authorRule": "$.author",
    "contentRule": "$.body",
    "nextReviewUrl": "$.next"
  }
}
```

`reviewList` 在整个响应上执行，`contentRule`、`idRule`、`authorRule`、`avatarRule` 和 `postTimeRule` 在每一条评论内执行。接口返回空数组时，阅读器显示「本章暂无评论」。末页可省略 `next` 或返回 `null`。只有用户点「加载更多」时才请求下一页，翻页链接须与评论接口同源。

地址模板可使用 `{{chapter.url}}` 和书源已保存的书籍、章节变量。识别到起点或番茄的官方章节链接时，可用 `{{reviewChapterId}}` 取得原始字符串章号。起点章节路径含书号，番茄可从官方书籍详情地址取得书号，均可用 `{{reviewBookId}}` 引用。单独提供 `reviewUrl` 时，阅读器可在应用内打开普通 HTTP(S) 评论网页，网页可使用浏览器自身的登录会话。

## 验证命令

```sh
swift test --disable-sandbox
xcodebuild -project Legado.xcodeproj -scheme Legado \
  -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath DerivedData CODE_SIGNING_ALLOWED=NO build
```

完整本地自检：

```sh
sh scripts/self-check.sh
```

首次运行可先在 Xcode 解析包；自检的 App 构建阶段固定使用已解析依赖。可用 `LEGADO_DERIVED_DATA_PATH` 和 `LEGADO_SOURCE_PACKAGES_PATH` 指定已有缓存。

阅读器测试在 Xcode 选择 `LegadoReaderTests` / `LegadoReaderUITests` Scheme 和具体模拟器运行。联网书源测试需要显式配置对应环境变量，默认核心回归主要采用自造响应，不能将其通过解读为所有线上书源均可用。

书源、本地 TXT / EPUB 和阅读字体的文件选择回归需要先在已启动的测试模拟器中准备文件共享应用（将下方 UUID 换成实际值）：

```sh
LEGADO_TEST_DEVICE="模拟器 UUID"
sh scripts/prepare-source-import-fixture.sh "$LEGADO_TEST_DEVICE"
xcodebuild -project Legado.xcodeproj -scheme LegadoReaderUITests \
  -destination "platform=iOS Simulator,id=$LEGADO_TEST_DEVICE" \
  -only-testing:LegadoReaderUITests/ReaderScrollGestureTests/testFontPickerInstallsSelectedTrueTypeFile \
  -only-testing:LegadoReaderUITests/ReaderScrollGestureTests/testLocalLibraryBackupCanExportAndRestoreFromFiles \
  -only-testing:LegadoReaderUITests/RuleEditorUITests/testJSONFilePickerOffersOpenAndImportsSelectedFiles \
  -only-testing:LegadoReaderUITests/RuleEditorUITests/testBookshelfFilePickerImportsTXTAndEPUBAndDisablesJSON \
  -only-testing:LegadoReaderUITests/RuleEditorUITests/testFileManagementFilePickerImportsTXTAndEPUBAndDisablesJSON \
  -collect-test-diagnostics never CODE_SIGNING_ALLOWED=NO test
```

独立测试应用提供 JSON 书源、TXT / EPUB 小说样本，以及从本机 macOS 复制的测试用 TTF 字体。此回归检查取消后重新打开、书源 JSON 多选、本地 TXT / EPUB 可选且 JSON 不可选、导入确认、最终保存、EPUB 正文、插图与目录跳转。

测试夹具仅在内容变化时原位写入文件，保持文件标识稳定。iOS 26 模拟器的 Files 提供器可能在样本被原子替换后返回「文件不存在」，导致已勾选文件未回传；遇到旧夹具残留时，卸载模拟器中的「书源导入测试」后重新运行准备脚本。

RSS 的导入、源内搜索、分页、正文、收藏以及重启恢复可通过本地自造响应回归，避免依赖第三方网站。先在一个终端运行 `python3 scripts/fixtures/rss-flow-server.py`，再在 Xcode 选择 `LegadoRSSFlowUITests` Scheme 和模拟器运行；也可用 `xcodebuild -project Legado.xcodeproj -scheme LegadoRSSFlowUITests -destination 'platform=iOS Simulator,id=模拟器UUID' CODE_SIGNING_ALLOWED=NO test`。该服务仅监听本机 `127.0.0.1:18763`，测试结束后按 Ctrl-C 停止。普通 UI Scheme 默认跳过此用例。

RSS 界面回归还验证正文的手动刷新确实重新请求网络。核心与页面模型回归覆盖查询隔离、刷新失败后的分页重试、重定向链接、文章变量、并发开关、书签与阅读记录保存顺序，以及自动更新过程中删除规则订阅；这些用例均使用临时数据库和自造响应，不访问个人书架。

## 兼容性验证

最低部署版本为 iOS 15.0。`App/Compatibility.swift` 为导航、分享、照片选择和弹窗提供兼容实现；新增系统 API 时需保留最低版本路径。调试构建可用 `-uiLegacyCompatibility` 启动参数在新系统上执行旧版界面分支，对应回归位于 `Tests/LegadoReaderUITests/`。这些测试不能替代 iOS 15 真机或模拟器实测。

搜索调度与缓存回归见 `Tests/LegadoCoreTests/SearchPerformanceTests.swift`，包括复杂书源限流和普通书源的及时执行；这些测试验证行为，不提供真实网络速度排名。

## iPhone Duo 与可变窗口

用 Xcode 27.1 或更新版本构建，在 iOS 27.1 及以上读取 SwiftUI 的折痕区域。旧 SDK 保留按窗口尺寸排版的路径，最低部署版本仍为 iOS 15。布局和交互参考了 [happyhaha1 的 iPhone Duo 适配](https://github.com/happyhaha1/legado-ios/commit/14c7d2c18ced5569b6ddd5b1f8553f2395354962)。

- 在「外观 → 阅读布局」选择自动、单页或双页。双页用于分页文字，页码和朗读范围以一屏为单位。窗口较窄或字号、边距太大时回到单页。滚动和漫画保持各自的阅读方式。
- 书架网格默认按宽度显示 2 到 6 列。用户已经选择的固定列数继续生效。
- GitHub Actions 的 `iPhone Duo` 工作流在 `feat/iphone-duo` 分支推送时运行，也支持手动触发。测试使用演示数据。横折界面测试用 Debug 参数 `-uiTabletopRegression` 注入模拟折痕，只验证上下分区和翻页时控件的位置。
- 在 Device Hub 手动切换外屏、内屏、分屏和半折姿态。翻到正文中段再展开、合拢，检查原文仍然可见。再从右页书签跳转并合拢，检查落点。分别在纵折和横折时打开菜单，检查进度条避开折痕、下屏工具栏不随正文翻动。重复检查含插图章节、滚动阅读和朗读。

## 演示与公开截图

模拟器启动参数 `-uiDemo` 使用演示书架；`-uiDemoReader` 打开演示阅读页，`-uiDemoTab settings` 打开「我的」，`-uiDemoAbout` 打开关于页。部分演示入口仍保留 `settings` 参数名以兼容测试脚本。

提交截图前确认没有真实账号、个人书架或第三方付费正文。公开截图放在 `docs/images/`；`artifacts/`、构建缓存和原始测试日志仅供本地验证，已加入忽略清单。

## 导出源码

在多项目父仓库中开发时，可以运行以下命令导出本项目当前源码，排除父仓库历史、构建产物及签名文件：

```sh
python3 scripts/export-open-source.py /tmp/legado-ios-open-source
```

目标目录必须尚不存在。导出后检查内容，再用独立仓库管理；`.gitignore` 不会自动清理已经跟踪的文件。

## 维护应用源

`docs/altstore.json` 和正式版 Release 附件 `source.json` 使用同一份内容。客户端可订阅[仓库应用源](https://raw.githubusercontent.com/Aminark/legado-ios/main/docs/altstore.json)或[最新 Release 应用源](https://github.com/Aminark/legado-ios/releases/latest/download/source.json)。

源仅列出最新正式版，同时提供 `versions` 和旧客户端使用的顶层版本字段。版本号、构建号、最低 iOS 版本和隐私权限从实际 IPA 的 `Info.plist` 读取，下载地址、发布日期和更新说明来自 GitHub Release。

1. 新版发布时，先在 Release 草稿中上传唯一的未签名 `.ipa`，再发布正式版。
2. 发布后，GitHub Actions 的 `Update AltStore Source` 工作流读取 latest 正式版及其 IPA，校验后上传 `source.json`，并将相同内容同步到默认分支的 `docs/altstore.json`。
3. 检查工作流结果并刷新客户端应用源。如果需要补发，可在工作流页面选择默认分支并点击 `Run workflow`。也可以按下方命令手动生成与上传。

本地生成（需要 Python 3.9+；获取 Release 元数据时使用已登录的 GitHub CLI）：

```sh
source_update_dir=$(mktemp -d)
gh api repos/Aminark/legado-ios/releases/latest > "$source_update_dir/release.json"
source_release_tag=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["tag_name"])' "$source_update_dir/release.json")
gh release download "$source_release_tag" --repo Aminark/legado-ios \
  --pattern '*.ipa' --dir "$source_update_dir"
python3 scripts/update-altstore-source.py \
  --ipa "$source_update_dir/"*.ipa \
  --release "$source_update_dir/release.json" \
  --output "$source_update_dir/source.json"
python3 -m unittest discover -s scripts/tests -v
cp "$source_update_dir/source.json" docs/altstore.json
git diff -- docs/altstore.json
```

确认版本及差异后，将源添加到该版本的 Release 附件：

```sh
gh release upload "$source_release_tag" "$source_update_dir/source.json" --repo Aminark/legado-ios
```

脚本会核对包标识、Release 标签与 IPA 版本、文件大小，以及 Release 提供的 SHA-256（如有），避免源指向与本地检查不一致的包。当前生成器针对本项目无扩展、无额外 entitlement 的未签名 IPA；改用签名包、增加扩展或 entitlement 时，需要同步完善权限提取，生成器会拒绝带签名资源、描述文件或扩展的 IPA。

发布后检查固定地址可匿名访问、图标和截图能正常加载，并下载源中 IPA 再核对大小、摘要和版本。客户端的添加源、安装、更新与签名流程需分别实测；源文件校验通过不代表已完成真机安装验证。

格式说明：[AltStore 源规范](https://faq.altstore.io/developers/make-a-source)、[SideStore 源字段](https://sidestore.io/sidestore-source-types/interfaces/Source.html)、[LiveContainer 源用法](https://livecontainer.github.io/docs/guides/sources)。

## EPUB 回归

`swift test --disable-sandbox --filter EPUB` 覆盖 EPUB 2/3 元数据、中文资源路径、同页锚点、无目录降级、书脊顺序、插图、损坏与加密文件、重命名导出、导入失败回滚和阅读进度恢复。样本均由测试自行生成，不依赖网络或第三方书籍。

核心解析器按需读取 ZIP 资源，不解压到磁盘；单资源上限为 32 MiB。它用于导入、书架元数据和文字朗读。EPUB 原排版阅读由 Readium 3.8.0 的 Streamer / Navigator 处理，保留 XHTML、CSS、SVG 和内嵌插图；不接入 DRM 解密服务。原排版位置和书签使用 EPUB locator 保存，旧的文字进度仍兼容。

`LegadoReaderTests/EPUBReaderIntegrationTests` 在 iOS 中实际渲染自造 EPUB，检查 SVG 封面、相对路径图片、外部 CSS、表格、目录跳转和字号变化后的续读。可通过 `xcodebuild -project Legado.xcodeproj -scheme LegadoReaderTests -destination 'platform=iOS Simulator,id=模拟器UUID' -only-testing:LegadoReaderTests/EPUBReaderIntegrationTests CODE_SIGNING_ALLOWED=NO test` 运行。真实书籍样例仅用于本机验证，不放进仓库。
