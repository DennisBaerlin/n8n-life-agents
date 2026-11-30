# shellcheck disable=SC1111  # deutsche Anführungszeichen („…“) in den Nutzertexten sind gewollt
# proxy_cli.sh — `lifeagents proxy show`: Weg nach aussen und sein Stand (lib/reach.sh reach_status_json), nur lesen.
#   Gesourct von templates/lifeagents.tpl. Den Weg waehlt der Wizard bzw. die Antwort-Datei; einen Befehl zum Aendern
#   gibt es bewusst nicht.

# _proxy_compose_show — den Weg nach aussen und seinen Stand (reach_status_json) in Worten.
_proxy_compose_show() {
  local js state url dns days wh
  js="$(reach_status_json)"
  state="$(printf '%s' "$js" | jq -r '.state')"; url="$(printf '%s' "$js" | jq -r '.url')"
  dns="$(printf '%s' "$js" | jq -r '.dns_name')"; days="$(printf '%s' "$js" | jq -r '.key_days_left // "" | if type == "number" and . < 0 then "" else . end')"
  wh="$(printf '%s' "$js" | jq -r '.webhook')"
  ui_box 'Weg nach außen (Docker-Verbund)' <<EOF
Weg:              $(case "$(reach_mode)" in tunnel) printf 'Tunnel (Tailscale Funnel)' ;; fritzbox) printf 'FritzBox' ;; proxy) printf 'eigener Reverse Proxy' ;; *) printf '— noch keiner gewählt' ;; esac)
Stand:            $(_proxy_reach_state_text "$state")${url:+
Link:             ${url}}
Internet-Adresse: ${dns:-—}
Telegram:         $(case "$wh" in ours) printf 'zeigt auf diese Adresse' ;; none) printf 'noch kein Webhook' ;; foreign) printf 'zeigt auf eine ANDERE Adresse' ;; *) printf 'gerade nicht prüfbar' ;; esac)${days:+
Tailscale-Anmeldung läuft ab in: ${days} Tag(en) — abschalten im Tailscale-Konto: Machines → Gerät → „Disable key expiry“}
n8n-Editor:       nur auf diesem Rechner, http://127.0.0.1:${LA_EDGE_PORT:-<port>}
EOF
}

# _proxy_reach_state_text <state> -> ein Satz fuer den Stand aus reach_status_json.
_proxy_reach_state_text() {
  case "$1" in
    ready)              printf 'bereit — Telegram erreicht den Bot' ;;
    pending_activation) printf 'Weg steht, der Bot wird gleich umgestellt (oder: lifeagents update)' ;;
    needs_login)        printf 'bei Tailscale anmelden (Link unten)' ;;
    needs_machine_auth) printf 'Gerät im Tailscale-Konto freigeben (Machines)' ;;
    needs_funnel)       printf 'Funnel im Tailscale-Konto erlauben (Link unten)' ;;
    key_expired)        printf 'Tailscale-Anmeldung abgelaufen — neu anmelden' ;;
    ports_busy)         if [ "$(reach_mode)" = proxy ]; then printf 'Port %s ist auf diesem Rechner belegt' "$REACH_LAN_PORT"
                        else printf 'Port 80 oder 443 ist auf diesem Rechner belegt — Tunnel empfohlen'; fi ;;
    starting)           printf 'startet …' ;;
    *)                  printf 'nicht verfügbar' ;;
  esac
}

proxy_cmd_show() {
  # root noetig: core.env ist 640 — ohne Leserecht saehe show keinen Weg und laege falsch.
  [ "$(id -u)" -eq 0 ] || die "lifeagents proxy show braucht root (liest /etc/lifeagents/core.env)."
  _proxy_compose_show
  [ "$(reach_mode)" = proxy ] && DOMAIN="${DOMAIN:-$(read_env_value "$REACH_CORE_ENV" DOMAIN 2>/dev/null || true)}" reach_ingress_help
  return 0
}

proxy_cli() {
  local verb="${1:-show}"; shift || true
  case "$verb" in
    show)  proxy_cmd_show "$@" ;;
    help|--help|-h)
      cat >&2 <<'HELP'
lifeagents proxy show — wie Telegram deinen Bot erreicht und ob der Weg steht.

  show                 Weg nach außen, Stand, Internet-Adresse und Telegram-Webhook anzeigen
                       (beim eigenen Reverse Proxy auch die Pfade, die er weiterleiten muss). Braucht root.
HELP
      ;;
    *) die "Unbekanntes Verb: proxy ${verb} (lifeagents proxy help)." ;;
  esac
}
