# For when the phone can't reach the PC because Windows refuses its own address.
#
# Windows checks that nobody else has an address before it uses it. Some routers look for the PC
# during that check, Windows takes that for another device, and drops the address:
# https://learn.microsoft.com/troubleshoot/windows-server/networking/event-4199-windows-client-cannot-get-ip-address-dhcp-server
# This turns the check off for the network cards in this PC and gets a new address. Windows turns
# the check back on when a card restarts, so a small task (-Keep) does it again on every connection.
# Uninstall.bat puts it all back. Called by "Fix the address.bat".
param([string]$Log = "$env:LOCALAPPDATA\PCRemote\remote.log", [switch]$Undo, [switch]$Keep, [switch]$NoRenew, [switch]$Pause)
$ErrorActionPreference = 'Stop'

trap {
    Write-Host "It didn't work: $($_.Exception.Message)" -ForegroundColor Red
    Write-Host "(line $($_.InvocationInfo.ScriptLineNumber))"
    if ($Pause) { Read-Host 'Press Enter to close' | Out-Null }
    exit 1
}

$me = New-Object Security.Principal.WindowsPrincipal ([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $me.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Start-Process powershell.exe -Verb RunAs -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`" -Log `"$Log`" -Pause"
    exit 0
}

$Dir = Join-Path $env:ProgramFiles 'PCRemote'
$Before = Join-Path $Dir 'address-check.csv'      # what it was, for Uninstall.bat
$Task = 'PC Remote address'
if ($Keep) { $Log = Join-Path $Dir 'address.log' }

function Say($text) {
    Write-Host $text
    if (Test-Path (Split-Path $Log)) { Add-Content -Path $Log -Value ("{0:yyyy-MM-dd HH:mm:ss}  fix: {1}" -f (Get-Date), $text) -ErrorAction SilentlyContinue }
}

function Get-Addresses($card) {
    @(Get-NetIPAddress -InterfaceIndex $card.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue)
}

function Show-Addresses($card) {
    $list = (Get-Addresses $card | ForEach-Object { "$($_.IPAddress) $($_.AddressState)" }) -join ', '
    if (-not $list) { $list = 'no address' }
    "$($card.Name): $list"
}

# An address the phone can use: Windows accepted it, and it came from the router (or was typed in)
function Get-GoodAddress($card) {
    Get-Addresses $card | Where-Object { "$($_.AddressState)" -eq 'Preferred' -and $_.IPAddress -notlike '169.254.*' } | Select-Object -First 1
}

function Wait-ForAddress($card, $seconds) {
    foreach ($i in 1..$seconds) {
        if (Get-GoodAddress $card) { return $true }
        Start-Sleep 1
    }
    return $false
}

function Stop-Check($card) {
    Set-NetIPInterface -InterfaceIndex $card.ifIndex -AddressFamily IPv4 -DadTransmits 0
    netsh.exe interface ipv4 set interface $card.ifIndex dadtransmits=0 store=persistent | Out-Null
}

function Get-Checks($card) {
    (Get-NetIPInterface -InterfaceIndex $card.ifIndex -AddressFamily IPv4 -PolicyStore ActiveStore).DadTransmits
}

function Test-Refused($card) {
    @(Get-Addresses $card | Where-Object { "$($_.AddressState)" -eq 'Duplicate' }).Count -gt 0
}

# Ask the router again. Only for a card that gets its address from the router.
function Update-Address($card) {
    if ("$((Get-NetIPInterface -InterfaceIndex $card.ifIndex -AddressFamily IPv4 -PolicyStore ActiveStore).Dhcp)" -ne 'Enabled') { return }
    ipconfig.exe /release "$($card.Name)" | Out-Null
    ipconfig.exe /renew "$($card.Name)" | Out-Null
}

# The task: runs when the Wi-Fi has just connected, and watches the address for a minute
if ($Keep) {
    if ((Test-Path $Log) -and (Get-Item $Log).Length -gt 200KB) { Get-Content $Log -Tail 500 | Set-Content "$Log.new"; Move-Item "$Log.new" $Log -Force }
    $mine = @(if (Test-Path $Before) { Import-Csv $Before | ForEach-Object { $_.Card } })
    $good = 0
    foreach ($i in 1..30) {
        $fine = $true
        foreach ($card in @(Get-NetAdapter | Where-Object { $_.Status -eq 'Up' -and $mine -contains "$($_.InterfaceGuid)" })) {
            try {
                if ((Get-Checks $card) -ne 0) { Stop-Check $card; Say "$($card.Name): Windows had turned the check on again, turned it off" }
                if (Test-Refused $card) { Say "refused, $(Show-Addresses $card)"; Update-Address $card; Say "now, $(Show-Addresses $card)" }
                if (-not (Get-GoodAddress $card)) { $fine = $false }
            } catch { $fine = $false }            # the card went away while we looked
        }
        if ($fine) { $good++ } else { $good = 0 }
        if ($good -ge 10) { break }
        Start-Sleep 2
    }
    exit 0
}

if ($Undo) {
    if (Get-ScheduledTask -TaskName $Task -ErrorAction SilentlyContinue) {
        Stop-ScheduledTask -TaskName $Task
        Unregister-ScheduledTask -TaskName $Task -Confirm:$false
    }
    if (Test-Path $Before) {
        foreach ($old in Import-Csv $Before) {
            $card = Get-NetAdapter -IncludeHidden | Where-Object { "$($_.InterfaceGuid)" -eq $old.Card } | Select-Object -First 1
            if ($card) {
                Set-NetIPInterface -InterfaceIndex $card.ifIndex -AddressFamily IPv4 -DadTransmits ([uint32]$old.Checks)
                netsh.exe interface ipv4 set interface $card.ifIndex "dadtransmits=$($old.Checks)" store=persistent | Out-Null
            }
        }
        Remove-Item $Before
        Say 'Windows checks new addresses again.'
    }
    exit 0
}

# Cards without IPv4 settings (a card that only feeds a virtual switch) can't have this problem
$ipv4 = @(Get-NetIPInterface -AddressFamily IPv4 -PolicyStore ActiveStore | ForEach-Object { $_.ifIndex })
$cards = @(Get-NetAdapter -Physical | Where-Object { $_.Status -eq 'Up' -and $ipv4 -contains $_.ifIndex })
if (-not $cards) {
    $way = @(Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue | ForEach-Object { $_.ifIndex })
    $cards = @(Get-NetAdapter | Where-Object { $_.Status -eq 'Up' -and $way -contains $_.ifIndex })
}
if (-not $cards) { throw 'This PC is not connected to any network. Connect the Wi-Fi first, then try again.' }

New-Item -ItemType Directory -Force -Path $Dir | Out-Null
$saved = @(if (Test-Path $Before) { Import-Csv $Before })
$allGood = $true
foreach ($card in $cards) {
    Say "before, $(Show-Addresses $card)"
    $checks = Get-Checks $card
    if (@($saved | ForEach-Object { $_.Card }) -notcontains "$($card.InterfaceGuid)") {
        $saved += [pscustomobject]@{ Card = "$($card.InterfaceGuid)"; Checks = $checks }
        $saved | Export-Csv $Before -NoTypeInformation
    }
    Stop-Check $card
    if ($NoRenew -or ((Get-GoodAddress $card) -and -not (Test-Refused $card))) { continue }

    Write-Host 'Getting a new address, this takes up to a minute...'
    Update-Address $card
    if (-not (Wait-ForAddress $card 15)) {
        Restart-NetAdapter -Name $card.Name
        $allGood = (Wait-ForAddress $card 60) -and $allGood
    }
    Say "after, $(Show-Addresses $card)"
}

# Do it again whenever Windows starts or the Wi-Fi connects (WLAN-AutoConfig event 8001)
$mine = Join-Path $Dir 'fix-address.ps1'
if ($PSCommandPath -ne $mine) { Copy-Item $PSCommandPath $mine -Force; Unblock-File $mine }
$wifi = New-CimInstance -ClientOnly -Namespace 'Root/Microsoft/Windows/TaskScheduler' -CimClass (Get-CimClass -Namespace 'Root/Microsoft/Windows/TaskScheduler' -ClassName MSFT_TaskEventTrigger)
$wifi.Enabled = $true
$wifi.Subscription = '<QueryList><Query Id="0" Path="Microsoft-Windows-WLAN-AutoConfig/Operational"><Select Path="Microsoft-Windows-WLAN-AutoConfig/Operational">*[System[EventID=8001]]</Select></Query></QueryList>'
$action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$mine`" -Keep"
$who = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
$set = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Minutes 5) -MultipleInstances Queue
Register-ScheduledTask -TaskName $Task -Action $action -Trigger @((New-ScheduledTaskTrigger -AtStartup), $wifi) -Principal $who -Settings $set -Force | Out-Null

if (-not $allGood) { throw 'Windows still has no address it wants to use. Turn the Wi-Fi off and on, wait a minute, then look at the QR code page.' }
Write-Host 'Done. Scan the QR code again if the link on your phone still does not open.' -ForegroundColor Green
if ($Pause) {
    explorer.exe 'http://127.0.0.1:8350/setup'
    Read-Host 'Press Enter to close' | Out-Null
}
exit 0
