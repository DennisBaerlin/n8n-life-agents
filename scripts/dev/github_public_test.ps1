#Requires -Version 7.6
# github_public_test.ps1 -- Test von scripts/lib/github_public.ps1 (anonymer Abruf der oeffentlichen REST-Schnittstelle) und des
# Einstiegs scripts/dev/github_public.ps1, ohne Netz: -Rest ersetzt den Abruf. Prueft die Pfad-Liste (nur Veroeffentlichtes, nur lesen),
# 404 gegen Netzfehler, Blaettern ohne halbe Liste, dass nie eine Anmelde-Kopfzeile geschickt wird, den Einstieg (Exit-Codes, Datei) und
# dass in scripts/ und in den Skills kein gh-Lesebefehl steht (der Abruf ohne Anmeldung geht nur ueber diesen Baustein).
# Usage: .\scripts\dev\github_public_test.ps1   Exit-Code = Anzahl Fehler.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$repo = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$lib = Join-Path $repo 'scripts\lib\github_public.ps1'
$cli = Join-Path $repo 'scripts\dev\github_public.ps1'
$shell = (Get-Process -Id $PID).Path
$script:failed = 0
function Check([string]$Name, [bool]$Ok, $Got = '') {
    if ($Ok) { Write-Host "  [PASS] $Name" } else { Write-Host "  [FAIL] $Name $(($Got | Out-String).Trim())" -ForegroundColor Red; $script:failed++ }
}
. $lib

function New-Resp([int]$Status, $Body, [string]$Remaining = '50') {
    [pscustomobject]@{ StatusCode = $Status; Content = $(if ($Body -is [string]) { $Body } else { ConvertTo-Json -InputObject $Body -Depth 8 -Compress }); Headers = @{ 'X-RateLimit-Remaining' = @($Remaining) } }
}
function New-Items([int]$From, [int]$Count) { @($From..($From + $Count - 1) | ForEach-Object { @{ id = $_ } }) }

Write-Host 'Pfad-Liste (nur Veroeffentlichtes, nur lesen):'
foreach ($ok in @('releases', 'releases/tags/v0.57.0', 'releases?per_page=5', 'issues?state=all&since=2026-12-01T00:00:00Z', 'issues/comments?since=2026-12-01T00:00:00Z',
        'issues/12/comments', 'pulls?state=open', 'pulls/10', 'pulls/10/files', 'pulls/10/reviews', 'pulls/comments', 'commits/a1e8cfe3e497fc37c639bd5d477ed694f20bbd43',
        'commits/5daa34109/check-runs', 'actions/runs?head_sha=a1e8cfe3e4', 'actions/runs/48861708129', 'actions/runs/48861708129/jobs', 'git/ref/heads/main', 'git/refs/tags',
        'rulesets', 'rulesets/29265015', 'environments', 'environments/release-sign', 'environments/release/deployment-branch-policies')) {
    Check "erlaubt: $ok" (Test-GitHubPublicPath $ok)
}
foreach ($bad in @('', '/releases', 'releases/../../user', 'user', 'repos/x/y/releases', 'contents/README.md', 'actions/jobs/5/logs', 'actions/runs/5/logs', 'actions/secrets',
        'releases/tags/v1 x', 'releases?x=1#y', 'https://evil.example/releases', 'commits/main', 'git/blobs/abc', 'issues\12', 'pulls/10/merge', 'releases//x', 'issues?q=a b', "issues`n",
        'environments/release/secrets', 'environments/release/deployment-branch-policies/5', 'environments/deployment-branch-policies/x', 'rulesets/abc', 'rulesets/1/history')) {
    Check "abgelehnt: '$($bad -replace "`n", '\n')'" (-not (Test-GitHubPublicPath $bad))
}

Write-Host 'Einzelabruf:'
$script:calls = [System.Collections.Generic.List[string]]::new()
$rest200 = { param($Uri) $script:calls.Add($Uri); New-Resp 200 @(@{ id = 1 }) '41' }
$r = Invoke-GitHubPublic 'releases' -Slug 'example/repo' -Rest $rest200
Check 'Adresse unter repos/<slug>/' ($script:calls[0] -ceq 'https://api.github.com/repos/example/repo/releases') $script:calls[0]
Check '200: Ok, Daten, Rest-Zahl' ($r.Ok -and $r.Status -eq 200 -and @($r.Data).Count -eq 1 -and $r.Remaining -eq 41) ($r | ConvertTo-Json -Depth 3)
$r = Invoke-GitHubPublic 'releases' -Slug 'example/repo' -Rest { param($Uri) [pscustomobject]@{ StatusCode = 200; Headers = @{}; Content = '[{"published_at":"2026-12-01T08:00:00Z"}]' } }
Check 'ohne Rest-Kopfzeile (Proxy): Ok, kein Wurf, Rest unbekannt' ($r.Ok -and $r.Remaining -eq -1) ($r | ConvertTo-Json -Depth 3)
Check 'ISO-Zeit bleibt Text (kein DateTime, keine Zeitzone)' (@($r.Data)[0].published_at -is [string] -and @($r.Data)[0].published_at -ceq '2026-12-01T08:00:00Z') "$(@($r.Data)[0].published_at)"
$r = Invoke-GitHubPublic 'releases/tags/v9.9.9' -Slug 'example/repo' -Rest { param($Uri) New-Resp 404 @{ message = 'Not Found' } }
Check '404 ist ein Ergebnis (kein Wurf), nicht Status 0' (-not $r.Ok -and $r.Status -eq 404) ($r | ConvertTo-Json -Depth 3)
$r = Invoke-GitHubPublic 'releases' -Slug 'example/repo' -Rest { param($Uri) New-Resp 403 @{ message = 'rate limit' } '0' }
Check '403 mit Rest-Zahl 0: nicht Ok, Status 403, Rest 0' (-not $r.Ok -and $r.Status -eq 403 -and $r.Remaining -eq 0) ($r | ConvertTo-Json -Depth 3)
$r = Invoke-GitHubPublic 'releases' -Slug 'example/repo' -Rest { param($Uri) throw 'Netz weg' }
Check 'Netzfehler: Status 0, nicht Ok, kein Wurf' (-not $r.Ok -and $r.Status -eq 0) ($r | ConvertTo-Json -Depth 3)
$r = Invoke-GitHubPublic 'releases' -Slug 'example/repo' -Rest { param($Uri) New-Resp 200 '<html>kein json' }
Check '200 mit unlesbarem Inhalt: nicht Ok' (-not $r.Ok) ($r | ConvertTo-Json -Depth 3)
$threw = try { Invoke-GitHubPublic 'user' -Slug 'example/repo' -Rest $rest200 | Out-Null; $false } catch { $true }
Check 'Pfad ausserhalb der Liste wirft vor jedem Abruf' $threw
$threw = try { Invoke-GitHubPublic 'issues' -Slug 'a/b; x' -Rest $rest200 | Out-Null; $false } catch { $true }
Check 'Slug mit fremden Zeichen wirft' $threw

Write-Host 'Blaettern (nie eine halbe Liste):'
$script:pages = [System.Collections.Generic.List[string]]::new()
$r = Invoke-GitHubPublicAll 'issues?state=all' -Slug 'example/repo' -Rest {
    param($Uri) $script:pages.Add($Uri); $p = [int]([regex]::Match($Uri, '[?&]page=(\d+)').Groups[1].Value)
    if ($p -eq 1) { New-Resp 200 (New-Items 1 100) } elseif ($p -eq 2) { New-Resp 200 (New-Items 101 30) } else { New-Resp 500 '{}' } }
Check 'zwei Seiten (100 + 30): 130 Eintraege, Ok, genau zwei Abrufe' ($r.Ok -and @($r.Data).Count -eq 130 -and $script:pages.Count -eq 2) "$(@($r.Data).Count) $($script:pages.Count)"
Check 'per_page=100 und page=n haengt der Baustein an' ($script:pages[0] -match '\?state=all&per_page=100&page=1$' -and $script:pages[1] -match 'page=2$') ($script:pages -join ' ')
$r = Invoke-GitHubPublicAll 'pulls' -Slug 'example/repo' -Rest { param($Uri) $p = [int]([regex]::Match($Uri, '[?&]page=(\d+)').Groups[1].Value); if ($p -eq 1) { New-Resp 200 (New-Items 1 100) } else { New-Resp 502 '{}' } }
Check 'Seite 2 scheitert: nicht Ok, Status der Seite, keine halbe Liste als Ergebnis' (-not $r.Ok -and $r.Status -eq 502 -and -not $r.Data) ($r | ConvertTo-Json -Depth 2)
$r = Invoke-GitHubPublicAll 'pulls' -Slug 'example/repo' -Rest { param($Uri) New-Resp 200 (New-Items 1 100) }
Check 'zehn volle Seiten: nicht Ok (Seitenzahl erreicht), nie still gekappt' (-not $r.Ok -and $r.Reason -match 'unvollstaendig') ($r | ConvertTo-Json -Depth 2)
$r = Invoke-GitHubPublicAll 'pulls' -Slug 'example/repo' -Rest { param($Uri) New-Resp 200 @() }
Check 'leere Liste: Ok, 0 Eintraege' ($r.Ok -and @($r.Data).Count -eq 0)
$r = Invoke-GitHubPublicAll 'actions/runs' -Slug 'example/repo' -Rest { param($Uri) New-Resp 200 @{ total_count = 2; workflow_runs = @(@{ id = 1 }, @{ id = 2 }) } }
Check 'Antwort mit workflow_runs wird ausgepackt' ($r.Ok -and @($r.Data).Count -eq 2) ($r | ConvertTo-Json -Depth 3)
$threw = try { Invoke-GitHubPublicAll 'issues?per_page=5' -Slug 'example/repo' -Rest $rest200 | Out-Null; $false } catch { $true }
Check 'per_page im Pfad wirft (der Baustein haengt es selbst an)' $threw

Write-Host 'Nie eine Anmeldung:'
$code = @([System.IO.File]::ReadAllLines($lib) | Where-Object { $_ -notmatch '^\s*#' }) -join "`n"
Check 'Baustein schickt keine Authorization-Kopfzeile und liest kein Token' ($code -notmatch '(?i)authorization|bearer|GH_TOKEN|GITHUB_TOKEN|Get-GitHubAppToken|(^|[\s;(&|])gh\s')

Write-Host 'Einstieg scripts/dev/github_public.ps1:'
$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('ghpub_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$null = New-Item -ItemType Directory -Path $tmp
function Invoke-Cli([string]$ScriptArgs, [string]$Rest) {
    $cmd = "& '$cli' $ScriptArgs -Slug example/repo -Rest ([scriptblock]::Create(@'`n$Rest`n'@)) 2>&1; exit `$LASTEXITCODE"
    $out = @(& $shell -NoProfile -NonInteractive -Command $cmd) -join "`n"
    [pscustomobject]@{ Code = $LASTEXITCODE; Out = $out }
}
try {
    $ok = 'param($Uri) [pscustomobject]@{ StatusCode = 200; Content = ''[{"id":7,"title":"Titel"}]''; Headers = @{ ''X-RateLimit-Remaining'' = @(''30'') } }'
    $r = Invoke-Cli "-Path releases" $ok
    Check 'JSON auf stdout, Exit 0' ($r.Code -eq 0 -and ($r.Out | ConvertFrom-Json)[0].id -eq 7) "(Exit $($r.Code)) $($r.Out)"
    $file = Join-Path $tmp 'out.json'
    $r = Invoke-Cli "-Path releases -OutFile '$file'" $ok
    Check '-OutFile: Datei mit JSON, stdout ohne Inhalt' ($r.Code -eq 0 -and (Test-Path $file) -and ([System.IO.File]::ReadAllText($file) | ConvertFrom-Json)[0].title -ceq 'Titel' -and $r.Out -notmatch 'Titel') "(Exit $($r.Code)) $($r.Out)"
    $r = Invoke-Cli '-Path releases -All' $ok
    Check '-All mit einer Seite: Exit 0' ($r.Code -eq 0 -and ($r.Out | ConvertFrom-Json)[0].id -eq 7) "(Exit $($r.Code)) $($r.Out)"
    $r = Invoke-Cli '-Path releases/tags/v9' 'param($Uri) [pscustomobject]@{ StatusCode = 404; Content = ''{}''; Headers = @{} }'
    Check '404: Exit 1 mit Status in der Meldung' ($r.Code -eq 1 -and $r.Out -match '404') "(Exit $($r.Code)) $($r.Out)"
    $r = Invoke-Cli '-Path user' $ok
    Check 'Pfad ausserhalb der Liste: Exit 2, kein Abruf' ($r.Code -eq 2) "(Exit $($r.Code)) $($r.Out)"
    $low = 'param($Uri) [pscustomobject]@{ StatusCode = 200; Content = ''[]''; Headers = @{ ''X-RateLimit-Remaining'' = @(''3'') } }'
    $r = Invoke-Cli '-Path releases' $low
    Check 'wenige anonyme Abrufe uebrig: Warnung mit der Zahl' ($r.Code -eq 0 -and $r.Out -match 'noch 3 anonyme Abrufe') "(Exit $($r.Code)) $($r.Out)"
} finally { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }

Write-Host 'Kein gh-Lesebefehl in scripts/ und in den Skills:'
$pattern = 'gh (release (list|view)|pr (list|view)|issue list|run view)'
$hits = @(& git -C $repo grep -n -I -E $pattern -- 'scripts/**.ps1' '.claude/skills/**.md' ':(exclude,glob)scripts/dev/*_test.ps1')
Check 'Skripte (ohne Tests) und Skills lesen nur ueber die Bausteine' ($hits.Count -eq 0) ($hits -join "`n")

Remove-Variable calls, pages -Scope Script -ErrorAction SilentlyContinue
Write-Host "github_public_test: $script:failed Fehler."
exit $script:failed
