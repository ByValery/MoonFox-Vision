param(
    [int]$Port = 8765,
    [switch]$OpenBrowser
)

$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $MyInvocation.MyCommand.Path
$webRoot = Join-Path $root "web"
$dataRoot = Join-Path $root "data"
$logRoot = Join-Path $root "logs"
$toolsRoot = Join-Path $root "tools"
$streamRoot = Join-Path $root "streams"
$cameraFile = Join-Path $dataRoot "cameras.json"
$settingsFile = Join-Path $dataRoot "settings.json"
$pidFile = Join-Path $dataRoot ("camera-hub-{0}.pid" -f $Port)
$logFile = Join-Path $logRoot ("camera-hub-{0}.log" -f (Get-Date -Format "yyyy-MM-dd"))

New-Item -ItemType Directory -Force -Path $dataRoot | Out-Null
New-Item -ItemType Directory -Force -Path $logRoot | Out-Null
New-Item -ItemType Directory -Force -Path $toolsRoot | Out-Null
New-Item -ItemType Directory -Force -Path $streamRoot | Out-Null

$script:streamProcesses = @{}
$script:recordingProcesses = @{}

if (-not ("CameraHubVideoServer" -as [type])) {
    Add-Type -TypeDefinition @"
using System;
using System.IO;
using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Threading;

public sealed class CameraHubVideoServer {
    private readonly string root;
    private readonly TcpListener listener;
    private Thread acceptThread;
    private volatile bool running;

    public CameraHubVideoServer(string rootPath, int port) {
        root = Path.GetFullPath(rootPath);
        listener = new TcpListener(IPAddress.Loopback, port);
    }

    public void Start() {
        listener.Start();
        running = true;
        acceptThread = new Thread(AcceptLoop);
        acceptThread.IsBackground = true;
        acceptThread.Start();
    }

    public void Stop() {
        running = false;
        try { listener.Stop(); } catch {}
    }

    private void AcceptLoop() {
        while (running) {
            try {
                TcpClient client = listener.AcceptTcpClient();
                ThreadPool.QueueUserWorkItem(ServeFile, client);
            } catch {
                if (!running) return;
            }
        }
    }

    private void ServeFile(object state) {
        TcpClient client = (TcpClient)state;
        try {
            client.NoDelay = true;
            client.ReceiveTimeout = 3000;
            client.SendTimeout = 5000;
            using (NetworkStream stream = client.GetStream()) {
                StreamReader reader = new StreamReader(stream, Encoding.ASCII, false, 1024, true);
                string requestLine = reader.ReadLine();
                if (String.IsNullOrWhiteSpace(requestLine)) return;

                string headerLine;
                while (!String.IsNullOrEmpty(headerLine = reader.ReadLine())) {}

                string[] parts = requestLine.Split(' ');
                if (parts.Length < 2 || parts[0] != "GET") return;
                string requestPath = Uri.UnescapeDataString(parts[1].Split('?')[0]).TrimStart('/');
                string fullPath = Path.GetFullPath(Path.Combine(root, requestPath.Replace('/', Path.DirectorySeparatorChar)));
                string safeRoot = root.TrimEnd(Path.DirectorySeparatorChar) + Path.DirectorySeparatorChar;
                if (!fullPath.StartsWith(safeRoot, StringComparison.OrdinalIgnoreCase)) {
                    WriteHeaders(stream, 404, "text/plain", 0);
                    return;
                }

                string extension = Path.GetExtension(fullPath).ToLowerInvariant();
                if (!File.Exists(fullPath) && (extension == ".ts" || extension == ".m3u8")) {
                    for (int attempt = 0; attempt < 20 && !File.Exists(fullPath); attempt++) {
                        Thread.Sleep(50);
                    }
                }
                if (!File.Exists(fullPath)) {
                    WriteHeaders(stream, 404, "text/plain", 0);
                    return;
                }

                string contentType = extension == ".m3u8" ? "application/vnd.apple.mpegurl" :
                                     extension == ".ts" ? "video/mp2t" : "application/octet-stream";
                FileInfo info = new FileInfo(fullPath);
                WriteHeaders(stream, 200, contentType, info.Length);
                using (FileStream file = new FileStream(fullPath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete)) {
                    file.CopyTo(stream, 65536);
                }
                stream.Flush();
            }
        } catch {
            try { client.Client.LingerState = new LingerOption(true, 0); } catch {}
        } finally {
            try { client.Close(); } catch {}
        }
    }

    private static void WriteHeaders(NetworkStream stream, int status, string contentType, long length) {
        string text = "HTTP/1.1 " + status + (status == 200 ? " OK" : " Not Found") + "\r\n" +
                      "Content-Type: " + contentType + "\r\n" +
                      "Content-Length: " + length + "\r\n" +
                      "Access-Control-Allow-Origin: *\r\n" +
                      "Cache-Control: no-store, no-cache, must-revalidate\r\n" +
                      "Connection: close\r\n\r\n";
        byte[] headers = Encoding.ASCII.GetBytes(text);
        stream.Write(headers, 0, headers.Length);
    }
}
"@
}

function Get-FFmpegPath {
    $local = Get-ChildItem -Path $toolsRoot -Recurse -Filter "ffmpeg.exe" -ErrorAction SilentlyContinue |
        Select-Object -First 1 -ExpandProperty FullName
    if ($local) { return $local }
    $command = Get-Command ffmpeg -ErrorAction SilentlyContinue
    if ($command) { return $command.Source }
    return $null
}

function Get-FFprobePath {
    $local = Get-ChildItem -Path $toolsRoot -Recurse -Filter "ffprobe.exe" -ErrorAction SilentlyContinue |
        Select-Object -First 1 -ExpandProperty FullName
    if ($local) { return $local }
    $command = Get-Command ffprobe -ErrorAction SilentlyContinue
    if ($command) { return $command.Source }
    return $null
}

function ConvertTo-ProcessArguments {
    param([string[]]$Arguments)
    return (($Arguments | ForEach-Object {
        $value = [string]$_
        if ($value -notmatch '[\s"]') { return $value }
        return '"' + ($value -replace '(\\*)"', '$1$1\"' -replace '(\\+)$', '$1$1') + '"'
    }) -join " ")
}

function Start-LocalProcess {
    param(
        [string]$FilePath,
        [string[]]$Arguments
    )
    $info = [Diagnostics.ProcessStartInfo]::new()
    $info.FileName = $FilePath
    $info.Arguments = ConvertTo-ProcessArguments $Arguments
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardOutput = $false
    $info.RedirectStandardError = $false

    $process = [Diagnostics.Process]::new()
    $process.StartInfo = $info
    if (-not $process.Start()) { throw "Could not start process: $FilePath" }
    return $process
}

function Write-Log {
    param(
        [string]$Message,
        [ValidateSet("INFO", "WARN", "ERROR")]
        [string]$Level = "INFO"
    )
    $line = "[{0}] [{1}] {2}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $Level, $Message
    $color = switch ($Level) {
        "ERROR" { "Red" }
        "WARN" { "Yellow" }
        default { "Gray" }
    }
    Write-Host $line -ForegroundColor $color
    Add-Content -Path $logFile -Value $line -Encoding UTF8
}

if (-not (Test-Path $cameraFile)) {
    Set-Content -Path $cameraFile -Encoding UTF8 -Value "[]"
}

if (-not (Test-Path $settingsFile)) {
    @{
        recordingPath = ""
        maxStorageGb = 100
        retentionDays = 14
        segmentMinutes = 15
        serverPort = 8765
    } | ConvertTo-Json | Set-Content -Path $settingsFile -Encoding UTF8
}

function Send-Response {
    param($Stream, [byte[]]$Bytes, [string]$ContentType, [int]$Status = 200)
    $statusText = switch ($Status) {
        200 { "OK" }
        201 { "Created" }
        206 { "Partial Content" }
        400 { "Bad Request" }
        404 { "Not Found" }
        416 { "Range Not Satisfiable" }
        default { "Internal Server Error" }
    }
    $headers = "HTTP/1.1 $Status $statusText`r`nContent-Type: $ContentType`r`nContent-Length: $($Bytes.Length)`r`nCache-Control: no-store, no-cache, must-revalidate`r`nConnection: close`r`n`r`n"
    $headerBytes = [Text.Encoding]::ASCII.GetBytes($headers)
    try {
        $Stream.Write($headerBytes, 0, $headerBytes.Length)
        if ($Bytes.Length -gt 0) {
            $Stream.Write($Bytes, 0, $Bytes.Length)
        }
        $Stream.Flush()
        return $true
    }
    catch [IO.IOException] {
        Write-Log "Client disconnected before the response was sent." "WARN"
        return $false
    }
    catch [ObjectDisposedException] {
        Write-Log "Client connection was already closed." "WARN"
        return $false
    }
}

function Send-Json {
    param($Stream, $Data, [int]$Status = 200)
    $json = ConvertTo-Json -InputObject $Data -Depth 10
    $bytes = [Text.Encoding]::UTF8.GetBytes($json)
    [void](Send-Response $Stream $bytes "application/json; charset=utf-8" $Status)
}

function Read-Request {
    param($Stream)
    $memory = [IO.MemoryStream]::new()
    $buffer = New-Object byte[] 8192
    $headerEnd = -1

    while ($headerEnd -lt 0) {
        $count = $Stream.Read($buffer, 0, $buffer.Length)
        if ($count -le 0) { break }
        $memory.Write($buffer, 0, $count)
        $rawText = [Text.Encoding]::ASCII.GetString($memory.ToArray())
        $headerEnd = $rawText.IndexOf("`r`n`r`n")
    }

    if ($headerEnd -lt 0) { throw "Invalid HTTP request." }
    $allBytes = $memory.ToArray()
    $headerBytesLength = $headerEnd + 4
    $headerText = [Text.Encoding]::ASCII.GetString($allBytes, 0, $headerEnd)
    $lines = $headerText -split "`r`n"
    $requestLine = $lines[0] -split " "
    $headers = @{}
    foreach ($line in $lines[1..($lines.Length - 1)]) {
        $separator = $line.IndexOf(":")
        if ($separator -gt 0) {
            $headers[$line.Substring(0, $separator).Trim().ToLowerInvariant()] = $line.Substring($separator + 1).Trim()
        }
    }

    $contentLength = if ($headers.ContainsKey("content-length")) { [int]$headers["content-length"] } else { 0 }
    $bodyBytes = New-Object byte[] $contentLength
    $alreadyRead = [Math]::Min($contentLength, $allBytes.Length - $headerBytesLength)
    if ($alreadyRead -gt 0) {
        [Array]::Copy($allBytes, $headerBytesLength, $bodyBytes, 0, $alreadyRead)
    }
    $offset = $alreadyRead
    while ($offset -lt $contentLength) {
        $count = $Stream.Read($bodyBytes, $offset, $contentLength - $offset)
        if ($count -le 0) { break }
        $offset += $count
    }

    return @{
        Method = $requestLine[0]
        Path = ([Uri]("http://localhost" + $requestLine[1])).AbsolutePath
        Headers = $headers
        Body = if ($contentLength -gt 0) { [Text.Encoding]::UTF8.GetString($bodyBytes) } else { "" }
    }
}

function Read-Body {
    param($Request)
    return ($Request.Body | ConvertFrom-Json)
}

function Read-Cameras {
    $content = Get-Content -Raw -Path $cameraFile
    if ([string]::IsNullOrWhiteSpace($content)) { return }
    $parsed = $content | ConvertFrom-Json
    if ($null -eq $parsed) { return }
    foreach ($camera in $parsed) { Write-Output $camera }
}

function Save-Cameras {
    param($Cameras)
    $items = @()
    foreach ($camera in $Cameras) { $items += $camera }
    ConvertTo-Json -InputObject ([object[]]$items) -Depth 10 |
        Set-Content -Path $cameraFile -Encoding UTF8
}

function Set-ObjectProperty {
    param($Object, [string]$Name, $Value)
    if ($null -ne $Object.PSObject.Properties[$Name]) {
        $Object.$Name = $Value
    }
    else {
        $Object | Add-Member -NotePropertyName $Name -NotePropertyValue $Value
    }
}

function Set-CameraRecordingState {
    param([string]$Id, [bool]$Recording)
    $cameras = [Collections.ArrayList]::new()
    foreach ($camera in @(Read-Cameras)) {
        if ([string]$camera.id -eq $Id) { Set-ObjectProperty $camera "recording" $Recording }
        [void]$cameras.Add($camera)
    }
    Save-Cameras $cameras
}

function Get-RecordingSettings {
    return (Get-Content -Raw -Path $settingsFile | ConvertFrom-Json)
}

function Get-RecordingRoot {
    $settings = Get-RecordingSettings
    $configured = [Environment]::ExpandEnvironmentVariables([string]$settings.recordingPath).Trim()
    $path = if ([string]::IsNullOrWhiteSpace($configured)) {
        Join-Path $dataRoot "recordings"
    }
    elseif ([IO.Path]::IsPathRooted($configured)) {
        $configured
    }
    else {
        Join-Path $root $configured
    }
    $fullPath = [IO.Path]::GetFullPath($path)
    New-Item -ItemType Directory -Force -Path $fullPath | Out-Null
    return $fullPath
}

function Stop-CameraRecording {
    param([string]$Id, [switch]$SkipStateUpdate)
    if ($script:recordingProcesses.ContainsKey($Id)) {
        $process = $script:recordingProcesses[$Id]
        if ($null -ne $process -and -not $process.HasExited) {
            try {
                $process.StandardInput.WriteLine("q")
                $process.StandardInput.Flush()
                if (-not $process.WaitForExit(1500)) { $process.Kill() }
            }
            catch {
                try { $process.Kill() } catch {}
            }
        }
        $script:recordingProcesses.Remove($Id)
        Write-Log "Recording stopped for camera $Id."
    }
    if (-not $SkipStateUpdate) { Set-CameraRecordingState $Id $false }
}

function Start-CameraRecording {
    param($Camera, [int]$VideoPort)
    if ([string]$Camera.protocol -ne "rtsp") {
        throw "Recording is currently supported only for RTSP cameras."
    }
    $ffmpeg = Get-FFmpegPath
    if (-not $ffmpeg) { throw "FFmpeg is not installed." }
    $id = [string]$Camera.id
    if ($script:recordingProcesses.ContainsKey($id)) {
        $existing = $script:recordingProcesses[$id]
        if ($null -ne $existing -and -not $existing.HasExited) {
            return [ordered]@{ active = $true; cameraId = $id }
        }
        $script:recordingProcesses.Remove($id)
    }

    $settings = Get-RecordingSettings
    $segmentSeconds = [Math]::Max(60, [int]$settings.segmentMinutes * 60)
    $recordingRoot = Get-RecordingRoot
    $cameraRoot = Join-Path $recordingRoot $id
    New-Item -ItemType Directory -Force -Path $cameraRoot | Out-Null
    $outputPattern = Join-Path $cameraRoot "%Y-%m-%d_%H-%M-%S.mp4"
    $playlist = Join-Path (Join-Path $streamRoot $id) "index.m3u8"
    $playlistFresh = (Test-Path $playlist) -and ((Get-Item $playlist).LastWriteTime -gt (Get-Date).AddSeconds(-10))
    if (-not $playlistFresh) {
        [void](Start-CameraStream $Camera $VideoPort)
    }
    $playlistReady = $false
    for ($attempt = 0; $attempt -lt 20; $attempt++) {
        if ((Test-Path $playlist) -and (Get-Item $playlist).Length -gt 0) {
            $playlistReady = $true
            break
        }
        Start-Sleep -Milliseconds 500
    }
    if (-not $playlistReady) { throw "The local camera stream did not become ready for recording." }

    $arguments = @(
        "-hide_banner", "-loglevel", "warning",
        "-live_start_index", "-2",
        "-i", "http://localhost:$VideoPort/$id/index.m3u8",
        "-map", "0:v:0",
        "-map", "0:a:0?",
        "-c:v", "copy",
        "-c:a", "copy",
        "-f", "segment",
        "-segment_time", [string]$segmentSeconds,
        "-reset_timestamps", "1",
        "-strftime", "1",
        "-segment_format", "mp4",
        "-segment_format_options", "movflags=+frag_keyframe+empty_moov+default_base_moof",
        $outputPattern
    )

    $info = [Diagnostics.ProcessStartInfo]::new()
    $info.FileName = $ffmpeg
    $info.Arguments = ConvertTo-ProcessArguments $arguments
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardInput = $true
    $info.RedirectStandardOutput = $false
    $info.RedirectStandardError = $false
    $process = [Diagnostics.Process]::new()
    $process.StartInfo = $info
    if (-not $process.Start()) { throw "Could not start camera recording." }
    $fileReady = $false
    for ($attempt = 0; $attempt -lt 16; $attempt++) {
        Start-Sleep -Milliseconds 500
        if ($process.HasExited) { break }
        if (@(Get-ChildItem -Path $cameraRoot -File -Filter "*.mp4" -ErrorAction SilentlyContinue |
            Where-Object { $_.LastWriteTime -gt (Get-Date).AddSeconds(-15) }).Count -gt 0) {
            $fileReady = $true
            break
        }
    }
    if (-not $fileReady) {
        try { $process.Kill() } catch {}
        throw "FFmpeg did not create a recording file."
    }

    $script:recordingProcesses[$id] = $process
    Set-CameraRecordingState $id $true
    Write-Log "Recording started for camera $id in $cameraRoot."
    return [ordered]@{
        active = $true
        cameraId = $id
        path = $cameraRoot
    }
}

function Get-RecordingStatus {
    foreach ($id in @($script:recordingProcesses.Keys)) {
        $process = $script:recordingProcesses[$id]
        if ($null -eq $process -or $process.HasExited) {
            $script:recordingProcesses.Remove($id)
            Set-CameraRecordingState $id $false
        }
    }
    return @($script:recordingProcesses.Keys)
}

function Invoke-RecordingCleanup {
    $settings = Get-RecordingSettings
    $recordingRoot = Get-RecordingRoot
    $cutoff = (Get-Date).AddDays(-[Math]::Max(1, [int]$settings.retentionDays))
    $activeIds = @(Get-RecordingStatus)
    $files = @(Get-ChildItem -Path $recordingRoot -Recurse -File -Filter "*.mp4" -ErrorAction SilentlyContinue)
    foreach ($file in $files) {
        $cameraId = $file.Directory.Name
        if ($file.LastWriteTime -lt $cutoff -and $activeIds -notcontains $cameraId) {
            Remove-Item -LiteralPath $file.FullName -Force -ErrorAction SilentlyContinue
        }
    }

    $limitBytes = [int64]([Math]::Max(1, [double]$settings.maxStorageGb) * 1GB)
    $files = @(Get-ChildItem -Path $recordingRoot -Recurse -File -Filter "*.mp4" -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime)
    $total = [int64](($files | Measure-Object -Property Length -Sum).Sum)
    foreach ($file in $files) {
        if ($total -le $limitBytes) { break }
        if ($activeIds -contains $file.Directory.Name) { continue }
        $length = $file.Length
        Remove-Item -LiteralPath $file.FullName -Force -ErrorAction SilentlyContinue
        if (-not (Test-Path -LiteralPath $file.FullName)) { $total -= $length }
    }
}

function Get-ArchiveItems {
    Invoke-RecordingCleanup
    $recordingRoot = Get-RecordingRoot
    $activeIds = @(Get-RecordingStatus)
    $cameras = @(Read-Cameras)
    $items = @()
    foreach ($file in @(Get-ChildItem -Path $recordingRoot -Recurse -File -Filter "*.mp4" -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending)) {
        $cameraId = $file.Directory.Name
        $camera = $cameras | Where-Object { [string]$_.id -eq $cameraId } | Select-Object -First 1
        $items += [ordered]@{
            cameraId = $cameraId
            cameraName = if ($camera) { [string]$camera.name } else { "Deleted camera" }
            fileName = $file.Name
            size = [int64]$file.Length
            createdAt = $file.CreationTime.ToString("o")
            modifiedAt = $file.LastWriteTime.ToString("o")
            active = $activeIds -contains $cameraId -and
                $file.FullName -eq (Get-ChildItem $file.DirectoryName -Filter "*.mp4" | Sort-Object LastWriteTime | Select-Object -Last 1).FullName
            url = "/recordings/$cameraId/$([Uri]::EscapeDataString($file.Name))"
        }
    }
    return $items
}

function Get-LocalNetworks {
    $networks = @()
    $addresses = [Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces() |
        Where-Object { $_.OperationalStatus -eq [Net.NetworkInformation.OperationalStatus]::Up } |
        ForEach-Object { $_.GetIPProperties().UnicastAddresses } |
        Where-Object {
            $_.Address.AddressFamily -eq [Net.Sockets.AddressFamily]::InterNetwork -and
            -not [Net.IPAddress]::IsLoopback($_.Address)
        }

    foreach ($address in $addresses) {
        $parts = $address.Address.ToString().Split(".")
        if ($parts.Count -eq 4) {
            $prefix = "$($parts[0]).$($parts[1]).$($parts[2])"
            $isPrivate = $parts[0] -eq "10" -or
                ($parts[0] -eq "192" -and $parts[1] -eq "168") -or
                ($parts[0] -eq "172" -and [int]$parts[1] -ge 16 -and [int]$parts[1] -le 31)
            if ($isPrivate -and $networks -notcontains $prefix) { $networks += $prefix }
        }
    }
    return $networks
}

function Find-Cameras {
    param([string]$Subnet, [int]$Start, [int]$End)

    if ($Subnet -notmatch "^(10|192\.168|172\.(1[6-9]|2[0-9]|3[01]))(\.\d{1,3}){1,2}$") {
        throw "Only private local IPv4 subnets are allowed."
    }
    if ($Start -lt 1 -or $End -gt 254 -or $Start -gt $End -or ($End - $Start) -gt 253) {
        throw "Invalid address range."
    }

    $ports = @(554, 8554)
    $pool = [RunspaceFactory]::CreateRunspacePool(1, 32)
    $pool.Open()
    $workers = @()
    $script = {
        param($Ip, $Ports)
        $openPorts = @()
        $rtspPort = $null
        foreach ($port in $Ports) {
            $client = [Net.Sockets.TcpClient]::new()
            try {
                $connectTask = $client.ConnectAsync($Ip, $port)
                $completed = $connectTask.Wait(350)
                if (-not $completed -or
                    $connectTask.Status -ne [Threading.Tasks.TaskStatus]::RanToCompletion -or
                    -not $client.Connected) { continue }

                $stream = $client.GetStream()
                $stream.ReadTimeout = 900
                $stream.WriteTimeout = 900
                $request = [Text.Encoding]::ASCII.GetBytes(
                    "OPTIONS rtsp://$Ip`:$port/ RTSP/1.0`r`nCSeq: 1`r`nUser-Agent: CameraHub`r`n`r`n"
                )
                $stream.Write($request, 0, $request.Length)
                $buffer = New-Object byte[] 512
                $read = $stream.Read($buffer, 0, $buffer.Length)
                if ($read -gt 0) {
                    $response = [Text.Encoding]::ASCII.GetString($buffer, 0, $read)
                    if ($response.StartsWith("RTSP/1.0", [StringComparison]::OrdinalIgnoreCase)) {
                        $openPorts += $port
                        $rtspPort = $port
                        break
                    }
                }
            }
            catch {}
            finally { $client.Dispose() }
        }
        if ($null -ne $rtspPort) {
            [pscustomobject]@{ ip = $Ip; ports = $openPorts; rtspPort = $rtspPort }
        }
    }

    try {
        for ($hostNumber = $Start; $hostNumber -le $End; $hostNumber++) {
            $ip = "$Subnet.$hostNumber"
            $powerShell = [PowerShell]::Create()
            $powerShell.RunspacePool = $pool
            [void]$powerShell.AddScript($script).AddArgument($ip).AddArgument($ports)
            $workers += [pscustomobject]@{
                PowerShell = $powerShell
                Handle = $powerShell.BeginInvoke()
            }
        }

        $devices = @()
        foreach ($worker in $workers) {
            $result = $worker.PowerShell.EndInvoke($worker.Handle)
            if ($null -ne $result) {
                foreach ($device in $result) {
                    $devicePorts = @($device.ports)
                    $port = [int]$device.rtspPort
                    $devices += [ordered]@{
                        ip = [string]$device.ip
                        ports = $devicePorts
                        protocol = "rtsp"
                        verified = $true
                        suggestedUrl = "rtsp://$($device.ip):$port/"
                    }
                }
            }
            $worker.PowerShell.Dispose()
        }
        return @($devices | Sort-Object { [Version]$_.ip })
    }
    finally {
        foreach ($worker in $workers) {
            if ($null -ne $worker.PowerShell) { $worker.PowerShell.Dispose() }
        }
        $pool.Close()
        $pool.Dispose()
    }
}

function Test-CameraConnection {
    param($Camera)
    $hostName = ""
    $port = 0
    try {
        $uri = [Uri]$Camera.url
        $hostName = $uri.Host
        $port = if (-not $uri.IsDefaultPort) {
            $uri.Port
        }
        elseif ($uri.Scheme -eq "rtsp") {
            554
        }
        elseif ($uri.Scheme -eq "https") {
            443
        }
        else {
            80
        }

        $client = [Net.Sockets.TcpClient]::new()
        try {
            $connectTask = $client.ConnectAsync($uri.Host, $port)
            $online = $connectTask.Wait(1200) -and $client.Connected
            return [ordered]@{
                online = $online
                host = $hostName
                port = $port
                checkedAt = [DateTime]::UtcNow.ToString("o")
            }
        }
        finally {
            $client.Dispose()
        }
    }
    catch {
        return [ordered]@{
            online = $false
            host = $hostName
            port = $port
            error = $_.Exception.Message
            checkedAt = [DateTime]::UtcNow.ToString("o")
        }
    }
}

function Get-AuthenticatedRtspUrl {
    param($Camera, [string]$Url)
    $uri = [Uri]$Url
    if ([string]::IsNullOrWhiteSpace([string]$Camera.username)) { return $Url }
    $user = [Uri]::EscapeDataString([string]$Camera.username)
    $password = [Uri]::EscapeDataString([string]$Camera.password)
    return "{0}://{1}:{2}@{3}{4}" -f $uri.Scheme, $user, $password, $uri.Authority, $uri.PathAndQuery
}

function Test-RtspUrl {
    param([string]$Url)
    $ffprobe = Get-FFprobePath
    if (-not $ffprobe) { throw "FFprobe is not installed." }

    $arguments = @(
        "-v", "error",
        "-rtsp_transport", "tcp",
        "-timeout", "3000000",
        "-select_streams", "v:0",
        "-show_entries", "stream=codec_name,width,height",
        "-of", "json",
        $Url
    )
    $info = [Diagnostics.ProcessStartInfo]::new()
    $info.FileName = $ffprobe
    $info.Arguments = ConvertTo-ProcessArguments $arguments
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    $process = [Diagnostics.Process]::new()
    $process.StartInfo = $info
    if (-not $process.Start()) { return $null }
    $outputTask = $process.StandardOutput.ReadToEndAsync()
    $errorTask = $process.StandardError.ReadToEndAsync()
    if (-not $process.WaitForExit(5000)) {
        try { $process.Kill() } catch {}
        return $null
    }
    $outputTask.Wait(1000) | Out-Null
    $errorTask.Wait(1000) | Out-Null
    if ($process.ExitCode -ne 0) { return $null }
    $text = $outputTask.Result
    if ([string]::IsNullOrWhiteSpace($text)) { return $null }
    $probeInfo = $text | ConvertFrom-Json
    if (@($probeInfo.streams).Count -eq 0) { return $null }
    return $probeInfo.streams[0]
}

function Find-RtspStream {
    param($Camera)
    if (-not (Get-FFprobePath)) { throw "FFmpeg is not installed." }

    $baseUri = [Uri]$Camera.url
    $authorities = @($baseUri.Authority)
    $defaultRtspAuthority = "$($baseUri.Host):554"
    if ($authorities -notcontains $defaultRtspAuthority) {
        $authorities += $defaultRtspAuthority
    }
    $paths = @(
        $baseUri.PathAndQuery,
        "/Streaming/Channels/101",
        "/Streaming/Channels/102",
        "/cam/realmonitor?channel=1&subtype=0",
        "/cam/realmonitor?channel=1&subtype=1",
        "/h264Preview_01_main",
        "/h264Preview_01_sub",
        "/h264",
        "/h264_2",
        "/h264_3",
        "/h264_4",
        "/jpeg",
        "/live/ch00_0",
        "/live/ch00_1",
        "/live/main",
        "/live/sub",
        "/stream1",
        "/stream2",
        "/live0",
        "/live1",
        "/11",
        "/12",
        "/0",
        "/1"
    ) | Select-Object -Unique

    foreach ($authority in $authorities) {
        foreach ($path in $paths) {
            if ([string]::IsNullOrWhiteSpace($path) -or $path -eq "/") { continue }
            $candidate = "rtsp://$authority$path"
            $authenticated = Get-AuthenticatedRtspUrl $Camera $candidate
            Write-Log "Testing RTSP path for camera $($Camera.id) on $authority`: $path"
            $info = Test-RtspUrl $authenticated
            if ($info) {
                return [ordered]@{
                    url = $candidate
                    codec = [string]$info.codec_name
                    width = [int]$info.width
                    height = [int]$info.height
                }
            }
        }
    }
    return $null
}

function Stop-CameraStream {
    param([string]$Id)
    if ($script:streamProcesses.ContainsKey($Id)) {
        $process = $script:streamProcesses[$Id]
        if ($null -ne $process -and -not $process.HasExited) {
            try { $process.Kill() } catch {}
        }
        $script:streamProcesses.Remove($Id)
    }
}

function Remove-CameraStreamFiles {
    param([string]$Id)
    $cameraStreamRoot = Join-Path $streamRoot $Id
    if (Test-Path $cameraStreamRoot) {
        Remove-Item -Recurse -Force -Path $cameraStreamRoot -ErrorAction SilentlyContinue
    }
}

function Get-CameraStreamProfile {
    param($Camera)
    $preset = [string]$Camera.qualityPreset
    if ($preset -notin @("original", "fullhd", "hd", "balanced", "economy")) {
        $preset = "balanced"
    }
    $fps = if ($null -ne $Camera.streamFps) { [int]$Camera.streamFps } else { 15 }
    $fps = [Math]::Max(5, [Math]::Min(30, $fps))
    $defaultBitrate = switch ($preset) {
        "original" { 4000 }
        "fullhd" { 2500 }
        "hd" { 1600 }
        "economy" { 600 }
        default { 1200 }
    }
    $bitrate = if ($null -ne $Camera.streamBitrateKbps) {
        [int]$Camera.streamBitrateKbps
    } else {
        $defaultBitrate
    }
    $bitrate = [Math]::Max(250, [Math]::Min(12000, $bitrate))
    $filter = switch ($preset) {
        "original" { "fps=$fps" }
        "fullhd" { "scale=w=1920:h=1080:force_original_aspect_ratio=decrease:force_divisible_by=2,fps=$fps" }
        "hd" { "scale=w=1280:h=720:force_original_aspect_ratio=decrease:force_divisible_by=2,fps=$fps" }
        "economy" { "scale=w=640:h=360:force_original_aspect_ratio=decrease:force_divisible_by=2,fps=$fps" }
        default { "scale=w=960:h=720:force_original_aspect_ratio=decrease:force_divisible_by=2,fps=$fps" }
    }
    $codecProfile = if ($preset -in @("original", "fullhd")) { "main" } else { "baseline" }
    $level = switch ($preset) {
        "original" { "5.0" }
        "fullhd" { "4.1" }
        "economy" { "3.0" }
        default { "3.1" }
    }
    return [ordered]@{
        preset = $preset
        fps = $fps
        bitrate = $bitrate
        maxrate = [int][Math]::Ceiling($bitrate * 1.25)
        bufsize = [int][Math]::Ceiling($bitrate * 2.5)
        filter = $filter
        profile = $codecProfile
        level = $level
        gop = $fps * 2
    }
}

function Start-CameraStream {
    param($Camera, [int]$VideoPort, [switch]$Force)
    $ffmpeg = Get-FFmpegPath
    if (-not $ffmpeg) { throw "FFmpeg is not installed." }
    if ([string]::IsNullOrWhiteSpace([string]$Camera.url)) { throw "Camera URL is empty." }

    $id = [string]$Camera.id
    $cameraStreamRoot = Join-Path $streamRoot $id
    $playlist = Join-Path $cameraStreamRoot "index.m3u8"
    if (-not $Force -and $script:streamProcesses.ContainsKey($id)) {
        $existing = $script:streamProcesses[$id]
        $playlistFresh = (Test-Path $playlist) -and ((Get-Item $playlist).LastWriteTime -gt (Get-Date).AddSeconds(-10))
        $recentlyStarted = $null -ne $existing -and $existing.StartTime -gt (Get-Date).AddSeconds(-20)
        if ($null -ne $existing -and -not $existing.HasExited -and ($playlistFresh -or $recentlyStarted)) {
            return [ordered]@{
                started = $true
                reused = $true
                playlist = "http://localhost:$VideoPort/$id/index.m3u8"
            }
        }
    }

    Stop-CameraStream $id
    Remove-CameraStreamFiles $id
    New-Item -ItemType Directory -Force -Path $cameraStreamRoot | Out-Null

    $inputUrl = Get-AuthenticatedRtspUrl $Camera ([string]$Camera.url)
    $profile = Get-CameraStreamProfile $Camera
    $segmentPattern = Join-Path $cameraStreamRoot "segment-%05d.ts"
    $arguments = @(
        "-hide_banner", "-loglevel", "warning",
        "-filter_threads", "1",
        "-rtsp_transport", "tcp",
        "-fflags", "+genpts+discardcorrupt",
        "-use_wallclock_as_timestamps", "1",
        "-probesize", "1000000",
        "-analyzeduration", "1000000",
        "-i", $inputUrl,
        "-map", "0:v:0",
        "-map", "0:a:0?",
        "-vf", [string]$profile.filter,
        "-c:v", "libx264",
        "-threads:v", "2",
        "-profile:v", [string]$profile.profile,
        "-level:v", [string]$profile.level,
        "-preset", "ultrafast",
        "-tune", "zerolatency",
        "-b:v", "$($profile.bitrate)k",
        "-maxrate", "$($profile.maxrate)k",
        "-bufsize", "$($profile.bufsize)k",
        "-pix_fmt", "yuv420p",
        "-g", [string]$profile.gop,
        "-keyint_min", [string]$profile.gop,
        "-sc_threshold", "0",
        "-fps_mode", "cfr",
        "-c:a", "aac",
        "-b:a", "64k",
        "-ac", "1",
        "-ar", "44100",
        "-f", "hls",
        "-hls_time", "2",
        "-hls_list_size", "6",
        "-hls_delete_threshold", "2",
        "-hls_flags", "delete_segments+independent_segments+omit_endlist+temp_file",
        "-hls_segment_filename", $segmentPattern,
        $playlist
    )
    $process = Start-LocalProcess $ffmpeg $arguments
    $script:streamProcesses[$id] = $process
    $playlistReady = $false
    for ($attempt = 0; $attempt -lt 40; $attempt++) {
        Start-Sleep -Milliseconds 250
        if ($process.HasExited) { break }
        $segments = @(Get-ChildItem -Path $cameraStreamRoot -Filter "segment-*.ts" -File -ErrorAction SilentlyContinue)
        if ((Test-Path $playlist) -and (Get-Item $playlist).Length -gt 0 -and $segments.Count -gt 0) {
            $playlistReady = $true
            break
        }
    }
    if (-not $playlistReady) {
        try { if (-not $process.HasExited) { $process.Kill() } } catch {}
        $script:streamProcesses.Remove($id)
        throw "The camera started, but the HLS playlist was not created."
    }
    Write-Log "Video stream started for camera $($Camera.id): $($profile.preset), $($profile.fps) FPS, $($profile.bitrate) Kbps."
    return [ordered]@{
        started = $true
        reused = $false
        playlist = "http://localhost:$VideoPort/$($Camera.id)/index.m3u8"
    }
}

function Send-File {
    param($Stream, [string]$RelativePath, $RequestHeaders = @{})
    $rootPath = $webRoot
    $path = $RelativePath
    if ($RelativePath.StartsWith("/streams/")) {
        $rootPath = $streamRoot
        $path = $RelativePath.Substring("/streams".Length)
    }
    elseif ($RelativePath.StartsWith("/recordings/")) {
        $rootPath = Get-RecordingRoot
        $path = $RelativePath.Substring("/recordings".Length)
    }
    $safePath = $path.TrimStart("/").Replace("/", [IO.Path]::DirectorySeparatorChar)
    if ([string]::IsNullOrWhiteSpace($safePath)) { $safePath = "index.html" }

    $fullPath = [IO.Path]::GetFullPath((Join-Path $rootPath $safePath))
    $safeRoot = [IO.Path]::GetFullPath($rootPath) + [IO.Path]::DirectorySeparatorChar
    if (-not $fullPath.StartsWith($safeRoot, [StringComparison]::OrdinalIgnoreCase) -or -not (Test-Path $fullPath -PathType Leaf)) {
        [void](Send-Response $Stream ([byte[]]@()) "text/plain; charset=utf-8" 404)
        return
    }

    $mime = switch ([IO.Path]::GetExtension($fullPath).ToLowerInvariant()) {
        ".html" { "text/html; charset=utf-8" }
        ".css"  { "text/css; charset=utf-8" }
        ".js"   { "application/javascript; charset=utf-8" }
        ".m3u8" { "application/vnd.apple.mpegurl" }
        ".ts"   { "video/mp2t" }
        ".mp4"  { "video/mp4" }
        ".svg"  { "image/svg+xml" }
        ".png"  { "image/png" }
        default { "application/octet-stream" }
    }

    $fileInfo = Get-Item -LiteralPath $fullPath
    $start = [int64]0
    $end = [int64]($fileInfo.Length - 1)
    $status = 200
    $rangeHeader = if ($null -ne $RequestHeaders -and $RequestHeaders.ContainsKey("range")) {
        [string]$RequestHeaders["range"]
    } else { "" }
    if ($rangeHeader -match "^bytes=(\d*)-(\d*)$") {
        if (-not [string]::IsNullOrWhiteSpace($Matches[1])) { $start = [int64]$Matches[1] }
        if (-not [string]::IsNullOrWhiteSpace($Matches[2])) { $end = [int64]$Matches[2] }
        if ($start -lt 0 -or $start -ge $fileInfo.Length) {
            [void](Send-Response $Stream ([byte[]]@()) "text/plain; charset=utf-8" 416)
            return
        }
        $end = [Math]::Min($end, $fileInfo.Length - 1)
        $status = 206
    }
    $length = $end - $start + 1
    $statusText = if ($status -eq 206) { "Partial Content" } else { "OK" }
    $extra = "Accept-Ranges: bytes`r`n"
    if ($status -eq 206) {
        $extra += "Content-Range: bytes $start-$end/$($fileInfo.Length)`r`n"
    }
    $headers = "HTTP/1.1 $status $statusText`r`nContent-Type: $mime`r`nContent-Length: $length`r`n$extra" +
        "Cache-Control: no-store, no-cache, must-revalidate`r`nConnection: close`r`n`r`n"
    $headerBytes = [Text.Encoding]::ASCII.GetBytes($headers)
    try {
        $Stream.Write($headerBytes, 0, $headerBytes.Length)
        $file = [IO.FileStream]::new(
            $fullPath,
            [IO.FileMode]::Open,
            [IO.FileAccess]::Read,
            [IO.FileShare]::ReadWrite
        )
        try {
            [void]$file.Seek($start, [IO.SeekOrigin]::Begin)
            $buffer = New-Object byte[] 65536
            $remaining = $length
            while ($remaining -gt 0) {
                $read = $file.Read($buffer, 0, [int][Math]::Min($buffer.Length, $remaining))
                if ($read -le 0) { break }
                $Stream.Write($buffer, 0, $read)
                $remaining -= $read
            }
            $Stream.Flush()
        }
        finally {
            $file.Dispose()
        }
    }
    catch [IO.IOException] {
        # Browsers routinely cancel range requests while seeking or leaving the archive page.
    }
}

$listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, $Port)
$videoPort = $Port + 1
$videoServer = [CameraHubVideoServer]::new($streamRoot, $videoPort)
$appUrl = "http://localhost:$Port"

$savedAtStartup = [Collections.ArrayList]::new()
foreach ($camera in @(Read-Cameras)) {
    Set-ObjectProperty $camera "recording" $false
    if ($null -eq $camera.PSObject.Properties["qualityPreset"]) {
        Set-ObjectProperty $camera "qualityPreset" "balanced"
    }
    if ($null -eq $camera.PSObject.Properties["streamFps"]) {
        Set-ObjectProperty $camera "streamFps" 15
    }
    if ($null -eq $camera.PSObject.Properties["streamBitrateKbps"]) {
        Set-ObjectProperty $camera "streamBitrateKbps" 1200
    }
    [void]$savedAtStartup.Add($camera)
}
Save-Cameras $savedAtStartup

try {
    $listener.Start()
    $videoServer.Start()
    Set-Content -Path $pidFile -Value $PID -Encoding ASCII
}
catch {
    Write-Log "Could not start the server on port $Port. The application may already be running." "ERROR"
    Write-Log $_.Exception.Message "ERROR"
    throw
}

Write-Host ""
Write-Host "============================================================" -ForegroundColor DarkCyan
Write-Host " MoonFox Vision 0.3.1" -ForegroundColor Cyan
Write-Host "============================================================" -ForegroundColor DarkCyan
Write-Log "Server started: $appUrl"
Write-Log "Parallel video server started: http://localhost:$videoPort"
Write-Log "Log file: $logFile"
Write-Log "Press Ctrl+C to stop."

if ($OpenBrowser) {
    try {
        Start-Process $appUrl
        Write-Log "Application page opened in the default browser."
    }
    catch {
        Write-Log "Could not open the browser automatically: $($_.Exception.Message)" "WARN"
        Write-Log "Open this address manually: $appUrl" "WARN"
    }
}

try {
    while ($true) {
        $client = $listener.AcceptTcpClient()
        $stream = $client.GetStream()
        try {
            $request = Read-Request $stream
            $path = $request.Path.TrimEnd("/")
            $method = $request.Method
            $remoteAddress = $client.Client.RemoteEndPoint.Address.ToString()
            if (-not $request.Path.StartsWith("/streams/")) {
                Write-Log "$method $($request.Path) from $remoteAddress"
            }

            if ($path -eq "/api/cameras" -and $method -eq "GET") {
                $savedCameras = @(Read-Cameras)
                Send-Json $stream $savedCameras
                continue
            }

            if ($path -eq "/api/cameras" -and $method -eq "POST") {
                $body = Read-Body $request
                if ([string]::IsNullOrWhiteSpace($body.name) -or [string]::IsNullOrWhiteSpace($body.url)) {
                    Send-Json $stream @{ error = "Name and URL are required." } 400
                    continue
                }

                $cameras = [Collections.ArrayList]::new()
                foreach ($savedCamera in @(Read-Cameras)) { [void]$cameras.Add($savedCamera) }
                $camera = [ordered]@{
                    id = [guid]::NewGuid().ToString()
                    name = [string]$body.name
                    location = [string]$body.location
                    protocol = [string]$body.protocol
                    url = [string]$body.url
                    username = [string]$body.username
                    password = [string]$body.password
                    webPort = if ($null -ne $body.webPort -and [string]$body.webPort -ne "") { [int]$body.webPort } else { 80 }
                    qualityPreset = if ([string]$body.qualityPreset -in @("original", "fullhd", "hd", "balanced", "economy")) { [string]$body.qualityPreset } else { "balanced" }
                    streamFps = if ($null -ne $body.streamFps) { [Math]::Max(5, [Math]::Min(30, [int]$body.streamFps)) } else { 15 }
                    streamBitrateKbps = if ($null -ne $body.streamBitrateKbps) { [Math]::Max(250, [Math]::Min(12000, [int]$body.streamBitrateKbps)) } else { 1200 }
                    enabled = $true
                    recording = $false
                    createdAt = [DateTime]::UtcNow.ToString("o")
                }
                [void]$cameras.Add($camera)
                Save-Cameras $cameras
                Send-Json $stream $camera 201
                continue
            }

            if ($path -eq "/api/cameras/validate" -and $method -eq "POST") {
                $body = Read-Body $request
                if ([string]::IsNullOrWhiteSpace([string]$body.url)) {
                    Send-Json $stream @{ error = "Enter the camera address."; code = "address_required" } 400
                    continue
                }
                if ([string]$body.protocol -ne "rtsp") {
                    Send-Json $stream @{
                        valid = $true
                        url = [string]$body.url
                        message = "The address is valid for this protocol."
                    }
                    continue
                }
                $temporaryCamera = [pscustomobject]@{
                    id = "validation"
                    url = [string]$body.url
                    username = [string]$body.username
                    password = [string]$body.password
                }
                try {
                    if (-not [string]::IsNullOrWhiteSpace([string]$body.id)) {
                        $validationId = [string]$body.id
                        Stop-CameraRecording $validationId
                        Stop-CameraStream $validationId
                        Start-Sleep -Milliseconds 500
                    }
                    $uri = [Uri]$temporaryCamera.url
                    $found = $null
                    if (-not [string]::IsNullOrWhiteSpace($uri.PathAndQuery) -and $uri.PathAndQuery -ne "/") {
                        $info = Test-RtspUrl (Get-AuthenticatedRtspUrl $temporaryCamera ([string]$temporaryCamera.url))
                        if ($info) {
                            $found = [ordered]@{
                                url = [string]$temporaryCamera.url
                                codec = [string]$info.codec_name
                                width = [int]$info.width
                                height = [int]$info.height
                            }
                        }
                    }
                    else {
                        $found = Find-RtspStream $temporaryCamera
                    }
                    if (-not $found) {
                        Send-Json $stream @{
                            error = "Could not authenticate or find a video stream. Check the login, password, IP address, and RTSP port."
                            code = "camera_auth_failed"
                        } 400
                        continue
                    }
                    Send-Json $stream @{
                        valid = $true
                        url = $found.url
                        codec = $found.codec
                        width = $found.width
                        height = $found.height
                        message = "Connection and credentials verified."
                    }
                }
                catch {
                    Send-Json $stream @{
                        error = "Camera validation error: $($_.Exception.Message)"
                        code = "camera_validation_error"
                    } 400
                }
                continue
            }

            if ($path -eq "/api/cameras/order" -and $method -eq "PUT") {
                $body = Read-Body $request
                $ids = @($body.ids)
                $cameras = @(Read-Cameras)
                if ($ids.Count -ne $cameras.Count) {
                    Send-Json $stream @{ error = "Camera order does not match the saved cameras." } 400
                    continue
                }
                $ordered = @()
                foreach ($id in $ids) {
                    $camera = $cameras | Where-Object { $_.id -eq $id } | Select-Object -First 1
                    if ($null -eq $camera) {
                        Send-Json $stream @{ error = "Unknown camera in order." } 400
                        $ordered = $null
                        break
                    }
                    $ordered += $camera
                }
                if ($null -eq $ordered) { continue }
                Save-Cameras $ordered
                Send-Json $stream @{ ok = $true }
                continue
            }

            if ($path -match "^/api/cameras/([^/]+)/test$" -and $method -eq "POST") {
                $id = [regex]::Match($path, "^/api/cameras/([^/]+)/test$").Groups[1].Value
                $camera = @(Read-Cameras) | Where-Object { $_.id -eq $id } | Select-Object -First 1
                if ($null -eq $camera) {
                    Send-Json $stream @{ error = "Camera not found." } 404
                    continue
                }
                Send-Json $stream (Test-CameraConnection $camera)
                continue
            }

            if ($path -match "^/api/cameras/([^/]+)/discover$" -and $method -eq "POST") {
                $id = [regex]::Match($path, "^/api/cameras/([^/]+)/discover$").Groups[1].Value
                $cameras = [Collections.ArrayList]::new()
                foreach ($savedCamera in @(Read-Cameras)) { [void]$cameras.Add($savedCamera) }
                $index = -1
                for ($i = 0; $i -lt $cameras.Count; $i++) {
                    if ($cameras[$i].id -eq $id) { $index = $i; break }
                }
                if ($index -lt 0) {
                    Send-Json $stream @{ error = "Camera not found." } 404
                    continue
                }
                try {
                    Stop-CameraRecording $id
                    Stop-CameraStream $id
                    Remove-CameraStreamFiles $id
                    Start-Sleep -Milliseconds 750
                    $found = Find-RtspStream $cameras[$index]
                    if (-not $found) {
                        Send-Json $stream @{ error = "A working RTSP stream was not found. Check login, password, and camera settings." } 404
                        continue
                    }
                    $cameras[$index].url = $found.url
                    $cameras[$index].protocol = "rtsp"
                    Save-Cameras $cameras
                    Send-Json $stream $found
                }
                catch {
                    Send-Json $stream @{ error = $_.Exception.Message } 400
                }
                continue
            }

            if ($path -match "^/api/cameras/([^/]+)/stream$" -and $method -eq "POST") {
                $id = [regex]::Match($path, "^/api/cameras/([^/]+)/stream$").Groups[1].Value
                $camera = @(Read-Cameras) | Where-Object { $_.id -eq $id } | Select-Object -First 1
                if ($null -eq $camera) {
                    Send-Json $stream @{ error = "Camera not found." } 404
                    continue
                }
                try {
                    $body = Read-Body $request
                    Send-Json $stream (Start-CameraStream $camera $videoPort -Force:([bool]$body.force))
                }
                catch {
                    Send-Json $stream @{ error = $_.Exception.Message } 400
                }
                continue
            }

            if ($path -match "^/api/cameras/([^/]+)/recording$" -and $method -eq "POST") {
                $id = [regex]::Match($path, "^/api/cameras/([^/]+)/recording$").Groups[1].Value
                $camera = @(Read-Cameras) | Where-Object { $_.id -eq $id } | Select-Object -First 1
                if ($null -eq $camera) {
                    Send-Json $stream @{ error = "Camera not found." } 404
                    continue
                }
                $body = Read-Body $request
                try {
                    if ([bool]$body.active) {
                        Send-Json $stream (Start-CameraRecording $camera $videoPort)
                    }
                    else {
                        Stop-CameraRecording $id
                        Send-Json $stream @{ active = $false; cameraId = $id }
                    }
                }
                catch {
                    Send-Json $stream @{ error = $_.Exception.Message } 400
                }
                continue
            }

            if ($path -eq "/api/recordings" -and $method -eq "GET") {
                $activeIds = @(Get-RecordingStatus)
                Send-Json $stream @{
                    activeIds = $activeIds
                    root = Get-RecordingRoot
                    files = @(Get-ArchiveItems)
                }
                continue
            }

            if ($path -eq "/api/recordings/all" -and $method -eq "POST") {
                $body = Read-Body $request
                $active = [bool]$body.active
                $results = @()
                foreach ($camera in @(Read-Cameras)) {
                    try {
                        if ($active) {
                            $results += Start-CameraRecording $camera $videoPort
                        }
                        else {
                            Stop-CameraRecording ([string]$camera.id)
                            $results += [ordered]@{ cameraId = [string]$camera.id; active = $false }
                        }
                    }
                    catch {
                        $results += [ordered]@{
                            cameraId = [string]$camera.id
                            active = $false
                            error = $_.Exception.Message
                        }
                    }
                }
                Send-Json $stream @{ results = $results; activeIds = @(Get-RecordingStatus) }
                continue
            }

            if ($path -match "^/api/cameras/([^/]+)$") {
                $id = [regex]::Match($path, "^/api/cameras/([^/]+)$").Groups[1].Value
                $cameras = [Collections.ArrayList]::new()
                foreach ($savedCamera in @(Read-Cameras)) { [void]$cameras.Add($savedCamera) }
                $index = -1
                for ($i = 0; $i -lt $cameras.Count; $i++) {
                    if ($cameras[$i].id -eq $id) { $index = $i; break }
                }

                if ($index -lt 0) {
                    Send-Json $stream @{ error = "Camera not found." } 404
                    continue
                }

                if ($method -eq "DELETE") {
                    Stop-CameraRecording $id
                    Stop-CameraStream $id
                    Remove-CameraStreamFiles $id
                    $cameras.RemoveAt($index)
                    Save-Cameras $cameras
                    Send-Json $stream @{ ok = $true }
                    continue
                }

                if ($method -eq "PATCH") {
                    Stop-CameraRecording $id
                    Stop-CameraStream $id
                    Remove-CameraStreamFiles $id
                    $body = Read-Body $request
                    foreach ($key in @("name", "location", "protocol", "url", "username", "password", "webPort", "qualityPreset", "streamFps", "streamBitrateKbps", "enabled", "recording")) {
                        if ($null -ne $body.$key) {
                            Set-ObjectProperty $cameras[$index] $key $body.$key
                        }
                    }
                    Save-Cameras $cameras
                    Send-Json $stream $cameras[$index]
                    continue
                }
            }

            if ($path -eq "/api/network" -and $method -eq "GET") {
                Send-Json $stream @{ subnets = @(Get-LocalNetworks) }
                continue
            }

            if ($path -eq "/api/scan" -and $method -eq "POST") {
                $body = Read-Body $request
                try {
                    $devices = Find-Cameras ([string]$body.subnet) ([int]$body.start) ([int]$body.end)
                    Send-Json $stream @{ devices = @($devices); scanned = ([int]$body.end - [int]$body.start + 1) }
                }
                catch {
                    Send-Json $stream @{ error = $_.Exception.Message } 400
                }
                continue
            }

            if ($path -eq "/api/settings" -and $method -eq "GET") {
                Send-Json $stream (Get-Content -Raw $settingsFile | ConvertFrom-Json)
                continue
            }

            if ($path -eq "/api/storage/drives" -and $method -eq "GET") {
                $drives = @()
                foreach ($drive in [IO.DriveInfo]::GetDrives()) {
                    if (-not $drive.IsReady -or $drive.DriveType -notin @(
                        [IO.DriveType]::Fixed,
                        [IO.DriveType]::Removable
                    )) { continue }
                    $drives += [ordered]@{
                        name = $drive.Name
                        label = $drive.VolumeLabel
                        freeBytes = [int64]$drive.AvailableFreeSpace
                        suggestedPath = Join-Path $drive.RootDirectory.FullName "CameraRecords"
                    }
                }
                Send-Json $stream @{ drives = $drives }
                continue
            }

            if ($path -eq "/api/settings" -and $method -eq "PUT") {
                $body = Read-Body $request
                $previousSettings = Get-Content -Raw -Path $settingsFile
                $settings = [ordered]@{
                    recordingPath = [string]$body.recordingPath
                    maxStorageGb = [int]$body.maxStorageGb
                    retentionDays = [int]$body.retentionDays
                    segmentMinutes = [int]$body.segmentMinutes
                    serverPort = [Math]::Max(1024, [Math]::Min(65534, [int]$body.serverPort))
                }
                try {
                    $settings | ConvertTo-Json | Set-Content -Path $settingsFile -Encoding UTF8
                    $effectivePath = Get-RecordingRoot
                    $probeFile = Join-Path $effectivePath ".camera-hub-write-test"
                    Set-Content -Path $probeFile -Value "ok" -Encoding ASCII
                    Remove-Item -LiteralPath $probeFile -Force
                    $settings["effectivePath"] = $effectivePath
                    $settings["currentPort"] = $Port
                    $settings["restartRequired"] = [int]$settings.serverPort -ne $Port
                    Send-Json $stream $settings
                }
                catch {
                    Set-Content -Path $settingsFile -Value $previousSettings -Encoding UTF8
                    Send-Json $stream @{ error = "Could not use the recording folder: $($_.Exception.Message)" } 400
                }
                continue
            }

            if ($path -eq "/api/health") {
                Send-Json $stream @{
                    ok = $true
                    version = "0.3.1"
                    ffmpegAvailable = $null -ne (Get-FFmpegPath)
                }
                continue
            }

            Send-File $stream $request.Path $request.Headers
        }
        catch {
            $isInvalidRequest = $_.Exception.Message -eq "Invalid HTTP request."
            if (-not $isInvalidRequest) {
                Write-Log "Request error: $($_.Exception.Message)" "ERROR"
            }
            if (-not $isInvalidRequest -and $null -ne $stream -and $stream.CanWrite) {
                try {
                    Send-Json $stream @{ error = $_.Exception.Message } 500 | Out-Null
                }
                catch {
                    Write-Log "Error response could not be sent because the client disconnected." "WARN"
                }
            }
        }
        finally {
            if ($null -ne $stream) { $stream.Dispose() }
            if ($null -ne $client) { $client.Close() }
        }
    }
}
finally {
    foreach ($id in @($script:recordingProcesses.Keys)) {
        Stop-CameraRecording $id -SkipStateUpdate
    }
    foreach ($id in @($script:streamProcesses.Keys)) {
        Stop-CameraStream $id
    }
    Write-Log "Server stopped." "WARN"
    if ($null -ne $videoServer) { $videoServer.Stop() }
    $listener.Stop()
    if (Test-Path $pidFile) {
        $savedPid = Get-Content -Raw -Path $pidFile -ErrorAction SilentlyContinue
        if (([string]$savedPid).Trim() -eq [string]$PID) {
            Remove-Item -Force -Path $pidFile -ErrorAction SilentlyContinue
        }
    }
}
