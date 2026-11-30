import Foundation
import Testing
@testable import StudyCore

private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

private func makeStore() throws -> (StudyStore, URL) {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("studyquest-test-\(UUID().uuidString)")
    let sandboxRoot = dir.appendingPathComponent("sandboxes")
    let store = try StudyStore(database: AppDatabase(url: dir.appendingPathComponent("test.sqlite")), clock: FixedClock(t0),
                               notifier: NoopChangeNotifier(), sandbox: SandboxRunner(root: sandboxRoot))
    return (store, sandboxRoot)
}

private func terminal(setup: String? = nil, reference: String, check: String) -> ProblemInput {
    ProblemInput(stageIndex: 0, moduleKey: "s0.terminal", kind: .terminal, prompt: "终端练习题", options: nil,
                 referenceAnswer: reference, rubric: "", maxScore: 10, difficulty: .easy, tags: nil,
                 sandbox: SandboxSpec(setup: setup, checks: [SandboxCheck(description: "有 a/b", command: check, points: 10)]))
}

@Suite struct SandboxVerifyTests {
    @Test func referenceMustPassAllChecks() throws {
        let (store, _) = try makeStore()
        #expect(throws: StoreError.self) { try store.createProblems([terminal(reference: "mkdir a", check: "test -d a/b")], source: "t") }
        do { _ = try store.createProblems([terminal(reference: "mkdir a", check: "test -d a/b")], source: "t") } catch {
            #expect("\(error.localizedDescription)".contains("参考答案没有通过检查：有 a/b"))
        }
    }

    @Test func setupAloneMustFailSomeCheck() throws {
        let (store, _) = try makeStore()
        do {
            _ = try store.createProblems([terminal(setup: "mkdir -p a/b", reference: "true", check: "test -d a/b")], source: "t")
            Issue.record("应当拒绝")
        } catch {
            #expect(error.localizedDescription.contains("只执行 setup 就能通过全部检查"))
        }
    }

    @Test func validTerminalProblemIsSaved() throws {
        let (store, _) = try makeStore()
        let ids = try store.createProblems([terminal(reference: "mkdir -p a/b/c", check: "test -d a/b/c")], source: "t")
        #expect(ids.count == 1)
    }

    @Test func verifyLeavesNoWorkspace() throws {
        let (store, root) = try makeStore()
        _ = try store.createProblems([terminal(reference: "mkdir -p a/b/c", check: "test -d a/b/c")], source: "t")
        let left = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        #expect(!left.contains { $0.hasPrefix("verify-") })
    }
}

@Suite struct SandboxCleanupTests {
    @Test func cleanUpKeepsInProgressAndRecentAttempts() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("studyquest-test-\(UUID().uuidString)")
        let clock = FixedClock(t0)
        let store = try StudyStore(database: AppDatabase(url: dir.appendingPathComponent("test.sqlite")), clock: clock,
                                   notifier: NoopChangeNotifier(), sandbox: SandboxRunner(root: dir.appendingPathComponent("sandboxes")))
        let input = ProblemInput(stageIndex: 0, moduleKey: nil, kind: .shortAnswer, prompt: "简答", options: nil,
                                 referenceAnswer: "答", rubric: "标", maxScore: 10, difficulty: .easy, tags: nil)
        func attempt() throws -> Int64 {
            let id = try store.createAssignment(AssignmentInput(stageIndex: 0, moduleKey: nil, title: "作业", problemIds: nil,
                                                                problems: [input]), source: "t")
            return try store.startAssignment(id: id).id!
        }
        let inProgress = try attempt()
        let recent = try attempt()
        try store.submit(attemptId: recent)
        let orphan: Int64 = 9999
        for id in [inProgress, recent, orphan] { try store.sandbox.prepare(store.sandbox.workspace(attemptId: id, problemId: 1), setup: nil) }

        try store.cleanUpSandboxes()
        #expect(store.sandbox.exists(store.sandbox.workspace(attemptId: inProgress, problemId: 1)))
        #expect(store.sandbox.exists(store.sandbox.workspace(attemptId: recent, problemId: 1)))
        #expect(!store.sandbox.exists(store.sandbox.workspace(attemptId: orphan, problemId: 1)))

        clock.current = t0.addingTimeInterval(31 * 86_400)
        try store.cleanUpSandboxes()
        #expect(store.sandbox.exists(store.sandbox.workspace(attemptId: inProgress, problemId: 1)))
        #expect(!store.sandbox.exists(store.sandbox.workspace(attemptId: recent, problemId: 1)))
    }
}
