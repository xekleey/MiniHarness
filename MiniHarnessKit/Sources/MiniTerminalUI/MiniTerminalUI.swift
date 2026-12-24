import Foundation
import MiniRuntimeSPI

/// Namespace marker for the runtime-agnostic terminal rendering module.
public enum MiniTerminalUIMetadata: Sendable {
    public static let moduleName = "MiniTerminalUI"
    public static let runtimeSPIName = MiniRuntimeSPIMetadata.moduleName
}
