/// CsvRepair: one fixture per kind of damage it is meant to fix. Fixtures are
/// written byte-for-byte into a scratch directory, so encodings are exact.
/// Run: Do ##class(%UnitTest.Manager).DebugRunTestCase("", "DataIntegrator.Tests.CsvRepairTest", "/noload/nodelete")
Class DataIntegrator.Tests.CsvRepairTest Extends %UnitTest.TestCase
{

Property Dir As %String;

Method OnBeforeAllTests() As %Status
{
    Set ..Dir = $System.Util.ManagerDirectory() _ "Temp/csvrepair_ut"
    Do ##class(%File).RemoveDirectoryTree(..Dir)
    Do ##class(%File).CreateDirectoryChain(..Dir)
    Return $$$OK
}

Method OnAfterAllTests() As %Status
{
    Do ##class(%File).RemoveDirectoryTree(..Dir)
    Return $$$OK
}

/// Write raw bytes (already encoded) as a file in the scratch directory.
Method Put(name As %String, bytes As %String)
{
    Set f = ##class(%Stream.FileBinary).%New()
    Set f.Filename = ..Dir _ "/" _ name
    Do f.Write(bytes)
    Do f.%Save()
}

/// The lines of a prepared (UTF-8) file.
Method Lines(name As %String) As %List
{
    Set out = ""
    Set f = ##class(%Stream.FileCharacter).%New()
    Set f.TranslateTable = "UTF8"
    Do f.LinkToFile(..Dir _ "/" _ name)
    While 'f.AtEnd {
        Set out = out _ $ListBuild(f.ReadLine())
    }
    Return out
}

Method TestCp1252AndPipe()
{
    // "Contratação – direta" in Windows-1252: e7 e3 are çã, 96 the en dash
    Do ..Put("enc.csv", "id|name" _ $Char(13, 10) _ "1|Contrata" _ $Char(231, 227) _ "o " _ $Char(150) _ " direta" _ $Char(13, 10))
    Set err = ##class(DataIntegrator.Tools.CsvRepair).Prepare("enc.csv", ..Dir, .out, .rep)
    Do $$$AssertEquals(err, "")
    Do $$$AssertEquals(rep.encoding, "cp1252")
    Do $$$AssertEquals(rep.separator, "|")
    Do $$$AssertEquals(out, "enc.clean.csv")
    Set lines = ..Lines(out)
    Do $$$AssertEquals($List(lines, 1), "id,name")
    Do $$$AssertEquals($List(lines, 2), "1,Contrata" _ $Char(231, 227) _ "o " _ $Char(8211) _ " direta")
}

Method TestLineBreakInsideValue()
{
    Do ..Put("brk.csv", "a,b,c" _ $Char(10) _ "1,hello" _ $Char(10) _ "world,z" _ $Char(10) _ "2,x,y" _ $Char(10))
    Set err = ##class(DataIntegrator.Tools.CsvRepair).Prepare("brk.csv", ..Dir, .out, .rep)
    Do $$$AssertEquals(err, "")
    Do $$$AssertEquals(rep.joined, 1)
    Do $$$AssertEquals(rep.rows, 2)
    Do $$$AssertEquals(rep.flags.%Get(0).line, 2)
    Do $$$AssertEquals($List(..Lines(out), 2), "1,hello world,z")
}

Method TestStraySeparatorInText()
{
    Set nl = $Char(10), body = "id,descr,code,amount" _ nl
    For i = 1:1:5 {
        Set body = body _ i _ ",some longer free text here " _ i _ ",AB," _ (i * 10) _ nl
    }
    // the comma inside the description is data, unquoted
    Set body = body _ "6,text with, a comma inside,CD,60" _ nl
    Do ..Put("wide.csv", body)
    Set err = ##class(DataIntegrator.Tools.CsvRepair).Prepare("wide.csv", ..Dir, .out, .rep)
    Do $$$AssertEquals(err, "")
    Do $$$AssertEquals(rep.repaired, 1)
    Do $$$AssertEquals(rep.flags.%Get(0).key, "6")
    Do $$$AssertEquals($List(..Lines(out), 7), "6,""text with, a comma inside"",CD,60")
}

Method TestQuotedSeparatorIsNotDamage()
{
    Do ..Put("quo.csv", "id|title|x" _ $Char(10) _ "1|""A | B""|z" _ $Char(10))
    Set err = ##class(DataIntegrator.Tools.CsvRepair).Prepare("quo.csv", ..Dir, .out, .rep)
    Do $$$AssertEquals(err, "")
    Do $$$AssertEquals(rep.repaired, 0)
    Do $$$AssertEquals(rep.flags.%Size(), 0)
    Do $$$AssertEquals($List(..Lines(out), 2), "1,A | B,z")
}

Method TestShortRowIsPaddedNotJoined()
{
    Set nl = $Char(10)
    Do ..Put("short.csv", "a,b,c" _ nl _ "1,2,3" _ nl _ "4,5" _ nl _ "6,7,8" _ nl)
    Set err = ##class(DataIntegrator.Tools.CsvRepair).Prepare("short.csv", ..Dir, .out, .rep)
    Do $$$AssertEquals(err, "")
    Do $$$AssertEquals(rep.padded, 1)
    Do $$$AssertEquals(rep.joined, 0)
    Do $$$AssertEquals($List(..Lines(out), 3), "4,5,")
    Do $$$AssertEquals($List(..Lines(out), 4), "6,7,8")
}

Method TestTrailingSeparatorIsNotFlagged()
{
    Set nl = $Char(10)
    Do ..Put("trail.csv", "a,b" _ nl _ "1,2," _ nl _ "3,4," _ nl)
    Set err = ##class(DataIntegrator.Tools.CsvRepair).Prepare("trail.csv", ..Dir, .out, .rep)
    Do $$$AssertEquals(err, "")
    Do $$$AssertEquals(rep.trimmed, 2)
    Do $$$AssertEquals(rep.flags.%Size(), 0)
    Do $$$AssertEquals($List(..Lines(out), 2), "1,2")
}

Method TestCleanFileIsLeftAlone()
{
    Do ..Put("ok.csv", "a,b" _ $Char(10) _ "1,2" _ $Char(10))
    Set err = ##class(DataIntegrator.Tools.CsvRepair).Prepare("ok.csv", ..Dir, .out, .rep)
    Do $$$AssertEquals(err, "")
    Do $$$AssertEquals(out, "")
    Do $$$AssertNotTrue(##class(%File).Exists(..Dir _ "/ok.clean.csv"))
}

Method TestLeadingZeroAndBigNumbers()
{
    Set nl = $Char(10)
    Do ..Put("num.csv", "cnpj,big,small" _ nl _ "01234567000189,12345678901234,7" _ nl _ "33000167000101,98765432109876,8" _ nl)
    Set csv = ##class(DataIntegrator.Tools.CsvProfiling).%New()
    Do csv.SetDirectory(..Dir)
    Set inf = ##class(%DynamicObject).%FromJSON(csv.InferCsvTypes("num.csv"))
    Do $$$AssertTrue(inf.columnDefs [ "cnpj VARCHAR")
    Do $$$AssertTrue(inf.columnDefs [ "big BIGINT")
    Do $$$AssertTrue(inf.columnDefs [ "small INTEGER")
}

Method TestPreparedCopiesAreNotListed()
{
    Do ..Put("listed.csv", "a" _ $Char(10) _ "1" _ $Char(10))
    Do ..Put("listed.clean.csv", "a" _ $Char(10) _ "1" _ $Char(10))
    Set csv = ##class(DataIntegrator.Tools.CsvProfiling).%New()
    Do csv.SetDirectory(..Dir)
    Set names = ""
    Set it = ##class(%DynamicObject).%FromJSON(csv.ListCsvFiles()).files.%GetIterator()
    While it.%GetNext(, .f) {
        Set names = names _ "," _ f.name
    }
    Do $$$AssertTrue(names [ ",listed.csv")
    Do $$$AssertNotTrue(names [ "listed.clean.csv")
}

Method TestNormalizeFixesInRepairPass()
{
    // non-UTF-8 forces the rewrite, which must also do NormalizeCsv's job
    Set nl = $Char(10)
    Do ..Put("norm.csv", "When|User ID" _ nl _ "2024-01-05T10:30|caf" _ $Char(233) _ nl)
    Set err = ##class(DataIntegrator.Tools.CsvRepair).Prepare("norm.csv", ..Dir, .out, .rep)
    Do $$$AssertEquals(err, "")
    Do $$$AssertTrue(rep.normalized)
    Set lines = ..Lines(out)
    Set h2 = ##class(DataIntegrator.Tools.CsvProfiling).SafeColumnName("User ID", 2)
    Do $$$AssertEquals($List(lines, 1), "When," _ h2)
    Do $$$AssertEquals($List(lines, 2), ##class(DataIntegrator.Tools.BulkLoad).NormalizeTimestamp("2024-01-05T10:30", 1) _ ",caf" _ $Char(233))
    Do $$$AssertNotEquals($Piece($List(lines, 2), ",", 1), "2024-01-05T10:30")
}

Method TestEmptyQuotedRowIsDropped()
{
    // a bare "" row must not be joined onto the record after it
    Set nl = $Char(10)
    Do ..Put("emp.csv", "a|b|c" _ nl _ "1|2|3" _ nl _ """""" _ nl _ "4|5|6" _ nl)
    Set err = ##class(DataIntegrator.Tools.CsvRepair).Prepare("emp.csv", ..Dir, .out, .rep)
    Do $$$AssertEquals(err, "")
    Do $$$AssertEquals(rep.rows, 2)
    Do $$$AssertEquals(rep.joined, 0)
    Do $$$AssertEquals($List(..Lines(out), 3), "4,5,6")
}

}
