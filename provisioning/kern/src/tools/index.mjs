// Werkzeug-Abläufe des Kerns: Name des n8n-Ablaufs (bei Werkzeugen anderer Pakete "service:<paket>:<dienst>") -> Funktion (t, ctx).
// t = Zugriff auf die erzeugte Definition des Werkzeugs (src/agent.mjs buildTools), ctx = Lauf ({runId, chatId, db, llm, tg, hitl}).
import recordJobMatch from './career/record_job_match.mjs';

export const impls = {
  'agent.career.tool_record_job_match': recordJobMatch,
};
