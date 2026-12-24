import Testing
@testable import MiniTerminalUI
import MiniRuntimeSPI
import MiniRuntimeTesting

@Suite("MiniTerminalUI Baseline")
struct MiniTerminalUIBaselineTests {
    @Test("TerminalUI links strictly against MiniRuntimeSPI")
    func terminalUIMetadata() {
        #expect(MiniTerminalUIMetadata.moduleName == "MiniTerminalUI")
        #expect(MiniTerminalUIMetadata.runtimeSPIName == "MiniRuntimeSPI")
        #expect(MiniRuntimeTestingMetadata.moduleName == "MiniRuntimeTesting")
    }
}
