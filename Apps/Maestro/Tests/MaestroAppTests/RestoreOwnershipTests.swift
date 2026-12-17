import Darwin
import Foundation
import Testing
@testable import MaestroApp

/// The one-writer rule between the app and the background restore agent
/// (`RestoreOwnershipLock`), on a scratch lock file. flock conflicts between
/// two opens of the file, in one process as between two. No test posts a
/// real notification or sends a real signal: the hand-over's seams record
/// them instead.
@MainActor
struct RestoreOwnershipTests {
    /// A lock file as the installer leaves it (the code never creates one).
    private func scratchLock() throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("maestro-hardware-owner-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("hardware-owner.lock")
        try Data().write(to: url)
        return url
    }

    private func cleanUp(_ url: URL) { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

    /// Seams that record, with short waits.
    private final class Recorder {
        var yields = 0
        var signals: [(pid_t, Int32)] = []
        var notes: [String] = []
    }

    private func handOver(_ recorder: Recorder, agents: [pid_t] = [],
                          onYield: @escaping () -> Void = {},
                          onSignal: @escaping (pid_t, Int32) -> Void = { _, _ in }) -> RestoreOwnershipLock.AppHandOver {
        var seams = RestoreOwnershipLock.AppHandOver()
        seams.requestYield = { recorder.yields += 1; onYield() }
        seams.findAgents = { agents }
        seams.signal = { pid, sig in recorder.signals.append((pid, sig)); onSignal(pid, sig) }
        seams.yieldWait = .milliseconds(200)
        seams.killWait = .milliseconds(150)
        seams.poll = .milliseconds(10)
        seams.note = { recorder.notes.append($0) }
        seams.watchFinishing = { { false } }
        return seams
    }

    @Test("the machine-wide path and the yield name every user's app and agent share")
    func sharedNames() {
        #expect(RestoreOwnershipLock.defaultURL.path == "/Library/Application Support/Maestro/hardware-owner.lock")
        #expect(RestoreOwnershipLock.yieldNotificationName == "com.danielraffel.maestro.restore.yield")
    }

    @Test("a second taker fails while the first holds the lock, and succeeds once it is gone")
    func secondTakerFails() throws {
        let url = try scratchLock()
        defer { cleanUp(url) }
        var first = RestoreOwnershipLock.tryAcquire(at: url)
        #expect(first != nil)
        #expect(RestoreOwnershipLock.tryAcquire(at: url) == nil)
        first = nil
        #expect(RestoreOwnershipLock.tryAcquire(at: url) != nil)
    }

    @Test("a missing lock file is never created: the folder is root's and the mode would lock others out")
    func missingFileNotCreated() throws {
        let url = try scratchLock()
        defer { cleanUp(url) }
        try FileManager.default.removeItem(at: url)
        guard case .unavailable = RestoreOwnershipLock.attempt(at: url) else {
            Issue.record("expected unavailable")
            return
        }
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test("the app takes a free lock without asking anyone to stop")
    func appTakesFreeLock() async throws {
        let url = try scratchLock()
        defer { cleanUp(url) }
        let recorder = Recorder()
        let result = await RestoreOwnershipLock.acquireForApp(at: url, handOver: handOver(recorder, agents: [4242]))
        #expect(result.lock != nil)
        #expect(recorder.yields == 0)
        #expect(recorder.signals.isEmpty)
    }

    @Test("the agent yields when asked: the app gets the lock and ends nobody")
    func agentYields() async throws {
        let url = try scratchLock()
        defer { cleanUp(url) }
        var agent = RestoreOwnershipLock.tryAcquire(at: url)
        let recorder = Recorder()
        let result = await RestoreOwnershipLock.acquireForApp(
            at: url, handOver: handOver(recorder, agents: [4242], onYield: { agent = nil }))
        #expect(result.lock != nil)
        #expect(agent == nil)
        #expect(recorder.yields == 1)
        #expect(recorder.signals.isEmpty)
    }

    @Test("a hung agent is ended with SIGTERM, by its pid only, and the app gets the lock")
    func hungAgentTerminated() async throws {
        let url = try scratchLock()
        defer { cleanUp(url) }
        var agent = RestoreOwnershipLock.tryAcquire(at: url)
        let recorder = Recorder()
        let result = await RestoreOwnershipLock.acquireForApp(
            at: url, handOver: handOver(recorder, agents: [4242], onSignal: { _, sig in
                if sig == SIGTERM { agent = nil }   // the kernel releases the lock at exit
            }))
        #expect(result.lock != nil)
        #expect(agent == nil)
        #expect(recorder.yields == 1)
        #expect(recorder.signals.map(\.0) == [4242])
        #expect(recorder.signals.map(\.1) == [SIGTERM])
    }

    @Test("an agent that survives SIGTERM gets SIGKILL")
    func agentIgnoringTermIsKilled() async throws {
        let url = try scratchLock()
        defer { cleanUp(url) }
        var agent = RestoreOwnershipLock.tryAcquire(at: url)
        let recorder = Recorder()
        let result = await RestoreOwnershipLock.acquireForApp(
            at: url, handOver: handOver(recorder, agents: [4242], onSignal: { _, sig in
                if sig == SIGKILL { agent = nil }
            }))
        #expect(result.lock != nil)
        #expect(agent == nil)
        #expect(recorder.signals.map(\.1) == [SIGTERM, SIGKILL])
    }

    @Test("the agent says it finishes a restore first, then never lets go: the window waits to the deadline, then as before")
    func finishingAgentNeverReleases() async throws {
        let url = try scratchLock()
        defer { cleanUp(url) }
        var agent = RestoreOwnershipLock.tryAcquire(at: url)
        let recorder = Recorder()
        var seams = handOver(recorder, agents: [4242], onSignal: { _, sig in if sig == SIGTERM { agent = nil } })
        var answered = false
        seams.requestYield = { recorder.yields += 1; answered = true }
        seams.watchFinishing = { { answered } }
        seams.finishWait = .milliseconds(500)
        let started = ContinuousClock.now
        let result = await RestoreOwnershipLock.acquireForApp(at: url, handOver: seams)
        let waited = ContinuousClock.now - started
        #expect(result.lock != nil)
        #expect(agent == nil)
        #expect(waited >= .milliseconds(500), "waited for the agent: \(waited)")
        #expect(waited < .seconds(3), "and no longer than the deadline: \(waited)")
        #expect(recorder.signals.map(\.1) == [SIGTERM], "then ended as before")
    }

    @Test("the agent dies while the window waits for its restore: the window goes on at once, ending nobody")
    func finishingAgentDies() async throws {
        let url = try scratchLock()
        defer { cleanUp(url) }
        var agent = RestoreOwnershipLock.tryAcquire(at: url)
        let recorder = Recorder()
        var seams = handOver(recorder, agents: [4242])
        var answered = false
        seams.requestYield = {
            recorder.yields += 1
            answered = true
            // Ends 300 ms later without letting go itself: the kernel frees the lock.
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(300))
                agent = nil
            }
        }
        seams.watchFinishing = { { answered } }
        seams.finishWait = .seconds(20)
        let started = ContinuousClock.now
        let result = await RestoreOwnershipLock.acquireForApp(at: url, handOver: seams)
        let waited = ContinuousClock.now - started
        let lock = try #require(result.lock)
        #expect(agent == nil)
        #expect(waited < .seconds(2), "\(waited)")
        #expect(recorder.signals.isEmpty, "nobody ended")
        #expect(lock.readStamp() == HardwareOwnerStampRead.none, "no stamp: the window restores in full")
    }

    @Test("no finishing answer: exactly as before (the yield wait, then the agent is ended)")
    func noFinishingAnswerAsBefore() async throws {
        let url = try scratchLock()
        defer { cleanUp(url) }
        var agent = RestoreOwnershipLock.tryAcquire(at: url)
        let recorder = Recorder()
        var seams = handOver(recorder, agents: [4242], onSignal: { _, sig in if sig == SIGTERM { agent = nil } })
        seams.watchFinishing = { { false } }
        seams.finishWait = .seconds(20)
        let started = ContinuousClock.now
        let result = await RestoreOwnershipLock.acquireForApp(at: url, handOver: seams)
        #expect(result.lock != nil)
        #expect(agent == nil)
        // Well under the 20 s finish wait, which is what this rules out. A
        // 1 s bound failed now and then when the Mac was busy.
        #expect(ContinuousClock.now - started < .seconds(5))
        #expect(recorder.signals.map(\.1) == [SIGTERM])
    }

    @Test("held by something that is not our agent: the app goes on without the lock, signalling nobody")
    func foreignHolderProceeds() async throws {
        let url = try scratchLock()
        defer { cleanUp(url) }
        let other = RestoreOwnershipLock.tryAcquire(at: url)
        let recorder = Recorder()
        let started = ContinuousClock.now
        let result = await RestoreOwnershipLock.acquireForApp(at: url, handOver: handOver(recorder, agents: []))
        guard case .proceeded = result else { Issue.record("expected to proceed"); return }
        #expect(recorder.signals.isEmpty)
        #expect(ContinuousClock.now - started < .seconds(2))
        #expect(recorder.notes.contains { $0.contains("going on without it") })
        withExtendedLifetime(other) {}
    }

    @Test("an agent that cannot be ended (another user's) does not keep the app from starting")
    func unkillableAgentProceeds() async throws {
        let url = try scratchLock()
        defer { cleanUp(url) }
        let agent = RestoreOwnershipLock.tryAcquire(at: url)
        let recorder = Recorder()
        let result = await RestoreOwnershipLock.acquireForApp(at: url, handOver: handOver(recorder, agents: [4242]))
        #expect(result.lock == nil)
        #expect(recorder.signals.map(\.1) == [SIGTERM, SIGKILL])
        withExtendedLifetime(agent) {}
    }

    @Test("a missing lock file never delays the app and nobody is asked or signalled")
    func missingFileProceedsAtOnce() async throws {
        let url = try scratchLock()
        defer { cleanUp(url) }
        try FileManager.default.removeItem(at: url)
        let recorder = Recorder()
        let started = ContinuousClock.now
        let result = await RestoreOwnershipLock.acquireForApp(at: url, handOver: handOver(recorder, agents: [4242]))
        #expect(result.lock == nil)
        #expect(recorder.yields == 0)
        #expect(recorder.signals.isEmpty)
        #expect(ContinuousClock.now - started < .milliseconds(100))
    }

    @Test("the agent never goes on without the lock: it waits while held or missing, and takes it once free")
    func agentWaitsForLock() async throws {
        let url = try scratchLock()
        defer { cleanUp(url) }
        var app = RestoreOwnershipLock.tryAcquire(at: url)
        let waiting = Task { await RestoreOwnershipLock.waitForLock(at: url, poll: .milliseconds(10)) }
        try await Task.sleep(for: .milliseconds(100))
        app = nil
        let lock = await waiting.value
        #expect(lock != nil)
        #expect(app == nil)

        // Missing file: no lock, ever, until cancelled.
        let missing = url.deletingLastPathComponent().appendingPathComponent("absent.lock")
        let blind = Task { await RestoreOwnershipLock.waitForLock(at: missing, poll: .milliseconds(10)) }
        try await Task.sleep(for: .milliseconds(100))
        blind.cancel()
        #expect(await blind.value == nil)
    }

    @Test("the app that went on without the lock takes it once it is free")
    func appKeepsTrying() async throws {
        let url = try scratchLock()
        defer { cleanUp(url) }
        var other = RestoreOwnershipLock.tryAcquire(at: url)
        let state = AppState()
        state.keepTryingForRestoreOwnership(every: .milliseconds(10), at: url)
        try await Task.sleep(for: .milliseconds(50))
        #expect(state.restoreOwnership == nil)
        other = nil
        for _ in 0..<100 where state.restoreOwnership == nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(state.restoreOwnership != nil)
        #expect(other == nil)
    }

    // MARK: Finding our agent

    @Test("argv from KERN_PROCARGS2 is parsed; only the exact agent arguments count")
    func procArgs() {
        var bytes: [UInt8] = []
        withUnsafeBytes(of: Int32(2).littleEndian) { bytes += $0 }
        bytes += Array("/Applications/Maestro.app/Contents/MacOS/MaestroApp".utf8) + [0, 0, 0]
        bytes += Array("/Applications/Maestro.app/Contents/MacOS/MaestroApp".utf8) + [0]
        bytes += Array("--restore-saved-state".utf8) + [0]
        bytes += Array("HOME=/Users/x".utf8) + [0]
        let args = RestoreAgentProcesses.parseProcArgs(bytes)
        #expect(args == ["/Applications/Maestro.app/Contents/MacOS/MaestroApp", "--restore-saved-state"])
        #expect(RestoreAgentProcesses.isRestoreAgent(arguments: args ?? []))
        #expect(!RestoreAgentProcesses.isRestoreAgent(arguments: ["/x/MaestroApp"]))
        #expect(!RestoreAgentProcesses.isRestoreAgent(arguments: ["/x/MaestroApp", "--deactivate-driver"]))
        #expect(!RestoreAgentProcesses.isRestoreAgent(arguments: ["/x/MaestroApp", "--restore-saved-state", "extra"]))
    }

    @Test("this process is read correctly and is not taken for an agent")
    func selfIsNotAnAgent() throws {
        let me = getpid()
        #expect(RestoreAgentProcesses.owner(of: me) == getuid())
        let path = try #require(RestoreAgentProcesses.path(of: me))
        let args = try #require(RestoreAgentProcesses.arguments(of: me))
        #expect(!args.isEmpty)
        #expect(RestoreAgentProcesses.find(executable: path, excluding: 0).contains(me) == false)
    }
}
