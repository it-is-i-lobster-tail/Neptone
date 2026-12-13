import XCTest
@testable import PQCTransportSpike

final class SmokeTests: XCTestCase {
    func testGoLinked() {
        print("SPIKE go=\(NeptoneTransport.goVersion) env.SPIKE_OUT=\(ProcessInfo.processInfo.environment["SPIKE_OUT"] ?? "nil")")
    }
}
