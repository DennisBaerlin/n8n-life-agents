#Requires -Version 7.6
# Test von .claude/hooks/sprint_end_guard.ps1 (Sperre an den Uebergabe-Handlungen der Leitung) und der Handlungs-Erkennung in
# scripts/lib/sprint_end.ps1: Der echte Waechter laeuft mit erfundenen Hook-Eingaben und erfundenen Pruefdaten (Clixml); Lesen bleibt
# frei, jeder Schreibweg ist gesperrt, solange ein Schritt offen ist; eine andere Session wird nie gesperrt. Kein Docker, kein Netz.
# Usage: .\scripts\dev\sprint_end_guard_test.ps1    Exit-Code = Anzahl Fehler.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$repo = (git -C $PSScriptRoot rev-parse --show-toplevel).Trim()
. (Join-Path $repo 'scripts\lib\sprint_end.ps1')
$hook = Join-Path $repo '.claude\hooks\sprint_end_guard.ps1'
$failed = 0
function Assert-That($name, [bool]$ok, $detail = '') {
    if ($ok) { Write-Host "  [PASS] $name" } else { Write-Host "  [FAIL] $name $detail" -ForegroundColor Red; $script:failed++ }
}
function T([string]$s) { [datetime]::ParseExact($s, 'yyyy-MM-dd HH:mm', [cultureinfo]::InvariantCulture) }
$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('seg_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $tmp | Out-Null

function New-Session($id, $title, $spawned, $arch, $wt = '', $branch = '', $created = '2026-12-05 10:01') {
    [pscustomobject]@{ Id = $id; Title = $title; SpawnedFrom = $spawned; Archived = $arch; Worktree = $wt; Branch = $branch; Created = (T $created); Cli = '' }
}
$oldStand = "Sprint: S7`nSprint-Start: 2026-12-01 22:21`nSprint-Ende: 2026-12-05 10:00`nVorgänger: a, b`nNachschau fällig: 2026-12-05 12:00 (Release v0.53.0)`n"
$journal = "- 2026-12-05 12:30 Erledigt: Nachschau v0.53.0`n- 2026-12-05 10:05 Erledigt: Prozess-Session S7 local_c0de`n"
$base = @{
    StandText = $oldStand; JournalText = $journal; ArchStandText = ''; ArchJournalText = ''; ArchiveTime = $null
    Tags = @([pscustomobject]@{ Name = 'v0.53.0'; Time = (T '2026-12-04 12:00') }); Now = (T '2026-12-06 09:00'); LeadId = 'local_1ead'; SelfId = 'local_1ead'
    Sessions = @((New-Session 'local_1ead' 'L' '' $false), (New-Session 'local_c0de' 'P' 'local_1ead' $true)); Worktrees = @(); Local = @(); Remote = @()
    Docker = [pscustomobject]@{ Available = $true; StoppedOwn = @(); OrphanVolumes = 0; StaleImages = @(); WorktreeOrphans = @() }
    BefundErledigt = 0; MemoryFiles = @(); MemoryIndex = ''; FinishedIds = @(); ProcessUnmerged = $false; Excused = @(); LiveVersion = 'v0.53.0'
}
$post = $base.Clone()
$post.StandText = "Sprint: S8`nSprint-Start: 2026-12-05 11:00`nVorgänger: a, b`nÜbergabe: 2026-12-05 11:05`n"
$post.ArchStandText = $oldStand; $post.ArchJournalText = $journal; $post.ArchiveTime = (T '2026-12-05 10:50'); $post.JournalText = ''
$openWt = $base.Clone(); $openWt.Worktrees = @([pscustomobject]@{ Path = 'C:/r/.claude/worktrees/w1'; Branch = 'feat/w1' })

function Save-Data($data, [string]$name) {
    $xml = Join-Path $tmp "$name.xml"; $ps = Join-Path $tmp "$name.ps1"
    Export-Clixml -InputObject $data -LiteralPath $xml -Depth 6
    [System.IO.File]::WriteAllText($ps, "Import-Clixml -LiteralPath '$xml'")
    $ps
}
$dOk = Save-Data $base 'ok'; $dWt = Save-Data $openWt 'wt'; $dPost = Save-Data $post 'post'
$postNoMem = $post.Clone(); $postNoMem.MemoryFiles = @(); $dPostNoMem = Save-Data $postNoMem 'postnomem'
$postMem = $post.Clone(); $postMem.MemoryFiles = @([pscustomobject]@{ Name = 'sprint-s7-end-handover.md'; Time = (T '2026-12-05 11:10') }); $postMem.MemoryIndex = 'sprint-s7-end-handover.md'
$dPostMem = Save-Data $postMem 'postmem'
$bad = Join-Path $tmp 'bad.ps1'; [System.IO.File]::WriteAllText($bad, "throw 'Quelle kaputt'")

function Invoke-Guard($Tool, $ToolInput, [string]$Data, [string]$Self = 'local_1ead', [string]$Lead = 'local_1ead') {
    $json = @{ tool_name = $Tool; tool_input = $ToolInput } | ConvertTo-Json -Compress -Depth 5
    $out = & pwsh -NoProfile -ExecutionPolicy Bypass -File $hook -HookInput $json -LeadId $Lead -SelfId $Self -DataScript $Data -MainRoot $repo
    [string]($out -join '')
}
function Denied([string]$o) { $o -match '"permissionDecision":"deny"' }

Write-Host 'Erkennung der Handlung (nur Schreibwege):'
$cases = @(
    @('Move-Item .claude\plans\leitung-stand.md .local\leitung-stand-archiv\2026-12-05.md', 'archiv'),
    @('mv .claude/plans/leitung-journal.md .local/leitung-stand-archiv/x-journal.md', 'archiv'),
    @('git mv a .local/leitung-stand-archiv/a', 'archiv'),
    @('Copy-Item stand.md ".local\leitung-stand-archiv\stand.md"', 'archiv'),
    @('"x" | Set-Content .local/leitung-stand-archiv/n.md', 'archiv'),
    @('"x" | Out-File -FilePath .local/leitung-stand-archiv/n.md', 'archiv'),
    @('echo hallo > .local/leitung-stand-archiv/n.md', 'archiv'),
    @('[IO.File]::WriteAllText(".local/leitung-stand-archiv/n.md", "x")', 'archiv'),
    @('Get-Content .local/leitung-stand-archiv/2026-12-01-s6.md', ''),
    @('cat .local/leitung-stand-archiv/2026-12-01-s6.md | Select-String Prozess', ''),
    @('Get-ChildItem .local/leitung-stand-archiv', ''),
    @("Select-String -Path x.md -Pattern 'mv' -SimpleMatch leitung-stand-archiv", ''),
    @('ls .local/leitung-stand-archiv; git status', ''),
    @('Set-Content note.txt hallo', ''),
    @('Set-Content C:\m\p\memory\sprint-s7-end-handover.md "x"', 'memory'),
    @('Remove-Item .claude\lead_session.txt', 'uebergabe'),
    @('.\scripts\register_sub_session.ps1 -Handover', 'uebergabe'),
    @('.\scripts\register_sub_session.ps1 -Clear -All', ''),
    @('.\scripts\register_sub_session.ps1 -Clear -Id local_a1', ''),
    @('Get-Content .claude\lead_session.txt', '')
)
foreach ($c in $cases) { $got = Get-SprintEndShellAction $c[0]; Assert-That ("Shell: $($c[0].Substring(0, [Math]::Min(60, $c[0].Length))) -> '$($c[1])'") ($got -eq $c[1]) "(erhalten '$got')" }
Assert-That 'Datei-Werkzeug: Archiv-Pfad -> archiv' ((Get-SprintEndPathAction 'C:\r\.local\leitung-stand-archiv\x.md') -eq 'archiv')
Assert-That 'Datei-Werkzeug: Memory-Pfad -> memory' ((Get-SprintEndPathAction 'C:\m\p\memory\sprint-s8-end-handover-v2.md') -eq 'memory')
Assert-That 'Datei-Werkzeug: lead_session.txt -> uebergabe' ((Get-SprintEndPathAction 'C:\r\.claude\lead_session.txt') -eq 'uebergabe')
Assert-That 'Datei-Werkzeug: gewoehnlicher Pfad -> keine Handlung' ((Get-SprintEndPathAction 'C:\r\scripts\x.ps1') -eq '')
Assert-That 'Titel ohne [Leitung] auf sich -> uebergabe' ((Get-SprintEndHandoverAction 'mcp__ccd_session_mgmt__set_session_title' ([pscustomobject]@{ session_id = 'self'; title = 'Sprint S7 fertig' }) 'local_1ead') -eq 'uebergabe')
Assert-That 'Titel mit [Leitung] -> keine Handlung' ((Get-SprintEndHandoverAction 'mcp__ccd_session_mgmt__set_session_title' ([pscustomobject]@{ session_id = 'self'; title = '[Leitung] Sprint S8' }) 'local_1ead') -eq '')
Assert-That 'Titel einer anderen Session -> keine Handlung' ((Get-SprintEndHandoverAction 'mcp__ccd_session_mgmt__set_session_title' ([pscustomobject]@{ session_id = 'local_2'; title = 'x' }) 'local_1ead') -eq '')
Assert-That 'set_pinned false auf sich -> uebergabe, true -> keine' (((Get-SprintEndHandoverAction 'mcp__ccd_sidebar__set_pinned' ([pscustomobject]@{ session_id = 'local_1ead'; pinned = $false }) 'local_1ead') -eq 'uebergabe') -and ((Get-SprintEndHandoverAction 'mcp__ccd_sidebar__set_pinned' ([pscustomobject]@{ session_id = 'self'; pinned = $true }) 'local_1ead') -eq ''))
Assert-That 'clear_session und archive_session auf sich -> uebergabe, auf andere nicht' (((Get-SprintEndHandoverAction 'mcp__ccd_session_mgmt__clear_session' ([pscustomobject]@{ session_id = 'self' }) 'local_1ead') -eq 'uebergabe') -and ((Get-SprintEndHandoverAction 'mcp__ccd_session_mgmt__archive_session' ([pscustomobject]@{ session = 'self' }) 'local_1ead') -eq 'uebergabe') -and ((Get-SprintEndHandoverAction 'mcp__ccd_session_mgmt__archive_session' ([pscustomobject]@{ session_id = 'local_9' }) 'local_1ead') -eq ''))

Write-Host 'Waechter (echter Hook):'
$arch = @{ file_path = 'C:\r\.local\leitung-stand-archiv\2026-12-05.md'; content = 'x' }
$o = Invoke-Guard 'Write' $arch $dOk
Assert-That 'Archiv schreiben, Schritte 1-6 OK, Sprint-Ende erklaert: frei (kein Output)' ($o -eq '') "(Output: $o)"
$o = Invoke-Guard 'Write' $arch $dWt
Assert-That 'Archiv schreiben bei offenem Worktree: gesperrt, nennt Schritt 3 und den Befehl' ((Denied $o) -and $o -match 'Schritt 3' -and $o -match 'sprint_end_check\.ps1') "(Output: $o)"
$o = Invoke-Guard 'PowerShell' @{ command = 'Move-Item .claude\plans\leitung-stand.md .local\leitung-stand-archiv\x.md' } $dWt
Assert-That 'Archiv per Move-Item bei offenem Schritt: gesperrt' (Denied $o)
$o = Invoke-Guard 'PowerShell' @{ command = 'Get-Content .local\leitung-stand-archiv\2026-12-01-s6.md' } $dWt
Assert-That 'Archiv lesen: frei, auch bei offenem Schritt' ($o -eq '')
$o = Invoke-Guard 'Bash' @{ command = 'echo hallo > .local/leitung-stand-archiv/n.md' } $dWt
Assert-That 'Archiv per Umleitung (Bash): gesperrt' (Denied $o)
$o = Invoke-Guard 'Write' $arch $dWt 'local_andere' 'local_1ead'
Assert-That 'andere Session als die Leitung: nie gesperrt' ($o -eq '')
$o = Invoke-Guard 'Write' $arch $dWt 'local_1ead' 'local_andere'
Assert-That 'Leitung ist eine andere Session: nie gesperrt' ($o -eq '')
$mem = @{ file_path = 'C:\m\p\memory\sprint-s7-end-handover.md'; content = 'x' }
$o = Invoke-Guard 'Write' $mem $dOk
Assert-That 'Memory in Phase laeuft (Schritt 7 offen): gesperrt, erst nach Schritt 7' ((Denied $o) -and $o -match 'Schritt 7')
$o = Invoke-Guard 'Write' $mem $dPostNoMem
Assert-That 'Memory nach dem Archiv (Schritte 1-7 OK): frei' ($o -eq '') "(Output: $o)"
$title = @{ session_id = 'self'; title = 'Sprint S7 abgeschlossen' }
$o = Invoke-Guard 'mcp__ccd_session_mgmt__set_session_title' $title $dPostNoMem
Assert-That 'Titel ohne [Leitung] ohne Memory: gesperrt, nennt Schritt 8' ((Denied $o) -and $o -match 'Schritt 8')
$o = Invoke-Guard 'mcp__ccd_session_mgmt__set_session_title' $title $dPostMem
Assert-That 'Titel ohne [Leitung] mit allem OK: frei' ($o -eq '') "(Output: $o)"
$o = Invoke-Guard 'mcp__ccd_session_mgmt__set_session_title' @{ session_id = 'self'; title = '[Leitung] Sprint S8' } $dWt
Assert-That 'Titel mit [Leitung]: nie gesperrt' ($o -eq '')
$o = Invoke-Guard 'mcp__ccd_sidebar__set_pinned' @{ session_id = 'self'; pinned = $false } $dOk
Assert-That 'Abpinnen in Phase laeuft: gesperrt' (Denied $o)
$o = Invoke-Guard 'mcp__ccd_session_mgmt__clear_session' @{ session_id = 'self' } $dOk
Assert-That 'Sitzung leeren in Phase laeuft: gesperrt' (Denied $o)
$o = Invoke-Guard 'PowerShell' @{ command = '.\scripts\register_sub_session.ps1 -Handover' } $dOk
Assert-That '-Handover in Phase laeuft: gesperrt' (Denied $o)
$o = Invoke-Guard 'PowerShell' @{ command = '.\scripts\register_sub_session.ps1 -Clear -All' } $dOk
Assert-That '-Clear loest die Leitung nicht ab: frei' ($o -eq '')
$o = Invoke-Guard 'PowerShell' @{ command = 'Remove-Item C:\r\.claude\lead_session.txt' } $dPostNoMem
Assert-That 'Leitungs-Datei loeschen ohne Memory: gesperrt' (Denied $o)
$o = Invoke-Guard 'PowerShell' @{ command = '.\scripts\register_sub_session.ps1 -Handover' } $dPostMem
Assert-That '-Handover nach allen Schritten: frei' ($o -eq '') "(Output: $o)"
$o = Invoke-Guard 'Write' $arch $bad
Assert-That 'Pruefung wirft (Quelle kaputt): fail-closed, mit Grund' ((Denied $o) -and $o -match 'nicht lesbar')
$o = Invoke-Guard 'Read' @{ file_path = 'C:\r\.local\leitung-stand-archiv\x.md' } $dWt
Assert-That 'Read-Werkzeug ist keine Handlung' ($o -eq '')
$o = Invoke-Guard 'Write' $arch $dWt
Assert-That 'Ausgabe ist ASCII (Umlaute als Escape)' (-not ($o.ToCharArray() | Where-Object { [int]$_ -gt 127 }))

Write-Host 'Ein Sprint zur Zeit (Zeile Sprint: im Stand):'
$sm = Join-Path $tmp 'sm'
New-Item -ItemType Directory -Path (Join-Path $sm '.claude\plans'), (Join-Path $sm '.local\leitung-stand-archiv') | Out-Null
$standPath = Join-Path $sm '.claude\plans\leitung-stand.md'
$s10 = "# Stand`nSprint: S10`nSprint-Start: 2026-12-04 11:56`nVorgänger: .local/leitung-stand-archiv/2026-12-04-s9.md, x`nÜbergabe: 2026-12-04 11:56`n"
$u8 = [System.Text.UTF8Encoding]::new($false)
[System.IO.File]::WriteAllText($standPath, $s10, $u8)
[System.IO.File]::WriteAllText((Join-Path $sm '.local\leitung-stand-archiv\2026-12-10-s10.md'), "Sprint: S10`nSprint-Start: 2026-12-04 11:56`nSprint-Ende: 2026-12-10 10:00`n", $u8)
[System.IO.File]::WriteAllText((Join-Path $sm '.local\leitung-stand-archiv\2026-12-04-s9.md'), "Sprint: S9`nSprint-Start: 2026-12-01 10:00`n", $u8)
function Invoke-Stand($Tool, $ToolInput, [string]$Self = 'local_1ead') {
    $json = @{ tool_name = $Tool; tool_input = $ToolInput } | ConvertTo-Json -Compress -Depth 5
    [string]((& pwsh -NoProfile -ExecutionPolicy Bypass -File $hook -HookInput $json -LeadId 'local_1ead' -SelfId $Self -DataScript $dOk -MainRoot $sm) -join '')
}
$fresh = { param($sp, $vorg, $ueb) "# Stand`nSprint: $sp`nSprint-Start: 2026-12-10 12:00`n" + $(if ($vorg) { "Vorgänger: $vorg, .local/leitung-stand-archiv/j.md`n" }) + $(if ($ueb) { "Übergabe: 2026-12-10 12:00`n" }) }
$o = Invoke-Stand 'Edit' @{ file_path = $standPath; old_string = 'Sprint: S10'; new_string = 'Sprint: S11' }
Assert-That 'Edit Sprint S10 -> S11 im laufenden Stand: gesperrt, nennt Abfolge und naechsten Schritt' ((Denied $o) -and $o -match 'EIN-SPRINT-SPERRE' -and $o -match 'bleibt S10' -and $o -match 'Release' -and $o -match 'Schritt 7') "(Output: $o)"
$o = Invoke-Stand 'Edit' @{ file_path = $standPath; old_string = '# Stand'; new_string = '# Stand der Leitung' }
Assert-That 'Edit einer anderen Zeile: frei' ($o -eq '') "(Output: $o)"
$o = Invoke-Stand 'Edit' @{ file_path = $standPath; old_string = "Sprint: S10`n"; new_string = '' }
Assert-That 'Zeile Sprint: loeschen: gesperrt' ((Denied $o) -and $o -match 'bleibt im Stand') "(Output: $o)"
$o = Invoke-Stand 'Edit' @{ file_path = $standPath; old_string = 'gibt es nicht'; new_string = 'Sprint: S11' }
Assert-That 'Edit mit fehlendem old_string (Werkzeug scheitert selbst): frei' ($o -eq '') "(Output: $o)"
$o = Invoke-Stand 'Write' @{ file_path = $standPath; content = (& $fresh 'S11' '.local/leitung-stand-archiv/2026-12-10-s10.md' $true) }
Assert-That 'Write frischer Stand S11, solange der Stand S10 noch liegt: gesperrt' ((Denied $o) -and $o -match 'bleibt S10') "(Output: $o)"
$o = Invoke-Stand 'PowerShell' @{ command = "Set-Content .claude\plans\leitung-stand.md 'Sprint: S11'" }
Assert-That 'Shell schreibt Sprint: S11 in den Stand: gesperrt (nur Edit/Write)' ((Denied $o) -and $o -match 'Edit- oder Write-Werkzeug') "(Output: $o)"
$o = Invoke-Stand 'PowerShell' @{ command = "(Get-Content .claude\plans\leitung-stand.md) -replace 'Sprint: S10','Sprint: S11' | Set-Content .claude\plans\leitung-stand.md" }
Assert-That 'Shell -replace auf die Zeile Sprint: gesperrt' (Denied $o) "(Output: $o)"
$o = Invoke-Stand 'PowerShell' @{ command = "Select-String -Path .claude\plans\leitung-stand.md -Pattern 'Sprint:'" }
Assert-That 'Shell liest die Zeile Sprint: frei' ($o -eq '') "(Output: $o)"
$o = Invoke-Stand 'PowerShell' @{ command = 'Move-Item .claude\plans\leitung-stand.md .local\leitung-stand-archiv\2026-12-10-s10.md' }
Assert-That 'Stand ins Archiv verschieben (Schritte 1-6 gruen): frei' ($o -eq '') "(Output: $o)"
$o = Invoke-Stand 'Edit' @{ file_path = $standPath; old_string = 'Sprint: S10'; new_string = 'Sprint: S11' } 'local_andere'
Assert-That 'andere Session als die Leitung: nie gesperrt' ($o -eq '') "(Output: $o)"
Remove-Item -LiteralPath $standPath
$o = Invoke-Stand 'Write' @{ file_path = $standPath; content = (& $fresh 'S11' '.local/leitung-stand-archiv/2026-12-10-s10.md' $true) }
Assert-That 'frischer Stand S11 nach archiviertem S10 mit Vorgaenger und Uebergabe: frei' ($o -eq '') "(Output: $o)"
$o = Invoke-Stand 'Write' @{ file_path = $standPath; content = (& $fresh 'S12' '.local/leitung-stand-archiv/2026-12-10-s10.md' $true) }
Assert-That 'frischer Stand S12 nach S10: gesperrt (Sprung)' ((Denied $o) -and $o -match 'kommt S11') "(Output: $o)"
$o = Invoke-Stand 'Write' @{ file_path = $standPath; content = (& $fresh 'S11' '' $true) }
Assert-That 'frischer Stand ohne Vorgaenger: gesperrt' ((Denied $o) -and $o -match 'Vorg') "(Output: $o)"
$o = Invoke-Stand 'Write' @{ file_path = $standPath; content = (& $fresh 'S11' '.local/leitung-stand-archiv/fehlt.md' $true) }
Assert-That 'frischer Stand, Archiv fehlt: gesperrt' ((Denied $o) -and $o -match 'fehlt') "(Output: $o)"
$o = Invoke-Stand 'Write' @{ file_path = $standPath; content = (& $fresh 'S11' '.local/leitung-stand-archiv/2026-12-10-s10.md' $false) }
Assert-That 'frischer Stand ohne Uebergabe: gesperrt' ((Denied $o) -and $o -match 'bergabe') "(Output: $o)"
$o = Invoke-Stand 'Write' @{ file_path = $standPath; content = (& $fresh 'S12' '.local/leitung-stand-archiv/2026-12-10-s10.md' $true) }
Assert-That 'Ausgabe ist ASCII auch bei der Stand-Sperre (Umlaute als Escape)' ((Denied $o) -and -not ($o.ToCharArray() | Where-Object { [int]$_ -gt 127 }))

Write-Host 'register_sub_session -Clear:'
$fake = Join-Path $tmp 'main'; New-Item -ItemType Directory -Path (Join-Path $fake '.claude') | Out-Null
[System.IO.File]::WriteAllLines((Join-Path $fake '.claude\lead_session.txt'), [string[]]@('local_1ead'))
[System.IO.File]::WriteAllLines((Join-Path $fake '.claude\sub_sessions.txt'), [string[]]@('local_a1', 'local_b2'))
$reg = Join-Path $repo 'scripts\register_sub_session.ps1'
$subFile = Join-Path $fake '.claude\sub_sessions.txt'
$leadFile = Join-Path $fake '.claude\lead_session.txt'
$null = & pwsh -NoProfile -ExecutionPolicy Bypass -File $reg -Clear -MainRoot $fake
Assert-That '-Clear allein bricht ab (Exit 1) und laesst das Register unveraendert' ($LASTEXITCODE -eq 1 -and @([System.IO.File]::ReadAllLines($subFile)).Count -eq 2)
$null = & pwsh -NoProfile -ExecutionPolicy Bypass -File $reg -Clear -All -Id local_a1 -MainRoot $fake
Assert-That '-Clear -All -Id bricht ab (Exit 1), Register unveraendert' ($LASTEXITCODE -eq 1 -and @([System.IO.File]::ReadAllLines($subFile)).Count -eq 2)
foreach ($other in '-Lead', '-NoStarts', '-Handover') {
    $null = & pwsh -NoProfile -ExecutionPolicy Bypass -File $reg $other -Id local_a1 -MainRoot $fake
    Assert-That "-Id mit $other wird nicht still ignoriert (Exit 1), Register unveraendert" ($LASTEXITCODE -eq 1 -and @([System.IO.File]::ReadAllLines($subFile)).Count -eq 2)
}
$null = & pwsh -NoProfile -ExecutionPolicy Bypass -File $reg -All -MainRoot $fake
Assert-That '-All ohne -Clear bricht ab (Exit 1)' ($LASTEXITCODE -eq 1 -and (Test-Path $subFile))
$null = & pwsh -NoProfile -ExecutionPolicy Bypass -File $reg -Clear -Id local_a1 -MainRoot $fake
Assert-That '-Clear -Id traegt nur diese Session aus: die andere bleibt' ($LASTEXITCODE -eq 0 -and (@([System.IO.File]::ReadAllLines($subFile)) -join ',') -eq 'local_b2')
Assert-That '-Clear -Id mit Rest im Register haengt kein no-starts an' (@([System.IO.File]::ReadAllLines($leadFile)) -notcontains 'no-starts')
$null = & pwsh -NoProfile -ExecutionPolicy Bypass -File $reg -Clear -Id local_c3 -MainRoot $fake
Assert-That '-Clear -Id einer nicht eingetragenen Session aendert nichts (Exit 0)' ($LASTEXITCODE -eq 0 -and (@([System.IO.File]::ReadAllLines($subFile)) -join ',') -eq 'local_b2')
$null = & pwsh -NoProfile -ExecutionPolicy Bypass -File $reg -Clear -Id local_b2 -MainRoot $fake
Assert-That '-Clear -Id der letzten Session loescht die Register-Datei und gibt Unteragenten frei (no-starts)' ($LASTEXITCODE -eq 0 -and -not (Test-Path $subFile) -and @([System.IO.File]::ReadAllLines($leadFile)) -contains 'no-starts')
[System.IO.File]::WriteAllLines($leadFile, [string[]]@('local_1ead'))
[System.IO.File]::WriteAllLines($subFile, [string[]]@('local_a1', 'local_b2'))
$null = & pwsh -NoProfile -ExecutionPolicy Bypass -File $reg -Clear -All -MainRoot $fake
Assert-That '-Clear -All loescht das Unter-Session-Register' (-not (Test-Path $subFile))
$leadLines = @([System.IO.File]::ReadAllLines($leadFile))
Assert-That '-Clear -All laesst die Leitungs-Datei stehen (Zeile 1 unveraendert) und gibt Unteragenten frei (no-starts)' ($leadLines[0] -eq 'local_1ead' -and $leadLines -contains 'no-starts')
$null = & pwsh -NoProfile -ExecutionPolicy Bypass -File $reg -Clear -All -MainRoot $fake
Assert-That '-Clear -All zweimal: no-starts nur einmal' (@([System.IO.File]::ReadAllLines($leadFile) | Where-Object { $_ -eq 'no-starts' }).Count -eq 1)

# Die Schreibzeit der Leitungs-Datei sagt, seit wann die Leitung angemeldet ist: Ein Nachtrag oder die erneute Anmeldung derselben
# Session darf die alte Leitung im Uebergabe-Fenster nicht zur neuen machen.
Write-Host 'register_sub_session behaelt die Anmelde-Zeit der Leitung:'
$since = (Get-Date).AddDays(-2)
function Reset-Lead { [System.IO.File]::WriteAllLines($leadFile, [string[]]@('local_1ead')); (Get-Item -LiteralPath $leadFile).LastWriteTime = $since }
function Test-SinceKept { [Math]::Abs(((Get-Item -LiteralPath $leadFile).LastWriteTime - $since).TotalSeconds) -lt 2 }
$savedId = $env:CLAUDE_CODE_HOST_SESSION_ID
Reset-Lead
$null = & pwsh -NoProfile -ExecutionPolicy Bypass -File $reg -Clear -All -MainRoot $fake
Assert-That '-Clear -All haengt no-starts an, Anmelde-Zeit bleibt' ((Test-SinceKept) -and @([System.IO.File]::ReadAllLines($leadFile)) -contains 'no-starts')
Reset-Lead
$null = & pwsh -NoProfile -ExecutionPolicy Bypass -File $reg -NoStarts -MainRoot $fake
Assert-That '-NoStarts: Anmelde-Zeit bleibt' ((Test-SinceKept) -and @([System.IO.File]::ReadAllLines($leadFile)) -contains 'no-starts')
Reset-Lead
$env:CLAUDE_CODE_HOST_SESSION_ID = 'local_1ead'
$null = & pwsh -NoProfile -ExecutionPolicy Bypass -File $reg -Lead -MainRoot $fake
Assert-That '-Lead derselben Session: Anmelde-Zeit bleibt' (Test-SinceKept)
$env:CLAUDE_CODE_HOST_SESSION_ID = 'local_2ead'
$null = & pwsh -NoProfile -ExecutionPolicy Bypass -File $reg -Lead -MainRoot $fake
Assert-That '-Lead einer anderen Session: neue Anmelde-Zeit' ((-not (Test-SinceKept)) -and @([System.IO.File]::ReadAllLines($leadFile))[0] -eq 'local_2ead')
$env:CLAUDE_CODE_HOST_SESSION_ID = $savedId

Write-Host 'Owner-Vermerk "sprintende" (Ausweg bei nicht lesbarer Quelle):'
. (Join-Path $repo 'scripts\lib\owner_vermerk.ps1')
$vm = Join-Path $repo 'scripts\dev\owner_vermerk.ps1'
$null = & pwsh -NoProfile -ExecutionPolicy Bypass -File $vm -Art sprintende -Ref docker -Wortlaut 'Docker ist aus' -MainRoot $fake
Assert-That 'Vermerk fuer die Quelle docker geschrieben und gueltig' (Test-OwnerVermerk $fake 'sprintende' 'docker')
Assert-That 'ohne Vermerk bleibt die Quelle gesperrt (app-dateien)' (-not (Test-OwnerVermerk $fake 'sprintende' 'app-dateien'))
$null = & pwsh -NoProfile -ExecutionPolicy Bypass -File $vm -Art sprintende -Ref irgendwas -Wortlaut 'x' -MainRoot $fake
Assert-That 'unbekannte Quelle wird abgelehnt (Exit 1, kein Vermerk)' ($LASTEXITCODE -eq 1 -and -not (Test-OwnerVermerk $fake 'sprintende' 'irgendwas'))
$null = & pwsh -NoProfile -ExecutionPolicy Bypass -File $vm -Art sprintende -Ref github -MainRoot $fake
Assert-That 'ohne Wortlaut kein Vermerk' ($LASTEXITCODE -eq 1 -and -not (Test-OwnerVermerk $fake 'sprintende' 'github'))
Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
if ($failed -eq 0) { Write-Host 'sprint_end_guard_test: alle Faelle gruen' -ForegroundColor Green } else { Write-Host "sprint_end_guard_test: $failed Fehler" -ForegroundColor Red }
exit $failed
