# preflight.sh — Pruefungen im master vor der ersten Aenderung (Docker-Socket, Platz). Gesourct von provision.sh.
# Definiert preflight(); fuehrt beim Sourcen nichts aus.

# Freier Platz auf / des master: die Images (n8n, Postgres, Gateway) laedt Docker, nicht dieser Lauf -> nur eine Reserve fuer
# Schema/Workflows/Logs. Die Update-Sicherung liegt auf dem Volume var_la und wird dort gemessen (_preflight_backup_need_mb).
# Ein explizites PREFLIGHT_MIN_DISK_MB (Env) gewinnt als harte Vorgabe.
PREFLIGHT_MIN_DISK_MB="${PREFLIGHT_MIN_DISK_MB:-}"
PREFLIGHT_RESERVE_MB=500

# _preflight_disk_need -> benoetigte MB auf / auf STDOUT (siehe oben).
_preflight_disk_need() {
  if [ -n "$PREFLIGHT_MIN_DISK_MB" ]; then printf '%s' "$PREFLIGHT_MIN_DISK_MB"; return 0; fi
  printf '%s' "$PREFLIGHT_RESERVE_MB"
}

# _preflight_backup_need_mb -> MB fuer die Sicherung vor einem Tausch (0 ohne anstehenden Tausch). Obergrenze = DB-Groesse
# (der komprimierte Dump ist kleiner); liegt auf dem Volume var_la, nicht auf / des master.
_preflight_backup_need_mb() {
  if [ -n "$(_upg_changes)" ]; then rt_app_db_mb; else printf '0'; fi
}

preflight() {
  log "Preflight ..."
  require_root
  _upg_n8n_version >/dev/null   # n8n-Version einmal im Eltern-Prozess lesen (der CLI-Start dauert Sekunden) -> alle
                                # spaeteren $(…)-Aufrufe vor dem Tausch erben den Cache (upgrade_guard.sh)

  # Dienst-Verwaltung: der Docker-Socket des master.
  need_cmd docker || die "docker fehlt im master-Container (Compose-Betrieb)."
  rt_docker_ok || die "Docker-Socket nicht erreichbar (/var/run/docker.sock im master einhängen)."

  # Disk space.
  local avail_mb need_mb
  avail_mb="$(df -Pm / | awk 'NR==2 {print $4}')"
  need_mb="$(_preflight_disk_need)"
  if [ -n "$avail_mb" ] && [ "$avail_mb" -lt "$need_mb" ]; then
    die "Zu wenig freier Speicher auf / : ${avail_mb} MB frei, ${need_mb} MB nötig."
  fi
  ok "Freier Speicher auf / : ${avail_mb:-?} MB (nötig: ${need_mb} MB)"
  local vol_mb vol_need
  vol_need="$(_preflight_backup_need_mb)"
  vol_mb="$(df -Pm "$UPGRADE_STATE_DIR" 2>/dev/null | awk 'NR==2 {print $4}')"
  if [ "$vol_need" -gt 0 ] && [ -n "$vol_mb" ] && [ "$vol_mb" -lt "$vol_need" ]; then
    die "Zu wenig freier Speicher für die Update-Sicherung (${UPGRADE_STATE_DIR}, Volume var_la): ${vol_mb} MB frei, ${vol_need} MB nötig."
  fi
  if [ "$vol_need" -gt 0 ]; then ok "Freier Speicher für die Sicherung (${UPGRADE_STATE_DIR}): ${vol_mb:-?} MB (nötig: ${vol_need} MB)"; fi

  # Ausgehendes HTTPS (Stichprobe: die Release-Quelle, aus der Update-Check und Release-Download kommen).
  if ! curl -fsS --max-time 10 -o /dev/null "$PROVISION_GH_API" 2>/dev/null; then
    warn "${PROVISION_GH_API#*://} ist nicht erreichbar. Prüfe die Internetverbindung oder eine Sperre im Netzwerk; sonst können Update-Prüfung und Download scheitern."
  fi

  # UTF-8-Gesetz vor jedem Eingriff: eine bestehende Nicht-UTF8-App-DB bricht hier ab, bevor upgrade_prepare n8n
  # anhaelt (sonst bliebe der Bot nach einem abgebrochenen Update aus). Funktion: install_pg.sh.
  require_utf8_db

  ok "Preflight bestanden."
}
