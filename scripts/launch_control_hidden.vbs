Option Explicit
Dim fso, shell, scriptDir, rootDir, pyExe, agentScript, cfgFile, logsDir, logFile, cmd

Set fso = CreateObject("Scripting.FileSystemObject")
Set shell = CreateObject("WScript.Shell")

scriptDir = fso.GetParentFolderName(WScript.ScriptFullName)
rootDir = fso.GetParentFolderName(scriptDir)
pyExe = fso.BuildPath(rootDir, ".venv\Scripts\python.exe")
agentScript = fso.BuildPath(rootDir, "scripts\input_agent.py")
cfgFile = fso.BuildPath(rootDir, "control.json")
logsDir = fso.BuildPath(rootDir, "logs")
logFile = fso.BuildPath(logsDir, "control_launch.log")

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

If Not fso.FileExists(pyExe) Then
    WriteLog "ERROR: .venv python not found at " & pyExe
    WScript.Quit 1
End If
If Not fso.FileExists(agentScript) Then
    WriteLog "ERROR: input_agent.py not found at " & agentScript
    WScript.Quit 1
End If
If Not fso.FileExists(cfgFile) Then
    WriteLog "ERROR: control.json not found at " & cfgFile
    WScript.Quit 2
End If

cmd = """" & pyExe & """ """ & agentScript & """ --config """ & cfgFile & """"
WScript.Quit shell.Run(cmd, 0, True)
