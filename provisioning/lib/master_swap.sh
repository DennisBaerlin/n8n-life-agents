# master_swap.sh — Update im Docker-Verbund = Wechsel des master-Images ueber einen kurzlebigen Helfer.
# Gesourct (kein Shebang, kein set -e) von fetch_release.sh, provision.sh und compose/swap_helper.sh; update_runner.sh und
# upgrade_guard.sh rufen die Funktionen. Braucht common.sh (die_because, result_set, write_file, update_lock_acquire) und runtime.sh (rt_*).
#
# Warum: Im Verbund bringt ein Release ein neues master-Image (Werkzeuge + Installer-Baum + compose.yml mit den Pins von n8n,
# Postgres & Co.). Der master kann sich nicht selbst ersetzen: `compose up master` aus ihm heraus beendet genau den Prozess,
# der es ausfuehrt. Darum drei Rollen mit einer Zustandsdatei (Volume var_la, ueberlebt jeden Container):
#   1. alter master (`lifeagents update`): Release laden + Unterschrift pruefen (fetch_release.sh), aus der
#      geprueften compose.yml des Release das Ziel-Image lesen, Image bereitlegen, Zustand + beide compose-Dateien + Env-Datei
#      ablegen, Helfer starten. Bis hierher ist am laufenden System nichts geaendert (jeder Fehler = Abbruch davor).
#   2. Helfer (compose/swap_helper.sh, aus dem alten Image): neuen master anlegen, Selbsttest; scheitert er, den alten
#      wieder anlegen. Schreibt PHASE=swapped bzw. rolled_back.
#   3. neuer (bzw. alter) master, naechster Tick (`lifeagents update --tick`, update_runner.sh): setzt fort — provision.sh aus
#      dem Image-Baum (upgrade_guard sichert davor) bzw. meldet den Rueckweg — und schliesst den Chat-Auftrag ab.
# Stirbt der Helfer mittendrin, entscheidet das eigene Image des master: = Ziel -> weiter, = Ausgang -> zurueckgerollt.
# Nennt die compose.yml des Releases keinen Pin (neutrale Zeile `${LA_MASTER_IMAGE:?…}`) -> ein Update bricht vor jeder Aenderung ab.

SWAP_DIR="${SWAP_DIR:-/var/lib/lifeagents/master-swap}"
SWAP_STATE="${SWAP_DIR}/state"
MASTER_IMAGE_TREE="${MASTER_IMAGE_TREE:-/opt/lifeagents}"   # Installer-Baum im master-Image (master.Dockerfile)

_swap_get() { read_env_value "$SWAP_STATE" "$1" 2>/dev/null || true; }
_swap_set() { env_upsert "$SWAP_STATE" "$1" "$2"; }

# _swap_write_stack_env <ziel-datei> <master-image> — die Interpolations-Werte dieses master (Umgebung) fuer den Helfer,
#   LA_MASTER_IMAGE auf das Ziel. docker-Env-Datei = KEY=wert roh; ein Zeilenumbruch im Wert waere nicht darstellbar.
#   same = Zusatz der Meldung, vom Aufrufer (master_swap_begin).
_swap_write_stack_env() {
  local out="$1" img="$2" v val
  ( umask 077; : > "$out" )
  for v in $LA_STACK_VARS; do
    if [ "$v" = LA_MASTER_IMAGE ]; then val="$img"; else val="${!v:-}"; fi
    case "$val" in *$'\n'*|*$'\r'*) die "Wert von ${v} enthält einen Zeilenumbruch — master-Wechsel abgebrochen${same}." ;; esac
    [ -n "$val" ] && printf '%s=%s\n' "$v" "$val" >> "$out"
  done
  chmod 0600 "$out"
}

# telegram_reachable — 0 = Telegram antwortet diesem Bot; 1 = keine Antwort oder 5xx. Auch ein abgelehnter Schluessel ist eine Antwort: Der Bot
#   war dann schon vorher stumm. Ohne Schluessel gibt es nichts zu fragen: 0.
telegram_reachable() {
  [ -n "$(owner_tg_token)" ] || return 0
  case "$(_tg_me_code)" in [1-4][0-9][0-9]) return 0 ;; *) return 1 ;; esac
}
# telegram_rejects_key — 0 = Telegram antwortet und lehnt den Bot-Schluessel ab.
telegram_rejects_key() { case "$(_tg_me_code)" in 401|403|404) return 0 ;; *) return 1 ;; esac; }
_tg_me_code() { tg_api_curl "$(owner_tg_token)" getMe -sS --retry 2 --retry-connrefused --retry-max-time 30 --max-time 10 -o /dev/null -w '%{http_code}' 2>/dev/null || true; }

# master_swap_begin <tag> <compose-datei> <ziel-image> [update|rollback] — <compose-datei> = die (gepruefte) compose.yml des
#   Ziel-Stands (Update: aus dem Release; Rueckweg: die vorherige aus dem Merkzettel). Rolle 1 (siehe Kopf). Kehrt mit
#   rc 0 zurueck, sobald der Helfer laeuft; der Aufrufer endet dann (der master wird gleich ersetzt). Jeder Fehler davor = die, das
#   laufende System bleibt. "Nichts geaendert" sagt nur das Update: Beim Rueckweg sind die Daten schon getauscht, den Stand nennt _rb_trap.
master_swap_begin() {
  local tag="$1" cf="$2" target="$3" mode="${4:-update}" from="${LA_MASTER_IMAGE:-}" phase same=', nichts geändert' same_end=' — Update abgebrochen, es wurde nichts geändert' again=' Nichts geändert.'
  if [ "$mode" = rollback ]; then same=''; same_end=''; again=''; fi
  [ -n "$from" ] || die "LA_MASTER_IMAGE fehlt im master — Wechsel abgebrochen${same}."
  # Gegensperre zum Kern (lib/stack_core.sh sc_lock): legt er gerade den Verbund an oder entfernt ihn, wartet das Update.
  if rt_core_changing; then
    die_because locked "Gerade wird der Assistent eingerichtet oder entfernt — danach erneut versuchen.${again}"
  fi
  # Dieselbe Sperre wie jedes Update (der Chat-Runner haelt sie schon): kein Tick schaut dazwischen.
  update_lock_acquire 30 || die_because locked "Gerade läuft ein Update oder eine Einrichtung — danach erneut versuchen.${again}"
  if [ -f "$SWAP_STATE" ]; then
    phase="$(_swap_get PHASE)"
    die_because locked "Ein früherer master-Wechsel ist noch offen (Phase ${phase:-?}) — er wird beim nächsten Tick abgeschlossen; danach erneut versuchen."
  fi
  # Platz fuer die Sicherung vor dem Update schon hier: ein Release-Wechsel sichert immer (upgrade_guard.sh _upg_release_change),
  # preflight.sh prueft erst im neuen master, also nach dem Tausch. Ein Rueckweg sichert nicht.
  if [ "$mode" = update ]; then
    local need free; need="$(rt_app_db_mb)"; free="$(df -Pm "${UPGRADE_STATE_DIR:-/var/lib/lifeagents}" 2>/dev/null | awk 'NR==2 {print $4}')"
    if [ "$need" -gt 0 ] && [[ $free =~ ^[0-9]+$ ]] && [ "$free" -lt "$need" ]; then
      die_because disk "Zu wenig freier Speicher für die Sicherung vor dem Update (Volume var_la): ${free} MB frei, ${need} MB nötig — Update abgebrochen, es wurde nichts geändert."
    fi
  fi
  result_set stage download   # Schritt-Code wie das Laden des Release (core.fn_update_report kennt ihn)
  log "Neues Programm-Paket für ${tag} bereitlegen (${target}) ..."
  rt_image_ensure "$cf" "$target" \
    || die_because net "Das Programm-Paket ${target} ließ sich nicht laden${same_end}."
  if [ "$mode" = update ]; then rt_target_precheck "$cf" "$target"; fi   # Rueckweg: der vorherige Stand lief schon hier
  # Den Ausgang als eigenes Abbild merken: scheitert das Update frueh, findet eine Wiederholung das Programm der installierten
  # Version nur noch ueber diese Liste (rt_master_image_by_tag).
  local own="${UPGRADE_STATE_DIR:-/var/lib/lifeagents}/$LA_OWN_IMAGES_FILE"
  grep -qxF -- "$from" "$own" 2>/dev/null || printf '%s\n' "$from" >> "$own" || warn "Abbilder: eigene Merkliste nicht schreibbar (${own})."
  mkdir -p "$SWAP_DIR"; chmod 0700 "$SWAP_DIR"
  rm -f "$SWAP_DIR"/compose.new.yml "$SWAP_DIR"/stack.env
  # Teilschale mit EXIT-Trap: scheitert ein Schritt vor der Uebergabe, verschwinden stack.env (traegt das Superuser-
  # Passwort) und Zustandsdatei wieder. Ein globaler Trap kollidierte mit dem der Ausgabe (common.sh ui_log_begin); `set -e`
  # gilt in einer Teilschale vor `||` nicht -> jeder Schritt mit eigenem `|| exit 1`.
  local rc=0
  (
    trap '[ "$?" -eq 0 ] || rm -f "$SWAP_STATE" "$SWAP_DIR/stack.env"' EXIT
    install -m 0600 "$cf" "$SWAP_DIR/compose.new.yml" || exit 1
    install -m 0600 "$LA_COMPOSE_FILE" "$SWAP_DIR/compose.old.yml" || exit 1
    _swap_write_stack_env "$SWAP_DIR/stack.env" "$target" || exit 1
    # SWAP_DROP_DB_AFTER/SWAP_NOTIFY (nur der Rueckweg) stehen vor dem Helfer-Start in der Datei: danach schreibt der Helfer
    # sie, ein zweiter Schreiber koennte eine Zeile verlieren.
    printf 'PHASE=handoff\nMODE=%s\nTAG=%s\nFROM=%s\nTO=%s\nREQUEST_ID=%s\nALLOW_DOWNGRADE=%s\nDROP_DB_AFTER=%s\nNOTIFY=%s\nSTARTED=%s\n' \
      "$mode" "$tag" "$from" "$target" "${LIFEAGENTS_UPDATE_REQUEST_ID:-}" "${LIFEAGENTS_ALLOW_DOWNGRADE:-0}" \
      "${SWAP_DROP_DB_AFTER:-}" "${SWAP_NOTIFY:-}" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" | write_file "$SWAP_STATE" 0600 || exit 1
    # Zweite Pruefung nach dem Schreiben der Zustandsdatei: ein Kern, der erst waehrend des Ladens oben startete, ist jetzt
    # sichtbar. Der Kern laeuft als Container, bevor er seinerseits die Zustandsdatei prueft (sc_lock) -> einer von beiden
    # sieht immer den anderen.
    if rt_core_changing; then exit 3; fi
    rt_swap_helper_start "$from" "$SWAP_DIR" || exit 1
  ) || rc=$?
  case "$rc" in
    0) ;;
    3) die_because locked "Gerade wird der Assistent eingerichtet oder entfernt — danach erneut versuchen.${again}" ;;
    *) die "Der Helfer für den master-Wechsel ließ sich nicht starten${same_end}." ;;
  esac
  result_set status handoff
  ok "Übergabe an den Helfer: der master wird auf ${tag} gewechselt; das Update läuft danach im neuen master weiter (docker logs $(rt_master_container))."
}

# swap_helper_main <arbeitsordner> — Rolle 2 (im Helfer-Container, compose/swap_helper.sh). rc 0 = Zustand geschrieben.
swap_helper_main() {
  SWAP_DIR="$1"; SWAP_STATE="$1/state"
  local from to
  from="$(_swap_get FROM)"; to="$(_swap_get TO)"
  [ -n "$from" ] && [ -n "$to" ] || { warn "Zustandsdatei unvollständig — Helfer endet ohne Änderung."; return 1; }
  sleep "${SWAP_GRACE_SECS:-3}"   # der alte master beendet seinen Schritt (Ergebnis-Datei, Log)
  _swap_set PHASE swapping
  log "master wechseln: ${from} -> ${to}"
  if rt_master_recreate "$SWAP_DIR/compose.new.yml" "$to" && rt_master_selfcheck "${SWAP_CHECK_SECS:-120}"; then
    _swap_set PHASE swapped
    ok "master läuft mit ${to}."
  else
    warn "Neuer master besteht den Selbsttest nicht — zurück auf ${from}."
    rt_master_recreate "$SWAP_DIR/compose.old.yml" "$from" || true
    if rt_master_selfcheck "${SWAP_CHECK_SECS:-120}"; then _swap_set PHASE rolled_back
    else _swap_set PHASE rollback_failed; fi
  fi
  rm -f "$SWAP_DIR/stack.env"
  return 0
}

# master_swap_pending — 0, wenn ein Wechsel offen ist (Zustandsdatei vorhanden).
master_swap_pending() { [ -f "$SWAP_STATE" ]; }

# master_swap_resolve -> was der Tick tun soll: wait | apply | rolled_back | interrupted | none. Rolle 3, entscheidet
#   nach dem eigenen Image, wenn der Helfer nicht mehr laeuft (er kann mitten im Wechsel gestorben sein).
master_swap_resolve() {
  master_swap_pending || { printf 'none'; return 0; }
  local phase from to me
  phase="$(_swap_get PHASE)"; from="$(_swap_get FROM)"; to="$(_swap_get TO)"; me="${LA_MASTER_IMAGE:-}"
  # Haengender Helfer: laeuft, schrieb aber 30 Minuten lang keinen Schritt (Frist wie doctor; ein Wechsel braucht
  # Minuten) -> anhalten und wie bei einem gestorbenen Helfer nach dem eigenen Image entscheiden, sonst stuende jeder Tick
  # und jeder neue Auftrag dauerhaft auf "wait".
  if rt_swap_helper_running; then
    if [ -z "$(find "$SWAP_STATE" -mmin +30 2>/dev/null)" ]; then printf 'wait'; return 0; fi
    rt_swap_helper_stop || true
  fi
  case "$phase" in
    applying)   printf 'interrupted' ;;   # der neue master starb waehrend provision.sh -> nicht still wiederholen
    handoff)
      # Helfer noch nicht gestartet oder vor seinem ersten Schritt gestorben: kurz abwarten, danach nach eigenem Image.
      if [ -n "$(find "$SWAP_STATE" -mmin -5 2>/dev/null)" ]; then printf 'wait'
      elif [ "$me" = "$from" ]; then printf 'rolled_back'
      else printf 'interrupted'; fi ;;
    rolled_back|rollback_failed) printf 'rolled_back' ;;
    *)
      if [ -n "$to" ] && [ "$me" = "$to" ]; then printf 'apply'
      elif [ -n "$from" ] && [ "$me" = "$from" ]; then printf 'rolled_back'
      else printf 'interrupted'; fi ;;
  esac
}

# master_swap_close — Zustand abschliessen: Zustandsdatei weg, compose.old.yml bleibt als compose.prev.yml. Einziger Leser ist die
#   Behalten-Liste der Abbilder (images_cli.sh); der Rueckweg nimmt die Kopie neben der Sicherung (upgrade_guard.sh _upg_record_master_from).
master_swap_close() {
  [ -f "$SWAP_DIR/compose.old.yml" ] && mv -f "$SWAP_DIR/compose.old.yml" "$SWAP_DIR/compose.prev.yml"
  rm -f "$SWAP_STATE" "$SWAP_DIR/compose.new.yml" "$SWAP_DIR/stack.env"
}
