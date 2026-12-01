#Requires -Version 7.6
# New-FilterHitShell -Command <sh> -FilterVar <ENV-Name> -PassPattern <ERE> [-IgnorePattern <ERE>] -> sh-Einzeiler fuer einen
# Test-Container: Ist die Umgebungsvariable des Filters leer, laeuft der Befehl unveraendert. Sonst muss seine Ausgabe nach dem
# Streichen der IgnorePattern-Zeilen eine Zeile mit einem bestandenen Test tragen (PassPattern), sonst Exit 3 mit dem Filter in
# der Meldung. Grund: node --test --test-name-pattern und
# cargo test <filter> enden mit Exit 0, wenn das Muster nichts trifft; ein Tippfehler lief so null Tests und meldete gruen.
# Nutzer: scripts/dev/card_render_test.ps1 (Gegenprobe im echten Container: Job card-render in ci.yml). Ein weiterer Treiber nutzt
# ihn nur mit demselben Schritt-Paar in seinem CI-Job (wizard_test/test_desktop_core: Kopf). Test: scripts/dev/test_filter_hit_test.ps1.
# Rueckgabe ist `echo <base64> | base64 -d | sh`: Windows PowerShell 5.1 reicht eingebettete doppelte Anfuehrungszeichen nicht
# korrekt an docker.exe weiter (ein Argument mit Leerzeichen zerfiele), base64 enthaelt keine. POSIX-sh (busybox in node:alpine):
# kein PIPESTATUS, darum der Exit-Code ueber eine Datei.
function New-FilterHitShell {
    param([Parameter(Mandatory)][string]$Command, [Parameter(Mandatory)][string]$FilterVar, [Parameter(Mandatory)][string]$PassPattern,
          [string]$IgnorePattern = '')
    if ($FilterVar -notmatch '^[A-Z_][A-Z0-9_]*$') { throw "FilterVar '$FilterVar' ist kein Umgebungsvariablen-Name." }
    if ($PassPattern.Contains("'") -or $IgnorePattern.Contains("'")) { throw 'PassPattern/IgnorePattern darf kein einfaches Anfuehrungszeichen enthalten.' }
    $hit = if ($IgnorePattern) { "grep -Ev '$IgnorePattern' `"`$o`" | grep -Eq '__P__'" } else { 'grep -Eq ''__P__'' "$o"' }
    $parts = @(
        'if [ -z "${__V__}" ]; then __C__; exit $?; fi'
        'o=$(mktemp); r=$(mktemp)'
        '{ ( __C__ ); echo $? > "$r"; } 2>&1 | tee "$o"'
        'rc=$(cat "$r"); [ -n "$rc" ] || rc=1'
        'if [ "$rc" = 0 ] && ! __HIT__; then echo "Filter ''${__V__}'' trifft keinen Test." >&2; rc=3; fi'
        'rm -f "$o" "$r"; exit $rc'
    )
    $sh = ($parts -join "`n").Replace('__HIT__', $hit).Replace('__V__', $FilterVar).Replace('__C__', $Command).Replace('__P__', $PassPattern) + "`n"
    return 'echo ' + [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($sh)) + ' | base64 -d | sh'
}

# Erkennungszeilen fuer bestandene Tests. node --test (spec "<Haken> Name (2ms)", TAP "ok 1 - Name", eingerueckt bei Unter-Tests):
# Die Zusammenfassung "pass N" taugt nicht, denn node 24 meldet jede Datei ohne passenden Test als eigenen bestandenen Test mit
# dem Dateipfad als Namen (Prozess-Trennung je Datei); ein Filter ohne Treffer zaehlte so "pass <Dateizahl>". Darum gelten nur
# Testzeilen, deren Name nicht auf eine Skript-Endung endet, und keine als uebersprungen oder offen markierte Zeile. Ein echter Test, dessen Name auf ".js"
# endet, zaehlte nicht (Fehlalarm Richtung rot, nie still gruen). --test-isolation=none vermiede die Datei-Eintraege, aenderte
# aber den Lauf selbst (alle Dateien in einem Prozess).
# cargo test: "test result: ok. 3 passed" je Test-Binary; eines mit Treffer genuegt.
$NodeTestPassPattern   = '^ *(✔ |ok [0-9]+ - )'
$NodeTestIgnorePattern = '\.[cm]?[jt]s( \([0-9.]+ms\))?$|# (SKIP|TODO)'
$CargoTestPassPattern  = 'test result: ok\. [1-9]'
