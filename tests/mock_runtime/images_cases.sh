# images_cases.sh — IP: alte eigene Abbilder nach einem erfolgreichen Einspielen aufraeumen (images_cli.sh images_prune_own).
# Eingebunden von cases.sh nach dem Abschnitt IK (nutzt ik_compose und die Pfad-Variablen von images keep).
# Eigene docker-Attrappe mit Abbild-Zustand (Zeilen "<ref> <id> [<nummer>]", Nummer = master-Abbild): `image inspect [-f {{.Id}}] <ref>`, `image rm <ref>` (ohne -f;
# STUB_INUSE = Refs, die ein Container nutzt -> Docker lehnt ab). Wie echtes Docker: rm einer Ref entfernt nur diese Ref.
# real-path-test: none (das Aufraeumen gegen echtes Docker laeuft in keinem Gate; die Attrappe bildet nur nach, dass rm einer Ref die uebrigen stehen laesst)
# shellcheck shell=bash disable=SC2016,SC2034,SC2329  # ${LA_MASTER_IMAGE…} ist Text der compose-Datei; Pfad-Variablen liest images_cli.sh; Attrappen ruft der Lib-Code
mkdir -p "$W/ipbin"
cat > "$W/ipbin/docker" <<'STUB'
#!/usr/bin/env bash
s="$IP_STATE"
case "$1 ${2:-}" in
  "image inspect")
    ref="${*: -1}"; id="$(awk -v r="$ref" '$1 == r {print $2; exit}' "$s")"
    [ -n "$id" ] || { echo "Error: No such image: $ref" >&2; exit 1; }
    n="$(awk -v r="$ref" '$1 == r {print $3; exit}' "$s")"
    if [ "${3:-}" = -f ]; then case "$4" in
      *lifeagents.core*) echo "${n:+1}" ;; *Config.Env*) printf 'RELEASE_TAG=%s\n\n' "$n" ;; *) printf '%s\n' "$id" ;; esac; fi; exit 0 ;;
  "image rm")
    ref="${*: -1}"; case " ${STUB_INUSE:-} " in *" $ref "*) echo "Error: image is being used by a container" >&2; exit 1 ;; esac
    awk -v r="$ref" '$1 != r' "$s" > "$s.n" && mv -f "$s.n" "$s"; exit 0 ;;
esac
echo "ip-docker: unerwartet: $*" >&2; exit 9
STUB
chmod +x "$W/ipbin/docker"

ip_case() (   # ip_case [--dry-run] [ohne-merkliste] -> "<stdout von prune>|<abbilder danach>|<eigene liste danach>"
  local d="$W/ip"; rm -rf "$d"; mkdir -p "$d/bk" "$d/swap" "$d/state"
  # hand-injected: im master setzt compose.yml LA_MASTER_IMAGE (laufendes Abbild); der Fall gibt es wie dort vor
  export LIFEAGENTS_RUNTIME=compose LA_MASTER_IMAGE='reg.example/master@sha256:cccc' IP_STATE="$d/imgs" PATH="$W/ipbin:$PATH"
  require_root() { :; }
  LA_COMPOSE_FILE="$d/compose.yml"; UPGRADE_BACKUP_DIR="$d/bk"; UPGRADE_STATE_DIR="$d/state"; UPGRADE_MARKER="$d/state/upgrade.pending"
  SWAP_DIR="$d/swap"; SWAP_STATE="$d/swap/state"
  ik_compose "$LA_COMPOSE_FILE" '${LA_MASTER_IMAGE:-reg.example/master@sha256:cccc}' p3
  # Eine aufbewahrte Sicherung (Rueckweg auf den vorigen Stand aaaa/p1).
  ik_compose "$d/bk/pre-upgrade-1.dump.gpg.compose.yml" '${LA_MASTER_IMAGE:-reg.example/master@sha256:aaaa}' p1
  printf 'FROM_RELEASE=v9.0.0\nFROM_MASTER_IMAGE=reg.example/master@sha256:aaaa\n' > "$d/bk/pre-upgrade-1.dump.gpg.meta"
  : > "$d/bk/pre-upgrade-1.dump.gpg"
  printf '%s\n' 'busybox:1.37@sha256:b1 id-b1' 'postgres:17@sha256:p3 id-p3' 'n8nio/n8n:2.45.7@sha256:n1 id-n1' \
    'reg.example/master@sha256:cccc id-c' 'reg.example/master@sha256:aaaa id-a' 'postgres:17@sha256:p1 id-p1' \
    "reg.example/master@sha256:zzzz id-z ${IP_Z:-}" 'postgres:17@sha256:p0 id-p0' 'postgres:16@sha256:nb id-nb' \
    'postgres:17@sha256:pf id-pf' 'reg.example/master@sha256:yyyy id-y' 'alias:c id-c' > "$IP_STATE"
  # Eigene Liste aus frueheren Laeufen: zwei Altstaende, ein fremdes, ein belegtes, ein verschwundenes, ein Alias eines gebrauchten.
  printf '%s\n' 'reg.example/master@sha256:zzzz' 'postgres:17@sha256:p0' 'postgres:17@sha256:pf' \
    'reg.example/master@sha256:yyyy' 'reg.example/master@sha256:gone' 'alias:c' > "$d/state/$LA_OWN_IMAGES_FILE"
  [ "${2:-}" = ohne-merkliste ] || printf '%s\n' 'postgres:17@sha256:pf' > "$d/state/$LA_FOREIGN_IMAGES_FILE"
  local out rc=0
  out="$(STUB_INUSE='reg.example/master@sha256:yyyy' images_cli prune ${1:+"$1"} 2>/dev/null)" || rc=$?
  printf '%s|%s|%s|%s' "$rc" "$(printf '%s' "$out" | tr '\n' ' ')" "$(cut -d' ' -f1 "$IP_STATE" | LC_ALL=C sort | tr '\n' ' ')" \
    "$(LC_ALL=C sort "$d/state/$LA_OWN_IMAGES_FILE" 2>/dev/null | tr '\n' ' ')"
)
ip_out="$(ip_case)"
IFS='|' read -r ip_rc ip_said ip_imgs ip_own <<<"$ip_out"
eq IP.immer-rc0 0 "$ip_rc"
eq IP.nur-altstaende-geloescht 'entfernt postgres:17@sha256:p0 entfernt reg.example/master@sha256:zzzz' "$ip_said"
eq IP.abbilder-danach 'alias:c busybox:1.37@sha256:b1 n8nio/n8n:2.45.7@sha256:n1 postgres:16@sha256:nb postgres:17@sha256:p1 postgres:17@sha256:p3 postgres:17@sha256:pf reg.example/master@sha256:aaaa reg.example/master@sha256:cccc reg.example/master@sha256:yyyy ' "$ip_imgs"
# Liste danach: gebrauchte und Rueckweg-Abbilder dazu (eigene Pins), geloeschte und verschwundene weg, fremdes nie darauf,
# belegtes und Alias eines gebrauchten bleiben fuer den naechsten Lauf.
eq IP.eigene-liste-danach 'alias:c busybox:1.37@sha256:b1 n8nio/n8n:2.45.7@sha256:n1 postgres:17@sha256:p1 postgres:17@sha256:p3 reg.example/master@sha256:aaaa reg.example/master@sha256:cccc reg.example/master@sha256:yyyy ' "$ip_own"
IFS='|' read -r ip_rc ip_said ip_imgs ip_own <<<"$(ip_case --dry-run)"
eq IP.probelauf-nennt 'wuerde entfernen postgres:17@sha256:p0 wuerde entfernen reg.example/master@sha256:yyyy wuerde entfernen reg.example/master@sha256:zzzz' "$ip_said"
case "$ip_imgs" in *'sha256:zzzz '*) pass IP.probelauf-loescht-nichts ;; *) fail IP.probelauf-loescht-nichts "$ip_imgs" ;; esac
IFS='|' read -r ip_rc ip_said ip_imgs ip_own <<<"$(ip_case '' ohne-merkliste)"
eq IP.ohne-merkliste-nichts '0|' "$ip_rc|$ip_said"
eq IP.unbekannte-angabe-loescht-nichts '2' "$( ( LIFEAGENTS_RUNTIME=compose; rc=0; images_cli prune --dryrun >/dev/null 2>&1 || rc=$?; printf '%s' "$rc" ) )"
# Das Programm-Paket der installierten Version (VERSION) bleibt, auch wenn schon ein anderes laeuft und nichts es nennt: sonst faende
# der Rueckweg nach einem frueh gescheiterten Update kein Ziel.
IFS='|' read -r ip_rc ip_said ip_imgs ip_own <<<"$( printf 'v9.1.0\n' > "$W/ip.ver"; lifeagents_version_marker() { printf '%s' "$W/ip.ver"; }; IP_Z=v9.1.0 ip_case )"
eq IP.behaelt-installierte-version 'entfernt postgres:17@sha256:p0' "$ip_said"
case "$ip_own" in *'sha256:zzzz '*) pass IP.behaelt-installierte-version-auf-der-liste ;; *) fail IP.behaelt-installierte-version-auf-der-liste "$ip_own" ;; esac
