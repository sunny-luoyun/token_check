import Foundation
import OSLog
import SQLite3

@propertyWrapper
struct Atomic<Value> {
    private let lock = NSLock()
    private var value: Value
    init(wrappedValue: Value) { self.value = wrappedValue }
    var wrappedValue: Value {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}

final class TokenDeltaTracker {
    static let shared = TokenDeltaTracker()

    @Atomic var rollbackRecord = RollbackRecord.zero
    @Atomic var sessionRollbacks: [String: RollbackRecord] = [:]
    @Atomic var modelRollbacks: [String: TokenData] = [:]
    @Atomic var dailyRollbacks: [String: RollbackRecord] = [:]
    @Atomic var dailyModelRollbacks: [String: [String: TokenData]] = [:]
    @Atomic var dailyConsumption: [String: TokenData] = [:]
    @Atomic var dailyModelConsumption: [String: [String: TokenData]] = [:]
    @Atomic var hourlyConsumption: [String: TokenData] = [:]
    @Atomic var sessionCostCache: [String: Double] = [:]
    @Atomic var sessionSummaryCache: [String: SummaryData] = [:]
    @Atomic var dailyCostConsumption: [String: Double] = [:]
    @Atomic var hourlyCostConsumption: [String: Double] = [:]
    @Atomic var modelCostConsumption: [String: [String: Double]] = [:]
    @Atomic var dailySummary: [String: SummaryData] = [:]
    @Atomic var sessionDailyDelta: [String: [String: SessionDelta]] = [:]
    @Atomic var sessionActiveDays: [String: Set<String>] = [:]
    @Atomic var dailyActiveSessions: [String: Set<String>] = [:]
    @Atomic var dailyActiveProjects: [String: Set<String>] = [:]
    @Atomic var agentConsumption: [String: [String: TokenData]] = [:]
    @Atomic var projectConsumption: [String: [String: TokenData]] = [:]
    @Atomic var agentCostConsumption: [String: [String: Double]] = [:]
    @Atomic var projectCostConsumption: [String: [String: Double]] = [:]
    @Atomic var coveredDates: Set<String> = []

    // 增量处理缓存：记录上次处理到的 event rowid 和中间状态
    @Atomic var lastProcessedRowId: Int64 = 0
    @Atomic var devecoLastProcessedRowId: Int64 = 0
    /// 新版 opencode `session_message` 聚合水位线（time_created 毫秒），0 表示尚未聚合过
    @Atomic var sessionMessageWatermark: Int64 = 0
    @Atomic var sessionTokenCache: [String: TokenData] = [:]
    @Atomic var sessionModelCache: [String: String] = [:]
    @Atomic var pendingRbCache: [String: SessionDelta] = [:]
    @Atomic var pendingRbModelCache: [String: String] = [:]
    @Atomic var pendingRbTimestampCache: [String: Int64] = [:]

    var hasRollbackData: Bool {
        rollbackRecord.total > 0
    }

    private static let dailyDateFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd"
        df.locale = Locale(identifier: "en_US_POSIX")
        return df
    }()

    /// 持久化检查点：冷启动时从磁盘加载，避免全量重放 event 表
    /// （event 表 45 万行含 4GB+ 大 data 列，全量扫描实测 5-6 秒/次）
    private struct TrackerState: Codable {
        var version: Int
        var lastProcessedRowId: Int64
        var devecoLastProcessedRowId: Int64
        /// 新版 session_message 水位线；旧版本检查点无此字段时为 nil（首次会全量重聚合）
        var sessionMessageWatermark: Int64?
        var rollbackRecord: RollbackRecord
        var sessionRollbacks: [String: RollbackRecord]
        var modelRollbacks: [String: TokenData]
        var dailyRollbacks: [String: RollbackRecord]
        var dailyModelRollbacks: [String: [String: TokenData]]
        var dailyConsumption: [String: TokenData]
        var dailyModelConsumption: [String: [String: TokenData]]
        var hourlyConsumption: [String: TokenData]
        var sessionCostCache: [String: Double]
        var sessionSummaryCache: [String: SummaryData]
        var dailyCostConsumption: [String: Double]
        var hourlyCostConsumption: [String: Double]
        var modelCostConsumption: [String: [String: Double]]
        var dailySummary: [String: SummaryData]
        var sessionDailyDelta: [String: [String: SessionDelta]]
        var sessionActiveDays: [String: Set<String>]
        var dailyActiveSessions: [String: Set<String>]
        var dailyActiveProjects: [String: Set<String>]
        var agentConsumption: [String: [String: TokenData]]
        var projectConsumption: [String: [String: TokenData]]
        var agentCostConsumption: [String: [String: Double]]
        var projectCostConsumption: [String: [String: Double]]
        var coveredDates: Set<String>
        var sessionTokenCache: [String: TokenData]
        var sessionModelCache: [String: String]
        var pendingRbCache: [String: SessionDelta]
        var pendingRbModelCache: [String: String]
        var pendingRbTimestampCache: [String: Int64]
    }

    private static let trackerStateURL: URL = {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return dir.appendingPathComponent("tracker_state.plist")
    }()

    private var didAttemptLoadState = false
    private var lastPersistAt = Date.distantPast
    private static let persistInterval: TimeInterval = 30

    /// 从磁盘加载持久化检查点（仅当上次未加载过且进程内未处理任何事件时）
    private func loadPersistedStateIfNeeded() {
        guard !didAttemptLoadState else { return }
        didAttemptLoadState = true
        guard lastProcessedRowId == 0, devecoLastProcessedRowId == 0 else { return }

        let url = Self.trackerStateURL
        guard let data = try? Data(contentsOf: url),
              let state = try? PropertyListDecoder().decode(TrackerState.self, from: data),
              state.version >= 1 else {
            return
        }

        lastProcessedRowId = state.lastProcessedRowId
        devecoLastProcessedRowId = state.devecoLastProcessedRowId
        // 旧版检查点无该字段（nil）→ 保持 0，首次会从 session_message 全量重聚合一次
        sessionMessageWatermark = state.sessionMessageWatermark ?? 0
        rollbackRecord = state.rollbackRecord
        sessionRollbacks = state.sessionRollbacks
        modelRollbacks = state.modelRollbacks
        dailyRollbacks = state.dailyRollbacks
        dailyModelRollbacks = state.dailyModelRollbacks
        dailyConsumption = state.dailyConsumption
        dailyModelConsumption = state.dailyModelConsumption
        hourlyConsumption = state.hourlyConsumption
        sessionCostCache = state.sessionCostCache
        sessionSummaryCache = state.sessionSummaryCache
        dailyCostConsumption = state.dailyCostConsumption
        hourlyCostConsumption = state.hourlyCostConsumption
        modelCostConsumption = state.modelCostConsumption
        dailySummary = state.dailySummary
        sessionDailyDelta = state.sessionDailyDelta
        sessionActiveDays = state.sessionActiveDays
        dailyActiveSessions = state.dailyActiveSessions
        dailyActiveProjects = state.dailyActiveProjects
        agentConsumption = state.agentConsumption
        projectConsumption = state.projectConsumption
        agentCostConsumption = state.agentCostConsumption
        projectCostConsumption = state.projectCostConsumption
        coveredDates = state.coveredDates
        sessionTokenCache = state.sessionTokenCache
        sessionModelCache = state.sessionModelCache
        pendingRbCache = state.pendingRbCache
        pendingRbModelCache = state.pendingRbModelCache
        pendingRbTimestampCache = state.pendingRbTimestampCache

        logger.notice("从检查点加载 tracker 状态: lastRowid=\(state.lastProcessedRowId, privacy: .public), devecoRowid=\(state.devecoLastProcessedRowId, privacy: .public), 事件数=\(state.dailyConsumption.values.reduce(0) { $0 + $1.total }, privacy: .public)")
    }

    /// 保存当前累计状态到磁盘（进程退出时无条件调用；此时在终止流程中同步执行）
    func savePersistedState() {
        let url = Self.trackerStateURL
        let state = buildStateSnapshot()
        do {
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            let data = try encoder.encode(state)
            try data.write(to: url, options: .atomic)
            logger.notice("tracker 状态已持久化: \(String(format: "%.1f", Double(data.count) / 1_000_000), privacy: .public)MB")
        } catch {
            logger.error("tracker 状态持久化失败: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// 同步构建状态快照（字典均 COW，引用拷贝 O(1)；需在 refresh 同一线程/队列上调用保证一致性）
    private func buildStateSnapshot() -> TrackerState {
        TrackerState(
            version: 2,
            lastProcessedRowId: lastProcessedRowId,
            devecoLastProcessedRowId: devecoLastProcessedRowId,
            sessionMessageWatermark: sessionMessageWatermark,
            rollbackRecord: rollbackRecord,
            sessionRollbacks: sessionRollbacks,
            modelRollbacks: modelRollbacks,
            dailyRollbacks: dailyRollbacks,
            dailyModelRollbacks: dailyModelRollbacks,
            dailyConsumption: dailyConsumption,
            dailyModelConsumption: dailyModelConsumption,
            hourlyConsumption: hourlyConsumption,
            sessionCostCache: sessionCostCache,
            sessionSummaryCache: sessionSummaryCache,
            dailyCostConsumption: dailyCostConsumption,
            hourlyCostConsumption: hourlyCostConsumption,
            modelCostConsumption: modelCostConsumption,
            dailySummary: dailySummary,
            sessionDailyDelta: sessionDailyDelta,
            sessionActiveDays: sessionActiveDays,
            dailyActiveSessions: dailyActiveSessions,
            dailyActiveProjects: dailyActiveProjects,
            agentConsumption: agentConsumption,
            projectConsumption: projectConsumption,
            agentCostConsumption: agentCostConsumption,
            projectCostConsumption: projectCostConsumption,
            coveredDates: coveredDates,
            sessionTokenCache: sessionTokenCache,
            sessionModelCache: sessionModelCache,
            pendingRbCache: pendingRbCache,
            pendingRbModelCache: pendingRbModelCache,
            pendingRbTimestampCache: pendingRbTimestampCache
        )
    }

    private let persistQueue = DispatchQueue(label: "com.luoyun.tokencheck.tracker-persist", qos: .utility)

    /// 节流保存（间隔 persistInterval；供 refresh 完成后调用）。
    /// 在 loadQueue 线程构建一致性快照（O(1) 引用拷贝），编码+落盘放后台队列异步执行。
    func savePersistedStateIfNeeded() {
        let now = Date()
        guard now.timeIntervalSince(lastPersistAt) >= Self.persistInterval else { return }
        lastPersistAt = now
        let snapshot = buildStateSnapshot()
        persistQueue.async {
            do {
                let encoder = PropertyListEncoder()
                encoder.outputFormat = .binary
                let data = try encoder.encode(snapshot)
                try data.write(to: Self.trackerStateURL, options: .atomic)
                self.logger.notice("tracker 状态已持久化: \(String(format: "%.1f", Double(data.count) / 1_000_000), privacy: .public)MB")
            } catch {
                self.logger.error("tracker 状态持久化失败: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private init() {}

    /// 将全部累计状态重置为初值（数据库被重建时回退全量重放）
    private func resetState() {
        rollbackRecord = .zero
        sessionRollbacks = [:]
        modelRollbacks = [:]
        dailyRollbacks = [:]
        dailyModelRollbacks = [:]
        dailyConsumption = [:]
        dailyModelConsumption = [:]
        hourlyConsumption = [:]
        sessionCostCache = [:]
        sessionSummaryCache = [:]
        dailyCostConsumption = [:]
        hourlyCostConsumption = [:]
        modelCostConsumption = [:]
        dailySummary = [:]
        sessionDailyDelta = [:]
        sessionActiveDays = [:]
        dailyActiveSessions = [:]
        dailyActiveProjects = [:]
        agentConsumption = [:]
        projectConsumption = [:]
        agentCostConsumption = [:]
        projectCostConsumption = [:]
        coveredDates = []
        sessionTokenCache = [:]
        sessionModelCache = [:]
        pendingRbCache = [:]
        pendingRbModelCache = [:]
        pendingRbTimestampCache = [:]
        lastProcessedRowId = 0
        devecoLastProcessedRowId = 0
        sessionMessageWatermark = 0
    }

    func refresh(db: OpaquePointer) {
        loadPersistedStateIfNeeded()

        // 获取当前最大 rowid
        var maxStmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT COALESCE(MAX(rowid), 0) FROM event", -1, &maxStmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(maxStmt) }
        var maxRowId: Int64 = 0
        if sqlite3_step(maxStmt) == SQLITE_ROW {
            maxRowId = sqlite3_column_int64(maxStmt, 0)
        }

        // 数据库被重建/事件被清理（rowid 回退）：检查点失效，重置后全量重放
        if maxRowId < lastProcessedRowId {
            logger.notice("event 表 rowid 回退（maxRowId=\(maxRowId, privacy: .public) < lastProcessedRowId=\(self.lastProcessedRowId, privacy: .public)），丢弃检查点全量重放")
            resetState()
        }

        if maxRowId > lastProcessedRowId {
            let startRowId = lastProcessedRowId

            // 加载缓存的 session 状态
            var sessionTokens = sessionTokenCache
            var sessionModels = sessionModelCache
            var pendingRollbacks = pendingRbCache
            var pendingRollbackModels = pendingRbModelCache
            var pendingRollbackTimestamps = pendingRbTimestampCache

            // 加载已有累计值，增量追加
            var rb = rollbackRecord
            var sRb = sessionRollbacks
            var mRb = modelRollbacks
            var dRb = dailyRollbacks
            var dMRb = dailyModelRollbacks
            var dCon = dailyConsumption
            var dMCon = dailyModelConsumption
            var hCon = hourlyConsumption
            var sessionCosts = sessionCostCache
            var sessionSummaries = sessionSummaryCache
            var dCost = dailyCostConsumption
            var hCost = hourlyCostConsumption
            var mCost = modelCostConsumption
            var dSum = dailySummary
            var sDelta = sessionDailyDelta
            var sActive = sessionActiveDays
            var dActiveS = dailyActiveSessions
            var dActiveP = dailyActiveProjects
            var aCon = agentConsumption
            var pCon = projectConsumption
            var aCost = agentCostConsumption
            var pCost = projectCostConsumption
            var covered = coveredDates

            // 必须下推 type 过滤：event 表 44 万行中仅 3.2 万是 token 统计所需的
            // session.updated.1，其余 41 万行（约 3.1GB）是无用的大 volume data，
            // 若在 Swift 层才过滤，SQLite 仍会全量物化 data 列导致冷启动卡 15-20 秒。
            let sql = """
                SELECT rowid, aggregate_id, type, data
                FROM event
                WHERE rowid > ? AND type = 'session.updated.1'
                ORDER BY rowid
            """

            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                sqlite3_finalize(stmt)
                return
            }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, startRowId)

            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let aggregateId = sqlite3_column_text(stmt, 1).map({ String(cString: $0) }),
                      let type = sqlite3_column_text(stmt, 2).map({ String(cString: $0) }),
                      type == "session.updated.1",
                      let data = sqlite3_column_text(stmt, 3).map({ String(cString: $0) }),
                      let jsonData = data.data(using: .utf8),
                      let json = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
                      let info = json["info"] as? [String: Any],
                      let tokensDict = info["tokens"] as? [String: Any]
                else { continue }

                let tokens = TokenData(
                    tokensInput: (tokensDict["input"] as? Int) ?? 0,
                    tokensOutput: (tokensDict["output"] as? Int) ?? 0,
                    tokensReasoning: (tokensDict["reasoning"] as? Int) ?? 0,
                    tokensCacheRead: ((tokensDict["cache"] as? [String: Any])?["read"] as? Int) ?? 0,
                    tokensCacheWrite: ((tokensDict["cache"] as? [String: Any])?["write"] as? Int) ?? 0
                )
                let cost = (info["cost"] as? Double) ?? 0
                let summary = SummaryData(
                    additions: (info["summary"] as? [String: Any])?["additions"] as? Int ?? 0,
                    deletions: (info["summary"] as? [String: Any])?["deletions"] as? Int ?? 0,
                    files: (info["summary"] as? [String: Any])?["files"] as? Int ?? 0
                )

                let eventTimestamp: Int64 = {
                    if let timeObj = info["time"] as? [String: Any], let updated = timeObj["updated"] as? Int64 {
                        return updated
                    }
                    return 0
                }()

                let agent = (info["agent"] as? String) ?? "unknown"
                let projectID = (info["projectID"] as? String) ?? "unknown"

                if let modelKey = extractModelKey(from: info) {
                    sessionModels[aggregateId] = modelKey
                }

                let hasRevert = info["revert"] != nil

                let prevSessionState = sessionTokens[aggregateId]
                if !hasRevert, eventTimestamp > 0 {
                    let dateKey = Self.dailyDateFormatter.string(from: Date(timeIntervalSince1970: Double(eventTimestamp) / 1000))
                    let hour = Calendar.current.component(.hour, from: Date(timeIntervalSince1970: Double(eventTimestamp) / 1000))
                    let hourlyKey = "\(dateKey)/\(String(format: "%02d", hour))"

                    let tokenDelta: TokenData
                    if let prev = prevSessionState {
                        tokenDelta = TokenData(
                            tokensInput: max(0, tokens.tokensInput - prev.tokensInput),
                            tokensOutput: max(0, tokens.tokensOutput - prev.tokensOutput),
                            tokensReasoning: max(0, tokens.tokensReasoning - prev.tokensReasoning),
                            tokensCacheRead: max(0, tokens.tokensCacheRead - prev.tokensCacheRead),
                            tokensCacheWrite: max(0, tokens.tokensCacheWrite - prev.tokensCacheWrite)
                        )
                    } else {
                        tokenDelta = tokens
                    }
                    let prevCost = sessionCosts[aggregateId] ?? 0
                    let costDelta = max(0, cost - prevCost)
                    let prevSummary = sessionSummaries[aggregateId] ?? .zero
                    let summaryDelta = SummaryData(
                        additions: max(0, summary.additions - prevSummary.additions),
                        deletions: max(0, summary.deletions - prevSummary.deletions),
                        files: max(0, summary.files - prevSummary.files)
                    )
                    sessionCosts[aggregateId] = cost
                    sessionSummaries[aggregateId] = summary

                    let hasDelta = tokenDelta.total > 0 || costDelta > 0 || summaryDelta.total > 0
                    if hasDelta {
                        // 有实际增量才标记该日期为事件覆盖（无消耗日期不进入 covered）
                        covered.insert(dateKey)
                        dCon[dateKey] = (dCon[dateKey] ?? .zero) + tokenDelta
                        hCon[hourlyKey] = (hCon[hourlyKey] ?? .zero) + tokenDelta
                        dCost[dateKey] = (dCost[dateKey] ?? 0) + costDelta
                        hCost[hourlyKey] = (hCost[hourlyKey] ?? 0) + costDelta
                        dSum[dateKey] = (dSum[dateKey] ?? .zero) + summaryDelta

                        var sd = sDelta[aggregateId] ?? [:]
                        sd[dateKey] = (sd[dateKey] ?? .zero)
                            + SessionDelta(tokens: tokenDelta, cost: costDelta, summary: summaryDelta, lastUpdated: eventTimestamp)
                        sDelta[aggregateId] = sd

                        if let modelKey = sessionModels[aggregateId] {
                            var dm = dMCon[dateKey] ?? [:]
                            dm[modelKey] = (dm[modelKey] ?? .zero) + tokenDelta
                            dMCon[dateKey] = dm
                            var mc = mCost[dateKey] ?? [:]
                            mc[modelKey] = (mc[modelKey] ?? 0) + costDelta
                            mCost[dateKey] = mc
                        }

                        var ac = aCon[dateKey] ?? [:]
                        ac[agent] = (ac[agent] ?? .zero) + tokenDelta
                        aCon[dateKey] = ac
                        var aco = aCost[dateKey] ?? [:]
                        aco[agent] = (aco[agent] ?? 0) + costDelta
                        aCost[dateKey] = aco
                        var pc = pCon[dateKey] ?? [:]
                        pc[projectID] = (pc[projectID] ?? .zero) + tokenDelta
                        pCon[dateKey] = pc
                        var pco = pCost[dateKey] ?? [:]
                        pco[projectID] = (pco[projectID] ?? 0) + costDelta
                        pCost[dateKey] = pco

                        sActive[aggregateId] = (sActive[aggregateId] ?? []).union([dateKey])
                        dActiveS[dateKey] = (dActiveS[dateKey] ?? []).union([aggregateId])
                        dActiveP[dateKey] = (dActiveP[dateKey] ?? []).union([projectID])
                    }
                }

                if hasRevert {
                    // 保存回滚前的完整状态快照（tokens + cost + summary）
                    pendingRollbacks[aggregateId] = SessionDelta(
                        tokens: sessionTokens[aggregateId] ?? tokens,
                        cost: sessionCosts[aggregateId] ?? cost,
                        summary: sessionSummaries[aggregateId] ?? summary,
                        lastUpdated: eventTimestamp
                    )
                    pendingRollbackModels[aggregateId] = sessionModels[aggregateId]
                    pendingRollbackTimestamps[aggregateId] = eventTimestamp
                    sessionTokens[aggregateId] = tokens
                    sessionCosts[aggregateId] = cost
                    sessionSummaries[aggregateId] = summary
                } else if let preState = pendingRollbacks[aggregateId] {
                    let currentState = SessionDelta(
                        tokens: tokens,
                        cost: cost,
                        summary: summary,
                        lastUpdated: eventTimestamp
                    )
                    let positiveRb = positiveRollback(from: preState - currentState)
                    if positiveRb.total > 0 || positiveRb.rolledBackCost > 0 || positiveRb.rolledBackAdditions > 0 || positiveRb.rolledBackDeletions > 0 || positiveRb.rolledBackFiles > 0 {
                        let rollbackTimestamp = pendingRollbackTimestamps[aggregateId] ?? eventTimestamp
                        let dateKey = Self.dailyDateFormatter.string(from: Date(timeIntervalSince1970: Double(rollbackTimestamp) / 1000))

                        rb += positiveRb
                        sRb[aggregateId] = (sRb[aggregateId] ?? .zero) + positiveRb

                        var existing = dRb[dateKey] ?? .zero
                        existing += positiveRb
                        dRb[dateKey] = existing

                        let modelKey = pendingRollbackModels[aggregateId] ?? sessionModels[aggregateId]
                        if let mk = modelKey {
                            mRb[mk] = (mRb[mk] ?? .zero) + positiveRb.asTokenData
                            var dailyModel = dMRb[dateKey] ?? [:]
                            dailyModel[mk] = (dailyModel[mk] ?? .zero) + positiveRb.asTokenData
                            dMRb[dateKey] = dailyModel
                        }
                    }
                    pendingRollbacks.removeValue(forKey: aggregateId)
                    pendingRollbackModels.removeValue(forKey: aggregateId)
                    pendingRollbackTimestamps.removeValue(forKey: aggregateId)
                    sessionTokens[aggregateId] = tokens
                    sessionCosts[aggregateId] = cost
                    sessionSummaries[aggregateId] = summary
                } else {
                    sessionTokens[aggregateId] = tokens
                    sessionCosts[aggregateId] = cost
                    sessionSummaries[aggregateId] = summary
                }
            }

            // 写回缓存
            sessionTokenCache = sessionTokens
            sessionModelCache = sessionModels
            pendingRbCache = pendingRollbacks
            pendingRbModelCache = pendingRollbackModels
            pendingRbTimestampCache = pendingRollbackTimestamps

            // 写回累计值
            rollbackRecord = rb
            sessionRollbacks = sRb
            modelRollbacks = mRb
            dailyRollbacks = dRb
            dailyModelRollbacks = dMRb
            dailyConsumption = dCon
            dailyModelConsumption = dMCon
            hourlyConsumption = hCon
            sessionCostCache = sessionCosts
            sessionSummaryCache = sessionSummaries
            dailyCostConsumption = dCost
            hourlyCostConsumption = hCost
            modelCostConsumption = mCost
            dailySummary = dSum
            sessionDailyDelta = sDelta
            sessionActiveDays = sActive
            dailyActiveSessions = dActiveS
            dailyActiveProjects = dActiveP
            agentConsumption = aCon
            projectConsumption = pCon
            agentCostConsumption = aCost
            projectCostConsumption = pCost
            coveredDates = covered

            lastProcessedRowId = maxRowId
        }

        // 独立打开 deveco.db 处理事件（不依赖 ATTACH，避免 WAL 快照问题）
        // 无论 opencode 是否有新事件，deveco 事件都必须独立处理
        refreshDevecoEvents()

        // 新版 opencode 停写 event 表（事件溯源已迁到 session_message），
        // event 路径会永久无增量；此处从 session_message 聚合按 message 逐条记账
        refreshSessionMessages(db: db)

        savePersistedStateIfNeeded()
    }

    // MARK: - 新版 opencode：session_message 聚合路径

    /// 旧 `event` 路径最后一次覆盖到的时间（毫秒）。
    ///
    /// **防止重复计数的关键边界**：`session_message` 是旧 `message`/`event` 的完整镜像
    /// （实测 8-9 月逐日 token 与旧 `message` 表完全相同），若从表头全量聚合，
    /// 历史数据会被算两遍。因此本路径只处理 `time_created > legacyEventCutoverMs` 的消息，
    /// 即旧 event 表停写之后才产生的新数据。
    ///
    /// 该值取「旧 message 表最后一条 assistant 消息的时间」与「session 表最后更新时间」的较大者：
    /// 旧 opencode 停写后，两个旧表都不再前进，因此这就是新旧口径的交界。
    @Atomic var legacyEventCutoverMs: Int64 = 0

    /// 探测旧 event/message 口径的时间交界（缓存，进程内只算一次）
    private func legacyCutoverMs(db: OpaquePointer) -> Int64 {
        if legacyEventCutoverMs > 0 { return legacyEventCutoverMs }
        var cutoff: Int64 = 0
        func maxOf(_ sql: String) {
            var st: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(st) }
            guard sqlite3_step(st) == SQLITE_ROW else { return }
            cutoff = max(cutoff, sqlite3_column_int64(st, 0))
        }
        maxOf("SELECT COALESCE(MAX(time_created), 0) FROM main.message")
        maxOf("SELECT COALESCE(MAX(time_updated), 0) FROM main.session")
        maxOf("SELECT COALESCE(MAX(time_created), 0) FROM main.part")
        legacyEventCutoverMs = cutoff
        if cutoff > 0 {
            logger.notice("旧 event/message 口径交界: \(Self.dailyDateFormatter.string(from: Date(timeIntervalSince1970: Double(cutoff) / 1000)), privacy: .public)，此后消息由 session_message 路径记账")
        }
        return cutoff
    }

    /// 新版 opencode 把逐次调用记账写在 `session_message`（type='assistant'，data.tokens），
    /// 且 `event` 表不再有新行。此路径以 message 为单位累加消耗，
    /// 与 event 路径共享同一套日/时/模型/agent/项目聚合结构。
    ///
    /// 增量策略：起点 = max(`sessionMessageWatermark`, 旧口径交界)，
    /// 只处理旧 event 口径没覆盖过的新消息，避免历史数据重复计数。
    private func refreshSessionMessages(db: OpaquePointer) {
        guard OpencodeSessionTable.sessionMessageTableExists(db) else { return }

        let cutover = legacyCutoverMs(db: db)

        // 取表内最大时间戳做水位线，并判断是否回退（数据库重建/清理）
        var maxStmt: OpaquePointer?
        guard sqlite3_prepare_v2(
            db,
            "SELECT COALESCE(MAX(time_created), 0) FROM session_message WHERE type = 'assistant'",
            -1, &maxStmt, nil
        ) == SQLITE_OK else { return }
        defer { sqlite3_finalize(maxStmt) }
        var maxTime: Int64 = 0
        if sqlite3_step(maxStmt) == SQLITE_ROW {
            maxTime = sqlite3_column_int64(maxStmt, 0)
        }

        if maxTime < sessionMessageWatermark {
            logger.notice("session_message 水位线回退（max=\(maxTime, privacy: .public) < watermark=\(self.sessionMessageWatermark, privacy: .public)），重置后重聚合")
            resetSessionMessageState()
        }

        // 起点不得早于旧口径交界，否则会把旧 event 已统计过的历史消息重复累加
        let startTime = max(sessionMessageWatermark, cutover)
        guard maxTime > startTime else { return }

        var sessionModels = sessionModelCache
        var dCon = dailyConsumption
        var dMCon = dailyModelConsumption
        var hCon = hourlyConsumption
        var dCost = dailyCostConsumption
        var hCost = hourlyCostConsumption
        var mCost = modelCostConsumption
        var sDelta = sessionDailyDelta
        var sActive = sessionActiveDays
        var dActiveS = dailyActiveSessions
        var dActiveP = dailyActiveProjects
        var aCon = agentConsumption
        var pCon = projectConsumption
        var aCost = agentCostConsumption
        var pCost = projectCostConsumption
        var covered = coveredDates

        // 只取记账必需列；content 等大字段不参与，避免全量物化
        let sql = """
            SELECT session_id, time_created, data,
                   COALESCE((SELECT s.project_id FROM session_v2 s WHERE s.id = session_message.session_id), 'unknown')
            FROM session_message
            WHERE type = 'assistant' AND time_created > ?
            ORDER BY time_created
        """

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            logger.error("session_message 查询失败: \(String(cString: sqlite3_errmsg(db)))")
            return
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, startTime)

        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let sessionID = sqlite3_column_text(stmt, 0).map({ String(cString: $0) }),
                  let dataText = sqlite3_column_text(stmt, 2).map({ String(cString: $0) }),
                  let json = try? JSONSerialization.jsonObject(with: Data(dataText.utf8)) as? [String: Any],
                  let tokensDict = json["tokens"] as? [String: Any]
            else { continue }

            // 只统计 model 来源的 assistant 消息（data.model 存在即模型调用）
            guard let modelDict = json["model"] as? [String: Any],
                  let modelId = modelDict["id"] as? String, !modelId.isEmpty
            else { continue }

            let tsMs = sqlite3_column_int64(stmt, 1)
            guard tsMs > 0 else { continue }

            let tokens = TokenData(
                tokensInput: (tokensDict["input"] as? Int) ?? 0,
                tokensOutput: (tokensDict["output"] as? Int) ?? 0,
                tokensReasoning: (tokensDict["reasoning"] as? Int) ?? 0,
                tokensCacheRead: ((tokensDict["cache"] as? [String: Any])?["read"] as? Int) ?? 0,
                tokensCacheWrite: ((tokensDict["cache"] as? [String: Any])?["write"] as? Int) ?? 0
            )
            let cost = (json["cost"] as? Double) ?? 0
            let agent = (json["agent"] as? String) ?? "unknown"
            let projectID = sqlite3_column_text(stmt, 3).map({ String(cString: $0) }) ?? "unknown"

            let providerID = modelDict["providerID"] as? String ?? "opencode"
            let variantRaw = modelDict["variant"] as? String ?? "default"
            let variant = variantRaw == "max" ? "default" : variantRaw
            let modelKey = "\(providerID)/\(modelId)/\(variant)"
            sessionModels[sessionID] = modelKey

            let date = Date(timeIntervalSince1970: Double(tsMs) / 1000)
            let dateKey = Self.dailyDateFormatter.string(from: date)
            let hour = Calendar.current.component(.hour, from: date)
            let hourlyKey = "\(dateKey)/\(String(format: "%02d", hour))"

            // 单条 message 的 tokens 即该次调用的独立记账，直接累加（无 session 累计-差分语义）
            guard tokens.total > 0 || cost > 0 else { continue }

            covered.insert(dateKey)
            dCon[dateKey] = (dCon[dateKey] ?? .zero) + tokens
            hCon[hourlyKey] = (hCon[hourlyKey] ?? .zero) + tokens
            dCost[dateKey] = (dCost[dateKey] ?? 0) + cost
            hCost[hourlyKey] = (hCost[hourlyKey] ?? 0) + cost

            var dm = dMCon[dateKey] ?? [:]
            dm[modelKey] = (dm[modelKey] ?? .zero) + tokens
            dMCon[dateKey] = dm
            var mc = mCost[dateKey] ?? [:]
            mc[modelKey] = (mc[modelKey] ?? 0) + cost
            mCost[dateKey] = mc

            var ac = aCon[dateKey] ?? [:]
            ac[agent] = (ac[agent] ?? .zero) + tokens
            aCon[dateKey] = ac
            var aco = aCost[dateKey] ?? [:]
            aco[agent] = (aco[agent] ?? 0) + cost
            aCost[dateKey] = aco
            var pc = pCon[dateKey] ?? [:]
            pc[projectID] = (pc[projectID] ?? .zero) + tokens
            pCon[dateKey] = pc
            var pco = pCost[dateKey] ?? [:]
            pco[projectID] = (pco[projectID] ?? 0) + cost
            pCost[dateKey] = pco

            // 会话级日增量（用于会话历史列表）
            var sd = sDelta[sessionID] ?? [:]
            sd[dateKey] = (sd[dateKey] ?? .zero)
                + SessionDelta(tokens: tokens, cost: cost, summary: .zero, lastUpdated: tsMs)
            sDelta[sessionID] = sd

            sActive[sessionID] = (sActive[sessionID] ?? []).union([dateKey])
            dActiveS[dateKey] = (dActiveS[dateKey] ?? []).union([sessionID])
            dActiveP[dateKey] = (dActiveP[dateKey] ?? []).union([projectID])
        }

        sessionModelCache = sessionModels
        dailyConsumption = dCon
        dailyModelConsumption = dMCon
        hourlyConsumption = hCon
        dailyCostConsumption = dCost
        hourlyCostConsumption = hCost
        modelCostConsumption = mCost
        sessionDailyDelta = sDelta
        sessionActiveDays = sActive
        dailyActiveSessions = dActiveS
        dailyActiveProjects = dActiveP
        agentConsumption = aCon
        projectConsumption = pCon
        agentCostConsumption = aCost
        projectCostConsumption = pCost
        coveredDates = covered
        sessionMessageWatermark = maxTime
    }

    /// 新版路径状态重置（仅清本路径水位线，不动 event 路径的检查点）
    private func resetSessionMessageState() {
        sessionMessageWatermark = 0
    }

    private let logger = Logger(subsystem: "com.luoyun.tokencheck", category: "delta-tracker")

    private func refreshDevecoEvents() {
        var devoDb: OpaquePointer?
        guard sqlite3_open_v2(AppDatabase.devecoPath, &devoDb, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
              let devoDb else {
            logger.error("无法打开 deveco.db: \(AppDatabase.devecoPath)")
            return
        }
        defer { sqlite3_close(devoDb) }
        sqlite3_busy_timeout(devoDb, 3000)

        var maxStmt: OpaquePointer?
        let sql = "SELECT COALESCE(MAX(rowid), 0) FROM event"
        guard sqlite3_prepare_v2(devoDb, sql, -1, &maxStmt, nil) == SQLITE_OK else {
            logger.error("deveco.event 查询失败: \(String(cString: sqlite3_errmsg(devoDb)))")
            return
        }
        defer { sqlite3_finalize(maxStmt) }
        var maxRowId: Int64 = 0
        if sqlite3_step(maxStmt) == SQLITE_ROW {
            maxRowId = sqlite3_column_int64(maxStmt, 0)
        }
        var startRowId = devecoLastProcessedRowId
        // deveco.db 被重建（rowid 回退）：重置后从 0 全量重放
        if maxRowId < startRowId {
            logger.notice("deveco event 表 rowid 回退（maxRowId=\(maxRowId, privacy: .public) < devecoLastProcessedRowId=\(startRowId, privacy: .public)），重置检查点")
            resetState()
            startRowId = devecoLastProcessedRowId
        }
        guard maxRowId > startRowId else { return }

        var sessionTokens = sessionTokenCache
        var sessionModels = sessionModelCache
        var pendingRollbacks = pendingRbCache
        var pendingRollbackModels = pendingRbModelCache
        var pendingRollbackTimestamps = pendingRbTimestampCache

        var rb = rollbackRecord
        var sRb = sessionRollbacks
        var mRb = modelRollbacks
        var dRb = dailyRollbacks
        var dMRb = dailyModelRollbacks
        var dCon = dailyConsumption
        var dMCon = dailyModelConsumption
        var hCon = hourlyConsumption
        var sessionCosts = sessionCostCache
        var sessionSummaries = sessionSummaryCache
        var dCost = dailyCostConsumption
        var hCost = hourlyCostConsumption
        var mCost = modelCostConsumption
        var dSum = dailySummary
        var sDelta = sessionDailyDelta
        var sActive = sessionActiveDays
        var dActiveS = dailyActiveSessions
        var dActiveP = dailyActiveProjects
        var aCon = agentConsumption
        var pCon = projectConsumption
        var aCost = agentCostConsumption
        var pCost = projectCostConsumption
        var covered = coveredDates

        let eventSQL = """
            SELECT rowid, aggregate_id, type, data
            FROM event
            WHERE rowid > ? AND type = 'session.updated.1'
            ORDER BY rowid
        """

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(devoDb, eventSQL, -1, &stmt, nil) == SQLITE_OK else {
            logger.error("deveco.event 事件查询失败: \(String(cString: sqlite3_errmsg(devoDb)))")
            sqlite3_finalize(stmt)
            return
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, startRowId)

        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let aggregateId = sqlite3_column_text(stmt, 1).map({ String(cString: $0) }),
                  let type = sqlite3_column_text(stmt, 2).map({ String(cString: $0) }),
                  type == "session.updated.1",
                  let data = sqlite3_column_text(stmt, 3).map({ String(cString: $0) }),
                  let jsonData = data.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
                  let info = json["info"] as? [String: Any],
                  let tokensDict = info["tokens"] as? [String: Any]
            else { continue }

            let tokens = TokenData(
                tokensInput: (tokensDict["input"] as? Int) ?? 0,
                tokensOutput: (tokensDict["output"] as? Int) ?? 0,
                tokensReasoning: (tokensDict["reasoning"] as? Int) ?? 0,
                tokensCacheRead: ((tokensDict["cache"] as? [String: Any])?["read"] as? Int) ?? 0,
                tokensCacheWrite: ((tokensDict["cache"] as? [String: Any])?["write"] as? Int) ?? 0
            )
            let cost = (info["cost"] as? Double) ?? 0
            let summary = SummaryData(
                additions: (info["summary"] as? [String: Any])?["additions"] as? Int ?? 0,
                deletions: (info["summary"] as? [String: Any])?["deletions"] as? Int ?? 0,
                files: (info["summary"] as? [String: Any])?["files"] as? Int ?? 0
            )

            let eventTimestamp: Int64 = {
                if let timeObj = info["time"] as? [String: Any], let updated = timeObj["updated"] as? Int64 {
                    return updated
                }
                return 0
            }()

            let agent = (info["agent"] as? String) ?? "unknown"
            let projectID = (info["projectID"] as? String) ?? "unknown"

            if let modelKey = extractModelKey(from: info) {
                sessionModels[aggregateId] = modelKey
            }

            let hasRevert = info["revert"] != nil

            let prevSessionState = sessionTokens[aggregateId]
            if !hasRevert, eventTimestamp > 0 {
                let dateKey = Self.dailyDateFormatter.string(from: Date(timeIntervalSince1970: Double(eventTimestamp) / 1000))
                let hour = Calendar.current.component(.hour, from: Date(timeIntervalSince1970: Double(eventTimestamp) / 1000))
                let hourlyKey = "\(dateKey)/\(String(format: "%02d", hour))"

                let tokenDelta: TokenData
                if let prev = prevSessionState {
                    tokenDelta = TokenData(
                        tokensInput: max(0, tokens.tokensInput - prev.tokensInput),
                        tokensOutput: max(0, tokens.tokensOutput - prev.tokensOutput),
                        tokensReasoning: max(0, tokens.tokensReasoning - prev.tokensReasoning),
                        tokensCacheRead: max(0, tokens.tokensCacheRead - prev.tokensCacheRead),
                        tokensCacheWrite: max(0, tokens.tokensCacheWrite - prev.tokensCacheWrite)
                    )
                } else {
                    tokenDelta = tokens
                }
                let prevCost = sessionCosts[aggregateId] ?? 0
                let costDelta = max(0, cost - prevCost)
                let prevSummary = sessionSummaries[aggregateId] ?? .zero
                let summaryDelta = SummaryData(
                    additions: max(0, summary.additions - prevSummary.additions),
                    deletions: max(0, summary.deletions - prevSummary.deletions),
                    files: max(0, summary.files - prevSummary.files)
                )
                sessionCosts[aggregateId] = cost
                sessionSummaries[aggregateId] = summary

                let hasDelta = tokenDelta.total > 0 || costDelta > 0 || summaryDelta.total > 0
                if hasDelta {
                    // 有实际增量才标记该日期为事件覆盖（无消耗日期不进入 covered）
                    covered.insert(dateKey)
                    dCon[dateKey] = (dCon[dateKey] ?? .zero) + tokenDelta
                    hCon[hourlyKey] = (hCon[hourlyKey] ?? .zero) + tokenDelta
                    dCost[dateKey] = (dCost[dateKey] ?? 0) + costDelta
                    hCost[hourlyKey] = (hCost[hourlyKey] ?? 0) + costDelta
                    dSum[dateKey] = (dSum[dateKey] ?? .zero) + summaryDelta

                    var sd = sDelta[aggregateId] ?? [:]
                    sd[dateKey] = (sd[dateKey] ?? .zero)
                        + SessionDelta(tokens: tokenDelta, cost: costDelta, summary: summaryDelta, lastUpdated: eventTimestamp)
                    sDelta[aggregateId] = sd

                    if let modelKey = sessionModels[aggregateId] {
                        var dm = dMCon[dateKey] ?? [:]
                        dm[modelKey] = (dm[modelKey] ?? .zero) + tokenDelta
                        dMCon[dateKey] = dm
                        var mc = mCost[dateKey] ?? [:]
                        mc[modelKey] = (mc[modelKey] ?? 0) + costDelta
                        mCost[dateKey] = mc
                    }

                    var ac = aCon[dateKey] ?? [:]
                    ac[agent] = (ac[agent] ?? .zero) + tokenDelta
                    aCon[dateKey] = ac
                    var aco = aCost[dateKey] ?? [:]
                    aco[agent] = (aco[agent] ?? 0) + costDelta
                    aCost[dateKey] = aco
                    var pc = pCon[dateKey] ?? [:]
                    pc[projectID] = (pc[projectID] ?? .zero) + tokenDelta
                    pCon[dateKey] = pc
                    var pco = pCost[dateKey] ?? [:]
                    pco[projectID] = (pco[projectID] ?? 0) + costDelta
                    pCost[dateKey] = pco

                    sActive[aggregateId] = (sActive[aggregateId] ?? []).union([dateKey])
                    dActiveS[dateKey] = (dActiveS[dateKey] ?? []).union([aggregateId])
                    dActiveP[dateKey] = (dActiveP[dateKey] ?? []).union([projectID])
                }
            }

            if hasRevert {
                // 保存回滚前的完整状态快照（tokens + cost + summary）
                pendingRollbacks[aggregateId] = SessionDelta(
                    tokens: sessionTokens[aggregateId] ?? tokens,
                    cost: sessionCosts[aggregateId] ?? cost,
                    summary: sessionSummaries[aggregateId] ?? summary,
                    lastUpdated: eventTimestamp
                )
                pendingRollbackModels[aggregateId] = sessionModels[aggregateId]
                pendingRollbackTimestamps[aggregateId] = eventTimestamp
                sessionTokens[aggregateId] = tokens
                sessionCosts[aggregateId] = cost
                sessionSummaries[aggregateId] = summary
            } else if let preState = pendingRollbacks[aggregateId] {
                let currentState = SessionDelta(
                    tokens: tokens,
                    cost: cost,
                    summary: summary,
                    lastUpdated: eventTimestamp
                )
                let positiveRb = positiveRollback(from: preState - currentState)
                if positiveRb.total > 0 || positiveRb.rolledBackCost > 0 || positiveRb.rolledBackAdditions > 0 || positiveRb.rolledBackDeletions > 0 || positiveRb.rolledBackFiles > 0 {
                    let rollbackTimestamp = pendingRollbackTimestamps[aggregateId] ?? eventTimestamp
                    let dateKey = Self.dailyDateFormatter.string(from: Date(timeIntervalSince1970: Double(rollbackTimestamp) / 1000))

                    rb += positiveRb
                    sRb[aggregateId] = (sRb[aggregateId] ?? .zero) + positiveRb

                    var existing = dRb[dateKey] ?? .zero
                    existing += positiveRb
                    dRb[dateKey] = existing

                    let modelKey = pendingRollbackModels[aggregateId] ?? sessionModels[aggregateId]
                    if let mk = modelKey {
                        mRb[mk] = (mRb[mk] ?? .zero) + positiveRb.asTokenData
                        var dailyModel = dMRb[dateKey] ?? [:]
                        dailyModel[mk] = (dailyModel[mk] ?? .zero) + positiveRb.asTokenData
                        dMRb[dateKey] = dailyModel
                    }
                }
                pendingRollbacks.removeValue(forKey: aggregateId)
                pendingRollbackModels.removeValue(forKey: aggregateId)
                pendingRollbackTimestamps.removeValue(forKey: aggregateId)
                sessionTokens[aggregateId] = tokens
                sessionCosts[aggregateId] = cost
                sessionSummaries[aggregateId] = summary
            } else {
                sessionTokens[aggregateId] = tokens
                sessionCosts[aggregateId] = cost
                sessionSummaries[aggregateId] = summary
            }
        }

        sessionTokenCache = sessionTokens
        sessionModelCache = sessionModels
        pendingRbCache = pendingRollbacks
        pendingRbModelCache = pendingRollbackModels
        pendingRbTimestampCache = pendingRollbackTimestamps

        rollbackRecord = rb
        sessionRollbacks = sRb
        modelRollbacks = mRb
        dailyRollbacks = dRb
        dailyModelRollbacks = dMRb
        dailyConsumption = dCon
        dailyModelConsumption = dMCon
        hourlyConsumption = hCon
        sessionCostCache = sessionCosts
        sessionSummaryCache = sessionSummaries
        dailyCostConsumption = dCost
        hourlyCostConsumption = hCost
        modelCostConsumption = mCost
        dailySummary = dSum
        sessionDailyDelta = sDelta
        sessionActiveDays = sActive
        dailyActiveSessions = dActiveS
        dailyActiveProjects = dActiveP
        agentConsumption = aCon
        projectConsumption = pCon
        agentCostConsumption = aCost
        projectCostConsumption = pCost
        coveredDates = covered

        devecoLastProcessedRowId = maxRowId
    }

    /// 将回滚差量截断为正值，记入 rollback 账本
    private func positiveRollback(from diff: SessionDelta) -> RollbackRecord {
        RollbackRecord(
            rolledBackInput: max(0, diff.tokens.tokensInput),
            rolledBackOutput: max(0, diff.tokens.tokensOutput),
            rolledBackReasoning: max(0, diff.tokens.tokensReasoning),
            rolledBackCacheRead: max(0, diff.tokens.tokensCacheRead),
            rolledBackCacheWrite: max(0, diff.tokens.tokensCacheWrite),
            rolledBackCost: max(0, diff.cost),
            rolledBackAdditions: max(0, diff.summary.additions),
            rolledBackDeletions: max(0, diff.summary.deletions),
            rolledBackFiles: max(0, diff.summary.files)
        )
    }

    func rollback(year: String?, month: String?, day: String?) -> RollbackRecord {
        dailyRollbacks.filter { key, _ in
            Self.matchesDateFilter(key, year: year, month: month, day: day)
        }.reduce(.zero) { $0 + $1.value }
    }

    func modelRollbacks(year: String?, month: String?, day: String?) -> [String: TokenData] {
        let matchingKeys = Set(dailyModelRollbacks.keys.filter { key in
            Self.matchesDateFilter(key, year: year, month: month, day: day)
        })
        var result: [String: TokenData] = [:]
        for key in matchingKeys {
            guard let modelRb = dailyModelRollbacks[key] else { continue }
            for (modelKey, tokens) in modelRb {
                result[modelKey] = (result[modelKey] ?? .zero) + tokens
            }
        }
        return result
    }

    func rollback(from startDate: Date, to endDate: Date) -> RollbackRecord {
        let keys = dateKeysInRange(from: startDate, to: endDate)
        return dailyRollbacks.filter { keys.contains($0.key) }.reduce(.zero) { $0 + $1.value }
    }

    func modelRollbacks(from startDate: Date, to endDate: Date) -> [String: TokenData] {
        let keys = dateKeysInRange(from: startDate, to: endDate)
        var result: [String: TokenData] = [:]
        for (key, modelRb) in dailyModelRollbacks where keys.contains(key) {
            for (modelKey, tokens) in modelRb {
                result[modelKey] = (result[modelKey] ?? .zero) + tokens
            }
        }
        return result
    }

    private func dateKeysInRange(from startDate: Date, to endDate: Date) -> Set<String> {
        let cal = Calendar.current
        let start = cal.startOfDay(for: startDate)
        guard let end = cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: endDate)) else { return [] }
        var keys: Set<String> = []
        var current = start
        while current < end {
            keys.insert(Self.dailyDateFormatter.string(from: current))
            guard let next = cal.date(byAdding: .day, value: 1, to: current) else { break }
            current = next
        }
        return keys
    }

    func rollback(days: Int) -> RollbackRecord {
        let cal = Calendar.current
        let today = cal.startOfDay(for: Date())
        guard let startDate = cal.date(byAdding: .day, value: -(days - 1), to: today) else { return .zero }
        var dateKeys: Set<String> = []
        for i in 0..<days {
            if let date = cal.date(byAdding: .day, value: i, to: startDate) {
                dateKeys.insert(Self.dailyDateFormatter.string(from: date))
            }
        }
        return dailyRollbacks.filter { dateKeys.contains($0.key) }.reduce(.zero) { $0 + $1.value }
    }

    func modelRollbacks(days: Int) -> [String: TokenData] {
        let cal = Calendar.current
        let today = cal.startOfDay(for: Date())
        guard let startDate = cal.date(byAdding: .day, value: -(days - 1), to: today) else { return [:] }
        var dateKeys: Set<String> = []
        for i in 0..<days {
            if let date = cal.date(byAdding: .day, value: i, to: startDate) {
                dateKeys.insert(Self.dailyDateFormatter.string(from: date))
            }
        }
        var result: [String: TokenData] = [:]
        for (key, modelRb) in dailyModelRollbacks where dateKeys.contains(key) {
            for (modelKey, tokens) in modelRb {
                result[modelKey] = (result[modelKey] ?? .zero) + tokens
            }
        }
        return result
    }

    // MARK: - Daily Consumption Query Methods

    func consumption(year: String?, month: String?, day: String?) -> TokenData {
        dailyConsumption.filter { key, _ in
            Self.matchesDateFilter(key, year: year, month: month, day: day)
        }.reduce(.zero) { $0 + $1.value }
    }

    func modelConsumption(year: String?, month: String?, day: String?) -> [String: TokenData] {
        let matchingKeys = Set(dailyModelConsumption.keys.filter { key in
            Self.matchesDateFilter(key, year: year, month: month, day: day)
        })
        var result: [String: TokenData] = [:]
        for key in matchingKeys {
            guard let mc = dailyModelConsumption[key] else { continue }
            for (modelKey, tokens) in mc {
                result[modelKey] = (result[modelKey] ?? .zero) + tokens
            }
        }
        return result
    }

    func consumption(from startDate: Date, to endDate: Date) -> TokenData {
        let keys = dateKeysInRange(from: startDate, to: endDate)
        return dailyConsumption.filter { keys.contains($0.key) }.reduce(.zero) { $0 + $1.value }
    }

    func modelConsumption(from startDate: Date, to endDate: Date) -> [String: TokenData] {
        let keys = dateKeysInRange(from: startDate, to: endDate)
        var result: [String: TokenData] = [:]
        for (key, mc) in dailyModelConsumption where keys.contains(key) {
            for (modelKey, tokens) in mc {
                result[modelKey] = (result[modelKey] ?? .zero) + tokens
            }
        }
        return result
    }

    func consumption(days: Int) -> TokenData {
        let cal = Calendar.current
        let today = cal.startOfDay(for: Date())
        guard let startDate = cal.date(byAdding: .day, value: -(days - 1), to: today) else { return .zero }
        var dateKeys: Set<String> = []
        for i in 0..<days {
            if let date = cal.date(byAdding: .day, value: i, to: startDate) {
                dateKeys.insert(Self.dailyDateFormatter.string(from: date))
            }
        }
        return dailyConsumption.filter { dateKeys.contains($0.key) }.reduce(.zero) { $0 + $1.value }
    }

    func modelConsumption(days: Int) -> [String: TokenData] {
        let cal = Calendar.current
        let today = cal.startOfDay(for: Date())
        guard let startDate = cal.date(byAdding: .day, value: -(days - 1), to: today) else { return [:] }
        var dateKeys: Set<String> = []
        for i in 0..<days {
            if let date = cal.date(byAdding: .day, value: i, to: startDate) {
                dateKeys.insert(Self.dailyDateFormatter.string(from: date))
            }
        }
        var result: [String: TokenData] = [:]
        for (key, mc) in dailyModelConsumption where dateKeys.contains(key) {
            for (modelKey, tokens) in mc {
                result[modelKey] = (result[modelKey] ?? .zero) + tokens
            }
        }
        return result
    }

    // MARK: - Daily ModelUsage Conversion

    func dailyModelUsage(from startDate: Date, to endDate: Date) -> [DailyModelUsage] {
        let keys = dateKeysInRange(from: startDate, to: endDate)
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd"
        df.locale = Locale(identifier: "en_US_POSIX")
        var result: [DailyModelUsage] = []
        for dateKey in keys.sorted() {
            guard let date = df.date(from: dateKey) else { continue }
            guard let mc = dailyModelConsumption[dateKey], !mc.isEmpty else { continue }
            for (modelKey, tokens) in mc {
                let parts = modelKey.split(separator: "/")
                let providerID = String(parts[0])
                let modelId = parts.count > 1 ? String(parts[1]) : "unknown"
                let variant = parts.count > 2 ? String(parts[2]) : "default"
                result.append(DailyModelUsage(
                    id: "\(dateKey)/\(modelKey)",
                    date: date,
                    providerID: providerID,
                    modelId: modelId,
                    variant: variant,
                    inputTokens: tokens.tokensInput,
                    outputTokens: tokens.tokensOutput,
                    cacheReadTokens: tokens.tokensCacheRead,
                    reasoningTokens: tokens.tokensReasoning,
                    cacheWriteTokens: tokens.tokensCacheWrite
                ))
            }
        }
        return result
    }

    // MARK: - 事件时间维度查询（成本/变更量/会话增量/Agent/项目）

    func coveredDateKeys() -> Set<String> { coveredDates }

    func consumptionCost(year: String?, month: String?, day: String?) -> Double {
        dailyCostConsumption.filter { key, _ in
            Self.matchesDateFilter(key, year: year, month: month, day: day)
        }.values.reduce(0, +)
    }

    func consumptionCost(from startDate: Date, to endDate: Date) -> Double {
        let keys = dateKeysInRange(from: startDate, to: endDate)
        return dailyCostConsumption.filter { keys.contains($0.key) }.values.reduce(0, +)
    }

    func consumptionCost(days: Int) -> Double {
        let cal = Calendar.current
        let today = cal.startOfDay(for: Date())
        guard let startDate = cal.date(byAdding: .day, value: -(days - 1), to: today) else { return 0 }
        return consumptionCost(from: startDate, to: today)
    }

    func summary(year: String?, month: String?, day: String?) -> SummaryData {
        dailySummary.filter { key, _ in
            Self.matchesDateFilter(key, year: year, month: month, day: day)
        }.values.reduce(.zero) { $0 + $1 }
    }

    func summary(from startDate: Date, to endDate: Date) -> SummaryData {
        let keys = dateKeysInRange(from: startDate, to: endDate)
        return dailySummary.filter { keys.contains($0.key) }.values.reduce(.zero) { $0 + $1 }
    }

    func summary(days: Int) -> SummaryData {
        let cal = Calendar.current
        let today = cal.startOfDay(for: Date())
        guard let startDate = cal.date(byAdding: .day, value: -(days - 1), to: today) else { return .zero }
        return summary(from: startDate, to: today)
    }

    func dailyConsumptionSeries(from startDate: Date, to endDate: Date) -> [String: TokenData] {
        let keys = dateKeysInRange(from: startDate, to: endDate)
        return dailyConsumption.filter { keys.contains($0.key) }
    }

    func dailyCostSeries(from startDate: Date, to endDate: Date) -> [String: Double] {
        let keys = dateKeysInRange(from: startDate, to: endDate)
        return dailyCostConsumption.filter { keys.contains($0.key) }
    }

    func sessionDelta(in dateKeys: Set<String>) -> [String: SessionDelta] {
        var result: [String: SessionDelta] = [:]
        for (sessionID, deltas) in sessionDailyDelta {
            for (dateKey, delta) in deltas where dateKeys.contains(dateKey) {
                result[sessionID] = (result[sessionID] ?? .zero) + delta
            }
        }
        return result
    }

    func activeSessionIDs(in dateKeys: Set<String>) -> Set<String> {
        var result: Set<String> = []
        for (sessionID, days) in sessionActiveDays where !days.isDisjoint(with: dateKeys) {
            result.insert(sessionID)
        }
        return result
    }

    func activeProjectIDs(in dateKeys: Set<String>) -> Set<String> {
        var result: Set<String> = []
        for (dateKey, projects) in dailyActiveProjects where dateKeys.contains(dateKey) {
            result.formUnion(projects)
        }
        return result
    }

    func activeSessionCount(year: String?, month: String?, day: String?) -> Int {
        var count = 0
        for (dateKey, sessions) in dailyActiveSessions where Self.matchesDateFilter(dateKey, year: year, month: month, day: day) {
            count += sessions.count
        }
        return count
    }

    func activeProjectCount(year: String?, month: String?, day: String?) -> Int {
        var result: Set<String> = []
        for (dateKey, projects) in dailyActiveProjects where Self.matchesDateFilter(dateKey, year: year, month: month, day: day) {
            result.formUnion(projects)
        }
        return result.count
    }

    func agentConsumption(year: String?, month: String?, day: String?) -> [String: TokenData] {
        var result: [String: TokenData] = [:]
        for (dateKey, agents) in agentConsumption where Self.matchesDateFilter(dateKey, year: year, month: month, day: day) {
            for (agent, tokens) in agents {
                result[agent] = (result[agent] ?? .zero) + tokens
            }
        }
        return result
    }

    func projectConsumption(year: String?, month: String?, day: String?) -> [String: TokenData] {
        var result: [String: TokenData] = [:]
        for (dateKey, projects) in projectConsumption where Self.matchesDateFilter(dateKey, year: year, month: month, day: day) {
            for (projectID, tokens) in projects {
                result[projectID] = (result[projectID] ?? .zero) + tokens
            }
        }
        return result
    }

    func agentCostConsumption(year: String?, month: String?, day: String?) -> [String: Double] {
        var result: [String: Double] = [:]
        for (dateKey, agents) in agentCostConsumption where Self.matchesDateFilter(dateKey, year: year, month: month, day: day) {
            for (agent, cost) in agents {
                result[agent] = (result[agent] ?? 0) + cost
            }
        }
        return result
    }

    func projectCostConsumption(year: String?, month: String?, day: String?) -> [String: Double] {
        var result: [String: Double] = [:]
        for (dateKey, projects) in projectCostConsumption where Self.matchesDateFilter(dateKey, year: year, month: month, day: day) {
            for (projectID, cost) in projects {
                result[projectID] = (result[projectID] ?? 0) + cost
            }
        }
        return result
    }

    private static func matchesDateFilter(_ dateKey: String, year: String?, month: String?, day: String?) -> Bool {
        let parts = dateKey.split(separator: "-")
        guard parts.count == 3 else { return false }
        if let y = year, String(parts[0]) != y { return false }
        if let m = month, String(parts[1]) != m { return false }
        if let d = day, String(parts[2]) != d { return false }
        return true
    }

    private func extractModelKey(from info: [String: Any]) -> String? {
        guard let modelDict = info["model"] as? [String: Any],
              let modelId = modelDict["id"] as? String else { return nil }
        let providerID = modelDict["providerID"] as? String ?? "opencode"
        let variant = modelDict["variant"] as? String ?? "default"
        let normalized = variant == "max" ? "default" : variant
        return "\(providerID)/\(modelId)/\(normalized)"
    }
}
