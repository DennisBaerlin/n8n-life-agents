#Requires -Version 7.6
# process_words.ps1 -- Woerter, an denen ein Satz ueber den Entwicklungs-Ablauf zu erkennen ist, und die Wissens-Pruefung eines
# Diffs. Dot-sourcen. Aufrufer: scripts/dev/notes_check.ps1 ($OwnerPhraseRx), scripts/dev/knowledge_check.ps1 und die Pruefung vor
# dem Einspielen (scripts/lib/sprint_evidence.ps1). Test: scripts/dev/knowledge_check_test.ps1, scripts/dev/notes_check_test.ps1.
#
# Zwei Netze: notes_check sucht breit nach Regeln und Freigaben ("darf", "erlaubt"); in Wissens-Dateien traefe das fast nur Technik
# ("NULL erlaubt"). Die Wissens-Pruefung nimmt darum nur $ProcessFlowRx: Owner, Hochladen und Einspielen, Pruefungen, Rollen.
# Gemeinsam sind nur die Owner-Wendungen ($OwnerPhraseRx, ohne Schalter: notes_check setzt (?i) vor seine ganze Liste).

. (Join-Path $PSScriptRoot 'process.ps1')

$OwnerPhraseRx = 'owner[- ]?(wort(laut)?|ja|ok)\b|\b(nach|auf) (seinem|meinem) (wort|ja)\b|\b(nach|ohne) rückfrage\b|\b(owner(''s)?|explicit) approval\b'

$ProcessFlowRx = '(?i)' + (@(
        $OwnerPhraseRx
        '\bowner-(freigabe|fenster|vermerk)|\b(wort|ja|okay|freigabe|zustimmung) des owners\b|\bowner (gibt|klärt|entscheidet|bestätigt)\b|erlauben-karte'
        '\bgit push\b|\bpushen\b|\bgepusht\b|\bhochladen\b|\bhochgeladen\b|\bmergen\b|\bgemergt\b|merge-karte|sammel-zweig|integrations-branch'
        'plan-reviewer|prüfstempel|datenschutz-prüfung|privacy-prüfung|laien-prüf|code-review|\bprüfung (plan|code|sicht|datenschutz|parität|recherche)\b'
        '\bunter-sessions?\b|\bsprint-leitung\b|\bsprint-lead\b|\bleitung\b|\barbeits-sessions?\b|\bsessions? (darf|dürfen|muss|müssen|soll|sollen|schreibt|startet|fragt|meldet|pusht|lädt)\b|\bclaude (darf|muss|soll|ruft|fragt|schreibt|startet|entscheidet|nie|bittet)\b'
    ) -join '|')

# Gilt die Wissens-Pruefung fuer diese Datei? Wissen laut Ablauf-Datei (knowledge) und nicht in der Zone: Dort gehoeren Regeln hin.
function Test-KnowledgePath([string]$Path, $Def) {
    $rx = @($Def.knowledge | Where-Object { $_ } | ForEach-Object { ConvertTo-CiGlobRegex $_ }) -join '|'
    if (-not $rx) { throw 'Ablauf-Datei ohne knowledge: Wissens-Pruefung nicht moeglich.' }
    return ($Path -match $rx -and -not (Test-ProtectedPath $Path $Def))
}

# Zeilen eines git diff -U0 -> je Datei hinzugefuegte (mit neuer Zeilennummer) und entfernte Zeilen. Gezaehlt wird nach den Zahlen
# im Hunk-Kopf: Eine hinzugefuegte Zeile, die selbst mit "++ " beginnt, steht im Diff als "+++ " und saehe sonst wie ein Datei-Kopf aus.
function ConvertFrom-KnowledgeDiff([string[]]$Lines) {
    $files = [ordered]@{}
    $cur = $null; $remOld = 0; $remNew = 0; $newNo = 0
    foreach ($l in $Lines) {
        if ($remOld -gt 0 -or $remNew -gt 0) {
            if ($l.StartsWith('-')) { $files[$cur].Removed.Add($l.Substring(1)); $remOld--; continue }
            if ($l.StartsWith('+')) { $files[$cur].Added.Add([pscustomobject]@{ Line = $newNo; Text = $l.Substring(1) }); $newNo++; $remNew--; continue }
            if ($l.StartsWith('\')) { continue }
            throw "Unerwartete Diff-Zeile in ${cur}: $l"
        }
        # Bei einem Pfad mit Leerzeichen haengt git an den Datei-Kopf einen Tabulator an. a/ und b/ setzt der Aufruf fest (diff.noprefix
        # oder diff.mnemonicPrefix in der git-Einstellung aenderten sie).
        if ($l.StartsWith('--- a/')) { $cur = $l.Substring(6).TrimEnd("`t") }
        elseif ($l.StartsWith('+++ b/')) { $cur = $l.Substring(6).TrimEnd("`t") }
        elseif ($l -match '^@@ -\d+(?:,(\d+))? \+(\d+)(?:,(\d+))? @@') {
            if (-not $cur) { throw 'Diff ohne Datei-Kopf vor dem ersten Hunk.' }
            if (-not $files.Contains($cur)) { $files[$cur] = [pscustomobject]@{ Added = [System.Collections.Generic.List[object]]::new(); Removed = [System.Collections.Generic.List[string]]::new() } }
            $remOld = if ($Matches[1]) { [int]$Matches[1] } else { 1 }
            $remNew = if ($Matches[3]) { [int]$Matches[3] } else { 1 }
            $newNo = [int]$Matches[2]
        } elseif ($l.StartsWith('diff --git ')) { $cur = $null }
    }
    return $files
}

function Get-KnowledgeWordKey([string]$Word) { return (($Word -replace '\s+', ' ').ToLowerInvariant()) }

# Funde = Ablauf-Woerter in hinzugefuegten Zeilen, die in den entfernten Zeilen derselben Datei nicht so oft vorkamen (Mengen-
# Vergleich je Wort): Ein umformulierter Satz, der sein Wort behaelt, bleibt still; ein neu hineingebrachtes Wort nicht.
# -Range a..b oder -Staged (gestagte Aenderung); $Def = Ablauf-Datei, deren Wissens- und Zonen-Liste gilt.
function Get-KnowledgeFindings {
    param([string]$RepoDir, [string]$Range, [switch]$Staged, $Def)
    if (-not $Def) { throw 'Get-KnowledgeFindings: Ablauf-Datei fehlt.' }
    if ([bool]$Range -eq [bool]$Staged) { throw 'Genau eines von -Range a..b und -Staged angeben.' }
    # [string[]]: Ein if gibt ein Ein-Element-Feld als Text zurueck, und @sel zerlegte einen Text in Zeichen.
    [string[]]$sel = if ($Staged) { '--cached' } else { $Range }
    $diff = @(& git -C $RepoDir -c core.quotepath=false diff -U0 --no-renames --no-color --no-ext-diff '--src-prefix=a/' '--dst-prefix=b/' @sel '--')
    if ($LASTEXITCODE -ne 0) { throw "git diff $($sel -join ' ') fehlgeschlagen (Exit $LASTEXITCODE)." }
    $out = [System.Collections.Generic.List[object]]::new()
    $files = ConvertFrom-KnowledgeDiff $diff
    foreach ($f in $files.Keys) {
        if (-not (Test-KnowledgePath $f $Def)) { continue }
        $removed = @{}
        foreach ($t in $files[$f].Removed) {
            foreach ($m in [regex]::Matches($t, $ProcessFlowRx)) { $k = Get-KnowledgeWordKey $m.Value; $removed[$k] = 1 + [int]$removed[$k] }
        }
        foreach ($a in $files[$f].Added) {
            foreach ($m in [regex]::Matches($a.Text, $ProcessFlowRx)) {
                $k = Get-KnowledgeWordKey $m.Value
                if ([int]$removed[$k] -gt 0) { $removed[$k]--; continue }
                $out.Add([pscustomobject]@{ File = $f; Line = $a.Line; Word = $m.Value })
            }
        }
    }
    return $out.ToArray()
}
