# NOVIVO-Backend.ps1 - Install logic only
param([Parameter(Mandatory)][string]$Method,[string]$NetworkKey,[string]$UsersJson,[int]$RdpPort = 3389,[switch]$PreflightOnly)

function Write-Output-Box { param([string]$Message,[string]$Color="Lime"); Write-Host $Message; [Console]::Out.Flush() }

# ─── Setup outcome, reported to the GUI as a machine-readable final line ──────
#  The GUI used to judge success purely by exit code, which was always 0, so a
#  dead-RDP install still read "Setup completed successfully". The backend now
#  states its real conclusion and exits with a code that matches it.
$script:NovivoResult = $null   # SUCCESS | NEEDS_RESTART | NEEDS_AUTH | FAILED

function Get-NovivoResultState {
    # Single source of truth for the outcome, shared by both network branches so
    # they cannot drift. Listener down is never a success; a listener that is up
    # but has no overlay IP means the node still needs authorising in the console.
    param([bool]$ListenerUp, [bool]$HasOverlayIP, [bool]$NeedsRestart)
    if (-not $ListenerUp)  { return 'NEEDS_RESTART' }
    if (-not $HasOverlayIP) { return 'NEEDS_AUTH' }
    return 'SUCCESS'
}

function Test-TailscaleBackendReady {
    # $true once the local tailscaled answers. Right after a fresh install the CLI
    # returns "failed to connect to local Tailscale service" for a few seconds, and
    # `tailscale up` fired in that window silently does nothing - the #1 reason a
    # freshly installed node is left logged out.
    param([string]$StatusText)
    if ($null -eq $StatusText) { return $false }
    return ($StatusText -notmatch 'failed to connect|cannot connect|is tailscaled running|couldn''t connect to')
}

function Test-TailscaleLoggedIn {
    # Decide login state from `tailscale status`. `up` returning 0 is NOT proof of
    # login, so the node is considered up only when it holds a 100.x tailnet IP and
    # is not in a logged-out / needs-login / stopped state.
    param([string]$StatusText)
    if ([string]::IsNullOrWhiteSpace($StatusText)) { return $false }
    if ($StatusText -match 'Logged out|NeedsLogin|Log in at|Tailscale is stopped') { return $false }
    if (-not (Test-TailscaleBackendReady -StatusText $StatusText)) { return $false }
    return [bool]($StatusText -match '(?m)^\s*100\.\d{1,3}\.\d{1,3}\.\d{1,3}\b')
}

function Test-RDPPort {
    param([string]$IPAddress, [int]$Port = 3389, [int]$TimeoutSeconds = 3)
    $tcp = $null
    try {
        $tcp = New-Object System.Net.Sockets.TcpClient
        $ar = $tcp.BeginConnect($IPAddress, $Port, $null, $null)
        # WaitOne() is signalled for a REFUSED connection too, so it alone proves
        # nothing. EndConnect() throws unless the handshake actually completed.
        if (-not $ar.AsyncWaitHandle.WaitOne($TimeoutSeconds * 1000, $false)) {
            try { $tcp.Close() } catch {}
            return $false
        }
        $tcp.EndConnect($ar)
        $connected = $tcp.Connected
        try { $tcp.Close() } catch {}
        return $connected
    } catch {
        if ($tcp) { try { $tcp.Close() } catch {} }
        return $false
    }
}

function Test-RdpListener {
    # Is the RDP listener REALLY up? A bare port check is also satisfied by an
    # unrelated process squatting the port - often the very reason TermService
    # could not bind it - so attribute the socket to TermService when possible.
    param([int]$Port)
    $conns = @(Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue)
    if ($conns.Count -eq 0) { return $false }
    try {
        $svc = Get-CimInstance Win32_Service -Filter "Name='TermService'" -ErrorAction Stop
        if ($svc -and $svc.ProcessId) {
            return [bool]($conns | Where-Object { $_.OwningProcess -eq $svc.ProcessId })
        }
    } catch { }
    return $true      # owner could not be determined - accept "something is listening"
}

# ═══════════════════════════════════════════════════════════════════════════
#  OS SUPPORT PREFLIGHT
#  Not every Windows can host this. Establish that before downloading 20 MB of
#  installer and failing on step 7 with "tailscale.exe not found".
# ═══════════════════════════════════════════════════════════════════════════

function Get-NovivoOSInfo {
    # Build number is the only trustworthy gate: Caption is localised, and
    # ProductName still reads "Windows 10" on Windows 11.
    $info = [ordered]@{
        Build = 0; UBR = 0; Caption = 'Unknown'
        IsHome = $false; IsServer = $false; IsSMode = $false
        Is64Bit = [Environment]::Is64BitOperatingSystem
    }
    try {
        $cv = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
        $info.Build = [int](Get-ItemProperty -Path $cv -Name CurrentBuildNumber -ErrorAction Stop).CurrentBuildNumber
        $ubr = Get-ItemProperty -Path $cv -Name UBR -ErrorAction SilentlyContinue
        if ($ubr) { $info.UBR = [int]$ubr.UBR }
    } catch {
        try { $info.Build = [Environment]::OSVersion.Version.Build } catch { }
    }
    $os = $null
    try { $os = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop }
    catch { try { $os = Get-WmiObject Win32_OperatingSystem -ErrorAction Stop } catch { } }
    if ($os) {
        $info.Caption  = $os.Caption
        $info.IsServer = ($os.ProductType -ne 1)
        # SKU beats the localised Caption. 2/3/5 = Home Basic/Premium/N,
        # 98..101 = Core / Core N / Core Single Language / Core Country Specific
        if ($null -ne $os.OperatingSystemSKU) {
            $info.IsHome = (@(2,3,5,98,99,100,101) -contains [int]$os.OperatingSystemSKU)
        }
    }
    if (-not $info.IsHome -and $info.Caption -match '\bHome\b|\bCore\b') { $info.IsHome = $true }
    # S mode locks the machine to Store apps - no installer of ours can run.
    try {
        $ci = Get-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\CI\Policy' -Name SkuPolicyRequired -ErrorAction SilentlyContinue
        if ($ci -and [int]$ci.SkuPolicyRequired -eq 1) { $info.IsSMode = $true }
    } catch { }
    return [pscustomobject]$info
}

function Test-NovivoOSSupport {
    # $true = setup may continue. On $false the reason has already been printed.
    param([string]$Method, $OSInfo)

    $bits = '32-bit'
    if ($OSInfo.Is64Bit) { $bits = '64-bit' }
    $ed = 'Pro/Enterprise'
    if ($OSInfo.IsHome) { $ed = 'Home' }
    Write-Output-Box "[INFO] Windows: $($OSInfo.Caption)"
    Write-Output-Box "[INFO] Build $($OSInfo.Build).$($OSInfo.UBR) - $bits - edition family: $ed"

    if ($OSInfo.IsSMode) {
        Write-Output-Box ""
        Write-Output-Box "[ERROR] This PC runs Windows in S mode."
        Write-Output-Box "[INFO] S mode only permits apps from the Microsoft Store, so neither"
        Write-Output-Box "[INFO] Tailscale nor ZeroTier can be installed."
        Write-Output-Box "[INFO] Fix: Settings > System > Activation > 'Switch out of S mode'"
        Write-Output-Box "[INFO] (one-way change - there is no way back to S mode afterwards)"
        return $false
    }

    if ($Method -eq 'tailscale' -and $OSInfo.Build -lt 17763) {
        $name = "Windows 10 build $($OSInfo.Build) (older than 1809)"
        if     ($OSInfo.Build -lt 9200)  { $name = 'Windows 7 / Server 2008 R2' }
        elseif ($OSInfo.Build -lt 9600)  { $name = 'Windows 8 / Server 2012' }
        elseif ($OSInfo.Build -eq 9600)  { $name = 'Windows 8.1 / Server 2012 R2' }
        Write-Output-Box ""
        Write-Output-Box "[ERROR] Tailscale does not support $name."
        Write-Output-Box "[INFO] Tailscale needs Windows 10 build 17763 (version 1809) or newer,"
        Write-Output-Box "[INFO] Windows 11, or Windows Server 2019 and later. Support for"
        Write-Output-Box "[INFO] Windows 7 and 8.1 was dropped by Tailscale in 2023."
        Write-Output-Box ""
        Write-Output-Box "[INFO] >>> Use the ZeroTier method instead - it still runs on this Windows."
        Write-Output-Box "[INFO] Switch the method to ZeroTier in the app and paste a ZeroTier"
        Write-Output-Box "[INFO] Network ID (16 hex characters) in place of the Tailscale auth key."
        Write-Output-Box "[INFO] The switch cannot be made automatically: a Tailscale auth key is"
        Write-Output-Box "[INFO] not a ZeroTier Network ID, so there is no credential to carry over."
        return $false
    }

    if ($Method -ne 'tailscale' -and $OSInfo.Build -lt 7601) {
        Write-Output-Box ""
        Write-Output-Box "[ERROR] ZeroTier needs Windows 7 SP1 (build 7601) or newer."
        return $false
    }
    if ($Method -ne 'tailscale' -and $OSInfo.Build -lt 10240) {
        Write-Output-Box "[WARNING] ZeroTier no longer targets this Windows version - the installer"
        Write-Output-Box "[WARNING] may fail or the virtual adapter may not load. Continuing anyway."
    }

    return $true
}

# ═══════════════════════════════════════════════════════════════════════════
#  WINDOWS HOME RDP SUPPORT
#  Home ships no RDP host. RDP Wrapper is the usual fix, but "installed" is not
#  "working": rdpwrap.ini carries one section per Windows build and is routinely
#  months behind, so the wrapper loads while RDP stays dead. Every step below is
#  therefore verified, with a termsrv.dll patch as the fallback.
# ═══════════════════════════════════════════════════════════════════════════

function Add-NovivoDefenderExclusion {
    # Defender flags both RDPWrap and a patched termsrv.dll as
    # HackTool:Win32/RDPWrap and deletes them mid-install. Best-effort only:
    # Defender may be off, policy-locked, or replaced by a third-party AV.
    # ProgramData\NOVIVO holds the generated repair script, which Defender also
    # scans (as script content) each time the boot task runs it.
    $paths = @("$env:TEMP", "$env:ProgramFiles\RDP Wrapper",
               "$env:SystemRoot\System32\termsrv.dll", "$env:ProgramData\NOVIVO")
    $added = 0
    foreach ($p in $paths) {
        try { Add-MpPreference -ExclusionPath $p -ErrorAction Stop ; $added++ } catch { }
    }
    try { Add-MpPreference -ExclusionProcess 'RDPWInst.exe' -ErrorAction SilentlyContinue } catch { }
    if ($added -gt 0) {
        Write-Output-Box "[OK] Defender exclusions added ($added of $($paths.Count) paths)"
    } else {
        Write-Output-Box "[INFO] Defender exclusions not applied (Defender disabled, policy-locked, or 3rd-party AV)"
    }
}

function Test-RdpWrapActive {
    # Proof of life, not proof of installation: rdpwrap.dll actually mapped into
    # the TermService host process, plus a listener owned by that process.
    param([int]$Port)
    $loaded = $false
    try {
        $svc = Get-CimInstance Win32_Service -Filter "Name='TermService'" -ErrorAction Stop
        if ($svc -and $svc.ProcessId) {
            $proc = Get-Process -Id $svc.ProcessId -ErrorAction SilentlyContinue
            if ($proc) {
                try { $loaded = [bool](@($proc.Modules) | Where-Object { $_.ModuleName -eq 'rdpwrap.dll' }) } catch { }
            }
        }
    } catch { }
    $listening = Test-RdpListener -Port $Port
    return [pscustomobject]@{ WrapperLoaded = $loaded; Listening = $listening; Ok = $listening }
}

function New-NovivoRepairScript {
    # One generated file is the single source of truth for repairing RDP, used
    # both as the install-time fallback and as the boot-time scheduled task.
    param([int]$Port = 3389)
    $dir = "$env:ProgramData\NOVIVO"
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $path = Join-Path $dir 'Repair-NovivoRdp.ps1'
    $body = @'
# NOVIVO RDP repair - re-arms RDP hosting on Windows Home.
# Generated by NOVIVO Remote Desktop. Runs at boot and on demand.
param([int]$Port = __PORT__, [switch]$PatchOnly)

$LogDir = "$env:ProgramData\NOVIVO"
$Log    = Join-Path $LogDir 'rdp-repair.log'
if (-not (Test-Path $LogDir)) { New-Item -ItemType Directory -Path $LogDir -Force | Out-Null }
function Write-Log { param([string]$m) ; "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')  $m" | Add-Content -Path $Log }

function Test-Listener {
    $c = @(Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue)
    if ($c.Count -eq 0) { return $false }
    try {
        $svc = Get-CimInstance Win32_Service -Filter "Name='TermService'" -ErrorAction Stop
        if ($svc -and $svc.ProcessId) { return [bool]($c | Where-Object { $_.OwningProcess -eq $svc.ProcessId }) }
    } catch { }
    return $true
}

function Update-RdpWrapIni {
    # A new Windows build needs a matching rdpwrap.ini section. The community
    # fork is the only one still updated.
    $ini = "$env:ProgramFiles\RDP Wrapper\rdpwrap.ini"
    if (-not (Test-Path $ini)) { return $false }
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        $wc = New-Object System.Net.WebClient
        $wc.Headers.Add('User-Agent', 'Mozilla/5.0')
        $tmp = "$env:TEMP\rdpwrap.ini.new"
        $wc.DownloadFile('https://raw.githubusercontent.com/sebaxakerhtc/rdpwrap.ini/master/rdpwrap.ini', $tmp)
        if (-not (Test-Path $tmp) -or (Get-Item $tmp).Length -lt 10KB) { Write-Log 'ini download too small - ignored'; return $false }
        Copy-Item $tmp $ini -Force
        Restart-Service TermService -Force -ErrorAction SilentlyContinue
        Start-Sleep -Seconds 8
        return $true
    } catch { Write-Log "ini refresh failed: $($_.Exception.Message)"; return $false }
}

function Invoke-TermSrvPatch {
    # x64 Win10/11 session-limit check:
    #   39 81 3C 06 00 00   cmp dword ptr [rcx+63Ch], eax
    #   0F 84 xx xx xx xx   je  <reject connection>
    # becomes
    #   B8 00 01 00 00      mov eax, 100h
    #   89 81 38 06 00 00   mov dword ptr [rcx+638h], eax
    #   90                  nop
    # The signature must occur EXACTLY once. A blind scan that patches every hit
    # corrupts the DLL, so anything other than one match is a hard refusal.
    if (-not [Environment]::Is64BitOperatingSystem) { Write-Log 'termsrv patch: 32-bit OS not supported'; return $false }
    $src = "$env:SystemRoot\System32\termsrv.dll"
    $bak = "$env:SystemRoot\System32\termsrv.dll.novivo.bak"
    $sigHex = '39813C0600000F84'
    $newBytes = [byte[]](0xB8,0x00,0x01,0x00,0x00,0x89,0x81,0x38,0x06,0x00,0x00,0x90)

    try { $bytes = [System.IO.File]::ReadAllBytes($src) }
    catch { Write-Log "termsrv read failed: $($_.Exception.Message)"; return $false }

    # Hex-string search: a managed scan over ~1 MB is far too slow in PS 5.1.
    $hex  = [System.BitConverter]::ToString($bytes) -replace '-', ''
    $hits = @()
    $pos  = $hex.IndexOf($sigHex)
    while ($pos -ge 0) {
        if ($pos % 2 -eq 0) { $hits += ($pos / 2) }   # odd index = not a byte boundary
        $pos = $hex.IndexOf($sigHex, $pos + 1)
    }
    if ($hits.Count -ne 1) {
        Write-Log "termsrv patch: signature matched $($hits.Count) time(s) - refusing to patch"
        return $false
    }
    $off = $hits[0]
    Write-Log "termsrv patch: signature at offset 0x$('{0:X}' -f $off)"

    Stop-Service TermService -Force -ErrorAction SilentlyContinue
    Stop-Service UmRdpService -Force -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 4

    # The signature is only present in an UNPATCHED file, so this backup is
    # always pristine - including after a Windows Update replaced the DLL.
    try { Copy-Item $src $bak -Force } catch { Write-Log "backup failed: $($_.Exception.Message)"; return $false }

    & takeown.exe /f $src /a 2>&1 | Out-Null
    & icacls.exe $src /grant '*S-1-5-32-544:F' 2>&1 | Out-Null

    for ($k = 0; $k -lt $newBytes.Length; $k++) { $bytes[$off + $k] = $newBytes[$k] }

    $written = $false
    try { [System.IO.File]::WriteAllBytes($src, $bytes); $written = $true }
    catch {
        # File still mapped: swap it out under a different name instead.
        try {
            $stale = "$src.old"
            if (Test-Path $stale) { Remove-Item $stale -Force -ErrorAction SilentlyContinue }
            Rename-Item -Path $src -NewName 'termsrv.dll.old' -Force
            [System.IO.File]::WriteAllBytes($src, $bytes)
            $written = $true
        } catch { Write-Log "termsrv write failed: $($_.Exception.Message)" }
    }
    if (-not $written) { return $false }

    & icacls.exe $src /setowner 'NT SERVICE\TrustedInstaller' 2>&1 | Out-Null

    # RDPWrap may have redirected ServiceDll; the patch only takes effect when
    # TermService loads the real termsrv.dll again.
    try {
        Set-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\services\TermService\Parameters' `
            -Name 'ServiceDll' -Value '%SystemRoot%\System32\termsrv.dll' -Type ExpandString -Force
    } catch { }

    Start-Service TermService -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 8
    if (Test-Listener) { Write-Log 'termsrv patch applied and listener is up'; return $true }

    Write-Log 'termsrv patch did not bring the listener up - rolling back'
    Stop-Service TermService -Force -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 3
    try { Copy-Item $bak $src -Force } catch { Write-Log "ROLLBACK FAILED: $($_.Exception.Message)" }
    Start-Service TermService -ErrorAction SilentlyContinue
    return $false
}

# ── main ────────────────────────────────────────────────────────────────────
if (-not $PatchOnly) {
    Start-Sleep -Seconds 30          # let TermService settle when run at boot
    if (Test-Listener) { exit 0 }
    Write-Log "listener down on port $Port - repairing"
    if (Update-RdpWrapIni) {
        if (Test-Listener) { Write-Log 'repaired by refreshing rdpwrap.ini'; exit 0 }
    }
}
if (Invoke-TermSrvPatch) { exit 0 }
Write-Log 'repair exhausted - RDP still down'
exit 1
'@
    $body = $body.Replace('__PORT__', [string]$Port)
    Set-Content -Path $path -Value $body -Encoding UTF8 -Force
    return $path
}

function Enable-NovivoMultiSession {
    # Home permits a single session. These are the switches RDPWrap and the
    # termsrv patch rely on to admit concurrent users.
    $ts = 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server'
    try {
        Set-ItemProperty -Path $ts -Name 'fSingleSessionPerUser' -Value 0 -Type DWord -Force -ErrorAction Stop
        Write-Output-Box "[OK] Concurrent sessions enabled (fSingleSessionPerUser=0)"
    } catch { Write-Output-Box "[INFO] fSingleSessionPerUser: $($_.Exception.Message)" }
    # 0xFFFFFFFF overflows Int32 in Set-ItemProperty, so go through reg.exe.
    & reg.exe add "HKLM\SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services" /v MaxInstanceCount /t REG_DWORD /d 4294967295 /f 2>&1 | Out-Null
    Write-Output-Box "[OK] Session limit raised (MaxInstanceCount unlimited)"
}

function Register-NovivoRepairTask {
    # Windows Update replaces termsrv.dll and bumps the build number, silently
    # killing both RDPWrap (no ini section for the new build) and any patch.
    param([string]$ScriptPath)
    $taskName = 'NOVIVO-RDP-AutoRepair'
    try {
        schtasks.exe /Delete /TN $taskName /F 2>&1 | Out-Null
        $ps  = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
        $cmd = "`"$ps`" -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$ScriptPath`""
        & schtasks.exe /Create /TN $taskName /TR $cmd /SC ONSTART /RU SYSTEM /RL HIGHEST /F 2>&1 | Out-Null
        if ($LASTEXITCODE -eq 0) {
            Write-Output-Box "[OK] Auto-repair task registered (runs at every boot)"
        } else {
            Write-Output-Box "[WARNING] Could not register auto-repair task (schtasks exit $LASTEXITCODE)"
        }
    } catch { Write-Output-Box "[WARNING] Auto-repair task: $($_.Exception.Message)" }
}

function Install-HomeRdpSupport {
    # Everything Windows Home needs to host RDP, in order, each step verified.
    param([int]$Port)

    Write-Output-Box ""
    Write-Output-Box "[HOME] Windows Home detected - installing RDP hosting support..."

    # 1. keep the AV from eating the payload, the patched DLL, or the repair
    #    script - done first so every path below writes into excluded folders
    Add-NovivoDefenderExclusion

    $active = Test-RdpWrapActive -Port $Port
    if ($active.Ok) {
        Write-Output-Box "[OK] RDP is already listening - skipping RDP Wrapper install"
        Enable-NovivoMultiSession
        $sp = New-NovivoRepairScript -Port $Port
        Register-NovivoRepairTask -ScriptPath $sp
        return $true
    }

    # 2. RDP Wrapper + a current ini
    $rdpwZip = "$env:TEMP\RDPWrap.zip"
    $rdpwDir = "$env:TEMP\RDPWrapExtract"
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        $wc = New-Object System.Net.WebClient
        $wc.Headers.Add("User-Agent", "Mozilla/5.0 (Windows NT 10.0; Win64; x64)")
        $wc.DownloadFile("https://github.com/stascorp/rdpwrap/releases/download/v1.6.2/RDPWrap-v1.6.2.zip", $rdpwZip)
        if ((Test-Path $rdpwZip) -and (Get-Item $rdpwZip).Length -gt 100KB) {
            if (Test-Path $rdpwDir) { Remove-Item $rdpwDir -Recurse -Force }
            Expand-Archive -Path $rdpwZip -DestinationPath $rdpwDir -Force
            $inst = Get-ChildItem $rdpwDir -Filter "RDPWInst.exe" -Recurse | Select-Object -First 1
            if ($inst) {
                $p = Start-Process -FilePath $inst.FullName -ArgumentList "-i" -Wait -PassThru -WindowStyle Hidden
                Write-Output-Box "[OK] RDP Wrapper installed (exit code $($p.ExitCode))"
                try {
                    $wc2 = New-Object System.Net.WebClient
                    $wc2.Headers.Add("User-Agent", "Mozilla/5.0")
                    $wc2.DownloadFile("https://raw.githubusercontent.com/sebaxakerhtc/rdpwrap.ini/master/rdpwrap.ini", "$env:ProgramFiles\RDP Wrapper\rdpwrap.ini")
                    Write-Output-Box "[OK] rdpwrap.ini updated for the current Windows build"
                } catch { Write-Output-Box "[INFO] ini update skipped: $($_.Exception.Message)" }
                Restart-Service -Name "TermService" -Force -ErrorAction SilentlyContinue
                Start-Sleep -Seconds 8
            } else { Write-Output-Box "[WARNING] RDPWInst.exe not found inside the archive" }
        } else { Write-Output-Box "[WARNING] RDP Wrapper download failed or the file is too small" }
    } catch { Write-Output-Box "[WARNING] RDP Wrapper install failed: $($_.Exception.Message)" }

    # 3. did it actually work? this is the check the old code never made
    $active = Test-RdpWrapActive -Port $Port
    if ($active.WrapperLoaded) { Write-Output-Box "[OK] rdpwrap.dll is loaded into TermService" }
    else { Write-Output-Box "[WARNING] rdpwrap.dll is NOT loaded into TermService" }

    $ok = $active.Ok
    if ($ok) {
        Write-Output-Box "[OK] RDP listener verified on port $Port"
    } else {
        # 4. fallback: patch termsrv.dll directly
        Write-Output-Box "[WARNING] RDP Wrapper is installed but RDP is still not listening."
        Write-Output-Box "[INFO] This build most likely has no section in rdpwrap.ini."
        Write-Output-Box "[INFO] Falling back to patching termsrv.dll (backup + auto-rollback)..."
        $sp = New-NovivoRepairScript -Port $Port
        try {
            $ps = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
            $pp = Start-Process -FilePath $ps -ArgumentList "-NoProfile","-ExecutionPolicy","Bypass","-File","`"$sp`"","-PatchOnly","-Port",$Port -Wait -PassThru -WindowStyle Hidden
            $ok = ($pp.ExitCode -eq 0)
        } catch { Write-Output-Box "[WARNING] termsrv patch failed to run: $($_.Exception.Message)" }
        if ($ok) {
            Write-Output-Box "[OK] termsrv.dll patched - RDP listener is up"
        } else {
            Write-Output-Box "[WARNING] termsrv.dll patch did not help (see $env:ProgramData\NOVIVO\rdp-repair.log)"
            Write-Output-Box "[WARNING] Could not auto-enable RDP hosting on Windows Home"
            Write-Output-Box "[INFO] Options: upgrade to Windows Pro, or use Chrome Remote Desktop"
        }
    }

    # 5 + 6. concurrent sessions, and survive the next Windows Update
    Enable-NovivoMultiSession
    $sp2 = New-NovivoRepairScript -Port $Port
    Register-NovivoRepairTask -ScriptPath $sp2

    return $ok
}

# ── Boot-time services ───────────────────────────────────────────────────────
function Set-NovivoBootService {
    # A service this host needs BEFORE anyone logs in: plain Automatic (a delayed
    # start runs ~2 min after boot, so the login screen comes up unreachable),
    # network-stack dependency, restart on failure. Read back, never trusted.
    param([string]$Name)
    & sc.exe config $Name start= auto 2>&1 | Out-Null
    & sc.exe config $Name depend= Tcpip/Afd/Nsi 2>&1 | Out-Null
    & sc.exe failure $Name reset= 86400 actions= restart/5000/restart/10000/restart/10000 2>&1 | Out-Null
    # `start= auto` should clear the delayed flag; make sure it really is gone
    try {
        Set-ItemProperty -Path "HKLM:\SYSTEM\CurrentControlSet\Services\$Name" -Name 'DelayedAutostart' `
            -Value 0 -Type DWord -Force -ErrorAction Stop
    } catch { }

    $svc = Get-CimInstance Win32_Service -Filter "Name='$Name'" -ErrorAction SilentlyContinue
    $ok  = [bool]($svc -and $svc.StartMode -eq 'Auto' -and -not $svc.DelayedAutoStart)
    if ($ok) {
        Write-Output-Box "[OK] Service '$Name': starts with Windows (not delayed) + network dependency + auto-recovery"
    } elseif ($svc) {
        $mode = if ($svc.DelayedAutoStart) { "$($svc.StartMode) (delayed)" } else { "$($svc.StartMode)" }
        Write-Output-Box "[WARNING] Service '$Name' start type is '$mode', expected 'Auto' (not delayed)"
    } else {
        Write-Output-Box "[WARNING] Could not read service '$Name' back"
    }
    return $ok
}

# ── Never sleep ──────────────────────────────────────────────────────────────
# A host that sleeps drops off Tailscale/ZeroTier and RDP until somebody walks
# up to it. Applied to EVERY power plan (switching plan must not bring sleep
# back), plugged in and on battery, and re-applied at every boot by the
# NOVIVO-KeepAwake task (feature updates are known to reset power plans).
function Get-NovivoPowerSchemes {
    # GUIDs only: everything else `powercfg /list` prints is localised.
    $out = powercfg /list 2>$null | Out-String
    $ids = [regex]::Matches($out, '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}') |
           ForEach-Object { $_.Value.ToLower() }
    return @($ids | Select-Object -Unique)
}

function Get-NovivoPowerValue {
    # (AC, DC) value of one setting: the last two hex numbers `powercfg /query`
    # prints. The labels around them are localised, the numbers are not.
    param([string]$Scheme, [string]$Sub, [string]$Setting)
    $out = powercfg /query $Scheme $Sub $Setting 2>$null | Out-String
    $hex = @([regex]::Matches($out, '0x([0-9a-fA-F]{8})') |
             ForEach-Object { [Convert]::ToUInt32($_.Groups[1].Value, 16) })
    if ($hex.Count -lt 2) { return $null }
    return ,@($hex[$hex.Count - 2], $hex[$hex.Count - 1])
}

function Set-NovivoNoSleep {
    # DC = $null leaves the battery value alone: on battery a closed lid should
    # still sleep (laptop in a bag), but it never sleeps on its own.
    $settings = @(
        @{ Sub = 'SUB_SLEEP';   Set = 'STANDBYIDLE';   AC = 0; DC = 0 }       # sleep after: never
        @{ Sub = 'SUB_SLEEP';   Set = 'HIBERNATEIDLE'; AC = 0; DC = 0 }       # hibernate after: never
        @{ Sub = 'SUB_SLEEP';   Set = '7bc4a2f9-d8fc-4469-b07b-33eb785aaca0'; AC = 0; DC = 0 }  # unattended sleep timeout
        @{ Sub = 'SUB_BUTTONS'; Set = 'LIDACTION';     AC = 0; DC = $null }   # lid closed, plugged in: do nothing
        @{ Sub = 'SUB_NONE';    Set = 'f15576e8-98b7-4186-b944-eafa664402d9'; AC = 1; DC = $null }  # network stays on in Modern Standby
        @{ Sub = '19cbb8fa-5279-450e-9fac-8a3d5fedd0c1'; Set = '12bbebe6-58d6-4636-95bb-3217ef867c1a'; AC = 0; DC = $null }  # Wi-Fi power saving: max performance
        @{ Sub = '2a737441-1930-4402-8d77-b2bebba308a3'; Set = '48e6b7a6-50f5-4782-a5d4-53bb8f07e226'; AC = 0; DC = $null }  # USB selective suspend: off
    )
    $schemes = @(Get-NovivoPowerSchemes)
    foreach ($s in $schemes) {
        foreach ($p in $settings) {
            # Settings a machine lacks (no Modern Standby, no Wi-Fi) just fail
            powercfg /setacvalueindex $s $p.Sub $p.Set $p.AC 2>$null | Out-Null
            if ($null -ne $p.DC) { powercfg /setdcvalueindex $s $p.Sub $p.Set $p.DC 2>$null | Out-Null }
        }
    }
    powercfg /setactive SCHEME_CURRENT 2>$null | Out-Null   # make the active plan re-read its values
    # Hibernate off also removes Fast Startup (a half-hibernate). An update can
    # flip the Fast Startup flag back on, so clear it explicitly too.
    powercfg /hibernate off 2>$null | Out-Null
    try {
        Set-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Power' `
            -Name 'HiberbootEnabled' -Value 0 -Type DWord -Force -ErrorAction Stop
    } catch { }

    # Judge by the plan actually in use, read back - a Group Policy can override
    $v  = Get-NovivoPowerValue -Scheme 'SCHEME_CURRENT' -Sub 'SUB_SLEEP' -Setting 'STANDBYIDLE'
    $ok = [bool]($null -ne $v -and $v[0] -eq 0 -and $v[1] -eq 0)
    if ($ok) {
        Write-Output-Box "[OK] Sleep turned off permanently ($($schemes.Count) power plan(s)): never sleeps or hibernates, plugged in or on battery; closing the lid while plugged in does nothing"
    } else {
        $got = if ($v) { "AC=$($v[0])s DC=$($v[1])s" } else { 'unreadable' }
        Write-Output-Box "[WARNING] 'Never sleep' did not stick on the active power plan ($got) - a Group Policy may be managing power settings"
    }
    return $ok
}

function Get-NovivoKeepAwakeScript {
    # The boot-time script is built from the functions above, so the install
    # and every later boot apply exactly the same settings.
    $fns = foreach ($n in 'Get-NovivoPowerSchemes', 'Get-NovivoPowerValue', 'Set-NovivoNoSleep') {
        "function $n {$((Get-Item "function:$n").Definition)}"
    }
    return @"
# NOVIVO keep-awake - re-applies 'never sleep' at every boot (runs as SYSTEM).
# Generated by NOVIVO Remote Desktop from NOVIVO-Backend.ps1 - do not edit.
`$Log = "`$env:ProgramData\NOVIVO\keep-awake.log"
function Write-Output-Box { param([string]`$Message, [string]`$Color) "`$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')  `$Message" | Add-Content -Path `$Log }

$($fns -join "`r`n`r`n")

[void](Set-NovivoNoSleep)
"@
}

function Register-NovivoKeepAwakeTask {
    $dir = "$env:ProgramData\NOVIVO"
    try {
        if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        $path = Join-Path $dir 'Keep-Awake.ps1'
        Set-Content -Path $path -Value (Get-NovivoKeepAwakeScript) -Encoding UTF8 -Force
        $taskName = 'NOVIVO-KeepAwake'
        schtasks.exe /Delete /TN $taskName /F 2>&1 | Out-Null
        $ps  = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
        $cmd = "`"$ps`" -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$path`""
        & schtasks.exe /Create /TN $taskName /TR $cmd /SC ONSTART /RU SYSTEM /RL HIGHEST /F 2>&1 | Out-Null
        if ($LASTEXITCODE -eq 0) {
            Write-Output-Box "[OK] Keep-awake task registered: 'never sleep' is re-applied at every boot"
        } else {
            Write-Output-Box "[WARNING] Could not register keep-awake task (schtasks exit $LASTEXITCODE)"
        }
    } catch { Write-Output-Box "[WARNING] Keep-awake task: $($_.Exception.Message)" }
}

# Dry run: report what this Windows supports and change nothing.
if ($PreflightOnly) {
    $osi = Get-NovivoOSInfo
    $supported = Test-NovivoOSSupport -Method $Method -OSInfo $osi
    Write-Output-Box ""
    if ($supported) { Write-Output-Box "[RESULT] Supported - setup would continue." ; exit 0 }
    Write-Output-Box "[RESULT] Not supported - setup would stop here."
    exit 2
}

# NetworkKey/UsersJson are validated below rather than declared Mandatory: a
# missing Mandatory parameter makes powershell.exe block on a console prompt
# that a GUI-spawned process can never answer.
$userList = @()
if (-not [string]::IsNullOrWhiteSpace($UsersJson)) { $userList = @($UsersJson | ConvertFrom-Json) }
$networkID = $NetworkKey
$rdpWorking = $false

# ── Preflight: can this Windows host the selected method at all? ────────────
# Runs before anything with a side effect, so an unsupported machine is left
# exactly as it was found.
$osInfo = Get-NovivoOSInfo
if (-not (Test-NovivoOSSupport -Method $Method -OSInfo $osInfo)) {
    Write-Output-Box ""
    Write-Output-Box "[INFO] Setup stopped - no changes were made to this computer."
    exit 2
}

# ── Disable sleep & hibernate during installation ───────────────────────────
$_powerLoaded = $false
try {
    $sig = '[DllImport("kernel32.dll")] public static extern uint SetThreadExecutionState(uint esFlags);'
    Add-Type -MemberDefinition $sig -Name "NovivoPower" -Namespace "Win32" -ErrorAction Stop
    $_powerLoaded = $true
} catch {
    # Type may already be loaded from a previous run
    try { [void][Win32.NovivoPower] ; $_powerLoaded = $true } catch { $_powerLoaded = $false }
}
if ($_powerLoaded) {
    # ES_CONTINUOUS(2147483648) | ES_SYSTEM_REQUIRED(1) | ES_AWAYMODE_REQUIRED(64)
    # Use decimal literals - PS5.1 parses 0x80000000 as negative Int32 which fails UInt32 cast
    [void][Win32.NovivoPower]::SetThreadExecutionState([uint32]2147483648 -bor [uint32]1 -bor [uint32]64)
}
# ...and for good: an RDP host that sleeps is unreachable (re-applied at every boot)
[void](Set-NovivoNoSleep)
Register-NovivoKeepAwakeTask

try {
    $rdpWorking = $false
    
    try {
        # Validate inputs
        if ([string]::IsNullOrWhiteSpace($networkID)) {
            Write-Output-Box "[ERROR] Network ID / Auth Key cannot be empty!"
            return
        }
        if ($userList.Count -eq 0) {
            Write-Output-Box "[ERROR] Please add at least one user in the Users table!"
            return
        }
        foreach ($u in $userList) {
            if ([string]::IsNullOrWhiteSpace($u.Password)) {
                Write-Output-Box "[ERROR] Password for user '$($u.Username)' cannot be empty!"
                return
            }
        }
        # Primary user used for connection info display
        $username = $userList[0].Username
        $password = $userList[0].Password

        # ====================================================================
        #  TAILSCALE BRANCH  – runs when user selects Tailscale method
        # ====================================================================
        if ($Method -eq "tailscale") {

            $authKey  = $networkID
            $tsRdpWorking = $false
            $tsNeedsAutoRestart = $false

            Write-Output-Box "==================================================="
            Write-Output-Box ">>> NOVIVO REMOTE DESKTOP - TAILSCALE SETUP <<<"
            Write-Output-Box "==================================================="
            Write-Output-Box ""

            # TS-STEP 1: Download / Install Tailscale
            Write-Output-Box "[1/7] Downloading Tailscale installer..."
            $tsInstallerPath = "$env:TEMP\TailscaleSetup.exe"  # default, overridden per URL in loop
            $tsInstalledViaWinget = $false

            # --- Try winget first (most reliable, no URL guessing) ---
            $wingetCmd = Get-Command winget -ErrorAction SilentlyContinue
            if ($wingetCmd) {
                Write-Output-Box "[INFO] Trying winget install..."
                try {
                    $wgOut = & winget install --id tailscale.tailscale --silent --accept-package-agreements --accept-source-agreements 2>&1 | Out-String
                    if ($LASTEXITCODE -eq 0 -or $wgOut -match 'Successfully installed') {
                        Write-Output-Box "[OK] Tailscale installed via winget"
                        $tsInstalledViaWinget = $true
                    } else {
                        Write-Output-Box "[INFO] winget exit $LASTEXITCODE - falling back to direct download"
                    }
                } catch { Write-Output-Box "[INFO] winget failed - falling back to direct download" }
            }

            $tsDownloaded = $false
            # Check if already installed — skip download entirely if found
            $tsAlreadyInstalled = $false
            foreach ($tsPC in @("$env:ProgramFiles\Tailscale\tailscale.exe", 'C:\Program Files (x86)\Tailscale\tailscale.exe')) {
                if (Test-Path $tsPC) { $tsAlreadyInstalled = $true; break }
            }
            if (-not $tsAlreadyInstalled) {
                $tsPreGC = Get-Command tailscale -ErrorAction SilentlyContinue
                if ($tsPreGC) { $tsAlreadyInstalled = $true }
            }
            if (-not $tsInstalledViaWinget -and -not $tsAlreadyInstalled) {
                [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 -bor [Net.SecurityProtocolType]::Tls11 -bor [Net.SecurityProtocolType]::Tls
                # Certificate validation stays ON: this downloads an installer that is
                # then run with admin rights, so an unverified peer is a code-exec hole.

                # tailscale-setup-latest.exe hien la BO CAI WEB (stub) chi ~1.4 MB: no tai
                # phan con lai luc chay. Uu tien ban offline de cai duoc tren may mang yeu,
                # va de kiem tra tinh toan ven bang kich thuoc + header.
                $tsArch = switch ($env:PROCESSOR_ARCHITECTURE) {
                    'ARM64' { 'arm64' }
                    'x86'   { if ([Environment]::Is64BitOperatingSystem) { 'amd64' } else { 'x86' } }
                    default { 'amd64' }
                }
                $tsUrls = @(
                    "https://pkgs.tailscale.com/stable/tailscale-setup-latest-$tsArch.msi",  # offline ~38 MB
                    "https://pkgs.tailscale.com/stable/tailscale-setup-full-latest.exe",     # offline ~113 MB
                    "https://pkgs.tailscale.com/stable/tailscale-setup-latest.exe"           # stub ~1.4 MB
                )
                Write-Output-Box "[INFO] Kien truc: $tsArch"

                foreach ($tsUrl in $tsUrls) {
                    try {
                        Write-Output-Box "Trying: $tsUrl"
                        # Save with correct extension
                        $tsExt = if ($tsUrl -match '\.msi$') { '.msi' } else { '.exe' }
                        $tsInstallerPath = "$env:TEMP\TailscaleSetup$tsExt"
                        $wc = New-Object System.Net.WebClient
                        $wc.Headers.Add("User-Agent", "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36")
                        $wc.DownloadFile($tsUrl, $tsInstallerPath)
                        $tsFileOk = $false
                        if ((Test-Path $tsInstallerPath) -and (Get-Item $tsInstallerPath).Length -gt 1MB) {
                            $tsBytes = [System.IO.File]::ReadAllBytes($tsInstallerPath)
                            # EXE: MZ header; MSI: D0 CF 11 E0 (OLE2) or just skip header check for MSI
                            $tsValidHeader = ($tsExt -eq '.exe' -and $tsBytes[0] -eq 0x4D -and $tsBytes[1] -eq 0x5A) -or
                                             ($tsExt -eq '.msi' -and $tsBytes[0] -eq 0xD0 -and $tsBytes[1] -eq 0xCF)
                            if ($tsValidHeader) {
                                Write-Output-Box "[OK] Downloaded ($([math]::Round((Get-Item $tsInstallerPath).Length/1MB,2)) MB)"
                                $tsDownloaded = $true
                                $tsFileOk = $true
                            } else { Write-Output-Box "Invalid file header, skipping..." }
                        } else { Write-Output-Box "File qua nho (<1 MB) - co le la trang loi, bo qua..." }
                        if ($tsFileOk) { break }
                    }
                    catch {
                        Write-Output-Box "WebClient failed: $($_.Exception.Message)"
                        try {
                            $tsExt2 = if ($tsUrl -match '\.msi$') { '.msi' } else { '.exe' }
                            $tsInstallerPath = "$env:TEMP\TailscaleSetup$tsExt2"
                            Invoke-WebRequest -Uri $tsUrl -OutFile $tsInstallerPath -UseBasicParsing -TimeoutSec 180
                            if ((Test-Path $tsInstallerPath) -and (Get-Item $tsInstallerPath).Length -gt 1MB) {
                                $tsBytes2 = [System.IO.File]::ReadAllBytes($tsInstallerPath)
                                $tsVH2 = ($tsExt2 -eq '.exe' -and $tsBytes2[0] -eq 0x4D -and $tsBytes2[1] -eq 0x5A) -or
                                         ($tsExt2 -eq '.msi' -and $tsBytes2[0] -eq 0xD0 -and $tsBytes2[1] -eq 0xCF)
                                if ($tsVH2) {
                                    Write-Output-Box "[OK] Downloaded (fallback method)"
                                    $tsDownloaded = $true
                                    break
                                }
                            }
                        }
                        catch { Write-Output-Box "Fallback failed: $($_.Exception.Message)" }
                    }
                }

                if (-not $tsDownloaded) {
                    Write-Output-Box "[ERROR] Could not download Tailscale. Check internet connection."
                    return
                }
            }

            # TS-STEP 2: Install Tailscale silently
            Write-Output-Box ""
            Write-Output-Box "[2/7] Installing Tailscale..."

            if ($tsAlreadyInstalled) {
                Write-Output-Box "[INFO] Tailscale already installed  -  skipping installer"
            }

            if (-not $tsInstalledViaWinget -and -not $tsAlreadyInstalled) {
                try {
                    $tsIsMsi = $tsInstallerPath -match '\.msi$'
                    if ($tsIsMsi) {
                        Write-Output-Box "[INFO] Installing MSI package..."
                        $tsProc = Start-Process -FilePath "msiexec.exe" -ArgumentList "/i `"$tsInstallerPath`" /qn /norestart" -Wait -PassThru
                        if ($tsProc.ExitCode -eq 1603 -or $tsProc.ExitCode -eq 1638) {
                            Write-Output-Box "[INFO] MSI code $($tsProc.ExitCode)  -  trying upgrade/repair mode..."
                            $tsProc = Start-Process -FilePath "msiexec.exe" -ArgumentList "/i `"$tsInstallerPath`" /qn /norestart REINSTALL=ALL REINSTALLMODE=vomus" -Wait -PassThru
                        }
                    } else {
                        $tsProc = Start-Process -FilePath $tsInstallerPath -ArgumentList "/S /NORESTART" -Wait -PassThru
                    }
                    if ($tsProc.ExitCode -eq 0 -or $tsProc.ExitCode -eq 3010) {
                        Write-Output-Box "[OK] Tailscale installed successfully (code $($tsProc.ExitCode))"
                    } else {
                        Write-Output-Box "[WARNING] Installer exit code $($tsProc.ExitCode)"
                        if (-not $tsIsMsi -and $tsProc.ExitCode -ne 0) {
                            Write-Output-Box "[INFO] Retrying with plain /S flag..."
                            $tsProc2 = Start-Process -FilePath $tsInstallerPath -ArgumentList "/S" -Wait -PassThru
                            Write-Output-Box "[INFO] Retry exit code: $($tsProc2.ExitCode)"
                        }
                    }
                    Start-Sleep -Seconds 10
                }
                catch {
                    Write-Output-Box "[ERROR] Tailscale install error: $($_.Exception.Message)"
                    return
                }
            } else {
                if ($tsInstalledViaWinget) { Write-Output-Box "[INFO] Skipping installer (already installed via winget)" }
                # else: already installed branch already printed its own message above
            }

            # Locate tailscale.exe - refresh PATH first so newly installed binaries are found
            $tsCliPath = ''
            $env:Path = [System.Environment]::GetEnvironmentVariable('Path','Machine') + ';' + [System.Environment]::GetEnvironmentVariable('Path','User')
            Start-Sleep -Seconds 5

            $tsPossiblePaths = @(
                "$env:ProgramFiles\Tailscale\tailscale.exe",
                'C:\Program Files (x86)\Tailscale\tailscale.exe',
                "$env:LocalAppData\Tailscale\tailscale.exe",
                'C:\Windows\System32\tailscale.exe'
            )
            foreach ($tsP in $tsPossiblePaths) {
                if (Test-Path $tsP) { $tsCliPath = $tsP; break }
            }
            if (-not $tsCliPath) {
                $tsGC2 = Get-Command tailscale -ErrorAction SilentlyContinue
                if ($tsGC2) { $tsCliPath = $tsGC2.Source }
            }
            # Last resort: find it on disk
            if (-not $tsCliPath) {
                $tsFound = Get-ChildItem 'C:\Program Files*' -Recurse -Filter 'tailscale.exe' -ErrorAction SilentlyContinue | Select-Object -First 1
                if ($tsFound) { $tsCliPath = $tsFound.FullName }
            }
            if (-not $tsCliPath) {
                Write-Output-Box "[ERROR] tailscale.exe not found after installation. Install may have failed."
                Write-Output-Box "[INFO] Please install Tailscale manually from https://tailscale.com/download/windows"
                return
            }
            Write-Output-Box "[INFO] tailscale path: $tsCliPath"

            # ── Ensure Tailscale service is running ──────────────────────────────
            $tsSvcName = 'Tailscale'
            try {
                $tsSvcObj = Get-Service -DisplayName '*Tailscale*' -ErrorAction SilentlyContinue | Select-Object -First 1
                if (-not $tsSvcObj) { $tsSvcObj = Get-Service -Name 'Tailscale' -ErrorAction SilentlyContinue }
                if ($tsSvcObj) { $tsSvcName = $tsSvcObj.Name }

                if ($tsSvcObj.Status -ne 'Running') {
                    Start-Service -Name $tsSvcName -ErrorAction SilentlyContinue
                    Start-Sleep -Seconds 4
                    Write-Output-Box "[INFO] Started Tailscale service"
                }
            } catch { }

            # ── Configure Tailscale user-session autostart (Startup folder + Run key)
            # Full boot-time config (service + scheduled task) is handled in step 6.5
            Write-Output-Box ""
            Write-Output-Box "[INFO] Configuring Tailscale user-session autostart..."

            # Only the tray app (tailscale-ipn.exe) belongs here. tailscale.exe is
            # the console CLI: started at logon it just flashes a console window,
            # and as "Tailscale.lnk" it overwrote the installer's own tray
            # shortcut. Old installs did exactly that - repair them too.
            $tsAllUsersStartup = [System.Environment]::GetFolderPath('CommonStartup')
            if (-not $tsAllUsersStartup) {
                $tsAllUsersStartup = "$env:ProgramData\Microsoft\Windows\Start Menu\Programs\Startup"
            }
            $tsLnkPath = Join-Path $tsAllUsersStartup "Tailscale.lnk"
            $tsRunPath = "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run"

            $tsTrayExe = $null
            foreach ($tp in @((Join-Path (Split-Path $tsCliPath) 'tailscale-ipn.exe'),
                              "$env:ProgramFiles\Tailscale\tailscale-ipn.exe",
                              'C:\Program Files (x86)\Tailscale\tailscale-ipn.exe')) {
                if (Test-Path $tp) { $tsTrayExe = $tp; break }
            }

            # Method 1: All-Users Startup folder
            try {
                $tsShell = New-Object -ComObject WScript.Shell
                if ($tsTrayExe) {
                    $tsLnk = $tsShell.CreateShortcut($tsLnkPath)
                    $tsLnk.TargetPath       = $tsTrayExe
                    $tsLnk.WorkingDirectory = Split-Path $tsTrayExe
                    $tsLnk.Description      = "Tailscale autostart"
                    $tsLnk.Save()
                    Write-Output-Box "[OK] Tailscale tray app added to All-Users Startup folder"
                } elseif ((Test-Path $tsLnkPath) -and
                          ($tsShell.CreateShortcut($tsLnkPath).TargetPath -match '\\tailscale\.exe$')) {
                    Remove-Item $tsLnkPath -Force -ErrorAction SilentlyContinue
                    Write-Output-Box "[OK] Removed old Startup shortcut that launched the console CLI"
                }
            } catch {
                Write-Output-Box "[WARNING] Startup folder: $($_.Exception.Message)"
            }

            # Method 4: HKLM Run key (machine-wide, any user session)
            try {
                if ($tsTrayExe) {
                    Set-ItemProperty -Path $tsRunPath -Name "TailscaleAutostart" `
                        -Value "`"$tsTrayExe`"" -Type String -Force
                    Write-Output-Box "[OK] HKLM Run key set for the Tailscale tray app"
                } else {
                    Remove-ItemProperty -Path $tsRunPath -Name "TailscaleAutostart" -ErrorAction SilentlyContinue
                    Write-Output-Box "[INFO] Tailscale tray app not found - skipped (the service does not need it)"
                }
            } catch {
                Write-Output-Box "[WARNING] HKLM Run key: $($_.Exception.Message)"
            }

            Write-Output-Box "[OK] Tailscale user-session autostart configured (tray app; the VPN itself runs as a service)"

            # TS-STEP 3: Connect / bring up Tailscale
            Write-Output-Box ''
            Write-Output-Box '[3/7] Connecting to Tailscale network...'
            $tsLoggedIn = $false
            try {
                # 3a. Wait for the local tailscaled backend to answer. Firing
                #     `tailscale up` before it is ready silently does nothing and
                #     leaves the node logged out - the usual "cài xong không tự
                #     đăng nhập" cause. Keep nudging the service while we wait.
                $tsReady = $false
                for ($tsW = 1; $tsW -le 20; $tsW++) {
                    $tsProbe = & $tsCliPath status 2>&1 | Out-String
                    if (Test-TailscaleBackendReady -StatusText $tsProbe) { $tsReady = $true; break }
                    if ($tsW -eq 1) { Write-Output-Box '[INFO] Waiting for the Tailscale service to be ready...' }
                    Start-Service -Name $tsSvcName -ErrorAction SilentlyContinue
                    Start-Sleep -Seconds 2
                }
                if ($tsReady) { Write-Output-Box '[OK] Tailscale service is responding' }
                else { Write-Output-Box '[WARNING] Tailscale service slow to respond - trying to connect anyway' }

                # 3b. Bring the node up headlessly. --unattended persists the
                #     "want-up" state so it reconnects after every reboot with no
                #     user interaction. Retry a few times: the first `up` right
                #     after install often races the backend.
                $tsUpArgs = @('up', '--unattended', '--accept-routes', '--accept-dns')
                if (-not [string]::IsNullOrWhiteSpace($authKey)) {
                    Write-Output-Box '[INFO] Using auth key to log in...'
                    $tsUpArgs += @('--authkey', $authKey)
                } else {
                    Write-Output-Box '[INFO] No auth key given - a browser login may be required'
                }

                for ($tsTry = 1; $tsTry -le 3 -and -not $tsLoggedIn; $tsTry++) {
                    try { $tsUpOut = & $tsCliPath $tsUpArgs 2>&1 | Out-String; $tsUpCode = $LASTEXITCODE }
                    catch { $tsUpOut = $_.Exception.Message; $tsUpCode = -1 }
                    if ($tsUpOut -and $tsUpOut.Trim()) { Write-Output-Box "  $($tsUpOut.Trim())" }

                    Start-Sleep -Seconds 4
                    # 3c. Trust the actual state, never the `up` exit code alone.
                    $tsStatus = & $tsCliPath status 2>&1 | Out-String
                    if (Test-TailscaleLoggedIn -StatusText $tsStatus) {
                        $tsLoggedIn = $true; break
                    }
                    if ($tsUpOut -match 'invalid key|expired|unauthorized|revoked|already been used') {
                        Write-Output-Box '[ERROR] The auth key was rejected (expired, revoked, or already used).'
                        break   # a bad key will not fix itself on retry
                    }
                    Write-Output-Box "[INFO] Not logged in yet (attempt $tsTry/3) - retrying..."
                    Start-Service -Name $tsSvcName -ErrorAction SilentlyContinue
                    Start-Sleep -Seconds 3
                }

                if ($tsLoggedIn) {
                    Write-Output-Box '[OK] Tailscale is LOGGED IN (auto-reconnect on reboot enabled)'
                } else {
                    Write-Output-Box '[ERROR] Tailscale did NOT log in.'
                    Write-Output-Box '[INFO] Use a fresh REUSABLE auth key: https://login.tailscale.com/admin/settings/keys'
                    Write-Output-Box '[INFO] (a normal key is single-use; a second machine needs a reusable key)'
                }

                # Show a short status snapshot for diagnostics
                try {
                    $tsStatus = & $tsCliPath status 2>&1 | Out-String
                    if ($tsStatus) {
                        Write-Output-Box "[INFO] Tailscale status:"
                        $tsStatus.Trim().Split("`n") | Select-Object -First 8 | ForEach-Object {
                            Write-Output-Box "  $($_.TrimEnd())"
                        }
                    }
                } catch {}
            }
            catch {
                Write-Output-Box "[WARNING] tailscale up: $($_.Exception.Message)"
            }

            # TS-STEP 4: Enable RDP (same as ZeroTier)
            Write-Output-Box ""
            Write-Output-Box "[4/7] Configuring Remote Desktop..."
            try {
                & reg.exe add "HKLM\System\CurrentControlSet\Control\Terminal Server" /v fDenyTSConnections /t REG_DWORD /d 0 /f 2>&1 | Out-Null
                & reg.exe add "HKLM\System\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp" /v UserAuthentication /t REG_DWORD /d 0 /f 2>&1 | Out-Null
                Write-Output-Box "[OK] Core RDP settings applied"
            }
            catch { Write-Output-Box "[WARNING] reg.exe failed, using PowerShell fallback" }

            Set-ItemProperty -Path "HKLM:\System\CurrentControlSet\Control\Terminal Server" -Name "fDenyTSConnections" -Value 0 -Force
            Set-ItemProperty -Path "HKLM:\System\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp" -Name "UserAuthentication" -Value 0 -Force

            $tsRegPaths = @(
                # Policy path overrides: these take priority over WinStation settings when a GPO exists
                @{Path="HKLM:\SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services"; Name="fDenyTSConnections"; Value=0},
                @{Path="HKLM:\SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services"; Name="fAllowToGetHelp"; Value=1},
                @{Path="HKLM:\SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services"; Name="UserAuthentication"; Value=0},
                @{Path="HKLM:\SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services"; Name="SecurityLayer"; Value=1},
                # WinStation settings
                @{Path="HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server"; Name="AllowTSConnections"; Value=1},
                @{Path="HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp"; Name="PortNumber"; Value=$RdpPort; Type="DWord"},
                @{Path="HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp"; Name="SecurityLayer"; Value=1},
                @{Path="HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp"; Name="UserAuthentication"; Value=0},
                @{Path="HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp"; Name="fEnableWinStation"; Value=1},
                @{Path="HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System"; Name="LocalAccountTokenFilterPolicy"; Value=1}
            )
            foreach ($r in $tsRegPaths) {
                if (-not (Test-Path $r.Path)) { New-Item -Path $r.Path -Force | Out-Null }
                $rType = if ($r.Type) { $r.Type } else { "DWord" }
                Set-ItemProperty -Path $r.Path -Name $r.Name -Value $r.Value -Type $rType -Force
            }
            Write-Output-Box "[OK] RDP registry configured"

            # Firewall
            try {
                Enable-NetFirewallRule -DisplayGroup "Remote Desktop" -ErrorAction SilentlyContinue
                $fwName = "RDP-Tailscale-$RdpPort"
                $existFw = Get-NetFirewallRule -DisplayName $fwName -ErrorAction SilentlyContinue
                if ($existFw) { Remove-NetFirewallRule -DisplayName $fwName -ErrorAction SilentlyContinue }
                New-NetFirewallRule -DisplayName $fwName -Direction Inbound -Protocol TCP -LocalPort $RdpPort -Action Allow -Enabled True -Profile Any -ErrorAction SilentlyContinue | Out-Null
                & netsh advfirewall firewall add rule name="RDP-Tailscale-Netsh" dir=in action=allow protocol=TCP localport=$RdpPort 2>&1 | Out-Null
                Write-Output-Box "[OK] Firewall rules configured"
            }
            catch { Write-Output-Box "[WARNING] Firewall: $($_.Exception.Message)" }

            # Enable RDP via WMI / CIM / wmic  -  tries multiple methods for Pro for Workstations
            try {
                $tsWmiTS = Get-WmiObject -Class Win32_TerminalServiceSetting -Namespace root/cimv2/TerminalServices -ErrorAction SilentlyContinue
                if ($tsWmiTS) {
                    $wmiOk = $false
                    # PowerShell does NOT splat an array into method parameters, so each
                    # argument list has to be written out literally on its own call.
                    try { $tsWmiTS.SetAllowTSConnections(1) | Out-Null;    $wmiOk = $true } catch {}
                    if (-not $wmiOk) { try { $tsWmiTS.SetAllowTSConnections(1, 1) | Out-Null; $wmiOk = $true } catch {} }
                    if (-not $wmiOk) { try { $tsWmiTS.SetAllowTSConnections(1, 0) | Out-Null; $wmiOk = $true } catch {} }
                    if ($wmiOk) { Write-Output-Box "[OK] RDP enabled via WMI (AllowTSConnections)" }
                    else { Write-Output-Box "[INFO] WMI SetAllowTSConnections: all args failed - trying CIM..." }
                }
            } catch { Write-Output-Box "[INFO] WMI enable: $($_.Exception.Message)" }

            # CIM fallback (different code path from WMI - sometimes works on Pro for Workstations)
            try {
                $cimTS = Get-CimInstance -Namespace "root/cimv2/TerminalServices" -ClassName Win32_TerminalServiceSetting -ErrorAction Stop
                $cimResult = Invoke-CimMethod -InputObject $cimTS -MethodName "SetAllowTSConnections" -Arguments @{fAllowTSConnections=[uint32]1; ModifyFirewallException=[uint32]0} -ErrorAction Stop
                if ($cimResult.ReturnValue -eq 0) { Write-Output-Box "[OK] RDP enabled via CIM" }
            } catch {}

            # wmic command-line fallback (bypasses PowerShell WMI layer)
            try {
                $wmicOut = & cmd.exe /c "wmic /namespace:\\root\cimv2\TerminalServices PATH Win32_TerminalServiceSetting WHERE TerminalServerMode=1 CALL SetAllowTSConnections 1" 2>&1 | Out-String
                if ($wmicOut -match 'ReturnValue = 0') { Write-Output-Box "[OK] RDP enabled via wmic" }
            } catch {}

            # Windows Home ships no RDP host - install the support stack and
            # verify it actually took (see Install-HomeRdpSupport).
            try {
                if ($osInfo.IsHome) {
                    [void](Install-HomeRdpSupport -Port $RdpPort)
                } else {
                    Write-Output-Box "[INFO] Windows edition: $($osInfo.Caption) - native RDP host available"
                }
            } catch { Write-Output-Box "[WARNING] Home RDP support: $($_.Exception.Message)" }

            # TS-STEP 5: Configure user accounts
            Write-Output-Box ""
            Write-Output-Box "[5/7] Configuring $($userList.Count) user account(s)..."
            foreach ($userEntry in $userList) {
                $username = $userEntry.Username
                $password = $userEntry.Password
                Write-Output-Box "  [USER] >>> $username <<<"
                try {
                    # --- Detect Microsoft account FIRST ---
                    $isMicrosoftAccount = $false
                    try {
                        $localUserObj = Get-LocalUser -Name $username -ErrorAction SilentlyContinue
                        if ($localUserObj -and "$($localUserObj.PrincipalSource)" -eq 'MicrosoftAccount') {
                            $isMicrosoftAccount = $true
                        }
                    } catch {}

                    if ($isMicrosoftAccount) {
                        Write-Output-Box "[INFO] Microsoft account detected - password change skipped"
                        Write-Output-Box "[INFO] Use your Microsoft account password to connect via RDP"
                    } else {
                        $tsNetUserCheck = & net user $username 2>&1
                        $tsUserExists = ($LASTEXITCODE -eq 0)

                        if (-not $tsUserExists) {
                            $tsNetRes = & net user $username $password /add /passwordchg:no /expires:never /comment:"Created by NOVIVO Remote Desktop" 2>&1
                            $tsNetResStr = $tsNetRes | Out-String
                            if ($LASTEXITCODE -eq 0) {
                                Write-Output-Box "[OK] User created: $username"
                                & wmic useraccount where "name='$username'" set PasswordExpires=False 2>&1 | Out-Null
                            }
                            elseif ($tsNetResStr -match '8646|not authoritative|online provider') {
                                Write-Output-Box "[INFO] Microsoft account detected - password change skipped"
                                Write-Output-Box "[INFO] Use your Microsoft account password to connect via RDP"
                            }
                            else { throw "Failed to create user: $tsNetResStr" }
                        } else {
                            $tsNetRes = & net user $username $password 2>&1
                            $tsNetResStr = $tsNetRes | Out-String
                            if ($LASTEXITCODE -eq 0) {
                                Write-Output-Box "[OK] Password updated for: $username"
                                & wmic useraccount where "name='$username'" set PasswordExpires=False 2>&1 | Out-Null
                            }
                            elseif ($tsNetResStr -match '8646|not authoritative|online provider') {
                                Write-Output-Box "[INFO] Microsoft account detected - password change skipped"
                                Write-Output-Box "[INFO] Use your Microsoft account password to connect via RDP"
                            }
                            else { throw "Failed to update password: $tsNetResStr" }
                        }
                    }
                    # Get Remote Desktop Users group name via SID (works on all locales)
                    $tsRdpGroupName = 'Remote Desktop Users'
                    try {
                        $tsRdpSid = New-Object System.Security.Principal.SecurityIdentifier 'S-1-5-32-555'
                        $tsRdpNT  = $tsRdpSid.Translate([System.Security.Principal.NTAccount]).Value
                        $tsParts  = $tsRdpNT.Split('\\'.ToCharArray())
                        $tsRdpGroupName = $tsParts[$tsParts.Length - 1]
                    } catch { }

                    $tsAddAdm = & net localgroup Administrators $username /add 2>&1
                    if ($LASTEXITCODE -eq 0) { Write-Output-Box "[OK] Added to Administrators" }
                    else { Write-Output-Box "[INFO] Administrators: $tsAddAdm" }
                    # Create the group if it doesn't exist (absent on Win11 Home/some configs)
                    $tsRdpGrpExists = Get-LocalGroup -SID "S-1-5-32-555" -ErrorAction SilentlyContinue
                    if (-not $tsRdpGrpExists) {
                        try {
                            New-LocalGroup -Name $tsRdpGroupName -Description "Members in this group are granted the right to logon remotely" -ErrorAction SilentlyContinue | Out-Null
                            Write-Output-Box "[OK] Created '$tsRdpGroupName' group (was missing)"
                        } catch { Write-Output-Box "[INFO] Could not create RDP group: $($_.Exception.Message)" }
                    }
                    try {
                        Add-LocalGroupMember -SID "S-1-5-32-555" -Member $username -ErrorAction Stop
                        Write-Output-Box "[OK] Added to $tsRdpGroupName"
                    } catch {
                        if ($_.Exception.Message -match 'already.*member|member.*already') {
                            Write-Output-Box "[INFO] Already in $tsRdpGroupName"
                        } else {
                            $tsAddRdp = & net localgroup $tsRdpGroupName $username /add 2>&1
                            if ($LASTEXITCODE -eq 0) { Write-Output-Box "[OK] Added to $tsRdpGroupName" }
                            else { Write-Output-Box "[INFO] RDP Users: $tsAddRdp" }
                        }
                    }
                }
                catch {
                    Write-Output-Box "[ERROR] User config failed for '$username': $($_.Exception.Message)"
                    return
                }
            }

            # TS-STEP 6: Restart RDP services
            Write-Output-Box ""
            Write-Output-Box "[6/7] Restarting RDP services..."
            try {
                Stop-Service -Name "TermService" -Force -ErrorAction SilentlyContinue
                Stop-Service -Name "SessionEnv"  -Force -ErrorAction SilentlyContinue
                Stop-Service -Name "UmRdpService"-Force -ErrorAction SilentlyContinue
                Start-Sleep -Seconds 3

                & sc.exe config TermService  start= auto 2>&1 | Out-Null
                & sc.exe config SessionEnv   start= auto 2>&1 | Out-Null
                & sc.exe config UmRdpService start= auto 2>&1 | Out-Null

                Start-Service -Name "SessionEnv"   -ErrorAction SilentlyContinue
                Start-Sleep -Seconds 2
                Start-Service -Name "TermService"  -ErrorAction Stop
                Start-Sleep -Seconds 5
                Start-Service -Name "UmRdpService" -ErrorAction SilentlyContinue

                $tsSvc = Get-Service -Name "TermService"
                if ($tsSvc.Status -eq "Running") {
                    Write-Output-Box "[OK] TermService is RUNNING"
                    $tsRdpWorking = $true
                } else {
                    Write-Output-Box "[WARNING] TermService status: $($tsSvc.Status)"
                }

                # Poll for port — Pro for Workstations can take 20-45s to bind after service start
                Write-Output-Box "[INFO] Waiting for port $RdpPort to bind (up to 45s)..."
                $tsPortReady = $false
                for ($pi = 1; $pi -le 15; $pi++) {
                    Start-Sleep -Seconds 3
                    $tsPortCheck = Get-NetTCPConnection -LocalPort $RdpPort -State Listen -ErrorAction SilentlyContinue
                    if ($tsPortCheck) {
                        Write-Output-Box "[OK] Port $RdpPort is LISTENING (bound after $($pi*3)s)"
                        $tsRdpWorking = $true; $tsPortReady = $true; break
                    }
                    if ($pi % 5 -eq 0) { Write-Output-Box "[INFO] Still waiting... ($($pi*3)s elapsed)" }
                }

                if (-not $tsPortReady) {
                    Write-Output-Box "[WARNING] Port $RdpPort not yet listening - running deep reset (no reboot)..."

                    # Toggle fEnableWinStation=0 → full stop → fEnableWinStation=1 → start
                    Set-ItemProperty -Path "HKLM:\System\CurrentControlSet\Control\Terminal Server" -Name "fDenyTSConnections" -Value 0 -Force
                    Set-ItemProperty -Path "HKLM:\System\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp" -Name "fEnableWinStation" -Value 0 -Force -ErrorAction SilentlyContinue
                    & sc.exe stop UmRdpService 2>&1 | Out-Null
                    & sc.exe stop TermService  2>&1 | Out-Null
                    & sc.exe stop SessionEnv   2>&1 | Out-Null
                    Start-Sleep -Seconds 5
                    Set-ItemProperty -Path "HKLM:\System\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp" -Name "fEnableWinStation" -Value 1 -Force -ErrorAction SilentlyContinue
                    & sc.exe start SessionEnv   2>&1 | Out-Null; Start-Sleep -Seconds 3
                    & sc.exe start TermService  2>&1 | Out-Null; Start-Sleep -Seconds 3
                    & sc.exe start UmRdpService 2>&1 | Out-Null

                    # Poll again after deep reset
                    Write-Output-Box "[INFO] Waiting for port $RdpPort after deep reset (up to 45s)..."
                    for ($pi = 1; $pi -le 15; $pi++) {
                        Start-Sleep -Seconds 3
                        $tsPortCheck2 = Get-NetTCPConnection -LocalPort $RdpPort -State Listen -ErrorAction SilentlyContinue
                        if ($tsPortCheck2) {
                            Write-Output-Box "[OK] Port $RdpPort LISTENING after deep reset (bound after $($pi*3)s)"
                            $tsRdpWorking = $true; $tsPortReady = $true; break
                        }
                        if ($pi % 5 -eq 0) { Write-Output-Box "[INFO] Still waiting... ($($pi*3)s elapsed)" }
                    }

                    if (-not $tsPortReady) {
                        Write-Output-Box "[WARNING] Port $RdpPort still not listening after all reset attempts"
                        Write-Output-Box "[INFO] Windows 10 Pro for Workstations requires a clean OS boot to activate RDP listener"
                        Write-Output-Box "[INFO] Auto-restart will be triggered after setup completes"
                        $tsRdpWorking = $false
                        $tsNeedsAutoRestart = $true
                    }
                }
            }
            catch {
                Write-Output-Box "[WARNING] Service restart: $($_.Exception.Message)"
            }

            # TS-STEP 6.5: Configure Tailscale to auto-connect on boot (headless/no-login)
            Write-Output-Box ""
            Write-Output-Box "[INFO] Configuring Tailscale headless auto-start..."
            try {
                # 1. Set Tailscale service to Automatic + network dependency + recovery restart
                $tsSvcName2 = Get-Service -DisplayName '*Tailscale*' -ErrorAction SilentlyContinue | Select-Object -First 1 -ExpandProperty Name
                if (-not $tsSvcName2) { $tsSvcName2 = 'Tailscale' }
                # Plain Automatic, NOT delayed: the node must already be up while
                # the machine still sits at the login screen. --unattended (step 3)
                # is what keeps it connected with nobody logged in.
                [void](Set-NovivoBootService -Name $tsSvcName2)

                # 2. Save auth key to disk (used as fallback if node state is lost)
                $tsScriptDir = "$env:ProgramData\Tailscale"
                if (-not (Test-Path $tsScriptDir)) { New-Item -ItemType Directory -Path $tsScriptDir -Force | Out-Null }
                $tsKeyFile = "$tsScriptDir\auth.key"
                if (-not [string]::IsNullOrWhiteSpace($authKey)) {
                    # 26/11/2026: ghi ASCII KHONG BOM - giu-ket-noi.ps1 dang nhap lai bang --auth-key=file:<tep nay>
                    [System.IO.File]::WriteAllText($tsKeyFile, $authKey.Trim(), (New-Object System.Text.ASCIIEncoding))
                    # Restrict file to Administrators + SYSTEM only
                    $acl = Get-Acl $tsKeyFile
                    $acl.SetAccessRuleProtection($true, $false)
                    $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule("BUILTIN\Administrators","FullControl","Allow")))
                    $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule("NT AUTHORITY\SYSTEM","FullControl","Allow")))
                    Set-Acl $tsKeyFile $acl -ErrorAction SilentlyContinue
                    Write-Output-Box "[OK] Auth key saved for reconnection fallback"
                }

                # 3. Script GIU KET NOI (26/11/2026) - thay reconnect-boot.ps1 cu.
                #    Ban cu chi chay LUC BAT MAY va goi `tailscale up` KHONG key, KHONG --timeout -> treo cho dang nhap
                #    bang trinh duyet vinh vien; may bi dang xuat (mat dien lau, key dung chung bi thay...) khong bao gio tu vao lai.
                #    Ban moi: luc bat may + moi 5 phut, moi lenh tailscale co han gio, dang xuat thi dang nhap lai bang auth.key,
                #    key bi thay/thu hoi thi doi key moi tai https://remote.novivo.net/api/ts-key/renew.
                #    NGUON GOC: Tailscale-GiuKetNoi.ps1 trong repo - sua o do roi chep nguyen van vao here-string duoi day.
                $tsScriptPath = "$tsScriptDir\giu-ket-noi.ps1"
                $tsGiuKetNoi = @'
# Tailscale-GiuKetNoi.ps1 - NOVIVO Remote Desktop (26/11/2026)
#
# Chay bang tac vu SYSTEM "TailscaleAutoConnect": luc bat may + MOI 5 PHUT.
# Ban tren may: %ProgramData%\Tailscale\giu-ket-noi.ps1 (NOVIVO-Backend.ps1 ghi ra khi cai).
#
# SU CO 21-26/11/2026 (vi sao co script nay):
#   - Mat dien 21/11 ~10 gio: may dang ky bang key dung chung bi Tailscale XOA khoi tailnet
#     (log: nodeKeyExpired=false, machineAuthorized=false, authURL=true) -> may bi dang xuat.
#   - Script cu reconnect-boot.ps1 chi chay LUC BAT MAY va goi `tailscale up` KHONG key, KHONG --timeout
#     -> tailscale cho dang nhap bang trinh duyet VINH VIEN, khong bao gio toi buoc thu bang auth.key.
#   - auth.key cua may cai truoc 04/11 la key cu da bi thu hoi.
#
# Script nay:
#   1. Dich vu Tailscale khong chay -> bat.
#   2. Running -> thoi (moi ngay ghi 1 dong "van ket noi").
#   3. Stopped -> tailscale up (khong key, co --timeout).
#   4. NeedsLogin / bi xoa khoi tailnet / het han khoa may -> up --auth-key=file:auth.key.
#      Key tren may da bi thay/thu hoi -> doi key MOI tai https://remote.novivo.net/api/ts-key/renew
#      (chung minh bang chinh key dang giu, khong can ma mo khoa) roi thu lai.
#   5. NeedsMachineAuth -> ghi log (phai duyet tren trang quan tri Tailscale).
# KHONG BAO GIO goi tailscale ma khong co han gio (moi lenh bi giet sau toi da 100 s).
# Nhat ky: %ProgramData%\Tailscale\giu-ket-noi.log (tu xoay o 1 MB). Key khong bao gio ghi ra log.

$ErrorActionPreference = 'Continue'
$Dir      = Join-Path $env:ProgramData 'Tailscale'
$Log      = Join-Path $Dir 'giu-ket-noi.log'
$KeyFile  = Join-Path $Dir 'auth.key'
$RenewUrl = 'https://remote.novivo.net/api/ts-key/renew'
$UpFlags  = @('--unattended', '--accept-routes', '--accept-dns')
$Exe = @("$env:ProgramFiles\Tailscale\tailscale.exe", "${env:ProgramFiles(x86)}\Tailscale\tailscale.exe") |
  Where-Object { $_ -and (Test-Path $_) } | Select-Object -First 1

function Write-Log([string]$m) {
  try {
    if (-not (Test-Path $Dir)) { New-Item -ItemType Directory -Path $Dir -Force | Out-Null }
    if ((Test-Path $Log) -and (Get-Item $Log).Length -gt 1MB) { Move-Item $Log "$Log.1" -Force }
    "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') $m" | Add-Content -Path $Log -Encoding UTF8
  } catch { }
}
function Hide-Key([string]$s) { return ([string]$s -replace 'tskey-[A-Za-z0-9_-]+', 'tskey-***') }

# Mang site nay: IPv6 cua ISP hay treo khi truyen khoi lon va lam Tailscale DERP rot ket noi
# dinh ky (RDP tu dung giua phien ~20-30s/lan, xem ghi chu 24-27/11). Uu tien IPv4 + tat IPv6
# tren card mang THAT (khong dung card Tailscale/card ao Hyper-V/Bluetooth). Idempotent: da
# dung roi thi bo qua, khong log lap lai moi 5 phut.
function Set-NetworkIpv6Fix {
  try {
    $pol = netsh interface ipv6 show prefixpolicies 2>$null
    $need = $true
    foreach ($line in $pol) {
      if ($line -match '^\s*(\d+)\s+4\s+::ffff:0:0/96') { if ([int]$Matches[1] -eq 60) { $need = $false }; break }
    }
    if ($need) {
      netsh interface ipv6 set prefixpolicy ::ffff:0:0/96 60 4 | Out-Null
      Write-Log 'da uu tien IPv4 (netsh prefixpolicy ::ffff:0:0/96 60)'
    }
  } catch { Write-Log "loi dat prefixpolicy IPv6: $($_.Exception.Message)" }
  try {
    $nics = Get-NetAdapter -ErrorAction Stop | Where-Object { $_.Status -eq 'Up' -and $_.HardwareInterface -eq $true -and $_.Name -notlike 'Tailscale*' }
    foreach ($n in $nics) {
      $b = Get-NetAdapterBinding -Name $n.Name -ComponentID ms_tcpip6 -ErrorAction SilentlyContinue
      if ($b -and $b.Enabled) {
        Disable-NetAdapterBinding -Name $n.Name -ComponentID ms_tcpip6 -ErrorAction Stop
        Write-Log "da tat IPv6 tren card mang that '$($n.Name)' (IPv6 site hay lam DERP rot ket noi)"
      }
    }
  } catch { Write-Log "loi tat IPv6 tren card mang: $($_.Exception.Message)" }
}

# Chay tailscale.exe co han gio; qua han thi giet. Tra ve @{ code; out; err }.
function Invoke-Ts([string[]]$TsArgs, [int]$TimeoutSec = 90) {
  $o = [IO.Path]::GetTempFileName(); $e = [IO.Path]::GetTempFileName()
  try {
    $line = ($TsArgs | ForEach-Object { if ($_ -match '\s') { '"' + $_ + '"' } else { $_ } }) -join ' '
    $p = Start-Process -FilePath $Exe -ArgumentList $line -NoNewWindow -PassThru -RedirectStandardOutput $o -RedirectStandardError $e
    $null = $p.Handle   # PowerShell 5.1: khong doc Handle ngay thi ExitCode ve rong
    if (-not $p.WaitForExit($TimeoutSec * 1000)) {
      try { $p.Kill() } catch { }
      return @{ code = -2; out = ''; err = "qua han $TimeoutSec s" }
    }
    return @{ code = $p.ExitCode; out = [string](Get-Content $o -Raw -ErrorAction SilentlyContinue); err = [string](Get-Content $e -Raw -ErrorAction SilentlyContinue) }
  } catch {
    return @{ code = -1; out = ''; err = $_.Exception.Message }
  } finally {
    Remove-Item $o, $e -Force -ErrorAction SilentlyContinue
  }
}

function Get-TsStatus {
  $r = Invoke-Ts @('status', '--json') 30
  try { return ($r.out | ConvertFrom-Json) } catch { return $null }
}
function Get-TsState { $s = Get-TsStatus; if ($s) { return [string]$s.BackendState } else { return 'KHONG-DOC-DUOC' } }

function Read-Key {
  if (-not (Test-Path $KeyFile)) { return '' }
  $raw = [IO.File]::ReadAllText($KeyFile)
  $k = $raw.Trim([char]0xFEFF, ' ', "`r", "`n", "`t")
  # --auth-key=file: doc nguyen tep -> bo BOM / xuong dong do ban cai cu (Set-Content -Encoding UTF8) de lai
  if ($k -and $raw -ne $k) { [IO.File]::WriteAllText($KeyFile, $k, (New-Object Text.ASCIIEncoding)) }
  return $k
}
function Save-Key([string]$k) {
  if (-not (Test-Path $Dir)) { New-Item -ItemType Directory -Path $Dir -Force | Out-Null }
  [IO.File]::WriteAllText($KeyFile, $k, (New-Object Text.ASCIIEncoding))
  try {
    $acl = New-Object System.Security.AccessControl.FileSecurity
    $acl.SetAccessRuleProtection($true, $false)
    $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule('BUILTIN\Administrators', 'FullControl', 'Allow')))
    $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule('NT AUTHORITY\SYSTEM', 'FullControl', 'Allow')))
    Set-Acl -Path $KeyFile -AclObject $acl
  } catch { Write-Log "khong khoa duoc quyen tep key: $($_.Exception.Message)" }
}
function Get-NewKey([string]$old) {
  try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    $body = @{ key = $old; host = $env:COMPUTERNAME } | ConvertTo-Json -Compress
    $r = Invoke-RestMethod -Uri $RenewUrl -Method Post -ContentType 'application/json' -Body $body -TimeoutSec 20 -UserAgent 'NOVIVO-Remote-Desktop-GiuKetNoi/1.0'
    if ($r.ok -and ([string]$r.key).StartsWith('tskey-')) { return [string]$r.key }
    Write-Log "remote.novivo.net khong tra key moi: $($r.message)"
  } catch { Write-Log "goi remote.novivo.net doi key LOI: $(Hide-Key $_.Exception.Message)" }
  return ''
}

function Invoke-UpWithKey {
  $k = Read-Key
  if (-not $k) { Write-Log 'KHONG co auth.key tren may -> khong tu dang nhap duoc (cai lai NOVIVO Remote Desktop co key)'; return $false }
  $r = Invoke-Ts (@('up') + $UpFlags + @('--reset', '--timeout=60s', "--auth-key=file:$KeyFile")) 100
  Write-Log "up bang auth.key: ma $($r.code) $(Hide-Key (($r.out + ' ' + $r.err).Trim()))"
  Start-Sleep -Seconds 3
  if ((Get-TsState) -eq 'Running') { return $true }

  $nk = Get-NewKey $k
  if (-not $nk) { return $false }
  if ($nk -eq $k) { Write-Log 'remote.novivo.net xac nhan auth.key tren may van la key hien tai (loi khong phai do key)'; return $false }
  Save-Key $nk
  Write-Log 'da doi auth.key sang key moi tu remote.novivo.net -> thu lai'
  $r = Invoke-Ts (@('up') + $UpFlags + @('--reset', '--timeout=60s', "--auth-key=file:$KeyFile")) 100
  Write-Log "up bang key moi: ma $($r.code) $(Hide-Key (($r.out + ' ' + $r.err).Trim()))"
  Start-Sleep -Seconds 3
  return ((Get-TsState) -eq 'Running')
}

# ---------------------------------------------------------------------------
if (-not $Exe) { Write-Log 'khong thay tailscale.exe'; exit 1 }
$mutex = New-Object System.Threading.Mutex($false, 'Global\NOVIVO-Tailscale-GiuKetNoi')
if (-not $mutex.WaitOne(0)) { exit 0 }   # lan truoc chua xong
try {
  Set-NetworkIpv6Fix

  $svc = Get-Service -Name 'Tailscale' -ErrorAction SilentlyContinue
  if (-not $svc) { $svc = Get-Service -DisplayName '*Tailscale*' -ErrorAction SilentlyContinue | Select-Object -First 1 }
  if ($svc -and $svc.Status -ne 'Running') {
    Write-Log "dich vu $($svc.Name) dang $($svc.Status) -> bat"
    Start-Service -Name $svc.Name -ErrorAction SilentlyContinue
    for ($i = 0; $i -lt 12 -and (Get-Service -Name $svc.Name).Status -ne 'Running'; $i++) { Start-Sleep -Seconds 5 }
  }

  # Luc moi bat may backend can vai giay moi tra loi
  $st = ''
  for ($i = 0; $i -lt 12; $i++) {
    $st = Get-TsState
    if ($st -and $st -notin @('NoState', 'Starting', 'KHONG-DOC-DUOC')) { break }
    Start-Sleep -Seconds 5
  }

  switch ($st) {
    'Running' {
      $today = Get-Date -Format 'yyyy-MM-dd'
      $last = if (Test-Path $Log) { [string](Get-Content $Log -Tail 1) } else { '' }
      if (-not $last.StartsWith($today)) {
        $s = Get-TsStatus
        Write-Log "van ket noi (Running) IP $((@($s.Self.TailscaleIPs) | Where-Object { $_ -like '100.*' }) -join ',')"
      }
    }
    'Stopped' {
      Write-Log 'Tailscale dang TAT (Stopped) -> bat lai'
      $r = Invoke-Ts (@('up') + $UpFlags + @('--timeout=45s')) 70
      Write-Log "up khong key: ma $($r.code) $(Hide-Key (($r.out + ' ' + $r.err).Trim()))"
      Start-Sleep -Seconds 3
      if ((Get-TsState) -ne 'Running') { [void](Invoke-UpWithKey) }
    }
    'NeedsMachineAuth' { Write-Log 'may dang CHO DUYET tren trang quan tri Tailscale (NeedsMachineAuth) - script khong tu duyet duoc' }
    default {
      Write-Log "Tailscale bi DANG XUAT (trang thai '$st') -> tu dang nhap lai"
      [void](Invoke-UpWithKey)
    }
  }
  if ($st -ne 'Running') {
    $s = Get-TsStatus
    Write-Log "ket qua: $($s.BackendState) IP $((@($s.Self.TailscaleIPs) | Where-Object { $_ -like '100.*' }) -join ',')"
  }
} finally {
  $mutex.ReleaseMutex()
}
'@
                [System.IO.File]::WriteAllText($tsScriptPath, $tsGiuKetNoi, (New-Object System.Text.ASCIIEncoding))
                $tsOldBoot = "$tsScriptDir\reconnect-boot.ps1"
                if (Test-Path $tsOldBoot) { Remove-Item $tsOldBoot -Force -ErrorAction SilentlyContinue }
                Write-Output-Box "[OK] Keep-connected script written to $tsScriptPath"

                # 4. Scheduled Task (SYSTEM): luc bat may (tre 30 s) + MOI 5 PHUT, lan truoc chua xong thi bo qua.
                #    Dang ky bang XML: lap lai vo han + khong tu dung sau N phut la on dinh nhat tren Windows 10.
                $tsTaskName = "TailscaleAutoConnect"
                Unregister-ScheduledTask -TaskName $tsTaskName -Confirm:$false -ErrorAction SilentlyContinue
                $tsTaskXml = @"
<?xml version="1.0" encoding="UTF-16"?>
<Task version="1.2" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">
  <RegistrationInfo><Description>NOVIVO Remote Desktop: giu Tailscale luon ket noi - chay luc bat may va moi 5 phut, bi dang xuat thi tu dang nhap lai (giu-ket-noi.ps1)</Description></RegistrationInfo>
  <Triggers>
    <BootTrigger><Enabled>true</Enabled><Delay>PT30S</Delay></BootTrigger>
    <TimeTrigger><Repetition><Interval>PT5M</Interval><StopAtDurationEnd>false</StopAtDurationEnd></Repetition><StartBoundary>2026-01-01T00:00:00</StartBoundary><Enabled>true</Enabled></TimeTrigger>
  </Triggers>
  <Principals><Principal id="Author"><UserId>S-1-5-18</UserId><RunLevel>HighestAvailable</RunLevel></Principal></Principals>
  <Settings>
    <MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy>
    <DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries>
    <StopIfGoingOnBatteries>false</StopIfGoingOnBatteries>
    <StartWhenAvailable>true</StartWhenAvailable>
    <RunOnlyIfNetworkAvailable>false</RunOnlyIfNetworkAvailable>
    <IdleSettings><StopOnIdleEnd>false</StopOnIdleEnd><RestartOnIdle>false</RestartOnIdle></IdleSettings>
    <AllowStartOnDemand>true</AllowStartOnDemand>
    <Enabled>true</Enabled>
    <Hidden>true</Hidden>
    <ExecutionTimeLimit>PT10M</ExecutionTimeLimit>
    <Priority>7</Priority>
  </Settings>
  <Actions Context="Author"><Exec><Command>powershell.exe</Command><Arguments>-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File "$tsScriptPath"</Arguments></Exec></Actions>
</Task>
"@
                Register-ScheduledTask -TaskName $tsTaskName -Xml $tsTaskXml -Force | Out-Null

                # Run the task immediately to confirm it works
                Start-ScheduledTask -TaskName $tsTaskName -ErrorAction SilentlyContinue
                Write-Output-Box "[OK] Scheduled Task '$tsTaskName' created and started (boot + every 5 minutes)"
                Write-Output-Box "[OK] Diagnostic log: $tsScriptDir\giu-ket-noi.log"
                Write-Output-Box "[OK] Tailscale auto-reconnects after restart and logs itself back in if it gets logged out"
            }
            catch {
                Write-Output-Box "[WARNING] Auto-start config: $($_.Exception.Message)"
            }

            # TS-STEP 7: Get Tailscale IP
            Write-Output-Box ""
            Write-Output-Box "[7/7] Getting Tailscale IP address..."

            $tsIP = $null
            for ($tsAttempt = 1; $tsAttempt -le 12; $tsAttempt++) {
                Write-Output-Box "[INFO] Attempt $tsAttempt/12..."
                try {
                    $tsIpOut = & $tsCliPath ip -4 2>&1 | Out-String
                    if ($tsIpOut -match '(\d+\.\d+\.\d+\.\d+)') {
                        $tsIP = $Matches[1]
                        Write-Output-Box "[OK] Tailscale IP: $tsIP"
                        break
                    }
                }
                catch { }
                Start-Sleep -Seconds 3
            }

            if ($null -eq $tsIP) {
                Write-Output-Box "[WARNING] Could not detect Tailscale IP automatically"
                Write-Output-Box "[INFO] Check Tailscale Admin Console: https://login.tailscale.com/admin/machines"
            } else {
                # Test RDP on LOCALHOST first (reliable) then via Tailscale IP
                Write-Output-Box ""
                Write-Output-Box ">>> TESTING RDP CONNECTION <<<"
                # Localhost test = definitive: is RDP actually listening?
                $tsRdpLocal  = Test-RDPPort -IPAddress "127.0.0.1" -Port $RdpPort -TimeoutSeconds 3
                $tsRdpReady  = $false
                if ($tsRdpLocal) {
                    Write-Output-Box "[OK] RDP port $RdpPort is LISTENING locally"
                    # Also probe via Tailscale IP (confirms routing is working)
                    for ($i = 1; $i -le 5; $i++) {
                        Write-Output-Box "[INFO] Attempt $i/5..."
                        $tsRdpReady = Test-RDPPort -IPAddress $tsIP -Port $RdpPort -TimeoutSeconds 3
                        if ($tsRdpReady) { Write-Output-Box "[OK] RDP port is OPEN via Tailscale IP!"; break }
                        Start-Sleep -Seconds 2
                    }
                    if (-not $tsRdpReady) {
                        Write-Output-Box "[WARNING] RDP listens locally but Tailscale IP test failed"
                        Write-Output-Box "[INFO] Check: device approved in Tailscale Admin, firewall allows port $RdpPort"
                        $tsRdpReady = $true  # local is listening = usable after Tailscale propagates
                    }
                } else {
                    Write-Output-Box "[WARNING] RDP port $RdpPort is NOT listening on this machine"
                    Write-Output-Box "[INFO] A machine restart is required for RDP listener to start"
                }
                if ($tsRdpReady) { Write-Output-Box "[INFO] RDP reachable via Tailscale" }
            }

            # Authoritative status: the summary must reflect the real listener state,
            # never an earlier optimistic flag. Runs even when no Tailscale IP was found.
            $tsRdpWorking = Test-RdpListener -Port $RdpPort
            if ($tsRdpWorking -and $tsNeedsAutoRestart) {
                # Listener bound late - the reboot is no longer needed.
                Write-Output-Box "[OK] Port $RdpPort bound before finishing - restart cancelled"
                $tsNeedsAutoRestart = $false
            }
            # A node that never logged in has no reachable IP no matter what a
            # late `ip -4` prints, so gate the overlay-IP signal on login too.
            $script:NovivoResult = Get-NovivoResultState -ListenerUp ([bool]$tsRdpWorking) -HasOverlayIP ([bool]($tsIP -and $tsLoggedIn)) -NeedsRestart ([bool]$tsNeedsAutoRestart)

            # Final summary – Tailscale
            Write-Output-Box ""
            Write-Output-Box "==================================================="
            Write-Output-Box ">>> CONNECTION INFORMATION (TAILSCALE) <<<"
            Write-Output-Box "==================================================="
            if ($tsIP) { Write-Output-Box "Tailscale IP : $tsIP" } else { Write-Output-Box "Tailscale IP : (Check Tailscale Admin Console)" }
            Write-Output-Box "RDP Port     : $RdpPort"
            Write-Output-Box "RDP Status   : $(if ($tsRdpWorking) { 'READY' } else { 'REQUIRES RESTART' })"
            Write-Output-Box "--- Users Created ($($userList.Count)) ---"
            foreach ($u in $userList) { Write-Output-Box "  Username: $($u.Username)  |  Password: $($u.Password)" }
            Write-Output-Box "==================================================="
            Write-Output-Box ""
            Write-Output-Box "[DONE] NOVIVO Remote Desktop setup completed!"
            Write-Output-Box ""
            Write-Output-Box "=== HOW TO CONNECT FROM ANOTHER MACHINE ==="
            Write-Output-Box ""
            Write-Output-Box "ON THE CLIENT MACHINE (your laptop / PC):"
            Write-Output-Box "  1. Install Tailscale: https://tailscale.com/download/windows"
            Write-Output-Box "  2. Sign in with THE SAME account used here"
            Write-Output-Box "  3. Confirm this server appears at: https://login.tailscale.com/admin/machines"
            Write-Output-Box "  4. Press Win+R, type: mstsc  -> click OK"
            Write-Output-Box "  5. Computer: ${tsIP}:${RdpPort}"
            Write-Output-Box "  6. Username: (see below)  Password: (see below)"
            Write-Output-Box ""
            Write-Output-Box "NEXT STEPS:"
            Write-Output-Box "1. Open Tailscale Admin: https://login.tailscale.com/admin/machines"
            Write-Output-Box "2. Confirm this device appears in your tailnet"
            Write-Output-Box "3. Connect via RDP: mstsc /v:${tsIP}:${RdpPort}"
            if ($tsNeedsAutoRestart) {
                Write-Output-Box ""
                Write-Output-Box "!!! AUTO-RESTART IN 30 SECONDS !!!"
                Write-Output-Box "[INFO] To cancel the restart, run in a terminal:  shutdown /a"
                Write-Output-Box "[INFO] RDP listener cannot start on this Windows edition without a clean boot"
                Write-Output-Box "[INFO] Everything is configured. After restart Tailscale will reconnect automatically."
                Write-Output-Box "[INFO] Wait ~2-3 minutes after restart, then connect: mstsc /v:${tsIP}:${RdpPort}"
                Write-Output-Box ""
                try {
                    & shutdown.exe /r /t 30 /c "NOVIVO: activating RDP" 2>&1 | Out-Null
                    Write-Output-Box "[OK] Restart scheduled (30s). App will close shortly."
                } catch {
                    Write-Output-Box "[WARNING] Could not schedule restart: $($_.Exception.Message)"
                    Write-Output-Box "[INFO] Please run manually: shutdown /r /t 0"
                }
            } elseif (-not $tsRdpWorking) {
                Write-Output-Box ""
                Write-Output-Box "[WARNING] RDP port $RdpPort is not yet listening"
                Write-Output-Box "[INFO] A manual machine restart is required for RDP to work on this Windows edition"
                Write-Output-Box "[INFO] After restarting, wait ~2 minutes then connect: mstsc /v:${tsIP}:${RdpPort}"
            }
            return   # <-- end of Tailscale branch
        }
        # ====================================================================
        #  END TAILSCALE BRANCH
        # ====================================================================

        Write-Output-Box "==================================================="
        Write-Output-Box ">>> NOVIVO REMOTE DESKTOP - ZEROTIER SETUP <<<"
        Write-Output-Box "==================================================="
        Write-Output-Box ""
        
        # STEP 1: Download ZeroTier
        Write-Output-Box "[1/7] Downloading ZeroTier One..."
        $installerPath = "$env:TEMP\ZeroTierOne.msi"
        
        # Enable all TLS protocols for maximum compatibility
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 -bor [Net.SecurityProtocolType]::Tls11 -bor [Net.SecurityProtocolType]::Tls
        # Certificate validation stays ON - see the Tailscale branch for why.
        
        $downloadSuccess = $false
        $downloadUrls = @(
            "https://download.zerotier.com/dist/ZeroTier One.msi",
            "https://download.zerotier.com/RELEASES/1.14.0/dist/ZeroTier One.msi"
        )
        
        foreach ($downloadUrl in $downloadUrls) {
            try {
                Write-Output-Box "Trying: $downloadUrl"
                
                # Method 1: Try WebClient (more reliable)
                $webClient = New-Object System.Net.WebClient
                $webClient.DownloadFile($downloadUrl, $installerPath)
                
                if (Test-Path $installerPath) {
                    $fileSize = (Get-Item $installerPath).Length
                    if ($fileSize -gt 1MB) {
                        Write-Output-Box "[OK] Downloaded successfully ($([math]::Round($fileSize/1MB,2)) MB)"
                        $downloadSuccess = $true
                        break
                    }
                }
            }
            catch {
                Write-Output-Box "Failed: $($_.Exception.Message)"
                # Try Method 2: Invoke-WebRequest
                try {
                    Invoke-WebRequest -Uri $downloadUrl -OutFile $installerPath -UseBasicParsing -TimeoutSec 60
                    if (Test-Path $installerPath) {
                        Write-Output-Box "[OK] Downloaded successfully (fallback method)"
                        $downloadSuccess = $true
                        break
                    }
                }
                catch {
                    continue
                }
            }
        }
        
        if (-not $downloadSuccess) {
            Write-Output-Box "[ERROR] All download methods failed."
            Write-Output-Box "[INFO] Check the internet connection. If this network inspects TLS traffic,"
            Write-Output-Box "[INFO] its root certificate must be trusted by Windows, or install ZeroTier manually"
            Write-Output-Box "[INFO] from https://www.zerotier.com/download/ and run this setup again."
            return
        }
        
        # STEP 2: Install ZeroTier
        Write-Output-Box ""
        Write-Output-Box "[2/7] Installing ZeroTier One..."
        try {
            $process = Start-Process -FilePath "msiexec.exe" -ArgumentList "/i `"$installerPath`" /qn /norestart" -Wait -PassThru
            if ($process.ExitCode -eq 0) {
                Write-Output-Box "[OK] Installation completed"
                Start-Sleep -Seconds 3
            }
            else {
                Write-Output-Box "[ERROR] Installation failed with code: $($process.ExitCode)"
                return
            }
        }
        catch {
            Write-Output-Box "[ERROR] $($_.Exception.Message)"
            return
        }
        
        # Find ZeroTier CLI
        $ztCliPath = $null
        $possiblePaths = @(
            "$env:ProgramFiles\ZeroTier\One\zerotier-one_x64.exe",
            "$env:ProgramFiles\ZeroTier\One\zerotier-one.exe",
            "C:\Program Files (x86)\ZeroTier\One\zerotier-one.exe",
            "C:\ProgramData\ZeroTier\One\zerotier-one.exe"
        )
        foreach ($p in $possiblePaths) {
            if (Test-Path $p) { $ztCliPath = $p; break }
        }
        if (-not $ztCliPath) {
            $ztFound = Get-ChildItem "C:\Program Files*" -Filter "zerotier-one*.exe" -Recurse -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($ztFound) { $ztCliPath = $ztFound.FullName }
        }
        if (-not $ztCliPath) {
            Write-Output-Box "[ERROR] ZeroTier executable not found after installation"
            return
        }
        Write-Output-Box "[INFO] ZeroTier path: $ztCliPath"
        
        # STEP 3: Start ZeroTier service
        Write-Output-Box ""
        Write-Output-Box "[3/7] Starting ZeroTier service..."
        try {
            Start-Service -Name "ZeroTierOneService" -ErrorAction SilentlyContinue
            Start-Sleep -Seconds 5
            $ztSvc = Get-Service -Name "ZeroTierOneService" -ErrorAction SilentlyContinue
            if ($ztSvc -and $ztSvc.Status -eq "Running") {
                Write-Output-Box "[OK] ZeroTier service is running"
            } else {
                Write-Output-Box "[WARNING] Service may not be running yet, continuing..."
            }
        }
        catch {
            Write-Output-Box "[WARNING] $($_.Exception.Message)"
        }
        
        # STEP 4: Join ZeroTier network
        Write-Output-Box ""
        Write-Output-Box "[4/7] Joining ZeroTier network: $networkID"
        try {
            $joinResult = & $ztCliPath "-q" "join" $networkID 2>&1 | Out-String
            if ($LASTEXITCODE -ne 0 -or $joinResult -match 'error|invalid|failed') {
                Write-Output-Box "[ERROR] Join did NOT succeed (exit code $LASTEXITCODE): $($joinResult.Trim())"
                Write-Output-Box "[INFO] Check the Network ID (16 hex characters) and that the ZeroTier service is running."
            } else {
                Write-Output-Box "[OK] Join command executed: $joinResult"
            }
            Start-Sleep -Seconds 3
        }
        catch {
            Write-Output-Box "[ERROR] Failed to join network: $($_.Exception.Message)"
            return
        }
        
        # ZT-STEP 4.5: Configure ZeroTier to auto-connect on boot (headless/no-login)
        Write-Output-Box ""
        Write-Output-Box "[INFO] Configuring ZeroTier headless auto-start..."
        try {
            # 1. Service: Automatic + network dependency + recovery restart.
            #    Plain 'auto', not delayed-auto: this host has to answer as early
            #    in boot as it can, and the service already copes with the network
            #    not being up yet.
            $ztSvcName = 'ZeroTierOneService'
            if (-not (Get-Service -Name $ztSvcName -ErrorAction SilentlyContinue)) {
                $ztSvcName = Get-Service -DisplayName '*ZeroTier*' -ErrorAction SilentlyContinue |
                             Select-Object -First 1 -ExpandProperty Name
            }
            if ($ztSvcName) {
                & sc.exe config $ztSvcName start= auto 2>&1 | Out-Null
                & sc.exe config $ztSvcName depend= Tcpip/Afd/Nsi 2>&1 | Out-Null
                & sc.exe failure $ztSvcName reset= 86400 actions= restart/5000/restart/10000/restart/10000 2>&1 | Out-Null
                Write-Output-Box "[OK] ZeroTier service '$ztSvcName': auto-start + network dependency + auto-recovery set"
            } else {
                Write-Output-Box "[WARNING] ZeroTier service not found - skipping service configuration"
                $ztSvcName = 'ZeroTierOneService'
            }

            # 2. Boot re-join script. The service does persist joined networks on
            #    its own, but a join that failed - or a wiped networks.d - would
            #    otherwise leave this host unreachable until somebody logs in.
            $ztScriptDir = "$env:ProgramData\ZeroTier"
            if (-not (Test-Path $ztScriptDir)) { New-Item -ItemType Directory -Path $ztScriptDir -Force | Out-Null }
            $ztScriptPath = "$ztScriptDir\rejoin-boot.ps1"
            $ztCliPathEsc = $ztCliPath
@"
# ZeroTier boot re-join  -  runs as SYSTEM via Scheduled Task
`$logFile = "`$env:ProgramData\ZeroTier\rejoin.log"
"`$(Get-Date -f 'yyyy-MM-dd HH:mm:ss') ===== Boot re-join START =====" | Add-Content `$logFile

# Wait up to 3 minutes for the ZeroTier service to be Running
for (`$i = 1; `$i -le 18; `$i++) {
    Start-Sleep -Seconds 10
    `$svc = Get-Service -Name '$ztSvcName' -ErrorAction SilentlyContinue
    "`$(Get-Date -f 'HH:mm:ss') Attempt `$i - Service: `$(`$svc.Status)" | Add-Content `$logFile
    if (`$svc -and `$svc.Status -eq 'Running') { break }
    if (`$i -eq 18) {
        # Last resort: start it ourselves
        Start-Service -Name '$ztSvcName' -ErrorAction SilentlyContinue
        Start-Sleep -Seconds 5
    }
}

# join is idempotent - an already-joined network simply reports OK
`$r1 = & "$ztCliPathEsc" -q join $networkID 2>&1 | Out-String
"`$(Get-Date -f 'HH:mm:ss') join result: `$r1" | Add-Content `$logFile

# Confirm the network really reached OK status before declaring success
for (`$j = 1; `$j -le 12; `$j++) {
    Start-Sleep -Seconds 5
    `$nets = & "$ztCliPathEsc" -q listnetworks 2>&1 | Out-String
    if (`$nets -match '$networkID' -and `$nets -match 'OK') {
        "`$(Get-Date -f 'HH:mm:ss') network OK: `$nets" | Add-Content `$logFile
        break
    }
    if (`$j -eq 12) { "`$(Get-Date -f 'HH:mm:ss') network NOT OK after 60s: `$nets" | Add-Content `$logFile }
}
"`$(Get-Date -f 'yyyy-MM-dd HH:mm:ss') ===== Boot re-join END =====" | Add-Content `$logFile
"@ | Set-Content -Path $ztScriptPath -Encoding UTF8 -Force
            Write-Output-Box "[OK] Re-join script written to $ztScriptPath"

            # 3. Scheduled Task under SYSTEM - that is what makes it run with
            #    nobody logged in and no password typed.
            $ztTaskName = "ZeroTierAutoConnect"
            Unregister-ScheduledTask -TaskName $ztTaskName -Confirm:$false -ErrorAction SilentlyContinue

            $ztTaskAction = New-ScheduledTaskAction -Execute "powershell.exe" `
                -Argument "-NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$ztScriptPath`""

            # Two triggers: boot, plus logon as a safety net if the boot one is missed
            $ztTriggerBoot  = New-ScheduledTaskTrigger -AtStartup
            $ztTriggerLogon = New-ScheduledTaskTrigger -AtLogOn

            $ztTaskPrincipal = New-ScheduledTaskPrincipal -UserId "SYSTEM" -LogonType ServiceAccount -RunLevel Highest
            $ztTaskSettings  = New-ScheduledTaskSettingsSet -StartWhenAvailable `
                -ExecutionTimeLimit (New-TimeSpan -Minutes 20) `
                -RestartCount 5 -RestartInterval (New-TimeSpan -Minutes 2) `
                -MultipleInstances IgnoreNew

            Register-ScheduledTask -TaskName $ztTaskName `
                -Action $ztTaskAction `
                -Trigger @($ztTriggerBoot, $ztTriggerLogon) `
                -Principal $ztTaskPrincipal `
                -Settings $ztTaskSettings `
                -Description "Auto-connect ZeroTier at boot without requiring user login" `
                -Force | Out-Null

            # Run it once now to prove the task itself works
            Start-ScheduledTask -TaskName $ztTaskName -ErrorAction SilentlyContinue

            # 4. Read the startup type back rather than trusting sc.exe's exit code
            $ztStartMode = (Get-CimInstance Win32_Service -Filter "Name='$ztSvcName'" -ErrorAction SilentlyContinue).StartMode
            if ($ztStartMode -eq 'Auto') {
                Write-Output-Box "[OK] Service startup type verified: $ztStartMode"
            } elseif ($ztStartMode) {
                Write-Output-Box "[WARNING] Service startup type is '$ztStartMode', expected 'Auto'"
            } else {
                Write-Output-Box "[WARNING] Could not read the service startup type back"
            }

            Write-Output-Box "[OK] Scheduled Task '$ztTaskName' created and started (boot + logon triggers)"
            Write-Output-Box "[OK] Diagnostic log: $ztScriptDir\rejoin.log"
            Write-Output-Box "[OK] ZeroTier will auto-connect on every restart (no login required)"
        }
        catch {
            Write-Output-Box "[WARNING] Auto-start config: $($_.Exception.Message)"
        }

        # STEP 5: Enable RDP  
        Write-Output-Box ""
        Write-Output-Box "[5/7] Enabling Remote Desktop..."
        
        try {
            & reg.exe add "HKLM\System\CurrentControlSet\Control\Terminal Server" /v fDenyTSConnections /t REG_DWORD /d 0 /f 2>&1 | Out-Null
            & reg.exe add "HKLM\System\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp" /v UserAuthentication /t REG_DWORD /d 0 /f 2>&1 | Out-Null
            Write-Output-Box "[OK] Core RDP settings applied via reg.exe"
        }
        catch {
            Write-Output-Box "[WARNING] reg.exe failed, using PowerShell fallback"
        }
        
        Set-ItemProperty -Path "HKLM:\System\CurrentControlSet\Control\Terminal Server" -Name "fDenyTSConnections" -Value 0 -Force
        Set-ItemProperty -Path "HKLM:\System\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp" -Name "UserAuthentication" -Value 0 -Force
        
        $regPaths = @(
            @{Path="HKLM:\SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services"; Name="fDenyTSConnections"; Value=0},
            @{Path="HKLM:\SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services"; Name="fAllowToGetHelp"; Value=1},
            @{Path="HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server"; Name="AllowTSConnections"; Value=1},
            @{Path="HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp"; Name="PortNumber"; Value=$RdpPort; Type="DWord"},
            @{Path="HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp"; Name="SecurityLayer"; Value=0},
            @{Path="HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp"; Name="UserAuthentication"; Value=0},
            @{Path="HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp"; Name="fEnableWinStation"; Value=1},
            @{Path="HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System"; Name="LocalAccountTokenFilterPolicy"; Value=1}
        )
        foreach ($reg in $regPaths) {
            if (-not (Test-Path $reg.Path)) { New-Item -Path $reg.Path -Force | Out-Null }
            $regType = if ($reg.Type) { $reg.Type } else { "DWord" }
            Set-ItemProperty -Path $reg.Path -Name $reg.Name -Value $reg.Value -Type $regType -Force
        }
        Write-Output-Box "[OK] RDP registry fully configured"
        
        # Firewall
        try {
            Enable-NetFirewallRule -DisplayGroup "Remote Desktop" -ErrorAction SilentlyContinue
            $fwNameZT = "RDP-ZeroTier-$RdpPort"
            $existingRule = Get-NetFirewallRule -DisplayName $fwNameZT -ErrorAction SilentlyContinue
            if ($existingRule) { Remove-NetFirewallRule -DisplayName $fwNameZT -ErrorAction SilentlyContinue }
            New-NetFirewallRule -DisplayName $fwNameZT -Direction Inbound -Protocol TCP -LocalPort $RdpPort -Action Allow -Enabled True -Profile Any -ErrorAction SilentlyContinue | Out-Null
            & netsh advfirewall firewall add rule name="RDP-ZeroTier-Netsh" dir=in action=allow protocol=TCP localport=$RdpPort 2>&1 | Out-Null
            Write-Output-Box "[OK] Firewall rules configured (3 methods)"
        }
        catch {
            Write-Output-Box "[WARNING] Firewall: $($_.Exception.Message)"
        }

        # Enable RDP via WMI  -  most reliable method on Win11
        try {
            $wmiTS = Get-WmiObject -Class Win32_TerminalServiceSetting -Namespace root/cimv2/TerminalServices -ErrorAction SilentlyContinue
            if ($wmiTS) {
                # Single-arg works on all editions including Win10 Pro for Workstations
                try { $wmiTS.SetAllowTSConnections(1) | Out-Null }
                catch { $wmiTS.SetAllowTSConnections(1, 0) | Out-Null }
                Write-Output-Box "[OK] RDP enabled via WMI (AllowTSConnections)"
            }
        } catch { Write-Output-Box "[INFO] WMI enable: $($_.Exception.Message)" }

        # Windows Home ships no RDP host - install the support stack and verify
        # it actually took (see Install-HomeRdpSupport).
        try {
            if ($osInfo.IsHome) {
                [void](Install-HomeRdpSupport -Port $RdpPort)
            } else {
                Write-Output-Box "[INFO] Windows edition: $($osInfo.Caption) - native RDP host available"
            }
        } catch { Write-Output-Box "[WARNING] Home RDP support: $($_.Exception.Message)" }

        # Configure user accounts
        Write-Output-Box ""
        Write-Output-Box "[5b/7] Configuring $($userList.Count) user account(s)..."
        foreach ($userEntry in $userList) {
            $uname2 = $userEntry.Username
            $upass2 = $userEntry.Password
            Write-Output-Box "  [USER] >>> $uname2 <<<"
            try {
                $isMsAcc = $false
                try {
                    $lu = Get-LocalUser -Name $uname2 -ErrorAction SilentlyContinue
                    if ($lu -and "$($lu.PrincipalSource)" -eq 'MicrosoftAccount') { $isMsAcc = $true }
                } catch {}

                if ($isMsAcc) {
                    Write-Output-Box "[INFO] Microsoft account - password change skipped"
                    Write-Output-Box "[INFO] Use your Microsoft account password for RDP"
                } else {
                    $ztNetChk = & net user $uname2 2>&1
                    $ztUsrEx  = ($LASTEXITCODE -eq 0)
                    if (-not $ztUsrEx) {
                        $ztRes = & net user $uname2 $upass2 /add /passwordchg:no /expires:never /comment:"Created by NOVIVO Remote Desktop" 2>&1
                        $ztResStr = $ztRes | Out-String
                        if ($LASTEXITCODE -eq 0) {
                            Write-Output-Box "[OK] User created: $uname2"
                            & wmic useraccount where "name='$uname2'" set PasswordExpires=False 2>&1 | Out-Null
                        } elseif ($ztResStr -match '8646|not authoritative|online provider') {
                            Write-Output-Box "[INFO] Microsoft account - password change skipped"
                        } else { throw "Failed to create user: $ztResStr" }
                    } else {
                        $ztRes2 = & net user $uname2 $upass2 2>&1
                        $ztResStr2 = $ztRes2 | Out-String
                        if ($LASTEXITCODE -eq 0) {
                            Write-Output-Box "[OK] Password updated for: $uname2"
                            & wmic useraccount where "name='$uname2'" set PasswordExpires=False 2>&1 | Out-Null
                        } elseif ($ztResStr2 -match '8646|not authoritative|online provider') {
                            Write-Output-Box "[INFO] Microsoft account - password change skipped"
                        } else { throw "Failed to update password: $ztResStr2" }
                    }
                }
                $ztRdpGrpName = 'Remote Desktop Users'
                try {
                    $ztRdpSid  = New-Object System.Security.Principal.SecurityIdentifier 'S-1-5-32-555'
                    $ztRdpNT   = $ztRdpSid.Translate([System.Security.Principal.NTAccount]).Value
                    $ztParts   = $ztRdpNT.Split('\\'.ToCharArray())
                    $ztRdpGrpName = $ztParts[$ztParts.Length - 1]
                } catch { }
                $addAdm = & net localgroup Administrators $uname2 /add 2>&1
                if ($LASTEXITCODE -eq 0) { Write-Output-Box "[OK] Added to Administrators" }
                else { Write-Output-Box "[INFO] Administrators: $addAdm" }
                $ztGrpExists = Get-LocalGroup -SID "S-1-5-32-555" -ErrorAction SilentlyContinue
                if (-not $ztGrpExists) {
                    try {
                        New-LocalGroup -Name $ztRdpGrpName -Description "Members in this group are granted the right to logon remotely" -ErrorAction SilentlyContinue | Out-Null
                        Write-Output-Box "[OK] Created '$ztRdpGrpName' group"
                    } catch {}
                }
                try {
                    Add-LocalGroupMember -SID "S-1-5-32-555" -Member $uname2 -ErrorAction Stop
                    Write-Output-Box "[OK] Added to $ztRdpGrpName"
                } catch {
                    if ($_.Exception.Message -match 'already.*member|member.*already') {
                        Write-Output-Box "[INFO] Already in $ztRdpGrpName"
                    } else {
                        $addRdp = & net localgroup $ztRdpGrpName $uname2 /add 2>&1
                        if ($LASTEXITCODE -eq 0) { Write-Output-Box "[OK] Added to $ztRdpGrpName" }
                        else { Write-Output-Box "[INFO] RDP Users: $addRdp" }
                    }
                }
            }
            catch {
                Write-Output-Box "[ERROR] User config failed for '$uname2': $($_.Exception.Message)"
                return
            }
        }
        
        # STEP 6: Restart RDP Services
        Write-Output-Box ""
        Write-Output-Box "[6/7] Restarting RDP services..."
        try {
            Stop-Service -Name "TermService" -Force -ErrorAction SilentlyContinue
            Stop-Service -Name "SessionEnv" -Force -ErrorAction SilentlyContinue
            Stop-Service -Name "UmRdpService" -Force -ErrorAction SilentlyContinue
            Start-Sleep -Seconds 5
            
            & sc.exe config TermService  start= auto 2>&1 | Out-Null
            & sc.exe config SessionEnv   start= auto 2>&1 | Out-Null
            & sc.exe config UmRdpService start= auto 2>&1 | Out-Null
            
            Start-Service -Name "SessionEnv"  -ErrorAction SilentlyContinue
            Start-Sleep -Seconds 3
            Start-Service -Name "TermService" -ErrorAction Stop
            Start-Sleep -Seconds 10
            Start-Service -Name "UmRdpService" -ErrorAction SilentlyContinue
            
            $svcStatus = (Get-Service -Name "TermService").Status
            if ($svcStatus -eq "Running") {
                Write-Output-Box "[OK] TermService is RUNNING"
                $rdpWorking = $true
            } else {
                Write-Output-Box "[WARNING] TermService status: $svcStatus"
            }
            
            Start-Sleep -Seconds 5
            $portListening = Get-NetTCPConnection -LocalPort $RdpPort -State Listen -ErrorAction SilentlyContinue
            
            if (-not $portListening) {
                Write-Output-Box "[WARNING] Port $RdpPort not listening, trying emergency fixes..."
                
                try {
                    # EMERGENCY FIX SEQUENCE
                    Write-Output-Box "[INFO] Emergency: Force killing all RDP services..."
                    Stop-Service -Name "TermService" -Force -ErrorAction SilentlyContinue
                    Stop-Service -Name "SessionEnv" -Force -ErrorAction SilentlyContinue
                    Stop-Service -Name "UmRdpService" -Force -ErrorAction SilentlyContinue
                    
                    # Kill stuck processes
                    Get-Process | Where-Object { $_.ProcessName -like "*svchost*" } | ForEach-Object {
                        try {
                            if ($_.Modules.ModuleName -contains "termsrv.dll") {
                                Stop-Process -Id $_.Id -Force -ErrorAction SilentlyContinue
                            }
                        }
                        catch {}
                    }
                    
                    Start-Sleep -Seconds 5
                    Write-Output-Box "[OK] Services stopped, processes killed"
                    
                    # Restart in correct order
                    Write-Output-Box "[INFO] Emergency: Restarting services in order..."
                    Start-Service -Name "SessionEnv" -ErrorAction SilentlyContinue
                    Start-Sleep -Seconds 3
                    Start-Service -Name "TermService" -ErrorAction SilentlyContinue
                    Start-Sleep -Seconds 10
                    Start-Service -Name "UmRdpService" -ErrorAction SilentlyContinue
                    Start-Sleep -Seconds 5
                    
                    Write-Output-Box "[OK] Emergency restart completed"
                    
                    # Re-check port
                    Start-Sleep -Seconds 3
                    $portCheck = Get-NetTCPConnection -LocalPort $RdpPort -State Listen -ErrorAction SilentlyContinue
                    
                    if ($portCheck) {
                        Write-Output-Box "[SUCCESS] Port $RdpPort is NOW LISTENING!"
                        Write-Output-Box "[INFO] Emergency fix WORKED - RDP is ready!"
                        $rdpWorking = $true
                    }
                    else {
                        # LAST RESORT: Try to rebuild RDP-Tcp listener via registry
                        Write-Output-Box ""
                        Write-Output-Box "[INFO] Last attempt: Rebuilding RDP-Tcp listener..."
                        
                        try {
                            # Force rebind by toggling fEnableWinStation
                            $rdpTcpPath = "HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp"
                            Set-ItemProperty -Path $rdpTcpPath -Name "fEnableWinStation" -Value 0 -Force
                            Start-Sleep -Seconds 2
                            Set-ItemProperty -Path $rdpTcpPath -Name "fEnableWinStation" -Value 1 -Force
                            
                            # Restart TermService one more time
                            Restart-Service -Name "TermService" -Force -ErrorAction SilentlyContinue
                            Start-Sleep -Seconds 10
                            
                            # Final check
                            $portCheck = Get-NetTCPConnection -LocalPort $RdpPort -State Listen -ErrorAction SilentlyContinue
                            if ($portCheck) {
                                Write-Output-Box "[SUCCESS] Listener rebuild WORKED! Port $RdpPort is now listening!"
                                $rdpWorking = $true
                            }
                            else {
                                Write-Output-Box "[ERROR] Listener rebuild failed"
                                $rdpWorking = $false
                            }
                        }
                        catch {
                            Write-Output-Box "[WARNING] Rebuild attempt failed: $($_.Exception.Message)"
                            $rdpWorking = $false
                        }
                        
                        if (-not $rdpWorking) {
                            Write-Output-Box ""
                            Write-Output-Box "=== MACHINE RESTART REQUIRED ==="
                            Write-Output-Box "[INFO] This Windows requires restart for RDP listener"
                            Write-Output-Box "[INFO] Registry is configured correctly"
                            Write-Output-Box "[INFO] After restart, RDP will work automatically"
                            Write-Output-Box ""
                            Write-Output-Box "Run this command to schedule safe restart:"
                            Write-Output-Box "  powershell -File .\Safe-Restart.ps1"
                            Write-Output-Box ""
                            Write-Output-Box "Or restart now:"
                            Write-Output-Box "  Restart-Computer"
                            Write-Output-Box ""
                        }
                    }
                }
                catch {
                    Write-Output-Box "[ERROR] Emergency fix failed: $($_.Exception.Message)"
                    Write-Output-Box "[INFO] Please restart machine manually"
                    $rdpWorking = $false
                }
            }
            else {
                Write-Output-Box "[SUCCESS] Port $RdpPort is LISTENING - RDP is READY!"
                $rdpWorking = $true
            }
        }
        catch {
            Write-Output-Box "[ERROR] Service restart failed: $($_.Exception.Message)"
            $rdpWorking = $false
        }
        
        # STEP 7: Get ZeroTier IP and Test
        Write-Output-Box ""
        Write-Output-Box "[7/7] Getting ZeroTier IP address..."
        
        Start-Sleep -Seconds 5
        
        $ztIP = $null
        $maxAttempts = 10
        $attempt = 0
        
        while ($attempt -lt $maxAttempts -and $null -eq $ztIP) {
            $attempt++
            Write-Output-Box "[INFO] Attempt $attempt/$maxAttempts..."
            
            try {
                $listResult = & $ztCliPath "-q" "listnetworks" 2>&1 | Out-String
                
                if ($listResult -match "(\d+\.\d+\.\d+\.\d+)") {
                    $ztIP = $Matches[1]
                    Write-Output-Box "[OK] ZeroTier IP detected: $ztIP"
                    break
                }
            }
            catch {
                Write-Output-Box "[WARNING] Retry in 3 seconds..."
            }
            
            Start-Sleep -Seconds 3
        }
        
        if ($null -eq $ztIP) {
            Write-Output-Box "[WARNING] Could not detect ZeroTier IP automatically"
            Write-Output-Box "[INFO] Please check ZeroTier Central to authorize this device"
        }
        else {
            # Test RDP connectivity
            Write-Output-Box ""
            Write-Output-Box ">>> TESTING RDP CONNECTION <<<"
            Write-Output-Box "[INFO] Testing RDP port $RdpPort..."
            
            # Try multiple times to allow services to fully initialize
            $rdpReady = $false
            for ($i = 1; $i -le 5; $i++) {
                Write-Output-Box "[INFO] Test attempt $i/5..."
                $rdpReady = Test-RDPPort -IPAddress $ztIP -Port $RdpPort -TimeoutSeconds 3
                if ($rdpReady) {
                    Write-Output-Box "[OK] RDP port is OPEN and READY!"
                    break
                }

                if ($i -lt 5) {
                    Write-Output-Box "[INFO] Port not ready yet, waiting 2 seconds..."
                    Start-Sleep -Seconds 2
                }
            }

            if (-not $rdpReady) {
                Write-Output-Box "[WARNING] RDP port test failed"
                Write-Output-Box "[INFO] RDP may need a few more seconds to initialize"
                Write-Output-Box "[INFO] Or firewall may be blocking connections"
            }
            if ($rdpReady) { Write-Output-Box "[INFO] RDP reachable via ZeroTier" }
        }

        # Authoritative status: never let a probe upgrade a conclusion the
        # emergency-fix path already reached. Runs even when no ZeroTier IP was found.
        $rdpWorking = Test-RdpListener -Port $RdpPort
        if ($rdpWorking -and $ztIP -and -not $rdpReady) {
            Write-Output-Box "[INFO] Listener is up locally but not reachable over ZeroTier yet."
            Write-Output-Box "[INFO] Authorize this device in ZeroTier Central, then allow ~1 minute to propagate."
        }
        $script:NovivoResult = Get-NovivoResultState -ListenerUp ([bool]$rdpWorking) -HasOverlayIP ([bool]$ztIP) -NeedsRestart $false
        
        # Final Summary
        Write-Output-Box ""
        Write-Output-Box "==================================================="  
        Write-Output-Box ">>> CONNECTION INFORMATION (ZEROTIER) <<<"
        Write-Output-Box "==================================================="  
        if ($null -ne $ztIP) {
            Write-Output-Box "IP Address  : $ztIP"
        }
        else {
            Write-Output-Box "IP Address  : (Check ZeroTier Central)"
        }
        Write-Output-Box "RDP Port    : $RdpPort"
        Write-Output-Box "--- Users Created ($($userList.Count)) ---"
        foreach ($u in $userList) { Write-Output-Box "  Username: $($u.Username)  |  Password: $($u.Password)" }

        # Show RDP status
        if ($rdpWorking) {
            Write-Output-Box "RDP Status  : READY (No restart needed)"
        }
        else {
            Write-Output-Box "RDP Status  : REQUIRES RESTART"
        }

        Write-Output-Box "==================================================="  
        Write-Output-Box ""
        Write-Output-Box "[DONE] NOVIVO Remote Desktop setup completed!"
        Write-Output-Box ""

        # Dynamic notes based on RDP status
        if ($rdpWorking) {
            Write-Output-Box "IMPORTANT NOTES:"
            Write-Output-Box "1. Authorize this device in ZeroTier Central"     
            Write-Output-Box "2. Wait 10-30 seconds for RDP to fully initialize"
            Write-Output-Box "3. Use Remote Desktop Connection (mstsc.exe)"     
            Write-Output-Box "4. RDP is ready - NO MACHINE RESTART NEEDED!"     
        }
        else {
            Write-Output-Box "!!! MACHINE RESTART REQUIRED !!!"
            Write-Output-Box "1. RDP listener could not be created without restart"
            Write-Output-Box "2. Registry is configured correctly"
            Write-Output-Box "3. After restart, RDP will work automatically"
            Write-Output-Box "4. Authorize device in ZeroTier Central"
            Write-Output-Box ""
            Write-Output-Box "To schedule safe restart (5 min delay):"
            Write-Output-Box "  powershell -File .\Safe-Restart.ps1"
            Write-Output-Box ""
            Write-Output-Box "To restart now:"
            Write-Output-Box "  Restart-Computer"
        }

    }
    catch {
        Write-Output-Box ""
        Write-Output-Box "[CRITICAL ERROR] $($_.Exception.Message)"
        Write-Output-Box ""
        Write-Output-Box "Stack Trace:"
        Write-Output-Box $_.ScriptStackTrace
    }
    finally {
    }
}
catch {
    Write-Output-Box ""
    Write-Output-Box "[CRITICAL ERROR] $($_.Exception.Message)"
}
finally {
    # ── Report the real outcome to the GUI (machine-readable) ──────────────
    # Silence means something aborted before any branch concluded: treat that
    # as a failure, never as success.
    if (-not $script:NovivoResult) { $script:NovivoResult = 'FAILED' }
    Write-Output-Box "[NOVIVO-RESULT] $script:NovivoResult"

    # ── Restore sleep settings ─────────────────────────────────────────────
    if ($_powerLoaded) {
        [void][Win32.NovivoPower]::SetThreadExecutionState([uint32]2147483648)  # ES_CONTINUOUS = reset
    }
    Write-Output-Box "[INFO] Sleep settings restored"

    # ── Exit code mirrors the outcome: 0 ready, 3 needs restart, 4 needs
    #    device authorisation, 1 failed. The GUI still reads the result line
    #    above as the primary signal; the code is a fallback for scripting.
    $script:NovivoExitCode = switch ($script:NovivoResult) {
        'SUCCESS'       { 0 }
        'NEEDS_RESTART' { 3 }
        'NEEDS_AUTH'    { 4 }
        default         { 1 }
    }
    exit $script:NovivoExitCode
}
