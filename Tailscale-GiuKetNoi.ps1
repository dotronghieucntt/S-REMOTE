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
