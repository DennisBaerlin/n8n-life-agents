# shellcheck disable=SC2034,SC1111  # SC1111: deutsche Anfuehrungszeichen in Nutzertexten gewollt; SC2034: OWNER_CONNECT_*/_INGRESS_HELP_SHOWN liest der Aufrufer (provision.sh, household_cli.sh)
# owner_connect.sh — Gefuehrtes Ende der Installation: Der Bot empfaengt Nachrichten + Telegram-Owner-Pairing.
# Gesourct (kein Shebang, kein set -e).
#
# Ein Code-Pfad, zwei Aufrufer: owner_connect_guided am Ende von provision.sh main() und
# `lifeagents household pair-owner` (Muster pkg_cmd_install: provision.sh + CLI teilen den Pfad).
# Ablauf (interaktiv):
#   1. schon gepairt? -> fertig.  Voraussetzungen fehlen / kein TTY -> "spaeter" (Recap nennt den Befehl).
#   2. Holt der Dienst kern die Nachrichten bei Telegram ab (runtime.sh kern_receives)? Sonst Auswahl "Erneut pruefen /
#      Spaeter". Eine Internet-Adresse braucht nur die Uebersicht; sie wird geprueft, haelt aber nichts auf.
#   3. Pairing im Geraete-Code-Muster (RFC 8628 / `gh auth login`): Code armieren, Deep-Link
#      t.me/<bot>?start=<code> zeigen (Telegram-Standard fuer Bot-Pairing), auf /start warten (DB-Poll).
#      Ablauf (10 Min) -> nachfragen "Neuer Code / Spaeter" (RFC 8628 §3.5: kein Endlos-Re-Arm).
#   4. Fertig einrichten: Workflows mit der echten chat_id neu deployen (core + registry-aktive Pakete; der
#      Deploy meldet laufende Ausloeser vorher ab, kein n8n-Neustart noetig), Owner-Befehlsmenue setzen, Dienst kern
#      abgleichen (er lernt die chat_id erst hier). Nicht-fatal.
#
# Reads globals: N8N_DB_NAME, N8N_URL, N8N_API_KEY, N8N_PORT, DOMAIN, TELEGRAM_BOT_TOKEN, REPO_ROOT.
# Ergebnis in OWNER_CONNECT_RESULT: connected | later | unavailable (+ OWNER_CONNECT_REASON; OWNER_CONNECT_FIX = der
# passende Nachtrag-Satz fuer den Recap: fehlende Angabe -> `lifeagents reconfigure`).
# Reuses (sourced siblings): _arm_owner_challenge/_set_bot_command_menus/_owner_psql (bootstrap_owner.sh),
#   _owner_chat_id_db/deploy_workflows (deploy_workflows.sh), install_kern.sh, common.sh-Helfer.

OWNER_CONNECT_RESULT=''
OWNER_CONNECT_REASON=''
OWNER_CONNECT_FIX=''
_INGRESS_HELP_SHOWN=0
_OC_PROBLEM=''
_OC_WAIT=0

# emit_ingress_help <domain> — was der Nutzer fuer seinen Weg nach aussen tun muss (reach_ingress_help); ohne Domain nichts.
emit_ingress_help() {
  [ -n "${1:-}" ] || return 0
  DOMAIN="$1" reach_ingress_help
}

# _oc_owner_person_exists -> 0 wenn das Owner-Person-Skelett existiert (ohne kann fn_consume nichts mergen).
_oc_owner_person_exists() {
  local n
  n="$(_owner_psql -tA -c "SELECT count(*) FROM agent.core_contexts c, jsonb_array_elements(COALESCE(c.metadata->'facts'->'persons','[]'::jsonb)) p WHERE c.name='family' AND p->>'role'='owner';" 2>/dev/null | head -n1 || true)"
  [ -n "$n" ] && [ "$n" != "0" ]
}

# _oc_open_owner_rows -> "label<TAB>person_id" der Hauptpersonen ohne Telegram-Verknuepfung (Kandidaten fuer pair-owner).
_oc_open_owner_rows() {
  lifeagents_db_name >/dev/null
  _owner_psql -q -tA -F $'\t' -c \
    "SELECT concat_ws(' ', pp->>'first_name', pp->>'last_name') || ' (' || (pp->>'person_id') || ')', pp->>'person_id'
     FROM agent.core_contexts c, jsonb_array_elements(COALESCE(c.metadata->'facts'->'persons','[]'::jsonb)) pp
     WHERE c.name='family' AND pp->>'role'='owner' AND COALESCE(jsonb_typeof(pp->'telegram_user_id'),'null') = 'null'
     ORDER BY pp->>'person_id'" 2>/dev/null || true
}

_oc_is_chat_id() { printf '%s' "$1" | grep -qE '^[0-9]+$' && [ "$1" != "0" ]; }

# _oc_reachable — holt der Dienst kern die Nachrichten bei Telegram ab? 0 = ja; sonst der Grund in _OC_PROBLEM (not_running |
#   not_receiving | bot_taken; Satz: _oc_problem_text). _OC_WAIT=1 = es fehlt vielleicht nur Zeit, der Wizard wartet dann statt zu melden.
_oc_reachable() {
  _OC_PROBLEM=''; _OC_WAIT=0
  kern_receives && return 0
  # Keine Antwort, oder der Dienst holt nichts ab, weil ihm Agenten fehlen: Das behebt nur ein neuer Lauf des Installers.
  _OC_PROBLEM=not_running; _OC_WAIT=1
  case "$(curl -fsS --max-time 2 "http://127.0.0.1:${KERN_PORT}/health" 2>/dev/null | jq -r 'select(.ingress.on == true) | .ingress.blocked // "frei"' 2>/dev/null || true)" in
    frei)        _OC_PROBLEM=not_receiving ;;
    # Der Dienst loescht eine Webadresse nie selbst und sieht ihr Fehlen erst bei seiner naechsten Pruefung, bis zu 60 s spaeter.
    webhook_set) _OC_PROBLEM=bot_taken; _tg_post "${TELEGRAM_BOT_TOKEN:-}" deleteWebhook '{}' || true ;;
    conflict)    _OC_PROBLEM=bot_taken; _OC_WAIT=0 ;;
  esac
  return 1
}
# _oc_problem_text -> der Satz zu _OC_PROBLEM, derselbe wie im Wizard.
_oc_problem_text() { local t; t="$(pkg_text core "wizard.connect.$_OC_PROBLEM")"; printf '%s' "${t//"{cmd}"/"$(_oc_repair_cmd)"}"; }
_oc_repair_cmd() { printf '%s update' "$(rt_master_cli_hint tty)"; }

# _oc_wait_reachable — warten, bis der Bot Nachrichten empfaengt; bei Problem Auswahl. 0 = er empfaengt.
_oc_wait_reachable() {
  local choice
  while :; do
    ui_step 'Prüfen, ob der Bot Nachrichten empfängt'
    if _oc_reachable; then ui_step_done; return 0; fi
    ui_step_bad "$(_oc_problem_text)"
    choice="$(printf '%s\n' "Erneut prüfen	retry" "Später verbinden	later" | ui_choose 'Zum Verbinden muss der Bot Nachrichten empfangen:' 0)"
    [ "$choice" = "retry" ] || return 1
  done
}

# _oc_device_check ask|report — kommen auch Handy und Laptop bei deinem Server an? (common.sh reach_family/reach_assess,
#   dieselbe Pruefung wie doctor), nur dann laedt dort die Uebersicht. Geraete nehmen oft IPv6, ein falscher AAAA-Eintrag
#   (MyFRITZ!-Adresse der Box) faellt sonst nicht auf. Probe = ein zufaelliger, nicht geheimer /webhook/-Pfad (n8n
#   antwortet 404; dieselbe Antwort direkt und ueber die Domain = die Anfrage landete bei diesem n8n) -> gilt fuer alles
#   hinter /webhook* (Uebersicht, Link-Knoepfe), ohne die geheime App-Adresse. Nie blockierend: ask = bei offenem Punkt
#   „Erneut prüfen / Später“ (Erstinstallation, Domain gerade geaendert), report = nur der Kasten (normales Update, ein
#   bewusst belassener Zustand fragt nicht jedes Mal). Ohne TTY: still (doctor meldet weiterhin). Immer rc 0.
_oc_device_check() {
  local mode="${1:-report}" path r4 r6 kind text mark fams choice
  [ -n "${DOMAIN:-}" ] || return 0
  ui_interactive || return 0
  need_cmd node || return 0
  path="/webhook/lifeagents-probe-$(rand_hex 4)"
  while :; do
    ui_step 'Erreichbarkeit für Handy und Laptop prüfen'
    r4="$(N8N_URL="http://127.0.0.1:${N8N_PORT:-5678}" reach_family "https://${DOMAIN}" "$path" 4)"
    r6="$(N8N_URL="http://127.0.0.1:${N8N_PORT:-5678}" reach_family "https://${DOMAIN}" "$path" 6)"
    reach_assess "$r4" "$r6" "$DOMAIN"
    if [ "$REACH_BAD" = 0 ]; then
      fams=''
      [ "$r4" = ok ] && fams='IPv4'
      [ "$r6" = ok ] && fams="${fams:+$fams + }IPv6"
      [ "$r6" = noaddr ] && fams="${fams:+$fams; }kein IPv6-Eintrag"
      ui_step_done "${fams:-nicht vollständig prüfbar}"
      return 0
    fi
    ui_step_bad 'ein Punkt ist noch offen — der Chat funktioniert trotzdem'
    {
      while IFS=$'\t' read -r kind text; do
        case "$kind" in ok) mark='✓' ;; bad) mark='✗' ;; *) mark='–' ;; esac
        printf '  %s %s\n' "$mark" "$text"
      done <<<"$REACH_LINES"
      printf '\n%s\n' "$REACH_HINT"
    } | ui_box "Handy und Laptop unter ${DOMAIN}"
    [ "$mode" = ask ] || return 0
    choice="$(printf '%s\n' "Erneut prüfen (ich habe die Einstellung geändert)	retry" "Später — der Chat funktioniert trotzdem	later" \
                | ui_choose 'Handy und Laptop:' 0)"
    [ "$choice" = retry ] || return 0
  done
}

# _oc_pair [person_id] — Code armieren, Deep-Link zeigen, auf /start warten. 0 = verbunden, 1 = spaeter/Fehler.
_oc_pair() {
  local person="${1:-}" bot code result exp fd frames i n key shown_at err_seen choice chat rc
  fd="$(ui_fd)"
  bot="$(tg_api_curl "$TELEGRAM_BOT_TOKEN" getMe -fsS --max-time 10 2>/dev/null | jq -r '.result.username // empty' 2>/dev/null || true)"
  frames=('⠋' '⠙' '⠹' '⠸' '⠼' '⠴' '⠦' '⠧' '⠇' '⠏')
  while :; do
    code="$(rand_hex 8)"   # 16 Hex = 64 bit (OWASP-Entropie-Boden); gueltiger Deep-Link-Payload [A-Za-z0-9_-]
    result="$(_arm_owner_challenge "$code" "$person")"
    if [ "$(printf '%s' "$result" | jq -r '.ok // false' 2>/dev/null || echo false)" != "true" ]; then
      OWNER_CONNECT_REASON="Pairing-Code nicht erzeugt: $(printf '%s' "$result" | jq -r '.reason // "unbekannt"' 2>/dev/null || echo unbekannt)"
      warn "$OWNER_CONNECT_REASON"
      return 1
    fi
    exp="$(printf '%s' "$result" | jq -r '.expires_at // ""' 2>/dev/null || true)"
    if [ -n "$bot" ]; then
      ui_box 'Verbinde dich mit deinem Bot' <<EOF
Öffne diesen Link auf deinem Handy — Telegram startet den Chat mit deinem Bot:

    https://t.me/${bot}?start=${code}

Oder schreibe deinem Bot @${bot} diese Nachricht:   /start ${code}

Der Code gilt 10 Minuten und nur für dich — bitte nicht weitergeben.
EOF
    else
      ui_box 'Verbinde dich mit deinem Bot' <<EOF
Schreibe deinem Bot in Telegram diese Nachricht:   /start ${code}

Der Code gilt 10 Minuten und nur für dich — bitte nicht weitergeben.
EOF
    fi
    shown_at="$(date +%s)"; err_seen=0; i=0
    while :; do
      # Alle ~3 s: verbunden? (DB-only — kein Env-Fallback)
      if [ $((i % 15)) -eq 0 ]; then
        chat="$(_owner_chat_id_db "$person")"
        if _oc_is_chat_id "$chat"; then
          { printf '\r\033[2K' >&"$fd"; } 2>/dev/null || true
          ui_step 'Telegram-Verbindung'; ui_step_done 'verbunden'
          return 0
        fi
      fi
      # Alle ~6 s: empfaengt der Bot noch? (einmal anzeigen)
      if [ "$err_seen" -eq 0 ] && [ $((i % 30)) -eq 29 ] && ! _oc_reachable; then
        { printf '\r\033[2K' >&"$fd"; } 2>/dev/null || true
        warn "$(_oc_problem_text) Ich warte weiter."
        err_seen=1
      fi
      # Ablauf des Codes (10 Min, fn_arm_pairing_challenge)
      n=$(( $(date +%s) - shown_at ))
      if [ "$n" -ge 600 ]; then
        { printf '\r\033[2K' >&"$fd"; } 2>/dev/null || true
        choice="$(printf '%s\n' "Neuen Code erzeugen	new" "Später verbinden	later" | ui_choose "Der Code${exp:+ (gültig bis $exp)} ist abgelaufen." 0)"
        [ "$choice" = "new" ] && continue 2
        return 1
      fi
      { printf '\r\033[2K  %s Warte auf deine Nachricht an den Bot …  (s = später)' "${frames[$((i % 10))]}" >&"$fd"; } 2>/dev/null || true
      rc=0; ui_wait_key 0.2 || rc=$?
      key="$UI_KEY"
      if [ "$rc" -eq 2 ] || { [ "$rc" -eq 0 ] && { [ "$key" = "s" ] || [ "$key" = "S" ]; }; }; then
        { printf '\r\033[2K' >&"$fd"; } 2>/dev/null || true
        return 1
      fi
      i=$((i + 1))
    done
  done
}

# _oc_finalize — nach erfolgreichem Pairing: Workflows mit echter chat_id neu einspielen + Owner-Menue.
#   Laeuft in einer Subshell des Aufrufers (deploy_workflows kann `die`n) -> nie fatal fuer den Lauf.
#   Kein n8n-Neustart noetig (sonst liefen die alten Zeitplaene mit chat_id 0 weiter): deploy_workflows
#   deaktiviert jeden laufenden Ausloeser vor dem Import (_deactivate_live_triggers) und aktiviert danach
#   den neuen Stand. Das Deaktivieren bricht keine laufende Ausfuehrung ab (die "verbunden"-Antwort des
#   Orchestrators kommt an).
_oc_finalize() {
  local pkgs p chat
  # chat_id einmal lesen und fuer alle Deploys festhalten: _owner_chat_id_db verschluckt DB-Fehler, ein spaeterer Lesefehler
  # liesse _resolve_owner_chat_id sonst still auf 0 fallen (die Subshell des Aufrufers begrenzt den Wert auf diesen Lauf).
  chat="$(_owner_chat_id_db)"
  _oc_is_chat_id "$chat" || return 1
  OWNER_CHAT_ID="$chat"
  # Explizit pruefen: im if-Kontext des Aufrufers ist set -e aus, ein Fehler-Rueckgabewert liefe sonst still weiter.
  deploy_workflows core || return 1
  # Auch ausgeschaltete Pakete (wie beim Update): ihre Workflows bleiben in n8n und truegen sonst die alte Nummer weiter.
  pkgs="$(_owner_psql -tA -c "SELECT package FROM core.package_registry WHERE status IN ('active','inactive') AND package <> 'core' ORDER BY package;" 2>/dev/null || true)"
  for p in $pkgs; do deploy_workflows "$p" || return 1; done
  _set_bot_command_menus "${TELEGRAM_BOT_TOKEN:-}" || return 1
  _kern_leave_alone || install_kern || warn "Dienst kern läuft nicht oder nicht vollständig. Was fehlt, zeigt: $(rt_master_cli_hint) doctor"
  # Holt der Dienst die Nachrichten ab, antwortet ohne ihn niemand; ob er das tut, sagt der rc von install_kern nicht. Auch mitten in
  # einem Versionswechsel: Dann richtet ihn erst dessen Abschluss ein, und „verbunden“ wäre falsch.
  ! kern_ingress_on || _oc_kern_ready "$chat"
}
# _oc_kern_ready <chat_id> — 0 = der Dienst holt Nachrichten ab, und der laufende Prozess kennt diese Nummer.
_oc_kern_ready() { kern_receives && [ ! -e "$LA_KERN_DIR/restart.pending" ] && [ "$(_kern_env_old OWNER_CHAT_ID)" = "$1" ]; }

# _oc_finalize_verified — der eine Abschluss nach dem Pairing (Terminal, Wizard, Reparatur): unter der Update-Sperre
#   einspielen und nachpruefen, dass jeder Telegram-Knoten die Nummer des Owners traegt. rc0 nur nach bestandener Pruefung; sonst
#   OC_FINALIZE_REASON = busy|finalize_failed|check_failed|placeholders_left (+ OC_FINALIZE_PLACEHOLDERS). Nur im
#   if-/||-Kontext rufen (deploy_workflows ist auf set -e aus nicht ausgelegt). Die Sperre verhindert auch den zweiten Lauf
#   neben einem Vorgaenger, dessen Elternprozess schon weg ist.
_oc_finalize_verified() {
  OC_FINALIZE_REASON=''; OC_FINALIZE_PLACEHOLDERS=0
  local n
  update_lock_acquire 30 || { OC_FINALIZE_REASON=busy; return 1; }
  ( _oc_finalize ) || { OC_FINALIZE_REASON=finalize_failed; return 1; }
  n="$(owner_chat_placeholder_count)" || { OC_FINALIZE_REASON=check_failed; return 1; }
  if [ "$n" -gt 0 ]; then OC_FINALIZE_REASON=placeholders_left; OC_FINALIZE_PLACEHOLDERS="$n"; return 1; fi
  return 0
}

# _oc_log_scrub — Filter fuer das Abschluss-Protokoll, das in den Fehlerbericht wandert: Bot-Token, Schluessel, Pairing-Codes,
#   lange Kennungen und chat_ids raus, Adressen auch (die Domain verraet den Anschluss). Reihenfolge: Token vor Ziffernfolgen.
_oc_log_scrub() {
  sed -uE \
    -e 's/[0-9]{5,}:[A-Za-z0-9_-]{20,}/<token>/g' \
    -e 's/sk-ant-[A-Za-z0-9_-]+/<key>/g' \
    -e 's/eyJ[A-Za-z0-9_.-]{10,}/<key>/g' \
    -e 's/(start=)[^ &"]+/\1<code>/g' \
    -e 's/(x-n8n-api-key:|authorization:)[[:space:]]*[^[:space:]]+/\1 <key>/Ig' \
    -e 's/([a-z_]*(token|key|secret|password)=)[^[:space:]]+/\1<key>/Ig' \
    -e 's#https?://[^[:space:]"]+#<url>#g' \
    -e 's/[0-9a-fA-F]{16,}/<id>/g' \
    -e 's/[0-9]{6,}/<nr>/g'
}

# _oc_send_welcome — die Owner-Begruessung nach _oc_finalize schicken (erst dann sind die
#   Workflows mit der echten chat_id neu deployt — ein Knopf-Tipp vor finalize liefe gegen
#   die alten Workflows mit Owner-chat_id 0, z. B. das Bestaetigungs-Gate). Text + Knoepfe kommen aus der einen
#   Quelle core.fn_render_welcome() (dieselbe, die der Orchestrator bei /start sendet; ohne Argument = in der Sprache des
#   Owners). Plain text ohne parse_mode
#   (die fn liefert kein Markdown), Knoepfe in einer Zeile wie New-TelegramInlineKeyboardSendNode. Body per
#   String-Konkatenation um die numerisch validierte chat_id (kein jq-Re-Parse -> keine Double-Precision, Muster
#   _push_bot_commands); Token ueber tg_api_curl (nie argv). Best-effort: 0 = gesendet, 1 = nicht.
_oc_send_welcome() {
  local chat w rest
  chat="$(_owner_chat_id_db)"
  _oc_is_chat_id "$chat" || return 1
  [ -n "${TELEGRAM_BOT_TOKEN:-}" ] || return 1
  w="$(_owner_psql -tA -c "SELECT core.fn_render_welcome();" 2>/dev/null || true)"
  [ "$(printf '%s' "$w" | jq -r '.ok // false' 2>/dev/null || echo false)" = "true" ] || return 1
  rest="$(printf '%s' "$w" | jq -c '{text}
      + (if ((.buttons // []) | length) > 0
         then {reply_markup: {inline_keyboard: [[.buttons[] | {text, callback_data}]]}} else {} end)' 2>/dev/null)" || return 1
  [ -n "$rest" ] || return 1
  tg_api_curl "$TELEGRAM_BOT_TOKEN" sendMessage -fsS --max-time 10 -X POST -H 'content-type: application/json' \
    --data "{\"chat_id\":${chat},${rest#\{}" >/dev/null 2>&1
}

# owner_connect_guided [person_id] — siehe Datei-Kopf; mit person_id fuer genau diese Hauptperson (`pair-owner <person_id>`).
# Setzt OWNER_CONNECT_RESULT (+ OWNER_CONNECT_REASON) und
# OWNER_WELCOME_SENT (1 = die Begruessung kam per Installer an; der Recap nennt sonst „/start").
owner_connect_guided() {
  OWNER_CONNECT_RESULT=''; OWNER_CONNECT_REASON=''; OWNER_CONNECT_FIX=''; OWNER_WELCOME_SENT=0
  local person="${1:-}" chat _open _reconf='nachtragen mit: lifeagents reconfigure (verbindet danach mit Telegram)'
  chat="$(_owner_chat_id_db "$person")"
  if _oc_is_chat_id "$chat"; then
    OWNER_CONNECT_RESULT='connected'
    ui_step 'Telegram-Verbindung'; ui_step_done 'bereits verbunden'
    # Domain in diesem Lauf gewechselt (provision.sh: WEBHOOK_URL in n8n.env ≠ neu -> LIFEAGENTS_DOMAIN_CHANGED): mit
    # „Erneut prüfen"; sonst nur der Befund.
    if [ "${LIFEAGENTS_DOMAIN_CHANGED:-0}" = 1 ]; then _oc_device_check ask; else _oc_device_check report; fi
    return 0
  fi
  if [ -z "${TELEGRAM_BOT_TOKEN:-}" ]; then OWNER_CONNECT_RESULT='unavailable'; OWNER_CONNECT_REASON='kein Telegram-Bot-Token'; OWNER_CONNECT_FIX="$_reconf"; return 0; fi
  if [ -z "${N8N_API_KEY:-}" ]; then OWNER_CONNECT_RESULT='unavailable'; OWNER_CONNECT_REASON='n8n-Zugang fehlt (Owner-Bootstrap unvollständig)'; OWNER_CONNECT_FIX='Abhilfe: lifeagents update (richtet den n8n-Zugang neu ein)'; return 0; fi
  if ! _oc_owner_person_exists; then OWNER_CONNECT_RESULT='unavailable'; OWNER_CONNECT_REASON='Name/Geburtsdatum des Owners fehlen'; OWNER_CONNECT_FIX="$_reconf"; return 0; fi
  # Mehrere offene Hauptpersonen ohne Angabe: der Code gaelte der ersten nach Kennung, egal wer ihn antippt.
  if [ -z "$person" ]; then
    _open="$(_oc_open_owner_rows)"
    if [ "$(printf '%s\n' "$_open" | grep -c .)" -gt 1 ]; then
      OWNER_CONNECT_RESULT='unavailable'; OWNER_CONNECT_REASON='mehrere Hauptpersonen sind noch nicht verbunden'
      OWNER_CONNECT_FIX="bitte einzeln: $(printf '%s\n' "$_open" | awk -F '\t' '{ printf "%s%s: \047lifeagents household pair-owner %s\047", (NR > 1 ? " · " : ""), $1, $2 }')"
      return 0
    fi
  fi
  if ! ui_interactive; then OWNER_CONNECT_RESULT='later'; return 0; fi
  need_cmd jq || { OWNER_CONNECT_RESULT='later'; OWNER_CONNECT_REASON='jq fehlt'; return 0; }

  ui_section 'Verbindung zu Telegram'
  if ! _oc_wait_reachable; then
    if [ "$_OC_PROBLEM" = not_running ]; then OWNER_CONNECT_RESULT='unavailable'; OWNER_CONNECT_REASON='dein Assistent ist nicht vollständig gestartet'; OWNER_CONNECT_FIX="Abhilfe: $(_oc_repair_cmd)"; return 0; fi
    OWNER_CONNECT_RESULT='later'; OWNER_CONNECT_REASON='der Bot empfängt noch keine Nachrichten'; return 0
  fi
  _oc_device_check ask
  if ! _oc_pair "$person"; then OWNER_CONNECT_RESULT='later'; return 0; fi
  ui_step 'Bot auf dich einstellen'
  if ! _oc_finalize_verified; then
    ui_step_bad "nicht fertig (${OC_FINALIZE_REASON}) — der Bot antwortet dir vielleicht noch nicht"
    OWNER_CONNECT_RESULT='unfinished'; OWNER_CONNECT_REASON="$OC_FINALIZE_REASON"; OWNER_CONNECT_FIX='Abhilfe: lifeagents household pair-owner'
    return 0
  fi
  ui_step_done
  # Die Begruessung nennt den Vornamen der ersten Hauptperson und geht an deren Chat -> eine zweite bekommt sie nicht.
  if [ -n "$person" ] && [ "$(_owner_chat_id_db "$person")" != "$(_owner_chat_id_db)" ]; then OWNER_CONNECT_RESULT='connected'; return 0; fi
  ui_step 'Begrüßung in Telegram schicken'
  if _oc_send_welcome; then
    OWNER_WELCOME_SENT=1; ui_step_done
  else
    ui_step_bad "nicht angekommen — schreib deinem Bot einfach /start"
  fi
  OWNER_CONNECT_RESULT='connected'
  return 0
}
