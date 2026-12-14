#Requires -Version 7.6
# session_role_test.ps1 -- Selbsttest von scripts/lib/session_role.ps1 (Get-SessionRole): Rolle aus Anmeldung (lead.json) und
# alter Leitungs-Datei, Register (Eintrag "laeuft") und alter Liste, Operator-Datei; im Uebergang gilt die strengere Lesart:
# verschiedene Leitungen = keine, Arbeits-Session schlaegt Leitung, Unlesbares ergibt keinen Wurf und keine Freigabe.
# Geschrieben wird mit den Funktionen von scripts/lib/sprint_start.ps1: Liest session_role.ps1 eine andere Ablage als die,
# in die Anmeldung und Register schreiben, wird dieser Test rot.
# Gegenprobe: dieselben Faelle gegen eine absichtlich kaputte Fassung (immer "other") muessen scheitern.
# Aufruf: .\scripts\dev\session_role_test.ps1     Exit-Code = Anzahl fehlgeschlagener Pruefungen. Kein Netz, kein Docker.
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$ErrorActionPreference = 'Stop'
$Repo = (git -C $PSScriptRoot rev-parse --show-toplevel).Trim()
. (Join-Path $Repo 'scripts/lib/sprint_start.ps1')
. (Join-Path $Repo 'scripts/lib/session_role.ps1')
$u8 = New-Object System.Text.UTF8Encoding($false)
$failed = 0
function Check([string]$Name, [bool]$Ok, $Detail = '') {
    if ($Ok) { Write-Host "  PASS $Name" } else { Write-Host "  FAIL $Name $Detail" -ForegroundColor Red; $script:failed++ }
}

$lead = 'local_1ead0000-0000-4000-8000-000000000001'
$work = 'local_a0a0a0a0-0000-4000-8000-000000000002'
$idle = 'local_b0b0b0b0-0000-4000-8000-000000000003'
$op = 'local_c0c0c0c0-0000-4000-8000-000000000004'
$old = 'local_d0d0d0d0-0000-4000-8000-000000000005'
$lead2 = 'local_e0e0e0e0-0000-4000-8000-000000000006'

# Faelle als Liste: dieselbe Liste laeuft gegen die echte und gegen die kaputte Fassung.
function Get-RoleFailures([scriptblock]$Role, [string]$Main) {
    $f = [System.Collections.Generic.List[string]]::new()
    $sd = Get-SprintDir $Main
    $cl = Join-Path $Main '.claude'
    $oldLead = Join-Path $cl 'lead_session.txt'; $oldList = Join-Path $cl 'sub_sessions.txt'
    # Erwartung: Rolle, Leitung (Lead), Anspruch (LeadClaim), Lesefehler (LeadError), Grund (Reason).
    $exp = {
        param($name, $id, $want, $wantLead = '-', $claim = $null, [switch]$LeadErr, [switch]$WithReason)
        $r = & $Role $Main $id
        if (-not $r -or $r.Role -cne $want) { $f.Add("$name (Rolle $want erwartet, ist $($r.Role))"); return }
        if ($wantLead -ne '-' -and "$($r.Lead)" -cne "$wantLead") { $f.Add("$name (Lead '$wantLead' erwartet, ist '$($r.Lead)')") }
        if ($null -ne $claim -and [bool]$r.LeadClaim -ne $claim) { $f.Add("$name (LeadClaim $claim erwartet)") }
        if ([bool]$r.LeadError -ne [bool]$LeadErr) { $f.Add("$name (LeadError $([bool]$LeadErr) erwartet: '$($r.LeadError)')") }
        if ($WithReason -and -not $r.Reason) { $f.Add("$name (Grund fehlt)") }
    }
    $reset = { Remove-Item -Recurse -Force $cl, (Join-Path $Main '.local') -ErrorAction SilentlyContinue; New-Item -ItemType Directory -Force $cl | Out-Null }

    & $reset
    & $exp '(5) in keiner Quelle: other' $idle 'other' '' $false
    & $exp 'ohne Kennung: other' '' 'other' ''

    # (1) Leitung nur ueber die alte Datei (der Fall in S12).
    [System.IO.File]::WriteAllText($oldLead, "$lead`nno-starts`n", $u8)
    & $exp '(1) alte Datei sagt Leitung, neue leer: lead' $lead 'lead' $lead $true
    & $exp '(1) andere Kennung: other, Leitung bekannt' $idle 'other' $lead $false

    # Gleiche Kennung in beiden: lead.
    $null = Register-SprintLead -MainRoot $Main -Id $lead -Sprint 's12'
    & $exp 'beide Quellen gleich: lead' $lead 'lead' $lead $true

    # (3) Widerspruch: keine Leitung, beide tragen den Anspruch.
    [System.IO.File]::WriteAllText($oldLead, "$lead2`n", $u8)
    & $exp '(3) verschiedene Kennungen: neue ist nicht Leitung' $lead 'other' '' $true -WithReason
    & $exp '(3) verschiedene Kennungen: alte ist nicht Leitung' $lead2 'other' '' $true -WithReason

    # (2) Leitung nur ueber die Anmeldung.
    Remove-Item -LiteralPath $oldLead -Force
    & $exp '(2) neue Quelle sagt Leitung, alte leer: lead' $lead 'lead' $lead $true

    # Arbeits-Sessions: Register (neu) und Liste (alt), beide zaehlen.
    Write-SprintRegister $Main ([pscustomobject]@{ sprint = 's12'; pakete = @(
            [pscustomobject]@{ paket = 'g1a'; state = 'laeuft'; session = $work; branch = 'feat/x' },
            [pscustomobject]@{ paket = 'g1b'; state = 'belegt'; session = $null },
            [pscustomobject]@{ paket = 'g1c'; state = 'fertig'; session = $idle }) })
    & $exp 'Register laeuft: work' $work 'work' $lead $false
    & $exp 'Register fertig: other' $idle 'other'
    Write-SprintRegister $Main ([pscustomobject]@{ sprint = 's11'; pakete = @([pscustomobject]@{ paket = 'alt'; state = 'laeuft'; session = $old }) })
    & $exp 'laeuft in frueherem Sprint: work' $old 'work'
    [System.IO.File]::WriteAllText($oldList, "$idle`n", $u8)
    & $exp 'nur alte Liste: work' $idle 'work'
    [System.IO.File]::WriteAllText($oldList, "$lead`n", $u8)
    & $exp 'Leitung zugleich als Arbeits-Session gefuehrt: work (strenger), Anspruch bleibt' $lead 'work' $lead $true
    Remove-Item -LiteralPath $oldList -Force

    $opFile = Join-Path $Main '.local\proxmox_operator_session.txt'
    New-Item -ItemType Directory -Force (Split-Path $opFile) | Out-Null
    [System.IO.File]::WriteAllText($opFile, "$op`n", $u8)
    & $exp 'Operator-Datei: operator' $op 'operator'

    # (4) Unlesbar: kein Wurf, keine Freigabe.
    $s12 = Get-SprintRegisterPath $Main 's12'; $keep = [System.IO.File]::ReadAllText($s12, $u8)
    [System.IO.File]::WriteAllText($s12, '{ kaputt', $u8)
    & $exp '(4) kaputtes Register, Leitung bleibt lead' $lead 'lead' $lead
    & $exp '(4) kaputtes Register, nicht in der alten Liste: other mit Grund' $work 'other' -WithReason
    [System.IO.File]::WriteAllText($oldList, "$work`n", $u8)
    & $exp '(4) kaputtes Register, alte Liste nennt die Kennung: work angenommen' $work 'work'
    Remove-Item -LiteralPath $oldList -Force
    & $exp '(4) kaputtes Register, anderes Register lesbar: work' $old 'work'
    [System.IO.File]::WriteAllText($s12, $keep, $u8)
    Remove-Item -LiteralPath (Get-SprintRegisterPath $Main 's11') -Force

    [System.IO.File]::WriteAllText((Join-Path $sd 'lead.json'), '{ "id": ', $u8)
    & $exp '(4) kaputte Anmeldung: other, keine Leitung' $lead 'other' '' -LeadErr -WithReason
    [System.IO.File]::WriteAllText($oldLead, "$lead`n", $u8)
    & $exp '(4) kaputte Anmeldung, alte Datei nennt sie: trotzdem keine Leitung' $lead 'other' '' $true -LeadErr
    & $exp '(4) kaputte Anmeldung, Register lesbar: work' $work 'work' '' -LeadErr
    Remove-Item -LiteralPath (Join-Path $sd 'lead.json') -Force
    Remove-Item -LiteralPath $oldLead -Force; New-Item -ItemType Directory -Path $oldLead | Out-Null
    & $exp '(4) alte Leitungs-Datei ist ein Ordner: keine Leitung' $lead 'other' '' -LeadErr
    Remove-Item -LiteralPath $oldLead -Recurse -Force
    New-Item -ItemType Directory -Path $oldList | Out-Null
    & $exp '(4) alte Liste ist ein Ordner, Register lesbar: work' $work 'work'
    & $exp '(4) alte Liste ist ein Ordner, sonst: other mit Grund' $idle 'other' -WithReason
    Remove-Item -LiteralPath $oldList -Recurse -Force
    return @($f)
}

$main = Join-Path ([System.IO.Path]::GetTempPath()) ('session_role_' + [guid]::NewGuid().ToString('N').Substring(0, 12))
try {
    New-Item -ItemType Directory -Force $main | Out-Null
    $real = { param($m, $id) Get-SessionRole -MainRoot $m -SessionId $id }
    $bad = @(Get-RoleFailures $real $main)
    Check 'alle Faelle gegen session_role.ps1' (-not $bad.Count) ($bad -join '; ')

    $threw = $false
    try { $null = Get-SessionRole -MainRoot (Join-Path $main 'gibt-es-nicht') -SessionId $lead } catch { $threw = $true }
    Check 'fehlender Haupt-Checkout wirft nicht' (-not $threw)

    $broken = { param($m, $id) [pscustomobject]@{ Role = 'other'; Lead = $null; LeadIds = @(); LeadClaim = $false; LeadError = ''; Reason = '' } }
    Check 'Gegenprobe: kaputte Fassung faellt durch' (@(Get-RoleFailures $broken $main).Count -gt 0)
} finally {
    Remove-Item -Recurse -Force $main -ErrorAction SilentlyContinue
}

# Leser: Diese Sperren fragen die Rolle hier ab und lesen keine Quelle selbst (eine Quelle, eine Lesart; die alten Dateien
# fallen spaeter, ein vergessener Leser schaltete sich dann still ab).
$readers = '.claude/hooks/enforce_sub_session_questions.ps1', '.claude/hooks/enforce_wait_bound.ps1', '.claude/hooks/sub_session_stamp_gate.ps1',
    '.claude/hooks/sprint_end_guard.ps1', 'scripts/lib/rule_guards.ps1', 'scripts/dev/answer_guard.ps1', 'scripts/dev/release_ready.ps1',
    'scripts/dev/hook_replay.ps1'
$ownRead = "Join-Path[^\r\n]*'[^'\r\n]*(lead_session\.txt|sub_sessions\.txt|lead\.json)'"
foreach ($r in $readers) {
    $t = [System.IO.File]::ReadAllText((Join-Path $Repo $r), $u8)
    Check "Leser $r fragt Get-SessionRole" ($t -match 'Get-SessionRole')
    Check "Leser $r liest keine Quelle selbst" ($t -notmatch $ownRead)
}
Check 'Gegenprobe: das Muster trifft einen eigenen Leser' ("`$f = Join-Path `$d 'sub_sessions.txt'" -match $ownRead)
exit ([Math]::Min($failed, 255))
