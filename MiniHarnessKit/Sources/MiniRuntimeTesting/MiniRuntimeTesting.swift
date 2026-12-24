import Foundation
import MiniRuntimeSPI

/// Shared test helpers and cross-backend contract verification entrypoints.
public enum MiniRuntimeTestingMetadata: Sendable {
    public static let moduleName = "MiniRuntimeTesting"
    public static let targetSPIName = MiniRuntimeSPIMetadata.moduleName
}
