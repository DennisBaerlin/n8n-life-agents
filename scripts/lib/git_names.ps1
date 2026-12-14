#Requires -Version 7.6
# git_names.ps1 -- der eine Leser fuer geaenderte Dateinamen aus git: roh per -z, nur an NUL geteilt. Ohne -z setzt git Namen mit ",
# \ oder Steuerzeichen in Anfuehrungszeichen mit Escapes (auch mit core.quotepath=off), die pwsh-Ausgabe teilt an \r und dekodiert in
# der Konsolen-Codepage; jeder Pfad-Filter verfehlte solche Namen still. Nutzer: Check rule-changes (rule_changes.ps1), Pflicht-Laeufe
# (ci_required_run.ps1, integ_culprit), main-Push-Sperre (main_push.ps1), Suiten-Auswahl (ci_affected_suites.ps1). Dot-sourcen; laedt
# nichts nach (Sperren laden keine allgemeinen Helfer). Tests: rule_changes_test, ci_required_run_test, main_push_guard_test,
# ci_suite_paths_lint_test.

# Bytes von `git diff --name-only -z` fuer $Range (ein oder zwei Staende, auch mit -- und Pfadangabe) im aktuellen Ordner, ueber
# --output in eine Datei statt ueber die pwsh-Ausgabe. Teilen an NUL: ConvertFrom-RuleNameList. Wirft bei Exit-Code != 0.
function Get-GitDiffNameBytes([Parameter(Mandatory)][string[]]$Range) {
    $out = [System.IO.Path]::GetTempFileName()
    try {
        & git -c core.quotepath=off diff --no-ext-diff --no-textconv --no-renames --name-only -z "--output=$out" @Range
        if ($LASTEXITCODE -ne 0) {
            # Die Meldung nennt nur die Staende vor --, keinen Dateinamen der Anfrage (fremder Text).
            $i = [Array]::IndexOf($Range, '--'); $revs = @($Range | Select-Object -First $(if ($i -ge 0) { $i } else { $Range.Count }))
            throw "git diff --name-only $($revs -join ' ') failed"
        }
        return , [System.IO.File]::ReadAllBytes($out)
    } finally { Remove-Item -LiteralPath $out -Force -ErrorAction SilentlyContinue }
}

# Namen aus `git ... --name-only -z`, streng als UTF-8 und ohne BOM-Erkennung (ReadAllText schnitte ein U+FEFF am Anfang ab).
# -> @{ Ok; NotUtf8 } (Listen). Ein Name ohne gueltiges UTF-8 steht locker gelesen (U+FFFD) in NotUtf8: So koennte er mit einem
# echten U+FFFD-Namen zusammenfallen, und eine Datei bliebe ungezeigt; der Aufrufer entscheidet, ob das eine Regel-Datei trifft.
# Eine gueltige Liste liest ein .NET-Aufruf; nur eine Liste mit ungueltigem Namen geht Name fuer Name (PowerShell-Schritte, langsam).
function ConvertFrom-RuleNameList([byte[]]$Bytes) {
    $ok = [System.Collections.Generic.List[string]]::new(); $bad = [System.Collections.Generic.List[string]]::new()
    $strict = [System.Text.UTF8Encoding]::new($false, $true); $loose = [System.Text.UTF8Encoding]::new($false, $false)
    $all = try { $strict.GetString($Bytes) } catch [System.Text.DecoderFallbackException] { $null }
    if ($null -ne $all) {
        $ok.AddRange([string[]]$all.Split([char]0, [StringSplitOptions]::RemoveEmptyEntries))
        return [pscustomobject]@{ Ok = $ok; NotUtf8 = $bad }
    }
    $s = 0
    while ($s -lt $Bytes.Length) {
        $e = [Array]::IndexOf($Bytes, [byte]0, $s); if ($e -lt 0) { $e = $Bytes.Length }
        if ($e -gt $s) {
            $name = try { $strict.GetString($Bytes, $s, $e - $s) } catch [System.Text.DecoderFallbackException] { $null }
            if ($null -eq $name) { $bad.Add($loose.GetString($Bytes, $s, $e - $s)) } else { $ok.Add($name) }
        }
        $s = $e + 1
    }
    return [pscustomobject]@{ Ok = $ok; NotUtf8 = $bad }
}

# Geaenderte Dateien zwischen zwei Staenden fuer einen Pfad-Filter, im aktuellen Ordner. -> @{ Ok; Files }; Ok = $false (mit Warnung),
# wenn git scheitert: Der Aufrufer entscheidet dann (Pruef-Teil laeuft, Sperre nicht pruefbar).
function Get-GitChangedFiles([Parameter(Mandatory)][string[]]$Range) {
    try { $bytes = Get-GitDiffNameBytes $Range }
    catch { Write-Warning "Geaenderte Dateien nicht lesbar: $($_.Exception.Message)"; return [pscustomobject]@{ Ok = $false; Files = @() } }
    return [pscustomobject]@{ Ok = $true; Files = ConvertTo-CiChangedFiles $bytes }
}

# Namen fuer den Pfad-Filter: Auch ein Name ohne gueltiges UTF-8 zaehlt, locker gelesen (U+FFFD); sein Ordner bleibt lesbar und
# trifft den Pfad-Filter.
function ConvertTo-CiChangedFiles([byte[]]$Bytes) {
    $n = ConvertFrom-RuleNameList $Bytes
    return , [string[]]@($n.Ok; $n.NotUtf8)
}
