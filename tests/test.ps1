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
$t = Invoke-RestMethod "${b}timer/shutdown/3600/force" -Method Post
Check 'timer' ($t.stage -eq 'timer' -and $t.left -gt 3590 -and $t.left -le 3600)
Check 'cancel the timer' ((Invoke-RestMethod "${b}cancel" -Method Post).stage -eq 'idle')
$t = Invoke-RestMethod "${b}sleep-until/7200" -Method Post
Check 'sleep until' ($t.stage -eq 'counting' -and $t.action -eq 'sleep' -and $t.wake -gt 7190)
$null = Invoke-RestMethod "${b}cancel" -Method Post
$null = Invoke-RestMethod "${b}sleep" -Method Post
$null = Invoke-RestMethod "${b}now" -Method Post
Start-Sleep 5
$log = Get-Content "$env:LOCALAPPDATA\PCRemote\remote.log" -Raw
$log
Check 'would have gone to sleep' ($log -match 'going to sleep')
Check 'no errors in the log' ($log -notmatch 'error')
function Checks { @(Get-NetIPInterface -AddressFamily IPv4 -PolicyStore ActiveStore | Sort-Object ifIndex | ForEach-Object { "$($_.ifIndex)=$($_.DadTransmits)" }) -join ' ' }
$before = Checks
& powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$root\fix-address.ps1" -NoRenew
Check 'turns the address check off' ($LASTEXITCODE -eq 0 -and (Checks) -ne $before -and (Checks) -match '=0')
"$before -> $(Checks)"
$task = Get-ScheduledTask -TaskName 'PC Remote address' -ErrorAction SilentlyContinue
Check 'the task that keeps it off' (@($task.Triggers).Count -eq 2 -and $task.Principal.UserId -eq 'SYSTEM')

# Turn the check back on, like Windows does, and let the task put it right
$card = (Import-Csv "$env:ProgramFiles\PCRemote\address-check.csv" | Select-Object -First 1).Card
$card = Get-NetAdapter | Where-Object { "$($_.InterfaceGuid)" -eq $card }
Set-NetIPInterface -InterfaceIndex $card.ifIndex -AddressFamily IPv4 -DadTransmits 3
Start-ScheduledTask -TaskName 'PC Remote address'
foreach ($i in 1..30) { Start-Sleep 1; if ((Get-NetIPInterface -InterfaceIndex $card.ifIndex -AddressFamily IPv4).DadTransmits -eq 0) { break } }
Check 'the task turns it off again' ((Get-NetIPInterface -InterfaceIndex $card.ifIndex -AddressFamily IPv4).DadTransmits -eq 0)
Get-Content "$env:ProgramFiles\PCRemote\address.log" -ErrorAction SilentlyContinue

# What a card restart does to the setting, tried on the virtual card (the real one is our connection)
$v = Get-NetAdapter -Name 'vEthernet*' | Select-Object -First 1
if ($v) {
    foreach ($how in 'cmdlet', 'netsh') {
        if ($how -eq 'cmdlet') { Set-NetIPInterface -InterfaceIndex $v.ifIndex -AddressFamily IPv4 -DadTransmits 0 }
        else { netsh.exe interface ipv4 set interface $v.ifIndex dadtransmits=0 store=persistent | Out-Null }
        Disable-NetAdapter -Name $v.Name -Confirm:$false; Start-Sleep 2; Enable-NetAdapter -Name $v.Name -Confirm:$false; Start-Sleep 5
        "after a restart of $($v.Name), set with ${how}: $((Get-NetIPInterface -InterfaceAlias $v.Name -AddressFamily IPv4).DadTransmits)"
    }
    Set-NetIPInterface -InterfaceAlias $v.Name -AddressFamily IPv4 -DadTransmits 3
}

& powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$root\fix-address.ps1" -NoRenew
& powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$root\install-task.ps1" -Remove
Check 'uninstalling removes the task' (-not (Get-ScheduledTask -TaskName 'PC Remote address' -ErrorAction SilentlyContinue))
Check 'uninstalling turns it back on' ((Checks) -eq $before)
Check 'uninstalls' (-not (Get-ScheduledTask -TaskName 'PC Remote' -ErrorAction SilentlyContinue) -and -not (Test-Path "$env:ProgramFiles\PCRemote"))
exit $bad
