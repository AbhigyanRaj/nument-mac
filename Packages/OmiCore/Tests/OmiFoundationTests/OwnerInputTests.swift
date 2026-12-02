import Foundation
import Testing
@testable import OmiFoundation

@Suite(.serialized) struct OwnerInputTests {
    @Test func idleWaitEndsOnceTheOwnerStops() async {
        OwnerInput.noteActivity()
        #expect(OwnerInput.secondsSinceActivity() < 0.5)
        let start = ContinuousClock.now
        #expect(await OwnerInput.waitUntilIdle(quiet: 0.3, maxWait: .seconds(3)))
        #expect(ContinuousClock.now - start >= .milliseconds(250))
    }

    @Test func busyOwnerTimesOut() async {
        OwnerInput.noteActivity()
        let keepBusy = Task { for _ in 0..<20 { OwnerInput.noteActivity(); try? await Task.sleep(for: .milliseconds(50)) } }
        #expect(await OwnerInput.waitUntilIdle(quiet: 0.5, maxWait: .milliseconds(400)) == false)
        keepBusy.cancel()
    }
}
