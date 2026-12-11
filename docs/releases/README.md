# Release texts

One file per version, `docs/releases/<tag>.md` (for example `v1.2.0.md`), reaches `main` through a pull request before the version is
started. The workflow `version` (`.github/workflows/version.yml`) checks it in the job `uebersicht` and uses it as the message of the
annotated tag; `release.yml` publishes that message as the release text and the update card in the chat shows its summaries.

The rule for the text (English intro, one `<!-- summary:<code> -->` marker per system language) lives in the header of
`scripts/release_notes_check.ps1`. Check a draft before the pull request:

```powershell
.\scripts\release_notes_check.ps1 -File docs/releases/v1.2.0.md
```
