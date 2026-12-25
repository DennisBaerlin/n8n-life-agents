// Liest einen Lebenslauf aus Fotos oder PDFs und gibt nur Rohwerte zurück; gespeichert wird erst nach dem Gespräch über
// tool_set_profile_facts. Zwilling von packages/career/build/workflows/tools/extract_cv.ps1.
import { defineReadTool, KernError } from '../../../../provisioning/kern/src/types.ts';
import type { Json, JsonObject, ModelReply } from '../../../../provisioning/kern/src/types.ts';
import { answerText, stripFences } from '../../../core/kern/lib/model_answer.ts';
import { modelId } from '../../../core/kern/lib/model_id.ts';
import { readTelegramFiles } from '../../../core/kern/lib/telegram_files.ts';

const TIMEOUT_MS = 180_000;
const SYSTEM = 'You extract a structured career profile from a photographed or scanned CV / resume / Lebenslauf. Output ONLY a JSON object, no prose. All fields are optional - omit any field that is not clearly printed or readable; never invent. Output RAW printed values only - never compute or estimate. Fields: current_title = the current or most recent job title (string); industry = the sector of the current or most recent role (string); career_start_date = the start of the EARLIEST professional role listed, read off as printed (never add up durations; the database derives time spans); skills = array of objects {name, level one of beginner|intermediate|advanced|expert only if the document grades it else omit level, since = the year the skill was first used only if printed} - only clearly evidenced skills, at most 20; last_job_change_date = the start date of the current or most recent role. Dates keep the precision printed: a full German date DD.MM.YYYY becomes YYYY-MM-DD, a month-year like 03/2021 becomes 2021-03, a bare year stays 2014. Several files may come together, labelled File 1 of N and so on: read the pages of one CV together. If one of several files is not part of the CV, list its number in ignored_files (array of numbers). If the document is not a CV or resume, return {}.';

const failed = (why: string): JsonObject => ({ ok: false, error: `CV extraction failed (${why}) - ask the user for a sharper photo or to dictate the facts instead.` });

export default defineReadTool({
  description: 'Extract raw CV facts from a forwarded document. CALL THIS when the task contains an [attachment file_id=... type=photo|document] marker AND the document is a CV / resume / Lebenslauf. Pass the file_id from the marker VERBATIM - never invent it; several markers in one message: file_id = the first, more_file_ids = the others (read together; ignored_files in the result names a file that was not part of the CV). The tool runs vision extraction on the paid API and returns the raw career_profile fields (current_title, industry, career_start_date, skills, last_job_change_date) as a JSON string in profile - it WRITES NOTHING. Then: play the fields back in chat, get a verbal OK, and persist the confirmed fields via tool_set_profile_facts (one confirmed entry at a time). ok:false with an error means extraction failed (unreadable or not a CV) - relay it and offer to capture by asking instead. Finance documents (Kontoauszug, Depotauszug, policy, Renteninformation) are NOT yours - they belong to agent.finance.',
  fields: {
    file_id: { type: 'string', required: true, description: 'Telegram file_id taken verbatim from the [attachment ...] marker in the task' },
    more_file_ids: { type: 'string', description: 'When several files came together: the file_ids of the other markers, comma separated; empty for one file' },
    doc_hint: { type: 'string', description: 'Optional short context about the document, e.g. that it is a CV/Lebenslauf or its language' },
  },
  async run(input, ctx) {
    const read = await readTelegramFiles(ctx, [input.file_id, input.more_file_ids], { accept: 'image_or_pdf', max: 10 });
    if (!read.ok) return { ok: false, error: read.error };
    const model = await modelId(ctx.db.as('host'), 'career', 'cv_extract');
    const slow = AbortSignal.timeout(TIMEOUT_MS);
    let reply: ModelReply;
    try {
      reply = await ctx.model.create({
        usageName: 'agent.career.tool_extract_cv', model, system: SYSTEM, maxTokens: 16_000, effort: 'low', noThinking: true, signal: AbortSignal.any([ctx.signal, slow]),
        messages: [{ role: 'user', content: [...read.blocks, { type: 'text', text: `Document context from the user: ${input.doc_hint || 'none'}. Extract the career profile now.` }] }],
      });
    } catch (err) {
      if (ctx.signal.aborted || !(slow.aborted || err instanceof KernError)) throw err;
      return failed(err instanceof KernError ? err.code : 'timeout');
    }
    const answer = answerText(reply);
    if (!answer.ok) return failed(answer.error);
    const text = stripFences(answer.text);
    const [from, to] = [text.indexOf('{'), text.lastIndexOf('}')];
    let parsed: Json;
    try { parsed = JSON.parse(from >= 0 && to > from ? text.slice(from, to + 1) : text) as Json; } catch { return failed('unparseable model output'); }
    if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) return failed('model did not return an object');
    // Das Modell nennt die Nummern der Beschriftung „File 1 of 2“.
    const { ignored_files: numbers, ...profile } = parsed;
    const ignored = (Array.isArray(numbers) ? numbers : []).map((n) => read.fileIds[Number(n) - 1]).filter((id) => id !== undefined);
    if (Array.isArray(profile.skills)) profile.skills = profile.skills.slice(0, 20).filter((s) => s && typeof s === 'object' && !Array.isArray(s) && s.name);
    const filled = Object.values(profile).filter((v) => v !== null && v !== '' && !(Array.isArray(v) && !v.length));
    if (!filled.length) return { ok: false, error: 'No CV data recognized - is this really a CV/resume? Ask the user, then capture by asking if needed.' };
    return { ok: true, profile: JSON.stringify(profile), field_count: filled.length, ignored_files: ignored };
  },
});
