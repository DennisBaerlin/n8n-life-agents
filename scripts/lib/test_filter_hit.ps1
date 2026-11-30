#Requires -Version 5.1
# New-FilterHitShell -Command <sh> -FilterVar <ENV-Name> -PassPattern <ERE> -> sh-Einzeiler fuer einen Test-Container: Ist die
# Umgebungsvariable des Filters leer, laeuft der Befehl unveraendert. Sonst muss seine Ausgabe eine Zeile mit mindestens einem
# bestandenen Test tragen (PassPattern), sonst Exit 3 mit dem Filter in der Meldung. Grund: node --test --test-name-pattern und
# cargo test <filter> enden mit Exit 0, wenn das Muster nichts trifft; ein Tippfehler lief so null Tests und meldete gruen.
# Nutzer: scripts/dev/card_render_test.ps1 (Gegenprobe im echten Container: Job card-render in ci.yml). Ein weiterer Treiber nutzt
# ihn nur mit demselben Schritt-Paar in seinem CI-Job (wizard_test/test_desktop_core: Kopf). Test: scripts/dev/test_filter_hit_test.ps1.
# Rueckgabe ist `echo <base64> | base64 -d | sh`: Windows PowerShell 5.1 reicht eingebettete doppelte Anfuehrungszeichen nicht
# korrekt an docker.exe weiter (ein Argument mit Leerzeichen zerfiele), base64 enthaelt keine. POSIX-sh (busybox in node:alpine):
# kein PIPESTATUS, darum der Exit-Code ueber eine Datei.
function New-FilterHitShell {
    param([Parameter(Mandatory)][string]$Command, [Parameter(Mandatory)][string]$FilterVar, [Parameter(Mandatory)][string]$PassPattern)
    if ($FilterVar -notmatch '^[A-Z_][A-Z0-9_]*$') { throw "FilterVar '$FilterVar' ist kein Umgebungsvariablen-Name." }
    if ($PassPattern.Contains("'")) { throw 'PassPattern darf kein einfaches Anfuehrungszeichen enthalten.' }
    $parts = @(
        'if [ -z "${__V__}" ]; then __C__; exit $?; fi'
        'o=$(mktemp); r=$(mktemp)'
        '{ ( __C__ ); echo $? > "$r"; } 2>&1 | tee "$o"'
        'rc=$(cat "$r"); [ -n "$rc" ] || rc=1'
        'if [ "$rc" = 0 ] && ! grep -Eq ''__P__'' "$o"; then echo "Filter ''${__V__}'' trifft keinen Test." >&2; rc=3; fi'
        'rm -f "$o" "$r"; exit $rc'
    )
    $sh = ($parts -join "`n").Replace('__V__', $FilterVar).Replace('__C__', $Command).Replace('__P__', $PassPattern) + "`n"
    return 'echo ' + [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($sh)) + ' | base64 -d | sh'
}

# Erkennungszeilen fuer bestandene Tests. node --test: Zusammenfassung "# pass 3" (TAP) bzw. "<Info-Symbol> pass 3" (spec); das
# Symbol U+2139 ist fuer grep in UTF-8 ein Buchstabe, darum "ein kurzes Wort ohne Leerzeichen" statt [^[:alnum:]]. Zeilenende
# verankert: eine Testzeile "<Haken> pass 1 (2ms)" fuer einen Test namens "pass 1" zaehlt nicht.
# cargo test: "test result: ok. 3 passed" je Test-Binary; eines mit Treffer genuegt.
$NodeTestPassPattern  = '^[^ ]{1,4} pass [1-9][0-9]*$'
$CargoTestPassPattern = 'test result: ok\. [1-9]'
