#Requires -Version 7.6
# =====================================================================================================
# agent_routing.ps1 — die eine Lese- + Pruef-Stelle fuer provides.agents[] aller Paket-Manifeste
#
# Das Routing-Wissen eines Pakets lebt in seinen provides.agents-Objekten {name, router_description, order,
# fallback_for?, audience?} — der Core-Prompt kennt kein Paket. Diese Funktion liefert die nach order sortierte Routing-
# Liste (ohne 'orchestrator' = der Router routet nicht zu sich selbst) und die Verstoesse gegen den Vertrag:
#   (a) jeder Agent ausser 'orchestrator' hat eine nicht-leere router_description;
#   (b) jedes agent.<x> in einer router_description ist ein deklarierter Agent irgendeines Manifests.
#       Gehoert <x> per Namens-Konvention (x == <pkg> oder <pkg>_…) zu einem vorhandenen Paket, ist ein
#       unbekannter Name ein Tippfehler -> Fehler; ebenso, wenn er einem deklarierten Agenten- oder vorhandenen
#       Paketnamen bis auf <= 2 Zeichen gleicht (Levenshtein; faengt agent.monitr / agent.finnce_advisor). Sonst verweist der Text auf
#       ein abwesendes (optionales, docs/package-contract.md §4.2) Paket -> nur Warnung
#       (ein Repo ohne beliebiges Domaenen-Paket bleibt baubar; zur Laufzeit meldet der Verteiler "nicht installiert");
#   (c) fallback_for ist eine Liste aus $AgentFallbackKinds, nicht am 'orchestrator', und jede Art
#       beansprucht hoechstens ein Agent ueber alle Pakete;
#   (d) audience ist adults (Default) oder all (Kinder-Sicht, Tor in agent.sub_dispatch_agent);
#   (e) runtime auf oberster Ebene des Manifests fehlt (n8n) oder ist kern (die Agenten laufen in provisioning/kern).
# Konsumenten: build.ps1 ($AgentRoutingList -> throw bei Verstoss), contract_lint.ps1 Check 19 (freundliche
# Meldung + synthetische Negativ-Asserts) und die Test-Treiber ueber scripts/dev/test_n8n_state.ps1
# Get-TestRouteAgent (kein Paket im Treiber).
# Laden ohne Abhaengigkeiten (Manifest-JSON rein, Objekte raus), damit der Lint sie dot-sourcen kann. Am Ende dazu Add-AgentReplyNodes
# (feste Antwort nach einer Karte); nur dieser Aufruf braucht build_helpers.ps1.
# =====================================================================================================

# Erlaubte fallback_for-Arten (geschlossene Liste; eine neue Art = bewusster Diff hier + Satz in
# Get-AgentFallbackSentence + Core-Prompt-Regel).
$AgentFallbackKinds = @('attachment')

# Levenshtein-Abstand (klein, abhaengigkeitsfrei) — trennt Tippfehler von Verweisen auf abwesende Pakete.
function Get-EditDistance([string]$A, [string]$B) {
    $prev = 0..$B.Length
    for ($i = 1; $i -le $A.Length; $i++) {
        $cur = @($i) + @(0) * $B.Length
        for ($j = 1; $j -le $B.Length; $j++) {
            $cost = if ($A[$i - 1] -eq $B[$j - 1]) { 0 } else { 1 }
            $cur[$j] = [Math]::Min([Math]::Min($cur[$j - 1] + 1, $prev[$j] + 1), $prev[$j - 1] + $cost)
        }
        $prev = $cur
    }
    return $prev[$B.Length]
}

# Der feste englische Satz, den der Orchestrator-Build an die Tool-Beschreibung des
# Fallback-Agenten haengt — eine Formulierung, Core-generisch.
function Get-AgentFallbackSentence([string]$Kind) {
    switch ($Kind) {
        'attachment' { return 'Default recipient for an attachment marker whose document type stays unclear from caption and conversation.' }
        default      { throw "agent_routing: keine Satz-Vorlage fuer fallback_for-Art '$Kind'." }
    }
}

# Die Eingabe von Get-AgentRouting: alle packages/*/manifest.json als @{ Path; Json }, nach Pfad sortiert.
# Encoding lokal (UTF-8 ohne BOM) — die Funktion darf sich nicht auf ein $Utf8NoBom des Aufrufers verlassen
# (Umlaute in router_description). contract_lint liest bewusst ueber sein eigenes Read-Manifest (sammelt ein
# unlesbares Manifest als Lint-Fehler, statt zu werfen).
function Get-PackageManifest([string]$RepoRoot) {
    $enc = New-Object System.Text.UTF8Encoding($false)
    return @(Get-ChildItem (Join-Path $RepoRoot 'packages\*\manifest.json') | Sort-Object FullName | ForEach-Object {
        @{ Path = "packages/$($_.Directory.Name)/manifest.json"; Json = ([System.IO.File]::ReadAllText($_.FullName, $enc) | ConvertFrom-Json) }
    })
}

# Get-OnboardingSectionKeys — die Sektions-Keys eines Pakets in Reihenfolge (ord) aus packages/<pkg>/onboarding/
# sections.json, fuer Tool-Beschreibungen (tool_set_onboarding_section): die Liste wird abgeleitet, nie abgetippt
# (eine abgetippte Liste verliert Keys). Fehlt die Datei -> throw.
# -NonGatingOnly: nur die Sektionen mit "gates_advisor": false (offen sperren sie den Berater-Eingang nicht, z. B.
# der Monats-Check; fehlt das Feld = sperrt) -> build-fixe Ausnahmeliste des Onboarding-Gates im Berater.
function Get-OnboardingSectionKeys([string]$RepoRoot, [string]$Package, [switch]$NonGatingOnly) {
    $f = Join-Path $RepoRoot "packages\$Package\onboarding\sections.json"
    if (-not (Test-Path $f)) { throw "Get-OnboardingSectionKeys: $f fehlt" }
    $enc = New-Object System.Text.UTF8Encoding($false)
    $secs = @(([System.IO.File]::ReadAllText($f, $enc) | ConvertFrom-Json) | Sort-Object ord)
    if ($NonGatingOnly) { $secs = @($secs | Where-Object { $_.PSObject.Properties.Name -contains 'gates_advisor' -and $_.gates_advisor -eq $false }) }
    return @($secs | ForEach-Object { [string]$_.key })
}

# Listen im Chat eines Pakets (Manifest-Block chat_lists, docs/package-contract.md §3.13) fuer die Werkzeug-Beschreibung von
# agent.tool_show_list: je Liste {key, description}, nach ord. Kein Block -> leere Liste.
function Get-ChatListCatalog([string]$RepoRoot, [string]$Package) {
    $f = Join-Path $RepoRoot "packages\$Package\manifest.json"
    $enc = New-Object System.Text.UTF8Encoding($false)
    $cl = ([System.IO.File]::ReadAllText($f, $enc) | ConvertFrom-Json).chat_lists
    if ($null -eq $cl) { return @() }
    return @($cl.PSObject.Properties | Where-Object { $_.Name -ne '_comment' } |
        Sort-Object { [int]$_.Value.ord }, Name |
        ForEach-Object { [pscustomobject]@{ key = $_.Name; description = [string]$_.Value.description } })
}

# Onboarding-Reihenfolge der Pakete (Menue + Dispatch) — abgeleitet, nie deklariert: Pakete mit
# onboarding/sections.json; wer Daten/Dienste eines anderen Onboarding-Pakets konsumiert (consumes.reads
# '<schema>.<fn>', consumes.services '<pkg>:<dienst>'), kommt danach (dessen Daten liegen dann schon vor).
# Gleichstand: haushaltsweite Pakete vor persoenlichen (ein context_scopes-Eintrag mit scope per_user), dann Name.
# Zyklus -> throw. Core-Haushalt ist nicht dabei (Host-Sonderfall, steht immer vorn).
# Rueckgabe: @( [pscustomobject]@{ Package; Agent } ) in Onboarding-Reihenfolge (Agent = bare
# provides.onboarding.agent; contract_lint 11 erzwingt provides.onboarding <-> sections.json).
# Get-OnboardingPackageOrder liest das Repo; Get-OnboardingOrderFromManifests ist die reine Sortierung (Eingabe
# @{ Path; Json } nur der Pakete mit sections.json) — contract_lint 19b fuettert sie mit synthetischen Faellen.
function Get-OnboardingPackageOrder([string]$RepoRoot) {
    $withSections = @(Get-PackageManifest $RepoRoot | Where-Object {
        Test-Path (Join-Path $RepoRoot "packages\$(($_.Path -split '/')[1])\onboarding\sections.json") })
    return @(Get-OnboardingOrderFromManifests $withSections)
}

function Get-OnboardingOrderFromManifests([array]$Manifests) {
    $pk = @{}
    foreach ($m in $Manifests) {
        $dir = ($m.Path -split '/')[1]
        $perUser = $false
        if ($null -ne $m.Json.context_scopes) {
            foreach ($p in $m.Json.context_scopes.PSObject.Properties) {
                if ($p.Value -is [pscustomobject] -and [string]$p.Value.scope -eq 'per_user') { $perUser = $true }
            }
        }
        $pk[$dir] = @{ Json = $m.Json; PerUser = $perUser; Deps = @() }
    }
    foreach ($name in @($pk.Keys)) {
        $c = $pk[$name].Json.consumes
        $refs = @()
        if ($null -ne $c) {
            $refs += @($c.reads | Where-Object { $_ -match '^([a-z][a-z0-9_]*)\.' } | ForEach-Object { ($_ -split '\.')[0] })
            $refs += @($c.services | Where-Object { $_ -match '^([a-z][a-z0-9_]*):' } | ForEach-Object { ($_ -split ':')[0] })
        }
        $pk[$name].Deps = @($refs | Where-Object { $_ -ne $name -and $pk.ContainsKey($_) } | Sort-Object -Unique)
    }
    $order = @()
    while ($order.Count -lt $pk.Count) {
        $ready = @($pk.Keys | Where-Object { $order -notcontains $_ } | Where-Object {
            $deps = $pk[$_].Deps; @($deps | Where-Object { $order -notcontains $_ }).Count -eq 0 })
        if ($ready.Count -eq 0) {
            $rest = @($pk.Keys | Where-Object { $order -notcontains $_ } | Sort-Object)
            throw ("Onboarding-Reihenfolge: zyklische consumes-Abhaengigkeit zwischen " + ($rest -join ', '))
        }
        $order += @($ready | Sort-Object @{ Expression = { $pk[$_].PerUser } }, @{ Expression = { $_ } })[0]
    }
    return @($order | ForEach-Object {
        $onb = $pk[$_].Json.provides.onboarding
        [pscustomobject]@{ Package = $_; Agent = $(if ($null -ne $onb) { [string]$onb.agent } else { '' }) }
    })
}

# Onboarding-Plan-Schritt: die Berater-Domaenen mit "plan_step": true im Manifest-Block advisors, in
# Onboarding-Reihenfolge ihres Pakets (der Plan-Schritt steht im Menue hinter den Abschnitten seines Pakets).
# Rueckgabe: @( [pscustomobject]@{ Domain; Package; Agent (voll, agent.<x>); HandoffAgent (advisors.<domain>.handoff_agent,
# voll oder ''; Ziel von [Durchgehen] und Schalter fuer den Parameter handoff_tasks am Plan-Tool); ReadyKeys (Katalog-Keys
# <pkg>.plan_ready.<key> aus packages/<pkg>/locales/de.json = die Texte der fehlenden Mindestdaten) } ).
# Konsumenten: core.sub_send_onboarding_menu (Plan-Zeile + Knopf plan:<domain>) und agent.orchestrator (je Domain ein
# Dispatch-Arm 'Run plan <domain>' -> advisor_agent). plan_step in einem Paket ohne onboarding/sections.json -> throw.
function Get-AdvisorPlanStepList([string]$RepoRoot) {
    $enc = New-Object System.Text.UTF8Encoding($false)
    $order = @(Get-OnboardingPackageOrder $RepoRoot | ForEach-Object { $_.Package })
    $out = @()
    foreach ($m in (Get-PackageManifest $RepoRoot)) {
        $pkg = ($m.Path -split '/')[1]
        $adv = $m.Json.advisors
        if ($null -eq $adv) { continue }
        foreach ($p in $adv.PSObject.Properties) {
            if ($p.Name -eq '_comment' -or $p.Value.plan_step -ne $true) { continue }
            if ($order -notcontains $pkg) { throw "Get-AdvisorPlanStepList: advisors '$($p.Name)' ($pkg) hat plan_step, aber das Paket kein onboarding/sections.json" }
            $agent = [string]$p.Value.advisor_agent
            if ($agent -cnotmatch '^agent\.[a-z][a-z0-9_]*$') { throw "Get-AdvisorPlanStepList: advisors '$($p.Name)' ($pkg) ohne gueltigen advisor_agent" }
            $loc = Join-Path $RepoRoot "packages\$pkg\locales\de.json"
            $readyKeys = @()
            if (Test-Path $loc) {
                $readyKeys = @(([System.IO.File]::ReadAllText($loc, $enc) | ConvertFrom-Json).PSObject.Properties.Name |
                    Where-Object { $_ -like "$pkg.plan_ready.*" } | Sort-Object)
            }
            $handoff = [string]$p.Value.handoff_agent
            if ($handoff -and $handoff -cnotmatch '^agent\.[a-z][a-z0-9_]*$') { throw "Get-AdvisorPlanStepList: advisors '$($p.Name)' ($pkg) mit ungueltigem handoff_agent '$handoff'" }
            $out += [pscustomobject]@{ Domain = $p.Name; Package = $pkg; Agent = $agent; HandoffAgent = $handoff; ReadyKeys = $readyKeys; Ord = $order.IndexOf($pkg) }
        }
    }
    return @($out | Sort-Object Ord, Domain | Select-Object Domain, Package, Agent, HandoffAgent, ReadyKeys)
}

# Prompt-Abschnitt der Ziele fuer HANDOVER: <name>, fuer Core-Agenten: ihre Anweisungen nennen keine Paket-Agenten, darum entsteht die
# Liste beim Bau aus den Routen. Ob ein Paket aktiv ist, sagt dem Modell installed_packages.
function Get-HandoverTargetText([object[]]$RoutingList, [string]$Self) {
    $names = @($RoutingList | Where-Object { [string]$_.Name -ne $Self } | ForEach-Object { if ([string]$_.Package -eq 'core') { [string]$_.Name } else { "$($_.Name) (package $($_.Package))" } })
    "## Hand-over targets\n\nNames for the line HANDOVER: <name>, each only while its package is active per installed_packages: " + ($names -join ', ') + '.' + $(if ($Self -ne 'monitor') { ' Reminders and watchers: monitor.' })
}

# Alle Berater (Manifest-Block advisors, jeder Eintrag mit advisor_agent, ob mit Plan-Schritt oder nicht). Sie alle tragen die
# gemeinsamen Gespraechsregeln (Antwort-Knoepfe CHOICES, offene Frage). Konsument: agent.orchestrator (Knopf-Recht ueber
# Get-ChoiceAgentList, wohin ein Tipp mit then 'continue' geht und welcher Eintrags-Agent gilt, wenn HANDOVER kein Ziel nennt). Rueckgabe:
# @( [pscustomobject]@{ Domain; Package; Agent; HandoffAgent (voll oder '') } ) nach Domain.
function Get-AdvisorList([string]$RepoRoot) {
    $out = @()
    foreach ($m in (Get-PackageManifest $RepoRoot)) {
        $pkg = ($m.Path -split '/')[1]
        $adv = $m.Json.advisors
        if ($null -eq $adv) { continue }
        foreach ($p in $adv.PSObject.Properties) {
            if ($p.Name -eq '_comment') { continue }
            $agent = [string]$p.Value.advisor_agent
            if (-not $agent) { continue }
            if ($agent -cnotmatch '^agent\.[a-z][a-z0-9_]*$') { throw "Get-AdvisorList: advisors '$($p.Name)' ($pkg) mit ungueltigem advisor_agent '$agent'" }
            $handoff = [string]$p.Value.handoff_agent
            if ($handoff -and $handoff -cnotmatch '^agent\.[a-z][a-z0-9_]*$') { throw "Get-AdvisorList: advisors '$($p.Name)' ($pkg) mit ungueltigem handoff_agent '$handoff'" }
            $out += [pscustomobject]@{ Domain = $p.Name; Package = $pkg; Agent = $agent; HandoffAgent = $handoff }
        }
    }
    return @($out | Sort-Object Domain)
}

# Agenten, die Antwort-Knoepfe (CHOICES) setzen duerfen und deren Tipp der Orchestrator zustellt: jeder Berater (Key = Domain) und sein
# Eintrags-Agent handoff_agent (Key '<domain> entry'), je Agent einmal. Advisor=false: eine leere Antwort gilt dort nicht als
# vorgeschlagene Karte, und nach seiner Rueckfrage wartet eine Berater-Karte. Rueckgabe: @( [pscustomobject]@{ Key; Package; Agent; Advisor } ).
function Get-ChoiceAgentList([object[]]$Advisors) {
    $out = @($Advisors | ForEach-Object { [pscustomobject]@{ Key = $_.Domain; Package = $_.Package; Agent = $_.Agent; Advisor = $true } })
    foreach ($a in @($Advisors | Where-Object { $_.HandoffAgent })) {
        if (@($out | Where-Object { $_.Agent -eq $a.HandoffAgent }).Count) { continue }
        $out += [pscustomobject]@{ Key = "$($a.Domain) entry"; Package = $a.Package; Agent = $a.HandoffAgent; Advisor = $false }
    }
    return $out
}

# Eingabe-Reihenfolge fuer core.fn_get_next_step / core.fn_check_next_step_tap (naechster Schritt): dieselbe Quelle wie
# das Onboarding-Menue ($SECTIONS in core.sub_send_onboarding_menu = Haushalt zuerst, dann Get-OnboardingPackageOrder, je
# Paket nach ord) und dieselbe Plan-Reihenfolge wie der Weiter-Knopf ($AdvisorPlanStepList). So nennen Gruss-Knopf und
# Menue nie verschiedene Schritte. Rueckgabe: @{ Order = @(<Haushalt core/household>, '<pkg>:<key>', ...); PlanOrder = @('<domain>', ...); OrderJs; PlanOrderJs }.
function Get-NextStepOrder([string]$RepoRoot) {
    # Abschnitts-Key <pkg>:<key>, kein Dienst-Alias: zusammengesetzt, weil contract_lint jedes 'core:<name>'-Literal als
    # core:<dienst> prueft.
    $order = @('core' + ':household')
    foreach ($op in @(Get-OnboardingPackageOrder $RepoRoot)) {
        $order += @(Get-OnboardingSectionKeys $RepoRoot $op.Package | ForEach-Object { "$($op.Package):$_" })
    }
    $plan = @(Get-AdvisorPlanStepList $RepoRoot | ForEach-Object { [string]$_.Domain })
    # *Js = dieselben Listen als JS-Array-Literal fuer Build-Pg-Parameter (Werte sind Paket-/Abschnitts-Keys, nur [a-z0-9_:]).
    $js = { param($xs) '[' + ((@($xs) | ForEach-Object { "'" + ([string]$_ -replace '[^a-z0-9_:]', '') + "'" }) -join ', ') + ']' }
    return @{ Order = $order; PlanOrder = $plan; OrderJs = (& $js $order); PlanOrderJs = (& $js $plan) }
}

# Name des Route-Tool-Nodes, den der Orchestrator-Build je Agent erzeugt (n8n zeigt ihn im runData unter
# metadata.subNodeExecutionData.actions[].nodeName) — eine Adresse fuer Orchestrator-Def und Test-Treiber.
function Get-AgentCallNodeName([string]$AgentName) { return "Call 'agent.$AgentName'" }

# $Manifests = Liste von @{ Path = <Anzeige-Pfad>; Json = <ConvertFrom-Json-Objekt> }.
# Rueckgabe: @{ List = <sortierte Routing-Eintraege>; Errors = <string[]>; Warnings = <string[]> }.
function Get-AgentRouting($Manifests) {
    $errors   = New-Object System.Collections.Generic.List[string]
    $warnings = New-Object System.Collections.Generic.List[string]
    $present  = @($Manifests | ForEach-Object { [string]$_.Json.name } | Where-Object { $_ })
    $entries  = @()
    $declared = @{}
    foreach ($m in $Manifests) {
        foreach ($a in @($m.Json.provides.agents)) {
            if ($null -eq $a) { continue }
            $n = if ($a -is [string]) { $a } else { [string]$a.name }
            if (-not [string]::IsNullOrEmpty($n)) { $declared[$n] = $true }
        }
    }
    $claimed = @{}
    foreach ($m in $Manifests) {
        $pkg = [string]$m.Json.name
        $runtime = 'n8n'
        if ($m.Json.PSObject.Properties.Name -ccontains 'runtime') {
            if ([string]$m.Json.runtime -ceq 'kern') { $runtime = 'kern' }
            else { $errors.Add("$($m.Path): runtime '$($m.Json.runtime)' unbekannt (erlaubt: kern; fehlt = n8n).") }
        }
        foreach ($a in @($m.Json.provides.agents)) {
            if ($null -eq $a) { continue }
            if ($a -is [string]) {
                $errors.Add("$($m.Path): provides.agents-Eintrag '$a' ist ein String - erwartet ein Objekt {name, router_description, order}.")
                continue
            }
            $name = [string]$a.name
            if ([string]::IsNullOrEmpty($name)) { $errors.Add("$($m.Path): provides.agents-Eintrag ohne name."); continue }
            $desc = [string]$a.router_description
            $isRouter = ($name -eq 'orchestrator')

            # (c) fallback_for: fehlend/null = keine; sonst muss es eine JSON-Liste sein (ein nackter String
            # wuerde in PowerShell sonst still zeichenweise bzw. als Ein-Element-Wert durchgehen).
            $kinds = @()
            $hasFb = $a.PSObject.Properties.Name -contains 'fallback_for'
            if ($hasFb -and $null -ne $a.fallback_for) {
                if ($a.fallback_for -isnot [System.Array]) {
                    $errors.Add("$($m.Path): agent '$name' fallback_for muss eine Liste sein (z. B. [""attachment""]), ist '$($a.fallback_for)'.")
                } else {
                    foreach ($k in $a.fallback_for) {
                        $ks = [string]$k
                        if ($AgentFallbackKinds -notcontains $ks) {
                            $errors.Add("$($m.Path): agent '$name' fallback_for-Art '$ks' unbekannt (erlaubt: $($AgentFallbackKinds -join ', ')).")
                        } elseif ($kinds -contains $ks) {
                            $errors.Add("$($m.Path): agent '$name' nennt fallback_for-Art '$ks' doppelt.")
                        } else {
                            $kinds += $ks
                        }
                    }
                }
            }
            if ($isRouter) {
                if ($kinds.Count -gt 0) { $errors.Add("$($m.Path): 'orchestrator' darf kein fallback_for tragen (der Router routet nicht zu sich selbst).") }
                continue
            }
            foreach ($k in $kinds) {
                if ($claimed.ContainsKey($k)) {
                    $errors.Add("$($m.Path): fallback_for-Art '$k' wird von '$name' UND '$($claimed[$k])' beansprucht - hoechstens ein Agent je Art.")
                } else { $claimed[$k] = $name }
            }

            # (a) Pflicht-Beschreibung
            if ([string]::IsNullOrWhiteSpace($desc)) {
                $errors.Add("$($m.Path): agent '$name' hat keine router_description - das Routing-Wissen eines Agenten lebt dort (Core-Prompt kennt kein Paket).")
            }
            # (b) Referenz-Integritaet: agent.<x> (greedy; ein satzschliessender Punkt gehoert nicht zum Namen)
            foreach ($rm in [regex]::Matches($desc, 'agent\.([a-z_]+)')) {
                $ref = $rm.Groups[1].Value
                if (-not $declared.ContainsKey($ref)) {
                    $ownPkg = @($present | Where-Object { $ref -eq $_ -or $ref -like "${_}_*" })
                    $near   = @(@($declared.Keys) + @($present) | Where-Object { (Get-EditDistance $ref $_) -le 2 })
                    $refPkg = ($ref -split '_')[0]
                    $nearP  = @($present | Where-Object { (Get-EditDistance $refPkg $_) -le 2 })
                    if ($ownPkg.Count -gt 0 -or $near.Count -gt 0 -or $nearP.Count -gt 0) {
                        $hint = @($ownPkg + $near + $nearP | Select-Object -Unique) -join ', '
                        $errors.Add("$($m.Path): router_description von '$name' verweist auf agent.$ref - kein deklarierter Agent (aehnlich/vorhanden: $hint -> Tippfehler?).")
                    } else {
                        $warnings.Add("$($m.Path): router_description von '$name' verweist auf agent.$ref - kein Paket dafuer im Repo (optionale Abhaengigkeit; Text ggf. anpassen).")
                    }
                }
            }

            # (d) audience (Kinder-Sicht, Tor im Vermittler agent.sub_dispatch_agent): adults (Default, fail-closed) | all
            $aud = if ($a.PSObject.Properties.Name -contains 'audience' -and $null -ne $a.audience) { [string]$a.audience } else { 'adults' }
            if (@('adults', 'all') -cnotcontains $aud) {
                $errors.Add("$($m.Path): agent '$name' audience '$aud' unbekannt (erlaubt: adults, all; fehlt = adults).")
                $aud = 'adults'
            }

            $entries += [pscustomobject]@{
                Name = $name; Description = $desc; Order = [int]$a.order
                Package = $pkg; FallbackFor = $kinds; Audience = $aud; Runtime = $runtime
            }
        }
    }
    return @{ List = @($entries | Sort-Object Order, Name); Errors = @($errors); Warnings = @($warnings | Select-Object -Unique) }
}

# Abläufe des Grundpakets, die auch mit runtime 'kern' in n8n bleiben, bis der Eingang umzieht oder n8n geht: Verteiler samt Eingang, beide
# Vermittler, die Zeitpläne an n8n-eigenen Teilen und deren Test-Starter core.cron_run. Dienste stehen nicht hier: Get-DoubleFormIssue
# liest sie aus provides.services, denn Agenten in n8n rufen sie weiter.
$KernStaysInN8n = @('agent.orchestrator.main_route', 'agent.sub_dispatch_agent', 'agent.sub_dispatch_tool', 'core.main_app_serve', 'core.sub_*',
    'agent.advisor.cron_plan_rollout', 'core.cron_llm_probe', 'core.cron_import_llm_usage', 'core.cron_run')

# Nie zwei Formen: Ein Paket mit runtime 'kern' hat keinen eigenen Ablauf mehr. Ein Test-Eingang zählt wie sein Ziel.
# $WorkflowNames: Paket -> Namen seiner Abläufe. Rückgabe: ein Satz je Verstoß.
function Get-DoubleFormIssue($Manifests, [hashtable]$WorkflowNames) {
    foreach ($m in @($Manifests | Where-Object { [string]$_.Json.runtime -ceq 'kern' })) {
        $services = @($m.Json.provides.services.PSObject.Properties | ForEach-Object { if ($_.Value -is [string]) { $_.Value } else { [string]$_.Value.workflow } })
        foreach ($name in @($WorkflowNames[[string]$m.Json.name] | Where-Object { $_ })) {
            $target = $name -creplace '\.test_harness$', ''
            if ($services -ccontains $target -or @($KernStaysInN8n | Where-Object { $target -clike $_ }).Count) { continue }
            "$($m.Path): runtime 'kern', aber der Ablauf '$name' liegt noch in n8n."
        }
    }
}

# Ziel eines Vermittler-Aufrufs mit fester workflow_id: ein vorhandener Ablauf; leer nur mit runtime 'kern' und der Datei des Agenten.
# $KernAgents: '<paket>/<agent>' je Datei packages/<paket>/kern/agents/<agent>.ts. Rückgabe: der Verstoß oder nichts.
function Get-DispatchTargetIssue($Bind, [string[]]$WorkflowIds, [string[]]$KernAgents) {
    $id = [string]$Bind.workflow_id
    if ($id) {
        if ($WorkflowIds -cnotcontains $id) { "uebergibt workflow_id '$id', die im State nicht existiert." }
    } elseif ([string]$Bind.runtime -cne 'kern') {
        "uebergibt eine leere workflow_id ohne runtime 'kern'."
    } elseif ($KernAgents -cnotcontains "$($Bind.package)/$($Bind.agent)") {
        "nennt runtime 'kern', aber packages/$($Bind.package)/kern/agents/$($Bind.agent).ts fehlt."
    }
}

# --- Feste Antwort eines Fach-Agenten nach einer Karte: Get-FinalReplyJs, Add-AgentReplyNodes ---
# Ein Werkzeug, dessen Ergebnis schon alles sagt, liefert final_reply: '' = die Karte steht im Chat, sonst der fertige Satz in der
# Sprache des Nutzers; null oder kein Feld = das Modell antwortet. Prompt-Regeln allein hielten nur meistens. Ein vorzeitiges Ende der
# Schleife (return direct) kennt der n8n-Agent nicht, darum entscheidet ein Knoten dahinter. Ob der Nutzer nebenbei etwas wollte, sagt
# das Modell im Pflichtfeld user_also_asked des Werkzeugs (Get-FinalReplyExpr); nie an Woertern im Text raten, jede Liste hat Luecken.
# Im Zweifel bleibt der Modell-Text: lieber zu viel als eine verlorene Antwort. Test: scripts/dev/choices_marker_test.ps1.

# JavaScript des Knotens 'Final reply'. -AllowEmpty: der Aufrufer nimmt eine leere Antwort an (empty_ok, nur Berater).
function Get-FinalReplyJs([string]$StartNode, [switch]$AllowEmpty) {
    $js = @'
const a = $input.first().json || {};
const raw = String(a.output ?? '');
const steps = Array.isArray(a.intermediateSteps) ? a.intermediateSteps : [];
const rest = Object.assign({}, a);
delete rest.intermediateSteps;
const done = (output) => [{ json: Object.assign(rest, { output, raw, changed: output !== raw }) }];
// Nur was der Nutzer schrieb: hinter seiner Nachricht haengt der Verteiler Systemtext an, das Abgabe-Netz stellt ihn davor.
const said = String($('__START__').first().json.task || '').split('\n\n[System context, not written by the user')[0].split('User message (verbatim):').pop();
if (/[?？]/.test(said) || __SPLIT__(raw).hand) return done(raw);
const read = (st) => {
  const act = (st && st.action) || {};
  let v = st && st.observation;
  if (typeof v === 'string') { try { v = JSON.parse(v); } catch (e) { v = null; } }
  const j = (Array.isArray(v) ? v[0] : v) || {};
  const text = (!(st && st.errored) && j.ok !== false && !j.error && typeof j.final_reply === 'string' && j.final_reply !== 'null') ? j.final_reply.trim() : null;
  // Stiller Fehlversuch, den der Berater selbst behebt; bei handoff_* muss er den Nutzer fragen (advisor_conversation.md).
  return { tool: String(act.tool || ''), input: JSON.stringify(act.toolInput || {}), text, open: j.question_open === true,
    retry: j.ok === false && !/handoff_/.test(String(j.code || '') + String(j.error || '')) };
};
const all = steps.map(read);
const first = all.findIndex((s) => s.text !== null);
const ready = all.slice(Math.max(first, 0));
if (first < 0 || ready.some((s) => s.text === null)) return done(raw);
const texts = ready.map((s) => s.text).filter(Boolean);
// Davor zaehlt jedes Schreib-Werkzeug ohne fertigen Text: sein Ergebnis (abgelehnt, abgebrochen, unlesbar) kennt nur der Modell-Text.
const before = all.slice(0, first).filter((s) => /^tool_(?!list_|get_)/.test(s.tool) && !(s.retry && !texts.length && s.tool === all[first].tool));
if (before.length) return done(raw);
if (!texts.length) return done(__EMPTY__ ? '' : raw);
// Eine geschickte Datei ohne Buchung: was mit ihr ist, sagt nur das Modell (mehrere Fotos eines Auszugs gehen in einen Aufruf).
const files = (said.match(/\[attachment file_id=[^\s\]]+/g) || []).map((m) => m.split('=')[1]);
if (files.some((f) => !ready.some((s) => s.input.includes(f)))) return done(raw);
if (!raw.trim()) return done(texts.join('\n'));
// Rueckfrage: nur der letzte eigene Absatz bleibt. Ist laut Werkzeug etwas zu fragen und fehlt das Fragezeichen, bleibt der ganze Text.
const paras = raw.trim().split(/\n\s*\n/);
const tail = paras.length > 1 && /[?？]/.test(paras[paras.length - 1]) ? paras.pop() : '';
if (/[?？]/.test(paras.join('\n')) || (!tail && ready.some((s) => s.open))) return done(raw);
return done([texts.join('\n')].concat(tail ? [tail] : []).join('\n\n'));
'@
    return $js.Replace('__START__', $StartNode).Replace('__SPLIT__', $script:HandoverSplitJs).Replace('__EMPTY__', $(if ($AllowEmpty) { 'true' } else { 'false' }))
}

# Pflichtfeld jedes Werkzeugs mit final_reply (Eintrag fuer -InputSpec). Ohne Default: das Modell muss sich festlegen.
$script:AlsoAskedField = @('user_also_asked', 'true when the current user message also asks something or wants anything else from you besides this step, also without a question mark (add the rule and is it worth it), or an earlier message about this step did and you have not answered it yet; false when there is only this step. true = your own answer is sent; false = it is dropped', 'boolean')
# Dazu die Sprache fuer ein Werkzeug mit fertigem Satz (core.fn_person_ui_text p_lang).
$script:SentenceReplyFields = @(,$script:AlsoAskedField) + @(,@('user_language', 'Language of the words in the current user message as a two-letter code, e.g. de, en, ko; none when it has no words, only a file or a number', 'string'))

# n8n-Ausdruck fuer final_reply im Rueckgabe-Knoten eines Werkzeugs ('Start' = sein Eingang): $TextJs, wenn der Nutzer sonst nichts wollte und $OnlyIfJs gilt.
# Fehlt das Feld (Test-Einstieg, alter Aufrufer), antwortet das Modell.
function Get-FinalReplyExpr([string]$TextJs = "''", [string]$OnlyIfJs = 'true') {
    "={{ (String(`$('Start').first().json.user_also_asked) === 'false' && ($OnlyIfJs)) ? ($TextJs) : null }}"
}

# Knoten hinter dem Agenten: Final reply -> (geaendert) Reply memory -> Agent reply. Reply memory setzt die gesendete Fassung ins
# Gedaechtnis des Agenten: sonst ahmt er die verworfene nach oder deutet ein "ja" als Antwort auf eine Frage, die nie ankam. Eine leere
# Fassung ist erlaubt: n8n laesst eine Runde mit leerer Antwort beim Laden selbst weg (removeEmptyTurns).
# Setzt am Agenten returnIntermediateSteps. 'Agent reply' ist der letzte Knoten, seine Ausgabe liest der Vermittler. Traegt die Verbindungen in -Connections ein und gibt die Knoten zurueck.
function Add-AgentReplyNodes($Agent, [string]$StartNode, [string]$MemoryTable, $Connections, [switch]$AllowEmpty) {
    $Agent.parameters.options['returnIntermediateSteps'] = $true
    $final = [ordered]@{ parameters = [ordered]@{ jsCode = (Get-FinalReplyJs -StartNode $StartNode -AllowEmpty:$AllowEmpty) }; type = 'n8n-nodes-base.code'; typeVersion = 2
        position = @(-240, 0); id = (New-Id); name = 'Final reply' }
    $if = Build-If 'Reply changed?' @(-20, 0) '={{ $json.changed }}' 'true' 'equals' 'boolean'
    $mem = Build-Pg 'Reply memory' @(200, -100) '=SELECT agent.fn_replace_memory_reply($1::jsonb) AS r;' ([ordered]@{
            table = "'$MemoryTable'"; chat_id = "String(`$('$StartNode').first().json.chat_id || '')"
            raw = "`$('Final reply').first().json.raw"; content = "`$('Final reply').first().json.output" }) -ContinueOnError
    $out = Build-Set 'Agent reply' @(420, 0) @( ,@('output', "={{ `$('Final reply').first().json.output }}", 'string') )
    $note = Build-Sticky 'Doc: Fertige Antwort' @(-260, -400) -Header 'Ablauf' `
        'Fertige Antwort statt Modell-Text' `
        "Hat ein Werkzeug final_reply geliefert, sendet der Bot dessen Satz (leer = die Karte im Chat genügt), sonst den Modell-Text. Wollte der Nutzer nebenbei etwas (user_also_asked), schlug ein Werkzeug fehl oder folgte ein anderer Schritt, bleibt der Modell-Text. Reply memory trägt die gesendete Fassung ins Gedächtnis des Agenten ein." `
        -Height 220 -Width 520
    $Connections[$Agent.name]      = @{ main = @( ,@( E 'Final reply' ) ) }
    $Connections['Final reply']    = @{ main = @( ,@( E 'Reply changed?' ) ) }
    $Connections['Reply changed?'] = @{ main = @( @( E 'Reply memory' ), @( E 'Agent reply' ) ) }
    $Connections['Reply memory']   = @{ main = @( ,@( E 'Agent reply' ) ) }
    return @($final, $if, $mem, $out, $note)
}
