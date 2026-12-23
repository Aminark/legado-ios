<div align="center">

<img src="App/Assets.xcassets/BrandIcon.imageset/BrandIcon.png" width="112" height="112" alt="Raccoon Reader (小浣熊阅读)" />

# Raccoon Reader (小浣熊阅读)

**Faster book search. Calmer reading.**

A free, open-source iOS / iPadOS novel and ebook reader compatible with Legado book sources.

![iOS / iPadOS 15+](https://img.shields.io/badge/iOS%20%2F%20iPadOS-15%2B-315C50?style=flat-square)
![Swift / SwiftUI](https://img.shields.io/badge/Swift%20%2F%20SwiftUI-F05138?style=flat-square&logo=swift&logoColor=white)
[![TestFlight Beta](https://img.shields.io/badge/TestFlight-Join%20Beta-0D96F6?style=flat-square&logo=apple&logoColor=white)](https://testflight.apple.com/join/RSmhQ9Xn)
[![GPL v3](https://img.shields.io/badge/License-GPL%20v3-434d59?style=flat-square)](LICENSE)

[Install](#installation) · [Features](#what-it-does) · [Screenshots](#screenshots) · [FAQ](#faq) · [Changelog](CHANGELOG.md) · [简体中文](README.md)

</div>

Raccoon Reader (`legado-ios`) is a native Swift / SwiftUI reading app for iPhone and iPad. It is built for readers who want to use **Legado (阅读)** book sources on iOS, read local **TXT / EPUB** books, listen with offline TTS, multi-voice narration or audio sources, read comics and manga, or follow **RSS** feeds — with no ads, paywalls, or subscriptions.

> **Important**: Raccoon Reader is a reading tool only. It **does not include, host, or distribute any book sources or online libraries**. Bring your own sources, or import local TXT / EPUB files directly.

## Screenshots

<table>
  <tr>
    <td align="center"><a href="docs/images/bookshelf.png"><img src="docs/images/bookshelf.png" width="195" alt="Bookshelf" /></a><br /><sub>Bookshelf</sub></td>
    <td align="center"><a href="docs/images/search.png"><img src="docs/images/search.png" width="195" alt="Multi-source Search" /></a><br /><sub>Search</sub></td>
    <td align="center"><a href="docs/images/reader.png"><img src="docs/images/reader.png" width="195" alt="Day Reader Theme" /></a><br /><sub>Day Theme</sub></td>
    <td align="center"><a href="docs/images/reader-dark.png"><img src="docs/images/reader-dark.png" width="195" alt="Dark Reader Theme" /></a><br /><sub>Dark Theme</sub></td>
  </tr>
</table>

<details>
<summary>More screenshots: Book Sources, Explore, Statistics, Profile</summary>

<table>
  <tr>
    <td align="center"><a href="docs/images/sources.png"><img src="docs/images/sources.png" width="195" alt="Book Sources" /></a><br /><sub>Sources</sub></td>
    <td align="center"><a href="docs/images/explore.png"><img src="docs/images/explore.png" width="195" alt="Explore" /></a><br /><sub>Explore</sub></td>
    <td align="center"><a href="docs/images/statistics.png"><img src="docs/images/statistics.png" width="195" alt="Reading Statistics" /></a><br /><sub>Statistics</sub></td>
    <td align="center"><a href="docs/images/profile.png"><img src="docs/images/profile.png" width="195" alt="Profile" /></a><br /><sub>Profile</sub></td>
  </tr>
</table>

</details>

## Installation

Requires **iOS / iPadOS 15.0 or later**.

### 1. TestFlight Beta (Easiest, no signing needed)

**[Join the TestFlight Beta](https://testflight.apple.com/join/RSmhQ9Xn)**

1. Install Apple's official [TestFlight](https://apps.apple.com/app/testflight/id899247664) app on your iPhone or iPad.
2. Open the invite link above on the same device and install Raccoon Reader.

### 2. SideStore / AltStore Classic

Add either source URL under **Sources** to install and receive updates:

- Repository source: `https://raw.githubusercontent.com/Aminark/legado-ios/main/docs/altstore.json`
- Latest release source: `https://github.com/Aminark/legado-ios/releases/latest/download/source.json`

### 3. Unsigned IPA / TrollStore / Build from Source

Download the unsigned `.ipa` from the **Assets** section of [GitHub Releases](https://github.com/Aminark/legado-ios/releases) (not `Source code`). `SHA256SUMS` is provided for verification.

- **TrollStore**: Supported devices can install the IPA directly (see [TrollStore](https://github.com/opa334/TrollStore) for OS compatibility).
- **Self-signing**: Sign with your preferred tool (free Apple ID profiles expire every 7 days).
- **Build from source**: Requires macOS and Xcode. See [Development Guide](docs/DEVELOPMENT.md).

## What It Does

- **Legado Book Sources & Fast Search**: Import rules via JSON, files, URLs, QR codes, `legado://` links, or Legado share tokens (shibboleth). Supports concurrent multi-source search, result caching, source merging, batch testing, smart bookshelf filters, book notes, source switching on load failure, chapter comments, and custom login forms.
- **Local TXT & EPUB 2/3**: Custom chapter rules for TXT. EPUB 2/3 renders original typography, CSS, images, tables, and covers via Readium — with one-tap switching to plain text mode for TTS.
- **Reading, Highlights & Notes**: Traditional/Simplified Chinese conversion, custom local fonts, separate day/night background images, curl / cover / slide / scroll paging, volume-button, keyboard and Bluetooth gamepad paging, reading heatmap and timeline, plus adaptive layouts for iPad and dual-page reading. Long-press text to highlight in multiple colors, add notes, create cleanup rules directly, look up words, search in book, generate quote cards, and export bookmarks/notes as Markdown or JSON.
- **Text-to-Speech & Audiobooks**: Built-in iOS voices, 14 Microsoft Edge Chinese voices, downloadable **MeloTTS** offline Chinese voice (~75 MB, works offline with background chapter continuation), custom HTTP TTS, and **multi-voice narration** that assigns distinct voices to the narrator and characters. Audio book sources play directly with playback speed, intro/outro skip, LRC lyrics, and lock-screen background auto-advance.
- **Comics, Manga, Offline Cache & RSS**: Vertical webtoon scroll, left-to-right, and right-to-left manga layouts, auto-paging, hardware paging, offline chapter downloads with per-image retry (see [Comic Reader docs](docs/COMIC_READER.md)), plus built-in RSS reading.
- **Migration & Sync**: Import Android Legado backup ZIPs directly, back up and restore your full library (including local TXT/EPUB files), and sync reading progress for online text books via **WebDAV** or **iCloud Drive**. iCloud Documents builds use iCloud Drive/Legado by default. If prompted, select the same private folder on each Apple device. Choose WebDAV for Android interoperability.
- **Reading preferences** can travel with a local or automatic backup. Opt in when creating the backup and again on the restore preview to transfer type size, spacing, headers, footers, colors, and day/night backgrounds. Both switches default to off. Backups with these settings need a compatible app version. Import custom font files separately.
- **Unread chapter counts** can be enabled in the bookshelf’s More menu. The count excludes the current chapter and stays hidden until the chapter total is known.

> Note on compatibility: Complex JavaScript, captcha, login, or WebView rules may still behave differently on iOS. Minimal reproducible test cases in Issues are always welcome.

## FAQ

**Why is the bookshelf empty after installing?**
Raccoon Reader ships with no built-in book sources. Import your own Legado-compatible sources under *Profile → Book Sources*, or import local TXT / EPUB files directly without any sources.

**Can I migrate from Android Legado?**
Yes. Export a backup ZIP from Android Legado and import it under *Profile → Other Settings → Import Legado Backup*, or configure WebDAV to sync reading progress for books on your shelf.

**Does offline TTS work in the background?**
Yes. Both system voices and the downloadable MeloTTS offline model synthesize audio on-device and continue automatically to the next chapter in the background.

## Source & Copyright Notice

Raccoon Reader only parses user-supplied rules and displays content fetched from third-party websites or local files. All copyrights belong to their respective authors and rights holders. Please use only authorized sources and support official releases.

## Contributing & License

- Bug reports and compatibility cases: [GitHub Issues](https://github.com/Aminark/legado-ios/issues) (please remove personal accounts, cookies, and tokens before sharing logs or rules).
- Code and docs contributions: see [CONTRIBUTING.md](CONTRIBUTING.md) and [docs/DEVELOPMENT.md](docs/DEVELOPMENT.md).
- Licensed under **GNU GPL v3** ([LICENSE](LICENSE)). Third-party notices in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
