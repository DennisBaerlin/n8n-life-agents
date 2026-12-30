# Vorschau für Sichtbares

Gestaltungsregeln: `docs/reference/ui.md`, Farben: `config/ui.tokens.json` (nur `var(--token)`). So wenig ändern wie möglich, kein Umbau.

## Aufnehmen

| Oberfläche | Weg |
|---|---|
| Übersicht-App, Vorschlag vor dem Bau | `.\scripts\dev\build_ui_compare.ps1 -Name <name> -Patch .local\ui_review\<name>\patch.js`, dann `preview_start` `ui-compare` |
| Übersicht-App nach dem Bau | `.\scripts\dev\build_ui_review.ps1 -Name <name> -Capture vorher`, nach dem Bau `-Capture nachher`; live: `preview_start` `mini-app`, dunkel mit `?scheme=dark` |
| Doku-Seite | `.\scripts\build_site.ps1`, dann dasselbe Skript mit `-Surface site -Pages <seiten>`; live: `preview_start` `docs-site` |
| Einrichtung, Mac-App | dasselbe Skript mit `-Surface wizard` (braucht Docker) bzw. `-Surface desktop` |
| Bot-Texte | nach dem Commit `.\scripts\dev\build_text_review.ps1 -Name <name>`, „Wann“ und „Wer“ ausfüllen; in `nachrichten.md` die ganzen Nachrichten, wie sie im Chat stehen |
| Varianten A/B/C | je Bild `.\scripts\dev\mark_variant.ps1` |

Aufnehmen heißt: jeder betroffene Bildschirm und Zustand, hell und dunkel, dazu lange Namen, große Beträge und Leeres. 320 px Breite ohne seitliches Überlaufen, Konsole ohne Fehler, `.\scripts\ui_token_lint.ps1` grün. Ein neuer Zustand der App kommt zuerst ins Datenmodell `scripts/dev/lib/app_preview_data.json`.

## Prüfen lassen, dann zeigen

1. Agent `reviewer`, Auftrag „Aussehen“, mit dem Ordner der Bilder oder Texte und einem Satz zur Änderung. Bot-Texte vorher Auftrag „Laie“, in eigenem Aufruf nur mit `nachrichten.md`; erzählt er sie anders nach als gemeint, ist das ein Fund. Funde beheben oder begründen; das Ergebnis geht mit an den Owner.
2. Zeigen: am Rechner im Browser-Bereich mit anklickbarem Link, unterwegs Bilder per `SendUserFile` (PNG höchstens 300 KB). Unterwegs kein `preview_start`, es kann auf eine Freigabe am Rechner warten.
3. Markierungen des Owners je in einem Satz wiedergeben, dann ändern, nachfragen oder begründet ablehnen. Sein Ja gilt für genau den gezeigten Stand.

## Übersicht-App

Zur App zählen `packages/<pkg>/build/app/**`, `core.main_app_serve`, `provisioning/kern/src/app.ts`, `*fn_app_*`, Texte `<pkg>.app.*` und `app_screens` im Manifest. Ändern geht nur im App-Fenster, das der Owner öffnet: `.\scripts\grant_app_window.ps1`. Vorschau und Datenmodell gehen ohne. Eine geänderte Rechen-`fn_*` kann die Anzeige mitverändern: dem Owner sagen. Ändert sich der Bildschirm Vermögen, die Doku-Bilder neu machen: `.\scripts\dev\render_app_screenshots.ps1`, danach `.\scripts\build_site.ps1`.

## Doku-Seite

Seiten: `docs/site/content/docs/<slug>.md`, neue auch in `docs/site/data/docsnav.yaml`. Einfache Du-Ansprache, was man sieht und tut, nur erfundene Werte, Fakten gegen den Code gelesen. Links relativ mit `.html`; Anker wie `{#name}` nur zusammen mit ihrem Verweis im Code ändern. Quelle und gebauten Stand zusammen committen, vorher `.\scripts\build_site.ps1 -Verify`.
