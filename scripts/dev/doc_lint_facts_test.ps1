#Requires -Version 7.6
# gate: manual (wartet auf das Einhaengen in doc_lint und locale_lint)
# Test von scripts/lib/doc_lint_facts.ps1 (Doku nennt nur Existierendes): je Regel mindestens ein roter und ein gruener Fall in
# einem Wegwerf-Baum. Gruen sind auch die Durchlass-Faelle: Knopf-Text in Katalog und Site umbenannt, zwei gleiche Katalog-
# Texte zu einem Schluessel zusammengelegt, ein gesperrter Begriff in Katalog und Site zugleich ersetzt.
# Aufruf: .\scripts\dev\doc_lint_facts_test.ps1     Exit-Code = Anzahl roter Faelle. Kein Docker, kein Netz.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\doc_lint_facts.ps1')
. (Join-Path $PSScriptRoot 'lib\doc_lint_fixture.ps1')

# Rule <Funktion> <Name> <Anzahl> <Dateien> [<Teil der Meldung>]
function Rule([string]$Fn, [string]$Name, [int]$Want, [hashtable]$Files, [string]$Says = '') {
    $all = @{ 'README.md' = "x`n" }; foreach ($k in $Files.Keys) { $all[$k] = $Files[$k] }
    Invoke-DocCase "${Fn}: $Name" $Want $all $Says ([scriptblock]::Create("param(`$r) $Fn `$r"))
}

# --- Korpus ------------------------------------------------------------------------------------------------------
Invoke-DocCase 'Korpus: Site, README, docs und Regeln dabei, erzeugte Kataloge und Worktrees nicht' 0 @{
    'README.md' = 'x'; 'AGENTS.md' = 'x'; 'docs/package-contract.md' = 'x'; 'docs/site/content/docs/a.md' = 'x'; 'docs/fn_catalog.md' = 'x'   # lint-ignore: Fixture-Pfad
    '.claude/rules/r.md' = 'x'; '.claude/worktrees/w/CLAUDE.md' = 'x'; 'packages/p/CLAUDE.md' = 'x' } '' {   # lint-ignore: Fixture-Pfad
    param($r)
    $got = (@(Get-DocCorpus $r) | Sort-Object) -join ','
    $want = (@('README.md', 'AGENTS.md', 'docs/package-contract.md', 'docs/site/content/docs/a.md', '.claude/rules/r.md', 'packages/p/CLAUDE.md') | Sort-Object) -join ','   # lint-ignore: Fixture-Pfad
    if ($got -ne $want) { "Korpus: $got" }
}

# --- Befehle -----------------------------------------------------------------------------------------------------
$cli = @{
    'provisioning/templates/lifeagents.tpl' = "case `"`$cmd`" in`n  update)`n    update_cli `"`$@`"`n    ;;`n  config)`n    config_cli `"`$@`"`n    ;;`n  reconfigure)`n    reconfigure_cli `"`$@`"`n    ;;`n  help|--help)`n    usage`n    ;;`n  *)`n    ;;`nesac`n"
    'provisioning/lib/config_cli.sh'      = "config_cli() {`n  local verb=`"`$1`"`n  case `"`$verb`" in`n    list) a ;;`n    set|reset)`n      case `"`$2`" in x) ;; esac`n      ;;`n    help|-h) ;;`n    *) ;;`n  esac`n}`n"
    'provisioning/lib/update.sh'          = "update_cli() {`n  case `"`${1:-}`" in --help|-h) ;; esac`n}`n"
    'provisioning/lib/reconfigure_cli.sh' = "reconfigure_cli() {`n  case `"`$target`" in`n    core) ;;`n    *) ;;`n  esac`n}`n"
    'packages/finance/manifest.json'      = '{}'
}
Rule 'Get-CliVerbIssues' 'bekannte Befehle' 0 ($cli + @{ 'README.md' = "``lifeagents update``, ``sudo lifeagents config set model x``, ``lifeagents reconfigure finance``, ``lifeagents help```n" })
Rule 'Get-CliVerbIssues' 'Verb gibt es nicht' 1 ($cli + @{ 'README.md' = "``lifeagents upgrade```n" }) 'upgrade'
Rule 'Get-CliVerbIssues' 'Unterbefehl im Code-Block gibt es nicht' 1 ($cli + @{ 'README.md' = "``````bash`nsudo lifeagents config show`n```````n" }) 'config show'
Rule 'Get-CliVerbIssues' 'reconfigure mit unbekanntem Paket' 1 ($cli + @{ 'README.md' = "``lifeagents reconfigure garten```n" }) 'garten'
Rule 'Get-CliVerbIssues' 'Prosa und fremder Befehl zaehlen nicht' 0 ($cli + @{ 'README.md' = "Bei lifeagents ein Konto. ``docker compose -p lifeagents ps```n" })

$host2 = $cli + @{ 'provisioning/setup.sh' = "cmd=`"x`"`ncase `"`${1:-}`" in`n  wizard-url) a ;;`n  *) b ;;`nesac`n" }
Rule 'Get-CliVerbIssues' 'Verb des Rechner-Befehls' 0 ($host2 + @{ 'README.md' = "``lifeagents wizard-url```n" })

# --- Namen -------------------------------------------------------------------------------------------------------
$names = @{
    'scripts/db_test.ps1'      = "function Get-Thing { }`n"
    'scripts/size_lint.ps1'    = "Get-ChildItem`n"
    'packages/p/db/R__fn_a.sql' = "CREATE OR REPLACE FUNCTION p.fn_a() RETURNS int`n"   # lint-ignore: Fixture-Pfad
    '.pre-commit-config.yaml'  = "      - id: suite-cases-test`n"
}
Rule 'Get-NameIssues' 'vorhandene Namen' 0 ($names + @{ 'README.md' = "``db_test``, size_lint, suite_cases_test, ``Get-Thing``, ``Get-ChildItem``, p.fn_a, ``fn_resolve_*``, Start-App`n" })
Rule 'Get-NameIssues' 'toter Lint, Test, Skript, Funktion, fn' 5 ($names + @{ 'README.md' = "weg_lint und alt_test, ``setup_old.sh``, ``Get-Gone``, fn_gone`n" }) 'fn_gone'
Rule 'Get-NameIssues' 'toter Name im Shell-Kommentar' 1 ($names + @{ 'provisioning/lib/a.sh' = "# siehe weg_lint`nx=weg_lint`n" }) 'a.sh:1'
Rule 'Get-NameIssues' 'eingefrorene Migration zaehlt nicht' 0 ($names + @{ 'packages/p/db/migrations/V001__x.sql' = "-- fn_gone`n" })   # lint-ignore: Fixture-Pfad

Rule 'Get-NameIssues' 'fn_-Datei, lint-aehnliche fn, erzeugtes Skript, Name als Text im Code' 0 ($names + @{
    'docs/fn_catalog.md' = 'x'; 'packages/p/db/R__fn_b.sql' = "CREATE FUNCTION p.fn_b_lint() RETURNS int`n"   # lint-ignore: Fixture-Pfad
    'scripts/gen.ps1' = "`$f = 'run_x.sh'; `$n = 'zz_test'`n"; 'README.md' = "``fn_catalog``, fn_b_lint, run_x.sh, zz_test`n" })   # lint-ignore: Fixture-Pfad

Rule 'Get-NameIssues' 'Kompositum, Pfad-Ende im Code, SQL-Literal' 0 ($names + @{
    'scripts/gen.sh' = "W=/tmp/upd_test; cp x `"`$d/provision.sh`"`n"; 'tests/db/p/t.sql' = "SELECT 'zz_test';`n"   # lint-ignore: Fixture-Pfad
    'README.md' = "Stub-provision.sh, upd_test, zz_test`n" })

# --- Textschluessel ----------------------------------------------------------------------------------------------
$keys = @{
    'packages/core/locales/de.json' = '{ "core.help.intro": "x" }'
    'packages/core/manifest.json'   = '{ "config": { "general": { "docs_base_url": {} } } }'
    'packages/core/workflows/abc-core.cron_run.test_harness.json' = '{}'   # lint-ignore: Fixture-Pfad
}
Rule 'Get-TextKeyIssues' 'Schluessel, Einstellung, Praefix, Workflow' 0 ($keys + @{ 'README.md' = "``core.help.intro``, ``core.general.docs_base_url``, ``core.help.*``, ``core.cron_run.test_harness``, ``core.callback_handlers_init.sql```n" })
Rule 'Get-TextKeyIssues' 'Schluessel gibt es nicht' 1 ($keys + @{ 'README.md' = "``core.help.outro```n" }) 'core.help.outro'

Rule 'Get-TextKeyIssues' 'Tabellen-Spalte ist kein Schluessel' 0 ($keys + @{ 'packages/core/db/migrations/V001__x.sql' = "CREATE TABLE IF NOT EXISTS core.config (x int);`n"; 'README.md' = "``core.config.value```n" })   # lint-ignore: Fixture-Pfad

# --- Knopf-Namen -------------------------------------------------------------------------------------------------
$btn = @{ 'packages/core/locales/de.json' = '{ "core.hitl.btn_book": "✅ Buchen", "core.x.intro": "Tippe auf „Buchen“.", "core.y.button": "Zu {name}" }' }
Rule 'Get-ButtonNameIssues' 'Knopf stimmt, mit Emoji und Platzhalter' 0 ($btn + @{ 'docs/site/content/docs/a.md' = ('Tippe auf „✅ Buchen“ oder drück „Zu Muster“.' + "`n") })   # lint-ignore: Fixture-Pfad
Rule 'Get-ButtonNameIssues' 'Knopf in der Site gibt es nicht' 1 ($btn + @{ 'docs/site/content/docs/a.md' = ('Der Knopf „Verbuchen“ bleibt.' + "`n") }) 'Verbuchen'   # lint-ignore: Fixture-Pfad
Rule 'Get-ButtonNameIssues' 'Knopf im Katalog gibt es nicht' 1 @{ 'packages/core/locales/de.json' = '{ "core.hitl.btn_book": "Buchen", "core.x": "Tippe auf „Bestätigen“." }' } 'Bestätigen'
Rule 'Get-ButtonNameIssues' 'Beispiel-Satz zum Schreiben ist kein Knopf' 0 ($btn + @{ 'docs/site/content/docs/a.md' = ('Tippe auf „Buchen“, danach schreib mir „pausieren“.' + "`n") })   # lint-ignore: Fixture-Pfad
Rule 'Get-ButtonNameIssues' 'Durchlass: Knopf in Katalog und Site umbenannt' 0 @{ 'packages/core/locales/de.json' = '{ "core.hitl.btn_book": "Eintragen" }'; 'docs/site/content/docs/a.md' = ('Tippe auf „Eintragen“.' + "`n") }   # lint-ignore: Fixture-Pfad

Rule 'Get-ButtonNameIssues' 'Beschriftung ohne btn im Schluessel, Platzhalter, Anfang, Frage-Beispiel' 0 @{
    'packages/core/locales/de.json' = '{ "core.ui.next": "Weiter", "core.x": "Tippe auf „{verb}“.", "core.m.btn_first": "Zuerst: {label}" }'
    'docs/site/content/docs/a.md' = ('Tippe auf „Weiter“ oder „Zuerst: …“; du tippst „Wie steht es?“ einfach ein.' + "`n") }   # lint-ignore: Fixture-Pfad
Rule 'Get-ButtonNameIssues' 'ein Hilfetext ist keine Beschriftung' 1 @{ 'packages/core/locales/de.json' = '{ "core.a": "Buchen geht hier nicht." }'; 'docs/site/content/docs/a.md' = ('Tippe auf „Buchen geht hier nicht“.' + "`n") }   # lint-ignore: Fixture-Pfad
Rule 'Get-ButtonNameIssues' 'ein Ausruf mit Satzzeichen ist keine Beschriftung' 1 @{ 'packages/core/locales/de.json' = '{ "core.a": "Alles klar!" }'; 'docs/site/content/docs/a.md' = ('Tippe auf „Alles klar“.' + "`n") }   # lint-ignore: Fixture-Pfad

# --- Paragraf-Verweise -------------------------------------------------------------------------------------------
$sec = @{ 'docs/package-contract.md' = "## 3. A`n### 3.11 Texte`nsiehe §3.11`n"; '.claude/skills/feature/SKILL.md' = "## 4. Bauen`nzurueck zu §4`n" }
Rule 'Get-SectionRefIssues' 'mit Datei bzw. Skill' 0 ($sec + @{ 'README.md' = "``docs/package-contract.md`` §3.11, (package-contract §3), ``/feature`` §4, § 2303 BGB, §14 EStG`n" })
Rule 'Get-SectionRefIssues' 'ohne Datei' 1 ($sec + @{ 'README.md' = "Vertrag §3.11`n" }) 'ohne Datei'
Rule 'Get-SectionRefIssues' 'Abschnitt gibt es nicht' 2 ($sec + @{ 'README.md' = "``docs/package-contract.md`` §3.99 und ``/feature`` §9`n" }) '§3.99'

Rule 'Get-SectionRefIssues' 'Skill-Schritt als Abschnitt.Punkt' 0 @{ '.claude/skills/lead/SKILL.md' = "## 3. A`n1. eins`n2. zwei`n"; 'README.md' = "``/lead`` §3.2`n" }
Rule 'Get-SectionRefIssues' 'Datei weiter vorn im Satz gilt nicht' 1 ($sec + @{ 'README.md' = "``/feature`` baut es, sonst steht es in §9.`n" }) 'ohne Datei'
Rule 'Get-SectionRefIssues' 'eigene Datei: Ueberschrift n.m' 0 @{ 'docs/reference/a.md' = "### 3.12 X`nsiehe §3.12`n" }   # lint-ignore: Fixture-Pfad
Rule 'Get-SectionRefIssues' 'eigene Datei: Abschnitt n, Listenpunkt m' 0 @{ '.claude/skills/lead/SKILL.md' = "## 3. A`n1. eins`nsiehe §3.1`n" }   # lint-ignore: Fixture-Pfad
Rule 'Get-SectionRefIssues' 'genannte Datei ausserhalb der Skills: Listenpunkt' 0 @{ 'docs/reference/a.md' = "## 3. A`n1. eins`n"; 'README.md' = "``docs/reference/a.md`` §3.1`n" }   # lint-ignore: Fixture-Pfad
Rule 'Get-SectionRefIssues' 'weder Ueberschrift noch Punkt im Abschnitt' 1 @{ '.claude/skills/lead/SKILL.md' = "## 3. A`n1. eins`n## Andere`n2. zwei`nsiehe §3.2`n" } '§3.2'   # lint-ignore: Fixture-Pfad

# --- Laufzeit-Pfade ----------------------------------------------------------------------------------------------
$paths = @{ 'provisioning/lib/a.sh' = "D=/etc/lifeagents`nf=`"/etc/lifeagents/`${pkg}.env`"`ng=/var/lib/lifeagents-backup`n" }
Rule 'Get-RuntimePathIssues' 'Pfade aus provisioning' 0 ($paths + @{ 'README.md' = "``/etc/lifeagents/<pkg>.env`` und ``/var/lib/lifeagents-backup/```n" })
Rule 'Get-RuntimePathIssues' 'falscher Pfad' 1 ($paths + @{ 'README.md' = "``/var/backups/lifeagents```n" }) '/var/backups/lifeagents'

Rule 'Get-RuntimePathIssues' 'Pfad aus Variable und Name, Platzhalter im Namen' 0 @{
    'provisioning/lib/a.sh' = "S=`"`${D:-/etc/lifeagents}/state-file`"`nB=/var/lib/x/backups`nf=`"`$B/pre-`$v.dump`"`ne=`"/etc/lifeagents/`${pkg}.env`"`n"
    'packages/career/manifest.json' = '{}'; 'README.md' = "``/etc/lifeagents/state-file``, ``/var/lib/x/backups/pre-<version>.dump``, ``/etc/lifeagents/career.env```n" }

# --- Gate-Stufen -------------------------------------------------------------------------------------------------
$hooks = @{ '.pre-commit-config.yaml' = "default_stages: [pre-commit]`nrepos:`n  - hooks:`n      - id: doc-lint`n      - id: ps-lint`n        stages: [manual]`n      - id: privacy`n        stages: [pre-push]`n" }
Rule 'Get-HookStageIssues' 'Stufen stimmen' 0 ($hooks + @{ 'README.md' = "``ps_lint`` (manual stage), ``doc-lint`` ist commit-stage, ``privacy`` laeuft pre-push.`n" })
Rule 'Get-HookStageIssues' 'Stufe falsch' 2 ($hooks + @{ 'README.md' = "``ps-lint`` (Stufe commit)`nDer Haken ``doc_lint`` (manual) hier.`n" }) 'ps-lint'

Rule 'Get-HookStageIssues' 'Aussage ueber etwas anderes im selben Satz' 0 ($hooks + @{ 'README.md' = "(``doc-lint``); the slow ones sit in stage manual`n``privacy`` beim Push bzw. in der Stufe manual`n" })

# --- Offenes -----------------------------------------------------------------------------------------------------
Rule 'Get-OpenItemIssues' 'Offen-Marke' 1 @{ 'README.md' = "**Offen:** noch bauen`n" } 'Backlog'
Rule 'Get-OpenItemIssues' 'offen als Wort' 0 @{ 'README.md' = "Die Frage ist offen. Offene Punkte: keine.`n" }

# --- Hand-Listen -------------------------------------------------------------------------------------------------
$lists = @{
    'packages/core/db/migrations/R__fn_pkg_purge_data.sql' = "DELETE FROM core.config`nDELETE FROM core.services`n"
    'packages/estate/manifest.json' = '{ "callback_handlers": { "est": {} } }'
}
$core = { param($purge, $cb) "- **Uninstall:** x in Finalizer-Reihenfolge — $purge; Paket-Tabellen fallen.`n- **Geschwister-Registries:** y. Konsumenten: $cb. Tests ``a``.`n" }
Rule 'Get-ListIssues' 'Listen gleich' 0 ($lists + @{ 'docs/reference/core.md' = (& $core '`config` → `core.services`' 'estate `est:` → x') })
Rule 'Get-ListIssues' 'Eintrag fehlt und ist zuviel' 2 ($lists + @{ 'docs/reference/core.md' = (& $core '`config` → `weg`' 'estate `est:` → x') }) 'services'
Rule 'Get-ListIssues' 'Liste durch Verweis ersetzt' 0 ($lists + @{ 'docs/reference/core.md' = (& $core 'Reihenfolge im fn-Kopf' 'Manifest-Block') })
Rule 'Get-ListIssues' 'Anker der Liste weg' 2 ($lists + @{ 'docs/reference/core.md' = "x`n" }) 'nicht gefunden'

# --- Doppelte Saetze ---------------------------------------------------------------------------------------------
$long = 'Dieser Satz hat mehr als zwölf Wörter und steht deshalb nur an genau einer Stelle der Doku.'
Rule 'Get-DuplicateSentenceIssues' 'Satz in zwei Dateien' 1 @{ 'README.md' = "$long`n"; 'docs/reference/a.md' = "- Vorher kurz. $long`n" } 'docs/reference/a.md'   # lint-ignore: Fixture-Pfad
Rule 'Get-DuplicateSentenceIssues' 'kurzer Satz und Code-Block' 0 @{ 'README.md' = "Kurz und knapp.`n``````text`n$long`n```````n"; 'docs/reference/a.md' = "Kurz und knapp.`n``````text`n$long`n```````n" }   # lint-ignore: Fixture-Pfad

# --- JSON-Kommentare ---------------------------------------------------------------------------------------------
Rule 'Get-JsonCommentIssues' 'Verlauf im _comment' 1 @{ 'tests/agent/a.json' = "{`n  `"_comment`": `"neu seit dem Umbau`"`n}`n" } 'a.json:2'   # lint-ignore: Fixture-Pfad
$many = @(1..260 | ForEach-Object { "  `"_comment$_`": `"Fall $_`"," }) -join "`n"
Rule 'Get-JsonCommentIssues' 'gleicher Text zweimal und Fund hinter der ersten Teilmenge' 2 @{ 'tests/agent/a.json' = "{`n$many`n  `"_comment_a`": `"neu seit dem Umbau`",`n  `"_comment_b`": `"neu seit dem Umbau`"`n}`n" } 'a.json:263'   # lint-ignore: Fixture-Pfad
Rule 'Get-JsonCommentIssues' 'sachlicher _comment' 0 @{ 'tests/agent/a.json' = "{`n  `"_comment`": `"Prueft den leeren Bestand`"`n}`n" }   # lint-ignore: Fixture-Pfad

# --- Katalog-Dubletten, Farbwoerter, Begriffe --------------------------------------------------------------------
Rule 'Get-DuplicateTextIssues' 'gleicher Text unter zwei Schluesseln' 1 @{ 'packages/core/locales/de.json' = '{ "core.a": "Das hat leider nicht geklappt.", "core.b": "Das hat leider nicht geklappt." }' } 'core.b'
Rule 'Get-DuplicateTextIssues' 'Durchlass: zu einem Schluessel zusammengelegt; kurze und fallback-Texte' 0 @{ 'packages/core/locales/de.json' = '{ "core.a": "Das hat leider nicht geklappt.", "core.a.fallback": "Das hat leider nicht geklappt.", "core.c": "Abbrechen", "core.d": "Abbrechen" }' }
Rule 'Get-ColorWordIssues' 'Farbwort im Katalog' 1 @{ 'packages/core/locales/de.json' = '{ "core.a": "Tippe auf den grünen Knopf." }' } 'grünen'
Rule 'Get-ColorWordIssues' 'ohne Farbwort' 0 @{ 'packages/core/locales/de.json' = '{ "core.a": "Rotation und Grundstück." }' }
$gl = @{ 'config/glossary.json' = '{ "terms": [ { "use": "dein Assistent", "not": ["der Bot", "den Bot"], "lang": "de" } ] }' }
Rule 'Get-GlossaryIssues' 'gesperrter Begriff in Katalog und Site' 2 ($gl + @{ 'packages/core/locales/de.json' = '{ "core.a": "Der Bot antwortet." }'; 'docs/site/content/docs/a.md' = "Frag den Bot.`n" }) 'dein Assistent'   # lint-ignore: Fixture-Pfad
Rule 'Get-GlossaryIssues' 'Durchlass: in beiden ersetzt; Botschaft und en zaehlen nicht' 0 ($gl + @{ 'packages/core/locales/de.json' = '{ "core.a": "Dein Assistent antwortet. Den Botschaftsbrief." }'; 'packages/core/locales/en.json' = '{ "core.a": "der Bot" }'; 'docs/site/content/docs/a.md' = "Frag deinen Assistenten.`n" })   # lint-ignore: Fixture-Pfad
Rule 'Get-GlossaryIssues' 'Begriffsliste fehlt' 1 @{} 'glossary'

Exit-DocCases
