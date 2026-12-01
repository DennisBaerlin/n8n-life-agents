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
