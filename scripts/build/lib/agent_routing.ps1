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
#   (d) audience ist adults (Default) oder all (Kinder-Sicht, Tor in provisioning/kern/src/agent.ts);
#   (e) runtime auf oberster Ebene des Manifests fehlt (n8n) oder ist kern (die Agenten laufen in provisioning/kern).
# Konsumenten: contract_lint.ps1 Check 19 (freundliche Meldung + synthetische Negativ-Asserts) und die Test-Treiber ueber scripts/dev/test_n8n_state.ps1
# Get-TestRouteAgent (kein Paket im Treiber).
# Laden ohne Abhaengigkeiten (Manifest-JSON rein, Objekte raus), damit der Lint sie dot-sourcen kann.
# =====================================================================================================

# Erlaubte fallback_for-Arten (geschlossene Liste; eine neue Art = bewusster Diff hier + Satz in
# provisioning/kern/src/ingress/manifest_view.ts + Core-Prompt-Regel).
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

            # (d) audience (Kinder-Sicht, Tor in provisioning/kern/src/agent.ts): adults (Default, fail-closed) | all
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

# Nie zwei Formen: Ein Paket mit runtime 'kern' hat keinen Ablauf mehr. Nur core behält bis zum Ende von n8n genau die aus doubleForm
# (scripts/build/layout_lint_allowlist.json); auch ein fehlender ist ein Verstoß, sonst bliebe die Liste länger als der Baum.
# $WorkflowNames: Paket -> Namen seiner Abläufe; $Stays: die Namen aus doubleForm. Rückgabe: ein Satz je Verstoß.
function Get-DoubleFormIssue($Manifests, [hashtable]$WorkflowNames, [string[]]$Stays) {
    foreach ($m in @($Manifests | Where-Object { [string]$_.Json.runtime -ceq 'kern' })) {
        $names = @($WorkflowNames[[string]$m.Json.name] | Where-Object { $_ })
        $want = @(if ([string]$m.Json.name -ceq 'core') { $Stays })
        foreach ($n in @($names | Where-Object { $want -cnotcontains $_ })) { "$($m.Path): runtime 'kern', aber der Ablauf '$n' liegt noch in n8n." }
        foreach ($n in @($want | Where-Object { $names -cnotcontains $_ })) { "$($m.Path): der Ablauf '$n' aus doubleForm fehlt in n8n." }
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
