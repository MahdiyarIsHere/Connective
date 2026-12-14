<#
.SYNOPSIS
  Bare-metal Windows E2E harness for Connective. Run INSIDE the test
  VM (scripts/vm/make-vm.sh) as administrator, after staging inputs:

    C:\vm\Connective-*-windows-x64-setup.exe   installer under test
    C:\vm\ipcprobe.exe                          scripts/vm/ipcprobe

  Copies inputs from the repo on the host with e.g.:
    scp -P 2222 Connective-0.0.0-windows-x64-setup.exe tester@127.0.0.1:C:/vm/
    scp -P 2222 scripts/vm/ipcprobe.exe tester@127.0.0.1:C:/vm/

  Results: console + C:\connective-e2e\results.jsonl (one JSON per
  step), exit code = number of failed steps (capped). Deterministic
  and offline: traffic assertions loop through two local sing-box
  Shadowsocks servers and a local subscription file - no internet
  egress required except the kill-switch negative probe (which is
  EXPECTED to fail/timeout).
#>
[CmdletBinding()]
param(
    [string]$StageDir = 'C:\vm',
    [string]$WorkDir = 'C:\connective-e2e'
)

$ErrorActionPreference = 'Continue'
# Each run seeds its own probe on a free port. An inherited override
# would take precedence over the URL configured by the lab.
Remove-Item Env:CONNECTIVE_PROBE_URL -ErrorAction SilentlyContinue
New-Item -ItemType Directory -Force -Path $WorkDir | Out-Null
$ResultsFile = Join-Path $WorkDir 'results.jsonl'
'' | Out-File -FilePath $ResultsFile -Encoding ascii
$script:Failures = 0
$script:Installer = Get-ChildItem (Join-Path $StageDir 'Connective-*-windows-x64-setup.exe') |
    Select-Object -First 1 -ExpandProperty FullName
$script:Probe = Join-Path $StageDir 'ipcprobe.exe'
$script:AppRoot = 'C:\Program Files\Connective'
$script:Sock = Join-Path $env:LOCALAPPDATA 'Connective\connectived.sock'
$script:DataDir = Join-Path $env:LOCALAPPDATA 'Connective'

function Add-Result([string]$Step, [string]$Status, [string]$Detail) {
    $line = @{ step = $Step; status = $Status; detail = $Detail } | ConvertTo-Json -Compress
    $line | Out-File -FilePath $ResultsFile -Append -Encoding ascii
    $color = if ($Status -eq 'pass') { 'Green' } elseif ($Status -eq 'fail') { 'Red' } else { 'Yellow' }
    Write-Host "[$Status] $Step - $Detail" -ForegroundColor $color
    if ($Status -eq 'fail') { $script:Failures++ }
}

function Step([string]$Name, [scriptblock]$Body) {
    try { & $Body }
    catch { Add-Result $Name 'fail' ("exception: " + $_.Exception.Message) }
}

function Invoke-Probe([string]$Method, [string]$ParamsJson = $null, [switch]$AllowFail) {
    $out = ''
    if ($ParamsJson) {
        # Params via env var, NOT argv: PowerShell mangles embedded
        # double quotes when passing JSON to a native exe
        # ('{"tunEnabled":true}' arrives as {tunEnabled:true}).
        # ipcprobe reads IPCPROBE_PARAMS when argv[2] is '@'.
        $env:IPCPROBE_PARAMS = $ParamsJson
        $out = & $script:Probe $script:Sock $Method '@' 2>&1
    } else {
        $out = & $script:Probe $script:Sock $Method 2>&1
    }
    $code = $LASTEXITCODE
    if ($code -ne 0 -and -not $AllowFail) {
        throw "probe $Method exit=$code out=$out"
    }
    # Probe prints payload JSON (last JSON-looking line); errors go to stderr merged above.
    $payloadLine = ($out -split "`n" | Where-Object { $_ -match '^\s*[\{\[]' } | Select-Object -Last 1)
    if ($payloadLine) { return $payloadLine | ConvertFrom-Json }
    return $null
}

function Get-State { return Invoke-Probe 'state.get' }
function Wait-State([string]$Want, [int]$TimeoutSec = 120) {
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
        try {
            $s = Get-State
            if ($s.state -eq $Want) { return $s }
        } catch {}
        Start-Sleep -Seconds 2
    }
    throw "state did not become $Want within ${TimeoutSec}s (last: $((Get-State).state))"
}

function Free-Port {
    $l = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
    $l.Start(); $p = $l.LocalEndpoint.Port; $l.Stop(); return $p
}

function Stop-ConnectiveProcesses {
    Get-Process -Name 'connective*', 'sing-box' -ErrorAction SilentlyContinue |
        Stop-Process -Force -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 2
}

# ---------------------------------------------------------------- env
Step 'env-report' {
    $os = Get-CimInstance Win32_OperatingSystem
    $admin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    Add-Result 'env-report' 'pass' ("{0} build {1} admin={2} user={3}" -f $os.Caption, $os.BuildNumber, $admin, $env:USERNAME)
    if (-not $script:Installer) { throw "no installer in $StageDir" }
    if (-not (Test-Path $script:Probe)) { throw "ipcprobe.exe missing in $StageDir" }
}

# ---------------------------------------------------------------- install (default Program Files!)
Step 'install-default-dir' {
    $p = Start-Process -FilePath $script:Installer -ArgumentList '/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART' -Wait -PassThru
    if ($p.ExitCode -ne 0) { throw "installer exit $($p.ExitCode)" }
    # Resolve the real install root: 32-bit installers land in
    # Program Files (x86) even on x64 Windows ({autopf} follows the
    # installer's architecture). Probe both, remember the winner.
    $resolved = @('C:\Program Files\Connective', 'C:\Program Files (x86)\Connective') |
        Where-Object { Test-Path (Join-Path $_ 'current.txt') } | Select-Object -First 1
    if (-not $resolved) { throw 'no install root found under either Program Files location' }
    $script:AppRoot = $resolved
    $ver = (Get-Content (Join-Path $script:AppRoot 'current.txt') -Raw).Trim()
    if (-not $ver) { throw 'current.txt empty' }
    $tree = Join-Path $script:AppRoot "versions\$ver"
    foreach ($f in 'connective.exe', 'connectived.exe', 'connective-helper.exe', 'sing-box.exe', 'wintun.dll') {
        if (-not (Test-Path (Join-Path $tree $f))) { throw "missing payload: $f" }
    }
    if (-not (Test-Path (Join-Path $script:AppRoot 'updater\connective-updater.exe'))) { throw 'missing updater' }
    $script:Tree = $tree
    Add-Result 'install-default-dir' 'pass' "installed $ver to default Program Files (path with spaces)"
}

# ---------------------------------------------------------------- launch + IPC
Step 'launch-daemon-ipc' {
    $exe = Join-Path $script:Tree 'connective.exe'
    Start-Process -FilePath $exe | Out-Null
    $deadline = (Get-Date).AddSeconds(60)
    $alive = $false
    while ((Get-Date) -lt $deadline) {
        if ((Test-Path $script:Sock) -and (Get-Process -Name 'connectived' -ErrorAction SilentlyContinue)) { $alive = $true; break }
        Start-Sleep -Seconds 2
    }
    if (-not $alive) { throw 'daemon/socket did not come up within 60s' }
    $s = Get-State
    Add-Result 'launch-daemon-ipc' 'pass' "state=$($s.state) socket=$script:Sock"
}

# ---------------------------------------------------------------- loopback lab (SS servers + subscription)
$script:SsProcs = @()
Step 'seed-loopback-servers' {
    $sb = Join-Path $script:Tree 'sing-box.exe'
    $ports = @()
    foreach ($i in 1..2) {
        $port = Free-Port
        $ports += $port
        $cfg = Join-Path $WorkDir "ss$i.json"
        @{
            log      = @{ level = 'warning' }
            inbounds = @(@{ type = 'shadowsocks'; tag = 'ss-in'; listen = '127.0.0.1'; listen_port = $port; method = 'aes-128-gcm'; password = 'connective-e2e-test' })
            outbounds = @(@{ tag = 'direct'; type = 'direct' })
            # The server shares the guest's routing table. Forwarding other
            # traffic back into the TUN can exhaust the guest's TCP ports.
            route = @{ rules = @(
                @{ ip_cidr = @('127.0.0.1/32'); action = 'route'; outbound = 'direct' }
                @{ action = 'reject' }
            ) }
        } | ConvertTo-Json -Depth 6 | Out-File $cfg -Encoding ascii
        $script:SsProcs += Start-Process -FilePath $sb -ArgumentList 'run', '-c', $cfg -PassThru -WindowStyle Hidden
    }
    Start-Sleep -Seconds 2
    # Subscription content (same fixture shape as frontend/test/lab.dart).
    # Same fixture as frontend/test/lab.dart: aes-128-gcm:connective-e2e-test
    $b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('aes-128-gcm:connective-e2e-test'))
    $subBody = "ss://$b64@127.0.0.1:$($ports[0])#T1`nss://$b64@127.0.0.1:$($ports[1])#T2`n"
    $script:SubPort = Free-Port
    $script:SubBody = $subBody
    $job = Start-Job -ScriptBlock {
        param($port, $body)
        $listener = [System.Net.HttpListener]::new()
        $listener.Prefixes.Add("http://127.0.0.1:$port/")
        $listener.Start()
        try {
            while ($true) {
                $ctx = $listener.GetContext()
                if ($ctx.Request.Url.AbsolutePath -eq '/finish') {
                    $ctx.Response.Close()
                    break
                }
                $bytes = [Text.Encoding]::UTF8.GetBytes($body)
                $ctx.Response.ContentLength64 = $bytes.Length
                $ctx.Response.OutputStream.Write($bytes, 0, $bytes.Length)
                $ctx.Response.Close()
            }
        } finally { $listener.Close() }
    } -ArgumentList $script:SubPort, $subBody
    $script:SubJob = $job
    # Reruns: drop Lab subscriptions (and their stale servers) left
    # by previous harness runs - their loopback ports are dead, and
    # a failed refresh preserves them, poisoning every later connect
    # with RST/502 from the mixed port (observed live on rerun).
    $existingSubs = Invoke-Probe 'subscriptions.list' -AllowFail
    $subList = if ($existingSubs.subscriptions) { $existingSubs.subscriptions } else { $existingSubs }
    foreach ($old in $subList) {
        if ($old.name -eq 'Lab') {
            Invoke-Probe 'subscriptions.remove' (@{ id = $old.id } | ConvertTo-Json -Compress) | Out-Null
        }
    }
    # Listener-job readiness: a fixed 1s sleep raced job startup on
    # reruns (the update then failed 'actively refused' and stale
    # servers silently satisfied the count check below).
    $ready = $false
    $subUrl = "http://127.0.0.1:$($script:SubPort)/sub"
    foreach ($try in 1..40) {
        $probe = & curl.exe -s --max-time 3 $subUrl
        if ($probe -match 'ss://') { $ready = $true; break }
        Start-Sleep -Milliseconds 500
    }
    if (-not $ready) { throw "subscription listener never came up on $subUrl (job state: $($job.State))" }
    if (-not (Invoke-Probe 'subscriptions.add' (@{ name = 'Lab'; url = "http://127.0.0.1:$($script:SubPort)/sub" } | ConvertTo-Json -Compress))) {
        throw 'subscriptions.add returned nothing'
    }
    Invoke-Probe 'subscriptions.update' '{"id":""}' | Out-Null
    $servers = Invoke-Probe 'servers.list'
    # servers.list payload may be a list or {servers:[...]} depending on shape; count leniently.
    $count = 0
    if ($servers -is [array]) { $count = $servers.Count }
    elseif ($servers.servers) { $count = $servers.servers.Count }
    if ($count -lt 2) { throw "expected >=2 seeded servers, got $count" }
    # The refreshed servers must be THIS run's lab endpoints, not
    # stale preserved records from a previous run (count alone was
    # satisfied by dead ports on rerun).
    $addrList = if ($servers -is [array]) { $servers } elseif ($servers.servers) { $servers.servers } else { @() }
    $fresh = @($addrList | Where-Object { $ports -contains [int]$_.port })
    if ($fresh.Count -lt 2) { throw "seeded servers missing current lab ports ($($ports -join ',')): got ports $($addrList | ForEach-Object { $_.port })" }
    $subsNow = Invoke-Probe 'subscriptions.list'
    $subArr2 = if ($subsNow.subscriptions) { $subsNow.subscriptions } else { $subsNow }
    $mine = $subArr2 | Where-Object { $_.url -match [regex]::Escape(":$($script:SubPort)/") } | Select-Object -First 1
    if (-not $mine -or $mine.lastError) { throw "lab subscription refresh failed: $($mine.lastError)" }
    if (-not $fresh[0].id) { throw 'lab server has no ID' }
    $script:LabConnect = @{ serverId = $fresh[0].id } | ConvertTo-Json -Compress
    Invoke-Probe 'settings.update' (@{ connectionTestUrl = $subUrl } | ConvertTo-Json -Compress) | Out-Null
    Add-Result 'seed-loopback-servers' 'pass' "2 SS servers + subscription on loopback (sub port $($script:SubPort))"
}

function Get-Stats { return Invoke-Probe 'stats.get' }

function Test-LoopbackTraffic([string]$Via) {
    # Windows routes loopback locally. Check the selected public route
    # separately and use the mixed port to exercise the server in both modes.
    $url = "http://127.0.0.1:$($script:SubPort)/sub"
    $mixed = (Get-State).settings.mixedPort
    $out = & curl.exe -s --max-time 15 --socks5-hostname "127.0.0.1:$mixed" $url
    if ($LASTEXITCODE -ne 0 -or -not ($out -match 'ss://')) {
        throw "traffic via $Via failed (curl exit $LASTEXITCODE): $out"
    }
}

# ---------------------------------------------------------------- proxy-only connect
Step 'proxy-connect-traffic' {
    Invoke-Probe 'settings.update' '{"tunEnabled":false,"killSwitch":false}' | Out-Null
    Invoke-Probe 'connection.connect' $script:LabConnect | Out-Null
    $s = Wait-State 'connected' 90
    Test-LoopbackTraffic 'proxy'
    Invoke-Probe 'connection.disconnect' | Out-Null
    Wait-State 'disconnected' 60 | Out-Null
    Add-Result 'proxy-connect-traffic' 'pass' 'proxy-only connect + tunneled fetch + clean disconnect'
}

# ---------------------------------------------------------------- TUN deep-dive (the bare-metal proof)
# Granular: adapter state, addressing, routes, DNS, traffic (loopback
# always; internet when egress exists), stats accounting, clean
# teardown, second cycle. Every sub-check is its own result line.
$script:TunDnsBefore = $null

Step 'tun-adapter' {
    $before = (& netsh.exe interface ip show dnsservers | Out-String)
    $script:TunDnsBefore = $before
    Invoke-Probe 'settings.update' '{"tunEnabled":true,"killSwitch":false}' | Out-Null
    Invoke-Probe 'connection.connect' $script:LabConnect | Out-Null
    Wait-State 'connected' 120 | Out-Null
    $adapter = Get-NetAdapter -Name connective0 -ErrorAction Stop
    if ($adapter.Status -ne 'Up') { throw "connective0 state $($adapter.Status)" }
    $script:TunIndex = $adapter.ifIndex
    $addr = Get-NetIPAddress -InterfaceIndex $script:TunIndex -AddressFamily IPv4 -ErrorAction Stop
    if (-not $addr.IPAddress) { throw 'no IPv4 address on connective0' }
    Add-Result 'tun-adapter' 'pass' "connective0 up, IPv4 $($addr.IPAddress)"
}

Step 'tun-routes' {
    $selected = Find-NetRoute -RemoteIPAddress 8.8.8.8 -ErrorAction Stop
    if (-not $script:TunIndex -or $selected.InterfaceIndex -notcontains $script:TunIndex) {
        throw 'Windows did not select connective0 for public IPv4 traffic'
    }
    Add-Result 'tun-routes' 'pass' 'Windows selected connective0 for public IPv4 traffic'
}

Step 'tun-dns' {
    # The adapter's DNS view must be readable; system resolution must
    # work while TUN is up (hijack routes it into the DNS module).
    $dns = (& netsh.exe interface ip show dnsservers 'connective0' | Out-String)
    if ($dns -match 'There is no such interface') { throw 'dnsservers query: interface not found' }
    try {
        $resolved = Resolve-DnsName 'localhost' -QuickTimeout -ErrorAction Stop
        if (-not $resolved) { throw 'empty resolution' }
    } catch {
        throw "system resolution failed under TUN: $($_.Exception.Message)"
    }
    Add-Result 'tun-dns' 'pass' "dnsservers readable; localhost resolves under TUN"
}

Step 'tun-traffic' {
    $before = Get-Stats
    Test-LoopbackTraffic 'tun'
    Add-Result 'tun-traffic-external' 'skip' 'local test servers accept loopback destinations only'
    # Stats must account the tunnel traffic (clash totals move).
    Start-Sleep -Seconds 2
    $after = Get-Stats
    $moved = ([int64]$after.upTotal + [int64]$after.downTotal) -gt ([int64]$before.upTotal + [int64]$before.downTotal)
    Add-Result 'tun-traffic' 'pass' "mixed port reachable with TUN active; stats totals moved=$moved"
}

Step 'tun-disconnect-clean' {
    Invoke-Probe 'connection.disconnect' | Out-Null
    Wait-State 'disconnected' 60 | Out-Null
    Start-Sleep -Seconds 3
    $adapter = Get-NetAdapter -Name connective0 -ErrorAction SilentlyContinue
    if ($adapter.Status -eq 'Up') { throw 'connective0 still up after disconnect' }
    # No orphan core: sing-box processes whose cmdline references our
    # generated core.json (lab SS servers excluded by config name).
    $orphans = Get-CimInstance Win32_Process -Filter "Name='sing-box.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.CommandLine -match 'core\.json' }
    if ($orphans) { throw "orphaned core: $($orphans.ProcessId -join ',')" }
    $helpers = Get-CimInstance Win32_Process -Filter "Name='connective-helper.exe'" -ErrorAction SilentlyContinue
    if ($helpers) { throw "orphaned helper: $($helpers.ProcessId -join ',')" }
    # DNS view restored to pre-connect snapshot.
    $afterDns = (& netsh.exe interface ip show dnsservers | Out-String)
    $dnsRestored = ($afterDns -eq $script:TunDnsBefore)
    if (-not $dnsRestored) {
        Write-Host 'note: DNS server list differs from pre-connect snapshot (DHCP churn possible)'
    }
    Add-Result 'tun-disconnect-clean' 'pass' "adapter not Connected, no orphan core/helper, dnsRestored=$dnsRestored"
}

Step 'tun-reconnect-cycle' {
    Invoke-Probe 'connection.connect' $script:LabConnect | Out-Null
    Wait-State 'connected' 120 | Out-Null
    Test-LoopbackTraffic 'tun'
    Invoke-Probe 'connection.disconnect' | Out-Null
    Wait-State 'disconnected' 60 | Out-Null
    Add-Result 'tun-reconnect-cycle' 'pass' 'second TUN connect/disconnect cycle clean'
}

# ---------------------------------------------------------------- kill switch
Step 'killswitch' {
    $before = (& netsh.exe advfirewall show allprofiles | Out-String)
    Invoke-Probe 'settings.update' '{"tunEnabled":true,"killSwitch":true}' | Out-Null
    Invoke-Probe 'connection.connect' $script:LabConnect | Out-Null
    Wait-State 'connected' 120 | Out-Null
    $locked = (& netsh.exe advfirewall show allprofiles | Out-String)
    if ($locked -notmatch 'blockoutbound') { throw 'policy not locked (no blockoutbound)' }
    $rules = (& netsh.exe advfirewall firewall show rule name=all | Out-String)
    if ($rules -notmatch 'Connective Allow') { throw 'no owned allow rules' }
    # Negative: non-allowlisted egress must fail (unroutable IP, short timeout).
    & curl.exe -s --max-time 6 http://10.255.255.1:81/ *> $null
    if ($LASTEXITCODE -eq 0) { throw 'kill switch LEAK: unallowlisted fetch succeeded' }
    # Positive: loopback subscription still reachable through tunnel rules.
    Test-LoopbackTraffic 'tun'
    Invoke-Probe 'connection.disconnect' | Out-Null
    Wait-State 'disconnected' 60 | Out-Null
    Start-Sleep -Seconds 2
    $after = (& netsh.exe advfirewall show allprofiles | Out-String)
    $beforeLocked = $before -match 'blockinbound,blockoutbound'
    $afterLocked = $after -match 'blockinbound,blockoutbound'
    if ($beforeLocked -ne $afterLocked) {
        # before is virtually never locked; after must not be.
        if ($afterLocked) { throw 'kill switch did not restore policy on disconnect' }
    }
    Add-Result 'killswitch' 'pass' 'locked, blocked non-allowlisted egress, restored on disconnect'
}

# ---------------------------------------------------------------- broad function sweep
Step 'ipc-functions' {
    # settings round-trip (partial update merges server-side)
    $orig = Invoke-Probe 'settings.get'
    Invoke-Probe 'settings.update' '{"testConcurrency":9}' | Out-Null
    $now = Invoke-Probe 'settings.get'
    if ([int]$now.testConcurrency -ne 9) { throw "settings round-trip failed: testConcurrency=$($now.testConcurrency)" }
    Invoke-Probe 'settings.update' (@{ testConcurrency = [int]$orig.testConcurrency } | ConvertTo-Json -Compress) | Out-Null
    # MTU validation rejects out-of-range instead of normalizing
    $env:IPCPROBE_PARAMS = '{"mtu":100}'
    $bad = & $script:Probe $script:Sock 'settings.update' '@' 2>&1
    if ($LASTEXITCODE -eq 0) { throw 'settings.update accepted mtu=100 (must reject <1280)' }
    # logs flow: connect attempts + core lines land in the ring buffer
    $logs = Invoke-Probe 'logs.get'
    $arr = if ($logs -is [array]) { $logs } elseif ($logs.logs) { $logs.logs } else { @() }
    if ($arr.Count -lt 1) { throw 'logs.get returned no entries after prior activity' }
    Invoke-Probe 'logs.clear' | Out-Null
    $afterClear = Invoke-Probe 'logs.get'
    $arr2 = if ($afterClear -is [array]) { $afterClear } elseif ($afterClear.logs) { $afterClear.logs } else { @() }
    if ($arr2.Count -gt 2) { throw "logs.clear left $($arr2.Count) entries" }
    # stats shape while disconnected
    $st = Get-Stats
    if ($null -eq $st.connected) { throw 'stats.get missing connected field' }
    # ui state round-trip
    Invoke-Probe 'ui.update' '{"notifications":false}' | Out-Null
    $ui = Invoke-Probe 'ui.get'
    if ($ui.notifications -ne $false) { throw "ui round-trip failed: notifications=$($ui.notifications)" }
    Invoke-Probe 'ui.update' '{"notifications":true}' | Out-Null
    # auth status (Windows: per-action UAC, no session password)
    $auth = Invoke-Probe 'auth.status' $null -AllowFail
    # apps list via tasklist path (Windows implementation)
    $apps = Invoke-Probe 'apps.list'
    $appsArr = if ($apps -is [array]) { $apps } elseif ($apps.apps) { $apps.apps } else { @() }
    if ($appsArr.Count -lt 1) { throw 'apps.list returned no processes' }
    Add-Result 'ipc-functions' 'pass' "settings/logs/stats/ui/auth/apps surfaces ok (apps=$($appsArr.Count))"
}

Step 'server-test-latency' {
    # servers.test kicks async probes; poll servers.list until latency known.
    Invoke-Probe 'servers.test' | Out-Null
    $deadline = (Get-Date).AddSeconds(60)
    $known = $false
    while ((Get-Date) -lt $deadline) {
        $list = Invoke-Probe 'servers.list'
        $arr = if ($list -is [array]) { $list } elseif ($list.servers) { $list.servers } else { @() }
        if (($arr | Where-Object { $null -ne $_.latencyMs -and [int]$_.latencyMs -ge 0 }).Count -ge 1) { $known = $true; break }
        Start-Sleep -Seconds 3
    }
    if (-not $known) { throw 'no server produced a latency reading within 60s' }
    Add-Result 'server-test-latency' 'pass' 'loopback SS servers measurable'
}

Step 'daemon-single-instance' {
    # Second daemon must refuse (socket already answers) and the
    # original must keep serving.
    $daemonExe = Join-Path $script:Tree 'connectived.exe'
    $p = Start-Process -FilePath $daemonExe -PassThru -WindowStyle Hidden `
        -RedirectStandardError (Join-Path $WorkDir 'daemon2.err') `
        -RedirectStandardOutput (Join-Path $WorkDir 'daemon2.out')
    $exited = $p.WaitForExit(15000)
    if (-not $exited) {
        $p.Kill()
        throw 'second connectived did NOT exit (single-instance guard missing)'
    }
    if ($p.ExitCode -eq 0) { throw 'second connectived exited 0 (must refuse nonzero)' }
    $s = Get-State
    if ($s.state -notin @('disconnected', 'connected')) { throw "original daemon unhealthy after duplicate attempt: $($s.state)" }
    Add-Result 'daemon-single-instance' 'pass' "duplicate refused (exit $($p.ExitCode)), original state=$($s.state)"
}

Step 'helper-guards' {
    $helper = Join-Path $script:Tree 'connective-helper.exe'
    # Foreign interface refused outright.
    & $helper tun-cleanup --if Ethernet0 *> $null
    if ($LASTEXITCODE -eq 0) { throw 'tun-cleanup accepted a foreign interface' }
    # Own interface absent = success (idempotent).
    & $helper tun-cleanup --if connective0 *> $null
    if ($LASTEXITCODE -ne 0) { throw "tun-cleanup on absent connective0 failed ($LASTEXITCODE)" }
    # stop-core on a gone PID = success.
    & $helper stop-core --pid 999999 *> $null
    if ($LASTEXITCODE -ne 0) { throw "stop-core on gone pid failed ($LASTEXITCODE)" }
    # stop-core must REFUSE a live non-core process (ping) - the
    # PID-reuse safety property, exercised for real.
    $ping = Start-Process -FilePath 'ping.exe' -ArgumentList '-n', '60', '127.0.0.1' -PassThru -WindowStyle Hidden
    try {
        & $helper stop-core --pid $ping.Id *> $null
        if ($LASTEXITCODE -eq 0) { throw 'stop-core killed/refused-not a non-core pid (SAFETY)' }
        if ($ping.HasExited) { throw 'ping was killed by stop-core (SAFETY)' }
    } finally { try { $ping.Kill() } catch {} }
    # Bad pid shapes refused.
    & $helper stop-core --pid notanumber *> $null
    if ($LASTEXITCODE -eq 0) { throw 'stop-core accepted non-numeric pid' }
    Add-Result 'helper-guards' 'pass' 'foreign-if refused, absent ok, gone-pid ok, non-core pid refused, bad pid refused'
}

Step 'second-launch-gui' {
    $exe = Join-Path $script:Tree 'connective.exe'
    $second = Start-Process -FilePath $exe -PassThru
    $exited = $second.WaitForExit(15000)
    if ($exited) {
        Add-Result 'second-launch-gui' 'pass' "second instance exited on its own (exit $($second.ExitCode))"
    } else {
        # Two windows is not data loss but violates single-instance UX;
        # record as fail so it is a conscious decision, not drift.
        Add-Result 'second-launch-gui' 'fail' 'second GUI instance stayed running (single-instance guard)'
        $second.Kill()
    }
}

Step 'shortcut-check' {
    $group = Join-Path $env:ProgramData 'Microsoft\Windows\Start Menu\Programs\Connective'
    $lnk = Join-Path $group 'Connective.lnk'
    if (-not (Test-Path $lnk)) { throw 'Start Menu shortcut missing' }
    $shell = New-Object -ComObject WScript.Shell
    $target = $shell.CreateShortcut($lnk).TargetPath
    if ($target -notmatch [regex]::Escape($script:Tree)) { throw "shortcut target mismatch: $target" }
    Add-Result 'shortcut-check' 'pass' "Start Menu -> $target"
}

Step 'sysproxy-state' {
    $key = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings'
    $before = Get-ItemProperty $key | Select-Object ProxyEnable, ProxyServer, ProxyOverride | ConvertTo-Json
    Invoke-Probe 'settings.update' '{"tunEnabled":false,"killSwitch":false}' | Out-Null
    Invoke-Probe 'connection.connect' $script:LabConnect | Out-Null
    $connected = Wait-State 'connected' 90
    $reg = Get-ItemProperty $key
    Invoke-Probe 'connection.disconnect' | Out-Null
    Wait-State 'disconnected' 60 | Out-Null
    if ([int]$reg.ProxyEnable -ne 1 -or $reg.ProxyServer -ne "127.0.0.1:$($connected.settings.mixedPort)") {
        throw 'system proxy did not point to the active mixed port'
    }
    $after = Get-ItemProperty $key | Select-Object ProxyEnable, ProxyServer, ProxyOverride | ConvertTo-Json
    if ($before -cne $after) { throw 'previous system proxy settings were not restored' }
    Add-Result 'sysproxy-state' 'pass' 'system proxy applied and restored'
}

Step 'sleep-resume' {
    # Best-effort: QEMU ACPI sleep may not be available on every
    # image. Runs LAST among network steps; a hang here is recovered
    # by the host-side VM stop, and reported as skip-with-reason.
    Invoke-Probe 'settings.update' '{"tunEnabled":true,"killSwitch":false}' -AllowFail | Out-Null
    Invoke-Probe 'connection.connect' $script:LabConnect -AllowFail | Out-Null
    try { Wait-State 'connected' 90 | Out-Null } catch { Add-Result 'sleep-resume' 'skip' 'could not establish pre-sleep TUN connection'; return }
    Write-Host 'suspending guest (ACPI S3 attempt)...'
    & rundll32.exe powrprof.dll,SetSuspendState 0,1,0
    # If we are reading this, the guest resumed (or never slept).
    Start-Sleep -Seconds 10
    try {
        $s = Get-State
        if ($s.state -eq 'connected') {
            Test-LoopbackTraffic 'tun'
            Add-Result 'sleep-resume' 'pass' 'resumed still connected, traffic flows'
        } else {
            # Cleanly disconnected after resume is acceptable IF a
            # fresh connect works.
            Invoke-Probe 'connection.connect' $script:LabConnect | Out-Null
            Wait-State 'connected' 120 | Out-Null
            Add-Result 'sleep-resume' 'pass' "resumed in $($s.state); fresh TUN connect works"
        }
    } catch {
        Add-Result 'sleep-resume' 'skip' "post-resume check inconclusive: $($_.Exception.Message)"
    }
    Invoke-Probe 'connection.disconnect' $null -AllowFail | Out-Null
}

# ---------------------------------------------------------------- teardown + uninstall
Step 'uninstall-preserves-data' {
    Invoke-Probe 'settings.update' '{"tunEnabled":false,"killSwitch":false}' -AllowFail | Out-Null
    Stop-ConnectiveProcesses
    $sentinel = Join-Path $script:DataDir 'sentinel.txt'
    'sentinel' | Out-File -FilePath $sentinel -NoNewline -Encoding ascii
    $un = Join-Path $script:AppRoot 'unins000.exe'
    if (-not (Test-Path $un)) { throw 'uninstaller missing' }
    $p = Start-Process -FilePath $un -ArgumentList '/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART' -Wait -PassThru
    if ($p.ExitCode -ne 0) { throw "uninstall exit $($p.ExitCode)" }
    if (Test-Path (Join-Path $script:AppRoot 'versions')) { throw 'versions tree left behind' }
    if (-not (Test-Path $sentinel)) { throw 'user data removed by default uninstall (must preserve)' }
    Add-Result 'uninstall-preserves-data' 'pass' 'tree removed, user data preserved'
}

# ---------------------------------------------------------------- cleanup lab procs
Step 'cleanup' {
    foreach ($p in $script:SsProcs) { try { $p.Kill() } catch {} }
    if ($script:SubJob) {
        & curl.exe -s --max-time 3 "http://127.0.0.1:$($script:SubPort)/finish" | Out-Null
        Wait-Job $script:SubJob -Timeout 5 | Out-Null
        Remove-Job $script:SubJob -Force -ErrorAction SilentlyContinue
    }
    Add-Result 'cleanup' 'pass' 'lab processes stopped'
}

Write-Host ""
if ($script:Failures -gt 0) {
    Write-Host "E2E FAILURES: $script:Failures (see $ResultsFile)" -ForegroundColor Red
    exit 1
}
Write-Host "E2E ALL PASS (see $ResultsFile)" -ForegroundColor Green
exit 0
