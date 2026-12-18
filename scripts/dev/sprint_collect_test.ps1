#Requires -Version 7.6
# sprint_collect_test.ps1 -- prueft die Bausteine von scripts/lib/sprint_collect.ps1 in einem Wegwerf-Repo: Name und Reihenfolge der
# Sammel-Zweige, Lesen der Zeilen "Collect-Package:", Merge im Ordner lead-collect (Konflikt und unsauberer Ordner lassen den Stand, wie er
# war). Den ganzen Ablauf mit Register, Belegen und Anfrage prueft scripts/dev/sprint_merge_test.ps1. Kein Docker, kein Netz.
# gate: manual (Haken folgt nach testtempo)
# Usage: .\scripts\dev\sprint_collect_test.ps1   Exit-Code = Anzahl roter Faelle.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$script:failed = 0
. (Join-Path $PSScriptRoot '..\lib\test_common.ps1')
. (Join-Path $PSScriptRoot '..\lib\git_sandbox.ps1')
. (Join-Path $PSScriptRoot '..\lib\sprint_collect.ps1')
$Utf8 = New-Object System.Text.UTF8Encoding($false)

$def = [pscustomobject]@{ collect = [pscustomobject]@{ from_sprint = 15; branch = 'integ/<sprint>' } }
Assert-That ($null -eq (Get-SprintCollectBase $def 's14')) 'vor_from_sprint_kein_collect_branch'
Assert-That ((Get-SprintCollectBase $def 's15') -ceq 'integ/s15' -and (Get-SprintCollectBase $def 's100') -ceq 'integ/s100') 'ab_from_sprint_name_mit_sprint'
Assert-That ($null -eq (Get-SprintCollectBase ([pscustomobject]@{ version = 1 }) 's15') -and $null -eq (Get-SprintCollectBase $def 'S15')) 'ohne_collect_oder_falscher_sprint_kein_collect_branch'
Assert-That ((Get-SprintCollectNextName 'integ/s15' @()) -ceq 'integ/s15' -and (Get-SprintCollectNextName 'integ/s15' @([pscustomobject]@{ K = 1 }, [pscustomobject]@{ K = 3 })) -ceq 'integ/s15-4') 'naechster_name'

Clear-GitEnvironment
$root = Join-Path ([IO.Path]::GetTempPath()) ('sprint_collect_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$sb = Join-Path $root 'main'
New-Item -ItemType Directory -Force $sb | Out-Null
$git = { param([string[]]$A) $o = @(& git -C $sb @A 2>&1); if ($LASTEXITCODE -ne 0) { throw "git $($A -join ' '): $o" }; $o }
$commitOn = { param($Branch, $Rel, $Text)
    $null = & $git @('checkout', '-q', $Branch)
    [IO.File]::WriteAllText((Join-Path $sb $Rel), $Text, $Utf8)
    $null = & $git @('add', '-A'); $null = & $git @('commit', '-q', '-m', "aenderung $Rel")
    "$(& $git @('rev-parse', 'HEAD'))".Trim()
}
try {
    Initialize-GitSandbox $sb
    foreach ($kv in @(@('user.name', 'Test'), @('user.email', 'test@example.com'))) { & git -C $sb config $kv[0] $kv[1] }
    [IO.File]::WriteAllText((Join-Path $sb '.gitignore'), ".claude/`n", $Utf8)
    [IO.File]::WriteAllText((Join-Path $sb 'gemeinsam.txt'), "eins`n-- kommentar`n", $Utf8)
    $null = & $git @('add', '-A'); $null = & $git @('commit', '-q', '-m', 'start')
    $main = "$(& $git @('rev-parse', 'HEAD'))".Trim()
    foreach ($b in 'feat/a', 'feat/b', 'feat/c') { $null = & $git @('branch', $b, $main) }
    $ha = & $commitOn 'feat/a' 'a.txt' "a`n"
    $hb = & $commitOn 'feat/b' 'gemeinsam.txt' "von b`n"
    $hc = & $commitOn 'feat/c' 'gemeinsam.txt' "von c`n"
    $null = & $git @('checkout', '-q', 'main')

    $wt = Initialize-SprintCollectWorktree $sb $main
    Assert-That ($wt -ceq [IO.Path]::GetFullPath((Join-Path $sb '.claude\worktrees\lead-collect')) -and "$(& git -C $wt rev-parse HEAD)".Trim() -ceq $main) 'ordner_losgeloest_auf_main'
    $r1 = Invoke-SprintCollectMerge $wt $ha (Get-SprintCollectMessage 's15' 'a' 'feat/a' $ha)
    $r2 = Invoke-SprintCollectMerge $wt $hb (Get-SprintCollectMessage 's15' 'b' 'feat/b' $hb)
    Assert-That ($r1.Ok -and $r2.Ok -and "$(& git -C $wt rev-parse HEAD)".Trim() -ceq $r2.Commit) 'zwei_merges'
    $r3 = Invoke-SprintCollectMerge $wt $hc (Get-SprintCollectMessage 's15' 'c' 'feat/c' $hc)
    Assert-That (-not $r3.Ok -and $r3.Reason -match 'Konflikt in gemeinsam\.txt' -and "$(& git -C $wt rev-parse HEAD)".Trim() -ceq $r2.Commit -and -not @(& git -C $wt status --porcelain).Count) 'konflikt_stand_wie_davor'

    $null = & $git @('update-ref', 'refs/heads/integ/s15', $r2.Commit)
    $z = @(Get-SprintCollectZoneLines $sb $main $r2.Commit @('gemeinsam.txt'))
    Assert-That (($z -join '|') -ceq '- gemeinsam.txt (+1 −2)|  ```diff|  -eins|  --- kommentar|  +von b|  ```' -and (@(Get-SprintCollectZoneLines $sb $main $r2.Commit @()) -join '|') -ceq 'keine') 'zone_zeigt_geaenderte_zeilen'
    $c = Get-SprintCollectPackages $sb $r2.Commit $main
    Assert-That ((($c.Packages | ForEach-Object { "$($_.Paket)=$($_.Head)" }) -join ',') -ceq "a=$ha,b=$hb" -and -not $c.Bad.Count -and $c.All[1].Merge -ceq $r2.Commit) 'pakete_aus_den_zeilen'
    $hand = "$(& $git @('commit-tree', "$($r2.Commit)^{tree}", '-p', $r2.Commit, '-m', "von Hand`n`nCollect-Package: s15-a $ha"))".Trim()
    $c = Get-SprintCollectPackages $sb $hand $main
    Assert-That ((@($c.Bad) -join ',') -ceq $hand) 'commit_ohne_zweiten_eltern_zaehlt_als_fremd'
    $again = Invoke-SprintCollectMerge $wt $ha (Get-SprintCollectMessage 's15' 'a' 'feat/a' $ha)
    Assert-That (-not $again.Ok -and $again.Reason -match 'schon enthalten' -and "$(& git -C $wt rev-parse HEAD)".Trim() -ceq $r2.Commit) 'schon_enthaltener_kopf_abgelehnt'

    foreach ($n in 'integ/s15-10', 'integ/s15-2', 'integ/s15-x', 'integ/s150') { $null = & $git @('update-ref', "refs/heads/$n", $r2.Commit) }
    $br = @(Get-SprintCollectBranches $sb 'integ/s15')
    Assert-That (($br.Name -join ',') -ceq 'integ/s15,integ/s15-2,integ/s15-10') 'zweige_nach_zahl_ohne_fremde'

    [IO.File]::WriteAllText((Join-Path $wt 'a.txt'), "von Hand`n", $Utf8)
    $err = try { $null = Initialize-SprintCollectWorktree $sb $main; '' } catch { "$_" }
    Assert-That ($err -match 'uncommittete' -and "$(& git -C $wt rev-parse HEAD)".Trim() -ceq $r2.Commit) 'unsauberer_ordner_bricht_ab'
} finally {
    Clear-GitEnvironment
    if (Test-Path -LiteralPath $root) { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
}
if ($script:failed) { Write-Host "sprint_collect_test: $($script:failed) rot" -ForegroundColor Red } else { Write-Host 'sprint_collect_test: gruen' -ForegroundColor Green }
exit $script:failed
