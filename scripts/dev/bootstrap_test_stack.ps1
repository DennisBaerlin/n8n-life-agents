#Requires -Version 7.6
# bootstrap_test_stack.ps1 -- Test-Substrat als Docker-Verbund, derselbe, den ein Nutzer bekommt; die Treiber finden ihn ueber die
# Zustandsdatei (scripts/lib/n8ntest_state_file.ps1).
# Ablauf: master-Abbild aus dem Arbeitsstand bauen -> `stack up` ueber den Kern -> Antwort-Datei mit dem Code des Fragebogens
# (tests/wizard/render_ci_answers.js --profile dev + TEST_*-Werte aus .env) -> `stack install -- --profile dev --packages …`
# -> Bruecke -> Dienst kern gegen die Attrappen -> Bereitschaft (Datenbank, master, Dienst kern samt Uebersicht; ohne KERN_APP "on" in
# compose.yml stattdessen n8n) -> Zustandsdatei
# (runtime=compose). Nach einer kalten Installation ein Schnappschuss der Daten-Volumes; -Reset spielt ihn zurueck (rund 30 s statt einer Installation), wenn sein Schluessel noch passt (Abbild,
# Antwort-Datei, compose.yml), sonst kalt neu. Bausteine, Etiketten-Vertrag und Abbau-Regeln: scripts/lib/test_stack.ps1.
#
# Usage (Pflicht: Projekt $env:N8NTEST_CONTAINER, Bruecken-Port $env:N8NTEST_PORT, Port-Spanne des Kerns $env:N8NTEST_STACK_PORTS):
#   $env:N8NTEST_CONTAINER='stack1'; $env:N8NTEST_PORT='57500'; $env:N8NTEST_STACK_PORTS='57510-57519'
#   .\scripts\dev\bootstrap_test_stack.ps1             # hoch + installieren
#   … .\scripts\dev\bootstrap_test_stack.ps1 -Reset     # Schnappschuss zurueck (passt er nicht: kalt neu + neuer Schnappschuss)
#   … .\scripts\dev\bootstrap_test_stack.ps1 -Down      # Verbund, Daten, Schnappschuss, Abbild, Zustandsdatei weg
#     -Down braucht das gebaute Abbild, solange ein Verbund installiert ist (sonst Abbruch: erst ohne -Down bauen).
#   -FullDeploy (alle Workflows neu), $env:LLM_GATEWAY_SERIAL_TOOLS (0|1):
#     Test-Schalter der Installation, Bedeutung in scripts/lib/test_install_env.ps1 Get-TestDevSwitches; -Verbose zeigt die Kern-Ausgabe.
#   -NoSnapshot: nach einer kalten Installation keinen Schnappschuss (spart Anhalten, Kopie, Start; fuer Wegwerf-Rechner der CI,
#     run_free_gates.ps1); ein spaeteres -Reset installiert dann kalt neu.
#   -Reset -Incremental: passt der Schnappschuss nicht (aelterer Stand, z. B. ein Seed-Paket eines frueheren Commits), wird er
#     trotzdem zurueckgespielt und der Arbeitsstand als Update darueber installiert (wie ohne Schalter), danach ein neuer
#     Schnappschuss mit dem neuen Schluessel. Gepruefter Stand = per Update erreicht, nicht kalt: nur fuer feat-Branches der CI
#     (free-gates.yml stack-seed); unter GITHUB_REF main, Tag oder einer Anfrage nach main bricht der Schalter ab (Waechter scripts/ci_tempo_lint.ps1).
#     Fehlt ein Schnappschuss ganz, installiert er kalt wie -Reset.
#   -RealLlm: fuer die bezahlten Suiten. Installiert ohne KI-Weiche (Gateway -> api.anthropic.com) mit TEST_ANTHROPIC_API_KEY aus
#     .env; Telegram und Paperless bleiben Attrappen. Nur bei offenem Owner-Fenster (Get-TestStackLlmMode), immer kalt und ohne
#     Schnappschuss (der echte Schluessel bleibt in keiner Kopie liegen); danach kein enable_mock_llm.ps1. Zurueck zur Attrappe: -Down.
# Ohne Schalter auf einem vorhandenen Verbund: `stack up` (neues Abbild ersetzt den master) und eine Installation ueber die
# vorhandenen Daten, kein neuer Schnappschuss (er bliebe sonst nicht der Stand „frisch installiert“).
# Attrappen: Telegram, KI und Paperless laufen am anchor (tests/mock_pod/start_mocks.sh, nach jedem Start neu); ihre Ziele gehen
# als Test-Weichen ueber `stack install` (SC_TEST_SWITCHES im Kern) bzw. als Antworten in die Installation, das Bot-Token ist
# erfunden (scripts/lib/test_stack.ps1 TestStackMock*). Kein Aufruf verlaesst den Rechner.
# Voraussetzungen: Docker Desktop (Linux-Container), git, .env.
# Exit 0 = Verbund bereit bzw. abgebaut (fehlender API-Schluessel nur als Warnung); jeder andere Fehler wirft (Exit ungleich 0).
param(
    [switch]$Reset,
    [switch]$Down,
    [switch]$FullDeploy,
    [switch]$NoSnapshot,
    [switch]$Incremental,
    [switch]$RealLlm,
    [switch]$Verbose
)
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
# Schreibweise wie git sie liefert (C:/…): der Haken und die Platz-Liste vergleichen das Etikett lifeagents.worktree in genau dieser Form.
$RepoRoot = ([string](git -C $PSScriptRoot rev-parse --show-toplevel)).Trim()
. "$PSScriptRoot\..\lib\test_stack.ps1"
. "$PSScriptRoot\..\lib\n8ntest_state_file.ps1"
. "$PSScriptRoot\..\lib\substrate_reservations.ps1"
. "$PSScriptRoot\..\lib\dotenv.ps1"
. "$PSScriptRoot\..\lib\local_runs.ps1"
# Ein Verbund ist ein voller Lauf: lokal gesperrt (scripts/lib/local_runs.ps1), der Abbau (-Down) bleibt frei.
if (-not $Down) { Assert-LocalFullRunAllowed -What 'Test-Verbund (bootstrap_test_stack)' -PaidRun:$RealLlm }
if ($Incremental -and -not $Reset) { throw '-Incremental nur mit -Reset (er ersetzt nur den kalten Rueckfall eines unpassenden Schnappschusses).' }
if ($Incremental -and $RealLlm) { throw '-RealLlm installiert immer kalt ohne Schnappschuss; -Incremental passt nicht dazu.' }
# Release-Kandidaten werden immer vom frischen Stand geprueft.
if ($Incremental -and (Test-TestStackReleaseRef $env:GITHUB_REF $env:GITHUB_HEAD_REF $env:GITHUB_BASE_REF)) { throw "-Incremental ist auf $($env:GITHUB_REF) ($($env:GITHUB_HEAD_REF) -> $($env:GITHUB_BASE_REF)) verboten: main, Tags und PRs nach main pruefen kalt." }

if (-not $env:N8NTEST_CONTAINER -or -not $env:N8NTEST_PORT -or -not $env:N8NTEST_STACK_PORTS) {
    throw 'N8NTEST_CONTAINER, N8NTEST_PORT und N8NTEST_STACK_PORTS setzen (eigener Verbund je Session, kein geteilter Standard).'
}
. "$PSScriptRoot\..\lib\container_lock.ps1"
Enter-TestContainerLock $env:N8NTEST_CONTAINER -Purpose 'bootstrap_test_stack.ps1'   # kein Neubau unter einem laufenden Lauf
$Names = Get-TestStackNames $env:N8NTEST_CONTAINER
$Ports = Get-TestStackPorts -Port $env:N8NTEST_PORT -CoreRange $env:N8NTEST_STACK_PORTS
$N8nUrl = "http://127.0.0.1:$($Ports.Bridge)"
$LogDir = Get-TestStackLogDir $Names.Project
$BackupDir = Join-Path $LogDir 'backup'
New-Item -ItemType Directory -Force -Path $LogDir | Out-Null
$StateVolumes = Get-TestStackStateVolumes ([System.IO.File]::ReadAllText((Join-Path $RepoRoot 'provisioning\lib\runtime.sh'), $Utf8NoBom))
$StateFile = Get-TestN8nStateFile -Container $Names.Project
$clock = [System.Diagnostics.Stopwatch]::StartNew()
function Write-Step([string]$Text) { Write-Host ("[{0,5:n0} s] {1}" -f $clock.Elapsed.TotalSeconds, $Text) -ForegroundColor Cyan }
function Show-CoreLog($Result) { if ($Verbose -and $Result.err_file -and (Test-Path $Result.err_file)) { Write-Host (Get-TestStackErrTail $Result.err_file 400) } }

$dockerOs = Invoke-Native docker @('version', '--format', '{{.Server.Os}}')
if (-not (Test-TestStackDockerLinux $dockerOs.Code $dockerOs.Output)) {
    throw 'Docker antwortet nicht oder laeuft nicht mit Linux-Containern.'
}
function Test-StackInstalled { return ((Get-TestStackVolumeLabel (& $Names.Volume 'var_la') 'io.lifeagents.install') -eq $Names.Project) }

# Remove-OwnStack -- Attrappen + Bruecke, Container (Kern ohne --delete-data), Daten-Volumes, optional Schnappschuss; Abbilder bleiben.
function Remove-OwnStack([switch]$WithSnapshot) {
    Remove-TestStackSideContainers $Names
    if ((Test-StackInstalled) -or ((Invoke-Native docker @('ps', '-aq', '--filter', "label=io.lifeagents.install=$($Names.Project)")).Output -join '')) {
        if ((Invoke-Native docker @('image', 'inspect', $Names.Image)).Code -ne 0) { throw "Abbild $($Names.Image) fehlt - der Abbau braucht den Kern daraus (erst ohne -Down bauen)." }
        $r = Invoke-TestStackCore -Names $Names -Ports $Ports -Verb uninstall -LogDir $LogDir
        Show-CoreLog $r
        Assert-TestStackCoreOk $r 'uninstall'
    }
    Remove-TestStackStateVolumes $Names $StateVolumes
    if ($WithSnapshot) { Remove-TestStackSnapshot $Names $StateVolumes }
}

if ($Down) {
    $before = Get-TestStackDockerNames
    $labeled = @((Invoke-Native docker @('ps', '-a', '--filter', "label=io.lifeagents.install=$($Names.Project)", '--format', '{{.Names}}')).Output | Where-Object { $_ })
    Write-Step "Abbau $($Names.Project) ..."
    Remove-OwnStack -WithSnapshot
    if ((Invoke-Native docker @('image', 'inspect', $Names.Image)).Code -eq 0) {
        # Die Kurzlauf-Container des Kerns (docker run --rm) verschwinden nach ihrem Ende mit Verzoegerung; bis dahin meldet
        # Docker das Abbild als benutzt. Nur darauf warten, nie mit -f entfernen.
        $deadline = (Get-Date).AddSeconds(30)
        do {
            $r = Invoke-Native docker @('image', 'rm', $Names.Image)
            $busy = $r.Code -ne 0 -and ($r.Output -join ' ') -match 'is using its referenced image'
            if ($busy) { Start-Sleep -Seconds 2 }
        } while ($busy -and (Get-Date) -lt $deadline)
        if ($r.Code -ne 0) { throw "Abbild $($Names.Image) liess sich nicht entfernen: $($r.Output -join "`n")" }
    }
    # Namenlos gewordene Vorgaenger desselben Tags (jeder Bau mit neuem Arbeitsstand): nur mit eigenem Etikett + Worktree.
    $old = @((Invoke-Native docker @('images', '-q', '--filter', 'dangling=true', '--filter', 'label=lifeagents.substrate=n8n-image',
        '--filter', "label=lifeagents.worktree=$RepoRoot")).Output | Where-Object { $_ } | Sort-Object -Unique)
    if ($old.Count) { [void](Invoke-Native docker (@('image', 'rm') + $old)) }
    Remove-Item $StateFile -Force -ErrorAction SilentlyContinue
    Remove-Item $LogDir -Recurse -Force -ErrorAction SilentlyContinue
    $finds = @(Compare-TestStackTeardown -Project $Names.Project -Before $before -After (Get-TestStackDockerNames) -Labeled $labeled)
    foreach ($h in @($finds | Where-Object { $_.Severity -eq 'hint' })) { Write-Warning $h.Text }
    $errs = @($finds | Where-Object { $_.Severity -eq 'error' })
    if ($errs.Count) { throw "Abbau-Abgleich:`n$(($errs | ForEach-Object { $_.Text }) -join "`n")" }
    Write-Step "Abgebaut: keine Reste, kein fremdes Abbild entfernt."
    return
}

# --- Abbild, Antworten, Schluessel (ohne den Verbund anzufassen) -----------------------------------------------------------
Write-Step "master-Abbild $($Names.Image) aus dem Arbeitsstand ..."
$img = New-TestStackImage -RepoRoot $RepoRoot -Names $Names -LogDir $LogDir
Write-Step "Abbild $($img.ImageId.Substring(7, 12)) (Baum $($img.Tree.Substring(0, 12)))"

# Lesart Read-DotEnvValues (umschliessende Anfuehrungszeichen fallen ab), nur die TEST_*-Schluessel.
$envValues = @{}
$dotEnv = Read-DotEnvValues (Join-Path $RepoRoot '.env')
foreach ($k in @($dotEnv.Keys | Where-Object { $_ -match '^TEST_[A-Z0-9_]+$' })) { $envValues[$k] = $dotEnv[$k] }
$windowOpen = $false
if ($RealLlm) { . (Join-Path $RepoRoot '.claude\hooks\lib\grant_window.ps1'); $windowOpen = Test-GrantWindow 'owner_grant.txt' }
$llm = Get-TestStackLlmMode -RealLlm:$RealLlm -WindowOpen $windowOpen -ApiKey ([string]$envValues['TEST_ANTHROPIC_API_KEY'])
if ($llm.Real) { Write-Step 'Echte KI (-RealLlm): Gateway ohne Weiche, Owner-Fenster offen.'; $NoSnapshot = $true }
$extra = ConvertTo-TestStackExtra -Map (Get-TestInstallEnvMap $RepoRoot) -Values $envValues -FullDeploy:$FullDeploy -SerialTools ([string]$env:LLM_GATEWAY_SERIAL_TOOLS) -Override $llm.Answers
Assert-TestStackSwitches -Names @($llm.Switches.Keys) -Allowed (Get-TestStackSwitchNames ([System.IO.File]::ReadAllText((Join-Path $RepoRoot 'provisioning\lib\stack_core.sh'), $Utf8NoBom)))
$answers = Get-TestStackAnswers -RepoRoot $RepoRoot -Names $Names -BackupDir $BackupDir -ExtraText $extra -LogDir $LogDir
$extra = $null
$composeText = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'provisioning\compose\compose.yml'), $Utf8NoBom)
# Die Weichen landen im installierten Stand (Gateway-Ziel, Telegram-Adresse des n8n-Zugangs): sie gehoeren in den Schluessel.
$switchText = (@($llm.Switches.Keys) | ForEach-Object { "$_=$($llm.Switches[$_])" }) -join "`n"
# @(if …) statt if … else { @() }: ein leerer else-Zweig liefert $null, und das ValidateSet von -Which lehnt $null ab.
$mockWhich = @(if ($llm.Real) { 'tg'; 'pl' })
$key = Get-TestStackSnapshotKey -ImageId $img.ImageId -AnswersText ($answers.Text + $switchText) -ComposeText $composeText

function Install-Stack {
    $in = Join-Path $LogDir 'answers.stdin'
    try {
        [System.IO.File]::WriteAllText($in, $answers.Text, $Utf8NoBom)
        Write-Step "stack install (Profil dev, Pakete $($answers.Packages)) ..."
        $r = Invoke-TestStackCore -Names $Names -Ports $Ports -Verb install -Rest @('--', '--profile', 'dev', '--packages', $answers.Packages) -StdinFile $in -LogDir $LogDir -Switches $llm.Switches
    } finally { Remove-Item $in -Force -ErrorAction SilentlyContinue }
    Show-CoreLog $r
    Assert-TestStackCoreOk $r 'install'
}
function Start-Stack {
    $r = Invoke-TestStackCore -Names $Names -Ports $Ports -Verb up -LogDir $LogDir
    Show-CoreLog $r
    Assert-TestStackCoreOk $r 'up'
    Write-Step "stack up: edge $($r.ports.edge), wizard $($r.ports.wizard)"
    Start-TestStackMocks $Names $RepoRoot $LogDir -Which $mockWhich
}
function Resume-Stack {
    $r = Invoke-TestStackCore -Names $Names -Ports $Ports -Verb start -LogDir $LogDir
    Show-CoreLog $r
    Assert-TestStackCoreOk $r 'start'
    Start-TestStackMocks $Names $RepoRoot $LogDir -Which $mockWhich
}

$mode = if (-not (Test-StackInstalled)) { 'cold' } elseif ($Reset) { 'reset' } else { 'warm' }
# Echte KI immer kalt: eine Installation ueber vorhandene Daten oder ein Schnappschuss bringt das Gateway-Ziel der Attrappe mit.
if ($llm.Real -and $mode -ne 'cold') { Write-Step 'Echte KI: vorhandenen Verbund abbauen, kalt neu.'; Remove-OwnStack -WithSnapshot; $mode = 'cold' }
if ($mode -eq 'reset') {
    $stored = Get-TestStackSnapshotKeyStored $Names $StateVolumes
    # Der Schluessel sagt nur, dass der Schnappschuss zum gebauten Abbild passt; laeuft der master (nach einem Lauf ohne
    # Schalter auf einem anderen Arbeitsstand) aus einem anderen Abbild, stammen er und die abgeleiteten Volumes nicht dazu.
    # Ohne master-Container gibt es nur mit der Liste von test_stack_seed.ps1 -Import (frischer Rechner) keinen fremden Lauf; ohne
    # Liste (Container von Hand entfernt) kalt neu wie zuvor.
    $mi = Invoke-Native docker @('inspect', '-f', '{{.Image}}', $Names.Master)
    $seedList = Join-Path $LogDir 'seed-services.txt'
    $running = if ($mi.Code -eq 0) { ($mi.Output -join '').Trim() } elseif (Test-Path $seedList) { $img.ImageId } else { '' }
    if ($stored -eq $key -and $running -ne $img.ImageId) { $stored = 'master-image' }
    if ($stored -ne $key -and $Incremental -and $stored) {
        Write-Step 'Schnappschuss eines aelteren Stands - zurueckspielen, dann Update auf den Arbeitsstand.'
        $mode = 'incremental'
    } elseif ($stored -ne $key) {
        $why = if (-not $stored) { 'fehlt' } elseif ($stored -eq 'master-image') { 'passt, aber der master laeuft aus einem anderen Abbild' } else { 'veraltet (Abbild, Antworten oder compose.yml geaendert)' }
        Write-Step "Schnappschuss $why - kalt neu."
        Remove-OwnStack -WithSnapshot
        $mode = 'cold'
    }
}
if ($mode -eq 'cold') {
    Remove-TestStackSnapshot $Names $StateVolumes
    Wait-SubstrateSlot -Own $Names.Project
    New-TestStackPgdata $Names $RepoRoot
    Write-Step "stack up (kalt) ..."
    Start-Stack
    if (Remove-SlotReservation -Container $Names.Project) { Write-Host "Reservierung fuer $($Names.Project) eingeloest." }
    New-Item -ItemType Directory -Force -Path $BackupDir | Out-Null
    Install-Stack
    if (-not $NoSnapshot) {
        Write-Step 'Schnappschuss der Daten-Volumes ...'
        Stop-TestStackContainers $Names
        New-TestStackSnapshot $Names $StateVolumes $key $RepoRoot
        Resume-Stack
    }
} elseif ($mode -eq 'reset') {
    Write-Step 'Schnappschuss passt: anhalten, zurueckspielen, starten ...'
    Remove-TestStackSideContainers $Names
    Stop-TestStackContainers $Names
    Restore-TestStackSnapshot $Names $StateVolumes $RepoRoot
    New-Item -ItemType Directory -Force -Path $BackupDir | Out-Null
    # Frischer Rechner (Daten per test_stack_seed.ps1 -Import, noch kein Container): `stack up` legt sie an wie nach einem
    # Neustart des Rechners; sonst `stack start` der vorhandenen.
    $any = @((Invoke-Native docker @('ps', '-aq', '--filter', "label=io.lifeagents.install=$($Names.Project)")).Output | Where-Object { $_ })
    if ($any.Count) { Resume-Stack } else {
        Start-Stack
        # `stack up` legt nur die Grund-Dienste an; n8n, Gateway, Tunnel legt sonst die Installation an. Die Liste schrieb
        # test_stack_seed.ps1 -Import; angelegt wird nur, was nach `stack up` fehlt (nie anchor/master: ihre Neuanlage risse den Pod
        # bzw. diesen docker exec ab), im master mit demselben Aufruf wie der Kern (lib/runtime.sh rt_stack_up: bis zu fünfmal bei kurzem Pull-Fehler).
        $have = @((Invoke-Native docker @('ps', '-a', '--filter', "label=com.docker.compose.project=$($Names.Project)", '--format', '{{.Label "com.docker.compose.service"}}')).Output | Where-Object { $_ })
        $svcs = @([System.IO.File]::ReadAllLines($seedList) | Where-Object { $_ -match '^[a-z0-9_-]+$' -and $_ -notin $have })
        $sh = 'set -e; . /opt/lifeagents/provisioning/lib/common.sh; . /opt/lifeagents/provisioning/lib/runtime.sh; COMPOSE_PROFILES="$(_rt_all_profiles)" rt_stack_up --no-deps ' + ($svcs -join ' ')
        if ($svcs.Count) {
            $r = Invoke-Native docker @('exec', $Names.Master, 'bash', '-c', $sh)
            # Die letzten Zeilen tragen die Schlussmeldung von _rt_retry (Versuche + Ursache); davor steht nur Pull-Fortschritt.
            if ($r.Code -ne 0) {
                $tail = ($r.Output -join "`n"); if ($tail.Length -gt 3000) { $tail = '...' + $tail.Substring($tail.Length - 3000) }
                throw "Dienste des Pakets liessen sich nicht anlegen (nach allen Wiederholungen, Ende der Ausgabe):`n$tail"
            }
            Write-Step "Dienste des Pakets angelegt: $($svcs -join ', ')"
        }
    }
    # Den Sicherungs-Ordner auf dem Rechner (BACKUP_HOST_DIR, ein Unterordner von $BackupDir) legt die Installation an; nach -Down
    # oder auf einem frischen Rechner fehlt er, und backup_test bricht im Vorlauf ab.
    $hd = ((Invoke-Native docker @('exec', $Names.Master, 'sh', '-c', "sed -n 's/^BACKUP_HOST_DIR=//p' /etc/lifeagents/core.env")).Output -join '').Trim()
    if ($hd -and $hd.StartsWith($BackupDir, [StringComparison]::OrdinalIgnoreCase)) { New-Item -ItemType Directory -Force -Path $hd | Out-Null }
} elseif ($mode -eq 'incremental') {
    # Wie der warme Weg (Update ueber vorhandene Daten), nur auf den Daten des alten Schnappschusses; der neue Schnappschuss traegt
    # danach den Schluessel des Arbeitsstands (ein spaeteres -Reset spielt ihn passend zurueck).
    Remove-TestStackSideContainers $Names
    Stop-TestStackContainers $Names
    Restore-TestStackSnapshot $Names $StateVolumes $RepoRoot
    New-Item -ItemType Directory -Force -Path $BackupDir | Out-Null
    Write-Step 'stack up + Update ueber den alten Stand ...'
    Start-Stack
    Install-Stack
    if (-not $NoSnapshot) {
        Write-Step 'Schnappschuss der Daten-Volumes (neuer Schluessel) ...'
        Stop-TestStackContainers $Names
        Remove-TestStackSnapshot $Names $StateVolumes
        New-TestStackSnapshot $Names $StateVolumes $key $RepoRoot
        Resume-Stack
    }
} else {
    Write-Step 'stack up + Installation ueber die vorhandenen Daten ...'
    Start-Stack
    Install-Stack
}

Start-TestStackBridge -Names $Names -Ports $Ports -RepoRoot $RepoRoot
$needsN8n = Test-TestStackNeedsN8n $composeText
if (-not $needsN8n) {
    # Mit echtem Modell nur Start-TestKern: Ein Dienst im Leerlauf mit echtem Schluessel koennte Geld ausgeben.
    if ($llm.Real) { Write-Warning 'Echte KI: Der Dienst kern bleibt aus (keine Uebersicht, kein Bot), bis Start-TestKern ihn einrichtet.' }
    else { Write-Step 'Dienst kern einrichten (Uebersicht, Bot gegen die Attrappen) ...'; Enable-ShippedKern -Container $Names.Master -RepoRoot $RepoRoot }
}
Wait-TestStackReady $Names $(if ($needsN8n) { $N8nUrl })
$apiKey = Get-TestStackApiKey $Names
if (-not $apiKey -and $needsN8n) { Write-Warning "Kein N8N_API_KEY in /etc/lifeagents/core.env von $($Names.Master) - die Treiber koennen die REST-API nicht nutzen." }
$cid = ((Invoke-Native docker @('inspect', '-f', '{{.Id}}', $Names.Master)).Output -join '').Trim()
Write-TestN8nState -Runtime compose -Project $Names.Project -Url $N8nUrl -ApiKey $apiKey -Container $Names.Master -ContainerId $cid -StateContainer $Names.Project
Write-Step "bereit ($mode)"
# Fuer den Seed-Job sichtbar, welcher Weg lief (free-gates.yml stack-seed liest die Datei in die Job-Zusammenfassung).
[System.IO.File]::WriteAllText((Join-Path $LogDir 'bootstrap-mode.txt'), $mode, $Utf8NoBom)

Write-Host ''
Write-Host '============================================================'
Write-Host "  Test-Verbund bereit ($mode, $([int]$clock.Elapsed.TotalSeconds) s)"
Write-Host "  Projekt:  $($Names.Project)   master: $($Names.Master)"
Write-Host "  $(if ($needsN8n) { 'n8n:      ' } else { 'Eingang:  ' })$N8nUrl   ($(if ($needsN8n) { 'REST + Webhooks' } else { 'Uebersicht im Dienst kern' }) ueber $($Names.Bridge))"
Write-Host "  State:    $StateFile"
Write-Host "  Abbau:    .\scripts\dev\bootstrap_test_stack.ps1 -Down"
Write-Host '============================================================'
