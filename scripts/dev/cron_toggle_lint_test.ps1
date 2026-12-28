#Requires -Version 7.6
# Fehlfaelle von scripts/cron_toggle_lint.ps1: Regel (k) ein neuer Telegram-sendender Cron ohne Budget-Weg, Regel (d) ein
# Host-Knopf (provisioning/lib/*.sh) auf einen nicht deklarierten Key; dazu Knoepfe und Zeitplaene eines Pakets im Dienst kern.
# Legt Wegwerf-Dateien im Temp-Ordner an (-ExtraWorkflowDir, -ExtraHostDir, -ExtraKernDir) und faehrt den Lint je Fall. Kein Docker.
# Usage: .\scripts\dev\cron_toggle_lint_test.ps1   Exit-Code 0 = ok.
$ErrorActionPreference = 'Stop'
$lint = Join-Path $PSScriptRoot '..\cron_toggle_lint.ps1'
$dir = Join-Path ([System.IO.Path]::GetTempPath()) ("ctl_" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $dir | Out-Null
try {
    $json = '{"name":"x.cron_new","nodes":[{"type":"n8n-nodes-base.telegram","parameters":{"text":"__CFG_SCHEDULE_ZZ_UNBUDGETED__"}}]}'
    [System.IO.File]::WriteAllText((Join-Path $dir 'abcdefghijklmnop-x.cron_new.json'), $json, (New-Object System.Text.UTF8Encoding($false)))
    $out = & (Get-Process -Id $PID).Path -NoProfile -File $lint -ExtraWorkflowDir $dir
    if ($LASTEXITCODE -eq 0 -or -not (($out -join ' ') -match 'zz_unbudgeted')) { Write-Host "FAIL: Lint hat den Cron ohne Budget-Weg nicht gemeldet: $out" -ForegroundColor Red; exit 1 }
    # Fehlfall (d) fuer Host-Knoepfe: ein Bash-Knopf auf einen nicht deklarierten Key muss als Dangling rot werden.
    $hostDir = Join-Path $dir 'host'
    New-Item -ItemType Directory -Path $hostDir | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $hostDir 'x.sh'), "kb=`"cron_off:zz_host_dangling`"`ntg_api_curl `"`$t`" sendMessage --data-urlencode `"text=zz_host_loud`"`n", (New-Object System.Text.UTF8Encoding($false)))
    $out = & (Get-Process -Id $PID).Path -NoProfile -File $lint -ExtraHostDir $hostDir
    if (($out -join ' ') -notmatch 'zz_host_loud') { Write-Host "FAIL: Lint meldet die Host-Nachricht nicht, die nachts klingelt: $out" -ForegroundColor Red; exit 1 }
    if ($LASTEXITCODE -eq 0 -or -not (($out -join ' ') -match 'zz_host_dangling')) { Write-Host "FAIL: Lint hat den Host-Knopf auf einen unbekannten Key nicht gemeldet: $out" -ForegroundColor Red; exit 1 }
    # Fehlfaelle (l): Einteilung jeder Nachricht. Je Fall eigener Ordner mit Wegwerf-Workflows; der Lint muss genau diesen Knoten melden.
    $tg = { param($name, $note, $chat = '__OWNER_CHAT_ID__', $silent = $true)
        $af = if ($silent) { '{"disable_notification":"={{ x }}"}' } else { '{}' }
        '{"name":"' + $name + '","type":"n8n-nodes-base.telegram"' + $(if ($note) { ',"notes":"message:' + $note + '"' }) + ',"parameters":{"chatId":"' + $chat + '","text":"x","additionalFields":' + $af + '}}' }
    $wf = { param($name, $nodes) '{"name":"' + $name + '","nodes":[' + ($nodes -join ',') + ']}' }
    $err = '{"name":"On Error","type":"n8n-nodes-base.errorTrigger","parameters":{}}'
    $call = '{"name":"Call","type":"n8n-nodes-base.executeWorkflow","parameters":{"workflowId":{"value":"zzzzzzzzzzzzzzz1"}}}'
    $own = "={{ `$('Start').first().json.chat_id }}"
    $cases = @(
        @{ n = 'ohne Einteilung';             want = 'zz_none';    f = @{ 'zzzzzzzzzzzzzzz1' = (& $wf 'x.sub_a' @(& $tg 'zz_none' '')) } }
        @{ n = 'unbekannte Nachricht';        want = 'zz_unknown'; f = @{ 'zzzzzzzzzzzzzzz1' = (& $wf 'x.sub_a' @(& $tg 'zz_unknown' 'zz_not_registered')) } }
        @{ n = 'eingeteilt, aber nie stumm';  want = 'zz_loud';    f = @{ 'zzzzzzzzzzzzzzz1' = (& $wf 'x.sub_a' @(& $tg 'zz_loud' 'error_alert' '__OWNER_CHAT_ID__' $false)) } }
        @{ n = 'reply an fremden Chat';       want = 'zz_foreign'; f = @{ 'zzzzzzzzzzzzzzz1' = (& $wf 'x.sub_a' @(& $tg 'zz_foreign' 'reply')) } }
        @{ n = 'reply hinter Fehler-Ausloeser ueber zwei Ebenen'; want = 'zz_deep'; f = @{ 'zzzzzzzzzzzzzzz1' = (& $wf 'x.sub_a' @(& $tg 'zz_deep' 'reply' $own)); 'zzzzzzzzzzzzzzz2' = (& $wf 'x.sub_b' @($err, $call)) } }
        @{ n = 'Standard ueber zwei Ebenen von allein'; want = 'x\.sub_b schickt von allein .morning.'; f = @{ 'zzzzzzzzzzzzzzz1' = (& $wf 'x.sub_a' @(& $tg 'zz_std' 'morning')); 'zzzzzzzzzzzzzzz2' = (& $wf 'x.sub_b' @($err, $call)) } }
        @{ n = 'Standard neben einer dringenden Nachricht'; want = 'x\.sub_a schickt von allein .morning.'; f = @{ 'zzzzzzzzzzzzzzz1' = (& $wf 'x.sub_a' @($err, (& $tg 'zz_now' 'error_alert'), (& $tg 'zz_std' 'morning'))) } }
        @{ n = 'Frage von allein ohne dringende Nachricht'; want = 'x\.sub_b schickt von allein .prompt_kind.'; f = @{ 'zzzzzzzzzzzzzzz1' = (& $wf 'x.sub_a' @(& $tg 'zz_ask' 'prompt_kind')); 'zzzzzzzzzzzzzzz2' = (& $wf 'x.sub_b' @($err, $call)) } }
    )
    $i = 0
    foreach ($c in $cases) {
        $cd = Join-Path $dir "case$((++$i))"; New-Item -ItemType Directory -Path $cd | Out-Null
        foreach ($k in $c.f.Keys) { [System.IO.File]::WriteAllText((Join-Path $cd "$k-x.json"), $c.f[$k], (New-Object System.Text.UTF8Encoding($false))) }
        $out = & (Get-Process -Id $PID).Path -NoProfile -File $lint -ExtraWorkflowDir $cd
        if ($LASTEXITCODE -eq 0 -or -not (($out -join ' ') -match $c.want)) { Write-Host "FAIL: Lint meldet nicht ($($c.n)): $out" -ForegroundColor Red; exit 1 }
    }
    # Dienst kern: Knoepfe und sendende Zeitplaene aus kern/**/*.ts. Derselbe Baum ohne "runtime": "kern" bleibt ungelesen, ein sauberer ist gruen.
    $kd = Join-Path $dir 'kern_pkg'; New-Item -ItemType Directory -Force (Join-Path $kd 'kern\crons'), (Join-Path $kd 'kern\lib') | Out-Null
    $put = { param($rel, $text) [System.IO.File]::WriteAllText((Join-Path $kd $rel), $text, (New-Object System.Text.UTF8Encoding($false))) }
    $cron = { param($key, $body) "import { tell } from '../lib/tell.ts';`nexport default defineCron({ scheduleKey: '$key', enableKey: null, async run(ctx) { $body } });" }
    & $put 'kern\lib\tell.ts' "export const tell = (d) => d.tg.sendText('1', 'x', { buttons: [[{ text: 'x', data: 'rem:off:score_jobs' }]] });"
    $kernCases = @(
        @{ n = 'sauber';                        ts = (& $cron 'job_scan' "// data: 'cron_on:zz_comment'`n return 1;").Replace("import { tell } from '../lib/tell.ts';", '') }
        @{ n = 'Knopf auf unbekannten Key';     ts = "export const b = { data: 'cron_off:zz_ts_dangling' };"; want = "Dangling: cron-Toggle auf 'zz_ts_dangling'" }
        @{ n = 'berechneter Knopf';             ts = 'export const b = (k) => ({ data: `rem:off:${k}` });'; want = 'rem:off:\$\{k\}.*kein sauberes Literal' }
        @{ n = 'Person-Knopf ohne Erinnerung';  ts = "export const b = { data: 'rem:on:zz_ts_person' };"; want = "rem-Knopf auf 'zz_ts_person'" }
        @{ n = 'sendet, nicht registriert';     ts = (& $cron 'zz_ts_send' "await ctx.tg.sendText('1', 'x');"); want = "'zz_ts_send' ist keine registrierte Erinnerung" }
        @{ n = 'sendet, nicht eingeteilt';      ts = (& $cron 'zz_ts_send' "await ctx.tg.sendText('1', 'x');"); want = "'zz_ts_send' ist in keinem Manifest-Block messages eingeteilt" }
        @{ n = 'Hilfsdatei sendet ohne Budget'; ts = (& $cron 'zz_ts_deep' 'await tell(ctx);'); want = "'zz_ts_deep' .*weder Budget-Weg" }
        @{ n = 'Budget-Weg fehlt';              ts = (& $cron 'remind_tax_objection' "await ctx.sendReady('1', m);"); want = "'remind_tax_objection' .*Budget-Weg 'fn_tax_objection_claim' fehlt" }
        @{ n = 'Nachricht kann warten';         ts = (& $cron 'interest' "await ctx.sendReady('1', m);"); want = "schickt von allein 'interest'" }
    )
    foreach ($c in $kernCases) {
        & $put 'kern\crons\x.ts' $c.ts
        foreach ($rt in 'kern', 'n8n') {
            & $put 'manifest.json' "{`"name`":`"zz`",`"runtime`":`"$rt`"}"
            $out = (& (Get-Process -Id $PID).Path -NoProfile -File $lint -ExtraKernDir $kd) -join ' '
            $ok = if ($c.want -and $rt -eq 'kern') { $LASTEXITCODE -ne 0 -and $out -match $c.want } else { $LASTEXITCODE -eq 0 }
            if (-not $ok) { Write-Host "FAIL: Dienst kern, $($c.n) (runtime $rt): $out" -ForegroundColor Red; exit 1 }
        }
    }
    # „dringend“ nur aus der geschuetzten Liste: ein Paket erklaert eine Nachricht fuer dringend, die dort fehlt.
    $mfDir = Join-Path $dir 'mf'; New-Item -ItemType Directory -Path $mfDir | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $mfDir 'manifest.json'), '{"name":"zz","messages":{"zz_urgent":"now","zz_badclass":"loud","zz_quietkind":"silent"},"prompt_kinds":{"zz_quietkind":{}}}', (New-Object System.Text.UTF8Encoding($false)))
    $out = (& (Get-Process -Id $PID).Path -NoProfile -File $lint -ExtraManifestDir $mfDir) -join ' '
    if ($LASTEXITCODE -eq 0 -or $out -notmatch 'zz_urgent' -or $out -notmatch 'zz_badclass' -or $out -notmatch 'zz_quietkind.*silent') { Write-Host "FAIL: Lint meldet dringend ohne Eintrag oder unbekannte Klasse nicht: $out" -ForegroundColor Red; exit 1 }
    # messages_open: fehlende Angabe, unbekannte Art, unbekannter Bildschirm, none ohne Grund, Unsinn; eine gueltige Angabe bleibt ohne Meldung.
    [System.IO.File]::WriteAllText((Join-Path $mfDir 'manifest.json'), '{"name":"zz","messages":{"zz_missing":"standard","zz_nokind":"standard","zz_noscreen":"standard","zz_noreason":"standard","zz_odd":"standard","zz_fine":"standard"},"app_screens":{"home":{}},"messages_open":{"zz_nokind":"open:nothing","zz_noscreen":"app:home, app:attic","zz_noreason":"none:","zz_odd":"chat","zz_fine":"app:home","zz_stale":"app:home"}}', (New-Object System.Text.UTF8Encoding($false)))
    $out = (& (Get-Process -Id $PID).Path -NoProfile -File $lint -ExtraManifestDir $mfDir) -join ' '
    foreach ($w in "'zz_missing' .zz. sagt nicht", "'zz_nokind'.*Eintraege 'nothing'", "'zz_noscreen'.*'attic'", "'zz_noreason'.*Grund", "'zz_odd'.*'chat' ist keine", "'zz_stale'.*keine Nachricht") {
        if ($out -notmatch $w) { Write-Host "FAIL: messages_open, nicht gemeldet ($w): $out" -ForegroundColor Red; exit 1 } }
    if ($out -match 'zz_fine') { Write-Host "FAIL: messages_open meldet eine gueltige Angabe: $out" -ForegroundColor Red; exit 1 }
    Write-Host 'PASS cron_toggle_lint_test' -ForegroundColor Green
    exit 0
} finally { Remove-Item -Recurse -Force $dir }
