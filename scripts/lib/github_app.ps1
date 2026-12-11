#Requires -Version 7.6
# github_app.ps1 -- Zugang zu GitHub ueber Claudes App-Kennung (life-agents-claude) statt ueber den Git-Zugang des Owners. Dot-sourcen.
# Aus dem App-Schluessel entsteht ein JWT (RS256, 9 min), daraus ein Installations-Token (GitHub: 1 h, nur dieses Repo). Das Token
# lebt nur im Speicher dieses Prozesses, nie in einer Datei, nie in einer Meldung, nie auf einer Befehlszeile.
# Ablage am Owner-Rechner, ausserhalb des Repos: %USERPROFILE%\.lifeagents\claude-app.pem (Schluessel) und claude-app.json
# ({"app_id": "<Zahl>"}). Fehlt eins davon, wirft jeder Aufruf mit Nennung der Datei; einen Rueckfall auf den Owner-Zugang gibt es nicht.
# Nutzer: scripts/lib/github_runs.ps1 (Lesen), scripts/dev/push_branch.ps1 (Hochladen, Laeufe starten).
# Test: scripts/dev/github_app_test.ps1 (ohne Netz, mit Wegwerf-Schluessel).

function Get-ClaudeAppDir {
    $home_ = if ($env:USERPROFILE) { $env:USERPROFILE } else { $HOME }
    return (Join-Path $home_ '.lifeagents')
}

# -> @{ KeyPath; AppId }; wirft, wenn Schluessel oder App-ID fehlen. Liest nur die json, den Schluessel erst Get-GitHubAppToken.
function Get-ClaudeAppConfig([string]$Dir = (Get-ClaudeAppDir)) {
    $key = Join-Path $Dir 'claude-app.pem'
    $cfg = Join-Path $Dir 'claude-app.json'
    if (-not (Test-Path -LiteralPath $key -PathType Leaf)) { throw "Claudes App-Schluessel fehlt ($key). Ohne ihn kein Zugang zu GitHub; einen Rueckfall auf den Owner-Zugang gibt es nicht." }
    if (-not (Test-Path -LiteralPath $cfg -PathType Leaf)) { throw "App-ID fehlt ($cfg, Inhalt {`"app_id`": `"<Zahl>`"})." }
    $id = try { "$(([System.IO.File]::ReadAllText($cfg) | ConvertFrom-Json).app_id)".Trim() } catch { '' }
    if (-not $id) { throw "App-ID in $cfg nicht lesbar (erwartet {`"app_id`": `"<Zahl>`"})." }
    return [pscustomobject]@{ KeyPath = $key; AppId = $id }
}

function ConvertTo-Base64Url([byte[]]$Bytes) {
    return [Convert]::ToBase64String($Bytes).TrimEnd('=').Replace('+', '-').Replace('/', '_')
}

# JWT fuer die App: iat 60 s zurueck (Uhren-Versatz), exp 9 min vor (GitHub erlaubt hoechstens 10). Eine reine Zahl als App-ID geht als
# Zahl hinaus, sonst (Client-ID) als Text.
function New-GitHubAppJwt([Parameter(Mandatory)][string]$KeyPem, [Parameter(Mandatory)][string]$AppId, [datetime]$Now = [datetime]::UtcNow) {
    $t = [DateTimeOffset]::new($Now.ToUniversalTime()).ToUnixTimeSeconds()
    $iss = if ($AppId -match '^\d+$') { [long]$AppId } else { $AppId }
    $u8 = [System.Text.UTF8Encoding]::new($false)
    $head = ConvertTo-Base64Url $u8.GetBytes('{"alg":"RS256","typ":"JWT"}')
    $body = ConvertTo-Base64Url $u8.GetBytes((([ordered]@{ iat = $t - 60; exp = $t + 540; iss = $iss }) | ConvertTo-Json -Compress))
    $rsa = [System.Security.Cryptography.RSA]::Create()
    try {
        $rsa.ImportFromPem($KeyPem)
        $sig = $rsa.SignData($u8.GetBytes("$head.$body"), [System.Security.Cryptography.HashAlgorithmName]::SHA256, [System.Security.Cryptography.RSASignaturePadding]::Pkcs1)
    } finally { $rsa.Dispose() }
    return "$head.$body.$(ConvertTo-Base64Url $sig)"
}

# owner/repo aus dem origin-Remote des Checkouts.
function Get-GitHubRepoSlug([string]$RepoDir = $PSScriptRoot) {
    $remote = "$(git -C $RepoDir remote get-url origin 2>$null)".Trim()
    if ($remote -notmatch 'github\.com[:/]([^/]+)/([^/]+?)(\.git)?/?$') { throw "kein GitHub-Remote: $remote" }
    return "$($Matches[1])/$($Matches[2])"
}

# Installations-Token fuer $Slug, im Prozess zwischengespeichert, solange es noch mehr als 5 min gilt. $Rest(method, uri, bearer, body)
# ersetzt im Test den Netz-Aufruf. Fehlermeldungen nennen den Schritt und den HTTP-Status, nie JWT oder Token. Frist 5 s je Abruf: Hooks
# holen das Token vor ihrer eigenen Abfrage (8 s) und haben 15 bis 30 s.
$script:GitHubAppTokenCache = @{}
function Get-GitHubAppToken {
    param([Parameter(Mandatory)][string]$Slug, [string]$Dir = (Get-ClaudeAppDir), [scriptblock]$Rest, [datetime]$Now = [datetime]::UtcNow)
    $hit = $script:GitHubAppTokenCache[$Slug]
    if ($hit -and $hit.Expires -gt $Now.AddMinutes(5)) { return $hit.Token }
    $cfg = Get-ClaudeAppConfig $Dir
    if (-not $Rest) {
        $Rest = {
            param($Method, $Uri, $Bearer, $Body)
            $h = @{ Authorization = "Bearer $Bearer"; Accept = 'application/vnd.github+json'; 'X-GitHub-Api-Version' = '2022-11-28'; 'User-Agent' = 'lifeagents-claude-app' }
            if ($Body) { Invoke-RestMethod -Method $Method -Uri $Uri -Headers $h -Body $Body -ContentType 'application/json' -TimeoutSec 5 }
            else { Invoke-RestMethod -Method $Method -Uri $Uri -Headers $h -TimeoutSec 5 }
        }
    }
    $jwt = New-GitHubAppJwt ([System.IO.File]::ReadAllText($cfg.KeyPath)) $cfg.AppId $Now
    $step = 'Installation der App am Repo'
    try {
        $inst = & $Rest 'GET' "https://api.github.com/repos/$Slug/installation" $jwt $null
        $step = 'Installations-Token'
        $body = @{ repositories = @(($Slug -split '/')[1]) } | ConvertTo-Json -Compress
        $r = & $Rest 'POST' "https://api.github.com/app/installations/$([long]$inst.id)/access_tokens" $jwt $body
    } catch {
        $code = try { [int]$_.Exception.Response.StatusCode } catch { 0 }
        throw "GitHub-App: $step nicht erhalten$(if ($code) { " (HTTP $code)" }). App-ID, Schluessel und Installation am Repo pruefen."
    }
    if (-not "$($r.token)") { throw "GitHub-App: $step ohne Token in der Antwort." }
    $exp = ConvertTo-GitHubAppExpiry $r.expires_at $Now
    $script:GitHubAppTokenCache[$Slug] = @{ Token = "$($r.token)"; Expires = $exp }
    return "$($r.token)"
}

# expires_at der Antwort als UTC. Invoke-RestMethod macht aus der ISO-Zeit schon ein DateTime; als Text waere es kulturabhaengig und ohne
# Zone (scripts/dev/pwsh_traps_test.ps1). Unlesbar -> 55 min ab $Now.
function ConvertTo-GitHubAppExpiry($Raw, [datetime]$Now) {
    if ($Raw -is [datetime]) { return $(if ($Raw.Kind -eq [DateTimeKind]::Unspecified) { [datetime]::SpecifyKind($Raw, [DateTimeKind]::Utc) } else { $Raw.ToUniversalTime() }) }
    if ($Raw -is [DateTimeOffset]) { return $Raw.UtcDateTime }
    try { return [DateTimeOffset]::Parse("$Raw", [cultureinfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AssumeUniversal).UtcDateTime }
    catch { return $Now.AddMinutes(55) }
}

# Vorsatz fuer jeden git-Aufruf ueber die App: credential.helper leer setzt die Liste der Helfer zurueck, sonst faende git still den
# Owner-Zugang im Windows-Speicher. Auf der Befehlszeile, weil Windows eine Umgebungsvariable mit leerem Wert nicht kennt.
function Get-GitHubAppGitArgs { return @('-c', 'credential.helper=') }

# Umgebung fuer git-Aufrufe ueber die App: das Token als Kopfzeile an github.com. GIT_CONFIG_* wirkt wie -c, steht aber nicht auf der
# Befehlszeile (Prozess-Liste, Log). GIT_TERMINAL_PROMPT/GCM_INTERACTIVE: nie nach einem Passwort fragen.
function Get-GitHubAppGitEnv([Parameter(Mandatory)][string]$Token) {
    $basic = [Convert]::ToBase64String([System.Text.Encoding]::ASCII.GetBytes("x-access-token:$Token"))
    return [ordered]@{
        GIT_CONFIG_COUNT    = '1'
        GIT_CONFIG_KEY_0    = 'http.https://github.com/.extraheader'
        GIT_CONFIG_VALUE_0  = "AUTHORIZATION: basic $basic"
        GIT_TERMINAL_PROMPT = '0'
        GCM_INTERACTIVE     = 'never'
    }
}

# Ersetzt in einem Text jedes Vorkommen des Tokens (roh und als Basic-Kopfzeile) durch ***: fuer Ausgaben, die git oder gh liefern.
function Hide-GitHubAppToken([string]$Text, [string]$Token) {
    if (-not $Token -or -not $Text) { return $Text }
    $basic = [Convert]::ToBase64String([System.Text.Encoding]::ASCII.GetBytes("x-access-token:$Token"))
    return $Text.Replace($basic, '***').Replace($Token, '***')
}
