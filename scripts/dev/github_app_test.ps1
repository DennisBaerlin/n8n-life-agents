#Requires -Version 7.6
# github_app_test.ps1 -- prueft scripts/lib/github_app.ps1 ohne Netz und ohne echten Schluessel: Aufbau und Unterschrift des JWT
# (Wegwerf-Schluessel im Speicher), Abbruch bei fehlendem Schluessel oder fehlender App-ID, Ablauf zum Installations-Token ueber eine
# Attrappe, leerer Credential-Helfer und Kopfzeile fuer git, und dass das Token in keiner Meldung steht (Ausnahme, git-Fehler).
# Usage: .\scripts\dev\github_app_test.ps1   Exit-Code = Anzahl roter Faelle.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\github_app.ps1')
. (Join-Path $PSScriptRoot '..\lib\git_sandbox.ps1')
$script:failed = 0
function Check([string]$Name, [bool]$Ok, $Detail) {
    if ($Ok) { Write-Host "[PASS] $Name" } else { Write-Host "[FAIL] $Name" -ForegroundColor Red; if ($Detail) { Write-Host ($Detail | Out-String) }; $script:failed++ }
}
function From-B64Url([string]$s) {
    $p = $s.Replace('-', '+').Replace('_', '/'); $p += '=' * ((4 - $p.Length % 4) % 4)
    return [Convert]::FromBase64String($p)
}
$u8 = [System.Text.UTF8Encoding]::new($false)
$root = Join-Path ([IO.Path]::GetTempPath()) ('ghapp_test_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force $root | Out-Null
$rsa = [System.Security.Cryptography.RSA]::Create(2048)
$pem = $rsa.ExportRSAPrivateKeyPem()
$fakeToken = 'ghs_' + ('Q' * 36)

try {
    # --- JWT ------------------------------------------------------------------------------------------------------------
    $now = [datetime]::new(2026, 1, 2, 3, 4, 5, [DateTimeKind]::Utc)
    $jwt = New-GitHubAppJwt $pem '123456' $now
    $parts = $jwt.Split('.')
    Check 'jwt_drei_teile' ($parts.Count -eq 3) $jwt
    $head = $u8.GetString((From-B64Url $parts[0])) | ConvertFrom-Json
    $body = $u8.GetString((From-B64Url $parts[1])) | ConvertFrom-Json
    $t = [DateTimeOffset]::new($now).ToUnixTimeSeconds()
    Check 'jwt_kopf_rs256' ($head.alg -eq 'RS256' -and $head.typ -eq 'JWT') $head
    Check 'jwt_zeiten_und_aussteller' ($body.iat -eq $t - 60 -and $body.exp -eq $t + 540 -and $body.iss -eq 123456 -and $body.iss -is [long]) $body
    $ok = $rsa.VerifyData($u8.GetBytes("$($parts[0]).$($parts[1])"), (From-B64Url $parts[2]), [System.Security.Cryptography.HashAlgorithmName]::SHA256, [System.Security.Cryptography.RSASignaturePadding]::Pkcs1)
    Check 'jwt_unterschrift_passt_zum_schluessel' $ok $null
    $body2 = $u8.GetString((From-B64Url (New-GitHubAppJwt $pem 'Iv23abc' $now).Split('.')[1])) | ConvertFrom-Json
    Check 'jwt_client_id_als_text' ($body2.iss -eq 'Iv23abc') $body2
    Check 'jwt_ohne_fuellzeichen' ($jwt -notmatch '[=+/]') $jwt

    # --- Ablage: fehlender Schluessel, fehlende App-ID ------------------------------------------------------------------
    $empty = Join-Path $root 'leer'; New-Item -ItemType Directory -Force $empty | Out-Null
    $msg = try { Get-ClaudeAppConfig $empty; '' } catch { $_.Exception.Message }
    Check 'fehlender_schluessel_bricht_ab' ($msg -match 'App-Schluessel fehlt' -and $msg -match 'claude-app\.pem' -and $msg -match 'Rueckfall auf den Owner-Zugang gibt es nicht') $msg
    $msg = try { Get-GitHubAppToken -Slug 'example/repo' -Dir $empty -Rest { throw 'darf nicht rufen' }; '' } catch { $_.Exception.Message }
    Check 'token_ohne_schluessel_ruft_kein_netz' ($msg -match 'App-Schluessel fehlt') $msg
    $dir = Join-Path $root 'app'; New-Item -ItemType Directory -Force $dir | Out-Null
    [IO.File]::WriteAllText((Join-Path $dir 'claude-app.pem'), $pem, $u8)
    $msg = try { Get-ClaudeAppConfig $dir; '' } catch { $_.Exception.Message }
    Check 'fehlende_app_id_bricht_ab' ($msg -match 'App-ID fehlt') $msg
    [IO.File]::WriteAllText((Join-Path $dir 'claude-app.json'), '{"app_id": "4242"}', $u8)
    $cfg = Get-ClaudeAppConfig $dir
    Check 'ablage_lesbar' ($cfg.AppId -eq '4242' -and $cfg.KeyPath -like '*claude-app.pem') $cfg

    # --- Token-Ablauf ueber Attrappe -----------------------------------------------------------------------------------
    $script:calls = @()
    $rest = {
        param($Method, $Uri, $Bearer, $Body)
        $script:calls += [pscustomobject]@{ Method = $Method; Uri = $Uri; Bearer = $Bearer; Body = $Body }
        if ($Uri -like '*/installation') { return [pscustomobject]@{ id = 777 } }
        return [pscustomobject]@{ token = $fakeToken; expires_at = '2026-01-02T04:04:05Z' }
    }
    $script:GitHubAppTokenCache = @{}
    $tok = Get-GitHubAppToken -Slug 'example/repo' -Dir $dir -Rest $rest -Now $now
    Check 'token_aus_attrappe' ($tok -eq $fakeToken) $tok
    Check 'erst_installation_dann_token' ($script:calls.Count -eq 2 -and $script:calls[0].Uri -eq 'https://api.github.com/repos/example/repo/installation' -and
        $script:calls[1].Method -eq 'POST' -and $script:calls[1].Uri -eq 'https://api.github.com/app/installations/777/access_tokens') $script:calls
    Check 'token_nur_fuer_dieses_repo' (($script:calls[1].Body | ConvertFrom-Json).repositories -join ',' -eq 'repo') $script:calls[1].Body
    Check 'jwt_als_bearer' ($script:calls[0].Bearer.Split('.').Count -eq 3) $null
    $tok2 = Get-GitHubAppToken -Slug 'example/repo' -Dir $dir -Rest $rest -Now $now.AddMinutes(30)
    Check 'token_im_speicher_wiederverwendet' ($tok2 -eq $fakeToken -and $script:calls.Count -eq 2) $script:calls.Count
    $null = Get-GitHubAppToken -Slug 'example/repo' -Dir $dir -Rest $rest -Now $now.AddMinutes(57)
    Check 'kurz_vor_ablauf_neues_token' ($script:calls.Count -eq 4) $script:calls.Count
    # Ablaufzeit so, wie Invoke-RestMethod sie liefert (DateTime aus ConvertFrom-Json), und als Text mit und ohne Zone.
    $want = [datetime]::new(2026, 1, 2, 4, 4, 5, [DateTimeKind]::Utc)
    $parsed = ('{"expires_at":"2026-01-02T04:04:05Z"}' | ConvertFrom-Json).expires_at
    foreach ($c in @(@{ N = 'aus_json'; V = $parsed }, @{ N = 'lokal'; V = $want.ToLocalTime() }, @{ N = 'text_z'; V = '2026-01-02T04:04:05Z' },
            @{ N = 'text_ohne_zone'; V = '2026-01-02T04:04:05' }, @{ N = 'offset'; V = [DateTimeOffset]::new($want) })) {
        $e = ConvertTo-GitHubAppExpiry $c.V $now
        Check "ablauf_utc_$($c.N)" ($e -eq $want -and $e.Kind -eq [DateTimeKind]::Utc) "$($e.ToString('o'))"
    }
    Check 'ablauf_unlesbar_55_min' ((ConvertTo-GitHubAppExpiry 'kaputt' $now) -eq $now.AddMinutes(55)) $null
    $script:calls = @(); $script:GitHubAppTokenCache = @{}
    $restJson = { param($Method, $Uri, $Bearer, $Body); $script:calls += 1
        if ($Uri -like '*/installation') { return [pscustomobject]@{ id = 777 } }
        return ('{"token":"' + $fakeToken + '","expires_at":"2026-01-02T04:04:05Z"}' | ConvertFrom-Json) }
    $null = Get-GitHubAppToken -Slug 'example/repo' -Dir $dir -Rest $restJson -Now $now
    $null = Get-GitHubAppToken -Slug 'example/repo' -Dir $dir -Rest $restJson -Now $now.AddMinutes(30)
    Check 'cache_mit_json_zeit' ($script:calls.Count -eq 2) $script:calls.Count
    Check 'token_nie_in_datei' (-not @(Get-ChildItem $dir -Recurse -File | Where-Object { [IO.File]::ReadAllText($_.FullName).Contains($fakeToken) }).Count) $null

    # Fehler der Schnittstelle: Meldung nennt den Schritt, nie JWT oder Token.
    $script:GitHubAppTokenCache = @{}
    $msg = try { Get-GitHubAppToken -Slug 'example/repo' -Dir $dir -Rest { param($m, $u, $b) throw "kaputt $b" } -Now $now; '' } catch { $_.Exception.Message }
    Check 'fehler_nennt_schritt_ohne_jwt' ($msg -match 'Installation der App' -and $msg -notmatch '\beyJ') $msg
    $msg = try { Get-GitHubAppToken -Slug 'example/repo' -Dir $dir -Rest { param($m, $u, $b, $body) if ($u -like '*/installation') { [pscustomobject]@{ id = 1 } } else { throw "boom $fakeToken" } } -Now $now; '' } catch { $_.Exception.Message }
    Check 'fehler_beim_token_ohne_token' ($msg -match 'Installations-Token' -and -not $msg.Contains($fakeToken)) $msg

    # --- git: leerer Credential-Helfer, Kopfzeile, Token in keiner Fehlermeldung ---------------------------------------
    $gitArgs = Get-GitHubAppGitArgs
    Check 'git_leerer_credential_helfer' (($gitArgs -join ' ') -eq '-c credential.helper=') $gitArgs
    $envs = Get-GitHubAppGitEnv $fakeToken
    $basic = [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes("x-access-token:$fakeToken"))
    Check 'git_kopfzeile_nur_fuer_github' ($envs.GIT_CONFIG_KEY_0 -eq 'http.https://github.com/.extraheader' -and $envs.GIT_CONFIG_VALUE_0 -eq "AUTHORIZATION: basic $basic" -and $envs.GIT_TERMINAL_PROMPT -eq '0') $envs
    Check 'git_umgebung_ohne_leere_werte' (-not @($envs.Values | Where-Object { $_ -eq '' }).Count) $envs

    Clear-GitEnvironment
    $sb = Join-Path $root 'sb'; New-Item -ItemType Directory -Force $sb | Out-Null
    Initialize-GitSandbox $sb
    & git -C $sb config credential.helper 'store --file=nirgends'
    $saved = @{}; foreach ($k in $envs.Keys) { $saved[$k] = [Environment]::GetEnvironmentVariable($k); Set-Item "Env:$k" $envs[$k] }
    try {
        $helpers = @(& git -C $sb @gitArgs config --get-all credential.helper 2>$null)
        $header = "$(& git -C $sb @gitArgs config --get 'http.https://github.com/.extraheader')"
        # Abbruch mit Fehler: unerreichbares Ziel, git darf die Kopfzeile nicht ausgeben.
        $out = @(& git -C $sb @gitArgs push 'https://github.invalid/example/repo.git' 'HEAD:refs/heads/x' 2>&1 | ForEach-Object { "$_" }) -join "`n"
        $code = $LASTEXITCODE
    } finally { foreach ($k in $saved.Keys) { Set-Item "Env:$k" $saved[$k] } }
    # Ein leerer Eintrag leert die Liste der Helfer fuer alles danach (git-credential); der leere muss also der letzte sein.
    Check 'git_helferliste_endet_leer' ($helpers.Count -ge 2 -and $helpers[-1] -eq '') $helpers
    Check 'git_sieht_die_kopfzeile' ($header -eq "AUTHORIZATION: basic $basic") $null
    Check 'git_fehler_ohne_token' ($code -ne 0 -and $out -and -not $out.Contains($fakeToken) -and -not $out.Contains($basic)) $code
    $hidden = Hide-GitHubAppToken "x $fakeToken y $basic z" $fakeToken
    Check 'ausgabe_wird_geschwaerzt' ($hidden -eq 'x *** y *** z') $hidden
} finally {
    $rsa.Dispose()
    Remove-Item -Recurse -Force $root -ErrorAction SilentlyContinue
}
if ($script:failed) { Write-Host "github_app_test: $($script:failed) rot" -ForegroundColor Red } else { Write-Host 'github_app_test: gruen' -ForegroundColor Green }
exit $script:failed
