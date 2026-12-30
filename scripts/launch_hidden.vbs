Option Explicit
Dim fso, shell, scriptDir, rootDir, go2rtcExe, cfgFile, cmd

Set fso = CreateObject("Scripting.FileSystemObject")
Set shell = CreateObject("WScript.Shell")

scriptDir = fso.GetParentFolderName(WScript.ScriptFullName)
rootDir = fso.GetParentFolderName(scriptDir)
go2rtcExe = fso.BuildPath(rootDir, "bin\go2rtc\go2rtc.exe")
cfgFile = fso.BuildPath(rootDir, "go2rtc.yaml")

If Not fso.FileExists(go2rtcExe) Then
    WScript.Quit 1
End If

shell.CurrentDirectory = rootDir
cmd = """" & go2rtcExe & """ -config """ & cfgFile & """"
' WindowStyle 0 = hidden, bWaitOnReturn = True so Task Scheduler monitors exit/crash
WScript.Quit shell.Run(cmd, 0, True)
