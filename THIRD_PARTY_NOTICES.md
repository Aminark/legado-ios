# 第三方许可

小浣熊阅读（项目仓库：<https://github.com/Aminark/legado-ios>）由 Aminark 维护。本项目的新增与修改部分以 GNU GPL v3 提供；第三方材料保留其原版权与适用许可。根目录 [LICENSE](LICENSE) 是完整 GPL v3 文本。

## 阅读 Legado

- 项目：<https://github.com/LegadoTeam/legado>。
- 许可：GNU General Public License v3，完整文本见 [Legado-LICENSE.txt](App/Resources/Legado-LICENSE.txt)。
- 材料：部分业务模块、默认 TXT 目录规则 [txtTocRule.json](App/Resources/txtTocRule.json) 和用于旧版数据迁移的 [retiredHttpTTS.json](App/Resources/retiredHttpTTS.json)。两份配置源自 `app/src/main/assets/defaultData/`，原作者署名保留在配置中。

## 离线中文语音

- [sherpa-onnx 2.0.3](https://github.com/k2-fsa/sherpa-onnx/tree/v2.0.3)（Apache-2.0）和 [ONNX Runtime](https://github.com/microsoft/onnxruntime)（MIT）用于设备上的语音合成。
- [MeloTTS 中文模型](https://huggingface.co/csukuangfj/vits-melo-tts-zh_en)（MIT，Copyright 2024 MyShell.ai）由用户在 App 内下载，模型许可证随模型一并保存。
- 多音色模型可由用户按需下载，应用及源码不包含模型权重。参见 [sherpa-onnx VITS 模型说明](https://k2-fsa.github.io/sherpa/onnx/tts/pretrained_models/vits.html) 和各自的模型仓库 [LL](https://huggingface.co/csukuangfj/sherpa-onnx-vits-zh-ll)、[Fanchen C](https://huggingface.co/csukuangfj/vits-zh-hf-fanchen-C)、[Theresa](https://huggingface.co/csukuangfj/vits-zh-hf-theresa)。使用模型时请遵守对应发布者的使用条件。
- 许可文本见 [OfflineTTS-LICENSE.txt](App/Resources/OfflineTTS-LICENSE.txt)。

## MsEdgeTTS

- [MsEdgeTTS 2.1.1](https://github.com/Migushthe2nd/MsEdgeTTS) 的 `SecMsGec.js` 原样用于 Edge 在线朗读连接。许可见 [MsEdgeTTS-LICENSE.txt](App/Resources/MsEdgeTTS-LICENSE.txt)。
- 版权归 Legado 原作者及其贡献者。Aminark 于 2026-10-13 起修改应用品牌、界面与公开文档；后续修改日期和内容见 [CHANGELOG](CHANGELOG.md) 与 Git 历史。

## SwiftSoup

- 项目：<https://github.com/scinfu/SwiftSoup>。
- 用途：HTML 与 CSS 解析。
- 许可：MIT，完整版权及许可见 [SwiftSoup-LICENSE.txt](App/Resources/SwiftSoup-LICENSE.txt)。

## Kanna

- 项目：<https://github.com/tid-kijyun/Kanna>。
- 用途：XPath 解析。
- 许可：MIT，完整版权及许可见 [Kanna-LICENSE.txt](App/Resources/Kanna-LICENSE.txt)。

## ZIPFoundation

- 项目：<https://github.com/weichsel/ZIPFoundation>，固定版本 `0.9.20`；iOS 工程使用 [Vendor/LegadoZIPFoundation](Vendor/LegadoZIPFoundation/README.md) 中的原版源码，避免与 Readium 的异步 ZIP 分支产生 SwiftPM 包标识冲突。
- 用途：按需读取 EPUB ZIP 容器与校验资源 CRC。
- 许可：MIT，完整版权及许可见 [ZIPFoundation-LICENSE.txt](App/Resources/ZIPFoundation-LICENSE.txt)。

## Readium EPUB 阅读组件

- 项目：<https://github.com/readium/swift-toolkit>，固定版本 `3.11.1`，兼容 iOS 15。
- 用途：渲染 EPUB 的 XHTML/CSS、SVG、内嵌插图、表格、目录与阅读位置。
- 许可：BSD-3-Clause。随 App 使用的 Zip、Readium Fuzi、Readium ZIPFoundation、CryptoSwift、DifferenceKit 的完整版权及许可一并收录在 [Readium-LICENSE.txt](App/Resources/Readium-LICENSE.txt)，可在 App「关于 → 开源许可」中查看。
- 随阅读组件分发的 OpenDyslexic、iA Writer Duospace、AccessibleDfA 字体保留原始资源，版权及许可说明一并收录在上述许可文件中。
- iOS 依赖版本和来源由 Xcode 工程内的 `Package.resolved` 锁定；未使用 Readium LCP 或云端解密服务。

## 测试数据与演示内容

测试中的规则样本仅用于兼容验证，不打包为 App 默认书源。具体说明见 [测试样本说明](Tests/LegadoCoreTests/Fixtures/README.md)。演示模式使用虚构书籍元数据和项目内演示文本；发布截图不使用个人书架、登录信息或付费章节。

第三方材料继续遵循其各自许可。GPL 覆盖软件的使用和分发，不提供第三方网站、书籍、封面或服务的内容授权。
