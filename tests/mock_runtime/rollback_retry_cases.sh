# rollback_retry_cases.sh — RW: Rueckweg nach einem wiederholten Update. Eingebunden von cases.sh (nutzt $W, $ROOT, eq, pass, fail).
# Faehrt das echte main von provision.sh (ohne seine letzte Zeile, den Aufruf) in einem eigenen bash mit upgrade_guard.sh,
# runtime.sh und dem echten upgrade_rollback. Ersetzt sind docker (eigene Attrappe mit Abbildern samt Nummer), die Datenbank (eine
# Textdatei: ihr Inhalt sagt, welches Release sie zuletzt umgebaut hat), gpg und die uebrigen Schritte.
# Jeder Fall vergleicht "<Programm>|<VERSION>|<Daten>|<Zahl der Sicherungen>".
# real-path-test: .github/workflows/genericity.yml (Schritt "Version jump, abort 3": echte Abbilder, Wechsel, Sicherung)
# RW_OHNE_N8N = Kennungen der Abbilder, deren Version ohne n8n auskommt: Ihre compose.yml traegt den Schalter (rw_datei). Mit $RW/baum (rw_baum)
# liegt je Installation auch der eingespielte Baum da, install_kern schreibt dann kern.env und startet den Dienst.
# shellcheck shell=bash disable=SC1111,SC2016,SC2034,SC2329  # Texte der Kind-Skripte stehen in einfachen Quotes; Variablen liest der Lib-Code
R0=v9.0.0 R1=v9.1.0 R2=v9.2.0 R3=v9.3.0
export RWT="$W/rwtree"; mkdir -p "$RWT/provisioning" "$W/rwbin"
for f in lib templates compose keys; do [ -e "$ROOT/provisioning/$f" ] && ln -s "$ROOT/provisioning/$f" "$RWT/provisioning/$f"; done
ln -s "$ROOT/packages" "$RWT/packages"
printf 'exit 0\n' > "$RWT/provisioning/doctor.sh"
eq RW.aufbau-main-ist-letzte-zeile 'main "$@"' "$(tail -n1 "$ROOT/provisioning/provision.sh")"
sed '$d' "$ROOT/provisioning/provision.sh" > "$RWT/provisioning/provision.main.sh"
mkdir -p "$RWT/img/provisioning"; printf '%s\n' '. "$RWT/provisioning/provision.main.sh"; . "$RWT/stubs.sh"' \
  '[ -z "${RW_ALTES_R1:-}" ] || { rollback_guard() { :; }; rollback_finish() { :; }; }' 'main "$@"' > "$RWT/img/provisioning/provision.sh"

rw_datei() { printf 'services: {} # %s\n' "$1"; case " ${RW_OHNE_N8N:-} " in *" $1 "*) printf '      KERN_APP: "on"\n' ;; esac; }
export -f rw_datei
cat > "$W/rwbin/docker" <<'STUB'
#!/usr/bin/env bash
# Zustand in $RW: imgs ("<ref> <id> <nummer|->"), master (laufende ref), n8n + pg (an|aus). RW_BLIND = die Frage nach der
# Nummer scheitert, RW_N8N_IMG und RW_PG_IMG = Abbild des angelegten n8n- bzw. Postgres-Containers, RW_PG_KOMMT = ein angehaltenes Postgres
# laesst sich starten.
row() { awk -v r="$1" -v c="$2" '$1 == r {print $c; exit}' "$RW/imgs"; }
rel() { local t; t="$(row "$1" 3)"; [ "$t" = - ] && t=''; printf 'PATH=/usr/bin\n%s' "${t:+RELEASE_TAG=$t
}"; }
last="${*: -1}"
if [ -n "${RW_BLIND:-}" ]; then case "$*" in *Config.Env*) echo "Cannot connect to the Docker daemon" >&2; exit 1 ;; esac; fi
case "$1 ${2:-}" in
  "image inspect")
    [ -n "$(row "$last" 2)" ] || { echo "Error: No such image: $last" >&2; exit 1; }
    [ "${3:-}" = -f ] || exit 0
    case "$4" in *lifeagents.core*) echo 1 ;; *Config.Env*) rel "$last"; echo ;; *) row "$last" 2 ;; esac; exit 0 ;;
  "inspect -f")
    case "$3|$last" in
      *Config.Env*'|'*-master) rel "$(cat "$RW/master")"; echo ;;
      *Config.Image*'|'*-n8n) [ -n "${RW_N8N_IMG:-}" ] || exit 1; echo "$RW_N8N_IMG" ;;
      *Config.Image*'|'*-postgres) [ -n "${RW_PG_IMG:-}" ] || exit 1; echo "$RW_PG_IMG" ;;
      *State.Running*'|'*-n8n) [ "$(cat "$RW/n8n")" = an ] && echo true || echo false ;;
      *State.Running*'|'*-gateway) [ "$(cat "$RW/gw" 2>/dev/null)" = an ] && echo true || echo false ;;
      *Config.Image*'|'*-gateway) [ -e "$RW/gw" ] || exit 1; echo gw:1 ;;
      *State.Running*'|'*-kern) [ "$(cat "$RW/kern" 2>/dev/null)" = an ] && echo true || echo false ;;   # RW_KERN_FEST = laesst sich nicht anhalten (stopp: neu starten geht)
      *State.Running*'|'*-postgres) [ "$(cat "$RW/pg")" = an ] && echo true || echo false ;;
      *) exit 1 ;;
    esac; exit 0 ;;
  "run --rm") [ "$3" != -d ] || exec "$0" run -d "${@:4}"
    for a in "$@"; do i="$(row "$a" 2)"; [ -z "$i" ] || { rw_datei "$i"; exit 0; }; done; exit 1 ;;
  "compose -p")
    case " $* " in
      *' config '*) [ ! -e "$RW/eingang" ] || echo '{"services":{"kern":{"environment":{"KERN_INGRESS":"on"}}}}' ;;
      *' stop '*n8n*) echo aus > "$RW/n8n" ;;
      *' start '*n8n*) [ -n "${RW_N8N_DEAD:-}" ] || echo an > "$RW/n8n" ;;
      *' stop gateway '*) echo aus > "$RW/gw" ;;
      *' start gateway '*) echo an > "$RW/gw" ;;
      *' stop kern '*) [ ! -e "$RW/kern" ] || [ -n "${RW_KERN_FEST:-}" ] || echo aus > "$RW/kern" ;;
      *' start kern '*|*' up '*' kern '*) a="$*"; echo "${a#*.yml }" >> "$RW/kern.start"; [ ! -e "$RW/kern" ] || echo an > "$RW/kern" ;;
      *' start '*postgres*|*' up '*postgres*) [ -z "${RW_PG_KOMMT:-}" ] || { echo an > "$RW/pg"; case " $* " in *' up '*) echo neu ;; *) echo alt ;; esac >> "$RW/pg.start"; } ;;
    esac; exit 0 ;;
  "restart lifeagents-kern") [ "${RW_KERN_FEST:-stopp}" = stopp ] || exit 1; if [ -s "$LA_KERN_DIR/kern.env" ]; then echo an; else echo aus; fi > "$RW/kern"; exit 0 ;;
  "run -d")   # der Helfer des master-Wechsels: am Ende laeuft das Ziel, oder (RW_HELFER=zurueck) wieder der Ausgang; tot = er startet nicht
    [ "${RW_HELFER:-}" != tot ] || exit 1
    s="$RW/swap/state"; to="$(sed -n 's/^TO=//p' "$s")"
    if [ "${RW_HELFER:-}" = zurueck ]; then p=rolled_back; else p=swapped; printf '%s' "$to" > "$RW/master"; cp "$RW/swap/compose.new.yml" "$RW/compose.yml"; fi
    sed -i "s/^PHASE=.*/PHASE=$p/" "$s"; exit 0 ;;
esac
echo "rw-docker: unerwartet: $*" >&2; exit 9
STUB
chmod +x "$W/rwbin/docker"

cat > "$RWT/stubs.sh" <<'STUB'
SWAP_DIR="$RW/swap"; SWAP_STATE="$RW/swap/state"; UPGRADE_STATE_DIR="$RW/state"; UPGRADE_MARKER="$RW/state/upgrade.pending"
UPGRADE_BACKUP_DIR="$RW/bk"; RB_NOTE="$RW/state/rollback.pending"; UPDATE_TICK_STATE="$RW/state/tick"; UPDATE_STEP_STATE="$RW/state/update-step.state"; N8N_DB_NAME=n8n; LA_COMPOSE_FILE="$RW/compose.yml"
lifeagents_version_marker() { printf '%s' "$RW/VERSION"; }
eval "$(declare -f schema_baseline_guard | sed '1s/schema_baseline_guard/_rw_sperre/')"
for f in require_root update_lock_acquire load_install_env schema_baseline_guard reach_prepare apply_db_timezone _ask_initial_packages \
         resolve_household_timezone prepare_db_access telegram_webhook_preflight _preflight_summary \
         install_card_renderer install_kern ensure_lifeagents_dir register_package seed_data menus_defer_begin \
         _packages_to_process menus_flush install_release_keyring \
         drop_legacy_repo_token reach_converge owner_connect_guided display_install_recap _recap_backup_kit heartbeat_record \
         n8n_patches_prune images_prune_own pg_wait_ready _upg_carry_backup_keys rt_image_ensure rt_target_images \
         lifeagents_db_name; do eval "$f() { :; }"; done
OWNER_CONNECT_RESULT=connected
schema_baseline_guard() { [ "$RW_FAIL" != schritt ] || { schema_baseline_missing() { :; }; _rw_sperre; }; }
rt_wait_healthy() { return 1; }
wait_n8n_health() { [ "$(cat "$RW/n8n")" = an ]; }
notify_owner_telegram() { [ "${RW_TG:-200}" != haengt ] || SECONDS=$((SECONDS + 20)); [ "${RW_TG:-200}" = 200 ] || return 1; printf "%s\n" "${1//$'\n'/ }" >> "$RW/tg"; }
backup_kit_lang() { printf de; }
ui_interactive() { return 1; }
# Was _ur_bot_ready und telegram_reachable fragen. RW_TG = Antwort von Telegram (haengt = erst nach 20 s keine), $RW/eingang = der Dienst kern holt die Nachrichten ab, $RW/stumm = der
# Bot empfaengt nicht: der Orchestrator in n8n ist aus bzw. der Dienst holt nichts ab. Das naechste Anmelden behebt es, wenn Telegram es annimmt;
# steht "fest" darin, bleibt es dabei (die Adresse stimmt nicht).
rw_anmelden() { if [ "${RW_TG:-200}" = 200 ] && [ "$(cat "$RW/stumm" 2>/dev/null)" != fest ]; then command rm -f "$RW/stumm"; else [ -e "$RW/stumm" ] || : > "$RW/stumm"; return 1; fi; }
install_kern() {
  read_env_value "$LIFEAGENTS_RESULT_FILE" stage > "$RW/dienst.schritt" || true
  [ "$RW_FAIL" != dienst ] || return 1
  if [ -d "$RW/baum" ]; then
    rw_mit_n8n || { rw_punkt n8n_halt; n8n_halt || return 1; }
    mkdir -p "$LA_KERN_DIR"; echo KERN_CRONS_READY=example.daily > "$LA_KERN_DIR/kern.env"; kern_stop; svc_up lifeagents-kern
  fi
  [ ! -e "$RW/eingang" ] || [ ! -e "$RW/stumm" ] || return 2
}
rw_mit_n8n() { ! grep -q '^      KERN_APP: "on"$' "$LA_COMPOSE_FILE"; }
curl() {
  local cfg=''; [ "$1" != -K ] || cfg="$(cat)"
  case "$cfg $*" in
    *api.telegram.org*) printf '%s' "${RW_TG:-200}" ;;
    *:5678/healthz/readiness*) wait_n8n_health ;;
    *:5678/api/v1/workflows/w/publish*) echo x >> "$RW/anmelden"; rw_anmelden || return 22 ;;
    *:8095/health*) [ -e "$RW/eingang" ] && [ "$(cat "$RW/kern" 2>/dev/null)" != aus ] || return 7
      jq -nc --arg s "$([ ! -e "$RW/stumm" ] || echo webhook_set)" '{ingress:{on:true,last_ok_at:(now|todate),blocked:(if $s == "" then null else $s end)}}' ;;
    *:5678/api/v1/workflows*) [ ! -e "$RW/eingang" ] || { echo '{"data":[]}'; return 0; }   # dann gibt es in n8n keinen Orchestrator
      printf '{"data":[{"id":"w","name":"agent.orchestrator.main_route","active":%s}]}' "$([ -e "$RW/stumm" ] && echo false || echo true)" ;;
    *) return 7 ;;
  esac
}
# Was nur eine Version mit n8n tut (Bot dort anmelden, n8n samt Gateway starten), haengt an einem Schritt, den das echte main noch ruft.
bootstrap_owner() { ! rw_mit_n8n || rw_anmelden || true; }
_packages_to_process() { [ "$RW_FAIL" != paket ] || echo finance; }
pkg_install_one() { [ "$RW_FAIL" != paket ]; }
collect_release_inputs() { if [ "$RW_FAIL" = held ]; then LIFEAGENTS_UPDATE_REQUESTED="${LIFEAGENTS_UPDATE_REQUESTED:-1}" _hold_update_for_missing_keys ANTHROPIC_API_KEY Angabe; fi; }
preflight() { [ "$RW_FAIL" != vorpruefung ] || die vorpruefung; }
rt_stack_pull() { [ "$RW_FAIL" != laden ]; }
install_n8n() { if rw_mit_n8n; then svc_start n8n; [ ! -e "$RW/gw" ] || svc_start lifeagents-llm-gateway; fi; [ "$RW_FAIL" != n8n ] || die n8n; }
# Migrationen laufen nur vorwaerts: ein aelteres Release laesst halb umgebaute Daten eines neueren, wie sie sind. Auf einer leeren oder halb
# hergestellten Datenbank baut es weiter, ohne es zu merken: genau das darf nie vorkommen.
apply_schema() {
  local db; db="$(cat "$RW/db")"
  case "$db" in halb*) [[ "${db#halb }" > "$RELEASE_TAG" ]] && return 0 ;; unvollstaendig*|leer) echo "VERLOREN $RELEASE_TAG" > "$RW/db"; return 0 ;; esac
  rw_punkt schema; echo "halb $RELEASE_TAG" > "$RW/db"; [ "$RW_FAIL" != spaet ] || die spaet; rw_punkt schema-fertig; echo "Daten $RELEASE_TAG" > "$RW/db"
}
# RW_KILL = Abbruch (Stromausfall) mitten in dieser Stelle: beim Kopieren mit cp bzw. nach dem ersten Feld des Rueckweg-Ziels.
if [ "${RW_KILL:-}" = cp ]; then cp() { : > "${!#}"; exit 1; }; fi
if [ "${RW_KILL:-}" = ziel ]; then
  eval "$(declare -f env_upsert | sed '1s/env_upsert/_rw_env_upsert/')"
  env_upsert() { _rw_env_upsert "$@"; case "$2" in FROM_MASTER_IMAGE|FROM_COMPOSE) exit 1 ;; esac; }
fi
# RW_ALTER_BAUM = das eingespielte Release kennt die Saetze zum wartenden Bot noch nicht; LIFEAGENTS_LIB ist dann eine eigene Kopie des Baums.
install_cli() { [ ! -d "$RW/baum" ] || rw_datei "$(awk -v t="$RELEASE_TAG" '$3 == t {print $2; exit}' "$RW/imgs")" > "$RW/baum/provisioning/compose/compose.yml"
  printf '%s\n' "$RELEASE_TAG" > "$RW/VERSION"; [ -z "${RW_ALTER_BAUM:-}" ] || sed -i '/rollback\.bot_/d' "$LIFEAGENTS_LIB"/packages/core/locales/*.json; }
# RW_WARTEN=<signal> = der ganze Prozessbaum endet, waehrend er auf den Bot wartet.
sleep() { [ -z "${RW_WARTEN:-}" ] || kill "-$RW_WARTEN" -- "-$RW_PGID"; command sleep "$@"; }
# RW_ABBRUCH=<n> = an der n-ten Aktion nach aussen (docker, Postgres, Datei ersetzen oder loeschen) endet der ganze Prozessbaum wie bei
# einem Stromausfall (RW_SIGNAL=TERM: geordnet, mit EXIT-Fallen). 0 zaehlt nur; die Liste steht in $RW/punkte.
rw_punkt() {
  [ -n "${RW_ABBRUCH:-}" ] || return 0
  case "$*" in *update-result.*|*"$RW/ergebnis") return 0 ;; esac   # nur das Ergebnis fuer den Chat
  printf '%s\n' "$*" >> "$RW/punkte"
  [ "$(wc -l < "$RW/punkte")" -ne "$RW_ABBRUCH" ] || kill "-${RW_SIGNAL:-KILL}" -- "-$RW_PGID"
}
docker() { case "$1 $*" in "compose "*' stop '*|"compose "*' start '*|"compose "*' up '*' kern'|"run "*' -d '*) rw_punkt "docker $*" ;; esac; command docker "$@"; }
mv() { rw_punkt "mv ${*: -1}"; command mv "$@"; }
rm() { rw_punkt "rm $*"; command rm "$@"; }
# RW_VOLL=<n>: ab dem n-ten Schreiben eines Vermerks ist die Platte voll.
if [ -n "${RW_VOLL:-}" ]; then sync() { echo x >> "$RW/geschrieben"; [ "$(wc -l < "$RW/geschrieben")" -lt "$RW_VOLL" ]; }; fi
# Datenbanken: $RW/dbs/<name>/{oid,inhalt}; $RW/db zeigt auf den Inhalt der App-Datenbank.
rw_db_neu() { local n; n=$(($(cat "$RW/oid") + 1)); echo "$n" > "$RW/oid"; mkdir "$RW/dbs/$1" && echo "$n" > "$RW/dbs/$1/oid" && echo "$2" > "$RW/dbs/$1/inhalt"; }
install_postgres() { [ "${RW_PG:-}" = leer ] || [ -d "$RW/dbs/n8n" ] || rw_db_neu n8n leer; install_n8n; }
pg_su_exec() {
  [ "$(cat "$RW/pg")" = an ] || return 1
  local n="${*: -1}"
  case "$*" in
    cat*) echo 17 ;;
    df*) printf 'Filesystem 1M-blocks Used Available Capacity Mounted\n/dev/x 9999 1 %s 1%% /\n' "${RW_FREI:-9999}" ;;
    pg_dump*) cat "$RW/db" ;;
    createdb*) rw_punkt "createdb $n"; [ "$RW_FAIL" != anlegen ] && rw_db_neu "$n" leer ;;
    dropdb*) rw_punkt "dropdb $n"; command rm -rf "$RW/dbs/$n" ;;
  esac
}
# Versteht genau die Abfragen von rollback.sh und upgrade_guard.sh; das SQL selbst laeuft im echten Postgres.
pg_su_psql() {
  [ "$(cat "$RW/pg")" = an ] || return 2
  local a="$*" db='' n p
  while [ "$#" -gt 0 ]; do if [ "$1" = -d ]; then db="$2"; fi; shift; done
  case "$a" in *pg_database*) case "${RW_PG:-}" in fehler) return 2 ;; leer) return 0 ;; esac ;; esac
  case "$a" in
    *'RENAME TO'*)
      rw_punkt umbenennen; [ "$RW_FAIL" != tausch ] || return 1
      command rm -rf "$RW/dbs.neu"; cp -a "$RW/dbs" "$RW/dbs.neu"
      while read -r n p; do { [ -d "$RW/dbs.neu/$n" ] && [ ! -e "$RW/dbs.neu/$p" ] && command mv "$RW/dbs.neu/$n" "$RW/dbs.neu/$p"; } || return 1
      done < <(grep -oE 'DATABASE "[^"]+" RENAME TO "[^"]+"' <<<"$a" | sed 's/DATABASE "\(.*\)" RENAME TO "\(.*\)"/\1 \2/')
      command mv "$RW/dbs" "$RW/dbs.alt" && command mv "$RW/dbs.neu" "$RW/dbs"; command rm -rf "$RW/dbs.alt" ;;
    *'SELECT oid FROM pg_database'*) n="${a##*datname = \'}"; cat "$RW/dbs/${n%%\'*}/oid" 2>/dev/null || true ;;
    *aclexplode*) [ "${RW_PG:-}" != rechte ] || return 2; case "$(cat "$RW/dbs/${db}/inhalt")" in unvollstaendig*|leer) echo 0 ;; *) echo 2 ;; esac ;;
    *pg_database_size*) echo 100 ;;
    *package_registry*) printf 'core\nfinance\n' ;;
    *'UPDATE core.update_requests'*) rw_punkt "auftrag $db"; [ ! -e "$RW/dbs/${db}/auftrag" ] || echo zu > "$RW/dbs/${db}/auftrag" ;;
    *'SELECT 1 FROM pg_database'*) [ ! -d "$RW/dbs/n8n" ] || echo 1 ;;
  esac
}
pg_su_stdin() {
  local n="${*: -1}" neu; neu="$(cat)"
  case "$*" in *pg_restore*--create*) rw_db_neu n8n leer || return 1; n=n8n ;; esac
  rw_punkt "herstellen $n"; echo "unvollstaendig $neu" > "$RW/dbs/$n/inhalt"; [ "$RW_FAIL" != herstellen ] || return 1
  rw_punkt "herstellen-halb $n"; echo "$neu" > "$RW/dbs/$n/inhalt"
  [ ! -e "$RW/auftrag" ] || echo offen > "$RW/dbs/$n/auftrag"   # die Sicherung entstand waehrend eines Auftrags aus dem Chat
}
_upg_load_backup_key() { _UPG_KEY="${RW_KEY-k}"; _UPG_KEY_TABLE=core.backup_key; }
_upg_has_user_data() { return 1; }
_upg_n8n_version() { echo 1.0.0; }
_upg_new_backup_path() { local n; n="$(cat "$RW/zaehler")"; echo $((n + 1)) > "$RW/zaehler"; printf '%s/pre-upgrade-%s.dump.gpg' "$UPGRADE_BACKUP_DIR" "$n"; }
backup_key_read() { echo k; }
gpg_sym_encrypt() { [ "$RW_FAIL" != sicherung ] || return 1; cat > "$2"; }
gpg_sym_decrypt_any() { _BK_HIT_KEY=k; }
gpg_sym_decrypt() { cat "$2"; [ "$RW_FAIL" != gpg ]; }   # gpg prueft die Unversehrtheit erst am Ende: alles ausgegeben und trotzdem rc 1
# RW_WECHSEL=echt: master_swap_begin selbst, den Helfer spielt die docker-Attrappe. Sonst laeuft das Ziel sofort; der Ausgang steht wie dort
# in der eigenen Merkliste (RW.wechsel-merkt-ausgang).
MASTER_IMAGE_TREE="$RWT/img"; LA_STACK_VARS=LA_MASTER_IMAGE
if [ "$RW_FAIL" = wechsel ]; then master_swap_begin() { die wechsel; }
elif [ "${RW_WECHSEL:-}" != echt ]; then master_swap_begin() {
  cat "$RW/master" >> "$RW/state/core-own-images"; echo >> "$RW/state/core-own-images"; printf '%s\n' "$3" > "$RW/master"; cp "$2" "$RW/compose.rueckweg"
}; fi
STUB

rw_ref() { printf 'reg.example/master@sha256:%s' "$1"; }
rw_neu() {   # rw_neu <fall> — Installation auf R1; alle Abbilder liegen lokal, R1 steht in der eigenen Merkliste
  RW="$W/rw_$1"; mkdir -p "$RW"/{state,bk,swap,etc}; export RW
  printf '%s\n' "$(rw_ref r0) id-r0 $R0" "$(rw_ref r1) id-r1 $R1" "$(rw_ref r2) id-r2 $R2" "$(rw_ref r3) id-r3 $R3" > "$RW/imgs"
  rw_ref r1 > "$RW/master"; echo an > "$RW/n8n"; echo an > "$RW/pg"; echo 1 > "$RW/zaehler"
  echo "$R1" > "$RW/VERSION"; mkdir -p "$RW/dbs/n8n"; echo 1 | tee "$RW/oid" > "$RW/dbs/n8n/oid"; ln -s dbs/n8n/inhalt "$RW/db"; echo "Daten $R1" > "$RW/db"; echo 'services: {} # id-r1' > "$RW/compose.yml"
  rw_ref r1 > "$RW/state/core-own-images"; echo >> "$RW/state/core-own-images"
}
rw_baum() { mkdir -p "$RW/baum/provisioning/compose"; ln -s "$RWT/packages" "$RW/baum/packages"; cp "$RW/compose.yml" "$RW/baum/provisioning/compose/compose.yml"; }
rw_alte_sicherung() {   # die Sicherung des vorigen Updates (R0 -> R1)
  local b="$RW/bk/pre-upgrade-alt.dump.gpg"
  echo "Daten $R0" > "$b"; echo 'services: {} # id-r0' > "$b.compose.yml"
  printf 'FROM_RELEASE=%s\nBACKUP=%s\nKEY_TABLE=core.backup_key\nFROM_MASTER_IMAGE=%s\nFROM_COMPOSE=%s\n' "$R0" "$b" "$(rw_ref r0)" "$b.compose.yml" > "$b.meta"
  touch -d '-1 day' "$b"
}
rw_bash() {   # rw_bash <release> <fehlerstelle|-> <befehl>
  # hand-injected: Release-Nummer und laufendes Abbild setzt im master der Tick bzw. compose.yml; der Fall gibt beides wie dort vor
  LIFEAGENTS_LIB="${LIFEAGENTS_LIB:-$([ ! -d "$RW/baum" ] || echo "$RW/baum")}" \
    RW_FAIL="$2" RELEASE_TAG="$1" LA_MASTER_IMAGE="$(cat "$RW/master")" LIFEAGENTS_RUNTIME=compose LA_PROJECT=lifeagents \
    LIFEAGENTS_DIR="$RW/etc" LIFEAGENTS_RESULT_FILE="$RW/ergebnis" INSTALL_PROFILE=release PATH="$W/rwbin:$PATH" \
    setsid -w bash -c 'export RW_PGID=$$; echo $$ > "$RW/pgid"; . "$1/provisioning/provision.main.sh"; . "$1/stubs.sh"; eval "$2"' _ "$RWT" "$3" >> "$RW/log" 2>&1 < /dev/null
}
rw_lauf() { : > "$RW/ergebnis"; rw_bash "$1" "${2:--}" 'main --profile release'; }   # erneuter Lauf im selben master
rw_update() {   # rw_update <release> <r2|r3> [fehlerstelle] — master-Wechsel, dann der Lauf im neuen master
  mkdir -p "$RW/swap"; cp "$RW/compose.yml" "$RW/swap/compose.old.yml"
  printf 'PHASE=applying\nFROM=%s\nTO=%s\n' "$(cat "$RW/master")" "$(rw_ref "$2")" > "$RW/swap/state"
  rw_ref "$2" > "$RW/master"; rw_datei "id-$2" > "$RW/compose.yml"
  rw_lauf "$1" "${3:--}"
  rm -f "$RW/swap/state" "$RW/swap/compose.old.yml"
}
rw_zurueck() { rw_bash "$(cat "$RW/VERSION")" "${1:--}" 'upgrade_rollback --yes'; }
rw_erg() { read_env_value "$RW/ergebnis" "$1" 2>/dev/null || true; }
rw_stand() {
  printf '%s|%s|%s|%s' "$(awk -v r="$(cat "$RW/master")" '$1 == r {print $3}' "$RW/imgs")" "$(cat "$RW/VERSION")" "$(cat "$RW/db")" \
    "$(find "$RW/bk" -name '*.dump.gpg' | wc -l | tr -d ' ')"
}
rw_sagt() { if grep -qF -- "$2" "$RW/log"; then pass "$1"; else fail "$1" "fehlt '$2' in: $(tail -n3 "$RW/log")"; fi; }
# hand-injected: n8n-Pin wie aus compose.yml; das angelegte n8n hat ein anderes Abbild, also gibt es etwas zu tauschen
rw_n8n_pin() { export LA_N8N_IMAGE=n8n:neu RW_N8N_IMG=n8n:alt; "$@"; unset LA_N8N_IMAGE RW_N8N_IMG; }
rw_merkzettel() { if [ -f "$RW/state/upgrade.pending" ]; then echo ja; else echo nein; fi; }

rw_neu erfolg; rw_update $R2 r2
eq RW.erfolg "$R2|$R2|Daten $R2|1 ok nein" "$(rw_stand) $(rw_erg status) $(rw_merkzettel)"
# Der Dienst ist ein eigener Schritt: Fragebogen und Update-Meldung nennen sonst den vorigen.
eq RW.dienst-eigener-schritt workflows "$(cat "$RW/dienst.schritt")"; rw_sagt RW.dienst-schritt-fertig '[+] Assistenten starten'
rw_zurueck; eq RW.erfolg-rueckweg "$R1|$R1|Daten $R1|1" "$(rw_stand)"
rw_neu dienst-schritt; rw_update $R2 r2 dienst; eq RW.dienst-gescheitert-unvollstaendig partial "$(rw_erg status)"; rw_sagt RW.dienst-gescheitert-schritt 'Assistenten starten — '
if grep -qF '[+] Assistenten starten' "$RW/log"; then fail RW.dienst-gescheitert-nie-fertig "$(tail -n3 "$RW/log")"; else pass RW.dienst-gescheitert-nie-fertig; fi
rw_neu spaet; rw_update $R2 r2 spaet; rw_zurueck
eq RW.spaet-einmal "$R1|$R1|Daten $R1|1" "$(rw_stand)"
rw_neu spaet2; rw_update $R2 r2 spaet; rw_lauf $R2 spaet; rw_zurueck
eq RW.spaet-zweimal "$R1|$R1|Daten $R1|1" "$(rw_stand)"
rw_neu spaet3; rw_update $R2 r2 spaet; rw_lauf $R2 spaet; rw_lauf $R2 spaet; rw_zurueck
eq RW.spaet-dreimal "$R1|$R1|Daten $R1|1" "$(rw_stand)"
rw_neu n8n; rw_update $R2 r2 n8n; rw_lauf $R2 spaet; rw_zurueck
eq RW.n8n-startet-nicht-dann-spaet "$R1|$R1|Daten $R1|1" "$(rw_stand)"
rw_neu held; rw_alte_sicherung; rw_update $R2 r2 held; rw_lauf $R2 spaet; rw_zurueck
eq RW.held-dann-spaet "$R1|$R1|Daten $R1|2" "$(rw_stand)"
eq RW.held-dann-spaet-compose 'services: {} # id-r1' "$(cat "$RW/compose.rueckweg" 2>/dev/null)"
rw_neu sich; rw_update $R2 r2 sicherung; rw_lauf $R2 spaet; rw_zurueck
eq RW.sicherung-scheitert-dann-spaet "$R1|$R1|Daten $R1|1" "$(rw_stand)"
# Holt der Dienst kern die Nachrichten ab und empfaengt nach dem Update nicht, ist es nicht fertig: VERSION und Merkzettel bleiben fuer den Rueckweg.
rw_neu ohne_empfang; : > "$RW/eingang"; echo fest > "$RW/stumm"; rw_update $R2 r2
eq RW.ohne-empfang-gescheitert "$R2|$R1|Daten $R2|1 failed ja" "$(rw_stand) $(rw_erg status) $(rw_merkzettel)"
rm "$RW/stumm"; rw_lauf $R2; eq RW.ohne-empfang-dann-erfolg "$R2|$R2|Daten $R2|1 ok nein" "$(rw_stand) $(rw_erg status) $(rw_merkzettel)"
rw_neu r3; rw_update $R2 r2 spaet; rw_update $R3 r3 spaet; rw_zurueck
eq RW.naechstes-release "$R1|$R1|Daten $R1|1" "$(rw_stand)"
rw_neu r3held; rw_update $R2 r2 held; rw_update $R3 r3 spaet; rw_zurueck
eq RW.held-dann-naechstes-release "$R1|$R1|Daten $R1|1" "$(rw_stand)"
# Fortgesetzt, aber die Sicherung klappt wieder nicht: n8n bleibt nicht aus, der Minuten-Lauf startet es wieder (KU.beide-stehen).
rw_neu sichfort; rw_update $R2 r2 held
printf 'FROM_RELEASE=%s\nTO_RELEASE=\nBACKUP=%s\n' "$R1" "$RW/bk/pre-upgrade-1.dump.gpg" > "$RW/state/upgrade.pending"; rw_lauf $R2 sicherung
rw_sagt RW.sicherung-scheitert-fortgesetzt-satz "Sicherung fehlgeschlagen, wahrscheinlich ist der Speicher voll — Update angehalten, dein Assistent startet in etwa einer Minute wieder. Platz schaffen, dann erneut starten: „docker exec -it lifeagents-master lifeagents update“."
rw_neu dannok; rw_update $R2 r2 spaet; rw_lauf $R2
eq RW.wiederholt-dann-erfolg-raeumt "$R2|$R2|Daten $R2|1 nein" "$(rw_stand) $(rw_merkzettel)"
rw_zurueck; eq RW.wiederholt-dann-erfolg "$R1|$R1|Daten $R1|1" "$(rw_stand)"

# Abbruch, bevor das Programm im Merkzettel stand: die Wiederholung traegt es nach, auch in der Begleitdatei der Sicherung.
rw_neu ohneprog; rw_update $R2 r2 spaet
sed -i '/^FROM_MASTER_IMAGE=/d; /^FROM_COMPOSE=/d' "$RW/state/upgrade.pending" "$RW/bk/pre-upgrade-1.dump.gpg.meta"
rw_lauf $R2 spaet
eq RW.meta-nachgetragen "$(rw_ref r1)" "$(read_env_value "$RW/bk/pre-upgrade-1.dump.gpg.meta" FROM_MASTER_IMAGE 2>/dev/null)"
rw_zurueck; eq RW.merkzettel-ohne-programm "$R1|$R1|Daten $R1|1" "$(rw_stand)"
# Ohne Sicherung umgebaut: nachtraeglich gesichert waeren es halb umgebaute Daten. Der Rueckweg haelt an.
rw_neu ohnesich; export RW_KEY=''; rw_update $R2 r2 spaet; unset RW_KEY; rw_lauf $R2 spaet
eq RW.umgebaut-ohne-sicherung "$R2|$R1|halb $R2|0" "$(rw_stand)"
if rw_zurueck; then fail RW.umgebaut-ohne-sicherung-haelt-an "Rueckweg lief"; else eq RW.umgebaut-ohne-sicherung-haelt-an "$R2|$R1|halb $R2|0" "$(rw_stand)"; fi

# Ein Abbild unter zwei Namen zaehlt einmal (Digest zuerst); zwei verschiedene mit derselben Nummer = keine Aussage, der Rueckweg haelt an.
rw_neu namen; printf '%s\n' 'alias/master:r1 id-r1 '"$R1" >> "$RW/imgs"; printf '%s\n' alias/master:r1 "$(rw_ref r1)" > "$RW/state/core-own-images"
rw_update $R2 r2 held; rw_lauf $R2 spaet
eq RW.ein-abbild-zwei-namen "$(rw_ref r1)" "$(read_env_value "$RW/state/upgrade.pending" FROM_MASTER_IMAGE 2>/dev/null)"
rw_neu doppelt; printf '%s\n' 'alias/master:x id-x '"$R1" >> "$RW/imgs"; printf '%s\n' alias/master:x > "$RW/state/core-foreign-images"
rw_update $R2 r2 held; rw_lauf $R2 spaet
if rw_zurueck; then fail RW.zwei-abbilder-eine-nummer-haelt-an "Rueckweg lief"; else eq RW.zwei-abbilder-eine-nummer-haelt-an "$R2|$R1|halb $R2|1" "$(rw_stand)"; fi

# Das alte Release noch einmal ueber halb umgebaute Daten (das neue wurde zurueckgezogen): Das Programm passt nicht zu den Daten,
# also bleibt der Merkzettel, und auch das uebernaechste Update behaelt die Sicherung von vor dem ersten Versuch.
RWC='docker exec -it lifeagents-master lifeagents'
RWV=' Dabei geht alles verloren, was seit der Sicherung vor dem früheren Update gespeichert wurde; der Befehl fragt vorher nach.'
rw_text2() {   # rw_text2 <fall> <installiert> <daten> <satz zum rueckweg> — Text im Protokoll und open_to fuer die Meldung im Chat
  local t="Achtung, ein früheres Update ist noch nicht fertig: Installiert ist jetzt $2, deine Daten sind aber schon zum Teil auf $3 umgebaut. Gibt es $3 oder eine neuere Version schon, gib gleich ein: „$RWC update“. Sonst warte, bis eine erscheint. $4"
  if grep -qF -- "$t" "$RW/log" && [ "$(rw_erg open_to)" = "$3" ]; then pass "$1"; else fail "$1" "open_to='$(rw_erg open_to)', Protokoll: $(grep -aE 'noch (offen|nicht fertig)' "$RW/log" | tail -n1)"; fi
}
rw_neu alt; rw_alte_sicherung; rw_update $R2 r2 spaet; rw_update $R1 r1
eq RW.altes-release-erneut-raeumt-nicht "$R1|$R1|halb $R2|2 ja" "$(rw_stand) $(rw_merkzettel)"
rw_text2 RW.altes-release-erneut-sagt-weg $R1 $R2 "Oder setz Programm und Daten auf den Stand vor dem früheren Update zurück: „$RWC rollback“.$RWV"
rw_update $R3 r3 spaet; rw_zurueck; eq RW.altes-release-dann-naechstes-spaet "$R1|$R1|Daten $R1|2" "$(rw_stand)"
rw_neu altok; rw_update $R2 r2 spaet; rw_update $R1 r1; rw_update $R3 r3
eq RW.altes-release-dann-naechstes-raeumt "$R3|$R3|Daten $R3|1 nein" "$(rw_stand) $(rw_merkzettel)"
rw_zurueck; eq RW.altes-release-dann-naechstes-rueckweg "$R1|$R1|Daten $R1|1" "$(rw_stand)"
rw_neu altweg; rw_update $R2 r2 spaet; rw_update $R1 r1; rw_zurueck
eq RW.altes-release-dann-rueckweg "$R1|$R1|Daten $R1|1 nein" "$(rw_stand) $(rw_merkzettel)"
# Der Merkzettel einer alten Fassung kann das falsche Programm nennen: Der Rueckweg merkt es, bevor er die Daten anfasst.
rw_neu falsch; rw_update $R2 r2; sed -i "s|^FROM_MASTER_IMAGE=.*|FROM_MASTER_IMAGE=$(rw_ref r0)|" "$RW/bk/pre-upgrade-1.dump.gpg.meta"; rw_zurueck
eq RW.falsches-abbild-vor-den-daten "$R2|$R2|Daten $R2|1 an" "$(rw_stand) $(cat "$RW/n8n")"
rw_sagt RW.falsches-abbild-satz "Das gemerkte Programm-Paket gehört nicht zu $R1 — Rückweg abgebrochen, es wurde nichts geändert."
# Das Update wartet auf eine Angabe: Der master ist schon neu, an den Daten geschah nichts. Zurueck geht dann nur das Programm; mit der
# Sicherung des vorigen Updates gingen sonst alle Daten seither verloren.
for f in mit ohne; do
  rw_neu "hr_$f"; n=0; [ "$f" = ohne ] || { rw_alte_sicherung; n=1; }
  rw_update $R2 r2 held; rw_zurueck
  eq "RW.held-dann-rueckweg-$f-alter-sicherung" "$R1|$R1|Daten $R1|$n an 1" "$(rw_stand) $(cat "$RW/n8n") $(find "$RW/dbs" -mindepth 1 -maxdepth 1 | wc -l | tr -d ' ')"
  eq "RW.held-dann-rueckweg-$f-compose" 'services: {} # id-r1' "$(cat "$RW/compose.rueckweg" 2>/dev/null)"
done
rw_sagt RW.held-dann-rueckweg-frage 'Deine Daten bleiben, wie sie sind.'
rw_neu hr_weg; rw_alte_sicherung; rw_update $R2 r2 held; sed -i '/ id-r1 /d' "$RW/imgs"; rw_zurueck
eq RW.held-dann-rueckweg-kein-abbild "$R2|$R1|Daten $R1|1 an" "$(rw_stand) $(cat "$RW/n8n")"
rw_sagt RW.held-dann-rueckweg-kein-abbild-satz "Vorwärts geht es mit „$RWC update“."
rw_neu hr_blind; rw_alte_sicherung; rw_update $R2 r2 held; export RW_BLIND=1; rw_zurueck; unset RW_BLIND
eq RW.held-dann-rueckweg-nummer-unlesbar "$R2|$R1|Daten $R1|1 an" "$(rw_stand) $(cat "$RW/n8n")"

# Der Merkzettel geht erst, wenn eine Version fertig ist, die mindestens so neu ist wie die neueste, die an den Daten gearbeitet hat.
# "spaet" = nach dem Beginn des Umbaus gescheitert, "frueh" = der Merkzettel liegt, an den Daten ist noch nichts geschehen.
rw_frueh() { export RW_KILL=ziel; "$@"; unset RW_KILL; }
rw_ende() { eq "RW.ende-$1" "$2" "$(rw_stand) $(rw_merkzettel)"; }
for f in zurueckgezogen aelter-erlaubt; do
  rw_neu "z_$f"; rw_alte_sicherung; rw_update $R3 r3 spaet
  [ "$f" = zurueckgezogen ] || export LIFEAGENTS_ALLOW_DOWNGRADE=1
  rw_update $R2 r2; unset LIFEAGENTS_ALLOW_DOWNGRADE; rw_ende "$f-bleibt" "$R2|$R2|halb $R3|2 ja"
  rw_text2 "RW.ende-$f-text" $R2 $R3 "Oder geh zurück auf $R1, die Version vor dem früheren Update: „$RWC rollback“.$RWV"
  rw_update $R3 r3 spaet; rw_zurueck; eq "RW.ende-$f-sicherung-von-damals" "$R1|$R1|Daten $R1|2" "$(rw_stand)"
done
rw_neu z_zwei; rw_update $R2 r2 spaet; rw_update $R3 r3 spaet; rw_update $R2 r2; rw_ende zwei-versuche-dann-der-aeltere "$R2|$R2|halb $R3|1 ja"
rw_neu z_f1; rw_frueh rw_update $R2 r2; rw_update $R1 r1; rw_ende frueh-altes-release "$R1|$R1|Daten $R1|1 nein"
rw_neu z_f2; rw_frueh rw_update $R3 r3; rw_update $R2 r2; rw_ende frueh-aeltere-version "$R2|$R2|Daten $R2|1 nein"
# `reconfigure` faehrt den alten Baum im neuen master: dessen Nummer zaehlt nur, wenn dabei ein Abbild wechselt.
rw_neu z_r1; rw_update $R2 r2 held; rw_n8n_pin rw_lauf $R1; rw_ende reconfigure-nach-halt "$R2|$R1|Daten $R1|1 ja"
rw_text2 RW.ende-reconfigure-nach-halt-text $R1 $R2 "Oder setz Programm und Daten auf den Stand vor dem früheren Update zurück: „$RWC rollback“.$RWV"
rw_neu z_r2; rw_frueh rw_update $R2 r2; rw_n8n_pin rw_lauf $R1; rw_ende reconfigure-nach-frueh "$R2|$R1|Daten $R1|1 ja"
rw_text2 RW.ende-reconfigure-nach-frueh-text $R1 $R2 'Oder setz Programm und Daten'
rw_neu z_r3; rw_frueh rw_update $R2 r2; rw_lauf $R1; rw_ende reconfigure-gleiche-abbilder "$R2|$R1|Daten $R1|1 ja"
eq RW.ende-reconfigure-gleiche-abbilder-kein-text2 '' "$(rw_erg open_to)"
rw_update $R1 r1; rw_ende reconfigure-gleiche-abbilder-dann-altes "$R1|$R1|Daten $R1|1 nein"
# Der Rueckweg selbst scheitert spaet, so wie ihn aeltere Fassungen hinterliessen (Daten wieder R1, VERSION noch R2, kein Vermerk).
rw_rueck_spaet() { rw_neu "$1"; rw_update $R2 r2; rw_zurueck; echo "$R2" > "$RW/VERSION"; rm "$RW/state/rollback.pending"; rw_lauf $R1 spaet; }
rw_rueck_spaet z_w1; rw_update $R2 r2; rw_ende rueckweg-scheitert-dann-neues "$R2|$R2|Daten $R2|2 nein"
rw_rueck_spaet z_w2; rw_update $R1 r1; rw_ende rueckweg-scheitert-dann-altes "$R1|$R1|Daten $R1|2 nein"
rw_rueck_spaet z_w3; rw_update $R2 r2 spaet; rw_update $R1 r1; rw_ende rueckweg-scheitert-neues-auch "$R1|$R1|halb $R2|2 ja"
rw_text2 RW.ende-rueckweg-scheitert-neues-auch-text $R1 $R2 "Oder geh zurück auf $R2, die Version vor dem früheren Update"
rw_rueck_spaet z_w4; rw_lauf $R2; eq RW.ende-rueckweg-scheitert-reconfigure 'ja ' "$(rw_merkzettel) $(rw_erg open_to)"
rw_sagt RW.ende-rueckweg-scheitert-reconfigure-text "Ein früheres Update wurde nicht abgeschlossen. Die Sicherung von vorher ist noch da. Fortsetzen: „$RWC update“."
rw_neu z_w5; rw_update $R2 r2; rw_zurueck; rw_frueh rw_lauf $R1; rw_update $R2 r2 spaet
eq RW.ende-rueckweg-frueh-dann-spaet-gesichert "Daten $R1" "$(cat "$RW/bk/pre-upgrade-2.dump.gpg" 2>/dev/null)"
rw_update $R3 r3; rw_ende rueckweg-frueh-dann-naechstes "$R3|$R3|Daten $R3|2 nein"
# Merkzettel einer Fassung ohne TO_RELEASE und SWAPPING: was sie versuchte, ist nicht bekannt; es zaehlt ab diesem Lauf.
rw_alt_zettel() { sed -i '/^TO_RELEASE=/d; /^SWAPPING=/d' "$RW/state/upgrade.pending"; }
rw_neu z_a1; rw_update $R2 r2 spaet; rw_alt_zettel; rw_update $R1 r1; eq RW.ende-alter-merkzettel nein "$(rw_merkzettel)"
rw_neu z_a2; export RW_KEY=''; rw_update $R2 r2 spaet; unset RW_KEY; rw_alt_zettel; rw_update $R1 r1 n8n; rw_lauf $R1 n8n
rw_ende alter-merkzettel-nie-halb-gesichert "$R1|$R1|halb $R2|0 ja"
# dev-Staende lassen sich nicht vergleichen: der Merkzettel geht, eine Release-Nummer verdraengt ein dev-Stand aber nie.
rw_neu z_d1; sed -i "s/ $R3\$/ -/" "$RW/imgs"; rw_update $R2 r2 spaet; rw_update dev-0123abc r3; eq RW.ende-dev nein "$(rw_merkzettel)"
rw_neu z_d2; sed -i "s/ $R3\$/ -/" "$RW/imgs"; rw_update $R2 r2 spaet; rw_update dev-0123abc r3 n8n; rw_update $R1 r1
rw_ende dev-dazwischen "$R1|$R1|halb $R2|1 ja"
rw_neu z_o; export RW_KEY=''; rw_update $R3 r3 spaet; unset RW_KEY; rw_update $R2 r2; rw_ende ohne-sicherung "$R2|$R2|halb $R3|0 ja"
rw_text2 RW.ende-ohne-sicherung-text $R2 $R3 'Ein Rückweg ist hier nicht möglich.'

# Abbruch mitten im Schreiben: Begleitdatei und Rueckweg-Ziel sind danach ganz oder gar nicht da.
rw_neu metaab; rw_update $R2 r2 spaet; export RW_KILL=cp; rw_lauf $R2 spaet; unset RW_KILL
eq RW.meta-nie-halb "$R1" "$(read_env_value "$RW/bk/pre-upgrade-1.dump.gpg.meta" FROM_RELEASE 2>/dev/null)"
rw_neu zielab; export RW_KILL=ziel; rw_update $R2 r2 spaet; unset RW_KILL; rw_lauf $R2 spaet; rw_zurueck
eq RW.ziel-nie-halb "$R1|$R1|Daten $R1|1" "$(rw_stand)"

# Laesst sich die Nummer nicht abfragen, ist das kein dev-Stand: nichts eintragen, nichts raeumen.
rw_neu blind; rw_update $R2 r2 held; export RW_BLIND=1; rw_lauf $R2 spaet; unset RW_BLIND
eq RW.nummer-unlesbar-kein-ziel '' "$(read_env_value "$RW/state/upgrade.pending" FROM_MASTER_IMAGE 2>/dev/null)"
rw_lauf $R2 spaet; rw_zurueck; eq RW.nummer-unlesbar-spaeter-nachgetragen "$R1|$R1|Daten $R1|1" "$(rw_stand)"
rw_neu blindend; rw_update $R2 r2 spaet; export RW_BLIND=1; rw_lauf $R2; unset RW_BLIND
eq RW.nummer-unlesbar-raeumt-nicht ja "$(rw_merkzettel)"

# `changed` traegt die Aussage im Chat: false = "nichts geaendert, laeuft weiter wie bisher", ohne Rat zum Rueckweg.
for f in held vorpruefung laden sicherung; do
  rw_neu "ch_$f"; rw_update $R2 r2 "$f"
  eq "RW.frueh-changed-false-$f" "false an Daten $R1 nein" "$(rw_erg changed) $(cat "$RW/n8n") $(cat "$RW/db") $(rw_merkzettel)"
done
rw_neu ch_aus; export RW_N8N_DEAD=1; rw_update $R2 r2 sicherung; unset RW_N8N_DEAD
eq RW.sicherung-scheitert-n8n-aus 'true aus' "$(rw_erg changed) $(cat "$RW/n8n")"
rw_sagt RW.sicherung-scheitert-n8n-aus-satz 'dein Assistent antwortet gerade nicht'
rw_neu ch_spaet; rw_update $R2 r2 spaet; eq RW.spaet-changed-true true "$(rw_erg changed)"
rw_lauf $R2 vorpruefung; eq RW.mit-merkzettel-changed-true true "$(rw_erg changed)"

rw_db() { eq "$1" "db false $R2|$R1|Daten $R1|0 nein" "$(rw_erg reason_code) $(rw_erg changed) $(rw_stand) $(rw_merkzettel)"; }
rw_neu pg_aus; echo aus > "$RW/pg"; rw_update $R2 r2; rw_db RW.postgres-aus
rw_sagt RW.postgres-aus-befehle 'Prüfen: „docker exec -it lifeagents-master lifeagents doctor“. Danach erneut starten: „docker exec -it lifeagents-master lifeagents update“.'
# Ein angehaltenes Postgres geht fuer die Pruefung so an, wie es ist: Den Container des neuen Stands gibt es erst nach der Sicherung.
rw_neu pg_steht; echo aus > "$RW/pg"; export RW_PG_KOMMT=1 RW_PG_IMG=pg:alt; rw_update $R2 r2; eq RW.postgres-steht-startet-unveraendert "alt $R2|$R2|Daten $R2|1" "$(head -n1 "$RW/pg.start") $(rw_stand)"
rw_neu pg_weg; echo aus > "$RW/pg"; unset RW_PG_IMG; rw_update $R2 r2; unset RW_PG_KOMMT; eq RW.postgres-container-fehlt-wird-angelegt "neu $R2|$R2|Daten $R2|1" "$(head -n1 "$RW/pg.start") $(rw_stand)"
rw_neu pg_err; export RW_PG=fehler; rw_update $R2 r2; rw_db RW.abfrage-scheitert
rw_neu pg_leer; export RW_PG=leer; rw_update $R2 r2; unset RW_PG
eq RW.keine-datenbank "ok $R2|$R2|Daten $R2|0" "$(rw_erg status) $(rw_stand)"

# Neuinstallation (keine VERSION): eine unerreichbare Datenbank ist hier normal und haelt nichts auf.
rw_neu frisch_aus; rm "$RW/VERSION"; echo aus > "$RW/pg"; rw_n8n_pin rw_lauf $R1
eq RW.neuinstallation-postgres-aus "ok $R1|$R1|Daten $R1|0 nein" "$(rw_erg status) $(rw_stand) $(rw_merkzettel)"
rw_neu frisch_err; rm "$RW/VERSION"; export RW_PG=fehler; rw_n8n_pin rw_lauf $R1; unset RW_PG
eq RW.neuinstallation-abfrage-scheitert "ok $R1|$R1|Daten $R1|0 nein" "$(rw_erg status) $(rw_stand) $(rw_merkzettel)"

# `reconfigure` spielt nach einem gescheiterten Update den alten Baum im neuen master ein: der Merkzettel bleibt.
rw_neu reconf; rw_update $R2 r2 spaet; rw_lauf $R1
eq RW.reconfigure-raeumt-nicht "ok ja 1" "$(rw_erg status) $(rw_merkzettel) $(find "$RW/bk" -name '*.dump.gpg' | wc -l | tr -d ' ')"
rw_text2 RW.reconfigure-befehl $R1 $R2 "Oder setz Programm und Daten auf den Stand vor dem früheren Update zurück: „$RWC rollback“.$RWV"
rw_neu reconf0; export RW_KEY=''; rw_update $R2 r2 spaet; eq RW.ohne-schluessel-sagt-keine-sicherung 'backup=' "$(grep '^backup=' "$RW/ergebnis")"; rw_lauf $R1; unset RW_KEY
rw_text2 RW.reconfigure-ohne-sicherung $R1 $R2 'Ein Rückweg ist hier nicht möglich.'
rw_neu dev; sed -i "s/ $R2\$/ -/" "$RW/imgs"; rw_update dev-0123abc r2 spaet; rw_lauf dev-0123abc
eq RW.dev-raeumt "ok nein" "$(rw_erg status) $(rw_merkzettel)"
# dev-Stand ohne master-Wechsel (nur ein neuer n8n-Pin): das laufende Programm ist das Ziel, der Erfolg raeumt.
rw_neu devbleibt; sed -i "s/ $R1\$/ -/" "$RW/imgs"; echo dev-0123abc > "$RW/VERSION"; rw_n8n_pin rw_lauf dev-0123abc spaet
eq RW.dev-ohne-wechsel-ziel "$(rw_ref r1) ja" "$(read_env_value "$RW/state/upgrade.pending" FROM_MASTER_IMAGE 2>/dev/null) $(rw_merkzettel)"
rw_n8n_pin rw_lauf dev-0123abc; eq RW.dev-ohne-wechsel-raeumt "ok nein" "$(rw_erg status) $(rw_merkzettel)"

# Schon beim Laden gescheitert: "nichts geaendert" gilt nur ohne offenes Update. Mit einem nennt die Meldung dessen Sicherung.
rw_laden() (   # rw_laden <merkzettel> -> "<changed>|<backup>"
  UPGRADE_MARKER="$1"; export LIFEAGENTS_RESULT_FILE="$W/rwl.ergebnis"; rm -f "$LIFEAGENTS_RESULT_FILE"
  require_root() { :; }; update_lock_acquire() { :; }; _ensure_release_deps() { exit 1; }
  ( fetch_and_run_release latest ) >/dev/null 2>&1
  printf '%s|%s' "$(read_env_value "$LIFEAGENTS_RESULT_FILE" changed)" "$(read_env_value "$LIFEAGENTS_RESULT_FILE" backup)"
)
echo x > "$W/rwl.gpg"; printf 'BACKUP=%s\nFROM_RELEASE=v9.1.0\nFROM_MASTER_IMAGE=m:1\n' "$W/rwl.gpg" > "$W/rwl.offen"
printf 'BACKUP=%s\nFROM_RELEASE=v9.1.0\n' "$W/rwl.gpg" > "$W/rwl.ohneprog"   # das alte Programm ist nicht mehr da: `rollback` hielte an
printf 'BACKUP=%s\nSWAPPING=1\nTO_RELEASE=v9.3.0\nFROM_RELEASE=v9.1.0\nFROM_MASTER_IMAGE=m:1\n' "$W/rwl.gpg" > "$W/rwl.aelter"
eq RW.laden-ohne-offenes-update 'false|' "$(rw_laden "$W/rwl.fehlt")"
eq RW.laden-mit-offenem-update "true|$W/rwl.gpg" "$(rw_laden "$W/rwl.offen")"

# Der Wechsel merkt sich seinen Ausgang als eigenes Abbild (einmal), damit eine spaetere Wiederholung ihn findet.
rw_merken() (
  UPGRADE_STATE_DIR="$W/rwm"; SWAP_DIR="$W/rwm/swap"; SWAP_STATE="$SWAP_DIR/state"; mkdir -p "$UPGRADE_STATE_DIR"; printf 'services: {}\n' > "$W/rwm/c.yml"
  LA_COMPOSE_FILE="$W/rwm/c.yml"; LA_MASTER_IMAGE="$(rw_ref r1)"; update_lock_acquire() { :; }
  for _ in 1 2; do ( master_swap_begin v9.1.0 "$W/rwm/c.yml" "$(rw_ref r2)" ) >/dev/null 2>&1; rm -f "$SWAP_STATE"; done
  cat "$UPGRADE_STATE_DIR/$LA_OWN_IMAGES_FILE" 2>/dev/null
)
eq RW.wechsel-merkt-ausgang "$(rw_ref r1)" "$(rw_merken)"
# Scheitert die Uebergabe, ist bei einem Update nichts geschehen; beim Rueckweg sind die Daten schon getauscht.
rw_wechsel_text() (   # rw_wechsel_text <fall> <update|rollback> -> die Meldung
  UPGRADE_STATE_DIR="$W/rwt"; SWAP_DIR="$W/rwt/swap"; SWAP_STATE="$SWAP_DIR/state"; mkdir -p "$UPGRADE_STATE_DIR"; printf 'services: {}\n' > "$W/rwt/c.yml"; rm -f "$W/rwt/n"
  LA_COMPOSE_FILE="$W/rwt/c.yml"; LA_MASTER_IMAGE="$(rw_ref r1)"; LA_STACK_VARS=LA_MASTER_IMAGE; LANG=C.UTF-8
  update_lock_acquire() { :; }; rt_core_changing() { return 1; }; rt_app_db_mb() { echo 0; }; rt_image_ensure() { :; }; rt_target_precheck() { :; }; rt_swap_helper_start() { :; }
  case "$1" in
    abbild) LA_MASTER_IMAGE='' ;;
    kern) rt_core_changing() { return 0; } ;;
    sperre) update_lock_acquire() { return 1; } ;;
    laden) rt_image_ensure() { return 1; } ;;
    umbruch) LA_STACK_VARS=RW_ZEILEN; RW_ZEILEN=$'a\nb' ;;
    kern-spaet) rt_core_changing() { [ -e "$W/rwt/n" ] || { : > "$W/rwt/n"; return 1; }; } ;;
    helfer) rt_swap_helper_start() { return 1; } ;;
  esac
  master_swap_begin v9.1.0 "$W/rwt/c.yml" "$(rw_ref r2)" "$2" 2>&1
)
for f in abbild kern sperre laden umbruch kern-spaet helfer; do
  case "$(rw_wechsel_text "$f" update)" in *'ichts geändert'*) pass "RW.wechsel-$f-update" ;; *) fail "RW.wechsel-$f-update" "$(rw_wechsel_text "$f" update)" ;; esac
  case "$(rw_wechsel_text "$f" rollback)" in *'ichts geändert'*|*'Update abgebrochen'*|'') fail "RW.wechsel-$f-rueckweg" "$(rw_wechsel_text "$f" rollback)" ;; *) pass "RW.wechsel-$f-rueckweg" ;; esac
done

# Der Runner bricht vor dem Update ab (kaputtes Tag, dev-Stand, Netz, Platz) oder der Wechsel rollt zurueck: "nichts geaendert"
# gilt nur ohne offenes frueheres Update, sonst true mit dessen Sicherung.
rw_runner() (   # rw_runner <fall> <merkzettel> -> "<outcome> <changed>|<backup>", wie es an core.fn_update_request_finish geht
  UPGRADE_MARKER="$2"; rm -f "$W/rwr.p"
  _ur_sql() { case "$2" in *fn_update_request_finish*) printf '%s' "$1" > "$W/rwr.p" ;; *fn_update_cmp*) release_cmp "$(jq -r .a <<<"$1")" "$(jq -r .b <<<"$1")" ;; esac; }
  _ur_reports_flush() { :; }; _ur_alert() { :; }; _ur_notice() { :; }; _up_stop() { :; }; _ur_lock_release() { :; }; _ur_bot_up() { :; }
  _gh_http() { printf '{"tag_name":"%s"}' "${RWR_LATEST-v9.2.0}" > "$3"; printf '%s' "$RWR_HTTP"; }; _ur_free_kb() { echo 1; }; RWR_HTTP=200
  master_swap_resolve() { printf '%s' "$RWR_SWAP"; }; master_swap_close() { :; }; svc_start() { :; }
  _swap_get() { case "$1" in REQUEST_ID) echo 7 ;; TAG) echo v9.2.0 ;; MODE) echo update ;; esac; }
  case "$1" in
    tag) _ur_run_one 7 kaputt update v9.1.0 ;;
    dev) _ur_run_one 7 v9.2.0 update dev ;;
    netz) RWR_HTTP=000; _ur_run_one 7 v9.2.0 update v9.1.0 ;;
    platz) _ur_run_one 7 v9.2.0 update v9.1.0 ;;
    zurueck) RWR_SWAP=rolled_back; _ur_swap_continue ;;
    unterbrochen) RWR_SWAP=interrupted; _ur_swap_continue ;;
    abgleich) _ur_run_one 7 v9.3.0 retry v9.1.0 ;;
    ok|partial) printf 'status=%s\nchanged=true\nopen_to=v9.3.0\nbackup=/b.gpg\n' "$1" > "$W/rwr.erg"; _ur_conclude 7 0 "$W/rwr.erg" "$W/rwr.log" ;;
    held) printf 'status=held\nchanged=false\n' > "$W/rwr.erg"; _ur_conclude 7 0 "$W/rwr.erg" "$W/rwr.log" ;;
    abbruch) printf 'status=failed\nchanged=true\n%s' "${RWR_SICH:-}" > "$W/rwr.erg"; _ur_conclude 7 1 "$W/rwr.erg" "$W/rwr.log" ;;
  esac >/dev/null 2>&1
  jq -r '"\(.outcome) \(.changed)|\(.report.backup // "")"' "$W/rwr.p"
)
for f in tag dev netz platz zurueck held; do
  o=failed; [ "$f" != held ] || o=held
  eq "RW.runner-$f-ohne-offenes-update" "$o false|" "$(rw_runner "$f" "$W/rwl.fehlt")"
  eq "RW.runner-$f-mit-offenem-update" "$o true|$W/rwl.gpg" "$(rw_runner "$f" "$W/rwl.offen")"
done
eq RW.runner-unterbrochen-nennt-sicherung "failed null|$W/rwl.gpg" "$(rw_runner unterbrochen "$W/rwl.offen")"
printf 'BACKUP=%s\n' "$W/rwl.gibtsnicht" > "$W/rwl.ohne"
eq RW.runner-offen-ohne-sicherung 'failed true|' "$(rw_runner netz "$W/rwl.ohne")"
# "Keine Sicherung" nur, wenn der Lauf es sagt: Der Key fehlt (Lauf starb vorher), ist leer (es gibt keine) oder nennt sie.
rw_runner abbruch "$W/rwl.fehlt" >/dev/null; eq RW.runner-sicherung-unbekannt false "$(jq '.report | has("backup")' "$W/rwr.p")"
RWR_SICH=$'backup=\n' rw_runner abbruch "$W/rwl.fehlt" >/dev/null; eq RW.runner-sicherung-keine '""' "$(jq -c .report.backup "$W/rwr.p")"
rw_runner netz "$W/rwl.ohne" >/dev/null; eq RW.runner-offen-ohne-sicherung-sagt-es '""' "$(jq -c .report.backup "$W/rwr.p")"

# Die neueste Version ist nicht mehr die beauftragte: "neuere gibt es" stimmt nur, wenn sie wirklich neuer ist.
rw_abgleich() { RWR_LATEST="$1" rw_runner abgleich "$W/rwl.fehlt" >/dev/null; jq -r '"\(.outcome) \(.stage)|\(.reason_code)|\(.detail)"' "$W/rwr.p"; }
eq RW.runner-neueste-ist-neuer 'superseded ||' "$(rw_abgleich v9.4.0)"
eq RW.runner-version-zurueckgezogen 'failed download|not_found|v9.3.0 ist nicht mehr verfügbar, die neueste Version ist jetzt v9.2.0.' "$(rw_abgleich v9.2.0)"
for l in '' dev; do case "$(rw_abgleich "$l")" in 'failed download|unknown|'*) pass "RW.runner-neueste-unklar-${l:-leer}" ;; *) fail "RW.runner-neueste-unklar-${l:-leer}" "$(rw_abgleich "$l")" ;; esac; done
# Installiert, aber die Daten gehoeren zu einer neueren Version: die Meldung im Chat erfaehrt, zu welcher.
for f in ok partial; do rw_runner "$f" "$W/rwl.offen" >/dev/null; eq "RW.runner-$f-offenes-ziel" v9.3.0 "$(jq -r '.report.to // ""' "$W/rwr.p")"; done
rw_schluss() (   # rw_schluss <klasse> <bot laeuft> -> Text, auf den die Fortschritts-Nachricht endet
  _ur_sql() { printf '{"class":"%s"}' "$RWS_CLASS"; }; _ur_send() { return 1; }; RWS_CLASS="$1"
  UP_STATE="$W/rws.state"; owner_tg_token() { echo t; }; owner_tg_chat_id() { echo 1; }; _up_api() { printf '%s' "${*: -1}"  >&3; }
  printf '{"id":7,"message_id":5,"stage":"cli","plan":{"done":{"text":"fertig"},"start":{"stopped":"x"},"stages":{"cli":{"stopped":"gestoppt"}}}}' > "$UP_STATE"
  { _ur_report 7 result "bot_up=$2" >/dev/null 2>&1; } 3>&1
)
eq RW.fortschritt-installiert-trotz-offenem 'text=fertig text=gestoppt' "$(rw_schluss done_open true) $(rw_schluss midway true)"
eq RW.fortschritt-bot-antwortet-nicht text=gestoppt "$(rw_schluss done_open false)"

# Ein unterbrochener Lauf (core.fn_update_request_claim) traegt keine Sicherung in seinem Auftrag: die Meldung nimmt die offene.
rw_bericht() (   # [RWB=<feld>] rw_bericht <merkzettel> [key=value] -> Feld (backup) in der Meldung
  UPGRADE_MARKER="$1"; shift; lifeagents_version_marker() { printf '%s' "$W/rwl.version"; }
  _ur_sql() { case "$2" in *'fn_update_report('*) printf '%s' "$1" > "$W/rwb.p"; printf '{}' ;; esac; }; _ur_send() { return 1; }; _up_close() { :; }
  _ur_report 7 result bot_up=true "$@" >/dev/null 2>&1; jq -r --arg f "${RWB:-backup}" '.[$f] | if . == null then "" else tostring end' "$W/rwb.p"
)
eq RW.bericht-offene-sicherung "$W/rwl.gpg" "$(rw_bericht "$W/rwl.offen")"
eq RW.bericht-leere-angabe-zaehlt-nicht "$W/rwl.gpg" "$(rw_bericht "$W/rwl.offen" backup=)"
eq RW.bericht-eigene-angabe-gewinnt /x.gpg "$(rw_bericht "$W/rwl.offen" backup=/x.gpg)"
eq RW.bericht-ohne-offenes-update '' "$(rw_bericht "$W/rwl.fehlt")"
rw_bericht "$W/rwl.fehlt" >/dev/null; eq RW.bericht-ohne-offenes-update-schweigt false "$(jq 'has("backup")' "$W/rwb.p")"
rw_bericht "$W/rwl.ohne" >/dev/null; eq RW.bericht-offen-ohne-sicherung-sagt-es '""' "$(jq -c .backup "$W/rwb.p")"
sed 's/^FROM_RELEASE=.*/FROM_RELEASE=v0.34.0/' "$W/rwl.offen" > "$W/rwl.zu-alt"; eq RW.bericht-rueckweg-nicht-mehr-ladbar false "$(RWB=can_rb rw_bericht "$W/rwl.zu-alt")"
# Kann `rollback` nicht laufen, nennt die Meldung den Weg nicht; die Sicherung selbst bleibt genannt.
eq RW.bericht-rueckweg-geht-nicht "false $W/rwl.gpg" "$(RWB=can_rb rw_bericht "$W/rwl.ohneprog") $(rw_bericht "$W/rwl.ohneprog")"
eq RW.bericht-rueckweg-geht '' "$(RWB=can_rb rw_bericht "$W/rwl.offen")"
# Ohne offenes Update naehme `rollback` die Begleitdatei der juengsten Sicherung: dieselbe entscheidet, ob die Meldung den Weg nennt.
mkdir "$W/rwl.bk"; UPGRADE_BACKUP_DIR="$W/rwl.bk"
eq RW.bericht-rueckweg-ohne-jede-sicherung false "$(RWB=can_rb rw_bericht "$W/rwl.fehlt")"
echo x > "$W/rwl.bk/pre-upgrade-1.dump.gpg"; touch -d '2 days ago' "$W/rwl.bk/pre-upgrade-1.dump.gpg"; cp "$W/rwl.ohneprog" "$W/rwl.bk/pre-upgrade-1.dump.gpg.meta"
eq RW.bericht-rueckweg-sicherung-ohne-programm false "$(RWB=can_rb rw_bericht "$W/rwl.fehlt")"
echo x > "$W/rwl.bk/pre-upgrade-2.dump.gpg"; cp "$W/rwl.offen" "$W/rwl.bk/pre-upgrade-2.dump.gpg.meta"
eq RW.bericht-rueckweg-juengste-sicherung '' "$(RWB=can_rb rw_bericht "$W/rwl.fehlt")"
# Auch ein erholter Lauf ohne Ergebnis-Datei erfaehrt, dass die Daten schon zu einer neueren Version gehoeren.
echo v9.2.0 > "$W/rwl.version"; eq RW.bericht-offenes-ziel 'v9.3.0|' "$(RWB=to rw_bericht "$W/rwl.aelter")|$(RWB=to rw_bericht "$W/rwl.offen")"
echo v9.3.0 > "$W/rwl.version"; eq RW.bericht-ziel-erreicht '' "$(RWB=to rw_bericht "$W/rwl.aelter")"
rm "$W/rwl.version"

# Stirbt ein Lauf zwischen Baum- und CLI-Tausch, ruft die alte CLI den neuen Runner, ohne upgrade_guard.sh zu laden.
rw_alte_cli() {
  mkdir -p "$W/rwa"; cp "$W/rwl.aelter" "$W/rwa/upgrade.pending"; echo v9.2.0 > "$W/rwa/VERSION"
  env -u UPGRADE_MARKER UPGRADE_STATE_DIR="$W/rwa" LIB="$ROOT/provisioning/lib" bash -c 'set -euo pipefail
    for f in common fetch_release deploy_workflows update_runner; do . "$LIB/$f.sh"; done
    require_root() { :; }; lifeagents_db_name() { N8N_DB_NAME=n8n; }; heartbeat_record() { :; }; update_lock_acquire() { :; }; master_swap_pending() { return 1; }
    lifeagents_version_marker() { printf %s "$UPGRADE_STATE_DIR/VERSION"; }; _ur_alert() { :; }; svc_start() { echo "start $1"; }; _ur_send() { return 1; }; _up_close() { :; }
    _ur_sql() { case "$2" in *request_claim*) echo "{\"recovered\":[{\"outcome\":\"interrupted\"}],\"claimed\":null}" ;; *) printf %s "$1" > "$UPGRADE_STATE_DIR/p" ;; esac; }
    update_run_requested --no-idle; _ur_report 7 result bot_up=true >/dev/null 2>&1; jq -r "\"\(.to) \(.can_rb)\"" "$UPGRADE_STATE_DIR/p"' 2>&1
}
eq RW.runner-mit-alter-cli "start n8n
v9.3.0 null" "$(rw_alte_cli)"

# doctor: offenes Update mit fertigem Befehl; den Rueckweg nennt er nur mit Sicherung und mit der Warnung vor Datenverlust.
# shellcheck source=/dev/null
rw_doctor() ( . "$ROOT/provisioning/doctor.sh" >/dev/null 2>&1; UPGRADE_MARKER="$2"; _fail=0; LA_PROJECT=la-x
  lifeagents_version_marker() { printf '%s' "$W/rwl.version"; }; pg_su_psql() { rw_dpsql "$@"; }; "$1"; echo "fail=$_fail" )
RWDC='docker exec -it la-x-master lifeagents'
eq RW.doctor-offen "  [FAIL] Ein Update wurde nicht abgeschlossen. Fortsetzen: „$RWDC update“. Nur wenn das nicht klappt, zurück auf den Stand davor: „$RWDC rollback“ (alles, was seit der Sicherung gespeichert wurde, geht dabei verloren; der Befehl fragt vorher nach).
fail=1" "$(rw_doctor _doctor_open_update "$W/rwl.offen")"
eq RW.doctor-offen-ohne-programm "  [FAIL] Ein Update wurde nicht abgeschlossen. Fortsetzen: „$RWDC update“.
fail=1" "$(rw_doctor _doctor_open_update "$W/rwl.ohneprog")"
eq RW.doctor-offen-ohne-sicherung "  [FAIL] Ein Update wurde nicht abgeschlossen. Fortsetzen: „$RWDC update“.
fail=1" "$(rw_doctor _doctor_open_update "$W/rwl.ohne")"
printf 'KEEP_DB=n8n_before_rollback\nFROM_RELEASE=v9.1.0\n' > "$W/rwl.rueckweg"; echo v9.1.0 > "$W/rwl.version"
eq RW.doctor-offener-rueckweg "  [FAIL] Der Rückweg auf v9.1.0 ist noch nicht fertig: Deine Daten sind schon zurück, das Programm ist noch nicht vollständig umgestellt. Weiter: „$RWDC rollback“ (alles, was seit dem Rückweg gespeichert wurde, geht dabei verloren; der Befehl fragt vorher nach).
fail=1" "$(RB_NOTE="$W/rwl.rueckweg" rw_doctor _doctor_open_update "$W/rwl.fehlt")"
# Der Merkzettel ohne Sicherung haelt den offenen Rueckweg nicht auf: `update` ginge vorwaerts, `rollback` bringt ihn zu Ende.
case "$(RB_NOTE="$W/rwl.rueckweg" rw_doctor _doctor_open_update "$W/rwl.ohne")" in *'Der Rückweg auf v9.1.0'*"$RWDC rollback"*) pass RW.doctor-offener-rueckweg-sicherung-fehlt ;; *) fail RW.doctor-offener-rueckweg-sicherung-fehlt "$(RB_NOTE="$W/rwl.rueckweg" rw_doctor _doctor_open_update "$W/rwl.ohne")" ;; esac
# Ein neueres Update hat den offenen Rueckweg ueberholt: nur, wenn es ganz fertig ist und beide Versionen eine Nummer haben. Sonst bleibt er offen.
rw_ueberholt() (   # rw_ueberholt <installiert> <rueckweg auf> <nachgeholt 0|1|fertig> <merkzettel> -> ueberholt | offen
  RB_NOTE="$W/rwl.ueber"; UPGRADE_MARKER="$4"; printf 'KEEP_DB=n8n_before_rollback\nFROM_RELEASE=%s\n%s' "$2" "$(case "$3" in 1) echo APPLIED=1 ;; fertig) echo DONE=1 ;; esac)" > "$RB_NOTE"
  lifeagents_version_marker() { printf '%s' "$W/rwl.uv"; }; printf '%s' "$1" > "$W/rwl.uv"; if _rb_stale; then printf 'ueberholt '; else printf 'offen '; fi
)
eq RW.rueckweg-ueberholt 'ueberholt ueberholt ueberholt ' "$(rw_ueberholt v9.1.0 v9.1.0 fertig "$W/rwl.fehlt"; rw_ueberholt v9.3.0 v9.1.0 1 "$W/rwl.fehlt"; rw_ueberholt v9.3.0-rc.1 v9.1.0 1 "$W/rwl.fehlt")"
eq RW.rueckweg-noch-offen-nummer 'offen offen offen offen ' "$(rw_ueberholt v9.1.0 v9.1.0 1 "$W/rwl.fehlt"; rw_ueberholt '' v9.1.0 1 "$W/rwl.fehlt"; rw_ueberholt dev-0123abc v9.1.0 1 "$W/rwl.fehlt"; rw_ueberholt v9.3.0 dev 1 "$W/rwl.fehlt")"
eq RW.rueckweg-noch-offen-stand 'offen offen ' "$(rw_ueberholt v9.3.0 v9.1.0 0 "$W/rwl.fehlt"; rw_ueberholt v9.3.0 v9.1.0 1 "$W/rwl.ohne")"
# Fertig ist inzwischen eine aeltere Version als die, auf die die Daten umgebaut sind: `update` allein hilft dann nicht.
echo v9.2.0 > "$W/rwl.version"
eq RW.doctor-aeltere-version "  [FAIL] Achtung, ein früheres Update ist noch nicht fertig: Installiert ist jetzt v9.2.0, deine Daten sind aber schon zum Teil auf v9.3.0 umgebaut. Gibt es v9.3.0 oder eine neuere Version schon, gib gleich ein: „$RWDC update“. Sonst warte, bis eine erscheint. Oder geh zurück auf v9.1.0, die Version vor dem früheren Update: „$RWDC rollback“.$RWV
fail=1" "$(rw_doctor _doctor_open_update "$W/rwl.aelter")"
echo v9.1.0 > "$W/rwl.version"
RWDZ="  [FAIL] Ein Update auf v9.3.0 wurde nicht abgeschlossen. Fortsetzen: „$RWDC update“. Hat dir eine Nachricht gesagt, dass es v9.3.0 nicht mehr gibt, warte stattdessen auf eine neuere Version."
eq RW.doctor-gescheitert-raet-fortsetzen "$RWDZ Klappt das Fortsetzen nicht oder willst du nicht warten, kannst du auf den Stand davor zurück: „$RWDC rollback“ (alles, was seit der Sicherung vor diesem Update gespeichert wurde, geht dabei verloren; der Befehl fragt vorher nach).
fail=1" "$(rw_doctor _doctor_open_update "$W/rwl.aelter")"
grep -v '^BACKUP=' "$W/rwl.aelter" > "$W/rwl.zielohne"
eq RW.doctor-gescheitert-ohne-sicherung "$RWDZ
fail=1" "$(rw_doctor _doctor_open_update "$W/rwl.zielohne")"
eq RW.doctor-kein-offenes-update 'fail=0' "$(rw_doctor _doctor_open_update "$W/rwl.fehlt")"
# Das letzte Update im doctor: Sicherung des offenen Updates mitgeben (die Felder aus dem Auftrag nimmt core.fn_update_report selbst).
# real-path-test: tests/db/core/test_fn_update_requests.sql (Abschnitt 19: dieselbe Abfrage-Datei gegen die Test-DB)
rw_dpsql() { local a f=''; for a in "$@"; do [ "$f" = -f ] && [ -r "$a" ] && echo "Hilfe ${a##*/}"; f="$a"; case "$a" in backup=*|can_rb=*|cli_tty=*|to=*|stand=*) echo "$a" ;; esac; done; }
eq RW.doctor-letztes-update "  [WARN] Das letzte Update hat nicht vollständig geklappt:
         cli_tty=$RWDC
         backup=$W/rwl.gpg
         can_rb=
         to=
         stand=
         Hilfe update_last_failed.sql
fail=0" "$(rw_doctor _doctor_last_update "$W/rwl.offen")"
# Das Ziel des offenen Updates; die installierte Version nur ohne offenes Update (sie sagt dann, ob es laengst gelungen ist).
eq RW.doctor-letztes-update-ziel 'to=v9.3.0 stand= | to= stand=v9.1.0 ' "$(for m in aelter fehlt; do rw_doctor _doctor_last_update "$W/rwl.$m" | grep -o 'to=.*\|stand=.*' | tr '\n' ' '; [ "$m" = fehlt ] || printf '| '; done)"
case "$(rw_doctor _doctor_last_update "$W/rwl.ohneprog")" in *'can_rb=false'*) pass RW.doctor-letztes-update-ohne-programm ;; *) fail RW.doctor-letztes-update-ohne-programm "$(rw_doctor _doctor_last_update "$W/rwl.ohneprog")" ;; esac
eq RW.doctor-letztes-update-offener-rueckweg 'fail=0' "$(RB_NOTE="$W/rwl.rueckweg" rw_doctor _doctor_last_update "$W/rwl.offen")"
rw_dpsql() { :; }; eq RW.doctor-letztes-update-gut 'fail=0' "$(rw_doctor _doctor_last_update "$W/rwl.fehlt")"

# Meldungen: "dieser Versuch" statt "nichts geaendert" (ein frueheres Update kann offen sein), Befehle samt docker-Aufruf.
rw_major() ( LA_PROJECT=la-x; PG_VERSION=17; svc_is_active() { :; }; pg_su_exec() { echo 16; }; die_because() { echo "$2"; exit 1; }; upgrade_detect )
case "$(rw_major)" in *'Update abgebrochen, dieser Versuch hat nichts geändert.') pass RW.pg-major-satz ;; *) fail RW.pg-major-satz "$(rw_major)" ;; esac
rw_keinziel() ( LA_PROJECT=la-x; UPGRADE_MARKER="$W/rwl.ziel"; printf 'FROM_RELEASE=v9.1.0\n' > "$UPGRADE_MARKER"; _upg_master_of() { return 1; }; _upg_record_master_from 2>&1 )
case "$(rw_keinziel)" in *"aber '$RWDC rollback' kann danach nicht auf v9.1.0 zurückgehen."*) pass RW.kein-ziel-befehl ;; *) fail RW.kein-ziel-befehl "$(rw_keinziel)" ;; esac

# `reconfigure core` spielt den alten Baum ein: bei offenem Update oder Rueckweg haelt es vor der ersten Frage an.
# hand-injected: ui_interactive (ein Terminal liegt vor), die Fragen selbst sind Attrappen, sie duerfen gar nicht erst kommen
rw_reconf() {   # rw_reconf <reconfigure|anwenden> -> gefragt | angewendet | <befehl aus der Meldung>
  local was=_host_reconfigure; [ "$1" = reconfigure ] || was=run_installed_release
  : > "$RW/frage"
  rw_bash "$(cat "$RW/VERSION")" - ". \"\$LIB_DIR/fetch_release.sh\"; . \"\$LIB_DIR/reconfigure_cli.sh\"
    ui_interactive() { return 0; }; _pkg_resolve_env() { echo gefragt > \"\$RW/frage\"; exit 1; }
    lifeagents_runtime_dir() { printf '%s' \"\$RWT/img\"; }; _release_workdir_new() { mktemp -d; }; _exec_applier() { echo angewendet > \"\$RW/frage\"; exit 0; }
    $was"
  if [ -s "$RW/frage" ]; then cat "$RW/frage"; else grep -oE 'lifeagents (update|rollback)“' "$RW/log" | tail -n1; fi
}
rw_neu rc_frei; eq RW.reconfigure-frei 'gefragt angewendet' "$(rw_reconf reconfigure) $(rw_reconf anwenden)"
rw_neu rc_held; rw_update $R2 r2 held; eq RW.held-reconfigure-update 'lifeagents update“ lifeagents update“' "$(rw_reconf reconfigure) $(rw_reconf anwenden)"
rw_neu rc_offen; rw_update $R2 r2 spaet; eq RW.reconfigure-fragt-nicht 'lifeagents update“ lifeagents update“' "$(rw_reconf reconfigure) $(rw_reconf anwenden)"
rw_neu rc_zurueck; rw_update $R2 r2; rw_zurueck wechsel; eq RW.reconfigure-offener-rueckweg 'lifeagents rollback“ lifeagents rollback“' "$(rw_reconf reconfigure) $(rw_reconf anwenden)"
rw_neu rc_dev; echo dev > "$RW/VERSION"; eq RW.reconfigure-dev-frei gefragt "$(rw_reconf reconfigure)"
