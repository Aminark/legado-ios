import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

enum ReadingCompatibility {
    #if DEBUG
    nonisolated(unsafe) static var legacyUIOverrideForTesting: Bool?
    #endif

    static var usesLegacyUI: Bool {
        #if DEBUG
        if let legacyUIOverrideForTesting { return legacyUIOverrideForTesting }
        return ProcessInfo.processInfo.arguments.contains("-uiLegacyCompatibility")
        #else
        false
        #endif
    }
}

struct ReadingNavigationStack<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        if #available(iOS 16.0, *), !ReadingCompatibility.usesLegacyUI {
            NavigationStack { content }
        } else {
            NavigationView { content }.navigationViewStyle(.stack)
        }
    }
}

struct ReadingLabeledContent<Content: View>: View {
    let title: String
    @ViewBuilder var content: Content

    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        if #available(iOS 16.0, *), !ReadingCompatibility.usesLegacyUI {
            LabeledContent(title) { content }
        } else {
            HStack {
                Text(title)
                Spacer()
                content.foregroundStyle(.secondary).multilineTextAlignment(.trailing)
            }
        }
    }
}

extension ReadingLabeledContent where Content == Text {
    init(_ title: String, value: String) {
        self.init(title) { Text(value) }
    }
}

struct ReadingTextField: View {
    let title: String
    @Binding var text: String
    var axis: Axis

    init(_ title: String, text: Binding<String>, axis: Axis) {
        self.title = title
        _text = text
        self.axis = axis
    }

    var body: some View {
        if #available(iOS 16.0, *), !ReadingCompatibility.usesLegacyUI {
            TextField(title, text: $text, axis: axis)
        } else if axis == .vertical {
            VStack(alignment: .leading, spacing: 6) {
                Text(title).font(.caption).foregroundStyle(.secondary)
                TextEditor(text: $text).frame(minHeight: 80).accessibilityLabel(title)
            }
        } else {
            TextField(title, text: $text)
        }
    }
}

struct ReadingShareLink<Label: View>: View {
    private let items: [Any]
    private let label: Label

    init(item: String, @ViewBuilder label: () -> Label) {
        items = [item]
        self.label = label()
    }

    init(item: URL, @ViewBuilder label: () -> Label) {
        items = [item]
        self.label = label()
    }

    init(item: UIImage, @ViewBuilder label: () -> Label) {
        items = [item]
        self.label = label()
    }

    var body: some View {
        Button { presentShareSheet() } label: { label }
    }

    private func presentShareSheet() {
        guard var presenter = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .filter({ $0.activationState == .foregroundActive })
            .flatMap(\.windows)
            .first(where: \.isKeyWindow)?.rootViewController else { return }
        while let presented = presenter.presentedViewController, !presented.isBeingDismissed {
            presenter = presented
        }
        guard !(presenter is UIActivityViewController) else { return }
        let activity = UIActivityViewController(activityItems: items, applicationActivities: nil)
        if let popover = activity.popoverPresentationController {
            popover.sourceView = presenter.view
            popover.sourceRect = CGRect(x: presenter.view.bounds.midX, y: presenter.view.bounds.midY, width: 0, height: 0)
            popover.permittedArrowDirections = []
        }
        let presentNow: @MainActor () -> Void = {
            presenter.present(activity, animated: true)
        }
        if let dismissing = presenter.presentedViewController, dismissing.isBeingDismissed {
            if let coordinator = dismissing.transitionCoordinator {
                coordinator.animate(alongsideTransition: nil) { _ in
                    Task { @MainActor in presentNow() }
                }
            } else {
                DispatchQueue.main.async { presentNow() }
            }
        } else {
            presentNow()
        }
    }
}

extension ReadingShareLink where Label == SwiftUI.Label<Text, Image> {
    init(item: URL) {
        self.init(item: item) { SwiftUI.Label("分享", systemImage: "square.and.arrow.up") }
    }
}

struct ReadingPhotoPicker<Label: View>: View {
    let onData: (Data) -> Void
    let onError: (Error) -> Void
    @ViewBuilder var label: Label
    @State private var isPresented = false

    var body: some View {
        Button { isPresented = true } label: { label }
            .readingPhotoPicker(isPresented: $isPresented, onData: onData, onError: onError)
    }
}

private struct ReadingPhotoPickerModifier: ViewModifier {
    @Binding var isPresented: Bool
    let onData: (Data) -> Void
    let onError: (Error) -> Void
    @State private var pendingResult: Result<Data, Error>?

    func body(content: Content) -> some View {
        content.sheet(isPresented: $isPresented, onDismiss: {
            let result = pendingResult
            pendingResult = nil
            switch result {
            case .success(let data): onData(data)
            case .failure(let error): onError(error)
            case nil: break
            }
        }) {
            ReadingPhotoPickerController { result in
                // Apply changes after the picker finishes dismissing, so a
                // Form update cannot remove its presenter mid-transition.
                pendingResult = result
                isPresented = false
            }
        }
    }
}

struct ReadingPhotoPickerController: UIViewControllerRepresentable {
    let onResult: @MainActor (Result<Data, Error>?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onResult: onResult) }

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var configuration = PHPickerConfiguration()
        configuration.filter = .images
        configuration.selectionLimit = 1
        let picker = PHPickerViewController(configuration: configuration)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: PHPickerViewController, context: Context) {}

    @MainActor
    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let onResult: @MainActor (Result<Data, Error>?) -> Void

        init(onResult: @escaping @MainActor (Result<Data, Error>?) -> Void) {
            self.onResult = onResult
        }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            guard let provider = results.first?.itemProvider else { onResult(nil); return }
            loadImage(from: provider)
        }

        func loadImage(from provider: NSItemProvider) {
            let identifier = provider.registeredTypeIdentifiers.first {
                UTType($0)?.conforms(to: .image) == true
            } ?? UTType.image.identifier
            provider.loadDataRepresentation(forTypeIdentifier: identifier, completionHandler: didLoadImageData)
        }

        // Photos calls back on NSItemProvider-callback-queue. A method reference
        // preserves explicit nonisolation in optimized device builds, whereas a
        // closure here can infer MainActor and assert before reaching the Task.
        nonisolated private func didLoadImageData(_ data: Data?, _ error: (any Error)?) {
            let result: Result<Data, Error>
            if let data { result = .success(data) }
            else { result = .failure(error ?? CocoaError(.fileReadCorruptFile)) }
            Task { @MainActor [weak self] in
                self?.onResult(result)
            }
        }
    }
}

private struct ReadingLocalBookFileImporterModifier: ViewModifier {
    @Binding var isPresented: Bool
    let onFiles: ([LocalBookImportFile]) -> Void
    let onError: (Error) -> Void
    @State private var pickedFiles: [LocalBookImportFile] = []
    @State private var pickerHasDismissed = false

    func body(content: Content) -> some View {
        content.sheet(isPresented: $isPresented, onDismiss: {
            pickerHasDismissed = true
            deliverFilesWhenReady()
        }) {
            let epub = UTType(filenameExtension: "epub") ?? UTType(importedAs: "org.idpf.epub-container")
            let cbz = UTType(filenameExtension: "cbz") ?? UTType(importedAs: "com.macitbetter.cbz-archive")
            ReadingImportPicker(contentTypes: [.plainText, epub, cbz, .zip], allowsMultipleSelection: true) { urls in
                pickedFiles = urls.map { LocalBookImportFile(url: $0) }
                isPresented = false
                deliverFilesWhenReady()
            } onCancel: {
                pickedFiles = []
                isPresented = false
            }
            .onAppear {
                pickedFiles = []
                pickerHasDismissed = false
            }
        }
    }

    private func deliverFilesWhenReady() {
        // Providers may return their copies before or after dismissing Files.
        guard pickerHasDismissed, !pickedFiles.isEmpty else { return }
        let files = pickedFiles
        pickedFiles = []
        guard files.allSatisfy({ LocalBookService.supports($0.url) && !$0.url.hasDirectoryPath }) else {
            onError(LocalBookError.unsupportedFormat)
            return
        }
        onFiles(files)
    }
}

struct ReadingImportPicker: UIViewControllerRepresentable {
    let contentTypes: [UTType]
    let allowsMultipleSelection: Bool
    let onPick: @MainActor ([URL]) -> Void
    let onCancel: @MainActor () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: contentTypes, asCopy: true)
        picker.allowsMultipleSelection = allowsMultipleSelection
        picker.shouldShowFileExtensions = true
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}

    @MainActor
    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let parent: ReadingImportPicker

        init(parent: ReadingImportPicker) { self.parent = parent }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { parent.onCancel() }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            parent.onPick(urls)
        }
    }
}

final class SecurityScopedImportURL: @unchecked Sendable {
    let url: URL
    private let hasSecurityScope: Bool

    init(url: URL) {
        self.url = url
        hasSecurityScope = url.startAccessingSecurityScopedResource()
    }

    deinit {
        if hasSecurityScope { url.stopAccessingSecurityScopedResource() }
    }

    var isDirectory: Bool {
        if url.hasDirectoryPath { return true }
        return (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
    }

    func readData(maximumSize: Int? = nil) throws -> Data {
        var coordinationError: NSError?
        var readResult: Result<Data, Error>?
        let coordinator = NSFileCoordinator()
        coordinator.coordinate(readingItemAt: url, options: [], error: &coordinationError) { coordinatedURL in
            readResult = Result {
                guard let maximumSize else { return try Data(contentsOf: coordinatedURL) }
                guard maximumSize >= 0 else { throw CocoaError(.fileReadTooLarge) }
                let handle = try FileHandle(forReadingFrom: coordinatedURL)
                defer { try? handle.close() }
                var data = Data()
                while true {
                    try Task.checkCancellation()
                    let remaining = maximumSize - data.count
                    let chunk = try handle.read(upToCount: min(remaining, 1_048_575) + 1) ?? Data()
                    if chunk.isEmpty { return data }
                    guard chunk.count <= remaining else { throw CocoaError(.fileReadTooLarge) }
                    data.append(chunk)
                }
            }
        }
        if let coordinationError { throw coordinationError }
        guard let readResult else { throw CocoaError(.fileReadUnknown) }
        return try readResult.get()
    }
}

/// Presents `UIDocumentPickerViewController` directly via UIKit from the active
/// topmost view controller, avoiding SwiftUI nested-sheet and detent conflicts.
@MainActor
enum ReadingDocumentPickerPresenter {
    private static var activeSession: Session?

    static func present(
        contentTypes: [UTType],
        allowsMultipleSelection: Bool,
        onPick: @escaping @MainActor ([SecurityScopedImportURL]) -> Void,
        onCancel: @escaping @MainActor () -> Void = {}
    ) {
        if let existing = activeSession, existing.isActive { return }
        activeSession = nil

        guard var presenter = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .filter({ $0.activationState == .foregroundActive })
            .flatMap(\.windows)
            .first(where: \.isKeyWindow)?.rootViewController else {
            onCancel()
            return
        }
        while let presented = presenter.presentedViewController, !presented.isBeingDismissed {
            presenter = presented
        }
        guard !(presenter is UIDocumentPickerViewController) else { return }

        let picker = UIDocumentPickerViewController(forOpeningContentTypes: contentTypes, asCopy: true)
        picker.allowsMultipleSelection = allowsMultipleSelection
        picker.shouldShowFileExtensions = true

        let session = Session(picker: picker, onPick: onPick, onCancel: onCancel)
        picker.delegate = session
        picker.presentationController?.delegate = session
        activeSession = session

        let presentNow: @MainActor () -> Void = {
            presenter.present(picker, animated: true) {
                Task { @MainActor in
                    if picker.presentingViewController == nil {
                        clear(session)
                        onCancel()
                    }
                }
            }
        }
        if let dismissing = presenter.presentedViewController, dismissing.isBeingDismissed {
            if let coordinator = dismissing.transitionCoordinator {
                coordinator.animate(alongsideTransition: nil) { _ in
                    Task { @MainActor in presentNow() }
                }
            } else {
                DispatchQueue.main.async { presentNow() }
            }
        } else {
            presentNow()
        }
    }

    private static func clear(_ session: Session) {
        if activeSession === session { activeSession = nil }
    }

    @MainActor
    private final class Session: NSObject, UIDocumentPickerDelegate, UIAdaptivePresentationControllerDelegate {
        private weak var picker: UIDocumentPickerViewController?
        private let onPick: @MainActor ([SecurityScopedImportURL]) -> Void
        private let onCancel: @MainActor () -> Void
        private var finished = false

        var isActive: Bool {
            !finished && picker?.presentingViewController != nil
        }

        init(
            picker: UIDocumentPickerViewController,
            onPick: @escaping @MainActor ([SecurityScopedImportURL]) -> Void,
            onCancel: @escaping @MainActor () -> Void
        ) {
            self.picker = picker
            self.onPick = onPick
            self.onCancel = onCancel
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            finish(controller: controller, files: urls.map(SecurityScopedImportURL.init))
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            finish(controller: controller, files: nil)
        }

        func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
            finish(controller: nil, files: nil)
        }

        private func finish(controller: UIDocumentPickerViewController?, files: [SecurityScopedImportURL]?) {
            guard !finished else { return }
            finished = true
            let deliver: @MainActor () -> Void = { [onPick, onCancel] in
                ReadingDocumentPickerPresenter.clear(self)
                if let files, !files.isEmpty {
                    onPick(files)
                } else {
                    onCancel()
                }
            }
            guard let controller else {
                deliver()
                return
            }
            if controller.isBeingDismissed {
                if let coordinator = controller.transitionCoordinator {
                    coordinator.animate(alongsideTransition: nil) { _ in
                        Task { @MainActor in deliver() }
                    }
                } else {
                    DispatchQueue.main.async { deliver() }
                }
            } else if controller.presentingViewController != nil {
                controller.dismiss(animated: true) {
                    Task { @MainActor in deliver() }
                }
            } else {
                deliver()
            }
        }
    }
}

enum ReadingSheetDetent { case medium, large }

extension View {
    func readingLocalBookFileImporter(
        isPresented: Binding<Bool>,
        onFiles: @escaping ([LocalBookImportFile]) -> Void,
        onError: @escaping (Error) -> Void
    ) -> some View {
        modifier(ReadingLocalBookFileImporterModifier(isPresented: isPresented, onFiles: onFiles, onError: onError))
    }

    func readingPhotoPicker(
        isPresented: Binding<Bool>,
        onData: @escaping (Data) -> Void,
        onError: @escaping (Error) -> Void
    ) -> some View {
        modifier(ReadingPhotoPickerModifier(isPresented: isPresented, onData: onData, onError: onError))
    }

    @ViewBuilder
    func readingNumericTransition() -> some View {
        if #available(iOS 16.0, *) { contentTransition(.numericText()) }
        else { self }
    }

    @ViewBuilder
    func readingNavigationDestination<Destination: View>(
        isPresented: Binding<Bool>, @ViewBuilder destination: () -> Destination
    ) -> some View {
        if #available(iOS 16.0, *), !ReadingCompatibility.usesLegacyUI {
            navigationDestination(isPresented: isPresented, destination: destination)
        } else {
            background(NavigationLink(isActive: isPresented, destination: destination) { EmptyView() }.hidden())
        }
    }

    @ViewBuilder
    func readingScrollContentBackgroundHidden() -> some View {
        if #available(iOS 16.0, *), !ReadingCompatibility.usesLegacyUI {
            scrollContentBackground(.hidden)
        } else {
            background(ReadingUIKitConfiguration { controller in
                @MainActor
                func clearTables(in view: UIView) {
                    if let table = view as? UITableView { table.backgroundColor = .clear }
                    for child in view.subviews { clearTables(in: child) }
                }
                if let parent = controller.parent { clearTables(in: parent.view) }
            })
        }
    }

    @ViewBuilder
    func readingScrollDismissesKeyboard() -> some View {
        if #available(iOS 16.0, *), !ReadingCompatibility.usesLegacyUI {
            scrollDismissesKeyboard(.immediately)
        } else {
            // Configure UIScrollView natively instead of attaching a per-frame
            // SwiftUI DragGesture that dispatches resignFirstResponder on every
            // touch-move event and drops frames while scrolling on iOS 15.
            background(ReadingUIKitConfiguration { controller in
                @MainActor
                func configureScrollViews(in view: UIView) {
                    if let scrollView = view as? UIScrollView,
                       scrollView.keyboardDismissMode != .onDrag {
                        scrollView.keyboardDismissMode = .onDrag
                    }
                    for child in view.subviews { configureScrollViews(in: child) }
                }
                if let root = controller.parent?.view ?? controller.view.superview {
                    configureScrollViews(in: root)
                }
            })
        }
    }

    @ViewBuilder
    func readingNavigationBarBackground() -> some View {
        if #available(iOS 16.0, *), !ReadingCompatibility.usesLegacyUI {
            toolbarBackground(ReadingTheme.canvas, for: .navigationBar)
                .toolbarBackground(.visible, for: .navigationBar)
        } else {
            background(ReadingUIKitConfiguration { controller in
                let appearance = UINavigationBarAppearance()
                appearance.configureWithOpaqueBackground()
                appearance.backgroundColor = UIColor(ReadingTheme.canvas)
                controller.navigationController?.navigationBar.standardAppearance = appearance
                controller.navigationController?.navigationBar.scrollEdgeAppearance = appearance
            })
        }
    }

    @ViewBuilder
    func readingTabBarBackground() -> some View {
        if #available(iOS 16.0, *), !ReadingCompatibility.usesLegacyUI {
            toolbarBackground(ReadingTheme.canvas, for: .tabBar).toolbarBackground(.visible, for: .tabBar)
        } else {
            background(ReadingUIKitConfiguration { controller in
                // A TabView background is a sibling of its tab controller on iOS 15.
                let tabs = controller.tabBarController
                    ?? controller.parent?.children.compactMap { $0 as? UITabBarController }.first
                guard let tabBar = tabs?.tabBar else { return }
                let appearance = UITabBarAppearance()
                appearance.configureWithOpaqueBackground()
                appearance.backgroundColor = UIColor(ReadingTheme.canvas)
                let accent = UIColor(ReadingTheme.accent)
                for layout in [
                    appearance.stackedLayoutAppearance,
                    appearance.inlineLayoutAppearance,
                    appearance.compactInlineLayoutAppearance
                ] {
                    layout.selected.iconColor = accent
                    layout.selected.titleTextAttributes[.foregroundColor] = accent
                }
                tabBar.tintColor = accent
                tabBar.standardAppearance = appearance
                tabBar.scrollEdgeAppearance = appearance
            })
        }
    }

    @ViewBuilder
    func readingTabBarHidden() -> some View {
        if #available(iOS 16.0, *), !ReadingCompatibility.usesLegacyUI {
            toolbar(.hidden, for: .tabBar)
        } else {
            background(ReadingHiddenTabBar())
        }
    }

    @ViewBuilder
    func readingHomeIndicatorHidden(_ hidden: Bool) -> some View {
        if #available(iOS 16.0, *) {
            persistentSystemOverlays(hidden ? .hidden : .automatic)
        } else {
            self
        }
    }

    @ViewBuilder
    func readingPresentationDetents(_ detents: [ReadingSheetDetent]) -> some View {
        if #available(iOS 16.0, *), !ReadingCompatibility.usesLegacyUI {
            modifier(ReadingSheetDetentsModifier(detents: detents))
        } else {
            background(ReadingLegacyDetentsConfiguration(detents: detents))
        }
    }

    @ViewBuilder
    func readingPresentationDragIndicator() -> some View {
        if #available(iOS 16.0, *), !ReadingCompatibility.usesLegacyUI {
            presentationDragIndicator(.visible)
        } else {
            background(ReadingUIKitConfiguration { controller in
                if let (_, sheet) = controller.enclosingSheetPresentation() {
                    if !sheet.prefersGrabberVisible { sheet.prefersGrabberVisible = true }
                }
            })
        }
    }

    @ViewBuilder
    func readingTextInputAlert(
        _ title: String,
        isPresented: Binding<Bool>,
        placeholder: String,
        text: Binding<String>,
        message: String? = nil,
        confirmTitle: String = "确定",
        onCancel: @escaping () -> Void = {},
        onConfirm: @escaping (String) -> Void
    ) -> some View {
        if #available(iOS 16.0, *), !ReadingCompatibility.usesLegacyUI {
            alert(title, isPresented: isPresented) {
                TextField(placeholder, text: text)
                Button("取消", role: .cancel) { onCancel() }
                Button(confirmTitle) { onConfirm(text.wrappedValue) }
            } message: {
                if let message { Text(message) }
            }
        } else {
            background(ReadingLegacyTextInputAlert(
                title: title,
                message: message,
                placeholder: placeholder,
                confirmTitle: confirmTitle,
                isPresented: isPresented,
                text: text,
                onCancel: onCancel,
                onConfirm: onConfirm
            ))
        }
    }
}

private struct ReadingLegacyTextInputAlert: UIViewControllerRepresentable {
    let title: String
    let message: String?
    let placeholder: String
    let confirmTitle: String
    @Binding var isPresented: Bool
    @Binding var text: String
    let onCancel: () -> Void
    let onConfirm: (String) -> Void

    func makeUIViewController(context: Context) -> Controller { Controller() }

    func updateUIViewController(_ controller: Controller, context: Context) {
        if isPresented {
            controller.presentIfNeeded(
                title: title,
                message: message,
                placeholder: placeholder,
                confirmTitle: confirmTitle,
                initialText: text,
                onDismiss: { isPresented = false },
                onCancel: onCancel,
                onConfirm: { entered in
                    text = entered
                    onConfirm(entered)
                }
            )
        } else {
            controller.dismissIfNeeded()
        }
    }

    final class Controller: UIViewController {
        private weak var activeAlert: UIAlertController?
        private var isSchedulingPresentation = false

        override func loadView() {
            view = UIView()
            view.isUserInteractionEnabled = false
        }

        func presentIfNeeded(
            title: String,
            message: String?,
            placeholder: String,
            confirmTitle: String,
            initialText: String,
            onDismiss: @escaping @MainActor () -> Void,
            onCancel: @escaping @MainActor () -> Void,
            onConfirm: @escaping @MainActor (String) -> Void
        ) {
            guard activeAlert == nil, !isSchedulingPresentation else { return }
            guard var presenter = (view.window?.rootViewController ?? parent ?? self) as UIViewController? else { return }
            while let presented = presenter.presentedViewController, !presented.isBeingDismissed {
                presenter = presented
            }
            guard !(presenter is UIAlertController) else { return }

            let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
            alert.addTextField { field in
                field.placeholder = placeholder
                field.text = initialText
            }
            alert.addAction(UIAlertAction(title: "取消", style: .cancel) { [weak self] _ in
                self?.activeAlert = nil
                onDismiss()
                onCancel()
            })
            alert.addAction(UIAlertAction(title: confirmTitle, style: .default) { [weak self, weak alert] _ in
                let entered = alert?.textFields?.first?.text ?? ""
                self?.activeAlert = nil
                onDismiss()
                onConfirm(entered)
            })
            activeAlert = alert
            isSchedulingPresentation = true

            let presentNow: @MainActor () -> Void = { [weak self, weak presenter] in
                guard let self else { return }
                self.isSchedulingPresentation = false
                guard self.activeAlert === alert, let presenter else { return }
                presenter.present(alert, animated: true) {
                    Task { @MainActor [weak self] in
                        if alert.presentingViewController == nil {
                            self?.activeAlert = nil
                            onDismiss()
                        }
                    }
                }
            }
            if let dismissing = presenter.presentedViewController, dismissing.isBeingDismissed {
                if let coordinator = dismissing.transitionCoordinator {
                    coordinator.animate(alongsideTransition: nil) { _ in
                        Task { @MainActor in presentNow() }
                    }
                } else {
                    DispatchQueue.main.async { presentNow() }
                }
            } else {
                presentNow()
            }
        }

        func dismissIfNeeded() {
            guard let alert = activeAlert else { return }
            activeAlert = nil
            if alert.presentingViewController != nil, !alert.isBeingDismissed {
                alert.dismiss(animated: true)
            }
        }
    }
}

extension UIViewController {
    /// True while this controller or any ancestor in its containment chain is
    /// currently being dismissed.
    @MainActor
    var isInDismissingHierarchy: Bool {
        var current: UIViewController? = self
        while let candidate = current {
            if candidate.isBeingDismissed { return true }
            current = candidate.parent
        }
        return false
    }

    /// Returns the actually presented ancestor view controller and its live
    /// `UISheetPresentationController`. Accessing `presentationController` on a
    /// non-presented child VC lazily fabricates an unattached sheet controller,
    /// so we must check `presentingViewController != nil` while walking up.
    /// Returns `nil` once dismissal begins so configurators never mutate a
    /// sheet mid-dismissal and cancel its exit animation.
    @MainActor
    func enclosingSheetPresentation() -> (controller: UIViewController, sheet: UISheetPresentationController)? {
        guard !isInDismissingHierarchy else { return nil }
        var current: UIViewController? = self
        while let candidate = current {
            if candidate.isBeingDismissed { return nil }
            if candidate.presentingViewController != nil,
               let sheet = candidate.sheetPresentationController {
                return (candidate, sheet)
            }
            current = candidate.parent
        }
        return nil
    }
}

@available(iOS 16.0, *)
private struct ReadingSheetDetentsModifier: ViewModifier {
    let detents: [ReadingSheetDetent]
    @Environment(\.dismiss) private var dismiss
    @State private var selectedDetent: PresentationDetent

    init(detents: [ReadingSheetDetent]) {
        self.detents = detents
        let initial: PresentationDetent = detents.contains(.medium) ? .medium : .large
        _selectedDetent = State(initialValue: initial)
    }

    private var detentSet: Set<PresentationDetent> {
        Set(detents.map { $0 == .medium ? PresentationDetent.medium : .large })
    }

    private var supportsBoth: Bool {
        detents.contains(.medium) && detents.contains(.large)
    }

    func body(content: Content) -> some View {
        content
            .presentationDetents(detentSet, selection: $selectedDetent)
            .background(
                ReadingSheetTopSwipeObserver(
                    supportsMedium: detents.contains(.medium),
                    isLargeActive: { selectedDetent == .large },
                    onStepToMedium: {
                        guard supportsBoth else { return }
                        selectedDetent = .medium
                    },
                    onDismissSheet: { dismiss() }
                )
            )
    }
}

private struct ReadingSheetTopSwipeObserver: UIViewControllerRepresentable {
    let supportsMedium: Bool
    let isLargeActive: () -> Bool
    let onStepToMedium: () -> Void
    let onDismissSheet: () -> Void

    func makeUIViewController(context: Context) -> Controller {
        Controller(
            supportsMedium: supportsMedium,
            isLargeActive: isLargeActive,
            onStepToMedium: onStepToMedium,
            onDismissSheet: onDismissSheet
        )
    }

    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.supportsMedium = supportsMedium
        controller.isLargeActive = isLargeActive
        controller.onStepToMedium = onStepToMedium
        controller.onDismissSheet = onDismissSheet
        controller.attachIfNeeded()
    }

    static func dismantleUIViewController(_ controller: Controller, coordinator: ()) {
        controller.teardown()
    }

    final class Controller: UIViewController, UIGestureRecognizerDelegate {
        var supportsMedium: Bool
        var isLargeActive: () -> Bool
        var onStepToMedium: () -> Void
        var onDismissSheet: () -> Void
        private weak var observedView: UIView?
        private var headerPan: UIPanGestureRecognizer?
        private var startedLarge = false
        private var peakDownwardTranslation: CGFloat = 0
        private var latestDownwardVelocity: CGFloat = 0

        init(
            supportsMedium: Bool,
            isLargeActive: @escaping () -> Bool,
            onStepToMedium: @escaping () -> Void,
            onDismissSheet: @escaping () -> Void
        ) {
            self.supportsMedium = supportsMedium
            self.isLargeActive = isLargeActive
            self.onStepToMedium = onStepToMedium
            self.onDismissSheet = onDismissSheet
            super.init(nibName: nil, bundle: nil)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func loadView() {
            view = UIView()
            view.isUserInteractionEnabled = false
        }

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            attachIfNeeded()
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            attachIfNeeded()
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            attachIfNeeded()
        }

        func teardown() {
            if let headerPan, let observedView {
                observedView.removeGestureRecognizer(headerPan)
            }
            headerPan = nil
            observedView = nil
        }

        private func sheetOwner() -> (controller: UIViewController, sheet: UISheetPresentationController)? {
            enclosingSheetPresentation()
        }

        func attachIfNeeded() {
            guard !isInDismissingHierarchy, let (owner, sheet) = sheetOwner() else { return }
            // Attach to the sheet's containerView (the stationary ancestor of
            // UIDropShadowView) so drags starting on the grabber or navigation
            // bar are always observed without being cancelled or shifted as
            // the sheet moves.
            let targetView = sheet.containerView ?? sheet.presentedView ?? owner.view!
            guard observedView !== targetView else { return }
            teardown()
            let pan = UIPanGestureRecognizer(target: self, action: #selector(handleHeaderPan(_:)))
            pan.maximumNumberOfTouches = 1
            pan.cancelsTouchesInView = false
            pan.delaysTouchesBegan = false
            pan.delaysTouchesEnded = false
            pan.delegate = self
            targetView.addGestureRecognizer(pan)
            observedView = targetView
            headerPan = pan
        }

        private func headerDragBandRect(in container: UIView, owner: UIViewController, sheet: UISheetPresentationController) -> CGRect {
            let sheetView = sheet.presentedView ?? owner.view!
            let sheetFrame = sheetView.convert(sheetView.bounds, to: container)
            func findNavBar(in view: UIView) -> UINavigationBar? {
                if let bar = view as? UINavigationBar, !bar.isHidden, bar.alpha > 0.01 { return bar }
                for child in view.subviews {
                    if let found = findNavBar(in: child) { return found }
                }
                return nil
            }
            let minY = sheetFrame.minY - 12
            let maxY: CGFloat
            if let navBar = findNavBar(in: owner.view) ?? findNavBar(in: sheetView) {
                let barRect = navBar.convert(navBar.bounds, to: container)
                maxY = max(barRect.maxY + 12, sheetFrame.minY + 84)
            } else {
                maxY = sheetFrame.minY + 84
            }
            return CGRect(x: sheetFrame.minX, y: minY, width: sheetFrame.width, height: max(maxY - minY, 84))
        }

        private func isSheetVisuallyLarge(_ sheet: UISheetPresentationController) -> Bool {
            if let presented = sheet.presentedView,
               let container = sheet.containerView,
               container.bounds.height > 0 {
                return presented.frame.minY < container.bounds.height * 0.28
            }
            return isLargeActive()
        }

        private func stepSheetToMedium(_ sheet: UISheetPresentationController) {
            onStepToMedium()
            if #available(iOS 16.0, *) {
                let targetID = sheet.detents.first(where: { $0.identifier == .medium })?.identifier
                    ?? sheet.detents.first?.identifier
                if let targetID, sheet.selectedDetentIdentifier != targetID {
                    sheet.animateChanges {
                        sheet.selectedDetentIdentifier = targetID
                    }
                }
            } else if sheet.selectedDetentIdentifier != .medium {
                sheet.animateChanges {
                    sheet.selectedDetentIdentifier = .medium
                }
            }
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard gestureRecognizer === headerPan,
                  let pan = headerPan,
                  let container = observedView,
                  let (owner, sheet) = sheetOwner() else { return false }
            let location = pan.location(in: container)
            let band = headerDragBandRect(in: container, owner: owner, sheet: sheet)
            guard band.contains(location) else { return false }
            let velocity = pan.velocity(in: container)
            guard velocity.y > 0, velocity.y > abs(velocity.x) * 1.15 else { return false }
            if let presented = sheet.presentedView, container.bounds.height > 0 {
                guard presented.frame.maxY >= container.bounds.height - 80 else { return false }
            }
            return true
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            gestureRecognizer === headerPan
        }

        @objc private func handleHeaderPan(_ pan: UIPanGestureRecognizer) {
            guard let (owner, sheet) = sheetOwner() else { return }
            let reference = sheet.containerView ?? owner.view.window ?? owner.view
            let translation = pan.translation(in: reference)
            let velocity = pan.velocity(in: reference)
            switch pan.state {
            case .began:
                startedLarge = isSheetVisuallyLarge(sheet)
                peakDownwardTranslation = max(0, translation.y)
                latestDownwardVelocity = velocity.y
            case .changed:
                peakDownwardTranslation = max(peakDownwardTranslation, translation.y)
                latestDownwardVelocity = velocity.y
            case .ended, .cancelled:
                let wasLarge = startedLarge
                let endTranslation = max(translation.y, pan.state == .cancelled ? peakDownwardTranslation : translation.y)
                let endVelocity = pan.state == .cancelled ? latestDownwardVelocity : velocity.y
                peakDownwardTranslation = 0
                latestDownwardVelocity = 0
                guard endTranslation > 24,
                      endTranslation > abs(translation.x) * 1.3,
                      endVelocity >= 0 else { return }
                let isFullDismiss = wasLarge && endTranslation > 260 && endVelocity > 1200
                let isStepDown = endVelocity > 280 || endTranslation > 95
                let isMediumDismiss = !wasLarge && (endVelocity > 360 || endTranslation > 85)
                guard isFullDismiss || isStepDown || isMediumDismiss else { return }
                let supportsMedium = self.supportsMedium
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self, weak owner, weak sheet] in
                    guard let self, let owner, let sheet,
                          !owner.isBeingDismissed,
                          owner.presentingViewController != nil else { return }
                    if wasLarge {
                        if isFullDismiss {
                            self.onDismissSheet()
                        } else if isStepDown, supportsMedium, self.isSheetVisuallyLarge(sheet) {
                            self.stepSheetToMedium(sheet)
                        }
                    } else if isMediumDismiss, !self.isSheetVisuallyLarge(sheet) {
                        self.onDismissSheet()
                    }
                }
            default:
                break
            }
        }
    }
}

private struct ReadingLegacyDetentsConfiguration: UIViewControllerRepresentable {
    let detents: [ReadingSheetDetent]

    func makeUIViewController(context: Context) -> Controller { Controller(detents: detents) }
    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.detents = detents
        controller.applyIfNeeded()
    }

    final class Controller: UIViewController {
        var detents: [ReadingSheetDetent]
        private weak var configuredSheet: UISheetPresentationController?
        private var appliedDetents: [ReadingSheetDetent]?

        init(detents: [ReadingSheetDetent]) {
            self.detents = detents
            super.init(nibName: nil, bundle: nil)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        override func loadView() { view = UIView(); view.isUserInteractionEnabled = false }
        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            if parent != nil { applyIfNeeded() }
        }
        override func viewWillAppear(_ animated: Bool) { super.viewWillAppear(animated); applyIfNeeded() }
        override func viewDidLayoutSubviews() { super.viewDidLayoutSubviews(); applyIfNeeded() }

        func applyIfNeeded() {
            guard !isInDismissingHierarchy, let (_, sheet) = enclosingSheetPresentation() else { return }
            if configuredSheet === sheet, appliedDetents == detents { return }
            let desired: [UISheetPresentationController.Detent] = detents.map { $0 == .medium ? .medium() : .large() }
            if sheet.detents != desired {
                sheet.detents = desired
            }
            configuredSheet = sheet
            appliedDetents = detents
        }
    }
}

private struct ReadingUIKitConfiguration: UIViewControllerRepresentable {
    let configure: @MainActor (UIViewController) -> Void

    func makeUIViewController(context: Context) -> Controller { Controller(configure: configure) }
    func updateUIViewController(_ controller: Controller, context: Context) { controller.configure = configure }

    final class Controller: UIViewController {
        var configure: @MainActor (UIViewController) -> Void

        init(configure: @escaping @MainActor (UIViewController) -> Void) {
            self.configure = configure
            super.init(nibName: nil, bundle: nil)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        override func loadView() { view = UIView(); view.isUserInteractionEnabled = false }
        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            if !isInDismissingHierarchy { configure(self) }
        }
        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            if !isInDismissingHierarchy { configure(self) }
        }

        override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
            super.traitCollectionDidChange(previousTraitCollection)
            if isViewLoaded, !isInDismissingHierarchy,
               traitCollection.hasDifferentColorAppearance(comparedTo: previousTraitCollection) {
                configure(self)
            }
        }
    }
}

@MainActor
private final class ReadingHiddenTabBarCoordinator {
    static let shared = ReadingHiddenTabBarCoordinator()

    private struct WeakHolder {
        weak var controller: UIViewController?
    }

    private final class BarState {
        weak var bar: UITabBar?
        let originalIsHidden: Bool
        var holders: [UUID: WeakHolder] = [:]

        init(bar: UITabBar, originalIsHidden: Bool) {
            self.bar = bar
            self.originalIsHidden = originalIsHidden
        }
    }

    private var states: [ObjectIdentifier: BarState] = [:]

    func acquire(bar: UITabBar, for controller: UIViewController, token: UUID) {
        let barID = ObjectIdentifier(bar)
        pruneDeadHolders()
        let state: BarState
        if let existing = states[barID], existing.bar === bar {
            state = existing
        } else {
            state = BarState(bar: bar, originalIsHidden: bar.isHidden)
            states[barID] = state
        }
        state.holders[token] = WeakHolder(controller: controller)
        if !bar.isHidden {
            bar.isHidden = true
        }
    }

    func release(bar: UITabBar?, token: UUID) {
        if let bar {
            states[ObjectIdentifier(bar)]?.holders.removeValue(forKey: token)
        } else {
            for state in states.values {
                state.holders.removeValue(forKey: token)
            }
        }
        pruneDeadHolders()
    }

    private func pruneDeadHolders() {
        for (barID, state) in states {
            guard let bar = state.bar else {
                states.removeValue(forKey: barID)
                continue
            }
            state.holders = state.holders.filter { $0.value.controller != nil }
            if state.holders.isEmpty {
                bar.isHidden = state.originalIsHidden
                bar.setNeedsLayout()
                bar.superview?.setNeedsLayout()
                states.removeValue(forKey: barID)
            }
        }
    }
}

struct ReadingHiddenTabBar: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> Controller { Controller() }
    func updateUIViewController(_ controller: Controller, context: Context) {}

    static func dismantleUIViewController(_ controller: Controller, coordinator: ()) {
        controller.releaseTabBar()
    }

    final class Controller: UIViewController {
        private let token = UUID()
        private weak var hiddenBar: UITabBar?
        private var wantsHidden = false

        deinit {
            let token = token
            Task { @MainActor in
                ReadingHiddenTabBarCoordinator.shared.release(bar: nil, token: token)
            }
        }

        override func loadView() { view = UIView(); view.isUserInteractionEnabled = false }

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            wantsHidden = true
            acquireTabBar()
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            wantsHidden = true
            acquireTabBar()
        }

        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            if parent == nil {
                wantsHidden = false
                releaseTabBar()
            } else if wantsHidden {
                acquireTabBar()
            }
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            wantsHidden = false
            releaseTabBar()
            transitionCoordinator?.animate(alongsideTransition: nil) { [weak self] context in
                guard let self else { return }
                if context.isCancelled, self.parent != nil, self.viewIfLoaded?.window != nil {
                    self.wantsHidden = true
                    self.acquireTabBar()
                } else if !context.isCancelled {
                    self.wantsHidden = false
                    self.releaseTabBar()
                }
            }
        }

        override func viewDidDisappear(_ animated: Bool) {
            super.viewDidDisappear(animated)
            wantsHidden = false
            releaseTabBar()
        }

        func acquireTabBar() {
            guard let bar = tabBarController?.tabBar else { return }
            if let existing = hiddenBar, existing !== bar {
                ReadingHiddenTabBarCoordinator.shared.release(bar: existing, token: token)
            }
            hiddenBar = bar
            ReadingHiddenTabBarCoordinator.shared.acquire(bar: bar, for: self, token: token)
        }

        func releaseTabBar() {
            let bar = hiddenBar
            hiddenBar = nil
            ReadingHiddenTabBarCoordinator.shared.release(bar: bar, token: token)
        }
    }
}
