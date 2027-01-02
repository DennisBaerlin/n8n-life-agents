# Referenz zu `packages/finance/CLAUDE.md`

On-demand lesen; **keine Regeln** (die stehen in `packages/finance/CLAUDE.md`). Hier steht nur, was Code und Kopf-Kommentare nicht sagen: Gründe, Fallen, Entscheide, Zusammenspiel. Mechanik → fn-Köpfe (`docs/fn_catalog.md`), Köpfe der Inits (`packages/finance/db/*.sql`), Kommentare in `R__finance_views.sql`, Kommentare in `packages/finance/kern/`.

## Berater: Gesamtbild und Reviewer

- **`fn_advisor_snapshot`, bei uns anders:** kein automatisches Vorladen in den Prompt. Sonst trüge jedes Gespräch das volle Datenpaket, auch eine kurze Einzelfrage; der Berater liest es, wenn er das Bild braucht. Danach bleibt es im Chat-Gedächtnis, bis es aus dem Fenster fällt (der Dienst speichert jede Werkzeug-Runde).
- **Offene Vormerkungen (`open_handoffs`) sind eine Liste plus Prompt-Regel, kein Feld an der Warnung:** Eine Warnung kann genau von einem noch nicht eingetragenen Punkt kommen, belegen lässt sich das aber nicht mechanisch (`payload` ist freier Modell-Inhalt).
- **Sparziel mit Kurs-Lücke (`unknown`), bei uns anders:** kein eigener Hinweis je Ziel, kein Config-Schalter, keine Wartezeit, weil eine Lücke „noch nie ein Kurs“ heißt.
- **Zielmix hängt am Block-`key`** statt an einem normalisierten Namen (Vorbild Nautobot key/label).
- **FIRE-Topf `investment` ohne Hypothek, Haus und Rente:** so rechnen Bengen, Trinity und Big ERN.

## Event-Fold-Schicht

Ein Sofort-Hinweis steht dort, wo beim Schreiben ein Mensch dabei ist; der Berater-Cron bleibt das Netz dahinter. Vier Bedingungen → `packages/finance/CLAUDE.md` *Advisor*.

| Fold | an welchen Write-fns | Meldung |
|---|---|---|
| `depot_risk` | `fn_create_`/`fn_set_savings_goal`, `fn_book_savings_reservation`, `fn_book_savings_goal_reassign` | Karte mit eigenem Knopf (→ *Sparziel-Reserve*) |
| `reserve_breach` | `fn_book_transaction`, `fn_book_transfer` | nur beim Übergang |
| `cashflow_coverage` | `fn_create_`/`fn_set_recurring_payment` | beim Übergang; hält die Lage an, frühestens nach 48 h wieder |
| `savings_squeeze` | `fn_create_`/`fn_set_savings_goal`, `fn_create_`/`fn_set_savings_plan` | beim Übergang; hält die Lage an, frühestens nach 24 h wieder |
| `savings_goal_reached` | `fn_book_savings_goal_transfer` (Einzahlung), `fn_book_savings_reservation` (Erhöhung) | jedes Mal |
| `null_tag` | `fn_book_stock_buy` | jedes Mal |
| `savings_funding` | `fn_create_`/`fn_set_savings_plan` (Frage), `fn_create_recurring_transfer`, `fn_create_recurring_payment` (Bericht) | nur die Frage beim Übergang |

- **Belegte Ausnahme von „billig“: `savings_funding`.** Je Deckungs-Konto läuft eine 24-Monats-Projektion, gemessen rund 0,1 s, durch Probelauf und Write doppelt; Budget ≤ 0,25 s je Tool-Aufruf, und nur nach dem billigen Rollen-Check. Grund: „Woher kommt das Geld?“ gehört in den Moment der Anlage (YNAB Targets, NN/g Inline-Validierung), und ein Mensch wartet ohnehin auf die Karte.
- **Rückfrage dazu, bei uns anders:** Freitext mit nummerierten Optionen statt Antwort-Buttons. Buttons gibt es nur am HITL-Gate, und Text erreicht dort den Vorgang nicht.
- **Nur im Cron:** Veraltetes (Kalender), Zielmix, Zielportfolio und Depot-Reserve (Kurse), Notreserve (Aggregat zu breit), Sparziel-Tempo (Zeit).
- **Nicht doppelt melden:** Hörte der Owner die Notiz, setzt der Fold über `core.fn_mark_told` den Merker `finance:told_owner`, und der Wächter schweigt über `told_keys` in `fn_advisor_review`. Betrifft `reserve_breach`, `cashflow_coverage`, `savings_squeeze`, `savings_goal_reached`; bei einem Mitglied meldet der Wächter trotzdem.
- **Felder im Fold weichen bewusst vom Alert-Schema ab** (`monthly_free`, `account_change` statt `value`, `target`): roher Post-State gegen Signal.
- **Keine deklarative Alert-Registry je Prüfung:** Jeder Zweig hat eigene Datenquelle, Guards und Texte. Prometheus, dbt und Great Expectations sind nur bei gleichartigen Prüfungen deklarativ (Metz: „duplication < wrong abstraction“).

## Zins-Scheduler

- **Zinsen sind eine zweite Fälligkeits-Quelle, keine `recurring_payments`:** Ein Schein-Betrag verfälschte `monthly_equivalent` und den Cashflow.
- **Keine Abgrenzungs-Rechnung (Accrual-Engine):** Jede Gutschrift ist eine echte Buchung, der Zinseszins ergibt sich aus dem Saldo (Kern wie Beancount, GnuCash, Fineract).

## Import

- **`fn_import_validate_row` spiegelt nur einen Teil der Ablehnungen aus den `fn_create_*`,** damit ein Fehler je Zeile vor der Karte steht. Eine Ablehnung, die dort fehlt, fällt erst im Probelauf des ganzen Stapels auf (`fn_import_bundle` mit `dry_run`).

## Kurse

- **Alle Feed-Währungen statt nur benutzter, bei uns anders:** Ghostfolio und Beancount holen nach Bedarf; unsere Quelle liefert alle in einer Antwort.
- **Keine Altersgrenze beim Lesen, bei uns anders als ERPNext:** Ein Ausfall der Quelle leerte sonst die Summen.
- **Edelmetall ist ein Preisbuch je Rohstoff (wie GnuCash, Beancount), kein Wertpapier** (so Portfolio Performance, Ghostfolio): Yahoo führt für Gold nur Terminkontrakte.
- **Kurs-Lücken meldet die Morgen-Nachricht, nicht der Berater:** `finance.fn_price_gap_morning` hat den Latch je Position. Beim Berater steht die Lücke nur im Quartals-Digest, nicht im Alarm `data_quality`, sonst käme sie doppelt.

## Erinnerungen zur Bank

- **Nachfrage zum Bank-Auftrag:** Nur die erste Nachfrage darf die 7 Tage Abstand unterschreiten (spätestens `bank_todo_lead_days` vor „Gilt ab“); danach käme sie erst, wenn die falsche Überweisung schon läuft. Galt der Auftrag bei der Meldung schon, bringt Eile nichts, dann bleibt es bei `bank_todo_nudge_days`. „Noch nicht“ rechnet den Tag mit derselben Regel wie die Morgen-Nachricht (`fn_bank_todo_due`), sonst verspräche der Bot einen Tag, an dem er nicht fragt. Zeigt ein Kontoauszug den neuen Betrag, ist der Punkt auch ohne Tipp erledigt (`fn_bank_change_seen_at`); eine Buchung im Chat reicht nicht, sie übernimmt nur den geplanten Betrag.
- **Storno in einem bestätigten Zeitraum:** `fn_void_transaction` sperrt das bestätigte Konto nicht, der Kontostand ändert sich sofort. Deshalb storniert der Monats-Check bei einer Rücklastschrift nie selbst.
- **Zwei Meldungen zum Ende eines Auftrags:** Der Berater-Alarm `standing_order_ending` warnt vor dem Ende und nur bei Zubringern (Sparplan-Verrechnungskonto, Konto mit Ziel-Geld). Die Sache `bank_end` in der Morgen-Nachricht kommt danach und gilt jedem Bank-Auftrag.

## Sparziel-Reserve

Der Anteil eines Ziels je Konto sind getaggte Buchungen plus Reserve-Journal; der Marktwert eines Depots ist nur Deckung. Regeln → Köpfe von `savings_goal_reserve_entries` (Init), `savings_goal_account_share` (View) und der `fn_book_savings_*`.

- **Fester Reserve-Topf** (Zielkonto der Sparrate): Owner-Entscheid.
- **Umziehen in ein Depot kurz vor dem Termin** ist kein Verbot, sondern die bewusste Ausnahme unten.
- **Umschicht-Hilfe (Glide Path):** Fenster 60 Monate, Owner-Wahl.
- **Bewusste Ausnahme (`fn_goal_depot_risk_fold`), bei uns anders:**
  - Der erste Fold, der schreibt: nur im bestätigten Write und nur, was die Karte gezeigt hat.
  - Festgehaltene Entscheidung statt reiner Warnung, denn der Berater muss wissen, dass er schweigt.
  - Kein Bestätiger im Eintrag: Die Write-fn kennt den Tippenden nicht, Tipps von Mitgliedern sieht der Owner am Gate (`owner_info`, beim Ändern des Ziels `owner_approval`).
  - Reihenfolge und Knöpfe sind auf jeder Karte gleich; die Alternative bietet darum erst der Buchhalter nach dem Abbrechen an.
  - Kein Freitext-Grund, weil die Karte nur Knöpfe kennt.
- **Vertagt (privates Backlog):** Ziel-Geld aus dem FIRE-Topf herausrechnen; Buchwert als Ersatz für einen fehlenden Depot-Kurs in der Reserve-Deckung (im Gesamtvermögen gibt es ihn schon).

## Umschichtung mit Enddatum

- **Kein eigener Eintrag:** Es ist ein freistehender Übertrags-Dauerauftrag mit Ende, wie bei Actual, GnuCash, Firefly und der Bank selbst.
- **Die Mini-App zeigt `drawdown` und `inflow_ends` noch nicht:** Die Darstellung ist offen, Owner-Entscheid. Das Ende sieht man dort nur daran, dass der Dauerauftrag in der Rechnung nicht mehr abgeht.
- **Kein eigenes `verdict` für den gewollten Abbau** (`fn_account_low_state`): Bei `alert` lesen Pille und Banner jeden unbekannten Wert als Lücke bzw. Puffer-Unterschreitung. Ein unbekannter `state` zeigt dagegen gar nichts.
- **Wer überweist (`executed_by`), bei uns anders:** nicht aus Bankdaten abgeleitet, weil es zum Zeitpunkt der Karte keinen Auszug gibt. Setzen aus Auszugszeilen ist vertagt.

## Notreserve

Rücklage `savings_goals.kind = 'emergency_reserve'`; Ziel, Basis und Deckung → Köpfe der `fn_emergency_reserve_*`.

- **Warum Rücklage statt Plan-Fakt:** Ein Plan-Fakt gegen alles freie Geld zählte einen als Sparziel geführten Notgroschen als verplant, und wo das Geld liegt, stand nirgends. Als Rücklage liegt sie per Zuordnung auf mehreren Geld-Konten (Muster YNAB, Monarch).
- **Zwei Sichten auf dasselbe Geld:** `fn_liquidity_snapshot` zählt die gedeckte Notreserve zum freien Geld (Runway, im Notfall verfügbar), `account_reserve_status` weiter als reserviert, damit kein Umbuchungs-Vorschlag daraus schöpft.

## Kontovorschau: Alltags-Schätzung

Bei uns anders: kein Zahler-/Anteils-Feld je Sparplan (externe Zahler sind Eingangs-rps ohne Quellkonto), keine Sichtbarkeits-Stufen je Konto; gewollter Abbau aus Guthaben ist ohne Markierung keine Lücke.

- **Bewusst hingenommen:** Eine regelmäßige große Zahlung ohne Dauerauftrag gilt jeden Monat als Sonderausgabe und fehlt so im Alltag. Sie gehört als Dauerauftrag erfasst (Vorschläge kommen aus dem Import).
- **Umsortieren läuft über `tool_set_account` (`expense_id`),** ohne eigenes Werkzeug, wegen der Werkzeug-Decke des Buchhalters.

## Dauerauftrag zum Ausgleich

Rechnung `fn_balance_order_need`, Fund `fn_balance_order_findings`, Frage `fn_balance_order_morning`, Antwort `fn_prompt_answer_balance_order`. Gründe, die der Code nicht zeigt:

- **Nicht `fn_account_funding`:** Es rechnet mit dem Alltag samt Einmaligem; eine Kartenrechnung würde den Dauerauftrag dauerhaft erhöhen.
- **Die Folge wartet auf die Ursache:** Offene Fragen zu Abbuchungstag und Kreditkarte ändern dieselben Zahlungen, darum ruht die Frage zum Konto bis zu `balance_order_wait_days` Tage.
- **Nie am selben Tag wie „Geld wird knapp“:** in beide Richtungen, über `told_on` und den Merker der Morgen-Nachricht. Nur `told_on` reichte nicht: Scheitert das Senden, schwiege sonst auch die Warnung. Ausnahme ist die Antwort auf einen Kontoauszug, den der Nutzer danach selbst schickt.
- **Kein Stichtag in der Merkzeile:** Er wird bei Anzeige und Antwort neu gerechnet. Ein „Ja“ nach dem Termin gilt ab dem nächsten.
- **Im Übergang gibt es zwei richtige Zahlen.** Beginnt im April ein Eingang, braucht das Konto davor mehr und danach weniger. Eine einzelne Zahl schlug erst hoch, dann runter vor. Darum zählt Erhöhen alles fest Geplante, Senken nur Geld, das schon einmal da war, und beides schaut drei Ausführungen weit. Der Preis: Was nur ein, zwei Monate fehlt, bekommt keine Frage, und „Geld wird knapp“ fängt es nicht immer auf.
- **Sinkt der Bedarf gleich wieder, gilt beim Erhöhen der kleinere Betrag aus der nächsten und der dritten Ausführung.** Abwarten, bis der Betrag feststeht, ließ in der Simulation (800 erfundene Haushalte, acht Monate) viermal so viel Geld fehlen; sofort auf den nächsten zu erhöhen brachte jedem vierten Haushalt bald darauf die Gegenfrage. Andere bremsen ebenso nur das Senken (Autoscaling) und behandeln den vorübergehenden Rest getrennt vom Dauerbetrag (Treuhandkonten, US Regulation X §1024.17); die Formel selbst folgt aus der Senk-Bedingung. Die Karte nennt für die Zeit bis dahin keine Summe: Jahreszahlungen zählen anteilig, der geschätzte Alltag gar nicht.
- **Befristetes sperrt nur das Senken.** Ein Eingang mit Enddatum oder ein übriger Auftrag, der befristet oder von Hand läuft, zählt beim Erhöhen und bei „fehlt“ als Geld, bis er endet. Alles ruhen zu lassen hieße: 20 € Zuschuss mit Enddatum schalten die Frage für Jahre ab. Endet Elterngeld, kommt die Frage erst, wenn die erste Ausführung ohne es die nächste ist.
- **Ein spätes „Ja“ bekommt keinen Nachlass.** Mit jedem Stichtag rückt eine dritte Ausführung nach. Passt der gefragte Betrag nicht zu ihr, ist die Frage überholt: Gälte das „Ja“ trotzdem, könnte binnen zwei Ausführungen die Gegenfrage kommen.
- **Grenze an der Quelle:** Ein Gehalt, das erst nach der dritten Ausführung endet, gilt als ausreichend. Weiter zu schauen hieße, heute vor etwas zu warnen, das sich bis dahin meist ändert.

## Ersteinrichtung aus einer Datei

- **Bei uns anders:** Die Rohdatei liegt nicht in der Datenbank (`finance.setup_session` hält nur Datei-Referenz, Bindung und Antworten), eine Finanzdatei bleibt nie ruhend gespeichert. Schlägt das Holen fehl, bittet der Bot um erneutes Senden.
