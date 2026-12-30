# telegram_cli.sh — alles am Telegram-Bot, was der Host selbst setzt: Aufrufe der Bot-API (_tg_post, _tg_upload), Befehlsmenue, Bot-Name,
# Uebersicht-Knopf, dazu `lifeagents telegram <verb>`: Wartung am Bot, die kein Paket und keine Person betrifft.
# Gesourct von provision.sh und templates/lifeagents.tpl nach common.sh; relink braucht dazu install_kern.sh und owner_connect.sh.
#
# Verben:
#   release-webhook   Webhook des Bots loesen (deleteWebhook, ohne drop_pending_updates). Die Start-App ruft das vor dem
#                     Abbau des Docker-Verbunds, damit der Bot nicht auf eine tote Adresse zeigt
#                     (provisioning/desktop/core/src/contract.rs, MasterCmd::ReleaseWebhook).
#   relink            Bot wieder mit DIESER Installation verbinden: Webadresse loesen (Wartendes bleibt), Dienst kern neu starten
#                     (sonst bemerkt er das Loesen erst bei seiner naechsten Pruefung), warten, bis er Nachrichten abholt.
#                     Nur auf Zuruf, nie im Hintergrund: zwei Systeme mit demselben Bot nahmen ihn sich sonst gegenseitig weg.
#                     Schon verbunden = nichts tun.
# Exit: 0 = Webhook gelost oder nichts zu loesen (kein Bot-Schluessel); 1 = Telegram nicht erreichbar/abgelehnt
#   (Grund auf stderr, nie der Schluessel); 2 = unbekanntes Verb. Die App wertet nur 0 gegen != 0 aus.
#   relink: 0 = verbunden oder schon verbunden; 1 = Voraussetzung fehlt, Telegram lehnt ab oder der Dienst empfaengt danach nicht.
# Der Schluessel kommt wie bei den anderen Telegram-Aufrufen aus TELEGRAM_BOT_TOKEN bzw. core.env (owner_tg_token);
# im Docker-Verbund liegt core.env im master an derselben Stelle (LIFEAGENTS_DIR).

telegram_usage() {
  cat >&2 <<'USAGE'
lifeagents telegram — Wartung am Telegram-Bot.

Usage: lifeagents telegram <verb>

  release-webhook   Webhook des Bots loesen (deleteWebhook); Exit 0 = geloest oder nichts zu loesen.
  relink            Bot wieder mit dieser Installation verbinden (wenn er keine Nachrichten empfaengt, z. B. weil ein anderes
                    System denselben Bot nutzt); aendert nichts, wenn er schon verbunden ist.
  help              Diese Hilfe.
USAGE
}

telegram_cmd_release_webhook() {
  local token; token="$(owner_tg_token)"
  if [ -z "$token" ]; then
    log "Kein Telegram-Bot-Schluessel hinterlegt -> kein Webhook zu loesen."
    return 0
  fi
  if _tg_post "$token" deleteWebhook '{}'; then
    [ -z "$TG_RETRIED" ] || note "Webhook loesen: erster Versuch scheiterte (${TG_RETRIED}), zweiter gelungen."
    ok "Telegram-Webhook geloest."
    return 0
  fi
  warn "Telegram-Webhook nicht geloest: ${TG_ERR}"
  return 1
}

telegram_cmd_relink() {
  local TELEGRAM_BOT_TOKEN="${TELEGRAM_BOT_TOKEN:-}" doc; doc="$(rt_master_cli_hint) doctor"
  TELEGRAM_BOT_TOKEN="$(owner_tg_token)"
  if [ -z "$TELEGRAM_BOT_TOKEN" ]; then
    warn "Kein Telegram-Bot-Schlüssel hinterlegt, es gibt keinen Bot zu verbinden. Nachtragen: $(rt_master_cli_hint tty) reconfigure core"
    return 1
  fi
  if kern_receives; then ok "Der Bot ist schon mit dieser Installation verbunden — nichts geändert."; return 0; fi
  update_lock_acquire 30 || { warn "Gerade läuft ein Update oder eine Sicherung — bitte in ein paar Minuten noch einmal."; return 1; }
  if _kern_leave_alone; then return 1; fi   # sagt selbst, was zu tun ist
  log "Der Bot wird mit dieser Installation verbunden. Nutzt ein anderes System denselben Bot, bekommt es danach keine Nachrichten mehr. Wartende Nachrichten bleiben erhalten."
  _tg_post "$TELEGRAM_BOT_TOKEN" deleteWebhook '{}' || { warn "Telegram hat nicht geantwortet oder abgelehnt (${TG_ERR}). Internetverbindung prüfen, dann diesen Befehl noch einmal eingeben."; return 1; }
  svc_restart "$KERN_UNIT_NAME" 2>/dev/null || { warn "Der Dienst kern ließ sich nicht neu starten. Was fehlt, zeigt: ${doc}"; return 1; }
  # 90 s wie install_kern.
  if _kern_wait 90 kern_receives; then ok "Der Bot ist wieder mit dieser Installation verbunden."; return 0; fi
  _oc_reachable || { [ "$_OC_PROBLEM" = not_running ] && doc=''; warn "$(_oc_problem_text)${doc:+ Was fehlt, zeigt: ${doc}}"; }
  return 1
}

telegram_cli() {
  local verb="${1:-help}"; [ "$#" -gt 0 ] && shift || true
  case "$verb" in
    release-webhook) telegram_cmd_release_webhook "$@" ;;
    relink) telegram_cmd_relink "$@" ;;
    help|--help|-h) telegram_usage ;;
    *) telegram_usage; printf '\nlifeagents telegram: unbekanntes Verb: %s\n' "$verb" >&2; return 2 ;;
  esac
}

# === Telegram-Befehlsmenue (BotFather setMyCommands) — folgt den aktiven Paketen, je Katalogsprache ===============
# Hier (nicht in bootstrap_owner.sh), weil jeder Arm, der Pakete installiert/schaltet (provision.sh,
# `lifeagents package|household|backup`), telegram_cli.sh sourct.
#
# Textkatalog (docs/package-contract.md §3.11): Telegram waehlt das Menue im Privatchat in der Reihenfolge
# Chat+language_code -> Chat -> AllPrivateChats(+lc) -> Default+language_code -> Default
# (core.telegram.org/bots/api#determining-list-of-commands). Bei uns anders als „ein Menue je Person": das Menue
# folgt der Sprache des Telegram-Programms (language_code), nicht der Personen-Sprache — n8n hat keine
# setMyCommands-Operation und sein Telegram-Credential kann der HTTP-Node nicht einsetzen (kein `authenticate`),
# ein Menue je Person muesste bei jedem Sprachwechsel/Pairing aus n8n mit dem Bot-Token im Workflow gesetzt werden.
# Darum setzt nur der Host: je Katalogsprache L Default+lc=L und Owner-Chat+lc=L, dazu ohne lc Default + Owner-Chat
# in der Owner-Sprache (Fallback fuer andere App-Sprachen = die Kette Person -> Owner). Chat+lc schlaegt Chat -> kein
# Verschatten. Texte = Katalog-Keys <pkg>.cmd.<name> direkt aus den getrackten locales/<lang>.json (Datei = Wahrheit,
# der Host liest schon die Manifeste; Key fehlt -> en -> Befehlsname).

# _tg_explain <bot-token> <curl-rc> <http-code> <antwort-body> -> Grund eines Fehlschlags in einer Zeile:
#   "HTTP <code> — <description>" bzw. "keine Verbindung (curl <rc>)". Gekuerzt, ohne Bot-Schluessel und ohne URLs
#   (Beschreibungen koennen die App-Adresse nennen). Gemeinsam fuer _tg_post und die Datei-Uploads (multipart).
_tg_explain() {
  local token="$1" rc="$2" code="$3" body="$4" desc
  [[ "$code" =~ ^[0-9]{3}$ ]] || code=''
  desc="$(printf '%s' "$body" | jq -r '.description // empty' 2>/dev/null | tr -d '\r\n' | head -c 200 || true)"
  desc="${desc//"$token"/***}"
  desc="$(printf '%s' "$desc" | sed -E 's#https?://[^[:space:]]+#<URL>#g')"
  if [ -z "$code" ] || [ "$code" = 000 ]; then printf 'keine Verbindung (curl %s)' "$rc"; else printf 'HTTP %s%s' "$code" "${desc:+ — $desc}"; fi
}

# _tg_post <bot-token> <methode> <body-json> [secret] — ein Bot-API-POST mit genau einem Wiederholversuch.
#   Rueckgabe 0 = ok:true. Setzt TG_BODY (Antwort), TG_ERR (Grund des letzten Fehlschlags: "HTTP <code> — <description>"
#   bzw. "keine Verbindung") und TG_RETRIED (Grund des ersten Versuchs, wenn der zweite lief). Bei HTTP 429 wartet er
#   parameters.retry_after, gedeckelt auf LIFEAGENTS_TG_RETRY_MAX (Standard 10 s), sonst 1 s. Grund: eine Runde Telegram-
#   Aufrufe scheitert gelegentlich gesammelt (Rate-Limit, 5xx), die naechste geht durch.
#   Der Grund ist gekuerzt, ohne Bot-Schluessel und ohne URLs (Beschreibungen koennen die App-Adresse nennen).
#   secret=1: Body ueber die curl-Config statt argv (Body mit der je Instanz geheimen App-Adresse).
#   secret=upload (Datei-Versand, siehe _tg_upload): body leer, die weiteren Argumente sind curl-Formularfelder (-F), --max-time 60.
#   Grenze: scheitert ein Upload erst nach dem Senden (Zeitablauf), kann der zweite Versuch eine Doppelkopie erzeugen.
_tg_post() {
  local token="$1" method="$2" body="$3" secret="${4:-}" attempt=1 out rc code ra wait cap
  local -a form=()
  if [ "$#" -ge 4 ]; then shift 4; else shift "$#"; fi
  form=("$@")
  TG_BODY=''; TG_ERR=''; TG_RETRIED=''
  cap="${LIFEAGENTS_TG_RETRY_MAX:-10}"; case "$cap" in ''|*[!0-9]*) cap=10 ;; esac
  while :; do
    rc=0
    if [ "$secret" = upload ]; then
      out="$(tg_api_curl "$token" "$method" -sS --max-time 60 -X POST -w '\n%{http_code}' "${form[@]}" 2>/dev/null)" || rc=$?
    elif [ "$secret" = 1 ]; then
      out="$({ curl_cfg url "${LIFEAGENTS_TELEGRAM_API:-https://api.telegram.org}/bot${token}/${method}"; curl_cfg data "$body"; } |
             curl_secret -sS --max-time 10 -X POST -H 'content-type: application/json' -w '\n%{http_code}' 2>/dev/null)" || rc=$?
    else
      out="$(tg_api_curl "$token" "$method" -sS --max-time 10 -X POST -H 'content-type: application/json' \
             --data "$body" -w '\n%{http_code}' 2>/dev/null)" || rc=$?
    fi
    code="${out##*$'\n'}"
    if [[ "$code" =~ ^[0-9]{3}$ ]]; then TG_BODY="${out%$'\n'*}"; else code=''; TG_BODY="$out"; fi   # Stub ohne -w-Zeile: Antwort = alles
    if [ "$rc" -eq 0 ] && { [ -z "$code" ] || [ "$code" = 200 ]; } && printf '%s' "$TG_BODY" | jq -e '.ok == true' >/dev/null 2>&1; then
      TG_ERR=''; return 0
    fi
    TG_ERR="$(_tg_explain "$token" "$rc" "$code" "$TG_BODY")"
    [ "$attempt" -eq 1 ] || return 1
    ra="$(printf '%s' "$TG_BODY" | jq -r '.parameters.retry_after // empty' 2>/dev/null || true)"
    case "$ra" in ''|*[!0-9]*) wait=1 ;; *) wait="$ra" ;; esac
    [ "$wait" -le "$cap" ] || wait="$cap"
    TG_RETRIED="$TG_ERR"; attempt=2
    sleep "$wait"
  done
}

# _tg_upload <bot-token> <methode> <curl-F-argument>... — Datei-Versand (sendDocument) wie _tg_post: ein Wiederholversuch,
#   TG_BODY/TG_ERR/TG_RETRIED, kein Schluessel im argv. Beispiel: _tg_upload "$t" sendDocument -F chat_id=1 -F "document=@f".
_tg_upload() { local t="$1" m="$2"; shift 2; _tg_post "$t" "$m" '' upload "$@"; }

# _push_bot_commands <bot-token> <cmds-json> <scope-json> <label> [<language_code>] — einen BotCommandScope (+ Sprache)
# setzen + sofort verifizieren (wie inject_credentials::_cred_test). <cmds-json>
# ist die jq-c-Ausgabe (gueltiges kompaktes JSON), <scope-json> ein validiertes JSON-Fragment
# ({"type":"default"} bzw. {"type":"chat","chat_id":N} mit numerisch-validierter N), <language_code> ein validierter
# ISO-639-1-Code oder leer. Body per String-Konkatenation der JSON-Fragmente (kein Re-Parse durch jq -> keine
# Double-Precision auf der chat_id). Leere Liste -> skip (ein leeres commands-Array loescht bei setMyCommands das
# Scope-Menue -> nie senden). Best-effort: jeder curl-Fehler -> warn + weiter, nie die.
_push_bot_commands() {
  local token="$1" cmds="$2" scope="$3" label="$4" lc="${5:-}"
  local count names got lcf=''
  count="$(printf '%s' "$cmds" | jq 'length' 2>/dev/null || printf '0')"
  case "$count" in ''|*[!0-9]*) count=0 ;; esac   # numerisch-Garantie vor dem -gt-Test (set -e: nicht-num. -> [ ] rc2 -> Abbruch)
  [ "$count" -gt 0 ] || { log "Telegram-${label}-Menue: keine Befehle (visibility) -> uebersprungen."; return 0; }
  names="$(printf '%s' "$cmds" | jq -r 'map(.command)|join(", ")' 2>/dev/null || printf '?')"
  if [ -n "$lc" ]; then
    printf '%s' "$lc" | grep -qE '^[a-z]{2}$' || { warn "Telegram-${label}-Menue: ungueltiger language_code '$lc' — uebersprungen."; return 0; }
    lcf=",\"language_code\":\"${lc}\""
  fi

  if _tg_post "$token" setMyCommands "{\"commands\":${cmds},\"scope\":${scope}${lcf}}"; then
    [ -z "$TG_RETRIED" ] || note "Telegram-${label}-Menue: erster Versuch scheiterte (${TG_RETRIED}), zweiter gelungen."
    ok "Telegram-${label}-Menue gesetzt: ${names}."
  else
    warn "Telegram-${label}-Menue (setMyCommands) fehlgeschlagen: ${TG_ERR} — unkritisch, spaeter nachziehbar."
    return 0
  fi

  # Sofort-Verify: denselben Scope (+ Sprache) per getMyCommands zuruecklesen + Befehls-Anzahl abgleichen.
  got="$(tg_api_curl "$token" getMyCommands -fsS --max-time 10 -X POST -H 'content-type: application/json' \
           --data "{\"scope\":${scope}${lcf}}" 2>/dev/null | jq '.result | length' 2>/dev/null || printf '')"
  if [ "$got" = "$count" ]; then
    ok "Telegram-${label}-Menue verifiziert (${got} Befehle gesetzt)."
  else
    warn "Telegram-${label}-Menue-Verifikation: erwartet ${count}, gelesen '${got:-?}' (Cache/Scope/Chat?) — unkritisch."
  fi
}


# _bot_command_manifests — Manifest-Pfade, deren `commands`-Block ins Menue gehoert: core + jedes Paket mit
# core.package_registry.status='active' (ein nicht installiertes/ausgeschaltetes Paket bietet keine Befehle
# an, z. B. /notfall nur mit estate). DB nicht lesbar -> nur core (sicherer Default).
_bot_command_manifests() {
  local p
  printf '%s\n' "$REPO_ROOT/packages/core/manifest.json"
  pg_su_psql -X -tA -d "$N8N_DB_NAME" \
      -c "SELECT package FROM core.package_registry WHERE status = 'active' AND package <> 'core' ORDER BY package" 2>/dev/null |
  while IFS= read -r p; do
    printf '%s' "$p" | grep -qE '^[a-z][a-z0-9_]*$' || continue
    [ -r "$REPO_ROOT/packages/$p/manifest.json" ] && printf '%s\n' "$REPO_ROOT/packages/$p/manifest.json"
  done
}

# _bot_menu_cmds <lang> <visibility-regex> <manifest...> -> kompaktes JSON-Array [{command, description}] (core zuerst,
# dann die Pakete in Registry-Reihenfolge). `command` ohne fuehrenden Slash = Telegram-Form (BotCommand.command);
# description = Katalog-Text <pkg>.cmd.<name> in <lang> (Fallback en, dann der Befehlsname — Telegram lehnt eine
# leere description mit 400 ab; command_lint erzwingt die Keys).
_bot_menu_cmds() {
  local lang="$1" vis="$2"; shift 2
  local mf pkg dir loc en part out='[]'
  for mf in "$@"; do
    pkg="$(jq -r '.name // empty' "$mf" 2>/dev/null)"; [ -n "$pkg" ] || continue
    dir="$(dirname "$mf")/locales"
    loc="$dir/$lang.json"; [ -r "$loc" ] || loc=/dev/null
    en="$dir/en.json";     [ -r "$en" ]  || en=/dev/null
    part="$(jq -c --arg pkg "$pkg" --arg vis "$vis" --slurpfile L "$loc" --slurpfile E "$en" \
      '[(.commands.list // [])[] | select(.visibility | test($vis)) | (.cmd | ltrimstr("/")) as $c
        | {command: $c, description: (($L[0] // {})[$pkg + ".cmd." + $c] // ($E[0] // {})[$pkg + ".cmd." + $c] // $c)}]' \
      "$mf" 2>/dev/null)" || part='[]'
    out="$(jq -cn --argjson a "$out" --argjson b "${part:-[]}" '$a + $b' 2>/dev/null || printf '%s' "$out")"
  done
  printf '%s' "$out"
}

# Rollen-skopiertes BotFather-Menue aus den `commands`-Bloecken (Quelle je Paket-Manifest, Ableitungsregel
# im core commands._comment) von core + aktiven Paketen. Default {type:default} = visibility IN (member,all) fuer
# jeden; Owner {type:chat,chat_id:OWNER} = visibility IN (owner,all) als Override nur fuer den Owner-Chat. Je
# Katalogsprache (Core-Manifest languages.list) mit language_code, plus je ein Fallback ohne language_code in der
# Owner-Sprache zum Zeitpunkt des Setzens (agent.fn_person_lang; DB nicht lesbar -> de) — ein spaeterer /language-
# Wechsel des Owners zieht erst beim naechsten Setzen nach (Update, Paket-Statuswechsel); betrifft nur Telegram-Programme
# in einer Sprache ausserhalb des Katalogs, alle Katalogsprachen haben ihr eigenes Menue. Owner noch nicht gepairt (chat_id '0'/leer/nicht-
# numerisch) -> Owner-Scopes uebersprungen; das Pairing (owner_connect.sh) setzt sie danach.
_set_bot_command_menus() {
  local token="$1"
  # Aufschub (menus_defer_begin): Menue, Bot-Name und Knoepfe setzt der Lauf einmal am Ende (menus_flush).
  [ "${LIFEAGENTS_MENU_DEFER:-0}" != 1 ] || return 0
  need_cmd jq || { warn "jq fehlt -> Telegram-Befehlsmenue uebersprungen."; return 0; }
  local -a mfs=()
  local m lang owner_chat owner_lang owner_ok=0
  while IFS= read -r m; do [ -n "$m" ] && mfs+=("$m"); done < <(_bot_command_manifests)
  [ -r "${mfs[0]:-}" ] || { warn "Core-Manifest fehlt -> Telegram-Befehlsmenue uebersprungen."; return 0; }

  # Owner-chat_id numerisch-validiert (household_cli::_hh_num_ok-Muster), dann direkt ins JSON-Fragment
  # (kein jq-Re-Parse -> keine Double-Precision auf grossen IDs).
  owner_chat="$(_resolve_owner_chat_id)"
  if printf '%s' "$owner_chat" | grep -qE '^[0-9]+$' && [ "$owner_chat" != "0" ]; then owner_ok=1; fi
  owner_lang="$(pg_su_psql -X -tA -d "$N8N_DB_NAME" \
      -c "SELECT agent.fn_person_lang(agent.fn_owner_person_id())->>'lang'" 2>/dev/null || true)"
  printf '%s' "$owner_lang" | grep -qE '^[a-z]{2}$' || owner_lang=de

  for lang in $(jq -r '.languages.list | sort_by(.ord) | .[].code' "${mfs[0]}" 2>/dev/null); do
    printf '%s' "$lang" | grep -qE '^[a-z]{2}$' || continue
    _push_bot_commands "$token" "$(_bot_menu_cmds "$lang" '^(member|all)$' "${mfs[@]}")" '{"type":"default"}' "Default/$lang" "$lang"
    [ "$owner_ok" = 1 ] && _push_bot_commands "$token" "$(_bot_menu_cmds "$lang" '^(owner|all)$' "${mfs[@]}")" \
      "{\"type\":\"chat\",\"chat_id\":${owner_chat}}" "Owner/$lang" "$lang"
  done
  _push_bot_commands "$token" "$(_bot_menu_cmds "$owner_lang" '^(member|all)$' "${mfs[@]}")" '{"type":"default"}' "Default"
  if [ "$owner_ok" = 1 ]; then
    _push_bot_commands "$token" "$(_bot_menu_cmds "$owner_lang" '^(owner|all)$' "${mfs[@]}")" \
      "{\"type\":\"chat\",\"chat_id\":${owner_chat}}" "Owner"
  else
    note "Telegram-Owner-Menue noch nicht gesetzt (Owner noch nicht verbunden) — das Pairing setzt es danach automatisch."
  fi
  _sync_bot_username "$token"
  # Mini-App „Übersicht“ (docs/package-contract.md §3.12): die Menue-Knoepfe haengen an denselben Aufrufern (Install,
  # Update, Pairing, Paket-Statuswechsel) wie das Befehlsmenue. Den Pruef-Schluessel setzt _wire_telegram eigenstaendig.
  _set_bot_menu_buttons "$token"
}

# _sync_bot_username <bot-token> — traegt den Namen aus getMe in core.config ein (core.fn_set_bot_username). Best-effort,
#   nie fatal; hier statt im minuetlichen Menue-Lauf, damit getMe nur bei Install, Update, Pairing und Paket-Wechsel laeuft.
_sync_bot_username() {
  local token="$1" name
  need_cmd jq || return 0
  _tg_post "$token" getMe "{}" || true
  name="$(printf '%s' "$TG_BODY" | jq -r '.result.username // empty' 2>/dev/null || true)"
  # Das Muster sichert auch das Einsetzen in die SQL; [[ =~ ]] statt grep, das eine zweite Zeile durchliesse.
  if [[ ! "$name" =~ ^[A-Za-z0-9_]{5,32}$ ]]; then
    warn "Bot-Name nicht ermittelt (${TG_ERR:-Telegram-Antwort unklar}) — Wert bleibt, nächstes Update prüft neu."
    return 0
  fi
  pg_su_psql -X -tA -d "$N8N_DB_NAME" -c "SELECT core.fn_set_bot_username('$name')" >/dev/null 2>&1 \
    || warn "Bot-Name konnte nicht gespeichert werden — nächstes Update versucht es neu."
  return 0
}

# _tg_set_menu_button <bot-token> <body-json> — ein setChatMenuButton. Der Body traegt die je Instanz geheime App-Adresse
#   -> URL und Body nur ueber die curl-Config auf stdin (curl_cfg/curl_secret), nie im argv (/proc/<pid>/cmdline).
_tg_set_menu_button() {
  _tg_post "$1" setChatMenuButton "$2" 1
}

# _set_bot_menu_buttons <bot-token> — der dauerhafte Knopf „📊 Übersicht“ links neben dem Eingabefeld
#   (setChatMenuButton mit chat_id, Typ web_app; Text = core.app.menu_button in der Sprache der Person). Nur pro Chat
#   fuer berechtigte Personen (app.enabled, app.audience owner|household, mind. ein Bildschirm eines aktiven Pakets),
#   nie als Standard-Knopf: der waere fuer jeden Fremden sichtbar. Alle anderen bekannten Chats und alle Chats aus der
#   Merkliste $LIFEAGENTS_DIR/app-menu-chats, die nicht mehr im Haushalt sind, bekommen das Befehlsmenue zurueck; ein
#   gescheitertes Zuruecksetzen bleibt auf der Merkliste. URL = public_url + webhook/<_app_path>, nur https (Telegram
#   verlangt es). Spalten mit '|' getrennt (Tab ist IFS-Leerraum: leere Felder wuerden verschmelzen). Best-effort, nie
#   fatal (immer rc 0, sicher unter set -e in allen Aufrufern).
#   Menue-Auftrag (core.menu_refresh, packages/core/db/core.menu_refresh_init.sql): jeder Lauf uebernimmt vorher die
#   aktuelle Generation (core.fn_menu_refresh_claim) und schliesst sie nur, wenn kein Telegram-Aufruf scheiterte
#   (core.fn_menu_refresh_finish; sonst naechster Versuch des Runners in ~10 Min). Eigene kurze Sperre um den ganzen
#   Lauf: Update und minuetlicher Runner schreiben die Merkliste nie gleichzeitig; die Update-Sperre bleibt dafuer frei
#   (ein Terminal-Update wartet nur 30 s auf sie).
_set_bot_menu_buttons() {
  local lockf="${LIFEAGENTS_MENU_LOCK:-/run/lifeagents-menu.lock}"
  if need_cmd flock && { : >>"$lockf"; } 2>/dev/null; then
    ( flock -w 60 8 || { warn "Übersicht-Knopf: ein anderer Menü-Lauf hängt — übersprungen, nächster Versuch folgt."; exit 0; }
      _set_bot_menu_buttons_run "$1" ) 8>>"$lockf" || true
  else
    _set_bot_menu_buttons_run "$1" || true
  fi
  return 0
}
# _app_intro_announce <token> <chat> <lang> <core_loc> <listed> — einmalige Ankuendigung der Uebersicht mit Animation, nachdem
#   der Knopf gesetzt ist. listed=1: der Chat hatte den Knopf schon, nur merken. Erst senden, dann merken: ein gescheiterter
#   Versand kommt beim naechsten Menue-Lauf nach (rc 1, der Lauf zaehlt ihn als Fehlschlag). Datei aus scripts/dev/render_app_intro.ps1 (H.264-MP4: ein GIF schrumpft Telegram selbst auf ~206 x 320 und komprimiert hart).
_app_intro_announce() {
  local token="$1" tid="$2" lang="$3" core_loc="$4" listed="$5" due file caption
  due="$(pg_su_psql -X -tA -d "$N8N_DB_NAME" -c "SELECT core.fn_app_intro_pending('$tid')" 2>/dev/null || true)"
  [ "$due" = t ] || return 0
  if [ "$listed" != 1 ]; then
    file="${core_loc%/locales}/build/stickers/app_intro_${lang}.mp4"
    [ -r "$file" ] || { lang=en; file="${core_loc%/locales}/build/stickers/app_intro_en.mp4"; }
    [ -r "$file" ] || { warn "Übersicht-Animation fehlt im Installer-Baum — Ankündigung übersprungen."; return 0; }
    caption="$(jq -r '."core.app.intro_caption" // empty' "$core_loc/$lang.json" 2>/dev/null || true)"
    if ! tg_api_curl "$token" sendAnimation -fsS --max-time 60 -F "chat_id=$tid" -F "animation=@$file" -F width=720 -F height=1120 -F duration=5 --form-string "caption=$caption" >/dev/null 2>&1; then
      warn "Ankündigung der Übersicht nicht gesendet — nächster Menü-Lauf versucht es neu."
      return 1
    fi
  fi
  pg_su_psql -X -tA -d "$N8N_DB_NAME" -c "SELECT core.fn_should_notify('app_intro', '$tid')" >/dev/null 2>&1 || true
  return 0
}

# _app_button_legacy <token> <merkliste> <ready> — einmalig beim ersten Lauf: Hatte ein Chat der alten Merkliste bei Telegram schon
#   den Knopf, bleibt er (Bestand mit offener oder beim Update neuer Sektion). Nur einmal, sonst holte er sich den Knopf nach
#   einem Reset zurueck. Der Marker liegt beim Ankuendigungs-Latch (Schluessel nicht numerisch, kann keinen Chat treffen).
#   Ausgabe: proven | failed | none.
_app_button_legacy() {
  local token="$1" state="$2" ready="$3" due tid type rc=none
  due="$(pg_su_psql -X -tA -d "$N8N_DB_NAME" -c "SELECT core.fn_app_intro_pending('legacy_checked')" 2>/dev/null || true)"
  [ "$due" = t ] || { echo none; return 0; }
  if [ "$ready" != true ] && [ -r "$state" ]; then
    while IFS= read -r tid; do
      printf '%s' "$tid" | grep -qE '^[0-9]{1,18}$' || continue
      type="$(tg_api_curl "$token" getChatMenuButton -fsS --max-time 10 -X POST -H 'content-type: application/json' --data "{\"chat_id\":${tid}}" 2>/dev/null |
              jq -r '.result.type // empty' 2>/dev/null || true)"
      if [ "$type" = web_app ]; then rc=proven; break; fi
      [ -n "$type" ] || rc=failed
    done < "$state"
  fi
  if [ "$rc" = failed ]; then echo failed; return 0; fi
  [ "$rc" != proven ] || pg_su_psql -X -tA -d "$N8N_DB_NAME" -c "SELECT core.fn_should_notify('app_button', 'ready')" >/dev/null 2>&1 || true
  pg_su_psql -X -tA -d "$N8N_DB_NAME" -c "SELECT core.fn_should_notify('app_intro', 'legacy_checked')" >/dev/null 2>&1 || true
  echo "$rc"
}

_set_bot_menu_buttons_run() {
  local token="$1" wh path url enabled audience screens ready prev=' ' rows tid role lang text tj uj body kind ok_n=0 reset_n=0
  local state="${LIFEAGENTS_DIR:-/etc/lifeagents}/app-menu-chats" core_loc keep=' ' seen=' ' got=' ' gen fails=0 listed
  need_cmd jq || return 0
  # Generation vor dem Lesen uebernehmen: was danach markiert wird, bleibt fuer den naechsten Lauf offen.
  gen="$(pg_su_psql -X -tA -d "$N8N_DB_NAME" -c "SELECT core.fn_menu_refresh_claim()->>'gen'" 2>/dev/null || true)"
  case "$gen" in ''|*[!0-9]*) gen='' ;; esac
  wh="$(public_url)"
  path="$(_app_path)"
  url=''
  case "$wh" in https://*) [ -n "$path" ] && url="${wh%/}/webhook/${path}" ;; esac
  # Ein psql-Aufruf liefert Schalter + Personen (tid|role|lang); DB nicht lesbar -> nichts aendern.
  rows="$(pg_su_psql -X -tA -F '|' -d "$N8N_DB_NAME" -c "
    SELECT 'cfg', COALESCE(core.fn_config_get('core','app','enabled'), ''), COALESCE(core.fn_config_get('core','app','audience'), ''),
           (SELECT count(*) FROM core.app_screens s WHERE core.fn_package_active(s.package))::text, core.fn_app_button_ready()::text
    UNION ALL
    SELECT p->>'telegram_user_id', regexp_replace(COALESCE(p->>'role', ''), '[^a-z_]', '', 'g'),
           COALESCE(agent.fn_person_lang(p->>'person_id')->>'lang', 'en'), '', ''
      FROM agent.core_contexts c, jsonb_array_elements(COALESCE(c.metadata->'facts'->'persons', '[]'::jsonb)) p
     WHERE c.name = 'family' AND COALESCE(p->>'telegram_user_id', '') ~ '^[0-9]{1,18}\$'" 2>/dev/null)" || { warn "Übersicht-Knopf: DB nicht lesbar — Knöpfe unverändert."; return 0; }
  enabled="$(printf '%s\n' "$rows" | awk -F'|' '$1=="cfg"{print $2}')"
  audience="$(printf '%s\n' "$rows" | awk -F'|' '$1=="cfg"{print $3}')"
  screens="$(printf '%s\n' "$rows" | awk -F'|' '$1=="cfg"{print $4}')"
  case "$screens" in ''|*[!0-9]*) screens=0 ;; esac
  ready="$(printf '%s\n' "$rows" | awk -F'|' '$1=="cfg"{print $5}')"
  # Wer schon auf der Merkliste steht, hatte den Knopf vorher: keine Ankuendigung (Bestandsnutzer beim Update).
  [ -r "$state" ] && prev=" $(tr '\n' ' ' < "$state") "
  case "$(_app_button_legacy "$token" "$state" "$ready")" in
    proven) ready=true ;;
    failed) fails=$((fails + 1)); warn "Übersicht-Knopf: Bestand bei Telegram nicht prüfbar — neuer Versuch in etwa 10 Minuten." ;;
  esac
  [ -n "$url" ] || [ "$enabled" != true ] || [ "$screens" -eq 0 ] || note "Übersicht-Knopf: keine Internet-Adresse bzw. kein INGRESS_ID_KEY — nur Befehlsmenüs."
  uj="$(printf '%s' "$url" | jq -Rs '.')"   # Adresse traegt den geheimen App-Pfad: ueber stdin, nie im argv
  core_loc="${REPO_ROOT:-${LIFEAGENTS_LIB:-/usr/local/lib/lifeagents}}/packages/core/locales"
  while IFS='|' read -r tid role lang _; do
    [ "$tid" = cfg ] && continue
    printf '%s' "$tid" | grep -qE '^[0-9]{1,18}$' || continue
    seen="${seen}${tid} "
    kind=commands
    if [ -n "$url" ] && [ "$enabled" = true ] && [ "$screens" -gt 0 ] && [ "$ready" = true ] && { [ "$audience" = household ] || [ "$role" = owner ]; }; then
      kind=web_app
    fi
    if [ "$kind" = web_app ]; then
      printf '%s' "$lang" | grep -qE '^[a-z]{2}$' || lang=en
      text="$(jq -r '."core.app.menu_button" // empty' "$core_loc/$lang.json" 2>/dev/null)"
      [ -n "$text" ] || text="$(jq -r '."core.app.menu_button" // empty' "$core_loc/en.json" 2>/dev/null)"
      [ -n "$text" ] || text='📊'
      tj="$(jq -Rn --arg t "$text" '$t')"
      body="{\"chat_id\":${tid},\"menu_button\":{\"type\":\"web_app\",\"text\":${tj},\"web_app\":{\"url\":${uj}}}}"
    else
      body="{\"chat_id\":${tid},\"menu_button\":{\"type\":\"commands\"}}"
    fi
    if _tg_set_menu_button "$token" "$body"; then
      if [ "$kind" = web_app ]; then
        ok_n=$((ok_n + 1))
        case "$prev" in *" $tid "*) listed=1 ;; *) listed=0 ;; esac
        # Erst nach gelungener Ankuendigung auf die Merkliste: sonst gaelte der Chat beim Nachholen als Bestand
        if _app_intro_announce "$token" "$tid" "$lang" "$core_loc" "$listed"; then got="${got}${tid} "; else fails=$((fails + 1)); fi
      else
        reset_n=$((reset_n + 1))
      fi
    else
      fails=$((fails + 1))
      case "$prev" in *" $tid "*) got="${got}${tid} " ;; esac
      warn "Übersicht-Knopf für einen Chat nicht gesetzt: ${TG_ERR} — unkritisch, neuer Versuch in etwa 10 Minuten."
    fi
  done <<EOF
$rows
EOF
  # Chats von der Merkliste, die nicht mehr im Haushalt sind -> Befehlsmenue zurueck; gescheitert -> bleibt gemerkt.
  if [ -r "$state" ]; then
    while IFS= read -r tid; do
      printf '%s' "$tid" | grep -qE '^[0-9]{1,18}$' || continue
      case "$seen" in *" $tid "*) continue ;; esac
      if _tg_set_menu_button "$token" "{\"chat_id\":${tid},\"menu_button\":{\"type\":\"commands\"}}"; then
        reset_n=$((reset_n + 1))
      else
        keep="${keep}${tid} "
        fails=$((fails + 1))
        warn "Befehlsmenü für einen früheren Chat nicht zurückgesetzt: ${TG_ERR} — neuer Versuch in etwa 10 Minuten."
      fi
    done < "$state"
  fi
  if [ -d "$(dirname "$state")" ]; then
    # Nur Chats, die den Knopf wirklich haben: ein Chat ohne Knopf bekaeme sonst nie die Ankuendigung.
    # shellcheck disable=SC2086  # numerisch geprüfte ids, Leerzeichen-Liste -> bewusst aufgeteilt
    { printf '%s\n' $got $keep > "$state" && chmod 0600 "$state"; } 2>/dev/null || true
  fi
  if [ -n "$gen" ]; then
    pg_su_psql -X -tA -q -d "$N8N_DB_NAME" \
      -c "SELECT core.fn_menu_refresh_finish(${gen}, $([ "$fails" -eq 0 ] && echo true || echo false))" >/dev/null 2>&1 || true
  fi
  ok "Übersicht-Knopf: ${ok_n} Chat(s) mit Knopf, ${reset_n} mit Befehlsmenü."
}

# refresh_bot_command_menus — Menue nach einem Paket-Statuswechsel neu setzen (pkg_lifecycle.sh). Token aus
# der Prozess-Env (provision.sh) bzw. core.env (CLI); fehlt er -> still ueberspringen. Nie fatal.
refresh_bot_command_menus() {
  local token="${TELEGRAM_BOT_TOKEN:-}"
  [ -n "$token" ] || token="$(read_env_value "$(lifeagents_env_file core)" TELEGRAM_BOT_TOKEN 2>/dev/null || true)"
  [ -n "$token" ] || return 0
  need_cmd curl || return 0
  _set_bot_command_menus "$token" || true
  return 0
}

# menus_defer_begin / menus_flush — Menue, Bot-Name und Knoepfe nur einmal je Lauf setzen. provision.sh schaltet den Aufschub
#   vor dem Owner-Bootstrap ein; waehrend der Paket-Installs (jeder Statuswechsel ruft _pkg_refresh_surfaces) und in
#   _wire_telegram passiert nichts, menus_flush setzt danach einmal fuer den Endstand. Ohne Aufschub (Einzelpaket-Befehle,
#   Pairing) setzt jeder Aufruf sofort. Der Merker ist eine Shell-Variable: Subshells (`( pkg_install_one )`) erben ihn.
#   Der /help-Katalog folgt denselben aktiven Paketen und kommt darum mit (refresh_capabilities_catalog, seed_data.sh).
menus_defer_begin() { LIFEAGENTS_MENU_DEFER=1; }
menus_flush() { LIFEAGENTS_MENU_DEFER=0; refresh_bot_command_menus; if declare -F refresh_capabilities_catalog >/dev/null; then refresh_capabilities_catalog; fi; return 0; }
