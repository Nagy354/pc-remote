# For when the phone can't reach the PC because Windows refuses its own address.
#
# Windows checks that nobody else has an address before it uses it. Some routers look for the PC
# during that check, Windows takes that for another device, and drops the address:
# https://learn.microsoft.com/troubleshoot/windows-server/networking/event-4199-windows-client-cannot-get-ip-address-dhcp-server
# This turns the check off for the network cards in this PC and gets a new address.
# Uninstall.bat puts it back. Called by "Fix the address.bat".
param([string]$Log = "$env:LOCALAPPDATA\PCRemote\remote.log", [switch]$Undo, [switch]$NoRenew, [switch]$Pause)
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

if ($Undo) {
    if (Test-Path $Before) {
        foreach ($old in Import-Csv $Before) {
            $card = Get-NetAdapter -IncludeHidden | Where-Object { "$($_.InterfaceGuid)" -eq $old.Card } | Select-Object -First 1
            if ($card) { Set-NetIPInterface -InterfaceIndex $card.ifIndex -AddressFamily IPv4 -DadTransmits ([uint32]$old.Checks) }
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
    $checks = (Get-NetIPInterface -InterfaceIndex $card.ifIndex -AddressFamily IPv4 -PolicyStore ActiveStore).DadTransmits
    if ($checks -ne 0 -and @($saved | ForEach-Object { $_.Card }) -notcontains "$($card.InterfaceGuid)") {
        $saved += [pscustomobject]@{ Card = "$($card.InterfaceGuid)"; Checks = $checks }
        $saved | Export-Csv $Before -NoTypeInformation
    }
    Set-NetIPInterface -InterfaceIndex $card.ifIndex -AddressFamily IPv4 -DadTransmits 0
    $refused = @(Get-Addresses $card | Where-Object { "$($_.AddressState)" -eq 'Duplicate' }).Count -gt 0
    if ($NoRenew -or ((Get-GoodAddress $card) -and -not $refused)) { continue }

    Write-Host 'Getting a new address, this takes up to a minute...'
    if ("$((Get-NetIPInterface -InterfaceIndex $card.ifIndex -AddressFamily IPv4 -PolicyStore ActiveStore).Dhcp)" -eq 'Enabled') {
        ipconfig.exe /release "$($card.Name)" | Out-Null
        ipconfig.exe /renew "$($card.Name)" | Out-Null
    }
    if (-not (Wait-ForAddress $card 15)) {
        Restart-NetAdapter -Name $card.Name
        $allGood = (Wait-ForAddress $card 60) -and $allGood
    }
    Say "after, $(Show-Addresses $card)"
}
if (-not $allGood) { throw 'Windows still has no address it wants to use. Turn the Wi-Fi off and on, wait a minute, then look at the QR code page.' }
Write-Host 'Done. Scan the QR code again if the link on your phone still does not open.' -ForegroundColor Green
if ($Pause) {
    explorer.exe 'http://127.0.0.1:8350/setup'
    Read-Host 'Press Enter to close' | Out-Null
}
exit 0
