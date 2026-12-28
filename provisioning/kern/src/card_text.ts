// Karten-Texte je Empfänger: Portierung von Get-UiRenderLibJs (scripts/build/lib/build_helpers.ps1) und Get-HitlComposeJs
// (scripts/build/lib/hitl.ps1). Gleichheit mit dem ausgelieferten agent.tool_human_approval prüft test/card_text.test.ts; wer
// hier etwas ändert, ändert es dort mit. Entscheidet nie über Empfänger. Kaputte Werte werfen nie (Rohwert), nur eine fehlende Karten-Art bricht ab.
import { FORMAT_KEYS, KernError } from './types.ts';
import type { ApprovalTier, CardButton, CardChoice, CardKind, CardLine, CardSummary, CardValue, Json, Queryable, ReadContext, RenderedCard, Renderer, UiTexts } from './types.ts';
import { objectPicture } from './card_picture.ts';

export type TextBundle = UiTexts;
// Rückgabe von core.fn_hitl_texts.
export interface HitlTexts { owner: TextBundle; member: (TextBundle & { name: string }) | null; languages: Record<string, string>; today: string }

type Typed = { [key: string]: CardValue };

export function makeRenderer(bundle: TextBundle, languages: Record<string, string>): Renderer {
  const T = bundle.t ?? {};
  const locale = bundle.locale || 'en-GB';
  const has = (k: string | undefined): boolean => k !== undefined && Object.hasOwn(T, k) && T[k] !== k;
  const text = (k: string): string => (has(k) ? T[k]! : String(k));
  const empty = has('core.fmt.empty') ? T['core.fmt.empty']! : '—';
  const isEmpty = (v: unknown): boolean => v === null || v === undefined || v === '';

  // Ein Durchlauf: Ein eingesetzter Wert wird nie erneut nach Platzhaltern durchsucht.
  function fillText(template: string, params?: Record<string, CardValue>): string {
    return String(template).replace(/\{(\w+)\}/g, (_m, name: string) => {
      const p = params && Object.hasOwn(params, name) ? params[name] : undefined;
      if (p === null || p === undefined) return '';
      return typeof p === 'object' ? val(p) : String(p);
    });
  }

  function money(v: CardValue, currency?: string, sign?: boolean, digits?: number, unit?: boolean): string {
    if (isEmpty(v)) return empty;
    const n = Number(v);
    if (!Number.isFinite(n)) return String(v);
    const plus = sign === true && n > 0 ? '+' : '';
    const whole = digits === 0;
    const places = unit === true && n !== 0 && Math.abs(n) < 1 ? Math.min(8, 2 - Math.floor(Math.log10(Math.abs(n)))) : 2;
    // Ohne gültigen Währungscode kein stilles EUR: Zahl und Rohcode.
    if (!(typeof currency === 'string' && /^[A-Za-z]{3}$/.test(currency))) return plus + num(v, whole ? 0 : places) + (isEmpty(currency) ? '' : ` ${String(currency)}`);
    const code = currency.toUpperCase();
    try {
      return plus + n.toLocaleString(locale, { style: 'currency', currency: code, currencyDisplay: 'narrowSymbol',
        ...(whole ? { minimumFractionDigits: 0, maximumFractionDigits: 0 } : places > 2 ? { minimumFractionDigits: 2, maximumFractionDigits: places } : {}) });
    } catch { return `${plus}${String(v)} ${code}`; }
  }

  function date(v: CardValue): string {
    if (isEmpty(v)) return empty;
    const m = /^(\d{4})-(\d{2})-(\d{2})/.exec(String(v));
    if (!m) return String(v);
    try {
      return new Date(Date.UTC(Number(m[1]), Number(m[2]) - 1, Number(m[3])))
        .toLocaleDateString(locale, { timeZone: 'UTC', year: 'numeric', month: '2-digit', day: '2-digit' });
    } catch { return String(v); }
  }

  // Aus dem vollen Datum ohne den Tag gebaut: Intl liefert für {month, year} allein in de „04/2027“ statt „04.2027“.
  function month(v: CardValue, style?: string): string {
    if (isEmpty(v)) return empty;
    const m = /^(\d{4})-(\d{2})$/.exec(String(v));
    if (!m) return String(v);
    const first = new Date(Date.UTC(Number(m[1]), Number(m[2]) - 1, 1));
    try {
      if (style === 'long') return first.toLocaleDateString(locale, { timeZone: 'UTC', month: 'long', year: 'numeric' });
      const parts = new Intl.DateTimeFormat(locale, { timeZone: 'UTC', day: '2-digit', month: '2-digit', year: 'numeric' }).formatToParts(first);
      const d = parts.findIndex((p) => p.type === 'day');
      if (d < 0) return String(v);
      if (d === 0) parts.splice(0, 2); else parts.splice(d - 1, 2);
      return parts.map((p) => p.value).join('');
    } catch { return String(v); }
  }

  // Nachkommastellen, die der Wert selbst trägt, ohne den Null-Schwanz von numeric.
  function decimals(v: CardValue): number {
    const s = String(v).trim();
    const e = /^-?\d+(?:\.(\d+))?e-(\d+)$/i.exec(s);
    if (e) return Math.min(20, (e[1] ?? '').length + Number(e[2]));
    const m = /\.(\d+)$/.exec(s);
    return m ? Math.min(20, m[1]!.replace(/0+$/, '').length) : 0;
  }

  // digits < 0: so viele Stellen, wie der Wert hat (Stückzahlen, nie gerundet).
  function num(v: CardValue, digits?: number, sign?: boolean): string {
    if (isEmpty(v)) return empty;
    const n = Number(v);
    if (!Number.isFinite(n)) return String(v);
    const d = Number(digits) < 0 ? decimals(v) : Math.max(0, Math.min(6, Number(digits) || 0));
    try { return n.toLocaleString(locale, { minimumFractionDigits: d, maximumFractionDigits: d, signDisplay: sign ? 'exceptZero' : 'auto' }); }
    catch { return String(v); }
  }

  function val(x: CardLine | CardValue): string {
    if (isEmpty(x)) return empty;
    if (typeof x !== 'object') return String(x);
    if (Array.isArray(x)) return x.length ? x.map((y) => val(y)).join(', ') : empty;
    const o = x as Typed;
    const v = o.value;
    switch (o.kind) {
      case 'money': return money(v, o.currency as string | undefined, o.sign as boolean | undefined, o.digits as number | undefined, o.unit as boolean | undefined);
      case 'date': return date(v);
      case 'month': return month(v, o.style as string | undefined);
      case 'number': return num(v, o.digits as number | undefined, o.sign as boolean | undefined);
      case 'enum': {
        if (isEmpty(v)) return empty;
        const k = `${String(o.enum)}.${String(v).toLowerCase().replace(/[^a-z0-9_]+/g, '_')}`;
        return has(k) ? T[k]! : String(v);
      }
      case 'bool': return v === true || v === 'true' ? text('core.fmt.yes') : v === false || v === 'false' ? text('core.fmt.no') : empty;
      case 'language': return isEmpty(v) ? empty : languages?.[String(v)] || String(v);
      case 'key': return isEmpty(v) ? empty : has(String(v)) ? T[String(v)]! : String(o.fallback || v);
      case 'tpl': return isEmpty(v) ? empty : fillText(text(String(v)), o.params as Record<string, CardValue> | undefined);
      case 'removed': return text('core.fmt.removed');
      case 'list': return Array.isArray(v) && v.length ? v.map((y) => val(y)).join(', ') : empty;
      case 'account': return isEmpty(o.name) ? empty : isEmpty(o.symbol) ? String(o.name) : `${String(o.symbol)} ${String(o.name)}`;
      default: return isEmpty(v) ? empty : Array.isArray(v) ? v.join(', ') : String(v);
    }
  }

  // label_fallback: lesbarer Ersatz für offene Felder ohne Katalog-Schlüssel.
  const label = (l: CardLine): string => {
    const s = has(l.label) ? T[l.label!]! : String(l.label_fallback || l.label);
    return l.label_params ? fillText(s, l.label_params) : s;
  };
  const msg = (parts: Json): string => (Array.isArray(parts) ? parts : [parts]).filter((p) => !isEmpty(p)).map((p) => val(p)).join(' ');
  const lines = (rows: Json): string => (Array.isArray(rows) ? rows : []).map((l) => (l === null || l === undefined ? '' : Array.isArray(l) ? msg(l) : val(l))).join('\n');
  return {
    lang: bundle.lang, languageLabel: bundle.language_label || bundle.lang || 'en', locale,
    val, fill: (key, params) => fillText(text(key), params), money, date, num, month, has, text, isEmpty, label, msg, lines,
  };
}

// Katalog-Texte für Pakete, in Werkzeugen wie in Zeitplänen. Eigennamen von Sprachen kennt nur das Bündel einer Karte (core.fn_hitl_texts).
export function textAccess(host: Queryable): Pick<ReadContext, 'texts' | 'renderer'> {
  const renderer = (ui: UiTexts): Renderer => makeRenderer(ui, {});
  return {
    renderer,
    texts: async ({ chatId, keys, doc }) => renderer(await host.fn<UiTexts>('core.fn_ui_texts_for', { chat_id: chatId, keys: [...FORMAT_KEYS, ...keys], doc })),
  };
}

// ---- Karte --------------------------------------------------------------------------------------------------------
// Telegram nimmt 4096 Zeichen je Nachricht. Längere Karten: Kopf in Teil 1, Hinweise im letzten Teil (der mit den Knöpfen), getrennt an
// Blöcken (heading = neuer Block), notfalls an Zeilen; eine Einzelzeile über dem Limit wird gekürzt. Nur body verliert nie etwas.
const PART_MAX = 4000;
const PART_TAG = 40;   // Reserve für „Teil n/N“
const KINDS: readonly CardKind[] = ['create', 'change', 'book', 'delete', 'end'];

type Block = { lines: string[]; body: boolean };

function pieces(line: string, max: number): string[] {
  const out: string[] = [];
  let rest = line;
  while (rest.length > max) {
    let at = rest.lastIndexOf(' ', max);
    if (at > 0) { out.push(rest.slice(0, at)); rest = rest.slice(at + 1); continue; }
    at = max;
    const c = rest.charCodeAt(at - 1);
    if (c >= 0xD800 && c <= 0xDBFF) at -= 1;
    out.push(rest.slice(0, at));
    rest = rest.slice(at);
  }
  out.push(rest);
  return out;
}

function readSummary(s: CardSummary, r: Renderer): { head: string; blocks: Block[]; notes: string[] } {
  const blocks: Block[] = [];
  const notes: string[] = [];
  const push = (line: string): void => {
    const last = blocks.at(-1);
    if (!last || last.body) blocks.push({ lines: [line], body: false }); else last.lines.push(line);
  };
  for (const l of (Array.isArray(s.lines) ? s.lines : []).filter(Boolean)) {
    if (l.kind === 'note') { notes.push(r.fill(String(l.value), l.params)); continue; }
    if (l.kind === 'body') {
      if (!r.isEmpty(l.value)) blocks.push({ lines: String(l.value).split(/\r?\n/), body: true });
      continue;
    }
    if (l.kind === 'raw') {
      if (!r.isEmpty(l.value)) push(`• ${typeof l.value === 'object' ? r.val(l.value) : String(l.value)}`);
      continue;
    }
    if (l.kind === 'heading') { blocks.push({ lines: [r.label(l) + (r.isEmpty(l.value) ? ':' : `: ${String(l.value)}`)], body: false }); continue; }
    push(`• ${r.label(l)}: ${r.val(l)}${l.is_default ? ` ${r.text('core.fmt.default_suffix')}` : ''}${r.isEmpty(l.before) ? '' : ` (${r.val(l.before)})`}`);
  }
  return { head: s.title ? r.fill(s.title, s.title_params) : '', blocks, notes };
}

function textParts(sm: ReturnType<typeof readSummary>, prefix: string, hint: string, r: Renderer): string[] {
  const filled = (xs: string[]): string => xs.filter((x) => x !== '').join('\n\n');
  const head = filled([prefix, sm.head]);
  const tail = filled([hint, ...sm.notes]);
  const whole = filled([head, sm.blocks.map((b) => b.lines.join('\n')).join('\n\n'), tail]);
  if (whole.length <= PART_MAX) return [whole];
  const max = PART_MAX - PART_TAG;
  const cut = (s: string): string => (s.length > max ? `${s.slice(0, max - 1)}…` : s);
  const out: string[] = [];
  let cur = cut(head);
  const add = (piece: string, sep: string): void => {
    if (piece === '') return;
    const joined = cur === '' ? piece : cur + sep + piece;
    if (joined.length <= max) { cur = joined; return; }
    if (cur !== '') out.push(cur);
    cur = piece;
  };
  for (const b of sm.blocks) {
    const txt = b.lines.join('\n');
    if (txt.length <= max) { add(txt, '\n\n'); continue; }
    if (b.body) {
      let sep = '\n\n';
      for (const line of b.lines) {
        if (line === '') { sep = '\n\n'; continue; }
        for (const piece of pieces(line, max)) { add(piece, sep); sep = '\n'; }
      }
      continue;
    }
    add(cut(b.lines[0]!), '\n\n');
    for (const line of b.lines.slice(1)) add(cut(line), '\n');
  }
  const end = cut(tail);
  if (end !== '') {
    if (cur !== '' && `${cur}\n\n${end}`.length > max) { out.push(cur); cur = end; } else cur = cur === '' ? end : `${cur}\n\n${end}`;
  }
  if (cur !== '') out.push(cur);
  return out.map((p, i) => `${r.fill('core.hitl.part', { n: i + 1, total: out.length })}\n${p}`);
}

// own = wer gefragt hat; ask = ebenso, danach entscheidet noch der Owner (nach dem Tipp ist nichts gespeichert); co = Zweitfreigabe ohne
// Anpassen (der Owner kennt nur fremde Werte); info = ohne Entscheidung.
type Form = 'own' | 'ask' | 'co' | 'info';
export type CardName = 'owner' | 'co' | 'info' | 'member' | 'member_co';

const NEEDED: Record<ApprovalTier, readonly CardName[]> = {
  owner_info: ['owner', 'member', 'info'], owner_approval: ['owner', 'member_co', 'co'], owner_only: ['owner'], self: ['owner', 'member'],
};

// null = die Stufe braucht diese Karte nie. Fehlt das Mitglieds-Bündel, stehen die Texte des Owners da. unchangedHint sieht nur, wer gefragt
// hat: Ein Mitentscheider hat nichts angepasst.
export function composeCards(summary: CardSummary, texts: HitlTexts, opts: { tier: ApprovalTier; maxImages: number; emoji: string[]; unchangedHint?: boolean }): Record<CardName, RenderedCard | null> {
  const kind = summary?.card_kind;
  if (!KINDS.includes(kind)) throw new KernError('definition', 'card_kind_invalid');
  const gone = kind === 'delete' || kind === 'end';
  const own = summary.approve_key || '';
  const keep = summary.keep_key || '';
  const name = texts.member?.name || '';
  const ownerBundle: TextBundle = texts.owner ?? { lang: 'en', locale: 'en-GB', t: {} };
  const read = (b: TextBundle) => { const r = makeRenderer(b, texts.languages ?? {}); return { b, r, sm: readSummary(summary, r) }; };
  const O = read(ownerBundle);
  const M = texts.member ? read(texts.member) : O;

  function card({ b, r, sm }: typeof O, form: Form): RenderedCard {
    const yes = r.text(own || `core.hitl.btn_${kind}`);
    const no = r.text(form === 'co' ? 'core.hitl.btn_reject' : keep || (gone ? 'core.hitl.btn_keep' : 'core.hitl.cancel'));
    // Satz unter dem Bild zum eigenen Knopf: <pkg>.hitl.btn_x -> <pkg>.hitl.caption_x, sonst der Satz der Art.
    const captionKey = own.replace('.btn_', '.caption_');
    const ownLine = captionKey !== own && r.has(captionKey) ? captionKey : '';
    const button = (choice: CardButton['choice'], text: string): CardButton => ({ choice, text });
    const show = button('t', r.text(summary.lines?.some((l) => l?.detail === true) ? 'core.hitl.show_details' : 'core.list.show_text'));
    const asker = form === 'own' || form === 'ask';
    const adjust = asker && !gone;
    const hint = opts.unchangedHint && asker ? r.text('core.hitl.note_unchanged') : '';
    const buttons = form === 'info' ? [[show]]
      : adjust ? [[button('a', yes), button('e', r.text('core.hitl.btn_adjust'))], [button('d', no), show]]
        : [[button('a', yes), button('d', no)], [show]];
    const requester = form === 'co' ? r.fill('core.hitl.member_requests', { name }) : '';
    const prefix = form === 'info' ? r.fill('core.hitl.member_confirmed', { name }) : requester;
    const line = r.fill(form === 'ask' ? 'core.hitl.caption_member' : ownLine || `core.hitl.caption_${kind}`, { verb: yes.replace(/^[^\p{L}\p{N}]+/u, '') });
    // Der Titel ist teils eine Frage, darum der Punkt nur bei Bedarf.
    const action = /[.?!]$/.test(sm.head) ? sm.head : `${sm.head}.`;
    const caption = form === 'info' ? r.fill('core.hitl.caption_info', { name, action }) : form === 'co' ? r.fill('core.hitl.caption_request', { name, action, line }) : (hint ? `${hint} ` : '') + line;
    const pic = objectPicture(summary, r, { theme: 'light', maxImages: opts.maxImages, stamp: texts.today ? r.date(texts.today) : '', requester, emoji: opts.emoji });
    const offered = new Set(buttons.flat().map((x) => x.choice));
    return {
      lang: b.lang, parts: textParts(sm, prefix, hint, r), buttons, choices: (['a', 'e', 'd', 't'] as (CardChoice | 't')[]).filter((c) => offered.has(c)),
      caption, picture: 'candidates' in pic ? pic.candidates : null,
      outcome: {
        a: form === 'ask' ? r.text('core.hitl.out_member_sent') : r.fill(own ? `${own}_done` : `core.hitl.btn_${kind}_done`, { name }),
        e: adjust ? r.text(`core.hitl.out_adjust_${kind}`) : '',
        d: form === 'co' ? r.fill('core.hitl.btn_reject_done', { name }) : r.text(keep ? `${keep}_done` : `core.hitl.out_decline_${kind}`),
      },
    };
  }
  const build = (n: CardName, side: typeof O, form: Form): RenderedCard | null => (NEEDED[opts.tier]?.includes(n) ? card(side, form) : null);
  return { owner: build('owner', O, 'own'), co: build('co', O, 'co'), info: build('info', O, 'info'), member: build('member', M, 'own'), member_co: build('member_co', M, 'ask') };
}
