#!/usr/bin/env bash
# One-shot demo: per-agent scopes + access log with nessie-guard
# Usage: ./demo.sh            (enforce mode)
#        ./demo.sh log-only   (log only, block nothing: rollout phase 1)
set -euo pipefail
cd "$(dirname "$0")"
MODE="${1:-enforce}"
swift build -c release >/dev/null
BIN=.build/release
WORK=$(mktemp -d); trap 'kill $SERVER 2>/dev/null || true; rm -rf "$WORK"' EXIT
(cd "$WORK" && exec "$OLDPWD/$BIN/nessie-guard" --mode "$MODE" --approval-timeout 15 --reset > server.log 2>&1) &
SERVER=$!
disown $SERVER 2>/dev/null || true   # no "Terminated" message when the server is stopped at exit
for _ in $(seq 1 50); do [ -f "$WORK/tokens.env" ] && grep -q running "$WORK/server.log" 2>/dev/null && break; sleep 0.1; done
source "$WORK/tokens.env"
D="$BIN/nessie-demo"
step() { printf '\n\033[1;36m▶ %s\033[0m\n' "$1"; }
as() { local who=$1; shift; NESSIE_AGENT_TOKEN=$(eval echo "\$TOKEN_$who") NESSIE_AGENT_SESSION="$who-session-1" "$D" "$@" || true; }

IM_MIA=20000000-0000-4000-8000-000000000006
CC_BUDGET=20000000-0000-4000-8000-000000000003
CTX_HEALTH=20000000-0000-4000-8000-000000000010

if [ "$MODE" = log-only ]; then
  printf '\n\033[1;33m※ Log-only mode (rollout phase 1): every request below is allowed, nothing changes for users;\n  requests enforcement would have stopped are marked would_deny / would_filter / would_ask in the log at the end.\033[0m\n'
fi

step "Codex checks its own scope (whoami)"
as CODEX whoami

step "Codex searches \"Orbit\": only coding sessions and non-sensitive contexts; iMessage, email and the private script are filtered out in SQL"
as CODEX grep Orbit

step "Claude Code runs the same search: iMessage is in its scope but sensitive, so only IDs show; title and body need approval"
as CLAUDE_CODE grep Orbit

step "Codex reads an iMessage ID directly (say it saw the ID elsewhere) → out_of_agent_scope, no title returned"
as CODEX cat "$IM_MIA"

step "Codex reads the excluded private project → also refused"
as CODEX cat "$CC_BUDGET"

if [ "$MODE" = enforce ]; then
  step "Claude Code reads the chat with Mia → approval request (shown in the server terminal); here you click \"Allow once\""
  ( sleep 1.5; PID=$(NESSIE_ADMIN_TOKEN=$NESSIE_ADMIN_TOKEN "$D" admin pending | grep '"id"' | head -1 | sed 's/.*: "\(.*\)".*/\1/');
    echo "   [You clicked in Nessie: Allow once → $PID]"; "$D" admin approve "$PID" >/dev/null ) & APPROVER=$!
  as CLAUDE_CODE cat "$IM_MIA" --reason "User asked about plans for Orbit launch day"
  wait $APPROVER
  sed -n '/Approval request/,/No answer within/p' "$WORK/server.log" | sed 's/^/   server │ /'

  step "Claude Code reads the health context → you click \"Deny\""
  ( sleep 1.5; PID=$("$D" admin pending | grep '"id"' | head -1 | sed 's/.*: "\(.*\)".*/\1/');
    echo "   [You clicked in Nessie: Deny → $PID]"; "$D" admin deny "$PID" >/dev/null ) & APPROVER=$!
  as CLAUDE_CODE cat "$CTX_HEALTH" --reason "Compiling this week's to-dos"
  wait $APPROVER
fi

step "Grok Bot (remote MCP) sees non-sensitive contexts only"
as GROK_BOT ls 10000000-0000-4000-8000-000000000006
as GROK_BOT ls 10000000-0000-4000-8000-000000000004

step "You revoke Codex in Settings → its token stops working immediately"
"$D" admin revoke codex
as CODEX whoami

step "Access log (Settings → Agent Access → Activity)"
"$D" admin log --limit 40
