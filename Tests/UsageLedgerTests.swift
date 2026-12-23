import Foundation
import SQLite3

enum L10n {
    static let locale = Locale(identifier: "en_US")
    static func tr(_ text: String, _ args: CVarArg...) -> String { String(format: text, arguments: args) }
}

private struct ParseCacheProbe: Codable, Equatable {
    let value: Int
}

@main
struct UsageLedgerTests {
    static let now = Date(timeIntervalSince1970: 1_789_070_400)
    static var checks = 0

    static func expect(_ condition: Bool, _ label: String) {
        guard condition else { print("FAIL \(label)"); exit(1) }
        checks += 1
        print("PASS \(label)")
    }

    static func event(_ id: String, input: Int = 100, output: Int = 20,
                      provider: TokenEvent.Provider = .claude, date: Date = now) -> TokenEvent {
        TokenEvent(provider: provider, timestamp: date, model: "claude-sonnet-4-6",
                   inputTokens: input, outputTokens: output, cacheCreationTokens: 30,
                   cacheReadTokens: 400, recordID: id)
    }

    static func total(_ events: [TokenEvent]) -> Int {
        events.reduce(0) { $0 + $1.inputTokens + $1.outputTokens + $1.cacheCreationTokens + $1.cacheReadTokens }
    }

    static func identitiesAndCounts(_ events: [TokenEvent]) -> [String] {
        events.map {
            "\($0.recordID ?? ""):\($0.inputTokens):\($0.outputTokens):\($0.cacheCreationTokens):\($0.cacheReadTokens)"
        }
    }

    static func execute(_ url: URL, sql: String) throws {
        var database: OpaquePointer?
        guard sqlite3_open(url.path, &database) == SQLITE_OK, let database else { throw TestError.database }
        defer { sqlite3_close(database) }
        guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else { throw TestError.database }
    }

    static func count(_ url: URL) throws -> Int {
        try integer(url, sql: "SELECT COUNT(*) FROM usage_events")
    }

    static func integer(_ url: URL, sql: String) throws -> Int {
        var database: OpaquePointer?
        guard sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let database else { throw TestError.database }
        defer { sqlite3_close(database) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else { throw TestError.database }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { throw TestError.database }
        return Int(sqlite3_column_int64(statement, 0))
    }

    static func double(_ url: URL, sql: String) throws -> Double {
        var database: OpaquePointer?
        guard sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let database else {
            throw TestError.database
        }
        defer { sqlite3_close(database) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else { throw TestError.database }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { throw TestError.database }
        return sqlite3_column_double(statement, 0)
    }

    static func queryPlan(_ url: URL, sql: String, source: String) throws -> [String] {
        var database: OpaquePointer?
        guard sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let database else {
            throw TestError.database
        }
        defer { sqlite3_close(database) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, "EXPLAIN QUERY PLAN \(sql)", -1, &statement, nil) == SQLITE_OK,
              let statement else { throw TestError.database }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_bind_text(statement, 1, source, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) == SQLITE_OK else {
            throw TestError.database
        }
        var details: [String] = []
        while true {
            let status = sqlite3_step(statement)
            if status == SQLITE_DONE { return details }
            guard status == SQLITE_ROW, let detail = sqlite3_column_text(statement, 3) else { throw TestError.database }
            details.append(String(cString: detail))
        }
    }

    private enum TestError: Error { case database }

    static func checkDailyCache(root: URL, recovered: HistoricalUsageDay) throws {
        let url = root.appendingPathComponent("daily.sqlite3")
        let ledger = UsageLedger(url: url)
        let ancient = now.addingTimeInterval(-410 * 86400)
        let prior = now.addingTimeInterval(-60 * 86400)
        let yesterday = now.addingTimeInterval(-86400)
        let rows = [event("old", date: ancient), event("move", date: prior),
                    event("recent", date: yesterday), event("live", date: now),
                    event("overlap", date: recovered.intervalStart.addingTimeInterval(100))]
        _ = ledger.retain(rows, source: .claude, now: now)
        _ = ledger.retain([event("extra", date: yesterday), event("other", provider: .codex, date: prior)],
                          source: .openCode, now: now)
        try ledger.importHistoricalDays([recovered], capturedAt: now)
        func compare(_ message: String, at date: Date = now, card: Bool = false) throws -> UsageLedger.CostInput {
            let other = UsageLedger(url: url)
            let full = try other.savedSnapshot(source: .claude)
            let open = try other.savedSnapshot(source: .openCode)
            let reference = CostSummary.summarize(events: full.events + open.events.filter { $0.provider == .claude },
                now: date, includeAllHistory: card, historicalDays: full.historicalDays)
            let saved = other.retain([], source: .claude, now: date, projection: card ? .card : .dashboard)
            guard let input = saved.input else { throw TestError.database }
            let result = other.costResult(source: .claude, capture: saved, now: date, allHistory: card)
            expect(saved.saveError == nil && result.error == nil && result.hasEvents
                   && String(reflecting: result.cost.dailyTokens) == String(reflecting: reference.dailyTokens)
                   && (card || String(reflecting: result.cost) == String(reflecting: reference)), message)
            return input
        }
        let first = try compare("dashboard matches full history, OpenCode and recovered usage")
        expect(first.events.count == 3 && first.rebuilt == 4, "bootstrap bounds live reads to active periods")
        let card = try compare("reopened all-time card includes older years", card: true)
        expect(card.events.count == 1 && card.rebuilt == 0, "a card reads only today's raw rows after bootstrap")
        _ = ledger.retain([event("move", input: 999, date: yesterday)], source: .claude, now: now)
        let moved = try compare("moving a corrected event clears its old date", card: true)
        expect(moved.rebuilt == 1, "only the nonempty destination needs a new summary")
        _ = ledger.retain([event("late", date: prior)], source: .claude, now: now)
        expect(try compare("late insertion rebuilds an empty date").rebuilt == 1, "late write touches one day")
        let next = now.addingTimeInterval(86400)
        expect(try compare("midnight closes the preceding day", at: next).rebuilt == 1, "midnight only adds one day")
        _ = try compare("clock rollback excludes future events", at: yesterday, card: true)
        let rates = CatalogRates(displayName: nil, inputPerMillion: 19, outputPerMillion: 40,
                                 cacheCreationPerMillion: 2, cacheReadPerMillion: 1)
        PricingCatalog.install(models: ["claude-sonnet-4-6": rates], fetchedAt: now)
        expect(try compare("catalog changes reprice archived days").rebuilt > 1, "price change invalidates cache")
        try execute(url, sql: "UPDATE cost_days SET payload='broken'")
        let fallback = ledger.retain([], source: .claude, now: now, projection: .dashboard)
        expect(fallback.input == nil && fallback.events.count == rows.count + 1 && fallback.saveError == nil,
               "broken derived data falls back to all saved events without losing capture")
    }

    static func main() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("usage-ledger-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("archive/usage.sqlite3")
        let ledger = UsageLedger(url: url)
        let first = ledger.retain([event("one")], source: .claude, now: now)
        expect(first.saveError == nil && total(first.events) == 550, "capture preserves every token category")
        expect(try integer(url, sql: "SELECT COUNT(*) FROM event_aliases WHERE alias_id=record_id") == 0,
               "primary record identities do not create redundant self-alias rows")
        expect(ledger.retain([event("one")], source: .claude, now: now).events.count == 1, "repeated scans do not add usage")
        expect(ledger.retain(first.events, source: .claude, now: now).events.count == 1, "saved rows can be read and retained idempotently")
        let reopened = UsageLedger(url: url).retain([], source: .claude, now: now)
        expect(reopened.saveError == nil && total(reopened.events) == 550, "new instance reads saved counts without any provider records")

        let preWatermarkURL = root.appendingPathComponent("pre-watermark.sqlite3")
        let preWatermarkLedger = UsageLedger(url: preWatermarkURL)
        _ = preWatermarkLedger.retain([event("existing-codex", provider: .codex)], source: .codex, now: now)
        try execute(preWatermarkURL, sql: "DROP TABLE source_files;")
        let preWatermarkContext = preWatermarkLedger.scanContext(source: .codex)
        expect(!preWatermarkContext.needsBootstrap && preWatermarkContext.files.isEmpty,
               "an existing ledger is recognized before file-watermark migration")

        let portableURL = root.appendingPathComponent("portable-wal.sqlite3")
        expect(try preWatermarkLedger.copyDatabase(to: portableURL), "an existing WAL archive can be copied for recovery")
        let portableContext = UsageLedger(url: portableURL).scanContext(source: .codex)
        expect(!portableContext.needsBootstrap,
               "a portable WAL archive without sidecars is recognized without replaying retained events")

        let migrationURL = root.appendingPathComponent("index-migration.sqlite3")
        let migrationLedger = UsageLedger(url: migrationURL)
        _ = migrationLedger.retain([event("before-index-failure")], source: .claude, now: now)
        try execute(migrationURL, sql: """
            DROP INDEX usage_events_source_timestamp_record_id;
            CREATE TABLE usage_events_source_timestamp_record_id (value INTEGER);
            """)
        let capturedWithoutIndex = migrationLedger.retain([event("during-index-failure")], source: .claude, now: now)
        let capturedRowCount = try count(migrationURL)
        let capturedRecords = identitiesAndCounts(capturedWithoutIndex.events)
        expect(capturedWithoutIndex.saveError == nil && capturedWithoutIndex.events.count == 2
               && capturedRowCount == 2,
               "a failed optional index build does not block usage capture")
        try execute(migrationURL, sql: "DROP TABLE usage_events_source_timestamp_record_id;")
        let retriedMigration = UsageLedger(url: migrationURL).retain([], source: .claude, now: now)
        let retriedSchemaVersion = try integer(migrationURL, sql: "PRAGMA user_version")
        expect(retriedMigration.saveError == nil
               && identitiesAndCounts(retriedMigration.events) == capturedRecords
               && retriedSchemaVersion == 1,
               "the index retry preserves saved events and the version-1 schema")
        let historyPlan = try queryPlan(migrationURL, sql: UsageLedger.historyQuery, source: "claude")
        expect(historyPlan.contains { $0.contains("USING INDEX usage_events_source_timestamp_record_id") }
               && !historyPlan.contains { $0.contains("USE TEMP B-TREE") },
               "the production history query uses the ordering index instead of a temporary sort")
        let later = now.addingTimeInterval(500 * 86400)
        expect(total(ledger.retain([], source: .claude, now: later).events) == 550, "history survives year boundaries without expiry")
        let added = ledger.retain([event("two", input: 200, date: later)], source: .claude, now: later)
        expect(added.events.count == 2 && total(added.events) == 1200, "new usage adds to history after old source logs disappear")
        let corrected = ledger.retain([event("one", input: 50)], source: .claude, now: later)
        expect(corrected.events.count == 2 && total(corrected.events) == 1150, "corrected counts replace the same call instead of adding a second call")
        let summary = CostSummary.summarize(events: corrected.events, now: later, includeAllHistory: true)
        expect(summary.dailyTokens.reduce(0) { $0 + $1.tokens } == 1150, "saved records feed the real all-time card aggregation")
        expect(abs(summary.dailyTokens.compactMap(\.dollars).reduce(0, +)
                   - corrected.events.reduce(0) { $0 + Pricing.cost(for: $1) }) < 0.000001,
               "API estimates remain derived from separate raw token categories")
        expect(ledger.retain([event("one")], source: .openCode, now: now).events.count == 1,
               "independent clients with matching IDs stay separate")
        expect(ledger.retain([event("one", provider: .codex)], source: .openCode, now: now).events.count == 2,
               "provider identity prevents cross-provider collisions")
        let fallback = TokenEvent(provider: .claude, timestamp: now, model: "unknown",
                                  inputTokens: 1, outputTokens: 1, cacheCreationTokens: 0, cacheReadTokens: 0)
        let fallbackURL = root.appendingPathComponent("fallback.sqlite3")
        let fallbackLedger = UsageLedger(url: fallbackURL)
        expect(fallbackLedger.retain([fallback, fallback], source: .claude, now: now).events.count == 2,
               "distinct identical records without IDs are not collapsed")
        expect(fallbackLedger.retain([fallback, fallback], source: .claude, now: now).events.count == 2,
               "fallback identities stay stable on repeated scans")

        let forkLedger = UsageLedger(url: root.appendingPathComponent("fork.sqlite3"))
        var original = event("original")
        original.recordAliases = ["same-model-call"]
        var fork = event("fork")
        fork.recordAliases = original.recordAliases
        _ = forkLedger.retain([original], source: .openCode, now: now)
        expect(forkLedger.retain([fork], source: .openCode, now: now).events.count == 1,
               "a surviving fork cannot recount a deleted original message")
        var updatedFork = event("fork", input: 200)
        updatedFork.recordAliases = ["updated-model-call"]
        let forkResult = forkLedger.retain([updatedFork], source: .openCode, now: now)
        expect(forkResult.events.count == 1 && total(forkResult.events) == 650,
               "aliases retain call identity when a fork's usage is corrected")

        let raceLedger = UsageLedger(url: root.appendingPathComponent("scan-order.sqlite3"))
        _ = raceLedger.retain([event("call", input: 200)], source: .claude, now: later, observedAt: later)
        let stale = raceLedger.retain([event("call", input: 100), event("older-log")], source: .claude,
                                     now: later, observedAt: now)
        expect(stale.events.count == 2 && total(stale.events) == 1200,
               "a slow earlier scan adds missing history without overwriting newer counts")
        let correctedLater = raceLedger.retain([event("call", input: 50)], source: .claude,
                                               now: later, observedAt: later.addingTimeInterval(1))
        expect(total(correctedLater.events) == 1050, "a newer correction can still reduce a previously recorded count")

        let invalid = ledger.retain([event("negative", input: -1), event("future", date: later.addingTimeInterval(1)),
                                     event("missing-date", date: .distantPast)], source: .grok, now: later)
        expect(invalid.events.isEmpty, "invalid and future records do not create fabricated history")
        try execute(url, sql: "CREATE TRIGGER reject_fixture BEFORE INSERT ON usage_events WHEN NEW.input_tokens=9999 BEGIN SELECT RAISE(ABORT, 'fixture'); END;")
        let beforeFailure = try count(url)
        let failed = ledger.retain([event("three"), event("rejected", input: 9999)], source: .claude, now: later)
        expect(failed.saveError != nil, "storage failures are reported")
        expect(try count(url) == beforeFailure, "a failed batch rolls back all writes")
        expect(failed.events.count == 4, "failed writes still show saved history and current live counts")
        try execute(url, sql: "DROP TRIGGER reject_fixture;")
        expect(ledger.retain([event("three")], source: .claude, now: later).saveError == nil,
               "saving recovers after a transient storage failure")

        let brokenURL = root.appendingPathComponent("broken.sqlite3")
        let originalBytes = Data("not a database; preserve me".utf8)
        try originalBytes.write(to: brokenURL)
        let broken = UsageLedger(url: brokenURL).retain([event("live")], source: .claude, now: now)
        expect(broken.saveError != nil && broken.events.count == 1, "unreadable archive preserves current live usage")
        expect(try Data(contentsOf: brokenURL) == originalBytes, "unreadable archive is never reset or overwritten")
        try execute(url, sql: "PRAGMA user_version=99;")
        expect(ledger.retain([event("future-schema")], source: .claude, now: later).saveError != nil,
               "unsupported future schemas are not overwritten")
        expect(try count(url) == beforeFailure + 1, "unsupported schema keeps existing saved events")
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        expect(attributes[.posixPermissions] as? Int == 0o600, "token database is readable only by its owner")

        let concurrentURL = root.appendingPathComponent("concurrent.sqlite3")
        _ = UsageLedger(url: concurrentURL).retain([], source: .claude, now: now)
        DispatchQueue.concurrentPerform(iterations: 8) { index in
            _ = UsageLedger(url: concurrentURL).retain([event("concurrent-\(index)")], source: .claude, now: now)
        }
        expect(try count(concurrentURL) == 8, "independent writers preserve each other's counts")

        let logs = root.appendingPathComponent("grok-session")
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        let line = """
            {"timestamp":"2026-09-08T17:00:00Z","_meta":{"promptId":"call-1","modelUsage":{"grok-test":{"inputTokens":5000,"outputTokens":200,"cacheReadTokens":4000,"cacheCreationTokens":0}}}}
            """
        let sourceFile = logs.appendingPathComponent("updates.jsonl")
        try Data(line.utf8).write(to: sourceFile)
        let integrationURL = root.appendingPathComponent("integration.sqlite3")
        let captured = UsageLedger(url: integrationURL).retain(GrokLogReader.scan(lookbackDays: nil, root: logs, now: later).events,
                                                              source: .grok, now: later)
        expect(captured.saveError == nil && total(captured.events) == 5200, "real provider parser archives the recorded token counts")
        try FileManager.default.removeItem(at: sourceFile)
        let rescanned = GrokLogReader.scan(lookbackDays: nil, root: logs, now: later)
        expect(rescanned.events.isEmpty, "provider fixture reproduces source-log deletion")
        let retained = UsageLedger(url: integrationURL).retain(rescanned.events, source: .grok, now: later)
        let afterDeletion = CostSummary.summarize(events: retained.events, now: later, includeAllHistory: true)
        expect(afterDeletion.dailyTokens.reduce(0) { $0 + $1.tokens } == 5200,
               "provider-log deletion and archive reopen leave chart totals intact")

        let claudeRoot = root.appendingPathComponent("claude-project")
        try FileManager.default.createDirectory(at: claudeRoot, withIntermediateDirectories: true)
        func claudeRow(_ id: String, input: Int = 100, output: Int, timestamp: String = "2026-01-09T01:00:00Z") -> String {
            """
            {"type":"assistant","timestamp":"\(timestamp)","requestId":"\(id)","message":{"id":"\(id)","model":"claude-sonnet-4-6","usage":{"input_tokens":\(input),"output_tokens":\(output),"cache_creation_input_tokens":30,"cache_read_input_tokens":400}}}
            """
        }
        let claudeFile = claudeRoot.appendingPathComponent("session.jsonl")
        try Data([claudeRow("call", output: 10), claudeRow("call", output: 30), claudeRow("call", output: 10)].joined(separator: "\n").utf8).write(to: claudeFile)
        let finalClaude = ClaudeLogReader.scan(lookbackDays: nil, roots: [claudeRoot])
        expect(finalClaude.count == 1 && finalClaude.first?.outputTokens == 30,
               "Claude streaming repeats retain the most complete actual usage row")
        try Data([claudeRow("call", output: 30), claudeRow("call", input: 200, output: 20)].joined(separator: "\n").utf8).write(to: claudeFile)
        let conflicting = ClaudeLogReader.scan(lookbackDays: nil, roots: [claudeRoot])
        expect(conflicting.first?.inputTokens == 100 && conflicting.first?.outputTokens == 30,
               "incomparable Claude rows never synthesize a larger token vector")
        try Data([claudeRow("", output: 10), claudeRow("", output: 30, timestamp: "2026-01-09T02:00:00Z")].joined(separator: "\n").utf8).write(to: claudeFile)
        let anonymous = ClaudeLogReader.scan(lookbackDays: nil, roots: [claudeRoot])
        let anonymousLedger = UsageLedger(url: root.appendingPathComponent("claude.sqlite3"))
        _ = anonymousLedger.retain(anonymous, source: .claude, now: now)
        try Data(claudeRow("", output: 30, timestamp: "2026-01-09T02:00:00Z").utf8).write(to: claudeFile)
        let truncatedClaude = anonymousLedger.retain(ClaudeLogReader.scan(lookbackDays: nil, roots: [claudeRoot]), source: .claude, now: now)
        expect(truncatedClaude.events.count == 2 && total(truncatedClaude.events) == total(anonymous),
               "Claude records without message IDs survive partial log truncation without recounting")

        let codexRoot = root.appendingPathComponent("codex-sessions")
        try FileManager.default.createDirectory(at: codexRoot, withIntermediateDirectories: true)
        let context = "{\"type\":\"turn_context\",\"payload\":{\"model\":\"gpt-5.4\"}}"
        func codexRow(_ timestamp: String, output: Int) -> String {
            """
            {"type":"event_msg","timestamp":"\(timestamp)","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":100,"cached_input_tokens":60,"output_tokens":\(output)}}}}
            """
        }
        let codexFile = codexRoot.appendingPathComponent("rollout-session.jsonl")
        let codexFirst = codexRow("2026-01-09T01:00:00Z", output: 20)
        let codexSecond = codexRow("2026-01-09T02:00:00Z", output: 40)
        try Data([context, codexFirst, codexSecond].joined(separator: "\n").utf8).write(to: codexFile)
        let codexLedger = UsageLedger(url: root.appendingPathComponent("codex.sqlite3"))
        _ = codexLedger.retain(CodexLogReader.scan(lookbackDays: nil, root: codexRoot), source: .codex, now: now)
        try Data([context, codexSecond].joined(separator: "\n").utf8).write(to: codexFile)
        let retainedCodex = codexLedger.retain(CodexLogReader.scan(lookbackDays: nil, root: codexRoot), source: .codex, now: now)
        expect(retainedCodex.events.count == 2 && total(retainedCodex.events) == 260,
               "Codex event identity survives truncated source logs")

        let t3 = root.appendingPathComponent("custom-t3")
        let profiles = t3.appendingPathComponent("userdata/providers/codex")
        let linked = profiles.appendingPathComponent("one/shadow/sessions")
        let separate = profiles.appendingPathComponent("two/shadow/sessions")
        try FileManager.default.createDirectory(at: linked.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: codexRoot)
        try FileManager.default.createDirectory(at: separate, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: codexFile, to: separate.appendingPathComponent(codexFile.lastPathComponent))
        let extra = separate.appendingPathComponent("rollout-other.jsonl")
        try Data([context, codexFirst, codexFirst].joined(separator: "\n").utf8).write(to: extra)
        let roots = T3LogRoots(home: root, environment: ["T3CODE_HOME": t3.path]).codex(including: codexRoot)
        expect(roots.count == 2, "Codex shadow symlink resolves to the original session directory")
        let multi = CodexLogReader.scan(lookbackDays: nil, roots: roots)
        expect(multi.count == 3 && total(multi) == 380, "copied rollouts count once and same-time occurrences survive")
        let withT3 = codexLedger.retain(multi, source: .codex, now: now)
        expect(withT3.saveError == nil && withT3.events.count == 4 && total(withT3.events) == 500,
               "T3 adds only new Codex calls to retained history")
        let t3Ledger = UsageLedger(url: root.appendingPathComponent("t3.sqlite3"))
        let t3Scan = CodexLogReader.incrementalScan(context: t3Ledger.scanContext(source: .codex), roots: roots)
        let savedT3 = t3Ledger.retain(t3Scan, source: .codex, now: now)
        expect(savedT3.events.count == 3 && total(savedT3.events) == 380,
               "incremental T3 capture matches full scan across copies and repeated timestamps")
        expect(CodexLogReader.incrementalScan(context: t3Ledger.scanContext(source: .codex), roots: roots).events.isEmpty,
               "unchanged T3 copies do not replay")
        try FileManager.default.removeItem(at: codexRoot)
        let shadowOnly = codexLedger.retain(CodexLogReader.scan(lookbackDays: nil, roots: roots), source: .codex, now: now)
        expect(shadowOnly.events.count == 4 && total(shadowOnly.events) == 500,
               "Codex history remains stable when only the shadow copy survives")

        try FileManager.default.createDirectory(at: codexRoot, withIntermediateDirectories: true)
        try Data([context, codexSecond].joined(separator: "\n").utf8).write(to: codexFile)
        let migrationCacheRoot = root.appendingPathComponent("migration-cache")
        try FileManager.default.createDirectory(at: migrationCacheRoot, withIntermediateDirectories: true)
        let migrationCacheFile = migrationCacheRoot.appendingPathComponent("rollout-cached.jsonl")
        try Data("cached fixture".utf8).write(to: migrationCacheFile)
        let migrationDiscovered = LogParseCache.jsonlFiles(
            under: migrationCacheRoot, modifiedAfter: .distantPast)
        expect(migrationDiscovered.count == 1, "legacy migration fixture is discoverable")
        let migrationEntry = migrationDiscovered[0]
        let cachedProbe = ParseCacheProbe(value: 42)
        let migrationCache = LogParseCache.ParseCache(
            version: 1,
            files: [migrationEntry.url.path: LogParseCache.CachedFile(
                mtime: migrationEntry.mtime, size: migrationEntry.size,
                events: [cachedProbe]
            )]
        )
        expect(migrationCache.files[migrationEntry.url.path]?.matches(
            mtime: migrationEntry.mtime, size: migrationEntry.size) == true,
               "legacy migration fixture matches enumerated source metadata")
        var migrationParseCount = 0
        let migratedCache = LogParseCache.incrementalWalk(
            roots: [migrationCacheRoot], cutoff: .distantPast,
            cacheFilename: "unused.json", cacheVersion: 1,
            context: UsageScanContext(files: [:], needsBootstrap: false),
            useLegacyCache: false, migrationCache: migrationCache,
            parse: { _ in migrationParseCount += 1; return [] }
        )
        expect(migrationParseCount == 0, "matching legacy migration entries avoid reparsing source files")
        expect(migratedCache.changed.map(\.0) == [cachedProbe],
               "initial watermarks replay matching legacy cache events through the ledger")
        expect(migratedCache.changedFileIdentities.count == 1,
               "legacy migration records the replayed source watermark")

        let duplicateClaudeRoot = root.appendingPathComponent("claude-cross-file")
        try FileManager.default.createDirectory(at: duplicateClaudeRoot, withIntermediateDirectories: true)
        let completeClaudeFile = duplicateClaudeRoot.appendingPathComponent("complete.jsonl")
        let partialClaudeFile = duplicateClaudeRoot.appendingPathComponent("partial.jsonl")
        try Data(claudeRow("shared-call", output: 30).utf8).write(to: completeClaudeFile)
        try Data(claudeRow("shared-call", output: 10).utf8).write(to: partialClaudeFile)
        let duplicateClaudeURL = root.appendingPathComponent("claude-cross-file.sqlite3")
        let duplicateClaudeLedger = UsageLedger(url: duplicateClaudeURL)
        let duplicateInitialScan = ClaudeLogReader.incrementalScan(
            context: duplicateClaudeLedger.scanContext(source: .claude), roots: [duplicateClaudeRoot])
        let duplicateInitial = duplicateClaudeLedger.retain(duplicateInitialScan, source: .claude, now: now)
        let duplicateProvenanceCount = try integer(
            duplicateClaudeURL, sql: "SELECT COUNT(*) FROM source_file_events")
        expect(duplicateInitial.events.map(\.outputTokens) == [30]
               && duplicateProvenanceCount == 2,
               "Claude incremental capture retains per-file rows and selects the complete duplicate")
        try Data([
            claudeRow("shared-call", output: 10),
            claudeRow("new-call", output: 20, timestamp: "2026-01-09T02:00:00Z"),
        ].joined(separator: "\n").utf8).write(to: partialClaudeFile)
        let duplicateChangedScan = ClaudeLogReader.incrementalScan(
            context: duplicateClaudeLedger.scanContext(source: .claude), roots: [duplicateClaudeRoot])
        let duplicateChanged = duplicateClaudeLedger.retain(duplicateChangedScan, source: .claude, now: now)
        expect(duplicateChanged.events.map(\.outputTokens).sorted() == [20, 30],
               "a changed partial Claude copy cannot lower the complete row in an unchanged file")

        let incrementalURL = root.appendingPathComponent("incremental-codex.sqlite3")
        let incrementalLedger = UsageLedger(url: incrementalURL)
        let initialContext = incrementalLedger.scanContext(source: .codex)
        let initialScan = CodexLogReader.incrementalScan(context: initialContext, root: codexRoot)
        let initialSaved = incrementalLedger.retain(initialScan, source: .codex, now: now)
        expect(initialContext.needsBootstrap && initialScan.events.count == 1
               && initialSaved.events.count == 1,
               "a missing ledger bootstraps from every discovered source file")
        let initialObservedAt = try double(incrementalURL,
                                          sql: "SELECT observed_at FROM source_scans WHERE source='codex'")
        let steadyContext = incrementalLedger.scanContext(source: .codex)
        let steadyScan = CodexLogReader.incrementalScan(context: steadyContext, root: codexRoot)
        let steadySaved = incrementalLedger.retain(steadyScan, source: .codex, now: now,
                                                   observedAt: now.addingTimeInterval(60))
        expect(!steadyContext.needsBootstrap && steadyContext.files.count == 1
               && steadyScan.events.isEmpty && steadySaved.events.count == 1,
               "an unchanged source scan submits no cached events for rewriting")
        expect(try double(incrementalURL, sql: "SELECT observed_at FROM source_scans WHERE source='codex'")
               == initialObservedAt,
               "an unchanged incremental scan performs no capture transaction")
        let codexThird = codexRow("2026-01-09T03:00:00Z", output: 60)
        try Data([context, codexSecond, codexThird].joined(separator: "\n").utf8).write(to: codexFile)
        let changedScan = CodexLogReader.incrementalScan(
            context: incrementalLedger.scanContext(source: .codex), root: codexRoot)
        let changedSaved = incrementalLedger.retain(changedScan, source: .codex, now: now)
        expect(changedScan.events.count == 2 && changedSaved.events.count == 2,
               "a changed source submits only that file while preserving retained history")
        try FileManager.default.removeItem(at: codexFile)
        let deletedScan = CodexLogReader.incrementalScan(
            context: incrementalLedger.scanContext(source: .codex), root: codexRoot)
        let afterSourceDeletion = incrementalLedger.retain(deletedScan, source: .codex, now: now)
        expect(deletedScan.files.isEmpty && afterSourceDeletion.events.count == 2,
               "source deletion removes only its scan watermark and preserves saved usage")
        try Data([context, codexSecond, codexThird].joined(separator: "\n").utf8).write(to: codexFile)
        try FileManager.default.removeItem(at: incrementalURL)
        let rebuiltLedger = UsageLedger(url: incrementalURL)
        let rebuiltScan = CodexLogReader.incrementalScan(
            context: rebuiltLedger.scanContext(source: .codex), root: codexRoot)
        let rebuilt = rebuiltLedger.retain(rebuiltScan, source: .codex, now: now)
        expect(rebuiltScan.events.count == 2 && rebuilt.events.count == 2,
               "deleting the ledger removes its watermarks and reconstructs history from source logs")

        let noUsageRoot = root.appendingPathComponent("codex-no-usage")
        try FileManager.default.createDirectory(at: noUsageRoot, withIntermediateDirectories: true)
        try Data(context.utf8).write(to: noUsageRoot.appendingPathComponent("rollout-no-usage.jsonl"))
        let noUsageLedger = UsageLedger(url: root.appendingPathComponent("codex-no-usage.sqlite3"))
        let noUsageScan = CodexLogReader.incrementalScan(
            context: noUsageLedger.scanContext(source: .codex), root: noUsageRoot)
        _ = noUsageLedger.retain(noUsageScan, source: .codex, now: now)
        expect(!noUsageLedger.scanContext(source: .codex).needsBootstrap,
               "a parsed source with no usage is watermarked instead of being reparsed forever")

        let start = Date(timeIntervalSince1970: 1_767_884_400)
        let historicalDay = HistoricalUsageDay(provider: .claude, sourceIdentity: "verified-old-cache-day",
                                               intervalStart: start, intervalEnd: start.addingTimeInterval(86400),
                                               sourceLocalDate: "2026-01-09", sourceUTCOffsetSeconds: 32400,
                                               tokensIncludingCache: 1000, inputPlusOutputTokens: 100)
        expect(historicalDay.isValid, "historical daily interval matches its original calendar date")
        let historyURL = root.appendingPathComponent("historical.sqlite3")
        let historyLedger = UsageLedger(url: historyURL)
        try historyLedger.importHistoricalDays([historicalDay], capturedAt: now)
        try historyLedger.importHistoricalDays([historicalDay], capturedAt: now)
        let historicalSaved = UsageLedger(url: historyURL).retain([], source: .claude, now: now)
        expect(historicalSaved.saveError == nil && historicalSaved.historicalDays.count == 1,
               "historical aggregates persist separately and import idempotently")
        var chicago = Calendar(identifier: .gregorian)
        chicago.timeZone = TimeZone(identifier: "America/Chicago") ?? .current
        let exactCall = event("recovered-call", date: start.addingTimeInterval(3600))
        let supplements = HistoricalUsageDay.supplements(historicalSaved.historicalDays, events: [exactCall], calendar: chicago)
        expect(supplements.count == 1 && supplements.first?.tokens == 450 && supplements.first?.billableTokens == 0,
               "only the aggregate residual is added after subtracting detailed overlap")
        expect(supplements.first.map { chicago.component(.day, from: $0.dayStart) } == 9,
               "recovered daily totals retain January 9 instead of being guessed into Chicago January 8")
        let noOverlap = HistoricalUsageDay.supplements([historicalDay], events: [event("outside", date: start.addingTimeInterval(-1))], calendar: chicago)
        expect(noOverlap.first?.tokens == 1000, "overlap uses the original UTC interval, not the display date")
        let fullDetail = HistoricalUsageDay.supplements([historicalDay], events: [event("more", input: 1000, date: start)], calendar: chicago)
        expect(fullDetail.isEmpty, "complete or larger detailed usage supersedes the historical aggregate")
        let recoveredSummary = CostSummary.summarize(events: [exactCall], now: now, includeAllHistory: true, historicalDays: [historicalDay])
        expect(recoveredSummary.dailyTokens.reduce(0) { $0 + $1.tokens } == 1000,
               "the chart does not add a recovered daily total to the same detailed usage twice")
        expect(recoveredSummary.dailyTokens.compactMap(\.recoveredTokens).reduce(0, +) == 450
               && recoveredSummary.dailyTokens.compactMap(\.unpricedTokens).reduce(0, +) == 450,
               "recovered remainder has no invented model price")
        let overlapDay = HistoricalUsageDay(provider: .claude, sourceIdentity: "overlap",
                                            intervalStart: start.addingTimeInterval(43200), intervalEnd: start.addingTimeInterval(129600),
                                            sourceLocalDate: "2026-01-09", sourceUTCOffsetSeconds: -10800,
                                            tokensIncludingCache: 2000, inputPlusOutputTokens: 200)
        var rejectedOverlap = false
        do { try historyLedger.importHistoricalDays([overlapDay], capturedAt: now) } catch { rejectedOverlap = true }
        expect(rejectedOverlap && historyLedger.retain([], source: .claude, now: now).historicalDays.count == 1,
               "overlapping recovered intervals fail without modifying saved history")
        var rejectedDuplicates = false
        do { try historyLedger.importHistoricalDays([historicalDay, historicalDay], capturedAt: now) } catch { rejectedDuplicates = true }
        expect(rejectedDuplicates, "duplicate recovery intervals are rejected without a crash")
        let staleImportLedger = UsageLedger(url: root.appendingPathComponent("stale-import.sqlite3"))
        let longer = HistoricalUsageDay(provider: .claude, sourceIdentity: "longer", intervalStart: start,
                                        intervalEnd: start.addingTimeInterval(90000), sourceLocalDate: "2026-01-09",
                                        sourceUTCOffsetSeconds: 32400, tokensIncludingCache: 1000, inputPlusOutputTokens: 100)
        let shorter = HistoricalUsageDay(provider: .claude, sourceIdentity: "shorter", intervalStart: start,
                                         intervalEnd: start.addingTimeInterval(82800), sourceLocalDate: "2026-01-09",
                                         sourceUTCOffsetSeconds: 32400, tokensIncludingCache: 900, inputPlusOutputTokens: 90)
        let adjacent = HistoricalUsageDay(provider: .claude, sourceIdentity: "adjacent",
                                          intervalStart: start.addingTimeInterval(82800), intervalEnd: start.addingTimeInterval(169200),
                                          sourceLocalDate: "2026-01-10", sourceUTCOffsetSeconds: 36000,
                                          tokensIncludingCache: 800, inputPlusOutputTokens: 80)
        try staleImportLedger.importHistoricalDays([longer], capturedAt: now)
        var rejectedStaleOverlap = false
        do {
            try staleImportLedger.importHistoricalDays([shorter, adjacent], capturedAt: now.addingTimeInterval(-1))
        } catch { rejectedStaleOverlap = true }
        expect(rejectedStaleOverlap && staleImportLedger.retain([], source: .claude, now: now).historicalDays.count == 1,
               "a stale shorter interval cannot hide overlap with the actual saved interval")
        let historicalNow = start.addingTimeInterval(72000)
        let futureWithinDay = event("future-inside-history", date: historicalNow.addingTimeInterval(3600))
        let clockSafe = CostSummary.summarize(events: [futureWithinDay], now: historicalNow, includeAllHistory: true,
                                             historicalDays: [historicalDay])
        expect(clockSafe.dailyTokens.reduce(0) { $0 + $1.tokens } == 1000,
               "excluded future events cannot suppress a recovered aggregate")
        try checkDailyCache(root: root, recovered: historicalDay)
        print("PASS: \(checks) usage-ledger checks")
    }
}
