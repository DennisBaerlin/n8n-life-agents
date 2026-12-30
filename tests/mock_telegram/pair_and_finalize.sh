#!/usr/bin/env bash
# pair_and_finalize.sh — Koppeln des Owners im Docker-Verbund (Schritt des Einrichtungs-Assistenten) und der Abschluss danach,
# gegen den Telegram-Mock (start_in_pod.sh: 127.0.0.1:8089 im Namensraum des Verbunds, Log im <logordner>). Laeuft auf dem
# Rechner (genericity.yml), fasst nur den Verbund <projekt> an. Vorbedingung: Installation mit Token fertig, Mock laeuft.
# Echter Weg: `lifeagents household pair-owner --machine arm|status|finalize` (wie provisioning/wizard/server.js) und ein
# Telegram-Update `/start <Code>`, das der Dienst kern wie jede Nachricht per getUpdates abholt. Nur der Bot (api.telegram.org) ist der Mock.
# Aufruf: bash tests/mock_telegram/pair_and_finalize.sh <projekt> <logordner>   Exit 0 = gekoppelt, Abschluss ok, Begruessung im Mock.
set -euo pipefail
P="${1:?projekt}"
m="$P-master"
CHAT=770000001
TG_LOG="${2:?logordner (wie bei start_in_pod.sh)}/mock_telegram.jsonl"
q() { docker exec "$P-postgres" psql -U postgres -d n8n -tAc "$1" | tr -d '[:space:]'; }
# hand-injected: LIFEAGENTS_TELEGRAM_API zeigt auf den Mock (im Wizard erbt die CLI die Variable aus der Umgebung des master, die compose.yml nicht setzt)
pair() { docker exec -e LIFEAGENTS_TELEGRAM_API=http://127.0.0.1:8089 "$m" lifeagents household pair-owner --machine "$1"; }

arm="$(pair arm)"; printf '%s\n' "$arm" | sed -E 's/start=[A-Za-z0-9_-]+/start=<code>/'
[ "$(jq -r .ok <<<"$arm")" = true ] || { echo "FAIL arm"; exit 1; }
code="$(jq -r .link <<<"$arm" | sed -E 's/.*start=//')"
[ "$(pair status | jq -r .connected)" = false ] || { echo "FAIL schon gekoppelt vor dem Code"; exit 1; }

# Kennung = Uhrzeit: Der Dienst nimmt nur steigende, und spaetere Schritte schicken weitere.
jq -nc --arg t "/start $code" --argjson d "$(date +%s)" --argjson c "$CHAT" \
  '{update_id:$d, message:{message_id:1, from:{id:$c, is_bot:false, first_name:"Ci", language_code:"de"}, chat:{id:$c, type:"private"}, date:$d, text:$t, entities:[{offset:0, length:6, type:"bot_command"}]}}' \
  | docker exec -i "$m" curl -fsS -X POST --data-binary @- http://127.0.0.1:8089/__push >/dev/null || { echo "FAIL die Attrappe nimmt das Update nicht an"; exit 1; }
ok=''
for _ in $(seq 1 30); do [ "$(pair status | jq -r .connected)" = true ] && { ok=1; break; }; sleep 3; done
[ -n "$ok" ] || { echo "FAIL Kopplung ueber den Eingang kam nicht an"; docker exec "$m" curl -s http://127.0.0.1:8095/health || true; tail -n 30 "$TG_LOG"; exit 1; }

# Der Abschluss nach dem Koppeln: Einstellungen mit der echten chat_id, Menues, Begruessung.
fin="$(pair finalize)"; echo "$fin"
[ "$(jq -r .ok <<<"$fin")" = true ] || { echo "FAIL Abschluss"; exit 1; }
[ "$(jq -r .welcome_sent <<<"$fin")" = true ] || { echo "FAIL Begruessung nicht gesendet"; exit 1; }
grep -q "\"chat_id\":$CHAT" <<<"$(grep -h '"method":"sendMessage"' "$TG_LOG")" \
  || { echo "FAIL Begruessung kam nicht im Mock an"; exit 1; }
docker exec "$m" grep -qx "OWNER_CHAT_ID=$CHAT" /kern/kern.env || { echo "FAIL der Dienst kern kennt den Owner nicht"; exit 1; }
# Zweite Meinung: Mit KERN_APP "on" (compose.yml dieses Verbunds) steht n8n, dann muss der Dienst selbst laufen und Zeitplaene freigegeben haben, das
# tut er erst mit Owner. Sonst die Datenbank: kein Telegram-Knoten traegt mehr die Platzhalter-chat_id 0, die echte steht drin, alles veroeffentlicht.
if docker exec "$m" sh -c 'grep -q "^      KERN_APP: \"on\"$" "$LA_COMPOSE_FILE"'; then
  h=''; ok=''
  for _ in $(seq 1 30); do
    h="$(docker exec "$m" curl -fsS --max-time 3 http://127.0.0.1:8095/health 2>/dev/null || true)"
    [ "$(jq -r '.ok and .problems == 0 and (.cron_keys | length) > 0' <<<"$h" 2>/dev/null || true)" = true ] && { ok=1; break; }
    sleep 2
  done
  [ -n "$ok" ] || { echo "FAIL der Dienst kern laeuft nach dem Koppeln nicht mit seinen Zeitplaenen: ${h:-keine Antwort}"; exit 1; }
else
  tg() { q "SELECT count(*) FROM public.workflow_entity w, jsonb_array_elements(w.nodes::jsonb) n WHERE n->>'type'='n8n-nodes-base.telegram' AND n->'parameters'->>'chatId'='$1'"; }
  [ "$(tg 0)" = 0 ] || { echo "FAIL Telegram-Knoten mit chat_id 0"; exit 1; }
  [ "$(tg "$CHAT")" -gt 0 ] || { echo "FAIL keine Telegram-Knoten mit der echten chat_id"; exit 1; }
  [ "$(q "SELECT count(*) FROM public.workflow_entity WHERE \"activeVersionId\" IS NULL")" = 0 ] || { echo "FAIL unveroeffentlichte Workflows"; exit 1; }
fi
docker exec "$m" bash /opt/lifeagents/provisioning/doctor.sh
