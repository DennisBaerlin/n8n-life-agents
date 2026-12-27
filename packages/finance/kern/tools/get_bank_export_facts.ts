// Kein Agent bindet es: agent.finance liest dasselbe vor dem Modell und hängt das Ergebnis an den System-Prompt. Darum nie eine Zeile der Datei.
import { defineReadTool } from '../../../../provisioning/kern/src/types.ts';
import { bankExportFacts } from '../lib/bank_table.ts';

export default defineReadTool({
  role: 'finance_ro',
  description: 'READ-ONLY, not bound to an agent. What a bank export file is before the model sees it: bank, account or candidates, confirmed until, period and row count - never the rows.',
  fields: {
    file_id: { type: 'string', required: true, description: 'The file_id from the attachment marker, verbatim' },
  },
  run: ({ file_id }, ctx) => bankExportFacts(ctx, file_id),
});
