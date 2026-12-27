#Requires -Version 7.6
# provisioning/kern/test/try.ps1: Testsystem mit ganz umgeschaltetem Bot. Der Dienst kern holt die Nachrichten des echten Test-Bots selbst ab und
# antwortet mit echtem Modell, allen Agenten und allen Zeitplänen. n8n läuft im selben Verbund ohne Aufgabe, sein Telegram bleibt die Attrappe.
# Usage (Verbund wie in scripts/dev/bootstrap_test_stack.ps1, bei offenem Owner-Fenster):
#   $env:N8NTEST_CONTAINER='kern1'; $env:N8NTEST_PORT='57500'; $env:N8NTEST_STACK_PORTS='57510-57519'
#   .\scripts\dev\bootstrap_test_stack.ps1 -RealLlm
#   .\provisioning\kern\test\try.ps1                          # umschalten; danach nochmals: Code neu laden. Dann dem Test-Bot schreiben
#   .\provisioning\kern\test\try.ps1 -Cron finance.remind_interest   # dieser Zeitplan läuft in der nächsten vollen Minute
#   .\provisioning\kern\test\try.ps1 -Restart                 # hart beenden und neu starten, auch mitten in einer Antwort
#   .\provisioning\kern\test\try.ps1 -Down                    # nur den Dienst weg; den Verbund baut bootstrap_test_stack.ps1 -Down ab
# Aus der .env: TEST_TELEGRAM_BOT_TOKEN (nie der echte Bot), TEST_TELEGRAM_CHAT_ID, TEST_ANTHROPIC_API_KEY. Kein Zugang steht in einer Ausgabe
# oder einem Argument. Den Test-Bot nutzen auch die Installations-Tests auf GitHub: Hat er eine Webadresse, bricht das Skript ab.
# Exit 0 = der Dienst holt Nachrichten ab; jeder andere Fehler wirft.
param([string]$Cron, [switch]$Restart, [switch]$Down)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$RepoRoot = ([string](git -C $PSScriptRoot rev-parse --show-toplevel)).Trim()
$scripts = Join-Path $RepoRoot 'scripts'
. "$scripts/lib/dotenv.ps1"
. "$scripts/dev/test_n8n_state.ps1"
. "$scripts/lib/test_stack.ps1"
. "$scripts/lib/local_runs.ps1"
# Abbauen geht auch bei geschlossenem Fenster.
if (-not $Down) { Assert-LocalFullRunAllowed -What 'Testsystem mit echtem Modell (provisioning/kern/test/try.ps1)' -PaidRun }

$master = (Get-TestN8nConnection).Container
$project = (Get-TestN8nTarget -Container $master).Project
$unit = Get-TestStackUnitName -Project $project -Unit 'n8ntest-gwt-kern'

function Invoke-Docker([string]$What, [string[]]$DockerArgs) {
    $r = Invoke-Native docker $DockerArgs
    if ($r.Code -ne 0) { throw "$What fehlgeschlagen (Exit $($r.Code)): $(@($r.Output | Select-Object -Last 8) -join ' | ')" }
    return ($r.Output -join "`n").Trim()
}
function Invoke-Sql([string]$Sql) { Invoke-SqlViaTempFile -Container $master -Sql $Sql }
function Get-Health {
    $r = Invoke-Native docker @('exec', $master, 'curl', '-fsS', '--max-time', '2', 'http://127.0.0.1:8095/health')
    if ($r.Code -eq 0) { $r.Output -join '' | ConvertFrom-Json }
}
# Erst wenn der erste Abruf bei Telegram gelang, hört der Bot zu.
function Wait-Listening {
    foreach ($i in 1..60) {
        $h = Get-Health
        if ($h.ingress.last_ok_at) { return $h }
        if ($h.ingress.blocked) { throw "Telegram gibt keine Nachrichten heraus: $($h.ingress.blocked)" }
        Start-Sleep -Milliseconds 1000
    }
    throw "Dienst kern holt nichts ab: $((Invoke-Native docker @('logs', '--tail', '12', $unit)).Output -join ' | ')"
}

if ($Down) {
    Invoke-Native docker @('stop', '-t', '40', $unit) | Out-Null
    Invoke-Native docker @('rm', '-fv', $unit) | Out-Null
    'Der Dienst ist weg. Der Verbund läuft weiter.'
    return
}

if ($Cron) {
    $entry = (Get-Health).cron_keys | Where-Object key -CEQ $Cron
    if (-not $entry) { throw "Zeitplan '$Cron' läuft nicht im Dienst." }
    $package, $name = $Cron.Split('.')
    $source = [System.IO.File]::ReadAllText((Join-Path $RepoRoot "packages/$package/kern/crons/$name.ts"))
    $key = [regex]::Match($source, "scheduleKey: '([a-z_]+)'").Groups[1].Value
    $at = (Get-Date).AddMinutes(1); if ($at.Second -gt 40) { $at = $at.AddMinutes(1) }
    $spec = '{0} {1} * * *' -f $at.Minute, $at.Hour
    if ($entry.enable_key) { Invoke-Sql "UPDATE core.config SET value = 'true' WHERE package = '$package' AND category = 'cron_enable' AND key = '$($entry.enable_key)';" | Out-Null }
    $set = Invoke-Sql "UPDATE core.config SET value = '$spec' WHERE package = '$package' AND category = 'schedule' AND key = '$key' RETURNING 1;"
    if ($set -cne '1') { throw "Kein Zeitplan-Eintrag für '$key'." }
    "$Cron läuft um $($at.ToString('HH:mm'))."
    return
}
if ($Restart) {
    Invoke-Docker 'Beenden' @('kill', $unit) | Out-Null
    Invoke-Docker 'Start' @('start', $unit) | Out-Null
    Wait-Listening | Out-Null
    'Neu gestartet, der Bot hört wieder zu.'
    return
}

$values = Read-DotEnvValues (Join-Path $RepoRoot '.env')
foreach ($n in 'TEST_TELEGRAM_BOT_TOKEN', 'TEST_TELEGRAM_CHAT_ID', 'TEST_ANTHROPIC_API_KEY') { if (-not "$($values[$n])".Trim()) { throw "$n fehlt in .env" } }
$chat = "$($values['TEST_TELEGRAM_CHAT_ID'])".Trim()
if ($chat -notmatch '^[1-9][0-9]{0,17}$') { throw 'TEST_TELEGRAM_CHAT_ID ist kein Einzelchat.' }
# Die Adresse enthält das Token, darum steht sie in keiner Fehlermeldung.
$hook = try { Invoke-RestMethod -Uri "https://api.telegram.org/bot$("$($values['TEST_TELEGRAM_BOT_TOKEN'])".Trim())/getWebhookInfo" -TimeoutSec 20 } catch { $null }
if (-not $hook.ok) { throw 'Telegram nimmt den Test-Bot nicht an.' }
if ($hook.result.url) { throw 'Der Test-Bot hat gerade eine Webadresse, vermutlich läuft ein Installations-Test auf GitHub. Danach noch einmal.' }

$env:TRY_KEY = "$($values['TEST_ANTHROPIC_API_KEY'])".Trim()
$env:TRY_TOKEN = "$($values['TEST_TELEGRAM_BOT_TOKEN'])".Trim()
$env:TRY_CHAT = $chat
try {
    # Das Profil dev speichert beide Zugänge nicht, und ohne sie schreibt install_kern.sh keine kern.env. Das Token darin ist das erfundene:
    # Sonst meldete sich auch der ausgelieferte Teil des Verbunds beim Test-Bot.
    Invoke-Docker 'Zugänge in core.env' @('exec', '-e', 'TRY_KEY', '-e', "TRY_BOT=$($script:TestStackMockAnswers['TELEGRAM_BOT_TOKEN'])", $master, 'sh', '-c',
        'f=/etc/lifeagents/core.env; sed -i "/^ANTHROPIC_API_KEY=/d;/^TELEGRAM_BOT_TOKEN=/d" $f && printf "ANTHROPIC_API_KEY=%s\nTELEGRAM_BOT_TOKEN=%s\n" "$TRY_KEY" "$TRY_BOT" >> $f') | Out-Null
    # Ohne gekoppelten Owner startet install_kern.sh den Dienst nicht.
    Set-OwnerTelegramPairing -Container $master -Uid $chat
    $packages = @((Invoke-Sql "SELECT string_agg(package, ',' ORDER BY package) FROM core.package_registry WHERE status IN ('active', 'inactive');") -split ',')
    foreach ($p in $packages | Where-Object { $_ -ne 'core' } | Select-Object -First 1) {
        Invoke-Docker 'Abgleich des Dienstes' @('exec', '-e', "LIFEAGENTS_TELEGRAM_API=$($script:TestStackMockSwitches.LIFEAGENTS_TELEGRAM_API)", $master, 'lifeagents', 'package', 'activate', $p) | Out-Null
    }
    Invoke-Docker 'Der ausgelieferte Dienst kern hat keine Einstellungen; Prüfen seiner kern.env' @('exec', $master, 'test', '-s', '/kern/kern.env') | Out-Null
    if ((Invoke-Native docker @('exec', $master, 'grep', '-c', '^KERN_MODEL_URL=', '/kern/kern.env')).Output -join '' -ne '0') { throw 'Der Verbund spricht mit der KI-Attrappe. Erst bootstrap_test_stack.ps1 -RealLlm.' }
    $shipped = (Invoke-Docker 'Beschreibung des Dienstes' @('inspect', "$project-kern") | ConvertFrom-Json)[0]
    # Zwei zugleich lässt die Sperre in der Datenbank nicht zu.
    Invoke-Docker 'Anhalten des ausgelieferten Dienstes' @('stop', '-t', '40', "$project-kern") | Out-Null
    Invoke-Native docker @('rm', '-fv', $unit) | Out-Null

    # Der Abgleich legt den Stand vom Hochfahren hin. An seine Stelle kommt der dieses Arbeitsordners, sonst probierte man eine Korrektur nur
    # scheinbar. Vorher leeren, sonst lebte ein entferntes Werkzeug weiter.
    Invoke-Docker 'Leeren des alten Codes' @('exec', $master, 'sh', '-c', 'cd /kern && rm -rf provisioning/kern/src packages/*/kern packages/core/build/cards packages/core/build/stickers && mkdir -p packages/core/build/cards packages/core/build/stickers') | Out-Null
    foreach ($path in @('provisioning/kern/src', 'provisioning/kern/package.json', 'packages/core/build/cards/emoji.txt') +
        @(Get-ChildItem (Join-Path $RepoRoot 'packages/core/build/stickers/*.webp') | ForEach-Object { "packages/core/build/stickers/$($_.Name)" }) + @($packages | ForEach-Object { "packages/$_/kern", "packages/$_/manifest.json", "packages/$_/onboarding/sections.json" })) {
        if (-not (Test-Path (Join-Path $RepoRoot $path))) { continue }
        Invoke-Docker "Kopieren von $path" @('cp', (Join-Path $RepoRoot $path), "${master}:/kern/$(Split-Path $path -Parent)/".Replace('\', '/')) | Out-Null
    }
    Invoke-Sql ("UPDATE core.config SET value = '$($packages -join ',')' WHERE category = 'runtime' AND key = 'kern_packages';") | Out-Null

    $crons = @(Get-ChildItem (Join-Path $RepoRoot 'packages/*/kern/crons/*.ts') | ForEach-Object { "$($_.Directory.Parent.Parent.Name).$($_.BaseName)" } | Where-Object { $_.Split('.')[0] -in $packages })
    $entry = [string]$shipped.Config.Entrypoint[-1]
    $own = $entry.Replace('exec node ', "unset TELEGRAM_API_URL KERN_CRONS_READY`nexport TELEGRAM_BOT_TOKEN=`"`$TRY_TOKEN`" OWNER_CHAT_ID=`"`$TRY_CHAT`"`nexec node ")
    if ($own -ceq $entry) { throw "Einstieg von $project-kern ohne 'exec node'." }
    $volume = [string]($shipped.Mounts | Where-Object { $_.Destination -eq '/kern' }).Name
    # docker-lokal: Abbild des ausgelieferten Dienstes, der Verbund hat es schon
    Invoke-Docker 'Start des Dienstes' (@('run', '-d', '--pull', 'never') + (Get-TestStackUnitCommon $project 'n8ntest-gwt-kern' $RepoRoot) + @(
        '--user', $shipped.Config.User, '--init', '--read-only', '--tmpfs', '/tmp:size=16m', '--cap-drop', 'ALL', '--security-opt', 'no-new-privileges:true', '-v', "${volume}:/kern:ro",
        '-e', 'NODE_OPTIONS=--dns-result-order=ipv4first', '-e', 'TRY_TOKEN', '-e', 'TRY_CHAT', '-e', 'KERN_AGENTS=*', '-e', "KERN_CRONS=$($crons -join ',')", '-e', 'KERN_INGRESS=on',
        '--entrypoint', 'sh', $shipped.Config.Image, '-c', $own)) | Out-Null
} finally { Remove-Item Env:TRY_KEY, Env:TRY_TOKEN, Env:TRY_CHAT -ErrorAction SilentlyContinue }

$h = Wait-Listening
"Der neue Bot hört zu: @$((Invoke-RestMethod -Uri "https://api.telegram.org/bot$("$($values['TEST_TELEGRAM_BOT_TOKEN'])".Trim())/getMe" -TimeoutSec 20).result.username), $(@($h.cron_keys).Count) Zeitpläne, $($h.problems) Probleme."
