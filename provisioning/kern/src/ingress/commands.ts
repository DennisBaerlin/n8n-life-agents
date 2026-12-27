// Befehle einer geschriebenen Nachricht. Alles, was hier nicht steht, ist normaler Text für den Verteiler.
import { codeOf } from '../log.ts';
import type { InlineButton } from '../types.ts';
import { sendHelp } from './help.ts';
import type { Incoming } from './message.ts';
import { isOpenPhrase, sendOpenList } from './open_list.ts';
import type { IngressDeps } from './types.ts';
import { commandOf } from './update.ts';

interface Welcome { kind: 'new' | 'back'; text: string; buttons: { text: string; callback_data: string }[] }

// null: kein Befehl. dispatch: Befehl eines Pakets, den ein Agent beantwortet.
export async function handleCommand(x: Incoming, d: IngressDeps): Promise<null | { done: true } | { dispatch: { agent: string; task: string } }> {
  const { chatId, from, step, ctx: { sender } } = x;
  const done = { done: true } as const;
  const text = x.m.text ?? '';
  const command = commandOf(text);
  if (!command) {
    // Unlesbar zählt nicht als Satz: Der Verteiler versteht die Frage auch.
    if (!await isOpenPhrase(text, d.db).catch((err: unknown) => { d.log('ingress_error', { where: 'open_phrase', code: codeOf(err) }); return false; })) return null;
    step('open_list'); await sendOpenList(chatId, d); return done;
  }
  const personId = sender.person_id ?? '';
  switch (command.name) {
    case '/help': case '/hilfe': step('help'); await sendHelp(chatId, d); return done;
    case '/onboarding': step('menu_onboarding'); await d.menus.onboarding(chatId); return done;
    case '/language': case '/sprache': step('menu_language'); await d.menus.language({ personId, chatId, mode: 'self', ...(await suggested(from.language_code, d)) }); return done;
    case '/persona': step('menu_persona'); await d.menus.persona(personId, chatId); return done;
    case '/reminders': case '/erinnerungen': step('menu_reminders'); await d.menus.reminders(chatId); return done;
    case '/costs': case '/kosten': step('menu_cost'); await d.menus.cost(chatId); return done;
    case '/open': case '/offen': step('open_list'); await sendOpenList(chatId, d); return done;
  }
  if (command.name === '/start' && !command.rest) { await (sender.role === 'owner' ? welcomeOwner(x, d) : welcomeMember(x, d)); return done; }
  const own = d.manifests.commands.get(command.name);
  return own ? { dispatch: { agent: own.agent, task: own.task } } : null;
}

async function suggested(raw: string | undefined, d: IngressDeps): Promise<{ suggest?: string }> {
  const row = raw ? await d.db.as('host').one<{ code: string | null }>('SELECT agent.fn_normalize_language($1) AS code', [raw]) : null;
  return row?.code ? { suggest: row.code } : {};
}

async function welcomeOwner({ chatId, step, ctx }: Incoming, d: IngressDeps): Promise<void> {
  const w = (await d.db.as('host').one<{ w: Welcome }>('SELECT core.fn_render_welcome($1) AS w', [ctx.sender.lang]).catch((err: unknown) => {
    d.log('ingress_error', { where: 'welcome', code: codeOf(err) });
    return null;
  }))?.w;
  const text = w?.text || '👋 /help';
  step(w?.kind === 'back' ? 'welcome_back' : 'welcome_new');
  if (w?.kind === 'back') { await d.tg.sendText(chatId, text); return; }
  const t = await d.texts({ chatId, keys: ['core.welcome.btn_household', 'core.welcome.btn_help'] });
  const buttons: InlineButton[] = [
    { text: w?.buttons[0]?.text || t.text('core.welcome.btn_household'), data: 'onboarding:core:household' },
    { text: w?.buttons[1]?.text || t.text('core.welcome.btn_help'), data: 'help:overview' },
  ];
  await d.tg.sendText(chatId, text, { buttons: [buttons] });
}

async function welcomeMember(x: Incoming, d: IngressDeps): Promise<void> {
  x.step('welcome_member');
  const next = await x.nextStep();
  const t = await d.texts({ chatId: x.chatId, keys: ['core.welcome.member', 'core.next_step.example_neutral'] });
  await d.tg.sendText(x.chatId, t.fill('core.welcome.member', { example: next?.example || t.text('core.next_step.example_neutral') }));
}
