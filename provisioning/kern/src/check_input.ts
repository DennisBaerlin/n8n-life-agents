// Werkzeug-Schema für das Modell und Prüfung der Eingabe vor jedem Werkzeug. Rein, ohne Datenbank.
// Geprüft wird auch bei strict: Attrappe, Anbieter-Rückfall ohne strict und feste Werte laufen sonst ungeprüft durch.
import { KernError, type Field, type Fields, type Json, type JsonObject, type LoadedTool, type ToolBinding, type ToolSchema } from './types.ts';

// Felder eines Werkzeugs, wie dieser Agent sie ausfüllen muss (binding.must).
export const boundFields = (tool: LoadedTool, { must }: ToolBinding): Fields => Object.fromEntries(
  Object.entries(tool.def.fields as Fields).map(([name, f]) => [name, must?.includes(name) ? { ...f, required: true } as Field : f]));

// binding.fixed muss aufgelöst sein (kein Funktionswert): Nur so steht fest, welche Felder das Modell nicht sehen darf.
export function toolSchema(name: string, tool: LoadedTool, binding: ToolBinding, strict: boolean): ToolSchema {
  if (typeof binding.fixed === 'function') throw new KernError('definition', 'fixed_unresolved');
  const fixed = binding.fixed ?? {};
  const properties: ToolSchema['input_schema']['properties'] = {};
  const required: string[] = [];
  for (const [field, f] of Object.entries(boundFields(tool, binding))) {
    if (Object.hasOwn(fixed, field)) continue;
    const options = f.type === 'string' ? f.enum : undefined;
    properties[field] = { type: f.type, description: binding.fieldHints?.[field] ?? f.description, ...(options ? { enum: options } : {}), ...(f.default === undefined ? {} : { default: f.default }) };
    if (f.required) required.push(field);
  }
  return {
    name, description: binding.description ?? tool.def.description,
    input_schema: { type: 'object', properties, required, additionalProperties: false },
    ...(strict ? { strict: true } : {}),
  };
}

export function isPlainObject(v: unknown): v is JsonObject {
  return typeof v === 'object' && v !== null && !Array.isArray(v);
}

// „200.000“ meint bei einem Betrag 200000, Number() liest 200. Das Feld weiß nicht, was gilt: Das Modell schickt die Zahl neu.
const GROUPED = /^\s*[+-]?[1-9]\d{0,2}\.\d{3}\s*$/;

function convert(field: Field, value: unknown): { ok: true; value: Json } | { ok: false } {
  if (field.type === 'string') {
    // Eine Nummer oder ein Ja/Nein aus einer Abfrage schickt das Modell gern ohne Anführungszeichen.
    // Eine ganze Zahl jenseits der sicheren Grenze hat JSON.parse schon gerundet: Als Text wäre es still eine andere Nummer.
    const plain = typeof value === 'boolean' || (typeof value === 'number' && Number.isFinite(value) && (!Number.isInteger(value) || Number.isSafeInteger(value)));
    return typeof value === 'string' || plain ? { ok: true, value: String(value) } : { ok: false };
  }
  if (field.type === 'boolean') {
    const b = value === 'true' ? true : value === 'false' ? false : value;
    return typeof b === 'boolean' ? { ok: true, value: b } : { ok: false };
  }
  if (typeof value === 'string' && GROUPED.test(value)) return { ok: false };
  // Number('  ') ist 0: Leerraum darf nie zu einem Betrag werden.
  const n = typeof value === 'string' && value.trim() !== '' ? Number(value) : value;
  if (typeof n !== 'number' || !Number.isFinite(n)) return { ok: false };
  if (field.type === 'integer' && !Number.isSafeInteger(n)) return { ok: false };
  return { ok: true, value: n };
}

export function checkInput(fields: Fields, input: unknown, fixed: JsonObject): { ok: true; input: JsonObject } | { ok: false; reason: string } {
  if (!isPlainObject(input)) return { ok: false, reason: 'input must be an object' };
  // Ein festes Feld kennt das Modell nicht: nennt es eins, ist es so unbekannt wie jedes andere.
  for (const key of Object.keys(input)) {
    if (!Object.hasOwn(fields, key) || Object.hasOwn(fixed, key)) return { ok: false, reason: `unknown field ${key}` };
  }
  const out: JsonObject = {};
  for (const [key, field] of Object.entries(fields)) {
    const given = Object.hasOwn(fixed, key) ? fixed[key] : Object.hasOwn(input, key) ? input[key] : undefined;
    const raw = given === undefined || given === null || given === '' ? field.default : given;
    if (raw === undefined) {
      if (field.required) return { ok: false, reason: `missing required field ${key}` };
      continue;
    }
    const v = convert(field, raw);
    if (!v.ok) return { ok: false, reason: `field ${key} must be ${field.type}` };
    if (field.type === 'string' && field.enum && !field.enum.includes(v.value as string)) {
      return { ok: false, reason: `field ${key} must be one of: ${field.enum.join(', ')}` };
    }
    out[key] = v.value;
  }
  return { ok: true, input: out };
}
