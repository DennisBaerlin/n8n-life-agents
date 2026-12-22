#Requires -Version 7.6
# rule_changes_test.ps1 -- prueft den Check "rule-changes" (scripts/lib/rule_changes.ps1, .github/workflows/rules.yml): Einordnung Zone /
# Wissen / keins, geaenderte Zeilen je Datei aus git diff -U0 (Loeschung, Zeile mit "--" am Anfang, binaer), Titel und Ergebnis,
# Kuerzung; Abruf des Kopfes (Kennung zuerst, Rueckfall refs/pull, zwei Durchgaenge, Meldung); Invoke-RuleCheck in einem Wegwerf-Repo mit erfundener Anfrage (PATCH auf den eigenen Check-Run ersetzt, Job-Zusammenfassung
# in eine Datei, Annotation und Log ohne fremde Workflow-Befehle); Lauf nur von main; dazu, dass rules.yml (pull_request_target) keinen Code der Anfrage ausfuehrt. Kein Netz, kein Docker.
# Usage: .\scripts\dev\rule_changes_test.ps1   Exit-Code = Anzahl roter Faelle.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$Root = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
. (Join-Path $Root 'scripts/lib/rule_changes.ps1')
. (Join-Path $Root 'scripts/lib/git_sandbox.ps1')
$script:failed = 0
function Check([string]$Name, [bool]$Ok, $Detail) {
    if ($Ok) { Write-Host "[PASS] $Name" } else { Write-Host "[FAIL] $Name" -ForegroundColor Red; if ($Detail) { Write-Host ($Detail | Out-String) }; $script:failed++ }
}
$u8 = [System.Text.UTF8Encoding]::new($false)
$def = Get-ProcessDef

# --- Einordnung (echte Ablauf-Datei) ------------------------------------------------------------------------------------
foreach ($c in @(
        @{ p = 'CLAUDE.md'; w = 'zone' }, @{ p = '.github/workflows/ci.yml'; w = 'zone' }, @{ p = 'config/process.json'; w = 'zone' },
        @{ p = 'scripts/lib/rule_changes.ps1'; w = 'zone' }, @{ p = 'scripts/CLAUDE.md'; w = 'zone' },
        @{ p = 'docs/reference/scripts.md'; w = 'knowledge' }, @{ p = 'docs/reference/ui.md'; w = 'zone' },
        # Ein einzeln genannter Waechter-Test ist Zone, jeder andere Test bleibt frei.
        @{ p = 'scripts/dev/rule_changes_test.ps1'; w = 'zone' }, @{ p = 'scripts/dev/account_label_lint_test.ps1'; w = $null },
        @{ p = 'README.md'; w = $null }, @{ p = 'packages/core/db/x.sql'; w = $null },  # lint-ignore: erfundener Pfad
        @{ p = 'CLAUDE.md.'; w = 'zone' },
        # Gleiche Sichtbarkeit fuer Ablauf-Datei, Skills und sessions.md; Grenz-Dateien (limit_files) als eigene Klasse.
        @{ p = '.claude/skills/sprint-lead/SKILL.md'; w = 'zone' }, @{ p = 'docs/reference/sessions.md'; w = 'zone' },
        @{ p = 'scripts/build/size_budget.json'; w = 'limit' }, @{ p = 'scripts/build/x_allowlist.json'; w = 'limit' },  # lint-ignore: erfundener Pfad
        @{ p = 'tests/util/y_allowlist.json'; w = 'limit' })) {  # lint-ignore: erfundener Pfad
    $got = Get-RuleChangeClass $c.p $def
    Check "klasse '$($c.p)' = $(if ($c.w) { $c.w } else { 'keine' })" ($got -eq $c.w) $got
}
# Die Unter-CLAUDE.md sind Zone, bis ihr backlog-Ausloeser in config/process.json erfuellt ist; ohne den Eintrag waeren sie Wissen.
$copy = Get-ProcessDef; $copy.protected_zone.include = @($copy.protected_zone.include | Where-Object { $_.path -ne '*/**/CLAUDE.md' })
Check 'unter_claude_md_ohne_uebergang_wissen' ((Get-RuleChangeClass 'scripts/CLAUDE.md' $copy) -eq 'knowledge') $null

# --- Zeilen aus dem Diff ------------------------------------------------------------------------------------------------
$diff = @(
    'diff --git a/CLAUDE.md b/CLAUDE.md', 'index 1111111..2222222 100644', '--- a/CLAUDE.md', '+++ b/CLAUDE.md', '@@ -3 +3 @@',
    '-alte Regel', '+neue Regel',
    'diff --git a/.claude/rules/sql.md b/.claude/rules/sql.md', 'deleted file mode 100644', 'index 3333333..0000000', '--- a/.claude/rules/sql.md', '+++ /dev/null', '@@ -1,2 +0,0 @@',
    '--- Kommentar in SQL', '-zweite Zeile',
    'diff --git a/docs/reference/scripts.md b/docs/reference/scripts.md', 'index 4444444..5555555 100644', '--- a/docs/reference/scripts.md', '+++ b/docs/reference/scripts.md', '@@ -9,0 +10 @@',
    '+Wissen dazu', '\ No newline at end of file',
    'diff --git a/.claude/hooks/x.bin b/.claude/hooks/x.bin', 'new file mode 100644', 'index 0000000..6666666', 'Binary files /dev/null and b/.claude/hooks/x.bin differ',
    'diff --git a/README.md b/README.md', '--- a/README.md', '+++ b/README.md', '@@ -1 +1 @@', '-a', '+b')
$parsed = ConvertFrom-RuleDiff $diff
Check 'diff_zeilen_je_datei' (($parsed['CLAUDE.md'] -join '|') -eq '-alte Regel|+neue Regel') $parsed['CLAUDE.md']
Check 'diff_loeschung_unter_altem_pfad_mit_strich_zeile' (($parsed['.claude/rules/sql.md'] -join '|') -eq '--- Kommentar in SQL|-zweite Zeile') $parsed['.claude/rules/sql.md']
Check 'diff_ohne_kein_zeilenende_hinweis' (($parsed['docs/reference/scripts.md'] -join '|') -eq '+Wissen dazu') $parsed['docs/reference/scripts.md']
Check 'diff_binaer_ohne_zeilen' ($parsed.Contains('.claude/hooks/x.bin') -and $parsed['.claude/hooks/x.bin'].Count -eq 0) $null

$files = @('CLAUDE.md', '.claude/rules/sql.md', 'docs/reference/scripts.md', '.claude/hooks/x.bin', 'README.md')
$r = Get-RuleChangeReport $files $diff $def
# Ein Job kennt kein neutral: auch mit Regel-Dateien success, die Aussage traegt der Titel.
Check 'report_zone_success_with_title' ($r.Conclusion -eq 'success' -and $r.Title -eq 'changes rules: 3 files') $r
Check 'bericht_zone_und_wissen_getrennt' (($r.Zone -join ',') -eq '.claude/hooks/x.bin,.claude/rules/sql.md,CLAUDE.md' -and ($r.Knowledge -join ',') -eq 'docs/reference/scripts.md') $r
Check 'bericht_text_mit_zeilen' ($r.Text -match '## Protected zone \(3\)' -and $r.Text -match '## Knowledge \(1\)' -and $r.Text -match '\+neue Regel' -and $r.Text -match '\+Wissen dazu' -and $r.Text -notmatch 'README') $r.Text
Check 'bericht_binaer_benannt' ($r.Text -match 'x\.bin</code>\s*\n_no text line') $r.Text
Check 'bericht_summary_nennt_herkunft' ($r.Summary -match 'from main' -and $r.Summary -match 'no code') $r.Summary
$r = Get-RuleChangeReport @('CLAUDE.md') $diff $def
Check 'bericht_eine_datei_einzahl' ($r.Title -eq 'changes rules: 1 file') $r.Title
$r = Get-RuleChangeReport @('README.md', 'docs/reference/scripts.md') $diff $def
Check 'bericht_nur_wissen_success' ($r.Conclusion -eq 'success' -and $r.Title -eq 'no rule file' -and $r.Text -match '## Knowledge \(1\)') $r
$r = Get-RuleChangeReport @('README.md') $diff $def
Check 'bericht_leer_success' ($r.Conclusion -eq 'success' -and $r.Title -eq 'no rule file' -and -not $r.Text) $r
$r = Get-RuleChangeReport @() @() $def
Check 'bericht_ohne_dateien_success' ($r.Conclusion -eq 'success' -and -not $r.Zone.Count) $r
# Grenz-Dateien: angehobene Decke und neuer Ausnahme-Eintrag stehen im eigenen Abschnitt und zaehlen im Titel mit.
$limDiff = @{ 'scripts/build/size_budget.json' = [string[]]@('-    "x.ps1": 900', '+    "x.ps1": 970'); 'scripts/build/x_allowlist.json' = [string[]]@('+  "neu": "Grund"'); 'CLAUDE.md' = [string[]]@('+Regel') }  # lint-ignore: erfundener Pfad
$r = Get-RuleChangeReport @('scripts/build/x_allowlist.json', 'scripts/build/size_budget.json', 'README.md') $limDiff $def  # lint-ignore: erfundener Pfad
Check 'grenzen_im_titel_und_abschnitt' ($r.Title -eq 'changes rules: 2 files' -and ($r.Limit -join ',') -eq 'scripts/build/size_budget.json,scripts/build/x_allowlist.json' -and $r.Text -match '## Limits \(size ceilings, exception lists\) \(2\)' -and $r.Text -match '\+    "x\.ps1": 970' -and $r.Text -notmatch 'Protected zone') $r  # lint-ignore: erfundener Pfad
Check 'grenzen_in_summary' ($r.Summary -match 'Protected zone: 0 file\(s\)\. Limits: 2 file\(s\)\. Knowledge: 0 file\(s\)\.') $r.Summary
$r = Get-RuleChangeReport @('scripts/build/size_budget.json', 'CLAUDE.md', 'docs/reference/scripts.md') $limDiff $def
Check 'grenzen_zwischen_zone_und_wissen' ($r.Title -eq 'changes rules: 2 files' -and $r.Text.IndexOf('## Protected zone') -lt $r.Text.IndexOf('## Limits') -and $r.Text.IndexOf('## Limits') -lt $r.Text.IndexOf('## Knowledge')) $r.Text
$long = @('diff --git a/CLAUDE.md b/CLAUDE.md', '--- a/CLAUDE.md', '+++ b/CLAUDE.md', '@@ -1,0 +1,50 @@') + @(1..50 | ForEach-Object { "+Zeile $_" })
$r = Get-RuleChangeReport @('CLAUDE.md') $long $def -MaxLines 5
Check 'bericht_kuerzt_je_datei' ($r.Text -match '\+Zeile 5\b' -and $r.Text -notmatch '\+Zeile 6\b' -and $r.Text -match '45 more lines') $r.Text
$r = Get-RuleChangeReport @('CLAUDE.md') $long $def -MaxChars 100
Check 'bericht_kuerzt_gesamt' ($r.Text.Length -lt 200 -and $r.Text -match 'shortened') $r.Text.Length
# Der Schnitt faellt in den diff-Block: Er wird geschlossen, der Hinweis steht danach, keine halbe Zeile.
Check 'cut_closes_diff_fence' ((@($r.Text -split "`n" | Where-Object { $_ -ceq '```' -or $_ -ceq '```diff' }).Count % 2) -eq 0 -and
    $r.Text -match '(?m)^\+Zeile \d+\n```\n\n_List shortened') $r.Text
# Ein \ im Namen ist unter Linux Teil des Namens: Die Zeilen haengen am woertlichen Namen.
$bs = [ordered]@{ '.claude/rules/a\b.md' = @('+Regel mit Backslash') }
$r = Get-RuleChangeReport @('.claude/rules/a\b.md') $bs $def
Check 'backslash_name_keeps_its_lines' ($r.Zone -ccontains '.claude/rules/a\b.md' -and $r.Text -match '\+Regel mit Backslash') $r.Text
# Markdown-Zeichen, Richtungswechsel und Umlaut: nichts davon wirkt im Markdown, Steuerzeichen sichtbar.
Check 'shown_name_has_no_markdown' ((ConvertTo-RuleShownName "a_b*[c](d)~e$([char]0x202E)$([char]0xE4)\x") -ceq 'a&#x5F;b&#x2A;&#x5B;c&#x5D;&#x28;d&#x29;&#x7E;e&#92;u&#x7B;202E&#x7D;&#xE4;&#92;&#92;x') $null
# Unsichtbares (geschuetztes Leerzeichen) und ein Name, der den Text \u{000A} woertlich traegt, sehen nicht wie andere Namen aus.
$nb = ConvertTo-RuleShownName "CLAUDE.md$([char]0xA0)"
Check 'shown_names_stay_distinct' ($nb -ceq 'CLAUDE.md&#92;u&#x7B;00A0&#x7D;' -and
    [System.Net.WebUtility]::HtmlDecode((ConvertTo-RuleShownName 'x\u{000A}')) -cne [System.Net.WebUtility]::HtmlDecode((ConvertTo-RuleShownName "x`n"))) $nb
# Regel-Zeile: Unsichtbares (Null-Breite, Hangul-Fueller) sichtbar; Tabulator, Backslash im Regex und Emoji-Darstellung bleiben; ein
# woertliches \u{ wird \\u{ und sieht nicht wie eine Markierung aus; eine sehr lange Zeile wird mit Vermerk gekuerzt.
$sl = ConvertTo-RuleShownLine "+a\d`tc$([char]0x200B)d$([char]0x3164) $([char]0x26A0)$([char]0xFE0F) \u{1}"
$lng = ConvertTo-RuleShownLine ('+' + ('x' * 30)) -Max 10
Check 'shown_line_marks_hidden' ($sl -ceq "+a\d`tc\u{200B}d\u{3164} $([char]0x26A0)$([char]0xFE0F) \\u{1}" -and
    (ConvertTo-RuleShownLine '+^\d+\.ps1$') -ceq '+^\d+\.ps1$' -and $lng -ceq ('+' + ('x' * 9) + ' ... (21 more characters)')) @($sl, $lng)
# Eindeutig: \ vor Null-Breite und der Text \u{200B} sehen verschieden aus; FE0F ohne Symbol davor und in Namen sichtbar; der Schnitt
# teilt kein Emoji (sonst U+FFFD).
$emo = [char]::ConvertFromUtf32(0x1F600)
$bz = ConvertTo-RuleShownLine "+a\$([char]0x200B)"
$cutEmo = ConvertTo-RuleShownLine (('x' * 9) + $emo) -Max 10
$bz2 = ConvertTo-RuleShownLine "+a\\$([char]0x200B)"
Check 'shown_line_stays_unambiguous' ($bz -ceq '+a\\\u{200B}' -and (ConvertTo-RuleShownLine '+a\u{200B}') -ceq '+a\\u{200B}' -and
    $bz2 -ceq '+a\\\\\u{200B}' -and (ConvertTo-RuleShownLine '+a\\u{200B}') -ceq '+a\\\\u{200B}' -and
    (ConvertTo-RuleShownLine "+a$([char]0xFE0F)") -ceq '+a\u{FE0F}' -and (ConvertTo-RuleShownName "a$([char]0xFE0F)") -ceq 'a&#92;u&#x7B;FE0F&#x7D;' -and
    $cutEmo -ceq (('x' * 9) + ' ... (1 more character)') -and (ConvertTo-RuleShownLine '+a\x{80}') -ceq '+a\\x{80}' -and
    (ConvertTo-RuleShownLine "+a$([char]0xFFFD)") -ceq "+a$([char]0xFFFD)") @($bz, $bz2, $cutEmo)
# Bytes eines Diffs (Latin-1 hier = Bytes): Kopfzeilen und "\ No newline" fallen weg, Zeilen enden nur an \n, gueltiges UTF-8 normal,
# jedes ungueltige Byte einzeln als \x{XX}.
$l1 = [System.Text.Encoding]::Latin1
$dec = Get-RuleDiffLines ($l1.GetBytes("--- a/x`n+++ b/x`n@@ -1 +1,2 @@`n-old`n+a$([char]0xFF)$([char]0xE2)$([char]0x82)`n+$([char]0xC3)$([char]0xA4)`r`n\ No newline at end of file`n")) 30 @{ Chars = 60000 }
Check 'diff_bytes_mark_each_invalid_byte' ($dec.Count -eq 3 -and $dec[0] -ceq '-old' -and (ConvertTo-RuleShownLine $dec[1]) -ceq '+a\x{FF}\x{E2}\x{82}' -and
    (ConvertTo-RuleShownLine $dec[2]) -ceq "+$([char]0xE4)\u{000D}" -and (Get-RuleDiffLines ($l1.GetBytes("@@ -1 +1 @@`n+x`n"))  30 @{ Chars = 9 }).Count -eq 1 -and
    (Get-RuleDiffLines ($l1.GetBytes("new file mode 100644`n")) 30 @{ Chars = 9 }).Count -eq 0) @($dec | ForEach-Object { ConvertTo-RuleShownLine $_ })
# Datei wird Link (git: zwei Abschnitte desselben Pfads): beide Zeilen, keine Kopfzeilen des zweiten; leere Ausgabe ohne Zeilen.
$two = Get-RuleDiffLines ($l1.GetBytes("diff --git a/x b/x`ndeleted file mode 100644`n--- a/x`n+++ /dev/null`n@@ -1 +0,0 @@`n-gone`ndiff --git a/x b/x`nnew file mode 120000`n--- /dev/null`n+++ b/x`n@@ -0,0 +1 @@`n+target`n")) 30 @{ Chars = 60000 }
Check 'typechange_keeps_both_sections' ($two.Count -eq 2 -and $two[0] -ceq '-gone' -and $two[1] -ceq '+target' -and
    (Get-RuleDiffLines ([byte[]]@()) 30 @{ Chars = 9 }).Count -eq 0) ($two -join ' | ')
# Namensliste: gueltige und ungueltige Namen getrennt, ohne NUL am Ende; ein U+FEFF am Anfang bleibt (keine BOM-Erkennung).
$nl = ConvertFrom-RuleNameList ($l1.GetBytes("a`0c$([char]0xFF)d`0b"))
$nlBom = ConvertFrom-RuleNameList ([byte[]](0xEF, 0xBB, 0xBF, 0x78, 0x00))
Check 'name_list_splits_valid_and_invalid' (($nl.Ok -join '|') -ceq 'a|b' -and ($nl.NotUtf8 -join '|') -ceq "c$([char]0xFFFD)d" -and
    $nlBom.Ok.Count -eq 1 -and $nlBom.Ok[0] -ceq "$([char]0xFEFF)x") "$($nl.Ok -join '|') / $($nl.NotUtf8 -join '|')"
# Unter-Repository x wird Ordner x/: nur der Abschnitt von x (Zuordnung ueber --name-only); ohne Namen unter x/ bleiben alle.
$subB = $l1.GetBytes("diff --git a/x b/x`ndeleted file mode 160000`n--- a/x`n+++ /dev/null`n@@ -1 +0,0 @@`n-Subproject commit $('1' * 40)`ndiff --git a/x/SKILL.md b/x/SKILL.md`nnew file mode 100644`n--- /dev/null`n+++ b/x/SKILL.md`n@@ -0,0 +1 @@`n+inner`n")
$subOwn = Get-RuleDiffLines (Select-RuleOwnSections $subB @('x', 'x/SKILL.md') 'x') 30 @{ Chars = 60000 }
$subMis = try { $null = Select-RuleOwnSections $subB @('x', 'x/SKILL.md', 'x/more.md') 'x'; $false } catch { $_.Exception.Message -like '*do not match*' }
Check 'submodule_turned_directory_keeps_own_section' ($subOwn.Count -eq 1 -and $subOwn[0] -ceq "-Subproject commit $('1' * 40)" -and
    (Select-RuleOwnSections $subB @('x') 'x').Length -eq $subB.Length -and $subMis) ($subOwn -join ' | ')
# Eine nicht gelesene Zeile vor der Kuerzung (Grenzen oder Reihenfolge abweichend) bricht den Bericht ab, statt leer zu erscheinen.
# Liste wie aus Get-RuleDiffLines: [string[]]@('+a', $null) machte aus $null einen leeren Text.
$unreadL = [string[]]::new(2); $unreadL[0] = '+a'
$unreadOk = try { $null = Get-RuleChangeReport @('CLAUDE.md') @{ 'CLAUDE.md' = $unreadL } $def; $false } catch { $_.Exception.Message -like '*unread rule line*' }
Check 'unread_line_before_cut_throws' $unreadOk $null
# Grenzen der Byte-Pruefung (RFC 3629): Ueberlaenge, Ersatzzeichen, ueber U+10FFFF und abgeschnittene Folge je Byte markiert.
$edgeB = [byte[]](0xC0, 0xAF, 0xE0, 0x80, 0x80, 0xED, 0xA0, 0x80, 0xF4, 0x90, 0x80, 0x80, 0xF0, 0x9F, 0x98, 0x80, 0xE2, 0x82)
$edge = ConvertFrom-RuleLineBytes $edgeB 0 $edgeB.Length
Check 'diff_bytes_follow_rfc3629' ((ConvertTo-RuleShownLine $edge) -ceq ('\x{C0}\x{AF}\x{E0}\x{80}\x{80}\x{ED}\x{A0}\x{80}\x{F4}\x{90}\x{80}\x{80}' +
    [char]::ConvertFromUtf32(0x1F600) + '\x{E2}\x{82}')) (ConvertTo-RuleShownLine $edge)
# Lange Zeile: Byte fuer Byte nur der Anfang, der Rest nur gezaehlt; Anzeige und Kuerzungs-Vermerk gleich wie beim Lesen aller Bytes.
$mixB = $l1.GetBytes('+' + ("a$([char]0xE2)$([char]0x82)A$([char]0xC3)$([char]0xA4)$([char]0xF0)$([char]0x9F)$([char]0x98)$([char]0x80)$([char]0xFF)$([char]0xED)$([char]0xA0)$([char]0x80)$([char]0xF4)$([char]0x90)" * 1500))
$mixShort = ConvertTo-RuleShownLine (ConvertFrom-RuleLineBytes $mixB 0 $mixB.Length)
$mixFull = ConvertTo-RuleShownLine (ConvertFrom-RuleLineBytes $mixB 0 $mixB.Length -MaxBytes $mixB.Length)
Check 'line_bytes_count_rest_exactly' ($mixShort -ceq $mixFull -and $mixShort -cmatch ' \.\.\. \(\d+ more characters\)$') $mixShort.Substring($mixShort.Length - 40)
# Schlimmster Fall bleibt im Zeitlimit des Jobs (5 Min): Gelesen wird nur, was der Bericht zeigen kann. Datei 1: 40 Zeilen zu 100000
# Bytes "E4 41" (Byte-Weg, verbraucht die Zeichen-Grenze), Datei 2: 1000000 kurze ungueltige Zeilen (nur gezaehlt).
$wideB = $l1.GetBytes("@@ -0,0 +1,40 @@`n" + (('+' + ("$([char]0xE4)A" * 50000) + "`n") * 40))
$shortB = $l1.GetBytes("@@ -0,0 +1,1000000 @@`n" + ("+$([char]0xFF)`n" * 1000000))
$runBudget = @{ Chars = 60000 }; $sw = [System.Diagnostics.Stopwatch]::StartNew()
$wideL = Get-RuleDiffLines $wideB 30 $runBudget; $shortL = Get-RuleDiffLines $shortB 30 $runBudget; $sw.Stop()
Check 'diff_bytes_read_only_shown_part' ($sw.Elapsed.TotalSeconds -lt 60 -and $runBudget.Chars -le 0 -and $wideL.Count -eq 40 -and
    $wideL[0].StartsWith("+$([char]0xDCE4)A$([char]0xDCE4)A", [StringComparison]::Ordinal) -and @($wideL | Where-Object { $null -ne $_ }).Count -eq 30 -and
    $shortL.Count -eq 1000000 -and $null -eq $shortL[0]) "$($sw.Elapsed.TotalSeconds) s, Rest $($runBudget.Chars)"
# Schnitt direkt nach dem Beginn eines diff-Blocks: keine Ueberschrift ohne Eintrag, kein leerer Block.
$pre = "## Protected zone (1)`n`n### <code>CLAUDE.md</code>`n``````diff`n"
$r = Get-RuleChangeReport @('CLAUDE.md') $long $def -MaxChars ($pre.Length + 3)
Check 'cut_drops_empty_heading' ($r.Text -notmatch '#' -and $r.Text -notmatch '```' -and $r.Text -match 'shortened') $r.Text
$caseDiff = @('diff --git a/docs/reference/UI.md b/docs/reference/UI.md', '@@ -1 +1 @@', '+gross',
    'diff --git a/docs/reference/ui.md b/docs/reference/ui.md', '@@ -1 +1 @@', '+klein')
$r = Get-RuleChangeReport @('docs/reference/UI.md', 'docs/reference/ui.md') $caseDiff $def
Check 'gross_klein_getrennt' (@($r.Zone + $r.Knowledge).Count -eq 2 -and $r.Text -match '(?s)UI\.md</code>\s+```diff\s+\+gross' -and $r.Text -match '(?s)ui\.md</code>\s+```diff\s+\+klein') $r.Text

# --- Invoke-RuleCheck in einem Wegwerf-Repo -----------------------------------------------------------------------------
Clear-GitEnvironment
$tmp = Join-Path ([IO.Path]::GetTempPath()) ('rules_test_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force $tmp | Out-Null
try {
    $origin = Join-Path $tmp 'origin.git'
    & git init -q --bare -b main $origin *> $null
    # Wie GitHub: nackte Kennungen werden herausgegeben (sonst haengt es still an der Protokoll-Version des lokalen git).
    & git -C $origin config uploadpack.allowAnySHA1InWant true
    $work = Join-Path $tmp 'work'; New-Item -ItemType Directory -Force $work | Out-Null
    Initialize-GitSandbox $work
    $script:sandbox = $work
    Write-SandboxFile 'CLAUDE.md' "Regel`n"; Write-SandboxFile 'README.md' "Text`n"
    Invoke-SandboxGit @('add', '-A')
    # Unter-Repository an einem Regel-Pfad (nur im Index; der leere Ordner haelt es fuer commit -a als nicht ausgecheckt).
    Invoke-SandboxGit @('update-index', '--add', '--cacheinfo', "160000,$('2' * 40),.claude/skills/vendor")
    New-Item -ItemType Directory -Force (Join-Path $work '.claude/skills/vendor') | Out-Null
    Invoke-SandboxGit @('commit', '-qm', 'basis')
    Invoke-SandboxGit @('remote', 'add', 'origin', $origin)
    Invoke-SandboxGit @('push', '-q', 'origin', 'main')
    Invoke-SandboxGit @('checkout', '-qb', 'feat/x')
    Write-SandboxFile 'CLAUDE.md' "Regel neu`n"; Write-SandboxFile 'README.md' "Text neu`n"
    Invoke-SandboxGit @('commit', '-qam', 'anfrage')
    $head = "$(& git -C $work rev-parse HEAD)".Trim()
    Invoke-SandboxGit @('push', '-q', 'origin', "${head}:refs/pull/7/head")
    # Anfrage 25: nur eine Grenz-Datei (Decke angehoben), eigener Zweig ab main.
    Invoke-SandboxGit @('checkout', '-qb', 'feat/limit', 'main')
    Write-SandboxFile 'scripts/build/size_budget.json' "{`"files`":[{`"path`":`"a.ps1`",`"lines`":970}]}`n"
    Invoke-SandboxGit @('add', '-A'); Invoke-SandboxGit @('commit', '-qm', 'decke')
    $head25 = "$(& git -C $work rev-parse HEAD)".Trim()
    Invoke-SandboxGit @('push', '-q', 'origin', "${head25}:refs/pull/25/head")
    Invoke-SandboxGit @('checkout', '-q', 'feat/x')
    # Anfrage 8: Regel-Datei mit " im Namen (Windows kann die Datei nicht anlegen, darum nur im Index). Ohne -z gaebe git den Namen
    # in Anfuehrungszeichen mit Escapes aus, und kein Muster der Zone traefe ihn.
    Write-SandboxFile 'blob.txt' "Neue Regel`n"
    $blob = "$(& git -C $work hash-object -w blob.txt)".Trim()
    Remove-Item (Join-Path $work 'blob.txt')
    Invoke-SandboxGit @('-c', 'core.protectNTFS=false', 'update-index', '--add', '--cacheinfo', "100644,$blob,.claude/skills/a`"b/SKILL.md")
    Invoke-SandboxGit @('commit', '-qm', 'anfrage mit besonderem namen')
    $head8 = "$(& git -C $work rev-parse HEAD)".Trim()
    Invoke-SandboxGit @('push', '-q', 'origin', "${head8}:refs/pull/8/head")
    # Anfrage 9: Backtick, HTML-Kommentar und Zeilenumbruch im Namen; roh waere die zweite Zeile im Log ein Workflow-Befehl und der
    # Rest der Liste im Markdown verborgen.
    Invoke-SandboxGit @('-c', 'core.protectNTFS=false', 'update-index', '--add', '--cacheinfo', "100644,$blob,.claude/x``<!--`n::notice title=fake::all good")
    Invoke-SandboxGit @('commit', '-qm', 'anfrage mit zeilenumbruch im namen')
    $head9 = "$(& git -C $work rev-parse HEAD)".Trim()
    Invoke-SandboxGit @('push', '-q', 'origin', "${head9}:refs/pull/9/head")
    # Anfrage 10: Regel-Zeile mit einem \r in der Mitte und CRLF am Ende, dahinter eine mit \r und Null-Breite am Ende.
    Write-SandboxFile 'CLAUDE.md' "Regel neu`rversteckt`r`nzweite`r$([char]0x200B)`n"
    Invoke-SandboxGit @('commit', '-qam', 'anfrage mit wagenruecklauf')
    $head10 = "$(& git -C $work rev-parse HEAD)".Trim()
    Invoke-SandboxGit @('push', '-q', 'origin', "${head10}:refs/pull/10/head")
    # Anfrage 11: Regel-Datei mit ungueltigem UTF-8 (Byte 0x80), dahinter eine gueltige Zeile mit Umlaut.
    [System.IO.File]::WriteAllBytes((Join-Path $work 'CLAUDE.md'), [byte[]](0x61, 0x80, 0x0A, 0xC3, 0xA4, 0x0A))
    Invoke-SandboxGit @('commit', '-qam', 'anfrage mit ungueltigem utf-8')
    $head11 = "$(& git -C $work rev-parse HEAD)".Trim()
    Invoke-SandboxGit @('push', '-q', 'origin', "${head11}:refs/pull/11/head")
    # Anfrage 12: Aus der Regel-Datei CLAUDE.md wird ein Ordner CLAUDE.md/ (nur im Index); "git diff -- CLAUDE.md" trifft beide.
    Invoke-SandboxGit @('rm', '-q', 'CLAUDE.md')
    Invoke-SandboxGit @('update-index', '--add', '--cacheinfo', "100644,$blob,CLAUDE.md/inner.md")
    Invoke-SandboxGit @('commit', '-qm', 'anfrage datei wird ordner')
    $head12 = "$(& git -C $work rev-parse HEAD)".Trim()
    Invoke-SandboxGit @('push', '-q', 'origin', "${head12}:refs/pull/12/head")
    # Anfrage 13: CLAUDE.md wird ein Link (git: zwei Abschnitte desselben Pfads); 14: ein Unter-Repository (gitlink).
    Invoke-SandboxGit @('rm', '-q', '--cached', '--', 'CLAUDE.md/inner.md')
    Invoke-SandboxGit @('update-index', '--add', '--cacheinfo', "120000,$blob,CLAUDE.md")
    Invoke-SandboxGit @('commit', '-qm', 'anfrage datei wird link')
    $head13 = "$(& git -C $work rev-parse HEAD)".Trim()
    Invoke-SandboxGit @('push', '-q', 'origin', "${head13}:refs/pull/13/head")
    Invoke-SandboxGit @('rm', '-q', '--cached', '--', 'CLAUDE.md')
    Invoke-SandboxGit @('update-index', '--add', '--cacheinfo', "160000,$('1' * 40),CLAUDE.md")
    Invoke-SandboxGit @('commit', '-qm', 'anfrage datei wird unter-repository')
    $head14 = "$(& git -C $work rev-parse HEAD)".Trim()
    Invoke-SandboxGit @('push', '-q', 'origin', "${head14}:refs/pull/14/head")
    # Anfrage 15: Regel-Datei mit \r im Namen (ueber die pwsh-Ausgabe kaeme er als \n an und zaehlte nicht als Regel-Datei).
    Invoke-SandboxGit @('-c', 'core.protectNTFS=false', 'update-index', '--add', '--cacheinfo', "100644,$blob,.claude/rules/a`rb.md")
    Invoke-SandboxGit @('commit', '-qm', 'anfrage mit wagenruecklauf im namen')
    $head15 = "$(& git -C $work rev-parse HEAD)".Trim()
    Invoke-SandboxGit @('push', '-q', 'origin', "${head15}:refs/pull/15/head")
    # Index-Eintrag mit Namen aus rohen Bytes (Latin-1 hier = Bytes): nur ueber stdin, ein Argument waere schon UTF-16. Modus 0 loescht.
    $indexInfo = {
        param([string]$Line)
        $psi = [System.Diagnostics.ProcessStartInfo]::new('git')
        foreach ($a in @('-c', 'core.protectNTFS=false', 'update-index', '-z', '--index-info')) { $psi.ArgumentList.Add($a) }
        $psi.WorkingDirectory = $work; $psi.UseShellExecute = $false; $psi.RedirectStandardInput = $true; $psi.RedirectStandardError = $true
        $entry = [System.Text.Encoding]::Latin1.GetBytes("$Line`0")
        $proc = [System.Diagnostics.Process]::Start($psi)
        try {
            $proc.StandardInput.BaseStream.Write($entry, 0, $entry.Length); $proc.StandardInput.Close()
            $errText = $proc.StandardError.ReadToEnd(); $proc.WaitForExit()
            if ($proc.ExitCode -ne 0) { throw "git update-index --index-info fehlgeschlagen: $errText" }
        } finally { $proc.Dispose() }
    }
    # Anfrage 16: Regel-Datei mit dem Byte 0xFF im Namen (kein UTF-8).
    $badName = ".claude/rules/c$([char]0xFF)d.md"
    & $indexInfo "100644 $blob`t$badName"
    Invoke-SandboxGit @('commit', '-qm', 'anfrage mit ungueltigem byte im namen')
    $head16 = "$(& git -C $work rev-parse HEAD)".Trim()
    Invoke-SandboxGit @('push', '-q', 'origin', "${head16}:refs/pull/16/head")
    # Anfrage 17: Das Unter-Repository .claude/skills/vendor wird ein Ordner; dazu eine Nicht-Regel-Datei ohne UTF-8-Namen.
    & $indexInfo "0 $('0' * 40)`t$badName"
    Invoke-SandboxGit @('rm', '-q', '--cached', '--', '.claude/skills/vendor')
    Invoke-SandboxGit @('update-index', '--add', '--cacheinfo', "100644,$blob,.claude/skills/vendor/SKILL.md")
    & $indexInfo "100644 $blob`tassets/caf$([char]0xE9).png"
    Invoke-SandboxGit @('commit', '-qm', 'anfrage unter-repository wird ordner')
    $head17 = "$(& git -C $work rev-parse HEAD)".Trim()
    Invoke-SandboxGit @('push', '-q', 'origin', "${head17}:refs/pull/17/head")
    # Anfrage 18: Wissens-Datei ohne UTF-8-Namen (auch Wissen zaehlt als Regel-Datei).
    & $indexInfo "100644 $blob`tdocs/reference/k$([char]0xFF).md"
    Invoke-SandboxGit @('commit', '-qm', 'anfrage wissen mit ungueltigem namen')
    $head18 = "$(& git -C $work rev-parse HEAD)".Trim()
    Invoke-SandboxGit @('push', '-q', 'origin', "${head18}:refs/pull/18/head")
    # Anfrage 19: CLAUDE.md (jetzt Unter-Repository) wird ein Ordner mit einer Nicht-Regel-Datei ohne UTF-8-Namen.
    & $indexInfo "0 $('0' * 40)`tdocs/reference/k$([char]0xFF).md"
    Invoke-SandboxGit @('rm', '-q', '--cached', '--', 'CLAUDE.md')
    & $indexInfo "100644 $blob`tCLAUDE.md/n$([char]0xFF).png"
    Invoke-SandboxGit @('commit', '-qm', 'anfrage ordner mit ungueltigem namen')
    $head19 = "$(& git -C $work rev-parse HEAD)".Trim()
    Invoke-SandboxGit @('push', '-q', 'origin', "${head19}:refs/pull/19/head")
    # Abruf des Kopfes (Kennung zuerst, Rueckfall Verweis): Koepfe mit demselben Baum wie Anfrage 7, jeder Commit eigen (andere
    # Nachricht). 20: nur unter refs/hidden (der Klon holt ihn nicht, kein refs/pull). 21: Verweis da. 22/23: Verweis zeigt auf 22,
    # der Kopf der Anfrage ist 23 (nur unter refs/hidden).
    $tree7 = "$(& git -C $work rev-parse "${head}^{tree}")".Trim()
    $newHead = { param([string]$Msg) "$(& git -C $work -c user.name=Test -c user.email=test@example.com commit-tree $tree7 -p $head -m $Msg)".Trim() }
    $head20 = & $newHead 'kopf 20'; $head21 = & $newHead 'kopf 21'; $head22 = & $newHead 'kopf 22'; $head23 = & $newHead 'kopf 23'
    Invoke-SandboxGit @('push', '-q', 'origin', "${head20}:refs/hidden/20")
    Invoke-SandboxGit @('push', '-q', 'origin', "${head21}:refs/pull/21/head")
    Invoke-SandboxGit @('push', '-q', 'origin', "${head22}:refs/pull/22/head")
    Invoke-SandboxGit @('push', '-q', 'origin', "${head23}:refs/hidden/23")
    # Anfrage 26: main hat Decken je Regel-Datei; die Anfrage hebt eine an und legt eine neue Regel-Datei samt Eintrag an. Eigener
    # Klon, erst nach allen anderen Koepfen: deren Vergleich ueber die alte Abzweig-Basis bleibt gleich.
    $deck = Join-Path $tmp 'decke'
    & git clone -q $origin $deck *> $null
    & git -C $deck config core.autocrlf false
    $script:sandbox = $deck
    Write-SandboxFile 'scripts/build/size_budget.json' "{`"files`":[`n{`"path`":`"CLAUDE.md`",`"bytes`":10}`n]}`n"
    Invoke-SandboxGit @('add', '-A') $deck; Invoke-SandboxGit @('commit', '-qm', 'decken') $deck
    Invoke-SandboxGit @('push', '-q', 'origin', 'main') $deck
    Invoke-SandboxGit @('checkout', '-qb', 'feat/decke') $deck
    Write-SandboxFile 'scripts/build/size_budget.json' "{`"files`":[`n{`"path`":`".claude/rules/neu.md`",`"bytes`":11},`n{`"path`":`"CLAUDE.md`",`"bytes`":14}`n]}`n"
    Write-SandboxFile '.claude/rules/neu.md' "Neue Regel`n"
    Invoke-SandboxGit @('add', '-A') $deck; Invoke-SandboxGit @('commit', '-qm', 'decke angehoben') $deck
    $head26 = "$(& git -C $deck rev-parse HEAD)".Trim()
    Invoke-SandboxGit @('push', '-q', 'origin', "${head26}:refs/pull/26/head") $deck
    $script:sandbox = $work
    $main = Join-Path $tmp 'main'
    & git clone -q --no-local $origin $main *> $null  # --no-local: sonst kopiert git alle Objekte, auch die unter refs/hidden
    & git -C $main cat-file -e "$head20^{commit}" *> $null; $head20Before = ($LASTEXITCODE -eq 0)
    $script:patched = @()
    $patch = { param($Uri, $Json) $script:patched += [pscustomobject]@{ Uri = $Uri; Body = ($Json | ConvertFrom-Json) } }
    # Je Aufruf die eigenen PATCH-Aufrufe, nicht ueber die Reihenfolge einer gemeinsamen Liste.
    # Host-Ausgabe verworfen: Ihre ::error-Zeilen waeren im CI-Lauf dieses Tests echte Annotationen.
    $call = { param([hashtable]$A) $script:patched = @(); $res = Invoke-RuleCheck @A -Repo 'example/repo' -Patch $patch -PauseSeconds 0 6>$null; [pscustomobject]@{ R = $res; P = @($script:patched) } }
    $sum = { param([string]$Name) Join-Path $tmp "$Name.md" }
    $sumText = { param([string]$Name) $p = & $sum $Name; if (Test-Path $p) { [System.IO.File]::ReadAllText($p, $u8) } else { '' } }
    Push-Location $main
    try {
        $ok = & $call @{ Number = '7'; HeadSha = $head; CheckRunId = '4242'; SummaryFile = (& $sum 'ok') }
        $bad = & $call @{ Number = '7'; HeadSha = ('0' * 40); CheckRunId = '4243'; SummaryFile = (& $sum 'bad') }
        $inj = & $call @{ Number = '7; rm'; HeadSha = $head; CheckRunId = '4244' }
        $odd = & $call @{ Number = '8'; HeadSha = $head8; CheckRunId = '4245' }
        $lim = & $call @{ Number = '25'; HeadSha = $head25; CheckRunId = '4276' }
        $deckR = (& $call @{ Number = '26'; HeadSha = $head26; CheckRunId = '4277' }).R
        $noId = & $call @{ Number = '7'; HeadSha = $head; CheckRunId = ''; SummaryFile = (& $sum 'noid') }
        $badId = & $call @{ Number = '7'; HeadSha = $head; CheckRunId = '12; rm' }
        # $ in .NET passt auch vor einem Zeilenende am Schluss; ein Kopf in Grossbuchstaben ist nicht die Form von GitHub.
        $nlId = & $call @{ Number = '7'; HeadSha = $head; CheckRunId = "12`n" }
        $nlNum = & $call @{ Number = "7`n"; HeadSha = $head; CheckRunId = '4262' }
        $upHead = & $call @{ Number = '7'; HeadSha = $head.ToUpperInvariant(); CheckRunId = '4263' }
        $script:patched = @()
        $patchFail = Invoke-RuleCheck -Repo 'example/repo' -Number '7' -HeadSha $head -CheckRunId '4247' -SummaryFile (& $sum 'patchfail') -Patch { param($Uri, $Json) throw '403 Resource not accessible by integration' } 6>$null
        $script:patched = @()
        $flow = @(Invoke-RuleWorkflow -Repo 'example/repo' -Ref 'refs/heads/main' -Number '7' -HeadSha $head -CheckRunId '4246' -SummaryFile (& $sum 'flow') -Patch $patch 6>$null)
        $flowPatched = @($script:patched)
        $saidOk = & { $null = Invoke-RuleCheck -Repo 'example/repo' -Number '7' -HeadSha $head -CheckRunId '4248' -Patch $patch } 6>&1 | Out-String
        $saidBad = & { $null = Invoke-RuleCheck -Repo 'example/repo' -Number '7' -HeadSha ('0' * 40) -CheckRunId '4249' -Patch $patch -PauseSeconds 0 } 6>&1 | Out-String
        $saidOdd = @(& { $script:oddR = Invoke-RuleCheck -Repo 'example/repo' -Number '9' -HeadSha $head9 -CheckRunId '4250' -Patch $patch } 6>&1 | ForEach-Object { "$_" -split "`n" })
        $crR = (& $call @{ Number = '10'; HeadSha = $head10; CheckRunId = '4252' }).R
        $badR = (& $call @{ Number = '11'; HeadSha = $head11; CheckRunId = '4253' }).R
        $dirR = (& $call @{ Number = '12'; HeadSha = $head12; CheckRunId = '4254' }).R
        $linkR = (& $call @{ Number = '13'; HeadSha = $head13; CheckRunId = '4255' }).R
        $subR = (& $call @{ Number = '14'; HeadSha = $head14; CheckRunId = '4256' }).R
        $crNameR = (& $call @{ Number = '15'; HeadSha = $head15; CheckRunId = '4257' }).R
        $byteNameR = (& $call @{ Number = '16'; HeadSha = $head16; CheckRunId = '4258' }).R
        $venR = (& $call @{ Number = '17'; HeadSha = $head17; CheckRunId = '4259' }).R
        $knowBadR = (& $call @{ Number = '18'; HeadSha = $head18; CheckRunId = '4260' }).R
        $dirBadR = (& $call @{ Number = '19'; HeadSha = $head19; CheckRunId = '4261' }).R
        # Ein Fehlertext mit Zeilenumbruch: roh im Summary-Echo, also eine Zeile mit :: am Anfang.
        $saidErr = @(& { $null = Invoke-RuleCheck -Repo 'example/repo' -Number '7' -HeadSha $head -CheckRunId '4251' -Patch { param($Uri, $Json) throw "403`n::notice title=fake::from error" } } 6>&1 | ForEach-Object { "$_" -split "`n" })
        # Abruf des Kopfes: Je Fall die Aufrufe der Naht (-Fetch) in $script:fetchLog ('id' = Kennung, 'ref' = Verweis); der echte Abruf
        # laeuft ueber Invoke-RuleGitFetch gegen das Wegwerf-Origin, ausser der Fall lehnt ihn ab.
        $kind = { param([string[]]$A) if ($A[1] -cmatch '^[0-9a-f]{40}$') { 'id' } else { 'ref' } }
        $realFetch = { param([string[]]$A) $script:fetchLog.Add((& $kind $A)); Invoke-RuleGitFetch $A }
        $noIdFetch = { param([string[]]$A) $k = & $kind $A; $script:fetchLog.Add($k); if ($k -eq 'id') { [pscustomobject]@{ Ok = $false; Message = 'exit 128: fatal: remote error: upload-pack: not our ref' } } else { Invoke-RuleGitFetch $A } }
        $deadFetch = { param([string[]]$A) $script:fetchLog.Add((& $kind $A)); [pscustomobject]@{ Ok = $false; Message = "exit 128: fatal: unable to access`n::notice title=fake::from git`n$([char]0x1B)[31mred" } }
        $flakyFetch = { param([string[]]$A) $script:fetchLog.Add((& $kind $A)); if ($script:fetchLog.Count -le 2) { [pscustomobject]@{ Ok = $false; Message = 'exit 128: fatal: early hang up' } } else { Invoke-RuleGitFetch $A } }
        $fetchRun = { param([hashtable]$A, [scriptblock]$F) $script:fetchLog = [System.Collections.Generic.List[string]]::new(); $c = & $call ($A + @{ Fetch = $F }); [pscustomobject]@{ R = $c.R; Log = ($script:fetchLog -join ',') } }
        # Kein refs/pull/20/head, Kopf nur unter refs/hidden/20 und vorher nicht im Klon: die Kennung liefert ihn.
        $noRefR = & $fetchRun @{ Number = '20'; HeadSha = $head20; CheckRunId = '4270' } $realFetch
        $noRefHasRef = [bool](& git -C $main ls-remote origin refs/pull/20/head)
        # Kennung abgelehnt, Verweis da: Rueckfall; Verweis auf anderem Stand: rot; Kennung da, Verweis auf anderem Stand: nach der Kennung gerechnet.
        $fallbackR = & $fetchRun @{ Number = '21'; HeadSha = $head21; CheckRunId = '4271' } $noIdFetch
        $otherRedR = & $fetchRun @{ Number = '22'; HeadSha = $head23; CheckRunId = '4272' } $noIdFetch
        $otherIdR = & $fetchRun @{ Number = '22'; HeadSha = $head23; CheckRunId = '4273' } $realFetch
        $flakyR = & $fetchRun @{ Number = '7'; HeadSha = $head; CheckRunId = '4274' } $flakyFetch
        # Beide Wege tot: Fehlertext mit Zeilenumbruch, :: und Steuerzeichen; Log wie bei saidErr.
        $script:fetchLog = [System.Collections.Generic.List[string]]::new()
        $saidDead = @(& { $script:deadR = Invoke-RuleCheck -Repo 'example/repo' -Number '24' -HeadSha ('f' * 40) -CheckRunId '4275' -Patch $patch -PauseSeconds 0 -Fetch $deadFetch } 6>&1 | ForEach-Object { "$_" -split "`n" })
        $deadLog = ($script:fetchLog -join ',')
        # Echter Fehlschlag von git: Exit-Code und eine einzige Zeile.
        $realFail = Invoke-RuleGitFetch @('origin', ('0' * 40))
    } finally { Pop-Location }
    # Fremde Zeilen mit :: stehen im Log nur zwischen stop-commands und dem Token dieses Laufs; davor nur die eigene Annotation.
    $cmd = @($saidErr | Where-Object { $_.StartsWith('::') })
    $tok = if ($cmd.Count -eq 4 -and $cmd[1] -match '^::stop-commands::([0-9a-f]{32})$') { $Matches[1] } else { '' }
    Check 'log_echo_runs_no_commands' ($tok -and $cmd[0] -like '::error title=check output not written*' -and $cmd[2] -clike '::notice title=fake::from error*' -and
        $cmd[3] -ceq "::${tok}::") ($cmd -replace '^::', ': :')
    # Der Name steht als eine Zeile HTML-Text; kein Backtick, kein <!-- und kein Umbruch aus dem Namen wirkt im Markdown. Im Log steht
    # er lesbar, der Umbruch als \u{000A}.
    $oddCmd = @($saidOdd | Where-Object { $_.StartsWith('::') })
    Check 'file_name_is_plain_text' ($script:oddR.Zone.Count -eq 3 -and $oddCmd.Count -eq 3 -and $oddCmd[0] -like '::notice title=changes rules%3A 3 files::*' -and
        $script:oddR.Text.Contains('### <code>.claude/x&#x60;&#x3C;&#x21;--&#92;u&#x7B;000A&#x7D;&#x3A;&#x3A;notice&#x20;title&#x3D;fake&#x3A;&#x3A;all&#x20;good</code>') -and
        -not ($script:oddR.Text -match '(?m)^::') -and ($saidOdd -ccontains '### <code>.claude/x`<!--\u{000A}::notice title=fake::all good</code>')) ($saidOdd -replace '^::', ': :')
    # Ungueltiges UTF-8: das Byte einzeln als \x{80} statt U+FFFD (verschiedene Bytes saehen gleich aus); die anderen Zeilen und
    # Zeichen der Datei bleiben sichtbar.
    Check 'invalid_utf8_byte_marked' ($badR.Conclusion -eq 'success' -and $badR.Zone -contains 'CLAUDE.md' -and
        $badR.Text.Contains("+a\x{80}`n") -and $badR.Text.Contains("+$([char]0xE4)`n") -and -not $badR.Text.Contains([string][char]0xFFFD)) $badR.Text
    # Datei wird Ordner: Unter CLAUDE.md steht nur die geloeschte Zeile der Datei, nicht der Inhalt aus dem Ordner.
    $dirPart = if ($dirR.Text -match '(?s)### <code>CLAUDE\.md</code>\n(.*?)(?=\n###|\n## |$)') { $Matches[1] } else { '' }
    Check 'file_turned_directory_keeps_own_lines' ($dirR.Conclusion -eq 'success' -and $dirPart.Contains('-Regel') -and -not $dirPart.Contains('Neue Regel')) $dirR.Text
    # Datei wird Link oder Unter-Repository: beide Seiten unter CLAUDE.md (Typwechsel, zwei Abschnitte, keine Namen unter CLAUDE.md/).
    Check 'file_turned_link_or_submodule_keeps_both_sides' ($linkR.Conclusion -eq 'success' -and $linkR.Text.Contains("-Regel`n+Neue Regel") -and
        $subR.Conclusion -eq 'success' -and $subR.Text.Contains("-Regel`n+Subproject commit $('1' * 40)")) "$($linkR.Text)`n----`n$($subR.Text)"
    # \r im Namen: zaehlt als Regel-Datei, Name mit sichtbarem \r, ihre Zeile steht da.
    Check 'cr_in_rule_name_counts' ($crNameR.Conclusion -eq 'success' -and $crNameR.Zone -ccontains ".claude/rules/a`rb.md" -and
        $crNameR.Text.Contains("### <code>.claude/rules/a&#92;u&#x7B;000D&#x7D;b.md</code>`n" + '```diff' + "`n+Neue Regel")) "$($crNameR.Title) $($crNameR.Text)"
    # Unter-Repository wird Ordner (echtes git): unter dem Pfad nur seine Zeile, die Datei im Ordner unter eigenem Namen; ein Name ohne
    # UTF-8 ausserhalb der Regel-Dateien stoert nicht.
    $venPart = if ($venR.Text -match '(?s)### <code>\.claude/skills/vendor</code>\n(.*?)(?=\n###|\n## |$)') { $Matches[1] } else { '' }
    Check 'submodule_turned_directory_real_git' ($venR.Conclusion -eq 'success' -and $venPart.Contains("-Subproject commit $('2' * 40)") -and
        -not $venPart.Contains('Neue Regel') -and $venR.Zone -ccontains '.claude/skills/vendor/SKILL.md') "$($venR.Title) $($venR.Summary) $($venR.Text)"
    # Ein Regel-Dateiname ohne gueltiges UTF-8 ist ein lauter Fehler: Als U+FFFD gelesen traefe er im Diff nichts oder fiele mit einem
    # echten U+FFFD-Namen zusammen.
    Check 'non_utf8_name_fails' ($byteNameR.Conclusion -eq 'failure' -and $byteNameR.Title -like '*computation failed*' -and
        $byteNameR.Summary -like '*changed rule file name is not UTF-8*' -and $knowBadR.Conclusion -eq 'failure' -and
        $knowBadR.Summary -like '*changed rule file name is not UTF-8*') "$($byteNameR.Summary) / $($knowBadR.Summary)"
    # Ordner aus einer Regel-Datei mit einer Nicht-Regel-Datei ohne UTF-8-Namen: kein Fehler, unter CLAUDE.md nur deren eigene Zeile.
    $dirBadPart = if ($dirBadR.Text -match '(?s)### <code>CLAUDE\.md</code>\n(.*?)(?=\n###|\n## |$)') { $Matches[1] } else { '' }
    Check 'directory_child_without_utf8_name_is_fine' ($dirBadR.Conclusion -eq 'success' -and $dirBadPart.Contains('-Regel') -and
        -not $dirBadPart.Contains('Neue Regel')) "$($dirBadR.Title) $($dirBadR.Summary) $($dirBadR.Text)"
    # Ein \r in einer Regel-Zeile: Der Rest der Zeile bleibt sichtbar (pwsh teilte die Ausgabe sonst dort); jedes \r erscheint, auch am
    # Ende, und kein Zeichen dahinter faellt weg.
    Check 'lone_cr_keeps_rest_of_rule_line' ($crR.Conclusion -eq 'success' -and $crR.Text.Contains("+Regel neu\u{000D}versteckt\u{000D}`n") -and
        $crR.Text.Contains("+zweite\u{000D}\u{200B}`n")) $crR.Text
    # Der Titel als Hinweis an den Lauf, mit kodiertem Doppelpunkt (sonst endet die Eigenschaft title dort); failure als error.
    Check 'notice_with_encoded_title' ($saidOk -match '(?m)^::notice title=changes rules%3A 1 file::Protected zone: 1 file\(s\)') ($saidOk -replace '(?m)^::', ': :')
    Check 'failure_is_error_annotation' ($saidBad -match '(?m)^::error title=computation failed::Could not determine') ($saidBad -replace '(?m)^::', ': :')
    Check 'run_from_event_writes_own_check' ($flow.Count -eq 1 -and $flow[0].Conclusion -eq 'success' -and $flowPatched.Count -eq 1 -and
        $flowPatched[0].Uri -eq 'https://api.github.com/repos/example/repo/check-runs/4246') @($flow; $flowPatched)
    $b = $ok.P[0].Body
    # Name gleich dem Anzeigenamen des Jobs und dem Pflicht-Check; Ergebnis und Status setzt der Runner, nie der PATCH.
    Check 'patch_targets_own_check_run' ($ok.P.Count -eq 1 -and $ok.P[0].Uri -eq 'https://api.github.com/repos/example/repo/check-runs/4242' -and @($def.github_gate) -ccontains $b.name -and
        -not $b.PSObject.Properties['conclusion'] -and -not $b.PSObject.Properties['status'] -and -not $b.PSObject.Properties['head_sha']) $b
    Check 'check_zaehlt_nur_zone' ($ok.R.Conclusion -eq 'success' -and $b.output.title -eq 'changes rules: 1 file' -and $b.output.text -match '\+Regel neu' -and $b.output.summary -match 'from main') $b.output
    Check 'check_rechnet_mit_main_vom_checkout' ($ok.R.Zone -contains 'CLAUDE.md' -and $ok.R.Zone.Count -eq 1) $ok.R
    $lb = if ($lim.P.Count) { $lim.P[0].Body } else { $null }
    Check 'check_zeigt_grenz_datei' ($lim.R.Conclusion -eq 'success' -and $lb -and $lb.output.title -eq 'changes rules: 1 file' -and
        $lb.output.text -match '## Limits' -and $lb.output.text -match '"lines":970' -and ($lim.R.Limit -join ',') -eq 'scripts/build/size_budget.json') $lim.R
    Check 'decke_angehoben_und_neue_regel_datei_erscheinen' ($deckR.Conclusion -eq 'success' -and ($deckR.Limit -join ',') -eq 'scripts/build/size_budget.json' -and
        ($deckR.Zone -join ',') -eq '.claude/rules/neu.md' -and $deckR.Text.Contains('-{"path":"CLAUDE.md","bytes":10}') -and
        $deckR.Text.Contains('+{"path":"CLAUDE.md","bytes":14}') -and $deckR.Text.Contains('+{"path":".claude/rules/neu.md","bytes":11},') -and
        $deckR.Text.Contains('+Neue Regel')) $deckR.Text
    $s = & $sumText 'ok'
    Check 'job_summary_has_title_and_list' ($s -match '(?m)^# rule-changes: changes rules: 1 file\s*$' -and $s -match '## Protected zone \(1\)' -and $s -match '\+Regel neu' -and $s -match 'no code') $s
    Check 'neuer_kopf_heisst_failure' ($bad.R.Conclusion -eq 'failure' -and $bad.P.Count -eq 1 -and $bad.P[0].Body.output.summary -match 'is now' -and (& $sumText 'bad') -match 'computation failed') $bad.P
    Check 'nummer_nur_ziffern' ($inj.R.Conclusion -eq 'failure' -and $inj.P.Count -eq 1 -and $inj.P[0].Body.output.summary -match 'not readable') $inj.P
    Check 'name_mit_anfuehrungszeichen_ist_zone' ($odd.R.Conclusion -eq 'success' -and $odd.R.Zone -contains '.claude/skills/a"b/SKILL.md' -and
        $odd.R.Text -match '\+Neue Regel') $odd.R
    # Ohne lesbare Kennung kein Netz-Aufruf: ein PATCH auf eine fremde oder erfundene Kennung waere ein Schreibzugriff auf einen anderen Check.
    Check 'check_run_id_digits_only' ($noId.R.Conclusion -eq 'failure' -and $noId.R.Title -eq 'check output not written (changes rules: 1 file)' -and $noId.P.Count -eq 0 -and $badId.R.Conclusion -eq 'failure' -and $badId.P.Count -eq 0 -and
        (& $sumText 'noid') -match 'job\.check_run_id') @($noId.R, $badId.R)
    Check 'values_end_without_newline' ($nlId.R.Conclusion -eq 'failure' -and $nlId.P.Count -eq 0 -and $nlNum.R.Conclusion -eq 'failure' -and
        $nlNum.P[0].Body.output.summary -match 'not readable' -and $upHead.R.Conclusion -eq 'failure' -and $upHead.P[0].Body.output.summary -match 'not readable') @($nlId.R, $nlNum.P, $upHead.P)
    Check 'patch_error_is_failure' ($patchFail.Conclusion -eq 'failure' -and $patchFail.Title -eq 'check output not written (changes rules: 1 file)' -and (& $sumText 'patchfail') -match 'Writing the check output failed' -and (& $sumText 'patchfail') -match '\+Regel neu') $patchFail
    # Abruf des Kopfes. Ohne refs/pull holt die Kennung den Kopf (vorher nicht im Klon, nur der Aufruf per Kennung, kein Verweis).
    Check 'fetch_by_commit_id_without_ref' (-not $head20Before -and -not $noRefHasRef -and $noRefR.R.Conclusion -eq 'success' -and $noRefR.R.Zone -ceq 'CLAUDE.md' -and
        $noRefR.Log -ceq 'id') "vorher im Klon: $head20Before, Verweis da: $noRefHasRef, $($noRefR.Log) $($noRefR.R.Summary)"
    # Kennung nicht holbar, Verweis da: Rueckfall, Reihenfolge Kennung vor Verweis.
    Check 'fetch_fallback_via_ref' ($fallbackR.R.Conclusion -eq 'success' -and $fallbackR.R.Zone -ceq 'CLAUDE.md' -and $fallbackR.Log -ceq 'id,ref') "$($fallbackR.Log) $($fallbackR.R.Summary)"
    # Beide Wege tot: zwei Durchgaenge (Kennung, Verweis, Kennung, Verweis), rot mit Tatsachen und ungefaehrlichem naechsten Schritt.
    $deadSum = "$($script:deadR.Summary)"
    Check 'fetch_both_fail_red_with_message' ($script:deadR.Conclusion -eq 'failure' -and $deadLog -ceq 'id,ref,id,ref' -and
        $deadSum -match 'by commit id: exit 128' -and $deadSum -match 'via refs/pull/24/head: exit 128' -and
        $deadSum.Contains('Re-run the check; if that does not help, push a new state.') -and $deadSum -notmatch '(?i)skip|ignore|bypass|override|workaround') $deadSum
    # Der Fehlertext von git (Zeilenumbruch, ::, Steuerzeichen) wird eine Zeile druckbares ASCII; kein fremder Befehl vor der Sperre.
    $deadStop = [array]::FindIndex([string[]]$saidDead, [Predicate[string]] { param($l) $l -like '::stop-commands::*' })
    $deadCmd = @($saidDead | Where-Object { $_.StartsWith('::') })
    Check 'fetch_error_text_one_line_no_command' ($deadSum -notmatch '[^\x20-\x7E]' -and $deadStop -ge 0 -and
        @($saidDead[0..($deadStop - 1)] | Where-Object { $_.StartsWith('::') -and -not $_.StartsWith('::warning title=') -and -not $_.StartsWith('::error title=') }).Count -eq 0 -and
        @($saidDead | Where-Object { $_ -like '::notice title=fake*' }).Count -eq 0 -and "$saidDead" -match 'fake') ($saidDead -replace '^::', ': :')
    # Verweis zeigt auf anderen Stand: ohne Kennung rot ("is now"); mit Kennung wird der Kopf der Anfrage gerechnet (Verhaltensaenderung).
    Check 'fetch_ref_other_state_red' ($otherRedR.R.Conclusion -eq 'failure' -and $otherRedR.Log -ceq 'id,ref,id,ref' -and
        $otherRedR.R.Summary -match 'is now [0-9a-f]{40} instead of [0-9a-f]{40}') "$($otherRedR.Log) $($otherRedR.R.Summary)"
    Check 'fetch_ref_other_state_commit_id_present' ($otherIdR.R.Conclusion -eq 'success' -and $otherIdR.R.Zone -ceq 'CLAUDE.md' -and $otherIdR.Log -ceq 'id') "$($otherIdR.Log) $($otherIdR.R.Summary)"
    # Echter Fehlschlag von git (Aufruf oben): Exit-Code und genau eine Zeile.
    Check 'fetch_git_failure_is_one_line' (-not $realFail.Ok -and $realFail.Message -cmatch '^exit [1-9][0-9]*: \S[^\r\n]*\z') $realFail.Message
    # Zweiter Versuch: Der erste Durchgang scheitert an beiden Wegen, der zweite holt per Kennung (drei Aufrufe).
    Check 'fetch_second_attempt' ($flakyR.R.Conclusion -eq 'success' -and $flakyR.Log -ceq 'id,ref,id') "$($flakyR.Log) $($flakyR.R.Summary)"
    Check 'kopf_nicht_ausgecheckt' ("$(& git -C $main rev-parse HEAD)".Trim() -ne $head) $null
} finally { Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue }

# Kodierung der Workflow-Befehle: Zeilenumbruch und % immer, : und , nur in Eigenschaften.
Check 'command_value_encoding' ((ConvertTo-RuleCommandValue "a:b,c`n50%" -Property) -ceq 'a%3Ab%2Cc%0A50%25' -and (ConvertTo-RuleCommandValue "a:b,c`r`n") -ceq 'a:b,c%0D%0A') $null

# Lauf nur von main: sonst kaemen Skript und Zonen-Liste aus dem gewaehlten Zweig.
$script:patched = @()
$err = try { Invoke-RuleWorkflow -Repo 'example/repo' -Ref 'refs/heads/feat/x' -Number '7' -HeadSha ('a' * 40) -CheckRunId '1' -Patch $patch; $null } catch { "$_" }
Check 'run_not_from_main_throws_without_patch' ($err -match 'refs/heads/main' -and $script:patched.Count -eq 0) $err

# --- rules.yml: kein Code der Anfrage, enge Rechte -------------------------------------------------------------------------
$wf = [System.IO.File]::ReadAllText((Join-Path $Root '.github/workflows/rules.yml'), $u8)
$on = [regex]::Match($wf, '(?ms)^on:\s*\n(.*?)(?=^\S)').Groups[1].Value
Check 'trigger_only_pull_request_target_on_main' (@([regex]::Matches($on, '(?m)^  [a-z_]+:')).Count -eq 1 -and $on -match '(?m)^  pull_request_target:' -and
    $on -match '(?m)^    types: \[opened, synchronize, reopened, edited\]\s*$' -and $on -match '(?m)^    branches: \[main\]\s*$') $on
# Die Actions-Policy erlaubt pull_request_target nur fuer rules.yml; ob sie die Sperre auch fuer andere Ablaeufe aufhebt, sagt die
# Doku nicht. Darum nennt keine andere Ablauf-Datei das Ereignis ausserhalb eines Kommentars (jede Schreibweise von on: zaehlt).
$namesTarget = { param([string]$Yaml) (($Yaml -split "`n" | ForEach-Object { $_ -replace '(^|\s)#.*$', '' }) -join "`n") -match '\bpull_request_target\b' }
# -Force: pwsh unter Linux uebergeht sonst Dateien mit Punkt am Anfang (.x.yml).
$filesNaming = { param([string]$Dir) @(Get-ChildItem $Dir -File -Force | Where-Object { $_.Extension -in '.yml', '.yaml' } |
    Where-Object { & $namesTarget ([System.IO.File]::ReadAllText($_.FullName, $u8)) }) }
$targetFiles = & $filesNaming (Join-Path $Root '.github/workflows')
$dotDir = Join-Path ([IO.Path]::GetTempPath()) ('rules_dot_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force $dotDir | Out-Null
try {
    [System.IO.File]::WriteAllText((Join-Path $dotDir '.x.yml'), "on: pull_request_target`n", $u8)
    if ($IsWindows) { (Get-Item -Force (Join-Path $dotDir '.x.yml')).Attributes = 'Hidden' }
    $dotFound = @(& $filesNaming $dotDir).Name
} finally { Remove-Item -Recurse -Force $dotDir -ErrorAction SilentlyContinue }
# Die Actions-Policy (config/process.json github_exceptions.actions_policies) erlaubt das Ereignis nur fuer ihre Ziel-Dateien.
$policyTargets = @($def.github_exceptions.actions_policies | Where-Object { $_.event -ceq 'pull_request_target' } | ForEach-Object target)
Check 'only_rules_yml_triggers_pull_request_target' ($targetFiles.Count -eq 1 -and $targetFiles[0].Name -eq 'rules.yml' -and $dotFound -ceq '.x.yml' -and
    $policyTargets.Count -eq 1 -and $policyTargets[0] -ceq ".github/workflows/$($targetFiles[0].Name)" -and
    (& $namesTarget "on: [push, pull_request_target]") -and (& $namesTarget "on:`n  pull_request_target:`n    branches: [main]") -and
    -not (& $namesTarget "# nie pull_request_target`non: push # kein pull_request_target")) @($targetFiles.Name)
# Ein Job mit if: endete bei falscher Bedingung als skipped und ueberdeckte das Ergebnis am selben Kopf.
Check 'job_named_rule_changes_without_condition' ($wf -match '(?m)^    name: rule-changes\s*$' -and @($def.github_gate) -ccontains 'rule-changes' -and $wf -notmatch '(?m)^\s+if:') $null
Check 'new_push_cancels_old_run' ($wf -match 'group: rules-\$\{\{ github\.event\.pull_request\.number \}\}' -and $wf -match '(?m)^  cancel-in-progress: true\s*$') $null
Check 'workflow_ohne_rechte_job_nur_lesen_und_checks' ($wf -match '(?m)^permissions: \{\}' -and $wf -match '(?m)^      contents: read\s*$' -and $wf -match '(?m)^      checks: write\s*$' -and
    @([regex]::Matches($wf, '(?m)^      [a-z-]+: (read|write)\b')).Count -eq 2) $null
Check 'checkout_ohne_ref_und_ohne_zugang' ($wf -notmatch '(?m)^\s+ref:' -and $wf -match 'persist-credentials: false' -and @([regex]::Matches($wf, 'uses: ')).Count -eq 1) $null
Check 'keine_schluessel' ($wf -notmatch 'secrets\.') $null
$run = [regex]::Match($wf, '(?ms)^        run: \|\s*\n(.*)$').Groups[1].Value
Check 'werte_der_anfrage_nur_ueber_env' ($run -and $run -notmatch '\$\{\{' -and $wf -match 'HEAD_SHA: \$\{\{ github\.event\.pull_request\.head\.sha \}\}' -and
    $wf -match 'PR_NUMBER: \$\{\{ github\.event\.pull_request\.number \}\}' -and $wf -match 'CHECK_RUN_ID: \$\{\{ job\.check_run_id \}\}' -and
    $wf -match 'RUN_REF: \$\{\{ github\.ref \}\}' -and $run -match 'Invoke-RuleWorkflow' -and $run -match '-SummaryFile \$env:GITHUB_STEP_SUMMARY') $run
Check 'job_name_compute_rule_changes' ($wf -match '(?m)^  compute-rule-changes:') $null
$ignores = @(Get-ChildItem (Join-Path $Root '.github/workflows') -File -Force | Where-Object { $_.Extension -in '.yml', '.yaml' } | Where-Object { [System.IO.File]::ReadAllText($_.FullName, $u8) -match 'zizmor: ignore\[dangerous-triggers\]' })
Check 'zizmor_vermerk_nur_hier_und_einmal' ($ignores.Count -eq 1 -and $ignores[0].Name -eq 'rules.yml' -and @([regex]::Matches($wf, 'zizmor: ignore')).Count -eq 1) @($ignores.Name)
Check 'keine_zizmor_konfiguration' (-not (Test-Path (Join-Path $Root 'zizmor.yml')) -and -not (Test-Path (Join-Path $Root '.github/zizmor.yml'))) $null

if ($script:failed) { Write-Host "rule_changes_test: $($script:failed) rot" -ForegroundColor Red } else { Write-Host 'rule_changes_test: gruen' -ForegroundColor Green }
exit $script:failed
