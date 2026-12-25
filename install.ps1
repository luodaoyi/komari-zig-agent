# Windows PowerShell installation script for Komari Agent.

$ErrorActionPreference = "Stop"

function Log-Info { param([string]$Message) Write-Host $Message -ForegroundColor Cyan }
function Log-Success { param([string]$Message) Write-Host $Message -ForegroundColor Green }
function Log-Warning { param([string]$Message) Write-Host "[WARNING] $Message" -ForegroundColor Yellow }
function Log-Error { param([string]$Message) Write-Host "[ERROR] $Message" -ForegroundColor Red }
function Log-Step { param([string]$Message) Write-Host $Message -ForegroundColor Magenta }
function Log-Config { param([string]$Message) Write-Host "- $Message" -ForegroundColor White }

function Test-Administrator {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = [Security.Principal.WindowsPrincipal] $identity
    return $principal.IsInRole([Security.Principal.WindowsBuiltinRole]::Administrator)
}

function Resolve-TargetArch {
    param(
        [AllowNull()][AllowEmptyString()][string]$ProcessArch = $Env:PROCESSOR_ARCHITECTURE,
        [AllowNull()][AllowEmptyString()][string]$Wow64Arch = $Env:PROCESSOR_ARCHITEW6432
    )
    $RawArch = if ([string]::IsNullOrWhiteSpace($Wow64Arch)) { $ProcessArch } else { $Wow64Arch }
    switch ($RawArch) {
        "AMD64" { return "amd64" }
        "ARM64" { return "arm64" }
        "X86" { return "386" }
        default { throw "Unsupported architecture: $RawArch" }
    }
}

function Read-PathValue {
    param([string]$Value, [switch]$AllowUnquoting)
    $Value = $Value.Replace([string][char]0, "").Trim()
    if ($AllowUnquoting -and $Value.Length -ge 2 -and $Value.StartsWith('"') -and $Value.EndsWith('"')) {
        $Value = $Value.Substring(1, $Value.Length - 2).Trim()
    }
    if (!$Value -or $Value -match '["*<>?|]' -or $Value.IndexOfAny([IO.Path]::GetInvalidPathChars()) -ge 0 -or
        ($Value.Contains(':') -and $Value -notmatch '^[A-Za-z]:[\\/][^:]*$')) {
        throw "Invalid Windows path"
    }
    return $Value
}

function Normalize-WindowsFullPath {
    param([AllowNull()][AllowEmptyString()][string]$RawPath, [switch]$AllowUnquoting)
    $Value = Read-PathValue $RawPath -AllowUnquoting:$AllowUnquoting
    if ($Value -notmatch '^([A-Za-z]:[\\/]|\\\\[^\\/]+[\\/][^\\/]+)') {
        throw "Expected an absolute Windows path"
    }
    $Full = [IO.Path]::GetFullPath($Value)
    $Root = [IO.Path]::GetPathRoot($Full)
    if ($Full.Length -gt $Root.Length) { return $Full.TrimEnd('\', '/') }
    return $Full
}

function Resolve-DefaultInstallDir {
    param(
        [Parameter(Mandatory=$true)][string]$Arch,
        [AllowNull()][AllowEmptyString()][string]$ProgramW6432 = $Env:ProgramW6432,
        [AllowNull()][AllowEmptyString()][string]$ProgramFiles = $Env:ProgramFiles
    )
    $Bases = @($ProgramFiles)
    if ($Arch -in 'amd64','arm64') { $Bases = @($ProgramW6432, $ProgramFiles) }
    foreach ($Base in $Bases) {
        try {
            $BaseDir = Normalize-WindowsFullPath $Base
            if (Test-Path -LiteralPath $BaseDir -PathType Container) { return Join-Path $BaseDir "Komari" }
        } catch { continue }
    }
    throw "No valid Program Files directory found. Specify --install-dir."
}

function Get-ExistingServiceState {
    param([Parameter(Mandatory=$true)][string]$ServiceName)
    $Service = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue
    if (!$Service) { return @{Exists=$false; Status=$null; Application=$null} }

    $Key = "HKLM:\SYSTEM\CurrentControlSet\Services\$ServiceName"
    $Image = (Get-ItemProperty -LiteralPath $Key -Name ImagePath -ErrorAction SilentlyContinue).ImagePath
    $Candidates = @()
    $Command = Get-Command nssm -CommandType Application -ErrorAction SilentlyContinue
    if ($Command) { $Candidates += $Command.Source }
    $IsNssm = $false
    if ($Image -match '^\s*(?:"([^"]+)"|(.+?\.exe))(?:\s|$)') {
        $Exe = [Environment]::ExpandEnvironmentVariables($Matches[1] + $Matches[2])
        $IsNssm = [IO.Path]::GetFileName($Exe) -ieq "nssm.exe"
        if ($IsNssm -and $Exe -notin $Candidates -and (Test-Path -LiteralPath $Exe -PathType Leaf)) {
            $Candidates += $Exe
        }
    }
    $Application = $null
    foreach ($Candidate in $Candidates) {
        try {
            $Lines = & $Candidate get $ServiceName Application 2>$null
            if ($LASTEXITCODE -eq 0) {
                $Application = ($Lines -join "").Replace([string][char]0, "").Trim()
                if ($Application) { break }
            }
        } catch { continue }
    }
    if (!$Application -and $IsNssm) {
        $Application = (Get-ItemProperty -LiteralPath "$Key\Parameters" -Name Application -ErrorAction SilentlyContinue).Application
    }
    return @{Exists=$true; Status=$Service.Status; Application=$Application}
}

function Resolve-ServiceApplicationDir {
    param($ServiceName, $Application, [bool]$RequireExistingDir=$true)
    try {
        $Path = Normalize-WindowsFullPath $Application -AllowUnquoting
        if ([IO.Path]::GetFileName($Path) -ine "komari-agent.exe") { throw "Unexpected executable" }
        $Dir = [IO.Path]::GetDirectoryName($Path)
        if (!$Dir) { throw "Missing parent" }
    } catch { throw "Cannot confirm Komari identity for service '$ServiceName'." }
    if ($RequireExistingDir -and !(Test-Path -LiteralPath $Dir -PathType Container)) {
        throw "Service directory is missing. Specify --install-dir."
    }
    return $Dir
}

function Resolve-ExplicitInstallDir {
    param($RawInstallDir)
    $Value = Read-PathValue $RawInstallDir -AllowUnquoting
    if (![IO.Path]::IsPathRooted($Value)) { $Value = [IO.Path]::Combine((Get-Location).Path, $Value) }
    return Normalize-WindowsFullPath $Value
}

function Resolve-InstallDir {
    param(
        $Arch, $ServiceName, [bool]$HasExplicitInstallDir, $ExplicitInstallDir,
        [scriptblock]$ServiceStateQuery = { param($Name) Get-ExistingServiceState $Name },
        $ProgramW6432 = $Env:ProgramW6432, $ProgramFiles = $Env:ProgramFiles
    )
    if (!$ServiceName -or $ServiceName -match '[\\/*?\[\]]') { throw "Invalid service name" }
    if ($HasExplicitInstallDir) { $Explicit = Resolve-ExplicitInstallDir $ExplicitInstallDir }
    $State = & $ServiceStateQuery $ServiceName
    if ($State.Exists) {
        $OldDir = Resolve-ServiceApplicationDir $ServiceName $State.Application (!$HasExplicitInstallDir)
        if (!$HasExplicitInstallDir) { return $OldDir }
    }
    if ($HasExplicitInstallDir) { return $Explicit }
    return Resolve-DefaultInstallDir $Arch $ProgramW6432 $ProgramFiles
}

function Ensure-WritableDirectory {
    param($DirectoryPath)
    if (Test-Path -LiteralPath $DirectoryPath -PathType Leaf) { throw "Install directory is a file" }
    [IO.Directory]::CreateDirectory($DirectoryPath) | Out-Null
    $Probe = Join-Path $DirectoryPath ([IO.Path]::GetRandomFileName())
    $Stream = [IO.File]::Open($Probe, 'CreateNew', 'Write')
    try { $Stream.Dispose() } finally { [IO.File]::Delete($Probe) }
}

function Join-ProxyUrl {
    param([string]$Proxy, [string]$Url)
    return "$($Proxy.TrimEnd('/'))/$Url"
}

function Download-File {
    param([string]$Url, [string]$OutFile)
    for ($Attempt = 1; $Attempt -le 3; $Attempt++) {
        try {
            Invoke-WebRequest -Uri $Url -OutFile $OutFile -UseBasicParsing
            return
        } catch {
            Remove-Item -LiteralPath $OutFile -Force -ErrorAction SilentlyContinue
            Log-Warning "Download failed, retry $Attempt/3: $Url"
            if ($Attempt -eq 3) { throw }
            Start-Sleep -Seconds 2
        }
    }
}

function Test-Url {
    param([string]$Url)
    try {
        $Started = Get-Date
        Invoke-WebRequest -Uri $Url -Method Head -UseBasicParsing -TimeoutSec 12 | Out-Null
        return ((Get-Date) - $Started).TotalSeconds
    } catch {
        return $null
    }
}

function Select-FastestProxy {
    param([string]$Url)
    $BestProxy = ""
    $BestTime = [double]::MaxValue
    foreach ($Proxy in $GitHubProxyList) {
        $Candidate = Join-ProxyUrl $Proxy $Url
        $Elapsed = Test-Url $Candidate
        if ($null -eq $Elapsed) { continue }
        Log-Info ("Proxy probe: {0} {1:N3}s" -f $Proxy, $Elapsed)
        if ($Elapsed -lt $BestTime) {
            $BestTime = $Elapsed
            $BestProxy = $Proxy
        }
    }
    return $BestProxy
}

function Get-ExpectedSha256 {
    param([string]$SumsPath, [string]$Name)
    foreach ($Line in Get-Content -LiteralPath $SumsPath) {
        $Parts = $Line.Trim() -split "\s+"
        if ($Parts.Count -lt 2) { continue }
        $FileName = $Parts[1].TrimStart("*")
        if ($FileName -eq $Name) { return $Parts[0].ToLowerInvariant() }
    }
    return ""
}

function Verify-Sha256 {
    param([string]$FilePath, [string]$SumsPath, [string]$Name)
    $Expected = Get-ExpectedSha256 $SumsPath $Name
    if (-not $Expected) { throw "SHA256SUMS does not contain $Name" }
    $Actual = (Get-FileHash -Algorithm SHA256 -LiteralPath $FilePath).Hash.ToLowerInvariant()
    if ($Actual -ne $Expected) { throw "SHA256 mismatch for $Name" }
}

function Test-AgentBinary {
    param([string]$Path)
    $Proc = Start-Process -FilePath $Path -ArgumentList "--show-warning" -Wait -NoNewWindow -PassThru
    if ($Proc.ExitCode -ne 0) { throw "Downloaded agent failed binary preflight" }
}

function Try-DownloadAgent {
    param([string]$BinaryUrl, [string]$SumsUrl, [string]$SumsFallbackUrl)
    $TempBinary = Join-Path $Env:TEMP "$Asset.$PID.exe"
    $TempSums = Join-Path $Env:TEMP "SHA256SUMS.$PID.tmp"
    Remove-Item -LiteralPath $TempBinary, $TempSums -Force -ErrorAction SilentlyContinue
    try {
        Log-Info "Downloading: $BinaryUrl"
        Download-File $BinaryUrl $TempBinary
        try {
            Download-File $SumsUrl $TempSums
        } catch {
            if (-not $SumsFallbackUrl) { throw }
            Download-File $SumsFallbackUrl $TempSums
        }
        Verify-Sha256 $TempBinary $TempSums $Asset
        Test-AgentBinary $TempBinary
        return $TempBinary
    } catch {
        Log-Warning $_.Exception.Message
        Remove-Item -LiteralPath $TempBinary -Force -ErrorAction SilentlyContinue
        return $null
    } finally {
        Remove-Item -LiteralPath $TempSums -Force -ErrorAction SilentlyContinue
    }
}

function Download-AgentWithFallback {
    if ($GitHubProxy) {
        $Staged = Try-DownloadAgent (Join-ProxyUrl $GitHubProxy $DownloadUrl) $ChecksumsUrl (Join-ProxyUrl $GitHubProxy $ChecksumsUrl)
        if ($Staged) { return $Staged }
        throw "Failed to download release asset via explicit GitHub proxy"
    }

    $Staged = Try-DownloadAgent $DownloadUrl $ChecksumsUrl ""
    if ($Staged) { return $Staged }
    Log-Warning "Direct GitHub download failed, probing GitHub proxy mirrors"

    $FastestProxy = Select-FastestProxy $DownloadUrl
    if ($FastestProxy) {
        $Staged = Try-DownloadAgent (Join-ProxyUrl $FastestProxy $DownloadUrl) $ChecksumsUrl (Join-ProxyUrl $FastestProxy $ChecksumsUrl)
        if ($Staged) { return $Staged }
        Log-Warning "Fastest proxy failed, trying remaining proxy mirrors"
    }

    foreach ($Proxy in $GitHubProxyList) {
        if ($Proxy -eq $FastestProxy) { continue }
        $Staged = Try-DownloadAgent (Join-ProxyUrl $Proxy $DownloadUrl) $ChecksumsUrl (Join-ProxyUrl $Proxy $ChecksumsUrl)
        if ($Staged) { return $Staged }
    }
    throw "Failed to download release asset"
}

function Install-Nssm {
    $Existing = Get-Command nssm -ErrorAction SilentlyContinue
    if ($Existing) {
        try {
            & $Existing.Source version | Out-Null
            return $Existing.Source
        } catch {
            Log-Warning "nssm in PATH is not usable: $_"
        }
    }

    if (Test-Path -LiteralPath $NssmPath) {
        try {
            & $NssmPath version | Out-Null
            return $NssmPath
        } catch {
            Log-Warning "Local nssm is not usable: $_"
        }
    }

    $NssmVersion = "2.24"
    $NssmZipUrl = "https://nssm.cc/release/nssm-$NssmVersion.zip"
    $TempZip = Join-Path $Env:TEMP "nssm-$NssmVersion.zip"
    $TempDir = Join-Path $Env:TEMP "nssm_extract_$PID"
    try {
        Log-Info "Downloading nssm from $NssmZipUrl"
        Download-File $NssmZipUrl $TempZip
        New-Item -ItemType Directory -Path $TempDir -Force | Out-Null
        Expand-Archive -Path $TempZip -DestinationPath $TempDir -Force
        $SubDir = if ($Arch -eq "amd64") { "win64" } else { "win32" }
        $Source = Join-Path $TempDir "nssm-$NssmVersion\$SubDir\nssm.exe"
        if (-not (Test-Path $Source)) {
            $Source = (Get-ChildItem -Path $TempDir -Recurse -Filter "nssm.exe" | Select-Object -First 1).FullName
        }
        if (-not $Source) { throw "nssm.exe not found after extraction" }
        Copy-Item -Path $Source -Destination $NssmPath -Force
        & $NssmPath version | Out-Null
        return $NssmPath
    } finally {
        Remove-Item -LiteralPath $TempZip -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $TempDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Uninstall-Previous {
    param([string]$NssmExe)
    Log-Step "Checking for existing service..."
    $Service = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue
    if ($Service) {
        if ($Service.Status -ne "Stopped") {
            try { & $NssmExe stop $ServiceName | Out-Null } catch { Stop-Service $ServiceName -Force -ErrorAction SilentlyContinue }
        }
        try {
            & $NssmExe remove $ServiceName confirm | Out-Null
        } catch {
            sc.exe delete $ServiceName | Out-Null
        }
        Start-Sleep -Seconds 1
    }
    Remove-Item -LiteralPath $AgentPath -Force -ErrorAction SilentlyContinue
}

function Invoke-KomariInstall {
    param([AllowEmptyString()][AllowEmptyCollection()][string[]]$CliArgs=@())
    $Repo = "luodaoyi/komari-zig-agent"
    $HasExplicitInstallDir = $false
    $ExplicitInstallDir = $null
    $ServiceName = "komari-agent"
    $GitHubProxy = ""
    $InstallVersion = ""
    $KomariArgs = @()
    $GitHubProxyList = if ($Env:KOMARI_GITHUB_PROXIES) {
        $Env:KOMARI_GITHUB_PROXIES -split "[,;`\s]+" | Where-Object { $_ }
    } else {
        @("https://gh.llkk.cc", "https://gh-proxy.com", "https://ghproxy.net", "https://ghfast.top", "https://ghproxy.cc")
    }

    for ($i = 0; $i -lt $CliArgs.Count; $i++) {
        switch ($CliArgs[$i]) {
            "--install-dir" {
                if ($i + 1 -ge $CliArgs.Count) { throw "--install-dir requires a value" }
                $HasExplicitInstallDir = $true
                $ExplicitInstallDir = $CliArgs[$i + 1]
                $i++
            }
            "--install-service-name" {
                if ($i + 1 -ge $CliArgs.Count) { throw "--install-service-name requires a value" }
                $ServiceName = $CliArgs[$i + 1]
                $i++
            }
            "--install-ghproxy" {
                if ($i + 1 -ge $CliArgs.Count) { throw "--install-ghproxy requires a value" }
                $GitHubProxy = $CliArgs[$i + 1].TrimEnd("/")
                $i++
            }
            "--install-version" {
                if ($i + 1 -ge $CliArgs.Count) { throw "--install-version requires a value" }
                $InstallVersion = $CliArgs[$i + 1]
                $i++
            }
            default {
                if ($_ -like "--install*") { Log-Warning "Unknown install parameter" }
                else { $KomariArgs += $CliArgs[$i] }
            }
        }
    }

    if (!(Test-Administrator)) { throw "Please run this script as Administrator." }
    $Arch = Resolve-TargetArch
    $InstallDir = Resolve-InstallDir $Arch $ServiceName $HasExplicitInstallDir $ExplicitInstallDir
    $AgentPath = Join-Path $InstallDir "komari-agent.exe"
    $NssmPath = Join-Path $InstallDir "nssm.exe"
    $Asset = "komari-agent-windows-$Arch.exe"
    $ReleasePath = if ($InstallVersion) { "download/$InstallVersion" } else { "latest/download" }
    $DownloadUrl = "https://github.com/$Repo/releases/$ReleasePath/$Asset"
    $ChecksumsUrl = "https://github.com/$Repo/releases/$ReleasePath/SHA256SUMS"

    Ensure-WritableDirectory $InstallDir
    $StagedBinary = Download-AgentWithFallback
    try {
        $NssmExe = Install-Nssm
        Uninstall-Previous $NssmExe
        Move-Item -LiteralPath $StagedBinary -Destination $AgentPath -Force
        Log-Success "Installed binary: $AgentPath"

        Log-Step "Configuring Windows service with nssm..."
        & $NssmExe install $ServiceName $AgentPath @KomariArgs | Out-Null
        & $NssmExe set $ServiceName DisplayName "Komari Agent Service" | Out-Null
        & $NssmExe set $ServiceName Start SERVICE_AUTO_START | Out-Null
        & $NssmExe set $ServiceName AppExit Default Restart | Out-Null
        & $NssmExe set $ServiceName AppRestartDelay 5000 | Out-Null
        & $NssmExe start $ServiceName | Out-Null

        Log-Success "Komari Agent installation completed"
        Log-Config "Service name: $ServiceName"
    } finally {
        Remove-Item -LiteralPath $StagedBinary -Force -ErrorAction SilentlyContinue
    }
}

if ($MyInvocation.InvocationName -ne ".") {
    try { Invoke-KomariInstall -CliArgs @($args) }
    catch { Log-Error $_.Exception.Message; exit 1 }
}
