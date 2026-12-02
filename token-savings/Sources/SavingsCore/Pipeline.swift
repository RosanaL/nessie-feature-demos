import Foundation
import GRDB

/// Per-session "orientation cost".
/// - orientation: tokens of every turn before the first code edit (the agent reading code, searching files, gathering context)
/// - carry: tool results read while orienting stay in context and are billed again as cache reads on every later turn
/// Together they are the cost attributable to orientation. Nessie's value is shrinking it.
public struct SessionMetrics {
    public var id: String, provider: String, repo: String, startedAt: String
    public var usedNessie: Bool, hasEdit: Bool
    public var turns: Int, firstEditTurn: Int?
    public var totalTokens: Int, totalCost: Double
    public var orientationTokens: Int, orientationCost: Double
    public var exploreCalls: Int, nessieCalls: Int
    public var contextResultTokens: Int        // results read while orienting (exploration + Nessie)
    public var carryTokens: Int, carryCost: Double
    public var attributableTokens: Int { orientationTokens + carryTokens }
    public var attributableCost: Double { orientationCost + carryCost }
}

public enum Metrics {
    public static func compute(_ s: ParsedSession, prices: Prices) -> SessionMetrics {
        let firstEdit = s.turns.firstIndex { $0.calls.contains { $0.category == .edit } }
        let pre = s.turns.prefix(firstEdit ?? s.turns.count)
        let preCalls = pre.flatMap(\.calls)
        let contextTokens = preCalls.filter { $0.category == .explore || $0.category == .nessie }.map(\.resultTokens).reduce(0, +)
        let after = firstEdit.map { s.turns.count - $0 } ?? 0
        let carry = contextTokens * after
        return SessionMetrics(
            id: s.id, provider: s.provider, repo: s.repo.isEmpty ? "(unknown)" : s.repo, startedAt: s.startedAt,
            usedNessie: s.nessieCheckIn || s.turns.contains { $0.calls.contains { $0.category == .nessie } },
            hasEdit: firstEdit != nil, turns: s.turns.count, firstEditTurn: firstEdit,
            totalTokens: s.turns.map(\.total).reduce(0, +), totalCost: s.turns.map(prices.cost).reduce(0, +),
            orientationTokens: pre.map(\.total).reduce(0, +), orientationCost: pre.map(prices.cost).reduce(0, +),
            exploreCalls: preCalls.filter { $0.category == .explore }.count,
            nessieCalls: s.turns.flatMap(\.calls).filter { $0.category == .nessie }.count,
            contextResultTokens: contextTokens, carryTokens: carry,
            carryCost: Double(carry) * prices.cacheRead / 1e6)
    }
}

/// Derived table. In the real Nessie this runs at session import time (it already computes token usage there);
/// results land in local SQLite and are read by `nessie analytics` and the dashboard.
public final class SavingsStore {
    public let db: DatabaseQueue
    public init(path: String) throws {
        db = try DatabaseQueue(path: path)
        var m = DatabaseMigrator()
        m.registerMigration("v1") { db in
            try db.execute(sql: """
            CREATE TABLE session_metrics(
              id TEXT PRIMARY KEY, provider TEXT, repo TEXT, started_at TEXT,
              used_nessie INTEGER, has_edit INTEGER, turns INTEGER, first_edit_turn INTEGER,
              total_tokens INTEGER, total_cost REAL,
              orientation_tokens INTEGER, orientation_cost REAL,
              explore_calls INTEGER, nessie_calls INTEGER, context_result_tokens INTEGER,
              carry_tokens INTEGER, carry_cost REAL,
              source_file TEXT, ingested_at TEXT
            );
            CREATE INDEX sm_repo ON session_metrics(repo, used_nessie);
            """)
        }
        try m.migrate(db)
    }

    /// Idempotent: re-importing a session overwrites its row
    public func upsert(_ x: SessionMetrics, file: String) throws {
        try db.write { db in
            try db.execute(sql: """
              INSERT OR REPLACE INTO session_metrics VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
            """, arguments: [x.id, x.provider, x.repo, x.startedAt, x.usedNessie, x.hasEdit, x.turns, x.firstEditTurn,
                             x.totalTokens, x.totalCost, x.orientationTokens, x.orientationCost,
                             x.exploreCalls, x.nessieCalls, x.contextResultTokens, x.carryTokens, x.carryCost,
                             file, ISO8601DateFormatter().string(from: Date())])
        }
    }

    public func load(since: String?) throws -> [SessionMetrics] {
        try db.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM session_metrics WHERE (? IS NULL OR started_at >= ?) ORDER BY started_at",
                             arguments: [since, since]).map { r in
                SessionMetrics(id: r["id"], provider: r["provider"], repo: r["repo"], startedAt: r["started_at"],
                               usedNessie: r["used_nessie"], hasEdit: r["has_edit"], turns: r["turns"], firstEditTurn: r["first_edit_turn"],
                               totalTokens: r["total_tokens"], totalCost: r["total_cost"],
                               orientationTokens: r["orientation_tokens"], orientationCost: r["orientation_cost"],
                               exploreCalls: r["explore_calls"], nessieCalls: r["nessie_calls"],
                               contextResultTokens: r["context_result_tokens"], carryTokens: r["carry_tokens"], carryCost: r["carry_cost"])
            }
        }
    }
}
