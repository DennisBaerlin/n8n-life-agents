#!/usr/bin/env bash
# update_cases.sh — Fall-Runner von scripts/dev/update_chat_test.ps1 (Update im Chat), laeuft IM master des Verbunds (root).
#
# Faehrt den INSTALLIERTEN Runtime-Stand (/usr/local/lib/lifeagents + /usr/local/bin/lifeagents; der Treiber bringt ihn
# vorher auf den Stand des Worktrees) gegen den GitHub-Mock (tests/mock_github/server.js) und den Telegram-Mock
# (n8ntest-mock-telegram, enable_mock_telegram.ps1). Die Fake-Releases tragen einen Stub-provision.sh, der je Szenario
# (/tmp/upd_test/scenario) genau das in die Ergebnis-Datei schreibt, was provision.sh schreiben wuerde — so laesst sich
# jede Fehlerklasse der Fehler-Hilfe gezielt ausloesen, ohne echtes Update.
#   Karte: faellig/einmal/erst nach erfolgreichem Senden gemerkt, Prerelease ausgefiltert, Signatur-Pflicht.
#   Runner: succeeded, already_current, superseded, partial, held, failed (mittendrin), Sperre belegt, interrupted.
#   Signatur (Phase 2): gueltig / fremder Schluessel / fehlend — lifeagents update; Downgrade-Sperre.
#
# real-path-test: tests/install/debian_vm.sh
# Usage: bash update_cases.sh <root> <gh-port> <tg-port>    Ausgabe je Fall "PASS <fall>" / "FAIL <fall>: <grund>".
set -uo pipefail
ROOT="$1"; PORT="$2"; TGPORT="$3"
LIB=/usr/local/lib/lifeagents; VER="$LIB/VERSION"
API="http://127.0.0.1:${PORT}"; SLUG="owner/repo"
W=/tmp/upd_test; REL="$W/releases"; BODIES="$W/bodies"; TGLOG=/tmp/mock_telegram.jsonl; GNUPGHOME="$W/gnupg"
export LANG=C.UTF-8 LC_ALL=C.UTF-8 GUM_DISABLE=1 GNUPGHOME
fails=0
pass() { printf 'PASS %s\n' "$1"; }
fail() { printf 'FAIL %s: %s\n' "$1" "$2"; fails=$((fails + 1)); }

# In einer Unterschale: common.sh ueberschriebe sonst Namen dieses Skripts.
# shellcheck source=/dev/null
DB="$(. "$LIB/provisioning/lib/common.sh"; lifeagents_db_name)"
# Datenbank ueber lib/runtime.sh (docker exec auf den Postgres-Container). Der Treiber pausiert die Tick-Schleife des master (Pause-Merker,
# update_runner.sh): der Minuten-Runner uebernaehme sonst einen Test-Auftrag gegen den echten GitHub ("superseded")
# oder hielte die Update-Sperre und kippte Folgefaelle.
# shellcheck source=/dev/null
. "$LIB/provisioning/lib/runtime.sh"
sql() { pg_su_psql -X -tA -q -v ON_ERROR_STOP=1 -d "$DB" -c "$1"; }

ORIG_VER="$(cat "$VER" 2>/dev/null || printf dev)"
MOCK_PID=''; TGMOCK_PID=''
# shellcheck disable=SC2329  # aufgerufen ueber trap EXIT
cleanup() {
  [ -n "$MOCK_PID" ] && kill "$MOCK_PID" 2>/dev/null
  [ -n "$TGMOCK_PID" ] && kill "$TGMOCK_PID" 2>/dev/null
  printf '%s\n' "$ORIG_VER" > "$VER"
  sql "DELETE FROM core.update_requests; DELETE FROM core.notification_state WHERE source = 'release_update';" >/dev/null 2>&1
}
trap cleanup EXIT

# --- Fake-Releases ---------------------------------------------------------------------------------------------
rm -rf "$W"; mkdir -p "$REL" "$BODIES" "$GNUPGHOME"; chmod 700 "$GNUPGHOME"
mk_release() {   # mk_release <tag> <body> [flags]
  local tag="$1" src="$W/src/$1/n8n-life-agents-$1/provisioning"
  mkdir -p "$src" "$REL/$tag"
  cat > "$src/provision.sh" <<'STUB'
# Stub-Applier (update_cases.sh): Ergebnis je Szenario, genau wie provision.sh es in die Ergebnis-Datei schreibt.
. /usr/local/lib/lifeagents/provisioning/lib/common.sh
sc="$(cat /tmp/upd_test/scenario 2>/dev/null || printf ok)"
result_set status running; result_set stage preflight
printf '%s' "${LIFEAGENTS_UPDATE_REQUEST_ID:-}" > /tmp/upd_test/request_id
# Lebenszeichen der Schleife WAEHREND des Updates (hb_loop_busy_update): der Runner meldet busy vor dem Update
pg_su_psql -X -tA -d "${N8N_DB_NAME:-n8n}" -c "SELECT status || '|' || round(extract(epoch FROM busy_until - beat_at)) FROM core.heartbeats WHERE signal = 'loop'" > /tmp/upd_test/hb_during 2>/dev/null || true
case "$sc" in
  steps)   for s in base postgres n8n workflows final; do result_set stage "$s"; sleep 2; done
           printf '%s\n' "$RELEASE_TAG" > /usr/local/lib/lifeagents/VERSION; result_set status ok ;;
  ok)      printf '%s\n' "$RELEASE_TAG" > /usr/local/lib/lifeagents/VERSION; result_set stage final; result_set status ok ;;
  partial) printf '%s\n' "$RELEASE_TAG" > /usr/local/lib/lifeagents/VERSION; result_set changed true
           result_set failed_packages Finanzen; result_set reason_code package; result_set status partial ;;
  held)    result_set missing_keys 'Anthropic (ANTHROPIC_API_KEY)'; result_set changed false; result_set status held ;;
  fail|fail_ohne) if [ "$sc" = fail ]; then result_set backup /tmp/upd_test/vorher.gpg   # wie echt: der Merkzettel bleibt offen (Fall 9 raeumt ihn)
             printf 'FROM_RELEASE=v9.9.8\nFROM_MASTER_IMAGE=%s\n' "$LA_MASTER_IMAGE" > /var/lib/lifeagents/upgrade.pending; else result_set backup ''; fi   # leer = es gibt keine (_upg_backup_recorded)
           result_set changed true; result_set stage workflows; die "Workflow-Import fehlgeschlagen (Test)" ;;
esac
STUB
  # Das Release nennt sein master-Abbild in compose/compose.yml (fetch_release.sh). Dasselbe wie das laufende: der Applier (Stub)
  # laeuft ohne master-Wechsel, der nicht Gegenstand dieser Faelle ist (er ersetzte den master mitten im Lauf).
  mkdir -p "$src/compose"
  printf 'name: lifeagents\nservices:\n  master:\n    image: %s\n' "$LA_MASTER_IMAGE" > "$src/compose/compose.yml"
  tar -czf "$REL/$tag/n8n-life-agents-$tag.tar.gz" -C "$W/src/$tag" "n8n-life-agents-$tag"
  ( cd "$REL/$tag" && sha256sum "n8n-life-agents-$tag.tar.gz" > "n8n-life-agents-$tag.tar.gz.sha256" )
  printf '%s\n' "$2" > "$BODIES/$tag.md"
  [ -z "${3:-}" ] || printf '%s' "$3" > "$BODIES/$tag.flags"
}
mk_release v9.9.8 'Alt acht.'
mk_release v9.9.9 $'Kurz neun.\n\n## Details\n- x'
mk_release v9.9.10 $'Kurz **zehn**.\n\n---\nInstall'
mk_release v9.9.11-rc1 'RC-Text.' prerelease

# Signatur: Projekt-Schluessel (Bund = $W/kr.gpg) + fremder Schluessel; sign <tag> <uid> schreibt SHA256SUMS(.sig).
gpg --batch --passphrase '' --quick-generate-key 'update-test project' ed25519 sign never >/dev/null 2>&1
gpg --batch --passphrase '' --quick-generate-key 'update-test evil' ed25519 sign never >/dev/null 2>&1
gpg --batch --export 'update-test project' > "$W/kr.gpg"
sign() {
  ( cd "$REL/$1" && sha256sum "n8n-life-agents-$1.tar.gz" > SHA256SUMS )
  gpg --batch --yes --pinentry-mode loopback --passphrase '' --local-user "$2" --detach-sign -o "$REL/$1/SHA256SUMS.sig" "$REL/$1/SHA256SUMS"
}
# Alle stabilen Releases gueltig signiert: seit dem Security-Audit 2026-10 verlangt `lifeagents update` immer einen
# installierten Schluesselbund (kein SHA256-Rueckfall mehr) -> die Faelle 1-12 laufen gegen das Test-Bund.
for t in v9.9.8 v9.9.9 v9.9.10; do sign "$t" 'update-test project'; done

# --- Mock starten -------------------------------------------------------------------------------------------
for d in /proc/[0-9]*; do
  if grep -q "^node .*mock_github/server\.js" <<<"$(tr '\0' ' ' < "$d/cmdline" 2>/dev/null)"; then kill "${d#/proc/}" 2>/dev/null || true; fi
done
sleep 0.2
MOCK_GH_PORT="$PORT" MOCK_GH_SLUG="$SLUG" MOCK_GH_RELEASE_DIR="$REL" MOCK_GH_BODY_DIR="$BODIES" MOCK_GH_LATEST=v9.9.10 \
  node "$ROOT/mock_github/server.js" > "$W/mock.log" 2>&1 &
MOCK_PID=$!
for _ in $(seq 1 50); do [ "$(curl -s "$API/__pid" | jq -r '.pid // empty' 2>/dev/null)" = "$MOCK_PID" ] && break; sleep 0.1; done
[ "$(curl -s "$API/__pid" | jq -r '.pid // empty' 2>/dev/null)" = "$MOCK_PID" ] || { echo "FAIL setup: GitHub-Mock nicht bereit $(cat "$W/mock.log")"; exit 1; }
# Die Attrappe des Pods loggt auf den Rechner, die Faelle lesen das Log aber im master: eigene Attrappe auf TGPORT, Log TGLOG.
: > "$TGLOG"
N8NTEST_MOCK_TG_PORT="$TGPORT" N8NTEST_MOCK_TG_LOG="$TGLOG" node "$ROOT/mock_telegram/server.js" > "$W/mock_tg.log" 2>&1 &
TGMOCK_PID=$!
for _ in $(seq 1 50); do curl -fsS "http://127.0.0.1:${TGPORT}/__health" >/dev/null 2>&1 && break; sleep 0.1; done
# Ein belegter Port liesse den Health-Check an der fremden Attrappe des Pods gelingen: der eigene Prozess muss leben.
kill -0 "$TGMOCK_PID" 2>/dev/null || { echo "FAIL setup: eigene Telegram-Attrappe auf Port ${TGPORT} gestorben: $(tr '\n' ' ' < "$W/mock_tg.log" | cut -c1-200)"; exit 1; }
curl -fsS "http://127.0.0.1:${TGPORT}/__health" >/dev/null || { echo "FAIL setup: Telegram-Mock (Port ${TGPORT}) nicht erreichbar (Port belegt?)"; exit 1; }

# --- Helfer -------------------------------------------------------------------------------------------------
# Schluesselbund-Modus immer AUSDRUECKLICH: der installierte Baum traegt den echten Projekt-Schluessel (install_release_keyring
# legt ihn nach /etc) — alle Faelle laufen gegen das Bund des Test-Schluessels; EXTRA_ENV ueberschreibt es gezielt
# (eine spaetere Zuweisung gewinnt bei env), Fall 17 prueft den Abbruch ohne Bund.
# hand-injected: Der Dienst kern steht im Test-Verbund still, darum meldet ihn dieses curl als empfangend. Ohne ihn wartete jedes gelungene Update
# die volle Frist von _ur_bot_up. Solange $W/kern_weg da ist, antwortet er nicht. `exec -a`: token_not_in_argv sucht nach Aufrufen, die mit curl beginnen.
CURL="$(command -v curl)"; mkdir -p "$W/bin"
cat > "$W/bin/curl" <<'STUB'
#!/usr/bin/env bash
case "$*" in
  *:8095/health*) [ ! -e /tmp/upd_test/kern_weg ] || exit 7; printf '{"ok":true,"ingress":{"on":true,"blocked":null,"last_ok_at":"%s"}}' "$(date -u +%FT%T.000Z)" ;;
  *) exec -a curl "$CURL" "$@" ;;
esac
STUB
chmod +x "$W/bin/curl"
RUNENV=(PATH="$W/bin:$PATH" CURL="$CURL" LIFEAGENTS_RELEASE_KEYRING="$W/kr.gpg"
        PROVISION_GH_API="$API" PROVISION_REPO_SLUG="$SLUG" LIFEAGENTS_TELEGRAM_API="http://127.0.0.1:${TGPORT}"
        TELEGRAM_BOT_TOKEN=mock-token OWNER_CHAT_ID=4242 N8N_DB_NAME="$DB")
cli() { OUT="$(env "${RUNENV[@]}" ${EXTRA_ENV:+$EXTRA_ENV} lifeagents update "$@" 2>&1 </dev/null)"; RC=$?; }
installed() { printf '%s\n' "$1" > "$VER"; }
scenario() { printf '%s' "$1" > "$W/scenario"; }
reset_db() { sql "DELETE FROM core.update_requests;" >/dev/null; }
latch_clear() { sql "DELETE FROM core.notification_state WHERE source = 'release_update';" >/dev/null; }
request() { sql "INSERT INTO core.update_requests (tag, kind) VALUES ('$1', '${2:-update}') RETURNING id;"; }
outcome() { sql "SELECT outcome || '|' || COALESCE(stage,'') || '|' || COALESCE(reason_code,'') || '|' || COALESCE(changed::text,'') FROM core.update_requests WHERE id = $1;"; }
tg_clear() { : > "$TGLOG"; }
urldec() { local s="${1//+/ }"; printf '%b' "${s//%/\\x}"; }
tg_n() { jq -r 'select(.method == "sendMessage") | .method' "$TGLOG" 2>/dev/null | wc -l; }
tg_all() { jq -r 'select(.method == "sendMessage") | .body' "$TGLOG" 2>/dev/null | while IFS= read -r b; do urldec "$b"; printf '\n'; done; }
# Inhalt prueft grep aus einem Here-String, nie am Ende einer Pipe: grep -q endet beim ersten Treffer, ein noch schreibender
# Vorgaenger stirbt an SIGPIPE, und mit pipefail zaehlt der Treffer als „nicht gefunden“ (unter Last einige Prozent).
tg_has() { grep -qF -- "$1" <<<"$(tg_all)"; }
show() { printf '%s' "$1" | tr '\r\n' '  ' | cut -c1-300; }
# Lebenszeichen (core.heartbeats): hb_reset leert sie; hb <signal> -> 'status|busy_s|frisch' (busy_s = Sekunden bis busy_until).
hb_reset() { sql "DELETE FROM core.heartbeats; DELETE FROM core.heartbeat_observer;" >/dev/null; }
hb() { sql "SELECT status || '|' || COALESCE(round(extract(epoch FROM busy_until - beat_at))::text, '') || '|' || (beat_at > now() - interval '60 seconds') FROM core.heartbeats WHERE signal = '$1'"; }
gh_cfg() { curl -s -X POST -d "$(jq -cn --argjson o "$1" '{mode:"public", rate_limited:false, secondary_limit:false, no_latest:false, truncate_asset:false} + $o')" "$API/__config" >/dev/null; }
# Profil-Kopie fuer die Faelle 'VERSION ohne Nummer': die CLI liest INSTALL_PROFILE aus $LIFEAGENTS_DIR/core.env.
la_profile() { rm -rf "$W/etc_la"; cp -a /etc/lifeagents "$W/etc_la"; sed -i '/^INSTALL_PROFILE=/d' "$W/etc_la/core.env"; printf 'INSTALL_PROFILE=%s\n' "$1" >> "$W/etc_la/core.env"; }

# 0 Knopf-Verdrahtung: der Installer hat 'upd' aus dem Manifest in die Registry geseedet (owner-only), und ein Tap des
#   Owners ueber den echten Dispatcher (wie der Orchestrator ihn ruft) legt genau einen Auftrag an.
reg="$(sql "SELECT handler_fn || '|' || member_permeable FROM core.callback_handlers WHERE prefix = 'upd'")"
owner_tg="$(sql "SELECT pp->>'telegram_user_id' FROM agent.core_contexts c, jsonb_array_elements(COALESCE(c.metadata->'facts'->'persons','[]'::jsonb)) pp WHERE c.name='family' AND pp->>'role'='owner' LIMIT 1")"
reset_db; latch_clear; sql "SELECT core.fn_release_card_sent('v9.9.10');" >/dev/null
if [ -n "$owner_tg" ] && [ "$owner_tg" != null ]; then
  tap="$(sql "SELECT core.fn_dispatch_callback(jsonb_build_object('data','upd:now:v9.9.10','chat_id','$owner_tg','chat_type','private'))->>'ok'")"
  n="$(sql "SELECT count(*) FROM core.update_requests WHERE finished_at IS NULL AND tag = 'v9.9.10'")"
else tap=skip; n=1; fi
if [ "$reg" = 'core.fn_handle_update_cb|false' ] && { [ "$tap" = true ] || [ "$tap" = skip ]; } && [ "$n" = 1 ]; then pass callback_wired
else fail callback_wired "registry=[$reg] tap=$tap open=$n owner=$owner_tg"; fi
reset_db; latch_clear

# 1-3 Release-Karte: faellig, genau einmal, erst nach erfolgreichem Senden gemerkt
installed v9.9.8; reset_db; latch_clear; tg_clear; hb_reset; cli --check
h="$(hb check)"
if [ "$h" = 'ok||true' ] && [ "$(sql "SELECT help_url FROM core.heartbeat_observer")" = "https://owner.github.io/repo/docs/update-hilfe.html" ]; then
  pass hb_check_ok; else fail hb_check_ok "check=[$h] $(show "$OUT")"; fi
if [ "$(tg_n)" = 1 ] && tg_has 'upd:now:v9.9.10' && tg_has 'Kurz zehn.' && tg_has 'Kurz neun.' && ! tg_has 'RC-Text' && ! tg_has 'Alt acht' \
   && [ "$(sql "SELECT state FROM core.notification_state WHERE source='release_update' AND key='v9.9.10'")" = fired ]; then
  pass card_due; else fail card_due "sends=$(tg_n) $(show "$(tg_all)") out=$(show "$OUT")"; fi
tg_clear; cli --check
if [ "$(tg_n)" = 0 ]; then pass card_once; else fail card_once "sends=$(tg_n)"; fi
latch_clear; tg_clear; curl -s "http://127.0.0.1:${TGPORT}/__fail?method=sendMessage" >/dev/null; cli --check
curl -s "http://127.0.0.1:${TGPORT}/__fail?method=sendMessage&off=1" >/dev/null
n1="$(sql "SELECT count(*) FROM core.notification_state WHERE source='release_update' AND state='fired'")"
cli --check
if [ "$n1" = 0 ] && [ "$(sql "SELECT count(*) FROM core.notification_state WHERE source='release_update' AND state='fired'")" = 1 ]; then
  pass card_latch_after_send; else fail card_latch_after_send "nach Fehler gemerkt=$n1 $(show "$OUT")"; fi

# 4 Runner: Erfolg -> Start- + Fertig-Meldung, VERSION neu
installed v9.9.8; reset_db; scenario ok; tg_clear; rm -f "$W/hb_during"; id="$(request v9.9.10)"; cli --run-requested
o="$(outcome "$id")"
if [ "${o%%|*}" = succeeded ] && [ "$(cat "$VER")" = v9.9.10 ] && [ "$(tg_n)" = 2 ]; then pass run_succeeded
else fail run_succeeded "outcome=$o ver=$(cat "$VER") sends=$(tg_n) $(show "$OUT")"; fi
# Waehrend eines Updates steht die Schleife bis zu 2 h: busy = Zeitgrenze 7200 s + KILL-Frist 60 s; danach sofort wieder ok
# (sonst zaehlte der Waechter nach einem kurzen Update bis zum Ende der Zeitgrenze nicht).
hd="$(cat "$W/hb_during" 2>/dev/null)"; h="$(hb loop)"
if [ "$hd" = 'busy|7260' ] && [ "$h" = 'ok||true' ]; then pass hb_loop_busy_update
else fail hb_loop_busy_update "waehrend=[$hd] danach=[$h]"; fi

# 5 schon aktuell (alter Knopf) -> nichts installiert, eine Meldung
installed v9.9.10; reset_db; tg_clear; id="$(request v9.9.10)"; cli --run-requested
o="$(outcome "$id")"
if [ "${o%%|*}" = already_current ] && [ "$(tg_n)" = 1 ]; then pass run_already_current; else fail run_already_current "outcome=$o sends=$(tg_n)"; fi

# 6 ueberholt (Auftrag fuer v9.9.9, latest = v9.9.10) -> superseded, kein Install
installed v9.9.8; reset_db; tg_clear; id="$(request v9.9.9)"; cli --run-requested
o="$(outcome "$id")"
if [ "${o%%|*}" = superseded ] && [ "$(cat "$VER")" = v9.9.8 ]; then pass run_superseded; else fail run_superseded "outcome=$o ver=$(cat "$VER")"; fi

# 6b zurueckgezogen (Auftrag fuer v9.9.11, latest = v9.9.10 ist aelter) -> nie "neuere Version", kein Install
installed v9.9.8; reset_db; tg_clear; id="$(request v9.9.11)"; cli --run-requested
o="$(outcome "$id")"
if [ "$o" = 'failed|download|not_found|false' ] && [ "$(cat "$VER")" = v9.9.8 ] && ! tg_has 'upd:retry:'; then pass run_withdrawn; else fail run_withdrawn "outcome=$o ver=$(cat "$VER")"; fi

# 7 teilweise -> partial + [Erneut versuchen]
installed v9.9.8; reset_db; scenario partial; tg_clear; id="$(request v9.9.10)"; cli --run-requested
o="$(outcome "$id")"
if [ "${o%%|*}" = partial ] && tg_has 'upd:retry:v9.9.10' && tg_has 'Finanzen'; then pass run_partial
else fail run_partial "outcome=$o $(show "$(tg_all)")"; fi

# 8 wartet auf eine Angabe -> held, genau Start + Halt-Meldung mit der fehlenden Angabe
installed v9.9.8; reset_db; scenario held; tg_clear; id="$(request v9.9.10)"; cli --run-requested
o="$(outcome "$id")"
if [ "${o%%|*}" = held ] && [ "$(tg_n)" = 2 ] && tg_has 'ANTHROPIC_API_KEY' && tg_has 'update-hilfe.html#held' && ! tg_has 'lifeagents update'; then pass run_held
else fail run_held "outcome=$o sends=$(tg_n) $(show "$(tg_all)")"; fi

# 9 mittendrin abgebrochen -> failed/workflows/changed + Wiederholen, Rueckweg, kein Problem melden, Detail nicht im Knopf
installed v9.9.8; reset_db; scenario fail; tg_clear; id="$(request v9.9.10)"; cli --run-requested; rm -f /var/lib/lifeagents/upgrade.pending
o="$(outcome "$id")"
if [ "$o" = 'failed|workflows||true' ] || [ "$o" = 'failed|workflows|unknown|true' ]; then
  # Jede verletzte Bedingung einzeln nennen: show kuerzt die Meldung vor den Schritten ab.
  bad=''
  for t in 'upd:retry:v9.9.10' 'Version vor dem Update zurückzukehren' 'update-hilfe.html#midway' 'Workflow-Import fehlgeschlagen'; do
    tg_has "$t" || bad="$bad fehlt[$t]"
  done
  for t in 'lifeagents rollback' 'security/advisories'; do
    if tg_has "$t"; then bad="$bad unerwartet[$t]"; fi
  done
  kb="$(jq -r 'select(.method=="sendMessage") | .body' "$TGLOG" | grep -o 'reply_markup=[^&]*')"
  case "$kb" in *Workflow-Import*) bad="$bad Detail-im-Knopf" ;; esac
  if [ -z "$bad" ]; then pass run_failed_midway; else fail run_failed_midway "$bad $(show "$(tg_all)")"; fi
else fail run_failed_midway "outcome=$o $(show "$OUT")"; fi
# 9b [Erneut versuchen] -> Auftrag kind=retry, diesmal ok
scenario ok; tg_clear; id2="$(request v9.9.10 retry)"; cli --run-requested
o="$(outcome "$id2")"
if [ "${o%%|*}" = succeeded ] && [ "$(cat "$VER")" = v9.9.10 ]; then pass run_retry_ok; else fail run_retry_ok "outcome=$o"; fi
# 9c dasselbe ohne Sicherung -> kein Rueckweg-Schritt, die Meldung sagt es
installed v9.9.8; reset_db; scenario fail_ohne; tg_clear; id="$(request v9.9.10)"; cli --run-requested
if [ "$(outcome "$id" | cut -d'|' -f1,2)" = 'failed|workflows' ] && tg_has 'Zu diesem Update gibt es keine Sicherung.' && ! tg_has 'Version vor dem Update zurückzukehren'; then pass run_failed_no_backup
else fail run_failed_no_backup "outcome=$(outcome "$id") $(show "$(tg_all)")"; fi

# 10 Sperre belegt (anderes Update laeuft) -> Auftrag bleibt unangetastet
installed v9.9.8; reset_db; tg_clear; hb_reset; id="$(request v9.9.10)"
# Halter laeuft von selbst ab (kill traefe nur flock, das Kind `sleep` hielte die Sperre weiter).
# Erst weiter, wenn UNSER Halter die Sperre hat (Marker aus dem Kind): sonst startet cli vor dem Hintergrund-Halter.
LKMARK="/tmp/upd_lock_held.$$"; rm -f "$LKMARK"
flock /run/lifeagents-update.lock sh -c "touch '$LKMARK'; sleep 6" & LOCKER=$!
for _ in $(seq 1 100); do [ -e "$LKMARK" ] && break; sleep 0.1; done
cli --run-requested
rm -f "$LKMARK"
claimed="$(sql "SELECT claimed_at IS NOT NULL FROM core.update_requests WHERE id = $id")"
wait "$LOCKER" 2>/dev/null
if [ "$claimed" = f ] && [ "$(tg_n)" = 0 ]; then pass run_lock_busy; else fail run_lock_busy "claimed=$claimed sends=$(tg_n)"; fi
# Die Schleife lebt, auch wenn ein anderes Update die Sperre haelt (Lebenszeichen vor der Sperre)
h="$(hb loop)"
if [ "$h" = 'ok||true' ]; then pass hb_loop_before_lock; else fail hb_loop_before_lock "loop=[$h]"; fi

# 10a Release-Check und Lebenszeichen: GitHub-Fehler -> keins; VERSION ohne Nummer nur im Release-Profil laut (not_release),
#     ein benannter Entwickler-Stand und das Dev-Profil still (skipped)
installed v9.9.8; latch_clear; tg_clear; hb_reset; gh_cfg '{"rate_limited":true}'; cli --check; gh_cfg '{}'
if [ -z "$(hb check)" ]; then pass hb_check_gh_fail; else fail hb_check_gh_fail "check=[$(hb check)] $(show "$OUT")"; fi
la_profile release
installed dev; hb_reset; EXTRA_ENV="LIFEAGENTS_DIR=$W/etc_la"; cli --check; h1="$(hb check)"
installed dev-abc123; hb_reset; cli --check; h2="$(hb check)"
la_profile dev
installed dev; hb_reset; cli --check; h3="$(hb check)"; EXTRA_ENV=
if [ "$h1" = 'not_release||true' ] && [ "$h2" = 'skipped||true' ] && [ "$h3" = 'skipped||true' ]; then pass hb_check_not_release
else fail hb_check_not_release "release/dev=[$h1] release/dev-abc=[$h2] dev/dev=[$h3] $(show "$OUT")"; fi
installed v9.9.8; latch_clear; hb_reset

# 10c Installiert ist ein Vorab-Stand: Karte fuer das stabile Release derselben Basis (nie fuer ein Vorab-Tag), Check zaehlt
#     als ok; liegt der Vorab-Stand ueber allen stabilen, keine Karte. Danach fuehrt der Runner den Auftrag aus.
installed v9.9.10-rc1; latch_clear; tg_clear; hb_reset; cli --check; h1="$(hb check)"; n1="$(tg_n)"
if [ "$h1" = 'ok||true' ] && [ "$n1" = 1 ] && tg_has 'upd:now:v9.9.10' && ! tg_has 'upd:now:v9.9.11' && ! tg_has 'Kurz neun.'; then
  pass card_from_prerelease; else fail card_from_prerelease "check=[$h1] sends=$n1 $(show "$(tg_all)") out=$(show "$OUT")"; fi
installed v9.9.11-rc1; latch_clear; tg_clear; hb_reset; cli --check
if [ "$(hb check)" = 'ok||true' ] && [ "$(tg_n)" = 0 ]; then pass card_prerelease_above_stable
else fail card_prerelease_above_stable "check=[$(hb check)] sends=$(tg_n) $(show "$OUT")"; fi
installed v9.9.10-rc1; reset_db; scenario ok; tg_clear; id="$(request v9.9.10)"; cli --run-requested
o="$(outcome "$id")"
if [ "${o%%|*}" = succeeded ] && [ "$(cat "$VER")" = v9.9.10 ]; then pass run_from_prerelease
else fail run_from_prerelease "outcome=$o ver=$(cat "$VER") $(show "$OUT")"; fi
installed v9.9.8; reset_db; latch_clear; tg_clear; hb_reset

# 10b Release-Check gegen die Sperre. Der Minuten-Runner haelt sie zur vollen Minute kurz, genau dann feuert auch der
#     Check-Timer: der Check wartet und entscheidet. Ein echtes Update haelt sie laenger als die Wartezeit: ausgelassen.
installed v9.9.8; reset_db; latch_clear; tg_clear; rm -f "$LKMARK"
flock /run/lifeagents-update.lock sh -c "touch '$LKMARK'; sleep 2" & LOCKER=$!
for _ in $(seq 1 100); do [ -e "$LKMARK" ] && break; sleep 0.1; done
cli --check
wait "$LOCKER" 2>/dev/null; rm -f "$LKMARK"
if [ "$(tg_n)" = 1 ] && tg_has 'upd:now:v9.9.10'; then pass check_waits_short_lock; else fail check_waits_short_lock "sends=$(tg_n) $(show "$OUT")"; fi
latch_clear; tg_clear
flock /run/lifeagents-update.lock sh -c "touch '$LKMARK'; sleep 5" & LOCKER=$!
for _ in $(seq 1 100); do [ -e "$LKMARK" ] && break; sleep 0.1; done
EXTRA_ENV="UPDATE_CHECK_LOCK_WAIT_S=1"; cli --check; EXTRA_ENV=
wait "$LOCKER" 2>/dev/null; rm -f "$LKMARK"
if [ "$(tg_n)" = 0 ] && grep -q 'ausgelassen' <<<"$OUT"; then pass check_skips_long_lock; else fail check_skips_long_lock "sends=$(tg_n) $(show "$OUT")"; fi
latch_clear

# 11 Runner starb mittendrin (uebernommen, nie abgeschlossen) -> interrupted + Meldung
reset_db; tg_clear
id="$(sql "INSERT INTO core.update_requests (tag, claimed_at, from_version) VALUES ('v9.9.10', now(), 'v9.9.8') RETURNING id;")"
installed v9.9.8; cli --run-requested
o="$(outcome "$id")"
if [ "${o%%|*}" = interrupted ] && [ "$(tg_n)" = 1 ]; then pass run_interrupted; else fail run_interrupted "outcome=$o sends=$(tg_n) $(show "$OUT")"; fi

# 12 Downgrade-Sperre (Terminal) + bewusster Rueckschritt
installed v9.9.10; scenario ok; cli --version v9.9.9
if [ "$RC" != 0 ] && grep -q 'älter als die installierte' <<<"$OUT"; then pass downgrade_refused; else fail downgrade_refused "rc=$RC $(show "$OUT")"; fi
cli --version v9.9.9 --allow-downgrade
if [ "$RC" = 0 ] && [ "$(cat "$VER")" = v9.9.9 ]; then pass downgrade_allowed; else fail downgrade_allowed "rc=$RC ver=$(cat "$VER") $(show "$OUT")"; fi

# 13-15 Signatur (Schluesselbund gesetzt): gueltig -> Erfolg; fremder Schluessel / fehlend -> Abbruch vor dem Entpacken
EXTRA_ENV="LIFEAGENTS_RELEASE_KEYRING=$W/kr.gpg"
sign v9.9.10 'update-test project'
installed v9.9.8; reset_db; scenario ok; tg_clear; id="$(request v9.9.10)"; cli --run-requested
o="$(outcome "$id")"
if [ "${o%%|*}" = succeeded ]; then pass sig_valid; else fail sig_valid "outcome=$o $(show "$OUT")"; fi
sign v9.9.10 'update-test evil'
installed v9.9.8; reset_db; tg_clear; id="$(request v9.9.10)"; cli --run-requested
o="$(outcome "$id")"
if [ "${o%%|*}" = failed ] && [ "$(echo "$o" | cut -d'|' -f3)" = signature ] && [ "$(cat "$VER")" = v9.9.8 ] \
   && tg_has 'security/advisories/new' && ! tg_has 'upd:retry'; then pass sig_foreign_key; else fail sig_foreign_key "outcome=$o $(show "$(tg_all)")"; fi
rm -f "$REL/v9.9.10/SHA256SUMS.sig"; sign v9.9.9 'update-test project'   # nur v9.9.9 ist jetzt signiert
latch_clear; tg_clear; cli --check
if [ "$(tg_n)" = 1 ] && tg_has 'upd:now:v9.9.9' && ! tg_has 'upd:now:v9.9.10'; then pass sig_missing_no_card
else fail sig_missing_no_card "sends=$(tg_n) $(show "$(tg_all)")"; fi
installed v9.9.8; reset_db; tg_clear; id="$(request v9.9.10)"; cli --run-requested
o="$(outcome "$id")"
if [ "${o%%|*}" = failed ] && [ "$(echo "$o" | cut -d'|' -f3)" = signature ]; then pass sig_missing_refused; else fail sig_missing_refused "outcome=$o"; fi
# 17 kein installierter Schluesselbund -> Abbruch vor dem Download-Entpacken (Security-Audit 2026-10: kein stiller
#    Rueckfall auf das SHA256-Sidecar aus demselben Release), nichts installiert
sign v9.9.10 'update-test project'
EXTRA_ENV="LIFEAGENTS_RELEASE_KEYRING=/nonexistent/release-signing.gpg"
installed v9.9.8; reset_db; scenario ok; tg_clear; id="$(request v9.9.10)"; cli --run-requested
o="$(outcome "$id")"
if [ "${o%%|*}" = failed ] && [ "$(echo "$o" | cut -d'|' -f3)" = signature ] && [ "$(cat "$VER")" = v9.9.8 ]; then pass no_keyring_refused
else fail no_keyring_refused "outcome=$o ver=$(cat "$VER") $(show "$OUT")"; fi
unset EXTRA_ENV

# --- Fortschritts-Nachricht und Zustellung: Telegram darf das Update nie beruehren ------------------------------------
UP_STATE_FILE=/var/lib/lifeagents/update-progress.state
TG_API="http://127.0.0.1:${TGPORT}"
FAST="UP_MIN_GAP_S=1 UPDATE_BOT_WAIT_TRIES=1"
tg_edits() { jq -r 'select(.method == "editMessageText") | .body' "$TGLOG" 2>/dev/null | while IFS= read -r b; do urldec "$b"; printf '\n'; done; }
tg_edit_n() { jq -r 'select(.method == "editMessageText") | .method' "$TGLOG" 2>/dev/null | wc -l; }
tg_mode() { curl -s "${TG_API}/__$1?$2" >/dev/null; }
report_state() { sql "SELECT COALESCE(report_state,'') FROM core.update_requests WHERE id = $1;"; }
fresh() { rm -f "$UP_STATE_FILE" "${UP_STATE_FILE}.stop"; installed v9.9.8; reset_db; tg_clear; scenario "$1"; }
sign v9.9.10 'update-test project'

# Lebt noch ein Runner (`lifeagents update --run-requested`)? Das Substrat hat kein pgrep, darum /proc. Die Befehlszeile ist am
# Anfang verankert: eine Probe, die ihren eigenen Text traegt (grep), faende sich sonst selbst. Die Umleitung steht in der
# Gruppe, sonst meldet bash selbst ein Prozessende zwischen Glob und Lesen.
runner_alive() {
  local c
  for c in /proc/[0-9]*/cmdline; do
    grep -qE '^[^ ]*bash [^ ]*lifeagents update --run-requested' <<<"$({ tr '\0' ' ' < "$c"; } 2>/dev/null)" && return 0
  done
  return 1
}

# 17a Die Probe sieht einen echten, noch laufenden Lauf: sonst bliebe progress_no_leftover bei jedem uebrigen Prozess gruen.
fresh steps; EXTRA_ENV="$FAST"; id="$(request v9.9.10)"
env "${RUNENV[@]}" ${EXTRA_ENV:+$EXTRA_ENV} lifeagents update --run-requested >/dev/null 2>&1 </dev/null & PROBE_RUN=$!
seen=1; for _ in $(seq 1 100); do if runner_alive; then seen=0; break; fi; sleep 0.1; done
wait "$PROBE_RUN" 2>/dev/null
if [ "$seen" = 0 ] && ! runner_alive; then pass leftover_probe_sees_runner
else fail leftover_probe_sees_runner "gesehen=$seen danach=$(runner_alive && echo noch-da || echo weg)"; fi

# 18 Ablauf: eine Nachricht, Zahlen steigen, 100 % erst zum Schluss, danach die Ergebnis-Meldung; Auftragsnummer erreicht den Lauf
fresh steps; EXTRA_ENV="$FAST"; id="$(request v9.9.10)"
TOK_SEEN="$W/token_seen"; rm -f "$TOK_SEEN"
( for _ in $(seq 1 60); do
    for c in /proc/[0-9]*/cmdline; do
      if grep -q '^curl.*mock-token' <<<"$({ tr '\0' ' ' < "$c"; } 2>/dev/null)"; then echo "$c" >> "$TOK_SEEN"; fi
    done; sleep 0.2
  done ) &
SAMPLER=$!
cli --run-requested; o="$(outcome "$id")"
kill "$SAMPLER" 2>/dev/null; wait "$SAMPLER" 2>/dev/null
pcts="$(tg_edits | grep -oE '[0-9]+ %' | grep -oE '[0-9]+' | tr '\n' ' ')"
mono=1; last=-1; for p in $pcts; do [ "$p" -ge "$last" ] || mono=0; last="$p"; done
if [ "${o%%|*}" = succeeded ] && [ "$(tg_n)" = 2 ] && [ "$(tg_edit_n)" -ge 4 ] && [ "$mono" = 1 ] && [ "$last" = 100 ]; then pass progress_flow
else fail progress_flow "outcome=$o sends=$(tg_n) edits=$(tg_edit_n) pct=[$pcts] $(show "$OUT")"; fi
if [ "$(cat "$W/request_id" 2>/dev/null)" = "$id" ]; then pass request_id_passed; else fail request_id_passed "ist=$(cat "$W/request_id" 2>/dev/null) soll=$id"; fi
if [ ! -e "$TOK_SEEN" ]; then pass token_not_in_argv; else fail token_not_in_argv "$(cat "$TOK_SEEN")"; fi
if flock -n /run/lifeagents-update.lock true && ! runner_alive; then pass progress_no_leftover
else fail progress_no_leftover "Sperre belegt oder Prozess uebrig"; fi
if [ "$(report_state "$id")" = sent ] && [ ! -e "$UP_STATE_FILE" ]; then pass progress_cleaned; else fail progress_cleaned "state=$(report_state "$id")"; fi

# 19 Telegram-Adresse tot: Update trotzdem durch, Meldung bleibt faellig, naechster Lauf holt sie genau einmal nach
fresh ok; EXTRA_ENV="$FAST LIFEAGENTS_TELEGRAM_API=http://127.0.0.1:1"; id="$(request v9.9.10)"; cli --run-requested
o="$(outcome "$id")"; rs="$(report_state "$id")"
if [ "$RC" = 0 ] && [ "${o%%|*}" = succeeded ] && [ "$(cat "$VER")" = v9.9.10 ] && [ "$rs" = due ] && [ "$(tg_n)" = 0 ]; then pass telegram_dead_update_ok
else fail telegram_dead_update_ok "rc=$RC outcome=$o ver=$(cat "$VER") state=$rs $(show "$OUT")"; fi
EXTRA_ENV="$FAST"; tg_clear; cli --run-requested; n1="$(tg_n)"
tg_clear; cli --run-requested; n2="$(tg_n)"
if [ "$n1" = 1 ] && [ "$n2" = 0 ] && [ "$(report_state "$id")" = sent ]; then pass report_caught_up_once
else fail report_caught_up_once "n1=$n1 n2=$n2 state=$(report_state "$id")"; fi

# 20 Telegram haengt: Update unberuehrt, Zeit begrenzt (Helfer-Frist + ein Sendeversuch)
fresh ok; EXTRA_ENV="$FAST"; id="$(request v9.9.10)"
tg_mode hang method=sendMessage; tg_mode hang method=editMessageText
t0="$(date +%s)"
# Das Ergebnis muss feststehen, bevor auf Telegram gewartet wird: Sekunde des Abschlusses mitschreiben.
rm -f "$W/finished_at"
( for _ in $(seq 1 200); do
    if [ "$(sql "SELECT finished_at IS NOT NULL FROM core.update_requests WHERE id = $id")" = t ]; then date +%s > "$W/finished_at"; break; fi
    sleep 0.2
  done ) &
WATCH=$!
cli --run-requested; dt=$(( $(date +%s) - t0 ))
wait "$WATCH" 2>/dev/null
fin=$(( $(cat "$W/finished_at" 2>/dev/null || echo 99999) - t0 ))
tg_mode hang 'method=sendMessage&off=1'; tg_mode hang 'method=editMessageText&off=1'
o="$(outcome "$id")"
# Ergebnis schnell gesichert; die Meldung danach: Helfer-Frist 12 s + Abschluss-Edit 8 s + Senden 20 s.
if [ "$RC" = 0 ] && [ "${o%%|*}" = succeeded ] && [ "$fin" -le 15 ] && [ "$dt" -le 45 ] && [ "$(report_state "$id")" = due ]; then pass telegram_hang_bounded
else fail telegram_hang_bounded "rc=$RC outcome=$o ergebnis=${fin}s dauer=${dt}s state=$(report_state "$id")"; fi
tg_clear; cli --run-requested

# 21 429 mit retry_after: keine weiteren Edits in der Pause
fresh steps; EXTRA_ENV="$FAST"; id="$(request v9.9.10)"
tg_mode fail 'method=editMessageText&code=429&retry_after=60'
cli --run-requested; o="$(outcome "$id")"; e="$(tg_edit_n)"
tg_mode fail 'method=editMessageText&off=1'
# ein Edit des Helfers, einer aus dem Abschluss
if [ "${o%%|*}" = succeeded ] && [ "$e" -le 2 ] && [ "$(tg_n)" = 2 ]; then pass progress_429_pause; else fail progress_429_pause "outcome=$o edits=$e sends=$(tg_n)"; fi

# 22 Nachricht geloescht: keine weiteren Edits, keine neue Fortschritts-Nachricht, Ergebnis kommt
fresh steps; EXTRA_ENV="$FAST"; id="$(request v9.9.10)"
tg_mode fail 'method=editMessageText&code=400&desc=Bad%20Request%3A%20message%20to%20edit%20not%20found'
cli --run-requested; o="$(outcome "$id")"; e="$(tg_edit_n)"
tg_mode fail 'method=editMessageText&off=1'
if [ "${o%%|*}" = succeeded ] && [ "$e" = 1 ] && [ "$(tg_n)" = 2 ]; then pass progress_deleted_message; else fail progress_deleted_message "outcome=$o edits=$e sends=$(tg_n)"; fi

# 23 Bot nicht bereit: keine Fertig-Meldung und keine 100 %, nach der Frist genau eine ehrliche Meldung
fresh ok; EXTRA_ENV="$FAST"; touch "$W/kern_weg"; id="$(request v9.9.10)"; cli --run-requested
o="$(outcome "$id")"; n1="$(tg_n)"; rs="$(report_state "$id")"
tg_clear; cli --run-requested; n2="$(tg_n)"
sql "UPDATE core.update_requests SET finished_at = now() - interval '16 minutes' WHERE id = $id" >/dev/null
tg_clear; cli --run-requested; n3="$(tg_n)"; all="$(tg_all)"; ed="$(tg_edits)"; rm -f "$W/kern_weg"
if [ "${o%%|*}" = succeeded ] && [ "$n1" = 1 ] && [ "$rs" = due ] && [ "$n2" = 0 ] && [ "$n3" = 1 ] \
   && grep -q 'update-hilfe.html#done-not-ready' <<<"$all" && ! grep -q 'lifeagents doctor' <<<"$all" && ! grep -q '100 %' <<<"$ed"; then pass bot_not_ready_waits
else fail bot_not_ready_waits "outcome=$o n1=$n1 state=$rs n2=$n2 n3=$n3 $(show "$all")"; fi

# 24 Zustand eines fremden Auftrags wird nicht bearbeitet
fresh ok; EXTRA_ENV="$FAST"; id="$(request v9.9.10)"
printf '{"id":999999,"message_id":777,"pct":50,"stage":"n8n","text":"x","plan":{"stages":{},"start":{"pct":0,"text":"alt","stopped":"alt"},"done":{"pct":100,"text":"alt"}}}' > "$UP_STATE_FILE"
cli --run-requested
if [ "$(jq -r 'select(.method == "editMessageText") | .body' "$TGLOG" 2>/dev/null | grep -c 'message_id=777')" = 0 ]; then pass progress_foreign_state; else fail progress_foreign_state "alte Nachricht bearbeitet"; fi
unset EXTRA_ENV

exit "$fails"
