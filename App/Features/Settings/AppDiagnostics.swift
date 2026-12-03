import Foundation
import MetricKit
import UIKit

final class AppDiagnostics: NSObject, MXMetricManagerSubscriber, @unchecked Sendable {
    static let shared = AppDiagnostics()
    @MainActor private var logFlushTaskID = UIBackgroundTaskIdentifier.invalid

    func start() {
        MXMetricManager.shared.add(self)
        DiagnosticLog.shared.record(category: "应用", message: "启动 \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")")
    }

    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        for payload in payloads {
            for crash in payload.crashDiagnostics ?? [] {
                DiagnosticLog.shared.record(.error, category: "系统诊断", message: "崩溃诊断：\(String(decoding: crash.jsonRepresentation(), as: UTF8.self))")
            }
            for hang in payload.hangDiagnostics ?? [] {
                DiagnosticLog.shared.record(.warning, category: "系统诊断", message: "卡顿诊断：\(String(decoding: hang.jsonRepresentation(), as: UTF8.self))")
            }
        }
        Task { try? await DiagnosticLog.shared.flush() }
    }

    @MainActor func flushBeforeSuspension() {
        guard logFlushTaskID == .invalid else { return }
        logFlushTaskID = UIApplication.shared.beginBackgroundTask(withName: "Save diagnostic log") { [weak self] in
            guard let self else { return }
            endLogFlushTask(logFlushTaskID)
        }
        let taskID = logFlushTaskID
        Task {
            defer { endLogFlushTask(taskID) }
            try? await DiagnosticLog.shared.flush()
        }
    }

    @MainActor private func endLogFlushTask(_ taskID: UIBackgroundTaskIdentifier) {
        guard taskID != .invalid, logFlushTaskID == taskID else { return }
        logFlushTaskID = .invalid
        UIApplication.shared.endBackgroundTask(taskID)
    }
}
