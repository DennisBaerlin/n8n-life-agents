// Farben und Projekt-Zeichen der Bild-Karten (Fläche cards in scripts/lib/ui_tokens.ps1). Den Block schreibt
// scripts/build_ui_tokens.ps1 aus config/ui.tokens.json und config/ui.mark.svg; ui_token_lint prüft ihn.
/* ui-tokens:begin cards (erzeugt von scripts/build_ui_tokens.ps1, nicht von Hand aendern) */
export const TOKENS = {
  light: { 'ink': '#17212B', 'gray': '#55636E', 'hairline': '#E2E7EC', 'accent': '#12638A', 'accent-mid': '#A8D3E6', 'accent-pale': '#DCF0F8', 'ok': '#1E9E6A', 'ok-wash': '#E6F6EE', 'warn': '#C07E00', 'warn-wash': '#FDF3D8', 'alert': '#D23F44', 'alert-wash': '#FDE8E8', 'kid': '#7A5AF8', 'bg': '#FFFFFF', 'bg-soft': '#F1F8FB' },
  dark: { 'ink': '#EEF3F6', 'gray': '#A2B1BC', 'hairline': '#2A343C', 'accent': '#5DB7DD', 'accent-mid': '#2A5A70', 'accent-pale': '#183A4A', 'ok': '#3CC08C', 'ok-wash': '#14382B', 'warn': '#E0A030', 'warn-wash': '#3A2E10', 'alert': '#E5605F', 'alert-wash': '#3D1F20', 'kid': '#A48AFB', 'bg': '#12181D', 'bg-soft': '#1B2329' },
};
export const MARK = [
  { d: 'M13 2.5 L22 10 V19.5 H11.5 L7 23.5 V19.5 H4 V10 Z', fill: 'accent', stroke: 'accent', strokeWidth: '2', strokeLinejoin: 'round' },
  { d: 'M8.6 12.8 L11.7 15.8 L17.4 10', fill: 'none', stroke: 'bg', strokeWidth: '2.4', strokeLinecap: 'round', strokeLinejoin: 'round' },
];
/* ui-tokens:end */
