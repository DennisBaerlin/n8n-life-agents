// Sanftes Nachfassen, wenn das Einrichten liegen bleibt: je Person höchstens zwei Erinnerungen, danach Ruhe.
// Zwilling von packages/core/build/workflows/cron.guide_onboarding_nudge.ps1.
import { defineCron } from '../../../../provisioning/kern/src/types.ts';
import { packageKnowledge } from '../lib/manifests.ts';

interface Nudge { chat_id: number; stage: number; package: string; section_key: string }

export default defineCron({
  scheduleKey: 'onboarding_nudge',
  enableKey: 'onboarding_nudge',
  timeoutS: 120,
  async run(ctx) {
    // Entscheidet und vermerkt in einem: Was danach scheitert, kommt nicht noch einmal.
    const { nudges = [] } = await ctx.write({ fn: 'core.fn_onboarding_nudges_due', role: 'host' }, { order: [...packageKnowledge().areaOrder] }) as { nudges?: Nudge[] };
    let sent = 0;
    for (const n of nudges) {
      const chatId = String(n.chat_id);
      const section = `${n.package}.onboarding.${n.section_key}`;
      const area = n.package === 'core' ? null : `${n.package}.package.name`;
      const r = await ctx.texts({ chatId, keys: ['core.nudge.stage1', 'core.nudge.stage2', 'core.nudge.btn_continue', 'core.nudge.btn_stop', section, ...(area ? [area] : [])] });
      const step = r.text(section) + (area ? ` (${r.text(area)})` : '');
      // Ein blockierter Bot bei einer Person hält die anderen nicht auf; den Fehler protokolliert der Telegram-Zugang.
      await ctx.tg.sendText(chatId, r.fill(n.stage === 2 ? 'core.nudge.stage2' : 'core.nudge.stage1', { step }), { buttons: [[
        { text: r.text('core.nudge.btn_continue'), data: `onboarding:${n.package}:${n.section_key}` },
        { text: r.text('core.nudge.btn_stop'), data: 'rem:off:onboarding_nudge' },
      ]] }).then(() => { sent++; }, () => {});
    }
    return { due: nudges.length, sent };
  },
});
