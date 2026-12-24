import Testing
@testable import MiniAgentCore
import MiniRuntimeSPI
import MiniRuntimeTesting

@Suite("MiniAgentCore Baseline")
struct MiniAgentCoreBaselineTests {
    @Test("AgentCore links strictly against MiniRuntimeSPI")
    func coreMetadata() {
        #expect(MiniAgentCoreMetadata.moduleName == "MiniAgentCore")
        #expect(MiniAgentCoreMetadata.runtimeSPIName == MiniRuntimeSPIMetadata.moduleName)
        #expect(MiniRuntimeTestingMetadata.moduleName == "MiniRuntimeTesting")
    }
}
