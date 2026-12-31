Option Explicit
Dim fso, shell, scriptDir, rootDir, go2rtcExe, cfgFile, logsDir, logFile, cmd

Set fso = CreateObject("Scripting.FileSystemObject")
Set shell = CreateObject("WScript.Shell")

scriptDir = fso.GetParentFolderName(WScript.ScriptFullName)
rootDir = fso.GetParentFolderName(scriptDir)
go2rtcExe = fso.BuildPath(rootDir, "bin\go2rtc\go2rtc.exe")
cfgFile = fso.BuildPath(rootDir, "go2rtc.yaml")
logsDir = fso.BuildPath(rootDir, "logs")
logFile = fso.BuildPath(logsDir, "launch.log")

shell.CurrentDirectory = rootDir

Sub WriteLog(msg)
    On Error Resume Next
    If Not fso.FolderExists(logsDir) Then
        fso.CreateFolder(logsDir)
    End If
    Dim ts
    Set ts = fso.OpenTextFile(logFile, 8, True)
    ts.WriteLine Now & " " & msg
    ts.Close
    On Error GoTo 0
End Sub

Function HasValidPassword(yamlPath)
    Dim ts, line, inApi, trimmed, colonPos, val, hashPos
    HasValidPassword = False
    If Not fso.FileExists(yamlPath) Then Exit Function
    On Error Resume Next
    Set ts = fso.OpenTextFile(yamlPath, 1, False)
    If Err.Number <> 0 Then Exit Function
    inApi = False
    Do Until ts.AtEndOfStream
        line = ts.ReadLine
        trimmed = Trim(line)
        If Left(line, 1) <> " " And Left(line, 1) <> vbTab And Left(trimmed, 1) <> "#" And trimmed <> "" Then
            If LCase(Left(trimmed, 4)) = "api:" Then
                inApi = True
            Else
                inApi = False
            End If
        ElseIf inApi And LCase(Left(trimmed, 9)) = "password:" Then
            colonPos = InStr(trimmed, ":")
            val = Trim(Mid(trimmed, colonPos + 1))
            hashPos = InStr(val, "#")
            If hashPos > 0 And Left(val, 1) <> """" Then
                val = Trim(Left(val, hashPos - 1))
            End If
            If Left(val, 1) = """" Then
                val = Mid(val, 2)
                If InStr(val, """") > 0 Then
                    val = Left(val, InStr(val, """") - 1)
                End If
            ElseIf Left(val, 1) = "'" Then
                val = Mid(val, 2)
                If InStr(val, "'") > 0 Then
                    val = Left(val, InStr(val, "'") - 1)
                End If
            End If
            val = Trim(val)
            If val <> "" And LCase(val) <> "change-me-now" Then
                HasValidPassword = True
            End If
            Exit Do
        End If
    Loop
    ts.Close
    On Error GoTo 0
End Function

If Not fso.FileExists(go2rtcExe) Then
    WriteLog "ERROR: go2rtc.exe not found at " & go2rtcExe
    WScript.Quit 1
End If

If Not fso.FileExists(cfgFile) Then
    WriteLog "ERROR: go2rtc.yaml not found at " & cfgFile
    WScript.Quit 2
End If

If Not HasValidPassword(cfgFile) Then
    WriteLog "ERROR: Refusing to start go2rtc with empty or placeholder api.password (change-me-now). Update go2rtc.yaml first."
    WScript.Quit 2
End If

' Launch verified local go2rtc directly (no boot-time auto-update).
cmd = """" & go2rtcExe & """ -config """ & cfgFile & """"
' WindowStyle 0 = hidden, bWaitOnReturn = True so Task Scheduler monitors exit/crash
WScript.Quit shell.Run(cmd, 0, True)
