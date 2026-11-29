#Requires -Version 5.1
# bootstrap_test_stack.ps1 -- Test-Substrat als Docker-Verbund, derselbe, den ein Nutzer bekommt (Gegenstueck zum klassischen
# systemd-Container bootstrap_test_n8n.ps1; beide laufen nebeneinander, Treiber lesen den Unterbau aus der Zustandsdatei).
# Ablauf: master-Abbild aus dem Arbeitsstand bauen -> `stack up` ueber den Kern -> Antwort-Datei mit dem Code des Fragebogens
# (tests/wizard/render_ci_answers.js --profile dev + TEST_*-Werte aus .env) -> `stack install -- --profile dev --packages …`
# -> REST-Bruecke -> API-Schluessel -> Zustandsdatei (runtime=compose). Nach einer kalten Installation ein Schnappschuss der
# Daten-Volumes; -Reset spielt ihn zurueck (rund 30 s statt einer Installation), wenn sein Schluessel noch passt (Abbild,
# Antwort-Datei, compose.yml), sonst kalt neu. Bausteine, Etiketten-Vertrag und Abbau-Regeln: scripts/lib/test_stack.ps1.
#
# Usage (Pflicht: Projekt $env:N8NTEST_CONTAINER, Bruecken-Port $env:N8NTEST_PORT, Port-Spanne des Kerns $env:N8NTEST_STACK_PORTS):
#   $env:N8NTEST_CONTAINER='stack1'; $env:N8NTEST_PORT='57500'; $env:N8NTEST_STACK_PORTS='57510-57519'
#   .\scripts\dev\bootstrap_test_stack.ps1             # hoch + installieren
#   … .\scripts\dev\bootstrap_test_stack.ps1 -Reset     # Schnappschuss zurueck (passt er nicht: kalt neu + neuer Schnappschuss)
#   … .\scripts\dev\bootstrap_test_stack.ps1 -Down      # Verbund, Daten, Schnappschuss, Abbild, Zustandsdatei weg
#     -Down braucht das gebaute Abbild, solange ein Verbund installiert ist (sonst Abbruch: erst ohne -Down bauen).
#   -HitlChatApproval / -FullDeploy / $env:LLM_GATEWAY_SERIAL_TOOLS wie bootstrap_test_n8n.ps1; -Verbose zeigt die Kern-Ausgabe.
#   … .\scripts\dev\bootstrap_test_stack.ps1 -ExportArchive <datei.tar>   # nach der Einrichtung: Schnappschuss + abgeleitete
#     Volumes als ein Tar (dazu <datei>.meta); fuer einen anderen Rechner desselben CI-Laufs (free-gates.yml).
#   … .\scripts\dev\bootstrap_test_stack.ps1 -ImportArchive <datei.tar>   # ohne installierten Verbund: `stack up`, anhalten, Tar in
#     alle Volumes, Schnappschuss, starten. Fehlt die Datei oder passt ihr .meta nicht (anderer Arbeitsstand, Antworten,
#     compose.yml, Weichen, Volume-Liste), wird kalt installiert: der Weg ist nie falsch, nur schneller. Die Antworten muessen aus derselben
#     .env stammen (CI gibt sie mit); der Schluessel dieses Rechners gilt danach fuer -Reset.
# Ohne Schalter auf einem vorhandenen Verbund: `stack up` (neues Abbild ersetzt den master) und eine Installation ueber die
# vorhandenen Daten, kein neuer Schnappschuss (er bliebe sonst nicht der Stand „frisch installiert“).
# Attrappen: Telegram, KI und Paperless laufen am anchor (tests/mock_pod/start_mocks.sh, nach jedem Start neu); ihre Ziele gehen
# als Test-Weichen ueber `stack install` (SC_TEST_SWITCHES im Kern) bzw. als Antworten in die Installation, das Bot-Token ist
# erfunden (scripts/lib/test_stack.ps1 TestStackMock*). Kein Aufruf verlaesst den Rechner.
# Voraussetzungen: Docker Desktop (Linux-Container), git, .env mit TEST_HARNESS_SECRET.
# Exit 0 = Verbund bereit bzw. abgebaut (fehlender API-Schluessel nur als Warnung); jeder andere Fehler wirft (Exit ungleich 0).
param(
    [switch]$Reset,
    [switch]$Down,
    [switch]$HitlChatApproval,
    [switch]$FullDeploy,
    [string]$ExportArchive,
    [string]$ImportArchive,
    [switch]$Verbose
)
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
# Schreibweise wie git sie liefert (C:/…): dieselbe wie bootstrap_test_n8n.ps1, der Haken und die Platz-Liste im Etikett
# lifeagents.worktree vergleichen.
$RepoRoot = ([string](git -C $PSScriptRoot rev-parse --show-toplevel)).Trim()
. "$PSScriptRoot\..\lib\test_stack.ps1"
. "$PSScriptRoot\..\lib\n8ntest_state_file.ps1"
. "$PSScriptRoot\..\lib\substrate_reservations.ps1"
. "$PSScriptRoot\..\lib\dotenv.ps1"

if (-not $env:N8NTEST_CONTAINER -or -not $env:N8NTEST_PORT -or -not $env:N8NTEST_STACK_PORTS) {
    throw 'N8NTEST_CONTAINER, N8NTEST_PORT und N8NTEST_STACK_PORTS setzen (eigener Verbund je Session, kein geteilter Standard).'
}
$Names = Get-TestStackNames $env:N8NTEST_CONTAINER
$Ports = Get-TestStackPorts -Port $env:N8NTEST_PORT -CoreRange $env:N8NTEST_STACK_PORTS
$N8nUrl = "http://127.0.0.1:$($Ports.Bridge)"
$LogDir = Get-TestStackLogDir $Names.Project
$BackupDir = Join-Path $LogDir 'backup'
New-Item -ItemType Directory -Force -Path $LogDir | Out-Null
$runtimeSh = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'provisioning\lib\runtime.sh'), $Utf8NoBom)
$StateVolumes = Get-TestStackStateVolumes $runtimeSh
# Abgeleitete Volumes schreibt nur der Installer (Kopf runtime.sh): ein Archiv fuer einen frischen Rechner braucht sie mit.
$derivedMatch = [regex]::Match($runtimeSh, '(?m)^LA_DERIVED_VOLUMES="([a-z0-9_ ]+)"\r?$')
if (-not $derivedMatch.Success) { throw 'LA_DERIVED_VOLUMES="…" in provisioning/lib/runtime.sh nicht gefunden.' }
$DerivedVolumes = @($derivedMatch.Groups[1].Value -split ' ' | Where-Object { $_ })
if ($ExportArchive -and ($Down -or $Reset -or $ImportArchive)) { throw '-ExportArchive steht allein (nach einer Einrichtung).' }
if ($ImportArchive -and ($Down -or $Reset)) { throw '-ImportArchive schliesst -Down und -Reset aus.' }
function Resolve-ArchivePath([string]$Path) { return $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path) }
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

# Dieselbe Lesart wie der klassische Bootstrap (Read-DotEnvValues: umschliessende Anfuehrungszeichen fallen ab), nur die TEST_*-Schluessel.
$envValues = @{}
$dotEnv = Read-DotEnvValues (Join-Path $RepoRoot '.env')
foreach ($k in @($dotEnv.Keys | Where-Object { $_ -match '^TEST_[A-Z0-9_]+$' })) { $envValues[$k] = $dotEnv[$k] }
if (-not $envValues['TEST_HARNESS_SECRET']) { Write-Warning 'TEST_HARNESS_SECRET fehlt in .env - Harness-Webhooks antworten dann 403.' }
$extra = ConvertTo-TestStackExtra -Map (Get-TestInstallEnvMap $RepoRoot) -Values $envValues -HitlChatApproval:$HitlChatApproval -FullDeploy:$FullDeploy -SerialTools ([string]$env:LLM_GATEWAY_SERIAL_TOOLS) -Override $script:TestStackMockAnswers
Assert-TestStackSwitches -Names @($script:TestStackMockSwitches.Keys) -Allowed (Get-TestStackSwitchNames ([System.IO.File]::ReadAllText((Join-Path $RepoRoot 'provisioning\lib\stack_core.sh'), $Utf8NoBom)))
$answers = Get-TestStackAnswers -RepoRoot $RepoRoot -Names $Names -BackupDir $BackupDir -ExtraText $extra -LogDir $LogDir
$extra = $null
$composeText = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'provisioning\compose\compose.yml'), $Utf8NoBom)
# Die Weichen landen im installierten Stand (Gateway-Ziel, Telegram-Adresse des n8n-Zugangs): sie gehoeren in den Schluessel.
$switchText = (@($script:TestStackMockSwitches.Keys) | ForEach-Object { "$_=$($script:TestStackMockSwitches[$_])" }) -join "`n"
$key = Get-TestStackSnapshotKey -ImageId $img.ImageId -AnswersText ($answers.Text + $switchText) -ComposeText $composeText
# Merkmale fuer ein Archiv auf einem anderen Rechner: die Abbild-ID ist dort eine andere (Bau-Zeitpunkte), der Baum nicht.
$archiveMeta = [ordered]@{ v = 1; tree = $img.Tree; answers = (Get-TestStackSha256 ($answers.Text + $switchText))
    compose = (Get-TestStackSha256 $composeText); state = ($StateVolumes -join ' ') }
$archiveMetaJson = $archiveMeta | ConvertTo-Json -Compress

# Abgeleitete Volumes, die es gibt: ein Profil-Dienst, der nicht laeuft (lan, wan), hat keins, und ein --mount auf einen fehlenden
# Namen legte ein Volume ohne die Etiketten von Compose an.
function Get-ExistingDerivedVolumes { return @($DerivedVolumes | Where-Object { (Invoke-Native docker @('volume', 'inspect', (& $Names.Volume $_))).Code -eq 0 }) }
# Split-ArchivePath <pfad> -> Ordner + Dateiname; der Name geht unquotiert in sh -c, darum nur [A-Za-z0-9._-].
function Split-ArchivePath([string]$Path) {
    $full = Resolve-ArchivePath $Path; $leaf = Split-Path -Leaf $full
    if ($leaf -cnotmatch '^[A-Za-z0-9._-]+$') { throw "Archiv-Dateiname '$leaf' nur aus Buchstaben, Ziffern, . _ -." }
    return [pscustomobject]@{ Full = $full; Dir = (Split-Path -Parent $full); Leaf = $leaf }
}
# Invoke-ArchiveTar <tar-Befehl> <Ordner> <zusaetzliche --mount-Argumente> -- Kurzlauf aus dem eigenen Abbild ohne Netz, der
# Ordner auf dem Rechner haengt unter /out. Volume-Namen sind feste Bezeichner aus runtime.sh ([a-z0-9_]).
function Invoke-ArchiveTar([string]$Sh, [string]$Dir, [string[]]$Mounts) {
    $a = @('run', '--rm', '--network', 'none', '--label', "lifeagents.worktree=$RepoRoot", '--mount', "type=bind,src=$Dir,dst=/out") + $Mounts
    $r = Invoke-Native docker ($a + @($Names.Image, 'sh', '-c', $Sh))
    if ($r.Code -ne 0) { throw "Archiv-Kurzlauf fehlgeschlagen: $($r.Output -join "`n")" }
}

if ($ExportArchive) {
    # Quelle sind die Schnappschuss-Volumes (bei angehaltenem Verbund kopiert, also stimmig, ohne erneutes Anhalten) und die
    # abgeleiteten Volumes, die nach der Installation niemand mehr schreibt.
    if (-not (Test-StackInstalled)) { throw '-ExportArchive braucht einen eingerichteten Verbund (erst ohne Schalter oder mit -Reset).' }
    if ((Get-TestStackSnapshotKeyStored $Names $StateVolumes) -ne $key) { throw '-ExportArchive: Schnappschuss fehlt oder passt nicht zum Arbeitsstand (erst -Reset).' }
    $ap = Split-ArchivePath $ExportArchive
    $path = $ap.Full; $dir = $ap.Dir; $leaf = $ap.Leaf
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    Remove-Item $path, "$path.meta" -Force -ErrorAction SilentlyContinue
    $mounts = @(foreach ($s in $StateVolumes) { '--mount'; "type=volume,src=$(& $Names.Snapshot $s),dst=/from/$s,readonly" }) +
              @(foreach ($s in (Get-ExistingDerivedVolumes)) { '--mount'; "type=volume,src=$(& $Names.Volume $s),dst=/from/$s,readonly" })
    Write-Step "Archiv $leaf ..."
    # Lesbar fuer den Runner-Nutzer (upload-artifact): der Kurzlauf schreibt als root.
    Invoke-ArchiveTar "tar -C /from --numeric-owner -cpf /out/$leaf . && chmod 0644 /out/$leaf" $dir $mounts
    [System.IO.File]::WriteAllText("$path.meta", $archiveMetaJson, $Utf8NoBom)
    Write-Step ("Archiv fertig: {0:n0} MB" -f ((Get-Item $path).Length / 1MB))
    return
}

function Install-Stack {
    $in = Join-Path $LogDir 'answers.stdin'
    try {
        [System.IO.File]::WriteAllText($in, $answers.Text, $Utf8NoBom)
        Write-Step "stack install (Profil dev, Pakete $($answers.Packages)) ..."
        $r = Invoke-TestStackCore -Names $Names -Ports $Ports -Verb install -Rest @('--', '--profile', 'dev', '--packages', $answers.Packages) -StdinFile $in -LogDir $LogDir -Switches $script:TestStackMockSwitches
    } finally { Remove-Item $in -Force -ErrorAction SilentlyContinue }
    Show-CoreLog $r
    Assert-TestStackCoreOk $r 'install'
}
function Start-Stack {
    $r = Invoke-TestStackCore -Names $Names -Ports $Ports -Verb up -LogDir $LogDir
    Show-CoreLog $r
    Assert-TestStackCoreOk $r 'up'
    Write-Step "stack up: edge $($r.ports.edge), wizard $($r.ports.wizard)"
    Start-TestStackMocks $Names $RepoRoot $LogDir
}
function Resume-Stack {
    $r = Invoke-TestStackCore -Names $Names -Ports $Ports -Verb start -LogDir $LogDir
    Show-CoreLog $r
    Assert-TestStackCoreOk $r 'start'
    Start-TestStackMocks $Names $RepoRoot $LogDir
}

$mode = if (-not (Test-StackInstalled)) { 'cold' } elseif ($Reset) { 'reset' } else { 'warm' }
if ($ImportArchive) {
    $ap = Split-ArchivePath $ImportArchive; $path = $ap.Full
    $why = ''
    if ($mode -ne 'cold') { $why = 'Verbund ist schon eingerichtet' }
    elseif (-not (Test-Path $path) -or -not (Test-Path "$path.meta")) { $why = 'Datei oder .meta fehlt' }
    elseif ([System.IO.File]::ReadAllText("$path.meta", $Utf8NoBom).Trim() -ne $archiveMetaJson) { $why = 'passt nicht (Arbeitsstand, Antworten, compose.yml oder Volume-Liste)' }
    if ($why) { Write-Step "Archiv nicht genutzt: $why - normaler Weg ($mode)." } else { $mode = 'archive' }
}
if ($mode -eq 'reset') {
    $stored = Get-TestStackSnapshotKeyStored $Names $StateVolumes
    # Der Schluessel sagt nur, dass der Schnappschuss zum gebauten Abbild passt; laeuft der master (nach einem Lauf ohne
    # Schalter auf einem anderen Arbeitsstand) aus einem anderen Abbild, stammen er und die abgeleiteten Volumes nicht dazu.
    $running = ((Invoke-Native docker @('inspect', '-f', '{{.Image}}', $Names.Master)).Output -join '').Trim()
    if ($stored -eq $key -and $running -ne $img.ImageId) { $stored = 'master-image' }
    if ($stored -ne $key) {
        $why = if (-not $stored) { 'fehlt' } elseif ($stored -eq 'master-image') { 'passt, aber der master laeuft aus einem anderen Abbild' } else { 'veraltet (Abbild, Antworten oder compose.yml geaendert)' }
        Write-Step "Schnappschuss $why - kalt neu."
        Remove-OwnStack -WithSnapshot
        $mode = 'cold'
    }
}
if ($mode -eq 'archive') {
    # `stack up` legt Volumes (mit den Etiketten des Kerns) und Container an wie beim kalten Weg; der Inhalt kommt dann aus dem
    # Archiv statt aus einer Installation. Scheitert ein Schritt, wird alles Eigene abgebaut und kalt installiert (nie halber Stand).
    try {
        Remove-TestStackSnapshot $Names $StateVolumes
        Wait-SubstrateSlot -Own $Names.Project
        New-TestStackPgdata $Names $RepoRoot
        Write-Step "stack up (Archiv) ..."
        Start-Stack
        if (Remove-SlotReservation -Container $Names.Project) { Write-Host "Reservierung fuer $($Names.Project) eingeloest." }
        New-Item -ItemType Directory -Force -Path $BackupDir | Out-Null
        Remove-TestStackSideContainers $Names
        Stop-TestStackContainers $Names
        Write-Step 'Archiv in die Volumes ...'
        $all = @($StateVolumes) + @(Get-ExistingDerivedVolumes)
        $mounts = @(foreach ($s in $all) { '--mount'; "type=volume,src=$(& $Names.Volume $s),dst=/to/$s" })
        $sh = 'set -e; for v in ' + ($all -join ' ') + '; do find /to/$v -mindepth 1 -delete; done; tar -C /to --numeric-owner -xpf /out/' + $ap.Leaf
        Invoke-ArchiveTar $sh $ap.Dir $mounts
        Write-Step 'Schnappschuss der Daten-Volumes ...'
        New-TestStackSnapshot $Names $StateVolumes $key $RepoRoot
        Resume-Stack
    } catch {
        Write-Step "Archiv nicht genutzt: Einspielen scheiterte ($($_.Exception.Message)) - abbauen, kalt neu."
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
    Write-Step 'Schnappschuss der Daten-Volumes ...'
    Stop-TestStackContainers $Names
    New-TestStackSnapshot $Names $StateVolumes $key $RepoRoot
    Resume-Stack
} elseif ($mode -eq 'reset') {
    Write-Step 'Schnappschuss passt: anhalten, zurueckspielen, starten ...'
    Remove-TestStackSideContainers $Names
    Stop-TestStackContainers $Names
    Restore-TestStackSnapshot $Names $StateVolumes $RepoRoot
    Resume-Stack
} else {
    Write-Step 'stack up + Installation ueber die vorhandenen Daten ...'
    Start-Stack
    Install-Stack
}

Start-TestStackBridge -Names $Names -Ports $Ports -RepoRoot $RepoRoot
Wait-TestStackReady $N8nUrl
$apiKey = Get-TestStackApiKey $Names
if (-not $apiKey) { Write-Warning "Kein N8N_API_KEY in /etc/lifeagents/core.env von $($Names.Master) - die Treiber koennen die REST-API nicht nutzen." }
$cid = ((Invoke-Native docker @('inspect', '-f', '{{.Id}}', $Names.Master)).Output -join '').Trim()
Write-TestN8nState -Runtime compose -Project $Names.Project -Url $N8nUrl -ApiKey $apiKey -Container $Names.Master -ContainerId $cid -StateContainer $Names.Project
Write-Step "bereit ($mode)"

Write-Host ''
Write-Host '============================================================'
Write-Host "  Test-Verbund bereit ($mode, $([int]$clock.Elapsed.TotalSeconds) s)"
Write-Host "  Projekt:  $($Names.Project)   master: $($Names.Master)"
Write-Host "  n8n:      $N8nUrl   (REST + Webhooks ueber $($Names.Bridge))"
Write-Host "  State:    $StateFile"
Write-Host "  Abbau:    .\scripts\dev\bootstrap_test_stack.ps1 -Down"
Write-Host '============================================================'
