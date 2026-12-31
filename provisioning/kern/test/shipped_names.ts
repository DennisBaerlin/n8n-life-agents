// Sollwerte (tool_bench.ts, recorded) mit Namen: Was nur in diesem Lauf gilt, steht in fixtures/shipped als {{Name}}, etwa eine erzeugte
// Kennung, ein Tag, dessen Abstand zu heute wechselt (Monatserster) oder über 60 Tage liegt, oder eine Angabe der Datenbank, die am Kalender
// hängt (Ausblick). recorded hielte alles davon für fest.
import assert from 'node:assert/strict';
import type { CardSummary, JsonObject } from '../src/types.ts';
import { renderCard } from './tool_bench.ts';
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
  // more: Namen, die nur für diesen Vergleich gelten.
  const recorded = async <T = JsonObject>(what: string, more: Names = {}): Promise<T> => JSON.parse(show(JSON.stringify(await b.recorded(hide(what, {}))), more)) as T;
  return {
    recorded,
    // Wie ToolBench.sameCard; what benennt den Vergleich, weil dessen Schlüssel die Eingabe samt Kennung enthielte.
    async sameCard(what: string, name: string, input: JsonObject, who?: Parameters<ToolBench['sameCard']>[2]): Promise<Parked> {
      const parked = await b.card(name, input, who);
      const { ctx: { package: pkg }, request } = parked;
      const want = await recorded<CardSummary>(`${name}: Karte, ${what}`);
      for (const lang of ['de', 'en', 'ko']) assert.deepEqual(plain(renderCard(request.summary, pkg, lang)), plain(renderCard(want, pkg, lang)), `${name} (${lang})`);
      assert.equal(request.tier, await b.shippedTier(name), `${name}: Stufe`);
      const { def } = b.tool(name);
      const action = await recorded<string>(`${name}: Aktion`);
      assert.equal('action' in def && def.action, action, `${name}: Satz der Aktion`);
      return parked;
    },
  };
}
export type NamedValues = ReturnType<typeof namedValues>;
