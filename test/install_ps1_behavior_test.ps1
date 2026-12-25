$ErrorActionPreference = 'Stop'
$Installer = (Resolve-Path "$PSScriptRoot\..\install.ps1").Path
$Sandbox = Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString())
$Saved = @{}
foreach ($Name in 'PATH','TEMP','TMP','ProgramFiles','ProgramW6432','PROCESSOR_ARCHITECTURE',
    'PROCESSOR_ARCHITEW6432','TEST79_LOG','TEST79_APP','TEST79_FAIL','KOMARI_GITHUB_PROXIES') {
    $Saved[$Name] = [Environment]::GetEnvironmentVariable($Name)
}
$Canary = 'CANARY_SECRET_79_DO_NOT_LOG'
function Check($Condition, $Label) {
    if (!$Condition) { throw "Failed: $Label" }
}
function Reject([scriptblock]$Action) {
    try { & $Action | Out-Null } catch { return }
    throw "Expected rejection at line $($Action.Ast.Extent.StartLineNumber)"
}
function Get-Service($Name, $ErrorAction) {
    $script:Queries++
    if ($Name -eq $script:Existing) { return @{Status='Running'} }
}
function Stop-Service { throw "Unexpected Stop-Service" }
function sc.exe { throw "Unexpected sc.exe" }
function Start-Sleep {}
function Get-ItemProperty { return $script:Registry }
function Invoke-WebRequest($Uri, $OutFile, $Method, [switch]$UseBasicParsing, $TimeoutSec) {
    $script:Requests += $Uri
    if ($Method -eq 'Head') { return }
    if ($Uri.EndsWith('/SHA256SUMS')) {
        $Digest = if ($BadHash) { '0' * 64 } else { (Get-FileHash -LiteralPath $Fake).Hash }
        [IO.File]::WriteAllText($OutFile, "$Digest  komari-agent-windows-amd64.exe")
    } elseif ($Uri.EndsWith('/komari-agent-windows-amd64.exe')) {
        [IO.File]::Copy($Fake, $OutFile)
    } else { throw "Unexpected download" }
}
function Run-Install([string[]]$Options, [string]$Failure, [string]$Warning) {
    [IO.File]::WriteAllText($Env:TEST79_LOG, '')
    $script:Requests = @()
    $script:Queries = 0
    $Messages = [Collections.Generic.List[string]]::new()
    $Problem = $null
    try {
        Invoke-KomariInstall -CliArgs ($Options + @('--token', $Canary)) *>&1 |
            ForEach-Object { $Messages.Add([string]$_) }
    } catch { $Problem = $_.Exception.Message }
    $OutputText = ($Messages -join [Environment]::NewLine) + $Problem
    Check (!$OutputText.Contains($Canary)) 'agent secret appeared in output'
    if ($Failure) {
        Check ($Problem -like "*$Failure*") "expected $Failure, got $Problem"
        if ($Warning) { Check ($OutputText.Contains($Warning)) $Warning }
    } elseif ($Problem) { throw $Problem }
    $script:Calls = @(foreach ($Row in [IO.File]::ReadAllLines($Env:TEST79_LOG)) {
        $Fields = $Row.Split([char]9)
        Check ([int]$Fields[0] -eq $Fields.Length - 1) 'argc'
        [pscustomobject]@{ Verb=$Fields[1]; Argv=$Fields[1..($Fields.Length-1)] }
    })
}
function Check-Install($Target, $Name, $Sequence) {
    Check (($Calls.Verb -join ',') -eq $Sequence) 'NSSM sequence'
    $Call = ($Calls | Where-Object Verb -eq install).Argv
    Check ($Call.Count -eq 5 -and $Call[1] -ceq $Name -and $Call[2] -ceq $Target -and
        $Call[3] -eq '--token' -and $Call[4] -ceq $Canary) 'install argv'
    Check ((Get-FileHash -LiteralPath $Target).Hash -eq (Get-FileHash -LiteralPath $Fake).Hash) 'installed bytes'
}
try {
    [IO.Directory]::CreateDirectory($Sandbox) | Out-Null
    $Env:TEMP = $Env:TMP = $Sandbox
    . $Installer
    function Test-Administrator { return $true }
    $Wow = "$Env:SystemRoot\SysWOW64\WindowsPowerShell\v1.0\powershell.exe"
    if (Test-Path -LiteralPath $Wow) {
        $Command = @'
$ProgressPreference = 'SilentlyContinue'
. $args[0]
if ([Environment]::Is64BitProcess -or $Env:PROCESSOR_ARCHITECTURE -ne 'x86') { exit 2 }
if ((Resolve-TargetArch) -ne $Env:PROCESSOR_ARCHITEW6432) { exit 3 }
if ((Resolve-DefaultInstallDir (Resolve-TargetArch)) -ne "$Env:ProgramW6432\Komari") { exit 4 }
'@
        $Command = $Command.Replace('$args[0]', ("'" + $Installer.Replace("'","''") + "'"))
        & $Wow -NoProfile -ExecutionPolicy Bypass -EncodedCommand ([Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($Command)))
        Check ($LASTEXITCODE -eq 0) "WOW64 subprocess ($LASTEXITCODE)"
    }
    $Shell = (Get-Process -Id $PID).Path
    foreach ($Flag in '--install-dir','--install-version') {
        $Result = & $Shell -NoProfile -ExecutionPolicy Bypass -File $Installer $Flag
        Check ($LASTEXITCODE -eq 1 -and "$Result".Contains('requires a value')) "top-level $Flag"
    }

    $Csc = "$Env:SystemRoot\Microsoft.NET\Framework\v4.0.30319\csc.exe"
    if (!(Test-Path -LiteralPath $Csc)) { $Csc = "$Env:SystemRoot\Microsoft.NET\Framework64\v4.0.30319\csc.exe" }
    $Fake = "$Sandbox\komari-agent.exe"
    $Env:TEST79_LOG = "$Sandbox\calls.txt"
    $Env:TEST79_FAIL = $null
    $Env:TEST79_APP = $null
    $Source = @'
using System;
using System.IO;
using System.Text;
class Program {
    static string Env(string key) { return Environment.GetEnvironmentVariable("TEST79_" + key); }
    static int Main(string[] a) {
#if AGENT
        return a.Length == 1 && a[0] == "--show-warning" && Env("FAIL") == null ? 0 : 1;
#else
        File.AppendAllText(Env("LOG"), a.Length + "\t" + String.Join("\t", a) + "\n");
        if (a[0] == "version") Console.WriteLine("2.24");
        if (a[0] == "get") {
            if (a.Length != 3 || a[2] != "Application" || Env("APP") == null) return 1;
            byte[] data = Encoding.Unicode.GetBytes(Env("APP") + "\r\n");
            Console.OpenStandardOutput().Write(data, 0, data.Length);
        }
        return 0;
#endif
    }
}
'@
    [IO.File]::WriteAllText("$Sandbox\fake.cs", $Source)
    & $Csc /nologo /define:AGENT "/out:$Fake" "$Sandbox\fake.cs"
    Check ($LASTEXITCODE -eq 0) 'compile agent'
    & $Csc /nologo "/out:$Sandbox\nssm.exe" "$Sandbox\fake.cs"
    Check ($LASTEXITCODE -eq 0) 'compile NSSM'
    $Env:PATH = $Sandbox
    $Env:KOMARI_GITHUB_PROXIES = 'https://example.invalid'
    $Native = "$Sandbox\Program Files"
    $X86 = "$Sandbox\Program Files (x86)"
    $Old = "$Sandbox\Old Agent"
    $Override = "$Sandbox\Agent Test"
    foreach ($Dir in $Native,$X86,$Old) { [IO.Directory]::CreateDirectory($Dir) | Out-Null }
    $Env:ProgramFiles = $X86
    $Env:ProgramW6432 = $Native
    $Env:PROCESSOR_ARCHITECTURE = 'x86'
    $Env:PROCESSOR_ARCHITEW6432 = 'AMD64'
    Check ((Resolve-TargetArch) -ceq 'amd64') 'WOW64 amd64'
    Check ((Resolve-TargetArch x86 Arm64) -ceq 'arm64') 'WOW64 arm64'
    Check ((Resolve-TargetArch ARM64 '') -ceq 'arm64') 'native ARM64'
    Check ((Resolve-TargetArch X86 ' ') -ceq '386') 'native x86'
    Check ((Resolve-DefaultInstallDir amd64) -eq "$Native\Komari") 'native Program Files'
    if (Test-Path -LiteralPath 'C:\Program Files' -PathType Container) {
        Check ((Resolve-DefaultInstallDir (Resolve-TargetArch) 'C:\Program Files' $X86) -eq 'C:\Program Files\Komari') 'WOW64 default'
    }
    Check ((Resolve-DefaultInstallDir arm64 '' $Native) -eq "$Native\Komari") 'ARM64 fallback'
    Check ((Resolve-DefaultInstallDir 386) -eq "$X86\Komari") '386 ignores ProgramW6432'
    Check ((Resolve-DefaultInstallDir amd64 "$Sandbox\missing") -eq "$X86\Komari") 'missing native base'
    Reject { Resolve-DefaultInstallDir arm64 '' '' }
    Reject { Resolve-DefaultInstallDir amd64 $null $null }
    Reject { Resolve-DefaultInstallDir amd64 "$Sandbox\missing" "$Sandbox\absent" }
    Check ((Resolve-ExplicitInstallDir '.\Agent Test') -eq (Join-Path $pwd 'Agent Test')) 'relative explicit'
    Check ((Normalize-WindowsFullPath 'C:\') -eq 'C:\') 'drive root'
    foreach ($Invalid in '',' ','C:foo','C:\x:y','"bad','bad"','a|b','a*b','a?b','a<b','a>b','\rooted') {
        Reject { Resolve-ExplicitInstallDir $Invalid }
    }

    $Name = 'Komari79'
    $Options = @('--install-service-name',$Name)
    $Explicit = $Options + @('--install-dir', ('"' + $Override + '"'))
    $Env:PROCESSOR_ARCHITEW6432 = 'unknown'
    Run-Install $Explicit 'Unsupported architecture: unknown'
    Check (!$Queries -and !$Requests.Count -and !(Test-Path $Override)) 'architecture before side effects'
    $Env:PROCESSOR_ARCHITEW6432 = 'AMD64'
    Run-Install ($Options + @('--install-dir','')) 'Invalid Windows path'
    Run-Install ($Options + @('--install-dir',$Fake)) 'is a file'
    Check (!$Requests.Count) 'file target before download'

    $Fresh = "$Native\Komari\komari-agent.exe"
    $Sequence = 'version,install,set,set,set,set,start'
    Run-Install $Options
    Check ($Requests[0].EndsWith('/latest/download/komari-agent-windows-amd64.exe')) 'download asset'
    Check-Install $Fresh $Name $Sequence
    Check (!(Test-Path "$X86\Komari")) 'no x86 copy'
    Remove-Item -LiteralPath $Fresh
    $Existing = $Name
    $OldAgent = "$Old\komari-agent.exe"
    foreach ($Invalid in $null,' ','other.exe',"$Old\other.exe",'.\komari-agent.exe',('"'+$OldAgent),($OldAgent+'"')) {
        $Env:TEST79_APP = $Invalid
        Run-Install $Explicit 'Cannot confirm'
        Check (!$Requests.Count -and !(Test-Path $Override) -and ($Calls.Verb -join ',') -eq 'get') 'identity before mutation'
    }
    $Env:TEST79_APP = "$Sandbox\deleted\komari-agent.exe"
    Run-Install $Options 'directory is missing'
    Check (!$Requests.Count -and ($Calls.Verb -join ',') -eq 'get') 'deleted directory'
    Check ((Resolve-InstallDir amd64 $Name $true $Override) -eq $Override) 'recover with explicit directory'
    $Env:TEST79_APP = $null
    $Registry = @{ImagePath=('"'+$Sandbox+'\nssm.exe"'); Application=$OldAgent}
    Check ((Resolve-InstallDir amd64 $Name $false) -eq $Old) 'registry fallback'
    $Registry.ImagePath = "$Sandbox\unrelated.exe"
    Reject { Resolve-InstallDir amd64 $Name $false }
    $Registry = $null
    $Env:TEST79_APP = '"' + $OldAgent + '"'
    $Env:PATH = $Old
    $Registry = @{ImagePath=('"'+$Sandbox+'\nssm.exe"')}
    Check ((Resolve-InstallDir amd64 $Name $false) -eq $Old) 'NSSM from ImagePath alone'
    $Env:PATH = $Sandbox
    $Registry = $null
    Check ((Get-ExistingServiceState $Name).Application -ceq $Env:TEST79_APP) 'NUL padded get'
    [IO.File]::WriteAllText($OldAgent, 'old')
    Run-Install $Options
    $Upgrade = 'get,version,stop,remove,install,set,set,set,set,start'
    Check-Install $OldAgent $Name $Upgrade
    Check (!(Test-Path $Fresh)) 'no second copy'
    Run-Install $Explicit
    Check-Install "$Override\komari-agent.exe" $Name $Upgrade

    # Distinguish the runnable old executable from the download.
    [IO.File]::AppendAllText($OldAgent, 'old version')
    $Before = (Get-FileHash $OldAgent).Hash
    $BadHash = $true
    Run-Install $Options 'Failed to download' 'SHA256 mismatch'
    Check (($Calls.Verb -join ',') -eq 'get') 'checksum failure before NSSM mutation'
    Check ((Get-FileHash $OldAgent).Hash -eq $Before) 'checksum failure preserves old bytes'
    & $OldAgent --show-warning
    Check ($LASTEXITCODE -eq 0) 'old agent runnable after checksum failure'
    $BadHash = $false
    $Env:TEST79_FAIL = '1'
    Run-Install $Options 'Failed to download' 'binary preflight'
    $Env:TEST79_FAIL = $null
    Check (($Calls.Verb -join ',') -eq 'get') 'preflight before NSSM mutation'
    Check ((Get-FileHash $OldAgent).Hash -eq $Before) 'old bytes unchanged'
    & $OldAgent --show-warning
    Check ($LASTEXITCODE -eq 0) 'old agent runnable'
    Check (!(Test-Path "$Sandbox\*.$PID.*")) 'staged files removed'
} finally {
    foreach ($Entry in $Saved.GetEnumerator()) {
        [Environment]::SetEnvironmentVariable($Entry.Key, $Entry.Value)
    }
    if (Test-Path -LiteralPath $Sandbox) { Remove-Item -LiteralPath $Sandbox -Recurse -Force }
}
Write-Host "install.ps1 behavior test passed"
