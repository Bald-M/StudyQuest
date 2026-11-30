import Foundation

/// `sandbox-exec` 的配置：只允许写 `root`（本题工作区）和几个终端设备，禁止联网；
/// 也禁止经 cfprefsd 写偏好设置、发送 Apple Events（这些经系统服务代写，文件规则管不到）。
enum SandboxProfile {
    static func text(for root: URL) -> String {
        """
        (version 1)
        (allow default)
        (deny file-write*)
        (allow file-write*
            (subpath "\(escape(root.path))")
            (literal "/dev/null")
            (literal "/dev/tty")
            (regex #"^/dev/ttys[0-9]+$")
            (literal "/dev/ptmx")
            (literal "/dev/dtracehelper"))
        (deny network*)
        (deny appleevent-send)
        (deny mach-lookup
            (global-name "com.apple.cfprefsd.daemon")
            (global-name "com.apple.cfprefsd.agent"))
        """
    }

    private static func escape(_ path: String) -> String {
        path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    }
}
