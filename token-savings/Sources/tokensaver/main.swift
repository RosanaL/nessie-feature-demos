import Foundation
import SavingsCore

setvbuf(stdout, nil, _IOLBF, 0)
let home = FileManager.default.homeDirectoryForCurrentUser
var args = Array(CommandLine.arguments.dropFirst())

func usage() -> Never {
    print("""
    tokensaver — how many tokens Nessie saved your coding agents

      tokensaver sample <dir> [--seed N]           generate simulated Claude Code sessions
      tokensaver ingest [--db savings.sqlite] [--claude <dir>]... [--codex <dir>]...
                    [--price input=3,cache_write=3.75,cache_read=0.3,output=15]   (USD per million tokens, applied at ingest)
                    with no dirs, reads ~/.claude/projects and ~/.codex/sessions
      tokensaver report [--db savings.sqlite] [--json report.json] [--since 2026-11-01]
      tokensaver sessions [--db savings.sqlite] [--limit 20]   per-session detail
    """)
    exit(2)
}
func opt(_ name: String) -> String? { args.firstIndex(of: name).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } }
func opts(_ name: String) -> [String] { args.indices.filter { args[$0] == name && $0 + 1 < args.count }.map { args[$0 + 1] } }
func fmt(_ n: Int) -> String { let f = NumberFormatter(); f.numberStyle = .decimal; return f.string(from: NSNumber(value: n))! }
func human(_ n: Double) -> String { abs(n) >= 1e6 ? String(format: "%.2fM", n / 1e6) : abs(n) >= 1e3 ? String(format: "%.1fK", n / 1e3) : String(format: "%.0f", n) }

var prices = Prices()
if let p = opt("--price") {
    for kv in p.split(separator: ",") {
        let parts = kv.split(separator: "="); guard parts.count == 2, let v = Double(parts[1]) else { continue }
        switch parts[0] { case "input": prices.input = v; case "cache_write": prices.cacheWrite = v
                          case "cache_read": prices.cacheRead = v; case "output": prices.output = v; default: break }
    }
}

guard let cmd = args.first else { usage() }
let dbPath = opt("--db") ?? "savings.sqlite"

switch cmd {
case "sample":
    guard args.count > 1 else { usage() }
    let n = try SampleGenerator.write(to: URL(fileURLWithPath: args[1]), seed: UInt64(opt("--seed") ?? "7") ?? 7)
    print("Generated \(n) simulated sessions → \(args[1])")

case "ingest":
    let store = try SavingsStore(path: dbPath)
    var claudeDirs = opts("--claude"), codexDirs = opts("--codex")
    if claudeDirs.isEmpty && codexDirs.isEmpty {
        claudeDirs = [home.appendingPathComponent(".claude/projects").path]
        codexDirs = [home.appendingPathComponent(".codex/sessions").path]
    }
    var ok = 0, skipped = 0
    for (dirs, parse) in [(claudeDirs, ClaudeCodeParser.parse), (codexDirs, CodexParser.parse)] as [([String], (URL) -> ParsedSession?)] {
        for d in dirs {
            let files = Discover.jsonlFiles(under: URL(fileURLWithPath: d))
            for f in files {
                if let s = parse(f) { try store.upsert(Metrics.compute(s, prices: prices), file: f.path); ok += 1 } else { skipped += 1 }
            }
            print("  \(d): \(files.count) files")
        }
    }
    print("Ingested \(ok) sessions, skipped \(skipped) (empty or no model calls) → \(dbPath)")

case "report":
    let store = try SavingsStore(path: dbPath)
    let rows = try store.load(since: opt("--since"))
    let r = Estimator.run(rows)
    if let path = opt("--json") {
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try enc.encode(r).write(to: URL(fileURLWithPath: path))
    }
    print("""

    ══ Tokens saved by Nessie ═══════════════════════════════════════
    Sessions: \(r.sessionsIngested) ingested, \(r.sessionsCompared) compared (\(r.nessieSessions) with Nessie, \(r.baselineSessions) without)

      Estimated saved   \(human(Double(r.tokensSaved))) tokens   (95% interval \(human(r.tokensSaved95.low)) – \(human(r.tokensSaved95.high)))
      Cost saved        $\(String(format: "%.2f", r.costSavedUSD))           (95% interval $\(String(format: "%.2f", r.costSaved95.low)) – $\(String(format: "%.2f", r.costSaved95.high)))
      Per session       median \(human(Double(r.perNessieSessionMedianTokensSaved))) tokens saved
      Orientation cost  down \(String(format: "%.0f", r.orientationReductionPct))%

    By repo:
    """)
    print("  repo                      Nessie/base   base median  Nessie median  explore calls     saved")
    for g in r.byRepo {
        let name = (g.repo as NSString).lastPathComponent
        print("  " + name.padding(toLength: 26, withPad: " ", startingAt: 0)
              + "\(g.nessieSessions)/\(g.baselineSessions)\(g.baselineSource == "global" ? "*" : " ")".padding(toLength: 14, withPad: " ", startingAt: 0)
              + human(Double(g.baselineMedianTokens)).padding(toLength: 13, withPad: " ", startingAt: 0)
              + human(Double(g.nessieMedianTokens)).padding(toLength: 15, withPad: " ", startingAt: 0)
              + String(format: "%.0f → %.0f", g.medianExploreCallsWithout, g.medianExploreCallsWith).padding(toLength: 18, withPad: " ", startingAt: 0)
              + human(Double(g.tokensSaved)))
    }
    if r.byRepo.contains(where: { $0.baselineSource == "global" }) { print("  * fewer than 3 baseline sessions in this repo; global baseline used") }
    print("\nMethod:"); r.method.forEach { print("  · \($0)") }
    print("Caveats:"); r.caveats.forEach { print("  · \($0)") }
    if let p = opt("--json") { print("\nJSON written to \(p)") }

case "sessions":
    let store = try SavingsStore(path: dbPath)
    let rows = try store.load(since: nil).filter(\.hasEdit)
    print("session     repo              Nessie  turns first edit  expl  orientation   carry       total")
    for s in rows.prefix(Int(opt("--limit") ?? "20") ?? 20) {
        print(String(s.id.prefix(10)).padding(toLength: 12, withPad: " ", startingAt: 0)
              + (s.repo as NSString).lastPathComponent.padding(toLength: 18, withPad: " ", startingAt: 0)
              + (s.usedNessie ? "✓" : "·").padding(toLength: 8, withPad: " ", startingAt: 0)
              + "\(s.turns)".padding(toLength: 6, withPad: " ", startingAt: 0)
              + "turn \((s.firstEditTurn ?? 0) + 1)".padding(toLength: 10, withPad: " ", startingAt: 0)
              + "\(s.exploreCalls)".padding(toLength: 6, withPad: " ", startingAt: 0)
              + human(Double(s.orientationTokens)).padding(toLength: 14, withPad: " ", startingAt: 0)
              + human(Double(s.carryTokens)).padding(toLength: 12, withPad: " ", startingAt: 0)
              + human(Double(s.attributableTokens)))
    }

default: usage()
}
