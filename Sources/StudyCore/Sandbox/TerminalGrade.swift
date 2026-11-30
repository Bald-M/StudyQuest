import Foundation

/// 终端题判分记录里 `raw` 的 JSON：逐项检查结果和交卷时的工作区目录树。
public struct TerminalGradeRaw: Codable, Equatable, Sendable {
    public var checks: [CheckResult]
    public var tree: String
    public init(checks: [CheckResult], tree: String) { self.checks = checks; self.tree = tree }
}
