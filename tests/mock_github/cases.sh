#!/usr/bin/env bash
# cases.sh — Fall-Runner von scripts/dev/release_fetch_test.ps1, laeuft IM Wegwerf-Container aus dem master-Abbild (root, bash/curl/jq/node).
#
# Faehrt den ECHTEN Download-Code des Worktrees (lib/fetch_release.sh: _gh_release_json, _release_tag_from, _release_keyring,
# _release_fetch_verify, _exec_applier, _release_workdir_new) gegen den Mock tests/mock_github/server.js: immer anonym (auch
# mit altem GH_TOKEN in der Env nie ein Auth-Header), Repo nicht oeffentlich / kein Release / falsches Tag ohne Frage,
# Abfragelimit, Netzfehler, abgebrochener Download, Unterschrift + SHA256 (Fake-Releases mit Test-Schluessel signiert; ohne
# Bund Abbruch; der echte Projekt-Schluessel lehnt die Test-Unterschrift ab), Redirect (nur https bei https-Basis),
# Aufraeumen alter Arbeitsverzeichnisse, drop_legacy_repo_token, Rueckweg auf nicht mehr ladbare Tags. Das Fake-Release
# enthaelt einen Stub-provision.sh, der RELEASE_TAG + Args in eine Marker-Datei schreibt (= "Applier gestartet").
# fetch_and_run_release selbst laeuft nicht: im Verbund endet es im master-Wechsel (master_swap_begin, Test tests/mock_runtime).
# Den Ablauf davor bildet UPDATE_SH aus denselben Funktionen nach; Sperre, Downgrade-Sperre und die eigene Meldung bei
# fehlendem Bund in fetch_and_run_release prueft dieser Runner darum nicht.
#
# Usage: bash cases.sh <root> <port>      Ausgabe je Fall "PASS <fall>" / "FAIL <fall>: <grund>"; Exit = Anzahl FAIL.
set -uo pipefail
ROOT="$1"; PORT="$2"
API="http://127.0.0.1:${PORT}"; SLUG="owner/repo"; TAG="v9.9.9"; BADSHA_TAG="v9.9.8"
OLDTOK="tok-legacy-5f3a"
W=/tmp/mock_github; REL="$W/releases"; MARK="$W/applied"
export LANG=C.UTF-8 LC_ALL=C.UTF-8 GUM_DISABLE=1 ROOT
# hand-injected: das master-Abbild setzt LIFEAGENTS_RUNTIME=compose ohnehin; fest gesetzt, damit lib/runtime.sh (svc_logs_hint im Rueckweg-Hinweis) auch bei einem Aufruf von Hand den Verbund-Zweig nimmt
export LIFEAGENTS_RUNTIME=compose
fails=0
pass() { printf 'PASS %s\n' "$1"; }
fail() { printf 'FAIL %s: %s\n' "$1" "$2"; fails=$((fails + 1)); }

# --- Fake-Releases: TAG (gueltig) + BADSHA_TAG (Pruefsumme passt nicht zum Tarball) -----------------------------
# Das Projekt signiert (provisioning/keys/release-signing.gpg): die Fake-Releases tragen wie echte SHA256SUMS +
# SHA256SUMS.sig, unterschrieben mit einem kurzlebigen TEST-Schluessel; jeder Lauf zeigt per LIFEAGENTS_RELEASE_KEYRING auf
# dessen Bund. Aeltere Releases tragen noch ein .sha256-Sidecar (die Fake-Releases hier auch): es wird nie geprueft, ohne
# Bund bricht der Weg ab (update_no_keyring_refused).
rm -rf "$W"; mkdir -p "$REL/$TAG" "$REL/$BADSHA_TAG" "$W/gnupg"; chmod 700 "$W/gnupg"
export GNUPGHOME="$W/gnupg"
gpg --batch --passphrase '' --quick-generate-key 'release-fetch-test signer' ed25519 sign never >/dev/null 2>&1
gpg --batch --export 'release-fetch-test signer' > "$W/kr.gpg"
for t in "$TAG" "$BADSHA_TAG"; do
  src="$W/src/$t/n8n-life-agents-$t/provisioning"; mkdir -p "$src"
  printf '%s\n' "printf '%s|%s\n' \"\${RELEASE_TAG:-}\" \"\$*\" > $MARK" > "$src/provision.sh"
  tar -czf "$REL/$t/n8n-life-agents-$t.tar.gz" -C "$W/src/$t" "n8n-life-agents-$t"
  ( cd "$REL/$t" && sha256sum "n8n-life-agents-$t.tar.gz" > "n8n-life-agents-$t.tar.gz.sha256" \
      && sha256sum "n8n-life-agents-$t.tar.gz" > SHA256SUMS )
  gpg --batch --yes --pinentry-mode loopback --passphrase '' --detach-sign -o "$REL/$t/SHA256SUMS.sig" "$REL/$t/SHA256SUMS"
done
printf 'deadbeef' >> "$REL/$BADSHA_TAG/n8n-life-agents-$BADSHA_TAG.tar.gz"   # nach der (signierten) Pruefsumme veraendert

# --- Mock starten (im Hintergrund, beim Ende weg) ---------------------------------------------------------------
# Liegengebliebene Mocks eines abgebrochenen Laufs (gleicher Pfad) zuerst beenden — ps/pkill fehlen im Container.
for d in /proc/[0-9]*; do
  if tr '\0' ' ' < "$d/cmdline" 2>/dev/null | grep -q "^node .*mock_github/server\.js"; then kill "${d#/proc/}" 2>/dev/null || true; fi
done
sleep 0.2
MOCK_GH_PORT="$PORT" MOCK_GH_SLUG="$SLUG" MOCK_GH_RELEASE_DIR="$REL" MOCK_GH_LATEST="$TAG" \
  node "$ROOT/mock_github/server.js" > "$W/mock.log" 2>&1 &
MOCK_PID=$!
trap 'kill "$MOCK_PID" 2>/dev/null || true' EXIT
# Bereit = GENAU der eben gestartete Mock antwortet (/__pid = seine PID) — nicht ein liegengebliebener Mock eines
# abgebrochenen Laufs oder ein anderer Dienst auf dem Port.
mock_ready() { kill -0 "$MOCK_PID" 2>/dev/null && [ "$(curl -s "$API/__pid" | jq -r '.pid // empty' 2>/dev/null)" = "$MOCK_PID" ]; }
for _ in $(seq 1 50); do mock_ready && break; sleep 0.1; done
mock_ready || { echo "FAIL setup: Mock nicht bereit (Port ${PORT}/$((PORT + 1)) belegt?) $(cat "$W/mock.log")"; exit 1; }

# cfg <json> — Fall-Zustand = Defaults + <json> (kein Rest aus dem Vorfall); leert das Log.
cfg() {
  curl -s -X POST -d "$(jq -cn --argjson o "$1" '{mode:"public", rate_limited:false, secondary_limit:false, no_latest:false, truncate_asset:false} + $o')" \
    "$API/__config" > /dev/null
}
reqs() { curl -s "$API/__requests"; }
# no_auth — kein einziger Request (API + S3) trug einen Authorization-Header.
no_auth() { [ "$(reqs | jq '[.[] | select(.auth != null)] | length')" = 0 ]; }
# s3_used — mind. ein Asset kam ueber den Redirect-Host (sonst pruefte no_auth den Redirect gar nicht).
s3_used() { [ "$(reqs | jq --argjson p "$((PORT + 1))" '[.[] | select(.port == $p)] | length')" -ge 1 ]; }
# no_api_assets — Assets ueber browser_download_url, nie ueber den API-Asset-Endpunkt (der zaehlt gegen das Limit).
no_api_assets() { [ "$(reqs | jq '[.[] | select(.path | test("/releases/assets/"))] | length')" = 0 ]; }

# Gemeinsame Test-Env: Mock-API + Fake-Slug; ein alter Token aus der Container-Env bleibt draussen (die Faelle mit
# Token setzen ihn ausdruecklich). SHELL=bash, weil `script -c` das Kommando ueber $SHELL startet.
BASE_ENV=(-u GH_TOKEN -u GITHUB_TOKEN SHELL=/bin/bash PROVISION_GH_API="$API" PROVISION_REPO_SLUG="$SLUG"
          LIFEAGENTS_RELEASE_KEYRING="$W/kr.gpg")
# Download-Teil von fetch_and_run_release aus den echten Funktionen; das leere Bund geht unveraendert an _release_fetch_verify.
# shellcheck disable=SC2016  # bewusst einfach gequotet: expandiert erst im inneren bash -c
UPDATE_SH='set -euo pipefail
. "$ROOT/provisioning/lib/common.sh"; . "$ROOT/provisioning/lib/fetch_release.sh"
work="$(_release_workdir_new)"; _REL_WORK="$work"; trap '"'"'rm -rf "${_REL_WORK:-}"'"'"' EXIT
rel="$work/release.json"; tag="${TEST_TAG:-latest}"
if [ "$tag" = latest ]; then
  _gh_release_json "${PROVISION_GH_API}/repos/${PROVISION_REPO_SLUG}/releases/latest" "$rel"; tag="$(_release_tag_from "$rel")"
else _gh_release_json "${PROVISION_GH_API}/repos/${PROVISION_REPO_SLUG}/releases/tags/${tag}" "$rel"; fi
_release_fetch_verify "$rel" "$work" "${PROVISION_ASSET_BASENAME}-${tag}.tar.gz" "$tag" "$(_release_keyring)"
tar -xzf "$work/${PROVISION_ASSET_BASENAME}-${tag}.tar.gz" -C "$work"
_exec_applier "$(ls "$work"/*/provisioning/provision.sh | head -n1)" "$tag"'

# run <tty:0|1> [env-zuweisungen...] → setzt OUT + RC.
run() {
  local tty="$1" cmd; shift
  rm -f "$MARK"
  cmd="$(printf '%q ' bash -c "$UPDATE_SH")"
  if [ "$tty" = 1 ]; then
    OUT="$(env "${BASE_ENV[@]}" "$@" script -qec "$cmd" /dev/null 2>&1 < /dev/null)"; RC=$?
  else
    OUT="$(env "${BASE_ENV[@]}" "$@" bash -c "$cmd" 2>&1 < /dev/null)"; RC=$?
  fi
}
applied() { [ -f "$MARK" ] && grep -q "^$1|" "$MARK"; }
has() { printf '%s' "$OUT" | grep -qF -e "$1"; }
show() { printf '%s' "$OUT" | tr '\r\n' '  ' | cut -c1-300; }

# 1 oeffentlich: latest + Tag -> ok, nie ein Auth-Header, Asset ueber den Redirect
cfg '{}'; run 0
if [ "$RC" = 0 ] && applied "$TAG" && no_auth && s3_used && no_api_assets; then pass update_latest; else fail update_latest "rc=$RC $(show)"; fi
cfg '{}'; run 0 TEST_TAG="$TAG"
if [ "$RC" = 0 ] && applied "$TAG" && no_auth; then pass update_version; else fail update_version "rc=$RC $(show)"; fi

# 2 alter Token in der Env (GH_TOKEN/GITHUB_TOKEN) -> wird ignoriert: kein Header, nicht in der Ausgabe
cfg '{}'; run 0 GH_TOKEN="$OLDTOK" GITHUB_TOKEN="$OLDTOK"
if [ "$RC" = 0 ] && applied "$TAG" && no_auth && ! has "$OLDTOK"; then pass update_ignores_token; else fail update_ignores_token "rc=$RC $(show)"; fi

# 3 Repo nicht oeffentlich (alles 404), mit TTY -> klare Meldung, keine Frage, Applier nicht gestartet
cfg '{"mode":"private"}'; run 1
if [ "$RC" != 0 ] && ! applied "$TAG" && has 'Kein veroeffentlichtes stabiles Release' && ! has 'Token'; then
  pass private_repo_no_prompt; else fail private_repo_no_prompt "rc=$RC $(show)"; fi

# 4 falsches Tag -> "Tag existiert nicht"
cfg '{}'; run 0 TEST_TAG=v0.0.1
if [ "$RC" != 0 ] && has 'dieses Tag existiert nicht'; then pass wrong_tag; else fail wrong_tag "rc=$RC $(show)"; fi

# 5 noch kein stabiles Release -> eigene Meldung
cfg '{"no_latest":true}'; run 0
if [ "$RC" != 0 ] && has 'Kein veroeffentlichtes stabiles Release'; then pass no_release_update; else fail no_release_update "rc=$RC $(show)"; fi

# 6 Abfragelimit (403 + x-ratelimit-remaining: 0 bzw. retry-after) -> eigene Meldung
cfg '{"rate_limited":true}'; run 0
if [ "$RC" != 0 ] && has 'Abfragelimit'; then pass rate_limited; else fail rate_limited "rc=$RC $(show)"; fi
cfg '{"secondary_limit":true}'; run 0
if [ "$RC" != 0 ] && has 'Abfragelimit'; then pass secondary_limit; else fail secondary_limit "rc=$RC $(show)"; fi

# 7 Netzfehler (geschlossener Port) -> Netzwerk-Meldung
run 0 PROVISION_GH_API=http://127.0.0.1:1
if [ "$RC" != 0 ] && has 'nicht erreichbar'; then pass network_error; else fail network_error "rc=$RC $(show)"; fi

# 8 Download bricht nach den Headern ab (200 + curl-Exit 18) -> Abbruch-Meldung, nicht "manipuliert", nichts entpackt
cfg '{"truncate_asset":true}'; run 0
if [ "$RC" != 0 ] && ! applied "$TAG" && has 'Antwort abgebrochen' && ! has 'passt nicht zur unterschriebenen'; then
  pass truncated_download_update; else fail truncated_download_update "rc=$RC $(show)"; fi

# 9 manipuliertes Asset -> Abbruch VOR dem Entpacken
cfg '{}'; run 0 TEST_TAG="$BADSHA_TAG"
if [ "$RC" != 0 ] && ! applied "$BADSHA_TAG" && has 'passt nicht zur unterschriebenen'; then pass bad_sha_update; else fail bad_sha_update "rc=$RC $(show)"; fi

# 10 ohne Schluesselbund -> Abbruch vor dem Download (kein stiller Rueckfall auf das SHA256-Sidecar aus demselben Release)
cfg '{}'; run 0 LIFEAGENTS_RELEASE_KEYRING=/nonexistent/release-signing.gpg
if [ "$RC" != 0 ] && ! applied "$TAG" && has 'Kein Release-Schlüssel vorhanden' && ! s3_used; then pass update_no_keyring_refused
else fail update_no_keyring_refused "rc=$RC $(show)"; fi
cfg '{}'; run 0 LIFEAGENTS_RELEASE_KEYRING=/nonexistent/release-signing.gpg TEST_TAG="$BADSHA_TAG"
if [ "$RC" != 0 ] && ! applied "$BADSHA_TAG" && has 'Kein Release-Schlüssel vorhanden'; then pass bad_sha_no_keyring
else fail bad_sha_no_keyring "rc=$RC $(show)"; fi
# 11 der ECHTE Projekt-Schluessel (Bund im Baum, wie ihn die Einrichtung nach /etc legt) lehnt die Test-Unterschrift ab
cfg '{}'; run 0 LIFEAGENTS_RELEASE_KEYRING="$ROOT/provisioning/keys/release-signing.gpg"
if [ "$RC" != 0 ] && ! applied "$TAG" && has 'ist ungültig'; then pass update_project_key_rejects_foreign
else fail update_project_key_rejects_foreign "rc=$RC $(show)"; fi

# 12 Redirect nur auf https, wenn die Basis https ist: derselbe Asset-Link (302 auf den http-"S3") scheitert, "S3" nie gefragt.
cfg '{}'
# shellcheck disable=SC2016  # $ROOT/$1 expandieren erst im inneren bash -c
code="$(env PROVISION_GH_API="https://127.0.0.1:${PORT}" bash -c '. "$ROOT/provisioning/lib/common.sh"; . "$ROOT/provisioning/lib/fetch_release.sh"
  _gh_http application/octet-stream "$1" "$2" 10' _ "$API/$SLUG/releases/download/$TAG/n8n-life-agents-$TAG.tar.gz" "$W/redir.out" 2>/dev/null)"
if [ "$code" = 000 ] && ! s3_used && [ ! -e "$W/redir.out" ]; then pass redirect_https_only; else fail redirect_https_only "code=$code"; fi

# 13 _release_workdir_new: legt ein neues Verzeichnis an, raeumt eigene Reste aelter als 60 min ab, juengere bleiben
old_d=/tmp/n8n_release.rftalt; young_d=/tmp/n8n_release.rftjung; mkdir -p "$old_d" "$young_d"; touch -d '2 hours ago' "$old_d"
# shellcheck disable=SC2016  # $ROOT expandiert erst im inneren bash -c
new_d="$(bash -c '. "$ROOT/provisioning/lib/common.sh"; . "$ROOT/provisioning/lib/fetch_release.sh"; _release_workdir_new' 2>&1)"
if [ ! -e "$old_d" ] && [ -d "$young_d" ] && [ -d "$new_d" ] && [ "$new_d" != "$young_d" ]; then pass workdir_cleanup
else fail workdir_cleanup "alt=$([ -e "$old_d" ] && echo da) jung=$([ -d "$young_d" ] && echo da) neu=[$new_d]"; fi
rm -rf "$old_d" "$young_d"; case "$new_d" in /tmp/n8n_release.*) rm -rf "$new_d" ;; esac

# 14 drop_legacy_repo_token: entfernt GH_TOKEN (nur die Zeile), warnt einmal, zweiter Lauf still; fehlende Datei egal
envf="$W/core.env"; printf 'INSTALL_PROFILE=release\nGH_TOKEN=%s\nHOUSEHOLD_TIMEZONE=Europe/Berlin\n' "$OLDTOK" > "$envf"
# shellcheck disable=SC2016  # $ROOT/$1 expandieren erst im inneren bash -c
out1="$(bash -c '. "$ROOT/provisioning/lib/common.sh"; drop_legacy_repo_token "$1" /nonexistent/install.env' _ "$envf" 2>&1)"
# shellcheck disable=SC2016
out2="$(bash -c '. "$ROOT/provisioning/lib/common.sh"; drop_legacy_repo_token "$1"' _ "$envf" 2>&1)"
if ! grep -q '^GH_TOKEN=' "$envf" && grep -q '^INSTALL_PROFILE=release$' "$envf" && grep -q '^HOUSEHOLD_TIMEZONE=Europe/Berlin$' "$envf" \
   && printf '%s' "$out1" | grep -q 'widerrufen' && [ -z "$out2" ] && ! printf '%s' "$out1" | grep -qF "$OLDTOK"; then
  pass drop_legacy_token; else fail drop_legacy_token "out1=[$out1] out2=[$out2] file=[$(tr '\n' ' ' < "$envf")]"; fi

# 15 Rueckweg: Tags vor RELEASE_HISTORY_START gibt es seit dem Repo-Neustart nirgends mehr oeffentlich -> der Handweg nennt
#    keine Kommandos (sonst: Daten schon zurueck, Einspielen 404), `lifeagents rollback` bricht vor jeder Aenderung ab.
#    Den Hinweis fuer ladbare Staende prueft tests/mock_runtime/cases.sh (RH).
rb="$W/rb"; mkdir -p "$rb"; printf 'x' > "$rb/backup.gpg"
# shellcheck disable=SC2016  # $ROOT/$RB_FN expandieren erst im inneren bash -c
RB_SH='. "$ROOT/provisioning/lib/common.sh"; . "$ROOT/provisioning/lib/upgrade_guard.sh"; "$RB_FN"'
# rb_run <fn> <from_release> → setzt OUT + RC.
rb_run() {
  printf 'FROM_RELEASE=%s\nBACKUP=%s\n' "$2" "$rb/backup.gpg" > "$rb/upgrade.pending"
  OUT="$(env UPGRADE_STATE_DIR="$rb" RB_FN="$1" RELEASE_TAG=v9.9.9 bash -c "$RB_SH" 2>&1 < /dev/null)"; RC=$?
}
for old in v0.9.0 v0.13.1 v0.14.0 v0.33.0 v0.33.1 v0.34.0; do
  rb_run upgrade_rollback_hint "$old"
  if has 'KEIN RÜCKWEG' && ! has 'rollback'; then pass "rollback_hint_gone_$old"; else fail "rollback_hint_gone_$old" "$(show)"; fi
  rb_run upgrade_rollback "$old"
  if [ "$RC" != 0 ] && has 'kein Rückweg'; then pass "rollback_gone_$old"; else fail "rollback_gone_$old" "rc=$RC $(show)"; fi
done

exit "$fails"
