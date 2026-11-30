# Dot-gesourct von scripts/contract_lint.ps1 (nutzt dessen $pkgDir, $RepoRoot, Read-Manifest, $errors): Pruefung (44).
# ---------------------------------------------------------------
# (44) KNOPF-AUSGANG (docs/reference/packages.md *Knopf-Ausgang*, Vertrag docs/package-contract.md §2 callback_handlers):
#     Nach einem Tipp bleibt der Text der alten Nachricht stehen; ein Handler liefert hoechstens eine Ergebnis-Zeile
#     (edit.append) oder eine neue Nachricht (reply), nie einen Ersatz-Text (edit.text). Geprueft wird der Rumpf jeder
#     handler_fn aus den callback_handlers-Bloecken und jeder answer_fn aus core.prompt_kinds (Seed in
#     agent.chat_prompts_init.sql). Nicht erkannt: ein edit-Objekt, das erst in einer Variable entsteht (dafuer der DB-Test des Handlers).
#     Die Gegenprobe (Selbst-Assert) laeuft bei jedem Lauf.
# ---------------------------------------------------------------
$beBad = "'edit'\s*,\s*jsonb_build_object\((?:[^()]|\([^()]*\))*?'text'\s*,|'edit'\s*,\s*'\{[^}]*`"text`""
function Get-FnBody([string]$Fn) {
    $pat = 'FUNCTION\s+' + [regex]::Escape($Fn) + '\s*\('
    foreach ($f in (Get-ChildItem (Join-Path $pkgDir '*\db\migrations\R__fn_*.sql') -ErrorAction SilentlyContinue)) {
        $t = [System.IO.File]::ReadAllText($f.FullName)
        $m = [regex]::Match($t, $pat)
        if ($m.Success) { $e = $t.IndexOf('$$;', $m.Index); return @{ File = $f.Name; Body = $(if ($e -gt 0) { $t.Substring($m.Index, $e - $m.Index) } else { $t.Substring($m.Index) }) } }
    }
    $null
}
$beFns = @{}
foreach ($pdir in (Get-ChildItem $pkgDir -Directory -ErrorAction SilentlyContinue)) {
    $mf = Read-Manifest $pdir.Name
    if ($null -eq $mf -or -not $mf.callback_handlers) { continue }
    foreach ($p in $mf.callback_handlers.PSObject.Properties) { if ($p.Value.handler_fn) { $beFns["$($p.Value.handler_fn)"] = "callback_handlers '$($p.Name)' ($($pdir.Name))" } }
}
$pkInit = Join-Path $pkgDir 'core\db\agent.chat_prompts_init.sql'
if (Test-Path $pkInit) {
    foreach ($m in [regex]::Matches([System.IO.File]::ReadAllText($pkInit), "\(\s*'([a-z_]+)'\s*,\s*'([a-z][a-z0-9_]*\.[a-z][a-z0-9_]*)'\s*,\s*'[a-z_]+'\s*\)")) {
        $beFns[$m.Groups[2].Value] = "prompt_kinds '$($m.Groups[1].Value)'"
    }
}
if ($beFns.Count -lt 5) { $errors.Add("KNOPF-AUSGANG: nur $($beFns.Count) Handler gefunden -- Manifest- oder Seed-Form geaendert? (Pruefung (44) liefe sonst leer)") }
foreach ($fn in $beFns.Keys) {
    $b = Get-FnBody $fn
    if (-not $b) { $errors.Add("KNOPF-AUSGANG: $fn ($($beFns[$fn])) ohne R__fn-Datei -- Rumpf nicht pruefbar."); continue }
    if ($b.Body -match $beBad) { $errors.Add("KNOPF-AUSGANG: $fn ($($beFns[$fn]), $($b.File)) ersetzt den Text der getippten Nachricht (edit.text) -- nur edit.append (Ergebnis-Zeile) oder reply (neue Nachricht).") }
}
# Gegenprobe: Ersatz-Text wird erkannt, Ergebnis-Zeile und reply nicht.
foreach ($c in @(@{ t = "RETURN jsonb_build_object('ok', true, 'edit', jsonb_build_object('text', v));"; bad = $true },
                 @{ t = "RETURN jsonb_build_object('ok', true, 'edit', jsonb_build_object('keep_text', f(a, b), 'text', v));"; bad = $true },
                 @{ t = "RETURN jsonb_build_object('ok', true, 'edit', jsonb_build_object('append', v), 'reply', jsonb_build_object('text', w));"; bad = $false })) {
    if (($c.t -match $beBad) -ne $c.bad) { $errors.Add("KNOPF-AUSGANG: Selbst-Assert der Pruefung (44) verfehlt: $($c.t)") }
}
