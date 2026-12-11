#Requires -Version 7.6
# new_release_key.ps1 — einmalig, von der Leitung gestartet: den Release-Signierschluessel des Projekts erzeugen
# (Offline-Schluessel + gpgv, Muster Debian SecureApt).
#
# Was passiert:
#   1. gpg (aus Git for Windows) erzeugt einen Ed25519-Signierschluessel ohne Passwort im gpg-Speicher dieses PCs: Job sign
#      unterschreibt mit leerem Passwort, der Schutz ist der Umgebungs-Schluessel bei GitHub (kein zweites Geheimnis dort;
#      das leere Passwort geht wie jedes per stdin an gpg, scripts/lib/native_process.ps1).
#   2. Der oeffentliche Schluessel landet als Schluesselbund in provisioning/keys/release-signing.gpg (jede Einrichtung legt
#      ihn aus dem Baum nach /etc/lifeagents, provision.sh install_release_keyring).
#   3. Unterschrieben wird nur bei GitHub: Job sign in .github/workflows/release.yml liest den privaten Teil aus dem
#      Umgebungs-Schluessel RELEASE_GPG_KEY der Umgebung release-sign. Jede Installation spielt nur unterschriebene Updates ein.
# Danach: die neue Datei per Anfrage committen. Den privaten Teil legt die Leitung ohne ihn zu lesen in die Zwischenablage, der
# Owner fuegt ihn im Browser als RELEASE_GPG_KEY in release-sign ein (Owner-Charta 16: am Rechner
# tippt der Owner nichts); danach leert sie die Zwischenablage und entfernt den Schluessel aus dem gpg-Speicher, eine Kopie am Rechner bleibt nicht.
# Voraussetzung: gpg (PATH oder Git for Windows). Existiert schon ein Schluessel (Datei oder gpg-Speicher), bricht das Skript mit throw ab.
# Mit dem gpg aus Git for Windows wird vorab 'use-keyboxd' in common.conf des gpg-Home (GNUPGHOME, sonst %USERPROFILE%\.gnupg)
# auskommentiert (keyboxd startet dort nicht).
#
# Usage: .\scripts\new_release_key.ps1 [-Name 'n8n-life-agents release signing'] [-Email <adresse>]
# Exit-Code 0 = ok; jeder Fehler bricht per throw bzw. ErrorActionPreference Stop mit Exit 1 ab.
param(
    [string]$Name = 'n8n-life-agents release signing',
    [string]$Email = ''
)
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$RepoRoot = Split-Path -Parent $PSScriptRoot
. (Join-Path $PSScriptRoot 'lib\native_process.ps1')
$Utf8NoBom = [System.Text.UTF8Encoding]::new($false)

function Get-GpgExe {
    $c = Get-Command gpg -ErrorAction SilentlyContinue
    if ($c) { return $c.Source }
    foreach ($p in @("$env:ProgramFiles\Git\usr\bin\gpg.exe", "${env:ProgramFiles(x86)}\Git\usr\bin\gpg.exe")) {
        if (Test-Path $p) { return $p }
    }
    throw 'gpg nicht gefunden — Git for Windows bringt es mit (usr\bin\gpg.exe).'
}

$gpg = Get-GpgExe
# gpg >= 2.4 legt in einem neuen Home 'use-keyboxd' in common.conf an. Das gpg aus Git for Windows startet keyboxd
# ausserhalb der Git-Bash nicht ("error running '/usr/lib/gnupg/keyboxd'") -> Zeile
# auskommentieren; gpg nutzt dann die Schluesseldatei pubring.kbx direkt (der klassische Weg).
$gpgHome = if ($env:GNUPGHOME) { $env:GNUPGHOME } else { Join-Path $env:USERPROFILE '.gnupg' }
$commonConf = Join-Path $gpgHome 'common.conf'
if ($gpg -like '*\Git\usr\bin\*' -and (Test-Path $commonConf)) {
    $conf = [System.IO.File]::ReadAllText($commonConf, $Utf8NoBom)
    if ($conf -match '(?m)^\s*use-keyboxd\s*$') {
        $conf = [regex]::Replace($conf, '(?m)^\s*use-keyboxd\s*$', '# use-keyboxd  (abgeschaltet: keyboxd startet mit Git-for-Windows-gpg nicht; new_release_key.ps1)')
        [System.IO.File]::WriteAllText($commonConf, $conf, $Utf8NoBom)
        Write-Host "gpg-Einstellung angepasst: 'use-keyboxd' in $commonConf abgeschaltet." -ForegroundColor DarkGray
    }
}
$keyFile = Join-Path $RepoRoot 'provisioning\keys\release-signing.gpg'
if (Test-Path $keyFile) {
    throw "Es gibt schon einen Release-Schluessel ($keyFile). Ein Schluesselwechsel ist bewusst kein Ein-Befehl-Vorgang (Installationen vertrauen nur dem ersten): docs/reference/provisioning.md *Release-Signatur*."
}
$uid = if ($Email) { "$Name <$Email>" } else { $Name }
# Nur der Exit-Code zaehlt (gpg schreibt beim ersten Lauf "directory '.../.gnupg' created" nach stderr).
& $gpg --batch --list-keys $uid *> $null
$listRc = $LASTEXITCODE
if ($listRc -eq 0) { throw "Im gpg-Speicher gibt es schon einen Schluessel '$uid' — anderen -Name waehlen oder den alten bewusst exportieren." }

Write-Host "Erzeuge den Ed25519-Signierschluessel '$uid' ..." -ForegroundColor Cyan
$genRc = Invoke-GpgPassphrase -Gpg $gpg -Passphrase '' -Arguments @('--quick-generate-key', $uid, 'ed25519', 'sign', 'never')
if ($genRc -ne 0) { throw 'Schluessel-Erzeugung fehlgeschlagen.' }

$fpr = ((& $gpg --batch --with-colons --list-keys $uid) | Where-Object { $_ -like 'fpr:*' } | Select-Object -First 1).Split(':')[9]
if (-not $fpr) { throw 'Fingerabdruck des neuen Schluessels nicht lesbar.' }

New-Item -ItemType Directory -Force (Split-Path $keyFile) | Out-Null
& $gpg --batch --yes --output $keyFile --export $fpr
if ($LASTEXITCODE -ne 0 -or -not (Test-Path $keyFile)) { throw 'Export des oeffentlichen Schluessels fehlgeschlagen.' }

Write-Host ''
Write-Host "Fertig. Fingerabdruck: $fpr" -ForegroundColor Green
Write-Host '  Neu: provisioning/keys/release-signing.gpg — bitte committen.'
Write-Host '  Privater Teil nach GitHub (Umgebung release-sign, Schluessel RELEASE_GPG_KEY): die Leitung legt ihn ungelesen in die' -ForegroundColor Yellow
Write-Host "    Zwischenablage (& '$gpg' --export-secret-keys --armor $fpr | Set-Clipboard), der Owner fuegt ihn im Browser ein."
Write-Host "    Danach: Zwischenablage leeren (Set-Clipboard -Value ' ') und vom PC entfernen (& '$gpg' --batch --yes --delete-secret-keys $fpr)."
Write-Host '  Ohne diesen Eintrag unterschreibt der Job sign kein Update.'
