import Foundation
import GRDB

/// Demo data (all fictional). A project called "Orbit" across coding sessions, AI chats, iMessage, email and contexts.
public enum Seed {
    // Fixed IDs so scripts can reference them directly
    public static let claudeCode = "10000000-0000-4000-8000-000000000001"
    public static let codex      = "10000000-0000-4000-8000-000000000002"
    public static let chatgpt    = "10000000-0000-4000-8000-000000000003"
    public static let imessage   = "10000000-0000-4000-8000-000000000004"
    public static let email      = "10000000-0000-4000-8000-000000000005"
    public static let contexts   = "10000000-0000-4000-8000-000000000006"

    public static let ccPagination  = "20000000-0000-4000-8000-000000000001"
    public static let ccWallet      = "20000000-0000-4000-8000-000000000002"
    public static let ccBudget      = "20000000-0000-4000-8000-000000000003"
    public static let codexRoutes   = "20000000-0000-4000-8000-000000000004"
    public static let gptPricing    = "20000000-0000-4000-8000-000000000005"
    public static let imMia         = "20000000-0000-4000-8000-000000000006"
    public static let imFamily      = "20000000-0000-4000-8000-000000000007"
    public static let mailInvestor  = "20000000-0000-4000-8000-000000000008"
    public static let ctxArch       = "20000000-0000-4000-8000-000000000009"
    public static let ctxHealth     = "20000000-0000-4000-8000-000000000010"

    public struct Tokens { public var agents: [String: String]; public var admin: String }

    public static func run(_ store: GuardStore) throws -> Tokens {
        let roots: [(String, String)] = [
            (claudeCode, "Claude Code"), (codex, "Codex"), (chatgpt, "ChatGPT"),
            (imessage, "iMessage"), (email, "Email"), (contexts, "Contexts"),
        ]
        let nodes: [(id: String, root: String, kind: String, title: String, body: String, tags: String, at: String)] = [
            (ccPagination, claudeCode, "claude_code_session", "Orbit: fix collection page pagination bug",
             "repo github.com/me/orbit. Pagination cursor drifts after filtering; switched to a (created_at, id) composite cursor.", "[]", "2026-11-28T10:00:00"),
            (ccWallet, claudeCode, "claude_code_session", "Orbit: add wallet sign-in",
             "repo github.com/me/orbit. Decided on Sign-In-With-Solana first, email login as fallback.", "[]", "2026-11-29T14:00:00"),
            (ccBudget, claudeCode, "claude_code_session", "Personal budgeting script",
             "Private project: categorize credit card statement CSVs into a budget sheet.", "[\"personal\"]", "2026-11-20T21:00:00"),
            (codexRoutes, codex, "codex_session", "Orbit: refactor API routes",
             "repo github.com/me/orbit. Split /api/v1 routes by resource, keep old paths as 301 redirects.", "[]", "2026-11-30T09:00:00"),
            (gptPricing, chatgpt, "chatgpt_conversation", "Orbit pricing strategy",
             "Orbit pricing: free tier gets 3 collections, Pro is $8/month.", "[]", "2026-11-25T16:00:00"),
            (imMia, imessage, "imessage_chat", "Chat with Mia",
             "Mia: Dinner on Orbit launch day? Me: Sure, I'll also tell you about my doctor visit last week.", "[]", "2026-11-30T22:00:00"),
            (imFamily, imessage, "imessage_chat", "Family group",
             "Mom: Video call this weekend? Me: Sure, Orbit launches this week, evenings work.", "[]", "2026-11-29T20:00:00"),
            (mailInvestor, email, "email_thread", "Re: Orbit seed round follow-up",
             "Investor asks about Orbit retention numbers and next-round timing.", "[]", "2026-11-27T11:00:00"),
            (ctxArch, contexts, "context", "Orbit architecture decision log",
             "1) Composite-cursor pagination 2) Solana sign-in first 3) API split by resource.", "[]", "2026-11-30T12:00:00"),
            (ctxHealth, contexts, "context", "Follow-up questions after checkup",
             "Questions for the next appointment: … (private health info)", "[\"health\"]", "2026-11-26T08:00:00"),
        ]
        let agents: [(id: String, name: String, transport: String)] = [
            ("claude-code", "Claude Code", "local-cli"),
            ("codex", "Codex", "local-cli"),
            ("grok-bot", "Grok Bot", "remote-mcp"),
        ]
        // Each agent's visible scope (the table in Settings)
        let grants: [(String, String, String, [String])] = [
            ("claude-code", claudeCode, "ask", []),
            ("claude-code", codex, "ask", []),
            ("claude-code", contexts, "ask", []),
            ("claude-code", imessage, "ask", []),      // can see iMessage, but every read needs your approval
            ("codex", codex, "never", []),
            ("codex", claudeCode, "never", [ccBudget]), // coding sessions visible, private budgeting project excluded
            ("codex", contexts, "never", []),           // health contexts never
            ("grok-bot", contexts, "never", []),        // remote agent: non-sensitive contexts only
        ]
        var tokens = Tokens(agents: [:], admin: GuardStore.newToken(prefix: "nsadmin_"))
        try store.db.write { db in
            for (id, title) in roots {
                try db.execute(sql: "INSERT INTO node(id, root_id, parent_id, kind, title, updated_at) VALUES (?,?,NULL,'integration_root',?,?)",
                               arguments: [id, id, title, "2026-12-01T00:00:00"])
            }
            for n in nodes {
                try db.execute(sql: "INSERT INTO node(id, root_id, parent_id, kind, title, body, tags, updated_at) VALUES (?,?,?,?,?,?,?,?)",
                               arguments: [n.id, n.root, n.root, n.kind, n.title, n.body, n.tags, n.at])
            }
            try db.execute(sql: """
              INSERT INTO sensitivity_rule(kind, tag, level, description) VALUES
                ('imessage_chat', NULL, 'high', 'All iMessage chats'),
                ('email_thread', NULL, 'high', 'All email'),
                ('slack_dm', NULL, 'high', 'Slack DMs'),
                (NULL, 'health', 'high', 'Any node tagged health')
            """)
            for a in agents {
                let t = GuardStore.newToken(prefix: "nsa_\(a.id.replacingOccurrences(of: "-", with: ""))_")
                tokens.agents[a.id] = t
                try db.execute(sql: "INSERT INTO agent_principal VALUES (?,?,?,?,?,NULL)",
                               arguments: [a.id, a.name, a.transport, GuardStore.hash(t), now()])
            }
            for g in grants {
                try db.execute(sql: "INSERT INTO agent_grant VALUES (?,?,?,?)",
                               arguments: [g.0, g.1, g.2, jsonArray(g.3)])
            }
        }
        try store.db.write { db in try db.execute(sql: "INSERT INTO admin_token VALUES (?)", arguments: [GuardStore.hash(tokens.admin)]) }
        try store.recomputeSensitivity()
        return tokens
    }
}
