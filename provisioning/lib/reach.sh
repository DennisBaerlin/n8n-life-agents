# shellcheck disable=SC1111,SC2034  # SC1111: deutsche Anfuehrungszeichen in Nutzertexten gewollt; SC2034: REACH_* lesen die Aufrufer
# reach.sh — Weg nach aussen im Docker-Verbund (LIFEAGENTS_RUNTIME=compose).
# Gesourct (kein Shebang, kein set -e). Docker nur ueber lib/runtime.sh (rt_edge_*, rt_stack_up,
# rt_host_port_free). Keine Eingaben: die Terminal-Dialoge leben in release_inputs.sh (contract_lint 12d).
#
# Der Rand (`edge`, Caddy, compose.yml LA_CADDYFILE) hat drei Eingaenge: :8080 Editor und :8081 Wizard nur ueber
# 127.0.0.1 des Rechners, :8088 = die eine Liste oeffentlicher Pfade (common.sh LA_PUBLIC_PATHS, reach_edge_public_write,
# contract_lint 34). Beide Wege nach aussen enden auf :8088:
#   tunnel   (empfohlen) Dienst `tailscale` (Profil tunnel) im Netz-Namensraum des Rands, Zustand im Volume ts_state.
#            Der Container startet tailscaled direkt; die Anmeldung stoesst der master an (reach_login_start), Tailscale
#            stellt dann einen Anmelde-Link aus (Status-Feld AuthURL). Der Wizard meldet so VOR der Installation an
#            (reach_ctl.sh start), die Installation laeuft dann einmal, gleich mit der Adresse. Funnel nimmt HTTPS
#            auf 443 an, beendet TLS und reicht an 127.0.0.1:8088 weiter (`tailscale funnel --bg`, bleibt im Zustand
#            gespeichert). Die Internet-Adresse ist der Tailscale-Name <rechner>.<tailnet>.ts.net: reach_prepare
#            uebernimmt ihn als DOMAIN, n8n setzt beim Aktivieren des Telegram-Ausloesers den Webhook darauf. Ein Tailscale
#            auf dem Rechner selbst bleibt unberuehrt (eigener Knoten, eigener Namensraum); nie `tailscale reset`/`logout`.
#   fritzbox Dienst `wan` (Caddy, Profil fritzbox) veroeffentlicht 80/443 am Rechner, holt das Zertifikat fuer DOMAIN
#            (MyFRITZ!-Adresse) selbst und reicht an edge:8088 weiter. Vorher muessen 80 und 443 frei sein
#            (reach_ports_free); sonst startet nichts und der Status raet zum Tunnel — nie etwas ueberschreiben.
#   proxy    nicht beworbene Hintertuer fuer einen eigenen Reverse Proxy im Heimnetz: Dienst `lan` (Profil proxy) gibt die
#            Pfad-Liste als HTTP auf Port REACH_LAN_PORT am Rechner frei, TLS und Zertifikat macht der Proxy; DOMAIN = seine
#            Adresse. Port belegt -> nichts starten (wie fritzbox). TRUSTED_PROXIES nutzt der Verbund nur fuer den /etc/hosts-Pin
#            der Knopf-Probe (common.sh hitl_chat_reachable), keine Firewall.
# Den Weg waehlt der Wizard (REACH_MODE in der Antwort-Datei; proxy bietet er nicht an, den setzt nur eine Antwort-Datei,
# setup.sh --answers); gespeichert in core.env, damit ein Update ihn behaelt.

REACH_CORE_ENV="${LIFEAGENTS_DIR:-/etc/lifeagents}/core.env"
REACH_CONF_DIR="${REACH_CONF_DIR:-/var/lib/lifeagents-reach}"   # Volume reach_conf (master rw, wan ro): Adresse fuer wan
REACH_RUN_DIR="${REACH_RUN_DIR:-/run/lifeagents-reach}"          # fluechtig: zuletzt gesehener Freigabe-Link (Zwischenspeicher)
REACH_PUBLIC_TARGET='http://127.0.0.1:8088'                      # Funnel-Ziel im Namensraum des Rands (= edge :8088)
REACH_LOGIN_RE='^https://login\.tailscale\.com/[A-Za-z0-9/?=&._~%+-]*$'
REACH_LAN_PORT=5678                                              # = compose.yml lan.ports (Fall C_lan_port)

# reach_mode -> tunnel | fritzbox | proxy | none. REACH_MODE aus der Umgebung (Antwort-Datei) vor dem gespeicherten Wert.
reach_mode() {
  local m="${REACH_MODE:-}"
  [ -n "$m" ] || m="$(read_env_value "$REACH_CORE_ENV" REACH_MODE 2>/dev/null || true)"
  case "$m" in tunnel|fritzbox|proxy) printf '%s' "$m" ;; *) printf 'none' ;; esac
}

# reach_mode_label <mode> -> Anzeige des Wegs (Recap am Installer-Ende).
reach_mode_label() {
  case "$1" in
    tunnel)   printf 'Tunnel (Tailscale)' ;;
    fritzbox) printf 'FritzBox' ;;
    proxy)    printf 'eigene Domain + eigener Reverse Proxy' ;;
    *)        printf 'nur Heimnetz (Telegram erreicht den Bot dann nicht)' ;;
  esac
}

# --- Tunnel (Tailscale) ---------------------------------------------------------------------------------------------
# reach_ts_eval <status-json> [jetzt-epoch] — `tailscale status --json` einordnen (rein, ohne Docker; Fall-Tests mit
#   Attrappen-JSON). Setzt REACH_TS_STATE (starting | needs_login | needs_machine_auth | needs_funnel | key_expired |
#   stopped | running), REACH_TS_URL (Anmelde-Link, nur login.tailscale.com), REACH_TS_DNS (ohne Schluss-Punkt),
#   REACH_TS_KEY_EXPIRY (RFC 3339 oder leer = Ablauf abgeschaltet), REACH_TS_KEY_DAYS (ganze Tage, leer = kein Ablauf),
#   REACH_TS_BACKEND (BackendState, nur Buchstaben; allein NeedsLogin heisst „nicht angemeldet“, REACH_TS_STATE=starting
#   umfasst auch leer/NoState/Starting).
#   `running` heisst: angemeldet und der Knoten darf HTTPS + Funnel (Node-Faehigkeiten "https" und "funnel"; fehlt eine,
#   muss der Nutzer Funnel im Konto freigeben -> needs_funnel). Felder laut ipn/ipnstate (BackendState, AuthURL,
#   Self.DNSName/KeyExpiry/Expired/CapMap).
reach_ts_eval() {
  local js="$1" now="${2:-$(date +%s)}" row
  REACH_TS_STATE=starting; REACH_TS_URL=''; REACH_TS_DNS=''; REACH_TS_KEY_EXPIRY=''; REACH_TS_KEY_DAYS=''; REACH_TS_BACKEND=''
  [ -n "$js" ] || return 0
  row="$(printf '%s' "$js" | jq -r --argjson now "$now" '
    def caps: ((((.Self.CapMap // {}) | keys) + (.Self.Capabilities // [])) | map(sub("^https://tailscale\\.com/cap/"; "")));
    def epoch: try (sub("\\.[0-9]+"; "") | sub("\\+00:00$"; "Z") | fromdateiso8601) catch null;
    (.BackendState // "") as $b
    | (.Self.KeyExpiry // "") as $ke
    | (if $ke == "" then null else ($ke | epoch) end) as $ks
    | (if $ks == null then null else ((($ks - $now) / 86400) | floor) end) as $days
    | ((.Self.Expired // false) or ($ks != null and $ks <= $now)) as $exp
    | (if $b == "NeedsLogin" then (if $exp then "key_expired" elif (.AuthURL // "") != "" then "needs_login" else "starting" end)
       elif $b == "NeedsMachineAuth" then "needs_machine_auth"
       elif $b == "Running" then (if $exp then "key_expired"
                                  elif ((caps | index("https")) != null and (caps | index("funnel")) != null) then "running"
                                  else "needs_funnel" end)
       elif $b == "Stopped" then "stopped"
       else "starting" end) as $st
    | [$st, (.AuthURL // ""), ((.Self.DNSName // "") | rtrimstr(".")), $ke, (if $days == null then "" else ($days | tostring) end),
       ($b | gsub("[^A-Za-z]"; ""))]
    | join("\u001f")' 2>/dev/null)" || return 0
  [ -n "$row" ] || return 0
  # Trenner \x1f statt Tab: Tab ist Leerraum fuer `read`, zwei Tabs (leeres Feld) verschmelzen sonst zu einem.
  IFS=$'\x1f' read -r REACH_TS_STATE REACH_TS_URL REACH_TS_DNS REACH_TS_KEY_EXPIRY REACH_TS_KEY_DAYS REACH_TS_BACKEND <<<"$row"
  printf '%s' "$REACH_TS_URL" | grep -qE "$REACH_LOGIN_RE" || REACH_TS_URL=''
  printf '%s' "$REACH_TS_DNS" | grep -qiE '^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$' || REACH_TS_DNS=''
  return 0
}

# reach_cli_state_text <state> -> ein Satz zum Tunnel-Stand aus reach_ts_eval (doctor; ersetzt dort „lifeagents
#   reconfigure“ durch seinen Befehls-Hinweis).
reach_cli_state_text() {
  case "$1" in
    ready)              printf 'bereit — Tailscale reicht die Telegram-Pfade an n8n weiter' ;;
    needs_login)        printf 'bei Tailscale anmelden: lifeagents reconfigure core → „Unverändert neu anwenden“' ;;
    needs_machine_auth) printf 'Gerät im Tailscale-Konto freigeben (Machines)' ;;
    needs_funnel)       printf 'Funnel im Tailscale-Konto erlauben (lifeagents reconfigure core zeigt den Link)' ;;
    key_expired)        printf 'Tailscale-Anmeldung abgelaufen — neu anmelden: lifeagents reconfigure core' ;;
    busy)               printf 'Port 443 von Tailscale ist schon für etwas anderes eingerichtet — nichts geändert' ;;
    missing)            printf 'Tailscale ist nicht installiert' ;;
    *)                  printf 'startet …' ;;
  esac
}

# _reach_ts_status -> `tailscale status --json` aus dem Tailscale-Container (leer, wenn er nicht laeuft/antwortet).
_reach_ts_status() {
  rt_edge_active tailscale || return 0
  rt_edge_exec tailscale tailscale status --json --peers=false 2>/dev/null || true
}

# --- Anmeldeschluessel aus der Antwort-Datei (TS_AUTHKEY) ------------------------------------------------------------
# Fuer Installationen ohne Bildschirm und die Install-Tests: statt Anmelde-Link meldet ein Schluessel den Knoten an. Der
# Wert kommt nur aus der Antwort-Datei (install_answers_load -> _answers_ts_authkey_guard in release_inputs.sh legt ihn in
# die nicht exportierte Variable _reach_authkey; ein TS_AUTHKEY aus der Umgebung des Aufrufers zaehlt nie) und geht nur
# per stdin an `tailscale up --auth-key=file:/dev/stdin` (argv zeigt den Pfad, tailscale.com/kb/1241). Ausgabe wird
# verworfen: eine Ablehnung kann Teile des Schluessels spiegeln, und CI schwaerzt nur exakte Werte. Nie in core.env,
# Stack-.env oder compose.yml (dort stuende er in docker inspect und im argv des Image-Starts; das Image kennt fuer
# TS_AUTHKEY kein file:).
#
# _reach_key_login <status-fn> <up-fn> <rechnername> — rc 0 = angemeldet; 1 = nicht benutzt; 2 = abgelehnt bzw. nicht
#   abgeschlossen (Meldung ohne Wert). Benutzt wird er nur bei BackendState NeedsLogin (nie angemeldet oder abgemeldet:
#   derselbe Zustand, in dem der Installer sonst den Anmelde-Link ausstellt; der Schluessel in der Antwort-Datei ist die
#   Zustimmung wie dort der Klick). Angemeldete, angehaltene oder abgelaufene Knoten bekommen nie andere Schalter. Wartet
#   bis REACH_KEY_WAIT_SECS (30), solange tailscaled noch startet (leer/NoState/Starting). Danach ist der Schluessel in
#   jedem Fall verbraucht (unset).
_reach_key_login() {
  local status_fn="$1" up_fn="$2" host="$3" i=0 rc=0
  [ -n "${_reach_authkey:-}" ] || return 1
  while :; do
    reach_ts_eval "$("$status_fn")"
    case "$REACH_TS_BACKEND" in NeedsLogin) break ;; ''|NoState|Starting) : ;; *) rc=1; break ;; esac
    [ "$i" -lt "${REACH_KEY_WAIT_SECS:-30}" ] || { rc=1; warn "Tailscale antwortet nicht rechtzeitig — Anmeldeschlüssel aus der Antwort-Datei nicht benutzt."; break; }
    sleep 1; i=$((i + 1))
  done
  [ "$rc" -eq 0 ] && [ "$REACH_TS_STATE" = key_expired ] && rc=1
  if [ "$rc" -ne 0 ]; then unset _reach_authkey; return 1; fi
  printf '%s' "$_reach_authkey" | "$up_fn" "$host" >/dev/null 2>&1 || rc=$?
  unset _reach_authkey
  [ "$rc" -eq 0 ] && return 0
  reach_ts_eval "$("$status_fn")"
  case "$REACH_TS_BACKEND" in
    NeedsMachineAuth) : ;;   # den Hinweis „Geraet freigeben“ zeigt der Stand danach selbst
    NeedsLogin) warn "Tailscale hat den Anmeldeschlüssel aus der Antwort-Datei abgelehnt (abgelaufen oder widerrufen?) — weiter ohne Schlüssel." ;;
    *) warn "Tailscale: Anmeldung mit dem Schlüssel aus der Antwort-Datei nicht abgeschlossen (Stand: ${REACH_TS_STATE})." ;;
  esac
  return 2
}

# _reach_ts_up_flags <rechnername> -> REACH_TS_UP_FLAGS: die Schalter, die jeder `tailscale up` nennt (mit Schluessel hier,
#   ohne Schluessel reach_login_start). Jeder spaetere `up` muss sie gleich nennen, sonst lehnt
#   tailscale ab („requires mentioning all non-default flags“).
_reach_ts_up_flags() { REACH_TS_UP_FLAGS=(--hostname="$1" --accept-dns=false); }

# _reach_key_up <rechnername> <laeufer…> — der eine `up`-Aufruf mit Schluessel, Wert von stdin. --timeout: `up`
#   wartet sonst unbegrenzt auf Running.
_reach_key_up() {
  local host="$1"; shift
  _reach_ts_up_flags "$host"
  "$@" tailscale up --auth-key=file:/dev/stdin "${REACH_TS_UP_FLAGS[@]}" --timeout=90s
}
_reach_ts_up_key() { _reach_key_up "$1" rt_edge_exec_in tailscale; }

# _reach_ts_host -> Rechnername des Knotens: LA_TS_HOSTNAME aus dem Stack (Start-App/setup.sh, ts_name_ensure), sonst bot.
_reach_ts_host() { if ts_name_valid "${LA_TS_HOSTNAME:-}"; then printf '%s' "$LA_TS_HOSTNAME"; else printf bot; fi; }

# reach_login_start — Anmeldung ohne Schluessel anstossen: der Dienst tailscale startet tailscaled direkt (compose.yml; das
#   Start-Programm des Images gab ohne Schluessel nach 60 s auf, der Container startete neu und der Link verfiel). Ein
#   losgeloester `tailscale up --timeout=0` im Container stellt den Link aus (Status-Feld AuthURL) und wartet, bis jemand ihn
#   benutzt. Nur wenn kein Link da ist: NeedsLogin (nie angemeldet; nach einem Neustart des Containers ist der wartende `up`
#   weg) oder abgelaufene Anmeldung (dann mit --force-reauth, auch bei BackendState Running). Ein angehaltener Knoten
#   (Stopped) bleibt angehalten. Wartet bis REACH_KEY_WAIT_SECS (30), solange tailscaled noch startet. rc 0 = angestossen
#   oder nichts zu tun.
reach_login_start() {
  local i=0 force=''
  while :; do
    reach_ts_eval "$(_reach_ts_status)"
    case "$REACH_TS_BACKEND" in ''|NoState|Starting) : ;; *) break ;; esac
    [ "$i" -lt "${REACH_KEY_WAIT_SECS:-30}" ] || return 0
    sleep 1; i=$((i + 1))
  done
  [ -z "$REACH_TS_URL" ] || return 0
  case "$REACH_TS_STATE" in
    starting) [ "$REACH_TS_BACKEND" = NeedsLogin ] || return 0 ;;
    key_expired) force=--force-reauth ;;
    *) return 0 ;;
  esac
  # Ein wartender `up` laeuft schon (sein Link erscheint gleich): ein zweiter startete die Anmeldung neu und machte einen
  #   schon geoeffneten Link ungueltig.
  if rt_edge_exec tailscale pgrep -f 'tailscale up' >/dev/null 2>&1; then return 0; fi
  _reach_ts_up_flags "$(_reach_ts_host)"
  rt_edge_exec_detached tailscale tailscale up "${REACH_TS_UP_FLAGS[@]}" --timeout=0 ${force:+"$force"} \
    || { warn "Tunnel: Tailscale-Anmeldung ließ sich nicht anstoßen ($(rt_edge_logs_hint tailscale))."; return 1; }
}

# reach_relogin — frischer Anmelde-Link (reach_ctl.sh relogin): Container neu starten (beendet einen wartenden `up` samt
#   altem, vielleicht abgelaufenem Link; der Knoten bleibt derselbe, nie `reset`/`logout`), dann reach_login_start.
reach_relogin() {
  rt_edge_restart tailscale || return 1
  reach_login_start
}

# _reach_key_wait <pruef-fn> — nach der Anmeldung bis REACH_KEY_SETTLE_SECS (60) alle 2 s pruefen; direkt nach `up` fehlen
#   DNS-Name und Faehigkeiten noch. rc 0 = <pruef-fn> meldete fertig.
_reach_key_wait() {
  local i=0
  while :; do
    "$1" && return 0
    [ "$i" -lt "${REACH_KEY_SETTLE_SECS:-60}" ] || return 1
    sleep 2; i=$((i + 2))
  done
}
# _reach_ts_key_ready — Verbund: laeuft, hat seinen Namen, darf Funnel.
_reach_ts_key_ready() { reach_ts_eval "$(_reach_ts_status)"; [ "$REACH_TS_STATE" = running ] && [ -n "$REACH_TS_DNS" ]; }

# reach_funnel_configured <dns> <funnel-status-json> -> 0, wenn Funnel fuer <dns>:443 an ist und auf :8088 zeigt.
reach_funnel_configured() {
  [ -n "$1" ] && [ -n "$2" ] || return 1
  [ "$(printf '%s' "$2" | jq -r --arg k "$1:443" --arg t "$REACH_PUBLIC_TARGET" \
        '((.AllowFunnel[$k] // false) == true) and ((.Web[$k].Handlers["/"].Proxy // "") == $t)' 2>/dev/null)" = true ]
}

# _reach_funnel_on — der eine Aufruf zum Einschalten: `tailscale funnel --bg` auf :8088. Darf der Knoten noch nicht,
#   gibt Tailscale den Link zur Freigabe-Seite im Konto aus (CLI: enableFeatureInteractive -> QueryFeature) und wartet
#   auf die Freigabe -> kurze Frist (8 s). Ein ausgegebener Link landet im Zwischenspeicher (5 Min, der Wizard fragt alle
#   paar Sekunden). Gibt der Nutzer frei, waehrend der Aufruf wartet, schaltet derselbe Aufruf Funnel gleich ein.
_reach_funnel_on() {
  local url
  url="$(rt_edge_exec tailscale timeout 8 tailscale funnel --bg --yes "$REACH_PUBLIC_TARGET" 2>&1 \
          | grep -oE 'https://login\.tailscale\.com/[A-Za-z0-9/?=&._~%+-]+' | head -n1 || true)"
  printf '%s' "$url" | grep -qE "$REACH_LOGIN_RE" || return 0
  ( umask 077; mkdir -p "$REACH_RUN_DIR" && printf '%s' "$url" > "$REACH_RUN_DIR/funnel-link" ) 2>/dev/null || true
}

# reach_funnel_link — zwischengespeicherter Freigabe-Link (juenger als 5 Min) oder leer.
reach_funnel_link() {
  local f="$REACH_RUN_DIR/funnel-link"
  [ -s "$f" ] && [ $(( $(date +%s) - $(stat -c %Y "$f" 2>/dev/null || echo 0) )) -lt 300 ] && cat "$f"
  return 0
}

# reach_funnel_ensure <dns> — Funnel fuer <dns>:443 -> :8088 an? Sonst einmal einschalten (idempotent; der Nutzer hat dem
#   Tunnel in der 2. Bestaetigung zugestimmt). Nur bei REACH_TS_STATE=running (der Knoten darf Funnel): dann kehrt der
#   Aufruf sofort zurueck; ein alter Freigabe-Link ist damit erledigt. rc 0 = an.
reach_funnel_ensure() {
  local dns="$1" st
  st="$(rt_edge_exec tailscale tailscale funnel status --json 2>/dev/null || true)"
  reach_funnel_configured "$dns" "$st" && return 0
  _reach_funnel_on
  st="$(rt_edge_exec tailscale tailscale funnel status --json 2>/dev/null || true)"
  reach_funnel_configured "$dns" "$st" || return 1
  rm -f "$REACH_RUN_DIR/funnel-link" 2>/dev/null || true
}

# --- Telegram -------------------------------------------------------------------------------------------------------
# reach_webhook_eval <domain> — zeigt der Bot (getWebhookInfo) auf https://<domain>/? Nur lesend. Setzt REACH_WH_STATE
#   (ours | none | foreign | unknown; ein Netz-Wackler ist "unknown", nie "none", owner_connect.sh _oc_webhook_known) und
#   fuer den Selbsttest nach „Verbinden" die Zustell-Angaben von Telegram: REACH_WH_PENDING (wartende Updates, leer =
#   unbekannt), REACH_WH_ERROR (last_error_message, hoechstens 200 Zeichen) und REACH_WH_ERROR_AT (last_error_date, Epoch).
reach_webhook_eval() {
  local tok js url
  REACH_WH_STATE=unknown; REACH_WH_PENDING=''; REACH_WH_ERROR=''; REACH_WH_ERROR_AT=''
  tok="${TELEGRAM_BOT_TOKEN:-$(read_env_value "$REACH_CORE_ENV" TELEGRAM_BOT_TOKEN 2>/dev/null || true)}"
  [ -n "$tok" ] || return 0
  js="$(tg_api_curl "$tok" getWebhookInfo -fsS --max-time 8 2>/dev/null || true)"
  [ "$(printf '%s' "$js" | jq -r '.ok // false' 2>/dev/null)" = true ] || return 0
  url="$(printf '%s' "$js" | jq -r '.result.url // ""' 2>/dev/null)"
  REACH_WH_PENDING="$(printf '%s' "$js" | jq -r '.result.pending_update_count // 0 | floor | tostring' 2>/dev/null || true)"
  REACH_WH_ERROR="$(printf '%s' "$js" | jq -r '.result.last_error_message // "" | gsub("[[:cntrl:]]"; " ") | .[0:200]' 2>/dev/null || true)"
  REACH_WH_ERROR_AT="$(printf '%s' "$js" | jq -r '.result.last_error_date // "" | tostring' 2>/dev/null || true)"
  if [ -z "$url" ]; then REACH_WH_STATE=none
  elif [ -n "$1" ] && [ "${url#"https://${1}/"}" != "$url" ]; then REACH_WH_STATE=ours
  else REACH_WH_STATE=foreign; fi
  return 0
}

# --- Eigene IPv4 (DS-Lite/CGNAT erkennen, FritzBox-Weg) -------------------------------------------------------------
# Telegram stellt Webhooks nur ueber IPv4 zu (Bot-API); ohne eigene oeffentliche IPv4 (DS-Lite, Carrier-NAT) kommt ueber
# die FritzBox nichts an -> Tunnel. MyFRITZ! traegt fuer die Box ihre IPv4 im Internet ein; bei DS-Lite ist die Box laut
# AVM nur ueber IPv6 erreichbar. Pruefung, ohne Nutzer und mit genau einem Fremd-Dienst:
#   0. UPnP der FritzBox (fritz.box:49000, WANIPConnection:1, ohne Anmeldung, solange "Statusinformationen ueber UPnP
#      uebertragen" an ist; je Aufruf 2 s). Nur bei NewConnectionStatus=Connected entscheidet NewExternalIPAddress:
#      leer, 0.0.0.0 oder 192.0.0.0/29 (B4-Adresse des DS-Lite-Tunnels, RFC 6333) -> none; 100.64.0.0/10 -> none;
#      oeffentlich -> own (anders als der Echo -> unknown, etwa VPN am Rechner). Privat (Box hinter einem anderen
#      Router), keine Antwort, kein fritz.box -> weiter mit 1. SSDP-Suche nach anderen Routern verworfen: Multicast
#      kommt aus dem Docker-Desktop-VM nicht ins Heimnetz.
#   1. Zone <kennung>.myfritz.net (LA_MYFRITZ_ZONE in den Hinweisen der Start-App, aus dem Zertifikat der Box); fehlt
#      sie -> unknown.
#   2. A-Eintrag fehlt, AAAA da -> none. A in 100.64.0.0/10 (Carrier-NAT) oder privat -> none.
#   3. A oeffentlich: nur mit Gegenprobe "own" — die IPv4, unter der dieser Rechner nach aussen sichtbar ist (ein Echo-
#      Dienst, 4 s, nur IPv4: api.ipify.org, quelloffen, keine Anmeldung). Gleich -> own; anders (veralteter Eintrag,
#      Carrier-NAT mit oeffentlichem Bereich) oder nicht pruefbar -> unknown. Nie eine falsche Sicherheit: unknown
#      fuehrt zum Weg von Hand (Online-Monitor der FritzBox).
# Beide Adressen per Umgebung uebersteuerbar: Tests duerfen nie die echte Box oder den Echo-Dienst des Rechners treffen.
REACH_IPV4_ECHO="${REACH_IPV4_ECHO:-https://api.ipify.org}"
REACH_UPNP_URL="${REACH_UPNP_URL:-http://fritz.box:49000/igdupnp/control/WANIPConn1}"

# _reach_ipv4_shared <ipv4> -> 0, wenn die Adresse nicht oeffentlich ist (privat, Carrier-NAT, Loopback, Link-Local).
_reach_ipv4_shared() {
  local a b
  IFS=. read -r a b _ _ <<<"$1"
  case "$a" in 10|127|0) return 0 ;; esac
  [ "$a" = 100 ] && [ "$b" -ge 64 ] 2>/dev/null && [ "$b" -le 127 ] && return 0
  [ "$a" = 172 ] && [ "$b" -ge 16 ] 2>/dev/null && [ "$b" -le 31 ] && return 0
  [ "$a" = 192 ] && [ "$b" = 168 ] && return 0
  [ "$a" = 169 ] && [ "$b" = 254 ] && return 0
  return 1
}

# Hinweise der Start-App: fluechtige Datei im master (0600, KEY=wert, vor jedem Oeffnen des Fragebogens neu), nicht als
# Umgebung — die bliebe in `docker inspect` dauerhaft sichtbar. Gelesen, nie ausgefuehrt; nur
# eine gewoehnliche Datei (kein Link), hoechstens 4 KB. Fehlt sie, gibt es keinen Hinweis.
REACH_HINTS_FILE="${REACH_HINTS_FILE:-/run/lifeagents-wizard/hints.env}"
_reach_hint() {
  local f="$REACH_HINTS_FILE"
  [ -f "$f" ] && [ ! -L "$f" ] && [ "$(stat -c %s "$f" 2>/dev/null || echo 99999)" -le 4096 ] || return 0
  read_env_value "$f" "$1" 2>/dev/null | tr -d '\r' || true
}

# reach_myfritz_zone -> <kennung>.myfritz.net aus den Hinweisen (LA_MYFRITZ_ZONE, aus dem Zertifikat der Box) oder leer.
reach_myfritz_zone() {
  local z
  z="$(_reach_hint LA_MYFRITZ_ZONE | tr '[:upper:]' '[:lower:]')"
  printf '%s' "$z" | grep -qE '^[a-z0-9]([a-z0-9-]*[a-z0-9])?\.myfritz\.net$' && printf '%s' "$z"
  return 0
}

# reach_box_myfritz_zone -> <kennung>.myfritz.net direkt aus dem Zertifikat der FritzBox (fritz.box:443) oder leer —
#   fuer den Terminal-Dialog, wenn keine Hinweise der Start-App da sind.
reach_box_myfritz_zone() {
  need_cmd openssl || return 0
  timeout 5 openssl s_client -connect fritz.box:443 -servername fritz.box </dev/null 2>/dev/null \
    | openssl x509 -noout -ext subjectAltName 2>/dev/null | tr ',' '\n' | sed -n 's/^ *DNS://p' \
    | tr '[:upper:]' '[:lower:]' | grep -E '^[a-z0-9]([a-z0-9-]*[a-z0-9])?\.myfritz\.net$' | head -n1 || true
}

# reach_domain_check <name> -> ok | pending | wrong | unknown: zeigt der Name (IPv4, ueber die Telegram zustellt) auf
#   den eigenen Anschluss? pending = noch kein Eintrag (MyFRITZ! braucht etwa eine Minute); unknown = eigene IPv4 nicht
#   ermittelbar — dann prueft das gefuehrte Ende ohnehin noch einmal.
reach_domain_check() {
  local a me
  a="$(_reach_dns4 "$1")"
  [ -n "$a" ] || { printf pending; return 0; }
  me="$(reach_public_ipv4)"
  [ -n "$me" ] || { printf unknown; return 0; }
  if [ "$a" = "$me" ]; then printf ok; else printf wrong; fi
}

# reach_ipv4_eval — setzt REACH_IPV4 (own | none | unknown) und REACH_IPV4_REASON (no_zone | no_a_record | shared_address |
#   matches | differs | dns_failed | echo_failed; aus UPnP: upnp_no_ipv4 | upnp_shared | upnp_public | upnp_differs). Fuer
#   die Fall-Tests sind DNS, Echo und UPnP eigene Funktionen.
_reach_dns4() { dns_first_addr "$1" 4; }
_reach_dns6() { dns_first_addr "$1" 6; }
_reach_echo4() { curl -4 -fsS --max-time 4 "$REACH_IPV4_ECHO" 2>/dev/null | head -c 64 || true; }

# reach_public_ipv4 -> die oeffentliche IPv4, unter der dieser Rechner nach aussen sichtbar ist, oder leer (nicht
#   pruefbar, kein gueltiger Wert, oder die Adresse ist selbst geteilt/privat). rc 0. Die eine Stelle fuer den Echo-Dienst
#   (DS-Lite-Pruefung hier, Adress-Vorschlag im Wizard): ein Erfolg gilt 10 Min (Zwischenspeicher), ein Fehlschlag nicht.
reach_public_ipv4() {
  local f="$REACH_RUN_DIR/public-ipv4" ip
  if [ -s "$f" ] && [ $(( $(date +%s) - $(stat -c %Y "$f" 2>/dev/null || echo 0) )) -lt 600 ]; then cat "$f"; return 0; fi
  ip="$(_reach_echo4 | tr -d '[:space:]')"
  _reach_ipv4_valid "$ip" || return 0
  _reach_ipv4_shared "$ip" && return 0
  ( umask 077; mkdir -p "$REACH_RUN_DIR" && printf '%s' "$ip" > "$f" ) 2>/dev/null || true
  printf '%s' "$ip"
}

_reach_ipv4_valid() {
  local a b c d
  printf '%s' "$1" | grep -qE '^([0-9]{1,3}\.){3}[0-9]{1,3}$' || return 1
  IFS=. read -r a b c d <<<"$1"
  [ "$a" -le 255 ] && [ "$b" -le 255 ] && [ "$c" -le 255 ] && [ "$d" -le 255 ]
}

# _reach_upnp <Aktion> -> SOAP-Antwort der FritzBox (hoechstens 8 KB) oder leer. Kein Wert geht in ein Log.
_reach_upnp() {
  local svc='urn:schemas-upnp-org:service:WANIPConnection:1'
  curl -fsS --connect-timeout 1 --max-time 2 --max-filesize 8192 -H 'Content-Type: text/xml; charset="utf-8"' \
    -H "SOAPAction: $svc#$1" --data-binary "<?xml version=\"1.0\" encoding=\"utf-8\"?><s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\" s:encodingStyle=\"http://schemas.xmlsoap.org/soap/encoding/\"><s:Body><u:$1 xmlns:u=\"$svc\"/></s:Body></s:Envelope>" \
    "$REACH_UPNP_URL" 2>/dev/null | head -c 8192 || true
}

# _reach_upnp_field <Aktion> <Feld> -> Inhalt von <Feld> in der Antwort auf <Aktion>; rc 1, wenn die Antwort fehlt oder
#   das Feld nicht enthaelt (leeres Feld = rc 0, leere Ausgabe).
_reach_upnp_field() {
  local x
  x="$(_reach_upnp "$1" | tr -d '\r\n')"
  case "$x" in *"$1Response"*) ;; *) return 1 ;; esac
  case "$x" in *"<$2/>"*) return 0 ;; esac
  # Ohne Treffer waere die Ausgabe leer und saehe aus wie "keine IPv4" (Markup im Feld) -> rc 1.
  printf '%s' "$x" | grep -q "<$2>[^<]*</$2>" || return 1
  printf '%s' "$x" | sed -n "s#.*<$2>\([^<]*\)</$2>.*#\1#p" | head -c 64
}

# _reach_ipv4_upnp — Schritt 0; rc 0 = entschieden (REACH_IPV4/REACH_IPV4_REASON gesetzt), rc 1 = weiter mit MyFRITZ!.
_reach_ipv4_upnp() {
  local st ip me a b
  st="$(_reach_upnp_field GetStatusInfo NewConnectionStatus)" || return 1
  [ "$st" = Connected ] || return 1
  ip="$(_reach_upnp_field GetExternalIPAddress NewExternalIPAddress)" || return 1
  ip="$(printf '%s' "$ip" | tr -d '[:space:]')"
  if [ -z "$ip" ] || [ "$ip" = 0.0.0.0 ]; then REACH_IPV4=none; REACH_IPV4_REASON=upnp_no_ipv4; return 0; fi
  _reach_ipv4_valid "$ip" || return 1
  IFS=. read -r a b _ _ <<<"$ip"
  case "$ip" in 192.0.0.[0-7]) REACH_IPV4=none; REACH_IPV4_REASON=upnp_no_ipv4; return 0 ;; esac
  if [ "$a" = 100 ] && [ "$b" -ge 64 ] && [ "$b" -le 127 ]; then REACH_IPV4=none; REACH_IPV4_REASON=upnp_shared; return 0; fi
  _reach_ipv4_shared "$ip" && return 1
  me="$(reach_public_ipv4)"
  if [ -n "$me" ] && [ "$me" != "$ip" ]; then REACH_IPV4=unknown; REACH_IPV4_REASON=upnp_differs; return 0; fi
  REACH_IPV4=own; REACH_IPV4_REASON=upnp_public
}

reach_ipv4_eval() {
  local z a6 a4 me
  REACH_IPV4=unknown; REACH_IPV4_REASON=''
  _reach_ipv4_upnp && return 0
  z="$(reach_myfritz_zone)"
  [ -n "$z" ] || { REACH_IPV4_REASON=no_zone; return 0; }
  a4="$(_reach_dns4 "$z")"
  if [ -z "$a4" ]; then
    a6="$(_reach_dns6 "$z")"
    if [ -n "$a6" ]; then REACH_IPV4=none; REACH_IPV4_REASON=no_a_record; else REACH_IPV4_REASON=dns_failed; fi
    return 0
  fi
  printf '%s' "$a4" | grep -qE '^([0-9]{1,3}\.){3}[0-9]{1,3}$' || { REACH_IPV4_REASON=dns_failed; return 0; }
  if _reach_ipv4_shared "$a4"; then REACH_IPV4=none; REACH_IPV4_REASON=shared_address; return 0; fi
  me="$(reach_public_ipv4)"
  [ -n "$me" ] || { REACH_IPV4_REASON=echo_failed; return 0; }
  if [ "$me" = "$a4" ]; then REACH_IPV4=own; REACH_IPV4_REASON=matches; else REACH_IPV4_REASON=differs; fi
  return 0
}

# --- Tailscale-Rechnername ------------------------------------------------------------------------------------------
# Der Name steht in oeffentlichen Zertifikats-Protokollen (Funnel-Zertifikat) und soll weder Person noch Software
# verraten: zwei freundliche Woerter aus lib/ts_names.json, der einen Liste (die Start-App bettet dieselbe Datei ein).
# Zieh-Regel, in beiden Umsetzungen gleich und an `vectors` der Datei geprueft: n (0..2^32-1) ->
# adjectives[n % A] "-" nouns[(n / A) % N]. Einmal je Installation ziehen und speichern; ein neuer Name wuerde das Geraet
# im Tailnet umbenennen (neue Internet-Adresse, neuer Webhook). Rueckfall ohne Liste: `bot` (compose.yml).
TS_NAMES_FILE="${TS_NAMES_FILE:-$(dirname "${BASH_SOURCE[0]}")/ts_names.json}"

# ts_name_valid <name> -> 0 bei gueltigem Hostname-Label (a-z, 0-9, Bindestrich innen, hoechstens 63 Zeichen).
ts_name_valid() { printf '%s' "$1" | grep -qE '^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$'; }

# ts_name_from_seed <n> -> Name nach der Zieh-Regel; rc 1 ohne Liste oder bei ungueltigem n.
ts_name_from_seed() {
  printf '%s' "$1" | grep -qE '^[0-9]{1,10}$' && [ "$1" -le 4294967295 ] || return 1
  [ -r "$TS_NAMES_FILE" ] || return 1
  jq -er --argjson n "$1" '(.adjectives | length) as $a | (.nouns | length) as $o
    | .adjectives[$n % $a] + "-" + .nouns[(($n / $a) | floor) % $o]' "$TS_NAMES_FILE" 2>/dev/null
}

# ts_name_new -> ein frisch gezogener Name; rc 1 ohne Liste.
ts_name_new() {
  local n
  n="$(od -An -N4 -tu4 /dev/urandom 2>/dev/null | tr -d '[:space:]')"
  ts_name_from_seed "$n"
}

# ts_name_ensure <env-datei> <KEY> -> der gespeicherte Name; fehlt er, einmal ziehen und speichern. Ein gueltiger Bestand
#   bleibt (auch `bot`); ein ungueltiger Wert -> rc 1 ohne Aenderung, nie still neu gewuerfelt.
ts_name_ensure() {
  local f="$1" key="$2" v
  v="$(read_env_value "$f" "$key" 2>/dev/null || true)"
  if [ -n "$v" ]; then ts_name_valid "$v" || return 1; printf '%s\n' "$v"; return 0; fi
  v="$(ts_name_new)" && ts_name_valid "$v" || return 1
  env_upsert "$f" "$key" "$v" || return 1
  printf '%s\n' "$v"
}

# --- Oeffentliche Pfade fuer den Rand -------------------------------------------------------------------------------
# reach_edge_public_write — den Baustein der oeffentlichen Pfade (common.sh caddy_webhook_block, Upstream anchor:5678) nach
#   reach_conf/edge-public.caddy schreiben; edge laedt ihn binnen 5 s ohne Neustart (compose.yml). rc 0 = geaendert.
# `|| true`: gesourcte Libs laufen unter dem set -e des Aufrufers; ohne templates/ daneben (Basis-Image des
# Test-Substrats kopiert nur lib/) braeche sonst schon das Einlesen ab.
REACH_TEMPLATE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../templates" 2>/dev/null && pwd || true)"
reach_edge_public_write() {
  local f="$REACH_CONF_DIR/edge-public.caddy" new
  new="$(caddy_webhook_block "${TEMPLATE_DIR:-$REACH_TEMPLATE_DIR}" anchor:5678)" || return 1
  printf '%s' "$new" | grep -q '^@lifeagents path ' || die "Baustein der öffentlichen Pfade leer (templates/Caddyfile.tpl)."
  [ "$(cat "$f" 2>/dev/null || true)" = "$new" ] && return 1
  mkdir -p "$REACH_CONF_DIR" && printf '%s\n' "$new" > "$f.tmp" && chmod 0644 "$f.tmp" && mv -f "$f.tmp" "$f"
}

# --- FritzBox (wan) -------------------------------------------------------------------------------------------------
# reach_ports_free -> 0, wenn 80 und 443 am Rechner frei sind (rt_host_port_free: Kurzlauf-Container).
reach_ports_free() { rt_host_port_free 80 && rt_host_port_free 443; }

# reach_wan_write_domain <domain> -> 0 = Datei geaendert (wan muss neu starten), 1 = unveraendert. Nur geprueft gueltige
#   Namen (domain_problem); wan liest die Datei beim Start und prueft sie selbst noch einmal.
reach_wan_write_domain() {
  local d f="$REACH_CONF_DIR/domain"
  d="$(printf "%s" "$1" | tr '[:upper:]' '[:lower:]')"   # wan nimmt nur Kleinschreibung
  [ -z "$(domain_problem "$d")" ] || die "Internet-Adresse für den FritzBox-Weg ungültig: $(domain_problem "$d")."
  [ "$(cat "$f" 2>/dev/null || true)" = "$d" ] && return 1
  mkdir -p "$REACH_CONF_DIR" && printf '%s\n' "$d" > "$f.tmp" && chmod 0644 "$f.tmp" && mv -f "$f.tmp" "$f"
}

# --- Status fuer Wizard und Start-App -------------------------------------------------------------------------------
# reach_status_json — eine JSON-Zeile (Format: docs/reference/provisioning.md *Docker-Verbund: Erreichbarkeit*):
#   {mode, state, url, dns_name, key_expiry, key_days_left, webhook, webhook_pending, webhook_error, webhook_error_at,
#   ipv4, ipv4_reason, ts_hostname, reason}. ts_hostname = LA_TS_HOSTNAME des master (compose.yml), leer wenn ungueltig.
#   ipv4 (own|none|unknown) nur beim FritzBox-Weg und vor der Wahl. Aendert nichts, ausser beim Tunnel zweierlei: den Funnel
#   einzuschalten, sobald das Konto ihn erlaubt (die Zustimmung kam mit der 2. Bestaetigung), und eine Anmeldung anzustossen,
#   wenn der Knoten NeedsLogin meldet und kein Link da ist (reach_login_start; jeder andere Zustand bleibt unberuehrt). Prueft keine
#   Ports: ports_busy ist das Ergebnis der letzten Pruefung in reach_converge (Marke ports-busy in reach_conf) — eine
#   Probe je Abfrage kostete zwei Container und stiesse bei gleichzeitigen Abfragen (Wizard + App) auf den festen Namen.
# reach_ipv4_cached — reach_ipv4_eval hoechstens alle 10 Min (der Wizard fragt alle paar Sekunden; der Echo-Dienst soll
#   nicht bei jeder Abfrage gefragt werden). Ergebnis in REACH_IPV4/REACH_IPV4_REASON.
reach_ipv4_cached() {
  local f="$REACH_RUN_DIR/ipv4" z
  z="$(reach_myfritz_zone)"
  if [ -s "$f" ] && [ $(( $(date +%s) - $(stat -c %Y "$f" 2>/dev/null || echo 0) )) -lt 600 ] \
     && [ "$(sed -n 3p "$f")" = "$z" ]; then
    REACH_IPV4="$(sed -n 1p "$f")"; REACH_IPV4_REASON="$(sed -n 2p "$f")"; return 0
  fi
  reach_ipv4_eval
  ( umask 077; mkdir -p "$REACH_RUN_DIR" && printf '%s\n%s\n%s\n' "$REACH_IPV4" "$REACH_IPV4_REASON" "$z" > "$f" ) 2>/dev/null || true
}

# reach_dslite -> yes | no | unknown (ein Wort). yes = keine eigene oeffentliche IPv4 (DS-Lite oder Carrier-NAT), der
#   FritzBox-Weg kann nicht klappen; unknown = der Wizard fragt von Hand. Dieselbe Pruefung wie das Statusfeld ipv4.
#   REACH_DSLITE_SOURCE = upnp | myfritz | none (gilt nur ohne $(...)-Subshell, darum reach_dslite_json fuer bridge.sh).
_reach_dslite_eval() {
  reach_ipv4_cached
  case "$REACH_IPV4" in own) REACH_DSLITE=no ;; none) REACH_DSLITE=yes ;; *) REACH_DSLITE=unknown ;; esac
  case "$REACH_IPV4_REASON" in
    upnp_*) REACH_DSLITE_SOURCE=upnp ;;
    no_a_record|shared_address|matches|differs) REACH_DSLITE_SOURCE=myfritz ;;
    *) REACH_DSLITE_SOURCE=none ;;
  esac
}
reach_dslite() { _reach_dslite_eval; printf '%s\n' "$REACH_DSLITE"; }
reach_dslite_json() { _reach_dslite_eval; jq -nc --arg d "$REACH_DSLITE" --arg s "$REACH_DSLITE_SOURCE" '{dslite:$d, source:$s}'; }

reach_status_json() {
  local mode state='unavailable' url='' dns='' kexp='' kdays='' reason='' dom
  mode="$(reach_mode)"
  dom="$(read_env_value "$REACH_CORE_ENV" DOMAIN 2>/dev/null || true)"
  REACH_WH_STATE=unknown; REACH_WH_PENDING=''; REACH_WH_ERROR=''; REACH_WH_ERROR_AT=''
  REACH_IPV4=unknown; REACH_IPV4_REASON='not_checked'
  case "$mode" in
    tunnel)
      if ! rt_edge_active tailscale; then reason='not_started'
      else
        reach_ts_eval "$(_reach_ts_status)"
        # Nicht angemeldet und kein Link (Neustart des Containers): anstossen, der naechste Abruf zeigt ihn (wie Funnel unten).
        # Gilt fuer jeden Leser (Wizard, Umzug, Start-App), ohne Warten. Ein laufender Knoten wird hier nie neu angemeldet
        # (Ablauf nach der eigenen Uhr: reach_ctl.sh relogin).
        if [ -z "$REACH_TS_URL" ] && [ "$REACH_TS_BACKEND" = NeedsLogin ]; then
          REACH_KEY_WAIT_SECS=0 reach_login_start >/dev/null 2>&1 || true
        fi
        state="$REACH_TS_STATE"; url="$REACH_TS_URL"; dns="$REACH_TS_DNS"; kexp="$REACH_TS_KEY_EXPIRY"; kdays="$REACH_TS_KEY_DAYS"
        case "$state" in
          stopped) state=unavailable; reason='stopped' ;;
          needs_funnel)
            url="$(reach_funnel_link)"
            [ -n "$url" ] || { _reach_funnel_on; url="$(reach_funnel_link)"; } ;;
          running)
            if [ -z "$dns" ] || ! reach_funnel_ensure "$dns"; then state=needs_funnel; url="$(reach_funnel_link)"
            else
              reach_webhook_eval "$dns"
              if [ "$dom" = "$dns" ] && [ "$REACH_WH_STATE" = ours ]; then state=ready; else state=pending_activation; fi
            fi ;;
        esac
      fi ;;
    fritzbox)
      dns="$dom"
      reach_ipv4_cached
      if [ -z "$dom" ]; then reason='no_domain'
      elif rt_edge_active wan; then
        reach_webhook_eval "$dom"
        if [ "$REACH_WH_STATE" = ours ]; then state=ready; else state=pending_activation; fi
      elif [ -e "$REACH_CONF_DIR/ports-busy" ]; then state=ports_busy   # Ergebnis der letzten Pruefung (reach_converge)
      else state=starting; reason='not_started'; fi ;;
    proxy)
      dns="$dom"
      if [ -z "$dom" ]; then reason='no_domain'
      elif rt_edge_active lan; then
        reach_webhook_eval "$dom"
        if [ "$REACH_WH_STATE" = ours ]; then state=ready; else state=pending_activation; fi
      elif [ -e "$REACH_CONF_DIR/ports-busy" ]; then state=ports_busy
      else state=starting; reason='not_started'; fi ;;
    *) reason='no_mode'; reach_ipv4_cached ;;   # vor der Wahl: hilft dem Wizard bei der Empfehlung
  esac
  jq -nc --arg mode "$mode" --arg state "$state" --arg url "$url" --arg dns "$dns" --arg kexp "$kexp" \
    --arg kdays "$kdays" --arg wh "$REACH_WH_STATE" --arg whp "$REACH_WH_PENDING" --arg whe "$REACH_WH_ERROR" \
    --arg whd "$REACH_WH_ERROR_AT" --arg v4 "$REACH_IPV4" --arg v4r "$REACH_IPV4_REASON" --arg reason "$reason" \
    --arg tsh "$(ts_name_valid "${LA_TS_HOSTNAME:-}" && printf '%s' "$LA_TS_HOSTNAME")" \
    'def num: if . == "" then null else (try tonumber catch null) end;
     {mode:$mode, state:$state, url:$url, dns_name:$dns, key_expiry:$kexp, key_days_left:($kdays | num),
      webhook:$wh, webhook_pending:($whp | num), webhook_error:$whe, webhook_error_at:($whd | num),
      ipv4:$v4, ipv4_reason:$v4r, ts_hostname:$tsh, reason:$reason}'
}

# --- Installer-Haken (provision.sh, nur im Verbund) -----------------------------------------------------------------
# reach_prepare — frueh im Lauf (nach load_install_env, vor derive_network_config) und vor der Installation aus dem Wizard
#   (reach_ctl.sh start): Weg pruefen und merken; beim Tunnel den Tailscale-Knoten starten, anmelden (Schluessel aus der
#   Antwort-Datei, sonst Anmelde-Link per reach_login_start) und, sobald er angemeldet ist und Funnel darf, dessen Namen
#   als DOMAIN uebernehmen. Ohne fertigen Tunnel bleibt DOMAIN, wie es ist (ein Update mit kurz abwesendem Tailscale
#   loescht die Adresse nie).
reach_prepare() {
  local m
  if [ -n "${REACH_MODE:-}" ]; then
    case "$REACH_MODE" in tunnel|fritzbox|proxy) : ;; *) die "REACH_MODE ungültig: erwartet tunnel, fritzbox oder proxy." ;; esac
    if [ "$(read_env_value "$REACH_CORE_ENV" REACH_MODE 2>/dev/null || true)" != "$REACH_MODE" ]; then
      ensure_lifeagents_dir
      env_upsert "$REACH_CORE_ENV" REACH_MODE "$REACH_MODE"
    fi
  fi
  m="$(reach_mode)"
  [ "$m" = tunnel ] || return 0
  rt_stack_up --no-deps tailscale >/dev/null 2>&1 || { warn "Tunnel: Tailscale-Container ließ sich nicht starten ($(rt_edge_logs_hint tailscale))."; return 0; }
  if _reach_key_login _reach_ts_status _reach_ts_up_key "$(_reach_ts_host)"; then
    _reach_key_wait _reach_ts_key_ready || true
  else
    reach_login_start || true   # ohne Schluessel: Anmelde-Link ausstellen (Wizard bzw. Antwort-Datei-Weg von setup.sh)
    # Angemeldet, aber Name oder Funnel noch nicht da (kurz nach der Anmeldung): bis REACH_KEY_SETTLE_SECS warten, sonst
    # liefe die eine Installation aus dem Wizard ohne Adresse. Nur solange es noch keine Adresse gibt (Updates warten nie).
    if [ -z "${DOMAIN:-}" ] && [ "$REACH_TS_BACKEND" = Running ]; then _reach_key_wait _reach_ts_key_ready || true; fi
  fi
  reach_ts_eval "$(_reach_ts_status)"
  if [ "$REACH_TS_STATE" = running ] && [ -n "$REACH_TS_DNS" ] && reach_funnel_ensure "$REACH_TS_DNS"; then
    if [ "${DOMAIN:-}" != "$REACH_TS_DNS" ]; then
      log "Tunnel steht: Internet-Adresse ${REACH_TS_DNS} (Tailscale Funnel)."
      DOMAIN="$REACH_TS_DNS"; export DOMAIN
      ensure_lifeagents_dir
      env_upsert "$REACH_CORE_ENV" DOMAIN "$DOMAIN"
    fi
  else
    log "Tunnel noch nicht fertig (Tailscale: ${REACH_TS_STATE}) — die Internet-Adresse folgt nach der Anmeldung."
  fi
}

# reach_stop_other <weg> — die Rand-Dienste der anderen Wege anhalten, falls sie laufen (tailscale: sein Funnel nimmt sonst
#   weiter oeffentlich an; wan: 80/443; lan: Heimnetz-Port). Aufrufer erst, wenn der neue Weg steht (sonst waere der Bot
#   dazwischen nicht erreichbar): nach dem Deploy in reach_converge (Tunnel: DOMAIN ist der Tailscale-Name; FritzBox/Proxy: wan
#   bzw. lan laeuft). Nie reset/logout, die Anmeldung bleibt im Volume; wer zurueckwechselt, bekommt den Dienst per rt_stack_up wieder.
reach_stop_other() {
  local own other
  case "$1" in fritzbox) own=wan ;; tunnel) own=tailscale ;; proxy) own=lan ;; *) return 0 ;; esac
  for other in tailscale wan lan; do
    [ "$other" != "$own" ] || continue
    rt_edge_active "$other" || continue
    if rt_edge_stop "$other"; then log "Weg nach außen: ${1} — ${other} angehalten."
    else warn "Weg nach außen: ${other} ließ sich nicht anhalten ($(rt_edge_logs_hint "$other"))."; fi
  done
}

# reach_converge — spaet im Lauf (nach dem Deploy): Rand und Gateway erneuern, FritzBox- bzw. Proxy-Weg anwerfen. Adresse fuer wan schreiben; laeuft wan noch
#   nicht, vorher 80/443 pruefen (belegt -> nichts starten, Hinweis auf den Tunnel); geaenderte Adresse -> wan neu starten.
reach_converge() {
  # Jeder Installer-Lauf (Einrichtung, Update mit und ohne master-Wechsel, reconfigure, Rueckweg) bringt Rand, Gateway und
  # laufende Profil-Dienste auf die Pins dieser compose.yml (lib/runtime.sh rt_stack_refresh).
  rt_stack_refresh || warn "Rand/Gateway ließen sich nicht auf den neuen Stand bringen — es läuft der vorherige ($(rt_edge_logs_hint edge))."
  # Ein neu angelegtes Gateway hat install_llm_gateway nicht mehr gesehen (dessen Pruefung lief vorher) -> hier noch einmal
  # warten; nur die CLI-Laeufe von provision.sh laden install_llm_gateway.sh.
  if declare -F _wait_llm_gateway_health >/dev/null && ! _wait_llm_gateway_health; then
    warn "KI-Gateway antwortet nach der Erneuerung nicht — kein Agent erreicht Claude. Diagnose: $(svc_logs_hint lifeagents-llm-gateway 50)"
  fi
  # Alle Wege enden auf edge:8088: die Liste der oeffentlichen Pfade erst jetzt freigeben (n8n ist eingerichtet).
  if reach_edge_public_write; then log "Rand: Liste der öffentlichen Pfade aktualisiert (edge lädt sie binnen 5 s)."; fi
  if [ "$(reach_mode)" = tunnel ]; then
    # Nach dem Deploy zeigt Telegram auf die Tunnel-Adresse: erst jetzt wan (80/443) anhalten, und nur, wenn DOMAIN der
    # Tailscale-Name ist (Tunnel stand in reach_prepare); sonst bliebe der Bot beim Wechsel ohne Weg.
    reach_ts_eval "$(_reach_ts_status)"
    if [ "$REACH_TS_STATE" = running ] && [ -n "$REACH_TS_DNS" ] && [ "${DOMAIN:-}" = "$REACH_TS_DNS" ]; then reach_stop_other tunnel; fi
    return 0
  fi
  if [ "$(reach_mode)" = proxy ]; then _reach_converge_lan; return 0; fi
  [ "$(reach_mode)" = fritzbox ] || return 0
  [ -n "${DOMAIN:-}" ] || { warn "FritzBox-Weg ohne Internet-Adresse (DOMAIN) — nichts gestartet."; return 0; }
  local changed=1
  reach_wan_write_domain "$DOMAIN" && changed=0
  if rt_edge_active wan; then
    [ "$changed" -eq 0 ] && { rt_edge_restart wan || warn "FritzBox-Weg: wan ließ sich nicht neu starten."; }
    reach_stop_other fritzbox
    return 0
  fi
  if ! reach_ports_free; then
    : > "$REACH_CONF_DIR/ports-busy"
    warn "FritzBox-Weg: Port 80 oder 443 ist auf diesem Rechner schon belegt — nichts gestartet, nichts überschrieben. Empfehlung: der Tunnel."
    return 0
  fi
  rm -f "$REACH_CONF_DIR/ports-busy"
  rt_stack_up --no-deps wan >/dev/null 2>&1 || { warn "FritzBox-Weg: wan ließ sich nicht starten ($(rt_edge_logs_hint wan))."; return 0; }
  reach_stop_other fritzbox   # wan laeuft: erst jetzt Tailscale samt Funnel anhalten
}

# _reach_converge_lan — eigener Proxy: lan starten (nur bei freiem REACH_LAN_PORT, sonst Marke ports-busy wie beim FritzBox-Weg),
#   danach die Dienste der anderen Wege anhalten. Keine Adresse fuer lan: er kennt keine Domain, der Proxy des Nutzers schon.
_reach_converge_lan() {
  [ -n "${DOMAIN:-}" ] || { warn "Proxy-Weg ohne Internet-Adresse (DOMAIN) — nichts gestartet."; return 0; }
  if rt_edge_active lan; then reach_stop_other proxy; return 0; fi
  mkdir -p "$REACH_CONF_DIR"
  if ! rt_host_port_free "$REACH_LAN_PORT"; then
    : > "$REACH_CONF_DIR/ports-busy"
    warn "Proxy-Weg: Port ${REACH_LAN_PORT} ist auf diesem Rechner schon belegt — nichts gestartet, nichts überschrieben."
    return 0
  fi
  rm -f "$REACH_CONF_DIR/ports-busy"
  rt_stack_up --no-deps lan >/dev/null 2>&1 || { warn "Proxy-Weg: lan ließ sich nicht starten ($(rt_edge_logs_hint lan))."; return 0; }
  reach_stop_other proxy
}

# reach_lan_doctor — doctor im Verbund, FritzBox- und Proxy-Weg: antwortet wan (TCP 443) ueber die Adresse des Rechners?
#   Ausgabe: Zeilen "<pass|warn|red>\t<text>". Adresse: LA_HOST_IP aus den Hinweisen der Start-App (echte LAN-Adresse),
#   sonst das Gateway von edge_public (Docker-Zugang des Rechners; auf Docker Desktop kennt der Container die LAN-Adresse
#   nicht). Bleibt die Antwort aus: einmal `rt_edge_restart wan`, dann bis REACH_LAN_TRIES mal messen. Einzige Stelle,
#   an der doctor etwas veraendert, denn nach einem Docker-Neustart blieb 127.0.0.1 erreichbar,
#   LAN und Internet nicht. Tunnel-Weg hat keinen veroeffentlichten Port: nichts zu messen. Proxy-Weg: nur, ob lan laeuft
#   (den Weg vom Proxy des Nutzers misst der Ingress-Check ueber DOMAIN).
REACH_LAN_TRIES="${REACH_LAN_TRIES:-10}"
REACH_LAN_SLEEP="${REACH_LAN_SLEEP:-1}"
reach_lan_doctor() {
  local addr via i rc
  if [ "$(reach_mode)" = proxy ]; then
    if rt_edge_active lan; then printf 'pass\tProxy-Weg: Eingang für den eigenen Reverse Proxy läuft (Port %s dieses Rechners)\n' "$REACH_LAN_PORT"
    elif [ -e "$REACH_CONF_DIR/ports-busy" ]; then printf 'warn\tProxy-Weg: Port %s ist auf diesem Rechner belegt, lan wurde nicht gestartet\n' "$REACH_LAN_PORT"
    else printf 'red\tProxy-Weg: der Container lan läuft nicht — der eigene Reverse Proxy erreicht den Bot nicht (%s)\n' "$(rt_edge_logs_hint lan)"; fi
    return 0
  fi
  [ "$(reach_mode)" = fritzbox ] && [ -s "$REACH_CONF_DIR/domain" ] || return 0
  if ! rt_edge_active wan; then
    if [ -e "$REACH_CONF_DIR/ports-busy" ]; then
      printf 'warn\tFritzBox-Weg: Port 80/443 ist auf diesem Rechner belegt, wan wurde nicht gestartet — Empfehlung: der Tunnel\n'
    else
      printf 'red\tFritzBox-Weg: der Container wan läuft nicht — Telegram erreicht den Bot nicht (Start-App: Neu starten; %s)\n' "$(rt_edge_logs_hint wan)"
    fi
    return 0
  fi
  # Erst auf einen ruhig laufenden wan warten (frisch gestartet, z. B. am Installer-Ende, oder in einer Neustart-Schleife).
  if ! rt_edge_settle wan; then
    printf 'red\tFritzBox-Weg: wan läuft nicht stabil (startet ständig neu oder kommt nicht hoch) — nicht gemessen (%s)\n' "$(rt_edge_logs_hint wan)"
    return 0
  fi
  addr="$(_reach_hint LA_HOST_IP)"
  if printf '%s' "$addr" | grep -qE '^[0-9]+(\.[0-9]+){3}$'; then via='die LAN-Adresse des Rechners'
  else addr="$(rt_host_gateway || true)"; via='den Docker-Zugang des Rechners'; fi
  [ -n "$addr" ] || { printf 'warn\tFritzBox-Weg: Adresse des Rechners nicht ermittelbar, Antwort über LAN nicht gemessen\n'; return 0; }
  # rc 2 = die Probe lief selbst nicht: nie als "antwortet nicht" werten, wan bleibt unberuehrt.
  rc=0; rt_probe_host "$addr" 443 || rc=$?
  case "$rc" in
    0) printf 'pass\tFritzBox-Weg antwortet auf Port 443 über %s (gemessen)\n' "$via"; return 0 ;;
    2) printf 'warn\tFritzBox-Weg: nicht gemessen — der Prüf-Container ließ sich nicht starten (Docker und Prüf-Image kontrollieren), wan bleibt unverändert\n'; return 0 ;;
  esac
  printf 'warn\tFritzBox-Weg antwortet über %s nicht (127.0.0.1 allein reicht nicht) — der Rand wird neu gestartet\n' "$via"
  rt_edge_restart wan || { printf 'red\tFritzBox-Weg: wan ließ sich nicht neu starten (%s)\n' "$(rt_edge_logs_hint wan)"; return 0; }
  for ((i = 0; i < REACH_LAN_TRIES; i++)); do
    rc=0; rt_probe_host "$addr" 443 || rc=$?
    case "$rc" in
      0) printf 'pass\tFritzBox-Weg antwortet nach dem Neustart wieder über %s\n' "$via"; return 0 ;;
      2) printf 'warn\tFritzBox-Weg: nach dem Neustart nicht gemessen — der Prüf-Container ließ sich nicht starten (Docker und Prüf-Image kontrollieren)\n'; return 0 ;;
    esac
    [ "$REACH_LAN_SLEEP" = 0 ] || sleep "$REACH_LAN_SLEEP"
  done
  printf 'red\tFritzBox-Weg antwortet auch nach dem Neustart nicht über %s — Port-Weiterleitung 80/443 in der FritzBox und Docker prüfen (%s)\n' "$via" "$(rt_edge_logs_hint wan)"
}

# reach_ingress_help — was der Nutzer fuer seinen Weg tun muss (Aufrufer: owner_connect.sh emit_ingress_help).
reach_ingress_help() {
  case "$(reach_mode)" in
    tunnel) ui_box 'Erreichbarkeit: Tunnel (Tailscale Funnel)' <<EOF
Telegram erreicht deinen Rechner über ${DOMAIN:-die Tailscale-Adresse} — dafür ist im Router nichts einzustellen.
Den Stand zeigt die App (Anmeldung, Freigabe im Tailscale-Konto). Öffentlich sind nur die Telegram- und
Bestätigungs-Pfade; der n8n-Editor bleibt auf diesem Rechner (http://127.0.0.1:${LA_EDGE_PORT:-<port>}).
Läuft die Geräte-Anmeldung bei Tailscale ab, schweigt der Bot: im Tailscale-Konto unter Machines beim Gerät
„Disable key expiry“ wählen. Schritt für Schritt: Doku-Seite „Tunnel“.
EOF
      ;;
    fritzbox) ui_box 'Erreichbarkeit: FritzBox' <<EOF
Telegram erreicht deinen Rechner über https://${DOMAIN:-<MyFRITZ!-Adresse>}/ — die FritzBox gibt dafür die Ports
80 und 443 an diesen Rechner frei (MyFRITZ!-Freigabe „HTTPS-Server“ plus Port 80). Das Zertifikat holt der Rand
selbst. Öffentlich sind nur die Telegram- und Bestätigungs-Pfade; der n8n-Editor bleibt auf diesem Rechner.
Schritt für Schritt: Doku-Seite „FritzBox einrichten“. Klappt es nicht (z. B. DS-Lite), nimm den Tunnel.
EOF
      ;;
    proxy) ui_box 'Erreichbarkeit: eigener Reverse Proxy' <<EOF
Telegram erreicht deinen Rechner über https://${DOMAIN:-<deine Adresse>}/ — dein Reverse Proxy leitet die Pfade
${LA_PUBLIC_PATHS} per HTTP an Port ${REACH_LAN_PORT} dieses Rechners weiter (TLS macht der Proxy).
Nur diese Pfade antworten dort; der n8n-Editor bleibt auf diesem Rechner.
EOF
      ;;
    *) ui_box 'Erreichbarkeit' <<EOF
Noch kein Weg nach außen gewählt — Telegram erreicht den Bot erst mit Tunnel oder FritzBox (Wizard bzw. App).
EOF
      ;;
  esac
  _INGRESS_HELP_SHOWN=1
}
