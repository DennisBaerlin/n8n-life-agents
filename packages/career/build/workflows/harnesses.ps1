#Requires -Version 7.6
# Career-Test-Harness-Eintraege (Paket-Beitrag zur Engine-Registry $script:Harnesses; init in lib/harness.ps1).
# Dot-gesourct von build.ps1 ueber den packages/*/build/workflows/*.ps1-Glob.
$script:Harnesses += @(
    [ordered]@{ name='agent.career_advisor.test_harness'; targetName='agent.career_advisor'; path='career-test'; inputMap=$null }
    # Mehrfach-Leser ohne Agent davor (infra_cases): fremde Datei -> ignored_files.
    [ordered]@{ name='agent.career.tool_extract_cv.test_harness'; targetName='agent.career.tool_extract_cv'; path='extract-cv-test'; inputMap=[ordered]@{ file_id='body.file_id'; more_file_ids='body.more_file_ids'; doc_hint='body.doc_hint'; chat_id='body.chat_id' } }
)
