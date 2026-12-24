import Foundation

/// Pure mathematical bounded credit ledger for pull-based streaming backpressure.
///
/// Overflow-safe: uses subtraction headroom checks, clamps consumption to actual buffered bytes,
/// and preserves unacknowledged remainder when flushing chunks larger than `UInt32.max`.
struct BoundedCreditLedger: Sendable, Equatable {
    let maxBufferedBytes: Int
    let refillThresholdBytes: Int
    private(set) var bufferedBytes: Int = 0
    private(set) var unackedBytes: UInt64 = 0

    init(maxBufferedBytes: Int, refillThresholdBytes: Int) {
        self.maxBufferedBytes = max(1, maxBufferedBytes)
        self.refillThresholdBytes = max(1, min(refillThresholdBytes, self.maxBufferedBytes))
    }

    /// Attempts to account for `byteCount` newly arrived bytes without integer overflow.
    mutating func tryAcceptIncoming(_ byteCount: Int) -> Bool {
        guard byteCount >= 0 else { return false }
        let headroom = maxBufferedBytes - bufferedBytes
        guard byteCount <= headroom else {
            return false
        }
        bufferedBytes += byteCount
        return true
    }

    /// Accounts for `byteCount` dropped bytes (e.g. PTY scrollback eviction) without crediting consumption.
    mutating func recordDropped(_ byteCount: Int) {
        guard byteCount > 0 else { return }
        bufferedBytes = max(0, bufferedBytes - min(byteCount, bufferedBytes))
    }

    /// Records `byteCount` bytes handed to the pull consumer (clamped to `bufferedBytes`) and returns
    /// a `UInt32` credit chunk when `unackedBytes >= refillThresholdBytes`, retaining any remainder.
    mutating func recordConsumed(_ byteCount: Int) -> UInt32 {
        guard byteCount > 0 else { return 0 }
        let actual = min(byteCount, bufferedBytes)
        guard actual > 0 else { return 0 }
        bufferedBytes -= actual
        let (sum, overflow) = unackedBytes.addingReportingOverflow(UInt64(actual))
        unackedBytes = overflow ? UInt64.max : sum
        guard unackedBytes >= UInt64(refillThresholdBytes) else { return 0 }
        return popCreditChunk()
    }

    /// Pops up to `UInt32.max` unacknowledged bytes, retaining any remainder for subsequent flushes.
    mutating func flushPendingCredit() -> UInt32 {
        guard unackedBytes > 0 else { return 0 }
        return popCreditChunk()
    }

    private mutating func popCreditChunk() -> UInt32 {
        let chunk = min(unackedBytes, UInt64(UInt32.max))
        unackedBytes -= chunk
        return UInt32(chunk)
    }
}
