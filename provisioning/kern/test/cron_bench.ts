// Werkbank für die Zeitpläne der Pakete: ein fälliger Termin über den echten Zeitplaner, Telegram- und Modell-Zugang.
import assert from 'node:assert/strict';
import { join } from 'node:path';
import type { Db, HttpClient, PackageName, Queryable } from '../src/types.ts';
import { collectLog, kern, OWNER, REPO, runSql, waitingAlarms } from './helpers.ts';
import type { Mocks, TgCall } from './helpers.ts';
import { keyWatch } from './tool_bench.ts';
import type { Recorder } from './recorder.ts';

// Ein Fall aus tests/agent/<Paket>/cron_text_cases.json. expect_keys: Sätze des Katalogs im Text, expect_buttons: Aufschriften, expect_data: Anfänge der Knopf-Daten.
export interface TextCase {
  id: string; workflow?: string; recipient?: 'owner' | 'person:lena'; owner_lang?: string; cron_enable?: string; tg_fail?: string; seed_sql: string[]; reset_sql: string[];
  expect_keys?: string[]; expect_buttons?: string[]; expect_data?: string[]; expect_sql?: { sql: string; expect: string }[];
}

// Gesendete Nachrichten in lesbarer Form; bei einem Bild ist text seine Unterschrift.
export const readable = (calls: readonly TgCall[]) => calls.map(({ method, body }) => {
  const raw = body.reply_markup;
  const markup = (typeof raw === 'string' ? JSON.parse(raw) : raw ?? {}) as { inline_keyboard?: { text: string; callback_data: string }[][] };
  return { method, chat: String(body.chat_id), text: String(body.text ?? body.caption), ...(body.disable_notification ? { silent: true } : {}),
    buttons: (markup.inline_keyboard ?? []).map((row) => row.map((x) => [x.text, x.callback_data])) };
});
export type Message = ReturnType<typeof readable>[number];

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
      const k = await kern({ ...o, ...(painter ? { cardUrl: painter.url } : {}), db: watched.db, packagesDir: join(REPO, 'packages'), crons: [key], mocks: m, log });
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
    latches: async (source: string): Promise<string[]> =>
      (await admin.many<{ key: string }>("SELECT key FROM core.notification_state WHERE source = $1 AND state = 'fired' ORDER BY key", [source])).map((r) => r.key),
  };
}
export type CronBench = ReturnType<typeof cronBench>;
