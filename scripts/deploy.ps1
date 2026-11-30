<#
.SYNOPSIS
  Cập nhật và khởi động lại Sổ lỗi trên VPS Windows.

.DESCRIPTION
  1. git pull (chỉ fast-forward, không ghi đè sửa đổi trên VPS)
  2. Cài lại thư viện nếu requirements.txt đổi (hoặc chưa có .venv)
  3. Khởi động lại:
       - có service SoLoi (NSSM)  -> Restart-Service SoLoi
       - không có                 -> tắt tiến trình đang giữ cổng PORT trong .env,
                                     chạy nền run.py, log ghi vào logs\so-loi.log
  4. Đợi web trả lời ở 127.0.0.1:PORT, in đường dẫn log và 20 dòng log cuối

.EXAMPLE
  powershell -ExecutionPolicy Bypass -File .\scripts\deploy.ps1           # pull + restart
  powershell -ExecutionPolicy Bypass -File .\scripts\deploy.ps1 -NoPull   # chỉ restart
  powershell -ExecutionPolicy Bypass -File .\scripts\deploy.ps1 -Logs     # xem log trực tiếp (Ctrl+C để thoát)
#>
param(
    [switch]$NoPull,
    [switch]$Logs
)

$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"

$dir     = Split-Path -Parent $PSScriptRoot
$py      = Join-Path $dir ".venv\Scripts\python.exe"
$logDir  = Join-Path $dir "logs"
$logFile = Join-Path $logDir "so-loi.log"
$reqHash = Join-Path $dir ".venv\requirements.sha256"
New-Item -ItemType Directory -Force $logDir | Out-Null

function Step($m) { Write-Host "`n==> $m" -ForegroundColor Cyan }
function Ok($m)   { Write-Host "    $m" -ForegroundColor Green }
function Warn($m) { Write-Host "    $m" -ForegroundColor Yellow }
function Fail($m) { Write-Host "    LOI: $m" -ForegroundColor Red; exit 1 }

# Chạy lệnh ngoài (git, pip) mà không để stderr của nó làm script dừng
function Invoke-Native([string]$exe, [string[]]$argList) {
    $old = $ErrorActionPreference; $ErrorActionPreference = "Continue"
    & $exe @argList 2>&1 | ForEach-Object {
        $line = if ($_ -is [Management.Automation.ErrorRecord]) { $_.Exception.Message } else { "$_" }
        if ($line.Trim()) { Write-Host "    $line" }
    }
    $code = $LASTEXITCODE; $ErrorActionPreference = $old
    return $code
}

if ($Logs) {
    Write-Host "Log: $logFile  (Ctrl+C de thoat)" -ForegroundColor Cyan
    Get-Content $logFile -Tail 50 -Wait -Encoding UTF8
    exit 0
}

# --- Đọc PORT trong .env ------------------------------------------------------
$envFile = Join-Path $dir ".env"
if (-not (Test-Path $envFile)) { Fail "Khong thay $envFile" }
$port = 3000
$m = Select-String -Path $envFile -Pattern '^\s*PORT\s*=\s*(\d+)' | Select-Object -First 1
if ($m) { $port = [int]$m.Matches[0].Groups[1].Value }

# --- 1. git pull --------------------------------------------------------------
if (-not $NoPull) {
    Step "git pull"
    $before = (git -C $dir rev-parse HEAD)
    if ((Invoke-Native git @("-C", $dir, "pull", "--ff-only")) -ne 0) {
        Fail "git pull loi. Co sua file tren VPS? Xem: git -C `"$dir`" status"
    }
    $after = (git -C $dir rev-parse HEAD)
    if ($before -eq $after) { Ok "Khong co ban moi" }
    else { Invoke-Native git @("-C", $dir, "log", "--oneline", "$before..$after") | Out-Null }
}

# --- 2. Thư viện --------------------------------------------------------------
Step "Kiem tra thu vien"
if (-not (Test-Path $py)) {
    Warn "Chua co .venv, dang tao..."
    if ((Invoke-Native py @("-m", "venv", (Join-Path $dir ".venv"))) -ne 0) { Fail "Tao .venv loi" }
}
$hash = (Get-FileHash (Join-Path $dir "requirements.txt") -Algorithm SHA256).Hash
$oldHash = if (Test-Path $reqHash) { (Get-Content $reqHash -Raw).Trim() } else { "" }
if ($hash -ne $oldHash) {
    Warn "requirements.txt thay doi, dang cai..."
    if ((Invoke-Native $py @("-m", "pip", "install", "-q", "-r", (Join-Path $dir "requirements.txt"))) -ne 0) {
        Fail "pip install loi"
    }
    Set-Content -Path $reqHash -Value $hash
    Ok "Da cai xong"
} else {
    Ok "Khong doi"
}

# --- 3. Khởi động lại ---------------------------------------------------------
Step "Khoi dong lai So loi (cong $port)"
$svc = Get-Service -Name SoLoi -ErrorAction SilentlyContinue
if ($svc) {
    Restart-Service SoLoi
    Ok "Da restart service SoLoi"
} else {
    # Tắt tiến trình đang giữ cổng (và tiến trình cha .venv\python.exe / cmd.exe đã mở nó)
    $pids = @(Get-NetTCPConnection -LocalPort $port -State Listen -ErrorAction SilentlyContinue |
              Select-Object -ExpandProperty OwningProcess -Unique)
    foreach ($procId in $pids) {
        $p = Get-CimInstance Win32_Process -Filter "ProcessId=$procId"
        if ($p.CommandLine -notmatch 'run\.py') {
            Fail "Cong $port dang bi chiem boi tien trinh khac (PID $procId): $($p.CommandLine)"
        }
        $parent = Get-CimInstance Win32_Process -Filter "ProcessId=$($p.ParentProcessId)" -ErrorAction SilentlyContinue
        Stop-Process -Id $procId -Force
        if ($parent -and ($parent.CommandLine -match 'run\.py')) {
            Stop-Process -Id $parent.ProcessId -Force -ErrorAction SilentlyContinue
        }
        Ok "Da tat PID $procId"
    }
    if ($pids.Count -eq 0) { Ok "Chua chay, bat moi" }
    Start-Sleep -Seconds 1

    # Log quá 10MB thì đổi tên thành so-loi.log.1
    if ((Test-Path $logFile) -and (Get-Item $logFile).Length -gt 10MB) {
        Move-Item $logFile "$logFile.1" -Force
    }
    Add-Content -Path $logFile -Value "`n===== $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') deploy.ps1 khoi dong =====" -Encoding UTF8

    $env:PYTHONUNBUFFERED = "1"
    $env:PYTHONIOENCODING = "utf-8"
    Start-Process -FilePath "cmd.exe" `
        -ArgumentList "/c", "`"`"$py`" run.py >> `"$logFile`" 2>&1`"" `
        -WorkingDirectory $dir -WindowStyle Hidden
    Ok "Da chay nen (dong cua so PowerShell van chay; khoi dong lai VPS thi phai chay lai script)"
}

# --- 4. Kiểm tra --------------------------------------------------------------
Step "Doi web tra loi o http://127.0.0.1:$port"
$up = $false
for ($i = 0; $i -lt 30; $i++) {
    Start-Sleep -Seconds 1
    try {
        Invoke-WebRequest -Uri "http://127.0.0.1:$port/" -UseBasicParsing -TimeoutSec 3 | Out-Null
        $up = $true; break
    } catch {
        if ($_.Exception.Response) { $up = $true; break }   # 401 = dang doi dang nhap, tuc la da chay
    }
}

Write-Host ""
Write-Host "Log: $logFile" -ForegroundColor Cyan
Write-Host "Xem truc tiep: powershell -ExecutionPolicy Bypass -File `"$PSCommandPath`" -Logs" -ForegroundColor Cyan
Write-Host "----- 20 dong cuoi -----"
if (Test-Path $logFile) { Get-Content $logFile -Tail 20 -Encoding UTF8 }

if ($up) { Write-Host "`nXONG: So loi dang chay o cong $port." -ForegroundColor Green }
else     { Fail "Sau 30 giay web chua tra loi. Xem log o tren." }
