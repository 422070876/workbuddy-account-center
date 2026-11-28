' WorkBuddy account launcher - start PowerShell with NO console window.
' Usage: wscript.exe "launch-hidden.vbs" "<script.ps1>" [args...]
' Why: powershell.exe -WindowStyle Hidden still flashes a black console first,
'      and the console is what users see in the taskbar. Running it through
'      wscript with Run(...,0,...) allocates no console at all.
Option Explicit

Dim sh, fso, args, target, extra, i, ps, cmd
Set sh = CreateObject("WScript.Shell")
Set fso = CreateObject("Scripting.FileSystemObject")
Set args = WScript.Arguments

If args.Count = 0 Then
    MsgBox "Missing script path.", 16, "WorkBuddy Launcher"
    WScript.Quit 1
End If

target = args(0)
If Not fso.FileExists(target) Then
    target = fso.GetParentFolderName(WScript.ScriptFullName) & "\" & args(0)
End If
If Not fso.FileExists(target) Then
    MsgBox "Script not found: " & args(0), 16, "WorkBuddy Launcher"
    WScript.Quit 1
End If

extra = ""
For i = 1 To args.Count - 1
    extra = extra & " " & Quote(args(i))
Next

ps = sh.ExpandEnvironmentStrings("%SystemRoot%") & "\System32\WindowsPowerShell\v1.0\powershell.exe"
sh.CurrentDirectory = fso.GetParentFolderName(target)
cmd = """" & ps & """ -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File """ & target & """" & extra
sh.Run cmd, 0, False

Function Quote(s)
    If InStr(s, " ") > 0 Then
        Quote = """" & s & """"
    Else
        Quote = s
    End If
End Function
