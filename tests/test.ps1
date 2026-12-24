# Checks PC Remote on Windows: installs it for real, but in test mode, so nothing shuts down.
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot
$bad = 0
function Check($name, $ok) { if ($ok) { "OK    $name" } else { "FAIL  $name"; $script:bad++ } }

& powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$root\install-task.ps1" -Test -Quiet
Check 'installs and starts' ($LASTEXITCODE -eq 0)
$url = (Invoke-RestMethod 'http://127.0.0.1:8350/setup.json').url
$b = 'http://127.0.0.1:8350' + ([Uri]$url).AbsolutePath
Check 'link for the phone' ($url -match '^http://[\d.]+:8350/[a-z0-9]{16}/$')
Check 'answers on the network address' ((Invoke-RestMethod "${url}state").stage -eq 'idle')
Check 'firewall rule' ((Get-NetFirewallRule -DisplayName 'PC Remote').Enabled -eq 'True')
Check 'countdown' ((Invoke-RestMethod "${b}shutdown" -Method Post).stage -eq 'counting')
Start-Sleep 2
Check 'still counting' ((Invoke-RestMethod "${b}state").left -lt 30)
Check 'cancel' ((Invoke-RestMethod "${b}cancel" -Method Post).stage -eq 'idle')
$null = Invoke-RestMethod "${b}sleep" -Method Post
$null = Invoke-RestMethod "${b}now" -Method Post
Start-Sleep 5
$log = Get-Content "$env:LOCALAPPDATA\PCRemote\remote.log" -Raw
$log
Check 'would have gone to sleep' ($log -match 'going to sleep')
Check 'no errors in the log' ($log -notmatch 'error')
& powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$root\install-task.ps1" -Remove
Check 'uninstalls' (-not (Get-ScheduledTask -TaskName 'PC Remote' -ErrorAction SilentlyContinue) -and -not (Test-Path "$env:ProgramFiles\PCRemote"))
exit $bad
