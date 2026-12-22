import XCTest
@testable import CLIProxyMenuBar

final class ProxyControllerTests: XCTestCase {
    private final class FakeServer: LocalServer {
        var onUnexpectedStop: (() -> Void)?
        /// Taken in order; the last one repeats.
        var results: [Result<Void, ServerStartError>] = [.success(())]
        private(set) var starts = 0
        private(set) var stops = 0

        func launch(completion: @escaping (Result<Void, ServerStartError>) -> Void) {
            starts += 1
            let result = results.count > 1 ? results.removeFirst() : results[0]
            DispatchQueue.main.async { completion(result) }
        }

        func shutDown(completion: @escaping () -> Void) {
            stops += 1
            DispatchQueue.main.async(execute: completion)
        }
    }

    @MainActor private struct Setup {
        let client = FakeServer(), backend = FakeServer()
        let controller: ProxyController

        init(delays: [TimeInterval] = [0.01, 0.01, 0.01], stableAfter: TimeInterval = 60, holder: PortHolder? = nil) {
            controller = ProxyController(
                serverManager: ServerManager(), proxy: ThinkingProxy(), client: client, backend: backend,
                retryDelays: delays, stableAfter: stableAfter, findHolder: { _ in holder }
            )
        }

        func wait(for state: ProxyState) async -> Bool {
            for _ in 0..<200 where controller.state != state { try? await Task.sleep(nanoseconds: 10_000_000) }
            return controller.state == state
        }
    }

    @MainActor
    func testStartStopAndRestart() async {
        let setup = Setup()
        setup.controller.start()
        setup.controller.start()
        XCTAssertEqual(setup.controller.state, .starting)
        var reached = await setup.wait(for: .running)
        XCTAssertTrue(reached)
        XCTAssertEqual(setup.backend.starts, 1, "a second start is ignored")
        setup.controller.restart()
        reached = await setup.wait(for: .running)
        XCTAssertTrue(reached)
        XCTAssertEqual(setup.backend.starts, 2)
        // Stopping during a start wins.
        setup.controller.restart()
        setup.controller.stop()
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(setup.controller.state, .stopped)
        XCTAssertEqual(setup.backend.starts, 2)
    }

    @MainActor
    func testACrashIsRepaired() async {
        let setup = Setup()
        setup.controller.start()
        _ = await setup.wait(for: .running)
        setup.backend.results = [.failure(.failed("not yet")), .success(())]
        setup.backend.onUnexpectedStop?()
        let retried = await setup.wait(for: .restarting(attempt: 1))
        XCTAssertTrue(retried)
        XCTAssertEqual(setup.client.stops, 0, "the proxy keeps answering meanwhile")
        let recovered = await setup.wait(for: .running)
        XCTAssertTrue(recovered)
        XCTAssertEqual(setup.backend.starts, 3)
    }

    @MainActor
    func testRepeatedCrashesEndInOneFailure() async {
        let setup = Setup()
        var failures = 0
        let watch = setup.controller.$state.sink { if case .failed = $0 { failures += 1 } }
        defer { watch.cancel() }
        setup.controller.start()
        for _ in 0..<4 {
            _ = await setup.wait(for: .running)
            setup.backend.onUnexpectedStop?()
            try? await Task.sleep(nanoseconds: 60_000_000)
        }
        guard case .failed(let message) = setup.controller.state else { return XCTFail("\(setup.controller.state)") }
        XCTAssertTrue(message.contains("keeps stopping"), message)
        XCTAssertEqual(failures, 1)
        XCTAssertEqual(setup.client.stops, 1)
        setup.controller.start()
        let restarted = await setup.wait(for: .running)
        XCTAssertTrue(restarted, "Start works again")
    }

    @MainActor
    func testAPortConflictNamesTheProgram() async {
        let setup = Setup(holder: PortHolder(pid: 1, path: "/Applications/Other Proxy.app/Contents/MacOS/other"))
        setup.client.results = [.failure(.portInUse(8317))]
        setup.controller.start()
        let failed = await setup.wait(for: .failed(message: PortHolder.message(port: 8317, holder: PortHolder(pid: 1, path: "/Applications/Other Proxy.app/x"))))
        XCTAssertTrue(failed, "\(setup.controller.state)")
        XCTAssertEqual(setup.backend.starts, 0)
    }

    func testOnlyTheRecordedProgramIsStopped() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("process-\(UUID().uuidString)")
        try PrivateFile.makeFolder(folder)
        defer { try? FileManager.default.removeItem(at: folder) }
        let sleep = URL(fileURLWithPath: "/bin/sleep"), file = folder.appendingPathComponent("backend.pid")
        let process = Process()
        process.executableURL = sleep
        process.arguments = ["30"]
        try process.run()
        defer { process.terminate() }

        LocalProcess.save(process.processIdentifier, to: file)
        LocalProcess.stopLeftover(recordedIn: file, executable: URL(fileURLWithPath: "/bin/cat"))
        XCTAssertTrue(process.isRunning, "the number belongs to another program now")
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))

        LocalProcess.save(process.processIdentifier, to: file)
        LocalProcess.stopLeftover(recordedIn: file, executable: sleep)
        XCTAssertTrue(LocalProcess.wait(upTo: 2) { !process.isRunning })
    }

    func testProgramOutputBecomesWholeLines() {
        var lines: [String] = []
        let logger = LineLogger { lines.append($0) }
        logger.append(Data("one\ntw".utf8))
        logger.append(Data("o\n\nthr".utf8))
        XCTAssertEqual(lines, ["one", "two"])
        logger.append(Data("ee".utf8))
        logger.append(Data())
        XCTAssertEqual(lines, ["one", "two", "three"])
    }
}
