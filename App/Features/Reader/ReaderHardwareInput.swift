import GameController
import SwiftUI
import UIKit

struct ReaderHardwareInputView: UIViewControllerRepresentable {
    let input: ReaderPageInput
    let isActive: Bool
    var reversedHorizontal = false

    func makeUIViewController(context: Context) -> Controller { Controller() }

    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.configure(self)
    }

    static func dismantleUIViewController(_ controller: Controller, coordinator: Void) {
        controller.stop()
    }

    final class Controller: UIViewController {
        private static let keys: [String: HardwarePagingKey] = [
            UIKeyCommand.inputUpArrow: .upArrow, UIKeyCommand.inputDownArrow: .downArrow,
            UIKeyCommand.inputLeftArrow: .leftArrow, UIKeyCommand.inputRightArrow: .rightArrow,
            UIKeyCommand.inputPageUp: .pageUp, UIKeyCommand.inputPageDown: .pageDown,
            " ": .space, "\r": .enter
        ]
        private lazy var commands = Self.keys.keys.map {
            let command = UIKeyCommand(input: $0, modifierFlags: [], action: #selector(handleCommand(_:)))
            command.wantsPriorityOverSystemBehavior = true
            command.allowsAutomaticMirroring = false
            return command
        }

        private weak var input: ReaderPageInput?
        private var reversedHorizontal = false
        private var isActive = false
        private var isVisible = false
        private var throttle = HardwarePagingThrottle()
        private var observers: [NSObjectProtocol] = []

        // Button handlers belong to the physical device, shared by all reader windows.
        private static weak var gamepadOwner: Controller?
        private var buttons: [GCControllerButtonInput] = []

        override func loadView() {
            view = UIView()
            view.isUserInteractionEnabled = false
            view.accessibilityElementsHidden = true
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            isVisible = true
            updateListening()
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            isVisible = false
            stop()
        }

        func configure(_ configuration: ReaderHardwareInputView) {
            input = configuration.input
            isActive = configuration.isActive
            reversedHorizontal = configuration.reversedHorizontal
            updateListening()
        }

        override var canBecomeFirstResponder: Bool {
            guard isActive, isVisible, !observers.isEmpty, let window = viewIfLoaded?.window, window.isKeyWindow,
                  presentedViewController?.isBeingDismissed != false else { return false }
            return !window.hasFocusedReaderEditor
        }

        override var keyCommands: [UIKeyCommand]? {
            isFirstResponder && canBecomeFirstResponder ? commands : nil
        }

        @objc private func handleCommand(_ command: UIKeyCommand) {
            guard let input = command.input, let key = Self.keys[input] else { return }
            handle(key)
        }

        private func handle(_ key: HardwarePagingKey) {
            guard isFirstResponder, canBecomeFirstResponder, let turn = input?.turn,
                  let direction = HardwarePagingMapper.direction(for: key, reversedHorizontal: reversedHorizontal),
                  throttle.shouldAccept(at: ProcessInfo.processInfo.systemUptime) else { return }
            turn(direction)
        }

        private func updateListening() {
            guard isVisible, isActive else { stop(); return }
            if observers.isEmpty {
                let center = NotificationCenter.default
                for name in [UIWindow.didBecomeKeyNotification, UIWindow.didResignKeyNotification,
                             UITextField.textDidBeginEditingNotification, UITextField.textDidEndEditingNotification,
                             UITextView.textDidBeginEditingNotification, UITextView.textDidEndEditingNotification] {
                    observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                        Task { @MainActor in self?.refreshFocus() }
                    })
                }
                for name in [Notification.Name.GCControllerDidConnect, .GCControllerDidDisconnect] {
                    observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                        Task { @MainActor in
                            guard let self, Self.gamepadOwner === self else { return }
                            self.bindGamepads()
                        }
                    })
                }
            }
            // Let UIKit finish presenting the reader, including Readium's own responder setup.
            if !isFirstResponder {
                DispatchQueue.main.async { [weak self] in self?.refreshFocus() }
            }
        }

        private func refreshFocus() {
            guard canBecomeFirstResponder, isFirstResponder || becomeFirstResponder() else {
                releaseFocus()
                return
            }
            if Self.gamepadOwner !== self { bindGamepads() }
        }

        private func releaseFocus() {
            if isFirstResponder { resignFirstResponder() }
            unbindGamepads()
        }

        func stop() {
            observers.forEach { NotificationCenter.default.removeObserver($0) }
            observers.removeAll()
            throttle = HardwarePagingThrottle()
            releaseFocus()
        }

        private func bindGamepads() {
            Self.gamepadOwner?.unbindGamepads()
            Self.gamepadOwner = self
            for controller in GCController.controllers() {
                if let pad = controller.extendedGamepad {
                    bind(pad.dpad)
                    bind(pad.leftThumbstick)
                    bind(pad.leftShoulder, .gamepadLeftShoulder)
                    bind(pad.rightShoulder, .gamepadRightShoulder)
                    bind(pad.buttonA, .gamepadButtonA)
                    bind(pad.buttonB, .gamepadButtonB)
                } else if let pad = controller.microGamepad {
                    bind(pad.dpad)
                    bind(pad.buttonA, .gamepadButtonA)
                    // The micro profile names its secondary action X.
                    bind(pad.buttonX, .gamepadButtonB)
                }
            }
        }

        private func bind(_ pad: GCControllerDirectionPad) {
            bind(pad.up, .gamepadUp)
            bind(pad.down, .gamepadDown)
            bind(pad.left, .gamepadLeft)
            bind(pad.right, .gamepadRight)
        }

        private func bind(_ button: GCControllerButtonInput, _ key: HardwarePagingKey) {
            buttons.append(button)
            button.pressedChangedHandler = { @Sendable [weak self] _, _, pressed in
                guard pressed else { return }
                Task { @MainActor in
                    guard let self, Self.gamepadOwner === self else { return }
                    self.handle(key)
                }
            }
        }

        private func unbindGamepads() {
            guard Self.gamepadOwner === self else { return }
            for button in buttons { button.pressedChangedHandler = nil }
            buttons.removeAll()
            Self.gamepadOwner = nil
        }
    }
}

private extension UIView {
    var hasFocusedReaderEditor: Bool {
        if isFirstResponder, self is UITextField || self is UITextView { return true }
        return subviews.contains(where: \.hasFocusedReaderEditor)
    }
}
