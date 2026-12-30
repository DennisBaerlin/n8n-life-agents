# install_kern.sh — den Dienst kern (provisioning/kern: Agenten, Karten und Zeitpläne ohne n8n) auf diesem Gerät abgleichen.
# Gesourct von provision.sh, doctor.sh, lifeagents.tpl und dem Minuten-Lauf (update_runner.sh). Für andere Dateien: install_kern,
# install_kern_run, kern_required, _pkg_kern_sync, kern_watch, kern_doctor.
#
# Zwei Listen verhindern doppelte Zeitpläne: KERN_CRONS (compose.yml) sagt, was diese Version erlaubt; KERN_CRONS_READY (kern.env, von
# hier) sagt, was auf diesem Gerät frei ist: Paket installiert und n8n-Fassung nachweislich weg. Es läuft nur die Schnittmenge.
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
  local rx='(provisioning/kern/(package\.json|src/.+)|packages/[^/]+/(manifest\.json|kern/.+|onboarding/sections\.json)|packages/core/build/(cards/emoji\.txt|stickers/[^/]+\.webp))'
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

# _kern_n8n_code <id> -> HTTP-Code von GET /api/v1/workflows/<id>; leer = keine Antwort oder kein Schlüssel.
_kern_n8n_code() {
  local key code
  key="${N8N_API_KEY:-$(read_env_value "$(lifeagents_env_file core)" N8N_API_KEY || true)}"
  [ -n "$key" ] || return 0
  code="$(n8n_api_curl "$key" "${N8N_URL:-http://127.0.0.1:${N8N_PORT:-5678}}/api/v1/workflows/$1" -sS --max-time 10 -o /dev/null -w '%{http_code}' 2>/dev/null || true)"
  printf '%s' "${code#000}"
}
# _kern_n8n_state <pkg>.<cron> -> wo die n8n-Fassung eines Zeitplans steht: weg | da | unklar (keine klare Antwort) | nie (gab es nicht,
#   retired_workflows.kern_new) | unbekannt (kein Grabstein nennt ihn).
_kern_n8n_state() {
  local mf="$KERN_TREE/packages/${1%%.*}" ids id state=weg
  if compgen -G "$mf/workflows/*.cron_${1#*.}.json" >/dev/null; then printf da; return 0; fi
  mf="$mf/manifest.json"
  ids="$(jq -r --arg k "$1" '(.retired_workflows.list // [])[] | select(.kern_cron == $k) | .id' "$mf" 2>/dev/null || true)"
  if [ -z "$ids" ]; then
    if jq -e --arg k "$1" '(.retired_workflows.kern_new // []) | any(. == $k)' "$mf" >/dev/null 2>&1; then printf nie; else printf unbekannt; fi
    return 0
  fi
  for id in $ids; do
    case "$(_kern_n8n_code "$id")" in 404) ;; 200) printf da; return 0 ;; *) state=unklar ;; esac
  done
  printf '%s' "$state"
}

# _kern_cron_gate — setzt KERN_READY und KERN_BLOCKED aus $crons und $installed (install_kern). Im Zweifel startet ein neuer Zeitplan nicht.
#   Ein schon freigegebener bleibt es ohne klare Antwort: Seine n8n-Fassung war nachweislich weg, zurück bringt sie nur der Rückweg, und
#   der löscht kern.env. Sonst schaltete ein Aussetzer von n8n alle umgezogenen Zeitpläne ab.
_kern_cron_gate() {
  local key state old; old="$(_kern_env_old KERN_CRONS_READY)"
  KERN_READY='' KERN_BLOCKED=''
  for key in ${crons//,/ }; do
    [[ $'\n'"$installed"$'\n' == *$'\n'"${key%%.*}"$'\n'* ]] || continue
    state="$(_kern_n8n_state "$key")"
    if [ "$state" = unklar ] && [[ ",$old," == *",$key,"* ]]; then
      warn "Zeitplan ${key}: n8n gab keine klare Antwort — er bleibt im Dienst kern."; state=weg
    fi
    case "$state" in
      weg|nie) KERN_READY="${KERN_READY:+$KERN_READY,}$key" ;;
      *) KERN_BLOCKED="${KERN_BLOCKED:+$KERN_BLOCKED,}$key" ;;
    esac
  done
}

# _kern_tell <messages> — die Hinweise aus agent.fn_expire_n8n_cards senden (Text fertig übersetzt), je Chat einmal.
_kern_tell() {
  local row token; token="$(owner_tg_token)"
  while IFS= read -r row; do
    [ -n "$row" ] || continue
    tg_api_curl "$token" sendMessage -fsS --max-time 20 -o /dev/null --data-urlencode "disable_notification=$(owner_tg_silent)" \
      --data-urlencode "chat_id=$(jq -r .chat_id <<<"$row")" --data-urlencode "text=$(jq -r .text <<<"$row")" >/dev/null 2>&1 || warn "Ein Hinweis auf eine abgelaufene Karte ließ sich nicht senden."
  done <<<"$(jq -c '.messages[]' <<<"$1")"
}

# _kern_drain — laufende Antworten von n8n zu Ende kommen lassen (_upg_drain).
_kern_drain() {
  # shellcheck source=upgrade_guard.sh
  declare -F _upg_drain >/dev/null || . "$(dirname "${BASH_SOURCE[0]}")/upgrade_guard.sh"
  # Diese zwei setzt nur der Installer.
  : "${N8N_OWNER_ENV_FILE:=$(lifeagents_env_file core)}" "${N8N_PORT:=5678}"
  _upg_drain
}
_kern_gateway_ok() { curl -fsS --max-time 2 -o /dev/null http://127.0.0.1:8090/__health 2>/dev/null; }
# _kern_usage_import — die Kosten-Mitschrift des LLM-Gateways ganz nach core.llm_usage, von vorn: Der Zeiger aus core.fn_import_llm_usage nimmt die
#   jüngste Zeile der Tabelle, und die füllt der Dienst selbst; was von n8n noch fehlt, überspränge er. Doppeltes übergeht die fn. Nie fatal.
_kern_usage_import() {
  local page rows after='' next
  _kern_wait 20 _kern_gateway_ok || true
  while :; do
    # Über stdin: Eine Seite ist länger, als ein Argument sein darf.
    if ! page="$(curl -fsS --max-time 20 "http://127.0.0.1:8090/__usage?after=$after" 2>/dev/null)" || ! rows="$(jq -c '{rows}' <<<"$page" 2>/dev/null)" \
      || ! { psql_setvar la_usage "$rows"; echo "SELECT core.fn_import_llm_usage(:'la_usage'::jsonb);"; } | psql_superuser_driver >/dev/null 2>&1; then
      warn "Die Kosten der letzten Tage ließen sich nicht ganz übernehmen — die Kosten-Übersicht zeigt dafür vielleicht zu wenig."; return 0
    fi
    next="$(jq -r 'if .has_more then .next_after // "" else "" end' <<<"$page")"
    if [ -z "$next" ] || [ "$next" = "$after" ]; then return 0; fi
    after="$next"
  done
}

# _kern_takeover — die Zeitpläne, die seit der vorigen kern.env dazukamen (KERN_READY), übernimmt der Dienst von n8n. Lag ein Paket auf diesem
#   Gerät wirklich in n8n, steht n8n dafür einmal still: Ein gelöschter Zeitplan liefe sonst in seinem Speicher weiter, und alte Karten gäben
#   noch frei. Das sagt nur der Vermerk aus retire_workflows (deploy_workflows.sh), nie kern.env: Sie fehlt auch beim ersten
#   Einrichten und nach jedem Trennen, und abgelaufen sind danach die Karten aller Pakete. Er liegt in var_la, denn kern_code nimmt schon
#   ein Abbau ohne Daten mit. Scheitert etwas, läuft n8n trotzdem wieder, das Neue bleibt gesperrt (rc 1), der nächste Lauf versucht es erneut.
_kern_takeover() {
  local keys pkgs='' p res rc=0 note="${UPGRADE_STATE_DIR:-/var/lib/lifeagents}/kern-takeover"
  keys="$(_kern_minus "$KERN_READY" "$(_kern_env_old KERN_CRONS_READY)")"
  for p in ${moved//,/ }; do [ ! -e "$note.$p" ] || pkgs="${pkgs:+$pkgs,}$p"; done
  KERN_PACKAGES="$moved"
  [ -n "$keys$pkgs" ] || return 0
  if [ -n "$pkgs" ]; then
    log "Der Assistent antwortet jetzt kurz nicht, höchstens ein paar Minuten: Ein Teil von ihm zieht intern um (${pkgs//,/, }). Karten im Chat, die noch auf eine Antwort warten, verfallen; danach einfach noch einmal schreiben ..."
    _kern_drain
    svc_stop n8n && ! svc_is_active n8n || rc=1
    if [ "$rc" -eq 0 ]; then
      if res="$(_kern_sql "SELECT agent.fn_expire_n8n_cards('{}'::jsonb)")"; then _kern_tell "$res"; else rc=1; fi
    fi
    # Das Gateway hielte die Prompt-Anfänge der gelöschten Agenten sonst noch bis zu 24 Stunden warm (Keep-Alive, nur im Speicher): bezahlt und
    # nach diesem einen Einlesen in keiner Kosten-Übersicht.
    [ ! -e "$note.core" ] || svc_restart lifeagents-llm-gateway || warn "Das KI-Gateway ließ sich nicht neu starten — die Kosten-Übersicht zeigt für heute vielleicht etwas zu wenig."
    svc_start n8n && wait_n8n_health || rc=1
    [ ! -e "$note.core" ] || _kern_usage_import
  fi
  if [ "$rc" -eq 0 ] && [ -n "$keys" ]; then
    _kern_sql "SELECT core.fn_schedule_sync('$(jq -cn --arg k "$keys" '{keys: ($k | split(",")), takeover: true}')'::jsonb)" >/dev/null || rc=1
  fi
  if [ "$rc" -eq 0 ]; then
    for p in ${pkgs//,/ }; do rm -f "$note.$p"; done
    return 0
  fi
  KERN_READY="$(_kern_minus "$KERN_READY" "$keys")"; KERN_PACKAGES="$(_kern_minus "$moved" "$pkgs")"
  if [ -n "$keys" ]; then KERN_BLOCKED="${KERN_BLOCKED:+$KERN_BLOCKED,}$keys"; fi
  warn "Die Übernahme von n8n ist gescheitert — der nächste Lauf ('lifeagents update') versucht es erneut."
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
#   Die Weichen auch aus gateway.env, darum vor install_llm_gateway: Ohne die Umgebung schreibt es die Datei ohne sie neu. Die Stunden dort nicht:
#   Da steht auf jedem Gerät der Standard, in core.env gälte er für immer.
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

# install_kern — rc 0 = läuft oder darf noch nicht laufen; rc 1 = ein Paket braucht ihn, und er läuft nicht oder nicht vollständig; rc 2 = er
#   läuft vollständig, nur holt er keine Nachrichten ab.
install_kern() {
  local crons chat installed moved rc=0 an=0 nicht="Einstellungen des Dienstes kern nicht geschrieben (${LA_KERN_DIR}/kern.env)."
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
  # Vor der Übernahme: Ohne kern.env merkt sich niemand, was übernommen ist, und n8n stünde bei jedem Lauf wieder still.
  _kern_env_build || { _kern_skip "$nicht"; return; }
  _kern_takeover || rc=1
  # Noch einmal lesen: Die Übernahme dauert Minuten, und wer in der Zeit trennt, wartet nur 30 s auf die Sperre.
  chat="$(_kern_chat)" || { _kern_skip "Datenbank nicht lesbar — Einstellungen des Dienstes kern nicht geändert."; return; }
  [ -n "$chat" ] || [ "$an" = 1 ] || { _kern_unpaired; return; }
  # Vor dem Schreiben: Nennt kern.env erst das neue Konto, sieht nach einem gescheiterten Stopp niemand mehr, dass der Prozess das alte kennt.
  _kern_let_go || { ! kern_required; return; }
  _kern_env_write || { _kern_skip "$nicht"; return; }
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
  # 90 s: Eine eben gelöste Webadresse bemerkt der Dienst erst bei seiner nächsten Prüfung, bis zu 60 s später.
  if [ "$an" = 1 ]; then
    _kern_wait 90 kern_receives || { _kern_skip "Der Dienst kern läuft, holt aber keine Nachrichten ab, der Bot antwortet vielleicht nicht — 'lifeagents doctor' zeigt den Stand." && return 0
      [ "$rc" -eq 0 ] && [ -z "$KERN_BLOCKED" ] && return 2; return 1; }
  fi
  if [ -n "$KERN_BLOCKED" ]; then warn "Zeitpläne nicht freigegeben, sie laufen nicht im Dienst kern: ${KERN_BLOCKED//,/, } — 'lifeagents doctor' zeigt den Stand, 'lifeagents update' versucht es erneut."; rc=1; fi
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

# kern_part_name [<sprache>] -> Name des Dienstes in FAILED_PACKAGES, dort deutsch wie die Paketnamen (Abschluss-Übersicht im Terminal). Nie
#   leer, sonst zählte der Ausfall nicht; ohne „, “, das trennt dort die Einträge.
kern_part_name() { local t; t="$(pkg_text core update.part.kern "${1:-de}")"; printf '%s' "${t:-Dienst kern}"; }
# kern_part_report <FAILED_PACKAGES> -> dieselbe Liste für den Chat, der Dienst (immer der letzte Eintrag) in der Sprache des Owners.
kern_part_report() {
  local rest="${1%"$(kern_part_name)"}"
  if [ "$rest" = "$1" ]; then printf '%s' "$1"; else printf '%s%s' "$rest" "$(kern_part_name "$(backup_kit_lang)")"; fi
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

# kern_watch — Schritt des Minuten-Laufs (update_tick): Antwortet der Dienst zehnmal in Folge nicht, erfährt es der Owner, je Ausfall einmal
#   und nur im Erinnerungs-Fenster; ohne gekoppeltes Konto zählt nichts. Direkt an Telegram, denn n8n und der Dienst können selbst stehen.
#   KERN_DOWN in UPDATE_TICK_STATE = Fehlversuche in Folge oder told; Zähler statt Uhrzeit, damit eine gestellte Uhr nichts auslöst. Immer rc 0.
kern_watch() {
  local n chat='' lang text
  n="$(read_env_value "$UPDATE_TICK_STATE" KERN_DOWN || true)"
  if _kern_health || { [ "$n" != told ] && { ! update_lock_free 5 || ! kern_required || { chat="$(_kern_chat)" && [ -z "$chat" ]; }; }; }; then
    case "$n" in ''|0) ;; *) env_upsert "$UPDATE_TICK_STATE" KERN_DOWN 0 || true ;; esac
    return 0
  fi
  [ "$n" != told ] || return 0
  [[ "$n" =~ ^[0-9]+$ ]] || n=0
  n=$((n + 1))
  # Lässt sich der Stand nicht speichern, ginge auch told verloren, und die Nachricht käme jede Minute.
  env_upsert "$UPDATE_TICK_STATE" KERN_DOWN "$n" || return 0
  [ "$n" -ge 10 ] || return 0
  [ "$n" -ne 10 ] || warn "Dienst kern antwortet seit 10 Minuten nicht. Diagnose: $(svc_logs_hint "$KERN_UNIT_NAME" 50)"
  # Ohne lesbare Datenbank wird gesendet: Dann steht mehr als dieser Dienst, und nur kern.env nennt Konto und Sprache.
  [ "$(_kern_sql 'SELECT core.fn_in_reminder_window()' 2>/dev/null || true)" != f ] || return 0
  lang="$(backup_kit_lang)"
  chat="$(_kern_chat)" || { chat="$(_kern_env_old OWNER_CHAT_ID)"; lang="$(_kern_env_old OWNER_LANGUAGE)"; }
  text="$(pkg_text core heartbeat.alert.kern.compose "${lang:-de}")"
  text="${text//"{help_url}"/"$(lifeagents_help_url)#teil-ausgefallen"}"
  if OWNER_CHAT_ID="$chat" notify_owner_telegram "$text"; then env_upsert "$UPDATE_TICK_STATE" KERN_DOWN told || true; fi
  return 0
}

# kern_doctor -> Zeilen <pass|warn|red>\t<text> für doctor.sh; nur lesend, immer rc 0. Braucht upgrade_guard.sh.
kern_doctor() {
  local bad=warn folge='noch nutzt ihn kein Paket' f="$LA_KERN_DIR/kern.env" secret chat health crons installed key state keys st at an=0 ohne=0 hilft
  _kern_line() { printf '%s\t%s\n' "$1" "$2"; }
  [ "$(id -u)" -eq 0 ] || { _kern_line warn "Dienst kern nicht geprüft (braucht root)"; return 0; }
  lifeagents_db_name >/dev/null
  ! kern_ingress_on || an=1
  if kern_required; then bad=red; folge='Antworten und Erinnerungen können ausbleiben'; fi
  secret="$(read_env_value "$(lifeagents_env_file core)" KERN_SECRET || true)"
  if [ -z "$secret" ]; then _kern_line red "KERN_SECRET fehlt in core.env — 'lifeagents update' erneut starten"
  elif [ -s "$f" ] && [ "$(_kern_env_old KERN_SECRET)" != "$secret" ]; then
    _kern_line red "KERN_SECRET in kern.env weicht von core.env ab — 'lifeagents update' erneut starten"
  fi
  if chat="$(_kern_chat)"; then
    if [ "$an" = 1 ] && [ -s "$f" ] && [ -n "$chat" ] && [ -z "$(_kern_env_old OWNER_CHAT_ID)" ]; then
      ohne=1; _kern_line warn "Dienst kern kennt dein Telegram-Konto noch nicht, Zeitpläne laufen noch nicht — 'lifeagents update' erneut starten"
    elif [ -s "$f" ] && [ "$(_kern_env_old OWNER_CHAT_ID)" != "$chat" ]; then
      _kern_line "$bad" "Dienst kern kennt noch das getrennte Telegram-Konto — 'lifeagents update' erneut starten"; return 0
    fi
    if [ -z "$chat" ]; then
      ohne=1
      # Immer grün: Bis zum Koppeln ist das der normale Stand jeder Installation.
      [ "$an" = 1 ] || { _kern_line pass "Dienst kern startet, sobald ein Telegram-Konto gekoppelt ist"; return 0; }
    fi
  fi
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
  for key in $keys; do
    state="$(_kern_n8n_state "$key")"
    case "$state" in
      da) _kern_line red "Zeitplan ${key} läuft doppelt, im Dienst kern und in n8n — 'lifeagents update' erneut starten" ;;
      unklar) _kern_line warn "Zeitplan ${key}: nicht geprüft, ob er auch in n8n läuft (keine klare Antwort von n8n)" ;;
    esac
  done
  crons="$(rt_service_env kern KERN_CRONS || true)"; installed="$(_kern_installed 2>/dev/null || true)"
  for key in ${crons//,/ }; do
    [[ $'\n'"$installed"$'\n' == *$'\n'"${key%%.*}"$'\n'* ]] || continue
    [[ $'\n'"$keys"$'\n' != *$'\n'"$key"$'\n'* ]] || continue
    if [ "$(_kern_n8n_state "$key")" = weg ]; then st='läuft nirgends'; else st='läuft nicht im Dienst kern'; fi
    _kern_line red "Zeitplan ${key} ${st} — 'lifeagents update' erneut starten"
  done

  st="$(jq -c '{keys: (.cron_keys // [])}' <<<"$health")"
  if st="$(_kern_sql "SELECT core.fn_kern_status('${st}'::jsonb)" 2>/dev/null)"; then
    jq -r '(.crons[] | select(.enabled != false and .ok == false) | "warn\tZeitplan \(.key): letzter Lauf gescheitert (\(.error_code // "ohne Code")) — lifeagents runs --errors"),
      (select(.failed_recent > 0) | "warn\tDienst kern: gescheiterte Läufe in \(.failed_window_h) h: \(.failed_recent) — lifeagents runs --errors"),
      (select(.running_over_1h > 0) | "warn\tDienst kern: Läufe, die schon über eine Stunde dauern: \(.running_over_1h) — lifeagents runs -n 200")' <<<"$st"
  else _kern_line warn "Dienst kern: Stand der Läufe nicht lesbar"; fi
  return 0
}
