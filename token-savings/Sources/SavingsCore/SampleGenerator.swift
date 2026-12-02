import Foundation

/// Generates simulated sessions in Claude Code's JSONL format, to run the pipeline without real data.
/// Deliberately reproduces a real-log quirk: one assistant message split over several lines that repeat usage.
public enum SampleGenerator {
    public static func write(to dir: URL, seed: UInt64 = 7) throws -> Int {
        var rng = SplitMix64(state: seed)
        func r(_ a: Int, _ b: Int) -> Int { Int.random(in: a...b, using: &rng) }
        func normal(_ mean: Double, _ sd: Double) -> Double {   // Box–Muller
            let u1 = max(1e-9, Double.random(in: 0..<1, using: &rng)), u2 = Double.random(in: 0..<1, using: &rng)
            return mean + sd * sqrt(-2 * log(u1)) * cos(2 * .pi * u2)
        }
        let repos = ["/Users/demo/code/orbit-web", "/Users/demo/code/orbit-api", "/Users/demo/code/infra-scripts"]
        let enc = JSONSerialization.self
        var written = 0
        let base = ISO8601DateFormatter().date(from: "2026-11-01T09:00:00Z")!

        for (ri, repo) in repos.enumerated() {
            let folder = dir.appendingPathComponent("-Users-demo-code-" + (repo as NSString).lastPathComponent)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let count = ri == 2 ? 6 : 16
            for i in 0..<count {
                let sid = String(format: "%08x-0000-4000-8000-%012x", ri * 1000 + i, i)
                let useNessie = Double.random(in: 0..<1, using: &rng) < (ri == 2 ? 0.5 : 0.4)
                let qaOnly = i % 9 == 8                           // a few Q&A-only sessions (no edits)
                let difficulty = max(0.5, normal(1.0, 0.3))       // task difficulty drawn from the same distribution for both groups
                var lines: [[String: Any]] = []
                var ts = base.addingTimeInterval(Double(ri * 86400 * 3 + i * 7200))
                func stamp() -> String { ts.addTimeInterval(Double(r(5, 40))); return ISO8601DateFormatter().string(from: ts) }
                func common(_ type: String) -> [String: Any] {
                    ["type": type, "sessionId": sid, "cwd": repo, "timestamp": stamp(), "isSidechain": false]
                }
                var context = 17_500                              // system prompt + tool definitions
                var cached = 0
                var pendingNew = 0
                if useNessie {                                    // SessionStart hook injects Nessie check-in
                    var h = common("system")
                    h["content"] = "SessionStart hook additionalContext: Nessie check-in — profile + recent activity"
                    lines.append(h); context += 1_400
                }
                var u = common("user"); u["message"] = ["role": "user", "content": "Please fix the pagination logic in \((repo as NSString).lastPathComponent)"]
                lines.append(u); context += 60

                // plan: orient → edit → wrap up
                var plan: [(String, String?, Int)] = []           // (tool, command, result tokens)
                if useNessie {
                    plan.append(("Bash", "nessie grep \"pagination decision\" --type coding", r(900, 2_000)))
                    if r(0, 1) == 1 { plan.append(("Bash", "nessie cat 7f3e...", r(600, 1_500))) }
                }
                let explores = max(useNessie ? 0 : 2, Int((useNessie ? normal(3, 1.5) : normal(8, 3)) * difficulty))
                let exploreTools = [("Read", nil as String?), ("Grep", nil), ("Glob", nil), ("Bash", "rg -n cursor src/"), ("Bash", "git log --oneline -20")]
                for _ in 0..<explores { let t = exploreTools[r(0, exploreTools.count - 1)]; plan.append((t.0, t.1, r(500, 3_200))) }
                if !qaOnly {
                    for _ in 0..<r(2, 4) { plan.append(("Edit", nil, r(80, 300))) }
                    for _ in 0..<Int(Double(r(3, 7)) * difficulty) {
                        plan.append(r(0, 2) == 0 ? ("Bash", "npm test", r(400, 1_800)) : ("Edit", nil, r(80, 300)))
                    }
                }

                for (k, step) in plan.enumerated() {
                    let mid = "msg_\(sid.prefix(8))_\(k)"
                    let out = r(60, 450)
                    let usage: [String: Any] = ["input_tokens": r(3, 9), "cache_creation_input_tokens": context - cached + pendingNew,
                                                "cache_read_input_tokens": cached, "output_tokens": out]
                    cached = context + pendingNew; context += pendingNew + out; pendingNew = 0
                    let toolId = "toolu_\(sid.prefix(8))_\(k)"
                    var input: [String: Any] = [:]
                    if let c = step.1 { input["command"] = c } else { input["file_path"] = "\(repo)/src/file\(k).ts" }
                    // two lines: text block + tool block, usage repeated (as in real logs)
                    for block in [["type": "text", "text": "Let me look at the relevant code first."],
                                  ["type": "tool_use", "id": toolId, "name": step.0, "input": input] as [String: Any]] {
                        var a = common("assistant")
                        a["message"] = ["id": mid, "role": "assistant", "model": "claude-demo", "content": [block], "usage": usage]
                        lines.append(a)
                    }
                    var res = common("user")
                    res["message"] = ["role": "user", "content": [["type": "tool_result", "tool_use_id": toolId,
                                      "content": String(repeating: "code ", count: step.2 * 4 / 5)]]]
                    lines.append(res)
                    pendingNew = step.2
                }
                let data = lines.compactMap { try? enc.data(withJSONObject: $0) }
                    .map { String(data: $0, encoding: .utf8)! }.joined(separator: "\n")
                try data.write(to: folder.appendingPathComponent("\(sid).jsonl"), atomically: true, encoding: .utf8)
                written += 1
            }
        }
        return written
    }
}
