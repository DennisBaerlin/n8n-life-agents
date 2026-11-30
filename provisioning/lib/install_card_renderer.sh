# install_card_renderer.sh — den Bild-Maler der Bild-Karten (provisioning/card_renderer) im Docker-Verbund einrichten.
# Gesourct von provision.sh (Gateway-Schritt, direkt nach install_llm_gateway). Definiert install_card_renderer.
#
# Was: card_renderer/server.mjs malt Listen als PNG (Vorlagen packages/core/build/cards) und laeuft im Dienst `cards`
# (node:24-alpine, ohne Geheimnisse, nur lesend) auf 127.0.0.1:CARDS_PORT im Netz-Namensraum des Verbunds;
# agent.tool_show_list ruft ihn dort auf. Mechanik → Kopf von card_renderer/server.mjs, docs/reference/ui.md *Bild-Karten*.
#
# Nie fail-closed: fehlt der Maler oder antwortet er nicht, schickt das Werkzeug die Text-Liste. Der Schritt warnt nur und
# bricht den Lauf nie ab.
#
# Code-Ort: wie beim Gateway selbst nach $CARDS_DIR kopiert (Volume cards_code, im Dienst /cards; REPO_ROOT ist beim Update
# ein Entpack-Ordner). Binaer-Dateien (Schrift, WASM) -> cmp + install. Neustart, wenn sich eine Datei geaendert hat.

# Dienstname wie in svc_service (runtime.sh).
CARDS_UNIT_NAME="lifeagents-cards"
# Port fest (kein Env-Override): agent.tool_show_list traegt http://127.0.0.1:8085 build-time; compose.yml setzt denselben Wert.
CARDS_PORT=8085
CARDS_DIR="${CARDS_DIR:-/usr/local/lib/lifeagents-cards}"

# _cards_sync <quelle> <ziel> — jede Datei der Quelle ins Ziel (Unterordner mit), nur wenn sie sich unterscheidet.
#   rc 0 = mindestens eine Datei geaendert, rc 1 = alles schon gleich.
_cards_sync() {
  local src="$1" dst="$2" f rel changed=1
  install -d -m 0755 "$dst"
  while IFS= read -r -d '' f; do
    rel="${f#"$src"/}"
    install -d -m 0755 "$dst/$(dirname "$rel")"
    if ! cmp -s "$f" "$dst/$rel"; then install -m 0644 "$f" "$dst/$rel"; changed=0; fi
  done < <(find "$src" -type f -print0)
  return "$changed"
}

install_card_renderer() {
  local src="${CARDS_SRC:-$SCRIPT_DIR/card_renderer}" tpl="${CARDS_TEMPLATES_SRC:-$SCRIPT_DIR/../packages/core/build/cards}" changed=1 _
  if [ ! -f "$src/server.mjs" ] || [ ! -d "$tpl" ]; then
    warn "Bild-Maler fehlt im Paket ($src) — Listen kommen im Chat als Text."
    return 0
  fi
  if _cards_sync "$src" "$CARDS_DIR/card_renderer"; then changed=0; fi
  if _cards_sync "$tpl" "$CARDS_DIR/templates"; then changed=0; fi
  [ "${UPGRADE_ACTIVE:-0}" -eq 1 ] && changed=0
  if ! enable_start_unit "$CARDS_UNIT_NAME" "$changed"; then
    warn "Bild-Maler ließ sich nicht starten — Listen kommen im Chat als Text. Diagnose: $(svc_logs_hint "$CARDS_UNIT_NAME" 50)"
    return 0
  fi
  for _ in $(seq 1 20); do
    if curl -fsS --max-time 2 -o /dev/null "http://127.0.0.1:${CARDS_PORT}/health" 2>/dev/null; then
      ok "Bild-Maler Health OK (http://127.0.0.1:${CARDS_PORT}/health)."
      return 0
    fi
    sleep 1
  done
  warn "Bild-Maler antwortet nicht (http://127.0.0.1:${CARDS_PORT}/health) — Listen kommen im Chat als Text. Diagnose: $(svc_logs_hint "$CARDS_UNIT_NAME" 50)"
}
