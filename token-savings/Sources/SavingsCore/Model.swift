import Foundation

/// Unified session model after parsing (Claude Code and Codex both map to this)
public struct ToolCall {
    public enum Category: String { case explore, edit, nessie, other }
    public var name: String
    public var category: Category
    public var resultTokens: Int = 0
}

public struct Turn {          // one model call = one turn
    public var input = 0, cacheWrite = 0, cacheRead = 0, output = 0
    public var calls: [ToolCall] = []
    public var total: Int { input + cacheWrite + cacheRead + output }
}

public struct ParsedSession {
    public var id: String
    public var provider: String
    public var repo: String
    public var startedAt: String
    public var turns: [Turn] = []
    public var nessieCheckIn = false   // the SessionStart hook injected Nessie context
}

public struct Prices {        // USD per million tokens. Defaults are examples only; set them for your model
    public var input = 3.0, cacheWrite = 3.75, cacheRead = 0.30, output = 15.0
    public init() {}
    public func cost(_ t: Turn) -> Double {
        (Double(t.input) * input + Double(t.cacheWrite) * cacheWrite + Double(t.cacheRead) * cacheRead + Double(t.output) * output) / 1e6
    }
}

/// Rough token estimate: ~4 chars/token for ASCII, ~1.5 chars/token for CJK and similar
func estimateTokens(_ s: String) -> Int {
    var ascii = 0, other = 0
    for u in s.unicodeScalars { if u.isASCII { ascii += 1 } else { other += 1 } }
    return ascii / 4 + Int(Double(other) / 1.5)
}

enum Classify {
    static let exploreTools: Set<String> = ["Read", "Grep", "Glob", "LS", "WebFetch", "WebSearch", "Task", "Agent", "NotebookRead"]
    static let editTools: Set<String> = ["Edit", "Write", "MultiEdit", "NotebookEdit", "apply_patch"]
    static let exploreCommands: Set<String> = ["ls", "cat", "grep", "rg", "find", "fd", "head", "tail", "tree", "wc", "less", "bat"]

    static func tool(name: String, command: String?) -> ToolCall.Category {
        if name.hasPrefix("mcp__nessie") || name.lowercased().contains("nessie") { return .nessie }
        if editTools.contains(name) { return .edit }
        if exploreTools.contains(name) { return .explore }
        if let cmd = command { return shell(cmd) }
        return .other
    }

    static func shell(_ cmd: String) -> ToolCall.Category {
        let c = cmd.trimmingCharacters(in: .whitespaces)
        // Also matches full-path calls, e.g. /Applications/Nessie.app/Contents/MacOS/nessie-cli grep ...
        if c.range(of: #"(^|[\s;&|(/])nessie(-cli)?(\s|$)"#, options: .regularExpression) != nil { return .nessie }
        if c.contains("apply_patch") { return .edit }
        let first = c.split(separator: " ").first.map(String.init) ?? ""
        if exploreCommands.contains(first) { return .explore }
        if first == "sed", c.contains(" -n") { return .explore }
        if first == "git", let sub = c.split(separator: " ").dropFirst().first,
           ["log", "show", "diff", "blame", "grep", "status"].contains(String(sub)) { return .explore }
        return .other
    }
}
