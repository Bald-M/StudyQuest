import Foundation

/// 一道终端题的工作区。`work` 是沙箱放行写入的范围：`home` 是学习者看到的 `~`，`support` 放历史、临时文件和配置。
/// 沙箱配置和 shell pid 放在 `work` 之外的 `control`，学习者改不了。
public struct SandboxWorkspace: Sendable, Equatable {
    public let root: URL
    var work: URL { root.appendingPathComponent("work") }
    public var home: URL { work.appendingPathComponent("home") }
    public var support: URL { work.appendingPathComponent(".support") }
    var control: URL { root.appendingPathComponent(".control") }
    var profile: URL { control.appendingPathComponent("profile.sb") }
    var shellPidFile: URL { control.appendingPathComponent("shell.pid") }
    public var history: URL { support.appendingPathComponent("history") }
    public init(root: URL) { self.root = root }
}

/// 一个检查项的执行结果。`exitCode` 为 nil 表示超时被终止。
public struct CheckResult: Codable, Equatable, Sendable {
    public var description: String
    public var passed: Bool
    public var exitCode: Int32?
    public var output: String
    public var points: Double
}

public enum SandboxError: Error, LocalizedError {
    /// sandbox-exec 起不来：环境问题，不是题目或答案的问题。
    case unavailable(String)
    case setupFailed(String)

    public var errorDescription: String? {
        switch self {
        case .unavailable(let detail): "沙箱无法启动：\(detail)"
        case .setupFailed(let output): "工作区初始化脚本执行失败：\(output)"
        }
    }
}

/// 建工作区、在 `sandbox-exec` 里执行脚本和检查、清理工作区。主应用判分与 MCP 出题校验共用。
public final class SandboxRunner: Sendable {
    public static let checkTimeout: TimeInterval = 10
    static let outputLimit = 2000
    private static let sandboxExec = "/usr/bin/sandbox-exec"

    public let root: URL

    public init(root: URL) { self.root = root }

    public static func defaultRoot() throws -> URL {
        let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        return support.appendingPathComponent("StudyQuest/sandboxes")
    }

    public func workspace(attemptId: Int64, problemId: Int64) -> SandboxWorkspace {
        SandboxWorkspace(root: root.appendingPathComponent("attempt-\(attemptId)/problem-\(problemId)"))
    }

    public func exists(_ ws: SandboxWorkspace) -> Bool {
        FileManager.default.fileExists(atPath: ws.profile.path)
    }

    /// 不存在时创建目录结构和配置，再执行 setup；已存在时什么都不做。
    public func prepare(_ ws: SandboxWorkspace, setup: String?) throws {
        guard !exists(ws) else { return }
        let fm = FileManager.default
        try fm.createDirectory(at: ws.home, withIntermediateDirectories: true)
        try fm.createDirectory(at: ws.control, withIntermediateDirectories: true)
        try fm.createDirectory(at: ws.support.appendingPathComponent("tmp"), withIntermediateDirectories: true)
        // macOS 的 /etc/zshrc 会改写 HISTFILE，且 zsh 默认不保存历史：在本 .zshrc（之后执行）里重新指定。
        let zshrc = """
            HISTFILE='\(ws.history.path.replacingOccurrences(of: "'", with: "'\\''"))'
            HISTSIZE=10000
            SAVEHIST=10000
            setopt INC_APPEND_HISTORY
            PROMPT='%~ %# '

            """
        try zshrc.write(to: ws.support.appendingPathComponent(".zshrc"), atomically: true, encoding: .utf8)
        try "[user]\n\tname = StudyQuest\n\temail = learner@studyquest.local\n[init]\n\tdefaultBranch = main\n"
            .write(to: ws.support.appendingPathComponent("gitconfig"), atomically: true, encoding: .utf8)
        try "".write(to: ws.history, atomically: true, encoding: .utf8)
        try SandboxProfile.text(for: Self.realPath(ws.work))
            .write(to: ws.profile, atomically: true, encoding: .utf8)
        if let setup, !setup.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let result = try run(setup, in: ws, timeout: Self.checkTimeout)
            guard result.exitCode == 0 else {
                remove(ws)
                throw SandboxError.setupFailed(result.output)
            }
        }
    }

    public func reset(_ ws: SandboxWorkspace, setup: String?) throws {
        remove(ws)
        try prepare(ws, setup: setup)
    }

    public func remove(_ ws: SandboxWorkspace) {
        try? FileManager.default.removeItem(at: ws.root)
        // 作答目录空了就一起删掉
        let attemptDir = ws.root.deletingLastPathComponent()
        if (try? FileManager.default.contentsOfDirectory(atPath: attemptDir.path))?.isEmpty == true {
            try? FileManager.default.removeItem(at: attemptDir)
        }
    }

    /// 在 home/ 里用 sandbox-exec + zsh -c 运行脚本；超时返回 exitCode nil。
    @discardableResult
    public func run(_ script: String, in ws: SandboxWorkspace, timeout: TimeInterval) throws -> (exitCode: Int32?, output: String) {
        guard FileManager.default.isExecutableFile(atPath: Self.sandboxExec) else {
            throw SandboxError.unavailable("找不到 \(Self.sandboxExec)")
        }
        let cwd = FileManager.default.fileExists(atPath: ws.home.path) ? ws.home : ws.work
        let result = try ProcessRunner.run(
            executable: Self.sandboxExec, args: ["-f", ws.profile.path, "/bin/zsh", "-f", "-c", script],
            environment: environment(ws), directory: cwd.path, timeout: timeout, outputLimit: Self.outputLimit)
        // sandbox-exec 自己失败（例如已经身处别的沙箱）时退出码 71，并以 "sandbox-exec:" 开头报错
        if result.exitCode == 71, result.output.hasPrefix("sandbox-exec:") {
            throw SandboxError.unavailable(result.output.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return result
    }

    public func runChecks(_ checks: [SandboxCheck], in ws: SandboxWorkspace) -> [CheckResult] {
        checks.map { check in
            let result = try? run(check.command, in: ws, timeout: Self.checkTimeout)
            return CheckResult(description: check.description, passed: result?.exitCode == 0, exitCode: result?.exitCode,
                               output: result?.output ?? "", points: check.points)
        }
    }

    /// 出题校验：在临时工作区里先只跑 setup（不能全部通过），再跑参考答案（必须全部通过）。返回中文错误列表。
    public func verify(_ spec: SandboxSpec, referenceAnswer: String) throws -> [String] {
        let ws = SandboxWorkspace(root: root.appendingPathComponent("verify-\(UUID().uuidString)"))
        defer { try? FileManager.default.removeItem(at: ws.root) }
        do { try prepare(ws, setup: spec.setup) } catch SandboxError.setupFailed(let output) {
            return ["setup 执行失败：\(output)"]
        }
        var errors: [String] = []
        if runChecks(spec.checks, in: ws).allSatisfy(\.passed) { errors.append("只执行 setup 就能通过全部检查") }
        let reference = try run(referenceAnswer, in: ws, timeout: Self.checkTimeout)
        if reference.exitCode == nil { errors.append("参考答案执行超时") }
        for result in runChecks(spec.checks, in: ws) where !result.passed {
            errors.append("参考答案没有通过检查：\(result.description)")
        }
        return errors
    }

    /// home/ 下的目录树（相对路径，前 200 行）。
    public func tree(_ ws: SandboxWorkspace) -> String {
        guard let enumerator = FileManager.default.enumerator(atPath: ws.home.path) else { return "（工作区为空）" }
        var lines = ["."]
        while let path = enumerator.nextObject() as? String, lines.count < 200 {
            if path == ".git" || path.hasPrefix(".git/") { enumerator.skipDescendants() }
            lines.append("./" + path)
        }
        return lines.joined(separator: "\n")
    }

    /// 终端里执行过的命令（作为答案保存）。zsh 的历史文件把部分字节"元化"（0x83 后跟原字节 ^ 0x20），
    /// 多行命令的换行前加反斜杠，这里还原成普通文本。
    public func historyText(_ ws: SandboxWorkspace) -> String {
        guard let raw = try? Data(contentsOf: ws.history) else { return "" }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(raw.count)
        var meta = false
        for byte in raw {
            if meta { bytes.append(byte ^ 0x20); meta = false } else if byte == 0x83 { meta = true } else { bytes.append(byte) }
        }
        return String(decoding: bytes, as: UTF8.self).replacingOccurrences(of: "\\\n", with: "\n")
    }

    /// 交互终端的启动参数：可执行文件、参数、环境变量（"KEY=VALUE"）。
    /// 先在沙箱外用 sh 把自己的 pid 和终端设备写进 control（exec 后 pid 不变），再 exec 进沙箱里的 zsh。
    public func terminalLaunch(_ ws: SandboxWorkspace) -> (executable: String, args: [String], environment: [String]) {
        let script = #"echo "$$ $(tty)" > "$1"; exec /usr/bin/sandbox-exec -f "$2" /bin/zsh -c 'cd "$HOME" 2>/dev/null; exec /bin/zsh -i'"#
        return ("/bin/sh", ["-c", script, "sh", ws.shellPidFile.path, ws.profile.path],
                environment(ws).map { "\($0.key)=\($0.value)" }.sorted())
    }

    /// 结束交互终端（含 vim 等前台作业）：先 HUP，0.3 秒后结束挂在该终端设备上的所有进程。同步执行。
    /// pid 文件里记的进程必须仍是在同一终端设备上的 zsh 才动手，避免 pid 被系统复用后误杀别的进程。
    public func terminateTerminal(_ ws: SandboxWorkspace) {
        guard let text = try? String(contentsOf: ws.shellPidFile, encoding: .utf8) else { return }
        try? FileManager.default.removeItem(at: ws.shellPidFile)
        let parts = text.split(whereSeparator: \.isWhitespace).map(String.init)
        guard parts.count == 2, let pid = Int32(parts[0]), pid > 1, parts[1].hasPrefix("/dev/ttys") else { return }
        let tty = String(parts[1].dropFirst("/dev/".count))
        let info = Self.output("/bin/ps", ["-o", "tty=,comm=", "-p", String(pid)]).split(whereSeparator: \.isWhitespace)
        guard info.count == 2, info[0] == tty, info[1].hasSuffix("zsh") else { return }
        // macOS 的 pkill 没有按会话匹配的选项；终端设备只属于这个内嵌终端，按设备匹配能覆盖 shell 的所有作业。
        kill(pid, SIGHUP)
        kill(-pid, SIGHUP)
        usleep(300_000)
        _ = Self.output("/usr/bin/pkill", ["-KILL", "-t", tty])
        kill(-pid, SIGKILL)
    }

    private static func output(_ executable: String, _ args: [String]) -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = args
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return "" }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    /// 删除 shouldKeep 返回 false 的 attempt-<id> 目录，以及 1 小时前留下的 verify-* 目录（出题校验中途崩溃的残留）。
    public func cleanup(shouldKeep: (Int64) -> Bool) {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: root.path) else { return }
        let cutoff = Date().addingTimeInterval(-3600)
        for name in names where name.hasPrefix("verify-") {
            let url = root.appendingPathComponent(name)
            guard let modified = (try? fm.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date, modified < cutoff else { continue }
            try? fm.removeItem(at: url)
        }
        for name in names where name.hasPrefix("attempt-") {
            guard let id = Int64(name.dropFirst("attempt-".count)), !shouldKeep(id) else { continue }
            try? fm.removeItem(at: root.appendingPathComponent(name))
        }
    }

    /// `URL.resolvingSymlinksInPath()` 会去掉 /private 前缀，sandbox 规则匹配不上真实路径，所以用 realpath。
    private static func realPath(_ url: URL) -> URL {
        guard let resolved = realpath(url.path, nil) else { return url }
        defer { free(resolved) }
        return URL(fileURLWithPath: String(cString: resolved))
    }

    private func environment(_ ws: SandboxWorkspace) -> [String: String] {
        [
            "HOME": ws.home.path, "ZDOTDIR": ws.support.path, "TMPDIR": ws.support.appendingPathComponent("tmp").path,
            // zsh 的 here-document 临时文件用 TMPPREFIX（默认 /tmp/zsh），不放进工作区就会被沙箱拒绝
            "TMPPREFIX": ws.support.appendingPathComponent("tmp/zsh").path,
            "HISTFILE": ws.history.path, "GIT_CONFIG_GLOBAL": ws.support.appendingPathComponent("gitconfig").path,
            "SHELL": "/bin/zsh", "TERM": "xterm-256color", "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "zh_CN.UTF-8",
        ]
    }
}
