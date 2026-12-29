// Sollwerte (tool_bench.ts, recorded) mit Namen: Was nur in diesem Lauf gilt, steht in fixtures/shipped als {{Name}}, etwa eine erzeugte
// Kennung, ein Tag, dessen Abstand zu heute wechselt (Monatserster) oder über 60 Tage liegt, oder eine Angabe der Datenbank, die der Ablauf
// nur weiterreicht und die am Kalender hängt (Ausblick). recorded hielte alles davon für fest.
import assert from 'node:assert/strict';
import type { CardSummary, JsonObject } from '../src/types.ts';
import { builtNodes, nodeOf, renderCard } from './tool_bench.ts';
import type { Parked, ToolBench } from './tool_bench.ts';

// Ersetzt wird im JSON-Text: ein Text überall, wo er vorkommt, alles andere als ganzer Wert.
export type Names = Record<string, unknown>;
const forms = (name: string, value: unknown): [token: string, value: string][] => {
  if (value === undefined || value === null || value === '') return [];
  if (typeof value !== 'string') return [[`"{{${name}}}"`, JSON.stringify(value)]];
  const [, y, m, d] = /^(\d{4})-(\d\d)-(\d\d)$/.exec(value) ?? [];
  return [[`{{${name}}}`, JSON.stringify(value).slice(1, -1)], ...(y ? [[`{{${name}|de}}`, `${d}.${m}.${y}`], [`{{${name}|en}}`, `${d}/${m}/${y}`], [`{{${name}|ko}}`, `${y}. ${m}. ${d}.`]] as [string, string][] : [])];
};
const plain = (v: unknown): unknown => JSON.parse(JSON.stringify(v));

// names darf wachsen: Eine Kennung kommt dazu, sobald der Test sie kennt.
export function namedValues(b: ToolBench, names: Names) {
  // Das Längste zuerst: Ein kurzer Text steckt oft in einem längeren.
  const all = (more: Names) => Object.entries({ ...more, ...names }).flatMap(([name, value]) => forms(name, value)).sort(([, x], [, y]) => y.length - x.length);
  const hide = (text: string, more: Names): string => all(more).reduce((out, [token, value]) => {
    // Eine leere Liste oder kurze Zahl stünde auch an Stellen, die nicht gemeint sind.
    if (value === '[]' || value === '{}') return out;
    if (value.length < 7) assert.fail(`${token}: ${value} ist zum Aufzeichnen zu kurz`);
    return out.replaceAll(value, () => token);
  }, text);
  const show = (text: string, more: Names): string => all(more).reduce((out, [token, value]) => out.replaceAll(token, () => value), text);
  // Der Probelauf eines Ablaufs speichert nichts, verbraucht aber laufende Nummern: Ohne den Ablauf hießen die nächsten Zeilen anders.
  async function sameNumbers<T>(built: () => T | Promise<T>): Promise<T> {
    const [{ before }] = await b.admin.many<{ before: string }>("SELECT jsonb_agg(jsonb_build_object('seq', format('%I.%I', schemaname, sequencename), 'last', last_value, 'start', start_value))::text AS before FROM pg_sequences") as [{ before: string }];
    try { return await built(); } finally {
      await b.admin.many('SELECT setval(x.seq::regclass, COALESCE(x.last, x.start), x.last IS NOT NULL) FROM jsonb_to_recordset($1::jsonb) AS x(seq text, last bigint, start bigint)', [before]);
    }
  }
  // more: Namen, die nur für diesen Vergleich gelten.
  const recorded = async <T>(what: string, built: () => T | Promise<T>, more: Names = {}): Promise<T> =>
    JSON.parse(show(JSON.stringify(await b.recorded(hide(what, {}), async () => JSON.parse(hide(JSON.stringify(await sameNumbers(built)), more)) as T)), more)) as T;
  return {
    recorded,
    // Wie ToolBench.sameCard; what benennt den Vergleich, weil dessen Schlüssel die Eingabe samt Kennung enthielte.
    async sameCard(what: string, name: string, ...[input, who, given]: [JsonObject, Parameters<ToolBench['sameCard']>[2]?, Parameters<ToolBench['sameCard']>[3]?]): Promise<Parked> {
      const parked = await b.card(name, input, who);
      const { ctx, request } = parked;
      const pkg = ctx.package;
      const want = await recorded(`${name}: Karte, ${what}`, () => b.shipped(name, { ...input, user_message: ctx.task }, Number(ctx.chatId), given)('Build Approval Summary', 'summary')) as CardSummary;
      for (const lang of ['de', 'en', 'ko']) assert.deepEqual(plain(renderCard(request.summary, pkg, lang)), plain(renderCard(want, pkg, lang)), `${name} (${lang})`);
      assert.equal(request.tier, await b.shippedTier(name), `${name}: Stufe`);
      const { def, workflow } = b.tool(name);
      const action = await recorded(`${name}: Aktion`, () => /The same confirmation card for (.+?) was already/.exec(JSON.stringify(nodeOf(builtNodes(pkg, workflow), 'Return cancelled').parameters))?.[1]);
      assert.equal('action' in def && def.action, action, `${name}: Satz der Aktion`);
      return parked;
    },
  };
}
export type NamedValues = ReturnType<typeof namedValues>;
