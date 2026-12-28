// mock_llm/server.js — lokaler LLM-Stub fuer die Test-Tiers (Teststrategie Phase 6 / 6b, Modell-Phase 2).
//
// ZWECK: deterministisches, GRATIS Testen des Agent-Tool-Pfads (ingress -> orchestrator -> agent ->
//   tool -> gate -> DB) OHNE echtes LLM. Der Stub spielt den naechsten "Model-Turn" gescriptet:
//   entweder einen Tool-Call oder eine finale Textantwort.
//
// DIALEKT: Anthropic (`/v1/messages`) — seit Modell-Phase 2 laufen ALLE Chat-Agenten auf Claude
//   (Orchestrator Haiku, Finance/Guide/Monitor Sonnet, Berater Opus). Der lmChatAnthropic-Node liest
//   `credentials.url` -> `anthropicApiUrl` (Node-Source Z.412/493); die Credential zeigt fest auf den lokalen
//   LLM-Gateway (provisioning/llm_gateway), und enable_mock_llm.ps1 biegt dessen UPSTREAM auf diesen Stub ->
//   der Stub sieht die Anfragen MIT den Cache-Haltepunkten des Gateways (aufgezeichnet als `markers`) und
//   bekommt auch die direkten HTTP-Aufrufe (JSON-Schema -> Platzhalter, s. fromSchema). Recherche-verifiziert (Live-Probe gegen Wegwerf-Stub mit
//   n8ns gebundeltem @langchain/anthropic: POST /v1/messages NON-streaming, `tools[].name` angeboten,
//   Anthropic `tool_use`-Bloecke sauber zu LangChain-tool_calls geparst).
//   GEMINI-TRANSKRIPTION (Credential-host biegt enable_mock_llm optional auf den Stub): der Stub spielt den
//   Upload-+generateContent-Ablauf des n8n-Gemini-Audio-Knotens (helpers/utils.ts uploadFile, n8n 2.44.4) nach,
//   aber NUR fuer Audio-Bytes mit Marker (der Telegram-Mock liefert 'mock-audio:<file_id>'; Marker-Liste =
//   GEMINI_FILES unten); jede andere Datei -> HTTP 404 -> Fehlerweg (voice_unavailable). Jeder sonstige Pfad -> 404.
//   Nie ein echter Google-Call.
//
// WARUM Endpunkt-Umbiegung (wie der Mock-Telegram-Server Phase 5): wir biegen nur den ENDPUNKT
//   BEREITS in Prod existierender Nodes um -> KEIN neuer Node, KEINE ai_models-/Builder-Aenderung,
//   Prod-Workflows zu 100% unangetastet.
//
// DETERMINISTISCHES MAPPING (Eingabe -> Tool-Call), zustandsfrei ueber Requests:
//   - n8n schickt bei jedem Agent-Call die VOLLE History mit. Daraus leitet der Stub den Turn ab
//     (Anzahl bereits emittierter assistant-tool_use-Turns in DIESER Konversation = k).
//   - Szenario-Auswahl: der Task-Text (alle user-text-Parts) gegen scenarios.json und scenarios_<teil>.json `match`
//     (case-insensitive substring). Mehrere Treffer -> der laengste `match` gewinnt (spezifischster).
//     Szenario `per_run: true`: match und Turn-Zaehlung nur ueber den aktuellen Lauf (ab der letzten Nutzer-Nachricht).
//   - Namespace-aware (Multi-Agent): Orchestrator-Calls bieten Tools wie "Call 'agent.finance'",
//     Agent-Calls bieten "tool_*". Der Stub filtert scenario.calls auf die im Request ANGEBOTENEN Tools
//     und emittiert davon den k-ten -> derselbe Szenario-Eintrag treibt Orchestrator UND Sub-Agent.
//   - Alle angebotenen Calls emittiert -> finale Textantwort. Kein Szenario -> finale Textantwort
//     (der Agent bricht sauber ab, kein Crash).
//
//   - Szenario-Feld `parallel: true`: alle angebotenen Calls in EINEM Turn (mehrere tool_use unter einem Denkblock).
//
// Anthropic-tool_use.input ist ein OBJEKT (nicht stringified wie OpenAI).
// Bewusst dependency-frei (nur Node-Core) und winzig: kein npm install, Node ist durch n8n garantiert.
'use strict';
const http = require('http');
const crypto = require('crypto');
const fs = require('fs');

const PORT = parseInt(process.env.MOCK_LLM_PORT || '8088', 10);
const LOG_FILE = process.env.MOCK_LLM_LOG || '/tmp/mock_llm.jsonl';
// MOCK_LLM_FULL_LOG (gesetzt = an, infra_test.ps1 -Twin): je Anfrage zusaetzlich eine Zeile mit dem ganzen Body, ohne Kopfzeilen.
const FULL_LOG = !!process.env.MOCK_LLM_FULL_LOG;
const SCENARIOS_FILE = process.env.MOCK_LLM_SCENARIOS || '/opt/mock_llm/scenarios.json';
// Aufgezeichnete Anthropic-Fehlerantworten (anthropic_errors.json neben dieser Datei): Marker __mock_upstream_err_<name>__ im
// Body (nur diese Anfrage) oder Schalter GET /__upstream_error?name=<name> (alle /v1/messages bis ?off=1) = Anbieter gesperrt
// oder gestoert. Fehlt die Datei, bleiben beide wirkungslos (die Anfrage laeuft normal).
const ERRORS_FILE = require('path').join(__dirname, 'anthropic_errors.json');
let upstreamErrorAll = null;
function recordedError(name) {
  try { const all = JSON.parse(fs.readFileSync(ERRORS_FILE, 'utf8')); return all[name] && all[name].status ? all[name] : null; }
  catch (e) { return null; }
}
function sendRecordedError(res, rec) {
  const h = Object.assign({ 'Content-Type': rec.sse ? 'text/event-stream' : 'application/json' }, rec.headers || {});
  res.writeHead(rec.status, h);
  res.end(rec.sse ? rec.sse : JSON.stringify(rec.body));
}

// Datums-Platzhalter {{date:<offset>[@<tag>]}} in Szenarien (match, args, Texte): Zwilling von scripts/lib/date_placeholder.ps1
// (Grammatik dort), beide gegen tests/util/date_placeholder_vectors.json geprueft (scripts/dev/date_placeholder_test.ps1).
// "Heute" = UTC-Datum, wie im Harness. Ein verfehlter Platzhalter wirft (das Laden faengt es: Szenarien bleiben dann unaufgeloest).
function utcDate(y, m, d) { return new Date(Date.UTC(y, m, d)); }
function addMonthsClamped(d, n) {
  const first = utcDate(d.getUTCFullYear(), d.getUTCMonth() + n, 1);
  const last = utcDate(first.getUTCFullYear(), first.getUTCMonth() + 1, 0).getUTCDate();
  return utcDate(first.getUTCFullYear(), first.getUTCMonth(), Math.min(d.getUTCDate(), last));
}
function datePlaceholderValue(expr, today) {
  const m = /^([+-]?)(\d+)([dwm])(?:@(-?\d{1,2}))?$/.exec(expr);
  if (!m) throw new Error('Ungueltiger Datums-Platzhalter {{date:' + expr + '}}');
  let n = parseInt(m[2], 10); if (m[1] === '-') n = -n;
  let d = utcDate(today.getUTCFullYear(), today.getUTCMonth(), today.getUTCDate());
  if (m[3] === 'd') d = new Date(d.getTime() + n * 86400000);
  else if (m[3] === 'w') d = new Date(d.getTime() + 7 * n * 86400000);
  else d = addMonthsClamped(d, n);
  if (m[4] !== undefined) {
    const day = parseInt(m[4], 10);
    if (day === 0 || Math.abs(day) > 31) throw new Error('Ungueltiger Datums-Platzhalter {{date:' + expr + '}}: Tag ausserhalb 1-31 bzw. -1..-31');
    for (let k = 0; k <= 12; k++) {
      const first = utcDate(d.getUTCFullYear(), d.getUTCMonth() + k, 1);
      const dim = utcDate(first.getUTCFullYear(), first.getUTCMonth() + 1, 0).getUTCDate();
      const want = day > 0 ? day : dim + day + 1;   // @-1 = letzter, @-2 = vorletzter Tag
      if (want < 1 || want > dim) continue;
      const cand = utcDate(first.getUTCFullYear(), first.getUTCMonth(), want);
      if (cand.getTime() >= d.getTime()) { d = cand; break; }
    }
  }
  return d.toISOString().slice(0, 10);
}
// Bezugstag: MOCK_LLM_TODAY (YYYY-MM-DD, setzt enable_mock_llm.ps1 und schreibt ihn in den State) haelt Harness und Mock auf
// demselben Tag, auch wenn ein Lauf ueber 00:00 UTC geht; ohne die Variable gilt die aktuelle UTC-Zeit.
function referenceDay() {
  const m = /^(\d{4})-(\d{2})-(\d{2})$/.exec(process.env.MOCK_LLM_TODAY || '');
  return m ? utcDate(+m[1], +m[2] - 1, +m[3]) : new Date();
}
function resolveDatePlaceholders(v, today) {
  today = today || referenceDay();
  if (typeof v === 'string') return v.indexOf('{{date:') === -1 ? v : v.replace(/\{\{date:([^}]*)\}\}/g, (all, e) => datePlaceholderValue(e, today));
  if (Array.isArray(v)) return v.map((x) => resolveDatePlaceholders(x, today));
  if (v && typeof v === 'object') { const o = {}; for (const k of Object.keys(v)) o[k] = resolveDatePlaceholders(v[k], today); return o; }
  return v;
}

// Laufzeit-Szenarien einer Suite (POST /__scenarios ersetzt die Liste, [] loescht): im Speicher statt in der Datei, die
// im Verbund nur lesbar eingehaengt ist. Ein Neustart der Attrappe vergisst sie.
let extraScenarios = [];

// Haupt-Datei und ihre Teil-Dateien <name>_<teil>.json im selben Ordner, Teile nach Namen (bei gleich langem match gewinnt das
// zuerst geladene Szenario). Zwilling: Get-MockScenarioFile in scripts/lib/mock_scenarios.ps1.
function scenarioFiles() {
  const path = require('path');
  const dir = path.dirname(SCENARIOS_FILE);
  const stem = path.basename(SCENARIOS_FILE, '.json') + '_';
  const parts = fs.readdirSync(dir).filter((n) => n.startsWith(stem) && n.endsWith('.json')).sort();
  return [SCENARIOS_FILE].concat(parts.map((n) => path.join(dir, n)));
}
// Ein match in zwei Dateien wirft: sonst entschiede still die Lade-Reihenfolge, welche Antwort gilt.
function readScenarioFiles() {
  const seen = new Map();
  let all = [];
  for (const f of scenarioFiles()) {
    const list = JSON.parse(fs.readFileSync(f, 'utf8'));
    for (const s of list) {
      const k = String((s && s.match) || '').toLowerCase();
      if (!k) continue;
      if (seen.has(k)) throw new Error("match '" + s.match + "' doppelt: " + seen.get(k) + ' und ' + f);
      seen.set(k, f);
    }
    all = all.concat(list);
  }
  return all;
}

function loadScenarios() {
  let raw;
  try { raw = readScenarioFiles(); }
  catch (e) { process.stderr.write('mock-llm: Szenarien nicht ladbar: ' + e.message + '\n'); raw = []; }
  raw = raw.concat(extraScenarios);
  // Ein verfehlter Platzhalter darf nicht alle Szenarien kosten: unaufgeloest weiterreichen (die betroffenen matchen dann nicht).
  try { return resolveDatePlaceholders(raw); }
  catch (e) { process.stderr.write('mock-llm: Datums-Platzhalter ungueltig, Szenarien unaufgeloest: ' + e.message + '\n'); return raw; }
}

function isAnthropic(url) { return (url || '').indexOf('/v1/messages') !== -1; }

// ---- Gemini-Audio (nur Transkription) -----------------------------------------------------------
// Ablauf wie der n8n-Knoten: (1) POST /upload/v1beta/files -> Header x-goog-upload-url, (2) POST <upload-url>
// mit den Bytes -> { file: { name, uri, mimeType, state:'ACTIVE' } }, (3) POST /v1beta/models/<m>:generateContent
// mit fileData.fileUri -> { candidates: [{ content: { parts: [{ text }] } }] } (die echte API-Form: der Text
// steht verschachtelt, NICHT als Top-Level-.text).
// Marker-file_id -> Gemini-Dateiname: mock-speech antwortet mit MOCK_TRANSCRIPT, mock-silent mit einem Kandidaten
// ohne Text (stille Aufnahme), mock-nocontent mit einem Kandidaten ganz ohne content (der n8n-Knoten wirft dann).
const MOCK_TRANSCRIPT = 'Mock-Transkript: Wie hoch ist mein Kontostand?';
const GEMINI_FILES = { mock_voice_speech: 'files/mock-speech', mock_voice_silent: 'files/mock-silent',
  mock_voice_nocontent: 'files/mock-nocontent' };
let uploadSeq = 0;
function geminiRoute(req, raw) {
  const path = (req.url || '').split('?')[0];
  const base = 'http://127.0.0.1:' + PORT;
  if (req.method === 'POST' && path === '/upload/v1beta/files') {
    return { status: 200, headers: { 'x-goog-upload-url': base + '/__gemini_upload/' + (++uploadSeq) }, body: {}, why: 'gemini-upload-start' };
  }
  if (req.method === 'POST' && path.indexOf('/__gemini_upload/') === 0) {
    const key = Object.keys(GEMINI_FILES).find((k) => raw.indexOf('mock-audio:' + k) !== -1);
    if (!key) return null;   // unmarkierte Datei -> 404 -> Fehlerweg (voice_unavailable)
    const name = GEMINI_FILES[key];
    return { status: 200, body: { file: { name, uri: base + '/v1beta/' + name, mimeType: 'audio/ogg', state: 'ACTIVE' } }, why: 'gemini-upload-finalize:' + key };
  }
  if (req.method === 'POST' && /:generateContent$/.test(path)) {
    // Der Kern schickt den Ton in der Anfrage selbst (inlineData), ohne vorheriges Hochladen.
    const inline = /"inlineData":\{[^}]*"data":"([A-Za-z0-9+/=]+)"/.exec(raw);
    const sound = inline && Object.keys(GEMINI_FILES).find((k) => Buffer.from(inline[1], 'base64').includes('mock-audio:' + k));
    if (sound) raw = GEMINI_FILES[sound];
    const content = raw.indexOf('files/mock-speech') !== -1 ? { parts: [{ text: MOCK_TRANSCRIPT }], role: 'model' }
      : raw.indexOf('files/mock-silent') !== -1 ? { role: 'model' } : null;
    if (!content && raw.indexOf('files/mock-nocontent') === -1) return null;
    return { status: 200, body: { candidates: [{ ...(content && { content }), finishReason: 'STOP', index: 0 }], modelVersion: 'gemini-mock' }, why: 'gemini-generate' };
  }
  return null;
}

// ---- Anthropic-Extraktoren (Request-Form: { messages, tools[].name }) ----------------------------
// Task-Text: alle text-Parts aus user-role-messages; content ist String ODER Array von Parts
// (tool_result-Parts werden uebersprungen). Folge-Turns: user-message mit tool_result -> kein Text.
function anthropicTaskText(messages) {
  const out = [];
  for (const m of messages) {
    if (!m || m.role !== 'user') continue;
    if (typeof m.content === 'string') { out.push(m.content); continue; }
    for (const p of (m.content || [])) { if (p && p.type === 'text' && typeof p.text === 'string') out.push(p.text); }
  }
  return out.join(' ');
}
// Datei-Bloecke des letzten user-Turns: Art + Laenge + Hash (nie die Bytes) -> infra_test expect_llm_file_blocks.
function fileBlocks(messages) {
  const out = [];
  for (const m of (messages || [])) {
    if (!m || m.role !== 'user' || !Array.isArray(m.content)) continue;
    for (const p of m.content) {
      const d = p && p.source && p.source.data;
      if (typeof d === 'string') out.push({ type: p.type, media_type: p.source.media_type, len: d.length, sha: crypto.createHash('sha256').update(d).digest('hex').slice(0, 16) });
    }
  }
  return out;
}
function anthropicPriorTurns(messages) {
  let k = 0;
  for (const m of messages) {
    if (m && m.role === 'assistant' && Array.isArray(m.content) && m.content.some((p) => p && p.type === 'tool_use')) k++;
  }
  return k;
}
function anthropicOffered(body) {
  return (Array.isArray(body.tools) ? body.tools : []).map((t) => t && t.name).filter(Boolean);
}

function isJson(s) {
  if (typeof s !== 'string') return false;
  try { JSON.parse(s); return true; } catch (e) { return false; }
}

// per_run-Szenarien matchen nur gegen die Nutzer-Texte des aktuellen Laufs (taskRun), nicht gegen das Gedaechtnis.
function pickScenario(scenarios, task, taskRun) {
  const t = (task || '').toLowerCase();
  const tr = (taskRun === undefined ? task : taskRun || '').toLowerCase();
  let best = null;
  for (const s of scenarios) {
    if (s && typeof s.match === 'string' && (s.per_run === true ? tr : t).indexOf(s.match.toLowerCase()) !== -1) {
      if (!best || s.match.length > best.match.length) best = s;
    }
  }
  return best;
}

// ---- Cache-Haltepunkte (der LLM-Gateway setzt sie; der Mock zeichnet sie auf und spiegelt sie in usage) ----
function ttlOf(b) { return b && b.cache_control ? (b.cache_control.ttl || '5m') : null; }
function cacheMarkers(body) {
  const tools = Array.isArray(body.tools) ? body.tools : [];
  const sys = Array.isArray(body.system) ? body.system : [];
  let tool = null; let system = null;
  for (const t of tools) if (ttlOf(t)) tool = ttlOf(t);
  for (const s of sys) if (ttlOf(s)) system = ttlOf(s);
  return { top: body.cache_control ? (body.cache_control.ttl || '5m') : null, tool, system };
}
// Feste, plausible Zahlen: mit Haltepunkten Cache-Felder != 0 (der Gateway-Test prueft das Durchreichen/Messen).
function mockUsage(m) {
  if (!m.top && !m.tool && !m.system) return { input_tokens: 1, output_tokens: 1 };
  return { input_tokens: 5, cache_creation_input_tokens: 100, cache_read_input_tokens: 50, output_tokens: 1,
    cache_creation: { ephemeral_5m_input_tokens: 20, ephemeral_1h_input_tokens: 80 } };
}

// Schema-plausibler Platzhalter fuer direkte JSON-Schema-Aufrufe (Scorer, Vision, Monitor): Pflichtfelder mit
// Typ-Standardwerten — der Aufrufer bekommt parsebares JSON statt "done" und nimmt seinen Normalweg.
function fromSchema(s) {
  if (!s || typeof s !== 'object') return null;
  if (Array.isArray(s.enum) && s.enum.length) return s.enum[0];
  const t = Array.isArray(s.type) ? s.type.find((x) => x !== 'null') : s.type;
  if (t === 'object' || s.properties) {
    const o = {};
    for (const k of (Array.isArray(s.required) ? s.required : [])) o[k] = fromSchema((s.properties || {})[k]);
    return o;
  }
  if (t === 'array') return [];
  if (t === 'string') return '';
  if (t === 'number' || t === 'integer') return 0;
  if (t === 'boolean') return false;
  return null;
}

// Szenario `thinking_binding: true` bildet die API-Pruefung nach: die Signatur haelt den Gespraechsanfang fest, ein Denkblock
// hinter einem veraenderten Anfang (Memory-Fenster) ergibt 400. Denkbloecke selbst zaehlen nicht zum Anfang (wie bei der API).
function promptPrefixHash(messages) {
  const shape = messages.map((m) => [m.role, typeof m.content === 'string' ? m.content
    : (m.content || []).filter((b) => b && b.type !== 'thinking' && b.type !== 'redacted_thinking')
      .map((b) => [b.type, b.text || b.id || b.tool_use_id || ''])]);
  return 'bound-' + crypto.createHash('sha256').update(JSON.stringify(shape)).digest('hex').slice(0, 16);
}
function hasUnboundThinking(messages) {
  return messages.some((m, i) => m && m.role === 'assistant' && Array.isArray(m.content) && m.content.some((b) => b && b.type === 'thinking'
    && b.signature !== promptPrefixHash(messages.slice(0, i))));
}
// Ab der letzten echten Nutzer-Nachricht: ein Szenario ueber mehrere Nachrichten zaehlt nur die laufende Tool-Schleife.
function currentRun(messages) {
  for (let i = messages.length - 1; i >= 0; i--) {
    const m = messages[i];
    if (m && m.role === 'user' && (typeof m.content === 'string' || (m.content || []).some((p) => p && p.type === 'text'))) return messages.slice(i);
  }
  return messages;
}

// ---- Response-Builder ---------------------------------------------------------------------------
// thinking: ein Denkblock VOR jedem tool_use, wie ihn die
// 5.5-Modelle von sich aus senden. n8n spielt den Aufruf danach ueber einen anderen Weg zurueck (buildSteps:
// Anthropic-Inhaltsbloecke statt tool_calls) -- genau dort gingen bis n8n 2.44 die Angaben verloren (n8n-Fix
// #41241 ab 2.45, Regressionswache). Immer an = jeder Mock-Tier faehrt den Live-Weg.
// calls: ein Aufruf je Turn, oder bei `parallel: true` alle Aufrufe des Szenarios als mehrere tool_use-Bloecke unter EINEM
// gemeinsamen Denkblock (die Form, die das Modell bei zwei Buchungen in einer Nachricht ohne disable_parallel_tool_use schickt).
function anthropicToolUse(calls, k, signature) {
  const blocks = calls.map((call, i) => ({ type: 'tool_use', id: 'toolu_' + k + (i ? '_' + i : ''), name: call.tool, input: call.args || {} }));
  blocks.unshift({ type: 'thinking', thinking: '', signature: signature || 'mock-signature-' + k });
  return { id: 'msg_' + k, type: 'message', role: 'assistant', model: 'claude-mock',
    content: blocks, stop_reason: 'tool_use', stop_sequence: null, usage: { input_tokens: 1, output_tokens: 1 } };
}
// {{result:feld}} in den Angaben eines Aufrufs: der juengste Wert dieses Feldes aus den Werkzeug-Ergebnissen der Anfrage. Nummern vergibt
// erst die Datenbank. Ohne Treffer bleibt der Platzhalter stehen.
function fillResults(calls, body) {
  const text = JSON.stringify(calls);
  if (text.indexOf('{{result:') === -1) return calls;
  const request = JSON.stringify(body);
  return JSON.parse(text.replace(/\{\{result:(\w+)\}\}/g, (all, field) => {
    const hits = [...request.matchAll(new RegExp('\\\\"' + field + '\\\\":\\s*(?:\\\\")?([\\w-]+)', 'g'))];
    return hits.length ? hits[hits.length - 1][1] : all;
  }));
}
// Zurueckgespielte Aufrufe ohne ihre Angaben: das j-te assistant-tool_use der Historie gegen die Angaben, die der Mock
// selbst emittiert hat (eligible[j].args). Treffer = n8n hat sie verloren (Befund: das Modell
// wiederholte den "leeren" Aufruf mit neuer Karte) -> mock_route_test schlaegt fehl.
// parallel: die Bloecke EINES Turns gehoeren der Reihe nach zu eligible[0..n-1] (sonst ein Turn = ein Aufruf).
function replayLostInputs(messages, eligible, parallel) {
  const lost = [];
  let j = 0;
  for (const m of messages) {
    if (!m || m.role !== 'assistant' || !Array.isArray(m.content)) continue;
    const uses = m.content.filter((p) => p && p.type === 'tool_use');
    if (!uses.length) continue;
    uses.forEach((u, i) => {
      const e = eligible[parallel ? i : j];
      const want = e && e.args ? e.args : {};
      if (Object.keys(want).length && (!u.input || typeof u.input !== 'object' || !Object.keys(u.input).length)) lost.push(u.name);
    });
    j++;
  }
  return lost;
}
// Nur parallel-Szenarien: n8n 2.45 haengt die gemeinsame KI-Nachricht nur an den ersten Schritt und liest je Schritt
// tool_calls[0] -> die Historie kann Bloecke verlieren. Anthropic lehnt einen Turn ab, dessen tool_use keinen tool_result in
// der naechsten user-Nachricht hat -> fehlende Bloecke ('dropped:<n>') und unbeantwortete ('unpaired:<tool>') melden.
function replayPairing(messages, eligible, parallel) {
  const problems = [];
  if (!parallel) return problems;
  for (let i = 0; i < messages.length; i++) {
    const m = messages[i];
    if (!m || m.role !== 'assistant' || !Array.isArray(m.content)) continue;
    const uses = m.content.filter((p) => p && p.type === 'tool_use');
    if (!uses.length) continue;
    if (uses.length < eligible.length) problems.push('dropped:' + (eligible.length - uses.length));
    const next = messages[i + 1];
    const answered = next && next.role === 'user' && Array.isArray(next.content)
      ? next.content.filter((p) => p && p.type === 'tool_result').map((p) => p.tool_use_id) : [];
    for (const u of uses) if (answered.indexOf(u.id) === -1) problems.push('unpaired:' + u.name);
  }
  return problems;
}
function anthropicText(text) {
  return { id: 'msg_final', type: 'message', role: 'assistant', model: 'claude-mock',
    content: [{ type: 'text', text: text || 'done' }], stop_reason: 'end_turn', stop_sequence: null,
    usage: { input_tokens: 1, output_tokens: 1 } };
}

// Test-Ausloeser leere Antwort (llm_gateway_test (q), real_ingress ri190/ri191):
// __mock_empty_<once|always>[_blank|_thinking|_signal|_signalmood|_signaltext|_signalhand|_toolname|_maxtokens|_tooluse|_tooluse_other|_tooluse_text]__, nur in der letzten Nachricht
// gelesen (im Verlauf spaeterer Anfragen steht der Marker noch). once = leer, ausser dieselbe Anfrage bekam eben erst (EMPTY_PAIR_MS)
// die leere Antwort: das ist der Neuversuch. Ohne Frist ginge ein wiederholter Testlauf auch ohne Neuversuch gruen durch.
// _tooluse: nur ein Denk-Block, stop_reason tool_use ohne tool_use-Block (Form C2 der Weiterleit-Zaehlung,
// Get-RouterFailClass in scripts/dev/lib/run_outcome_checks.ps1); _tooluse_other: dazu ein Block erfundener Art (Feld blocks
// zaehlt ihn als other); _tooluse_text: Text-Block mit Inhalt statt Denken (nicht leer, kein Neuversuch). _signal/_signalmood: nur die
// Signal-Zeile des Routers ohne Werkzeug-Aufruf, auf zwei Text-Bloecke verteilt bzw. klein, mit Stimmung und Marker-Zeilen; _signaltext: Signal + Satz, _signalhand: Signal + Abgabe mit Ziel (kein Neuversuch); _toolname: Aufruf als Text statt als Werkzeug.
const EMPTY_RE = /__mock_empty_(once|always)(?:_(blank|thinking|signalmood|signaltext|signalhand|signal|toolname|maxtokens|tooluse_other|tooluse_text|tooluse))?__/;
const MOCK_OTHER_BLOCK = { type: 'mock_future_block', data: 'mock' };
const EMPTY_PAIR_MS = 5000;
const emptyAt = new Map();
function emptyReply(payload, messages, raw) {
  const m = EMPTY_RE.exec(JSON.stringify(messages[messages.length - 1] || ''));
  if (!m) return null;
  if (m[1] === 'once') {
    const key = crypto.createHash('sha256').update(raw).digest('hex');
    const retry = Date.now() - (emptyAt.get(key) || 0) < EMPTY_PAIR_MS;
    if (retry) { emptyAt.delete(key); return null; }
    emptyAt.set(key, Date.now());
  }
  const think = { type: 'thinking', thinking: '', signature: 'mock-signature-empty' };
  const text = (...parts) => parts.map((t) => ({ type: 'text', text: t }));
  const content = { blank: text(' \n'), thinking: [think], tooluse: [think],
    signal: [think, ...text('FRA', 'ME')], signalmood: text('**noframe love**\nNEXT_STEP\nHANDOVER\nCHOICES a | b\n'), signaltext: text('FRAME\nIch schaue nach.'), signalhand: text('FRAME\nHANDOVER: finance'), toolname: text('Call_agent_finance_\n\nWas steht an?'),
    tooluse_other: [think, MOCK_OTHER_BLOCK], tooluse_text: text('Ich schaue nach.') }[m[2]] || [];
  const stop = m[2] === 'maxtokens' ? 'max_tokens' : (/^tooluse/.test(m[2] || '') ? 'tool_use' : 'end_turn');
  return Object.assign({}, payload, { content, stop_reason: stop });
}

// Test-Ausloeser Zaehl-Fehler (llm_gateway_test (s7)): __mock_shape_poison__ in der letzten Nachricht -> ein Textblock, dessen text ein
// Objekt ist, das sich nicht in einen Text wandeln laesst ({"toString":1,"valueOf":1}): String() wirft. So wirft der Zaehler der
// Antwort-Form im Gateway (JSON und Stream), ohne dass der Gateway dafuer einen Test-Schalter braucht. Feste usage-Zahlen, damit die
// Antwort direkt und ueber den Gateway Byte fuer Byte gleich ist. __mock_shape_unreadable__ -> Status 200 mit einem Body, der kein
// JSON ist (der Gateway kann die Form nicht lesen); __mock_shape_array__ -> Status 200 mit dem Body [] (JSON, aber kein Objekt).
const POISON_RE = /__mock_shape_(poison|unreadable|array)__/;
function poisonReply(body) {
  const messages = body && Array.isArray(body.messages) ? body.messages : [];
  const m = POISON_RE.exec(JSON.stringify(messages[messages.length - 1] || ''));
  if (!m) return null;
  if (m[1] === 'unreadable') return { raw: 'mock: no json' };
  if (m[1] === 'array') return { raw: '[]' };
  return { id: 'msg_poison', type: 'message', role: 'assistant', model: 'claude-mock',
    content: [{ type: 'text', text: { toString: 1, valueOf: 1 } }], stop_reason: 'end_turn', stop_sequence: null,
    usage: { input_tokens: 1, output_tokens: 1 } };
}

// Test-Ausloeser Werkzeug-Name (llm_gateway_test (r); real_ingress nutzt das Szenario-Feld router_unknown_tool): __mock_unknown_tool[<name>]__ in der letzten
// Nachricht einer Router-Anfrage (bietet ein Call_*-Werkzeug an) -> tool_use mit genau diesem Namen, in jeder Runde, auch
// wenn die Anfrage ihn nicht anbietet. So ruft das Modell ein Werkzeug, das n8n nicht kennt: n8n verwirft den Aufruf und
// fragt erneut, bis maxIterations greift. Nur Router-Anfragen: der Spezialist bekommt dieselbe Nutzer-Nachricht und soll
// normal antworten.
const UNKNOWN_TOOL_RE = /__mock_unknown_tool\[([^\]]{1,200})\]__/;
function unknownToolReply(body) {
  const messages = Array.isArray(body.messages) ? body.messages : [];
  if (!anthropicOffered(body).some((t) => /^Call_/.test(t))) return null;
  const m = UNKNOWN_TOOL_RE.exec(JSON.stringify(messages[messages.length - 1] || ''));
  return m ? anthropicToolUse([{ tool: m[1], args: {} }], 0, null) : null;
}

// Echtes Anthropic-SSE (message_start / content_block_* / message_delta / message_stop) aus einem Payload —
// usage-Eingabefelder in message_start, output_tokens in message_delta (wie die echte API).
function sseFrames(p) {
  const out = [];
  const ev = (type, data) => out.push('event: ' + type + '\ndata: ' + JSON.stringify(Object.assign({ type }, data)) + '\n\n');
  const u = p.usage || {};
  const startUsage = Object.assign({}, u, { output_tokens: 1 });
  ev('message_start', { message: Object.assign({}, p, { content: [], stop_reason: null, usage: startUsage }) });
  ev('ping', {});
  (p.content || []).forEach((b, i) => {
    if (b.type === 'tool_use') {
      ev('content_block_start', { index: i, content_block: { type: 'tool_use', id: b.id, name: b.name, input: {} } });
      ev('content_block_delta', { index: i, delta: { type: 'input_json_delta', partial_json: JSON.stringify(b.input || {}) } });
    } else if (b.type === 'thinking') {
      ev('content_block_start', { index: i, content_block: { type: 'thinking', thinking: '', signature: '' } });
      ev('content_block_delta', { index: i, delta: { type: 'signature_delta', signature: b.signature || '' } });
    } else if (b.type === MOCK_OTHER_BLOCK.type) {
      ev('content_block_start', { index: i, content_block: b });   // erfundene Art unveraendert: sonst saehe der Stream nie other
    } else {
      ev('content_block_start', { index: i, content_block: { type: 'text', text: '' } });
      ev('content_block_delta', { index: i, delta: { type: 'text_delta', text: b.text || '' } });
    }
    ev('content_block_stop', { index: i });
  });
  ev('message_delta', { delta: { stop_reason: p.stop_reason, stop_sequence: null }, usage: { output_tokens: u.output_tokens || 1 } });
  ev('message_stop', {});
  return out.join('');
}

function systemTextOf(body) {
  return !body ? '' : (typeof body.system === 'string' ? body.system
    : (Array.isArray(body.system) ? body.system.map((s) => (s && s.text) || '').join('\n') : ''));
}
// Szenario-Feld final_when_system [{contains, final}]: steht `contains` im System-Prompt, gilt dessen final (erster Treffer).
// So spielt der Mock ein Modell, das einer Zeile des Kontext-Kopfs folgt (z. B. dem naechsten Schritt aus der DB); ohne die
// Zeile antwortet er wie das echte Modell ohne sie. Der deterministische Teil (DB-Feld, Kopfzeile) ist damit gratis pruefbar.
function finalFor(scenario, body) {
  const alt = scenario && Array.isArray(scenario.final_when_system) ? scenario.final_when_system : [];
  if (alt.length) {
    const sys = systemTextOf(body);
    for (const a of alt) if (a && a.contains && sys.indexOf(a.contains) !== -1) return a.final;
  }
  return scenario && scenario.final;
}

// Entscheidungslogik: offered/task/k extrahieren, dann das Szenario-Mapping, dann der Payload.
function decide(body) {
  const scenarios = loadScenarios();
  const messages = Array.isArray(body.messages) ? body.messages : [];
  const offered = anthropicOffered(body);
  const task = anthropicTaskText(messages);
  const scenario = pickScenario(scenarios, task, anthropicTaskText(currentRun(messages)));
  const bound = !!(scenario && scenario.thinking_binding === true);
  // per_run: nur die Werkzeug-Runden seit der letzten Nutzer-Nachricht zaehlen (ein zweiter Lauf desselben Agenten traegt die
  // erste Runde im Gedaechtnis mit und riefe sonst kein Werkzeug mehr, z. B. die Uebergabe-Kette real_ingress ri123).
  const run = (bound || (scenario && scenario.per_run === true)) ? currentRun(messages) : messages;
  const k = anthropicPriorTurns(run);
  if (bound && hasUnboundThinking(messages)) {
    return { payload: anthropicText('unused'), why: 'thinking-binding-400', offered, task, http_status: 400 };
  }
  // delay_ms (optional): Antwort erst nach dieser Zeit -> ein "langsames" LLM fuer die "Bot denkt nach"-Schleife
  // (mock_route_test [thinking-keepalive]); gilt fuer jeden Turn des Szenarios.
  const delay = (scenario && Number(scenario.delay_ms)) || 0;
  if (!scenario || !Array.isArray(scenario.calls)) {
    // scripted = reines Antwort-Szenario ohne calls, dessen `final` JSON ist (z. B. die Vision-Antwort eines
    // Dokument-Tools): die gewollte Antwort, die der Schema-Platzhalter NICHT ueberschreiben darf. Freitext-finals
    // (Chat-Szenarien) bleiben fuer Schema-Calls beim Platzhalter.
    return { payload: anthropicText(finalFor(scenario, body)), why: 'no-scenario-or-no-calls', offered, task,
      scripted: isJson(scenario && scenario.final), delay,
      stop_reason: scenario && scenario.stop_reason, http_status: scenario && Number(scenario.http_status) };
  }
  // Nur die Calls, deren Tool im Request ANGEBOTEN wird (Namespace-Filter Orchestrator vs Agent).
  const eligible = scenario.calls.filter((c) => offered.indexOf(c.tool) !== -1);
  // parallel (Szenario-Feld): alle angebotenen Calls in EINEM Turn (ein Denkblock, mehrere tool_use-Bloecke).
  const parallel = scenario.parallel === true;
  const replay_lost = replayLostInputs(run, eligible, parallel).concat(replayPairing(run, eligible, parallel));
  const turns = parallel ? Math.min(eligible.length, 1) : eligible.length;
  if (k < turns) {
    const calls = fillResults(parallel ? eligible : [eligible[k]], body);
    return { payload: anthropicToolUse(calls, k, bound ? promptPrefixHash(messages) : null),
      why: 'tool-call:' + calls.map((c) => c.tool).join('+') + ' turn=' + k, offered, task, delay, replay_lost };
  }
  // Woertliches Weiterreichen (Orchestrator-Relay): nach einem Spezialisten-Aufruf antwortet der Router nur mit dem
  // Signal FRAME/NOFRAME (Prompt-Regel 6) — der Workflow haengt die Spezialisten-Antwort selbst an. Der Router ist der
  // Request, der Call_*-Tools anbietet; final_router (optional) ersetzt dort das Spezialisten-final, Default NOFRAME.
  const isRouter = offered.some((t) => /^Call_/.test(t));
  // router_unknown_tool (Szenario-Feld, real_ingress ri193/ri195): nach den gescripteten Aufrufen ruft der Router in jeder weiteren
  // Runde dieses nicht angebotene Werkzeug; n8n verwirft den Aufruf und fragt neu, bis maxIterations greift.
  if (isRouter && typeof scenario.router_unknown_tool === 'string' && scenario.router_unknown_tool) {
    return { payload: anthropicToolUse([{ tool: scenario.router_unknown_tool, args: {} }], k, null), why: 'router-unknown-tool', offered, task, delay, replay_lost };
  }
  if (isRouter && eligible.length > 0) {
    return { payload: anthropicText(scenario.final_router || 'NOFRAME'), why: 'router-signal-after-' + eligible.length + '-calls', offered, task, delay, replay_lost };
  }
  return { payload: anthropicText(finalFor(scenario, body)), why: 'final-after-' + eligible.length + '-calls', offered, task, delay, replay_lost };
}

function logLine(entry) {
  try { fs.appendFileSync(LOG_FILE, JSON.stringify(Object.assign({ t: new Date().toISOString() }, entry)) + '\n'); }
  catch (e) { /* Logging-Fehler nie den Response kippen */ }
}

// Je strengem Werkzeug "Name:Pflichtfelder:geschlossen" (llm_gateway_test (s11)).
function strictTools(body) {
  return ((body && body.tools) || []).filter((t) => t && t.strict === true)
    .map((t) => t.name + ':' + (t.input_schema.required || []).join('+') + ':' + (t.input_schema.additionalProperties === false));
}

let connSeq = 0;
const server = http.createServer((req, res) => {
  if (req.url === '/__health') { res.writeHead(200, { 'Content-Type': 'text/plain' }); res.end('ok'); return; }
  if (typeof req.url === 'string' && req.url.indexOf('/__upstream_error') === 0) {
    const q = new URL(req.url, 'http://127.0.0.1').searchParams;
    upstreamErrorAll = q.get('off') ? null : (recordedError(q.get('name') || '') ? q.get('name') : null);
    logLine({ method: '__upstream_error', name: upstreamErrorAll });
    res.writeHead(200, { 'Content-Type': 'application/json' }); res.end(JSON.stringify({ ok: true, name: upstreamErrorAll })); return;
  }
  if (req.url === '/__scenarios' && req.method === 'POST') {
    const parts = [];
    req.on('data', (c) => parts.push(c));
    req.on('end', () => {
      let list = null;
      try { list = JSON.parse(Buffer.concat(parts).toString('utf8')); } catch (e) { /* 400 unten */ }
      const ok = Array.isArray(list);
      if (ok) extraScenarios = list;
      logLine({ method: '__scenarios', ok, count: ok ? list.length : null });
      res.writeHead(ok ? 200 : 400, { 'Content-Type': 'application/json' }); res.end(JSON.stringify({ ok }));
    });
    return;
  }
  // Verbindungs-Nummer je TCP-Verbindung (llm_gateway_test (o): frische vs. wiederverwendete Upstream-Verbindung).
  if (!req.socket.mockConn) req.socket.mockConn = ++connSeq;
  const conn = req.socket.mockConn;
  const chunks = [];
  req.on('data', (c) => chunks.push(c));
  req.on('end', () => {
    if (!isAnthropic(req.url)) {
      const g = geminiRoute(req, Buffer.concat(chunks).toString('latin1'));
      if (g) {
        logLine({ url: req.url, dialect: 'gemini', decision: g.why });
        res.writeHead(g.status, Object.assign({ 'Content-Type': 'application/json' }, g.headers || {}));
        res.end(JSON.stringify(g.body));
        return;
      }
      // Kein bedienter Pfad (z. B. Gemini-Transkription einer unmarkierten Datei) -> 404, aufgezeichnet.
      logLine({ url: req.url, dialect: 'other', decision: 'not-found-404' });
      res.writeHead(404, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({ error: { code: 404, message: 'mock-llm: nur /v1/messages (Anthropic) und markierte Gemini-Transkription werden bedient' } }));
      return;
    }
    const raw = Buffer.concat(chunks).toString('utf8');
    let body = {};
    try { body = JSON.parse(raw); } catch (e) { /* leer lassen */ }
    // Vor allen Sonderwegen, damit auch eine Anfrage mitsteht, die einen Fehler oder nie eine Antwort bekommt.
    if (FULL_LOG) logLine({ method: '__request', url: req.url, body });
    const markers = cacheMarkers(body || {});
    // Aufgezeichneter Anbieter-Fehler (Marker oder Schalter, s. ERRORS_FILE): mit Zeile im Log, damit Tests die Versuche zaehlen.
    const errMark = /__mock_upstream_err_([a-z0-9_]{1,40})__/.exec(raw);
    const errName = errMark ? errMark[1] : upstreamErrorAll;
    const errRec = errName ? recordedError(errName) : null;
    if (errRec) {
      logLine({ url: req.url, dialect: 'anthropic', conn, model: body ? body.model : null, decision: 'upstream-error:' + errName,
        max_tokens: body ? body.max_tokens : null, markers });
      sendRecordedError(res, errRec);
      return;
    }
    // Test-Ausloeser (llm_gateway_test.ps1): Anthropic lehnt die Haltepunkte ab -> der Gateway muss EINMAL ohne
    // Einfuegen wiederholen. Ohne Marker (die Wiederholung) normal weiter.
    if (raw.indexOf('__mock_400_cache_control__') !== -1 && (markers.top || markers.tool || markers.system)) {
      logLine({ url: req.url, dialect: 'anthropic', markers, decision: 'forced-400-cache_control', wf_tag_seen: raw.indexOf('<<la-wf:') !== -1 });
      res.writeHead(400, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({ type: 'error', error: { type: 'invalid_request_error', message: 'mock: cache_control rejected' } }));
      return;
    }
    // Test-Ausloeser (llm_gateway_test (s11)): Anthropic lehnt ein strenges Werkzeug-Schema ab.
    if (raw.indexOf('__mock_400_strict__') !== -1 && strictTools(body).length) {
      logLine({ url: req.url, dialect: 'anthropic', markers, decision: 'forced-400-strict' });
      res.writeHead(400, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({ type: 'error', error: { type: 'invalid_request_error', message: 'Schema is too complex for compilation.' } }));
      return;
    }
    // Test-Ausloeser (llm_gateway_test (o)): still tote Keep-Alive-Verbindung. Die erste Anfrage mit Marker auf einer
    // Verbindung wird beantwortet, jede weitere mit Marker auf DERSELBEN Verbindung bekommt nie ein Byte (kein FIN,
    // kein RST) — wie ein Gegenueber, das die Verbindung verworfen hat, ohne es zu melden.
    if (raw.indexOf('__mock_blackhole_reuse__') !== -1) {
      if (req.socket.mockBlackhole) {
        logLine({ url: req.url, dialect: 'anthropic', conn, decision: 'blackhole', max_tokens: body ? body.max_tokens : null });
        setTimeout(() => req.socket.destroy(), 30000).unref();   // roter Lauf: nicht bis requestTimeout (300 s) offen lassen
        return;
      }
      req.socket.mockBlackhole = true;
      // Leerlauf-Schliessen des Node-Servers (keepAliveTimeout, Standard 5 s, setzt nach jeder Antwort den Socket-Timeout)
      // fuer diese Verbindung aus: es schickte ein FIN, und der Gateway verwuerfe den Socket von selbst — der Fall waere
      // nie rot. Das echte Gegenueber haelt Leerlauf-Verbindungen deutlich laenger.
      res.on('finish', () => setImmediate(() => req.socket.setTimeout(0)));
    }
    // Test-Ausloeser (llm_gateway_test (o)): legitim langsame Antwort (__mock_delay_ms_<n>__), ohne Szenario-Datei.
    const slow = /__mock_delay_ms_(\d{1,6})__/.exec(raw);
    let out;
    try { out = decide(body); }
    catch (e) { out = { payload: anthropicText('mock-error'), why: 'exception:' + (e && e.message), offered: [], task: '' }; }
    if (slow) out.delay = Number(slow[1]);
    const unknownTool = body ? unknownToolReply(body) : null;
    if (unknownTool) { out.payload = unknownTool; out.why = 'unknown-tool'; }
    // Direkte JSON-Schema-Aufrufe (output_config.format) ohne gescriptete Antwort bekommen statt Freitext einen
    // schema-plausiblen Platzhalter (vorher auch MIT Szenario -> tc49/tc51 lasen nie ihre Szenario-Werte).
    const fmt = body && body.output_config && body.output_config.format;
    if (fmt && fmt.schema && out.payload.stop_reason === 'end_turn' && !out.scripted) {
      out.payload = anthropicText(JSON.stringify(fromSchema(fmt.schema)));
      out.why += '+schema-placeholder';
    }
    // Fehlerbilder der Monitor-Probe (monitor_probe_test mf10): Szenario-Felder stop_reason und http_status.
    if (out.stop_reason) out.payload.stop_reason = out.stop_reason;
    const empty = emptyReply(out.payload, (body && body.messages) || [], raw);
    if (empty) { out.payload = empty; out.why += '+empty'; }
    out.payload.usage = Object.assign(mockUsage(markers), { output_tokens: 1 });
    const poison = poisonReply(body);
    if (poison && poison.raw) { out.raw = poison.raw; out.why = 'shape-unreadable'; }
    else if (poison) { out.payload = poison; out.why = 'shape-poison'; }
    // Aufzeichnung (eine JSON-Zeile je Call; der Harness liest sie via `docker exec cat`).
    // system_tail: die letzten Zeichen des System-Prompts (dort stehen die wechselnden Runtime-Flags vor der Sprachregel, z. B.
    // "persona: butler") -> real_ingress_test prueft gratis, dass ein Flag das Modell erreicht.
    const sysText = systemTextOf(body);
    logLine({ url: req.url, dialect: 'anthropic', conn, model: body ? body.model : null, offered: out.offered, task: out.task, decision: out.why, markers,
      replay_lost: out.replay_lost || [],                   // mock_route_test: zurueckgespielte Aufrufe ohne Angaben
      file_blocks: fileBlocks(body && body.messages),       // infra_test: wie viele verschiedene Dateien im Request stehen
      system_tail: sysText.slice(-900),
      // Workflow-Kennung des Gateways (Kosten-Report): darf upstream NIE ankommen, weder als Kennzeile im Body noch
      // als Header -> llm_gateway_test + die Mock-Tiers pruefen beide Felder.
      wf_tag_seen: raw.indexOf('<<la-wf:') !== -1,
      wf_header_seen: req.headers['x-lifeagents-workflow'] !== undefined,
      has_system: !!(body && body.system !== undefined),
      tool_choice: (body && body.tool_choice) || null,      // llm_gateway_test (j): ein Werkzeug je Antwort
      strict_tools: strictTools(body),                      // llm_gateway_test (s11): strenge Werkzeug-Aufrufe
      max_tokens: body ? body.max_tokens : null });          // llm_gateway_test (k): Keep-Alive = max_tokens 0
    // Streaming (body.stream) -> echtes Anthropic-SSE; sonst JSON. Recherche-verifiziert: der Node ruft
    // non-streaming (JSON) -> der JSON-Pfad ist der Live-Pfad; SSE deckt den Gateway-Test ab.
    const send = () => {
      if (out.raw) {
        res.writeHead(200, { 'Content-Type': 'application/json' });
        res.end(out.raw);
      } else if (out.http_status) {
        res.writeHead(out.http_status, { 'Content-Type': 'application/json' });
        res.end(JSON.stringify({ type: 'error', error: { type: 'api_error', message: 'mock: forced http ' + out.http_status } }));
      } else if (body && body.stream === true) {
        res.writeHead(200, { 'Content-Type': 'text/event-stream' });
        res.end(sseFrames(out.payload));
      } else {
        res.writeHead(200, { 'Content-Type': 'application/json' });
        res.end(JSON.stringify(out.payload));
      }
    };
    if (body && body.max_tokens === 0 && raw.indexOf('__mock_keepalive_hang__') !== -1) return;   // llm_gateway_test (k2): nie eine Antwort
    // Keep-Alive des Gateways (max_tokens 0) nie verzoegern.
    if (out.delay > 0 && !(body && body.max_tokens === 0)) setTimeout(send, out.delay); else send();
  });
});

if (require.main === module) {
  server.listen(PORT, '127.0.0.1', () => {
    logLine({ method: '__start', port: PORT, scenarios: SCENARIOS_FILE });
    process.stdout.write('mock-llm (anthropic) listening on 127.0.0.1:' + PORT + ' (scenarios: ' + SCENARIOS_FILE + ')\n');
  });
} else {
  module.exports = { datePlaceholderValue, resolveDatePlaceholders, server };   // fuer scripts/dev/date_placeholder_test.ps1
}
