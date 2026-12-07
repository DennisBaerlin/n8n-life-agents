// write_tool.mjs: der eine gemeinsame Ablauf jedes Schreib-Werkzeugs: (Probelauf) -> Karte -> atomarer fn_*-Aufruf -> Rückgabe.
// Ersetzt je Werkzeug die Knoten Build Approval Summary, Request Approval, Approved?, Return cancelled, Write ok?, Rejected, Return.
// Ein Werkzeug liefert nur noch: Eingabe-Schema, Karten-Zeilen, die fn_* mit ihren Parametern, die Rückgabe-Felder.

const STOP = 'Nothing was saved. Do NOT call this tool again in this turn.';
// Englische Modell-Meldungen wie Build-ToolCancelled (scripts/build/lib), je Ausgang der Karte.
function cancelledNote(action, outcome) {
  if (outcome === 'declined') return `The user tapped the cancel button on the confirmation card for ${action}. ${STOP} This was their decision, not an error: say it was cancelled and ask what to change, if anything.`;
  return `The confirmation card for ${action} expired: nobody tapped a button within the time limit, so nobody declined it. ${STOP} Tell the user the card ran out of time, not that they cancelled it, and ask whether to send it again.`;
}

// spec: {name, description, input: {feld: {type, description, required?}}, action, card(input), fn, params(input, ctx),
//        result(r), dryRun?: boolean, after?(input, ctx, r)}
export function writeTool(spec) {
  const properties = {}; const required = [];
  for (const [key, def] of Object.entries(spec.input)) {
    properties[key] = { type: def.type, description: def.description };
    if (def.required) required.push(key);
  }
  return {
    name: spec.name,
    description: spec.description,
    input_schema: { type: 'object', properties, required, additionalProperties: false },
    async run(input, ctx) {
      const params = spec.params(input, ctx);
      const card = spec.card(input);
      if (spec.dryRun) {
        // Probelauf vor der Karte: dieselbe fn_* mit denselben Werten, immer zurückgerollt (core.fn_dry_run).
        const dry = (await ctx.db.one('SELECT core.fn_dry_run($1, $2::jsonb) AS r', [spec.fn, params])).r;
        if (!dry.ok) return { ok: false, card_sent: false, reason: dry.reason };
        for (const line of dry.card_lines || []) card.lines.push(line);
      }
      const gate = await ctx.hitl.approve({ runId: ctx.runId, sender: ctx.sender, card });
      if (!gate.approved) return { ok: false, cancelled: true, outcome: gate.outcome, note: cancelledNote(spec.action, gate.outcome) };
      const r = (await ctx.db.one(`SELECT ${spec.fn}($1::jsonb) AS r`, [params])).r;
      if (!r.ok) return { ok: false, reason: r.reason };
      if (spec.after) await spec.after(input, ctx, r);
      return { ok: true, ...spec.result(r) };
    },
  };
}
