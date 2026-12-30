# install_kern.sh — den Dienst kern (provisioning/kern: Agenten, Karten und Zeitpläne ohne n8n) auf diesem Gerät abgleichen.
# Gesourct von provision.sh, doctor.sh, lifeagents.tpl und dem Minuten-Lauf (update_runner.sh). Für andere Dateien: install_kern,
# install_kern_run, kern_required, _pkg_kern_sync, kern_watch, kern_doctor.
#
# Zwei Listen: KERN_CRONS (compose.yml) sagt, was diese Version erlaubt; KERN_CRONS_READY (kern.env, von hier) sagt, was auf diesem Gerät frei
# ist: Paket installiert und dem Dienst übergeben. Es läuft nur die Schnittmenge. Doppelt läuft nichts, weil n8n steht, bevor der Dienst startet.
#
# Nie fatal, nur install_kern_run kann ein Update abbrechen. Jeder Aufruf steht als `install_kern || …`, das schaltet set -e in allem hier ab:
# Jeder Schritt prüft seine Rückgabe selbst. Der Aufrufer braucht pipefail (rt_service_env).

# Dienstname wie in svc_service (runtime.sh).
KERN_UNIT_NAME="lifeagents-kern"
# Baum, aus dem diese Datei stammt: im Installer der des Abbilds, in der CLI der gespiegelte. Nicht _pkg_dir: Vor install_cli zeigt das
# noch auf den alten Baum.
KERN_TREE="${KERN_TREE:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
KERN_MODULES_SRC="${KERN_MODULES_SRC:-/opt/lifeagents/kern_modules}"

_kern_sql() { pg_su_psql -v ON_ERROR_STOP=1 -X -tA -d "${N8N_DB_NAME:-n8n}" -c "$1"; }
_kern_installed() { _kern_sql "SELECT package FROM core.package_registry WHERE status IN ('active','inactive') ORDER BY 1"; }

# _kern_moved <pakete…> -> Komma-Liste der Pakete, die im Dienst kern laufen.
_kern_moved() {
  local p out=''
  for p in "$@"; do
    if jq -e '.runtime == "kern"' "$KERN_TREE/packages/$p/manifest.json" >/dev/null 2>&1; then out="${out:+$out,}$p"; fi
  done
  printf '%s' "$out"
}
# _kern_minus <liste> <liste> -> Einträge der ersten Komma-Liste, die in der zweiten fehlen.
_kern_minus() {
  local x out=''
  for x in ${1//,/ }; do [[ ",$2," == *",$x,"* ]] || out="${out:+$out,}$x"; done
  printf '%s' "$out"
}
# _kern_chat -> Telegram-Konto des Owners, leer = nicht gekoppelt; rc 1 = Datenbank nicht lesbar (_owner_chat_id_db verschluckt das, auch
#   einen fehlenden N8N_DB_NAME: Leer hieße dann getrennt).
_kern_chat() {
  local c; lifeagents_db_name >/dev/null; c="$(_owner_chat_id_db)"
  if [ -z "$c" ]; then _kern_sql 'SELECT 1' >/dev/null 2>&1 || return 1; c="$(_owner_chat_id_db)"; fi
  printf '%s' "$c"
}
_kern_env_old() { read_env_value "$LA_KERN_DIR/kern.env" "$1" || true; }

# kern_required — 0 = ein Ausfall zählt: Ein eingeschaltetes Paket läuft im Dienst. KERN_CRONS sagt dazu nichts, es ist auf jedem Gerät gleich.
#   Ist die Datenbank nicht lesbar, zählt jedes Paket des Baums.
kern_required() {
  local pkgs
  lifeagents_db_name >/dev/null
  pkgs="$(_kern_sql "SELECT package FROM core.package_registry WHERE status = 'active'" 2>/dev/null)" || pkgs="$(cd "$KERN_TREE/packages" && printf '%s\n' */ | tr -d /)"
  # shellcheck disable=SC2086  # Paketnamen, ein Wort je Zeile
  [ -n "$(_kern_moved $pkgs)" ]
}
# _kern_off — der Dienst vergisst sein Telegram-Konto: anhalten, kern.env weg. Geht der Stopp nicht (er braucht eine lesbare compose.yml),
#   startet er ohne die Datei neu und wartet nur noch. rc 1 = beides ging nicht: kern.env bleibt, nur an ihr erkennen es doctor und der
#   nächste Lauf.
_kern_off() {
  local f="$LA_KERN_DIR/kern.env"
  kern_stop
  if svc_is_active "$KERN_UNIT_NAME"; then
    mv -f "$f" "$f.off" 2>/dev/null
    if ! svc_restart "$KERN_UNIT_NAME" 2>/dev/null; then
      mv -f "$f.off" "$f" 2>/dev/null
      warn "Dienst kern ließ sich nicht anhalten — er schickt vielleicht weiter an das getrennte Telegram-Konto. 'lifeagents update' erneut starten."
      return 1
    fi
  fi
  rm -f "$f" "$f.off"
}
# _kern_unpaired — kein Owner gekoppelt: rc wie install_kern.
_kern_unpaired() { _kern_off || { ! kern_required; return; }; log "Dienst kern startet nach dem Koppeln."; }
# _kern_let_go — nennt kern.env ein anderes Telegram-Konto als die Datenbank, geht der Dienst aus: Er schickte sonst weiter an das getrennte
#   Konto. Für alle Wege, auf denen der volle Abgleich ausfällt; ohne lesbare Datenbank passiert nichts.
#   Holt er die Nachrichten selbst ab, tauscht er nur das Konto: Ausgeschaltet hörte der Bot auch das erneute Koppeln nicht. Zeitpläne gibt erst
#   der volle Abgleich wieder frei. Steht er schon, bleibt er stehen: Wer ihn anhielt (Update, Sicherung), startet ihn auch.
_kern_let_go() {
  local old chat new f="$LA_KERN_DIR/kern.env"; old="$(_kern_env_old OWNER_CHAT_ID)"
  [ -n "$old" ] && chat="$(_kern_chat)" && [ "$chat" != "$old" ] || return 0
  if kern_ingress_on; then
    if ! { : > "$LA_KERN_DIR/restart.pending" && new="$(sed "s/^KERN_CRONS_READY=.*/KERN_CRONS_READY=/; s/^OWNER_CHAT_ID=.*/OWNER_CHAT_ID=$chat/" "$f")" \
      && _kern_env_put "$new"; }; then warn "Einstellungen des Dienstes kern nicht geschrieben (${f}) — er wird angehalten, der Bot antwortet dann nicht. Freien Speicherplatz prüfen, dann 'lifeagents update' erneut starten."
    elif ! svc_is_active "$KERN_UNIT_NAME" || svc_restart "$KERN_UNIT_NAME" 2>/dev/null; then return 0; fi
    env_upsert "$f" OWNER_CHAT_ID "$old"   # der Prozess kennt es noch; bleibt er an, sehen es doctor und der nächste Lauf nur hier
  fi
  _kern_off
}
_kern_skip() { warn "$1"; _kern_let_go; ! kern_required; }

# _kern_sync — Code, Definitionen und npm-Pakete nach $LA_KERN_DIR; Überzähliges geht, sonst lebte ein entferntes Werkzeug weiter.
#   rc 1 = Fehler. Jede Änderung hinterlässt restart.pending: Scheitert ein späterer Schritt, holt der nächste Lauf den Neustart nach.
_kern_sync() {
  local dst="$LA_KERN_DIR" want have f
  local rx='(provisioning/kern/(package\.json|src/.+)|packages/[^/]+/(manifest\.json|kern/.+|onboarding/sections\.json)|packages/core/build/(cards/emoji\.txt|stickers/[^/]+\.webp|app/(index\.html|ui_render\.js)))'
  want="$(cd "$KERN_TREE" && find provisioning/kern packages -regextype posix-extended -type f -regex "$rx" | LC_ALL=C sort)" || return 1
  [[ $'\n'"$want"$'\n' == *$'\nprovisioning/kern/src/main.ts\n'* ]] || return 1
  install -d -m 0755 "$dst" "$dst/provisioning" "$dst/packages" || return 1
  while IFS= read -r f; do
    cmp -s "$KERN_TREE/$f" "$dst/$f" && continue
    : > "$dst/restart.pending" && install -D -m 0644 "$KERN_TREE/$f" "$dst/$f" || return 1
  done <<<"$want"
  have="$(cd "$dst" && find provisioning packages ! -type d | LC_ALL=C sort)" || return 1
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    : > "$dst/restart.pending" && rm -f -- "$dst/$f" || return 1
  done <<<"$(LC_ALL=C comm -13 <(printf '%s\n' "$want") <(printf '%s\n' "$have"))"
  find "$dst/provisioning" "$dst/packages" -mindepth 1 -type d -empty -delete || return 1
  # Die Sperrdatei liegt im Ordner selbst: Das Umbenennen setzt beide zugleich.
  if ! cmp -s "$KERN_MODULES_SRC/package-lock.json" "$dst/node_modules/.kern-lock.json"; then
    : > "$dst/restart.pending" && rm -rf "$dst/node_modules.new" \
      && cp -R "$KERN_MODULES_SRC/node_modules" "$dst/node_modules.new" \
      && cp "$KERN_MODULES_SRC/package-lock.json" "$dst/node_modules.new/.kern-lock.json" \
      && chmod -R a+rX "$dst/node_modules.new" && rm -rf "$dst/node_modules" && mv "$dst/node_modules.new" "$dst/node_modules" || return 1
  fi
}

# _kern_cron_gate — setzt KERN_READY aus $crons und $installed (install_kern).
_kern_cron_gate() {
  local key
  KERN_READY='' KERN_BLOCKED=''
  for key in ${crons//,/ }; do
    [[ $'\n'"$installed"$'\n' != *$'\n'"${key%%.*}"$'\n'* ]] || KERN_READY="${KERN_READY:+$KERN_READY,}$key"
  done
}

# _kern_takeover — die Zeitpläne, die seit der vorigen kern.env dazukamen (KERN_READY), gelten ab jetzt: Einen gerade verstrichenen Termin holt
#   der Dienst sonst nach. Scheitert es, bleiben sie gesperrt (rc 1), der nächste Lauf versucht es erneut.
_kern_takeover() {
  local keys; keys="$(_kern_minus "$KERN_READY" "$(_kern_env_old KERN_CRONS_READY)")"
  KERN_PACKAGES="$moved"
  [ -n "$keys" ] || return 0
  ! _kern_sql "SELECT core.fn_schedule_sync('$(jq -cn --arg k "$keys" '{keys: ($k | split(",")), takeover: true}')'::jsonb)" >/dev/null || return 0
  KERN_READY="$(_kern_minus "$KERN_READY" "$keys")"; KERN_BLOCKED="$keys"
  return 1
}

# _kern_env_add <name> <wert> — an $KERN_ENV hängen, ohne Wert den Namen an $missing (aus _kern_env_build); _kern_env_take <datei> <name…>
#   dasselbe mit den Werten einer Datei.
_kern_env_add() { if [ -n "$2" ]; then KERN_ENV+="$1=$2"$'\n'; else missing="${missing:+$missing, }$1"; fi; }
_kern_env_take() {
  local f="$1" n; shift
  for n in "$@"; do _kern_env_add "$n" "$(read_env_value "$f" "$n" || true)"; done
}
_kern_gw_env() { printf '%s/gateway.env' "${LLM_GATEWAY_DIR:-/usr/local/lib/lifeagents-llm-gateway}"; }
# _kern_switch <name> [name in gateway.env] -> der Wert aus der Umgebung, core.env oder gateway.env; leer = nirgends. gateway.env zählt, solange es sie
#   gibt: Ein Test-Verbund, dessen core.env die Weichen noch nicht kennt, riefe sonst die echte Adresse.
_kern_switch() {
  local v="${!1:-}"
  [ -n "$v" ] || v="$(read_env_value "$(lifeagents_env_file core)" "$1" || true)"
  [ -n "$v" ] || v="$(read_env_value "$(_kern_gw_env)" "${2:-$1}" || true)"
  printf '%s' "$v"
}
# kern_switches_keep — Test-Weichen und Warmhalte-Stunden aus der Umgebung dieses Laufs nach core.env (provision.sh): Trennen, Koppeln und der Tick
#   schreiben kern.env neu und kennen diese Umgebung nicht. Nur Gesetztes und Gültiges; die Meldung zu Falschem macht der Nutzer des Wertes.
#   Die Weichen auch aus gateway.env, die Stunden dort nicht: Da steht auf jedem Gerät der Standard, in core.env gälte er für immer.
kern_switches_keep() {
  local n v core; core="$(lifeagents_env_file core)"
  for n in LIFEAGENTS_LLM_UPSTREAM:LLM_GATEWAY_UPSTREAM LIFEAGENTS_TELEGRAM_API:LLM_GATEWAY_TELEGRAM_API LLM_GATEWAY_KEEPALIVE_HOURS; do
    case "$n" in
      *:*) v="$(loopback_url "$(_kern_switch "${n%:*}" "${n#*:}")")" || continue; n="${n%:*}" ;;
      *) v="${!n:-}"; keepalive_hours_ok "$v" || continue ;;
    esac
    [ "$(read_env_value "$core" "$n" || true)" = "$v" ] || env_upsert "$core" "$n" "$v"
  done
}
# _kern_env_build — setzt KERN_ENV: der Inhalt von kern.env ohne das Ergebnis der Übernahme, nur mit den Namen von hier; rc 1 = etwas fehlt.
#   N8N_ENCRYPTION_KEY braucht der Dienst nicht. KERN_CRONS, KERN_AGENTS und KERN_INGRESS dürfen nie hinein: Die Schleife in compose.yml
#   überschriebe damit den Stand der Version.
_kern_env_build() {
  local missing='' core p n v
  KERN_ENV=''
  core="$(lifeagents_env_file core)"
  for n in DB_POSTGRESDB_DATABASE DB_POSTGRESDB_USER DB_POSTGRESDB_PASSWORD; do _kern_env_add "$n" "$(db_env_value "$n" || true)"; done
  _kern_env_take "$core" ANTHROPIC_API_KEY TELEGRAM_BOT_TOKEN KERN_SECRET CORE_RO_PASSWORD CONTEXT_RO_PASSWORD
  if [ -n "$missing" ]; then
    # Diese zwei kennt nur der Owner; alles andere legt ein Update neu an.
    case "$missing" in *TELEGRAM_BOT_TOKEN*|*ANTHROPIC_API_KEY*) v='nachtragen: lifeagents reconfigure core' ;; *) v="'lifeagents update' erneut starten" ;; esac
    warn "Für den Dienst kern fehlen Angaben: ${missing} — ${v}."; return 1
  fi
  _kern_env_take "$core" HOUSEHOLD_TIMEZONE GOOGLE_API_KEY
  # Nur der fertige Pfad: Aus INGRESS_ID_KEY sind alle Eingangs-Adressen ableitbar.
  _kern_env_add KERN_APP_PATH "$(_app_path)"
  # Die Sprache braucht nur kern_watch, wenn die Datenbank steht.
  KERN_ENV+="OWNER_CHAT_ID=$chat"$'\n'"OWNER_LANGUAGE=$(backup_kit_lang)"$'\n'
  for p in $installed; do
    [ "$p" != core ] || continue
    # shellcheck disable=SC2046  # Namen von Einstellungen, ein Wort je Zeile
    _kern_env_take "$(lifeagents_env_file "$p")" "${p^^}_RW_PASSWORD" "${p^^}_RO_PASSWORD" \
      $(jq -r '(.credentials // {}) | to_entries[] | select(.key != "_comment") | (.value.env // {}) | keys[]' "$KERN_TREE/packages/$p/manifest.json" 2>/dev/null)
  done
  # Im Zweifel nicht schreiben, sonst riefe ein Test-Verbund die echte Adresse.
  p="$(_kern_gw_env)"
  [ ! -e "$p" ] || { [ -f "$p" ] && [ -r "$p" ]; } || { warn "Einstellungen des LLM-Gateways nicht lesbar (${p})."; return 1; }
  v="$(_kern_switch LLM_GATEWAY_KEEPALIVE_HOURS)"
  if [ -n "$v" ] && ! keepalive_hours_ok "$v"; then warn "LLM_GATEWAY_KEEPALIVE_HOURS='$v' ungültig (0-48) — nehme 24."; v=24; fi
  _kern_env_add LLM_GATEWAY_KEEPALIVE_HOURS "${v:-24}"
  for n in LIFEAGENTS_LLM_UPSTREAM:LLM_GATEWAY_UPSTREAM:KERN_MODEL_URL LIFEAGENTS_TELEGRAM_API:LLM_GATEWAY_TELEGRAM_API:TELEGRAM_API_URL; do
    p="${n#*:}"; v="$(_kern_switch "${n%%:*}" "${p%:*}")"
    [ -n "$v" ] || continue
    v="$(loopback_url "$v")" || { warn "${n%%:*} ist keine Test-Adresse (http://127.0.0.1:<port>)."; return 1; }
    _kern_env_add "${p#*:}" "$v"
  done
}
# _kern_env_put <inhalt> — nach kern.env und zurücklesen; rc 1 = steht nicht so da (volle Platte, fehlende Gruppe).
_kern_env_put() {
  local f="$LA_KERN_DIR/kern.env"
  if printf '%s' "$1" | write_if_changed "$f" 0640 "root:${N8N_USER:-n8n}"; then : > "$LA_KERN_DIR/restart.pending"; fi
  [ "$(cat "$f" 2>/dev/null)" = "$1" ] && [ "$(stat -c '%a %U:%G' "$f")" = "640 root:${N8N_USER:-n8n}" ]
}
# _kern_env_write — kern.env aus _kern_env_build und dem Ergebnis der Übernahme, ohne Owner kein Zeitplan; rc 1 = nicht geschrieben.
_kern_env_write() {
  _kern_env_build || return 1
  # Scheitert es, geht der Dienst aus: Liefe er ohne gültige Datei weiter, sähe niemand mehr, welches Konto er kennt.
  _kern_env_put "${KERN_ENV}KERN_CRONS_READY=${chat:+$KERN_READY}"$'\n'"KERN_PACKAGES=$KERN_PACKAGES" || { _kern_off; return 1; }
}

# _kern_wait <versuche> <befehl> — bis der Befehl gelingt, dazwischen je 1 s; rc 1 = nie.
_kern_wait() {
  local _
  for _ in $(seq 1 "$1"); do "$2" && return 0; sleep 1; done
  return 1
}
_kern_health() { curl -fsS --max-time 2 -o /dev/null "http://127.0.0.1:${KERN_PORT}/health" 2>/dev/null; }
# _kern_app_listens — 0 = der App-Eingang (die Übersicht) lauscht. Vergleich statt `jq -e`, siehe rt_service_env.
_kern_app_listens() { [ "$(curl -fsS --max-time 2 "http://127.0.0.1:${KERN_PORT}/health" 2>/dev/null | jq -r '.app.listening == true' 2>/dev/null)" = true ]; }

# install_kern — rc 0 = läuft oder darf noch nicht laufen; rc 1 = ein Paket braucht ihn, und er läuft nicht oder nicht vollständig; rc 2 = er
#   läuft vollständig, nur holt er keine Nachrichten ab. Eine stumme Übersicht ist rc 1: Der Bot läuft, das Update gilt als unvollständig.
#   KERN_MISSING nennt dann, was fehlt (kern_part_name): overview = nur sie.
install_kern() {
  local crons chat installed moved rc=0 an=0 nicht="Einstellungen des Dienstes kern nicht geschrieben (${LA_KERN_DIR}/kern.env)."
  KERN_MISSING=kern
  lifeagents_db_name >/dev/null
  crons="$(rt_service_env kern KERN_CRONS)" || { _kern_skip "Beschreibung des Dienstes kern nicht lesbar (compose.yml) — nichts geändert."; return; }
  # Holt der Dienst die Nachrichten selbst ab, läuft er auch ohne Owner: Nur so kommt das Koppeln bei ihm an.
  ! kern_ingress_on || an=1
  cmp -s "$KERN_TREE/provisioning/kern/package-lock.json" "$KERN_MODULES_SRC/package-lock.json" \
    || { _kern_skip "Das Programm des Dienstes kern und seine mitgelieferten Bausteine stammen aus zwei Versionen — 'lifeagents update' erneut starten."; return; }
  chat="$(_kern_chat)" || { _kern_skip "Datenbank nicht lesbar — am Dienst kern nichts geändert."; return; }
  [ -n "$chat" ] || [ "$an" = 1 ] || { _kern_unpaired; return; }
  installed="$(_kern_installed)" || { _kern_skip "Datenbank nicht lesbar — am Dienst kern nichts geändert."; return; }
  # shellcheck disable=SC2086  # Paketnamen, ein Wort je Zeile
  moved="$(_kern_moved $installed)"
  _kern_sync || { _kern_skip "Dateien des Dienstes kern ließen sich nicht abgleichen (${LA_KERN_DIR})."; return; }
  _kern_cron_gate
  # Vor der Übernahme: Ohne kern.env merkt sich niemand, was übernommen ist.
  _kern_env_build || { _kern_skip "$nicht"; return; }
  _kern_takeover || rc=1
  # Noch einmal lesen: Wer seit dem ersten Lesen getrennt hat, wartet nur 30 s auf die Sperre.
  chat="$(_kern_chat)" || { _kern_skip "Datenbank nicht lesbar — Einstellungen des Dienstes kern nicht geändert."; return; }
  [ -n "$chat" ] || [ "$an" = 1 ] || { _kern_unpaired; return; }
  # Vor dem Schreiben: Nennt kern.env erst das neue Konto, sieht nach einem gescheiterten Stopp niemand mehr, dass der Prozess das alte kennt.
  _kern_let_go || { ! kern_required; return; }
  _kern_env_write || { _kern_skip "$nicht"; return; }
  # n8n hielte Port 5678, den der App-Eingang braucht; ein Rückweg oder ein halbes Update kann es wieder gestartet haben. Vor dem Stopp des Dienstes:
  # Geht es nicht, bleibt ein laufender unberührt. Nicht unter einer Version, die n8n noch braucht: Nach einem halben Rückweg laufen deren Programm
  # und VERSION schon wieder, die Befehle kommen noch aus diesem Baum.
  # shellcheck disable=SC1111  # deutsche Anführungszeichen („…“) in den Nutzertexten sind gewollt
  compose_needs_n8n "$LA_COMPOSE_FILE" || n8n_halt || { _kern_skip "Ein alter Teil deines Assistenten (n8n) ließ sich nicht anhalten. Den Rechner neu starten, dann noch einmal: „$(rt_master_cli_hint tty) update“."; return; }
  # Stopp und `up` statt enable_start_unit: `docker restart` übernähme eine geänderte compose.yml nicht, ein neues KERN_CRONS käme nie an.
  if [ -e "$LA_KERN_DIR/restart.pending" ] || [ "${UPGRADE_ACTIVE:-0}" -eq 1 ]; then
    kern_stop
    ! svc_is_active "$KERN_UNIT_NAME" || { _kern_skip "Dienst kern ließ sich nicht neu starten — er läuft mit dem alten Stand."; return; }
  fi
  # Mit eingetragener Webadresse schickt Telegram alles dorthin, und der Dienst löscht sie nie selbst. Nie drop_pending_updates: Es verwürfe, was
  # während des Einspielens geschrieben wurde. Ein Fehler ist nur eine Warnung, ob er empfängt, zeigt der Abruf unten.
  if [ "$an" = 1 ]; then _tg_post "$(owner_tg_token)" deleteWebhook '{}' || warn "Die bisherige Webadresse des Bots ließ sich bei Telegram nicht austragen (${TG_ERR:-ohne Grund}) — ob der Bot trotzdem empfängt, wird gleich geprüft."; fi
  svc_up "$KERN_UNIT_NAME" || { _kern_skip "Dienst kern ließ sich nicht starten. Diagnose: $(svc_logs_hint "$KERN_UNIT_NAME" 50)"; return; }
  rm -f "$LA_KERN_DIR/restart.pending"
  _kern_wait 60 _kern_health || { _kern_skip "Dienst kern antwortet nicht. Diagnose: $(svc_logs_hint "$KERN_UNIT_NAME" 50)"; return; }
  # shellcheck disable=SC1111  # deutsche Anführungszeichen („…“) in den Nutzertexten sind gewollt
  if ! compose_needs_n8n "$LA_COMPOSE_FILE" && ! _kern_wait 15 _kern_app_listens; then
    [ "$rc" -ne 0 ] || KERN_MISSING=overview
    warn "Der Bot läuft, aber die Übersicht öffnet sich nicht. Noch einmal versuchen: „$(rt_master_cli_hint tty) update“. Diagnose: $(svc_logs_hint "$KERN_UNIT_NAME" 50)"; rc=1
  fi
  # 90 s: Eine eben gelöste Webadresse bemerkt der Dienst erst bei seiner nächsten Prüfung, bis zu 60 s später.
  if [ "$an" = 1 ]; then
    _kern_wait 90 kern_receives || { KERN_MISSING=kern; _kern_skip "Der Dienst kern läuft, holt aber keine Nachrichten ab, der Bot antwortet vielleicht nicht — 'lifeagents doctor' zeigt den Stand." && return 0
      [ "$rc" -eq 0 ] && [ -z "$KERN_BLOCKED" ] && return 2; return 1; }
  fi
  if [ -n "$KERN_BLOCKED" ]; then warn "Zeitpläne nicht freigegeben, sie laufen noch nicht: ${KERN_BLOCKED//,/, } — 'lifeagents doctor' zeigt den Stand, 'lifeagents update' versucht es erneut."; rc=1; KERN_MISSING=kern; fi
  [ "$rc" -ne 0 ] || ok "Dienst kern Health OK (http://127.0.0.1:${KERN_PORT}/health)."
  return "$rc"
}

# _kern_key_rejected -> der Satz für den Owner, wenn Telegram den Bot-Schlüssel ablehnt; sonst rc 1.
_kern_key_rejected() {
  # shellcheck source=master_swap.sh
  declare -F telegram_rejects_key >/dev/null || . "$(dirname "${BASH_SOURCE[0]}")/master_swap.sh"
  telegram_rejects_key || return 1
  # shellcheck disable=SC1111  # deutsche Anführungszeichen („…“) in den Nutzertexten sind gewollt
  printf 'Der Bot empfängt nichts: Telegram lehnt den Schlüssel (Token) des Bots ab — den aktuellen von BotFather eintragen: „%s reconfigure core“' "$(rt_master_cli_hint tty)"
}

# install_kern_run — install_kern im Installer (provision.sh, vor install_cli und upgrade_finish), dazu, was ein Fehler für den ganzen Lauf heißt.
#   Hört nach einem Update niemand auf den Bot, endet der Lauf hier: Nur mit dem Merkzettel bleiben zweiter Versuch und Rückweg offen. Ein Rückweg,
#   dem nur der Empfang fehlt, ist dagegen eingespielt, und BOT_WAIT übernimmt (_ur_rollback_done): Ein zweites `rollback` hülfe nicht. Alles andere
#   heißt unvollständig, auch bei der Erstinstallation: Dort führt kein Weg zurück, und ohne CLI wäre sie schlechter dran. Ebenso bei einem
#   abgelehnten Bot-Schlüssel: Den ändert nur `reconfigure core`, und das sperrt der Merkzettel (installed_release_guard).
# shellcheck disable=SC1111  # deutsche Anführungszeichen („…“) in den Nutzertexten sind gewollt
install_kern_run() {
  local rc=0 back='' cli key
  install_kern || rc=$?
  [ "$rc" -ne 0 ] || return 0
  if [ "$(_swap_get MODE)" = rollback ] || { [ -n "$(_rb_get KEEP_DB)" ] && [ "$(_rb_get FROM_RELEASE)" = "${RELEASE_TAG:-}" ]; }; then back=1; fi
  if [ -n "$back" ]; then [ "$rc" -ne 2 ] || return 0
  elif [ -f "$UPGRADE_MARKER" ] && kern_ingress_on && ! kern_receives; then
    if key="$(_kern_key_rejected)"; then warn "$key"
    else
      cli="$(rt_master_cli_hint tty)"; ! upgrade_can_rollback || back=" Zurück auf die vorige Version: „${cli} rollback“."
      die "Nach dem Update empfängt der Bot keine Nachrichten, deshalb ist es nicht abgeschlossen. Noch einmal versuchen: „${cli} update“.${back} Woran es liegt, zeigt „${cli} doctor“."
    fi
  fi
  FAILED_PACKAGES="${FAILED_PACKAGES:+$FAILED_PACKAGES, }$(kern_part_name)"
}

# kern_part_name [<sprache>] -> was am Dienst fehlt (KERN_MISSING), als Name in FAILED_PACKAGES, dort deutsch wie die Paketnamen (Abschluss-Übersicht im Terminal). Nie
#   leer, sonst zählte der Ausfall nicht; ohne „, “, das trennt dort die Einträge.
kern_part_name() { local t; t="$(pkg_text core "update.part.${KERN_MISSING:-kern}" "${1:-de}")"; printf '%s' "${t:-Dienst kern}"; }
# kern_part_report <FAILED_PACKAGES> -> dieselbe Liste für den Chat, der Dienst (immer der letzte Eintrag) in der Sprache des Owners.
kern_part_report() {
  local rest KERN_MISSING
  # Erst der ganze Dienst: Sein Name endet im Deutschen wie der der Übersicht.
  for KERN_MISSING in kern overview; do
    rest="${1%"$(kern_part_name)"}"
    if [ "$rest" != "$1" ]; then printf '%s%s' "$rest" "$(kern_part_name "$(backup_kit_lang)")"; return 0; fi
  done
  printf '%s' "$1"
}

# _kern_leave_alone — 0 = der Dienst bleibt, wie er ist: Mitten in einem Versionswechsel gehört compose.yml schon zum laufenden master, Code und
#   Datenbank noch zu VERSION. Holt der Dienst Nachrichten ab, bekäme der Bot sonst zwei Empfänger oder keinen. Nur ein getrenntes Konto vergisst
#   er trotzdem sofort. Ein Update ruft install_kern direkt. Nicht vergleichbar (dev, Docker antwortet nicht): kein Wechsel erkennbar.
_kern_leave_alone() {
  local have run cmd what='Ein Update ist noch nicht fertig'
  kern_ingress_on || return 1
  have="$(head -n1 "$(lifeagents_version_marker)" 2>/dev/null)"; run="$(rt_master_release_tag)" || return 1
  case "$(release_cmp "$have" "$run")" in 1|-1) ;; *) return 1 ;; esac
  _kern_let_go
  # In einer Teilschale: Mit upgrade_guard.sh startete kern_start den Dienst danach anders.
  # shellcheck source=upgrade_guard.sh
  cmd="$(. "$(dirname "${BASH_SOURCE[0]}")/upgrade_guard.sh"; upgrade_next_cmd)"
  [ "$cmd" != rollback ] || what='Ein Rückweg auf die vorige Version ist noch nicht fertig'
  # shellcheck disable=SC1111  # deutsche Anführungszeichen („…“) in den Nutzertexten sind gewollt
  warn "${what}. Bis dahin wirkt deine Änderung vielleicht noch nicht überall. Bring das jetzt zu Ende: „$(rt_master_cli_hint tty) ${cmd}“."
}

# _pkg_kern_sync — install_kern für die CLI, immer rc 0. Mit Update-Sperre: Die Paket-Befehle nehmen selbst keine, und der Abgleich
#   startete den Dienst sonst mitten in der Sicherung oder im Umbau eines Updates aus dem Chat.
_pkg_kern_sync() {
  _pkg_resolve_env
  (
    update_lock_acquire 30 || { _kern_let_go
      warn "Dienst kern nicht abgeglichen: Gerade läuft ein Update (es holt das am Ende nach) oder eine Sicherung (dann danach 'lifeagents update')."; exit 0; }
    _kern_leave_alone || install_kern
  ) || warn "Dienst kern läuft nicht oder nicht vollständig — lifeagents doctor"
}

# kern_watch — Schritt des Minuten-Laufs (update_tick): Antwortet der Dienst zehnmal in Folge nicht, oder antwortet er und liefert nur die
#   Übersicht nicht aus, erfährt es der Owner, je Ausfall einmal. Eine Version ohne App-Eingang nennt ihn in /health nicht. Immer rc 0.
kern_watch() {
  local health app=0
  if ! health="$(curl -fsS --max-time 2 "http://127.0.0.1:${KERN_PORT}/health" 2>/dev/null)"; then
    _kern_watch_step KERN_DOWN 1 "Dienst kern antwortet seit 10 Minuten nicht." heartbeat.alert.kern.compose teil-ausgefallen
    # Damit ist „in Folge“ für die Übersicht vorbei; gemeldet bleibt gemeldet, sonst käme dieselbe Nachricht nach dem Neustart noch einmal.
    case "$(read_env_value "$UPDATE_TICK_STATE" APP_DOWN || true)" in ''|0|told) ;; *) env_upsert "$UPDATE_TICK_STATE" APP_DOWN 0 || true ;; esac
    return 0
  fi
  _kern_watch_step KERN_DOWN 0
  [ "$(jq -r '.app.listening' <<<"$health" 2>/dev/null || true)" != false ] || app=1
  _kern_watch_step APP_DOWN "$app" "Die Übersicht wird seit 10 Minuten nicht ausgeliefert, der Chat geht." heartbeat.alert.overview.compose uebersicht-ausgefallen
}
# _kern_watch_step <zähler> <1 = Ausfall> [<Protokoll-Satz> <Text-Schlüssel> <Anker der Hilfe-Seite>] — gesendet wird nur im Erinnerungs-Fenster;
#   ohne gekoppeltes Konto zählt nichts. Direkt an Telegram, denn der Dienst kann selbst stehen. Der Zähler in UPDATE_TICK_STATE = Fehlversuche in
#   Folge oder told; keine Uhrzeit, damit eine gestellte Uhr nichts auslöst.
_kern_watch_step() {
  local n chat='' lang text
  n="$(read_env_value "$UPDATE_TICK_STATE" "$1" || true)"
  if [ "$2" = 0 ] || { [ "$n" != told ] && { ! update_lock_free 5 || ! kern_required || { chat="$(_kern_chat)" && [ -z "$chat" ]; }; }; }; then
    case "$n" in ''|0) ;; *) env_upsert "$UPDATE_TICK_STATE" "$1" 0 || true ;; esac
    return 0
  fi
  [ "$n" != told ] || return 0
  [[ "$n" =~ ^[0-9]+$ ]] || n=0
  n=$((n + 1))
  # Lässt sich der Stand nicht speichern, ginge auch told verloren, und die Nachricht käme jede Minute.
  env_upsert "$UPDATE_TICK_STATE" "$1" "$n" || return 0
  [ "$n" -ge 10 ] || return 0
  [ "$n" -ne 10 ] || warn "$3 Diagnose: $(svc_logs_hint "$KERN_UNIT_NAME" 50)"
  # Ohne lesbare Datenbank wird gesendet: Dann steht mehr als dieser Dienst, und nur kern.env nennt Konto und Sprache.
  [ "$(_kern_sql 'SELECT core.fn_in_reminder_window()' 2>/dev/null || true)" != f ] || return 0
  lang="$(backup_kit_lang)"
  chat="$(_kern_chat)" || { chat="$(_kern_env_old OWNER_CHAT_ID)"; lang="$(_kern_env_old OWNER_LANGUAGE)"; }
  text="$(pkg_text core "$4" "${lang:-de}")"
  text="${text//"{help_url}"/"$(lifeagents_help_url "$5")"}"
  if OWNER_CHAT_ID="$chat" notify_owner_telegram "$text"; then env_upsert "$UPDATE_TICK_STATE" "$1" told || true; fi
  return 0
}

# kern_doctor -> Zeilen <pass|warn|red>\t<text> für doctor.sh; nur lesend, immer rc 0. Braucht upgrade_guard.sh.
kern_doctor() {
  local bad=warn folge='noch nutzt ihn kein Paket' f="$LA_KERN_DIR/kern.env" secret chat health crons installed key keys st at an=0 ohne=0 blind=0 hilft
  _kern_line() { printf '%s\t%s\n' "$1" "$2"; }
  [ "$(id -u)" -eq 0 ] || { _kern_line warn "Dienst kern nicht geprüft (braucht root)"; return 0; }
  lifeagents_db_name >/dev/null
  crons="$(rt_service_env kern KERN_CRONS)" || blind=1
  ! kern_ingress_on || an=1
  if kern_required; then bad=red; folge='Antworten und Erinnerungen können ausbleiben'; fi
  secret="$(read_env_value "$(lifeagents_env_file core)" KERN_SECRET || true)"
  if [ -z "$secret" ]; then _kern_line red "KERN_SECRET fehlt in core.env — 'lifeagents update' erneut starten"
  elif [ -s "$f" ] && [ "$(_kern_env_old KERN_SECRET)" != "$secret" ]; then
    _kern_line red "KERN_SECRET in kern.env weicht von core.env ab — 'lifeagents update' erneut starten"
  fi
  if chat="$(_kern_chat)"; then
    if [ "$an$blind" != 00 ] && [ -s "$f" ] && [ -n "$chat" ] && [ -z "$(_kern_env_old OWNER_CHAT_ID)" ]; then
      ohne=1; _kern_line warn "Dienst kern kennt dein Telegram-Konto noch nicht, Zeitpläne laufen noch nicht — 'lifeagents update' erneut starten"
    elif [ -s "$f" ] && [ "$(_kern_env_old OWNER_CHAT_ID)" != "$chat" ]; then
      _kern_line "$bad" "Dienst kern kennt noch das getrennte Telegram-Konto — 'lifeagents update' erneut starten"; return 0
    fi
    if [ -z "$chat" ]; then
      ohne=1
      # Immer grün: Bis zum Koppeln ist das der normale Stand jeder Installation.
      [ "$an$blind" != 00 ] || { _kern_line pass "Dienst kern startet, sobald ein Telegram-Konto gekoppelt ist"; return 0; }
    fi
  fi
  # Leer hieße hier „nichts zu prüfen“: Ohne diese Zeile bliebe ein stummer Bot grün.
  [ "$blind" = 0 ] || _kern_line warn "Dienst kern: Empfang und Zeitpläne nicht geprüft, seine Beschreibung (compose.yml) ist nicht lesbar — 'lifeagents update' erneut starten"
  [ -s "$f" ] || { _kern_line "$bad" "Dienst kern wartet, kern.env fehlt — 'lifeagents update' erneut starten"; return 0; }
  rt_container_up "$LA_KERN_CONTAINER" || { _kern_line "$bad" "Dienst kern läuft nicht — ${folge}. Diagnose: $(svc_logs_hint "$KERN_UNIT_NAME" 50)"; return 0; }
  health="$(curl -fsS --max-time 5 "http://127.0.0.1:${KERN_PORT}/health" 2>/dev/null)" \
    || { _kern_line "$bad" "Dienst kern antwortet nicht — ${folge}. Diagnose: $(svc_logs_hint "$KERN_UNIT_NAME" 50)"; return 0; }
  _kern_line pass "Dienst kern Health OK"
  st="$(jq -r '.problems // 0' <<<"$health")"
  [ "$st" = 0 ] || _kern_line warn "Dienst kern meldet ${st} Problem(e) beim Start. Diagnose: $(svc_logs_hint "$KERN_UNIT_NAME" 50)"
  if [ "$an" = 1 ]; then
    if kern_receives; then _kern_line pass "Der Bot holt Nachrichten bei Telegram ab"
    elif key="$(_kern_key_rejected)"; then _kern_line red "$key"
    else
      # Bei einem offenen Rückweg, oder wenn der Bot seit einem fertigen wartet, brächte `update` die Version zurück, von der man gerade weg wollte.
      # shellcheck disable=SC1111  # deutsche Anführungszeichen („…“) in den Nutzertexten sind gewollt
      if [ "$(upgrade_next_cmd)" = rollback ]; then hilft="erst den Rückweg zu Ende bringen: „$(rt_master_cli_hint tty) rollback“"
      elif bot_wait_tag >/dev/null; then hilft="neu anwenden: „$(rt_master_cli_hint tty) reconfigure core“ (dort „Unverändert neu anwenden“)"
      else hilft="noch einmal starten: „$(rt_master_cli_hint tty) update“"; fi
      at="$(jq -r '.ingress.last_ok_at // ""' <<<"$health")"
      [ -z "$at" ] || at="zuletzt am $(TZ="$(read_env_value "$(lifeagents_env_file core)" HOUSEHOLD_TIMEZONE || true)" date -d "$at" '+%d.%m.%Y %H:%M Uhr')"
      _kern_line red "$(jq -r --arg at "${at:-bisher noch nie}" --arg hilft "$hilft" --arg log "$(svc_logs_hint "$KERN_UNIT_NAME" 50)" '.ingress
        | if .blocked == "webhook_set" then "Nachrichten kommen vielleicht nicht an: Bei Telegram ist für den Bot noch eine alte Internet-Adresse eingetragen — \($hilft)"
          else "Der Bot empfängt nichts" + (if .blocked == "conflict" then ": Ein anderes System nutzt denselben Bot, etwa eine alte Installation — den Bot dort ausschalten"
          elif (.agents_missing // []) != [] then ": Es fehlen Teile des Assistenten (\(.agents_missing | join(", "))) — \($hilft)"
          else ", \($at) — Internetverbindung prüfen. Diagnose: \($log)" end) end' <<<"$health")"
    fi
  fi
  [ "$ohne" = 0 ] || return 0   # kennt der Dienst keinen Owner, läuft kein Zeitplan, und keiner davon fehlt

  keys="$(jq -r '.cron_keys[]?.key' <<<"$health")"
  installed="$(_kern_installed 2>/dev/null)" || { _kern_line warn "Dienst kern: Zeitpläne und Stand der Läufe nicht geprüft, die Datenbank ist nicht lesbar"; return 0; }
  for key in ${crons//,/ }; do
    [[ $'\n'"$installed"$'\n' == *$'\n'"${key%%.*}"$'\n'* ]] || continue
    [[ $'\n'"$keys"$'\n' != *$'\n'"$key"$'\n'* ]] || continue
    _kern_line red "Zeitplan ${key} läuft nicht — 'lifeagents update' erneut starten"
  done

  st="$(jq -c '{keys: (.cron_keys // [])}' <<<"$health")"
  if st="$(_kern_sql "SELECT core.fn_kern_status('${st}'::jsonb)" 2>/dev/null)"; then
    jq -r '(.crons[] | select(.enabled != false and .ok == false) | "warn\tZeitplan \(.key): letzter Lauf gescheitert (\(.error_code // "ohne Code")) — lifeagents runs --errors"),
      (select(.failed_recent > 0) | "warn\tDienst kern: gescheiterte Läufe in \(.failed_window_h) h: \(.failed_recent) — lifeagents runs --errors"),
      (select(.running_over_1h > 0) | "warn\tDienst kern: Läufe, die schon über eine Stunde dauern: \(.running_over_1h) — lifeagents runs -n 200")' <<<"$st"
  else _kern_line warn "Dienst kern: Stand der Läufe nicht lesbar"; fi
  return 0
}
