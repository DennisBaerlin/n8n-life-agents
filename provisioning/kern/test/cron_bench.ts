// Werkbank für die Zeitpläne der Pakete: ein fälliger Termin über den echten Zeitplaner, Telegram- und Modell-Zugang, daneben die Knoten
// des gebauten n8n-Ablaufs als Maßstab.
import assert from 'node:assert/strict';
import { join } from 'node:path';
import type { Db, HttpClient, JsonObject, PackageName, Queryable } from '../src/types.ts';
import { collectLog, kern, OWNER, REPO, runSql, waitingAlarms } from './helpers.ts';
import type { Mocks, TgCall } from './helpers.ts';
import { builtNodes, evaluate, keyWatch, nodeOf, nodeView } from './tool_bench.ts';
import type { Items, Node } from './tool_bench.ts';
import type { Recorder } from './recorder.ts';

// Ein Fall aus tests/agent/<Paket>/cron_text_cases.json. expect_keys: Sätze des Katalogs im Text, expect_buttons: Aufschriften, expect_data: Anfänge der Knopf-Daten.
export interface TextCase {
  id: string; workflow?: string; recipient?: 'owner' | 'person:lena'; owner_lang?: string; cron_enable?: string; tg_fail?: string; seed_sql: string[]; reset_sql: string[];
  expect_keys?: string[]; expect_buttons?: string[]; expect_data?: string[]; expect_sql?: { sql: string; expect: string }[];
}

// Ein Code-Knoten mit vorgegebenen Eingaben: input = Ausgabe des Knotens davor, items = Ausgaben der Knoten, die er beim Namen liest.
export function runCode(nodes: Node[], name: string, input: JsonObject[], items: Items = {}): JsonObject[] {
  const { jsCode, mode } = nodeOf(nodes, name).parameters;
  const code = new Function('$', '$input', '$json', jsCode ?? assert.fail(`${name} ist kein Code-Knoten`));
  const run = (i: number) => [code((from: string) => nodeView(items, from, i), nodeView({ $input: input }, '$input', i), input[i])].flat() as { json: JsonObject }[];
  return (mode === 'runOnceForEachItem' ? input.flatMap((_, i) => run(i)) : run(0)).map((item) => item.json);
}

interface SendParameters { chatId: string; text: string; additionalFields: { disable_notification?: boolean | string }; inlineKeyboard: { rows: { row: { buttons: { text: string; additionalFields: { callback_data: string } }[] } }[] } }
// Die Nachricht, die ein gebauter Sende-Knoten mit diesen Ausgaben der Knoten davor schickte, in der Form von run().sent.
export function shippedSend(pkg: PackageName, workflow: string, node: string, items: Items, $json: JsonObject = {}) {
  const p = nodeOf(builtNodes(pkg, workflow), node).parameters as unknown as SendParameters;
  // Auch fester Text mit Ausdrücken darin, wie =est:done:{{ … }}.
  const value = (v: string): string => (/^=(?!\{\{)/.test(v) ? v.slice(1).replace(/\{\{[\s\S]*?\}\}/g, (code) => value(`=${code}`)) : String(evaluate(v, items, { $json })));
  // Das Fenster aus reset() ist offen: Ohne Ton kommt nur, was es unabhängig von der Uhr tut.
  const silent = p.additionalFields.disable_notification;
  const mute = typeof silent === 'string'
    ? evaluate(silent.replace('__CFG_GENERAL_REMINDERS_FROM__', '0').replace('__CFG_GENERAL_REMINDERS_UNTIL__', '24'), items, { $json, $now: { hour: 12 } }) : silent;
  return {
    // n8n sendet mit Formatierung und schützt deren Zeichen; der Kern sendet reinen Text.
    method: 'sendMessage', chat: value(p.chatId).replace('__OWNER_CHAT_ID__', String(OWNER)), text: value(p.text).replace(/\\([_*`[])/g, '$1'),
    ...(mute ? { silent: true } : {}),
    buttons: p.inlineKeyboard.rows.map(({ row }) => row.buttons.map((b) => [value(b.text), value(b.additionalFields.callback_data)])),
  };
}

// Gesendete Nachrichten in lesbarer Form; bei einem Bild ist text seine Unterschrift.
export const readable = (calls: readonly TgCall[]) => calls.map(({ method, body }) => {
  const raw = body.reply_markup;
  const markup = (typeof raw === 'string' ? JSON.parse(raw) : raw ?? {}) as { inline_keyboard?: { text: string; callback_data: string }[][] };
  return { method, chat: String(body.chat_id), text: String(body.text ?? body.caption), ...(body.disable_notification ? { silent: true } : {}),
    buttons: (markup.inline_keyboard ?? []).map((row) => row.map((x) => [x.text, x.callback_data])) };
});

// painter: startRecorder() ohne Adresse spielt den Bild-Maler; ohne die Angabe malt niemand, und jede Nachricht kommt als Text.
export function cronBench({ db, admin }: { db: Db; admin: Queryable }, m: Mocks, { painter, ...o }: { secrets?: Record<string, string>; http?: HttpClient; painter?: Recorder } = {}) {
  const setConfig = (category: string, key: string, value: string) => admin.many('UPDATE core.config SET value = $3 WHERE category = $1 AND key = $2', [category, key, value]);
  // person: Stelle in der Familie von household().
  const setLang = (person: number, lang: string) => admin.many(
    "UPDATE agent.core_contexts SET metadata = jsonb_set(metadata, ARRAY['facts', 'persons', $1, 'language'], to_jsonb($2::text)) WHERE name = 'family'", [String(person), lang]);
  const forget = async (...tables: string[]) => { for (const table of tables) await admin.many(`DELETE FROM ${table}`); };
  const alarms = () => waitingAlarms(admin);
  return {
    setConfig, setLang,
    // Für beforeEach. Auch offene Läufe der Tests davor: Der Zeitplaner beendete sie sonst mit einer Nachricht.
    async reset() {
      await forget('agent.runs', 'agent.morning_notes', 'core.notification_state', 'core.proactive_budget', 'agent.reminder_pause');
      await setLang(0, 'de');
      await setConfig('general', 'reminders_from', '0');
      await setConfig('general', 'reminders_until', '24');
      await m.scenarios([]);
    },
    // key = Paket und Dateiname. sent = jede Nachricht dieses Laufs, ohne die Störungen: Die warten als alarms („Ort Code“) auf die Morgen-Nachricht; bei einem Bild ist text seine Unterschrift. painted = Aufträge an den Maler.
    async run(key: `${PackageName}.${string}`) {
      const [messages, models, pictures] = [m.tgCalls().length, m.modelCalls().length, painter?.calls.length ?? 0];
      const waiting = (await alarms()).length;
      const { log, rows } = collectLog();
      const watched = keyWatch(db, log);
      const k = await kern({ ...o, ...(painter ? { cardUrl: painter.url } : {}), db: watched.db, packagesDir: join(REPO, 'packages'), agents: [], crons: [key], mocks: m, log });
      try {
        const cron = k.registry.crons.get(key) ?? assert.fail(`${key} nicht geladen: ${JSON.stringify(k.registry.problems)}`);
        await admin.many("UPDATE core.config SET value = '* * * * *' WHERE package = $1 AND category = 'schedule' AND key = $2", [cron.package, cron.def.scheduleKey]);
        await forget('core.schedule_state');
        await admin.many("INSERT INTO core.schedule_state (key, last_due_at) VALUES ($1, now() - interval '1 hour')", [key]);
        await k.scheduler.tick();
      } finally { await k.stop({ waitMs: 0 }); await watched.db.close(); }
      assert.deepEqual(await watched.unread(), []);
      const sent = readable(m.tgCalls().slice(messages));
      return { sent, alarms: (await alarms()).slice(waiting), painted: (painter?.calls ?? []).slice(pictures).map((c) => c.body), rows, prompts: m.modelCalls().slice(models), code: rows.find((r) => r.event === 'schedule_error')?.fields.code, ran: rows.some((r) => r.event === 'schedule_run') };
    },
    // Spielt work in der Ausgangslage eines Falls; danach ist sie wieder weg. lena heißt in der Familie der Werkbank anders.
    async inCase(one: TextCase, work: () => Promise<void>): Promise<void> {
      const own = (sql: string): string => sql.replaceAll("'lena'", "'kern_lena'").replaceAll('__OWNER_UID__', String(OWNER));
      const reset = async () => { for (const sql of one.reset_sql) await runSql(db, own(sql)); };
      await reset();
      for (const sql of one.seed_sql) await runSql(db, own(sql));
      try {
        await work();
        for (const { sql, expect } of one.expect_sql ?? []) {
          const got = Object.values((await admin.one(own(sql)))!)[0];
          // psql schreibt Wahrheitswerte als t und f.
          assert.equal(typeof got === 'boolean' ? String(got)[0] : String(got), expect, `${one.id}: ${sql}`);
        }
      } finally { await reset(); }
    },
    // Was der gebaute Ablauf core.cron_morning jetzt schickte, ohne die Fragen. Die Datenbank steht danach wie vorher.
    async shippedMorning() {
      const [flow, sender] = [builtNodes('core', 'core.cron_morning'), builtNodes('core', 'core.sub_send_messages')];
      let row: JsonObject | null = null;
      await db.tx('host', async (q) => {
        row = await q.one<JsonObject>(nodeOf(flow, 'Claim morning').parameters.query!.replace(/^=/, ''));
        throw new Error('zurück');
      }).catch((err: unknown) => { if (!row) throw err; });
      type Built = { chat_id: string; html: string; buttons: { text: string; data: string }[]; shape: string; pic: { caption: string; rows: { text: string; data: string }[][] } | null };
      const pairs = (rows: { text: string; data: string }[][]) => rows.map((r) => r.map((x) => [x.text, x.data]));
      return runCode(flow, 'Split people', [row!]).flatMap((person) => {
        const parts = (JSON.parse(String(person.messages)) as { parts?: unknown[] }[])[0]?.parts?.length;
        return (runCode(sender, 'Split messages', [person], { Start: person }) as unknown as Built[]).map(({ chat_id: chat, html, buttons, shape, pic }) => {
          if (painter && pic) return { method: 'sendPhoto', chat, text: pic.caption, buttons: pairs(pic.rows) };
          const left = [...buttons];
          return { method: 'sendMessage', chat, buttons: pairs(shape === '0' ? [] : shape.split('+').map((n) => left.splice(0, Number(n)))),
            // Ohne parts sendet der Kern reinen Text.
            text: parts ? html : html.replaceAll('&lt;', '<').replaceAll('&gt;', '>').replaceAll('&amp;', '&') };
        });
      });
    },
    latches: async (source: string): Promise<string[]> =>
      (await admin.many<{ key: string }>("SELECT key FROM core.notification_state WHERE source = $1 AND state = 'fired' ORDER BY key", [source])).map((r) => r.key),
    // Nachricht des gebauten Ablaufs aus seiner eigenen Abfrage und seinem eigenen Knoten; seine Merker fallen danach wieder weg.
    async shipped(pkg: PackageName, workflow: string, read: string, build: string): Promise<JsonObject> {
      const nodes = builtNodes(pkg, workflow);
      const row = await admin.one<JsonObject>(nodeOf(nodes, read).parameters.query!.replace(/^=/, ''));
      await forget('core.notification_state', 'core.proactive_budget');
      return runCode(nodes, build, [row ?? assert.fail(`${read}: keine Zeile`)])[0]!;
    },
  };
}
export type CronBench = ReturnType<typeof cronBench>;
