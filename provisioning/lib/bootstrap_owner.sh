# bootstrap_owner.sh — Owner-Bootstrap + Erstidentitaet (Owner-Person-Skelett).
# Gesourct von provision.sh; definiert bootstrap_owner(). Laeuft nach apply_schema und vor der
# (API-Key-gegateten) Credential-/Workflow-Injektion — der hier gemintete N8N_API_KEY ist deren Tor.
#
# Owner-Mechanismus:
#   Der Owner wird ueber n8ns internen Setup-Flow eingerichtet — `POST /rest/owner/setup`
#   (firstName/lastName/email/password) -> Session-Cookie -> `POST /rest/api-keys`. Das ist der Pfad des
#   Setup-Assistenten und damit versionsstabil.
#   Verworfen: N8N_INSTANCE_OWNER_MANAGED_BY_ENV (+ bcrypt-Hash). Recherche (n8n PR #27859): managed-env
#   provisioniert den Owner nur beim allerersten Boot und no-opt still, wenn die Vars erst nach dem ersten
#   Start dazukommen — genau die Reihenfolge in provision.sh (n8n startet in install_n8n, core.env entstand
#   erst danach) -> Mint-Login 401 -> Deploy blockiert. `/rest/owner/setup` haengt an keinem Boot-Timing:
#   n8n bootet im Setup-Pending-Zustand, der Bootstrap richtet den Owner danach ein.
#
# Schritte (jeder idempotent + guarded; ein zweiter Lauf ist ein no-op bzw. reuse):
#   1. n8n-API-Key  : Override-first (N8N_API_KEY aus der Env oder bereits in core.env -> reuse, kein
#                     erneutes Minten = keine dangling Keys). Sonst Session beschaffen — erst `/rest/login`
#                     (Owner existiert schon, z.B. Re-Run mit gepinntem Passwort), sonst
#                     `/rest/owner/setup` (frische Instanz) -> Cookie -> `POST /rest/api-keys`. Resilient:
#                     jeder Fehlschlag -> warn + skip (die Cred-/Workflow-Injektion ist auf N8N_API_KEY
#                     gegatet, faellt sauber aus). Persistiert in core.env (640 root:n8n) fuer den
#                     idempotenten Reuse.
#   2. Telegram-Basis: setMyCommands rollen-skopiert (aus dem core-`commands`-Block: Owner-Befehle via
#                      {type:chat}, Default-Befehle via {type:default}; je Scope sofort per getMyCommands
#                      verifiziert) + deleteWebhook (drop_pending_updates nur bei einem neuen Bot); Projekt-Profilbild,
#                      wenn der Bot sicher noch keins hat. Den eigentlichen setWebhook mit secret_token
#                      managt n8n selbst beim Aktivieren des Telegram-Trigger-Workflows; ein manueller
#                      setWebhook hier wuerde von n8ns Aktivierung ueberschrieben.
#   3. Owner-Person-Skelett: packages/core/db/util/util_seed_owner_skeleton.sql (family-Zeile; finance_profile
#                            legt das finance-Paket selbst an, context_skeletons) anlegen, falls fehlend. Muss
#                            existieren, bevor der Owner seinen Code eintippt — fn_consume_pairing_challenge
#                            mergt nur in eine bestehende Person (birth_date-Validator = Backstop). PII via
#                            psql-Variablen.
#   4. Owner-Pairing-Code  : nicht hier — _arm_owner_challenge armiert ihn erst im gefuehrten Ende
#                            (owner_connect.sh), wenn der Bot erreichbar ist; Code nur im Terminal, nie ueber
#                            Telegram. `/start <code>` -> Orchestrator-Pre-Router bindet role=owner.
#
# Liest Globals (provision.sh): N8N_USER, N8N_OWNER_ENV_FILE, N8N_PORT, N8N_URL, PROFILE,
#   UNATTENDED, DOMAIN, REPO_ROOT, N8N_DB_NAME.
# Eingaben per Prozess-Env (override-first; Dev/Test aus dem .env-Test-Block, Release per TTY):
#   N8N_OWNER_EMAIL (default owner@<DOMAIN|example.com>) · N8N_OWNER_PASSWORD (sonst generiert, n8n-konform) ·
#   OWNER_FIRST_NAME / OWNER_LAST_NAME / OWNER_BIRTH_DATE (Skelett; fehlt -> Seed+Arm uebersprungen) ·
#   OWNER_LANGUAGE (Sprache fester Bot-Texte, default 'de') ·
#   OWNER_PERSONA (Bot-Charakter, default neutral; ungueltig -> neutral, nie Abbruch) ·
#   OWNER_PERSON_ID (default 'owner') · TELEGRAM_BOT_TOKEN (sonst Telegram-Schritt skip) ·
#   N8N_API_KEY (sonst minten).

DB_SUPERUSER="${DB_SUPERUSER:-postgres}"

# psql als postgres-Superuser gegen die n8n-DB (Peer-Auth, identisch zu apply_schema).
_owner_psql() {
  pg_su_psql -v ON_ERROR_STOP=1 -X -d "$N8N_DB_NAME" "$@"
}

# n8n-Passwort-Policy (passwordSchema in n8n): 8–64 Zeichen, >=1 Ziffer, >=1 Grossbuchstabe. Verletzung ->
# /rest/owner/setup 400 (still). 0 = konform.
_owner_password_ok() {
  local p="$1"
  [ "${#p}" -ge 8 ] && [ "${#p}" -le 64 ] || return 1
  printf '%s' "$p" | grep -q '[0-9]' || return 1
  printf '%s' "$p" | grep -q '[A-Z]' || return 1
  return 0
}

# Owner-Credentials aufloesen (Email + Klartext-Passwort; /rest/owner/setup hasht selbst).
# Default-Email muss ein FQDN sein: n8ns /rest/owner/setup validiert per zod-`.email()` und lehnt
# `owner@localhost` ab ("Invalid email"). Mit Domain -> owner@<domain>, sonst valider Platzhalter.
# Das generierte Passwort ist policy-konform by construction (rand_hex liefert nur Kleinbuchstaben+Ziffern,
# Prefix 'Pw' + Suffix-Ziffer ergaenzen Gross/Ziffer); ein per Env gepinntes Passwort wird gegen die Policy
# geprueft und bei Verstoss klar gewarnt (sonst opaker 400).
_resolve_owner_creds() {
  OWNER_EMAIL="${N8N_OWNER_EMAIL:-owner@${DOMAIN:-example.com}}"
  OWNER_FIRST="${OWNER_FIRST_NAME:-Owner}"
  OWNER_LAST="${OWNER_LAST_NAME:-Account}"
  OWNER_PLAINTEXT="${N8N_OWNER_PASSWORD:-Pw$(rand_hex 12)7}"
  if [ -n "${N8N_OWNER_PASSWORD:-}" ] && ! _owner_password_ok "$OWNER_PLAINTEXT"; then
    warn "N8N_OWNER_PASSWORD verletzt n8ns Policy (8–64 Zeichen, >=1 Ziffer, >=1 Grossbuchstabe) -> Owner-Setup wird 400en. Bitte korrigieren."
  fi
}

_bootstrap_wait_health() {
  wait_n8n_health && return 0
  warn "n8n /healthz antwortet noch nicht — Owner-/API-Schritte koennen nachlaufen."
  return 1
}

# Body + HTTP-Code einer JSON-POST gegen die interne REST-API holen. Gibt "<body>\n<code>" aus
# (Cookie -> Jar via -c). Ohne -f: der 4xx-Body (Validierungsfehler) wird gebraucht. Der Body
# eines Fehlers enthaelt nur Validierungstext (kein Secret) -> loggbar; Erfolg wird nie geloggt.
_owner_post() {
  local jar="$1" path="$2" data="$3"
  # Body (enthaelt das Owner-Passwort) ueber den curl-Config-Kanal, nie im argv (curl_secret).
  curl_cfg data "$data" | curl_secret -sS --max-time 15 -c "$jar" -o - -w '\n%{http_code}' -X POST "${N8N_URL}${path}" \
       -H 'content-type: application/json' 2>/dev/null || true
}

# Bestehenden Owner einloggen -> Session-Cookie in den Jar. 0 = Login ok (Owner existiert),
# !=0 = Login fehlgeschlagen (z.B. frische Instanz ohne Owner -> 401). Still (erwarteter Fall).
_owner_login() {
  local jar="$1" resp code
  resp="$(_owner_post "$jar" /rest/login \
            "$(LA_C_P="$OWNER_PLAINTEXT" jq -nc --arg e "$OWNER_EMAIL" '{emailOrLdapLoginId:$e, password:env.LA_C_P}')")"
  code="$(printf '%s' "$resp" | tail -n1)"
  [ "$code" = "200" ]
}

# Frische Instanz: Owner via n8ns internem Setup-Endpoint anlegen -> Session-Cookie in den Jar.
# 0 = eingerichtet, !=0 = fehlgeschlagen
# (z.B. Owner schon vorhanden -> 400, Passwort-Policy/Email-Format) -> Grund (Body) in den warn.
_owner_setup() {
  local jar="$1" resp code body
  resp="$(_owner_post "$jar" /rest/owner/setup \
            "$(LA_C_P="$OWNER_PLAINTEXT" jq -nc --arg e "$OWNER_EMAIL" --arg f "$OWNER_FIRST" --arg l "$OWNER_LAST" \
                 '{email:$e, firstName:$f, lastName:$l, password:env.LA_C_P}')")"
  code="$(printf '%s' "$resp" | tail -n1)"
  if [ "$code" = "200" ] || [ "$code" = "201" ]; then
    ok "n8n-Owner via /rest/owner/setup eingerichtet (${OWNER_EMAIL})."
    # shellcheck disable=SC2034  # liest display_install_recap (provision.sh): das generierte Passwort gilt NUR in diesem Lauf
    OWNER_SETUP_DONE=1
    return 0
  fi
  body="$(printf '%s' "$resp" | sed '$d')"
  warn "owner/setup HTTP ${code:-?}: ${body}"
  return 1
}

# Den n8n-API-Key in /etc/lifeagents/core.env persistieren (640 root:n8n) — per-Key-Upsert (env_upsert),
# damit die Nutzer-Eingaben von release_inputs in derselben Datei nicht geclobbert werden (ein Schreiber
# je Key, kein Whole-File-Write). Die RO-Rollen-Passwoerter persistiert
# provision_role_password selbst. core.env ist keine n8n-Config (n8n ignoriert die Keys); EnvironmentFile=-
# der Unit toleriert unbekannte Keys.
_persist_owner_env() {
  local envf="$N8N_OWNER_ENV_FILE"
  ensure_lifeagents_dir
  if [ ! -f "$envf" ]; then
    mkdir -p "$(dirname "$envf")"
    {
      printf '# Managed by lifeagents provisioning — Host/Core-Secrets + Nutzer-Eingaben.\n'
      printf '# Keine n8n-Config; idempotenter Reuse via read_env_value. chmod 640 root:%s, nie ins Repo.\n' "$N8N_USER"
    } > "$envf"
    chmod 0640 "$envf" 2>/dev/null || true; chown "root:${N8N_USER}" "$envf" 2>/dev/null || true
  fi
  if [ -n "${N8N_API_KEY:-}" ]; then env_upsert "$envf" N8N_API_KEY "$N8N_API_KEY"; fi
  chmod 0640 "$envf" 2>/dev/null || true; chown "root:${N8N_USER}" "$envf" 2>/dev/null || true
}

# Bestehende Host-Secrets aus core.env in die Env zurueckladen (Reuse), falls nicht schon per
# Prozess-Env gesetzt — damit ein Re-Run dieselben Werte wiederverwendet (kein Rotieren). Host-only
# (API-Key + core_ro/context_ro-PW); die Paket-Passwoerter liegen in /etc/lifeagents/<pkg>.env und
# laedt der per-Paket-Install. Nur if-Form (set-e-Falle, leerer Wert).
_load_owner_env_state() {
  local v
  if [ -z "${N8N_API_KEY:-}" ]; then
    v="$(read_env_value "$N8N_OWNER_ENV_FILE" N8N_API_KEY || true)"
    if [ -n "$v" ]; then N8N_API_KEY="$v"; export N8N_API_KEY; fi
  fi
  if [ -z "${CONTEXT_RO_PASSWORD:-}" ]; then
    v="$(read_env_value "$N8N_OWNER_ENV_FILE" CONTEXT_RO_PASSWORD || true)"
    if [ -n "$v" ]; then CONTEXT_RO_PASSWORD="$v"; fi
  fi
  if [ -z "${CORE_RO_PASSWORD:-}" ]; then
    v="$(read_env_value "$N8N_OWNER_ENV_FILE" CORE_RO_PASSWORD || true)"
    if [ -n "$v" ]; then CORE_RO_PASSWORD="$v"; fi
  fi
}

# Die Host-Read-Only-Login-Rollen (core_ro/context_ro) brauchen ein Passwort, damit n8n sie ueber
# 127.0.0.1 + scram nutzen kann (peer-Auth gilt nur am Unix-Socket fuer postgres). apply_schema legt
# sie als LOGIN ohne Passwort an -> hier wird es gesetzt (Superuser, generischer common-Helfer) und in
# /etc/lifeagents/core.env persistiert + als CORE_RO_PASSWORD/CONTEXT_RO_PASSWORD an inject_credentials
# gereicht. Nur Host-Rollen: die Paket-Rollen <pkg>_rw/_ro mintet der per-Paket-Install
# selbst (pkg_lifecycle Stufe 4, eigene /etc/lifeagents/<pkg>.env) — vor der Rollen-Anlage gibt es sie noch nicht.
# Ohne diesen Schritt verweisen die Core-Postgres-Nodes (Pairing-Pre-Router, Frei-SQL-Lesepfad der
# Core-Agenten unter core_ro, load_context unter context_ro) auf eine nicht existente Credential.
_provision_ro_secrets() {
  ensure_lifeagents_dir
  local envf; envf="$(lifeagents_env_file core)"
  if provision_role_password context_ro "$envf" CONTEXT_RO_PASSWORD; then
    ok "RO-Rolle context_ro: Passwort gesetzt (lifeagents/core.env) + an die Credential-Injektion gereicht."
  else
    warn "context_ro-Passwort setzen fehlgeschlagen -> Lese-Credential 'agent.core_contexts read-only' wird uebersprungen."
  fi
  # core_ro: Frei-SQL-Lesepfad der Core-Agenten (monitor/guide) — agent+core+finance read-only.
  if provision_role_password core_ro "$envf" CORE_RO_PASSWORD; then
    ok "RO-Rolle core_ro: Passwort gesetzt (lifeagents/core.env) + an die Credential-Injektion gereicht."
  else
    warn "core_ro-Passwort setzen fehlgeschlagen -> Lese-Credential 'core read-only' wird uebersprungen."
  fi
}

# N8N_API_KEY ueber die interne REST-API minten (kein Public-Endpoint dafuer). Session beschaffen
# (Login oder Owner-Setup) -> POST /rest/api-keys. Bewusst resilient: jeder Fehlschlag -> warn +
# skip (die Cred-/Workflow-Injektion ist auf N8N_API_KEY gegatet und faellt dann sauber aus).
_mint_api_key() {
  # Override-first: schon vorhanden -> nichts tun.
  if [ -n "${N8N_API_KEY:-}" ]; then ok "N8N_API_KEY aus der Env uebernommen (kein Minten)."; export N8N_API_KEY; return 0; fi
  local existing; existing="$(read_env_value "$N8N_OWNER_ENV_FILE" N8N_API_KEY || true)"
  if [ -n "$existing" ]; then N8N_API_KEY="$existing"; export N8N_API_KEY; ok "N8N_API_KEY aus core.env reused."; return 0; fi

  need_cmd curl || { warn "curl fehlt -> API-Key-Minten uebersprungen."; return 1; }
  need_cmd jq   || { warn "jq fehlt -> API-Key-Minten uebersprungen (Dev/Test installiert jq)."; return 1; }
  _bootstrap_wait_health || true

  local jar; jar="$(mktemp /tmp/n8n_owner_cookies.XXXXXX)"; chmod 600 "$jar"   # Session-Cookie nie world-readable
  # Session beschaffen: erst Login (Owner existiert), sonst Owner-Setup (frische Instanz).
  if _owner_login "$jar"; then
    log "Bestehender n8n-Owner eingeloggt."
  elif _owner_setup "$jar"; then
    :
  else
    rm -f "$jar"
    warn "Keine n8n-Session (Login + Owner-Setup fehlgeschlagen, Grund oben) -> API-Key nicht geminted."
    return 1
  fi

  # Scopes sind in n8n 2.x Pflicht im CreateApiKeyRequestDto. Die fuer den Owner gueltige Liste
  # liefert n8n selbst -> GET /rest/api-keys/scopes (versionsfest, wie es die UI macht).
  # Voller Owner-Scope = Vollzugriff (Community erzwingt Scopes nicht, aber das DTO verlangt das Array).
  local scopes
  scopes="$(curl -sS --max-time 10 -b "$jar" "${N8N_URL}/rest/api-keys/scopes" 2>/dev/null | jq -c '.data // .' 2>/dev/null || true)"
  case "$scopes" in ''|null) scopes='[]' ;; esac

  # API-Key anlegen. Antwort-Form variiert je n8n-Version -> mehrere Felder probieren.
  # -w fuer den HTTP-Code (Diagnose); ein 2xx-Body kann den Key enthalten -> nur Fehler-Body loggen.
  local resp code key
  resp="$(curl -sS --max-time 10 -b "$jar" -o - -w '\n%{http_code}' -X POST "${N8N_URL}/rest/api-keys" \
              -H 'content-type: application/json' \
              --data "$(jq -nc --argjson s "$scopes" '{label:"life-agents-provisioning", expiresAt:null, scopes:$s}')" 2>/dev/null || true)"
  rm -f "$jar"
  code="$(printf '%s' "$resp" | tail -n1)"
  key="$(printf '%s' "$resp" | sed '$d' | jq -r '.data.rawApiKey // .data.apiKey // .rawApiKey // .apiKey // empty' 2>/dev/null || true)"
  if [ -z "$key" ]; then
    local fbody; fbody="$(printf '%s' "$resp" | sed '$d')"
    case "$code" in 2*) fbody="" ;; esac   # 2xx-Body kann den Key enthalten -> nie loggen
    resp=""
    warn "API-Key nicht erhalten (HTTP ${code:-?})${fbody:+: $fbody} -> Cred-/Workflow-Deploy uebersprungen."
    return 1
  fi
  resp=""   # die Roh-Antwort enthaelt den Key -> nie loggen
  N8N_API_KEY="$key"; export N8N_API_KEY
  # Persistenz: _persist_owner_env (Aufruf in bootstrap_owner).
  ok "n8n-API-Key geminted."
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

# Telegram-Basis: rollen-skopiertes BotFather-Menue (aus dem core-`commands`-Block) + alten Webhook loesen.
# Den produktiven setWebhook (URL + secret_token) setzt n8n selbst, sobald der Telegram-Trigger-Workflow
# aktiviert wird (deploy_workflows). Ein manueller setWebhook hier liefe ihm voraus und wuerde ueberschrieben
# -> nur das Menue + deleteWebhook. Den secret_token macht _ensure_ingress_id_key je Instanz geheim
# (deploy_workflows leitet die ids ab).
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

  # Einen ggf. veralteten Webhook loesen; n8n registriert ihn beim Trigger-Activate frisch (Webhook-Profil) bzw. Long-Polling
  # kann dann getUpdates nutzen (Dev). Wartende Nachrichten verwirft nur ein Bot, der neu an dieser Installation ist
  # (APP_SECRET_CHANGED: Erstinstallation, Bot-Wechsel), sonst ginge verloren, was man waehrend eines Updates schreibt. Dazu gehoert
  # typeVersion 1.2 des Telegram-Triggers (agent.orchestrator.ps1). Bricht ein Lauf vor diesem Aufruf ab oder scheitert er dreimal, bleiben sie auch beim neuen Bot.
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

# Eingangs-Schluessel INGRESS_ID_KEY sicherstellen: n8n prueft echte Telegram-Zustellungen ueber
# secret_token = <workflowId>_<nodeId> auf der Route <webhookId>/webhook — im Repo build-stabil und damit oeffentlich.
# deploy_workflows leitet beide ids des telegramTrigger je Instanz aus diesem Schluessel ab. Einmal erzeugen, nie
# rotieren (sonst re-registriert jeder Deploy den Webhook neu); Wert nur ueber env_upsert (kein argv).
_ensure_ingress_id_key() {
  if [ -n "$(read_env_value "$N8N_OWNER_ENV_FILE" INGRESS_ID_KEY || true)" ]; then return 0; fi
  env_upsert "$N8N_OWNER_ENV_FILE" INGRESS_ID_KEY "$(rand_hex 32)"
  chmod 0640 "$N8N_OWNER_ENV_FILE" 2>/dev/null || true; chown "root:${N8N_USER}" "$N8N_OWNER_ENV_FILE" 2>/dev/null || true
  ok "Eingangs-Schlüssel erzeugt (core.env) — die Telegram-Eingangsadresse ist je Installation geheim."
}

# Geheimnis des Dienstes kern (Kopf x-kern-secret): einmal erzeugen, nie rotieren. Der Export gilt auch fuer ein vorhandenes:
# inject_credentials liest nur die Umgebung und legte sonst den Platzhalter an.
_ensure_kern_secret() {
  if [ -z "$(read_env_value "$N8N_OWNER_ENV_FILE" KERN_SECRET || true)" ]; then
    env_upsert "$N8N_OWNER_ENV_FILE" KERN_SECRET "$(rand_hex 32)"
    chmod 0640 "$N8N_OWNER_ENV_FILE" 2>/dev/null || true; chown "root:${N8N_USER}" "$N8N_OWNER_ENV_FILE" 2>/dev/null || true
    ok "Geheimnis des Dienstes kern erzeugt (core.env)."
  fi
  KERN_SECRET="$(read_env_value "$N8N_OWNER_ENV_FILE" KERN_SECRET || true)"; export KERN_SECRET
}

bootstrap_owner() {
  [ -n "${N8N_DB_NAME:-}" ] || die "N8N_DB_NAME nicht gesetzt."
  [ -n "${N8N_URL:-}" ]     || die "N8N_URL nicht gesetzt."
  require_su_tools

  log "Owner-Bootstrap (Owner-Setup + API-Key + RO-Rollen + Backup-Key + Telegram-Basis + Pairing) ..."
  _load_owner_env_state    # Reuse bestehender Secrets (API-Key + RO-Passwoerter) aus core.env
  _resolve_owner_creds
  _provision_ro_secrets    # RO-Rollen-Passwoerter setzen + fuer inject_credentials exportieren
  _ensure_backup_secret    # core.backup_key Backup-Key (idempotent, nie ueberschrieben)
  _mint_api_key || true
  _persist_owner_env       # N8N_API_KEY nach core.env (die RO-Passwoerter schreibt provision_role_password)
  _ensure_ingress_id_key   # geheime Telegram-Eingangs-ids je Instanz (deploy_workflows)
  _ensure_kern_secret
  _wire_telegram
  _seed_owner_skeleton
  # Der Pairing-Code kommt erst im gefuehrten Ende (owner_connect_guided), sobald der Bot erreichbar ist.
  # Ohne TTY: `lifeagents household pair-owner` (derselbe Ablauf).
  ok "Owner-Bootstrap abgeschlossen."
}
