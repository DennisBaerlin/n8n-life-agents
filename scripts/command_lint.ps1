#Requires -Version 7.6
# command_lint.ps1 -- Command-Registry-Coverage-Lint (hartes Gate).
# Prueft die `commands`-Bloecke der Manifeste (packages/*/manifest.json) gegen (a) die deterministischen
# Zweige des Orchestrator-Switch `Command router` in den gebauten Workflow-JSONs (getrackt, kein dist/)
# und (b) die /help-Katalog-Doku, fail-closed, beidseitig:
#   (a) jeder im Router behandelte Befehl (gequotetes '/xxx'-Literal in einer leftValue-Bedingung) ist
#       registriert oder auf der Hidden-Allowlist ($hidden);
#   (b) kein Orphan: jeder registrierte Befehl ist real im Router verdrahtet;
#   (c) jeder registrierte Befehl ist in einer /help-Tail-Sektion dokumentiert, in jeder Katalogsprache (Texte
#       <pkg>.help.<tail-id>.body im Textkatalog; gegen die Quelle, nicht die generierte .md);
#   plus Registry-Selbstkonsistenz (cmd-Form, visibility-Enum, keine Dubletten, keine description im Manifest), genau ein
#   Switch-Node 'Command router' im Bau und der Menue-Text je Sprache
#   (Katalog-Key <pkg>.cmd.<name>, nicht leer, Laengen-Cap; docs/package-contract.md §3.11).
# Steht core im Dienst kern (Manifest "runtime": "kern"), gibt es keinen Switch: Dann zaehlen die '/xxx'-Texte aus
# provisioning/kern/src/ingress/commands.ts und die Manifest-Eintraege mit dispatch (die nimmt dieselbe Datei aus den Manifesten).
# Aufruf: .\scripts\command_lint.ps1 [-Verbose]   (-Verbose listet die im Router behandelten Befehle)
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

# Befehle des Dienstes: @{ found (Datei gelesen); cmds }. $null, solange core in n8n laeuft.
function Get-KernCommands([string]$Root) {
    $src = @(Get-KernSources (Join-Path $Root 'packages' 'core'))
    if (-not $src.Count) { return $null }
    $file = @($src | Where-Object { $_.Rel -ceq 'provisioning/kern/src/ingress/commands.ts' })
    $cmds = @(foreach ($f in $file) { foreach ($l in (Get-TsLiterals $f.Text)) { if ($l.Text -cmatch '^/[a-z][a-z0-9_]*$') { $l.Text } } })
    return @{ found = $file.Count -eq 1 -and $cmds.Count -gt 0; cmds = @($cmds | Select-Object -Unique) }
}

# Behandelt <-> registriert, beidseitig -> Fehlertexte.
function Compare-Commands([string[]]$Handled, [string[]]$Registered, [string]$Place) {
    # (a) jeder behandelte Nicht-Hidden-Befehl ist registriert
    foreach ($cmd in ($Handled | Sort-Object)) {
        if ($cmd -notin $hidden -and $cmd -notin $Registered) { "Router behandelt '$cmd' ($Place), aber es ist in KEINEM manifest commands.list (un-katalogisiertes Command)" }
    }
    # (b) kein Orphan
    foreach ($cmd in ($Registered | Sort-Object)) { if ($cmd -notin $Handled) { "registry: '$cmd' ist registriert, aber NICHT im $Place verdrahtet (Orphan)" } }
}

# --- Hidden-Allowlist: deterministische Befehle, die bewusst nicht im Menue stehen ---
#   /start = Telegram-Spezial (auto-invoked beim Erstkontakt); /hilfe = DE-Alias von /help, /sprache = DE-Alias
#   von /language, /erinnerungen = DE-Alias von /reminders, /kosten = DE-Alias von /costs, /offen = DE-Alias von /open (jeweils selber Branch).
$hidden = @('/start', '/hilfe', '/sprache', '/erinnerungen', '/kosten', '/offen')
$descCap = 48   # Kuerze-Cap fuer ein aufgeraeumtes Menue (Telegram-Hard-Limit der description: 256)
$langs = @((([System.IO.File]::ReadAllText((Join-Path $RepoRoot 'packages\core\manifest.json'), $u8) | ConvertFrom-Json).languages.list) | ForEach-Object { [string]$_.code })

# --- Selbst-Assert: ein erfundener Baum ohne Ablaeufe, core im Dienst ---
foreach ($c in @(
        @{ rt = 'kern'; ts = "switch (n) { case '/zza': case '/hilfe': return; } // '/weg'`nif (n === '/zzb') a('x /zzc');"; want = "Router behandelt '/zzb'|registry: '/zzd'" }
        @{ rt = 'kern'; ts = 'export {};'; want = 'leer' }
        @{ rt = 'n8n'; ts = "'/zzb'"; want = 'n8n' })) {
    $tree = New-TestTree @{ 'packages/core/manifest.json' = "{ `"runtime`": `"$($c.rt)`" }"; 'provisioning/kern/src/ingress/commands.ts' = $c.ts }
    try { $k = Get-KernCommands $tree } finally { Remove-Item -Recurse -Force $tree -ErrorAction SilentlyContinue }
    $got = if (-not $k) { 'n8n' } elseif (-not $k.found) { 'leer' } else { @(Compare-Commands $k.cmds @('/zza', '/zzd') 'x' | ForEach-Object { [regex]::Match($_, "^[^']*'[^']*'").Value }) -join '|' }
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

# --- (2) Router-Tokens aus dem gebauten Orchestrator-Switch `Command router` ---
# Nur getrackte workflows/-Verzeichnisse, kein rekursiver Glob (.local/backups/** haette alte Orchestrator-
# JSONs mit /help-Literalen). Node per name=='Command router' und type=='switch'; Fehler bei 0 oder >1.
$wfDirs = @()
foreach ($p in (Get-ChildItem -Path (Join-Path $RepoRoot 'packages') -Directory -ErrorAction SilentlyContinue)) {
    $w = Join-Path $p.FullName 'workflows'; if (Test-Path $w) { $wfDirs += $w }
}
$routerNodes = @()
foreach ($file in (Get-ChildItem $wfDirs -Filter '*.json')) {
    $wf = [System.IO.File]::ReadAllText($file.FullName, $u8) | ConvertFrom-Json
    foreach ($n in $wf.nodes) {
        if ($n.type -eq 'n8n-nodes-base.switch' -and [string]$n.name -eq 'Command router') { $routerNodes += $n }
    }
}
$handled = @{}
$kern = Get-KernCommands $RepoRoot
if ($kern) {
    if (-not $kern.found) { Fail 'core steht im Dienst kern, aber provisioning/kern/src/ingress/commands.ts fehlt oder nennt keinen Befehl (umbenannt?)' }
    foreach ($cmd in $kern.cmds + $dispatched) { $handled[$cmd] = $true }
    foreach ($e in (Compare-Commands @($handled.Keys) @($registered.Keys) 'Dienst (ingress/commands.ts)')) { Fail $e }
} elseif ($routerNodes.Count -ne 1) {
    Fail "Genau EIN Switch-Node 'Command router' erwartet, $($routerNodes.Count) gefunden (Rename/Build-Drift?)"
} else {
    foreach ($r in $routerNodes[0].parameters.rules.values) {
        foreach ($cond in $r.conditions.conditions) {
            # nur gequotet ('/xxx'), damit das Regex-Literal /\s+/ nicht als Befehl zaehlt
            foreach ($m in [regex]::Matches([string]$cond.leftValue, "'(/[a-z][a-z0-9_]*)'")) {
                $handled[$m.Groups[1].Value] = $true
            }
        }
    }
    foreach ($e in (Compare-Commands @($handled.Keys) @($registered.Keys) "'Command router'")) { Fail $e }
}
if ($Verbose) { Write-Host "  handled = $(@($handled.Keys | Sort-Object) -join ', ')" -ForegroundColor DarkGray }

# --- (c) jeder registrierte Befehl steht je Sprache in einer Tail-Sektion (Wort-Grenze) ---
foreach ($l in $langs) {
    $tailAll = ($tailBodies[$l] -join "`n")
    foreach ($cmd in ($registered.Keys | Sort-Object)) {
        $rx = [regex]::Escape($cmd) + '(?![a-z0-9_])'   # /help matcht NICHT /helper
        if ($tailAll -notmatch $rx) { Fail "registry: '$cmd' ist in KEINER /help-Tail-Sektion ($l) dokumentiert (Hilfe<->Features Drift)" }
    }
}

if ($fails -eq 0) { Write-Host "command_lint: OK ($($registered.Count) Befehl(e) registriert, Router + /help-Doku konsistent)" -ForegroundColor Green }
else { Write-Host "command_lint: $fails Fehler" -ForegroundColor Red }
exit ([Math]::Min($fails, 255))
