// Excel-Leser: die Vorlagen der Fälle ic44a bis ic44h und eine selbst gebaute Mappe. Die erwarteten Werte der Mappe stammen aus einem Lauf der
// Bibliothek, die der n8n-Knoten Read sheet benutzt (Abbild n8n 2.50.19, Optionen des Knotens).
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { test } from 'node:test';
import { deflateRawSync } from 'node:zlib';
import { readTableFile, readTelegramFiles } from '../../../packages/core/kern/lib/telegram_files.ts';
import { readXlsx } from '../../../packages/core/kern/lib/xlsx.ts';
import type { ReadContext } from '../src/types.ts';
import { REPO } from './helpers.ts';

const TYPE = 'http://schemas.openxmlformats.org/officeDocument/2006/relationships';
const PACKAGE = 'http://schemas.openxmlformats.org/package/2006';
const MAIN = 'http://schemas.openxmlformats.org/spreadsheetml/2006/main';
type Part = string | { stored: string } | { encrypted: string };
// flags 1 = verschlüsselt. Prüfsummen bleiben 0, der Leser prüft sie nicht.
function zip(parts: Record<string, Part>): Buffer {
  const [files, directory]: [Buffer[], Buffer[]] = [[], []];
  let at = 0;
  for (const [name, part] of Object.entries(parts)) {
    const text = Buffer.from(typeof part === 'string' ? part : 'stored' in part ? part.stored : part.encrypted);
    const deflated = !(typeof part === 'object' && 'stored' in part);
    const body = deflated ? deflateRawSync(text) : text;
    const common = Buffer.alloc(26);
    common.writeUInt16LE(20, 0);
    common.writeUInt16LE(typeof part === 'object' && 'encrypted' in part ? 1 : 0, 2);
    common.writeUInt16LE(deflated ? 8 : 0, 4);
    common.writeUInt32LE(body.length, 14);
    common.writeUInt32LE(text.length, 18);
    common.writeUInt16LE(name.length, 22);
    const tail = Buffer.alloc(14);
    tail.writeUInt32LE(at, 10);
    files.push(Buffer.from('PK\x03\x04', 'latin1'), common, Buffer.from(name), body);
    directory.push(Buffer.from('PK\x01\x02\x14\0', 'latin1'), common, tail.subarray(0, 14), Buffer.from(name));
    at += 30 + name.length + body.length;
  }
  const list = Buffer.concat(directory);
  const end = Buffer.alloc(22);
  end.write('PK\x05\x06', 'latin1');
  end.writeUInt16LE(Object.keys(parts).length, 8);
  end.writeUInt16LE(Object.keys(parts).length, 10);
  end.writeUInt32LE(list.length, 12);
  end.writeUInt32LE(at, 16);
  return Buffer.concat([...files, list, end]);
}

const sheet = (rows: string, before = ''): string => `<worksheet xmlns="${MAIN}">${before}<sheetData>${rows}</sheetData></worksheet>`;
// Das erste Blatt der Mappe liegt in sheet2.xml.
const book = (first: string, more: Record<string, Part> = {}, properties = ''): Buffer => zip({
  '[Content_Types].xml': `<Types xmlns="${PACKAGE}/content-types"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="xml" ContentType="application/xml"/>${
    [['workbook', 'sheet.main'], ['worksheets/sheet1', 'worksheet'], ['worksheets/sheet2', 'worksheet'], ['sharedStrings', 'sharedStrings'], ['styles', 'styles']]
      .map(([name, type]) => `<Override PartName="/xl/${name}.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.${type}+xml"/>`).join('')}</Types>`,
  'xl/workbook.xml': `<x:workbook xmlns:x="${MAIN}" xmlns:r="${TYPE}">${properties}<x:sheets><x:sheet name="Umsätze &amp; mehr" sheetId="7" r:id="rId9"/><x:sheet name="Zuerst angelegt" sheetId="1" r:id="rId1"/></x:sheets></x:workbook>`,
  'xl/_rels/workbook.xml.rels': `<Relationships xmlns="${PACKAGE}/relationships"><Relationship Id="rId1" Type="${TYPE}/worksheet" Target="worksheets/sheet1.xml"/><Relationship Id="rId9" Type="${TYPE}/worksheet" Target="/xl/worksheets/sheet2.xml"/>`
    + `<Relationship Id="rId3" Type="${TYPE}/sharedStrings" Target="sharedStrings.xml"/><Relationship Id="rId4" Type="${TYPE}/styles" Target="styles.xml"/></Relationships>`,
  'xl/worksheets/sheet1.xml': sheet('<row r="1"><c r="A1"><v>1</v></c></row>'),
  'xl/worksheets/sheet2.xml': first,
  'xl/sharedStrings.xml': `<sst xmlns="${MAIN}"><si><t>Datum</t></si><si><r><rPr><b/></rPr><t xml:space="preserve">Größe </t></r><r><t>&lt;5&gt; &#x20AC; &amp;amp;</t></r><rPh sb="0" eb="1"><t>weg</t></rPh></si><si><t>zwei_x000D_\nZeilen</t></si></sst>`,
  // Stile 1 bis 8: Datum, Datum mit Uhrzeit, eigenes Datum, nur Dauer, dann vier Zahlen mit Buchstaben im Format.
  'xl/styles.xml': `<styleSheet xmlns="${MAIN}"><numFmts><numFmt numFmtId="164" formatCode="dd/mm/yyyy\\ hh:mm"/><numFmt numFmtId="165" formatCode="[h]"/><numFmt numFmtId="166" formatCode="#,##0.00\\ &quot;Tage&quot;"/><numFmt numFmtId="167" formatCode="[Red]0.00_d"/><numFmt numFmtId="168" formatCode="0.00E+00"/></numFmts>
    <cellStyleXfs><xf numFmtId="14"/></cellStyleXfs><cellXfs count="9">${[0, 14, 22, 164, 165, 166, 167, 168, 4].map((id) => `<xf numFmtId="${id}" applyNumberFormat="1"/>`).join('')}</cellXfs></styleSheet>`,
  ...more,
});
const ROWS = '<row r="2"><c r="B2" t="s"><v>0</v></c><c r="D2" t="s"><v>1</v></c><c r="E2" t="s"><v>2</v></c><c r="F2" s="1"/></row>'
  + '<row r="4"><c r="B4" s="1"><v>46301</v></c><c r="C4" s="2"><v>46301.4375</v></c><c r="D4" s="3"><v>46301.999988425923</v></c><c r="E4" s="4"><v>0.5</v></c><c r="F4" s="1"><v>60</v></c></row>'
  + '<row><c s="5"><v>1.10</v></c><c s="6"><v>-3.5</v></c><c s="7"><v>1E-7</v></c><c s="8"><v>1234567.891</v></c><c><v>0.30000000000000004</v></c><c><v>12345678901234567890123</v></c></row>'
  + `<row r="6"><c r="A6" t="inlineStr"><is><t> frei </t></is></c><c r="B6" t='str'><f>1&gt;0</f><v>a &quot;b&quot;</v></c><c r="C6" t="b"><v>1</v></c><c r="D6" t="b"><v>0</v></c><c r="E6" t="e"><v>#N/A</v></c><c r="AA6"><v>7</v></c></row>`;

const at = (row: string[], ...columns: number[]): string[] => columns.map((c) => row[c]!);

test('Selbst gebaute Mappe: erstes Blatt nach der Mappe, Lücken, Datum, Zeichenketten und Zahlen wie im n8n-Knoten', () => {
  const rows = readXlsx(book(sheet(ROWS, '<dimension ref="A1:AA6"/>')));
  assert.deepEqual([rows.length, ...rows.map((r) => r.length)], [6, 27, 27, 27, 27, 27, 27]);
  assert.deepEqual(rows[0], Array(27).fill(''));
  assert.deepEqual(rows[1]!.slice(0, 7), ['', 'Datum', '', 'Größe <5> € &amp;', 'zwei\nZeilen', '', '']);
  assert.deepEqual(rows[3]!.slice(0, 6), ['', '2026-10-06T00:00:00.000Z', '2026-10-06T10:30:00.000Z', '2026-10-06T23:59:58.999Z', '1899-12-31T12:00:00.000Z', '60']);
  assert.deepEqual(rows[4]!.slice(0, 6), ['1.1', '-3.5', '1e-7', '1234567.891', '0.30000000000000004', '1.2345678901234568e+22']);
  assert.deepEqual(at(rows[5]!, 0, 1, 2, 3, 4, 26), [' frei ', 'a "b"', 'true', 'false', '', '7']);
  // Ohne Angabe des Bereichs beginnt das Raster bei der ersten Zelle.
  assert.deepEqual(readXlsx(book(sheet('<row r="3"><c r="C3"><v>1</v></c><c r="E3"><v>2</v></c></row>'))), [['1', '', '2']]);
  // Kalender ab 1904, der alte Kalender von Excel für den Mac.
  assert.deepEqual(readXlsx(book(sheet('<row r="1"><c r="A1" s="1"><v>44839</v></c></row>'), {}, '<x:workbookPr date1904="1"/>')), [['2026-10-06T00:00:00.000Z']]);
});

test('Unbrauchbare Mappen scheitern, auch eine, die sich zu weit entpackt oder deren Zelle zu weit draußen liegt', () => {
  const one = sheet('<row r="1"><c r="A1"><v>1</v></c></row>');
  assert.deepEqual(readXlsx(book(one, { 'xl/worksheets/sheet1.xml': { stored: 'x' } })), [['1']]);
  const whole = book(one);
  const broken: [string, Buffer][] = [
    ['kein ZIP', Buffer.from('PK\x03\x04...xl/workbook.xml')],
    ['Ende fehlt', whole.subarray(0, whole.length - 30)],
    ['Blatt fehlt', book(one, { 'xl/_rels/workbook.xml.rels': '<Relationships/>' })],
    ['verschlüsselt', book(one, { 'xl/worksheets/sheet2.xml': { encrypted: one } })],
    ['Nummer einer Zeichenkette', book(sheet('<row r="1"><c r="A1" t="s"><v>99</v></c></row>'))],
    ['zu weit entpackt', book(' '.repeat(26 * 1024 * 1024))],
    ['zusammen zu weit', book(one, { 'xl/sharedStrings.xml': ' '.repeat(15 * 1024 * 1024), 'xl/styles.xml': { stored: ' '.repeat(11 * 1024 * 1024) } })],
    ['Zelle zu weit draußen', book(sheet('<row r="1"><c r="A1"><v>1</v></c></row><row r="1048576"><c r="XFD1048576"><v>1</v></c></row>'))],
  ];
  for (const [what, bytes] of broken) assert.throws(() => readXlsx(bytes), what);
  // Jede Zelle, Zeichenkette und jeder Stil kostet Speicher, auch dieselbe Zelle noch einmal.
  const many = (s: string): string => s.repeat(500_001);
  for (const bytes of [book(sheet(`<row r="1">${many('<c r="A1"><v>1</v></c>')}</row>`)), book(one, { 'xl/sharedStrings.xml': many('<si/>') }), book(one, { 'xl/styles.xml': `<cellXfs>${many('<xf/>')}</cellXfs>` })])
    assert.throws(() => readXlsx(bytes), /too many/);
  assert.deepEqual(readXlsx(book(sheet(''))), []);
});

test('Eine winzige Datei hält den Dienst nicht auf: offene Marke, offene Klammer im Zahlenformat, endloser Tag', () => {
  const long = (c: string): string => c.repeat(100_000);
  const one = sheet('<row r="1"><c r="A1" s="1"><v>1</v></c></row>');
  const timed = (what: string, work: () => void): void => {
    const from = performance.now();
    work();
    assert.ok(performance.now() - from < 1000, `${what}: ${Math.round(performance.now() - from)} ms`);
  };
  timed('Marke', () => assert.throws(() => readXlsx(book(one, { 'xl/workbook.xml': `<${long('a')}` })), /no sheet/));
  timed('Zahlenformat', () => assert.deepEqual(readXlsx(book(one, { 'xl/styles.xml': `<styleSheet><numFmts><numFmt numFmtId="164" formatCode="${long('[')}"/></numFmts><cellXfs><xf/><xf numFmtId="164"/></cellXfs></styleSheet>` })), [['1']]));
  timed('Tag', () => assert.throws(() => readXlsx(book(sheet(`<row r="1"><c r="A1" t="d"><v>${long('T')}</v></c></row>`)))));
});

test('ic44a bis ic44h: Name, Inhalt und Absage wie im gebauten Baustein', async () => {
  const doc = (file: string): Buffer => readFileSync(join(REPO, 'tests', 'mock_telegram', 'docs', file));
  const XLSX = 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet';
  const XLS = 'application/vnd.ms-excel';
  const reader = (bytes: Buffer, mime: string) => ({ signal: new AbortController().signal, files: { fetch: async () => ({ ok: true, bytes, mime }) } }) as unknown as ReadContext;
  const table = async (bytes: Buffer, mime: string) => {
    const r = await readTableFile(reader(bytes, mime), 'f1');
    return r.ok ? r : r.error;
  };
  const bondora = doc('mock_photo_084.xlsx');
  const read = await table(bondora, XLSX);
  assert.ok(typeof read === 'object' && 'rows' in read);
  assert.deepEqual(await table(bondora, XLS), read);                                            // a, b, f
  assert.deepEqual([read.rows.length, read.rows[0], read.rows[5], read.rows[8]], [14, ['Test Person', '', '', 'Summary', ''], ['', '', '', '', ''], ['9/1/2026', 'Go & Grow returns', '0.02', '', '100.02']]);
  const OLD = 'old Excel format (.xls) - ask the user to export the file as .xlsx or CSV';
  assert.equal(await table(Buffer.concat([Buffer.from([0xD0, 0xCF, 0x11, 0xE0]), Buffer.from('Workbook', 'utf16le')]), XLS), OLD);   // d
  assert.equal(await table(Buffer.from('PK\x03\x04word/document.xml'), XLS), OLD);              // e
  assert.equal(await table(Buffer.from('kein Archiv'), XLSX), 'the Excel file is damaged (not an .xlsx workbook)');
  assert.equal(await table(Buffer.from('PK\x03\x04...xl/workbook.xml'), XLSX), 'the Excel file could not be read');
  assert.equal(await table(book(sheet('')), XLSX), 'the Excel file has no rows on its first sheet');
  const text = await table(doc('mock_photo_083.csv'), 'text/csv');                              // g
  assert.ok(typeof text === 'object' && 'text' in text && text.text.includes('\n'));
  const excel = await readTelegramFiles(reader(bondora, XLS), ['f1'], { accept: 'image_or_pdf', max: 1 });   // c
  assert.deepEqual(excel, { ok: false, error: 'this is an Excel file, not a photo or PDF', failed_file_id: 'f1', mime: XLSX });
  const pdf = await readTelegramFiles(reader(doc('mock_photo_051.pdf'), 'application/pdf'), ['f1'], { accept: 'image_or_pdf', max: 1 });   // h
  assert.ok(pdf.ok && pdf.blocks[0]!.type === 'document');
});
