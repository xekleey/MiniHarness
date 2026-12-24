import Testing
@testable import MiniRuntimeSPI
import MiniRuntimeTesting

@Suite("MiniRuntimeSPI Baseline")
struct MiniRuntimeSPIBaselineTests {
    @Test("SPI metadata exposes module identity")
    func moduleMetadata() {
        #expect(MiniRuntimeSPIMetadata.moduleName == "MiniRuntimeSPI")
        #expect(MiniRuntimeTestingMetadata.targetSPIName == "MiniRuntimeSPI")
    }
}
