Include %occStatus

/// Knowledge Graph ingestion: target table -> chunks -> vectors -> LINK-KG graph
/// (mds/knowledge-graph-tab-plan.md §5).
///
/// Runs in batches and is re-entrant: every batch advances Corpus.lastRowId and
/// commits, so a cancel, a crash or a webgateway timeout costs one batch, never
/// the run. That is also the incremental-refresh mechanism (§6.2).
Class DataIntegrator.KG.Ingest Extends %RegisteredObject
{

/// A VARCHAR has to be at least this wide to be a candidate for prose.
///
/// Only a cheap PRE-filter, and deliberately generous. Declared width is a weak
/// signal both ways: a layer table types every text column at the IRIS maximum
/// however short its values, while a bulk-ingested file is typed from its actual
/// content - which made a column of real 178-character feedback fail a 200
/// threshold and vanish from the picker. The honest measurement of "is this
/// prose?" is the average length Profile() reports once a column is chosen.
Parameter MINTEXTWIDTH = 60;

/// Rows read per batch. Also the embedding batch size - measured fastest per
/// row at 32 (31 ms/row vs 247 ms unbatched and 39 ms at 128).
Parameter BATCHROWS = 32;

/// Rows per batch when graph extraction is on, which is a different problem
/// entirely. One /run call is one HTTP request, and the Web Gateway gives up on
/// it after 300 s (Server_Response_Timeout). Embedding 32 rows takes about a
/// second; extracting them calls the model once per CHUNK, measured anywhere
/// between 9 s and 40 s depending on the text. At 32 chunks that is 5 to 21
/// minutes in one request - whether it fits under the ceiling is luck, and when
/// it loses the gateway returns 504, the process is interrupted mid-parse and
/// the extraction is thrown away.
///
/// 4 rows keeps the worst measured case (~40 s/chunk) at ~160 s, inside the
/// ceiling with room to spare. Batches are cheap to add: each one commits.
Parameter EXTRACTBATCHROWS = 4;

/// How long one RunBatch call keeps going, in seconds. Within a call each batch
/// is embedded while the previous one is being stored; a call that did a single
/// batch would leave the GPU idle for every store and every browser round-trip.
/// Far below the Web Gateway's ceiling, and progress is polled separately.
Parameter BUDGETSECS = 20;

/// Default characters per chunk. High on purpose: a product description or a
/// feedback comment is one chunk, and the splitter only earns its keep on logs
/// and long-form text.
Parameter CHUNKCHARS = 4000;

/// Text shorter than this is skipped, not embedded. A vector for "n/a" is noise
/// that surfaces in every search.
Parameter MINCHARS = 20;

/// Schemas holding text worth embedding: the outputs of an ETL, and the
/// sources ingested by a bulk load. Mounted FOREIGN tables are deliberately
/// excluded - they have no %ID, which is the cursor the batch loop pages on.
ClassMethod Schemas() As %List [ Internal ]
{
    Return $ListBuild("ETLW_TARGET", "DATAINTEGRATOR")
}

/// Split a table reference into schema and name, defaulting to ETLW_TARGET for
/// a bare name so older callers keep working.
ClassMethod SplitTable(name As %String, Output schema As %String, Output bare As %String) As %Boolean [ Internal ]
{
    If name [ "." {
        Set schema = $ZConvert($Piece(name, ".", 1), "U")
        Set bare = $Piece(name, ".", 2, *)
    } Else {
        Set schema = "ETLW_TARGET"
        Set bare = name
    }
    If '$ListFind(..Schemas(), schema) {
        Return 0
    }
    Return ##class(DataIntegrator.Tools.Util).ValidIdent(bare)
}

// ------------------------------------------------------------- discovery

/// ETLW_TARGET tables with at least one column wide enough to hold prose.
ClassMethod ListCandidates() As %DynamicArray
{
    Set out = []
    Try {
        Set stmt = ##class(%SQL.Statement).%New()
        // A mounted foreign table has no %ID to page on, so only base tables
        // qualify - which is exactly the bulk-ingested ext_* ones.
        Set sc = stmt.%Prepare("SELECT c.TABLE_SCHEMA, c.TABLE_NAME, c.COLUMN_NAME, c.DATA_TYPE, " _
            "c.CHARACTER_MAXIMUM_LENGTH FROM INFORMATION_SCHEMA.COLUMNS c " _
            "WHERE c.TABLE_SCHEMA IN ('ETLW_TARGET','DATAINTEGRATOR') " _
            "AND c.TABLE_NAME NOT IN (SELECT f.TABLE_NAME FROM INFORMATION_SCHEMA.FOREIGN_TABLES f " _
            "WHERE f.TABLE_SCHEMA = c.TABLE_SCHEMA) " _
            "ORDER BY c.TABLE_SCHEMA, c.TABLE_NAME, c.ORDINAL_POSITION")
        If $$$ISERR(sc) {
            Return out
        }
        Set rs = stmt.%Execute()
        Kill tables
        While rs.%Next() {
            Set table = rs.%GetData(1) _ "." _ rs.%GetData(2), col = rs.%GetData(3)
            Set type = $ZConvert(rs.%GetData(4), "L"), width = +rs.%GetData(5)
            Set tables(table, "all", col) = type
            If (type [ "char") && (width >= ..#MINTEXTWIDTH) {
                Set tables(table, "text", col) = width
            }
        }
        Set table = ""
        For {
            Set table = $Order(tables(table))
            If table = "" {
                Quit
            }
            If '$Data(tables(table, "text")) {
                Continue
            }
            Set textCols = [], labelCols = []
            Set c = ""
            For {
                Set c = $Order(tables(table, "text", c))
                If c = "" {
                    Quit
                }
                Do textCols.%Push({"name": (c), "width": (tables(table, "text", c))})
            }
            Set c = ""
            For {
                Set c = $Order(tables(table, "all", c))
                If c = "" {
                    Quit
                }
                Do labelCols.%Push(c)
            }
            Set rows = ##class(DataIntegrator.Tools.Util).ScalarQuery("SELECT COUNT(*) FROM " _ table)
            If $Extract(rows, 1, 5) = "ERROR" {
                Set rows = ""
            }
            Do out.%Push({"name": (table), "full": (table),
                          "rows": (rows), "textColumns": (textCols), "columns": (labelCols)})
        }
    } Catch ex {
    }
    Return out
}

/// Measure one table+column before committing to it: how much text there is,
/// and what it will cost. The embedding cost is MEASURED here, not assumed -
/// every estimate the UI shows is downstream of this one number.
ClassMethod Profile(table As %String, column As %String) As %DynamicObject
{
    Try {
        If '..SplitTable(table, .schema, .bare) || '##class(DataIntegrator.Tools.Util).ValidIdent(column) {
            Return {"error": "invalid table or column name"}
        }
        Set full = schema _ "." _ bare
        Set rows = +##class(DataIntegrator.Tools.Util).ScalarQuery("SELECT COUNT(*) FROM " _ full)
        Set nonEmpty = +##class(DataIntegrator.Tools.Util).ScalarQuery(
            "SELECT COUNT(*) FROM " _ full _ " WHERE " _ column _ " IS NOT NULL AND LENGTH(" _ column _ ") >= " _ ..#MINCHARS)
        Set avgLen = ##class(DataIntegrator.Tools.Util).ScalarQuery(
            "SELECT AVG(LENGTH(" _ column _ ")) FROM " _ full _ " WHERE " _ column _ " IS NOT NULL")
        Set maxLen = ##class(DataIntegrator.Tools.Util).ScalarQuery(
            "SELECT MAX(LENGTH(" _ column _ ")) FROM " _ full _ " WHERE " _ column _ " IS NOT NULL")

        // measured, not assumed: one real batch against the live endpoint
        Set sample = []
        Set stmt = ##class(%SQL.Statement).%New()
        Set msPerRow = ""
        If $$$ISOK(stmt.%Prepare("SELECT TOP 8 " _ column _ " FROM " _ full _ " WHERE " _ column _ " IS NOT NULL")) {
            Set rs = stmt.%Execute()
            While rs.%Next() {
                Do sample.%Push($Extract(rs.%GetData(1), 1, 2000))
            }
            If sample.%Size() > 0 {
                Set start = $ZHorolog
                Set err = ##class(DataIntegrator.KG.Embedder).Embed(sample, .vectors)
                If err = "" {
                    Set msPerRow = ##class(DataIntegrator.KG.Setup).Round((($ZHorolog - start) * 1000) / sample.%Size(), 0)
                }
            }
        }
        Return {"table": (full), "column": (column), "rows": (rows),
                "embeddableRows": (nonEmpty),
                // what makes the Incremental / Redo choice offerable at all
                "existing": (..FindCorpus(full, column)),
                "avgChars": (##class(DataIntegrator.KG.Setup).Round(+avgLen, 0)), "maxChars": (+maxLen),
                "msPerRow": (msPerRow), "batchSize": (..#BATCHROWS)}
    } Catch ex {
        Return {"error": (ex.DisplayString())}
    }
}

/// The newest knowledge base built from this table and column, or {} when there
/// is none. The UI asks before offering Incremental: there has to be something
/// to be incremental against.
ClassMethod FindCorpus(table As %String, column As %String) As %DynamicObject
{
    If '..SplitTable(table, .schema, .bare) {
        Return {}
    }
    Set id = ##class(DataIntegrator.Tools.Util).ScalarQuery(
        "SELECT TOP 1 %ID FROM ETLW_KG.Corpus WHERE UPPER(sourceTable) = ? AND UPPER(textColumn) = ? " _
        "ORDER BY %ID DESC",
        $ZConvert(schema _ "." _ bare, "U"), $ZConvert(column, "U"))
    If ($Extract(id, 1, 5) = "ERROR") || (id = "") {
        Return {}
    }
    Return ..Status(id)
}

/// A hash of the text that would be embedded. This is what lets a second pass
/// recognise a row it has already paid for: comparing 28 characters costs
/// nothing, embedding costs ~31 ms even batched, and the extraction that may
/// follow costs ~40 s per chunk.
ClassMethod TextHash(text As %String) As %String [ Internal ]
{
    Return $System.Encryption.Base64Encode($System.Encryption.SHA1Hash(text))
}

// --------------------------------------------------------------- lifecycle

/// Create a corpus. Does not embed anything - RunBatch does the work, so the
/// caller returns immediately and the UI can poll.
ClassMethod Start(spec As %DynamicObject) As %DynamicObject
{
    Try {
        If '..SplitTable(spec.%Get("table", ""), .schema, .bare) {
            Return {"error": "pick a table in ETLW_TARGET or DATAINTEGRATOR"}
        }
        Set textCol = $ZStrip(spec.%Get("textColumn", ""), "<>W")
        Set labelCol = $ZStrip(spec.%Get("labelColumn", ""), "<>W")
        Set keyCols = $ZStrip(spec.%Get("keyColumns", ""), "<>W")
        If '##class(DataIntegrator.Tools.Util).ValidIdent(textCol) {
            Return {"error": "pick the column holding the text"}
        }
        If (labelCol '= "") && '##class(DataIntegrator.Tools.Util).ValidIdent(labelCol) {
            Return {"error": "invalid label column"}
        }
        Set err = ..ValidateKeyColumns(schema, bare, keyCols)
        If err '= "" {
            Return {"error": (err)}
        }

        Set full = schema _ "." _ bare
        Set name = $ZStrip(spec.%Get("name", ""), "<>W")
        If name = "" {
            Set name = bare _ "." _ textCol
        }

        // INCREMENTAL reuses the knowledge base already built from this column
        // and walks the table looking for rows it has not seen, or has seen with
        // different text. REDO builds a new one from nothing, which is what this
        // always used to do - pressing the button twice embedded the whole table
        // a second time into a duplicate corpus and paid for every row again.
        //
        // The cursor goes back to 0 because new rows are not necessarily at the
        // end: a bulk reload TRUNCATEs and re-inserts, so an added row can carry
        // any %ID. A full scan is the only honest way to find them, and the hash
        // is what keeps it cheap.
        If $ZConvert(spec.%Get("mode", "redo"), "L") = "incremental" {
            Set prior = ..FindCorpus(full, textCol)
            If prior.%Get("id", "") '= "" {
                Set res = ##class(DataIntegrator.Tools.Util).RunDML(
                    "UPDATE ETLW_KG.Corpus SET status = 'queued', statusDetail = 'looking for new or changed rows', " _
                    "ingestMode = 'incremental', rowsRequested = ?, extractGraph = ?, chunkChars = ?, " _
                    "lastRowId = 0, startedAt = ?, finishedAt = NULL WHERE %ID = ?",
                    +spec.%Get("rowLimit", 500), ''spec.%Get("extractGraph", 0),
                    +spec.%Get("chunkChars", ..#CHUNKCHARS), $ZDateTime($Horolog, 3), prior.id)
                If $Extract(res, 1, 5) = "ERROR" {
                    Return {"error": (res)}
                }
                Return ..Status(prior.id)
            }
            // nothing to resume against: fall through and build one
        }
        Set res = ##class(DataIntegrator.Tools.Util).RunDML(
            "INSERT INTO ETLW_KG.Corpus (name, sourceTable, textColumn, labelColumn, keyColumns, " _
            "rowsRequested, rowsIngested, chunksIngested, chunkChars, batchSize, extractGraph, " _
            "embedModel, chatModel, status, statusDetail, autoRefresh, refreshCap, keyMode, " _
            "ingestMode, startedAt, lastRowId, lastSeenAt) " _
            "VALUES (?,?,?,?,?,?,0,0,?,?,?,?,?,'queued','waiting to start',?,?,?,'redo',?,0,'')",
            name, full, textCol, labelCol, keyCols,
            +spec.%Get("rowLimit", 500), +spec.%Get("chunkChars", ..#CHUNKCHARS), ..#BATCHROWS,
            ''spec.%Get("extractGraph", 0),
            ##class(DataIntegrator.KG.Setup).#EMBEDMODEL, ##class(DataIntegrator.KG.Setup).GetExtractModel(),
            ''spec.%Get("autoRefresh", 0), +spec.%Get("refreshCap", 500),
            $Select(keyCols = "": "rowid", 1: "key"), $ZDateTime($Horolog, 3))
        If $Extract(res, 1, 5) = "ERROR" {
            Return {"error": (res)}
        }
        Set id = ##class(DataIntegrator.Tools.Util).ScalarQuery(
            "SELECT TOP 1 %ID FROM ETLW_KG.Corpus ORDER BY %ID DESC")
        Return ..Status(id)
    } Catch ex {
        Return {"error": (ex.DisplayString())}
    }
}

/// A key is mandatory unless the caller accepts row-id mode, which is only safe
/// on an append-only table: a full reload TRUNCATEs, and TRUNCATE RESETS THE ID
/// COUNTER (verified), so every %ID would then point at a different row.
ClassMethod ValidateKeyColumns(schema As %String, bare As %String, keyCols As %String) As %String [ Internal ]
{
    If keyCols = "" {
        Return ""
    }
    For i = 1:1:$Length(keyCols, ",") {
        Set c = $ZStrip($Piece(keyCols, ",", i), "<>W")
        If '##class(DataIntegrator.Tools.Util).ValidIdent(c) {
            Return "'" _ c _ "' is not a valid column name"
        }
        Set exists = +##class(DataIntegrator.Tools.Util).ScalarQuery(
            "SELECT COUNT(*) FROM INFORMATION_SCHEMA.COLUMNS WHERE TABLE_SCHEMA = ? " _
            "AND TABLE_NAME = ? AND COLUMN_NAME = ?", schema, bare, c)
        If 'exists {
            Return "column '" _ c _ "' is not on " _ schema _ "." _ bare
        }
    }
    Return ""
}

/// Work for up to BUDGETSECS (one batch only when extracting the graph).
/// Returns the corpus status. Call until `done` is true.
///
/// The GPU is the bottleneck, so it is kept fed: while batch n is being stored,
/// batch n+1 is already being embedded by a work-queue process. Each batch is
/// still stored, and the cursor advanced, strictly in order.
ClassMethod RunBatch(corpusId As %String) As %DynamicObject
{
    // One batch at a time per corpus: an auto-refresh firing on a 5-minute poll
    // must not start a second pass over the first. Mirrors the per-base
    // ^DataIntegrator.LoadLock the ETL side already uses.
    Lock +^DataIntegrator.KGLock(corpusId):5
    If '$Test {
        Return {"error": "this corpus is already being ingested"}
    }
    Set locked = 1
    Try {
        Set c = ..Corpus(corpusId)
        If '$IsObject(c) || (c.%Get("error", "") '= "") {
            Lock -^DataIntegrator.KGLock(corpusId)
            Return {"error": ("no such corpus: " _ corpusId)}
        }
        If c.status = "cancelled" {
            Lock -^DataIntegrator.KGLock(corpusId)
            Return ..Status(corpusId)
        }

        // rowsIngested means "rows embedded on THIS pass" for an incremental
        // run, so the row cap reads as "new rows this time" rather than "rows
        // ever" - a cap of 500 against a corpus that already holds 500 would
        // otherwise finish before looking at anything.
        If (c.status = "queued") && (c.%Get("ingestMode", "") = "incremental") {
            Do ##class(DataIntegrator.Tools.Util).RunDML(
                "UPDATE ETLW_KG.Corpus SET rowsIngested = 0 WHERE %ID = ?", corpusId)
            Set c = ..Corpus(corpusId)
        }

        Set deadline = $ZHorolog + ..#BUDGETSECS
        Set remaining = c.rowsRequested - c.rowsIngested
        If remaining <= 0 {
            Do ..Finish(corpusId, "complete", "ingested " _ c.rowsIngested _ " rows")
            Lock -^DataIntegrator.KGLock(corpusId)
            Return ..Status(corpusId)
        }
        Do ..Mark(corpusId, "running", "reading rows")
        Set slice = ..Prepare(corpusId, c, remaining)
        Kill queue
        For {
            If slice.err '= "" {
                Do ..Finish(corpusId, "failed", slice.err)
                Quit
            }
            If slice.rows = 0 {
                Do ..Finish(corpusId, "complete", $Select(
                    slice.incremental: "up to date - embedded " _ +..Corpus(corpusId).%Get("rowsIngested", 0) _ " new or changed row(s)",
                    1: "no more rows with text to embed"))
                Quit
            }
            Set err = ..Vectors(slice, .queue, .vectors)
            If err '= "" {
                Do ..Finish(corpusId, "failed", err)
                Quit
            }
            // Start the next batch before storing this one.
            Set remaining = remaining - slice.done
            Set more = ('c.extractGraph) && ($ZHorolog < deadline) && (remaining > 0)
            If more {
                Set next = ..Prepare(corpusId, c, remaining)
                Do ..EmbedAhead(next, .queue)
            }
            // The corpus can be deleted between batches (Clear all, or the
            // presenter control). Writing into it would resurrect rows under an
            // id nothing points at any more.
            Set err = ..Store(corpusId, c, slice, vectors)
            If err '= "" {
                Do ..Finish(corpusId, "failed", err)
                Quit
            }
            If 'more {
                Quit
            }
            // Let a delete that is waiting for this corpus in between batches,
            // then make sure the corpus is still the one this loop left behind.
            Lock -^DataIntegrator.KGLock(corpusId)
            Set locked = 0
            Lock +^DataIntegrator.KGLock(corpusId):5
            If '$Test {
                Quit
            }
            Set locked = 1
            Set now = ..Corpus(corpusId)
            If (now.%Get("status", "") '= "running") || (now.%Get("lastRowId", "") '= slice.lastRowId) {
                Quit
            }
            Set slice = next
        }
        Do ..DropAhead(.queue)
        If locked {
            Lock -^DataIntegrator.KGLock(corpusId)
        }
        If '..Exists(corpusId) {
            Return {"id": (corpusId), "status": "cancelled", "done": 1,
                    "statusDetail": "the knowledge base was deleted while it was being built"}
        }
        Return ..Status(corpusId)
    } Catch ex {
        Do ..DropAhead(.queue)
        If locked {
            Lock -^DataIntegrator.KGLock(corpusId)
        }
        Do ..Finish(corpusId, "failed", ex.DisplayString())
        Return ..Status(corpusId)
    }
}

/// Start embedding a slice in a work-queue process; Vectors() collects it. If no
/// worker can be had, `queue` stays undefined and Vectors() embeds in this
/// process, so losing the worker costs speed and nothing else.
ClassMethod EmbedAhead(slice As %DynamicObject, Output queue) [ Internal ]
{
    Kill queue
    If (slice.err '= "") || (slice.texts.%Size() = 0) {
        Return
    }
    // Texts and vectors are too big for work-queue arguments.
    Set token = $Increment(^IRIS.Temp.DataIntegratorKG)
    For i = 0:1:(slice.texts.%Size() - 1) {
        Set ^IRIS.Temp.DataIntegratorKG(token, "text", i) = slice.texts.%Get(i)
    }
    Set mgr = ##class(%SYSTEM.WorkMgr).%New("", 1)
    If $IsObject(mgr) && $$$ISOK(mgr.Queue("##class(DataIntegrator.KG.Ingest).EmbedWorker", token)) {
        Set queue = token, queue("mgr") = mgr
    } Else {
        Kill ^IRIS.Temp.DataIntegratorKG(token)
    }
}

/// The work-queue side of EmbedAhead.
ClassMethod EmbedWorker(token As %Integer) As %Status [ Internal ]
{
    Set texts = [], i = ""
    For {
        Set i = $Order(^IRIS.Temp.DataIntegratorKG(token, "text", i), 1, text)
        If i = "" {
            Quit
        }
        Do texts.%Push(text)
    }
    Set err = ##class(DataIntegrator.KG.Embedder).Embed(texts, .vectors)
    If err = "" {
        For i = 0:1:(vectors.%Size() - 1) {
            Set ^IRIS.Temp.DataIntegratorKG(token, "vector", i) = vectors.%Get(i)
        }
    }
    Set ^IRIS.Temp.DataIntegratorKG(token, "err") = err
    Return $$$OK
}

/// The vectors for a slice: collected from the worker if EmbedAhead started one,
/// embedded here otherwise. Returns "" or the reason.
ClassMethod Vectors(slice As %DynamicObject, ByRef queue, Output vectors As %DynamicArray) As %String [ Internal ]
{
    Set vectors = []
    If '$Data(queue) {
        Return ##class(DataIntegrator.KG.Embedder).Embed(slice.texts, .vectors)
    }
    Set sc = queue("mgr").Sync()
    Set err = $Get(^IRIS.Temp.DataIntegratorKG(queue, "err"),
        "the embedding worker ended without a result: " _ $Select($$$ISERR(sc): $System.Status.GetErrorText(sc), 1: "no error reported"))
    If err = "" {
        For i = 0:1:(slice.texts.%Size() - 1) {
            Do vectors.%Push(^IRIS.Temp.DataIntegratorKG(queue, "vector", i))
        }
    }
    Do ..DropAhead(.queue)
    Return err
}

/// Forget an EmbedAhead, finished or not.
ClassMethod DropAhead(ByRef queue) [ Internal ]
{
    If $Data(queue) {
        // Closing the manager first stops a worker that would otherwise write
        // its vectors after the Kill.
        Set token = queue
        Kill queue
        Kill ^IRIS.Temp.DataIntegratorKG(token)
    }
}

/// Read the next slice of source rows. %ID drives the cursor within a run
/// (monotonic while the table is untouched); the KEY is what identifies the row
/// across reloads.
ClassMethod ReadRows(c As %DynamicObject, take As %Integer, Output err As %String) As %DynamicArray [ Internal ]
{
    Set err = "", out = []
    Try {
        Set table = c.sourceTable, textCol = c.textColumn
        Set labelCol = c.labelColumn, keyCols = c.keyColumns
        Set select = "SELECT TOP " _ take _ " %ID, " _ textCol
        If labelCol '= "" {
            Set select = select _ ", " _ labelCol
        }
        If keyCols '= "" {
            For i = 1:1:$Length(keyCols, ",") {
                Set select = select _ ", " _ $ZStrip($Piece(keyCols, ",", i), "<>W")
            }
        }
        Set select = select _ " FROM " _ table _
            " WHERE %ID > ? AND " _ textCol _ " IS NOT NULL ORDER BY %ID"
        Set stmt = ##class(%SQL.Statement).%New()
        // ODBC mode: a %TimeStamp or similar read logically comes back as
        // 1154710044621846976, which would be embedded as that literal text.
        Set stmt.%SelectMode = 1
        Set sc = stmt.%Prepare(select)
        If $$$ISERR(sc) {
            Set err = "could not read " _ table _ ": " _ $System.Status.GetErrorText(sc)
            Return out
        }
        Set rs = stmt.%Execute(+c.lastRowId)
        While rs.%Next() {
            Set rowId = rs.%GetData(1)
            Set text = rs.%GetData(2)
            Set col = 2
            Set label = ""
            If labelCol '= "" {
                Set col = col + 1, label = rs.%GetData(col)
            }
            Set key = ""
            If keyCols '= "" {
                For i = 1:1:$Length(keyCols, ",") {
                    Set col = col + 1
                    Set key = key _ $Select(key = "": "", 1: "|") _ rs.%GetData(col)
                }
            } Else {
                Set key = "rowid:" _ rowId
            }
            Do out.%Push({"rowId": (rowId), "key": (key), "label": (label), "text": (text)})
        }
    } Catch ex {
        Set err = ex.DisplayString()
    }
    Return out
}

/// Read the next rows and chunk them. Writes nothing, so a slice that is never
/// stored leaves no trace. Moves c.lastRowId past the rows it read, which is how
/// the next call continues from there before this slice is stored.
ClassMethod Prepare(corpusId As %String, c As %DynamicObject, remaining As %Integer) As %DynamicObject [ Internal ]
{
    Set batch = $Select(''c.extractGraph: ..#EXTRACTBATCHROWS, 1: ..#BATCHROWS)
    Set rows = ..ReadRows(c, $Select(remaining < batch: remaining, 1: batch), .readErr)
    Set chunkChars = +c.chunkChars
    If chunkChars < 200 {
        Set chunkChars = ..#CHUNKCHARS
    }
    // Flatten rows into chunks first: the embedding call is per TEXT, not per
    // row, and a long row contributing three chunks must still ride in the batch.
    Set texts = [], meta = []
    Set lastRowId = +c.lastRowId
    Set iter = rows.%GetIterator()
    Set unchanged = 0, embedded = 0, stale = []
    Set incremental = (c.%Get("ingestMode", "") = "incremental")
    While iter.%GetNext(, .row) {
        If row.rowId > lastRowId {
            Set lastRowId = row.rowId
        }
        Set text = $ZStrip(row.text, "<>W")
        If $Length(text) < ..#MINCHARS {
            Continue
        }
        Set hash = ..TextHash(text)
        If incremental {
            Set priorDoc = ..DocFor(corpusId, row.key)
            If priorDoc '= "" {
                Set priorHash = ..DocHash(priorDoc)
                If priorHash = "" {
                    // Embedded before hashes were recorded. Rather than charge
                    // for every row of every corpus built before this existed,
                    // recover the hash from the chunks themselves.
                    Set priorHash = ..BackfillHash(priorDoc)
                }
                If priorHash = hash {
                    Set unchanged = unchanged + 1
                    Continue
                }
                // Same row, different text: its chunks describe text that no
                // longer exists, so they are replaced rather than added to.
                Do stale.%Push(priorDoc)
            }
        }
        Set embedded = embedded + 1
        // Chunk RETURNS the count and fills `pieces` by reference - assigning
        // its return over the array was what wiped it.
        Kill pieces
        Set pieceCount = ..Chunk(text, chunkChars, .pieces)
        For p = 1:1:pieceCount {
            Set body = pieces(p)
            // The label prefixes the EMBEDDED text only: it separates senses in
            // vector space (wikigraph prefixes the article title for the same
            // reason) while chunkText stays clean for display.
            Set embedText = $Select(row.label = "": body, 1: row.label _ " - " _ body)
            Do texts.%Push($Extract(embedText, 1, 30900))
            Do meta.%Push({"key": (row.key), "rowId": (row.rowId), "label": (row.label),
                           "chunkIndex": (p - 1), "text": ($Extract(body, 1, 29000)),
                           "hash": (hash)})
        }
    }
    Set c.lastRowId = lastRowId
    // `done` is what counts against the row cap. On an incremental pass that is
    // only the rows actually embedded: counting everything it skipped would make
    // both the cap and the progress line meaningless.
    Return {"err": (readErr), "rows": (rows.%Size()), "lastRowId": (lastRowId),
            "texts": (texts), "meta": (meta), "stale": (stale), "unchanged": (unchanged),
            "embedded": (embedded), "incremental": (incremental),
            "done": ($Select(incremental || (texts.%Size() = 0): embedded, 1: rows.%Size()))}
}

/// Write one embedded slice and advance the cursor, then optionally extract the
/// graph.
ClassMethod Store(corpusId As %String, c As %DynamicObject, slice As %DynamicObject, vectors As %DynamicArray) As %String [ Internal ]
{
    Set texts = slice.texts, meta = slice.meta, incremental = slice.incremental
    Set unchanged = slice.unchanged, replaced = slice.stale.%Size()
    If replaced {
        Set sIter = slice.stale.%GetIterator()
        While sIter.%GetNext(, .staleDoc) {
            Do ..ClearDoc(staleDoc)
        }
        // An entity left with no mentions at all is one the text no longer says.
        // Swept once per batch rather than once per row - it is a corpus-wide
        // query - and before extraction, which re-creates whatever is still true.
        Do ..SweepOrphanEntities(corpusId)
    }
    If texts.%Size() = 0 {
        // Nothing new in this slice. Still advance the cursor, or an incremental
        // pass over an unchanged table would read the same 32 rows for ever.
        Do ..Advance(corpusId, slice.lastRowId, slice.done, 0)
        If incremental {
            Do ..Mark(corpusId, "running",
                "scanning - " _ unchanged _ " row(s) already embedded and unchanged")
        }
        Return ""
    }

    // Write docs and chunks
    Set chunkIds = [], docIds = []
    Set mIter = meta.%GetIterator()
    Set i = -1
    Kill docCache
    While mIter.%GetNext(, .m) {
        Set i = i + 1
        Set docId = ..UpsertDoc(corpusId, m.key, m.rowId, m.label, m.hash, .docCache)
        If docId = "" {
            Continue
        }
        Set res = ##class(DataIntegrator.Tools.Util).RunDML(
            "INSERT INTO ETLW_KG.Chunk (corpusRef, docRef, chunkIndex, chunkText, embedText, chunkVector) " _
            "VALUES (?,?,?,?,?,TO_VECTOR(?, " _ ##class(DataIntegrator.KG.Setup).#EMBEDTYPE _ ", " _
            ##class(DataIntegrator.KG.Setup).#EMBEDDIMS _ "))",
            corpusId, docId, m.chunkIndex, m.text, $Extract(texts.%Get(i), 1, 31000), vectors.%Get(i))
        If $Extract(res, 1, 5) = "ERROR" {
            Return res
        }
        Set chunkId = ##class(DataIntegrator.Tools.Util).ScalarQuery("SELECT TOP 1 %ID FROM ETLW_KG.Chunk ORDER BY %ID DESC")
        Do chunkIds.%Push({"id": (chunkId), "text": (m.text), "label": (m.label)})
    }

    Do ..Advance(corpusId, slice.lastRowId, slice.done, chunkIds.%Size())
    Do ..Mark(corpusId, "running", "embedding")
    If incremental {
        // chunksIngested is a running total that ClearDoc can take away from, so
        // on this path it is read back from the chunks rather than added up.
        Do ##class(DataIntegrator.Tools.Util).RunDML(
            "UPDATE ETLW_KG.Corpus SET chunksIngested = " _
            "(SELECT COUNT(*) FROM ETLW_KG.Chunk WHERE corpusRef = ?) WHERE %ID = ?", corpusId, corpusId)
        Do ..Mark(corpusId, "running", "embedded " _ slice.embedded _ " row(s)" _
            $Select(replaced: " (" _ replaced _ " changed)", 1: "") _
            $Select(unchanged: ", skipped " _ unchanged _ " unchanged", 1: ""))
    }

    If ''c.extractGraph {
        Set err = ..ExtractInto(corpusId, chunkIds)
        If err '= "" {
            // Extraction failing must not lose the embeddings just written: they
            // are the expensive part and they are valid on their own.
            Do ..Mark(corpusId, "running", "embedded, but extraction failed: " _ $Extract(err, 1, 300))
        }
    }
    Return ""
}

/// Paragraph-aware split. Returns pieces(1..n) by reference, count as the value.
ClassMethod Chunk(text As %String, maxChars As %Integer, Output pieces As %String) As %Integer [ Internal ]
{
    Kill pieces
    Set n = 0
    If $Length(text) <= maxChars {
        Set n = 1, pieces(1) = text
        Return 1
    }
    Set nl = $Char(10)
    Set current = ""
    For p = 1:1:$Length(text, nl) {
        Set para = $Piece(text, nl, p)
        If ($Length(current) + $Length(para) + 1) > maxChars {
            If current '= "" {
                Set n = n + 1, pieces(n) = current
                Set current = ""
            }
            // a single paragraph longer than the limit is cut on length
            While $Length(para) > maxChars {
                Set n = n + 1, pieces(n) = $Extract(para, 1, maxChars)
                Set para = $Extract(para, maxChars + 1, *)
            }
        }
        Set current = current _ $Select(current = "": "", 1: nl) _ para
    }
    If $ZStrip(current, "<>W") '= "" {
        Set n = n + 1, pieces(n) = current
    }
    Return n
}

/// Find or create the Doc for a source key. `cache` avoids re-querying within a
/// batch when several chunks belong to one row.
ClassMethod UpsertDoc(corpusId As %String, key As %String, rowId As %String, label As %String, hash As %String, ByRef cache) As %String [ Internal ]
{
    If $Data(cache(key)) {
        Return cache(key)
    }
    Set id = ##class(DataIntegrator.Tools.Util).ScalarQuery(
        "SELECT TOP 1 %ID FROM ETLW_KG.Doc WHERE corpusRef = ? AND sourceKey = ?", corpusId, key)
    If ($Extract(id, 1, 5) '= "ERROR") && (id '= "") {
        // Re-embedding a row whose text changed: record the new hash, or the
        // next incremental pass keeps finding it changed and pays again.
        Do ##class(DataIntegrator.Tools.Util).RunDML(
            "UPDATE ETLW_KG.Doc SET textHash = ?, sourceRowId = ?, refreshedAt = ? WHERE %ID = ?",
            hash, rowId, $ZDateTime($Horolog, 3), id)
        Set cache(key) = id
        Return id
    }
    Set res = ##class(DataIntegrator.Tools.Util).RunDML(
        "INSERT INTO ETLW_KG.Doc (corpusRef, sourceKey, sourceRowId, label, textHash, ingestedAt) " _
        "VALUES (?,?,?,?,?,?)",
        corpusId, key, rowId, $Extract(label, 1, 1000), hash, $ZDateTime($Horolog, 3))
    If $Extract(res, 1, 5) = "ERROR" {
        Return ""
    }
    Set id = ##class(DataIntegrator.Tools.Util).ScalarQuery("SELECT TOP 1 %ID FROM ETLW_KG.Doc ORDER BY %ID DESC")
    Set cache(key) = id
    Return id
}

/// The Doc already holding this source key in this corpus, or "".
ClassMethod DocFor(corpusId As %String, key As %String) As %String [ Internal ]
{
    Set id = ##class(DataIntegrator.Tools.Util).ScalarQuery(
        "SELECT TOP 1 %ID FROM ETLW_KG.Doc WHERE corpusRef = ? AND sourceKey = ?", corpusId, key)
    Return $Select($Extract(id, 1, 5) = "ERROR": "", 1: id)
}

ClassMethod DocHash(docId As %String) As %String [ Internal ]
{
    Set h = ##class(DataIntegrator.Tools.Util).ScalarQuery(
        "SELECT TOP 1 textHash FROM ETLW_KG.Doc WHERE %ID = ?", docId)
    Return $Select($Extract(h, 1, 5) = "ERROR": "", 1: h)
}

/// Recover a doc's text hash from the chunks already stored for it, and record
/// it. Returns "" when it cannot be established - a doc with no chunks, which is
/// then treated as changed and embedded.
ClassMethod BackfillHash(docId As %String) As %String [ Internal ]
{
    Set text = ""
    Set stmt = ##class(%SQL.Statement).%New()
    Set stmt.%SelectMode = 1
    If $$$ISERR(stmt.%Prepare("SELECT chunkText FROM ETLW_KG.Chunk WHERE docRef = ? ORDER BY chunkIndex")) {
        Return ""
    }
    Set rs = stmt.%Execute(docId)
    Set n = 0
    While rs.%Next() {
        Set n = n + 1
        Set text = text _ $Select(n = 1: "", 1: $Char(10)) _ rs.%GetData(1)
    }
    If n = 0 {
        Return ""
    }
    Set hash = ..TextHash(text)
    Do ##class(DataIntegrator.Tools.Util).RunDML(
        "UPDATE ETLW_KG.Doc SET textHash = ? WHERE %ID = ?", hash, docId)
    Return hash
}

/// Throw away everything one doc contributed, so re-embedding it REPLACES its
/// chunks and facts instead of doubling them. The Doc row itself stays: it is
/// the identity of the source row, and UpsertDoc updates its hash in place.
ClassMethod ClearDoc(docId As %String) [ Internal ]
{
    Do ##class(DataIntegrator.Tools.Util).RunDML(
        "DELETE FROM ETLW_KG.Mention WHERE chunkRef IN (SELECT %ID FROM ETLW_KG.Chunk WHERE docRef = ?)", docId)
    Do ##class(DataIntegrator.Tools.Util).RunDML(
        "DELETE FROM ETLW_KG.Relationship WHERE chunkRef IN (SELECT %ID FROM ETLW_KG.Chunk WHERE docRef = ?)", docId)
    Do ##class(DataIntegrator.Tools.Util).RunDML("DELETE FROM ETLW_KG.Chunk WHERE docRef = ?", docId)
}

/// Entities nothing mentions any more, and the mention counts of the rest -
/// which the graph sizes its nodes by, so a stale count is visible.
ClassMethod SweepOrphanEntities(corpusId As %String) [ Internal ]
{
    Do ##class(DataIntegrator.Tools.Util).RunDML(
        "DELETE FROM ETLW_KG.Entity WHERE corpusRef = ? AND %ID NOT IN " _
        "(SELECT entityRef FROM ETLW_KG.Mention WHERE corpusRef = ?)", corpusId, corpusId)
    Do ##class(DataIntegrator.Tools.Util).RunDML(
        "UPDATE ETLW_KG.Entity SET mentionCount = " _
        "(SELECT COUNT(*) FROM ETLW_KG.Mention m WHERE m.entityRef = ETLW_KG.Entity.%ID) " _
        "WHERE corpusRef = ?", corpusId)
}

// ------------------------------------------------------------------- graph

/// LINK-KG extraction over the chunks just written.
ClassMethod ExtractInto(corpusId As %String, chunks As %DynamicArray) As %String [ Internal ]
{
    Try {
        Set known = ..KnownEntities(corpusId)
        Set iter = chunks.%GetIterator()
        Set n = 0
        While iter.%GetNext(, .chunk) {
            Set n = n + 1
            Do ..Mark(corpusId, "running", "extracting graph from chunk " _ n _ " of " _ chunks.%Size())
            Set result = ##class(DataIntegrator.Agent.GraphExtract).Extract(chunk.text, chunk.label, known)
            If result.%Get("error", "") '= "" {
                Return result.error
            }
            Set err = ..StoreGraph(corpusId, chunk.id, result, .known)
            If err '= "" {
                Return err
            }
        }
        Return ""
    } Catch ex {
        Return ex.DisplayString()
    }
}

/// Canonical entity names already in this corpus - the LINK-KG registry.
ClassMethod KnownEntities(corpusId As %String) As %DynamicArray [ Internal ]
{
    Set out = []
    Set stmt = ##class(%SQL.Statement).%New()
    If $$$ISERR(stmt.%Prepare("SELECT TOP 50 entityName FROM ETLW_KG.Entity WHERE corpusRef = ? ORDER BY mentionCount DESC")) {
        Return out
    }
    Set rs = stmt.%Execute(corpusId)
    While rs.%Next() {
        Do out.%Push(rs.%GetData(1))
    }
    Return out
}

/// Persist one extraction result and update the registry.
ClassMethod StoreGraph(corpusId As %String, chunkId As %String, result As %DynamicObject, ByRef known As %DynamicArray) As %String [ Internal ]
{
    Try {
        Kill ids
        Set names = ","
        Set iter = result.entities.%GetIterator()
        While iter.%GetNext(, .e) {
            Set names = names _ $ZConvert(e.name, "U") _ ","
        }
        Set iter = result.entities.%GetIterator()
        While iter.%GetNext(, .e) {
            // An alias that is ANOTHER entity's canonical name would merge two
            // real things into one node. Drop it (wikigraph's guard).
            Set aliases = []
            Set aIter = e.aliases.%GetIterator()
            While aIter.%GetNext(, .a) {
                If names [ ("," _ $ZConvert(a, "U") _ ",") {
                    Continue
                }
                Do aliases.%Push(a)
            }
            Set entityId = ..UpsertEntity(corpusId, e.name, e.type, e.description, aliases)
            If entityId = "" {
                Continue
            }
            Set ids($ZConvert(e.name, "U")) = entityId
            Do ##class(DataIntegrator.Tools.Util).RunDML(
                "INSERT INTO ETLW_KG.Mention (corpusRef, entityRef, chunkRef) VALUES (?,?,?)",
                corpusId, entityId, chunkId)
            Do ##class(DataIntegrator.Tools.Util).RunDML(
                "UPDATE ETLW_KG.Entity SET mentionCount = COALESCE(mentionCount,0) + 1 WHERE %ID = ?", entityId)
            If known.%Size() < 50 {
                Do known.%Push(e.name)
            }
        }
        Set rIter = result.relationships.%GetIterator()
        While rIter.%GetNext(, .r) {
            // Models routinely name a target that is not one of the entities
            // they listed ("refund"). An edge to a node that does not exist is
            // not a fact, it is a dangling pointer - drop it.
            Set src = $Get(ids($ZConvert(r.source, "U")))
            Set tgt = $Get(ids($ZConvert(r.target, "U")))
            If (src = "") || (tgt = "") {
                Continue
            }
            Do ##class(DataIntegrator.Tools.Util).RunDML(
                "INSERT INTO ETLW_KG.Relationship (corpusRef, sourceEntityRef, targetEntityRef, predicate, description, chunkRef) " _
                "VALUES (?,?,?,?,?,?)",
                corpusId, src, tgt, r.predicate, r.description, chunkId)
        }
        Return ""
    } Catch ex {
        Return ex.DisplayString()
    }
}

/// Entity identity is the canonical NAME within a corpus - never the model's
/// free-text type, which varies between chunks for the same thing.
ClassMethod UpsertEntity(corpusId As %String, name As %String, type As %String, description As %String, aliases As %DynamicArray) As %String [ Internal ]
{
    Set existing = ##class(DataIntegrator.Tools.Util).ScalarQuery(
        "SELECT TOP 1 %ID FROM ETLW_KG.Entity WHERE corpusRef = ? AND entityName = ?", corpusId, name)
    If ($Extract(existing, 1, 5) '= "ERROR") && (existing '= "") {
        If aliases.%Size() > 0 {
            Do ##class(DataIntegrator.Tools.Util).RunDML(
                "UPDATE ETLW_KG.Entity SET aliases = ? WHERE %ID = ?", aliases.%ToJSON(), existing)
        }
        Return existing
    }
    // The description is what entity-scoped retrieval matches a question
    // against, so it is embedded like a chunk. An entity with no description
    // gets its name embedded instead - a null vector would never match.
    Set toEmbed = $Select($ZStrip(description, "<>W") = "": name, 1: name _ " - " _ description)
    Set err = ##class(DataIntegrator.KG.Embedder).EmbedOne(toEmbed, .vector)
    If err '= "" {
        Return ""
    }
    Set res = ##class(DataIntegrator.Tools.Util).RunDML(
        "INSERT INTO ETLW_KG.Entity (corpusRef, entityName, entityType, description, aliases, mentionCount, descVector) " _
        "VALUES (?,?,?,?,?,0,TO_VECTOR(?, " _ ##class(DataIntegrator.KG.Setup).#EMBEDTYPE _ ", " _
        ##class(DataIntegrator.KG.Setup).#EMBEDDIMS _ "))",
        corpusId, name, type, description, $Select(aliases.%Size() > 0: aliases.%ToJSON(), 1: ""), vector)
    If $Extract(res, 1, 5) = "ERROR" {
        Return ""
    }
    Return ##class(DataIntegrator.Tools.Util).ScalarQuery("SELECT TOP 1 %ID FROM ETLW_KG.Entity ORDER BY %ID DESC")
}

// ------------------------------------------------------------------ status

/// Progress only: never overwrites a cancel that arrived while a batch was running.
ClassMethod Mark(corpusId As %String, status As %String, detail As %String) [ Internal ]
{
    Do ##class(DataIntegrator.Tools.Util).RunDML(
        "UPDATE ETLW_KG.Corpus SET status = ?, statusDetail = ? WHERE %ID = ? AND status <> 'cancelled'",
        status, $Extract(detail, 1, 1000), corpusId)
}

ClassMethod Finish(corpusId As %String, status As %String, detail As %String) [ Internal ]
{
    Do ##class(DataIntegrator.Tools.Util).RunDML(
        "UPDATE ETLW_KG.Corpus SET status = ?, statusDetail = ?, finishedAt = ? WHERE %ID = ?",
        status, $Extract(detail, 1, 1000), $ZDateTime($Horolog, 3), corpusId)
}

ClassMethod Advance(corpusId As %String, lastRowId As %String, rowsDone As %Integer, chunksDone As %Integer) [ Internal ]
{
    Do ##class(DataIntegrator.Tools.Util).RunDML(
        "UPDATE ETLW_KG.Corpus SET lastRowId = ?, rowsIngested = COALESCE(rowsIngested,0) + ?, " _
        "chunksIngested = COALESCE(chunksIngested,0) + ? WHERE %ID = ?",
        lastRowId, rowsDone, chunksDone, corpusId)
}

ClassMethod Cancel(corpusId As %String) As %DynamicObject
{
    Do ..Finish(corpusId, "cancelled", "stopped by the user")
    Return ..Status(corpusId)
}

ClassMethod Exists(corpusId As %String) As %Boolean [ Internal ]
{
    Return +##class(DataIntegrator.Tools.Util).ScalarQuery("SELECT COUNT(*) FROM ETLW_KG.Corpus WHERE %ID = ?", corpusId) > 0
}

/// The corpus row as an object, or {"error"}.
ClassMethod Corpus(corpusId As %String) As %DynamicObject [ Internal ]
{
    Set stmt = ##class(%SQL.Statement).%New()
    Set stmt.%SelectMode = 1
    Set sc = stmt.%Prepare("SELECT %ID, name, sourceTable, textColumn, labelColumn, keyColumns, " _
        "rowsRequested, rowsIngested, chunksIngested, chunkChars, extractGraph, status, statusDetail, " _
        "autoRefresh, refreshCap, keyMode, lastRowId, lastSeenAt, chatModel, startedAt, finishedAt, " _
        "ingestMode " _
        "FROM ETLW_KG.Corpus WHERE %ID = ?")
    If $$$ISERR(sc) {
        Return {"error": ($System.Status.GetErrorText(sc))}
    }
    Set rs = stmt.%Execute(corpusId)
    If 'rs.%Next() {
        Return {"error": "not found"}
    }
    Return {"id": (rs.%GetData(1)), "name": (rs.%GetData(2)), "sourceTable": (rs.%GetData(3)),
            "textColumn": (rs.%GetData(4)), "labelColumn": (rs.%GetData(5)), "keyColumns": (rs.%GetData(6)),
            "rowsRequested": (+rs.%GetData(7)), "rowsIngested": (+rs.%GetData(8)),
            "chunksIngested": (+rs.%GetData(9)), "chunkChars": (+rs.%GetData(10)),
            "extractGraph": (+rs.%GetData(11)), "status": (rs.%GetData(12)), "statusDetail": (rs.%GetData(13)),
            "autoRefresh": (+rs.%GetData(14)), "refreshCap": (+rs.%GetData(15)), "keyMode": (rs.%GetData(16)),
            "lastRowId": (+rs.%GetData(17)), "lastSeenAt": (rs.%GetData(18)), "extractModel": (rs.%GetData(19)),
            "startedAt": (rs.%GetData(20)), "finishedAt": (rs.%GetData(21)),
            "ingestMode": (rs.%GetData(22))}
}

/// Corpus plus live graph counts - what the tab polls.
ClassMethod Status(corpusId As %String) As %DynamicObject
{
    Set c = ..Corpus(corpusId)
    If c.%Get("error", "") '= "" {
        Return c
    }
    Set c.entities = +##class(DataIntegrator.Tools.Util).ScalarQuery(
        "SELECT COUNT(*) FROM ETLW_KG.Entity WHERE corpusRef = ?", corpusId)
    Set c.relationships = +##class(DataIntegrator.Tools.Util).ScalarQuery(
        "SELECT COUNT(*) FROM ETLW_KG.Relationship WHERE corpusRef = ?", corpusId)
    Set c.docs = +##class(DataIntegrator.Tools.Util).ScalarQuery(
        "SELECT COUNT(*) FROM ETLW_KG.Doc WHERE corpusRef = ?", corpusId)
    Set c.done = ''((c.status = "complete") || (c.status = "failed") || (c.status = "cancelled"))
    Return c
}

ClassMethod List() As %DynamicArray
{
    Set out = []
    Set stmt = ##class(%SQL.Statement).%New()
    If $$$ISERR(stmt.%Prepare("SELECT %ID FROM ETLW_KG.Corpus ORDER BY %ID DESC")) {
        Return out
    }
    Set rs = stmt.%Execute()
    While rs.%Next() {
        Do out.%Push(..Status(rs.%GetData(1)))
    }
    Return out
}

/// Vector search over one corpus. The query shape is deliberate: TOP N with
/// ORDER BY score DESC is what activates the HNSW index - without the ORDER BY
/// the optimizer full-scans and computes a cosine for every row. Correct
/// answers, wrong performance, no error anywhere.
ClassMethod Search(corpusId As %String, question As %String, topN As %Integer = 8) As %DynamicObject
{
    Try {
        If $ZStrip(question, "<>W") = "" {
            Return {"error": "ask something"}
        }
        If (topN < 1) || (topN > 50) {
            Set topN = 8
        }
        Set err = ##class(DataIntegrator.KG.Embedder).EmbedOne(question, .vector)
        If err '= "" {
            Return {"error": (err)}
        }
        Set type = ##class(DataIntegrator.KG.Setup).#EMBEDTYPE
        Set dims = ##class(DataIntegrator.KG.Setup).#EMBEDDIMS
        Set stmt = ##class(%SQL.Statement).%New()
        // ODBC mode. VECTOR_COSINE returns a DOUBLE, and in the default LOGICAL
        // mode that arrives as its raw internal form - a cosine of 0.5569 reads
        // back as 55686169862747193344. Same class of trap as the %TimeStamp
        // watermark this project was bitten by.
        Set stmt.%SelectMode = 1
        Set sc = stmt.%Prepare("SELECT TOP " _ topN _ " c.chunkText, d.label, d.sourceKey, " _
            "VECTOR_COSINE(c.chunkVector, TO_VECTOR(?, " _ type _ ", " _ dims _ ")) AS score " _
            "FROM ETLW_KG.Chunk c JOIN ETLW_KG.Doc d ON c.docRef = d.%ID " _
            "WHERE c.corpusRef = ? ORDER BY score DESC")
        If $$$ISERR(sc) {
            Return {"error": ($System.Status.GetErrorText(sc))}
        }
        Set rs = stmt.%Execute(vector, corpusId)
        Set hits = []
        While rs.%Next() {
            Do hits.%Push({"text": (rs.%GetData(1)), "label": (rs.%GetData(2)),
                           "key": (rs.%GetData(3)), "score": (##class(DataIntegrator.KG.Setup).Round(rs.%GetData(4), 4))})
        }
        Return {"question": (question), "corpusId": (corpusId), "hits": (hits)}
    } Catch ex {
        Return {"error": (ex.DisplayString())}
    }
}

/// The constellation: entities as nodes, relationships as edges, capped.
/// wikigraph returns everything, which is fine for one article and is not fine
/// for a table - so the cap is real and the caller is told what was trimmed.
ClassMethod Graph(corpusId As %String, limit As %Integer = 200) As %DynamicObject
{
    Try {
        If (limit < 1) || (limit > 1000) {
            Set limit = 200
        }
        Set total = +##class(DataIntegrator.Tools.Util).ScalarQuery(
            "SELECT COUNT(*) FROM ETLW_KG.Entity WHERE corpusRef = ?", corpusId)
        Set nodes = [], keep = ","
        Set stmt = ##class(%SQL.Statement).%New()
        Set sc = stmt.%Prepare("SELECT TOP " _ limit _ " %ID, entityName, entityType, description, " _
            "COALESCE(mentionCount,0) FROM ETLW_KG.Entity WHERE corpusRef = ? ORDER BY mentionCount DESC")
        If $$$ISERR(sc) {
            Return {"error": ($System.Status.GetErrorText(sc))}
        }
        Set rs = stmt.%Execute(corpusId)
        While rs.%Next() {
            Set id = rs.%GetData(1)
            Set keep = keep _ id _ ","
            Do nodes.%Push({"id": (+id), "name": (rs.%GetData(2)), "type": (rs.%GetData(3)),
                            "description": (rs.%GetData(4)), "mentions": (+rs.%GetData(5))})
        }
        // ONE line per pair of entities. The extractor happily emits several
        // relationships between the same two things ("has", "has quality",
        // "provides"), and drawn together they are coincident lines with their
        // predicate labels stacked on top of each other - unreadable, and the
        // second label tells the reader nothing the first did not. The first is
        // kept, the rest are counted so the pane can say they exist.
        // `links` is what is DRAWN; `allLinks` is every relation between shown
        // entities, which is what the info card lists. The card must not inherit
        // the drawing's deduplication: "provides" and "has quality" between the
        // same pair are two facts even though they are one line.
        Set links = [], allLinks = [], seenPair = "", hidden = 0
        Set stmt2 = ##class(%SQL.Statement).%New()
        // The macro argument must not span lines - the preprocessor rejects it
        // with "Macro referenced without correct principal".
        Set sc2 = stmt2.%Prepare("SELECT sourceEntityRef, targetEntityRef, predicate FROM ETLW_KG.Relationship " _
            "WHERE corpusRef = ? AND sourceEntityRef IS NOT NULL AND targetEntityRef IS NOT NULL")
        If $$$ISOK(sc2) {
            Set rs2 = stmt2.%Execute(corpusId)
            While rs2.%Next() {
                Set src = rs2.%GetData(1), tgt = rs2.%GetData(2)
                // an edge to a trimmed node would render as a node that is not
                // there; drop it rather than let the renderer invent one
                If (keep '[ ("," _ src _ ",")) || (keep '[ ("," _ tgt _ ",")) {
                    Continue
                }
                Do allLinks.%Push({"source": (+src), "target": (+tgt), "predicate": (rs2.%GetData(3))})
                // unordered: A->B and B->A occupy the same line on screen
                Set pair = $Select(+src < +tgt: src _ "-" _ tgt, 1: tgt _ "-" _ src)
                If seenPair [ ("," _ pair _ ",") {
                    Set hidden = hidden + 1
                    Continue
                }
                Set seenPair = seenPair _ "," _ pair _ ","
                Do links.%Push({"source": (+src), "target": (+tgt), "predicate": (rs2.%GetData(3))})
            }
        }
        Return {"nodes": (nodes), "links": (links), "allLinks": (allLinks), "total": (total),
                "shown": (nodes.%Size()), "trimmed": (total - nodes.%Size()),
                "linksHidden": (hidden)}
    } Catch ex {
        Return {"error": (ex.DisplayString())}
    }
}

/// Delete every knowledge base. Called by Clear all: a button that says it
/// deletes every table the wizard built must not leave vectors and a graph
/// behind, pointing at tables that no longer exist. Those would keep answering
/// questions from data that has been deleted.
ClassMethod DropAll() As %Integer
{
    // Take the PARENT of the per-corpus locks: in IRIS an exclusive lock on
    // ^DataIntegrator.KGLock conflicts with ^DataIntegrator.KGLock(id), so this waits for
    // any batch in flight and blocks the next one.
    //
    // Without it the delete races an extraction still running in a JOB, which
    // then writes entities into a corpus that no longer exists. Observed: the
    // entity count went 1 -> 5 AFTER a clear, all for the deleted corpus.
    Lock +^DataIntegrator.KGLock:10
    If '$Test {
        Return -1
    }
    Set n = +##class(DataIntegrator.Tools.Util).ScalarQuery("SELECT COUNT(*) FROM ETLW_KG.Corpus")
    For table = "Ask", "Mention", "Relationship", "Entity", "Chunk", "Doc", "Corpus" {
        Do ##class(DataIntegrator.Tools.Util).RunDML("DELETE FROM ETLW_KG." _ table)
    }
    Lock -^DataIntegrator.KGLock
    Return n
}

/// Delete a corpus and everything under it.
ClassMethod Drop(corpusId As %String) As %DynamicObject
{
    // Same reasoning as DropAll: a batch mid-flight would re-populate what this
    // deletes, and the UI would show a knowledge base it had just removed.
    Lock +^DataIntegrator.KGLock(corpusId):10
    If '$Test {
        Return {"error": "this knowledge base is being ingested right now - stop it first"}
    }
    Try {
        For table = "Ask", "Mention", "Relationship", "Entity", "Chunk", "Doc" {
            Do ##class(DataIntegrator.Tools.Util).RunDML("DELETE FROM ETLW_KG." _ table _ " WHERE corpusRef = ?", corpusId)
        }
        Do ##class(DataIntegrator.Tools.Util).RunDML("DELETE FROM ETLW_KG.Corpus WHERE %ID = ?", corpusId)
        Lock -^DataIntegrator.KGLock(corpusId)
        Return {"dropped": (corpusId)}
    } Catch ex {
        Lock -^DataIntegrator.KGLock(corpusId)
        Return {"error": (ex.DisplayString())}
    }
}

}
