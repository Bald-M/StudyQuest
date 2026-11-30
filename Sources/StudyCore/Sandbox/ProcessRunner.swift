import Darwin
import Foundation

/// 启动子进程（放进新的进程组），合并 stdout/stderr，超时后杀掉整个进程组。
enum ProcessRunner {
    /// 两端都设 FD_CLOEXEC：同时启动的其他子进程（如内嵌终端）不会继承写端，否则读端一直等不到 EOF。
    static func makePipe() throws -> (readEnd: Int32, writeEnd: Int32) {
        var fds: [Int32] = [0, 0]
        guard pipe(&fds) == 0 else { throw SandboxError.unavailable("无法创建管道") }
        for fd in fds { _ = fcntl(fd, F_SETFD, fcntl(fd, F_GETFD) | FD_CLOEXEC) }
        return (fds[0], fds[1])
    }

    static func run(executable: String, args: [String], environment: [String: String], directory: String,
                    timeout: TimeInterval, outputLimit: Int) throws -> (exitCode: Int32?, output: String) {
        let (readEnd, writeEnd) = try makePipe()

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, writeEnd, 1)
        posix_spawn_file_actions_adddup2(&actions, writeEnd, 2)
        posix_spawn_file_actions_addclose(&actions, readEnd)
        posix_spawn_file_actions_addclose(&actions, writeEnd)
        posix_spawn_file_actions_addchdir_np(&actions, directory)

        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT))
        posix_spawnattr_setpgroup(&attr, 0)

        let argv = ([executable] + args).map { strdup($0) } + [nil]
        let envp = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { (argv + envp).forEach { free($0) } }

        var pid: pid_t = 0
        let status = posix_spawn(&pid, executable, &actions, &attr, argv, envp)
        close(writeEnd)
        guard status == 0 else {
            close(readEnd)
            throw SandboxError.unavailable("无法启动 \(executable)（\(String(cString: strerror(status)))）")
        }

        // 在本线程非阻塞地边读边等：避免子进程写满管道卡住，也不占用 GCD 线程池。只保留前 outputLimit 字节。
        _ = fcntl(readEnd, F_SETFL, fcntl(readEnd, F_GETFL) | O_NONBLOCK)
        defer { close(readEnd) }
        let collected = OutputBuffer(limit: outputLimit)
        var buffer = [UInt8](repeating: 0, count: 8192)
        /// 读完当前可读的数据；读到 EOF 返回 true。
        func drain() -> Bool {
            while true {
                let n = read(readEnd, &buffer, buffer.count)
                if n > 0 { collected.append(buffer[0..<n]); continue }
                return n == 0
            }
        }

        let deadline = Date().addingTimeInterval(timeout)
        var exitCode: Int32?
        var waitStatus: Int32 = 0
        var eof = false
        while true {
            if !eof { eof = drain() }
            let done = waitpid(pid, &waitStatus, WNOHANG)
            if done == pid {
                exitCode = (waitStatus & 0x7f) == 0 ? (waitStatus >> 8) & 0xff : 128 + (waitStatus & 0x7f)
                break
            }
            if Date() >= deadline {
                kill(-pid, SIGKILL)
                waitpid(pid, &waitStatus, 0)
                break
            }
            usleep(10_000)
        }
        // 留在进程组里的后台子进程也一并结束；之后最多再等 1 秒把剩余输出读完。
        kill(-pid, SIGKILL)
        let drainDeadline = Date().addingTimeInterval(1)
        while !eof, Date() < drainDeadline {
            eof = drain()
            if !eof { usleep(10_000) }
        }
        return (exitCode, collected.text)
    }
}

private final class OutputBuffer: @unchecked Sendable {
    private let limit: Int
    private var data = Data()
    private let lock = NSLock()

    init(limit: Int) { self.limit = limit }

    func append(_ bytes: ArraySlice<UInt8>) {
        lock.lock(); defer { lock.unlock() }
        let room = limit - data.count
        if room > 0 { data.append(contentsOf: bytes.prefix(room)) }
    }

    var text: String {
        lock.lock(); defer { lock.unlock() }
        let string = String(decoding: data, as: UTF8.self)
        return String(string.prefix(limit))
    }
}
