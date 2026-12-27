// Stündliche Warnung „Konto wird knapp“, je Lauf höchstens ein Konto und jede Lage nur einmal.
import { promptCron } from '../lib/prompt_cron.ts';

export default promptCron('remind_account_short', 'finance.fn_account_short_due');
