# PC Remote - shut down or sleep this PC from a phone on the same Wi-Fi.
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

# The address of this PC on the home network. A VPN or a virtual network card would give
# an address the phone can't reach, so real cards with a router behind them come first.
function Get-HomeAddress {
    $way = ''
    try {
        $s = New-Object Net.Sockets.Socket ([Net.Sockets.AddressFamily]::InterNetwork), ([Net.Sockets.SocketType]::Dgram), ([Net.Sockets.ProtocolType]::Udp)
        $s.Connect('1.1.1.1', 53)                 # sends nothing, only asks which card would be used
        $way = $s.LocalEndPoint.Address.ToString()
        $s.Close()
    } catch { }
    $real = @()
    foreach ($n in [Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
        if ("$($n.OperationalStatus)" -ne 'Up') { continue }
        if (@('Ethernet', 'GigabitEthernet', 'Wireless80211') -notcontains "$($n.NetworkInterfaceType)") { continue }
        if ("$($n.Name) $($n.Description)" -match 'virtual|vethernet|hyper-v|vpn|tap-|wintun|wireguard|tailscale|warp|host-only|parsec') { continue }
        $p = $n.GetIPProperties()
        if (-not ($p.GatewayAddresses | Where-Object { "$($_.Address.AddressFamily)" -eq 'InterNetwork' -and "$($_.Address)" -ne '0.0.0.0' })) { continue }
        foreach ($u in $p.UnicastAddresses) { if ("$($u.Address.AddressFamily)" -eq 'InterNetwork') { $real += "$($u.Address)" } }
    }
    if ($real.Count -eq 0 -or $real -contains $way) { return $way }
    return $real[0]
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

# ---- what the PC is doing: idle, counting, doing ----
$Job = @{ stage = 'idle'; action = ''; until = [DateTime]::MinValue }

function Start-Countdown($action, $from) {
    if ($Job.stage -ne 'idle') { return }
    $Job.stage = 'counting'; $Job.action = $action; $Job.until = [DateTime]::UtcNow.AddSeconds($Countdown)
    Write-Log "$action asked by $from, $Countdown seconds to cancel"
}
function Stop-Countdown($from) {
    if ($Job.stage -ne 'counting') { return }
    Write-Log "$($Job.action) cancelled by $from"
    $Job.stage = 'idle'; $Job.action = ''
}
function Invoke-Action($force) {
    if ($Job.action -eq 'sleep') {
        Write-Log 'going to sleep'
        if (-not $Test) {
            $ok = [Windows.Forms.Application]::SetSuspendState([Windows.Forms.PowerState]::Suspend, $false, $false)
            if ($ok) { Write-Log 'awake again' } else { Write-Log 'Windows refused to sleep' }
        }
        $Job.stage = 'idle'; $Job.action = ''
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
function Get-State {
    $left = 0
    if ($Job.stage -eq 'counting') { $left = [Math]::Max(0, [Math]::Ceiling(($Job.until - [DateTime]::UtcNow).TotalSeconds)) }
    $s = @{ pc = [Environment]::MachineName; stage = $Job.stage; action = $Job.action; left = $left; total = $Countdown }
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
        Send-Reply $stream '200 OK' 'application/json' ([Text.Encoding]::UTF8.GetBytes((@{ url = $url } | ConvertTo-Json -Compress)))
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
        switch ($what) {
            'shutdown' { Start-Countdown 'shutdown' 'phone' }
            'sleep'    { Start-Countdown 'sleep' 'phone' }
            'cancel'   { Stop-Countdown 'phone' }
            'now'      { if ($Job.stage -eq 'counting') { $Job.until = [DateTime]::UtcNow } }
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
                Invoke-Action $false
            } else {
                Write-Log 'the PC is still on, something stopped the shutdown'
                $Job.stage = 'idle'; $Job.action = ''
            }
        }
        if (-not $NoWindow) {
            if ($Job.stage -ne 'counting' -and $Window.Visible) { $Window.Hide() }
            [Windows.Forms.Application]::DoEvents()
        }
    } catch { Write-Log "error: $($_.Exception.Message)" }
    if ($Job.stage -eq 'idle' -and $Open.Count -eq 0) { Start-Sleep -Milliseconds 150 } else { Start-Sleep -Milliseconds 30 }
}
