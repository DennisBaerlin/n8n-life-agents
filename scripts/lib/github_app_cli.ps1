#Requires -Version 7.6
# github_app_cli.ps1 -- gemeinsamer Teil der Befehle, die ueber Claudes App-Kennung bei GitHub schreiben (scripts/dev/workflow_run.ps1,
# scripts/dev/release_text.ps1): Token holen ohne Rueckfall auf den Owner-Zugang und der REST-Aufruf. Das Token lebt nur im Speicher;
# Meldungen gehen durch Hide-GitHubAppToken. Dot-sourcen; laedt scripts/lib/github_app.ps1.
. (Join-Path $PSScriptRoot 'github_app.ps1')

# Get-CliGitHubAppToken -Slug [-AppDir] [-TokenScript] -> Token; wirft ohne App-Schluessel oder bei leerem Token. -AppDir und -TokenScript
# nur fuer Tests (-TokenScript gibt ein erfundenes Token aus, -AppDir zeigt auf einen Ordner ohne Schluessel).
function Get-CliGitHubAppToken([string]$Slug, [string]$AppDir, [string]$TokenScript) {
    $token = if ($TokenScript) { "$(& (Get-Process -Id $PID).Path -NoProfile -ExecutionPolicy Bypass -File $TokenScript)".Trim() }
             elseif ($AppDir) { Get-GitHubAppToken -Slug $Slug -Dir $AppDir } else { Get-GitHubAppToken -Slug $Slug }
    if (-not $token) { throw 'die App lieferte kein Token.' }
    return $token
}

# Standard-Abruf (Method, Uri, Token, Body); Tests ersetzen ihn. Ohne Body kein Inhalt (GitHub nimmt POST ohne Inhalt, z. B. Neustart).
$script:GitHubAppCliRest = {
    param($Method, $Uri, $Token, $Body)
    $h = @{ Authorization = "Bearer $Token"; Accept = 'application/vnd.github+json'; 'X-GitHub-Api-Version' = '2022-11-28'; 'User-Agent' = 'lifeagents-claude-app' }
    if ($null -ne $Body) { Invoke-RestMethod -Method $Method -Uri $Uri -Headers $h -Body $Body -ContentType 'application/json' -TimeoutSec 15 }
    else { Invoke-RestMethod -Method $Method -Uri $Uri -Headers $h -TimeoutSec 15 }
}

# HTTP-Status einer abgelehnten Anfrage (0 = keiner bekannt); die Fehlermeldung selbst geht nie hinaus (sie kann Kopfzeilen tragen).
function Get-CliHttpStatus($ErrorRecord) {
    try { return [int]$ErrorRecord.Exception.Response.StatusCode } catch { return 0 }
}
