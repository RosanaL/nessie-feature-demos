# Nessie feature demos

Two feature prototypes for [Nessie](https://nessielabs.com): per-agent access scopes with an access log, and a measure of how many tokens Nessie saves coding agents. Clickable UI mockup of both: https://claude.ai/artifact/6NXmH4hSyXE7soujckiHY4

Independent prototypes by Rosana Liu; not affiliated with Nessie Labs.

Two standalone Swift packages that use only dependencies Nessie.app already ships:

| Existing Nessie component | Used in the demos for |
|---|---|
| GRDB (local SQLite) | New tables: agent identities, grants, approvals, access log; derived token-savings table |
| swift-nio (NIOPosix ships in the app) | Stand-in for the app's local server that the CLI talks to (the real app uses GCDWebServer / Nera gRPC; swapping is straightforward) |
| swift-crypto | Agent tokens stored as SHA-256 only |
| `nessie` CLI + SessionStart hook | The client plays the agent; the savings pipeline uses the hook for a randomized holdout |
| Signals (CEL computed properties) | Sensitivity rules follow the same idea: tag nodes by rule and backfill |

Requires the Xcode command line tools / Swift 5.9+. The first build fetches dependencies and takes a few minutes.

## 1. `agent-guard/`: per-agent scopes + access log

```bash
cd agent-guard
./demo.sh            # enforce mode: the full walkthrough (scope filtering, exclusions, approve/deny, revoke, log)
./demo.sh log-only   # log-only mode: rollout phase 1, blocks nothing, marks would_deny / would_filter in the log
```

To explore by hand:

```bash
swift build -c release
.build/release/nessie-guard --reset          # terminal A: start the server, writes tokens.env
source tokens.env                             # terminal B
NESSIE_AGENT_TOKEN=$TOKEN_CODEX .build/release/nessie-demo grep Orbit
NESSIE_AGENT_TOKEN=$TOKEN_CLAUDE_CODE .build/release/nessie-demo cat 20000000-0000-4000-8000-000000000006 --reason "Checking launch-day plans"
# terminal A shows an approval request; in terminal B:
.build/release/nessie-demo admin approve <id> [--always]
.build/release/nessie-demo admin log
```

**Design**
- Each agent gets its own token, which is its identity. On the remote MCP side that maps to an OAuth client or API key.
- `agent_grant` has the same shape as today's person/team share grants (source root + exclusions), plus one `sensitive_policy`: never / ask / always.
- Rule: what an agent sees = what the user can see ∩ what this agent is granted. Scope filtering happens in SQL, so out-of-scope nodes never surface, not even titles or counts.
- Sensitive nodes show up in search as IDs only. Reading one needs approval (Allow once / Always allow / Deny); no answer before the timeout returns `requires_user_approval`.
- `access_log` records which agent, which session, what it read, the outcome, and bytes returned.

**In the real Nessie:** put the same check in front of every local-server endpoint; replace the terminal prompt with a SwiftUI menu-bar popover; add an "agent" audience type to server-side share grants; document the two new error codes in SKILL.md and add `nessie whoami`.

## 2. `token-savings/`: how many tokens Nessie saved

```bash
cd token-savings
swift build -c release
B=.build/release/tokensaver
$B sample ./sample                       # no real data yet? generate simulated sessions
$B ingest --claude ./sample              # parse → savings.sqlite
$B report --json report.json             # summary + 95% interval
$B sessions                              # per-session detail

# your real data (defaults to ~/.claude/projects and ~/.codex/sessions)
$B ingest --db real.sqlite && $B report --db real.sqlite
```

**Pipeline**

```
Claude Code / Codex JSONL
  → parse (dedupe by message.id; split Codex input into uncached input + cache read)
  → classify each tool call: explore / edit / Nessie / other
  → orientation cost per session = tokens before the first code edit
      + cache-read tokens from re-reading what was pulled in, on every later turn
  → GRDB derived table session_metrics (idempotent, safe to re-ingest)
  → baseline = median over same-repo sessions without Nessie; saved = baseline − actual
  → 2,000 bootstrap resamples → 95% interval → terminal report + JSON
```

**Being honest about it**
- In the `sample` data, "using Nessie means less exploration" is an effect I built in. The savings percentage from simulated data is meaningless; it only shows the pipeline runs. Use your own data for real numbers.
- Real data is still observational: what kinds of tasks people use Nessie on skews the result. For a causal number, have `check-in --hook` randomly skip Nessie context in ~10% of sessions and compare the two groups. Nessie owns that hook, so it can run this experiment directly.
- The Codex parser is based on my reading of its log format; check it against your own files.

**In the real Nessie:** Nessie already computes token usage at import (`nessie analytics`). Compute these metrics as derived columns at import time, then add a `nessie analytics savings` command and a dashboard card.
