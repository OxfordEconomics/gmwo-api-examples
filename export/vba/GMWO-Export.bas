Attribute VB_Name = "modGmwoExport"
Option Explicit

'==============================================================================
' GMWO export - the code behind GMWO-Export.xlsm, as a single module.
'
' Import this into GMWO-Export.xlsx (see the README), then press
' Check this workbook on the Config sheet to confirm that it worked.
'==============================================================================


'==============================================================================
' modConfig - reads everything the export needs out of worksheet cells.
'
' Settings are found by named range (cfg_*) on the Config sheet and by table name
' (tbl*) on the Selection sheet, not by cell address.
'==============================================================================

Public Const SHEET_CONFIG As String = "Config"
Public Const SHEET_SELECTION As String = "Selection"
Public Const SHEET_DATA As String = "Data"
Public Const SHEET_LOG As String = "Log"


'==============================================================================
' modJson - minimal JSON support, to avoid depending on a JSON library.
'
' Export data arrives as csv. JSON is only used for request bodies and for a few
' simple fields in the API's responses.
'
' JsonScalar returns the FIRST match anywhere in the document and ignores nesting.
'==============================================================================


'==============================================================================
' modHttp - authenticated HTTP against the GMWO API.
'
' Uses WinHttp, which is part of Windows, so nothing needs installing. Works on 32- and
' 64-bit Office.
'==============================================================================

#If VBA7 Then
    Private Declare PtrSafe Sub SleepApi Lib "kernel32" Alias "Sleep" (ByVal dwMilliseconds As Long)
#Else
    Private Declare Sub SleepApi Lib "kernel32" Alias "Sleep" (ByVal dwMilliseconds As Long)
#End If

Private Const MAX_ATTEMPTS As Long = 4

Public Type HttpResult
    Status As Long              ' 0 means no response was received
    Body As String
    ErrorText As String
    RetryAfter As Double        ' seconds, from the Retry-After header; 0 when absent
End Type


'==============================================================================
' modExport - the export flow itself.
'
'   POST /v1/operations/export        -> a queued operation
'   GET  /v1/operations/{id}/await    -> repeat until it stops being in progress
'   GET  {artifact DownloadUrl}       -> the generated csv
'
' Does the same as export/export.ipynb in the gmwo-api-examples repo, except that the
' forecast path is typed into a cell instead of looking up the newest release.
'==============================================================================

Private Const MAX_WAIT_SECONDS As Long = 900     ' 15 minutes before giving up on an operation


'==============================================================================
' modImport - loads the downloaded csv into the Data sheet.
'
' Uses a text import rather than Workbooks.Open, so that the number separators can be
' set explicitly and do not depend on the machine's regional settings.
'==============================================================================


'==============================================================================
' modUi - button entry points, progress reporting and the Log sheet.
'
' Excel does not respond while a request is running, so progress is shown in the
' status bar.
'==============================================================================


'==============================================================================
' modSelfTest - the workbook's checks on itself, run by the "Check my selections" and
' "Check this workbook" buttons.
'
' The checks need no access token or network connection. Results go to the Log sheet.
' Functions ending in "Quiet" show no messages.
'==============================================================================


'=============================================================================
' modConfig
'=============================================================================


'--- Named-range access -------------------------------------------------------

' Value of a cfg_* named range as trimmed text ("" when blank).
Public Function CfgValue(ByVal rangeName As String) As String
    Dim target As Range
    Dim v As Variant

    Set target = NamedRange(rangeName)
    If target Is Nothing Then
        Err.Raise vbObjectError + 513, "CfgValue", _
            "This workbook is missing one of its settings cells, so it cannot run." & vbLf & vbLf & _
            "Please ask whoever sent you this file for a fresh copy. (Missing: " & rangeName & ")"
    End If

    v = target.Value
    If IsError(v) Then
        CfgValue = ""
    ElseIf IsEmpty(v) Then
        CfgValue = ""
    Else
        CfgValue = Trim$(CStr(v))
    End If
End Function

' Writes a cfg_* cell and reads it back. Returns False when the value did not change,
' for example because the name is missing or the cell is protected.
Public Function SetCfgValue(ByVal rangeName As String, ByVal value As String) As Boolean
    Dim target As Range

    Set target = NamedRange(rangeName)
    If target Is Nothing Then Exit Function

    On Error Resume Next
    target.Value = value
    On Error GoTo 0

    SetCfgValue = (StrComp(CfgValue(rangeName), Trim$(value), vbBinaryCompare) = 0)
End Function

' TRUE/FALSE cells arrive either as a real Boolean or as the text a user typed.
Public Function CfgBool(ByVal rangeName As String) As Boolean
    Dim s As String
    s = LCase$(CfgValue(rangeName))
    CfgBool = (s = "true" Or s = "yes" Or s = "y" Or s = "1")
End Function

Public Function NamedRange(ByVal rangeName As String) As Range
    On Error Resume Next
    Set NamedRange = ThisWorkbook.Names(rangeName).RefersToRange
    On Error GoTo 0
End Function

'--- Derived configuration ----------------------------------------------------

Public Function CfgBaseUrl() As String
    Dim s As String
    s = CfgValue("cfg_BaseUrl")
    Do While Len(s) > 0 And Right$(s, 1) = "/"
        s = Left$(s, Len(s) - 1)
    Loop
    CfgBaseUrl = s
End Function

' Blank cfg_OutputFolder means "next to the workbook".
Public Function CfgOutputFolder() As String
    Dim s As String
    s = CfgValue("cfg_OutputFolder")
    If Len(s) = 0 Then s = ThisWorkbook.Path
    Do While Len(s) > 1 And Right$(s, 1) = "\"
        s = Left$(s, Len(s) - 1)
    Loop
    CfgOutputFolder = s
End Function

'--- Selection tables ---------------------------------------------------------

Public Function FindTable(ByVal tableName As String) As ListObject
    Dim ws As Worksheet
    On Error Resume Next
    Set ws = ThisWorkbook.Worksheets(SHEET_SELECTION)
    If Not ws Is Nothing Then Set FindTable = ws.ListObjects(tableName)
    On Error GoTo 0
End Function

' One column of a table, or Nothing when the table has no column of that name.
Private Function FindColumn(ByVal lo As ListObject, ByVal columnName As String) As ListColumn
    On Error Resume Next
    Set FindColumn = lo.ListColumns(columnName)
    On Error GoTo 0
End Function

' Non-blank values of one column of a table, in sheet order.
Public Function TableColumn(ByVal tableName As String, ByVal columnName As String) As Collection
    Dim values As Collection
    Dim lo As ListObject
    Dim lc As ListColumn
    Dim cell As Range
    Dim text As String

    Set values = New Collection
    Set TableColumn = values

    Set lo = FindTable(tableName)
    If lo Is Nothing Then Exit Function
    If lo.DataBodyRange Is Nothing Then Exit Function

    Set lc = FindColumn(lo, columnName)
    If lc Is Nothing Then Exit Function

    For Each cell In lc.DataBodyRange.Cells
        text = Trim$(CStr(cell.Text))
        If Len(text) > 0 Then values.Add text
    Next cell
End Function

' The first transformation listed on the Selection sheet. Used when a tblSeries row
' leaves its own Transformation cell blank.
Public Function DefaultTransformation() As String
    Dim transformations As Collection
    Set transformations = TableColumn("tblTransformations", "Transformation")
    If transformations.Count > 0 Then DefaultTransformation = CStr(transformations(1))
End Function

' One cell of one row of a table, falling back when the column or cell is empty.
Public Function RowValue(ByVal lo As ListObject, ByVal rowIndex As Long, _
                         ByVal columnName As String, ByVal fallback As String) As String
    Dim lc As ListColumn
    Dim text As String

    Set lc = FindColumn(lo, columnName)
    If lc Is Nothing Then
        RowValue = fallback
        Exit Function
    End If

    text = Trim$(CStr(lc.DataBodyRange.Cells(rowIndex, 1).Text))
    If Len(text) = 0 Then text = fallback
    RowValue = text
End Function

'--- Validation ---------------------------------------------------------------

' Returns "" when the workbook is ready to run, otherwise a message to show the user.
Public Function ValidateConfig() As String
    Dim problems As Collection
    Dim folder As String
    Dim i As Long
    Dim message As String

    Set problems = New Collection

    ' Messages use the labels shown on the Config sheet, not the cfg_ range names.
    If Len(CfgBaseUrl()) = 0 Then
        problems.Add "The API base URL box is empty. It should say https://model.oxfordeconomics.com/api"
    ElseIf Not IsHttpsUrl(CfgBaseUrl()) Then
        problems.Add "The API base URL box must start with https:// - your access token is never " & _
                     "sent over an unencrypted connection. It should say " & _
                     "https://model.oxfordeconomics.com/api"
    End If
    If Len(CfgValue("cfg_AccessToken")) = 0 Then _
        problems.Add "The Access token box is empty. Paste your token into it."
    If Len(CfgValue("cfg_ForecastPath")) = 0 Then _
        problems.Add "The Forecast path box is empty. This is the full path to the data you want, " & _
                     "for example:  /oxford-economics/releases/Global Economic Model/Jul26_2 25yr"
    If Len(CfgValue("cfg_From")) = 0 Then _
        problems.Add "The From period box is empty. Put in a start period, for example 2025Q1."
    If Len(CfgValue("cfg_To")) = 0 Then _
        problems.Add "The To period box is empty. Put in an end period, for example 2030Q4."

    folder = CfgOutputFolder()
    If Len(folder) = 0 Then
        problems.Add "This workbook has not been saved anywhere yet, so there is no folder to put " & _
                     "your results in. Save it to your computer first."
    ElseIf Len(Dir$(folder, vbDirectory)) = 0 Then
        problems.Add "This folder does not exist:  " & folder & vbLf & _
                     "    Check the Output folder box, or clear it to save next to this workbook."
    End If

    If problems.Count = 0 Then Exit Function

    message = "Nothing has been sent yet. Please sort this out first:"
    For i = 1 To problems.Count
        message = message & vbLf & "  - " & problems(i)
    Next i
    ValidateConfig = message
End Function

'--- Misc ---------------------------------------------------------------------

' Makes a filename from the API safe to save. Replacing path separators and colons
' keeps the file inside the output folder, even for a name like "..\..\evil.csv".
Public Function SafeFileName(ByVal fileName As String) As String
    Dim illegal As Variant
    Dim i As Long
    Dim s As String

    s = Trim$(fileName)
    illegal = Array("\", "/", ":", "*", "?", """", "<", ">", "|", vbCr, vbLf, vbTab)
    For i = LBound(illegal) To UBound(illegal)
        s = Replace$(s, CStr(illegal(i)), "_")
    Next i

    If Len(s) = 0 Then s = "gmwo-export.csv"

    ' Exports are always csv, so never save under another extension (e.g. .exe).
    If Len(s) < 5 Or StrComp(Right$(s, 4), ".csv", vbTextCompare) <> 0 Then s = s & ".csv"

    SafeFileName = s
End Function

'=============================================================================
' modJson
'=============================================================================


Private Function ScalarRegex(ByVal key As String) As Object
    Dim re As Object
    Set re = CreateObject("VBScript.RegExp")
    re.Global = False
    re.IgnoreCase = False
    ' "key" : "some \"string\"" | -1.2e3 | true | false | null
    re.Pattern = """" & key & """\s*:\s*(""(?:[^""\\]|\\.)*""|-?\d+(?:\.\d+)?(?:[eE][-+]?\d+)?|true|false|null)"
    Set ScalarRegex = re
End Function

' First value of "key" in the document, unescaped. "" when absent or null.
Public Function JsonScalar(ByVal json As String, ByVal key As String) As String
    Dim matches As Object

    Set matches = ScalarRegex(key).Execute(json)
    If matches.Count = 0 Then Exit Function

    JsonScalar = Unquote(matches(0).SubMatches(0))
End Function

Private Function Unquote(ByVal raw As String) As String
    Dim body As String
    Dim out As String
    Dim ch As String
    Dim i As Long

    If Len(raw) < 2 Or Left$(raw, 1) <> """" Then
        ' A bare literal: number, true/false, or null.
        If LCase$(raw) <> "null" Then Unquote = raw
        Exit Function
    End If

    body = Mid$(raw, 2, Len(raw) - 2)

    i = 1
    Do While i <= Len(body)
        ch = Mid$(body, i, 1)
        If ch = "\" And i < Len(body) Then
            i = i + 1
            ch = Mid$(body, i, 1)
            Select Case ch
                Case "n": out = out & vbLf
                Case "r": out = out & vbCr
                Case "t": out = out & vbTab
                Case "b": out = out & Chr$(8)
                Case "f": out = out & Chr$(12)
                Case "u"
                    out = out & ChrW$(CLng("&H" & Mid$(body, i + 1, 4)))
                    i = i + 4
                Case Else
                    ' \" \\ \/ and anything else stands for itself.
                    out = out & ch
            End Select
        Else
            out = out & ch
        End If
        i = i + 1
    Loop

    Unquote = out
End Function

' Makes a cell value safe to place inside a JSON string literal.
Public Function JsonEscape(ByVal value As String) As String
    Dim s As String

    s = Replace$(value, "\", "\\")      ' backslashes first, or the escapes below get doubled
    s = Replace$(s, """", "\""")
    s = Replace$(s, vbCrLf, "\n")
    s = Replace$(s, vbCr, "\n")
    s = Replace$(s, vbLf, "\n")
    s = Replace$(s, vbTab, "\t")

    JsonEscape = s
End Function

'=============================================================================
' modHttp
'=============================================================================


' Sends a request with the access token attached. Retries on 429, any 5xx, and when no
' response was received. Any other status is returned straight away.
Public Function HttpSend(ByVal method As String, ByVal url As String, _
                         Optional ByVal body As String = "") As HttpResult
    Dim res As HttpResult
    Dim attempt As Long
    Dim waitSeconds As Double
    Dim reason As String

    For attempt = 1 To MAX_ATTEMPTS
        Attempt_ method, url, body, res

        If res.Status = 429 Then
            ' See "Throttling" in the API guide.
            waitSeconds = res.RetryAfter
            If waitSeconds <= 0 Then waitSeconds = Backoff(attempt)
            reason = "HTTP 429 (throttled)"
        ElseIf res.Status >= 500 Then
            waitSeconds = Backoff(attempt)
            reason = "HTTP " & res.Status
        ElseIf res.Status = 0 Then
            waitSeconds = Backoff(attempt)
            reason = "Transport error (" & res.ErrorText & ")"
        Else
            HttpSend = res
            Exit Function
        End If

        LogLine reason & " on " & method & " " & url & " - waiting " & waitSeconds & _
                      "s, attempt " & attempt & " of " & MAX_ATTEMPTS

        If attempt < MAX_ATTEMPTS Then SleepResponsive waitSeconds
    Next attempt

    HttpSend = res
End Function

' Creates a request with the access token attached. This is the only place the token is
' added to a request.
'
' Keep receiveTimeoutMs well above 60 seconds: /operations/{id}/await can hold the
' connection open for up to a minute before replying.
Public Function OpenRequest(ByVal method As String, ByVal url As String, _
                            ByVal receiveTimeoutMs As Long) As Object
    Dim http As Object

    ' A last safeguard. Callers check for https first and show a friendlier message.
    If Not IsHttpsUrl(url) Then
        Err.Raise vbObjectError + 514, "OpenRequest", _
            "Refusing to send the access token to a non-https address: " & Left$(url, 300)
    End If

    Set http = CreateObject("WinHttp.WinHttpRequest.5.1")
    http.SetTimeouts 0, 60000, 60000, receiveTimeoutMs      ' Resolve, Connect, Send, Receive - ms
    http.Option(6) = False      ' EnableRedirects: a redirect could send the token to another host
    http.Open method, url, False
    http.SetRequestHeader "Authorization", "Bearer " & CfgValue("cfg_AccessToken")

    Set OpenRequest = http
End Function

Private Sub Attempt_(ByVal method As String, ByVal url As String, ByVal body As String, _
                     ByRef res As HttpResult)
    Dim http As Object

    res.Status = 0
    res.Body = vbNullString
    res.ErrorText = vbNullString
    res.RetryAfter = 0

    On Error GoTo Failed

    Set http = OpenRequest(method, url, 120000)
    http.SetRequestHeader "Accept", "application/json"

    If Len(body) > 0 Then
        http.SetRequestHeader "Content-Type", "application/json"
        http.Send body
    Else
        http.Send
    End If

    res.Status = http.Status
    res.Body = http.ResponseText
    res.RetryAfter = RetryAfterSeconds(http)
    Exit Sub

Failed:
    res.Status = 0
    res.ErrorText = Err.Description
End Sub

' True only for an absolute https url.
Public Function IsHttpsUrl(ByVal url As String) As Boolean
    IsHttpsUrl = (StrComp(Left$(Trim$(url), 8), "https://", vbTextCompare) = 0)
End Function

' Scheme + host + port of a url, lowercased, with the path removed. "" when the
' string is not an absolute url.
Public Function UrlOrigin(ByVal url As String) As String
    Dim s As String
    Dim afterScheme As Long
    Dim slash As Long

    s = Trim$(url)
    afterScheme = InStr(1, s, "://", vbTextCompare)
    If afterScheme = 0 Then Exit Function

    afterScheme = afterScheme + 3
    slash = InStr(afterScheme, s, "/")
    If slash = 0 Then
        UrlOrigin = LCase$(s)
    Else
        UrlOrigin = LCase$(Left$(s, slash - 1))
    End If
End Function

' Downloads an artifact to disk.
' Returns "" on success, or a message describing the failure.
Public Function HttpDownloadToFile(ByVal url As String, ByVal filePath As String) As String
    Dim http As Object
    Dim stream As Object
    Dim expected As String
    Dim actual As String

    ' This url comes from the API's response and the request carries the access token,
    ' so refuse any address that is not https on the same host as the base url.
    '
    ' Compare the whole origin, not a prefix: "https://model.oxfordeconomics.com@evil.example/x"
    ' starts with the right host but goes to evil.example.
    expected = UrlOrigin(CfgBaseUrl())
    actual = UrlOrigin(url)

    If Len(expected) = 0 Or Len(actual) = 0 Or Not IsHttpsUrl(expected) Or _
       StrComp(expected, actual, vbTextCompare) <> 0 Then
        LogLine "REFUSED to download from '" & Left$(url, 300) & "' - expected the host in " & _
                      "cfg_BaseUrl (" & expected & "). The access token was not sent."
        If Len(actual) = 0 Then actual = "(not a recognisable web address)"
        HttpDownloadToFile = "Your file was ready, but Oxford Economics pointed somewhere " & _
                             "unexpected to download it from, so nothing was downloaded." & vbLf & vbLf & _
                             "This is a safety check. Your access token is only ever sent to " & _
                             expected & ", and it was not sent anywhere this time." & vbLf & vbLf & _
                             "Please tell your Oxford Economics contact." & vbLf & _
                             "(It pointed to: " & actual & ")"
        Exit Function
    End If

    On Error GoTo Failed

    ' Long timeout, because a large export can take a while to download.
    Set http = OpenRequest("GET", url, 300000)
    http.Send

    If http.Status <> 200 Then
        HttpDownloadToFile = "Downloading the csv failed with HTTP " & http.Status & ". " & _
                             Left$(Trim$(http.ResponseText), 500)
        Exit Function
    End If

    Set stream = CreateObject("ADODB.Stream")
    stream.Type = 1                              ' adTypeBinary
    stream.Open
    stream.Write http.ResponseBody
    stream.SaveToFile filePath, 2                ' adSaveCreateOverWrite
    stream.Close
    Exit Function

Failed:
    HttpDownloadToFile = "Downloading the csv failed: " & Err.Description
    On Error Resume Next
    If Not stream Is Nothing Then If stream.State <> 0 Then stream.Close
End Function

Private Function RetryAfterSeconds(ByVal http As Object) As Double
    Dim header As String

    On Error Resume Next
    header = http.GetResponseHeader("Retry-After")     ' raises when the header is absent
    On Error GoTo 0

    ' Only the delta-seconds form is handled; an HTTP-date falls back to backoff.
    If IsNumeric(header) Then RetryAfterSeconds = CDbl(header)
End Function

Private Function Backoff(ByVal attempt As Long) As Double
    Backoff = 2 ^ attempt
End Function

' Waits in short slices so Excel can still redraw.
Public Sub SleepResponsive(ByVal seconds As Double)
    Dim slices As Long
    Dim i As Long

    slices = CLng(seconds * 10)
    For i = 1 To slices
        SleepApi 100
        DoEvents
    Next i
End Sub

'=============================================================================
' modExport
'=============================================================================


'--- Request body -------------------------------------------------------------

' Builds the JSON body for the export request. usedSeriesTable comes back True when the
' series came from tblSeries rather than the three lists, so the user can be told which.
Public Function BuildRequestBody(ByRef seriesCount As Long, ByRef usedSeriesTable As Boolean) As String
    Dim s As String
    Dim formatName As String

    s = "{""InputForecast"":""" & JsonEscape(CfgValue("cfg_ForecastPath")) & """"

    s = s & ",""Range"":{""From"":""" & JsonEscape(CfgValue("cfg_From")) & _
            """,""To"":""" & JsonEscape(CfgValue("cfg_To")) & """}"

    s = s & ",""SeriesSelection"":" & BuildSeriesSelection(seriesCount, usedSeriesTable)

    ' Format and AnnualRollup are only sent when they differ from the API defaults.
    formatName = CfgValue("cfg_Format")
    If Len(formatName) > 0 And StrComp(formatName, "Default", vbTextCompare) <> 0 Then
        s = s & ",""Format"":""" & JsonEscape(formatName) & """"
    End If

    If CfgBool("cfg_AnnualRollup") Then s = s & ",""AnnualRollup"":true"

    s = s & ",""OperationName"":""" & JsonEscape(OperationName()) & """"

    BuildRequestBody = s & "}"
End Function

' Whether the csv starts with a row of column headings. Every known format does except
' Classic_h, whose first line is already data. Unknown formats are assumed to have one.
Public Function FormatHasHeaderRow(ByVal formatName As String) As Boolean
    FormatHasHeaderRow = (StrComp(Trim$(formatName), "Classic_h", vbTextCompare) <> 0)
End Function

' Names the operation so this workbook's runs can be found in the operation history.
Private Function OperationName() As String
    OperationName = ThisWorkbook.Name & " " & Format$(Now, "yyyy-mm-dd hh:nn:ss")
End Function

' Uses tblSeries if any row has both an Indicator and a Location, otherwise every
' combination of the three lists. The two are never added together.
Public Function BuildSeriesSelection(ByRef seriesCount As Long, ByRef usedSeriesTable As Boolean) As String
    Dim explicitTable As ListObject

    seriesCount = 0
    usedSeriesTable = False

    Set explicitTable = FindTable("tblSeries")
    If Not explicitTable Is Nothing Then
        If Not explicitTable.DataBodyRange Is Nothing Then
            BuildSeriesSelection = FromSeriesTable(explicitTable, seriesCount)
            If seriesCount > 0 Then
                usedSeriesTable = True
                Exit Function
            End If
        End If
    End If

    BuildSeriesSelection = FromCrossProduct(seriesCount)
End Function

' Every indicator x location x transformation from the three lists.
Private Function FromCrossProduct(ByRef seriesCount As Long) As String
    Dim indicators As Collection
    Dim locations As Collection
    Dim transformations As Collection
    Dim parts() As String
    Dim valueType As String
    Dim i As Long, j As Long, k As Long, n As Long

    Set indicators = TableColumn("tblIndicators", "Indicator")
    Set locations = TableColumn("tblLocations", "Location")
    Set transformations = TableColumn("tblTransformations", "Transformation")
    valueType = CfgValue("cfg_ValueType")

    seriesCount = indicators.Count * locations.Count * transformations.Count
    If seriesCount = 0 Then
        FromCrossProduct = "[]"
        Exit Function
    End If

    ' Join an array once: repeated "s = s & ..." is slow for thousands of series.
    ReDim parts(1 To seriesCount)
    For i = 1 To indicators.Count
        For j = 1 To locations.Count
            For k = 1 To transformations.Count
                n = n + 1
                parts(n) = SeriesJson(CStr(indicators(i)), CStr(locations(j)), _
                                      CStr(transformations(k)), valueType)
            Next k
        Next j
    Next i

    FromCrossProduct = "[" & Join(parts, ",") & "]"
End Function

' One series per row of tblSeries, skipping rows with no Indicator or Location.
Private Function FromSeriesTable(ByVal lo As ListObject, ByRef seriesCount As Long) As String
    Dim parts() As String
    Dim rowCount As Long, r As Long, n As Long
    Dim indicator As String, location As String
    Dim fallbackTransformation As String, fallbackValueType As String

    fallbackTransformation = DefaultTransformation()
    fallbackValueType = CfgValue("cfg_ValueType")

    rowCount = lo.DataBodyRange.Rows.Count
    ReDim parts(1 To rowCount)

    For r = 1 To rowCount
        indicator = RowValue(lo, r, "Indicator", "")
        location = RowValue(lo, r, "Location", "")
        If Len(indicator) > 0 And Len(location) > 0 Then
            n = n + 1
            parts(n) = SeriesJson(indicator, location, _
                                  RowValue(lo, r, "Transformation", fallbackTransformation), _
                                  RowValue(lo, r, "ValueType", fallbackValueType))
        End If
    Next r

    seriesCount = n
    If n = 0 Then
        FromSeriesTable = "[]"
        Exit Function
    End If

    ReDim Preserve parts(1 To n)
    FromSeriesTable = "[" & Join(parts, ",") & "]"
End Function

Private Function SeriesJson(ByVal indicator As String, ByVal location As String, _
                            ByVal transformation As String, ByVal valueType As String) As String
    Dim s As String

    s = "{""Indicator"":""" & JsonEscape(indicator) & _
        """,""Location"":""" & JsonEscape(location) & """"

    If Len(transformation) > 0 Then
        s = s & ",""Transformation"":""" & JsonEscape(transformation) & """"
    End If

    ' Variable is the API's default ValueType, so it does not need sending.
    If Len(valueType) > 0 And StrComp(valueType, "Variable", vbTextCompare) <> 0 Then
        s = s & ",""ValueType"":""" & JsonEscape(valueType) & """"
    End If

    SeriesJson = s & "}"
End Function

'--- The flow -----------------------------------------------------------------

Public Function RunExportFlow(ByRef resultMessage As String) As Boolean
    Dim problem As String
    Dim body As String
    Dim seriesCount As Long
    Dim usedSeriesTable As Boolean       ' which of the two selection blocks was used
    Dim res As HttpResult
    Dim operationId As String
    Dim operationStatus As String
    Dim downloadUrl As String
    Dim fileName As String
    Dim filePath As String
    Dim downloadError As String
    Dim startedAt As Date
    Dim checks As Long

    problem = ValidateConfig()
    If Len(problem) > 0 Then
        resultMessage = problem
        Exit Function
    End If

    body = BuildRequestBody(seriesCount, usedSeriesTable)
    If seriesCount = 0 Then
        resultMessage = "There is nothing to export yet." & vbLf & vbLf & _
                        "On the " & SHEET_SELECTION & " sheet, you need at least one indicator, " & _
                        "one location and one transformation."
        Exit Function
    End If

    LogLine "Exporting " & seriesCount & " series from " & CfgValue("cfg_ForecastPath") & _
                  " (" & CfgValue("cfg_From") & " to " & CfgValue("cfg_To") & _
                  ", " & IIf(usedSeriesTable, "exact combinations table", "three lists") & ")"

    '-- Trigger --------------------------------------------------------------
    Status "Submitting the export request..."
    res = HttpSend("POST", CfgBaseUrl() & "/v1/operations/export", body)

    If res.Status < 200 Or res.Status > 299 Then
        resultMessage = Describe("The export request", res)
        Exit Function
    End If

    ' Only read the operation id from this response. JsonScalar returns the first "Id"
    ' it finds, and in an /await response that is the artifact's id.
    operationId = JsonScalar(res.Body, "Id")
    operationStatus = JsonScalar(res.Body, "Status")

    If Len(operationId) = 0 Then
        resultMessage = "Oxford Economics accepted the request but did not say which job it created, " & _
                        "so this workbook cannot follow it." & vbLf & vbLf & _
                        "Please try again. If it keeps happening, send the " & SHEET_LOG & _
                        " sheet to your Oxford Economics contact."
        LogLine "Unrecognised export response: " & Left$(res.Body, 4000)
        Exit Function
    End If

    LogLine "Operation " & operationId & " queued"

    '-- Wait -----------------------------------------------------------------
    ' /await replies when the operation finishes, or after about a minute if it has not,
    ' so this loop does not need its own delay.
    startedAt = Now
    Do While StrComp(operationStatus, "Queued", vbTextCompare) = 0 Or StrComp(operationStatus, "InProgress", vbTextCompare) = 0
        If DateDiff("s", startedAt, Now) > MAX_WAIT_SECONDS Then
            resultMessage = "This is taking longer than " & (MAX_WAIT_SECONDS \ 60) & " minutes, so the " & _
                            "workbook has stopped waiting." & vbLf & vbLf & _
                            "Your export may still finish at Oxford Economics' end - nothing has been " & _
                            "broken. Try again with fewer indicators or a shorter date range." & vbLf & _
                            "(Job " & operationId & ", still " & operationStatus & ".)"
            Exit Function
        End If

        checks = checks + 1
        Status "Waiting for the export to finish - check " & checks & ", " & _
                     DateDiff("s", startedAt, Now) & "s elapsed"

        res = HttpSend("GET", CfgBaseUrl() & "/v1/operations/" & operationId & "/await")
        If res.Status < 200 Or res.Status > 299 Then
            resultMessage = Describe("Waiting for operation " & operationId, res)
            Exit Function
        End If

        operationStatus = JsonScalar(res.Body, "Status")
    Loop

    If StrComp(operationStatus, "Succeeded", vbTextCompare) <> 0 Then
        resultMessage = "The export did not complete." & vbLf & vbLf & _
                        "Oxford Economics reported it as '" & operationStatus & "'."
        If Len(JsonScalar(res.Body, "FailureReason")) > 0 Then
            resultMessage = resultMessage & vbLf & vbLf & "Reason given: " & _
                            JsonScalar(res.Body, "FailureReason")
        End If
        resultMessage = resultMessage & vbLf & vbLf & _
                        "Check your indicator and location codes on the " & SHEET_SELECTION & " sheet."
        LogLine "Operation " & operationId & " ended as " & operationStatus & ": " & Left$(res.Body, 4000)
        Exit Function
    End If

    '-- Download -------------------------------------------------------------
    ' An export produces one artifact, so the first DownloadUrl and Filename are the csv's.
    downloadUrl = JsonScalar(res.Body, "DownloadUrl")
    fileName = JsonScalar(res.Body, "Filename")

    If Len(downloadUrl) = 0 Then
        resultMessage = "The export finished, but Oxford Economics did not send back a file." & vbLf & vbLf & _
                        "Please try again. If it keeps happening, send the " & SHEET_LOG & _
                        " sheet to your Oxford Economics contact. (Job " & operationId & ".)"
        LogLine "No artifact in: " & Left$(res.Body, 4000)
        Exit Function
    End If

    If Len(fileName) = 0 Then fileName = "gmwo-export-" & Format$(Now, "yyyymmdd-hhnnss") & ".csv"
    filePath = CfgOutputFolder() & "\" & SafeFileName(fileName)

    Status "Downloading " & fileName & "..."
    downloadError = HttpDownloadToFile(downloadUrl, filePath)
    If Len(downloadError) > 0 Then
        resultMessage = downloadError
        Exit Function
    End If
    LogLine "Saved " & filePath

    '-- Load -----------------------------------------------------------------
    Status "Loading the csv into the " & SHEET_DATA & " sheet..."
    ImportCsv filePath, FormatHasHeaderRow(CfgValue("cfg_Format"))

    resultMessage = "Done - " & seriesCount & " series exported." & vbLf & vbLf & _
                    "Your numbers are on the " & SHEET_DATA & " sheet." & vbLf & vbLf & _
                    "A copy has also been saved as a spreadsheet file here:" & vbLf & filePath
    RunExportFlow = True
End Function

'--- Token check --------------------------------------------------------------

' Checks the access token by calling GET /v1/users/me, which does not start an export.
'
' On success only the status code is logged, because the body holds the user's account
' details. On failure the body is logged too, because it explains the error.
Public Function CheckToken(ByRef resultMessage As String) As Boolean
    Dim res As HttpResult

    If Len(CfgValue("cfg_AccessToken")) = 0 Then
        resultMessage = "There is no token to check." & vbLf & vbLf & _
                        "Paste your access token into the Access token box on the " & _
                        SHEET_CONFIG & " sheet first."
        Exit Function
    End If

    If Len(CfgBaseUrl()) = 0 Then
        resultMessage = "The API base URL box on the " & SHEET_CONFIG & " sheet is empty." & vbLf & vbLf & _
                        "It should say https://model.oxfordeconomics.com/api"
        Exit Function
    End If

    ' Checked here because the Test token button does not go through ValidateConfig.
    If Not IsHttpsUrl(CfgBaseUrl()) Then
        resultMessage = "The API base URL box on the " & SHEET_CONFIG & " sheet does not " & _
                        "start with https://, so your token was not sent." & vbLf & vbLf & _
                        "It should say https://model.oxfordeconomics.com/api"
        Exit Function
    End If

    Status "Checking the access token..."
    res = HttpSend("GET", CfgBaseUrl() & "/v1/users/me")

    If res.Status >= 200 And res.Status <= 299 Then
        LogLine "Token check: HTTP " & res.Status
        resultMessage = "Your token works." & vbLf & vbLf & _
                        "Oxford Economics accepted it. You are ready to run an export."
        CheckToken = True
        Exit Function
    End If

    LogLine "Token check: HTTP " & res.Status & " " & Left$(res.Body, 4000)
    resultMessage = Describe("The token check", res, suggestTokenCheck:=False)
End Function

' Turns a failed response into a message for the user. CheckToken turns off
' suggestTokenCheck, so nobody is told to press the button they have just pressed.
Public Function Describe(ByVal what As String, ByRef res As HttpResult, _
                         Optional ByVal suggestTokenCheck As Boolean = True) As String
    Dim dataNotFound As Boolean

    If res.Status = 0 Then
        Describe = what & " could not reach Oxford Economics." & vbLf & vbLf & _
                   "Check that you are connected to the internet. If you are on a company network " & _
                   "or VPN, it may be blocking the connection." & vbLf & vbLf & _
                   "Technical detail: " & res.ErrorText
        Exit Function
    End If

    ' An unknown forecast path comes back as a 400, and so does a forecast that the
    ' token's account cannot open.
    dataNotFound = (res.Status = 404) Or _
                   (res.Status = 400 And InStr(1, res.Body, "forecast not found", vbTextCompare) > 0)

    Select Case True
        Case res.Status = 401, res.Status = 403
            ' Access tokens have no expiry date, so the message does not say "expired".
            Describe = "Oxford Economics did not accept your access token." & vbLf & vbLf & _
                       "Check the Access token box on the " & SHEET_CONFIG & " sheet. It may be " & _
                       "missing, or only partly pasted in, or it may have been switched off." & vbLf & vbLf & _
                       "Tokens do not run out on their own, so one that worked before has not simply " & _
                       "gone out of date."

            If suggestTokenCheck Then _
                Describe = Describe & vbLf & vbLf & "Press Test token to check the token by itself."
        Case dataNotFound
            Describe = "Oxford Economics could not find the data you asked for." & vbLf & vbLf & _
                       "Check the Forecast path box on the " & SHEET_CONFIG & " sheet." & vbLf & vbLf & _
                       "If the path is right, it could be your access token. The token must come from an " & _
                       "account that can open this forecast. Test token does not check this."
        Case res.Status = 429
            Describe = "Oxford Economics is asking you to slow down." & vbLf & vbLf & _
                       "Wait a minute, then try again."
        Case Else
            Describe = what & " did not work." & vbLf & vbLf & _
                       "Oxford Economics replied with error code " & res.Status & "."
    End Select

    If Len(Trim$(res.Body)) > 0 Then _
        Describe = Describe & vbLf & vbLf & "Technical detail (error code " & res.Status & "): " & _
                   Left$(Trim$(res.Body), 300)
End Function

'=============================================================================
' modImport
'=============================================================================


' Replaces the contents of the Data sheet with a csv file. hasHeaderRow only decides
' whether row 1 is made bold and frozen.
Public Sub ImportCsv(ByVal filePath As String, Optional ByVal hasHeaderRow As Boolean = True)
    Dim ws As Worksheet
    Dim qt As QueryTable

    Set ws = ThisWorkbook.Worksheets(SHEET_DATA)

    ClearSheet ws

    Set qt = ws.QueryTables.Add(Connection:="TEXT;" & filePath, Destination:=ws.Range("A1"))
    With qt
        .TextFileParseType = xlDelimited
        .TextFileCommaDelimiter = True
        .TextFileTabDelimiter = False
        .TextFileSemicolonDelimiter = False
        .TextFileSpaceDelimiter = False
        .TextFileConsecutiveDelimiter = False

        ' Some columns, such as Source details, contain commas inside quotes.
        .TextFileTextQualifier = xlTextQualifierDoubleQuote
        .TextFilePlatform = 65001                       ' UTF-8

        ' Without these, a machine set to decimal commas reads 108.4667 as 1084667.
        .TextFileDecimalSeparator = "."
        .TextFileThousandsSeparator = ","

        .AdjustColumnWidth = True
        .RefreshStyle = xlOverwriteCells
        .SaveData = True

        .Refresh BackgroundQuery:=False

        ' Removes the link to the csv file. The imported values stay.
        .Delete
    End With

    NeutraliseFormulas ws

    If hasHeaderRow Then ws.Rows(1).Font.Bold = True

    Application.Goto ws.Range("A1"), True      ' activates the sheet too
    On Error Resume Next
    ' Clear any frozen pane left by a previous import.
    ActiveWindow.FreezePanes = False
    If hasHeaderRow Then
        ws.Range("A2").Select
        ActiveWindow.FreezePanes = True
    End If
    ws.Range("A1").Select
    On Error GoTo 0
End Sub

' Turns every formula on the sheet into plain text. Excel's text import treats fields
' beginning with characters such as "=" as formulas, so a csv could otherwise run
' formulas in the user's workbook. Forecast data never contains real ones.
Private Sub NeutraliseFormulas(ByVal ws As Worksheet)
    Dim suspect As Range
    Dim cell As Range
    Dim imported As String

    ' SpecialCells raises 1004 when there are no formulas, which is the normal case.
    On Error Resume Next
    Set suspect = ws.UsedRange.SpecialCells(xlCellTypeFormulas)
    On Error GoTo 0
    If suspect Is Nothing Then Exit Sub

    For Each cell In suspect.Cells
        imported = cell.Formula
        cell.NumberFormat = "@"      ' text format first, or Excel creates the formula again
        cell.Value = imported
        LogLine "Kept as text rather than as a formula: " & SHEET_DATA & "!" & _
                      cell.Address(False, False) & " = " & Left$(imported, 200)
    Next cell
End Sub

' Empties a sheet, including any query tables and tables left on it.
Public Sub ClearSheet(ByVal ws As Worksheet)
    Do While ws.QueryTables.Count > 0
        ws.QueryTables(1).Delete
    Loop

    Do While ws.ListObjects.Count > 0
        ws.ListObjects(1).Unlist
    Loop

    ws.Cells.Clear
End Sub

'=============================================================================
' modUi
'=============================================================================


'--- Buttons ------------------------------------------------------------------

Public Sub RunExport()
    Dim ok As Boolean
    Dim message As String

    On Error GoTo Unexpected

    LogLine "=== Export started ==="
    Status "Starting..."

    ok = RunExportFlow(message)
    Finish ok, message
    Exit Sub

Unexpected:
    ReportUnexpected Err.Number, Err.Description
End Sub

Public Sub TestToken()
    Dim ok As Boolean
    Dim message As String

    On Error GoTo Unexpected

    LogLine "=== Token check started ==="

    ok = CheckToken(message)
    Finish ok, message
    Exit Sub

Unexpected:
    ReportUnexpected Err.Number, Err.Description
End Sub

Private Sub Finish(ByVal ok As Boolean, ByVal message As String)
    ClearStatus
    LogLine IIf(ok, "SUCCESS. ", "STOPPED. ") & Replace$(message, vbLf, " ")
    SetResult message, ok

    MsgBox message, IIf(ok, vbInformation, vbExclamation), "GMWO export"
End Sub

' Takes the error details as arguments because the calls below can reset Err.
Private Sub ReportUnexpected(ByVal errNumber As Long, ByVal errDescription As String)
    ClearStatus
    LogLine "UNEXPECTED ERROR " & errNumber & ": " & errDescription
    SetResult "Unexpected error: " & errDescription, False
    MsgBox "Something went wrong that this workbook was not expecting." & vbLf & vbLf & _
           "Nothing has been damaged. Please try again." & vbLf & vbLf & _
           "If it keeps happening, send the " & SHEET_LOG & " sheet to your Oxford " & _
           "Economics contact - it records what happened just before this." & vbLf & vbLf & _
           "Technical detail: error " & errNumber & ", " & errDescription, _
           vbCritical, "GMWO export"
End Sub

' Users rely on this before sharing the file, so it must say when the token is still there.
Public Sub ClearToken()
    If Not SetCfgValue("cfg_AccessToken", vbNullString) Then
        LogLine "Access token NOT cleared - the cfg_AccessToken cell could not be written"
        MsgBox "Your access token could NOT be removed - it is still in this workbook." & vbLf & vbLf & _
               "Do not send this file to anyone until it is gone." & vbLf & vbLf & _
               "You can clear the Access token box on the " & SHEET_CONFIG & " sheet by " & _
               "hand, or ask whoever sent you this file for a fresh copy.", _
               vbCritical, "GMWO export"
        Exit Sub
    End If

    LogLine "Access token cleared"
    MsgBox "Your access token has been removed from this workbook." & vbLf & vbLf & _
           "Save the file now to keep it that way.", _
           vbInformation, "GMWO export"
End Sub

Public Sub ClearData()
    ClearSheet ThisWorkbook.Worksheets(SHEET_DATA)

    SetResult "Data sheet cleared.", True
    LogLine "Data sheet cleared"
End Sub

Public Sub ClearLog()
    Dim ws As Worksheet
    Dim lastRow As Long

    Set ws = ThisWorkbook.Worksheets(SHEET_LOG)
    lastRow = ws.Cells(ws.Rows.Count, 1).End(xlUp).Row
    If lastRow > 1 Then ws.Range(ws.Rows(2), ws.Rows(lastRow)).ClearContents
End Sub

'--- Progress and logging -----------------------------------------------------

Public Sub Status(ByVal text As String)
    Application.StatusBar = "GMWO export: " & text
    DoEvents
End Sub

Public Sub ClearStatus()
    Application.StatusBar = False
End Sub

' Writes the outcome to the Last run cell. Errors are ignored, because sheet protection
' can block this and that should not make a finished export look like a failure.
Public Sub SetResult(ByVal text As String, ByVal ok As Boolean)
    Dim cell As Range

    Set cell = NamedRange("cfg_Status")
    If cell Is Nothing Then Exit Sub

    On Error Resume Next
    cell.Value = Replace$(text, vbLf, " ")
    cell.Font.Color = IIf(ok, RGB(0, 110, 0), RGB(170, 0, 0))
    On Error GoTo 0
End Sub

' Appends a timestamped line to the Log sheet. A missing or protected Log sheet is
' ignored, so that logging cannot stop an export.
Public Sub LogLine(ByVal text As String)
    Dim ws As Worksheet
    Dim nextRow As Long

    On Error Resume Next
    Set ws = ThisWorkbook.Worksheets(SHEET_LOG)
    On Error GoTo 0
    If ws Is Nothing Then Exit Sub

    nextRow = ws.Cells(ws.Rows.Count, 1).End(xlUp).Row + 1
    If nextRow < 2 Then nextRow = 2

    On Error Resume Next
    ws.Cells(nextRow, 1).Value = Format$(Now, "yyyy-mm-dd hh:nn:ss")
    ' The apostrophe makes Excel store text, so a line starting with "=" is not a formula.
    ws.Cells(nextRow, 2).Value = "'" & Left$(text, 32000)
    On Error GoTo 0
End Sub

'=============================================================================
' modSelfTest
'=============================================================================


'--- Interactive entry points -------------------------------------------------

Public Sub SelfTest_BuildBody()
    Dim body As String
    Dim seriesCount As Long
    Dim usedSeriesTable As Boolean
    Dim source As String

    body = BuildRequestBody(seriesCount, usedSeriesTable)

    If usedSeriesTable Then
        source = "They come from the exact combinations table on the right of the " & _
                 SHEET_SELECTION & " sheet. The three lists on the left are not being used."
    Else
        source = "They come from the three lists on the left of the " & SHEET_SELECTION & _
                 " sheet - every indicator, crossed with every location and every transformation."
    End If

    LogLine "--- SelfTest_BuildBody: " & seriesCount & " series, nothing sent ---"
    LogLine body

    MsgBox "Your current selections add up to " & seriesCount & " series." & vbLf & vbLf & _
           source & vbLf & vbLf & _
           "Nothing was sent to Oxford Economics." & vbLf & vbLf & _
           "If that number is not what you expected, check your indicator and location codes on the " & _
           SHEET_SELECTION & " sheet before running a real export.", _
           vbInformation, "GMWO export"
End Sub

Public Sub SelfTest_ParseJson()
    Dim failures As Collection
    Set failures = New Collection

    LogLine "--- SelfTest_ParseJson ---"
    CheckJsonHandling failures

    Report failures
End Sub

Public Sub SelfTest_RunAll()
    Dim failures As Collection
    Set failures = New Collection

    LogLine "--- SelfTest_RunAll ---"
    RunAllChecks failures

    Report failures
End Sub

'--- Non-interactive entry point ----------------------------------------------

' Returns "" when every check passed, otherwise one line per failure.
Public Function SelfTest_RunAllQuiet() As String
    Dim failures As Collection

    Set failures = New Collection

    On Error GoTo Failed
    LogLine "--- SelfTest_RunAllQuiet ---"
    RunAllChecks failures

    SelfTest_RunAllQuiet = FailureLines(failures)
    Exit Function

Failed:
    SelfTest_RunAllQuiet = "Self-test raised error " & Err.Number & ": " & Err.Description
End Function

' The checks run by the "Check this workbook" button.
Private Sub RunAllChecks(ByRef failures As Collection)
    CheckJsonHandling failures
    CheckRequestBody failures
    CheckDownloadGuard failures
    CheckFileName failures
    CheckHeaderRowFormats failures
    CheckLocationList failures
    CheckConfigLock failures
    CheckCfgWrite failures
    CheckLogText failures
    CheckErrorMessages failures
End Sub

' Imports a sample csv with known contents and checks the Data sheet. Not run by a
' button, because it replaces the user's data. Returns "" when every check passed.
Public Function SelfTest_ImportCsvQuiet(ByVal filePath As String) As String
    Dim failures As Collection
    Dim ws As Worksheet

    Set failures = New Collection

    On Error GoTo Failed
    LogLine "--- SelfTest_ImportCsvQuiet: " & filePath & " ---"

    ImportCsv filePath
    Set ws = ThisWorkbook.Worksheets(SHEET_DATA)

    Check failures, "header row imported", CStr(ws.Range("A1").Value), "Location"
    Check failures, "row count", _
          CStr(ws.Cells(ws.Rows.Count, 1).End(xlUp).Row), "4"
    Check failures, "quoted field with commas stays in one cell", _
          CStr(ws.Range("D2").Value), "a, b, c"
    Check failures, "quoted indicator name with commas stays in one cell", _
          CStr(ws.Range("B3").Value), "Consumption, private, real, LCU"
    Check failures, "trailing column not shifted by embedded commas", _
          CStr(ws.Range("E2").Value), "D7BT@UK"

    CheckTrue failures, "108.4667 parsed as a decimal, not 1084667", _
          IsNumeric(ws.Range("C2").Value) And _
          Abs(CDbl(ws.Range("C2").Value) - 108.4667) < 0.00001

    Check failures, "no live query left behind", CStr(ws.QueryTables.Count), "0"

    ' Row 4 of the sample csv contains fields that Excel would import as formulas.
    CheckTrue failures, "an injected formula is not left as a formula", _
          Not ws.Range("B4").HasFormula
    Check failures, "an injected formula is kept as its own text", _
          CStr(ws.Range("B4").Value), "=1+1"
    CheckTrue failures, "an injected HYPERLINK is not left as a formula", _
          Not ws.Range("D4").HasFormula
    CheckTrue failures, "the HYPERLINK text is still readable in the cell", _
          InStr(1, CStr(ws.Range("D4").Value), "HYPERLINK", vbTextCompare) > 0
    CheckTrue failures, "a leading-plus field is not left as a formula", _
          Not ws.Range("E4").HasFormula
    ' Negative numbers also start with a symbol, but must stay numeric.
    CheckTrue failures, "a negative value is left alone, as a number", _
          IsNumeric(ws.Range("C4").Value) And _
          Abs(CDbl(ws.Range("C4").Value) - (-1.5)) < 0.00001

    Check failures, "no formulas anywhere on the sheet", CStr(FormulaCount(ws)), "0"

    ' Import the same file with and without a header row.
    CheckTrue failures, "row 1 is bold when the format has a header row", _
          CBool(ws.Range("A1").Font.Bold)

    ImportCsv filePath, False
    CheckTrue failures, "row 1 is left alone when the format has none", _
          Not CBool(ws.Range("A1").Font.Bold)

    SelfTest_ImportCsvQuiet = FailureLines(failures)
    Exit Function

Failed:
    SelfTest_ImportCsvQuiet = "Csv import raised error " & Err.Number & ": " & Err.Description
End Function

' Checks exporting from tblSeries. Returns "" when every check passed.
'
' Not run by a button, because it writes to tblSeries, which may hold the user's own
' selections. It stops if the table already has rows.
Public Function SelfTest_SeriesTableQuiet() As String
    Dim failures As Collection
    Dim lo As ListObject
    Dim fallbackTransformation As String
    Dim seriesSelection As String
    Dim seriesCount As Long
    Dim usedSeriesTable As Boolean
    Dim rowsBefore As Long
    Dim errNumber As Long
    Dim errDescription As String

    Set failures = New Collection
    rowsBefore = -1                      ' -1 means nothing has been written yet

    On Error GoTo Failed
    LogLine "--- SelfTest_SeriesTableQuiet ---"

    Set lo = FindTable("tblSeries")
    If lo Is Nothing Then
        SelfTest_SeriesTableQuiet = "tblSeries is missing from the " & SHEET_SELECTION & " sheet."
        Exit Function
    End If
    If lo.DataBodyRange Is Nothing Then
        SelfTest_SeriesTableQuiet = "tblSeries has no body row to write to."
        Exit Function
    End If
    If Application.CountA(lo.DataBodyRange) > 0 Then
        SelfTest_SeriesTableQuiet = "tblSeries already has rows, so this check did not run. " & _
            "It writes to that table and will not edit real selections."
        Exit Function
    End If

    seriesSelection = BuildSeriesSelection(seriesCount, usedSeriesTable)
    CheckTrue failures, "an empty tblSeries leaves the three lists in charge", Not usedSeriesTable

    fallbackTransformation = DefaultTransformation()
    rowsBefore = lo.ListRows.Count

    ' Row 1 leaves Transformation and ValueType blank, to test the defaults.
    lo.DataBodyRange.Cells(1, 1).Value = "GDP"
    lo.DataBodyRange.Cells(1, 2).Value = "UK"

    ' Row 2 has its own Transformation.
    lo.ListRows.Add
    lo.DataBodyRange.Cells(2, 1).Value = "CPI"
    lo.DataBodyRange.Cells(2, 2).Value = "GERMANY"
    lo.DataBodyRange.Cells(2, 3).Value = "DY"

    seriesSelection = BuildSeriesSelection(seriesCount, usedSeriesTable)
    LogLine "  tblSeries selection: " & seriesSelection

    Check failures, "tblSeries is used instead of the three lists", CStr(seriesCount), "2"
    CheckTrue failures, "and says so, which is what the client is told", usedSeriesTable
    CheckContains failures, "a blank Transformation falls back to the first one", seriesSelection, _
          "{""Indicator"":""GDP"",""Location"":""UK"",""Transformation"":""" & fallbackTransformation & """}"
    CheckContains failures, "a row's own Transformation is used", seriesSelection, _
          "{""Indicator"":""CPI"",""Location"":""GERMANY"",""Transformation"":""DY""}"
    CheckMissing failures, "a blank ValueType is omitted", seriesSelection, """ValueType"""
    Check failures, "the selection is a JSON array", _
          Left$(seriesSelection, 1) & Right$(seriesSelection, 1), "[]"

    RestoreSeriesTable lo, rowsBefore
    rowsBefore = -1

    SelfTest_SeriesTableQuiet = FailureLines(failures)
    Exit Function

Failed:
    ' Read Err before cleaning up: the On Error statements below reset it.
    errNumber = Err.Number
    errDescription = Err.Description

    If rowsBefore >= 0 Then
        On Error Resume Next
        RestoreSeriesTable lo, rowsBefore
        On Error GoTo 0
    End If

    SelfTest_SeriesTableQuiet = "Series table check raised error " & errNumber & ": " & errDescription
End Function

' Removes the added rows and clears the table. Only call this if tblSeries started empty.
Private Sub RestoreSeriesTable(ByVal lo As ListObject, ByVal rowsBefore As Long)
    Do While lo.ListRows.Count > rowsBefore
        lo.ListRows(lo.ListRows.Count).Delete
    Loop

    If Not lo.DataBodyRange Is Nothing Then lo.DataBodyRange.ClearContents
End Sub

' Runs a real export without showing any messages. Needs an access token and a network
' connection. Returns the outcome, starting with OK or FAILED.
Public Function LiveTest_RunExportQuiet() As String
    Dim message As String
    Dim ok As Boolean

    On Error GoTo Failed
    ok = RunExportFlow(message)
    LiveTest_RunExportQuiet = IIf(ok, "OK: ", "FAILED: ") & Replace$(message, vbLf, " ")
    Exit Function

Failed:
    LiveTest_RunExportQuiet = "FAILED: error " & Err.Number & " - " & Err.Description
End Function

'--- The checks ---------------------------------------------------------------

' Checks that downloads, which carry the access token, are refused unless they come from
' the base url's host over https. Refused downloads never touch the network.
Private Sub CheckDownloadGuard(ByRef failures As Collection)
    Dim expected As String
    Dim probeFile As String
    Dim message As String

    expected = UrlOrigin(CfgBaseUrl())

    Check failures, "origin of the base url", expected, "https://model.oxfordeconomics.com"
    Check failures, "origin drops the path", _
          UrlOrigin("https://model.oxfordeconomics.com/api/v1/operations/23614/artifact/abc"), _
          "https://model.oxfordeconomics.com"
    Check failures, "text that is not a url has no origin", _
          UrlOrigin("not a url at all"), ""
    CheckTrue failures, "a host smuggled in as url credentials does not match", _
          UrlOrigin("https://model.oxfordeconomics.com@evil.example/x") <> expected
    CheckTrue failures, "plain http does not match https", _
          UrlOrigin("http://model.oxfordeconomics.com/api") <> expected

    ' An example of a genuine download address, which must be allowed.
    Check failures, "the genuine artifact url is allowed through", _
          UrlOrigin("https://model.oxfordeconomics.com/api/v1/operations/23614/artifact/411cece1-104f-415e-aac9-1f7d740dac26"), _
          expected

    ' The same checks through HttpDownloadToFile itself.
    probeFile = ThisWorkbook.Path & "\gmwo-download-guard-check.tmp"

    message = HttpDownloadToFile("https://evil.example/artifact/1", probeFile)
    CheckTrue failures, "download from another host is refused", Len(message) > 0
    CheckTrue failures, "refused download writes no file", Len(Dir$(probeFile)) = 0

    message = HttpDownloadToFile("https://model.oxfordeconomics.com@evil.example/a", probeFile)
    CheckTrue failures, "download from a credentials-in-url host is refused", Len(message) > 0
    CheckTrue failures, "that refusal writes no file either", Len(Dir$(probeFile)) = 0

    ' https is checked separately, because an http download would match an http base url.
    CheckTrue failures, "the base url this workbook ships with is https", _
          IsHttpsUrl(CfgBaseUrl())
    CheckTrue failures, "plain http is not accepted as https", _
          Not IsHttpsUrl("http://model.oxfordeconomics.com/api")
    CheckTrue failures, "a host with no scheme at all is not accepted as https", _
          Not IsHttpsUrl("model.oxfordeconomics.com/api")
    CheckTrue failures, "text that is not a url is not accepted as https", _
          Not IsHttpsUrl("not a url at all")
    CheckTrue failures, "a scheme that merely begins with https is not accepted", _
          Not IsHttpsUrl("httpsx://model.oxfordeconomics.com")

    ' Creates a request without sending it.
    CheckTrue failures, "requests carrying the token do not follow redirects", _
          Not CBool(OpenRequest("GET", "https://model.oxfordeconomics.com/api", 120000).Option(6))
End Sub

Private Sub CheckFileName(ByRef failures As Collection)
    Check failures, "an ordinary artifact name is left alone", _
          SafeFileName("series-2020-2023_Oct23_1 25yr.csv"), _
          "series-2020-2023_Oct23_1 25yr.csv"
    Check failures, "a relative path cannot escape the output folder", _
          SafeFileName("..\..\evil.csv"), ".._.._evil.csv"
    Check failures, "an absolute path cannot be smuggled in", _
          SafeFileName("C:\Windows\System32\evil.csv"), _
          "C__Windows_System32_evil.csv"
    Check failures, "a UNC path cannot be smuggled in", _
          SafeFileName("\\server\share\evil.csv"), "__server_share_evil.csv"

    ' Files are always saved as .csv.
    Check failures, "another spreadsheet extension is not trusted", _
          SafeFileName("quarterly.xlsx"), "quarterly.xlsx.csv"
    Check failures, "an executable extension is not trusted", _
          SafeFileName("update.exe"), "update.exe.csv"
    Check failures, "no extension at all gets one", _
          SafeFileName("series"), "series.csv"
    Check failures, "the extension check ignores case", _
          SafeFileName("SERIES.CSV"), "SERIES.CSV"
    Check failures, "an empty name falls back to a usable one", _
          SafeFileName(""), "gmwo-export.csv"
End Sub

Private Sub CheckHeaderRowFormats(ByRef failures As Collection)
    CheckTrue failures, "Classic_h has no header row", _
          Not FormatHasHeaderRow("Classic_h")
    CheckTrue failures, "the format name is matched whatever its case", _
          Not FormatHasHeaderRow("classic_h")
    CheckTrue failures, "Classic_v is not caught by the Classic_h test", _
          FormatHasHeaderRow("Classic_v")
    CheckTrue failures, "Default has a header row", _
          FormatHasHeaderRow("Default")

    CheckTrue failures, "an unrecognised format is assumed to have one", _
          FormatHasHeaderRow("SomethingTheApiAddedLater")
End Sub

' Checks the Location dropdowns and the list of codes behind them (loc_Codes, on the
' Start here sheet). Without that list, users may be unable to enter any location.
Private Sub CheckLocationList(ByRef failures As Collection)
    Dim codes As Range
    Dim locations As ListObject
    Dim series As ListObject

    Set codes = NamedRange("loc_Codes")
    If codes Is Nothing Then
        Fail failures, "the location code list (loc_Codes) is missing from this workbook"
        Exit Sub
    End If

    ' Not an exact count, because the model's list of locations can grow.
    CheckTrue failures, "the location code list is populated", Application.CountA(codes) > 50

    Set locations = FindTable("tblLocations")
    If locations Is Nothing Then
        Fail failures, "tblLocations is missing, so its dropdown cannot be checked"
    Else
        Check failures, "the Location list only accepts those codes", _
              ValidationSource(locations.Range.Cells(2, 1)), "=loc_Codes"
    End If

    Set series = FindTable("tblSeries")
    If series Is Nothing Then
        Fail failures, "tblSeries is missing, so its Location column cannot be checked"
    Else
        Check failures, "the exact combinations table checks Location the same way", _
              ValidationSource(series.ListColumns("Location").DataBodyRange.Cells(1, 1)), "=loc_Codes"
    End If
End Sub

' The source of a cell's dropdown list, or "" when it has none.
Private Function ValidationSource(ByVal cell As Range) As String
    On Error Resume Next
    ValidationSource = cell.Validation.Formula1
    On Error GoTo 0
End Function

' Checks that the API base URL cell is locked, because it decides where the access token
' is sent. This fails if someone has unprotected the Config sheet, even on purpose.
Private Sub CheckConfigLock(ByRef failures As Collection)
    Dim ws As Worksheet
    Dim baseUrl As Range

    Set ws = ThisWorkbook.Worksheets(SHEET_CONFIG)
    CheckTrue failures, "the Config sheet is protected", ws.ProtectContents

    Set baseUrl = NamedRange("cfg_BaseUrl")
    If baseUrl Is Nothing Then
        Fail failures, "cfg_BaseUrl is missing, so its lock cannot be checked"
        Exit Sub
    End If
    CheckTrue failures, "the API base URL cell is locked", CBool(baseUrl.Locked)

    ' These must stay unlocked: the user or the code writes to them.
    CheckTrue failures, "the access token cell is still editable", _
          Not CBool(NamedRange("cfg_AccessToken").Locked)
    CheckTrue failures, "the forecast path cell is still editable", _
          Not CBool(NamedRange("cfg_ForecastPath").Locked)
    CheckTrue failures, "the output folder cell is still editable", _
          Not CBool(NamedRange("cfg_OutputFolder").Locked)
    CheckTrue failures, "the status cell the code writes to is still editable", _
          Not CBool(NamedRange("cfg_Status").Locked)
End Sub

' Checks that SetCfgValue reports whether a write worked, which ClearToken relies on.
' Uses cfg_Status, because a check must never overwrite the user's token.
Private Sub CheckCfgWrite(ByRef failures As Collection)
    Dim before As String

    CheckTrue failures, "writing a cfg cell that does not exist reports failure", _
          Not SetCfgValue("cfg_NoSuchCellExists", "x")

    If NamedRange("cfg_Status") Is Nothing Then
        Fail failures, "cfg_Status is missing, so the write-back check cannot run"
        Exit Sub
    End If

    before = CfgValue("cfg_Status")

    CheckTrue failures, "writing a cfg cell that does exist reports success", _
          SetCfgValue("cfg_Status", "self-test write")
    Check failures, "and the value reached the cell", _
          CfgValue("cfg_Status"), "self-test write"

    CheckTrue failures, "clearing a cfg cell reports success", _
          SetCfgValue("cfg_Status", vbNullString)
    Check failures, "and leaves it empty, which is what ClearToken relies on", _
          CfgValue("cfg_Status"), ""

    SetCfgValue "cfg_Status", before
End Sub

' Checks that log lines starting with "=" are stored as text, not read as formulas.
Private Sub CheckLogText(ByRef failures As Collection)
    Dim ws As Worksheet

    Set ws = ThisWorkbook.Worksheets(SHEET_LOG)

    LogLine "=== self-test heading ==="
    Check failures, "a log heading beginning with = is kept", _
          CStr(ws.Cells(ws.Rows.Count, 1).End(xlUp).Offset(0, 1).Value), "=== self-test heading ==="

    LogLine "=1+1"
    Check failures, "a formula-shaped log line is kept as text", _
          CStr(ws.Cells(ws.Rows.Count, 1).End(xlUp).Offset(0, 1).Value), "=1+1"
End Sub

Private Sub CheckErrorMessages(ByRef failures As Collection)
    Dim res As HttpResult

    res.Status = 400
    res.Body = "Input forecast not found: /example/path"
    CheckContains failures, "a forecast that is not found points to the path", _
                  Describe("The export request", res), "Forecast path"
    CheckContains failures, "a forecast that is not found points to the token", _
                  Describe("The export request", res), "could be your access token"

    res.Body = "Invalid transformations: ZZ"
    CheckMissing failures, "another bad request does not blame the token", _
                 Describe("The export request", res), "access token"
End Sub

Private Sub CheckJsonHandling(ByRef failures As Collection)
    Dim postResponse As String
    Dim awaitResponse As String

    ' Example responses taken from export/export.ipynb.
    postResponse = "{""Artifacts"": [], ""Resources"": [], ""Id"": ""23614""," & _
        " ""CreatedAt"": ""2023-10-16T10:30:14.22+00:00"", ""StartedAt"": null," & _
        " ""CompletedAt"": null, ""Status"": ""Queued"", ""Duration"": null," & _
        " ""FailureReason"": null, ""Name"": null}"

    awaitResponse = "{""Artifacts"": [{""Id"": ""411cece1-104f-415e-aac9-1f7d740dac26""," & _
        " ""Filename"": ""series-2020-2023_Oct23_1 25yr.csv"", ""Type"": ""text/csv""," & _
        " ""DownloadUrl"": ""https://model.oxfordeconomics.com/api/v1/operations/23614/artifact/411cece1-104f-415e-aac9-1f7d740dac26""}]," & _
        " ""Resources"": [{""Id"": ""2198fad7-c646-43f7-b81c-f86dd4eea113""," & _
        " ""Path"": ""/oxford-economics/releases/GEM/Oct23_1 25yr"", ""Version"": 0, ""Role"": ""Input""}]," & _
        " ""Id"": ""23614"", ""CreatedAt"": ""2023-10-16T10:30:14.22+00:00""," & _
        " ""Status"": ""Succeeded"", ""Duration"": 35151, ""FailureReason"": null, ""Name"": null}"

    Check failures, "operation id from the POST response", _
          JsonScalar(postResponse, "Id"), "23614"
    Check failures, "status from the POST response", _
          JsonScalar(postResponse, "Status"), "Queued"
    Check failures, "null reads as empty", _
          JsonScalar(postResponse, "FailureReason"), ""
    Check failures, "numeric value", _
          JsonScalar(awaitResponse, "Duration"), "35151"
    Check failures, "status from the await response", _
          JsonScalar(awaitResponse, "Status"), "Succeeded"
    Check failures, "artifact filename", _
          JsonScalar(awaitResponse, "Filename"), "series-2020-2023_Oct23_1 25yr.csv"
    Check failures, "artifact download url", _
          JsonScalar(awaitResponse, "DownloadUrl"), _
          "https://model.oxfordeconomics.com/api/v1/operations/23614/artifact/411cece1-104f-415e-aac9-1f7d740dac26"
    Check failures, "absent key reads as empty", _
          JsonScalar(awaitResponse, "NoSuchKey"), ""
    Check failures, "a longer key is not matched by a shorter one", _
          JsonScalar("{""ForecastId"": ""nope"", ""Id"": ""yes""}", "Id"), "yes"

    ' JsonScalar ignores nesting, so in an /await response "Id" is the artifact's id.
    ' modExport only reads the operation id from the POST response.
    Check failures, "await ""Id"" is the artifact id, by design", _
          JsonScalar(awaitResponse, "Id"), "411cece1-104f-415e-aac9-1f7d740dac26"

    Check failures, "unescapes quotes and backslashes", _
          JsonScalar("{""X"":""a\""b\\c""}", "X"), "a""b\c"
    Check failures, "escapes quotes and backslashes", _
          JsonEscape("a""b\c"), "a\""b\\c"
    Check failures, "escapes newlines", _
          JsonEscape("a" & vbCrLf & "b"), "a\nb"
    Check failures, "leaves an ordinary forecast path alone", _
          JsonEscape("/oxford-economics/releases/Global Economic Model/Jul26_2 25yr"), _
          "/oxford-economics/releases/Global Economic Model/Jul26_2 25yr"
End Sub

' Checks the request built from the workbook's current settings and selections.
Private Sub CheckRequestBody(ByRef failures As Collection)
    Dim body As String
    Dim seriesCount As Long
    Dim usedSeriesTable As Boolean       ' checked in SelfTest_SeriesTableQuiet instead
    Dim indicators As Collection
    Dim locations As Collection
    Dim transformations As Collection
    Dim t As Long

    Set indicators = TableColumn("tblIndicators", "Indicator")
    Set locations = TableColumn("tblLocations", "Location")
    Set transformations = TableColumn("tblTransformations", "Transformation")

    body = BuildRequestBody(seriesCount, usedSeriesTable)
    LogLine "  body: " & body

    Check failures, "series count is indicators x locations x transformations", _
          CStr(seriesCount), CStr(indicators.Count * locations.Count * transformations.Count)

    ' Each indicator and location pair must appear once per transformation.
    For t = 1 To transformations.Count
        CheckContains failures, "transformation " & transformations(t) & " is in the request", _
              body, """Transformation"":""" & transformations(t) & """"
    Next t

    If transformations.Count > 1 And indicators.Count > 0 And locations.Count > 0 Then
        CheckTrue failures, "one indicator+location pair repeats per transformation", _
              CountOccurrences(body, """Indicator"":""" & indicators(1) & _
                                     """,""Location"":""" & locations(1) & """") _
              = transformations.Count
    End If

    CheckContains failures, "forecast path is sent", body, _
          """InputForecast"":""" & CfgValue("cfg_ForecastPath") & """"
    CheckContains failures, "range is sent", body, _
          """Range"":{""From"":""" & CfgValue("cfg_From") & _
          """,""To"":""" & CfgValue("cfg_To") & """}"
    CheckContains failures, "series selection is an array", body, """SeriesSelection"":["

    ' The name contains a timestamp, so only check that it is there.
    CheckContains failures, "operation name is sent", body, """OperationName"":"""

    If indicators.Count > 0 And locations.Count > 0 And transformations.Count > 0 Then
        CheckContains failures, "first series is well formed", body, _
              "{""Indicator"":""" & indicators(1) & _
              """,""Location"":""" & locations(1) & _
              """,""Transformation"":""" & transformations(1) & """}"
    End If

    ' Optional settings are left out when they match the API's defaults.
    If StrComp(CfgValue("cfg_Format"), "Default", vbTextCompare) = 0 Then
        CheckMissing failures, "Format omitted when Default", body, """Format"""
    End If
    If StrComp(CfgValue("cfg_ValueType"), "Variable", vbTextCompare) = 0 Then
        CheckMissing failures, "ValueType omitted when Variable", body, """ValueType"""
    End If
    If Not CfgBool("cfg_AnnualRollup") Then
        CheckMissing failures, "AnnualRollup omitted when false", body, """AnnualRollup"""
    End If

    Check failures, "body is a single JSON object", _
          Left$(body, 1) & Right$(body, 1), "{}"

    ' Checks that the wait between retries runs without an error.
    SleepResponsive 0
End Sub

'--- Assertions ---------------------------------------------------------------

Private Sub Check(ByRef failures As Collection, ByVal description As String, _
                  ByVal actual As String, ByVal expected As String)
    If actual = expected Then
        LogLine "  pass  " & description
    Else
        Fail failures, description & "  |  expected [" & expected & "]  got [" & actual & "]"
    End If
End Sub

Private Sub CheckTrue(ByRef failures As Collection, ByVal description As String, _
                      ByVal condition As Boolean)
    If condition Then
        LogLine "  pass  " & description
    Else
        Fail failures, description
    End If
End Sub

Private Sub CheckContains(ByRef failures As Collection, ByVal description As String, _
                          ByVal haystack As String, ByVal needle As String)
    If InStr(1, haystack, needle, vbBinaryCompare) > 0 Then
        LogLine "  pass  " & description
    Else
        Fail failures, description & "  |  did not find [" & needle & "]"
    End If
End Sub

Private Sub CheckMissing(ByRef failures As Collection, ByVal description As String, _
                         ByVal haystack As String, ByVal needle As String)
    If InStr(1, haystack, needle, vbBinaryCompare) = 0 Then
        LogLine "  pass  " & description
    Else
        Fail failures, description & "  |  unexpectedly found [" & needle & "]"
    End If
End Sub

' Number of formulas on a sheet. SpecialCells raises an error when there are none.
Private Function FormulaCount(ByVal ws As Worksheet) As Long
    Dim found As Range

    On Error Resume Next
    Set found = ws.UsedRange.SpecialCells(xlCellTypeFormulas)
    On Error GoTo 0

    If Not found Is Nothing Then FormulaCount = found.Cells.Count
End Function

Private Function CountOccurrences(ByVal haystack As String, ByVal needle As String) As Long
    Dim position As Long

    If Len(needle) = 0 Then Exit Function
    position = InStr(1, haystack, needle, vbBinaryCompare)
    Do While position > 0
        CountOccurrences = CountOccurrences + 1
        position = InStr(position + Len(needle), haystack, needle, vbBinaryCompare)
    Loop
End Function

Private Sub Fail(ByRef failures As Collection, ByVal text As String)
    failures.Add text
    LogLine "  FAIL  " & text
End Sub

' One failure per line, or "" when nothing failed.
Private Function FailureLines(ByVal failures As Collection) As String
    Dim i As Long

    For i = 1 To failures.Count
        FailureLines = FailureLines & failures(i) & vbLf
    Next i
End Function

Private Sub Report(ByRef failures As Collection)
    If failures.Count = 0 Then
        MsgBox "This workbook checked itself over and everything is working." & vbLf & vbLf & _
               "If an export is still failing, the problem is your access token, your forecast path, " & _
               "or the Oxford Economics service - not this file.", _
               vbInformation, "GMWO export"
    Else
        MsgBox failures.Count & " of this workbook's own checks failed." & vbLf & vbLf & _
               "Please ask whoever sent you this file for a fresh copy, and send them the " & _
               SHEET_LOG & " sheet.", _
               vbCritical, "GMWO export"
    End If
End Sub
