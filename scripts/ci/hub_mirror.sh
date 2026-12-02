#!/usr/bin/env bash
# hub_mirror.sh — Docker Hub im CI-Job durch den Spiegel auf ghcr.io ersetzen (gefuellt von scripts/ci_images.ps1 -Mirror,
# Workflow mirror-images.yml). Docker Hub begrenzt anonyme Pulls je Runner-Adresse; die geteilten Jobs liefen in toomanyrequests.
#
# Wie: Docker zieht Hub-Abbilder ueber einen eingetragenen Spiegel (registry-mirrors in /etc/docker/daemon.json, per reload
# ohne Neustart). Ein Spiegel muss Hubs Pfade an der Wurzel bedienen (/v2/library/busybox/...), ghcr legt sie unter
# /v2/<owner>/mirror/library/busybox/... ab: ein nginx auf 127.0.0.1 schreibt den Pfad um und meldet sich mit dem Job-Token an.
# Docker legt die Abbilder unter ihrem Hub-Namen ab wie bei einem Pull von Hub; ein leeres Docker bleibt leer (genericity prueft,
# dass die Installation selbst laedt). Danach zeigen die Hub-Namen in /etc/hosts ins Leere: was am Spiegel vorbei will
# (Abbild fehlt im Spiegel, Client-Werkzeug ohne Daemon), scheitert laut statt still von Hub zu laden.
# Dienst-Container eines Jobs startet GitHub vor dem ersten Schritt: die nennen den Spiegel direkt (scripts/ci_hub_lint.ps1).
#
# Aufruf (Schritt .github/actions/hub-mirror):
#   bash scripts/ci/hub_mirror.sh start      # nginx, Daemon-Eintrag, Hub-Sperre, Selbsttest
#   bash scripts/ci/hub_mirror.sh config     # nur der Daemon-Eintrag, z. B. nachdem ein Job Docker samt /etc/docker entfernt hat
#   bash scripts/ci/hub_mirror.sh status     # nur lesend: Antwort des Umleiters, nginx-Logs (bei einem Pull-Fehler im Job)
# Umgebung: GHCR_OWNER (github.repository_owner), GHCR_TOKEN (github.token mit packages: read; nur fuer start),
#   HUB_MIRROR_BLOCK=false laesst Docker Hub offen (nur linux-setup-debian: die VM laedt wie beim Nutzer direkt von Hub).
# Exit: 0 = aktiv; 1 = Werkzeug fehlt, Anmeldung an ghcr scheitert oder Daemon uebernimmt den Spiegel nicht.
set -euo pipefail

PORT="${HUB_MIRROR_PORT:-5555}"
MIRROR_URL="http://127.0.0.1:$PORT"
DIR="${RUNNER_TEMP:-/tmp}/hub-mirror"
HUB_HOSTS='registry-1.docker.io index.docker.io auth.docker.io registry.hub.docker.com docker.io production.cloudflare.docker.com'

fail() { echo "::error::hub_mirror: $*" >&2; exit 1; }

daemon_config() {
  command -v jq >/dev/null || fail 'jq fehlt'
  sudo mkdir -p /etc/docker
  local cur='{}'
  if sudo test -s /etc/docker/daemon.json; then cur="$(sudo cat /etc/docker/daemon.json)"; fi
  printf '%s' "$cur" | jq --arg m "$MIRROR_URL" '."registry-mirrors" = [$m]' | sudo tee /etc/docker/daemon.json.new >/dev/null
  sudo mv /etc/docker/daemon.json.new /etc/docker/daemon.json
}

start_proxy() {
  : "${GHCR_OWNER:?GHCR_OWNER fehlt}" "${GHCR_TOKEN:?GHCR_TOKEN fehlt}"
  command -v nginx >/dev/null || fail 'nginx fehlt auf dem Runner'
  local owner bearer
  owner="$(printf '%s' "$GHCR_OWNER" | tr '[:upper:]' '[:lower:]')"
  # ghcr nimmt das Token base64-kodiert als Bearer (kein Token-Tausch, gilt so lange wie das Job-Token).
  bearer="$(printf '%s' "$GHCR_TOKEN" | base64 -w0)"
  echo "::add-mask::$bearer"
  mkdir -p "$DIR/tmp"
  (
    umask 077
    cat > "$DIR/nginx.conf" <<EOF
worker_processes 1;
pid $DIR/nginx.pid;
error_log $DIR/error.log warn;
events {}
http {
  access_log $DIR/access.log;
  client_body_temp_path $DIR/tmp/body;
  proxy_temp_path $DIR/tmp/proxy;
  fastcgi_temp_path $DIR/tmp/fastcgi;
  uwsgi_temp_path $DIR/tmp/uwsgi;
  scgi_temp_path $DIR/tmp/scgi;
  server {
    listen 127.0.0.1:$PORT;
    proxy_http_version 1.1;
    proxy_ssl_server_name on;
    # nginx prueft das Zertifikat des Ziels sonst nicht, und das Token ginge an jeden, der sich als ghcr.io ausgibt.
    proxy_ssl_verify on;
    proxy_ssl_verify_depth 3;
    proxy_ssl_trusted_certificate /etc/ssl/certs/ca-certificates.crt;
    proxy_set_header Host ghcr.io;
    proxy_set_header Authorization "Bearer $bearer";
    proxy_buffering off;
    proxy_request_buffering off;
    # Blobs leitet ghcr per 307 an einen anderen Host weiter: Docker folgt selbst, nichts umschreiben.
    proxy_redirect off;
    location = /v2/ { proxy_pass https://ghcr.io; }
    location /v2/ {
      rewrite ^/v2/(.*)\$ /v2/$owner/mirror/\$1 break;
      proxy_pass https://ghcr.io;
    }
  }
}
EOF
  )
  nginx -e "$DIR/error.log" -p "$DIR" -c "$DIR/nginx.conf" || fail "nginx startet nicht: $(tail -n 5 "$DIR/error.log" 2>/dev/null)"
  local code=''
  for _ in $(seq 1 20); do
    code="$(curl -s -o /dev/null -w '%{http_code}' "$MIRROR_URL/v2/" || true)"
    [ "$code" = 200 ] && break
    sleep 0.5
  done
  [ "$code" = 200 ] || fail "ghcr.io lehnt die Anmeldung ab (HTTP $code; braucht der Job permissions: packages: read?)"
}

block_hub() {
  local h
  for h in $HUB_HOSTS; do printf '0.0.0.0 %s\n:: %s\n' "$h" "$h"; done | sudo tee -a /etc/hosts >/dev/null
  [ "$(getent hosts registry-1.docker.io | awk '{print $1; exit}')" = '::' ] \
    || [ "$(getent ahostsv4 registry-1.docker.io | awk '{print $1; exit}')" = 0.0.0.0 ] \
    || fail 'Docker-Hub-Sperre in /etc/hosts greift nicht'
}

case "${1:-}" in
  config)
    daemon_config
    ;;
  start)
    start_proxy
    daemon_config
    if systemctl is-active --quiet docker; then
      sudo systemctl reload docker
      for _ in $(seq 1 20); do
        docker info --format '{{json .RegistryConfig.Mirrors}}' 2>/dev/null | grep -qF "$MIRROR_URL" && break
        sleep 0.5
      done
      docker info --format '{{json .RegistryConfig.Mirrors}}' | grep -qF "$MIRROR_URL" || fail 'Docker uebernimmt den Spiegel nicht'
    fi
    if [ "${HUB_MIRROR_BLOCK:-true}" = false ]; then
      echo "hub_mirror: Spiegel aktiv ($MIRROR_URL -> ghcr.io), Docker Hub bleibt offen"
    else
      block_hub
      echo "hub_mirror: Spiegel aktiv ($MIRROR_URL -> ghcr.io), Docker Hub gesperrt"
    fi
    ;;
  status)
    # Zustand des Spiegels fuer die Fehlersuche (Schritt "Container-Logs sammeln"): Docker meldet bei einem Aussetzer des Spiegels
    # nur den Rueckfall auf den gesperrten Docker Hub ("dial tcp 0.0.0.0:443: connection refused"), nie den Grund des Spiegels.
    # Nur lesend, nie das Token (nginx loggt keine Header). Fehlt der Ordner, lief `start` in diesem Job nicht.
    echo "hub_mirror status: $MIRROR_URL/v2/ -> HTTP $(curl -s -o /dev/null -m 5 -w '%{http_code}' "$MIRROR_URL/v2/" 2>/dev/null || true) (000 = keine Antwort)"
    if [ -s "$DIR/nginx.pid" ] && kill -0 "$(cat "$DIR/nginx.pid")" 2>/dev/null; then echo "nginx: laeuft (PID $(cat "$DIR/nginx.pid"))"; else echo "nginx: laeuft nicht"; fi
    echo "Docker-Spiegel: $(docker info --format '{{json .RegistryConfig.Mirrors}}' 2>&1 | head -n1)"
    echo "--- nginx error.log (letzte 20)"; tail -n 20 "$DIR/error.log" 2>/dev/null || echo "(keine)"
    echo "--- nginx access.log: Antworten ab 400 (letzte 20)"; awk '$9 >= 400' "$DIR/access.log" 2>/dev/null | tail -n 20 || true
    echo "--- nginx access.log (letzte 5)"; tail -n 5 "$DIR/access.log" 2>/dev/null || echo "(keine)"
    ;;
  *)
    echo "Aufruf: hub_mirror.sh start|config|status" >&2; exit 1
    ;;
esac
