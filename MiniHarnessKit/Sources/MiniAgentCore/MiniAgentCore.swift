import Foundation
import MiniRuntimeSPI

/// Namespace marker for the MiniHarness pure-Swift agent orchestration core.
public enum MiniAgentCoreMetadata: Sendable {
    public static let moduleName = "MiniAgentCore"
    public static let runtimeSPIName = MiniRuntimeSPIMetadata.moduleName
}
