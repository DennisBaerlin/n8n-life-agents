#Requires -Version 7.6
# Gemeinsame Node-Builder (Build-*, New-*) fuer alle Workflow-Build-Defs.
# Wird von build.ps1 und einigen Skripten unter scripts/dev/ (per Grep nach build_helpers.ps1) dot-gesourct (nicht &/Import-Module),
# damit Build-Pg/Build-* die Script-Scope-Creds ($CRED_POSTGRES/$CRED_TELEGRAM) sehen.

# ============================================================
# COMMON BUILDERS
# ============================================================

# Platzhalter-ID fuer Knoten/webhookId/innere ids: Save-WorkflowFile (Set-StableNodeIds) ersetzt genau die hier
# ausgegebenen Werte deterministisch (UUID-v5 aus Workflow- + Knoten-Name). Eine feste GUID im Builder bricht den Build.
$script:NewIdIssued = New-Object 'System.Collections.Generic.HashSet[string]'
function New-Id { $g = [guid]::NewGuid().ToString(); [void]$script:NewIdIssued.Add($g); $g }

# Start trigger with typed inputs (n8n 2.x format, executeWorkflowTrigger 1.1)
function Build-Trigger {
    param([string[]]$InputNames, [int[]]$Pos = @(0, 0))
    # chat_id wird immer mitgefuehrt (Agent -> Tool -> Gate): das Gate braucht es als Telegram-
    # Empfaenger fuer den sendAndWait-Send. Jeder Aufrufer reicht chat_id durch.
    if ($InputNames -notcontains 'chat_id') { $InputNames = @($InputNames) + 'chat_id' }
    [ordered]@{
        parameters = [ordered]@{
            workflowInputs = [ordered]@{
                values = @($InputNames | ForEach-Object { [ordered]@{ name = $_ } })
            }
        }
        type = 'n8n-nodes-base.executeWorkflowTrigger'
        typeVersion = 1.1
        position = $Pos
        id = (New-Id)
        name = 'Start'
    }
}

function Build-Pg {
    # Standard fuer alle Postgres-Nodes: ein jsonb-Parameter ($1). $Params ist eine benannte
    # [ordered]@{ feld = '<roher n8n/JS-Ausdruck>' }; Build-Pg baut daraus queryReplacement =
    # '={{ JSON.stringify({ feld: <expr>, ... }) }}'. Die Query referenziert ($1::jsonb)->>'feld'
    # (mit Cast: (($1::jsonb)->>'feld')::numeric) bzw. fn(... $1::jsonb).
    # Begruendung: ein JSON-Objekt ist nie leer und splittet nie -> kein $1-Drop / Parameter-Shift
    # (siehe CLAUDE.md Build-Gotchas).
    # -Cred: eigenes Credential statt $CRED_POSTGRES (RO-Reads); -ContinueOnError: DB-Fehler bricht den Lauf nicht (onError continueRegularOutput).
    param([string]$Name, [int[]]$Pos, [string]$Query, $Params = $null, $Cred = $null, [switch]$ContinueOnError)
    $opts = @{}
    if ($null -ne $Params -and $Params.Count -gt 0) {
        $pairs = foreach ($k in $Params.Keys) { "${k}: " + $Params[$k] }
        $opts = [ordered]@{ queryReplacement = '={{ JSON.stringify({ ' + ($pairs -join ', ') + ' }) }}' }
    }
    $node = [ordered]@{
        parameters = [ordered]@{
            operation = 'executeQuery'
            query = $Query
            options = $opts
        }
        type = 'n8n-nodes-base.postgres'
        typeVersion = 2.6
        position = $Pos
        id = (New-Id)
        name = $Name
    }
    if ($ContinueOnError) { $node['onError'] = 'continueRegularOutput' }
    $node['credentials'] = @{ postgres = $(if ($null -ne $Cred) { $Cred } else { $CRED_POSTGRES }) }
    return $node
}

# IF node — comparison with strict typing.
# rightValue must be emitted with the operator's real type: under strict typeValidation n8n rejects a
# string '1'/'true' against a number/boolean leftValue ("Wrong type: 'true' is a string ...").
function Build-If {
    param([string]$Name, [int[]]$Pos, [string]$Left, [string]$Right,
          [string]$Op = 'equals', [string]$Type = 'number')
    # n8n IF v2.2 (Filter-Komponente) erwartet kanonische Operation-Werte: gt/gte/lt/lte.
    # Lesbare Aliase werden hier uebersetzt — sonst akzeptiert n8n den Wert beim Publish, routet aber
    # zur Laufzeit still auf FALSE (z. B. 'largerEqual' tat genau das -> stille no-op-Gates).
    $opAliases = @{ largerEqual = 'gte'; smallerEqual = 'lte'; larger = 'gt'; smaller = 'lt' }
    if ($opAliases.ContainsKey($Op)) { $Op = $opAliases[$Op] }
    # Whitelist statt Vertrauen: n8n validiert Operation-Strings beim Publish nicht (unbekannter
    # Wert = stilles FALSE zur Laufzeit). Ein Tippfehler bricht deshalb den Build, nicht den Prod-Pfad.
    $validOps = @{
        string  = @('equals','notEquals','contains','notContains','startsWith','notStartsWith',
                    'endsWith','notEndsWith','regex','notRegex','exists','notExists','empty','notEmpty')
        number  = @('equals','notEquals','gt','gte','lt','lte','exists','notExists')
        boolean = @('true','false','equals','notEquals','exists','notExists')
    }
    if (-not $validOps.ContainsKey($Type)) {
        throw "Build-If '$Name': unbekannter Condition-Typ '$Type' (erlaubt: $($validOps.Keys -join ', ')). Neuen Typ bewusst in die Whitelist aufnehmen."
    }
    if ($validOps[$Type] -notcontains $Op) {
        throw "Build-If '$Name': Operation '$Op' ist kein kanonischer n8n-Wert fuer Typ '$Type' (erlaubt: $($validOps[$Type] -join ', ')). n8n wuerde das beim Publish schlucken und zur Laufzeit still auf FALSE routen."
    }
    # typeValidation:strict + string-Operator: ein nicht-String-leftValue (z. B. numerische Telegram-
    # chat_id) wirft zur Laufzeit NodeOperationError ("Wrong type: ... is a number"). Builder-Gesetz:
    # string-typisierte Expressions werden automatisch String(<expr> || '')-gewrappt — null/undefined
    # wird '' (nicht 'null'/'undefined'), damit "leer = nicht gefunden"-Vergleiche intakt bleiben.
    # (|| statt ??: repo-weit erprobte n8n-Expression-Syntax; 0/'' sind hier nie gueltige Werte.)
    if ($Type -eq 'string' -and $Left -match '^=\{\{\s*(.+?)\s*\}\}$' -and $Left -notmatch 'String\(') {
        $Left = '={{ String((' + $Matches[1] + ") || '') }}"
    }
    $rightTyped = switch ($Type) {
        'boolean' { ($Right -eq 'true') }
        'number'  { if ($Right -match '^-?\d+$') { [int]$Right } else { [double]$Right } }
        default   { $Right }
    }
    [ordered]@{
        parameters = [ordered]@{
            conditions = [ordered]@{
                options = [ordered]@{ caseSensitive = $true; typeValidation = 'strict'; version = 2 }
                conditions = @(
                    [ordered]@{
                        id = (New-Id)
                        leftValue = $Left
                        rightValue = $rightTyped
                        operator = [ordered]@{ type = $Type; operation = $Op }
                    }
                )
                combinator = 'and'
            }
            options = @{}
        }
        type = 'n8n-nodes-base.if'
        typeVersion = 2.2
        position = $Pos
        id = (New-Id)
        name = $Name
    }
}

# Switch node (v3.4) — N benannte Regeln + Fallback-Output 'extra'. Jede Regel ist eine Hashtable
# @{ Left=<n8n-Expr>; Type='string'|'boolean'|'number'; Right=<Wert>; OutputKey=<Name>; Op='equals' }.
# Op default 'equals'; 'exists'/'notExists' = Feld-Vorhandensein (singleValue, rightValue ''). rightValue
# wird wie in Build-If typgerecht emittiert (boolean -> echtes $true, number -> Zahl) — ein als String
# emittiertes $true crasht den strict-Switch zur Laufzeit still auf FALSE (Build-Gotcha).
# leftValue bleibt verbatim (kein String()-Wrap: 'exists' braucht das rohe Feld).
# rules.values muss Array-Form behalten (Publish-Gate-Gotcha) -> hier via @(...) erzwungen;
# die N+1 Output-Connections (Regeln in Reihenfolge + 'extra'-Fallback als Index N) baut der Aufrufer mit
# dem Komma-Operator (siehe packages/CLAUDE.md *Filter-/Selector-conditions ... Array-Form*).
function Build-Switch {
    param([string]$Name, [int[]]$Pos, [array]$Rules)
    $vals = @($Rules | ForEach-Object {
        $r  = $_
        $op = if ($r.Op) { $r.Op } else { 'equals' }
        $cond = [ordered]@{ id = (New-Id); leftValue = $r.Left }
        if ($op -in @('exists', 'notExists')) {
            $cond['operator']   = [ordered]@{ operation = $op; singleValue = $true; type = $r.Type }
            $cond['rightValue'] = ''
        } else {
            $cond['operator']   = [ordered]@{ operation = $op; type = $r.Type }
            $cond['rightValue'] = switch ($r.Type) {
                'boolean' { if ($r.Right -is [bool]) { $r.Right } else { ("$($r.Right)" -eq 'true') } }
                'number'  { if ("$($r.Right)" -match '^-?\d+$') { [int]$r.Right } else { [double]$r.Right } }
                default   { [string]$r.Right }
            }
        }
        [ordered]@{
            conditions = [ordered]@{
                combinator = 'and'
                conditions = @( $cond )
                options    = [ordered]@{ caseSensitive = $true; leftValue = ''; typeValidation = 'strict'; version = 3 }
            }
            outputKey    = $r.OutputKey
            renameOutput = $true
        }
    })
    [ordered]@{
        parameters = [ordered]@{
            options = [ordered]@{ fallbackOutput = 'extra' }
            rules   = [ordered]@{ values = @($vals) }
        }
        type = 'n8n-nodes-base.switch'
        typeVersion = 3.4
        position = $Pos
        id = (New-Id)
        name = $Name
    }
}

# Connection edge helper
function E {
    param([string]$Node, [string]$Type = 'main', [int]$Index = 0)
    @{ node = $Node; type = $Type; index = $Index }
}

# Sticky note — makes DB-side automatic effects (trigger / GENERATED / CHECK) visible on the canvas.
# This is the rendered "effect spec": every place the DB does work this workflow does not do gets a note,
# so the n8n workflow stays the complete, single source of truth for a tool incl. its DB-side steps.
# Content is German (Sprachpolitik: Entwickler-Doku); ASCII-safe (no umlauts/EUR sign) like the rest
# of this script. $Header defaults to "DB-Automatik" (Tool-Stickys, die DB-Effekte
# erklaeren). Flow-/Ablauf-Stickys (z. B. die deterministischen Subs) uebergeben einen eigenen Header
# (z. B. 'Ablauf'), damit das Canvas-Label nicht faelschlich "DB-Automatik" behauptet.
function Build-Sticky {
    param([string]$Name, [int[]]$Pos, [string]$Title, [string]$Body, [int]$Height = 160, [int]$Width = 320, [string]$Header = 'DB-Automatik')
    [ordered]@{
        parameters = [ordered]@{
            content = "## $Header`n**$Title**`n`n$Body"
            height  = $Height
            width   = $Width
            color   = 4
        }
        type = 'n8n-nodes-base.stickyNote'
        typeVersion = 1
        position = $Pos
        id = (New-Id)
        name = $Name
    }
}

# executeWorkflow call node. $Inputs is an ordered hashtable name->expression.
function Build-CallWorkflow {
    param([string]$Name, [int[]]$Pos, [string]$WorkflowId, [string]$CachedName, $Inputs, [ValidateSet('', 'each')][string]$Mode = '')
    $node = [ordered]@{
        parameters = [ordered]@{
            workflowId = [ordered]@{
                __rl = $true
                value = $WorkflowId
                mode = 'list'
                cachedResultUrl = "/workflow/$WorkflowId"
                cachedResultName = $CachedName
            }
            workflowInputs = [ordered]@{
                mappingMode = 'defineBelow'
                value = $Inputs
                matchingColumns = @()
                schema = @()
                attemptToConvertTypes = $false
                convertFieldsToString = $true
            }
            options = @{}
        }
        type = 'n8n-nodes-base.executeWorkflow'
        typeVersion = 1.2
        position = $Pos
        id = (New-Id)
        name = $Name
    }
    # each = Sub-Workflow je Eingangs-Item, nacheinander (Default once: alle Items in einen Lauf).
    if ($Mode) { $node.parameters['mode'] = $Mode }
    # Scheitert das HITL-Gate selbst (Karte nicht zustellbar), kommt {error} statt approved zurueck -> Approved? false -> Build-ToolCancelled,
    # kein Write. Ohne das bekaeme das Modell nur "Error executing workflow ..." (ExecuteWorkflow.node.js). Der Gate-Lauf bleibt rot
    # und alarmiert den Owner weiter ueber core.sub_error_notify.
    if ($CachedName -eq 'agent.tool_human_approval') { $node['onError'] = 'continueRegularOutput' }
    return $node
}

# New-WebhookNode — produktiver HTTP-Eingang (Webhook v2). -Path ist Pflicht und ein Deploy-Platzhalter
#   (__<NAME>_PATH__, deploy_workflows.sh setzt die Adresse je Instanz aus INGRESS_ID_KEY ein; workflow_lint prueft es),
#   nie ein Literal: das Repo ist oeffentlich. -Methods > 1 -> multipleMethods, ein Ausgang je Methode in dieser
#   Reihenfolge. Antwort immer ueber einen New-RespondNode (responseMode responseNode). Ein text/plain-Body kommt als
#   String in $json.body an (n8n body-parser), JSON als Objekt.
function New-WebhookNode {
    param([string]$Name, [int[]]$Pos, [Parameter(Mandatory)][string]$Path, [string[]]$Methods = @('POST'))
    if ($Path -notmatch '^__[A-Z][A-Z0-9_]*_PATH__$') { throw "New-WebhookNode '$Name': -Path muss ein Deploy-Platzhalter __<NAME>_PATH__ sein, kein Literal ('$Path')." }
    $p = [ordered]@{}
    if ($Methods.Count -gt 1) { $p['multipleMethods'] = $true; $p['httpMethod'] = @($Methods) }
    else { $p['httpMethod'] = $Methods[0] }
    $p['path'] = $Path; $p['responseMode'] = 'responseNode'; $p['options'] = [ordered]@{}
    [ordered]@{
        parameters  = $p
        type        = 'n8n-nodes-base.webhook'
        typeVersion = 2
        position    = $Pos
        id          = (New-Id)
        name        = $Name
        webhookId   = (New-Id)
    }
}

# New-RespondNode — Antwort eines New-WebhookNode (Respond to Webhook 1.5). -Kind text: -Body ist ein statischer
#   String (kein '='-Ausdruck -> n8n wertet ihn nie aus, '{{' darin ist harmlos); -Kind json: -Body ist ein n8n-Ausdruck,
#   der ein Objekt liefert. -Headers = geordnete Name->Wert-Map (Content-Type immer explizit, die Node-Doku verlangt es).
function New-RespondNode {
    param([string]$Name, [int[]]$Pos, [ValidateSet('text', 'json')][string]$Kind, [Parameter(Mandatory)][string]$Body,
          [System.Collections.IDictionary]$Headers = [ordered]@{})
    if ($Kind -eq 'text' -and $Body.StartsWith('=')) { throw "New-RespondNode '$Name': -Kind text braucht einen statischen Body (beginnt mit '=')." }
    if ($Kind -eq 'json' -and -not $Body.StartsWith('={{')) { throw "New-RespondNode '$Name': -Kind json braucht einen Ausdruck '={{ ... }}'." }
    $entries = @($Headers.Keys | ForEach-Object { [ordered]@{ name = [string]$_; value = [string]$Headers[$_] } })
    [ordered]@{
        parameters  = [ordered]@{
            respondWith  = $Kind
            responseBody = $Body
            options      = [ordered]@{ responseHeaders = [ordered]@{ entries = $entries } }
        }
        type        = 'n8n-nodes-base.respondToWebhook'
        typeVersion = 1.5
        position    = $Pos
        id          = (New-Id)
        name        = $Name
    }
}

# Set node helper (named) — assignments is array of @(name, value, type)
function Build-Set {
    param([string]$Name, [int[]]$Pos, [array]$Assignments)
    $list = @($Assignments | ForEach-Object {
        [ordered]@{ id = (New-Id); name = $_[0]; value = $_[1]; type = $_[2] }
    })
    [ordered]@{
        parameters = [ordered]@{ assignments = @{ assignments = $list }; options = @{} }
        type = 'n8n-nodes-base.set'
        typeVersion = 3.4
        position = $Pos
        id = (New-Id)
        name = $Name
    }
}

# ============================================================
# TELEGRAM-SENDER (zentral) — die "can't parse entities"-Klasse strukturell geschlossen.
# Telegram parst legacy Markdown (sendAndWait: parse_mode hartkodiert 'Markdown'; sendMessage:
# wirksamer Default). Regeln, die diese Helper erzwingen (packages/CLAUDE.md *Build-Gotchas*, Punkt *Telegram nur über die Helper*):
#   - appendAttribution=false immer (sendMessage: additionalFields, sendAndWait: options)
#   - retryOnFail immer (transiente Telegram-Timeouts)
#   - dynamischer Text (={{ ... }}) wird komplett escapt (die 4 Legacy-Entities _ * ` [ per
#     Bot-API-Backslash) — DB-Werte/Nutzerdaten koennen den Send nie crashen.
#   - statischer Text mit Entities bricht den Build (frueh statt live; Plain-Text-Konvention).
#   - -NoEscape nur fuer bewusst un-escapte LLM-Texte (Allowlist in workflow_lint.ps1; Risiko
#     bewusst hingenommen: Markdown-Entities in LLM-Antworten).
# Neue Sends nur ueber diese Helper, nie direkt konstruiert.

function Protect-TgMarkdown([string]$JsExpr) {
    '(' + $JsExpr + ').replace(/[_*`[]/g, ''\\$&'')'
}

function Resolve-TgTextExpr([string]$TextExpr, [bool]$NoEscape) {
    if ($TextExpr -match '(?s)^=\{\{(.+)\}\}\s*$') {
        if ($NoEscape) { return $TextExpr }
        return '={{ ' + (Protect-TgMarkdown $Matches[1].Trim()) + ' }}'
    }
    if ($TextExpr -match '[_*`\[]') {
        throw "Telegram-Text enthaelt rohe Legacy-Markdown-Entities (_ * `` [): '$TextExpr' — umformulieren (Plain-Text-Konvention) oder als ={{ ... }}-Expression uebergeben (wird dann escapt)."
    }
    return $TextExpr
}

# Waehrungs-korrekte Formatierung von Betraegen/Daten im Locale des Empfaengers in nutzer-sichtbaren
# Nachrichten (HITL-Summaries + Cron-Reminder, Renderer Get-UiRenderLibJs). Die eine Adresse (sonst re-implementiert jeder Summary-Builder das Symbol/
# Zahlformat neu -> Drift, hart '€' auf USD-Konten). Beide emittieren ein plain JS-Methoden-/Ternaer-Fragment
# (kein Function-Closure -> kein n8n-#15900-Risiko, Beleg: set_household_facts faehrt eine IIFE in einer
# Expression), das eine bestehende n8n-Expression einsetzt. Der workflow_lint erzwingt die Nutzung (Feld-Vokabular).
#   Fmt-MoneyJs(betragExpr, ccyExpr, localeExpr) -> Intl currency-style: EUR->'€', USD->'$' (currencyDisplay
#     narrowSymbol, sonst z. B. de-DE 'US$'), Gruppierung + Dezimalzeichen des Locales in einem Call. Shape-Guard /^[A-Za-z]{3}$/ statt ||'EUR'
#     (Intl.NumberFormat wirft RangeError bei form-ungueltigem nicht-leerem Code, nicht nur bei falsy).
#     ccyExpr = die Zeilen-Waehrung (accounts.currency) wo verfuegbar, sonst das Literal "'EUR'" (EUR-Konvention).
#   Fmt-DateJs(datumExpr, localeExpr) -> ISO 'JJJJ-MM-TT' -> Datum im Locale.
#   -LocaleExpr (Textkatalog, Pflicht): JS-Ausdruck des Intl-Locales des Empfaengers (z. B. 'loc' im
#     Renderer, Quelle core.ui_languages.locale ueber core.fn_ui_texts_for/fn_hitl_texts). Kein Default: ein
#     Aufruf ohne Locale bricht den Build ab (sonst formatierte ein Send still deutsch fuer jeden Empfaenger).
#     Fmt-DateJs rendert per Intl (de 31.12.2026, en-GB 31/12/2026, ko 2026. 12. 31.), ein Nicht-ISO-Wert kommt roh
#     zurueck (nie werfen: ein LLM-Tippfehler darf das Gate nicht lahmlegen).
function Fmt-MoneyJs([string]$AmountExpr, [string]$CurrencyExpr, [string]$LocaleExpr, [switch]$WholeUnits, [string]$MaxDigitsExpr) {
    if ([string]::IsNullOrWhiteSpace($LocaleExpr)) { throw "Fmt-MoneyJs: -LocaleExpr fehlt (Locale des Empfaengers, z. B. aus core.fn_ui_texts_for)" }
    # -WholeUnits (core.fn_ui_money p_whole -> digits:0): ganze Einheiten; -MaxDigitsExpr (p_unit -> unit:true): 2 bis so viele Stellen
    $whole = if ($WholeUnits) { ",minimumFractionDigits:0,maximumFractionDigits:0" } elseif ($MaxDigitsExpr) { ",minimumFractionDigits:2,maximumFractionDigits:$MaxDigitsExpr" } else { '' }
    'Number(' + $AmountExpr + ").toLocaleString(" + $LocaleExpr + ",{style:'currency',currency:(/^[A-Za-z]{3}$/.test(" +
        $CurrencyExpr + ')?' + $CurrencyExpr + ":'EUR'),currencyDisplay:'narrowSymbol'" + $whole + "})"
}
function Fmt-DateJs([string]$DateExpr, [string]$LocaleExpr) {
    if ([string]::IsNullOrWhiteSpace($LocaleExpr)) { throw "Fmt-DateJs: -LocaleExpr fehlt (Locale des Empfaengers, z. B. aus core.fn_ui_texts_for)" }
    "((m) => m ? new Date(Date.UTC(+m[1], +m[2] - 1, +m[3])).toLocaleDateString(" + $LocaleExpr +
        ", {timeZone:'UTC', year:'numeric', month:'2-digit', day:'2-digit'}) : String(" + $DateExpr +
        "))(/^(\d{4})-(\d{2})-(\d{2})/.exec(String(" + $DateExpr + ")))"
}

# Feste Nutzertexte in Workflows (Textkatalog, docs/package-contract.md §3.11): ein Postgres-Node laedt die Keys einmal in der Sprache
# des Empfaengers (core.fn_ui_texts -> Objekt {key: text}), die Knoten lesen daraus. Ein unbekannter Key bricht den Bau.
$script:UiLocaleCache = @{}
function Get-UiLocaleKeys([string]$Pkg) {
    if (-not $script:UiLocaleCache.ContainsKey($Pkg)) {
        $f = Join-Path $RepoRoot "packages\$Pkg\locales\de.json"
        $keys = @{}
        if (Test-Path $f) {
            $obj = [System.IO.File]::ReadAllText($f, (New-Object System.Text.UTF8Encoding($false))) | ConvertFrom-Json
            foreach ($p in $obj.PSObject.Properties) { $keys[$p.Name] = [string]$p.Value }
        }
        $script:UiLocaleCache[$Pkg] = $keys
    }
    $script:UiLocaleCache[$Pkg]
}
function Assert-UiKey([string]$Key, [string]$Ctx) {
    if ($Key -notmatch '^[a-z][a-z0-9_]*(\.[a-z0-9_]+){2,}$') { throw "${Ctx}: Text-Key '$Key' hat nicht die Form <pkg>.<bereich>.<name>" }
    $pkg = $Key.Split('.')[0]
    if (-not (Get-UiLocaleKeys $pkg).ContainsKey($Key)) { throw "${Ctx}: unbekannter Text-Key '$Key' (fehlt in packages/$pkg/locales/de.json)" }
}
function Get-UiKeysSql([string[]]$Keys) {
    foreach ($k in $Keys) { Assert-UiKey $k 'Get-UiKeysSql' }
    'ARRAY[' + (($Keys | ForEach-Object { "'" + $_ + "'" }) -join ',') + ']::text[]'
}

function Get-UiRenderLibJs {
    $money = Fmt-MoneyJs 'n' 'cur' -LocaleExpr 'loc'
    $money0 = Fmt-MoneyJs 'n' 'cur' -LocaleExpr 'loc' -WholeUnits; $moneyUnit = Fmt-MoneyJs 'n' 'cur' -LocaleExpr 'loc' -MaxDigitsExpr 'unitDigits'
    $date  = Fmt-DateJs 'v' -LocaleExpr 'loc'
    $js = @'
function uiRender(B, LANGS) {
  B = B || {};
  LANGS = LANGS || {};
  const T = B.t || {};
  const loc = B.locale || 'en-GB';
  // fn_ui_texts liefert fuer einen fehlenden Key den Key selbst -> das zaehlt hier als "nicht vorhanden".
  const has = (k) => Object.prototype.hasOwnProperty.call(T, k) && T[k] !== k;
  const t = (k) => (has(k) ? T[k] : String(k));
  const empty = has('core.fmt.empty') ? T['core.fmt.empty'] : '—';
  const isEmpty = (v) => v === null || v === undefined || v === '';
  // Platzhalter in EINEM Durchlauf: einfache Werte unveraendert (auch '' fuer optionale Zusaetze wie die Einheit),
  // nur typisierte Werte ({kind: money|date|enum|...}) laufen durch val(); null/undefined -> ''. Ein FEHLENDER
  // Parameter zaehlt wie undefined: n8n verwirft undefined-Felder beim Speichern des Summary-Objekts, sonst stuende
  // Rohtext wie "{isin}" auf der Karte (Owner 2026-10-22). Vertippte Parameter-Namen faengt der Build
  // (Assert-HitlTplParams in New-HitlLine/New-HitlNote/New-HitlSummary).
  function fill(txt, params) {
    return String(txt).replace(/\{(\w+)\}/g, (m, n) => {
      if (!params || !Object.prototype.hasOwnProperty.call(params, n)) return '';
      const p = params[n];
      if (p === null || p === undefined) return '';
      return (typeof p === 'object') ? val(p) : String(p);
    });
  }
  // sign = true (core.fn_ui_money p_sign): '+' vor positive Betraege (Gewinn seit Kauf); negative tragen ihr Minus ohnehin.
  // digits = 0 (core.fn_ui_money p_whole): ganze Einheiten fuer Schaetzwerte; der Wert selbst bleibt genau (gerundet nur hier). unit = true (p_unit): Preis je Stueck, unter 1 drei zaehlende Stellen.
  function money(v, c, sign, digits, unit) {
    if (isEmpty(v)) return empty;
    const n = Number(v);
    if (!isFinite(n)) return String(v);
    const plus = (sign === true && n > 0) ? '+' : '';
    // Ohne gueltigen Waehrungscode KEIN stilles EUR (ein USD-Betrag sahe sonst wie Euro aus): Zahl + Rohcode.
    const whole = (digits === 0), unitDigits = (unit === true && n !== 0 && Math.abs(n) < 1) ? Math.min(8, 2 - Math.floor(Math.log10(Math.abs(n)))) : 2;
    if (!(typeof c === 'string' && /^[A-Za-z]{3}$/.test(c))) return plus + num(v, whole ? 0 : unitDigits) + (isEmpty(c) ? '' : ' ' + String(c));
    const cur = c.toUpperCase();
    try { return plus + (whole ? __MONEY0__ : unitDigits > 2 ? __MONEYU__ : __MONEY__); } catch (e) { return plus + String(v) + ' ' + cur; }
  }
  // B.date_short = {from, to} (nur die Mini-App, core.fn_app_screen): ein ISO-Datum im Fenster [from, to) ohne Jahr
  // (String-Vergleich, die App rechnet kein Datum); Chat/HITL/Cron setzen es nie -> dort immer mit Jahr.
  const DS = (B.date_short && typeof B.date_short.from === 'string' && typeof B.date_short.to === 'string') ? B.date_short : null;
  function date(v) {
    if (isEmpty(v)) return empty;
    const m = DS ? /^(\d{4})-(\d{2})-(\d{2})$/.exec(String(v)) : null;
    if (m && String(v) >= DS.from && String(v) < DS.to) {
      try { return new Date(Date.UTC(+m[1], +m[2] - 1, +m[3])).toLocaleDateString(loc, { timeZone: 'UTC', month: '2-digit', day: '2-digit' }); }
      catch (e) { /* weiter mit Jahr */ }
    }
    try { return __DATE__; } catch (e) { return String(v); }
  }
  // {kind:'month', value:'YYYY-MM'} (core.fn_ui_month): 2-stelliger Monat + Jahr im Locale (de „04.2027“), immer mit Jahr.
  // Aus dem vollen Datum des Locales ohne den Tag gebaut: Intl liefert fuer {month, year} allein in de „04/2027“
  // (Abnahme 2026-10-31); so folgt der Trenner dem gewohnten Datum (de „04.2027“, en-GB „04/2027“, ko „2027. 04.“).
  // style 'long' (core.fn_ui_month(d, true)): Monatsname, das Jahr nur ausserhalb des Kurz-Fensters wie bei date()
  // („Gehen ab im November“ / „… im November 2027“).
  function month(v, style) {
    if (isEmpty(v)) return empty;
    const m = /^(\d{4})-(\d{2})$/.exec(String(v));
    if (!m) return String(v);
    if (style === 'long') {
      const short = DS && String(v) >= DS.from.slice(0, 7) && String(v) < DS.to.slice(0, 7);
      try { return new Date(Date.UTC(+m[1], +m[2] - 1, 1)).toLocaleDateString(loc, short ? { timeZone: 'UTC', month: 'long' } : { timeZone: 'UTC', month: 'long', year: 'numeric' }); }
      catch (e) { return String(v); }
    }
    try {
      const parts = new Intl.DateTimeFormat(loc, { timeZone: 'UTC', day: '2-digit', month: '2-digit', year: 'numeric' })
        .formatToParts(new Date(Date.UTC(+m[1], +m[2] - 1, 1)));
      const d = parts.findIndex((p) => p.type === 'day');
      if (d < 0) return String(v);
      if (d === 0) parts.splice(0, 2); else parts.splice(d - 1, 2);
      return parts.map((p) => p.value).join('');
    } catch (e) { return String(v); }
  }
  // Nachkommastellen, die der Wert selbst traegt (ohne Null-Schwanz der DB, z. B. numeric(18,8) "10.00000000" -> 0).
  function decimals(v) {
    const s = String(v).trim();
    const e = s.match(/^-?\d+(?:\.(\d+))?e-(\d+)$/i);
    if (e) return Math.min(20, (e[1] || '').length + Number(e[2]));
    const m = s.match(/\.(\d+)$/);
    return m ? Math.min(20, m[1].replace(/0+$/, '').length) : 0;
  }
  // digits < 0 = so viele Stellen wie der Wert hat (Stueckzahlen: Krypto bis 8 Stellen, nie gerundet).
  function num(v, digits, sign) {
    if (isEmpty(v)) return empty;
    const n = Number(v);
    if (!isFinite(n)) return String(v);
    const d = (Number(digits) < 0) ? decimals(v) : Math.max(0, Math.min(6, Number(digits) || 0));
    try { return n.toLocaleString(loc, { minimumFractionDigits: d, maximumFractionDigits: d, signDisplay: sign ? 'exceptZero' : 'auto' }); }
    catch (e) { return String(v); }
  }
  function val(x) {
    if (isEmpty(x)) return empty;
    if (typeof x !== 'object') return String(x);
    if (Array.isArray(x)) return x.length ? x.map(val).join(', ') : empty;
    const v = x.value;
    switch (x.kind) {
      case 'money': return money(v, x.currency, x.sign, x.digits, x.unit);
      case 'date': return date(v);
      case 'month': return month(v, x.style);
      case 'number': return num(v, x.digits, x.sign);
      case 'enum': {
        if (isEmpty(v)) return empty;
        const k = String(x.enum) + '.' + String(v).toLowerCase().replace(/[^a-z0-9_]+/g, '_');
        return has(k) ? T[k] : String(v);
      }
      case 'bool': return (v === true || v === 'true') ? t('core.fmt.yes') : ((v === false || v === 'false') ? t('core.fmt.no') : empty);
      case 'language': return isEmpty(v) ? empty : (LANGS[v] || String(v));
      case 'key': return isEmpty(v) ? empty : (has(v) ? T[v] : (x.fallback || String(v)));
      case 'tpl': return isEmpty(v) ? empty : fill(t(v), x.params);
      case 'removed': return t('core.fmt.removed');
      case 'list': return (Array.isArray(v) && v.length) ? v.map(val).join(', ') : empty;
      case 'account': return isEmpty(x.name) ? empty : (isEmpty(x.symbol) ? String(x.name) : String(x.symbol) + ' ' + String(x.name));
      default: return isEmpty(v) ? empty : (Array.isArray(v) ? v.join(', ') : String(v));
    }
  }
  function msg(parts) {
    return (Array.isArray(parts) ? parts : [parts]).filter((p) => !isEmpty(p)).map(val).join(' ');
  }
  function lines(ls) {
    return (Array.isArray(ls) ? ls : []).map((l) => (l === null || l === undefined) ? ''
      : (Array.isArray(l) ? msg(l) : val(l))).join('\n');
  }
  return { T, loc, has, t, empty, isEmpty, fill, money, date, num, val, msg, lines };
}
'@
    $js.Replace('__MONEY0__', $money0).Replace('__MONEYU__', $moneyUnit).Replace('__MONEY__', $money).Replace('__DATE__', $date)
}

# Get-CardRenderJs — Karten der offenen Frage (agent.chat_prompts): JS-Quelltext einer Funktion
#   cardRender() mit { html(card), fromEntities(text, entities), esc }. card = core.fn_render_prompt {lines:[{kind,
#   text[, title]}]}: die DB liefert Klartext in der Sprache des Chats, nie HTML; hier wird jeder Wert escapt und nur dieser
#   Renderer setzt Tags (parse_mode HTML). Zeilenarten: head/label/total fett, quote (aufeinanderfolgende = ein Zitat-Block),
#   expand (aufklappbares Zitat mit Titel), row (aufeinanderfolgende ohne Leerzeile), warning (Warnzeichen davor, ausser die DB setzt es schon), hint kursiv,
#   list (items [{state: done|current|open, text}]), item (Listen im Chat, agent.tool_show_list: {symbol, name, value, note,
#   flag} -> „Symbol <b>Name</b> · Wert · Zusatz · ⚠️ Marke“, haengt ohne Leerzeile an label und aneinander); unbekannte Art =
#   Absatz, leere Zeilen entfallen. Laenger als 4096 Zeichen -> der laengste text/expand wird gekuerzt (item nie), notfalls
#   fallen Zeilen von hinten weg (Kopf bleibt).
#   fromEntities: Text + Telegram-Entities einer schon gesendeten Nachricht zurueck in HTML (getippte Karte aendern, ohne die
#   Formatierung zu verlieren; Offsets in UTF-16 wie JS-Strings). Test: workflow_lint (core.sub_send_chat_prompt; item: lib/workflow_lint_tap_exit.ps1).
function Get-CardRenderJs {
    @'
function cardRender() {
  const LIMIT = 4096;
  const esc = (s) => String(s).replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');
  const str = (v) => (v === null || v === undefined) ? '' : String(v).trim();
  const E = (cp) => String.fromCodePoint(cp);
  const VS = E(0xFE0F);
  const MARK = { done: E(0x2705), current: E(0x25B6) + VS, open: E(0x25FB) + VS };
  const WARN = E(0x26A0) + VS;
  const BLOCK = { quote: true, expand: true };
  function seg(l) {
    const k = String((l && l.kind) || 'text');
    const t = str(l && l.text);
    switch (k) {
      case 'head': case 'label': case 'total': return t ? '<b>' + esc(t) + '</b>' : '';
      case 'quote': return t ? esc(t) : '';
      case 'expand': { const ti = str(l.title); return t ? '<blockquote expandable>' + (ti ? '<b>' + esc(ti) + '</b>\n' : '') + esc(t) + '</blockquote>' : ''; }
      case 'warning': return t ? ((t.charAt(0) === WARN.charAt(0)) ? esc(t) : WARN + ' ' + esc(t)) : '';
      case 'hint': return t ? '<i>' + esc(t) + '</i>' : '';
      case 'list': return (Array.isArray(l.items) ? l.items : []).map((x) => { const s = str(x && x.text); return s ? (MARK[x.state] || MARK.open) + ' ' + esc(s) : ''; }).filter(Boolean).join('\n');
      case 'item': { const tail = [str(l.value), str(l.note)].filter(Boolean).map(esc).concat(str(l.flag) ? [WARN + ' ' + esc(str(l.flag))] : []);
        return str(l.name) ? (str(l.symbol) ? esc(str(l.symbol)) + ' ' : '') + '<b>' + esc(str(l.name)) + '</b>' + (tail.length ? ' · ' + tail.join(' · ') : '') : ''; }
      default: return t ? esc(t) : '';
    }
  }
  // Zitat-Bloecke zeigt Telegram als eigenen Block mit Abstand: davor und danach ein Zeilenumbruch, sonst zwei (Absatz).
  function join(lines) {
    const parts = [];
    for (const l of lines) {
      const s = seg(l);
      if (!s) continue;
      const k = String(l.kind || 'text');
      const prev = parts.length ? parts[parts.length - 1] : null;
      if (prev && k === 'quote' && prev.k === 'quote') { prev.s += '\n' + s; continue; }
      if (prev && k === 'row' && prev.k === 'row') { prev.s += '\n' + s; continue; }
      if (prev && k === 'item' && (prev.k === 'item' || prev.k === 'label')) { prev.s += '\n' + s; prev.k = 'item'; continue; }
      parts.push({ k, s });
    }
    let out = '';
    parts.forEach((p, i) => {
      const s = p.k === 'quote' ? '<blockquote>' + p.s + '</blockquote>' : p.s;
      if (i === 0) { out = s; return; }
      const near = BLOCK[p.k] || BLOCK[parts[i - 1].k];
      out += (near ? '\n' : '\n\n') + s;
    });
    return out;
  }
  function html(card) {
    let lines = ((card && Array.isArray(card.lines)) ? card.lines : []).filter((l) => l && typeof l === 'object').map((l) => Object.assign({}, l));
    let out = join(lines);
    for (let i = 0; i < 20 && out.length > LIMIT; i++) {
      let best = -1; let len = 0;
      lines.forEach((l, j) => { if ((l.kind === 'text' || l.kind === 'expand') && typeof l.text === 'string' && l.text.length > len) { best = j; len = l.text.length; } });
      if (best < 0 || len < 40) break;
      const cut = Math.max(20, len - (out.length - LIMIT) - 20);
      lines[best].text = lines[best].text.slice(0, cut).replace(/\s+\S*$/, '') + ' …';
      out = join(lines);
    }
    while (out.length > LIMIT && lines.length > 1) { lines = lines.slice(0, -1); out = join(lines); }
    return out.length > LIMIT ? out.slice(0, LIMIT) : out;
  }
  const TAG = { bold: 'b', italic: 'i', underline: 'u', strikethrough: 's', code: 'code', spoiler: 'tg-spoiler' };
  function fromEntities(text, entities) {
    const s = String(text || '');
    const ents = (Array.isArray(entities) ? entities : []).filter((e) => e && Number.isInteger(e.offset) && Number.isInteger(e.length) && e.length > 0);
    const open = {}; const close = {};
    ents.forEach((e, i) => {
      let o = ''; let c = '';
      if (TAG[e.type]) { o = '<' + TAG[e.type] + '>'; c = '</' + TAG[e.type] + '>'; }
      else if (e.type === 'text_link' && /^https?:\/\//.test(String(e.url || ''))) { o = '<a href="' + esc(e.url).replace(/"/g, '&quot;') + '">'; c = '</a>'; }
      else if (e.type === 'blockquote') { o = '<blockquote>'; c = '</blockquote>'; }
      else if (e.type === 'expandable_blockquote') { o = '<blockquote expandable>'; c = '</blockquote>'; }
      else return;
      (open[e.offset] = open[e.offset] || []).push({ i, len: e.length, o });
      (close[e.offset + e.length] = close[e.offset + e.length] || []).push({ i, len: e.length, c });
    });
    let out = '';
    for (let p = 0; p <= s.length; p++) {
      if (close[p]) out += close[p].sort((a, b) => a.len - b.len).map((x) => x.c).join('');
      if (open[p]) out += open[p].sort((a, b) => b.len - a.len).map((x) => x.o).join('');
      if (p < s.length) out += esc(s[p]);
    }
    return out;
  }
  return { html, fromEntities, esc };
}
'@
}

# Regulaerer Telegram-Send (sendMessage, keine Buttons) — Form 1:1 aus core.sub_error_notify.
#   -ParseMode: 'Markdown' | 'HTML' setzt additionalFields.parse_mode explizit. Nicht gesetzt = n8n-Default (Markdown).
#     Es gibt kein Plain: n8n (GenericFunctions.addAdditionalFields) macht aus einem leeren parse_mode still
#     'Markdown' -> echtes Plain = 'HTML' + HTML-escapter Text.
#   -OnError 'continueErrorOutput' schaltet den Fehler-Ausgang frei (fuer den Markdown->Plain-Fallback).
function New-TelegramSendNode {
    param([string]$Name, [int[]]$Pos, [string]$TextExpr, [Parameter(Mandatory)][string]$Message, [string]$ReplyWhenJs,
          [string]$ChatIdExpr = '__OWNER_CHAT_ID__',
          [switch]$NoEscape, [int]$MaxTries = 3, [int]$WaitBetweenTries = 2000,
          [string]$ParseMode, [string]$OnError, $DisableNotification = $null, [switch]$ForceReply)
    $addl = [ordered]@{ appendAttribution = $false }
    $mark = Resolve-MessageMark $Name $Message $ReplyWhenJs $DisableNotification; if ($null -ne $mark.Silent) { $addl['disable_notification'] = $mark.Silent }
    if ($PSBoundParameters.ContainsKey('ParseMode')) { $addl['parse_mode'] = $ParseMode }
    $params = [ordered]@{
        additionalFields = $addl
        chatId = $ChatIdExpr
        text   = (Resolve-TgTextExpr $TextExpr $NoEscape.IsPresent)
    }
    # -ForceReply: Telegram oeffnet das Eingabefeld als Antwort auf diese Nachricht. n8n kennt nur force_reply + selective,
    # keinen input_field_placeholder (Quelltext 2.49.8) -> der Hinweis steht im Text selbst.
    if ($ForceReply) { $params['replyMarkup'] = 'forceReply'; $params['forceReply'] = [ordered]@{ force_reply = $true; selective = $true } }
    New-TelegramSendShell $Name $Pos $mark.Note $params $MaxTries $WaitBetweenTries $OnError
}

# Telegram-Send (sendMessage) mit Inline-Keyboard (Antipp-Buttons -> callback_query). Wie
# New-TelegramSendNode (Attribution/Retry/Markdown-Escape des dynamischen Texts), zusaetzlich
# replyMarkup='inlineKeyboard' + eine Button-Reihe. $Buttons = Array @{ Text=<sichtbar>; Data=<callback_data> };
# -Rows statt -Buttons = mehrere Reihen (Array von Button-Arrays, z. B. ein Knopf je Reihe).
# Data ist kein Nutzer-Text (kein parse_mode) -> nicht escapt, darf eine n8n-Expression sein
# (z. B. "={{ 'confirm:' + ... }}"). n8n baut daraus reply_markup.inline_keyboard (GenericFunctions
# addAdditionalFields: rows[].row.buttons[].{text, additionalFields.callback_data}).
function New-TelegramInlineKeyboardSendNode {
    param([string]$Name, [int[]]$Pos, [string]$TextExpr, [array]$Buttons, [array]$Rows, [Parameter(Mandatory)][string]$Message, [string]$ReplyWhenJs,
          [string]$ChatIdExpr = '__OWNER_CHAT_ID__',
          [switch]$NoEscape, [int]$MaxTries = 3, [int]$WaitBetweenTries = 2000, $DisableNotification = $null,
          [string]$ParseMode = '', [string]$OnError = '')
    $toBtn = { param($b) [ordered]@{ text = $b.Text; additionalFields = [ordered]@{ callback_data = $b.Data } } }
    if (-not $Rows) { $Rows = @( ,@($Buttons) ) }
    $rowNodes = @($Rows | ForEach-Object { [ordered]@{ row = [ordered]@{ buttons = @($_ | ForEach-Object { & $toBtn $_ }) } } })
    $addl = [ordered]@{ appendAttribution = $false }
    $mark = Resolve-MessageMark $Name $Message $ReplyWhenJs $DisableNotification; if ($null -ne $mark.Silent) { $addl['disable_notification'] = $mark.Silent }
    if ($ParseMode) { $addl['parse_mode'] = $ParseMode }
    $params = [ordered]@{
            additionalFields = $addl
            chatId      = $ChatIdExpr
            text        = (Resolve-TgTextExpr $TextExpr $NoEscape.IsPresent)
            replyMarkup = 'inlineKeyboard'
            inlineKeyboard = [ordered]@{ rows = $rowNodes }
    }
    New-TelegramSendShell $Name $Pos $mark.Note $params $MaxTries $WaitBetweenTries $OnError
}

# Telegram editMessageText: nur fuer den Knopf-Ausgang und das Neu-Zeichnen veralteter Karten (workflow_lint). Text = fertiges,
# escaptes Telegram-HTML (Get-CardRenderJs); ohne replyMarkup entfernt Telegram die Tastatur (Privatchat: keine 48-h-Grenze). Nicht fatal.
function New-TelegramEditMessageNode {
    param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][int[]]$Pos, [Parameter(Mandatory)][string]$ChatIdExpr,
          [Parameter(Mandatory)][string]$MessageIdExpr, [Parameter(Mandatory)][string]$TextExpr)
    [ordered]@{
        parameters = [ordered]@{ resource = 'message'; operation = 'editMessageText'; messageType = 'message'; chatId = $ChatIdExpr; messageId = $MessageIdExpr
            text = (Resolve-TgTextExpr $TextExpr $true); additionalFields = [ordered]@{ appendAttribution = $false; parse_mode = 'HTML'; disable_web_page_preview = $true } }
        type = 'n8n-nodes-base.telegram'; typeVersion = 1.2; position = $Pos
        id = (New-Id); name = $Name; onError = 'continueRegularOutput'
        retryOnFail = $true; maxTries = 2; waitBetweenTries = 1000
        credentials = @{ telegramApi = $CRED_TELEGRAM }
    }
}

# ============================================================
# WEITERE GEMEINSAME NODE-BUILDER

# Baut das Workflow-Objekt (name, nodes, connections, settings); Save-WorkflowFile schreibt es als Datei.
# $Manifest (optional): per-Tool-Capability-Hashtable
#   @{ Category='<id>' } (id einer catalog.categories[] des eigenen Pakets) bzw. @{ Internal = $true } —
#   co-located in der Build-Funktion, damit ein neues Tool seine Capability nicht vergessen kann. Wird als
#   '_manifest' angehaengt; Build-/'_*'-Keys werden von Save-WorkflowFile nie serialisiert (reine Build-Zeit-
#   Metadaten). Der Katalog-Renderer (lib/catalog.ps1) zeigt nur Kategorien, die ein Tool nutzt; Titel, Beschreibung
#   und Beispiele stehen im Textkatalog (<pkg>.help.<id>.*).
function Build-Workflow {
    param([string]$Name, [array]$Nodes, $Connections, $Manifest = $null)
    # 'active' fehlt absichtlich: import:workflow setzt unpublished, deploy_workflows.sh publiziert danach.
    # errorWorkflow = die id von core.sub_error_notify, in build.ps1 per Name aus dem State aufgeloest
    # ($ErrorNotifyId), kein ID-Literal. core.sub_error_notify selbst ueberschreibt settings (kein
    # Self-Verweis -> keine Endlos-Alert-Schleife).
    $wf = [ordered]@{
        name        = $Name
        nodes       = $Nodes
        connections = $Connections
        settings    = [ordered]@{ executionOrder = 'v1'; errorWorkflow = $ErrorNotifyId }
    }
    if ($null -ne $Manifest) { $wf['_manifest'] = $Manifest }
    return $wf
}

# ============================================================
# MODELL ZUR LAUFZEIT — kein Config-Wert wird beim Bauen eingebacken.
# Jeder Workflow, der ein konfigurierbares Modell nutzt, liest den model_key bei jedem Lauf aus core.config
# (Pg-Knoten 'Load model config'); `lifeagents config set model <key> <wert>` wirkt damit ab dem naechsten Lauf.
# Die Zuordnung model_key -> n8n_model_id backt der Bau aus packages/core/seed/ai_models.json ein (dieselbe Quelle
# und Semantik wie der Umschalter; das Register aendert sich nur
# per Release, Seed und Bau lesen dieselbe Datei). config_test (4) prueft die Bezuege statisch.

# ============================================================
# ANTHROPIC MESSAGES (HTTP) — die eine Quelle fuer direkte Claude-Aufrufe ohne Agent/Chain.
# Fuer Pfade, die der lmChatAnthropic-Node nicht kann (darum HTTP statt nativem Node): Bild/PDF-Bloecke, Structured Output
# (output_config.format), Server-Tool web_search. Konsumenten: per Grep nach New-AnthropicMessagesNode.
# Bewusst kein -AnthropicCred-Override (kein Konsument braucht ihn; anders als New-LmChatNode).
# Denken: kein thinking-Parameter -> die 5.5-Generation denkt adaptiv; effort steuert die Tiefe.
# max_tokens grosszuegig (Denken zaehlt mit). Auswertung immer ueber Get-AnthropicResultJs (stop_reason).
# URL = der lokale LLM-Gateway (provisioning/llm_gateway, 127.0.0.1:8090) statt api.anthropic.com: er misst die
# Nutzung (Kosten-Report, Header x-lifeagents-workflow = Workflow) und reicht unveraendert weiter — gecacht wird hier nicht (Einmal-Aufruf ohne eigene
# Werkzeuge; ein Cache-Eintrag wuerde 1,25x/2x kosten und nie gelesen). Im Mock-Tier landet der Aufruf so beim
# Mock statt kostenpflichtig bei Anthropic.

. (Join-Path $PSScriptRoot 'js_json.ps1')   # ConvertTo-JsJson, ConvertTo-JsArray

# KI-Pause: Zustand der Anbieter-Fehler am lokalen Gateway (GET /__llm_status, provisioning/llm_gateway/server.js). Nie fatal:
# onError continue + alwaysOutputData (die Folge-Knoten werten ein leeres/fehlerhaftes Item als „kein Code“).
function New-LlmStatusNode {
    param([Parameter(Mandatory)][int[]]$Position, [string]$Name = 'Read LLM status')
    [ordered]@{
        parameters = [ordered]@{ url = 'http://127.0.0.1:8090/__llm_status'; options = [ordered]@{ timeout = 3000 } }
        type = 'n8n-nodes-base.httpRequest'; typeVersion = 4.2; position = @([int]$Position[0], [int]$Position[1])
        id = (New-Id); name = $Name; onError = 'continueRegularOutput'; alwaysOutputData = $true
    }
}
# Get-LlmPauseCodeJs — JS-Ausdruck: fester Gateway-Code eines gescheiterten Claude-Aufrufs oder 'other' (= kein KI-Pause-Fall).
# -MessageJs = JS-Ausdruck der n8n-Fehlermeldung. Reihenfolge: (1) der vom Gateway eingefuegte Code steht in der Meldung (LangChain
# reicht den Body bei 5xx/529 durch: '529 {"type":"error",...,"lifeagents_code":"overloaded"}') -> sicher dieser Anfrage zugeordnet;
# (2) n8n verpackt 4xx und 5xx ohne Body als HTTP-Ueberschrift ('Bad request - please check your parameters'), dann zaehlt der Gateway-Zustand, wenn
# der Fehler juenger als 2 Min ist und nach dem Start des letzten Erfolgs liegt; (3) sonst 'other'. -StatusNode = Knoten von
# New-LlmStatusNode. -Field 'code' | 'resume_at' (Datum des Anbieters, '' wenn keins).
function Get-LlmPauseCodeJs {
    param([Parameter(Mandatory)][string]$MessageJs, [string]$StatusNode = 'Read LLM status', [ValidateSet('code', 'resume_at')][string]$Field = 'code')
    $fromMsg = if ($Field -eq 'code') { '/"lifeagents_code":"([a-z_]+)"/' } else { '/"resume_at":"([0-9T:Z-]+)"/' }
    $fromState = if ($Field -eq 'code') { "String(e.code || 'other')" } else { "String(e.resume_at || '')" }
    $none = if ($Field -eq 'code') { "'other'" } else { "''" }
    "(() => { const msg = String($MessageJs || ''); const m = $fromMsg.exec(msg); " +
    "if (/`"lifeagents_code`":`"/.test(msg)) return m ? m[1] : $none; " +
    "const s = `$('$StatusNode').first().json || {}; const e = s.last_error; " +
    "const http = /^(Bad request|Authorization failed|Payment required|Forbidden|Your request is invalid|The service (is receiving|failed|was not able)|Bad gateway|Service unavailable|Gateway timed out)/.test(msg); " +
    "const okStart = s.last_ok_started_at || s.last_ok_at; " +
    "return (http && e && e.at && Date.parse(e.at) > Date.now() - 120000 && (!okStart || Date.parse(e.at) >= Date.parse(okStart))) ? $fromState : $none; })()"
}
