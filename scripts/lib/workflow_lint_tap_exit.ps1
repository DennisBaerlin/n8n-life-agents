#Requires -Version 7.6
# Dot-gesourct von scripts/workflow_lint.ps1 (nutzt dessen Check, Get-AllWfFiles, $Utf8NoBom). Den Knopf-Ausgang im Dienst prueft
# contract_lint (44).
Write-Host ""
Write-Host "Knopf-Ausgang in n8n:"
# In n8n aendert nur das Neu-Zeichnen veralteter Karten ohne Tipp eine gesendete Nachricht; Quittungen: Get-KernOnlyNode.
$editAllow = Get-LintAllowNames 'workflow_lint' 'editAllow'
$editBad = @(foreach ($wfF in (Get-AllWfFiles)) {
    $w = [System.IO.File]::ReadAllText($wfF.FullName, $Utf8NoBom) | ConvertFrom-Json
    foreach ($n in @($w.nodes)) {
        if ("$($n.parameters.operation)" -eq 'editMessageText' -and $editAllow -notcontains "$($w.name)|$($n.name)") { "$($w.name): $($n.name)" }
    }
})
$editBad | ForEach-Object { Write-Host "    $_" -ForegroundColor DarkGray }
Check 'Knopf-Ausgang: editMessageText in n8n nur fuer veraltete Karten' { $editBad.Count -eq 0 }
