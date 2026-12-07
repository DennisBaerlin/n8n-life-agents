// n8n_shim.mjs: führt die aus den gebauten Abläufen erzeugten Ausdrücke aus (src/gen, Generator scripts/dev/build_kern.ps1).
// Ein Ausdruck ist eine Funktion ($, $fromAI, $json, $now, $workflow): $ = Zugriff auf das Ergebnis eines Knotens per Name,
// $fromAI = Eingabe des Modells, $json = Ergebnis des Vorgänger-Knotens, $now = heute. $workflow stellt nur src/flow.mjs,
// hier bleibt es leer.
// Bei uns anders als n8n: je Knoten genau ein Ergebnis-Objekt (kein Item-Strom); die erzeugten Abläufe nutzen nur .item und .first().

// Knoten-Ergebnisse eines Laufs (Agent oder Werkzeug). Ein nie gelaufener Knoten liest sich als leeres Objekt.
export function makeScope(initial = {}, input = {}, timeZone = 'Europe/Berlin') {
  const nodes = { ...initial };
  const $ = (name) => {
    const json = nodes[name] ?? {};
    return { item: { json }, first: () => ({ json }), all: () => [{ json }], isExecuted: name in nodes };
  };
  const $fromAI = (name, _description, _type, fallback) => input[name] ?? fallback;
  const $now = { toISODate: () => new Intl.DateTimeFormat('en-CA', { timeZone }).format(new Date()) };
  const value = (v, $json = {}) => (typeof v === 'function' ? v($, $fromAI, $json, $now) : v);
  return {
    nodes, $, value,
    put(name, json) { nodes[name] = json ?? {}; return nodes[name]; },
    // Set-Knoten: [[feld, typ, wert], ...] -> Objekt; die Typen wandelt n8n beim Zuweisen, der Kern hier.
    set(fields, $json = {}) {
      const out = {};
      for (const [name, type, v] of fields) {
        const raw = value(v, $json);
        if (type === 'boolean') out[name] = raw === true || raw === 'true';
        else if (type === 'number') out[name] = raw === null || raw === undefined || raw === '' ? null : Number(raw);
        else if (raw !== undefined) out[name] = raw;
      }
      return out;
    },
    // Postgres-Knoten {query, params, role, failOpen} -> Zeilen. failOpen (onError continue): Fehler wird zum Ergebnis {error}.
    async pg(db, node, $json = {}, options = {}) {
      try {
        const params = node.params ? [value(node.params, $json)] : [];
        return await db.many(value(node.query, $json), params, node.role, options);
      } catch (err) {
        if (!node.failOpen) throw err;
        return [{ error: String(err && err.message) }];
      }
    },
  };
}
