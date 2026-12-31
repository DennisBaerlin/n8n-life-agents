# kern_rollback_cases.sh — RK: der Dienst kern (provisioning/kern) bei Rueckweg, Update, Koppeln, Purge. Eingebunden von cases.sh nach
# rollback_abort_cases.sh (nutzt dessen Aufbau: ra_*, rw_*). Der laufende Dienst ist $RW/kern (an|aus), seine kern.env liegt in $RW/kdir; sie
# nennt das Release, zu dessen Daten sie gehoert.
# Zwei Zustaende sind verboten: Er laeuft mit alter kern.env auf zurueckgeholten Daten, oder er steht, obwohl seine kern.env noch gilt.
# real-path-test: .github/workflows/genericity.yml (Rueckweg mit laufendem Dienst kern, ab T10)
# shellcheck shell=bash disable=SC2016,SC2030,SC2031,SC2034,SC2153,SC2154,SC2329  # Kind-Skripte in einfachen Quotes; R1, R2, RW setzt der Aufbau, Attrappen ruft der Lib-Code
# hand-injected: wie in rollback_abort_cases.sh: echter master-Wechsel, nur ein Versuch, ob der Bot antwortet
export RW_WECHSEL=echt UPDATE_BOT_WAIT_TRIES=1

rk_env() { if [ -s "$LA_KERN_DIR/kern.env" ]; then echo da; else echo weg; fi; }
rk_lage() { printf 'Dienst %s, kern.env %s' "$(cat "$RW/kern")" "$(rk_env)"; }
rk_an() { echo an > "$RW/kern"; }
rk_verboten() { if [ "$(cat "$RW/kern") $(rk_env)" = 'an da' ] && [ "$(sed s/STAND=/Daten\ / "$LA_KERN_DIR/kern.env")" != "$(cat "$RW/db")" ]; then printf ' laeuft-auf-fremden-Daten'; fi; }
rk_passt() { rk_verboten; case "$(cat "$RW/kern") $(rk_env)" in 'an da'|'aus weg') ;; *) printf ' %s auf %s' "$(rk_lage)" "$(cat "$RW/db")" ;; esac; }
ra_neu ks; RW_ABBRUCH=0 ra_zurueck; cp "$RW/punkte" "$W/ra_erg/dienst.punkte"; RK_N="$(ra_punkte)"
eq RK.steht-vor-dem-tausch 'kern umbenennen kern.env ' "$(sed -nE 's/.* stop (kern)$/\1/p; s/^(umbenennen)$/\1/p; s/^rm .*(kern\.env)$/\1/p' "$RW/punkte" | tr '\n' ' ')"
ra_minute; eq RK.nach-dem-rueckweg-neu-eingerichtet "$RA_FERTIG | Dienst an, kern.env da" "$(ra_lage) | $(rk_lage)"
RK_NICHTS="$R2|$R2|Daten $R2|1 | Dienst an, kern.env da"
ra_neu kf; RW_KERN_FEST=1 ra_zurueck; eq RK.laesst-sich-nicht-anhalten "$RK_NICHTS" "$(rw_stand) | $(rk_lage)"
rw_sagt RK.laesst-sich-nicht-anhalten-satz 'Der Dienst kern ließ sich nicht anhalten.'
ra_neu kt; ra_zurueck tausch; eq RK.tausch-scheitert-wieder-an "$RK_NICHTS" "$(rw_stand) | $(rk_lage)"
rk_abbruch() { ra_neu "k$1"; RW_ABBRUCH="$1" ra_zurueck; rk_verboten; ra_minute; rk_passt; ra_heil; }
ra_reihe dienst "$RK_N" rk_abbruch
# Strom weg gleich nach dem Tausch, dann startet der Verbund alles, was da ist (sc_start in stack_core.sh).
ra_neu kw; RW_ABBRUCH="$(($(grep -nm1 '^umbenennen' "$W/ra_erg/dienst.punkte" | cut -d: -f1) + 1))" ra_zurueck
eq RK.tot-nach-dem-tausch "Daten $R1 | Dienst aus, kern.env da" "$(cat "$RW/db") | $(rk_lage)"
echo an > "$RW/kern"; cp -a "$RW" "$RW.stopp"
RW_KERN_FEST=1 ra_minute; eq RK.verbund-start-dienst-haengt 'Dienst an, kern.env weg' "$(rk_lage)"
ra_minute; eq RK.verbund-start-naechste-minute 'Dienst aus, kern.env weg' "$(rk_lage)"
rm -rf "$RW"; mv "$RW.stopp" "$RW"
RW_KERN_FEST=stopp ra_minute; eq RK.verbund-start-nach-dem-tausch 'Dienst aus, kern.env weg' "$(rk_lage)"
# Das dritte Schreiben des Vermerks ist das erste nach dem Tausch.
ra_neu kv; RW_VOLL=3 ra_zurueck; eq RK.platte-voll-nach-dem-tausch "$R2|$R2|Daten $R1|1 | Dienst aus, kern.env weg" "$(rw_stand) | $(rk_lage)"

# Update: Alles ist schon getauscht, nur der Abschluss fehlt. Der Dienst haelt an, sonst liefe er mit altem Code weiter.
rw_neu k_fort; rk_an; RW_ABBRUCH=0 rw_update "$R2" r2 spaet; eq RK.update-haelt-an 'aus da' "$(cat "$RW/kern") $(rk_env)"
echo "$R2" > "$RW/VERSION"; rk_an; rm "$RW/punkte"; RW_ABBRUCH=0 rw_lauf "$R2"
eq RK.fortgesetztes-update-haelt-an 'ok kern schema | Dienst an, kern.env da' "$(rw_erg status) $(sed -nE 's/.* stop (kern)$/\1/p; s/^(schema)$/\1/p' "$RW/punkte" | head -n2 | tr '\n' ' ')| $(rk_lage)"
# Womit er wieder anläuft: `start` weckt den alten Container mit seiner alten Umgebung, `up` nimmt die compose.yml des laufenden master. Ist noch
# nichts umgebaut, liefe er mit deren Schaltern auf dem alten Stand; ist umgebaut, kämen sie mit `start` nie an.
rk_start() { sort -u "$RW/kern.start" 2>/dev/null | paste -sd,; }
RK_ALT='start kern' RK_NEU='up -d --no-deps kern'
rw_neu k_sich; rk_an; ra_update sicherung; eq RK.sicherung-scheitert-wieder-an 'Dienst an, kern.env da' "$(rk_lage)"
eq RK.sicherung-scheitert-alter-container "$RK_ALT" "$(rk_start)"
rw_neu k_spaet; rk_an; ra_update spaet; eq RK.update-scheitert-wieder-an 'Dienst an, kern.env da' "$(rk_lage)"
eq RK.update-scheitert-neue-compose "$RK_NEU" "$(rk_start)"
ra_neu k_teil; ra_zurueck; rk_an; ra_minute paket; eq RK.rueckweg-unvollstaendig-neue-compose "ja $RK_NEU" "$(ra_vermerk) $(rk_start)"
# Der Vermerk jenes Rückwegs liegt noch, wenn das nächste Update vor jedem Umbau scheitert.
rm "$RW/kern.start"; ra_update sicherung; eq RK.vermerk-von-frueher-alter-container "ja $RK_ALT" "$(ra_vermerk) $(rk_start)"
# Der Lauf starb, waehrend er stand: ein zurueckgerollter master-Wechsel bzw. ein liegen gebliebener Merkzettel.
for f in zurueckgerollt vor-dem-umbau unterbrochen; do
  rw_neu "k_$f"; rk_an; echo aus > "$RW/kern"
  if [ "$f" = zurueckgerollt ]; then printf 'PHASE=rolled_back\nMODE=update\nTAG=%s\n' "$R2" > "$RW/swap/state"; ra_minute
  else echo "SWAPPING=$([ "$f" = vor-dem-umbau ] || echo 1)" > "$RW/state/upgrade.pending"; rw_bash "$R1" - 'for f in fetch_release update_runner; do . "$LIB_DIR/$f.sh"; done
    _ur_sql() { echo "{\"recovered\":[],\"claimed\":null}"; }; update_run_requested --no-idle'; fi
  eq "RK.$f-wieder-an" 'Dienst an, kern.env da' "$(rk_lage)"
  eq "RK.wiederanlauf ($f)" "$([ "$f" = unterbrochen ] && echo "$RK_NEU" || echo "$RK_ALT")" "$(rk_start)"
done

# Die Sicherung entstand mitten im Auftrag aus dem Chat. Offen zurueckgeholt, meldete ihn der naechste Minuten-Lauf als unterbrochen: Er ist zu,
# bevor die Daten getauscht sind, also auch nach einem Abbruch direkt danach.
# real-path-test: tests/db/core/test_fn_update_requests.sql (Abschnitt 20: dieselbe Anweisung gegen die echte Tabelle)
ra_neu auftrag; : > "$RW/auftrag"; RW_ABBRUCH=0 ra_zurueck
eq RU.auftrag-zu-vor-dem-tausch 'auftrag umbenennen zu' "$(sed -nE 's/^(auftrag|umbenennen).*/\1/p' "$RW/punkte" | tr '\n' ' ')$(cat "$RW/dbs/n8n/auftrag")"
# Zeit der Sicherung in der Zeitzone des Haushalts, im Terminal und im Chat; ohne Angabe gilt die Vorgabe des Installers.
for f in 'Asia/Tokyo 02.07.2026 07:30' ' 02.07.2026 00:30'; do
  ra_neu zeit; [ -z "${f%% *}" ] || echo "HOUSEHOLD_TIMEZONE=${f%% *}" > "$RW/etc/core.env"
  touch -d 2026-07-01T22:30:00Z "$RW/bk/pre-upgrade-1.dump.gpg"; ra_zurueck; ra_minute
  eq "RU.zeit-der-sicherung (${f%% *})" "${f#* } ${f#* }" "$(grep -oP 'Stand der Sicherung vom \K[0-9.]+ [0-9:]+' "$RW/log") $(grep -oP 'mit deinen Daten vom \K[0-9.]+ [0-9:]+' "$RW/tg")"
done
# Im Terminal gestartet und angehalten, bevor etwas geaendert war: Die eine Nachricht sagt das und nennt den Befehl, der weiterhilft. Der Runner ist
# dabei noch der der alten Version und meldet jeden Exit ungleich 0 als halb fertig, darum endet der Lauf mit 0.
RU_KOPF="❌ Das Update auf $R2 hat nicht geklappt:" RU_HILFE="Anleitung zum Update: $(lifeagents_help_url)#unchanged"
# Der Zwischenschritt geht von selbst, wenn das Ziel stabil ist (Faelle US.*): eine Ankuendigung ohne Befehl, und der alte Runner meldet nichts dazu.
# hand-injected: die Sperre erbt sonst jeder Lauf aus `lifeagents update`; hier ist update_lock_acquire ersetzt
rw_neu u_schritt; rk_an; echo v0.65.0 > "$RW/VERSION"; LIFEAGENTS_UPDATE_LOCK_HELD=1 ra_update schritt; ra_minute
eq RU.sperre-geht-den-zwischenschritt "1 1 0 v0.65.0 v0.66.1 $R2 waiting" "$(wc -l < "$RW/tg" | tr -d ' ') $(grep -c "$R2.*erst v0\.66\.1 und danach von selbst $R2" "$RW/tg") $(grep -cE 'update --version|\{' "$RW/tg") $(for f in FROM STEP TARGET STATE; do read_env_value "$RW/state/update-step.state" "$f"; echo; done 2>/dev/null | paste -sd' ')"
eq RU.sperre-geparkt-laesst-alles-laufen 'Dienst an, kern.env da 0' "$(rk_lage) $(grep -c "Update auf $R2 gescheitert" "$RW/log")"
rw_neu u_vorab; rk_an; echo v0.65.0 > "$RW/VERSION"; R2=$R2-rc.1 LIFEAGENTS_UPDATE_LOCK_HELD=1 ra_update schritt; ra_minute
eq RU.sperre-sagt-zwischenschritt "⏸️ Das Update auf $R2-rc.1 geht nicht direkt von deiner Version v0.65.0 aus. Dieser Versuch hat an deinen Daten nichts geändert, dein Assistent läuft weiter wie bisher.  Installiere erst v0.66.1. Gib dazu auf dem Rechner, auf dem dein Assistent läuft, im Terminal (Mac, Linux) oder in der PowerShell (Windows) ein: $RWC update --version v0.66.1  Ist das fertig, starte das Update auf $R2-rc.1 so wie eben noch einmal. So geht es Schritt für Schritt: $(lifeagents_help_url)#zwischenschritt" "$(cat "$RW/tg")"
eq RU.sperre-laesst-alles-laufen 'Dienst an, kern.env da' "$(rk_lage)"
rw_sagt RU.sperre-im-protokoll-gescheitert "Update auf $R2-rc.1 gescheitert"
rw_neu u_sich; rk_an; ra_update sicherung; ra_minute
eq RU.sicherung-sagt-nichts-geaendert "$RU_KOPF Die Sicherung vor dem Update ist fehlgeschlagen. An deinen Daten wurde nichts verändert, dein Assistent läuft weiter wie bisher (Version $R1).  Versuche es später noch einmal. Das geht auch ohne mich, gib dazu im Terminal (Mac, Linux) oder in der PowerShell (Windows) ein: ${RWC/-it/-i} update  Technische Details: Sicherung fehlgeschlagen — Update abgebrochen, es wurde nichts getauscht, dein Assistent läuft weiter wie bisher. Platz prüfen: df -h $RW/bk $RU_HILFE" "$(cat "$RW/tg")"
eq RU.sicherung-laesst-alles-laufen 'Dienst an, kern.env da' "$(rk_lage)"
# Aus dem Chat gestartet antwortet nur der Runner; mit offenem frueheren Update oder mitten im Umbau waere "wie bisher" falsch.
for f in 'schritt 7' 'sicherung 7'; do rw_neu u_chat; rk_an; echo v0.65.0 > "$RW/VERSION"; ra_update "${f% *}" "${f#* }"; eq "RU.chat-eine-antwort (${f% *})" '' "$(cat "$RW/tg")"; done
rw_neu u_offen; rk_an; echo v0.65.0 > "$RW/VERSION"; printf 'SWAPPING=1\n' > "$RW/state/upgrade.pending"; ra_update schritt
eq RU.sperre-bei-offenem-update "1 1" "$(grep -c 'nicht fertig geworden' "$RW/tg") $(wc -l < "$RW/tg" | tr -d ' ')"
# Halber Rückweg: Der Bot ist noch stumm, und zu Ende bringt es nur `rollback`. Steht nur der Dienst, geht er wieder an, dann stimmt "läuft weiter".
rw_neu u_halb; rk_an; echo v0.65.0 > "$RW/VERSION"; rm "$LA_KERN_DIR/kern.env"; printf 'KEEP_DB=x\nFROM_RELEASE=v0.65.0\n' > "$RW/state/rollback.pending"; ra_update schritt
eq RU.sperre-bei-halbem-rueckweg "⚠️ Der Rückweg auf v0.65.0 ist noch nicht fertig: Deine Daten sind in Ordnung, nur das Programm ist noch nicht vollständig auf v0.65.0. Bis dahin antwortet dir der Bot vielleicht nicht, und was du jetzt noch speicherst, geht verloren. Gib im Terminal (Mac, Linux) oder in der PowerShell (Windows) ein: $RWC rollback" "$(cat "$RW/tg")"
rw_neu u_aus; rk_an; echo v0.65.0 > "$RW/VERSION"; echo aus > "$RW/kern"; ra_update schritt; eq RU.sperre-bei-stehendem-dienst 'Dienst an, kern.env da 1 1' "$(rk_lage) $(grep -c 'geht nicht direkt' "$RW/tg") $(wc -l < "$RW/tg" | tr -d ' ')"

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
  rw_bash "$R1" - '. "$LIB_DIR/pkg_lifecycle.sh"; _pkg_psql_scalar() { echo "{\"ok\":true,\"dependents\":[]}"; }; _pkg_refresh_surfaces() { :; }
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
  _owner_chat_id_db() { echo 4711; }; _owner_psql() { echo finance; }
  _set_bot_command_menus() { return "$RK_MENUE"; }; install_kern() { : > "$W/rk.versucht"; return "$RK_DIENST"; }
  RK_DIENST="$1"; RK_MENUE="$2"; rm -f "$W/rk.versucht"
  if ( _oc_finalize ) >/dev/null 2>&1; then printf gekoppelt; else printf gescheitert; fi
  [ ! -e "$W/rk.versucht" ] || printf '+versucht'
)
eq RK.koppeln 'gekoppelt+versucht gekoppelt+versucht gescheitert' "$(rk_koppeln 0 0) $(rk_koppeln 1 0) $(rk_koppeln 0 1)"

# Der Wizard koppelt in einem Kind-Prozess: Ohne den Ordner schriebe der Abgleich an den falschen Ort.
# hand-injected: den Ordner setzt im Verbund compose.yml fuer den master
eq RK.wizard-reicht-ordner-durch /x/kern "$(LA_KERN_DIR=/x/kern node -e 'console.log(require(process.argv[1]).childEnv().LA_KERN_DIR); process.exit(0)' "$ROOT/provisioning/wizard/server.js" 2>&1)"

# Neuer Pin: Ein laufender Dienst kommt mit, ein bewusst angehaltener bleibt aus.
rk_erneuern() ( export STUB_RUNNING="$1"; rt_container_id() { echo e1; }; _rt_compose() { echo "$*" > "$W/rk.up"; }; rt_stack_refresh >/dev/null 2>&1; cat "$W/rk.up" )
eq RK.erneuern-nur-wenn-er-laeuft 'up -d --no-deps edge cards kern|up -d --no-deps edge cards' "$(rk_erneuern lifeagents-kern)|$(rk_erneuern '')"

# Das Geheimnis entsteht einmal und bleibt dann stehen: Bis zum nächsten Abgleich kennt der laufende Dienst nur das alte.
rk_geheimnis() (
  # shellcheck source=/dev/null
  . "$ROOT/provisioning/lib/bootstrap_owner.sh"
  N8N_OWNER_ENV_FILE="$W/rk.env"; N8N_USER=root; rand_hex() { echo neu; }; ok() { :; }
  printf '%s' "$1" > "$N8N_OWNER_ENV_FILE"; _ensure_kern_secret >/dev/null 2>&1; read_env_value "$N8N_OWNER_ENV_FILE" KERN_SECRET
)
eq RK.geheimnis-einmal 'neu|alt' "$(rk_geheimnis '')|$(rk_geheimnis $'KERN_SECRET=alt\n')"

# Einrichten, Entfernen und Koppeln bauen kern.env neu: Jeder Befehl der CLI mit pkg_lifecycle.sh laedt auch install_kern.sh.
rk_listen="$(grep -E 'for f in .* telegram_cli\.sh pkg_lifecycle\.sh' "$ROOT/provisioning/templates/lifeagents.tpl")"
eq RK.cli-laedt-dienst-mit '' "$(grep -v ' install_kern\.sh' <<<"${rk_listen:-keine Ladeliste gefunden}")"
