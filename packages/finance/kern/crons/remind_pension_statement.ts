// Bittet um neue Renteninformationen und Standmitteilungen. Zwilling von packages/finance/build/workflows/cron.remind_pension_statement.ps1.
import { defineCron } from '../../../../provisioning/kern/src/types.ts';
import { remindDocsDue } from '../lib/docs_due.ts';

export default defineCron({ scheduleKey: 'remind_pension_statement', enableKey: 'remind_pension_statement', timeoutS: 180, run: (ctx) => remindDocsDue(ctx, 'pensions') });
