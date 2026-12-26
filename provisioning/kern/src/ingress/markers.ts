// Zeilen, die das Modell für das System schreibt (Knöpfe, nächster Schritt, bewusst nichts, Abgabe). Muster und Regeln wörtlich aus
// scripts/lib/next_step_marker.ps1 und choices_marker.ps1; dort steht auch, warum sie so sind.
const NEXT_STEP = /^\s*[Nn][Ee][Xx][Tt]_[Ss][Tt][Ee][Pp]\s*$/;
const CHOICES = /^\s*[*_]*\s*(?:CHOICES|(?:Choices|choices)(?=[^|]*\|))(?:[*_]*\s*:[*_]*\s*|[*_]+(?=\s|$)\s*|\s+)(.*?)[*_]*\s*$/;
const NO_REPLY = /^\s*NO_REPLY\s*$/;
export const MARKER_LINES = [NEXT_STEP, CHOICES, NO_REPLY];
export const HANDOVER_LINE = /^\s*[*_\x60]*HANDOVER(?:[\s:][*_\x60\s:]*(?:agent\.)?([a-z0-9_]*?))?[*_\x60.!:]*\s*$/;
const HANDOVER_LAST = new RegExp(HANDOVER_LINE.source, 'i');
export const FIRST_SENTENCE = /^(?:[^\n]|\n){12,}?(?:[!?]+[\x22\u201C\u201D\u00BB)]*(?=\s+[^a-zäöüß\s]|\s*$)|(?<![0-9])(?<!(?:^|[^A-Za-zÄÖÜäöüß])(?:[A-Za-zÄÖÜäöüß]|[Bb]zw|[Cc]a|[Nn]r|[Nn]o|[Ii]nkl|[Ee]xkl|[Zz]zgl|[Aa]bzgl|[Ee]inschl|[Uu]sw|[Ee]tc|[Dd]r|[Pp]rof|[Hh]r|[Ff]r|[Aa]bs|[Aa]rt|[Ee]vtl|[Gg]gf|[Gg]em|[Ll]t|[Mm]ax|[Mm]in|[Mm]tl|[Mm]onatl|[Jj]ährl|[Ss]td|[Cc]o|[Ss]t|[Ss]tr|[Tt]el|[Vv]gl|[Mm]io|[Mm]rd|[Tt]sd|[Mm]wSt|[Ii]nc|[Ll]td|[Mm]rs?|[Aa]pprox|[Jj]an|[Ff]eb|[Mm]rz|[Mm]är|[Mm]ar|[Aa]pr|[Jj]un|[Jj]ul|[Aa]ug|[Ss]ept?|[Oo][kc]t|[Nn]ov|[Dd]e[zc]))\.+[\x22\u201C\u201D\u00BB)]*(?=\s+[^a-zäöüß\s]|\s*$)|(?=\n\s*\n))/;
export const MORE_THAN_ONE_SENTENCE = /[.!?][\x22\u201C\u201D\u00BB)]*\s+[^a-zäöüß\s]/;

const isMarker = (line: string): boolean => MARKER_LINES.some((re) => re.test(line));
const joined = (lines: string[]): string => lines.join('\n').trim();
const lastFilled = (lines: string[]): string => lines.findLast((l) => l.trim() !== '') ?? '';

// Antwort des Verteilers ohne Inhalt: nur die Signal-Zeile oder ein Aufruf als Text (der Name allein auf einer Zeile), aber nie eine Abgabe mit
// Ziel, die führt das Netz aus. Wörtlich aus provisioning/llm_gateway/server.js, durch das der Kern nicht geht.
const SIGNAL_ONLY = /^[^A-Za-z\n]*(?:NOFRAME|FRAME)(?:[^A-Za-z\n]+(?:LOVE|CHEER|RELIEF|FUN))?[^A-Za-z\n]*$/i;
const WRITTEN_CALL = /^[\s*`]*Call_agent_\w+[\s*`]*$/m;
const HANDS_OVER = /^[\s*_]*HANDOVER[ \t*_:]+\w/m;
export function saidNothing(text: string): boolean {
  const said = text.split('\n').filter((l) => !/^\s*NEXT_STEP\s*$/i.test(l) && !/^[\s*_]*(?:CHOICES\b|HANDOVER[\s*_:]*$)/.test(l));
  return SIGNAL_ONLY.test(joined(said)) || (WRITTEN_CALL.test(text) && !HANDS_OVER.test(text));
}

export const firstSentence = (text: string): string => (FIRST_SENTENCE.exec(text)?.[0] ?? text).trim();

// text = alles außer den Abgabe-Zeilen, auch die übrigen Marken. cut = echte Abgabe (HANDOVER groß oder bekanntes Ziel): Dann ist sentence nur
// der erste Satz, und rest alles, was mehr als ein Satz oder eine Frage ist und eine Teilantwort sein kann. Sonst ist sentence der ganze Text.
export interface HandSplit { hand: boolean; target: string | null; text: string; sentence: string; cut: boolean; rest: string }
export function splitHandover(text: string, specialists: readonly string[]): HandSplit {
  // Als letzte Zeile zählt jede Schreibweise, mitten im Text nur HANDOVER groß mit bekanntem Ziel: „HANDOVER: Checkliste“ kann dort eine Überschrift sein.
  const inline = new RegExp(`^\\s*[*_\\x60]*HANDOVER[\\s:][*_\\x60\\s:]*(?i:(?:agent\\.)?(${specialists.join('|') || '(?!)'}))[*_\\x60.!:]*\\s*$`);
  const lines = text.split('\n');
  const last = lines.findLastIndex((l) => l.trim() !== '' && !isMarker(l));
  const sure = lines.map((l) => inline.exec(l));
  const end = HANDOVER_LAST.exec(lines[last] ?? '');
  const found = sure.findLast((m) => m !== null) ?? end;
  const kept = lines.filter((_l, i) => !sure[i] && !(end && i === last));
  const whole = joined(kept);
  if (!found) return { hand: false, target: null, text: whole, sentence: '', cut: false, rest: '' };
  const cut = sure.some((m) => m !== null) || /HANDOVER/.test(lines[last]!) || new RegExp(inline.source, 'i').test(lines[last]!);
  const clean = joined(kept.filter((l) => !isMarker(l) && !HANDOVER_LINE.test(l)));
  const partial = cut && (clean.includes('\n') || /[?？]\s*$/.test(clean) || MORE_THAN_ONE_SENTENCE.test(clean));
  return { hand: true, target: found[1]?.toLowerCase() || null, text: whole, sentence: cut ? firstSentence(clean) : whole, cut, rest: partial ? clean : '' };
}

// Entfernt die Marken überall. Wirkung haben NEXT_STEP und CHOICES nur am Ende; ob der Absender sie schreiben darf, prüft der Aufrufer.
export function stripMarkers(text: string): { text: string; nextStep: boolean; noReply: boolean; choices: string[] | null } {
  const lines = text.split('\n').map((l) => l.replace(/\r$/, ''));
  const said = lines.filter((l) => !NO_REPLY.test(l));
  const body = said.filter((l) => !NEXT_STEP.test(l));
  const options = (CHOICES.exec(lastFilled(body))?.[1] ?? '').split('|').map((o) => o.trim()).filter(Boolean);
  const usable = options.length >= 2 && options.length <= 3 && options.every((o) => o.length <= 24 && !/https?:|:\/\/|t\.me\//i.test(o));
  return { text: joined(body.filter((l) => !CHOICES.test(l))), nextStep: NEXT_STEP.test(lastFilled(said)), noReply: said.length < lines.length, choices: usable ? options : null };
}

// Für Antworten, die direkt hinausgehen, wie New-TelegramRelayChain mit -OpenTJs: Niemand übernimmt eine Abgabe, darum nennt notice den festen
// Text, der das sagt. Ein einzelner Satz fällt dann weg, denn er behauptete die Übergabe.
export function chatText(output: string, specialists: readonly string[]): { text: string; notice: 'core.orch.handover_open' | 'core.orch.handover_part' | null; rest: string } {
  const h = splitHandover(output, specialists);
  const text = joined(h.text.split('\n').filter((l) => !isMarker(l)));
  if (h.cut) return { text, notice: h.rest ? 'core.orch.handover_part' : 'core.orch.handover_open', rest: h.rest };
  // Eine zweifelhafte Abgabe ohne jeden Text: besser der feste Text als Schweigen.
  return { text, notice: h.hand && !text ? 'core.orch.handover_open' : null, rest: '' };
}
