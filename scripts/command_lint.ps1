#Requires -Version 7.6
# command_lint.ps1 -- Command-Registry-Coverage-Lint (hartes Gate).
# Prueft die `commands`-Bloecke der Manifeste (packages/*/manifest.json) gegen (a) die festen Befehle des Dienstes
# ('/xxx'-Texte in provisioning/kern/src/ingress/commands.ts, dazu die Manifest-Eintraege mit dispatch, die dieselbe Datei aus den
# Manifesten nimmt) und (b) die /help-Katalog-Doku, fail-closed, beidseitig:
#   (a) jeder behandelte Befehl ist registriert oder auf der Hidden-Allowlist ($hidden);
#   (b) kein Orphan: jeder registrierte Befehl ist real verdrahtet;
#   (c) jeder registrierte Befehl ist in einer /help-Tail-Sektion dokumentiert, in jeder Katalogsprache (Texte
#       <pkg>.help.<tail-id>.body im Textkatalog; gegen die Quelle, nicht die generierte .md);
#   plus Registry-Selbstkonsistenz (cmd-Form, visibility-Enum, keine Dubletten, keine description im Manifest) und der Menue-Text je Sprache
#   (Katalog-Key <pkg>.cmd.<name>, nicht leer, Laengen-Cap; docs/package-contract.md §3.11).
# Aufruf: .\scripts\command_lint.ps1 [-Verbose]   (-Verbose listet die behandelten Befehle)
# Exit-Code = Anzahl Fehler. Kein LLM, kein Netz, kein Substrat.
param([switch]$Verbose)
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$ErrorActionPreference = 'Stop'
$RepoRoot = git -C $PSScriptRoot rev-parse --show-toplevel
$u8 = New-Object System.Text.UTF8Encoding($false)
$fails = 0
function Fail($m) { Write-Host "  [FAIL] $m" -ForegroundColor Red; $script:fails++ }

. (Join-Path $PSScriptRoot 'lib\config_reads.ps1')
. (Join-Path $PSScriptRoot 'lib\test_common.ps1')

# Befehle des Dienstes: @{ found (Datei gelesen, mindestens ein Befehl); cmds }.
function Get-KernCommands([string]$Root) {
    $src = @(Get-KernSources (Join-Path $Root 'packages' 'core'))
    $file = @($src | Where-Object { $_.Rel -ceq 'provisioning/kern/src/ingress/commands.ts' })
    $cmds = @(foreach ($f in $file) { foreach ($l in (Get-TsLiterals $f.Text)) { if ($l.Text -cmatch '^/[a-z][a-z0-9_]*$') { $l.Text } } })
    return @{ found = $file.Count -eq 1 -and $cmds.Count -gt 0; cmds = @($cmds | Select-Object -Unique) }
}

# Behandelt <-> registriert, beidseitig -> Fehlertexte.
function Compare-Commands([string[]]$Handled, [string[]]$Registered) {
    # (a) jeder behandelte Nicht-Hidden-Befehl ist registriert
    foreach ($cmd in ($Handled | Sort-Object)) {
        if ($cmd -notin $hidden -and $cmd -notin $Registered) { "Dienst (ingress/commands.ts) behandelt '$cmd', aber es ist in KEINEM manifest commands.list (un-katalogisiertes Command)" }
    }
    # (b) kein Orphan
    foreach ($cmd in ($Registered | Sort-Object)) { if ($cmd -notin $Handled) { "registry: '$cmd' ist registriert, aber in ingress/commands.ts nicht verdrahtet (Orphan)" } }
}

# --- Hidden-Allowlist: deterministische Befehle, die bewusst nicht im Menue stehen ---
#   /start = Telegram-Spezial (auto-invoked beim Erstkontakt); /hilfe = DE-Alias von /help, /sprache = DE-Alias
#   von /language, /erinnerungen = DE-Alias von /reminders, /kosten = DE-Alias von /costs, /offen = DE-Alias von /open (jeweils selber Branch).
$hidden = @('/start', '/hilfe', '/sprache', '/erinnerungen', '/kosten', '/offen')
$descCap = 48   # Kuerze-Cap fuer ein aufgeraeumtes Menue (Telegram-Hard-Limit der description: 256)
$langs = @((([System.IO.File]::ReadAllText((Join-Path $RepoRoot 'packages\core\manifest.json'), $u8) | ConvertFrom-Json).languages.list) | ForEach-Object { [string]$_.code })

# --- Selbst-Assert: ein erfundener Baum ---
foreach ($c in @(
        @{ rt = 'kern'; ts = "switch (n) { case '/zza': case '/hilfe': return; } // '/weg'`nif (n === '/zzb') a('x /zzc');"; want = "Dienst (ingress/commands.ts) behandelt '/zzb'|registry: '/zzd'" }
        @{ rt = 'kern'; ts = 'export {};'; want = 'leer' }
        @{ rt = 'x'; ts = "'/zzb'"; want = 'leer' })) {
    $tree = New-TestTree @{ 'packages/core/manifest.json' = "{ `"runtime`": `"$($c.rt)`" }"; 'provisioning/kern/src/ingress/commands.ts' = $c.ts }
    try { $k = Get-KernCommands $tree } finally { Remove-Item -Recurse -Force $tree -ErrorAction SilentlyContinue }
    $got = if (-not $k.found) { 'leer' } else { @(Compare-Commands $k.cmds @('/zza', '/zzd') | ForEach-Object { [regex]::Match($_, "^[^']*'[^']*'").Value }) -join '|' }
    if ($got -cne $c.want) { Fail "Selbst-Assert Dienst: '$($c.ts)' ($($c.rt)) -> erwartet '$($c.want)', gefunden '$got' -- Erkennung defekt" }
}

$locCache = @{}
function Get-Locale([string]$Pkg, [string]$Lang) {
    $k = "$Pkg|$Lang"
    if (-not $locCache.ContainsKey($k)) {
        $f = Join-Path $RepoRoot "packages\$Pkg\locales\$Lang.json"
        $locCache[$k] = if (Test-Path $f) { [System.IO.File]::ReadAllText($f, $u8) | ConvertFrom-Json } else { [pscustomobject]@{} }
    }
    $locCache[$k]
}

# --- (1) Registry laden, Selbstkonsistenz, Menue-Texte; nebenbei die Tail-Bodies je Sprache fuer (c) ---
$registered = @{}            # cmd -> visibility
$dispatched = @()            # Befehle, die ein Agent beantwortet
$tailBodies = @{}            # lang -> List[string]
foreach ($l in $langs) { $tailBodies[$l] = New-Object System.Collections.Generic.List[string] }
foreach ($mf in (Get-ChildItem (Join-Path $RepoRoot 'packages\*\manifest.json'))) {
    $mjson = [System.IO.File]::ReadAllText($mf.FullName, $u8) | ConvertFrom-Json
    $pkg = [string]$mjson.name
    if ($mjson.catalog -and $mjson.catalog.tail) {
        foreach ($t in $mjson.catalog.tail) {
            foreach ($l in $langs) { $b = (Get-Locale $pkg $l)."$pkg.help.$($t.id).body"; if ($b) { $tailBodies[$l].Add([string]$b) } }
        }
    }
    if (-not $mjson.commands -or -not $mjson.commands.list) { continue }
    foreach ($c in $mjson.commands.list) {
        $cmd = [string]$c.cmd; $vis = [string]$c.visibility
        if ($cmd -notmatch '^/[a-z][a-z0-9_]{0,31}$') { Fail "registry: ungueltiges cmd '$cmd' (muss ^/[a-z][a-z0-9_]{0,31}`$ matchen)"; continue }
        if ($registered.ContainsKey($cmd))            { Fail "registry: doppeltes cmd '$cmd'"; continue }
        if ($vis -notin @('owner', 'member', 'all'))  { Fail "registry: '$cmd' ungueltige visibility '$vis' (owner|member|all)" }
        if ($null -ne $c.description)                 { Fail "registry: '$cmd' traegt noch description im Manifest — der Menue-Text ist der Katalog-Key $pkg.cmd.$($cmd.TrimStart('/')) (§3.11)" }
        $key = "$pkg.cmd.$($cmd.TrimStart('/'))"
        foreach ($l in $langs) {
            $desc = [string](Get-Locale $pkg $l).$key
            if ([string]::IsNullOrWhiteSpace($desc)) { Fail "registry: '$cmd' Menue-Text $key fehlt in packages/$pkg/locales/$l.json" }
            elseif ($desc.Length -gt $descCap)      { Fail "registry: '$cmd' Menue-Text $key ($l) $($desc.Length) Zeichen > $descCap (Kuerze-Cap; Telegram-Hard-Limit 256)" }
        }
        $registered[$cmd] = $vis
        if ($c.dispatch) { $dispatched += $cmd }
    }
}

# --- (2) Befehle des Dienstes ---
$handled = @{}
$kern = Get-KernCommands $RepoRoot
if (-not $kern.found) { Fail 'provisioning/kern/src/ingress/commands.ts fehlt oder nennt keinen Befehl (umbenannt?)' }
foreach ($cmd in $kern.cmds + $dispatched) { $handled[$cmd] = $true }
foreach ($e in (Compare-Commands @($handled.Keys) @($registered.Keys))) { Fail $e }
if ($Verbose) { Write-Host "  handled = $(@($handled.Keys | Sort-Object) -join ', ')" -ForegroundColor DarkGray }

# --- (c) jeder registrierte Befehl steht je Sprache in einer Tail-Sektion (Wort-Grenze) ---
foreach ($l in $langs) {
    $tailAll = ($tailBodies[$l] -join "`n")
    foreach ($cmd in ($registered.Keys | Sort-Object)) {
        $rx = [regex]::Escape($cmd) + '(?![a-z0-9_])'   # /help matcht NICHT /helper
        if ($tailAll -notmatch $rx) { Fail "registry: '$cmd' ist in KEINER /help-Tail-Sektion ($l) dokumentiert (Hilfe<->Features Drift)" }
    }
}

if ($fails -eq 0) { Write-Host "command_lint: OK ($($registered.Count) Befehl(e) registriert, Dienst + /help-Doku konsistent)" -ForegroundColor Green }
else { Write-Host "command_lint: $fails Fehler" -ForegroundColor Red }
exit ([Math]::Min($fails, 255))
