#!/usr/bin/env bash
# Attrappe der lifeagents-CLI: nur `household pair-owner --machine <verb>` (owner_connect_machine). Verbunden ist der Owner,
# sobald $WIZARD_FAKE_DIR/paired existiert; reach scheitert, solange $WIZARD_FAKE_DIR/unreachable existiert.
# real-path-test: tests/wizard/pairing.test.js (echtes owner_connect_machine; der backup-Aufruf hat kein Gegenstück)
# Das Ende des Fragebogens nach echter Kopplung (Schluss-Text, Beenden) belegt nur der Hand-Test: die Kopplung braucht ein echtes /start aus einem Telegram-Chat.
set -euo pipefail
D="${WIZARD_FAKE_DIR:?}"
# Sicherungsordner ändern (server.js --backup-dir): Aufrufe protokollieren, $D/backup_fail = scheitert.
if [ "${1:-}" = backup ]; then
  printf '%s\n' "$*" >> "$D/backup_calls"
  [ ! -e "$D/backup_fail" ] || exit 1
  exit 0
fi
[ "${1:-} ${2:-} ${3:-}" = "household pair-owner --machine" ] || exit 64
case "${4:-}" in
  reach)    echo reach >> "$D/cli_reach_calls"; if [ -e "$D/reach_wait" ]; then jq -nc '{ok:false, wait:true, reason:"not_receiving"}'; elif [ -e "$D/not_running" ]; then jq -nc '{ok:false, wait:true, reason:"not_running", cmd:"docker exec -it beispiel-master lifeagents update"}'; elif [ -e "$D/unreachable" ]; then jq -nc '{ok:false, reason:"bot_taken"}'; else jq -nc '{ok:true}'; fi ;;
  arm)      echo arm >> "$D/pair_calls"; jq -nc '{ok:true, connected:false, bot:"beispiel_bot", link:"https://t.me/beispiel_bot?start=0123456789abcdef", expires_at:"2026-01-01T00:10:00Z"}' ;;
  status)   if [ -e "$D/paired" ]; then jq -nc '{ok:true, connected:true}'; else jq -nc '{ok:true, connected:false}'; fi ;;
  finalize)
    echo finalize >> "$D/pair_calls"
    [ -z "${LA_FINALIZE_LOG:-}" ] || echo "Beispiel-Zeile aus dem Einspielen" >> "$LA_FINALIZE_LOG"
    if [ -e "$D/finalize_hang" ]; then sleep 60 & echo "$!" > "$D/grandchild"; wait; fi
    if [ -e "$D/finalize_sleep" ]; then sleep "$(cat "$D/finalize_sleep")"; fi
    # finalize_plan: je Aufruf die erste Zeile verbrauchen (JSON-Antwort oder das Wort "empty" = keine Ausgabe); leer = Erfolg.
    if [ -s "$D/finalize_plan" ]; then
      line="$(head -n1 "$D/finalize_plan")"; sed -i 1d "$D/finalize_plan"
      [ "$line" = empty ] && exit 1
      printf '%s\n' "$line"
    else jq -nc '{ok:true, welcome_sent:true}'; fi ;;
  *) exit 64 ;;
esac
