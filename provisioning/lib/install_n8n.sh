# install_n8n.sh — n8n im Docker-Verbund: Env-Datei rendern (Schluessel EINMAL erzeugt), Korrekturen anwenden, Container
# (neu) starten und auf Bereitschaft warten. Node und n8n stecken im Image n8nio/n8n:<Pin> (compose.yml, per Digest).
# Gesourct von provision.sh. Liest Globals: N8N_VERSION, N8N_USER, N8N_USER_FOLDER, N8N_ENV_FILE, N8N_PORT, N8N_DB_NAME,
# N8N_DB_USER sowie die URL-/Host-Variablen, die provision.sh aus DOMAIN ableitet. Setzt N8N_DB_PASSWORD (liest install_pg).

# --- env file: secrets generated once, then preserved across re-runs ----------
# Der Datenbank-Zugang steht danach auch in core.env (db_env_value). Der n8n-Container liest core.env nach n8n.env (compose.yml): in beiden
# muss dasselbe stehen.
# The encryption key must never change once n8n booted (else every stored credential
# becomes undecryptable). Existing file wins over any override env var.
prepare_n8n_env() {
  local envf="$N8N_ENV_FILE" existing core k v

  existing="$(read_env_value "$envf" N8N_ENCRYPTION_KEY || true)"
  if [ -n "$existing" ]; then
    N8N_ENCRYPTION_KEY="$existing"
  elif [ -n "${OPT_ENCRYPTION_KEY:-}" ]; then
    N8N_ENCRYPTION_KEY="$OPT_ENCRYPTION_KEY"
  else
    N8N_ENCRYPTION_KEY="$(rand_hex 32)"
  fi

  existing="$(db_env_value DB_POSTGRESDB_PASSWORD || true)"
  if [ -n "$existing" ]; then
    N8N_DB_PASSWORD="$existing"
  elif [ -n "${OPT_DB_PASSWORD:-}" ]; then
    N8N_DB_PASSWORD="$OPT_DB_PASSWORD"
  else
    N8N_DB_PASSWORD="$(rand_hex 24)"
  fi

  N8N_ENV_CHANGED=1
  # Bind 0.0.0.0 ist sicher: n8n lauscht im Netz-Namensraum des anchor und ist nur ueber das interne Netz zum Rand (edge,
  # compose.yml) erreichbar; veroeffentlichte Ports hat nur der Rand. Proxy-Hops 2: Tailscale Funnel bzw. wan-Caddy, dann edge.
  if render_template "$TEMPLATE_DIR/n8n.env.tpl" \
        N8N_ENCRYPTION_KEY="$N8N_ENCRYPTION_KEY" \
        N8N_DB_NAME="$N8N_DB_NAME" \
        N8N_DB_USER="$N8N_DB_USER" \
        N8N_DB_PASSWORD="$N8N_DB_PASSWORD" \
        N8N_USER_FOLDER="$N8N_USER_FOLDER" \
        N8N_HOST="$N8N_HOST" \
        N8N_PORT="$N8N_PORT" \
        N8N_LISTEN_ADDRESS=0.0.0.0 \
        N8N_PROTOCOL="$N8N_PROTOCOL" \
        N8N_EDITOR_BASE_URL="$N8N_EDITOR_BASE_URL" \
        WEBHOOK_URL="$WEBHOOK_URL" \
        N8N_PROXY_HOPS=2 \
        TIMEZONE="$TIMEZONE" \
      | write_if_changed "$envf" 0640 "root:${N8N_USER}"; then
    N8N_ENV_CHANGED=0
    ok "n8n-Env geschrieben/aktualisiert ($envf)."
  else
    log "n8n-Env unverändert ($envf)."
  fi
  core="$(lifeagents_env_file core)"
  for k in DATABASE:N8N_DB_NAME USER:N8N_DB_USER PASSWORD:N8N_DB_PASSWORD; do
    v="${k#*:}"; k="DB_POSTGRESDB_${k%%:*}"; v="${!v}"
    [ "$(read_env_value "$core" "$k" || true)" != "$v" ] || continue
    env_upsert "$core" "$k" "$v"
    chmod 0640 "$core"; chown "root:${N8N_USER}" "$core"
  done
}

# --- Container-(Neu)Start + Bereitschaft -------------------------------------
# Der Container liest n8n.env/core.env bei jedem Start (compose.yml) -> jeder der Gruende unten verlangt nur einen Neustart.
install_n8n_unit() {
  local changed=1
  [ "${N8N_ENV_CHANGED:-1}" -eq 0 ] && changed=0
  # Neue DB-Zeitzone (install_pg.sh apply_db_timezone) gilt nur fuer neue Verbindungen -> n8n neu verbinden lassen.
  [ "${PG_TZ_CHANGED:-0}" -eq 1 ] && changed=0
  # Versionswechsel (upgrade_guard.sh): n8n steht bereits bzw. ein abgebrochener Tausch wird fortgesetzt -> erst der
  # (Neu-)Start laeuft mit dem neuen Image und migriert die Datenbank.
  [ "${UPGRADE_ACTIVE:-0}" -eq 1 ] && changed=0
  # Eine n8n-Korrektur wurde gerade angewendet (apply_n8n_patches) -> der Neustart haengt den neuen Korrektur-Ordner ein.
  [ "${N8N_PATCH_CHANGED:-0}" -eq 1 ] && changed=0

  enable_start_unit n8n "$changed"
  if [ "${UPGRADE_ACTIVE:-0}" -eq 1 ]; then
    # Nach einem Versionssprung migriert n8n seine Tabellen beim Start — das kann Minuten dauern. Hart warten
    # (450 x 2 s = 15 Min): Deploy-Schritte gegen ein halb migriertes n8n schlagen sonst fehl.
    log "Warte, bis n8n seine Datenbank umgestellt hat (kann einige Minuten dauern) ..."
    if wait_n8n_health 450; then
      ok "n8n ${N8N_VERSION} bereit (Datenbank umgestellt)."
    else
      upgrade_rollback_hint
      die_because n8n_start "n8n wurde nach dem Update nicht bereit (/healthz/readiness) — Diagnose: $(svc_logs_hint n8n)"
    fi
  elif wait_n8n_health; then
    ok "n8n bereit (http://127.0.0.1:${N8N_PORT}/healthz/readiness)."
  else
    warn "n8n meldet sich noch nicht bereit — doctor.sh prüft erneut (Erststart kann dauern)."
  fi
}

# Orchestration entrypoint for provision.sh (env was prepared earlier so install_pg had the pw).
install_n8n() {
  apply_n8n_patches   # lib/n8n_patches.sh: bekannte n8n-Fehler korrigieren, bis n8n sie selbst liefert (bei jedem Lauf)
  install_n8n_unit
}
