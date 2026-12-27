// Zeilen einer Änderungs-Karte: alt → neu und die nächste Zahlung. Zwilling der Zeilen in set_*.ps1 und von Get-FinanceNextDueLine
// (packages/finance/build/workflows/hitl_lines.ps1); gleich hält sie test/finance_lib.test.ts.
import type { CardLine, CardValue } from '../../../../provisioning/kern/src/types.ts';
import { eur, tpl } from './card_lines.ts';

type V = CardValue;

// Ob die Zeile auf die Karte gehört, entscheidet der Aufrufer: lines(!!p.status && change(…)).
export const change = (label: string, from: V, to: V): CardLine => tpl(label, 'finance.tpl.change', { from, to });
// planned = previous_planned des Probelaufs: Der alte Wert gilt noch nicht, er war erst geplant.
export const changePlanned = (label: string, from: V, to: V, planned: V): CardLine => tpl(label, planned ? 'finance.tpl.change_planned' : 'finance.tpl.change', { from, to });

// Nächste Zahlung oder Ausführung nach dem Wieder-Aktivieren, Tag und Betrag aus dem Probelauf. notOn = Tag eines neuen Betrags, der schon
// als „Gilt ab“ auf der Karte steht. Ohne currency in Euro, wo das Datenmodell Euro führt.
export const nextDue = (label: string, date: V, amount: V, o: { currency?: V; notOn?: V } = {}): CardLine | false =>
  !!date && date !== o.notOn && tpl(label, 'finance.tpl.amount_on_date', { amount: o.currency === undefined ? eur(amount) : { kind: 'money', value: amount, currency: o.currency }, date: { kind: 'date', value: date } });
