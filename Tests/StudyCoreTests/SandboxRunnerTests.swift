import Foundation
import Testing
@testable import StudyCore

private func makeRunner() -> (SandboxRunner, URL) {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("studyquest-sandbox-\(UUID().uuidString)")
    return (SandboxRunner(root: root), root)
}

/// 像 SwiftTerm 一样在伪终端里启动交互终端（用 script 提供 pty），返回 shell 的 pid。
func startTerminal(_ runner: SandboxRunner, _ ws: SandboxWorkspace) throws -> (Process, Int32) {
    let launch = runner.terminalLaunch(ws)
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/script")
    process.arguments = ["-q", "/dev/null", launch.executable] + launch.args
    process.environment = Dictionary(uniqueKeysWithValues: launch.environment.map {
        let parts = $0.split(separator: "=", maxSplits: 1).map(String.init); return (parts[0], parts.count > 1 ? parts[1] : "")
    })
    process.standardInput = Pipe()  // 保持打开，zsh -i 一直等输入
    process.standardOutput = FileHandle.nullDevice
    try process.run()
    for _ in 0..<200 {
        if let text = try? String(contentsOf: ws.shellPidFile, encoding: .utf8), let pid = Int32(text.split(separator: " ").first ?? "") {
            usleep(300_000)
            return (process, pid)
        }
        usleep(20_000)
    }
    throw SandboxError.unavailable("终端没有启动")
}

func isAlive(_ pid: Int32) -> Bool { kill(pid, 0) == 0 }

@Suite struct SandboxRunnerTests {
    @Test func profileIsNotWritableFromWorkspace() throws {
        let (runner, _) = makeRunner()
        let ws = runner.workspace(attemptId: 1, problemId: 1)
        try runner.prepare(ws, setup: nil)
        let profile = ws.profile.path
        #expect(try runner.run("printf '(version 1)(allow default)' > '\(profile)'", in: ws, timeout: 10).exitCode != 0)
        try runner.run("rm -rf ~/../* ~/../.[!.]*", in: ws, timeout: 10)
        #expect(runner.exists(ws))
        #expect(try String(contentsOf: ws.profile, encoding: .utf8).contains("deny file-write"))
    }

    @Test func terminateTerminalEndsInteractiveShell() throws {
        let (runner, _) = makeRunner()
        let ws = runner.workspace(attemptId: 1, problemId: 1)
        try runner.prepare(ws, setup: nil)
        let (process, pid) = try startTerminal(runner, ws)
        defer { process.terminate() }
        #expect(isAlive(pid))
        runner.terminateTerminal(ws)
        #expect(!isAlive(pid))
    }

    @Test func stalePidFileDoesNotKillOtherProcesses() throws {
        let (runner, _) = makeRunner()
        let ws = runner.workspace(attemptId: 1, problemId: 1)
        try runner.prepare(ws, setup: nil)
        let sleeper = Process()
        sleeper.executableURL = URL(fileURLWithPath: "/bin/sleep")
        sleeper.arguments = ["30"]
        try sleeper.run()
        defer { sleeper.terminate() }
        try "\(sleeper.processIdentifier) /dev/ttys999\n".write(to: ws.shellPidFile, atomically: true, encoding: .utf8)
        runner.terminateTerminal(ws)
        usleep(200_000)
        #expect(sleeper.isRunning)
    }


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

    @Test func preferencesCannotBeWrittenThroughDefaults() throws {
        let (runner, _) = makeRunner()
        let ws = runner.workspace(attemptId: 1, problemId: 1)
        try runner.prepare(ws, setup: nil)
        let domain = "local.studyquest.sandboxprobe.\(UUID().uuidString)"
        let plist = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Preferences/\(domain).plist")
        defer { try? FileManager.default.removeItem(at: plist) }
        #expect(try runner.run("defaults write \(domain) k v", in: ws, timeout: 10).exitCode != 0)
        usleep(500_000)
        #expect(!FileManager.default.fileExists(atPath: plist.path))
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

    @Test func cleanupRemovesStaleVerifyDirectories() throws {
        let (runner, root) = makeRunner()
        let fm = FileManager.default
        let stale = root.appendingPathComponent("verify-stale")
        let fresh = root.appendingPathComponent("verify-fresh")
        try fm.createDirectory(at: stale, withIntermediateDirectories: true)
        try fm.createDirectory(at: fresh, withIntermediateDirectories: true)
        try fm.setAttributes([.modificationDate: Date().addingTimeInterval(-2 * 3600)], ofItemAtPath: stale.path)
        runner.cleanup { _ in true }
        #expect(!fm.fileExists(atPath: stale.path))
        #expect(fm.fileExists(atPath: fresh.path))
    }

    @Test func pipeEndsAreCloseOnExec() throws {
        let (readEnd, writeEnd) = try ProcessRunner.makePipe()
        defer { close(readEnd); close(writeEnd) }
        #expect(fcntl(readEnd, F_GETFD) & FD_CLOEXEC != 0)
        #expect(fcntl(writeEnd, F_GETFD) & FD_CLOEXEC != 0)
    }
}
