# shellcheck disable=SC2034  # N8N_PATCH_CHANGED liest install_n8n_unit (install_n8n.sh, gesourct): Neustart nach angewendeter Korrektur
# n8n_patches.sh — gezielte Korrekturen an der npm-global installierten n8n, bis n8n sie selbst liefert.
# Gesourct von provision.sh (apply_n8n_patches in install_n8n) + doctor.sh (n8n_patch_status, read-only).
#
# Warum ein eigener Mechanismus: n8n laeuft als `npm install -g` ohne eigenes
# Projekt-Manifest -> patch-package/pnpm patch/npm overrides greifen nicht ohne Umbau (Fork, anderer ExecStart).
# Etabliertes Muster stattdessen: idempotenter, verankerter Ersatz (Ansible `replace`) mit Fingerabdruck der ganzen
# Datei vorher und nachher (strenger als ein Diff-Kontext, kein Zusatzpaket wie `patch`):
#   Datei = bekannte Original-Fassung  -> jede Anker-Stelle woertlich ersetzen (je genau ein Vorkommen),
#                                         <datei>.orig behalten, Ergebnis-Hash pruefen
#   Datei = bekannte gepatchte Fassung -> nichts tun (Zweitlauf = no-op)
#   Leit-Anker fehlt                   -> nichts tun; n8n hat die Stelle geaendert (vermutlich behoben) -> pruefen
#   sonst (unbekannte Fassung)         -> nichts anfassen, warnen; doctor meldet ROT
# Ein npm-Reinstall/Update ersetzt die Datei -> install_n8n ruft apply_n8n_patches bei jedem Lauf nach
# ensure_n8n_package. n8n-Pin-Wechsel: Hashes je Patch neu pruefen bzw. den Patch loeschen (provisioning/CLAUDE.md).
#
# Tabelle: id|Pfad relativ zu `npm root -g`|sha256 Original|sha256 gepatcht|Grund (Issue)
# Ersatz-Paare je id in _n8n_patch_pairs (JSON [[anker, ersatz], ...], woertlich, kein Regex); der erste Anker ist
# der Leit-Anker fuer die Status-Erkennung.
N8N_PATCHES=(
  "hitl-chat-no-link-fallback|n8n/node_modules/n8n-nodes-base/dist/nodes/Telegram/hitl/setup.js|31d04c90afa70dc283a47b753506e0927faff8a39587204a1f3ec7765bfbc74f|9e19ec5059ef3447d2d4ed8ce6a47bb39eea66cd2eda143705ce88d79fb9cb3c|Bestätigen im Chat fällt bei einem Telegram-Fehler still auf Link-Knöpfe zurück, die den Browser öffnen"   # lint-ignore: npm-Paketpfad unter `npm root -g`, kein Repo-Ordner
  "memory-revive-ai-message|n8n/node_modules/@n8n/n8n-nodes-langchain/dist/utils/agent-execution/memoryManagement.js|a19c49d1762e4f5250984fc0fc26c07d9fdc2e0ceb6de4aac6f9ff365127bcaa|ada06e692278599ff3092ab3e79ae962335cddc4da283cab307a70ababb091ba|Agent V3: eine frühere Werkzeug-Runde kommt serialisiert zurück, das Chat-Gedächtnis bricht mit message.toDict is not a function ab (https://github.com/n8n-io/n8n/issues/41554)"   # lint-ignore: npm-Paketpfad unter `npm root -g`, kein Repo-Ordner
)

# _n8n_patch_pairs <id> -> JSON-Array der Ersatz-Paare
_n8n_patch_pairs() {
  case "$1" in
    # hitl-chat-no-link-fallback (n8n 2.49.8 / nodes-base 2.49.8), getestet in tests/mock_n8n_patch/:
    #   beide Telegram-Aufrufe der Vorpruefung (idempotent) je 3 Versuche; danach und bei nicht oeffentlicher Adresse Stopp
    #   statt Link-Knoepfen. chatApproval=false endet schon vorher in n8ns eigenem `return false`, bleibt also beim Link.
    hitl-chat-no-link-fallback) cat <<'JSON'
[
  ["        const webhookInfo = (await GenericFunctions_1.apiRequest.call(context, 'POST', 'getWebhookInfo', {}));",
   "        const webhookInfo = (await telegramApiWithRetry(context, 'getWebhookInfo', {}));"],
  ["/**\n * Preflight for \"Approve Within Chat\"",
   "const CHAT_APPROVAL_RETRY_DELAYS_MS = [0, 400, 1200];\nasync function telegramApiWithRetry(context, method, body) {\n    let lastError;\n    for (const delay of CHAT_APPROVAL_RETRY_DELAYS_MS) {\n        if (delay > 0)\n            await new Promise((resolve) => setTimeout(resolve, delay));\n        try {\n            return await GenericFunctions_1.apiRequest.call(context, 'POST', method, body);\n        }\n        catch (error) {\n            lastError = error;\n        }\n    }\n    throw lastError;\n}\n/**\n * Preflight for \"Approve Within Chat\""],
  ["        context.logger.warn('\"Approve Within Chat\" requires this n8n instance to be reachable over public HTTPS; falling back to link buttons.');\n        return false;",
   "        throw new n8n_workflow_1.NodeOperationError(context.getNode(), 'Approve Within Chat needs this instance on public HTTPS. No confirmation card was sent and nothing was saved.');"],
  ["        context.logger.warn(`Could not check the Telegram bot's webhook status; falling back to link buttons: ${error.message}`);\n        return false;",
   "        throw new n8n_workflow_1.NodeOperationError(context.getNode(), `Telegram could not be reached to prepare the confirmation card (getWebhookInfo): ${error.message}. No confirmation card was sent and nothing was saved.`);"],
  ["            await GenericFunctions_1.apiRequest.call(context, 'POST', 'setWebhook', {",
   "            await telegramApiWithRetry(context, 'setWebhook', {"],
  ["            context.logger.warn(`Could not register the Telegram bot's webhook; falling back to link buttons: ${error.message}`);\n            return false;",
   "            throw new n8n_workflow_1.NodeOperationError(context.getNode(), `Telegram could not be reached to prepare the confirmation card (setWebhook): ${error.message}. No confirmation card was sent and nothing was saved.`);"]
]
JSON
      ;;
    # memory-revive-ai-message (n8n 2.49.8 / nodes-langchain 2.49.8), getestet in tests/mock_n8n_patch/memory_revive_cases.js:
    #   buildMessagesFromSteps uebernimmt step.action.messageLog[0] ungeprueft; eine aus den Ausfuehrungs-Metadaten zurueckgespielte
    #   Runde ist dort ein serialisiertes {lc, kwargs} -> wieder zur AIMessage machen (der Gratis-Weg loest den Fall nicht aus).
    memory-revive-ai-message) cat <<'JSON'
[
  ["        const existingAIMessage = step.action.messageLog?.[0];",
   "        let existingAIMessage = step.action.messageLog?.[0];\n        if (existingAIMessage && typeof existingAIMessage.toDict !== 'function') {\n            existingAIMessage = new messages_1.AIMessage(existingAIMessage.lc === 1 && existingAIMessage.kwargs ? existingAIMessage.kwargs : existingAIMessage);\n        }"]
]
JSON
      ;;
    *) return 1 ;;
  esac
}

# _n8n_patch_anchor <id> -> Leit-Anker (erste Ersatz-Stelle; ihr Fehlen = n8n hat die Stelle geaendert)
_n8n_patch_anchor() {
  case "$1" in
    hitl-chat-no-link-fallback) printf '%s' "const webhookInfo = (await GenericFunctions_1.apiRequest.call(context, 'POST', 'getWebhookInfo', {}));" ;;
    memory-revive-ai-message) printf '%s' 'const existingAIMessage = step.action.messageLog?.[0];' ;;
    *) return 1 ;;
  esac
}

# n8n_patch_must_stay <id> -> rc 0: ein Fehlen des Leit-Ankers heisst nicht "vermutlich behoben" (doctor ROT statt Hinweis):
#   die Korrektur traegt eine Sicherheitszusage, die n8n von sich aus nicht gibt.
n8n_patch_must_stay() { [ "$1" = hitl-chat-no-link-fallback ]; }

# _n8n_patch_field <id> <feldnr 1..5>
_n8n_patch_field() {
  local row
  for row in "${N8N_PATCHES[@]}"; do
    [ "${row%%|*}" = "$1" ] && { printf '%s' "$row" | cut -d'|' -f"$2"; return 0; }
  done
  return 1
}

# n8n_patch_ids -> alle Patch-ids, je Zeile eine
n8n_patch_ids() { local row; for row in "${N8N_PATCHES[@]}"; do printf '%s\n' "${row%%|*}"; done; }

# n8n_patch_file <id> -> absoluter Pfad (Fehler, wenn npm fehlt). compose: Pfad im n8n-Image (dessen globales npm-root;
#   compose.yml legt die gepatchte Datei genau dort ueber das Original, contract_lint 33 haelt beide gleich).
N8N_IMAGE_NPM_ROOT="${N8N_IMAGE_NPM_ROOT:-/usr/local/lib/node_modules}"
n8n_patch_file() {
  local root
  if rt_is_compose; then root="$N8N_IMAGE_NPM_ROOT"; else root="$(npm root -g 2>/dev/null || true)"; fi
  [ -n "$root" ] || return 1
  printf '%s/%s' "$root" "$(_n8n_patch_field "$1" 2)"
}

# n8n_patch_status <id> -> original | patched | changed | unknown | missing   (read-only; compose: die Datei, wie der
#   laufende n8n-Container sie sieht, also inkl. Patch-Mount)
n8n_patch_status() {
  local f sha tmp st
  f="$(n8n_patch_file "$1" 2>/dev/null || true)"
  [ -n "$f" ] || { printf 'missing'; return 0; }
  # Ein Lesezugriff (compose: ein docker exec), dann Hash und Anker lokal.
  tmp="$(mktemp)"
  if ! n8n_live_cat "$f" > "$tmp" 2>/dev/null; then rm -f "$tmp"; printf 'missing'; return 0; fi
  sha="$(sha256sum < "$tmp" | cut -d' ' -f1)"
  if [ "$sha" = "$(_n8n_patch_field "$1" 3)" ]; then st=original
  elif [ "$sha" = "$(_n8n_patch_field "$1" 4)" ]; then st=patched
  elif grep -qF -- "$(_n8n_patch_anchor "$1")" "$tmp"; then st=unknown
  else st=changed; fi
  rm -f "$tmp"; printf '%s' "$st"
}

# _n8n_patch_render <id> <quelle> <ziel> — woertlicher Ersatz je Paar, jeder Anker genau einmal (node ist da: n8n laeuft
#   darauf; compose: node im master). Paare ueber Env. rc 0 = geschrieben.
_n8n_patch_render() {
  PATCH_SRC="$2" PATCH_DST="$3" PATCH_PAIRS="$(_n8n_patch_pairs "$1")" node -e '
      const fs = require("fs"); let s = fs.readFileSync(process.env.PATCH_SRC, "utf8");
      for (const [a, b] of JSON.parse(process.env.PATCH_PAIRS)) {
        const parts = s.split(a);
        if (parts.length !== 2) process.exit(3);
        s = parts.join(b);
      }
      fs.writeFileSync(process.env.PATCH_DST, s);'
}

# n8n_patch_dir <id> -> Name des Korrektur-Ordners im Volume: <id>@<n8n-Version>. Die Version kommt aus dem Tag des n8n-Images
#   (LA_N8N_IMAGE, n8nio/n8n:<version>@sha256:…), aus dem der Ordner gebaut wird; compose.yml haengt denselben Namen als subpath ein
#   (contract_lint 33). So haengt eine Container-Definition nie Dateien einer anderen n8n-Fassung ein: nicht nach einem Abbruch
#   mitten im Update, nicht nach einem Neustart des Rechners (der startet gestoppte Container mit ihrer alten Definition), nicht
#   nach dem Rueckweg. rc 1 = keine Version im Image-Namen.
n8n_patch_dir() {
  local v="${LA_N8N_IMAGE:-}"
  v="${v%%@*}"; v="${v##*/}"; v="${v#*:}"
  case "$v" in [0-9]*.[0-9]*.[0-9]*) printf '%s@%s' "$1" "$v" ;; *) return 1 ;; esac
}

# n8n_patches_prune — Verbund: Ordner im Volume, die zu keiner Korrektur dieser n8n-Fassung gehoeren (andere Version, gestrichene
#   Korrektur, Ordner ohne Version), weg. Nie, solange ein Update offen ist (Merkzettel), und nie einen Ordner, den der vorhandene
#   n8n-Container einhaengt: ein Neustart des Rechners startet ihn mit seiner alten Definition, bevor das Update ihn neu anlegt
#   (upgrade_detect legt ohne Datenbank keinen Merkzettel an). Der Rueckweg baut die Ordner seiner Fassung beim Einspielen selbst neu.
n8n_patches_prune() {
  rt_is_compose || return 0
  [ ! -f "${UPGRADE_MARKER:-/nonexistent}" ] || return 0
  local out="${N8N_PATCH_DIR:-/opt/n8n-patches}" keep=' ' id d e
  [ -d "$out" ] || return 0
  while IFS= read -r d; do [ -z "$d" ] || keep="${keep}${d} "; done < <(rt_n8n_mounted_subpaths)
  while IFS= read -r id; do
    [ -n "$id" ] || continue
    d="$(n8n_patch_dir "$id")" || return 0
    keep="${keep}${d} "
  done < <(n8n_patch_ids)
  for e in "$out"/* "$out"/.[!.]*; do
    [ -e "$e" ] || continue
    case "$keep" in *" $(basename "$e") "*) ;; *) rm -rf -- "$e"; log "n8n-Korrektur-Ordner $(basename "$e") entfernt (gehört zu keiner Korrektur dieser n8n-Fassung)." ;; esac
  done
}

# _n8n_patch_stage_put <stage> <ziel> — legt den vorbereiteten Ordner im Volume ab, wenn er sich unterscheidet (dann
#   N8N_PATCH_CHANGED=1: der folgende n8n-Neustart haengt ihn ein). rc 0 = schon gleich.
_n8n_patch_stage_put() {
  chmod -R u=rwX,go=rX "$1"
  if [ -d "$2" ] && diff -rq "$1" "$2" >/dev/null 2>&1; then return 0; fi
  rm -rf "${2:?}"; mkdir -p "$2"; cp -a "$1/." "$2/"
  N8N_PATCH_CHANGED=1
  return 1
}

# _apply_n8n_patches_compose — Verbund: n8n liegt im unveraenderlichen Image (kein eigenes Image). Das
#   Verzeichnis der zu korrigierenden Datei wird aus dem Image kopiert (n8n_image_tar, nie aus dem laufenden Container mit
#   dem Mount), die Datei darin geprueft und gepatcht, das Ergebnis liegt im Volume N8N_PATCH_DIR (`n8n_patches`) unter
#   <id>@<version>/ (n8n_patch_dir); compose.yml haengt ihn per Volume-Unterpfad schreibgeschuetzt ueber das Original-Verzeichnis.
#   Verzeichnis statt Einzeldatei: ein Unterpfad auf eine Datei lehnen Docker-Engines unter Linux ab ("readdirent … not a
#   directory"), Docker Desktop nicht. Passt die Korrektur nicht zur Image-Fassung, liegt dort die unveraenderte Kopie des Images:
#   der Unterpfad muss existieren (sonst startet n8n nicht), und ein dort liegender frueherer Stand wird ersetzt.
_apply_n8n_patches_compose() {
  local id f name stage out="${N8N_PATCH_DIR:-/opt/n8n-patches}" sha dir
  install -d -m 0755 "$out"
  while IFS= read -r id; do
    [ -n "$id" ] || continue
    if ! dir="$(n8n_patch_dir "$id")"; then
      warn "n8n-Korrektur '${id}': keine n8n-Version im Image-Namen (${LA_N8N_IMAGE:-leer}) — nicht angelegt."
      continue
    fi
    f="$(n8n_patch_file "$id")"; name="$(basename "$f")"
    stage="$(mktemp -d)"
    if ! n8n_image_tar "$(dirname "$f")" 2>/dev/null | tar -xf - -C "$stage" 2>/dev/null || [ ! -f "$stage/$name" ]; then
      warn "n8n-Korrektur '${id}': Datei im Image nicht gefunden ($f) — n8n-Aufbau geändert? Patch prüfen ($(_n8n_patch_field "$id" 5))."
      rm -rf "$stage"; continue
    fi
    sha="$(sha256sum "$stage/$name" | cut -d' ' -f1)"
    if [ "$sha" != "$(_n8n_patch_field "$id" 3)" ]; then
      warn "n8n-Korrektur '${id}': Image-Fassung ist nicht die erwartete Original-Datei — NICHT gepatcht, n8n läuft mit dem Original ($(_n8n_patch_field "$id" 5))."
    elif _n8n_patch_render "$id" "$stage/$name" "$stage/.$name.new" \
       && [ "$(sha256sum "$stage/.$name.new" | cut -d' ' -f1)" = "$(_n8n_patch_field "$id" 4)" ]; then
      mv -f "$stage/.$name.new" "$stage/$name"
    else
      warn "n8n-Korrektur '${id}': Ersatz ergab nicht die erwartete Fassung — NICHT gepatcht, n8n läuft mit dem Original."
    fi
    rm -f "$stage/.$name.new"
    if _n8n_patch_stage_put "$stage" "$out/$dir"; then ok "n8n-Korrektur-Ordner '${dir}' ist aktuell."
    else ok "n8n-Korrektur-Ordner '${dir}' erzeugt (${out}/${dir}/${name})."; fi
    rm -rf "$stage"
  done < <(n8n_patch_ids)
  n8n_patches_prune
}

# _n8n_patch_restore_original <id> — nur systemd: legt eine abweichende Datei (Handkorrektur) wieder als Original an, aus dem npm-Paket
#   der installierten Version und nur bei passendem Fingerabdruck. Sonst bliebe sie bei gleicher n8n-Version fuer immer ungepatcht
#   (ein Update installiert n8n dann nicht neu). rc 0 = Original liegt. Scheitert es (kein Netz, andere Fassung), bleibt die Datei.
_n8n_patch_restore_original() {
  local f rel pkg inner dir ver stage
  f="$(n8n_patch_file "$1")" || return 1
  rel="$(_n8n_patch_field "$1" 2)"; rel="${rel#*node_modules/}"; pkg="${rel%%/*}"; inner="${rel#*/}"; dir="${f%/"$inner"}"
  ver="$(PKG_JSON="$dir/package.json" node -p 'require(process.env.PKG_JSON).version' 2>/dev/null)" || return 1
  stage="$(mktemp -d)"
  if (cd "$stage" && npm pack --silent "${pkg}@${ver}" >/dev/null 2>&1) \
     && tar -xzf "$stage"/*.tgz -C "$stage" "package/$inner" 2>/dev/null \
     && [ "$(sha256sum "$stage/package/$inner" | cut -d' ' -f1)" = "$(_n8n_patch_field "$1" 3)" ]; then
    cp "$stage/package/$inner" "${f}.lifeagents-tmp" \
      && chmod --reference="$f" "${f}.lifeagents-tmp" && chown --reference="$f" "${f}.lifeagents-tmp" \
      && mv -f "${f}.lifeagents-tmp" "$f"
    local rc=$?
    rm -rf "$stage"
    return "$rc"
  fi
  rm -rf "$stage"
  return 1
}

# apply_n8n_patches — alle Patches anwenden (root, nach ensure_n8n_package). Setzt N8N_PATCH_CHANGED=1, wenn eine
# Datei geaendert wurde (install_n8n_unit startet n8n dann neu). Bricht den Install nie ab (warn statt die).
apply_n8n_patches() {
  local id f tmp st
  N8N_PATCH_CHANGED=0
  if rt_is_compose; then _apply_n8n_patches_compose; return 0; fi
  while IFS= read -r id; do
    [ -n "$id" ] || continue
    st="$(n8n_patch_status "$id")"
    case "$st" in unknown|changed) if n8n_patch_must_stay "$id" && _n8n_patch_restore_original "$id"; then st=original; fi ;; esac
    case "$st" in
      patched)  ok "n8n-Korrektur '${id}' ist aktiv." ;;
      missing)  warn "n8n-Korrektur '${id}': Datei nicht gefunden — n8n-Aufbau geändert? Patch prüfen ($(_n8n_patch_field "$id" 5))." ;;
      changed)  if n8n_patch_must_stay "$id"; then warn "n8n-Korrektur '${id}': Datei weicht ab und das Original war nicht wiederherstellbar — NICHT gepatcht ($(_n8n_patch_field "$id" 5))."
                else warn "n8n-Korrektur '${id}': die fehlerhafte Zeile ist nicht mehr da — vermutlich hat n8n sie behoben; Patch prüfen und ggf. entfernen ($(_n8n_patch_field "$id" 5))."; fi ;;
      unknown)  warn "n8n-Korrektur '${id}': unbekannte Datei-Fassung, NICHT gepatcht ($(_n8n_patch_field "$id" 5))." ;;
      original)
        f="$(n8n_patch_file "$id")"
        tmp="${f}.lifeagents-tmp"
        # Woertlicher Ersatz je Paar, jeder Anker genau einmal (node ist da: n8n laeuft darauf); Paare ueber Env
        if _n8n_patch_render "$id" "$f" "$tmp" \
           && [ "$(sha256sum "$tmp" | cut -d' ' -f1)" = "$(_n8n_patch_field "$id" 4)" ]; then
          cp -p "$f" "${f}.orig"
          chmod --reference="$f" "$tmp" && chown --reference="$f" "$tmp"
          mv -f "$tmp" "$f"
          N8N_PATCH_CHANGED=1
          ok "n8n-Korrektur '${id}' angewendet (Original: ${f}.orig)."
        else
          rm -f "$tmp"
          warn "n8n-Korrektur '${id}': Ersatz ergab nicht die erwartete Fassung — Datei unverändert gelassen."
        fi ;;
    esac
  done < <(n8n_patch_ids)
}
