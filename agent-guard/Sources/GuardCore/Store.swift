import Foundation
import GRDB
import Crypto

/// Local data layer. Nessie already uses GRDB for its local SQLite; this adds four tables:
/// agent_principal / agent_grant / approval / access_log, plus a derived node.sensitivity column.
public final class GuardStore {
    public let db: DatabaseQueue

    public init(path: String) throws {
        db = try DatabaseQueue(path: path)
        try migrator.migrate(db)
    }

    var migrator: DatabaseMigrator {
        var m = DatabaseMigrator()
        m.registerMigration("v1-nodes") { db in
            // Mirrors Nessie's existing node model: everything is a node with a UUID
            try db.execute(sql: """
            CREATE TABLE node(
              id TEXT PRIMARY KEY,
              root_id TEXT NOT NULL,          -- the source root it belongs to (integration root)
              parent_id TEXT,
              kind TEXT NOT NULL,             -- integration_root / claude_code_session / imessage_chat ...
              title TEXT NOT NULL,
              body TEXT NOT NULL DEFAULT '',
              tags TEXT NOT NULL DEFAULT '[]',
              updated_at TEXT NOT NULL
            );
            """)
        }
        m.registerMigration("v2-agent-access") { db in
            try db.execute(sql: """
            -- Sensitivity rules: same idea as Nessie Signals (compute a value per node by rule, keep it current)
            CREATE TABLE sensitivity_rule(
              id INTEGER PRIMARY KEY AUTOINCREMENT,
              kind TEXT,          -- match node kind (NULL = any)
              tag TEXT,           -- match a tag in tags (NULL = any)
              level TEXT NOT NULL CHECK(level IN ('normal','high')),
              description TEXT NOT NULL
            );
            ALTER TABLE node ADD COLUMN sensitivity TEXT NOT NULL DEFAULT 'normal';

            -- Each connected agent is its own identity (local CLI token / remote MCP OAuth client or API key)
            CREATE TABLE agent_principal(
              id TEXT PRIMARY KEY,
              name TEXT NOT NULL,
              transport TEXT NOT NULL CHECK(transport IN ('local-cli','remote-mcp')),
              token_hash TEXT NOT NULL UNIQUE,   -- SHA-256 only, never the plaintext
              created_at TEXT NOT NULL,
              revoked_at TEXT
            );

            -- Grants: same shape as existing person/team share grants (root + exclusions), plus a sensitive-data policy
            CREATE TABLE agent_grant(
              principal_id TEXT NOT NULL REFERENCES agent_principal(id),
              root_id TEXT NOT NULL,
              sensitive_policy TEXT NOT NULL CHECK(sensitive_policy IN ('never','ask','always')),
              excluded_ids TEXT NOT NULL DEFAULT '[]',
              PRIMARY KEY(principal_id, root_id)
            );

            CREATE TABLE approval(
              id TEXT PRIMARY KEY,
              principal_id TEXT NOT NULL,
              node_id TEXT NOT NULL,
              reason TEXT NOT NULL,
              status TEXT NOT NULL CHECK(status IN ('pending','allowed_once','allowed_always','denied','timed_out')),
              created_at TEXT NOT NULL,
              decided_at TEXT
            );

            -- Access log: who, which session, what operation, which nodes, what outcome
            CREATE TABLE access_log(
              seq INTEGER PRIMARY KEY AUTOINCREMENT,
              ts TEXT NOT NULL,
              principal_id TEXT,
              agent_session TEXT,
              op TEXT NOT NULL,
              query TEXT,
              node_ids TEXT NOT NULL DEFAULT '[]',
              decision TEXT NOT NULL,
              detail TEXT,
              bytes_returned INTEGER NOT NULL DEFAULT 0
            );
            CREATE INDEX access_log_principal ON access_log(principal_id, seq);
            CREATE TABLE admin_token(hash TEXT NOT NULL);   -- held only by the Nessie app itself (Settings)
            """)
        }
        return m
    }

    // MARK: - Sensitivity backfill (like a Signals backfill)

    public func recomputeSensitivity() throws {
        try db.write { db in
            try db.execute(sql: "UPDATE node SET sensitivity = 'normal'")
            try db.execute(sql: """
            UPDATE node SET sensitivity = 'high'
            WHERE EXISTS (
              SELECT 1 FROM sensitivity_rule r
              WHERE r.level = 'high'
                AND (r.kind IS NULL OR r.kind = node.kind)
                AND (r.tag IS NULL OR EXISTS (SELECT 1 FROM json_each(node.tags) t WHERE t.value = r.tag))
            )
            """)
        }
    }

    // MARK: - Identity

    public static func hash(_ token: String) -> String {
        SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    public static func newToken(prefix: String) -> String {
        var bytes = [UInt8](repeating: 0, count: 24)
        for i in bytes.indices { bytes[i] = UInt8.random(in: 0...255) }
        return prefix + bytes.map { String(format: "%02x", $0) }.joined()
    }

    public struct Principal { public let id: String; public let name: String; public let transport: String }

    public func principal(forToken token: String) throws -> Principal? {
        try db.read { db in
            try Row.fetchOne(db, sql: """
              SELECT id, name, transport FROM agent_principal
              WHERE token_hash = ? AND revoked_at IS NULL
            """, arguments: [Self.hash(token)])
        }.map { Principal(id: $0["id"], name: $0["name"], transport: $0["transport"]) }
    }

    public func isAdmin(token: String) throws -> Bool {
        try db.read { db in try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM admin_token WHERE hash = ?)", arguments: [Self.hash(token)]) ?? false }
    }

    public func isSeeded() throws -> Bool {
        try db.read { db in try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM agent_principal") ?? 0 } > 0
    }

    public func revoke(principalId: String) throws -> Bool {
        try db.write { db in
            try db.execute(sql: "UPDATE agent_principal SET revoked_at = ? WHERE id = ? AND revoked_at IS NULL",
                           arguments: [now(), principalId])
            return db.changesCount > 0
        }
    }

    // MARK: - Logging

    public func log(principal: String?, session: String?, op: String, query: String?,
                    nodeIds: [String], decision: String, detail: String? = nil, bytes: Int = 0) {
        try? db.write { db in
            try db.execute(sql: """
              INSERT INTO access_log(ts, principal_id, agent_session, op, query, node_ids, decision, detail, bytes_returned)
              VALUES (?,?,?,?,?,?,?,?,?)
            """, arguments: [now(), principal, session, op, query, jsonArray(nodeIds), decision, detail, bytes])
        }
    }
}

public func now() -> String {
    let f = ISO8601DateFormatter()
    f.timeZone = .current
    f.formatOptions = [.withInternetDateTime]
    return f.string(from: Date())
}

func jsonArray(_ a: [String]) -> String {
    (try? String(data: JSONSerialization.data(withJSONObject: a), encoding: .utf8)!) ?? "[]"
}
