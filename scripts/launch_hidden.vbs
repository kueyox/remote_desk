Option Explicit
Dim fso, shell, scriptDir, rootDir, go2rtcExe, cfgFile, updateScript, updateCmd, cmd

Set fso = CreateObject("Scripting.FileSystemObject")
Set shell = CreateObject("WScript.Shell")

scriptDir = fso.GetParentFolderName(WScript.ScriptFullName)
rootDir = fso.GetParentFolderName(scriptDir)
go2rtcExe = fso.BuildPath(rootDir, "bin\go2rtc\go2rtc.exe")
cfgFile = fso.BuildPath(rootDir, "go2rtc.yaml")
updateScript = fso.BuildPath(scriptDir, "auto_update.ps1")

shell.CurrentDirectory = rootDir

' Silently check GitHub for project code updates before launching go2rtc.
' Never blocks startup on failure/offline.
If fso.FileExists(updateScript) Then
    On Error Resume Next
    updateCmd = "powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File """ & updateScript & """"
    shell.Run updateCmd, 0, True
    On Error GoTo 0
End If

If Not fso.FileExists(go2rtcExe) Then
    WScript.Quit 1
End If

cmd = """" & go2rtcExe & """ -config """ & cfgFile & """"
' WindowStyle 0 = hidden, bWaitOnReturn = True so Task Scheduler monitors exit/crash
WScript.Quit shell.Run(cmd, 0, True)
