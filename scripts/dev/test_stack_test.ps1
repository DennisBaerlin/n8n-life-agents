#Requires -Version 7.6
# test_stack_test.ps1 -- die Bausteine des Test-Verbunds (scripts/lib/test_stack.ps1) ohne Docker: Projektname, Namen, Ports,
# Daten-Volumes aus runtime.sh, Schnappschuss-Schluessel, Vertrag der Kern-Ausgabe, TEST_*-Zuordnung, Zusatz-Zeilen der
# Antwort-Datei, Abbau-Abgleich, Attrappen-Weichen; dazu der Suiten-Weg (Wegwerf-Container, Tick-Pause, Unterbau-Pruefung),
# die Treiber-Bibliothek scripts/dev/test_n8n_state.ps1 (.env-Lesart, Ziel je Rolle, psql, Gateway-Cursor, Attrappen-Logs, HITL-Secret)
# und statische Pruefungen der Suiten- und Linux-Skripte. Braucht git und bash (Syntax-Pruefung erzeugter sh-Skripte).
# Den echten Weg (kalt, -Reset per Schnappschuss, -Down) beweist bootstrap_test_stack.ps1 selbst.
# Usage:  .\scripts\dev\test_stack_test.ps1     Exit-Code = Anzahl Fehler.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$repo = git -C $PSScriptRoot rev-parse --show-toplevel
. (Join-Path $repo 'scripts\lib\test_stack.ps1')
$failed = 0
function Assert-That([bool]$Ok, [string]$Name) {
    if ($Ok) { Write-Host "  [PASS] $Name" } else { Write-Host "  [FAIL] $Name" -ForegroundColor Red; $script:failed++ }
}
function Test-Throws([scriptblock]$Block) { try { & $Block | Out-Null; return $false } catch { return $true } }

# --- Projektname: klein, kurz, nie der Standardname einer echten Installation -------------------------------------------
Assert-That (-not (Test-Throws { Assert-TestStackProject 's4t0' })) 'Projekt s4t0 gilt'
foreach ($bad in @('', 'lifeagents', 'S4T0', 's4 t0', '-s4', 's4t0_x', ('a' * 41))) {
    Assert-That (Test-Throws { Assert-TestStackProject $bad }) "Projekt '$bad' wird abgelehnt"
}
$n = Get-TestStackNames 's4t0'
Assert-That ($n.Image -eq 's4t0-master:wt' -and $n.Master -eq 's4t0-master' -and $n.Core -eq 's4t0-core' -and $n.Bridge -eq 's4t0-testbridge' -and $n.Postgres -eq 's4t0-postgres') 'Namen aus dem Projekt'
Assert-That ((& $n.Volume 'pgdata') -eq 's4t0_pgdata' -and (& $n.Snapshot 'pgdata') -eq 's4t0snap_pgdata') 'Volume- und Schnappschuss-Namen'

# Ein Projekt, das auf 'snap' endet, haette als Daten-Volume den Namen eines Schnappschusses (x + snap_pgdata = xsnap_pgdata).
Assert-That (Test-Throws { Assert-TestStackProject 's4t0snap' }) "Projekt 's4t0snap' wird abgelehnt (Schnappschuss-Namen)"

# --- Ports: Bruecke = N8NTEST_PORT, die Spanne des Kerns ausdruecklich (N8NTEST_STACK_PORTS), nie abgeleitet -------------
# Abgeleitet (Port+1…) traefe den Port eines Nachbarn oder den des -b-Substrats von run_free_gates -Parallel.
$p = Get-TestStackPorts -Port '57500' -CoreRange '57510-57519'
Assert-That ($p.Bridge -eq 57500 -and $p.CoreRange -eq '57510-57519') 'Bruecke und Kern-Spanne aus den Umgebungswerten'
foreach ($bad in @('', 'x', '80', '65530')) { Assert-That (Test-Throws { Get-TestStackPorts -Port $bad -CoreRange '57510-57519' }) "Port '$bad' wird abgelehnt" }
foreach ($bad in @('', '57510', '57510-57510', '57519-57510', '57499-57501', 'a-b')) {
    Assert-That (Test-Throws { Get-TestStackPorts -Port '57500' -CoreRange $bad }) "Kern-Spanne '$bad' wird abgelehnt (fehlt, zu klein, verkehrt oder mit dem Bruecken-Port)"
}

# --- Daten-Volumes: aus runtime.sh gelesen, nicht abgeschrieben ----------------------------------------------------------
$rt = [System.IO.File]::ReadAllText((Join-Path $repo 'provisioning\lib\runtime.sh'))
$vols = Get-TestStackStateVolumes $rt
Assert-That ($vols -contains 'pgdata' -and $vols -contains 'var_la' -and $vols -contains 'n8n_home' -and $vols.Count -ge 5) 'Daten-Volumes aus runtime.sh'
Assert-That (Test-Throws { Get-TestStackStateVolumes 'kein solcher text' }) 'fehlende LA_STATE_VOLUMES-Zeile = Abbruch'

# --- Schnappschuss-Schluessel: jede Eingabe zaehlt, kein Wert im Klartext -------------------------------------------------
foreach ($r in 'refs/heads/main', 'refs/tags/v1.2.3') { Assert-That (Test-TestStackReleaseRef $r) "$r prueft kalt (kein -Incremental)" }
foreach ($r in 'refs/heads/feat/x', 'refs/pull/7/merge', 'refs/heads/mainline', 'refs/heads/integration', '') { Assert-That (-not (Test-TestStackReleaseRef $r)) "'$r' darf inkrementell" }
Assert-That (Test-TestStackReleaseRef 'refs/pull/8/merge' 'feat/x' 'main') 'PR nach main prueft kalt'
Assert-That (-not (Test-TestStackReleaseRef 'refs/pull/9/merge' 'feat/x' 'feat/y')) 'PR von feat nach feat darf inkrementell'
$k1 = Get-TestStackSnapshotKey -ImageId 'sha256:aa' -AnswersText "A=geheim`n" -ComposeText 'c'
Assert-That ($k1 -match '^[0-9a-f]{64}$') 'Schluessel = 64 Hex'
Assert-That ($k1 -eq (Get-TestStackSnapshotKey -ImageId 'sha256:aa' -AnswersText "A=geheim`n" -ComposeText 'c')) 'Schluessel stabil'
Assert-That ($k1 -ne (Get-TestStackSnapshotKey -ImageId 'sha256:ab' -AnswersText "A=geheim`n" -ComposeText 'c')) 'anderes Abbild = anderer Schluessel'
Assert-That ($k1 -ne (Get-TestStackSnapshotKey -ImageId 'sha256:aa' -AnswersText "A=anders`n" -ComposeText 'c')) 'andere Antworten = anderer Schluessel'
Assert-That ($k1 -ne (Get-TestStackSnapshotKey -ImageId 'sha256:aa' -AnswersText "A=geheim`n" -ComposeText 'd')) 'andere compose.yml = anderer Schluessel'

# --- Kern-Ausgabe: nur JSON v1, genau ein result ---------------------------------------------------------------------------
$ok = @('{"v":1,"type":"progress","step":"lock"}', '{"v":1,"type":"result","ok":true,"ports":{"edge":57501,"wizard":57502}}')
$r = Read-TestStackCoreResult $ok
Assert-That ($r.ok -eq $true -and $r.ports.edge -eq 57501) 'Kern-Ergebnis gelesen'
Assert-That ((Read-TestStackCoreResult @('{"v":1,"type":"result","ok":false,"reason":"busy"}')).reason -eq 'busy') 'ok:false wird gelesen, nicht geworfen'
Assert-That (Test-Throws { Read-TestStackCoreResult @('{"v":1,"type":"progress"}') }) 'ohne result = Abbruch'
Assert-That (Test-Throws { Read-TestStackCoreResult ($ok + $ok[1]) }) 'zwei result = Abbruch'
Assert-That (Test-Throws { Read-TestStackCoreResult (@('Text fuer Menschen') + $ok) }) 'Zeile ohne JSON v1 = Abbruch'
Assert-That (Test-Throws { Read-TestStackCoreResult @('{"v":2,"type":"result","ok":true}') }) 'v2 = Abbruch'

# --- TEST_*-Zuordnung und Zusatz-Zeilen ------------------------------------------------------
$map = Get-TestInstallEnvMap $repo
Assert-That ($map['TEST_TELEGRAM_BOT_TOKEN'] -eq 'TELEGRAM_BOT_TOKEN' -and $map['TEST_TELEGRAM_CHAT_ID'] -eq 'OWNER_CHAT_ID') 'feste TEST_*-Zuordnung'
Assert-That ($map['TEST_ADZUNA_APP_ID'] -eq 'ADZUNA_APP_ID') 'Paket-Zugang aus dem Manifest'
$extra = ConvertTo-TestStackExtra -Map $map -Values @{ TEST_TELEGRAM_BOT_TOKEN = '1:invented'; TEST_GOOGLE_API_KEY = ''; UNRELATED = 'x' } -FullDeploy -SerialTools '0'
$lines = @($extra -split "`n" | Where-Object { $_ })
Assert-That ($lines -contains 'TELEGRAM_BOT_TOKEN=1:invented') 'gesetzter TEST_*-Wert kommt als Kern-Schluessel'
Assert-That (-not ($lines -match '^GOOGLE_API_KEY=') -and -not ($lines -match 'UNRELATED')) 'leere und fremde Werte fehlen'
Assert-That ($lines -contains 'LIFEAGENTS_DEPLOY_FULL=1' -and $lines -contains 'LLM_GATEWAY_SERIAL_TOOLS=0') 'Schalter als Zeilen'
$plain = @((ConvertTo-TestStackExtra -Map $map -Values @{}) -split "`n" | Where-Object { $_ })
$want = @('LIFEAGENTS_DEPLOY_FULL=0', 'LLM_GATEWAY_KEEPALIVE_HOURS=0', 'BOT_PROFILE_PHOTO=0', 'TELEGRAM_WEBHOOK_TAKEOVER=1', 'CRON_DISABLE=refresh_fx_rates backup_telegram_copy')
Assert-That (($plain -join '|') -eq ($want -join '|')) 'ohne Werte nur die Test-Schalter mit ihren Vorgaben, in fester Reihenfolge'

# --- Eine Adresse fuer TEST_*-Zuordnung und Test-Schalter: der Bootstrap ruft scripts/lib/test_install_env.ps1 --------------
$sw = Get-TestDevSwitches -FullDeploy -SerialTools '1'
Assert-That ((@($sw.Keys) -join ',') -eq 'LIFEAGENTS_DEPLOY_FULL,LLM_GATEWAY_KEEPALIVE_HOURS,LLM_GATEWAY_SERIAL_TOOLS,BOT_PROFILE_PHOTO,TELEGRAM_WEBHOOK_TAKEOVER,CRON_DISABLE') 'Test-Schalter: feste Reihenfolge, SerialTools nur wenn gesetzt'
Assert-That ($sw['LIFEAGENTS_DEPLOY_FULL'] -eq '1' -and $sw['LLM_GATEWAY_SERIAL_TOOLS'] -eq '1') 'Schalter-Werte aus den Parametern'
# CRON_DISABLE nennt nur cron_enable-Schluessel, die genau ein Manifest deklariert: ein umbenannter Schluessel liesse den UPDATE des Seeds
# still ins Leere laufen, und die Test-Installationen holten wieder echte Kurse oder schickten die Sicherungs-Kopie in den Chat.
foreach ($k in @(([string]$sw['CRON_DISABLE']) -split '[ ,]+' | Where-Object { $_ })) {
    $owners = @(Get-ChildItem (Join-Path $repo 'packages') -Directory | Where-Object {
        $m = Join-Path $_.FullName 'manifest.json'
        (Test-Path $m) -and (($j = [System.IO.File]::ReadAllText($m) | ConvertFrom-Json).config -and $j.config.cron_enable -and ($j.config.cron_enable.PSObject.Properties.Name -contains $k)) })
    Assert-That ($owners.Count -eq 1) "CRON_DISABLE: '$k' ist cron_enable-Schluessel in genau einem Manifest"
}
Assert-That (@(([string]$sw['CRON_DISABLE']) -split '[ ,]+' | Where-Object { $_ }).Count -ge 1) 'CRON_DISABLE: mindestens ein Schluessel (sonst prueft die Schleife davor nichts)'
$stackSrc = [System.IO.File]::ReadAllText((Join-Path $repo 'scripts\dev\bootstrap_test_stack.ps1'))
Assert-That ($stackSrc -match 'ConvertTo-TestStackExtra' -and $stackSrc -match '-ExtraText \$extra') 'Verbund reicht die Zusatz-Zeilen (Werte + Schalter) an die Antwort-Datei'
Assert-That ($stackSrc -notmatch "'TEST_TELEGRAM_BOT_TOKEN'\s*=" -and $stackSrc -notmatch 'TELEGRAM_WEBHOOK_TAKEOVER=1') 'Bootstrap haelt keine eigene Kopie der Zuordnung oder der Schalter'
$js = [System.IO.File]::ReadAllText((Join-Path $repo 'tests\wizard\render_ci_answers.js'))
Assert-That ($js -notmatch 'TELEGRAM_WEBHOOK_TAKEOVER') 'render_ci_answers.js haelt keine eigene Kopie der Test-Schalter'
Assert-That (Test-Throws { ConvertTo-TestStackExtra -Map $map -Values @{} -SerialTools '2' }) 'SerialTools nur 0 oder 1'
Assert-That (Test-Throws { ConvertTo-TestStackExtra -Map $map -Values @{ TEST_TELEGRAM_BOT_TOKEN = "a`nB=1" } }) 'Zeilenumbruch im Wert = Abbruch'

# --- Abbau-Abgleich: nur Eigenes darf fehlen -----------------------------------------------------------------------------
# Eigen = Container mit dem Install-Etikett (vom Aufrufer gelesen) + Volumes <p>_* / <p>snap_* + Abbild <p>-master:wt; andere
# Objekte mit demselben Anfang (s4t0-dbtest, s4t0-wizardtest:…) gehoeren der Session, nicht dem Verbund.
$img = 's4t0-master:wt@<none>'
$before = @('s4t0-master', 's4t0-testbridge', 's4t0_pgdata', 's4t0snap_pgdata', 'fremd-n8n', 'n8nio/n8n:<none>@sha256:aa', $img, 's4t0x-master', 's4t0-dbtest', 's4t0-wizardtest:x@sha256:bb')
$labeled = @('s4t0-master', 's4t0-testbridge')
$after  = @('fremd-n8n', 'n8nio/n8n:<none>@sha256:aa', 's4t0x-master', 's4t0-dbtest', 's4t0-wizardtest:x@sha256:bb')
Assert-That (@(Compare-TestStackTeardown -Project 's4t0' -Before $before -After $after -Labeled $labeled).Count -eq 0) 'nur Objekte des Verbunds weg, Session-Objekte bleiben = kein Fund'
$f = @(Compare-TestStackTeardown -Project 's4t0' -Before $before -After ($after | Where-Object { $_ -notmatch 'n8nio' }) -Labeled $labeled)
Assert-That ($f.Count -eq 1 -and $f[0].Text -match 'n8nio/n8n' -and $f[0].Severity -eq 'error') 'fehlendes fremdes Abbild (per Digest, ohne Tag) = Fehler'
$f = @(Compare-TestStackTeardown -Project 's4t0' -Before $before -After ($after | Where-Object { $_ -ne 's4t0-dbtest' }) -Labeled $labeled)
Assert-That ($f.Count -eq 1 -and $f[0].Text -match 's4t0-dbtest' -and $f[0].Severity -eq 'hint') 'Session-Container mit gleichem Anfang zaehlt als fremd (fehlt er, ein Hinweis: ein Nachbar baut oft zugleich ab)'
$f = @(Compare-TestStackTeardown -Project 's4t0' -Before $before -After ($after | Where-Object { $_ -ne 's4t0x-master' }) -Labeled $labeled)
Assert-That ($f.Count -eq 1 -and $f[0].Text -match 's4t0x-master' -and $f[0].Severity -eq 'hint') 'Nachbar-Projekt mit gleichem Anfang (s4t0x) zaehlt als fremd'
$f = @(Compare-TestStackTeardown -Project 's4t0' -Before $before -After ($after + 's4t0_pgdata' + 's4t0-testbridge') -Labeled $labeled)
Assert-That ($f.Count -eq 2 -and @($f | Where-Object { $_.Severity -eq 'error' -and $_.Text -match 'blieb' }).Count -eq 2) 'eigener Rest nach dem Abbau (Volume, etikettierter Container) = Fund'

# --- Attrappen (tests/mock_pod/start_mocks.sh): feste Ziele ersetzen .env-Werte, Weichen nur aus der Liste des Kerns ---------
$ov = [ordered]@{ PAPERLESS_API_TOKEN = 'mock-paperless-token'; CONFIG_GENERAL_PAPERLESS_URL = 'http://127.0.0.1:8092' }
$x = @((ConvertTo-TestStackExtra -Map $map -Values @{ TEST_PAPERLESS_API_TOKEN = 'invented-from-env'; TEST_GOOGLE_API_KEY = 'h' } -Override $ov) -split "`n" | Where-Object { $_ })
Assert-That (@($x -match '^PAPERLESS_API_TOKEN=').Count -eq 1 -and $x -contains 'PAPERLESS_API_TOKEN=mock-paperless-token' -and $x -contains 'CONFIG_GENERAL_PAPERLESS_URL=http://127.0.0.1:8092' -and $x -contains 'GOOGLE_API_KEY=h') 'Override ersetzt den .env-Wert (ein Schluessel einmal) und ergaenzt neue'
$core = [System.IO.File]::ReadAllText((Join-Path $repo 'provisioning\lib\stack_core.sh'))
$sw = @(Get-TestStackSwitchNames $core)
Assert-That ($sw -contains 'LIFEAGENTS_TELEGRAM_API' -and $sw -contains 'LIFEAGENTS_LLM_UPSTREAM') 'Weichen-Namen aus stack_core.sh (SC_TEST_SWITCHES)'
Assert-That (Test-Throws { Get-TestStackSwitchNames 'kein solcher text' }) 'fehlende SC_TEST_SWITCHES-Zeile = Abbruch'
Assert-That (Test-Throws { Assert-TestStackSwitches -Names @('LIFEAGENTS_DIR') -Allowed $sw }) 'Weiche ausserhalb der Liste = Abbruch, bevor etwas laeuft'
$rows = @('s4t0-n8n|com.docker.compose.project=s4t0,io.lifeagents.install=s4t0', 's4t0-tgmock|io.lifeagents.install=s4t0,lifeagents.worktree=C:/x',
          's4t0-testbridge|io.lifeagents.install=s4t0,lifeagents.substrate=n8n-bridge,lifeagents.worktree=C:/x', 's4t0-core|io.lifeagents.install=s4t0',
          's4t0-core-next|io.lifeagents.install=s4t0', 's4t0-patchsrc|io.lifeagents.install=s4t0', 'fremd|io.lifeagents.install=other,lifeagents.worktree=C:/x')
$side = @(Select-TestStackSideContainers -Rows $rows -Project 's4t0')
Assert-That (($side -join ',') -eq 's4t0-testbridge,s4t0-tgmock') 'Neben-Container: Install- und Worktree-Etikett, ohne Compose-Projekt; nie Kurzlaeufe des Kerns, nie Fremdes'
Assert-That ($script:TestStackMockAnswers['ANTHROPIC_API_KEY'] -and $script:TestStackMockAnswers['ANTHROPIC_API_KEY'] -match 'test-fake' -and $script:TestStackMockAnswers['TELEGRAM_BOT_TOKEN'] -match 'invented') 'Verbund: Bot-Token und KI-Schluessel erfunden (kein echter Zugang in der Installation)'

# Owner-Kennung der Installation = gepairte Test-uid: Karten-Crons setzen sie beim Einspielen fest in ihre Knoten; ein Wert aus .env liesse
# den Tipp des Test-Owners an der Knopf-Freigabe scheitern und brachte eine echte Kennung in den Verbund. Gilt auch mit -RealLlm.
foreach ($real in @($false, $true)) {
    $a = (Get-TestStackLlmMode -RealLlm:$real -WindowOpen $true -ApiKey 'la-standin-real-key-0001').Answers
    $x = @((ConvertTo-TestStackExtra -Map $map -Values @{ TEST_TELEGRAM_CHAT_ID = 'from-env' } -Override $a) -split "`n" | Where-Object { $_ -match '^OWNER_CHAT_ID=' })
    Assert-That ($script:TestOwnerTelegramUid -and $x.Count -eq 1 -and $x[0] -eq "OWNER_CHAT_ID=$script:TestOwnerTelegramUid") "Verbund: Owner-Kennung ist die Test-uid, nie der .env-Wert (RealLlm=$real)"
}

# --- Echte KI (-RealLlm): nur mit Owner-Fenster und echtem Schluessel; ohne Schalter alles wie die Attrappen ----------------
$key = 'la-standin-real-key-0001'
$m = Get-TestStackLlmMode -WindowOpen $true -ApiKey $key
Assert-That (-not $m.Real -and $m.Switches['LIFEAGENTS_LLM_UPSTREAM'] -eq $script:TestStackMockSwitches['LIFEAGENTS_LLM_UPSTREAM'] -and $m.Answers['ANTHROPIC_API_KEY'] -match 'test-fake') 'ohne -RealLlm: KI-Weiche und erfundener Schluessel, auch bei offenem Fenster'
$m = Get-TestStackLlmMode -RealLlm -WindowOpen $true -ApiKey " $key "
Assert-That ($m.Real -and -not $m.Switches.Contains('LIFEAGENTS_LLM_UPSTREAM') -and $m.Switches['LIFEAGENTS_TELEGRAM_API'] -eq $script:TestStackMockSwitches['LIFEAGENTS_TELEGRAM_API'] -and $m.Answers['ANTHROPIC_API_KEY'] -eq $key -and $m.Answers['TELEGRAM_BOT_TOKEN'] -eq $script:TestStackMockAnswers['TELEGRAM_BOT_TOKEN']) '-RealLlm: keine KI-Weiche, echter Schluessel; Telegram bleibt Attrappe'
Assert-That ($script:TestStackMockSwitches.Contains('LIFEAGENTS_LLM_UPSTREAM') -and $script:TestStackMockAnswers['ANTHROPIC_API_KEY'] -match 'test-fake') '-RealLlm aendert die Attrappen-Vorgaben nicht (Kopie)'
foreach ($c in @(@{ W = $false; K = $key; N = 'Fenster zu' }, @{ W = $true; K = ''; N = 'Schluessel fehlt' }, @{ W = $true; K = 'ci-dummy-key'; N = 'CI-Platzhalter' }, @{ W = $true; K = $script:TestStackMockAnswers['ANTHROPIC_API_KEY']; N = 'erfundener Schluessel' })) {
    $msg = ''; try { [void](Get-TestStackLlmMode -RealLlm -WindowOpen $c.W -ApiKey $c.K) } catch { $msg = $_.Exception.Message }
    Assert-That ($msg -and ($c.K -eq '' -or $msg -notmatch [regex]::Escape($c.K))) "-RealLlm abgelehnt ($($c.N)), Meldung ohne Schluessel"
}
$bootText = [System.IO.File]::ReadAllText((Join-Path $repo 'scripts\dev\bootstrap_test_stack.ps1'), (New-Object System.Text.UTF8Encoding($false)))
Assert-That ($bootText -notmatch 'TestStackMockSwitches|TestStackMockAnswers' -and $bootText -match "Test-GrantWindow 'owner_grant\.txt'" -and $bootText -match '\$llm\.Switches' -and $bootText -match '-Override \$llm\.Answers') 'bootstrap: Weichen und Antworten nur aus Get-TestStackLlmMode, Fenster aus grant_window.ps1'

# --- Etikett lesen: fehlendes Volume ist $null, ein gestoertes Docker ist ein Fehler (nie „gibt es nicht“) ------------------
Assert-That ((ConvertFrom-TestStackLabelResult -Code 0 -Output @('{"io.lifeagents.install":"s4t0"}') -Label 'io.lifeagents.install') -eq 's4t0') 'Etikett gelesen'
Assert-That ((ConvertFrom-TestStackLabelResult -Code 0 -Output @('null') -Label 'x') -eq '') 'Volume ohne Etiketten = leer'
Assert-That ($null -eq (ConvertFrom-TestStackLabelResult -Code 1 -Output @('Error response from daemon: get s4t0_pgdata: no such volume') -Label 'x')) 'fehlendes Volume = $null'
Assert-That (Test-Throws { ConvertFrom-TestStackLabelResult -Code 1 -Output @('error during connect: The system cannot find the file specified.') -Label 'x' }) 'Docker-Fehler = Abbruch, nicht „fehlt“'

# --- Skripte, die der Linux-Job backup-roundtrip (free-gates.yml) fuehrt, nennen keinen Windows-Programmnamen -----------------------
# Der Job faehrt backup_roundtrip_test.ps1 unter pwsh auf Linux: dort gibt es keine Windows-Programme der Shell ("The term ... is not
# recognized"). Kindaufrufe laufen ueber den laufenden Host ((Get-Process -Id $PID).Path). Geprueft werden Befehle, Argumente und
# Zeichenketten (Tokenizer, keine Kommentare) in dem Test, dem Bootstrap und allen Bibliotheken unter scripts\lib, die sie laden.
$linuxScripts = @(Get-ChildItem (Join-Path $repo 'scripts\lib') -Filter '*.ps1') + @(Get-Item (Join-Path $repo 'scripts\dev\backup_roundtrip_test.ps1'), (Join-Path $repo 'scripts\dev\bootstrap_test_stack.ps1'))
Assert-That ($linuxScripts.Count -ge 10) "Linux-Skripte gefunden ($($linuxScripts.Count))"
$winExe = @()
foreach ($f in $linuxScripts) {
    $code = [System.IO.File]::ReadAllText($f.FullName, (New-Object System.Text.UTF8Encoding($false)))
    foreach ($tk in [System.Management.Automation.PSParser]::Tokenize($code, [ref]$null)) {
        if ($tk.Type -in 'Command', 'CommandArgument', 'String' -and $tk.Content -match '(^|[\/\s])(powershell|cmd)\.exe\b') { $winExe += "$($f.Name):$($tk.StartLine)" }
    }
}
Assert-That ($winExe.Count -eq 0) "Linux-Skripte rufen kein powershell.exe/cmd.exe auf (unter Linux nur pwsh; Host nehmen wie (Get-Process -Id `$PID).Path): $($winExe -join ', ')"  # ps-edition: muster
# --- Suiten ohne Verbund (Wegwerf-Container aus dem master-Abbild) -----------------------------------------------------------
# Ohne Docker: Namen, Argumente von docker run, Abbruch ohne Projektnamen.
$savedCt = $env:N8NTEST_CONTAINER
try {
    # Ohne eigenen Projektnamen: kein geteilter Standard.
    $env:N8NTEST_CONTAINER = $null
    Assert-That (Test-Throws { Resolve-TestSuiteContainer -Suite 'runtime_test' -RepoRoot $repo }) 'Wegwerf-Container ohne N8NTEST_CONTAINER = Abbruch (vor jedem Docker-Aufruf)'
} finally { $env:N8NTEST_CONTAINER = $savedCt }

$sn = Get-TestSuiteScratchName 's4t3a' 'runtime_test'
Assert-That ($sn -eq 's4t3a-suite-runtime-test') 'Wegwerf-Container: <projekt>-suite-<suite>'
Assert-That (Test-Throws { Get-TestSuiteScratchName 's4t3a' 'Runtime Test' }) 'Wegwerf-Container: Suiten-Name nur klein/Ziffern/_'
Assert-That (Test-Throws { Get-TestSuiteScratchName 'lifeagents' 'runtime_test' }) 'Wegwerf-Container: Projekt lifeagents = Abbruch'
$sa = @(Get-TestSuiteScratchRunArgs -Names (Get-TestStackNames 's4t3a') -Suite 'runtime_test' -RepoRoot 'C:/x')
Assert-That ($sa[0] -eq 'run' -and $sa -contains '-d' -and $sa -contains '--rm' -and $sa[($sa.IndexOf('--name') + 1)] -eq $sn) 'Wegwerf-Container: docker run -d --rm mit Namen'
Assert-That ($sa -contains 'lifeagents.worktree=C:/x' -and $sa -contains 'lifeagents.substrate=n8n-suite') 'Wegwerf-Container: Etiketten fuer den Session-Ende-Haken (Worktree + n8n-*)'
Assert-That (-not (@($sa | Where-Object { $_ -like 'io.lifeagents.install=*' }).Count) -and $sa -contains 's4t3a-master:wt') 'Wegwerf-Container: kein Install-Etikett (kein Teil des Verbunds), Abbild <projekt>-master:wt'
Assert-That (-not ($sa -contains '-e')) 'Wegwerf-Container: keine Sonder-Umgebung, die Runner setzen ihre Betriebsart selbst'
Assert-That ($sa -contains '--init') 'Wegwerf-Container: --init (PID 1 raeumt verwaiste Prozesse ab; sonst meldet ein Fall einen Zombie als lebend)'
Assert-That ($sa[-2] -eq 'sleep' -and [int]$sa[-1] -gt 0) 'Wegwerf-Container: Ruhe-Befehl mit Ablauf (raeumt sich auch bei totem Skript ab)'

. (Join-Path $repo 'scripts\lib\substrate_reservations.ps1')
$tg = Get-WorktreeComposeTargets -Worktree 'C:/x' -ContainerLines @("$sn|lifeagents.substrate=n8n-suite,lifeagents.worktree=C:/x", "fremd-suite|lifeagents.substrate=n8n-suite,lifeagents.worktree=C:/y")
Assert-That (($tg.Containers -join ',') -eq $sn) 'Session-Ende-Haken raeumt den Wegwerf-Container dieses Worktrees ab, nie den eines anderen'

# Die Suiten selbst, am Syntaxbaum gelesen (ein Treffer in einem Kommentar oder ausserhalb von finally zaehlt nicht): Eine Suite, die
# Resolve vergisst, liefe ohne eigenen Container gegen einen fremden; ein Abbau ausserhalb von finally liesse den
# Wegwerf-Container bei einem Abbruch stehen.
function Get-SuiteCommands([string]$Path, [string]$Name) {
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$null, [ref]$null)
    return @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq $Name }, $true))
}
function Get-SuiteArg($Cmd, [string]$Param) {
    $els = $Cmd.CommandElements
    for ($i = 0; $i -lt $els.Count - 1; $i++) {
        if ($els[$i] -is [System.Management.Automation.Language.CommandParameterAst] -and $els[$i].ParameterName -eq $Param) { return "$($els[$i + 1].Value)" }
    }
    return ''
}
foreach ($s in @('runtime_test', 'reachability_test', 'release_fetch_test', 'bot_profile_photo_test')) {
    $p = Join-Path $repo "scripts\dev\$s.ps1"
    $res = @(Get-SuiteCommands $p 'Resolve-TestSuiteContainer' | Where-Object { (Get-SuiteArg $_ 'Suite') -eq $s })
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($p, [ref]$null, [ref]$null)
    $inFinally = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.TryStatementAst] -and $null -ne $n.Finally }, $true) |
        Where-Object { @($_.Finally.FindAll({ param($c) $c -is [System.Management.Automation.Language.CommandAst] -and $c.GetCommandName() -eq 'Remove-TestSuiteScratch' }, $true)).Count -gt 0 })
    Assert-That ($res.Count -eq 1 -and $inFinally.Count -ge 1) "$s : ruft Resolve-TestSuiteContainer mit eigenem Namen und raeumt in finally mit Remove-TestSuiteScratch ab"
}

# --- Suiten im laufenden Verbund: Tick pausieren, Wegwerf-Einheiten neben dem echten Gateway --------------------------------
# Die Tick-Schleife des master (compose.yml) ruft jede Minute `lifeagents update --tick` und konkurriert mit den Suiten um
# Auftraege und die Update-Sperre. Die Pause ist ein Merker (UPDATE_TICK_PAUSE_FILE, update_runner.sh), den nur `update --tick` prueft:
# der Runner, der die CLI selbst aufruft, laeuft unberuehrt (ein `chmod a-x` oder Link-Tausch der CLI bremste auch ihn).
$tickOff = Get-TestStackTickScript -Action pause
$tickOn = Get-TestStackTickScript -Action resume
$pauseFile = [regex]::Match((Get-Content (Join-Path $PSScriptRoot '..\..\provisioning\lib\update_runner.sh') -Raw), 'UPDATE_TICK_PAUSE_FILE="\$\{UPDATE_TICK_PAUSE_FILE:-([^}]+)\}"').Groups[1].Value
Assert-That ($pauseFile -ne '') 'Tick: update_runner.sh nennt den Pause-Merker (UPDATE_TICK_PAUSE_FILE)'
Assert-That ($tickOff -match [regex]::Escape(": > $pauseFile") -and $tickOn -match [regex]::Escape("rm -f $pauseFile")) 'Tick: pausieren legt, fortsetzen loescht den Merker, den update_runner.sh prueft (eine Adresse)'
Assert-That (($tickOff + $tickOn) -notmatch 'usr/local/(sbin|bin)|ln -sf|chmod') 'Tick: kein Link-Tausch und kein chmod der CLI mehr'
Assert-That ((Get-Content (Join-Path $PSScriptRoot '..\..\.github\workflows\genericity.yml') -Raw) -notmatch 'usr/local/sbin') 'Tick: auch die Genericity-Pipeline tauscht keinen CLI-Link mehr (Pause-Merker)'
# Die Schleife im master (PID 1) traegt den Text `lifeagents update --tick` in ihrer eigenen Befehlszeile: ein unverankertes `pgrep -f`
# fand sie immer und die Pause lief in die Zeitgrenze. Das Muster beginnt darum am Anfang der Befehlszeile (bash <pfad>/lifeagents update).
Assert-That ($tickOff -match [regex]::Escape("pgrep -f '^[^ ]*bash [^ ]*lifeagents update --(tick|run-requested|check)'")) 'Tick: wartet nur auf echte Schritte (am Anfang der Befehlszeile verankert), nicht auf die Schleife selbst'
Assert-That ($tickOn -notmatch 'pgrep') 'Tick: Fortsetzen wartet auf nichts'
Assert-That (Test-Throws { Get-TestStackTickScript -Action 'stop' }) 'Tick: unbekannte Aktion = Abbruch'
$ta = @(Get-TestStackTickArgs -Master 's4t3b-master' -Action pause)
Assert-That ($ta[0] -eq 'exec' -and $ta[1] -eq 's4t3b-master' -and $ta[2] -eq 'sh' -and $ta[3] -eq '-c') 'Tick: docker exec nur im master dieses Verbunds'
Assert-That (Test-Throws { Get-TestStackTickArgs -Master '' -Action pause }) 'Tick: ohne master-Namen = Abbruch'

# Der laufende Unterbau muss der Verbund sein: eine Zustandsdatei ohne runtime=compose (fremder oder alter Stand) fuehrte docker-Aufrufe
# ins Leere und liefe mit irrefuehrenden Fehlern.
. (Join-Path $repo 'scripts\lib\n8ntest_state_file.ps1')
Assert-That (-not (Test-Throws { Assert-TestSuiteStateRuntime -State ([pscustomobject]@{ runtime = 'compose' }) })) 'Unterbau passt: compose kein Abbruch'
$msg = ''; try { Assert-TestSuiteStateRuntime -State ([pscustomobject]@{ container = 'x' }) } catch { $msg = $_.Exception.Message }
Assert-That ($msg -match 'bootstrap_test_stack\.ps1 -Reset') 'Unterbau passt nicht: Zustandsdatei ohne runtime = Abbruch mit Neubau-Hinweis'
Assert-That (Test-Throws { Assert-TestSuiteStateRuntime -State ([pscustomobject]@{ runtime = 'classic' }) }) 'Unterbau passt nicht: runtime=classic = Abbruch'

$un = Get-TestStackUnitName -Project 's4t3b' -Unit 'n8ntest-gwt-mock'
Assert-That ($un -eq 's4t3b-n8ntest-gwt-mock') 'Einheit: <projekt>-<einheit>'
Assert-That ((Test-Throws { Get-TestStackUnitName -Project 's4t3b' -Unit 'fremd' }) -and (Test-Throws { Get-TestStackUnitName -Project 'lifeagents' -Unit 'n8ntest-gwt' })) 'Einheit: nur n8ntest-gwt…-Namen, nie im Standard-Projekt'
$gw = @(Get-TestStackGatewayUnitArgs -Project 's4t3b' -Unit 'n8ntest-gwt-dead' -Image 'node:24-alpine@sha256:x' -Env @('LLM_GATEWAY_PORT=8097') -RepoRoot 'C:/x')
Assert-That ($gw[0] -eq 'run' -and $gw -contains '-d' -and $gw[($gw.IndexOf('--name') + 1)] -eq 's4t3b-n8ntest-gwt-dead') 'Gateway-Einheit: docker run -d mit Namen'
Assert-That ($gw[($gw.IndexOf('--network') + 1)] -eq 'container:s4t3b-anchor') 'Gateway-Einheit: im Netz-Namensraum des anchor (127.0.0.1 wie der echte Gateway)'
Assert-That ($gw[($gw.IndexOf('--user') + 1)] -eq '1000:1000' -and $gw -contains 's4t3b_gw_code:/gw:ro') 'Gateway-Einheit: Nutzer und Code-Volume wie compose.yml (gateway), Code nur lesbar'
Assert-That ($gw -contains 'lifeagents.worktree=C:/x' -and $gw -contains 'lifeagents.substrate=n8n-suite' -and -not (@($gw | Where-Object { $_ -like 'io.lifeagents.install=*' }).Count)) 'Gateway-Einheit: Etiketten fuer den Session-Ende-Haken, kein Install-Etikett'
Assert-That ($gw -contains 'LLM_GATEWAY_PORT=8097' -and ($gw -contains 'NODE_OPTIONS=--dns-result-order=ipv4first') -and -not (@($gw | Where-Object { $_ -like 'STATE_DIRECTORY=*' }).Count)) 'Gateway-Einheit: Umgebung der Suite + NODE_OPTIONS wie der echte Gateway, kein STATE_DIRECTORY (sonst schriebe sie in den echten Zaehler)'
Assert-That ($gw[-3] -eq '--entrypoint' -or $gw[-4] -eq '--entrypoint') 'Gateway-Einheit: eigener Einstieg (node), nicht das Skript des echten Gateways'
Assert-That ($gw[-1] -eq '/gw/server.js' -and $gw[-2] -eq 'node:24-alpine@sha256:x') 'Gateway-Einheit: gleicher Code /gw/server.js im Abbild des echten Gateways'
$gwl = @(Get-TestStackGatewayUnitArgs -Project 's4t3b' -Unit 'n8ntest-gwt' -Image 'i' -Env @('LLM_GATEWAY_USAGE_DIR=/tmp/gwtest_usage') -RepoRoot 'C:/x')
Assert-That ($gwl -contains '--tmpfs' -and $gwl[($gwl.IndexOf('--tmpfs') + 1)] -like '/tmp/gwtest_usage*') 'Gateway-Einheit mit Zaehler-Ordner in der Umgebung: tmpfs dafuer (Nutzer 1000 darf schreiben)'
Assert-That (-not ($gw -contains '--tmpfs')) 'Gateway-Einheit ohne Zaehler-Ordner: kein tmpfs'
$mk = @(Get-TestStackNodeUnitCreateArgs -Project 's4t3b' -Unit 'n8ntest-gwt-mock' -Image 's4t3b-master:wt' -Env @('MOCK_LLM_PORT=8096') -ScriptPath '/tmp/gwtest_mock.js' -RepoRoot 'C:/x')
Assert-That ($mk[0] -eq 'create' -and $mk[($mk.IndexOf('--network') + 1)] -eq 'container:s4t3b-anchor' -and $mk -contains 'MOCK_LLM_PORT=8096') 'Attrappen-Einheit: docker create im Namensraum des anchor (danach docker cp, docker start)'
Assert-That ($mk[-1] -eq '/tmp/gwtest_mock.js' -and $mk[-2] -eq 's4t3b-master:wt') 'Attrappen-Einheit: node + Skript im master-Abbild'

foreach ($s in @('update_chat_test', 'bot_menu_test', 'backup_test', 'llm_gateway_test')) {
    $p = Join-Path $repo "scripts\dev\$s.ps1"
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($p, [ref]$null, [ref]$null)
    $sus = @(Get-SuiteCommands $p 'Suspend-TestTimers')
    $inFinally = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.TryStatementAst] -and $null -ne $n.Finally }, $true) |
        Where-Object { @($_.Finally.FindAll({ param($c) $c -is [System.Management.Automation.Language.CommandAst] -and $c.GetCommandName() -eq 'Resume-TestTimers' }, $true)).Count -gt 0 })
    # Jede Pause steht im Rumpf eines try, dessen finally fortsetzt: scheitert die Pause selbst (der Link ist dann schon getauscht), laeuft das finally trotzdem.
    $guarded = @($sus | Where-Object { $c = $_; @($inFinally | Where-Object { $c.Extent.StartOffset -ge $_.Body.Extent.StartOffset -and $c.Extent.EndOffset -le $_.Body.Extent.EndOffset }).Count -gt 0 })
    Assert-That ($sus.Count -ge 1 -and $guarded.Count -eq $sus.Count) "$s : legt den Tick im Rumpf eines try still und setzt ihn in finally fort (auch wenn die Pause selbst scheitert)"
}
foreach ($s in @('update_chat_test', 'bot_menu_test', 'llm_gateway_test', 'backup_test', 'n8n_patch_test')) {
    $p = Join-Path $repo "scripts\dev\$s.ps1"
    Assert-That ((Get-SuiteCommands $p 'Assert-TestSuiteStateRuntime').Count -ge 1) "$s : prueft vor dem ersten docker exec, dass der Verbund laeuft (Assert-TestSuiteStateRuntime)"
}

# backup/cases.sh: der Standard-Name kommt aus der Meldung des Exports ohne Pfad. Fehlt er dort, bricht der Runner mit einem
# klaren FAIL ab, statt mit einer anderen Datei weiterzupruefen. Der Block wird aus der Datei gezogen und in bash gegen eine Meldung mit
# und ohne Namen ausgefuehrt; die Gegenprobe (Guard entfernt) belegt, dass der Test den Unterschied sieht.
$bkText = [System.IO.File]::ReadAllText((Join-Path $repo 'tests\backup\cases.sh'), (New-Object System.Text.UTF8Encoding($false)))
$bkBlock = [regex]::Match($bkText, '(?m)^fa="\$\(grep -m1 -o [^\n]*\n(?:#[^\n]*\n)*\[ -n "\$fa" \] \|\| \{ fail E\.name-aus-meldung [^\n]*\n').Value
Assert-That ($bkBlock.Length -gt 0) 'backup/cases.sh: Block fuer den Namen aus der Meldung gefunden (mit Abbruch-Guard)'
function Invoke-BackupNameBlock([string]$Block, [string]$Message) {
    $sh = "fails=0; fail() { printf 'FAIL %s: %s\n' `"`$1`" `"`$2`"; fails=`$((fails + 1)); }`n" +
          "W=`$(mktemp -d); printf '%s\n' '$Message' > `"`$W/out.e2`"; fa=''`n$Block`nprintf 'FA=%s\n' `"`$fa`"`n"
    # Datei statt stdin: bash liest das Skript byte-genau, ohne angehaengtes Zeilenende der Pipe.
    $tmp = Join-Path ([System.IO.Path]::GetTempPath()) ("bkname_" + [guid]::NewGuid().ToString('N') + '.sh')
    try {
        [System.IO.File]::WriteAllText($tmp, ($sh -replace "`r", ''), (New-Object System.Text.UTF8Encoding($false)))
        return (Invoke-Native (Get-TestStackBash) @(($tmp -replace '\\', '/')))
    } finally { Remove-Item $tmp -ErrorAction SilentlyContinue }
}
if ($bkBlock.Length -gt 0) {
    $with = Invoke-BackupNameBlock $bkBlock '[+] Backup geschrieben: C:\x\lifeagents-backup-20261121130414-kc1dab51c-vdev.nla.enc (Ordner auf dem Rechner)'
    Assert-That ($with.Code -eq 0 -and ($with.Output -join "`n") -match 'FA=lifeagents-backup-20261121130414-kc1dab51c-vdev\.nla\.enc') 'backup/cases.sh: Name aus der Meldung gelesen (auch bei Windows-Pfad)'
    $without = Invoke-BackupNameBlock $bkBlock '[+] Backup geschrieben: irgendwo'
    Assert-That ($without.Code -ne 0 -and ($without.Output -join "`n") -match 'FAIL E\.name-aus-meldung' -and ($without.Output -join "`n") -notmatch 'FA=') 'backup/cases.sh: Meldung ohne Namen = klarer FAIL und Abbruch (kein Weiterpruefen mit anderer Datei)'
    $mutated = [regex]::Replace($bkBlock, '(?m)^\s*\[ -n "\$fa" \] \|\| \{.*\}\r?\n', '')
    $mm = Invoke-BackupNameBlock $mutated '[+] Backup geschrieben: irgendwo'
    Assert-That ($mutated -ne $bkBlock -and $mm.Code -eq 0 -and ($mm.Output -join "`n") -match 'FA=\s*$') 'backup/cases.sh: Gegenprobe - ohne den Guard laeuft der Block still mit leerem Namen weiter (der Test sieht den Unterschied)'
}

# Zugang zur Datenbank in den Suiten: Eine neue Installation hat keine n8n.env. Die Zeilen kommen aus den Dateien und laufen in bash, einmal nur
# mit core.env und einmal nur mit einer alten n8n.env.
$envRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("dbzugang_" + [guid]::NewGuid().ToString('N')); $rootFwd = $repo -replace '\\', '/'
function Read-SuiteDbAccess([string]$Lines, [string]$Print, [string]$Where) {
    $la = "$envRoot/$Where" -replace '\\', '/'; [void](New-Item -ItemType Directory -Force "$la/la"); $f = $Where -eq 'neu' ? 'la/core.env' : 'n8n.env'
    [System.IO.File]::WriteAllText("$la/$f", "DB_POSTGRESDB_DATABASE=meine_db`nDB_POSTGRESDB_USER=meine_rolle`n")
    $sh = "unset N8N_DB_NAME`nexport LIFEAGENTS_DIR='$la/la' N8N_ENV_FILE='$la/n8n.env' LIB='$rootFwd'`n$Lines`nprintf 'WERT=%s\n' `"$Print`"`n"
    [System.IO.File]::WriteAllText("$la/lauf.sh", ($sh -replace "`r", ''))
    return ((Invoke-Native (Get-TestStackBash) @("$la/lauf.sh")).Output -join '|')
}
$readFile = { param($rel) [System.IO.File]::ReadAllText((Join-Path $repo $rel)) }
$menuBlock = [regex]::Match((& $readFile 'scripts/dev/bot_menu_test.ps1'), '(?s)\$sh = @"\n(.*?)\n"@').Groups[1].Value -replace '\$lib', '$LIB' -replace '\$MockPort', '1' -replace '`\$', '$' -replace '(?m)^.*(telegram_cli\.sh|_set_bot_command_menus).*$', ''
$common = '. "$LIB/provisioning/lib/common.sh"' + "`n"
foreach ($s in @(
        @('bot_menu_test.ps1', $menuBlock, '$N8N_DB_NAME', 'meine_db'),
        @('backup/roundtrip_cases.sh', ($common + [regex]::Match((& $readFile 'tests/backup/roundtrip_cases.sh'), '(?m)^\s*owner=.*$').Value), '$owner', 'meine_rolle'),
        @('backup/cases.sh', ($common + [regex]::Match((& $readFile 'tests/backup/cases.sh'), '(?m)^sw_owner=.*$').Value), '$sw_owner', 'meine_rolle'),
        @('mock_github/update_cases.sh', [regex]::Match((& $readFile 'tests/mock_github/update_cases.sh'), '(?m)^DB=.*$').Value, '$DB', 'meine_db'))) {
    foreach ($where in 'neu', 'alt') {
        $got = Read-SuiteDbAccess $s[1] $s[2] $where
        Assert-That ($got -ceq "WERT=$($s[3])") "$($s[0]) : findet den Zugang zur Datenbank auf einem Gerät ($where) ($got)"
    }
}
Remove-Item -Recurse -Force $envRoot -ErrorAction SilentlyContinue

# --- Treiber-Bibliothek (scripts/dev/test_n8n_state.ps1): .env-Lesart, Ziel je Rolle, psql, Gateway, Attrappen-Logs, HITL -------
. (Join-Path $repo 'scripts\dev\test_n8n_state.ps1')
$utf8 = New-Object System.Text.UTF8Encoding($false)
# Ein Karten-Tipp ist ein eigener Orchestrator-Lauf; er darf nie als Ergebnis des Falls gelten (sonst "tools=[]" je nach Zeitpunkt).
$tapRun = [pscustomobject]@{ data = [pscustomobject]@{ resultData = [pscustomobject]@{ runData = [pscustomobject]@{ 'Trigger normalize' = 1; 'Run hitl tap' = 1 } } } }
$mainRun = [pscustomobject]@{ data = [pscustomobject]@{ resultData = [pscustomobject]@{ runData = [pscustomobject]@{ 'Trigger normalize' = 1; 'Orchestrator agent' = 1 } } } }
$c1 = "Dauerauftrag anlegen`n`n• Name: Beispiel-Streaming`n• Betrag: 15,99 €`n• Abbuchungstag: am 1.`n• Erste Zahlung: 01.01.2027"
$c2 = "Dauerauftrag anlegen`n`n• Name: Beispiel-Streaming`n• Betrag: 15,99 €`n• Abbuchungstag: am 15.`n• Erste Zahlung: 15.01.2027"
Assert-That (-not (Compare-AdjustedCard $c1 $c2 @('Abbuchungstag', 'Erste Zahlung'))) 'Anpassen: nur die genannten Zeilen anders = kein Befund'
Assert-That ((Compare-AdjustedCard $c1 $c2.Replace('15,99', '12,99') @('Abbuchungstag', 'Erste Zahlung')) -match 'Betrag') 'Anpassen: eine andere Zeile geaendert = Befund mit Feld-Namen'
Assert-That ((Compare-AdjustedCard $c1 $c1 @('Abbuchungstag')) -match 'nichts') 'Anpassen: zweite Karte gleich der ersten = Befund'
Assert-That ((Compare-AdjustedCard $c1 '' @('Abbuchungstag')) -match 'fehlt') 'Anpassen: keine zweite Karte = Befund'
Assert-That ((Test-HitlTapExecution $tapRun) -and -not (Test-HitlTapExecution $mainRun) -and -not (Test-HitlTapExecution $null)) 'Wait-ExecResolvingGates: der Lauf eines Karten-Tipps zaehlt nicht als Ergebnis'
& {   # Karte des Dienstes kern: ohne -Kern wie bisher unbekannt (0), mit -Kern ihre Kennung, sonst wartet ein Lauf bis zur Zeitgrenze
    $script:cardRow = 'kern-6a8ce7e8-2be5-4a1a-a48d-4e4d0f972f84-2'
    function Get-TestN8nConnection { @{ Container = 'x' } }
    function Invoke-TestN8nPsql { [pscustomobject]@{ Code = 0; Output = @($script:cardRow) } }
    $tap = 'http://127.0.0.1:1/hitl-tap?cb=' + [uri]::EscapeDataString("hitl:$('a' * 32):a") + '&chat=1&msg=2'
    $k = Get-HitlExecId -Url $tap -Kern; $k0 = Get-HitlExecId -Url $tap; $script:cardRow = '4711'; $n = Get-HitlExecId -Url $tap -Kern; $script:cardRow = ''; $none = Get-HitlExecId -Url $tap -Kern
    Assert-That ($k -ceq 'kern-6a8ce7e8-2be5-4a1a-a48d-4e4d0f972f84-2' -and $k0 -eq 0 -and $n -is [int] -and $n -eq 4711 -and $none -eq 0) 'Karten-Kennung: Dienst kern als Text, n8n als Zahl, noch nicht erkennbar 0'
}
$e = ConvertFrom-DotEnvLine 'TEST_TELEGRAM_BOT_TOKEN="123456:ABC-def"'
Assert-That ($e.Name -eq 'TEST_TELEGRAM_BOT_TOKEN' -and $e.Value -eq '123456:ABC-def') '.env: doppelte Anfuehrungszeichen um den Wert fallen ab'
$e = ConvertFrom-DotEnvLine "  KEY = 'a=b c' "
Assert-That ($e.Name -eq 'KEY' -and $e.Value -eq 'a=b c') '.env: einfache Anfuehrungszeichen, Leerraum, "=" im Wert'
Assert-That ((ConvertFrom-DotEnvLine 'KEY=plain').Value -eq 'plain') '.env: ungequoteter Wert bleibt'
Assert-That ($null -eq (ConvertFrom-DotEnvLine '# KEY=x') -and $null -eq (ConvertFrom-DotEnvLine '') -and $null -eq (ConvertFrom-DotEnvLine 'ohne gleich')) '.env: Kommentar, Leerzeile, Zeile ohne "=" sind keine Eintraege'
$tmpEnv = Join-Path ([System.IO.Path]::GetTempPath()) ("dotenv_probe_" + [guid]::NewGuid().ToString('N') + '.env')
[System.IO.File]::WriteAllText($tmpEnv, "A=1`nA=`"zwei`"`nB='x'`n", $utf8)
$vals = Read-DotEnvValues $tmpEnv
Remove-Item $tmpEnv -Force
Assert-That ($vals['A'] -eq 'zwei' -and $vals['B'] -eq 'x') '.env: Read-DotEnvValues, letzte Zeile gewinnt, Anfuehrungszeichen ab'
# Kein Skript liest die .env mit einer eigenen Schleife: nur die Lesart der Bibliothek entfernt umschliessende Anfuehrungszeichen.
$own = @(Get-ChildItem (Join-Path $repo 'scripts') -Recurse -Filter '*.ps1' | Where-Object { $_.FullName -ne $PSCommandPath -and $_.Name -ne 'dotenv.ps1' } |
    Where-Object { [System.IO.File]::ReadAllText($_.FullName, $utf8) -match 'Read-DotEnvLines\b' } | ForEach-Object { $_.Name })
Assert-That ($own.Count -eq 0) "kein Skript liest .env-Zeilen selbst (Read-DotEnvValues, Import-DotEnvVariables, Get-TestEnvValue): $($own -join ', ')"

$probe = [pscustomobject]@{ url = 'http://127.0.0.1:57800'; container = 'probe-master'; api_key = 'k'; runtime = 'compose'; project = 'probe' }
$tp = ConvertTo-TestN8nTarget -State $probe
Assert-That ($tp.Master -eq 'probe-master' -and $tp.Postgres -eq 'probe-postgres' -and $tp.Gateway -eq 'probe-gateway') 'Ziel: master, postgres, gateway je eigener Container'
Assert-That ($tp.MockLogDir -eq (Join-Path (Get-TestStackLogDir 'probe') 'mocks')) 'Ziel: Attrappen-Logs im Log-Ordner des Verbunds (eine Adresse: Get-TestStackLogDir)'
Assert-That (Test-Throws { ConvertTo-TestN8nTarget -State ([pscustomobject]@{ url = 'u'; container = 'c'; runtime = 'compose' }) }) 'Ziel: compose ohne project = Abbruch'
Assert-That (Test-Throws { ConvertTo-TestN8nTarget -State ([pscustomobject]@{ url = 'u'; container = 'c' }) }) 'Ziel: Zustand ohne runtime = Abbruch'
Assert-That (Test-Throws { Get-TestN8nTarget -Container 'fremd' -State $probe }) 'Ziel: Container nicht der master = Abbruch'
Assert-That ((Get-TestN8nTarget -Container 'probe-master' -State $probe).Postgres -eq 'probe-postgres') 'Ziel: Container des Zustands = Ziel aus dem Zustand'
$a = Get-TestN8nPsqlDockerArgs -Target $tp -Database 'n8n' -PsqlArgs @('-tAc', 'SELECT 1')
Assert-That (($a -join '|') -eq 'exec|-u|postgres|probe-postgres|psql|--no-psqlrc|-X|-v|ON_ERROR_STOP=1|-d|n8n|-tAc|SELECT 1') 'psql: docker exec -u postgres im Postgres-Container'
Assert-That (((Get-TestLlmGatewayRestartArgs -Target $tp) -join '|') -eq 'restart|probe-gateway') 'Gateway: docker restart <p>-gateway'
$gl = @(
    '2026-11-20T10:00:00.100000000Z gateway listening on 127.0.0.1:8090',
    '2026-11-20T10:00:01.000000000Z {"t":"x","ev":"usage","id":1,"model":"m","input_tokens":5}',
    '2026-11-20T10:00:02.000000000Z {"t":"x","ev":"usage","id":2,"model":"m","input_tokens":7}',
    '2026-11-20T10:00:03.000000000Z {"t":"x","ev":"other"}')
Assert-That ((Get-LlmUsageCursorFromLogLines -Lines $gl) -eq '2026-11-20T10:00:03.000000000Z') 'Gateway: Cursor = neuester Zeitstempel'
# stdout und stderr kommen ueber 2>&1 ungeordnet an: eine aeltere stderr-Zeile zuletzt darf den Cursor nicht zurueckstellen.
Assert-That ((Get-LlmUsageCursorFromLogLines -Lines ($gl + '2026-11-20T09:59:59.000000000Z warn: x')) -eq '2026-11-20T10:00:03.000000000Z') 'Gateway: Cursor = groesster, nicht letzter Zeitstempel'
Assert-That ($null -eq (Get-LlmUsageCursorFromLogLines -Lines @())) 'Gateway: ohne Zeilen kein Cursor'
$u = @(Select-LlmUsageFromLogLines -Lines $gl -AfterCursor '2026-11-20T10:00:01.000000000Z')
Assert-That ($u.Count -eq 1 -and $u[0].id -eq 2) 'Gateway: nur usage-Zeilen nach dem Cursor'
$u = @(Select-LlmUsageFromLogLines -Lines $gl)
Assert-That ($u.Count -eq 2 -and $u[0].id -eq 1) 'Gateway: ohne Cursor alle usage-Zeilen, aelteste zuerst'
Assert-That ((Resolve-TestMockLogPath -Target $tp -LogFile '/tmp/mock_telegram.jsonl') -eq (Join-Path $tp.MockLogDir 'mock_telegram.jsonl')) 'Attrappen-Log: gleicher Dateiname im Log-Ordner auf dem Rechner'
$tmpLog = Join-Path ([System.IO.Path]::GetTempPath()) ('tnr_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force $tmpLog | Out-Null
try {
    $f = Join-Path $tmpLog 'mock_llm.jsonl'
    Assert-That (@(Read-TestMockLogFile -Path $f).Count -eq 0) 'Attrappen-Log: fehlende Datei = keine Eintraege'
    [System.IO.File]::WriteAllText($f, "{`"a`":1}`n`nkein json`n{`"a`":2,`"t`":`"Gr$([char]0x00FC)$([char]0x00DF)e`"}`n", $utf8)
    $r = @(Read-TestMockLogFile -Path $f)
    Assert-That ($r.Count -eq 2 -and $r[1].a -eq 2 -and $r[1].t -eq "Gr$([char]0x00FC)$([char]0x00DF)e") 'Attrappen-Log: JSON-Zeilen in Reihenfolge, Leer- und Fremdzeilen uebersprungen, UTF-8'
    # Die Attrappe haelt die Datei zum Anhaengen offen (O_APPEND): Lesen und Leeren muessen das vertragen.
    $fs = New-Object System.IO.FileStream($f, [System.IO.FileMode]::Append, [System.IO.FileAccess]::Write, [System.IO.FileShare]::ReadWrite)
    try {
        Assert-That (@(Read-TestMockLogFile -Path $f).Count -eq 2) 'Attrappen-Log: lesbar, waehrend ein Schreiber sie offen haelt'
        Clear-TestMockLogFile -Path $f
    } finally { $fs.Dispose() }
    Assert-That ((Get-Item $f).Length -eq 0) 'Attrappen-Log: Leeren kuerzt die Datei auf 0'
    Clear-TestMockLogFile -Path (Join-Path $tmpLog 'fehlt.jsonl')
    Assert-That (-not (Test-Path (Join-Path $tmpLog 'fehlt.jsonl'))) 'Attrappen-Log: Leeren einer fehlenden Datei legt keine an'
    $sf = Join-Path $tmpLog 'state.json'
    [System.IO.File]::WriteAllText($sf, '{"url":"u","container":"c","mock_llm":{"port":1}}', $utf8)
    Set-TestN8nStateBlock -StateFile $sf -Name 'mock_telegram' -Block ([ordered]@{ port = 8089; nested = @{ x = @{ y = 1 } } })
    $s = [System.IO.File]::ReadAllText($sf, $utf8) | ConvertFrom-Json
    Assert-That ($s.url -eq 'u' -and $s.mock_llm.port -eq 1 -and $s.mock_telegram.port -eq 8089 -and $s.mock_telegram.nested.x.y -eq 1) 'Zustands-Block: setzen laesst die uebrigen Felder stehen'
    Set-TestN8nStateBlock -StateFile $sf -Name 'mock_llm' -Block $null
    $s = [System.IO.File]::ReadAllText($sf, $utf8) | ConvertFrom-Json
    Assert-That (-not $s.PSObject.Properties['mock_llm'] -and $s.mock_telegram.port -eq 8089) 'Zustands-Block: $null entfernt nur diesen Block'
    $raw = [System.IO.File]::ReadAllBytes($sf)
    Assert-That (-not ($raw[0] -eq 0xEF -and $raw[1] -eq 0xBB)) 'Zustands-Block: Datei ohne BOM'
} finally { Remove-Item -Recurse -Force $tmpLog -ErrorAction SilentlyContinue }
$installed = $script:TestStackMockAnswers.TELEGRAM_BOT_TOKEN
Assert-That ([bool]$installed -and (Get-TestBotToken) -eq $installed -and $installed -eq $script:TestInventedBotToken) 'Bot-Token: das erfundene Token der Installation (eine Adresse: TestInventedBotToken)'
Assert-That ((Resolve-TestHitlBotToken) -eq $installed -and (Resolve-TestHitlBotToken -BotToken $installed) -eq $installed) 'HITL: Token der Installation, gleiches -BotToken ist ok'
Assert-That (Test-Throws { Resolve-TestHitlBotToken -BotToken 'anderes-token' }) 'HITL: abweichendes -BotToken = Abbruch'
# Erwartung = Ausgabe von deriveHitlSecretToken (n8n-nodes-base dist/nodes/Telegram/hitl/tokens.js, n8n 2.49.8) fuer dieses
# erfundene Token; aendert n8n die Ableitung, wird der Fall rot, bevor die Karten-Faelle der Suiten still mit 403 scheitern.
Assert-That ((ConvertTo-HitlTelegramSecret -BotToken '123456:test-fake-bot-token') -eq 'gvJCbrJ-AZZQFomheOVx_mEajE82sTyo2K80K26lNc4') 'HITL-Secret: Ableitung wie n8n (nur aus dem Bot-Token)'

# --- Docker-Pruefung des Bootstraps: nur Erfolg plus "linux" gilt ------------------------------------------------------------
Assert-That (Test-TestStackDockerLinux 0 @('linux')) 'Docker-Pruefung: Erfolg und linux = bereit'
Assert-That (-not (Test-TestStackDockerLinux 1 @('error during connect: open //./pipe/dockerDesktopLinuxEngine: The system cannot find the file specified.'))) 'Docker-Pruefung: Fehlermeldung mit dem Wort Linux gilt nicht als bereit'
Assert-That (-not (Test-TestStackDockerLinux 0 @('windows'))) 'Docker-Pruefung: Windows-Container gelten nicht'

# --- Mit und ohne n8n: Schalter, Bereitschaft, Kostenschutz (Docker als Attrappe) --------------------------------------------
# Der Schalter wird in die echte compose.yml gesetzt bzw. aus ihr entfernt: Der Test gilt vor und nach dem Umschalten.
$cy = [System.IO.File]::ReadAllText((Join-Path $repo 'provisioning\compose\compose.yml'), $utf8) -replace '(?m)^\s+KERN_APP:.*\r?\n', ''
$cyLine = { param($Line) $new = $cy -replace '(?m)^(\s+)(KERN_INGRESS:.*)$', "`$1`$2`n`$1$Line"; if ($new -ceq $cy) { throw 'KERN_INGRESS nicht in compose.yml' }; $new }
Assert-That (Test-TestStackNeedsN8n $cy) 'Schalter: ohne KERN_APP braucht der Verbund n8n'
Assert-That (-not (Test-TestStackNeedsN8n (& $cyLine 'KERN_APP: "on"'))) 'Schalter: KERN_APP "on" = ohne n8n'
foreach ($l in 'KERN_APP: "off"', '# KERN_APP: "on"', 'KERN_APP_PATH: "on"') { Assert-That (Test-TestStackNeedsN8n (& $cyLine $l)) "Schalter: '$l' schaltet n8n nicht ab" }
& {
    $script:down = @(); $script:web = 200
    function Invoke-Native([string]$Exe, [string[]]$Arguments) {
        $a = $Arguments -join ' '
        $part = if ($a -match 'pg_isready') { 'db' } elseif ($a -match 'kern\.env') { 'kern' } elseif ($a -match '^exec s4t0-master ') { 'master' } else { throw "unerwartet: $a" }
        [pscustomobject]@{ Code = [int]($script:down -contains $part); Output = @() }
    }
    function Get-FakeWeb { if ($script:web -ne 200) { throw 'keine Antwort' }; [pscustomobject]@{ StatusCode = 200 } }
    Set-Alias Invoke-WebRequest Get-FakeWeb
    $names = Get-TestStackNames 's4t0'
    Assert-That (@(Get-TestStackGap $names 'http://127.0.0.1:1').Count -eq 0) 'Bereitschaft: Datenbank, master, Dienst kern und n8n da = nichts fehlt'
    foreach ($c in @(@{ D = 'db'; M = 'Datenbank' }, @{ D = 'master'; M = 'master' }, @{ D = 'kern'; M = 'kern' })) {
        $script:down = @($c.D)
        foreach ($u in 'http://127.0.0.1:1', '') { $g = @(Get-TestStackGap $names $u); Assert-That ($g.Count -eq 1 -and $g[0] -match $c.M) "Bereitschaft: $($c.D) fehlt = nicht bereit (mit n8n: $([bool]$u))" }
    }
    $script:down = @(); $script:web = 0
    Assert-That ("$(Get-TestStackGap $names 'http://127.0.0.1:1')" -match '^n8n ') 'Bereitschaft: n8n gebraucht und stumm = nicht bereit'
    Assert-That (@(Get-TestStackGap $names '').Count -eq 0) 'Bereitschaft: ohne n8n zaehlt n8n nicht'
    $script:down = @('db'); $msg = ''; try { Wait-TestStackReady $names '' -TimeoutSec 0 } catch { $msg = "$_" }
    Assert-That ($msg -match 'Datenbank') 'Bereitschaft: die Meldung nach der Zeitgrenze nennt das Fehlende'
}
& {
    $script:run = @(); $script:kern = ''; $script:gw = $null; $script:fail = ''
    function Get-TestN8nTarget { $tp }
    function Get-LlmGatewayHealth { $script:gw }
    function Invoke-Native([string]$Exe, [string[]]$Arguments) {
        $part = switch ($Arguments[0]) { 'ps' { 'ps' } 'exec' { 'exec' } default { throw "unerwartet: $Arguments" } }
        if ($part -eq 'exec' -and $Arguments[1] -cne $tp.Master) { throw "falscher Container: $Arguments" }
        if ($script:fail -eq $part) { return [pscustomobject]@{ Code = 1; Output = @('http://127.0.0.1:8088') } }
        [pscustomobject]@{ Code = 0; Output = @($(if ($part -eq 'ps') { $script:run } else { $script:kern })) }
    }
    function Get-Guard([string]$Expect) { try { Assert-LlmGatewayUpstream -Container 'probe-master' -Expect $Expect; '' } catch { "$_" } }
    $m = 'http://127.0.0.1:8088'; $r = 'https://api.anthropic.com'; $old = @('probe-master', 'probe-n8n', 'probe-gateway'); $new = @('probe-master', 'probe-kern')
    foreach ($c in @(
            @{ N = 'n8n laeuft, beide Ziele Attrappe'; Run = $old; Kern = $m; Gw = $m; Mock = ''; Real = 'Mock' }
            @{ N = 'n8n laeuft, beide Ziele echt'; Run = $old; Kern = ''; Gw = $r; Mock = 'ECHTE'; Real = '' }
            @{ N = 'n8n laeuft, nur der Dienst echt'; Run = $old; Kern = ''; Gw = $m; Mock = 'kern.*ECHTE'; Real = 'Gateway.*Mock' }
            @{ N = 'n8n laeuft, nur das Gateway echt'; Run = $old; Kern = $m; Gw = $r; Mock = 'Gateway.*ECHTE'; Real = 'kern.*Mock' }
            @{ N = 'n8n laeuft, Gateway stumm'; Run = $old; Kern = $m; Gw = $null; Mock = 'antwortet'; Real = 'antwortet' }
            @{ N = 'n8n laeuft ohne Gateway'; Run = @('probe-master', 'probe-n8n'); Kern = $m; Gw = $null; Mock = 'antwortet'; Real = 'antwortet' }
            @{ N = 'ohne n8n, Attrappe'; Run = $new; Kern = $m; Gw = $null; Mock = ''; Real = 'kern.*Mock' }
            @{ N = 'ohne n8n, keine Angabe'; Run = $new; Kern = ''; Gw = $null; Mock = 'kern.*ECHTE'; Real = '' }
            @{ N = 'ohne n8n, fremde Adresse mit gleichem Anfang'; Run = $new; Kern = 'http://127.0.0.1.example.com'; Gw = $null; Mock = 'ECHTE'; Real = '' }
            @{ N = 'ohne n8n, zwei Angaben'; Run = $new; Kern = @($m, $r); Gw = $null; Mock = 'ECHTE'; Real = '' })) {
        $script:run = $c.Run; $script:kern = $c.Kern; $script:gw = if ($c.Gw) { [pscustomobject]@{ upstream = $c.Gw } }
        foreach ($e in 'mock', 'real') { $said = Get-Guard $e; Assert-That ($(if ($c[$e]) { $said -cmatch $c[$e] } else { $said -eq '' })) "Kostenschutz ($($c.N)), erwartet $e`: $(if ($c[$e]) { 'Abbruch' } else { 'laeuft' }) ($said)" }
    }
    $script:run = $new; $script:kern = $m
    foreach ($f in 'ps', 'exec') { $script:fail = $f; foreach ($e in 'mock', 'real') { Assert-That ((Get-Guard $e) -ne '') "Kostenschutz: docker $f scheitert = Abbruch, nie still kostenlos (erwartet $e)" } }
}
# Was im master laeuft, entscheidet ueber Kosten und Bereitschaft: dieselben Befehle in echter bash mit der echten Regel des Installers gegen
# Wegwerf-Dateien; ersetzt sind nur die beiden festen Ordner und curl.
& {
    $native = ${function:Invoke-Native}; $bash = Get-TestStackBash
    $box = Join-Path ([System.IO.Path]::GetTempPath()) ('kernenv_' + [guid]::NewGuid().ToString('N')); $b = $box -replace '\\', '/'
    $script:curl = 0; $script:said = ''
    function Invoke-Native([string]$Exe, [string[]]$Arguments) {
        $a = $Arguments -join ' '
        if ($a -cmatch '^exec s4t0-(postgres pg_isready|master test) ') { return [pscustomobject]@{ Code = 0; Output = @() } }
        if ("$Exe $a" -cnotmatch '^docker exec s4t0-master (ba)?sh -c ' -or $Arguments.Count -ne 5) { throw "unerwartet: $Exe $a" }
        $sh = "unset LIFEAGENTS_LLM_UPSTREAM LLM_GATEWAY_UPSTREAM; export LIFEAGENTS_DIR='$b/etc' LLM_GATEWAY_DIR='$b/gw'`n" +
            "curl() { case `"`$*`" in *' http://127.0.0.1:8095/health') printf '%s' '$script:said'; return $script:curl ;; *) return 99 ;; esac; }`n" +
            $Arguments[4].Replace('/kern/kern.env', "$b/kern/kern.env").Replace('/opt/lifeagents/', "$repo/")
        [System.IO.File]::WriteAllText("$box/run.sh", $sh, $utf8)
        & $native $bash @("$b/run.sh")
    }
    function Set-Box([hashtable]$Files) {
        Remove-Item $box -Recurse -Force -ErrorAction SilentlyContinue
        foreach ($d in 'kern', 'etc', 'gw') { [void](New-Item -ItemType Directory -Force (Join-Path $box $d)) }
        foreach ($f in $Files.Keys) { [System.IO.File]::WriteAllText("$box/$f", "FREMD=x`n$($Files[$f])`n", $utf8) }
    }
    $m = 'http://127.0.0.1:8088'; $r = 'https://modell.example'
    try {
        foreach ($c in @(
                @{ N = 'kern.env mit Attrappe'; F = @{ 'kern/kern.env' = "KERN_MODEL_URL=$m" }; Want = $m }
                @{ N = 'kern.env ohne Ziel, Weichen in core.env und gateway.env'; F = @{ 'kern/kern.env' = 'KERN_SECRET=test-kern'; 'etc/core.env' = "LIFEAGENTS_LLM_UPSTREAM=$m"; 'gw/gateway.env' = "LLM_GATEWAY_UPSTREAM=$m" }; Want = '' }
                @{ N = 'ohne kern.env, Weiche in core.env'; F = @{ 'etc/core.env' = "LIFEAGENTS_LLM_UPSTREAM=$m" }; Want = $m }
                @{ N = 'ohne kern.env, Weiche nur in gateway.env'; F = @{ 'etc/core.env' = ''; 'gw/gateway.env' = "LLM_GATEWAY_UPSTREAM=$m" }; Want = $m }
                @{ N = 'ohne kern.env, core.env gilt vor gateway.env'; F = @{ 'etc/core.env' = "LIFEAGENTS_LLM_UPSTREAM=$r"; 'gw/gateway.env' = "LLM_GATEWAY_UPSTREAM=$m" }; Want = $r }
                @{ N = 'ohne kern.env, Weiche nirgends'; F = @{ 'etc/core.env' = ''; 'gw/gateway.env' = '' }; Want = '' }
                @{ N = 'keine der Dateien'; F = @{}; Want = '' })) {
            Set-Box $c.F
            $got = try { Get-TestKernModelUrl 's4t0-master' } catch { "$_" }
            Assert-That ($got -ceq $c.Want) "Modell-Ziel des Dienstes ($($c.N)): '$($c.Want)' ($got)"
        }
        $names = Get-TestStackNames 's4t0'
        $env = @{ 'kern/kern.env' = '' }; $on = '{"ok":true,"app":{"listening":true}}'; $off = $on.Replace('true}', 'false}'); $none = '{"ok":true}'
        foreach ($c in @(@{ F = @{}; Curl = 7; Said = ''; Gap = 0; Old = 0; N = 'ohne kern.env zaehlt er nicht' }, @{ F = $env; Curl = 0; Said = $on; Gap = 0; Old = 0; N = 'antwortet mit Uebersicht' }
                @{ F = $env; Curl = 0; Said = $off; Gap = 1; Old = 0; N = 'Uebersicht lauscht nicht = nur mit n8n bereit' }, @{ F = $env; Curl = 0; Said = $none; Gap = 1; Old = 0; N = 'keine Uebersicht = nur mit n8n bereit' }
                @{ F = $env; Curl = 7; Said = ''; Gap = 1; Old = 1; N = 'stumm = nicht bereit' })) {
            Set-Box $c.F; $script:curl = $c.Curl; $script:said = $c.Said
            Assert-That (@(Get-TestStackGap $names).Count -eq $c.Gap) "Bereitschaft: Dienst kern ueber /health, $($c.N)"
            $old = & { function Get-FakeWeb { [pscustomobject]@{ StatusCode = 200 } }; Set-Alias Invoke-WebRequest Get-FakeWeb; @(Get-TestStackGap $names 'http://127.0.0.1:1').Count }
            Assert-That ($old -eq $c.Old) "Bereitschaft: Dienst kern neben n8n, $($c.N)"
        }
    } finally { Remove-Item $box -Recurse -Force -ErrorAction SilentlyContinue }
}

# --- Ausgelieferter Dienst im Verbund: der Bootstrap laesst ihn laufen, eine Suite mit Pause haelt ihn an -------------------------------
& {
    $log = [System.Collections.Generic.List[string]]::new(); $sim = @{ Url = 'http://127.0.0.1:8088'; Kern = $true; Env = $true }
    function Invoke-Native([string]$Exe, [string[]]$Arguments) {
        $a = $Arguments -join ' '; $code = 0; $out = @()
        if ($a -match 'package activate (\S+)') { $log.Add('activate') }
        elseif ($a -match '^exec \S+ grep \^(\w+)=') { $out = @("$($Matches[1])=$(@{ KERN_MODEL_URL = $sim.Url; TELEGRAM_API_URL = 'http://127.0.0.1:8089' }[$Matches[1]])") }
        elseif ($a -match '^ps ') { if ($a -notmatch 'name=\^zz-kern\$') { throw "unerwartet: $a" }; if ($sim.Kern) { $out = @('abc') } }
        elseif ($a -match '^(stop|start) .*?(\S+)$') { $log.Add("$($Matches[1])=$($Matches[2])") }
        elseif ($a -match 'tick\.pause') { $log.Add($(if ($a -match 'rm -f') { 'tick an' } else { 'tick aus' })) }
        elseif ($a -match '^exec zz-master rm -f /kern/kern\.env$') { $log.Add('kern.env weg') }
        elseif ($a -match 'test -s /kern/kern\.env') { $code = [int](-not $sim.Env) }
        elseif ($a -match '/health') { $out = @('{"ok":true,"app":{"listening":true}}') }
        [pscustomobject]@{ Code = $code; Output = $out }
    }
    Enable-ShippedKern -Container 'zz-master' -RepoRoot $repo
    Assert-That (($log -join ', ') -ceq 'activate') "Ausgelieferter Dienst: eingerichtet und nicht angehalten ($($log -join ', '))"
    $sim.Url = 'https://api.anthropic.com'
    Assert-That (Test-Throws { Enable-ShippedKern -Container 'zz-master' -RepoRoot $repo }) 'Ausgelieferter Dienst: ein anderes Modell-Ziel als die Attrappe = Abbruch'
    Assert-That ($log -ccontains 'stop=zz-kern' -and $log -ccontains 'kern.env weg') "Ausgelieferter Dienst: beim Abbruch steht er und kommt nicht wieder ($($log -join ', '))"
    $log.Clear(); Suspend-TestTimers -Container 'zz-master'; Resume-TestTimers -Container 'zz-master'
    Assert-That (($log -join ', ') -ceq 'tick aus, stop=zz-kern, start=zz-kern, tick an') "Pause: Tick und Dienst aus, danach beide an ($($log -join ', '))"
    $log.Clear(); $sim.Kern = $false; $sim.Env = $false; Suspend-TestTimers -Container 'zz-master'; Resume-TestTimers -Container 'zz-master'
    Assert-That (($log -join ', ') -ceq 'tick aus, tick an') "Pause: ein Dienst ohne kern.env bleibt aus ($($log -join ', '))"
}
$bs = Join-Path $repo 'scripts\dev\bootstrap_test_stack.ps1'
$en = @(Get-SuiteCommands $bs 'Enable-ShippedKern'); $wt = @(Get-SuiteCommands $bs 'Wait-TestStackReady')
Assert-That ($en.Count -eq 1 -and $wt.Count -eq 1 -and $en[0].Extent.StartOffset -lt $wt[0].Extent.StartOffset) 'Bootstrap: richtet den Dienst auf jedem Weg ein und wartet danach auf ihn'

# --- Attrappen scharf schalten (enable_mock_*.ps1): ohne n8n reicht der Dienst kern, mit n8n bleiben Schluessel und Gateway Pflicht -------
# Die Skripte laufen echt in einem Wegwerf-Ordner; ersetzt sind Docker, die REST-API und der Zustand des Verbunds.
& {
    $box = Join-Path ([System.IO.Path]::GetTempPath()) ('enablemock_' + [guid]::NewGuid().ToString('N')); $mk = @{}; Set-Variable LaMk $mk -Scope Global   # global: "script:" waere im gerufenen Skript dessen eigener Bereich
    [void](New-Item -ItemType Directory -Force "$box/scripts/dev", "$box/provisioning/compose", "$box/logs")
    function git { $box }
    [System.IO.File]::WriteAllText("$box/scripts/dev/test_n8n_state.ps1", @"
. '$repo/scripts/lib/test_stack.ps1'
"@ + @'

function Enter-TestSubstrateLock { }
function Get-TestN8nConnection { [pscustomobject]@{ Container = 's4t0-master'; Url = 'http://127.0.0.1:1'; ApiKey = $global:LaMk.Key } }
function Get-TestN8nStateFile { "$RepoRoot/state.json" }
function Get-TestN8nTarget { [pscustomobject]@{ Project = 's4t0'; Master = 's4t0-master' } }
function Get-TestEnvValue { 'test-fake-google' }
function Get-TestStackLogDir { "$RepoRoot/logs" }
function Start-TestStackMocks { param($Names, $RepoRoot, $LogDir, $Which, $Env) $global:LaMk.Log += "start $Which" }
function Resolve-TestMockLogPath { 'log' }
function Set-TestN8nStateBlock { param($Name, $Block) $global:LaMk.Log += "block $Name $(if ($Block) { $Block.url } else { 'weg' })" }
function Get-LlmGatewayHealth { $global:LaMk.Log += 'gateway'; if ($global:LaMk.Gateway) { [pscustomobject]@{ upstream = $global:LaMk.Gateway[0]; telegram = [pscustomobject]@{ upstream = $global:LaMk.Gateway[1] } } } }
function Invoke-RestMethod { param($Uri, $Headers, $Method, $ContentType, $Body) $global:LaMk.Log += "n8n $Method"
    [pscustomobject]@{ data = @(@('googlePalmApi', 'Google Gemini(PaLM) Api account'), @('telegramApi', 'Telegram account'), @('httpHeaderAuth', "$CredName") | ForEach-Object { [pscustomobject]@{ id = 'c1'; type = $_[0]; name = $_[1] } }) } }
function Invoke-TestN8nPsql { param($Container, $PsqlArgs) [pscustomobject]@{ Code = 0; Output = @($(if ("$PsqlArgs" -match 'core\.config') { $script:TestStackMockAnswers.Values -match '^http' } else { '2026-01-02' })) } }
function Invoke-Native([string]$Exe, [string[]]$Arguments) {
    $a = $Arguments -join ' '
    if ($a -cmatch 'KERN_MODEL_URL') { return [pscustomobject]@{ Code = 0; Output = @($global:LaMk.Kern[0]) } }
    if ($a -cmatch 'TELEGRAM_API_URL') { return [pscustomobject]@{ Code = 0; Output = @($global:LaMk.Kern[1]) } }
    if ($a -cmatch '^rm -fv s4t0-(mock-llm|tgmock|mock-pl)$') { $global:LaMk.Log += $a; return [pscustomobject]@{ Code = 0; Output = @() } }
    throw "unerwartet: $Exe $a"
}
'@, $utf8)
    $sw = $script:TestStackMockSwitches; $ok = @($sw.LIFEAGENTS_LLM_UPSTREAM, $sw.LIFEAGENTS_TELEGRAM_API); $third = @(Get-ChildItem (Join-Path $PSScriptRoot 'enable_mock_*.ps1') | ForEach-Object { $_.BaseName -replace '^enable_mock_', '' } | Where-Object { $_ -notin 'llm', 'telegram' })
    # -> Ablauf in einem Text, oder die Meldung, mit der das Skript abbricht
    function Invoke-EnableMock([string]$Name, [string]$Compose, [hashtable]$World, [hashtable]$Params = @{}) {
        [System.IO.File]::WriteAllText("$box/provisioning/compose/compose.yml", $Compose, $utf8)
        [System.IO.File]::WriteAllText("$box/state.json", '{"mock_llm":{}}', $utf8)
        Copy-Item (Join-Path $PSScriptRoot "enable_mock_$Name.ps1") "$box/scripts/dev" -Force
        $mk.Key = ''; $mk.Kern = $ok; $mk.Gateway = $null; $mk.Log = @(); foreach ($k in $World.Keys) { $mk[$k] = $World[$k] }
        try { & (Join-Path $box 'scripts/dev' "enable_mock_$Name.ps1") @Params 6>$null | Out-Null } catch { return "Abbruch: $_" }
        return ($mk.Log -join ', ')
    }
    $new = & $cyLine 'KERN_APP: "on"'
    Assert-That ($third.Count -eq 1) "drei Attrappen-Skripte, ein neues braucht hier einen Fall ($third)"
    try {
        foreach ($c in @(@('llm', 'llm', $ok[0], 'mock-llm'), @('telegram', 'tg', $ok[1], 'tgmock'), @($third[0], 'pl', @($script:TestStackMockAnswers.Values -match '^http')[0], 'mock-pl'))) {
            $got = Invoke-EnableMock $c[0] $new @{}
            Assert-That ($got -ceq "start $($c[1]), block mock_$($c[0]) $($c[2])") "enable_mock_$($c[0]) ohne n8n: kein Schluessel, keine REST-API, kein Gateway ($got)"
            $got = Invoke-EnableMock $c[0] $new @{} @{ Down = $true }
            Assert-That ($got -ceq "rm -fv s4t0-$($c[3]), block mock_$($c[0]) weg") "enable_mock_$($c[0]) -Down ohne n8n ($got)"
            Assert-That ((Invoke-EnableMock $c[0] $cy @{}) -cmatch '^Abbruch: Kein N8N_API_KEY') "enable_mock_$($c[0]) mit n8n: ohne Schluessel Abbruch"
            $got = Invoke-EnableMock $c[0] $cy @{ Key = 'test-fake-key'; Gateway = $ok }
            Assert-That ($got -cmatch '^n8n Get, start ' -and $got -cmatch 'block mock_' -and ($c[0] -in $third -or $got -cmatch 'gateway')) "enable_mock_$($c[0]) mit n8n: Credential und Gateway geprueft ($got)"
        }
        # Falsches oder fehlendes Ziel kostete Credits bzw. schriebe an echte Chats: Abbruch, und der Zustand meldet die Attrappe nicht als aktiv.
        foreach ($bad in '', 'https://modell.example') {
            foreach ($c in @(@('llm', @($bad, $ok[1])), @('telegram', @($ok[0], $bad)))) {
                $got = Invoke-EnableMock $c[0] $new @{ Kern = $c[1] }
                Assert-That ($got -cmatch '^Abbruch: Der Dienst kern' -and "$($mk.Log)" -cnotmatch 'block') "enable_mock_$($c[0]) ohne n8n: Ziel '$bad' = Abbruch ($got)"
            }
        }
    } finally { Remove-Item $box -Recurse -Force -ErrorAction SilentlyContinue; Remove-Variable LaMk -Scope Global }
}

# --- Schnappschuss: bricht die Kopie ab, bleibt kein Volume mit gueltigem Schluessel zurueck -------------------------------
# Docker als Attrappe (ueberschreibt Invoke-Native, darum am Dateiende): die Kopie (`docker run`) scheitert, alles andere gelingt.
$script:snapVols = @{}
function Invoke-Native([string]$Exe, [string[]]$Arguments) {
    switch ("$($Arguments[0]) $($Arguments[1])") {
        'volume create' { $script:snapVols[$Arguments[-1]] = $true; return [pscustomobject]@{ Code = 0; Output = @() } }
        'volume rm' { $script:snapVols.Remove($Arguments[-1]); return [pscustomobject]@{ Code = 0; Output = @() } }
        'volume inspect' {
            if ($script:snapVols.ContainsKey($Arguments[-1])) { return [pscustomobject]@{ Code = 0; Output = @('{"lifeagents.snapshot-of":"s4t0","lifeagents.snapshot-key":"k1"}') } }
            return [pscustomobject]@{ Code = 1; Output = @('Error response from daemon: get x: no such volume') }
        }
        default { return [pscustomobject]@{ Code = 1; Output = @('cp: write error: No space left on device') } }
    }
}
$snapNames = Get-TestStackNames 's4t0'
Assert-That (Test-Throws { New-TestStackSnapshot $snapNames @('pgdata', 'var_la') 'k1' 'C:/x' }) 'Schnappschuss: abgebrochene Kopie wirft'
Assert-That ($script:snapVols.Count -eq 0) 'Schnappschuss: nach abgebrochener Kopie bleibt kein Volume mit Schluessel zurueck'
Assert-That ($null -eq (Get-TestStackSnapshotKeyStored $snapNames @('pgdata', 'var_la'))) 'Schnappschuss: der naechste -Reset findet keinen passenden Schluessel'

# --- verbundfaehige Treiber ----------------------------------------------------------------------------------------------
# Die Treiber laufen im Verbund: dort gibt es weder systemd noch /opt/mock_llm.
foreach ($f in @('enable_mock_llm.ps1', 'enable_mock_telegram.ps1', 'enable_mock_paperless.ps1', 'llm_gateway_test.ps1')) {
    $t = [System.IO.File]::ReadAllText((Join-Path $repo "scripts\dev\$f"))
    Assert-That ($t -notmatch '/opt/mock_llm|systemctl|journalctl|systemd-run') "$f ohne systemd-Sonderweg (/opt/mock_llm, systemctl)"
}
foreach ($f in @(Get-ChildItem (Join-Path $repo 'tests\agent\*\cron_text_cases.json'))) {
    Assert-That ([System.IO.File]::ReadAllText($f.FullName) -notmatch '"stop_units"') "$($f.Directory.Name)/cron_text_cases.json ohne systemd-Einheiten (pause_timers)"
}

# --- Netz-Wiederholung beim Holen von Abbildern (Invoke-TestStackNetRetry): erst Fehler, dann Erfolg ----------------------------
$script:tries = 0
$flaky = { $script:tries++; [pscustomobject]@{ Code = [int]($script:tries -lt 3); Tail = if ($script:tries -lt 3) { 'Get "https://registry-1.docker.io/v2/": dial tcp 0.0.0.0:443: connect: connection refused' } else { '' } } }
$r = Invoke-TestStackNetRetry -What 'Test' -Run $flaky -DelaySec 0 6>$null
Assert-That ($r.Code -eq 0 -and $script:tries -eq 3) 'Netzfehler: der dritte Versuch gelingt, der Lauf wird nicht rot'
$script:tries = 0
$dead = { $script:tries++; [pscustomobject]@{ Code = 1; Tail = 'Error response from daemon: Get "https://x.test/v2/": net/http: TLS handshake timeout' } }
$r = Invoke-TestStackNetRetry -What 'Test' -Run $dead -Tries 4 -DelaySec 0 6>$null
Assert-That ($r.Code -eq 1 -and $script:tries -eq 4) 'Netzfehler bei jedem Versuch: nach 4 Versuchen bleibt es rot (Code 1)'
$script:tries = 0
$real = { $script:tries++; [pscustomobject]@{ Code = 1; Tail = 'ERROR: failed to solve: process "/bin/sh -c false" did not complete successfully' } }
$r = Invoke-TestStackNetRetry -What 'Test' -Run $real -DelaySec 0 6>$null
Assert-That ($r.Code -eq 1 -and $script:tries -eq 1) 'ein echter Baufehler (kein Netzfehler) wird nie wiederholt'
$script:tries = 0
$msg = (Invoke-TestStackNetRetry -What 'Abbild-Bau' -Run { $script:tries++; [pscustomobject]@{ Code = [int]($script:tries -lt 2); Tail = 'toomanyrequests: rate limit' } } -DelaySec 0 6>&1 | Out-String)
Assert-That ($msg -match 'Abbild-Bau' -and $msg -match 'Versuch 1/4' -and $msg -match 'toomanyrequests') 'die Warnung nennt Vorgang, Versuch und Ursache'

# Sichtbar im Log: ein Erfolg nach Wiederholungen nennt ihre Zahl, ein anderer Fehler beim zweiten Mal wird als solcher gemeldet.
$script:tries = 0
$msg = (Invoke-DockerNetRetry -What 'Bau' -DelaySec 0 -Run { $script:tries++; [pscustomobject]@{ Code = [int]($script:tries -lt 3); Tail = 'connection refused' } } 6>&1 | Out-String)
Assert-That ($msg -match 'Bau gelang nach 2 Wiederholung') 'Erfolg nach Wiederholungen: das Log nennt die Zahl (2)'
$script:tries = 0
$msg = (Invoke-DockerNetRetry -What 'Bau' -DelaySec 0 -Run { $script:tries++; [pscustomobject]@{ Code = 1; Tail = $(if ($script:tries -lt 2) { 'connection refused' } else { 'ERROR: failed to solve: process did not complete successfully' }) } } 6>&1 | Out-String)
Assert-That ($msg -match 'anderen Fehler \(kein Netzfehler\)' -and $script:tries -eq 2) 'erst Netzfehler, dann ein echter Baufehler: sofort rot, das Log meldet den anderen Fehler'

# --- Install-DockerImage (scripts/lib/ci_retry.ps1): Abbild vor dem Test-Lauf laden, Attrappe `docker` als Funktion ----------------
function docker {
    $script:dockerCalls += , ($args -join ' ')
    if ($args[0] -eq 'image' -and $args[1] -eq 'inspect') { $global:LASTEXITCODE = [int]($script:imageLocal ? 0 : 1); return }
    if ($args[0] -eq 'pull') {
        $script:pulls++
        if ($script:pulls -le $script:pullFails) { $global:LASTEXITCODE = 1; return $script:pullError }
        $global:LASTEXITCODE = 0; return 'sha256:x'
    }
    $global:LASTEXITCODE = 0
}
function Test-DockerInstall([bool]$Local, [int]$Fails, [string]$Err, [int]$Tries = 5) {
    $script:dockerCalls = @(); $script:imageLocal = $Local; $script:pullFails = $Fails; $script:pullError = $Err; $script:pulls = 0
    $threw = $false
    try { Install-DockerImage -Image 'node:test' -Tries $Tries -DelaySec 0 6>$null } catch { $threw = $true }
    return [pscustomobject]@{ Threw = $threw; Pulls = $script:pulls }
}
$net = 'Error response from daemon: Get "https://registry-1.docker.io/v2/": dial tcp 0.0.0.0:443: connect: connection refused'
$r = Test-DockerInstall $true 0 ''
Assert-That (-not $r.Threw -and $r.Pulls -eq 0) 'Install-DockerImage: lokal vorhanden, kein docker pull'
$r = Test-DockerInstall $false 2 $net
Assert-That (-not $r.Threw -and $r.Pulls -eq 3) 'Install-DockerImage: erst Netzfehler, dann Erfolg (3 Pulls), kein Wurf'
$r = Test-DockerInstall $false 9 $net 4
Assert-That ($r.Threw -and $r.Pulls -eq 4) 'Install-DockerImage: Netzfehler bei jedem Versuch, nach 4 Pulls rot (Wurf)'
$r = Test-DockerInstall $false 9 'Error response from daemon: manifest for node:test not found: manifest unknown'
Assert-That ($r.Threw -and $r.Pulls -eq 1) 'Install-DockerImage: ein anderer Fehler (Abbild gibt es nicht) wird nicht wiederholt'
Remove-Item Function:\docker

Write-Host "test_stack_test: $failed Fehler."
exit $failed
