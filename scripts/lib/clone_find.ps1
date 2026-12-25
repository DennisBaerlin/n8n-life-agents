#Requires -Version 7.6
# clone_find.ps1 -- Vergleich der Klon-Pruefung: gleiche Token-Folgen finden, den Stand lesen, erzeugte Teile weglassen.
# Dot-gesourct von clone_lint.ps1. Schwellen, Regeln je Typ und was nicht zaehlt stehen im Kopf dort.
. (Join-Path $PSScriptRoot 'clone_tokens.ps1')
. (Join-Path $PSScriptRoot 'ui_tokens.ps1')

$CloneFindCs = @'
using System;
using System.Collections.Generic;

namespace CloneScan
{
    public class Hit
    {
        public int Type;
        public string Path, OtherPath;
        public int Line, End, OtherLine;
    }

    public static class Finder
    {
        struct Occ { public int Seg, At; }

        static Tok[] Stream(Segment s, int type) { return type == 1 ? s.Exact : s.Loose; }

        static bool Skipped(Segment s, int type) { return type == 2 && s.Path.StartsWith("tests/", StringComparison.Ordinal); }

        static ulong Mix(ulong h, ulong v) { unchecked { return (h ^ v) * 1099511628211UL; } }

        static ulong[] TextHashes(Tok[] t)
        {
            var result = new ulong[t.Length];
            for (int i = 0; i < t.Length; i++)
            {
                ulong h = 14695981039346656037UL;
                foreach (var c in t[i].Text) h = Mix(h, c);
                result[i] = h;
            }
            return result;
        }

        // Fenster-Schluessel eines Segments; Typ 2 haengt je Name den Abstand zum vorigen Vorkommen im Fenster an
        // (0 = erstes Vorkommen): gleiche Namen bleiben gleich, verschiedene verschieden. Typ 2 braucht Kontrollfluss im Fenster.
        static IEnumerable<KeyValuePair<int, ulong>> Windows(Segment seg, int type, int k)
        {
            var t = Stream(seg, type);
            if (t.Length < k || Skipped(seg, type)) yield break;
            var text = TextHashes(t);
            int[] previous = null;
            if (type == 2)
            {
                previous = new int[t.Length];
                var last = new Dictionary<int, int>();
                for (int i = 0; i < t.Length; i++)
                {
                    previous[i] = -1;
                    if (t[i].Name == 0) continue;
                    int at;
                    if (last.TryGetValue(t[i].Name, out at)) previous[i] = at;
                    last[t[i].Name] = i;
                }
            }
            ulong start = Mix(14695981039346656037UL, (ulong)seg.Lang.GetHashCode());
            int flow = 0;
            for (int i = 0; i < k - 1; i++) if (t[i].Flow) flow++;
            for (int i = 0; i + k <= t.Length; i++)
            {
                if (t[i + k - 1].Flow) flow++;
                if (type == 1 || flow > 0)
                {
                    ulong h = start;
                    for (int n = i; n < i + k; n++)
                    {
                        h = Mix(h, text[n]);
                        if (type == 2 && t[n].Name != 0) h = Mix(h, previous[n] >= i ? (ulong)(n - previous[n]) : 0UL);
                    }
                    yield return new KeyValuePair<int, ulong>(i, h);
                }
                if (t[i].Flow) flow--;
            }
        }

        // Vorkommen je Fenster-Schluessel; innerhalb eines Segments ohne Ueberlappung.
        static void Collect(IList<Segment> segments, int type, int k, HashSet<ulong> wanted, Dictionary<ulong, List<Occ>> into)
        {
            var windows = new KeyValuePair<int, ulong>[segments.Count][];
            System.Threading.Tasks.Parallel.For(0, segments.Count, s =>
            {
                var own = new List<KeyValuePair<int, ulong>>();
                foreach (var w in Windows(segments[s], type, k))
                    if (wanted == null || wanted.Contains(w.Value)) own.Add(w);
                windows[s] = own.ToArray();
            });
            var seen = new Dictionary<ulong, int>();
            for (int s = 0; s < segments.Count; s++)
            {
                seen.Clear();
                foreach (var w in windows[s])
                {
                    // Gegen das zuletzt gesehene Fenster, nicht das zuletzt gezaehlte: sonst waechst die Zahl mit der
                    // Laenge einer Kette gleich gebauter Zeilen.
                    int previous;
                    bool overlaps = seen.TryGetValue(w.Value, out previous) && w.Key - previous < k;
                    seen[w.Value] = w.Key;
                    if (overlaps) continue;
                    List<Occ> list;
                    if (!into.TryGetValue(w.Value, out list)) into[w.Value] = list = new List<Occ>(1);
                    list.Add(new Occ { Seg = s, At = w.Key });
                }
            }
        }

        // current: alle Segmente des geprueften Stands. changed: Pfade der neuen, geaenderten oder geloeschten Dateien (null = alle melden).
        // bases: je Vergleichs-Stand die Segmente derselben geaenderten Dateien. frozen: Dateien, deren Paare untereinander
        // nicht zaehlen (nur ohne Vergleich).
        public static List<Hit> Find(IList<Segment> current, HashSet<string> changed, IList<IList<Segment>> bases, HashSet<string> frozen, int type, int k, int minLines)
        {
            var hits = new List<Hit>();
            var mine = new List<int>();
            for (int s = 0; s < current.Count; s++)
                if (changed == null || changed.Contains(current[s].Path)) mine.Add(s);

            HashSet<ulong> wanted = null;
            if (changed != null)
            {
                wanted = new HashSet<ulong>();
                foreach (var s in mine)
                    foreach (var w in Windows(current[s], type, k)) wanted.Add(w.Value);
            }
            var now = new Dictionary<ulong, List<Occ>>();
            Collect(current, type, k, wanted, now);

            var before = new List<Dictionary<ulong, List<Occ>>>();
            var changedNow = new Dictionary<ulong, List<Occ>>();
            if (changed != null)
            {
                var own = new List<Segment>();
                foreach (var s in mine) own.Add(current[s]);
                Collect(own, type, k, wanted, changedNow);
                foreach (var b in bases)
                {
                    var map = new Dictionary<ulong, List<Occ>>();
                    Collect(b, type, k, wanted, map);
                    before.Add(map);
                }
            }

            Func<ulong, bool> isNew = h =>
            {
                List<Occ> all;
                if (!now.TryGetValue(h, out all) || all.Count < 2) return false;
                if (changed == null)
                {
                    foreach (var o in all) if (frozen == null || !frozen.Contains(current[o.Seg].Path)) return true;
                    return false;
                }
                List<Occ> list;
                int ownNow = changedNow.TryGetValue(h, out list) ? list.Count : 0;
                int was = 0;
                foreach (var map in before)
                    was = Math.Max(was, all.Count - ownNow + (map.TryGetValue(h, out list) ? list.Count : 0));
                return all.Count > was;
            };

            foreach (var s in mine)
            {
                var seg = current[s];
                if (changed == null && frozen != null && frozen.Contains(seg.Path)) continue;
                var t = Stream(seg, type);
                var starts = new List<KeyValuePair<int, ulong>>();
                var verdict = new Dictionary<ulong, bool>();
                foreach (var w in Windows(seg, type, k))
                {
                    bool v;
                    if (!verdict.TryGetValue(w.Value, out v)) verdict[w.Value] = v = isNew(w.Value);
                    if (v) starts.Add(w);
                }
                for (int a = 0; a < starts.Count;)
                {
                    int b = a;
                    while (b + 1 < starts.Count && starts[b + 1].Key <= starts[b].Key + k) b++;
                    int first = starts[a].Key, last = starts[b].Key + k - 1;
                    var other = Partner(current, changed, now[starts[a].Value], s, first, k);
                    if (other.HasValue)
                    {
                        var o = current[other.Value.Seg];
                        var there = Stream(o, type);
                        int theirLast = Math.Min(there.Length - 1, other.Value.At + last - first);
                        // Die laengere Seite zaehlt: Zusammenziehen auf wenige Zeilen verkleinert die Kopie nicht.
                        int lines = Math.Max(t[last].End - t[first].Line, there[theirLast].End - there[other.Value.At].Line) + 1;
                        if (lines >= minLines)
                            hits.Add(new Hit { Type = type, Path = seg.Path, Line = t[first].Line, End = t[last].End, OtherPath = o.Path, OtherLine = there[other.Value.At].Line });
                    }
                    a = b + 1;
                }
            }
            return hits;
        }

        // Gegenstueck fuer die Meldung: am liebsten eine unveraenderte Datei, dann eine andere, dann eine andere Stelle.
        static Occ? Partner(IList<Segment> current, HashSet<string> changed, List<Occ> all, int seg, int at, int k)
        {
            Occ? best = null;
            int rank = -1;
            foreach (var o in all)
            {
                if (o.Seg == seg && Math.Abs(o.At - at) < k) continue;
                int r = o.Seg == seg ? 0 : (changed != null && !changed.Contains(current[o.Seg].Path)) ? 2 : 1;
                if (r > rank) { best = o; rank = r; }
            }
            return best;
        }
    }

    public static class Git
    {
        // Inhalte vieler Objekte ueber einen einzigen cat-file-Prozess.
        public static Dictionary<string, string> Blobs(string repo, IEnumerable<string> ids)
        {
            var wanted = new List<string>(new HashSet<string>(ids));
            var result = new Dictionary<string, string>();
            if (wanted.Count == 0) return result;
            var info = new System.Diagnostics.ProcessStartInfo("git") { RedirectStandardInput = true, RedirectStandardOutput = true, UseShellExecute = false };
            foreach (var a in new[] { "-C", repo, "cat-file", "--batch" }) info.ArgumentList.Add(a);
            using (var p = System.Diagnostics.Process.Start(info))
            {
                var writer = System.Threading.Tasks.Task.Run(() => { foreach (var id in wanted) p.StandardInput.Write(id + "\n"); p.StandardInput.Close(); });
                var stream = new System.IO.BufferedStream(p.StandardOutput.BaseStream, 1 << 16);
                var utf8 = new System.Text.UTF8Encoding(false);
                foreach (var id in wanted)
                {
                    var head = new System.Text.StringBuilder();
                    for (int c = stream.ReadByte(); c != '\n'; c = stream.ReadByte())
                    {
                        if (c < 0) throw new System.IO.IOException("git cat-file endet vor " + id);
                        head.Append((char)c);
                    }
                    var parts = head.ToString().Split(' ');
                    if (parts.Length != 3) throw new System.IO.IOException("Objekt nicht lesbar: " + head);
                    var body = new byte[int.Parse(parts[2])];
                    for (int got = 0; got < body.Length;)
                    {
                        int n = stream.Read(body, got, body.Length - got);
                        if (n <= 0) throw new System.IO.IOException("git cat-file endet in " + id);
                        got += n;
                    }
                    stream.ReadByte();
                    result[id] = utf8.GetString(body);
                }
                writer.Wait();
                p.WaitForExit();
                if (p.ExitCode != 0) throw new System.IO.IOException("git cat-file Exit " + p.ExitCode);
            }
            return result;
        }
    }
}
'@

if (-not ('CloneScan.Finder' -as [type])) {
    # Beide Teile in einer Uebersetzung: using-Zeilen muessen in C# vor dem ersten Namespace stehen.
    $usings = [regex]::Matches("$CloneTokensCs`n$CloneFindCs", '(?m)^using [^;]+;').Value | Sort-Object -Unique
    $bodies = @($CloneTokensCs, $CloneFindCs) | ForEach-Object { $_ -replace '(?m)^using [^;]+;\r?\n', '' }
    Add-Type -TypeDefinition (($usings + $bodies) -join "`n")
}

# Sprache einer Datei; $null = nicht geprueft. 'tpl' entscheidet erst der Inhalt (bash-Shebang).
function Get-CloneLang([string]$Path) {
    if ($Path -match '^(packages/[^/]+/workflows/|docs/site/public/|tests/.*\.sql$)|(^|/)(vendor|node_modules)/') { return $null }
    switch -Regex -CaseSensitive ($Path) {
        '\.(ps1|psm1|psd1)$' { return 'ps' }
        '\.sql$' { return 'sql' }
        '\.sh$' { return 'sh' }
        '\.tpl$' { return 'tpl' }
        '\.(js|mjs|cjs)$' { return 'js' }
        '\.html$' { return 'html' }
        '\.rs$' { return 'rs' }
    }
    return $null
}

function Invoke-CloneGit([string]$Repo, [string[]]$GitArgs) {
    $out = & git -C $Repo -c core.quotePath=false @GitArgs
    if ($LASTEXITCODE -ne 0) { throw "git $($GitArgs -join ' ') fehlgeschlagen (Exit $LASTEXITCODE)" }
    $out
}

# Pfad -> Objekt-Id aller geprueften Dateien: -Rev '' = Index, sonst Commit.
function Get-CloneTree([string]$Repo, [string]$Rev) {
    $tree = New-Object 'System.Collections.Generic.Dictionary[string,string]' ([System.StringComparer]::Ordinal)
    if ($Rev) {
        foreach ($l in (Invoke-CloneGit $Repo @('ls-tree', '-r', '--full-tree', $Rev))) {
            if ($l -match '^100\d{3} blob (\S+)\t(.*)$' -and (Get-CloneLang $Matches[2])) { $tree[$Matches[2]] = $Matches[1] }
        }
    } else {
        foreach ($l in (Invoke-CloneGit $Repo @('ls-files', '-s'))) {
            if ($l -match '^100\d{3} (\S+) \d\t(.*)$' -and (Get-CloneLang $Matches[2])) { $tree[$Matches[2]] = $Matches[1] }
        }
    }
    , $tree
}

# Register des Generators: Pfad -> Muster seiner erzeugten Bloecke.
$CloneGenerated = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
foreach ($c in (Get-UiCopies)) { foreach ($f in $c.Files) { $CloneGenerated[$f] = @($CloneGenerated[$f]) + (Get-UiCopyRegex (Split-Path $c.Source -Leaf)) } }
foreach ($b in (Get-UiLocaleBlocks)) { $CloneGenerated[$b.File] = @($CloneGenerated[$b.File]) + (Get-UiLocaleRegex $b.Name) }

# Erzeugte Bloecke durch Leerzeilen ersetzen (Zeilennummern bleiben).
function Remove-CloneGenerated([string]$Path, [string]$Text) {
    $Text = $Text.Replace("`r`n", "`n")
    foreach ($r in @($CloneGenerated[$Path] | Where-Object { $_ })) { $Text = $r.Replace($Text, { param($m) "`n" * ($m.Value.Split("`n").Count - 1) }) }
    $Text
}

# Segment-Sprache einer Datei (html enthaelt JavaScript, tpl ist bash).
function Get-CloneSegmentLang([string]$Path) {
    $lang = Get-CloneLang $Path
    if ($lang -eq 'html') { return 'js' }
    if ($lang -eq 'tpl') { return 'sh' }
    return $lang
}

# Segmente der genannten Dateien eines Stands. -Need: nur Segment-Sprachen, die ein Treffer beruehren kann ($null = alle);
# eine PowerShell-Datei gehoert dann auch dazu, wenn sie Code der gesuchten Sprache in Zeichenketten tragen kann.
function Get-CloneSegments([string]$Repo, $Tree, [string[]]$Paths, $Need) {
    $markers = @()
    if ($Need -and $Need.Contains('sql')) { $markers += 'Build-Pg' }
    if ($Need -and $Need.Contains('js')) { $markers += 'jsCode' }
    $Paths = @($Paths | Where-Object { $l = Get-CloneSegmentLang $_; $null -eq $Need -or $Need.Contains($l) -or ($l -eq 'ps' -and $markers) })
    $blobs = [CloneScan.Git]::Blobs($Repo, [string[]]@($Paths | ForEach-Object { $Tree[$_] }))
    $names = [System.Collections.Generic.List[string]]::new()
    $langs = [System.Collections.Generic.List[string]]::new()
    $sources = [System.Collections.Generic.List[string]]::new()
    foreach ($p in $Paths) {
        $text = $blobs[$Tree[$p]]
        $lang = Get-CloneLang $p
        if ($lang -eq 'tpl') {
            if ($text -notmatch '^\uFEFF?#!.*\bbash\b') { continue }
            $lang = 'sh'
        }
        if ($lang -eq 'ps' -and $Need -and -not $Need.Contains('ps') -and -not @($markers | Where-Object { $text -match $_ })) { continue }
        if ($CloneGenerated.ContainsKey($p)) { $text = Remove-CloneGenerated $p $text }
        $names.Add($p); $langs.Add($lang); $sources.Add($text)
    }
    , [CloneScan.Lexer]::LexAll($names.ToArray(), $langs.ToArray(), $sources.ToArray())
}
