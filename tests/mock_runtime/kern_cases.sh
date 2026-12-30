#!/usr/bin/env bash
# kern_cases.sh — der Installer-Baustein des Dienstes kern (provisioning/lib/install_kern.sh) und `lifeagents runs` (lib/runs_cli.sh).
# Fährt den echten Lib-Code gegen einen kleinen erfundenen Baum; docker (samt psql) und curl sind Attrappen, die jede Aktion nach außen
# als eine Zeile in $K/log festhalten. Der Rückweg mit laufendem Dienst: kern_rollback_cases.sh.
# Usage: bash kern_cases.sh <root>   (<root>/provisioning/lib/ vorhanden)   Ausgabe je Fall PASS/FAIL, Exit = Anzahl FAIL.
# Braucht root, bash 5, jq und die Gruppe n8n (wie im master-Abbild); kein n8n, kein Docker, kein Netz.
# real-path-test: .github/workflows/genericity.yml (ab T10: Installation, Update und Rückweg mit dem echten Dienst)
# shellcheck disable=SC2016,SC1091,SC1111  # Texte der Kind-Skripte stehen in einfachen Quotes; deutsche Anführungszeichen
set -uo pipefail
ROOT="$1"; export ROOT
export LANG=C.UTF-8 LC_ALL=C.UTF-8
fails=0
pass() { printf 'PASS %s\n' "$1"; }
fail() { printf 'FAIL %s: %s\n' "$1" "$2"; fails=$((fails + 1)); }
eq() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1" "erwartet '$2', bekommen '$3'"; fi; }
sagt() { if grep -qF -- "$2" "$K/out"; then pass "$1"; else fail "$1" "'$2' fehlt in: $(tr '\n' ' ' < "$K/out")"; fi; }

W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
mkdir "$W/bin"

# --- Attrappen: $K/an/<dienst> = läuft (kern: darin das Telegram-Konto, das der Prozess beim Start gelesen hat; leer = er wartet auf
#     kern.env, niemand = er läuft ohne Owner), $K/stoer = Aktionen, die scheitern (je Zeile eine, wie im Protokoll); config = compose.yml nicht lesbar ---
cat > "$W/bin/docker" <<'STUB'
#!/usr/bin/env bash
tu() { printf '%s\n' "$1" >> "$K/log"; ! grep -qxF -- "${1%% \[*}" "$K/stoer"; }
an() { if [ "$1" = kern ]; then sed -n 's/^OWNER_CHAT_ID=$/niemand/p; s/^OWNER_CHAT_ID=//p' "$LA_KERN_DIR/kern.env" 2>/dev/null > "$K/an/kern" || true; else touch "$K/an/$1"; fi; }
echo "docker $1" >> "$K/rufe"
last="${*: -1}"
case "$1" in
  restart) last="${last#lifeagents-}"; tu "restart $last" || exit 1; an "$last" ;;
  inspect) case "$3" in *Config.Env*) t="$(cat "$K/programm" 2>/dev/null)"; [ "$t" != stumm ] || exit 1; printf 'RELEASE_TAG=%s\n\n' "$t"; exit 0 ;; esac   # Version des laufenden master, stumm = Docker antwortet nicht
    [ -e "$K/an/${last#lifeagents-}" ] || { echo false false; exit 0; }
    case "$3" in *Restarting*) echo true false ;; *) echo true ;; esac ;;
  compose) ! grep -qx config "$K/stoer" || exit 1   # jeder Unterbefehl liest dieselbe Datei
    case " $* " in
      *' config '*) cat "$K/compose.json" ;;
      *' stop '*)  tu "stop $last" || exit 1; rm -f "$K/an/$last" ;;
      *' start '*) tu "start $last" || exit 1; [ -e "$K/an/$last" ] || an "$last" ;;
      *' up '*)    tu "up $last" || exit 1; [ -e "$K/an/$last" ] || an "$last" ;;
    esac ;;
  exec)
    ! grep -qx datenbank "$K/stoer" || exit 2
    case "$last" in
      *telegram_user_id*) cat "$K/chat" ;;
      *"'language'"*) cat "$K/sprache" ;;
      *fn_in_reminder_window*) cat "$K/fenster" ;;
      'SELECT 1') echo 1 ;;
      *package_registry*"status = 'active'"*) grep -vxF -f "$K/aus" "$K/pakete" || true ;;
      *package_registry*) cat "$K/pakete" ;;
      *fn_expire_n8n_cards*) tu ablaufen || exit 1
        echo '{"ok":true,"messages":[{"chat_id":"101","text":"Erste Karte"},{"chat_id":"102","text":"Zweite Karte"}]}' ;;
      *fn_schedule_sync*) tu "uebernehmen [$(grep -oE '\{.*\}' <<<"$last")]" || exit 1; echo '{"ok":true,"taken":1}' ;;
      *fn_kern_status*) printf '%s\n' "$last" > "$K/status.sql"; cat "$K/status.json" ;;
      -) grep -oE "la_usage '.*'" | sed "s/^la_usage/kosten/" >> "$K/log" ;;   # Mitschrift der Kosten: das SQL kommt über stdin
      *fn_run_overview*) grep -oE '\{.*\}' <<<"$last" > "$K/runs.p"; cat "$K/runs.json" ;;
      *) echo "docker-Attrappe: unerwartet: $last" >&2; exit 9 ;;
    esac ;;
  *) echo "docker-Attrappe: unerwartet: $*" >&2; exit 9 ;;
esac
STUB
cat > "$W/bin/curl" <<'STUB'
#!/usr/bin/env bash
echo curl >> "$K/rufe"
cfg=''; [ "$1" != -K ] || cfg="$(cat)"
stumm=0; case " $* " in *' -o /dev/null '*) stumm=1 ;; esac
case "$cfg $*" in
  *:8095/health*) [ -s "$K/an/kern" ] && ! grep -qx gesundheit "$K/stoer" || exit 7; [ "$stumm" = 1 ] || cat "$K/health.json" ;;
  *:8090/__health*) ! grep -qx gateway "$K/stoer" ;;
  *:8090/__usage*) a="${*: -1}"; ! grep -qx gateway "$K/stoer" && cat "$K/usage.${a#*after=}" ;;
  *:5678/healthz/readiness*) [ -e "$K/an/n8n" ] && ! grep -qx bereit "$K/stoer" ;;
  *:5678/api/v1/executions*) n=''; if [ -s "$K/laeufe" ]; then n="{\"workflowId\":\"$(head -n1 "$K/laeufe")\"}"; sed -i 1d "$K/laeufe"; echo abwarten >> "$K/log"; fi; echo "{\"data\":[$n]}" ;;
  *:5678/api/v1/workflows/*) id="${cfg#*/workflows/}"; id="${id%%\"*}"
    case " $* " in *' DELETE '*) if grep -qxF "loeschen $id" "$K/stoer"; then printf 500; else rm -f "$K/n8n/$id"; printf 204; fi; exit 0 ;; esac
    [ "$stumm" = 1 ] || { n="agent.alpha.cron_${id#wf-}"; ! grep -qx fremd "$K/stoer" || n=agent.fremd; printf '{"name":"%s"}\n' "$n"; }
    cat "$K/n8n/$id" 2>/dev/null || printf 404 ;;
  */deleteWebhook*) a="$*"; a="${a#*--data }"; echo "deleteWebhook ${a%% *}" >> "$K/log"; ! grep -qx deleteWebhook "$K/stoer" || exit 7; echo '{"ok":true}' ;;
  */getMe*) cat "$K/getme" 2>/dev/null || printf 200 ;;   # nur der HTTP-Code
  */sendMessage*) ! grep -qx senden "$K/stoer" || exit 22; a="$*"; t=''; case "$a" in *disable_notification=true*) t=stumm- ;; esac
    a="${a#*chat_id=}"; a="${a% --data-urlencode disable_notification=*}"; printf '%stg %s\n' "$t" "${a/ --data-urlencode text=/ }" >> "$K/log" ;;
  *) echo "curl-Attrappe: unerwartet" >&2; exit 9 ;;
esac
STUB
chmod +x "$W/bin/docker" "$W/bin/curl"

# neu <fall> — gekoppeltes Gerät mit den Paketen core und alpha, Dienst kern noch nie gestartet, nichts umgezogen.
neu() {
  K="$W/$1"; export K; T="$K/baum"
  mkdir -p "$K"/{an,n8n,etc,gw,kern,mod/node_modules/pg} "$T"/provisioning/kern/{src/lib,test} \
    "$T"/packages/core/{kern,build/cards,build/stickers} "$T"/packages/alpha/{kern/tools,onboarding,workflows,db}
  : > "$K/log"; : > "$K/stoer"; : > "$K/aus"; touch "$K/an/n8n" "$K/an/postgres"
  echo 4711 > "$K/chat"; echo de > "$K/sprache"; echo t > "$K/fenster"; printf 'alpha\ncore\n' > "$K/pakete"; version ''
  echo '{"lock":1}' | tee "$K/mod/package-lock.json" > "$T/provisioning/kern/package-lock.json"; echo pg > "$K/mod/node_modules/pg/index.js"
  for f in provisioning/kern/{package.json,README.md,src/main.ts,src/lib/x.ts,test/x.test.ts} packages/core/kern/a.ts \
           packages/core/build/cards/{emoji.txt,karte.html} packages/core/build/stickers/{hallo.webp,film.html} \
           packages/alpha/{kern/tools/lesen.ts,onboarding/sections.json} packages/alpha/db/x.sql; do echo "$f" > "$T/$f"; done
  echo '{"name":"core"}' > "$T/packages/core/manifest.json"; paket ''
  printf '%s\n' DB_POSTGRESDB_DATABASE=n8n DB_POSTGRESDB_USER=n8n DB_POSTGRESDB_PASSWORD=test-db N8N_ENCRYPTION_KEY=test-geheim > "$K/etc/n8n.env"
  printf '%s\n' ANTHROPIC_API_KEY=test-modell TELEGRAM_BOT_TOKEN=test-bot KERN_SECRET=test-kern CORE_RO_PASSWORD=test-ro \
    CONTEXT_RO_PASSWORD=test-ctx HOUSEHOLD_TIMEZONE=Europe/Berlin N8N_API_KEY=test-api GOOGLE_API_KEY=test-google INGRESS_ID_KEY=test-eingang > "$K/etc/core.env"
  printf '%s\n' ALPHA_RW_PASSWORD=test-arw ALPHA_RO_PASSWORD=test-aro ALPHA_URL=http://alpha.example KERN_CRONS=alpha.boese > "$K/etc/alpha.env"
  echo LLM_GATEWAY_PORT=8090 > "$K/gw/gateway.env"
  echo '{"ok":true,"problems":0,"cron_keys":[]}' > "$K/health.json"
  echo '{"ok":true,"crons":[],"failed_recent":0,"running_over_1h":0}' > "$K/status.json"
}
version() { jq -n --arg c "$1" --arg i "${2-off}" '{services:{kern:{environment:{KERN_CRONS:$c,KERN_INGRESS:$i}},anchor:{}}}' > "$K/compose.json"; }   # <zeitpläne> [on|off]
# abruf <sekunden her, leer = noch keiner> [felder als JSON] — was der Dienst mit eingeschaltetem Eingang über das Abholen sagt.
abruf() {
  local x="${2:-}"; [ -n "$x" ] || x='{}'
  jq -nc --arg t "$([ -z "$1" ] || date -u -d "-$1 seconds" +%FT%T.123Z)" --argjson x "$x" \
    '{ok:true,problems:0,cron_keys:[],ingress:({on:true,last_ok_at:(if $t == "" then null else $t end),failures:0,blocked:null} + $x)}' > "$K/health.json"
}
paket() { echo "{\"name\":\"alpha\",\"credentials\":{\"_comment\":\"x\",\"a\":{\"env\":{\"ALPHA_URL\":{}}}}${1:+,$1}}" > "$T/packages/alpha/manifest.json"; }
# im_kern <zeitpläne> — die neue Version bringt alpha im Dienst kern mit, je Zeitplan ein Grabstein mit der Kennung wf-<name>.
im_kern() {
  local c l=''
  for c in ${1//,/ }; do l="$l${l:+,}{\"id\":\"wf-$c\",\"name\":\"agent.alpha.cron_$c\",\"kern_cron\":\"alpha.$c\"}"; done
  paket "\"runtime\":\"kern\",\"retired_workflows\":{\"kern_new\":[\"alpha.neu\"],\"list\":[$l]}"
  version "alpha.${1//,/,alpha.}"
}
raeumen() { lauf 'retire_workflows alpha' 'REPO_ROOT="$KERN_TREE" N8N_API_KEY=test-api N8N_URL=http://127.0.0.1:5678'; }
# umzug <zeitpläne> — dazu lagen diese Abläufe auf dem Gerät bisher in n8n (jeder nur einmal), und das Einspielen hat sie gelöscht.
umzug() {
  local c
  im_kern "$1"
  for c in ${1//,/ }; do if [ ! -e "$K/war-$c" ]; then touch "$K/war-$c"; echo 200 > "$K/n8n/wf-$c"; fi; done
  raeumen
}
vermerk() { [ ! -e "$K/state/kern-takeover.alpha" ] || printf vermerkt; }
# lauf <befehl> [vorher] — wie in der CLI: eigene Shell mit set -euo pipefail, Rückgabe in $rc, Protokoll in $K/out.
lauf() {
  rc=0; : > "$K/log"
  # hand-injected: Pause 0 s statt 10 s je Wiederholung von `up`; Ordner statt der Volumes, im master nennt sie compose.yml
  RT_UP_RETRY_DELAY=0 PATH="$W/bin:$PATH" LIFEAGENTS_DIR="$K/etc" N8N_ENV_FILE="$K/etc/n8n.env" N8N_OWNER_ENV_FILE="$K/etc/core.env" LA_KERN_DIR="$K/kern" UPGRADE_STATE_DIR="$K/state" \
    LLM_GATEWAY_DIR="$K/gw" KERN_TREE="$T" KERN_MODULES_SRC="$K/mod" LIFEAGENTS_LIB="$T" LIFEAGENTS_UPDATE_LOCK="$K/sperre" LA_PROJECT=lifeagents \
    bash -euo pipefail -c 'for f in common deploy_workflows pkg_lifecycle install_kern runs_cli; do . "$ROOT/provisioning/lib/$f.sh"; done
      sleep() { :; }; eval "${2:-:}"; eval "$1"' _ "$1" "${2:-}" > "$K/out" 2>&1 < /dev/null || rc=$?
}
env_wert() { sed -n "s/^$1=//p" "$K/kern/kern.env" 2>/dev/null; }
frei() { printf '%s|%s|%s|%s' "$rc" "$(env_wert KERN_CRONS_READY)" "$(env_wert KERN_PACKAGES)" "$([ -e "$K/an/n8n" ] && echo n8n-an)"; }
log() { paste -sd, "$K/log"; }

# --- (e) leerer Dienst: n8n bleibt unberührt, ein zweiter Lauf ändert nichts, ein Ausfall zählt nicht ---
neu leer; lauf install_kern
eq KN.leer '0|up kern' "$rc|$(log)"
eq KN.dateien "$(printf '%s\n' node_modules/.kern-lock.json node_modules/pg/index.js packages/alpha/{kern/tools/lesen.ts,manifest.json,onboarding/sections.json} \
  packages/core/build/{cards/emoji.txt,stickers/hallo.webp} packages/core/{kern/a.ts,manifest.json} provisioning/kern/{package.json,src/lib/x.ts,src/main.ts} kern.env | LC_ALL=C sort)" \
  "$(cd "$K/kern" && find . -type f | sed 's|^\./||' | LC_ALL=C sort)"
lauf install_kern; eq KN.zweiter-lauf '0|up kern' "$rc|$(log)"
lauf install_kern 'UPGRADE_ACTIVE=1'; eq KN.versionswechsel-startet-neu '0|stop kern,up kern' "$rc|$(log)"
for s in gesundheit 'up kern' config; do
  echo "$s" > "$K/stoer"; lauf install_kern; eq "KN.leer-ausfall-zaehlt-nicht ($s)" 0 "$rc"
done

# --- (b) kern.env: Rechte, genau diese Namen, Test-Adressen nur auf 127.0.0.1 ---
# Mit 72 Stunden startete der Dienst nicht: Es gilt der Standard.
neu env; echo LLM_GATEWAY_KEEPALIVE_HOURS=72 >> "$K/etc/core.env"
printf '%s\n' LLM_GATEWAY_KEEPALIVE_HOURS=12 LLM_GATEWAY_UPSTREAM=http://127.0.0.1:8099 LLM_GATEWAY_TELEGRAM_API=http://127.0.0.1:8089 >> "$K/gw/gateway.env"; lauf install_kern
eq KN.env-rechte '640 root:n8n' "$(stat -c '%a %U:%G' "$K/kern/kern.env")"
eq KN.env-namen 'ALPHA_RO_PASSWORD ALPHA_RW_PASSWORD ALPHA_URL ANTHROPIC_API_KEY CONTEXT_RO_PASSWORD CORE_RO_PASSWORD DB_POSTGRESDB_DATABASE DB_POSTGRESDB_PASSWORD DB_POSTGRESDB_USER GOOGLE_API_KEY HOUSEHOLD_TIMEZONE KERN_APP_PATH KERN_CRONS_READY KERN_MODEL_URL KERN_PACKAGES KERN_SECRET LLM_GATEWAY_KEEPALIVE_HOURS OWNER_CHAT_ID OWNER_LANGUAGE TELEGRAM_API_URL TELEGRAM_BOT_TOKEN' \
  "$(cut -d= -f1 "$K/kern/kern.env" | LC_ALL=C sort | paste -sd' ')"
eq KN.env-werte 'http://127.0.0.1:8099 http://127.0.0.1:8089 4711 test-kern 24' \
  "$(env_wert KERN_MODEL_URL) $(env_wert TELEGRAM_API_URL) $(env_wert OWNER_CHAT_ID) $(env_wert KERN_SECRET) $(env_wert LLM_GATEWAY_KEEPALIVE_HOURS)"
# Der fertige App-Pfad statt des Schlüssels, zeichengleich mit dem Menü-Knopf, auch nach Trennen und Koppeln.
app_pfad() { env_wert KERN_APP_PATH | grep -xE 'app-[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}'; }
lauf _app_path; knopf="$(cat "$K/out")"; eq KN.app-pfad-wie-menue-knopf "$knopf" "$(app_pfad)"
: > "$K/chat"; lauf install_kern; eq KN.app-pfad-getrennt nein "$([ -e "$K/kern/kern.env" ] && echo ja || echo nein)"
echo 4711 > "$K/chat"; lauf install_kern; eq KN.app-pfad-nach-koppeln "$knopf" "$(app_pfad)"
neu ohne-app; sed -i /^INGRESS_ID_KEY=/d "$K/etc/core.env"; lauf install_kern; eq KN.ohne-app-pfad-laeuft-der-bot '0|up kern|0' "$rc|$(log)|$(grep -c APP_PATH "$K/kern/kern.env")"
# Der Datenbank-Zugang: erst core.env, dann n8n.env.
db_wert() { printf '%s %s %s' "$(env_wert DB_POSTGRESDB_DATABASE)" "$(env_wert DB_POSTGRESDB_USER)" "$(env_wert DB_POSTGRESDB_PASSWORD)"; }
neu zugang; printf '%s\n' DB_POSTGRESDB_DATABASE=n8n DB_POSTGRESDB_USER=n8n DB_POSTGRESDB_PASSWORD=test-db >> "$K/etc/core.env"; rm "$K/etc/n8n.env"
lauf install_kern; eq KN.zugang-ohne-n8n-env '0|n8n n8n test-db' "$rc|$(db_wert)"
# Test-Weichen und Warmhalte-Stunden: Umgebung, core.env, solange es sie gibt gateway.env, sonst der Standard. Kommt nur eine Weiche aus core.env,
# gilt die andere weiter aus gateway.env: Ein Test-Verbund riefe sonst die echte Adresse.
weichen() { printf '%s|%s|%s' "$(env_wert KERN_MODEL_URL)" "$(env_wert TELEGRAM_API_URL)" "$(env_wert LLM_GATEWAY_KEEPALIVE_HOURS)"; }
WM=http://127.0.0.1:8099 WT=http://127.0.0.1:8089
neu weichen; printf '%s\n' LIFEAGENTS_LLM_UPSTREAM=$WM LIFEAGENTS_TELEGRAM_API=$WT LLM_GATEWAY_KEEPALIVE_HOURS=0 >> "$K/etc/core.env"; rm "$K/gw/gateway.env"
lauf install_kern; eq KN.weichen-aus-core-env "0|$WM|$WT|0" "$rc|$(weichen)"
: > "$K/chat"; lauf install_kern; echo 4711 > "$K/chat"; lauf install_kern; eq KN.weichen-nach-koppeln "0|$WM|$WT|0" "$rc|$(weichen)"
neu weichen2; echo LIFEAGENTS_TELEGRAM_API=$WT >> "$K/etc/core.env"; printf '%s\n' LLM_GATEWAY_UPSTREAM=$WM LLM_GATEWAY_KEEPALIVE_HOURS=0 >> "$K/gw/gateway.env"
lauf install_kern; eq KN.weichen-aus-beiden "0|$WM|$WT|0" "$rc|$(weichen)"
neu ohne-gateway; rm "$K/gw/gateway.env"; lauf install_kern; eq KN.ohne-gateway-env '0|||24' "$rc|$(weichen)"
# Ein Installer-Lauf merkt sich, was ihm mitgegeben wurde: Trennen und Koppeln laufen ohne diese Umgebung. Falsches merkt er sich nicht.
neu merken; lauf kern_switches_keep "export LIFEAGENTS_LLM_UPSTREAM=$WM LIFEAGENTS_TELEGRAM_API=$WT LLM_GATEWAY_KEEPALIVE_HOURS=0"; rm "$K/gw/gateway.env"
eq KN.weichen-gemerkt "$WM $WT 0" "$(sed -n 's/^\(LIFEAGENTS_LLM_UPSTREAM\|LIFEAGENTS_TELEGRAM_API\|LLM_GATEWAY_KEEPALIVE_HOURS\)=//p' "$K/etc/core.env" | paste -sd' ')"
lauf install_kern; eq KN.weichen-gemerkt-wirken "0|$WM|$WT|0" "$rc|$(weichen)"
h="$(sha256sum "$K/etc/core.env")"; lauf kern_switches_keep; eq KN.weichen-gemerkt-bleiben "0|$h" "$rc|$(sha256sum "$K/etc/core.env")"
# Stehen die Weichen nur in gateway.env, müssen sie mit, die Stunden nicht.
neu merken-gateway; printf '%s\n' LLM_GATEWAY_UPSTREAM=$WM LLM_GATEWAY_TELEGRAM_API=$WT LLM_GATEWAY_KEEPALIVE_HOURS=24 >> "$K/gw/gateway.env"
lauf kern_switches_keep; echo LLM_GATEWAY_KEEPALIVE_HOURS=24 > "$K/gw/gateway.env"; lauf install_kern
eq KN.weichen-aus-gateway-env-gemerkt "0|$WM|$WT|24|0" "$rc|$(weichen)|$(grep -c KEEPALIVE "$K/etc/core.env")"
neu merken-falsch; h="$(sha256sum "$K/etc/core.env")"; lauf kern_switches_keep 'export LIFEAGENTS_LLM_UPSTREAM=https://modell.example LIFEAGENTS_TELEGRAM_API=http://127.0.0.1:0 LLM_GATEWAY_KEEPALIVE_HOURS=72'
eq KN.falsche-weichen-nicht-gemerkt "0|$h" "$rc|$(sha256sum "$K/etc/core.env")"
neu ohne-google; sed -i /^GOOGLE_API_KEY=/d "$K/etc/core.env"; lauf install_kern
eq KN.ohne-google-schluessel '0|up kern|0|0' "$rc|$(log)|$(grep -c GOOGLE "$K/kern/kern.env")|$(grep -c 'fehlen Angaben' "$K/out")"
for s in 'echo LLM_GATEWAY_UPSTREAM=https://modell.example >> "$K/gw/gateway.env"' 'echo LIFEAGENTS_LLM_UPSTREAM=https://modell.example >> "$K/etc/core.env"' 'echo LIFEAGENTS_TELEGRAM_API=http://127.0.0.1:99999 >> "$K/etc/core.env"' 'rm "$K/gw/gateway.env"; mkdir "$K/gw/gateway.env"' 'sed -i /^DB_POSTGRESDB_PASSWORD=/d "$K/etc/n8n.env"' 'sed -i /^KERN_SECRET=/d "$K/etc/core.env"'; do
  neu env-nicht; eval "$s"; lauf install_kern; eq "KN.env-nicht-geschrieben ($s)" '0||nein' "$rc|$(log)|$([ -e "$K/kern/kern.env" ] && echo ja || echo nein)"
  rm -r "$K"
done
# Fehlt eine Angabe, steht dabei, was hilft: Was nur der Owner kennt, trägt er nach; den Rest legt ein Update neu an.
for s in TELEGRAM_BOT_TOKEN:reconfigure ANTHROPIC_API_KEY:reconfigure KERN_SECRET:update; do
  neu angabe; sed -i "/^${s%:*}=/d" "$K/etc/core.env"; lauf install_kern
  eq "KN.fehlende-angabe (${s%:*})" "${s#*:}" "$(grep "fehlen Angaben: ${s%:*}" "$K/out" | grep -oE 'lifeagents (reconfigure core|update)' | cut -d' ' -f2)"; rm -r "$K"
done
# Solange etwas fehlt, ginge die Übernahme bei jedem Lauf von vorn los und hielte jedes Mal n8n an: Sie wartet, bis alles da ist.
for s in 'sed -i /^ANTHROPIC_API_KEY=/d "$K/etc/core.env"' 'echo LIFEAGENTS_LLM_UPSTREAM=https://modell.example >> "$K/etc/core.env"' 'echo LLM_GATEWAY_UPSTREAM=https://modell.example >> "$K/gw/gateway.env"'; do
  neu angabe-umzug; umzug daily; cp "$K/etc/core.env" "$K/etc/voll"; eval "$s"; lauf install_kern; eq "KN.ohne-angabe-bleibt-n8n-an ($s)" '1||n8n-an' "$rc|$(log)|$([ -e "$K/an/n8n" ] && echo n8n-an)"
  mv "$K/etc/voll" "$K/etc/core.env"; echo LLM_GATEWAY_PORT=8090 > "$K/gw/gateway.env"; lauf install_kern
  eq "KN.ohne-angabe-nachgeholt ($s)" '0|alpha.daily|alpha|n8n-an' "$(frei)"; rm -r "$K"
done
# Der Code war schon neu, als kern.env scheiterte: Der nächste Lauf muss trotzdem neu starten.
neu nachholen; lauf install_kern; echo neu > "$T/provisioning/kern/src/main.ts"; mv "$K/etc/core.env" "$K/etc/weg"; lauf install_kern
mv "$K/etc/weg" "$K/etc/core.env"; lauf install_kern; eq KN.neustart-nachgeholt '0|stop kern,up kern' "$rc|$(log)"
# Lässt er sich nicht anhalten, liefe er nach `up` mit altem Code weiter: nicht starten, die Merkdatei bleibt.
echo neuer > "$T/provisioning/kern/src/main.ts"; echo 'stop kern' > "$K/stoer"; lauf install_kern
eq KN.laesst-sich-nicht-anhalten '0|stop kern|gemerkt' "$rc|$(log)|$([ -e "$K/kern/restart.pending" ] && echo gemerkt)"
: > "$K/stoer"; lauf install_kern; eq KN.laesst-sich-wieder-anhalten '0|stop kern,up kern' "$rc|$(log)"

# --- (f) entfernte Datei, (g) entferntes Paket ---
neu weg; lauf install_kern; rm -r "$T/packages/alpha/kern/tools"; lauf install_kern
eq KN.entfernte-datei '0|stop kern,up kern|nein' "$rc|$(log)|$([ -e "$K/kern/packages/alpha/kern" ] && echo ja || echo nein)"
echo core > "$K/pakete"; lauf install_kern
eq KN.entferntes-paket '0|stop kern,up kern|0' "$rc|$(log)|$(grep -c ALPHA "$K/kern/kern.env")"

# --- (a) ungekoppelt, (j) Datenbank nicht lesbar ---
neu ungekoppelt; lauf install_kern; : > "$K/chat"; lauf install_kern
eq KN.ungekoppelt '0|stop kern|nein' "$rc|$(log)|$([ -e "$K/kern/kern.env" ] && echo ja || echo nein)"
lauf install_kern; eq KN.ungekoppelt-startet-nie '0|' "$rc|$(log)"
neu datenbank; lauf install_kern; echo datenbank > "$K/stoer"; lauf install_kern
eq KN.datenbank-nicht-lesbar '0||4711' "$rc|$(log)|$(env_wert OWNER_CHAT_ID)"
umzug daily; lauf install_kern; eq KN.datenbank-nicht-lesbar-gebraucht '1||4711' "$rc|$(log)|$(env_wert OWNER_CHAT_ID)"

# KERN_CRONS nennt auf jedem Gerät dieselben Zeitpläne: Gebraucht wird der Dienst erst, wenn ein umgezogenes Paket installiert ist.
neu zaehlt; umzug daily; lauf kern_required; eq KN.zaehlt-mit-umgezogenem-paket 0 "$rc"
echo core > "$K/pakete"; lauf kern_required; eq KN.zaehlt-nicht-ohne-umgezogenes-paket 1 "$rc"
echo gesundheit > "$K/stoer"; lauf install_kern; eq KN.ausfall-ohne-umgezogenes-paket '0|up kern' "$rc|$(log)"
echo datenbank > "$K/stoer"; lauf kern_required; eq KN.zaehlt-ohne-datenbank 0 "$rc"
# Ausgeschaltet fehlt niemandem etwas, wenn der Dienst steht. Seine Zeitpläne und Zugänge bleiben für das Wiedereinschalten.
neu aus; umzug daily; echo alpha > "$K/aus"; lauf install_kern; eq KN.ausgeschaltet-bleibt-eingerichtet '0|alpha.daily|alpha|n8n-an test-arw' "$(frei) $(env_wert ALPHA_RW_PASSWORD)"
echo gesundheit > "$K/stoer"; lauf kern_required; eq KN.ausgeschaltet-zaehlt-nicht 1 "$rc"; lauf install_kern; eq KN.ausgeschaltet-ausfall 0 "$rc"
: > "$K/aus"; lauf install_kern; eq KN.wieder-eingeschaltet-zaehlt 1 "$rc"

# --- (h) Programm-Paket und npm-Pakete aus verschiedenen Ständen ---
neu sperrdatei; echo '{"lock":2}' > "$K/mod/package-lock.json"; lauf install_kern
eq KN.andere-sperrdatei '0||0' "$rc|$(log)|$(find "$K/kern" -type f | wc -l)"
sagt KN.andere-sperrdatei-sagt-es "'lifeagents update' erneut starten"
umzug daily; lauf install_kern; eq KN.andere-sperrdatei-gebraucht '1|' "$rc|$(log)"
neu npm; lauf install_kern; echo '{"lock":2}' | tee "$K/mod/package-lock.json" > "$T/provisioning/kern/package-lock.json"; echo neu > "$K/mod/node_modules/pg/index.js"
lauf install_kern; eq KN.neue-npm-pakete '0|stop kern,up kern|neu|node_modules' "$rc|$(log)|$(cat "$K/kern/node_modules/pg/index.js")|$(cd "$K/kern" && echo node_modules*)"

# --- Konto getrennt: Der Dienst steht danach immer, auch wenn der volle Abgleich ausfaellt ---
# Mit unlesbarer compose.yml geht auch `stop` nicht: Dann startet er ohne kern.env neu und wartet nur noch.
konto() { printf '%s|%s' "$(cat "$K/an/kern" 2>/dev/null)" "$(env_wert OWNER_CHAT_ID)"; }   # <kennt der Prozess>|<steht in kern.env>
for s in : "flock() { return 1; }" 'echo config > "$K/stoer"' 'echo "stop kern" > "$K/stoer"' "echo '{\"lock\":3}' > \"\$K/mod/package-lock.json\""; do
  neu trennen; lauf install_kern; lauf 'household_cmd_unlink owner' '. "$ROOT/provisioning/lib/household_cli.sh"; _oc_open_owner_rows() { :; }
    _hh_call_fn() { : > "$K/chat"; HH_OK=true; }; '"$s"
  eq "KN.getrennt-haelt-an ($s)" '0||' "$rc|$(konto)"; rm -r "$K"
done
# Geht beides nicht, bleibt kern.env: Nur an ihr erkennen doctor und der nächste Lauf, dass er das alte Konto noch kennt.
neu haengt; lauf install_kern; : > "$K/chat"; printf '%s\n' 'stop kern' 'restart kern' > "$K/stoer"; lauf install_kern
eq KN.getrennt-haengt '0|4711|4711' "$rc|$(konto)"; sagt KN.getrennt-haengt-sagt-es 'ließ sich nicht anhalten'
: > "$K/stoer"; lauf install_kern; eq KN.getrennt-haengt-nachgeholt '0||' "$rc|$(konto)"
# Anderes Konto: Der volle Abgleich wechselt es, bei belegter Sperre steht der Dienst.
neu wechsel; lauf install_kern; echo 4712 > "$K/chat"; lauf install_kern; eq KN.anderes-konto '0|4712|4712' "$rc|$(konto)"
echo 4713 > "$K/chat"; lauf _pkg_kern_sync 'flock() { return 1; }'; eq KN.anderes-konto-sperre-belegt '0||' "$rc|$(konto)"
# Scheitert dabei ein Schritt, kennt der Prozess das alte Konto trotzdem nicht mehr: Er geht aus, solange kern.env es noch nennt.
for s in 'stop kern:|4712' 'schreiben:|' 'stop kern,restart kern:4711|4711'; do
  neu wechsel2; lauf install_kern; echo 4712 > "$K/chat"; tr , '\n' <<<"${s%%:*}" > "$K/stoer"
  lauf install_kern '! grep -qx schreiben "$K/stoer" || chown() { return 1; }'; eq "KN.anderes-konto-scheitert (${s%%:*})" "0|${s#*:}" "$rc|$(konto)"; rm -r "$K"
done
# Auch ohne Wechsel: Ohne kern.env sähe niemand mehr, welches Konto der Prozess kennt.
neu schreiben; lauf install_kern; echo LLM_GATEWAY_KEEPALIVE_HOURS=12 >> "$K/etc/core.env"; lauf install_kern 'chown() { return 1; }'
eq KN.nicht-geschrieben-haelt-an '0|stop kern||' "$rc|$(log)|$(konto)"; lauf install_kern; eq KN.nicht-geschrieben-nachgeholt '0|4711|4711' "$rc|$(konto)"
# Getrennt, während die Übernahme von n8n läuft: Das eben gelesene Konto gilt nicht mehr.
neu mitten; lauf install_kern; umzug daily; lauf install_kern '_upg_drain() { : > "$K/chat"; _kern_let_go; }'
eq KN.getrennt-waehrend-der-uebernahme '0||' "$rc|$(konto)"

# --- (d) Umzug: Reihenfolge, Hinweise je Chat, jeder Schritt einmal gescheitert ---
SOLL='stop n8n,ablaufen,tg 101 Erste Karte,tg 102 Zweite Karte,start n8n,uebernehmen [{"keys":["alpha.daily"],"takeover":true}]'
neu umzug; lauf install_kern; umzug daily; lauf install_kern
eq KN.umzug-reihenfolge "$SOLL,stop kern,up kern" "$(log)"; eq KN.umzug-ergebnis '0|alpha.daily|alpha|n8n-an' "$(frei)"
lauf install_kern; eq KN.umzug-nur-einmal '0|up kern' "$rc|$(log)"
umzug daily,abend; lauf install_kern
eq KN.nur-neuer-zeitplan "${SOLL/daily/abend},stop kern,up kern" "$(log)"
neu nachts; echo f > "$K/fenster"; umzug daily; lauf install_kern; eq KN.umzug-nachts-ohne-ton 'stumm-tg 101 Erste Karte,stumm-tg 102 Zweite Karte' "$(grep tg "$K/log" | paste -sd,)"
for s in 'stop n8n' ablaufen bereit uebernehmen; do
  neu "umzug-${s// /-}"; umzug daily; echo "$s" > "$K/stoer"; lauf install_kern
  eq "KN.umzug-scheitert ($s)" '1|||n8n-an' "$(frei)"
  eq "KN.umzug-scheitert-vermerkt ($s)" vermerkt "$(vermerk)"
  : > "$K/stoer"; lauf install_kern; eq "KN.umzug-nachgeholt ($s)" '0|alpha.daily|alpha|n8n-an' "$(frei)"
  eq "KN.umzug-nachgeholt-ganz ($s)" "$SOLL,stop kern,up kern|" "$(log)|$(vermerk)"
done
neu drain; umzug daily; lauf install_kern '_upg_drain() { echo "warten $N8N_PORT" >> "$K/log"; }'
eq KN.laufende-laeufe-zuerst 'warten 5678,stop n8n' "$(head -n2 "$K/log" | paste -sd,)"
# Die CLI lädt upgrade_guard.sh auf diesen Wegen nicht: Der Abgleich holt es selbst.
neu drain-cli; umzug daily; printf '1\n1\n' > "$K/laeufe"; lauf install_kern; eq KN.laufende-laeufe-zuerst-cli "0|abwarten,abwarten,$SOLL,up kern" "$rc|$(log)"
# Die alte Denk-Anzeige läuft minutenlang mit: Auf sie wartet niemand, sonst liefe die ganze Frist ab.
neu drain-anzeige; umzug daily; echo '{"name":"core","retired_workflows":{"list":[{"id":"anzeige","name":"core.sub_show_thinking"}]}}' > "$T/packages/core/manifest.json"
printf 'anzeige\nanzeige\n' > "$K/laeufe"; lauf install_kern; eq KN.denk-anzeige-haelt-nicht-auf "0|abwarten,$SOLL,up kern" "$rc|$(log)"

# --- Nichts von n8n zu übernehmen: n8n läuft weiter, und offene Karten anderer Pakete bleiben gültig ---
NUR='uebernehmen [{"keys":["alpha.daily"],"takeover":true}]'
neu nie; echo core > "$K/pakete"; lauf install_kern; im_kern daily; raeumen; printf 'alpha\ncore\n' > "$K/pakete"; lauf install_kern
eq KN.nie-in-n8n "0|alpha.daily|alpha|n8n-an $NUR,stop kern,up kern" "$(frei) $(log)"
neu neu-gekoppelt; umzug daily; lauf install_kern; : > "$K/chat"; lauf install_kern; echo 4711 > "$K/chat"; raeumen; lauf install_kern
eq KN.neu-gekoppelt "0|alpha.daily|alpha|n8n-an $NUR,up kern" "$(frei) $(log)"
neu neu-installiert; umzug daily; lauf install_kern; echo core > "$K/pakete"; lauf install_kern; printf 'alpha\ncore\n' > "$K/pakete"; raeumen; lauf install_kern
eq KN.neu-installiert "0|alpha.daily|alpha|n8n-an $NUR,stop kern,up kern" "$(frei) $(log)"
neu ohne-stopp; im_kern daily; echo uebernehmen > "$K/stoer"; lauf install_kern; eq KN.ohne-stopp-scheitert "1||alpha|n8n-an $NUR,up kern" "$(frei) $(log)"
: > "$K/stoer"; lauf install_kern; eq KN.ohne-stopp-nachgeholt "0|alpha.daily|alpha|n8n-an $NUR,stop kern,up kern" "$(frei) $(log)"

# --- Der Vermerk: überlebt das Trennen vor der Übernahme, kommt nach dem Rückweg wieder, entsteht nur vor einem Löschen ---
neu getrennt-vorher; lauf install_kern; umzug daily; : > "$K/chat"; lauf install_kern; echo 4711 > "$K/chat"; raeumen; lauf install_kern
eq KN.getrennt-vor-der-uebernahme "$SOLL,up kern" "$(log)"
# Der Rückweg bringt die Abläufe mit der alten Datenbank zurück und löscht kern.env (rollback.sh).
rm "$K/kern/kern.env"; echo 200 > "$K/n8n/wf-daily"; raeumen; lauf install_kern; eq KN.nach-dem-rueckweg "$SOLL,stop kern,up kern" "$(log)"
v() { neu "v-$1"; im_kern daily; echo "$2" > "$K/n8n/wf-daily"; echo "$3" > "$K/stoer"; eval "${5:-}"; raeumen; eq "KN.vermerk-$1" "$4" "$rc|$(vermerk)|$(cat "$K/n8n/wf-daily" 2>/dev/null)"; }
v geloescht 200 '' '0|vermerkt|'
v loeschen-scheitert 200 'loeschen wf-daily' '0|vermerkt|200'
v schon-weg 404 '' '0||404'
v fremder-ablauf 200 fremd '0||200'
v paket-in-n8n 200 '' '0||' 'sed -i "s/\"runtime\":\"kern\",//" "$T/packages/alpha/manifest.json"'
# Ohne Vermerk wüsste später niemand von der Übernahme: Dann bleibt der Ablauf, der nächste Lauf holt es nach.
v nicht-schreibbar 200 '' '0||200' 'touch "$K/state"'
# Der erste Lauf kam nicht ans Löschen, sein Abgleich lief trotzdem: Der zweite holt alles nach, auch die offenen Karten.
lauf install_kern; rm -f "$K/state"; raeumen; lauf install_kern
eq KN.vermerk-nachgeholt "0|alpha.daily|alpha|n8n-an $SOLL,stop kern,up kern" "$(frei) $(log)"

# --- (c) Freigabe der Zeitpläne, (i) n8n antwortet nicht klar ---
frei_fall() {   # frei_fall <fall> <soll rc|frei> <zeitplan der Version> <vorbereitung>
  neu "frei"; umzug daily; version "$3"; eval "$4"; lauf install_kern
  eq "KN.frei-$1" "$2" "$rc|$(env_wert KERN_CRONS_READY)"; rm -r "$K"
}
frei_fall 404 '0|alpha.daily' alpha.daily :
frei_fall 200 '1|' alpha.daily 'echo 200 > "$K/n8n/wf-daily"'
neu frei-rat; umzug daily; echo 200 > "$K/n8n/wf-daily"; lauf install_kern
eq KN.nicht-frei-sagt-was-hilft 'lifeagents doctor lifeagents update ' "$(grep 'nicht freigegeben' "$K/out" | grep -oE 'lifeagents (doctor|update)' | tr '\n' ' ')"
frei_fall 500 '1|' alpha.daily 'echo 500 > "$K/n8n/wf-daily"'
frei_fall keine-antwort '1|' alpha.daily 'echo 000 > "$K/n8n/wf-daily"'
frei_fall kein-schluessel '1|' alpha.daily 'sed -i /^N8N_API_KEY=/d "$K/etc/core.env"'
# Zwei Abläufe wurden zu einem Zeitplan: Erst wenn beide weg sind, ist er frei.
# shellcheck disable=SC2329  # frei_fall ruft sie per eval
zwei() { sed -i 's/"list":\[/&{"id":"wf-alt","name":"agent.alpha.cron_alt","kern_cron":"alpha.daily"},/' "$T/packages/alpha/manifest.json"; }
frei_fall zwei-404-200 '1|' alpha.daily 'zwei; echo 200 > "$K/n8n/wf-daily"'
frei_fall zwei-500-404 '1|' alpha.daily 'zwei; echo 500 > "$K/n8n/wf-alt"'
frei_fall zwei-404-404 '0|alpha.daily' alpha.daily zwei
frei_fall ohne-grabstein '1|' alpha.fremd :
frei_fall nie-in-n8n '0|alpha.neu' alpha.neu :
frei_fall ablauf-noch-im-paket '1|' alpha.daily 'touch "$T/packages/alpha/workflows/Ab12-agent.alpha.cron_daily.json"'
frei_fall paket-nicht-da '0|' beta.daily :
neu aussetzer; umzug daily; lauf install_kern; umzug daily,abend; printf 500 | tee "$K/n8n/wf-daily" > "$K/n8n/wf-abend"; lauf install_kern
eq KN.aussetzer-behaelt-alten '1|alpha.daily' "$rc|$(env_wert KERN_CRONS_READY)"
echo 200 > "$K/n8n/wf-daily"; lauf install_kern; eq KN.wieder-da-sperrt '1|' "$rc|$(env_wert KERN_CRONS_READY)"

# --- (k) Update-Sperre, _pkg_kern_sync scheitert nie ---
neu sperre; lauf _pkg_kern_sync 'flock() { echo "flock $*" >> "$K/log"; return 1; }'
eq KN.sperre-belegt '0|flock -w 30 9|0' "$rc|$(log)|$(find "$K/kern" -type f | wc -l)"
umzug daily; echo gesundheit > "$K/stoer"; lauf '_pkg_kern_sync; [ "${LIFEAGENTS_UPDATE_LOCK_HELD:-0}" = 0 ]'
eq KN.abgleich-nie-fatal 0 "$rc"; sagt KN.abgleich-sagt-es 'lifeagents doctor'

neu sperre2; lauf install_kern; lauf _pkg_kern_sync 'flock() { return 1; }'; eq KN.sperre-belegt-laeuft-weiter '0||4711' "$rc|$(log)|$(env_wert OWNER_CHAT_ID)"

# --- Eingang im Dienst (KERN_INGRESS=on): Er holt die Nachrichten selbst ab, darum läuft er auch ohne Owner ---
ke_neu() { neu "ke-$1"; version '' on; abruf 5; }
empf() { ke_neu empf; echo niemand > "$K/an/kern"; eval "$3"; lauf kern_receives; eq "KE.empfaengt ($1)" "$2" "$rc"; rm -r "$K"; }   # empf <fall> <rc> <vorbereitung>
empf frisch 0 :
empf noch-keiner 1 "abruf ''"
empf 200-sekunden-alt 1 'abruf 200'
empf adresse 1 "abruf 5 '{\"blocked\":\"webhook_set\"}'"
empf anderes-geraet 1 "abruf 5 '{\"blocked\":\"conflict\"}'"
empf ausgeschaltet 1 "abruf 5 '{\"on\":false}'"
empf aelterer-dienst 1 "echo '{\"ok\":true}' > \"\$K/health.json\""
empf leere-antwort 1 ': > "$K/health.json"'
empf keine-antwort 1 'echo gesundheit > "$K/stoer"'

ke_env() { printf '%s|%s' "$(konto)" "$(grep -cxE 'OWNER_CHAT_ID=|KERN_CRONS_READY=' "$K/kern/kern.env" 2>/dev/null)"; }   # dazu: Zahl der leeren Zeilen
ke_neu ohne-owner; umzug daily; version alpha.daily on; : > "$K/chat"; lauf install_kern
eq KE.ohne-owner '0|deleteWebhook {},up kern|niemand||2' "$rc|$(tail -n2 "$K/log" | paste -sd,)|$(ke_env)"
lauf install_kern; eq KE.ohne-owner-zweiter-lauf '0|0|niemand||2' "$rc|$(grep -cE 'n8n|stop' "$K/log")|$(ke_env)"
echo 4711 > "$K/chat"; lauf install_kern
eq KE.gekoppelt-danach '0|stop kern,deleteWebhook {},up kern|4711|4711|alpha.daily' "$rc|$(tail -n3 "$K/log" | paste -sd,)|$(konto)|$(env_wert KERN_CRONS_READY)"

# Getrennt: Der Bot muss weiter hören, sonst ließe er sich nicht neu koppeln. Das alte Konto kennt der Dienst danach nicht mehr.
for s in : "flock() { return 1; }" 'echo "stop kern" > "$K/stoer"' "echo '{\"lock\":3}' > \"\$K/mod/package-lock.json\""; do
  ke_neu trennen; lauf install_kern; lauf 'household_cmd_unlink owner' '. "$ROOT/provisioning/lib/household_cli.sh"; _oc_open_owner_rows() { :; }
    _hh_call_fn() { : > "$K/chat"; HH_OK=true; }; '"$s"
  eq "KE.getrennt-laeuft-weiter ($s)" '0|niemand||2' "$rc|$(ke_env)"; rm -r "$K"
done
ke_neu wechsel; umzug daily; version alpha.daily on; lauf install_kern; echo 4712 > "$K/chat"; lauf _pkg_kern_sync 'flock() { return 1; }'
eq KE.anderes-konto-sperre-belegt '0|restart kern|4712|4712|1' "$rc|$(log)|$(ke_env)"
lauf install_kern; eq KE.anderes-konto-nachgeholt '0|4712|4712|alpha.daily' "$rc|$(konto)|$(env_wert KERN_CRONS_READY)"
# Steht er gerade, hat ihn jemand angehalten (Update, Sicherung, Rückweg): Der startet ihn wieder, nicht das Trennen.
ke_neu steht; lauf install_kern; rm "$K/an/kern"; : > "$K/chat"; lauf _pkg_kern_sync 'flock() { return 1; }'
eq KE.getrennt-startet-keinen-angehaltenen '0|||2' "$rc|$(log)$(ke_env)"
# Ob der Eingang an ist, sagt nur die compose.yml: Ist sie nicht lesbar, geht er wie bisher aus.
ke_neu unlesbar; lauf install_kern; : > "$K/chat"; echo config > "$K/stoer"; lauf install_kern; eq KE.getrennt-ohne-compose '0||' "$rc|$(konto)"
# Geht der Neustart nicht, nennt kern.env weiter das alte Konto: Nur daran sehen es doctor und der nächste Lauf.
ke_neu haengt; lauf install_kern; : > "$K/chat"; printf '%s\n' 'stop kern' 'restart kern' > "$K/stoer"; lauf install_kern
eq KE.getrennt-haengt '0|4711|4711' "$rc|$(konto)"; sagt KE.getrennt-haengt-sagt-es 'ließ sich nicht anhalten'
: > "$K/stoer"; lauf install_kern; eq KE.getrennt-haengt-nachgeholt '0|niemand||2' "$rc|$(ke_env)"

# Mitten in einem Versionswechsel gehört die compose.yml schon zur neuen Version, die CLI noch zur alten: Paket-Befehle und Koppeln rühren den Dienst
# nicht an, nur das Update selbst.
halb() { ke_neu "$1"; echo "${2:-v9.1.0}" > "$T/VERSION"; echo "${3:-v9.2.0}" > "$K/programm"; lauf install_kern; }   # halb <fall> [VERSION] [laufendes programm]
koppeln() { lauf _oc_finalize '. "$ROOT/provisioning/lib/owner_connect.sh"; N8N_DB_NAME=n8n; deploy_workflows() { :; }; _set_bot_command_menus() { :; }; _owner_psql() { :; }'; }
for s in 'v9.1.0 v9.2.0' 'v9.2.0 v9.1.0' 'v9.2.0-rc.1 v9.2.0'; do
  # shellcheck disable=SC2086  # zwei Angaben
  halb wechsel-offen $s; eq "KE.wechsel-offen-update-richtet-ein ($s)" '0|deleteWebhook {},up kern' "$rc|$(log)"
  lauf _pkg_kern_sync; eq "KE.wechsel-offen-paket-befehl ($s)" '0|' "$rc|$(log)"; c=update; w='Ein Update'; [ "${s% *}" != v9.2.0 ] || { c=rollback; w='Ein Rückweg auf die vorige Version'; }
  sagt "KE.wechsel-offen-paket-befehl-sagt-es ($s)" "$w ist noch nicht fertig. Bis dahin wirkt deine Änderung vielleicht noch nicht überall. Bring das jetzt zu Ende: „docker exec -it lifeagents-master lifeagents $c“."
  koppeln; eq "KE.wechsel-offen-koppeln ($s)" '0|' "$rc|$(log)"; rm -r "$K"
done
# Die Daten sind schon zurück, der neue master läuft noch: `update` ginge in die falsche Richtung.
halb wechsel-rueckweg; mkdir -p "$K/state"; printf 'FROM_RELEASE=v9.1.0\nKEEP_DB=n8n_before_rollback\nAPPLIED=1\n' > "$K/state/rollback.pending"
lauf _pkg_kern_sync; sagt KE.wechsel-offen-rueckweg-sagt-es 'lifeagents rollback“'; rm -r "$K"
# Das getrennte Konto vergisst er trotzdem sofort.
halb wechsel-getrennt; : > "$K/chat"; lauf _pkg_kern_sync; eq KE.wechsel-offen-getrennt '0|restart kern|niemand||2' "$rc|$(log)|$(ke_env)"; rm -r "$K"
for s in 'v9.1.0 v9.1.0' 'dev-0123abc v9.1.0' 'v9.1.0 dev'; do
  # shellcheck disable=SC2086  # zwei Angaben
  halb kein-wechsel $s; lauf _pkg_kern_sync; eq "KE.kein-wechsel-paket-befehl ($s)" '0|deleteWebhook {},up kern' "$rc|$(log)"
  koppeln; eq "KE.kein-wechsel-koppeln ($s)" '0|deleteWebhook {},up kern' "$rc|$(log)"; rm -r "$K"
done
halb docker-stumm; echo stumm > "$K/programm"; lauf _pkg_kern_sync; eq KE.programm-unbekannt '0|deleteWebhook {},up kern' "$rc|$(log)"; rm -r "$K"
halb eingang-aus; version '' off; lauf _pkg_kern_sync; eq KE.wechsel-offen-eingang-aus '0|up kern' "$rc|$(log)"; koppeln; eq KE.wechsel-offen-eingang-aus-koppeln '0|up kern' "$rc|$(log)"; rm -r "$K"

# „Der Bot antwortet dir jetzt“ gilt auch mitten im Wechsel nur, wenn er empfängt und das Konto kennt.
halb wechsel-taub; abruf ''; koppeln; eq KE.wechsel-offen-koppeln-empfaengt-nicht '1|' "$rc|$(log)"; sagt KE.wechsel-offen-koppeln-sagt-was-hilft 'lifeagents update'; rm -r "$K"
halb wechsel-neu; : > "$K/chat"; lauf _pkg_kern_sync; echo 4711 > "$K/chat"; koppeln; eq KE.wechsel-offen-neu-gekoppelt '1||niemand|' "$rc|$(log)|$(konto)"; rm -r "$K"

# Koppeln: Empfängt der Dienst nicht oder kennt er den Owner nicht, antwortet niemand, also gescheitert. Ein gesperrter Zeitplan allein zählt nicht.
ke_neu koppeln-taub; abruf ''; koppeln; eq KE.koppeln-empfaengt-nicht 1 "$rc"; rm -r "$K"
ke_neu koppeln-fremd; : > "$K/chat"; lauf install_kern; echo 4711 > "$K/chat"; echo '{"lock":3}' > "$K/mod/package-lock.json"; koppeln
eq KE.koppeln-dienst-kennt-owner-nicht '1|niemand|' "$rc|$(konto)"; rm -r "$K"
ke_neu koppeln-plan; umzug daily; version alpha.daily on; echo 200 > "$K/n8n/wf-daily"; koppeln; eq KE.koppeln-zeitplan-gesperrt '0|4711|4711' "$rc|$(konto)"; rm -r "$K"
neu koppeln-aus; umzug daily; echo gesundheit > "$K/stoer"; koppeln; eq KE.koppeln-eingang-aus 0 "$rc"; rm -r "$K"

# Volle Platte: Was beim Ersetzen ankommt, ist leer oder abgeschnitten. Mit so einer Datei darf er nicht neu starten.
for s in 0 40; do
  ke_neu platte; lauf install_kern; : > "$K/chat"
  lauf _pkg_kern_sync "flock() { return 1; }; mv() { case \"\${*: -1}\" in */kern.env) truncate -s $s \"\${*: -2:1}\" ;; esac; command mv \"\$@\"; }"
  eq "KE.getrennt-platte-voll ($s)" '0|stop kern|||nein' "$rc|$(log)|$(konto)|$([ -e "$K/kern/kern.env" ] && echo ja || echo nein)"
  sagt "KE.getrennt-platte-voll-sagt-es ($s)" "der Bot antwortet dann nicht. Freien Speicherplatz prüfen, dann 'lifeagents update' erneut starten."; rm -r "$K"
done
ke_neu rechte; lauf install_kern; : > "$K/chat"; lauf _pkg_kern_sync 'flock() { return 1; }'; eq KE.getrennt-rechte-bleiben '640 root:n8n' "$(stat -c '%a %U:%G' "$K/kern/kern.env")"

# Die alte Webadresse geht unmittelbar vor dem Start weg, Wartendes bleibt. Ob es gelang, entscheidet erst der Abruf.
ke_neu adresse; lauf install_kern; eq KE.adresse-geloest '0|deleteWebhook {},up kern' "$rc|$(log)"
echo deleteWebhook > "$K/stoer"; lauf install_kern; eq KE.adresse-nicht-geloest '0|deleteWebhook {},deleteWebhook {},up kern' "$rc|$(log)"
sagt KE.adresse-nicht-geloest-sagt-es 'ob der Bot trotzdem empfängt, wird gleich geprüft'
if grep -q test-bot "$K/out"; then fail KE.schluessel-nie-genannt "$(cat "$K/out")"; else pass KE.schluessel-nie-genannt; fi
ke_neu holt-nicht; umzug daily; version alpha.daily on; abruf 5 '{"blocked":"webhook_set"}'; lauf install_kern
eq KE.holt-nicht-ab '2|4711' "$rc|$(cat "$K/an/kern")"
sagt KE.holt-nicht-ab-sagt-es "Der Dienst kern läuft, holt aber keine Nachrichten ab, der Bot antwortet vielleicht nicht — 'lifeagents doctor' zeigt den Stand."
abruf ''; lauf install_kern 'n=0; sleep() { n=$((n + 1)); [ "$n" -ne 60 ] || echo "{\"ok\":true,\"ingress\":{\"on\":true,\"blocked\":null,\"last_ok_at\":\"$(date -u +%FT%T.000Z)\"}}" > "$K/health.json"; }'
eq KE.wartet-auf-den-ersten-abruf 0 "$rc"

# Was ein Fehler für das ganze Update heißt: Nur ohne Empfang nach einem Versionswechsel endet es, denn nur dann führt ein Weg zurück.
SCHLUESSEL='Telegram lehnt den Schlüssel (Token) des Bots ab — den aktuellen von BotFather eintragen: „docker exec -it lifeagents-master lifeagents reconfigure core“'
im_update() { lauf 'install_kern_run; echo "weiter: ${FAILED_PACKAGES:-}"' 'for f in master_swap upgrade_guard; do . "$ROOT/provisioning/lib/$f.sh"; done; SWAP_STATE="$K/swap"; _pkg_dir() { printf %s "$ROOT/packages"; }'"${1:+; $1}"; }
wie_weiter() { printf '%s|%s|%s' "$rc" "$(sed -n 's/^weiter: $/fertig/p; s/^weiter: ..*/unvollständig/p' "$K/out")" "$([ -e "$K/state/upgrade.pending" ] && echo Merkzettel)"; }
bereit() { ke_neu "$1"; umzug daily; version alpha.daily "${2-on}"; mkdir -p "$K/state"; echo FROM_RELEASE=v9.1.0 > "$K/state/upgrade.pending"; }
bereit update-stumm; abruf ''; im_update; eq KE.update-ohne-empfang-bricht-ab '1||Merkzettel' "$(wie_weiter)"
sagt KE.update-ohne-empfang-nochmal 'Noch einmal versuchen: „docker exec -it lifeagents-master lifeagents update“.'
echo 'up kern' > "$K/stoer"; echo gesundheit >> "$K/stoer"; im_update; eq KE.update-dienst-startet-nicht-bricht-ab '1||Merkzettel' "$(wie_weiter)"
# Mit einem abgelehnten Schlüssel hülfe kein weiteres Update, nur `reconfigure core`, und das sperrte der Merkzettel. Ohne Antwort ist er nicht abgelehnt.
for s in 401 403 404; do
  bereit update-schluessel; abruf ''; echo "$s" > "$K/getme"; im_update; eq "KE.update-schluessel-abgelehnt-geht-weiter ($s)" '0|unvollständig|Merkzettel' "$(wie_weiter)"
  sagt "KE.update-schluessel-abgelehnt-sagt-es ($s)" "$SCHLUESSEL"; rm -r "$K"
done
bereit update-telegram-weg; abruf ''; echo 000 > "$K/getme"; im_update; eq KE.update-telegram-weg-bricht-ab '1||Merkzettel' "$(wie_weiter)"
bereit erst-stumm; rm "$K/state/upgrade.pending"; abruf ''; im_update; eq KE.erstinstallation-ohne-empfang-geht-weiter '0|unvollständig|' "$(wie_weiter)"
bereit aus-stumm off; echo gesundheit > "$K/stoer"; im_update; eq KE.update-eingang-aus-geht-weiter '0|unvollständig|Merkzettel' "$(wie_weiter)"
bereit zeitplan-gesperrt; echo 200 > "$K/n8n/wf-daily"; im_update; eq KE.update-nur-zeitplaene-gesperrt-geht-weiter '0|unvollständig|Merkzettel' "$(wie_weiter)"
bereit update-gut; im_update; eq KE.update-mit-empfang '0|fertig|Merkzettel' "$(wie_weiter)"
# Der Rückweg ist eingespielt, wenn nur der Empfang fehlt; fehlt mehr, bleibt er offen. Der alte Stand kann dabei selbst einen Merkzettel schreiben.
for s in 'echo MODE=rollback > "$K/swap"' 'printf "KEEP_DB=x\nFROM_RELEASE=v9.1.0\n" > "$K/state/rollback.pending"'; do
  bereit rueckweg-stumm; abruf ''; eval "$s"; im_update RELEASE_TAG=v9.1.0; eq "KE.rueckweg-ohne-empfang-eingespielt ($s)" '0|fertig|Merkzettel' "$(wie_weiter)"
  echo 200 > "$K/n8n/wf-daily"; im_update RELEASE_TAG=v9.1.0; eq "KE.rueckweg-fehlt-mehr ($s)" '0|unvollständig|Merkzettel' "$(wie_weiter)"; rm -r "$K"
done
bereit update-nach-rueckweg; abruf ''; printf 'KEEP_DB=x\nFROM_RELEASE=v9.1.0\n' > "$K/state/rollback.pending"; im_update RELEASE_TAG=v9.2.0; eq KE.neueres-update-ueber-altem-rueckweg-bricht-ab '1||Merkzettel' "$(wie_weiter)"

# Bevor der alte Verteiler geht, laufen seine Antworten zu Ende: einmal, nur wenn wirklich etwas gelöscht wird.
aus() { ke_neu "$1"; version '' "$2"; echo '{"name":"core","retired_workflows":{"list":[{"id":"wf-a","name":"agent.alpha.cron_a"},{"id":"wf-b","name":"agent.alpha.cron_b"}]}}' | tee "$T/packages/core/manifest.json" > "$T/packages/alpha/manifest.json"
  for c in $4; do echo 200 > "$K/n8n/wf-$c"; done
  lauf "retire_workflows $3" 'REPO_ROOT="$KERN_TREE" N8N_API_KEY=test-api N8N_URL=http://127.0.0.1:5678; _upg_drain() { echo warten >> "$K/log"; }; n8n_delete_workflow() { echo "weg $1" >> "$K/log"; }'; eq "KE.auslaufen ($1)" "0|$5" "$rc|$(log)"; }
aus vor-dem-ersten on core 'a b' 'warten,weg wf-a,weg wf-b'
aus eingang-aus off core 'a b' 'weg wf-a,weg wf-b'
aus schon-weg on core '' ''
aus anderes-paket on alpha a 'weg wf-a'

# Die Kosten holt danach niemand mehr ab: einmal alles, Seite für Seite.
kosten() { ke_neu "$1"; echo '{"name":"core","runtime":"kern"}' > "$T/packages/core/manifest.json"; mkdir "$K/state"; touch "$K/state/kern-takeover.core"
  echo '{"rows":[{"id":"1"}],"next_after":"1","has_more":true}' > "$K/usage."; echo '{"rows":[{"id":"2"}],"next_after":"2","has_more":false}' > "$K/usage.1"; }
kosten kosten; lauf install_kern
eq KE.kosten-einmal "0|kosten '{\"rows\":[{\"id\":\"1\"}]}',kosten '{\"rows\":[{\"id\":\"2\"}]}'" "$rc|$(grep kosten "$K/log" | paste -sd,)"
# Das Gateway hielte die Anfänge der gelöschten Agenten sonst einen Tag lang bezahlt warm: Neustart, bevor n8n wieder läuft und bevor gelesen wird.
eq KE.gateway-vergisst-alte-anfaenge 'stop n8n,restart gateway,start n8n,kosten,kosten' "$(sed -nE 's/^(kosten).*/\1/p; /^(stop n8n|restart|start n8n)/p' "$K/log" | paste -sd,)"
lauf install_kern; eq KE.kosten-zweiter-lauf '0|0' "$rc|$(grep -c kosten "$K/log")"
kosten kosten-stumm; echo gateway > "$K/stoer"; lauf install_kern; eq KE.kosten-gateway-stumm '0|0' "$rc|$(grep -c kosten "$K/log")"; sagt KE.kosten-gateway-stumm-sagt-es 'Kosten'
kosten gateway-neustart; echo 'restart gateway' > "$K/stoer"; lauf install_kern; eq KE.gateway-ohne-neustart-geht-weiter '0|2' "$rc|$(grep -c kosten "$K/log")"
kosten kosten-schleife; echo '{"rows":[],"next_after":"1","has_more":true}' > "$K/usage.1"; lauf install_kern; eq KE.kosten-gleiche-seite-endet '0|2' "$rc|$(grep -c kosten "$K/log")"

# Eingang aus: Die Webadresse bleibt, sonst wäre der Bot stumm, und ohne Owner startet nichts.
for s in off ''; do
  neu ke-aus; version '' "$s"; : > "$K/chat"; lauf install_kern; eq "KE.aus-ungekoppelt ('$s')" '0||nein' "$rc|$(log)|$([ -e "$K/kern/kern.env" ] && echo ja || echo nein)"
  echo 4711 > "$K/chat"; lauf install_kern; eq "KE.aus-gekoppelt ('$s')" '0|up kern|4711|4711' "$rc|$(log)|$(konto)"
  : > "$K/chat"; lauf install_kern; eq "KE.aus-getrennt ('$s')" '0|stop kern||' "$rc|$(log)|$(konto)"; rm -r "$K"
done
# Dieselbe kern.env ohne Owner unter einer Version, die nicht empfängt (Rückweg): Der Dienst geht wieder aus.
ke_neu wieder-aus; : > "$K/chat"; lauf install_kern; version ''; lauf install_kern; eq KE.wieder-ausgeschaltet '0|stop kern||' "$rc|$(log)|$(konto)"
neu ke-aus-unlesbar; version '' on; : > "$K/chat"; echo config > "$K/stoer"; lauf install_kern; eq KE.compose-unlesbar-startet-nichts '0|' "$rc|$(log)"

# --- kern_start: weckt den alten Container, erst nach einem Umbau gilt die neue compose.yml ---
ks() { neu start; echo x > "$K/kern/kern.env"; mkdir "$K/state"; eval "$3"; lauf kern_start "${4-. "\$ROOT/provisioning/lib/upgrade_guard.sh"}"; eq "KN.start ($1)" "0|$2" "$rc|$(log)"; rm -r "$K"; }   # ks <fall> <aktion> <vorbereitung> [vorher, sonst upgrade_guard.sh laden]
ks nichts-offen 'start kern' :
ks vor-dem-umbau 'start kern' 'echo TO_RELEASE= > "$K/state/upgrade.pending"'
ks umgebaut 'up kern' 'echo SWAPPING=1 > "$K/state/upgrade.pending"'
ks daten-zurueck 'up kern' 'echo FROM_RELEASE=v9.1.0 > "$K/state/rollback.pending"'
ks rueckweg-vor-dem-tausch 'start kern' 'echo TRY_FROM_RELEASE=v9.1.0 > "$K/state/rollback.pending"'
ks ein-versuch 'up kern' 'echo SWAPPING=1 > "$K/state/upgrade.pending"; echo "up kern" > "$K/stoer"'
ks ohne-kern-env '' 'rm "$K/kern/kern.env"'
ks package-kennt-den-merkzettel-nicht 'start kern' 'echo SWAPPING=1 > "$K/state/upgrade.pending"' :

# --- Wer den Abgleich ruft ---
ruft() {   # ruft <befehl> <mal> [vorher]
  neu ruft; lauf "$1" "_pkg_resolve_env() { :; }; _pkg_kern_sync() { echo abgleich >> \"\$K/log\"; }; ${3:-}"
  eq "KN.ruft-abgleich ($1, $2)" "0|$2" "$rc|$(grep -c abgleich "$K/log")"; rm -r "$K"
}
ruft _pkg_menus_flush 1
ruft _pkg_refresh_surfaces 1
ruft _pkg_refresh_surfaces 0 LIFEAGENTS_MENU_DEFER=1
ruft 'pkg_cmd_reconfigure alpha' 1 '_pkg_psql_scalar() { echo active; }; for f in ui_interactive ensure_lifeagents_dir _pkg_secrets_wizard inject_package_credentials; do eval "$f() { :; }"; done; N8N_API_KEY=x'
# Der Abgleich fällt aus: Danach darf keine Zeile mehr behaupten, alles gelte schon.
neu ausfall; lauf 'pkg_cmd_reconfigure alpha' '_pkg_resolve_env() { :; }; _pkg_psql_scalar() { echo active; }; for f in ui_interactive ensure_lifeagents_dir _pkg_secrets_wizard inject_package_credentials; do eval "$f() { :; }"; done; N8N_API_KEY=x; flock() { return 1; }'
eq KN.reconfigure-warnung-zuletzt '0|1|1' "$rc|$(grep -c 'rekonfiguriert' "$K/out")|$(tail -n1 "$K/out" | grep -c 'nicht abgeglichen')"
# Der Name im Update-Bericht: eigener Satz je Sprache, ohne das Trennzeichen der Liste (rollback_package_done); nie leer, sonst zählte der Ausfall
# nicht. In der Übersicht im Terminal steht er deutsch, was vor ihm steht, bleibt.
for s in de en ko; do
  lauf 'l="$(kern_part_name)"; echo "$l" > "$K/liste"; kern_part_report "$l"; echo; kern_part_report "Finanzen, $l" >> "$K/zwei"; kern_part_report Finanzen >> "$K/ohne"' "backup_kit_lang() { echo $s; }; _pkg_dir() { printf %s \"\$ROOT/packages\"; }"
  eq "KN.name-im-terminal ($s)" "$(jq -r '."core.update.part.kern"' "$ROOT/packages/core/locales/de.json")" "$(cat "$K/liste")"
  eq "KN.name-hinter-paketen ($s)" "Finanzen, $(cat "$K/out")|Finanzen" "$(cat "$K/zwei")|$(cat "$K/ohne")"; rm "$K/zwei" "$K/ohne"
  eq "KN.name-im-bericht ($s)" "$(jq -r '."core.update.part.kern"' "$ROOT/packages/core/locales/$s.json")" "$(cat "$K/out")"
  if grep -qE ', |kern|null' "$K/out"; then fail "KN.name-ohne-fachwort ($s)" "$(cat "$K/out")"; else pass "KN.name-ohne-fachwort ($s)"; fi
done
lauf kern_part_name 'pkg_text() { :; }'; eq KN.name-nie-leer 'Dienst kern' "$(cat "$K/out")"
# lifeagents.tpl selbst; jede Bibliothek nennt nur ihren Namen, die Befehle dahinter tun nichts.
arm() { : > "$K/log"; bash "$K/cli" "$@" > "$K/out" 2>&1; rc=$?; }
neu arme; mkdir -p "$K/provisioning/lib"; sed "s|@@LIBDIR@@|$K|g" "$ROOT/provisioning/templates/lifeagents.tpl" > "$K/cli"
for f in "$ROOT"/provisioning/lib/*.sh; do echo "echo ${f##*/} >> \"\$K/log\"" > "$K/provisioning/lib/${f##*/}"; done
echo 'for f in pkg_lifecycle reconfigure_cli household_cli backup_cli _bkp_restore_parts; do eval "$f() { echo befehl >> \"\$K/log\"; }"; done' >> "$K/provisioning/lib/common.sh"
echo '_pkg_kern_sync() { echo abgleich >> "$K/log"; }' >> "$K/provisioning/lib/install_kern.sh"
for s in package reconfigure household backup; do arm "$s"; eq "KN.cli-kennt-den-dienst ($s)" '0|install_kern.sh befehl ' "$rc|$(grep -xE 'install_kern.sh|befehl|abgleich' "$K/log" | tr '\n' ' ')"; done
# Der Restore mit dem echten backup_cli.sh: Der Abgleich kommt nach Daten und Zugängen, auf jedem Weg, und nur nach einem echten Restore.
# hand-injected: config_cli.sh lädt als letzte und ersetzt Entschlüsseln, Datenbank und Paket-Schleife.
cp "$ROOT"/provisioning/lib/{common,runtime,reach,pkg_text,backup_snapshot,backup_cli}.sh "$K/provisioning/lib/"
mkdir "$K/bundle"; echo '{"bundle_format":2,"packages":[],"parts":["access"]}' > "$K/bundle/manifest.json"; echo '{}' > "$K/bundle/shared.json"; : > "$K/bundle/data.dump"
tar -czf "$K/bundle.nla.enc" -C "$K/bundle" .
cat > "$K/provisioning/lib/config_cli.sh" <<'STUB'
merk() { echo "$1" >> "$K/log"; }
for f in require_cmd ensure_gum _bkp_require_pg _bkp_deferred_tables _bkp_skip_tables _bkp_col_changes _bkp_keep_sequences _bkp_rewrite_copies \
  _bkp_filtered _bkp_converge _bkp_access_inject _pkg_menus_defer pg_su_stdin; do eval "$f() { :; }"; done
ui_interactive() { [ -n "${MENUE+x}" ]; }; ui_choose() { echo "$MENUE"; }; backup_cmd_key() { merk blatt; }
gpg_sym_decrypt_any() { cp "$1" "$2"; }; _bkp_schema_check() { : > "$1/sc.bundle"; }; _bkp_bulk_tables() { echo alpha.x; }; _bkp_has_data() { return 1; }
_bkp_psql_scalar() { case "$1" in *own_rows*) echo f ;; esac; }; _bkp_tx_state() { echo committed; }
_pkg_menus_flush() { merk pakete; }; pg_su_psql() { cat > /dev/null; merk daten; }; _bkp_access_write_env() { merk zugaenge; _BKP_ACCESS_FAILED=0; }
STUB
export BACKUP_STATE_FILE="$K/state" BACKUP_RESTORE_LOCK="$K/rlock" LIFEAGENTS_LOG_DIR="$K" LIFEAGENTS_UPDATE_LOCK="$K/sperre" N8N_ENV_FILE="$K/etc/n8n.env"
for s in '--yes:pakete,daten,zugaenge,abgleich' '--yes --detach --json:pakete,daten,zugaenge,abgleich' '--yes --parts:zugaenge,abgleich' '--plan --json:'; do
  read -ra a <<<"${s%%:*}"; rm -f "$K/state"; arm backup restore "$K/bundle.nla.enc" "${a[@]}"
  case "$s" in *--detach*) for _ in $(seq 100); do ! grep -q '^LAST_RESTORE_OK=.' "$K/state" || break; sleep 0.1; done ;; esac
  eq "KN.restore-gleicht-zuletzt-ab (${s%%:*})" "0|${s#*:}" "$rc|$(grep -v '\.sh$' "$K/log" | paste -sd,)"
done
for s in key:blatt help: :; do MENUE="${s%:*}" arm backup; eq "KN.menue-ohne-restore-gleicht-nicht-ab (${s%:*})" "0|${s#*:}" "$rc|$(grep -v '\.sh$' "$K/log" | paste -sd,)"; done

# --- kern_doctor ---
doc() { lauf kern_doctor ". \"\$ROOT/provisioning/lib/upgrade_guard.sh\"; ${3:-}"; eq "KD.$1" "0|$2" "$rc|$(sed 's/ — .*//; s/ Diagnose:.*//' "$K/out" | tr '\t\n' ' ,')"; }
OK='pass Dienst kern Health OK,'
neu doctor; : > "$K/chat"; doc ungekoppelt 'pass Dienst kern startet, sobald ein Telegram-Konto gekoppelt ist,'
umzug daily; doc ungekoppelt-gebraucht 'pass Dienst kern startet, sobald ein Telegram-Konto gekoppelt ist,'
neu doctor1; lauf install_kern
for s in '' 4712; do echo "$s" > "$K/chat"; doc "getrennt ($s)" 'warn Dienst kern kennt noch das getrennte Telegram-Konto,'; done
umzug daily; for s in '' 4712; do echo "$s" > "$K/chat"; doc "getrennt-gebraucht ($s)" 'red Dienst kern kennt noch das getrennte Telegram-Konto,'; done
neu doctor2; doc keine-env 'warn Dienst kern wartet, kern.env fehlt,'
lauf install_kern; doc gesund "$OK"
rm "$K/an/kern"; doc steht 'warn Dienst kern läuft nicht,'; echo 4711 > "$K/an/kern"
echo gesundheit > "$K/stoer"; doc stumm 'warn Dienst kern antwortet nicht,'; sagt KD.stumm-folge 'noch nutzt ihn kein Paket'
umzug daily; doc stumm-gebraucht 'red Dienst kern antwortet nicht,'; sagt KD.stumm-gebraucht-folge 'Antworten und Erinnerungen können ausbleiben'; : > "$K/stoer"
doc zeitplan-fehlt "${OK}red Zeitplan alpha.daily läuft nirgends,"
echo 200 > "$K/n8n/wf-daily"; doc zeitplan-noch-in-n8n "${OK}red Zeitplan alpha.daily läuft nicht im Dienst kern,"
echo '{"ok":true,"problems":2,"cron_keys":[{"key":"alpha.daily","enable_key":"daily"}]}' > "$K/health.json"
doc doppelt "${OK}warn Dienst kern meldet 2 Problem(e) beim Start.,red Zeitplan alpha.daily läuft doppelt, im Dienst kern und in n8n,"
echo 500 > "$K/n8n/wf-daily"; sed -i 's/"problems":2/"problems":0/' "$K/health.json"
doc nicht-geprueft "${OK}warn Zeitplan alpha.daily: nicht geprüft, ob er auch in n8n läuft (keine klare Antwort von n8n),"
rm "$K/n8n/wf-daily"
echo '{"crons":[{"key":"alpha.daily","enabled":true,"ok":false,"error_code":"timeout"},{"key":"alpha.aus","enabled":false,"ok":false},{"key":"alpha.immer","enabled":null,"ok":true}],"failed_recent":3,"failed_window_h":24,"running_over_1h":1}' > "$K/status.json"
doc letzter-lauf "${OK}warn Zeitplan alpha.daily: letzter Lauf gescheitert (timeout),warn Dienst kern: gescheiterte Läufe in 24 h: 3,warn Dienst kern: Läufe, die schon über eine Stunde dauern: 1,"
eq KD.sagt-was-hilft 'lifeagents runs --errors,lifeagents runs --errors,lifeagents runs -n 200' "$(sed -n 's/.* — \(lifeagents runs.*\)/\1/p' "$K/out" | paste -sd,)"
eq KD.schalter-gehen-mit "SELECT core.fn_kern_status('{\"keys\":[{\"key\":\"alpha.daily\",\"enable_key\":\"daily\"}]}'::jsonb)" "$(cat "$K/status.sql")"
neu doctor3; lauf install_kern; sed -i 's/^KERN_SECRET=.*/KERN_SECRET=test-anders/' "$K/etc/core.env"
doc geheimnis-anders "red KERN_SECRET in kern.env weicht von core.env ab,$OK"
if grep -qE 'test-(kern|anders)' "$K/out"; then fail KD.geheimnis-nie-genannt "$(cat "$K/out")"; else pass KD.geheimnis-nie-genannt; fi
sed -i /^KERN_SECRET=/d "$K/etc/core.env"; doc geheimnis-fehlt "red KERN_SECRET fehlt in core.env,$OK"

# Eingang an: eine Zeile sagt, ob der Bot empfängt, und sonst den Grund.
ke_neu doctor-ein; doc eingang-ohne-env 'warn Dienst kern wartet, kern.env fehlt,'
lauf install_kern; doc eingang-empfaengt "${OK}pass Der Bot holt Nachrichten bei Telegram ab,"
NICHT="${OK}red Der Bot empfängt nichts"
# Hier empfängt vielleicht noch n8n: Der Satz spricht nur vom Dienst.
abruf 5 '{"blocked":"webhook_set"}'; doc eingang-adresse "${OK}red Nachrichten kommen vielleicht nicht an: Bei Telegram ist für den Bot noch eine alte Internet-Adresse eingetragen,"; sagt KD.eingang-adresse-hilft 'noch einmal starten: „docker exec -it lifeagents-master lifeagents update“'
doc eingang-adresse-nach-rueckweg "${OK}red Nachrichten kommen vielleicht nicht an: Bei Telegram ist für den Bot noch eine alte Internet-Adresse eingetragen," 'bot_wait_tag() { echo v9.1.0; }'; sagt KD.eingang-nach-rueckweg-nicht-update 'lifeagents reconfigure core“ (dort „Unverändert neu anwenden“)'
# Ein Rückweg, der noch nicht fertig ist: `update` ginge in die falsche Richtung.
mkdir -p "$K/state"; printf 'FROM_RELEASE=v9.1.0\nKEEP_DB=n8n_before_rollback\nAPPLIED=1\n' > "$K/state/rollback.pending"; echo v9.1.0 > "$T/VERSION"
doc eingang-adresse-im-rueckweg "${OK}red Nachrichten kommen vielleicht nicht an: Bei Telegram ist für den Bot noch eine alte Internet-Adresse eingetragen,"
sagt KD.eingang-im-rueckweg-hilft 'erst den Rückweg zu Ende bringen: „docker exec -it lifeagents-master lifeagents rollback“'; rm "$K/state/rollback.pending" "$T/VERSION"
abruf 5 '{"blocked":"conflict"}'; doc eingang-anderes-geraet "$NICHT: Ein anderes System nutzt denselben Bot, etwa eine alte Installation,"; sagt KD.eingang-anderes-geraet-hilft 'den Bot dort ausschalten'
abruf '' '{"on":false,"agents_missing":["alpha","beta"]}'; doc eingang-teile-fehlen "$NICHT: Es fehlen Teile des Assistenten (alpha, beta),"; sagt KD.eingang-teile-fehlen-hilft 'lifeagents update“'
abruf ''; doc eingang-noch-keiner "$NICHT, bisher noch nie,"; sagt KD.eingang-noch-keiner-hilft 'Internetverbindung prüfen. Diagnose: docker logs'
echo 401 > "$K/getme"; doc eingang-schluessel-abgelehnt "$NICHT: Telegram lehnt den Schlüssel (Token) des Bots ab,"; sagt KD.eingang-schluessel-abgelehnt-hilft "$SCHLUESSEL"; rm "$K/getme"
# Ortszeit des Haushalts, im Winter eine und im Sommer zwei Stunden nach UTC.
abruf 5 '{"last_ok_at":"2026-01-12T23:41:07.123Z"}'; doc eingang-alt "$NICHT, zuletzt am 13.01.2026 00:41 Uhr,"
abruf 5 '{"last_ok_at":"2026-07-12T09:41:07.123Z"}'; doc eingang-alt-sommer "$NICHT, zuletzt am 12.07.2026 11:41 Uhr,"
# Ohne Owner laufen keine Zeitpläne: Sie als fehlend zu melden wäre falsch.
umzug daily; version alpha.daily on; : > "$K/chat"; abruf 5; lauf install_kern; doc eingang-ohne-owner "${OK}pass Der Bot holt Nachrichten bei Telegram ab,"
# Gekoppelt, aber der Abgleich danach fiel aus: Das ist kein getrenntes Konto, und die Zeitpläne fehlen nur bis zum Abgleich.
echo 4711 > "$K/chat"; doc eingang-gekoppelt-ohne-abgleich "warn Dienst kern kennt dein Telegram-Konto noch nicht, Zeitpläne laufen noch nicht,${OK}pass Der Bot holt Nachrichten bei Telegram ab,"
sagt KD.eingang-gekoppelt-ohne-abgleich-hilft "'lifeagents update' erneut starten"
abruf ''; doc eingang-gekoppelt-ohne-abgleich-stumm "warn Dienst kern kennt dein Telegram-Konto noch nicht, Zeitpläne laufen noch nicht,$NICHT, bisher noch nie,"; abruf 5
echo datenbank > "$K/stoer"; doc eingang-ohne-datenbank "${OK}pass Der Bot holt Nachrichten bei Telegram ab,warn Dienst kern: Stand der Läufe nicht lesbar,"

# --- kern_watch: der Minuten-Lauf meldet einen Ausfall, je Ausfall einmal ---
# ticks <mal> [vorher] — der echte update_tick, je Lauf eine frische Shell; nur seine vier großen Schritte tun nichts. Den Wächter muss er selbst laden.
# hand-injected: BACKUP_AUTO_AT=2400, damit keine Sicherung fällig ist
ticks() {
  : > "$K/rufe"
  lauf "for _ in \$(seq $1); do ( update_tick ); done" 'unset -f kern_watch; for f in deploy_workflows update_runner; do . "$ROOT/provisioning/lib/$f.sh"; done
    UPDATE_TICK_STATE="$K/tick"; BACKUP_AUTO_AT=2400; _ur_step() { :; }; _pkg_dir() { printf %s "$ROOT/packages"; }
    lifeagents_version_marker() { echo v9.0.0 > "$K/VERSION"; printf %s "$K/VERSION"; }; '"${2:-}"
}
tw() { eq "KW.$1" "0|$2" "$rc|$(grep -c '^tg 4711 ⚠️ ' "$K/log")"; }   # tw <fall> <Zahl der Nachrichten im letzten Aufruf>
weg() { neu "$1"; umzug daily; lauf install_kern; echo gesundheit > "$K/stoer"; }   # gebraucht, eingespielt, antwortet nicht mehr
neu wacht-leer; lauf install_kern; echo gesundheit > "$K/stoer"; ticks 12; tw nicht-gebraucht 0
eq KW.nicht-gebraucht-still '' "$(cat "$K/out")"
weg wacht; ticks 9; tw neun-mal 0; ticks 1; tw zehn-mal 1
eq KW.warnt-einmal-im-protokoll 1 "$(grep -c 'antwortet seit 10 Minuten nicht' "$K/out")"
ticks 20; tw nur-einmal-je-ausfall 0; eq KW.danach-still "|$(yes curl | head -n20 | paste -sd,)" "$(cat "$K/out")|$(paste -sd, "$K/rufe")"
: > "$K/stoer"; ticks 1; tw gesund-still 0; echo gesundheit > "$K/stoer"; ticks 9; tw neuer-ausfall-zaehlt-neu 0; ticks 1; tw neuer-ausfall 1
weg wacht-sperre; ticks 8; : > "$K/sperre"; ticks 1 'flock() { return 1; }'; tw sperre 0; ticks 9; tw sperre-zaehlt-neu 0; ticks 1; tw sperre-danach 1
weg wacht-nachts; echo f > "$K/fenster"; ticks 12; tw fenster-zu 0; echo t > "$K/fenster"; ticks 3; tw fenster-offen 1
weg wacht-senden; echo senden >> "$K/stoer"; ticks 11; tw senden-scheitert 0; echo gesundheit > "$K/stoer"; ticks 3; tw senden-nachgeholt 1
# Ohne Datenbank nennt nur kern.env Konto und Sprache; mit ihr gilt sie, ein getrenntes Konto bekommt nichts.
neu wacht-datenbank; umzug daily; echo en > "$K/sprache"; lauf install_kern; printf '%s\n' gesundheit datenbank > "$K/stoer"; ticks 12 'date() { if [ "$*" = +%H ]; then echo 12; else command date "$@"; fi; }'; tw ohne-datenbank 1
eq KW.ohne-datenbank-sprache 1 "$(grep -c '^tg 4711 ⚠️ An important part' "$K/log")"
neu wacht-datenbank-nachts; umzug daily; lauf install_kern; printf '%s\n' gesundheit datenbank > "$K/stoer"; ticks 12 'date() { if [ "$*" = +%H ]; then echo 20; else command date "$@"; fi; }'
eq KW.ohne-datenbank-nachts-ohne-ton 1 "$(grep -c '^stumm-tg 4711 ⚠️ ' "$K/log")"
weg wacht-getrennt; : > "$K/chat"; ticks 12; tw getrennt 0
# Nicht speicherbar heißt nicht senden: Sonst käme die Nachricht jede Minute.
weg wacht-platte; ticks 9; ticks 3 'env_upsert() { [ "$2" != KERN_DOWN ]; }'; tw nicht-gemerkt 0
neu wacht-ohne-env; umzug daily; ticks 12; eq KW.ohne-kern-env '0||0' "$rc|$(cat "$K/out")|$(grep -c curl "$K/rufe")"
ke_neu wacht-eingang; umzug daily; version alpha.daily on; echo gesundheit > "$K/stoer"; ticks 10; tw ohne-env-meldet 1
# Im halb fertigen Rückweg fehlt kern.env mit Absicht. Das meldet rollback_minute mit dem richtigen Befehl, ein Neustart des Rechners hülfe nicht.
ke_neu wacht-rueckweg; umzug daily; version alpha.daily on; echo gesundheit > "$K/stoer"; mkdir -p "$K/state"; printf 'FROM_RELEASE=v9.0.0\nKEEP_DB=n8n_before_rollback\nAPPLIED=1\n' > "$K/state/rollback.pending"
ticks 12; tw halber-rueckweg-schweigt 0; rm "$K/state/rollback.pending"; ticks 10; tw nach-dem-rueckweg-meldet 1
ke_neu wacht-ungekoppelt; umzug daily; version alpha.daily on; echo gesundheit > "$K/stoer"; : > "$K/chat"; ticks 12; tw ungekoppelt-schweigt 0; eq KW.ungekoppelt-ganz-still '' "$(cat "$K/out")"
for s in de en ko; do
  weg "wacht-$s"; echo "$s" > "$K/sprache"; ticks 10; tw "text ($s)" 1
  eq "KW.text-fertig ($s)" "$(jq -r '."core.heartbeat.alert.kern.compose" | split("{help_url}")[0]' "$ROOT/packages/core/locales/$s.json")" "$(sed -n 's/^tg 4711 \(.*\)https:.*/\1/p' "$K/log")"
  if grep -qiE '\{|kern|null' <<<"$(sed 's/https:.*//' "$K/log")"; then fail "KW.text-ohne-fachwort ($s)" "$(cat "$K/log")"; else pass "KW.text-ohne-fachwort ($s)"; fi
done
eq KW.link-fuehrt-zum-neustart 1 "$(grep -c '/update-hilfe.html#teil-ausgefallen$' "$K/log")"

# --- lifeagents runs ---
ID=00000000-0000-4000-8000-000000000001
LAUF="\"run_id\":\"$ID\",\"kind\":\"agent\",\"name\":\"alpha\",\"state\":\"failed\",\"error_code\":\"timeout\",\"started_at\":\"2026-01-02T03:04:05+01:00\",\"ms\":1540,\"parent_run_id\":null"
neu runs; echo "{\"ok\":true,\"runs\":[{$LAUF}]}" > "$K/runs.json"; lauf 'runs_cli --errors -n 50'
eq KR.liste "$ID  2026-01-02 03:04  agent  alpha                         gescheitert  1.5 s      timeout" "$(sed 1d "$K/out")"
eq KR.kopf "Kennung                               Beginn            Art    Name                          Stand        Dauer      Fehler" "$(head -n1 "$K/out")"
eq KR.liste-frage '{"limit":50,"errors":true}' "$(cat "$K/runs.p")"
# Jeder Zustand aus dem CHECK der Tabelle hat ein deutsches Wort.
for s in running:läuft waiting:wartet done:fertig failed:gescheitert expired:abgelaufen; do
  echo "{\"ok\":true,\"runs\":[{$LAUF}]}" | sed "s/\"failed\"/\"${s%:*}\"/" > "$K/runs.json"; lauf 'runs_cli -n 200'
  eq "KR.zustand (${s%:*})" "${s#*:}" "$(awk 'NR == 2 {print $6}' "$K/out")"
done
eq KR.anzahl-ohne-errors '{"limit":200,"errors":false}' "$(cat "$K/runs.p")"
lauf 'runs_cli --json'; eq KR.json "$(cat "$K/runs.json")" "$(cat "$K/out")"
eq KR.standard '{"limit":20,"errors":false}' "$(cat "$K/runs.p")"
printf '{"ok":true,"run":{%s,"task":"Hallo\\u001b[2J\\u009b2J","output":null},"steps":[{"seq":1,"kind":"tool","name":"lesen","ok":false,"code":"kaputt","ms":240,"input_tokens":null,"output_tokens":null,"content":{"a":1}}]}\n' "$LAUF" > "$K/runs.json"
lauf "runs_cli $ID --content"; eq KR.ein-lauf-frage "{\"run_id\":\"$ID\",\"content\":true}" "$(cat "$K/runs.p")"
for s in 'Auftrag: Hallo[2J2J' 'lesen                         gescheitert  0.2 s' '{"a":1}'; do sagt "KR.ein-lauf ($s)" "$s"; done
echo '{"ok":false,"error":"unknown_run"}' > "$K/runs.json"; lauf "runs_cli $ID"; eq KR.unbekannt 1 "$rc"; sagt KR.unbekannt-sagt-es 'Diesen Lauf gibt es nicht.'
for s in "\"x' OR 1=1\"" '-n 0' '-n 201' -n --content --falsch; do rm -f "$K/runs.p"; lauf "runs_cli $s"; eq "KR.abgelehnt ($s)" '1|' "$rc|$(cat "$K/runs.p" 2>/dev/null)"; done

exit "$fails"
