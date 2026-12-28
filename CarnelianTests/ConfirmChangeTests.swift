import Foundation
import Testing
@testable import Carnelian

@MainActor
struct ConfirmChangeTests {
    @Test func theActionRunsOnceAfterADoubleTap() async {
        var performed = 0
        var closed = 0
        let run = ChangeRun(ChangeWarning(
            title: "Delete peer?", consequence: "Gone.", selfLockout: nil, actionTitle: "Delete",
            perform: { performed += 1 }
        ))

        let first = run.start { closed += 1 }
        #expect(run.isRunning)
        #expect(run.start { closed += 1 } == nil)
        await first?.value

        #expect(performed == 1)
        #expect(closed == 1)
        // The sheet is still on screen while it slides away.
        #expect(run.start { closed += 1 } == nil)
    }
}
