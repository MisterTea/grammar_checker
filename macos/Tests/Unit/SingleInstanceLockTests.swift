import XCTest
@testable import GrammarChecker

final class SingleInstanceLockTests: XCTestCase {
    private var url: URL!

    override func setUp() {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("lock-\(UUID().uuidString)")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: url)
    }

    func testOnlyOneHolderAtATime() {
        let first = SingleInstanceLock.acquire(at: url)
        XCTAssertNotNil(first)
        XCTAssertNil(SingleInstanceLock.acquire(at: url))
        withExtendedLifetime(first) {}
    }

    func testReleasingLetsTheNextInstanceIn() {
        var first = SingleInstanceLock.acquire(at: url)
        XCTAssertNotNil(first)
        first = nil
        XCTAssertNotNil(SingleInstanceLock.acquire(at: url))
    }

    func testAnotherProcessIsLockedOut() throws {
        let holder = SingleInstanceLock.acquire(at: url)
        XCTAssertNotNil(holder)
        // lockf(1) takes the same flock(2) lock; -t 0 fails instead of waiting.
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/lockf")
        process.arguments = ["-s", "-t", "0", url.path, "/usr/bin/true"]
        try process.run()
        process.waitUntilExit()
        XCTAssertNotEqual(process.terminationStatus, 0)
        withExtendedLifetime(holder) {}
    }
}
