import Foundation
import GRDB
import NIOCore
import NIOPosix
import NIOHTTP1
import GuardCore

// nessie-guard: stands in for the Nessie app's local HTTP server (GCDWebServer / Nera gRPC in the real app).
// Every read endpoint first asks "which agent is this, and may it see this?", and every read is logged.

setvbuf(stdout, nil, _IOLBF, 0)

// MARK: - Arguments
var dbPath = "guard.sqlite", port = 7777, mode = Mode.enforce, approvalTimeout: Int64 = 30, reset = false
var argv = Array(CommandLine.arguments.dropFirst())
while !argv.isEmpty {
    let a = argv.removeFirst()
    switch a {
    case "--db": dbPath = argv.removeFirst()
    case "--port": port = Int(argv.removeFirst())!
    case "--mode": mode = Mode(rawValue: argv.removeFirst()) ?? .enforce
    case "--approval-timeout": approvalTimeout = Int64(argv.removeFirst())!
    case "--reset": reset = true
    default:
        print("usage: nessie-guard [--db guard.sqlite] [--port 7777] [--mode enforce|log-only] [--approval-timeout 30] [--reset]")
        exit(1)
    }
}
if reset { try? FileManager.default.removeItem(atPath: dbPath) }
let store = try GuardStore(path: dbPath)
if try !store.isSeeded() {
    let t = try Seed.run(store)
    var env = "# nessie-guard demo tokens (one per agent; in the product, the app writes these into each agent's config when connecting it)\n"
    env += "export NESSIE_URL=http://127.0.0.1:\(port)\n"
    env += "export NESSIE_ADMIN_TOKEN=\(t.admin)\n"
    for (k, v) in t.agents.sorted(by: { $0.key < $1.key }) {
        env += "export TOKEN_\(k.uppercased().replacingOccurrences(of: "-", with: "_"))=\(v)\n"
    }
    FileManager.default.createFile(atPath: "tokens.env", contents: Data(env.utf8), attributes: [.posixPermissions: 0o600])
    print("Seeded demo data; tokens written to ./tokens.env")
}
let engine = PolicyEngine(store: store, mode: mode)

// MARK: - Approval center (a SwiftUI menu-bar popover in the product; printed to the terminal here, resolved via admin commands)
enum ApprovalOutcome { case once, always, denied, timedOut }

final class ApprovalCenter {
    private let lock = NSLock()
    private var waiting: [String: EventLoopPromise<ApprovalOutcome>] = [:]

    func request(principal: GuardStore.Principal, nodeId: String, reason: String, on loop: EventLoop) -> (String, EventLoopFuture<ApprovalOutcome>) {
        let id = String(UUID().uuidString.prefix(8)).lowercased()
        let promise = loop.makePromise(of: ApprovalOutcome.self)
        lock.lock(); waiting[id] = promise; lock.unlock()
        try? store.db.write { db in
            try db.execute(sql: "INSERT INTO approval VALUES (?,?,?,?, 'pending', ?, NULL)",
                           arguments: [id, principal.id, nodeId, reason, now()])
        }
        let n = try? engine.node(nodeId)
        print("""

        ┌─ 🔔 Approval request \(id) ─────────────────────────
        │ \(principal.name) wants to read: \(n?.rootTitle ?? "?") › \(n?.title ?? nodeId)
        │ Reason: \(reason)
        │ Allow once:    nessie-demo admin approve \(id)
        │ Always allow:  nessie-demo admin approve \(id) --always
        │ Deny:          nessie-demo admin deny \(id)
        └─ No answer within \(approvalTimeout)s returns requires_user_approval
        """)
        loop.scheduleTask(in: .seconds(approvalTimeout)) { self.resolve(id, .timedOut) }
        return (id, promise.futureResult)
    }

    @discardableResult
    func resolve(_ id: String, _ outcome: ApprovalOutcome) -> Bool {
        lock.lock(); let p = waiting.removeValue(forKey: id); lock.unlock()
        guard let p else { return false }
        let status: String = { switch outcome {
            case .once: return "allowed_once"; case .always: return "allowed_always"
            case .denied: return "denied"; case .timedOut: return "timed_out" } }()
        try? store.db.write { db in
            try db.execute(sql: "UPDATE approval SET status = ?, decided_at = ? WHERE id = ?", arguments: [status, now(), id])
        }
        p.succeed(outcome)
        return true
    }
}
let approvals = ApprovalCenter()

// MARK: - HTTP
func jsonObject<T: Encodable>(_ v: T) -> Any {
    (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(v))) ?? NSNull()
}

final class Handler: ChannelInboundHandler {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart
    private var head: HTTPRequestHead?

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data) {
        case .head(let h): head = h
        case .body: break
        case .end:
            guard let h = head else { return }
            do { try route(context, h) } catch { send(context, .internalServerError, ["error": "\(error)"]) }
        }
    }

    func send(_ context: ChannelHandlerContext, _ status: HTTPResponseStatus, _ obj: Any) {
        let data = (try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])) ?? Data()
        var headers = HTTPHeaders()
        headers.add(name: "Content-Type", value: "application/json; charset=utf-8")
        headers.add(name: "Content-Length", value: "\(data.count)")
        headers.add(name: "Connection", value: "close")
        context.write(wrapOutboundOut(.head(HTTPResponseHead(version: .http1_1, status: status, headers: headers))), promise: nil)
        var buf = context.channel.allocator.buffer(capacity: data.count)
        buf.writeBytes(data)
        context.write(wrapOutboundOut(.body(.byteBuffer(buf))), promise: nil)
        context.writeAndFlush(wrapOutboundOut(.end(nil))).whenComplete { _ in context.close(promise: nil) }
    }

    func route(_ context: ChannelHandlerContext, _ h: HTTPRequestHead) throws {
        let comps = URLComponents(string: "http://localhost" + h.uri)!
        let q = Dictionary((comps.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { a, _ in a })
        let token = h.headers.first(name: "Authorization")?.replacingOccurrences(of: "Bearer ", with: "") ?? ""
        let session = h.headers.first(name: "X-Agent-Session")
        let path = comps.path

        if path.hasPrefix("/admin/") {
            guard try store.isAdmin(token: token) else { return send(context, .unauthorized, ["error": "unauthorized"]) }
            return try admin(context, path, q)
        }

        // 1. Identify the agent
        guard let p = try store.principal(forToken: token) else {
            store.log(principal: nil, session: session, op: path, query: nil, nodeIds: [], decision: "unauthorized")
            return send(context, .unauthorized, ["error": "unauthorized", "message": "Token is invalid or has been revoked"])
        }

        switch path {
        case "/v1/whoami":
            store.log(principal: p.id, session: session, op: "whoami", query: nil, nodeIds: [], decision: "allowed")
            send(context, .ok, ["agent": p.name, "id": p.id, "transport": p.transport, "mode": engine.mode.rawValue,
                                "grants": jsonObject(try engine.grants(principal: p.id))])

        case "/v1/ls":
            let parent = q["id"].flatMap { $0.isEmpty ? nil : $0 }
            if let parent, engine.mode == .enforce, try engine.decide(principal: p.id, nodeId: parent) != .allow,
               try engine.decide(principal: p.id, nodeId: parent) != .needsApproval {
                store.log(principal: p.id, session: session, op: "ls", query: parent, nodeIds: [parent], decision: "denied", detail: "out_of_scope")
                return send(context, .notFound, ["error": "not_found"])
            }
            let (items, filtered) = try engine.ls(principal: p.id, parent: parent)
            var detail: String? = filtered > 0 ? "filtered \(filtered)" : nil
            if engine.mode == .logOnly {
                let strict = PolicyEngine(store: store, mode: .enforce)
                if let parent, case .outOfScope(let r) = try strict.decide(principal: p.id, nodeId: parent) {
                    detail = "would_deny:\(r)"
                } else if case let (_, n) = try strict.ls(principal: p.id, parent: parent), n > 0 {
                    detail = "would_filter \(n)"
                }
            }
            store.log(principal: p.id, session: session, op: "ls", query: parent, nodeIds: items.map(\.id),
                      decision: "allowed", detail: detail)
            send(context, .ok, ["items": jsonObject(items)])

        case "/v1/grep":
            let term = q["q"] ?? ""
            let (items, filtered) = try engine.grep(principal: p.id, query: term)
            var detail: String? = filtered > 0 ? "filtered \(filtered)" : nil
            if engine.mode == .logOnly {   // Log-only mode: return everything as today, but log what enforcement would have filtered
                let strict = PolicyEngine(store: store, mode: .enforce)
                let (_, wouldFilter) = try strict.grep(principal: p.id, query: term)
                if wouldFilter > 0 { detail = "would_filter \(wouldFilter)" }
            }
            store.log(principal: p.id, session: session, op: "grep", query: term, nodeIds: items.map(\.id),
                      decision: "allowed", detail: detail)
            send(context, .ok, ["query": term, "items": jsonObject(items)])

        case "/v1/cat":
            try cat(context, p, q["id"] ?? "", session: session,
                    reason: q["reason"].flatMap { $0.isEmpty ? nil : $0 } ?? "(no reason given)")

        default:
            send(context, .notFound, ["error": "unknown_endpoint"])
        }
    }

    func cat(_ context: ChannelHandlerContext, _ p: GuardStore.Principal, _ id: String, session: String?, reason: String) throws {
        let decision = try engine.decide(principal: p.id, nodeId: id)
        func deliver(_ label: String) {
            let n = try! engine.node(id)!
            store.log(principal: p.id, session: session, op: "cat", query: nil, nodeIds: [id], decision: label, bytes: n.body.utf8.count)
            send(context, .ok, ["id": id, "kind": n.kind, "title": n.title, "body": n.body])
        }
        if engine.mode == .logOnly {
            let would: String? = { switch decision {
                case .outOfScope(let r): return "would_deny:\(r)"
                case .needsApproval: return "would_ask"
                default: return nil } }()
            if decision == .notFound { return send(context, .notFound, ["error": "not_found"]) }
            return deliver(would ?? "allowed")
        }
        switch decision {
        case .notFound:
            send(context, .notFound, ["error": "not_found"])
        case .outOfScope(let r):
            // No title in the response: the agent learns only that it's out of scope, not what it is
            store.log(principal: p.id, session: session, op: "cat", query: nil, nodeIds: [id], decision: "denied", detail: r)
            send(context, .forbidden, ["error": "out_of_agent_scope",
                                       "message": "This node is outside this agent's granted scope. Tell the user; do not retry or route around it."])
        case .allow:
            deliver("allowed")
        case .needsApproval:
            store.log(principal: p.id, session: session, op: "cat", query: nil, nodeIds: [id], decision: "approval_requested", detail: reason)
            let (aid, future) = approvals.request(principal: p, nodeId: id, reason: reason, on: context.eventLoop)
            future.whenSuccess { outcome in
                switch outcome {
                case .once: deliver("approved_once")
                case .always: deliver("approved_always")
                case .denied:
                    store.log(principal: p.id, session: session, op: "cat", query: nil, nodeIds: [id], decision: "denied", detail: "denied_by_user")
                    self.send(context, .forbidden, ["error": "denied_by_user", "approval_id": aid])
                case .timedOut:
                    store.log(principal: p.id, session: session, op: "cat", query: nil, nodeIds: [id], decision: "approval_timeout")
                    self.send(context, .conflict, ["error": "requires_user_approval", "approval_id": aid,
                                                   "message": "Needs the user's approval in Nessie. Tell the user; do not retry in a loop."])
                }
            }
        }
    }

    func admin(_ context: ChannelHandlerContext, _ path: String, _ q: [String: String]) throws {
        switch path {
        case "/admin/log":
            let limit = Int(q["limit"] ?? "") ?? 50
            let rows = try store.db.read { db in
                try Row.fetchAll(db, sql: """
                  SELECT l.seq, l.ts, COALESCE(p.name, '(unknown)') AS agent, l.agent_session, l.op, l.query,
                         l.node_ids, l.decision, l.detail, l.bytes_returned
                  FROM access_log l LEFT JOIN agent_principal p ON p.id = l.principal_id
                  WHERE (:a IS NULL OR l.principal_id = :a)
                  ORDER BY l.seq DESC LIMIT :n
                """, arguments: ["a": q["agent"], "n": limit])
            }
            let titles: [String: String] = try store.db.read { db in
                Dictionary(uniqueKeysWithValues: try Row.fetchAll(db, sql: "SELECT id, title FROM node").map { ($0["id"], $0["title"]) })
            }
            send(context, .ok, ["entries": rows.reversed().map { r -> [String: Any] in
                let ids = (try? JSONSerialization.jsonObject(with: Data((r["node_ids"] as String).utf8))) as? [String] ?? []
                return ["seq": r["seq"] as Int64, "ts": r["ts"] as String, "agent": r["agent"] as String,
                        "session": (r["agent_session"] as String?) ?? "", "op": r["op"] as String,
                        "query": (r["query"] as String?).map { titles[$0].map { "📁 " + $0 } ?? $0 } ?? "", "nodes": ids.map { titles[$0] ?? $0 },
                        "decision": r["decision"] as String, "detail": (r["detail"] as String?) ?? "",
                        "bytes": r["bytes_returned"] as Int]
            }])
        case "/admin/pending":
            let rows = try store.db.read { db in
                try Row.fetchAll(db, sql: """
                  SELECT a.id, p.name, n.title, a.reason, a.created_at FROM approval a
                  JOIN agent_principal p ON p.id = a.principal_id JOIN node n ON n.id = a.node_id
                  WHERE a.status = 'pending' ORDER BY a.created_at
                """)
            }
            send(context, .ok, ["pending": rows.map { ["id": $0["id"] as String, "agent": $0["name"] as String,
                                                       "node": $0["title"] as String, "reason": $0["reason"] as String] }])
        case "/admin/approve":
            let ok = approvals.resolve(q["id"] ?? "", q["always"] == "1" ? .always : .once)
            send(context, ok ? .ok : .notFound, ["ok": ok])
        case "/admin/deny":
            let ok = approvals.resolve(q["id"] ?? "", .denied)
            send(context, ok ? .ok : .notFound, ["ok": ok])
        case "/admin/revoke":
            let ok = try store.revoke(principalId: q["agent"] ?? "")
            send(context, ok ? .ok : .notFound, ["ok": ok])
        case "/admin/agents":
            let rows = try store.db.read { db in
                try Row.fetchAll(db, sql: """
                  SELECT p.id, p.name, p.transport, p.revoked_at,
                    (SELECT COUNT(*) FROM access_log l WHERE l.principal_id = p.id) AS reads,
                    (SELECT MAX(ts) FROM access_log l WHERE l.principal_id = p.id) AS last_seen
                  FROM agent_principal p ORDER BY p.name
                """)
            }
            send(context, .ok, ["agents": try rows.map { r -> [String: Any] in
                ["id": r["id"] as String, "name": r["name"] as String, "transport": r["transport"] as String,
                 "revoked": (r["revoked_at"] as String?) != nil, "requests": r["reads"] as Int,
                 "last_seen": (r["last_seen"] as String?) ?? "", "grants": jsonObject(try engine.grants(principal: r["id"]))]
            }])
        default:
            send(context, .notFound, ["error": "unknown_endpoint"])
        }
    }
}

let group = MultiThreadedEventLoopGroup(numberOfThreads: 2)
let channel = try ServerBootstrap(group: group)
    .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
    .childChannelInitializer { ch in
        ch.pipeline.configureHTTPServerPipeline().flatMap { ch.pipeline.addHandler(Handler()) }
    }
    .bind(host: "127.0.0.1", port: port).wait()
print("nessie-guard running: http://127.0.0.1:\(port)  mode=\(mode.rawValue)  db=\(dbPath)")
try channel.closeFuture.wait()
