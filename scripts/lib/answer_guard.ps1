#Requires -Version 7.6
# answer_guard.ps1 -- Antwort-Regeln der Leit-Session an den Owner (Owner-Charta 8): Was der Owner tun soll, bekommt er zum
# Anklicken. (1) Nennt die Antwort einen Owner-Befehl, steht er in einem eigenen einzeiligen ```powershell-Block (die App setzt
# dort den Play-Knopf). (2) Verweist sie auf eine Vorschau, hat derselbe Zug sie geoeffnet (Artifact publish/open oder
# SendUserFile); ein Link allein zeigt nichts. (3) Kuendigt die Antwort Warten an (oder laeuft auf GitHub ein Lauf auf integ/*,
# main oder einem Tag), muss eine lebende BEGRENZTE Wache dieser Session den Zug wieder wecken: check_ci_status.ps1 -Wait, der Starter
# scripts/dev/watch_bounded.ps1 (beide setzen ihre Frist von hoechstens 15 min auf eigener Uhr durch) oder ein ScheduleWakeup bis 900 s;
# sonst steht die Arbeit, bis der Owner nachfragt. Laufende Arbeit (Bau, Suite), gh run watch, eigene Schleifen und session_watch -Follow
# zaehlen nie als Wache (Erkennung: .claude/hooks/lib/wait_bound.ps1, dieselbe wie in der Start-Sperre .claude/hooks/enforce_wait_bound.ps1). (4) Steht unter "Wartet auf dich" ein echter Punkt (nicht "nichts"), schickt derselbe Zug eine Karte
# (AskUserQuestion) oder PushNotification: Am Handy (Remote Control) loest reiner Text keine Benachrichtigung aus, die Frage bleibt
# liegen. Die erste Meldung bleibt Pflicht; derselbe Punkt (normalisierter Text) verlangt in den Folgezuegen keine neue, bis er sich
# aendert oder 2 Stunden um sind (Merker je Session, Datei $MemoFile; fehlt er oder ist er kaputt, gilt die strenge Regel). (5) Release signieren und das Live-Update spielt die Leitung selbst (docs/reference/sessions.md *Stehende Freigaben*):
# steht sign_release.ps1 oder `lifeagents update` in einem ```powershell-Block oder unter "Wartet auf dich", haelt der Zug an.
# (6) Der Play-Knopf steht im Schlusstext: Text vor einem Werkzeug-Aufruf klappt die App ein. Ein powershell-Block mit Owner-Befehl
# weiter oben im Zug, ein Fenster oder Befehl unter "Wartet auf dich" und ein Verweis auf einen frueheren Befehl ("steht darueber",
# "von eben") brauchen den Block darum noch einmal nach dem letzten Werkzeug-Aufruf, in jedem Zug.
# Abweichung nur mit Begruendung im Bericht.
# Getrennt vom Hook (scripts/dev/answer_guard.ps1), damit scripts/dev/answer_guard_test.ps1 erfundene Protokolle prueft. Dot-sourcen.
. (Join-Path $PSScriptRoot 'github_runs.ps1')
. (Join-Path $PSScriptRoot '..\..\.claude\hooks\lib\wait_bound.ps1')

# Owner-Befehle: Repo-Skripte, die Fenster des Owners, das Aufheben der Push-Sperre, die Verwaltung der Installation.
$script:AnswerCommandRx = '(?i)((?:[A-Za-z]:\\[^''"\s`]*?|\.)\\scripts\\[\w\\.-]+\.ps1|grant_\w+_window(\.ps1)?|set_no_push(\.ps1)?\s+-Off|\blifeagents\s+[a-z][\w-]*)'
# Regel 1: Der Play-Knopf tippt den Block in ein Terminal, dessen Ordner offen ist; ein relativer Pfad (.\scripts\...) scheitert dort
# oder braucht einen zweiten Block zum Ordnerwechsel. Owner-Bloecke tragen darum den vollen Pfad: & 'C:\...\scripts\x.ps1'.
$script:AnswerRelativeScriptRx = '(?i)(^|[\s;&(])\.\\scripts\\'
$script:AnswerPreviewRx = '(?i)(claude\.ai/(code/)?artifact|vorher_nachher|vorschau\.html)'

# Warten ankuendigen: "warte auf", "laeuft noch", "sobald ... gruen", "melde mich, wenn". Nicht gemeint ist das Warten des Owners
# ("Wartet auf dich", "warten auf dich", "sobald du ..."); die Owner-Liste "Wartet auf dich: ..." wird vorher entfernt.
$script:AnswerWaitRx = '(?i)(\bwart(e|en)\b[^.\n]{0,40}\b(auf(?!\s+(dich|dir|deine?[mnrs]?)\b)|bis|darauf)\b|\bl(ae|ä)uft\s+(gerade|noch|jetzt)\b|\bsobald\b(?!\s+du\b)[^.\n]{0,60}\b(fertig|gr(ue|ü)n|durch|abgeschlossen)\b|\bmelde mich,?\s+(wenn|sobald)\b)'
$script:AnswerOwnerWaitRx = '(?im)^\W*wartet auf dich\b.*$'
# Regel 4: Inhalt der Owner-Liste; leer oder "nichts"/"keine" = nichts zu tun. Ohne Text in der Zeile zaehlen die Listen-Zeilen darunter.
$script:AnswerOwnerItemRx = '(?im)^\W*wartet auf dich\b[ \t:*_]*(.*)$((?:\r?\n[ \t]*(?:[-*]|\d+\.)[ \t]+.*)*)'
$script:AnswerOwnerNoneRx = '^\W*(nichts|nix|keine?[ns]?)\b|^\W*$'
$script:AnswerNotifyTools = @('AskUserQuestion', 'PushNotification')
$script:AnswerReminderMinutes = 120

# Merker der Regel 4: ein Punkt, der schon gemeldet ist, verlangt keine neue Meldung. Jede Stoerung (leerer Pfad, fehlende oder
# kaputte Datei, Zeit in der Zukunft) gibt $false bzw. tut nichts: dann gilt die strenge Regel.
function Get-OwnerItemKey([string]$What) {
    return ([regex]::Replace($What.ToLowerInvariant(), '[^\p{L}\p{Nd}]+', ' ')).Trim()
}
function Test-OwnerItemReminded([string]$MemoFile, [string]$Key, [datetime]$Now) {
    try {
        if (-not $MemoFile -or -not $Key -or -not (Test-Path -LiteralPath $MemoFile -PathType Leaf)) { return $false }
        $m = [System.IO.File]::ReadAllText($MemoFile, [System.Text.UTF8Encoding]::new($false)) | ConvertFrom-Json
        $atOk = ($m.at -is [int64]) -or ($m.at -is [int])
        if (($m.key -isnot [string]) -or ($m.key -cne $Key) -or -not $atOk) { return $false }
        $age = ([DateTimeOffset]$Now).ToUnixTimeSeconds() - [int64]$m.at
        return ($age -ge 0 -and $age -lt $script:AnswerReminderMinutes * 60)
    } catch { return $false }
}
# Meldung geschickt -> Punkt merken; "nichts" -> Merker loeschen (kommt derselbe Punkt spaeter zurueck, ist er neu); sonst unveraendert.
function Update-OwnerItemMemo([string]$What, [bool]$Notified, [string]$MemoFile, [datetime]$Now) {
    try {
        if (-not $MemoFile) { return }
        if ($What.Trim() -match $script:AnswerOwnerNoneRx) { Remove-Item -LiteralPath $MemoFile -Force -ErrorAction SilentlyContinue; return }
        if (-not $Notified) { return }
        $json = @{ key = (Get-OwnerItemKey $What); at = ([DateTimeOffset]$Now).ToUnixTimeSeconds() } | ConvertTo-Json -Compress
        [System.IO.File]::WriteAllText($MemoFile, $json, [System.Text.UTF8Encoding]::new($false))
    } catch { }
}
# Regel 6: Owner-Punkt, der ein Fenster oder einen Befehl verlangt; Verweis auf einen Befehl an anderer Stelle.
$script:AnswerWindowItemRx = '(?i)\b(owner|app)-?\s?fenster\b'
$script:AnswerCommandItemRx = '(?i)\b(befehl|skript|terminal)\w*'
$script:AnswerCommandRefRx = '(?i)(\bbefehl\w*\b[^.\n]{0,60}\b(oben|dar(ue|ü)ber|von (eben|vorhin)|weiter (oben|vorn)|nachricht davor)\b|\b(oben|eben|vorhin) (genannt|gezeigt)\w* befehl)'
# Regel 5: Schritte, die die Leitung selbst macht und nie dem Owner zum Selbermachen gibt.
$script:AnswerSelfStepRx = '(?i)(sign_release(\.ps1)?|\blifeagents\s+update\b)'
# Karten und Handy-Nachrichten (AskUserQuestion, PushNotification) zeigen keinen Play-Knopf: Ein Befehl darin ist nur Text zum
# Abtippen. Rueckgabe: Liste der Verstoesse (leer = in Ordnung). Hook: scripts/dev/notify_command_guard.ps1.
function Test-NotifyText([string]$Text) {
    $hits = @([regex]::Matches([string]$Text, $script:AnswerCommandRx) | ForEach-Object { $_.Value } | Select-Object -Unique)
    return @($hits | ForEach-Object { "Befehl '$_' steht als Text in einer Karte oder Handy-Nachricht; dort gibt es keinen Play-Knopf. In die Karte nur 'Befehl im Chat zum Anklicken', den Befehl im selben Zug als eigenen einzeiligen ``````powershell-Block mit vollem Pfad in die Antwort." })
}

# Laeufe, auf die die Leitung wartet: Integrationsstand, main, Release-Tags.
$script:CiBranchRx = '^(integ/.+|main|v\d[\w.+-]*)$'

# Ein Zug aus dem Protokoll (JSONL-Zeilen): ab dem letzten echten Nutzer-Eintrag (Text, kein Tool-Ergebnis, nicht Unter-Agent).
# Rueckgabe: @{ Answer = Text nach dem letzten Tool-Aufruf; AllText = aller Text des Zuges; Tools = @( @{ Name; Action } ) }.
function Get-AnswerTurn([string[]]$Lines) {
    $entries = @()
    foreach ($l in $Lines) {
        if (-not $l -or -not $l.Trim()) { continue }
        try { $j = $l | ConvertFrom-Json } catch { continue }
        if ($j.isSidechain -eq $true) { continue }
        if ($j.type -ne 'user' -and $j.type -ne 'assistant') { continue }
        $entries += $j
    }
    $start = 0
    for ($i = $entries.Count - 1; $i -ge 0; $i--) {
        $e = $entries[$i]
        if ($e.type -ne 'user') { continue }
        $c = $e.message.content
        $isResult = ($c -isnot [string]) -and @($c | Where-Object { $_.type -eq 'tool_result' }).Count -gt 0
        if (-not $isResult) { $start = $i + 1; break }
    }
    $tools = @(); $answer = @(); $allText = @()
    for ($i = $start; $i -lt $entries.Count; $i++) {
        $e = $entries[$i]
        if ($e.type -ne 'assistant') { continue }
        foreach ($b in @($e.message.content)) {
            if ($b.type -eq 'tool_use') {
                $act = if ($b.input -and $b.input.PSObject.Properties['action']) { [string]$b.input.action } else { '' }
                $tools += @{ Name = [string]$b.name; Action = $act }
                $answer = @()
            } elseif ($b.type -eq 'text') { $answer += [string]$b.text; $allText += [string]$b.text }
        }
    }
    return @{ Answer = ($answer -join "`n"); Tools = $tools; AllText = ($allText -join "`n") }
}

# Lebende Hintergrund-Aufgaben dieser Session ueber das ganze Protokoll (die Leitung kann sie in einem frueheren Zug gestartet haben).
# Gestartet: tool_use mit input.run_in_background = true, Monitor oder ScheduleWakeup; ein Agent auch ohne Flag, wenn sein Ergebnis
# "Async agent launched" meldet (die App startet Unteragenten asynchron und weckt den Zug per Notification), sonst gilt er als erledigt. Erledigt: <task-notification> mit derselben
# <tool-use-id> (oder <task-id>) und Status completed/failed/killed, oder TaskStop mit der task_id aus dem Start-Ergebnis.
# ScheduleWakeup meldet nichts zurueck und gilt darum nur bis Zeitpunkt + delaySeconds (+2 Min); ohne lesbaren Zeitpunkt bleibt er lebend.
# Rueckgabe: @( @{ Id; Name; TaskIds; Command (Bash/PowerShell); Delay (ScheduleWakeup, Sekunden) } ). Eine begrenzte Wache (Kind 'bounded') gilt hoechstens 17 min nach dem Start,\n# auch wenn ihre Notification fehlt: ihre eigene Uhr beendet sie nach hoechstens 15 min.
function Get-LiveBackgroundTasks([string[]]$Lines, [datetime]$Now = (Get-Date)) {
    $tasks = [ordered]@{}; $stopped = @()
    $ids = @()
    $rx = 'run_in_background|"name":\s*"(Monitor|ScheduleWakeup|TaskStop|Agent)"|task-notification'
    foreach ($l in $Lines) {
        if (-not $l) { continue }
        $hit = $l -match $rx
        if (-not $hit -and $ids.Count -and $l.Contains('tool_result')) {
            foreach ($id in $ids) { if ($l.Contains($id)) { $hit = $true; break } }
        }
        if (-not $hit) { continue }
        try { $j = $l | ConvertFrom-Json } catch { continue }
        if ($j.isSidechain -eq $true) { continue }
        $c = $j.message.content
        if ($j.type -eq 'assistant') {
            foreach ($b in @($c)) {
                if ($b.type -ne 'tool_use') { continue }
                $inp = $b.input
                $bg = $inp -and $inp.PSObject.Properties['run_in_background'] -and ([string]$inp.run_in_background -eq 'True')
                if ($b.name -eq 'TaskStop') {
                    if ($inp -and $inp.PSObject.Properties['task_id']) { $stopped += [string]$inp.task_id }
                } elseif ($bg -or $b.name -eq 'Monitor' -or $b.name -eq 'ScheduleWakeup' -or $b.name -eq 'Agent') {
                    $until = $null
                    $ts = $null
                    if ($j.timestamp) {
                        try { $ts = if ($j.timestamp -is [datetime]) { $j.timestamp } else { [datetime]::Parse([string]$j.timestamp, [cultureinfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind) } } catch { $ts = $null }
                    }
                    $cmdText = if ($inp -and $inp.PSObject.Properties['command']) { [string]$inp.command } else { '' }
                    $delay = if ($inp -and $inp.PSObject.Properties['delaySeconds']) { $inp.delaySeconds } else { $null }
                    if ($b.name -eq 'ScheduleWakeup' -and $null -ne $delay -and $ts) {
                        try { $until = $ts.ToUniversalTime().AddSeconds([double]$delay + 120) } catch { }
                    } elseif ($cmdText -and $ts -and (Get-WaitCommandKind -Cmd $cmdText -NoScan).Kind -eq 'bounded') {
                        $until = $ts.ToUniversalTime().AddMinutes($script:WaitMaxMinutes + 2)
                    }
                    $tasks[[string]$b.id] = @{ Id = [string]$b.id; Name = [string]$b.name; TaskIds = @(); Done = $false; Until = $until; AsyncCheck = ($b.name -eq 'Agent' -and -not $bg); Command = $cmdText; Delay = $delay }
                    $ids += [string]$b.id
                }
            }
            continue
        }
        # Notifications stehen je nach Eintragsart als Nutzer-Text, als queue-operation (content) oder als queued_command-Anhang (prompt).
        $cand = @()
        if ($j.type -eq 'user') {
            if ($c -is [string]) { $cand += $c } else { $cand += (@($c) | Where-Object { $_.type -eq 'text' } | ForEach-Object { [string]$_.text }) }
        }
        if ($j.content -is [string]) { $cand += $j.content }
        if ($j.attachment -and $j.attachment.PSObject.Properties['prompt']) { $cand += [string]$j.attachment.prompt }
        foreach ($text in $cand) {
            if (-not $text -or -not $text.TrimStart().StartsWith('<task-notification>', [StringComparison]::Ordinal)) { continue }
            foreach ($blk in [regex]::Matches($text, '(?s)<task-notification>(.*?)</task-notification>')) {
                $body = $blk.Groups[1].Value
                $st = if ($body -match '<status>\s*(\w+)\s*</status>') { $Matches[1].ToLowerInvariant() } else { '' }
                if ($st -notin 'completed', 'failed', 'killed') { continue }
                $tu = if ($body -match '<tool-use-id>\s*([\w-]+)\s*</tool-use-id>') { $Matches[1] } else { '' }
                $ti = if ($body -match '<task-id>\s*([\w-]+)\s*</task-id>') { $Matches[1] } else { '' }
                foreach ($t in $tasks.Values) {
                    if (($tu -and $t.Id -eq $tu) -or ($ti -and $t.TaskIds -contains $ti)) { $t.Done = $true }
                }
            }
        }
        if ($j.type -eq 'user') {
            foreach ($b in @($c)) {
                if ($c -is [string] -or $b.type -ne 'tool_result' -or -not $tasks.Contains([string]$b.tool_use_id)) { continue }
                $res = if ($b.content -is [string]) { $b.content } else { (@($b.content) | ForEach-Object { [string]$_.text }) -join "`n" }
                if ($tasks[[string]$b.tool_use_id].AsyncCheck -and $res -notmatch 'Async agent launched') { $tasks[[string]$b.tool_use_id].Done = $true }
                foreach ($m in [regex]::Matches($res, '(?:\bID|agentId|task_?[iI]d):\s*([A-Za-z0-9_-]+)')) { $tasks[[string]$b.tool_use_id].TaskIds += $m.Groups[1].Value }
                $r = $j.toolUseResult
                if ($r -and $r -isnot [string]) {
                    foreach ($p in 'backgroundTaskId', 'agentId', 'taskId') { if ($r.PSObject.Properties[$p]) { $tasks[[string]$b.tool_use_id].TaskIds += [string]$r.$p } }
                }
            }
        }
    }
    $nowUtc = $Now.ToUniversalTime()
    return @($tasks.Values | Where-Object {
            -not $_.Done -and -not (@($_.TaskIds | Where-Object { $stopped -contains $_ }).Count) -and (-not $_.Until -or $_.Until -gt $nowUtc)
        })
}

# Laeuft auf GitHub ein Lauf auf integ/*, main oder einem Tag? Leise $false bei jedem Fehler (kein Netz, kein Token, Zeitgrenze
# der REST-Abfrage 8 s in github_runs.ps1). Neueste Laeufe zuerst, 50 reichen: wartende Laeufe sind die juengsten.
function Test-GitHubRunBusy {
    try {
        $runs = @(Get-WorkflowRuns 'per_page=50')
        $busy = @($runs | Where-Object { @('queued', 'in_progress', 'waiting', 'pending', 'requested') -contains [string]$_.status -and ([string]$_.head_branch) -match $script:CiBranchRx })
        return ($busy.Count -gt 0)
    } catch { return $false }
}

# Einzeilige powershell-Bloecke eines Textes (nur sie bekommen den Play-Knopf).
function Get-PlayBlocks([string]$Text) {
    return @([regex]::Matches($Text, '(?ms)^```powershell[ \t]*\r?\n(.*?)\r?\n```') | ForEach-Object {
            $body = @($_.Groups[1].Value -split '\r?\n' | Where-Object { $_.Trim() })
            if ($body.Count -eq 1) { $body[0].Trim() }
        })
}

# Wie oft der Hook diesen Zug schon angehalten hat: Sperr-Meldungen ("Stop hook feedback") seit dem letzten anderen Nutzer-Eintrag.
function Get-GuardHaltCount([string[]]$Lines) {
    $n = 0
    for ($i = $Lines.Count - 1; $i -ge 0; $i--) {
        if (-not $Lines[$i] -or $Lines[$i] -notmatch '"type":\s*"user"') { continue }
        try { $j = $Lines[$i] | ConvertFrom-Json } catch { continue }
        if ($j.type -ne 'user' -or $j.isSidechain -eq $true) { continue }
        $c = $j.message.content
        if ($c -isnot [string] -and @($c | Where-Object { $_.type -eq 'tool_result' }).Count) { continue }
        $text = if ($c -is [string]) { $c } else { (@($c) | ForEach-Object { [string]$_.text }) -join "`n" }
        if (-not $text.StartsWith('Stop hook feedback:', [StringComparison]::Ordinal)) { break }
        if ($text.Contains('ANTWORT-SPERRE')) { $n++ }
    }
    return $n
}

# Regel 6 allein, damit der Hook sie auch in der Korrekturrunde prueft. $AllText = ganzer Text des Zuges.
function Test-PlayButtonRule([string]$Answer, [string]$AllText) {
    $blocks = @(Get-PlayBlocks $Answer)
    $how = "Den einzeiligen ``````powershell-Block (voller Pfad) in den Schlusstext setzen, also nach dem letzten Werkzeug-Aufruf; nur dort sieht der Owner den Play-Knopf."
    $lost = @(Get-PlayBlocks $AllText | Where-Object { $_ -match $script:AnswerCommandRx -and $blocks -notcontains $_ } | Select-Object -Unique)
    if ($lost.Count) { return @("Owner-Befehl '$($lost[0])' steht nur vor einem Werkzeug-Aufruf, nicht im Schlusstext. $how") }
    $item = [regex]::Match($Answer, $script:AnswerOwnerItemRx)
    $what = if ($item.Success) { ($item.Groups[1].Value + $item.Groups[2].Value).Trim() } else { '' }
    if ($what -and $what -notmatch $script:AnswerOwnerNoneRx) {
        if ($what -match $script:AnswerWindowItemRx -and -not @($blocks | Where-Object { $_ -match 'grant_\w+_window' }).Count) {
            return @("Unter 'Wartet auf dich' steht ein Fenster, aber im Schlusstext fehlt der Block, der es oeffnet. $how")
        }
        if ($what -match $script:AnswerCommandItemRx -and -not $blocks.Count) {
            return @("Unter 'Wartet auf dich' steht ein Befehl, aber im Schlusstext fehlt sein Block. $how")
        }
    }
    if ($Answer -match $script:AnswerCommandRefRx -and -not $blocks.Count) {
        return @("Die Antwort verweist auf einen Befehl an anderer Stelle ('$($Matches[0])'), im Schlusstext fehlt sein Block. $how")
    }
    return @()
}

# Eine lebende Aufgabe, die als begrenzte Wache zaehlt: ScheduleWakeup bis 900 s, oder ein Befehl, den die Erkennung als 'bounded' liest
# (genau ein Aufruf von check_ci_status.ps1 -Wait oder watch_bounded.ps1 mit Frist bis 15 min). Arbeit, Agenten, Monitor, gh run watch,
# eigene Schleifen und session_watch -Follow sind keine Wache.
function Test-BoundedWatch($Task) {
    if ($Task.Name -eq 'ScheduleWakeup') { return ($null -ne $Task.Delay -and (Test-WakeupBounded $Task.Delay)) }
    if ($Task.Name -in @('Bash', 'PowerShell') -and $Task.Command) { return ((Get-WaitCommandKind -Cmd ([string]$Task.Command) -NoScan).Kind -eq 'bounded') }
    return $false
}

# Rueckgabe: Liste der Verstoesse (leer = in Ordnung). $Live = Get-LiveBackgroundTasks; $CiBusy wird nur gerufen, wenn der Text
# kein Warten ankuendigt und keine begrenzte Wache lebt (spart den Netzaufruf).
function Test-AnswerRules([string]$Answer, [object[]]$Tools, [object[]]$Live = @(), [scriptblock]$CiBusy = { $false }, [string]$MemoFile = '', [datetime]$Now = (Get-Date), [string]$AllText = '') {
    $out = @()
    $blocks = @(Get-PlayBlocks $Answer)
    $out += @(Test-PlayButtonRule $Answer $AllText)
    $cmds = @([regex]::Matches($Answer, $script:AnswerCommandRx) | ForEach-Object { $_.Value } | Select-Object -Unique)
    foreach ($c in $cmds) {
        $hit = @($blocks | Where-Object { $_.IndexOf($c, [StringComparison]::OrdinalIgnoreCase) -ge 0 })
        if (-not $hit.Count) { $out += "Owner-Befehl '$c' ohne eigenen einzeiligen ``````powershell-Block zum Anklicken (fertiger Befehl mit Pflicht-Argumenten, je Befehl ein Block, voller Pfad: & 'C:\...\scripts\x.ps1')." }
    }
    foreach ($b in @($blocks | Where-Object { $_ -match $script:AnswerRelativeScriptRx })) {
        $out += "Owner-Block '$b' mit relativem Pfad: Der Play-Knopf laeuft im offenen Ordner des Terminals. Ein Block, ein Klick, voller Pfad: & 'C:\...\scripts\x.ps1' (kein Set-Location-Block davor)."
    }
    if ($Answer -match $script:AnswerPreviewRx) {
        $shown = @($Tools | Where-Object { $_.Name -eq 'SendUserFile' -or ($_.Name -eq 'Artifact' -and @('', 'publish', 'open') -contains $_.Action) })
        if (-not $shown.Count) { $out += "Vorschau '$($Matches[1])' genannt, aber in diesem Zug nicht geoeffnet: Artifact (action open) oder SendUserFile aufrufen, ein Link allein zeigt nichts." }
    }
    $item = [regex]::Match($Answer, $script:AnswerOwnerItemRx)
    $ownerSteps = @($blocks) + @(if ($item.Success) { $item.Groups[1].Value + $item.Groups[2].Value })
    $self = @($ownerSteps | Where-Object { $_ -match $script:AnswerSelfStepRx } | ForEach-Object { [regex]::Match($_, $script:AnswerSelfStepRx).Value } | Select-Object -Unique)
    foreach ($s5 in $self) {
        $out += "Owner-Schritt '$s5': Release signieren (Karte '<Tag> unterschreiben?', dann sign_release.ps1 <tag> -NoPassphrase) und das Live-Update (Sicherung, lifeagents update, doctor) macht die Leitung selbst (docs/reference/sessions.md *Stehende Freigaben*); nicht dem Owner als Befehl oder Aufgabe geben."
    }
    if ($item.Success) {
        $what = ($item.Groups[1].Value + $item.Groups[2].Value).Trim()
        $notified = @($Tools | Where-Object { $script:AnswerNotifyTools -contains $_.Name })
        if ($what -notmatch $script:AnswerOwnerNoneRx -and -not $notified.Count -and -not (Test-OwnerItemReminded $MemoFile (Get-OwnerItemKey $what) $Now)) {
            $s = ($what -split '\r?\n')[0].Trim(); if ($s.Length -gt 60) { $s = $s.Substring(0, 60) + '...' }
            $out += "Unter 'Wartet auf dich' steht ein Punkt fuer den Owner ('$s'), aber dieser Zug hat weder eine Karte (AskUserQuestion) noch PushNotification geschickt: am Handy kommt reiner Text nicht an. Karte mit Empfehlung oder PushNotification mit einer kurzen Zeile, was er tun soll."
        }
        Update-OwnerItemMemo $what ([bool]$notified.Count) $MemoFile $Now
    }
    if (-not @(@($Live) | Where-Object { Test-BoundedWatch $_ }).Count) {
        $waitText = [regex]::Replace($Answer, $script:AnswerOwnerWaitRx, '')
        $why = ''
        if ($waitText -match $script:AnswerWaitRx) { $why = "Die Antwort kuendigt Warten an ('$($Matches[0])')" }
        elseif (& $CiBusy) { $why = 'Auf GitHub laeuft ein Lauf auf integ/*, main oder einem Tag' }
        if ($why) {
            $alarm = Get-WaitAlarmCommand (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
            $have = if (@($Live).Count) { 'Es lebt nur Arbeit oder eine Wache ohne Frist (Bau, Suite, gh run watch, eigene Schleife, session_watch, Agent), aber keine BEGRENZTE Wache' } else { 'Keine begrenzte Wache dieser Session lebt' }
            $out += "$why. $have, die den Zug wieder weckt: ohne sie schweigt die Leitung, wenn etwas haengt. Als Wache zaehlt nur: der Standard-Wecker (geht immer, schlaeft unter der Frist des Starters) $alarm, oder .\scripts\check_ci_status.ps1 -Wait <workflows> (hoechstens 15 min, Exit 3 = noch offen), oder .\scripts\dev\watch_bounded.ps1 -MaxMinutes 12 -Command '<Befehl>', jeweils mit run_in_background; erst an letzter Stelle ein ScheduleWakeup bis 900 s. Wache starten (auch neben laufender Arbeit) und den Zug beenden; eine Abweichung nur mit Begruendung im Bericht."
        }
    }
    return $out
}
