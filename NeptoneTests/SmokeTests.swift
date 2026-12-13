import Testing
@testable import Neptone

@Suite struct SmokeTests {
    @Test func formatsTime() {
        #expect(formatTime(0) == "0:00")
        #expect(formatTime(3_725) == "1:02:05")
    }
}
