import Foundation

public struct GradeResult: Codable, Equatable, Sendable {
    public var score: Double
    public var feedback: String
    public var mistakes: [String]

    public init(score: Double, feedback: String, mistakes: [String]) {
        self.score = score; self.feedback = feedback; self.mistakes = mistakes
    }

    public static let schema: JSONValue = .object([
        "type": .string("object"),
        "properties": .object([
            "score": .object(["type": .string("number")]),
            "feedback": .object(["type": .string("string")]),
            "mistakes": .object(["type": .string("array"), "items": .object(["type": .string("string")])]),
        ]),
        "required": .array([.string("score"), .string("feedback"), .string("mistakes")]),
        "additionalProperties": .bool(false),
    ])
}

public enum GradeParser {
    /// 剥掉首尾的 ```json / ``` 围栏与空白后解码；失败抛 `AIError.invalidJSON`（带原文片段）。
    public static func parse(_ text: String) throws -> GradeResult {
        try JSONReply.decode(GradeResult.self, from: text)
    }
}

public struct GradingReport {
    public var graded: Int
    public var failed: [(problemId: Int64, error: String)]
    /// 第一处失败的原始错误，界面据此显示原因（经 LocalizedError 转成中文，不含 HTTP 响应体）。
    public var firstError: Error?

    mutating func fail(_ problemId: Int64, _ error: Error) {
        failed.append((problemId, "\(error)"))
        if firstError == nil { firstError = error }
    }
}

public final class GradingService {
    private static let maxTries = 3
    private let store: StudyStore
    private let model: () throws -> ChatModel

    public init(store: StudyStore, model: @escaping () throws -> ChatModel) {
        self.store = store
        self.model = model
    }

    /// 逐题（按作答题序）判卷，从不抛错；失败的题保持无成绩。
    public func grade(attemptId: Int64) async -> GradingReport {
        var report = GradingReport(graded: 0, failed: [], firstError: nil)
        let pending: [Problem]
        let answers: [Int64: String]
        do {
            pending = try store.pendingGrading(attemptId: attemptId)
            answers = try Self.answers(store.attemptDetail(id: attemptId))
        } catch {
            report.fail(0, error)
            return report
        }
        // 终端题按沙箱检查判分，不需要 AI 服务商。
        for problem in pending where problem.kind == .terminal {
            do {
                try gradeTerminal(attemptId: attemptId, problem: problem)
                report.graded += 1
            } catch {
                report.fail(problem.id!, error)
            }
        }
        let aiPending = pending.filter { $0.kind != .terminal }
        guard !aiPending.isEmpty else { return report }
        let chat: ChatModel
        do { chat = try model() } catch {
            for problem in aiPending { report.fail(problem.id!, error) }
            return report
        }
        for problem in aiPending {
            do {
                try await gradeOne(chat, attemptId: attemptId, problem: problem, answer: answers[problem.id!] ?? "")
                report.graded += 1
            } catch {
                report.fail(problem.id!, error)
            }
        }
        return report
    }

    /// 对一道题重新判卷，新增一条记录（以最新为准）；重试 3 次仍失败则抛错。
    public func regrade(attemptId: Int64, problemId: Int64) async throws {
        let detail = try store.attemptDetail(id: attemptId)
        guard detail.attempt.status != .inProgress else { throw StoreError.invalid("作答尚未提交，不能判卷") }
        guard let item = detail.items.first(where: { $0.problem.id == problemId }) else {
            throw StoreError.invalid("题目 \(problemId) 不在这次作答中")
        }
        if item.problem.kind == .terminal {
            guard store.sandbox.exists(store.sandbox.workspace(attemptId: attemptId, problemId: problemId)) else {
                throw StoreError.invalid("工作区已清理，无法重判")
            }
            try gradeTerminal(attemptId: attemptId, problem: item.problem)
            return
        }
        try await gradeOne(try model(), attemptId: attemptId, problem: item.problem, answer: item.answer ?? "")
    }

    /// 在工作区里逐项跑检查，记录成绩后删除工作区（记录失败则保留，便于重判）。没打开过终端的也照常建好再检查。
    private func gradeTerminal(attemptId: Int64, problem: Problem) throws {
        let sandbox = store.sandbox
        let ws = sandbox.workspace(attemptId: attemptId, problemId: problem.id!)
        // 先结束还开着的终端：之后工作区状态固定，判分结果确定
        sandbox.terminateTerminal(ws)
        try sandbox.prepare(ws, setup: problem.sandbox?.setup)
        let results = sandbox.runChecks(problem.sandbox?.checks ?? [], in: ws)
        let raw = TerminalGradeRaw(checks: results, tree: sandbox.tree(ws))
        let rawText = String(decoding: try JSONEncoder().encode(raw), as: UTF8.self)
        let feedback = results.map { "\($0.passed ? "✓" : "✗") \($0.description)" }.joined(separator: "\n")
        try store.recordGrade(attemptId: attemptId, problemId: problem.id!, score: results.filter(\.passed).reduce(0) { $0 + $1.points },
                              feedback: feedback, mistakes: results.filter { !$0.passed }.map(\.description), grader: "sandbox", raw: rawText)
        sandbox.remove(ws)
    }

    private static func answers(_ detail: AttemptDetail) -> [Int64: String] {
        detail.items.reduce(into: [:]) { $0[$1.problem.id!] = $1.answer }
    }

    private func gradeOne(_ chat: ChatModel, attemptId: Int64, problem: Problem, answer: String) async throws {
        let request = ChatRequest(system: Self.systemPrompt, messages: [ChatMessage(role: "user", content: Self.userContent(problem, answer))],
                                  jsonSchema: GradeResult.schema)
        var lastError: Error = AIError.emptyResponse
        for _ in 0..<Self.maxTries {
            do {
                let raw = try await chat.complete(request)
                let result = try GradeParser.parse(raw)
                try store.recordGrade(attemptId: attemptId, problemId: problem.id!, score: result.score, feedback: result.feedback,
                                      mistakes: result.mistakes, grader: chat.label, raw: raw)
                return
            } catch let error as StoreError {
                throw error  // 存储失败重试无意义
            } catch {
                lastError = error
            }
        }
        throw lastError
    }

    private static let systemPrompt = """
        你是严格的判卷老师。严格按照评分标准（rubric）判分：score 取 0 到满分之间的数，feedback 简要说明得失，\
        mistakes 列出学生答错或遗漏的要点（全对则为空数组）。空答案按 0 分处理。只输出符合 schema 的 JSON，不要任何其他文字。
        """

    private static func userContent(_ p: Problem, _ answer: String) -> String {
        var lines = ["题型：\(p.kind.rawValue)", "题干：\(p.prompt)"]
        if !p.options.isEmpty { lines.append("选项：\n" + p.options.joined(separator: "\n")) }
        lines += ["参考答案：\(p.referenceAnswer)", "评分标准：\(p.rubric)", "满分：\(p.maxScore)",
                  "学生答案：\(answer.isEmpty ? "（空）" : answer)"]
        return lines.joined(separator: "\n")
    }
}
