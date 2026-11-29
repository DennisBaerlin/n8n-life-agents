#!/usr/bin/env bash
# images_real.sh — echter Gegentest zu images_cases.sh (IP): images_prune_own gegen echtes Docker. Baut winzige eigene Abbilder
# aus scratch (kein Download), Namen mit Vorsatz "$P/" (Standard la-prune-test), legt einen gestoppten Container auf einem an
# und raeumt am Ende alles mit diesem Vorsatz weg. Prueft, was die Attrappe nicht nachbildet: rm einer Ref bei einem Abbild unter
# zwei Namen, Ablehnung bei gestopptem Container, Vergleich der echten Abbild-ID.
# Braucht docker und bash (Git Bash reicht), kein Substrat, kein Netz.
# real-path-test: none (dieser Test ist selbst der echte Weg; ersetzt ist nur require_root, Docker Desktop braucht kein root)
# Usage: bash tests/mock_runtime/images_real.sh [vorsatz]     Ausgabe je Fall "PASS <fall>" / "FAIL <fall>: <grund>"; Exit = Anzahl FAIL.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
P="${1:-la-prune-test}"
fails=0
pass() { printf 'PASS %s\n' "$1"; }
fail() { printf 'FAIL %s: %s\n' "$1" "$2"; fails=$((fails + 1)); }
W="$(mktemp -d)"
# shellcheck disable=SC2329  # aufgerufen ueber trap EXIT
cleanup() {
  docker rm -f "${P}-user" >/dev/null 2>&1 || true
  docker image ls --format '{{.Repository}}:{{.Tag}}' | grep "^${P}/" | xargs -r docker image rm -f >/dev/null 2>&1 || true
  rm -rf "$W"
}
trap cleanup EXIT

mk() {   # mk <tag> <inhalt> — winziges Abbild aus scratch; Kontext als tar-Strom (Pfade der Git Bash kennt docker unter Windows nicht)
  local b="$W/b/${1//:/_}"; mkdir -p "$b"; printf '%s\n' "$2" > "$b/f"
  printf 'FROM scratch\nCOPY f /f\nLABEL io.lifeagents.test=%s\n' "$P" > "$b/Dockerfile"
  tar -C "$b" -c Dockerfile f | docker build -q -t "${P}/$1" - >/dev/null
}
mk m:old alt; mk m:prev vorher; mk m:cur jetzt; mk pg:old pgalt; mk m:used belegt; mk nb:x nachbar
docker tag "${P}/m:cur" "${P}/m:alias"
docker create --name "${P}-user" "${P}/m:used" /f >/dev/null

# hand-injected: im master setzt compose.yml Betriebsart und laufendes Abbild; der Test gibt sie wie dort vor
export LANG=C.UTF-8 LC_ALL=C.UTF-8 LIFEAGENTS_RUNTIME=compose LA_MASTER_IMAGE="${P}/m:cur"
# shellcheck source=../../provisioning/lib/common.sh
. "$ROOT/provisioning/lib/common.sh"
# shellcheck source=../../provisioning/lib/images_cli.sh
. "$ROOT/provisioning/lib/images_cli.sh"
require_root() { :; }
d="$W/s"; mkdir -p "$d/bk" "$d/swap" "$d/state"
LA_COMPOSE_FILE="$d/compose.yml"; UPGRADE_BACKUP_DIR="$d/bk"; UPGRADE_STATE_DIR="$d/state"; UPGRADE_MARKER="$d/state/upgrade.pending"
SWAP_DIR="$d/swap"; SWAP_STATE="$d/swap/state"
printf '%s\n' 'name: lifeagents' 'x-images:' "  master: &img_master \${LA_MASTER_IMAGE:-${P}/m:cur}" 'services: {}' > "$LA_COMPOSE_FILE"
printf 'FROM_MASTER_IMAGE=%s/m:prev\n' "$P" > "$d/bk/pre-upgrade-1.dump.gpg.meta"; : > "$d/bk/pre-upgrade-1.dump.gpg"
printf '%s\n' "${P}/m:old" "${P}/pg:old" "${P}/m:used" "${P}/m:alias" > "$d/state/$LA_OWN_IMAGES_FILE"
: > "$d/state/$LA_FOREIGN_IMAGES_FILE"

out="$(images_prune_own 2>/dev/null)"
have() { docker image inspect "$1" >/dev/null 2>&1; }
if ! have "${P}/m:old" && ! have "${P}/pg:old"; then pass IR.altstaende-weg; else fail IR.altstaende-weg "out=[$out]"; fi
if have "${P}/m:prev"; then pass IR.rueckweg-bleibt; else fail IR.rueckweg-bleibt "m:prev fehlt"; fi
if have "${P}/m:cur" && have "${P}/m:alias"; then pass IR.alias-eines-gebrauchten-bleibt; else fail IR.alias-eines-gebrauchten-bleibt "out=[$out]"; fi
if have "${P}/m:used"; then pass IR.gestoppter-container-schuetzt; else fail IR.gestoppter-container-schuetzt "entfernt"; fi
if have "${P}/nb:x"; then pass IR.nachbar-bleibt; else fail IR.nachbar-bleibt "entfernt"; fi
if grep -qxF "${P}/m:used" "$d/state/$LA_OWN_IMAGES_FILE" && ! grep -qxF "${P}/m:old" "$d/state/$LA_OWN_IMAGES_FILE"; then
  pass IR.liste-nachgefuehrt; else fail IR.liste-nachgefuehrt "$(tr '\n' ' ' < "$d/state/$LA_OWN_IMAGES_FILE")"; fi
exit "$fails"
