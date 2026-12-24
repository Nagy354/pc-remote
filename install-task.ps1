# Installs PC Remote: copies it to Program Files, opens the firewall for the home
# network only, and starts it with Windows. Called by Install.bat and Uninstall.bat.
param([string]$User = "$env:USERDOMAIN\$env:USERNAME", [switch]$Remove, [switch]$Test, [switch]$Quiet, [switch]$Pause)
$ErrorActionPreference = 'Stop'

# Whatever goes wrong, say it and keep the window open
trap {
    Write-Host "It didn't work: $($_.Exception.Message)" -ForegroundColor Red
    Write-Host "(line $($_.InvocationInfo.ScriptLineNumber))"
    if ($Pause) { Read-Host 'Press Enter to close' | Out-Null }
    exit 1
}

# Ask for admin rights (needed for the firewall rule), and remember who it should run for
$me = New-Object Security.Principal.WindowsPrincipal ([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $me.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    $a = "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`" -User `"$User`" -Pause"
    if ($Remove) { $a += ' -Remove' }
    Start-Process powershell.exe -Verb RunAs -ArgumentList $a
    exit 0
}

$Name = 'PC Remote'
$Port = 8350
$Dir = Join-Path $env:ProgramFiles 'PCRemote'

# take away an older version first
Write-Host 'Working on it, this takes about a minute...'
if (Get-ScheduledTask -TaskName $Name -ErrorAction SilentlyContinue) {
    Stop-ScheduledTask -TaskName $Name
    Unregister-ScheduledTask -TaskName $Name -Confirm:$false
}
Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" | Where-Object { $_.CommandLine -like '*\PCRemote.ps1*' } |
    ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
Get-NetFirewallRule -DisplayName $Name -ErrorAction SilentlyContinue | Remove-NetFirewallRule
if ($Remove) {
    & (Join-Path $PSScriptRoot 'fix-address.ps1') -Undo
    if (Test-Path $Dir) { Remove-Item $Dir -Recurse -Force }
    Write-Host 'PC Remote is removed.' -ForegroundColor Green
    if ($Pause) { Read-Host 'Press Enter to close' | Out-Null }
    exit 0
}

New-Item -ItemType Directory -Force -Path $Dir | Out-Null
foreach ($f in 'PCRemote.ps1', 'page.html', 'setup.html', 'icon.png') {
    Copy-Item (Join-Path $PSScriptRoot $f) $Dir -Force
    Unblock-File (Join-Path $Dir $f)
}

New-NetFirewallRule -DisplayName $Name -Direction Inbound -Action Allow -Protocol TCP -LocalPort $Port -RemoteAddress LocalSubnet -Profile Any | Out-Null

# let the PC wake itself for "Sleep until" (Power options, Sleep, Allow wake timers)
powercfg.exe /setacvalueindex SCHEME_CURRENT SUB_SLEEP RTCWAKE 1 | Out-Null
powercfg.exe /setactive SCHEME_CURRENT | Out-Null

$line = "--headless powershell.exe -NoProfile -ExecutionPolicy Bypass -File `"$Dir\PCRemote.ps1`" -Port $Port"
if ($Test) { $line += ' -Test' }
$action = New-ScheduledTaskAction -Execute "$env:SystemRoot\System32\conhost.exe" -Argument $line
$trigger = New-ScheduledTaskTrigger -AtLogOn -User $User
$who = New-ScheduledTaskPrincipal -UserId $User -LogonType Interactive -RunLevel Limited
$set = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 99 -RestartInterval (New-TimeSpan -Minutes 1) -MultipleInstances IgnoreNew
Register-ScheduledTask -TaskName $Name -Action $action -Trigger $trigger -Principal $who -Settings $set | Out-Null
Start-ScheduledTask -TaskName $Name
Write-Host 'Installed. Waiting for it to start...'

$up = $false
foreach ($i in 1..40) {
    Start-Sleep -Milliseconds 500
    try { $r = Invoke-WebRequest "http://127.0.0.1:$Port/setup" -UseBasicParsing -TimeoutSec 5; if ($r.StatusCode -eq 200) { $up = $true; break } } catch { }
}
if (-not $up) { throw "PC Remote is installed but did not start. See %LOCALAPPDATA%\PCRemote\remote.log. Last result: $((Get-ScheduledTaskInfo -TaskName $Name).LastTaskResult)" }
Write-Host 'PC Remote is running and starts with Windows.' -ForegroundColor Green
Write-Host 'Scan the QR code in your browser with your phone.'
if (-not $Quiet) { explorer.exe "http://127.0.0.1:$Port/setup" }
if ($Pause) { Read-Host 'Press Enter to close' | Out-Null }
exit 0
