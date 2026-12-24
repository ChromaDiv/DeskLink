# Sets up DeskLink on a Windows PC; run by the Mac app over SSH, as an administrator.
# Compiles desklink.cs with Windows' own compiler and registers a task that only runs while someone is connected.
$ErrorActionPreference = 'Stop'
trap { [Console]::Error.WriteLine("desklink: $_"); exit 1 }
$me = New-Object Security.Principal.WindowsPrincipal ([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $me.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { throw 'Sign in as an administrator of this PC to set it up.' }

# The task runs as the system, so only administrators may ever write here.
$dir = "$env:ProgramData\DeskLink"
New-Item -ItemType Directory -Force $dir | Out-Null
icacls $dir /setowner '*S-1-5-32-544' /T /C /Q | Out-Null
icacls $dir /reset /T /C /Q | Out-Null
icacls $dir /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' '*S-1-5-32-545:(OI)(CI)RX' /Q | Out-Null
if ($LASTEXITCODE) { throw "Could not protect $dir" }
Get-ChildItem $dir -Filter '*.old' | Remove-Item -Force -ErrorAction SilentlyContinue

$net = "$env:SystemRoot\Microsoft.NET"
$csc = "$net\Framework64\v4.0.30319\csc.exe"
if (-not (Test-Path $csc)) { throw 'This Windows has no .NET Framework 4. DeskLink needs 64-bit Windows 10 or 11.' }
# Without this, Windows on ARM would run the program as an emulated x64 one.
$manifest = "$PSScriptRoot\desklink.manifest"
Set-Content -Encoding utf8 $manifest @'
<?xml version="1.0" encoding="utf-8"?>
<assembly manifestVersion="1.0" xmlns="urn:schemas-microsoft-com:asm.v1">
  <application xmlns="urn:schemas-microsoft-com:asm.v3"><windowsSettings>
    <supportedArchitectures xmlns="http://schemas.microsoft.com/SMI/2024/WindowsSettings">amd64 arm64</supportedArchitectures>
  </windowsSettings></application>
</assembly>
'@
$new = "$dir\desklink.new.exe"
$out = & $csc /nologo /optimize+ /unsafe /codepage:65001 /platform:anycpu /target:exe "/win32manifest:$manifest" "/out:$new" /r:Microsoft.CSharp.dll /r:System.Windows.Forms.dll /r:System.Drawing.dll "$PSScriptRoot\desklink.cs"
if ($LASTEXITCODE) { throw "Compiling failed. $($out | Select-Object -First 3)" }
& $new selftest
if ($LASTEXITCODE) { throw 'The self-test failed.' }
$exe = "$dir\desklink.exe"
if (Test-Path $exe) { Move-Item -Force $exe "$dir\$([guid]::NewGuid()).old" } # it may be running
Move-Item $new $exe

$act = New-ScheduledTaskAction -Execute $exe -Argument 'broker $(Arg0)'
$set = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -MultipleInstances Parallel -ExecutionTimeLimit (New-TimeSpan -Minutes 1)
$sys = New-ScheduledTaskPrincipal -UserId 'S-1-5-18' -LogonType ServiceAccount -RunLevel Highest
Register-ScheduledTask -TaskName DeskLink -Action $act -Settings $set -Principal $sys -Description 'Shows this screen in DeskLink on a Mac. Runs only when an administrator connects over SSH.' -Force | Out-Null
Write-Output "DeskLink is ready on $env:COMPUTERNAME."
