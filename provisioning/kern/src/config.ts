// Einstellungen des Kerns, nur aus der Umgebung. Ein Fehler nennt den Namen der Einstellung, nie ihren Wert.
import { fileURLToPath } from 'node:url';
import type { DbConfig } from './db.ts';
import { KernError } from './types.ts';

export interface KernConfig {
  db: DbConfig; apiKey: string; modelUrl: string; keepAliveHours: number; tgToken: string; tgUrl: string; ownerChatId: string; cardUrl: string;
  timeZone: string; secret: string; host: string; port: number; packagesDir: string; agents: '*' | readonly string[]; crons: readonly string[];
  // Nachrichten selbst bei Telegram abholen. Nur dann darf ownerChatId leer sein: Gekoppelt wird über diesen Eingang.
  ingress: boolean;
  // Die Übersicht ausliefern (app.ts); null = aus. path null = an, aber kern.env nennt keinen brauchbaren Pfad: Der Bot läuft trotzdem.
  app: { path: string | null; port: number } | null;
  // Abschrift von Sprachnachrichten; fehlt er, gibt es keine.
  googleApiKey: string | undefined;
  // Zugangsdaten eines Pakets nach Namen. Welcher Name wem gehört, prüft secretsFor (secrets.ts).
  packageSecret: (name: string) => string | undefined;
}

const MIN_SECRET = 32;
// Rand, Heimnetz-Weg und fremde Reverse Proxys zeigen fest hierher.
const APP_PORT = 5678;
const APP_PATH = /^app-[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$/;
const PACKAGES = fileURLToPath(new URL('../../../packages', import.meta.url));

export function loadConfig(env: Readonly<Record<string, string | undefined>>): KernConfig {
  const text = (name: string): string | undefined => env[name]?.trim() || undefined;
  const invalid = (name: string) => new KernError('config', `invalid_${name.toLowerCase()}`);
  const need = (name: string): string => {
    const value = text(name);
    if (!value) throw new KernError('config', `missing_${name.toLowerCase()}`);
    return value;
  };
  const number = (name: string, fallback: number, min: number, max: number, whole = true): number => {
    const raw = text(name);
    if (raw === undefined) return fallback;
    const value = Number(raw);
    if (!(value >= min && value <= max) || (whole && !Number.isInteger(value))) throw invalid(name);
    return value;
  };
  const url = (name: string, fallback: string): string => {
    const value = text(name) ?? fallback;
    if (!URL.canParse(value) || !/^https?:$/.test(new URL(value).protocol)) throw invalid(name);
    return value.replace(/\/+$/, '');
  };
  const list = (name: string): '*' | readonly string[] => {
    const names = (text(name) ?? '').split(',').map((n) => n.trim()).filter(Boolean);
    return names.includes('*') ? '*' : names;
  };

  const crons = list('KERN_CRONS');
  // „Alle“ schlösse jeden später gebauten Zeitplan ein, den die Auslieferung nicht nennt (test/cron_off.test.ts).
  if (crons === '*') throw invalid('KERN_CRONS');
  // Was dieses Gerät freigibt; schreibt der Installer. Leer = nichts, nicht gesetzt = keine Einschränkung (Tests).
  const ready = env.KERN_CRONS_READY === undefined ? null : list('KERN_CRONS_READY');
  if (ready === '*') throw invalid('KERN_CRONS_READY');

  const isOn = (name: string): boolean => {
    const value = text(name) ?? 'off';
    if (value !== 'on' && value !== 'off') throw invalid(name);
    return value === 'on';
  };
  const ingress = isOn('KERN_INGRESS');
  const appPath = text('KERN_APP_PATH') ?? '';

  const timeZone = text('HOUSEHOLD_TIMEZONE') ?? 'Europe/Berlin';
  try { new Intl.DateTimeFormat('en-US', { timeZone }); } catch { throw invalid('HOUSEHOLD_TIMEZONE'); }
  const ownerChatId = ingress ? text('OWNER_CHAT_ID') ?? '' : need('OWNER_CHAT_ID');
  if (ownerChatId && !/^[0-9]{1,18}$/.test(ownerChatId)) throw invalid('OWNER_CHAT_ID');
  const secret = need('KERN_SECRET');
  if (secret.length < MIN_SECRET) throw invalid('KERN_SECRET');

  return {
    db: {
      host: text('DB_POSTGRESDB_HOST') ?? '127.0.0.1', port: number('DB_POSTGRESDB_PORT', 5432, 1, 65535),
      database: need('DB_POSTGRESDB_DATABASE'), user: need('DB_POSTGRESDB_USER'), password: need('DB_POSTGRESDB_PASSWORD'),
      timeZone, rolePassword: (role) => text(`${role.toUpperCase()}_PASSWORD`),
    },
    apiKey: need('ANTHROPIC_API_KEY'), modelUrl: url('KERN_MODEL_URL', 'https://api.anthropic.com'),
    keepAliveHours: number('LLM_GATEWAY_KEEPALIVE_HOURS', 24, 0, 48, false),
    tgToken: need('TELEGRAM_BOT_TOKEN'), tgUrl: url('TELEGRAM_API_URL', 'https://api.telegram.org'), ownerChatId,
    cardUrl: url('CARD_RENDERER_URL', 'http://127.0.0.1:8085'),
    timeZone, secret, host: text('KERN_HOST') ?? '127.0.0.1', port: number('KERN_PORT', 8095, 1, 65535),
    packagesDir: env.KERN_PACKAGES_DIR?.trim() || PACKAGES, agents: list('KERN_AGENTS'), crons: ready ? crons.filter((key) => ready.includes(key)) : crons, packageSecret: text,
    ingress, app: isOn('KERN_APP') ? { path: APP_PATH.test(appPath) ? appPath : null, port: APP_PORT } : null, googleApiKey: text('GOOGLE_API_KEY'),
  };
}
