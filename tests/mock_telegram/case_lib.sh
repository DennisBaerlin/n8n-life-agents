# case_lib.sh — gemeinsamer Anfang der Fall-Runner, die den Installer-Code gegen die Telegram-Attrappe fahren.
# Der Aufrufer setzt vorher ROOT, PORT, W (sein Arbeitsordner) und fails=0.
# shellcheck shell=bash disable=SC2034,SC2154  # LOG liest der Aufrufer, ROOT/PORT/W/fails setzt er
export LANG=C.UTF-8 LC_ALL=C.UTF-8 GUM_DISABLE=1
pass() { printf 'PASS %s\n' "$1"; }
fail() { printf 'FAIL %s: %s\n' "$1" "$2"; fails=$((fails + 1)); }
eq() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1" "erwartet '$2', bekommen '$3'"; fi; }

# start_mock — leert W, startet die Attrappe auf PORT und wartet auf sie; LOG = ihre mitgeschriebenen Anfragen.
start_mock() {
  rm -rf "$W"; mkdir -p "$W/mock"; cp "$ROOT/mock_telegram/server.js" "$W/mock/server.js"
  LOG="$W/requests.jsonl"
  N8NTEST_MOCK_TG_PORT="$PORT" N8NTEST_MOCK_TG_LOG="$LOG" node "$W/mock/server.js" >/dev/null 2>&1 &
  MOCK_PID=$!
  trap 'kill "$MOCK_PID" 2>/dev/null || true' EXIT
  for _ in $(seq 1 25); do curl -sf "http://127.0.0.1:$PORT/__health" >/dev/null 2>&1 && return 0; sleep 0.2; done
  fail setup 'Mock antwortet nicht'; exit 1
}
