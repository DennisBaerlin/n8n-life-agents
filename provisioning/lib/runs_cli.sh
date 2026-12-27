# runs_cli.sh — `lifeagents runs`: Läufe des Dienstes kern ansehen (agent.fn_run_overview, nur lesend).
# Gesourct von lifeagents.tpl nach common.sh und pkg_lifecycle.sh.

_runs_usage() {
  cat >&2 <<'EOF'
Usage: lifeagents runs [-n 50]               letzte Läufe (-n: 1 bis 200, sonst 20)
       lifeagents runs --errors [-n 50]      nur gescheiterte
       lifeagents runs <kennung>             ein Lauf mit Schritten, ohne Inhalte
       lifeagents runs <kennung> --content   dazu Texte, soweit noch da
  --json   Ausgabe für Skripte
EOF
}

# shellcheck disable=SC2016  # $n ist eine jq-Variable
_RUNS_JQ='def pad($n): . + (" " * ([$n - length, 0] | max));
  def dauer: if . == null then "-" else "\(. / 100 | round / 10) s" end;
  def zustand: {running: "läuft", waiting: "wartet", done: "fertig", failed: "gescheitert", expired: "abgelaufen"}[.] // .;
  def zeile: "\(.run_id)  \(.started_at[0:16] | sub("T"; " "))  \(.kind | pad(5))  \(.name | pad(28))  \(.state | zustand | pad(11))  \(.ms | dauer | pad(9))  \(.error_code // "")";
  def kopf: "\("Kennung" | pad(36))  \("Beginn" | pad(16))  Art    \("Name" | pad(28))  Stand        Dauer      Fehler";
  def text: if type == "string" then . elif . == null then "" else tojson end;'

runs_cli() {
  local id='' errors=false limit=20 content=false json=0 p res
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --errors)  errors=true ;;
      --content) content=true ;;
      --json)    json=1 ;;
      -n)        [ "$#" -ge 2 ] || die "-n braucht eine Zahl."; limit="$2"; shift ;;
      help|-h|--help) _runs_usage; return 0 ;;
      -*)        die "Unbekannte Option: $1 (Hilfe: lifeagents runs --help)" ;;
      *)         [[ "$1" =~ ^[0-9a-fA-F-]{36}$ ]] || die "Das ist keine Kennung eines Laufs (die Liste nennt sie: lifeagents runs)."; id="$1" ;;
    esac
    shift
  done
  { [[ "$limit" =~ ^[1-9][0-9]{0,2}$ ]] && [ "$limit" -le 200 ]; } || die "-n braucht eine Zahl von 1 bis 200."
  [ "$content" = false ] || [ -n "$id" ] || die "--content braucht die Kennung eines Laufs."
  _pkg_resolve_env
  p="$(jq -cn --arg id "$id" --argjson e "$errors" --argjson n "$limit" --argjson c "$content" \
    'if $id == "" then {limit: $n, errors: $e} else {run_id: $id, content: $c} end')"
  res="$(_pkg_psql_scalar "SELECT agent.fn_run_overview('${p}'::jsonb)")" || die "Läufe nicht lesbar."
  if [ "$json" -eq 1 ]; then printf '%s\n' "$res"; return 0; fi
  [ "$(jq -r .ok <<<"$res")" = true ] || die "Diesen Lauf gibt es nicht."
  # Steuerzeichen aus Nachrichten dürfen das Terminal nicht umstellen, auch nicht die aus einem Zeichen (U+0080 bis U+009F).
  jq -r "$_RUNS_JQ"'
    (if .run then (.run | zeile), (.run | select(.parent_run_id) | "Gehört zu \(.parent_run_id)"),
        (.run | select(.task) | "Auftrag: \(.task)"),
        (.steps[] | "\(.seq | tostring | pad(3))  \(.kind | pad(14))  \(.name // "" | pad(28))  \(if .ok == false then "gescheitert" elif .ok then "ok" else "-" end | pad(11))  \(.ms | dauer | pad(9))  \(.input_tokens // 0)/\(.output_tokens // 0) Token  \(.code // "")",
          (select(.content != null) | "     \(.content | text)")),
        (.run | select(.output) | "Antwort: \(.output)")
    elif .runs == [] then "Keine Läufe."
    else kopf, (.runs[] | zeile) end) | gsub("[\u0000-\u0008\u000b-\u001f\u007f-\u009f]"; "")' <<<"$res"
}
