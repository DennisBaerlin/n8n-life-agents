# patch_dir_cases.sh — Faelle PD*: Korrektur-Ordner der n8n-Korrekturen im Docker-Verbund (lib/n8n_patches.sh
# _apply_n8n_patches_compose, n8n_patches_prune; Aufraeumen in upgrade_finish). Der Ordner im Volume heisst <id>@<n8n-Version>,
# compose.yml haengt genau diesen Unterpfad ein: eine Container-Definition sieht nie Dateien einer anderen n8n-Fassung, auch nach
# einem Abbruch mitten im Update oder einem Neustart des Rechners. Eingebunden von cases.sh (dieselben Attrappen, $W, pass/fail/eq).
# Echter Code; ersetzt sind der Zugriff auf Docker (n8n_image_tar liefert ein Test-Verzeichnis, rt_n8n_mounted_subpaths die
# Unterpfade des vorhandenen n8n-Containers aus PD_MOUNTED), die Korrektur-Tabelle samt Ersatz-Paaren sowie warn/ok.
# real-path-test: .github/workflows/genericity.yml (compose-stack-cold: Anlegen und Einhaengen, doctor prueft die Korrektur im laufenden
# n8n); Aufraeumen nach einem n8n-Wechsel: none (kein automatischer Test springt im Verbund ueber eine n8n-Version)
# shellcheck shell=bash disable=SC2030,SC2031,SC2034,SC2154,SC2329  # Attrappen-Funktionen ruft der Lib-Code; fails/W/ROOT setzt cases.sh

# shellcheck source=/dev/null
. "$ROOT/provisioning/lib/n8n_patches.sh"
# shellcheck source=/dev/null
. "$ROOT/provisioning/lib/upgrade_guard.sh"
rt_n8n_mounted_subpaths() { [ -z "${PD_MOUNTED:-}" ] || printf '%s\n' "$PD_MOUNTED"; }

PD="$W/pd"; mkdir -p "$PD/img/pkg/dist"
printf 'const a = 1;\nconst b = 2;\n' > "$PD/img/pkg/dist/f.js"
printf 'nebendatei\n' > "$PD/img/pkg/dist/g.js"
pd_sha() { sha256sum < "$1" | cut -d' ' -f1; }
pd_ls() { find "$1" -mindepth 1 -maxdepth 1 -printf '%f\n' 2>/dev/null | sort | paste -sd' '; }
PD_ORIG="$(pd_sha "$PD/img/pkg/dist/f.js")"
printf 'const a = 1;\nconst b = 3;\n' > "$PD/want.js"
PD_WANT="$(pd_sha "$PD/want.js")"

# pd_apply <out> [orig-sha] [ziel-sha] [anker] — wendet die Test-Korrektur 'fix' mit dem echten _apply_n8n_patches_compose an;
#   Ausgabe: N8N_PATCH_CHANGED und die Warnungen. Image = n8nio/n8n:9.9.9 (Ordner fix@9.9.9).
pd_apply() (
  # hand-injected: Betriebsart, Image-Name und Ziel-Ordner sind die Eingaben des Falls (Verbund ohne laufenden master)
  export LIFEAGENTS_RUNTIME=compose LA_N8N_IMAGE="n8nio/n8n:9.9.9@sha256:x" N8N_PATCH_DIR="$1"
  N8N_IMAGE_NPM_ROOT=/img
  N8N_PATCHES=("fix|pkg/dist/f.js|${2:-$PD_ORIG}|${3:-$PD_WANT}|Testgrund")
  PD_ANCHOR="${4:-const b = 2;}"
  _n8n_patch_pairs() { printf '[["%s", "const b = 3;"]]' "$PD_ANCHOR"; }
  _n8n_patch_anchor() { printf '%s' 'const b = 2;'; }
  n8n_image_tar() { [ -d "$PD/img/pkg/${1#/img/pkg/}" ] || return 1; tar -C "$PD/img/pkg/${1#/img/pkg/}" -cf - .; }
  warn() { printf 'WARN %s\n' "$*"; }; ok() { :; }
  apply_n8n_patches
  printf 'changed=%s\n' "$N8N_PATCH_CHANGED"
)

# PD-a: der Ordner traegt die Version des Images, samt Nachbardateien; die Datei ist korrigiert, n8n muss neu starten.
_pd_out="$(pd_apply "$PD/o1")"
eq PD-a.ordner-mit-version "fix@9.9.9" "$(pd_ls "$PD/o1")"
eq PD-a.datei-korrigiert "$PD_WANT" "$(pd_sha "$PD/o1/fix@9.9.9/f.js" 2>/dev/null)"
eq PD-a.nachbardatei-dabei 'nebendatei' "$(cat "$PD/o1/fix@9.9.9/g.js" 2>/dev/null)"
eq PD-a.neustart changed=1 "$(printf '%s\n' "$_pd_out" | tail -n1)"
eq PD-a.zweitlauf-ohne-neustart changed=0 "$(pd_apply "$PD/o1" | tail -n1)"

# PD-b: passt die Korrektur nicht zur Image-Fassung, liegt im versionierten Ordner die unveraenderte Kopie des Images (n8n startet
#   ungepatcht, doctor meldet es), nie ein vorher dort liegender Stand. Vorbelegt ist der Ordner mit einer gepatchten Fassung.
for _pd in 'b1:hash:fremd' 'b2:anker:x' 'b3:ziel:x'; do
  _pd_n="${_pd%%:*}"; _pd_k="$(printf '%s' "$_pd" | cut -d: -f2)"
  rm -rf "$PD/o2"; mkdir -p "$PD/o2/fix@9.9.9"; cp "$PD/want.js" "$PD/o2/fix@9.9.9/f.js"
  case "$_pd_k" in
    hash)  _pd_out="$(pd_apply "$PD/o2" "$(printf 'b%.0s' {1..64})")" ;;
    anker) _pd_out="$(pd_apply "$PD/o2" "" "" 'const c = 9;')" ;;
    ziel)  _pd_out="$(pd_apply "$PD/o2" "" "$(printf 'c%.0s' {1..64})")" ;;
  esac
  eq "PD-${_pd_n}.${_pd_k}-image-kopie" "$PD_ORIG" "$(pd_sha "$PD/o2/fix@9.9.9/f.js" 2>/dev/null)"
  eq "PD-${_pd_n}.${_pd_k}-nachbardatei" 'nebendatei' "$(cat "$PD/o2/fix@9.9.9/g.js" 2>/dev/null)"
  eq "PD-${_pd_n}.${_pd_k}-warnt" 1 "$(printf '%s\n' "$_pd_out" | grep -c '^WARN .*fix')"
  eq "PD-${_pd_n}.${_pd_k}-neustart" changed=1 "$(printf '%s\n' "$_pd_out" | tail -n1)"
done

# PD-c: fehlt die Datei im Image, entsteht kein Ordner (n8n startet dann laut nicht, statt still mit fremder Fassung).
mv "$PD/img/pkg/dist" "$PD/img/pkg/dist.weg"
_pd_out="$(pd_apply "$PD/o3")"
eq PD-c.kein-ordner '' "$(pd_ls "$PD/o3")"
eq PD-c.warnt 1 "$(printf '%s\n' "$_pd_out" | grep -c '^WARN .*nicht gefunden')"
mv "$PD/img/pkg/dist.weg" "$PD/img/pkg/dist"

# PD-g: ein kurzer Fehler beim ersten Zugriff auf das Image (der `docker run` laedt es dabei nach) legt den Ordner trotzdem an, die
#   Korrektur liest das Image mehrmals; scheitert jeder Versuch, entsteht kein Ordner, und die Warnung nennt die letzte Meldung.
# hand-injected: PD_FAILS = Anzahl der Fehlversuche vor dem ersten Erfolg ist die Eingabe des Falls; Pause 0 haelt den Test schnell
pd_flaky() ( export LIFEAGENTS_RUNTIME=compose LA_N8N_IMAGE="n8nio/n8n:9.9.9@sha256:x" N8N_PATCH_DIR="$1" N8N_IMAGE_READ_PAUSE=0
  N8N_IMAGE_NPM_ROOT=/img; N8N_PATCHES=("fix|pkg/dist/f.js|$PD_ORIG|$PD_WANT|Testgrund"); rm -f "$PD/tries"
  _n8n_patch_pairs() { printf '[["const b = 2;", "const b = 3;"]]'; }
  n8n_image_tar() { echo x >> "$PD/tries"
    if [ "$(wc -l < "$PD/tries")" -le "$PD_FAILS" ]; then echo 'pull abgebrochen: Verbindung getrennt' >&2; return 1; fi
    tar -C "$PD/img/pkg/dist" -cf - .; }
  warn() { printf 'WARN %s\n' "$*"; }; ok() { :; }
  apply_n8n_patches; printf 'changed=%s\n' "$N8N_PATCH_CHANGED" )
_pd_out="$(PD_FAILS=2 pd_flaky "$PD/o8")"
eq PD-g.zwei-fehlversuche-ordner-da "$PD_WANT" "$(pd_sha "$PD/o8/fix@9.9.9/f.js" 2>/dev/null)"
eq PD-g.zwei-fehlversuche-versuche 3 "$(wc -l < "$PD/tries")"
eq PD-g.zwei-fehlversuche-keine-warnung 0 "$(printf '%s\n' "$_pd_out" | grep -c '^WARN ')"
_pd_out="$(PD_FAILS=99 pd_flaky "$PD/o9")"
eq PD-g.immer-fehl-kein-ordner '' "$(pd_ls "$PD/o9")"
eq PD-g.immer-fehl-drei-versuche 3 "$(wc -l < "$PD/tries")"
eq PD-g.immer-fehl-warnt-mit-meldung 1 "$(printf '%s\n' "$_pd_out" | grep -c '^WARN .*Verbindung getrennt')"

# PD-d: Ordner anderer Versionen und gestrichener Korrekturen bleiben, solange ein Update offen ist (Merkzettel: der alte
#   Container kann sie noch einhaengen, der Rueckweg braucht sie); upgrade_finish raeumt sie weg, ein Lauf ohne Merkzettel auch.
rm -rf "$PD/o4"; mkdir -p "$PD/o4/fix" "$PD/o4/fix@9.9.8" "$PD/o4/weg@9.9.9" "$PD/st"
UPGRADE_MARKER="$PD/st/upgrade.pending"; printf 'BACKUP=\n' > "$UPGRADE_MARKER"
pd_apply "$PD/o4" >/dev/null
eq PD-d.offenes-update-behaelt 'fix fix@9.9.8 fix@9.9.9 weg@9.9.9' "$(pd_ls "$PD/o4")"
# hand-injected: wie pd_apply, dazu der Sicherungs-Ordner von upgrade_finish
( export LIFEAGENTS_RUNTIME=compose LA_N8N_IMAGE="n8nio/n8n:9.9.9@sha256:x" N8N_PATCH_DIR="$PD/o4"
  N8N_PATCHES=("fix|pkg/dist/f.js|$PD_ORIG|$PD_WANT|Testgrund"); UPGRADE_BACKUP_DIR="$PD/bk"; ok() { :; }
  upgrade_finish )
eq PD-d.upgrade-finish-raeumt 'fix@9.9.9' "$(pd_ls "$PD/o4")"
rm -rf "$PD/o5"; mkdir -p "$PD/o5/fix@9.9.8"; rm -f "$UPGRADE_MARKER"
pd_apply "$PD/o5" >/dev/null
eq PD-d.ohne-update-raeumt 'fix@9.9.9' "$(pd_ls "$PD/o5")"

# PD-e: ohne lesbare Version im Image-Namen wird nichts angelegt (ein Ordner ohne Version hinge in keiner compose.yml).
# hand-injected: der Image-Name ohne Version ist die Eingabe des Falls
_pd_out="$( export LIFEAGENTS_RUNTIME=compose LA_N8N_IMAGE="n8nio/n8n@sha256:x" N8N_PATCH_DIR="$PD/o6"; N8N_IMAGE_NPM_ROOT=/img
  N8N_PATCHES=("fix|pkg/dist/f.js|$PD_ORIG|$PD_WANT|Testgrund")
  _n8n_patch_pairs() { printf '[["const b = 2;", "const b = 3;"]]'; }
  n8n_image_tar() { tar -C "$PD/img/pkg/dist" -cf - .; }; warn() { printf 'WARN %s\n' "$*"; }; ok() { :; }
  apply_n8n_patches )"
eq PD-e.ohne-version-kein-ordner '' "$(pd_ls "$PD/o6")"
eq PD-e.ohne-version-warnt 1 "$(printf '%s\n' "$_pd_out" | grep -c '^WARN ')"

# PD-f: einen Ordner, den der vorhandene n8n-Container noch einhaengt, raeumt auch ein Lauf ohne Merkzettel nicht weg (upgrade_detect
#   legt keinen an, wenn die Datenbank fehlt; ein Abbruch vor dem Neuanlegen und ein Neustart des Rechners starteten den alten Container).
rm -rf "$PD/o7"; mkdir -p "$PD/o7/fix@9.9.8" "$PD/o7/weg@9.9.9"
PD_MOUNTED='fix@9.9.8' pd_apply "$PD/o7" >/dev/null
eq PD-f.eingehaengt-bleibt 'fix@9.9.8 fix@9.9.9' "$(pd_ls "$PD/o7")"
