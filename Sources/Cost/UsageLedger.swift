import CryptoKit
import Foundation
import SQLite3

final class UsageLedger {
    enum Source: String, CaseIterable {
        case claude, codex, openCode, grok, antigravity
    }

    enum Projection { case full, dashboard, card }

    struct Snapshot {
        let events: [TokenEvent]
        let saveError: String?
        var historicalDays: [HistoricalUsageDay] = []
        var input: CostInput?
    }

    struct HistoricalBatch {
        let days: [HistoricalUsageDay]
        let capturedAt: Date
    }

    struct RecoveryCommit {
        let before: Snapshot
        let after: Snapshot
    }

    static let shared = UsageLedger()
    static let saveErrorMessage = "Usage history could not be saved. Check available disk space and try refreshing."
    static var defaultURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/dev.codexisland.CodexIsland", isDirectory: true)
            .appendingPathComponent("usage-history.sqlite3")
    }

    let url: URL
    private let lock = NSLock()
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private static let historySelection = """
        SELECT record_id, provider, timestamp, model, input_tokens, output_tokens,
               cache_creation_tokens, cache_read_tokens
        FROM usage_events WHERE source=?
        """
    static let historyQuery = historySelection + " ORDER BY timestamp, record_id"

    init(url: URL = UsageLedger.defaultURL) {
        self.url = url
    }

    func retain(_ events: [TokenEvent], source: Source, now: Date = Date(), observedAt: Date? = nil,
                insertOnly: Bool = false, projection: Projection = .full) -> Snapshot {
        retain(events, source: source, now: now, observedAt: observedAt,
               insertOnly: insertOnly, sourceFiles: nil, changedFileIdentities: nil,
               sourceScanComplete: false, projection: projection)
    }

    func retain(_ scan: UsageSourceScan, source: Source, now: Date = Date(), observedAt: Date? = nil,
                insertOnly: Bool = false, projection: Projection = .full) -> Snapshot {
        retain(scan.events, source: source, now: now, observedAt: observedAt,
               insertOnly: insertOnly, sourceFiles: scan.files,
               changedFileIdentities: scan.changedFileIdentities, sourceScanComplete: scan.isComplete, projection: projection)
    }

    private func retain(_ events: [TokenEvent], source: Source, now: Date, observedAt: Date?,
                        insertOnly: Bool, sourceFiles: [UsageSourceFile]?,
                        changedFileIdentities: Set<String>?,
                        sourceScanComplete: Bool, projection: Projection) -> Snapshot {
        lock.lock()
        defer { lock.unlock() }
        let incoming = Self.records(events, now: now)
        let observedAt = observedAt ?? now
        var database: OpaquePointer?
        defer { if let database { sqlite3_close(database) } }

        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            guard sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK,
                  let database else { throw StorageError.database }
            try Self.secureArchivePermissions(at: url)
            sqlite3_busy_timeout(database, 5000)
            try Self.prepareDatabase(database)
            if let sourceFiles, incoming.isEmpty, !insertOnly,
               (try? Self.sourceFilesChanged(sourceFiles, source: source,
                                             removeMissing: sourceScanComplete,
                                             database: database)) == false {
                return try projectedSnapshot(source, now, projection, database)
            }
            try Self.execute(database, "BEGIN IMMEDIATE")
            do {
                let isCurrent = try Self.isCurrent(observedAt, source: source, database: database)
                let sourceRecords: [String: TokenEvent]
                if isCurrent && !insertOnly, source == .claude, let changedFileIdentities {
                    sourceRecords = try Self.reconcileSourceRecords(events, changedFileIdentities: changedFileIdentities,
                                                                    source: source, now: now, database: database)
                } else {
                    sourceRecords = incoming
                }
                let batch = Self.canonicalized(sourceRecords,
                                               aliases: try Self.readAliases(source: source, database: database))
                try Self.upsert(batch.records, source: source, now: now, updateExisting: isCurrent && !insertOnly, database: database)
                try Self.saveAliases(batch.aliases, source: source, database: database)
                if isCurrent && !insertOnly {
                    try Self.recordScan(observedAt, source: source, database: database)
                    if let sourceFiles {
                        try? Self.saveSourceFiles(sourceFiles, source: source, removeMissing: sourceScanComplete,
                                                  database: database)
                    }
                }
                try Self.execute(database, "COMMIT")
            } catch {
                try? Self.execute(database, "ROLLBACK")
                throw error
            }
            return try projectedSnapshot(source, now, projection, database)
        } catch {
            // A failed write must not hide either the previously saved history or this scan.
            let saved = database.flatMap { try? Self.read(source: source, database: $0) } ?? []
            var combined = Self.records(saved, now: now)
            let aliases = database.flatMap { try? Self.readAliases(source: source, database: $0) } ?? [:]
            let isCurrent = database.flatMap { try? Self.isCurrent(observedAt, source: source, database: $0) } ?? true
            combined.merge(Self.canonicalized(incoming, aliases: aliases).records) { saved, latest in isCurrent && !insertOnly ? latest : saved }
            let historical = database.flatMap { try? Self.readHistoricalDays(source: source, database: $0) } ?? []
            return Snapshot(events: Array(combined.values), saveError: Self.saveErrorMessage, historicalDays: historical)
        }
    }

    func scanContext(source: Source) -> UsageScanContext {
        lock.lock()
        defer { lock.unlock() }
        guard FileManager.default.fileExists(atPath: url.path) else {
            return UsageScanContext(files: [:], needsBootstrap: true)
        }
        var pointer: OpaquePointer?
        defer { if let pointer { sqlite3_close(pointer) } }
        // A cleanly copied or shut-down WAL database may have no -wal/-shm sidecars yet. SQLite cannot
        // initialize those from a read-only connection, so open the already-existing archive writable
        // (but never create it) before the capture transaction that immediately follows this read.
        guard sqlite3_open_v2(url.path, &pointer, SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK,
              let database = pointer else { return UsageScanContext(files: [:], needsBootstrap: true) }
        sqlite3_busy_timeout(database, 5000)
        let hasEvents = (try? Self.hasEvents(source: source, database: database)) ?? false
        let hasSourceFiles = (try? Self.tableExists("source_files", database: database)) ?? false
        let files = hasSourceFiles ? ((try? Self.readSourceFiles(source: source, database: database)) ?? [:]) : [:]
        return UsageScanContext(files: files, needsBootstrap: !hasEvents && files.isEmpty)
    }

    @discardableResult
    func copyDatabase(to destination: URL) throws -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard FileManager.default.fileExists(atPath: url.path) else { return false }
        guard !FileManager.default.fileExists(atPath: destination.path) else { throw StorageError.database }
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        var sourcePointer: OpaquePointer?, targetPointer: OpaquePointer?
        var isPortable = false
        defer {
            if let sourcePointer { sqlite3_close(sourcePointer) }
            if let targetPointer { sqlite3_close(targetPointer) }
            if isPortable {
                for suffix in ["-shm", "-wal"] {
                    try? FileManager.default.removeItem(atPath: destination.path + suffix)
                }
            }
        }
        guard sqlite3_open_v2(url.path, &sourcePointer, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK,
              let source = sourcePointer,
              sqlite3_open_v2(destination.path, &targetPointer, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK,
              let target = targetPointer else { throw StorageError.database }
        try Self.secureArchivePermissions(at: destination)
        sqlite3_busy_timeout(source, 5000)
        sqlite3_busy_timeout(target, 5000)
        guard let backup = sqlite3_backup_init(target, "main", source, "main") else { throw StorageError.database }
        let copied = sqlite3_backup_step(backup, -1)
        let finished = sqlite3_backup_finish(backup)
        guard copied == SQLITE_DONE, finished == SQLITE_OK else { throw StorageError.database }
        // A portable backup must not need WAL sidecars during its first read-only open.
        let mode = try Self.statement(target, "PRAGMA journal_mode=DELETE")
        let modeStatus = sqlite3_step(mode)
        let modeName = sqlite3_column_text(mode, 0).map { String(cString: $0) }
        sqlite3_finalize(mode)
        guard modeStatus == SQLITE_ROW, modeName == "delete" else { throw StorageError.database }
        isPortable = true
        return true
    }

    func importHistoricalDays(_ days: [HistoricalUsageDay], capturedAt: Date, preserveLargerTotals: Bool = false) throws {
        try Self.validateHistoricalDays(days, capturedAt: capturedAt)
        try writeTransaction { database in
            try Self.upsertHistoricalDays(days, capturedAt: capturedAt, preserveLargerTotals: preserveLargerTotals, database: database)
            try Self.validateHistoricalIntervals(providers: Set(days.map(\.provider)), database: database)
        }
    }

    func recoverClaude(_ events: [TokenEvent], historicalBatches: [HistoricalBatch], now: Date) throws -> RecoveryCommit {
        guard events.allSatisfy({ $0.provider == .claude }),
              historicalBatches.flatMap(\.days).allSatisfy({ $0.provider == .claude }) else { throw StorageError.record }
        try Self.validateHistoricalDays(historicalBatches.flatMap(\.days), capturedAt: now)
        for batch in historicalBatches { try Self.validateHistoricalDays(batch.days, capturedAt: batch.capturedAt) }
        let incoming = Self.records(events, now: now)
        return try writeTransaction { database in
            let before = try Self.readClaudeHistory(database: database)
            let batch = Self.canonicalized(incoming, aliases: try Self.readAliases(source: .claude, database: database))
            try Self.upsert(batch.records, source: .claude, now: now, updateExisting: false, database: database)
            try Self.saveAliases(batch.aliases, source: .claude, database: database)
            for historical in historicalBatches.sorted(by: { $0.capturedAt < $1.capturedAt }) {
                try Self.upsertHistoricalDays(historical.days, capturedAt: historical.capturedAt,
                                             preserveLargerTotals: true, database: database)
            }
            try Self.validateHistoricalIntervals(providers: [.claude], database: database)
            let after = try Self.readClaudeHistory(database: database)
            return RecoveryCommit(before: before, after: after)
        }
    }

    private static func readClaudeHistory(database: OpaquePointer) throws -> Snapshot {
        let events = try read(source: .claude, database: database)
            + read(source: .openCode, database: database).filter { $0.provider == .claude }
        let days = try readHistoricalDays(source: .claude, database: database)
        var total = 0
        for count in events.flatMap({ [$0.inputTokens, $0.outputTokens, $0.cacheCreationTokens, $0.cacheReadTokens] })
            + days.map(\.tokensIncludingCache) {
            let result = total.addingReportingOverflow(count)
            guard count >= 0, !result.overflow, result.partialValue <= Int.max / 4 else { throw StorageError.record }
            total = result.partialValue
        }
        return Snapshot(events: events, saveError: nil, historicalDays: days)
    }

    func savedSnapshot(source: Source) throws -> Snapshot {
        lock.lock()
        defer { lock.unlock() }
        guard FileManager.default.fileExists(atPath: url.path) else { return Snapshot(events: [], saveError: nil) }
        var pointer: OpaquePointer?
        defer { if let pointer { sqlite3_close(pointer) } }
        guard sqlite3_open_v2(url.path, &pointer, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK,
              let database = pointer else { throw StorageError.database }
        sqlite3_busy_timeout(database, 5000)
        let version = try Self.statement(database, "PRAGMA user_version")
        defer { sqlite3_finalize(version) }
        let status = sqlite3_step(version)
        guard status == SQLITE_ROW else { throw StorageError.database }
        guard sqlite3_column_int(version, 0) == 1 else { throw StorageError.schema }
        return Snapshot(events: try Self.read(source: source, database: database), saveError: nil,
                        historicalDays: try Self.readHistoricalDays(source: source, database: database))
    }

    private static func validateHistoricalDays(_ days: [HistoricalUsageDay], capturedAt: Date) throws {
        let keys = days.map { "\($0.provider.rawValue):\($0.intervalStart.timeIntervalSince1970.bitPattern)" }
        guard days.allSatisfy(\.isValid), Set(keys).count == keys.count,
              capturedAt.timeIntervalSince1970.isFinite, capturedAt.timeIntervalSince1970 > 0 else { throw StorageError.record }
    }

    private func writeTransaction<Result>(_ operation: (OpaquePointer) throws -> Result) throws -> Result {
        lock.lock()
        defer { lock.unlock() }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        var pointer: OpaquePointer?
        guard sqlite3_open_v2(url.path, &pointer, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK,
              let database = pointer else {
            if let pointer { sqlite3_close(pointer) }
            throw StorageError.database
        }
        defer { sqlite3_close(database) }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        sqlite3_busy_timeout(database, 5000)
        try Self.prepareDatabase(database)
        try Self.execute(database, "BEGIN IMMEDIATE")
        do {
            let result = try operation(database)
            try Self.execute(database, "COMMIT")
            return result
        } catch {
            try? Self.execute(database, "ROLLBACK")
            throw error
        }
    }

    private static func upsertHistoricalDays(_ days: [HistoricalUsageDay], capturedAt: Date,
                                             preserveLargerTotals: Bool, database: OpaquePointer) throws {
        let recoveryCondition = preserveLargerTotals
            ? " AND excluded.tokens >= tokens AND excluded.billable_tokens >= billable_tokens" : ""
        let statement = try statement(database, """
            INSERT INTO historical_daily_usage VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(provider, interval_start) DO UPDATE SET
                interval_end=excluded.interval_end, source_date=excluded.source_date,
                utc_offset=excluded.utc_offset, tokens=excluded.tokens, billable_tokens=excluded.billable_tokens,
                evidence_id=excluded.evidence_id, captured_at=excluded.captured_at
            WHERE excluded.captured_at >= captured_at\(recoveryCondition)
            """)
        defer { sqlite3_finalize(statement) }
        for day in days {
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
            try bind(day.provider.rawValue, at: 1, to: statement)
            guard sqlite3_bind_double(statement, 2, day.intervalStart.timeIntervalSince1970) == SQLITE_OK,
                  sqlite3_bind_double(statement, 3, day.intervalEnd.timeIntervalSince1970) == SQLITE_OK else { throw StorageError.database }
            try bind(day.sourceLocalDate, at: 4, to: statement)
            guard sqlite3_bind_int(statement, 5, Int32(day.sourceUTCOffsetSeconds)) == SQLITE_OK,
                  sqlite3_bind_int64(statement, 6, Int64(day.tokensIncludingCache)) == SQLITE_OK,
                  sqlite3_bind_int64(statement, 7, Int64(day.inputPlusOutputTokens)) == SQLITE_OK else { throw StorageError.database }
            try bind(digest(day.sourceIdentity, provider: day.provider), at: 8, to: statement)
            guard sqlite3_bind_double(statement, 9, capturedAt.timeIntervalSince1970) == SQLITE_OK,
                  sqlite3_step(statement) == SQLITE_DONE else { throw StorageError.database }
        }
    }

    private static func validateHistoricalIntervals(providers: Set<TokenEvent.Provider>, database: OpaquePointer) throws {
        for provider in providers {
            guard let source = Source(rawValue: provider.rawValue) else { throw StorageError.record }
            let saved = try readHistoricalDays(source: source, database: database)
            for pair in zip(saved, saved.dropFirst()) where pair.0.intervalEnd > pair.1.intervalStart { throw StorageError.record }
        }
    }

    private static func records(_ events: [TokenEvent], now: Date) -> [String: TokenEvent] {
        var result: [String: TokenEvent] = [:]
        var occurrences: [String: Int] = [:]
        for event in events {
            let counts = [event.inputTokens, event.outputTokens, event.cacheCreationTokens, event.cacheReadTokens]
            guard event.timestamp.timeIntervalSince1970.isFinite,
                  event.timestamp.timeIntervalSince1970 > 0, event.timestamp <= now,
                  counts.allSatisfy({ $0 >= 0 && $0 <= Int.max / 4 }), counts.contains(where: { $0 > 0 }) else { continue }
            let key: String
            if let id = event.recordID, id.hasPrefix("ledger:") {
                key = String(id.dropFirst(7))
            } else {
                let identity: String
                if let id = event.recordID, !id.isEmpty {
                    identity = id
                } else {
                    let base = "\(event.provider.rawValue):\(event.timestamp.timeIntervalSince1970.bitPattern):\(event.model)"
                    let occurrence = occurrences[base, default: 0]
                    occurrences[base] = occurrence + 1
                    identity = "fallback:\(base):\(occurrence)"
                }
                key = digest(identity, provider: event.provider)
            }
            result[key] = event
        }
        return result
    }

    private static func digest(_ identity: String, provider: TokenEvent.Provider) -> String {
        let input = [provider.rawValue, identity].map { "\($0.utf8.count):\($0)" }.joined()
        return SHA256.hash(data: Data(input.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func canonicalized(_ records: [String: TokenEvent], aliases: [String: String])
        -> (records: [String: TokenEvent], aliases: [String: String]) {
        var known = aliases
        var added: [String: String] = [:]
        var result: [String: TokenEvent] = [:]
        for (key, event) in records {
            let keys = [key] + event.recordAliases.map { digest($0, provider: event.provider) }
            let canonical = keys.compactMap { known[$0] }.first ?? key
            result[canonical] = event
            for alias in keys where alias != canonical && known[alias] == nil {
                known[alias] = canonical
                added[alias] = canonical
            }
        }
        return (result, added)
    }

    private enum StorageError: Error { case database, schema, record }

    private static func execute(_ database: OpaquePointer, _ sql: String) throws {
        guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else { throw StorageError.database }
    }

    private static func secureArchivePermissions(at url: URL) throws {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        guard attributes?[.posixPermissions] as? Int != 0o600 else { return }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private static func statement(_ database: OpaquePointer, _ sql: String) throws -> OpaquePointer {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw StorageError.database
        }
        return statement
    }

    private static func prepareDatabase(_ database: OpaquePointer) throws {
        let versionStatement = try statement(database, "PRAGMA user_version")
        let status = sqlite3_step(versionStatement)
        let version = sqlite3_column_int(versionStatement, 0)
        sqlite3_finalize(versionStatement)
        guard status == SQLITE_ROW else { throw StorageError.database }
        guard version == 0 || version == 1 else { throw StorageError.schema }
        try execute(database, "PRAGMA journal_mode=WAL")
        try execute(database, "PRAGMA synchronous=FULL")
        if version == 0 {
            try execute(database, """
                CREATE TABLE IF NOT EXISTS usage_events (
                    source TEXT NOT NULL,
                    record_id TEXT NOT NULL,
                    provider TEXT NOT NULL,
                    timestamp REAL NOT NULL,
                    model TEXT NOT NULL,
                    input_tokens INTEGER NOT NULL CHECK (input_tokens >= 0),
                    output_tokens INTEGER NOT NULL CHECK (output_tokens >= 0),
                    cache_creation_tokens INTEGER NOT NULL CHECK (cache_creation_tokens >= 0),
                    cache_read_tokens INTEGER NOT NULL CHECK (cache_read_tokens >= 0),
                    captured_at REAL NOT NULL,
                    PRIMARY KEY (source, record_id)
                ) WITHOUT ROWID;
                CREATE TABLE IF NOT EXISTS event_aliases (
                    source TEXT NOT NULL,
                    alias_id TEXT NOT NULL,
                    record_id TEXT NOT NULL,
                    PRIMARY KEY (source, alias_id)
                ) WITHOUT ROWID;
                CREATE TABLE IF NOT EXISTS source_scans (
                    source TEXT PRIMARY KEY,
                    observed_at REAL NOT NULL
                ) WITHOUT ROWID;
                CREATE TABLE IF NOT EXISTS historical_daily_usage (
                    provider TEXT NOT NULL,
                    interval_start REAL NOT NULL,
                    interval_end REAL NOT NULL,
                    source_date TEXT NOT NULL,
                    utc_offset INTEGER NOT NULL,
                    tokens INTEGER NOT NULL CHECK (tokens > 0),
                    billable_tokens INTEGER NOT NULL CHECK (billable_tokens >= 0 AND billable_tokens <= tokens),
                    evidence_id TEXT NOT NULL,
                    captured_at REAL NOT NULL,
                    PRIMARY KEY (provider, interval_start)
                ) WITHOUT ROWID;
                PRAGMA user_version=1;
                """)
        }
        // Retained usage takes precedence over this optional optimization; later writable opens retry it.
        try? execute(database, """
            CREATE INDEX IF NOT EXISTS usage_events_source_timestamp_record_id
            ON usage_events (source, timestamp, record_id)
            """)
        try? execute(database, """
            CREATE TABLE IF NOT EXISTS source_files (
                source TEXT NOT NULL,
                file_id TEXT NOT NULL,
                modified_at REAL NOT NULL,
                file_size INTEGER NOT NULL CHECK (file_size >= 0),
                parser_version INTEGER NOT NULL CHECK (parser_version > 0),
                PRIMARY KEY (source, file_id)
            ) WITHOUT ROWID
            """)
        try? execute(database, """
            CREATE TABLE IF NOT EXISTS source_file_events (
                source TEXT NOT NULL,
                file_id TEXT NOT NULL,
                record_id TEXT NOT NULL,
                provider TEXT NOT NULL,
                timestamp REAL NOT NULL,
                model TEXT NOT NULL,
                input_tokens INTEGER NOT NULL CHECK (input_tokens >= 0),
                output_tokens INTEGER NOT NULL CHECK (output_tokens >= 0),
                cache_creation_tokens INTEGER NOT NULL CHECK (cache_creation_tokens >= 0),
                cache_read_tokens INTEGER NOT NULL CHECK (cache_read_tokens >= 0),
                PRIMARY KEY (source, file_id, record_id)
            ) WITHOUT ROWID
            """)
        try? execute(database, """
            CREATE INDEX IF NOT EXISTS source_file_events_source_record_id_file_id
            ON source_file_events (source, record_id, file_id)
            """)
    }

    private static func readHistoricalDays(source: Source, database: OpaquePointer) throws -> [HistoricalUsageDay] {
        guard let provider = TokenEvent.Provider(rawValue: source.rawValue) else { return [] }
        let statement = try statement(database, """
            SELECT interval_start, interval_end, source_date, utc_offset, tokens, billable_tokens, evidence_id
            FROM historical_daily_usage WHERE provider=? ORDER BY interval_start
            """)
        defer { sqlite3_finalize(statement) }
        try bind(provider.rawValue, at: 1, to: statement)
        var days: [HistoricalUsageDay] = []
        while true {
            let status = sqlite3_step(statement)
            if status == SQLITE_DONE { return days }
            guard status == SQLITE_ROW, let date = sqlite3_column_text(statement, 2),
                  let identity = sqlite3_column_text(statement, 6) else { throw StorageError.database }
            let day = HistoricalUsageDay(provider: provider, sourceIdentity: String(cString: identity),
                                         intervalStart: Date(timeIntervalSince1970: sqlite3_column_double(statement, 0)),
                                         intervalEnd: Date(timeIntervalSince1970: sqlite3_column_double(statement, 1)),
                                         sourceLocalDate: String(cString: date), sourceUTCOffsetSeconds: Int(sqlite3_column_int(statement, 3)),
                                         tokensIncludingCache: Int(sqlite3_column_int64(statement, 4)),
                                         inputPlusOutputTokens: Int(sqlite3_column_int64(statement, 5)))
            guard day.isValid else { throw StorageError.record }
            days.append(day)
        }
    }

    private static func isCurrent(_ date: Date, source: Source, database: OpaquePointer) throws -> Bool {
        let statement = try statement(database, "SELECT observed_at FROM source_scans WHERE source=?")
        defer { sqlite3_finalize(statement) }
        try bind(source.rawValue, at: 1, to: statement)
        let status = sqlite3_step(statement)
        if status == SQLITE_DONE { return true }
        guard status == SQLITE_ROW else { throw StorageError.database }
        return date.timeIntervalSince1970 >= sqlite3_column_double(statement, 0)
    }

    private static func recordScan(_ date: Date, source: Source, database: OpaquePointer) throws {
        let statement = try statement(database, """
            INSERT INTO source_scans VALUES (?, ?)
            ON CONFLICT(source) DO UPDATE SET observed_at=excluded.observed_at
            """)
        defer { sqlite3_finalize(statement) }
        try bind(source.rawValue, at: 1, to: statement)
        guard sqlite3_bind_double(statement, 2, date.timeIntervalSince1970) == SQLITE_OK,
              sqlite3_step(statement) == SQLITE_DONE else { throw StorageError.database }
    }

    private static func readAliases(source: Source, database: OpaquePointer) throws -> [String: String] {
        // T3 profiles can refer to pre-upgrade Antigravity CLI identities.
        // Claude and Codex never emit aliases, so skip their large legacy tables.
        guard source == .openCode || source == .antigravity else { return [:] }
        let statement = try statement(database, """
            SELECT alias_id, record_id FROM event_aliases WHERE source=?1
            UNION ALL SELECT record_id, record_id FROM usage_events WHERE source=?1
            """)
        defer { sqlite3_finalize(statement) }
        try bind(source.rawValue, at: 1, to: statement)
        var aliases: [String: String] = [:]
        while true {
            let status = sqlite3_step(statement)
            if status == SQLITE_DONE { return aliases }
            guard status == SQLITE_ROW, let alias = sqlite3_column_text(statement, 0),
                  let key = sqlite3_column_text(statement, 1) else { throw StorageError.database }
            aliases[String(cString: alias)] = String(cString: key)
        }
    }

    private static func saveAliases(_ aliases: [String: String], source: Source, database: OpaquePointer) throws {
        let statement = try statement(database, "INSERT OR IGNORE INTO event_aliases VALUES (?, ?, ?)")
        defer { sqlite3_finalize(statement) }
        for (alias, key) in aliases {
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
            try bind(source.rawValue, at: 1, to: statement)
            try bind(alias, at: 2, to: statement)
            try bind(key, at: 3, to: statement)
            guard sqlite3_step(statement) == SQLITE_DONE else { throw StorageError.database }
        }
    }

    private static func hasEvents(source: Source, database: OpaquePointer) throws -> Bool {
        let statement = try statement(database,
                                      "SELECT EXISTS(SELECT 1 FROM usage_events WHERE source=? LIMIT 1)")
        defer { sqlite3_finalize(statement) }
        try bind(source.rawValue, at: 1, to: statement)
        guard sqlite3_step(statement) == SQLITE_ROW else { throw StorageError.database }
        return sqlite3_column_int(statement, 0) != 0
    }

    private static func tableExists(_ name: String, database: OpaquePointer) throws -> Bool {
        let statement = try statement(database, "SELECT 1 FROM sqlite_master WHERE type='table' AND name=? LIMIT 1")
        defer { sqlite3_finalize(statement) }
        try bind(name, at: 1, to: statement)
        let status = sqlite3_step(statement)
        guard status == SQLITE_ROW || status == SQLITE_DONE else { throw StorageError.database }
        return status == SQLITE_ROW
    }

    private static func readSourceFiles(source: Source, database: OpaquePointer) throws -> [String: UsageSourceFile] {
        let statement = try statement(database, """
            SELECT file_id, modified_at, file_size, parser_version
            FROM source_files WHERE source=?
            """)
        defer { sqlite3_finalize(statement) }
        try bind(source.rawValue, at: 1, to: statement)
        var files: [String: UsageSourceFile] = [:]
        while true {
            let status = sqlite3_step(statement)
            if status == SQLITE_DONE { return files }
            guard status == SQLITE_ROW, let id = sqlite3_column_text(statement, 0) else {
                throw StorageError.database
            }
            let identity = String(cString: id)
            files[identity] = UsageSourceFile(
                identity: identity,
                modifiedAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 1)),
                size: sqlite3_column_int64(statement, 2),
                parserVersion: Int(sqlite3_column_int64(statement, 3))
            )
        }
    }

    private static func saveSourceFiles(_ files: [UsageSourceFile], source: Source, removeMissing: Bool,
                                        database: OpaquePointer) throws {
        let upsertStatement = try statement(database, """
            INSERT INTO source_files VALUES (?, ?, ?, ?, ?)
            ON CONFLICT(source, file_id) DO UPDATE SET
                modified_at=excluded.modified_at, file_size=excluded.file_size,
                parser_version=excluded.parser_version
            WHERE modified_at<>excluded.modified_at OR file_size<>excluded.file_size
                OR parser_version<>excluded.parser_version
            """)
        defer { sqlite3_finalize(upsertStatement) }
        for file in files {
            sqlite3_reset(upsertStatement)
            sqlite3_clear_bindings(upsertStatement)
            try bind(source.rawValue, at: 1, to: upsertStatement)
            try bind(file.identity, at: 2, to: upsertStatement)
            guard file.size >= 0, file.parserVersion > 0,
                  sqlite3_bind_double(upsertStatement, 3, file.modifiedAt.timeIntervalSince1970) == SQLITE_OK,
                  sqlite3_bind_int64(upsertStatement, 4, file.size) == SQLITE_OK,
                  sqlite3_bind_int64(upsertStatement, 5, Int64(file.parserVersion)) == SQLITE_OK,
                  sqlite3_step(upsertStatement) == SQLITE_DONE else { throw StorageError.database }
        }
        guard removeMissing else { return }
        let keep = Set(files.map(\.identity))
        let existing = try readSourceFiles(source: source, database: database)
        let deletion = try statement(database, "DELETE FROM source_files WHERE source=? AND file_id=?")
        defer { sqlite3_finalize(deletion) }
        for identity in existing.keys where !keep.contains(identity) {
            sqlite3_reset(deletion)
            sqlite3_clear_bindings(deletion)
            try bind(source.rawValue, at: 1, to: deletion)
            try bind(identity, at: 2, to: deletion)
            guard sqlite3_step(deletion) == SQLITE_DONE else { throw StorageError.database }
        }
    }

    private static func sourceFilesChanged(_ files: [UsageSourceFile], source: Source, removeMissing: Bool,
                                           database: OpaquePointer) throws -> Bool {
        guard try tableExists("source_files", database: database) else { return true }
        let existing = try readSourceFiles(source: source, database: database)
        for file in files where existing[file.identity]?.matches(file) != true { return true }
        return removeMissing && Set(existing.keys) != Set(files.map(\.identity))
    }

    private static func reconcileSourceRecords(_ events: [TokenEvent], changedFileIdentities: Set<String>,
                                               source: Source, now: Date,
                                               database: OpaquePointer) throws -> [String: TokenEvent] {
        guard try tableExists("source_file_events", database: database) else { throw StorageError.schema }
        var affected = Set<String>()

        let oldRecords = try statement(database, """
            SELECT record_id FROM source_file_events WHERE source=? AND file_id=?
            """)
        defer { sqlite3_finalize(oldRecords) }
        let deleteFile = try statement(database, "DELETE FROM source_file_events WHERE source=? AND file_id=?")
        defer { sqlite3_finalize(deleteFile) }
        for fileID in changedFileIdentities {
            sqlite3_reset(oldRecords)
            sqlite3_clear_bindings(oldRecords)
            try bind(source.rawValue, at: 1, to: oldRecords)
            try bind(fileID, at: 2, to: oldRecords)
            while true {
                let status = sqlite3_step(oldRecords)
                if status == SQLITE_DONE { break }
                guard status == SQLITE_ROW, let value = sqlite3_column_text(oldRecords, 0) else {
                    throw StorageError.database
                }
                affected.insert(String(cString: value))
            }

            sqlite3_reset(deleteFile)
            sqlite3_clear_bindings(deleteFile)
            try bind(source.rawValue, at: 1, to: deleteFile)
            try bind(fileID, at: 2, to: deleteFile)
            guard sqlite3_step(deleteFile) == SQLITE_DONE else { throw StorageError.database }
        }

        let insert = try statement(database, """
            INSERT OR REPLACE INTO source_file_events VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """)
        defer { sqlite3_finalize(insert) }
        var direct: [TokenEvent] = []
        for event in events {
            guard let fileID = event.sourceFileIdentity, changedFileIdentities.contains(fileID),
                  let (recordID, validEvent) = records([event], now: now).first else {
                direct.append(event)
                continue
            }
            affected.insert(recordID)
            sqlite3_reset(insert)
            sqlite3_clear_bindings(insert)
            try bind(source.rawValue, at: 1, to: insert)
            try bind(fileID, at: 2, to: insert)
            try bind(recordID, at: 3, to: insert)
            try bind(validEvent.provider.rawValue, at: 4, to: insert)
            guard sqlite3_bind_double(insert, 5, validEvent.timestamp.timeIntervalSince1970) == SQLITE_OK else {
                throw StorageError.database
            }
            try bind(validEvent.model, at: 6, to: insert)
            for (offset, count) in [validEvent.inputTokens, validEvent.outputTokens,
                                    validEvent.cacheCreationTokens, validEvent.cacheReadTokens].enumerated() {
                guard sqlite3_bind_int64(insert, Int32(offset + 7), Int64(count)) == SQLITE_OK else {
                    throw StorageError.database
                }
            }
            guard sqlite3_step(insert) == SQLITE_DONE else { throw StorageError.database }
        }

        var reconciled = records(direct, now: now)
        for recordID in affected {
            if let event = try dominantSourceEvent(recordID: recordID, source: source, database: database) {
                reconciled[recordID] = event
            }
        }
        return reconciled
    }

    private static func dominantSourceEvent(recordID: String, source: Source,
                                            database: OpaquePointer) throws -> TokenEvent? {
        let query = try statement(database, """
            SELECT provider, timestamp, model, input_tokens, output_tokens,
                   cache_creation_tokens, cache_read_tokens
            FROM source_file_events WHERE source=? AND record_id=? ORDER BY file_id
            """)
        defer { sqlite3_finalize(query) }
        try bind(source.rawValue, at: 1, to: query)
        try bind(recordID, at: 2, to: query)
        var selected: TokenEvent?
        while true {
            let status = sqlite3_step(query)
            if status == SQLITE_DONE { return selected }
            guard status == SQLITE_ROW,
                  let providerText = sqlite3_column_text(query, 0),
                  let provider = TokenEvent.Provider(rawValue: String(cString: providerText)),
                  let modelText = sqlite3_column_text(query, 2) else { throw StorageError.record }
            let candidate = TokenEvent(
                provider: provider,
                timestamp: Date(timeIntervalSince1970: sqlite3_column_double(query, 1)),
                model: String(cString: modelText),
                inputTokens: Int(sqlite3_column_int64(query, 3)),
                outputTokens: Int(sqlite3_column_int64(query, 4)),
                cacheCreationTokens: Int(sqlite3_column_int64(query, 5)),
                cacheReadTokens: Int(sqlite3_column_int64(query, 6))
            )
            if selected == nil || dominates(candidate, selected!) { selected = candidate }
        }
    }

    private static func dominates(_ candidate: TokenEvent, _ previous: TokenEvent) -> Bool {
        candidate.model == previous.model
            && candidate.inputTokens >= previous.inputTokens
            && candidate.outputTokens >= previous.outputTokens
            && candidate.cacheCreationTokens >= previous.cacheCreationTokens
            && candidate.cacheReadTokens >= previous.cacheReadTokens
    }

    private static func bind(_ value: String, at index: Int32, to statement: OpaquePointer) throws {
        guard sqlite3_bind_text(statement, index, value, -1, transient) == SQLITE_OK else { throw StorageError.database }
    }

    private static func upsert(_ records: [String: TokenEvent], source: Source, now: Date,
                               updateExisting: Bool, database: OpaquePointer) throws {
        let onConflict = updateExisting ? """
            DO UPDATE SET
                provider=excluded.provider, timestamp=excluded.timestamp, model=excluded.model,
                input_tokens=excluded.input_tokens, output_tokens=excluded.output_tokens,
                cache_creation_tokens=excluded.cache_creation_tokens, cache_read_tokens=excluded.cache_read_tokens
            WHERE provider != excluded.provider OR timestamp != excluded.timestamp OR model != excluded.model
                OR input_tokens != excluded.input_tokens OR output_tokens != excluded.output_tokens
                OR cache_creation_tokens != excluded.cache_creation_tokens OR cache_read_tokens != excluded.cache_read_tokens
            """ : "DO NOTHING"
        let statement = try statement(database,
                                      "INSERT INTO usage_events VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?) ON CONFLICT(source, record_id) \(onConflict)")
        defer { sqlite3_finalize(statement) }
        for (key, event) in records {
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
            try bind(source.rawValue, at: 1, to: statement)
            try bind(key, at: 2, to: statement)
            try bind(event.provider.rawValue, at: 3, to: statement)
            guard sqlite3_bind_double(statement, 4, event.timestamp.timeIntervalSince1970) == SQLITE_OK else { throw StorageError.database }
            try bind(event.model, at: 5, to: statement)
            for (offset, count) in [event.inputTokens, event.outputTokens, event.cacheCreationTokens, event.cacheReadTokens].enumerated() {
                guard sqlite3_bind_int64(statement, Int32(offset + 6), Int64(count)) == SQLITE_OK else { throw StorageError.database }
            }
            guard sqlite3_bind_double(statement, 10, now.timeIntervalSince1970) == SQLITE_OK,
                  sqlite3_step(statement) == SQLITE_DONE else { throw StorageError.database }
        }
    }

    private static func read(source: Source, database: OpaquePointer,
                             from: Date = .distantPast, until: Date = .distantFuture) throws -> [TokenEvent] {
        let query = historySelection + " AND timestamp>=? AND timestamp<? ORDER BY timestamp, record_id"
        let statement = try statement(database, query)
        defer { sqlite3_finalize(statement) }
        try bind(source.rawValue, at: 1, to: statement)
        sqlite3_bind_double(statement, 2, from.timeIntervalSince1970)
        sqlite3_bind_double(statement, 3, until.timeIntervalSince1970)
        var events: [TokenEvent] = []
        while true {
            let status = sqlite3_step(statement)
            if status == SQLITE_DONE { return events }
            guard status == SQLITE_ROW,
                  let key = sqlite3_column_text(statement, 0),
                  let providerText = sqlite3_column_text(statement, 1),
                  let provider = TokenEvent.Provider(rawValue: String(cString: providerText)),
                  let model = sqlite3_column_text(statement, 3) else { throw StorageError.record }
            events.append(TokenEvent(provider: provider,
                                     timestamp: Date(timeIntervalSince1970: sqlite3_column_double(statement, 2)),
                                     model: String(cString: model),
                                     inputTokens: Int(sqlite3_column_int64(statement, 4)),
                                     outputTokens: Int(sqlite3_column_int64(statement, 5)),
                                     cacheCreationTokens: Int(sqlite3_column_int64(statement, 6)),
                                     cacheReadTokens: Int(sqlite3_column_int64(statement, 7)),
                                     recordID: "ledger:\(String(cString: key))"))
        }
    }
}

// Derived data lives beside the archive so changes made by recovery, another
// process or an older app invalidate the same dates in the writer's transaction.
extension UsageLedger {
    struct ModelCounts: Codable {
        var input = 0, output = 0, creation = 0, reads = 0
    }

    struct Day: Codable {
        var models: [String: ModelCounts] = [:]
        var dollars = 0.0
        var unpriced = 0

        mutating func add(_ event: TokenEvent) {
            var counts = models[event.model] ?? ModelCounts()
            counts.input += event.inputTokens
            counts.output += event.outputTokens
            counts.creation += event.cacheCreationTokens
            counts.reads += event.cacheReadTokens
            models[event.model] = counts
            // Preserve the original order of floating-point additions, including OpenCode last.
            dollars += Pricing.cost(for: event)
            if !Pricing.isKnown(event.model) {
                unpriced += event.inputTokens + event.outputTokens + event.cacheCreationTokens + event.cacheReadTokens
            }
        }

        func bucket(_ date: Date) -> DailyTokenBucket {
            var billable = 0, cache = 0
            for counts in models.values {
                billable += counts.input + counts.output
                cache += counts.creation + counts.reads
            }
            return DailyTokenBucket(dayStart: date, tokens: billable + cache, billableTokens: billable,
                                    dollars: dollars, unpricedTokens: unpriced, recoveredTokens: 0)
        }
    }

    struct CostInput {
        let now: Date
        let events: [TokenEvent]
        let closed: [DailyTokenBucket]
        let recovered: [DailyTokenBucket]
        let rebuilt: Int
        let hasEvents: Bool
    }

    private static func prepareDays(_ db: OpaquePointer) throws {
        try execute(db, """
            CREATE TABLE IF NOT EXISTS cost_days (
                provider TEXT, day INTEGER, payload TEXT NOT NULL, PRIMARY KEY(provider,day)
            ) WITHOUT ROWID;
            CREATE TABLE IF NOT EXISTS cost_rollups (
                provider TEXT PRIMARY KEY, revision TEXT NOT NULL, through_day INTEGER NOT NULL
            ) WITHOUT ROWID;
            CREATE TABLE IF NOT EXISTS cost_changes (
                provider TEXT, stamp REAL, PRIMARY KEY(provider,stamp)
            ) WITHOUT ROWID;
            """)
        for (action, rows) in [("INSERT", ["NEW"]), ("UPDATE", ["OLD", "NEW"]), ("DELETE", ["OLD"])] {
            let marks = rows.map { row in
                """
                INSERT INTO cost_changes SELECT \(row).provider,\(row).timestamp FROM cost_rollups
                    WHERE provider=\(row).provider AND through_day>\(row).timestamp ON CONFLICT DO NOTHING;
                """
            }.joined(separator: "\n")
            try execute(db, """
                CREATE TRIGGER IF NOT EXISTS cost_mark_\(action) AFTER \(action) ON usage_events
                BEGIN \(marks) END
                """)
        }
    }

    private func projectedSnapshot(_ source: Source, _ now: Date, _ projection: Projection,
                                   _ db: OpaquePointer) throws -> Snapshot {
        if projection != .full {
            // The primary provider reads its OpenCode rows in the same snapshot.
            if source == .openCode { return Snapshot(events: [], saveError: nil) }
            do {
                try Self.execute(db, "BEGIN IMMEDIATE")
                let input = try costInput(source: source, now: now, allHistory: projection == .card, db: db)
                try Self.execute(db, "COMMIT")
                return Snapshot(events: [], saveError: nil, input: input)
            } catch {
                // Capture already committed. An unavailable cache must never hide the archive.
                try? Self.execute(db, "ROLLBACK")
            }
        }
        return Snapshot(events: try Self.read(source: source, database: db), saveError: nil,
                        historicalDays: try Self.readHistoricalDays(source: source, database: db))
    }

    private func costInput(source: Source, now: Date, allHistory: Bool, db: OpaquePointer) throws -> CostInput {
        guard let provider = TokenEvent.Provider(rawValue: source.rawValue) else { throw StorageError.record }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let today = calendar.startOfDay(for: now)
        let month = calendar.date(from: calendar.dateComponents([.year, .month], from: today)) ?? today
        let liveStart = allHistory ? today : min(month, now.addingTimeInterval(-7 * 86400))
        let prices = try PricingCatalog.summaryKey()
        let revision = "1:\(calendar.timeZone.identifier):\(TimeZone.timeZoneDataVersion):\(SHA256.hash(data: prices))"
        try Self.prepareDays(db)
        let name = source.rawValue
        func query(_ sql: String) throws -> OpaquePointer {
            let stmt = try Self.statement(db, sql)
            do { try Self.bind(name, at: 1, to: stmt) }
            catch { sqlite3_finalize(stmt); throw error }
            return stmt
        }
        func run(_ sql: String, _ values: [String] = []) throws {
            let stmt = try query(sql)
            defer { sqlite3_finalize(stmt) }
            for (i, value) in values.enumerated() { try Self.bind(value, at: Int32(i + 2), to: stmt) }
            guard sqlite3_step(stmt) == SQLITE_DONE else { throw StorageError.database }
        }
        func events(_ start: Date, _ end: Date) throws -> [TokenEvent] {
            var result = try Self.read(source: source, database: db, from: start, until: end)
            if source == .claude || source == .codex {
                result += try Self.read(source: .openCode, database: db, from: start, until: end)
                    .filter { $0.provider == provider }
            }
            return result
        }
        let meta = try query("SELECT revision,through_day FROM cost_rollups WHERE provider=?")
        var through: Date?
        if sqlite3_step(meta) == SQLITE_ROW, let key = sqlite3_column_text(meta, 0),
           String(cString: key) == revision {
            through = Date(timeIntervalSince1970: sqlite3_column_double(meta, 1))
        }
        sqlite3_finalize(meta)
        if through.map({ $0 > today }) ?? true {
            try run("DELETE FROM cost_days WHERE provider=?")
            through = nil
        }
        let start = through ?? Date.distantPast
        var dirty = Set<Date>()
        let changes = try query("SELECT stamp FROM cost_changes WHERE provider=? AND stamp<?")
        sqlite3_bind_double(changes, 2, start.timeIntervalSince1970)
        var status = sqlite3_step(changes)
        while status == SQLITE_ROW {
            dirty.insert(calendar.startOfDay(for: Date(timeIntervalSince1970: sqlite3_column_double(changes, 0))))
            status = sqlite3_step(changes)
        }
        sqlite3_finalize(changes)
        guard status == SQLITE_DONE else { throw StorageError.database }

        var days: [Date: Day] = [:]
        for date in dirty {
            guard let next = calendar.date(byAdding: .day, value: 1, to: date) else { throw StorageError.record }
            try run("DELETE FROM cost_days WHERE provider=? AND day=?", [String(Int(date.timeIntervalSince1970))])
            for event in try events(date, next) { days[date, default: Day()].add(event) }
        }
        if start < today {
            for event in try events(start, today) {
                days[calendar.startOfDay(for: event.timestamp), default: Day()].add(event)
            }
            try run("INSERT OR REPLACE INTO cost_rollups VALUES (?,?,?)",
                    [revision, String(Int(today.timeIntervalSince1970))])
        }
        for (date, day) in days {
            let json = String(decoding: try JSONEncoder().encode(day), as: UTF8.self)
            try run("INSERT INTO cost_days VALUES (?,?,?)", [String(Int(date.timeIntervalSince1970)), json])
        }
        if start < today || !dirty.isEmpty {
            try run("DELETE FROM cost_changes WHERE provider=? AND stamp<CAST(? AS REAL)",
                    [String(today.timeIntervalSince1970)])
        }
        let historical = try Self.readHistoricalDays(source: source, database: db)
        let year = calendar.date(from: calendar.dateComponents([.year], from: today)) ?? today
        let fortnight = calendar.date(byAdding: .day, value: -13, to: today) ?? today
        let firstDay = allHistory || !historical.isEmpty ? Date.distantPast : min(year, fortnight)
        let rows = try query("SELECT day,payload FROM cost_days WHERE provider=? AND day>=? ORDER BY day")
        sqlite3_bind_double(rows, 2, firstDay.timeIntervalSince1970)
        defer { sqlite3_finalize(rows) }
        var closed: [DailyTokenBucket] = []
        while true {
            let step = sqlite3_step(rows)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW, let text = sqlite3_column_text(rows, 1) else { throw StorageError.database }
            let day = try JSONDecoder().decode(Day.self, from: Data(String(cString: text).utf8))
            closed.append(day.bucket(Date(timeIntervalSince1970: sqlite3_column_double(rows, 0))))
        }
        let live = try events(liveStart, .distantFuture)
        var recovered: [DailyTokenBucket] = []
        if !historical.isEmpty {
            let totals = Dictionary(uniqueKeysWithValues: closed.map { ($0.dayStart, $0) })
            for day in historical {
                let a = day.intervalStart, b = day.intervalEnd
                if b <= today, let interval = calendar.dateInterval(of: .day, for: a),
                   interval.start == a, interval.end == b {
                    let total = totals[a]
                    if let bucket = day.supplement(observed: total?.tokens ?? 0, billable: total?.billableTokens ?? 0,
                                                   calendar: calendar) {
                        recovered.append(bucket)
                    }
                } else {
                    // Imported days can use a different UTC offset or span a DST transition.
                    let observed = try events(a, b).filter { $0.timestamp <= now }
                    recovered += HistoricalUsageDay.supplements([day], events: observed, calendar: calendar)
                }
            }
        }
        guard try PricingCatalog.summaryKey() == prices else { throw StorageError.record }
        return CostInput(now: now, events: live, closed: closed, recovered: recovered, rebuilt: days.count,
                         hasEvents: try Self.hasEvents(source: source, database: db))
    }
}
