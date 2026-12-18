<#
.SYNOPSIS
    Starts a lightweight local web server for the VMware New Server Builder UI.

.DESCRIPTION
    Serves the static web interface from ./web, exposes ./config/vmware-config.json,
    and provides POST /api/queue so the browser UI can drop generated CSV files
    directly into ./queue for the Scheduled Task to process.

.PARAMETER Port
    TCP port to listen on. Defaults to 8085.

.PARAMETER BindAddress
    Hostname/IP to bind to. Defaults to 'localhost'.

.PARAMETER OpenBrowser
    Automatically launches the default web browser to the builder UI.

.EXAMPLE
    PS C:\> .\Start-ServerBuilderWeb.ps1 -Port 8085 -OpenBrowser
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $false)]
    [ValidateRange(1024, 65535)]
    [int]$Port = 8085,

    [Parameter(Mandatory = $false)]
    [ValidateNotNullOrEmpty()]
    [string]$BindAddress = 'localhost',

    [Parameter(Mandatory = $false)]
    [string]$QueueDirectory,

    [Parameter(Mandatory = $false)]
    [switch]$OpenBrowser
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$webRoot = Join-Path $PSScriptRoot 'web'
$configFile = Join-Path $PSScriptRoot 'config\vmware-config.json'

if (-not (Test-Path -Path $webRoot)) { throw "Web root not found: $webRoot" }
if (-not (Test-Path -Path $configFile)) { throw "Config file not found: $configFile" }

$configData = Get-Content -Path $configFile -Raw -Encoding UTF8 | ConvertFrom-Json
if ([string]::IsNullOrWhiteSpace($QueueDirectory)) {
    $configuredQueue = if ($configData.paths -and $configData.paths.queueDirectory) { $configData.paths.queueDirectory } else { './queue' }
    if ([System.IO.Path]::IsPathRooted($configuredQueue)) {
        $QueueDirectory = $configuredQueue
    } else {
        $QueueDirectory = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot $configuredQueue))
    }
}
$queueDir = $QueueDirectory
if (-not (Test-Path -Path $queueDir)) { $null = New-Item -Path $queueDir -ItemType Directory -Force }

$mimeTypes = @{
    '.html' = 'text/html; charset=utf-8'
    '.css'  = 'text/css; charset=utf-8'
    '.js'   = 'application/javascript; charset=utf-8'
    '.json' = 'application/json; charset=utf-8'
    '.csv'  = 'text/csv; charset=utf-8'
}

function Send-HttpResponse {
    param(
        [Parameter(Mandatory = $true)]
        $Response,
        [Parameter(Mandatory = $true)]
        [int]$StatusCode,
        [Parameter(Mandatory = $true)]
        [string]$ContentType,
        [Parameter(Mandatory = $true)]
        [byte[]]$BodyBytes
    )
    $Response.StatusCode = $StatusCode
    $Response.ContentType = $ContentType
    $Response.ContentLength64 = $BodyBytes.Length
    $Response.OutputStream.Write($BodyBytes, 0, $BodyBytes.Length)
    $Response.OutputStream.Close()
}

$prefix = "http://${BindAddress}:${Port}/"
$listener = [System.Net.HttpListener]::new()
$listener.Prefixes.Add($prefix)
$listener.Start()

Write-Output "VMware Server Builder Web UI running at $prefix"
Write-Output "Press Ctrl+C to stop."

if ($OpenBrowser) {
    Start-Process $prefix
}

try {
    while ($listener.IsListening) {
        $context = $listener.GetContext()
        $request = $context.Request
        $response = $context.Response
        $path = $request.Url.AbsolutePath

        try {
            if ($request.HttpMethod -eq 'GET' -and $path -eq '/api/health') {
                $bytes = [System.Text.Encoding]::UTF8.GetBytes('{"status":"ok"}')
                Send-HttpResponse -Response $response -StatusCode 200 -ContentType 'application/json; charset=utf-8' -BodyBytes $bytes
                continue
            }

            if ($request.HttpMethod -eq 'POST' -and $path -eq '/api/queue') {
                $reader = [System.IO.StreamReader]::new($request.InputStream, [System.Text.Encoding]::UTF8)
                $body = $reader.ReadToEnd()
                $payload = $body | ConvertFrom-Json

                if ([string]::IsNullOrWhiteSpace($payload.csv)) {
                    $errBytes = [System.Text.Encoding]::UTF8.GetBytes('{"error":"CSV payload is empty."}')
                    Send-HttpResponse -Response $response -StatusCode 400 -ContentType 'application/json; charset=utf-8' -BodyBytes $errBytes
                    continue
                }

                $rawName = if ($payload.filename) { [System.IO.Path]::GetFileName($payload.filename) } else { "vm-build-$(Get-Date -Format 'yyyyMMdd-HHmmss')" }
                $safeName = ($rawName -replace '[^a-zA-Z0-9._-]', '_')
                $baseName = [System.IO.Path]::GetFileNameWithoutExtension($safeName)
                $uniqueSuffix = [guid]::NewGuid().ToString('N').Substring(0, 8)
                $finalName = if ($baseName -match '-[0-9a-f]{8}$') { "$baseName.csv" } else { "$baseName-$uniqueSuffix.csv" }
                $targetPath = Join-Path $queueDir $finalName
                while (Test-Path -Path $targetPath) {
                    $uniqueSuffix = [guid]::NewGuid().ToString('N').Substring(0, 8)
                    $finalName = "$baseName-$uniqueSuffix.csv"
                    $targetPath = Join-Path $queueDir $finalName
                }

                # Write atomically via .tmp file so the Scheduled Task never reads a partial CSV
                $tempPath = "$targetPath.tmp"
                [System.IO.File]::WriteAllText($tempPath, $payload.csv, [System.Text.UTF8Encoding]::new($false))
                Move-Item -Path $tempPath -Destination $targetPath -Force

                $okJson = (@{ status = 'queued'; filename = $finalName; path = $targetPath } | ConvertTo-Json -Compress)
                $okBytes = [System.Text.Encoding]::UTF8.GetBytes($okJson)
                Send-HttpResponse -Response $response -StatusCode 200 -ContentType 'application/json; charset=utf-8' -BodyBytes $okBytes
                Write-Output "[$(Get-Date -Format 'HH:mm:ss')] Queued CSV: $targetPath"
                continue
            }

            if ($request.HttpMethod -eq 'GET' -and $path -eq '/config/vmware-config.json') {
                $bytes = [System.IO.File]::ReadAllBytes($configFile)
                Send-HttpResponse -Response $response -StatusCode 200 -ContentType 'application/json; charset=utf-8' -BodyBytes $bytes
                continue
            }

            # Static files from ./web
            $relativePath = if ($path -eq '/') { 'index.html' } else { $path.TrimStart('/') -replace '/', '\' }
            $fullPath = [System.IO.Path]::GetFullPath((Join-Path $webRoot $relativePath))
            $fullWebRoot = [System.IO.Path]::GetFullPath($webRoot)

            if (-not $fullPath.StartsWith($fullWebRoot, [System.StringComparison]::OrdinalIgnoreCase) -or -not (Test-Path -Path $fullPath -PathType Leaf)) {
                $notFound = [System.Text.Encoding]::UTF8.GetBytes('Not Found')
                Send-HttpResponse -Response $response -StatusCode 404 -ContentType 'text/plain; charset=utf-8' -BodyBytes $notFound
                continue
            }

            $ext = [System.IO.Path]::GetExtension($fullPath).ToLowerInvariant()
            $contentType = if ($mimeTypes.ContainsKey($ext)) { $mimeTypes[$ext] } else { 'application/octet-stream' }
            $fileBytes = [System.IO.File]::ReadAllBytes($fullPath)
            Send-HttpResponse -Response $response -StatusCode 200 -ContentType $contentType -BodyBytes $fileBytes
        }
        catch {
            $errMsg = (@{ error = $_.Exception.Message } | ConvertTo-Json -Compress)
            $errBytes = [System.Text.Encoding]::UTF8.GetBytes($errMsg)
            Send-HttpResponse -Response $response -StatusCode 500 -ContentType 'application/json; charset=utf-8' -BodyBytes $errBytes
        }
    }
}
finally {
    $listener.Stop()
    $listener.Close()
}
