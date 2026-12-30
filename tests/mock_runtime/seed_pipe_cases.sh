#!/usr/bin/env bash
# seed_pipe_cases.sh — der Daten-Seed (provisioning/lib/seed_data.sh) bricht unter `set -euo pipefail` nie an einer
# Pipe mit fruehem Leser ab. Fund: eine kalte Installation endete direkt nach „Daten-Seeds laden ..." still mit 141.
# Mechanik: ein Leser, der vor dem Ende der Eingabe aussteigt (awk `exit`, `head -n1`), laesst den Schreiber an SIGPIPE
# sterben; pipefail macht daraus den Status 141 der ganzen Pipeline, set -e beendet das Skript ohne Fehlerzeile. Haengt am
# Groessenverhaeltnis (Eingabe gegen Pipe-Puffer), nicht an der Eingabe: heute gewinnt meist der Schreiber das Rennen.
# Die Faelle machen es deterministisch, indem die Eingabe weit ueber dem Pipe-Puffer (64 KiB) liegt.
#
# Faehrt den ECHTEN Code (common.sh, seed_data.sh) gegen einen kleinen erfundenen Baum; braucht bash 5, jq, openssl.
# Usage: bash seed_pipe_cases.sh <root>   (<root>/provisioning/lib/ vorhanden)   Ausgabe je Fall PASS/FAIL, Exit = Anzahl FAIL.
# Eingabe ueber dem Pipe-Puffer erzwingt nur dieser Test; dass der Seed im echten Ablauf durchlaeuft, belegt die kalte Installation
# (bootstrap_test_stack.ps1 -Down, danach ohne Schalter = kalte Installation).
# real-path-test: none (echter Code auf erfundenem Baum, keine Attrappe; der Pipe-Puffer-Fall tritt in der kalten Installation nur zufaellig auf)
# shellcheck disable=SC2016,SC2034,SC1091,SC2154  # Fall-Ausdruecke in einfachen Quotes; gesourcte Lib setzt Globals
set -uo pipefail
ROOT="$1"
export LANG=C.UTF-8 LC_ALL=C.UTF-8
fails=0
pass() { printf 'PASS %s\n' "$1"; }
fail() { printf 'FAIL %s: %s\n' "$1" "$2"; fails=$((fails + 1)); }

W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT

# --- Baum: 2 Dienste, deren Workflows als erste Dateien liegen (der Leser steigt dort aus), dahinter ~100 KiB Rest ---
REPO="$W/repo"
mkdir -p "$REPO/packages/core/workflows"
printf '%s\n' '{"name":"core","provides":{"services":{"svc_a":"wf.first.a","svc_b":"wf.first.b"}}}' > "$REPO/packages/core/manifest.json"
printf '%s\n' '{"name":"wf.first.a","id":"id-first-a"}' > "$REPO/packages/core/workflows/0001.json"
printf '%s\n' '{"name":"wf.first.b","id":"id-first-b"}' > "$REPO/packages/core/workflows/0002.json"
pad="$(printf 'x%.0s' $(seq 1 240))"
for i in $(seq 1 400); do
  printf '{"name":"wf.filler.%s.%s","id":"id-filler-%s"}\n' "$pad" "$i" "$i" > "$REPO/packages/core/workflows/f$(printf '%05d' "$i").json"
done

# _run <funktion-und-argumente…> — wie provision.sh: eigene Shell mit -euo pipefail, Lib gesourct; Ausgabe in $W/out, Exit in $rc.
# Eigene Shell statt Subshell: in `( … ) || rc=$?` waere set -e abgeschaltet, und der Abbruch bliebe unsichtbar.
_run() {
  rc=0
  REPO_ROOT="$REPO" bash -euo pipefail -c '. "$1/provisioning/lib/common.sh"; . "$1/provisioning/lib/seed_data.sh"; shift; "$@"' _ "$ROOT" "$@" \
    > "$W/out" 2> "$W/err" || rc=$?
}

# Vorbedingung: die Liste liegt ueber dem Pipe-Puffer (64 KiB), sonst gewinnt der Schreiber das Rennen und der Fall belegt nichts.
nameids_bytes="$(REPO_ROOT="$REPO" bash -c '. "$1/provisioning/lib/common.sh"; . "$1/provisioning/lib/seed_data.sh"; _collect_workflow_name_ids | wc -c' _ "$ROOT")"
if [ "${nameids_bytes:-0}" -gt 65536 ]; then pass "S0 Vorbedingung: Workflow-Liste ${nameids_bytes} Byte (> 64 KiB)"
else fail "S0 Vorbedingung: Workflow-Liste" "nur ${nameids_bytes:-0} Byte, der Test braucht > 65536"; fi

# S1: core.services — der Lesezugriff auf die Name->id-Liste steigt nach dem ersten Treffer nicht aus der Pipe aus.
_run _seed_services
if [ "$rc" -eq 0 ] && [ "$(grep -c 'INSERT INTO core.services' "$W/out")" -eq 2 ] && grep -q "'id-first-b'" "$W/out"; then
  pass "S1 core.services: Dienst-Suche in grosser Workflow-Liste laeuft durch"
else
  fail "S1 core.services: Dienst-Suche in grosser Workflow-Liste" "exit $rc, $(grep -c 'INSERT INTO core.services' "$W/out") von 2 Zeilen (141 = SIGPIPE)"
fi

# S2: Kopf eines Context — description/agent_name/load_strategy lesen nach dem ersten Treffer nicht aus der Pipe aus.
{
  printf -- '---\n'
  for _ in $(seq 1 1200); do printf 'description: %s\n' "$pad"; done
  printf 'agent_name: guide\nload_strategy: static\n---\nBody\n'
} > "$W/ctx.md"
if [ "$(wc -c < "$W/ctx.md")" -gt 262144 ]; then pass "S0 Vorbedingung: Context-Kopf > 256 KiB"; else fail "S0 Vorbedingung: Context-Kopf" "zu klein"; fi
_run _seed_context_md "$W/ctx.md" seed core
if [ "$rc" -eq 0 ] && grep -q "'guide'" "$W/out" && grep -q "'static'" "$W/out"; then
  pass "S2 Context-Kopf: erster Treffer ohne Pipe-Abbruch"
else
  fail "S2 Context-Kopf: erster Treffer" "exit $rc (141 = SIGPIPE)"
fi

# S3: Ein Paket mit runtime kern hat keinen Ablauf mehr. Seine Dienste bekommen die feste Marke statt einer Kennung, auch wenn noch ein
# gleichnamiger Ablauf im Baum laege; ein n8n-Paket ohne passenden Ablauf bekommt weiter keine Zeile.
mkdir -p "$REPO/packages/moved" "$REPO/packages/lost"
printf '%s\n' '{"name":"moved","runtime":"kern","provides":{"services":{"find":{"workflow":"wf.first.a","description":"d","permission":"adults_only"}}}}' > "$REPO/packages/moved/manifest.json"
printf '%s\n' '{"name":"lost","provides":{"services":{"find":{"workflow":"wf.gone","description":"d","permission":"adults_only"}}}}' > "$REPO/packages/lost/manifest.json"
_run _seed_services
if [ "$rc" -eq 0 ] && grep -qF "VALUES ('moved:find', 'kern', 'moved', 'adults_only', 'd')" "$W/out" && ! grep -qF "'lost:find', " "$W/out"; then
  pass "S3 core.services: Dienst eines umgezogenen Pakets traegt die Marke kern"
else
  fail "S3 core.services: Dienst eines umgezogenen Pakets" "exit $rc: $(grep -F ':find' "$W/out" | tr '\n' ' ')"
fi

# S4: Kein Paket hat noch einen Ablauf. Die Dienste stehen trotzdem alle in core.services, und ein gestrichener verschwindet: Ohne sie lehnte
# die Pruefstelle core.fn_resolve_service jeden Aufruf ab.
REPO="$W/ohne"; mkdir -p "$REPO/packages/core" "$REPO/packages/moved" "$REPO/packages/leer"
printf '%s\n' '{"name":"core","runtime":"kern","provides":{"services":{"svc_a":"wf.first.a","svc_b":"wf.first.b"}}}' > "$REPO/packages/core/manifest.json"
cp "$W/repo/packages/moved/manifest.json" "$REPO/packages/moved/manifest.json"
printf '%s\n' '{"name":"leer","runtime":"kern","provides":{}}' > "$REPO/packages/leer/manifest.json"
_run _seed_services
s4="$(grep -oE "VALUES \('[a-z_:]+', '[a-z]*'" "$W/out" | sed "s/VALUES (//; s/'//g" | sort | paste -sd';')"
if [ "$rc" -eq 0 ] && [ "$s4" = 'moved:find, kern;svc_a, kern;svc_b, kern' ] && [ "$(grep -c '^DELETE FROM core.services' "$W/out")" -eq 3 ]; then
  pass "S4 core.services: vollstaendig ohne eine einzige Ablauf-Datei"
else
  fail "S4 core.services: ohne Ablauf-Dateien" "exit $rc: $s4, $(grep -c '^DELETE FROM core.services' "$W/out") von 3 Abgleichen"
fi

exit "$fails"
