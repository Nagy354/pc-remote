# PC Remote - shut down or sleep this PC from a phone on the same Wi-Fi, now or on a timer.
# Runs in the background (installed as a scheduled task by Install.bat).
# Log: %LOCALAPPDATA%\PCRemote\remote.log
param(
    [int]$Port = 8350,
    [int]$Countdown = 30,       # seconds you get to cancel
    [switch]$Test,              # write to the log instead of really shutting down
    [switch]$NoWindow           # no countdown window on the PC (used by the tests)
)

$ErrorActionPreference = 'Stop'
$Here = Split-Path -Parent $MyInvocation.MyCommand.Path
$Data = $env:LOCALAPPDATA
if (-not $Data) { $Data = [IO.Path]::GetTempPath() }
$Data = Join-Path $Data 'PCRemote'
New-Item -ItemType Directory -Force -Path $Data | Out-Null
$Log = Join-Path $Data 'remote.log'

function Write-Log($msg) {
    $line = '{0}  {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $msg
    try {
        Add-Content -Path $Log -Value $line
        if ((Get-Item $Log).Length -gt 500KB) {
            $keep = Get-Content $Log -Tail 500
            Set-Content -Path $Log -Value $keep
        }
    } catch { }
}

# ---- the secret code in the link: made once, kept on this PC ----
$CodeFile = Join-Path $Data 'code.txt'
$Code = ''
if (Test-Path $CodeFile) { $Code = "$(Get-Content $CodeFile -TotalCount 1)".Trim() }
if ($Code -notmatch '^[a-z0-9]{16}$') {
    $abc = 'abcdefghijkmnpqrstuvwxyz23456789'     # 32 characters, none that look alike
    $bytes = New-Object byte[] 16
    $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
    $rng.GetBytes($bytes)
    $rng.Dispose()
    $Code = -join ($bytes | ForEach-Object { $abc[$_ % 32] })
    Set-Content -Path $CodeFile -Value $Code
}

# The address of this PC on the home network, or nothing while the Wi-Fi is still connecting.
# A VPN has an address the phone can't reach, and 169.254.x.x only means "no address yet", so
# neither ever counts. An address Windows is still checking, or that it found in use somewhere
# else, doesn't work either.
$script:Seen = ''
$script:Tailscale = ''
$script:Refused = ''          # the address Windows refuses, when there is no other
function Get-HomeAddress {
    $way = ''
    try {
        $s = New-Object Net.Sockets.Socket ([Net.Sockets.AddressFamily]::InterNetwork), ([Net.Sockets.SocketType]::Dgram), ([Net.Sockets.ProtocolType]::Udp)
        $s.Connect('1.1.1.1', 53)                 # sends nothing, only asks which card would be used
        $way = $s.LocalEndPoint.Address.ToString()
        $s.Close()
    } catch { }
    $best = ''; $bestRank = 99; $all = @(); $tail = ''; $refused = ''
    foreach ($n in [Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
        if ("$($n.OperationalStatus)" -ne 'Up' -or "$($n.NetworkInterfaceType)" -eq 'Loopback') { continue }
        $card = "$($n.Name) $($n.Description)"
        $vpn = $card -match 'vethernet|vpn|tap-|wintun|wireguard|tailscale|warp|host-only|parsec|radmin|zerotier|hamachi'
        $p = $n.GetIPProperties()
        $router = [bool]($p.GatewayAddresses | Where-Object { "$($_.Address.AddressFamily)" -eq 'InterNetwork' -and "$($_.Address)" -ne '0.0.0.0' })
        foreach ($u in $p.UnicastAddresses) {
            if ("$($u.Address.AddressFamily)" -ne 'InterNetwork') { continue }
            $ip = "$($u.Address)"
            $state = ''
            try { $state = "$($u.DuplicateAddressDetectionState)" } catch { }
            $bad = $state -in 'Tentative', 'Duplicate', 'Invalid'
            $all += "$ip ($($n.Name)$(if ($router) { ', router' })$(if ($vpn) { ', skipped' })$(if ($bad) { ", $state" }))"
            if ($state -eq 'Duplicate' -and -not $vpn) { $refused = $ip }
            if ($bad -or $ip.StartsWith('169.254.')) { continue }
            if ($card -match 'tailscale') { $tail = $ip }
            # a virtual machine's own card has a router behind it, a card made for one doesn't
            if ($vpn -or ($card -match 'virtual|hyper-v' -and -not $router)) { continue }
            $rank = 4
            if ($router) { $rank = 2 }
            if ($ip -eq $way) { $rank-- }
            if ($rank -lt $bestRank) { $best = $ip; $bestRank = $rank }
        }
    }
    $script:Tailscale = $tail
    $script:Refused = if ($best) { '' } else { $refused }
    $now = $all -join ', '
    if ($now -ne $script:Seen) { $script:Seen = $now; Write-Log "network: $now -> using '$best'" }
    return $best
}

# ---- countdown window ----
if (-not $NoWindow) {
    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing
    Add-Type -ReferencedAssemblies System.Windows.Forms, System.Drawing -TypeDefinition @'
using System;
using System.Drawing;
using System.Runtime.InteropServices;
using System.Windows.Forms;
public class CountdownWindow : Form {
    [DllImport("kernel32.dll")] static extern bool SetProcessShutdownParameters(uint level, uint flags);
    // Windows closes programs with a low number last, so the phone can still ask what is going on
    public static void CloseMeLast() { SetProcessShutdownParameters(0x100, 0); }
    [DllImport("kernel32.dll")] static extern uint SetThreadExecutionState(uint flags);
    // while a timer runs, Windows must not fall asleep by itself and miss it
    public static void StayAwake(bool on) { SetThreadExecutionState(on ? 0x80000001u : 0x80000000u); }
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)] static extern IntPtr CreateWaitableTimer(IntPtr security, bool manual, string name);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool SetWaitableTimer(IntPtr timer, ref long due, int period, IntPtr routine, IntPtr arg, bool resume);
    [DllImport("kernel32.dll")] static extern bool CancelWaitableTimer(IntPtr timer);
    static IntPtr alarm = IntPtr.Zero;
    // asks Windows to wake the PC at this time; false if this PC can't do that
    public static bool WakeAt(DateTime utc) {
        if (alarm == IntPtr.Zero) alarm = CreateWaitableTimer(IntPtr.Zero, true, null);
        if (alarm == IntPtr.Zero) return false;
        long due = utc.ToFileTimeUtc();
        return SetWaitableTimer(alarm, ref due, 0, IntPtr.Zero, IntPtr.Zero, true) && Marshal.GetLastWin32Error() != 50;
    }
    public static void NoWake() { if (alarm != IntPtr.Zero) CancelWaitableTimer(alarm); }
    public bool Cancelled;
    Label text = new Label();
    Button cancel = new Button();
    public CountdownWindow() {
        Text = "PC Remote"; FormBorderStyle = FormBorderStyle.None; ShowInTaskbar = false; TopMost = true;
        StartPosition = FormStartPosition.Manual; BackColor = Color.FromArgb(20, 27, 51); ForeColor = Color.White;
        AutoScaleMode = AutoScaleMode.Dpi; ClientSize = new Size(400, 128);
        text.SetBounds(22, 18, 356, 40); text.Font = new Font("Segoe UI", 15f);
        cancel.SetBounds(22, 70, 356, 40); cancel.Text = "Cancel"; cancel.Font = new Font("Segoe UI", 11f, FontStyle.Bold);
        cancel.FlatStyle = FlatStyle.Flat; cancel.FlatAppearance.BorderSize = 0;
        cancel.BackColor = Color.FromArgb(255, 200, 87); cancel.ForeColor = Color.FromArgb(20, 27, 51);
        cancel.Click += delegate { Cancelled = true; };
        Controls.Add(text); Controls.Add(cancel);
    }
    // comes up on top without taking the keyboard from what you are doing
    protected override bool ShowWithoutActivation { get { return true; } }
    protected override CreateParams CreateParams { get { CreateParams p = base.CreateParams; p.ExStyle |= 0x08000088; return p; } }
    public void Tell(string s) {
        if (text.Text != s) text.Text = s;
        if (!Visible) {
            Rectangle r = Screen.PrimaryScreen.WorkingArea;
            Show(); Location = new Point(r.Right - Width - 20, r.Bottom - Height - 20);
        }
    }
}
'@
    [CountdownWindow]::CloseMeLast()
    [Windows.Forms.Application]::EnableVisualStyles()
    $Window = New-Object CountdownWindow
}

# ---- what the PC is doing: idle, timer (waiting for its time), counting (last seconds), doing ----
$Job = @{ stage = 'idle'; action = ''; until = [DateTime]::MinValue; force = $false; wake = $null; stay = [DateTime]::MinValue }

function Set-StayAwake($on) { if (-not $NoWindow) { [CountdownWindow]::StayAwake($on) } }
function Reset-Job {
    $Job.stage = 'idle'; $Job.action = ''; $Job.force = $false
    if ($Job.wake -and -not $NoWindow) { [CountdownWindow]::NoWake() }
    $Job.wake = $null
    Set-StayAwake $false
}
function Start-Timer($action, $seconds, $force) {
    if ($Job.stage -ne 'idle') { return }
    $Job.stage = 'timer'; $Job.action = $action; $Job.force = $force
    $Job.until = [DateTime]::UtcNow.AddSeconds($seconds)
    Set-StayAwake $true
    Write-Log "timer: $action at $($Job.until.ToLocalTime().ToString('HH:mm'))$(if ($force) { ', closing programs with unsaved work' })"
}
# sleep now, and let Windows wake the PC later; false if it can't
function Start-SleepUntil($seconds) {
    if ($Job.stage -ne 'idle') { return $true }
    $at = [DateTime]::UtcNow.AddSeconds($seconds)
    $can = $true
    if (-not $NoWindow) { $can = [CountdownWindow]::WakeAt($at) }
    if (-not $can) {
        Write-Log 'this PC cannot wake itself up'
        if (-not $Test) { return $false }
    }
    $Job.wake = $at
    Write-Log "will wake up at $($at.ToLocalTime().ToString('HH:mm'))"
    Start-Countdown 'sleep' 'phone'
    return $true
}

function Start-Countdown($action, $from) {
    if (@('idle', 'timer') -notcontains $Job.stage) { return }
    $Job.stage = 'counting'; $Job.action = $action; $Job.until = [DateTime]::UtcNow.AddSeconds($Countdown)
    Write-Log "$action asked by $from, $Countdown seconds to cancel"
}
function Stop-Countdown($from) {
    if (@('timer', 'counting') -notcontains $Job.stage) { return }
    Write-Log "$($Job.action) cancelled by $from"
    Reset-Job
}
function Invoke-Action($force) {
    if ($Job.action -eq 'sleep') {
        Write-Log 'going to sleep'
        Set-StayAwake $false
        if (-not $Test) {
            $ok = [Windows.Forms.Application]::SetSuspendState([Windows.Forms.PowerState]::Suspend, $false, $false)
            if ($ok) { Write-Log 'awake again' } else { Write-Log 'Windows refused to sleep' }
        }
        # Windows goes back to sleep two minutes after an alarm if nobody touches the PC, so hold it for an hour
        $alarm = $Job.wake -and [DateTime]::UtcNow -ge $Job.wake.AddSeconds(-20)
        Reset-Job
        if ($alarm) { Write-Log 'woke up on time'; Set-StayAwake $true; $Job.stay = [DateTime]::UtcNow.AddHours(1) }
    } else {
        $a = @('/s', '/t', '0')
        if ($force) { $a += '/f' }
        Write-Log "shutdown $a"
        if (-not $Test) { & "$env:SystemRoot\System32\shutdown.exe" @a }
        $Job.until = [DateTime]::UtcNow.AddMinutes(3)     # still here after that: something stopped it
    }
}

# ---- tiny web server ----
$Page = [IO.File]::ReadAllBytes((Join-Path $Here 'page.html'))
$Setup = [IO.File]::ReadAllBytes((Join-Path $Here 'setup.html'))
$Icon = [IO.File]::ReadAllBytes((Join-Path $Here 'icon.png'))

function Send-Reply($stream, $status, $type, [byte[]]$body) {
    $head = "HTTP/1.1 $status`r`nContent-Type: $type`r`nContent-Length: $($body.Length)`r`nCache-Control: no-store`r`nReferrer-Policy: no-referrer`r`nX-Frame-Options: DENY`r`nConnection: close`r`n`r`n"
    $h = [Text.Encoding]::ASCII.GetBytes($head)
    $all = New-Object byte[] ($h.Length + $body.Length)
    $h.CopyTo($all, 0)
    $body.CopyTo($all, $h.Length)
    $stream.Write($all, 0, $all.Length)
    $stream.Flush()
}
function Get-State($note = '') {
    $left = 0
    if (@('timer', 'counting') -contains $Job.stage) { $left = [Math]::Max(0, [Math]::Ceiling(($Job.until - [DateTime]::UtcNow).TotalSeconds)) }
    $wake = 0
    if ($Job.wake) { $wake = [Math]::Max(0, [Math]::Ceiling(($Job.wake - [DateTime]::UtcNow).TotalSeconds)) }
    $s = @{ pc = [Environment]::MachineName; stage = $Job.stage; action = $Job.action; left = $left; total = $Countdown; wake = $wake; note = $note }
    return [Text.Encoding]::UTF8.GetBytes(($s | ConvertTo-Json -Compress))
}

function Invoke-Request($client, $request) {
    $stream = $client.GetStream()
    $none = New-Object byte[] 0
    $lines = $request -split "`r`n"
    $method, $path, $rest = $lines[0] -split ' '
    $path = "$path".Split('?')[0]
    $who = $client.Client.RemoteEndPoint.Address
    $hostName = (($lines | Where-Object { $_ -like 'Host:*' } | Select-Object -First 1) -replace '^Host:\s*', '') -replace ':\d+$', ''

    # The QR page has the code on it, so only a browser on this PC can open it.
    if ($path -eq '/setup' -or $path -eq '/setup.json') {
        if (-not [Net.IPAddress]::IsLoopback($who) -or @('localhost', '127.0.0.1') -notcontains $hostName) { Send-Reply $stream '404 Not Found' 'text/plain' $none; return }
        if ($path -eq '/setup') { Send-Reply $stream '200 OK' 'text/html; charset=utf-8' $Setup; return }
        $ip = Get-HomeAddress
        $url = ''
        if ($ip) { $url = "http://${ip}:$Port/$Code/" }
        $byName = "http://$([Environment]::MachineName.ToLower()).local:$Port/$Code/"
        $byTail = ''
        if ($script:Tailscale) { $byTail = "http://$($script:Tailscale):$Port/$Code/" }
        Send-Reply $stream '200 OK' 'application/json' ([Text.Encoding]::UTF8.GetBytes((@{ url = $url; name = $byName; tailscale = $byTail; refused = $script:Refused } | ConvertTo-Json -Compress)))
        return
    }

    if (-not $path.StartsWith("/$Code/", [StringComparison]::Ordinal)) { Send-Reply $stream '404 Not Found' 'text/plain' $none; return }
    $what = $path.Substring($Code.Length + 2)
    if ($method -eq 'GET') {
        switch ($what) {
            ''              { Send-Reply $stream '200 OK' 'text/html; charset=utf-8' $Page }
            'state'         { Send-Reply $stream '200 OK' 'application/json' (Get-State) }
            'icon.png'      { Send-Reply $stream '200 OK' 'image/png' $Icon }
            'app.webmanifest' {
                $m = '{"name":"PC Remote","short_name":"PC Remote","start_url":"./","display":"standalone","background_color":"#141b33","theme_color":"#141b33","icons":[{"src":"icon.png","sizes":"512x512","type":"image/png"}]}'
                Send-Reply $stream '200 OK' 'application/manifest+json' ([Text.Encoding]::ASCII.GetBytes($m))
            }
            default         { Send-Reply $stream '404 Not Found' 'text/plain' $none }
        }
        return
    }
    if ($method -eq 'POST') {
        # timer/shutdown/3600, timer/shutdown/3600/force, timer/sleep/3600, sleep-until/25200 (all in seconds)
        if ($what -match '^timer/(shutdown|sleep)/(\d{1,5})(/force)?$' -and [int]$Matches[2] -ge 60 -and [int]$Matches[2] -le 86400) {
            Start-Timer $Matches[1] ([int]$Matches[2]) ([bool]$Matches[3])
            Send-Reply $stream '200 OK' 'application/json' (Get-State)
            return
        }
        if ($what -match '^sleep-until/(\d{1,5})$' -and [int]$Matches[1] -ge 120 -and [int]$Matches[1] -le 86400) {
            $note = ''
            if (-not (Start-SleepUntil ([int]$Matches[1]))) { $note = 'nowake' }
            Send-Reply $stream '200 OK' 'application/json' (Get-State $note)
            return
        }
        switch ($what) {
            'shutdown' { if ($Job.stage -eq 'idle') { Start-Countdown 'shutdown' 'phone' } }
            'sleep'    { if ($Job.stage -eq 'idle') { Start-Countdown 'sleep' 'phone' } }
            'cancel'   { Stop-Countdown 'phone' }
            'now'      {
                if ($Job.stage -eq 'counting') { $Job.until = [DateTime]::UtcNow }
                if ($Job.stage -eq 'timer') { Start-Countdown $Job.action 'phone' }
            }
            'force'    { if ($Job.stage -eq 'doing' -and $Job.action -eq 'shutdown') { Invoke-Action $true } }
            default    { Send-Reply $stream '404 Not Found' 'text/plain' $none; return }
        }
        Send-Reply $stream '200 OK' 'application/json' (Get-State)
        return
    }
    Send-Reply $stream '405 Method Not Allowed' 'text/plain' $none
}

$Listener = New-Object Net.Sockets.TcpListener ([Net.IPAddress]::Any), $Port
$Listener.Start()
Write-Log "started on port $Port$(if ($Test) { ' (test, will not really shut down)' })"

# Everything happens in this one loop. A phone may open a connection and say nothing
# (browsers do that to be fast), so each one waits in a list and never blocks the others.
$Open = New-Object Collections.ArrayList
$buf = New-Object byte[] 4096
while ($true) {
    try {
        while ($Listener.Pending()) {
            $c = $Listener.AcceptTcpClient()
            $c.SendTimeout = 2000
            if ($Open.Count -ge 40) { $c.Close(); continue }
            [void]$Open.Add(@{ client = $c; text = ''; since = [DateTime]::UtcNow })
        }
        foreach ($o in @($Open)) {
            $done = $false
            try {
                if ($o.client.Available -gt 0) {
                    $n = $o.client.GetStream().Read($buf, 0, $buf.Length)
                    $o.text += [Text.Encoding]::ASCII.GetString($buf, 0, $n)
                    if ($o.text.Contains("`r`n`r`n")) { Invoke-Request $o.client $o.text; $done = $true }
                    elseif ($o.text.Length -gt 16384) { $done = $true }
                }
                if (([DateTime]::UtcNow - $o.since).TotalSeconds -gt 15) { $done = $true }
            } catch { $done = $true }
            if ($done) { $o.client.Close(); $Open.Remove($o) }
        }

        $now = [DateTime]::UtcNow
        if ($Job.stage -eq 'timer' -and $now -ge $Job.until) {
            # hours late means the PC was asleep in between, so nobody expects it any more
            if (($now - $Job.until).TotalMinutes -gt 5) { Write-Log 'timer missed, the PC was asleep'; Reset-Job }
            else { Start-Countdown $Job.action 'timer' }
        } elseif ($Job.stage -eq 'idle' -and $Job.stay -ne [DateTime]::MinValue -and $now -ge $Job.stay) {
            $Job.stay = [DateTime]::MinValue
            Set-StayAwake $false
        }
        if ($Job.stage -eq 'counting') {
            $left = [int][Math]::Ceiling(($Job.until - $now).TotalSeconds)
            if (-not $NoWindow) {
                $verb = 'Shutting down'
                if ($Job.action -eq 'sleep') { $verb = 'Going to sleep' }
                $Window.Tell("$verb in $([Math]::Max(0, $left)) s")
                if ($Window.Cancelled) { $Window.Cancelled = $false; Stop-Countdown 'PC' }
            }
            # two more seconds, so the phone hears that it is really happening
            if ($Job.stage -eq 'counting' -and $left -le 0) { $Job.stage = 'doing'; $Job.until = $now.AddSeconds(2.5); $Job.started = $false }
        } elseif ($Job.stage -eq 'doing' -and $now -ge $Job.until) {
            if (-not $Job.started) {
                $Job.started = $true
                if (-not $NoWindow) { $Window.Hide() }
                Invoke-Action $Job.force
            } else {
                Write-Log 'the PC is still on, something stopped the shutdown'
                Reset-Job
            }
        }
        if (-not $NoWindow) {
            if ($Job.stage -ne 'counting' -and $Window.Visible) { $Window.Hide() }
            [Windows.Forms.Application]::DoEvents()
        }
    } catch { Write-Log "error: $($_.Exception.Message)" }
    if ($Job.stage -eq 'idle' -and $Open.Count -eq 0) { Start-Sleep -Milliseconds 150 } else { Start-Sleep -Milliseconds 30 }
}
