#Requires -Version 7.6
# js_json.ps1 -- JSON in einen JS-Text schreiben (n8n-Ausdruck, Code-Node): ConvertTo-JsJson und ConvertTo-JsArray. Dot-sourct von build_helpers.ps1.
# Test: scripts/dev/js_json_escape_test.ps1

# ConvertTo-JsJson -- die eine Stelle, die JSON in einen JS-Text schreibt (n8n-Ausdruck, Code-Node, Skript-Quelle). Statt rohem
# ConvertTo-Json: -EscapeHandling EscapeHtml maskiert ' < > & als \u00xx, damit ein Wert den umgebenden JS-String nie beendet.
# EscapeHtml schreibt dazu das Anfuehrungszeichen als Escape U+0022; das geht zurueck auf \" (die Schreibweise der getrackten Workflows).
# Test: scripts/dev/js_json_escape_test.ps1.
function ConvertTo-JsJson {
    param([Parameter(Mandatory)][AllowNull()]$InputObject, [int]$Depth = 30)
    $j = ConvertTo-Json -InputObject $InputObject -Depth $Depth -Compress -EscapeHandling EscapeHtml
    # Nur das echte Escape: eine gerade Zahl Backslashes davor sind selbst escapte Backslashes, ein Wert mit dem Text u0022 bleibt unberuehrt.
    return [regex]::Replace($j, '(?<!\\)((?:\\\\)*)\\u0022', '$1\"')
}

# ConvertTo-JsArray -- Liste als JS-Array-Literal, auch leer und mit genau einem Element ein Array.
function ConvertTo-JsArray {
    param([AllowNull()]$Items)
    return (ConvertTo-JsJson -InputObject @($Items))
}
