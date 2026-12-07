// tool_record_job_match: merkt eine weitergeleitete Stelle vor. Zwilling des Ablaufs agent.career.tool_record_job_match
// (packages/career/build/workflows/tools/record_job_match.ps1): Karte -> career.fn_record_job_match -> Angebot, den
// werktäglichen Job-Scan einzuschalten (nur wenn der Notschalter an und der Scan für diese Person aus ist).
export default async function recordJobMatch(t, ctx) {
  const gate = await t.approve();
  if (gate.approved !== true) return t.ret('Return cancelled', gate);
  const written = await t.pg('Record match');
  if (written.ok !== true) return t.ret('Record rejected', written);
  const scan = await t.pg('Read scan flag');
  if (scan.scan_on !== 'true') {
    const text = (key) => String((scan.t || {})[key] || key);
    await ctx.tg.sendMessage(String(t.start.chat_id), text('career.offer.scan'),
      { inline_keyboard: [[{ text: text('career.offer.btn_scan'), callback_data: 'rem:on:score_jobs' }]] });
  }
  return t.ret('Return');
}
