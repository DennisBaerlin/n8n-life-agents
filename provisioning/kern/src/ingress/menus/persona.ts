// Auswahl der Persönlichkeit, in der Sprache der Person. Vorlage: packages/core/build/workflows/core.sub_send_persona_picker.ps1.
import type { InlineButton } from '../../types.ts';
import type { MenuDeps } from './menu.ts';

export async function sendPersonaPicker(d: MenuDeps, personId: string, chatId: string): Promise<void> {
  const rows = await d.db.as('host').many<{ code: string; name: string; question: string; current: boolean }>(`
    SELECT p.code, core.fn_ui_text(CASE WHEN p.code = 'neutral' THEN 'core.persona.button.neutral' ELSE 'core.persona.name.' || p.code END, l.lang) AS name,
           core.fn_ui_text('core.persona.picker', l.lang) AS question, p.code = COALESCE(f.persona, 'neutral') AS current
      FROM core.ui_personas p CROSS JOIN (SELECT agent.fn_person_lang($1)->>'lang' AS lang) l
      LEFT JOIN LATERAL (SELECT x->>'persona' AS persona FROM agent.core_contexts c, jsonb_array_elements(COALESCE(c.metadata->'facts'->'persons', '[]'::jsonb)) x
                          WHERE c.name = 'family' AND x->>'person_id' = $1 LIMIT 1) f ON true
     ORDER BY p.code = 'neutral', p.ord`, [personId]);
  const all = rows.map((p): InlineButton => ({ text: `${p.current ? '✓ ' : ''}${p.name}`, data: `persona:${personId}:${p.code}` }));
  // Zurück auf Standard steht allein in der letzten Zeile.
  const neutral = all.pop()!;
  await d.tg.sendText(chatId, rows[0]!.question, { buttons: [...Array.from({ length: Math.ceil(all.length / 2) }, (_, i) => all.slice(2 * i, 2 * i + 2)), [neutral]] });
}
