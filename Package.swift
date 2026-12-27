// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "LegadoIOS",
    platforms: [
        .iOS(.v15),
        .macOS(.v14)
    ],
    products: [
        .library(name: "LegadoCore", targets: ["LegadoCore"])
    ],
    dependencies: [
        .package(url: "https://github.com/scinfu/SwiftSoup.git", exact: "2.13.5"),
        .package(url: "https://github.com/tid-kijyun/Kanna.git", exact: "6.1.0"),
        .package(url: "https://github.com/weichsel/ZIPFoundation.git", exact: "0.9.20")
    ],
    targets: [
        .target(
            name: "LegadoCore",
            dependencies: [
                .product(name: "SwiftSoup", package: "SwiftSoup"),
                .product(name: "Kanna", package: "Kanna"),
                .product(name: "ZIPFoundation", package: "ZIPFoundation")
            ],
            linkerSettings: [
                .linkedFramework("JavaScriptCore"),
                .linkedFramework("CryptoKit"),
                .linkedLibrary("sqlite3")
            ]
        ),
        .testTarget(
            name: "LegadoCoreTests",
            dependencies: ["LegadoCore", .product(name: "ZIPFoundation", package: "ZIPFoundation")],
            resources: [.copy("Fixtures")]
        ),
        .target(
            name: "LegadoAppModels",
            dependencies: ["LegadoCore"],
            path: "App/Features",
            exclude: [
                "Explore/ExploreView.swift", "TTS", "Settings",
                "Activity/CacheManagementView.swift", "Activity/FileManagementView.swift", "Activity/ReadingCopySheet.swift", "Activity/ReadingHistoryView.swift", "Activity/ReadingStatisticsView.swift",
                "RSS/RSSAddBookView.swift", "RSS/RSSSourceDebugView.swift", "RSS/RSSSourceEditorView.swift", "RSS/RSSViews.swift", "RSS/RSSWebReaderView.swift",
                "Sources/SourceManagementView.swift", "Sources/SourceDebugView.swift", "Sources/SourceLoginView.swift", "Sources/SourceEditorView.swift",
                "Rules/ReplaceRuleManagementView.swift", "Rules/ReplaceRuleEditorView.swift", "Rules/RuleSubscriptionView.swift", "Rules/ShibbolethViews.swift", "Rules/TxtTocRuleManagementView.swift", "Rules/Editor",
                "Books/BookDetailView.swift", "Books/BookIntroView.swift", "Books/LocalBookDetailView.swift", "Books/SourceSwitchView.swift", "Books/BookCoverPicker.swift",
                "Reader/OnDeviceSpeaker.swift", "Reader/ReaderCast.swift", "Reader/ReaderCastSettings.swift", "Reader/ReaderSpeechRecovery.swift",
                "Reader/ReaderAppearance.swift", "Reader/ReaderSpeechController.swift", "Reader/OfflineSpeechSynthesizer.swift", "Reader/EdgeSpeechSynthesizer.swift", "Reader/ReaderSupport.swift",
                "Reader/ReaderInlineMedia.swift", "Reader/ReaderVolumeInput.swift", "Reader/ReaderHardwareInput.swift",
                "Reader/ReaderAudioController.swift", "Reader/ReaderAudioView.swift",
                "Reader/ListeningSessionManager.swift",
                "Reader/ReaderTextSelection.swift", "Reader/ReaderSelectionUI.swift", "Reader/ReaderAIPurifySheet.swift",
                "Sources/SourceCredentialsForm.swift", "Sources/SourceInteractionSession.swift",
                "Reader/ReaderComicView.swift", "Reader/EPUBReaderView.swift", "Reader/EPUBIllustrationsView.swift", "Reader/ReaderTextView.swift", "Reader/ReaderPageTurn.swift", "Reader/ReaderScrollView.swift", "Reader/ReaderView.swift", "Reader/ReaderPresentationStages.swift"
            ],
            sources: [
                "Activity/ReadingActivityModel.swift", "RSS/RSSLibraryModel.swift",
                "Explore/ExploreSourceViewModel.swift",
                "Rules/RuleSubscriptionModel.swift",
                "Sources/SourceLibraryModel.swift", "Sources/SourceInspection.swift", "Rules/ReplaceRuleLibraryModel.swift", "Search/SearchViewModel.swift",
                "Books/BookLibraryModel.swift", "Books/BookDetailViewModel.swift",
                "Books/BookshelfReadViewModel.swift", "Reader/ReaderViewModel.swift", "Reader/ListeningFollowPolicy.swift"
            ]
        ),
        .testTarget(
            name: "LegadoAppModelsTests",
            dependencies: ["LegadoAppModels", "LegadoCore", .product(name: "ZIPFoundation", package: "ZIPFoundation")]
        )
    ]
)
