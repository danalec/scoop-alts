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
# A second stand-in, for the hook that asks the machine which build it runs:
# a searchctl.exe that prints what the scenario says -- a build's name, or
# nothing, or the refusal of a binary that does not know the question.
$cpuExe = Join-Path $stub 'searchctl.exe'
$cpuSource = @'
using System;
public static class Program {
    public static int Main(string[] args) {
        string answer = Environment.GetEnvironmentVariable("RGY_TEST_CPU");
        if (answer == "refuse") { Console.Error.WriteLine("searchctl: unknown option: --cpu"); return 2; }
        Console.Out.WriteLine(answer == null ? "" : answer);
        return 0;
    }
}
'@
$cpuSourceFile = Join-Path $stub 'cpu.cs'
[IO.File]::WriteAllText($cpuSourceFile, $cpuSource)
$sourceFile = Join-Path $stub 'stub.cs'
[IO.File]::WriteAllText($sourceFile, $source)
# Built by Windows PowerShell: its compiler makes an executable that runs on
# its own, where the one in PowerShell 7 makes one that wants a runtime.
& "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -Command "Add-Type -Path '$sourceFile' -OutputAssembly '$stubExe' -OutputType ConsoleApplication"
if (-not (Test-Path -LiteralPath $stubExe)) { throw 'the stand-in rgy-autostart.exe could not be built' }
& "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -Command "Add-Type -Path '$cpuSourceFile' -OutputAssembly '$cpuExe' -OutputType ConsoleApplication"
if (-not (Test-Path -LiteralPath $cpuExe)) { throw 'the stand-in searchctl.exe could not be built' }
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
    # The service the installer puts in place is there only AFTER the
    # installer has run: the hook asks the machine, and the machine only
    # answers after the install. Without this the hook's question and the
    # machine's answer would be the same moment, and the check would
    # prove nothing.
    if ($env:RGY_TEST_SERVICE_AFTER -eq '1' -and $script:started.Count -gt 0) {
        return [pscustomobject]@{ Name = $Name; Status = 'Running' }
    }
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
        [string]$Architecture = '64bit',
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
    $architecture = $Architecture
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

# --- 1. every line of every hook parses (plus architecture & bin checks) -----
foreach ($name in 'rgy', 'rgy-avx2', 'rgy-avx512', 'rgy-znver4', 'rgy-git') {
    $manifest = Get-Content -LiteralPath (Join-Path $Bucket "$name.json") -Raw | ConvertFrom-Json
    foreach ($key in 'pre_install', 'post_install', 'uninstaller') {
        $lines = @(Lines-Of "$name.json" $key | Where-Object { $null -ne $_ })
        if ($lines.Count -eq 0) { continue }
        $tokens = $null; $errors = $null
        [void][System.Management.Automation.Language.Parser]::ParseInput(($lines -join "`n"), [ref]$tokens, [ref]$errors)
        Check ($errors.Count -eq 0) "$name.json $key parses ($($errors.Count) errors: $($errors | ForEach-Object { $_.Message }))"
    }
    if ($manifest.installer -and $manifest.installer.script) {
        $tokens = $null; $errors = $null
        [void][System.Management.Automation.Language.Parser]::ParseInput((@($manifest.installer.script) -join "`n"), [ref]$tokens, [ref]$errors)
        Check ($errors.Count -eq 0) "$name.json installer.script parses ($($errors.Count) errors: $($errors | ForEach-Object { $_.Message }))"
    }
    $binFlat = @($manifest.bin | ForEach-Object { if ($_ -is [array]) { $_[0] } else { $_ } })
    Check ($binFlat -contains 'rgxy.exe') "$name.json exposes rgxy.exe in bin"
}
$rgyManifest = Get-Content -LiteralPath (Join-Path $Bucket 'rgy.json') -Raw | ConvertFrom-Json
Check (($null -ne $rgyManifest.architecture.'64bit') -and ($null -ne $rgyManifest.architecture.'arm64')) "rgy.json carries both 64bit and arm64 architectures"
Check (($null -eq $rgyManifest.url) -and ($null -eq $rgyManifest.hash)) "rgy.json has no top-level url/hash shadowing architecture"
foreach ($name in 'rgy-avx2', 'rgy-avx512', 'rgy-znver4') {
    $m = Get-Content -LiteralPath (Join-Path $Bucket "$name.json") -Raw | ConvertFrom-Json
    Check (($null -ne $m.architecture.'64bit') -and ($null -eq $m.architecture.'arm64')) "$name.json is scoped to 64bit x86_64"
    Check (($null -eq $m.url) -and ($null -eq $m.hash)) "$name.json has no top-level url/hash shadowing architecture"
}

$pre = Lines-Of 'rgy.json' 'pre_install'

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

# --- 4. [2]: the same registration, and the daemon is started via rgy-autostart start ---
$r = Invoke-Hook -Lines $hook -Choice '2' -Version '0.1.10.5'
Check ($r.Stub.Count -eq 2 -and $r.Stub[0] -like 'install --binary *') "[2] registers the same way"
Check ($r.Stub[1] -eq 'start') "[2] starts the registered entry via rgy-autostart start: $($r.Stub -join ' ; ')"
Check ($r.Started.Count -eq 0) "[2] needs no schtasks fallback when rgy-autostart start succeeds: $($r.Started | ForEach-Object { $_.FilePath })"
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

$env:RGY_TEST_SERVICE_AFTER = '1'
$r = Invoke-Hook -Lines $hook -Version '0.1.10.5' -Installer 'msi' -InstallDir 'D:\Tools\rgy'
Check ($r.Web.Count -eq 2 -and $r.Web[0] -eq $msiUrl -and $r.Web[1] -eq "$msiUrl.sha256") "the installer and its published digest are fetched: $($r.Web -join ' ; ')"
Check ($r.Started.Count -eq 1 -and $r.Started[0].FilePath -eq 'msiexec.exe') "msiexec is run, once"
$arguments = ($r.Started[0].Arguments -join ' ')
Check ($arguments -match '^/i .*rgy-0\.1\.10\.5-x86_64\.msi.* /passive /norestart.*INSTALLFOLDER="D:\\Tools\\rgy".*$') "with the folder the user named: $arguments"
Check ($arguments -match 'STARTDAEMON=1') "and the service is asked for, whatever an earlier install remembered: $arguments"
Check ($arguments -match ("RGY_USER=" + [regex]::Escape($env:USERNAME))) "and the account it serves is this user's, not the elevated installer's: $arguments"
Check ($r.Started[0].Verb -eq 'RunAs') "and the one elevation, for the installer"
Check (($r.Said -join "`n") -match 'service is installed and running') "and it says the service is installed, because the machine has it"

# The installer exits 0 and the service is not there: the files are there,
# the daemon is not, and the hook says THAT -- the exit code is not the
# service.
$env:RGY_TEST_SERVICE_AFTER = '0'
$r = Invoke-Hook -Lines $hook -Version '0.1.10.5' -Installer 'msi' -InstallDir 'D:\Tools\rgy'
Check (($r.Said -join "`n") -match 'the service is NOT there') "an installer that exits 0 without the service is not read as a service: $($r.Said -join ' ; ')"
Check (($r.Said -join "`n") -notmatch 'service is installed and running') "and the success message is not said"
Remove-Item Env:\RGY_TEST_SERVICE_AFTER

$r = Invoke-Hook -Lines $hook -Version '0.1.10.5' -Installer 'msi' -Interactive
Check ($r.Prompts.Count -eq 1) "with no folder named, somebody at the keyboard is asked"
Check ((($r.Started[0].Arguments -join ' ')) -notmatch 'INSTALLFOLDER') "an empty answer is the installer's own folder: $(($r.Started[0].Arguments -join ' '))"
$env:RGY_TEST_READHOST = 'E:\rgy'
$r = Invoke-Hook -Lines $hook -Version '0.1.10.5' -Installer 'msi' -Interactive
Check ((($r.Started[0].Arguments -join ' ')) -match 'INSTALLFOLDER="E:\\rgy"') "and the answer is the folder: $(($r.Started[0].Arguments -join ' '))"
$r = Invoke-Hook -Lines $hook -Version '0.1.10.5' -Installer 'msi'
Check ($r.Prompts.Count -eq 0) "a scripted install is not asked for a folder"
Check ((($r.Started[0].Arguments -join ' ')) -notmatch 'INSTALLFOLDER') "and takes none: a scripted install names its folder with RGY_INSTALL_DIR, or has the installer's own"
Remove-Item Env:\RGY_TEST_READHOST

$env:RGY_TEST_EXIT = '3010'
$r = Invoke-Hook -Lines $hook -Version '0.1.10.5' -Installer 'msi' -InstallDir 'D:\Tools\rgy'
Check (($r.Said -join "`n") -match 'exited with 3010; the service was not installed') "the installer's own exit code is said"
Remove-Item Env:\RGY_TEST_EXIT

$r = Invoke-Hook -Lines $hook -Version '0.1.10.5' -Installer 'msi' -Architecture 'arm64' -InstallDir 'D:\Tools\rgy'
$armMsiUrl = "https://github.com/danalec/rgy/releases/download/rgy-v0.1.10.5/rgy-0.1.10.5-aarch64.msi"
Check ($r.Web.Count -eq 2 -and $r.Web[0] -eq $armMsiUrl -and $r.Web[1] -eq "$armMsiUrl.sha256") "arm64 fetches the aarch64 MSI and its digest: $($r.Web -join ' ; ')"
Check (($r.Started[0].Arguments -join ' ') -match 'rgy-0\.1\.10\.5-aarch64\.msi') "arm64 runs the aarch64 MSI: $(($r.Started[0].Arguments -join ' '))"

# --- 7. the variants are the same hook, and it runs for them ---------------
foreach ($name in 'rgy-avx2', 'rgy-avx512', 'rgy-znver4') {
    $variant = Lines-Of "$name.json" 'post_install'
    Check (($variant -join "`n") -eq ($hook -join "`n")) "$name carries the same hook as rgy"
    $r = Invoke-Hook -Lines $variant -Choice '2' -Version '0.1.10.5' -App $name
    Check ($r.Stub.Count -eq 2 -and $r.Stub[0] -like 'install --binary *' -and $r.Stub[0] -notmatch '--name' -and $r.Stub[1] -eq 'start') "$name registers on the user's own pipe, under the default name, and starts it: $($r.Stub -join ' ; ')"
}
$git = Lines-Of 'rgy-git.json' 'post_install'
Check (($git -join "`n") -eq ($hook -join "`n")) "rgy-git carries the same hook as rgy"
$r = Invoke-Hook -Lines $git -Version '0.1.10.4+r20261125.50edce2' -Installer 'msi' -App 'rgy-git'
Check ($r.Web.Count -eq 0 -and $r.Started.Count -eq 0) "rgy-git's build version names no release, so no installer is fetched"
Check (($r.Said -join "`n") -match 'has no installer that carries the service') "and it says why"

# --- 8. the uninstaller: the daemon's entry (plus legacy variant names), never the launcher ---
$r = Invoke-Hook -Lines $uninstall -Version '0.1.10.5'
Check ($r.Stub.Count -eq 5 -and $r.Stub[0] -eq 'uninstall --name rgy-searchd' -and ($r.Stub -join ' ') -match 'rgy-searchd-avx512' -and ($r.Stub -join ' ') -notmatch 'rgxy|--launcher') "the uninstaller takes the daemon entries out alone: $($r.Stub -join ' ; ')"

# --- 9. pre_install: the build the machine runs goes where the shims point ---
# An extracted archive of the release, as Scoop hands it to pre_install: the
# portable build at the root, the two tuned ones under their names, each
# file saying which build it is. The root's searchctl.exe is the stand-in
# built above, which answers --cpu as the scenario says.
$binaries = 'searchctl.exe', 'searchd.exe', 'rgy-autostart.exe', 'rgxy.exe', 'rgy.exe'
function Invoke-PreInstall {
    param([string]$Cpu, [string]$BuildOverride = '', [switch]$NoBuilds, [switch]$NoSearchctl, [switch]$OnlyFolder, [string]$App = 'rgy')
    $dir = Join-Path $stub ("pre-" + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    foreach ($name in $binaries) { [IO.File]::WriteAllText((Join-Path $dir $name), "portable $name") }
    if (-not $NoBuilds) {
        foreach ($tier in 'avx2', 'znver4') {
            $build = Join-Path $dir $tier
            New-Item -ItemType Directory -Force -Path $build | Out-Null
            foreach ($name in $binaries) { [IO.File]::WriteAllText((Join-Path $build $name), "$tier $name") }
        }
    }
    if ($OnlyFolder) { Remove-Item -LiteralPath (Join-Path $dir 'avx2') -Recurse -Force }
    if (-not $NoSearchctl) { Copy-Item -LiteralPath $cpuExe -Destination (Join-Path $dir 'searchctl.exe') -Force }
    $before = @{}
    foreach ($name in $binaries) { $before[$name] = [IO.File]::ReadAllBytes((Join-Path $dir $name)) }
    $env:RGY_TEST_CPU = $Cpu
    $env:RGY_BUILD = $BuildOverride
    $script:said = @()
    $version = '0.1.10.5'
    $appName = $App
    # As Scoop runs it: the lines joined with newlines, as one script block,
    # in a session that stops on an error.
    try {
        Invoke-Command ([scriptblock]::Create(($pre -join "`r`n")))
    } finally {
        Remove-Item Env:\RGY_BUILD -ErrorAction SilentlyContinue
    }
    $root = @{}
    foreach ($name in $binaries) { $root[$name] = [IO.File]::ReadAllText((Join-Path $dir $name)) }
    $unchanged = 0
    foreach ($name in $binaries) {
        $now = [IO.File]::ReadAllBytes((Join-Path $dir $name))
        if ([Convert]::ToBase64String($now) -eq [Convert]::ToBase64String($before[$name])) { $unchanged++ }
    }
    [pscustomobject]@{ Said = @($script:said); Root = $root; Dir = $dir; Unchanged = $unchanged }
}
Remove-Item Env:\RGY_TEST_CPU -ErrorAction SilentlyContinue
Check (@($pre).Count -gt 0) "rgy carries a pre_install ($(@($pre).Count) lines)"
foreach ($name in 'rgy-avx2', 'rgy-avx512', 'rgy-znver4', 'rgy-git') {
    Check (@(Lines-Of "$name.json" 'pre_install' | Where-Object { $null -ne $_ }).Count -eq 0) "$name carries no pre_install: it installs a build already chosen"
}

$r = Invoke-PreInstall -Cpu 'znver4'
$all = ($binaries | Where-Object { $r.Root[$_] -eq "znver4 $_" }).Count
Check ($all -eq 5) "a Zen 4 machine: all five root binaries are the znver4 build's ($all of 5)"
Check (($r.Said -join "`n") -match 'the znver4 build is installed: this machine runs it \(rgy --cpu says so\)') "and it says so: $($r.Said -join ' ; ')"
Check ([IO.File]::ReadAllText((Join-Path $r.Dir 'znver4\searchctl.exe')) -eq 'znver4 searchctl.exe') "the build's folder is left as it was"
Check ([IO.File]::ReadAllText((Join-Path $r.Dir 'avx2\searchctl.exe')) -eq 'avx2 searchctl.exe') "and the other build's"

$r = Invoke-PreInstall -Cpu 'avx2'
$all = ($binaries | Where-Object { $r.Root[$_] -eq "avx2 $_" }).Count
Check ($all -eq 5) "an AVX2 machine: all five root binaries are the avx2 build's ($all of 5)"
Check (($r.Said -join "`n") -match 'the avx2 build is installed') "and it says so"

$r = Invoke-PreInstall -Cpu 'znver4' -BuildOverride 'portable'
Check ($r.Unchanged -eq 5) "RGY_BUILD=portable overrides znver4 auto-detection ($($r.Unchanged) of 5 unchanged)"
Check (($r.Said -join "`n") -match 'keeping the portable build \(RGY_BUILD=portable\)') "and says why: $($r.Said -join ' ; ')"

$r = Invoke-PreInstall -Cpu 'portable' -BuildOverride 'avx2'
$all = ($binaries | Where-Object { $r.Root[$_] -eq "avx2 $_" }).Count
Check ($all -eq 5) "RGY_BUILD=avx2 forces the avx2 build ($all of 5)"
Check (($r.Said -join "`n") -match 'the avx2 build is installed \(RGY_BUILD=avx2\)') "and says why: $($r.Said -join ' ; ')"

$r = Invoke-PreInstall -Cpu 'znver4' -BuildOverride 'bogus'
Check ($r.Unchanged -eq 5) "unknown RGY_BUILD warns and keeps portable ($($r.Unchanged) of 5 unchanged)"
Check (($r.Said -join "`n") -match 'WARN  rgy: unknown RGY_BUILD') "and emits a warning: $($r.Said -join ' ; ')"

foreach ($case in @(@('portable', 'a machine that runs the portable build'), @('', 'a binary that prints nothing'), @('refuse', 'a binary that does not know --cpu'))) {
    $r = Invoke-PreInstall -Cpu $case[0]
    $kept = $r.Unchanged
    Check ($kept -eq 5) "$($case[1]): the portable build stays ($kept of 5)"
    Check (($r.Said -join "`n") -notmatch 'build is installed') "$($case[1]): and nothing claims a tuned build was"
}
Remove-Item Env:\RGY_TEST_CPU -ErrorAction SilentlyContinue

$r = Invoke-PreInstall -Cpu 'znver4' -NoSearchctl
$kept = $r.Unchanged
Check ($kept -eq 5) "no searchctl.exe to ask: the portable build stays, and the hook does not fail ($kept of 5)"

$r = Invoke-PreInstall -Cpu 'znver4' -NoBuilds
$kept = $r.Unchanged
Check ($kept -eq 5) "an archive with one build on a Zen 4 machine: the portable build stays ($kept of 5)"
Check (($r.Said -join "`n") -match 'this archive carries only the portable one') "and it says why: $($r.Said -join ' ; ')"

$r = Invoke-PreInstall -Cpu 'avx2' -OnlyFolder
$kept = $r.Unchanged
Check ($kept -eq 5) "a machine's build missing from a half-built archive: nothing is copied ($kept of 5)"

# The word the hook prints a package's name by is the app's, on either
# Scoop: the older one names it $appName, the current one $app. In the
# script's own scope, where no function parameter shadows either.
foreach ($case in @(@('rgy', 'rgy'), @('rgy-avx2', ''), @('', 'rgy-avx2'), @('', ''))) {
    $script:said = @()
    $dir = Join-Path $stub '0.1.10.5'; $version = '0.1.10.5'; $global = $false
    $appName = $case[0]; $app = $case[1]
    $text = ($hook -join "`n").Replace('[Environment]::UserInteractive', "(`$env:RGY_TEST_INTERACTIVE -eq '1')")
    $env:RGY_TEST_INTERACTIVE = '0'
    Invoke-Expression $text
    $want = if ($case[1]) { $case[1] } elseif ($case[0]) { $case[0] } else { 'rgy' }
    Check (($script:said -join "`n") -match ("RGY_INSTALLER = 'msi'; scoop install " + [regex]::Escape($want) + "\)")) "appName='$($case[0])', app='$($case[1])': the sentence says scoop install $want ($(($script:said | Where-Object { $_ -match 'scoop install' }) -join ' ; '))"
}
Remove-Variable app -ErrorAction SilentlyContinue

Remove-Item -Recurse -Force $stub -ErrorAction SilentlyContinue
[Console]::Out.WriteLine("scoop hook: $script:checks checks, $script:failures failed ($($PSVersionTable.PSVersion))")
if ($script:failures -gt 0) { exit 1 }
exit 0
