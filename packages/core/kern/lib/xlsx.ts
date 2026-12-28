// Erstes Blatt einer Excel-Mappe (.xlsx) als Raster aus Text-Zellen, wie der Knoten Read sheet aus
// packages/core/build/workflows/tools/fetch_telegram_file.ps1. Alles, was nicht dazugehört, ist ein Fehler: Der Aufrufer lehnt die Datei ab.
import { inflateRawSync } from 'node:zlib';

// Der Dienst hat wenig Arbeitsspeicher, und eine kleine Datei kann sich auf beliebig viel entpacken. MAX_CELLS gilt dem Raster samt Lücken
// (eine einzelne Zelle weit rechts unten), MAX_ITEMS allem, was die Datei aufzählt.
const MAX_UNPACKED = 25 * 1024 * 1024;
const MAX_CELLS = 2_000_000;
const MAX_ITEMS = 500_000;
const bad = (why: string): never => { throw new Error(`xlsx: ${why}`); };
const add = <T>(list: T[], item: T): void => { if (list.push(item) > MAX_ITEMS) bad('too many items'); };

// ---- ZIP ----------------------------------------------------------------------------------------------------------
function unzip(bytes: Buffer): (name: string) => string | null {
  const end = bytes.lastIndexOf('PK\x05\x06', undefined, 'latin1');
  if (end < 0) bad('no directory');
  const entries = new Map<string, { method: number; size: number; at: number }>();
  let at = bytes.readUInt32LE(end + 16);
  for (let n = bytes.readUInt16LE(end + 10); n > 0; n--) {
    if (bytes.readUInt32LE(at) !== 0x02014b50) bad('directory entry');
    if (bytes.readUInt16LE(at + 8) & 1) bad('encrypted');
    const nameEnd = at + 46 + bytes.readUInt16LE(at + 28);
    entries.set(bytes.toString('utf8', at + 46, nameEnd), { method: bytes.readUInt16LE(at + 10), size: bytes.readUInt32LE(at + 20), at: bytes.readUInt32LE(at + 42) });
    at = nameEnd + bytes.readUInt16LE(at + 30) + bytes.readUInt16LE(at + 32);
  }
  let left = MAX_UNPACKED;
  return (name) => {
    const entry = entries.get(name);
    if (!entry) return null;
    if (bytes.readUInt32LE(entry.at) !== 0x04034b50) bad('file header');
    const from = entry.at + 30 + bytes.readUInt16LE(entry.at + 26) + bytes.readUInt16LE(entry.at + 28);
    const packed = bytes.subarray(from, from + entry.size);
    // 0 = ungepackt, 8 = deflate. Die Grenze gilt schon beim Entpacken, nicht erst danach.
    const plain = entry.method === 8 ? inflateRawSync(packed, { maxOutputLength: Math.max(left, 1) }) : entry.method === 0 ? packed : bad('packing method');
    left -= plain.length;
    if (left < 0) bad('too large');
    return plain.toString('utf8');
  };
}

// ---- XML ----------------------------------------------------------------------------------------------------------
// Jeder Ausdruck hier und weiter unten geht in einem Zug über beliebigen Text. Einer, der an jeder Stelle neu ansetzt, hielte bei einer
// winzigen, absichtlich gebauten Mappe den ganzen Dienst minutenlang an.
const NAMED: Record<string, string> = { amp: '&', lt: '<', gt: '>', quot: '"', apos: "'" };
// _x000D_ ist die Schreibweise von Excel für Steuerzeichen.
const decode = (s: string): string => s.replace(/&(?:#x([\da-f]+)|#(\d+)|(\w+));|_x([\da-f]{4})_/gi, (all, hex, dec, name, own) =>
  name ? NAMED[name] ?? all : String.fromCodePoint(parseInt(hex ?? dec ?? own, dec ? 10 : 16))).replace(/\r\n/g, '\n');
const attribute = (attributes: string, name: string): string | undefined => {
  const m = new RegExp(`(?:^|[\\s:])${name}\\s*=\\s*(?:"([^"]*)"|'([^']*)')`).exec(attributes);
  return m ? decode(m[1] ?? m[2]!) : undefined;
};

// Jede Marke der Reihe nach, ohne Namensraum; die Vorausschau beendet den Namen eindeutig. text = was unmittelbar vor ihr steht.
interface Mark { name: string; closing: boolean; empty: boolean; attributes: string; text: string }
function* marks(xml: string): Generator<Mark> {
  let last = 0;
  for (const m of xml.matchAll(/<(\/?)(?:[\w.-]+:)?([\w.-]+)(?=[\s/>])([^<>"']*(?:"[^"]*"[^<>"']*|'[^']*'[^<>"']*)*)>/g)) {
    yield { closing: m[1] === '/', name: m[2]!, attributes: m[3]!, empty: m[3]!.endsWith('/'), text: xml.slice(last, m.index) };
    last = m.index + m[0].length;
  }
}

// ---- Mappe --------------------------------------------------------------------------------------------------------
// Vergebene Nummern der Datums-Formate, auch die ostasiatischen.
const isDateNumber = (id: number): boolean => (id >= 14 && id <= 22) || (id >= 27 && id <= 36) || (id >= 45 && id <= 47) || (id >= 50 && id <= 58);
// Buchstaben in Anführungszeichen, Klammern oder hinter einem Vorzeichen sind Text; nur [h], [m] und [s] zählen Zeit.
const isDateCode = (code: string): boolean => /\[(h+|m+|s+)\]/i.test(code) || /[dmyhs]/i.test(code.replace(/"[^"]*"|\[[^\]]*(?:\]|$)|[\\_*]./g, ''));

// Je Stil, ob eine Zahl darin ein Datum ist.
function dateStyles(xml: string): boolean[] {
  const own = new Map<string, boolean>();
  const styles: boolean[] = [];
  let inCells = false;
  for (const m of marks(xml)) {
    if (m.name === 'numFmt') own.set(attribute(m.attributes, 'numFmtId') ?? '', isDateCode(attribute(m.attributes, 'formatCode') ?? ''));
    else if (m.name === 'cellXfs') inCells = !m.closing;
    else if (m.name === 'xf' && inCells && !m.closing) {
      const id = attribute(m.attributes, 'numFmtId') ?? '0';
      add(styles, own.get(id) ?? isDateNumber(Number(id)));
    }
  }
  return styles;
}

function sharedStrings(xml: string): string[] {
  const all: string[] = [];
  let phonetic = false;
  for (const m of marks(xml)) {
    if (m.name === 'si' && !m.closing) add(all, '');
    else if (m.name === 'rPh') phonetic = !m.closing && !m.empty;
    else if (m.name === 't' && m.closing && !phonetic) all[all.length - 1] += decode(m.text);
  }
  return all;
}

// Excel zählt den 29. Februar 1900 mit, den es nicht gab: Tag 60 ist kein Datum, davor fehlt einer.
function numberText(value: number, isDate: boolean, date1904: boolean): string {
  if (!isDate) return String(value);
  const day = date1904 ? value + 1462 : value;
  if (day >= 60 && day < 61) return String(day);
  // Einzeln malgenommen wie im Knoten: Sonst weicht eine krumme Uhrzeit um eine Tausendstelsekunde ab.
  return new Date((day > 60 ? day : day + 1) * 24 * 60 * 60 * 1000 + Date.UTC(1899, 11, 30)).toISOString();
}

const columnOf = (ref: string): number => [...(/^[A-Z]+/.exec(ref)?.[0] ?? bad('cell address'))].reduce((n, c) => n * 26 + c.charCodeAt(0) - 64, 0) - 1;

function rowsOf(xml: string, strings: string[], isDate: boolean[], date1904: boolean): string[][] {
  const cells: { row: number; column: number; text: string }[] = [];
  let [firstRow, lastRow, firstColumn, lastColumn] = [Infinity, -1, Infinity, -1];
  let [row, column, type, style] = [-1, -1, 'n', 0];
  let value: string | null = null;
  let phonetic = false;
  const finish = (): void => {
    if (value === null) return;
    if (type === 's') value = strings[Number(value)] ?? bad('string number');
    else if (type === 'b') value = String(/^(1|true)$/.test(value));
    // Ein Fehlerwert der Tabelle ist eine leere Zelle.
    else if (type === 'e') value = '';
    else if (type === 'd') value = new Date(/^[^T]*T.*(Z|[+-]\d\d:\d\d)$/.test(value) || !value.includes('T') ? value : `${value}Z`).toISOString();
    else if (type === 'n') { if (!value.trim()) return; value = numberText(Number(value), isDate[style] ?? false, date1904); }
    add(cells, { row, column, text: value });
    firstColumn = Math.min(firstColumn, column);
    lastColumn = Math.max(lastColumn, column);
  };
  for (const m of marks(xml)) {
    if (m.name === 'dimension') {
      // Beginnt das Blatt laut Datei links oder über der ersten Zelle, bleiben die leeren Spalten und Zeilen davor stehen.
      const [, from, line] = /^([A-Z]+)(\d+):/.exec(attribute(m.attributes, 'ref') ?? '') ?? [];
      if (from) { firstColumn = columnOf(from); firstRow = Number(line) - 1; }
    } else if (m.name === 'row' && !m.closing) {
      row = Number(attribute(m.attributes, 'r') ?? row + 2) - 1;
      column = -1;
      firstRow = Math.min(firstRow, row);
      lastRow = Math.max(lastRow, row);
    } else if (m.name === 'c' && !m.closing) {
      const ref = attribute(m.attributes, 'r');
      column = ref ? columnOf(ref) : column + 1;
      type = attribute(m.attributes, 't') ?? 'n';
      style = Number(attribute(m.attributes, 's') ?? 0);
      value = null;
    } else if (m.name === 'c') finish();
    else if (m.name === 'is' && !m.closing) value = '';
    else if (m.name === 'rPh') phonetic = !m.closing && !m.empty;
    else if (m.closing && (m.name === 'v' || (m.name === 't' && type === 'inlineStr' && !phonetic))) value = (m.name === 't' ? value ?? '' : '') + decode(m.text);
  }
  if (!cells.length) return [];
  const width = lastColumn - firstColumn + 1;
  const height = lastRow - firstRow + 1;
  if (!(width * height <= MAX_CELLS)) bad('too many cells');
  const rows = Array.from({ length: height }, () => Array<string>(width).fill(''));
  for (const c of cells) rows[c.row - firstRow]![c.column - firstColumn] = c.text;
  return rows;
}

export function readXlsx(bytes: Buffer): string[][] {
  const part = unzip(bytes);
  const must = (name: string): string => part(name) ?? bad(`${name} missing`);
  const files = new Map<string, string>();
  const byType: Record<string, string> = {};
  for (const { name, closing, attributes } of marks(must('xl/_rels/workbook.xml.rels'))) {
    if (name !== 'Relationship' || closing) continue;
    const target = attribute(attributes, 'Target') ?? '';
    const file = target.startsWith('/') ? target.slice(1) : `xl/${target}`;
    files.set(attribute(attributes, 'Id') ?? '', file);
    byType[(attribute(attributes, 'Type') ?? '').split('/').pop()!] = file;
  }
  let first: string | undefined;
  let date1904 = false;
  for (const { name, closing, attributes } of marks(must('xl/workbook.xml'))) {
    if (name === 'workbookPr') date1904 = /^(1|true)$/.test(attribute(attributes, 'date1904') ?? '');
    else if (name === 'sheet' && !closing) first ??= files.get(attribute(attributes, 'id') ?? '');
  }
  if (!first) bad('no sheet');
  const optional = (type: string): string => (byType[type] && part(byType[type])) || '';
  return rowsOf(must(first!), sharedStrings(optional('sharedStrings')), dateStyles(optional('styles')), date1904);
}
