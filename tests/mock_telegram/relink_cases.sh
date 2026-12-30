#!/usr/bin/env bash
# relink_cases.sh — Fall-Runner von scripts/dev/bot_menu_test.ps1, laeuft IM Container (bash/curl/jq/node).
#
# Prueft `lifeagents telegram relink` (Bot wieder mit dieser Installation verbinden) ueber die echte CLI-Vorlage gegen den
# Mock tests/mock_telegram/server.js; docker und der Dienst kern sind Attrappen. In core.env stehen weder n8n-Schluessel noch
# Internet-Adresse: Der Dienst holt die Nachrichten ab, beides darf fehlen.
#
# Usage: bash relink_cases.sh <root> <port>
# real-path-test: none (dafuer muesste ein zweites System denselben echten Bot nutzen)
# Ausgabe je Fall "PASS <fall>" / "FAIL <fall>: <grund>"; Exit = Anzahl FAIL.
set -uo pipefail
ROOT="$1"; PORT="$2"
W=/tmp/relink_test; export W
export LANG=C.UTF-8 LC_ALL=C.UTF-8 GUM_DISABLE=1
fails=0
pass() { printf 'PASS %s\n' "$1"; }
fail() { printf 'FAIL %s: %s\n' "$1" "$2"; fails=$((fails + 1)); }
eq() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1" "erwartet '$2', bekommen '$3'"; fi; }
has() { case "$3" in *"$2"*) pass "$1" ;; *) fail "$1" "'$2' fehlt in: $3" ;; esac; }
hasnt() { case "$3" in *"$2"*) fail "$1" "'$2' steht in: $3" ;; *) pass "$1" ;; esac; }

rm -rf "$W"; mkdir -p "$W/mock" "$W/etc" "$W/state" "$W/kern" "$W/bin"
cp "$ROOT/mock_telegram/server.js" "$W/mock/server.js"
sed "s#@@LIBDIR@@#$ROOT#g" "$ROOT/provisioning/templates/lifeagents.tpl" > "$W/lifeagents"
LOG="$W/requests.jsonl"
N8NTEST_MOCK_TG_PORT="$PORT" N8NTEST_MOCK_TG_LOG="$LOG" node "$W/mock/server.js" >/dev/null 2>&1 &
TG_PID=$!
trap 'kill "$TG_PID" 2>/dev/null || true' EXIT
for _ in $(seq 1 25); do curl -sf "http://127.0.0.1:$PORT/__health" >/dev/null 2>&1 && break; sleep 0.2; done
curl -sf "http://127.0.0.1:$PORT/__health" >/dev/null 2>&1 || { fail setup 'Mock-Telegram antwortet nicht'; exit 1; }

# hand-injected: Den Stand des Dienstes liefert $W/health.json statt Port 8095, denn im Verbund-Pod gehoert der dem echten Dienst. Ein Neustart
# uebernimmt $W/danach.json. sleep ist leer, sonst wartete jeder gescheiterte Fall 90 s.
CURL="$(command -v curl)"; export CURL
cat > "$W/bin/curl" <<'STUB'
#!/usr/bin/env bash
case "$*" in *:8095/health*) cat "$W/health.json" 2>/dev/null || exit 7 ;; *) exec "$CURL" "$@" ;; esac
STUB
cat > "$W/bin/docker" <<'STUB'
#!/usr/bin/env bash
case "$1" in
  restart) echo "restart $2" >> "$W/log"; ! [ -e "$W/kein-neustart" ] || exit 1; cp "$W/danach.json" "$W/health.json" ;;
  inspect) printf 'RELEASE_TAG=%s\n\n' "$(cat "$W/programm" 2>/dev/null)" ;;
  compose) echo '{"services":{"kern":{"environment":{"KERN_INGRESS":"on"}}}}' ;;
  exec) case "$*" in *telegram_user_id*) echo 4711 ;; *) echo 1 ;; esac ;;
esac
STUB
printf '#!/bin/sh\n' > "$W/bin/sleep"; cat > "$W/bin/flock" <<'STUB'
#!/bin/sh
[ ! -e "$W/belegt" ]
STUB
chmod +x "$W/bin/"*
TOKEN='1000001:MARKERTOKENzz9'
stand() { jq -nc --arg t "$(date -u +%FT%T.123Z)" --argjson x "$1" '{ok:true,ingress:({on:true,blocked:null,last_ok_at:$t,failures:0} + $x)}'; }   # <abweichung als JSON>
# fall <stand vorher> <stand nach dem Neustart>
fall() {
  rm -f "$W"/{belegt,kein-neustart,programm,etc/VERSION}; : > "$W/log"; : > "$LOG"
  printf 'TELEGRAM_BOT_TOKEN=%s\nOWNER_LAST_NAME=Mustermann Test\n' "$TOKEN" > "$W/etc/core.env"
  stand "$1" > "$W/health.json"; stand "$2" > "$W/danach.json"
  curl -sf "http://127.0.0.1:$PORT/__webhook?url=https%3A%2F%2Fexample.com%2Fwebhook%2Fabc%2Fwebhook&track=1" >/dev/null
}
FREMD='{"blocked":"webhook_set","last_ok_at":null}'; ANDERES='{"blocked":"conflict"}'; NIE='{"last_ok_at":null}'; GUT='{}'
geloest() { jq -rs '[.[] | select(.method == "deleteWebhook") | .body | tostring] | join(",")' "$LOG"; }   # je Aufruf der Inhalt
# run <api-port> [env...] -> OUT, RC
run() { local api="$1"; shift; OUT="$(env -u TELEGRAM_BOT_TOKEN -u N8N_API_KEY -u DOMAIN PATH="$W/bin:$PATH" LIFEAGENTS_DIR="$W/etc" LIFEAGENTS_STATE_DIR="$W/state" UPGRADE_STATE_DIR="$W/state" LA_KERN_DIR="$W/kern" LIFEAGENTS_LIB="$ROOT" \
  LIFEAGENTS_UPDATE_LOCK="$W/sperre" LA_PROJECT=lifeagents LIFEAGENTS_TELEGRAM_API="http://127.0.0.1:$api" "$@" bash "$W/lifeagents" telegram relink 2>&1)"; RC=$?; }

# 1) Ein anderer Dienst hat eine Webadresse eingetragen: loesen, ohne Wartendes zu verwerfen, Dienst neu starten, warten.
fall "$FREMD" "$GUT"; run "$PORT"
eq 'fremde Adresse: Exit 0' 0 "$RC"
eq 'fremde Adresse: einmal geloest, nichts verworfen' '{}' "$(geloest)"
eq 'fremde Adresse: Dienst neu gestartet' 'restart lifeagents-kern' "$(cat "$W/log")"
has 'fremde Adresse: Klartext' 'wieder mit dieser Installation verbunden' "$OUT"
hasnt 'fremde Adresse: kein Bot-Schluessel in der Ausgabe' 'MARKERTOKEN' "$OUT"

# 2) Er empfaengt schon: nichts anfassen.
fall "$GUT" "$NIE"; run "$PORT"
eq 'schon verbunden: Exit 0' 0 "$RC"
eq 'schon verbunden: weder Telegram noch Dienst angefasst' '|' "$(geloest)|$(cat "$W/log")"
has 'schon verbunden: Klartext' 'schon' "$OUT"

# 3) Danach empfaengt er immer noch nicht: Exit 1 mit dem Grund.
fall "$ANDERES" "$ANDERES"; run "$PORT"
eq 'anderes Geraet holt weiter ab: Exit 1' 1 "$RC"
has 'anderes Geraet holt weiter ab: sagt, wo es klemmt' 'anderen Programm' "$OUT"
fall "$NIE" "$NIE"; run "$PORT"
eq 'empfaengt nicht: Exit 1' 1 "$RC"
has 'empfaengt nicht: Klartext' 'empfängt gerade keine Nachrichten' "$OUT"
has 'empfaengt nicht: ganzer Befehl' 'docker exec -i lifeagents-master lifeagents doctor' "$OUT"
fall "$FREMD" "$GUT"; : > "$W/kein-neustart"; run "$PORT"
eq 'Neustart scheitert: Exit 1' 1 "$RC"

# 4) Voraussetzung fehlt, Telegram nicht erreichbar.
fall "$FREMD" "$GUT"; : > "$W/etc/core.env"; run "$PORT"
eq 'kein Bot-Schluessel: Exit 1' '1|' "$RC|$(cat "$W/log")"
has 'kein Bot-Schluessel: Klartext' 'Schlüssel' "$OUT"
fall "$FREMD" "$GUT"; run 1
eq 'Telegram nicht erreichbar: Exit 1, Dienst unberuehrt' '1|' "$RC|$(cat "$W/log")"
hasnt 'Telegram nicht erreichbar: kein Bot-Schluessel' 'MARKERTOKEN' "$OUT"

# 5) Waehrend eines Updates bleibt der Dienst, wie er ist.
fall "$FREMD" "$GUT"; : > "$W/belegt"; run "$PORT"
eq 'Update laeuft: Exit 1, nichts angefasst' '1||' "$RC|$(geloest)|$(cat "$W/log")"
fall "$FREMD" "$GUT"; echo v9.1.0 > "$(LIFEAGENTS_LIB="$ROOT" LIFEAGENTS_DIR="$W/etc" bash -c '. "$1/provisioning/lib/common.sh"; lifeagents_version_marker' _ "$ROOT")"; echo v9.2.0 > "$W/programm"
printf 'OWNER_CHAT_ID=4711\nKERN_CRONS_READY=a.b,c.d\n' > "$W/kern/kern.env"; run "$PORT"
eq 'Versionswechsel offen: Exit 1, nichts angefasst' '1||' "$RC|$(geloest)|$(cat "$W/log")"
eq 'Versionswechsel offen: Konto und Zeitplaene bleiben' 'OWNER_CHAT_ID=4711,KERN_CRONS_READY=a.b,c.d' "$(paste -sd, "$W/kern/kern.env")"
has 'Versionswechsel offen: sagt, was zu tun ist' 'noch nicht fertig' "$OUT"

# 6) Hilfe nennt den Befehl.
OUT="$(bash "$W/lifeagents" help 2>&1)"
has 'lifeagents help nennt telegram relink' 'relink' "$OUT"
OUT="$(LIFEAGENTS_DIR="$W/etc" bash "$W/lifeagents" telegram help 2>&1)"
has 'telegram help nennt relink' 'relink' "$OUT"

exit "$fails"
