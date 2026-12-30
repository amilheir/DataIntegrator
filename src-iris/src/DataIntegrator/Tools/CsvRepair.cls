/// Repairs a CSV before it is loaded, for both the bulk-file path and the CSV
/// foreign-server path. Real-world exports break the loaders in ways no
/// setting can fix:
///
///   - not UTF-8 (Windows-1252 / Latin-1 exports from Excel and government
///     portals), so every accented character is garbage or a decode error;
///   - a separator other than "," that the loaders are never told about;
///   - a raw line break inside a value, splitting one record over two lines;
///   - a stray separator inside free text, giving a row too many fields.
///
/// The original file is never touched. The repaired copy is written next to it
/// as <name>.clean.csv (UTF-8, comma, RFC4180 quoting, one record per line) and
/// then put through BulkLoad:NormalizeCsv() for the header/timestamp fixes.
/// Every row the repair had to GUESS at is flagged in the report, so a person
/// can check it.
Class DataIntegrator.Tools.CsvRepair Extends %RegisteredObject
{

Parameter DROPZONE = "/opt/irisbuild/dropzone";

/// Suffix of a prepared copy. File listings and the arrival loader skip these,
/// or every prepared copy would be offered - and loaded - a second time.
Parameter SUFFIX = ".clean.csv";

/// Is this a file this class (or the older NormalizeCsv naming) produced?
ClassMethod IsDerived(fileName As %String) As %Boolean
{
    Set lc = $ZConvert(fileName, "L")
    Return ($Extract(lc, * - 9, *) = ".clean.csv") || ($Extract(lc, * - 9, *) = "_clean.csv")
}

/// "data.csv" -> "data"; "data.clean.csv" -> "data".
ClassMethod BaseName(fileName As %String) As %String [ Internal ]
{
    Set base = fileName
    If $Length(base, ".") > 1 {
        Set base = $Piece(base, ".", 1, $Length(base, ".") - 1)
    }
    For sfx = ".clean", "_clean" {
        If $ZConvert($Extract(base, * - 5, *), "L") = sfx {
            Set base = $Extract(base, 1, * - 6)
        }
    }
    Return base
}

/// Make <directory>/<fileName> loadable. Returns "" or "ERROR: ...".
///
/// outName is the file to load from: <name>.clean.csv when anything had to
/// change, "" when the original is already loadable as it is. report holds what
/// was found and fixed, including .flags - the rows that were guessed at.
ClassMethod Prepare(fileName As %String, directory As %String = "", Output outName As %String, Output report As %DynamicObject) As %String
{
    Set outName = "", report = {}
    Try {
        If (fileName = "") || (fileName [ "/") || (fileName [ "\") || (fileName [ "..") {
            Return "ERROR: fileName must be a bare file name"
        }
        Set dir = $ZStrip(directory, "<>W")
        Set:dir="" dir = ..#DROPZONE
        // already a prepared copy: preparing it again would only rename it
        If ..IsDerived(fileName) {
            Return ""
        }
        Set src = dir _ "/" _ fileName
        If '##class(%File).Exists(src) {
            Return "ERROR: file not found: " _ fileName
        }
        Set base = ..BaseName(fileName)
        Set cleanName = base _ ..#SUFFIX
        // not *.csv, so no file listing or arrival scan can see it mid-write
        Set tmpName = base _ ".repair.tmp"
        Set json = ..PyRepair(src, dir _ "/" _ tmpName)
        If $Extract(json, 1, 5) = "ERROR" {
            Return json
        }
        Set report = ##class(%DynamicObject).%FromJSON(json)
        Set nName = "", nNote = "", err = ""
        If report.changed && report.normalized {
            // the rewrite already applied NormalizeCsv's fixes: skip its three
            // more passes over the file (about 15s of a 60MB file)
            Set nNote = report.normalizeNote
        } Else {
            Set input = $Select(report.changed: tmpName, 1: fileName)
            Set err = ##class(DataIntegrator.Tools.BulkLoad).NormalizeCsv(input, ",", .nName, .nNote, dir, cleanName)
        }
        If $Extract(err, 1, 5) = "ERROR" {
            Do ##class(%File).Delete(dir _ "/" _ tmpName)
            Return err
        }
        If nName '= "" {
            Set outName = nName
        } ElseIf report.changed {
            Do ##class(%File).Delete(dir _ "/" _ cleanName)
            If '##class(%File).Rename(dir _ "/" _ tmpName, dir _ "/" _ cleanName) {
                Return "ERROR: could not write " _ cleanName
            }
            Set outName = cleanName
        }
        Do ##class(%File).Delete(dir _ "/" _ tmpName)
        Set report.file = fileName
        Set report.cleanFile = outName
        Set report.normalize = $Replace(nNote, tmpName, fileName)
        Set report.note = ..Summary(report)
        Return ""
    } Catch ex {
        Set outName = ""
        Return "ERROR: " _ ex.DisplayString()
    }
}

/// One line for the wizard: what changed, and how many rows need a look.
ClassMethod Summary(report As %DynamicObject) As %String [ Internal ]
{
    If report.cleanFile = "" {
        Return ""
    }
    Set parts = ""
    If report.encoding '= "utf-8" {
        Set parts = parts _ $ListBuild(report.encoding _ " converted to UTF-8")
    }
    If report.separator '= "," {
        Set parts = parts _ $ListBuild("separator '" _ $Select(report.separator = $Char(9): "\t", 1: report.separator) _ "' converted to ','")
    }
    If report.joined > 0 {
        Set parts = parts _ $ListBuild(report.joined _ " record(s) split by a line break re-joined")
    }
    If report.repaired > 0 {
        Set parts = parts _ $ListBuild(report.repaired _ " row(s) with a stray separator repaired")
    }
    If report.padded > 0 {
        Set parts = parts _ $ListBuild(report.padded _ " short row(s) padded")
    }
    Set note = "repaired " _ report.file _ " -> " _ report.cleanFile
    If parts '= "" {
        Set note = note _ ": " _ $ListToString(parts, "; ")
    }
    If report.normalize '= "" {
        Set note = note _ $Select(parts = "": ": ", 1: "; ") _ report.normalize
    }
    Set flagged = report.repaired + report.padded + report.joined
    If flagged > 0 {
        Set note = note _ ". " _ flagged _ " row(s) flagged for review"
    }
    Return note
}

/// Re-prepare a mounted foreign table's file when the original has changed
/// since it was last prepared. A foreign table reads its file in place, so
/// without this a re-run would keep reading the old prepared copy.
ClassMethod Refresh(localName As %String) As %String
{
    Try {
        Set entry = $Get(^DataIntegrator.CsvRepair("ft", $ZConvert(localName, "U")))
        If entry = "" {
            Return ""
        }
        Set $ListBuild(dir, raw, clean) = entry
        Set rawPath = dir _ "/" _ raw, cleanPath = dir _ "/" _ clean
        If '##class(%File).Exists(rawPath) {
            Return ""
        }
        If ##class(%File).Exists(cleanPath) && (..MTime(rawPath) <= ..MTime(cleanPath)) {
            Return ""
        }
        Set err = ..Prepare(raw, dir, .out, .rep)
        If err '= "" {
            Return err
        }
        // the original is clean now, but the table still points at the copy
        If out = "" {
            Do ##class(%File).CopyFile(rawPath, cleanPath)
        }
        Return ""
    } Catch ex {
        Return "ERROR: " _ ex.DisplayString()
    }
}

/// Remember which original a mounted table's prepared copy came from (Refresh).
ClassMethod Remember(localName As %String, directory As %String, rawName As %String, cleanName As %String)
{
    Set dir = $ZStrip(directory, "<>W")
    Set:dir="" dir = ..#DROPZONE
    Set ^DataIntegrator.CsvRepair("ft", $ZConvert(localName, "U")) = $ListBuild(dir, rawName, cleanName)
}

ClassMethod MTime(path As %String) As %Integer [ Internal ]
{
    Set h = ##class(%File).GetFileDateModified(path, 1)
    Return (+h * 86400) + $Piece(h, ",", 2)
}

/// The repair itself. Streams the file twice (profile, then write) so memory
/// does not grow with file size. Returns the report as JSON; writes dst only
/// when something had to change.
ClassMethod PyRepair(src As %String, dst As %String) As %String [ Internal, Language = python ]
{
    import json, re, csv
    import iris

    SEPS = [',', ';', '|', '\t']
    NUM = re.compile(r'^-?\d+(?:[.,]\d+)?$')
    SLASHDATE = re.compile(r'^(\d\d)/(\d\d)/\d{4}$')
    DAYFIRSTROWS = 5000
    MAXFLAGS = 1000
    PROFILE_ROWS = 50000

    def detect_encoding(path):
        for enc in ('utf-8-sig', 'cp1252'):
            try:
                with open(path, encoding=enc, errors='strict', newline='') as f:
                    while f.read(1 << 20):
                        pass
                return enc
            except UnicodeDecodeError:
                pass
        return 'latin-1'

    def split(line, sep):
        # RFC4180, leniently: a quote only opens a value at its start and only
        # closes before a separator or the end of the line. A quote that never
        # closes is literal text - one stray quote must not swallow the file.
        out, i, n = [], 0, len(line)
        while True:
            if i < n and line[i] == '"':
                j, buf, closed = i + 1, [], False
                while j < n:
                    c = line[j]
                    if c == '"':
                        if j + 1 < n and line[j + 1] == '"':
                            buf.append('"')
                            j += 2
                            continue
                        if j + 1 == n or line[j + 1] == sep:
                            closed = True
                            j += 1
                            break
                    buf.append(c)
                    j += 1
                if closed:
                    out.append(''.join(buf))
                    if j >= n:
                        return out
                    i = j + 1
                    continue
            k = line.find(sep, i)
            if k == -1:
                out.append(line[i:])
                return out
            out.append(line[i:k])
            i = k + 1

    def physical(f):
        for no, line in enumerate(f, 1):
            line = line.rstrip('\r\n')
            if line.strip():
                yield no, line

    def records(path, enc, sep, n):
        # A record with too few fields is continued on the next line - but only
        # while the two together still fit; a full-width next line is a record
        # of its own, and the short one is padded instead.
        with open(path, encoding=enc, newline='') as f:
            # a row that is empty once its quotes come off ("" or ,,,) is
            # dropped, not mistaken for the first half of a broken record
            it = ((no, l) for no, l in physical(f) if any(v.strip() for v in split(l, sep)))
            next(it, None)
            pending = next(it, None)
            while pending is not None:
                no, text = pending
                fields = split(text, sep)
                joined = 0
                pending = next(it, None)
                while len(fields) < n and pending is not None:
                    nxt = split(pending[1], sep)
                    if len(fields) + len(nxt) - 1 > n:
                        break
                    text = text + ' ' + pending[1]
                    fields = split(text, sep)
                    joined += 1
                    pending = next(it, None)
                yield no, fields, joined

    try:
        enc = detect_encoding(src)
        with open(src, encoding=enc, newline='') as f:
            header_line = next((l for _, l in physical(f)), None)
        if header_line is None:
            return 'ERROR: file is empty'
        sep, best = ',', 0
        for d in SEPS:
            c = len(split(header_line, d)) - 1
            if c > best:
                sep, best = d, c
        header = split(header_line, sep)
        n = len(header)

        # pass 1: what a value in each column looks like, from the rows that
        # are already the right shape
        prof = [{'nonempty': 0, 'numeric': 0, 'maxlen': 0, 'total': 0} for _ in range(n)]
        seen = 0
        damaged = 0
        total = 0
        trailing = 0
        first = None
        dayfirst = None
        for no, fields, joined in records(src, enc, sep, n):
            total += 1
            if first is None:
                first = fields
            # BulkLoad:DayFirst(), the same rule: the first nn/nn/yyyy value
            # with a part above 12 decides the order
            if dayfirst is None and total <= DAYFIRSTROWS:
                for v in fields:
                    m = SLASHDATE.match(v.strip()[:10])
                    if m:
                        if int(m.group(1)) > 12:
                            dayfirst = True
                            break
                        if int(m.group(2)) > 12:
                            dayfirst = False
                            break
            if len(fields) == n + 1 and not fields[-1].strip():
                trailing += 1
            if len(fields) != n or joined:
                damaged += 1
                continue
            if seen >= PROFILE_ROWS:
                continue
            seen += 1
            for j, v in enumerate(fields):
                v = v.strip()
                if v:
                    p = prof[j]
                    p['nonempty'] += 1
                    p['total'] += len(v)
                    p['maxlen'] = max(p['maxlen'], len(v))
                    if NUM.match(v):
                        p['numeric'] += 1

        # Every row ending in a separator is the file's style, not damage. It
        # must be a file-wide pattern: per row, dropping an empty last field
        # would hide a stray separator and shift every column after it.
        trim_trailing = total > 0 and trailing * 2 > total

        def fits(j, v):
            p = prof[j]
            v = v.strip()
            if seen == 0:
                return True
            if p['nonempty'] == 0:
                return v == ''
            if v == '':
                return True
            if p['numeric'] >= 0.98 * p['nonempty'] and not NUM.match(v):
                return False
            return len(v) <= max(2 * p['maxlen'], p['maxlen'] + 20)

        def avglen(j):
            p = prof[j]
            return p['total'] / p['nonempty'] if p['nonempty'] else 0

        def repair_wide(f):
            # A separator inside free text splits one value into two non-empty
            # halves. Try every such merge; keep the one after which the most
            # values look like their column (left of the merge by position,
            # right of it by position from the end).
            while len(f) > n:
                cands = [i for i in range(len(f) - 1) if f[i].strip() and f[i + 1].strip()]
                cands = cands or list(range(len(f) - 1))
                best = None
                for i in cands:
                    m = f[:i] + [f[i] + sep + f[i + 1]] + f[i + 2:]
                    score = 0
                    for k, v in enumerate(m):
                        col = k if k <= i else n - (len(m) - k)
                        if 0 <= col < n and (k <= i or col > i) and fits(col, v):
                            score += 1
                    key = (score, avglen(min(i, n - 1)))
                    if best is None or key > best[0]:
                        best = (key, m)
                f = best[1]
            return f

        changed = enc != 'utf-8-sig' or sep != ',' or damaged > 0

        # NormalizeCsv's fixes, applied in this same pass when the file is being
        # rewritten anyway - its own three scans cost more than the repair.
        # The ObjectScript rules are called, not copied, so the two agree.
        profiling = iris.cls('DataIntegrator.Tools.CsvProfiling')
        bulk = iris.cls('DataIntegrator.Tools.BulkLoad')
        names, seen_names, renamed = [], set(), 0
        for c, h in enumerate(header, 1):
            orig = h.strip()
            nm = str(profiling.SafeColumnName(orig, c))
            if nm.upper() in seen_names:
                nm = '%s_%d' % (nm, c)
            seen_names.add(nm.upper())
            renamed += nm != orig
            names.append(nm)
        if dayfirst is None:
            try:
                dayfirst = iris.cls('%SYS.NLS.Format')._New('current').DateFormat != 1
            except Exception:
                dayfirst = True
        df = 1 if dayfirst else 0
        tsfix = bool(first) and any(str(bulk.NormalizeTimestamp(v.strip(), df)) != v.strip() for v in first)
        normalize_note = []
        if renamed:
            normalize_note.append('%d column name(s) made SQL-safe' % renamed)
        if tsfix:
            normalize_note.append('timestamps rewritten as YYYY-MM-DD HH:MM:SS' + ('' if dayfirst else ' (slash dates read as month first)'))
        rep = {'encoding': 'utf-8' if enc == 'utf-8-sig' else enc, 'separator': sep,
               'columns': n, 'rows': 0, 'joined': 0, 'repaired': 0, 'padded': 0,
               'trimmed': 0, 'changed': changed, 'flags': [], 'flagsTruncated': False,
               # a one-column file may be whole-line quoting, which only
               # NormalizeCsv knows how to unwrap
               'normalized': n > 1, 'normalizeNote': '; '.join(normalize_note)}

        def flag(no, fields, issue):
            if len(rep['flags']) < MAXFLAGS:
                rep['flags'].append({'line': no, 'key': (fields[0] if fields else '')[:60], 'issue': issue})
            else:
                rep['flagsTruncated'] = True

        out = open(dst, 'w', encoding='utf-8', newline='') if changed else None
        try:
            w = csv.writer(out, lineterminator='\n') if out else None
            if w:
                w.writerow(names if n > 1 else header)
            for no, fields, joined in records(src, enc, sep, n):
                rep['rows'] += 1
                issues = []
                if joined:
                    rep['joined'] += 1
                    issues.append('line break inside a value: %d lines joined' % (joined + 1))
                if trim_trailing and len(fields) > n and not fields[-1].strip():
                    fields.pop()
                    rep['trimmed'] += 1
                if len(fields) > n:
                    extra = len(fields) - n
                    fields = repair_wide(fields)
                    rep['repaired'] += 1
                    issues.append('stray separator inside text: %d extra field(s) merged' % extra)
                elif len(fields) < n:
                    rep['padded'] += 1
                    issues.append('short row: %d empty field(s) added' % (n - len(fields)))
                    fields = fields + [''] * (n - len(fields))
                if issues:
                    flag(no, fields, '; '.join(issues))
                if w:
                    if n > 1:
                        fields = [v.strip() for v in fields]
                        if tsfix:
                            fields = [str(bulk.NormalizeTimestamp(v, df)) for v in fields]
                    w.writerow(fields)
        finally:
            if out:
                out.close()
        return json.dumps(rep)
    except Exception as e:
        return 'ERROR: ' + str(e)
}

}
