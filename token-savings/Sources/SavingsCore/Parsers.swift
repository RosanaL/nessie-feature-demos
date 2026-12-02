import Foundation

/// Claude Code: ~/.claude/projects/<project>/<session>.jsonl
/// Note: one assistant message is split across several lines (one per content block), each repeating usage.
/// Deduplicate by message.id or tokens get counted several times over.
public enum ClaudeCodeParser {
    public static func parse(file: URL) -> ParsedSession? {
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return nil }
        var s = ParsedSession(id: file.deletingPathExtension().lastPathComponent, provider: "claude_code",
                              repo: "", startedAt: "")
        var turnIndex: [String: Int] = [:]                   // message.id -> index into turns
        var callIndex: [String: (Int, Int)] = [:]            // tool_use_id -> (turn, call)
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            let lower = line.lowercased()
            if lower.contains("nessie check-in") || (lower.contains("hookspecificoutput") && lower.contains("nessie")) {
                s.nessieCheckIn = true
            }
            guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { continue }
            if s.repo.isEmpty, let cwd = obj["cwd"] as? String { s.repo = cwd }
            if s.startedAt.isEmpty, let ts = obj["timestamp"] as? String { s.startedAt = ts }
            // Don't key on sessionId: Claude Code writes subagent transcripts to separate files that share the parent's sessionId,
            // so keying on it makes them overwrite each other. Key on the file name instead: one row per file.
            let type = obj["type"] as? String
            guard let msg = obj["message"] as? [String: Any] else { continue }

            if type == "assistant" {
                let mid = (msg["id"] as? String) ?? UUID().uuidString
                let t: Int
                if let existing = turnIndex[mid] { t = existing } else {
                    s.turns.append(Turn()); t = s.turns.count - 1; turnIndex[mid] = t
                }
                if let u = msg["usage"] as? [String: Any] {   // take the max across lines of the same message
                    s.turns[t].input = max(s.turns[t].input, u["input_tokens"] as? Int ?? 0)
                    s.turns[t].cacheWrite = max(s.turns[t].cacheWrite, u["cache_creation_input_tokens"] as? Int ?? 0)
                    s.turns[t].cacheRead = max(s.turns[t].cacheRead, u["cache_read_input_tokens"] as? Int ?? 0)
                    s.turns[t].output = max(s.turns[t].output, u["output_tokens"] as? Int ?? 0)
                }
                for block in (msg["content"] as? [[String: Any]]) ?? [] where block["type"] as? String == "tool_use" {
                    let name = block["name"] as? String ?? "?"
                    let cmd = (block["input"] as? [String: Any])?["command"] as? String
                    let id = block["id"] as? String ?? UUID().uuidString
                    if callIndex[id] != nil { continue }
                    s.turns[t].calls.append(ToolCall(name: name, category: Classify.tool(name: name, command: cmd)))
                    callIndex[id] = (t, s.turns[t].calls.count - 1)
                }
            } else if type == "user", let blocks = msg["content"] as? [[String: Any]] {
                for b in blocks where b["type"] as? String == "tool_result" {
                    guard let id = b["tool_use_id"] as? String, let (t, c) = callIndex[id] else { continue }
                    var text = ""
                    if let str = b["content"] as? String { text = str }
                    else if let arr = b["content"] as? [[String: Any]] { text = arr.compactMap { $0["text"] as? String }.joined() }
                    s.turns[t].calls[c].resultTokens = estimateTokens(text)
                }
            }
        }
        return s.turns.isEmpty ? nil : s
    }
}

/// Codex: ~/.codex/sessions/YYYY/MM/DD/rollout-*.jsonl (best effort; the format may change between versions, check against your own files)
/// Each token_count event closes a turn. Codex input_tokens includes cached tokens; we split it into uncached input + cache read.
public enum CodexParser {
    public static func parse(file: URL) -> ParsedSession? {
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return nil }
        var s = ParsedSession(id: file.deletingPathExtension().lastPathComponent, provider: "codex", repo: "", startedAt: "")
        var pending: [ToolCall] = [], callIndex: [String: Int] = [:]
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            if line.lowercased().contains("nessie check-in") { s.nessieCheckIn = true }
            guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let p = obj["payload"] as? [String: Any] else { continue }
            if s.startedAt.isEmpty, let ts = obj["timestamp"] as? String { s.startedAt = ts }
            switch (obj["type"] as? String, p["type"] as? String) {
            case ("session_meta", _):
                if let id = p["id"] as? String { s.id = id }
                if let cwd = p["cwd"] as? String { s.repo = cwd }
            case ("turn_context", _):
                if s.repo.isEmpty, let cwd = p["cwd"] as? String { s.repo = cwd }
            case ("response_item", "function_call"?), ("response_item", "custom_tool_call"?):
                let name = p["name"] as? String ?? "?"
                var cmd: String? = nil
                if let a = p["arguments"] as? String, let d = try? JSONSerialization.jsonObject(with: Data(a.utf8)) as? [String: Any] {
                    if let arr = d["command"] as? [String] { cmd = arr.last } else { cmd = d["command"] as? String }
                }
                pending.append(ToolCall(name: name, category: Classify.tool(name: name, command: cmd)))
                if let cid = p["call_id"] as? String { callIndex[cid] = pending.count - 1 }
            case ("response_item", "function_call_output"?), ("response_item", "custom_tool_call_output"?):
                if let cid = p["call_id"] as? String, let i = callIndex[cid] {
                    let out = (p["output"] as? String) ?? ""
                    pending[i].resultTokens = estimateTokens(out)
                }
            case ("event_msg", "token_count"?):
                guard let u = (p["info"] as? [String: Any])?["last_token_usage"] as? [String: Any] else { continue }
                let input = u["input_tokens"] as? Int ?? 0, cached = u["cached_input_tokens"] as? Int ?? 0
                var t = Turn()
                t.input = max(0, input - cached); t.cacheRead = cached
                t.output = (u["output_tokens"] as? Int ?? 0)
                t.calls = pending; pending = []; callIndex = [:]
                s.turns.append(t)
            default: break
            }
        }
        return s.turns.isEmpty ? nil : s
    }
}

public enum Discover {
    public static func jsonlFiles(under dir: URL) -> [URL] {
        guard let e = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil) else { return [] }
        return e.compactMap { $0 as? URL }.filter { $0.pathExtension == "jsonl" }.sorted { $0.path < $1.path }
    }
}
