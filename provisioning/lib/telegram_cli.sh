# telegram_cli.sh — `lifeagents telegram <verb>`: Wartung am Telegram-Bot, die kein Paket und keine Person betrifft.
# Gesourct von templates/lifeagents.tpl (mit common.sh, deploy_workflows.sh fuer _tg_post, install_kern.sh und owner_connect.sh fuer relink).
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
