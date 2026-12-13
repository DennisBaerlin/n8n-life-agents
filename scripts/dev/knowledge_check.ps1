#Requires -Version 7.6
# knowledge_check.ps1 -- haelt neue Saetze zum Entwicklungs-Ablauf in Wissens-Dateien an (knowledge in config/process.json, ohne die
# Dateien der geschuetzten Zone): Regeln gehoeren in die Zone, Wissen verweist nur. Erkannt wird ein Ablauf-Wort
# ($ProcessFlowRx in scripts/lib/process_words.ps1) in einer hinzugefuegten Zeile, das in den entfernten Zeilen derselben Datei
# nicht so oft stand; ein umformulierter Satz, der sein Wort behaelt, bleibt still. Ein Satz ohne Ablauf-Wort faellt nicht auf.
# Gemeldet: Datei, Zeile, Wort. Nur lesend, im Repo des aktuellen Ordners.
# Usage: .\scripts\dev\knowledge_check.ps1 -Range <a>..<b>
#        .\scripts\dev\knowledge_check.ps1 -Staged
#        -ProcessFile nur fuer den Test (scripts/dev/knowledge_check_test.ps1).
# Exit-Code 0 = kein Fund; sonst Zahl der Funde (hoechstens 125); 126 = Fehlbedienung.
param([string]$Range, [switch]$Staged, [string]$ProcessFile)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\process_words.ps1')

try {
    $def = if ($ProcessFile) { Get-ProcessDef $ProcessFile } else { Get-ProcessDef }
    $f = @(Get-KnowledgeFindings -RepoDir (Get-Location).Path -Range $Range -Staged:$Staged -Def $def)
} catch {
    [Console]::Error.WriteLine($_.Exception.Message)
    exit 126
}
foreach ($x in $f) { Write-Output "$($x.File):$($x.Line) Ablauf-Wort '$($x.Word)': gehört in die geschützte Zone; hier nur verweisen." }
if ($f.Count) { Write-Output "knowledge_check: $($f.Count) Funde" }
exit ([math]::Min($f.Count, 125))
