# Referenz zu `packages/CLAUDE.md` — Gründe, Fallen, Entscheidungen

On-demand lesen; **keine Regeln** (die stehen in `packages/CLAUDE.md`, DB-Gesetze in `.claude/rules/sql.md`). Hier steht nur, was Code und Köpfe nicht sagen. Paket-Vertrag (Manifest, Registries, Katalog, Befehle, Services) → `docs/package-contract.md`; fn-Verträge → `docs/fn_catalog.md` (generiert); Build-Mechanik → Köpfe in `scripts/build/lib/`.

## Migrations-Modell

Dev und Auslieferung fahren dieselben Dateien in vier Phasen, aber in anderer Folge; Gates und Ledger → Kopf von `packages/core/db/core.schema_version_init.sql`:

| Phase | Dateien | Läuft |
|---|---|---|
| 1 | `packages/<pkg>/db/*.sql` (Baseline-Inits) | bei jedem Apply |
| 2 | `V{NNN}__*.sql` | genau einmal |
| 3 | `R__*.sql` (Views, Functions) | bei geändertem Inhalt |
| 4 | `packages/core/db/util/util_*.sql` (Hardening, RO-Rollen, Grants) | bei jedem Apply |

- **Falle, Folge der Pakete:** Dev (`scripts/db_apply.ps1`) fährt jede Phase über alle Pakete, `R__` nach vollem Pfad, also career vor core. Die Auslieferung (`provisioning/lib/apply_schema.sh`) fährt erst Core ganz, dann je Paket alle Phasen. Eine career-`R__`-fn in `LANGUAGE sql`, die eine neue Core-`R__`-fn ruft, kann darum nur in Dev scheitern.
- **2 vor 3:** Ein Spalten-Rename muss stehen, bevor der View-Recreate die Spalte liest. **4 zuletzt:** `GRANT … ON ALL TABLES/FUNCTIONS` trifft nur, was schon existiert. In der Auslieferung läuft Phase 4 nur im Core-Lauf, also vor den Paketen: Ein Paket-Grant in `util_*.sql` fehlte dort. Paket-Rechte setzen `_emit_pkg_owner_grants` und `core.fn_provision_package_roles`.
- **Reihenfolge der Inits:** Dateiname, Core vor den Paketen. Sie trägt: Fremdschlüssel zeigen auf früher angelegte Tabellen (`agent.persons`, `agent.advisor_plans`), und `core.config` lässt seine Modell-Fremdschlüssel still weg, wenn `agent.ai_models` fehlt. Die Auslieferung zieht im Core `schema_version`, `ai_models` und `core.config` vor.
- **Inner Loop:** `db_apply.ps1 -File` auf eine Einzeldatei umgeht die Prüfsumme, `-Repeatable <glob>` nicht.
- **Rollen-Kette:** Haupt-Credential (Owner/DDL) → `<pkg>_rw`/`<pkg>_ro` (`core.fn_provision_package_roles`) → `core_ro` → `context_ro`, siehe unten.

## Struktur-Invariante

Die Regeln stehen im Kopf von `scripts/layout_lint.ps1`. Erweitern heißt: die Arrays im Skript ändern (`$L1Dirs`/`$L1Files`, `$L2Subdirs`, Bucket-Zweige in `Test-L3Path`) bzw. `scripts/build/retired_paths_allowlist.json` mit Begründung je Eintrag. Core hat bewusst kein `onboarding/`: `$L2Subdirs` erlaubt den Ordner, `$L2Required` verlangt ihn nicht. Suffix-Semantik von Spalten prüft sqlfluff nicht.

## Rollen und Cross-Schema

Vertrag → `docs/package-contract.md` §4; Rollen → Köpfe von `util_create_core_ro.sql`, `util_create_context_ro.sql`, `R__fn_provision_package_roles.sql`.

- **Warum die Cross-Schema-Lese-Regel ein Gesetz ist:** `core.fn_fetch_context` war INVOKER und las `core.context_renderers` unter `context_ro`. `load_context` war dadurch monatelang gebrochen, und kein Test sah es, weil db_test als Superuser läuft.
- **Fenster-Sonderfälle** (Liste der Fenster = EXECUTE-Grants in `fn_provision_package_roles`): `core.fn_check_write_permission` delegiert nur an das agent-Primitiv, das für Paket-Rollen unerreichbar bleibt; die estate-Write-fns prüfen damit unter `estate_rw` den `adults_only`-Backstop. `core.fn_person_chat_id` (Umkehrung von `fn_resolve_sender`) braucht `estate.fn_create_case` für den Guard `subject_is_sender`; nur `<pkg>_rw` darf sie rufen.
- **Cross-Paket-Read Oberfläche A** (stehende Plan-Zeile): Die provider-fn bleibt eine einfache STABLE-fn ohne Grant, weil sie im DEFINER-Kontext von `core.fn_fetch_context` gelesen wird; so entsteht kein neues Fenster. **Oberfläche C** (Werkzeug unter `<pkg>_ro`): `SECURITY DEFINER` + Grant beim Provider, nie in core.
- **Offen:** Das Chat-Memory der Agenten läuft über das Haupt-Credential statt über eine Paket-Rolle.

## Workflow-Lifecycle

Mechanik → Köpfe von `scripts/build/lib/workflow_lifecycle.ps1`, `builder_discovery.ps1` und `scripts/build/build.ps1`.

- **Zwei Onboarding-Tore im finance-Berater:** Das Core-first-Tor (`gates.coreOnboarding`) ist der Boden, das per Config schaltbare Tor des Beraters (`refuse`, `feature.onboarding_gate`) danach die strengere Stufe. career leitet dort nicht um, sondern ergänzt einen Prompt-Abschnitt: Der career_advisor ist selbst der Onboarding-Agent.
- **`core.services` ist kein Build-Input:** `build.ps1` hat keinen DB-Zugriff und löst Aliase aus dem Manifest und den Dateinamen auf; die Tabelle füllt erst der Seed.

## Command-Registry

Vertrag → `docs/package-contract.md` §2 (`commands`), Abdeckung → Kopf von `scripts/command_lint.ps1`.

- **`PACK_BUDGET`** im Orchestrator (`Split help`) spiegelt `$PackBudget` in `scripts/build/lib/catalog.ps1`. Kein Lint fängt die Drift, beide zusammen ändern.

## Build-Gotchas

Kurzform = Checkliste in `packages/CLAUDE.md` *Build-Gotchas*; hier Symptome und Gründe.

- **IF-Operator:** n8n veröffentlicht unbekannte Operatoren (`largerEqual`) und wertet sie zur Laufzeit still als false. So feuerten alle Dubletten-Backstops der `create_*`-Werkzeuge nie; unbemerkt, weil der True-Zweig nur bei echter Dublette läuft. Abgesichert: `infra_cases.json` ic08.
- **`queryReplacement` droppt leere Werte:** Ein einziger leerer Wert ergibt `there is no parameter $1`; ein leerer Wert zwischen anderen verschiebt die Parameter (`invalid input syntax for type integer: "<Folgewert>"`). Ein JSON-Objekt ist nie leer und wird nicht zerteilt, darum der eine `jsonb`-Parameter.
- **`$fromAI`:** Ein Apostroph in der Beschreibung ergibt `Unbalanced parentheses while parsing $fromAI call`. Ob ein Feld Pflicht ist (`Required → at <feld>`), entscheidet allein das 4. Argument; `schema.required:false` im resourceMapper wirkt nicht.
- **Tool-Input an zwei Stellen:** `executeWorkflowTrigger` gibt nur deklarierte `workflowInputs` weiter. Ein nur am Agent-Node gemappter Input kommt ohne Meldung als `undefined` an.
- **Veröffentlichen:** `Cannot publish workflow … references workflow … which is not published` heißt Aufrufer vor Aufgerufenem; `import:workflow` setzt `active` nicht, und der Telegram-Webhook läuft nur bei `active=True`.
- **Ausdrücke:** `Text + Bedingung ? a : b` liest JavaScript als `(Text + Bedingung) ? a : b`; das Ergebnis ist dann nur `a`, eine Karte bestand so allein aus ihrem Warn-Satz. `workflow_lint` prüft nur die Syntax, diese Rangfolge fällt nicht auf. `}}` beendet einen Ausdruck auch innerhalb eines String-Literals; das fängt der Lint, weil er wie n8n am ersten `}}` zerlegt.
- **Export-JSON:** Einfache Anführungszeichen stehen dort als Sequenz `\u0027`. Das Edit-Werkzeug dekodiert vorher und findet die Stelle nicht → in PowerShell literal ersetzen (`[char]92 + 'u0027'`) oder beim Neuschreiben echte `'` nehmen.
- **Telegram-Entities:** Die n8n-Signatur hängt als Link-Entity an, ihr Byte-Offset stimmt bei Mehrbyte-Zeichen nicht (`can't parse entities … at byte offset N`). Im Legacy-Markdown bricht ein einzelnes `_`, `*` oder `[` aus DB-Werten oder Workflow-Namen den Send, gepaarte Unterstriche werden still kursiv (`agent.toolhumanapproval`). Das trifft auch den Fehler-Alarm, wenn der gemeldete Workflow so heißt.
- **Agent-Antworten an den Chat** gehen nur durch `New-TelegramRelayChain`, ohne Markdown-Versuch mit Rückfall: `retryOnFail` zusammen mit `onError=Continue` ist in n8n defekt (GH #10763), und ein leeres `parse_mode` setzt n8n still auf Markdown.
- **Telegram-Send hängt 3–5 Min (KNOWN ISSUE):** Modell und Tool sind schnell fertig, die Nachricht kommt erst Minuten später; nur am Telegram-Node, nach einem n8n-Neustart weg, `curl` zur Telegram-API ist schnell. Ursache: Node.js ab 19 hält Verbindungen offen (`keepAlive:true`); schließt Telegram einen ruhenden Socket, bleibt er im Pool → `ECONNRESET` oder Hänger bis zum Zeitlimit. Kein IPv6-, DNS- oder Ressourcen-Problem. Wir warten auf n8n (GH #24007, #18762, #14310): Der Telegram-Node hat keinen Schalter dafür. Notlösung: den Relay-Send auf einen HTTP-Request-Node mit rund 20 s Zeitlimit und Retry umstellen.
- **Free-SQL (`postgres_select`):** Das Modell rät Spaltennamen; ohne `continueRegularOutput` beendet `column "…" does not exist` den Lauf, mit ihm korrigiert der Agent in einer Iteration. Der Spickzettel `packages/finance/kern/lib/view_hints.ts` ist die Ausnahme von „keine Spaltenliste im Prompt“: Fehlabfragen kommen fast nur von geratenen Namensspalten. Eine Lese-Funktion wurde verworfen, ihr Zusatzaufruf kostet denselben Schritt wie der Fehlversuch.
- **HITL-Gate:** `owner_only` ist doppelt gesichert, im Gate und in der DB-fn (`fn_advisor_save_section`, `fn_advisor_publish_plan`, `fn_set_context_facts`). Das Auflösen des Absenders hat bewusst kein `onError`: Ein DB-Fehler stoppt hart, statt jemanden durchzulassen. Einen Test-Bypass gibt es nicht, alle Tiers tippen die Karte über den echten Eingang. Der `test_e2e`-Schalter (`__e2e_finance__`, `__e2e_monitor__`) bleibt: Er trennt Schreibtests von echten Daten.
- **Array-Form:** Kollabiert PowerShell ein einzelnes Array-Element zum Objekt, meldet n8n beim Veröffentlichen `Model Selector: Error validating node parameters` bzw. beim PUT `connections.X.main (invalid_type): Expected array, received object`.
- **Vergessener `$nodes`-Akkumulator:** `build.ps1` prüft nicht, ob jede Verbindung einen Knoten hat; erst `import:workflow` meldet `unknown_connection_target`. `workflow_lint` fängt es vorher.
- **Prompt-Caching:** Der Anthropic-Chat-Node v1.5 hat keine Option dafür (erst v1.6 ab n8n 2.37, Standard aus; geprüft 2.44.4), und die setzt nur den oberen Haltepunkt, also kein Treffer über Gespräche hinweg. Darum setzt der LLM-Gateway die Haltepunkte. Einmal-Aufrufe (`New-AnthropicMessagesNode`) laufen nur zur Messung über ihn und werden nicht gecacht.
- **`chat_id` ist produktiv eine Zahl:** Mit String-chat_ids im Test bricht es erst im Betrieb (`Wrong type: '…' is a number but was expecting a string` am IF, TypeError bei `.startsWith`). Darum senden die Tiers Zahlen.
- **Code-Node-Shape:** Ein Array aus `runOnceForEachItem` ergibt `A 'json' property isn't an object [item 0]`. Das traf ausgerechnet `core.sub_error_notify`: Die Fehler-Sicherheitsleine stellte keinen Alarm zu.

## Scheduled Workflows

Beispiel Monats-Check-Erinnerung, eine Sache der Morgen-Nachricht (`finance.fn_morning_due`) ohne Modell und ohne eigenen Zeitplan:

- Welches Konto fällig ist, entscheidet allein `finance.fn_statements_due`; dieselbe fn liest der Bot, wenn jemand fragt, welcher Auszug fehlt. Eine Schwelle in der Config gibt es bewusst nicht: Gedruckte Auszüge folgen dem Takt ihrer Bank.
- Den Inhalt baut `finance.fn_docs_due_message` einmal für Bild, Ersatz-Text und den Knopf „Als Text zeigen“; so können die Fassungen nicht auseinanderlaufen.
- Kein Warte-Dialog: Die Antwort ist eine Datei, und die erreicht ein offenes `sendAndWait` nicht.

## Tool-Bau

- **Schlanke Rückgabe (Post-State):** Die berechneten Werte gehen mit zurück, damit kein zweiter Lese-Aufruf nötig ist; Eingaben nicht, weil sie das Modell nur Kontext kosten. Eine Anzahl ist erlaubt, wo sie Information trägt (`upserted`, `tx_count` beim Smart-Close, `deleted_count` eines Multi-Leg-Void).
- **Korrigierbare Ablehnung:** Zusätzliche Zahlfelder (`available`/`requested`, `payoff_amount`) machen DB-Tests unabhängig vom Wortlaut. Korrigierbar ist auch ein erst in der fn aufgelöster Name (`code`, `candidates`); fehlt dagegen eine vom Tool schon aufgelöste id, ist das ein Defekt und bleibt RAISE.
- **Probelauf vor der Karte (Dienst kern: `write_tool.ts`, n8n: `New-FnWriteGate`):** Grenze und Grund stehen im Kopf von `core.fn_dry_run`: Was erst beim COMMIT feuert, sieht er nicht (`test_dry_run_finance.sql` hält fest, dass finance nichts davon hat). Der echte Write prüft nach dem Tipp erneut. Ausgenommen sind Tools mit eigenem Probelauf (`commit_import`, `reconcile_bank_statement`) und Tools ohne Karte.

## HITL-Karten

Laien-Gerüst jeder Bestätigungskarte; Grenzen und Wortliste → `scripts/locale_lint.ps1` Check 11, Stellung der Zeichen → Check 12.

- **Aufbau:** Titel → Zeilen (eine Ebene, je Block höchstens eine Kopfzeile) → höchstens eine Warnung (⚠️, nennt die Folge in Worten: „endgültig gelöscht“) → höchstens ein kurzer Hinweis → höchstens je eine Zeile 👉 und 🔔 als eigener Block. Einen Schluss-Satz gibt es nicht; unter dem Bild steht eine Zeile je Art, die den Knopf nennt (`core.hitl.caption_*`).
- **👉 = das machst du selbst** (beginnt mit dem Ort, dann die Handlung), **🔔 = daran erinnere ich dich.** Beide Zeichen haben überall nur diese Bedeutung, auch in Erinnerungen (Vorbild `finance.dialog.bank_end_*`); ⚠️ bleibt echten Warnungen vorbehalten.
- **Zahlen und Daten** gehören in eine Zeile, nicht in den Hinweis („dasselbe Datum“ statt Wiederholung).
- **Art der Karte** (`card_kind`, in n8n `-Kind`): `create`, `change`, `book` tragen „Anpassen“ und „Abbrechen“; `delete` und `end` tragen „Behalten“ und kein „Anpassen“ (Owner-Entscheid). Ohne gültige Art bricht das Gate ab, statt Knöpfe zu raten.
- **Leere optionale Zeilen** entfallen (`-OmitEmpty`, Owner-Entscheid; Vorbild GOV.UK „Not provided“).

## Knopf-Ausgang

Gilt für jeden Knopf, Owner-Vorgabe „immer einheitlich“. Mechanik → Kopf von `core.sub_mark_tapped.ps1` und `core.fn_tap_line`; Feldvertrag → `docs/package-contract.md` §2 (`callback_handlers`); Wächter → `workflow_lint` und `contract_lint` 44.

- **Nach dem Tipp** bleibt die alte Nachricht stehen, ihre Knöpfe verschwinden, darunter steht in der Vergangenheit, was geschehen ist („✅ Bestätigt“ statt „Bestätigen“): die Ergebnis-Zeile des Handlers (`edit.append`), sonst der Text `<key>_done`; ein Knopf ohne Katalog-Text zeigt „Gewählt: <Knopftext>“.
- **Nichts doppelt** (Owner-Grundsatz): Die Bestätigung kommt nie als neue Nachricht, auch wenn sie länger ist. Neu darunter kommt nur, was darüber hinausgeht (Rückfrage, Agenten-Antwort, Menü, Liste, Hinweis an den Owner); braucht ein Knopf eine neue Nachricht, beginnt sie mit dem Neuen.
- **Toast** nur, wenn er etwas sagt, was die Zeile nicht sagt: eine Ablehnung, ein Wartehinweis beim Start eines Assistenten oder wessen Einstellung sich änderte.
- **Ablehnung:** Ohne Zustandsänderung (Karte offen, Tageslimit, nur der Owner) bleibt die Nachricht samt Knöpfen stehen; ein veralteter Knopf verliert nur seine Knöpfe; eine endgültige Ablehnung zeigt den Grund als Zeile.
- **Keine Ausnahmen,** auch nicht für Umschalter (Sperren/Entsperren) und Menüs: Das alte Menü zeigt die Wahl, das neue kommt darunter.
- **Liste mit Knöpfen je Nummer** (Stellen, Merk-Vorschläge): Es verschwindet nur die Reihe der getippten Nummer, der Rest bleibt tippbar (`edit.mode 'rows'`). Die übrigen Reihen rechnet die Datenbank aus dem Stand, nie aus der alten Nachricht; deshalb trägt jeder Knopf Tag und Seitenanfang der Liste. Verschwände alles, wären die anderen Nummern nach dem ersten Tipp verloren.
- **Wer markiert:** Bestätigungskarten das Gate selbst, über alle Nachrichten der Karte; alles andere `core.sub_mark_tapped`. Der Aufruf wartet nicht: Ein hängender Send hielte sonst Quittung und Antwort auf.
- **Fotos** werden über ihre Bildunterschrift markiert (höchstens 1024 sichtbare Zeichen).

## Knopf statt Karte

Zweiter Bestätigungsweg neben der Karte (`.claude/rules/agents.md` *Schreibzugriffe*). Ein Knopf einer Vorschlags-Nachricht über die Callback-Registry ist die Bestätigung, wenn alles gilt:

- Die Werte kommen aus der DB, nie vom Modell.
- Die Anlege-fn bleibt das Gesetz (Dubletten, IBAN, Bekannt-Filter, Probelauf vor dem Senden).
- Tippt ein Mitglied, bekommt der Owner einen Hinweis (`owner_notice`, Gleichstand zu `owner_info`).

**Grund:** Das Gate sperrt den Chat und begrenzt viele Vorschläge über `maxIterations`. Der Handler ist eine schnelle DB-fn, darum kommt der Toast aus ihrem Ergebnis statt als Quittung vorab.

- **Vorschläge für Daueraufträge (`rsug`)** hängen an der Stufe `owner_info` von `tool_create_recurring_payment`/`_transfer`: Wird sie verschärft, muss der Handler mit (`contract_lint` 35).
- **„Preis gestiegen“ (`price_up`):** Ein Mitglied übernimmt den neuen Betrag einer Konsum-Zahlung am **eigenen** Konto selbst, der Owner bekommt `owner_notice`, obwohl `tool_set_recurring_payment` auf `owner_approval` steht (Owner-Entscheid). Die answer_fn prüft den Konto-Inhaber, alles andere bleibt Owner-Sache; `contract_lint` 35 bindet die Art an die heutige Stufe.
- **Zeichen fürs Konto (`tool_send_account_emoji_picker`, Handler `acem`):** Der Tipp in der Auswahl speichert bewusst ohne Bestätigungs-Karte (Owner-Entscheid): Er ist selbst die Bestätigung des Owners, das Zeichen rechnet nichts und ist sofort wieder änderbar.
- **Bargeld-Frage (`cash`):** Der Tipp ist die Antwort, keine Karte; er ändert kein Geld und ist bei der nächsten Bargeld-Frage umkehrbar.

## Entscheidungen

Bei uns anders als üblich; nicht ohne neuen Beleg neu öffnen.

- **Listen im Chat (`chat_lists`, Vertrag §3.13):** Listen-Schlüssel ohne Paket-Präfix (Home Assistant und MCP präfixieren), weil `contract_lint` 43 die Eindeutigkeit prüft. Das Bild-Feld heißt `picture` wie `provides.pictures`, nicht `render_template`. Das Werkzeug gibt dem Modell nur `count` und `gaps`: Im bezahlten Lauf nannte es mit einer Kopie der Zeilen die Einträge noch einmal. Ein Eintrag der gesendeten Liste ins Gesprächs-Gedächtnis ist vertagt.
- **Verb `replace_`:** `replace_holding_lots` tauscht eine Bestandsübernahme gegen eingetippte Einzelkäufe in einem atomaren Schritt. Bei „erst stornieren, dann neu eintippen“ fehlte die Position, sobald der zweite Schritt scheiterte. Stufe `owner_approval` wie `void_`/`set_`: `book_` wäre für einen Storno-Austausch zu schwach, `set_` ist ein partielles UPDATE ohne neue Buchungen.
- **Verben `record_`, `cancel_`, `export_`:** `record_` statt `create_`, weil „nur Neues + Dubletten-Node“ einem UPSERT widerspricht. `cancel_` statt `delete_` (Historie bleibt) und statt `close_` (das ist der erfolgreiche Abschluss; `close_case` mit `owner_info` bräche zudem die Mindest-Stufe des Verbs). `export_` heißt wie bei Google AIP-136 und AWS.
- **Break-Glass:** Die Notfallmappe steht auf `owner_info`, weil der überlebende Partner sie auch bei abwesendem Owner ziehen muss (Muster NIST/HIPAA Break-the-Glass). `create_case_task` kommt ohne Dubletten-Node und Karte aus: eine wegwerfbare Unterzeile, kaum mehr als ein Fortschritts-Haken.
- **`tool_`-Präfix für KI-Namen** (üblich wäre `verb_noun`): Der Name spiegelt den Workflow-Namen und ist damit im Repo auffindbar; alle Finance-Namen zu kürzen wäre teuer und riskant. Ohne Präfix bleiben nur Namen, die das Modell aus dem Training kennt (`web_search`, `postgres_select`, `load_context`, `expert_panel`). Geteilte Tools tragen fachliche KI-Namen: `tool_set_household_facts` (Guide) → `agent.tool_set_context_facts`; `tool_set_profile_facts`/`tool_set_career_preferences` (career) → `agent.tool_set_own_context_facts`.
- **View-Familie in einer Sammeldatei** (`R__<pkg>_views.sql`): `DROP … CASCADE` und die Prüfsumme je Datei zusammen verlören bei einem Split abhängige Views auf bestehenden Systemen still.
- **`core_ro` behält die Paket-Schemata im search_path:** `agent.monitor` und `agent.guide` schreiben freies SQL ohne Schema-Namen.
- **Kein generischer Core-Verteiler für Cross-Paket-Reads** und keine `core.fn_*`, die `finance.*` nennt: core kennt kein Paket, wir fanden kein Vorbild in Open Source, und die Angriffsfläche wäre größer.
- **`command_lint.ps1` statt einer Prüfung in `-VerifyCatalog`:** Der Lint liest die gebauten, getrackten JSONs; `-VerifyCatalog` arbeitet nur im Speicher, und die Ausgänge des Routers tragen weder die Befehle noch den Alias `/hilfe`.
- **Telegram-Rückfall ohne 400-Prüfung:** Scheitert der Vorschlag mit Knopf (`New-TelegramKeyboardSendWithFallback`), geht der Text bei jedem Fehler ohne Knopf raus, nicht nur bei 400; er soll immer ankommen.
- **Hard-DELETE statt Storno-Ledger, kein globales Double-Entry:** bewusst für einen privaten Tracker; Trigger heilen abgeleiteten Zustand, Karte und Chat-Verlauf sind die Spur.

## Bank-Import-Modul

Kurzform → `packages/finance/CLAUDE.md` *Monats-Check*; Regeln je Schritt → Köpfe der genannten fns. Kette: Leser (`packages/finance/kern/lib/bank_table.ts`) → `fn_bank_export_load`/`_normalize` (Profil per Signatur) → `fn_bank_export_normalize_<bank>` → kanonische Zeile → `fn_statement_prepare` → Karte → `fn_apply_bank_statement`, ab der kanonischen Zeile gemeinsam mit dem Kontoauszug-PDF.

- **Ein Profil je Bank, auch bei zwei Export-Sprachen** (Bondora): Kopfzeile und Typ-Texte werden auf die englischen Schlüssel übersetzt. Ein zweites Profil je Sprache würde Bank-Zuordnung, Pool-Regel und Fehlertext verdoppeln.
- **Bondora „Automatische Überweisung“** bleibt ohne Zuordnung und erscheint als unbekannte Zeile: Die Richtung ist unbelegt. Nur mit Beleg abbilden.
- **Pflicht-Saldo des Owners** bei Exporten ohne gedruckten Endstand (TR): bewusst strenger als hledger und Firefly.
- **Startbetrag des Gegenkontos** (`fn_opening_balance_reason`): Ein Dauerauftrag bleibt `blocked` (`partner_in_opening`), denn ein Einzelbein ließe sein Vorkommen halb gebucht. Geht das Geld am Stichtag ab und kommt danach an, hängt das Bild an der Reihenfolge der Auszüge: Quelle zuerst → Einzelbein, die Zeile des Ziels findet es (`pending_pair`) und bleibt im Rest; Ziel zuerst → zwei Beine am Ankunftstag, die die Quelle wiedererkennt. Weil ein Startbetrag am Anlagetag als „morgens“ gilt, kann ein Vorkommen dieses Tages einen einmaligen, benannten Unterschied ergeben.
- **Rest:** eine benannte, per Karte bestätigte Zeile, die den Stand gleich dem Bank-Stand hält. Darum schlägt der Agent nie vor, sie zu stornieren. „Alltagsausgaben“ heißt sie nur, wenn offene Abgänge sie erklären. Bei einer Abweichung gilt „erst nachsehen, dann vorschlagen“ (`fn_statement_diff_candidates`).
- **Käufe vor einer Bestandsübernahme** bucht der Check nicht; erst `fn_replace_takeover_with_lots` macht sie zu Einzelbuchungen. Lässt ein Eintrag von vor dem Dateibeginn offen, ob ein Kauf neu ist, wird nicht gebucht, die Karte nennt die möglichen Tage.
- **Staking-Ertrag:** „schon gebucht“ gilt nur am selben Tag, sonst träfe es gleich große Erträge im Wochentakt. Eine Bewertung zum Marktwert bei Zufluss ist bewusst nicht umgesetzt (kein Kursverlauf, keine Steuer-Lots).
- **Der Sammelimport (`fn_import_stage`) bleibt getrennt:** Er legt Stammdaten an und gleicht keine Umsätze gegen einen Saldo ab.
- **Dauerauftrags-Vorschläge** (`fn_get_recurring_candidates`): Erkennung nach dem Vorbild Actual/Plaid/Sure, aber ±3 statt ±2 Tage (Wochenende und Feiertag verschieben Buchungstage) und zusätzlich viertel- und halbjährlich (Versicherungs- und Vereinsbeiträge). Beim Kontoauszug ordnet das Lese-Modell jede Zeile nur ein; eine Bank-Vorlage oder Wortliste gibt es bewusst nicht. Ein „Nein“ gilt dauerhaft, solange der Betrag in der Toleranz bleibt (nach Sure).
- **Speicher der Vorschläge** (Datenschutz): Einzelumsätze werden nicht gespeichert, außer größeren Ausgaben (`statement_expenses`) und den Terminen der Vorschlags-Reihen, ohne Verwendungszweck; nach der Übernahme gekürzt, 7 Tage nach dem letzten Ergänzen gelöscht (`fn_import_sweep`).

## Write-Tools-Katalog

Keine Liste hier, sie wäre eine Kopie:

- **Welche es gibt:** `provides.tools` im Manifest des Pakets; `layout_lint` L9 hält sie gleich mit den Dateien (Ausnahmen: `scripts/build/layout_lint_allowlist.json`).
- **Wozu:** die Tool-Description, die der Agent sieht: `description` in der Werkzeug-Datei (der Agent kann sie beim Binden ersetzen), bei Diensten für andere Pakete `provides.services` im Manifest, bei core in n8n die Agent-Def.
- **Ablauf:** `packages/<pkg>/kern/tools/<name>.ts` (core in n8n: `packages/core/build/workflows/tools/<name>.ps1`) und der Vertrag der `fn_*` in `docs/fn_catalog.md`.
