// Schaut alle zwei Minuten nach, ob eine Pause der KI vorbei ist. Meist ist keine offen, dann geschieht nichts.
// Zwilling von packages/core/build/workflows/cron.core_llm_probe.ps1.
import { defineCron } from '../../../../provisioning/kern/src/types.ts';
import { probeModel } from '../lib/llm_probe.ts';

export default defineCron({
  scheduleKey: 'llm_probe',
  enableKey: null,
  timeoutS: 90,
  run: (ctx) => probeModel(ctx, 'cron'),
});
