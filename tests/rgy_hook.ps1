# Exercise the rgy Scoop hook for real, installing nothing.
#
# usage: rgy_hook.ps1 [-Bucket <dir>]     (default: ..\bucket beside this file)
# exit code: 0 when every check passes, 1 otherwise.
#
# The hook is run as Scoop would run it -- $dir, $version and $appName set,
# `info` and `warn` defined -- against a stub rgy-autostart.exe that records
# its arguments. Everything that would touch the machine or the network is
# shadowed by a function that records the call instead: Start-Process,
# Invoke-WebRequest, Get-Service, Read-Host and Write-Host. The platform's
# "is somebody at the keyboard" is the scenario's, not this session's.
# Runs under Windows PowerShell 5.1 and under PowerShell 7.
param(
    [string]$Bucket = (Join-Path $PSScriptRoot '..\bucket')
)
$ErrorActionPreference = 'Stop'
$script:failures = 0
$script:checks = 0

function Check([bool]$ok, [string]$what) {
    $script:checks++
    # The console directly: Write-Host is shadowed below, for the hook's sake.
    if (-not $ok) { $script:failures++; [Console]::Out.WriteLine("FAIL: $what") }
}

# --- the stub: an rgy-autostart.exe that writes its arguments to a file ----
$stub = Join-Path $env:TEMP ("rgy-hook-test-" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Force -Path (Join-Path $stub 'current') | Out-Null
New-Item -ItemType Directory -Force -Path (Join-Path $stub '0.1.10.5') | Out-Null
$stubExe = Join-Path $stub '0.1.10.5\rgy-autostart.exe'
$stubLog = Join-Path $stub 'stub.log'
$source = @'
using System;
using System.IO;
public static class Program {
    public static int Main(string[] args) {
        File.AppendAllText(Environment.GetEnvironmentVariable("RGY_STUB_LOG"),
            string.Join(" ", args) + Environment.NewLine);
        return 0;
    }
}
'@
$sourceFile = Join-Path $stub 'stub.cs'
[IO.File]::WriteAllText($sourceFile, $source)
# Built by Windows PowerShell: its compiler makes an executable that runs on
# its own, where the one in PowerShell 7 makes one that wants a runtime.
& "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -Command "Add-Type -Path '$sourceFile' -OutputAssembly '$stubExe' -OutputType ConsoleApplication"
if (-not (Test-Path -LiteralPath $stubExe)) { throw 'the stand-in rgy-autostart.exe could not be built' }
$env:RGY_STUB_LOG = $stubLog

# --- what stands in for the machine and the network -----------------------
$script:said = @()
$script:started = @()
$script:web = @()
$script:prompts = @()
$script:msiPath = $null
function info($msg) { $script:said += "INFO  $msg" }
function warn($msg) { $script:said += "WARN  $msg" }
function Write-Host {
    param([object]$Object, [switch]$NoNewline, $ForegroundColor, $BackgroundColor)
    if ($null -ne $Object) { $script:said += "HOST  $Object" }
}
function Start-Process {
    param($FilePath, $ArgumentList, $Verb, [switch]$Wait, [switch]$PassThru, $WindowStyle)
    $script:started += [pscustomobject]@{ FilePath = $FilePath; Arguments = @($ArgumentList); Verb = $Verb }
    $code = 0
    if ($env:RGY_TEST_EXIT) { $code = [int]$env:RGY_TEST_EXIT }
    return [pscustomobject]@{ ExitCode = $code }
}
function Invoke-WebRequest {
    param([string]$Uri, [string]$OutFile, [switch]$UseBasicParsing)
    if ($env:RGY_TEST_WEBFAIL -eq '1') { throw "404 (simulated) for $Uri" }
    $script:web += $Uri
    if ($OutFile) {
        [IO.File]::WriteAllText($OutFile, "not a real installer")
        $script:msiPath = $OutFile
    } else {
        [pscustomobject]@{ Content = ((Get-FileHash -Path $script:msiPath -Algorithm SHA256).Hash + '  rgy.msi') }
    }
}
function Get-Service {
    param($Name)
    if ($env:RGY_TEST_SERVICE -eq '1') { return [pscustomobject]@{ Name = $Name; Status = 'Running' } }
    return $null
}
function Read-Host {
    param($Prompt)
    $script:prompts += $Prompt
    return $env:RGY_TEST_READHOST
}

# --- run one scenario --------------------------------------------------------
function Invoke-Hook {
    param(
        [string[]]$Lines,
        [string]$Choice,
        [string]$Version,
        [string]$App = 'rgy',
        [string]$Installer,
        [string]$InstallDir,
        # Whether somebody is at the keyboard, as the hook asks the platform.
        [switch]$Interactive,
        # Run the hook's own prompt block, and wait its ten seconds for a key.
        [switch]$RealPrompt
    )
    $script:said = @(); $script:started = @(); $script:web = @(); $script:prompts = @()
    Remove-Item -LiteralPath $stubLog -ErrorAction SilentlyContinue
    $env:RGY_INSTALLER = $Installer
    $env:RGY_INSTALL_DIR = $InstallDir
    $env:RGY_TEST_INTERACTIVE = if ($Interactive) { '1' } else { '0' }
    $text = ($Lines -join "`n")
    if (-not $RealPrompt) {
        # The platform's answer is the scenario's, not this session's: an
        # agent's shell is an interactive session, and a test that waited
        # for a key would be testing the keyboard of nobody.
        $text = $text.Replace('[Environment]::UserInteractive', "(`$env:RGY_TEST_INTERACTIVE -eq '1')")
    }
    if ($Choice) {
        # The answer is forced where the keyboard would have given it, after
        # the prompt block.
        $text = $text.Replace('if ($service) {', "`$choice = '$Choice'`nif (`$service) {")
    }
    $dir = Join-Path $stub $Version
    $version = $Version
    $appName = $App
    $global = $false
    Invoke-Expression $text
    $stubLines = @()
    if (Test-Path -LiteralPath $stubLog) { $stubLines = @(Get-Content -LiteralPath $stubLog) }
    [pscustomobject]@{
        Said = @($script:said)
        Started = @($script:started)
        Web = @($script:web)
        Prompts = @($script:prompts)
        Stub = $stubLines
    }
}

function Lines-Of([string]$manifest, [string]$key) {
    $json = Get-Content -LiteralPath (Join-Path $Bucket $manifest) -Raw | ConvertFrom-Json
    @($json.$key)
}

# --- 1. every line of every hook parses -------------------------------------
foreach ($name in 'rgy', 'rgy-avx2', 'rgy-znver4', 'rgy-git') {
    foreach ($key in 'post_install', 'uninstaller') {
        $tokens = $null; $errors = $null
        [void][System.Management.Automation.Language.Parser]::ParseInput(((Lines-Of "$name.json" $key) -join "`n"), [ref]$tokens, [ref]$errors)
        Check ($errors.Count -eq 0) "$name.json $key parses ($($errors.Count) errors: $($errors | ForEach-Object { $_.Message }))"
    }
}

$hook = Lines-Of 'rgy.json' 'post_install'
$uninstall = Lines-Of 'rgy.json' 'uninstaller'
$msiName = 'rgy-0.1.10.5-x86_64.msi'
$msiUrl = "https://github.com/danalec/rgy/releases/download/rgy-v0.1.10.5/$msiName"

# --- 2. an interactive install that hears nothing does nothing (the hook's own prompt block, ten seconds) ---
$r = Invoke-Hook -Lines $hook -Version '0.1.10.5' -Interactive -RealPrompt
Check (($r.Said -join "`n") -match 'Choose \[1/2/3/N\]') "the prompt offers [3] on 0.1.10.5"
Check (($r.Said -join "`n") -match 'Press 1, 2, 3 or N') "and says so in its sentence"
Check (($r.Said -join "`n") -match 'No login daemon registered') "no answer registers nothing"
Check ($r.Stub.Count -eq 0 -and $r.Started.Count -eq 0 -and $r.Web.Count -eq 0) "no answer touches nothing"

$r = Invoke-Hook -Lines $hook -Version '0.1.10.4' -Interactive -RealPrompt
Check (($r.Said -join "`n") -match 'Choose \[1/2/N\]') "the prompt does not offer [3] on 0.1.10.4"
Check (($r.Said -join "`n") -notmatch '\[3\]') "and does not mention it"
Check ($r.Stub.Count -eq 0) "0.1.10.4 with no answer registers nothing"

$r = Invoke-Hook -Lines $hook -Version '0.1.10.5'
Check (($r.Said -join "`n") -match 'non-interactive install: not asking, and registering nothing') "a non-interactive install says it is not asking"
Check (($r.Said -join "`n") -match 'RGY_INSTALLER = ''msi''; scoop install rgy') "and how to ask for the service from a script"
Check ($r.Stub.Count -eq 0 -and $r.Started.Count -eq 0) "a non-interactive install registers nothing"

# --- 3. [1]: registered once, by the tool, through Scoop's stable path ----
$r = Invoke-Hook -Lines $hook -Choice '1' -Version '0.1.10.5'
Check ($r.Stub.Count -eq 1) "[1] calls rgy-autostart once"
Check ($r.Stub[0] -like 'install --binary *current\searchd.exe') "[1] registers through current: $($r.Stub[0])"
Check ($r.Stub[0] -notmatch '--name|--listen|pipe:') "[1] builds no pipe name and gives no name: $($r.Stub[0])"
Check ($r.Started.Count -eq 0) "[1] starts nothing by hand"
Check (($r.Said -join "`n") -match 'NEXT LOGON') "[1] says it starts at the next logon"

# --- 4. [2]: the same registration, and the task is run --------------------
$r = Invoke-Hook -Lines $hook -Choice '2' -Version '0.1.10.5'
Check ($r.Stub.Count -eq 1 -and $r.Stub[0] -like 'install --binary *') "[2] registers the same way"
Check ($r.Started.Count -eq 1 -and $r.Started[0].FilePath -eq 'schtasks.exe') "[2] runs the task and nothing else: $($r.Started | ForEach-Object { $_.FilePath })"
Check (($r.Started[0].Arguments -join ' ') -eq '/Run /TN rgy-searchd') "[2] runs schtasks /Run /TN rgy-searchd"
Check (($r.Started | ForEach-Object { $_.FilePath }) -notcontains 'searchd.exe') "[2] never starts a searchd by hand"

# --- 5. the service is already there ----------------------------------------
$env:RGY_TEST_SERVICE = '1'
$r = Invoke-Hook -Lines $hook -Choice '2' -Version '0.1.10.5'
Check ($r.Stub.Count -eq 0 -and $r.Started.Count -eq 0) "with the service installed, a login daemon is not registered"
Check (($r.Said -join "`n") -match 'the rgy service is installed') "and the hook says why"
$r = Invoke-Hook -Lines $hook -Version '0.1.10.5' -Installer 'msi' -InstallDir 'D:\Tools\rgy'
Check ($r.Web.Count -eq 0 -and $r.Started.Count -eq 0) "with the service installed, a script asking for the installer runs none"
Check (($r.Said -join "`n") -match 'the rgy service is installed') "and is told it is there"
$env:RGY_TEST_SERVICE = '0'

# --- 6. the installer option, in a folder of the user's choosing -----------
$env:RGY_TEST_WEBFAIL = '1'
$r = Invoke-Hook -Lines $hook -Version '0.1.10.5' -Installer 'msi'
Check ($r.Started.Count -eq 0) "a download that fails runs no installer"
Check (($r.Said -join "`n") -match 'could not be fetched' -and ($r.Said -join "`n") -match 'service was NOT installed') "and says the service was not installed"
$env:RGY_TEST_WEBFAIL = '0'

$r = Invoke-Hook -Lines $hook -Version '0.1.10.4' -Installer 'msi'
Check ($r.Web.Count -eq 0 -and $r.Started.Count -eq 0) "on a release without the service's MSI, RGY_INSTALLER=msi downloads nothing"
Check (($r.Said -join "`n") -match 'has no installer that carries the service') "and says why"

$r = Invoke-Hook -Lines $hook -Version '0.1.10.5' -Installer 'msi' -InstallDir 'D:\Tools\rgy'
Check ($r.Web.Count -eq 2 -and $r.Web[0] -eq $msiUrl -and $r.Web[1] -eq "$msiUrl.sha256") "the installer and its published digest are fetched: $($r.Web -join ' ; ')"
Check ($r.Started.Count -eq 1 -and $r.Started[0].FilePath -eq 'msiexec.exe') "msiexec is run, once"
$arguments = ($r.Started[0].Arguments -join ' ')
Check ($arguments -match '^/i .*rgy-0\.1\.10\.5-x86_64\.msi.* /passive /norestart.*INSTALLFOLDER="D:\\Tools\\rgy"$') "with the folder the user named: $arguments"
Check ($r.Started[0].Verb -eq 'RunAs') "and the one elevation, for the installer"
Check (($r.Said -join "`n") -match 'service is installed and running') "and it says the service is installed"

$r = Invoke-Hook -Lines $hook -Version '0.1.10.5' -Installer 'msi' -Interactive
Check ($r.Prompts.Count -eq 1) "with no folder named, somebody at the keyboard is asked"
Check ((($r.Started[0].Arguments -join ' ')) -notmatch 'INSTALLFOLDER') "an empty answer is the installer's own folder: $(($r.Started[0].Arguments -join ' '))"
$env:RGY_TEST_READHOST = 'E:\rgy'
$r = Invoke-Hook -Lines $hook -Version '0.1.10.5' -Installer 'msi' -Interactive
Check ((($r.Started[0].Arguments -join ' ')) -match 'INSTALLFOLDER="E:\\rgy"$') "and the answer is the folder: $(($r.Started[0].Arguments -join ' '))"
$r = Invoke-Hook -Lines $hook -Version '0.1.10.5' -Installer 'msi'
Check ($r.Prompts.Count -eq 0) "a scripted install is not asked for a folder"
Check ((($r.Started[0].Arguments -join ' ')) -notmatch 'INSTALLFOLDER') "and takes none: a scripted install names its folder with RGY_INSTALL_DIR, or has the installer's own"
Remove-Item Env:\RGY_TEST_READHOST

$env:RGY_TEST_EXIT = '3010'
$r = Invoke-Hook -Lines $hook -Version '0.1.10.5' -Installer 'msi' -InstallDir 'D:\Tools\rgy'
Check (($r.Said -join "`n") -match 'exited with 3010; the service was not installed') "the installer's own exit code is said"
Remove-Item Env:\RGY_TEST_EXIT

# --- 7. the variants are the same hook, and it runs for them ---------------
foreach ($name in 'rgy-avx2', 'rgy-znver4') {
    $variant = Lines-Of "$name.json" 'post_install'
    Check (($variant -join "`n") -eq ($hook -join "`n")) "$name carries the same hook as rgy"
    $r = Invoke-Hook -Lines $variant -Choice '2' -Version '0.1.10.5' -App $name
    Check ($r.Stub.Count -eq 1 -and $r.Stub[0] -like 'install --binary *' -and $r.Stub[0] -notmatch '--name') "$name registers on the user's own pipe, under the default name: $($r.Stub[0])"
}
$git = Lines-Of 'rgy-git.json' 'post_install'
Check (($git -join "`n") -eq ($hook -join "`n")) "rgy-git carries the same hook as rgy"
$r = Invoke-Hook -Lines $git -Version '0.1.10.4+r20261125.50edce2' -Installer 'msi' -App 'rgy-git'
Check ($r.Web.Count -eq 0 -and $r.Started.Count -eq 0) "rgy-git's build version names no release, so no installer is fetched"
Check (($r.Said -join "`n") -match 'has no installer that carries the service') "and it says why"

# --- 8. the uninstaller: the daemon's entry alone --------------------------
$r = Invoke-Hook -Lines $uninstall -Version '0.1.10.5'
Check ($r.Stub.Count -eq 1 -and $r.Stub[0] -eq 'uninstall --name rgy-searchd') "the uninstaller takes the daemon's entry out alone: $($r.Stub -join ' ; ')"

Remove-Item -Recurse -Force $stub -ErrorAction SilentlyContinue
[Console]::Out.WriteLine("scoop hook: $script:checks checks, $script:failures failed ($($PSVersionTable.PSVersion))")
if ($script:failures -gt 0) { exit 1 }
exit 0
