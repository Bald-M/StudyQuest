import StudyCore
import SwiftTerm
import SwiftUI

/// 内嵌的沙箱 zsh 终端。视图销毁时结束整个终端会话；要重启终端就换一个 `.id`。
struct TerminalPane: NSViewRepresentable {
    let sandbox: SandboxRunner
    let workspace: SandboxWorkspace

    final class Coordinator {
        let sandbox: SandboxRunner
        let workspace: SandboxWorkspace
        /// 作答页一页有多个终端：落在终端上的滚轮交给外层页面滚动，终端自己的回滚用右侧滚动条。
        var wheelMonitor: Any?
        init(sandbox: SandboxRunner, workspace: SandboxWorkspace) { self.sandbox = sandbox; self.workspace = workspace }
    }

    func makeCoordinator() -> Coordinator { Coordinator(sandbox: sandbox, workspace: workspace) }

    func makeNSView(context: Context) -> LocalProcessTerminalView {
        let view = LocalProcessTerminalView(frame: .zero)
        view.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        let launch = sandbox.terminalLaunch(workspace)
        view.startProcess(executable: launch.executable, args: launch.args, environment: launch.environment)
        context.coordinator.wheelMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak view] event in
            guard let view, event.window === view.window, let page = view.enclosingScrollView,
                  view.bounds.contains(view.convert(event.locationInWindow, from: nil)) else { return event }
            page.scrollWheel(with: event)
            return nil
        }
        return view
    }

    func updateNSView(_ nsView: LocalProcessTerminalView, context: Context) {}

    static func dismantleNSView(_ nsView: LocalProcessTerminalView, coordinator: Coordinator) {
        if let monitor = coordinator.wheelMonitor { NSEvent.removeMonitor(monitor) }
        let (sandbox, workspace) = (coordinator.sandbox, coordinator.workspace)
        DispatchQueue.global().async { sandbox.terminateTerminal(workspace) }
    }
}

/// 终端题的作答区：准备工作区、显示终端、重置，并把命令历史同步成答案。
struct TerminalProblemView: View {
    let sandbox: SandboxRunner
    let attemptId: Int64
    let problem: Problem
    let onHistory: (String) -> Void

    @State private var ready = false
    @State private var error: String?
    @State private var generation = 0
    @State private var confirmReset = false

    private var workspace: SandboxWorkspace { sandbox.workspace(attemptId: attemptId, problemId: problem.id ?? 0) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let error {
                Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
            } else if ready {
                TerminalPane(sandbox: sandbox, workspace: workspace)
                    .id(generation)
                    .frame(minHeight: 320)
            } else {
                ProgressView("正在准备工作区…").frame(maxWidth: .infinity, minHeight: 320)
            }
            HStack {
                Text("这里的 ~ 是本题专用的工作区，命令不会改动电脑上的其他文件。")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("重新打开终端") { Task { await reopen() } }.disabled(!ready)
                Button("重置工作区") { confirmReset = true }.disabled(!ready)
            }
        }
        .task { await prepare(reset: false) }
        .task(id: ready) {
            guard ready else { return }
            var last = ""
            while !Task.isCancelled {
                let text = sandbox.historyText(workspace)
                if text != last {
                    last = text
                    if !text.isEmpty { onHistory(text) }
                }
                try? await Task.sleep(for: .seconds(2))
            }
        }
        .confirmationDialog("重置工作区？", isPresented: $confirmReset) {
            Button("重置", role: .destructive) { Task { await prepare(reset: true) } }
        } message: {
            Text("重置会删除工作区里的所有改动，并恢复题目的初始文件。")
        }
    }

    /// 输入 exit 后终端就结束了：保留工作区，只换一个新的终端会话。
    private func reopen() async {
        ready = false
        let (sandbox, workspace) = (sandbox, workspace)
        await Task.detached { sandbox.terminateTerminal(workspace) }.value
        generation += 1
        ready = true
    }

    private func prepare(reset: Bool) async {
        ready = false
        error = nil
        let (sandbox, workspace, setup) = (sandbox, workspace, problem.sandbox?.setup)
        do {
            try await Task.detached {
                if reset {
                    sandbox.terminateTerminal(workspace)
                    try sandbox.reset(workspace, setup: setup)
                } else {
                    try sandbox.prepare(workspace, setup: setup)
                }
            }.value
            generation += 1
            ready = true
        } catch {
            self.error = error.localizedDescription
        }
    }
}
