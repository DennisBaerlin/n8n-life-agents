# bootstrap_owner.sh — Host-Geheimnisse, Telegram-Basis und Erstidentitaet (Owner-Person-Skelett).
# Gesourct von provision.sh; definiert bootstrap_owner(). Laeuft nach apply_schema und vor den Paketen.
#
# Schritte (jeder idempotent + guarded; ein zweiter Lauf ist ein no-op bzw. reuse):
#   1. Geheimnisse in core.env (640 root:n8n): Passwoerter der Leserollen, Eingangs-Schluessel, Geheimnis des Dienstes kern; der
#      Sicherungs-Schluessel liegt in der Datenbank. Fremdes in der Datei bleibt stehen, auch N8N_API_KEY: Der Rueckweg auf eine Version mit
#      n8n braucht ihn.
#   2. Telegram-Basis: setMyCommands rollen-skopiert (aus dem core-`commands`-Block: Owner-Befehle via
#                      {type:chat}, Default-Befehle via {type:default}; je Scope sofort per getMyCommands
#                      verifiziert) + deleteWebhook (drop_pending_updates nur bei einem neuen Bot); Projekt-Profilbild,
#                      wenn der Bot sicher noch keins hat. Nachrichten holt der Dienst kern ab; ein stehender
#                      Webhook sperrte ihm getUpdates (409).
#   3. Owner-Person-Skelett: packages/core/db/util/util_seed_owner_skeleton.sql (family-Zeile; finance_profile
#                            legt das finance-Paket selbst an, context_skeletons) anlegen, falls fehlend. Muss
#                            existieren, bevor der Owner seinen Code eintippt — fn_consume_pairing_challenge
#                            mergt nur in eine bestehende Person (birth_date-Validator = Backstop). PII via
#                            psql-Variablen.
#   4. Owner-Pairing-Code  : nicht hier — _arm_owner_challenge armiert ihn erst im gefuehrten Ende
#                            (owner_connect.sh), wenn der Bot erreichbar ist; Code nur im Terminal, nie ueber
#                            Telegram. `/start <code>` -> Orchestrator-Pre-Router bindet role=owner.
#
# Liest Globals (provision.sh): N8N_USER, N8N_OWNER_ENV_FILE, REPO_ROOT, N8N_DB_NAME.
# Eingaben per Prozess-Env (override-first; Dev/Test aus dem .env-Test-Block, Release per TTY):
#   OWNER_FIRST_NAME / OWNER_LAST_NAME / OWNER_BIRTH_DATE (Skelett; fehlt -> Seed+Arm uebersprungen) ·
#   OWNER_LANGUAGE (Sprache fester Bot-Texte, default 'de') ·
#   OWNER_PERSONA (Bot-Charakter, default neutral; ungueltig -> neutral, nie Abbruch) ·
#   OWNER_PERSON_ID (default 'owner') · TELEGRAM_BOT_TOKEN (sonst Telegram-Schritt skip).

DB_SUPERUSER="${DB_SUPERUSER:-postgres}"

# psql als postgres-Superuser gegen die App-DB (Peer-Auth, identisch zu apply_schema).
_owner_psql() {
  pg_su_psql -v ON_ERROR_STOP=1 -X -d "$N8N_DB_NAME" "$@"
}

# _ensure_owner_env — core.env mit Kopf und Rechten anlegen, falls sie fehlt; jeder Schreiber setzt danach nur seine Schluessel (env_upsert).
_ensure_owner_env() {
  local envf="$N8N_OWNER_ENV_FILE"
  ensure_lifeagents_dir
  if [ ! -f "$envf" ]; then
    mkdir -p "$(dirname "$envf")"
    {
      printf '# Managed by lifeagents provisioning — Host/Core-Secrets + Nutzer-Eingaben.\n'
      printf '# Idempotenter Reuse via read_env_value. chmod 640 root:%s, nie ins Repo.\n' "$N8N_USER"
    } > "$envf"
  fi
  chmod 0640 "$envf" 2>/dev/null || true; chown "root:${N8N_USER}" "$envf" 2>/dev/null || true
}

# Die Host-Read-Only-Login-Rollen (core_ro/context_ro) brauchen ein Passwort: Der Dienst kern meldet sich damit ueber 127.0.0.1 + scram an
# (peer-Auth gilt nur am Unix-Socket fuer postgres). apply_schema legt sie als LOGIN ohne Passwort an -> hier wird es gesetzt (Superuser,
# generischer common-Helfer) und in /etc/lifeagents/core.env persistiert; von dort baut install_kern.sh die kern.env, ohne beide startet der
# Dienst nicht. Nur Host-Rollen: die Paket-Rollen <pkg>_rw/_ro mintet der per-Paket-Install
# selbst (pkg_lifecycle Stufe 4, eigene /etc/lifeagents/<pkg>.env) — vor der Rollen-Anlage gibt es sie noch nicht.
_provision_ro_secrets() {
  ensure_lifeagents_dir
  local envf; envf="$(lifeagents_env_file core)"
  if provision_role_password context_ro "$envf" CONTEXT_RO_PASSWORD; then
    ok "RO-Rolle context_ro: Passwort gesetzt (lifeagents/core.env)."
  else
    warn "context_ro-Passwort setzen fehlgeschlagen — der Dienst kern kann dann keine Kontexte lesen."
  fi
  # core_ro: Frei-SQL-Lesepfad der Core-Agenten (monitor/guide) — agent+core+finance read-only.
  if provision_role_password core_ro "$envf" CORE_RO_PASSWORD; then
    ok "RO-Rolle core_ro: Passwort gesetzt (lifeagents/core.env)."
  else
    warn "core_ro-Passwort setzen fehlgeschlagen — der Dienst kern kann dann nicht frei lesen."
  fi
}

# _ensure_bot_profile_photo <bot-token> — setzt das Projekt-Profilbild, wenn der Bot sicher noch keins hat, einmal je Bot.
#   Bot API (ab 9.4): setMyProfilePhoto mit InputProfilePhotoStatic (nur JPG, kein Wiederverwenden -> immer Upload per
#   multipart unter attach://<name>); getMe hat kein Bild-Feld, darum getUserProfilePhotos mit der eigenen Kennung.
#   Nie ueberschreiben: Upload nur bei einer eindeutigen 0. Jede Antwort, die keine ganze Zahl liefert, heisst „unklar“ ->
#   nichts tun, nichts merken, der naechste Lauf fragt neu. Merkdatei je Bot-Kennung (wie app-menu-chats): ein Bild, das der
#   Owner spaeter selbst loescht, bleibt geloescht; ein neuer Bot-Schluessel ergibt eine neue Kennung. Aus-Schalter
#   BOT_PROFILE_PHOTO=0 (Prozess-Env vor core.env, wie LLM_GATEWAY_KEEPALIVE_HOURS). Laeuft ueber _wire_telegram, also bei
#   Installation, Update, reconfigure und --unattended im selben Code. Best-effort: Fehler -> warn + rc 0, nie die.
#   Token nur ueber tg_api_curl (Config-Kanal), Antworten nie ausgeben. Quelle des Bildes: scripts/dev/render_bot_profile.ps1.
_ensure_bot_profile_photo() {
  local token="$1" sw img state id count res
  sw="${BOT_PROFILE_PHOTO:-}"
  [ -n "$sw" ] || sw="$(read_env_value "${N8N_OWNER_ENV_FILE:-${LIFEAGENTS_DIR:-/etc/lifeagents}/core.env}" BOT_PROFILE_PHOTO 2>/dev/null || true)"
  # Jeder andere gesetzte Wert als 1 ist eine Absage (off, false, no): lieber kein Bild als eines gegen den Wunsch.
  case "$sw" in ''|1) ;; *) log "Bot-Profilbild abgeschaltet (BOT_PROFILE_PHOTO)."; return 0 ;; esac
  need_cmd jq || { warn "jq fehlt -> Bot-Profilbild übersprungen."; return 0; }
  img="$(_pkg_dir)/core/build/bot_profile/bot_profile.jpg"
  [ -r "$img" ] || { warn "Bot-Profilbild: Datei fehlt im Paket — übersprungen."; return 0; }
  state="${LIFEAGENTS_DIR:-/etc/lifeagents}/bot-profile-photo"

  id="$(tg_api_curl "$token" getMe -fsS --max-time 10 2>/dev/null |
        jq -r 'if .ok == true and (.result.id | type) == "number" then .result.id else empty end' 2>/dev/null || true)"
  case "$id" in ''|*[!0-9]*) warn "Bot-Profilbild: Telegram-Antwort unklar (getMe) — nichts geändert, nächstes Update prüft neu."; return 0 ;; esac
  if grep -qxF "$id" "$state" 2>/dev/null; then log "Bot-Profilbild: für diesen Bot schon erledigt."; return 0; fi

  count="$(_bot_profile_photo_count "$token" "$id")"
  case "$count" in
    ''|*[!0-9]*) warn "Bot-Profilbild: Telegram-Antwort unklar (getUserProfilePhotos) — nichts geändert, nächstes Update prüft neu."; return 0 ;;
    0) ;;
    *) _bot_profile_photo_remember "$id" "$state"; ok "Bot-Profilbild: Bot hat schon ein Bild — bleibt unverändert."; return 0 ;;
  esac

  res="$(tg_api_curl "$token" setMyProfilePhoto -fsS --max-time 30 -X POST \
           -F 'photo={"type":"static","photo":"attach://profile"}' -F "profile=@${img};type=image/jpeg" 2>/dev/null |
         jq -r '.ok == true and .result == true' 2>/dev/null || true)"
  if [ "$res" != true ]; then
    warn "Bot-Profilbild nicht gesetzt (Token/Netz/Telegram?) — unkritisch, das nächste Update versucht es neu."
    return 0
  fi
  # Ab hier gemerkt, auch wenn die Kontrolle abweicht: lieber kein Bild als ein zweiter Upload ueber ein fremdes.
  _bot_profile_photo_remember "$id" "$state"
  count="$(_bot_profile_photo_count "$token" "$id")"
  case "$count" in
    ''|*[!0-9]*|0) warn "Bot-Profilbild gesetzt, die Kontrolle meldet es aber nicht (Cache?) — unkritisch, kein zweiter Versuch." ;;
    *) ok "Bot-Profilbild gesetzt." ;;
  esac
  return 0
}
# _bot_profile_photo_count <bot-token> <bot-id> -> Anzahl Bilder als ganze Zahl, leer = unklar. Immer rc 0. Body per String-
#   Verkettung um die numerisch gepruefte id (Muster _push_bot_commands, kein jq-Re-Parse).
_bot_profile_photo_count() {
  tg_api_curl "$1" getUserProfilePhotos -fsS --max-time 10 -X POST -H 'content-type: application/json' \
      --data "{\"user_id\":${2},\"limit\":1}" 2>/dev/null |
    jq -r 'if .ok == true and (.result.total_count | type) == "number" then .result.total_count else empty end' 2>/dev/null || true
}
# _bot_profile_photo_remember <bot-id> <datei> — Kennung merken. Scheitert das, schuetzt weiter die Abfrage bei Telegram.
_bot_profile_photo_remember() {
  { printf '%s\n' "$1" >>"$2" && chmod 0600 "$2"; } 2>/dev/null ||
    warn "Bot-Profilbild: Merkzeile nicht geschrieben — ein später selbst gelöschtes Bild käme beim nächsten Update zurück."
}

# _ensure_app_secret <bot-token> — Pruef-Schluessel der Mini-App = HMAC_SHA256(key="WebAppData", msg=Bot-Token)
#   (core.telegram.org/bots/webapps) nach core.app_secret (ACL wie core.backup_key). Bei jedem Install/Update neu
#   abgeleitet (_wire_telegram, eigener Schritt, nicht am Menue haengend) -> ein Token-Wechsel greift
#   sofort; geschrieben nur bei Aenderung. Token nur per stdin an openssl (printf = Builtin), der Schluessel nur per stdin
#   an psql — nie im argv. Best-effort: Fehler -> warn (die App lehnt dann mit no_secret/bad_signature ab).
#   Ergebnis APP_SECRET_CHANGED: 1 = angelegt oder geaendert, der Bot (oder sein Token) ist neu an dieser Installation; 0 = derselbe oder
#   unklar. _wire_telegram verwirft nur bei 1 wartende Nachrichten.
_ensure_app_secret() {
  local token="$1" key out
  APP_SECRET_CHANGED=0
  need_cmd openssl || { warn "openssl fehlt -> Schlüssel der Übersicht nicht gesetzt."; return 0; }
  key="$(printf '%s' "$token" | openssl dgst -sha256 -hmac 'WebAppData' -r 2>/dev/null | cut -c1-64)" || key=''
  printf '%s' "$key" | grep -qE '^[0-9a-f]{64}$' || { warn "Schlüssel der Übersicht nicht ableitbar (openssl) — die Übersicht lehnt bis zum nächsten Update ab."; return 0; }
  if out="$(printf "INSERT INTO core.app_secret (id, webapp_key) VALUES (TRUE, decode('%s', 'hex'))
ON CONFLICT (id) DO UPDATE SET webapp_key = EXCLUDED.webapp_key, updated_at = now()
WHERE core.app_secret.webapp_key IS DISTINCT FROM EXCLUDED.webapp_key
RETURNING 'changed';\n" "$key" |
     pg_su_psql -X -q -tA -v ON_ERROR_STOP=1 -d "$N8N_DB_NAME" 2>/dev/null)"; then
    [ "$out" != changed ] || APP_SECRET_CHANGED=1
    ok "Schlüssel der Übersicht (Mini-App) gesetzt."
  else
    warn "Schlüssel der Übersicht nicht gespeichert (DB) — die Übersicht lehnt bis zum nächsten Update ab."
  fi
  key=''
}

# Telegram-Basis: rollen-skopiertes BotFather-Menue (aus dem core-`commands`-Block) + alten Webhook loesen
# (der Dienst kern holt per getUpdates ab, das Telegram bei stehendem Webhook mit 409 ablehnt).
_wire_telegram() {
  [ -n "${TELEGRAM_BOT_TOKEN:-}" ] || { log "Kein TELEGRAM_BOT_TOKEN -> Telegram-Schritt uebersprungen."; return 0; }
  need_cmd curl || { warn "curl fehlt -> Telegram-Schritt uebersprungen."; return 0; }
  # Token steckt in der Bot-API-URL -> nur ueber tg_api_curl (Config-Kanal), nie im argv.

  # Pruef-Schluessel der Mini-App „Übersicht“ aus dem Token (eigener Schritt: haengt nicht an den Menue-Guards).
  _ensure_app_secret "$TELEGRAM_BOT_TOKEN"

  # Projekt-Profilbild, wenn der Bot sicher noch keins hat (eigener Schritt, nie fatal).
  _ensure_bot_profile_photo "$TELEGRAM_BOT_TOKEN" || true

  # BotFather-Menue rollen-getrennt aus dem einen Befehls-Block (Owner /help+/onboarding via {type:chat},
  # Default /help via {type:default}); je Scope sofort per getMyCommands verifiziert.
  _set_bot_command_menus "$TELEGRAM_BOT_TOKEN"

  # Wartende Nachrichten verwirft nur ein Bot, der neu an dieser Installation ist (APP_SECRET_CHANGED: Erstinstallation, Bot-Wechsel),
  # sonst ginge verloren, was man waehrend eines Updates schreibt. Bricht ein Lauf vor diesem Aufruf ab oder scheitert er dreimal, bleiben sie auch beim neuen Bot.
  local body='{}' done_note='was du dem Bot inzwischen schreibst, kommt an, sobald er wieder läuft'
  if [ "${APP_SECRET_CHANGED:-0}" = 1 ]; then body='{"drop_pending_updates":true}'; done_note='Bot neu verbunden oder Schlüssel geändert: ältere, noch wartende Nachrichten wurden gelöscht'; fi
  if tg_api_curl "$TELEGRAM_BOT_TOKEN" deleteWebhook -fsS --max-time 10 --retry 2 --retry-connrefused -X POST -H 'content-type: application/json' \
       --data "$body" >/dev/null 2>&1; then
    ok "Verbindung zu Telegram vorbereitet (${done_note})."
  else
    warn "Telegram hat gerade nicht geantwortet. Du musst nichts tun: Der Bot wird gleich noch einmal angemeldet. Klappt das nicht, kommt hier eine eigene Meldung."
  fi
}

# Owner-Person-Skelett seeden (idempotent: ON CONFLICT DO NOTHING). Ohne Identitaetsfelder kann der
# Owner spaeter nicht pairen (consume braucht die Person) -> dann ueberspringen + warnen.
_seed_owner_skeleton() {
  if [ -z "${OWNER_FIRST_NAME:-}" ] || [ -z "${OWNER_LAST_NAME:-}" ] || [ -z "${OWNER_BIRTH_DATE:-}" ]; then
    warn "OWNER_FIRST_NAME/OWNER_LAST_NAME/OWNER_BIRTH_DATE fehlen -> Owner-Skelett uebersprungen (ohne Name + Geburtsdatum kein Telegram-Pairing)."
    warn "  (Ohne vollstaendiges family-Skelett kann fn_consume_pairing_challenge nichts mergen — birth_date ist Validator-Gesetz.)"
    return 0
  fi
  local seed="$REPO_ROOT/packages/core/db/util/util_seed_owner_skeleton.sql"
  [ -f "$seed" ] || die "Seed fehlt: $seed (unvollstaendiges Paket)."

  # PII (Name/Geburtsdatum) ueber \set in einem 600-Treiber, nicht als -v (Prozessliste). Der
  # postgres-User liest die 600/postgres-eigene Treiberdatei; die Repo-Datei bleibt root-only.
  # shellcheck disable=SC2119  # psql_superuser_driver bewusst ohne extra psql-Args
  if {
        psql_setvar owner_first     "$OWNER_FIRST_NAME"
        psql_setvar owner_last      "$OWNER_LAST_NAME"
        psql_setvar owner_birth     "$OWNER_BIRTH_DATE"
        psql_setvar owner_language  "${OWNER_LANGUAGE:-de}"   # Sprache fester Texte (Textkatalog), Standard Deutsch
        psql_setvar owner_persona   "${OWNER_PERSONA:-neutral}"   # Bot-Charakter (Skelett schreibt nur gueltige, nie neutral)
        psql_setvar owner_person_id "${OWNER_PERSON_ID:-owner}"
        cat "$seed"
      } | psql_superuser_driver; then
    ok "Owner-Person-Skelett gesichert (family)."
  else
    warn "Owner-Skelett-Seed fehlgeschlagen — Telegram-Pairing ist so nicht moeglich (Details im Protokoll)."
  fi
}

# _arm_owner_challenge <code> [person_id] — Owner-Pairing-Code in der DB armieren; das jsonb-Ergebnis von
# fn_arm_pairing_challenge ({ok, expires_at} bzw. {ok:false, reason}) auf stdout. Zeigt nichts an — die
# Anzeige (Deep-Link + Warten) macht owner_connect_guided am Ende des Laufs, wenn der Bot erreichbar ist
# (mitten im Lauf waere der Code vor der Webhook-Aktivierung bis zum Ende abgelaufen). fn_arm guardt selbst:
# bereits gepairter Owner -> {ok:false}; ein neuer Code ersetzt eine offene Owner-Challenge. Mit person_id
# gilt der Code nur dieser Hauptperson (die andere darf verbunden sein). Code via \set im 600-Treiber (nie als -v / argv).
_arm_owner_challenge() {
  { psql_setvar code "$1"; psql_setvar person "${2:-}"
    printf "SELECT agent.fn_arm_pairing_challenge(jsonb_build_object('role','owner','challenge', :'code', 'person_id', :'person'));\n"
  } | psql_superuser_driver -At 2>/dev/null || true
}

# core.backup_key-Backup-Key sicherstellen: generiert einen backup_encryption_key, falls noch keiner
# da ist (ON CONFLICT DO NOTHING — nie rotieren, sonst werden bereits erstellte Export-Backups
# unentschluesselbar). Lebt sync-frei in der DB (packages/core/CLAUDE.md Backup/Restore), ACL-gefenct gegen
# die Leserollen. Generiert via rand_hex; Wert nur ueber den 600-Treiber (Secret, kein argv-Leak).
# BACKUP_KEY_NEW=1, wenn dieser Lauf den Schluessel angelegt hat (RETURNING liefert nur dann eine Zeile) -> der End-Recap
# zeigt einmal das Notfallblatt (provision.sh _recap_backup_kit). Prozess-Variable, nie exportiert.
# shellcheck disable=SC2034  # gelesen von provision.sh _recap_backup_kit (im selben Prozess gesourct)
BACKUP_KEY_NEW=0
_ensure_backup_secret() {
  local val out; val="$(rand_hex 32)"
  if out="$( { psql_setvar bkey "$val"
       printf "INSERT INTO core.backup_key(key, value) VALUES ('backup_encryption_key', :'bkey') ON CONFLICT (key) DO NOTHING RETURNING 1;\n"
     } | psql_superuser_driver -tA -q 2>/dev/null)"; then
    # shellcheck disable=SC2034  # gelesen von provision.sh _recap_backup_kit
    if [ "$out" = 1 ]; then BACKUP_KEY_NEW=1; fi
    ok "core.backup_key backup_encryption_key sichergestellt (generiert, falls fehlend; bestehender unberuehrt)."
  else
    warn "core.backup_key backup_encryption_key konnte nicht gesetzt werden — provision.sh erneut laufen lassen (bzw. den Key als Credential-Owner direkt per psql in core.backup_key eintragen); Export/Restore bleibt bis dahin ungenutzt."
  fi
}

# Eingangs-Schluessel INGRESS_ID_KEY: Aus ihm leitet deploy_workflows.sh (_app_path) die geheime Adresse der Uebersicht ab, die Werte im Repo sind
# oeffentlich. Einmal erzeugen, nie rotieren (sonst zeigt jeder verschickte Knopf ins Leere); Wert nur ueber env_upsert (kein argv).
_ensure_ingress_id_key() {
  if [ -n "$(read_env_value "$N8N_OWNER_ENV_FILE" INGRESS_ID_KEY || true)" ]; then return 0; fi
  env_upsert "$N8N_OWNER_ENV_FILE" INGRESS_ID_KEY "$(rand_hex 32)"
  chmod 0640 "$N8N_OWNER_ENV_FILE" 2>/dev/null || true; chown "root:${N8N_USER}" "$N8N_OWNER_ENV_FILE" 2>/dev/null || true
  ok "Eingangs-Schlüssel erzeugt (core.env) — die Adresse der Übersicht ist je Installation geheim."
}

# Geheimnis des Dienstes kern (Kopf x-kern-secret): einmal erzeugen, nie rotieren.
_ensure_kern_secret() {
  if [ -z "$(read_env_value "$N8N_OWNER_ENV_FILE" KERN_SECRET || true)" ]; then
    env_upsert "$N8N_OWNER_ENV_FILE" KERN_SECRET "$(rand_hex 32)"
    chmod 0640 "$N8N_OWNER_ENV_FILE" 2>/dev/null || true; chown "root:${N8N_USER}" "$N8N_OWNER_ENV_FILE" 2>/dev/null || true
    ok "Geheimnis des Dienstes kern erzeugt (core.env)."
  fi
}

bootstrap_owner() {
  [ -n "${N8N_DB_NAME:-}" ] || die "N8N_DB_NAME nicht gesetzt."
  require_su_tools

  log "Owner-Bootstrap (RO-Rollen + Backup-Key + Telegram-Basis + Owner-Skelett) ..."
  _ensure_owner_env
  _provision_ro_secrets
  _ensure_backup_secret    # core.backup_key Backup-Key (idempotent, nie ueberschrieben)
  _ensure_ingress_id_key
  _ensure_kern_secret
  _wire_telegram
  _seed_owner_skeleton
  # Der Pairing-Code kommt erst im gefuehrten Ende (owner_connect_guided), sobald der Bot erreichbar ist.
  # Ohne TTY: `lifeagents household pair-owner` (derselbe Ablauf).
  ok "Owner-Bootstrap abgeschlossen."
}
