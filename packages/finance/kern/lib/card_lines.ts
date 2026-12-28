// Zeilen der Finanz-Karten. Zwilling von packages/finance/build/workflows/hitl_lines.ps1; gleich hält sie test/finance_lib.test.ts.
import type { CardLine, CardValue, JsonObject } from '../../../../provisioning/kern/src/types.ts';

type V = CardValue;
const str = (v: V): string => (v === undefined || v === null ? '' : String(v));

// Eine Karte aus Zeilen, Zeilen-Gruppen und Bedingungen: lines(a, hasRate && b, interestSchedule(…), dbLines(preview)).
export const lines = (...parts: (CardLine | CardLine[] | false | null | undefined)[]): CardLine[] => parts.flat().filter((x): x is CardLine => !!x);
// Fertige Zeilen der fn aus dem Probelauf; sie stehen immer am Ende der Karte.
export const dbLines = (preview: JsonObject): CardLine[] => (preview.card_lines ?? []) as unknown as CardLine[];

// Zahl genannt und nicht 0. Unlesbares zählt als genannt: lieber eine Zeile zu viel als ein versteckter Wert.
export const isSet = (v: V): boolean => str(v) !== '' && Number(str(v).replace(',', '.')) !== 0;

export const eur = (value: V) => ({ kind: 'money' as const, value, currency: 'EUR' });
export const text = (label: string, value: V): CardLine => ({ label, kind: 'text', value });
// Entfällt ohne Wert.
export const opt = (label: string, value: V): CardLine => ({ label, kind: 'text', value, omit_empty: true });
export const tpl = (label: string, value: string | null, params: Record<string, V> = {}): CardLine => ({ label, kind: 'tpl', value, params });
// Ohne Person gehört der Eintrag dem Haushalt.
export const owner = (label: string, name: V): CardLine => tpl(label, name ? 'finance.tpl.plain' : 'finance.value.household', { value: name });

// Abbuchungstag, als Vorlage für tpl mit {day}. empty = was ohne Tag dasteht, null = Leer-Strich.
export const domKey = (day: V, empty: string | null): string | null =>
  str(day) === '-1' ? 'finance.value.last_day_of_month' : str(day) === '-2' ? 'finance.value.second_to_last_day_of_month' : day ? 'finance.tpl.day_of_month' : empty;

const MONTHS: Record<number, string> = { 3: 'quarter', 6: 'half_year', 12: 'year' };
// „vierteljährlich“ statt „alle 3 Monate“, wo es ein Wort gibt.
export function rhythm(label: string, interval: V, unit: V): CardLine {
  const u = str(unit);
  const n = Number(interval || 1);
  const word = n === 1 ? u : u === 'month' ? MONTHS[n] : undefined;
  return tpl(label, word === undefined ? 'finance.tpl.every_unit' : 'finance.tpl.plain', {
    value: { kind: 'enum', value: word ?? u, enum: 'finance.enum.credit_rhythm' },
    interval: n, unit: { kind: 'enum', value: u, enum: 'finance.enum.schedule_unit' },
  });
}

// Zins-Rhythmus eines Kontos, wie ihn die fn speichert; dom = Tag der Gutschrift, pdom = Buchungstag im Folgemonat. Gerechnet wird hier nichts; die erste Gutschrift nennt die Datenbank.
export function interestSchedule(o: { unit: V; interval: V; dom: V; pdom: V; firstCredit: V; conv: V; convReason: V }): CardLine[] {
  const unit = str(o.unit);
  const day = str(o.dom);
  const posting = str(o.pdom);
  const months = Number(o.interval || 1);
  const end = unit === 'year' ? 'year' : unit !== 'month' ? 'period' : months === 1 ? 'month' : MONTHS[months] ?? 'period';
  const credit = day === '-1' ? 'finance.tpl.credit_end' : day !== '' ? 'finance.tpl.credit_on_day' : unit === 'year' ? 'finance.tpl.credit_anniversary'
    : unit === 'month' ? 'finance.tpl.credit_start_day' : 'finance.tpl.credit_continuous';
  const endOf = (value: string) => ({ kind: 'enum', value, enum: 'finance.enum.credit_end' });
  return [
    rhythm('finance.label.credit_rhythm', o.interval, o.unit),
    tpl('finance.label.credit_day', credit, { value: endOf(end), day }),
    tpl('finance.label.credit_day_next_month', posting !== '' ? 'finance.tpl.credit_on_day' : null, { value: endOf('period'), day: posting }),
    { label: 'finance.label.first_credit', kind: 'date', value: o.firstCredit },
    tpl('finance.label.interest_method', 'finance.tpl.interest_method', {
      method: { kind: 'enum', value: o.conv, enum: 'finance.enum.day_count' },
      reason: { kind: 'enum', value: o.convReason, enum: 'finance.enum.interest_reason' },
    }),
  ];
}
