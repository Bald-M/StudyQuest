import Foundation
import GRDB

public enum StoreError: Error, Equatable {
    case notFound(String)
    case invalid(String)
    case blocked(String)
}

extension StoreError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .notFound(let what): "找不到\(what)"
        case .invalid(let message), .blocked(let message): message
        }
    }
}

/// 所有业务读写的入口。App 与 MCP 服务器共用；每次写入提交后通知其他进程。
public final class StudyStore: Sendable {
    let database: AppDatabase
    public let clock: Clock
    let notifier: ChangeNotifier
    /// 终端题的工作区与检查执行器。
    public let sandbox: SandboxRunner

    var pool: DatabasePool { database.pool }

    public init(database: AppDatabase, clock: Clock, notifier: ChangeNotifier, sandbox: SandboxRunner? = nil) throws {
        self.database = database
        self.clock = clock
        self.notifier = notifier
        self.sandbox = try sandbox ?? SandboxRunner(root: SandboxRunner.defaultRoot())
        let now = clock.now()
        let today = clock.today()
        try database.pool.write { try Seeder.seedIfEmpty($0, now: now, today: today) }
    }
}
