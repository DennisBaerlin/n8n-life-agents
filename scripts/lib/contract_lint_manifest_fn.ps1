#Requires -Version 7.6
# Dot-gesourct von scripts/contract_lint.ps1 (nutzt dessen $pkgDir, $RepoRoot, Read-Manifest, $errors): Pruefungen (45) und (46), beide: ein
# Manifest-Block nennt eine fn des eigenen Pakets. Unten die Suche fuer Pakete im Dienst kern, zu (1), (6), (7), (9), (9b), (12b), (12g) und (27).
# ---------------------------------------------------------------
# (45) PROMPT-ARTEN (docs/package-contract.md §2 prompt_kinds): jeder Eintrag ist ein Objekt {answer_fn, on_reply}; answer_fn
#     zeigt ins eigene Paket-Schema und hat eine R__fn-Datei (sonst ueberspringt der Seeder still mit Warnung); on_reply ist
#     resend oder supersede (gleiche Regel als CHECK prompt_kinds_on_reply_check); die Art ist paket-uebergreifend eindeutig
#     (core.prompt_kinds.kind ist PK, der Seeder haengte sonst still um). Selbst-Asserts am Ende.
# ---------------------------------------------------------------
function Get-PromptKindIssues([string]$Pkg, $Block, [scriptblock]$HasFile) {
    $out = New-Object System.Collections.Generic.List[string]
    foreach ($p in $Block.PSObject.Properties) {
        if ($p.Name -eq '_comment') { continue }
        $ctx = "PROMPT-KIND: packages/$Pkg/manifest.json prompt_kinds '$($p.Name)'"
        if ($p.Name -notmatch '^[a-z][a-z0-9_]*$') { $out.Add("${ctx}: Art muss ^[a-z][a-z0-9_]*$ sein.") }
        $v = $p.Value
        if ($v -isnot [System.Management.Automation.PSCustomObject]) { $out.Add("${ctx}: muss ein Objekt { answer_fn, on_reply } sein."); continue }
        $fn = [string]$v.answer_fn
        if ($fn -notmatch '^([a-z][a-z0-9_]*)\.([a-z][a-z0-9_]*)$') { $out.Add("${ctx}: answer_fn fehlt/ungueltig (schema.fn erwartet).") }
        elseif ($Matches[1] -ne $Pkg) { $out.Add("${ctx}: answer_fn '$fn' liegt nicht im eigenen Schema (Boundary wie callback_handlers).") }
        elseif (-not (& $HasFile $Pkg $Matches[2])) { $out.Add("${ctx}: answer_fn '$fn' hat keine Datei packages/$Pkg/db/migrations/R__$($Matches[2]).sql.") }
        if (@('resend', 'supersede') -notcontains [string]$v.on_reply) { $out.Add("${ctx}: on_reply muss resend oder supersede sein.") }
    }
    return , $out
}

$promptKindOwner = @{}
$hasRFile = { param($pkg, $fname) Test-Path (Join-Path $pkgDir "$pkg\db\migrations\R__$fname.sql") }
foreach ($pdir in (Get-ChildItem $pkgDir -Directory -ErrorAction SilentlyContinue)) {
    $mf = Read-Manifest $pdir.Name
    if ($null -eq $mf -or -not $mf.prompt_kinds) { continue }
    foreach ($i in (Get-PromptKindIssues $pdir.Name $mf.prompt_kinds $hasRFile)) { $errors.Add($i) }
    foreach ($p in $mf.prompt_kinds.PSObject.Properties) {
        if ($p.Name -eq '_comment') { continue }
        if ($promptKindOwner.ContainsKey($p.Name)) {
            $errors.Add("PROMPT-KIND: packages/$($pdir.Name)/manifest.json prompt_kinds '$($p.Name)': Art schon von Paket '$($promptKindOwner[$p.Name])' belegt.")
        } else { $promptKindOwner[$p.Name] = $pdir.Name }
    }
}

# Selbst-Asserts: ein gueltiger Eintrag ist still, jede Verletzung meldet genau einen Fehler.
$pkYes = { param($pkg, $fname) $true }
$pkNo  = { param($pkg, $fname) $false }
foreach ($sa in @(
    @{ n = 'gueltig';        b = '{"k":{"answer_fn":"zz.fn_a","on_reply":"supersede"}}'; f = $pkYes; want = 0 },
    @{ n = 'fremdes Schema'; b = '{"k":{"answer_fn":"core.fn_a","on_reply":"resend"}}';  f = $pkYes; want = 1 },
    @{ n = 'ohne Datei';     b = '{"k":{"answer_fn":"zz.fn_a","on_reply":"resend"}}';    f = $pkNo;  want = 1 },
    @{ n = 'on_reply';       b = '{"k":{"answer_fn":"zz.fn_a","on_reply":"keep"}}';      f = $pkYes; want = 1 },
    @{ n = 'kein Objekt';    b = '{"k":"zz.fn_a"}';                                      f = $pkYes; want = 1 })) {
    $got = (Get-PromptKindIssues 'zz' ($sa.b | ConvertFrom-Json) $sa.f).Count
    if ($got -ne $sa.want) { $errors.Add("PROMPT-KIND SELBST-ASSERT '$($sa.n)': erwartet $($sa.want), gefunden $got -- Check 45 ist defekt.") }
}

# ---------------------------------------------------------------
# (46) WECHSELKURS-ANBIETER (docs/package-contract.md §3.14): der rate_providers-Block ist ein Objekt { rate_fn }; rate_fn zeigt
#     ins eigene Paket-Schema und hat eine R__fn-Datei (fremdes Schema: der Seeder ueberspringt mit Warnung und core.rate_providers
#     lehnt es per CHECK ab; fehlende Datei: der Seeder legt die Zeile an und warnt nur). Hoechstens ein Anbieter je Paket (package ist PK). Selbst-Asserts am Ende.
# ---------------------------------------------------------------
function Get-RateProviderIssues([string]$Pkg, $Block, [scriptblock]$HasFile) {
    $out = New-Object System.Collections.Generic.List[string]
    $ctx = "RATE-PROVIDER: packages/$Pkg/manifest.json rate_providers"
    if ($Block -isnot [System.Management.Automation.PSCustomObject]) { $out.Add("${ctx}: muss ein Objekt { rate_fn } sein."); return , $out }
    $fn = [string]$Block.rate_fn
    if ($fn -notmatch '^([a-z][a-z0-9_]*)\.([a-z][a-z0-9_]*)$') { $out.Add("${ctx}: rate_fn fehlt/ungueltig (schema.fn erwartet).") }
    elseif ($Matches[1] -ne $Pkg) { $out.Add("${ctx}: rate_fn '$fn' liegt nicht im eigenen Schema (Boundary wie callback_handlers).") }
    elseif (-not (& $HasFile $Pkg $Matches[2])) { $out.Add("${ctx}: rate_fn '$fn' hat keine Datei packages/$Pkg/db/migrations/R__$($Matches[2]).sql.") }
    return , $out
}

foreach ($pdir in (Get-ChildItem $pkgDir -Directory -ErrorAction SilentlyContinue)) {
    $mf = Read-Manifest $pdir.Name
    if ($null -eq $mf -or -not $mf.rate_providers) { continue }
    foreach ($i in (Get-RateProviderIssues $pdir.Name $mf.rate_providers $hasRFile)) { $errors.Add($i) }
}

# Selbst-Asserts: ein gueltiger Eintrag ist still, jede Verletzung meldet genau einen Fehler.
foreach ($sa in @(
    @{ n = 'gueltig';        b = '{"rate_fn":"zz.fn_rate"}';   f = $pkYes; want = 0 },
    @{ n = 'fremdes Schema'; b = '{"rate_fn":"core.fn_rate"}'; f = $pkYes; want = 1 },
    @{ n = 'ohne Datei';     b = '{"rate_fn":"zz.fn_rate"}';   f = $pkNo;  want = 1 },
    @{ n = 'ohne rate_fn';   b = '{"x":1}';                    f = $pkYes; want = 1 },
    @{ n = 'kein Objekt';    b = '"zz.fn_rate"';               f = $pkYes; want = 1 })) {
    $got = (Get-RateProviderIssues 'zz' ($sa.b | ConvertFrom-Json) $sa.f).Count
    if ($got -ne $sa.want) { $errors.Add("RATE-PROVIDER SELBST-ASSERT '$($sa.n)': erwartet $($sa.want), gefunden $got -- Check 46 ist defekt.") }
}

# ---------------------------------------------------------------
# PAKETE IM DIENST KERN (Manifest "runtime": "kern"): Was (1), (7), (9), (12b), (12g) und (27) sonst in den Ablaeufen suchen, steht dort in
#     packages/<pkg>/kern/**/*.ts (Get-KernSources). Die Regeln selbst bleiben in contract_lint.ps1. Selbst-Asserts am Ende.
# ---------------------------------------------------------------
. (Join-Path $PSScriptRoot 'config_reads.ps1')

# $Sources: Paket -> Quellen. Rueckgabe: Switches = '<pkg>|<schluessel>' (enableKey eines Zeitplans, core.fn_config_get(.., 'cron_enable', ..));
# Config = '<pkg>|<kategorie>|<schluessel>' -> Datei; Secrets = Paket -> Name aus ctx.secret('<NAME>') -> Datei.
function Get-KernUse([hashtable]$Sources) {
    $use = @{ Switches = New-Object System.Collections.Generic.HashSet[string]; Config = @{}; Secrets = @{} }
    foreach ($pkg in $Sources.Keys) {
        $use.Secrets[$pkg] = @{}
        foreach ($s in $Sources[$pkg]) {
            if ($s.Rel -clike '*/kern/crons/*') { foreach ($m in [regex]::Matches($s.Text, "\benableKey:\s*['`"]([a-z0-9_]+)")) { [void]$use.Switches.Add("$pkg|$($m.Groups[1].Value)") } }
            foreach ($m in [regex]::Matches($s.Text, "\bfn_config_(?:get|require)\(\s*'([a-z0-9_]+)'\s*,\s*'([a-z0-9_]+)'\s*,\s*'([a-z0-9_]+)'")) {
                $p, $c, $k = $m.Groups[1..3].Value
                $use.Config["$p|$c|$k"] = $s.Rel
                if ($c -ceq 'cron_enable') { [void]$use.Switches.Add("$p|$k") }
            }
            foreach ($m in [regex]::Matches($s.Text, "\bsecret\(\s*['`"]([A-Za-z0-9_]+)")) { $use.Secrets[$pkg][$m.Groups[1].Value] = $s.Rel }
        }
    }
    return $use
}

# (1) im Dienst: eine genannte fn ohne Definition, auch als Text (write: { fn: 'finance.fn_x' }); ein zusammengesetzter Name zaehlt nicht.
function Get-KernDeadFnIssues($Files, [string]$SchemaAlt, $Known) {
    foreach ($s in $Files) {
        foreach ($m in [regex]::Matches($s.Text, "(?<![\w.])(?:$SchemaAlt)\.(fn_[a-z0-9_]+)(?![a-z0-9_$])")) {
            if (-not $Known.Contains($m.Groups[1].Value)) { "TOTE fn-REFERENZ: $($s.Rel) nennt '$($m.Value)' -- keine Definition in packages/*/db/ gefunden." }
        }
    }
}

# (12b) im Dienst: Er liest die Schluessel einzeln und nur, wenn das eigene Manifest sie nennt (secretNames in provisioning/kern/src/loader.ts).
# $InWorkflows: Platzhalter, die ein in n8n gebliebener Dienst-Ablauf des Pakets noch traegt.
function Get-KernCredentialIssues([string]$Pkg, $Block, [hashtable]$Read, [string[]]$InWorkflows) {
    $declared = @()
    foreach ($c in @($Block.PSObject.Properties | Where-Object { $_ -and $_.Name -ne '_comment' })) {
        foreach ($e in @($c.Value.env.PSObject.Properties.Name)) {
            $declared += $e
            if (-not $Read.ContainsKey($e) -and $InWorkflows -cnotcontains [string]$c.Value.placeholder) {
                "CREDENTIALS ORPHAN: packages/$Pkg/manifest.json fragt credentials.$($c.Name).env.$e ab, aber keine Datei unter packages/$Pkg/kern/ liest ihn mit ctx.secret('$e') (tote Deklaration)."
            }
        }
    }
    foreach ($n in @($Read.Keys | Where-Object { $declared -cnotcontains $_ } | Sort-Object)) {
        "CREDENTIALS FEHLT: $($Read[$n]) liest ctx.secret('$n'), aber packages/$Pkg/manifest.json nennt ihn in keinem credentials.*.env -- der Dienst bricht mit secret_not_declared ab."
    }
}

# Quellen samt allem, was sie aus packages/*/kern/ einbinden (../lib/x.ts, ../../../core/kern/lib/x.ts), auch ueber mehrere Stufen.
# $Load: Pfad ab Repo -> Text ohne Kommentare oder $null.
function Get-KernImportClosure($Roots, [scriptblock]$Load) {
    $texts = [ordered]@{}
    $queue = New-Object System.Collections.Generic.Queue[string]
    foreach ($r in $Roots) { $queue.Enqueue($r.Rel) }
    while ($queue.Count) {
        $rel = $queue.Dequeue()
        if ($texts.Contains($rel)) { continue }
        $text = & $Load $rel
        if ($null -eq $text) { continue }   # eine fehlende Datei meldet die Typpruefung des Dienstes
        $texts[$rel] = $text
        foreach ($m in [regex]::Matches($text, "\b(?:from|import)\s*\(?\s*['`"](\.[^'`"]+)['`"]")) {
            $to = ([uri]::new([uri]"file:///$rel", $m.Groups[1].Value)).AbsolutePath.TrimStart('/')
            if ($to -cmatch '^packages/[^/]+/kern/') { $queue.Enqueue($to) }
        }
    }
    return $texts
}
# (9) im Dienst: jede genannte Schreib-fn zaehlt, denn ctx.write bekommt ihren Namen als Text.
function Get-KernContextWriteIssues([string]$Cron, $Texts, [string]$WriteRe, $Writers) {
    foreach ($rel in $Texts.Keys) {
        $via = if ($rel -ceq $Cron) { '' } else { " (ueber $rel)" }
        if ($Texts[$rel] -match $WriteRe) { "CRON-CONTEXT-WRITE (M1): $Cron$via schreibt DIREKT agent.core_contexts -- ein Cron darf das NIE (einziger Schreibpfad = owner-gegatete Approve-fn)." }
        foreach ($fn in @([regex]::Matches($Texts[$rel], '\bfn_[a-z0-9_]+') | ForEach-Object { $_.Value } | Sort-Object -Unique | Where-Object { $Writers.Contains($_) })) {
            "CRON-CONTEXT-WRITE (M1): $Cron$via ruft '$fn', die (transitiv) agent.core_contexts schreibt -- ein Cron darf das NIE (einziger Schreibpfad = owner-gegatete Approve-fn)."
        }
    }
}
# (6) im Dienst: agent.tool_<name> ist packages/core/kern/tools/<name>.ts (workflowNames in provisioning/kern/src/loader.ts).
function Test-KernService([string]$Workflow, [string[]]$Rels) { return $Workflow -cmatch '^agent\.tool_([a-z0-9_]+)$' -and $Rels -ccontains "packages/core/kern/tools/$($Matches[1]).ts" }
# (9b) im Dienst: Vorsilben, die ein fester Arm nimmt, bevor die Registry gefragt wird. Leer = Erkennung defekt.
function Get-KernTapPrefixes($Files) {
    $text = { param($name) [string](@($Files | Where-Object { $_.Rel -ceq "provisioning/kern/src/ingress/callbacks/$name.ts" })[0].Text) }
    $arms = @(Get-KernFixedArms (& $text 'fixed'))
    if (-not $arms.Count) { return }
    $arms | ForEach-Object { $_.Prefix }
    foreach ($m in [regex]::Matches((& $text 'dispatch'), "\bprefix === '([a-z_]+)' \?|\.startsWith\('([a-z_]+):'\)")) { "$($m.Groups[1].Value)$($m.Groups[2].Value)" }
}

$kernSources = @{}
foreach ($pdir in (Get-ChildItem $pkgDir -Directory -ErrorAction SilentlyContinue)) { $kernSources[$pdir.Name] = @(Get-KernSources $pdir.FullName) }
$kernUse = Get-KernUse $kernSources
$kernFiles = @($kernSources.Values | ForEach-Object { $_ })
$kernCrons = @($kernFiles | Where-Object { $_.Rel -clike '*/kern/crons/*' })
$kernLoad = { param($rel) $f = Join-Path $RepoRoot $rel; if (Test-Path -LiteralPath $f) { Remove-TsComment ([System.IO.File]::ReadAllText($f)) } }

# Selbst-Asserts: je Regel ein guter und ein schlechter Fall.
$ksFiles = @{
    'packages/zz/kern/crons/a.ts'    = "import { b } from '../lib/b.ts'; import type { X } from '../../../../provisioning/kern/src/types.ts'; defineCron({ enableKey: 'k1', run: () => ctx.secret('ZZ_KEY') })"   # lint-ignore: erfundener Pfad
    'packages/zz/kern/lib/b.ts'      = "import { c } from '../../../core/kern/lib/c.ts'; one(``SELECT core.fn_config_require('zz', 'general', 'url'), core.fn_config_get('zz','cron_enable','k2')``)"   # lint-ignore: erfundener Pfad
    'packages/core/kern/lib/c.ts'    = "import { b } from '../../../zz/kern/lib/b.ts'; ctx.write({ fn: 'agent.fn_zz_write', role: 'host' })"   # lint-ignore: erfundener Pfad
    'packages/zz/kern/tools/t.ts'    = "const enableKey = 'x'; defineReadTool({ enableKey: 'k3' })"   # lint-ignore: erfundener Pfad
}
$ksUse = Get-KernUse @{ zz = @($ksFiles.Keys | Where-Object { $_ -clike 'packages/zz/*' } | ForEach-Object { @{ Rel = $_; Text = $ksFiles[$_] } }) }
$ksTexts = Get-KernImportClosure @(@{ Rel = 'packages/zz/kern/crons/a.ts' }) { param($rel) $ksFiles[$rel] }   # lint-ignore: erfundener Pfad
$ksRe = '(?i)UPDATE\s+agent\.core_contexts\b'
$ksCred = '{"_comment":"x","c":{"placeholder":"__CRED_C__","env":{"ZZ_KEY":{},"ZZ_ID":{}}}}' | ConvertFrom-Json
$ksTaps = @(@{ Rel = 'provisioning/kern/src/ingress/callbacks/fixed.ts'; Text = "const X = [['nein', 1]];`nexport const FIXED: ReadonlyMap<string, Arm> = new Map<string, Arm>([`n  ['zza', a], ['zzb', b('x.fn_y', 'k')],`n]);" }
    @{ Rel = 'provisioning/kern/src/ingress/callbacks/dispatch.ts'; Text = "if (data.startsWith('zzc:')) x(); const f = prefix === 'zzd' ? t : FIXED.get(prefix); if (prefix === 'zze' && r) y();" })
foreach ($sa in @(
    @{ n = 'feste Knoepfe';          got = @(Get-KernTapPrefixes $ksTaps) -join ','; want = 'zza,zzb,zzc,zzd' },
    @{ n = 'feste Knoepfe fehlen';   got = @(Get-KernTapPrefixes @($ksTaps[1])).Count; want = 0 },
    @{ n = 'Core-Dienst';            got = @('agent.tool_zz', 'agent.tool_weg', 'core.sub_zz' | Where-Object { Test-KernService $_ @('packages/core/kern/tools/zz.ts') }) -join ','; want = 'agent.tool_zz' },   # lint-ignore: erfundener Pfad
    @{ n = 'Schalter';               got = (@($ksUse.Switches) | Sort-Object) -join ','; want = 'zz|k1,zz|k2' },
    @{ n = 'Laufzeit-Werte';         got = (@($ksUse.Config.Keys) | Sort-Object) -join ','; want = 'zz|cron_enable|k2,zz|general|url' },
    @{ n = 'Einbindung ueber zwei Stufen'; got = (@($ksTexts.Keys) | Sort-Object) -join ','; want = 'packages/core/kern/lib/c.ts,packages/zz/kern/crons/a.ts,packages/zz/kern/lib/b.ts' },   # lint-ignore: erfundener Pfad
    @{ n = 'Schreib-fn in der Einbindung'; got = @(Get-KernContextWriteIssues 'packages/zz/kern/crons/a.ts' $ksTexts $ksRe @('fn_zz_write')) -join ' '; like = "*(ueber packages/core/kern/lib/c.ts) ruft 'fn_zz_write'*" },   # lint-ignore: erfundener Pfad
    @{ n = 'andere fn bleibt still'; got = @(Get-KernContextWriteIssues 'packages/zz/kern/crons/a.ts' $ksTexts $ksRe @('fn_zz')).Count; want = 0 },   # lint-ignore: erfundener Pfad
    @{ n = 'direktes SQL';           got = @(Get-KernContextWriteIssues 'c' @{ c = 'UPDATE agent.core_contexts SET x = 1' } $ksRe @()).Count; want = 1 },
    @{ n = 'Lesen bleibt still';     got = @(Get-KernContextWriteIssues 'c' @{ c = 'SELECT 1 FROM agent.core_contexts' } $ksRe @()).Count; want = 0 },
    @{ n = 'tote fn';                got = @(Get-KernDeadFnIssues @(@{ Rel = 'x.ts'; Text = "fn: 'zz.fn_da', 'SELECT zz.fn_weg(1), y.fn_fremd(), zz.fn_``${art}'" }) 'zz' @('fn_da')) -join ' '; like = "TOTE fn-REFERENZ: x.ts nennt 'zz.fn_weg' *" },
    @{ n = 'Zugang ungelesen';       got = @(Get-KernCredentialIssues 'zz' $ksCred $ksUse.Secrets['zz'] @()) -join ' '; like = 'CREDENTIALS ORPHAN: *env.ZZ_ID *' },
    @{ n = 'Zugang noch im Ablauf';  got = @(Get-KernCredentialIssues 'zz' $ksCred @{} @('__CRED_C__')).Count; want = 0 },
    @{ n = 'Zugang ohne Eintrag';    got = @(Get-KernCredentialIssues 'zz' $null @{ ZZ_KEY = 'x.ts' } @()) -join ' '; like = "CREDENTIALS FEHLT: x.ts liest ctx.secret('ZZ_KEY')*" })) {
    if ($(if ($sa.like) { $sa.got -cnotlike $sa.like } else { $sa.got -cne $sa.want })) { $errors.Add("DIENST-KERN SELBST-ASSERT '$($sa.n)': erwartet $($sa.want)$($sa.like), gefunden $($sa.got) -- die Suche in kern/ ist defekt.") }
}
