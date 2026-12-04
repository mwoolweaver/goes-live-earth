Option Explicit

Dim Shell, Fso, PowerShellPath, ScriptFolder, ScriptPath, Command, Argument, ExitCode
Set Shell = CreateObject("WScript.Shell")
Set Fso = CreateObject("Scripting.FileSystemObject")

PowerShellPath = Shell.ExpandEnvironmentStrings("%SystemRoot%") & _
    "\System32\WindowsPowerShell\v1.0\powershell.exe"

' update_earth.ps1 is expected in the same folder as this launcher, so the two
' can live anywhere together. WScript.ScriptFullName is this file's own path.
ScriptFolder = Left(WScript.ScriptFullName, InStrRev(WScript.ScriptFullName, "\"))
ScriptPath = ScriptFolder & "update_earth.ps1"

If Not Fso.FileExists(ScriptPath) Then
    LogLauncherError "update_earth.ps1 was not found next to the launcher: " & ScriptPath
    WScript.Quit 1
End If

Command = Quote(PowerShellPath) & _
    " -NoProfile -NonInteractive -ExecutionPolicy Bypass -File " & Quote(ScriptPath)

' Every argument passes through unchanged (for example -Login). Login-time
' readiness is handled inside the PowerShell script, which waits for the desktop
' instead of sleeping for a fixed time here.
For Each Argument In WScript.Arguments
    Command = Command & " " & Quote(CStr(Argument))
Next

On Error Resume Next
ExitCode = Shell.Run(Command, 0, True)
If Err.Number <> 0 Then
    LogLauncherError "Could not start update_earth.ps1: " & Err.Description
    WScript.Quit 1
End If
On Error GoTo 0

WScript.Quit ExitCode

' The launcher runs hidden, so a failure before PowerShell starts would otherwise
' leave no trace. Append it to the same log the script uses.
Sub LogLauncherError(Message)
    Dim LogFolder, Stream
    On Error Resume Next
    LogFolder = ScriptFolder & "logs"
    If Not Fso.FolderExists(LogFolder) Then Fso.CreateFolder LogFolder
    Set Stream = Fso.OpenTextFile(LogFolder & "\update.log", 8, True)
    Stream.WriteLine Now & " [LAUNCHER] " & Message
    Stream.Close
    On Error GoTo 0
End Sub

Function Quote(Value)
    Quote = """" & Replace(CStr(Value), """", """""") & """"
End Function
