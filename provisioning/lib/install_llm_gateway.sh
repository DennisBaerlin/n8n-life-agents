# install_llm_gateway.sh — den lokalen LLM-Gateway (Prompt-Caching + Nutzungs-Messung) im Docker-Verbund einrichten.
# Gesourct von provision.sh. Definiert install_llm_gateway.
#
# Was: llm_gateway/server.js (dependency-frei) laeuft im Gateway-Container (node:24-alpine) und lauscht auf
# 127.0.0.1:LLM_GATEWAY_PORT im Netz-Namensraum des Verbunds; inject_credentials.sh zeigt die Anthropic-Credential (url)
# darauf. Mechanik/Begruendung → Kopf von server.js und provisioning/CLAUDE.md *LLM-Gateway*.
#
# Reihenfolge (fail-closed): laeuft nach install_n8n und vor inject_credentials. Antwortet der Dienst
# nicht, bricht der Lauf hier ab (die) — die Credential wird nie auf einen toten Gateway umgebogen (sonst
# scheiterten alle Agenten; die direkten HTTP-Knoten sogar still via onError=continueRegularOutput).
#
# Code-Ort: der Code wird selbst nach $LLM_GATEWAY_DIR (Volume gw_code, im Container /gw) kopiert (write_if_changed), nicht
# aus dem install_cli-Spiegel gestartet — der entsteht erst am Lauf-Ende, und bei `lifeagents update` ist REPO_ROOT
# ein temporaerer Entpack-Ordner. Neustart, wenn Env-Datei, Code oder Sticker sich geaendert haben.

# Dienstname wie in svc_service (runtime.sh); daraus auch der Standard-Ordner des Zustands-Volumes.
LLM_GATEWAY_UNIT_NAME="lifeagents-llm-gateway"
# Port fest (kein Env-Override): die direkten HTTP-Knoten tragen http://127.0.0.1:8090 build-time eingebacken
# (New-AnthropicMessagesNode) — ein abweichender Port liesse sie still ins Leere laufen.
LLM_GATEWAY_PORT=8090
LLM_GATEWAY_DIR="${LLM_GATEWAY_DIR:-/usr/local/lib/lifeagents-llm-gateway}"
LLM_GATEWAY_URL="http://127.0.0.1:${LLM_GATEWAY_PORT}"

# _llm_gateway_port_foreign — 0, wenn der Port von einem fremden Prozess belegt ist (unser Dienst laeuft nicht).
_llm_gateway_port_foreign() {
  svc_is_active "$LLM_GATEWAY_UNIT_NAME" && return 1
  need_cmd ss || return 1
  [ -n "$(ss -Hltn "sport = :${LLM_GATEWAY_PORT}" 2>/dev/null)" ]
}

_wait_llm_gateway_health() {
  local _
  for _ in $(seq 1 20); do
    if curl -fsS --max-time 2 -o /dev/null "${LLM_GATEWAY_URL}/__health" 2>/dev/null; then
      ok "LLM-Gateway Health OK (${LLM_GATEWAY_URL}/__health)."
      return 0
    fi
    sleep 1
  done
  return 1
}

install_llm_gateway() {
  local src="${LLM_GATEWAY_SRC:-$SCRIPT_DIR/llm_gateway/server.js}"
  [ -f "$src" ] || die "LLM-Gateway-Code fehlt: $src (unvollständiges Paket)."
  if _llm_gateway_port_foreign; then
    die "Port ${LLM_GATEWAY_PORT} ist von einem anderen Programm belegt — der LLM-Gateway kann nicht starten (ss -ltnp zeigt, welches)."
  fi

  # Test-Weiche LIFEAGENTS_LLM_UPSTREAM (nur Umgebung, in _ANSWER_DENY_EXACT gesperrt): biegt das Ziel auf die KI-Attrappe im
  # Netz-Namensraum des Verbunds. Inhalte gehen nur an api.anthropic.com (Privacy-Regel) → nur http://127.0.0.1:<port>, jeder
  # andere Wert bricht ab, bevor etwas geschrieben wird (die Meldung nennt den Wert nie).
  local upstream="${LIFEAGENTS_LLM_UPSTREAM:-}"
  if [ -n "$upstream" ]; then
    local up_port=0
    [[ "$upstream" =~ ^http://127\.0\.0\.1:([0-9]{1,5})$ ]] && up_port=$((10#${BASH_REMATCH[1]}))
    if [ "$up_port" -lt 1 ] || [ "$up_port" -gt 65535 ]; then
      die "LIFEAGENTS_LLM_UPSTREAM muss http://127.0.0.1:<port> sein (Test-Weiche); Inhalte gehen sonst nur an api.anthropic.com."
    fi
    upstream="http://127.0.0.1:${up_port}"   # ohne fuehrende Nullen gespeichert
  fi

  # Cache-Keep-Alive (Kopf von server.js): Stunden 0-48, Standard 24, 0 = aus. Quelle: Install-Env (Test-Substrat
  # setzt 0, sonst stupst ein stundenlang laufendes Substrat den Cache auf dem Entwickler-Schluessel an), sonst die
  # persistierte core.env (Owner-Schalter: LLM_GATEWAY_KEEPALIVE_HOURS=0 dort eintragen + lifeagents update).
  local ka_hours="${LLM_GATEWAY_KEEPALIVE_HOURS:-}"
  [ -n "$ka_hours" ] || ka_hours="$(read_env_value "$INSTALL_ENV_FILE" LLM_GATEWAY_KEEPALIVE_HOURS 2>/dev/null || true)"
  [ -n "$ka_hours" ] || ka_hours=24
  if ! [[ "$ka_hours" =~ ^[0-9]{1,2}$ ]] || [ "$ka_hours" -gt 48 ]; then
    warn "LLM_GATEWAY_KEEPALIVE_HOURS='$ka_hours' ungueltig (0-48) — nehme 24."
    ka_hours=24
  fi

  # Ein Werkzeug je Antwort (Kopf von server.js): 1 = an (Standard), 0 = aus; gleiche Quellen wie der Keep-Alive.
  local serial_tools="${LLM_GATEWAY_SERIAL_TOOLS:-}"
  [ -n "$serial_tools" ] || serial_tools="$(read_env_value "$INSTALL_ENV_FILE" LLM_GATEWAY_SERIAL_TOOLS 2>/dev/null || true)"
  [ -n "$serial_tools" ] || serial_tools=1
  if [ "$serial_tools" != 0 ] && [ "$serial_tools" != 1 ]; then
    warn "LLM_GATEWAY_SERIAL_TOOLS='$serial_tools' ungueltig (0 oder 1) — nehme 1."
    serial_tools=1
  fi

  # Upstream-Verbindungen (Begruendung an UP_IDLE_MS in server.js): 0 = jede Anfrage frisch (Standard), 1-60000 =
  # Wiederverwendung mit diesem Leerlauf-Limit in ms; gleiche Quellen wie der Keep-Alive.
  local up_idle="${LLM_GATEWAY_UPSTREAM_IDLE_MS:-}"
  [ -n "$up_idle" ] || up_idle="$(read_env_value "$INSTALL_ENV_FILE" LLM_GATEWAY_UPSTREAM_IDLE_MS 2>/dev/null || true)"
  [ -n "$up_idle" ] || up_idle=0
  if ! [[ "$up_idle" =~ ^[0-9]{1,5}$ ]] || [ "$((10#$up_idle))" -gt 60000 ]; then
    warn "LLM_GATEWAY_UPSTREAM_IDLE_MS='$up_idle' ungueltig (0-60000) — nehme 0."
    up_idle=0
  fi
  up_idle=$((10#$up_idle))   # ohne fuehrende Nullen gespeichert

  local changed=1
  if write_if_changed "$LLM_GATEWAY_DIR/server.js" 0644 < "$src"; then changed=0; fi
  # Persona-Sticker fuer den Telegram-Relay (Kopf von server.js): wie der Code selbst kopiert (REPO_ROOT ist beim
  # Update ein Entpack-Ordner, der install_cli-Spiegel entsteht erst am Lauf-Ende). Binaer -> cmp + install statt
  # write_if_changed (das liest per $(cat) als Text). Geaenderte Datei -> Neustart (file_id-Cache im RAM leeren).
  local sticker_src="${LLM_GATEWAY_STICKER_SRC:-$SCRIPT_DIR/../packages/core/build/stickers}" sticker_dir="$LLM_GATEWAY_DIR/stickers" f
  install -d -m 0755 "$sticker_dir"
  if [ -d "$sticker_src" ]; then
    for f in "$sticker_src"/*.webp; do
      [ -f "$f" ] || continue
      if ! cmp -s "$f" "$sticker_dir/$(basename "$f")"; then install -m 0644 "$f" "$sticker_dir/$(basename "$f")"; changed=0; fi
    done
  else
    warn "Sticker-Ordner fehlt ($sticker_src) — der Bot schickt keine Sticker (Antworten laufen normal)."
  fi
  # Env-Datei im Code-Volume (gw_code, im Gateway-Container /gw); der node:24-alpine-Container laedt sie bei jedem Start
  # (compose.yml). Zustands-Ordner (usage.jsonl): Volume gw_state, dem Container-Nutzer (uid 1000).
  install -d -m 0700 -o 1000 -g 1000 "${STATE_DIRECTORY:-/var/lib/${LLM_GATEWAY_UNIT_NAME}}"
  if printf '%s\n' "LLM_GATEWAY_PORT=${LLM_GATEWAY_PORT}" "LLM_GATEWAY_KEEPALIVE_HOURS=${ka_hours}" \
       "LLM_GATEWAY_SERIAL_TOOLS=${serial_tools}" "LLM_GATEWAY_UPSTREAM_IDLE_MS=${up_idle}" "LLM_GATEWAY_STICKER_DIR=${sticker_dir}" ${LIFEAGENTS_TELEGRAM_API:+"LLM_GATEWAY_TELEGRAM_API=${LIFEAGENTS_TELEGRAM_API}"} \
       ${upstream:+"LLM_GATEWAY_UPSTREAM=${upstream}"} \
     | write_if_changed "$LLM_GATEWAY_DIR/gateway.env" 0644; then
    changed=0
  fi
  # Versionswechsel (upgrade_guard.sh, auch ein fortgesetzter): immer neu starten, damit der Gateway nach dem Tausch frisch
  # startet (docker restart; das Image wechselt dabei nicht).
  [ "${UPGRADE_ACTIVE:-0}" -eq 1 ] && changed=0
  enable_start_unit "$LLM_GATEWAY_UNIT_NAME" "$changed"
  _wait_llm_gateway_health \
    || die "LLM-Gateway antwortet nicht (${LLM_GATEWAY_URL}/__health) — Abbruch, bevor die Anthropic-Credential umgestellt wird. Diagnose: $(svc_logs_hint "$LLM_GATEWAY_UNIT_NAME" 50)"
}
