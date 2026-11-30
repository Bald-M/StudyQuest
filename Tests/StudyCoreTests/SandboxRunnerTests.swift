import Foundation
import Testing
@testable import StudyCore

private func makeRunner() -> (SandboxRunner, URL) {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("studyquest-sandbox-\(UUID().uuidString)")
    return (SandboxRunner(root: root), root)
}

@Suite struct SandboxRunnerTests {
    @Test func writesInsideWorkspaceOnly() throws {
        let (runner, root) = makeRunner()
        let ws = runner.workspace(attemptId: 1, problemId: 1)
        try runner.prepare(ws, setup: nil)
        #expect(try runner.run("mkdir -p ~/a/b/c", in: ws, timeout: 10).exitCode == 0)
        #expect(FileManager.default.fileExists(atPath: ws.home.appendingPathComponent("a/b/c").path))
        let outside = root.deletingLastPathComponent().appendingPathComponent("escape-\(UUID().uuidString)")
        #expect(try runner.run("touch '\(outside.path)'", in: ws, timeout: 10).exitCode != 0)
        #expect(!FileManager.default.fileExists(atPath: outside.path))
    }

    @Test func networkIsDenied() throws {
        let (runner, _) = makeRunner()
        let ws = runner.workspace(attemptId: 1, problemId: 1)
        try runner.prepare(ws, setup: nil)
        #expect(try runner.run("curl -sS -m 5 https://example.com", in: ws, timeout: 10).exitCode != 0)
    }

    @Test func gitCommitWorks() throws {
        let (runner, _) = makeRunner()
        let ws = runner.workspace(attemptId: 1, problemId: 1)
        try runner.prepare(ws, setup: nil)
        let result = try runner.run("git init -q r && cd r && echo x > f && git add f && git commit -qm i && git log --format=%an",
                                    in: ws, timeout: 10)
        #expect(result.exitCode == 0)
        #expect(result.output.trimmingCharacters(in: .whitespacesAndNewlines) == "StudyQuest")
    }

    @Test func setupRunsOnceOnPrepare() throws {
        let (runner, _) = makeRunner()
        let ws = runner.workspace(attemptId: 1, problemId: 1)
        try runner.prepare(ws, setup: "echo x >> f")
        try runner.prepare(ws, setup: "echo x >> f")
        let f = ws.home.appendingPathComponent("f")
        #expect(try String(contentsOf: f, encoding: .utf8) == "x\n")
        try runner.run("echo y >> f", in: ws, timeout: 10)
        try runner.reset(ws, setup: "echo x >> f")
        #expect(try String(contentsOf: f, encoding: .utf8) == "x\n")
    }

    @Test func checksSeeTildeAsWorkspaceHome() throws {
        let (runner, _) = makeRunner()
        let ws = runner.workspace(attemptId: 1, problemId: 1)
        try runner.prepare(ws, setup: "mkdir -p a/b/c")
        let results = runner.runChecks([SandboxCheck(description: "~", command: "test -d ~/a/b/c", points: 5),
                                        SandboxCheck(description: "rel", command: "test -d a/b/c", points: 5)], in: ws)
        #expect(results.map(\.passed) == [true, true])
    }

    @Test func checksRunWhenHomeWasDeleted() throws {
        let (runner, _) = makeRunner()
        let ws = runner.workspace(attemptId: 1, problemId: 1)
        try runner.prepare(ws, setup: "mkdir a")
        try runner.run("rm -rf ~", in: ws, timeout: 10)
        let results = runner.runChecks([SandboxCheck(description: "a", command: "test -d a", points: 10)], in: ws)
        #expect(results.map(\.passed) == [false])
    }

    @Test func timeoutAndHugeOutputAreContained() throws {
        let (runner, _) = makeRunner()
        let ws = runner.workspace(attemptId: 1, problemId: 1)
        try runner.prepare(ws, setup: nil)
        let start = Date()
        let results = runner.runChecks([SandboxCheck(description: "yes", command: "yes", points: 1),
                                        SandboxCheck(description: "sleep", command: "sleep 30", points: 1),
                                        SandboxCheck(description: "true", command: "true", points: 1)], in: ws)
        #expect(Date().timeIntervalSince(start) < 30)
        #expect(results[0].exitCode == nil && !results[0].passed && results[0].output.count <= 2000)
        #expect(results[1].exitCode == nil && !results[1].passed)
        #expect(results[2].passed)
    }

    @Test func interactiveShellWritesHistoryFile() throws {
        let (runner, _) = makeRunner()
        let ws = runner.workspace(attemptId: 1, problemId: 1)
        try runner.prepare(ws, setup: nil)
        #expect(try runner.run("/bin/zsh -i <<'END'\nmkdir from-terminal\nEND", in: ws, timeout: 10).exitCode == 0)
        #expect(try String(contentsOf: ws.history, encoding: .utf8).contains("mkdir from-terminal"))
    }

    @Test func historyTextDecodesZshHistory() throws {
        let (runner, _) = makeRunner()
        let ws = runner.workspace(attemptId: 1, problemId: 1)
        try runner.prepare(ws, setup: nil)
        #expect(try runner.run("/bin/zsh -i <<'END'\nmkdir 笔记\ncat <<EOF > note.txt\nhello\nEOF\nEND", in: ws, timeout: 10).exitCode == 0)
        #expect(runner.historyText(ws) == "mkdir 笔记\ncat <<EOF > note.txt\nhello\nEOF\n")
    }

    @Test func cleanupKeepsOnlyRequested() throws {
        let (runner, _) = makeRunner()
        let a = runner.workspace(attemptId: 1, problemId: 1)
        let b = runner.workspace(attemptId: 2, problemId: 1)
        try runner.prepare(a, setup: nil)
        try runner.prepare(b, setup: nil)
        runner.cleanup { $0 == 1 }
        #expect(runner.exists(a))
        #expect(!runner.exists(b))
    }
}
