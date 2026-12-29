// Notfallmappe (Karte, dann Dokument) und der Zeitplan des Pakets estate. Maßstab der Texte ist der letzte n8n-Ablauf (fixtures/shipped/estate_send_cron.json).
import assert from 'node:assert/strict';
import { after, before, beforeEach, test } from 'node:test';
import { KernError } from '../src/types.ts';
import type { JsonObject, TelegramOut } from '../src/types.ts';
import { cronBench, runCode, shippedSend } from './cron_bench.ts';
import type { CronBench } from './cron_bench.ts';
import { CHILD, mocks, OWNER, PARTNER, STRANGER, text } from './helpers.ts';
import type { Mocks } from './helpers.ts';
import { builtNodes, evaluate, nodeOf, toolBench } from './tool_bench.ts';
import type { ToolBench } from './tool_bench.ts';

let b: ToolBench;
let m: Mocks;
let c: CronBench;
before(async () => { b = await toolBench('estate', 'estate_advisor', { shipped: 'estate_send_cron' }); m = await mocks(); c = cronBench(b, m); });
after(async () => { await m?.stop(); await b?.drop(); });

// ---- Notfallmappe -------------------------------------------------------------------------------------------------
const EXPORT = 'export_emergency_binder';
const TAX_ID = '12345678901';

test('Notfallmappe: Karte wie in n8n; nach dem Ja ein Dokument in der Sprache der Person, der Inhalt steht in keinem Protokoll', async () => {
  await b.admin.fn('estate.fn_set_person_record', { chat_id: String(OWNER), person_id: 'kern_lena', tax_id: TAX_ID });
  await b.sameRefusal(EXPORT, {}, 'Not adult', CHILD);
  await b.sameCard(EXPORT, { mask_sensitive: 'true' });
  await c.setLang(1, 'en');
  const parked = await b.sameCard(EXPORT, {}, PARTNER);
  assert.equal(b.sent.length, 0, 'vor dem Ja geht nichts hinaus');
  assert.deepEqual(await b.commit(parked), { ok: true, sent: true });

  assert.deepEqual(b.sent.map((s) => [s.method, s.chat]), [['sendDocument', String(PARTNER)]]);
  const [file, options] = b.sent[0]!.args as [{ name: string; mime: string; bytes: Buffer }, JsonObject];
  const want = await b.admin.one<{ binder: string }>('SELECT estate.fn_render_emergency_binder($1::jsonb) AS binder', [JSON.stringify({ chat_id: String(PARTNER) })]);
  assert.deepEqual([file.name, file.mime, file.bytes.toString('utf8')], [text('estate.binder.file_name', 'en'), 'text/markdown', want!.binder]);
  assert.deepEqual(options, { caption: text('estate.binder.caption', 'en') });
  assert.ok(want!.binder.includes(TAX_ID) && want!.binder.includes(text('estate.binder.title', 'en')));

  const stored = await b.admin.many("SELECT to_jsonb(r) AS run, (SELECT jsonb_agg(to_jsonb(s)) FROM agent.run_steps s WHERE s.run_id = r.run_id) AS steps FROM agent.runs r WHERE r.run_id = $1", [parked.ctx.runId]);
  const kept = JSON.stringify([parked.request, stored, b.log]);
  assert.ok(kept.includes('write_finished'), 'das Protokoll ist nicht leer');
  for (const secret of [TAX_ID, text('estate.binder.title', 'en')]) assert.ok(!kept.includes(secret), secret);
});

// Abweichung von n8n: Dort liest die Karte nur genau „true“ als verdeckt, das Dokument auch „TRUE“ und „yes“.
test('Notfallmappe: Karte und Dokument sagen bei jeder Schreibweise dasselbe über die Kennnummern', async () => {
  for (const [value, masked] of [['TRUE', true], ['yes', true], ['false', false], ['vielleicht', false]] as const) {
    b.sent.length = 0;
    const parked = await b.card(EXPORT, { mask_sensitive: value });
    assert.equal(parked.request.summary.lines[1]!.value, masked ? 'estate.value.masked' : 'estate.value.fully_visible', value);
    await b.commit(parked);
    assert.equal((b.sent[0]!.args[0] as { bytes: Buffer }).bytes.toString('utf8').includes(TAX_ID), !masked, value);
  }
});

test('Notfallmappe: Scheitert das Senden, hört das Modell nichts von „gesendet“', async () => {
  const tg = { sendDocument: async () => { throw new KernError('telegram', 'tg_502'); } } as unknown as TelegramOut;
  b.alerts.length = 0;
  assert.deepEqual(await b.commit(await b.card(EXPORT, {}, await b.context(OWNER, { tg }))), { ok: false, error: 'send_failed' });
  assert.deepEqual(b.alerts, [`estate:${EXPORT}: tg_502`]);
});

// ---- Zeitplan -----------------------------------------------------------------------------------------------------
const REMIND = 'estate.remind_case_tasks';

beforeEach(() => c.reset());

// Die Nachrichten des gebauten Ablaufs, eine je Empfänger; seine Merker fallen danach wieder weg.
async function shippedReminders() {
  const workflow = 'agent.estate.cron_remind_case_tasks';
  const nodes = builtNodes('estate', workflow);
  const query = async (name: string, $json: JsonObject = {}): Promise<JsonObject> => {
    const { query: sql, options } = nodeOf(nodes, name).parameters;
    return (await b.admin.one<JsonObject>(sql!.replace(/^=/, ''), options?.queryReplacement ? [evaluate(options.queryReplacement, {}, { $json })] : []))!;
  };
  const texts: JsonObject[] = [];
  for (const one of runCode(nodes, 'Split recipients', [await query('Claim due tasks')])) texts.push(await query('Load texts', one));
  await b.admin.many('DELETE FROM core.notification_state');
  return runCode(nodes, 'Build reminder', texts).map((row) => shippedSend('estate', workflow, 'Send reminder', {}, row));
}

test('Fristen im Ereignisfall: eine Nachricht wie in n8n, Dringendes zuerst, Knöpfe für die erste Aufgabe; danach still bis zum dritten Tag, auch die Pause hält sie nicht auf', async () => {
  const tasks = await b.admin.many<{ id: string; title: string }>(`WITH c AS (
      INSERT INTO estate.cases (case_type, subject_person_id, event_date, knowledge_date, bundesland) VALUES ('incapacity', 'kern_lena', current_date - 5, current_date - 5, 'berlin') RETURNING id),
    a AS (INSERT INTO estate.special_assets (asset_type, description) VALUES ('firearm', 'Beispiel-Waffe') RETURNING id)
    INSERT INTO estate.case_tasks (case_id, template_key, subject_ref, phase, title, due_date, hardness)
    SELECT c.id, v.key, CASE v.key WHEN 'secure_firearms' THEN 'asset:' || a.id ELSE '' END, 'immediate', v.title, current_date + v.days, v.hard FROM c, a, (VALUES
      ('secure_firearms', 'Alter Waffen-Titel', -1, 'recommended'), (NULL, 'Kern-Test dringend', 2, 'critical'),
      ('present_patient_directive', 'Alter deutscher Titel', 3, 'optional'), (NULL, 'Kern-Test später', 4, 'critical')) AS v(key, title, days, hard)
    RETURNING id, title`);
  await b.admin.many("INSERT INTO agent.reminder_pause (person_id, until_date) VALUES ('kern_erika', current_date + 7)");
  const firearm = (lang: string) => `• ${text('estate.task.secure_firearms.title', lang)} — Beispiel-Waffe (`;
  for (const [lang, top, starts] of [
    ['de', 'Kern-Test dringend', ['‼️ Kern-Test dringend (', firearm('de'), `· ${text('estate.task.present_patient_directive.title')} (`]],
    ['ko', 'Alter Waffen-Titel', [`${firearm('ko')}${text('estate.dialog.subject_fallback', 'ko')})`]],
  ] as const) {
    const first = tasks.find((t) => t.title === top)!.id;
    await c.setLang(0, lang);
    // Zweite Runde: nur noch eine Aufgabe, und ihre Person hat keinen Namen. c.setLang trägt die Namen wieder ein.
    if (starts.length === 1) {
      await b.admin.many("UPDATE estate.case_tasks SET status = 'not_applicable' WHERE id <> $1", [first]);
      await b.admin.many("UPDATE agent.persons SET full_name = NULL WHERE person_id = 'kern_lena'");
    }
    const want = await b.recorded('Fristen', shippedReminders);
    const { sent } = await c.run(REMIND);
    assert.deepEqual(sent, want, lang);
    assert.deepEqual([sent.length, sent[0]!.chat, sent[0]!.buttons], [1, String(OWNER),
      [[[text('estate.dialog.btn_done', lang), `est:done:${first}`]], [[text('estate.dialog.btn_not_applicable', lang), `est:skip:${first}`]]]], lang);
    const lines = sent[0]!.text.split('\n\n')[0]!.split('\n').slice(1);
    assert.equal(lines.length, starts.length);
    for (const [i, start] of starts.entries()) assert.ok(lines[i]!.startsWith(start), lines[i]);
    const again = await c.run(REMIND);
    assert.deepEqual([again.sent, again.ran], [[], true], 'zweiter Lauf am selben Tag');
    if (lang === 'de') await b.admin.many('DELETE FROM core.notification_state');
  }
  // Etwas weniger als drei Tage, gerechnet ab dem Senden: Ein Lauf, der am dritten Tag früher beginnt, erinnert trotzdem.
  const until = await b.admin.many("SELECT DISTINCT expires_at - last_fired_at BETWEEN interval '2 days 12 hours' AND interval '2 days 12 hours 1 minute' AS ok FROM core.notification_state WHERE source = 'estate'");
  assert.deepEqual(until, [{ ok: true }]);
});

test('Scheitern die Texte, ist nichts vermerkt: Der nächste Lauf meldet dasselbe', async () => {
  await b.admin.many(`WITH c AS (INSERT INTO estate.cases (case_type, subject_person_id, event_date, knowledge_date, bundesland) VALUES ('incapacity', 'kern_kim', current_date, current_date, 'berlin') RETURNING id)
    INSERT INTO estate.case_tasks (case_id, phase, title, due_date) SELECT id, 'immediate', 'Kern-Test ohne Texte', current_date FROM c`);
  await b.admin.many('ALTER FUNCTION core.fn_ui_texts_for(jsonb) RENAME TO fn_ui_texts_for_weg');
  const broken = await c.run(REMIND);
  await b.admin.many('ALTER FUNCTION core.fn_ui_texts_for_weg(jsonb) RENAME TO fn_ui_texts_for');
  assert.deepEqual([broken.ran, broken.sent, broken.alarms.length, await c.latches('estate')], [false, [], 1, []]);
  const next = await c.run(REMIND);
  assert.deepEqual([next.ran, next.sent.length], [true, 1]);
});

test('Fristen, zwei Empfänger: jeder in seiner Sprache. Einer nicht erreichbar: Nur seine Aufgaben kommen wieder, der Lauf endet als Fehler; ist niemand übrig, geht die Frist an den Chat des Owners', async () => {
  await b.admin.many('DELETE FROM estate.cases');
  await b.admin.many(`UPDATE agent.core_contexts SET metadata = jsonb_set(metadata, '{facts,persons}', (metadata #> '{facts,persons}') || $1::jsonb) WHERE name = 'family'`,
    [JSON.stringify({ person_id: 'kern_mia', first_name: 'Mia', last_name: 'Beispiel', role: 'partner', birth_date: '1950-02-02', telegram_user_id: STRANGER, language: 'de', as_of: '2026-06-11' })]);
  await c.setLang(1, 'en');
  // Erika ist selbst betroffen, also bekommt der Ansprechpartner des Falls die Fristen.
  const add = async (subject: string, contact: string | null) => (await b.admin.one<{ id: string }>(`WITH c AS (
      INSERT INTO estate.cases (case_type, subject_person_id, event_date, knowledge_date, bundesland, contact_person_id) VALUES ('incapacity', $1, current_date, current_date, 'berlin', $2) RETURNING id)
    INSERT INTO estate.case_tasks (case_id, phase, title, due_date) SELECT id, 'immediate', 'Kern-Test für ' || $1, current_date FROM c RETURNING id`, [subject, contact]))!.id;
  const [toLena, toMia] = [await add('kern_erika', 'kern_lena'), await add('kern_kim', 'kern_mia')];
  const want = await b.recorded('Fristen', shippedReminders);
  assert.deepEqual(want.map((s) => [s.chat, s.buttons[0]![0]![0]]), [[String(PARTNER), text('estate.dialog.btn_done', 'en')], [String(STRANGER), text('estate.dialog.btn_done')]]);
  await b.admin.many('CREATE TABLE agent.estate_advisor_chat_memory (id serial PRIMARY KEY, session_id varchar(255) NOT NULL, message jsonb NOT NULL)');
  const told = async () => (await b.admin.many<{ chat: string }>("SELECT session_id AS chat FROM agent.estate_advisor_chat_memory WHERE message::text LIKE '%estate.dialog.case_tasks_title%' ORDER BY id")).map((r) => r.chat);

  // Scheitert nur der Merker nach dem Senden, bekommt auch der Zweite seine Nachricht.
  await b.admin.many('ALTER FUNCTION core.fn_notify_commit(text, text, interval) RENAME TO fn_notify_commit_weg');
  const unmarked = await c.run(REMIND);
  await b.admin.many('ALTER FUNCTION core.fn_notify_commit_weg(text, text, interval) RENAME TO fn_notify_commit');
  assert.deepEqual([unmarked.sent, unmarked.ran, unmarked.rows.some((r) => r.event === 'db_error')], [want, true, true]);
  for (const table of ['core.notification_state', 'agent.estate_advisor_chat_memory']) await b.admin.many(`DELETE FROM ${table}`);

  await m.tgSwitch('fail', { method: 'sendMessage', times: 1 });
  const broken = await c.run(REMIND);
  assert.deepEqual([broken.sent, broken.ran, broken.code, broken.alarms], [want, false, 'case_reminder_unsent', [`cron ${REMIND} case_reminder_unsent`]]);
  assert.deepEqual([await c.latches('estate'), await told()], [[`case_task:${toMia}`], [String(STRANGER)]]);

  const next = await c.run(REMIND);
  assert.deepEqual([next.sent, next.ran], [[want[0]], true]);
  assert.deepEqual([await c.latches('estate'), await told()], [[toLena, toMia].map((id) => `case_task:${id}`).sort(), [String(STRANGER), String(PARTNER)]]);

  for (const person of ['kern_lena', 'kern_mia']) await add(person, null);
  await b.admin.many('DELETE FROM core.notification_state');
  const alone = await b.recorded('Fristen', shippedReminders);
  assert.deepEqual([alone.length, alone[0]!.chat], [1, String(OWNER)]);
  assert.deepEqual((await c.run(REMIND)).sent, alone);
});

test('Schalter aus: Er läuft nicht und vermerkt nichts', async () => {
  await c.setConfig('cron_enable', 'remind_case_tasks', 'false');
  const { sent, ran, rows } = await c.run(REMIND);
  assert.deepEqual([sent, ran, rows.find((r) => r.event === 'schedule_skipped')?.fields.reason, await c.latches('estate')], [[], false, 'switched_off', []]);
});
