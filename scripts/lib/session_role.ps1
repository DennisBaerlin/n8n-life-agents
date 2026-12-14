#Requires -Version 7.6
# session_role.ps1 -- Rolle einer Session fuer die Sperren, eine Quelle fuer alle Leser. Dot-sourcen; laedt nichts weiter.
#   Get-SessionRole -MainRoot <haupt-checkout> -SessionId <kennung>
#     -> Role, Lead, LeadIds, LeadClaim, LeadError, Reason
# Quellen im Haupt-Checkout, im Uebergang beide (es gilt die strengere Lesart; die alten fallen mit register_sub_session.ps1):
#   Leitung:          neu .claude/sprint/lead.json (Feld id, scripts/dev/sprint_lead.ps1)  |  alt Zeile 1 von .claude/lead_session.txt
#   Arbeits-Session:  neu Eintrag im Zustand "laeuft" mit dieser Kennung in einem Register .claude/sprint/s*.json (auch eines
#                     frueheren Sprints: eine abgestuerzte Leitung laesst ihre Pakete laufen)  |  alt eine Zeile von .claude/sub_sessions.txt
#   Operator:         Zeile 1 von .local/proxmox_operator_session.txt
# Felder:
#   LeadIds   alle Kennungen, die eine Leitungs-Quelle nennt (0, 1 oder 2).
#   Lead      die Leitung, nur wenn beide Quellen lesbar sind und nicht verschiedene Kennungen nennen; sonst $null. Fuer
#             Sperren "nur die Leitung darf": Bei $null und LeadIds oder LeadError darf es keine Session.
#   LeadClaim diese Kennung steht in einer Leitungs-Quelle. Fuer Sperren, die die Leitung zusaetzlich binden (Wache, Antwort,
#             Uebergabe): Sie gelten auch bei Widerspruch fuer jede genannte Kennung.
#   LeadError warum eine Leitungs-Quelle nicht lesbar ist (dann ist unbekannt, wer Leitung ist); leer sonst.
#   Role      work, wenn eine Quelle die Kennung als Arbeits-Session fuehrt (auch wenn sie zugleich Leitung waere: die Regeln der
#             Arbeits-Session sind die strengeren); lead nur mit Lead = Kennung; operator; sonst other.
#   Reason    alle Lese-Fehler und ein Widerspruch der Leitungs-Quellen, sonst leer.
# Wirft nie. Unlesbar (kaputtes JSON, Ordner statt Datei) zaehlt nicht als "keine Datei": Es setzt LeadError bzw. Reason.
# Ablage der neuen Quellen wie scripts/lib/sprint_start.ps1 (Get-SprintDir, Read-SprintText); geladen wird jene Datei nicht, weil
# jede Sperre diese hier je Werkzeug-Aufruf laedt. Gleichlauf belegt scripts/dev/session_role_test.ps1 (schreibt mit sprint_start.ps1).
#   Get-TestOnlySwitchReason -Switch <name> -MainRoot <ziel-ordner> (-ScriptRoot <ordner des Skripts> | -OwnRepo) -Instead <text>
#     -> $null im Testbetrieb, sonst die Meldung; der Aufrufer schreibt sie auf stderr und endet mit Exit 2. Ob der Schalter
#        benutzt ist, entscheidet der Aufrufer (Kennung ungleich CLAUDE_CODE_HOST_SESSION_ID, Lauf-Datei gesetzt).

function Assert-SessionRoleNoDir([string]$Path) {
    # Ein Ordner an der Stelle ist kaputt, nicht "keine Datei": sonst gaebe eine verbogene Ablage still frei.
    if ([System.IO.Directory]::Exists($Path)) { throw "$Path ist ein Ordner" }
}

function Read-SessionRoleText([string]$Path) {
    Assert-SessionRoleNoDir $Path
    if (-not [System.IO.File]::Exists($Path)) { return $null }
    # FileShare Delete: Das Register wird atomar ersetzt (Write-SprintFile); ein offener Leser darf das nicht verhindern.
    $fs = [System.IO.FileStream]::new($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read,
        [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete)
    try { return [System.IO.StreamReader]::new($fs, [System.Text.UTF8Encoding]::new($false)).ReadToEnd() } finally { $fs.Dispose() }
}

function Read-SessionRoleLines([string]$Path) {
    $t = Read-SessionRoleText $Path
    if ($null -eq $t) { return @() }
    return @($t -split '\r?\n' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
}

function Get-SessionRole([string]$MainRoot, [string]$SessionId) {
    $reasons = [System.Collections.Generic.List[string]]::new()
    $leadErrors = [System.Collections.Generic.List[string]]::new()
    $ids = [System.Collections.Generic.List[string]]::new()
    $isWork = $false; $isOperator = $false
    if ($MainRoot) {
        $claude = Join-Path $MainRoot '.claude'
        $dir = Join-Path $claude 'sprint'
        try {
            $t = Read-SessionRoleText (Join-Path $dir 'lead.json')
            if ($null -ne $t) { $l = $t | ConvertFrom-Json -DateKind String; if ($l -and $l.id) { $ids.Add([string]$l.id) } }
        } catch { $leadErrors.Add("Anmeldung .claude/sprint/lead.json nicht lesbar: $($_.Exception.Message)") }
        try {
            $old = @(Read-SessionRoleLines (Join-Path $claude 'lead_session.txt'))
            if ($old.Count -and -not $ids.Contains($old[0])) { $ids.Add($old[0]) }
        } catch { $leadErrors.Add(".claude/lead_session.txt nicht lesbar: $($_.Exception.Message)") }
        foreach ($e in $leadErrors) { $reasons.Add($e) }
        if ($ids.Count -gt 1) { $reasons.Add("Leitungs-Quellen widersprechen sich ($($ids -join ' / ')): keine gilt als Leitung") }

        if ($SessionId) {
            try { if (@(Read-SessionRoleLines (Join-Path $MainRoot '.local\proxmox_operator_session.txt'))[0] -ceq $SessionId) { $isOperator = $true } }
            catch { $reasons.Add("Operator-Datei nicht lesbar: $($_.Exception.Message)") }
            try { if (@(Read-SessionRoleLines (Join-Path $claude 'sub_sessions.txt')) -ccontains $SessionId) { $isWork = $true } }
            catch { $reasons.Add(".claude/sub_sessions.txt nicht lesbar: $($_.Exception.Message)") }
            try { Assert-SessionRoleNoDir $dir } catch { $reasons.Add($_.Exception.Message) }
            if (-not $isWork -and [System.IO.Directory]::Exists($dir)) {
                foreach ($f in [System.IO.Directory]::GetFiles($dir, 's*.json')) {
                    try { $reg = (Read-SessionRoleText $f) | ConvertFrom-Json -DateKind String }
                    catch { $reasons.Add("Register $([System.IO.Path]::GetFileName($f)) nicht lesbar: $($_.Exception.Message)"); continue }
                    if (@($reg.pakete | Where-Object { $_ -and "$($_.state)" -ceq 'laeuft' -and "$($_.session)" -ceq $SessionId }).Count) { $isWork = $true; break }
                }
            }
        }
    }
    $lead = if ($ids.Count -eq 1 -and -not $leadErrors.Count) { $ids[0] } else { $null }
    $role = if ($isWork) { 'work' } elseif ($SessionId -and $lead -ceq $SessionId) { 'lead' } elseif ($isOperator) { 'operator' } else { 'other' }
    return [pscustomobject]@{
        Role = $role; Lead = $lead; LeadIds = @($ids); LeadClaim = [bool]($SessionId -and $ids.Contains($SessionId))
        LeadError = ($leadErrors -join '; '); Reason = ($reasons -join '; ')
    }
}

# Gemeinsame git-Verwaltung von $Dir oder $null; nur lesend, mit geleerten Umlenk-Variablen (unter einem Commit-Haken zeigte
# GIT_DIR sonst auf das Repo des Commits, nicht auf $Dir).
function Get-SessionRoleCommonDir([string]$Dir) {
    $p = Get-SessionRoleGitPaths $Dir
    if ($p) { return $p[0] } else { return $null }
}

# Gemeinsame git-Verwaltung und Haupt-Ordner von $Dir (@(common, toplevel)) oder $null, beide aus git: So vergleicht git-Pfad mit
# git-Pfad (ein Temp-Ordner in Kurzschreibweise wie RUNNER~1 waere gegen GetFullPath sonst verschieden).
function Get-SessionRoleGitPaths([string]$Dir) {
    $redirect = 'GIT_DIR', 'GIT_WORK_TREE', 'GIT_INDEX_FILE', 'GIT_COMMON_DIR', 'GIT_OBJECT_DIRECTORY', 'GIT_ALTERNATE_OBJECT_DIRECTORIES', 'GIT_NAMESPACE'
    $saved = @{}; foreach ($n in $redirect) { $saved[$n] = [Environment]::GetEnvironmentVariable($n); Set-Item "Env:$n" $null }
    try { $c = @(& git -C $Dir rev-parse --path-format=absolute --git-common-dir --show-toplevel 2>$null); $code = $LASTEXITCODE }
    catch { $code = 1 }
    finally { foreach ($n in $redirect) { Set-Item "Env:$n" $saved[$n] } }
    $c = @($c | ForEach-Object { "$_".Trim() } | Where-Object { $_ })
    if ($code -ne 0 -or $c.Count -ne 2) { return $null }
    return $c
}

# Testbetrieb: -MainRoot liegt im Temp-Ordner und, mit -ScriptRoot, weder im Haupt-Ordner des Skript-Repos noch in einem Repo mit
# dessen git-Verwaltung (auch kein Arbeitsordner davon). Ist das Skript-Repo nicht lesbar, gibt es keinen Testbetrieb.
# -OwnRepo statt -ScriptRoot: Das Skript liegt im geprueften Repo -MainRoot selbst (main_push_guard; der Test kopiert es in ein
# Wegwerf-Repo). Dann muss -MainRoot ein eigenstaendiges Repo sein (git-Verwaltung = <Haupt-Ordner>/.git): Ein per
# "git worktree add" unter Temp angelegter Arbeitsordner des echten Repos teilt dessen Haken und startet dort die Kopie im
# Temp-Ordner. Ein voller Klon mit von Hand eingerichteten Haken ist Absicht und endet am Tor bei GitHub.
# Die Meldung nennt bewusst nicht, was Testbetrieb ist: Eine abgelehnte Session soll daraus keinen Umweg lesen.
function Get-TestOnlySwitchReason([string]$Switch, [string]$MainRoot, [string]$ScriptRoot, [string]$Instead, [switch]$OwnRepo) {
    $msg = "-$Switch abgelehnt: $Instead Der Schalter gilt nur fuer Tests in einem Wegwerf-Repo."
    if (-not $MainRoot) { return $msg }
    $sep = [System.IO.Path]::DirectorySeparatorChar
    $cmp = if ($IsWindows) { [System.StringComparison]::OrdinalIgnoreCase } else { [System.StringComparison]::Ordinal }
    $norm = { param($p) [System.IO.Path]::GetFullPath($p).TrimEnd('\', '/') + $sep }
    $target = & $norm $MainRoot
    $temps = @(@([System.IO.Path]::GetTempPath(), $env:TEMP, $env:TMP) | Where-Object { $_ } | ForEach-Object { & $norm $_ })
    if (-not @($temps | Where-Object { $target.Length -gt $_.Length -and $target.StartsWith($_, $cmp) }).Count) { return $msg }
    if ($OwnRepo) {
        $p = Get-SessionRoleGitPaths $MainRoot
        if (-not $p -or -not [string]::Equals((& $norm $p[0]), (& $norm (Join-Path $p[1] '.git')), $cmp)) { return $msg }
        return $null
    }
    if (-not $ScriptRoot) { return $msg }
    $own = Get-SessionRoleCommonDir $ScriptRoot
    if (-not $own) { return $msg }
    if ($target.StartsWith((& $norm (Split-Path $own -Parent)), $cmp)) { return $msg }
    $t = Get-SessionRoleCommonDir $MainRoot
    if ($t -and [string]::Equals((& $norm $t), (& $norm $own), $cmp)) { return $msg }
    return $null
}
