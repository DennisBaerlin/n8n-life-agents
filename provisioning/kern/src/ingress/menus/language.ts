// Sprach-Auswahl je Person. Vorlage: packages/core/build/workflows/core.sub_send_language_picker.ps1.
import type { MenuDeps } from './menu.ts';

// self: Wer noch keine Sprache hat, liest die Frage in allen, die vorgeschlagene zuerst. other: in der Sprache des Empfängers.
export async function sendLanguagePicker(d: MenuDeps, p: { personId: string; chatId: string; mode: 'self' | 'other'; suggest?: string; unasked?: true }): Promise<void> {
  const host = d.db.as('host');
  const languages = await host.many<{ code: string; name: string; question: string }>("SELECT code, name, core.fn_ui_text('core.lang.picker_self', code) AS question FROM core.ui_languages ORDER BY ord");
  const suggested = (code: string): boolean => code === p.suggest;
  let text = languages.toSorted((a, b) => Number(suggested(b.code)) - Number(suggested(a.code))).map((l) => l.question).join('\n');
  if (p.mode === 'other') {
    const person = await host.one<{ name: string | null }>(`SELECT x->>'first_name' AS name FROM agent.core_contexts c, jsonb_array_elements(COALESCE(c.metadata->'facts'->'persons', '[]'::jsonb)) x
      WHERE c.name = 'family' AND x->>'person_id' = $1 LIMIT 1`, [p.personId]);
    text = (await d.texts({ chatId: p.chatId, keys: ['core.lang.picker'] })).fill('core.lang.picker', { name: person?.name ?? '?' });
  }
  await d.tg.sendText(p.chatId, text, { ...(p.unasked ? { unasked: true as const } : {}), buttons: [languages.map((l) => ({ text: `${suggested(l.code) ? '👉 ' : ''}${l.name}`, data: `lang:${p.personId}:${l.code}` }))] });
}
