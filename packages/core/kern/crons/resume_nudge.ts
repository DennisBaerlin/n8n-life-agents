// Erinnerung an eine angefangene Beratung: zwei Stufen je Entwurf, danach Ruhe. Zwilling von
// packages/core/build/workflows/cron.advisor_resume_nudge.ps1.
import { defineCron, type Json } from '../../../../provisioning/kern/src/types.ts';
import { packageKnowledge } from '../lib/manifests.ts';

interface Item { chat_id: number; msg: Json; buttons: { text_key: string; data: string }[] }

export default defineCron({
  scheduleKey: 'advisor_resume',
  enableKey: 'advisor_resume',
  timeoutS: 120,
  async run(ctx) {
    // Dieselbe Reihenfolge wie beim Gruß, sonst nennten beide verschiedene nächste Schritte. Entscheidet und vermerkt in einem.
    const { stepOrder, planOrder } = packageKnowledge();
    const { items = [] } = await ctx.write({ fn: 'core.fn_advisor_resume_due', role: 'host' }, { order: [...stepOrder], plan_order: [...planOrder] }) as unknown as { items?: Item[] };
    let sent = 0;
    for (const { chat_id, msg, buttons } of items) {
      const [button, ...more] = buttons;
      if (!button || more.length) continue;
      const chatId = String(chat_id);
      const r = await ctx.texts({ chatId, keys: [button.text_key, 'core.nudge.btn_stop'], doc: msg });
      // Ein blockierter Bot bei einer Person hält die anderen nicht auf; den Fehler protokolliert der Telegram-Zugang.
      await ctx.tg.sendText(chatId, r.msg(msg), { buttons: [[
        { text: r.text(button.text_key), data: button.data },
        { text: r.text('core.nudge.btn_stop'), data: 'rem:off:advisor_resume' },
      ]] }).then(() => { sent++; }, () => {});
    }
    return { due: items.length, sent };
  },
});
