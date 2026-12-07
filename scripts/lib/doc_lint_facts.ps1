#Requires -Version 7.6
# Doku nennt nur Existierendes: jede Funktion Get-<Regel>Issues <Root> liefert Meldungen (leer = ok). Dot-sourcen.
# Test: scripts/dev/doc_lint_facts_test.ps1. Korpus und Datei-Zugriff: doc_lint_common.ps1.
#   Get-DocFactIssues    alle Doku-Regeln (vorgesehen fuer doc_lint)
#     CliVerb            `lifeagents <verb> [<unter>]` steht im Verteiler (case-Zweige von lifeagents.tpl, den CLI-Bibliotheken und dem Rechner-Befehl in setup.sh)
#     Name               *_lint, *_test, *.sh, Verb-Noun und fn_* in Doku und Code-Kommentaren gibt es im Repo (Verb-Noun auch als PowerShell-Befehl)
#     TextKey            Text-Schluessel `<pkg>.<bereich>.<name>` gibt es im Katalog, als Einstellung oder als Workflow
#     ButtonName         ein in „…“ genannter Knopf (Site, deutscher Katalog) ist eine Beschriftung aus dem Katalog.
#                        Beschriftung = Wert mit hoechstens 6 Woertern, einzeilig, ohne . ! ? : am Ende (Schluessel egal)
#     SectionRef         Paragraf-Verweise loesen in der genannten Datei bzw. im Skill auf, ohne Nennung in der eigenen:
#                        erst Ueberschrift n.m, sonst Abschnitt n mit nummeriertem Listenpunkt m
#     RuntimePath        /etc/lifeagents, /var, /opt: der Pfad kommt unter provisioning/ vor
#     HookStage          genannte Gate-Stufe = stages in .pre-commit-config.yaml
#     OpenItem           keine Offen-Marke in der Doku
#     List               von Hand gefuehrte Listen = ihre Quelle ($script:DocListChecks)
#     DuplicateSentence  derselbe Satz (ab 12 Woertern) steht in nur einer Datei
#     JsonComment        "_comment" in JSON ohne Herkunft/Verlauf (Regel aus comment_lint.ps1)
#   Get-LocaleFactIssues Katalog-Regeln (vorgesehen fuer locale_lint)
#     DuplicateText      derselbe Text (ab 4 Woertern) hat im deutschen Katalog eines Pakets nur einen Schluessel
#     ColorWord          keine Farbwoerter im Katalog
#     Glossary           die in config/glossary.json gesperrten Woerter stehen weder im Katalog noch auf der Site
. (Join-Path $PSScriptRoot 'doc_lint_common.ps1')

# --- Hilfen ------------------------------------------------------------------------------------------------------
# Code-Stellen einer Markdown-Datei: Zeilen in ```-Bloecken und Inline-Spannen. -> { Line; Text }
function Get-CodeSegments([string[]]$Lines) {
    $fence = $false
    for ($i = 0; $i -lt $Lines.Count; $i++) {
        $l = $Lines[$i]
        if ($l -match '^\s*(```|~~~)') { $fence = -not $fence; continue }
        if ($l -match 'lint-ignore') { continue }
        if ($fence) { [pscustomobject]@{ Line = $i + 1; Text = $l }; continue }
        foreach ($m in [regex]::Matches($l, '`([^`]+)`')) { [pscustomobject]@{ Line = $i + 1; Text = $m.Groups[1].Value } }
    }
}

function Get-PackageNames([string]$Root) {
    @(Get-DocTree $Root | ForEach-Object { if ($_ -match '^packages/([^/]+)/') { $Matches[1] } } | Sort-Object -Unique)
}

# Katalog-Dateien: { Rel; Pkg; Lang; Keys = [ordered] key -> Text; Lines = key -> Zeile }
function Get-Catalogs([string]$Root, [string]$Lang = '') {
    foreach ($rel in (Get-DocTree $Root)) {
        if ($rel -notmatch '^packages/(?<p>[^/]+)/locales/(?<l>[^/]+)\.json$') { continue }
        $pkg = $Matches.p; $l = $Matches.l
        if ($Lang -and $l -ne $Lang) { continue }
        $keys = [ordered]@{}; $lines = @{}
        foreach ($p in (Read-DocText $Root $rel | ConvertFrom-Json).PSObject.Properties) {
            if (-not $p.Name.StartsWith('_')) { $keys[$p.Name] = [string]$p.Value }
        }
        $no = 0
        foreach ($line in (Read-DocLines $Root $rel)) { $no++; if ($line -match '^\s*[{,]?\s*"([^"]+)"\s*:') { $lines[$Matches[1]] = $no } }
        [pscustomobject]@{ Rel = $rel; Pkg = $pkg; Lang = $l; Keys = $keys; Lines = $lines }
    }
}

# --- Befehle -----------------------------------------------------------------------------------------------------
# case-Zweige ab Zeile $At (nur die oberste Ebene): { Labels; Body }
function Get-CaseArms([string[]]$Lines, [int]$At) {
    $depth = 0; $arm = $null
    for ($i = $At; $i -lt $Lines.Count; $i++) {
        $l = $Lines[$i] -replace '(^|\s)#.*$', ''
        if ($depth -eq 1 -and $l -match '^\s*\(?([\w"''*|.-]+)\)(.*)$') {
            if ($arm) { $arm }
            $arm = [pscustomobject]@{ Labels = @($Matches[1] -split '\|' | ForEach-Object { $_.Trim('"', "'") }); Body = $Matches[2] }
        } elseif ($arm) { $arm.Body += "`n$l" }
        $depth += [regex]::Matches($l, '(?<![\w-])case\s+\S.*?\sin(?=\s|$)').Count - [regex]::Matches($l, '(?<![\w-])esac(?![\w-])').Count
        if ($depth -le 0) { break }
    }
    if ($arm) { $arm }
}

# verb -> erlaubte Unterbefehle ($null = keiner geprueft), aus dem Verteiler gelesen.
function Get-CliVerbs([string]$Root) {
    $tplRel = 'provisioning/templates/lifeagents.tpl'
    $tpl = Read-DocLines $Root $tplRel
    $at = 0; while ($at -lt $tpl.Count -and $tpl[$at] -notmatch '^\s*case\s+"\$cmd"\s+in') { $at++ }
    if ($at -ge $tpl.Count) { throw "${tplRel}: Verteiler 'case `"`$cmd`" in' nicht gefunden." }
    $libs = @(Get-DocTree $Root | Where-Object { $_ -match '^provisioning/lib/[^/]+\.sh$' } | ForEach-Object { , (Read-DocLines $Root $_) })
    $verbs = @{}
    foreach ($arm in (Get-CaseArms $tpl $at)) {
        $subs = $null
        $call = [regex]::Match($arm.Body, '(?m)^\s*([a-z]\w*) "\$@"\s*$')
        if ($call.Success) {
            $fn = $call.Groups[1].Value
            foreach ($lib in $libs) {
                $s = 0; while ($s -lt $lib.Count -and $lib[$s] -notmatch "^$fn\(\)") { $s++ }
                for ($i = $s; $i -lt $lib.Count -and $lib[$i] -notmatch '^\}'; $i++) {
                    if ($lib[$i] -notmatch '(?<![\w-])case\s+"\$(verb|sub|target|\{1:-[^}]*\})"\s+in') { continue }
                    foreach ($a in (Get-CaseArms $lib $i)) {
                        foreach ($label in $a.Labels) { if ($label -match '^[a-z][a-z0-9-]*$' -or $label -eq '*') { $subs = @($subs) + $label } }
                    }
                }
            }
        }
        $words = @($subs | Where-Object { $_ -and $_ -ne '*' })
        # core neben einem Auffang-Zweig: das Ziel ist sonst ein Paket-Name (reconfigure).
        if ($words -contains 'core' -and @($subs) -contains '*') { $words += @(Get-PackageNames $Root) + 'help' }
        foreach ($label in $arm.Labels) { if ($label -match '^[a-z][a-z0-9-]*$') { $verbs[$label] = if ($words.Count) { $words } else { $null } } }
    }
    if ($verbs.Count -eq 0) { throw "${tplRel}: keine Befehle gelesen." }
    # Der Befehl auf dem Rechner (setup.sh schreibt ihn als Here-Dokument) hat eigene Verben vor dem Durchreichen.
    $setupRel = 'provisioning/setup.sh'
    if ((Get-DocTree $Root) -contains $setupRel) {
        $setup = Read-DocLines $Root $setupRel
        $i = 0; while ($i -lt $setup.Count -and $setup[$i] -notmatch '^\s*case\s+"\$\{1:-\}"\s+in') { $i++ }
        if ($i -lt $setup.Count) {
            foreach ($arm in (Get-CaseArms $setup $i)) { foreach ($label in $arm.Labels) { if ($label -match '^[a-z][a-z0-9-]*$') { $verbs[$label] = $null } } }
        }
    }
    return $verbs
}

function Get-CliVerbIssues([string]$Root) {
    $verbs = Get-CliVerbs $Root
    $rx = '(?:^\s*(?:\$\s+)?|[;&|]\s*|\bsudo\s+|\bexec(?:\s+-{1,2}[\w=-]+)*\s+[\w.-]+\s+)lifeagents[ \t]+(?<verb>[a-z][\w<>-]*)(?:[ \t]+(?<sub>[\w<>.-]+))?'
    foreach ($rel in (Get-DocCorpus $Root)) {
        foreach ($seg in (Get-CodeSegments (Read-DocLines $Root $rel))) {
            foreach ($m in [regex]::Matches($seg.Text, $rx)) {
                $v = $m.Groups['verb'].Value; $s = $m.Groups['sub'].Value
                if ($v -match '[<>]') { continue }
                if (-not $verbs.ContainsKey($v)) { "${rel}:$($seg.Line): 'lifeagents $v' gibt es nicht -- Befehle: provisioning/templates/lifeagents.tpl." }
                elseif ($verbs[$v] -and $s -cmatch '^[a-z][a-z-]*$' -and $verbs[$v] -cnotcontains $s) {
                    "${rel}:$($seg.Line): 'lifeagents $v $s' gibt es nicht -- erlaubt: $($verbs[$v] -join ', ')."
                }
            }
        }
    }
}

# --- Namen -------------------------------------------------------------------------------------------------------
$script:PsVerbs = 'Add|Assert|Build|Clear|Close|Compare|Complete|Confirm|Convert|ConvertFrom|ConvertTo|Copy|Disable|Enable|Exit|Expand|Export|Find|Format|Get|Import|Initialize|Install|Invoke|Join|Measure|Merge|Move|New|Open|Out|Pop|Protect|Publish|Push|Read|Receive|Register|Remove|Rename|Reset|Resolve|Restart|Restore|Save|Select|Send|Set|Show|Sort|Split|Start|Stop|Sync|Test|Uninstall|Update|Use|Wait|Watch|Where|Write'

function Get-RepoNames([string]$Root) {
    $set = { New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase) }
    $files = & $set; $ps = & $set; $fns = & $set
    foreach ($rel in (Get-DocTree $Root)) {
        $name = $rel.Substring($rel.LastIndexOf('/') + 1)
        [void]$files.Add($name); [void]$files.Add([System.IO.Path]::GetFileNameWithoutExtension($name))
        if ($rel -eq '.pre-commit-config.yaml') {
            foreach ($m in [regex]::Matches((Read-DocText $Root $rel), '(?m)^\s*- id:\s*([\w-]+)')) { [void]$files.Add($m.Groups[1].Value.Replace('-', '_')) }
        }
        if ($rel -match '\.(ps1|cmd)$') {
            foreach ($line in (Read-DocLines $Root $rel)) {
                if ($line -match '^\s*#') { continue }
                foreach ($m in [regex]::Matches($line, "(?<![\w`$-])(?:$($script:PsVerbs))-[A-Z]\w*")) { [void]$ps.Add($m.Value) }
            }
        }
        if ($rel -match '\.(sql|sh|js|ps1|tpl)$') {
            foreach ($m in [regex]::Matches((Read-DocText $Root $rel), '(?i:FUNCTION)\s+(?:IF NOT EXISTS\s+)?(?:[\w"]+\.)?"?(fn_\w+)|(?m)^\s*(fn_\w+)\s*\(\)')) {
                [void]$fns.Add($m.Groups[1].Value + $m.Groups[2].Value)
            }
        }
    }
    # Namen, die der Code selbst erzeugt oder als Text fuehrt (Skript, das ein Lauf erst schreibt; Container- oder Fallname).
    $made = & $set
    foreach ($rel in (Get-DocTree $Root)) {
        if ($rel -notmatch '^(scripts|provisioning|tests|\.github)/.+\.(ps1|sh|js|sql|ya?ml|tpl)$') { continue }
        foreach ($line in (Read-DocLines $Root $rel)) {
            if ($line -match '^\s*(#|//|--)' -or $line -notmatch '_lint|_test|\.sh') { continue }
            foreach ($m in [regex]::Matches($line, '["''/](\w+_(?:lint|test))(?![\w./-])|["''/>]([\w.-]+\.sh)\b')) { [void]$made.Add($m.Groups[1].Value + $m.Groups[2].Value) }
        }
    }
    return @{ files = $files; ps = $ps; fns = $fns; made = $made; commands = @{} }
}

# Tote Namen einer Zeile.
function Get-DeadNames([string]$Line, $Names) {
    if ($Line -cnotmatch '_lint|_test|\.sh|fn_|[a-z]-[A-Z]') { return }
    foreach ($m in [regex]::Matches($Line, '(?<![\w.$-])[a-z][a-z0-9]*(?:_[a-z0-9]+)*_(?:lint|test)(?![\w*<{-])')) {
        if (-not $Names.files.Contains($m.Value) -and -not $Names.fns.Contains($m.Value) -and -not $Names.made.Contains($m.Value)) { $m.Value }
    }
    foreach ($m in [regex]::Matches($Line, '(?<![\w$.{}<>*-])[A-Za-z0-9_][\w.-]*\.sh(?![\w])')) {
        # 'Stub-x.sh' ist ein deutsches Kompositum, gemeint ist x.sh.
        $name = $m.Value -creplace '^\p{Lu}\p{Ll}+-(?=[a-z])', ''
        if (-not $Names.files.Contains($name) -and -not $Names.made.Contains($m.Value) -and -not $Names.made.Contains($name)) { $m.Value }
    }
    foreach ($m in [regex]::Matches($Line, '(?<![\w$-])fn_[a-z0-9_]*[a-z0-9](?![\w*<{])')) {
        if (-not $Names.fns.Contains($m.Value) -and -not $Names.files.Contains($m.Value)) { $m.Value }
    }
    # Ausserhalb von Code nur Namen, deren Noun zwei Wortteile hat: "Start-App" ist ein deutsches Wort, kein Befehl.
    $spans = @([regex]::Matches($Line, '`[^`]+`'))
    foreach ($m in [regex]::Matches($Line, "(?<![\w`$-])(?:$($script:PsVerbs))-[A-Z]\w*(?![\w-])")) {
        $code = @($spans | Where-Object { $m.Index -gt $_.Index -and $m.Index -lt $_.Index + $_.Length }).Count -gt 0
        if (-not $code -and $m.Value -cnotmatch '-[A-Z][a-z0-9]+[A-Z]') { continue }
        if ($Names.ps.Contains($m.Value)) { continue }
        if (-not $Names.commands.ContainsKey($m.Value)) { $Names.commands[$m.Value] = [bool](Get-Command -Name $m.Value -ErrorAction Ignore) }
        if (-not $Names.commands[$m.Value]) { $m.Value }
    }
}

function Get-NameIssues([string]$Root) {
    $names = Get-RepoNames $Root
    $hint = 'gibt es im Repo nicht -- auf den heutigen Namen ziehen oder den Satz streichen.'
    foreach ($rel in (Get-DocCorpus $Root)) {
        $no = 0
        foreach ($line in (Read-DocLines $Root $rel)) {
            $no++
            if ($line -match 'lint-ignore') { continue }
            foreach ($n in @(Get-DeadNames $line $names)) { "${rel}:${no}: '$n' $hint" }
        }
    }
    $comment = @{ ps1 = '^\s*#'; sh = '^\s*#'; sql = '^\s*--'; js = '^\s*//' }
    foreach ($rel in (Get-DocTree $Root)) {
        if ($rel -notmatch '^(scripts|provisioning|packages|tests)/.+\.(ps1|sh|sql|js)$') { continue }
        $rx = $comment[$Matches[2]]
        # V__-Migrationen sind eingefroren; erzeugte und fremde Dateien pflegt niemand von Hand.
        if ($rel -match '/(vendor|node_modules|workflows)/[^/]+\.(json|js)$|/vendor/|/node_modules/|/V\d+__') { continue }
        $no = 0
        foreach ($line in (Read-DocLines $Root $rel)) {
            $no++
            if ($line -notmatch $rx -or $line -match 'lint-ignore') { continue }
            foreach ($n in @(Get-DeadNames $line $names)) { "${rel}:${no}: '$n' (Kommentar) $hint" }
        }
    }
}

# --- Textschluessel ----------------------------------------------------------------------------------------------
function Get-TextKeyIssues([string]$Root) {
    $known = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::Ordinal)
    $add = { param($k) $parts = $k.Split('.'); for ($i = 2; $i -le $parts.Count; $i++) { [void]$known.Add(($parts[0..($i - 1)] -join '.')) } }
    foreach ($c in @(Get-Catalogs $Root)) { foreach ($k in $c.Keys.Keys) { & $add $k } }
    foreach ($rel in (Get-DocTree $Root)) {
        if ($rel -match '^packages/([^/]+)/manifest\.json$') {
            $pkg = $Matches[1]
            $cfg = (Read-DocText $Root $rel | ConvertFrom-Json).config
            if ($cfg) {
                foreach ($s in @($cfg.PSObject.Properties | Where-Object { -not $_.Name.StartsWith('_') -and $_.Value -is [pscustomobject] })) {
                    foreach ($k in $s.Value.PSObject.Properties.Name) { & $add "$pkg.$($s.Name).$k" }
                }
            }
        } elseif ($rel -match '^packages/[^/]+/workflows/[^/-]+-(.+)\.json$') { & $add $Matches[1] }
    }
    $pkgs = (Get-PackageNames $Root | ForEach-Object { [regex]::Escape($_) }) -join '|'
    if (-not $pkgs) { return }
    # <schema>.<tabelle>.<spalte> ist kein Text-Schluessel.
    $tables = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($rel in (Get-DocTree $Root | Where-Object { $_ -match '\.sql$' })) {
        foreach ($m in [regex]::Matches((Read-DocText $Root $rel), '(?i)CREATE\s+(?:OR\s+REPLACE\s+)?(?:MATERIALIZED\s+)?(?:TABLE|VIEW)\s+(?:IF\s+NOT\s+EXISTS\s+)?(\w+\.\w+)')) { [void]$tables.Add($m.Groups[1].Value) }
    }
    foreach ($rel in (Get-DocCorpus $Root)) {
        $no = 0
        foreach ($line in (Read-DocLines $Root $rel)) {
            $no++
            if ($line -match 'lint-ignore') { continue }
            foreach ($m in [regex]::Matches($line, "``((?:$pkgs)(?:\.[a-z0-9_]+){2,})``")) {
                $k = $m.Groups[1].Value
                if ($k -match '\.(sql|json|ps1|md|js|sh|ya?ml)$' -or $known.Contains($k) -or $tables.Contains(($k.Split('.')[0..1] -join '.'))) { continue }
                "${rel}:${no}: Text-Schluessel '$k' gibt es nicht (Katalog, Einstellung, Workflow)."
            }
        }
    }
}

# --- Knopf-Namen -------------------------------------------------------------------------------------------------
function ConvertTo-ButtonName([string]$s) { ($s -replace '^[^\p{L}\p{N}{]+', '' -replace '[^\p{L}\p{N}}]+$', '') }

function Get-ButtonNameIssues([string]$Root) {
    $catalogs = @(Get-Catalogs $Root 'de')
    $exact = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::Ordinal)
    $patterns = @()
    foreach ($c in $catalogs) {
        foreach ($k in $c.Keys.Keys) {
            # Die Grenze steht im Kopf; Knoepfe heissen nicht alle btn_* (next, show_text, accept_*).
            $raw = $c.Keys[$k].Trim()
            if ($raw.Contains("`n") -or $raw -match '[.!?:]$' -or ($raw -split '\s+').Count -gt 6) { continue }
            $v = ConvertTo-ButtonName $raw
            if (($v -replace '\{\w+\}', '') -notmatch '\p{L}{2}') { continue }
            if ($v -match '\{\w+\}') { $patterns += '^' + ([regex]::Escape($v) -replace '\\\{\w+}', '.+') + '$' } else { [void]$exact.Add($v) }
        }
    }
    $press = '(?i)\b(Knopf\w*|Knöpfe\w*|(?:an|ge)?tipp(?:e|st|t|en)|antipp\w*|drück\w*)'
    $say = '(?i)\b(schreib\w*|sag(?:e|st|t)?|frag(?:e|st|t)?|schick\w*|nenn\w*|antworte\w*)\b'
    $check = {
        param($text, $where)
        foreach ($sentence in ($text -split '(?<=[.!?])\s+|\n')) {
            foreach ($q in [regex]::Matches($sentence, '„([^“”"„]{1,60})[“”"]')) {
                $before = $sentence.Substring(0, $q.Index)
                $p = @([regex]::Matches($before, $press)); $s = @([regex]::Matches($before, $say))
                $lastP = if ($p.Count) { $p[-1].Index } else { -1 }
                $lastS = if ($s.Count) { $s[-1].Index } else { -1 }
                if ($lastS -gt $lastP) { continue }
                if ($lastP -lt 0) {
                    $after = $sentence.Substring($q.Index + $q.Length)
                    if ($after.Substring(0, [Math]::Min(25, $after.Length)) -notmatch $press) { continue }
                }
                $quoted = $q.Groups[1].Value.Trim()
                # Ein ganzer Satz ist ein Beispiel zum Schreiben, ein reiner Platzhalter wird erst zur Laufzeit gefuellt.
                if ($quoted -match '[?!]$|^\{\w+\}$' -or ($quoted -split '\s+').Count -gt 6) { continue }
                $name = ConvertTo-ButtonName $quoted
                if (-not $name -or $exact.Contains($name) -or @($patterns | Where-Object { $name -cmatch $_ }).Count) { continue }
                # 'Zuerst: …' nennt nur den Anfang einer Beschriftung.
                if ($quoted.EndsWith([string][char]0x2026, [System.StringComparison]::Ordinal) -and @(@($exact) + @($patterns) | Where-Object { ($_ -replace '^\^|\\', '').StartsWith($name, [System.StringComparison]::Ordinal) }).Count) { continue }
                "${where}: Knopf '$($q.Groups[1].Value)' gibt es im Katalog nicht -- den heutigen Knopf-Namen nennen."
            }
        }
    }
    foreach ($c in $catalogs) {
        foreach ($k in $c.Keys.Keys) { if ($c.Keys[$k].Contains([char]0x201E)) { & $check $c.Keys[$k] "$($c.Rel):$($c.Lines[$k]) $k" } }
    }
    foreach ($rel in (Get-DocTree $Root | Where-Object { $_ -match '^docs/site/content/.+\.md$' })) {
        $no = 0
        foreach ($line in (Read-DocLines $Root $rel)) { $no++; if ($line -notmatch 'lint-ignore') { & $check $line "${rel}:$no" } }
    }
}

# --- Paragraf-Verweise -------------------------------------------------------------------------------------------
function Get-SectionRefIssues([string]$Root) {
    $tree = Get-DocTree $Root
    $heads = @{}
    $has = {
        param($rel, $n)
        if (-not $heads.ContainsKey($rel)) {
            $heads[$rel] = @(Read-DocLines $Root $rel | ForEach-Object { if ($_ -match '^#{1,6}\s+(?:§\s*)?(\d+(?:\.\d+)*)') { $Matches[1] } })
        }
        $heads[$rel] -contains $n
    }
    # Listen zaehlen Schritte: §3.1 = Abschnitt 3, Punkt 1. Der Abschnitt endet an der naechsten gleich hohen Ueberschrift.
    $item = {
        param($rel, $n)
        $parts = $n.Split('.'); if ($parts.Count -ne 2) { return $false }
        $level = 0
        foreach ($l in (Read-DocLines $Root $rel)) {
            if ($l -match '^(#{1,6})\s+(?:§\s*)?(\d+)?(\.\d)?') {
                if ($Matches[2] -eq $parts[0] -and -not $Matches[3]) { $level = $Matches[1].Length }
                elseif ($Matches[1].Length -le $level) { $level = 0 }
            } elseif ($level -and $l -match "^$($parts[1])\.\s") { return $true }
        }
        return $false
    }
    foreach ($rel in (Get-DocCorpus $Root)) {
        $no = 0
        foreach ($line in (Read-DocLines $Root $rel)) {
            $no++
            if ($line -match 'lint-ignore') { continue }
            foreach ($m in [regex]::Matches($line, '(?<!§)§(\d{1,2}(?:\.\d+)*)(?!\d)')) {
                $n = $m.Groups[1].Value
                $after = $line.Substring($m.Index + $m.Length)
                if ($after -cmatch '^[a-z]?\s+(Abs\b|Satz\b|[A-ZÄÖÜ]\w*(?:G|GB|VO|DV)\b)') { continue }   # Gesetz
                $before = $line.Substring(0, $m.Index)
                $f = @([regex]::Matches($before, '(?<file>[\w./-]*[\w-]\.md|package-contract|(?<![\w/.])/[a-z][a-z-]+(?![\w/.-]))'))
                $target = $null; $label = ''
                # Die Datei gilt nur, wenn zwischen ihr und dem Paragrafen nichts anderes steht.
                $gap = if ($f.Count) { $before.Substring($f[-1].Index + $f[-1].Length) } else { '' }
                if ($f.Count -and $gap -match '^[`\])\s]*(?:\([^()§]*\.md\)\s*)?(?:\*[^*]+\*\s*)?(?:(?:§\d+(?:\.\d+)*|Abschnitt|und|and|bzw\.|,|/|\+)\s*)*$') {
                    $label = $f[-1].Value
                    if ($label.StartsWith('/')) { $cand = ".claude/skills$label/SKILL.md" }
                    elseif ($label -eq 'package-contract') { $cand = 'docs/package-contract.md' }
                    elseif ($tree -contains $label) { $cand = $label }
                    else { $hits = @($tree | Where-Object { $_.EndsWith("/$label") }); $cand = if ($hits.Count -eq 1) { $hits[0] } else { '' } }
                    if ($cand -and ($tree -contains $cand)) { $target = $cand }
                }
                $where = if ($target) { $target } else { $rel }
                if ((& $has $where $n) -or (& $item $where $n)) { continue }
                if ($target) { "${rel}:${no}: §$n -- $target hat weder diese Ueberschrift noch diesen Listenpunkt." }
                else { "${rel}:${no}: §$n ohne Datei -- als ``docs/package-contract.md`` §$n bzw. ``/<skill>`` §$n schreiben." }
            }
        }
    }
}

# --- Laufzeit-Pfade ----------------------------------------------------------------------------------------------
function Get-RuntimePathIssues([string]$Root) {
    $hay = (Get-DocTree $Root | Where-Object { $_ -match '^provisioning/' -and $_ -notmatch '/vendor/|\.(png|ico|icns|jpg|woff2?|gz)$' } |
        ForEach-Object { Read-DocText $Root $_ }) -join "`n"
    $pkgs = (@(Get-PackageNames $Root | ForEach-Object { [regex]::Escape($_) }) + 'core') -join '|'
    $slot = '(?:\$\{?\w+\}?|\$\([^)]*\)|<[^>]*>|%s|[^\s"''/]+)'
    foreach ($rel in (Get-DocCorpus $Root)) {
        foreach ($seg in (Get-CodeSegments (Read-DocLines $Root $rel))) {
            foreach ($m in [regex]::Matches($seg.Text, '(?<![\w.}$~/-])/(?:etc/lifeagents|var|opt)(?:/(?:<[^>/\s]+>|[\w.*-])+)*')) {
                $path = ($m.Value -replace '/[^/]*\*.*$', '').TrimEnd('.', '/')
                if ($path -in '/var', '/opt', '') { continue }
                $toRx = { param($p) (($p -split '<[^>]*>' | ForEach-Object { [regex]::Escape($_) }) -join $slot) + $(if ($p.EndsWith('>')) { '' } else { '(?![\w-])' }) }
                # <paket>.env entsteht im Code aus einer Variablen.
                $generic = $path -replace "/(?:$pkgs)(\.\w+)$", '/<pkg>$1'
                if ($hay -cmatch (& $toRx $path) -or $hay -cmatch (& $toRx $generic)) { continue }
                # Ordner und Dateiname getrennt gesetzt (DIR=...; "$DIR/name", path.join(DIR, 'name')).
                $cut = $path.LastIndexOf('/')
                $dir = $path.Substring(0, $cut); $leaf = $path.Substring($cut + 1)
                if ($dir.Split('/').Count -ge 3 -and $hay.Contains($dir) -and $hay -cmatch ('[/''"]' + (& $toRx $leaf))) { continue }
                "${rel}:$($seg.Line): Pfad '$path' kommt unter provisioning/ nicht vor -- den echten Pfad nennen."
            }
        }
    }
}

# --- Gate-Stufen -------------------------------------------------------------------------------------------------
function Get-HookStages([string]$Root) {
    $default = @('pre-commit'); $hooks = @{}; $id = $null
    foreach ($l in (Read-DocLines $Root '.pre-commit-config.yaml')) {
        if ($l -match '^default_stages:\s*\[(.*)\]') { $default = @($Matches[1] -split ',' | ForEach-Object { $_.Trim() }); continue }
        if ($l -match '^\s*- id:\s*([\w-]+)') { $id = $Matches[1]; if (-not $hooks.ContainsKey($id)) { $hooks[$id] = @() }; continue }
        if ($id -and $l -match '^\s+stages:\s*\[(.*)\]') { $hooks[$id] += @($Matches[1] -split ',' | ForEach-Object { $_.Trim() }) }
    }
    foreach ($k in @($hooks.Keys)) { if ($hooks[$k].Count -eq 0) { $hooks[$k] = $default } }
    if ($hooks.Count -eq 0) { throw '.pre-commit-config.yaml: keine Hooks gelesen.' }
    return $hooks
}

function Get-HookStageIssues([string]$Root) {
    $hooks = Get-HookStages $Root
    $claim = '(?i)(?:(?:stage|stufe)\s*[:=]?\s*`?(?<s>manual|pre-commit|pre-push|commit|push)\b|\b(?<s>manual|pre-commit|pre-push|commit|push)[ -](?:stage|stufe)\b|\((?<s>manual|pre-push|pre-commit)[),:;]|\b(?:läuft|laeuft|runs)\s+(?:at\s+)?(?<s>pre-push|pre-commit|manual)\b)'
    foreach ($rel in (Get-DocCorpus $Root)) {
        $no = 0
        foreach ($line in (Read-DocLines $Root $rel)) {
            $no++
            if ($line -match 'lint-ignore') { continue }
            $named = @(foreach ($m in [regex]::Matches($line, '`([\w-]+)(?:\.ps1)?`')) {
                    $id = @($m.Groups[1].Value, $m.Groups[1].Value.Replace('_', '-')) | Where-Object { $hooks.ContainsKey($_) } | Select-Object -First 1
                    if ($id) { [pscustomobject]@{ Id = $id; End = $m.Index + $m.Length } }
                })
            if (-not $named.Count) { continue }
            foreach ($c in [regex]::Matches($line, $claim)) {
                $hook = $named | Where-Object { $_.End -le $c.Index -and $c.Index - $_.End -le 40 } | Select-Object -Last 1
                if (-not $hook) { continue }
                # Semikolon, schliessende Klammer, Satzpunkt oder 'bzw.' dazwischen: die Aussage meint etwas anderes als diesen Haken.
                if ($c.Index -gt $hook.End -and $line.Substring($hook.End, $c.Index - $hook.End) -match '[;)]|\.\s|\bbzw\b') { continue }
                $stage = $c.Groups['s'].Value.ToLowerInvariant() -replace '^(commit|push)$', 'pre-$1'
                if ($hooks[$hook.Id] -notcontains $stage) {
                    "${rel}:${no}: '$($hook.Id)' laeuft laut .pre-commit-config.yaml in $($hooks[$hook.Id] -join ', '), nicht in $stage."
                }
            }
        }
    }
}

# --- Offenes -----------------------------------------------------------------------------------------------------
function Get-OpenItemIssues([string]$Root) {
    foreach ($rel in (Get-DocCorpus $Root)) {
        $no = 0
        foreach ($line in (Read-DocLines $Root $rel)) {
            $no++
            if ($line -cmatch '(?<![\w„"`])Offen(\*\*)?:' -and $line -notmatch 'lint-ignore') {
                "${rel}:${no}: 'Offen:' in der Doku -- Offenes gehoert ins Backlog, die Doku beschreibt den Stand."
            }
        }
    }
}

# --- Hand-Listen -------------------------------------------------------------------------------------------------
# Je Liste: Absatz mit Lead, Ausschnitt From..To, Eintraege darin; Source liefert die Soll-Menge. Ein Ausschnitt ohne
# Eintraege ist in Ordnung (die Liste wurde durch einen Verweis ersetzt).
$script:DocListChecks = @(
    @{ What = 'Loeschliste'; Doc = 'docs/reference/core.md'; Lead = '**Uninstall'; From = 'Finalizer-Reihenfolge'; To = 'Paket-Tabellen'
        Item = '`(?:\w+\.)?([a-z_]{3,})`'
        Source = { param($r) [regex]::Matches((Read-DocText $r 'packages/core/db/migrations/R__fn_pkg_purge_data.sql'), 'DELETE FROM (?:\w+\.)?(\w+)') | ForEach-Object { $_.Groups[1].Value } } }
    @{ What = 'Callback-Praefixe'; Doc = 'docs/reference/core.md'; Lead = '**Geschwister-Registries'; From = 'Konsumenten:'; To = 'Tests '
        Item = '`([a-z]+):`'
        Source = { param($r)
            foreach ($f in (Get-DocTree $r | Where-Object { $_ -match '^packages/[^/]+/manifest\.json$' })) {
                $h = (Read-DocText $r $f | ConvertFrom-Json).callback_handlers
                if ($h) { $h.PSObject.Properties.Name | Where-Object { -not $_.StartsWith('_') } }
            } } }
)

function Get-ListIssues([string]$Root) {
    foreach ($c in $script:DocListChecks) {
        $no = 0; $at = 0; $para = $null
        if (Test-Path -LiteralPath (Join-Path $Root $c.Doc)) {
            foreach ($line in (Read-DocLines $Root $c.Doc)) { $no++; if ($line.Contains($c.Lead) -and $line.Contains($c.From)) { $para = $line; $at = $no; break } }
        }
        if (-not $para) { "$($c.Doc): $($c.What) nicht gefunden (Lead '$($c.Lead)', '$($c.From)') -- Pruefung an die neue Stelle ziehen."; continue }
        $part = $para.Substring($para.IndexOf($c.From) + $c.From.Length)
        $end = $part.IndexOf($c.To); if ($end -ge 0) { $part = $part.Substring(0, $end) }
        $is = @([regex]::Matches($part, $c.Item) | ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique)
        if (-not $is.Count) { continue }
        $should = @(& $c.Source $Root | Sort-Object -Unique)
        if (-not $should.Count) { "$($c.Doc):${at}: $($c.What) -- Quelle liefert nichts (Extraktion tot)."; continue }
        foreach ($x in $should) { if ($is -cnotcontains $x) { "$($c.Doc):${at}: $($c.What) ohne '$x' -- ergaenzen oder die Liste durch einen Verweis auf die Quelle ersetzen." } }
        foreach ($x in $is) { if ($should -cnotcontains $x) { "$($c.Doc):${at}: $($c.What) nennt '$x', die Quelle nicht." } }
    }
}

# --- Doppelte Saetze ---------------------------------------------------------------------------------------------
# Absaetze und Listenpunkte ohne Frontmatter, Code-Bloecke, Ueberschriften und Tabellen: { Line; Text }
function Get-ProseBlocks([string[]]$Lines) {
    $fence = $false; $front = $Lines.Count -gt 0 -and $Lines[0] -eq '---'; $block = $null
    for ($i = 0; $i -lt $Lines.Count; $i++) {
        $l = $Lines[$i]
        if ($front) { if ($i -gt 0 -and $l -eq '---') { $front = $false }; continue }
        $isFence = $l -match '^\s*(```|~~~)'
        if ($isFence) { $fence = -not $fence }
        if ($isFence -or $fence -or $l -match '^\s*($|#|\||<!--)|lint-ignore') { if ($block) { $block; $block = $null }; continue }
        if (-not $block -or $l -match '^\s*([-*+]|\d+\.)\s') {
            if ($block) { $block }
            $block = [pscustomobject]@{ Line = $i + 1; Text = ($l -replace '^\s*([-*+]|\d+\.|>)\s+', '') }
        } else { $block.Text += ' ' + $l.Trim() }
    }
    if ($block) { $block }
}

function Get-DuplicateSentenceIssues([string]$Root) {
    $first = @{}
    foreach ($rel in (Get-DocCorpus $Root)) {
        foreach ($b in (Get-ProseBlocks (Read-DocLines $Root $rel))) {
            foreach ($s in ($b.Text -split '(?<=[.!?])\s+')) {
                $norm = (($s -replace '[*_`]', '') -replace '\s+', ' ').Trim().ToLowerInvariant()
                if ($norm.Split(' ').Count -lt 12) { continue }
                if (-not $first.ContainsKey($norm)) { $first[$norm] = @{ File = $rel; Line = $b.Line; Done = $false } }
                elseif ($first[$norm].File -ne $rel -and -not $first[$norm].Done) {
                    $first[$norm].Done = $true
                    "${rel}:$($b.Line): derselbe Satz steht in $($first[$norm].File):$($first[$norm].Line) -- ein Fakt, eine Adresse; hier verweisen. [$($s.Substring(0, [Math]::Min(60, $s.Length)))...]"
                }
            }
        }
    }
}

# --- JSON-Kommentare ---------------------------------------------------------------------------------------------
function Get-JsonCommentIssues([string]$Root) {
    # Gleiche Texte nur einmal pruefen: comment_lint wird mit der Zeilenzahl je Datei ueberproportional langsam.
    $at = New-Object 'System.Collections.Generic.Dictionary[string,System.Collections.Generic.List[string]]' ([System.StringComparer]::Ordinal)
    $texts = New-Object System.Collections.Generic.List[string]
    foreach ($rel in (Get-DocTree $Root)) {
        if ($rel -notmatch '\.json$' -or $rel -match '/(workflows|vendor|node_modules)/|package-lock\.json$') { continue }
        if (-not (Read-DocText $Root $rel).Contains('"_comment')) { continue }
        $no = 0; $list = $false
        foreach ($line in (Read-DocLines $Root $rel)) {
            $no++
            $hit = $line -match '"_comment\w*"\s*:\s*(.*)$'
            if ($hit) { $value = $Matches[1]; $list = $value.TrimStart().StartsWith('[') } elseif ($list) { $value = $line } else { continue }
            if ($list -and $value.Contains(']') -and $value -notmatch '"[^"]*\][^"]*"') { $list = $false }
            foreach ($m in [regex]::Matches($value, '"((?:[^"\\]|\\.)*)"')) {
                $text = $m.Groups[1].Value -replace '\\[nrt]', ' '
                if (-not $at.ContainsKey($text)) { $at[$text] = New-Object System.Collections.Generic.List[string]; $texts.Add($text) }
                $at[$text].Add("${rel}:$no")
            }
        }
    }
    if (-not $texts.Count) { return }
    $size = 250
    $dir = Join-Path ([System.IO.Path]::GetTempPath()) ('dl_json_' + [guid]::NewGuid().ToString('N').Substring(0, 10))
    try {
        [void](New-Item -ItemType Directory -Path $dir)
        $parts = for ($i = 0; $i * $size -lt $texts.Count; $i++) {
            $part = Join-Path $dir "$i.js"
            $chunk = $texts.GetRange($i * $size, [Math]::Min($size, $texts.Count - $i * $size))
            [System.IO.File]::WriteAllLines($part, [string[]]@($chunk | ForEach-Object { "// $_" }), $script:DocU8)
            $part
        }
        $out = & pwsh -NoProfile -File (Join-Path $PSScriptRoot '..\comment_lint.ps1') -Files (@($parts) -join ',') -Json
        if ($LASTEXITCODE -ne 0) { throw "comment_lint ist an den JSON-Kommentaren gescheitert (Exit $LASTEXITCODE)." }
        $hits = foreach ($f in @(($out | Select-Object -Last 1) | ConvertFrom-Json)) {
            if ($f.Rule -ne 'verlauf') { continue }
            $at[$texts[[int][System.IO.Path]::GetFileNameWithoutExtension($f.File) * $size + $f.Line - 1]]
        }
        foreach ($where in @($hits | Sort-Object -Unique)) { "${where}: _comment erzaehlt Herkunft oder Verlauf -- das steht in git; nur sagen, was gilt." }
    } finally { Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue }
}

# --- Katalog -----------------------------------------------------------------------------------------------------
function Get-DuplicateTextIssues([string]$Root) {
    foreach ($c in @(Get-Catalogs $Root 'de')) {
        $first = New-Object 'System.Collections.Generic.Dictionary[string,string]' ([System.StringComparer]::Ordinal)
        foreach ($k in $c.Keys.Keys) {
            $v = $c.Keys[$k].Trim()
            if ($k.EndsWith('.fallback') -or ($v -split '\s+').Count -lt 4) { continue }
            if ($first.ContainsKey($v)) { "$($c.Rel):$($c.Lines[$k]): $k hat denselben Text wie $($first[$v]) -- einen Schluessel nehmen und die Aufrufer umstellen." }
            else { $first[$v] = $k }
        }
    }
}

function Get-ColorWordIssues([string]$Root) {
    $words = @{
        de = '(?i)(?<!\p{L})(rot|rote[rnms]?|grün(e[rnms]?)?|gelb(e[rnms]?)?|blau(e[rnms]?)?|orange[rnms])(?!\p{L})'
        en = '(?i)(?<!\p{L})(red|green|yellow|blue)(?!\p{L})'
        ko = '(빨간|초록|노란|파란)'
    }
    foreach ($c in @(Get-Catalogs $Root)) {
        if (-not $words.ContainsKey($c.Lang)) { continue }
        foreach ($k in $c.Keys.Keys) {
            $m = [regex]::Match($c.Keys[$k], $words[$c.Lang])
            if ($m.Success) { "$($c.Rel):$($c.Lines[$k]): $k nennt die Farbe '$($m.Value)' -- Farben sehen nicht alle gleich; das Zeichen oder Wort nennen." }
        }
    }
}

function Get-GlossaryIssues([string]$Root) {
    $rel = 'config/glossary.json'
    if (-not (Test-Path -LiteralPath (Join-Path $Root $rel))) { return "${rel}: Begriffsliste fehlt." }
    $terms = @((Read-DocText $Root $rel | ConvertFrom-Json).terms)
    if (-not $terms.Count) { return "${rel}: Begriffsliste ist leer." }
    foreach ($t in $terms) {
        $rx = '(?i)(?<!\p{L})(' + (($t.not | ForEach-Object { [regex]::Escape($_) }) -join '|') + ')(?!\p{L})'
        $say = "steht fuer dasselbe Ding wie '$($t.use)' (config/glossary.json) -- so schreiben."
        foreach ($c in @(Get-Catalogs $Root $t.lang)) {
            foreach ($k in $c.Keys.Keys) {
                $m = [regex]::Match($c.Keys[$k], $rx)
                if ($m.Success) { "$($c.Rel):$($c.Lines[$k]): $k '$($m.Value)' $say" }
            }
        }
        if ($t.lang -ne 'de') { continue }   # die Site ist deutsch
        foreach ($page in (Get-DocTree $Root | Where-Object { $_ -match '^docs/site/content/.+\.md$' })) {
            $no = 0
            foreach ($line in (Read-DocLines $Root $page)) {
                $no++
                $m = [regex]::Match($line, $rx)
                if ($m.Success -and $line -notmatch 'lint-ignore') { "${page}:${no}: '$($m.Value)' $say" }
            }
        }
    }
}

# --- Sammel-Aufrufe ----------------------------------------------------------------------------------------------
function Get-DocFactIssues([string]$Root) {
    foreach ($r in 'CliVerb', 'Name', 'TextKey', 'ButtonName', 'SectionRef', 'RuntimePath', 'HookStage', 'OpenItem', 'List', 'DuplicateSentence', 'JsonComment') {
        & "Get-${r}Issues" $Root
    }
}
function Get-LocaleFactIssues([string]$Root) {
    foreach ($r in 'DuplicateText', 'ColorWord', 'Glossary') { & "Get-${r}Issues" $Root }
}
