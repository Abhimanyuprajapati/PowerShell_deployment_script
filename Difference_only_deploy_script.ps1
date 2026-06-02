param(
    [ValidateSet("FTP", "FTPS")]
    [string]$Protocol = "FTPS",

    [string]$Server = "waws-prod-bn1-065.ftp.azurewebsites.windows.net",
    [int]$Port = 21,
    [string]$Username = 'ai-solutions-lab-generator\$ai-solutions-lab-generator',
    [string]$Password = 'TrdQgc8DvrxLeKyfjmp5wDkdgoPxPpjnQ1EmvHpqoEvBpKqvwF3BWMCacTQC',
    [string]$RemotePath = "/site/wwwroot/wwwroot",
    [string]$LocalPath = "dist",

    [switch]$SkipBuild,
    [switch]$TrustAnyCertificate
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

function Resolve-ConfigValue {
    param(
        [string]$Value,
        [string]$EnvironmentVariableName
    )

    if (-not [string]::IsNullOrWhiteSpace($Value)) {
        return $Value
    }

    $fromEnv = [Environment]::GetEnvironmentVariable($EnvironmentVariableName, "Process")
    if ([string]::IsNullOrWhiteSpace($fromEnv)) {
        $fromEnv = [Environment]::GetEnvironmentVariable($EnvironmentVariableName, "User")
    }
    if ([string]::IsNullOrWhiteSpace($fromEnv)) {
        $fromEnv = [Environment]::GetEnvironmentVariable($EnvironmentVariableName, "Machine")
    }
    return $fromEnv
}

$Server = Resolve-ConfigValue -Value $Server -EnvironmentVariableName "DEPLOY_FTP_SERVER"
$Username = Resolve-ConfigValue -Value $Username -EnvironmentVariableName "DEPLOY_FTP_USERNAME"
$Password = Resolve-ConfigValue -Value $Password -EnvironmentVariableName "DEPLOY_FTP_PASSWORD"

if ([string]::IsNullOrWhiteSpace($Server)) {
    throw "FTP server is required. Pass -Server or set DEPLOY_FTP_SERVER."
}
if ([string]::IsNullOrWhiteSpace($Username)) {
    throw "FTP username is required. Pass -Username or set DEPLOY_FTP_USERNAME."
}
if ([string]::IsNullOrWhiteSpace($Password)) {
    throw "FTP password is required. Pass -Password or set DEPLOY_FTP_PASSWORD."
}


$enableSsl = $Protocol -eq "FTPS"

if ($TrustAnyCertificate) {
    [System.Net.ServicePointManager]::ServerCertificateValidationCallback = { $true }
}

function Normalize-RemotePath {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) {
        return "/"
    }

    $normalized = $Path.Replace("\", "/").Trim()
    if (-not $normalized.StartsWith("/")) {
        $normalized = "/" + $normalized
    }
    return $normalized.TrimEnd("/")
}

function New-FtpRequest {
    param(
        [string]$Path,
        [string]$Method
    )

    $cleanPath = $Path.Replace("\", "/")
    if (-not $cleanPath.StartsWith("/")) {
        $cleanPath = "/" + $cleanPath
    }

    $uri = [Uri]::new(("ftp://{0}:{1}{2}" -f $Server, $Port, $cleanPath))
    $request = [System.Net.FtpWebRequest]::Create($uri)
    $request.Method = $Method
    $request.Credentials = [System.Net.NetworkCredential]::new($Username, $Password)
    $request.UseBinary = $true
    $request.KeepAlive = $false
    $request.UsePassive = $true
    $request.EnableSsl = $enableSsl
    return $request
}

function Ensure-RemoteDirectory {
    param([string]$Path)

    $normalized = Normalize-RemotePath $Path
    if ($normalized -eq "") { return }
    if ($normalized -eq "/") { return }

    $segments = $normalized.TrimStart("/").Split("/", [System.StringSplitOptions]::RemoveEmptyEntries)
    $current = ""

    foreach ($segment in $segments) {
        $current = $current + "/" + $segment
        try {
            $request = New-FtpRequest -Path $current -Method ([System.Net.WebRequestMethods+Ftp]::MakeDirectory)
            $response = $request.GetResponse()
            $response.Close()
            Write-Host "Created remote folder: $current"
        }
        catch [System.Net.WebException] {
            $statusCode = $null
            if ($_.Exception.Response) {
                $statusCode = [int]([System.Net.FtpWebResponse]$_.Exception.Response).StatusCode
                $_.Exception.Response.Close()
            }

            # 550 (ActionNotTakenFileUnavailable) usually means folder already exists.
            if ($statusCode -ne 550) {
                throw
            }
        }
    }
}

function Upload-File {
    param(
        [string]$LocalFile,
        [string]$RemoteFile
    )

    $request = New-FtpRequest -Path $RemoteFile -Method ([System.Net.WebRequestMethods+Ftp]::UploadFile)
    $request.ContentLength = (Get-Item $LocalFile).Length

    $fileBytes = [System.IO.File]::ReadAllBytes($LocalFile)
    $requestStream = $request.GetRequestStream()
    try {
        $requestStream.Write($fileBytes, 0, $fileBytes.Length)
    }
    finally {
        $requestStream.Close()
    }

    $response = [System.Net.FtpWebResponse]$request.GetResponse()
    $response.Close()
}

function Get-RemoteFileInfo {
    param([string]$RemoteFile)

    $sizeRequest = New-FtpRequest -Path $RemoteFile -Method ([System.Net.WebRequestMethods+Ftp]::GetFileSize)
    try {
        $sizeResponse = [System.Net.FtpWebResponse]$sizeRequest.GetResponse()
        try {
            $remoteSize = [long]$sizeResponse.ContentLength
        }
        finally {
            $sizeResponse.Close()
        }
    }
    catch [System.Net.WebException] {
        $statusCode = $null
        if ($_.Exception.Response) {
            $statusCode = [int]([System.Net.FtpWebResponse]$_.Exception.Response).StatusCode
            $_.Exception.Response.Close()
        }

        # 550 usually means file does not exist.
        if ($statusCode -eq 550) {
            return [PSCustomObject]@{
                Exists = $false
                Size = $null
                LastModifiedUtc = $null
            }
        }
        throw
    }

    $remoteTimestamp = $null
    $timestampRequest = New-FtpRequest -Path $RemoteFile -Method ([System.Net.WebRequestMethods+Ftp]::GetDateTimestamp)
    try {
        $timestampResponse = [System.Net.FtpWebResponse]$timestampRequest.GetResponse()
        try {
            $remoteTimestamp = $timestampResponse.LastModified.ToUniversalTime()
        }
        finally {
            $timestampResponse.Close()
        }
    }
    catch [System.Net.WebException] {
        if ($_.Exception.Response) {
            $_.Exception.Response.Close()
        }
        # Some FTP servers may not support timestamp queries for all files.
        $remoteTimestamp = $null
    }

    return [PSCustomObject]@{
        Exists = $true
        Size = $remoteSize
        LastModifiedUtc = $remoteTimestamp
    }
}

function Should-UploadFile {
    param(
        [System.IO.FileInfo]$LocalFileInfo,
        [string]$RemoteFile
    )

    $remoteInfo = Get-RemoteFileInfo -RemoteFile $RemoteFile
    if (-not $remoteInfo.Exists) {
        return [PSCustomObject]@{
            Upload = $true
            Reason = "new file"
        }
    }

    if ([long]$LocalFileInfo.Length -ne [long]$remoteInfo.Size) {
        return [PSCustomObject]@{
            Upload = $true
            Reason = "size changed"
        }
    }

    if ($null -ne $remoteInfo.LastModifiedUtc) {
        # FTP timestamps often have second-level precision. Small tolerance avoids false positives.
        $timeToleranceSeconds = 2
        $localLastWriteUtc = $LocalFileInfo.LastWriteTimeUtc
        if ($localLastWriteUtc -gt $remoteInfo.LastModifiedUtc.AddSeconds($timeToleranceSeconds)) {
            return [PSCustomObject]@{
                Upload = $true
                Reason = "local file is newer"
            }
        }
    }

    return [PSCustomObject]@{
        Upload = $false
        Reason = "unchanged"
    }
}

if (-not $SkipBuild) {
    Write-Host "Building frontend..."
    $nativeErrPrefAvailable = $null -ne (Get-Variable -Name PSNativeCommandUseErrorActionPreference -ErrorAction SilentlyContinue)
    if ($nativeErrPrefAvailable) {
        $previousNativeErrPref = $PSNativeCommandUseErrorActionPreference
        $PSNativeCommandUseErrorActionPreference = $false
    }

    try {
        npm run build
        $buildExitCode = $LASTEXITCODE
    }
    finally {
        if ($nativeErrPrefAvailable) {
            $PSNativeCommandUseErrorActionPreference = $previousNativeErrPref
        }
    }

    if ($buildExitCode -ne 0) {
        throw "Build failed with exit code $buildExitCode. Deployment stopped."
    }
}

if (-not (Test-Path -LiteralPath $LocalPath -PathType Container)) {
    throw "Local build folder not found: $LocalPath"
}
$LocalPath = (Resolve-Path -LiteralPath $LocalPath).ProviderPath

$remoteRoot = Normalize-RemotePath $RemotePath
Write-Host "Using protocol: $Protocol"
Write-Host "Deploy source: $LocalPath"
Write-Host "Deploy target: ftp://$Server`:$Port$remoteRoot"

Ensure-RemoteDirectory -Path $remoteRoot

$knownRemoteDirs = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
$knownRemoteDirs.Add($remoteRoot) | Out-Null

$localRootWithSlash = $LocalPath.TrimEnd("\", "/") + "\"
$files = Get-ChildItem -LiteralPath $LocalPath -File -Recurse
$uploadedCount = 0
$skippedCount = 0

foreach ($file in $files) {
    $relative = $file.FullName.Substring($localRootWithSlash.Length).Replace("\", "/")
    $remoteFile = "$remoteRoot/$relative"
    $remoteFile = $remoteFile -replace "/+", "/"

    $remoteDir = [System.IO.Path]::GetDirectoryName($remoteFile).Replace("\", "/")
    if ([string]::IsNullOrWhiteSpace($remoteDir)) {
        $remoteDir = $remoteRoot
    }

    if (-not $knownRemoteDirs.Contains($remoteDir)) {
        Ensure-RemoteDirectory -Path $remoteDir
        $knownRemoteDirs.Add($remoteDir) | Out-Null
    }

    $decision = Should-UploadFile -LocalFileInfo $file -RemoteFile $remoteFile
    if ($decision.Upload) {
        Write-Host "Uploading ($($decision.Reason)): $relative"
        Upload-File -LocalFile $file.FullName -RemoteFile $remoteFile
        $uploadedCount++
    }
    else {
        Write-Host "Skipping (unchanged): $relative"
        $skippedCount++
    }
}

Write-Host "Uploaded files: $uploadedCount"
Write-Host "Skipped files: $skippedCount"
Write-Host "Deployment completed successfully."
