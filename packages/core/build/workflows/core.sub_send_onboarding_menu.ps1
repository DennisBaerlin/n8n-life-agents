#Requires -Version 7.6
# Dot-gesourct von build.ps1 (Helper + Script-Scope-Creds im Parent-Scope).
#
# --- core.sub_send_onboarding_menu -------
# Wiederverwendbare, deterministische Menue-Render-Mechanik (kein LLM, gratis) in zwei Ebenen: Uebersicht
# (Haushalt + ein Knopf je Bereich mit Fortschritt + "Weiter" auf den naechsten offenen Abschnitt) bzw. Bereich
# (nur dessen Abschnitte). Sendet einmal an chat_id. Aufgerufen nur an deterministischen Eintrittspunkten des
# Orchestrators (/onboarding-Command, Bereichs-Knopf onboarding:_area:<package>) bzw. von core.sub_onboarding_progress
# (nach einem geschlossenen Bereich, DB-gelatcht genau einmal je Uebergang) -> Folge-Turns erreichen diese
# Node nie -> Knopf-Spam strukturell unmoeglich (vgl. ConversationHandler.entry_points;
# Sub statt Guide-intern, weil ein 'sub' eigene Telegram-Sends haben darf, Praezedenz core.sub_error_notify).
#
# Eingang: chat_id, area (leer = Uebersicht). Ablauf:
#   Start -> Read onboarding status (core.fn_onboarding_overview(chat_id) + Menue-Texte in der Sprache des
#            Betrachters, Haupt-Credential, fail-open)
#         -> Build menu (Code: Status, Fortschritt, naechster Schritt, Text)
#         -> Which menu? (Switch auf area) -> Send overview | Send area <package> (statisches Inline-Grid je Ansicht).
#
# Generisches Paket-Onboarding, kein finance-Hardcode:
#   - Status runtime ueber eine fn core.fn_onboarding_overview(chat_id) (Core-Haushalt + alle aktiven Pakete).
#     chat_id durchgereicht -> per_user-Pakete (career) zeigen den Status der tappenden Person (DEFINER loest sie
#     intern auf, nie LLM).
#   - Button-Struktur build-time generisch ueber alle Pakete: Core-Haushalt + packages/<pkg>/onboarding/
#     sections.json in $OnboardingPackageOrder (abgeleitete Abhaengigkeits-Reihenfolge; ein neues Onboarding-Paket
#     erscheint ohne Edit).
#     n8n-Inline-Keyboard = statische fixedCollection (Button-Anzahl nicht laufzeit-dynamisch) -> die Struktur ist
#     build-time (alle Pakete sind build-time bekannt), Status + Text sind runtime. callback_data =
#     onboarding:<package>:<key> (der Orchestrator routet auf das <package>-Glied).
#   - Texte (Textkatalog, docs/package-contract.md §3.11): Abschnitts-Labels <pkg>.onboarding.<key> (Haushalt
#     core.onboarding.household), Bereichsnamen <pkg>.package.name und alle Menue-Saetze core.onboarding.menu.* kommen
#     als t-Map in der Sprache des Betrachters (Person -> Owner -> en); build-time steht nur die Key-Liste fest.
function Build-CoreSubSendOnboardingMenu {

    # --- Sektions-Liste (build-time): Core-Haushalt zuerst, dann die Pakete in Onboarding-Reihenfolge
    # ($OnboardingPackageOrder aus build.ps1 = abgeleitet aus den consumes-Abhaengigkeiten: wer Daten eines anderen
    # Pakets liest, kommt danach), je Paket nach ord. groupKey = Katalog-Key des Paketnamens (Ueberschrift im
    # Menue-Text); der Haushalt hat keine Gruppe (eine Zeile, immer vorn).
    $u8 = New-Object System.Text.UTF8Encoding($false)
    # gates = der Abschnitt sperrt den Plan-Schritt seines Pakets, solange er offen ist (sections.json "gates_advisor",
    # fehlt = sperrt; dieselbe Regel wie das Onboarding-Gate des Beraters, Get-OnboardingSectionKeys -NonGatingOnly).
    $SECTIONS = @( [ordered]@{ package = 'core'; key = 'household'; labelKey = 'core.onboarding.household'; groupKey = ''; gates = $true } )
    foreach ($op in $OnboardingPackageOrder) {
        $sf   = Join-Path $RepoRoot "packages\$($op.Package)\onboarding\sections.json"
        $secs = ([System.IO.File]::ReadAllText($sf, $u8) | ConvertFrom-Json) | Sort-Object ord
        foreach ($s in $secs) {
            $gates = -not ($s.PSObject.Properties.Name -contains 'gates_advisor' -and $s.gates_advisor -eq $false)
            $SECTIONS += [ordered]@{ package = "$($op.Package)"; key = "$($s.key)"; labelKey = "$($op.Package).onboarding.$($s.key)"; groupKey = "$($op.Package).package.name"; gates = $gates }
        }
    }
    # Onboarding-Plan-Schritt: je Berater-Domaene mit plan_step ($AdvisorPlanStepList, build.ps1) ein
    # empfohlener Schritt hinter den Abschnitten seines Pakets, kein Abschnitt (zaehlt nicht im Fortschritt, nicht im
    # "alles eingerichtet"-Latch). Zustand/Rechte/Daten-Reife runtime aus core.fn_advisor_plan_status (Read-Spalte plans).
    $PLANS = @($AdvisorPlanStepList | ForEach-Object { [ordered]@{ domain = $_.Domain; package = $_.Package } })
    $planSuffixes = @('btn_none', 'btn_draft', 'btn_draft_part', 'btn_gaps', 'btn_enter', 'btn_enter_one', 'btn_complete', 'btn_later', 'btn_owner', 'line_owner', 'line_none','line_draft', 'line_draft_part', 'line_enter', 'line_enter_one',
                      'line_gaps', 'line_complete', 'line_not_ready', 'line_later', 'intro', 'not_ready')
    $planKeys = @($AdvisorPlanStepList | ForEach-Object { $pk = $_.Package; $planSuffixes | ForEach-Object { "$pk.plan_step.$_" } }) +
                @($AdvisorPlanStepList | ForEach-Object { $_.ReadyKeys })
    $menuKeys = @(
        'core.onboarding.menu.owner_note', 'core.onboarding.menu.not_installed', 'core.onboarding.menu.progress',
        'core.onboarding.menu.owner_area','core.onboarding.menu.wait_household_area',
        'core.onboarding.menu.next', 'core.onboarding.menu.tap_section', 'core.onboarding.menu.area_done',
        'core.onboarding.menu.title', 'core.onboarding.menu.next_in_area', 'core.onboarding.menu.tap_next',
        'core.onboarding.menu.wait_household', 'core.onboarding.menu.all_done', 'core.onboarding.menu.footer_not_installed',
        'core.onboarding.menu.btn_next', 'core.onboarding.menu.btn_wait', 'core.onboarding.menu.btn_all_done',
        'core.onboarding.menu.btn_overview', 'core.onboarding.menu.done_area', 'core.onboarding.menu.skipped_area',
        'core.onboarding.menu.done_everything', 'core.onboarding.menu.setup_done_next', 'core.onboarding.menu.btn_first',
        'core.next_step.example_neutral'
    )
    # Naechster Schritt + Beispielfrage aus der DB (core.fn_get_next_step / _example), Reihenfolge wie Orchestrator und Guide.
    $nextOrder = Get-NextStepOrder $RepoRoot
    $textKeys = @($SECTIONS | ForEach-Object { $_.labelKey }) + @($OnboardingPackageOrder | ForEach-Object { "$($_.Package).package.name" }) + $menuKeys + $planKeys

    # --- Start (typisierter Sub-Eingang: chat_id) ---
    $start = [ordered]@{
        parameters  = [ordered]@{ workflowInputs = [ordered]@{ values = @( [ordered]@{ name = 'chat_id' }, [ordered]@{ name = 'area' },
            [ordered]@{ name = 'done_area' }, [ordered]@{ name = 'done_mode' } ) } }
        type        = 'n8n-nodes-base.executeWorkflowTrigger'
        typeVersion = 1.1
        position    = @(-840, 0)
        id          = (New-Id)
        name        = 'Start'
    }

    # --- Read onboarding status (Haupt-Credential: core_ro darf die Menue-Fenster nicht rufen, im Frei-SQL-Pfad waehlt das
    # Modell die chat_id selbst; fail-open: Lesefehler -> Code zeigt alles offen) ---
    # chat_id durchreichen -> fn_onboarding_overview rendert per_user-Pakete (career) mit dem Status der
    # tappenden Person (jeder sieht seine career-Sektionen; household-Pakete unveraendert). Die DEFINER-fn loest
    # die Person intern aus chat_id auf (nie LLM). Ohne chat_id wuerden alle per_user-Sektionen 'unknown' zeigen.
    # Textkatalog: dieselbe Abfrage holt die Menue-Texte (t) in der Sprache des Betrachters (chat_id ->
    # Person -> agent.fn_person_lang; nicht-numerische/Gruppen-chat_id -> Owner-Sprache).
    $read = Build-Pg 'Read onboarding status' @(-620, 0) `
        ("=SELECT core.fn_onboarding_overview((`$1::jsonb)->>'chat_id') AS overview, core.fn_advisor_plan_status((`$1::jsonb)->>'chat_id') AS plans, " +
         "s.step AS step, s.step->>'example' AS example, " +
         "core.fn_ui_texts(agent.fn_person_lang(agent.fn_resolve_sender(CASE WHEN (`$1::jsonb)->>'chat_id' ~ '^[0-9]{1,18}$' " +
         "THEN ((`$1::jsonb)->>'chat_id')::bigint END)->>'person_id')->>'lang', $(Get-UiKeysSql $textKeys)) AS t " +
         "FROM (SELECT core.fn_get_next_step(`$1::jsonb) AS step) s;") `
        ([ordered]@{ chat_id = "`$('Start').item.json.chat_id"; order = $nextOrder.OrderJs; plan_order = $nextOrder.PlanOrderJs; with_example = 'true' })
    $read['onError'] = 'continueRegularOutput'

    # --- Build menu (Code; runOnceForEachItem -> ein Objekt, kein Array) ---
    # Zwei Ebenen (Progressive Disclosure statt eines 16-Knopf-Grids): area leer -> Uebersicht (Haushalt + ein Knopf
    # je Bereich mit Fortschritt + "Weiter"-Knopf auf den naechsten offenen Abschnitt); area=<package> -> Bereich
    # (nur dessen Abschnitte + "Zur Uebersicht"). "Als Naechstes" = erster offener, nutzbarer Abschnitt in
    # Menue-Reihenfolge ($SECTIONS) -> der gefuehrte Pfad folgt der abgeleiteten Abhaengigkeits-Reihenfolge.
    # Emoji via String.fromCharCode/fromCodePoint (kein Emoji-Literal im .ps1: die Datei bleibt in jedem Editor und Terminal lesbar):
    # completed=U+2705, skipped=U+23ED, unknown=U+25FB, naechster Schritt=U+1F449. Status-Map aus
    # overview.sections, gekeyt auf '<package>:<key>'; fehlt der Status (Read-Fehler/Paket inaktiv) -> 'unknown'.
    $buildJs = @'
const SECTIONS = __SECTIONS_JSON__;
const AREAS = __AREAS_JSON__;
const PLANS = __PLANS_JSON__;
const NL = String.fromCharCode(10);
let ov = $json.overview;
if (typeof ov === 'string') { try { ov = JSON.parse(ov); } catch (e) { ov = {}; } }
ov = ov || {};
// Textkatalog Phase B: alle Texte aus der t-Map in der Sprache des Betrachters (Read onboarding status); fehlt ein Key
// (Lesefehler), steht der Key selbst da (sichtbar, kein Crash). Platzhalter {name} wie core.fn_ui_text.
let T = $json.t;
if (typeof T === 'string') { try { T = JSON.parse(T); } catch (e) { T = {}; } }
T = T || {};
const tx = (k, p) => { let s = String(T[k] || k); for (const n of Object.keys(p || {})) { s = s.split('{' + n + '}').join(String(p[n])); } return s; };
const label = (s) => tx(s.labelKey);
const group = (a) => (a && a.groupKey) ? tx(a.groupKey) : '';
const list = Array.isArray(ov.sections) ? ov.sections : [];
const st = {};
const fr = {};
for (const s of list) { st[s.package + ':' + s.key] = s.status; fr[s.package + ':' + s.key] = Array.isArray(s.for_roles) ? s.for_roles : null; }
const EMOJI = {
  completed: String.fromCharCode(0x2705),
  skipped: String.fromCharCode(0x23ED),
  unknown: String.fromCharCode(0x25FB)
};
const POINT = String.fromCodePoint(0x1F449);
// Install-UX-Phase 4: Knoepfe sind build-time (alle Pakete), aber nur aktive Pakete sind nutzbar. Liefert die fn
// active_packages, bekommen nicht aktive Bereiche im Text den Zusatz 'noch nicht dabei' (Tipp auf einen Abschnitt ->
// freundliche Antwort ueber agent.sub_dispatch_agent). Lesefehler (kein active_packages) -> KEIN Zusatz (fail-open).
const active = (ov.ok === true && Array.isArray(ov.active_packages)) ? ov.active_packages : null;
const usable = (pkg) => pkg === 'core' || active === null || active.includes(pkg);
const statusOf = (s) => st[s.package + ':' + s.key] || 'unknown';
// Mitglieder-Menue: viewer_role (fn_onboarding_overview) != owner -> nur persoenliche Bereiche (per_user) sind 'fuer dich';
// Haushalts-Bereiche richtet der Owner ein (ein Tipp darauf gibt einen Toast, core.fn_handle_onboarding_cb).
// Nur der positiv erkannte Owner bekommt die Owner-Sicht; ein unbekannter Betrachter (z. B. /onboarding in einer
// Gruppe: negative chat_id -> viewer_role null) die eingeschraenkte. Lesefehler (ov.ok fehlt) -> Owner-Sicht wie
// bisher (fail-open; die Rechte prueft ohnehin die DB beim Tipp).
const member = (ov.ok === true) && ov.viewer_role !== 'owner';
const pu = {}; for (const s of list) { if (s.per_user === true) pu[s.package] = true; }
const mine = (pkg) => !member || pu[pkg] === true;
const OWNER_NOTE = ' ' + tx('core.onboarding.menu.owner_note');
const NOT_INST = ' - ' + tx('core.onboarding.menu.not_installed');
// Haushalt-zuerst gilt auch fuer Mitglieder (Core-first-Gate der Paket-Agenten): solange der Owner den Haushalt
// nicht abgeschlossen hat, ist fuer ein Mitglied NICHTS offen -> kein Weiter auf einen Bereich, der sofort mit
// "erst Haushalt" antworten wuerde (sonst Kreis Menue <-> Agent).
const coreOpen = SECTIONS.some(s => s.package === 'core' && statusOf(s) === 'unknown');
const waitOwner = member && coreOpen;
// for_roles (Abschnitt gilt nur fuer diese Rollen, aus sections.json geseedet): der Owner immer, sonst nur die genannte Rolle.
const roleOk = (s) => { const r = fr[s.package + ':' + s.key]; return !member || !r || (ov.viewer_role != null && r.includes(ov.viewer_role)); };
const isOpen = (s) => !waitOwner && usable(s.package) && mine(s.package) && roleOk(s) && statusOf(s) === 'unknown';
const prog = (pkg) => { const ss = SECTIONS.filter(s => s.package === pkg); return { done: ss.filter(s => statusOf(s) !== 'unknown').length, total: ss.length }; };
const nextSection = SECTIONS.find(isOpen) || null;
// Onboarding-Plan-Schritt: Zustand aus der Read-Spalte plans (core.fn_advisor_plan_status). Verfuegbar, sobald kein sperrender
// Abschnitt (gates) des Pakets mehr offen ist; nur wer den Plan schreiben darf, bekommt ihn als naechsten Schritt.
// Fehlt die Zeile (Lesefehler/Paket inaktiv) -> kein Plan-Schritt (fail-closed: kein Knopf ins Leere).
const CLIP = String.fromCodePoint(0x1F4CB);
const pl = {};
let PL = $json.plans;
if (typeof PL === 'string') { try { PL = JSON.parse(PL); } catch (e) { PL = []; } }
for (const p of (Array.isArray(PL) ? PL : [])) { pl[p.domain] = p; }
const PT = (P, suffix, params) => tx(P.package + '.plan_step.' + suffix, params);
const planInfo = (P) => {
  const r = pl[P.domain];
  if (!r || !usable(P.package)) return null;
  const gatesOpen = SECTIONS.some(s => s.package === P.package && s.gates && statusOf(s) === 'unknown');
  const state = ['none', 'draft', 'gaps', 'complete', 'enter'].includes(r.state) ? r.state : 'none';
  const missing = Array.isArray(r.missing) ? r.missing : [];
  return { P, available: !waitOwner && !gatesOpen, writable: r.can_write === true, ready: r.ready !== false && missing.length === 0,
           state, open: Number(r.open || 0), missing, part: Number(r.part || 0), total: Number(r.parts_total || 0), entries: Number(r.handoffs_open || 0) };
};
// Stand aus core.fn_advisor_plan_status (core.fn_advisor_progress): Entwurf mit Teil k von m; enter = veroeffentlicht, Eintraege offen.
const planSfx = (i) => (i.state === 'draft' && i.part > 0 && i.total > 0) ? 'draft_part' : ((i.state === 'enter' && i.entries === 1) ? 'enter_one' : i.state);
const planParams = (i) => ({ open: i.state === 'enter' ? i.entries : i.open, part: i.part, total: i.total });
const planOpen = (P) => { const i = planInfo(P); return (i && i.available && i.writable && i.state !== 'complete') ? i : null; };
// Weiter-Ziel Plan: dieselbe Zustands-Regel wie core.fn_get_next_step (Gruss-Knopf): weder complete noch enter. Vereinbarte
// Eintraege eines veroeffentlichten Plans kommen ueber Liste und Gefuehrte Abfolge, die Plan-Zeile nennt sie trotzdem.
const planNext = (P) => { const i = planOpen(P); return (i && i.state !== 'enter') ? i : null; };
// Ziel eines offenen Plan-Schritts: reif -> plan:<domain> mit Zustands-Text; Mindestdaten fehlen -> der Onboarding-
// Abschnitt des ersten fehlenden Punkts (bestehende Route zum Erfass-Agenten, auch fuer einen schon erledigten Abschnitt).
const planTarget = (i) => {
  // label = voller Text fuer den Satz, btn = kurzer Text fuer den Knopf (plan_ready.<key>_short, sonst der Abschnitt)
  if (i.ready) { const l = PT(i.P, 'btn_' + planSfx(i), planParams(i)); return { label: l, btn: l, cb: 'plan:' + i.P.domain, first: false }; }
  // Unbekannter Abschnitt (Drift readiness_fn <-> sections.json) -> der Bereich selbst (nie ein Knopf, der wie der Plan heisst)
  const sec = SECTIONS.find(s => s.package === i.P.package && s.key === String(i.missing[0].section || '')) || null;
  const area = AREAS.find(a => a.package === i.P.package);
  // Der Knopf nennt das Fehlende (dein regelmäßiges Einkommen), nicht den Abschnitt, in dem es liegt; ohne Beispiele in Klammern.
  const k = i.P.package + '.plan_ready.' + String(i.missing[0].key || '');
  const place = sec ? label(sec) : group(area);
  return { label: T[k] ? tx(k).replace(/\s*\([^()]*\)$/, '') : place, btn: T[k + '_short'] ? tx(k + '_short') : place, cb: sec ? ('onboarding:' + sec.package + ':' + sec.key) : ('onboarding:_area:' + i.P.package), first: true };
};
const planLine = (i) => !i.available ? PT(i.P, 'line_later') : (!i.ready ? PT(i.P, 'line_not_ready') : PT(i.P, 'line_' + planSfx(i), planParams(i)));
const planHint = (i) => i.ready ? PT(i.P, 'intro')
  : PT(i.P, 'not_ready', { items: i.missing.map(m => {
      // Text des fehlenden Punkts aus dem Katalog; fehlt der Key (Drift), der Abschnitts-Name statt des rohen Keys
      const k = i.P.package + '.plan_ready.' + String(m.key || '');
      const s = SECTIONS.find(x => x.package === i.P.package && x.key === String(m.section || ''));
      return T[k] ? tx(k) : (s ? label(s) : group(AREAS.find(a => a.package === i.P.package)));
    }).join(', ') });
// Naechster Schritt: die Fertig-Karte EINES Pakets (done_area) zeigt auf dessen offenen Plan; sonst eine angefangene
// Beratung, die core.fn_get_next_step vor offene Abschnitte stellt (Angefangenes geht vor, gleicher Text wie der
// Weiter-Knopf; auch bei offenem Sperr-Abschnitt, ein Entwurf hat das Tor schon einmal passiert); sonst der erste
// offene Abschnitt und erst, wenn keiner mehr offen ist, der erste offene Plan (der Plan
// blockiert nie den Weg zu den anderen Bereichen und ist keine Einrichtungspflicht).
const doneArea = String($('Start').item.json.done_area || '');
const doneMode = String($('Start').item.json.done_mode || '');
let ST = $json.step;
if (typeof ST === 'string') { try { ST = JSON.parse(ST); } catch (e) { ST = null; } }
const donePlan = PLANS.map(planNext).find(i => i && i.P.package === doneArea) || null;
// Ohne Fertig-Karte entscheidet core.fn_get_next_step, ob Weiter auf einen Plan zeigt (eine Regel mit dem Gruss-Knopf); nur wenn
// die fn nichts liefert (Lesefehler), gilt die Menue-Regel mit derselben Zustands-Bedingung.
const stepOk = !!(ST && ST.ok === true);
const stepPlan = (!doneArea && stepOk && ST.kind === 'plan')
  ? (PLANS.map(planInfo).find(i => i && i.P.domain === ST.domain && i.writable) || null) : null;
const nextPlan = donePlan || stepPlan || ((stepOk || nextSection) ? null : (PLANS.map(planNext).find(i => i) || null));
const next = nextPlan ? null : nextSection;
const reqArea = String($('Start').item.json.area || '');
const area = AREAS.some(a => a.package === reqArea) ? reqArea : '';
// Der Marker sitzt auf dem Knopf, den der Text als "Als Naechstes" nennt: Uebersicht = global naechster Abschnitt,
// Bereich = naechster offener Abschnitt DIESES Bereichs.
const mark = area ? (SECTIONS.find(s => s.package === area && isOpen(s)) || null) : next;
// Die Zusaetze (OWNER_NOTE, NOT_INST) stehen nur im Text: auf dem Knopf sprengen sie die Laenge (docs/reference/ui.md
// *Knopf-Text*), und der Tipp oeffnet die Ansicht, die den Grund nennt.
const btn = {};
for (const s of SECTIONS) {
  btn[s.package + ':' + s.key] = (s === mark ? POINT + ' ' : '') + label(s);
}
const abtn = {};
const aline = {};
for (const a of AREAS) {
  const p = prog(a.package);
  const own = usable(a.package) && mine(a.package);
  abtn[a.package] = group(a) + (own ? ' (' + p.done + '/' + p.total + ')' : '');
  aline[a.package] = abtn[a.package] + (own ? '' : (usable(a.package) ? OWNER_NOTE : NOT_INST));
}
const lines = [];
if (area) {
  const a = AREAS.find(x => x.package === area);
  const p = prog(area);
  const inst = usable(area);
  lines.push(group(a) + (inst ? ' - ' + tx('core.onboarding.menu.progress', { done: p.done, total: p.total }) : NOT_INST), '');
  for (const s of SECTIONS.filter(x => x.package === area)) { lines.push((EMOJI[statusOf(s)] || EMOJI.unknown) + ' ' + label(s)); }
  // Plan-Zeile des Bereichs: Wer den Plan pflegen darf, sieht den Stand. Alle anderen sehen nur, wer ihn pflegt (der Grund zum
  // Plan-Knopf darunter), nie den Haushalts-Plan selbst.
  const infos = PLANS.filter(P => P.package === area).map(planInfo).filter(i => i);
  const areaPlans = infos.filter(i => i.writable);
  for (const i of areaPlans) { lines.push(CLIP + ' ' + planLine(i)); }
  for (const i of infos.filter(i => !i.writable)) { lines.push(CLIP + ' ' + PT(i.P, 'line_owner')); }
  lines.push('');
  const n = mark;
  const ap = areaPlans.map(i => planOpen(i.P)).find(i => i) || null;   // Bereichsansicht: auch ein Plan mit offenen Eintraegen ist dort der naechste Schritt
  if (!inst) { lines.push(tx('core.onboarding.menu.footer_not_installed')); }
  else if (!mine(area)) { lines.push(tx('core.onboarding.menu.owner_area')); }
  else if (waitOwner) { lines.push(tx('core.onboarding.menu.wait_household_area')); }
  else if (n) { lines.push(POINT + ' ' + tx('core.onboarding.menu.next', { label: label(n) }), tx('core.onboarding.menu.tap_section')); }
  else if (ap) { lines.push(POINT + ' ' + tx('core.onboarding.menu.next', { label: planTarget(ap).label }), '', planHint(ap)); }
  else { lines.push(tx('core.onboarding.menu.area_done')); }
} else {
  // Roter Faden: Aufruf aus core.sub_onboarding_progress nach einem geschlossenen Bereich -> Kopfzeile vor der Uebersicht
  // (done_mode done|skipped|all; Bereichsname aus dem Katalog, Haushalt = Abschnitts-Label). Sonst (/onboarding) ohne.
  if (doneMode === 'all') {
    lines.push(tx('core.onboarding.menu.done_everything', { example: String($json.example || tx('core.next_step.example_neutral')) }), '');
  } else if (doneArea) {
    const da = AREAS.find(x => x.package === doneArea);
    const daName = da ? group(da) : (SECTIONS.filter(s => s.package === doneArea).map(label)[0] || doneArea);
    lines.push(tx(doneMode === 'skipped' ? 'core.onboarding.menu.skipped_area' : 'core.onboarding.menu.done_area', { area: daName }), '');
  }
  const use = SECTIONS.filter(s => usable(s.package) && mine(s.package));
  const done = use.filter(s => statusOf(s) !== 'unknown').length;
  lines.push(tx('core.onboarding.menu.title', { done: done, total: use.length }), '');
  for (const s of SECTIONS.filter(x => x.package === 'core')) { lines.push((EMOJI[statusOf(s)] || EMOJI.unknown) + ' ' + label(s) + (mine('core') ? '' : OWNER_NOTE)); }
  let missing = 0;
  for (const a of AREAS) {
    const p = prog(a.package);
    if (!usable(a.package)) { missing++; lines.push(EMOJI.unknown + ' ' + aline[a.package]); continue; }
    lines.push((p.done >= p.total ? EMOJI.completed : EMOJI.unknown) + ' ' + aline[a.package]);   // Mitglied: Haushalts-Status nur zur Info
    // Plan-Info-Zeile unter dem Bereich, sobald der Plan-Schritt verfuegbar ist (und der Betrachter ihn pflegt)
    for (const i of PLANS.filter(P => P.package === a.package).map(planInfo)) {
      if (i && i.writable && i.available) { lines.push('   ' + CLIP + ' ' + planLine(i)); }
    }
  }
  lines.push('');
  if (nextPlan) {
    const t = planTarget(nextPlan);
    // 'Einrichtung fertig' nur, wenn die Kopfzeile das nicht schon sagt (done_mode all = 'Alles eingerichtet')
    lines.push(POINT + ' ' + tx((nextSection || doneMode === 'all') ? 'core.onboarding.menu.next' : 'core.onboarding.menu.setup_done_next', { label: t.label }));
    lines.push('', planHint(nextPlan));
  } else if (next) {
    const ng = group(AREAS.find(x => x.package === next.package));
    lines.push(POINT + ' ' + (ng ? tx('core.onboarding.menu.next_in_area', { label: label(next), area: ng }) : tx('core.onboarding.menu.next', { label: label(next) })));
    lines.push(tx('core.onboarding.menu.tap_next'));
  } else if (waitOwner) {
    lines.push(tx('core.onboarding.menu.wait_household'));
  } else {
    lines.push(tx('core.onboarding.menu.all_done'));
  }
  // Install-UX-Phase 6: ausblenden geht nicht (n8n-Tastatur ist build-time, Issue #19955) -> wenigstens sagen,
  // wie ein 'noch nicht dabei'-Bereich dazukommt.
  if (missing > 0) {
    lines.push('');
    lines.push(tx('core.onboarding.menu.footer_not_installed'));
  }
}
// Weiter-Knopf (nur Uebersicht): Ziel = naechster offener Abschnitt; alles erledigt -> zurueck zur Uebersicht
// (callback_data darf nicht leer sein, die Knopf-Anzahl ist build-time fest).
// Offener Plan-Schritt -> Weiter auf plan:<domain> ("Weiter: Finanzplan erstellen") bzw. bei fehlenden Mindestdaten auf
// den ersten fehlenden Abschnitt ("Zuerst: ...").
const nt = nextPlan ? planTarget(nextPlan) : null;
let next_text = nt ? (POINT + ' ' + tx(nt.first ? 'core.onboarding.menu.btn_first' : 'core.onboarding.menu.btn_next', { label: nt.btn }))
  : (next ? (POINT + ' ' + tx('core.onboarding.menu.btn_next', { label: label(next) })) : (waitOwner ? tx('core.onboarding.menu.btn_wait') : (EMOJI.completed + ' ' + tx('core.onboarding.menu.btn_all_done'))));
let next_cb = nt ? nt.cb : (next ? ('onboarding:' + next.package + ':' + next.key) : 'onboarding:_area:');
// Weiter-Knopf der Uebersicht (ohne Fertig-Karte eines Pakets): Text + Ziel aus core.fn_get_next_step, damit Menue und
// Gruss-Knopf nie verschiedene Schritte nennen. Fehlt der Schritt (Lesefehler) oder ist keiner offen -> die Regel oben.
const useStep = !area && !doneArea && ST && ST.ok === true && (ST.kind === 'section' || ST.kind === 'plan') && ST.button && ST.data;
if (useStep) { next_text = ST.button; next_cb = ST.data; }
// Plan-Knopf der Bereichsansicht je Domain (Knopf-Anzahl build-time fest): nicht pflegbar -> Hinweis (Tipp gibt den
// Toast des Handlers); noch nicht verfuegbar / kein Status -> zurueck in den Bereich; sonst das Ziel wie oben.
const pbtn = {};
const pcb = {};
for (const P of PLANS) {
  const i = planInfo(P);
  if (i && !i.writable) { pbtn[P.domain] = CLIP + ' ' + PT(P, 'btn_owner'); pcb[P.domain] = 'plan:' + P.domain; }
  else if (!i || !i.available) { pbtn[P.domain] = CLIP + ' ' + PT(P, 'btn_later'); pcb[P.domain] = 'onboarding:_area:' + P.package; }
  else {
    const t = planTarget(i);
    pbtn[P.domain] = (t.first ? POINT + ' ' + tx('core.onboarding.menu.btn_first', { label: t.btn }) : CLIP + ' ' + t.btn);
    pcb[P.domain] = t.cb;
  }
}
const back_text = tx('core.onboarding.menu.btn_overview');
return { json: { text: lines.join(NL), btn, abtn, next_text, next_cb, pbtn, pcb, back_text, area, chat_id: $('Start').item.json.chat_id } };
'@
    $secObjs  = @($SECTIONS | ForEach-Object { [ordered]@{ package = $_.package; key = $_.key; labelKey = $_.labelKey; groupKey = $_.groupKey; gates = [bool]$_.gates } })
    $areaObjs = @($OnboardingPackageOrder | ForEach-Object { [ordered]@{ package = $_.Package; groupKey = "$($_.Package).package.name" } })
    $buildJs = $buildJs.Replace('__SECTIONS_JSON__', (ConvertTo-JsArray $secObjs)).Replace('__AREAS_JSON__', (ConvertTo-JsArray $areaObjs)).Replace('__PLANS_JSON__', (ConvertTo-JsArray $PLANS))
    $build = [ordered]@{
        parameters  = [ordered]@{ jsCode = $buildJs; mode = 'runOnceForEachItem' }
        type        = 'n8n-nodes-base.code'
        typeVersion = 2
        position    = @(-400, 0)
        id          = (New-Id)
        name        = 'Build menu'
    }

    # --- Which menu? (Switch auf area): je Bereich ein Ausgang -> sein Send, Fallback (extra, zuletzt) = Uebersicht.
    # Ein Send je Ansicht, weil das n8n-Inline-Keyboard eine statische fixedCollection ist (Knopf-Anzahl build-time).
    $areaCases = @($OnboardingPackageOrder | ForEach-Object {
        @{ Left = "={{ String(`$json.area || '') }}"; Type = 'string'; Op = 'equals'; Right = $_.Package; OutputKey = $_.Package }
    })
    $switch = Build-Switch 'Which menu?' @(-180, 0) $areaCases

    # --- Send-Nodes (New-TelegramInlineKeyboardSendNode -Rows, ein Knopf je Reihe) ---
    # Text = Ausdruck auf $json.text (der Helfer escapt ihn). Knopf-Text = Ausdruck auf die von 'Build menu'
    # berechnete Beschriftung (Marker naechster Schritt, Fortschritt); Ersatz = der
    # Katalog-Key (kein fest deutscher Text). callback_data build-time, nur der Weiter-Knopf ist ein Ausdruck (Ziel =
    # naechster offener Abschnitt). '_area' ist reserviert: ein Paketname beginnt nie mit '_'.
    $chatExpr = "={{ `$('Start').item.json.chat_id }}"
    $sectionBtn = { param($s) $id = "$($s.package):$($s.key)"; @{ Text = "={{ (`$json.btn || {})['$id'] || '$($s.labelKey)' }}"; Data = "onboarding:$id" } }
    $ovRows = @( ,@( @{ Text = '={{ $json.next_text }}'; Data = '={{ $json.next_cb }}' } ) )
    foreach ($s in @($SECTIONS | Where-Object { $_.package -eq 'core' })) { $ovRows += ,@( (& $sectionBtn $s) ) }
    foreach ($op in $OnboardingPackageOrder) {
        $ovRows += ,@( @{ Text = "={{ (`$json.abtn || {})['$($op.Package)'] || '$($op.Package).package.name' }}"; Data = "onboarding:_area:$($op.Package)" } )
    }
    $sendNodes = @()
    $switchOuts = @()
    $y = 200
    foreach ($op in $OnboardingPackageOrder) {
        $rows = @()
        foreach ($s in @($SECTIONS | Where-Object { $_.package -eq $op.Package })) { $rows += ,@( (& $sectionBtn $s) ) }
        # Plan-Knopf je Berater-Domaene des Pakets: Text + Ziel runtime (pbtn/pcb aus Build menu), Anzahl build-time fest.
        foreach ($P in @($PLANS | Where-Object { $_.package -eq $op.Package })) {
            $rows += ,@( @{ Text = "={{ (`$json.pbtn || {})['$($P.domain)'] || '$($P.package).plan_step.btn_none' }}"; Data = "={{ (`$json.pcb || {})['$($P.domain)'] || 'onboarding:_area:$($P.package)' }}" } )
        }
        $rows += ,@( @{ Text = '={{ $json.back_text }}'; Data = 'onboarding:_area:' } )
        $n = "Send area $($op.Package)"
        $sendNodes += New-TelegramInlineKeyboardSendNode $n -Message 'reply' @(40, $y) '={{ $json.text }}' -Rows $rows -ChatIdExpr $chatExpr
        $switchOuts += ,@( E $n )
        $y += 200
    }
    $sendNodes += New-TelegramInlineKeyboardSendNode 'Send overview' -Message 'reply' @(40, 0) '={{ $json.text }}' -Rows $ovRows -ChatIdExpr $chatExpr
    $switchOuts += ,@( E 'Send overview' )   # extra (Fallback zuletzt) = Uebersicht

    $sticky = Build-Sticky 'Doc: Überblick' @(-860, -360) -Header 'Ablauf' `
        'core.sub_send_onboarding_menu — Onboarding-Menü in zwei Ebenen (deterministisch, KEIN LLM)' `
        'Start (chat_id, area; optional done_area + done_mode aus core.sub_onboarding_progress = Kopfzeile <Bereich> eingerichtet / übersprungen / alles eingerichtet vor der Übersicht, Roter Faden) -> Read onboarding status (core.fn_onboarding_overview(chat_id) + Menütexte als t-Map in der Sprache des Betrachters, Haupt-Credential, fail-open) -> Build menu (Code: Status je Abschnitt U+2705 erledigt / U+23ED übersprungen / U+25FB offen, gekeyt auf <package>:<key>; nächster Schritt = erster offener, nutzbarer Abschnitt in Menü-Reihenfolge, markiert mit U+1F449) -> Which menu? (Switch auf area) -> Send overview (area leer: Weiter-Knopf auf den nächsten Abschnitt + Haushalt + ein Knopf je Bereich mit Fortschritt, callback onboarding:_area:<package>) bzw. Send area <package> (nur dessen Abschnitte, callback onboarding:<package>:<key>, plus Zur Übersicht). TEXTE aus dem Textkatalog (Phase B): Abschnitte <pkg>.onboarding.<key> (Haushalt core.onboarding.household), Bereichsnamen <pkg>.package.name, Menüsätze core.onboarding.menu.*; Sprache = die des Betrachters (Person -> Owner -> en). REIHENFOLGE build-time: Haushalt zuerst, dann $OnboardingPackageOrder (Get-OnboardingPackageOrder, lib/agent_routing.ps1: wer per consumes Daten eines anderen Onboarding-Pakets liest, kommt danach; Gleichstand haushaltsweit vor persönlich, dann Name). Aufrufer: /onboarding-Command (area leer), der Orchestrator-Callback onboarding:_area:<package> und core.sub_onboarding_progress (nach einem geschlossenen Bereich, DB-Latch: genau einmal je Übergang) -> nur deterministische Eintrittspunkte, kein Knopf-Spam. Abschnitts-Tap -> Orchestrator-Switch auf das <package>-Glied: core -> agent.guide, Paket -> sein Onboarding-Agent. per_user-Pakete (career) zeigen den Status der TAPPENDEN Person (DEFINER-fn löst sie aus chat_id auf, nie LLM). Knopf-STRUKTUR build-time (n8n-Inline-Keyboard = statische fixedCollection -> ein Send je Ansicht); Knopf-TEXT Ausdruck auf $json.btn/abtn/next_text/back_text -> nicht aktive Pakete (fn active_packages) tragen im Text den Zusatz noch nicht dabei, eine Fußzeile verweist auf die Doku-Seite zum Dazunehmen (ausblenden geht nicht, Issue #19955). MITGLIEDER: viewer_role != owner -> nur persönliche Bereiche (per_user je Sektion aus der fn) zählen als offen (Weiter/Als Nächstes/Zähler), bei Haushalts-Bereichen nennt der Text, wer einrichtet; ihre Taps laufen über core.fn_handle_onboarding_cb (Registry, member_permeable) und geben dort einen Toast. PLAN-SCHRITT (2026-10-28): je Berater-Domäne mit advisors.<domain>.plan_step ($AdvisorPlanStepList) ein empfohlener Schritt hinter den Abschnitten ihres Pakets, KEIN Abschnitt (zählt nicht im Fortschritt und nicht im alles-eingerichtet-Latch). Zustand, Rechte und Daten-Reife aus der Read-Spalte plans (core.fn_advisor_plan_status, Haupt-Credential, core_ro gesperrt): verfügbar, sobald kein sperrender Abschnitt (sections.json gates_advisor, fehlt = sperrt) des Pakets offen ist; Bereichsansicht = Zeile U+1F4CB + Knopf (pbtn/pcb), Übersicht = Info-Zeile unter dem Bereich. Weiter zeigt auf den Plan, wenn die Fertig-Karte genau dieses Pakets kommt (done_area) oder core.fn_get_next_step einen Plan nennt (eine Regel mit dem Gruß-Knopf, nie complete oder enter); der Text sagt dann freiwillig-aber-hilfreich (<pkg>.plan_step.intro). Reif -> callback plan:<domain> (Orchestrator Plan route? -> advisor_agent); Zeile und Knopf zeigen den Stand (Entwurf: Teil k von m; enter = veröffentlicht, aber noch n Einträge offen, Einzahl *_enter_one); Mindestdaten fehlen (readiness_fn) -> Hinweis <pkg>.plan_step.not_ready mit den fehlenden Punkten (<pkg>.plan_ready.<key>) und Knopf Zuerst: <Abschnitt> = onboarding:<pkg>:<abschnitt> (Erfass-Agent). Nicht pflegbar (Mitglied am Haushalts-Plan) -> Zeile nennt, wer pflegt; Knopf-Tipp = Toast. NÄCHSTER SCHRITT: der Weiter-Knopf der Übersicht (ohne Fertig-Karte eines Pakets) kommt aus core.fn_get_next_step (dieselbe Regel und Reihenfolge wie der Gruß-Knopf im Orchestrator, Get-NextStepOrder; callback mit Suffix :next = Tipp-Prüfung core.fn_check_next_step_tap), die Fertig-Karte nennt die Beispielfrage (core.fn_get_next_step_example); Abschnitte mit for_roles zählen für Mitglieder nur bei passender Rolle.' 380 1040

    $nodes = @($start, $read, $build, $switch) + $sendNodes + @($sticky)
    $conns = [ordered]@{
        'Start'                  = @{ main = @( ,@( E 'Read onboarding status' ) ) }
        'Read onboarding status' = @{ main = @( ,@( E 'Build menu' ) ) }
        'Build menu'             = @{ main = @( ,@( E 'Which menu?' ) ) }
        'Which menu?'            = @{ main = $switchOuts }
    }

    return Build-Workflow 'core.sub_send_onboarding_menu' $nodes $conns
}
