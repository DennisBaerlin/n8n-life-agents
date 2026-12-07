# pkg_text.sh — Texte der Paket-Kataloge fuer den Host (pkg_text, pkg_display_name) und die Doku-Adresse ({docs_url}).
# Gesourct von common.sh (eigene Datei, damit common.sh unter seiner Groessen-Decke bleibt); nutzt dessen _pkg_dir.

# docs_base_url -> Basis-Adresse der Doku-Seiten (core.config general.docs_base_url im Core-Manifest, die eine Adresse;
#   core.fn_ui_texts liest denselben Wert aus der DB). Immer rc 0, ohne jq/Manifest leer.
docs_base_url() {
  command -v jq >/dev/null 2>&1 || return 0
  jq -r '.config.general.docs_base_url.value // empty' "$(_pkg_dir)/core/manifest.json" 2>/dev/null || true
}
# docs_url_fill — stdin -> stdout, setzt {docs_url} (Platzhalter fester Nutzertexte, die der Host ausserhalb der DB liest:
#   pkg_text und der /help-Katalog). Ohne Basis-Adresse bleibt der Text unveraendert.
docs_url_fill() {
  local base text; base="$(docs_base_url)"; text="$(cat; printf x)"; text="${text%x}"
  [ -n "$base" ] && text="${text//"{docs_url}"/"$base"}"
  printf '%s' "$text"
}
# pkg_text <pkg> <key-suffix> [<lang>] -> Text des Katalog-Keys <pkg>.<key-suffix> aus packages/<pkg>/locales/<lang>.json
#   (Default de = Sprache der Konsole/des Installers; fehlt der Key -> en -> leer). Die Dateien sind die Wahrheit (der
#   Seed spiegelt sie nach core.ui_texts); der Host liest sie direkt wie die Manifeste — auch ohne DB. {docs_url} ist
#   gefuellt (docs_url_fill). Immer rc 0.
pkg_text() {
  local pkg="$1" key="$1.$2" lang="${3:-de}" l f v
  command -v jq >/dev/null 2>&1 || return 0
  for l in "$lang" en; do
    f="$(_pkg_dir)/$pkg/locales/$l.json"
    [ -r "$f" ] || continue
    v="$(jq -r --arg k "$key" '.[$k] // empty' "$f" 2>/dev/null || true)"
    [ -n "$v" ] && { printf '%s' "$v" | docs_url_fill; return 0; }
  done
  return 0
}
# pkg_display_name <pkg> [<lang>] -> Anzeigename (<pkg>.package.name), Fallback die Paket-id. Immer rc 0.
pkg_display_name() {
  local n; n="$(pkg_text "$1" package.name "${2:-de}")"
  printf '%s' "${n:-$1}"
}
