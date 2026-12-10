import Foundation
import SQLite3

enum AppDatabase {
    /// 真实用户主目录：主 App 未启用 App Sandbox（见 entitlements，仅有 App Group），
    /// `homeDirectoryForCurrentUser` 通常返回真实主目录；但为防御未来启用沙盒后
    /// 返回容器路径（~/Library/Containers/<id>/Data）导致读不到数据库，
    /// 统一用 getpwuid 取真实用户目录
    private static let realHome: String = {
        if let pw = getpwuid(getuid()), let dir = pw.pointee.pw_dir {
            return String(cString: dir)
        }
        return NSHomeDirectory()
    }()

    static let opencodePath = URL(fileURLWithPath: realHome)
        .appendingPathComponent(".local/share/opencode/opencode.db").path
    static let devecoPath = URL(fileURLWithPath: realHome)
        .appendingPathComponent(".local/share/deveco/deveco.db").path

    static var devecoExists: Bool {
        FileManager.default.fileExists(atPath: devecoPath)
    }
}

/// opencode 数据库会话表读取口径（新版 schema 兼容）。
///
/// 新版 opencode 把会话迁到 `session_v2` 并停止写 `session` 表，两表列集兼容
/// （`session_v2` 是 `session` 的超集）。读取时按 id 分区合并，重叠 id 以旧表
/// `session` 为准（实测重叠行数值完全一致），`session_v2` 只补旧表没有的会话。
/// 这样历史数据不丢、新数据能进，且不会重复计数。
enum OpencodeSessionTable {
    /// 会话表读取用到的列（两表共有，可安全用于 UNION）
    static let columns = "id, project_id, parent_id, slug, directory, title, version, share_url, summary_additions, summary_deletions, summary_files, summary_diffs, revert, permission, time_created, time_updated, time_compacting, time_archived, workspace_id, path, agent, model, cost, tokens_input, tokens_output, tokens_reasoning, tokens_cache_read, tokens_cache_write, metadata"

    /// 新表名（旧版 opencode 无此表）
    static let modernTable = "session_v2"

    /// 主库合并查询：`session` 全量 + `session_v2` 的独有会话。
    ///
    /// **不带外层括号**：SQLite 不接受 `(查询) UNION ALL (查询)` 这种各部件自带括号的复合写法，
    /// 会把括号内当成完整子查询而报 `near "UNION": syntax error`。
    /// 本片段整体作为一条复合查询使用，由 `source(hasDeveco:hasModernTable:alias:)`
    /// 在最外层统一包裹一次括号。
    static var mergedSource: String {
        """
        SELECT \(columns) FROM main.session
         UNION ALL
         SELECT \(columns) FROM main.session_v2
         WHERE id NOT IN (SELECT id FROM main.session)
        """
    }

    /// 旧版兜底：只读 `session` 表
    static let legacyOnlySource = "SELECT \(columns) FROM main.session"

    /// 判定主库是否存在 `session_v2` 表（只读，不抛错）
    static func modernTableExists(_ db: OpaquePointer?) -> Bool {
        tableExists(db, modernTable)
    }

    /// 新版逐条记账表（新版 opencode 停写 `event` 后，token 记账写在此表）
    static let messageTable = "session_message"

    /// 判定主库是否存在 `session_message` 表
    static func sessionMessageTableExists(_ db: OpaquePointer?) -> Bool {
        tableExists(db, messageTable)
    }

    private static func tableExists(_ db: OpaquePointer?, _ name: String) -> Bool {
        guard let db else { return false }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        let sql = "SELECT COUNT(*) FROM main.sqlite_master WHERE type = 'table' AND name = ?"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
        sqlite3_bind_text(stmt, 1, (name as NSString).utf8String, -1, nil)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return false }
        return sqlite3_column_int(stmt, 0) > 0
    }

    /// 构造会话来源别名（`AS <alias>`），仅在**最外层**包裹一次括号。
    ///
    /// SQLite 语法限制：`(A UNION ALL B)` 合法，但 `(A) UNION ALL (B)` 非法。
    /// 因此内部片段（`mergedSource` / `legacyOnlySource`）一律不带括号，
    /// 由这里统一包裹，避免生成 `((...) UNION ALL ...)` 这类结构导致
    /// `near "UNION": syntax error`。
    static func source(hasDeveco: Bool, hasModernTable: Bool, alias: String) -> String {
        let primary = hasModernTable ? mergedSource : legacyOnlySource
        let combined = hasDeveco
            ? "\(primary) UNION ALL SELECT \(columns) FROM deveco.session"
            : primary
        return "(\(combined)) AS \(alias)"
    }
}
