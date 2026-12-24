import Foundation
import MiniAgentCore

/// Unified container owning MiniHarness's iOS observability primitives:
/// - `CrashBreadcrumbs` (redacted fixed-size ring buffer + crash journal + optional fatal signal hooks)
/// - `PerfTrace` (`OSSignposter` + rolling latency summaries)
/// - `HangDetector` (dedicated watchdog thread for main RunLoop responsiveness)
final class DiagnosticsCenter: Sendable {
    let redactor: Redactor
    let breadcrumbs: CrashBreadcrumbs
    let perfTrace: PerfTrace
    let hangDetector: HangDetector

    init(
        redactor: Redactor,
        storageDirectory: URL? = nil,
        hangThresholdSeconds: TimeInterval = HangDetector.defaultThresholdSeconds,
        attachFatalSignalRecorder: Bool = false
    ) {
        self.redactor = redactor
        self.breadcrumbs = CrashBreadcrumbs(
            redactor: redactor,
            storageDirectory: storageDirectory,
            attachToFatalSignalRecorder: attachFatalSignalRecorder
        )
        self.perfTrace = PerfTrace()
        self.hangDetector = HangDetector(
            thresholdSeconds: hangThresholdSeconds,
            breadcrumbs: breadcrumbs,
            perfTrace: perfTrace
        )
    }

    func startMonitoring(installFatalSignalHandlers: Bool = true) {
        if installFatalSignalHandlers {
            FatalSignalRecorder.install()
        }
        hangDetector.start()
        breadcrumbs.record(
            category: .diagnostics,
            severity: .info,
            message: "DiagnosticsCenter monitoring started",
            metadata: [
                "fatal_signals": installFatalSignalHandlers ? "installed" : "disabled",
                "previous_trail_present": breadcrumbs.previousSessionTrail() != nil ? "true" : "false",
            ]
        )
    }

    func stopMonitoring() {
        hangDetector.stop()
        FatalSignalRecorder.uninstall()
    }

    static func defaultDiagnosticsDirectory() -> URL? {
        try? RuntimeFactory.defaultStorageBaseDirectory()
            .appendingPathComponent("Diagnostics", isDirectory: true)
    }
}
