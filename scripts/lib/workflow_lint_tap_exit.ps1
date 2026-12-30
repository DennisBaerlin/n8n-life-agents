#Requires -Version 7.6
# Dot-gesourct von scripts/workflow_lint.ps1 (nutzt dessen Check, Get-AllWfFiles, $Utf8NoBom): Waechter des Knopf-Ausgangs
# (docs/reference/packages.md *Knopf-Ausgang*) ueber die Quellen des Dienstes. Die Logik von Listen und Markieren prueft provisioning/kern/test.
. (Join-Path $PSScriptRoot 'config_reads.ps1')
$kernCore = @(Get-KernSources (Join-Path $RepoRoot 'packages\core'))
Write-Host ""
Write-Host "Knopf-Ausgang (Dienst kern):"

# Verstoesse der Quellen (Get-KernSources von core; leer = ok).
#   1. jeder feste Arm (FIXED) ruft .mark(, ebenso registryTap in dispatch.ts;
#   2. auf jede Quittung (.ack( bzw. .answerCallback() in callbacks/ folgt .mark( vor dem naechsten return; ausgenommen der fremde Absender
#      (handleCallback) und die Definition von ack (makeTap);
#   3. Quittungen und Aenderungen an gesendeten Nachrichten gibt es nur in den Dateien der zwei Listen.
$kernAnswerFiles = 'ingress/callbacks/dispatch.ts', 'ingress/callbacks/fixed.ts', 'ingress/callbacks/onboarding.ts', 'tap.ts', 'ingress/ingress.ts', 'ingress/poll.ts'   # tap = Bestaetigungskarte (markiert park.ts), ingress und poll = Tipp in einer Gruppe
$kernEditFiles = 'ingress/callbacks/mark.ts', 'park.ts', 'ingress/due_prompt.ts'   # Ausgang, Ausgang der Bestaetigungskarte, veraltete Karten
function Get-KernTapExitViolation($Files) {
    $v = @(); $blocks = @{}; $arms = @()
    foreach ($f in $Files) {
        $rel = $f.Rel -replace '^provisioning/kern/src/', ''; $mask = Get-TsMask $f.Text
        if ($mask -cmatch '\.answerCallback\b|\.ack\(' -and $kernAnswerFiles -cnotcontains $rel) { $v += "$($f.Rel): Quittung liegt neben dem Knopf-Ausgang" }
        if ($mask -cmatch '\.edit(Text|Caption|Buttons)\b' -and $kernEditFiles -cnotcontains $rel) { $v += "$($f.Rel): aendert eine gesendete Nachricht neben dem Knopf-Ausgang" }
        if ($rel -cnotmatch '^ingress/callbacks/(dispatch|fixed|onboarding)\.ts$') { continue }
        foreach ($b in ($mask -split '(?m)^(?=(?:export )?(?:async function|function|const) \w)')) {
            $name = [regex]::Match($b, '^(?:export )?(?:async function|function|const) (\w+)').Groups[1].Value; $blocks[$name] = $b
            if ($name -cin 'handleCallback', 'makeTap') { continue }
            foreach ($a in [regex]::Matches($b, '\.(?:ack|answerCallback)\(')) {
                if (($b.Substring($a.Index) -split '\breturn\b', 2)[0] -cnotmatch '\.mark\(') { $v += "$rel, ${name}: Quittung ohne Markieren" }
            }
        }
        if ($rel -clike '*/fixed.ts') { $arms = @(Get-KernFixedArms $f.Text) }
    }
    if (-not $arms.Count) { $v += 'callbacks/fixed.ts: keine festen Arme gefunden' }
    foreach ($a in $arms) { if ("$($blocks[$a.Fn])" -cnotmatch '\.mark\(') { $v += "fester Arm '$($a.Prefix)' ohne Markieren" } }
    if ("$($blocks['registryTap'])" -cnotmatch '\.mark\(') { $v += 'registryTap ohne Markieren' }
    return ,$v
}
$kv = if ($kernCore.Count) { Get-KernTapExitViolation $kernCore } else { ,@('keine Quellen des Dienstes gefunden') }
$kv | ForEach-Object { Write-Host "    $_" -ForegroundColor DarkGray }
Check 'Knopf-Ausgang im Dienst: jeder Tipp-Weg markiert, Quittungen und Aenderungen nur an ihrem Ort' { $kv.Count -eq 0 }
# Gegenprobe an erfundenen Quellen: sauber still, sonst je genau ein Verstoss.
$kFixed = "const X = [['nein', 1]];`nasync function ok(t) {`n  await t.ack('');`n  await t.mark('choice');`n}`nconst sw = (on) => async (t) => {`n  if (!on) { await t.ack('x'); await t.mark('plain'); return; }`n  await t.mark('choice');`n};`nexport const FIXED = new Map([`n  ['zza', ok], ['zzb', sw(true)],`n]);"
$kDispatch = "export async function handleCallback(c, d) {`n  await d.tg.answerCallback(c.id);`n  return undefined;`n}`nconst ROUTES = [];`nasync function registryTap(t) {`n  await t.ack('');`n  if (t.x) await t.mark('choice');`n  return undefined;`n}"
$kRun = { param($Fix, $Dis, $Extra, $ExtraText) (Get-KernTapExitViolation @(@{ Rel = 'provisioning/kern/src/ingress/callbacks/fixed.ts'; Text = $Fix }, @{ Rel = 'provisioning/kern/src/ingress/callbacks/dispatch.ts'; Text = $Dis }, @{ Rel = $Extra; Text = $ExtraText })) -join ' | ' }
$kGot = @(
    (& $kRun $kFixed $kDispatch 'provisioning/kern/src/ingress/callbacks/mark.ts' 'd.tg.editText(1);')
    (& $kRun $kFixed.Replace("await t.mark('plain'); ", '') $kDispatch 'x.ts' '')
    (& $kRun $kFixed.Replace("['zzb', sw(true)]", "['zzb', sw(true)], ['zzc', async (t) => {}]") $kDispatch 'x.ts' '')
    (& $kRun $kFixed ($kDispatch -replace "if \(t\.x\) await t\.mark\('choice'\);", '') 'x.ts' '')
    (& $kRun $kFixed $kDispatch 'packages/core/kern/tools/x.ts' 'ctx.tg.answerCallback(id);')   # lint-ignore: erfundener Pfad
    (& $kRun $kFixed $kDispatch 'provisioning/kern/src/ingress/callbacks/handoff.ts' "await t.ack('');")
    (& $kRun $kFixed $kDispatch 'provisioning/kern/src/ingress/help.ts' 'd.tg.editCaption(1);')) -join "`n"
$kWant = @(
    ''
    'ingress/callbacks/fixed.ts, sw: Quittung ohne Markieren'
    "fester Arm 'zzc' ohne Markieren"
    'ingress/callbacks/dispatch.ts, registryTap: Quittung ohne Markieren | registryTap ohne Markieren'
    'packages/core/kern/tools/x.ts: Quittung liegt neben dem Knopf-Ausgang'   # lint-ignore: erfundener Pfad
    'provisioning/kern/src/ingress/callbacks/handoff.ts: Quittung liegt neben dem Knopf-Ausgang'
    'provisioning/kern/src/ingress/help.ts: aendert eine gesendete Nachricht neben dem Knopf-Ausgang') -join "`n"
if ($kGot -cne $kWant) { Write-Host "    $kGot" -ForegroundColor DarkGray }
Check 'Knopf-Ausgang im Dienst Gegenprobe: fehlendes Markieren, unlesbarer Arm, Quittung und Aenderung daneben -> je rot' { $kGot -ceq $kWant }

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
