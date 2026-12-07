// Schritte von Hand für Knoten, die der Generator nicht übersetzt: Schlüssel "<ablauf>#<knoten>" (ein Knoten) oder
// "call:<ablauf>" (ganzer Unter-Ablauf) -> Funktion. Was fehlt, nennt missingParts (src/agent.mjs); der Dienst startet
// einen Agenten nur ohne offene Teile.
export const custom = {
  // Bei uns anders als n8n: Excel-Dateien liest der Kern nicht (n8n nutzt dafür eine eingebaute Bibliothek, der Kern hat
  // als einziges Fremd-Paket den Datenbank-Treiber). Der Knoten meldet einen Lesefehler, der Ablauf antwortet damit wie n8n
  // bei einer unlesbaren Datei. Betrifft nur Aufrufe mit accept=table (Bank-Export); kommt ein Paket mit solchen
  // Aufrufen in den Kern, braucht es hier einen echten Leser.
  'agent.tool_fetch_telegram_file#Read sheet': async () => ({ error: 'spreadsheet_not_supported' }),
};
