# rollback_abort_cases.sh — RA: `lifeagents rollback` ueberlebt einen Abbruch an jeder Stelle. Eingebunden von cases.sh nach
# rollback_retry_cases.sh (nutzt dessen Aufbau: echtes main, echter Rueckweg, echter Minuten-Lauf; Attrappen fuer docker, Postgres, gpg).
# Der Durchlauf stirbt der Reihe nach an jeder Aktion nach aussen (RW_ABBRUCH). Danach zaehlt nur: eine ganze App-Datenbank, keine gute Kopie
# weg, n8n laeuft nach dem naechsten Minuten-Lauf, und ein weiterer Rueckweg kommt an. RA_VOLL=1 faehrt jedes Paar aus Abbruch und Erholung.
# real-path-test: .github/workflows/genericity.yml (Schritt "Version jump, abort 3": echte Abbilder, Wechsel, Sicherung)
# shellcheck shell=bash disable=SC1111,SC2016,SC2034,SC2153,SC2154  # Texte der Kind-Skripte stehen in einfachen Quotes; R0-R3, RW, RWT setzt rollback_retry_cases.sh
RA_JOBS="${RA_JOBS:-$(nproc)}"
mkdir -p "$W/ra_erg"; export RW_WECHSEL=echt UPDATE_BOT_WAIT_TRIES=1   # nur ein Versuch: ob der Bot antwortet, legt der Fall fest

# ra_pfade <alt> <neu> <ordner …> — nur Dateien mit dem Pfad umschreiben: Der Rückweg nimmt die jüngste Sicherung, eine neu geschriebene sähe jünger aus.
ra_pfade() { local a="$1" b="$2"; shift 2; grep -rlZsF -- "$a" "$@" | xargs -0r sed -i "s|$a|$b|g"; }
ra_neu() {   # ra_neu <fall> [vorlage] — Kopie einer fertigen Ausgangslage; die Pfade in den Begleitdateien ziehen mit um
  local v="${2:-basis}"; RW="$W/ra_$1"; export RW; rm -rf "$RW"; cp -a "$W/ra_$v" "$RW"
  ra_pfade "/ra_$v/" "/ra_$1/" "$RW/bk" "$RW/state" "$RW/swap"
  rm -f "$RW/punkte" "$RW/log" "$RW/tg"; : > "$RW/tg"
}
ra_zurueck() { rw_bash "$(cat "$RW/VERSION")" "${1:--}" 'upgrade_rollback --yes'; }
ra_minute() {   # der echte Minuten-Lauf samt Fortsetzung eines master-Wechsels; ein liegen gebliebener Wechsel ist dann schon aelter
  [ ! -f "$RW/swap/state" ] || touch -d '-10 minutes' "$RW/swap/state"
  rw_bash "$(cat "$RW/VERSION")" "${1:--}" 'for f in fetch_release update_runner; do . "$LIB_DIR/$f.sh"; done; UPDATE_LOG_DIR="$RW/log.d"
    _ur_sql() { echo "{\"recovered\":[],\"claimed\":null}"; }; update_run_requested --no-idle'
}
ra_dbs() { local d; for d in "$RW"/dbs/*; do printf '%s ' "$(basename "$d" | sed -E 's/_[0-9]{8}T[0-9]{6}//')=$(cat "$d/inhalt")"; done; }
ra_vermerk() { if [ -f "$RW/state/rollback.pending" ]; then echo ja; else echo nein; fi; }
ra_lage() { printf '%s | %s| n8n %s | Vermerk %s' "$(rw_stand)" "$(ra_dbs)" "$(cat "$RW/n8n")" "$(ra_vermerk)"; }
RA_FERTIG="$R1|$R1|Daten $R1|1 | n8n=Daten $R1 | n8n an | Vermerk nein"

ra_heil() {   # ra_heil [erlaubter weiterer inhalt] -> leer = alles gut, sonst was fehlt
  local db p=''; db="$(cat "$RW/db" 2>/dev/null)"
  case "$db" in "Daten $R1"|"Daten $R2"|"${1:--}") ;; *) p="$p App-Datenbank='$db'" ;; esac
  case "$db" in "Daten $R2") [ "$(cat "$RW/VERSION")" = "$R2" ] ;; *) [ "$(cat "$RW/VERSION")" = "$R1" ] ;; esac || p="$p VERSION=$(cat "$RW/VERSION") zu '$db'"
  [ "$(ra_lage)" = "$RA_FERTIG" ] || grep -qs "^DONE=1" "$RW/state/rollback.pending" || grep -qxF "Daten $R2" "$RW"/dbs/*/inhalt || p="$p Daten-von-vor-dem-Rueckweg-weg"
  grep -qxF "Daten $R1" "$RW/bk/pre-upgrade-1.dump.gpg" || p="$p Sicherung-weg"
  [ "$(cat "$RW/n8n")" = an ] || p="$p n8n-aus"
  printf '%s' "$p"
}
ra_ankommen() {   # nach der Erholung noch einmal, ungestoert -> leer = am Ziel, nichts liegt herum
  if [ "$(ra_lage)" != "$RA_FERTIG" ]; then ra_zurueck; ra_minute; fi
  [ "$(ra_lage)" = "$RA_FERTIG" ] || printf ' Ziel-verfehlt: %s' "$(ra_lage)"
}
ra_punkte() { wc -l < "$RW/punkte" 2>/dev/null || echo 0; }   # Zahl der Aktionen des gezaehlten Laufs
ra_reihe() {   # ra_reihe <name> <zahl> <funktion> — fuehrt <funktion> <n> fuer 1..zahl aus (mehrere zugleich), ein Fall fuer alle
  local name="$1" z="$2" f="$3" n; rm -f "$W/ra_erg/$name".[0-9]*
  if [ "$z" -lt 1 ]; then fail "RA.$name" "kein Abbruchpunkt gezählt"; return; fi
  for n in $(seq 1 "$z"); do
    while [ "$(jobs -rp | wc -l)" -ge "$RA_JOBS" ]; do wait -n; done
    ( p="$("$f" "$n" 2>&1)"; [ -z "$p" ] || printf 'Punkt %s (%s):%s\n' "$n" "$(sed -n "${n}p" "$W/ra_erg/$name.punkte" 2>/dev/null)" "$p" > "$W/ra_erg/$name.$(printf %03d "$n")" ) &
  done; wait
  if compgen -G "$W/ra_erg/$name.[0-9]*" >/dev/null; then fail "RA.$name" "$(cat "$W/ra_erg/$name".[0-9]* | head -c 1500)"; else pass "RA.$name ($z Punkte)"; fi
}

rw_neu x; rw_update "$R2" r2; rm -rf "$W/ra_basis"; RW_ALT="$RW"; cp -a "$RW" "$W/ra_basis"
ra_pfade "$RW_ALT/" "$W/ra_basis/" "$W/ra_basis/bk"

# Der ungestoerte Weg, einmal gezaehlt: Diese Liste gibt die Abbruchpunkte vor.
ra_neu glatt; RW_ABBRUCH=0 ra_zurueck; cp "$RW/punkte" "$W/ra_erg/erster.punkte"; RA_N="$(ra_punkte)"
rm "$RW/punkte"; RW_ABBRUCH=0 ra_minute; cp "$RW/punkte" "$W/ra_erg/einspielen.punkte"; RA_M="$(ra_punkte)"
eq RA.glatt "$RA_FERTIG" "$(ra_lage)"
eq RA.glatt-eine-meldung 1 "$(wc -l < "$RW/tg" | tr -d ' ')"

ra_erster() { ra_neu "e$1"; RW_ABBRUCH="$1" ra_zurueck; ra_minute; ra_heil; ra_ankommen; }
ra_reihe erster "$RA_N" ra_erster
cp "$W/ra_erg/erster.punkte" "$W/ra_erg/strgc.punkte"
# Die aeussere Schale endet sofort, die Falle raeumt danach zu Ende; die Update-Sperre haelt den Minuten-Lauf so lange fern.
ra_strgc() { ra_neu "c$1"; RW_SIGNAL=TERM RW_ABBRUCH="$1" ra_zurueck; while kill -0 -- "-$(cat "$RW/pgid")" 2>/dev/null; do sleep 0.1; done; [ -f "$RW/swap/state" ] || ra_heil; ra_minute; ra_heil; ra_ankommen; }
ra_reihe strgc "$RA_N" ra_strgc
# Das alte Release stirbt beim Einspielen: seine Daten duerfen dann halb umgebaut sein, die von vor dem Rueckweg nicht weg.
ra_einspielen() { ra_neu "m$1"; ra_zurueck; RW_ABBRUCH="$1" ra_minute; ra_minute; ra_heil "halb $R1"; ra_ankommen; }
ra_reihe einspielen "$RA_M" ra_einspielen
# Bringt das alte Release ein anderes n8n mit, sichert es davor selbst: Sein Merkzettel nennt eine Sicherung, die es bei einem Abbruch noch nicht gibt.
ra_pin() { local RA_FERTIG="$R1|$R1|Daten $R1|2 | n8n=Daten $R1 | n8n an | Vermerk nein"; rw_n8n_pin "$@"; }
ra_doctor() ( PATH="$W/rwbin:$PATH"; . "$ROOT/provisioning/doctor.sh" >/dev/null 2>&1; UPDATE_TICK_STATE="$RW/state/tick"; UPGRADE_MARKER="$RW/state/upgrade.pending"; RB_NOTE="$RW/state/rollback.pending"; UPGRADE_BACKUP_DIR="$RW/bk"; _fail=0
  lifeagents_version_marker() { printf '%s' "$RW/VERSION"; }; if [ "$#" -gt 0 ]; then "$@"; else _doctor_open_update; fi )
ra_rat() { ra_doctor | grep -oE 'lifeagents (update|rollback)' | sort -u | tr '\n' ' '; }   # der Rat von doctor in dieser Lage
ra_neu nz; ra_zurueck; RW_ABBRUCH=0 ra_pin ra_minute; cp "$RW/punkte" "$W/ra_erg/einspielen-anderes-n8n.punkte"; RA_A="$(ra_punkte)"
eq RA.anderes-n8n-glatt "$R1|$R1|Daten $R1|2 | n8n=Daten $R1 | n8n an | Vermerk nein" "$(ra_lage)"
ra_pinlauf() { RW_ABBRUCH="$1" ra_minute; ra_minute; ra_heil "halb $R1"; ra_ankommen; }
ra_pinreihe() { ra_neu "n$1"; ra_zurueck; ra_pin ra_pinlauf "$1"; }
ra_reihe einspielen-anderes-n8n "$RA_A" ra_pinreihe
ra_neu nr; ra_zurueck; RW_ABBRUCH="$(grep -nm1 '^mv .*pre-upgrade-2.dump.gpg$' "$W/ra_erg/einspielen-anderes-n8n.punkte" | cut -d: -f1)" ra_pin ra_minute; ra_minute
eq RA.sicherung-fehlt-doctor-raet-rueckweg "ja lifeagents rollback " "$(rw_merkzettel) $(ra_rat)"
# Stirbt es erst nach dieser Sicherung, gilt dasselbe: `update` spielte die neueste Version ein. Chat, doctor und reconfigure nennen einen Weg.
ra_tg() { printf '%s %s' "$(wc -l < "$RW/tg" | tr -d ' ')" "$(grep -oE 'lifeagents (update|rollback|reconfigure core)' "$RW/tg" | sort -u | tr '\n' ' ')"; }
ra_wege() { printf '%s| %s| %s %s' "$(ra_tg)" "$(ra_rat)" "$(rw_reconf reconfigure)" "$(rw_reconf anwenden)"; }
RA_RUECK='1 lifeagents rollback | lifeagents rollback | lifeagents rollback“ lifeagents rollback“'
ra_neu ns; ra_zurueck; ra_pin ra_minute spaet; ra_minute
eq RA.eigene-sicherung-dann-tot-rat "ja 2 $RA_RUECK" "$(rw_merkzettel) $(find "$RW/bk" -name '*.dump.gpg' | wc -l | tr -d ' ') $(ra_wege)"
ra_pin ra_ankommen > "$W/ra_erg/ns"; eq RA.eigene-sicherung-dann-tot-ziel '' "$(cat "$W/ra_erg/ns")"
# Der Merkzettel des alten Release nennt kein Programm (zwei Abbilder mit seiner Nummer): Der Vermerk kennt es noch.
ra_doppelt() { printf '%s\n' "alias/master:x id-x $R1" >> "$RW/imgs"; echo alias/master:x > "$RW/state/core-foreign-images"; }
ra_neu nd; ra_zurueck; ra_doppelt; ra_pin ra_minute spaet
eq RA.merkzettel-ohne-programm-rat "ja  $RA_RUECK" "$(rw_merkzettel) $(read_env_value "$RW/state/upgrade.pending" FROM_MASTER_IMAGE) $(ra_wege)"
ra_pin ra_ankommen > "$W/ra_erg/nd"; eq RA.merkzettel-ohne-programm-ziel '' "$(cat "$W/ra_erg/nd")"

# Abbruch auch in der Erholung: je Lage, die ein Abbruch hinterlaesst, stirbt der Minuten-Lauf an jeder seiner Aktionen.
ra_erholung() {   # ra_erholung <n> — Abbruch des Rueckwegs an Punkt n, dann der Minuten-Lauf an jedem Punkt
  local m z; ra_neu "g$1"; RW_ABBRUCH="$1" ra_zurueck; ra_neu "h$1" "g$1"; RW_ABBRUCH=0 ra_minute; z="$(ra_punkte)"
  for m in $(seq 1 "$z"); do
    ra_neu "h$1" "g$1"; RW_ABBRUCH="$m" ra_minute; ra_minute; p="$(ra_heil "halb $R1"; ra_ankommen)"
    [ -z "$p" ] || printf ' [Erholung %s:%s]' "$m" "$p"
  done
}
cp "$W/ra_erg/erster.punkte" "$W/ra_erg/erholung.punkte"
ra_ausgewaehlt() { if [ "${RA_VOLL:-0}" = 1 ] || grep -qx "$1" <<<"$RA_WAHL"; then ra_erholung "$1"; fi; }
# Eine Lage je Stand des Vermerks: angelegt, eingespielt, getauscht, VERSION nachgezogen, Wechsel uebergeben.
# docker-lokal: hier nur ein Suchwort im Protokoll der Attrappen, kein Aufruf
RA_WAHL="$(for t in createdb 'herstellen-halb' umbenennen 'mv .*VERSION' 'rm .*upgrade.pending' 'docker run'; do grep -nm1 -- "^$t" "$W/ra_erg/erster.punkte" | cut -d: -f1 | awk '{print $1 + 1}'; done)"
ra_reihe erholung "$RA_N" ra_ausgewaehlt

# Zweiter Rueckweg, nachdem beim ersten nur die Daten zurueckkamen. Inzwischen lief das neue Programm auf ihnen: ein Abbruch darf den ersten
# Versuch nicht vergessen, sonst kaeme danach nur das alte Programm zurueck, auf fremd umgebaute Daten.
ra_neu halbweg; ra_zurueck wechsel
eq RA.wechsel-beginnt-nicht "$R2|$R1|Daten $R1|1 | n8n=Daten $R1 n8n_before_rollback=Daten $R2 | n8n an | Vermerk ja" "$(ra_lage)"
rw_sagt RA.wechsel-beginnt-nicht-satz "Noch einmal starten: „$RWC rollback“."
ra_minute; ra_minute; eq RA.am-terminal-gesagt-nicht-noch-einmal 0 "$(wc -l < "$RW/tg" | tr -d ' ')"
echo "benutzt $R2" > "$RW/db"
ra_neu wdh halbweg; RW_ABBRUCH=0 ra_zurueck; cp "$RW/punkte" "$W/ra_erg/wiederholung.punkte"; RA_W="$(ra_punkte)"; ra_minute; eq RA.wiederholung-glatt "$RA_FERTIG" "$(ra_lage)"
ra_wdh() { ra_neu "w$1" halbweg; RW_ABBRUCH="$1" ra_zurueck; ra_minute; ra_heil "benutzt $R2"; ra_ankommen; }
ra_reihe wiederholung "$RA_W" ra_wdh

# Volle Platte: ab dem n-ten Schreiben eines Vermerks geht keins mehr; danach ist wieder Platz.
ra_voll() { ra_neu "v$1"; RW_VOLL="$1" ra_zurueck; [ -f "$RW/swap/state" ] || [ "$(cat "$RW/n8n")" = an ] || printf ' n8n-aus-bei-voller-Platte'; ra_minute; ra_heil; ra_ankommen; }
ra_reihe platte-voll 8 ra_voll
ra_neu platz; RW_FREI=50 ra_zurueck; eq RA.zu-wenig-platz "$R2|$R2|Daten $R2|1 | n8n=Daten $R2 | n8n an | Vermerk nein" "$(ra_lage)"
for f in anlegen herstellen gpg tausch; do ra_neu "f_$f"; ra_zurueck $f; eq "RA.scheitert-$f" "$R2|$R2|Daten $R2|1 | n8n=Daten $R2 | n8n an | Vermerk nein" "$(ra_lage)"; done
rw_sagt RA.scheitert-satz "Es wurde nichts geändert, dein Assistent läuft weiter wie bisher. Noch einmal versuchen: „$RWC rollback“."

# Unterbrochen: eine Meldung mit dem naechsten Schritt, nicht jede Minute eine.
ra_neu meldung; RW_ABBRUCH="$(grep -nm1 '^herstellen-halb' "$W/ra_erg/erster.punkte" | cut -d: -f1)" ra_zurueck; ra_minute; ra_minute
eq RA.unterbrochen-eine-meldung 1 "$(grep -c "$RWC rollback" "$RW/tg")"
ra_neu meldung2; RW_ABBRUCH="$(($(grep -nm1 '^umbenennen' "$W/ra_erg/erster.punkte" | cut -d: -f1) + 1))" ra_zurueck; ra_minute; ra_minute
eq RA.halb-zurueck-eine-meldung 1 "$(grep -c "$RWC rollback" "$RW/tg")"
# Antwortet Postgres nicht, ist nichts bekannt: nichts anfassen, der Vermerk bleibt.
ra_neu blind meldung; cp -a "$W/ra_g$(tail -n1 <<<"$RA_WAHL")/." "$RW/" 2>/dev/null; ra_neu blind2; RW_ABBRUCH="$(grep -nm1 '^herstellen-halb' "$W/ra_erg/erster.punkte" | cut -d: -f1)" ra_zurueck
v="$(ra_dbs)"; RW_PG=fehler ra_minute; eq RA.abfrage-scheitert-nichts-tun "$v ja" "$(ra_dbs) $(ra_vermerk)"

# Das Abbild von davor laeuft schon (sein erstes Einspielen scheiterte): kein master-Wechsel, und mitten im guten Lauf keine Fehl-Meldung.
ra_neu direkt; ra_zurueck; ra_minute spaet; eq RA.einspielen-scheitert-daten-bleiben "Daten $R2" "$(cat "$RW/dbs/n8n_before_rollback/inhalt")"
: > "$RW/tg"; ra_zurueck; eq RA.direkt "$RA_FERTIG" "$(ra_lage)"; eq RA.direkt-nur-fertig-gemeldet 1 "$(wc -l < "$RW/tg" | tr -d ' ')"
# Das alte Release kennt den Vermerk nicht: dann raeumt der Minuten-Lauf, der es einspielt.
ra_neu altr1; ra_zurueck; RW_ALTES_R1=1 ra_minute; eq RA.altes-release-ohne-vermerk "$RA_FERTIG" "$(ra_lage)"
# Ein neueres Update, das wirklich laeuft, schliesst den offenen Rueckweg mit ab; eins, das scheitert, nicht.
ra_neu neuer halbweg; echo "Daten $R1" > "$RW/db"; rw_update "$R3" r3 spaet; eq RA.neueres-update-scheitert "ja Daten $R2" "$(ra_vermerk) $(cat "$RW/dbs/n8n_before_rollback/inhalt")"
eq RA.neueres-update-scheitert-rat 'lifeagents rollback lifeagents update | lifeagents update“' "$(ra_rat)| $(rw_reconf reconfigure)"
rw_lauf "$R3"; eq RA.neueres-update-raeumt "$R3|$R3|Daten $R3|2 | n8n=Daten $R3 | n8n an | Vermerk nein" "$(ra_lage)"
# Fehlt dem Merkzettel das Programm, nennt doctor nur das Update: `rollback` ginge auf die Sicherung davor, also weiter zurueck als gesagt.
ra_neu neuer_d halbweg; echo "Daten $R1" > "$RW/db"; ra_doppelt; rw_update "$R3" r3 spaet; eq RA.neueres-update-ohne-programm-rat 'lifeagents update | lifeagents update“' "$(ra_rat)| $(rw_reconf reconfigure)"
# Dabei faellt der Strom aus: Ist die neue Version fertig, raet nichts mehr zum Rueckweg (er kostete alles seither), und der Minuten-Lauf raeumt.
RA_NEU="$R3|$R3|Daten $R3|2 | n8n=Daten $R3 | n8n an | Vermerk nein"
ra_neu uz halbweg; echo "Daten $R1" > "$RW/db"; RW_ABBRUCH=0 rw_update "$R3" r3; cp "$RW/punkte" "$W/ra_erg/neueres-update-raeumt.punkte"; RA_U="$(ra_punkte)"
ra_neueres() {
  ra_neu "u$1" halbweg; echo "Daten $R1" > "$RW/db"; RW_ABBRUCH="$1" rw_update "$R3" r3; : > "$RW/tg"
  if [ "$(cat "$RW/VERSION") $(rw_merkzettel)" = "$R3 nein" ]; then
    [ -z "$(ra_rat)" ] || printf ' doctor-raet:%s' "$(ra_rat)"
    ra_minute; [ ! -s "$RW/tg" ] || printf ' Meldung:%s' "$(cat "$RW/tg")"
  else ra_minute; [ "$(cat "$RW/dbs/n8n_before_rollback/inhalt")" = "Daten $R2" ] || printf ' Daten-von-vor-dem-Rueckweg-weg'; rw_lauf "$R3"; fi
  [ "$(ra_lage)" = "$RA_NEU" ] || printf ' Ziel-verfehlt: %s' "$(ra_lage)"
}
ra_reihe neueres-update-raeumt "$RA_U" ra_neueres

# Das alte Release laeuft durch, aber ein Paket oder der Dienst kern fehlt: nicht fertig, die Daten von davor bleiben, eine Meldung nennt den Befehl.
RA_TEIL="$R1|$R1|Daten $R1|1 | n8n=Daten $R1 n8n_before_rollback=Daten $R2 | n8n an | Vermerk ja"
for f in paket dienst; do
  ra_neu "t_$f"; ra_zurueck; ra_minute $f; ra_minute; eq "RA.unvollstaendig-$f" "$RA_TEIL 1 lifeagents rollback " "$(ra_lage) $(ra_tg)"
  : > "$RW/tg"; ra_zurueck $f; eq "RA.unvollstaendig-$f-direkt" "$RA_TEIL 0 " "$(ra_lage) $(ra_tg)"
  ra_zurueck; eq "RA.unvollstaendig-$f-dann-fertig" "$RA_FERTIG" "$(ra_lage)"
done
ra_neu t_alt; ra_zurueck; RW_ALTES_R1=1 ra_minute paket; eq RA.unvollstaendig-altes-release "$RA_TEIL 1 lifeagents rollback " "$(ra_lage) $(ra_tg)"
: > "$RW/tg"; RW_ALTES_R1=1 ra_zurueck paket; eq RA.unvollstaendig-altes-release-direkt "$RA_TEIL 0 " "$(ra_lage) $(ra_tg)"
# Alles ist eingespielt, aber der Bot empfaengt nicht: Der Rueckweg ist trotzdem fertig, denn ein zweites `rollback` naehme alles mit, was seither
# gespeichert wurde. Um den Bot kuemmert sich der Minuten-Lauf.
ra_mit_bot() { printf '%s\n' DOMAIN=bot.example TELEGRAM_BOT_TOKEN=test-bot N8N_API_KEY=test-api > "$RW/etc/core.env"; }
ra_wartet() { read_env_value "$RW/state/tick" BOT_WAIT 2>/dev/null || true; }
RA_WARTET="↩️ Dein System läuft wieder auf $R1, nur empfängt der Bot noch keine Nachrichten. Du musst nichts tun: Ich prüfe das jede Minute und melde mich, sobald er wieder antwortet. Dauert es länger als zehn Minuten, zeigt dir dieser Befehl im Terminal (Mac, Linux) oder in der PowerShell (Windows), woran es liegt: docker exec -i lifeagents-master lifeagents doctor"
RA_WIEDER="✅ Der Bot empfängt wieder Nachrichten. Damit ist der Rückweg auf $R1 fertig."
ra_neu bot; ra_mit_bot; ra_zurueck; ra_minute; ra_minute; eq RA.bot-empfaengt "$RA_FERTIG  1 1" "$(ra_lage) $(ra_wartet) $(wc -l < "$RW/tg" | tr -d ' ') $(grep -c '^↩️ Der Rückweg ist fertig' "$RW/tg")"
ra_neu stumm; ra_mit_bot; echo fest > "$RW/stumm"; ra_zurueck; ra_minute; ra_minute; ra_minute
eq RA.bot-stumm-rueckweg-fertig "$RA_FERTIG $R1" "$(ra_lage) $(ra_wartet)"
eq RA.bot-stumm-eine-meldung "$RA_WARTET" "$(cat "$RW/tg")"
eq RA.bot-stumm-doctor "  [WARN] Seit dem Rückweg auf $R1 empfängt der Bot noch keine Nachrichten. Dein Assistent versucht es jede Minute selbst. Woran es liegt, zeigen die anderen Zeilen dieser Liste." "$(ra_doctor)"
# Der Bot-Schluessel oder die Adresse kann der Grund sein. Beides aendert nur dieser Befehl.
# Auch die anderen Zeilen raten dann nie zu `update`: Es braechte die Version zurueck, von der man gerade weg wollte.
RA_ROUTE="im Reverse Proxy ergänzen, dann 'lifeagents update'"
for f in _warn _red; do eq "RA.bot-stumm-doctor-raet-nicht-update ($f)" "im Reverse Proxy ergänzen, dann 'lifeagents reconfigure core' (dort „Unverändert neu anwenden“)" "$(ra_doctor $f "$RA_ROUTE" | sed 's/^  \[[A-Z]*\] //')"; done
eq RA.bot-stumm-reconfigure 'gefragt angewendet' "$(rw_reconf reconfigure) $(rw_reconf anwenden)"
ra_neu rat_offen t_alt; for f in _warn _red; do eq "RA.rueckweg-offen-doctor-raet-nicht-update ($f)" "im Reverse Proxy ergänzen, dann 'lifeagents rollback'" "$(ra_doctor $f "$RA_ROUTE" | sed 's/^  \[[A-Z]*\] //')"; done
ra_neu stumm_weg stumm; rm "$RW/stumm"; : > "$RW/tg"; RW_TG=000 ra_minute; eq RA.bot-wieder-da-senden-scheitert "$R1|" "$(ra_wartet)|$(cat "$RW/tg")"
: > "$RW/pause"; UPDATE_TICK_PAUSE_FILE="$RW/pause" ra_minute; eq RA.bot-wieder-da-pause "$R1|" "$(ra_wartet)|$(cat "$RW/tg")"
ra_minute; ra_minute; eq RA.bot-wieder-da-einmal-gemeldet "|$RA_WIEDER|" "$(ra_wartet)|$(cat "$RW/tg")|$(ra_doctor)"
# Telegram faellt erst beim Einspielen aus: Der Orchestrator bleibt aus, bis ihn jemand neu anmeldet; ein Neustart von n8n tut das nicht. Die erste
# Nachricht kam nicht durch, sie wird nachgeholt.
ra_neu tgkurz; ra_mit_bot; ra_zurueck; RW_TG=000 ra_minute; RW_TG=000 ra_minute; eq RA.telegram-weg "$RA_FERTIG $R1 1|" "$(ra_lage) $(ra_wartet) $(wc -l < "$RW/anmelden" | tr -d ' ')|$(cat "$RW/tg")"
# Haengt Telegram, haengt auch das Anmelden: Beides zusammen hielte die Sperre laenger, als ein Befehl im Terminal auf sie wartet.
RW_TG=haengt ra_minute; eq RA.telegram-haengt-nicht-auch-anmelden 1 "$(wc -l < "$RW/anmelden" | tr -d ' ')"
ra_minute; ra_minute; ra_minute; eq RA.telegram-wieder-da-meldet-neu-an "$RA_FERTIG |2|$RA_WARTET
$RA_WIEDER" "$(ra_lage) $(ra_wartet)|$(wc -l < "$RW/anmelden" | tr -d ' ')|$(cat "$RW/tg")"
# Ein abgelehnter Schluessel ist eine Antwort: Es geht zurueck, stumm bleibt der Bot, bis der richtige eingetragen ist.
ra_neu tg401; ra_mit_bot; RW_TG=401 ra_zurueck; RW_TG=401 ra_minute; RW_TG=401 ra_minute
eq RA.schluessel-abgelehnt "$RA_FERTIG $R1 gefragt angewendet" "$(ra_lage) $(ra_wartet) $(rw_reconf reconfigure) $(rw_reconf anwenden)"
rw_lauf "$R1"; ra_minute; ra_minute; eq RA.neuer-schluessel "$RA_FERTIG |$RA_WIEDER" "$(ra_lage) $(ra_wartet)|$(cat "$RW/tg")"
# Nach einem Update ebenso: Es endet unvollstaendig statt mit einem Merkzettel, der `reconfigure core` sperrte.
rw_neu vor401; ra_mit_bot; : > "$RW/eingang"; echo fest > "$RW/stumm"; RW_TG=401 rw_update "$R2" r2
eq RA.schluessel-abgelehnt-beim-update "$R2|$R2|Daten $R2|1 partial Merkzettel nein gefragt angewendet" "$(rw_stand) $(rw_erg status) Merkzettel $(rw_merkzettel) $(rw_reconf reconfigure) $(rw_reconf anwenden)"
# Ein neues Update danach: Bricht es ab, hilft nur `update`; `rollback` naehme die Sicherung von vor dem Rueckweg. Der Minuten-Lauf haelt still.
ra_abbruch() { ra_minute; printf '%s %s %s|%s' "$(ra_doctor | grep -oE 'lifeagents (update|rollback)' | head -n1)" "$(rw_reconf reconfigure)" "$(ra_wartet)" "$(cat "$RW/tg")"; }
RA_VOR="lifeagents update lifeagents update“ $R1|"
ra_neu stumm_z stumm; RW_ABBRUCH=0 rw_update "$R3" r3; n="$(grep -nm1 ' stop n8n' "$RW/punkte" | cut -d: -f1)"
ra_neu stumm_frueh stumm; rm "$RW/stumm"; : > "$RW/tg"; RW_ABBRUCH="$n" rw_update "$R3" r3
eq RA.neues-update-frueh-tot "ja  $RA_VOR" "$(rw_merkzettel) $(read_env_value "$RW/state/upgrade.pending" SWAPPING) $(ra_abbruch)"
ra_neu stumm_held stumm; rw_update "$R3" r3 held; eq RA.neues-update-wartet-auf-angabe "lifeagents update“   [WARN] $RA_ROUTE" "$(rw_reconf reconfigure) $(ra_doctor _warn "$RA_ROUTE")"
ra_neu stumm_spaet stumm; rm "$RW/stumm"; : > "$RW/tg"; rw_update "$R3" r3 spaet; eq RA.neues-update-spaet-tot "ja 1 $RA_VOR" "$(rw_merkzettel) $(read_env_value "$RW/state/upgrade.pending" SWAPPING) $(ra_abbruch)"
rw_lauf "$R3"; ra_minute; eq RA.neues-update-fertig-still "$R3|$R3|Daten $R3|2 |" "$(rw_stand) $(ra_wartet)|$(cat "$RW/tg")"
# Laeuft schon das vorige Programm, gilt am Terminal dasselbe, ebenso, wenn nur das Programm zurueckgeht.
ra_neu stumm_direkt; ra_mit_bot; ra_zurueck; ra_minute spaet; echo fest > "$RW/stumm"; : > "$RW/tg"; ra_zurueck
eq RA.bot-stumm-direkt "0 $RA_FERTIG $R1|$RA_WARTET" "$? $(ra_lage) $(ra_wartet)|$(cat "$RW/tg")"; rw_sagt RA.bot-stumm-direkt-terminal "Dein System läuft wieder auf $R1, nur empfängt der Bot noch keine Nachrichten."
rw_neu stumm_prog; ra_mit_bot; rw_update "$R2" r2 held; echo fest > "$RW/stumm"; : > "$RW/tg"; ra_zurueck; ra_minute
eq RA.bot-stumm-nur-programm "$R1|$R1|Daten $R1|0 $R1|$RA_WARTET" "$(rw_stand) $(ra_wartet)|$(cat "$RW/tg")"
# Strg-C oder ein Neustart, waehrend auf den Bot gewartet wird: Eingespielt ist schon alles. Nichts raet zu einem zweiten Rueckweg, und der
# Minuten-Lauf uebernimmt.
ra_neu wart_strgc; ra_mit_bot; ra_zurueck; ra_minute spaet; echo fest > "$RW/stumm"; : > "$RW/tg"; : > "$RW/log"; RW_WARTEN=TERM ra_zurueck
while kill -0 -- "-$(cat "$RW/pgid")" 2>/dev/null; do sleep 0.1; done
eq RA.strgc-beim-warten "$RA_FERTIG $R1 0" "$(ra_lage) $(ra_wartet) $(grep -cE 'nichts geändert|lifeagents rollback' "$RW/log")"
rw_sagt RA.strgc-beim-warten-vorher-gesagt "$R1 ist eingespielt. Gleich zeigt sich, ob der Bot wieder Nachrichten empfängt (höchstens ein paar Minuten)"
ra_minute; eq RA.strgc-beim-warten-meldung "$RA_WARTET" "$(cat "$RW/tg")"
ra_neu wart_tot; ra_mit_bot; ra_zurueck; echo fest > "$RW/stumm"; RW_WARTEN=KILL ra_minute; ra_minute
eq RA.neustart-beim-warten "$RA_FERTIG $R1|$RA_WARTET" "$(ra_lage) $(ra_wartet)|$(cat "$RW/tg")"
rm "$RW/stumm"; ra_minute; ra_minute; eq RA.neustart-beim-warten-dann-empfaengt "|$RA_WARTET
$RA_WIEDER" "$(ra_wartet)|$(cat "$RW/tg")"
# Kennt die eingespielte Version den wartenden Bot nicht, kuemmert sich danach niemand um ihn: Dann geht die Fertig-Nachricht hinaus.
ra_alter_baum() { mkdir -p "$RW/lib/packages/core"; cp -r "$ROOT/packages/core/locales" "$RW/lib/packages/core/"; echo fest > "$RW/stumm"; : > "$RW/tg"; LIFEAGENTS_LIB="$RW/lib" RW_ALTER_BAUM=1 "$@"; }
ra_neu alt_wechsel; ra_mit_bot; ra_zurueck; ra_alter_baum ra_minute; eq RA.alte-version-ohne-satz "$RA_FERTIG  1 1" "$(ra_lage) $(ra_wartet) $(wc -l < "$RW/tg" | tr -d ' ') $(grep -c '^↩️ Der Rückweg ist fertig' "$RW/tg")"
ra_neu alt_direkt; ra_mit_bot; ra_zurueck; ra_minute spaet; ra_alter_baum ra_zurueck; eq RA.alte-version-ohne-satz-direkt "$RA_FERTIG  1 1" "$(ra_lage) $(ra_wartet) $(wc -l < "$RW/tg" | tr -d ' ') $(grep -c '^↩️ Der Rückweg ist fertig' "$RW/tg")"
# Fehlt ein Paket, ist der Rueckweg nicht fertig, ob der Bot empfaengt oder nicht.
ra_neu stumm_paket; ra_mit_bot; ra_zurueck; echo fest > "$RW/stumm"; ra_minute paket; ra_minute
eq RA.bot-stumm-paket-fehlt "$RA_TEIL finance  1 lifeagents rollback | lifeagents rollback " "$(ra_lage) $(read_env_value "$RW/state/rollback.pending" MISSING) $(ra_wartet) $(ra_tg)| $(ra_rat)"
# Holt der Dienst kern die Nachrichten ab, startet ihn der Minuten-Lauf; n8n meldet dann niemand an.
ra_neu eing; ra_mit_bot; : > "$RW/eingang"; echo aus > "$RW/kern"; ra_zurueck; ra_minute; eq RA.dienst-steht "$RA_FERTIG $R1" "$(ra_lage) $(ra_wartet)"
mkdir "$RW/kdir"; echo x > "$RW/kdir/kern.env"; : > "$RW/tg"; for _ in 1 2 3; do LA_KERN_DIR="$RW/kdir" ra_minute; done
eq RA.dienst-steht-wird-gestartet "an |$RA_WIEDER|nein" "$(cat "$RW/kern") $(ra_wartet)|$(cat "$RW/tg")|$([ -e "$RW/anmelden" ] && echo ja || echo nein)"
# Zurueck auf eine Version, in der ebenfalls der Dienst abholt, und nur der Empfang fehlt: eingespielt, auch mit eigenem Merkzettel des alten Release.
for f in ra_minute 'ra_pin ra_minute'; do
  ra_neu eing_stumm; ra_mit_bot; : > "$RW/eingang"; echo fest > "$RW/stumm"; ra_zurueck; $f; ra_minute
  eq "RA.dienst-empfaengt-nicht-rueckweg-fertig ($f)" "$R1|$R1|Vermerk nein|Merkzettel nein|$R1|gefragt angewendet|" "$(cat "$RW/VERSION")|$(cut -d' ' -f2 "$RW/db")|Vermerk $(ra_vermerk)|Merkzettel $(rw_merkzettel)|$(ra_wartet)|$(rw_reconf reconfigure) $(rw_reconf anwenden)|$(ra_rat)"
  eq "RA.dienst-empfaengt-nicht-eine-meldung ($f)" "$RA_WARTET" "$(cat "$RW/tg")"
done
rw_neu eing_prog; ra_mit_bot; : > "$RW/eingang"; rw_update "$R2" r2 held; echo fest > "$RW/stumm"; : > "$RW/tg"; ra_zurueck; ra_minute
eq RA.dienst-empfaengt-nicht-nur-programm "$R1|$R1|Daten $R1|0 $R1|$RA_WARTET" "$(rw_stand) $(ra_wartet)|$(cat "$RW/tg")"
# Ohne eigene Adresse empfaengt n8n nie etwas, ohne n8n-Schluessel ist es nicht feststellbar: Darauf wartet niemand.
for f in DOMAIN N8N_API_KEY; do ra_neu "ohne_$f"; ra_mit_bot; sed -i "/^$f=/d" "$RW/etc/core.env"; echo fest > "$RW/stumm"; ra_zurueck; ra_minute; eq "RA.bot-nicht-pruefbar ($f)" "$RA_FERTIG  1" "$(ra_lage) $(ra_wartet) $(grep -c '^↩️ Der Rückweg ist fertig' "$RW/tg")"; done
# Antwortet Telegram nicht, liesse sich der Bot danach nicht anmelden: vor jeder Aenderung anhalten.
ra_neu tgweg; ra_mit_bot; RW_TG=000 ra_zurueck
eq RA.telegram-antwortet-nicht "telegram $R2|$R2|Daten $R2|1 | n8n=Daten $R2 | n8n an | Vermerk nein" "$(rw_erg reason_code) $(ra_lage)"
rw_sagt RA.telegram-antwortet-nicht-satz "Telegram antwortet nicht — Rückweg abgebrochen, es wurde nichts geändert. Internetverbindung prüfen; ist sie in Ordnung, hat vielleicht Telegram eine Störung. Später erneut starten: „$RWC rollback“."
if grep -q test-bot "$RW/log"; then fail RA.telegram-schluessel-nie-genannt "steht im Protokoll"; else pass RA.telegram-schluessel-nie-genannt; fi
rw_neu tgprog; ra_mit_bot; rw_update "$R2" r2 held; RW_TG=502 rw_zurueck; eq RA.telegram-antwortet-nicht-nur-programm "$R2|$R1|Daten $R1|0 an" "$(rw_stand) $(cat "$RW/n8n")"

# `package install` holt nach, was fehlte: Dann ist der Rueckweg fertig, und nichts raet mehr zu `rollback`. Echtes pkg_install_one, seine Stufen sind Attrappen.
ra_paket() {   # ra_paket <paket> — wie im Terminal
  rw_bash "$(cat "$RW/VERSION")" - ". \"\$LIB_DIR/pkg_lifecycle.sh\"; for f in _pkg_gate_install _pkg_resolve_env _pkg_psql_scalar _pkg_set_status register_package apply_schema _pkg_provision_roles lifeagents_env_file \\
      provision_role_password _pkg_secrets_wizard _pkg_settings_from_env inject_package_credentials _pkg_apply_settings; do eval \"\$f() { :; }\"; done; N8N_API_KEY=x; pkg_cmd_install $1"
}
ra_neu t_nach; ra_zurueck; ra_minute paket; ra_paket career; eq RA.anderes-paket-nachgeholt-bleibt-offen "$RA_TEIL lifeagents rollback " "$(ra_lage) $(ra_rat)"
echo aus > "$RW/n8n"; ra_paket finance; echo an > "$RW/n8n"; eq RA.paket-nachgeholt-n8n-aus-bleibt-offen "$RA_TEIL" "$(ra_lage)"
LIFEAGENTS_UPDATE_LOCK_HELD=1 ra_paket finance; eq RA.paket-im-laufenden-update-bleibt-offen "$RA_TEIL" "$(ra_lage)"
ra_paket finance; eq RA.paket-nachgeholt-fertig "$RA_FERTIG " "$(ra_lage) $(ra_rat)"
ra_neu t_nach2; ra_zurueck; ra_minute dienst; ra_paket finance; eq RA.dienst-fehlt-paket-hilft-nicht "$RA_TEIL" "$(ra_lage)"
# Der Helfer des Wechsels startet nicht: Die Daten sind schon getauscht, also darf nichts "nichts geaendert" sagen.
ra_neu t_helfer; RW_HELFER=tot ra_zurueck; eq RA.helfer-startet-nicht "$R2|$R1|Daten $R1|1 | n8n=Daten $R1 n8n_before_rollback=Daten $R2 | n8n an | Vermerk ja" "$(ra_lage)"
rw_sagt RA.helfer-startet-nicht-satz 'Der Helfer für den master-Wechsel ließ sich nicht starten'
eq RA.helfer-startet-nicht-kein-nichts-geaendert 0 "$(grep -c 'ichts geändert' "$RW/log")"

# Rest einer aelteren Fassung, die ohne Vermerk umbenannte und dann herstellte: die App-Datenbank fehlt oder ist halb.
ra_rest() {   # ra_rest <fall> <fehlt|halb|ganz>
  ra_neu "$1"; mv "$RW/dbs/n8n" "$RW/dbs/n8n_before_rollback"; echo aus > "$RW/n8n"
  case "$2" in halb) mkdir "$RW/dbs/n8n"; echo 90 > "$RW/dbs/n8n/oid"; echo "unvollstaendig Daten $R1" > "$RW/dbs/n8n/inhalt" ;; ganz) mkdir "$RW/dbs/n8n"; echo 90 > "$RW/dbs/n8n/oid"; echo "Daten $R1" > "$RW/dbs/n8n/inhalt" ;; esac
}
RA_HALB="n8n_incomplete=unvollstaendig Daten $R1 "
for f in fehlt halb; do
  h=''; [ "$f" = fehlt ] || h="$RA_HALB"
  ra_rest "r_$f" $f; ra_minute; eq "RA.rest-$f-minuten-lauf" "$R2|$R2|Daten $R2|1 | n8n=Daten $R2 $h| n8n an | Vermerk nein" "$(ra_lage)"
  eq "RA.rest-$f-meldung" 1 "$(wc -l < "$RW/tg" | tr -d ' ')"
  ra_rest "u_$f" "$f"; rw_update "$R3" r3; eq "RA.rest-$f-dann-update" "$R3|$R3|Daten $R3|2 | n8n=Daten $R3 $h| n8n an | Vermerk nein" "$(ra_lage)"
  ra_rest "z_$f" $f; ra_zurueck; ra_minute; eq "RA.rest-$f-dann-rueckweg" "$R1|$R1|Daten $R1|1 | n8n=Daten $R1 $h| n8n an | Vermerk nein" "$(ra_lage)"
  ra_rest "k_$f" $f; RW_ABBRUCH=0 ra_minute; cp "$RW/punkte" "$W/ra_erg/rest-$f.punkte"; RA_R="$(ra_punkte)"
  ra_restreihe() { ra_rest "k$f$1" "$f"; RW_ABBRUCH="$1" ra_minute; ra_minute; [ "$(cat "$RW/db") $(cat "$RW/n8n")" = "Daten $R2 an" ] || printf ' %s' "$(ra_lage)"; }
  ra_reihe "rest-$f" "$RA_R" ra_restreihe
done
ra_rest unklar halb; v="$(ra_dbs)"; export RW_PG=rechte; rw_update "$R3" r3; unset RW_PG
eq RA.rest-unklar-haelt-an "$v db false" "$(ra_dbs) $(rw_erg reason_code) $(rw_erg changed)"
ra_rest ganz ganz; ra_minute; eq RA.rest-ganz-bleibt "$R2|$R2|Daten $R1|1 | n8n=Daten $R1 n8n_before_rollback=Daten $R2 | n8n an | Vermerk nein" "$(ra_lage)"
ra_zurueck; ra_minute; eq RA.rest-ganz-dann-rueckweg "$R1|$R1|Daten $R1|1 | n8n=Daten $R1 n8n_before_rollback=Daten $R2 | n8n an | Vermerk nein" "$(ra_lage)"

# Nach dem Wechsel gescheitert, im Terminal gestartet: n8n laeuft wieder, und genau eine Nachricht nennt den Befehl, der weiterhilft.
ra_update() {   # ra_update <fehlerstelle> [auftrag] — der master ist schon R2, der Minuten-Lauf spielt das Update ein
  cp "$RW/compose.yml" "$RW/swap/compose.old.yml"
  printf 'PHASE=swapped\nMODE=update\nTAG=%s\nFROM=%s\nTO=%s\nREQUEST_ID=%s\nALLOW_DOWNGRADE=0\n' "$R2" "$(cat "$RW/master")" "$(rw_ref r2)" "${2:-}" > "$RW/swap/state"
  rw_ref r2 > "$RW/master"; echo 'services: {} # id-r2' > "$RW/compose.yml"; : > "$RW/tg"; ra_minute "$1"
}
rw_neu t_spaet; ra_update spaet; eq RA.terminal-update-scheitert 'an 1 lifeagents update ' "$(cat "$RW/n8n") $(ra_tg)"
rw_neu t_held; ra_update held; eq RA.terminal-update-wartet-sagt-es 'an 1' "$(cat "$RW/n8n") $(wc -l < "$RW/tg" | tr -d ' ')"
rw_neu c_held; ra_update held 7; eq RA.chat-update-wartet-eine-antwort 'an 0' "$(cat "$RW/n8n") $(wc -l < "$RW/tg" | tr -d ' ')"
rw_neu c_spaet; ra_update spaet 7; eq RA.chat-update-scheitert-eine-antwort 'an 0' "$(cat "$RW/n8n") $(wc -l < "$RW/tg" | tr -d ' ')"
rw_neu t_ok; ra_update -; eq RA.terminal-update-fertig-still "$R2 0" "$(cat "$RW/VERSION") $(wc -l < "$RW/tg" | tr -d ' ')"
ra_neu e_spaet; ra_zurueck; ra_minute spaet; ra_minute; eq RA.rueckweg-einspielen-scheitert 'an 1 lifeagents rollback ' "$(cat "$RW/n8n") $(ra_tg)"
ra_neu e_held; ra_zurueck; ra_minute held; eq RA.rueckweg-haelt-an-nicht-fertig 'an 1 lifeagents rollback  ja' "$(cat "$RW/n8n") $(ra_tg) $(ra_vermerk)"
ra_neu e_helfer; RW_HELFER=zurueck ra_zurueck; ra_minute; ra_minute; eq RA.rueckweg-master-startet-nicht 'an 1 lifeagents rollback ' "$(cat "$RW/n8n") $(ra_tg)"
# Nur das Programm geht zurueck: ueber den echten Wechsel, und auch er kann scheitern.
rw_neu p_held; rw_update "$R2" r2 held; : > "$RW/tg"; ra_zurueck; ra_minute
eq RA.nur-programm "$R1|$R1|Daten $R1|0 | n8n=Daten $R1 | n8n an | Vermerk nein" "$(ra_lage)"
eq RA.nur-programm-meldung '1 1' "$(wc -l < "$RW/tg" | tr -d ' ') $(grep -c 'Deine Daten sind geblieben, wie sie waren' "$RW/tg")"
rw_neu p_teil; rw_update "$R2" r2 held; : > "$RW/tg"; ra_zurueck; ra_minute paket; eq RA.nur-programm-unvollstaendig "$R1|$R1|Daten $R1|0 an 1 lifeagents reconfigure core " "$(rw_stand) $(cat "$RW/n8n") $(ra_tg)"
# Der Befehl laeuft hier wirklich und bringt es zu Ende: ohne ein neueres Release, mit den Daten, wie sie sind.
for f in paket spaet n8n held; do
  rw_neu "pr_$f"; rw_update "$R2" r2 held; : > "$RW/tg"; ra_zurueck; ra_minute $f; v="$(ra_tg)$(rw_reconf reconfigure) $(rw_reconf anwenden)"; rw_lauf "$(cat "$RW/VERSION")"
  eq "RA.nur-programm-$f-dann-reconfigure" "1 lifeagents reconfigure core gefragt angewendet $R1|$R1|Daten $R1|0 ok an nein" "$v $(rw_stand) $(rw_erg status) $(cat "$RW/n8n") $(rw_merkzettel)"
done
rw_neu p_helfer; rw_update "$R2" r2 held; : > "$RW/tg"; RW_HELFER=zurueck ra_zurueck; ra_minute; eq RA.nur-programm-startet-nicht "$R2|$R1|Daten $R1|0 an 1 lifeagents rollback  nein" "$(rw_stand) $(cat "$RW/n8n") $(ra_tg) $(ra_vermerk)"
rw_neu p_glatt; rw_update "$R2" r2 held; rm -rf "$W/ra_pbasis"; mv "$RW" "$W/ra_pbasis"; RW="$W/ra_pbasis"; find "$RW" -type f -exec sed -i "s|/rw_p_glatt/|/ra_pbasis/|g" {} +
ra_neu pz pbasis; RW_ABBRUCH=0 ra_zurueck; cp "$RW/punkte" "$W/ra_erg/nur-programm.punkte"; RA_P="$(ra_punkte)"
ra_prog() { ra_neu "p$1" pbasis; RW_ABBRUCH="$1" ra_zurueck; ra_minute; [ "$(cat "$RW/n8n") $(cat "$RW/db") $(cat "$RW/VERSION")" = "an Daten $R1 $R1" ] || printf ' %s' "$(ra_lage)"
  [ "$(rw_stand)" = "$R1|$R1|Daten $R1|0" ] || { ra_zurueck; ra_minute; }; [ "$(rw_stand)" = "$R1|$R1|Daten $R1|0" ] || printf ' Ziel-verfehlt %s' "$(rw_stand)"; }
ra_reihe nur-programm "$RA_P" ra_prog
unset RW_WECHSEL UPDATE_BOT_WAIT_TRIES
