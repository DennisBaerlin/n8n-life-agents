import { postgresSelect } from '../../../core/kern/lib/postgres_select.ts';

// Welche Sichten es gibt, steht je Agent an seiner Bindung.
export default postgresSelect({ role: 'finance_ro', description: 'Run read-only SELECT queries against schema `finance` (role finance_ro).' });
