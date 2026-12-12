import UIKit
import XCTest
@testable import Legado

@MainActor
final class ReaderHardwareInputTests: XCTestCase {
    func testCommandsFollowActivationAndReadingDirection() async throws {
        let input = ReaderPageInput()
        var turns: [Int] = []
        input.turn = { turns.append($0) }
        let controller = ReaderHardwareInputView.Controller()
        controller.configure(.init(input: input, isActive: false))
        let window = try show(controller)
        defer { window.isHidden = true }
        await nextRunLoop()
        XCTAssertFalse(controller.canBecomeFirstResponder)
        XCTAssertFalse(controller.isFirstResponder)
        XCTAssertNil(controller.keyCommands)

        controller.configure(.init(input: input, isActive: true, reversedHorizontal: true))
        try await waitForFocus(controller)
        let commands = try XCTUnwrap(controller.keyCommands)
        XCTAssertEqual(Set(commands.compactMap(\.input)), [
            UIKeyCommand.inputUpArrow, UIKeyCommand.inputDownArrow, UIKeyCommand.inputRightArrow,
            UIKeyCommand.inputLeftArrow, UIKeyCommand.inputPageUp, UIKeyCommand.inputPageDown, " ", "\r"
        ])
        XCTAssertTrue(commands.allSatisfy { $0.modifierFlags.isEmpty && $0.wantsPriorityOverSystemBehavior })
        let left = try XCTUnwrap(commands.first { $0.input == UIKeyCommand.inputLeftArrow })
        let action = try XCTUnwrap(left.action)
        XCTAssertTrue(UIApplication.shared.sendAction(action, to: nil, from: left, for: nil))
        XCTAssertEqual(turns, [1])
        controller.configure(.init(input: input, isActive: false))
        XCTAssertFalse(controller.isFirstResponder)
        XCTAssertNil(controller.keyCommands)
        UIApplication.shared.sendAction(action, to: controller, from: left, for: nil)
        XCTAssertEqual(turns, [1])

        controller.configure(.init(input: input, isActive: true))
        try await waitForFocus(controller)
        XCTAssertTrue(UIApplication.shared.sendAction(action, to: nil, from: left, for: nil))
        XCTAssertEqual(turns, [1, -1])
    }

    func testEditorsKeepFocusAndDismantleCancelsPendingActivation() async throws {
        let controller = ReaderHardwareInputView.Controller()
        let input = ReaderPageInput()
        let window = try show(controller)
        defer { window.isHidden = true }
        await nextRunLoop()
        for editor in [UITextField(), UITextView()] as [UIView] {
            window.addSubview(editor)
            XCTAssertTrue(editor.becomeFirstResponder())
            controller.configure(.init(input: input, isActive: true))
            await nextRunLoop()
            XCTAssertTrue(editor.isFirstResponder)
            XCTAssertFalse(controller.canBecomeFirstResponder)
            XCTAssertNil(controller.keyCommands)
            editor.resignFirstResponder()
            editor.removeFromSuperview()
            try await waitForFocus(controller)
        }
        controller.configure(.init(input: input, isActive: false))
        controller.configure(.init(input: input, isActive: true))
        ReaderHardwareInputView.dismantleUIViewController(controller, coordinator: ())
        await nextRunLoop()
        XCTAssertFalse(controller.isFirstResponder)
        XCTAssertNil(controller.keyCommands)
    }

    private func show(_ controller: UIViewController) throws -> UIWindow {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        return window
    }

    private func waitForFocus(_ controller: UIViewController, file: StaticString = #filePath, line: UInt = #line) async throws {
        // Window appearance and the subsequent responder setup can span multiple run loops.
        for _ in 0..<100 {
            if controller.isFirstResponder { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(controller.isFirstResponder, "Reader did not receive keyboard focus", file: file, line: line)
    }

    private func nextRunLoop() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }
}
