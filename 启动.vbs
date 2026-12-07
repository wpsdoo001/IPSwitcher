Option Explicit
' 无黑框启动器：以隐藏窗口方式拉起 PowerShell，脚本内部再自行请求管理员权限
Dim fso, sh, baseDir, psExe, cmdLine

Set fso = CreateObject("Scripting.FileSystemObject")
Set sh = CreateObject("WScript.Shell")

baseDir = fso.GetParentFolderName(WScript.ScriptFullName)
psExe = sh.ExpandEnvironmentStrings("%SystemRoot%") & "\System32\WindowsPowerShell\v1.0\powershell.exe"
If Not fso.FileExists(psExe) Then psExe = "powershell.exe"

cmdLine = """" & psExe & """ -NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File """ & baseDir & "\IPSwitcher.ps1"""

sh.Run cmdLine, 0, False