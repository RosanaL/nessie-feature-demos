import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// nessie-demo: plays "the nessie CLI in some agent's hands".
// Agent identity comes from NESSIE_AGENT_TOKEN (in the product, Nessie writes it into the agent's config when connecting it).

let env = ProcessInfo.processInfo.environment
let base = env["NESSIE_URL"] ?? "http://127.0.0.1:7777"
var args = Array(CommandLine.arguments.dropFirst())

func usage() -> Never {
    print("""
    Agent commands (need NESSIE_AGENT_TOKEN):
      nessie-demo whoami
      nessie-demo ls [<id>]
      nessie-demo grep <term>
      nessie-demo cat <id> [--reason "why the agent needs it"]
    Admin commands (need NESSIE_ADMIN_TOKEN; stands in for Nessie Settings):
      nessie-demo admin agents | log [--agent <id>] [--limit N] | pending
      nessie-demo admin approve <approval-id> [--always] | deny <approval-id> | revoke <agent-id>
    """)
    exit(2)
}

func call(_ path: String, _ items: [URLQueryItem] = [], token: String?, method: String = "GET",
          headers: [String: String] = [:]) -> (Int, Any?) {
    var c = URLComponents(string: base + path)!
    if !items.isEmpty { c.queryItems = items }
    var req = URLRequest(url: c.url!)
    req.httpMethod = method
    req.timeoutInterval = 120
    if let token { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
    for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
    let sem = DispatchSemaphore(value: 0)
    var out: (Int, Any?) = (0, nil)
    URLSession.shared.dataTask(with: req) { data, resp, err in
        if let err { print("Connection failed: \(err.localizedDescription) (is nessie-guard running?)"); exit(1) }
        out = ((resp as? HTTPURLResponse)?.statusCode ?? 0, data.flatMap { try? JSONSerialization.jsonObject(with: $0) })
        sem.signal()
    }.resume()
    sem.wait()
    return out
}

func show(_ r: (Int, Any?)) {
    let (status, obj) = r
    print("HTTP \(status)")
    if let obj, let d = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) {
        print(String(data: d, encoding: .utf8)!)
    }
    if status >= 400 { exit(3) }
}

func printLog(_ obj: Any?) {
    guard let entries = (obj as? [String: Any])?["entries"] as? [[String: Any]] else { return show((200, obj)) }
    print("Time                     Agent         Op      Target / query                           Result")
    print(String(repeating: "─", count: 110))
    for e in entries {
        let ts = (e["ts"] as? String ?? "").prefix(19)
        let nodes = (e["nodes"] as? [String]) ?? []
        var what = (e["query"] as? String).flatMap { $0.isEmpty ? nil : ($0.hasPrefix("📁") ? $0 : "\"\($0)\"") } ?? ""
        if !nodes.isEmpty { what += (what.isEmpty ? "" : " → ") + nodes.prefix(3).joined(separator: ", ") + (nodes.count > 3 ? " +\(nodes.count - 3) more" : "") }
        if what.count > 40 { what = String(what.prefix(39)) + "…" }
        var result = e["decision"] as? String ?? ""
        if let d = e["detail"] as? String, !d.isEmpty { result += " (\(d))" }
        func pad(_ s: String, _ w: Int) -> String {
            let width = s.unicodeScalars.reduce(0) { $0 + ($1.value > 0x2E80 ? 2 : 1) }
            return s + String(repeating: " ", count: max(1, w - width))
        }
        print(pad(String(ts), 25) + pad(e["agent"] as? String ?? "", 14) + pad(e["op"] as? String ?? "", 8) + pad(what, 42) + result)
    }
}

guard let cmd = args.first else { usage() }
args.removeFirst()

if cmd == "admin" {
    guard let admin = env["NESSIE_ADMIN_TOKEN"] else { print("NESSIE_ADMIN_TOKEN is not set"); exit(2) }
    guard let sub = args.first else { usage() }
    args.removeFirst()
    func opt(_ name: String) -> String? { args.firstIndex(of: name).map { args[$0 + 1] } }
    switch sub {
    case "agents": show(call("/admin/agents", token: admin))
    case "log":
        var items = [URLQueryItem(name: "limit", value: opt("--limit") ?? "50")]
        if let a = opt("--agent") { items.append(URLQueryItem(name: "agent", value: a)) }
        printLog(call("/admin/log", items, token: admin).1)
    case "pending": show(call("/admin/pending", token: admin))
    case "approve":
        guard let id = args.first else { usage() }
        show(call("/admin/approve", [URLQueryItem(name: "id", value: id),
                                     URLQueryItem(name: "always", value: args.contains("--always") ? "1" : "0")], token: admin, method: "POST"))
    case "deny":
        guard let id = args.first else { usage() }
        show(call("/admin/deny", [URLQueryItem(name: "id", value: id)], token: admin, method: "POST"))
    case "revoke":
        guard let id = args.first else { usage() }
        show(call("/admin/revoke", [URLQueryItem(name: "agent", value: id)], token: admin, method: "POST"))
    default: usage()
    }
    exit(0)
}

guard let token = env["NESSIE_AGENT_TOKEN"] else { print("NESSIE_AGENT_TOKEN is not set"); exit(2) }
var headers: [String: String] = [:]
if let s = env["NESSIE_AGENT_SESSION"] { headers["X-Agent-Session"] = s }

switch cmd {
case "whoami": show(call("/v1/whoami", token: token, headers: headers))
case "ls": show(call("/v1/ls", args.first.map { [URLQueryItem(name: "id", value: $0)] } ?? [], token: token, headers: headers))
case "grep":
    guard let q = args.first else { usage() }
    show(call("/v1/grep", [URLQueryItem(name: "q", value: q)], token: token, headers: headers))
case "cat":
    guard let id = args.first else { usage() }
    var items = [URLQueryItem(name: "id", value: id)]
    if let i = args.firstIndex(of: "--reason") { items.append(URLQueryItem(name: "reason", value: args[i + 1])) }
    show(call("/v1/cat", items, token: token, headers: headers))
default: usage()
}
