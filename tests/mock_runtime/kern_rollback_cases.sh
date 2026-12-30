# kern_rollback_cases.sh — RK: der Dienst kern (provisioning/kern) bei Rueckweg, Update, Koppeln, Purge. Eingebunden von cases.sh nach
# rollback_abort_cases.sh (nutzt dessen Aufbau: ra_*, rw_*). Der laufende Dienst ist $RW/kern (an|aus), seine kern.env liegt in $RW/kdir.
# Zwei Zustaende sind verboten: Er laeuft mit alter kern.env auf zurueckgeholten Daten, oder er steht, obwohl seine kern.env noch gilt.
# real-path-test: .github/workflows/genericity.yml (Rueckweg mit laufendem Dienst kern, ab T10)
# shellcheck shell=bash disable=SC2016,SC2030,SC2031,SC2034,SC2153,SC2154,SC2329  # Kind-Skripte in einfachen Quotes; R1, R2, RW setzt der Aufbau, Attrappen ruft der Lib-Code
# hand-injected: wie in rollback_abort_cases.sh: echter master-Wechsel, nur ein Versuch, ob der Bot antwortet
export RW_WECHSEL=echt UPDATE_BOT_WAIT_TRIES=1

rk_an() { export LA_KERN_DIR="$RW/kdir"; mkdir -p "$LA_KERN_DIR"; echo an > "$RW/kern"; echo KERN_CRONS_READY=example.daily > "$LA_KERN_DIR/kern.env"; }
rk_neu() { ra_neu "$1" mitdienst; export LA_KERN_DIR="$RW/kdir"; }
rk_env() { if [ -s "$LA_KERN_DIR/kern.env" ]; then echo da; else echo weg; fi; }
rk_lage() { printf 'n8n %s, Dienst %s, kern.env %s' "$(cat "$RW/n8n")" "$(cat "$RW/kern")" "$(rk_env)"; }
rk_verboten() { case "$(cat "$RW/kern") $(rk_env) $(cat "$RW/db")" in "an da Daten $R1") printf ' laeuft-auf-alten-Daten' ;; esac; }
rk_passt() { case "$(cat "$RW/kern") $(rk_env) $(cat "$RW/db")" in "an da Daten $R2"|"aus weg Daten $R1") ;; *) printf ' %s auf %s' "$(rk_lage)" "$(cat "$RW/db")" ;; esac; }
ra_neu mitdienst; rk_an

rk_neu ks; RW_ABBRUCH=0 ra_zurueck; cp "$RW/punkte" "$W/ra_erg/dienst.punkte"; RK_N="$(ra_punkte)"
eq RK.steht-vor-dem-tausch 'n8n kern umbenennen kern.env ' "$(sed -nE 's/.* stop (n8n|kern)$/\1/p; s/^(umbenennen)$/\1/p; s/^rm .*(kern\.env)$/\1/p' "$RW/punkte" | tr '\n' ' ')"
ra_minute; eq RK.nach-dem-rueckweg-aus "$RA_FERTIG | n8n an, Dienst aus, kern.env weg" "$(ra_lage) | $(rk_lage)"
RK_NICHTS="$R2|$R2|Daten $R2|1 | n8n an, Dienst an, kern.env da"
rk_neu kf; RW_KERN_FEST=1 ra_zurueck; eq RK.laesst-sich-nicht-anhalten "$RK_NICHTS" "$(rw_stand) | $(rk_lage)"
rw_sagt RK.laesst-sich-nicht-anhalten-satz 'Der Dienst kern ließ sich nicht anhalten.'
rk_neu kt; ra_zurueck tausch; eq RK.tausch-scheitert-beide-wieder-an "$RK_NICHTS" "$(rw_stand) | $(rk_lage)"
rk_abbruch() { rk_neu "k$1"; RW_ABBRUCH="$1" ra_zurueck; rk_verboten; ra_minute; rk_passt; ra_heil; }
ra_reihe dienst "$RK_N" rk_abbruch
# Strom weg gleich nach dem Tausch, dann startet der Verbund alles, was da ist (sc_start in stack_core.sh).
rk_neu kw; RW_ABBRUCH="$(($(grep -nm1 '^umbenennen' "$W/ra_erg/dienst.punkte" | cut -d: -f1) + 1))" ra_zurueck
eq RK.tot-nach-dem-tausch "Daten $R1 | n8n aus, Dienst aus, kern.env da" "$(cat "$RW/db") | $(rk_lage)"
echo an | tee "$RW/n8n" > "$RW/kern"; cp -a "$RW" "$RW.stopp"
RW_KERN_FEST=1 ra_minute; eq RK.verbund-start-dienst-haengt 'n8n an, Dienst an, kern.env weg' "$(rk_lage)"
ra_minute; eq RK.verbund-start-naechste-minute 'n8n an, Dienst aus, kern.env weg' "$(rk_lage)"
rm -rf "$RW"; mv "$RW.stopp" "$RW"
RW_KERN_FEST=stopp ra_minute; eq RK.verbund-start-nach-dem-tausch 'n8n an, Dienst aus, kern.env weg' "$(rk_lage)"
# Das dritte Schreiben des Vermerks ist das erste nach dem Tausch.
rk_neu kv; RW_VOLL=3 ra_zurueck; eq RK.platte-voll-nach-dem-tausch "$R2|$R2|Daten $R1|1 | n8n an, Dienst aus, kern.env weg" "$(rw_stand) | $(rk_lage)"

# Update: Alles ist schon getauscht, nur der Abschluss fehlt. Der Dienst haelt an, sonst liefe er mit altem Code weiter.
rw_neu k_fort; rk_an; RW_ABBRUCH=0 rw_update "$R2" r2 spaet; eq RK.update-haelt-an 'aus da' "$(cat "$RW/kern") $(rk_env)"
eq RK.update-haelt-n8n-zuerst-an 'n8n kern ' "$(sed -nE 's/.* stop (n8n|kern)$/\1/p' "$RW/punkte" | tr '\n' ' ')"
echo "$R2" > "$RW/VERSION"; rk_an; rw_lauf "$R2"
eq RK.fortgesetztes-update-haelt-an 'ok aus da' "$(rw_erg status) $(cat "$RW/kern") $(rk_env)"
# Womit er wieder anläuft: `start` weckt den alten Container mit seiner alten Umgebung, `up` nimmt die compose.yml des laufenden master. Ist noch
# nichts umgebaut, liefe er mit deren Schaltern auf dem alten Stand; ist umgebaut, kämen sie mit `start` nie an.
rk_start() { sort -u "$RW/kern.start" 2>/dev/null | paste -sd,; }
RK_ALT='start kern' RK_NEU='up -d --no-deps kern'
rw_neu k_sich; rk_an; ra_update sicherung; eq RK.sicherung-scheitert-beide-wieder-an 'n8n an, Dienst an, kern.env da' "$(rk_lage)"
eq RK.sicherung-scheitert-alter-container "$RK_ALT" "$(rk_start)"
rw_neu k_spaet; rk_an; ra_update spaet; eq RK.update-scheitert-beide-wieder-an 'n8n an, Dienst an, kern.env da' "$(rk_lage)"
eq RK.update-scheitert-neue-compose "$RK_NEU" "$(rk_start)"
# hand-injected: kern.env schreibt sonst der Abgleich des alten Release, install_kern ist hier eine Attrappe
rk_neu k_teil; ra_zurueck; rk_an; ra_minute paket; eq RK.rueckweg-unvollstaendig-neue-compose "ja $RK_NEU" "$(ra_vermerk) $(rk_start)"
# Der Vermerk jenes Rückwegs liegt noch, wenn das nächste Update vor jedem Umbau scheitert.
rm "$RW/kern.start"; ra_update sicherung; eq RK.vermerk-von-frueher-alter-container "ja $RK_ALT" "$(ra_vermerk) $(rk_start)"
# Der Lauf starb, waehrend beide standen: ein zurueckgerollter master-Wechsel bzw. ein liegen gebliebener Merkzettel.
for f in zurueckgerollt vor-dem-umbau unterbrochen; do
  rw_neu "k_$f"; rk_an; echo aus > "$RW/kern"; echo aus > "$RW/n8n"
  if [ "$f" = zurueckgerollt ]; then printf 'PHASE=rolled_back\nMODE=update\nTAG=%s\n' "$R2" > "$RW/swap/state"; ra_minute
  else echo "SWAPPING=$([ "$f" = vor-dem-umbau ] || echo 1)" > "$RW/state/upgrade.pending"; rw_bash "$R1" - 'for f in fetch_release update_runner; do . "$LIB_DIR/$f.sh"; done
    _ur_sql() { echo "{\"recovered\":[],\"claimed\":null}"; }; update_run_requested --no-idle'; fi
  eq "RK.$f-beide-wieder-an" 'n8n an, Dienst an, kern.env da' "$(rk_lage)"
  eq "RK.wiederanlauf ($f)" "$([ "$f" = unterbrochen ] && echo "$RK_NEU" || echo "$RK_ALT")" "$(rk_start)"
done
unset RW_WECHSEL UPDATE_BOT_WAIT_TRIES

# Das echte main ruft den Abgleich einmal, nach den Paketen; sein Fehler macht den Lauf unvollstaendig.
rk_main() {   # rk_main <rc von install_kern> -> <Reihenfolge> <Ergebnis>
  rw_neu "k_main$1${RK_LANG:-}"; RK_RC="$1" rw_lauf "$R1" paket; printf '%s%s %s' "$(tr '\n' ' ' < "$RW/folge")" "$(rw_erg status)" "$(rw_erg failed_packages)"
}
echo 'pkg_install_one() { echo paket >> "$RW/folge"; }; install_kern() { echo dienst >> "$RW/folge"; return "${RK_RC:-0}"; }; backup_kit_lang() { printf "%s" "${RK_LANG:-de}"; }' >> "$RWT/stubs.sh"
eq RK.main-ruft-abgleich 'paket dienst ok ' "$(rk_main 0)"
for s in de en ko; do eq "RK.main-nennt-den-ausfall ($s)" "paket dienst partial $(jq -r '."core.update.part.kern"' "$ROOT/packages/core/locales/$s.json")" "$(RK_LANG=$s rk_main 1)"; done

# Purge: Waehrend das Schema faellt, steht der Dienst; danach laeuft er wieder, auch wenn der Purge scheitert.
# Der Abgleich faellt hier immer aus, wie bei belegter Update-Sperre.
rk_purge() {   # rk_purge <rc der Datenbank> [stand davor] [--keep-data] -> <Dienst waehrend des Purge> <danach>
  rw_neu "k_purge$1${2:-}${3:-}"; rk_an; echo "${2:-an}" > "$RW/kern"
  rw_bash "$R1" - '. "$LIB_DIR/pkg_lifecycle.sh"; _pkg_psql_scalar() { echo "{\"ok\":true,\"dependents\":[]}"; }; _pkgt_teardown() { :; }; _pkg_refresh_surfaces() { :; }
    _pkg_psql_exec() { cp "$RW/kern" "$RW/waehrend"; return '"$1"'; }; pkg_cmd_uninstall finance '"${3:---purge}"' --yes'
  printf '%s %s' "$(cat "$RW/waehrend" 2>/dev/null)" "$(cat "$RW/kern")"
}
eq RK.purge-scheitert-dienst-laeuft-wieder 'aus an' "$(rk_purge 1)"
eq RK.purge-gelingt-dienst-laeuft-wieder 'aus an' "$(rk_purge 0)"
# Ein laufendes Update hatte ihn schon angehalten: Nur das startet ihn wieder.
eq RK.vorher-aus-bleibt-aus 'aus aus|aus aus| aus' "$(rk_purge 1 aus)|$(rk_purge 0 aus)|$(rk_purge 0 aus --keep-data)"
unset LA_KERN_DIR

# Koppeln: Startet der Dienst nicht, gelingt es trotzdem. Ein Fehler bei den Befehlsmenues zaehlt weiter.
rk_koppeln() (   # rk_koppeln <rc install_kern> <rc Befehlsmenues>
  # shellcheck source=/dev/null
  . "$ROOT/provisioning/lib/owner_connect.sh"; _kern_leave_alone() { return 1; }
  _owner_chat_id_db() { echo 4711; }; deploy_workflows() { :; }; _owner_psql() { echo finance; }
  _set_bot_command_menus() { return "$RK_MENUE"; }; install_kern() { : > "$W/rk.versucht"; return "$RK_DIENST"; }
  RK_DIENST="$1"; RK_MENUE="$2"; rm -f "$W/rk.versucht"
  if ( _oc_finalize ) >/dev/null 2>&1; then printf gekoppelt; else printf gescheitert; fi
  [ ! -e "$W/rk.versucht" ] || printf '+versucht'
)
eq RK.koppeln 'gekoppelt+versucht gekoppelt+versucht gescheitert' "$(rk_koppeln 0 0) $(rk_koppeln 1 0) $(rk_koppeln 0 1)"

# Der Wizard koppelt in einem Kind-Prozess: Ohne beide Ordner schriebe der Abgleich an den falschen Ort bzw. faende gateway.env nicht.
# hand-injected: beide Ordner setzt im Verbund compose.yml fuer den master
eq RK.wizard-reicht-ordner-durch '/x/kern|/x/gw' "$(LA_KERN_DIR=/x/kern LLM_GATEWAY_DIR=/x/gw node -e 'const e = require(process.argv[1]).childEnv(); console.log(`${e.LA_KERN_DIR}|${e.LLM_GATEWAY_DIR}`); process.exit(0)' "$ROOT/provisioning/wizard/server.js" 2>&1)"

# Neuer Pin: Ein laufender Dienst kommt mit, ein bewusst angehaltener bleibt aus.
rk_erneuern() ( export STUB_RUNNING="$1"; rt_container_id() { echo e1; }; _rt_compose() { echo "$*" > "$W/rk.up"; }; rt_stack_refresh >/dev/null 2>&1; cat "$W/rk.up" )
eq RK.erneuern-nur-wenn-er-laeuft 'up -d --no-deps edge gateway cards kern|up -d --no-deps edge gateway cards' "$(rk_erneuern lifeagents-kern)|$(rk_erneuern '')"

# Das Geheimnis entsteht einmal und bleibt dann stehen: Bis zum nächsten Abgleich kennt der laufende Dienst nur das alte.
rk_geheimnis() (
  # shellcheck source=/dev/null
  . "$ROOT/provisioning/lib/bootstrap_owner.sh"
  N8N_OWNER_ENV_FILE="$W/rk.env"; N8N_USER=root; rand_hex() { echo neu; }; ok() { :; }
  printf '%s' "$1" > "$N8N_OWNER_ENV_FILE"; _ensure_kern_secret >/dev/null 2>&1; read_env_value "$N8N_OWNER_ENV_FILE" KERN_SECRET
)
eq RK.geheimnis-einmal 'neu|alt' "$(rk_geheimnis '')|$(rk_geheimnis $'KERN_SECRET=alt\n')"

# Neu eingespielt wird ein Paket nur, wenn ein Ablauf den geaenderten Wert fest eingebacken traegt: core traegt das Fenster, seine Zeitplaene laufen im Dienst.
rk_wert() (
  # shellcheck source=/dev/null
  . "$ROOT/provisioning/lib/pkg_lifecycle.sh"; . "$ROOT/provisioning/lib/config_cli.sh"
  export LIFEAGENTS_LIB="$W/rk_baum"; mkdir -p "$LIFEAGENTS_LIB/packages/core/workflows" "$LIFEAGENTS_LIB/packages/finance"
  echo '{"runtime":"kern"}' | tee "$LIFEAGENTS_LIB/packages/core/manifest.json" > "$LIFEAGENTS_LIB/packages/finance/manifest.json"
  echo '{"q":"={{ $now.hour < __CFG_GENERAL_REMINDERS_FROM__ }}"}' > "$LIFEAGENTS_LIB/packages/core/workflows/a-core.x.json"
  _cfg_psql() { case "$*" in *'SELECT package FROM core.package_registry'*) printf 'core\nfinance\n' ;; *'SELECT package'*) echo core ;; *) echo active ;; esac; }
  _pkg_resolve_env() { :; }; deploy_workflows() { echo "eingespielt $1"; }
  _cfg_apply_schedule "$1" "$2" 2>&1 | grep -oE 'eingespielt [a-z]+|gilt sofort' | paste -sd,
)
eq RK.fenster-spielt-core-neu-ein 'eingespielt core,gilt sofort' "$(rk_wert general reminders_until)"
eq RK.neuer-zeitplan 'gilt sofort' "$(rk_wert schedule morning)"
# retire_workflows (deploy_workflows.sh) ruft _kern_drain: Wer in der CLI Ablaeufe einspielt, laedt auch install_kern.sh.
eq RK.cli-laedt-dienst-mit '' "$(grep -E 'for f in .*deploy_workflows\.sh.* pkg_lifecycle\.sh' "$ROOT/provisioning/templates/lifeagents.tpl" | grep -v install_kern.sh)"
