# Referenz zu `packages/core/CLAUDE.md`

On-demand lesen; **keine Regeln** (die stehen in `packages/core/CLAUDE.md`). Hier steht nur, was Code und Kopf-Kommentare nicht sagen: Gründe, Fallen, Entscheide, Zusammenspiel. Mechanik → fn-Köpfe (`docs/fn_catalog.md`), Köpfe der Inits (`packages/core/db/*.sql`), Stickies und Köpfe der Workflow-Defs, `docs/package-contract.md`.

## Advisor-Pläne (`agent.advisor_plans`)

- **Themen, bei uns anders (DIN 77230 gliedert nach Bedarfsfeldern):** Themen sind freie Bezeichnungen im Abschnitt, keine Schema-Keys, damit Katalog, `fn_plan_gaps` und laufende Entwürfe stabil bleiben. Ein Abschnitt zählt nach dem ersten Thema als vorhanden; die Vollständigkeit trägt der Gesamtcheck des Beraters (Urteil des Modells, die DB erzwingt nur, dass er stattfand).
- Die Abschnitts-`data` leitet die fn aus den Themen ab, damit Publish, Plan-Lücken und Review unverändert `<key>.data` lesen.
- **Bekannter Rest:** Eine Sicherung von vor `planned` bietet die Vormerkungen ihres Entwurfs bis zum ersten Save an (V044 läuft vor dem Einspielen).
- **Übergabe Berater → Buchhalter (`agent.handoff_tasks`), Weg über mehrere Dateien:** `fn_advisor_save_section` merkt vor → Übersicht mit [Jetzt eintragen] → `core.fn_handle_handoff_cb` beansprucht → Orchestrator-Arm `Handoff route?` (`orchestrator/handoff.ps1`) startet den `handoff_agent` aus dem Manifest → `finance.fn_with_handoff` schreibt und setzt `done` in einer Transaktion. An die Liste erinnert nichts; die Abfolge wartet still, bis nichts mehr offen ist.
- **E2E:** Die Sentinel-Zeilen räumt `fn_clear_e2e_data`, das Chat-Gedächtnis der Test-Session dagegen der Treiber je Fall (`Clear-ChatSessionMemory`, `scripts/dev/test_n8n_state.ps1`).

## Trigger-Monitoring (`agent.monitor_*`)

- **Cron oder Trigger, Live-Vorbild:** `cron_refresh_fx_rates` beschafft und speichert Kurse (Entwickler-Artefakt); ein Trigger mit der Methode `fx_rate` beobachtet den gespeicherten Wert (Agent-Artefakt, per Karte). Wünscht der Berater, dass etwas gespeichert wird, ist das ein Vorschlag: Der Entwickler baut den Cron, danach setzt der Berater einen `sql`-Trigger darauf.
- Der Betriebs-Wächter `core.cron_heartbeat_watch` ist ein Core-Cron, kein Trigger (→ *Wächter des Hintergrund-Teils*).
- `http_json` als Beschaffungsart ist vertagt.

## Haushalts-Fakten-Schicht (`core_contexts` + `metadata.facts`)

- **Drei Sichten auf das Vermögen, rollenbasiert:** T1 Gesamt-Familie, T2 Eltern-/FIRE-Pool ohne `role='child'`, T3 je Kind. Belege: Actual/YNAB off-budget, Ghostfolio/Firefly exclude-from-NW; ein deutsches Kinderdepot ist eine unwiderrufliche Schenkung. Ein ausdrücklicher `off_budget`-Schalter ist vertagt. Zeilen ohne Eigentümer (Haushalt) bleiben in T2.
- **Eigentümer in den `*_overview`-Views** kommt aus `*_person_id` über `core.fn_household_persons()`; die Ausgabe-Spalten (`account_holder`, `owner`, `policyholder`, `borrower`) behalten für ihre Leser die alten Namen.
- **Kosenamen** gehören als `aliases` in die Daten, nicht als Fuzzy-Suche ins SQL.
- **Keine deklarative Alert-Registry:** Die Alarme sind zu verschieden (→ `docs/reference/finance.md` *Event-Fold-Schicht*); geteilt ist nur `core.fn_staleness_alert`. Eine `strategy`-Spalte und der Umzug der `monitor_triggers` auf die Notify-Schicht (`core.notification_state`) kommen erst bei Bedarf.
- **`drift_check` läuft vor `plan_review`,** damit der tägliche Wächter eine Abweichung zuerst meldet.
- Kein Index auf `package`/`managed_by` in `core_contexts`: Die Tabelle ist zu klein.

## Pairing, Sperrliste, Onboarding

- **Weg einer Einladung:** Guide-Tool `tool_invite_household_member` (Deep-Link) → `/start <code>` → `fn_claim_pairing_challenge` merkt nur vor → der Owner tippt → `fn_confirm_pairing` bindet. Beim Owner selbst: `provisioning/lib/bootstrap_owner.sh` legt das Skelett an und zeigt den Code nur im Terminal.
- **Unterschied der Onboarding-Tore:** `feature.onboarding_gate` (finance) leitet um, weil dort `agent.finance` erfasst und nicht der Berater. `feature.career_onboarding_gate` leitet nicht um: Der Karriere-Berater erfasst selbst, ein Redirect sperrte den Menü-Auftrag aus.

## Lern-Loop (`agent.guide_learn_*`)

Terminiert, nicht vertagt: ein `BEFORE UPDATE OF content`-Trigger, eine engere Cron-Rolle, Zusammenfassen und Altern der Notizen, ein voller Editor.

## Zentral-Config und KI-Kosten

- n8n erreicht den LLM-Gateway über `127.0.0.1:8090` (geteilter Netz-Namensraum); deshalb holt ein n8n-Cron die Mitschrift und kein Zeitgeber auf dem Host. Gateway-Seite → `docs/reference/provisioning.md` *LLM-Gateway*.

## Paket-Framework (`core`-Schema)

- **Purge ist atomar:** Die CLI fährt `fn_pkg_purge_data`, `DROP SCHEMA`, `fn_drop_package_roles` und `fn_pkg_remove` in einer psql-Transaktion; das geht, weil PostgreSQL auch `DROP ROLE` zurückrollen kann.
- **Die Purge lässt den Textkatalog stehen** (`core.ui_texts` trägt die Texte aller gebündelten Pakete): Menü und Vermittler nennen auch nicht installierte Pakete beim Namen.

## Mini-App „Übersicht“ (`core.app_*`)

Vertrag → `docs/package-contract.md` §3.12; Owner-Doku `docs/site/content/docs/uebersicht-app.md`; Prüfkette, Sandkasten und CSP → Kopf `R__fn_app_screen.sql` und Stickies in `core.main_app_serve.ps1`.

- **Weg:** Menü-Knopf je Chat → `GET /webhook/<_app_path>` liefert die Seite → `POST` mit initData an denselben Pfad → `core.fn_app_screen` → Bildschirm-fn des Pakets. Der Pfad ist je Instanz geheim, der Zugriff hängt aber allein an der initData-Prüfung.
- **Kosten der Startseite:** Jeder Abruf fragt alle Bildschirme kurz ab (`probe`) und dazu, was auf die Person wartet (`core.fn_open_items`: Pakete und Berater), bei einem Haushalt einige Millisekunden je Bildschirm.
- **Menü-Auftrag (`core.menu_refresh`):** Datenbank-Trigger zählen eine Generation hoch, der minütliche root-Runner (`_ur_menu_refresh`, `provisioning/lib/update_runner.sh`) setzt danach die Knöpfe. Bei uns anders als ein zweiter Zeitgeber: eine Brücke „Daten-Zeile → root-Runner“, zwei Auftragsarten.
- **Falle, die Seite öffnet zufällig die FritzBox:** Die MyFRITZ!-Adresse zeigt per IPv6 auf die Box selbst. Telegram stellt Webhooks nur über IPv4 zu, der Bot läuft also, während Handy und Laptop die Seite auch über IPv6 öffnen. `doctor.sh` prüft deshalb je Adressfamilie getrennt (nur WARN).
- **Ein-Tipp-Aktion, bei uns anders:** kein `application/json`-Zwang (die Seite muss im Sandkasten `text/plain` senden; gegen CSRF schützt die initData im Body), kein Rate-Limit und kein Idempotenz-Schlüssel (HMAC vor jedem Write, ein Haushalt, „setze X“ ist idempotent; `open` schickt dieselbe Frage 30 Sekunden lang nicht noch einmal).

## Bot mit Gesicht (Herz, Persona-Sticker, Reaktionen, Rahmensatz)

Owner-Wunsch: persönlicher, ohne Mehrkosten und ohne Genauigkeitsverlust. Darum ist jede Entscheidung eine DB-Regel (`fn_smalltalk_kind`, `fn_claim_persona_sticker`, `fn_claim_reaction`, `fn_claim_persona_frame`; Regeln in deren Köpfen), nie das LLM, und die Fach-Agenten bleiben unverändert.

- **Router-Zeile (Grammatik):** nach einem Spezialisten genau eine Zeile `FRAME`, `NOFRAME` oder `FRAME <MOOD>`; ohne Spezialist normaler Text, genau `REACT <MOOD>` (nur Reaktion) oder erste Zeile `REACT <MOOD>` + Text. Genau `OPEN_ITEMS` ohne Werkzeug-Lauf = die feste Liste „Was ist offen?“ (Regel 1a, `Open list asked?`), die Zeile selbst wird nie gesendet. `MOOD` ∈ `LOVE` ❤ · `CHEER` 🎉 · `RELIEF` 🙏 · `FUN` 😁. Wann welche → `packages/core/contexts/orchestrator_agent_instructions.md` Regel 6/7; gelesen wird sie in `Relay compose`.
- **Restrisiko Daumen hoch:** Lehnt die DB den Write nach dem Tipp ab, verhindert nur das Router-Signal `NOFRAME` den Sticker.
- **Anrede (Owner-Entscheid: die Persona bestimmt sie):** Standard ist „du“; nur `butler` siezt, und nur in den eigenen Sätzen des Orchestrators. **Bei uns anders:** Fach-Agenten bleiben auch beim Butler-Nutzer beim „du“, denn ein Anrede-Flag an alle Agenten wäre eine eigene Prompt-Cache-Variante.
- **Nicht neu vorschlagen (Owner abgelehnt):** Sie-Anrede an Spezialisten, „volle Persona“.
- **Ausbau:** Bei neuen Bot-Auftritten Persönlichkeit mitdenken; ein Ausbau ist ein eigenes Feature mit Plan.
- **Sticker-Bilder:** Quelle ist `packages/core/build/stickers/stickers.js`, die WebP-Dateien erzeugt `scripts/dev/render_stickers.ps1`; `locale_lint` 7b verlangt je Persona die vier Dateien.

## Build-Deltas der Core-Workflows

- `agent.monitor.ps1` und `agent.guide.ps1` sind getrimmte Kopien des Berater-Aufbaus; eine gemeinsame Vorlage ist bewusst aufgeschoben.
- **Agent-Fehler des Orchestrators** laufen über den Fehler-Ausgang zum Nutzer und enden danach mit `Agent error alert` (Stop and Error): Nur ein gescheiterter Lauf löst den Fehler-Workflow aus, `core.sub_error_notify` ist als `errorTrigger` nicht direkt aufrufbar. Ausnahme KI-Pause: eigene Nachricht, kein Alarm (`Alert needed?`). Der Text zum Schrittlimit bittet nachzusehen, was schon gespeichert ist, weil die Zwischenschritte im Fehler-Ausgang nicht lesbar sind. **Falle:** n8n ordnet die zwei Zweige nach der Position auf der Leinwand; `Close thinking lease` muss über dem Alarm liegen, denn der Alarm beendet den Lauf.
- **Attachment-Routing:** keine MIME-Listen (der Router sieht kein MIME) und kein `router_examples[]`-Feld (das Router-Modell bekommt nur `description`). Cold-CV-Restlücke → privates Backlog.

## Tagesbudget ungefragter Nachrichten (`core.fn_proactive_claim`)

- Klassen, Altern und Pause → fn-Kopf; begründete Ausnahmen → `scripts/build/cron_toggle_lint_allowlist.json` (`budgetExempt`).
- Der Claim steht dort, wo die Meldung feststeht, und vor dem Merker: Ohne Platz wird nichts gemerkt, ein späterer Lauf meldet. Eine Störung des Budgets verschluckt keine Meldung.
- Der Monitor sendet eine Sammelnachricht je Lauf und belegt daher einen Platz `monitor`, außerhalb des Erinnerungs-Fensters ohne Ton.

## Wächter des Hintergrund-Teils (`core.heartbeats`, `core.cron_heartbeat_watch`)

- **Wozu:** Der root-Teil (Aufträge aus dem Chat, Release-Check, tägliche Sicherung) läuft außerhalb von n8n und kann still stehen bleiben. Jeder seiner Läufe schreibt ein Lebenszeichen (`heartbeat_record` in `provisioning/lib/common.sh`), ein n8n-Cron zählt und meldet nur dem Owner. Signale, Zählung, Wiederholung → `core.heartbeats_init.sql` und die Köpfe `fn_heartbeat_record`/`_claim`/`_finish`; Schwellen → `watch.*` im Core-Manifest.
- **Beobachtete Zeit statt Wanduhr:** Gezählt wird nur Zeit, in der der Wächter selbst lief; ein zugeklappter Laptop löst nichts aus.
- **Ursache vor Folge:** Solange die Schleife (`loop`) auffällig ist, melden `check` und `backup` nicht.
- **Zeitplan rund um die Uhr,** weil das Erinnerungs-Fenster erst die fn prüft.
- **Bei uns anders als ein Monitor-Trigger:** Der kann weder Entwarnung noch Erinnerungs-Takt, und der Monitor-Agent könnte ihn abschalten.
- **Grenze:** Steht n8n oder PostgreSQL oder ist der Rechner aus, meldet nur der Rückblick danach.

## KI-Pause (`core.llm_incidents`, `agent.llm_held_messages`)

- **Weg:** Der Gateway liefert den Code (`/__llm_status`, → `docs/reference/provisioning.md` *Anbieter-Fehler*) → `core.fn_llm_incident_note` meldet und merkt Nachrichten → `core.cron_llm_probe` schaut nach (Taktung: Kopf `fn_llm_probe_due`) → `core.fn_llm_probe_result` gibt Entwarnung mit Knöpfen → `core.fn_handle_llm_cb`.
- **Bei uns anders:** keine tägliche Erinnerung während einer Pause (der Owner hat schon entschieden: warten oder Limit erhöhen). Nachgespielt wird nur per Knopf, nie automatisch: Alte Fragen können überholt sein, ein Standard für das Alter war nicht zu finden.
- **Owner-Entscheide:** Eine bloße Störung geht nie an den Owner; Sprachnachrichten werden nicht nachgespielt, der Bot bittet um erneutes Senden.

## Bestätigungs-Karten (`agent.hitl_cards`)

- **Weg:** `New-HitlCardWait` (`scripts/build/lib/hitl.ps1`) legt die Karte an → `core.sub_hitl_send` malt und sendet → Tipp `hitl:<token>:…` → `core.fn_dispatch_callback` → `core.sub_hitl_tap` vermerkt die Wahl und weckt das Gate → `agent.fn_close_hitl_card` liefert sie genau einmal.
- **Der Schutz ist die vermerkte Wahl, nicht die Weck-Adresse:** Die Adresse steht in gespeicherten Ausführungen und gilt deshalb nicht als Geheimnis. Eine echte, signierte Weck-Anfrage ohne vermerkte Wahl endet als `expired`.
- **Falle beim Wecken:** Wiederholt wird nur bei 409. Nach Zeitlimit oder Verbindungsfehler kann die erste Anfrage schon gewirkt haben.
- **Falle auf der Leinwand:** Die Knoten, die die Karte markieren, liegen über `Close pending`; n8n läuft Geschwister von oben nach unten ab und gibt die Ausgabe des zuletzt gelaufenen zurück.
- **Zwei gültige Karten sind möglich:** Kam ein Foto trotz Fehlermeldung an, folgt trotzdem eine zweite Fassung. Ein Tipp auf eine gilt; eine verlorene Karte wäre schlimmer.
- **Ein abgestürztes Gate** schließt seine Karten über `core.sub_error_notify`; das gibt nie etwas frei.

## Wiederhol-Sperre des HITL-Gates (`agent.hitl_pending.decline_key`)

- **Was sie tut:** Ruft das Modell nach einer nicht bestätigten Karte (Anpassen, Abbrechen, Behalten, Ablauf) dieselbe noch einmal auf, kommt keine Karte, sondern die Anweisung, jetzt zu antworten. Ablauf → Köpfe `fn_get_hitl_repeat_blocked`, `fn_hitl_repeat_key`, `tools/human_approval.ps1`.
- **Bei uns anders:** Wächter statt Prompt-Satz, weil das Modell trotz Verbot im Tool-Ergebnis wiederholte. Der Zustand liegt in der DB statt im Graph, weil der n8n-Agent-Knoten weder Zustand noch Tool-Middleware bietet.
- **Bewusst nur Gleiches:** Eine andere Karte im selben Lauf bleibt möglich. `-RepeatKey` nur, wo das Modell den Text je Aufruf neu formuliert.
- **Lebensdauer = die der Zeile:** Sie verschwindet nach der Antwort oder mit `expires_at`. Wiederholt das Modell erst danach, kommt die Karte noch einmal.
- **Gleiche Karte nach „Anpassen“** (`agent.fn_claim_hitl_unchanged`): Die Änderung kommt erst mit der nächsten Nachricht, da ist die Sperr-Zeile weg; darum der Vergleich mit der letzten Karte in `agent.hitl_cards`. `-AdjustKey` nur, wo das Modell die Änderung selbst mitgeben kann, und nie aus gelesenem Text; `-ContentKey`, wo die Karte ihren Inhalt nicht ganz zeigt. **Grenze:** Ändert sich an der Karte etwas anderes, bleibt eine verlorene Angabe unbemerkt.
- **Fail-open:** Scheitert eine der Abfragen, kommt die Karte normal; sie verlangt ohnehin einen Tipp.

## Eingangs-Bündelung (`agent.ingress_buffer`)

- Zeitfenster, Wartegrenze und Claim-Reihenfolge → Kopf `fn_claim_ingress_burst`. Was außerhalb des Fensters ankommt, läuft für sich: zwei Antworten, kein Verlust.
- **Mehrere Dateien:** Ein Lese-Tool liest Fotos und PDFs eines Bündels gemeinsam (`more_file_ids`, höchstens 10 Dateien), daraus wird eine Karte; Bank-Exporte (csv/xlsx) laufen einzeln. Überlappende Bildschirmfotos entfernt eine Code-Regel am Rand aufeinanderfolgender Dateien (Muster j-stitch), nie das Modell.
- **Grenzen:**
  - Stirbt ein Lauf nach dem Zugriff, ist das ganze Bündel verloren (der Zugriff leert den gespeicherten Inhalt).
  - Fail-open: Bei jedem DB-Fehler läuft die Nachricht einzeln; eine Datei kann dann doppelt laufen.
- **Bei uns anders:** Die Gruppierung liegt im Tool (`several_documents` + `groups`), die Abarbeitung beim Agenten statt fest im Ablauf (Anthropic „Building effective agents“), weil je Auszug eine Rückfrage kommen kann, die nur der Agent im Gespräch führt. Keine Bestätigung der Gruppierung vor dem Lesen (so Google Document AI): Die Karte zeigt jede Zeile vor dem Buchen.

## Entscheidungen (bei uns anders — belegt)

- **Übergabe Berater → Buchhalter** über einen festen Callback-Arm des Orchestrators statt Agent→Agent-Handoff (OpenAI Agents SDK, LangGraph `Command`): DAG und Depth-Gate bleiben, der Berater merkt nur vor (Lebenszyklus nach A2A), jede Buchung kommt mit eigener Karte, `done` setzt die Ziel-fn im selben Write.
- **Abgabe an einen anderen Spezialisten** als Textzeile `HANDOVER: <ziel>` statt als Werkzeug `transfer_to_x` (OpenAI Agents SDK, LangGraph): Ein Werkzeug-Aufruf geschähe im Unter-Workflow und käme beim Orchestrator nicht an (der Vermittler reicht nur `output` durch), er kostete je Abgabe einen Modell-Durchgang und Platz unter den Beschreibungs-Decken. Keine Erlaubnisliste je Agent: Jedes Ziel erreicht derselbe Nutzer auch über den Router, Kinder-Sicht und Paket-Status prüft der Vermittler. Erkennung und Schutz vor Schleifen → `scripts/lib/next_step_marker.ps1`, `orchestrator/handover_net.ps1`.
- **`managed_by` und `origin`** bleiben zwei Namen für zwei Achsen: wer überschreibt (`core_contexts`) und wer erzeugte (`monitor_triggers`).
- **Household-Kontexte** entstehen nur als Installer-Skelett, nie beim ersten Schreiben: Die Sichtbarkeit `agent_name` ist paket-deklariert, ein Insert machte sie still global.
- **Referenz-Schutz der Personen** gilt über alle referenzierenden Zeilen, auch die inaktiver Pakete, nicht als Registry-Filter.
- **Restore form-getrieben** statt registry-getrieben: Das Bundle ist Daten, die Registry kann beim Einspielen abweichen.
- **Kein R__-Upsert der Core-Monitor-Zeile,** damit Änderungen des Owners an ihr bleiben; die Logik lebt in der R__-fn.
- **Onboarding-Status als `text + CHECK`** statt Cross-Schema-ENUM (der Cast scheiterte still unter `finance_rw`); Paketschlüssel → Tabelle per Konvention, keine Registry.
- **`cron_labels`** trägt nur die Mitgliedschaft „im Chat schaltbar“; die Texte stehen im Katalog (`<pkg>.cron.<key>.*`).
- **Attachment-Routing über den opaken Marker,** nie über Inhalts-Vorklassifikation: Inhalte sieht nur das Lese-Tool des Empfängers.
- **Mini-App über `/webhook/*`** statt eines eigenen `/app/*` mit Datei-Dienst: Der Proxy läuft oft auf einem anderen Rechner und bräuchte dort Datei-Dienst und Firewall-Freigabe. Actual/Firefly als Oberfläche verworfen (eigene Wahrheit + Sync). Neu öffnen, wenn der Telegram-Client die Seite im n8n-Sandkasten nicht zeigt.

## Nach dem Veröffentlichen: Plan-Durchlauf, Abfolge, Nachfassen

- **Geführte Abfolge:** Es kommt immer nur die Nachricht, die gerade dran ist, abgeleitet aus dem Bestand, ohne gespeicherten Status. Gesendet wird an genau einer Stelle, `core.sub_plan_rollout_next`: am Laufende des Orchestrators (`Run plan rollout`), aber nur, wenn `core.fn_plan_rollout_claim` zustimmt, nach dem Tipp auf [Nächsten Schritt zeigen] in der Morgen-Nachricht, oder von `core.cron_morning`, wenn der Schritt dort die einzige Sache des Tages ist. Ob einer dran ist, fragt die Morgen-Nachricht mit derselben Auswahl und nimmt deren Merker zurück (`core.fn_plan_rollout_peek`): eine zweite, nur lesende Fassung der Reihenfolge liefe auseinander; `tool_publish_plan` sendet selbst nichts. Reihenfolge und Sperren → Kopf `fn_plan_rollout_next`, Termin-Abgleich → Kopf `fn_plan_sync`.
- **Die Übergabe-Liste hat drei Sender** (Abfolge, im Gespräch nur der Berater über `tool_send_handoff_overview`, Tipp auf den Eintrag unter „Was ist offen?“ über `core.fn_open_items`, immer als Text); alle bauen den Text aus `core.fn_handoff_overview`.
- **Nachfassen (`core.fn_nudge_stage`), bei uns anders:** Auswahl, Budget und Merker im selben Lauf statt Warteschlange. Kein Snooze-Knopf: Ablauf ist die letzte Stufe, „später“ sind Stufe 2 und die Pause in `/reminders`. „Eine Nachricht je Person und Tag“ gilt nur zwischen Nachfass-Quellen; bestellte Erinnerungen und Wächter laufen nur übers Tagesbudget.
- **Weiterführen einer Beratung:** Der Vorschlag ist schon die Frage (Gruß-Knopf, [Weiter]), darum keine Zusatz-Bestätigung.
