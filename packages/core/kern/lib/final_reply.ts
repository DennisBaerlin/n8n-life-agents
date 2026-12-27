import type { Json } from '../../../../provisioning/kern/src/types.ts';

// Pflichtfelder eines Werkzeugs mit fertiger Antwort, Wortlaut aus derselben Vorlage. Ohne Default: Das Modell muss sich festlegen.
export const ALSO_ASKED = { user_also_asked: { type: 'boolean', description: 'true when the current user message also asks something or wants anything else from you besides this step, also without a question mark (add the rule and is it worth it), or an earlier message about this step did and you have not answered it yet; false when there is only this step. true = your own answer is sent; false = it is dropped' } } as const;
export const SENTENCE_REPLY = { ...ALSO_ASKED, user_language: { type: 'string', description: 'Language of the words in the current user message as a two-letter code, e.g. de, en, ko; none when it has no words, only a file or a number' } } as const;
export const replyFor = (input: { user_also_asked?: Json }, text: string | null = '', onlyIf = true): string | null => (input.user_also_asked === false && onlyIf ? text : null);
