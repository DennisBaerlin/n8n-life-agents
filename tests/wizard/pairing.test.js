// Maschinenlesbarer Pairing-Einstieg (household_cli.sh owner_connect_machine, `lifeagents household pair-owner --machine`):
// eine JSON-Zeile je Aufruf, ohne Terminal, ohne Datenbank prüfbar für die Fälle ohne Voraussetzungen.
'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('fs');
const os = require('os');
const path = require('path');
const { execFileSync, spawnSync } = require('child_process');
const { REPO } = require('./helpers');

const LIBS = ['common', 'release_inputs', 'apply_schema', 'seed_data', 'inject_credentials', 'deploy_workflows', 'pkg_teardown',
  'pkg_lifecycle', 'install_kern', 'bootstrap_owner', 'owner_connect', 'household_cli'];
function machine(verb, env, stubs) {
  const P = path.join(REPO, 'provisioning', 'lib');
  const src = LIBS.map((l) => `. '${P}/${l}.sh'`).join('; ');
  const out = execFileSync('bash', ['-c', `set -euo pipefail; export REPO_ROOT='${REPO}'; UNATTENDED=1; ${src}; ${stubs ? stubs + '; ' : ''}owner_connect_machine '${verb}'`],
    { env: Object.assign({}, process.env, { TELEGRAM_BOT_TOKEN: '', DOMAIN: '', N8N_API_KEY: '' }, env || {}), stdio: ['ignore', 'pipe', 'ignore'] }).toString();
  const lines = out.trim().split('\n');
  assert.equal(lines.length, 1, 'genau eine Zeile: ' + out);
  return JSON.parse(lines[0]);
}

test('pair-owner --machine: eine JSON-Zeile je Verb, ohne Voraussetzungen kein Code', () => {
  assert.deepEqual(machine('status'), { ok: true, connected: false });
  assert.deepEqual(machine('arm'), { ok: false, reason: 'no_token' }, 'ohne Bot kein Code');
  assert.deepEqual(machine('reach'), { ok: false, reason: 'missing', cmd: 'docker exec -it lifeagents-master lifeagents update' });
  assert.deepEqual(machine('finalize'), { ok: false, reason: 'not_connected' });
  assert.deepEqual(machine('unbekannt'), { ok: false, reason: 'usage' });
});

// Der Dienst kern holt die Nachrichten ab: Verbinden geht ohne Internet-Adresse, und niemand fragt Telegram oder n8n nach ihr.
const health = (ingress) => `curl() { case "$*" in *:8095/health*) cat <<'JSON'
${JSON.stringify({ ok: true, ingress: Object.assign({ on: true, blocked: null, failures: 0, last_ok_at: new Date(Date.now() - 5000).toISOString() }, ingress) })}
JSON
  ;; *) echo "unerwartet: $*" >&2; return 9;; esac; }`;
const BOT = { TELEGRAM_BOT_TOKEN: '1:beispiel', N8N_API_KEY: 'beispiel' };
const NOTG = `_tg_post() { [ "$2 $3" = 'deleteWebhook {}' ] && : > "$MARKE"; }`;
test('reach: empfängt der Dienst, geht es ohne Internet-Adresse weiter', () => {
  assert.deepEqual(machine('reach', BOT, health({})), { ok: true });
});

// Nur was Zeit heilt, trägt wait:true; der Wizard wartet dann statt zu melden.
test('reach: empfängt er noch nicht = wait:true; holt ein anderer den Bot ab = sofort sagen', () => {
  assert.deepEqual(machine('reach', BOT, health({ last_ok_at: null })), { ok: false, reason: 'not_receiving', wait: true });
  // Läuft er nicht oder fehlen ihm Agenten, hilft weder Warten noch das Internet, sondern nur ein neuer Lauf des Installers.
  const aus = { ok: false, reason: 'not_running', wait: true, cmd: 'docker exec -it lifeagents-master lifeagents update' };
  assert.deepEqual(machine('reach', BOT, 'curl() { return 7; }'), aus, 'Dienst antwortet nicht');
  assert.deepEqual(machine('reach', BOT, health({ on: false, last_ok_at: null, agents_missing: ['finance'] })), aus, 'Agenten fehlen');
  assert.deepEqual(machine('reach', BOT, health({ blocked: 'conflict' })), { ok: false, reason: 'bot_taken' });
  // Eine liegengebliebene Webadresse löst der Aufruf selbst, ohne Wartendes zu verwerfen; der Dienst merkt es binnen einer Minute.
  const marke = path.join(fs.mkdtempSync(path.join(os.tmpdir(), 'reach-')), 'geloest');
  assert.deepEqual(machine('reach', Object.assign({ MARKE: marke }, BOT), `${health({ blocked: 'webhook_set' })}; ${NOTG}`), { ok: false, reason: 'bot_taken', wait: true });
  assert.ok(fs.existsSync(marke), 'deleteWebhook ohne drop_pending_updates');
});

// Die chat_id wird einmal gelesen und gilt für den ganzen Abschluss: ein späterer Lesefehler der DB darf keinen Deploy mit 0 erzeugen.
test('_oc_finalize: Lesefehler der DB mitten im Lauf ergibt keine chat_id 0', () => {
  const P = path.join(REPO, 'provisioning', 'lib');
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'fin-'));
  const src = LIBS.map((l) => `. '${P}/${l}.sh'`).join('; ');
  const stubs = `_kern_leave_alone() { return 0; }; _owner_chat_id_db() { if [ -e '${dir}/read' ]; then return 0; fi; : > '${dir}/read'; echo 4711; }
    deploy_workflows() { echo "deploy $1 chat=$(_resolve_owner_chat_id)"; }
    _owner_psql() { echo finance; }; _set_bot_command_menus() { :; }`;
  const out = execFileSync('bash', ['-c', `set -euo pipefail; export REPO_ROOT='${REPO}'; UNATTENDED=1; ${src}; ${stubs}; unset OWNER_CHAT_ID; ( _oc_finalize )`],
    { env: Object.assign({}, process.env, { TELEGRAM_BOT_TOKEN: '' }), stdio: ['ignore', 'pipe', 'ignore'] }).toString();
  assert.match(out, /deploy core chat=4711/);
  assert.match(out, /deploy finance chat=4711/);
});

test('_oc_finalize: ohne lesbare chat_id gar nicht erst einspielen', () => {
  const P = path.join(REPO, 'provisioning', 'lib');
  const src = LIBS.map((l) => `. '${P}/${l}.sh'`).join('; ');
  const stubs = '_owner_chat_id_db() { return 0; }; deploy_workflows() { echo DEPLOY; }; _set_bot_command_menus() { :; }';
  const out = execFileSync('bash', ['-c', `set -euo pipefail; export REPO_ROOT='${REPO}'; UNATTENDED=1; ${src}; ${stubs}; if ( _oc_finalize ); then echo OK; else echo FAIL; fi`],
    { env: Object.assign({}, process.env, { TELEGRAM_BOT_TOKEN: '' }), stdio: ['ignore', 'pipe', 'ignore'] }).toString();
  assert.doesNotMatch(out, /DEPLOY/);
  assert.match(out, /FAIL/);
});

// Abschluss: Erfolg heißt nachgeprüft, dass kein Telegram-Schritt mehr die Platzhalter-chat_id trägt.
const PAIRED = '_owner_chat_id_db() { echo 4711; }; _oc_send_welcome() { return 0; }';
const NOLOCK = 'update_lock_acquire() { return 0; }';
const wfPage = (nodes, extra) => JSON.stringify({ data: [Object.assign({ id: 'w1', active: true, nodes }, extra || {})] });
const tg = (chatId) => ({ name: 'Send', type: 'n8n-nodes-base.telegram', parameters: { chatId } });
const api = (p) => `n8n_api_curl() { cat <<'JSON'\n${p}\nJSON\n}`;
const GOOD = api(wfPage([tg('4711')]));

function logged(stubs, lock) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'fin-'));
  const log = path.join(dir, 'f.log');
  const r = machine('finalize', { N8N_API_KEY: 'beispiel', N8N_URL: 'http://127.0.0.1:1', LA_FINALIZE_LOG: log }, `${PAIRED}; ${lock || NOLOCK}; ${stubs}`);
  return { r, log: fs.existsSync(log) ? fs.readFileSync(log, 'utf8') : '' };
}

test('finalize: echter Stand = ok, Protokoll geschrieben', () => {
  const { r, log } = logged(`_oc_finalize() { echo eingespielt; }; ${GOOD}`);
  assert.deepEqual(r, { ok: true, welcome_sent: true });
  assert.match(log, /eingespielt/);
});

test('finalize: Abbruch im Einspielen = finalize_failed, Grund steht im Protokoll', () => {
  const { r, log } = logged(`_oc_finalize() { echo 'n8n import:workflow fehlgeschlagen.'; exit 1; }; ${GOOD}`);
  assert.deepEqual(r, { ok: false, reason: 'finalize_failed' });
  assert.match(log, /import:workflow fehlgeschlagen/);
});

test('finalize: Scheinerfolg mit chatId 0 wird erkannt, auch nur in der aktiven Fassung', () => {
  assert.deepEqual(logged(`_oc_finalize() { :; }; ${api(wfPage([tg('0'), Object.assign(tg(0), { name: 'Zwei' })]))}`).r, { ok: false, reason: 'placeholders_left', placeholders: 2 });
  assert.deepEqual(logged(`_oc_finalize() { :; }; ${api(wfPage([tg('4711')], { activeVersion: { nodes: [tg('0')] } }))}`).r, { ok: false, reason: 'placeholders_left', placeholders: 1 });
});

test('finalize: Prüfung nicht möglich gilt nicht als Erfolg', () => {
  assert.deepEqual(logged('_oc_finalize() { :; }; n8n_api_curl() { return 22; }').r, { ok: false, reason: 'check_failed' });
});

test('finalize: Ausdrücke und andere Knoten zählen nicht als Platzhalter', () => {
  const nodes = [tg('={{ $json.chat_id }}'), { name: 'x', type: 'n8n-nodes-base.set', parameters: { value: '0' } }];
  assert.equal(logged(`_oc_finalize() { :; }; ${api(wfPage(nodes))}`).r.ok, true);
});

test('finalize: zweiter gleichzeitiger Lauf startet nicht', () => {
  const { r, log } = logged(`_oc_finalize() { echo LIEF; }; ${GOOD}`, 'update_lock_acquire() { return 1; }');
  assert.deepEqual(r, { ok: false, reason: 'busy' });
  assert.doesNotMatch(log, /LIEF/);
});

test('finalize: Protokoll enthält keine Token, Codes oder chat_ids', () => {
  const { log } = logged(`_oc_finalize() { echo 'bot12345:test-fake-telegram-0000000000 start=0123456789abcdef X-N8N-API-KEY: geheim123 chat 987654321 sk-ant-abc123def456'; }; ${GOOD}`);
  assert.doesNotMatch(log, /test-fake-telegram|0123456789abcdef|geheim123|987654321|sk-ant-abc/);
});

test('finalize: Filter lässt Fehlermeldungen lesbar, schwärzt aber Schlüssel=Werte', () => {
  const { log } = logged(`_oc_finalize() { echo 'line 9: TELEGRAM_BOT_TOKEN: unbound variable'; echo 'N8N_API_KEY=geheimXYZ'; }; ${GOOD}`);
  assert.match(log, /TELEGRAM_BOT_TOKEN: unbound variable/);
  assert.doesNotMatch(log, /geheimXYZ/);
});

// Nach einem Kontowechsel tragen Workflows die alte Nummer. Eigene Workflows des Nutzers in n8n (anderer Name) zählen nie.
test('finalize: eine alte feste Nummer in unseren Workflows zählt, fremde Workflows nicht', () => {
  const ours = api(wfPage([tg('4711'), Object.assign(tg('990'), { name: 'Alt' }), Object.assign(tg("={{ '990' }}"), { name: 'Ausdruck' })], { name: 'agent.finance.cron_beispiel' }));
  assert.deepEqual(logged(`_oc_finalize() { :; }; ${ours}`).r, { ok: false, reason: 'placeholders_left', placeholders: 1 });
  assert.equal(logged(`_oc_finalize() { :; }; ${api(wfPage([tg('-100990'), tg('990')], { name: 'Meine Gruppe' }))}`).r.ok, true);
});

test('_oc_finalize: auch ausgeschaltete Pakete bekommen die neue Nummer', () => {
  const { log } = logged(`deploy_workflows() { echo "deploy $1"; }; _set_bot_command_menus() { :; }
    _kern_leave_alone() { return 0; }
    _owner_psql() { case "$*" in *inactive*) printf 'estate\nfinance\n';; *) echo finance;; esac; }; ${GOOD}`);
  assert.match(log, /deploy estate/); assert.match(log, /deploy finance/);
});

// Zwei Hauptpersonen: Erika (erika) ist verbunden, Otto (otto) nach dem Entknüpfen nicht. `pair-owner otto` gilt nur ihm.
const TWO = `_pkg_resolve_env() { :; }; load_install_env() { :; }; ensure_gum() { :; }; ui_interactive() { return 0; }
  owner_chat_placeholder_count() { echo 0; }
  pg_su_psql() { case "$*" in *"= 'otto'"*) [ ! -e "$OTTO" ] || echo 222;; *"= 'erika'"*) echo 111;; *"= 'lena'"*) : ;;
    *"LIMIT 1"*) echo 111;; *) [ -e "$OTTO" ] || printf 'Otto Muster (otto)\\totto\\n';; esac; }
  need_su_tools() { return 0; }; N8N_DB_NAME=test`;
function household(call, stubs) {
  const P = path.join(REPO, 'provisioning', 'lib');
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'own-'));
  const src = LIBS.map((l) => `. '${P}/${l}.sh'`).join('; ');
  const r = spawnSync('bash', ['-c', `set -euo pipefail; export REPO_ROOT='${REPO}'; UNATTENDED=1; ${src}; OTTO='${dir.replace(/\\/g, '/')}/otto'; ${TWO}; ${stubs || ''}\n${call}`],
    { env: Object.assign({}, process.env, { TELEGRAM_BOT_TOKEN: '1:beispiel', DOMAIN: 'beispiel.example', N8N_API_KEY: 'beispiel' }), encoding: 'utf8' });
  return { rc: r.status, out: r.stdout + r.stderr };
}

test('pair-owner <person_id>: nur eine unverbundene Hauptperson, die andere darf verbunden sein', () => {
  const guided = 'owner_connect_guided() { echo "guided:$1"; OWNER_CONNECT_RESULT=connected; }';
  assert.match(household('household_cmd_pair_owner otto', guided).out, /guided:otto/);
  const paired = household('household_cmd_pair_owner erika', guided);
  assert.notEqual(paired.rc, 0); assert.doesNotMatch(paired.out, /guided/); assert.match(paired.out, /unlink erika/);
  const member = household('household_cmd_pair_owner lena', guided);
  assert.notEqual(member.rc, 0); assert.doesNotMatch(member.out, /guided/); assert.match(member.out, /keine Hauptperson/);
  assert.notEqual(household(`household_cmd_pair_owner "o'tto"`, guided).rc, 0);
  // Ohne Angabe wie bisher abgelehnt, aber mit dem Befehl für die noch unverbundene Hauptperson.
  const bare = household('household_cmd_pair_owner', guided);
  assert.notEqual(bare.rc, 0); assert.doesNotMatch(bare.out, /guided/); assert.match(bare.out, /pair-owner otto/);
});

test('pair-owner: verbunden, aber noch die alte Nummer = einstellen, mit und ohne person_id', () => {
  const repair = 'owner_chat_placeholder_count() { echo 3; }; _oc_finalize_verified() { echo EINGESTELLT; }';
  for (const call of ['household_cmd_pair_owner', 'household_cmd_pair_owner erika']) {
    const r = household(call, repair);
    assert.equal(r.rc, 0, r.out); assert.match(r.out, /EINGESTELLT/); assert.doesNotMatch(r.out, /unlink/);
    // n8n antwortet nicht: das Trennen wäre der falsche Rat.
    const down = household(call, 'owner_chat_placeholder_count() { return 1; }; _oc_finalize_verified() { echo EINGESTELLT; }');
    assert.notEqual(down.rc, 0); assert.doesNotMatch(down.out, /unlink|EINGESTELLT/); assert.match(down.out, /n8n antwortet/);
  }
});

// Der Bot kennt den Owner nur über den Dienst: Ohne ihn hieße „bereits verbunden“, dass niemand antwortet.
test('pair-owner: verbunden, aber der Dienst empfängt nicht oder kennt die Nummer nicht = einstellen', () => {
  const kern = (an, bereit) => `kern_ingress_on() { return ${an ? 0 : 1}; }; _oc_kern_ready() { return ${bereit ? 0 : 1}; }; _oc_finalize_verified() { echo EINGESTELLT; }`;
  const r = household('household_cmd_pair_owner', kern(true, false));
  assert.equal(r.rc, 0, r.out); assert.match(r.out, /EINGESTELLT/);
  for (const k of [kern(true, true), kern(false, false)]) assert.doesNotMatch(household('household_cmd_pair_owner', k).out, /EINGESTELLT/);
});

// Beim Koppeln im Terminal: keine Internet-Adresse nötig; empfängt der Dienst nicht, sagt es der Ablauf und geht auf „später“.
test('Verbinden im Terminal: ohne Internet-Adresse bis zum Code, sonst mit Grund auf später', () => {
  const stubs = (reach) => `unset DOMAIN; pg_su_psql() { :; }; _oc_owner_person_exists() { return 0; }; ui_choose() { cat >/dev/null; echo later; }
    _oc_pair() { echo CODE; return 1; }; ${reach}`;
  const run = (reach) => household('owner_connect_guided; echo "RESULT=$OWNER_CONNECT_RESULT/$OWNER_CONNECT_REASON"', stubs(reach)).out;
  assert.match(run('kern_receives() { return 0; }'), /CODE\n[^]*RESULT=later\//);
  const aus = run(health({ last_ok_at: null }));
  assert.doesNotMatch(aus, /CODE/); assert.match(aus, /empfängt gerade keine Nachrichten von Telegram/); assert.match(aus, /RESULT=later\/der Bot empfängt noch keine Nachrichten/);
  assert.doesNotMatch(aus, /Reverse Proxy|Webhook/);
  // Ohne laufenden Dienst gelingt „später erneut“ nie: Der Ablauf nennt den Befehl, der ihn einrichtet.
  const tot = household('household_cmd_pair_owner', stubs('curl() { return 7; }'));
  assert.notEqual(tot.rc, 0); assert.doesNotMatch(tot.out, /CODE|Internet|später erneut/);
  assert.match(tot.out, /noch nicht vollständig[^\n]*lifeagents update/); assert.match(tot.out, /Abhilfe: docker exec -it lifeagents-master lifeagents update/);
});

test('pair-owner ohne Angabe bei zwei offenen Hauptpersonen: Befehl je Person statt die erste zu verbinden', () => {
  const open = (rows) => `pg_su_psql() { case "$*" in *"LIMIT 1"*) : ;; *) printf '${rows}';; esac; }
    _oc_wait_reachable() { return 0; }; _oc_device_check() { :; }; _oc_pair() { echo "PAIR:$1"; return 1; }`;
  const two = open('Erika Muster (erika)\\terika\\nOtto Muster (otto)\\totto\\n');
  const bare = household('household_cmd_pair_owner', two);
  assert.notEqual(bare.rc, 0); assert.doesNotMatch(bare.out, /PAIR/);
  assert.match(bare.out, /pair-owner erika/); assert.match(bare.out, /pair-owner otto/);
  assert.match(household('household_cmd_pair_owner otto', two).out, /PAIR:otto/);
  assert.match(household('household_cmd_pair_owner', open('Erika Muster (erika)\\terika\\n')).out, /PAIR:/);
});

test('Verbinden für eine Person: Code für sie, warten auf sie, Begrüßung nicht an die andere', () => {
  const stubs = `tg_api_curl() { echo '{"result":{"username":"beispiel_bot"}}'; }
    _oc_wait_reachable() { return 0; }; _oc_device_check() { :; }; _oc_owner_person_exists() { return 0; }
    ui_section() { :; }; ui_step() { :; }; ui_step_done() { :; }; ui_step_bad() { :; }; ui_box() { cat >/dev/null; }; ui_fd() { echo 2; }
    psql_superuser_driver() { cat >"$OTTO.sql"; echo '{"ok":true,"expires_at":"x"}'; }
    ui_wait_key() { echo gewartet; : >"$OTTO"; UI_KEY=''; return 1; }
    _oc_finalize_verified() { echo finalize; }; _oc_send_welcome() { echo WELCOME; }`;
  const { out } = household('owner_connect_guided otto; cat "$OTTO.sql"; echo "RESULT=$OWNER_CONNECT_RESULT"', stubs);
  assert.match(out, /gewartet/, 'die verbundene Erika zählt nicht als Erfolg: ' + out);
  assert.match(out, /'person_id'/); assert.match(out, /otto/);
  assert.match(out, /finalize/); assert.doesNotMatch(out, /WELCOME/);
  assert.match(out, /RESULT=connected/);
});
