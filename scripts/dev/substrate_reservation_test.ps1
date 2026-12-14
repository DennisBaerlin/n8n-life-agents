#Requires -Version 7.6
# Test der Substrat-Platz-Reservierung: scripts/lib/substrate_reservations.ps1 (Logik, wie Wait-SubstrateSlot sie nutzt) und
# scripts/reserve_substrate_slot.ps1 (Bedienung), dazu DB-Ports und Wait-SubstrateSlot. Kein Substrat, keine Kosten; Dateien nur in
# einem Temp-Ordner.
# Der Abschnitt "Verbund echt" legt Wegwerf-Projekte s4t5* aus busybox:latest an (nie geladen, keine Ports) und prueft Zaehlung,
# Abbau, SessionEnd-Hook und stop_test_containers.ps1 -ComposeOnly gegen fremde Verbuende; ohne Docker oder busybox entfaellt er.
# Unter Windows prueft eine Docker-Attrappe (docker.cmd) den SessionEnd-Hook zusaetzlich ohne Docker.
# Usage:  .\scripts\dev\substrate_reservation_test.ps1
# Exit-Code = Anzahl Fehler.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$repo = git -C $PSScriptRoot rev-parse --show-toplevel
$sandbox = Join-Path $env:TEMP ("substrate_reservation_" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Force $sandbox | Out-Null
$file = Join-Path $sandbox 'substrate_reservations.txt'
$lib = Join-Path $repo 'scripts\lib\substrate_reservations.ps1'
$cli = Join-Path $repo 'scripts\reserve_substrate_slot.ps1'
$failed = 0
function Assert-That($name, [bool]$ok, $detail = '') {
    if ($ok) { Write-Host "  [PASS] $name" }
    else { Write-Host "  [FAIL] $name $detail" -ForegroundColor Red; $script:failed++ }
}
function Reset-File { if (Test-Path $file) { Remove-Item $file -Force } }

. $lib
$t0 = [datetime]::new(2026, 11, 6, 10, 0, 0, [DateTimeKind]::Utc)
# Ersetzt das Lesen von `docker ps` in diesem Ablauf: Ohne -InUse lesen die Reservierungen belegte Ports selbst, das Ergebnis
# hinge sonst von den Containern am Rechner ab. Zaehlt die Aufrufe fuer den Fall "-InUse angegeben = kein Lesen".
$script:fakeHostPorts = @(); $script:hostPortReads = 0
function Get-DockerHostPorts { $script:hostPortReads++; return @($script:fakeHostPorts) }

Write-Host 'Reservierungsliste:'
Reset-File
Assert-That 'ohne Datei: leer' (@(Read-SlotReservations -File $file -Now $t0).Count -eq 0)
[void](Add-SlotReservation -File $file -Container 'sub-a' -By 'leitung' -Now $t0)
$r = @(Read-SlotReservations -File $file -Now $t0)
Assert-That 'eintragen: eine Zeile' ($r.Count -eq 1 -and $r[0].Container -eq 'sub-a' -and $r[0].By -eq 'leitung')
$bytes = [System.IO.File]::ReadAllBytes($file)
Assert-That 'UTF-8 ohne BOM' (-not ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF))
[void](Add-SlotReservation -File $file -Container 'sub-a' -By 'leitung' -Now $t0.AddMinutes(10))
$r = @(Read-SlotReservations -File $file -Now $t0.AddMinutes(10))
Assert-That 'doppelt eintragen: eine Zeile, Frist neu' ($r.Count -eq 1 -and $r[0].Since -eq $t0.AddMinutes(10))
[void](Add-SlotReservation -File $file -Container 'sub-b' -By 'leitung' -Now $t0.AddMinutes(10))
Assert-That 'zweiter Container: zwei Zeilen' (@(Read-SlotReservations -File $file -Now $t0.AddMinutes(10)).Count -eq 2)
Assert-That 'Frist: ein Minute vor Ablauf gueltig' (@(Read-SlotReservations -File $file -Now $t0.AddMinutes(10 + $SlotReservationTtlMin - 1)).Count -eq 2)
Assert-That 'Frist: nach Ablauf verfallen' (@(Read-SlotReservations -File $file -Now $t0.AddMinutes(10 + $SlotReservationTtlMin + 1)).Count -eq 0)
Assert-That 'Frist ist 60 Min' ($SlotReservationTtlMin -eq 60)
Assert-That 'freigeben: Treffer' (Remove-SlotReservation -File $file -Container 'sub-a' -Now $t0.AddMinutes(10))
Assert-That 'freigeben: nur der eine weg' ((@(Read-SlotReservations -File $file -Now $t0.AddMinutes(10)) | ForEach-Object Container) -join ',' -eq 'sub-b')
Assert-That 'freigeben: unbekannter Container = kein Treffer' (-not (Remove-SlotReservation -File $file -Container 'gibt-es-nicht' -Now $t0.AddMinutes(10)))
[System.IO.File]::AppendAllText($file, "kaputte zeile`r`n")
Assert-That 'kaputte Zeile wird uebergangen' (@(Read-SlotReservations -File $file -Now $t0.AddMinutes(10)).Count -eq 1)
Assert-That 'eintragen: eigener Halter erneuert = Treffer' ((Add-SlotReservation -File $file -Container 'sub-b' -By 'leitung' -Now $t0.AddMinutes(11)) -eq $true)
Assert-That 'Platz: anderer Halter erneuert (Zusage der Leitung, die Session traegt selbst ein)' ((Add-SlotReservation -File $file -Container 'sub-b' -By 'session' -Now $t0.AddMinutes(12)) -eq $true)
Assert-That 'Platz: Halter und Frist neu' ((@(Read-SlotReservations -File $file -Now $t0.AddMinutes(12) | Where-Object Container -EQ 'sub-b') | ForEach-Object { "$($_.By)@$($_.Since.Minute)" }) -join ',' -eq 'session@12')
[void](Add-SlotReservation -File $file -Container 'dbport-59100' -By 'leitung' -Exclusive -Now $t0.AddMinutes(11))
Assert-That 'exklusiv: fremder Halter ersetzt nicht (kein Treffer)' ((Add-SlotReservation -File $file -Container 'dbport-59100' -By 'andere' -Exclusive -Now $t0.AddMinutes(12)) -eq $false)
$r = @(Read-SlotReservations -File $file -Now $t0.AddMinutes(12) | Where-Object Container -EQ 'dbport-59100')
Assert-That 'exklusiv: fremder Eintrag bleibt mit Halter und Frist' ($r.Count -eq 1 -and $r[0].By -eq 'leitung' -and $r[0].Since -eq $t0.AddMinutes(11))
Assert-That 'exklusiv: eigener Halter erneuert' ((Add-SlotReservation -File $file -Container 'dbport-59100' -By 'leitung' -Exclusive -Now $t0.AddMinutes(13)) -eq $true)
Assert-That 'exklusiv: verfallener fremder Eintrag wird ersetzt' ((Add-SlotReservation -File $file -Container 'dbport-59100' -By 'andere' -Exclusive -Now $t0.AddMinutes(13 + $SlotReservationTtlMin)) -eq $true)

Write-Host 'Sperre der Liste:'
$script:SlotReservationLockName = 'Local\lifeagents-substrate-reservations-test-' + [guid]::NewGuid().ToString('N')
$script:SlotReservationLockWaitMs = 300
$holder = [powershell]::Create().AddScript({ param($n) $m = New-Object System.Threading.Mutex($false, $n); [void]$m.WaitOne(); Start-Sleep -Seconds 3; $m.ReleaseMutex(); $m.Dispose() }).AddArgument($script:SlotReservationLockName)
$h = $holder.BeginInvoke()
$waited = 0; while ($waited -lt 50) { $probe = New-Object System.Threading.Mutex($false, $script:SlotReservationLockName); $free = $probe.WaitOne(0); if ($free) { $probe.ReleaseMutex() }; $probe.Dispose(); if (-not $free) { break }; Start-Sleep -Milliseconds 20; $waited++ }
$msg = ''; try { [void](Read-SlotReservations -File $file -Now $t0) } catch { $msg = $_.Exception.Message }
Assert-That 'Sperre nicht erhalten: Abbruch statt still ohne Sperre weiter' ($msg -match 'Sperre')
[void]$holder.EndInvoke($h); $holder.Dispose()
Assert-That 'Sperre frei: Lesen geht wieder' (@(Read-SlotReservations -File $file -Now $t0).Count -ge 0)
# Halter-Prozess endet, ohne freizugeben: Der Mutex ist danach verlassen, der naechste Aufruf muss durchlaufen. $keeper haelt
# einen Griff offen; ohne ihn loescht Windows den Mutex mit dem letzten Griff und der Fall prueft nichts.
$keeper = New-Object System.Threading.Mutex($false, $script:SlotReservationLockName)
& (Get-Process -Id $PID).Path -NoProfile -NonInteractive -Command "`$m = New-Object System.Threading.Mutex(`$false, '$($script:SlotReservationLockName)'); [void]`$m.WaitOne(); exit 0"
$msg = ''; try { [void](Add-SlotReservation -File $file -Container 'nach-verlassen' -Now $t0) } catch { $msg = $_.Exception.Message }
Assert-That 'Sperre verlassen (Halter-Prozess gestorben): Aufruf laeuft durch' ($msg -eq '' -and @(Read-SlotReservations -File $file -Now $t0 | Where-Object Container -EQ 'nach-verlassen').Count -eq 1)
Assert-That 'Sperre verlassen: danach frei fuer den naechsten' (@(Read-SlotReservations -File $file -Now $t0).Count -ge 1)
$keeper.Dispose()
$script:SlotReservationLockName = 'Global\lifeagents-substrate-reservations'; $script:SlotReservationLockWaitMs = 10000

Write-Host 'n8n-Ports:'
Reset-File
$pa = Add-N8nPortReservation -File $file -By 'aa-n8ntest' -InUse @(5681) -Now $t0
Assert-That 'n8n: erster freier Port, belegter uebersprungen' ($pa -eq 5682)
$pb = Add-N8nPortReservation -File $file -By 'bb-n8ntest' -InUse @(5681) -Now $t0
Assert-That 'n8n: zweite Session bekommt den naechsten Port' ($pb -eq 5683)
Assert-That 'n8n: beide Eintraege stehen mit ihrem Halter' (((@(Read-SlotReservations -File $file -Now $t0) | Sort-Object Container | ForEach-Object { "$($_.Container)=$($_.By)" }) -join ',') -eq 'n8nport-5682=aa-n8ntest,n8nport-5683=bb-n8ntest')
Assert-That 'n8n: eigener Eintrag blockiert nicht (Frist neu)' ((Add-N8nPortReservation -File $file -By 'aa-n8ntest' -InUse @(5681) -Now $t0.AddMinutes(5)) -eq 5682)
Assert-That 'n8n: kein freier Port = $null' ($null -eq (Add-N8nPortReservation -File $file -By 'cc-n8ntest' -InUse @(5681..5720) -Now $t0))
Reset-File
$script:fakeHostPorts = @(5681)
Assert-That 'n8n ohne -InUse: belegter Port (docker ps) uebersprungen' ((Add-N8nPortReservation -File $file -By 'dd-n8ntest' -Now $t0) -eq 5682)
Reset-File
$script:fakeHostPorts = @()
Assert-That 'n8n ohne -InUse, nichts belegt: erster Port' ((Add-N8nPortReservation -File $file -By 'dd-n8ntest' -Now $t0) -eq 5681)
Reset-File
$script:fakeHostPorts = @(5681); $script:hostPortReads = 0
$pe = Add-N8nPortReservation -File $file -By 'ee-n8ntest' -InUse @() -Now $t0
Assert-That 'n8n mit -InUse @(): kein Lesen von docker ps' ($pe -eq 5681 -and $script:hostPortReads -eq 0) "$pe $($script:hostPortReads)"
$script:fakeHostPorts = @()
Reset-File

Write-Host 'Platz-Entscheidung (Max 2):'
function Slot($running, $reservations, $own = 'me') {
    Get-SlotAvailability -Running $running -Reservations $reservations -Own $own -Max 2
}
function Res($name) { [pscustomobject]@{ Container = $name; Since = $t0; By = 'leitung' } }
Assert-That 'leer: frei' (Slot @() @()).Free
Assert-That 'ein fremdes laeuft: frei' (Slot @('x') @()).Free
Assert-That 'zwei fremde laufen: belegt' (-not (Slot @('x', 'y') @()).Free)
Assert-That 'ein fremdes + Reservierung fuer anderen: belegt' (-not (Slot @('x') @((Res 'other'))).Free)
Assert-That 'zwei Reservierungen fuer andere: belegt' (-not (Slot @() @((Res 'o1'), (Res 'o2'))).Free)
Assert-That 'ein fremdes + EIGENE Reservierung: frei' (Slot @('x') @((Res 'me'))).Free
Assert-That 'zwei fremde + EIGENE Reservierung: belegt (Reservierung schafft keinen Platz)' (-not (Slot @('x', 'y') @((Res 'me'))).Free)
Assert-That 'Reservierung fuer ein schon laufendes fremdes zaehlt nicht doppelt' (Slot @('x') @((Res 'x'))).Free
Assert-That 'eigene Reservierung neben zwei Fremd-Reservierungen: frei (ihm zugesagt, nur laufende zaehlen)' (Slot @() @((Res 'o1'), (Res 'o2'), (Res 'me'))).Free
Assert-That 'eigene Reservierung, zwei fremde laufen: belegt' (-not (Slot @('x','y') @((Res 'me'))).Free)
$s = Slot @('x') @((Res 'o1'))
Assert-That 'Ergebnis nennt Fremd-Reservierungen' ($s.ReservedForOthers.Count -eq 1 -and $s.ReservedForOthers[0].Container -eq 'o1')
Assert-That 'Meldung nennt Reservierung und exaktes Kommando' ((Format-SlotBlockedMessage -Availability $s -Own 'me' -Max 2) -match 'o1' -and (Format-SlotBlockedMessage -Availability $s -Own 'me' -Max 2) -match [regex]::Escape('.\scripts\reserve_substrate_slot.ps1 -Container me'))

$m = Format-SlotBlockedMessage -Availability $s -Own 'me' -Max 2
Assert-That 'Meldung: Reservieren erst nach Zusage der Leitung' ($m -match 'erst nach Zusage der Leitung')
Assert-That 'Meldung: -Parallel braucht zwei Plaetze (<name> und <name>-b)' ($m -match '-Parallel' -and $m -match 'me-b' -and $m -match 'zwei Plaetze')

Write-Host 'Laufende Substrate des Verbunds (Volume- und Container-Zeilen):'
$wtA = 'C:\wt\a'
$volA = "s4t5a_pgdata|io.lifeagents.install=s4t5a,lifeagents.substrate=n8n,lifeagents.worktree=$wtA"
$volSnap = 's4t5a_snap_pgdata|lifeagents.substrate=n8n-snapshot,lifeagents.worktree=C:\wt\a,lifeagents.snapshot-of=s4t5a'
$conA = 's4t5a-anchor|Up 3 minutes|io.lifeagents.install=s4t5a,com.docker.compose.project=s4t5a'
$conA2 = 's4t5a-n8n|Up 3 minutes|io.lifeagents.install=s4t5a'
$conOwn = 'lifeagents-anchor|Up 2 days|io.lifeagents.install=lifeagents'
$c = @(ConvertFrom-ComposeSubstrateRows -VolumeLines @($volA) -ContainerLines @($conA))
Assert-That 'Projekt mit Traeger-Volume und laufendem Container: ein Substrat' ($c.Count -eq 1)
Assert-That 'Name = Projekt, Worktree aus dem Volume, Status vom Container' ($c[0].Name -eq 's4t5a' -and $c[0].Worktree -eq $wtA -and $c[0].Status -eq 'Up 3 minutes')
$c = @(ConvertFrom-ComposeSubstrateRows -VolumeLines @($volA) -ContainerLines @($conA, $conA2))
Assert-That 'mehrere Container eines Projekts zaehlen einmal' ($c.Count -eq 1)
$c = @(ConvertFrom-ComposeSubstrateRows -VolumeLines @($volA) -ContainerLines @($conOwn))
Assert-That 'laufende Fremdinstallation ohne Traeger-Volume (eigene Installation) zaehlt nicht' ($c.Count -eq 0)
$c = @(ConvertFrom-ComposeSubstrateRows -VolumeLines @($volA) -ContainerLines @())
Assert-That 'Volume ohne laufenden Container zaehlt nicht' ($c.Count -eq 0)
$c = @(ConvertFrom-ComposeSubstrateRows -VolumeLines @($volSnap) -ContainerLines @($conA))
Assert-That 'Schnappschuss-Volume macht kein Projekt zum Substrat' ($c.Count -eq 0)
$c = @(ConvertFrom-ComposeSubstrateRows -VolumeLines @($volA, '', 'kaputt') -ContainerLines @('', 'ohne|etiketten', $conA))
Assert-That 'leere und kaputte Zeilen werden uebergangen' ($c.Count -eq 1)
$c = @(ConvertFrom-ComposeSubstrateRows -VolumeLines @() -ContainerLines @($conA))
Assert-That 'ohne Volume-Zeilen: leer' ($c.Count -eq 0)
$two = @(ConvertFrom-ComposeSubstrateRows -VolumeLines @($volA, "s4t5b_pgdata|io.lifeagents.install=s4t5b,lifeagents.substrate=n8n,lifeagents.worktree=C:\wt\b") `
    -ContainerLines @($conA, 's4t5b-anchor|Up 1 minute|io.lifeagents.install=s4t5b'))
Assert-That 'zwei Verbuende: zwei Substrate, nach Name sortiert' (($two | ForEach-Object Name) -join ',' -eq 's4t5a,s4t5b')
$sl = Get-SlotAvailability -Running @($two.Name) -Reservations @() -Own 'me' -Max 2
Assert-That 'zwei fremde Verbuende = zwei Plaetze belegt' (-not $sl.Free)
$sl = Get-SlotAvailability -Running @($two[0].Name) -Reservations @() -Own $two[0].Name -Max 2
Assert-That 'der eigene Verbund zaehlt nicht gegen sich selbst' ($sl.Free -and $sl.Used -eq 0)

Write-Host 'Aufraeum-Auswahl des Verbunds (rein, ohne Docker):'
$R = 'C:\wt\a'
$vols = @(
    "s4t5a_pgdata|io.lifeagents.install=s4t5a,lifeagents.substrate=n8n,lifeagents.worktree=$R",
    's4t5a_var_la|io.lifeagents.install=s4t5a',
    's4t5a_shared|io.lifeagents.install=s4t5a,com.docker.compose.volume=shared',
    "s4t5asnap_pgdata|lifeagents.substrate=n8n-snapshot,lifeagents.worktree=$R,lifeagents.snapshot-of=s4t5a",
    's4t5b_pgdata|io.lifeagents.install=s4t5b,lifeagents.substrate=n8n,lifeagents.worktree=C:\wt\b',
    's4t5b_var_la|io.lifeagents.install=s4t5b',
    'lifeagents_pgdata|io.lifeagents.install=lifeagents')
$cons = @(
    's4t5a-anchor|io.lifeagents.install=s4t5a', 's4t5a-n8n|io.lifeagents.install=s4t5a',
    "s4t5a-mock-tg|io.lifeagents.install=s4t5a,lifeagents.worktree=$R",
    's4t5b-anchor|io.lifeagents.install=s4t5b', 'lifeagents-anchor|io.lifeagents.install=lifeagents')
$nets = @('s4t5a_internal|io.lifeagents.install=s4t5a', 's4t5b_internal|io.lifeagents.install=s4t5b', 'lifeagents_internal|io.lifeagents.install=lifeagents')
$t = Get-WorktreeComposeTargets -Worktree $R -VolumeLines $vols -ContainerLines $cons -NetworkLines $nets
Assert-That 'Projekt aus Traeger-Volume dieses Checkouts' (($t.Projects -join ',') -eq 's4t5a')
Assert-That 'Container: Projekt-Container und Mock mit Worktree-Etikett, nichts Fremdes' ((($t.Containers | Sort-Object) -join ',') -eq 's4t5a-anchor,s4t5a-mock-tg,s4t5a-n8n')
Assert-That 'Netze: nur die des Projekts' (($t.Networks -join ',') -eq 's4t5a_internal')
Assert-That 'Volumes: Projekt-Volumes plus Schnappschuss, nichts Fremdes' ((($t.Volumes | Sort-Object) -join ',') -eq 's4t5a_pgdata,s4t5a_shared,s4t5a_var_la,s4t5asnap_pgdata')
$t = Get-WorktreeComposeTargets -Worktree $R -VolumeLines ($vols + "helfer_data|lifeagents.worktree=$R") -ContainerLines ($cons + "helfer-db|lifeagents.worktree=$R") -NetworkLines ($nets + "helfer_net|lifeagents.worktree=$R")
Assert-That 'Objekt nur mit Worktree-Etikett (z. B. ein db_test-Helfer) wird nie gewaehlt' ($t.Containers -notcontains 'helfer-db' -and $t.Volumes -notcontains 'helfer_data' -and $t.Networks -notcontains 'helfer_net')
$bridge = "s4t5a-testbridge|io.lifeagents.install=s4t5a,lifeagents.worktree=$R,lifeagents.substrate=n8n-bridge,lifeagents.bridge-of=s4t5a"
$snapKey = "s4t5asnap_n8n_home|lifeagents.worktree=$R,lifeagents.snapshot-key=0123abcd"
$t = Get-WorktreeComposeTargets -Worktree $R -VolumeLines ($vols + $snapKey) -ContainerLines ($cons + $bridge) -NetworkLines $nets
Assert-That 'Test-Bruecke des Projekts wird mit abgebaut' ($t.Containers -contains 's4t5a-testbridge')
Assert-That 'Schnappschuss-Volume (nur worktree + snapshot-key, kein Install-Etikett) wird mit abgebaut' ($t.Volumes -contains 's4t5asnap_n8n_home')
$t = Get-WorktreeComposeTargets -Worktree $R -VolumeLines @() -ContainerLines @($bridge) -NetworkLines @()
Assert-That 'Test-Bruecke ohne Verbund-Volume wird ebenfalls abgebaut (Worktree-Etikett + n8n-bridge)' ($t.Containers -contains 's4t5a-testbridge')
$c = @(ConvertFrom-ComposeSubstrateRows -VolumeLines @($volA) -ContainerLines @('s4t5a-testbridge|Up 1 minute|io.lifeagents.install=s4t5a,lifeagents.substrate=n8n-bridge,lifeagents.bridge-of=s4t5a'))
Assert-That 'laufende Test-Bruecke allein (Verbund angehalten) belegt keinen Platz' ($c.Count -eq 0)
$c = @(ConvertFrom-ComposeSubstrateRows -VolumeLines @($volA) -ContainerLines @('s4t5a-testbridge|Up 9 minutes|io.lifeagents.install=s4t5a,lifeagents.substrate=n8n-bridge', $conA))
Assert-That 'Bruecke neben laufendem Verbund: ein Substrat, Status vom Verbund-Container' ($c.Count -eq 1 -and $c[0].Status -eq 'Up 3 minutes')
$wc = 'C:\wt\a,b'
$volC = "s4t5c_pgdata|io.lifeagents.install=s4t5c,lifeagents.substrate=n8n,lifeagents.worktree=$wc,com.docker.compose.config-hash=x"
$t = Get-WorktreeComposeTargets -Worktree $wc -VolumeLines @($volC) -ContainerLines @() -NetworkLines @()
Assert-That 'Komma im Worktree-Pfad: Projekt wird gefunden' (($t.Projects -join ',') -eq 's4t5c')
$c = @(ConvertFrom-ComposeSubstrateRows -VolumeLines @($volC) -ContainerLines @('s4t5c-anchor|Up 1 minute|io.lifeagents.install=s4t5c'))
Assert-That 'Komma im Worktree-Pfad: Substrat nennt den ganzen Pfad' ($c.Count -eq 1 -and $c[0].Worktree -eq $wc)
$vA = 's4t5d_pgdata|io.lifeagents.install=s4t5d,lifeagents.substrate=n8n,lifeagents.worktree=C:\wt\a'
$vB = 's4t5d_var_la|io.lifeagents.install=s4t5d,lifeagents.substrate=n8n,lifeagents.worktree=C:\wt\b'
$con = 's4t5d-anchor|Up 1 minute|io.lifeagents.install=s4t5d'
$w1 = (@(ConvertFrom-ComposeSubstrateRows -VolumeLines @($vA, $vB) -ContainerLines @($con)))[0].Worktree
$w2 = (@(ConvertFrom-ComposeSubstrateRows -VolumeLines @($vB, $vA) -ContainerLines @($con)))[0].Worktree
Assert-That 'widerspruechliche Worktree-Etiketten: Ergebnis haengt nicht von der Zeilenfolge ab' ($w1 -eq $w2 -and $w1 -eq 'C:\wt\a')
$t = Get-WorktreeComposeTargets -Worktree 'C:\wt\zz' -VolumeLines $vols -ContainerLines $cons -NetworkLines $nets
Assert-That 'anderer Checkout: nichts' ($t.Projects.Count -eq 0 -and $t.Containers.Count -eq 0 -and $t.Networks.Count -eq 0 -and $t.Volumes.Count -eq 0)
$t = Get-WorktreeComposeTargets -Worktree $R -VolumeLines ($vols + 's4t5a_x|io.lifeagents.install=s4t5a,lifeagents.worktree=C:\wt\other') -ContainerLines $cons -NetworkLines $nets
Assert-That 'Projekt mit Volume eines anderen Checkouts bleibt stehen (Veto)' ($t.Projects.Count -eq 0 -and $t.Containers -notcontains 's4t5a-anchor' -and $t.Networks.Count -eq 0 -and $t.Volumes -notcontains 's4t5a_var_la')
$t = Get-WorktreeComposeTargets -Worktree $R -VolumeLines @("bad/name_pgdata|io.lifeagents.install=bad/name,lifeagents.substrate=n8n,lifeagents.worktree=$R") -ContainerLines @() -NetworkLines @()
Assert-That 'Projektname mit unerlaubten Zeichen wird nie Ziel (Pfad der State-Datei)' ($t.Projects.Count -eq 0)
$t = Get-WorktreeComposeTargets -Worktree $R -VolumeLines @() -ContainerLines @() -NetworkLines @()
Assert-That 'leere Eingabe: leeres Ergebnis' ($t.Projects.Count -eq 0 -and $t.Volumes.Count -eq 0)

Write-Host 'Verbund echt (Wegwerf-Projekte s4t5*, busybox, kein Pull, keine Ports):'
$haveDocker = $false
try {
    & docker image inspect busybox:latest *> $null
    $haveDocker = ($LASTEXITCODE -eq 0)
} catch { $null = $_ }
if (-not $haveDocker) {
    Write-Host '  [SKIP] kein Docker oder busybox:latest nicht lokal vorhanden'
} else {
    $wt = 'C:\s4t5-wegwerf-worktree'
    $state = Join-Path $sandbox 'local'
    New-Item -ItemType Directory -Force $state | Out-Null
    function Invoke-D([string[]]$a) {
        & docker @a 2>&1 | Out-Null
        return $LASTEXITCODE
    }
    function Test-DExists([string]$kind, [string]$name) { return ((Invoke-D @($kind, 'inspect', $name)) -eq 0) }
    function New-Probe([string]$proj, [string]$worktree, [string]$stateDir = $state) {
        $lab = @('--label', "io.lifeagents.install=$proj")
        if ($worktree) {
            [void](Invoke-D (@('volume', 'create') + $lab + @('--label', 'lifeagents.substrate=n8n', '--label', "lifeagents.worktree=$worktree", "${proj}_pgdata")))
        }
        [void](Invoke-D (@('volume', 'create') + $lab + @("${proj}_var_la")))
        [void](Invoke-D (@('network', 'create') + $lab + @("${proj}_internal")))
        [void](Invoke-D (@('run', '-d', '--name', "$proj-anchor") + $lab + @('--network', "${proj}_internal", 'busybox:latest', 'sleep', '600')))
        New-Item -ItemType Directory -Force $stateDir | Out-Null
        Set-Content -LiteralPath (Join-Path $stateDir "n8ntest_state.$proj.json") -Value '{}'
    }
    function Remove-Probe([string]$proj) {
        [void](Invoke-D @('rm', '-fv', "$proj-anchor")); [void](Invoke-D @('network', 'rm', "${proj}_internal"))
        foreach ($v in 'pgdata', 'var_la') { [void](Invoke-D @('volume', 'rm', "${proj}_$v")) }
    }
    try {
        New-Probe 's4t5a' $wt                      # unser Verbund
        New-Probe 's4t5b' 'C:\s4t5-fremder-worktree'   # Verbund eines anderen Checkouts
        New-Probe 's4t5c' ''                       # laeuft, hat aber kein Traeger-Volume (wie eine eigene Installation)
        [void](Invoke-D @('volume', 'create', '--label', "lifeagents.worktree=$wt", '--label', 'lifeagents.substrate=n8n-snapshot', 's4t5asnap_pgdata'))
        $run = @(Get-RunningSubstrates | Where-Object { $_.Name -like 's4t5*' })
        Assert-That 'Zaehlung echt: s4t5a und s4t5b zaehlen, s4t5c (ohne Traeger-Volume) nicht' ((($run | ForEach-Object Name) -join ',') -eq 's4t5a,s4t5b')
        Assert-That 'Zaehlung echt: Worktree aus dem Volume-Etikett' (($run | Where-Object Name -eq 's4t5a').Worktree -eq $wt)
        Remove-WorktreeComposeSubstrates -Worktree $wt -StateDir $state | Out-Null
        Assert-That 'Abbau echt: Container, Netz, Volumes und Schnappschuss unseres Verbunds weg' (-not (Test-DExists 'container' 's4t5a-anchor') -and -not (Test-DExists 'network' 's4t5a_internal') -and
            -not (Test-DExists 'volume' 's4t5a_pgdata') -and -not (Test-DExists 'volume' 's4t5a_var_la') -and -not (Test-DExists 'volume' 's4t5asnap_pgdata'))
        Assert-That 'Abbau echt: State-Datei unseres Projekts weg' (-not (Test-Path (Join-Path $state 'n8ntest_state.s4t5a.json')))
        Assert-That 'Abbau echt: Verbund eines anderen Checkouts bleibt komplett' ((Test-DExists 'container' 's4t5b-anchor') -and (Test-DExists 'network' 's4t5b_internal') -and (Test-DExists 'volume' 's4t5b_pgdata') -and (Test-DExists 'volume' 's4t5b_var_la'))
        Assert-That 'Abbau echt: Projekt ohne Worktree-Etikett bleibt komplett' ((Test-DExists 'container' 's4t5c-anchor') -and (Test-DExists 'network' 's4t5c_internal') -and (Test-DExists 'volume' 's4t5c_var_la'))
        Assert-That 'Abbau echt: fremde State-Dateien bleiben' ((Test-Path (Join-Path $state 'n8ntest_state.s4t5b.json')) -and (Test-Path (Join-Path $state 'n8ntest_state.s4t5c.json')))
    } finally {
        foreach ($p in 's4t5a', 's4t5b', 's4t5c') { Remove-Probe $p }
        [void](Invoke-D @('volume', 'rm', 's4t5asnap_pgdata'))
    }

    Write-Host 'stop_test_containers.ps1 -ComposeOnly (Verbund-Zweig):'
    $stopper = Join-Path $repo 'scripts\dev\stop_test_containers.ps1'
    $swt = 'C:\s4t5-stop-worktree'
    try {
        New-Probe 's4t5s' $swt
        New-Probe 's4t5t' 'C:\s4t5-fremder-worktree'
        & (Get-Process -Id $PID).Path -NoProfile -ExecutionPolicy Bypass -File $stopper -ComposeOnly -Worktree $swt -StateDir $state *> $null
        $stopCode = $LASTEXITCODE
        Assert-That 'stop_test_containers -ComposeOnly: Verbund dieses Worktrees weg' (-not (Test-DExists 'container' 's4t5s-anchor') -and -not (Test-DExists 'network' 's4t5s_internal') -and -not (Test-DExists 'volume' 's4t5s_pgdata'))
        Assert-That 'stop_test_containers -ComposeOnly: Exit 0 und State-Datei weg' ($stopCode -eq 0 -and -not (Test-Path (Join-Path $state 'n8ntest_state.s4t5s.json')))
        Assert-That 'stop_test_containers -ComposeOnly: fremder Verbund bleibt' ((Test-DExists 'container' 's4t5t-anchor') -and (Test-DExists 'volume' 's4t5t_pgdata'))
    } finally {
        foreach ($p in 's4t5s', 's4t5t') { Remove-Probe $p }
    }

    Write-Host 'SessionEnd-Hook stop_own_substrate.ps1 (Wegwerf-Repo mit Worktree):'
    . (Join-Path $repo 'scripts\lib\git_sandbox.ps1')
    Clear-GitEnvironment   # im Commit-Hook setzt git GIT_DIR & Co.: ohne das traefe das Wegwerf-Repo das echte
    $hookBox = Join-Path $sandbox 'hookrepo'
    $main = Join-Path $hookBox 'main'; $hwt = Join-Path $hookBox 'wt'
    try {
        New-Item -ItemType Directory -Force $main | Out-Null
        Initialize-GitSandbox $main
        git -C $main -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m init *> $null
        git -C $main worktree add -q -b wt $hwt *> $null
        $wtTop = (git -C $hwt rev-parse --show-toplevel).Trim()
        $mainTop = (git -C $main rev-parse --show-toplevel).Trim()
        $mainState = Join-Path $main '.local'
        $hook = Join-Path $repo '.claude\hooks\stop_own_substrate.ps1'
        $exe = (Get-Process -Id $PID).Path
        New-Probe 's4t5h' $wtTop $mainState        # Verbund dieses Worktrees
        # Mock wie im Verbund: im Netz-Namensraum des anchor, Etiketten install + worktree, kein lifeagents.substrate
        [void](Invoke-D @('run', '-d', '--name', 's4t5h-mock-tg', '--network', 'container:s4t5h-anchor', '--label', 'io.lifeagents.install=s4t5h', '--label', "lifeagents.worktree=$wtTop", 'busybox:latest', 'sleep', '600'))
        Assert-That 'Probe: Mock-Container laeuft im Namensraum des anchor' (Test-DExists 'container' 's4t5h-mock-tg')
        New-Probe 's4t5i' 'C:\s4t5-fremder-worktree' $mainState
        New-Probe 's4t5k' $mainTop $mainState      # Verbund des Haupt-Checkouts (dort raeumt jede Session selbst auf)
        (@{ cwd = $main } | ConvertTo-Json -Compress) | & $exe -NoProfile -ExecutionPolicy Bypass -File $hook *> $null
        Assert-That 'Haken im Haupt-Checkout: Verbund bleibt' (Test-DExists 'container' 's4t5k-anchor')
        $env:LIFEAGENTS_KEEP_SUBSTRATE = '1'
        try { (@{ cwd = $hwt } | ConvertTo-Json -Compress) | & $exe -NoProfile -ExecutionPolicy Bypass -File $hook *> $null } finally { Remove-Item Env:\LIFEAGENTS_KEEP_SUBSTRATE }
        Assert-That 'Haken mit LIFEAGENTS_KEEP_SUBSTRATE=1: Verbund bleibt' (Test-DExists 'container' 's4t5h-anchor')
        (@{ cwd = $hwt } | ConvertTo-Json -Compress) | & $exe -NoProfile -ExecutionPolicy Bypass -File $hook *> $null
        Assert-That 'Haken im Worktree: Container, Netz und Volumes des eigenen Verbunds weg' (-not (Test-DExists 'container' 's4t5h-anchor') -and -not (Test-DExists 'network' 's4t5h_internal') -and
            -not (Test-DExists 'volume' 's4t5h_pgdata') -and -not (Test-DExists 'volume' 's4t5h_var_la'))
        Assert-That 'Haken: Mock-Container (nur install + worktree, kein substrate) wird mit abgeraeumt' (-not (Test-DExists 'container' 's4t5h-mock-tg'))
        Assert-That 'Haken: State-Datei des eigenen Verbunds im Haupt-Checkout weg' (-not (Test-Path (Join-Path $mainState 'n8ntest_state.s4t5h.json')))
        Assert-That 'Haken: Verbund eines anderen Checkouts bleibt' ((Test-DExists 'container' 's4t5i-anchor') -and (Test-DExists 'volume' 's4t5i_pgdata') -and (Test-Path (Join-Path $mainState 'n8ntest_state.s4t5i.json')))
        Assert-That 'Haken: Verbund des Haupt-Checkouts bleibt' ((Test-DExists 'container' 's4t5k-anchor') -and (Test-DExists 'volume' 's4t5k_pgdata'))
    } finally {
        [void](Invoke-D @('rm', '-fv', 's4t5h-mock-tg'))
        foreach ($p in 's4t5h', 's4t5i', 's4t5k') { Remove-Probe $p }
    }
}

# Docker-Attrappe statt Docker (docker.cmd vorn im PATH, darum nur unter Windows): `ps` nennt einen Container, das Entfernen schreibt wie Docker
# bei "removal already in progress" auf stderr. Der Haken muss danach weiterlaufen und die State-Datei des Containers loeschen.
if ($env:OS -eq 'Windows_NT') {
    Write-Host 'SessionEnd-Hook: Fehlertext beim Entfernen eines Containers (Docker-Attrappe):'
    . (Join-Path $repo 'scripts\lib\git_sandbox.ps1')
    Clear-GitEnvironment
    $fmain = Join-Path $sandbox 'fakehook\main'; $fwt = Join-Path $sandbox 'fakehook\wt'; $fbin = Join-Path $sandbox 'fakehook\bin'
    $savedPath = $env:PATH
    try {
        New-Item -ItemType Directory -Force $fmain, $fbin | Out-Null
        Initialize-GitSandbox $fmain
        git -C $fmain -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m init *> $null
        git -C $fmain worktree add -q -b fwt $fwt *> $null
        $fake = "@echo off`r`nif `"%1`"==`"ps`" (echo fake-n8ntest& exit /b 0)`r`nif `"%1`"==`"rm`" (echo Error response from daemon: removal already in progress 1>&2& exit /b 1)`r`nexit /b 0`r`n"
        [System.IO.File]::WriteAllText((Join-Path $fbin 'docker.cmd'), $fake, [System.Text.Encoding]::ASCII)
        $fstate = Join-Path $fmain '.local'
        New-Item -ItemType Directory -Force $fstate | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $fstate 'n8ntest_state.fake-n8ntest.json'), '{}', [System.Text.Encoding]::ASCII)
        $env:PATH = "$fbin;$env:PATH"
        (@{ cwd = $fwt } | ConvertTo-Json -Compress) | & (Get-Process -Id $PID).Path -NoProfile -ExecutionPolicy Bypass -File (Join-Path $repo '.claude\hooks\stop_own_substrate.ps1') *> $null
        Assert-That 'Haken: Fehlertext beim Entfernen bricht den Rest nicht ab (State-Datei des Containers weg)' (-not (Test-Path (Join-Path $fstate 'n8ntest_state.fake-n8ntest.json')))
    } finally { $env:PATH = $savedPath }
}

Write-Host 'DB-Ports:'
Reset-File
function PortRes($port, $by) { [pscustomobject]@{ Container = (Get-DbPortEntryName $port); Since = $t0; By = $by } }
Assert-That 'Port frei ohne Reservierung' (Test-DbPortFree -Port 55432 -Own 'db-a')
Assert-That 'Port belegt (docker ps): nicht frei' (-not (Test-DbPortFree -Port 55432 -InUse @(55432) -Own 'db-a'))
Assert-That 'Port von anderem reserviert: nicht frei' (-not (Test-DbPortFree -Port 55432 -Reservations @((PortRes 55432 'db-b')) -Own 'db-a'))
Assert-That 'eigene Port-Reservierung blockiert nicht' (Test-DbPortFree -Port 55432 -Reservations @((PortRes 55432 'db-a')) -Own 'db-a')
Assert-That 'freier Port: ueberspringt belegte und reservierte' ((Find-FreeDbPort -Reservations @((PortRes 55433 'db-b')) -InUse @(55432) -Own 'db-a') -eq 55434)
Assert-That 'Port-Eintraege belegen keinen Substrat-Platz' (Slot @('x') @((PortRes 55432 'db-b'))).Free
$s2 = Slot @() @((PortRes 55432 'db-b'), (PortRes 55433 'db-c'))
Assert-That 'Port-Eintraege tauchen nicht als Fremd-Reservierung auf' ($s2.ReservedForOthers.Count -eq 0)
Reset-File
$p1 = Add-DbPortReservation -File $file -By 'db-a'
$p2 = Add-DbPortReservation -File $file -By 'db-b'
Assert-That 'Port reservieren (ein Schritt): zwei Halter bekommen verschiedene Ports, nie den Standard-Port 55432' ($p1 -eq 55433 -and $p2 -eq 55434) "$p1 $p2"
Assert-That 'Port reservieren: fremd reservierter Port wird abgelehnt, der Eintrag bleibt beim Halter' ($null -eq (Add-DbPortReservation -File $file -By 'db-b' -Port $p1) -and @(Read-SlotReservations -File $file | Where-Object { $_.Container -eq "dbport-$p1" })[0].By -eq 'db-a')
Assert-That 'Port reservieren: der eigene Port laesst sich erneut nehmen' ((Add-DbPortReservation -File $file -By 'db-a' -Port $p1) -eq $p1)
Assert-That 'Port reservieren: belegter Port (docker ps) wird uebersprungen' ((Add-DbPortReservation -File $file -By 'db-c' -InUse @(55435)) -eq 55436)
Reset-File
$script:fakeHostPorts = @(55433)
Assert-That 'Port ohne -InUse: belegter Port (docker ps) uebersprungen' ((Add-DbPortReservation -File $file -By 'db-d') -eq 55434)
Reset-File
$script:fakeHostPorts = @()
Assert-That 'Port ohne -InUse, nichts belegt: erster Port 55433' ((Add-DbPortReservation -File $file -By 'db-d') -eq 55433)
Reset-File
$script:fakeHostPorts = @(55433); $script:hostPortReads = 0
$pd = Add-DbPortReservation -File $file -By 'db-e' -InUse @()
Assert-That 'Port mit -InUse @(): kein Lesen von docker ps' ($pd -eq 55433 -and $script:hostPortReads -eq 0) "$pd $($script:hostPortReads)"
Reset-File
$script:fakeHostPorts = @(55433)
Assert-That 'Abbau mit -Keep auf belegtem Port: nicht gesetzt' (-not (Complete-DbPortDown -File $file -Port 55433 -By 'db-f' -Keep))
$script:fakeHostPorts = @()
Reset-File

Write-Host 'DB-Port nach dem Abbau (Complete-DbPortDown):'
# Fall vom 03.12.: db_test.ps1 -Date baut den Container ab, die Session arbeitet mit demselben Port weiter.
Reset-File
$n = [datetime]::UtcNow
[void](Add-DbPortReservation -File $file -By 'zins-dbtest' -Port 55433 -Now $n.AddMinutes(-50))
[void](Complete-DbPortDown -File $file -Port 55433 -By 'zins-dbtest' -Keep -Now $n)
Assert-That 'Abbau mit -Keep: Port bleibt beim Halter' ((Find-FreeDbPort -Reservations @(Read-SlotReservations -File $file -Now $n) -InUse @(55432) -Own 'badge-dbtest') -eq 55434)
Assert-That 'Abbau mit -Keep: Frist neu (haelt noch 59 Min. spaeter)' (@(Read-SlotReservations -File $file -Now $n.AddMinutes(59) | Where-Object { $_.Container -eq 'dbport-55433' -and $_.By -eq 'zins-dbtest' }).Count -eq 1)
[void](Complete-DbPortDown -File $file -Port 55433 -By 'zins-dbtest' -Now $n)
Assert-That 'Abbau ohne -Keep: Port wird frei' (@(Read-SlotReservations -File $file -Now $n | Where-Object { $_.Container -eq 'dbport-55433' }).Count -eq 0)
[void](Add-DbPortReservation -File $file -By 'wid-dbtest' -Port 55433 -Now $n)
Assert-That 'Abbau ohne -Keep: fremder Eintrag bleibt' ((-not (Complete-DbPortDown -File $file -Port 55433 -By 'zins-dbtest' -Now $n)) -and @(Read-SlotReservations -File $file -Now $n | Where-Object { $_.Container -eq 'dbport-55433' })[0].By -eq 'wid-dbtest')
Assert-That 'Abbau mit -Keep: fremder Eintrag bleibt' ((-not (Complete-DbPortDown -File $file -Port 55433 -By 'zins-dbtest' -Keep -Now $n)) -and @(Read-SlotReservations -File $file -Now $n | Where-Object { $_.Container -eq 'dbport-55433' })[0].By -eq 'wid-dbtest')
$dbTestSrc = [IO.File]::ReadAllText((Join-Path $repo 'scripts\db_test.ps1'))
Assert-That 'db_test.ps1 -Date: Abbau haelt den Port' ($dbTestSrc -match 'bootstrap_test_db\.ps1"\s+-Down\s+-KeepPortReservation' -and $dbTestSrc -notmatch 'bootstrap_test_db\.ps1"\s+-Down\s*\}')

Write-Host 'Bedienung (reserve_substrate_slot.ps1):'
Reset-File
function Invoke-Cli([string[]]$a) {
    $out = & (Get-Process -Id $PID).Path -NoProfile -ExecutionPolicy Bypass -File $cli @a -ListFile $file
    return [pscustomobject]@{ Code = $LASTEXITCODE; Out = ($out -join "`n") }
}
$o = Invoke-Cli @('-Container', 'cli-a', '-By', 'testleitung')
Assert-That 'reservieren: Exit 0, Datei hat den Container' ($o.Code -eq 0 -and (Get-Content $file -Raw) -match 'cli-a')
$o = Invoke-Cli @('-List')
Assert-That '-List nennt Container, Vergeber, Frist' ($o.Code -eq 0 -and $o.Out -match 'cli-a' -and $o.Out -match 'testleitung' -and $o.Out -match 'laeuft ab|bis')
Assert-That '-List zeigt auch laufende Substrate (Abschnitt)' ($o.Out -match 'Laufende Substrate')
$o = Invoke-Cli @('-Release', 'cli-a')
Assert-That '-Release: Exit 0, Datei leer' ($o.Code -eq 0 -and @(Read-SlotReservations -File $file -Now ([datetime]::UtcNow)).Count -eq 0)
$o = Invoke-Cli @('-Release', 'cli-a')
Assert-That '-Release ohne Treffer: kein Fehler' ($o.Code -eq 0)
$o = Invoke-Cli @('-Container', 'bad name!')
Assert-That 'ungueltiger Container-Name: Fehler' ($o.Code -ne 0)
$o = Invoke-Cli @('-DbPort', '59001', '-By', 'db-cli-a')
Assert-That '-DbPort: reserviert dbport-59001' ($o.Code -eq 0 -and (Get-Content $file -Raw) -match 'dbport-59001\|')
$o = Invoke-Cli @('-DbPort', '59001', '-By', 'db-cli-b')
Assert-That '-DbPort von anderem Halter: Fehler' ($o.Code -ne 0)
$o = Invoke-Cli @('-DbPort', '59001', '-By', 'db-cli-a')
Assert-That '-DbPort durch denselben Halter erneut: ok' ($o.Code -eq 0)
$o = Invoke-Cli @('-FreeDbPort', '-By', 'db-cli-b')
Assert-That '-FreeDbPort: reserviert einen anderen Port als den belegten' ($o.Code -eq 0 -and $o.Out -match 'DB-Port \d+ reserviert' -and $o.Out -notmatch 'DB-Port 59001')
$o = Invoke-Cli @('-Release', 'dbport-59001')
Assert-That '-Release dbport-<port> gibt frei' ($o.Code -eq 0)
$o = Invoke-Cli @()
Assert-That 'ohne Parameter: Fehler mit Usage' ($o.Code -ne 0)

Write-Host 'Bedienung: Fehlbedienung bricht ab, reserviert nichts:'
function Assert-Rejected($name, [string[]]$a) {
    Reset-File
    $o = Invoke-Cli $a
    $left = @(Read-SlotReservations -File $file -Now ([datetime]::UtcNow))
    Assert-That $name ($o.Code -ne 0 -and $left.Count -eq 0) ("(Exit $($o.Code), Eintraege: $($left.Count))")
}
Assert-Rejected '-Release -Name x (unbekannter Parameter als Wert): Fehler, x nicht reserviert' @('-Release', '-Name', 'x')
Assert-Rejected '-Container a -Release b (zwei Modi): Fehler' @('-Container', 'cli-a', '-Release', 'cli-b')
Assert-Rejected '-Container a -List (zwei Modi): Fehler' @('-Container', 'cli-a', '-List')
Assert-Rejected '-Container a -DbPort 59002 (zwei Modi): Fehler' @('-Container', 'cli-a', '-DbPort', '59002')
Assert-Rejected '-DbPort 59002 -FreeDbPort (zwei Modi): Fehler' @('-DbPort', '59002', '-FreeDbPort')
Assert-Rejected '-Release a -By x (-By gehoert nicht zu -Release): Fehler' @('-Release', 'cli-a', '-By', 'x')
Assert-Rejected '-List -By x (-By gehoert nicht zu -List): Fehler' @('-List', '-By', 'x')
Assert-Rejected 'ueberzaehlige Angabe (-Container a b): Fehler' @('-Container', 'cli-a', 'ueberzaehlig')
Assert-Rejected '-Container mit Wert -By (Wert beginnt mit -): Fehler' @('-Container', '-By', 'x')
Assert-Rejected 'unbekannter Parameter -Name: Fehler' @('-Name', 'x')
Reset-File
$null = & (Get-Process -Id $PID).Path -NoProfile -ExecutionPolicy Bypass -Command "& '$cli' -List:`$false -Container cli-sw -ListFile '$file'" 2>$null
Assert-That 'Schalter mit :$false zaehlt nicht als Modus (-List:$false -Container x reserviert x)' ($LASTEXITCODE -eq 0 -and (Get-Content $file -Raw) -match 'cli-sw')

Write-Host 'Wait-SubstrateSlot (ohne Docker):'
Reset-File
$run2 = { @([pscustomobject]@{ Name = 'me' }, [pscustomobject]@{ Name = 'other-a' }, [pscustomobject]@{ Name = 'me-b' }) }
$run1 = { @([pscustomobject]@{ Name = 'me' }, [pscustomobject]@{ Name = 'other-a' }) }
$threw = $false; try { Wait-SubstrateSlot -Own 'me' -Max 2 -WaitMin 0 -ReservationFile $file -GetRunning $run1 } catch { $threw = $true }
Assert-That 'ein fremdes Substrat laeuft, Grenze 2: Platz frei, der eigene Name zaehlt nicht' (-not $threw)
$msg = ''; try { Wait-SubstrateSlot -Own 'me' -Max 2 -WaitMin 0 -ReservationFile $file -GetRunning $run2 } catch { $msg = $_.Exception.Message }
Assert-That 'me-b (run_free_gates -Parallel) zaehlt als eigener Platz: zwei fremde = voll, Abbruch nach der Wartezeit' ($msg -match 'Parallel-Limit' -and $msg -match 'me-b')
[void](Add-SlotReservation -File $file -Container 'other-r' -By 'leitung')
$threw = $false; try { Wait-SubstrateSlot -Own 'me' -Max 2 -WaitMin 0 -ReservationFile $file -GetRunning $run1 } catch { $threw = $true }
Assert-That 'Reservierung fuer einen anderen belegt den zweiten Platz' $threw
Reset-File

# Kurz gestoppte Substrate belegen ihren Platz (Neustart im Bootstrap), alte Leichen nicht.
Assert-That 'laufend belegt' (Test-SubstrateOccupies 'Up 3 minutes')
Assert-That 'pausiert belegt' (Test-SubstrateOccupies 'Up 2 hours (Paused)')
Assert-That 'nur angelegt frei (Start gescheitert)' (-not (Test-SubstrateOccupies 'Created'))
Assert-That 'neu startend belegt' (Test-SubstrateOccupies 'Restarting (1) 5 seconds ago')
Assert-That 'vor Sekunden gestoppt belegt' (Test-SubstrateOccupies 'Exited (0) 40 seconds ago')
Assert-That 'vor 12 Minuten gestoppt belegt' (Test-SubstrateOccupies 'Exited (137) 12 minutes ago')
Assert-That 'vor 45 Minuten gestoppt frei' (-not (Test-SubstrateOccupies 'Exited (0) 45 minutes ago'))
Assert-That 'vor Stunden gestoppt frei' (-not (Test-SubstrateOccupies 'Exited (0) 2 hours ago'))
Assert-That 'vor einer Stunde gestoppt frei' (-not (Test-SubstrateOccupies 'Exited (0) About an hour ago'))
Assert-That 'vor Tagen gestoppt frei' (-not (Test-SubstrateOccupies 'Exited (1) 3 days ago'))
Assert-That 'Frist einstellbar' (-not (Test-SubstrateOccupies 'Exited (0) 12 minutes ago' -StoppedMin 10))
$nres = @([pscustomobject]@{ Container = 'n8nport-5681'; Since = [datetime]::UtcNow; By = 'xy-n8ntest' })
Assert-That 'n8n-Port-Eintrag belegt keinen Platz' ((Get-SlotAvailability -Running @('a') -Reservations $nres -Own 'me' -Max 2).Free)
Assert-That 'tot frei' (-not (Test-SubstrateOccupies 'Dead'))
Assert-That 'unbekannter Status belegt (fail-closed)' (Test-SubstrateOccupies 'Removal In Progress')
# Verbund-Zweig von Get-RunningSubstrates -StoppedMin: erst filtern, dann ConvertFrom-ComposeSubstrateRows.
$sVols = @('ka_pgdata|io.lifeagents.install=ka,lifeagents.substrate=n8n', 'kb_pgdata|io.lifeagents.install=kb,lifeagents.substrate=n8n')
$sCons = @('ka-master-1|Exited (0) 5 minutes ago|io.lifeagents.install=ka', 'kb-master-1|Exited (0) 2 hours ago|io.lifeagents.install=kb')
$sRun = @(ConvertFrom-ComposeSubstrateRows -VolumeLines $sVols -ContainerLines (Select-OccupyingContainerLines $sCons 30))
Assert-That 'Verbund: kurz gestoppt belegt, lange gestoppt frei' ((($sRun | ForEach-Object Name) -join ',') -eq 'ka')

Remove-Item $sandbox -Recurse -Force -ErrorAction SilentlyContinue
Write-Host "substrate_reservation_test: $failed Fehler."
exit $failed
