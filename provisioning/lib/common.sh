# common.sh — gemeinsame Helfer des Provisioning-Kerns.
# Gesourct (u. a. von provision.sh, doctor.sh, der Runtime-CLI), nie ausgefuehrt: kein Shebang, kein `set -e`
# (das Top-Script besitzt den Error-Mode). Jeder Helfer ist idempotent oder guarded, sodass ein zweiter
# Install-Lauf ein no-op ist.

# --- logging -----------------------------------------------------------------
# Alle Diagnosen gehen nach stderr, damit ein Aufrufer die stdout eines Helfers sauber abgreifen kann.
# Farb-Guard nach no-color.org/clig.dev: Farbe nur wenn der Ziel-Strom ein TTY ist und NO_COLOR
# nicht gesetzt und TERM != dumb. Praefixe bleiben ASCII.
# ui_color_enabled <fd> = die Pruefung fuer beide Stroeme: fd 2 fuer die log/ok/warn-Farben unten, fd 1 fuer
# Anzeige-Listen auf stdout (`lifeagents config list`) — dort vor jeder Pipe zum Pager auswerten (danach ist
# stdout die Pipe, nicht mehr das Terminal).
ui_color_enabled() { [ -t "${1:-1}" ] && [ -z "${NO_COLOR:-}" ] && [ "${TERM:-}" != "dumb" ]; }
if ui_color_enabled 2; then
  _C_RST=$'\033[0m'; _C_CYAN=$'\033[0;36m'; _C_GREEN=$'\033[0;32m'; _C_YELLOW=$'\033[0;33m'; _C_RED=$'\033[0;31m'
else
  _C_RST=''; _C_CYAN=''; _C_GREEN=''; _C_YELLOW=''; _C_RED=''
fi
log()  { printf '%s[*]%s %s\n' "$_C_CYAN"   "$_C_RST" "$*" >&2; }
ok()   { printf '%s[+]%s %s\n' "$_C_GREEN"  "$_C_RST" "$*" >&2; }
# warn: im Quiet-Modus (ui_log_begin) zusaetzlich aufs Terminal (fd3) — eine Warnung soll der Nutzer
# sehen, nicht nur das Log. Explizites `return 0`: warn steht oft als letzter Befehl einer `|| warn`-Kette.
warn() {
  printf '%s[!]%s %s\n' "$_C_YELLOW" "$_C_RST" "$*" >&2
  if [ "${UI_QUIET:-0}" = 1 ]; then _ui_term_note "$*"; fi
  return 0
}
err()  { printf '%s[x]%s %s\n' "$_C_RED"    "$_C_RST" "$*" >&2; }
# die: nur in der Haupt-Shell zaehlt ein Abbruch als gescheitertes Update (Ergebnis-Datei, s. result_set) — ein `die` in
# einer Subshell (Paket-Install `( pkg_install_one )`, $(...)) beendet nur diesen Teil, der Lauf geht weiter.
die()  { err "$*"; [ "${BASH_SUBSHELL:-0}" -eq 0 ] && result_set status failed; exit 1; }
# die_because <reason_code> <text> — wie die, merkt aber den festen Grund fuer die Fehler-Hilfe im Chat
# (Codes und ihre Texte: core.fn_update_report; neue Abbruchstelle = neuer Code dort).
die_because() { [ "${BASH_SUBSHELL:-0}" -eq 0 ] && result_set reason_code "$1"; shift; die "$@"; }

# --- Ergebnis-Datei eines Laufs (Update im Chat) -----------------------------------------------------------------
# Der Chat-Runner (lib/update_runner.sh) setzt LIFEAGENTS_RESULT_FILE und liest danach KEY=VALUE-Zeilen statt aus
# Exit-Code + Marker-Dateien zu raten (ein Halt endet mit exit 0, ein Paket-Fehler auch): status (running|ok|partial|
# held|failed), stage (Schritt-Code aus ui_step), changed (true ab der ersten Systemaenderung), reason_code,
# failed_packages, missing_keys, backup. Ohne Variable (Terminal-Lauf) ist alles ein no-op. Immer rc 0.
result_set() {
  [ -n "${LIFEAGENTS_RESULT_FILE:-}" ] || return 0
  env_upsert "$LIFEAGENTS_RESULT_FILE" "$1" "$(printf '%s' "$2" | tr '\n' ' ')" 2>/dev/null || true
  return 0
}

# --- Update-Sperre: eine fuer alle Wege, die das System umbauen ----------------------------------------------------
# provision.sh main (Installer, `lifeagents update`, `reconfigure`, `package install`) und der Chat-Runner nehmen sie;
# zwei gleichzeitige Laeufe (Terminal-Update waehrend eines Chat-Updates) sind so ausgeschlossen. fd 9 + flock; der
# Runner nie wartend (-n, naechste Minute), Terminal-Laeufe bis 30 s: der minuetliche Runner haelt die Sperre zur
# vollen Minute fuer Sekundenbruchteile auch ohne Auftrag (ein Update zur Minute :00 brach sonst ab).
# Ein Kind-Lauf erbt die Sperre ueber den offenen fd und LIFEAGENTS_UPDATE_LOCK_HELD=1 (exec-fest).
# Regel: nur der Minuten-Runner nimmt oder probt die Sperre ohne Wartezeit; jeder andere Zeitgeber wartet. Startzeiten
# zu staffeln ersetzt das Warten nicht. Waechter samt Zeitgeber-Liste: scripts/timer_lock_lint.ps1.
LIFEAGENTS_UPDATE_LOCK="${LIFEAGENTS_UPDATE_LOCK:-/run/lifeagents-update.lock}"
# update_lock_acquire [wait_s] — 0 = Sperre gehalten (oder geerbt), 1 = belegt (ohne wait_s sofort, sonst nach wait_s).
update_lock_acquire() {
  [ "${LIFEAGENTS_UPDATE_LOCK_HELD:-0}" = 1 ] && return 0
  need_cmd flock || return 0   # util-linux ist auf Debian immer da; fehlt es, lieber ohne Sperre als nie
  exec 9>>"$LIFEAGENTS_UPDATE_LOCK" || return 0
  if [ -n "${1:-}" ]; then flock -w "$1" 9 || return 1; else flock -n 9 || return 1; fi
  export LIFEAGENTS_UPDATE_LOCK_HELD=1
}
# update_lock_free [wait_s] — 0, wenn niemand die Sperre haelt (read-only Probe, nimmt sie nie). Ohne wait_s sofort
#   (doctor); mit wait_s wartet die Probe so lange auf das Freiwerden. Jeder zeitgesteuerte Aufrufer gibt wait_s an:
#   der Minuten-Runner haelt die Sperre zu jeder vollen Minute kurz, eine Sofort-Probe zur selben Sekunde faellt aus.
update_lock_free() {
  need_cmd flock || return 0
  [ -e "$LIFEAGENTS_UPDATE_LOCK" ] || return 0
  if [ -n "${1:-}" ]; then flock -w "$1" "$LIFEAGENTS_UPDATE_LOCK" true 2>/dev/null
  else flock -n "$LIFEAGENTS_UPDATE_LOCK" true 2>/dev/null; fi
}

# --- guards ------------------------------------------------------------------
require_root() { [ "$(id -u)" -eq 0 ] || die "Provisioning muss als root laufen (sudo)."; }
need_cmd()     { command -v "$1" >/dev/null 2>&1; }
require_cmd()  { need_cmd "$1" || die "Pflicht-Kommando fehlt: $1"; }

# pg_db_encoding <db> — Kodierung der Datenbank (z. B. UTF8/SQL_ASCII); leer, wenn PG fehlt, nicht laeuft oder die DB
# nicht existiert. Als postgres-Superuser (Peer-Auth) -> nur als root. Eine Abfrage fuer Installer-Guard + doctor
# (UTF-8 ist Gesetz, provisioning/CLAUDE.md). Der DB-Name kommt aus der eigenen Config, nie vom Nutzer.
pg_db_encoding() {
  need_su_tools || return 0
  pg_su_psql -X -tA -c "SELECT pg_encoding_to_char(encoding) FROM pg_database WHERE datname='$1'" 2>/dev/null || true
}

# pg_minor_stale <laufend> <paket> — 0, wenn der laufende Server eine andere Minor als das installierte Paket hat.
# <laufend> = `SHOW server_version` ("17.11 (Debian 17.11-1.pgdg12+1)"), <paket> = dpkg-Version ("17.12-1.pgdg12+1");
# verglichen wird nur "17.11" gegen "17.12". Leere Seite = unbekannt = nicht veraltet (nie auf Verdacht handeln).
pg_minor_stale() {
  local run="${1%% *}" inst="${2%%-*}"
  [ -n "$run" ] && [ -n "$inst" ] && [ "$run" != "$inst" ]
}
# pg_server_versions — "<laufend> <installiert>" (z. B. "17.11 17.12"); leer im Verbund (eigener postgres-Container, kein
# Paket), ohne Superuser-Zugriff oder wenn der Server steht. Eine Quelle fuer Installer (pg_restart_if_stale) + doctor.
pg_server_versions() {
  rt_is_compose && return 0
  need_su_tools || return 0
  pg_ready 2>/dev/null || return 0
  local run inst
  run="$(pg_su_psql -X -tAc 'SHOW server_version' 2>/dev/null || true)"
  inst="$(dpkg-query -W -f='${Version}' "postgresql-${PG_VERSION:-17}" 2>/dev/null || true)"
  [ -n "$run" ] && [ -n "$inst" ] || return 0
  printf '%s %s' "${run%% *}" "${inst%%-*}"
}

# Zeitgrenzen der drei Hintergrund-Schritte = TimeoutStartSec ihrer Units (templates/lifeagents-update-run|update-check|
# backup.service.tpl). Die eine Adresse fuer den Tick im Verbund (update_runner.sh _ur_step) und fuer doctor (_doctor_tick_step).
# shellcheck disable=SC2034  # gelesen von update_runner.sh und doctor.sh
UPDATE_RUN_TIMEOUT_S="${UPDATE_RUN_TIMEOUT_S:-7200}" UPDATE_CHECK_TIMEOUT_S="${UPDATE_CHECK_TIMEOUT_S:-300}" BACKUP_TIMEOUT_S="${BACKUP_TIMEOUT_S:-1800}"
# shellcheck disable=SC2034  # nur Tick (keine Unit): Berichte nachsenden + Menue-Knoepfe (update_runner.sh update_idle)
UPDATE_IDLE_TIMEOUT_S="${UPDATE_IDLE_TIMEOUT_S:-300}"
# shellcheck disable=SC2034  # Merklisten der Abbilder in var_la (master: /var/lib/lifeagents): fremde Pins von vor der Einrichtung (stack_core.sh), eigene (images_cli.sh)
LA_FOREIGN_IMAGES_FILE='core-foreign-images' LA_OWN_IMAGES_FILE='core-own-images'

# --- Betriebsart (systemd | compose): alle runuser/systemctl/docker-Aufrufe leben in lib/runtime.sh ------------------
# shellcheck source=runtime.sh
. "$(dirname "${BASH_SOURCE[0]}")/runtime.sh"
# Weg nach aussen im Verbund (Tunnel/FritzBox, reach_status_json); im systemd-Betrieb ungenutzt.
# shellcheck source=reach.sh
. "$(dirname "${BASH_SOURCE[0]}")/reach.sh"
# Weg nach aussen der CLI-Installation (Tunnel/FritzBox/eigener Proxy); nutzt die reinen Funktionen aus reach.sh.
# shellcheck source=reach_cli.sh
. "$(dirname "${BASH_SOURCE[0]}")/reach_cli.sh"

# --- random secrets (hex → safe in env files, sed, and shell, no escaping) ----
rand_hex()    { openssl rand -hex "${1:-24}"; }

# --- atomic / idempotent file writes -----------------------------------------
# write_file <path> [mode] [owner]  — content from stdin, atomic temp→mv.
write_file() {
  local path="$1" mode="${2:-0644}" owner="${3:-}"
  mkdir -p "$(dirname "$path")"
  local tmp; tmp="$(mktemp "${path}.XXXXXX")"
  cat > "$tmp"
  chmod "$mode" "$tmp"
  [ -n "$owner" ] && chown "$owner" "$tmp"
  mv -f "$tmp" "$path"
}

# write_if_changed <path> [mode] [owner]  — content from stdin. Writes only when the
# content differs; prints nothing. Returns 0 if it wrote (changed), 1 if unchanged.
# Lets callers gate expensive follow-ups (daemon-reload, service restart) on real change.
write_if_changed() {
  local path="$1" mode="${2:-0644}" owner="${3:-}"
  local new; new="$(cat)"
  if [ -f "$path" ] && [ "$new" = "$(cat "$path")" ]; then
    return 1
  fi
  printf '%s\n' "$new" | write_file "$path" "$mode" "$owner"
  return 0
}

# env_upsert <file> <key> <value>  — set KEY=value in an env file, preserving every other line
# and comment (replace the key's line if present, else append). The content replace keeps the existing
# file's mode/owner; a fresh file inherits the umask (callers that create the file first set 640
# root:n8n). Atomic via temp. Values are tokens/paths/hex with no newline by construction.
env_upsert() {
  local file="$1" key="$2" val="$3"
  mkdir -p "$(dirname "$file")"
  local tmp; tmp="$(mktemp "${file}.XXXXXX")"
  if [ -f "$file" ]; then grep -vE "^${key}=" "$file" > "$tmp" || true; fi
  printf '%s=%s\n' "$key" "$val" >> "$tmp"
  _env_swap_in "$tmp" "$file"
}

# _env_swap_in <tmp> <file> — die fertige Temp-Datei per mv an die Stelle von <file> setzen (rename ist atomar; ein
# `cat tmp > file` schnitte bei einem Abbruch mittendrin die Env-Datei ab). mktemp legt 0600 root an -> Modus + Besitzer der
# alten Datei uebernehmen; fehlt sie, gilt die umask wie bei einer frisch angelegten Datei.
_env_swap_in() {
  local tmp="$1" file="$2"
  if [ -e "$file" ]; then
    chmod --reference="$file" "$tmp"
    chown --reference="$file" "$tmp" 2>/dev/null || true
  else
    chmod "$(printf '%04o' $((0666 & ~$(umask))))" "$tmp"
  fi
  mv -f "$tmp" "$file"
}

# read_env_value <file> <key>  → value on stdout, or non-zero if absent. Used to
# PRESERVE generated secrets across re-runs (the encryption key must never change once
# n8n has booted, or all stored credentials become undecryptable).
read_env_value() {
  local file="$1" key="$2" line
  [ -f "$file" ] || return 1
  line="$(grep -E "^${key}=" "$file" 2>/dev/null | tail -n1)" || true
  [ -n "$line" ] || return 1
  printf '%s' "${line#*=}"
}

# env_has_key <file> <key>  → 0 wenn eine KEY=-Zeile existiert (auch mit leerem Wert).
# Das ist das Seen-Bit des debconf-Modells: "Zeile existiert" = die Frage wurde schon
# gestellt/beantwortet — orthogonal zum Wert (read_env_value liefert den).
env_has_key() { [ -f "$1" ] && grep -qE "^${2}=" "$1"; }

# drop_legacy_repo_token <env-file...> — der Release-Download ist anonym, ein alter GH_TOKEN wird nie gelesen.
#   Steht er noch in einer Env-Datei, die Zeile entfernen und einmal daran erinnern, ihn auf GitHub zu
#   widerrufen (ein liegengelassener gueltiger Token ist ein Risiko ohne Nutzen).
drop_legacy_repo_token() {
  local f
  for f in "$@"; do
    env_has_key "$f" GH_TOKEN || continue
    env_remove_key "$f" GH_TOKEN
    warn "Alter GitHub-Token (GH_TOKEN) aus $f entfernt — der Download braucht keinen mehr. Bitte den Token auf GitHub widerrufen (Settings > Developer settings > Personal access tokens)."
  done
}

# env_remove_key <file> <key>  — die KEY=-Zeile entfernen (Kommentare/andere Zeilen bleiben, atomar via temp
# wie env_upsert).
env_remove_key() {
  local file="$1" key="$2" tmp
  [ -f "$file" ] || return 0
  tmp="$(mktemp "${file}.XXXXXX")"
  grep -vE "^${key}=" "$file" > "$tmp" || true
  _env_swap_in "$tmp" "$file"
}

# ---- /etc/lifeagents secret namespace --------------------------------------------------------------
# Installer-eigener Secret-Namespace (FHS §3.7: ein Installer besitzt sein /etc-Verzeichnis, nicht
# n8ns). `core.env` = Host/Core-Secrets (API-Key, core_ro/context_ro-PW) + Nutzer-Eingaben (Domain,
# Owner-Identitaet, LLM-/Telegram-Keys); `<pkg>.env` = Secrets eines Pakets (<pkg>_rw/_ro-PW) — install
# legt an, `uninstall --purge` loescht (`rm`), ein Schreiber pro Datei. n8n.env bleibt n8n-eigen in
# /etc/n8n (n8n liest es selbst). Nie im Repo; 640 root:<n8n-Gruppe>.
LIFEAGENTS_DIR="${LIFEAGENTS_DIR:-/etc/lifeagents}"

# lifeagents_env_file <pkg>  -> Pfad der per-Paket-env-Datei (core -> /etc/lifeagents/core.env).
lifeagents_env_file() { printf '%s/%s.env' "$LIFEAGENTS_DIR" "$1"; }

# Release-Quelle: eine Adresse fuer die Runtime (fetch_release.sh = lifeagents update, upgrade_guard.sh = Rueckweg-
# Hinweis). install.sh (self-contained Bootstrap, sourct nichts) traegt bewusst eine eigene Kopie.
PROVISION_REPO_SLUG="${PROVISION_REPO_SLUG:-DennisBaerlin/n8n-life-agents}"
# shellcheck disable=SC2034  # gelesen von fetch_release.sh + upgrade_guard.sh (gesourct)
PROVISION_GH_API="${PROVISION_GH_API:-https://api.github.com}"   # Override nur Test (Mock); Download immer anonym

# Installierter Runtime-Baum (install_cli spiegelt provisioning/ + packages/ hierhin) und sein Marker VERSION: install_cli
# schreibt ihn, sobald Core + Pakete einmal durchgelaufen sind (auch wenn der Deploy uebersprungen wurde oder ein Paket
# scheiterte — „Core konvergiert") -> fehlt er, ist die Maschine frisch (_is_first_install). Eine Adresse fuer
# install_cli, _is_first_install, run_installed_release und den Uninstall.
lifeagents_runtime_dir()    { printf '%s' "${LIFEAGENTS_LIB:-/usr/local/lib/lifeagents}"; }
# lifeagents_db_name — N8N_DB_NAME fuer Runtime-Verben ausserhalb provision.sh setzen (n8n.env, Standard n8n) und auf
#   stdout geben. Setzt die Variable global (nie in $(...) aufrufen, sonst bleibt sie im Subshell; Aufruf
#   `lifeagents_db_name >/dev/null`).
lifeagents_db_name() {
  if [ -z "${N8N_DB_NAME:-}" ]; then
    local envf="${N8N_ENV_FILE:-/etc/n8n/n8n.env}" val=""
    if [ -r "$envf" ]; then
      val="$(grep -E '^DB_POSTGRESDB_DATABASE=' "$envf" 2>/dev/null | tail -n1 || true)"
      val="${val#*=}"
    fi
    N8N_DB_NAME="${val:-n8n}"
  fi
  printf '%s' "$N8N_DB_NAME"
}
lifeagents_version_marker() { printf '%s/VERSION' "$(lifeagents_runtime_dir)"; }

# --- Versionsnummer der Installation (Gesetz: im Release-Profil traegt VERSION immer eine) ----------------------------
# Versionsnummer = Release-Tag vX.Y.Z, ein Vorab-Tag vX.Y.Z-<suffix> (Probe-Maschinen; scripts/lib/release_tag.ps1, gleiche
# Form) oder ein benannter Entwickler-Stand dev-<rev> (/reset-dev installiert ihn bewusst im Release-Profil). Der Release-Check
# (update_runner.sh, core.fn_update_cmp) bietet nur reine vX.Y.Z an: Vorab-Stand -> Karte fuers naechste stabile, dev-<rev> keine.
# Reihenfolge beider Formen auf dem Host allein ueber release_cmp (Rueckschritt-Sperre, Fassungs-Sperre des Kerns, Restore-
# Meldung), nie ueber sort -V der ganzen Tags: das ordnete v0.51.0-rc.1 hinter v0.51.0. Keine Versionsnummer = leer
# oder genau 'dev' (ein Lauf ohne Tag): daran haengt der Release-Check still fest, und der Rueckweg kennt das Ziel nicht. Quelle
# zum Nachtragen ist allein das laufende master-Abbild (rt_master_release_tag); klassisch gibt es keine, dann bleibt es beim
# klaren Abbruch bzw. doctor ROT.
is_release_tag() { [[ "${1:-}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; }
is_prerelease_tag() { [[ "${1:-}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+-[0-9A-Za-z]+([.-][0-9A-Za-z]+)*$ ]]; }
version_is_named() { is_release_tag "${1:-}" || is_prerelease_tag "${1:-}" || [[ "${1:-}" =~ ^dev-[A-Za-z0-9._-]+$ ]]; }
# release_cmp <a> <b> -> -1|0|1 auf stdout (SemVer-Ordnung); rc 1 ohne Ausgabe, wenn eins kein reines oder Vorab-Tag ist (dev,
#   dev-<rev>, leer: nicht vergleichbar, der Aufrufer entscheidet). Erst die Basis vX.Y.Z, bei gleicher Basis liegt das Vorab-Tag
#   vor dem stabilen, zwei Vorab-Tags nach sort -V der Suffixe (rc.2 < rc.10). Ohne DB: die Rueckschritt-Sperre muss auch bei
#   kaputter DB laufen.
release_cmp() {
  local a="${1:-}" b="${2:-}" x y
  { is_release_tag "$a" || is_prerelease_tag "$a"; } && { is_release_tag "$b" || is_prerelease_tag "$b"; } || return 1
  if [ "$a" = "$b" ]; then printf '0\n'; return 0; fi
  x="${a%%-*}"; y="${b%%-*}"
  if [ "$x" = "$y" ]; then
    if is_release_tag "$a"; then printf '1\n'; return 0; fi
    if is_release_tag "$b"; then printf -- '-1\n'; return 0; fi
    x="${a#*-}"; y="${b#*-}"
  fi
  if [ "$(printf '%s\n%s\n' "$x" "$y" | sort -V | head -n1)" = "$x" ]; then printf -- '-1\n'; else printf '1\n'; fi
}
_install_profile() { read_env_value "$(lifeagents_env_file core)" INSTALL_PROFILE 2>/dev/null || true; }

# lifeagents_help_url -> die Hilfeseite "Wenn ein Update fehlschlaegt" (GitHub Pages des Repos; eine Adresse: der Slug).
lifeagents_help_url() {
  local owner="${PROVISION_REPO_SLUG%%/*}" repo="${PROVISION_REPO_SLUG#*/}"
  printf 'https://%s.github.io/%s/docs/update-hilfe.html' "$(printf '%s' "$owner" | tr '[:upper:]' '[:lower:]')" "$repo"
}

# heartbeat_record <signal> <status> [busy_s] [extra-json] — Lebenszeichen des Hintergrund-Teils (core.fn_heartbeat_record,
#   Waechter core.cron_heartbeat_watch). Signale: loop (update --run-requested), check (Release-Check), backup (backup auto).
#   Nie fatal und nie lange: Verbindung 5 s, Sperre 2 s, Anweisung 5 s; ein Fehler steht nur im Log, denn ein Beat darf den
#   Lauf, den er meldet, weder aufhalten noch abbrechen. Laufzeit und Hilfe-Link gehen mit jedem Beat mit. Immer rc 0.
heartbeat_record() {
  local sig="$1" status="$2" busy="${3:-}" extra="${4:-}" p
  [ -n "$extra" ] || extra='{}'
  lifeagents_db_name >/dev/null 2>&1 || return 0
  p="$(jq -nc --arg s "$sig" --arg st "$status" --arg b "$busy" --arg rt "${LIFEAGENTS_RUNTIME:-systemd}" \
         --arg h "$(lifeagents_help_url)" --argjson x "$extra" \
         '{signal:$s, status:$st, runtime:$rt, help_url:$h} + (if $b == "" then {} else {busy_s:($b|tonumber)} end) + $x' \
         2>/dev/null)" || { log "Lebenszeichen ${sig}/${status}: Eingabe nicht lesbar."; return 0; }
  # connect_timeout in der Verbindungs-Zeichenkette: PGCONNECT_TIMEOUT erreicht psql im Docker-Verbund nicht (docker exec
  # reicht die Umgebung nicht weiter).
  printf '%s\n' "SET lock_timeout = '2s'; SET statement_timeout = '5s'; SELECT core.fn_heartbeat_record(:'p'::jsonb);" \
    | pg_su_psql -X -tA -q -v ON_ERROR_STOP=1 -d "dbname=${N8N_DB_NAME} connect_timeout=5" -v p="$p" -f - >/dev/null 2>&1 \
    || log "Lebenszeichen ${sig}/${status} nicht geschrieben (DB nicht erreichbar?)."
  return 0
}

# lifeagents_version_heal — eine Adresse fuer alle Einstiege (update_cli: Tick, Release-Check, Auftrag, Hand-Update):
#   Release-Profil, VERSION vorhanden, ohne Versionsnummer -> die des laufenden Abbilds atomar eintragen. Nicht heilbar ->
#   rc 1, nichts geschrieben (kein Raten). Sonst rc 0. Nie waehrend eines Umbaus (Sperre), master-Wechsels oder
#   unvollendeten Updates: dann laeuft womoeglich schon das Ziel-Abbild, und dessen Nummer als "installiert" verschluckte den
#   Release-Wechsel (keine Sicherung, FROM_RELEASE falsch); den Stand schreibt dort install_cli des Laufs.
lifeagents_version_heal() {
  local m v tag
  m="$(lifeagents_version_marker)"
  [ -e "$m" ] && [ "$(_install_profile)" = release ] || return 0
  v="$(head -n1 "$m" 2>/dev/null | tr -d '[:space:]' || true)"
  version_is_named "$v" && return 0
  if declare -F master_swap_pending >/dev/null && master_swap_pending; then return 0; fi
  [ -e "${UPGRADE_MARKER:-/var/lib/lifeagents/upgrade.pending}" ] && return 0
  update_lock_free 5 || return 0   # ein laufender Umbau schreibt VERSION selbst (install_cli)
  tag="$(rt_master_release_tag)" || return 1
  if ! { printf '%s\n' "$tag" > "$m.heal.$$" && chmod 0644 "$m.heal.$$" && mv -f "$m.heal.$$" "$m"; }; then
    rm -f "$m.heal.$$"; return 1
  fi
  log "Versionsnummer nachgetragen: ${tag} (vorher '${v:-leer}', Quelle: laufendes Programm-Paket)."
}

# release_tag_resolve <profil> — in provision.sh vor jeder Systemaenderung: ein Release-Lauf ohne Versionsnummer
#   (reconfigure aus einem dev-Stand, Rueckweg mit FROM_RELEASE=dev, Start ohne Tag) uebernimmt die des laufenden Abbilds,
#   bewusst nicht die aus VERSION (beim Rueckweg ist das die neuere); gibt es keine, Abbruch mit festem Grund. Setzt
#   RELEASE_TAG (install_cli schreibt es in VERSION).
release_tag_resolve() {
  [ "${1:-}" = release ] || return 0
  version_is_named "${RELEASE_TAG:-}" && return 0
  local tag fix
  fix="'$(rt_cli_hint) update' holt das neueste Release samt Nummer."
  if tag="$(rt_master_release_tag)"; then
    log "Versionsnummer aus dem laufenden Programm-Paket: ${tag} (übergeben: '${RELEASE_TAG:-leer}')."
    export RELEASE_TAG="$tag"; return 0
  fi
  [ -e "$(lifeagents_version_marker)" ] \
    || fix="ein Release installieren (install.sh oder Start-App); ein selbst gebautes master-Abbild braucht --build-arg RELEASE_TAG=<vX.Y.Z oder dev-<rev>>."
  die_because no_version "Für diesen Stand ist keine Versionsnummer bekannt (übergeben: '${RELEASE_TAG:-leer}') — abgebrochen, bevor etwas installiert wurde. Abhilfe: ${fix}"
}

# ensure_lifeagents_dir  -> /etc/lifeagents 750 root:<n8n-Gruppe> (idempotent).
ensure_lifeagents_dir() {
  mkdir -p "$LIFEAGENTS_DIR"
  chmod 0750 "$LIFEAGENTS_DIR" 2>/dev/null || true
  chown "root:${N8N_USER:-n8n}" "$LIFEAGENTS_DIR" 2>/dev/null || true
}

# psql_setvar <name> <value>  -> eine psql-`\set name 'value'`-Zeile (escaped fuer den Single-Quote-
#   Kontext: \ -> \\, ' -> \'). Fuer psql_superuser_driver — der Wert steht nie in der
#   Kommandozeile (kein /proc/cmdline-Leak).
psql_setvar() {
  local v="$2"; v="${v//\\/\\\\}"; v="${v//\'/\\\'}"
  printf "\\set %s '%s'\n" "$1" "$v"
}

# psql_superuser_driver [psql-args...]  -> liest \set-Zeilen + SQL von STDIN und reicht sie psql als Superuser per `-f -` durch:
#   die Werte stehen nie in einer Befehlszeile und in keiner Datei, die ein Abbruch liegen liesse.
#   Liest Globals: DB_SUPERUSER (default postgres), N8N_DB_NAME.
# shellcheck disable=SC2120  # generischer Treiber: optionale psql-Args via "$@"; aktueller Caller bare
psql_superuser_driver() {
  pg_su_psql -v ON_ERROR_STOP=1 -X -d "$N8N_DB_NAME" "$@" -f -
}

# provision_role_password <role> <env_file> <var_name>  -> einer LOGIN-Rolle ein Passwort sicherstellen,
#   persistiert in env_file (override-first reuse: Prozess-Env $var_name oder die Datei gewinnt -> ein
#   funktionierendes Passwort wird nie rotiert; nach `--purge` ist die Rolle frisch+passwortlos -> die
#   persistierte Datei liefert dasselbe PW -> Rolle <-> Credential bleiben in Sync), exportiert als
#   var_name fuer die Credential-Injektion. Generisch fuer Host-Rollen (core_ro/context_ro) und
#   Paket-Rollen (<pkg>_rw/_ro) — ein Mechanismus, keine hartkodierte Rollen-Liste. Die Rolle muss
#   existieren (apply_schema/fn_provision_package_roles legt sie LOGIN ohne Passwort an). Wert nie im argv.
#   Liest Globals: N8N_DB_NAME, N8N_USER (Datei-Owner). 0 = ok, !=0 = ALTER ROLE fehlgeschlagen.
provision_role_password() {
  local role="$1" envf="$2" var="$3" val
  eval "val=\${$var:-}"
  [ -n "$val" ] || val="$(read_env_value "$envf" "$var" || true)"
  [ -n "$val" ] || val="$(rand_hex 24)"
  # shellcheck disable=SC2119  # psql_superuser_driver bewusst ohne extra psql-Args
  if { psql_setvar rolepw "$val"; printf "ALTER ROLE %s PASSWORD :'rolepw';\n" "$role"; } \
       | psql_superuser_driver >/dev/null 2>&1; then
    eval "$var=\$val; export $var"
    if [ ! -f "$envf" ]; then
      mkdir -p "$(dirname "$envf")"; : > "$envf"
      chmod 0640 "$envf" 2>/dev/null || true; chown "root:${N8N_USER:-n8n}" "$envf" 2>/dev/null || true
    fi
    env_upsert "$envf" "$var" "$val"
    chmod 0640 "$envf" 2>/dev/null || true; chown "root:${N8N_USER:-n8n}" "$envf" 2>/dev/null || true
    return 0
  fi
  return 1
}

# --- template rendering -------------------------------------------------------
# render_template <tpl> KEY=VAL KEY=VAL ...  → rendered text on stdout.
# Ersetzt jedes @@KEY@@ woertlich durch VAL, rein in bash: unter den Werten sind Geheimnisse (N8N_ENCRYPTION_KEY,
# Datenbank-Passwort), und ein Hilfsprogramm wie sed truege sie in seiner Befehlszeile (Test
# tests/mock_runtime/shell_trap_cases.sh SH-A). Teilen an der Fundstelle statt ${content//…/…}: dort haette `&` im Wert ab
# bash 5.2 eine Sonderbedeutung. Ein eingesetzter Wert wird fuer denselben Schluessel nicht noch
# einmal durchsucht.
render_template() {
  local tpl="$1"; shift
  [ -f "$tpl" ] || die "Template fehlt: $tpl"
  local content kv tok val out
  content="$(cat "$tpl")"
  for kv in "$@"; do
    tok="@@${kv%%=*}@@"; val="${kv#*=}"; out=''
    while [[ "$content" == *"$tok"* ]]; do
      out+="${content%%"$tok"*}${val}"
      content="${content#*"$tok"}"
    done
    content="${out}${content}"
  done
  printf '%s\n' "$content"
}

# enable_start_unit (systemd-Unit bzw. Compose-Dienst anwerfen) -> lib/runtime.sh.

# --- apt: idempotent repo + key registration ---------------------------------
# ensure_gpg — gpg bereitstellen. Frisches Debian hat kein gnupg, und manche Quellen (Tunnel) werden vor
#   install_base_packages eingerichtet, das gnupg sonst mitbringt.
ensure_gpg() {
  need_cmd gpg && return 0
  # Ein Ueberbleibsel-Eintrag ohne Schluessel laesst `apt-get update` mit rc 100 enden, die Paketlisten der Hauptquellen
  # sind dann trotzdem frisch -> Fehlschlag hier nicht fatal, der Install entscheidet.
  apt_update_once || true
  apt_install gnupg || return 1
  need_cmd gpg
}

# add_apt_key <url> <keyring-path>  — dearmor the key only if the keyring is missing.
add_apt_key() {
  local url="$1" keyring="$2"
  if [ -s "$keyring" ]; then return 0; fi
  ensure_gpg || return 1
  mkdir -p "$(dirname "$keyring")"
  # Erst vollstaendig in eine Datei: bei einem Abbruch mitten im Download (curl 18) bekaeme gpg sonst einen halben Schluessel.
  # --retry-all-errors faengt auch curl 18/56 ab (--retry allein nur Zeitueberschreitung und 5xx).
  local tmp; tmp="$(mktemp)"
  if ! curl -fsSL --retry 3 --retry-delay 2 --retry-all-errors "$url" -o "$tmp"; then rm -f "$tmp"; return 1; fi
  gpg --dearmor --yes -o "$keyring" < "$tmp"; local rc=$?
  rm -f "$tmp"
  [ "$rc" -eq 0 ] || return "$rc"
  chmod 0644 "$keyring"
}

# add_apt_source <list-path> <line>  — write the sources.list.d entry if absent/different.
#   Eine Quelle, deren signed-by-Schluesselbund fehlt/leer ist, wird nie geschrieben (rc 1) und ein Ueberbleibsel davon
#   entfernt: apt-get update scheitert sonst mit "not signed", und das bricht jeden spaeteren Installationsschritt, nicht
#   nur den, der die Quelle wollte. Greift fuer alle Aufrufer, auch wenn die den rc von add_apt_key ignorieren.
add_apt_source() {
  local list="$1" line="$2" keyring=""
  case "$line" in *signed-by=*) keyring="${line#*signed-by=}"; keyring="${keyring%%[] ]*}" ;; esac
  if [ -n "$keyring" ] && [ ! -s "$keyring" ]; then
    rm -f "$list"
    warn "apt-Quelle ${list##*/} nicht eingerichtet: Schluesselbund ${keyring} fehlt."
    return 1
  fi
  printf '%s\n' "$line" | write_if_changed "$list" 0644 || true
}

# apt_update_once — run `apt-get update` at most once per install invocation.
_APT_UPDATED=0
apt_update_once() {
  if [ "$_APT_UPDATED" -eq 0 ]; then
    log "apt-get update ..."
    DEBIAN_FRONTEND=noninteractive apt-get update -qq
    _APT_UPDATED=1
  fi
}
# force_apt_update — invalidate the once-guard (call after adding a new repo).
force_apt_update() { _APT_UPDATED=0; apt_update_once; }

apt_install() {
  log "apt-get install: $*"
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "$@"
}

# --- terminal UX (ui_*-Schicht) ------------------------------------------------
# Eine Ausgabe-/Eingabe-Schicht fuer beide Install-Pfade (Haupt-Install + Paket-Install): jede
# ui_*-Funktion hat einen gum-Zweig (huebsch, optional) und einen plain-ANSI-Fallback (funktional
# identisch). gum ist nie eine Hard-Dependency: Feature-Detection + best-effort ensure_gum
# (SHA256-gepinnter GitHub-Release-Download, kein Fremd-APT-Repo); unattended/kein TTY laeuft immer plain
# (deterministische Substrat-Ausgabe). gum zeichnet in den normalen Scrollback (kein Alternate-Screen wie
# whiptail) -> Pairing-Code/Zugaenge bleiben kopierbar.

# tty_usable — 0 nur, wenn sich /dev/tty wirklich oeffnen laesst. `[ -r /dev/tty ]` prueft nur die
# Dateirechte (crw-rw-rw-) und ist darum auch ohne steuerndes Terminal wahr (ssh ohne -t, cron,
# docker exec ohne -t) -> der erste read/printf auf /dev/tty scheiterte dann mit ENXIO.
tty_usable() { { : </dev/tty; } 2>/dev/null; }

# ui_interactive — das eine Interaktivitaets-Praedikat: TTY nutzbar und nicht --unattended.
# ${UNATTENDED:-0} ist default-safe im lifeagents-CLI-Kontext (dort ist die Variable nicht gesetzt =
# interaktiv erlaubt). Jeder interaktive Zweig im provisioning-Baum gatet hierueber (contract_lint
# Prompt-Gate-Guard; Einzeiler, der Lint prueft UNATTENDED auf derselben Zeile).
ui_interactive() { [ "${UNATTENDED:-0}" -ne 1 ] && tty_usable; }

# gum-Pins: Update = Version + beide Hashes aus checksums.txt des Releases eintragen
# (github.com/charmbracelet/gum/releases). Best-effort — ein falscher/alter Pin degradiert
# nur auf plain ANSI, bricht nie den Install.
GUM_VERSION="0.17.0"
GUM_SHA256_X86_64="69ee169bd6387331928864e94d47ed01ef649fbfe875baed1bbf27b5377a6fdb"
GUM_SHA256_ARM64="b0b9ed95cbf7c8b7073f17b9591811f5c001e33c7cfd066ca83ce8a07c576f9c"
GUM_INSTALL_DIR="${LIFEAGENTS_LIB:-/usr/local/lib/lifeagents}/bin"

# gum-choose-Theme zentral (ein Look fuer alle ui_choose-Picker, passend zum cyan ui_section-Stil;
# ANSI-Farbcodes: 6=cyan, 14=hellcyan). NO_COLOR/TERM=dumb respektiert gum selbst (termenv);
# Auswahl-Praefixe bleiben gum-Default (die ASCII-Praefix-Regel gilt fuer UNSERE printf-Ausgaben).
export GUM_CHOOSE_CURSOR_FOREGROUND="6" GUM_CHOOSE_HEADER_FOREGROUND="6" \
       GUM_CHOOSE_SELECTED_FOREGROUND="14" GUM_CHOOSE_SELECTED_BOLD="true"

# _ui_term_capable → 0 wenn das Terminal ein TUI-Widget tragen kann. bubbletea/gum haengt bei
# TERM=unset/dumb (statt sauber zu failen) -> ohne brauchbares TERM immer plain (der read-Fallback braucht
# kein TERM). Schliesst "seltsames Terminal = Hang".
_ui_term_capable() { [ -n "${TERM:-}" ] && [ "${TERM}" != "dumb" ]; }

# _ui_gum_bin → Pfad eines nutzbaren gum-Binaries auf stdout (nonzero = plain-Zweig nehmen).
# Nur im interaktiven Kontext (unattended bleibt byte-deterministisch plain).
# GUM_DISABLE=1 erzwingt plain (deterministische pty-Proben + Opt-out ohne Deinstallation).
_ui_gum_bin() {
  [ "${GUM_DISABLE:-0}" != "1" ] || return 1
  _ui_term_capable || return 1
  ui_interactive || return 1
  if [ -x "$GUM_INSTALL_DIR/gum" ]; then printf '%s' "$GUM_INSTALL_DIR/gum"; return 0; fi
  command -v gum 2>/dev/null && return 0
  return 1
}

# ensure_gum — gum best-effort bereitstellen (nur interaktiv; nie fatal). Statisches Go-Binary
# vom GitHub-Release, SHA256-VOR-dem-Entpacken verifiziert (dasselbe "safer curl|bash"-Muster wie
# install.sh/fetch_release). Jeder Fehlschlag -> log + plain weiter. GUM_DISABLE=1 -> no-op.
ensure_gum() {
  [ "${GUM_DISABLE:-0}" != "1" ] || return 0
  _ui_term_capable || return 0
  ui_interactive || return 0
  _ui_gum_bin >/dev/null 2>&1 && return 0
  need_cmd curl || return 0
  need_cmd sha256sum || return 0
  need_cmd tar || return 0
  local arch sha
  case "$(uname -m)" in
    x86_64)  arch="x86_64"; sha="$GUM_SHA256_X86_64" ;;
    aarch64) arch="arm64";  sha="$GUM_SHA256_ARM64" ;;
    *) log "gum: Architektur $(uname -m) nicht gepinnt — Ausgabe bleibt plain ANSI."; return 0 ;;
  esac
  local url="https://github.com/charmbracelet/gum/releases/download/v${GUM_VERSION}/gum_${GUM_VERSION}_Linux_${arch}.tar.gz"
  local tmpd; tmpd="$(mktemp -d)" || return 0
  log "gum ${GUM_VERSION} laden (optionale Terminal-UX; Fehlschlag = plain ANSI) ..."
  if ! curl -fsSL --max-time 30 -o "$tmpd/gum.tgz" "$url" 2>/dev/null; then
    log "gum-Download fehlgeschlagen — plain ANSI."; rm -rf "$tmpd"; return 0
  fi
  if ! printf '%s  %s\n' "$sha" "$tmpd/gum.tgz" | sha256sum -c --quiet - >/dev/null 2>&1; then
    warn "gum: SHA256-Mismatch (Pin ${GUM_VERSION}) — Download verworfen, plain ANSI."
    rm -rf "$tmpd"; return 0
  fi
  local bin
  if tar -xzf "$tmpd/gum.tgz" -C "$tmpd" 2>/dev/null && bin="$(find "$tmpd" -type f -name gum | head -n1)" && [ -n "$bin" ]; then
    # `|| …return 0`: als Non-Root (z. B. Hauptmenue der lifeagents-CLI) ist das Zielverzeichnis
    # nicht schreibbar — ein nacktes mkdir -p wuerde unter dem geerbten set -e den ganzen Lauf
    # killen statt best-effort auf plain ANSI zu degradieren.
    mkdir -p "$GUM_INSTALL_DIR" 2>/dev/null || { log "gum: ${GUM_INSTALL_DIR} nicht schreibbar (kein root?) — plain ANSI."; rm -rf "$tmpd"; return 0; }
    if install -m 0755 "$bin" "$GUM_INSTALL_DIR/gum" 2>/dev/null; then
      ok "gum ${GUM_VERSION} installiert (${GUM_INSTALL_DIR}/gum) — huebsche Prompts aktiv."
    else
      log "gum-Install fehlgeschlagen — plain ANSI."
    fi
  else
    log "gum-Archiv unlesbar — plain ANSI."
  fi
  rm -rf "$tmpd"
  return 0
}

# ui_section <titel> — benannter Sektions-Banner (ohne x/y-Zaehler) auf stderr (Fortschritts-Narration).
# gum: gestylter Titel; plain: cyan '--- Titel ---'.
ui_section() {
  local title="$1" gum fd=2
  if [ "${UI_QUIET:-0}" = 1 ]; then
    # Quiet: Ueberschrift aufs Terminal (fd3), Marker ins Log (Orientierung beim Lesen).
    _ui_spin_stop
    printf '\n== %s ==\n' "$title" >&2
    fd=3
  fi
  if gum="$(_ui_gum_bin)"; then
    { printf '\n'; printf '%s' "$title" | "$gum" style --bold --foreground 6 --border normal --padding "0 1" 2>/dev/null; } >&"$fd" && return 0
  fi
  printf '\n%s--- %s ---%s\n' "${_T_CYAN:-$_C_CYAN}" "$title" "${_T_RST:-$_C_RST}" >&"$fd"
}

# ui_box <titel> — Ergebnis-Box auf stdout (Body von stdin; scrollback-persistent, kopierbar —
# der eine Helfer fuer Pairing-Code / Zugangs-Recap / End-Recap). Secrets laufen via stdin-Pipe, nie ins
# argv. Im Quiet-Modus geht die Box nur aufs Terminal (fd3), nie ins Log: Boxen tragen Pairing-Code +
# generierte Passwoerter.
ui_box() {
  local title="$1" body gum fd=1
  body="$(cat)"
  if [ "${UI_QUIET:-0}" = 1 ]; then _ui_spin_stop; fd=3; fi
  if gum="$(_ui_gum_bin)"; then
    if { printf '%s\n\n%s\n' "$title" "$body" | "$gum" style --border rounded --padding "0 2" --margin "1 0" 2>/dev/null; } >&"$fd"; then
      return 0
    fi
  fi
  {
    printf '\n============================================================\n'
    printf '  %s\n' "$title"
    printf -- '------------------------------------------------------------\n'
    printf '%s\n' "$body" | sed 's/^/  /'
    printf '============================================================\n\n'
  } >&"$fd"
}

# ui_page — Anzeige-Text von stdin auf stdout; auf einem Terminal ueber den Pager des Owners (clig.dev: Pager nur
# bei interaktivem stdout; git/systemctl-Muster: $PAGER, sonst less, LESS=FRX nur wenn LESS leer -> passt der Text
# auf einen Bildschirm, wird nicht geblaettert). Pager = LIFEAGENTS_USER_PAGER (merkt lifeagents.tpl vor seinem
# eigenen PAGER=cat-Export), sonst less; leer->less, `cat`/nicht vorhanden/kein brauchbares TERM (less haengt bei
# TERM=dumb) -> direkt. LESSCHARSET=utf-8: root-Shells im LXC laufen oft mit C-Locale, less zeigte Umlaute sonst
# als <C3><A4>. Der Text wird erst komplett gelesen -> ein Fehler des Erzeugers bricht ab, bevor der Pager startet.
# `|| true`: beendet der Owner den Pager vorzeitig (q), endet der Schreiber mit SIGPIPE — unter set -e/pipefail
# kein Fehler.
ui_page() {
  local text pager
  text="$(cat)"
  pager="${LIFEAGENTS_USER_PAGER:-less}"
  if [ -t 1 ] && _ui_term_capable && [ "$pager" != "cat" ] && need_cmd "${pager%% *}"; then
    # shellcheck disable=SC2086  # $pager darf Optionen tragen (PAGER='less -S'), wie bei git/systemctl
    printf '%s\n' "$text" | LESS="${LESS:-FIRX}" LESSCHARSET="${LESSCHARSET:-utf-8}" $pager || true
    return 0
  fi
  printf '%s\n' "$text"
}

# Fragen-Buchfuehrung (vorbelegt fuer set -u in jedem Einstieg, der common.sh sourct):
# UI_ASKED=1, sobald in diesem Lauf wirklich eine Frage gestellt wurde (nur dann — oder bei der Erstinstallation —
# erscheint die Uebersicht vor dem Installieren); UI_ASKED_KEYS = die dabei gefragten Keys; UI_ABORT_MSG s. ui_abort.
# shellcheck disable=SC2034  # gelesen/geschrieben von release_inputs.sh, pkg_lifecycle.sh, provision.sh
UI_ASKED=0
UI_ABORT_MSG=''
# Reihenfolge bewusst: UI_ASKED_KEYS steht als letzte Zuweisung vor einer Leerzeile — gitleaks' generic-api-key-Regel
# las sonst „…KEYS=''" + den Namen der Folgezeile als Schluessel-Wert (Fehlalarm).
# shellcheck disable=SC2034  # s. o.
UI_ASKED_KEYS=''

# ui_input <prompt> <secret?> — ein interaktiver Wert auf stdout (leer = kein TTY/unattended/skip).
# gum: gum input [--password]; plain: read aus /dev/tty (curl|bash-sicher). secret=1 -> maskiert.
# Das eine Eingabe-Primitiv — Aufrufer sind die sanktionierten Wrapper (_prompt_validated & Co.,
# contract_lint Prompt-Gate-Guard).
# ui_abort — Strg-C in einem gum-Feld (gum faengt die Taste im Raw-Modus selbst und endet mit 130, das Skript
# bekommt kein SIGINT): den ganzen Befehl beenden statt die Eingabe als „leer = überspringen" zu werten (sonst
# entstuende still eine „schon gefragt"-Zeile). Laeuft in der $(…)-Subshell des Aufrufers -> beendet per TERM die
# Haupt-Shell ($$ = Haupt-PID auch in Subshells). Bereits beantwortete Fragen sind sofort gespeichert
# (_prompt_validated) -> ein erneuter Lauf fragt nur den Rest. UI_ABORT_MSG ersetzt den Text, wo „gespeichert" nicht
# stimmt (`lifeagents reconfigure` speichert erst nach der letzten Antwort -> „nichts geändert").
ui_abort() {
  { printf '\n%s\n' "${UI_ABORT_MSG:-Abgebrochen (Strg-C). Bisherige Antworten sind gespeichert — ein erneuter Aufruf fragt nur den Rest.}" > /dev/tty; } 2>/dev/null || true
  kill -TERM "$$" 2>/dev/null || true
  exit 130
}

ui_input() {
  local prompt="$1" secret="${2:-0}" gum val="" rc=0
  ui_interactive || return 0
  if gum="$(_ui_gum_bin)"; then
    if [ "$secret" = "1" ]; then
      val="$("$gum" input --password --prompt "$prompt" --placeholder '' --width 0 </dev/tty 2>/dev/tty)" || rc=$?
    else
      val="$("$gum" input --prompt "$prompt" --placeholder '' --width 0 </dev/tty 2>/dev/tty)" || rc=$?
    fi
    [ "$rc" -eq 130 ] && ui_abort   # Strg-C in gum = Abbruch, nicht „leer = überspringen"
    printf '%s' "$val"
    return 0
  fi
  printf '%s' "$prompt" > /dev/tty
  # `|| true`: EOF am (p)tty (z. B. Skript-Probe mit endlichem Input) darf unter dem geerbten
  # set -e nicht den ganzen Lauf killen — EOF verhaelt sich wie "leer = skip".
  if [ "$secret" = "1" ]; then
    read -rs val < /dev/tty || true; printf '\n' > /dev/tty
  else
    read -r val < /dev/tty || true
  fi
  printf '%s' "$val"
}

# ui_choose <header> <multi:0|1> [<preselect-csv>] — der interaktive Listen-Picker (Pfeiltasten/
# Leertaste). Optionen von stdin, eine je Zeile als "label<TAB>value" (ohne TAB gilt label==value).
# Rueckgabe: gewaehlte value(s) newline-separiert auf stdout; leer = kein TTY/unattended/Abbruch/
# keine Optionen — der Aufrufer faellt auf seinen Bestandspfad zurueck (derselbe Vertrag wie
# ui_input: leer + return 0, kein Exit-Code-Signal — schuetzt val=$(ui_choose ...) vor dem
# set -e-Kommandosubstitutions-Footgun). gum-Zweig: gum choose macht den TAB-Split nativ
# (--label-delimiter) — Optionen laufen als stdin-Pipe, bubbletea holt sich die Tastatur selbst von
# /dev/tty, TUI auf /dev/tty (nie stderr, eine 2>&1-Umleitung des Aufrufers darf die UI nicht
# verschlucken). Plain-Fallback: nummerierte Liste + Nummern-Eingabe (Multi = Space/Komma),
# Anzeige+read via /dev/tty wie ui_input.
# preselect-csv ist reine Komfort-Vorbelegung im gum-Zweig (--selected) und matcht gegen die
# Labels, nicht die Values (gum choose/command.go ersetzt Options bei --label-delimiter durch die
# Labels vor dem Selected-Abgleich; die Aufrufer mit Vorbelegung — Funktions-Wahl und Einstellungen in
# der Uebersicht — reichen darum kommafreie Labels); der Plain-Pfad ignoriert sie bewusst (explizite
# Nummern-Eingabe, Semantik identisch). Das Echo der Wahl (die gum-TUI loescht sich selbst) liegt
# zentral hier und zeigt die Labels (nie interne Werte wie __later__). Endet immer mit return 0.
# Werte sollen stabile, nicht-leere Tags sein (debconf Choices-C). Ein leerer Wert ist erlaubt und heisst
# „nichts gewaehlt" (= Esc-Vertrag, in beiden Zweigen gleich): gum v0.17 liest stdin mit TrimSpace ueber die
# ganze Eingabe -> eine letzte Zeile "label<TAB>" verloere ihr TAB ("invalid option format") -> der gum-Zweig
# reicht leere Werte intern als _UI_EMPTY_VALUE durch und entfernt sie danach wieder.
_UI_EMPTY_VALUE='__ui_empty__'
ui_choose() {
  local header="$1" multi="${2:-0}" pre="${3:-}" gum out="" options
  ui_interactive || return 0
  _ui_spin_stop   # ein laufender Spinner wuerde die Picker-TUI zerschiessen
  options="$(cat)"
  [ -n "$options" ] || return 0
  # Zeilen ohne TAB auf "label<TAB>value" normalisieren (label==value) — gum-Zweig und Plain-
  # Fallback sehen dieselbe kanonische Form.
  options="$(printf '%s\n' "$options" | awk -F '\t' '{ if (index($0, "\t") == 0) print $0 "\t" $0; else print $0 }')"
  if gum="$(_ui_gum_bin)"; then
    local -a args=(choose --label-delimiter "$(printf '\t')" --header "$header")
    [ "$multi" = "1" ] && args+=(--no-limit)
    [ -n "$pre" ] && args+=(--selected "$pre")
    # ESC (gum exit 1 "nothing selected") = leer (der Aufrufer faellt auf seinen Bestandspfad zurueck);
    # Strg-C (130) = Abbruch des ganzen Befehls (ui_abort), wie in jedem anderen Terminal-Programm.
    local rc=0
    out="$(printf '%s\n' "$options" \
      | awk -v e="$_UI_EMPTY_VALUE" '{ if (substr($0, index($0, "\t") + 1) == "") print $0 e; else print $0 }' \
      | "$gum" "${args[@]}" 2>/dev/tty)" || rc=$?
    [ "$rc" -eq 130 ] && ui_abort
  else
    local -a labels=() values=()
    local label value
    while IFS=$'\t' read -r label value; do
      labels+=("$label"); values+=("$value")
    done <<<"$options"
    {
      printf '%s\n' "$header"
      local i
      for i in "${!labels[@]}"; do printf '  %2d) %s\n' "$((i + 1))" "${labels[$i]}"; done
      if [ "$multi" = "1" ]; then
        printf 'Nummer(n), Space/Komma-getrennt (leer = Abbruch): '
      else
        printf 'Nummer (leer = Abbruch): '
      fi
    } > /dev/tty
    local reply="" n
    read -r reply < /dev/tty || true
    reply="${reply//,/ }"
    for n in $reply; do
      case "$n" in *[!0-9]* | '') continue ;; esac
      [ "$n" -ge 1 ] && [ "$n" -le "${#values[@]}" ] || continue
      out="${out:+$out
}${values[$((n - 1))]}"
      [ "$multi" = "1" ] || break
    done
  fi
  # Leere Werte (Platzhalter bzw. leere Plain-Werte) fallen aus der Ausgabe -> beide Zweige liefern dasselbe.
  # awk statt grep -v: grep endet bei leerem Ergebnis mit 1 (set -e in der Kommandosubstitution).
  out="$(printf '%s\n' "$out" | awk -v e="$_UI_EMPTY_VALUE" '$0 != "" && $0 != e')"
  if [ -n "$out" ]; then
    printf '[*] Auswahl: %s\n' "$(printf '%s\n' "$out" | UI_CHOOSE_OPTS="$options" awk '
      BEGIN { n = split(ENVIRON["UI_CHOOSE_OPTS"], rows, "\n")
              for (r = 1; r <= n; r++) { i = index(rows[r], "\t"); v = substr(rows[r], i + 1)
                                         if (!(v in lab)) lab[v] = substr(rows[r], 1, i - 1) } }
      { printf "%s%s", (c++ ? ", " : ""), (($0 in lab) ? lab[$0] : $0) }')" > /dev/tty
    printf '%s\n' "$out"
  fi
  return 0
}

# --- Ruhige Ausgabe: Schritte + Logdatei -----------------------------------------------------------
# Interaktiv (TTY) zeigt der Installer eine Zeile je Schritt (Spinner -> ✓/✗); die komplette
# technische Ausgabe (apt/dpkg, npm, psql, n8n-CLI, log/ok-Zeilen) landet in einer Logdatei. Bei
# einem Fehler zeigt er die letzten Log-Zeilen + den Pfad (clig.dev "print the logs on error").
# Mechanik: `exec >>log 2>&1`, fd3 = Terminal, EXIT-Trap mit Log-Ende. Non-TTY/--unattended/--verbose:
# kein Quiet -> volle Ausgabe.
# UI_QUIET=1 heisst "Log aktiv, fd3 = Terminal" und wird nur von ui_log_begin gesetzt; bewusst nicht
# exportiert (runuser/`bash doctor.sh`-Kinder duerfen den Modus nicht erben, sie haben kein fd3).
UI_QUIET=0
UI_LOG_DIR="${UI_LOG_DIR:-/var/log/lifeagents}"
UI_LOG_FILE=''
_UI_STEP_TEXT=''
_UI_SPIN_PID=''
_UI_FAILED=0

# ui_quiet_wanted <verbose:0|1> -> 0 wenn der Quiet-Modus sinnvoll ist: interaktiv, TUI-faehiges
# Terminal (TERM != dumb, sonst wird der \r-Spinner zu Zeichenmuell), stderr ist ein TTY, kein --verbose.
ui_quiet_wanted() {
  [ "${1:-0}" = 1 ] && return 1
  if ui_interactive && _ui_term_capable && [ -t 2 ]; then return 0; fi
  return 1
}

# ui_log_begin <prefix> — Quiet-Modus scharf schalten: Logdatei anlegen (0600, Verzeichnis 0700, die
# letzten 5 behalten, Symlink <prefix>.log -> neueste), fd3 = bisheriges stderr (Terminal), stdout+
# stderr -> Log, stdin </dev/null (ein versteckter Tool-Prompt kann so nicht unsichtbar haengen — alle
# eigenen Prompts lesen explizit /dev/tty). Danach EXIT-/Signal-Trap fuer Spinner-Stopp + Fehlerbild.
ui_log_begin() {
  local prefix="${1:-install}" ts old_umask
  ts="$(date +%Y%m%d-%H%M%S)"
  old_umask="$(umask)"; umask 077
  mkdir -p "$UI_LOG_DIR"; chmod 0700 "$UI_LOG_DIR" 2>/dev/null || true
  UI_LOG_FILE="$UI_LOG_DIR/${prefix}-${ts}.log"
  install -m 0600 /dev/null "$UI_LOG_FILE"
  umask "$old_umask"
  ln -sfn "$(basename "$UI_LOG_FILE")" "$UI_LOG_DIR/${prefix}.log" 2>/dev/null || true
  # shellcheck disable=SC2012  # Dateinamen sind unsere eigenen <prefix>-<ts>.log (kein Sonderzeichen)
  ls -1t "$UI_LOG_DIR/${prefix}-"*.log 2>/dev/null | tail -n +6 | xargs -r rm -f --
  # Terminal-Farben retten (fd3), Log-Farben aus (kein ANSI im Logfile).
  _T_RST="$_C_RST"; _T_CYAN="$_C_CYAN"; _T_GREEN="$_C_GREEN"; _T_YELLOW="$_C_YELLOW"; _T_RED="$_C_RED"
  _C_RST=''; _C_CYAN=''; _C_GREEN=''; _C_YELLOW=''; _C_RED=''
  exec 3>&2
  exec >>"$UI_LOG_FILE" 2>&1
  exec 0</dev/null
  UI_QUIET=1
  trap '_ui_on_exit' EXIT
  trap '_ui_on_signal' INT TERM HUP
  printf '== lifeagents %s — %s ==\n' "$prefix" "$(date -Is)"
}

# _ui_spin_stop — laufenden Spinner beenden + Zeile leeren (idempotent; nie fatal).
_ui_spin_stop() {
  if [ -n "${_UI_SPIN_PID:-}" ]; then
    kill "$_UI_SPIN_PID" 2>/dev/null || true
    wait "$_UI_SPIN_PID" 2>/dev/null || true
    _UI_SPIN_PID=''
    { printf '\r\033[2K' >&3; } 2>/dev/null || true
  fi
  return 0
}

# _ui_term_note <text> — Hinweis-Zeile aufs Terminal (Quiet), ohne den Spinner zu zerreissen: Zeile
# leeren, Hinweis drucken; der Spinner zeichnet beim naechsten Frame in der Folgezeile weiter.
_ui_term_note() {
  { printf '\r\033[2K    %s!%s %s\n' "${_T_YELLOW:-}" "${_T_RST:-}" "$*" >&3; } 2>/dev/null || true
}

# _ui_spin_loop — der Spinner selbst (laeuft als Hintergrund-Subshell von ui_step).
_ui_spin_loop() {
  trap - EXIT INT TERM HUP
  local frames=('⠋' '⠙' '⠹' '⠸' '⠼' '⠴' '⠦' '⠧' '⠇' '⠏') i=0
  while :; do
    { printf '\r\033[2K  %s%s%s %s …' "${_T_CYAN:-}" "${frames[$i]}" "${_T_RST:-}" "$_UI_STEP_TEXT" >&3; } 2>/dev/null || exit 0
    i=$(( (i + 1) % ${#frames[@]} ))
    sleep 0.1
  done
}

# ui_step <text> [stage] — einen Schritt beginnen. Quiet: Spinner-Hintergrundprozess auf fd3 (reines printf;
# gum spin kann keine Shell-Funktionen mit geteiltem Zustand ausfuehren). Sonst: Sektions-Banner
# (ui_section) — die volle Ausgabe darunter bleibt gegliedert lesbar (Substrat/CI/--verbose).
# stage = fester Schritt-Code fuer die Ergebnis-Datei (Fehler-Hilfe im Chat nennt den Schritt; Codes = Keys
# core.update.stage.<code>, gemappt in core.fn_update_report). Ohne stage bleibt der vorige Code stehen.
ui_step() {
  _ui_spin_stop
  if [ -n "${2:-}" ]; then result_set stage "$2"; fi
  _UI_STEP_TEXT="$1"
  if [ "${UI_QUIET:-0}" != 1 ]; then ui_section "$1"; return 0; fi
  printf '\n== %s ==\n' "$1"   # Marker im Log
  _ui_spin_loop &
  _UI_SPIN_PID=$!
  return 0
}

# ui_step_done [detail] — laufenden Schritt als erledigt markieren (✓ text (detail)).
ui_step_done() {
  local detail="${1:-}" text="$_UI_STEP_TEXT"
  _ui_spin_stop
  _UI_STEP_TEXT=''
  ok "${text}${detail:+ (${detail})}"
  if [ "${UI_QUIET:-0}" = 1 ]; then
    { printf '  %s✓%s %s%s\n' "${_T_GREEN:-}" "${_T_RST:-}" "$text" "${detail:+ ($detail)}" >&3; } 2>/dev/null || true
  fi
  return 0
}

# ui_step_fail [hinweis] — laufenden Schritt als gescheitert markieren: ✗ + letzte 25 Log-Zeilen +
# Log-Pfad (Quiet). Ein Paket-Fehler ist nicht fatal fuer den Lauf — der Aufrufer entscheidet.
ui_step_fail() {
  local hint="${1:-}" text="${_UI_STEP_TEXT:-Installation}"
  _ui_spin_stop
  _UI_STEP_TEXT=''
  if [ "${UI_QUIET:-0}" != 1 ]; then warn "${text} fehlgeschlagen${hint:+ — ${hint}}"; return 0; fi
  printf '[x] %s fehlgeschlagen%s\n' "$text" "${hint:+ — $hint}"
  {
    printf '  %s✗%s %s%s\n' "${_T_RED:-}" "${_T_RST:-}" "$text" "${hint:+ — $hint}"
    printf '\n    Letzte Zeilen aus dem Protokoll:\n'
    tail -n 25 "$UI_LOG_FILE" 2>/dev/null | sed 's/^/    │ /'
    printf '\n    Vollständiges Protokoll: %s\n\n' "$UI_LOG_FILE"
  } >&3 2>/dev/null || true
  _UI_FAILED=1
  return 0
}

# EXIT-Trap (nur Quiet): ein unerwarteter Abbruch (set -e/die) zeigt den gerade laufenden Schritt als
# ✗ + Log-Ende. Ersetzt im Quiet-Modus die Sichtbarkeit des ERR-Traps aus provision.sh (der nur in
# der Top-Ebene greift und ohnehin ins Log schreibt).
_ui_on_exit() {
  local rc=$?
  if [ "$rc" -ne 0 ] && [ "${_UI_FAILED:-0}" != 1 ]; then
    [ -n "${_UI_STEP_TEXT:-}" ] || _UI_STEP_TEXT='Installation'
    ui_step_fail "abgebrochen (Exit $rc)"
  else
    _ui_spin_stop
  fi
  return "$rc"
}
_ui_on_signal() {
  _ui_spin_stop
  { printf '\n  Abgebrochen. Protokoll: %s\n' "$UI_LOG_FILE" >&3; } 2>/dev/null || true
  _UI_FAILED=1
  exit 130
}

# ui_wait_key <sekunden> — eine Taste mit Timeout lesen (Warteschleifen, z. B. Pairing). Ergebnis in
# der globalen UI_KEY (nie per $(...): eine Subshell bekaeme Strg-C parallel zur Haupt-Shell).
# Rueckgabe: 0 = Taste (UI_KEY; Enter = Zeilenumbruch), 1 = Timeout/kein TTY, 2 = Strg-C.
# `-d ''`: Enter wird als Zeichen gelesen statt als leerer Timeout (Homebrew getc/wait_for_user);
# stty wird gesichert + zurueckgesetzt, Strg-C ist hier ein normales "spaeter", kein Abbruch des Laufs.
UI_KEY=''
_UI_KEY_INT=0
# shellcheck disable=SC2034  # UI_KEY liest der Aufrufer (owner_connect.sh) — Rueckgabekanal per Global
ui_wait_key() {
  local t="${1:-1}" rc=0 old_int stty_save=''
  UI_KEY=''
  if ! ui_interactive; then sleep "$t"; return 1; fi
  _ui_spin_stop
  stty_save="$(stty -g </dev/tty 2>/dev/null || true)"
  old_int="$(trap -p INT)"
  _UI_KEY_INT=0
  trap '_UI_KEY_INT=1' INT
  IFS= read -rsn1 -t "$t" -d '' UI_KEY </dev/tty || rc=$?
  if [ -n "$old_int" ]; then eval "$old_int"; else trap - INT; fi
  if [ -n "$stty_save" ]; then stty "$stty_save" </dev/tty 2>/dev/null || true; fi
  if [ "$_UI_KEY_INT" = 1 ]; then UI_KEY=''; return 2; fi
  if [ "$rc" -ne 0 ]; then UI_KEY=''; return 1; fi
  return 0
}

# --- HTTP mit Secrets: nie im argv ---------------------------------------------------------------
# curl_cfg <key> <value> -> eine curl-Config-Zeile (`key = "value"`, \ und " escaped). Fuer curl_secret.
curl_cfg() {
  local v="$2"; v="${v//\\/\\\\}"; v="${v//\"/\\\"}"
  printf '%s = "%s"\n' "$1" "$v"
}
# curl_secret [curl-args...] — curl mit der Config von stdin (`-K -`): URL mit Token, Header mit Keys
# und Request-Bodies mit Passwoertern stehen so nie in der Prozessliste (/proc/<pid>/cmdline ist fuer
# jeden lokalen Nutzer lesbar). Aufrufer: `{ curl_cfg url "…"; curl_cfg header "…"; } | curl_secret -fsS`.
curl_secret() { curl -K - "$@"; }

# --- n8n-Gesundheit ------------------------------------------------------------------------------
# wait_n8n_health [versuche] — /healthz/readiness pollen (2 s Takt, Default 60 Versuche = 2 Min). 0 = bereit.
# Readiness statt /healthz: /healthz meldet schon, wenn der Prozess lauscht; /healthz/readiness erst, wenn die
# DB verbunden und migriert ist (n8n-Doku hosting/logging-monitoring/monitoring) — nach einem Versionssprung
# laufen die Migrationen minutenlang, REST-Aufrufe davor scheitern. Ein Helfer fuer alle Warteschleifen
# (install_n8n, bootstrap_owner, deploy_workflows, pkg_teardown). URL-Fallback fuer install_n8n (laeuft vor N8N_URL).
wait_n8n_health() {
  local n="${1:-60}" url="${N8N_URL:-http://127.0.0.1:${N8N_PORT:-5678}}" _
  for _ in $(seq 1 "$n"); do
    curl -fsS --max-time 3 -o /dev/null "${url}/healthz/readiness" 2>/dev/null && return 0
    sleep 2
  done
  return 1
}

# --- Sicherungs-Verschluesselung (eine Adresse: `lifeagents backup` + Upgrade-Sicherung) -----------------------
# Schluessel = core.backup_key('backup_encryption_key') — der Installer setzt ihn out-of-band
# (bootstrap_owner _ensure_backup_secret) und ueberschreibt ihn nie. Einzige Aenderung: ein Restore mit einem
# mitgebrachten, unbekannten Schluessel (Notfallblatt) macht diesen zum aktiven; der bisherige bleibt als
# backup_encryption_key_prev_<UTC> lesbar (backup_cli.sh). Verschluesselt wird immer mit dem aktiven, entschluesselt
# mit allen (gpg_sym_decrypt_any). gpg --symmetric AES256; die Passphrase laeuft ueber fd 3 (nie argv), damit stdin
# fuer den Klartext frei bleibt (Upgrade-Sicherung streamt pg_dump direkt hinein -> kein Klartext-Dump auf der Platte).
# Der Schluessel erreicht Hilfsprogramme nur ueber stdin/fd (printf ist eingebaut -> nie in /proc/*/cmdline).
BACKUP_KEY_NAME="backup_encryption_key"
BACKUP_KEY_PREV_PREFIX="backup_encryption_key_prev_"
# Ergebnis jeder Sicherung (backup_cli.sh schreibt, doctor und der Chat-Hinweis lesen): LAST_OK, LAST_FAIL, LAST_FAIL_REASON
# (folder|nofolder|key|dump|encrypt|write), LAST_NOTIFY. Im Verbund auf dem Volume var_la. Ab BACKUP_STALE_S ohne gelungene
# Sicherung gilt sie als veraltet.
BACKUP_STATE_FILE="${BACKUP_STATE_FILE:-/var/lib/lifeagents/backup.state}"
BACKUP_STALE_S="${BACKUP_STALE_S:-172800}"   # 2 Tage
# Uhrzeit (HHMM, Haushalts-Zeitzone) der taeglichen Sicherung: Docker-Tick (update_runner.sh) und systemd-Timer (install_backup_timer.sh)
# lesen denselben Wert. BACKUP_LOCAL_DIR = Ziel im klassischen Betrieb (kein Rechner-Ordner wie im Verbund); eigener Unterordner, damit die Rotation nie die Sicherung vor einer Wiederherstellung (gleicher Dateiname, backup_cli.sh restore) im Elternordner erfasst.
BACKUP_AUTO_AT="${BACKUP_AUTO_AT:-0330}"
BACKUP_LOCAL_DIR="${BACKUP_LOCAL_DIR:-/var/backups/lifeagents/daily}"
BACKUP_HOST_KEEP="${BACKUP_HOST_KEEP:-14}"   # so viele automatische Sicherungen bleiben im Ordner (aelteste gehen zuerst)
# backup_ref_epoch -> Bezugszeit fuer "wie alt ist die Sicherung": LAST_OK, ohne gelungene Sicherung die Installation bzw. das
#   letzte Update (VERSION) — sonst gaelte eine frische Installation oder ein Bestand vor backup.state sofort als veraltet.
backup_ref_epoch() {
  local v; v="$(read_env_value "$BACKUP_STATE_FILE" LAST_OK 2>/dev/null || true)"
  case "$v" in ''|*[!0-9]*|0) v="$(stat -c %Y "$(lifeagents_version_marker)" 2>/dev/null || printf 0)" ;; esac
  printf '%s' "$v"
}
# backup_key_read [tabelle] -> Schluessel auf stdout (leer, wenn keiner gesetzt; rc!=0, wenn die Tabelle fehlt).
#   Tabelle Standard core.backup_key; upgrade_guard.sh liest auf v0.1.0-Bestand auch core.secret (vor core:V006).
#   Liest Globals: N8N_DB_NAME, DB_SUPERUSER.
backup_key_read() {
  local tab="${1:-core.backup_key}"
  case "$tab" in core.backup_key|core.secret) ;; *) return 1 ;; esac   # fester Satz -> kein SQL-Einschleusen
  pg_su_psql -v ON_ERROR_STOP=1 -X -tA -d "${N8N_DB_NAME:-n8n}" \
    -c "SELECT value FROM ${tab} WHERE key = '${BACKUP_KEY_NAME}'"
}
# gpg_sym_encrypt <key> <out> [in] — <in> fehlt oder '-' = stdin.
gpg_sym_encrypt() {
  local key="$1" out="$2" in="${3:--}"
  gpg --batch --yes --pinentry-mode loopback --passphrase-fd 3 --symmetric --cipher-algo AES256 \
    -o "$out" "$in" 3< <(printf '%s' "$key")
}
# gpg_sym_decrypt <key> <in> -> Klartext auf stdout (gpg-Meldungen verworfen; rc!=0 = falscher Schluessel/kaputt).
gpg_sym_decrypt() {
  local key="$1" in="$2"
  gpg --batch --pinentry-mode loopback --passphrase-fd 3 -d "$in" 3< <(printf '%s' "$key") 2>/dev/null
}
# backup_key_candidates [tabelle] -> alle gespeicherten Schluessel, einer je Zeile: der aktive zuerst, dann die
#   prev-Zeilen, neueste zuerst. Werte mit Leerraum fallen weg (sonst zerfiele die Zeilenliste).
backup_key_candidates() {
  local tab="${1:-core.backup_key}"
  case "$tab" in core.backup_key|core.secret) ;; *) return 1 ;; esac   # fester Satz -> kein SQL-Einschleusen
  pg_su_psql -v ON_ERROR_STOP=1 -X -tA -d "${N8N_DB_NAME:-n8n}" -c \
    "SELECT value FROM ${tab} WHERE (key = '${BACKUP_KEY_NAME}' OR starts_with(key, '${BACKUP_KEY_PREV_PREFIX}'))
       AND value !~ '[[:space:]]' AND value <> '' ORDER BY key = '${BACKUP_KEY_NAME}' DESC, key DESC"
}
# gpg_sym_decrypt_any <in> <out> [tabelle] — <in> mit jedem gespeicherten Schluessel versuchen (aktiver zuerst),
#   Klartext nach <out>. Treffer: rc 0, _BK_HIT_INDEX (0 = aktiver) und _BK_HIT_KEY gesetzt. Direkt rufen, nicht in
#   $(…), sonst kommen die Globals nicht an. Ein Fehlversuch leert eine regulaere <out>-Datei (gpg schreibt Teil-Klartext);
#   /dev/null o. Ae. bleibt unberuehrt.
_BK_HIT_INDEX=-1
_BK_HIT_KEY=''
gpg_sym_decrypt_any() {
  local in="$1" out="$2" tab="${3:-core.backup_key}" k i=0 cands=()
  _BK_HIT_INDEX=-1; _BK_HIT_KEY=''
  mapfile -t cands < <(backup_key_candidates "$tab" 2>/dev/null || true)
  for k in "${cands[@]}"; do
    if [ -n "$k" ] && gpg_sym_decrypt "$k" "$in" > "$out"; then _BK_HIT_INDEX=$i; _BK_HIT_KEY="$k"; return 0; fi
    if [ -f "$out" ]; then : > "$out"; fi
    i=$((i + 1))
  done
  return 1
}
# backup_key_normalize (stdin -> stdout) — Eingabe vom Notfallblatt: Leerraum und Bindestriche weg; reines Hex klein.
backup_key_normalize() {
  local v; v="$(tr -d '[:space:]-')"
  case "$v" in
    *[!0-9A-Fa-f]*) printf '%s' "$v" ;;
    *) printf '%s' "$v" | tr 'A-F' 'a-f' ;;
  esac
}
# backup_key_id (stdin) -> k + erste 8 Hex von SHA-256 des Schluessels. Steht auf dem Notfallblatt und im Dateinamen
#   jeder Sicherung (Diagnose "falscher Schluessel" vs. "beschaedigt", Aufraeumen nur eigener Sicherungen); 32 Bit eines
#   Hashs verraten nichts ueber einen 256-Bit-Schluessel.
backup_key_id() { printf 'k%s' "$(sha256sum | cut -c1-8)"; }
# _backup_key_check <zeilennummer> <16 hex> -> 2 Hex Pruefzeichen einer Zeile des Blatts mit vier Zeilen (die Nummer geht
#   mit ein, damit vertauschte Zeilen auffallen). Gebraucht zum Einlesen gedruckter Blaetter.
_backup_key_check() { printf '%s:%s' "$1" "$2" | sha256sum | cut -c1-2; }
# Notfallschluessel als Token: "labk1_" + 56 Zeichen Crockford-Base32 (klein) ueber 35 Bytes = 32 Schluessel-Bytes + 3 Pruef-Bytes
#   (SHA-256 von "labk1:" + Schluessel-Bytes); 280 Bit = 56 x 5, also ohne Fuellzeichen. Eine Zeile ohne Leerraum und Bindestrich,
#   damit ein Doppelklick sie ganz markiert (Vorbild GitHub-Token-Format); Crockford-Alphabet ohne i/l/o/u, gelesen wird o->0,
#   i/l->1. Nur eine Schreibweise des 64-Hex-Werts in core.backup_key: die gpg-Passphrase bleibt der Hex-Text.
#   Bytes laufen nur durch Pipes (eine bash-Variable verliert NUL-Bytes); `od -v`, sonst fasst od gleiche 16-Byte-Zeilen zu "*".
#   Format-Doku: docs/reference/provisioning.md *Backup/Restore*; feste Pruefwerte: tests/mock_runtime/cases.sh B.token-bekannt.
BACKUP_TOKEN_PREFIX=labk1
_BK_B32_RFC='A-Z2-7'
_BK_B32_CRO='0-9a-hjkmnp-tv-z'
# shellcheck disable=SC2059  # Format aus geprueftem Hex gebaut (\xNN); printf ist eingebaut -> der Schluessel erscheint nie in argv
_backup_hex_bytes() { local h i; h="$(cat)"; for ((i = 0; i < ${#h}; i += 2)); do printf "\\x${h:i:2}"; done; }
_backup_token_check() { { printf '%s:' "$BACKUP_TOKEN_PREFIX"; printf '%s' "$1" | _backup_hex_bytes; } | sha256sum | cut -c1-6; }
# backup_key_token (stdin: 64 Hex) -> Token; rc 1 bei anderem Wert.
backup_key_token() {
  local k; k="$(cat)"
  [[ "$k" =~ ^[0-9a-f]{64}$ ]] || return 1
  printf '%s_%s' "$BACKUP_TOKEN_PREFIX" \
    "$(printf '%s%s' "$k" "$(_backup_token_check "$k")" | _backup_hex_bytes | base32 -w0 | tr "$_BK_B32_RFC" "$_BK_B32_CRO")"
}
# backup_key_untoken (stdin: 56 Zeichen Rumpf, klein, Aliase schon zugeordnet) -> 64 Hex; rc 1 = Form oder Pruefsumme falsch.
backup_key_untoken() {
  local b h
  b="$(cat)"
  [[ "$b" =~ ^[0-9a-hjkmnp-tv-z]{56}$ ]] || return 1
  h="$(printf '%s' "$b" | tr "$_BK_B32_CRO" "$_BK_B32_RFC" | base32 -d 2>/dev/null | od -An -v -tx1 | tr -d ' \n')"
  [ "${#h}" -eq 70 ] && [ "${h:64:6}" = "$(_backup_token_check "${h:0:64}")" ] || return 1
  printf '%s' "${h:0:64}"
}
# Praefix tolerant gelesen (vom Papier abgetippt: LABKL-, labk1 …), aber nur als eigenes Wort mit Trenner danach: sonst passte
#   jedes "Labki…" (z. B. ein Ordnername auf dem Blatt) und verdraengte als Token-Fehler die richtige Meldung (key_foreign). Kein
#   fester Text auf dem Blatt und kein Katalog-Text darf darauf passen (Test B.blatt-nur-schluessel-*).
_BK_TOKEN_RE='(^|[^[:alnum:]])[Ll][Aa][Bb][Kk][1IiLl][_[:space:]-]'
# _backup_token_scan (stdin: Text) -> je Praefix-Fund "key:<64 hex>", "err:short" (Text endet vor 56 Zeichen: abgeschnitten
#   kopiert) oder "err:token" (fremdes Zeichen, Pruefsumme); rc 1 = kein Praefix im Text. Leerraum im Rumpf wird uebersprungen
#   (Token beim Kopieren umbrochen); die Crockford-Zuordnung gilt nur fuer die 56 Zeichen, nie fuer den ganzen Text (sonst
#   wuerde aus dem Praefix "1abk1_").
_backup_token_scan() {
  local txt rest body c i k found=1
  txt="$(LC_ALL=C sed 's/\xc2\xa0/ /g' | tr '\r' ' ')"
  while [[ "$txt" =~ $_BK_TOKEN_RE ]]; do
    found=0
    rest="${txt#*"${BASH_REMATCH[0]}"}"; body=''; i=0
    while [ "${#body}" -lt 56 ] && [ "$i" -lt "${#rest}" ]; do
      c="${rest:i:1}"; i=$((i + 1))
      case "$c" in [[:space:]]) ;; *) body="${body}${c}" ;; esac
    done
    # Nach einem Fehlversuch geht die Suche direkt hinter dem Praefix weiter: ein echtes Token gleich danach bliebe sonst im
    #   verbrauchten Rumpf stecken.
    if [ "${#body}" -lt 56 ]; then printf 'err:short\n'; txt="$rest"
    elif k="$(printf '%s' "$body" | tr '[:upper:]' '[:lower:]' | tr 'oil' '011' | backup_key_untoken)"; then printf 'key:%s\n' "$k"; txt="${rest:i}"
    else printf 'err:token\n'; txt="$rest"; fi
  done
  return "$found"
}
# backup_key_line <n> (stdin: eine abgetippte Zeile) -> 16 Hex auf stdout. Nimmt "n:"-Praefix, Leerzeichen, Bindestriche,
#   Grossbuchstaben; mit Pruefzeichen (18 Hex) wird geprueft, ohne (16 Hex) nicht. rc 1 = Pruefzeichen falsch, rc 2 = Form.
backup_key_line() {
  local n="$1" v
  v="$(sed -E 's/^[[:space:]]*[1-4][[:space:]]*://' | backup_key_normalize)"
  case "$v" in *[!0-9a-f]*|'') return 2 ;; esac
  case "${#v}" in
    16) printf '%s' "$v" ;;
    18) [ "${v:16:2}" = "$(_backup_key_check "$n" "${v:0:16}")" ] || return 1; printf '%s' "${v:0:16}" ;;
    *) return 2 ;;
  esac
}
# backup_kit_lang -> Sprache des Owners fuer feste Texte (family-Fakt language), Standard de. Immer rc 0.
backup_kit_lang() {
  local l=''
  l="$(pg_su_psql -X -tA -d "${N8N_DB_NAME:-n8n}" -c \
    "SELECT pp->>'language' FROM agent.core_contexts c, jsonb_array_elements(COALESCE(c.metadata->'facts'->'persons','[]'::jsonb)) pp WHERE c.name='family' AND pp->>'role'='owner' LIMIT 1" \
    2>/dev/null | head -n1 || true)"
  [[ "$l" =~ ^[a-z]{2}$ ]] || l=de
  printf '%s' "$l"
}
# backup_text <key-suffix> [<platzhalter> <wert>]… -> Katalog-Text core.backup.<key-suffix> in der Owner-Sprache, {platzhalter}
#   ersetzt. Alles rund um das Notfallblatt folgt der Sprache des Blatts (sonst passte "Zeile 1 vom Notfallblatt" nicht zum
#   englischen Ausdruck); die uebrige CLI bleibt deutsch. Der Ersatzwert steht in Quotes: bash 5.2 setzt sonst fuer '&' den
#   Treffer ein (patsub_replacement).
_BACKUP_LANG=''
backup_text() {
  local t
  [ -n "$_BACKUP_LANG" ] || _BACKUP_LANG="$(backup_kit_lang)"
  t="$(pkg_text core "backup.$1" "$_BACKUP_LANG")"; shift
  while [ "$#" -ge 2 ]; do t="${t//"{$1}"/"$2"}"; shift 2; done
  printf '%s' "$t"
}
# _backup_key_show (stdin: Schluessel) -> eine Zeile fuers Blatt: Token; ein Wert, der kein 64-Hex-Schluessel ist (vom Installer
#   nie erzeugt), unveraendert.
_backup_key_show() { local k; k="$(cat)"; printf '%s' "$k" | backup_key_token || printf '%s' "$k"; printf '\n'; }
# backup_kit_text -> das Notfallblatt (Klartext, erste Zeile = Titel): aktueller Schluessel als Token-Zeile mit
#   ID und Datum (seit wann er gilt, nicht Druckdatum: zwei Ausdrucke desselben Schluessels sollen gleich aussehen),
#   aeltere (prev) darunter, wo die Sicherungen liegen, wie man auf einem neuen Rechner wiederherstellt. Keine Personen-
#   oder Haushaltsnamen. rc 1 = kein Schluessel. Ausgabe nur an Kanaele ohne Log (Terminal, --file, Start-App-Pipe).
#   Die Schritte tragen "1:" … "3:": Start-Apps vor dem Ein-Feld-Fenster nehmen beim Speichern nur ein Blatt mit einer Zeile "1:" an
#   (desktop/core/src/backup.rs save_kit), und ein Update tauscht den master, nicht die App -> so lassen, solange solche Apps laufen.
backup_kit_text() {
  local keys=() k i kid folder ver since
  mapfile -t keys < <(backup_key_candidates 2>/dev/null || true)
  [ "${#keys[@]}" -gt 0 ] && [ -n "${keys[0]}" ] || return 1
  kid="$(printf '%s' "${keys[0]}" | backup_key_id)"
  since="$(pg_su_psql -X -tA -d "${N8N_DB_NAME:-n8n}" -c \
    "SELECT to_char(updated_at, 'YYYY-MM-DD') FROM core.backup_key WHERE key = '${BACKUP_KEY_NAME}'" 2>/dev/null | head -n1 || true)"
  ver="$(cat "$(lifeagents_version_marker)" 2>/dev/null | head -n1 | tr -d '[:space:]' || true)"
  [[ "$ver" =~ ^v[0-9] ]] || ver='v0.0.0'
  folder="$(read_env_value "$(lifeagents_env_file core)" BACKUP_HOST_DIR 2>/dev/null || true)"
  printf '%s\n%s\n\n%s\n%s\n\n%s\n' "$(backup_text kit.title)" "$(backup_text kit.meta id "$kid" date "${since:-?}")" \
    "$(backup_text kit.intro)" "$(backup_text kit.contains)" "$(backup_text kit.key_title)"
  printf '%s' "${keys[0]}" | _backup_key_show | sed 's/^/  /'
  printf '%s\n' "$(backup_text kit.check_hint)"
  for ((i = 1; i < ${#keys[@]}; i++)); do
    printf '\n%s\n' "$(backup_text kit.older_title id "$(printf '%s' "${keys[$i]}" | backup_key_id)")"
    printf '%s' "${keys[$i]}" | _backup_key_show | sed 's/^/  /'
  done
  if [ -n "$folder" ]; then k="$(backup_text kit.where_folder folder "$folder")"
  elif rt_is_compose; then k="$(backup_text kit.where_none)"
  else k="$(backup_text kit.where_local)"; fi
  printf '\n%s\n\n%s\n' "$k" "$(backup_text kit.restore_title)"
  # Docker-Weg: Menuepunkt der Start-App statt Terminal.
  local r2=kit.restore_2; rt_is_compose && r2=kit.restore_2_app
  printf -- '1: %s\n2: %s\n3: %s\n\n' "$(backup_text kit.restore_1 version "$ver")" "$(backup_text "$r2")" "$(backup_text kit.restore_3)"
  if rt_is_compose; then k="$(backup_text kit.again_app)"; else k="$(backup_text kit.again)"; fi
  printf '%s\n%s\n' "$(backup_text kit.guide url "$BACKUP_GUIDE_URL")" "$k"
}
BACKUP_GUIDE_URL="https://dennisbaerlin.github.io/n8n-life-agents/docs/sicherung.html"
# backup_key_parse (stdin: Text vom Notfallblatt oder die ganze Notfallblatt-Datei) -> je gefundenem Schluessel eine
#   Zeile "key:<64 hex>" und je fehlerhaftem Teil eine Zeile "err:<code>" (token = Token kaputt; line<n> = Pruefzeichen/Form
#   einer Zeile des alten Blatts; length, chars); der Aufrufer waehlt den Schluessel, der zur Sicherung passt. Erst die Tokens
#   (_backup_token_scan), dann das alte Format. Steht ein Token im Text, liest der alte Weg nur reine Blatt-Zeilen ("n:" + Hex)
#   und nur deren Schluessel: die Schritte "1: …" des neuen Blatts sind kein Block, ein leeres "2: " aus der Start-App kein Fehler.
backup_key_parse() {
  local txt tok old
  txt="$(cat)"
  tok="$(printf '%s\n' "$txt" | _backup_token_scan | sed 's/^err:short$/err:token/' || true)"
  if [ -n "$tok" ]; then
    old="$(printf '%s\n' "$txt" | grep -E '^[[:space:]]*[1-4][[:space:]]*:[[:space:]0-9A-Fa-f-]*[0-9A-Fa-f][[:space:]0-9A-Fa-f-]*$' || true)"
    [ -z "$old" ] || old="$(printf '%s\n' "$old" | _backup_key_parse_old | grep '^key:' || true)"
    printf '%s\n' "$tok"; [ -z "$old" ] || printf '%s\n' "$old"
    return 0
  fi
  printf '%s' "$txt" | _backup_key_parse_old
}
# _backup_key_parse_old (stdin: Text) -> wie backup_key_parse, nur das alte Blatt: Zeilen "1:" … "4:" bilden je einen Block
#   (die Datei traegt den aktuellen und aeltere Schluessel); ohne solche Zeilen zaehlt der ganze Text: 64 Hex = Schluessel
#   ohne Pruefung, 72 Hex = 4 Zeilen mit Pruefzeichen. Die vier Zeilen samt "2:" … "4:" hintereinander in einer Zeile (das
#   eine Eingabefeld der Start-App) werden vorher wieder in Zeilen geteilt.
_backup_key_parse_old() {
  local txt line n acc='' want=1 rc d all out='' i re='^[[:space:]]*([1-4])[[:space:]]*:'
  txt="$(sed -E 's/[[:space:]]+([2-4])[[:space:]]*:/\n\1:/g')"
  if printf '%s\n' "$txt" | grep -qE '^[[:space:]]*[1-4][[:space:]]*:'; then
    while IFS= read -r line; do
      [[ "$line" =~ $re ]] || continue
      n="${BASH_REMATCH[1]}"
      if [ "$n" != "$want" ]; then
        [ "$want" -le 1 ] || out="${out}err:line${want}"$'\n'   # Block brach ab (Zeile fehlt); 0 = schon gemeldet
        acc=''; want=1
        [ "$n" = 1 ] || continue
      fi
      rc=0; d="$(printf '%s' "$line" | backup_key_line "$n")" || rc=$?
      if [ "$rc" -ne 0 ]; then out="${out}err:line${n}"$'\n'; acc=''; want=0; continue; fi
      acc="${acc}${d}"; want=$((n + 1))
      if [ "$n" = 4 ]; then out="${out}key:${acc}"$'\n'; acc=''; want=1; fi
    done <<<"$txt"
    [ "$want" = 1 ] || [ "$want" = 0 ] || out="${out}err:line${want}"$'\n'
    [ -n "$out" ] || out=$'err:length\n'
    printf '%s' "$out"
    return 0
  fi
  all="$(printf '%s' "$txt" | backup_key_normalize)"
  case "$all" in *[!0-9a-f]*|'') printf 'err:chars\n'; return 0 ;; esac
  case "${#all}" in
    64) printf 'key:%s\n' "$all" ;;
    72)
      acc=''
      for i in 1 2 3 4; do
        d="${all:$(( (i - 1) * 18 )):18}"
        [ "${d:16:2}" = "$(_backup_key_check "$i" "${d:0:16}")" ] || { printf 'err:line%s\n' "$i"; return 0; }
        acc="${acc}${d:0:16}"
      done
      printf 'key:%s\n' "$acc" ;;
    *) printf 'err:length\n' ;;
  esac
}
# n8n_api_curl <api-key> <url> [curl-args...] — REST-Call gegen n8n mit X-N8N-API-KEY im curl-Config-
# Kanal (stdin) statt im argv (nie `curl … -H "X-N8N-API-KEY: $KEY"`).
n8n_api_curl() {
  local key="$1" url="$2"; shift 2
  { curl_cfg url "$url"; curl_cfg header "X-N8N-API-KEY: ${key}"; } | curl_secret "$@"
}
# _owner_chat_id_db — Owner-chat_id nur aus der DB (family-Facts role=owner.telegram_user_id; leer =
#   noch nicht gepairt). Das Pairing-Warten (owner_connect.sh) braucht genau dieses Praedikat ohne den
#   OWNER_CHAT_ID-Env-Fallback — ein gesetzter Env-Wert (Substrat/Dev) taeuschte sonst sofort Erfolg vor.
_owner_chat_id_db() {
  local v=''
  if need_su_tools && [ -n "${N8N_DB_NAME:-}" ]; then
    v="$(pg_su_psql -tA -X -v ON_ERROR_STOP=1 -d "$N8N_DB_NAME" -c \
      "SELECT pp->>'telegram_user_id' FROM agent.core_contexts c, jsonb_array_elements(COALESCE(c.metadata->'facts'->'persons','[]'::jsonb)) pp WHERE c.name='family' AND pp->>'role'='owner' AND jsonb_typeof(pp->'telegram_user_id') <> 'null' LIMIT 1;" \
      2>/dev/null | head -n1 || true)"
  fi
  # Nur reine Ziffern (Telegram-uid): der Wert landet in einem root-sed-Ausdruck (deploy_workflows) — ein anderer
  # DB-Inhalt wird verworfen statt ausgefuehrt.
  if [ -n "$v" ] && ! printf '%s' "$v" | grep -qE '^[0-9]+$'; then
    warn "Owner-chat_id in der DB ist keine Zahl — ignoriert (family-Facts pruefen)."
    v=''
  fi
  printf '%s' "$v"
}

# _wf_live_pages <query> <jq-filter> — GET /workflows?<query> ueber alle Seiten (limit <= 250, nextCursor), jede Seite
#   durch <jq-filter> (auf das Seiten-Objekt). rc1 bei jedem Fehler. _WF_KEY/_WF_URL/_WF_MAXTIME: anderer Schluessel, Adresse, Zeitgrenze.
_wf_live_pages() {
  local query="$1" filter="$2" cursor='' page
  while :; do
    page="$(n8n_api_curl "${_WF_KEY:-$N8N_API_KEY}" "${_WF_URL:-$N8N_URL}/api/v1/workflows?${query}&limit=250${cursor:+&cursor=$cursor}" -fsS ${_WF_MAXTIME:+--max-time "$_WF_MAXTIME"} 2>/dev/null)" || return 1
    printf '%s' "$page" | jq -r "$filter" 2>/dev/null || return 1
    cursor="$(printf '%s' "$page" | jq -r '.nextCursor // empty | @uri' 2>/dev/null)" || return 1
    [ -n "$cursor" ] || return 0
  done
}

# owner_chat_placeholder_count -> Anzahl der Telegram-Knoten, die noch die Platzhalter-chat_id 0 tragen (Entwurf und
#   veroeffentlichte Fassung: ein gescheiterter Publish laesst die aktive stehen); rc1 = n8n-API nicht lesbar. Die eine
#   Pruefung fuer Pairing-Abschluss und doctor. Braucht N8N_API_KEY + N8N_URL.
owner_chat_placeholder_count() {
  local rows
  # shellcheck disable=SC2016  # $w ist eine jq-Variable
  rows="$(_wf_live_pages 'excludePinnedData=true' '.data[] | .id as $w | ((.nodes // []) + (.activeVersion.nodes // []))[]
    | select(.type == "n8n-nodes-base.telegram" and ((.parameters.chatId // "") | tostring) == "0") | "\($w)\t\(.name)"')" || return 1
  if [ -z "$rows" ]; then echo 0; else printf '%s\n' "$rows" | sort -u | wc -l; fi
}

# n8n_set_published <publish|unpublish> <id> [curl-args...] — der Veroeffentlichen-/Abmelden-Aufruf (Public API seit
#   n8n 2.33; /activate + /deactivate sind veraltet und fallen mit n8n 3 weg). Body {} + Content-Type sind Pflicht
#   (sonst 415). Fehler-/Ausgabe-Modus (-fsS -o … -w …) waehlt der Aufrufer.
n8n_set_published() {
  local action="$1" id="$2"; shift 2
  n8n_api_curl "$N8N_API_KEY" "$N8N_URL/api/v1/workflows/$id/$action" -X POST \
    -H 'Content-Type: application/json' --data '{}' "$@"
}
# n8n_delete_workflow <id> — REST-DELETE eines Workflows; 0 = geloescht oder schon weg (404), 1 = Fehler
# (Netz/Auth/5xx). Der HTTP-Code wird ausgewertet (-fsS allein machte 404 und einen Auth-Fehler ununter-
# scheidbar). Geteilt von pkg_teardown (Paket-Uninstall) und deploy_workflows (retire_workflows).
n8n_delete_workflow() {
  local code body i
  # Seit n8n 2.4x lehnt DELETE einen veroeffentlichten Workflow ab (409 "Unpublish it before deleting")
  # -> erst unpublish (meldet im n8n-Prozess auch den Ausloeser ab); best effort: schon
  # unveroeffentlicht/weg (404) ist kein Fehler, das DELETE danach entscheidet.
  n8n_set_published unpublish "$1" -sS -o /dev/null 2>/dev/null || true
  # unpublish antwortet 200, bevor die Abmeldung fertig ist -> DELETE kurz danach = 409 "Workflow is still
  # being unpublished. Please try again in a few moments." (zufaellig je Workflow) -> 409 bis ~30 s
  # wiederholen; jeder andere Code entscheidet sofort.
  body="$(mktemp)"
  for i in $(seq 1 30); do
    code="$(n8n_api_curl "$N8N_API_KEY" "$N8N_URL/api/v1/workflows/$1" -sS -o "$body" -w '%{http_code}' -X DELETE 2>/dev/null || true)"
    [ "$code" = 409 ] && [ "$i" -lt 30 ] || break
    sleep 1
  done
  case "$code" in 200|204|404) rm -f "$body"; return 0 ;; esac
  warn "Workflow $1: DELETE HTTP ${code:-?} $(head -c 200 "$body" 2>/dev/null)"
  rm -f "$body"
  return 1
}
# n8n_list_credentials — alle n8n-Credentials als 'id<TAB>name<TAB>type'-Zeilen (cursor-paginiert); rc 1 bei
# GET-Fehler (der Aufrufer entscheidet: warn+skip bzw. fail-closed). Eine Paginierung fuer pkg_teardown (Uninstall),
# deploy_workflows (retire_credentials) und inject_credentials::_list_existing_creds (wandelt nur in JSON).
n8n_list_credentials() {
  local url="$N8N_URL/api/v1/credentials?limit=250" resp cursor
  while :; do
    resp="$(n8n_api_curl "$N8N_API_KEY" "$url" -fsS -H 'accept: application/json' 2>/dev/null)" || return 1
    jq -r '(.data // [])[] | [.id, .name, .type] | @tsv' <<<"$resp" 2>/dev/null || true
    cursor="$(jq -r '.nextCursor // empty' <<<"$resp" 2>/dev/null || true)"
    [ -n "$cursor" ] || break
    url="$N8N_URL/api/v1/credentials?limit=250&cursor=$cursor"
  done
}
# n8n_delete_credential <id> — REST-DELETE einer Credential; 0 = geloescht oder schon weg (404), 1 = Fehler
# (Muster n8n_delete_workflow).
n8n_delete_credential() {
  local code
  code="$(n8n_api_curl "$N8N_API_KEY" "$N8N_URL/api/v1/credentials/$1" -sS -o /dev/null -w '%{http_code}' -X DELETE 2>/dev/null || true)"
  case "$code" in 200|204|404) return 0 ;; *) return 1 ;; esac
}
# tg_api_curl <bot-token> <methode> [curl-args...] — Telegram-Bot-API-Call; der Token steckt in der URL
# und geht darum ebenfalls nur ueber den Config-Kanal. LIFEAGENTS_TELEGRAM_API (nur Test-Substrat:
# scripts/dev/bot_menu_test.ps1 zeigt ihn auf den Mock-Telegram im selben Container) ersetzt die Basis-URL;
# Default = die echte Bot-API.
tg_api_curl() {
  local token="$1" method="$2"; shift 2
  curl_cfg url "${LIFEAGENTS_TELEGRAM_API:-https://api.telegram.org}/bot${token}/${method}" | curl_secret "$@"
}

# _ingress_uuid <key> <seed> -> UUID (Version-4-Form), deterministisch je Instanz aus sha256(key:seed). Fuer die
#   telegramTrigger-ids (s. deploy_workflows): stabil ueber Deploys (Fingerprint/Only-changed), aber ohne den
#   Instanz-Schluessel nicht aus dem oeffentlichen Repo ableitbar. printf ist ein Builtin -> der Schluessel steht in
#   keiner Prozess-Argumentliste.
_ingress_uuid() {
  local h; h="$(printf '%s:%s' "$1" "$2" | sha256sum | cut -c1-32)"
  printf '%s-%s-4%s-%x%s-%s' "${h:0:8}" "${h:8:4}" "${h:13:3}" $(( (16#${h:16:1} & 3) | 8 )) "${h:17:3}" "${h:20:12}"
}

# _app_path -> Pfad der Mini-App „Übersicht“ unter /webhook/ (docs/package-contract.md §3.12), je Instanz aus
#   INGRESS_ID_KEY abgeleitet wie die Telegram-Eingangs-ids: das Repo nennt nur den Platzhalter __APP_PATH__, die echte
#   Adresse kennt nur diese Instanz (Verteidigung in der Tiefe; den Zugriff schuetzt die initData-Pruefung in der DB).
#   Leer, wenn der Schluessel fehlt. Eine Adresse fuer den Workflow-Patch und den Menue-Knopf.
_app_path() {
  local k; k="$(read_env_value "${N8N_OWNER_ENV_FILE:-/etc/lifeagents/core.env}" INGRESS_ID_KEY || true)"
  [ -n "$k" ] || return 0
  printf 'app-%s' "$(_ingress_uuid "$k" app_path)"
}

# --- Paket-Baum + Textkatalog (docs/package-contract.md §3.11) ----------------------------------------------
# _pkg_dir -> Paket-Quelle: der gespiegelte Runtime-Baum (`/usr/local/lib/lifeagents/packages/<pkg>/…`) bzw. im
# Dev der Repo-Baum (immer ein lokaler Baum).
_pkg_dir() {
  if [ -n "${LIFEAGENTS_LIB:-}" ] && [ -d "${LIFEAGENTS_LIB}/packages" ]; then
    printf '%s' "${LIFEAGENTS_LIB}/packages"
  elif [ -n "${REPO_ROOT:-}" ] && [ -d "${REPO_ROOT}/packages" ]; then
    printf '%s' "${REPO_ROOT}/packages"
  else
    printf '%s' "${LIFEAGENTS_LIB:-/usr/local/lib/lifeagents}/packages"
  fi
}
# thinking_workflow_id -> Workflow-ID der "Bot denkt nach"-Schleife (core.sub_show_thinking, stabile ID im Dateinamen), leer ohne
#   Baum. Zaehlt beim Abwarten laufender Ausfuehrungen nie mit: sie laeuft rein kosmetisch Minuten lang, auch waehrend einer offenen
#   Karte, ein Abbruch schadet nicht (upgrade_guard.sh _upg_drain, retire_cli.sh).
thinking_workflow_id() {
  local f
  for f in "$(_pkg_dir)"/core/workflows/*-core.sub_show_thinking.json; do
    [ -e "$f" ] && basename "$f" '-core.sub_show_thinking.json'
  done
  return 0
}
# pkg_text <pkg> <key-suffix> [<lang>] -> Text des Katalog-Keys <pkg>.<key-suffix> aus packages/<pkg>/locales/<lang>.json
#   (Default de = Sprache der Konsole/des Installers; fehlt der Key -> en -> leer). Die Dateien sind die Wahrheit (der
#   Seed spiegelt sie nach core.ui_texts); der Host liest sie direkt wie die Manifeste — auch ohne DB. Immer rc 0.
pkg_text() {
  local pkg="$1" key="$1.$2" lang="${3:-de}" l f v
  command -v jq >/dev/null 2>&1 || return 0
  for l in "$lang" en; do
    f="$(_pkg_dir)/$pkg/locales/$l.json"
    [ -r "$f" ] || continue
    v="$(jq -r --arg k "$key" '.[$k] // empty' "$f" 2>/dev/null || true)"
    [ -n "$v" ] && { printf '%s' "$v"; return 0; }
  done
  return 0
}
# pkg_display_name <pkg> [<lang>] -> Anzeigename (<pkg>.package.name), Fallback die Paket-id. Immer rc 0.
pkg_display_name() {
  local n; n="$(pkg_text "$1" package.name "${2:-de}")"
  printf '%s' "${n:-$1}"
}

# --- Owner per Telegram erreichen (best-effort; Backup-Off-Site + "Update wartet") -----------------
# owner_tg_token -> Bot-Token auf stdout (Prozess-Env, sonst core.env), leer = keins. Immer rc 0 (set -e-sicher in $(…)).
owner_tg_token() {
  local t="${TELEGRAM_BOT_TOKEN:-}"
  [ -n "$t" ] || t="$(read_env_value "$(lifeagents_env_file core)" TELEGRAM_BOT_TOKEN 2>/dev/null || true)"
  printf '%s' "$t"
  return 0
}
# owner_tg_chat_id -> die gepairte Owner-chat_id auf stdout, leer = unbekannt/ungepairt. Braucht _resolve_owner_chat_id
#   (deploy_workflows.sh) + N8N_DB_NAME. Immer rc 0.
owner_tg_chat_id() {
  local c=''
  if declare -F _resolve_owner_chat_id >/dev/null; then c="$(_resolve_owner_chat_id 2>/dev/null || true)"; fi
  case "$c" in '' | 0 | *[!0-9]*) c='' ;; esac
  printf '%s' "$c"
  return 0
}
# notify_owner_telegram <text> — Klartext (ohne parse_mode, kein Escaping noetig) an den gepairten Owner. 0 = gesendet,
#   1 = nicht moeglich (kein curl/Token, Owner ungepairt, Netz). Token nie im argv (tg_api_curl). Aufrufer: `|| true`.
notify_owner_telegram() {
  local token chat
  need_cmd curl || return 1
  token="$(owner_tg_token)"; chat="$(owner_tg_chat_id)"
  [ -n "$token" ] && [ -n "$chat" ] || return 1
  tg_api_curl "$token" sendMessage -fsS --max-time 20 -o /dev/null \
    --data-urlencode "chat_id=${chat}" --data-urlencode "text=$1" >/dev/null 2>&1
}

# note <text> — erwartbarer Hinweis (bewusst uebersprungener Schluessel, noch nicht gepairter Owner):
# ohne Quiet wie warn; im Quiet-Modus nur ins Log — der End-Recap fasst diese Faelle zusammen, statt
# dass sie den ruhigen Lauf zwischen den ✓-Zeilen unterbrechen.
note() {
  if [ "${UI_QUIET:-0}" = 1 ]; then log "$*"; else warn "$*"; fi
  return 0
}

# ui_step_bad <hinweis> — Schritt ohne Erfolg beenden, aber ohne Log-Auszug (erwartbarer Zustand wie
# "Domain noch nicht erreichbar" — kein Programmfehler): ✗ text — hinweis.
ui_step_bad() {
  local hint="${1:-}" text="$_UI_STEP_TEXT"
  _ui_spin_stop
  _UI_STEP_TEXT=''
  if [ "${UI_QUIET:-0}" != 1 ]; then warn "${text}${hint:+ — ${hint}}"; return 0; fi
  log "${text}${hint:+ — ${hint}}"
  { printf '  %s✗%s %s%s\n' "${_T_RED:-}" "${_T_RST:-}" "$text" "${hint:+ — $hint}" >&3; } 2>/dev/null || true
  return 0
}

# ui_fd — die Ziel-fd fuer eigene Terminal-Ausgaben (3 im Quiet-Modus, sonst 2/stderr).
ui_fd() { if [ "${UI_QUIET:-0}" = 1 ]; then printf '3'; else printf '2'; fi; }

# --- Erreichbarkeit (geteilt von doctor.sh + owner_connect.sh) ------------------------------------
# https_code <domain> -> HTTP-Status von https://<domain>/ (000 = keine TLS-Verbindung). Jede Antwort
# (auch 404 = gesunder webhook-only-Zustand) heisst "TLS-Endpunkt + Reverse Proxy antworten".
https_code() {
  # curl schreibt bei Verbindungsfehler selbst '000' (-w) und endet != 0 -> ein `|| printf 000` ergaebe '000000'.
  local code; code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 8 "https://$1/" 2>/dev/null)" || true
  printf '%s' "${code:-000}"
}

# --- Internet-Adresse (Domain): eine Regel fuer alle Eingabewege ----------------------------------------------------
# normalize_domain <eingabe> -> die Adresse, wie Installer, core.env und n8n sie fuehren: Rand-Leerzeichen, Gross-
#   schreibung, http(s)://, Pfad/Query/Fragment, Schluss-Slash, :443 und Schluss-Punkt weg (eingefuegt wird oft die
#   ganze URL aus dem Browser). Ein anderer Port bleibt stehen -> domain_problem meldet ihn. Ein Leerzeichen innen
#   bleibt stehen (ungueltig, kein stilles Zusammenziehen).
normalize_domain() {
  local d="$1"
  d="${d#"${d%%[![:space:]]*}"}"; d="${d%"${d##*[![:space:]]}"}"
  d="${d,,}"
  d="${d#http://}"; d="${d#https://}"
  d="${d%%/*}"; d="${d%%\?*}"; d="${d%%#*}"
  d="${d%:443}"; d="${d%.}"
  printf '%s' "$d"
}

# domain_problem <domain> -> leer = gueltig, sonst der Grund im Klartext (eine Quelle fuer _validate_domain, die Meldung
#   im Prompt und den Abbruch bei vorgegebener DOMAIN). Erwartet einen normalisierten Wert. Immer rc 0.
domain_problem() {
  case "$1" in
    *:*) printf 'Port %s wird nicht unterstützt — die Adresse muss über Port 443 (HTTPS) erreichbar sein; bitte ohne Port eintragen (z. B. bot.example.org)' "${1##*:}"; return 0 ;;
  esac
  printf '%s' "$1" | grep -qiE '^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$' \
    || printf 'kein gültiger Name (erwartet z. B. bot.example.org)'
  return 0
}

# is_router_myfritz_name <domain> -> 0, wenn das die MyFRITZ!-Adresse der FritzBox selbst ist (<kennung>.myfritz.net);
#   die Adresse einer MyFRITZ!-Freigabe fuer ein Geraet hat ein Label mehr (<geraet>.<kennung>.myfritz.net). Ohne Netz:
#   erkennt die IPv6-Falle (AAAA = die Box) auch, wenn der Server selbst keinen IPv6-Weg hat.
is_router_myfritz_name() { printf '%s' "$1" | grep -qiE '^[^.]+\.myfritz\.net$'; }

# --- Erreichbarkeit fuer Handy und Laptop (geteilt von doctor.sh + owner_connect.sh) ------------------------------
# Telegram stellt nur ueber IPv4 zu; Handy und Laptop oeffnen Seiten unter der Domain direkt und nehmen oft IPv6. Ein
# falscher AAAA-Eintrag (MyFRITZ!-Adresse der Box = die Box selbst) faellt deshalb im Chat nie auf. Gemessen wird das
# Ergebnis, nicht die IP (der Proxy kann auf einem anderen Rechner laufen): je Adressfamilie dieselbe Anfrage ueber
# die Domain (--resolve auf die DNS-Adresse) und direkt an dieses n8n, Status + Body muessen gleich sein. Nie
# blockierend (keine harte Sperre).

# dns_first_addr <host> <4|6> -> erste Adresse der Familie aus dem DNS, an /etc/hosts VORBEI (node/c-ares): der Pin aus
#   hitl_chat_reachable zeigt die Domain auf dem Server auf den Proxy und verdeckte sonst genau den Weg der Geraete.
dns_first_addr() {
  need_cmd node || return 0
  node -e 'require("dns").promises["resolve"+process.argv[2]](process.argv[1]).then(a=>{if(a.length)console.log(a[0])},()=>{})' \
    "$1" "$2" 2>/dev/null || true
}

# url_host <url> / url_port <url> -> Host bzw. Port von scheme://host[:port]/… (Port: der angegebene, sonst https 443,
#   http 80). Eine Stelle fuer alle Probes (--resolve braucht beides).
url_host() { local h="${1#*://}"; h="${h%%/*}"; printf '%s' "${h%%:*}"; }
url_port() {
  local h="${1#*://}"; h="${h%%/*}"
  case "$h" in *:*) printf '%s' "${h##*:}" ;; *) case "$1" in https://*) printf 443 ;; *) printf 80 ;; esac ;; esac
}

# http_fp <url> [curl-args...] -> "<status>|<sha256 des Body>|<1 = FRITZ!Box-Seite, sonst 0>|<curl-rc>" — der eine
#   Fingerabdruck fuer „ist die Anfrage bei diesem n8n gelandet?“ (Geraete-Check, Bestaetigungs-Route): dieselbe Anfrage
#   direkt an n8n und ueber die Domain, die ersten beiden Felder muessen gleich sein. Die URL geht nur ueber die
#   curl-Config auf stdin, nie ins argv (der App-Pfad ist je Instanz geheim, provisioning/CLAUDE.md).
http_fp() {
  local url="$1" out rc=0 code body; shift
  out="$(curl_cfg url "$url" | curl_secret -sS --connect-timeout 3 --max-time 8 -w '\n%{http_code}' "$@" 2>/dev/null)" || rc=$?
  code="${out##*$'\n'}"; body="${out%$'\n'*}"
  printf '%s|%s|%s|%s' "${code:-000}" "$(printf '%s' "$body" | sha256sum | cut -d' ' -f1)" \
    "$(case "$body" in *'FRITZ!Box'*) echo 1 ;; *) echo 0 ;; esac)" "$rc"
}

# reach_probe_ip <base> <path> <ip> -> ok | fritz | cert | down | other:<status> | nolocal. <base> = http(s)://host[:port]
#   (Port aus dem Schema, sonst der angegebene), <path> beginnt mit /. Vergleich mit derselben Anfrage an dieses n8n
#   (${N8N_URL}, sonst 127.0.0.1:N8N_PORT). cert nur bei curl-rc 60 (falscher Name, abgelaufen und selbstsigniert enden
#   alle so; 51 gibt es seit curl 7.62 nicht mehr). nolocal = das lokale n8n antwortet selbst nicht (kein Befund).
reach_probe_ip() {
  local base="${1%/}" path="$2" ip="$3" host port ref res
  host="$(url_host "$base")"; port="$(url_port "$base")"
  case "$ip" in *:*) ip="[${ip}]" ;; esac
  ref="$(http_fp "${N8N_URL:-http://127.0.0.1:${N8N_PORT:-5678}}${path}")"
  case "$ref" in 000\|*) printf 'nolocal'; return 0 ;; esac
  res="$(http_fp "${base}${path}" --resolve "${host}:${port}:${ip}")"
  if [ "${res%|*|*}" = "${ref%|*|*}" ]; then printf 'ok'
  elif [ "${res##*|}" = 60 ]; then printf 'cert'
  else
    case "$res" in
      *\|1\|*) printf 'fritz' ;;
      000\|*)  printf 'down' ;;
      *)       printf 'other:%s' "${res%%|*}" ;;
    esac
  fi
  return 0
}

# reach_family <base> <path> <4|6> -> nodns | noaddr | noroute | <reach_probe_ip-Ergebnis>. nodns = node fehlt fuer die
#   DNS-Abfrage am Pin vorbei; noroute = der Server hat keinen IPv6-Weg (dann ist IPv6 von hier nicht pruefbar).
reach_family() {
  local base="${1%/}" path="$2" fam="$3" host addr
  need_cmd node || { printf 'nodns'; return 0; }
  host="$(url_host "$base")"
  addr="$(dns_first_addr "$host" "$fam")"
  [ -n "$addr" ] || { printf 'noaddr'; return 0; }
  if [ "$fam" = 6 ] && [ -z "$(ip -6 route show default 2>/dev/null || true)" ]; then printf 'noroute'; return 0; fi
  reach_probe_ip "$base" "$path" "$addr"
}

# Die Handgriffe (eine Quelle fuer doctor + Installer; Schritt fuer Schritt: Doku-Seite „FritzBox einrichten“).
REACH_HINT_FRITZ='Die Adresse zeigt über IPv6 auf die FRITZ!Box selbst — Handy und Laptop öffnen dann zufällig eine FritzBox-Seite statt deines Servers. Abhilfe: beim Rechner mit dem Reverse Proxy eine MyFRITZ!-Freigabe „HTTPS-Server“ anlegen (Internet → Freigaben → Portfreigaben → Stift beim Gerät → Neue Freigabe → MyFRITZ!-Freigabe) und dessen eigene MyFRITZ!-Adresse (<gerät>.<kennung>.myfritz.net) als Internet-Adresse nehmen: lifeagents reconfigure core. Schritt für Schritt: Doku „FritzBox einrichten“.'
REACH_HINT_CERT='Das Zertifikat passt nicht zur Adresse oder ist ungültig — der Reverse Proxy braucht ein gültiges Zertifikat für genau diesen Namen (Caddy holt es selbst; dafür muss Port 80 freigegeben bleiben).'
REACH_HINT_V6='Über IPv6 antwortet unter dieser Adresse nicht dein Reverse Proxy — der IPv6-Eintrag (AAAA) der Adresse muss auf den Proxy-Rechner zeigen oder ganz fehlen (FritzBox: Doku „FritzBox einrichten“).'
REACH_HINT_V4='Über IPv4 antwortet unter dieser Adresse nicht dein Reverse Proxy — DNS-Eintrag (A) und die Weiterleitung von Port 443 auf den Proxy-Rechner prüfen.'

# reach_assess <r4> <r6> <telegram_ok 0|1> <host> — Ergebnis je Familie (reach_family) in Zeilen + einen Handgriff
#   uebersetzen. Setzt REACH_LINES ("ok|bad|info<TAB>Text" je Zeile), REACH_HINT (leer = nichts zu tun) und REACH_BAD (0/1).
#   Regeln: das Zertifikat zaehlt aus IPv4 (rc 60 nur ueber IPv6 = IPv6 landet woanders); IPv4 scheitert vom Server aus
#   (auch mit rc 60: dann antwortet z. B. die Router-Oberflaeche mit eigenem Zertifikat), obwohl Telegram an genau diese
#   Adresse zustellt (telegram_ok = tg_webhook_delivers, Telegram verlangt ein gueltiges Zertifikat) = Hairpin-NAT
#   (neutral); Server ohne IPv6 + Box-Name = die Falle trotzdem. Prioritaet des Handgriffs: FritzBox > Zertifikat > IPv6 > IPv4.
# shellcheck disable=SC2034  # REACH_* lesen die Aufrufer (doctor.sh _doctor_app_check, owner_connect.sh _oc_device_check)
REACH_LINES=''; REACH_HINT=''; REACH_BAD=0
# shellcheck disable=SC2034  # s. o.
reach_assess() {
  local r4="$1" r6="$2" tg="$3" host="$4" l4 l6 h=''
  REACH_BAD=0
  case "$r4" in
    ok)      l4="ok	Über IPv4 antwortet dein Reverse Proxy" ;;
    noaddr)  l4="bad	Die Adresse hat keine IPv4 (A-Eintrag fehlt)"; h="$REACH_HINT_V4" ;;
    nodns|nolocal) l4="info	Über IPv4 hier nicht prüfbar" ;;
    *)
      if [ "$tg" = 1 ]; then l4="info	Über IPv4 vom Server aus nicht prüfbar (Heimnetz-Umweg des Routers) — Telegram kommt an, das genügt"
      elif [ "$r4" = cert ]; then l4="bad	Zertifikat ungültig"; h="$REACH_HINT_CERT"
      else l4="bad	Über IPv4 antwortet nicht dein Reverse Proxy"; h="$REACH_HINT_V4"; fi ;;
  esac
  case "$r6" in
    ok)      l6="ok	Über IPv6 antwortet dein Reverse Proxy" ;;
    noaddr)  l6="ok	Kein IPv6-Eintrag (in Ordnung: alle Geräte nehmen IPv4)" ;;
    fritz)   l6="bad	Über IPv6 antwortet die FRITZ!Box statt deines Servers"; h="$REACH_HINT_FRITZ" ;;
    noroute)
      if is_router_myfritz_name "$host"; then l6="bad	Die Adresse ist die MyFRITZ!-Adresse der FRITZ!Box selbst (über IPv6 landen Geräte bei der Box)"; h="$REACH_HINT_FRITZ"
      else l6="info	Über IPv6 nicht prüfbar (dieser Server hat keinen IPv6-Weg)"; fi ;;
    nodns|nolocal) l6="info	Über IPv6 hier nicht prüfbar" ;;
    *)
      l6="bad	Über IPv6 antwortet nicht dein Reverse Proxy"
      case "$h" in "$REACH_HINT_FRITZ"|"$REACH_HINT_CERT") : ;; *) h="$REACH_HINT_V6" ;; esac ;;
  esac
  REACH_LINES="${l4}"$'\n'"${l6}"
  REACH_HINT="$h"
  case "$l4" in bad*) REACH_BAD=1 ;; esac
  case "$l6" in bad*) REACH_BAD=1 ;; esac
  return 0
}

# tg_webhook_points_to <getWebhookInfo-JSON> <domain> -> 0, wenn Telegram eine gueltige Antwort gibt und der Webhook auf
#   https://<domain>/ zeigt (nur die Adresse, ohne Stau-Regel). Die eine Adresspruefung fuer relink, doctor und Installer.
tg_webhook_points_to() {
  local url
  [ "$(printf '%s' "$1" | jq -r '.ok // false' 2>/dev/null || echo false)" = "true" ] || return 1
  url="$(printf '%s' "$1" | jq -r '.result.url // ""' 2>/dev/null || true)"
  [ -n "$2" ] && [ "${url#"https://${2}/"}" != "$url" ]
}
# tg_webhook_foreign <getWebhookInfo-JSON> <domain> -> 0 nur, wenn Telegram den Bot an eine ANDERE Adresse als <domain>
#   zustellt (ein anderes System hat ihn uebernommen). Leere Adresse oder unbekannte Antwort zaehlt nicht als fremd.
tg_webhook_foreign() {
  local url
  [ "$(printf '%s' "$1" | jq -r '.ok // false' 2>/dev/null || echo false)" = "true" ] || return 1
  url="$(printf '%s' "$1" | jq -r '.result.url // ""' 2>/dev/null || true)"
  [ -n "$url" ] && ! tg_webhook_points_to "$1" "$2"
}
# tg_webhook_foreign_blocking <getWebhookInfo-JSON> <domain> -> 0, wenn die fremde Adresse dem Bot schadet: Telegram haelt
#   Nachrichten zurueck oder meldet einen frischen (< 15 Min) Zustellfehler. Eine fremde Adresse ohne beides ist kein Befund:
#   das Dev-Profil traegt absichtlich https://example.com/ (kein Stau, kein Fehler), doctor darf dort nicht rot werden.
tg_webhook_foreign_blocking() {
  local pending errd
  tg_webhook_foreign "$1" "$2" || return 1
  pending="$(printf '%s' "$1" | jq -r '.result.pending_update_count // 0' 2>/dev/null || echo 0)"
  errd="$(printf '%s' "$1" | jq -r '.result.last_error_date // 0' 2>/dev/null || echo 0)"
  [ "${pending:-0}" -gt 0 ] 2>/dev/null && return 0
  [ "${errd:-0}" -gt 0 ] 2>/dev/null && [ $(( $(date +%s) - errd )) -lt 900 ] 2>/dev/null
}
# tg_webhook_delivers <getWebhookInfo-JSON> <domain> -> 0, wenn Telegram nachweislich an https://<domain>/ zustellt:
#   gueltige Antwort, Webhook zeigt auf genau diese Adresse, kein Stau mit frischem Zustellfehler (< 15 Min; dieselbe
#   Regel wie doctor (3) ROT). Eine Adresse fuer doctor + Installer (telegram_ok von reach_assess). Braucht jq.
tg_webhook_delivers() {
  local pending errd
  tg_webhook_points_to "$1" "$2" || return 1
  pending="$(printf '%s' "$1" | jq -r '.result.pending_update_count // 0' 2>/dev/null || echo 0)"
  errd="$(printf '%s' "$1" | jq -r '.result.last_error_date // 0' 2>/dev/null || echo 0)"
  if [ "${pending:-0}" -gt 0 ] 2>/dev/null && [ $(( $(date +%s) - ${errd:-0} )) -lt 900 ] 2>/dev/null; then return 1; fi
  return 0
}

# --- Bestaetigen im Chat: Selbst-Erreichbarkeit (geteilt von deploy_workflows.sh + doctor.sh) -------------------
# Ein Tipp auf einen Bestaetigungs-Knopf kommt von Telegram beim Orchestrator-Trigger an; der POSTet ihn an
# <WEBHOOK_URL>/webhook-waiting-telegram weiter (n8n TelegramTrigger hitlForwardUrl, best-effort: ein Fehlschlag
# verschluckt den Tipp still). Diese Weiterleitung laeuft vom Server selbst ueber die oeffentliche Domain -> im
# Heimnetz droht Hairpin-NAT bzw. der IPv6-Abzweig zur FritzBox (MyFRITZ!-AAAA = die Box selbst).
HITL_ROUTE_SUFFIX='/webhook-waiting-telegram'

# Die eine Liste oeffentlicher Pfade fuer beide Installationswege (contract_lint 34): das Caddyfile der CLI
# (templates/Caddyfile.tpl), die Hilfetexte fuer einen eigenen Proxy (owner_connect.sh) und der Rand des Docker-Verbunds
# (lib/reach.sh schreibt denselben Baustein fuer edge). /webhook-waiting/* ist Pflicht fuer die Bestaetigungs-Knoepfe.
LA_PUBLIC_PATHS='/webhook/* /webhook-waiting/* /webhook-waiting-telegram'
# Nie oeffentlich: der Pfad /webhook-test startet Test-Laeufe aus dem Editor (contract_lint 34 haelt ihn aus der Liste). Ein aelterer Stand hat den Pfad noch im Funnel;
# reach_cli_funnel_ensure nimmt ihn zurueck (er zaehlt dort als unser Rest, nicht als fremder Eintrag).
LA_RETIRED_PUBLIC_PATHS='/webhook-test'
# caddy_webhook_block <template-dir> <upstream> -> der Einfuege-Baustein aus Caddyfile.tpl (Block zwischen den
#   lifeagents-webhooks-Markern, ohne Einrueckung): Pfad-Matcher + Weiterleitung an <upstream>.
caddy_webhook_block() {
  render_template "$1/Caddyfile.tpl" SITE_ADDRESS=_ N8N_UPSTREAM="$2" PUBLIC_PATHS="$LA_PUBLIC_PATHS" \
    | sed -n '/>>> lifeagents-webhooks/,/<<< lifeagents-webhooks/p' | sed '1d;$d' | sed 's/^\t//'
}

# hitl_route_probe <webhook-url> [<ip>] -> rc0, wenn ein leerer Callback-POST an <webhook-url>/webhook-waiting-telegram
#   (ueber DNS bzw. per --resolve auf <ip>) denselben Fingerabdruck (http_fp: Status + Body) liefert wie derselbe POST
#   direkt an dieses n8n = die Anfrage ist bei diesem n8n gelandet (n8n antwortet ohne gueltigen Callback deterministisch
#   und ohne Seiteneffekt). Vergleich statt fester Statuscode: FritzBox/Home Assistant/Proxy antworten auch 403/404.
hitl_route_probe() {
  local base="${1%/}" ip="${2:-}" host local_fp pub_fp post=(-X POST -H 'Content-Type: application/json' --data '{}')
  case "$base" in https://*) ;; *) return 1 ;; esac
  host="$(url_host "$base")"
  local_fp="$(http_fp "${N8N_URL:-http://127.0.0.1:${N8N_PORT:-5678}}${HITL_ROUTE_SUFFIX}" "${post[@]}")"
  case "$local_fp" in 000\|*) return 1 ;; esac
  if [ -n "$ip" ]; then pub_fp="$(http_fp "${base}${HITL_ROUTE_SUFFIX}" "${post[@]}" --resolve "${host}:$(url_port "$base"):${ip}")"
  else pub_fp="$(http_fp "${base}${HITL_ROUTE_SUFFIX}" "${post[@]}")"; fi
  [ "${local_fp%|*|*}" = "${pub_fp%|*|*}" ]
}

# Verwalteter /etc/hosts-Block (Split-Horizon): die eigene Domain zeigt auf dem Server direkt auf den Reverse Proxy
# (LAN-IP bzw. 127.0.0.1), nur IPv4. Den Proxmox-Block (# --- BEGIN PVE ---) und fremde Zeilen fassen wir nie an.
HOSTS_FILE="${HOSTS_FILE:-/etc/hosts}"
_HOSTS_BEGIN='# BEGIN lifeagents (Bestaetigungs-Knoepfe: eigene Domain -> Reverse Proxy)'
_HOSTS_END='# END lifeagents'
# hosts_pin_get <host> -> gepinnte IP oder leer.
hosts_pin_get() {
  [ -f "$HOSTS_FILE" ] || return 0
  awk -v b="$_HOSTS_BEGIN" -v e="$_HOSTS_END" -v h="$1" '$0==b{f=1;next} $0==e{f=0} f && $2==h {print $1; exit}' "$HOSTS_FILE"
}
# hosts_pin_set <host> <ip> | hosts_pin_clear — idempotent (Datei nur bei echter Aenderung neu geschrieben).
hosts_pin_set() {
  [ "$(hosts_pin_get "$1")" = "$2" ] && return 0
  hosts_pin_clear
  # Fehlt der Datei der Schluss-Zeilenumbruch, klebte der BEGIN-Marker an der letzten Zeile (nie mehr exakt findbar).
  if [ -s "$HOSTS_FILE" ] && [ -n "$(tail -c1 "$HOSTS_FILE")" ]; then printf '\n' >> "$HOSTS_FILE"; fi
  printf '%s\n%s %s\n%s\n' "$_HOSTS_BEGIN" "$2" "$1" "$_HOSTS_END" >> "$HOSTS_FILE"
}
hosts_pin_clear() {
  [ -f "$HOSTS_FILE" ] && grep -qxF "$_HOSTS_BEGIN" "$HOSTS_FILE" || return 0
  local tmp; tmp="$(mktemp)"
  awk -v b="$_HOSTS_BEGIN" -v e="$_HOSTS_END" '$0==b{f=1;next} $0==e{f=0;next} !f' "$HOSTS_FILE" > "$tmp"
  cat "$tmp" > "$HOSTS_FILE"; rm -f "$tmp"   # cat statt mv: Inode/Rechte von /etc/hosts bleiben (Container-Bind-Mounts)
}
# hosts_pin_prune <behalten> — den Block entfernen, wenn er nicht genau <behalten> pinnt (leer = immer): nach einem
#   Domain-Wechsel bliebe sonst der Pin des alten Namens stehen (hosts_pin_get findet nur den aktuellen). Immer rc 0.
hosts_pin_prune() {
  [ -f "$HOSTS_FILE" ] && grep -qxF "$_HOSTS_BEGIN" "$HOSTS_FILE" || return 0
  if [ -n "$1" ] && [ -n "$(hosts_pin_get "$1")" ]; then return 0; fi
  hosts_pin_clear
  log "Veralteten /etc/hosts-Eintrag einer früheren Internet-Adresse entfernt."
  return 0
}

# hitl_chat_state -> "true"/"false": der beim letzten Core-Deploy entschiedene Knopf-Modus (core.env HITL_CHAT_APPROVAL,
#   ein Fakt fuer alle Workflows + doctor); leer = noch nie entschieden. Immer rc 0 (set -e-sicher in $(…)).
hitl_chat_state() { read_env_value "$(lifeagents_env_file core)" HITL_CHAT_APPROVAL 2>/dev/null || true; return 0; }

# hitl_chat_reachable <webhook-url> -> rc0, wenn der Server seinen Bestaetigungs-Endpunkt ueber die Domain erreicht.
#   Klappt es ueber DNS nicht, aber ueber den Reverse Proxy direkt (erste Einzel-IP aus TRUSTED_PROXIES, sonst
#   127.0.0.1 = Proxy auf diesem Rechner), wird die Domain in /etc/hosts darauf gepinnt (nur dann — ein Pin ohne
#   Beleg koennte einen funktionierenden Weg kaputt machen). Ein veralteter Pin wird zuerst entfernt.
hitl_chat_reachable() {
  local wh="$1" host cand
  host="$(url_host "$wh")"
  [ -n "$host" ] || return 1
  hosts_pin_prune "$host"   # Pin einer frueheren Domain (Domain-Wechsel) zuerst weg
  hitl_route_probe "$wh" && return 0
  if [ -n "$(hosts_pin_get "$host")" ]; then hosts_pin_clear; hitl_route_probe "$wh" && return 0; fi
  for cand in $(printf '%s' "${TRUSTED_PROXIES:-}" | tr ',' ' ') 127.0.0.1; do
    case "$cand" in */*|*:*) continue ;; esac   # nur Einzel-IPv4 (CIDR/IPv6 nie pinnen: der Block ist bewusst IPv4)
    if hitl_route_probe "$wh" "$cand"; then
      hosts_pin_set "$host" "$cand"
      note "Eigene Domain zeigt auf diesem Server jetzt direkt auf den Reverse Proxy (${cand}, /etc/hosts) — sonst landeten Bestätigungs-Tipps im Heimnetz beim Router."
      hitl_route_probe "$wh"; return
    fi
  done
  return 1
}

# n8n_orchestrator_state <api-key> <base-url> -> "<id><TAB><true|false>" des Orchestrator-Workflows
# (Telegram-Trigger) oder leer (API nicht erreichbar / Workflow fehlt). Alle Seiten (_wf_live_pages), je Seite hoechstens
# 5 s; `.active|tostring`, damit ein JSON-false als Text ankommt.
n8n_orchestrator_state() {
  _WF_KEY="$1" _WF_URL="$2" _WF_MAXTIME=5 _wf_live_pages 'excludePinnedData=true' \
    '.data[]? | select(.name | test("orchestrator")) | "\(.id)\t\(.active | tostring)"' 2>/dev/null | head -n 1 || true
}
