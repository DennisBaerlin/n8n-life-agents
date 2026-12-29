# shellcheck disable=SC1111  # deutsche Anführungszeichen („…“) in den Nutzertexten sind gewollt
# proxy_cli.sh — `lifeagents proxy show`: Weg nach aussen und sein Stand (lib/reach.sh reach_status_json), nur lesen.
#   Gesourct von templates/lifeagents.tpl. Den Weg waehlt der Wizard bzw. die Antwort-Datei; einen Befehl zum Aendern
#   gibt es bewusst nicht.

# _proxy_compose_show — den Weg nach aussen und seinen Stand (reach_status_json) in Worten.
_proxy_compose_show() {
  local js state url dns days
  js="$(reach_status_json)"
  state="$(printf '%s' "$js" | jq -r '.state')"; url="$(printf '%s' "$js" | jq -r '.url')"
  dns="$(printf '%s' "$js" | jq -r '.dns_name')"
  # Nach einer neuen Anmeldung heißt das Gerät vielleicht anders; der Übersicht-Knopf öffnet bis zum nächsten Einspielen die Adresse aus core.env.
  [ "$state" != ready ] || [ "$(read_env_value "$REACH_CORE_ENV" DOMAIN 2>/dev/null || true)" = "$dns" ] || state=other_address
  days="$(printf '%s' "$js" | jq -r '.key_days_left // "" | if type == "number" and . < 0 then "" else . end')"
  ui_box 'Weg nach außen (Docker-Verbund)' <<EOF
Weg:              $(case "$(reach_mode)" in tunnel) printf 'Tunnel (Tailscale Funnel)' ;; fritzbox) printf 'FritzBox' ;; proxy) printf 'eigener Reverse Proxy' ;; *) printf '— noch keiner gewählt' ;; esac)
Stand:            $(_proxy_reach_state_text "$state")${url:+
Link:             ${url}}
Internet-Adresse: ${dns:-—}${days:+
Tailscale-Anmeldung läuft ab in: ${days} Tag(en) — abschalten im Tailscale-Konto: Machines → Gerät → „Disable key expiry“}
n8n-Editor:       nur auf diesem Rechner, http://127.0.0.1:${LA_EDGE_PORT:-<port>}
EOF
}

# _proxy_reach_state_text <state> -> ein Satz fuer den Stand aus reach_status_json (dazu other_address, s. o.).
_proxy_reach_state_text() {
  case "$1" in
    ready)              printf 'steht auf diesem Rechner — ob die Übersicht von außen lädt, zeigt: %s doctor' "$(rt_master_cli_hint)" ;;
    other_address)      printf 'steht, aber dein Assistent nutzt noch nicht diese Internet-Adresse — übernehmen: %s update' "$(rt_master_cli_hint tty)" ;;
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
lifeagents proxy show — über welchen Weg sich die Übersicht öffnet und ob er steht.

  show                 Weg nach außen, Stand und Internet-Adresse anzeigen
                       (beim eigenen Reverse Proxy auch die Pfade, die er weiterleiten muss). Braucht root.
HELP
      ;;
    *) die "Unbekanntes Verb: proxy ${verb} (lifeagents proxy help)." ;;
  esac
}
