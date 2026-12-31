# update_step_cases.sh — US: Pflicht-Zwischenversion geht von selbst (provisioning/lib/update_step.sh und die Sperre in lib/apply_schema.sh).
# Eingebunden von cases.sh (nutzt $W, $ROOT, eq, pass, fail).
# real-path-test: tests/db/core/test_fn_update_requests.sql (Abschnitt 21: dieselbe Folge der Anweisungen an der echten Tabelle)
# Echt laufen das main von provision.sh bis hinter die Sperre und der Anstoss als eigener Prozess. Ersetzt sind nur docker, curl und die
# installierte CLI (PATH). Die Datenbank ist SQLite in node: Tabelle, CHECKs und der Index "ein offener Auftrag" wie in
# packages/core/db/core.update_requests_init.sql, damit ein Abschluss ohne Uebernahme und ein zweiter offener Auftrag auch hier scheitern.
# Verstanden werden einfache SELECT/INSERT/UPDATE samt ON CONFLICT und RETURNING, psql-Variablen, Casts und die benutzten core.fn_*.
# Wann die Datenbank entstand, steht in pg_database.entstanden statt in pg_stat_file; us_db legt sie neu an.
# SQLite kennt keinen Tabellen-Alias in RETURNING. Unbekanntes landet in $US/unverstanden und faellt in US.attrappe-versteht-alles auf.
# Merkdatei: KEY=VALUE, NEXT_TRY und UNTIL als Unix-Sekunden. Die Zeitgrenze der CLI kommt aus UPDATE_RUN_TIMEOUT_S und UPDATE_STEP_KILL_S.
# shellcheck shell=bash disable=SC2016,SC2034,SC2329,SC1111  # Kind-Skripte und SQL stehen in einfachen Quotes
US_B="$W/usbin"; mkdir -p "$US_B"
cat > "$US_B/psql.mjs" <<'STUB'
import { DatabaseSync } from 'node:sqlite';
import { appendFileSync, existsSync, readFileSync } from 'node:fs';
const S = process.env.US, args = process.argv.slice(2), vars = {}, texts = [];
const file = (n) => (existsSync(`${S}/${n}`) ? readFileSync(`${S}/${n}`, 'utf8').trim() : '');
let stdin = false, quiet = false;
for (let i = 0; i < args.length; i++) {
  const a = args[i];
  if (a === '-v') { const s = args[++i], k = s.indexOf('='); vars[s.slice(0, k)] = s.slice(k + 1); }
  else if (a === '-d' || a === '-U' || a === '-h') i++;
  else if (a === '-f') { i++; stdin = true; }
  else if (a === '-q') quiet = true;
  else if (/^-[A-Za-z]*c$/.test(a)) texts.push(args[++i]);
}
if (stdin || !texts.length) texts.push(readFileSync(0, 'utf8'));
const lit = (v) => `'${v.replaceAll("'", "''")}'`;
const text = texts.join(';\n')
  .replace(/:'([A-Za-z_]\w*)'/g, (m, k) => (k in vars ? lit(vars[k]) : m))
  .replace(/:"([A-Za-z_]\w*)"/g, (m, k) => (k in vars ? vars[k] : m))
  .replace(/(?<![:\w]):([A-Za-z_]\w*)/g, (m, k) => (k in vars ? vars[k] : m));
const flat = text.replace(/\s+/g, ' ').trim();
appendFileSync(`${S}/sql`, flat + '\n');
const mute = file('stumm');
if (mute && new RegExp(mute, 'i').test(flat)) { console.error('psql: error: connection to server failed'); process.exit(2); }
if (/baseline-missing/.test(text)) {
  const b = file('grundstand'); if (b === 'FEHLER') process.exit(3);
  console.log(`baseline-missing: ${b}`); process.exit(0);
}
if (/telegram_user_id/.test(text)) { console.log('4711'); process.exit(0); }
if (/'language'/.test(text)) { console.log('de'); process.exit(0); }

const db = new DatabaseSync(`${S}/db.main`);
db.exec(`ATTACH '${S}/db.core' AS core`);
db.exec(`CREATE TABLE IF NOT EXISTS pg_database (oid INTEGER, datname TEXT, entstanden REAL NOT NULL DEFAULT (unixepoch('subsec')));
  CREATE TABLE IF NOT EXISTS core.package_registry (package TEXT);
  CREATE TABLE IF NOT EXISTS core.lebenszeichen (signal TEXT, status TEXT, busy_s INTEGER);
  CREATE TABLE IF NOT EXISTS core.update_requests (
    id INTEGER PRIMARY KEY AUTOINCREMENT, kind TEXT NOT NULL DEFAULT 'update' CHECK (kind IN ('update','retry')),
    tag TEXT NOT NULL CHECK (tag GLOB 'v[0-9]*.[0-9]*.[0-9]*' AND tag NOT GLOB '*[^v0-9.]*'),
    requested_by TEXT, requested_at REAL NOT NULL DEFAULT (unixepoch('subsec')), claimed_at INTEGER, from_version TEXT, finished_at INTEGER,
    outcome TEXT CHECK (outcome IN ('succeeded','partial','held','failed','interrupted','already_current','superseded')),
    stage TEXT, reason_code TEXT, changed INTEGER, detail TEXT CHECK (detail IS NULL OR length(detail) <= 500),
    report_state TEXT CHECK (report_state IS NULL OR report_state IN ('due','sent')), report_params TEXT,
    CHECK ((finished_at IS NULL) = (outcome IS NULL)), CHECK (finished_at IS NULL OR claimed_at IS NOT NULL));
  CREATE UNIQUE INDEX IF NOT EXISTS core.update_requests_one_open ON update_requests ((TRUE)) WHERE finished_at IS NULL;`);
const now = () => Math.floor(Date.now() / 1000), one = (q, ...p) => db.prepare(q).get(...p), all = (q, ...p) => db.prepare(q).all(...p);
const code = (v) => (/^[a-z][a-z0-9_]{0,39}$/.test(v ?? '') ? v : null);
const fns = {
  core_fn_in_reminder_window: () => 't',
  core_fn_heartbeat_record: (p) => { p = JSON.parse(p); db.prepare('INSERT INTO core.lebenszeichen VALUES (?,?,?)').run(p.signal, p.status, p.busy_s ?? null); return '{"ok":true}'; },
  core_fn_update_request_claim: (p) => {
    p = JSON.parse(p); const due = p.report === true ? 'due' : null;
    const recovered = all(`UPDATE core.update_requests SET finished_at = ?, report_state = ?,
      outcome = CASE WHEN tag = ? AND from_version IS NOT tag THEN 'succeeded' ELSE 'interrupted' END
      WHERE claimed_at IS NOT NULL AND finished_at IS NULL RETURNING id, tag, kind, outcome`, now(), due, p.installed ?? null);
    const claimed = one(`UPDATE core.update_requests SET claimed_at = ?, from_version = ? WHERE claimed_at IS NULL AND finished_at IS NULL
      RETURNING id, tag, kind, from_version`, now(), p.installed ?? null) ?? null;
    return JSON.stringify({ recovered, claimed });
  },
  core_fn_update_request_finish: (p) => {
    p = JSON.parse(p); const rep = p.report && typeof p.report === 'object';
    const r = one(`UPDATE core.update_requests SET finished_at = ?, outcome = ?, stage = ?, reason_code = ?, changed = ?, detail = ?,
      report_state = ?, report_params = ? WHERE id = ? AND claimed_at IS NOT NULL AND finished_at IS NULL RETURNING id`,
      now(), p.outcome, code(p.stage), code(p.reason_code), p.changed === true ? 1 : p.changed === false ? 0 : null,
      (p.detail ?? '').trim().slice(0, 500) || null, rep ? 'due' : null, rep ? JSON.stringify(p.report) : null, Number(p.id));
    return JSON.stringify(r ? { ok: true, id: r.id, outcome: p.outcome } : { ok: false, reason: 'not_open' });
  },
  core_fn_update_report_due: () => JSON.stringify(all(`SELECT id, report_params FROM core.update_requests WHERE report_state = 'due'`)
    .map((r) => ({ id: r.id, params: JSON.parse(r.report_params ?? '{}') }))),
  core_fn_update_report_sent: (p) => { db.prepare(`UPDATE core.update_requests SET report_state = 'sent' WHERE id = ? AND report_state = 'due'`).run(Number(JSON.parse(p).id)); return '{"ok":true}'; },
  core_fn_update_report: (p) => {
    const r = one('SELECT id, tag, outcome, detail FROM core.update_requests WHERE id = ?', Number(JSON.parse(p).request_id)) ?? {};
    return JSON.stringify({ text: `Bericht ${r.id} ${r.tag} ${r.outcome} ${r.detail ?? ''}`, keyboard: [], class: 'unchanged' });
  },
};
for (const [n, f] of Object.entries(fns)) db.function(n, f);
db.function('now', now); db.function('current_database', () => 'n8n');
db.function('jsonb_build_object', { varargs: true }, (...a) => { const o = {}; for (let i = 0; i < a.length; i += 2) o[a[i]] = a[i + 1]; return JSON.stringify(o); });
const unit = { second: 1, minute: 60, hour: 3600, day: 86400 };
const known = (s) => s.replace(/::\w+(\[\])?/g, '').replace(/\bFOR UPDATE( SKIP LOCKED| NOWAIT)?/gi, '').replace(/\bcore\.(fn_\w+)/g, 'core_$1')
  .replace(/\(SELECT \(pg_stat_file\('base\/' \|\| oid \|\| '\/PG_VERSION'\)\)\.modification\s+FROM pg_database WHERE datname = current_database\(\)\)/, "(SELECT entstanden FROM pg_database WHERE datname = 'n8n')").replace(/\bpg_catalog\./g, '').replace(/interval '(\d+) (second|minute|hour|day)s?'/gi, (m, n, u) => String(n * unit[u.toLowerCase()]))
  .replace(/extract\s*\(\s*epoch from ([^()]*(?:\(\))?)\)/gi, '($1)');
const split = known(text).match(/(?:'(?:[^']|'')*'|--[^\n]*|[^;'])+/g) ?? [];
for (const raw of split) {
  const s = raw.replace(/^\s*--[^\n]*\n/gm, '').trim();
  if (!s || /^(SET|RESET)\b/i.test(s) || /pg_terminate_backend/.test(s)) continue;
  try {
    const st = db.prepare(s), cols = st.columns().map((c) => c.name);
    // Ohne -q druckt psql nach jedem Schreiben noch „UPDATE 1“: Wer die Nummer liest, bekaeme zwei Zeilen.
    const tag = (n) => { const w = /^(INSERT|UPDATE|DELETE)\b/i.exec(s); if (w && !quiet) console.log(`${w[1].toUpperCase()} ${/^i/i.test(w[1]) ? '0 ' : ''}${n}`); };
    if (!cols.length) { tag(st.run().changes); continue; }
    // psql druckt Wahrheitswerte als t/f, SQLite liefert 0/1: erkannt am Ausdruck, denn so heisst dort die Spalte.
    const bool = cols.map((c) => !/^(count|sum|max|min|CASE)\b/i.test(c) && /[=<>]|\b(IS|IN|EXISTS|AND|OR|NOT)\b/i.test(c.replace(/'[^']*'/g, '')));
    const rows = st.all();
    for (const r of rows) console.log(cols.map((c, i) => (r[c] === null ? '' : bool[i] ? (r[c] ? 't' : 'f') : String(r[c]))).join('|'));
    tag(rows.length);
  } catch (e) {
    if (!/constraint failed/i.test(e.message)) appendFileSync(`${S}/unverstanden`, `${e.message}: ${s}\n`);
    console.error(`ERROR: ${e.message}`); process.exit(3);
  }
}
STUB
cat > "$US_B/docker" <<'STUB'
#!/usr/bin/env bash
last="${*: -1}"
[ ! -e "$US/docker-haengt" ] || exec sleep 25
case "$1 ${2:-}" in
  "exec "*)
    while [ "$#" -gt 0 ] && [ "$1" != psql ] && [ "$1" != pg_isready ]; do shift; done
    case "${1:-}" in psql) shift; exec node --no-warnings "$US_B/psql.mjs" "$@" ;; pg_isready) exit 0 ;; esac ;;
  "inspect -f"|"image inspect")
    case "$* " in
      *Config.Env*) printf 'PATH=/usr/bin\nRELEASE_TAG=%s\n' "$(cat "$US/abbild")"; exit 0 ;;
      *State.Running*State.Restarting*) echo 'true false'; exit 0 ;;
      *State.Running*) case "$last" in *-swap*) echo false ;; *) echo true ;; esac; exit 0 ;;
      *Config.Image*|*.Id*) echo 'reg.example/x@sha256:aaaa'; exit 0 ;;
    esac ;;
  "compose "*) case " $* " in *' config '*) echo '{"services":{}}' ;; *) echo "$*" >> "$US/dienste" ;; esac; exit 0 ;;
  "ps "*) exit 0 ;;
esac
echo "docker: $*" >> "$US/unverstanden"; exit 9
STUB
# $US/github = <http-code> [<neueste version>], 000 = kein Netz, limit = Abfragelimit. $US/tg-aus = Telegram nicht erreichbar.
cat > "$US_B/curl" <<'STUB'
#!/usr/bin/env bash
out='' hdr='' text='' cfg='' url=''
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o) out="$2"; shift 2 ;; -D) hdr="$2"; shift 2 ;; -K) cfg="$(cat)"; shift 2 ;;
    --data-urlencode) case "$2" in text=*) text="${2#text=}" ;; esac; shift 2 ;;
    http*) url="$1"; shift ;; *) shift ;;
  esac
done
case "$cfg$url" in
  *sendMessage*) [ ! -e "$US/tg-aus" ] || exit 7; printf '%s\n' "${text//$'\n'/ }" >> "$US/tg" ;;
  */releases/latest*)
    echo x >> "$US/github.fragen"; read -r code tag < "$US/github"; : > "${hdr:-/dev/null}"
    case "$code" in
      000) printf 000; exit 6 ;;
      limit) printf 'x-ratelimit-remaining: 0\n' > "${hdr:-/dev/null}"; printf 403 ;;
      *) printf '{"tag_name":"%s"}' "$tag" > "${out:-/dev/null}"; printf '%s' "$code" ;;
    esac ;;
  *) printf '{}' > "${out:-/dev/null}"; printf 200 ;;
esac
STUB
# Je Aufruf eine Zeile in $US/cli: <argumente>|<auftrags-nummer>|<sperre>|<ergebnis-datei>|<auftraege>|<TRIES>|<REQ>|<lebenszeichen>.
# $US/plan: je Aufruf eine Zeile, die letzte gilt weiter: uebergabe | wechsel (Wechsel laeuft schon, Ergebnis fehlt) | <grund> [<exit>] | haengt.
cat > "$US_B/lifeagents" <<'STUB'
#!/usr/bin/env bash
feld() { sed -n "s/^$1=//p" "$UPDATE_STEP_STATE"; }
frage() { node --no-warnings "$US_B/psql.mjs" -q -c "$1" | tr '\n' ' ' | sed 's/ $//'; }
if [ "${LIFEAGENTS_UPDATE_LOCK_HELD:-}" = 1 ] && ! flock -n "$LIFEAGENTS_UPDATE_LOCK" true; then s=gehalten; else s=frei; fi
printf '%s|%s|%s|%s|%s|%s|%s|%s\n' "$*" "${LIFEAGENTS_UPDATE_REQUEST_ID:-ohne}" "$s" "${LIFEAGENTS_RESULT_FILE:+da}" \
  "$(frage 'SELECT id, tag FROM core.update_requests WHERE finished_at IS NULL AND claimed_at IS NULL')" "$(feld TRIES)" "$(feld REQ)" \
  "$(frage 'SELECT signal, status FROM core.lebenszeichen ORDER BY rowid DESC LIMIT 1')" >> "$US/cli"
n="$(wc -l < "$US/cli")"; p="$(sed -n "${n}p" "$US/plan")"; [ -n "$p" ] || p="$(tail -n1 "$US/plan")"; set -- $p
erg() { printf '%s\n' "$@" >> "${LIFEAGENTS_RESULT_FILE:-/dev/null}"; }
case "$1" in
  uebergabe) erg status=handoff; exit 0 ;;
  wechsel) echo PHASE=handoff > "$US/swap/state"; exit 1 ;;
  haengt) trap '' TERM; echo "$$" > "$US/haenger"; exec sleep 25 ;;
  *) erg status=failed stage=download "reason_code=$1" changed=false; echo "Laden fehlgeschlagen ($1)" >&2; exit "${2:-1}" ;;
esac
STUB
# $US/voll = Muster der Ziele, fuer die kein Platz mehr ist.
cat > "$US_B/mktemp" <<'STUB'
#!/usr/bin/env bash
if [ -s "$US/voll" ] && grep -q -f "$US/voll" <<<"$* "; then echo 'mktemp: No space left on device' >&2; exit 1; fi
PATH="${PATH#*:}" exec mktemp "$@"
STUB
chmod +x "$US_B/docker" "$US_B/curl" "$US_B/lifeagents" "$US_B/mktemp"

US_T="$W/ustree"; mkdir -p "$US_T/provisioning"
for f in lib templates compose keys; do [ -e "$ROOT/provisioning/$f" ] && ln -s "$ROOT/provisioning/$f" "$US_T/provisioning/$f"; done
ln -s "$ROOT/packages" "$US_T/packages"
sed '$d' "$ROOT/provisioning/provision.sh" > "$US_T/provisioning/provision.main.sh"
# release_tag_resolve ist der erste Aufruf hinter der Sperre: Wer ihn erreicht, haette den Umbau begonnen.
cat > "$US_B/sperre.sh" <<'STUB'
. "$US_T/provisioning/provision.main.sh"
LA_STEP_RELEASES="$US_LISTE"
release_tag_resolve() { : > "$US/durch"; exit 0; }
if [ -n "${US_OHNE_RB:-}" ]; then rollback_guard() { :; }; fi
main "$@"
STUB
US_NR=0 US_LISTE1='v0.66.1:v0.66.0-rc.1' US_LISTE2='v0.66.1:v0.66.0-rc.1 v0.67.0:v0.67.0-rc.1'
us_neu() {   # us_neu <VERSION> [ziel] [liste] — frische Installation, GitHub nennt <ziel> als neueste Version
  US_NR=$((US_NR + 1)); US="$W/us/$US_NR" US_ZIEL="${2:-v0.67.0}" US_LISTE="${3:-$US_LISTE1}"
  mkdir -p "$US"/{state,swap,lib/provisioning/compose,etc,kern,log,tmp}
  echo "$1" > "$US/lib/VERSION"; echo "$US_ZIEL" > "$US/abbild"; echo "200 $US_ZIEL" > "$US/github"; echo uebergabe > "$US/plan"
  echo 'services: {}' | tee "$US/compose.yml" > "$US/lib/provisioning/compose/compose.yml"
  printf 'TELEGRAM_BOT_TOKEN=test-bot\nHOUSEHOLD_TIMEZONE=Europe/Berlin\n' > "$US/etc/core.env"; echo A=1 > "$US/kern/kern.env"; echo "A='1'" > "$US/antworten"
  touch "$US/tg" "$US/cli" "$US/unverstanden" "$US/dienste" "$US/sql"
  us_sql "INSERT INTO pg_database (oid, datname) VALUES (16384, 'n8n'), (5, 'postgres'); INSERT INTO core.package_registry VALUES ('core'), ('finance')"
}
us_env() {
  env -i PATH="$US_B:$PATH" HOME="${HOME:-/root}" TMPDIR="$US/tmp" LANG=C.UTF-8 LC_ALL=C.UTF-8 GUM_DISABLE=1 US="$US" US_B="$US_B" US_T="$US_T" US_LISTE="$US_LISTE" \
    LIFEAGENTS_RUNTIME=compose LA_PROJECT=la-x LA_MASTER_IMAGE=reg.example/master@sha256:aaaa LA_COMPOSE_FILE="$US/compose.yml" LA_KERN_DIR="$US/kern" \
    LIFEAGENTS_DIR="$US/etc" LIFEAGENTS_LIB="$US/lib" LIFEAGENTS_UPDATE_LOCK="$US/sperre" N8N_ENV_FILE="$US/etc/n8n.env" UPGRADE_STATE_DIR="$US/state" \
    SWAP_DIR="$US/swap" UP_STATE="$US/state/update-progress.state" UPDATE_STEP_STATE="$US/state/update-step.state" UPDATE_LOG_DIR="$US/log" \
    UPDATE_TICK_STATE="$US/state/tick" UPDATE_TICK_PAUSE_FILE="$US/pause" UPDATE_RUN_TIMEOUT_S=30 UPDATE_STEP_KILL_S=1 "$@"
}
us_sql() { US="$US" node --no-warnings "$US_B/psql.mjs" -q -c "$1" 2>> "$US/sql.err"; }
us_feld() { sed -n "s/^$1=//p" "$US/state/update-step.state" 2>/dev/null; }
us_setz() { local kv; for kv in "$@"; do sed -i "s/^${kv%%=*}=.*/$kv/" "$US/state/update-step.state" 2>/dev/null || true; done; }
us_merk() {   # us_merk [KEY=wert …] — Merkdatei, wie sie nach dem Parken von Auftrag 1 liegt
  printf 'FROM=%s\nSTEP=v0.66.1\nTARGET=%s\nREQ=1\nDB_OID=16384\nTRIES=0\nNEXT_TRY=0\nUNTIL=%s\nSTATE=waiting\nTOLD=1\n' \
    "$(cat "$US/lib/VERSION")" "$US_ZIEL" "$(( $(date +%s) + 80000 ))" > "$US/state/update-step.state"; us_setz "$@"
}
us_tippen() { us_sql "INSERT INTO core.update_requests (tag) VALUES ('${1:-$US_ZIEL}') RETURNING id"; }
us_geparkt() { us_neu v0.65.0; us_tippen > /dev/null; us_sql "UPDATE core.update_requests SET claimed_at = 1, finished_at = 1, outcome = 'superseded'"; us_merk "$@"; }
us_auftraege() {
  us_sql "SELECT id || ':' || CASE WHEN finished_at IS NULL AND claimed_at IS NULL THEN 'offen' WHEN finished_at IS NULL THEN 'laeuft'
    WHEN outcome = 'superseded' AND report_state IS NULL THEN 'geparkt' WHEN report_state IS NULL THEN outcome || '-stumm' ELSE outcome END AS a FROM core.update_requests ORDER BY id" | tr '\n' ' ' | sed 's/ $//'
}
us_cli() { wc -l < "$US/cli" | tr -d ' '; }
us_lage() { printf '%s, %s, CLI %s, %s' "$(us_feld STATE)" "$(us_feld TRIES)" "$(us_cli)" "$(us_auftraege)"; }   # <STATE>, <TRIES>, CLI <aufrufe>, <auftraege>
us_bescheid() {   # Zahl der Ankuendigungen <ziel> <schritt> in $US/tg
  local t; t="$(jq -r '.["core.update.step.auto"] // "FEHLT" | gsub("\n"; " ") | split("{help_url}")[0]' "$ROOT/packages/core/locales/de.json")"
  t="${t//"{tag}"/"$1"}"; grep -cF -- "${t//"{step}"/"$2"}" "$US/tg" || true
}
# us_sperre <wer>[:<auftrag>] [ziel] -> durch | geparkt <schritt> | halt <schritt> | db | sonst die letzte Zeile. <wer>: chat (Nummer in der Umgebung),
#   wechsel (Nummer nur im master-Wechsel), terminal, terminal-wechsel, rueckweg: Sperre geerbt; antworten: geerbt und --unattended;
#   wizard: --unattended, eigene Sperre; direkt: eigene Sperre. Danach wie der alte Runner: Er schliesst seinen Auftrag als gescheitert ab.
us_sperre() {
  local wer="${1%%:*}" id='' ziel="${2:-$US_ZIEL}" rc=0 s e=() a=(); case "$1" in *:*) id="${1#*:}" ;; esac
  rm -f "$US/durch" "$US/erg"; : > "$US/erg"; echo "$ziel" > "$US/abbild"
  [ -z "$id" ] || us_sql "UPDATE core.update_requests SET claimed_at = 1 WHERE id = $id AND claimed_at IS NULL"
  case "$wer" in
    chat) e=(LIFEAGENTS_UPDATE_REQUEST_ID="$id" LIFEAGENTS_UPDATE_REQUESTED=1 LIFEAGENTS_RESULT_FILE="$US/erg") ;;
    wechsel|rueckweg) e=(LIFEAGENTS_UPDATE_REQUESTED=1 LIFEAGENTS_RESULT_FILE="$US/erg") ;;
    terminal-wechsel) e=(LIFEAGENTS_UPDATE_REQUESTED=0 LIFEAGENTS_RESULT_FILE="$US/erg") ;;
    antworten|wizard) a=(--unattended "$US/antworten") ;;
  esac
  case "$wer" in wizard|direkt) ;; *) e+=(LIFEAGENTS_UPDATE_LOCK_HELD=1) ;; esac
  case "$wer" in *wechsel|rueckweg) printf 'PHASE=applying\nMODE=%s\nTAG=%s\nREQUEST_ID=%s\nFROM=a\nTO=b\n' "$([ "$wer" = rueckweg ] && echo rollback)" "$ziel" "$id" > "$US/swap/state" ;; esac
  us_env RELEASE_TAG="$ziel" US_OHNE_RB="${US_OHNE_RB:-}" "${e[@]}" bash "$US_B/sperre.sh" "${a[@]}" > "$US/aus" 2>&1 < /dev/null || rc=$?
  rm -f "$US/swap/state"
  s="$(sed -nE 's/.*docker exec -it la-x-master lifeagents update --version ([^“ ]+)“.*/\1/p' "$US/aus" | tail -n1)"
  if [ -e "$US/durch" ]; then echo durch
  elif [ -n "$s" ]; then echo "halt $s"
  elif grep -q 'nicht geantwortet' "$US/aus"; then echo db
  elif [ "$rc" = 0 ] && [ "$(us_feld STATE)" = waiting ] && ! grep -q '^status=failed' "$US/erg"; then echo "geparkt $(us_feld STEP)"
  else echo "Exit $rc: $(tail -c 200 "$US/aus" | tr '\n' ' ')"; fi
  [ -z "$id" ] || us_sql "SELECT core.fn_update_request_finish('{\"id\":$id,\"outcome\":\"failed\",\"report\":{}}'::jsonb)" > /dev/null
}
us_anstoss() {   # ein Durchlauf der Schleife vor dem Tick; Exit in $US/rc
  local rc=0; us_env RELEASE_TAG="$(cat "$US/abbild")" "$@" timeout 60 bash "$ROOT/provisioning/lib/update_step.sh" > "$US/anstoss.log" 2>&1 < /dev/null || rc=$?; echo "$rc" > "$US/rc"
}
us_spaeter() { us_setz NEXT_TRY=1; us_anstoss; }   # die Wartezeit ist um
us_runner() {   # us_runner <chat|wechsel> [ziel] — der Minuten-Lauf nimmt den offenen Auftrag und startet das Update; Ausgabe wie us_sperre
  local id; id="$(us_sql "SELECT core.fn_update_request_claim('{\"report\":true}'::jsonb)" | jq -r '.claimed.id // empty')"
  if [ -n "$id" ]; then us_sperre "$1:$id" "${2:-$US_ZIEL}"; else echo 'kein Auftrag'; fi
}
us_db() { us_sql "UPDATE pg_database SET oid = $1, entstanden = unixepoch('subsec') WHERE datname = 'n8n'"; }   # so sieht es nach einem Rueckweg aus
us_stand() { cat "$US/state/update-step.state" 2>/dev/null; us_auftraege; cat "$US/cli" "$US/tg"; }
us_ruht() {   # us_ruht <fall> [VAR=wert …] — der Anstoss endet mit 0 und hat nichts angefasst
  local fall="$1" vor; shift; vor="$(us_stand)"; us_anstoss "$@"
  if [ "$(cat "$US/rc")" != 0 ]; then fail "$fall" "Exit $(cat "$US/rc"): $(tail -n1 "$US/anstoss.log")"; elif [ "$vor" = "$(us_stand)" ]; then pass "$fall"; else fail "$fall" "geaendert: $(us_lage)"; fi
}
us_befehl() { us_sql "SELECT count(*) FROM core.update_requests WHERE outcome = 'failed' AND report_state IN ('due','sent') AND detail LIKE '%update --version $1%'"; }
us_code() { sed -n 's/^reason_code=//p' "$US/erg" | tail -n1; }   # Grund, den die Sperre dem Runner nennt
us_grund() { us_sql "SELECT reason_code FROM core.update_requests WHERE outcome = 'failed'"; }
us_nahe() { local d=$(( ${1:-0} - $(date +%s) )); [ "$d" -ge $(( $2 - 90 )) ] && [ "$d" -le $(( $2 + 90 )) ] && echo ja || echo "nein ($d s)"; }

# ---- Sperre: parken
for f in chat wechsel; do
  us_neu v0.65.0; us_tippen > /dev/null
  eq "US.parken-$f" 'geparkt v0.66.1' "$(us_sperre "$f:1")"
  eq "US.parken-$f-auftrag-und-merkdatei" "1:geparkt v0.65.0|v0.66.1|v0.67.0|1|16384|0|waiting" "$(us_auftraege) $(for k in FROM STEP TARGET REQ DB_OID TRIES STATE; do us_feld "$k"; done | paste -sd'|')"
  eq "US.parken-$f-bescheid-und-kein-dienst" '1 1 0' "$(us_bescheid v0.67.0 v0.66.1) $(wc -l < "$US/tg" | tr -d ' ') $(wc -l < "$US/dienste" | tr -d ' ')"
done
eq US.parken-frist-ein-tag ja "$(us_nahe "$(us_feld UNTIL)" 86400)"
for f in terminal terminal-wechsel; do us_neu v0.65.0; eq "US.parken-$f" 'geparkt v0.66.1 |v0.67.0| 1' "$(us_sperre "$f") $(us_feld REQ)|$(us_feld TARGET)|$(us_auftraege) $(us_bescheid v0.67.0 v0.66.1)"; done
us_neu v0.40.0; echo 'core finance' > "$US/grundstand"; us_tippen > /dev/null; eq US.parken-alter-grundstand 'geparkt v0.51.0-rc.8' "$(us_sperre chat:1)"
us_neu v0.66.0; echo 1 > "$US/state/kern-takeover.finance"; us_tippen > /dev/null; eq US.parken-offene-uebernahme 'geparkt v0.66.1' "$(us_sperre chat:1)"
us_neu v0.65.0; us_tippen > /dev/null; : > "$US/tg-aus"; eq US.parken-ohne-telegram 'geparkt v0.66.1 1:geparkt' "$(us_sperre chat:1) $(us_auftraege)"

# ---- Sperre: nie von selbst. Dann gilt der Halt mit Befehl, ohne Merkdatei und ohne Ankuendigung.
us_halt() {   # us_halt <fall> <wer> <ziel> <schritt>
  us_tippen "${3%%-*}" > /dev/null
  eq "US.halt-$1" "halt $4, keine Merkdatei, 0" "$(us_sperre "$2" "$3"), $([ -e "$US/state/update-step.state" ] && echo Merkdatei || echo keine Merkdatei), $(us_bescheid "$3" "$4")"
}
us_neu v0.65.0; us_halt vorab-ziel chat:1 v0.67.0-rc.1 v0.66.1
us_neu v0.65.0; us_halt sperre-nicht-geerbt direkt v0.67.0 v0.66.1
us_neu v0.65.0; us_halt wizard-und-stack-install wizard v0.67.0 v0.66.1
us_neu v0.65.0; us_halt antwort-datei antworten v0.67.0 v0.66.1
us_neu v0.66.0; echo 1 > "$US/state/kern-takeover.finance"; us_halt ziel-gleich-version chat:1 v0.66.0 v0.66.1
us_neu v0.66.1; echo 1 > "$US/state/kern-takeover.finance"; us_halt schritt-nicht-neuer chat:1 v0.67.0 v0.66.1
us_neu dev-0123abc; echo 1 > "$US/state/kern-takeover.finance"; us_halt entwickler-stand chat:1 v0.67.0 v0.66.1
us_neu v0.65.0; printf 'KEEP_DB=x\nFROM_RELEASE=v0.65.0\n' > "$US/state/rollback.pending"; US_OHNE_RB=1 us_halt rueckweg-offen chat:1 v0.67.0 v0.66.1
us_neu v0.65.0; us_halt rueckweg-wechsel rueckweg:1 v0.67.0 v0.66.1
us_zettel() { printf 'FROM_RELEASE=%s\nTO_RELEASE=%s\nSWAPPING=%s\n' "$1" "$2" "$3" > "$US/state/upgrade.pending"; }
us_neu v0.65.0; us_zettel v0.64.0 '' 0; us_halt zettel-anderer-ausgang chat:1 v0.67.0 v0.66.1
us_neu v0.65.0; us_zettel v0.65.0 v0.66.0 1; us_halt zettel-anderes-ziel-umgebaut chat:1 v0.67.0 v0.66.1
us_neu v0.65.0; echo SWAPPING=1 > "$US/state/upgrade.pending"; us_halt zettel-ohne-angaben chat:1 v0.67.0 v0.66.1
for f in 'v0.66.1 1' 'v0.66.0 0'; do
  us_neu v0.65.0; us_tippen > /dev/null; us_zettel v0.65.0 "${f% *}" "${f#* }"
  eq "US.zettel-passt (TO_RELEASE, SWAPPING: $f)" 'geparkt v0.66.1 0' "$(us_sperre chat:1) $(grep -cE 'nichts (ge|ver)ändert' "$US/tg")"
done
us_neu v0.65.0; echo FEHLER > "$US/grundstand"; us_tippen > /dev/null; eq US.halt-datenbank-unlesbar 'db ' "$(us_sperre chat:1) $(us_feld STATE)"

# ---- Sperre: Merkdatei liegt schon
us_da() { us_neu v0.65.0; us_tippen > /dev/null; [ "${1#*:}" != 2 ] || { us_sql "UPDATE core.update_requests SET claimed_at = 1, finished_at = 1, outcome = 'failed', report_state = 'sent'"; us_tippen > /dev/null; }; us_merk "${@:2}"; case "$*" in *DB_OID=777*) us_db 16384 ;; esac; US_R="$(us_sperre "$1"), $(us_feld STATE), $(us_feld TRIES)"; }
us_da chat:1 TRIES=1; eq US.da-gleicher-auftrag-zaehlt-weiter 'geparkt v0.66.1, waiting, 1' "$US_R"
US_BIS=$(( $(date +%s) + 5000 )); us_da chat:1 UNTIL=$US_BIS; eq US.da-gleicher-auftrag-behaelt-die-frist "$US_BIS 1:geparkt" "$(us_feld UNTIL) $(us_auftraege)"
us_da chat:1 TRIES=2; eq US.da-gleicher-auftrag-zwei-versuche 'halt v0.66.1, gave_up, 2' "$US_R"
us_da wechsel:1 TRIES=2; eq US.da-gleicher-auftrag-im-wechsel-zwei-versuche 'halt v0.66.1, gave_up, 2' "$US_R"
us_da chat:2 TRIES=2; eq US.da-anderer-auftrag-beginnt-neu 'geparkt v0.66.1, waiting, 0' "$US_R"
us_da chat:2 TRIES=2 UNTIL=5; eq US.da-anderer-auftrag-neue-frist 'ja 2 1:failed 2:geparkt' "$(us_nahe "$(us_feld UNTIL)" 86400) $(us_feld REQ) $(us_auftraege)"
us_da terminal TRIES=2; eq US.da-terminal-beginnt-neu 'geparkt v0.66.1, waiting, 0' "$US_R"
us_da chat:1 STATE=gave_up TRIES=1; eq US.aufgegeben-gleicher-auftrag 'halt v0.66.1, gave_up, 1' "$US_R"
us_da chat:2 STATE=gave_up TRIES=2; eq US.aufgegeben-anderer-auftrag 'geparkt v0.66.1, waiting, 0' "$US_R"
us_da terminal STATE=gave_up TRIES=2; eq US.aufgegeben-terminal 'geparkt v0.66.1, waiting, 0' "$US_R"
for f in 'chat:1 STATE=waiting' 'chat:1 STATE=gave_up' 'chat:2 STATE=waiting' 'chat:2 STATE=gave_up' 'wechsel:2 STATE=gave_up'; do
  US_K="${f%% *}"; us_da "$US_K" "${f#* }" DB_OID=777
  eq "US.rueckweg-haelt-an ($f)" "halt v0.66.1, gave_up, 16384 ${US_K#*:}" "${US_R%, *}, $(us_feld DB_OID) $(us_feld REQ)"
done
us_da terminal STATE=gave_up TRIES=2 DB_OID=777; eq US.rueckweg-terminal-ist-ein-wunsch 'geparkt v0.66.1, waiting, 0 16384' "$US_R $(us_feld DB_OID)"
us_da chat:1 DB_OID=777; us_tippen > /dev/null; eq US.rueckweg-danach-neues-tippen-geht 'geparkt v0.66.1' "$(us_sperre chat:2)"
us_neu v0.65.0; us_tippen > /dev/null; us_db 17000; eq US.rueckweg-ohne-merkdatei-haelt-an 'halt v0.66.1, gave_up, 1:failed' "$(us_sperre chat:1), $(us_feld STATE), $(us_auftraege)"
# Der Befehl von Hand spielt die Zwischenversion ein, waehrenddessen tippt der Owner: Dieser Auftrag ist juenger als die Merkdatei und liegt trotzdem in
# der Sicherung, denn die Zwischenversion schreibt die Datei nicht.
us_neu v0.65.0; us_tippen > /dev/null; us_merk STATE=gave_up TRIES=2 UNTIL=0; touch -d '1 minute ago' "$US/state/update-step.state"; us_sql "UPDATE core.update_requests SET claimed_at = 1, finished_at = 1, outcome = 'failed', report_state = 'sent'"
us_tippen > /dev/null; us_db 17000; US_K="$(us_runner wechsel)"; us_spaeter; eq US.rueckweg-auftrag-juenger-als-die-merkdatei 'halt v0.66.1, gave_up, 0, CLI 0, 1:failed 2:failed' "$US_K, $(us_lage)"
# Neu getippt nach dem Rueckweg: Die Nummer kann trotzdem die gemerkte sein, denn mit der Datenbank kam auch deren Zaehler zurueck.
for f in 'STATE=gave_up TRIES=2' 'STATE=waiting TRIES=2'; do
  us_neu v0.65.0; read -r a b <<<"$f"; us_merk "$a" "$b" DB_OID=777; us_db 16384; us_tippen > /dev/null
  eq "US.rueckweg-neuer-wunsch-geht-sofort ($f)" 'geparkt v0.66.1, waiting, 0 16384' "$(us_sperre chat:1), $(us_feld STATE), $(us_feld TRIES) $(us_feld DB_OID)"
done
us_neu v0.66.1 v0.68.0 "$US_LISTE2"; us_merk FROM=v0.65.0 TARGET=v0.67.0 STATE=gave_up DB_OID=777; us_db 16384; us_tippen > /dev/null; eq US.rueckweg-neuer-wunsch-naechster-schritt 'geparkt v0.67.0' "$(us_sperre wechsel:1)"
us_neu v0.65.0; us_tippen > /dev/null; echo pg_stat_file > "$US/stumm"; eq US.rueckweg-alter-des-auftrags-unbekannt 'halt v0.66.1 gave_up' "$(us_sperre chat:1) $(us_feld STATE)"
# Hier hilft ein neuer Versuch, er beginnt bei 0. master_image hiesse in der Meldung das Gegenteil und naehme den Knopf weg.
us_da chat:1 TRIES=2; eq US.halt-grund-zwei-versuche unknown "$(us_code)"
us_da chat:1 DB_OID=777; eq US.halt-grund-rueckweg unknown "$(us_code)"
us_neu v0.65.0; us_tippen > /dev/null; us_sperre chat:1 v0.67.0-rc.1 > /dev/null; eq US.halt-grund-vorab-ziel master_image "$(us_code)"
us_neu v0.65.0; us_tippen > /dev/null; printf 'FROM_RELEASE=v0.64.0\nTO_RELEASE=\nSWAPPING=0\n' > "$US/state/upgrade.pending"; us_sperre chat:1 > /dev/null; eq US.halt-grund-fremder-zettel master_image "$(us_code)"
# Der erste von zwei Schritten gelang, dann ging es zurueck auf die Version davor: Der Vermerk gehoert schon zum zweiten Schritt.
us_da chat:1 FROM=v0.66.1 STEP=v0.67.0 DB_OID=777; eq US.rueckweg-vor-den-ersten-schritt "halt v0.66.1, gave_up, 0 v0.65.0 16384" "$US_R $(us_feld FROM) $(us_feld DB_OID)"
us_da chat:1 FROM=v0.51.0 STEP=v0.60.0 TRIES=2; eq US.da-anderer-schritt-beginnt-neu 'geparkt v0.66.1, waiting, 0' "$US_R"

# ---- Sperre: Parken misslingt. Ohne geschlossenen Auftrag naehme ihn der alte Runner als gescheitert, die Datei muss wieder stimmen.
us_neu v0.65.0; us_tippen > /dev/null; echo superseded > "$US/stumm"; eq US.auftrag-nicht-schliessbar 'halt v0.66.1 0' "$(us_sperre chat:1) $(us_bescheid v0.67.0 v0.66.1)"
eq US.auftrag-nicht-schliessbar-keine-merkdatei nein "$([ -e "$US/state/update-step.state" ] && echo ja || echo nein)"
us_alt() { us_neu v0.65.0; us_tippen > /dev/null; us_sql "UPDATE core.update_requests SET claimed_at = 1, finished_at = 1, outcome = 'failed', report_state = 'sent'"; us_tippen > /dev/null; us_merk STATE=gave_up TRIES=2; }   # Auftrag 1 aufgegeben, 2 neu getippt
us_alt; US_VOR="$(cat "$US/state/update-step.state")"; echo superseded > "$US/stumm"; us_sperre chat:2 > /dev/null
eq US.auftrag-nicht-schliessbar-merkdatei-wie-vorher "$US_VOR" "$(cat "$US/state/update-step.state")"
us_neu v0.65.0; us_tippen > /dev/null; us_sql "UPDATE core.update_requests SET claimed_at = 1, finished_at = 1, outcome = 'failed'"
eq US.auftrag-schon-zu 'halt v0.66.1 ' "$(us_sperre chat:1) $(us_feld STATE)"
us_neu v0.65.0; us_tippen > /dev/null; mkdir "$US/state/update-step.state"; eq US.merkdatei-nicht-schreibbar 'halt v0.66.1 1:failed' "$(us_sperre chat:1) $(us_auftraege)"
us_alt; echo update-step.state > "$US/voll"; eq US.speicher-voll-alte-merkdatei-bleibt 'halt v0.66.1, gave_up, 1:failed 2:failed' "$(us_sperre chat:2), $(us_feld STATE), $(us_auftraege)"
for f in chat:1 terminal; do
  us_neu v0.65.0; us_tippen > /dev/null; echo '^SELECT oid' > "$US/stumm"
  eq "US.datenbank-kennung-unlesbar ($f)" 'halt v0.66.1 keine Merkdatei' "$(US_OHNE_RB=1 us_sperre "$f") $([ -e "$US/state/update-step.state" ] || echo keine Merkdatei)"
done

# ---- Sperre: kein Schritt fehlt
us_fort() { printf '{"id":%s,"pct":95,"stage":"final"}' "$1" > "$US/state/update-progress.state"; }
us_weg() { printf '%s %s %s' "$(us_sperre "$@")" "$(us_feld STATE | grep . || echo weg)" "$(jq -r .pct "$US/state/update-progress.state" 2>/dev/null)"; }
us_neu v0.66.1; us_merk FROM=v0.65.0 TRIES=1; us_fort 1; us_tippen > /dev/null; eq US.ziel-erreicht 'durch weg -1' "$(us_weg wechsel:1)"
us_neu v0.66.1; us_merk FROM=v0.65.0; us_fort 2; eq US.ziel-erreicht-fremde-anzeige 'durch weg 95' "$(us_weg direkt)"
us_neu v0.66.1; us_merk FROM=v0.65.0 REQ=; us_fort 2; eq US.ziel-erreicht-ohne-nummer 'durch weg 95' "$(us_weg terminal)"
us_neu v0.66.1; us_merk FROM=v0.65.0; eq US.neueres-ziel-erreicht 'durch weg ' "$(us_weg direkt v0.67.1)"
us_neu v0.65.0 v0.67.0 v0.60.1:v0.60.0; us_merk TRIES=1; us_fort 1; cp "$US/state/update-step.state" "$US/vorher"
eq US.zwischenversion-laesst-alles-stehen "durch waiting 95 gleich" "$(us_weg terminal v0.66.1) $(cmp -s "$US/vorher" "$US/state/update-step.state" && echo gleich || echo anders)"
us_neu v0.66.1; us_merk FROM=v0.65.0; us_sperre direkt > /dev/null; eq US.ziel-erreicht-ohne-anzeige-legt-keine-an 'nein nein' "$([ -e "$US/state/update-step.state" ] && echo ja || echo nein) $([ -e "$US/state/update-progress.state" ] && echo ja || echo nein)"
us_neu v0.66.1; us_fort 1; eq US.ohne-merkdatei-bleibt-die-anzeige 'durch weg 95' "$(us_weg direkt)"

# ---- Anstoss: oeffnen und starten
us_geparkt; us_anstoss
eq US.anstoss-startet-die-zwischenversion 'update --version v0.66.1|ohne|gehalten|da|1|v0.67.0|1|1|loop|busy' "$(cat "$US/cli")"
eq US.anstoss-uebergeben '0 waiting, 1, CLI 1, 1:offen' "$(cat "$US/rc") $(us_lage)"
us_geparkt REQ=; us_sql 'DELETE FROM core.update_requests'; us_anstoss
eq US.anstoss-terminal-legt-auftrag-an "update --version v0.66.1|ohne|gehalten|da|2|v0.67.0|1|2|loop|busy waiting, 1, CLI 1, 2:offen 2" "$(cat "$US/cli") $(us_lage) $(us_feld REQ)"
us_neu v0.65.0; us_tippen > /dev/null; us_merk REQ=; us_anstoss; eq US.anstoss-terminal-offener-zaehlt 'waiting, 1, CLI 1, 1:offen 1' "$(us_lage) $(us_feld REQ)"
us_neu v0.65.0; us_tippen > /dev/null; us_merk TRIES=1; us_anstoss; eq US.anstoss-neustart-nach-dem-oeffnen 'waiting, 2, CLI 1, 1:offen 1' "$(us_lage) $(us_feld REQ)"
us_geparkt TRIES=1; us_zettel v0.65.0 v0.66.1 1; us_anstoss; eq US.anstoss-setzt-den-angefangenen-schritt-fort 'waiting, 2, CLI 1, 1:offen' "$(us_lage)"
us_geparkt; echo wechsel > "$US/plan"; us_anstoss; eq US.anstoss-wechsel-laeuft-ohne-ergebnis 'waiting, 1, CLI 1, 1:offen' "$(us_lage)"
us_geparkt; echo update-step.state > "$US/voll"; us_anstoss; eq US.anstoss-merkdatei-nicht-schreibbar '0 waiting, 0, CLI 0, 1:geparkt' "$(cat "$US/rc") $(us_lage)"
us_geparkt; us_tippen > /dev/null; us_anstoss; eq US.anstoss-zweites-tippen-beim-warten '0 1' "$(cat "$US/rc") $(us_sql 'SELECT count(*) FROM core.update_requests WHERE finished_at IS NULL')"

# ---- Anstoss: nichts tun
us_neu v0.65.0; us_ruht US.ruht-ohne-merkdatei
us_geparkt STATE=gave_up; us_ruht US.ruht-aufgegeben
us_geparkt; : > "$US/pause"; us_ruht US.ruht-pause
us_geparkt; echo v0.65.0 > "$US/abbild"; us_ruht US.ruht-altes-abbild
us_geparkt; echo v0.66.1 > "$US/abbild"; us_ruht US.ruht-abbild-der-zwischenversion
us_geparkt; echo v0.66.1 > "$US/lib/VERSION"; us_ruht US.ruht-schritt-fertig
us_geparkt; echo PHASE=handoff > "$US/swap/state"; us_ruht US.ruht-wechsel-offen
us_geparkt; echo KEEP_DB=x > "$US/state/rollback.pending"; us_ruht US.ruht-rueckweg-offen
us_geparkt; us_zettel v0.64.0 v0.66.1 1; us_ruht US.ruht-zettel-anderer-ausgang
us_geparkt; us_zettel v0.65.0 v0.66.0 1; us_ruht US.ruht-zettel-anderes-ziel-umgebaut
us_geparkt; exec 8>> "$US/sperre"; flock -n 8; us_ruht US.ruht-sperre-belegt; exec 8>&-
us_geparkt; echo . > "$US/stumm"; us_ruht US.ruht-datenbank-stumm
us_geparkt NEXT_TRY=$(( $(date +%s) + 60 )); us_ruht US.ruht-wartezeit
us_geparkt TRIES=2 NEXT_TRY=$(( $(date +%s) + 60 )); : > "$US/pause"; us_ruht US.ruht-pause-auch-vor-dem-aufgeben
for f in 0 2; do
  us_geparkt DB_OID=777 TRIES=$f; us_anstoss; eq "US.rueckweg-still-aufgeben-$f" "0 gave_up, $f, CLI 0, 1:geparkt 0" "$(cat "$US/rc") $(us_lage) $(wc -l < "$US/tg" | tr -d ' ')"
done

# ---- Anstoss: aufgeben, mit Grund und Befehl. Vor einer falschen Unterschrift warnt die Meldung, dort darf kein Befehl zum Installieren stehen.
us_geparkt TRIES=2; us_anstoss; eq US.aufgeben-zwei-versuche 'gave_up, 2, CLI 0, 1:failed 1 unknown' "$(us_lage) $(us_befehl v0.66.1) $(us_grund)"
eq US.aufgeben-befehl-erst-nach-dem-knopf-und-wo 1 "$(us_sql "SELECT count(*) FROM core.update_requests WHERE detail LIKE '%Hilft ein neuer Versuch nicht: Gib auf dem Rechner, auf dem dein Assistent läuft, im Terminal %'")"
us_geparkt UNTIL=5; us_anstoss; eq US.aufgeben-frist-vorbei 'gave_up, 0, CLI 0, 1:failed 1' "$(us_lage) $(us_befehl v0.66.1)"
us_geparkt REQ= UNTIL=5; us_sql 'DELETE FROM core.update_requests'; us_anstoss; eq US.aufgeben-terminal-ohne-auftrag 'gave_up, 0, CLI 0, 2:failed 1' "$(us_lage) $(us_befehl v0.66.1)"
us_geparkt REQ=; us_sql 'DELETE FROM core.update_requests'; echo '200 v0.67.1' > "$US/github"; us_anstoss; eq US.neuere-version-terminal-gibt-auf 'gave_up, 0, CLI 0, 2:failed 1 1' "$(us_lage) $(us_befehl v0.66.1) $(us_sql "SELECT count(*) FROM core.update_requests WHERE detail LIKE '%(v0.67.1 ist neuer als v0.67.0)%'")"
# Der alte Runner schloss den Auftrag selbst als gescheitert: Seine Meldung nennt den Zwischenschritt nicht, unsere muss noch kommen.
us_geparkt TRIES=2; us_sql "UPDATE core.update_requests SET outcome = 'failed', report_state = 'sent', reason_code = 'net', detail = 'GitHub: HTTP 000'"; us_anstoss
eq US.aufgeben-fremde-meldung-zaehlt-nicht 'gave_up, 2, CLI 0, 1:failed 2:failed 1' "$(us_lage) $(us_befehl v0.66.1)"
us_geparkt; echo '200 v0.67.1' > "$US/github"; us_anstoss; eq US.neuere-version-chat-macht-weiter 'waiting, 1, CLI 1, 1:offen' "$(us_lage)"
for f in 'signature 0 signature' 'checksum 0 checksum' 'not_found 0 unknown'; do
  read -r a b c <<<"$f"; us_geparkt; echo "$a" > "$US/plan"; us_anstoss; eq "US.aufgeben-sofort-$a" "gave_up, CLI 1, 1:failed $b $c" "$(us_lage | sed 's/, [0-9]*,/,/') $(us_befehl v0.66.1) $(us_grund)"
done
eq US.aufgeben-not_found-sagt-was-los-ist 1 "$(us_sql "SELECT count(*) FROM core.update_requests WHERE detail LIKE '%auf v0.66.1 %nicht abrufbar%'")"
for f in disk backup; do us_geparkt; echo "$f" > "$US/plan"; for _ in 1 2 3; do us_spaeter; done; eq "US.aufgeben-nennt-den-grund-$f" "gave_up, 2, CLI 2, 1:failed 1 $f" "$(us_lage) $(us_befehl v0.66.1) $(us_grund)"; done
us_geparkt; printf 'disk\nuebergabe\n' > "$US/plan"; for _ in 1 2 3; do us_spaeter; done; eq US.aufgeben-nennt-keinen-alten-grund 'gave_up, 2, CLI 2, 1:failed 1 unknown' "$(us_lage) $(us_befehl v0.66.1) $(us_grund)"
us_geparkt UNTIL=5; echo . > "$US/voll"; us_anstoss; us_anstoss; eq US.aufgeben-speicher-voll '0 waiting, 0, CLI 0, 1:failed 1' "$(cat "$US/rc") $(us_lage) $(us_befehl v0.66.1)"
rm "$US/voll"; us_anstoss; eq US.aufgeben-speicher-wieder-frei 'gave_up, 0, CLI 0, 1:failed 1' "$(us_lage) $(us_befehl v0.66.1)"
us_geparkt REQ= UNTIL=5; us_sql 'DELETE FROM core.update_requests'; echo . > "$US/voll"; us_anstoss; us_anstoss; eq US.aufgeben-terminal-speicher-voll-legt-nichts-an '0 waiting, 0, CLI 0, ' "$(cat "$US/rc") $(us_lage)"
# Endete es stumm, wartete der Owner fuer immer: gave_up gilt erst, wenn der gescheiterte Auftrag in der Datenbank steht.
for f in 'TRIES=2 uebergabe 0 1 unknown' 'TRIES=0 signature 1 0 signature'; do
  read -r a b c d <<<"$f"; us_geparkt "$a"; echo "$b" > "$US/plan"; echo "fn_update_request_finish|'failed'" > "$US/stumm"
  us_anstoss; eq "US.aufgeben-datenbank-stumm ($b)" "0 waiting, CLI $c" "$(cat "$US/rc") $(us_feld STATE), CLI $(us_cli)"
  us_spaeter; eq "US.aufgeben-datenbank-stumm-bleibt-dabei ($b)" "0 waiting, CLI $c" "$(cat "$US/rc") $(us_feld STATE), CLI $(us_cli)"
  rm "$US/stumm"; us_spaeter; eq "US.aufgeben-nachgeholt ($b)" "gave_up, CLI $c, 1:failed $d" "$(us_lage | sed 's/, [0-9]*,/,/') $(us_befehl v0.66.1) $(us_grund)"
done
# Dazwischen schliesst der Minuten-Lauf der alten Version den uebernommenen Auftrag als unterbrochen.
us_geparkt TRIES=2; echo "fn_update_request_finish|'failed'" > "$US/stumm"; us_anstoss; rm "$US/stumm"; us_runner chat > /dev/null; us_spaeter
eq US.aufgeben-nach-unterbrochen 'gave_up, CLI 0, 1:failed 1' "$(us_lage | sed 's/, [0-9]*,/,/') $(us_befehl v0.66.1)"

# ---- Anstoss: noch einmal
for f in 'net 900' 'rate_limit 3600'; do
  us_geparkt; echo "${f% *}" > "$US/plan"; us_anstoss; eq "US.zaehlt-nicht-${f% *}" 'waiting, 0, CLI 1, 1:geparkt ja' "$(us_lage) $(us_nahe "$(us_feld NEXT_TRY)" "${f#* }")"
done
for f in telegram locked; do
  us_geparkt; echo "$f" > "$US/plan"; us_anstoss; eq "US.zaehlt-nicht-$f" 'waiting, 0, CLI 1, 1:geparkt ja' "$(us_lage) $([ "$(us_feld NEXT_TRY)" -gt $(( $(date +%s) + 800 )) ] 2>/dev/null && echo ja)"
done
for f in 1 2 3; do us_spaeter; done; eq US.zaehlt-nicht-beliebig-oft 'waiting, 0, CLI 4, 1:geparkt' "$(us_lage)"
us_setz UNTIL=5; us_spaeter; eq US.zaehlt-nicht-aber-hoechstens-einen-tag 'gave_up, 0, CLI 4, 1:failed 1 locked' "$(us_lage) $(us_befehl v0.66.1) $(us_grund)"
for f in '000 900' 'limit 3600'; do
  s="${f#* }" f="${f% *}"; us_geparkt; echo "$f" > "$US/github"; us_anstoss; us_anstoss
  eq "US.github-antwortet-nicht-$f" '0 waiting, 0, CLI 0, 1:geparkt ja 1' "$(cat "$US/rc") $(us_lage) $(us_nahe "$(us_feld NEXT_TRY)" "$s") $(wc -l < "$US/github.fragen" | tr -d ' ')"
  us_geparkt REQ=; us_sql 'DELETE FROM core.update_requests'; echo "$f" > "$US/github"; us_anstoss; eq "US.github-antwortet-nicht-terminal-$f" '0 waiting, 0, CLI 0, ' "$(cat "$US/rc") $(us_lage)"
done
us_geparkt; echo backup > "$US/plan"; us_anstoss; eq US.anderer-fehler-zaehlt 'waiting, 1, CLI 1, 1:geparkt ja' "$(us_lage) $(us_nahe "$(us_feld NEXT_TRY)" 300)"
us_ruht US.anderer-fehler-wartet
us_geparkt; echo haengt > "$US/plan"; US_VOR="$(date +%s)"; us_anstoss UPDATE_RUN_TIMEOUT_S=1
eq US.haenger-wird-beendet 'waiting, 1, CLI 1, 1:geparkt schnell weg' "$(us_lage) $([ $(( $(date +%s) - US_VOR )) -lt 15 ] && echo schnell) $(grep -qs "^State:[^Z]*$" "/proc/$(cat "$US/haenger" 2>/dev/null)/status" && echo lebt || echo weg)"

# Haengt docker selbst, stuende ohne die aeussere Grenze die Schleife samt Tick und Sicherung. -598 + 1 + 600 = 3 Sekunden.
us_geparkt; : > "$US/docker-haengt"; US_VOR="$(date +%s)"; us_anstoss UPDATE_RUN_TIMEOUT_S=-598
eq US.haengendes-docker-wird-beendet '124 schnell' "$(cat "$US/rc") $([ $(( $(date +%s) - US_VOR )) -lt 15 ] && echo schnell)"

# ---- Ganze Ketten
us_neu v0.65.0; us_tippen > /dev/null; US_K="$(us_runner wechsel)"; us_anstoss; echo v0.66.1 | tee "$US/lib/VERSION" > "$US/abbild"
eq US.kette-ein-schritt 'geparkt v0.66.1, durch, keine Merkdatei, CLI 1, 1' "$US_K, $(us_runner wechsel), $([ -e "$US/state/update-step.state" ] || echo keine Merkdatei), CLI $(us_cli), $(wc -l < "$US/tg" | tr -d ' ')"
# Eine Uebernahme aus n8n blieb offen: Der Schritt ist eingespielt und wird trotzdem noch einmal verlangt. Von selbst gaebe das eine Schleife.
us_neu v0.65.0; us_tippen > /dev/null; US_K="$(us_runner wechsel)"; us_anstoss; echo v0.66.1 > "$US/lib/VERSION"; echo 1 > "$US/state/kern-takeover.finance"; US_K+=", $(us_runner wechsel)"; us_spaeter
eq US.kette-schritt-noch-einmal-verlangt 'geparkt v0.66.1, halt v0.66.1, CLI 1, 1:failed' "$US_K, CLI $(us_cli), $(us_auftraege)"
us_neu v0.65.0 v0.68.0 "$US_LISTE2"; us_tippen > /dev/null; US_K="$(us_runner wechsel)"; us_anstoss; echo v0.66.1 > "$US/lib/VERSION"; US_K+=", $(us_runner wechsel) ($(us_feld FROM), $(us_feld TRIES))"
us_anstoss; echo v0.67.0 > "$US/lib/VERSION"; US_K+=", $(us_runner wechsel)"
eq US.kette-zwei-schritte 'geparkt v0.66.1, geparkt v0.67.0 (v0.66.1, 0), durch' "$US_K"
eq US.kette-zwei-schritte-aufrufe 'update --version v0.66.1 update --version v0.67.0 1 1 2' "$(cut -d'|' -f1 "$US/cli" | paste -sd' ') $(us_bescheid v0.68.0 v0.66.1) $(us_bescheid v0.68.0 v0.67.0) $(wc -l < "$US/tg" | tr -d ' ')"
# Eine Zwischenversion mit eigener Sperre und eigener Schleife: Ihre Liste kennt den Schritt auf sich selbst nicht, sie laeuft durch und scheitert
# danach. Der Auftrag fuehrt wieder zum Ziel.
us_neu v0.66.1 v0.68.0 "$US_LISTE2"; us_tippen > /dev/null; US_K="$(us_runner wechsel)"
for f in 1 2; do
  us_anstoss; US_VOR="$(cat "$US/state/update-step.state" 2>/dev/null)"; US_LISTE="$US_LISTE1"; US_K+=", $(us_sperre terminal v0.67.0)"; US_LISTE="$US_LISTE2"
  [ "$US_VOR" = "$(cat "$US/state/update-step.state" 2>/dev/null)" ] || US_K+=' (Merkdatei geaendert)'
  us_anstoss; US_K+=", $(us_runner wechsel)"
done
eq US.kette-zwischenversion-scheitert-zweimal 'geparkt v0.67.0, durch, geparkt v0.67.0, durch, halt v0.67.0' "$US_K"
us_spaeter; eq US.kette-zwischenversion-danach-ruhe 'gave_up, 2, CLI 2, 1:failed 1' "$(us_lage) $(us_bescheid v0.68.0 v0.67.0)"
# Nach dem Aufgeben holt ein Rueckweg die Daten mit dem offenen Auftrag 1 zurueck. Der alte Runner nimmt ihn noch einmal auf.
us_zurueck() { us_db 17000; us_sql "DELETE FROM core.update_requests WHERE id > 1; UPDATE core.update_requests SET claimed_at = NULL, finished_at = NULL, outcome = NULL, report_state = NULL"; }
us_zurueck; eq US.kette-rueckweg-nach-aufgeben 'halt v0.67.0' "$(us_runner wechsel)"
us_spaeter; us_spaeter; eq US.kette-rueckweg-kein-neuer-anlauf 'gave_up, CLI 2, 1:failed' "$(us_lage | sed 's/, [0-9]*,/,/')"
# Das Ziel ist erreicht oder scheiterte erst hinter der Sperre, dann geht es bis hinter die Zwischenversion zurueck: Das laeuft mit deren CLI, und die
# laesst den Auftrag der Sicherung offen.
us_neu v0.65.0; us_tippen > /dev/null; us_runner wechsel > /dev/null; us_anstoss; echo v0.66.1 > "$US/lib/VERSION"; US_K="$(us_runner wechsel)"
us_zurueck; echo v0.65.0 > "$US/lib/VERSION"; US_K+=", $(us_runner wechsel)"; us_spaeter; us_spaeter
eq US.kette-rueckweg-hinter-die-zwischenversion 'durch, halt v0.66.1, gave_up, CLI 1, 1:failed' "$US_K, $(us_lage | sed 's/, [0-9]*,/,/')"
us_tippen > /dev/null; eq US.kette-rueckweg-hinter-die-zwischenversion-neues-tippen 'geparkt v0.66.1' "$(us_runner wechsel)"
# Ein alter Rueckweg, nach dem laengst wieder ein Update durchlief, haelt den naechsten Zwischenschritt nicht an.
us_neu v0.66.1; us_merk FROM=v0.65.0 STATE=gave_up DB_OID=777; US_K="$(us_sperre direkt)"; US_ZIEL=v0.68.0 US_LISTE="$US_LISTE2"; us_tippen > /dev/null
eq US.kette-alter-rueckweg-zaehlt-nicht-mehr 'durch, geparkt v0.67.0' "$US_K, $(us_runner wechsel)"
us_neu v0.65.0; us_tippen > /dev/null; us_runner wechsel > /dev/null; echo backup > "$US/plan"; us_anstoss; us_spaeter; us_spaeter; US_K="$(us_lage)"
us_tippen > /dev/null; US_K+=", $(us_runner chat)"; us_spaeter; us_spaeter; us_spaeter; US_K+=", $(us_feld STATE)"; us_zurueck; US_K+=", $(us_runner wechsel)"; us_spaeter; us_spaeter
eq US.kette-abbruch-vor-uebergabe-zweites-tippen-rueckweg 'gave_up, 2, CLI 2, 1:failed, geparkt v0.66.1, gave_up, halt v0.66.1, gave_up, CLI 4, 1:failed' "$US_K, $(us_lage | sed 's/, [0-9]*,/,/')"
us_neu v0.65.0; us_tippen > /dev/null; US_K="$(us_runner wechsel)"; for f in 1 2; do us_spaeter; US_K+=", $(us_runner chat)"; done; us_spaeter
eq US.kette-helfer-rollt-zweimal-zurueck 'geparkt v0.66.1, geparkt v0.66.1, halt v0.66.1, gave_up, 2, CLI 2, 1:failed 1' "$US_K, $(us_lage) $(us_bescheid v0.67.0 v0.66.1)"
us_neu v0.65.0; US_K="$(us_sperre terminal-wechsel)"; for f in 1 2; do us_spaeter; US_K+=", $(us_runner chat)"; done; us_spaeter
eq US.kette-terminal-nachgetragene-nummer 'geparkt v0.66.1, geparkt v0.66.1, halt v0.66.1, gave_up, 2, CLI 2, 1:failed 1' "$US_K, $(us_lage) $(us_bescheid v0.67.0 v0.66.1)"

# ---- Schleife im command des master (compose.yml): Der Anstoss muss vor dem Tick laufen, der ist direkt nach dem Wechsel noch alter Code.
us_schleife() {   # us_schleife <STATE der merkdatei|0> <anstoss-inhalt> — laeuft bis zum ersten Tick oder 5 s, dann TERM; Ausgabe: Spur
  local d="$W/us/schleife" p rc=0; rm -rf "$d"; mkdir -p "$d/opt/provisioning/lib" "$d/state" "$d/bin"; [ "$1" = 0 ] || echo "STATE=$1" > "$d/state/update-step.state"
  printf 'echo Anstoss >> "%s/spur"\n%s\n' "$d" "$2" > "$d/opt/provisioning/lib/update_step.sh"
  printf '#!/bin/sh\necho "Tick $*" >> "%s/spur"\n' "$d" > "$d/bin/lifeagents"; chmod +x "$d/bin/lifeagents"; : > "$d/spur"
  sed -n '/^  master:/,/^  [a-z]*:$/p' "$ROOT/provisioning/compose/compose.yml" | awk '/^ *- \|$/ {an = 1; next} an && /^    [a-z_]/ {exit} an' \
    | sed "s#\\\$\\\$#\$#g; s#/opt/lifeagents#$d/opt#g; s#/usr/local/bin/lifeagents#$d/bin/lifeagents#g; s#/var/lib/lifeagents#$d/state#g" > "$d/schleife.sh"
  grep -q 'while :' "$d/schleife.sh" || { echo 'command nicht gefunden'; return; }
  PATH="$d/bin:$PATH" sh "$d/schleife.sh" > /dev/null 2>&1 & p=$!
  for _ in $(seq 1 50); do ! grep -q Tick "$d/spur" || break; [ -z "${3:-}" ] || ! grep -q "$3" "$d/spur" || break; sleep 0.1; done
  kill -TERM "$p"; for _ in $(seq 1 50); do kill -0 "$p" 2>/dev/null || break; sleep 0.1; done
  if kill -0 "$p" 2>/dev/null; then kill -KILL "$p"; echo haengt >> "$d/spur"; fi; wait "$p" 2>/dev/null; sleep 0.3; paste -sd, "$d/spur"
}
eq US.schleife-anstoss-vor-dem-tick 'Anstoss,Tick update --tick' "$(us_schleife waiting 'sleep 0.5')"
for f in 0 gave_up; do eq "US.schleife-nur-tick ($f)" 'Tick update --tick' "$(us_schleife $f '')"; done
eq US.schleife-fehler-im-anstoss-haelt-nichts-auf 'Anstoss,Tick update --tick' "$(us_schleife waiting 'exit 3')"
eq US.schleife-term-erreicht-den-anstoss 'Anstoss,TERM' "$(us_schleife waiting "trap 'echo TERM >> \"$W/us/schleife/spur\"; exit 0' TERM; sleep 20 & wait \$!" Anstoss)"
eq US.attrappe-versteht-alles '' "$(cat "$W"/us/*/unverstanden | sort | uniq -c | head -n 5)"
