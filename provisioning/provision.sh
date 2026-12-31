#!/usr/bin/env bash
# provision.sh — interner Applier des Provisioning-Kerns (PostgreSQL + Schema + Seeds +
# Owner-Bootstrap + Pakete + Dienst kern). Faehrt die Schritte auf einem bereits vorliegenden Baum:
# kein Fetch, kein --version, kein Endnutzer-Einstieg. Den Weg nach aussen waehlt REACH_MODE (Tunnel,
# FritzBox, eigener Reverse Proxy: lib/reach.sh); beim eigenen Proxy richtet der Lauf keinen Ingress ein (Pfade und Port:
# `lifeagents proxy show`).
#
# Aufruf: `bash provision.sh [--profile dev|release] [--unattended <env-file>] [--domain <fqdn>] ...`
# (alle Flags: `--help`). Laeuft nur im master des Docker-Verbunds (LIFEAGENTS_RUNTIME=compose); eine klassische
# Installation bricht als erster Schritt vor jeder Aenderung ab (common.sh classic_install_guard). Voraussetzung: root.
# Nimmt die Update-Sperre selbst (wartet 30 s, sonst Abbruch `locked`).
# Aufgerufen vom Kern des Verbunds (lib/stack_core.sh `stack install`: setup.sh, Start-App, Fragebogen), vom Update
# (lib/update_runner.sh, master-Wechsel), vom Rueckweg (lib/upgrade_guard.sh) und vom Test-Unterbau (bootstrap_test_stack.ps1).
#
# Exit: 0 bei Erfolg (auch bei roten doctor-Punkten am Ende, die nur angezeigt werden), bei `--help` und beim Halt
# wegen fehlender Pflicht-Eingaben im Bestand (`_hold_update_for_missing_keys`) und wenn ein im Terminal gestartetes Update
# nichts geaendert und das dem Owner selbst gesagt hat (`_tell_unchanged`);
# 1 bei jedem anderen `die` und bei Abbruch in der Antworten-Uebersicht; 130 bei Strg-C in einer Frage; bei unerwartetem Abbruch der
# Code des gescheiterten Befehls (der ERR-Trap nennt Zeile und Code). Der Chat-Runner liest das Ergebnis aus der
# Ergebnis-Datei (`result_set`), nicht aus dem Exit-Code.
#
# Regeln (Idempotenz, Error-Mode nur im Top-Script): provisioning/CLAUDE.md *Harte Regeln (bash-Kern)*.
set -euo pipefail
# UTF-8 unabhaengig von der System-Locale (Proxmox-Vorlagen: LANG="C"). C.UTF-8 ist unter Debian 12 immer
# vorhanden; fuer ASCII verhaelt es sich wie C (Code-Punkt-Sortierung), Parser-Stellen mit eigenem
# LC_ALL=C-Praefix behalten das lokal.
export LANG=C.UTF-8 LC_ALL=C.UTF-8
# Macht stille set-e-Abbrueche sichtbar (sonst endet das Skript ohne Meldung). Reines printf -> keine
# Abhaengigkeit von common.sh.
# shellcheck disable=SC2154  # false positive: ShellCheck doesn't parse assignments inside the trap
                            # string argument, so it can't see that rc=$? is set at the trap body start.
trap 'rc=$?; printf "\n[x] provision.sh: unerwarteter Abbruch bei Zeile %s (Exit %s).\n" "$LINENO" "$rc" >&2' ERR

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$SCRIPT_DIR/lib"
TEMPLATE_DIR="$SCRIPT_DIR/templates"
# Repo-Wurzel = provisioning/.. — traegt die getrackte Installationsquelle (packages/*/db, packages/*/workflows/).
# Im Release-Tarball bleibt der Baum erhalten, im gespiegelten Runtime-Baum (/usr/local/lib/lifeagents)
# liegt packages/ als Geschwister daneben.
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

# shellcheck source=lib/common.sh
. "$LIB_DIR/common.sh"
# shellcheck source=lib/preflight.sh
. "$LIB_DIR/preflight.sh"
# shellcheck source=lib/install_pg.sh
. "$LIB_DIR/install_pg.sh"
# shellcheck source=lib/install_card_renderer.sh
. "$LIB_DIR/install_card_renderer.sh"   # Bild-Maler der Bild-Karten (nie fail-closed: ohne ihn kommt die Text-Liste)
# shellcheck source=lib/install_kern.sh
. "$LIB_DIR/install_kern.sh"   # Dienst kern (provisioning/kern)
# shellcheck source=lib/upgrade_guard.sh
. "$LIB_DIR/upgrade_guard.sh"   # Versionswechsel auf Bestands-Instanzen: erst sichern, dann tauschen
# shellcheck source=lib/master_swap.sh
. "$LIB_DIR/master_swap.sh"   # Docker-Verbund: master-Wechsel (Merkzettel des Rueckwegs, upgrade_guard.sh)
# shellcheck source=lib/images_cli.sh
. "$LIB_DIR/images_cli.sh"    # Docker-Verbund: alte eigene Abbilder nach einem erfolgreichen Lauf entfernen
# shellcheck source=lib/apply_schema.sh
. "$LIB_DIR/apply_schema.sh"
# shellcheck source=lib/seed_data.sh
. "$LIB_DIR/seed_data.sh"
# shellcheck source=lib/bootstrap_owner.sh
. "$LIB_DIR/bootstrap_owner.sh"
# shellcheck source=lib/telegram_cli.sh
. "$LIB_DIR/telegram_cli.sh"   # Befehlsmenue, Bot-Name, Knoepfe
# shellcheck source=lib/pkg_lifecycle.sh
. "$LIB_DIR/pkg_lifecycle.sh"   # Bundle = Metapackage: main() installiert jedes Nicht-Core-Paket ueber pkg_install_one
# shellcheck source=lib/trusted_proxies.sh
. "$LIB_DIR/trusted_proxies.sh"   # Weg proxy: TRUSTED_PROXIES aus Antwort-Datei/core.env pruefen (normalize_trusted_proxies)
# shellcheck source=lib/release_inputs.sh
. "$LIB_DIR/release_inputs.sh"
# shellcheck source=lib/owner_connect.sh
. "$LIB_DIR/owner_connect.sh"   # gefuehrtes Ende: Erreichbarkeit + Telegram-Pairing (auch `household pair-owner`)
# fetch_release.sh wird hier bewusst nicht gesourct — der Fetch lebt in `lifeagents update` (sourct die Lib selbst).

# psql-Pager hart aus (eine Adresse, erbt in jede psql-Kindkette): auf einem echten Terminal/pty
# schaltet psql sonst seinen Pager an ('--More-- (END)', wartet auf Tastendruck) -> interaktive
# Install-/Package-Laeufe haengen an apply_schema. Unattended (kein TTY) ist nie betroffen.
export PSQL_PAGER=cat PAGER=cat

# --- defaults (overridable via flags / env) ----------------------------------
PROFILE="dev"
PROFILE_EXPLICIT=0       # --profile gesetzt? Sonst gewinnt das persistierte INSTALL_PROFILE
UNATTENDED=0
UNATTENDED_ENV_FILE=""   # --unattended <pfad>: die einzige Eingabe-Quelle (gelesen, nie ausgefuehrt: install_answers_load)
CORE_ONLY=0              # --core-only: Alias fuer --packages none (Bare-Core-Generizitaets-Beweis der CI)
PACKAGES_SPEC=""         # --packages none|all|a,b: ZUSAETZLICH zu installierende Pakete (Default none = nur Core);
                         #   bereits installierte Pakete werden bei jedem Lauf aktualisiert
VERBOSE=0                # --verbose: volle technische Ausgabe im Terminal statt Schritt-Zeilen + Logdatei
DOMAIN="${DOMAIN:-}"
TRUSTED_PROXIES="${TRUSTED_PROXIES:-}"   # Weg proxy: Adresse(n) des eigenen Reverse Proxys (Antwort-Datei/core.env, lib/reach.sh)

# Versions-Pins: die eine Adresse; compose.yml, master.Dockerfile und Doku folgen (contract_lint 33, doc_lint 11b).
PG_VERSION="${PG_VERSION:-17}"
# shellcheck disable=SC2034  # der Pin des angehaltenen n8n (compose.yml): Der Rueckweg auf eine Version mit n8n braucht das Abbild
N8N_VERSION="${N8N_VERSION:-2.50.19}"
NODE_MAJOR="${NODE_MAJOR:-24}"

# Feste Pfade und Namen.
N8N_USER="n8n"
N8N_ENV_FILE="/etc/n8n/n8n.env"           # n8ns Config: nur noch gelesen; der Rueckweg auf eine Version mit n8n braucht sie unveraendert
# Installer-Namespace /etc/lifeagents/: core.env = Host/Core-Secrets (core_ro/context_ro-PW) + Nutzer-Eingaben (Domain/Owner/LLM) — beide Schreiber (bootstrap_owner +
# release_inputs) upserten per Key (env_upsert), kein Clobber. Paket-Secrets -> /etc/lifeagents/<pkg>.env.
N8N_OWNER_ENV_FILE="${LIFEAGENTS_DIR:-/etc/lifeagents}/core.env"   # Host/Core-Secrets (bootstrap_owner.sh)
INSTALL_ENV_FILE="${LIFEAGENTS_DIR:-/etc/lifeagents}/core.env"     # release inputs merge-store (release_inputs.sh)
N8N_PORT="${N8N_PORT:-5678}"
N8N_DB_NAME="${N8N_DB_NAME:-$(db_env_value DB_POSTGRESDB_DATABASE || printf n8n)}"
N8N_DB_USER="${N8N_DB_USER:-$(db_env_value DB_POSTGRESDB_USER || printf n8n)}"

# Secret-Override (nur First-Init; eine bestehende Env-Datei gewinnt immer). Erst nach dem Laden der
# --unattended-Env-Datei erfasst (main()), sonst saehe er deren Wert nicht. Hier nur vordeklariert (set -u).
OPT_DB_PASSWORD=""

usage() {
  cat >&2 <<EOF
Usage: provision.sh [--profile dev|release] [--unattended <env-file>] [--domain <fqdn>]

  Interner Applier im master des Docker-Verbunds — laeuft auf einem bereits vorliegenden Baum (kein Fetch).
  Endnutzer nutzen setup.sh bzw. die Start-App (Erstinstallation) und 'lifeagents update' (Updates).

  --profile dev          LAN dev/test instance (default). No public ingress.
  --profile release      public instance; the route out (tunnel, FritzBox, own proxy) comes from the answer file or
                         the questionnaire; without an address no public ingress (warning).
  --unattended <file>    non-interactive: load ALL inputs from the given env file
                         (KEY='value' lines, read and never executed) instead of prompting. The path is REQUIRED — pick any
                         directory. Both profiles.
                         Release profile: a FIRST install stops before changing anything if a
                         mandatory input is missing (OWNER_FIRST_NAME, OWNER_LAST_NAME, OWNER_BIRTH_DATE,
                         TELEGRAM_BOT_TOKEN, ANTHROPIC_API_KEY) and lists all of them; an existing
                         instance holds the update (changes nothing, tells the owner once via
                         Telegram; 'lifeagents update' in a terminal asks for them and installs it).
                         A first install also stops if the Telegram bot is already connected elsewhere
                         (webhook or another poller), unless TELEGRAM_WEBHOOK_TAKEOVER=1 is set.
  --domain <fqdn>       external hostname (address of the overview + the emitted reverse-proxy config).
  --packages <list>      which bundled packages to install IN ADDITION to the Core: none (default),
                         all, or a comma list (e.g. finance,career). Packages that are already
                         installed are always updated (status kept: a deactivated package stays
                         off; an uninstalled one stays away). Add packages later with
                         'lifeagents package install <pkg>'.
  --core-only            alias for --packages none (the bare-core genericity proof).
  --verbose              show the full technical output in the terminal. Default on a terminal: one
                         line per step, details in /var/log/lifeagents/install.log. (Without a
                         terminal / with --unattended the full output is always shown.)
  --help                 this help.

Env overrides: DOMAIN, PG_VERSION, NODE_MAJOR,
               HOUSEHOLD_TIMEZONE (default Europe/Berlin, kept in /etc/lifeagents/core.env),
               N8N_DB_PASSWORD (first-init only).
EOF
}

parse_args() {
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --profile)    PROFILE="${2:-}"; PROFILE_EXPLICIT=1; shift 2 ;;
      --profile=*)  PROFILE="${1#*=}"; PROFILE_EXPLICIT=1; shift ;;
      --domain)     DOMAIN="${2:-}"; shift 2 ;;
      --domain=*)   DOMAIN="${1#*=}"; shift ;;
      --unattended)
        # Pflicht-Pfad zur Env-Datei. Guard gegen verschluckte Folge-Flags ('' oder -*): so faengt
        # `--unattended --profile dev` den Fehler, statt '--profile' als Pfad zu nehmen.
        case "${2:-}" in
          ''|-*) die "--unattended braucht einen Pfad zur Env-Datei (z.B. --unattended /srv/install.env)." ;;
        esac
        UNATTENDED=1; UNATTENDED_ENV_FILE="$2"; shift 2 ;;
      --unattended=*)
        UNATTENDED_ENV_FILE="${1#*=}"
        [ -n "$UNATTENDED_ENV_FILE" ] || die "--unattended= braucht einen Pfad zur Env-Datei."
        UNATTENDED=1; shift ;;
      --core-only)  CORE_ONLY=1; shift ;;
      --packages)
        case "${2:-}" in ''|-*) die "--packages braucht eine Angabe: none, all oder eine Liste (z.B. --packages finance,career)." ;; esac
        PACKAGES_SPEC="$2"; shift 2 ;;
      --packages=*) PACKAGES_SPEC="${1#*=}"; [ -n "$PACKAGES_SPEC" ] || die "--packages= braucht eine Angabe."; shift ;;
      --verbose)    VERBOSE=1; shift ;;
      --help|-h)    usage; exit 0 ;;
      *) die "Unbekanntes Argument: $1 (--help für Optionen)." ;;
    esac
  done
  case "$PROFILE" in
    dev|release) : ;;
    *) die "Ungültiges --profile: '$PROFILE' (dev|release)." ;;
  esac
  if [ "$CORE_ONLY" -eq 1 ]; then
    [ -z "$PACKAGES_SPEC" ] || die "--core-only und --packages schliessen sich aus (--core-only = --packages none)."
    PACKAGES_SPEC="none"
  fi
  # Paketliste gegen den gebuendelten Katalog pruefen (Tippfehler = Abbruch, nicht still ignoriert).
  case "${PACKAGES_SPEC:-none}" in
    none|all) : ;;
    *)
      local _p _known
      _known=" $(_bundled_packages | tr '\n' ' ')"
      for _p in ${PACKAGES_SPEC//,/ }; do
        case "$_known" in *" $_p "*) : ;; *) die "--packages: unbekanntes Paket '$_p' (verfügbar:${_known})." ;; esac
      done ;;
  esac
  # if-Form statt &&-Kette: als letzte Zeile gaebe eine &&-Kette bei falschem ersten Test Exit 1 als
  # Rueckgabewert von parse_args zurueck -> set -e beendet main still.
  if [ "$PROFILE" = "release" ] && [ -z "$DOMAIN" ] && [ "$UNATTENDED" -eq 1 ] && [ "${REACH_MODE:-}" != tunnel ]; then
    warn "--profile release ohne --domain: kein oeffentlicher Ingress."
  fi
}

# resolve_household_timezone — die eine Haushalts-Zeitzone (Kalendertag "heute" der Datenbank, Zeitplaene,
# Zeitstempel in Alarmen). Aufloesung: HOUSEHOLD_TIMEZONE (Env / --unattended-Datei) > persistiert in core.env >
# Europe/Berlin. Bewusst nicht die Container-Zeitzone (/etc/timezone, TZ): eine LXC-Vorlage steht meist auf UTC,
# das ist der Rechner, nicht der Haushalt. Persistiert wie INSTALL_PROFILE/TRUSTED_PROXIES -> ein Update behaelt sie. Setzt TIMEZONE (DB-Zeitzone in install_postgres).
resolve_household_timezone() {
  local persisted
  persisted="$(read_env_value "$INSTALL_ENV_FILE" HOUSEHOLD_TIMEZONE 2>/dev/null || true)"
  TIMEZONE="${HOUSEHOLD_TIMEZONE:-${persisted:-Europe/Berlin}}"
  # Zeichen-Whitelist zuerst (der Wert landet als SQL-Literal in ALTER DATABASE), dann gegen die tz-Datenbank.
  case "$TIMEZONE" in
    *[!A-Za-z0-9_+/-]*|'') die "HOUSEHOLD_TIMEZONE ungültig: '${TIMEZONE}' (erwartet z. B. Europe/Berlin)." ;;
  esac
  if [ -d /usr/share/zoneinfo ] && [ ! -f "/usr/share/zoneinfo/${TIMEZONE}" ]; then
    die "HOUSEHOLD_TIMEZONE unbekannt: '${TIMEZONE}' (keine Datei unter /usr/share/zoneinfo; erwartet z. B. Europe/Berlin)."
  fi
  if [ "$TIMEZONE" != "$persisted" ]; then
    env_upsert "$INSTALL_ENV_FILE" HOUSEHOLD_TIMEZONE "$TIMEZONE"
    chmod 0640 "$INSTALL_ENV_FILE" 2>/dev/null || true
    chown "root:${N8N_USER}" "$INSTALL_ENV_FILE" 2>/dev/null || true
  fi
}

# prepare_db_access — der Zugang zur Datenbank nach core.env, N8N_DB_PASSWORD fuer install_pg.sh. Ein hinterlegter gewinnt (db_env_value), auch
#   wenn er nur in n8n.env steht: Ein neues Passwort sperrte jeden aus, der das alte hat.
prepare_db_access() {
  local core k v
  N8N_DB_PASSWORD="$(db_env_value DB_POSTGRESDB_PASSWORD || true)"
  N8N_DB_PASSWORD="${N8N_DB_PASSWORD:-${OPT_DB_PASSWORD:-$(rand_hex 24)}}"
  core="$(lifeagents_env_file core)"
  for k in DATABASE:N8N_DB_NAME USER:N8N_DB_USER PASSWORD:N8N_DB_PASSWORD; do
    v="${k#*:}"; k="DB_POSTGRESDB_${k%%:*}"; v="${!v}"
    [ "$(read_env_value "$core" "$k" || true)" != "$v" ] || continue
    env_upsert "$core" "$k" "$v"
    chmod 0640 "$core"; chown "root:${N8N_USER}" "$core"
  done
}

main() {
  # Rest-Schutz vor allem anderen (auch vor parse_args, das schon die Paketliste liest): eine klassische
  # Installation aendert nichts mehr.
  classic_install_guard
  parse_args "$@"

  # --unattended <env-file>: die Datei frueh in die Umgebung laden — sie ist die einzige Eingabe-Quelle
  # (Owner-Identitaet, Domain, LLM-/Telegram-Keys und der First-Init-Override). Muss vor der
  # OPT_-Erfassung + load_install_env laufen, damit jeder spaetere `${VAR:-}`-Read die Werte sieht.
  # Form wie ein .env (KEY='value'), aber gelesen, nie ausgefuehrt (install_answers_load, release_inputs.sh):
  # die Datei kann Antworten eines Nutzers aus dem Wizard tragen.
  if [ "$UNATTENDED" -eq 1 ]; then
    install_answers_load "$UNATTENDED_ENV_FILE"
  fi
  OPT_DB_PASSWORD="${N8N_DB_PASSWORD:-}"

  # Früh root erzwingen: collect_release_inputs schreibt /etc/lifeagents/core.env (root), noch vor
  # preflight; sonst mkdir-/chown-Fehler tief im Lauf.
  require_root
  # Update-Sperre (common.sh): nie zwei Umbau-Laeufe gleichzeitig (z. B. Terminal-Update waehrend eines Chat-Updates);
  # ein vom Chat-Runner gestarteter Lauf erbt sie. Danach traegt die Ergebnis-Datei (falls gesetzt) den Fortschritt.
  # shellcheck disable=SC2034  # liest update_step.sh (step_park)
  LA_RUN_INHERITED_LOCK="${LIFEAGENTS_UPDATE_LOCK_HELD:-0}"
  update_lock_acquire 30 \
    || die_because locked "Gerade läuft schon ein Update oder eine Einrichtung (Sperre ${LIFEAGENTS_UPDATE_LOCK}) — danach erneut starten."
  result_set status running
  result_set stage preflight
  result_untouched

  # Release-Eingaben: erst den Merge-Store laden (override-first, idempotent), dann fehlende
  # interaktiv erfragen (nur Release+TTY).
  load_install_env
  rollback_guard; schema_baseline_guard   # abgebrochener Rueckweg, zu alter Datenbank-Grundstand: vor jeder Frage und Aenderung (rollback.sh, apply_schema.sh)

  # `lifeagents update` reicht leere Args durch -> ohne Persistenz liefe jedes Prod-Update als PROFILE=dev
  # und die release-gegateten Schritte (collect_release_inputs = Host-Key-Nachprompt neuer Releases,
  # End-Recap) fielen still aus. Aufloesung: Flag > persistiertes INSTALL_PROFILE (core.env) > Default dev.
  # Das Substrat setzt --profile dev explizit.
  local _persisted_profile
  if [ "$PROFILE_EXPLICIT" -ne 1 ]; then
    _persisted_profile="$(read_env_value "$INSTALL_ENV_FILE" INSTALL_PROFILE 2>/dev/null || true)"
    case "$_persisted_profile" in
      dev|release) PROFILE="$_persisted_profile" ;;
      '') : ;;
      *) warn "Ignoriere ungueltiges INSTALL_PROFILE='$_persisted_profile' in $INSTALL_ENV_FILE (erwarte dev|release)." ;;
    esac
  fi
  # Gesetz Versionsnummer (common.sh): ein Release-Lauf ohne Nummer nimmt die des laufenden Abbilds oder bricht hier ab.
  release_tag_resolve "$PROFILE"

  # Internet-Adresse: load_install_env hat DOMAIN normalisiert (eine Regel fuer alle Eingabewege). Steht in core.env
  # dieselbe Adresse nur anders geschrieben (https://name:443/), wird sie einmal korrigiert zurueckgeschrieben (danach
  # Zweitlauf no-op); eine per Flag neue Adresse speichert erst collect_release_inputs.
  if [ -n "$DOMAIN" ]; then
    local _dom_stored
    _dom_stored="$(read_env_value "$INSTALL_ENV_FILE" DOMAIN 2>/dev/null || true)"
    if [ -n "$_dom_stored" ] && [ "$_dom_stored" != "$DOMAIN" ] && [ "$(normalize_domain "$_dom_stored")" = "$DOMAIN" ]; then
      env_upsert "$INSTALL_ENV_FILE" DOMAIN "$DOMAIN"
      chmod 0640 "$INSTALL_ENV_FILE" 2>/dev/null || true
      chown "root:${N8N_USER}" "$INSTALL_ENV_FILE" 2>/dev/null || true
    fi
  fi
  # Weg nach aussen (REACH_MODE) merken; beim Tunnel kommt die Internet-Adresse von Tailscale, sobald der Knoten
  # angemeldet ist (lib/reach.sh).
  reach_prepare

  # TRUSTED_PROXIES (Env / --unattended-Datei / core.env) validieren und profilunabhaengig sofort persistieren (Muster
  # INSTALL_PROFILE). Nur IPs, keine Namensaufloesung.
  if [ -n "$TRUSTED_PROXIES" ]; then
    TRUSTED_PROXIES="$(normalize_trusted_proxies "$TRUSTED_PROXIES")" \
      || die "TRUSTED_PROXIES ungültig (erwartet IPv4 wie 192.168.178.10, mehrere mit Komma)."
    env_upsert "$INSTALL_ENV_FILE" TRUSTED_PROXIES "$TRUSTED_PROXIES"
    chmod 0640 "$INSTALL_ENV_FILE" 2>/dev/null || true
    chown "root:${N8N_USER}" "$INSTALL_ENV_FILE" 2>/dev/null || true
  fi

  collect_release_inputs
  _ask_initial_packages   # Funktions-Wahl bei der Erstinstallation (setzt PACKAGES_SPEC)
  if [ "$PROFILE" = "release" ]; then
    env_upsert "$INSTALL_ENV_FILE" INSTALL_PROFILE release
    chmod 0640 "$INSTALL_ENV_FILE" 2>/dev/null || true
    chown "root:${N8N_USER}" "$INSTALL_ENV_FILE" 2>/dev/null || true
  fi

  # Alle Fragen vor der Installation (debconf-Muster): nach den Host-Keys die Schluessel der Pakete, die
  # dieser Lauf anfasst (installierte + per --packages gewuenschte; Standard-Erstinstallation = nur Core ->
  # keine Paket-Fragen). Danach laeuft der Rest ohne Rueckfrage.
  if ui_interactive && ensure_jq_quiet; then
    # shellcheck disable=SC2046  # Paketnamen sind ^[a-z][a-z0-9_]*$ (kein Globbing/Leerzeichen)
    collect_package_inputs $(_packages_to_process "$PACKAGES_SPEC")
  fi

  # Uebersicht vor dem Installieren: alle Antworten pruefen + einzeln aendern, Esc = Abbrechen
  # (nichts installiert). Nur Release + interaktiv, und nur wenn in diesem Lauf etwas gefragt wurde oder es die
  # Erstinstallation ist — ein stilles Update bleibt still. Die Prompts leben in release_inputs.sh (contract_lint 12d).
  if [ "$PROFILE" = "release" ] && ui_interactive && { [ "$UI_ASKED" = 1 ] || _is_first_install; }; then
    review_install_answers install
    if [ "$REVIEW_RESULT" = "abort" ]; then
      local _cont='lifeagents update'
      if _is_first_install; then _cont='denselben Installationsbefehl erneut starten'; fi
      printf '\n  Abgebrochen — es wurde nichts installiert. Deine Angaben sind gespeichert (Paket-Einstellungen fragt\n  der nächste Aufruf noch einmal). Weitermachen: %s\n\n' "$_cont" >&2
      exit 1
    fi
  fi
  resolve_household_timezone
  # Hoert der Bot schon woanders zu? Nach den Fragen, vor der ersten Aenderung (fragt bzw. bricht ab).
  telegram_webhook_preflight
  # Domain gewechselt (egal ob per reconfigure, Uebersicht, --domain oder Hand-Edit): Das gefuehrte Ende prueft Handy/Laptop dann
  # mit „Erneut prüfen" (owner_connect.sh _oc_device_check ask).
  if public_url_changed; then
    # shellcheck disable=SC2034  # gelesen von owner_connect.sh (owner_connect_guided)
    LIFEAGENTS_DOMAIN_CHANGED=1
  fi

  # Ruhige Ausgabe (nur interaktiv + TUI-faehiges Terminal + ohne --verbose): ab hier eine Zeile je
  # Schritt, die technische Ausgabe geht in /var/log/lifeagents/install-<zeit>.log. Grenze = nach den
  # Fragen (die gehoeren aufs Terminal).
  if ui_quiet_wanted "$VERBOSE"; then
    printf '\n  Ab hier läuft alles ohne Rückfrage — das dauert einige Minuten.\n\n' >&2
    ui_log_begin install
  fi

  log "Provisioning-Kern — Profil '${PROFILE}', PG ${PG_VERSION}, Node ${NODE_MAJOR}.x"
  if [ -n "$DOMAIN" ]; then log "Domain: ${DOMAIN}"; else log "Keine Domain (nur LAN, kein oeffentlicher Ingress)."; fi

  # Fehlendes Template vorab abfangen: render_template stirbt in einer Pipeline-Subshell, was die
  # `if … | write_if_changed`-Aufrufer sonst als "unveraendert" lesen.
  local t
  for t in Caddyfile.tpl lifeagents.tpl; do
    [ -f "$TEMPLATE_DIR/$t" ] || die "Template fehlt: $TEMPLATE_DIR/$t (unvollständiges Paket)."
  done

  ui_step 'System prüfen' preflight
  preflight
  ui_step_done "$(_preflight_summary)"
  ui_step 'Basis-Pakete installieren' base
  log "Die Basis-Pakete stecken im master-Image."
  prepare_db_access
  public_url_mark; kern_switches_keep
  ui_step_done
  # Versionswechsel auf einer Bestands-Instanz: den Assistenten anhalten + DB verschluesselt sichern, bevor irgendetwas
  # getauscht wird (upgrade_guard.sh). Ein normales Update ueberspringt das.
  if upgrade_detect; then
    ui_step 'Update absichern (Datenbank-Sicherung)' backup
    # Neue Images zuerst laden — scheitert der Pull, bricht das Update ab, bevor etwas angehalten wird.
    rt_stack_pull postgres kern cards \
      || die "Die neuen Images ließen sich nicht laden (Netz oder Platz?) — Update abgebrochen, es wurde nichts angehalten oder getauscht."
    upgrade_prepare
    ui_step_done
  fi
  result_set changed true   # ab hier aendert der Lauf das System (Fehler-Hilfe: nicht mehr "nichts geaendert")
  ui_step "PostgreSQL ${PG_VERSION} einrichten" postgres
  install_postgres
  ui_step_done
  ui_step 'Bild-Maler einrichten' gateway
  install_card_renderer
  ui_step_done

  # --- Core-Install (bare; lokales psql) — Bundle = Metapackage ----
  # Erst den Core bare, dann jedes gebuendelte Paket ueber denselben per-Paket-Installpfad (pkg_install_one).
  ui_step 'Datenbank vorbereiten' schema
  ensure_lifeagents_dir  # /etc/lifeagents 750 root:n8n (Installer-Secret-Namespace)
  apply_schema core      # bare Core: Schema (Flyway 3-Phasen) + Hardening/RO-Rollen + Owner-Grants agent,core
  register_package core   # Zeile vor dem Seed (er schreibt seinen Fingerabdruck hinein); Erstanlage = installing
  SEED_PKG=core SEED_SKIP_UNCHANGED=1 seed_data   # Core-Daten: ai_models + core.config + Core-Instruktions-Contexts (no-PII)
  register_package core active   # Core active erst nach dem Seed (Routing-Status-Gate liest es)
  ui_step_done

  # --- owner bootstrap: host-only RO-secrets + Telegram-Basis ---------------------------------------
  # RO-Secrets sind host-only (core_ro/context_ro -> core.env); die Paket-Passwoerter mintet pkg_install_one.
  ui_step 'Zugänge einrichten' access
  menus_defer_begin   # Befehlsmenue, Bot-Name und Knoepfe einmal am Ende (menus_flush), nicht nach jedem Paket
  bootstrap_owner
  ui_step_done

  # --- Pakete ueber den per-Paket-Installpfad (Migration/Rollen/Seed): die installierten (Update, Status bleibt) + die per
  # --packages zusaetzlich gewuenschten (Standard = nur Core; weitere per `lifeagents package install <pkg>`). Deinstallierte
  # bleiben weg.
  INSTALLED_PACKAGES=''; FAILED_PACKAGES=''
  local _work _pkg _pname
  _work="$(_packages_to_process "$PACKAGES_SPEC")"
  if [ -z "$_work" ]; then
    log "Keine Pakete zu installieren/aktualisieren (nur Core) — weitere per 'lifeagents package install <paket>'."
  else
    while IFS= read -r _pkg; do
      [ -n "$_pkg" ] || continue
      _pname="$(pkg_text "$_pkg" package.name)"
      ui_step "Paket ${_pname:-$_pkg} installieren" packages
      # Subshell: ein internes `die` (z. B. apply_schema-Fehler) beendet nur den Paket-Install, nicht das
      # ganze provision.sh — der Core ist oben schon live; status bleibt 'installing', Re-Run konvergiert.
      # ✓/✗ aus dem Subshell-Rueckgabewert (die Subshell erbt weder set -e-Abbruch noch den EXIT-Trap).
      if ( pkg_install_one "$_pkg" ); then
        ui_step_done
        INSTALLED_PACKAGES="${INSTALLED_PACKAGES:+$INSTALLED_PACKAGES, }${_pname:-$_pkg}"
      else
        ui_step_fail "Status bleibt 'installing' — ein erneuter Lauf setzt fort"
        FAILED_PACKAGES="${FAILED_PACKAGES:+$FAILED_PACKAGES, }${_pname:-$_pkg}"
      fi
    done <<<"$_work"
  fi
  # Die Funktions-Wahl der Erstinstallation ist verbraucht (Einmal-Merkzeile, s.
  # release_inputs._ask_initial_packages) — ein gescheitertes Paket bleibt 'installing' und der naechste Lauf
  # setzt ueber die Registry fort; die Zeile darf nie ein spaeter deinstalliertes Paket zurueckholen.
  if [ -n "${INSTALL_ENV_FILE:-}" ] && env_has_key "$INSTALL_ENV_FILE" PACKAGES_SELECTED; then
    env_remove_key "$INSTALL_ENV_FILE" PACKAGES_SELECTED
  fi
  ui_step 'Assistenten starten' workflows
  menus_flush   # dazu der /help-Katalog fuer den Endstand der Paket-Schleife (refresh_capabilities_catalog)
  local _failed_before="$FAILED_PACKAGES"
  install_kern_run
  if [ "$FAILED_PACKAGES" = "$_failed_before" ]; then ui_step_done; else ui_step_bad 'nicht vollständig — Details: lifeagents doctor'; fi

  ui_step 'Verwaltungsbefehl lifeagents einrichten' cli
  install_cli            # lifeagents-Admin-CLI nach /usr/local/bin + Provisioning-Baum spiegeln
  upgrade_finish         # erst mit der neuen VERSION: ein Abbruch vorher behaelt Merkzettel + Sicherung fuer den Rueckweg
  install_release_keyring  # einmalig: ab jetzt nur noch unterschriebene Updates (nie ueberschrieben)
  ui_step_done
  # Ein altes GH_TOKEN (aus core.env + Alt-Bootstrap-Env) braucht die neue CLI nicht mehr. Erst nach install_cli:
  # scheitert der Lauf vorher, bleibt die alte CLI installiert, die es noch braucht.
  drop_legacy_repo_token "$INSTALL_ENV_FILE" /etc/n8n/install.env
  # Erst jetzt die oeffentlichen Pfade am Rand freigeben; beim FritzBox-Weg wan (80/443, Zertifikat) starten, nachdem
  # 80/443 als frei geprueft sind (lib/reach.sh).
  reach_converge
  # Sicherungsordner aus dem Fragebogen anlegen + erste Sicherung (braucht die CLI von install_cli).
  if [ -n "${BACKUP_PARENT_DIR:-}" ]; then _setup_backup_folder; fi

  # Gefuehrtes Ende (interaktiv): Erreichbarkeit pruefen ("Erneut pruefen/Spaeter"),
  # Pairing-Code als Deep-Link, auf /start warten, danach den Bot fertig einstellen. Ohne TTY / ohne
  # Voraussetzungen: nur ein Recap-Eintrag ("spaeter: lifeagents household pair-owner").
  if [ "$PROFILE" = "release" ]; then
    owner_connect_guided
    # Nicht verbunden + Domain gesetzt -> Proxy-Anleitung mindestens einmal ausgeben (non-TTY wie bisher).
    if [ "$OWNER_CONNECT_RESULT" != "connected" ] && [ "$OWNER_CONNECT_RESULT" != "unfinished" ] && [ "$_INGRESS_HELP_SHOWN" -eq 0 ] && [ -n "$DOMAIN" ]; then
      ui_section 'Erreichbarkeit'
      emit_ingress_help "$DOMAIN"
    fi
  fi

  # Diagnose nach dem gefuehrten Ende (spiegelt den Endzustand). Quiet: Ausgabe ins Log, Terminal ✓/✗
  # nach Exit-Code (Anzahl ROT).
  ui_step 'Abschlussprüfung' final
  local _doc_out _doc_rc=0 _l
  _doc_out="$(bash "$SCRIPT_DIR/doctor.sh" 2>&1)" || _doc_rc=$?
  printf '%s\n' "$_doc_out" >&2   # volle Diagnose: Quiet -> Log, sonst Terminal
  if [ "$_doc_rc" -eq 0 ]; then
    ui_step_done 'alles grün'
  else
    ui_step_bad "${_doc_rc} offene(r) Punkt(e) — Details: lifeagents doctor"
    if [ "${UI_QUIET:-0}" = 1 ]; then
      # Die ROT-Zeilen (doctor-Praefix [FAIL]) direkt unter dem ✗.
      while IFS= read -r _l; do
        [ -n "$_l" ] || continue
        { printf '      %s\n' "${_l#*\[FAIL\] }" >&3; } 2>/dev/null || true
      done <<<"$(printf '%s\n' "$_doc_out" | grep -F '[FAIL]' || true)"
    fi
  fi

  display_install_recap   # nur Release: End-Recap (Status + generierte Zugaenge + offene Schritte)
  _recap_backup_kit
  if [ "${UI_QUIET:-0}" = 1 ]; then
    { printf '  Protokoll dieser Installation: %s\n\n' "$UI_LOG_FILE" >&3; } 2>/dev/null || true
  fi

  # Erstes Lebenszeichen nach der Einrichtung: legt die Zeilen aller Signale an, damit der Waechter auch einen
  # Hintergrund-Teil meldet, der danach nie lief. Nicht im Chat-Update: dort haelt der Runner `loop busy`, bis er fertig ist.
  if [ "${LIFEAGENTS_UPDATE_REQUESTED:-0}" != 1 ]; then heartbeat_record loop ok; fi

  # Ergebnis fuer den Chat-Runner (common.sh result_set): ok, oder partial, wenn ein Paket oder der Dienst kern
  # ausfiel (beides nicht fatal fuer den Lauf). Rote doctor-Punkte allein sind kein partial (oft Umgebung, z. B. Proxy).
  if [ -n "$FAILED_PACKAGES" ]; then
    result_set failed_packages "$(kern_part_report "$FAILED_PACKAGES")"
    result_set reason_code package
    result_set status partial
  else
    # Verbund: alte eigene Abbilder erst nach einem Lauf ohne Ausfall weg (die Behalten-Menge kennt dann den neuen Stand).
    images_prune_own >&2 || true
    result_set status ok
  fi
}

# _preflight_summary — Kurzinfo fuer die ✓-Zeile "System pruefen" (OS + freier Platz).
_preflight_summary() {
  local os free
  # shellcheck disable=SC1091  # Laufzeit-Datei des Zielsystems
  os="$(. /etc/os-release 2>/dev/null && printf '%s %s' "${NAME:-Linux}" "${VERSION_ID:-}")"
  free="$(df -Pm / 2>/dev/null | awk 'NR==2 {printf "%.1f", $4/1024}')"
  printf '%s, %s GB frei' "${os:-Linux}" "${free:-?}"
}

# _recap_status <wert> <hinweis> [pflicht] — 'gesetzt' | 'übersprungen (<hinweis>)' bzw. bei Pflicht-Keys
#   (nicht ueberspringbar, fehlen nur nach einem unbeaufsichtigten Bestandslauf) 'FEHLT (Pflicht — <hinweis>)'. Nie der Wert.
_recap_status() {
  if [ -n "$1" ]; then printf 'gesetzt'
  elif [ "${3:-0}" = 1 ]; then printf 'FEHLT (Pflicht — %s)' "$2"
  else printf 'übersprungen (%s)' "$2"; fi
}

# _recap_skipped_pkg_keys -> je Paket eine Zeile "<Name>: KEY1, KEY2 -> lifeagents reconfigure <pkg>"
#   fuer leer gebliebene, im Manifest deklarierte (nicht generierte) Schluessel. Leer = nichts offen.
_recap_skipped_pkg_keys() {
  local pkg envf k p v missing name
  while IFS= read -r pkg; do
    [ -n "$pkg" ] || continue
    envf="$(lifeagents_env_file "$pkg")"
    missing=''
    # Menschenlesbar: die Frage-Beschriftung aus dem Manifest statt des Env-Namens.
    while IFS=$'\t' read -r k p; do
      [ -n "$k" ] || continue
      v="$(read_env_value "$envf" "$k" 2>/dev/null || true)"
      [ -n "$v" ] || missing="${missing:+$missing, }$(_prompt_label "$p")"
    done <<<"$(_pkg_manifest_field "$pkg" '(.credentials // {}) | to_entries[] | select(.key != "_comment") | .value.env | to_entries[] | "\(.key)\t\(.value.prompt // .key)"' || true)"
    [ -n "$missing" ] || continue
    name="$(pkg_text "$pkg" package.name)"
    printf '  %s: %s\n    nachtragen: lifeagents reconfigure %s\n' "${name:-$pkg}" "$missing" "$pkg"
  done <<<"$(_installed_packages)"   # nur installierte Pakete
}

# display_install_recap — End-Recap, nur im Release-Profil (beim Test wird der Container/LXC verworfen).
# Terminal via ui_box (im Quiet-Modus nur fd3, nie ins Log). Secrets erscheinen nie.
display_install_recap() {
  [ "$PROFILE" = "release" ] || return 0
  local _skipped _todo='' _n=1
  _skipped="$(_recap_skipped_pkg_keys)"

  # Noch zu tun — nur offene Punkte, in der Reihenfolge, in der sie zu erledigen sind.
  if [ -n "${FAILED_PACKAGES:-}" ]; then
    _todo="${_todo}  ${_n}. Nicht fertig installiert: ${FAILED_PACKAGES} — Installation erneut starten (setzt fort).
"; _n=$((_n + 1))
  fi
  # Fehlende Pflicht-Schluessel (interaktiv nicht ueberspringbar — erreichbar nur ueber ein unbeaufsichtigtes
  # Update einer Bestandsinstanz) -> der eine Nachtrag-Weg `lifeagents reconfigure`.
  local _miss=''
  [ -n "${TELEGRAM_BOT_TOKEN:-}" ] || _miss="${_miss:+$_miss, }Telegram-Bot-Token"
  [ -n "${ANTHROPIC_API_KEY:-}" ]  || _miss="${_miss:+$_miss, }Anthropic-API-Schlüssel"
  if [ -n "$_miss" ]; then
    _todo="${_todo}  ${_n}. ${_miss} nachtragen: lifeagents reconfigure (Grundsystem)
"; _n=$((_n + 1))
  fi
  case "${OWNER_CONNECT_RESULT:-}" in
    connected) : ;;
    unfinished)
      _todo="${_todo}  ${_n}. Telegram ist verbunden, der Bot aber noch nicht auf dich eingestellt (er antwortet dir vielleicht nicht) —
     ${OWNER_CONNECT_FIX}
"; _n=$((_n + 1)) ;;
    unavailable)
      _todo="${_todo}  ${_n}. Telegram-Verbindung noch nicht möglich (${OWNER_CONNECT_REASON:-Voraussetzung fehlt}) —
     ${OWNER_CONNECT_FIX:-danach verbinden mit: lifeagents household pair-owner}
"; _n=$((_n + 1)) ;;
    *)
      _todo="${_todo}  ${_n}. Mit Telegram verbinden:   lifeagents household pair-owner
     (prüft, ob der Bot Nachrichten empfängt, zeigt deinen Verbindungs-Link und wartet auf dich)
"; _n=$((_n + 1)) ;;
  esac
  [ -n "$_skipped" ] && { _todo="${_todo}  ${_n}. Übersprungene Zugangsdaten nachtragen (siehe oben), wenn du die Funktionen nutzen willst.
"; _n=$((_n + 1)); }

  # So geht's weiter — der gefuehrte naechste Schritt:
  # (1) Telegram (die Begruessung mit „Haushalt einrichten" hat owner_connect nach dem Einrichten geschickt),
  # (2) Funktionen dazunehmen — gebuendelte, aber nicht aktive Pakete mit Einzeiler; ausgeschaltete mit
  #     `activate` (ein install wuerde sie nicht einschalten), (3) Hilfe/Diagnose.
  local _more='' _off='' _ap _an _as _st _reg
  # `|| true`: set -euo pipefail — ein psql-Fehler am Ende darf den Recap nicht abbrechen (wie _installed_packages).
  _reg=" $( { _pkg_psql_scalar "SELECT package || ':' || status FROM core.package_registry" 2>/dev/null || true; } | tr '\n' ' ') "
  while IFS= read -r _ap; do
    [ -n "$_ap" ] || continue
    case "$_reg" in
      *" ${_ap}:active "*)   continue ;;
      *" ${_ap}:inactive "*) _st=inactive ;;
      *)                     _st=absent ;;
    esac
    _an="$(pkg_text "$_ap" package.name)"
    _as="$(pkg_text "$_ap" package.summary)"
    if [ "$_st" = inactive ]; then
      _off="${_off}       • ${_an:-$_ap} — ${_as}  (lifeagents package activate ${_ap})
"
    else
      _more="${_more}       • ${_an:-$_ap} — ${_as}
"
    fi
  done <<<"$(_bundled_packages)"
  local _next _tg
  case "${OWNER_CONNECT_RESULT:-}" in
    connected)
      if [ "${OWNER_WELCOME_SENT:-0}" = 1 ]; then
        _tg='  1. In Telegram: dein Bot hat dir gerade geschrieben — tippe dort „Haushalt einrichten"
     (jederzeit wieder: /onboarding). Dich kennt er schon aus dieser Installation.'
      else
        _tg="  1. In Telegram: schreib deinem Bot /start — er zeigt dir den nächsten Schritt
     (Haushalt einrichten bzw. Stand ansehen: /onboarding)."
      fi ;;
    *)
      _tg='  1. Telegram verbinden (siehe „Noch zu tun"), danach in Telegram /start schreiben.' ;;
  esac
  _next="${_tg}
"
  if [ -n "$_more$_off" ]; then
    _next="${_next}  2. Funktionen dazunehmen — jederzeit, mit Auswahl-Liste: lifeagents package install
${_more}${_off:+     Ausgeschaltet (wieder einschalten mit dem Befehl dahinter):
${_off}}"
  else
    _next="${_next}  2. Alle Funktionen sind installiert. Einzelne ausschalten: lifeagents package deactivate <paket>
"
  fi
  _next="${_next}  3. Überblick im Chat: /help · Zustand prüfen: lifeagents doctor"

  # Keine Datenbank-Passwoerter im Terminal: sie liegen root-only in den Env-Dateien; ein Ausdruck landete
  # nur in Scrollback/Screenshots.
  ui_box 'Installation abgeschlossen' <<EOF
Installiert
  Weg ins Internet: $(reach_mode_label "$(reach_mode)")
  Internet-Adresse: ${DOMAIN:-— keine (die Übersicht lädt dann nicht, der Chat geht trotzdem)}
  Funktionen      : Grundsystem${INSTALLED_PACKAGES:+, ${INSTALLED_PACKAGES}}
  Telegram        : $( [ "${OWNER_CONNECT_RESULT:-}" = "connected" ] && printf 'verbunden' || printf 'noch nicht verbunden (siehe „Noch zu tun")')

Schlüssel
  Telegram-Bot   : $(_recap_status "${TELEGRAM_BOT_TOKEN:-}" 'ohne Bot keine Chats — nachtragen s. „Noch zu tun"' 1)
  Anthropic      : $(_recap_status "${ANTHROPIC_API_KEY:-}" 'ohne ihn antworten die Agenten nicht — nachtragen s. „Noch zu tun"' 1)
  Google         : $(_recap_status "${GOOGLE_API_KEY:-}" 'ohne ihn keine Sprachnachrichten — nachtragen: lifeagents reconfigure')
${_skipped:+
Übersprungene Zugangsdaten
${_skipped}
}
Gespeichert (nur für Wartung nötig)
  Interne Zugänge und Datenbank-Passwörter: ${LIFEAGENTS_DIR:-/etc/lifeagents}/
  Protokoll dieser Installation: ${UI_LOG_FILE:-/var/log/lifeagents/install.log}

${_todo:+Noch zu tun
${_todo}
}So geht's weiter
${_next}
EOF
}

# _setup_backup_folder — Antwort BACKUP_PARENT_DIR des Fragebogens (der Eltern-Ordner, z. B. iCloud Drive; eigener Name, weil
#   core.env unter BACKUP_HOST_DIR den angelegten Unterordner fuehrt — ein Wiederholungslauf legte sonst einen Ordner im
#   Ordner an): Unterordner anlegen, merken, sofort die erste Sicherung. Fehler = Warnung, kein Abbruch (der Tick versucht es
#   erneut, doctor und der Chat-Hinweis melden es).
_setup_backup_folder() {
  local cli=/usr/local/bin/lifeagents
  ui_step 'Sicherung einrichten' backup_dir   # eigener Code: 'backup' ist die Update-Sicherung vor dem Versionswechsel
  if "$cli" backup host-dir "$BACKUP_PARENT_DIR" --create </dev/null && "$cli" backup export </dev/null; then
    ui_step_done
  else
    ui_step_bad 'erste Sicherung nicht geschrieben — sie wird von selbst erneut versucht (lifeagents doctor)'
  fi
}

# _recap_backup_kit — nach der Erstinstallation, die den Sicherungs-Schluessel gerade erzeugt hat (BACKUP_KEY_NEW):
#   das Notfallblatt einmal zeigen, aber nur auf einem Kanal ohne Log — Quiet-Modus fd3 (Terminal), sonst direkt /dev/tty
#   (an `| tee` vorbei). Ohne Terminal (unattended, Wizard, Pipe) nur der Hinweis-Befehl; im Docker-Verbund speichert die
#   Start-App das Blatt. Plain statt ui_box: Rahmenzeichen vor den Schluesselzeilen stoerten beim Abtippen/Kopieren.
_recap_backup_kit() {
  [ "$PROFILE" = "release" ] && [ "${BACKUP_KEY_NEW:-0}" = 1 ] || return 0
  local kit='' lang sep='============================================================'
  lang="$(backup_kit_lang)"
  if { [ "${UI_QUIET:-0}" = 1 ] || ui_interactive; } && kit="$(backup_kit_text 2>/dev/null)" && [ -n "$kit" ]; then
    kit="$(printf '%s\n%s\n\n%s\n%s' "$sep" "$(pkg_text core backup.kit.recap_once "$lang")" "$kit" "$sep")"
    if [ "${UI_QUIET:-0}" = 1 ]; then
      _ui_spin_stop
      { printf '\n%s\n\n' "$kit" >&3; } 2>/dev/null || true
    else
      { printf '\n%s\n\n' "$kit" > /dev/tty; } 2>/dev/null || true
    fi
    return 0
  fi
  local line
  line="$(pkg_text core backup.kit.recap_line_app "$lang")"
  printf '\n  %s\n\n' "$line"
  if [ "${UI_QUIET:-0}" = 1 ]; then { printf '\n  %s\n\n' "$line" >&3; } 2>/dev/null || true; fi
}

# install_cli — die `lifeagents`-Admin-CLI nach <Baum>/bin im Volume rt_tree legen + den Runtime-Baum nach
# lifeagents_runtime_dir (Standard /usr/local/lib/lifeagents) spiegeln, damit `lifeagents update/doctor` ohne Netz
# laufen. Gespiegelt wird der gesamte provisioning/-Baum ohne setup.sh (der Einrichter gehoert nicht in die Runtime)
# + packages/ (REPO_ROOT-relativ, damit der
# gespiegelte provision.sh self-contained bleibt) + der Marker VERSION. Die CLI schreibt write_if_changed nur
# bei Aenderung; der Baum wird je Lauf frisch gespiegelt (atomarer Swap je Top-Eintrag).
install_cli() {
  local libdir bindir
  libdir="$(lifeagents_runtime_dir)"   # eine Adresse (common.sh) — auch fuer den Erfolgs-Marker VERSION unten
  # /usr/local/bin liegt im Container-Dateisystem des master und waere nach seiner Neuanlage (Update = Image-Wechsel)
  # weg -> die CLI liegt im Baum-Volume rt_tree, das Image verlinkt /usr/local/bin/lifeagents dorthin.
  bindir="$libdir/bin"; mkdir -p "$bindir"
  log "lifeagents-Admin-CLI installieren (${bindir}/lifeagents) + Runtime-Baum spiegeln ..."
  mkdir -p "$libdir"
  rm -rf "$libdir"/.staging.* 2>/dev/null || true   # Reste eines abgebrochenen Laufs raeumen

  # In ein Staging spiegeln, dann je Top-Eintrag atomar einschwenken — ein abgebrochenes cp (Disk
  # voll, Kill) laesst den alten Baum intakt (statt einem halb-gespiegelten Verzeichnis).
  local staging="$libdir/.staging.$$"
  rm -rf "$staging"; mkdir -p "$staging"
  cp -a "$REPO_ROOT/provisioning" "$staging/provisioning"
  rm -f "$staging/provisioning/setup.sh"   # der Einrichter gehoert nicht in die Runtime
  [ -d "$REPO_ROOT/packages" ] && cp -a "$REPO_ROOT/packages" "$staging/packages"   # Paket-Baum (Core + Pakete)
  # Installierte Version: fetch_release/Bootstrap exportieren RELEASE_TAG vor dem exec des gepinnten Kerns
  # (`--version <tag>`/`latest`); ein direkter dev-Lauf hat keinen Tag -> 'dev' (im Release-Profil ersetzt release_tag_resolve das vorher).
  printf '%s\n' "${RELEASE_TAG:-dev}" > "$staging/VERSION"
  chmod 0644 "$staging/VERSION"

  local d
  for d in provisioning packages VERSION; do
    [ -e "$staging/$d" ] || continue           # packages/ ist optional (cp oben nur wenn vorhanden)
    rm -rf "$libdir/$d.old"
    [ -e "$libdir/$d" ] && mv "$libdir/$d" "$libdir/$d.old"
    mv "$staging/$d" "$libdir/$d"
    rm -rf "$libdir/$d.old"
  done
  rm -rf "$staging"

  if render_template "$TEMPLATE_DIR/lifeagents.tpl" LIBDIR="$libdir" | write_if_changed "$bindir/lifeagents" 0755; then
    ok "lifeagents-CLI installiert/aktualisiert (${bindir}/lifeagents) — 'lifeagents update' zieht das neueste Release."
  else
    log "lifeagents-CLI unveraendert."
  fi
}

# install_release_keyring — den oeffentlichen Release-Signierschluessel des Projekts einmal nach /etc/lifeagents legen
#   (Vertrauen beim ersten Kontakt: Erstinstallation bzw. das erste Update auf eine signierende Version). Danach prueft
#   jedes Update (lifeagents update, Chat-Runner) die Unterschrift gegen genau dieses Bund (fetch_release.sh
#   _release_fetch_verify). Ein Update ueberschreibt es nie — sonst koennte ein gekapertes Release seinen eigenen
#   Schluessel mitbringen. Liefert der Baum (noch) keinen Schluessel, bleibt alles beim SHA256-Sidecar.
#   Reads globals: SCRIPT_DIR (provisioning/), LIFEAGENTS_DIR.
install_release_keyring() {
  local src="$SCRIPT_DIR/keys/release-signing.gpg" dst="${LIFEAGENTS_DIR}/release-signing.gpg"
  [ -s "$src" ] || { log "Release-Signierschlüssel: das Projekt signiert noch nicht — Prüfung per SHA256."; return 0; }
  if [ -s "$dst" ]; then
    cmp -s "$src" "$dst" || warn "Release-Signierschlüssel im neuen Stand weicht vom installierten ab — der installierte bleibt (${dst}). Ein bewusster Schlüsselwechsel: docs/reference/provisioning.md *Release-Signatur*."
    return 0
  fi
  install -m 0644 -o root -g root "$src" "$dst"
  ok "Release-Signierschlüssel installiert (${dst}) — Updates werden ab jetzt nur mit gültiger Unterschrift eingespielt."
}

main "$@"
