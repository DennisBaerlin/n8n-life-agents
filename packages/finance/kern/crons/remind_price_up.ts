// Tägliche Meldung „Preis gestiegen“, höchstens eine je Empfänger.
import { promptCron } from '../lib/prompt_cron.ts';

export default promptCron('remind_price_up', 'finance.fn_price_up_due');
