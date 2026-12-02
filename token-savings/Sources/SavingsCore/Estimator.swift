import Foundation

/// Savings estimate: within a repo, the median orientation cost of sessions without Nessie is the baseline;
/// for each session with Nessie, saved = baseline − actual (can be negative; reported as is).
/// A bootstrap gives the 95% interval.
public struct RepoResult: Codable {
    public let repo: String
    public let nessieSessions: Int
    public let baselineSessions: Int
    public let baselineSource: String          // repo / global (global when the repo has fewer than 3 baseline sessions)
    public let baselineMedianTokens: Int
    public let nessieMedianTokens: Int
    public let tokensSaved: Int
    public let costSavedUSD: Double
    public let medianExploreCallsWithout: Double
    public let medianExploreCallsWith: Double
}

public struct Report: Codable {
    public struct Interval: Codable { public let low: Double; public let high: Double }
    public let generatedAt: String
    public let sessionsIngested: Int
    public let sessionsCompared: Int
    public let nessieSessions: Int
    public let baselineSessions: Int
    public let tokensSaved: Int
    public let tokensSaved95: Interval
    public let costSavedUSD: Double
    public let costSaved95: Interval
    public let perNessieSessionMedianTokensSaved: Int
    public let orientationReductionPct: Double
    public let byRepo: [RepoResult]
    public let method: [String]
    public let caveats: [String]
}

struct SplitMix64: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
}

func median(_ xs: [Double]) -> Double {
    guard !xs.isEmpty else { return 0 }
    let s = xs.sorted(), n = s.count
    return n % 2 == 1 ? s[n / 2] : (s[n / 2 - 1] + s[n / 2]) / 2
}

func percentile(_ xs: [Double], _ p: Double) -> Double {
    let s = xs.sorted()
    return s[min(s.count - 1, max(0, Int((Double(s.count - 1) * p).rounded())))]
}

public enum Estimator {
    public static func run(_ all: [SessionMetrics], iterations: Int = 2000, seed: UInt64 = 42) -> Report {
        let comparable = all.filter(\.hasEdit)
        let globalBase = comparable.filter { !$0.usedNessie }
        var rng = SplitMix64(state: seed)

        struct Group { let repo: String; let with: [SessionMetrics]; let base: [SessionMetrics]; let source: String }
        let groups: [Group] = Dictionary(grouping: comparable, by: \.repo).compactMap { repo, ss in
            let with = ss.filter(\.usedNessie)
            guard !with.isEmpty else { return nil }
            let base = ss.filter { !$0.usedNessie }
            return base.count >= 3 ? Group(repo: repo, with: with, base: base, source: "repo")
                                   : Group(repo: repo, with: with, base: globalBase, source: "global")
        }.filter { !$0.base.isEmpty }.sorted { $0.repo < $1.repo }

        func saved(_ g: Group, with: [SessionMetrics], base: [SessionMetrics]) -> (Double, Double) {
            let bt = median(base.map { Double($0.attributableTokens) })
            let bc = median(base.map(\.attributableCost))
            return (with.map { bt - Double($0.attributableTokens) }.reduce(0, +),
                    with.map { bc - $0.attributableCost }.reduce(0, +))
        }

        var repoResults: [RepoResult] = []
        var totalT = 0.0, totalC = 0.0, perSession: [Double] = []
        for g in groups {
            let (t, c) = saved(g, with: g.with, base: g.base)
            totalT += t; totalC += c
            let bt = median(g.base.map { Double($0.attributableTokens) })
            perSession += g.with.map { bt - Double($0.attributableTokens) }
            repoResults.append(RepoResult(
                repo: g.repo, nessieSessions: g.with.count, baselineSessions: g.base.count, baselineSource: g.source,
                baselineMedianTokens: Int(bt), nessieMedianTokens: Int(median(g.with.map { Double($0.attributableTokens) })),
                tokensSaved: Int(t), costSavedUSD: c,
                medianExploreCallsWithout: median(g.base.map { Double($0.exploreCalls) }),
                medianExploreCallsWith: median(g.with.map { Double($0.exploreCalls) })))
        }

        // bootstrap: each round resamples both groups per repo with replacement and recomputes total savings
        var bootT: [Double] = [], bootC: [Double] = []
        if !groups.isEmpty {
            for _ in 0..<iterations {
                var t = 0.0, c = 0.0
                for g in groups {
                    let w = (0..<g.with.count).map { _ in g.with.randomElement(using: &rng)! }
                    let b = (0..<g.base.count).map { _ in g.base.randomElement(using: &rng)! }
                    let (dt, dc) = saved(g, with: w, base: b)
                    t += dt; c += dc
                }
                bootT.append(t); bootC.append(c)
            }
        }
        let nessieAll = groups.flatMap(\.with)
        let baseMedianOverall = median(groups.flatMap { g in g.with.map { _ in median(g.base.map { Double($0.attributableTokens) }) } })
        let withMedianOverall = median(nessieAll.map { Double($0.attributableTokens) })

        return Report(
            generatedAt: ISO8601DateFormatter().string(from: Date()),
            sessionsIngested: all.count, sessionsCompared: comparable.count,
            nessieSessions: comparable.filter(\.usedNessie).count, baselineSessions: comparable.count - comparable.filter(\.usedNessie).count,
            tokensSaved: Int(totalT),
            tokensSaved95: .init(low: bootT.isEmpty ? 0 : percentile(bootT, 0.025), high: bootT.isEmpty ? 0 : percentile(bootT, 0.975)),
            costSavedUSD: totalC,
            costSaved95: .init(low: bootC.isEmpty ? 0 : percentile(bootC, 0.025), high: bootC.isEmpty ? 0 : percentile(bootC, 0.975)),
            perNessieSessionMedianTokensSaved: Int(median(perSession)),
            orientationReductionPct: baseMedianOverall > 0 ? (1 - withMedianOverall / baseMedianOverall) * 100 : 0,
            byRepo: repoResults,
            method: [
                "Orientation cost = tokens of every turn before the first code edit + cache-read tokens from re-reading those tool results on every later turn",
                "Baseline = median over sessions in the same repo that did not use Nessie; global baseline when a repo has fewer than 3",
                "Saved = Σ(baseline − actual for sessions that used Nessie); what Nessie itself returned is part of actual, so this is net",
                "95% interval from \(iterations) bootstrap resamples",
                "Sessions with no code edits (Q&A only) are excluded from the comparison",
            ],
            caveats: [
                "Observational, not an experiment: if people reach for Nessie on easier or familiar tasks, savings are over- or understated",
                "For a causal number: have the SessionStart hook randomly skip Nessie context in ~10% of sessions (a holdout) and compare",
                "Tool-result tokens are estimated from character counts; per-turn tokens are the real usage from the logs",
            ])
    }
}
