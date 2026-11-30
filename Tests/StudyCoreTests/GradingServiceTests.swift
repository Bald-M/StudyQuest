import Foundation
import Testing
@testable import StudyCore

private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

private func makeStore() throws -> StudyStore {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("studyquest-test-\(UUID().uuidString)")
    return try StudyStore(database: AppDatabase(url: dir.appendingPathComponent("test.sqlite")), clock: FixedClock(t0),
                          notifier: NoopChangeNotifier())
}

private let good = #"{"score": 8, "feedback": "好", "mistakes": ["漏了一点"]}"#

/// 一个分区两道 10 分题的阶段 0 试卷，已开始并交卷（第一题有答案，第二题留空）。
private func submittedAttempt(_ store: StudyStore) throws -> (attemptId: Int64, problemIds: [Int64]) {
    func p(_ prompt: String) -> ProblemInput {
        ProblemInput(stageIndex: 0, moduleKey: "s0.git", kind: .shortAnswer, prompt: prompt, options: nil,
                     referenceAnswer: "参考答案", rubric: "评分标准", maxScore: 10, difficulty: .medium, tags: nil)
    }
    let section = SectionInput(title: "上机", weight: 100, source: .problems, problemIds: nil, problems: [p("题一"), p("题二")])
    let examId = try store.createExam(ExamInput(stageIndex: 0, kind: .stageExam, title: "考", timeLimitMinutes: 60, sections: [section]),
                                      source: "test").id
    let attempt = try store.startExam(id: examId)
    let ids = try store.attemptDetail(id: attempt.id!).items.map { $0.problem.id! }
    try store.saveAnswer(attemptId: attempt.id!, problemId: ids[0], answer: "我的答案")
    try store.submit(attemptId: attempt.id!)
    return (attempt.id!, ids)
}

@Suite struct GradingServiceTests {
    @Test func scoreIsClampedAndFencesStripped() async throws {
        let store = try makeStore()
        let (attemptId, _) = try submittedAttempt(store)
        let model = FakeModel([.text("```json\n{\"score\": 15, \"feedback\": \"好\", \"mistakes\": []}\n```"), .text(good)])
        let report = await GradingService(store: store, model: { model }).grade(attemptId: attemptId)
        #expect(report.graded == 2 && report.failed.isEmpty)
        let items = try store.attemptDetail(id: attemptId).items
        #expect(items[0].grades.last?.score == 10)
        #expect(items[0].grades.last?.grader == "fake:test")
        #expect(items[0].grades.last?.raw.hasPrefix("```json") == true)
        #expect(items[1].grades.last?.score == 8)
        // 请求内容：顺序、schema、系统提示、学生答案（含空答案）
        let requests = model.requests
        #expect(requests[0].jsonSchema == GradeResult.schema)
        #expect(requests[0].system.contains("rubric") || requests[0].system.contains("评分标准"))
        let first = requests[0].messages[0].content
        #expect(first.contains("题一") && first.contains("参考答案") && first.contains("评分标准") && first.contains("我的答案"))
        #expect(requests[1].messages[0].content.contains("题二"))
    }

    @Test func retriesThenSucceeds() async throws {
        let store = try makeStore()
        let (attemptId, _) = try submittedAttempt(store)
        let model = FakeModel([.text("not json"), .error(AIError.http(status: 500, body: "")), .text(good), .text(good)])
        let report = await GradingService(store: store, model: { model }).grade(attemptId: attemptId)
        #expect(report.graded == 2)
        #expect(report.failed.isEmpty)
        #expect(model.calls == 4)
    }

    @Test func failureLeavesPending() async throws {
        let store = try makeStore()
        let (attemptId, ids) = try submittedAttempt(store)
        let model = FakeModel([.text("x"), .text("{}"), .error(AIError.truncated), .text(good)])
        let report = await GradingService(store: store, model: { model }).grade(attemptId: attemptId)
        #expect(report.graded == 1)
        #expect(report.failed.count == 1 && report.failed[0].problemId == ids[0] && !report.failed[0].error.isEmpty)
        #expect(report.firstError as? AIError == .truncated)
        #expect(model.calls == 4)
        #expect(try store.attemptDetail(id: attemptId).attempt.status == .submitted)
        #expect(try store.pendingGrading(attemptId: attemptId).map(\.id) == [ids[0]])
    }

    @Test func modelFactoryFailureIsReported() async throws {
        let store = try makeStore()
        let (attemptId, ids) = try submittedAttempt(store)
        let service = GradingService(store: store, model: { throw AIError.notConfigured("provider") })
        let report = await service.grade(attemptId: attemptId)
        #expect(report.graded == 0 && report.failed.count == ids.count)
        #expect(report.firstError as? AIError == .notConfigured("provider"))
    }

    @Test func gradeOnUnsubmittedAttemptReportsFailure() async throws {
        let store = try makeStore()
        let report = await GradingService(store: store, model: { FakeModel([]) }).grade(attemptId: 999)
        #expect(report.graded == 0 && report.failed.count == 1 && report.failed[0].problemId == 0)
    }

    @Test func allGradedFinalizes() async throws {
        let store = try makeStore()
        let (attemptId, _) = try submittedAttempt(store)
        let model = FakeModel([.text(good), .text(good)])
        _ = await GradingService(store: store, model: { model }).grade(attemptId: attemptId)
        let attempt = try store.attemptDetail(id: attemptId).attempt
        #expect(attempt.status == .graded)
        #expect(attempt.totalPercent != nil)
    }

    @Test func regradeAddsRecord() async throws {
        let store = try makeStore()
        let (attemptId, ids) = try submittedAttempt(store)
        let service = GradingService(store: store, model: { FakeModel([.text(good), .text(good)]) })
        _ = await service.grade(attemptId: attemptId)
        let regrading = GradingService(store: store, model: {
            FakeModel([.text("bad"), .text(#"{"score": 3, "feedback": "复判", "mistakes": []}"#)])
        })
        try await regrading.regrade(attemptId: attemptId, problemId: ids[0])
        let item = try #require(try store.attemptDetail(id: attemptId).items.first)
        #expect(item.grades.count == 2)
        #expect(item.grades.last?.score == 3 && item.grades.last?.feedback == "复判")
    }

    @Test func regradeThrowsAfterThreeFailures() async throws {
        let store = try makeStore()
        let (attemptId, ids) = try submittedAttempt(store)
        let model = FakeModel([.text("a"), .text("b"), .text("c")])
        await #expect(throws: (any Error).self) {
            try await GradingService(store: store, model: { model }).regrade(attemptId: attemptId, problemId: ids[0])
        }
        #expect(model.calls == 3)
    }
}

@Suite struct GradeParserTests {
    @Test func parsesPlainFencedAndRejectsGarbage() throws {
        #expect(try GradeParser.parse(good) == GradeResult(score: 8, feedback: "好", mistakes: ["漏了一点"]))
        #expect(try GradeParser.parse("  ```\n\(good)\n```  ").score == 8)
        #expect(throws: AIError.self) { try GradeParser.parse("not json") }
        #expect(throws: AIError.self) { try GradeParser.parse(#"{"score": 1}"#) }
    }
}

private func terminalStore() throws -> StudyStore {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("studyquest-test-\(UUID().uuidString)")
    return try StudyStore(database: AppDatabase(url: dir.appendingPathComponent("test.sqlite")), clock: FixedClock(t0),
                          notifier: NoopChangeNotifier(), sandbox: SandboxRunner(root: dir.appendingPathComponent("sandboxes")))
}

/// 一道终端题（a 4 分、b 6 分）加一道简答题的作业；终端题工作区里只建了 a，已交卷。
private func terminalAttempt(_ store: StudyStore) throws -> (attemptId: Int64, terminalId: Int64, shortId: Int64) {
    let terminal = ProblemInput(
        stageIndex: 0, moduleKey: "s0.terminal", kind: .terminal, prompt: "建 a 和 b", options: nil, referenceAnswer: "mkdir a b",
        rubric: "", maxScore: 10, difficulty: .easy, tags: nil,
        sandbox: SandboxSpec(setup: nil, checks: [SandboxCheck(description: "a", command: "test -d a", points: 4),
                                                  SandboxCheck(description: "b", command: "test -d b", points: 6)]))
    let short = ProblemInput(stageIndex: 0, moduleKey: "s0.terminal", kind: .shortAnswer, prompt: "简答", options: nil,
                             referenceAnswer: "答", rubric: "标", maxScore: 10, difficulty: .easy, tags: nil)
    let id = try store.createAssignment(AssignmentInput(stageIndex: 0, moduleKey: nil, title: "作业", problemIds: nil,
                                                        problems: [terminal, short]), source: "test")
    let attempt = try store.startAssignment(id: id)
    let items = try store.attemptDetail(id: attempt.id!).items
    let terminalId = try #require(items.first { $0.problem.kind == .terminal }?.problem.id)
    let shortId = try #require(items.first { $0.problem.kind == .shortAnswer }?.problem.id)
    let ws = store.sandbox.workspace(attemptId: attempt.id!, problemId: terminalId)
    try store.sandbox.prepare(ws, setup: nil)
    try store.sandbox.run("mkdir a", in: ws, timeout: 10)
    try store.saveAnswer(attemptId: attempt.id!, problemId: shortId, answer: "我的答案")
    try store.submit(attemptId: attempt.id!)
    return (attempt.id!, terminalId, shortId)
}

@Suite struct TerminalGradingTests {
    @Test func terminalGradedWithoutModel() async throws {
        let store = try terminalStore()
        let (attemptId, terminalId, shortId) = try terminalAttempt(store)
        let report = await GradingService(store: store, model: { throw AIError.notConfigured("未配置") }).grade(attemptId: attemptId)
        #expect(report.graded == 1)
        #expect(report.failed.map(\.problemId) == [shortId])
        let grade = try #require(try store.attemptDetail(id: attemptId).items.first { $0.problem.id == terminalId }?.grades.last)
        #expect(grade.score == 4 && grade.grader == "sandbox" && grade.mistakes == ["b"])
        let raw = try JSONDecoder().decode(TerminalGradeRaw.self, from: Data(grade.raw.utf8))
        #expect(raw.checks.count == 2 && raw.tree.contains("./a"))
        #expect(!store.sandbox.exists(store.sandbox.workspace(attemptId: attemptId, problemId: terminalId)))
    }

    @Test func gradingEndsOpenTerminal() async throws {
        let store = try terminalStore()
        let (attemptId, terminalId, _) = try terminalAttempt(store)
        let ws = store.sandbox.workspace(attemptId: attemptId, problemId: terminalId)
        let (process, pid) = try startTerminal(store.sandbox, ws)
        defer { process.terminate() }
        _ = await GradingService(store: store, model: { throw AIError.notConfigured("未配置") }).grade(attemptId: attemptId)
        #expect(!isAlive(pid))
    }

    @Test func regradeWithoutWorkspaceFails() async throws {
        let store = try terminalStore()
        let (attemptId, terminalId, _) = try terminalAttempt(store)
        let service = GradingService(store: store, model: { throw AIError.notConfigured("未配置") })
        _ = await service.grade(attemptId: attemptId)
        await #expect(throws: StoreError.invalid("工作区已清理，无法重判")) {
            try await service.regrade(attemptId: attemptId, problemId: terminalId)
        }
        #expect(try store.attemptDetail(id: attemptId).items.first { $0.problem.id == terminalId }?.grades.count == 1)
    }

    @Test func regradeWithWorkspaceRechecks() async throws {
        let store = try terminalStore()
        let (attemptId, terminalId, _) = try terminalAttempt(store)
        let service = GradingService(store: store, model: { throw AIError.notConfigured("未配置") })
        _ = await service.grade(attemptId: attemptId)
        let ws = store.sandbox.workspace(attemptId: attemptId, problemId: terminalId)
        try store.sandbox.prepare(ws, setup: nil)
        try store.sandbox.run("mkdir a b", in: ws, timeout: 10)
        try await service.regrade(attemptId: attemptId, problemId: terminalId)
        let grades = try #require(try store.attemptDetail(id: attemptId).items.first { $0.problem.id == terminalId }?.grades)
        #expect(grades.count == 2 && grades.last?.score == 10)
    }

    @Test func gradingIsDeterministic() throws {
        let store = try terminalStore()
        let ws = store.sandbox.workspace(attemptId: 99, problemId: 1)
        try store.sandbox.prepare(ws, setup: "mkdir a")
        let checks = [SandboxCheck(description: "a", command: "test -d a", points: 5), SandboxCheck(description: "b", command: "test -d b", points: 5)]
        #expect(store.sandbox.runChecks(checks, in: ws) == store.sandbox.runChecks(checks, in: ws))
    }
}
