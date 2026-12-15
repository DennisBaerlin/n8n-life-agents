#Requires -Version 7.6
# Test fuer scripts/dev/lead_handover_guard.ps1: Ein Session-Start, der die neue Session zur Leitung macht, wird abgelehnt; Briefs,
# die die Leitung nur erwaehnen, bleiben frei. Ein Start mit eigenem Brief ohne Modell wird abgelehnt. Dazu die Sperre "ein Sprint
# zur Zeit" (scripts/lib/sprint_end_order.ps1) mit erfundenem Stand. Ruft das echte Hook-Skript mit erfundenen Hook-Eingaben.
# Usage: .\scripts\dev\lead_handover_guard_test.ps1   Exit-Code = Anzahl fehlgeschlagener Faelle.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$hook = Join-Path $PSScriptRoot 'lead_handover_guard.ps1'
. (Join-Path $PSScriptRoot '..\lib\native_process.ps1')   # Invoke-NativeStdinBytes
. (Join-Path $PSScriptRoot '..\lib\hook_runner.ps1')      # Invoke-InOemConsole
. (Join-Path $PSScriptRoot '..\lib\git_sandbox.ps1')      # Clear-GitEnvironment, Initialize-GitSandbox
$fails = 0
# Die Faelle zu den uebrigen Sperren nennen ein Modell, damit die Modell-Sperre ihr Urteil nicht verdeckt.
function ConvertTo-Event([hashtable]$ToolInput, [switch]$NoModel) {
    if (-not $NoModel -and $ToolInput.Count -and -not $ToolInput.ContainsKey('model')) { $ToolInput = $ToolInput + @{ model = 'sonnet' } }
    return @{ tool_name = 'mcp__ccd_session__start_session'; tool_input = $ToolInput } | ConvertTo-Json -Compress -Depth 4
}
function Invoke-Guard([hashtable]$ToolInput, [switch]$NoModel) {
    # Als Unter-Session: die Leitungs-Erkennung (echte Anmeldung .claude/sprint/lead.json) darf diese Faelle nicht beeinflussen.
    return [string](& $hook -Json (ConvertTo-Event $ToolInput -NoModel:$NoModel) -LeadId 'local_1ead' -SelfId 'local_unter')
}
function Check([string]$Name, [hashtable]$ToolInput, [bool]$Deny, [switch]$NoModel, [string]$Must = '') {
    $out = Invoke-Guard $ToolInput -NoModel:$NoModel
    $denied = $out -match '"permissionDecision":"deny"'
    if ($denied -eq $Deny -and (-not $Must -or $out -match $Must)) { Write-Host "  PASS $Name" -ForegroundColor Green } else { Write-Host "  FAIL $Name ($out)" -ForegroundColor Red; $script:fails++ }
}
Check 'Skill /leitung im Auftrag' @{ prompt = '/leitung - Sprint S7 uebernehmen'; title = 'Sprint S7' } $true
Check 'Skill /sprint-lead im Auftrag' @{ prompt = '/sprint-lead - Sprint S7 uebernehmen'; title = 'Sprint S7' } $true
Check 'du bist die Leitung' @{ prompt = 'Lies den Stand. Du bist die Leitung.'; title = 'S7' } $true
Check 'Titel [Leitung]' @{ prompt = 'Stand lesen'; title = '[Leitung] Sprint S7' } $true
Check 'Titel Leitung S7' @{ prompt = 'Stand lesen'; title = 'Leitung S7' } $true
Check 'Leitung fuer Sprint S7' @{ prompt = 'Uebernimm die Leitung fuer Sprint S7.'; title = 'x' } $true
Check 'Leitung für Sprint S7 (Umlaut)' @{ prompt = 'Uebernimm die Leitung für Sprint S7.'; title = 'x' } $true
Check 'im background: du leitest' @{ prompt = 'weiter'; background = 'Du leitest ab jetzt den Sprint.'; title = 'x' } $true
Check 'Bericht an die Leitung bleibt frei' @{ prompt = 'Baue W2. Bericht an die Leitung, kein Push.'; title = 'PowerShell 7 W2' } $false
Check 'Fragen ueber die Leitung bleiben frei' @{ prompt = 'Fragen an den Owner gehen ueber die Leitung.'; title = 'S7 Downloads' } $false
Check 'Pfad leitung-stand.md bleibt frei' @{ prompt = 'Lies .claude/plans/leitung-stand.md'; title = 'Prozess-Session' } $false
Check 'Skill /leitung-Abschnitt als Verweis bleibt frei' @{ prompt = 'Skill `/sprint-package`, Fragen ueber die Leitung (Skill sprint-lead Abschnitt 2).'; title = 'S7 Test' } $false
Check 'leere Eingabe: still' @{ } $false

# Der echte Weg: UTF-8-Bytes auf stdin, Konsole in der OEM-Codepage. Roh gelesen kaeme der Umlaut verstuemmelt an, die Sperre liesse durch.
$viaStdin = Invoke-InOemConsole {
    Invoke-NativeStdinBytes -FilePath pwsh -ArgumentList @('-NoProfile', '-File', $hook, '-LeadId', 'local_1ead', '-SelfId', 'local_unter') `
        -InputText (ConvertTo-Event @{ prompt = "Uebernimm die Leitung f$([char]0x00FC)r Sprint S7."; title = 'x' }) -CaptureOutput
}
if (($viaStdin.Output -join "`n") -match 'LEITUNGS-UEBERGABE-SPERRE') { Write-Host '  PASS Umlaut ueber stdin: Uebergabe-Sperre greift' -ForegroundColor Green }
else { Write-Host "  FAIL Umlaut ueber stdin: Uebergabe-Sperre greift ($($viaStdin.Output -join ' '))" -ForegroundColor Red; $fails++ }

Write-Host 'Kein Start mit eigenem Brief ohne Modell:'
$msg = 'MODELL-SPERRE.*Sonnet ist Standard.*Opus nur'
Check 'Brief ohne model: gesperrt, nennt Standard und Ausnahme' @{ prompt = 'Baue K5.'; title = 'K5' } $true -NoModel -Must $msg
Check 'model leer: gesperrt' @{ prompt = 'Baue K5.'; title = 'K5'; model = '' } $true -Must $msg
Check 'context fresh ausdruecklich, ohne model: gesperrt' @{ prompt = 'x'; title = 'x'; context = 'fresh' } $true -NoModel -Must $msg
Check 'Vorschlags-Karte mit Brief ohne model: gesperrt' @{ prompt = 'x'; title = 'x'; initiation = 'own_initiative' } $true -NoModel -Must $msg
Check 'Brief nachgereicht zur Karte, ohne model: gesperrt' @{ prompt = 'x'; proposal_id = 'task_beispiel' } $true -NoModel -Must $msg
Check 'Brief mit model: frei' @{ prompt = 'Baue K5.'; title = 'K5'; model = 'claude-opus-5-5' } $false
Check 'Karte nur starten (proposal_id ohne Brief): frei' @{ proposal_id = 'task_beispiel' } $false -NoModel
Check 'Angebot nur mit Titel: frei' @{ initiation = 'offer'; title = 'x' } $false -NoModel
Check 'fork: dort gibt es kein model, frei' @{ prompt = 'x'; title = 'x'; context = 'fork' } $false -NoModel
Check 'Cloud-Start: dort gilt model nicht, frei' @{ prompt = 'x'; title = 'x'; target = 'cloud' } $false -NoModel

# Ein Sprint zur Zeit (nur die Leitung): Massstab ist die Zeile "Sprint:" eines erfundenen Stands.
Write-Host 'Ein Sprint zur Zeit:'
$tmp = Join-Path ([IO.Path]::GetTempPath()) ('lhg_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $tmp | Out-Null
$stand = Join-Path $tmp 'stand.md'
[IO.File]::WriteAllText($stand, "# Stand`nSprint: S10`nSprint-Start: 2026-12-04 11:56`nVorgänger: a, b`nÜbergabe: 2026-12-04 11:56`n", [Text.UTF8Encoding]::new($false))
$noSprint = Join-Path $tmp 'leer.md'; [IO.File]::WriteAllText($noSprint, "# Stand ohne Zeile`n")
function Invoke-Lead([hashtable]$ToolInput, [string]$Stand = $stand, [string]$Self = 'local_1ead', [string]$Since = '2026-12-04 11:58') {
    return [string](& $hook -Json (ConvertTo-Event $ToolInput) -LeadId 'local_1ead' -SelfId $Self -StandFile $Stand -LeadSince $Since)
}
function CheckLead([string]$Name, [string]$Out, [bool]$Deny, [string]$Must = '') {
    $denied = $Out -match '"permissionDecision":"deny"'
    $ok = ($denied -eq $Deny) -and (-not $Must -or $Out -match $Must)
    if ($ok) { Write-Host "  PASS $Name" -ForegroundColor Green } else { Write-Host "  FAIL $Name ($Out)" -ForegroundColor Red; $script:fails++ }
}
CheckLead 'Titel s11- bei Sprint S10: gesperrt, nennt Abfolge und naechsten Schritt' (Invoke-Lead @{ prompt = 'Baue K5.'; title = 's11-k5' }) $true 'EIN-SPRINT-SPERRE.*S11.*S10.*Release.*frische Leitung'
CheckLead 'Name S11 bei Sprint S10: gesperrt' (Invoke-Lead @{ prompt = 'x'; title = 'App'; name = 'S11 App' }) $true 'S11'
CheckLead 'Brief-Kopf "# Brief: s11-texte" im Auftrag: gesperrt' (Invoke-Lead @{ prompt = "# Brief: s11-texte`n`nLade zuerst"; title = 'Texte' }) $true 'S11'
CheckLead 'Titel S9 (vorbei) bei Sprint S10: gesperrt, nennt den laufenden Sprint' (Invoke-Lead @{ prompt = 'x'; title = 'S9 Rest' }) $true 'vorbei.*S10'
CheckLead 'Titel s10- bei Sprint S10: frei' (Invoke-Lead @{ prompt = 'Die sieben S11-Sessions sind angehalten.'; title = 's10-abfolge' }) $false
CheckLead 'Fliesstext nennt S11, Titel ohne Sprint: frei' (Invoke-Lead @{ prompt = 'Pakete S11 nicht anfassen.'; title = 'Doku' }) $false
CheckLead 'Kuerzel ps9 ist kein Sprint-Name: frei' (Invoke-Lead @{ prompt = 'x'; title = 'ps9' }) $false
CheckLead 'Unter-Session (nicht Leitung) startet s11-: nicht von dieser Sperre betroffen' (Invoke-Lead @{ prompt = 'x'; title = 's11-x' } $stand 'local_andere') $false
CheckLead 'Stand ohne Zeile Sprint: fail-closed fuer die Leitung' (Invoke-Lead @{ prompt = 'x'; title = 's10-x' } $noSprint) $true "keine lesbare Zeile 'Sprint"
CheckLead 'Stand fehlt: fail-closed fuer die Leitung' (Invoke-Lead @{ prompt = 'x'; title = 's10-x' } (Join-Path $tmp 'fehlt.md')) $true 'EIN-SPRINT-SPERRE'
CheckLead 'Alte Leitung im Uebergabe-Fenster (angemeldet vor Uebergabe:): jeder Start gesperrt' (Invoke-Lead @{ prompt = 'x'; title = 's10-x' } $stand 'local_1ead' '2026-12-01 09:00') $true 'Übergabe läuft|\\u00dcbergabe l\\u00e4uft'
CheckLead 'Leitung, passender Sprint, ohne model: Modell-Sperre' ([string](& $hook -Json (ConvertTo-Event @{ prompt = 'x'; title = 's10-x' } -NoModel) -LeadId 'local_1ead' -SelfId 'local_1ead' -StandFile $stand -LeadSince '2026-12-04 11:58')) $true 'MODELL-SPERRE'
CheckLead 'Leitung, falscher Sprint, ohne model: zuerst die Sprint-Sperre' ([string](& $hook -Json (ConvertTo-Event @{ prompt = 'x'; title = 's11-k5' } -NoModel) -LeadId 'local_1ead' -SelfId 'local_1ead' -StandFile $stand -LeadSince '2026-12-04 11:58')) $true 'EIN-SPRINT-SPERRE'
$o = Invoke-Lead @{ prompt = 'x'; title = 's11-k5' }
CheckLead 'Ausgabe ist ASCII (Umlaute als Escape)' ($(if ($o.ToCharArray() | Where-Object { [int]$_ -gt 127 }) { 'nicht ascii' } else { $o })) $true
Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue

# Die echte Leitungs-Erkennung: Anmeldung .claude/sprint/lead.json eines Wegwerf-Repos (Kennung, seit in UTC), Stand in Ortszeit.
Write-Host 'Leitung aus der Anmeldung:'
Clear-GitEnvironment
$box = Join-Path ([IO.Path]::GetTempPath()) ('lhg_box_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
try {
    $repo = (git -C $PSScriptRoot rev-parse --show-toplevel).Trim()
    New-Item -ItemType Directory -Force (Join-Path $box 'scripts\dev'), (Join-Path $box 'scripts\lib'), (Join-Path $box '.claude\sprint'), (Join-Path $box '.claude\plans') | Out-Null
    Initialize-GitSandbox $box
    Copy-Item $hook (Join-Path $box 'scripts\dev\')
    foreach ($l in 'lead_start_text', 'session_role', 'sprint_end_order', 'sprint_end') { Copy-Item (Join-Path $repo "scripts\lib\$l.ps1") (Join-Path $box 'scripts\lib\') }
    [IO.File]::WriteAllText((Join-Path $box '.claude\plans\leitung-stand.md'), "# Stand`nSprint: S10`nSprint-Start: 2026-12-04 11:56`nVorgänger: a, b`nÜbergabe: 2026-12-04 11:56`n", [Text.UTF8Encoding]::new($false))
    $boxHook = Join-Path $box 'scripts\dev\lead_handover_guard.ps1'
    $setLead = { param($local) $utc = [datetime]::ParseExact($local, 'yyyy-MM-dd HH:mm', [cultureinfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeLocal).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
        [IO.File]::WriteAllText((Join-Path $box '.claude\sprint\lead.json'), "{ `"id`": `"local_1ead`", `"sprint`": `"s10`", `"since`": `"$utc`" }") }
    $run = { param($ti, $self) [string](& $boxHook -Json (ConvertTo-Event $ti) -SelfId $self) }
    & $setLead '2026-12-04 11:57'
    CheckLead 'angemeldete Leitung, Titel s11-: gesperrt' (& $run @{ prompt = 'x'; title = 's11-k5' } 'local_1ead') $true 'EIN-SPRINT-SPERRE'
    CheckLead 'angemeldete Leitung, Titel s10-, nach der Uebergabe angemeldet: frei' (& $run @{ prompt = 'x'; title = 's10-x' } 'local_1ead') $false
    CheckLead 'andere Session, Titel s11-: frei' (& $run @{ prompt = 'x'; title = 's11-k5' } 'local_andere') $false
    & $setLead '2026-12-04 11:55'
    CheckLead 'vor der Uebergabe angemeldet (seit in UTC, Stand in Ortszeit): Uebergabe-Fenster' (& $run @{ prompt = 'x'; title = 's10-x' } 'local_1ead') $true 'Übergabe läuft|\\u00dcbergabe l\\u00e4uft'
    Remove-Item (Join-Path $box '.claude\sprint\lead.json') -Force
    [IO.File]::WriteAllText((Join-Path $box '.claude\lead_session.txt'), "local_1ead`n")
    CheckLead 'nur alte Leitungs-Datei: keine Leitung, frei' (& $run @{ prompt = 'x'; title = 's11-k5' } 'local_1ead') $false
} finally { Remove-Item -LiteralPath $box -Recurse -Force -ErrorAction SilentlyContinue }
Write-Host ''
if ($fails) { Write-Host "$fails Fall/Faelle rot." -ForegroundColor Red } else { Write-Host 'Alle Faelle gruen.' -ForegroundColor Green }
exit $fails
