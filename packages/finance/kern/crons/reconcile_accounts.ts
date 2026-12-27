// Bittet um die Kontoauszüge, die für den Monats-Check fehlen. Zwilling von packages/finance/build/workflows/cron.reconcile_accounts.ps1.
import { defineCron } from '../../../../provisioning/kern/src/types.ts';
import { remindDocsDue } from '../lib/docs_due.ts';

export default defineCron({ scheduleKey: 'reconcile_accounts', enableKey: 'reconcile_accounts', timeoutS: 180, run: (ctx) => remindDocsDue(ctx, 'statements') });
