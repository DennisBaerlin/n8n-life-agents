# PSScriptAnalyzer settings for scripts/**/*.ps1 — used by scripts/ps_lint.ps1
# (prek hook `ps-lint` + CI). Every excluded rule carries a one-line reason.
# Severity is Error+Warning only (Information rules are stylistic noise for our dev-tooling scripts).
# Everything not excluded below stays on (correctness rules).
@{
    Severity = @('Error', 'Warning')

    ExcludeRules = @(
        # Dev CLI scripts deliberately print colored progress/output to the console; they are
        # interactive tooling, not library/pipeline code that should emit objects. (PSSA docs cite
        # exactly this as the legitimate Write-Host exception.)
        'PSAvoidUsingWriteHost'

        # Scripts are UTF-8 with or without BOM (pwsh reads both; see .claude/rules/powershell.md).
        'PSUseBOMForUnicodeEncodedFile'

        # Naming rules stay off.
        #   PSUseApprovedVerbs — twelve internal helpers in test and build scripts use short verbs (Run-Case, Has-Answer,
        #     Web-Ok, Remote-Has, Sort-Ordinal ...); renaming them touches every call site and gains nothing (no exported cmdlets).
        #   PSUseSingularNouns — helpers that return a list carry a plural noun (Get-RuntimePins, Select-StaleOwnImages);
        #     renaming them touches every call site and gains nothing.

        # Same rationale: internal helpers, not user-facing cmdlets with a -WhatIf/-Confirm contract.
        'PSUseApprovedVerbs'
        'PSUseSingularNouns'
        'PSUseShouldProcessForStateChangingFunctions'

        # Excluded repo-wide (acceptable: these are dev/test/build tooling scripts, not production
        # cmdlets with a user-facing error contract). The pattern is best-effort diagnostic/cleanup
        # swallows in test teardown / probe paths (verified in e2e_test.ps1:
        # `try { <optional diagnostic> } catch { }`) — intentional, not hidden errors.
        'PSAvoidUsingEmptyCatchBlock'

        # The flagged params hold a signing passphrase (scripts/lib/native_process.ps1) or an invented test value; the
        # passphrase reaches gpg over stdin, never as an argument (scripts/dev/secret_stdin_test.ps1).
        'PSAvoidUsingPlainTextForPassword'

        # False positives: values a dot-sourced script reads look "assigned but unused" per file, likewise
        # ForEach-Object inner-scope assignments.
        'PSUseDeclaredVarsMoreThanAssignments'

        # Known false positives: switch params consumed via preference vars or passed through
        # scriptblocks (e.g. $Verify in gen_fn_catalog.ps1 / build_site.ps1, used params the analyzer can't trace).
        'PSReviewUnusedParameter'

        # The sole hit is Get-FileHash -Algorithm MD5 in db_apply.ps1 — a migration content-IDENTITY
        # hash compared against core.schema_version (change detection), NOT security. The stored
        # hashes require the algorithm stay stable, so this is intentional and must not change.
        'PSAvoidUsingBrokenHashAlgorithms'

        # The sole hit is $input in scripts/conversation_test.ps1: a local value inside a script that reads no pipeline.
        'PSAvoidAssignmentToAutomaticVariable'
    )
}
