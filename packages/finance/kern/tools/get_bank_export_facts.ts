// Kein Agent bindet es: agent.finance ruft es vor dem Modell auf und hängt das Ergebnis an den System-Prompt. Darum nie eine Zeile der Datei.
import { defineReadTool } from '../../../../provisioning/kern/src/types.ts';
import { readBankTable } from '../lib/bank_table.ts';

export default defineReadTool({
  role: 'finance_ro',
  description: 'READ-ONLY, not bound to an agent. What a bank export file is before the model sees it: bank, account or candidates, confirmed until, period and row count - never the rows.',
  fields: {
    file_id: { type: 'string', required: true, description: 'The file_id from the attachment marker, verbatim' },
  },
  async run({ file_id }, ctx) {
    const table = await readBankTable(ctx, file_id);
    if (!table.ok) return table;
    const facts = await ctx.db.as('finance_ro').fn('finance.fn_bank_export_facts', { table: { rows: table.rows } });
    return { ok: facts.ok === true, recognised: facts.recognised === true, facts };
  },
});
