# Erfundene Testwerte

Das Repo ist öffentlich. Testfälle, Notizen, Kommentare und Doku-Beispiele nehmen ihre Werte aus diesem Vorrat oder erfinden neue. Nichts davon stammt aus einem echten Haushalt.

## Personas

| Rolle | Name |
|---|---|
| Owner | Erika Mustermann |
| Partnerin | Lena Beispiel |
| Kinder | Lisa Mustermann, Kim Beispiel, Tom |
| Haushalt der Mini-App-Tests (`tests/util/util_app_household.sql`) | Jonas, Mira, Lea, Tom |

## Werte

| Art | Erlaubt |
|---|---|
| Bank, Firma, Ort | Musterbank, Testbank, Beispielbank, Lindenbank, Eichenbank, Birkenbank, Testbroker, Beispiel GmbH, Beispielstadt |
| Versicherung, Krankenkasse | Lindenversicherung, Eichenversicherung, Birkenversicherung, Buchen BKK |
| Echte Anbieter | nur wo die Funktion an ihnen hängt: Import-Profile, Broker-Kalender und ihre Tests |
| IBAN | `DE09 0000 0000 0000 0000 01`, `DE79 0000 0000 0000 0000 02`, `DE52 0000 0000 0000 0000 03`, `DE25 0000 0000 0000 0000 04`, `DE95 0000 0000 0000 0000 05`, `DE68 0000 0000 0000 0000 06`, `DE41 0000 0000 0000 0000 07`, `DE14 0000 0000 0000 0000 08`, `DE84 0000 0000 0000 0000 09`, `DE57 0000 0000 0000 0000 10` |
| IBAN | `DE30 0000 0000 0000 0000 11`, `DE03 0000 0000 0000 0000 12`, `DE73 0000 0000 0000 0000 13`, `DE46 0000 0000 0000 0000 14`, `DE19 0000 0000 0000 0000 15`, `DE89 0000 0000 0000 0000 16`, `DE62 0000 0000 0000 0000 17`, `DE35 0000 0000 0000 0000 18`, `DE08 0000 0000 0000 0000 19`, `DE78 0000 0000 0000 0000 20` |
| IBAN | `DE51 0000 0000 0000 0000 21`, `DE24 0000 0000 0000 0000 22`, `DE94 0000 0000 0000 0000 23`, `DE67 0000 0000 0000 0000 24`, `DE40 0000 0000 0000 0000 25`, `DE13 0000 0000 0000 0000 26`, `DE83 0000 0000 0000 0000 27`, `DE56 0000 0000 0000 0000 28`, `DE29 0000 0000 0000 0000 29`, `DE02 0000 0000 0000 0000 30` |
| IBAN | `DE72 0000 0000 0000 0000 31`, `DE45 0000 0000 0000 0000 32`, `DE18 0000 0000 0000 0000 33`, `DE88 0000 0000 0000 0000 34`, `DE61 0000 0000 0000 0000 35` |
| IBAN | `DE36 0000 0000 0000 0000 00` (gehört in keinem Test zu einem Konto), `DE06 0000 0000 0000 0047 11` (Endziffern wie eine Kartennummer) |
| IBAN | `ZZ70 TEST 1234 5678 0000 01` (Ausland, Buchstaben hinter der Prüfziffer) |
| IBAN | `DE02 1001 0010 0006 8201 01`, `DE89 3704 0044 0532 0130 00` (veröffentlichte Beispielnummern) |
| Domain, E-Mail | `example.com`, `.test` ([RFC 2606](https://www.rfc-editor.org/rfc/rfc2606.html)) |
| IP-Adresse | die Allowlist in `scripts/privacy_lint.ps1` |
| Betrag, Stückzahl, Kurs, Datum | frei erfunden, nie aus einem Auszug übernommen und nie „leicht verändert“ |

## IBAN aus dem Vorrat

Neue Tests nehmen eine der erfundenen Nummern; zu ihnen kann es kein Konto geben:

- `DE…` mit Bankleitzahl `00000000`: Die erste Stelle einer Bankleitzahl ist das Clearing-Gebiet 1 bis 8 ([Merkblatt Bankleitzahlendatei der Bundesbank](https://bundesbank.de/resource/blob/602848/e03b419f5fd0cab2e11187714702cabc/472B63F073F071307366337C94F8C870/merkblatt-bankleitzahlendatei-data.pdf)).
- `ZZ…`: `ZZ` ist ein frei belegbarer Code und wird keinem Land zugeteilt ([ISO 3166-1 alpha-2](https://en.wikipedia.org/wiki/ISO_3166-1_alpha-2)).

`scripts/test_iban_lint.ps1` lehnt jede andere gültige IBAN unter `tests/` ab. Reicht der Vorrat nicht, kommt eine Nummer nach demselben Muster in die Tabelle.

## Einen Befund nachbauen

1. **Nur die Eigenschaft weitergeben.** Der Auftrag an die bauende Session lautet zum Beispiel „Rundungsfall bei kleiner Stückzahl“. Der Originaltext aus dem Gespräch und der echte Wert bleiben im privaten Bericht.
2. **Werte neu erfinden,** die Eigenschaft behalten (der Rundungsfall bleibt ein Rundungsfall).
3. **Anlass neutral nennen:** „Befund <Datum>“ und die Eigenschaft. Keine Person, keine Bank, kein Betrag, kein Hinweis auf den Haushalt, kein Vermerk, dass etwas „echt“ oder „live“ so war.

`scripts/privacy_lint.ps1` findet echte Werte, `scripts/owner_fact_lint.ps1` typische Formulierungen. Umschreibungen findet erst die Modell-Prüfung vor jedem Push (`/merge`).
