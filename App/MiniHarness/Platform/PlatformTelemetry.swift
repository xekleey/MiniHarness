import Darwin
import Foundation
import MiniRuntimeSPI
import os
#if canImport(UIKit)
import UIKit
#endif
#if canImport(UserNotifications)
import UserNotifications
#endif

// MARK: - Thermal & Memory Telemetry Types

enum ThermalLevel: String, Sendable, Codable, Equatable, Hashable, Comparable {
    case nominal
    case fair
    case serious
    case critical

    private var rank: Int {
        switch self {
        case .nominal: return 0
        case .fair: return 1
        case .serious: return 2
        case .critical: return 3
        }
    }

    static func < (lhs: ThermalLevel, rhs: ThermalLevel) -> Bool {
        lhs.rank < rhs.rank
    }

    init(processInfoState: ProcessInfo.ThermalState) {
        switch processInfoState {
        case .nominal: self = .nominal
        case .fair: self = .fair
        case .serious: self = .serious
        case .critical: self = .critical
        @unknown default: self = .serious
        }
    }
}

enum MemoryTelemetryAvailability: String, Sendable, Codable, Equatable, Hashable {
    /// Real `os_proc_available_memory()` Jetsam headroom is available.
    case live
    /// Host kernel does not expose Jetsam headroom (`os_proc_available_memory() == 0`, e.g. iOS Simulator).
    case unavailableOnHost = "unavailable_on_host"
}

struct MemoryTelemetrySample: Sendable, Codable, Equatable {
    let availableBytes: UInt64?
    let physicalFootprintBytes: UInt64
    let jetsamLimitBytes: UInt64?
    let thermalState: ThermalLevel
    let availability: MemoryTelemetryAvailability
    let sampledAt: Date

    var headroomRatio: Double? {
        guard let availableBytes, let jetsamLimitBytes, jetsamLimitBytes > 0 else {
            return nil
        }
        return min(1.0, max(0.0, Double(availableBytes) / Double(jetsamLimitBytes)))
    }

    init(
        availableBytes: UInt64?,
        physicalFootprintBytes: UInt64,
        jetsamLimitBytes: UInt64? = nil,
        thermalState: ThermalLevel = .nominal,
        sampledAt: Date = Date()
    ) {
        self.availableBytes = availableBytes
        self.physicalFootprintBytes = physicalFootprintBytes
        if let jetsamLimitBytes {
            self.jetsamLimitBytes = jetsamLimitBytes
        } else if let availableBytes {
            self.jetsamLimitBytes = physicalFootprintBytes &+ availableBytes
        } else {
            self.jetsamLimitBytes = nil
        }
        self.thermalState = thermalState
        self.availability = availableBytes != nil ? .live : .unavailableOnHost
        self.sampledAt = sampledAt
    }
}

protocol MemoryTelemetryProvider: Sendable {
    func sample() -> MemoryTelemetrySample
}

/// Production iOS memory and thermal sampler reading `os_proc_available_memory()`,
/// Mach `TASK_VM_INFO.phys_footprint`, and `ProcessInfo.processInfo.thermalState`.
///
/// Explicitly reports `availableBytes = nil` (`.unavailableOnHost`) when the kernel returns `0`
/// (such as on iOS Simulator) rather than fabricating synthetic headroom numbers.
struct IOSMemoryTelemetryProvider: MemoryTelemetryProvider {
    func sample() -> MemoryTelemetrySample {
        let rawAvailable = UInt64(os_proc_available_memory())
        let availableBytes: UInt64? = rawAvailable > 0 ? rawAvailable : nil
        let footprintBytes = Self.readPhysicalFootprintBytes()
        let thermal = ThermalLevel(processInfoState: ProcessInfo.processInfo.thermalState)
        return MemoryTelemetrySample(
            availableBytes: availableBytes,
            physicalFootprintBytes: footprintBytes,
            thermalState: thermal
        )
    }

    private static func readPhysicalFootprintBytes() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.stride / MemoryLayout<natural_t>.stride
        )
        let result = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }
        return info.phys_footprint
    }
}

// MARK: - Runtime Platform Integration Protocols

struct RuntimeKernelMetrics: Sendable, Codable, Equatable {
    let liveProcessCount: Int64
    let guestSyscallCount: UInt64
    let isMemoryBrakeActive: Bool

    init(
        liveProcessCount: Int64,
        guestSyscallCount: UInt64,
        isMemoryBrakeActive: Bool = false
    ) {
        self.liveProcessCount = liveProcessCount
        self.guestSyscallCount = guestSyscallCount
        self.isMemoryBrakeActive = isMemoryBrakeActive
    }
}

/// Optional host-platform bridge implemented by in-process local kernel runtimes
/// to synchronously refresh the kernel's Footprint Mode timestamp on foreground resume
/// and expose read-only kernel diagnostic counters.
protocol RuntimeKernelMemoryBridge: Sendable {
    nonisolated func refreshKernelMemoryStatusSynchronously()
    func readKernelMetrics() async -> RuntimeKernelMetrics?
}

/// Optional host-platform capability implemented by runtimes requiring DNS/resolver refresh
/// on iOS network path transitions.
protocol RuntimeNetworkSyncCapable: Sendable {
    func syncNetworkConfiguration() async -> Result<Void, Error>
}

// MARK: - Background Task Controller Abstraction

struct BackgroundTaskHandle: Sendable, Codable, Equatable, Hashable {
    let rawValue: Int
}

protocol BackgroundTaskController: Sendable {
    func beginTask(name: String, expirationHandler: @escaping @Sendable () -> Void) async -> BackgroundTaskHandle?
    func endTask(_ handle: BackgroundTaskHandle) async
    /// Returns finite remaining background execution time in seconds, or `nil` when unbounded/unavailable.
    func remainingBackgroundTimeSeconds() async -> TimeInterval?
}

#if canImport(UIKit)
/// Production UIKit adapter around `UIApplication.shared.beginBackgroundTask` / `endBackgroundTask`.
final class UIKitBackgroundTaskController: BackgroundTaskController {
    func beginTask(name: String, expirationHandler: @escaping @Sendable () -> Void) async -> BackgroundTaskHandle? {
        await MainActor.run {
            let identifier = UIApplication.shared.beginBackgroundTask(withName: name) {
                expirationHandler()
            }
            guard identifier != .invalid else {
                return nil
            }
            return BackgroundTaskHandle(rawValue: identifier.rawValue)
        }
    }

    func endTask(_ handle: BackgroundTaskHandle) async {
        await MainActor.run {
            let identifier = UIBackgroundTaskIdentifier(rawValue: handle.rawValue)
            guard identifier != .invalid else { return }
            UIApplication.shared.endBackgroundTask(identifier)
        }
    }

    func remainingBackgroundTimeSeconds() async -> TimeInterval? {
        await MainActor.run {
            let remaining = UIApplication.shared.backgroundTimeRemaining
            guard remaining.isFinite, remaining < 3_600.0 else {
                return nil
            }
            return max(0, remaining)
        }
    }
}
#endif

// MARK: - Local Notification Scheduler Abstraction

enum NotificationAuthState: String, Sendable, Codable, Equatable {
    case authorized
    case denied
    case notDetermined = "not_determined"
    case unavailable
}

enum TaskNotificationKind: String, Sendable, Codable, Equatable {
    case completed
    case failed
    case paused
}

enum NotificationDeliveryOutcome: String, Sendable, Codable, Equatable {
    case scheduled
    case skippedNotAuthorized = "skipped_not_authorized"
    case failed
}

protocol UserNotificationScheduler: Sendable {
    func authorizationStatus() async -> NotificationAuthState
    func requestAuthorizationIfNeeded() async -> Bool
    func scheduleTaskNotification(
        kind: TaskNotificationKind,
        title: String,
        body: String,
        identifier: String
    ) async -> NotificationDeliveryOutcome
    func scheduleBackgroundPauseNotification(
        title: String,
        body: String,
        identifier: String
    ) async -> NotificationDeliveryOutcome
}

extension UserNotificationScheduler {
    func authorizationStatus() async -> NotificationAuthState {
        .authorized
    }

    func requestAuthorizationIfNeeded() async -> Bool {
        true
    }

    func scheduleTaskNotification(
        kind: TaskNotificationKind,
        title: String,
        body: String,
        identifier: String
    ) async -> NotificationDeliveryOutcome {
        await scheduleBackgroundPauseNotification(title: title, body: body, identifier: identifier)
    }
}

#if canImport(UserNotifications)
struct UNUserNotificationScheduler: UserNotificationScheduler {
    func authorizationStatus() async -> NotificationAuthState {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        switch settings.authorizationStatus {
        case .authorized, .provisional, .ephemeral:
            return .authorized
        case .denied:
            return .denied
        case .notDetermined:
            return .notDetermined
        @unknown default:
            return .unavailable
        }
    }

    func requestAuthorizationIfNeeded() async -> Bool {
        let center = UNUserNotificationCenter.current()
        let current = await authorizationStatus()
        switch current {
        case .authorized:
            return true
        case .denied, .unavailable:
            return false
        case .notDetermined:
            do {
                return try await center.requestAuthorization(options: [.alert, .sound, .badge])
            } catch {
                return false
            }
        }
    }

    func scheduleTaskNotification(
        kind: TaskNotificationKind,
        title: String,
        body: String,
        identifier: String
    ) async -> NotificationDeliveryOutcome {
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        switch settings.authorizationStatus {
        case .authorized, .provisional, .ephemeral:
            break
        default:
            return .skippedNotAuthorized
        }

        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.userInfo = ["task_notification_kind": kind.rawValue]

        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
        do {
            try await center.add(request)
            return .scheduled
        } catch {
            return .failed
        }
    }

    func scheduleBackgroundPauseNotification(
        title: String,
        body: String,
        identifier: String
    ) async -> NotificationDeliveryOutcome {
        await scheduleTaskNotification(
            kind: .paused,
            title: title,
            body: body,
            identifier: identifier
        )
    }
}
#endif
