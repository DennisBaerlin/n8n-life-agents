# images_cli.sh — `lifeagents images keep|prune`: welche Abbilder der Docker-Verbund fuer Betrieb und Rueckweg noch braucht,
# und das Aufraeumen alter eigener Abbilder nach einem Update (images_prune_own). Die Start-App loescht beim Deinstallieren
# weiter nach ihrem Journal; was ein Update im master laedt, steht in keinem Journal und raeumt nur prune weg (Regel im Kopf
# von runtime.sh). keep ruft kein docker: die Quelle sind allein die Dateien, aus denen Betrieb, master-Wechsel und
# Rueckweg ihre Abbilder nehmen.
#   current     aktuelle compose.yml (alle Pins des x-images-Blocks)
#   running     laufender master (LA_MASTER_IMAGE); zugleich swap_helper: der Helfer eines Wechsels startet aus ihm
#   backup:<s>  je aufbewahrte Sicherung <s>: ihre compose-Kopie und FROM_MASTER_IMAGE der .meta (Ziel von `rollback`)
#   pending     Merkzettel eines unvollendeten Updates samt compose-Kopie (auch ohne Sicherung)
#   swap_new / swap_old / swap_prev   Dateien des master-Wechsels (offen: Ziel und Ausgang; danach compose.prev.yml)
# Gesourct von lifeagents.tpl nach common.sh, fetch_release.sh (master_swap.sh) und upgrade_guard.sh (Pfade).

# _img_compose_refs <compose-datei> — Abbild-Referenzen des x-images-Blocks, eine je Zeile. Die master-Zeile traegt den Pin
#   als Vorgabe `${LA_MASTER_IMAGE:-<ref>}`; die neutrale Form `${LA_MASTER_IMAGE:?…}` (Branch-Bau) nennt keinen.
_img_compose_refs() {
  [ -r "$1" ] || return 0
  awk '
    /^x-images:/ { inb = 1; next }
    inb && /^[^ #]/ { inb = 0 }
    inb && /^  [a-z0-9_]+: &img_[a-z0-9_]+ / {
      v = $0; sub(/^  [a-z0-9_]+: &img_[a-z0-9_]+ +/, "", v); sub(/ +#.*$/, "", v)
      if (v ~ /^\$\{LA_MASTER_IMAGE:-/) { sub(/^\$\{LA_MASTER_IMAGE:-/, "", v); sub(/\}$/, "", v) }
      else if (v ~ /^\$\{/) next
      if (v != "") print v
    }' "$1"
}

# _img_pairs — "<ref>\t<quelle>" je Fund auf stdout.
_img_pairs() {
  local f b v
  _img_emit() { [ -n "$1" ] && printf '%s\t%s\n' "$1" "$2"; return 0; }
  _img_compose_refs "$LA_COMPOSE_FILE" | while IFS= read -r v; do _img_emit "$v" current; done
  _img_emit "${LA_MASTER_IMAGE:-}" running; _img_emit "${LA_MASTER_IMAGE:-}" swap_helper
  for f in "$UPGRADE_BACKUP_DIR"/pre-upgrade-*.dump.gpg; do
    [ -e "$f" ] || continue
    b="$(basename "$f")"
    _img_compose_refs "${f}.compose.yml" | while IFS= read -r v; do _img_emit "$v" "backup:$b"; done
    _img_emit "$(read_env_value "${f}.meta" FROM_MASTER_IMAGE 2>/dev/null || true)" "backup:$b"
  done
  if [ -f "$UPGRADE_MARKER" ]; then
    _img_emit "$(read_env_value "$UPGRADE_MARKER" FROM_MASTER_IMAGE 2>/dev/null || true)" pending
    _img_compose_refs "$(read_env_value "$UPGRADE_MARKER" FROM_COMPOSE 2>/dev/null || true)" | while IFS= read -r v; do _img_emit "$v" pending; done
  fi
  _img_compose_refs "$SWAP_DIR/compose.new.yml" | while IFS= read -r v; do _img_emit "$v" swap_new; done
  _img_compose_refs "$SWAP_DIR/compose.old.yml" | while IFS= read -r v; do _img_emit "$v" swap_old; done
  _img_compose_refs "$SWAP_DIR/compose.prev.yml" | while IFS= read -r v; do _img_emit "$v" swap_prev; done
  if [ -f "$SWAP_STATE" ]; then
    _img_emit "$(read_env_value "$SWAP_STATE" TO 2>/dev/null || true)" swap_new
    _img_emit "$(read_env_value "$SWAP_STATE" FROM 2>/dev/null || true)" swap_old
  fi
}

# images_keep [--plain] — JSON {"ok":true,"images":[{"ref","sources":[…]}]} (nach ref sortiert, jede ref einmal) bzw. mit
#   --plain eine ref je Zeile; unbekannte Angabe {"ok":false,"reason":"bad_argument"}, rc 2.
images_keep() {
  local plain=0
  # Fehler als JSON wie der Erfolg: die Start-App liest nur stdout.
  case "${1:-}" in --plain) plain=1 ;; '') ;; *) printf '{"ok":false,"reason":"bad_argument"}\n'; return 2 ;; esac
  require_root
  if [ "$plain" = 1 ]; then _img_pairs | cut -f1 | LC_ALL=C sort -u; return 0; fi
  _img_pairs | jq -R -s -c '
    [split("\n")[] | select(length > 0) | split("\t") | {ref: .[0], src: .[1]}]
    | group_by(.ref) | map({ref: .[0].ref, sources: (map(.src) | unique)})
    | {ok: true, images: .}'
}

# images_prune_own [--dry-run] — alte eigene Abbilder entfernen (Aufruf: provision.sh nach einem erfolgreichen Einspielen,
#   oder von Hand). Die eigene Merkliste (var_la, LA_OWN_IMAGES_FILE) waechst um jede Ref der Behalten-Menge: die
#   stammt nur aus eigenen compose-Dateien und Sicherungs-Begleitdateien, also sind es eigene Pins; so kommt jeder Stand
#   darauf, den ein Update einspielt, auch einer, den eine aeltere Fassung ohne diese Funktion geladen hat (er steht in der
#   Vor-Update-Sicherung). Entfernt wird eine Ref der Liste, die nicht mehr in der Behalten-Menge steht, kein gebrauchtes
#   Abbild unter anderem Namen ist (Vergleich der ID) und nicht auf der Merkliste fremder Abbilder steht. Ohne fremde
#   Merkliste ist unbekannt, was vorher lag: dann nichts (wie der Abbau, stack_core.sh). Bewusst keine Platten-Schwelle: eine
#   volle Platte merkt ein Laie erst, wenn ein Update am Platz scheitert. stdout: "entfernt <ref>" bzw. "wuerde entfernen
#   <ref>" je Zeile. rc 0 (ein Loeschfehler macht kein Update kaputt), unbekannte Angabe rc 2.
images_prune_own() {
  local dry=0 dir own_f foreign_f keep own ref id ver keep_ids='' next=() said=()
  case "${1:-}" in --dry-run) dry=1 ;; '') ;; *) images_usage; warn "lifeagents images prune: unbekannte Angabe '${1}' — nichts entfernt."; return 2 ;; esac
  require_root
  dir="${UPGRADE_STATE_DIR:-/var/lib/lifeagents}"
  own_f="$dir/$LA_OWN_IMAGES_FILE"; foreign_f="$dir/$LA_FOREIGN_IMAGES_FILE"
  if [ ! -f "$foreign_f" ]; then log "Abbilder: keine Merkliste vorhandener Abbilder — nichts entfernt."; return 0; fi
  keep="$(_img_pairs | cut -f1 | LC_ALL=C sort -u)"
  own="$( { cat "$own_f" 2>/dev/null || true; printf '%s\n' "$keep"; } | grep -v '^$' | grep -vxF -f "$foreign_f" | LC_ALL=C sort -u || true)"
  # Das Programm der installierten Version nennt nach einem frueh gescheiterten Update keine Datei mehr; der Rueckweg sucht es
  # ueber seine Nummer (rt_master_image_by_tag).
  ver="$(head -n1 "$(lifeagents_version_marker)" 2>/dev/null | tr -d '[:space:]' || true)"
  while IFS= read -r ref; do
    [ -n "$ref" ] || continue
    id="$(rt_image_id "$ref")" && keep_ids="${keep_ids}${id}"$'\n'
  done <<<"$keep"
  while IFS= read -r ref; do
    [ -n "$ref" ] || continue
    if grep -qxF -- "$ref" <<<"$keep"; then next+=("$ref"); continue; fi
    id="$(rt_image_id "$ref")" || continue   # nicht mehr vorhanden: von der Liste
    if grep -qxF -- "$id" <<<"$keep_ids"; then next+=("$ref"); continue; fi
    if [ -n "$ver" ] && rt_image_has_core "$ref" && [ "$(rt_image_release_tag "$ref")" = "$ver" ]; then next+=("$ref"); continue; fi
    if [ "$dry" = 1 ]; then said+=("wuerde entfernen $ref"); next+=("$ref"); continue; fi
    if rt_image_rm_own "$ref"; then said+=("entfernt $ref")
    else log "Abbilder: ${ref} bleibt (ein Container nutzt es oder Docker lehnte ab) — naechster Versuch beim naechsten Update."; next+=("$ref"); fi
  done <<<"$own"
  if [ "$dry" = 0 ]; then
    if ! { { [ "${#next[@]}" -eq 0 ] || printf '%s\n' "${next[@]}"; } > "${own_f}.part" && mv -f "${own_f}.part" "$own_f"; }; then
      warn "Abbilder: eigene Merkliste nicht schreibbar (${own_f})."
    fi
  fi
  [ "${#said[@]}" -eq 0 ] || printf '%s\n' "${said[@]}"
  return 0
}

images_usage() {
  cat >&2 <<'EOF'
lifeagents images — Abbilder des Docker-Verbunds.

  keep [--plain]       Abbilder, die Betrieb, master-Wechsel und Rückweg noch brauchen: JSON für die Start-App
                       ({"ok":true,"images":[{"ref":…,"sources":[…]}]}), mit --plain eine Referenz je Zeile.
                       Gelöscht wird nichts. Braucht root.
  prune [--dry-run]    Alte eigene Abbilder entfernen (läuft nach jedem erfolgreichen Update von selbst): es bleiben der
                       aktuelle Stand und die Stände der letzten Sicherungen vor einem Update; Abbilder anderer Programme
                       nie. --dry-run zeigt nur, was entfernt würde. Braucht root.
EOF
}

images_cli() {
  case "${1:-help}" in
    keep) shift; images_keep "$@" ;;
    prune) shift; images_prune_own "$@" ;;
    help|--help|-h) images_usage ;;
    *) images_usage; die "lifeagents images: unbekannter Befehl '${1}'." ;;
  esac
}
