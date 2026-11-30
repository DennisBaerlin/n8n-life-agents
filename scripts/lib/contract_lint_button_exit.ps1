# Dot-gesourct von scripts/contract_lint.ps1 (nutzt dessen $pkgDir, $RepoRoot, Read-Manifest, $errors): Pruefung (44).
# ---------------------------------------------------------------
# (44) KNOPF-AUSGANG (docs/reference/packages.md *Knopf-Ausgang*, Vertrag docs/package-contract.md §2 callback_handlers):
#     Nach einem Tipp bleibt der Text der alten Nachricht stehen; ein Handler liefert hoechstens eine Ergebnis-Zeile
#     (edit.append) oder eine neue Nachricht (reply), nie einen Ersatz-Text (edit.text). Geprueft wird der Rumpf jeder
#     handler_fn aus den callback_handlers-Bloecken und jeder answer_fn aus core.prompt_kinds (Core-Arten im Seed von
#     agent.chat_prompts_init.sql, Paket-Arten im Manifest-Block prompt_kinds). Nicht erkannt: ein edit-Objekt, das erst in einer Variable entsteht (dafuer der DB-Test des Handlers).
#     Dazu: jeder Knopf-Text hat seine Vergangenheitsform <key>_done (unten). Die Gegenproben (Selbst-Asserts) laufen bei jedem Lauf.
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
# Paket-Arten der offenen Frage: Manifest-Block prompt_kinds { "<kind>": { answer_fn, on_reply } }.
foreach ($pdir in (Get-ChildItem $pkgDir -Directory -ErrorAction SilentlyContinue)) {
    $mf = Read-Manifest $pdir.Name
    if ($null -eq $mf -or -not $mf.prompt_kinds) { continue }
    foreach ($p in $mf.prompt_kinds.PSObject.Properties) { if ($p.Name -ne '_comment' -and $p.Value.answer_fn) { $beFns["$($p.Value.answer_fn)"] = "prompt_kinds '$($p.Name)' ($($pdir.Name))" } }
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

# Vergangenheitsform je Knopf-Text (Owner-Entscheid, Lesen zur Laufzeit core.fn_tap_line): jeder Katalog-Key, der als Knopf-Text
# dient, hat in derselben Paket-Datei ein Geschwister <key>_done (locale_lint (4) haelt en/ko gleich). Knopf-Text ist jeder Key
# mit Namensteil btn/button (ohne die Start-App core.desktop.*), jeder Key in einer Tastatur der gebauten Workflows und die
# Bestaetigungs-Knoepfe ohne diesen Namensteil ($beBtnExtra, nur mit Grund ergaenzen).
$beBtnExtra = @('core.hitl.approve', 'core.hitl.cancel', 'finance.hitl.accept_depot_risk', 'finance.dialog.emoji_more')
function Get-MissingDoneKey([hashtable]$Cat, [string[]]$Used) {
    # Ein Key ist selbst eine Vergangenheitsform, wenn es ihn ohne '_done' als Knopf gibt (estate.dialog.btn_done ist ein Knopf).
    $want = @($Cat.Keys | Where-Object { $_ -match '\.(btn|button)([._]|$)' -and $_ -notmatch '^core\.desktop\.' -and -not ($_ -match '^(.+)_done$' -and $Cat.ContainsKey($Matches[1])) }) + @($Used)
    @($want | Sort-Object -Unique | Where-Object { $Cat.ContainsKey($_) -and -not $Cat.ContainsKey("${_}_done") })
}
$beCat = @{}
foreach ($lf in (Get-ChildItem (Join-Path $pkgDir '*\locales\de.json') -ErrorAction SilentlyContinue)) {
    $j = [System.IO.File]::ReadAllText($lf.FullName) | ConvertFrom-Json
    foreach ($q in $j.PSObject.Properties) { if (-not $q.Name.StartsWith('_')) { $beCat[$q.Name] = $true } }
}
$beUsed = @($beBtnExtra)
foreach ($wf in (Get-ChildItem (Join-Path $pkgDir '*\workflows\*.json') -ErrorAction SilentlyContinue)) {
    $w = $null; try { $w = [System.IO.File]::ReadAllText($wf.FullName) | ConvertFrom-Json } catch { continue }
    foreach ($n in @($w.nodes)) {
        $t = @(foreach ($r in @($n.parameters.inlineKeyboard.rows)) { foreach ($b in @($r.row.buttons)) { "$($b.text)" } }) +
             @("$($n.parameters.approvalOptions.values.approveLabel)", "$($n.parameters.approvalOptions.values.disapproveLabel)")
        foreach ($x in $t) { foreach ($m in [regex]::Matches($x, "\['([a-z0-9_]+\.[a-z0-9_.]+)'\]")) { $beUsed += $m.Groups[1].Value } }
    }
}
foreach ($k in (Get-MissingDoneKey $beCat $beUsed)) { $errors.Add("KNOPF-AUSGANG: Knopf-Text '$k' ohne Vergangenheitsform '${k}_done' im Katalog (de/en/ko) -- die getippte Nachricht zeigte sonst nur 'Gewählt: <Knopftext>'.") }
# Gegenprobe: ein Knopf ohne _done wird gemeldet, mit _done nicht, Start-App-Knoepfe und benutzte Keys werden mitgezaehlt.
$g = Get-MissingDoneKey @{ 'x.a.btn_go' = 1; 'x.a.btn_ok' = 1; 'x.a.btn_ok_done' = 1; 'core.desktop.kit.button' = 1; 'x.hitl.yes' = 1 } @('x.hitl.yes')
if ((@($g) -join ',') -ne 'x.a.btn_go,x.hitl.yes') { $errors.Add("KNOPF-AUSGANG: Selbst-Assert der Vergangenheits-Pruefung verfehlt: $(@($g) -join ',')") }
# Eindeutigkeit (core.fn_tap_line sucht ueber den Knopftext): ein Knopftext darf nicht zu zwei verschiedenen Vergangenheitsformen
# fuehren, und ein Knopftext mit Platzhaltern braucht festen Text daneben (sonst passte '{label}' auf jeden Knopf).
function Get-AmbiguousTapText([hashtable]$Txt) {
    $byText = @{}; $bad = @()
    foreach ($k in $Txt.Keys) {
        if ($k -notmatch '^(.+)_done$' -or -not $Txt.ContainsKey($Matches[1])) { continue }
        $btn = [string]$Txt[$Matches[1]]
        if (($btn -replace '\{[a-z_]+\}', '').Trim() -eq '') { $bad += "Knopftext nur aus Platzhaltern: $($Matches[1])" }
        if ($byText.ContainsKey($btn) -and $byText[$btn].done -ne [string]$Txt[$k]) { $bad += "Knopftext '$btn' fuehrt zu zwei Vergangenheitsformen ($($byText[$btn].key), $($Matches[1]))" }
        else { $byText[$btn] = @{ key = $Matches[1]; done = [string]$Txt[$k] } }
    }
    return ,$bad
}
foreach ($lang in 'de', 'en', 'ko') {
    $txt = @{}
    foreach ($lf in (Get-ChildItem (Join-Path $pkgDir "*\locales\$lang.json") -ErrorAction SilentlyContinue)) {
        $j = [System.IO.File]::ReadAllText($lf.FullName) | ConvertFrom-Json
        foreach ($q in $j.PSObject.Properties) { if (-not $q.Name.StartsWith('_')) { $txt[$q.Name] = $q.Value } }
    }
    foreach ($x in (Get-AmbiguousTapText $txt)) { $errors.Add("KNOPF-AUSGANG ($lang): $x -- Knopftext oder Vergangenheitsform angleichen.") }
}
$ga = Get-AmbiguousTapText @{ 'a.btn_x' = 'Aus'; 'a.btn_x_done' = 'Aus A'; 'b.btn_y' = 'Aus'; 'b.btn_y_done' = 'Aus B'; 'c.btn_z' = '{label}'; 'c.btn_z_done' = 'Z' }
if (@($ga).Count -ne 2) { $errors.Add("KNOPF-AUSGANG: Selbst-Assert der Eindeutigkeits-Pruefung verfehlt: $(@($ga) -join '; ')") }
