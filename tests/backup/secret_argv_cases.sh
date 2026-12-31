#!/usr/bin/env bash
# secret_argv_cases.sh — kein Geheimnis im argv beim Bau der Zugaenge in der Sicherung (access.json, provisioning/lib/backup_cli.sh).
#   /proc/<pid>/cmdline ist fuer jeden Nutzer lesbar (provisioning/CLAUDE.md *Secrets nie im argv*). Ein jq-Shim vorn im PATH
#   schreibt jede Kommandozeile mit, die der Bau startet; kein Markerwert darf darin stehen.
#   Gerufen aus tests/backup/cases.sh (S.secret-argv); laeuft auch allein in jedem Container mit bash + jq.
# real-path-test: tests/backup/cases.sh (Restore mit Zugang)
#
# Usage: bash secret_argv_cases.sh <root>      Ausgabe je Fall "PASS <fall>" / "FAIL <fall>: <grund>"; Exit = Anzahl FAIL.
# shellcheck disable=SC2034,SC2329  # Stubs gelten fuer die gesourcten Funktionen, die sie rufen
set -uo pipefail
ROOT="$1"
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
fails=0
pass() { printf 'PASS %s\n' "$1"; }
fail() { printf 'FAIL %s: %s\n' "$1" "$2"; fails=$((fails + 1)); }

REAL_JQ="$(command -v jq)"
mkdir -p "$W/bin"
printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "%s/argv.log"\nexec "%s" "$@"\n' "$W" "$REAL_JQ" > "$W/bin/jq"
chmod +x "$W/bin/jq"
export PATH="$W/bin:$PATH"
: > "$W/argv.log"

export LIFEAGENTS_LIB="$ROOT" LIFEAGENTS_DIR="$W/etc" LANG=C.UTF-8 LC_ALL=C.UTF-8
mkdir -p "$LIFEAGENTS_DIR"
# shellcheck source=/dev/null
. "$ROOT/provisioning/lib/common.sh"

# shellcheck source=/dev/null
. "$ROOT/provisioning/lib/backup_cli.sh"
M_ACC='MARKERacc76'
: > "$W/argv.log"
out="$(_bkp_access_put '{}' host ZZ_KEY "$M_ACC")"
case "$out" in *"\"ZZ_KEY\":\"$M_ACC\""*) pass '_bkp_access_put setzt den Wert' ;; *) fail '_bkp_access_put' "Ausgabe ohne Wert: $out" ;; esac
if [ -s "$W/argv.log" ]; then pass 'jq-Shim hat mitgeschrieben'; else fail 'jq-Shim' 'leer (Test prueft nichts)'; fi
if grep -qF "$M_ACC" "$W/argv.log"; then fail '_bkp_access_put ohne argv' 'Wert in der jq-Kommandozeile'; else pass '_bkp_access_put ohne argv'; fi

exit "$fails"
