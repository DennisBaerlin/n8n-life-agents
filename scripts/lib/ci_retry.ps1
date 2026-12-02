#Requires -Version 7.6
# ci_retry.ps1 -- Wiederholung fuer die Netz-Schritte der CI (scripts/ci_download.ps1, scripts/ci_prek_shard.ps1). Dot-sourcen.
# Invoke-CiRetry -What <Text> [-Attempts 5] [-DelaySec 5] { Befehl } -> Ausgabe des erfolgreichen Versuchs. Wirft der Block in
# jedem Versuch, wirft die letzte Meldung weiter; die Pause verdoppelt sich je Versuch. Ein natives Programm wirft nicht selbst:
# der Block prueft den Exit-Code.
function Invoke-CiRetry {
    param([Parameter(Mandatory)][string]$What, [Parameter(Mandatory)][scriptblock]$Action, [int]$Attempts = 5, [double]$DelaySec = 5)
    for ($i = 1; ; $i++) {
        try {
            # Erst sammeln: ein abgebrochener Versuch darf keine Teil-Ausgabe hinterlassen.
            $out = @(& $Action)
            return $out
        } catch {
            if ($i -ge $Attempts) { throw }
            $wait = $DelaySec * [math]::Pow(2, $i - 1)
            Write-Host "::warning title=Download-Wiederholung::$What scheiterte (Versuch $i von $Attempts), neuer Versuch in $wait s: $($_.Exception.Message)"
            Start-Sleep -Milliseconds ([int]($wait * 1000))
        }
    }
}

# --- Abbilder holen und bauen: kurzer Aussetzer von Spiegel oder Registry ---------------------------------------------------------
# Die PowerShell-Seite von scripts/ci/net_retry.sh (gleiche Regel, gleiche Netzzeilen); der Verbund selbst nutzt _rt_retry
# (provisioning/lib/runtime.sh). Bei einem Spiegel meldet Docker nur den Rueckfall auf den gesperrten Docker Hub, nie den Grund
# des Spiegels: darum steht am Ende einer gescheiterten Wiederholung der Spiegel-Zustand (scripts/ci/hub_mirror.sh status) im Log.
# Der Test selbst wird nie wiederholt, nur das Laden davor (Install-DockerImage) bzw. ein Bau, dessen Ausgabe eine Netzzeile traegt.
$script:CiNetPattern = '(?i)refused|toomanyrequests|timeout|timed out|no such host|reset by peer|unauthorized|unexpected eof|tls handshake|bad gateway|service unavailable|could not resolve|failed to resolve|failed to fetch anonymous token|connection reset|network is unreachable|registry-1\.docker\.io|index\.docker\.io'

# Write-CiMirrorStatus -- Zustand des Spiegels ins Log (nur auf einem GitHub-Runner mit bash; sonst nichts).
function Write-CiMirrorStatus {
    if ($env:GITHUB_ACTIONS -ne 'true') { return }
    $bash = Get-Command bash -ErrorAction SilentlyContinue
    $script = Join-Path $PSScriptRoot '..\ci\hub_mirror.sh'
    if ($bash -and (Test-Path $script)) { & $bash.Source $script status 2>&1 | ForEach-Object { Write-Host "$_" } }
}

# Invoke-DockerNetRetry -What <Text> -Run { ... } [-Tries 4] [-DelaySec 10] -- ein Schritt, der Abbilder holt oder baut, bei kurzem
# Netz- oder Spiegel-Fehler wiederholt: $Run liefert { Code; Tail } (Tail = Ende der Fehlerausgabe). Wiederholt wird nur bei
# Code <> 0 UND einer Netzzeile im Tail; ein echter Fehler (Baufehler, Testfehler) endet sofort. Die Pause waechst (DelaySec,
# 2x, 3x ...). Nach dem letzten Versuch bleibt es rot: das Ergebnis des letzten Versuchs kommt unveraendert zurueck.
function Invoke-DockerNetRetry {
    param([Parameter(Mandatory)][string]$What, [Parameter(Mandatory)][scriptblock]$Run, [int]$Tries = 4, [double]$DelaySec = 10)
    for ($try = 1; ; $try++) {
        $r = & $Run
        # Was wiederholt wurde, bleibt im Log sichtbar: auch ein Erfolg beim zweiten Mal und ein anderer Fehler beim zweiten Mal.
        if ($r.Code -eq 0) {
            if ($try -gt 1) { Write-Host "::notice title=Netz-Wiederholung::$What gelang nach $($try - 1) Wiederholung(en)" }
            return $r
        }
        if ("$($r.Tail)" -notmatch $script:CiNetPattern) {
            if ($try -gt 1) { Write-Host "::warning title=Netz-Wiederholung::$What scheiterte nach $($try - 1) Wiederholung(en) mit einem anderen Fehler (kein Netzfehler) - Exit $($r.Code)" }
            return $r
        }
        $cause = @("$($r.Tail)" -split "`r?`n" | Where-Object { $_ -match $script:CiNetPattern } | Select-Object -First 1)[0]
        if ($try -ge $Tries) {
            Write-Host "::error title=Netzfehler::$What nach $Tries Versuchen nicht geklappt (erste Netzzeile: $("$cause".Trim()))"
            Write-CiMirrorStatus
            return $r
        }
        $wait = $DelaySec * $try
        Write-Host "  [WARN] $What : Netzfehler (Versuch $try/$Tries; Meldung: $("$cause".Trim())) - neuer Versuch in $wait s."
        Start-Sleep -Milliseconds ([int]($wait * 1000))
    }
}

# Install-DockerImage <abbild> [-Tries 5] [-DelaySec 10] -- das Abbild lokal bereitstellen, bevor ein Test-Lauf es braucht: fehlt es,
# `docker pull` mit Wiederholung bei Netzzeilen. Der Lauf danach (`docker run`) findet es lokal; sein Exit-Code und seine Ausgabe
# bleiben die des Tests. Scheitert das Laden am Ende, wirft die Funktion mit der Ausgabe von docker pull.
function Install-DockerImage {
    param([Parameter(Mandatory)][string]$Image, [int]$Tries = 5, [double]$DelaySec = 10)
    $null = & docker image inspect $Image 2>&1
    if ($LASTEXITCODE -eq 0) { return }
    $r = Invoke-DockerNetRetry -What "docker pull $Image" -Tries $Tries -DelaySec $DelaySec -Run {
        $o = (& docker pull -q $Image 2>&1 | Out-String)
        [pscustomobject]@{ Code = $LASTEXITCODE; Tail = $o }
    }
    if ($r.Code -ne 0) { throw "docker pull $Image fehlgeschlagen (Exit $($r.Code)): $($r.Tail)" }
}
