#!/usr/bin/env bash
# net_retry.sh — ein Befehl, der in der CI Abbilder holt oder baut, ueberlebt einen kurzen Aussetzer von Spiegel oder Registry.
# Gesourct in den Workflow-Schritten (`. scripts/ci/net_retry.sh`), kein Shebang-Lauf. Die eine Adresse fuer alle Schritte der
# CI (genericity.yml); der Verbund selbst nutzt _rt_retry (provisioning/lib/runtime.sh), die PowerShell-Suiten
# Invoke-TestStackNetRetry (scripts/lib/test_stack.ps1): gleiche Regel, gleiche Netzzeilen.
#
#   ci_net_retry <was> <befehl…>
#
# Bis zu CI_NET_TRIES (5) Versuche, Pause vor Versuch n+1 = n * CI_NET_DELAY (10) s. Wiederholt wird nur, wenn der Versuch
# scheiterte UND seine Ausgabe eine Netzzeile traegt (Verbindung verweigert, Zeitgrenze, Limit, TLS, Spiegel-Rueckfall auf den
# gesperrten Docker Hub); ein echter Fehler (Baufehler, falscher Name) endet sofort. Der Befehl laeuft im Vordergrund und kann ein
# Rohr sein (`f() { git archive … | docker build -; }; ci_net_retry "Bau" f`): die Eingabe entsteht je Versuch neu. Docker Hub
# bleibt gesperrt, nichts wird umgestellt; scheitert der letzte Versuch, bleibt der Exit-Code des Befehls und der Spiegel-Zustand
# (scripts/ci/hub_mirror.sh status) steht im Log: Docker meldet bei einem Spiegel-Ausfall nur den Rueckfall auf den Hub, nie den
# Grund. Stdout und stderr des Befehls gehen beide auf stdout (der Befehl darf keine Ausgabe liefern, die ein Aufrufer parst).
# Test: scripts/dev/ci_images_test.ps1 (Abschnitt net_retry).

_CI_NET_PATTERN='refused|toomanyrequests|timeout|timed out|no such host|reset by peer|unauthorized|unexpected eof|tls handshake|bad gateway|service unavailable|could not resolve|failed to resolve|failed to fetch anonymous token|connection reset|i/o timeout|network is unreachable|registry-1\.docker\.io|index\.docker\.io'

ci_net_retry() {
  local what="$1" n=1 tries="${CI_NET_TRIES:-5}" delay="${CI_NET_DELAY:-10}" out rcf rc line here
  shift
  here="$(dirname "${BASH_SOURCE[0]}")"
  out="$(mktemp)"; rcf="$(mktemp)"
  while :; do
    # `a && b || c` statt `if`: unter set -e und pipefail darf der Befehl scheitern, ohne den Schritt zu beenden.
    ( "$@" && echo 0 > "$rcf" || echo "$?" > "$rcf" ) 2>&1 | tee "$out"
    rc="$(cat "$rcf")"
    if [ "$rc" = 0 ]; then rm -f "$out" "$rcf"; return 0; fi
    if ! grep -qiE "$_CI_NET_PATTERN" "$out"; then rm -f "$out" "$rcf"; return "$rc"; fi
    line="$(grep -iE "$_CI_NET_PATTERN" "$out" | head -n1 | cut -c1-200)"
    if [ "$n" -ge "$tries" ]; then
      echo "::error title=Netzfehler::${what} nach ${tries} Versuchen nicht geklappt (erste Netzzeile: ${line})"
      bash "$here/hub_mirror.sh" status 2>&1 || true
      rm -f "$out" "$rcf"; return "$rc"
    fi
    echo "::warning title=Netz-Wiederholung::${what} scheiterte (Versuch ${n}/${tries}: ${line}) - neuer Versuch in $((n * delay)) s"
    sleep "$((n * delay))"; n=$((n + 1))
  done
}
