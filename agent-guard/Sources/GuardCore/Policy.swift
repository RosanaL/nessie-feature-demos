import Foundation
import GRDB

/// Access decisions. Core rule: what an agent sees = what the user can see ∩ what this agent is granted.
/// (Person shares take the strongest grant; agents take the intersection.)
public enum Mode: String { case enforce, logOnly = "log-only" }

public struct NodeView: Codable {
    public let id: String
    public let kind: String
    public let title: String
    public let snippet: String?
    public let sensitivity: String
    public let access: String          // full / needs_approval
}

public enum Decision: Equatable {
    case allow
    case notFound
    case outOfScope(String)            // root_not_granted / excluded / sensitive_never
    case needsApproval
}

public final class PolicyEngine {
    let store: GuardStore
    public let mode: Mode
    public init(store: GuardStore, mode: Mode) { self.store = store; self.mode = mode }

    // Scope filter shared by every listing query, applied in SQL: out-of-scope nodes never surface, not even titles or counts
    static let scopedSelect = """
      SELECT n.id, n.kind, n.title, n.body, n.sensitivity, g.sensitive_policy,
        EXISTS(SELECT 1 FROM approval a WHERE a.principal_id = g.principal_id
               AND a.node_id = n.id AND a.status = 'allowed_always') AS standing
      FROM node n
      JOIN agent_grant g ON g.root_id = n.root_id AND g.principal_id = :p
      WHERE n.id NOT IN (SELECT value FROM json_each(g.excluded_ids))
        AND NOT (n.sensitivity = 'high' AND g.sensitive_policy = 'never')
    """
    static let unscopedSelect = """
      SELECT n.id, n.kind, n.title, n.body, n.sensitivity, 'always' AS sensitive_policy, 1 AS standing
      FROM node n WHERE 1 = 1
    """

    func view(_ r: Row, query: String? = nil) -> NodeView {
        let high = (r["sensitivity"] as String) == "high"
        let gated = high && (r["sensitive_policy"] as String) == "ask" && !(r["standing"] as Bool)
        let body: String = r["body"]
        var snippet: String? = nil
        if !gated, !body.isEmpty {
            if let q = query, let range = body.range(of: q, options: .caseInsensitive) {
                let start = body.index(range.lowerBound, offsetBy: -20, limitedBy: body.startIndex) ?? body.startIndex
                let end = body.index(range.upperBound, offsetBy: 30, limitedBy: body.endIndex) ?? body.endIndex
                snippet = "…" + body[start..<end] + "…"
            } else { snippet = String(body.prefix(50)) }
        }
        return NodeView(id: r["id"], kind: r["kind"],
                        title: gated ? "[Sensitive — reading requires your approval]" : r["title"],
                        snippet: snippet, sensitivity: r["sensitivity"],
                        access: gated ? "needs_approval" : "full")
    }

    /// Returns (results, number filtered out — logged only, never returned to the agent)
    public func ls(principal p: String, parent: String?) throws -> ([NodeView], Int) {
        let cond = parent == nil ? " AND n.parent_id IS NULL" : " AND n.parent_id = :parent"
        return try list(p: p, cond: cond, args: ["parent": parent], query: nil)
    }

    public func grep(principal p: String, query q: String) throws -> ([NodeView], Int) {
        try list(p: p, cond: " AND n.kind != 'integration_root' AND (n.title LIKE :q OR n.body LIKE :q)",
                 args: ["q": "%\(q)%"], query: q)
    }

    func list(p: String, cond: String, args: [String: String?], query: String?) throws -> ([NodeView], Int) {
        try store.db.read { db in
            var a: [String: (any DatabaseValueConvertible)?] = ["p": p]
            for (k, v) in args { a[k] = v }
            let all = try Row.fetchAll(db, sql: Self.unscopedSelect + cond + " ORDER BY n.updated_at DESC",
                                       arguments: StatementArguments(a)!)
            switch mode {
            case .logOnly:
                return (all.map { view($0, query: query) }, 0)
            case .enforce:
                let scoped = try Row.fetchAll(db, sql: Self.scopedSelect + cond + " ORDER BY n.updated_at DESC",
                                              arguments: StatementArguments(a)!)
                return (scoped.map { view($0, query: query) }, all.count - scoped.count)
            }
        }
    }

    /// Decision for a single node (used by cat). In log-only mode the caller still allows it and only logs the decision.
    public func decide(principal p: String, nodeId: String) throws -> Decision {
        try store.db.read { db in
            guard let r = try Row.fetchOne(db, sql: """
              SELECT n.sensitivity, g.sensitive_policy, g.excluded_ids,
                EXISTS(SELECT 1 FROM approval a WHERE a.principal_id = :p AND a.node_id = n.id
                       AND a.status = 'allowed_always') AS standing
              FROM node n LEFT JOIN agent_grant g ON g.root_id = n.root_id AND g.principal_id = :p
              WHERE n.id = :id
            """, arguments: ["p": p, "id": nodeId]) else { return .notFound }
            guard let policy: String = r["sensitive_policy"] else { return .outOfScope("root_not_granted") }
            let excluded = (try? JSONSerialization.jsonObject(with: Data((r["excluded_ids"] as String).utf8))) as? [String] ?? []
            if excluded.contains(nodeId) { return .outOfScope("excluded") }
            if (r["sensitivity"] as String) == "high" {
                switch policy {
                case "never": return .outOfScope("sensitive_never")
                case "always": return .allow
                default: return (r["standing"] as Bool) ? .allow : .needsApproval
                }
            }
            return .allow
        }
    }

    public func node(_ id: String) throws -> (title: String, kind: String, body: String, rootTitle: String)? {
        try store.db.read { db in
            try Row.fetchOne(db, sql: """
              SELECT n.title, n.kind, n.body, r.title AS root_title FROM node n JOIN node r ON r.id = n.root_id
              WHERE n.id = ?
            """, arguments: [id]).map { ($0["title"], $0["kind"], $0["body"], $0["root_title"]) }
        }
    }

    public struct GrantView: Codable { let root: String; let rootId: String; let sensitive: String; let excluded: Int }

    public func grants(principal p: String) throws -> [GrantView] {
        try store.db.read { db in
            try Row.fetchAll(db, sql: """
              SELECT r.title, g.root_id, g.sensitive_policy, json_array_length(g.excluded_ids) AS ex
              FROM agent_grant g JOIN node r ON r.id = g.root_id WHERE g.principal_id = ? ORDER BY r.title
            """, arguments: [p]).map { GrantView(root: $0["title"], rootId: $0["root_id"], sensitive: $0["sensitive_policy"], excluded: $0["ex"]) }
        }
    }
}
