import Foundation
#if canImport(UIKit)
import UIKit
#endif

@MainActor
protocol IdleTimerApplying: AnyObject {
    var isIdleTimerDisabled: Bool { get set }
}

#if canImport(UIKit)
@MainActor
final class UIKitIdleTimerApplier: IdleTimerApplying {
    var isIdleTimerDisabled: Bool {
        get { UIApplication.shared.isIdleTimerDisabled }
        set { UIApplication.shared.isIdleTimerDisabled = newValue }
    }
}
#endif

/// Single writer of `UIApplication.shared.isIdleTimerDisabled` backed by named owner leases.
/// Prevents independent features (active agent execution, manual TTS playback) from clobbering
/// each other's wake lock, and re-asserts the live OS value on every foreground return.
@MainActor
final class IdleTimerLease {
    enum Owner: String, CaseIterable, Hashable, Sendable {
        case activeExecution
        case manualSpeech
    }

    private let applier: any IdleTimerApplying
    private(set) var holders: Set<Owner> = []

    init(applier: any IdleTimerApplying = UIKitIdleTimerApplier()) {
        self.applier = applier
    }

    var isAnyHeld: Bool {
        !holders.isEmpty
    }

    func isHeld(_ owner: Owner) -> Bool {
        holders.contains(owner)
    }

    /// Acquires (`held == true`) or releases (`held == false`) the owner's lease. Idempotent.
    func set(_ owner: Owner, held: Bool) {
        if held {
            holders.insert(owner)
        } else {
            holders.remove(owner)
        }
        apply()
    }

    /// Re-compares against the live OS flag after returning from background, where iOS may reset it.
    func reapply() {
        apply()
    }

    func releaseAll() {
        holders.removeAll()
        apply()
    }

    private func apply() {
        let desired = !holders.isEmpty
        if applier.isIdleTimerDisabled != desired {
            applier.isIdleTimerDisabled = desired
        }
    }
}
