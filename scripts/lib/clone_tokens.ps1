#Requires -Version 7.6
# clone_tokens.ps1 -- Zerleger der Klon-Pruefung: Quelltext je Sprache in Tokens ohne Kommentare und Layout.
# Dot-gesourct von clone_find.ps1, das daraus mit seinem eigenen C#-Teil eine Uebersetzung macht ($CloneTokensCs).
# C# statt PowerShell: der ganze Baum sind weit ueber eine Million Tokens, eine PowerShell-Schleife kostet dabei Minuten.
# Je Datei entstehen Segmente mit zwei Stroemen:
#   Exact   Tokens wie geschrieben (Typ 1; PowerShell und SQL kleingeschrieben, SQL-Zeichenketten ausgenommen)
#   Loose   Typ 2: Namen mit Kennung (Tok.Name; clone_find vergleicht sie je Fenster konsistent), Werte blind, PowerShell-
#           Datenliterale und SQL-VALUES ohne Kontrollfluss als ein Token; Flow markiert Kontrollfluss
# Zeichenketten, die an jsCode oder als Abfrage an Build-Pg gehen, werden zusaetzlich als eigenes Segment ihrer Sprache
# zerlegt. Ein Zerleger, der an offenem String, Kommentar oder Klammer scheitert, wirft (die Pruefung ist dann rot);
# eingebettete Ausschnitte zaehlen dann nur als Zeichenkette.

$CloneTokensCs = @'
using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Management.Automation.Language;
using System.Text;
using System.Text.RegularExpressions;

namespace CloneScan
{
    public struct Tok
    {
        public string Text;     // Vergleichsform
        public int Name;        // 0 = kein Name, sonst Kennung des Namens (gleicher Name = gleiche Kennung)
        public bool Flow;
        public int Line, End;
    }

    public class Segment
    {
        public string Path, Lang;
        public Tok[] Exact, Loose;
    }

    public static class Lexer
    {
        static readonly ConcurrentDictionary<string, int> names = new ConcurrentDictionary<string, int>(StringComparer.Ordinal);
        static int lastName;

        static HashSet<string> Words(string s) { return new HashSet<string>(s.Split(new[] { ' ', '\n', '\r' }, StringSplitOptions.RemoveEmptyEntries), StringComparer.Ordinal); }

        static readonly HashSet<string> SqlKeywords = Words(@"add all alter and any array as asc begin between bigint boolean by case cast
            check coalesce column commit conflict constraint continue count create cross current_date current_timestamp current_user date
            declare default delete desc distinct do drop each else elsif end except exception execute exists exit false filter fetch first
            for foreach foreign found from full function get grant greatest group having if ilike immutable in index inner insert int
            integer intersect into is join jsonb json key language last lateral least left like limit lock loop new not notice null nulls
            nullif numeric of offset old on only or order ordinality outer over partition perform plpgsql primary raise record references
            replace return returning returns revoke right rollback row rows security select set setof share slice sql stable strict table
            temp text then timestamptz to trigger true type union unique update using uuid values view volatile when where while window
            with without definer invoker search_path interval");
        static readonly HashSet<string> ShKeywords = Words("if then elif else fi for in do done while until case esac function local return break continue declare readonly export set shift exit trap test");
        static readonly HashSet<string> JsKeywords = Words("async await break case catch class const continue default delete do else export extends false finally for from function if import in instanceof let new null of return static super switch this throw true try typeof undefined var void while yield");
        static readonly HashSet<string> RsKeywords = Words("as async await break const continue crate dyn else enum extern false fn for if impl in let loop match mod move mut pub ref return self Self static struct super trait true type unsafe use where while");

        static readonly HashSet<string> PsFlow = Words("if elseif else foreach for while do switch return throw try catch finally break continue foreach-object where-object -and -or");
        static readonly HashSet<string> SqlFlow = Words("if elsif else case when loop for foreach while return raise exception continue exit");
        static readonly HashSet<string> ShFlow = Words("if elif else for while until case return break continue exit && ||");
        static readonly HashSet<string> JsFlow = Words("if else for while do switch case return throw try catch finally break continue && || ?");
        static readonly HashSet<string> JsMemberFlow = Words("map filter forEach reduce some every find");
        static readonly HashSet<string> RsFlow = Words("if else for while loop match return break continue");
        static readonly HashSet<string> DdlObject = Words("table trigger function index view column constraint type schema extension sequence policy role procedure");

        class Stream
        {
            public readonly List<Tok> Exact = new List<Tok>();
            public readonly List<Tok> Loose = new List<Tok>();

            // loose = Ersatztext im lockeren Strom (null = text, bei Namen 'id'); isName: text bestimmt die Namens-Kennung.
            public void Add(string text, string loose, bool isName, bool flow, int line, int end)
            {
                Exact.Add(new Tok { Text = text, Flow = flow, Line = line, End = end });
                var t = new Tok { Text = loose ?? text, Flow = flow, Line = line, End = end };
                if (isName)
                {
                    t.Name = names.GetOrAdd(text, _ => System.Threading.Interlocked.Increment(ref lastName));
                    t.Text = loose ?? "id";
                }
                Loose.Add(t);
            }
        }

        static Segment Make(string path, string lang, Stream s, List<Tok> loose = null)
        {
            return new Segment { Path = path, Lang = lang, Exact = s.Exact.ToArray(), Loose = (loose ?? s.Loose).ToArray() };
        }

        // Alle Dateien parallel; die Reihenfolge der Segmente folgt der Eingabe, der erste Fehler in Eingabe-Reihenfolge wird geworfen.
        public static List<Segment> LexAll(string[] paths, string[] langs, string[] sources)
        {
            var parts = new List<Segment>[paths.Length];
            var errors = new string[paths.Length];
            System.Threading.Tasks.Parallel.For(0, paths.Length, i =>
            {
                try { parts[i] = Lex(paths[i], langs[i], sources[i]); }
                catch (FormatException e) { errors[i] = e.Message; }
            });
            var result = new List<Segment>();
            for (int i = 0; i < paths.Length; i++)
            {
                if (errors[i] != null) throw new FormatException(errors[i]);
                result.AddRange(parts[i]);
            }
            return result;
        }

        public static List<Segment> Lex(string path, string lang, string source)
        {
            var src = source.Replace("\r\n", "\n");
            if (src.Length > 0 && src[0] == '﻿') src = src.Substring(1);
            var result = new List<Segment>();
            try
            {
                switch (lang)
                {
                    case "ps": LexPs(path, src, result); break;
                    case "sql": result.Add(LexSql(path, src, 1)); break;
                    case "sh": result.Add(LexSh(path, src)); break;
                    case "js": result.Add(LexJs(path, src, 1)); break;
                    case "html":
                        foreach (Match m in Regex.Matches(src, @"<script(?![^>]*\bsrc=)(?![^>]*application/(?:ld\+)?json)[^>]*>(.*?)</script>", RegexOptions.Singleline | RegexOptions.IgnoreCase))
                            result.Add(LexJs(path, m.Groups[1].Value, 1 + Count(src, 0, m.Groups[1].Index)));
                        break;
                    case "rs": result.Add(LexRs(path, src)); break;
                    default: throw new FormatException("unbekannte Sprache " + lang);
                }
            }
            catch (FormatException e) { throw new FormatException(path + ": nicht zerlegbar (" + e.Message + ")"); }
            return result;
        }

        static int Count(string s, int from, int to)
        {
            int n = 0;
            for (int i = from; i < to; i++) if (s[i] == '\n') n++;
            return n;
        }

        // ---------------------------------------------------------------- PowerShell
        static void LexPs(string path, string src, List<Segment> result)
        {
            Token[] tokens; ParseError[] errors;
            var ast = Parser.ParseInput(src, out tokens, out errors);
            if (errors.Length > 0) throw new FormatException("Zeile " + errors[0].Extent.StartLineNumber + ": " + errors[0].Message);

            var s = new Stream();
            var offsets = new List<int>();
            foreach (var t in tokens)
            {
                var k = t.Kind;
                if (k == TokenKind.Comment || k == TokenKind.NewLine || k == TokenKind.LineContinuation || k == TokenKind.EndOfInput || k == TokenKind.Semi) continue;
                var text = Regex.Replace(t.Text.ToLowerInvariant(), "[\n\t ]+", " ");
                string loose = null; bool isName = false;
                if ((t.TokenFlags & TokenFlags.Keyword) != 0) { }
                else if (k == TokenKind.Variable || k == TokenKind.SplattedVariable) { isName = true; loose = "$v"; }
                else if (k == TokenKind.StringLiteral || k == TokenKind.StringExpandable || k == TokenKind.HereStringLiteral || k == TokenKind.HereStringExpandable) loose = "s";
                else if (k == TokenKind.Number) loose = "n";
                else if (k == TokenKind.Parameter) { isName = true; loose = "-p"; }
                else if (k == TokenKind.Identifier || k == TokenKind.Generic) isName = true;
                s.Add(text, loose, isName, PsFlow.Contains(text), t.Extent.StartLineNumber, t.Extent.EndLineNumber);
                offsets.Add(t.Extent.StartOffset);
            }

            // Datenliterale ohne Kontrollfluss: der aeusserste Ausdruck wird im lockeren Strom ein Token.
            var literals = new List<Ast>(ast.FindAll(a => a is HashtableAst || a is ArrayExpressionAst, true));
            literals.Sort((a, b) => a.Extent.StartOffset.CompareTo(b.Extent.StartOffset));
            var loosePs = new List<Tok>();
            int next = 0;
            foreach (var lit in literals)
            {
                int from = offsets.BinarySearch(lit.Extent.StartOffset);
                if (from < 0) from = ~from;
                if (from < next) continue;
                int to = offsets.BinarySearch(lit.Extent.EndOffset);
                if (to < 0) to = ~to;
                if (to <= from) continue;
                bool flow = false;
                for (int i = from; i < to && !flow; i++) flow = s.Loose[i].Flow;
                if (flow) continue;
                for (int i = next; i < from; i++) loosePs.Add(s.Loose[i]);
                loosePs.Add(new Tok { Text = "lit", Line = s.Loose[from].Line, End = s.Loose[to - 1].End });
                next = to;
            }
            for (int i = next; i < s.Loose.Count; i++) loosePs.Add(s.Loose[i]);
            result.Add(Make(path, "ps", s, loosePs));
            LexEmbedded(path, ast, result);
        }

        // jsCode = <String> und Build-Pg <...> <Abfrage>, auch ueber eine Variable derselben Datei.
        static void LexEmbedded(string path, ScriptBlockAst ast, List<Segment> result)
        {
            var assigned = new Dictionary<string, List<Ast>>(StringComparer.OrdinalIgnoreCase);
            foreach (AssignmentStatementAst a in ast.FindAll(x => x is AssignmentStatementAst, true))
            {
                var v = a.Left as VariableExpressionAst;
                var value = Unwrap(a.Right);
                if (v == null || value == null) continue;
                List<Ast> list;
                if (!assigned.TryGetValue(v.VariablePath.UserPath, out list)) assigned[v.VariablePath.UserPath] = list = new List<Ast>();
                list.Add(value);
            }
            var seen = new HashSet<int>();
            Func<Ast, List<Ast>> strings = node =>
            {
                var found = new List<Ast>();
                var v = node as VariableExpressionAst;
                List<Ast> list;
                if (v != null) { if (assigned.TryGetValue(v.VariablePath.UserPath, out list)) found.AddRange(list); }
                else if (node != null) found.Add(node);
                return found;
            };
            Action<Ast, string> add = (node, lang) =>
            {
                var text = node.Extent.Text;
                if (!(node is StringConstantExpressionAst || node is ExpandableStringExpressionAst) || !seen.Add(node.Extent.StartOffset)) return;
                int cut = text.StartsWith("@") ? 2 : 1;
                if (text.Length < 2 * cut) return;
                var body = text.Substring(cut, text.Length - 2 * cut);
                // Im einfach gequoteten Rohtext stehen Anfuehrungszeichen verdoppelt.
                var plain = node as StringConstantExpressionAst;
                if (plain != null && plain.StringConstantType == StringConstantType.SingleQuoted) body = plain.Value;
                int line = node.Extent.StartLineNumber;
                if (lang == "sql")
                {
                    if (body.StartsWith("=")) body = body.Substring(1);
                    if (!Regex.IsMatch(body, @"^\s*(--[^\n]*\n\s*)*(SELECT|WITH|INSERT|UPDATE|DELETE)\b", RegexOptions.IgnoreCase)) return;
                }
                // Ein Ausschnitt, den der Zerleger nicht als Code lesen kann (n8n-Ausdruecke, Vorlagen), zaehlt als String.
                try { result.Add(lang == "sql" ? LexSql(path, body, line) : LexJs(path, body, line)); }
                catch (FormatException) { }
            };
            foreach (HashtableAst h in ast.FindAll(x => x is HashtableAst, true))
                foreach (var pair in h.KeyValuePairs)
                    if (string.Equals(pair.Item1.Extent.Text.Trim('\'', '"'), "jsCode", StringComparison.OrdinalIgnoreCase))
                        foreach (var n in strings(Unwrap(pair.Item2))) add(n, "js");
            foreach (CommandAst c in ast.FindAll(x => x is CommandAst, true))
                if (string.Equals(c.GetCommandName(), "Build-Pg", StringComparison.OrdinalIgnoreCase))
                    for (int i = 1; i < c.CommandElements.Count; i++)
                        foreach (var n in strings(c.CommandElements[i])) add(n, "sql");
        }

        static Ast Unwrap(StatementAst statement)
        {
            var pipeline = statement as PipelineAst;
            if (pipeline != null && pipeline.PipelineElements.Count == 1) statement = pipeline.PipelineElements[0] as StatementAst;
            var expression = statement as CommandExpressionAst;
            return expression == null ? null : expression.Expression;
        }

        // ---------------------------------------------------------------- SQL
        static readonly Regex SqlToken = new Regex(
            @"\G(?:(?<ws>\s+)|(?<com>--[^\n]*|/\*(?>/\*(?<d>)|\*/(?<-d>)|(?!/\*|\*/).)*(?(d)(?!))\*/)|(?<dq>\$(?:[A-Za-z_][A-Za-z0-9_]*)?\$)|(?<str>(?<![A-Za-z0-9_])[Ee]'(?:[^'\\]|\\.|'')*'|'(?:[^']|'')*')"
            + @"|(?<id>""[^""]*""|[A-Za-z_][A-Za-z0-9_]*)|(?<num>\d+(?:\.\d+)?)|(?<open>/\*|['""])|(?<op><>|<=|>=|!=|::|\|\||:=|->>|->|.))",
            RegexOptions.Singleline | RegexOptions.Compiled);

        static Segment LexSql(string path, string src, int line)
        {
            var s = new Stream();
            string bodyTag = null, previous = "";
            int pos = 0;
            bool lineStart = true;
            var pendingFor = -1;
            while (pos < src.Length)
            {
                // psql-Befehle (\i, \echo it's) sind eine Zeile, kein SQL.
                if (lineStart && src[pos] == '\\')
                {
                    int stop = src.IndexOf('\n', pos);
                    if (stop < 0) stop = src.Length;
                    s.Add(src.Substring(pos, stop - pos).ToLowerInvariant(), "s", false, false, line, line);
                    pos = stop;
                    continue;
                }
                var m = SqlToken.Match(src, pos);
                pos += m.Length;
                if (m.Groups["ws"].Success || m.Groups["com"].Success)
                {
                    int n = Count(m.Value, 0, m.Length);
                    line += n;
                    if (n > 0) lineStart = m.Value[m.Length - 1] == '\n';
                    continue;
                }
                lineStart = false;
                if (m.Groups["open"].Success) throw new FormatException("Zeile " + line + ": offener String oder Kommentar");
                var text = m.Value.ToLowerInvariant();
                int end = line + Count(m.Value, 0, m.Length);
                if (m.Groups["dq"].Success)
                {
                    // Nur nach AS oder DO ist $tag$ ein Funktionsrumpf, sonst ein String.
                    if (bodyTag == null && (previous == "as" || previous == "do")) bodyTag = m.Value;
                    else if (m.Value == bodyTag) bodyTag = null;
                    else if (bodyTag == null || m.Value != bodyTag)
                    {
                        int close = src.IndexOf(m.Value, pos, StringComparison.Ordinal);
                        if (close < 0) throw new FormatException("Zeile " + line + ": offenes " + m.Value);
                        var whole = src.Substring(pos - m.Length, close + m.Length - (pos - m.Length));
                        end = line + Count(whole, 0, whole.Length);
                        s.Add(whole, "s", false, false, line, end);
                        pos = close + m.Length;
                        line = end;
                        previous = "s";
                        continue;
                    }
                    s.Add(text, null, false, false, line, line);
                    previous = text;
                    continue;
                }
                bool isName = false; string loose = null;
                if (m.Groups["str"].Success) { loose = "s"; text = m.Value; }
                else if (m.Groups["num"].Success) loose = "n";
                else if (m.Groups["id"].Success) isName = !SqlKeywords.Contains(text);
                bool flow = SqlFlow.Contains(text);
                if (text == "if" && DdlObject.Contains(previous)) flow = false;      // DROP/CREATE ... IF [NOT] EXISTS
                if (pendingFor >= 0 && (text == "each" || text == "update" || text == "share" || text == "no" || text == "key"))
                {
                    var a = s.Exact[pendingFor]; a.Flow = false; s.Exact[pendingFor] = a;
                    var b = s.Loose[pendingFor]; b.Flow = false; s.Loose[pendingFor] = b;
                }
                pendingFor = text == "for" ? s.Exact.Count : -1;
                s.Add(text, loose, isName, flow, line, end);
                line = end;
                previous = text;
            }
            return Make(path, "sql", s, CollapseValues(s.Loose));
        }

        static List<Tok> CollapseValues(List<Tok> t)
        {
            var result = new List<Tok>();
            int i = 0;
            while (i < t.Count)
            {
                result.Add(t[i]);
                if (t[i].Text != "values" || i + 1 >= t.Count || t[i + 1].Text != "(") { i++; continue; }
                int j = i + 1;
                while (j < t.Count && t[j].Text == "(")
                {
                    int depth = 0;
                    while (j < t.Count)
                    {
                        if (t[j].Text == "(") depth++;
                        else if (t[j].Text == ")") depth--;
                        j++;
                        if (depth == 0) break;
                    }
                    if (j + 1 < t.Count && t[j].Text == "," && t[j + 1].Text == "(") j++;
                }
                bool flow = false;
                for (int x = i + 1; x < j && !flow; x++) flow = t[x].Flow;
                if (!flow) { result.Add(new Tok { Text = "lit", Line = t[i + 1].Line, End = t[j - 1].End }); i = j; }
                else i++;
            }
            return result;
        }

        // ---------------------------------------------------------------- bash
        static readonly Regex HereDoc = new Regex(@"\G<<(-?)[ \t]*\\?(['""]?)([A-Za-z_][A-Za-z0-9_]*)\2", RegexOptions.Compiled);

        // Ueberliest die Ruempfe ab Zeilenanfang i und leert die Warteschlange.
        static int SkipHereDocs(string src, int i, Queue<Tuple<string, bool>> waiting, ref int line)
        {
            while (waiting.Count > 0)
            {
                var h = waiting.Dequeue();
                int first = line;
                while (true)
                {
                    if (i >= src.Length) throw new FormatException("Zeile " + first + ": offenes Here-Doc " + h.Item1);
                    int stop = src.IndexOf('\n', i);
                    if (stop < 0) stop = src.Length;
                    var row = src.Substring(i, stop - i);
                    i = Math.Min(stop + 1, src.Length);
                    if (stop < src.Length) line++;
                    if ((h.Item2 ? row.TrimStart('\t') : row) == h.Item1) break;
                }
            }
            return i;
        }

        static Segment LexSh(string path, string src)
        {
            var s = new Stream();
            int i = 0, line = 1;
            var heredocs = new Queue<Tuple<string, bool>>();
            int arithmetic = 0;     // Klammertiefe innerhalb von (( )); dort ist << eine Verschiebung
            while (i < src.Length)
            {
                char c = src[i];
                if (c == '\n')
                {
                    line++; i++;
                    while (heredocs.Count > 0)
                    {
                        int start = i, first = line;
                        var one = new Queue<Tuple<string, bool>>();
                        one.Enqueue(heredocs.Dequeue());
                        i = SkipHereDocs(src, i, one, ref line);
                        s.Add(src.Substring(start, i - start), "s", false, false, first, line);
                    }
                    continue;
                }
                if (c == ' ' || c == '\t' || c == '\r' || c == ';') { i++; continue; }
                if (c == '\\' && i + 1 < src.Length && src[i + 1] == '\n') { i++; continue; }
                if (c == '#' && (i == 0 || " \t\n;(".IndexOf(src[i - 1]) >= 0))
                {
                    while (i < src.Length && src[i] != '\n') i++;
                    continue;
                }
                int from = i, startLine = line;
                string loose = null; bool isName = false;
                if (c == '\'' || c == '"' || (c == '$' && i + 1 < src.Length && src[i + 1] == '\''))
                {
                    if (c == '"') i = SkipDouble(src, i);
                    else i = SkipSingle(src, c == '$' ? i + 1 : i, c == '$');
                    loose = "s";
                }
                else if (c == '$' && i + 1 < src.Length && src[i + 1] == '{') { i = SkipNested(src, i + 1, '{', '}'); isName = true; loose = "$v"; }
                else if (c == '$' && i + 1 < src.Length && (char.IsLetterOrDigit(src[i + 1]) || "_@*#?!$-".IndexOf(src[i + 1]) >= 0))
                {
                    i += 2;
                    if (char.IsLetter(src[i - 1]) || src[i - 1] == '_') while (i < src.Length && (char.IsLetterOrDigit(src[i]) || src[i] == '_')) i++;
                    isName = true; loose = "$v";
                }
                else if (char.IsLetterOrDigit(c) || "_./=+:@%,-".IndexOf(c) >= 0)
                {
                    while (i < src.Length && (char.IsLetterOrDigit(src[i]) || "_./=+:@%,-".IndexOf(src[i]) >= 0)) i++;
                    var word = src.Substring(from, i - from);
                    int ignored;
                    if (ShKeywords.Contains(word) || word.StartsWith("-")) { }
                    else if (int.TryParse(word, out ignored)) loose = "n";
                    else { isName = true; loose = word.EndsWith("=") ? "id=" : "id"; }
                }
                else if (arithmetic == 0 && c == '<' && i + 1 < src.Length && src[i + 1] == '<' && !(i + 2 < src.Length && src[i + 2] == '<') && !(i > 0 && src[i - 1] == '<'))
                {
                    var m = HereDoc.Match(src, i);
                    if (m.Success) { heredocs.Enqueue(Tuple.Create(m.Groups[3].Value, m.Groups[1].Value == "-")); i += m.Length; }
                    else i += 2;
                }
                else
                {
                    var two = i + 1 < src.Length ? src.Substring(i, 2) : "";
                    if (c == '(' && (arithmetic > 0 || two == "((")) arithmetic++;
                    else if (c == ')' && arithmetic > 0) arithmetic--;
                    i += (two == "&&" || two == "||" || two == ";;" || two == ">>" || two == "<<") ? 2 : 1;
                    if (c == '\\') i = Math.Min(i + 1, src.Length);
                }
                var text = src.Substring(from, i - from);
                line += Count(text, 0, text.Length);
                s.Add(text, loose, isName, ShFlow.Contains(text), startLine, line);
            }
            if (heredocs.Count > 0) throw new FormatException("Here-Doc ohne Rumpf");
            return Make(path, "sh", s);
        }

        static int SkipSingle(string s, int quote, bool escapes)
        {
            for (int i = quote + 1; i < s.Length; i++)
            {
                if (escapes && s[i] == '\\') { i++; continue; }
                if (s[i] == '\'') return i + 1;
            }
            throw new FormatException("offener String in '...'");
        }

        // "..." mit $( ... ), ${ ... } und ` ... `, in denen wieder Anfuehrungszeichen stehen duerfen.
        static int SkipDouble(string s, int quote)
        {
            for (int i = quote + 1; i < s.Length; i++)
            {
                if (s[i] == '\\') { i++; continue; }
                if (s[i] == '"') return i + 1;
                if (s[i] == '$' && i + 1 < s.Length && s[i + 1] == '(') i = SkipNested(s, i + 1, '(', ')') - 1;
                else if (s[i] == '$' && i + 1 < s.Length && s[i + 1] == '{') i = SkipNested(s, i + 1, '{', '}') - 1;
            }
            throw new FormatException("offener String in \"...\"");
        }

        static int SkipNested(string s, int open, char o, char c)
        {
            int depth = 0;
            bool commands = o == '(' && !(open + 1 < s.Length && s[open + 1] == '(');
            var heredocs = new Queue<Tuple<string, bool>>();
            for (int i = open; i < s.Length; i++)
            {
                if (s[i] == '\\') { i++; continue; }
                if (commands && s[i] == '<' && s[i - 1] != '<')
                {
                    var m = HereDoc.Match(s, i);
                    if (m.Success) { heredocs.Enqueue(Tuple.Create(m.Groups[3].Value, m.Groups[1].Value == "-")); i += m.Length - 1; continue; }
                }
                if (s[i] == '\n' && heredocs.Count > 0) { int line = 0; i = SkipHereDocs(s, i + 1, heredocs, ref line) - 1; continue; }
                if (s[i] == '\'' && o == '(') { i = SkipSingle(s, i, false) - 1; continue; }
                if (s[i] == '"') { i = SkipDouble(s, i) - 1; continue; }
                if (s[i] == '#' && o == '(' && " \t\n".IndexOf(s[i - 1]) >= 0) { while (i + 1 < s.Length && s[i + 1] != '\n') i++; continue; }
                if (s[i] == o) depth++;
                else if (s[i] == c && --depth == 0) return i + 1;
            }
            throw new FormatException("offene Klammer " + o);
        }

        // ---------------------------------------------------------------- JavaScript
        static readonly Regex JsToken = new Regex(
            @"\G(?:(?<ws>[\s;]+)|(?<com>//[^\n]*|/\*.*?\*/)|(?<str>'(?:\\.|[^'\\\n])*'|""(?:\\.|[^""\\\n])*"")"
            + @"|(?<id>[A-Za-z_$À-ɏ][A-Za-z0-9_$À-ɏ]*)|(?<num>\d[\d_]*(?:\.\d+)?)|(?<open>/\*|['""])|(?<op>===|!==|=>|==|!=|<=|>=|&&|\|\||\?\?|\?\.|\+\+|--|.))",
            RegexOptions.Singleline | RegexOptions.Compiled);
        static readonly Regex JsRegexLiteral = new Regex(@"\G/(?![/*])(?:[^/\\\[\n]|\\.|\[(?:[^\]\\\n]|\\.)*\])+/[a-z]*", RegexOptions.Compiled);

        // Steht nach previous ein / fuer einen regulaeren Ausdruck (statt Teilen)?
        static bool RegexAllowed(string previous)
        {
            if (previous == "++" || previous == "--") return false;
            return previous == "" || previous == "return" || previous == "typeof" || "(,=:[!&|?{}+-*%<>~^".IndexOf(previous[previous.Length - 1]) >= 0;
        }

        static Segment LexJs(string path, string src, int line)
        {
            var s = new Stream();
            int pos = 0;
            string previous = "";
            while (pos < src.Length)
            {
                if (src[pos] == '`')
                {
                    int close = SkipTemplate(src, pos);
                    var whole = src.Substring(pos, close - pos);
                    int last = line + Count(whole, 0, whole.Length);
                    s.Add(whole, "s", false, false, line, last);
                    line = last; pos = close; previous = "s";
                    continue;
                }
                if (src[pos] == '/' && RegexAllowed(previous))
                {
                    var r = JsRegexLiteral.Match(src, pos);
                    if (r.Success) { s.Add(r.Value, "s", false, false, line, line); pos += r.Length; previous = "s"; continue; }
                }
                var m = JsToken.Match(src, pos);
                pos += m.Length;
                int n = Count(m.Value, 0, m.Length);
                if (m.Groups["ws"].Success || m.Groups["com"].Success) { line += n; continue; }
                if (m.Groups["open"].Success) throw new FormatException("Zeile " + line + ": offener String oder Kommentar");
                var text = m.Value;
                string loose = null; bool isName = false;
                if (m.Groups["str"].Success) loose = "s";
                else if (m.Groups["num"].Success) loose = "n";
                else if (m.Groups["id"].Success) isName = !JsKeywords.Contains(text);
                bool flow = JsFlow.Contains(text) || (previous == "." && JsMemberFlow.Contains(text));
                s.Add(text, loose, isName, flow, line, line + n);
                line += n;
                previous = text;
            }
            return Make(path, "js", s);
        }

        static int SkipTemplate(string s, int tick)
        {
            for (int i = tick + 1; i < s.Length; i++)
            {
                if (s[i] == '\\') { i++; continue; }
                if (s[i] == '`') return i + 1;
                if (s[i] == '$' && i + 1 < s.Length && s[i + 1] == '{')
                {
                    int depth = 0;
                    string previous = "";
                    for (i = i + 1; i < s.Length; i++)
                    {
                        if (s[i] == '`') { i = SkipTemplate(s, i) - 1; previous = "s"; continue; }
                        if (s[i] == '/' && RegexAllowed(previous))
                        {
                            var r = JsRegexLiteral.Match(s, i);
                            if (r.Success) { i += r.Length - 1; previous = "s"; continue; }
                        }
                        var m = JsToken.Match(s, i);
                        i += m.Length - 1;
                        if (m.Groups["ws"].Success || m.Groups["com"].Success) continue;
                        if (m.Groups["open"].Success) throw new FormatException("offenes Template-Literal");
                        previous = m.Value;
                        if (m.Value == "{") depth++;
                        else if (m.Value == "}" && --depth == 0) break;
                    }
                }
            }
            throw new FormatException("offenes Template-Literal");
        }

        // ---------------------------------------------------------------- Rust
        static readonly Regex RsToken = new Regex(
            @"\G(?:(?<ws>[\s;]+)|(?<com>//[^\n]*|/\*.*?\*/)|(?<str>b?r(?<h>\#*)"".*?""\k<h>|b?""(?:\\.|[^""\\])*""|b?'(?:\\(?:u\{[0-9a-fA-F]+\}|x[0-9a-fA-F]{2}|.)|[\uD800-\uDBFF][\uDC00-\uDFFF]|[^'\\\n])')"
            + @"|(?<life>'[A-Za-z_][A-Za-z0-9_]*)|(?<id>[A-Za-z_][A-Za-z0-9_]*!?)|(?<num>\d[\d_]*(?:\.\d+)?)|(?<open>/\*|['""])|(?<op>::|=>|->|==|!=|<=|>=|&&|\|\||.))",
            RegexOptions.Singleline | RegexOptions.Compiled);

        static Segment LexRs(string path, string src)
        {
            var s = new Stream();
            int pos = 0, line = 1;
            while (pos < src.Length)
            {
                var m = RsToken.Match(src, pos);
                pos += m.Length;
                int n = Count(m.Value, 0, m.Length);
                if (m.Groups["ws"].Success || m.Groups["com"].Success) { line += n; continue; }
                if (m.Groups["open"].Success) throw new FormatException("Zeile " + line + ": offener String oder Kommentar");
                var text = m.Value;
                string loose = null; bool isName = false;
                if (m.Groups["str"].Success) loose = "s";
                else if (m.Groups["num"].Success) loose = "n";
                else if (m.Groups["id"].Success) { isName = !RsKeywords.Contains(text); if (isName && text.EndsWith("!")) loose = "id!"; }
                s.Add(text, loose, isName, RsFlow.Contains(text), line, line + n);
                line += n;
            }
            return Make(path, "rs", s);
        }
    }
}
'@
