#!/usr/bin/env bash
# push_image.sh — laedt ein fertig gebautes Abbild aus einer Datei (docker save) mit crane nach ghcr.io; nur das Hochladen
# wiederholt sich, nie der Bau. Grund: docker push fragt nach jedem PUT einer Schicht sofort per HEAD nach; meldet ghcr.io dabei
# noch 404, bricht moby mit "unknown blob" ab und markiert genau diesen Fehler als nicht wiederholbar (retryOnError). crane fragt
# nach dem PUT nicht nach; sieht ghcr.io eine Schicht beim Manifest noch nicht, ueberspringt der naechste Versuch die vorhandenen
# Schichten und schickt nur das Manifest neu.
#
#   bash scripts/ci/push_image.sh <datei> <ref>                     stdout: <repo>@<digest der Datei>
#   bash scripts/ci/push_image.sh --index <ref> <quelle>...         stdout: <digest des Index> (docker buildx imagetools create)
#
# Ein Versuch gilt erst, wenn das Register fuer <ref> den erwarteten Digest meldet; bei --index muss das ueber seinen Digest
# gelesene Manifest jede Quelle nennen. Ein anderer Wert zaehlt wie ein Fehlschlag: liegt <ref> schon von einem frueheren Lauf
# dort, liefert ghcr.io kurz nach dem Hochladen noch den alten.
# Wiederholt wird jeder Fehler, ohne Textmuster (crane meldet MANIFEST_BLOB_UNKNOWN, docker "unknown blob"): bis PUSH_TRIES (5)
# Versuche, Pause vor Versuch n+1 = n * PUSH_DELAY (10) s wie scripts/ci/net_retry.sh. Der Digest der Datei scheitert -> sofort rot.
# crane und docker kommen aus dem PATH, crane liest die Anmeldung von docker login (~/.docker/config.json). Ausgaben der Werkzeuge
# gehen auf stderr; stdout traegt genau eine Zeile.
# Test: scripts/dev/ci_images_test.ps1 (Abschnitt push_image.sh).
set -euo pipefail

tries="${PUSH_TRIES:-5}" delay="${PUSH_DELAY:-10}"
# Name ohne Marke; ein Doppelpunkt vor dem letzten / gehoert zum Port des Registers (localhost:5000/x).
repo_of() { case "${1##*/}" in *:*) printf '%s' "${1%:*}" ;; *) printf '%s' "$1" ;; esac; }

if [ "${1:-}" = --index ]; then
  ref="${2:?Aufruf: push_image.sh --index <ref> <quelle>...}"; shift 2
  [ "$#" -gt 0 ] || { echo "::error::push_image.sh --index ohne Quellen" >&2; exit 1; }
  what="Index $ref"; want="" tarball=""
else
  tarball="${1:?Aufruf: push_image.sh <datei> <ref>}"; ref="${2:?Aufruf: push_image.sh <datei> <ref>}"
  what="Abbild $ref"
  want="$(crane digest --tarball "$tarball")" && [ -n "$want" ] || { echo "::error::Digest der Datei $tarball nicht lesbar, nichts hochgeladen" >&2; exit 1; }
fi

n=1
while :; do
  got="" why=""
  if [ -n "$tarball" ]; then
    crane push "$tarball" "$ref" >&2 || why="crane push scheiterte"
  else
    # docker-geschuetzt: eigene Wiederholung in dieser Schleife, imagetools laedt kein Abbild vom Hub
    docker buildx imagetools create -t "$ref" "$@" >&2 || why="imagetools create scheiterte"
  fi
  if [ -z "$why" ]; then
    got="$(crane digest "$ref")" || why="crane digest scheiterte"
  fi
  if [ -z "$why" ] && [ -n "$want" ] && [ "$got" != "$want" ]; then why="Register meldet $got, die Datei hat $want"; fi
  if [ -z "$why" ] && [ -z "$got" ]; then why="Register meldet keinen Digest"; fi
  if [ -z "$why" ] && [ -z "$tarball" ]; then
    man="$(crane manifest "$(repo_of "$ref")@$got")" || why="crane manifest scheiterte"
    for s in "$@"; do
      [ -n "$why" ] || case "$man" in *"${s##*@}"*) ;; *) why="Index $got nennt ${s##*@} nicht (alter Index?)" ;; esac
    done
  fi
  if [ -z "$why" ]; then
    if [ -n "$want" ]; then echo "$(repo_of "$ref")@$want"; else echo "$got"; fi
    exit 0
  fi
  if [ "$n" -ge "$tries" ]; then
    echo "::error title=Hochladen::${what} nach ${tries} Versuchen nicht geklappt (${why})" >&2
    exit 1
  fi
  echo "::warning title=Hochladen-Wiederholung::${what} (Versuch ${n}/${tries}: ${why}) - neuer Versuch in $((n * delay)) s" >&2
  sleep "$((n * delay))"; n=$((n + 1))
done
