$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $MyInvocation.MyCommand.Path
$settingsFile = Join-Path $root "data\settings.json"
$port = 8765
try {
    $settings = Get-Content -Raw -Path $settingsFile | ConvertFrom-Json
    if ($null -ne $settings.serverPort) {
        $port = [Math]::Max(1024, [Math]::Min(65534, [int]$settings.serverPort))
    }
}
catch {
    Write-Host "Could not read the saved port. Using 8765." -ForegroundColor Yellow
}
$url = "http://localhost:$port"
$pidFile = Join-Path $root ("data\camera-hub-{0}.pid" -f $port)
$expectedVersion = "0.3.1"

foreach ($oldPidFile in @(Get-ChildItem (Join-Path $root "data") -Filter "camera-hub-*.pid" -ErrorAction SilentlyContinue)) {
    if ($oldPidFile.FullName -eq $pidFile) { continue }
    if ($oldPidFile.BaseName -notmatch "^camera-hub-(\d+)$") { continue }
    $oldPort = [int]$Matches[1]
    $oldPid = 0
    [void][int]::TryParse((Get-Content -Raw $oldPidFile.FullName).Trim(), [ref]$oldPid)
    if ($oldPid -le 0) {
        Remove-Item -LiteralPath $oldPidFile.FullName -Force -ErrorAction SilentlyContinue
        continue
    }
    try {
        $oldHealth = Invoke-RestMethod "http://localhost:$oldPort/api/health" -TimeoutSec 2
        if ($oldHealth.ok) {
            Write-Host "Stopping MoonFox Vision on the previous port $oldPort..." -ForegroundColor Yellow
            Stop-Process -Id $oldPid -Force -ErrorAction SilentlyContinue
            Remove-Item -LiteralPath $oldPidFile.FullName -Force -ErrorAction SilentlyContinue
            Start-Sleep -Milliseconds 800
        }
    }
    catch {
        if ($null -eq (Get-Process -Id $oldPid -ErrorAction SilentlyContinue)) {
            Remove-Item -LiteralPath $oldPidFile.FullName -Force -ErrorAction SilentlyContinue
        }
    }
}

try {
    $health = Invoke-RestMethod "$url/api/health" -TimeoutSec 2
    if ($health.ok -and $health.version -eq $expectedVersion) {
        Write-Host "MoonFox Vision is already running." -ForegroundColor Yellow
        Write-Host "Opening the existing application: $url" -ForegroundColor Gray
        Start-Process $url
        exit 10
    }
    if ($health.ok) {
        Write-Host "An older MoonFox Vision version is running." -ForegroundColor Yellow
        Write-Host "Restarting it to apply version $expectedVersion..." -ForegroundColor Gray
    }
}
catch {
    # A busy older instance may not answer the health request in time.
}

$portClient = [Net.Sockets.TcpClient]::new()
try {
    $connect = $portClient.ConnectAsync("127.0.0.1", $port)
    if ($connect.Wait(800) -and $portClient.Connected) {
        $savedPid = 0
        if (Test-Path $pidFile) {
            [void][int]::TryParse((Get-Content -Raw $pidFile).Trim(), [ref]$savedPid)
        }
        $listenerLine = netstat -ano | Select-String ("127\.0\.0\.1:{0}\s+0\.0\.0\.0:0\s+LISTENING\s+{1}$" -f $port, $savedPid)
        if ($savedPid -gt 0 -and $listenerLine) {
            Write-Host "Stopping the previous MoonFox Vision instance..." -ForegroundColor Yellow
            Write-Host "Restarting it now..." -ForegroundColor Gray
            Stop-Process -Id $savedPid -Force -ErrorAction SilentlyContinue
            Get-Process ffmpeg -ErrorAction SilentlyContinue |
                Where-Object { $_.Path -like "$root\tools\ffmpeg\*" } |
                Stop-Process -Force -ErrorAction SilentlyContinue
            Start-Sleep -Milliseconds 800
        }
        else {
            Write-Host "Port $port is occupied by an older or unknown process." -ForegroundColor Red
            Write-Host "Close the old MoonFox Vision window, then press any key and run start.bat again." -ForegroundColor Yellow
            exit 11
        }
    }
}
catch {
    # The port is free, so a new server can be started.
}
finally {
    $portClient.Dispose()
}

Get-Process ffmpeg -ErrorAction SilentlyContinue |
    Where-Object { $_.Path -like "$root\tools\ffmpeg\*" } |
    Stop-Process -Force -ErrorAction SilentlyContinue
Remove-Item -Force -Path $pidFile -ErrorAction SilentlyContinue

& (Join-Path $root "server.ps1") -Port $port -OpenBrowser
