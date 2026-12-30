# Test harness for ParallelKit. Real runspaces and real child processes
# (cmd.exe / ping.exe), nothing mocked.
#
#   powershell -NoProfile -File .\ParallelKit.Harness.ps1
#   powershell -NoProfile -File .\ParallelKit.Harness.ps1 -Section AO,BB
#   powershell -NoProfile -File .\ParallelKit.Harness.ps1 -AsModule -Section MODULE
#
# Exit code 0 = all passed, 1 = any failed. -Section runs only those sections,
# plus A (the setup), for working on one area. That isn't a full pass, and the
# last line says so. -AsModule builds the module (Build/New-ParallelKitModule.ps1)
# and tests that, imported by name, instead of dot-sourcing ParallelKit.ps1.
# -Section MODULE is the sections where how the kit is loaded can matter.
param([string[]]$Section = @(), [switch]$AsModule)

$ErrorActionPreference = "Stop"
# The whole suite runs under strict mode: a host project may well use it,
# and the kit must not depend on lenient hashtable/variable reads.
Set-StrictMode -Version Latest
# The thread pool's minimum before the kit loads: the kit leaves it alone.
$poolMinBefore = 0; $poolIoBefore = 0
[System.Threading.ThreadPool]::GetMinThreads([ref]$poolMinBefore, [ref]$poolIoBefore)

# Where a dump goes: a case in AH that hangs, or the harness itself (the
# watchdog, below). CI uploads this folder when the harness fails. It's kept, so
# it isn't in this run's temp folder.
$harnessDumpDir = if ($env:PK_HARNESS_DUMP_DIR) { $env:PK_HARNESS_DUMP_DIR } else { Join-Path $env:TEMP 'pk-harness-dumps' }

function Remove-HarnessTemp {
    # Deletes a run's temp folder. If something in it is in use, ends the
    # programs that belong to the run and tries again for up to 5 s: after a
    # Ctrl+C some may still be running. Returns whether it's gone.
    param([string]$Path)
    for ($i = 0; $i -lt 20; $i++) {
        try { Remove-Item -LiteralPath $Path -Recurse -Force -ErrorAction Stop } catch { }   # in use, or a path too long for 5.1: the next line and the next try
        # By its \\?\ path, so a path past 260 characters goes too.
        try { if ([System.IO.Directory]::Exists($Path)) { [System.IO.Directory]::Delete(('\\?\' + $Path), $true) } } catch { }   # still in use: the next try
        if (-not [System.IO.Directory]::Exists($Path)) { return $true }
        if ($i -eq 0) {
            foreach ($c in @(Get-CimInstance Win32_Process -OperationTimeoutSec 10 -ErrorAction SilentlyContinue | Where-Object { $_.ProcessId -ne $PID -and (([string]$_.ExecutablePath + ' ' + [string]$_.CommandLine).IndexOf($Path + '\', [System.StringComparison]::OrdinalIgnoreCase) -ge 0) })) {
                Stop-Process -Id $c.ProcessId -Force -ErrorAction SilentlyContinue
            }
        }
        [System.Threading.Thread]::Sleep(250)
    }
    return $false
}

# Everything this run and its child processes put in the temp folder goes in one
# folder of its own, deleted in the finally at the end of this file: also after
# an error or a Ctrl+C. A run killed outright can't do that, so the next one
# does: any such folder whose process is gone.
$savedTemp = $env:TEMP; $savedTmp = $env:TMP; $savedModulePath = $env:PSModulePath
$harnessTemp = Join-Path $savedTemp ('pk-harness-run-' + $PID)
foreach ($d in @(Get-ChildItem -LiteralPath $savedTemp -Directory -Filter 'pk-harness-run-*' -ErrorAction SilentlyContinue)) {
    if ($d.Name -match '^pk-harness-run-(\d+)$' -and ([int]$Matches[1] -eq $PID -or -not (Get-Process -Id ([int]$Matches[1]) -ErrorAction SilentlyContinue))) { $null = Remove-HarnessTemp $d.FullName }
}
# The rest of the file, up to that finally, isn't indented.
try {
$null = [System.IO.Directory]::CreateDirectory($harnessTemp)
$env:TEMP = $harnessTemp; $env:TMP = $harnessTemp

# What to load, here and in the child scripts: the .ps1, or a one-line script
# importing the module made from it. $kitSource is the code that runs; $kitPs1
# is always the .ps1.
$kitPs1 = Join-Path $PSScriptRoot "ParallelKit.ps1"
$kitPath = $kitPs1
$kitSource = $kitPs1
$moduleDir = $null
function Get-HarnessModuleVersion {
    # The module's version for a kit's: three parts, as the generator writes it
    # in the manifest (4.0 is 4.0.0, 3.4.1 stays). Worked out here on its own,
    # not read from a built manifest, so a build that gets it wrong fails.
    param([string]$KitVersion)
    if ($KitVersion -match '^\d+\.\d+$') { return $KitVersion + '.0' }
    return $KitVersion
}
if ($AsModule) {
    $moduleVersion = Get-HarnessModuleVersion ([regex]::Match([System.IO.File]::ReadAllText($kitPs1), '(?m)^# Version (\d+\.\d+(?:\.\d+)?)\b').Groups[1].Value)
    $moduleDir = Join-Path $env:TEMP ("pk-harness-module-" + $PID)
    $moduleBuilt = Join-Path $moduleDir ('mods\ParallelKit\' + $moduleVersion)
    $global:LASTEXITCODE = 0
    $null = & (Join-Path $PSScriptRoot 'Build\New-ParallelKitModule.ps1') -SourcePath $kitPs1 -OutputDirectory $moduleBuilt
    if ($LASTEXITCODE -ne 0) { Write-Host "The module couldn't be built (see above), so there's nothing to test." -ForegroundColor Red; exit 1 }
    $kitSource = Join-Path $moduleBuilt 'ParallelKit.psm1'
    $kitPath = Join-Path $moduleDir 'load.ps1'
    # This exact version: another copy of the module may be installed, and a
    # plain Import-Module could load that one.
    [System.IO.File]::WriteAllText($kitPath, 'Import-Module ParallelKit -RequiredVersion ' + $moduleVersion + "`r`n")
    # Put back at the end. The module analysis cache is left alone: a new, empty
    # one would have every child process analyze every installed module.
    $env:PSModulePath = (Join-Path $moduleDir 'mods') + ';' + $savedModulePath
}
. $kitPath

$script:passCount = 0
$script:failCount = 0
$script:skipCount = 0
# A few checks need things only some machines have (a console of their own,
# say). Where they can't run they print [SKIP] with the reason. Set
# PK_HARNESS_NO_SKIP=1 to count every skip as a failure instead.
$script:noSkip = ($env:PK_HARNESS_NO_SKIP -eq '1')

function Test-Assert {
    param([bool]$Condition, [string]$Message)
    # For the watchdog (below): this run is still making progress.
    if ($script:beatPath) { [System.IO.File]::WriteAllText($script:beatPath, $Message) }
    if ($Condition) {
        $script:passCount++
        Write-Host ("  [PASS] " + $Message) -ForegroundColor Green
    } else {
        $script:failCount++
        Write-Host ("  [FAIL] " + $Message) -ForegroundColor Red
    }
}

function Test-Skip {
    param([string]$Message)
    if ($script:beatPath) { [System.IO.File]::WriteAllText($script:beatPath, $Message) }
    if ($script:noSkip) {
        $script:failCount++
        Write-Host ("  [FAIL] " + $Message + " (skipping isn't allowed: PK_HARNESS_NO_SKIP=1)") -ForegroundColor Red
    } else {
        $script:skipCount++
        Write-Host ("  [SKIP] " + $Message) -ForegroundColor Yellow
    }
}

# -File passes AO,BB as one string.
$script:onlySections = @($Section | ForEach-Object { $_ -split '[,\s]+' } | Where-Object { $_ } | ForEach-Object { $_.ToUpperInvariant() })
$allSections = @([regex]::Matches([System.IO.File]::ReadAllText($PSCommandPath), "(?m)^if \(Test-HarnessSection '([A-Z]+)'") | ForEach-Object { $_.Groups[1].Value })
$moduleSections = @('B', 'F', 'I', 'K', 'P', 'S', 'V', 'Z', 'AA', 'AF', 'AG', 'AH', 'AQ', 'AW', 'AZ', 'BC', 'BG', 'BI', 'BK', 'BL', 'BM')
$script:onlySections = @($script:onlySections | ForEach-Object { if ($_ -eq 'MODULE') { $moduleSections } else { $_ } } | Select-Object -Unique)
$badSections = @($script:onlySections | Where-Object { $allSections -notcontains $_ })
if ($badSections.Count -gt 0) {
    Write-Host ("No such section: " + ($badSections -join ', ') + ". -Section takes names from: " + ($allSections -join ', ') + ".") -ForegroundColor Red
    exit 1
}

function Test-HarnessSection {
    # Whether to run a section; prints its heading if so. The sections' bodies
    # aren't indented: they run in the script's own scope, and they're most of
    # the file.
    param([string]$Name, [string]$Title)
    if ($script:onlySections.Count -gt 0 -and $Name -ne 'A' -and $script:onlySections -notcontains $Name) { return $false }
    Write-Host ("=== " + $Name + ": " + $Title + " ===") -ForegroundColor Cyan
    return $true
}

# Every message the kit emits lands here instead of on the console.
$script:messages = [System.Collections.Generic.List[hashtable]]::new()
$messageSink = $script:messages
Set-PkMessageHandler -Handler { param($Message, $Level) $messageSink.Add(@{ Message = $Message; Level = $Level }) }.GetNewClosure()

function Reset-Harness {
    Reset-PkAbortState
    $script:messages.Clear()
}

function New-JobList {
    param([hashtable[]]$Jobs)
    $list = [System.Collections.Generic.List[hashtable]]::new()
    foreach ($j in $Jobs) { $list.Add($j) }
    return ,$list
}

$cmdExe  = Join-Path $env:SystemRoot "System32\cmd.exe"
# Whichever PowerShell is running the harness (powershell.exe or pwsh.exe),
# for the tests that need a fresh process of the same version.
$selfExe = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
$pingExe = Join-Path $env:SystemRoot "System32\ping.exe"

function Write-HarnessDump {
    # A full-memory minidump of a process that hung, for a debugger: WinDbg
    # with SOS for powershell.exe, dotnet-dump for pwsh. Returns '' or why it
    # wasn't written.
    param([System.Diagnostics.Process]$Process, [string]$Path)
    try {
        if (-not ('PkHarnessDump' -as [type])) {
            Add-Type -TypeDefinition 'using System; using System.Runtime.InteropServices; public static class PkHarnessDump { [DllImport("dbghelp.dll", SetLastError = true)] public static extern bool MiniDumpWriteDump(IntPtr hProcess, uint processId, IntPtr hFile, uint dumpType, IntPtr exceptionParam, IntPtr userStreamParam, IntPtr callbackParam); }'
        }
        $null = [System.IO.Directory]::CreateDirectory([System.IO.Path]::GetDirectoryName($Path))
        $fs = [System.IO.FileStream]::new($Path, [System.IO.FileMode]::Create, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
        try {
            # Full memory, handles, unloaded modules, memory and thread info.
            $ok = [PkHarnessDump]::MiniDumpWriteDump($Process.Handle, [uint32]$Process.Id, $fs.SafeFileHandle.DangerousGetHandle(), [uint32]0x1826, [IntPtr]::Zero, [IntPtr]::Zero, [IntPtr]::Zero)
            $code = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
        } finally { $fs.Dispose() }
        if (-not $ok) { [System.IO.File]::Delete($Path); return ("MiniDumpWriteDump failed: 0x" + $code.ToString('X8')) }
        return ''
    } catch { return ("no dump: " + $_.Exception.Message) }
}

# With PK_HARNESS_WATCHDOG_MINUTES set (CI: 2), a watchdog dumps, lists and kills
# this process when no assertion comes for that long (CI's longest gap is ~20 s).
$script:beatPath = $null
$watchdogMinutes = 0.0
if ($env:PK_HARNESS_WATCHDOG_MINUTES) {
    if (-not [double]::TryParse($env:PK_HARNESS_WATCHDOG_MINUTES, [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$watchdogMinutes) -or $watchdogMinutes -le 0) {
        Write-Host ("PK_HARNESS_WATCHDOG_MINUTES must be a number of minutes above 0, such as 2 or 0.5 (got '" + $env:PK_HARNESS_WATCHDOG_MINUTES + "'). Leave it unset for no watchdog.") -ForegroundColor Red
        exit 1
    }
    $script:beatPath = Join-Path $env:TEMP ('pk-harness-beat-' + $PID + '.txt')
    [System.IO.File]::WriteAllText($script:beatPath, '(none yet: the harness had just started)')
    $watchdogBody = @'
$harness = [System.Diagnostics.Process]::GetProcessById(PK_PID)
$beat = 'PK_BEAT'
$limit = [TimeSpan]::FromMinutes(PK_MINUTES)
function Write-WatchdogLine([string]$Text) { [Console]::Out.WriteLine('  ' + $Text); [Console]::Out.Flush() }
while (-not $harness.WaitForExit(5000)) {
    # The harness removes the file when it's done; a missing file reads as
    # written in 1601.
    $written = [System.IO.File]::GetLastWriteTimeUtc($beat)
    if ($written.Year -lt 2000 -or ([DateTime]::UtcNow - $written) -lt $limit) { continue }
    $last = '(unreadable)'
    try { $last = [System.IO.File]::ReadAllText($beat) } catch { }   # removed just now: the dump still matters more
    $dump = Join-Path 'PK_DUMPDIR' ('harness-' + $harness.Id + '.dmp')
    Write-WatchdogLine ('[FAIL] watchdog: no assertion for PK_MINUTES minute(s), so the harness is taken to have hung. The last one: ' + $last)
    Write-WatchdogLine ('watchdog: dumping the harness (PID ' + $harness.Id + ') to ' + $dump)
    $dumpError = Write-HarnessDump -Process $harness -Path $dump
    if ($dumpError) { Write-WatchdogLine ('watchdog: ' + $dumpError) }
    try {
        foreach ($c in @(Get-CimInstance Win32_Process -Filter ('ParentProcessId = ' + $harness.Id) -OperationTimeoutSec 30 -ErrorAction Stop)) {
            if ($c.ProcessId -ne $PID) { Write-WatchdogLine ('watchdog: it had running ' + $c.Name + ' (PID ' + $c.ProcessId + '): ' + $c.CommandLine) }
        }
    } catch { Write-WatchdogLine ("watchdog: its programs couldn't be listed: " + $_.Exception.Message) }
    Write-WatchdogLine 'watchdog: killing the harness and its tree'
    $null = & taskkill.exe /PID $harness.Id /T /F 2>&1
    $null = Remove-HarnessTemp 'PK_TEMP'
    exit 1
}
# Gone already, unless the harness was killed.
if ([System.IO.Directory]::Exists('PK_TEMP')) { $null = Remove-HarnessTemp 'PK_TEMP' }
'@
    $watchdogBody = $watchdogBody.Replace('PK_PID', [string]$PID).Replace('PK_BEAT', $script:beatPath.Replace("'", "''")).Replace('PK_TEMP', $harnessTemp.Replace("'", "''")).Replace('PK_MINUTES', $watchdogMinutes.ToString([System.Globalization.CultureInfo]::InvariantCulture)).Replace('PK_DUMPDIR', $harnessDumpDir.Replace("'", "''"))
    $watchdogScript = "function Write-HarnessDump {" + ${function:Write-HarnessDump}.ToString() + "}`nfunction Remove-HarnessTemp {" + ${function:Remove-HarnessTemp}.ToString() + "}`n" + $watchdogBody
    # The same console, no window: what it says lands in this run's output.
    $watchdogInfo = [System.Diagnostics.ProcessStartInfo]::new($selfExe, ('-NoProfile -ExecutionPolicy Bypass -EncodedCommand ' + [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($watchdogScript))))
    $watchdogInfo.UseShellExecute = $false
    $null = [System.Diagnostics.Process]::Start($watchdogInfo)
}

# A user function the workers share.
function Get-HarnessDouble {
    param([int]$Value)
    return ($Value * 2)
}

# What more than one section uses. A section's own helpers and setup stay in
# it; anything a second section needs goes here, so -Section can run either on
# its own (section BH checks that).
$cscExe = Join-Path $env:SystemRoot 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
# The same list is the Export-ModuleMember list at the end of ParallelKit.ps1;
# keep the two in step. The module's manifest is made from that one.
$publicFunctions = @('Set-PkMessageHandler', 'Write-PkMessage', 'Initialize-ParallelKit', 'Register-PkCancellationSource',
    'Unregister-PkCancellationSource', 'Reset-PkAbortState', 'Request-PkAbort', 'Test-PkAbortSignal', 'Test-PkCancelRequested',
    'Get-PkAbortTriggerLabel', 'Invoke-PkRun', 'ConvertTo-PkArgumentString', 'Start-PkProcess', 'Stop-PkProcessTree',
    'Wait-PkProcess', 'Complete-PkProcess', 'Invoke-PkProcessWithTimeout', 'Invoke-PkProcessDispatch', 'Invoke-PkProcessBatch',
    'Invoke-PkRunspaceBatch', 'Test-PkWorkerSafety')
# cmd exits at once, but the ping it starts with `start /b` keeps the output
# pipe open about 3 s longer.
$heldArgs = '/d /c echo before& start /b ping -n 4 127.0.0.1 >nul& echo after'

function Invoke-HarnessOneGroupDispatch {
    # One group, $JobCount jobs, with the given starter/finalize.
    param([scriptblock]$JobStarter, [scriptblock]$JobFinalize, [int]$JobCount = 1, [hashtable]$Done)
    $feed = @{ Given = $false }
    $count = $JobCount
    return Invoke-PkProcessDispatch -MaxConcurrent 2 -AbortTimeoutSeconds 2 -JobStarter $JobStarter -JobFinalize $JobFinalize `
        -GroupProvider { if ($feed.Given) { return $null }; $feed.Given = $true; return @{ Name = 'one' } }.GetNewClosure() `
        -JobBuilder { param($g) return @(1..$count | ForEach-Object { @{ FilePath = $cmdExe; Arguments = '/c exit 0' } }) }.GetNewClosure() `
        -GroupCompleteCallback { param($group) $Done.Groups++ }.GetNewClosure()
}

function Invoke-LimitGroup {
    # One group of jobs through the dispatcher. Logs each finalized job.
    param([hashtable[]]$Jobs, [hashtable]$Extra = @{})
    $log = [System.Collections.Generic.List[object]]::new()
    $feed = @{ Given = $false }
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $dispatchParams = @{
        MaxConcurrent = 6; AbortTimeoutSeconds = 30
        GroupProvider = { if ($feed.Given) { return $null }; $feed.Given = $true; return 'g' }.GetNewClosure()
        JobBuilder    = { param($g) return $Jobs }.GetNewClosure()
        JobFinalize   = {
            param($job, $q)
            $done = $null
            if ($job['Proc'] -is [System.Diagnostics.Process]) { $done = Complete-PkProcess -Job $job }
            $exit = $null
            if ($null -ne $done) { $exit = $done.ExitCode }
            $log.Add([pscustomobject]@{ Name = $job['Name']; TimedOut = $job['TimedOut']; ExitCode = $exit; At = $sw.Elapsed.TotalSeconds })
            if ($job['Retry'] -gt 0) { $job['Retry']--; $q.Enqueue($job) }
        }.GetNewClosure()
    }
    foreach ($k in $Extra.Keys) { $dispatchParams[$k] = $Extra[$k] }
    $result = $null
    $problem = $null
    try { $result = Invoke-PkProcessDispatch @dispatchParams } catch { $problem = [string]$_ }
    return @{ Log = $log; Result = $result; Problem = $problem; Secs = $sw.Elapsed.TotalSeconds }
}

# The pings a test started, told apart by their -n count.
function Get-LimitPing { param([int]$N) return @(Get-CimInstance Win32_Process -Filter "Name = 'PING.EXE'" | Where-Object { $_.CommandLine -like ("*-n " + $N + " 127.0.0.1*") }) }
function Get-LimitPingCount { param([int]$N) return @(Get-LimitPing $N).Count }
# The pings left after a kill. Ending a Job Object returns before Windows has
# torn its processes down, so a count taken at once can still see one: wait up
# to 5 s for them to go.
function Get-LimitPingLeft {
    param([int]$N)
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    do { $left = Get-LimitPingCount $N; if ($left -eq 0) { break }; Start-Sleep -Milliseconds 100 } while ($sw.Elapsed.TotalSeconds -lt 5)
    return $left
}
function Stop-StrayPings {
    param([int]$N)
    Get-LimitPing $N | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
}

function Get-StartMessageCount { param([string]$Like) return @($script:messages | Where-Object { $_.Message -like $Like }).Count }

# Held commands' pings carry -w 4321, so a section can find and kill its own.
function Stop-HarnessTaggedPings {
    foreach ($p in @(Get-CimInstance Win32_Process -Filter "Name='PING.EXE' AND CommandLine LIKE '%-w 4321 %'")) { Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue }
}
function New-HarnessHeldCommand([int]$Seconds, $Key) {
    return @{ FilePath = $cmdExe; Arguments = ('/d /c echo held& start /b ping -n ' + ($Seconds + 1) + ' -w 4321 127.0.0.1 >nul'); Key = $Key }
}

if (-not ([System.Management.Automation.PSTypeName]'PkHarnessJobProbe').Type) {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class PkHarnessJobProbe {
    [DllImport("kernel32.dll", SetLastError = true)] static extern IntPtr OpenProcess(uint access, bool inherit, int pid);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool IsProcessInJob(IntPtr process, IntPtr job, out bool result);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool CloseHandle(IntPtr h);
    // null when the process can't be opened (already gone).
    public static object InJob(int pid, IntPtr job) {
        IntPtr h = OpenProcess(0x1000, false, pid);   // PROCESS_QUERY_LIMITED_INFORMATION
        if (h == IntPtr.Zero) { return null; }
        try { bool r; if (!IsProcessInJob(h, job, out r)) { return null; } return r; }
        finally { CloseHandle(h); }
    }
}
'@
}

if (-not ([System.Management.Automation.PSTypeName]'PkHarnessProcSec').Type) {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Security.AccessControl;
using System.Security.Principal;
public static class PkHarnessProcSec {
    [DllImport("advapi32.dll")]
    static extern uint SetSecurityInfo(IntPtr handle, int objectType, uint securityInfo, IntPtr owner, IntPtr group, byte[] dacl, IntPtr sacl);
    // Everyone: everything but PROCESS_TERMINATE. Returns the Win32 error, 0 = done.
    public static uint DenyTerminate(IntPtr handle) {
        var everyone = new SecurityIdentifier(WellKnownSidType.WorldSid, null);
        var dacl = new RawAcl(2, 2);
        dacl.InsertAce(0, new CommonAce(AceFlags.None, AceQualifier.AccessAllowed, 0x1FFFFE, everyone, false, null));
        dacl.InsertAce(0, new CommonAce(AceFlags.None, AceQualifier.AccessDenied, 0x0001, everyone, false, null));
        byte[] bytes = new byte[dacl.BinaryLength];
        dacl.GetBinaryForm(bytes, 0);
        return SetSecurityInfo(handle, 6 /* SE_KERNEL_OBJECT */, 4 /* DACL_SECURITY_INFORMATION */, IntPtr.Zero, IntPtr.Zero, bytes, IntPtr.Zero);
    }
}
'@
}
function Protect-HarnessPingChild {
    # Waits for the ping that $Parent started and makes it refuse to be
    # terminated. Returns its Process, or $null if it couldn't.
    param([System.Diagnostics.Process]$Parent)
    $child = $null
    for ($i = 0; $i -lt 50 -and $null -eq $child; $i++) {
        Start-Sleep -Milliseconds 100
        $child = Get-CimInstance Win32_Process -Filter ("ParentProcessId = " + $Parent.Id + " AND Name = 'PING.EXE'")
    }
    if ($null -eq $child) { return $null }
    $childProc = [System.Diagnostics.Process]::GetProcessById([int]$child.ProcessId)
    if ([PkHarnessProcSec]::DenyTerminate($childProc.Handle) -ne 0) { return $null }
    return $childProc
}

# ==============================================================================
if (Test-HarnessSection 'A' "setup") {
$init = Initialize-ParallelKit
Test-Assert ($init.AbortHandler -eq $true)    "abort handler registers"
Test-Assert ($init.ChildProcessJob -eq $true) "child-process job object initializes"
# For PkHarnessJobProbe, in several sections. Here because A always runs, and
# the handle exists only once the Job Object has been set up.
$jobHandle = [PkChildProcessJob].GetField('_job', [System.Reflection.BindingFlags]'NonPublic,Static').GetValue($null)
$w = 0; $io = 0
[System.Threading.ThreadPool]::GetMinThreads([ref]$w, [ref]$io)
Test-Assert ($w -eq $poolMinBefore -and $io -eq $poolIoBefore) ("Initialize-ParallelKit leaves the thread pool's minimum alone (" + $w + "/" + $io + ", was " + $poolMinBefore + "/" + $poolIoBefore + ")")
Write-Host ""
}

# ==============================================================================
if (Test-HarnessSection 'B' "runspace jobs - results, concurrency cap, messages, shared functions") {
Reset-Harness
$track = @{ Cur = 0; Max = 0 }
$gate  = [object]::new()
$worker = {
    param([int]$Id, $Track, $Gate)
    [System.Threading.Monitor]::Enter($Gate)
    try { $Track.Cur++; if ($Track.Cur -gt $Track.Max) { $Track.Max = $Track.Cur } } finally { [System.Threading.Monitor]::Exit($Gate) }
    [System.Threading.Thread]::Sleep(300)
    [System.Threading.Monitor]::Enter($Gate)
    try { $Track.Cur-- } finally { [System.Threading.Monitor]::Exit($Gate) }
    Write-PkMessage ("worker " + $Id + " done")
    return @{ Id = $Id; Doubled = (Get-HarnessDouble -Value $Id) }
}
$jobs = New-JobList -Jobs @(1..8 | ForEach-Object { @{ Id = $_; Track = $track; Gate = $gate } })
$results = [System.Collections.Generic.List[hashtable]]::new()
$out = Invoke-PkRunspaceBatch -WorkerScript $worker -JobParams $jobs -MaxConcurrent 3 -SharedFunctionNames @('Get-HarnessDouble') `
    -ResultHandler { param($r) $results.Add($r) }.GetNewClosure() -CheckWorkerSafety
Test-Assert ($results.Count -eq 8) "all 8 jobs return a result"
$sum = 0; foreach ($r in $results) { $sum += $r.Doubled }
Test-Assert ($sum -eq 72) "the shared user function ran inside the workers (sum of doubles = 72)"
Test-Assert ($track.Max -le 3 -and $track.Max -ge 2) ("never more than MaxConcurrent workers at once (peak " + $track.Max + ")")
Test-Assert (@($script:messages | Where-Object { $_.Message -like 'worker * done' }).Count -eq 8) "all 8 worker messages reach the main-thread handler"
Test-Assert ($out.CrashedCount -eq 0 -and -not $out.Aborted -and $out.ForceStoppedCount -eq 0) "a clean run reports no crashes, no abort, nothing force-stopped"
Test-Assert ([PkState]::SourceCount -eq 0) "the run's own cancellation source is unregistered afterwards"
Write-Host ""
}

# ==============================================================================
if (Test-HarnessSection 'C' "runspace jobs - lazy provider, crash handling, bad input") {
Reset-Harness
$feed = @{ Next = 1 }
$provider = { if ($feed.Next -gt 5) { return $null }; $j = @{ Id = $feed.Next }; $feed.Next++; return $j }.GetNewClosure()
$results = [System.Collections.Generic.List[object]]::new()
$out = Invoke-PkRunspaceBatch -WorkerScript { param([int]$Id) return $Id } -NextJobProvider $provider -MaxConcurrent 2 `
    -ResultHandler { param($r) $results.Add($r) }.GetNewClosure()
Test-Assert ($results.Count -eq 5) "-NextJobProvider feeds jobs until it returns null"

$crashes = [System.Collections.Generic.List[object]]::new()
$results = [System.Collections.Generic.List[object]]::new()
$jobs = New-JobList -Jobs @(@{ Id = 1 }, @{ Id = 2 }, @{ Id = 3 })
$out = Invoke-PkRunspaceBatch -WorkerScript { param([int]$Id) if ($Id -eq 2) { throw "boom" }; return $Id } -JobParams $jobs -MaxConcurrent 2 `
    -ResultHandler { param($r) $results.Add($r) }.GetNewClosure() -JobCrashedHandler { param($e) $crashes.Add($e) }.GetNewClosure()
Test-Assert ($out.CrashedCount -eq 1 -and $crashes.Count -eq 1) "a worker that throws is counted and reported to -JobCrashedHandler"
Test-Assert ($results.Count -eq 2) "the other workers still return their results"
Test-Assert (@($script:messages | Where-Object { $_.Level -eq 'Error' -and $_.Message -like '*boom*' }).Count -eq 1) "the crash is reported as an Error message"

# Which job crashed: on the return object, and to a handler that asks for it.
$crashedProp = $out.PSObject.Properties['Crashed']   # read safely: strict mode throws on a missing property
Test-Assert ($null -ne $crashedProp -and @($crashedProp.Value).Count -eq 1 -and $crashedProp.Value[0].Job['Id'] -eq 2 -and $crashedProp.Value[0].Error -is [System.Management.Automation.ErrorRecord]) "the return object lists the crashed job and its error"
$crashWorker = { param([int]$Id) if ($Id -eq 2) { throw "boom" }; return $Id }
$seenJobs = [System.Collections.Generic.List[object]]::new()
$null = Invoke-PkRunspaceBatch -WorkerScript $crashWorker -JobParams $jobs -MaxConcurrent 2 -JobCrashedHandler { param($e, $job) $seenJobs.Add($job) }.GetNewClosure()
Test-Assert ($seenJobs.Count -eq 1 -and $null -ne $seenJobs[0] -and $seenJobs[0]['Id'] -eq 2) "a -JobCrashedHandler with a second parameter gets the job that crashed"
$seenArgs = @{ Count = -1; Id = $null }
$null = Invoke-PkRunspaceBatch -WorkerScript $crashWorker -JobParams $jobs -MaxConcurrent 2 -JobCrashedHandler { $seenArgs.Count = $args.Count; $seenArgs.Id = $args[1]['Id'] }.GetNewClosure()
Test-Assert ($seenArgs.Count -eq 2 -and $seenArgs.Id -eq 2) ("a -JobCrashedHandler with no param() gets the error and the job in `$args (count " + $seenArgs.Count + ")")
# One-parameter handlers that would throw on a second argument still work.
$advanced = @{ Calls = 0 }
$null = Invoke-PkRunspaceBatch -WorkerScript $crashWorker -JobParams $jobs -MaxConcurrent 2 -JobCrashedHandler { [CmdletBinding()] param($e) $advanced.Calls++ }.GetNewClosure()
Test-Assert ($advanced.Calls -eq 1) "a one-parameter [CmdletBinding()] -JobCrashedHandler is still called"
function Receive-HarnessCrash($e, $job) { $script:harnessCrashId = $job['Id'] }
$script:harnessCrashId = $null
$null = Invoke-PkRunspaceBatch -WorkerScript $crashWorker -JobParams $jobs -MaxConcurrent 2 -JobCrashedHandler ${function:Receive-HarnessCrash}
Test-Assert ($script:harnessCrashId -eq 2) "a function used as -JobCrashedHandler, with function f(`$e, `$job) parameters, gets the job"
# A handler that throws is reported, not swallowed.
Reset-Harness
$null = Invoke-PkRunspaceBatch -WorkerScript $crashWorker -JobParams $jobs -MaxConcurrent 2 -JobCrashedHandler { param($e) throw "handler bug" }
Test-Assert (@($script:messages | Where-Object { $_.Message -like '*-JobCrashedHandler threw*handler bug*' }).Count -eq 1) "a -JobCrashedHandler that throws is reported as a message"
# Workers that throw while an abort waits for them count as crashes too.
Reset-Harness
$poll = @{ Count = 0 }
$drainCrashes = [System.Collections.Generic.List[object]]::new()
$drainOut = Invoke-PkRunspaceBatch -MaxConcurrent 2 -JobParams (New-JobList -Jobs @(@{ Id = 1 }, @{ Id = 2 })) -WorkerScript {
    param([int]$Id)
    for ($i = 0; $i -lt 100; $i++) { if (Test-PkCancelRequested) { break }; [System.Threading.Thread]::Sleep(50) }
    [System.Threading.Thread]::Sleep(500)
    throw ("drain boom " + $Id)
} -PollCallback { $poll.Count++; if ($poll.Count -eq 3) { Request-PkAbort } }.GetNewClosure() -JobCrashedHandler { param($e, $job) $drainCrashes.Add($job['Id']) }.GetNewClosure()
$drainCrashedProp = $drainOut.PSObject.Properties['Crashed']
Test-Assert ($drainOut.Aborted -and $drainOut.CrashedCount -eq 2 -and $null -ne $drainCrashedProp -and @($drainCrashedProp.Value).Count -eq 2 -and $drainCrashes.Count -eq 2) ("workers that throw during an abort's drain are counted and reported (counted " + $drainOut.CrashedCount + ", handler calls " + $drainCrashes.Count + ")")
Reset-Harness

$threw = $false
try { $null = Invoke-PkRunspaceBatch -WorkerScript { param($Id) } -JobParams (New-JobList -Jobs @(@{ Id = 1 })) -MaxConcurrent 1 -SharedFunctionNames @('No-SuchFunction') } catch { $threw = ($_.ToString() -like "*No-SuchFunction*") }
Test-Assert $threw "an unknown -SharedFunctionNames entry fails up front with the name in the message"
$threw = $false
try { $null = Invoke-PkRunspaceBatch -WorkerScript { param($Id) } -JobParams (New-JobList -Jobs @(@{ Id = 1; Extra = 2 })) -MaxConcurrent 1 } catch { $threw = ($_.ToString() -like "*Extra*") }
Test-Assert $threw "a job key the worker doesn't declare fails with a clear message"
$emptyOut = Invoke-PkRunspaceBatch -WorkerScript { param($Id) } -JobParams ([System.Collections.Generic.List[hashtable]]::new()) -MaxConcurrent 1
Test-Assert ($emptyOut.CrashedCount -eq 0 -and -not $emptyOut.Aborted) "an empty job list returns immediately"
Write-Host ""
}

# ==============================================================================
if (Test-HarnessSection 'D' "runspace jobs - abort") {
Reset-Harness
# Cooperative workers: stop as soon as they see the cancel.
$worker = {
    param([int]$Id, $CancelToken)
    for ($i = 0; $i -lt 100; $i++) {
        if (Test-PkCancelRequested) { return @{ Id = $Id; Stopped = $true; TokenSeen = ($CancelToken -is [System.Threading.CancellationToken] -and $CancelToken.CanBeCanceled) } }
        [System.Threading.Thread]::Sleep(100)
    }
    return @{ Id = $Id; Stopped = $false }
}
$jobs = New-JobList -Jobs @(1..6 | ForEach-Object { @{ Id = $_ } })
$results = [System.Collections.Generic.List[hashtable]]::new()
$poll = @{ Count = 0 }
$sw = [System.Diagnostics.Stopwatch]::StartNew()
$out = Invoke-PkRunspaceBatch -WorkerScript $worker -JobParams $jobs -MaxConcurrent 2 `
    -ResultHandler { param($r) $results.Add($r) }.GetNewClosure() `
    -PollCallback { $poll.Count++; if ($poll.Count -eq 5) { Request-PkAbort } }.GetNewClosure()
$sw.Stop()
Test-Assert ($out.Aborted -eq $true) "an abort mid-run is reported as Aborted"
Test-Assert ($results.Count -eq 2) ("only the 2 in-flight workers ran; the other 4 never started (got " + $results.Count + ")")
Test-Assert (@($results | Where-Object { $_.Stopped }).Count -eq 2) "in-flight workers saw the cancel and stopped early"
Test-Assert (@($results | Where-Object { $_.TokenSeen }).Count -eq 2) "a declared `$CancelToken parameter receives the run's token"
Test-Assert ($out.ForceStoppedCount -eq 0) "cooperative workers are not force-stopped"
Test-Assert ($sw.Elapsed.TotalSeconds -lt 8) ("the run ends promptly after the abort (" + [int]$sw.Elapsed.TotalSeconds + "s)")
Test-Assert (@($script:messages | Where-Object { $_.Message -like '*Abort requested*' }).Count -eq 1) "the abort is announced exactly once"

# A worker that ignores the cancel gets force-stopped after the drain timeout.
Reset-Harness
$poll = @{ Count = 0 }
$sw = [System.Diagnostics.Stopwatch]::StartNew()
$out = Invoke-PkRunspaceBatch -WorkerScript { param([int]$Id) [System.Threading.Thread]::Sleep(6000); return $Id } `
    -JobParams (New-JobList -Jobs @(@{ Id = 1 }, @{ Id = 2 })) -MaxConcurrent 2 -AbortTimeoutSeconds 1 `
    -PollCallback { $poll.Count++; if ($poll.Count -eq 3) { Request-PkAbort } }.GetNewClosure()
$sw.Stop()
Test-Assert ($out.ForceStoppedCount -eq 2) "workers that ignore the cancel are force-stopped after the drain timeout"
Test-Assert (@($script:messages | Where-Object { $_.Message -like '*Force-stopping 2 job(s)*' }).Count -eq 1) "the force-stop is announced"
Test-Assert ($sw.Elapsed.TotalSeconds -lt 4) ("force-stopped workers are abandoned, not waited for (took " + [math]::Round($sw.Elapsed.TotalSeconds, 1) + "s; the workers sleep 6s)")
Write-Host ""
}

# ==============================================================================
if (Test-HarnessSection 'E' "single processes") {
Reset-Harness
$r = Invoke-PkProcessWithTimeout -FilePath $cmdExe -Arguments '/c echo hello& echo oops 1>&2& exit 3'
Test-Assert ($r.ExitCode -eq 3) "exit code is captured"
Test-Assert ($r.Stdout.Trim() -eq 'hello') "stdout is captured"
Test-Assert ($r.Stderr.Trim() -eq 'oops') "stderr is captured"
$threw = $false
$sw = [System.Diagnostics.Stopwatch]::StartNew()
try { $null = Invoke-PkProcessWithTimeout -FilePath $pingExe -Arguments '-n 30 127.0.0.1' -TimeoutMs 800 } catch { $threw = ($_.ToString() -like '*did not exit within*') }
$sw.Stop()
Test-Assert ($threw -and $sw.Elapsed.TotalSeconds -lt 6) "a process that overruns its time limit is killed and reported"
# A -TimeoutMs below 1 is refused before anything starts, not taken as a
# limit that's already used up.
foreach ($badMs in 0, -5) {
    $badMsError = $null
    try { $null = Invoke-PkProcessWithTimeout -FilePath $cmdExe -Arguments '/c exit 0' -TimeoutMs $badMs } catch { $badMsError = $_.ToString() }
    Test-Assert ($badMsError -like '*-TimeoutMs must be at least 1*') ("-TimeoutMs " + $badMs + " is refused with a clear message (error: " + $badMsError + ")")
}
$threw = $false
try { $null = Start-PkProcess -FilePath 'C:\no\such\program.exe' } catch { $threw = ($_.ToString() -like "*could not start*") }
Test-Assert $threw "a program that can't be started throws a clear error (not a silent null)"
$j = Start-PkProcess -FilePath $cmdExe -Arguments '/c exit 0'
$null = Wait-PkProcess -Process $j.Proc -TimeoutMs 5000
$assignWhy = $null
Test-Assert ([PkChildProcessJob]::Assign($j.Proc, [ref]$assignWhy) -or $j.Proc.HasExited) "started processes are tied to the job object"
$j.Proc.Dispose()

# ConvertTo-PkArgumentString: exact output for the tricky cases, then a
# round trip through a real program that prints each argument it received.
Test-Assert ((ConvertTo-PkArgumentString @('plain', 'two words', '')) -eq 'plain "two words" ""') "arguments with spaces are quoted, empty ones become `"`""
Test-Assert ((ConvertTo-PkArgumentString @('C:\dir with space\')) -eq '"C:\dir with space\\"') "a trailing backslash is doubled inside quotes"
Test-Assert ((ConvertTo-PkArgumentString @('say "hi"', 'a\"b')) -eq '"say \"hi\"" "a\\\"b"') "quotes are escaped, and backslashes before them doubled"
Test-Assert ((ConvertTo-PkArgumentString @('C:\no\spaces\')) -eq 'C:\no\spaces\') "an argument that needs no quotes is left alone"
# Built with the .NET Framework's csc.exe (on every Windows machine) rather
# than Add-Type, which can't build an .exe under PowerShell 7.
$argvExe = Join-Path $env:TEMP ("pk-argv-" + [guid]::NewGuid().ToString("N") + ".exe")
$argvSrc = [System.IO.Path]::ChangeExtension($argvExe, '.cs')
[System.IO.File]::WriteAllText($argvSrc, 'public static class PkArgv { public static void Main(string[] args) { foreach (string a in args) { System.Console.WriteLine("[" + a + "]"); } } }')
$csc = $null
try { $csc = Invoke-PkProcessWithTimeout -FilePath $cscExe -Arguments (ConvertTo-PkArgumentString @('/nologo', ('/out:' + $argvExe), $argvSrc)) } catch { Write-Host "  csc.exe failed to run: $_" }
[System.IO.File]::Delete($argvSrc)
$compiled = ($null -ne $csc -and $csc.ExitCode -eq 0 -and [System.IO.File]::Exists($argvExe))
Test-Assert $compiled "the argument-printing test program compiles"
if ($compiled) {
    $tricky = @('plain', 'two words', '', 'C:\dir with space\', 'say "hi"', 'a\"b', 'tab	here', 'x\\y', '\\server\share\')
    $r = Invoke-PkProcessWithTimeout -FilePath $argvExe -Arguments (ConvertTo-PkArgumentString $tricky)
    $received = @(([string]$r.Stdout).Split([string[]]@("`r`n"), [System.StringSplitOptions]::RemoveEmptyEntries))
    $expected = @($tricky | ForEach-Object { "[" + $_ + "]" })
    Test-Assert (($received -join '|') -eq ($expected -join '|')) ("a program receives exactly the arguments given (got " + ($received -join ' ') + ")")
    try { [System.IO.File]::Delete($argvExe) } catch { }  # temp file only; best effort
}

# -OutputEncoding: a program that writes UTF-8 bytes comes back intact when
# told so, and garbled when decoded as code page 437 (a default console).
$u8Exe = Join-Path $env:TEMP ("pk-u8-" + [guid]::NewGuid().ToString("N") + ".exe")
$u8Src = [System.IO.Path]::ChangeExtension($u8Exe, '.cs')
[System.IO.File]::WriteAllText($u8Src, 'public static class PkU8 { public static void Main() { string t = new string(new char[] { (char)0x63, (char)0x61, (char)0x66, (char)0xE9, (char)0x20, (char)0x65E5, (char)0x672C, (char)0x8A9E }); byte[] b = new System.Text.UTF8Encoding(false).GetBytes(t); var o = System.Console.OpenStandardOutput(); o.Write(b, 0, b.Length); o.Flush(); var e = System.Console.OpenStandardError(); e.Write(b, 0, b.Length); e.Flush(); } }')
$csc = $null
try { $csc = Invoke-PkProcessWithTimeout -FilePath $cscExe -Arguments (ConvertTo-PkArgumentString @('/nologo', ('/out:' + $u8Exe), $u8Src)) } catch { Write-Host "  csc.exe failed to run: $_" }
[System.IO.File]::Delete($u8Src)
$compiled = ($null -ne $csc -and $csc.ExitCode -eq 0 -and [System.IO.File]::Exists($u8Exe))
Test-Assert $compiled "the UTF-8 test program compiles"
if ($compiled) {
    $u8Text = 'caf' + [char]0xE9 + ' ' + [char]0x65E5 + [char]0x672C + [char]0x8A9E
    $r = Invoke-PkProcessWithTimeout -FilePath $u8Exe -OutputEncoding 'utf-8'
    $codes = { param($s) (([string]$s).ToCharArray() | ForEach-Object { '{0:X4}' -f [int]$_ }) -join ' ' }
    Test-Assert ($r.Stdout -eq $u8Text -and $r.Stderr -eq $u8Text) ("-OutputEncoding 'utf-8' decodes a program's UTF-8 output, stdout and stderr (got " + (& $codes $r.Stdout) + " / " + (& $codes $r.Stderr) + ")")
    $r = Invoke-PkProcessWithTimeout -FilePath $u8Exe -OutputEncoding 437
    Test-Assert ($r.Stdout -ne $u8Text) "and decoding it as code page 437 garbles it, so the option really takes effect"
    $batch = Invoke-PkProcessBatch -OutputEncoding 'utf8' -Commands @(@{ FilePath = $u8Exe; Name = 'default' }, @{ FilePath = $u8Exe; Name = 'own'; OutputEncoding = 437 })
    $byName = @{}; foreach ($br in $batch.Results) { $byName[$br.Command['Name']] = $br.Stdout }
    Test-Assert ($byName['default'] -eq $u8Text -and $byName['own'] -ne $u8Text) "batch: -OutputEncoding applies to every command, and a command's own OutputEncoding key overrides it"
    try { [System.IO.File]::Delete($u8Exe) } catch { }  # temp file only; best effort
}
Test-Assert ((& (Get-Module ParallelKit) Resolve-PkEncoding -Encoding '437').CodePage -eq 437) "a code page given as text ('437') is accepted"
# -OutputEncoding mustn't replace PowerShell's own $OutputEncoding inside the
# caller's callbacks.
$seen = @{ Value = 'unset' }
$null = Invoke-PkProcessBatch -OutputEncoding 'utf-8' -Commands @(@{ FilePath = $cmdExe; Arguments = '/c exit 0' }) -OnComplete { param($c, $r) $seen.Value = $OutputEncoding }.GetNewClosure()
Test-Assert ($seen.Value -is [System.Text.Encoding]) ("inside -OnComplete, `$OutputEncoding is still PowerShell's own (got [" + $seen.Value + "])")
$seen.Value = 'unset'
$null = Invoke-PkProcessBatch -Commands @(@{ FilePath = $cmdExe; Arguments = '/c exit 0' }) -OnComplete { param($c, $r) $seen.Value = $OutputEncoding }
Test-Assert ($seen.Value -is [System.Text.Encoding]) ("and in an -OnComplete without .GetNewClosure() too (got [" + $seen.Value + "])")
$threw = $false
try { $null = Invoke-PkProcessBatch -OutputEncoding 'no-such-encoding' -Commands @(@{ FilePath = $cmdExe; Arguments = '/c exit 0' }) } catch { $threw = ($_.ToString() -like "*'no-such-encoding' isn't an encoding*") }
Test-Assert $threw "an unknown -OutputEncoding fails the call with a clear message"
Write-Host ""
}

# ==============================================================================
if (Test-HarnessSection 'F' "process batch") {
Reset-Harness
$commands = @(0..5 | ForEach-Object { @{ FilePath = $cmdExe; Arguments = ('/c echo item' + $_ + '& exit ' + $_); Tag = $_ } })
$commands += @{ FilePath = 'C:\no\such\program.exe'; Arguments = ''; Tag = 99 }
$seen = [System.Collections.Generic.List[int]]::new()
$batch = Invoke-PkProcessBatch -Commands $commands -MaxConcurrent 3 -OnComplete { param($c, $r) $seen.Add($c.Tag) }.GetNewClosure()
Test-Assert ($batch.Results.Count -eq 7) "every command gets a result"
$byTag = @{}; foreach ($r in $batch.Results) { $byTag[$r.Command.Tag] = $r }
Test-Assert ($byTag[4].ExitCode -eq 4 -and $byTag[4].Stdout.Trim() -eq 'item4') "each result carries its own command, exit code and output"
Test-Assert ($null -eq $byTag[99].ExitCode -and $byTag[99].StartError) "a command that can't start is reported, not dropped"
Test-Assert ($seen.Count -eq 6) "-OnComplete fires for each command that ran"
Test-Assert (-not $batch.Aborted) "a clean batch is not marked aborted"
$wd = Invoke-PkProcessBatch -Commands @(@{ FilePath = $cmdExe; Arguments = '/c cd'; WorkingDirectory = $env:SystemRoot }) -MaxConcurrent 1
Test-Assert ($wd.Results[0].Stdout.Trim() -ieq $env:SystemRoot) "a command's WorkingDirectory is honored"
# A foreach over nothing yields $null, not an empty array - the usual way to build the list when no files match.
$noCommands = foreach ($x in @()) { @{ FilePath = $cmdExe; Arguments = '/c exit 0' } }
$emptyBatch = $null
try { $emptyBatch = Invoke-PkProcessBatch -Commands $noCommands -MaxConcurrent 2 } catch { Write-Host "  empty batch threw: $_" }
Test-Assert ($null -ne $emptyBatch -and $emptyBatch.Results.Count -eq 0 -and -not $emptyBatch.Aborted) "a batch given `$null (an empty foreach) returns no results"
Write-Host ""
}

# ==============================================================================
if (Test-HarnessSection 'G' "process dispatch - groups, limits, retries") {
Reset-Harness
# 4 groups: 3 jobs, 0 jobs, 2 jobs, 1 job (which is retried once).
$groupDefs = @(
    @{ Name = 'g1'; Count = 3 }, @{ Name = 'g2'; Count = 0 }, @{ Name = 'g3'; Count = 2 }, @{ Name = 'g4'; Count = 1; Retry = $true }
)
$feed = @{ Index = 0 }
$track = @{ Max = 0; Finalized = 0; Retried = 0 }
$completed = [System.Collections.Generic.List[string]]::new()
$dispatch = Invoke-PkProcessDispatch -MaxConcurrent 2 -MaxQueueAhead 2 `
    -GroupProvider { if ($feed.Index -ge $groupDefs.Count) { return $null }; $g = $groupDefs[$feed.Index]; $feed.Index++; return $g }.GetNewClosure() `
    -JobBuilder {
        param($group)
        $jobs = [System.Collections.Generic.List[hashtable]]::new()
        for ($i = 0; $i -lt $group.Count; $i++) { $jobs.Add(@{ FilePath = $pingExe; Arguments = '-n 2 127.0.0.1'; Retry = [bool]$group.Retry }) }
        return $jobs
    }.GetNewClosure() `
    -PollCallback { param($running) if ($running.Count -gt $track.Max) { $track.Max = $running.Count } }.GetNewClosure() `
    -JobFinalize {
        param($job, $pending)
        $r = Complete-PkProcess -Job $job
        if ($job.Retry) {
            $track.Retried++
            $pending.Enqueue(@{ FilePath = $pingExe; Arguments = '-n 1 127.0.0.1'; Retry = $false; GroupKey = $job.GroupKey })
            return @{ Requeued = $true }
        }
        $track.Finalized++
        return @{ Success = ($r.ExitCode -eq 0) }
    }.GetNewClosure() `
    -GroupCompleteCallback { param($group) $completed.Add($group.Name) }.GetNewClosure()
Test-Assert ($track.Finalized -eq 6) ("all 6 jobs are finalized, the retried one once (got " + $track.Finalized + ")")
Test-Assert ($track.Retried -eq 1) "a job that returns Requeued is run again"
Test-Assert ($track.Max -eq 2) ("never more than MaxConcurrent processes at once (peak " + $track.Max + ")")
Test-Assert ($completed.Count -eq 4 -and ($completed -contains 'g2')) "every group completes, including the zero-job one"
Test-Assert ($completed.IndexOf('g4') -eq 3) "a group with a requeued job completes only after the retry finishes"
Test-Assert ($dispatch.GroupResults.Count -eq 4 -and -not $dispatch.Aborted) "one result per group, not aborted"
Test-Assert ([PkState]::SourceCount -eq 0) "the dispatcher's own cancellation source is unregistered afterwards"

# A job that can't start is counted and its group still completes.
Reset-Harness
$feed = @{ Given = $false }
$completed = [System.Collections.Generic.List[string]]::new()
$dispatch = Invoke-PkProcessDispatch -MaxConcurrent 2 `
    -GroupProvider { if ($feed.Given) { return $null }; $feed.Given = $true; return @{ Name = 'bad' } }.GetNewClosure() `
    -JobBuilder { param($g) return @(@{ FilePath = 'C:\no\such\program.exe'; Arguments = '' }, @{ FilePath = $cmdExe; Arguments = '/c exit 0' }) }.GetNewClosure() `
    -JobFinalize { param($job, $pending) $null = Complete-PkProcess -Job $job } `
    -GroupCompleteCallback { param($group) $completed.Add($group.Name) }.GetNewClosure()
Test-Assert ($dispatch.JobStarterFailedCount -eq 1) "a job that fails to start is counted"
Test-Assert ($completed.Count -eq 1) "its group still completes once the other job finishes"
Test-Assert (@($script:messages | Where-Object { $_.Level -eq 'Error' -and $_.Message -like '*JobStarter failed*' }).Count -eq 1) "the start failure is reported as an Error message"

foreach ($bad in @(0, -1, 'x')) {
    $threw = $false
    try { $null = Invoke-PkProcessDispatch -MaxConcurrent $bad -GroupProvider { return $null } -JobBuilder { param($g) } -JobFinalize { param($j, $p) } } catch { $threw = ($_.ToString() -like '*-MaxConcurrent must be*') }
    Test-Assert $threw ("-MaxConcurrent '" + $bad + "' is refused up front instead of spinning forever")
}
$threw = $false
try { $null = Invoke-PkProcessDispatch -MaxConcurrent 1 -MaxQueueAhead 0 -GroupProvider { return $null } -JobBuilder { param($g) } -JobFinalize { param($j, $p) } } catch { $threw = ($_.ToString() -like '*-MaxQueueAhead must be*') }
Test-Assert $threw "-MaxQueueAhead 0 is refused up front"

# Zero-job groups hold their queue-ahead slot until released.
Reset-Harness
$feed = @{ Index = 0 }
$released = [System.Collections.Generic.HashSet[int]]::new()
$pulledAtFirstRelease = @{ Value = -1 }
$ticks = @{ Count = 0 }
$dispatch = Invoke-PkProcessDispatch -MaxConcurrent 1 -MaxQueueAhead 2 `
    -GroupProvider { if ($feed.Index -ge 6) { return $null }; $g = @{ Id = $feed.Index }; $feed.Index++; return $g }.GetNewClosure() `
    -JobBuilder { param($g) return @() } `
    -JobFinalize { param($job, $pending) } `
    -GroupReleaseCheck { param($g) return $released.Contains($g.Id) }.GetNewClosure() `
    -PollCallback {
        param($running)
        $ticks.Count++
        if ($ticks.Count -eq 4) { $pulledAtFirstRelease.Value = $feed.Index }
        if ($ticks.Count -ge 4) { for ($i = 0; $i -lt 6; $i++) { $null = $released.Add($i) } }
    }.GetNewClosure()
Test-Assert ($pulledAtFirstRelease.Value -eq 2) ("with -GroupReleaseCheck, zero-job groups can't run ahead of MaxQueueAhead (pulled " + $pulledAtFirstRelease.Value + " before release)")
Test-Assert ($dispatch.GroupResults.Count -eq 6) "all groups complete once released"
Write-Host ""
}

# ==============================================================================
if (Test-HarnessSection 'H' "process dispatch - abort") {
Reset-Harness
$feed = @{ Given = $false }
$cleaned = @{ Count = 0 }
$ticks = @{ Count = 0 }
$sw = [System.Diagnostics.Stopwatch]::StartNew()
$dispatch = Invoke-PkProcessDispatch -MaxConcurrent 2 -AbortTimeoutSeconds 1 `
    -GroupProvider { if ($feed.Given) { return $null }; $feed.Given = $true; return @{ Name = 'slow' } }.GetNewClosure() `
    -JobBuilder { param($g) return @(1..5 | ForEach-Object { @{ FilePath = $pingExe; Arguments = '-n 30 127.0.0.1' } }) }.GetNewClosure() `
    -JobFinalize { param($job, $pending) $null = Complete-PkProcess -Job $job } `
    -JobAbortCleanup { param($job) $cleaned.Count++ }.GetNewClosure() `
    -PollCallback { param($running) $ticks.Count++; if ($ticks.Count -eq 6) { Request-PkAbort } }.GetNewClosure()
$sw.Stop()
Test-Assert ($dispatch.Aborted) "an abort mid-dispatch is reported as Aborted"
Test-Assert ($dispatch.ForceKilledCount -eq 2) "the 2 running processes are force-killed after the abort timeout"
Test-Assert ($cleaned.Count -eq 5) ("-JobAbortCleanup runs for killed AND never-started jobs (got " + $cleaned.Count + ")")
Test-Assert ($dispatch -is [System.Management.Automation.PSCustomObject]) "the dispatcher returns exactly one result object, even on the force-kill path"
Test-Assert ($dispatch.GroupResults.Count -eq 1 -and $dispatch.GroupResults[0].Aborted) "the unfinished group is reported as aborted"
Test-Assert ($sw.Elapsed.TotalSeconds -lt 15) ("the dispatcher returns promptly (" + [int]$sw.Elapsed.TotalSeconds + "s), not after 30s of ping")
Write-Host ""
}

# ==============================================================================
if (Test-HarnessSection 'I' "dispatchers inside workers, sharing one process budget") {
Reset-Harness
# Two "engines", each its own runspace running its own dispatcher, both
# drawing on one shared SemaphoreSlim of 2.
$budget = [System.Threading.SemaphoreSlim]::new(2, 2)
$engine = {
    param([string]$Name, [System.Threading.SemaphoreSlim]$Budget, [string]$PingExe, $Peak)
    $feed = @{ Index = 0 }
    $done = @{ Count = 0 }
    $dispatch = Invoke-PkProcessDispatch -MaxConcurrent $Budget `
        -GroupProvider { if ($feed.Index -ge 2) { return $null }; $feed.Index++; return @{ Id = $feed.Index } }.GetNewClosure() `
        -JobBuilder { param($g) return @(@{ FilePath = $PingExe; Arguments = '-n 2 127.0.0.1' }, @{ FilePath = $PingExe; Arguments = '-n 2 127.0.0.1' }) }.GetNewClosure() `
        -PollCallback { param($running) $inUse = 2 - $Budget.CurrentCount; if ($inUse -gt $Peak.Max) { $Peak.Max = $inUse } }.GetNewClosure() `
        -JobFinalize { param($job, $pending) $r = Complete-PkProcess -Job $job; if ($r.ExitCode -eq 0) { $done.Count++ } }.GetNewClosure()
    Write-PkMessage ("engine " + $Name + " finished " + $done.Count)
    return @{ Name = $Name; Done = $done.Count; Aborted = $dispatch.Aborted }
}
$peak = @{ Max = 0 }
$results = [System.Collections.Generic.List[hashtable]]::new()
$jobs = New-JobList -Jobs @(@{ Name = 'A'; Budget = $budget; PingExe = $pingExe; Peak = $peak }, @{ Name = 'B'; Budget = $budget; PingExe = $pingExe; Peak = $peak })
$out = Invoke-PkRunspaceBatch -WorkerScript $engine -JobParams $jobs -MaxConcurrent 2 -ResultHandler { param($r) $results.Add($r) }.GetNewClosure() -CheckWorkerSafety
Test-Assert ($out.CrashedCount -eq 0) "dispatchers run inside worker runspaces without crashing"
$total = 0; foreach ($r in $results) { $total += $r.Done }
Test-Assert ($total -eq 8) ("both engines finish all their processes (8 total, got " + $total + ")")
Test-Assert ($peak.Max -le 2) ("the shared budget is never exceeded across both engines (peak " + $peak.Max + ")")
Test-Assert ($budget.CurrentCount -eq 2) "every budget slot is handed back"
Test-Assert (@($script:messages | Where-Object { $_.Message -like 'engine * finished 4' }).Count -eq 2) "messages written inside the engines reach the main thread"
$budget.Dispose()
Write-Host ""

# ==============================================================================
# Many threads registering/unregistering cancellation sources at once.
$churn = {
    param([int]$Id)
    for ($i = 0; $i -lt 300; $i++) {
        $c = [System.Threading.CancellationTokenSource]::new()
        Register-PkCancellationSource -Cts $c
        Unregister-PkCancellationSource -Cts $c
        $c.Dispose()
    }
    return $Id
}
$before = [PkState]::SourceCount
$churnOut = Invoke-PkRunspaceBatch -WorkerScript $churn -JobParams (New-JobList -Jobs @(1..6 | ForEach-Object { @{ Id = $_ } })) -MaxConcurrent 6
Test-Assert ($churnOut.CrashedCount -eq 0 -and [PkState]::SourceCount -eq $before) "cancellation sources can be registered and unregistered from 6 workers at once"
Write-Host ""
}

# ==============================================================================
if (Test-HarnessSection 'J' "Invoke-PkRun bracket") {
Reset-Harness
$inside = @{ RunActive = $false }
$value = Invoke-PkRun -ScriptBlock { $inside.RunActive = [PkConsoleCtrl]::RunActive; return 42 }.GetNewClosure()
Test-Assert ($inside.RunActive -eq $true) "the handler is armed while the run's scriptblock executes"
Test-Assert ([PkConsoleCtrl]::RunActive -eq $false) "and disarmed afterwards"
Test-Assert ($value -eq 42) "the scriptblock's output passes through"
Test-Assert ([PkConsoleCtrl]::DrainComplete.IsSet) "the drain is marked complete on the way out"
$threw = $false
try { Invoke-PkRun -ScriptBlock { throw "inner" } } catch { $threw = $true }
Test-Assert ($threw -and [PkConsoleCtrl]::RunActive -eq $false) "an exception still disarms the handler"
# Nested runs: the inner one must not disarm or reset the outer one.
$nested = @{ AfterInner = $false; AbortKept = $false; Inner = 0 }
Invoke-PkRun -ScriptBlock {
    Request-PkAbort
    $nested.Inner = Invoke-PkRun -ScriptBlock { return 7 }
    $nested.AfterInner = [PkConsoleCtrl]::RunActive
    $nested.AbortKept  = [PkConsoleCtrl]::AbortRequested
}.GetNewClosure()
Test-Assert ($nested.Inner -eq 7) "a nested Invoke-PkRun still runs its scriptblock and passes its output through"
Test-Assert ($nested.AfterInner -eq $true) "the outer run stays armed after a nested run ends"
Test-Assert ($nested.AbortKept -eq $true) "a nested run does not wipe the outer run's abort state"
Test-Assert ([PkConsoleCtrl]::RunActive -eq $false) "the outer run still disarms at its own end"
# A stale abort from a previous run must not leak into the next one.
Request-PkAbort
$null = Test-PkAbortSignal
$leaked = Invoke-PkRun -ScriptBlock { return (Test-PkAbortSignal) }
Test-Assert ($leaked -eq $false) "each run starts with a clean abort state"
Write-Host ""

# Every public function has Get-Help help: a synopsis, and a description for
# each of its parameters.
$helpGaps = foreach ($fn in $publicFunctions) {
    $help = Get-Help -Name $fn -Full
    if ([string]::IsNullOrWhiteSpace([string]$help.Synopsis) -or ([string]$help.Synopsis).Trim().StartsWith($fn)) { $fn + ': no synopsis' }
    foreach ($p in (Get-Command -Name $fn).Parameters.Keys) {
        if ($p -in [System.Management.Automation.PSCmdlet]::CommonParameters) { continue }
        $ph = @($help.parameters.parameter | Where-Object { $_.name -eq $p })
        $desc = ''
        if ($ph.Count -gt 0 -and $null -ne $ph[0].PSObject.Properties['description']) { $desc = ($ph[0].description | ForEach-Object { $_.Text }) -join '' }
        if ([string]::IsNullOrWhiteSpace($desc)) { $fn + ' -' + $p }
    }
}
Test-Assert (@($helpGaps).Count -eq 0) ("every public function has Get-Help help for itself and each parameter (missing: " + (@($helpGaps) -join ', ') + ")")
}

# ==============================================================================
if (Test-HarnessSection 'K' "worker-safety check") {
Reset-Harness
function Get-HarnessUnsafeState { return $script:someState }
function Get-HarnessUsesCmdlet  { return (Get-Date) }
function Get-HarnessCallsOther  { return (Get-HarnessDouble -Value 2) }
function Get-HarnessDelegate    { return [Func[int]]{ 1 } }
function Get-HarnessIgnored     { return $script:someState }  # pk:ignore

$f = Test-PkWorkerSafety -WorkerScript { param($Id) return (Get-HarnessDouble -Value $Id) } -SharedFunctionNames @('Get-HarnessDouble')
Test-Assert ($f.Count -eq 0) "clean worker code produces no findings"
$f = Test-PkWorkerSafety -WorkerScript { param($Id) return (Get-HarnessDouble -Value $Id) }
Test-Assert ($f.Count -eq 1 -and $f[0].Rule -eq 'MissingFunction') "a worker calling an unshared function is flagged"
$f = Test-PkWorkerSafety -WorkerScript { param($Id) Get-HarnessCallsOther } -SharedFunctionNames @('Get-HarnessCallsOther')
Test-Assert ($f.Count -eq 1 -and $f[0].Rule -eq 'MissingFunction' -and $f[0].Where -eq 'function Get-HarnessCallsOther') "a shared function calling an unshared one is flagged"
$f = Test-PkWorkerSafety -WorkerScript { param($Id) Get-HarnessUnsafeState } -SharedFunctionNames @('Get-HarnessUnsafeState')
Test-Assert ($f.Count -eq 1 -and $f[0].Rule -eq 'ScriptVariable') "a shared function using `$script: is flagged"
$f = Test-PkWorkerSafety -WorkerScript { param($Id) $script:top = 1; $sb = { $script:nested = 2 } }
Test-Assert ($f.Count -eq 1 -and $f[0].Rule -eq 'ScriptVariable') "in the worker body, only `$script: inside a nested scriptblock is flagged"
$f = Test-PkWorkerSafety -WorkerScript { param($Id) Start-Sleep -Milliseconds 5; @(1, 2) | Where-Object { $_ -gt 1 } | ForEach-Object { $_ }; Get-HarnessUsesCmdlet } -SharedFunctionNames @('Get-HarnessUsesCmdlet')
Test-Assert ($f.Count -eq 0) ("cmdlets, including ones that take a scriptblock, pass the check in the worker body and in shared functions (got " + $f.Count + " finding(s))")
$f = Test-PkWorkerSafety -WorkerScript { param($Id) Get-HarnessDelegate } -SharedFunctionNames @('Get-HarnessDelegate')
Test-Assert ($f.Count -eq 1 -and $f[0].Rule -eq 'DelegateCast') "a scriptblock-to-delegate cast is flagged"
$f = Test-PkWorkerSafety -WorkerScript { param($Id) Get-HarnessIgnored } -SharedFunctionNames @('Get-HarnessIgnored')
Test-Assert ($f.Count -eq 0) "'# pk:ignore' on the line accepts a finding"
$f = Test-PkWorkerSafety -WorkerScript { param($Id) Write-PkMessage "x"; if (Test-PkCancelRequested) { return }; $null = Start-PkProcess -FilePath 'x' }
Test-Assert ($f.Count -eq 0) "the kit's own worker functions never need listing"
$threw = $false
try { $null = Invoke-PkRunspaceBatch -WorkerScript { param($Id) $null = [Func[int]]{ 1 } } -JobParams (New-JobList -Jobs @(@{ Id = 1 })) -MaxConcurrent 1 -CheckWorkerSafety } catch { $threw = ($_.ToString() -like '*Func*') }
Test-Assert $threw "-CheckWorkerSafety refuses to launch unsafe worker code, naming the problem"
$threw = $false
try { $null = Invoke-PkRunspaceBatch -WorkerScript { param($Id) $null = [Func[int]]{ 1 } } -JobParams (New-JobList -Jobs @(@{ Id = 1 })) -MaxConcurrent 1 } catch { $threw = ($_.ToString() -like '*Func*') }
Test-Assert $threw "the worker-safety check runs without being asked"
$out = $null
try { $out = Invoke-PkRunspaceBatch -WorkerScript { param($Id) $null = [Func[int]]{ 1 } } -JobParams (New-JobList -Jobs @(@{ Id = 1 })) -MaxConcurrent 1 -CheckWorkerSafety:$false } catch { Write-Host "  opt-out threw: $_" }
Test-Assert ($null -ne $out -and $out.CrashedCount -eq 0) "-CheckWorkerSafety:`$false turns the check off"
$results = [System.Collections.Generic.List[object]]::new()
$out = Invoke-PkRunspaceBatch -WorkerScript { param($Id) return @(1, 2, 3) | Where-Object { $_ -gt 1 } | Measure-Object -Sum | ForEach-Object { $_.Sum + $Id } } `
    -JobParams (New-JobList -Jobs @(@{ Id = 10 }, @{ Id = 20 })) -MaxConcurrent 2 -ResultHandler { param($r) $results.Add($r) }.GetNewClosure()
Test-Assert ($out.CrashedCount -eq 0 -and (@($results | Sort-Object) -join ',') -eq '15,25') "workers can run cmdlets, including ones that take a scriptblock"
$results = [System.Collections.Generic.List[object]]::new()
$out = Invoke-PkRunspaceBatch -WorkerScript { param($Path) return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash } `
    -JobParams (New-JobList -Jobs @(@{ Path = $cmdExe })) -MaxConcurrent 1 -ResultHandler { param($r) $results.Add($r) }.GetNewClosure()
Test-Assert ($out.CrashedCount -eq 0 -and $results.Count -eq 1 -and $results[0] -eq (Get-FileHash -LiteralPath $cmdExe -Algorithm SHA256).Hash) "a function from a module (Get-FileHash) needn't be shared, and autoloads in the worker"

# New-Object passes a scriptblock to a constructor, as ::new() does.
$noSeen = [ordered]@{
    'written in the call' = { param($Id) $z = New-Object System.Lazy[object] ({ 1 }) }
    'in a variable'       = { param($Id) $sb = { 1 }; $z = New-Object -TypeName 'System.Lazy[object]' -ArgumentList $sb }
    'in a list'           = { param($Id) $z = Microsoft.PowerShell.Utility\New-Object System.Lazy[object] -Arg:@({ 1 }, $true) }
    'in a list in @()'    = { param($Id) $z = New-Object System.Lazy[object] @(@({ 1 }, $true)) }
}
$noMissed = @(foreach ($k in $noSeen.Keys) { if (((Test-PkWorkerSafety -WorkerScript $noSeen[$k]) | ForEach-Object { $_.Rule }) -ne 'DelegateCast') { $k } })
$f = Test-PkWorkerSafety -WorkerScript {
    param($Id)
    $sb = { 1 }
    $a = New-Object System.Collections.ArrayList; $null = $a.Add($sb)
    $b = New-Object psobject -Property @{ Run = $sb }
    $c = New-Object System.Lazy[object] ({ 1 })   # pk:ignore
    $d = New-Object System.Collections.Generic.List[object] (,@($sb))
    $e = New-Object -TypeName System.Collections.ArrayList -ArgumentList (,@({ 1 }, { 2 }))
}
Test-Assert ($noMissed.Count -eq 0 -and $f.Count -eq 0) ("a scriptblock passed to New-Object is flagged, but not one in -Property, in a list passed as one argument or behind pk:ignore (missed: " + ($noMissed -join ', ') + "; flagged: " + (@($f | ForEach-Object { $_.Text }) -join '; ') + ")")

# Module\Function: a worker loads the module by that name, so one imported by
# path fails there even with the function shared.
$mqDir = Join-Path $env:TEMP ("pk-harness-mq-" + $PID)
$null = New-Item -ItemType Directory -Force -Path (Join-Path $mqDir 'path\PkHarnessByPath'), (Join-Path $mqDir 'named\PkHarnessByName')
$mqPath = Join-Path $mqDir 'path\PkHarnessByPath\PkHarnessByPath.psm1'
[System.IO.File]::WriteAllText($mqPath, 'function Get-HarnessByPath { "by path" }')
[System.IO.File]::WriteAllText((Join-Path $mqDir 'named\PkHarnessByName\PkHarnessByName.psm1'), 'function Get-HarnessByName { "by name" }')
$mqOldPath = $env:PSModulePath
try {
    $env:PSModulePath = (Join-Path $mqDir 'named') + ';' + $env:PSModulePath
    Import-Module $mqPath
    Import-Module PkHarnessByName
    $f = Test-PkWorkerSafety -WorkerScript { param($Id) PkHarnessByPath\Get-HarnessByPath }
    Test-Assert ($f.Count -eq 1 -and $f[0].Rule -eq 'MissingFunction' -and $f[0].Text -like "*'PkHarnessByPath\Get-HarnessByPath'*list 'Get-HarnessByPath' in -SharedFunctionNames*") ("a call by the name of a module a worker can't load is flagged (" + (@($f | ForEach-Object { $_.Text }) -join '; ') + ")")
    $f = Test-PkWorkerSafety -WorkerScript { param($Id) PkHarnessByPath\Get-HarnessByPath } -SharedFunctionNames Get-HarnessByPath
    Test-Assert ($f.Count -eq 1 -and $f[0].Text -like "*call it without the module's name: 'Get-HarnessByPath'") ("with the function shared too, and says to drop the module's name (" + (@($f | ForEach-Object { $_.Text }) -join '; ') + ")")
    if (-not $AsModule) {
        $f = @(foreach ($worker in { param($Id) ParallelKit\Test-PkCancelRequested }, { param($Id) ParallelKit\Invoke-PkRun { 1 } }) { Test-PkWorkerSafety -WorkerScript $worker | ForEach-Object { $_ } })
        Test-Assert (@($f | Where-Object { $_.Rule -eq 'MissingFunction' }).Count -eq 2) ("so is one by the kit's own name (" + (@($f | ForEach-Object { $_.Text }) -join '; ') + ")")
    }
    $f = Test-PkWorkerSafety -WorkerScript {
        param($Id)
        PkHarnessByName\Get-HarnessByName; Microsoft.PowerShell.Utility\Get-FileHash $Id; tools\pk-harness-none.exe
        PkHarnessByPath\Get-HarnessByPath   # pk:ignore
    }
    Test-Assert ($f.Count -eq 0) ("a module a worker can load, a relative path and pk:ignore aren't flagged (" + (@($f | ForEach-Object { $_.Text }) -join '; ') + ")")
    # A worker that imports the module itself, called both ways, runs.
    $mqGot = [System.Collections.Generic.List[object]]::new(); $mqError = $null
    try {
        $mqOut = Invoke-PkRunspaceBatch -MaxConcurrent 1 -JobParams @(@{ Path = $mqPath }) -WorkerScript { param($Path) Import-Module $Path; (PkHarnessByPath\Get-HarnessByPath) + ', ' + (Get-HarnessByPath) } -ResultHandler { param($r) $mqGot.Add($r) }.GetNewClosure()
        $mqError = @($mqOut.Errors) + @($mqOut.Crashed) | ForEach-Object { [string]$_.Error }
    } catch { $mqError = [string]$_ }
    Test-Assert ($mqGot.Count -eq 1 -and $mqGot[0] -eq 'by path, by path') ("a worker that imports a module by path itself can call its functions, with the module's name or without (" + ($mqGot -join '; ') + $mqError + ")")
} finally {
    $env:PSModulePath = $mqOldPath
    Remove-Module PkHarnessByPath, PkHarnessByName -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $mqDir -Recurse -Force -ErrorAction SilentlyContinue
}

# A worker gets a function's text, so a filter would run as a function there.
filter Get-HarnessFilter { $_ * 2 }
filter Get-HarnessFilterBlock { process { $_ * 2 } }
$f = Test-PkWorkerSafety -WorkerScript { param($Id) 1, 2 | Get-HarnessFilter } -SharedFunctionNames Get-HarnessFilter
Test-Assert ($f.Count -eq 1 -and $f[0].Rule -eq 'SharedFilter' -and $f[0].Text -like "*'Get-HarnessFilter'*process { } block*") ("a filter in -SharedFunctionNames is refused (" + (@($f | ForEach-Object { $_.Text }) -join '; ') + ")")
$fiGot = [System.Collections.Generic.List[object]]::new()
$null = Invoke-PkRunspaceBatch -MaxConcurrent 1 -JobParams @(@{ Id = 1 }) -SharedFunctionNames Get-HarnessFilterBlock -WorkerScript { param($Id) (1, 2, 3 | Get-HarnessFilterBlock) -join ',' } -ResultHandler { param($r) $fiGot.Add($r) }.GetNewClosure()
Test-Assert ($fiGot.Count -eq 1 -and $fiGot[0] -eq '2,4,6') ("but one with its own process { } block works in a worker (" + ($fiGot -join '; ') + ")")

# A scriptblock passed as a job value runs against the main thread's session
# state - refused at launch, with the pass-as-text workaround.
$mainThreadBlock = { param($x) $x * 2 }
$threw = $false
try { $null = Invoke-PkRunspaceBatch -WorkerScript { param($Fn) } -JobParams (New-JobList -Jobs @(@{ Fn = 'ok' }, @{ Fn = $mainThreadBlock })) -MaxConcurrent 1 } catch { $threw = ($_.ToString() -like "*job 1*'Fn'*Create*Nothing was started*") }
Test-Assert $threw "a scriptblock job value is refused before any worker starts, naming the job and key"
$threw = $false
try { $null = Invoke-PkRunspaceBatch -WorkerScript { param($Fns) } -JobParams (New-JobList -Jobs @(@{ Fns = @(1, $mainThreadBlock) })) -MaxConcurrent 1 } catch { $threw = ($_.ToString() -like "*'Fns'*") }
Test-Assert $threw "a scriptblock inside an array job value is refused too"
$threw = $false
$providerState = @{ Given = 0 }
$provider = { if ($providerState.Given -ge 2) { return $null }; $providerState.Given++; if ($providerState.Given -eq 2) { return @{ Fn = $mainThreadBlock } }; return @{ Fn = 'ok' } }.GetNewClosure()
try { $null = Invoke-PkRunspaceBatch -WorkerScript { param($Fn) } -NextJobProvider $provider -MaxConcurrent 1 } catch { $threw = ($_.ToString() -like "*-NextJobProvider*'Fn'*") }
Test-Assert $threw "a scriptblock job value from -NextJobProvider is refused"
$results = [System.Collections.Generic.List[object]]::new()
$out = Invoke-PkRunspaceBatch -WorkerScript { param($FnText, $Id) $fn = [scriptblock]::Create($FnText); return (& $fn $Id) } `
    -JobParams (New-JobList -Jobs @(@{ FnText = $mainThreadBlock.ToString(); Id = 4 })) -MaxConcurrent 1 -ResultHandler { param($r) $results.Add($r) }.GetNewClosure()
Test-Assert ($out.CrashedCount -eq 0 -and $results.Count -eq 1 -and $results[0] -eq 8) "the pass-as-text workaround runs"
Write-Host ""
}

# ==============================================================================
if (Test-HarnessSection 'L' "message handler") {
Reset-Harness
Write-PkMessage "main-thread message" -Level Warn
Test-Assert ($script:messages.Count -eq 1 -and $script:messages[0].Level -eq 'Warn') "on the main thread, Write-PkMessage goes straight to the handler"
$closure = { Write-PkMessage "from a closure" }.GetNewClosure()
& $closure
Test-Assert ($script:messages.Count -eq 2) "the handler is still found when called from inside a .GetNewClosure()'d block"
Write-Host ""
}

# ==============================================================================
if (Test-HarnessSection 'M' "callbacks that output things") {
Reset-Harness
# Every callback below emits stray output. None of it may reach a return value.
$poll = @{ Count = 0 }
$out = Invoke-PkRunspaceBatch -MaxConcurrent 2 -JobParams (New-JobList -Jobs @(1..4 | ForEach-Object { @{ Id = $_ } })) `
    -WorkerScript { param([int]$Id) for ($i = 0; $i -lt 50; $i++) { if (Test-PkCancelRequested) { return $Id }; [System.Threading.Thread]::Sleep(100) }; return $Id } `
    -ResultHandler { param($r) $true; 123 } `
    -PollCallback { $poll.Count++; if ($poll.Count -eq 4) { Request-PkAbort }; "noise" }.GetNewClosure()
Test-Assert ($out -is [System.Management.Automation.PSCustomObject] -and $out.Aborted) "runspace jobs: noisy -ResultHandler/-PollCallback don't corrupt the result, even through an abort drain"

Reset-Harness
$crashOut = Invoke-PkRunspaceBatch -MaxConcurrent 1 -JobParams (New-JobList -Jobs @(@{ Id = 1 })) -WorkerScript { param($Id) throw "x" } -JobCrashedHandler { param($e) "noise"; 5 }
Test-Assert ($crashOut -is [System.Management.Automation.PSCustomObject] -and $crashOut.CrashedCount -eq 1) "runspace jobs: a noisy -JobCrashedHandler doesn't corrupt the result"

Reset-Harness
$feed = @{ Given = $false }; $ticks = @{ Count = 0 }
$noisy = Invoke-PkProcessDispatch -MaxConcurrent 1 -AbortTimeoutSeconds 1 `
    -GroupProvider { if ($feed.Given) { return $null }; $feed.Given = $true; return @{ Name = 'n' } }.GetNewClosure() `
    -JobBuilder { param($g) return @(@{ FilePath = $pingExe; Arguments = '-n 30 127.0.0.1' }, @{ FilePath = $pingExe; Arguments = '-n 30 127.0.0.1' }) }.GetNewClosure() `
    -JobFinalize { param($job, $pending) $null = Complete-PkProcess -Job $job } `
    -JobAbortCleanup { param($job) "noise"; $true } `
    -GroupCompleteCallback { param($group) "noise"; 1 } `
    -PollCallback { param($running) $ticks.Count++; if ($ticks.Count -eq 5) { Request-PkAbort }; "noise" }.GetNewClosure()
Test-Assert ($noisy -is [System.Management.Automation.PSCustomObject] -and $noisy.ForceKilledCount -eq 1) "dispatch: noisy -JobAbortCleanup/-GroupCompleteCallback/-PollCallback don't corrupt the result"

Reset-Harness
$noisyBatch = Invoke-PkProcessBatch -Commands @(@{ FilePath = $cmdExe; Arguments = '/c exit 0' }) -MaxConcurrent 1 -OnComplete { param($c, $r) "noise"; $true }
Test-Assert ($noisyBatch -is [System.Management.Automation.PSCustomObject] -and $noisyBatch.Results.Count -eq 1) "batch: a noisy -OnComplete doesn't corrupt the result"

Set-PkMessageHandler -Handler { param($Message, $Level) "noise"; 42 }
$leaked = Write-PkMessage "hello"
Test-Assert ($null -eq $leaked) "a message handler's output doesn't leak out of Write-PkMessage"
Set-PkMessageHandler -Handler { param($Message, $Level) $messageSink.Add(@{ Message = $Message; Level = $Level }) }.GetNewClosure()

# Set in a worker, the handler would be the worker's scriptblock, run by the main thread.
$handlerCrash = [System.Collections.Generic.List[string]]::new()
$handlerBefore = [PkState]::MessageHandler
$handlerRun = Invoke-PkRunspaceBatch -MaxConcurrent 1 -JobParams (New-JobList -Jobs @(@{ Reset = $false }, @{ Reset = $true })) -SharedFunctionNames Set-PkMessageHandler -JobCrashedHandler { param($e) $handlerCrash.Add([string]$e.Exception.InnerException.Message) }.GetNewClosure() -WorkerScript {
    param($Reset)
    if ($Reset) { Set-PkMessageHandler $null } else { Set-PkMessageHandler { param($Message, $Level) } }
}
$handlerKept = [object]::ReferenceEquals($handlerBefore, [PkState]::MessageHandler)
[PkState]::MessageHandler = $handlerBefore
Test-Assert ($handlerRun.CrashedCount -eq 2 -and @($handlerCrash | Where-Object { $_ -like '*Set-PkMessageHandler*main thread*' }).Count -eq 2) ("Set-PkMessageHandler throws in a worker, for a handler or `$null (" + ($handlerCrash -join '; ') + ")")
Test-Assert $handlerKept "and leaves the handler as it was"
Write-Host ""
}

# ==============================================================================
if (Test-HarnessSection 'N' "careless job starters and retries") {
Reset-Harness

# Fills in the job it was given but forgets to return it.
$done = @{ Groups = 0; Jobs = 0 }
$sw = [System.Diagnostics.Stopwatch]::StartNew()
$d = Invoke-HarnessOneGroupDispatch -Done $done -JobCount 2 `
    -JobStarter { param($job) $s = Start-PkProcess -FilePath $job.FilePath -Arguments $job.Arguments; $job.Proc = $s.Proc; $job.StdoutTask = $s.StdoutTask; $job.StderrTask = $s.StderrTask } `
    -JobFinalize { param($job, $pending) $null = Complete-PkProcess -Job $job; $done.Jobs++ }.GetNewClosure()
$sw.Stop()
Test-Assert ($done.Jobs -eq 2 -and $done.Groups -eq 1) "a starter that fills in the job but forgets to return it still works"
Test-Assert ($sw.Elapsed.TotalSeconds -lt 10) "and the dispatcher doesn't hang on it"

# Returns the job, but with stray output in front of it.
Reset-Harness
$done = @{ Groups = 0; Jobs = 0 }
$d = Invoke-HarnessOneGroupDispatch -Done $done `
    -JobStarter { param($job) "noise"; $s = Start-PkProcess -FilePath $job.FilePath -Arguments $job.Arguments; $job.Proc = $s.Proc; $job.StdoutTask = $s.StdoutTask; $job.StderrTask = $s.StderrTask; return $job } `
    -JobFinalize { param($job, $pending) $null = Complete-PkProcess -Job $job; $done.Jobs++ }.GetNewClosure()
Test-Assert ($done.Jobs -eq 1 -and $d.JobStarterFailedCount -eq 0) "a starter that leaks output before the job is still understood"

# Never starts anything at all.
Reset-Harness
$done = @{ Groups = 0; Jobs = 0 }
$sw = [System.Diagnostics.Stopwatch]::StartNew()
$d = Invoke-HarnessOneGroupDispatch -Done $done -JobStarter { param($job) return $job } -JobFinalize { param($job, $pending) $done.Jobs++ }.GetNewClosure()
$sw.Stop()
Test-Assert ($d.JobStarterFailedCount -eq 1 -and $done.Groups -eq 1 -and $sw.Elapsed.TotalSeconds -lt 10) "a starter that never sets .Proc is reported as a failed start instead of spinning forever"
Test-Assert (@($script:messages | Where-Object { $_.Message -like "*did not set the job's .Proc*" }).Count -eq 1) "with a message saying what the starter got wrong"

# A retry job enqueued without its GroupKey.
Reset-Harness
$done = @{ Groups = 0; Jobs = 0; Retried = $false }
$d = Invoke-HarnessOneGroupDispatch -Done $done -JobStarter $null -JobFinalize {
    param($job, $pending)
    $null = Complete-PkProcess -Job $job
    if (-not $done.Retried) {
        $done.Retried = $true
        $pending.Enqueue(@{ FilePath = $cmdExe; Arguments = '/c exit 0' })   # no GroupKey copied
        return @{ Requeued = $true }
    }
    $done.Jobs++
}.GetNewClosure()
Test-Assert ($done.Jobs -eq 1 -and $done.Groups -eq 1 -and -not $d.Aborted) "a retry job enqueued without its GroupKey is still credited to the right group"

# A retry made with $job.Clone() has a copy of the first try's state: its
# program, already disposed, and how long its output was waited for. The token
# ends a dispatcher that waits on the old program.
Reset-Harness
$done = @{ Groups = 0; Jobs = 0 }
$cloneCts = [System.Threading.CancellationTokenSource]::new(10000)
$feed = @{ Given = $false }
$d = Invoke-PkProcessDispatch -MaxConcurrent 1 -AbortTimeoutSeconds 0 -CancelToken $cloneCts.Token `
    -GroupProvider { if ($feed.Given) { return $null }; $feed.Given = $true; return 'g' }.GetNewClosure() `
    -JobBuilder { param($g) return @(@{ FilePath = $cmdExe; Arguments = '/c exit 0' }) }.GetNewClosure() `
    -GroupCompleteCallback { param($g) $done.Groups++ }.GetNewClosure() `
    -JobStarter { param($job) Start-PkProcess -FilePath $job['FilePath'] -Arguments $job['Arguments'] } `
    -JobFinalize {
        param($job, $pending)
        $null = Complete-PkProcess -Job $job
        $done.Jobs++
        if ($done.Jobs -eq 1) { $pending.Enqueue($job.Clone()) }
    }.GetNewClosure()
Test-Assert ($done.Jobs -eq 2 -and $done.Groups -eq 1 -and -not $d.Aborted) ("a retry made with `$job.Clone() starts its own program, with a starter that's only Start-PkProcess (" + $done.Jobs + " of 2 finished, aborted: " + $d.Aborted + ")")
$cloneCts.Dispose()
# The first try's output is held for 1 s; the retry runs 3 s, then its own is
# held for 1 s. Only a wait counted from the first try passes the 3 s limit.
Reset-Harness
$feed = @{ Given = $false }
$tries = [System.Collections.Generic.List[object]]::new()
$d = Invoke-PkProcessDispatch -MaxConcurrent 1 -StreamTimeoutMs 3000 `
    -GroupProvider { if ($feed.Given) { return $null }; $feed.Given = $true; return 'g' }.GetNewClosure() `
    -JobBuilder { param($g) return @(@{ FilePath = $cmdExe; Arguments = '/d /c start /b ping -n 2 127.0.0.1' }) }.GetNewClosure() `
    -JobFinalize {
        param($job, $pending)
        $tries.Add((Complete-PkProcess -Job $job))
        if ($tries.Count -eq 1) { $again = $job.Clone(); $again['Arguments'] = '/d /c ping -n 4 127.0.0.1 >nul & start /b ping -n 2 127.0.0.1'; $pending.Enqueue($again) }
    }.GetNewClosure()
Test-Assert ($tries.Count -eq 2 -and -not $tries[1].StreamTimedOut) ("and its output gets a wait of its own (" + (@($tries | ForEach-Object { 'timed out: ' + $_.StreamTimedOut + ', ' + ([string]$_.Stdout).Length + ' characters' }) -join '; ') + ")")

# A starter's hashtable can have a field of its own named Keys.
Reset-Harness
$done = @{ Groups = 0; Jobs = 0; Kept = '' }
$d = Invoke-HarnessOneGroupDispatch -Done $done `
    -JobStarter { param($job) $s = Start-PkProcess -FilePath $job['FilePath'] -Arguments $job['Arguments']; $s['Keys'] = 'mine'; return $s } `
    -JobFinalize { param($job, $pending) $null = Complete-PkProcess -Job $job; $done.Jobs++; $done.Kept = $job['Keys'] }.GetNewClosure()
Test-Assert ($done.Jobs -eq 1 -and $done.Kept -eq 'mine' -and $d.JobStarterFailedCount -eq 0) ("a starter whose hashtable has a key named Keys still works (" + $d.JobStarterFailedCount + " failed, kept '" + $done.Kept + "')")

# Complete-PkProcess on a job with no read tasks.
$bare = Start-PkProcess -FilePath $cmdExe -Arguments '/c exit 5'
$null = Wait-PkProcess -Process $bare.Proc -TimeoutMs 5000
$threw = $false
try { $bareResult = Complete-PkProcess -Job @{ Proc = $bare.Proc } } catch { $threw = $true }
Test-Assert (-not $threw -and $bareResult.ExitCode -eq 5 -and $null -eq $bareResult.Stdout) "Complete-PkProcess copes with a job that has no output-read tasks"
$bare.Proc.Dispose()
Write-Host ""
}

# ==============================================================================
if (Test-HarnessSection 'O' "aborts and the caller's own tokens") {
Reset-Harness
# A caller-supplied source is canceled by an abort, and left registered nowhere.
$mine = [System.Threading.CancellationTokenSource]::new()
$poll = @{ Count = 0 }
$results = [System.Collections.Generic.List[object]]::new()
$out = Invoke-PkRunspaceBatch -MaxConcurrent 2 -Cts $mine -JobParams (New-JobList -Jobs @(1..6 | ForEach-Object { @{ Id = $_ } })) `
    -WorkerScript { param([int]$Id) for ($i = 0; $i -lt 50; $i++) { if (Test-PkCancelRequested) { return $Id }; [System.Threading.Thread]::Sleep(100) }; return $Id } `
    -ResultHandler { param($r) $results.Add($r) }.GetNewClosure() `
    -PollCallback { $poll.Count++; if ($poll.Count -eq 4) { Request-PkAbort } }.GetNewClosure()
Test-Assert ($out.Aborted -and $mine.IsCancellationRequested) "runspace jobs: an abort cancels a caller-supplied -Cts"
Test-Assert ($results.Count -eq 2) ("so the remaining jobs are not launched (ran " + $results.Count + " of 6)")
Test-Assert ([PkState]::SourceCount -eq 0) "and the caller's source is not left registered"
$mine.Dispose()

Reset-Harness
$mine = [System.Threading.CancellationTokenSource]::new()
$feed = @{ Given = $false }; $ticks = @{ Count = 0 }
$sw = [System.Diagnostics.Stopwatch]::StartNew()
$d = Invoke-PkProcessDispatch -MaxConcurrent 1 -AbortTimeoutSeconds 1 -CancelToken $mine.Token `
    -GroupProvider { if ($feed.Given) { return $null }; $feed.Given = $true; return @{ Name = 'c' } }.GetNewClosure() `
    -JobBuilder { param($g) return @(1..3 | ForEach-Object { @{ FilePath = $pingExe; Arguments = '-n 30 127.0.0.1' } }) }.GetNewClosure() `
    -JobFinalize { param($job, $pending) $null = Complete-PkProcess -Job $job } `
    -PollCallback { param($running) $ticks.Count++; if ($ticks.Count -eq 5) { Request-PkAbort } }.GetNewClosure()
$sw.Stop()
Test-Assert ($d.Aborted -and $sw.Elapsed.TotalSeconds -lt 15) "dispatch: an abort stops a run that was given the caller's own -CancelToken"
Test-Assert (-not $mine.IsCancellationRequested) "without canceling the caller's own token"
Test-Assert ([PkState]::SourceCount -eq 0) "and nothing is left registered"

# ...and the caller's token still works as a cancel.
Reset-Harness
$feed = @{ Given = $false }; $ticks = @{ Count = 0 }
$d = Invoke-PkProcessDispatch -MaxConcurrent 1 -AbortTimeoutSeconds 1 -CancelToken $mine.Token `
    -GroupProvider { if ($feed.Given) { return $null }; $feed.Given = $true; return @{ Name = 'c2' } }.GetNewClosure() `
    -JobBuilder { param($g) return @(@{ FilePath = $pingExe; Arguments = '-n 30 127.0.0.1' }) }.GetNewClosure() `
    -JobFinalize { param($job, $pending) $null = Complete-PkProcess -Job $job } `
    -PollCallback { param($running) $ticks.Count++; if ($ticks.Count -eq 5) { $mine.Cancel() } }.GetNewClosure()
Test-Assert ($d.Aborted -and $d.ForceKilledCount -eq 1) "dispatch: canceling the caller's own token still stops the run"
$mine.Dispose()

# An abort stays in force until it is reset.
Reset-Harness
Request-PkAbort
$null = Test-PkAbortSignal
$results = [System.Collections.Generic.List[object]]::new()
$out = Invoke-PkRunspaceBatch -MaxConcurrent 2 -JobParams (New-JobList -Jobs @(1..4 | ForEach-Object { @{ Id = $_ } })) `
    -WorkerScript { param([int]$Id) if (Test-PkCancelRequested) { return }; return $Id } -ResultHandler { param($r) $results.Add($r) }.GetNewClosure()
Test-Assert ($out.Aborted -eq $true -and $results.Count -eq 0) "a run started while an earlier abort is still in force reports Aborted instead of silently doing nothing"
$batchAfter = Invoke-PkProcessBatch -Commands @(@{ FilePath = $cmdExe; Arguments = '/c exit 0' }) -MaxConcurrent 1
Test-Assert ($batchAfter.Aborted -eq $true) "the same goes for a process batch"
Reset-PkAbortState
$results = [System.Collections.Generic.List[object]]::new()
$out = Invoke-PkRunspaceBatch -MaxConcurrent 2 -JobParams (New-JobList -Jobs @(1..4 | ForEach-Object { @{ Id = $_ } })) `
    -WorkerScript { param([int]$Id) if (Test-PkCancelRequested) { return }; return $Id } -ResultHandler { param($r) $results.Add($r) }.GetNewClosure()
Test-Assert (-not $out.Aborted -and $results.Count -eq 4) "after Reset-PkAbortState the next run is normal again"

# An abort requested before a run, or from a callback, with no
# Test-PkAbortSignal call yet to act on it, still starts no more work.
Reset-Harness
Request-PkAbort
$results = [System.Collections.Generic.List[object]]::new()
$out = Invoke-PkRunspaceBatch -MaxConcurrent 4 -JobParams (New-JobList -Jobs @(1..8 | ForEach-Object { @{ Id = $_ } })) `
    -WorkerScript { param([int]$Id) return $Id } -ResultHandler { param($r) $results.Add($r) }.GetNewClosure()
Test-Assert ($out.Aborted -and $results.Count -eq 0) ("runspace jobs: an abort requested before the run starts no worker (ran " + $results.Count + " of 8)")
Reset-Harness
Request-PkAbort
$asked = @{ Count = 0 }
$d = Invoke-PkProcessDispatch -MaxConcurrent 1 -GroupProvider { $asked.Count++; return $null }.GetNewClosure() -JobBuilder { param($g) } -JobFinalize { param($job, $pending) }
Test-Assert ($d.Aborted -and $asked.Count -eq 0) ("dispatch: an abort requested before the run asks -GroupProvider for nothing (asked " + $asked.Count + " times)")

Reset-Harness
$results = [System.Collections.Generic.List[object]]::new()
$out = Invoke-PkRunspaceBatch -MaxConcurrent 2 -JobParams (New-JobList -Jobs @(1..20 | ForEach-Object { @{ Id = $_ } })) `
    -WorkerScript { param([int]$Id) [System.Threading.Thread]::Sleep(300); return $Id } `
    -ResultHandler { param($r) $results.Add($r); if ($results.Count -eq 1) { Request-PkAbort } }.GetNewClosure()
Test-Assert ($out.Aborted -and $results.Count -eq 2) ("runspace jobs: the slots a -ResultHandler frees after requesting an abort aren't refilled (ran " + $results.Count + " of 20)")

Reset-Harness
$results = [System.Collections.Generic.List[object]]::new()
$feed = @{ Next = 0 }
$out = Invoke-PkRunspaceBatch -MaxConcurrent 4 -WorkerScript { param([int]$Id) [System.Threading.Thread]::Sleep(300); return $Id } `
    -NextJobProvider { if ($feed.Next -ge 8) { return $null }; $feed.Next++; if ($feed.Next -eq 2) { Request-PkAbort }; return @{ Id = $feed.Next } }.GetNewClosure() `
    -ResultHandler { param($r) $results.Add($r) }.GetNewClosure()
Test-Assert ($out.Aborted -and $feed.Next -eq 2 -and $results.Count -eq 2) ("runspace jobs: -NextJobProvider isn't asked again once it requests an abort (asked " + $feed.Next + " times, ran " + $results.Count + ")")

Reset-Harness
$starts = @{ Count = 0 }; $feed = @{ Given = $false }; $ticks = @{ Count = 0 }
$d = Invoke-PkProcessDispatch -MaxConcurrent 3 -AbortTimeoutSeconds 5 `
    -GroupProvider { if ($feed.Given) { return $null }; $feed.Given = $true; return 'g' }.GetNewClosure() `
    -JobBuilder { param($g) return @(1..6 | ForEach-Object { @{ FilePath = $cmdExe; Arguments = '/c exit 0' } }) }.GetNewClosure() `
    -JobStarter { param($job) $starts.Count++; Start-PkProcess -FilePath $job['FilePath'] -Arguments $job['Arguments'] }.GetNewClosure() `
    -JobFinalize { param($job, $pending) $null = Complete-PkProcess -Job $job } `
    -PollCallback { param($running) $ticks.Count++; if ($ticks.Count -eq 1) { Request-PkAbort } }.GetNewClosure()
Test-Assert ($d.Aborted -and $starts.Count -eq 0) ("dispatch: a -PollCallback that requests an abort starts nothing more on that pass (started " + $starts.Count + " of 6)")
Reset-Harness
$starts = @{ Count = 0 }; $feed = @{ Given = $false }
$d = Invoke-PkProcessDispatch -MaxConcurrent 3 -AbortTimeoutSeconds 5 `
    -GroupProvider { if ($feed.Given) { return $null }; $feed.Given = $true; return 'g' }.GetNewClosure() `
    -JobBuilder { param($g) return @(1..6 | ForEach-Object { @{ FilePath = $cmdExe; Arguments = '/c exit 0' } }) }.GetNewClosure() `
    -JobStarter { param($job) $starts.Count++; if ($starts.Count -eq 1) { Request-PkAbort }; Start-PkProcess -FilePath $job['FilePath'] -Arguments $job['Arguments'] }.GetNewClosure() `
    -JobFinalize { param($job, $pending) $null = Complete-PkProcess -Job $job }
Test-Assert ($d.Aborted -and $starts.Count -eq 1) ("dispatch: a -JobStarter that requests an abort starts nothing more after its own program (started " + $starts.Count + " of 6)")
Reset-Harness
$budget = [System.Threading.SemaphoreSlim]::new(3, 3)
$starts = @{ Count = 0 }; $feed = @{ Given = $false }
$d = Invoke-PkProcessDispatch -MaxConcurrent $budget -AbortTimeoutSeconds 5 `
    -GroupProvider { if ($feed.Given) { return $null }; $feed.Given = $true; return 'g' }.GetNewClosure() `
    -JobBuilder { param($g) return @(1..6 | ForEach-Object { @{ FilePath = $cmdExe; Arguments = '/c exit 0' } }) }.GetNewClosure() `
    -JobStarter { param($job) $starts.Count++; if ($starts.Count -eq 1) { Request-PkAbort }; Start-PkProcess -FilePath $job['FilePath'] -Arguments $job['Arguments'] }.GetNewClosure() `
    -JobFinalize { param($job, $pending) $null = Complete-PkProcess -Job $job }
Test-Assert ($d.Aborted -and $starts.Count -eq 1 -and $budget.CurrentCount -eq 3) ("and on a shared budget, without taking a slot it doesn't use (started " + $starts.Count + " of 6, " + $budget.CurrentCount + " of 3 slots free after)")
$budget.Dispose()

Reset-Harness
$late = @{ Groups = 0; Aborting = $false; LateBuilds = 0 }
$d = Invoke-PkProcessDispatch -MaxConcurrent 1 -MaxQueueAhead 1 -AbortTimeoutSeconds 5 `
    -GroupProvider { if ($late.Groups -ge 5) { return $null }; $late.Groups++; return $late.Groups }.GetNewClosure() `
    -JobBuilder { param($g) if ($late.Aborting) { $late.LateBuilds++ }; return @(@{ FilePath = $cmdExe; Arguments = '/c exit 0' }) }.GetNewClosure() `
    -JobFinalize { param($job, $pending) $null = Complete-PkProcess -Job $job; if (-not $late.Aborting) { $late.Aborting = $true; Request-PkAbort } }.GetNewClosure()
Test-Assert ($d.Aborted -and $late.Groups -eq 1 -and $late.LateBuilds -eq 0) ("dispatch: a -JobFinalize that requests an abort gets no more groups from -GroupProvider (asked for " + $late.Groups + " group(s), " + $late.LateBuilds + " built after the abort)")
# The same for an abort from each callback that runs while groups are fetched,
# with 3 queued ahead: no more asks, and nothing built after it. Only the
# -JobBuilder case gives its groups a job.
foreach ($fetchCase in 'GroupProvider', 'JobBuilder', 'GroupCompleteCallback', 'GroupReleaseCheck') {
    Reset-Harness
    $fetch = @{ Asked = 0; AbortedAt = -1; AskedAfter = 0; LateBuilds = 0; Case = $fetchCase }
    $fetchAbort = { if ($fetch.AbortedAt -lt 0) { $fetch.AbortedAt = $fetch.Asked; Request-PkAbort } }.GetNewClosure()
    $fetchParams = @{
        MaxConcurrent = 1; MaxQueueAhead = 3; AbortTimeoutSeconds = 5
        GroupProvider = {
            if ($fetch.Asked -ge 10) { return $null }
            $fetch.Asked++
            if ($fetch.AbortedAt -ge 0) { $fetch.AskedAfter++ }
            if ($fetch.Case -eq 'GroupProvider') { & $fetchAbort }
            return $fetch.Asked
        }.GetNewClosure()
        JobBuilder = {
            param($g)
            if ($fetch.AbortedAt -ge 0 -and $g -gt $fetch.AbortedAt) { $fetch.LateBuilds++ }
            if ($fetch.Case -eq 'JobBuilder') { & $fetchAbort; return @(@{ FilePath = $cmdExe; Arguments = '/c exit 0' }) }
        }.GetNewClosure()
        JobFinalize = { param($job, $pending) $null = Complete-PkProcess -Job $job }
    }
    if ($fetchCase -eq 'GroupCompleteCallback') { $fetchParams.GroupCompleteCallback = { param($g) & $fetchAbort }.GetNewClosure() }
    if ($fetchCase -eq 'GroupReleaseCheck') { $fetchParams.GroupReleaseCheck = { param($g) & $fetchAbort; return $true }.GetNewClosure() }
    $d = Invoke-PkProcessDispatch @fetchParams
    Test-Assert ($d.Aborted -and $fetch.AbortedAt -ge 1 -and $fetch.AskedAfter -eq 0 -and $fetch.LateBuilds -eq 0) ("dispatch: a -" + $fetchCase + " that requests an abort while groups are fetched gets no more groups (asked " + $fetch.AskedAfter + " more time(s) after the abort, " + $fetch.LateBuilds + " built)")
}

# A worker stuck in a .NET call is abandoned when the abort times out. Once the
# call returns, all of its $CancelToken still works, the WaitHandle included.
Reset-Harness
$leftLog = [System.Collections.Concurrent.ConcurrentQueue[string]]::new()
$leftPolls = @{ Count = 0 }
$out = Invoke-PkRun {
    Invoke-PkRunspaceBatch -MaxConcurrent 1 -AbortTimeoutSeconds 0 -JobParams @(@{ Log = $leftLog }) -PollCallback { if (++$leftPolls.Count -eq 3) { Request-PkAbort } } -WorkerScript {
        param($Log, $CancelToken)
        [System.Threading.Thread]::Sleep(3000)
        try { $Log.Enqueue('canceled: ' + $CancelToken.WaitHandle.WaitOne(0)) } catch { $Log.Enqueue('error: ' + $_) }
    }
}
$leftBefore = $leftLog.Count
$leftWait = [System.Diagnostics.Stopwatch]::StartNew()
while ($leftLog.Count -eq 0 -and $leftWait.ElapsedMilliseconds -lt 15000) { Start-Sleep -Milliseconds 50 }
Test-Assert ($out.ForceStoppedCount -eq 1 -and $leftBefore -eq 0 -and ($leftLog.ToArray() -join '; ') -eq 'canceled: True') ("a worker abandoned by an abort can still use its token's WaitHandle (" + ($leftLog.ToArray() -join '; ') + ")")

# Your own long step inside Invoke-PkRun has to poll.
Reset-Harness
$own = @{ Steps = 0 }
Invoke-PkRun -ScriptBlock {
    for ($i = 0; $i -lt 1000; $i++) {
        if ($i -eq 3) { Request-PkAbort }
        if (Test-PkAbortSignal) { break }
        $own.Steps++
    }
}.GetNewClosure()
Test-Assert ($own.Steps -eq 3) "your own loop inside Invoke-PkRun can stop on an abort by polling Test-PkAbortSignal"
Test-Assert (@($script:messages | Where-Object { $_.Message -like '*Abort requested*' }).Count -eq 1) "and the abort is announced once"

# QuickEdit is put back the way it was found.
Reset-Harness
$quickEditBefore = [PkConsoleQuickEdit]::GetEnabled()
Invoke-PkRun -ScriptBlock { }
Test-Assert ($quickEditBefore -in @(-1, 0, 1) -and [PkConsoleQuickEdit]::GetEnabled() -eq $quickEditBefore) ("QuickEdit is left as it was found after a run (state " + $quickEditBefore + ")")
if ($quickEditBefore -eq 1) {
    $null = [PkConsoleQuickEdit]::SetEnabled($false)
    Invoke-PkRun -ScriptBlock { }
    Test-Assert ([PkConsoleQuickEdit]::GetEnabled() -eq 0) "a console that had QuickEdit off still has it off after a run"
    $null = [PkConsoleQuickEdit]::SetEnabled($true)
}
Write-Host ""
}

# ==============================================================================
if (Test-HarnessSection 'P' "edge cases - delegate detection, self-setup, careless callbacks") {
Reset-Harness

# The safety check sees scriptblocks handed straight to .NET.
$f = Test-PkWorkerSafety -WorkerScript { param($Id) $d = [System.Collections.Concurrent.ConcurrentDictionary[string,int]]::new(); $null = $d.GetOrAdd('a', { 1 }) }
Test-Assert ($f.Count -eq 1 -and $f[0].Rule -eq 'DelegateCast') "a scriptblock passed straight to a .NET method is flagged"
$f = Test-PkWorkerSafety -WorkerScript { param($Id) $lazy = [System.Lazy[object]]::new({ 1 }) }
Test-Assert ($f.Count -eq 1 -and $f[0].Rule -eq 'DelegateCast') "a scriptblock passed to a .NET constructor is flagged"
$f = Test-PkWorkerSafety -WorkerScript { param($Id) $x = @(1, 2).ForEach({ $_ }); $y = @(1, 2).Where({ $_ }); $z = { 1 }.GetNewClosure() }
Test-Assert ($f.Count -eq 0) "PowerShell's own .ForEach()/.Where()/.GetNewClosure() are not flagged"
$f = Test-PkWorkerSafety -WorkerScript { param($Id) $factory = { 1 }; $lazy = [System.Lazy[object]]::new($factory) }
Test-Assert ($f.Count -eq 1 -and $f[0].Rule -eq 'DelegateCast' -and $f[0].Text -like '*$factory*') "a variable holding a scriptblock, passed to a .NET constructor, is flagged by name"
$f = Test-PkWorkerSafety -WorkerScript { param($Id) $add = { param($k, $old) $old + 1 }.GetNewClosure(); $d = [System.Collections.Concurrent.ConcurrentDictionary[string,int]]::new(); $null = $d.AddOrUpdate('a', 1, $add) }
Test-Assert ($f.Count -eq 1 -and $f[0].Rule -eq 'DelegateCast') "a variable holding a .GetNewClosure() block, passed to a .NET method, is flagged"
$f = Test-PkWorkerSafety -WorkerScript { param($Id) $sb = { $_ * 2 }; $n = 'x'; $x = @(1, 2).ForEach($sb); $null = $n.Contains($n) }
Test-Assert ($f.Count -eq 0) "a scriptblock variable given to .ForEach(), and other variables given to .NET methods, are not flagged"
$f = Test-PkWorkerSafety -WorkerScript { param($Id) $null = [System.Threading.Tasks.Task]::Run({ 1 })  # pk:ignore
}
Test-Assert ($f.Count -eq 0) "'# pk:ignore' accepts a finding on its line"
$f = Test-PkWorkerSafety -WorkerScript { param($Id) $h = { 1 }; $m = [System.Collections.Generic.Dictionary[string,scriptblock]]::new(); $m.Add('a', $h); $l = [System.Collections.Generic.List[scriptblock]]::new(); $l.Add({ 2 }); $q = [System.Collections.Generic.Queue[scriptblock]]::new(); $q.Enqueue($h) }
Test-Assert ($f.Count -eq 0) ("storing a scriptblock in a collection (.Add/.Enqueue) is not flagged (got " + $f.Count + ")")
$f = Test-PkWorkerSafety -WorkerScript { param($Id) $h = { 1 }; $d = [System.Collections.Concurrent.ConcurrentDictionary[string,object]]::new(); $null = $d.GetOrAdd('a', $h) }
Test-Assert ($f.Count -eq 1 -and $f[0].Rule -eq 'DelegateCast') "a scriptblock variable passed as a GetOrAdd factory is still flagged"
# Parentheses, a [scriptblock] cast or .GetNewClosure() around the scriptblock
# don't hide it, in the call or where its variable was assigned.
$wrapMissed = [System.Collections.Generic.List[string]]::new()
$wrapped = @('({ 1 })', '(({ 1 }))', '{ 1 }.GetNewClosure()', '({ 1 }).GetNewClosure()', '({ 1 }.GetNewClosure())', '[scriptblock]{ 1 }', '([scriptblock]({ 1 })).GetNewClosure()', '[System.Management.Automation.ScriptBlock]{ 1 }')
foreach ($w in $wrapped) {
    $f = Test-PkWorkerSafety -WorkerScript ([scriptblock]::Create('param($Id) $null = [System.Threading.Tasks.Task]::Run(' + $w + ')'))
    if ($f.Count -ne 1 -or $f[0].Rule -ne 'DelegateCast' -or $f[0].Text -notlike '*passes a scriptblock to .Run()*') { $wrapMissed.Add('passed ' + $w) }
    $f = Test-PkWorkerSafety -WorkerScript ([scriptblock]::Create('param($Id) $sb = ' + $w + '; $null = [System.Threading.Tasks.Task]::Run($sb)'))
    if ($f.Count -ne 1 -or $f[0].Rule -ne 'DelegateCast' -or $f[0].Text -notlike '*$sb*') { $wrapMissed.Add('assigned ' + $w) }
}
foreach ($w in @('($sb)', '$sb.GetNewClosure()', '[scriptblock]$sb', '($sb.GetNewClosure())')) {
    $f = Test-PkWorkerSafety -WorkerScript ([scriptblock]::Create('param($Id) $sb = { 1 }; $null = [System.Threading.Tasks.Task]::Run(' + $w + ')'))
    if ($f.Count -ne 1 -or $f[0].Rule -ne 'DelegateCast' -or $f[0].Text -notlike '*$sb*') { $wrapMissed.Add('passed ' + $w) }
}
Test-Assert ($wrapMissed.Count -eq 0) ("a wrapped scriptblock passed to .NET is flagged, written in the call or through a variable (missed: " + ($wrapMissed -join ' | ') + ")")
$wrapWrong = [System.Collections.Generic.List[string]]::new()
foreach ($w in @('$n = (1); $null = [Math]::Abs(($n))', '$s = [string]({ 1 }.ToString()); $null = [Math]::Abs($s.Length)', '$sb = ({ 1 }); $null = @(1).ForEach(($sb))', '$sb = ({ 1 }); $l = [System.Collections.Generic.List[object]]::new(); $l.Add(($sb))', '$r = (& { 1 }); $null = [Math]::Abs($r)', '$sb = { 1 }; $n = $sb.ToString(); $null = [Math]::Abs($n.Length)', '$null = [System.Threading.Tasks.Task]::Run(({ 1 }))  # pk:ignore')) {
    $f = Test-PkWorkerSafety -WorkerScript ([scriptblock]::Create("param(`$Id) " + $w + "`n"))
    if ($f.Count -ne 0) { $wrapWrong.Add($w + ' -> ' + $f[0].Text) }
}
Test-Assert ($wrapWrong.Count -eq 0) ("and other parenthesized or cast values aren't (" + ($wrapWrong -join ' | ') + ")")

# MissingFunction through an alias, and for a module a worker can't load.
Set-Alias -Name hdbl -Value Get-HarnessDouble -Scope Global
$f = Test-PkWorkerSafety -WorkerScript { param($Id) hdbl -Value $Id }
Test-Assert ($f.Count -eq 1 -and $f[0].Rule -eq 'MissingFunction') "an alias to an unshared function of yours is flagged"
Remove-Item -LiteralPath Alias:\hdbl
$modName = "pk-temp-" + [guid]::NewGuid().ToString("N")
$modPath = Join-Path $env:TEMP ($modName + ".psm1")
[System.IO.File]::WriteAllText($modPath, 'function Get-PkTempModuleThing { 1 }')
Import-Module -Name $modPath -Global
$f = Test-PkWorkerSafety -WorkerScript { param($Id) Get-PkTempModuleThing }
Test-Assert ($f.Count -eq 1 -and $f[0].Rule -eq 'MissingFunction' -and $f[0].Text -like '*PSModulePath*') "a function from a module imported by path is flagged"
$f = Test-PkWorkerSafety -WorkerScript { param($Id) Get-PkTempModuleThing } -SharedFunctionNames @('Get-PkTempModuleThing')
Test-Assert ($f.Count -eq 0) "and listing it in -SharedFunctionNames clears it"
Remove-Module -Name $modName
[System.IO.File]::Delete($modPath)

# Job-value scan: nested values, typed arrays, and live shared collections.
$mainThreadBlock = { 1 }
Test-Assert ((& (Get-Module ParallelKit) Get-PkScriptBlockJobKey -Job @{ Steps = @(@{ Name = 'a'; Run = $mainThreadBlock }) }) -eq 'Steps') "a scriptblock two levels down in a job value is found"
Test-Assert ((& (Get-Module ParallelKit) Get-PkScriptBlockJobKey -Job @{ Opts = [pscustomobject]@{ OnDone = $mainThreadBlock } }) -eq 'Opts') "a scriptblock in a [pscustomobject] property is found"
$bigBytes = [byte[]]::new(20MB)
$sw = [System.Diagnostics.Stopwatch]::StartNew()
$key = & (Get-Module ParallelKit) Get-PkScriptBlockJobKey -Job @{ Data = $bigBytes; Paths = [string[]]::new(200000) }
$sw.Stop()
Test-Assert ($null -eq $key -and $sw.Elapsed.TotalSeconds -lt 1) ("a 20 MB byte[] and a 200k string[] are skipped, not walked (" + [int]$sw.Elapsed.TotalMilliseconds + "ms)")
$sink = [System.Collections.ArrayList]::Synchronized([System.Collections.ArrayList]::new())
for ($i = 0; $i -lt 20000; $i++) { $null = $sink.Add([pscustomobject]@{ N = $i }) }
$writer = [PowerShell]::Create()
$null = $writer.AddScript('param($s) while ($true) { $null = $s.Add(1); $s.RemoveAt(0) }').AddArgument($sink)
$writerHandle = $writer.BeginInvoke()
$scanError = $null
$sw = [System.Diagnostics.Stopwatch]::StartNew()
while ($sw.Elapsed.TotalSeconds -lt 3 -and $null -eq $scanError) {
    try { $null = & (Get-Module ParallelKit) Get-PkScriptBlockJobKey -Job @{ Sink = $sink } } catch { $scanError = $_ }
}
$null = $writer.BeginStop($null, $null)
$writer.Dispose()
Test-Assert ($null -eq $scanError) ("scanning a collection other threads are changing doesn't throw (" + $scanError + ")")

# With no Initialize-ParallelKit at all, starting a process sets up the
# kill-on-close job object, and leaves the thread pool alone. Needs a fresh
# process.
$probeScript = Join-Path $env:TEMP ("pk-probe-" + [guid]::NewGuid().ToString("N") + ".ps1")
[System.IO.File]::WriteAllText($probeScript, @"
`$w0 = 0; `$io0 = 0
[System.Threading.ThreadPool]::GetMinThreads([ref]`$w0, [ref]`$io0)
. '$kitPath'
`$before = [PkChildProcessJob]::IsInitialized
`$j = Start-PkProcess -FilePath '$cmdExe' -Arguments '/c exit 0'
`$null = Wait-PkProcess -Process `$j.Proc -TimeoutMs 5000
`$w = 0; `$io = 0
[System.Threading.ThreadPool]::GetMinThreads([ref]`$w, [ref]`$io)
Write-Output ("before=" + `$before + " after=" + [PkChildProcessJob]::IsInitialized + " threads=" + `$w + " was=" + `$w0)
"@)
$probe = Invoke-PkProcessWithTimeout -FilePath $selfExe -Arguments ('-NoProfile -ExecutionPolicy Bypass -File "' + $probeScript + '"') -TimeoutMs 60000
[System.IO.File]::Delete($probeScript)
Test-Assert ($probe.Stdout -match 'before=False after=True') ("starting a process sets up child cleanup by itself (" + ([string]$probe.Stdout).Trim() + ")")
$probeThreads = -1; $probeWas = -2
if ($probe.Stdout -match 'threads=(\d+) was=(\d+)') { $probeThreads = [int]$Matches[1]; $probeWas = [int]$Matches[2] }
Test-Assert ($probeThreads -eq $probeWas) ("and leaves the thread pool's minimum alone (" + $probeThreads + ", was " + $probeWas + ")")

# A script run from a prompt (& script) keeps what it dot-sources in its own
# scope, out of a .GetNewClosure() block's sight; the kit's public functions are
# made global, so a closure can still call them. Needs a fresh process, started
# with -Command.
$promptScript = Join-Path $env:TEMP ("pk-prompt-" + [guid]::NewGuid().ToString("N") + ".ps1")
[System.IO.File]::WriteAllText($promptScript, @"
. '$kitPath'
`$b = Invoke-PkProcessBatch -Commands @(@{ FilePath = '$cmdExe'; Arguments = '/c exit 7' })
Write-Output ('batch=' + `$b.Results.Count + ',' + `$b.Results[0].ExitCode)
`$tag = 'ok'
`$closure = Invoke-PkRun { Test-PkCancelRequested | Out-Null; 'closure=' + `$tag }.GetNewClosure()
Write-Output `$closure
"@)
$prompt = Invoke-PkProcessWithTimeout -FilePath $selfExe -Arguments (ConvertTo-PkArgumentString @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-Command', ("& '" + $promptScript + "'"))) -TimeoutMs 60000
[System.IO.File]::Delete($promptScript)
Test-Assert ($prompt.Stdout -match 'batch=1,7') ("a batch works in a script run from a prompt (" + ([string]$prompt.Stdout + [string]$prompt.Stderr).Trim() + ")")
Test-Assert ($prompt.Stdout -match 'closure=ok') "and so does a .GetNewClosure() block that calls a kit function"
# Pasted into a larger script under strict mode, only the kit's functions
# are made global: the script's own (here one defined after the kit, and
# one before) are left alone, and loading raises no errors.
$embedScript = Join-Path $env:TEMP ("pk-embed-" + [guid]::NewGuid().ToString("N") + ".ps1")
[System.IO.File]::WriteAllText($embedScript, "Set-StrictMode -Version Latest`r`n`$ErrorActionPreference = 'Stop'`r`nfunction Get-HarnessBefore { 1 }`r`n`$fnAst = 'mine'`r`n" +
    [System.IO.File]::ReadAllText($kitPs1) +
    "`r`nfunction Get-HarnessAfter { 2 }`r`nWrite-Output ('kitGlobal=' + [bool](Get-ChildItem Function: | Where-Object { `$_.Name -eq 'Start-PkProcess' }))`r`nWrite-Output ('caller var=' + `$fnAst)`r`n")
$embed = Invoke-PkProcessWithTimeout -FilePath $selfExe -Arguments (ConvertTo-PkArgumentString @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-Command', ("& '" + $embedScript + "'; 'before global=' + [bool](Get-Command Get-HarnessBefore -ErrorAction SilentlyContinue); 'after global=' + [bool](Get-Command Get-HarnessAfter -ErrorAction SilentlyContinue); 'kit global=' + [bool](Get-Command Start-PkProcess -ErrorAction SilentlyContinue)"))) -TimeoutMs 60000
[System.IO.File]::Delete($embedScript)
$embedOut = ([string]$embed.Stdout + [string]$embed.Stderr).Trim()
Test-Assert ($embedOut -match 'kit global=True' -and $embedOut -match 'before global=False' -and $embedOut -match 'after global=False' -and $embedOut -match 'caller var=mine' -and [string]::IsNullOrWhiteSpace([string]$embed.Stderr)) ("pasted into a larger script, only the kit's functions are made global, without errors or touching the script's variables (" + ($embedOut -replace '\s+', ' ') + ")")

# Loading the kit in Constrained Language Mode fails with a message that
# says so. Needs a fresh process: the mode can't be set back.
$clmScript = Join-Path $env:TEMP ("pk-clm-" + [guid]::NewGuid().ToString("N") + ".ps1")
[System.IO.File]::WriteAllText($clmScript, @"
`$ExecutionContext.SessionState.LanguageMode = 'ConstrainedLanguage'
try { . '$kitPath'; Write-Output 'loaded' } catch { Write-Output ('error: ' + `$_) }
"@)
$clm = Invoke-PkProcessWithTimeout -FilePath $selfExe -Arguments ('-NoProfile -ExecutionPolicy Bypass -File "' + $clmScript + '"') -TimeoutMs 60000
[System.IO.File]::Delete($clmScript)
Test-Assert ($clm.Stdout -like '*ConstrainedLanguage mode, but the kit needs FullLanguage*') ("loading in Constrained Language Mode fails with a message naming the problem (" + ([string]$clm.Stdout).Trim() + ")")

# The dispatcher leaves the pool alone, whatever its concurrency.
$feed = @{ Given = $false }
$null = Invoke-PkProcessDispatch -MaxConcurrent 100 -GroupProvider { return $null } -JobBuilder { param($g) } -JobFinalize { param($j, $p) }
$w = 0; $io = 0
[System.Threading.ThreadPool]::GetMinThreads([ref]$w, [ref]$io)
Test-Assert ($w -eq $poolMinBefore) ("the dispatcher leaves the thread pool's minimum alone at -MaxConcurrent 100 (" + $w + ", was " + $poolMinBefore + ")")

# A one-line starter keeps the caller's job fields.
Reset-Harness
$feed = @{ Given = $false }
$seenTags = [System.Collections.Generic.List[object]]::new()
$d = Invoke-PkProcessDispatch -MaxConcurrent 2 `
    -GroupProvider { if ($feed.Given) { return $null }; $feed.Given = $true; return @{ Name = 's' } }.GetNewClosure() `
    -JobBuilder { param($g) return @(@{ FilePath = $cmdExe; Arguments = '/c exit 0'; Tag = 'first' }, @{ FilePath = $cmdExe; Arguments = '/c exit 0'; Tag = 'second' }) }.GetNewClosure() `
    -JobStarter { param($job) Start-PkProcess -FilePath $job.FilePath -Arguments $job.Arguments } `
    -JobFinalize { param($job, $pending) $r = Complete-PkProcess -Job $job; $seenTags.Add($job.Tag) }.GetNewClosure()
Test-Assert ($seenTags.Count -eq 2 -and ($seenTags -contains 'first') -and ($seenTags -contains 'second')) "a starter that is just 'Start-PkProcess ...' keeps the job's own fields for JobFinalize"
Test-Assert ($d.JobStarterFailedCount -eq 0 -and $d.GroupResults.Count -eq 1) "and the jobs run and complete normally"

# A message handler that throws.
Reset-Harness
Set-PkMessageHandler -Handler { param($Message, $Level) throw "log file locked" }
$results = [System.Collections.Generic.List[object]]::new()
$threw = $false
try {
    $out = Invoke-PkRunspaceBatch -MaxConcurrent 2 -JobParams (New-JobList -Jobs @(@{ Id = 1 }, @{ Id = 2 }, @{ Id = 3 })) `
        -WorkerScript { param([int]$Id) Write-PkMessage ("from " + $Id); if ($Id -eq 2) { throw "boom" }; return $Id } `
        -ResultHandler { param($r) $results.Add($r) }.GetNewClosure()
} catch { $threw = $true }
Set-PkMessageHandler -Handler { param($Message, $Level) $messageSink.Add(@{ Message = $Message; Level = $Level }) }.GetNewClosure()
Test-Assert (-not $threw -and $out.CrashedCount -eq 1 -and $results.Count -eq 2) "a message handler that throws doesn't take the run down"

# Stray output from a builder and from a provider.
Reset-Harness
$feed = @{ Given = $false }
$done = @{ Jobs = 0 }
$seenGroups = [System.Collections.Generic.HashSet[string]]::new()
$d = Invoke-PkProcessDispatch -MaxConcurrent 1 `
    -GroupProvider { if ($feed.Given) { return $null }; $feed.Given = $true; return @{ Name = 'b' } }.GetNewClosure() `
    -JobBuilder { param($g) $seenGroups.Add($g.Name); "noise"; return @{ FilePath = $cmdExe; Arguments = '/c exit 0' } }.GetNewClosure() `
    -JobFinalize { param($job, $pending) $null = Complete-PkProcess -Job $job; $done.Jobs++ }.GetNewClosure()
Test-Assert ($done.Jobs -eq 1 -and $d.GroupResults.Count -eq 1) "a job builder that lets stray output escape still gets its job run"
Test-Assert (@($script:messages | Where-Object { $_.Level -eq 'Warn' -and $_.Message -like '*-JobBuilder returned 2 value(s)*' }).Count -eq 1) "and the ignored values are reported"

Reset-Harness
$feed = @{ Next = 1 }
$results = [System.Collections.Generic.List[object]]::new()
$out = Invoke-PkRunspaceBatch -MaxConcurrent 2 -WorkerScript { param([int]$Id) return $Id } `
    -NextJobProvider { if ($feed.Next -gt 3) { return $null }; "noise"; $j = @{ Id = $feed.Next }; $feed.Next++; return $j }.GetNewClosure() `
    -ResultHandler { param($r) $results.Add($r) }.GetNewClosure()
Test-Assert ($results.Count -eq 3 -and $out.CrashedCount -eq 0) "a job provider that lets stray output escape still feeds its jobs"

# Working directory on the single-process helper.
$wdResult = Invoke-PkProcessWithTimeout -FilePath $cmdExe -Arguments '/c cd' -WorkingDirectory $env:SystemRoot
Test-Assert ($wdResult.Stdout.Trim() -ieq $env:SystemRoot) "Invoke-PkProcessWithTimeout honors -WorkingDirectory"

# A bad key in a fixed job list is caught before anything runs.
Reset-Harness
$ran = @{ Count = 0 }
$gate = [object]::new()
$threw = $false
try {
    $null = Invoke-PkRunspaceBatch -MaxConcurrent 1 `
        -JobParams (New-JobList -Jobs @(@{ Id = 1; Ran = $ran; Gate = $gate }, @{ Id = 2; Ran = $ran; Gate = $gate }, @{ Id = 3; Ran = $ran; Gate = $gate; Typo = 1 })) `
        -WorkerScript { param([int]$Id, $Ran, $Gate) [System.Threading.Monitor]::Enter($Gate); try { $Ran.Count++ } finally { [System.Threading.Monitor]::Exit($Gate) }; return $Id }
} catch { $threw = ($_.ToString() -like "*job 2 supplies 'Typo'*Nothing was started*") }
[System.Threading.Thread]::Sleep(300)
Test-Assert ($threw -and $ran.Count -eq 0) ("a bad key in -JobParams is reported before any worker starts (workers run: " + $ran.Count + ")")

# A callback built without .GetNewClosure() must add to the caller's
# $results, not to a collection of the kit's: if it were the one the kit
# loops over, the loop would never end. The guard throws instead of hanging.
Reset-Harness
$results = [System.Collections.Generic.List[object]]::new()
$loopGuard = @{ Calls = 0 }
$threw = $null
try {
    $null = Invoke-PkRunspaceBatch -MaxConcurrent 2 -JobParams (New-JobList -Jobs @(@{ Id = 1 }, @{ Id = 2 })) -WorkerScript { param([int]$Id) $Id } -ResultHandler {
        param($r)
        $loopGuard.Calls++
        if ($loopGuard.Calls -gt 20) { throw 'still looping after 20 handler calls' }
        $results.Add($r)
    }
} catch { $threw = $_.Exception.Message }
Test-Assert ($null -eq $threw -and $loopGuard.Calls -eq 2 -and $results.Count -eq 2) ("a -ResultHandler without a closure: `$results.Add reaches the caller's list and doesn't loop (calls=" + $loopGuard.Calls + ", count=" + $results.Count + ", threw=" + $threw + ")")

# The same on the abort-drain path, which collects results separately.
Reset-Harness
$results = [System.Collections.Generic.List[object]]::new()
$loopGuard = @{ Calls = 0 }
$poll = @{ Count = 0 }
$threw = $null
try {
    $null = Invoke-PkRunspaceBatch -MaxConcurrent 2 -JobParams (New-JobList -Jobs @(@{ Id = 1 }, @{ Id = 2 }, @{ Id = 3 })) -WorkerScript {
        param([int]$Id)
        # Finish only after the abort, and late enough that the main loop has
        # already handed over to the drain.
        for ($i = 0; $i -lt 100; $i++) { if (Test-PkCancelRequested) { break }; [System.Threading.Thread]::Sleep(50) }
        [System.Threading.Thread]::Sleep(500)
        return $Id
    } -PollCallback { $poll.Count++; if ($poll.Count -eq 3) { Request-PkAbort } }.GetNewClosure() -ResultHandler {
        param($r)
        $loopGuard.Calls++
        if ($loopGuard.Calls -gt 20) { throw 'still looping after 20 handler calls' }
        $results.Add($r)
    }
} catch { $threw = $_.Exception.Message }
# The wait message only appears when the drain had running jobs to collect,
# so this also proves the results came through the drain, not the main loop.
$drained = @($script:messages | Where-Object { $_.Message -like '*Waiting for current jobs*' }).Count -eq 1
Test-Assert ($null -eq $threw -and $loopGuard.Calls -eq 2 -and $results.Count -eq 2 -and $drained) ("a -ResultHandler without a closure doesn't loop during an abort drain either (calls=" + $loopGuard.Calls + ", count=" + $results.Count + ", drained=" + $drained + ", threw=" + $threw + ")")

# A -JobCrashedHandler without a closure sees the caller's $results.
Reset-Harness
$results = [System.Collections.Generic.List[object]]::new()
$null = Invoke-PkRunspaceBatch -MaxConcurrent 1 -JobParams (New-JobList -Jobs @(@{ Id = 1 })) -WorkerScript { param([int]$Id) throw "x" } -JobCrashedHandler { param($e) $results.Add($e) }
Test-Assert ($results.Count -eq 1) ("a -JobCrashedHandler without a closure reaches the caller's `$results (count=" + $results.Count + ")")
Reset-Harness
Write-Host ""
}

# ==============================================================================
if (Test-HarnessSection 'Q' "edge cases - follow-up jobs, re-queued jobs, -JobParams shapes") {

# The dispatcher counts what JobFinalize queued, not what it returns: a
# return value claiming a requeue, with nothing queued, must not hang the group.
Reset-Harness
$done = @{ Groups = 0; Jobs = 0 }
$sw = [System.Diagnostics.Stopwatch]::StartNew()
$d = Invoke-HarnessOneGroupDispatch -Done $done -JobStarter $null -JobFinalize { param($job, $pending) $null = Complete-PkProcess -Job $job; $done.Jobs++; return @{ Requeued = $true } }.GetNewClosure()
$sw.Stop()
Test-Assert ($done.Groups -eq 1 -and $sw.Elapsed.TotalSeconds -lt 10) "a JobFinalize return value is ignored - claiming a requeue with nothing queued doesn't hang the dispatcher"

# Two follow-up jobs queued, with no return value: the group completes only
# after both.
Reset-Harness
$feed = @{ Given = $false }
$order = [System.Collections.Generic.List[string]]::new()
$state = @{ Split = $false }
$d = Invoke-PkProcessDispatch -MaxConcurrent 1 `
    -GroupProvider { if ($feed.Given) { return $null }; $feed.Given = $true; return @{ Name = 'split' } }.GetNewClosure() `
    -JobBuilder { param($g) return @{ FilePath = $cmdExe; Arguments = '/c exit 0' } }.GetNewClosure() `
    -JobFinalize {
        param($job, $pending)
        $null = Complete-PkProcess -Job $job
        $order.Add('job')
        if (-not $state.Split) {
            $state.Split = $true
            $pending.Enqueue(@{ FilePath = $cmdExe; Arguments = '/c exit 0' })
            $pending.Enqueue(@{ FilePath = $cmdExe; Arguments = '/c exit 0' })
        }
    }.GetNewClosure() `
    -GroupCompleteCallback { param($group) $order.Add('group') }.GetNewClosure()
Test-Assert (($order -join ',') -eq 'job,job,job,group') ("a group whose job queues two follow-ups completes only after both finish (order: " + ($order -join ',') + ")")

# The same job object put back on the queue, with a one-line starter.
Reset-Harness
$feed = @{ Given = $false }
$state = @{ Retried = $false; Finalized = 0 }
$threw = $false
try {
    $d = Invoke-PkProcessDispatch -MaxConcurrent 1 `
        -GroupProvider { if ($feed.Given) { return $null }; $feed.Given = $true; return @{ Name = 're' } }.GetNewClosure() `
        -JobBuilder { param($g) return @{ FilePath = $cmdExe; Arguments = '/c exit 0'; Tag = 'keep' } }.GetNewClosure() `
        -JobStarter { param($job) Start-PkProcess -FilePath $job.FilePath -Arguments $job.Arguments } `
        -JobFinalize {
            param($job, $pending)
            $null = Complete-PkProcess -Job $job
            $state.Finalized++
            if (-not $state.Retried) { $state.Retried = $true; $pending.Enqueue($job) }
        }.GetNewClosure()
} catch { $threw = $true }
Test-Assert (-not $threw -and $state.Finalized -eq 2 -and $d.GroupResults.Count -eq 1) "putting the SAME job object back on the queue runs it again cleanly"

# -JobParams: one bare hashtable, a plain array, and a bad entry.
Reset-Harness
$results = [System.Collections.Generic.List[object]]::new()
$oneJob = foreach ($n in @(7)) { @{ Id = $n } }
$out = Invoke-PkRunspaceBatch -MaxConcurrent 2 -JobParams $oneJob -WorkerScript { param([int]$Id) return $Id } -ResultHandler { param($r) $results.Add($r) }.GetNewClosure()
Test-Assert ($results.Count -eq 1 -and $results[0] -eq 7) "-JobParams accepts a job list that collapsed to a single hashtable"
$results = [System.Collections.Generic.List[object]]::new()
$out = Invoke-PkRunspaceBatch -MaxConcurrent 2 -JobParams @(@{ Id = 1 }, @{ Id = 2 }) -WorkerScript { param([int]$Id) return $Id } -ResultHandler { param($r) $results.Add($r) }.GetNewClosure()
Test-Assert ($results.Count -eq 2) "-JobParams accepts a plain array of hashtables"
$threw = $false
try { $null = Invoke-PkRunspaceBatch -MaxConcurrent 1 -JobParams @(@{ Id = 1 }, 'oops') -WorkerScript { param($Id) } } catch { $threw = ($_.ToString() -like '*entry 1 is not a hashtable*') }
Test-Assert $threw "-JobParams with a non-hashtable entry fails with a message naming the entry"
$threw = $false
try { $null = Invoke-PkRunspaceBatch -MaxConcurrent 1 -JobParams @(@{ Id = 1 }, $null) -WorkerScript { param($Id) } } catch { $threw = ($_.ToString() -like '*entry 1 is not a hashtable*') }
Test-Assert $threw "-JobParams with a `$null entry fails the same way"

# Keys named like a hashtable's own properties: $job.Keys is then that entry.
$propWorker = { param($Path, [Parameter(Mandatory)]$Keys, $Count, $Values) return ($Path + '|' + ($Keys -join ',') + '|' + $Count + '|' + ($Values -join ',')) }
$propGot = [System.Collections.Generic.List[object]]::new(); $propError = $null
try { $null = Invoke-PkRunspaceBatch -MaxConcurrent 1 -JobParams @(@{ Path = 'x'; Keys = @('a', 'b'); Count = 9; Values = @('v') }) -WorkerScript $propWorker -ResultHandler { param($r) $propGot.Add($r) }.GetNewClosure() } catch { $propError = [string]$_ }
Test-Assert ($propGot.Count -eq 1 -and $propGot[0] -eq 'x|a,b|9|v') ("-JobParams: keys named Keys, Count and Values reach the worker (" + ($propGot -join '; ') + $propError + ")")
$propGot = [System.Collections.Generic.List[object]]::new(); $propError = $null; $feed = @{ Given = $false }
try {
    $null = Invoke-PkRunspaceBatch -MaxConcurrent 1 -WorkerScript $propWorker -ResultHandler { param($r) $propGot.Add($r) }.GetNewClosure() -NextJobProvider {
        if ($feed.Given) { return $null }
        $feed.Given = $true; return @{ Path = 'x'; Keys = @('a', 'b'); Count = 9; Values = @('v') }
    }.GetNewClosure()
} catch { $propError = [string]$_ }
Test-Assert ($propGot.Count -eq 1 -and $propGot[0] -eq 'x|a,b|9|v') ("-NextJobProvider: the same (" + ($propGot -join '; ') + $propError + ")")
# And they don't hide what the job checks look for.
$propMissed = @(foreach ($propCase in @(
        @{ Name = 'a scriptblock next to Keys'; Job = @{ Path = { 1 }; Keys = 'Keys' }; Says = '*scriptblock*' },
        @{ Name = 'a scriptblock next to Values'; Job = @{ Path = @{ Values = 'v'; Run = { 1 } }; Keys = 'k' }; Says = '*scriptblock*' },
        @{ Name = 'an [ordered] one'; Job = @{ Path = [ordered]@{ Values = 'v'; Run = { 1 } }; Keys = 'k' }; Says = '*scriptblock*' })) {
    $propError = 'accepted'
    try { $null = Invoke-PkRunspaceBatch -MaxConcurrent 1 -JobParams @($propCase.Job) -WorkerScript { param($Path, $Keys) } } catch { $propError = [string]$_ }
    if ($propError -notlike $propCase.Says) { $propCase.Name + ': ' + $propError }
})
$propTwice = [hashtable]::new(); $propTwice['Keys'] = 'k'; $propTwice['Count'] = 1; $propTwice['Path'] = 1; $propTwice['path'] = 2
$propError = 'accepted'; $feed = @{ Given = $false }
try { $null = Invoke-PkRunspaceBatch -MaxConcurrent 1 -WorkerScript $propWorker -NextJobProvider { if ($feed.Given) { return $null }; $feed.Given = $true; return $propTwice }.GetNewClosure() } catch { $propError = [string]$_ }
if ($propError -notlike '*differ only in case*') { $propMissed += 'two keys differing in case: ' + $propError }
Test-Assert ($propMissed.Count -eq 0) ("a key named Keys, Count or Values doesn't hide a scriptblock or a repeated key (missed: " + ($propMissed -join '; ') + ")")

# A shared budget leaves the thread pool's minimum alone too.
$bigBudget = [System.Threading.SemaphoreSlim]::new(150, 150)
$null = Invoke-PkProcessDispatch -MaxConcurrent $bigBudget -GroupProvider { return $null } -JobBuilder { param($g) } -JobFinalize { param($j, $p) }
$w = 0; $io = 0
[System.Threading.ThreadPool]::GetMinThreads([ref]$w, [ref]$io)
Test-Assert ($w -eq $poolMinBefore) ("and with a shared budget of 150 (" + $w + ", was " + $poolMinBefore + ")")
$bigBudget.Dispose()
Write-Host ""
}

# ==============================================================================
if (Test-HarnessSection 'R' "edge cases - group identity, .Group, large batches") {

# Two groups that compare equal keep separate job counts.
Reset-Harness
$feed = @{ Index = 0 }
$order = [System.Collections.Generic.List[string]]::new()
$groupsSeen = [System.Collections.Generic.List[object]]::new()
$d = Invoke-PkProcessDispatch -MaxConcurrent 1 -MaxQueueAhead 2 `
    -GroupProvider { if ($feed.Index -ge 2) { return $null }; $feed.Index++; return 'Group 1' }.GetNewClosure() `
    -JobBuilder { param($g) return @(@{ FilePath = $cmdExe; Arguments = '/c exit 0' }, @{ FilePath = $cmdExe; Arguments = '/c exit 0' }) }.GetNewClosure() `
    -JobFinalize { param($job, $pending) $null = Complete-PkProcess -Job $job; $order.Add('job'); $groupsSeen.Add($job.Group) }.GetNewClosure() `
    -GroupCompleteCallback { param($group) $order.Add('group') }.GetNewClosure()
Test-Assert (($order -join ',') -eq 'job,job,group,job,job,group') ("two groups with the same name each complete after their own two jobs (order: " + ($order -join ',') + ")")
Test-Assert ($d.GroupResults.Count -eq 2) "and both are reported"
Test-Assert ($groupsSeen.Count -eq 4 -and @($groupsSeen | Where-Object { $_ -ne 'Group 1' }).Count -eq 0) "each job carries its group value as .Group"

# A follow-up job inherits .Group as well as its place in the group.
Reset-Harness
$feed = @{ Given = $false }
$state = @{ Split = $false }
$groupsSeen = [System.Collections.Generic.List[object]]::new()
$d = Invoke-PkProcessDispatch -MaxConcurrent 1 `
    -GroupProvider { if ($feed.Given) { return $null }; $feed.Given = $true; return 'only' }.GetNewClosure() `
    -JobBuilder { param($g) return @{ FilePath = $cmdExe; Arguments = '/c exit 0' } }.GetNewClosure() `
    -JobFinalize {
        param($job, $pending)
        $null = Complete-PkProcess -Job $job
        $groupsSeen.Add($job.Group)
        if (-not $state.Split) { $state.Split = $true; $pending.Enqueue(@{ FilePath = $cmdExe; Arguments = '/c exit 0' }) }
    }.GetNewClosure()
Test-Assert ($groupsSeen.Count -eq 2 -and $groupsSeen[1] -eq 'only') "a follow-up job gets its group's .Group too"

# A re-run job gets a fresh stopwatch.
Reset-Harness
$feed = @{ Given = $false }
$state = @{ Retried = $false }
$watches = [System.Collections.Generic.List[object]]::new()
$d = Invoke-PkProcessDispatch -MaxConcurrent 1 `
    -GroupProvider { if ($feed.Given) { return $null }; $feed.Given = $true; return @{ Name = 'sw' } }.GetNewClosure() `
    -JobBuilder { param($g) return @{ FilePath = $cmdExe; Arguments = '/c exit 0' } }.GetNewClosure() `
    -JobStarter { param($job) Start-PkProcess -FilePath $job.FilePath -Arguments $job.Arguments } `
    -JobFinalize {
        param($job, $pending)
        $null = Complete-PkProcess -Job $job
        $watches.Add($job.Stopwatch)
        if (-not $state.Retried) { $state.Retried = $true; $pending.Enqueue($job) }
    }.GetNewClosure()
Test-Assert ($watches.Count -eq 2 -and $null -ne $watches[1] -and -not [object]::ReferenceEquals($watches[0], $watches[1])) "a job that goes around again gets a fresh stopwatch"

# A large batch isn't slowed by walking the queue per job: stub starter and
# poll, so this times the dispatcher's bookkeeping. 20,000 jobs should take
# about 4 times as long as 5,000 in the same run; a per-job walk measured about
# 9, and the test fails at 8. A 45 s ceiling catches a gross slowdown per job.
Reset-Harness
function Measure-HarnessBookkeeping {
    param([int]$Count)
    $feed = @{ Given = $false }
    $done = @{ Count = 0 }
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $null = Invoke-PkProcessDispatch -MaxConcurrent 1000 `
        -GroupProvider { if ($feed.Given) { return $null }; $feed.Given = $true; return @{ Name = 'big' } }.GetNewClosure() `
        -JobBuilder { param($g) $jobs = [System.Collections.Generic.List[hashtable]]::new(); for ($i = 0; $i -lt $Count; $i++) { $jobs.Add(@{ Id = $i }) }; return $jobs }.GetNewClosure() `
        -JobStarter { param($job) return $job } -JobPollCompleted { param($job) return $true } `
        -JobFinalize { param($job, $pending) $done.Count++ }.GetNewClosure()
    $sw.Stop()
    return @{ Done = $done.Count; Seconds = $sw.Elapsed.TotalSeconds }
}
$small = [Math]::Min((Measure-HarnessBookkeeping -Count 5000).Seconds, (Measure-HarnessBookkeeping -Count 5000).Seconds)
$big = Measure-HarnessBookkeeping -Count 20000
$ratio = $big.Seconds / [Math]::Max($small, 0.001)
Test-Assert ($big.Done -eq 20000) "a 20,000-job group runs to completion"
Test-Assert ($ratio -lt 8 -and $big.Seconds -lt 45) ("and the dispatcher's own bookkeeping grows in step with the job count (" + [math]::Round($big.Seconds, 1) + "s for 20,000 jobs, " + [math]::Round($ratio, 1) + " times 5,000's " + [math]::Round($small, 2) + "s; linear is about 4)")
Write-Host ""
}

# ==============================================================================
if (Test-HarnessSection 'S' "edge cases - abort timing, strict mode, stale types, sleep, -IgnoreAbort") {

# Invoke-PkProcessWithTimeout stops promptly on an abort. The abort is
# raised from another thread while the main thread is inside the wait.
Reset-Harness
$abortTimer = [PowerShell]::Create()
$null = $abortTimer.AddScript({ [System.Threading.Thread]::Sleep(700); [PkConsoleCtrl]::AbortRequested = $true })
$abortTimerHandle = $abortTimer.BeginInvoke()
$threw = $false
$sw = [System.Diagnostics.Stopwatch]::StartNew()
try { $null = Invoke-PkProcessWithTimeout -FilePath $pingExe -Arguments '-n 30 127.0.0.1' -TimeoutMs 25000 } catch { $threw = ($_.ToString() -like '*being aborted*') }
$sw.Stop()
Test-Assert ($threw -and $sw.Elapsed.TotalSeconds -lt 6) ("Invoke-PkProcessWithTimeout stops its program when the run is aborted (" + [math]::Round($sw.Elapsed.TotalSeconds, 1) + "s, time limit was 25s)")
Test-Assert (@($script:messages | Where-Object { $_.Message -like '*Abort requested*' }).Count -eq 1) "and the abort is announced"
$null = $abortTimer.EndInvoke($abortTimerHandle); $abortTimer.Dispose()

# A window close gets no drain, so its announcement mustn't say it waits.
Reset-Harness
[PkConsoleCtrl]::IsCloseEvent = $true
[PkConsoleCtrl]::AbortRequested = $true
$null = Test-PkAbortSignal
$closeMessage = @($script:messages | Where-Object { $_.Message -like '*Window close detected*' })
Test-Assert ($closeMessage.Count -eq 1 -and $closeMessage[0].Message -notlike '*please wait*' -and $closeMessage[0].Message -like '*stopping*') ("a window close is announced as stopping jobs, not waiting for them (" + (@($closeMessage | ForEach-Object { $_.Message }) -join ' | ') + ")")
Reset-PkAbortState

# The same inside a worker, which sees the run's canceled token rather than the
# abort flag.
Reset-Harness
$poll = @{ Count = 0 }
$workerErrors = [System.Collections.Generic.List[object]]::new()
$sw = [System.Diagnostics.Stopwatch]::StartNew()
$out = Invoke-PkRunspaceBatch -MaxConcurrent 1 -JobParams @{ PingExe = $pingExe } -AbortTimeoutSeconds 20 `
    -WorkerScript { param($PingExe) try { $null = Invoke-PkProcessWithTimeout -FilePath $PingExe -Arguments '-n 30 127.0.0.1' -TimeoutMs 25000; return 'finished' } catch { return [string]$_ } } `
    -ResultHandler { param($r) $workerErrors.Add($r) }.GetNewClosure() `
    -PollCallback { $poll.Count++; if ($poll.Count -eq 6) { Request-PkAbort } }.GetNewClosure()
$sw.Stop()
Test-Assert ($workerErrors.Count -eq 1 -and $workerErrors[0] -like '*being aborted*' -and $sw.Elapsed.TotalSeconds -lt 8 -and $out.ForceStoppedCount -eq 0) ("inside a worker it stops on the run's abort too (" + [math]::Round($sw.Elapsed.TotalSeconds, 1) + "s)")

Reset-Harness
$sw = [System.Diagnostics.Stopwatch]::StartNew()
$threw = $false
try { $null = Invoke-PkProcessWithTimeout -FilePath $pingExe -Arguments '-n 30 127.0.0.1' -TimeoutMs 900 } catch { $threw = ($_.ToString() -like '*did not exit within 900ms*') }
Test-Assert ($threw -and $sw.Elapsed.TotalSeconds -lt 5) "the plain time limit still works and reports itself as a timeout"
$quick = Invoke-PkProcessWithTimeout -FilePath $cmdExe -Arguments '/c exit 9'
Test-Assert ($quick.ExitCode -eq 9) "and a program that finishes in time is returned normally"

# Reset-PkAbortState part-way through a run leaves the run armed.
Reset-Harness
$mid = @{ ArmedAfterReset = $false; AbortCleared = $false; SecondPhase = 0 }
Invoke-PkRun -ScriptBlock {
    Request-PkAbort
    $null = Test-PkAbortSignal
    Reset-PkAbortState
    $mid.ArmedAfterReset = [PkConsoleCtrl]::RunActive
    $mid.AbortCleared    = -not (Test-PkAbortSignal)
    $second = Invoke-PkProcessBatch -Commands @(@{ FilePath = $cmdExe; Arguments = '/c exit 0' }) -MaxConcurrent 1
    if (-not $second.Aborted) { $mid.SecondPhase = $second.Results.Count }
}.GetNewClosure()
Test-Assert ($mid.ArmedAfterReset -eq $true) "Reset-PkAbortState inside a run leaves Ctrl+C handling armed"
Test-Assert ($mid.AbortCleared -and $mid.SecondPhase -eq 1) "and the next phase of that run then works normally"
Test-Assert ([PkConsoleCtrl]::RunActive -eq $false) "the run still disarms at its own end"

# A worker that turns strict mode on can still use the kit's functions.
Reset-Harness
$results = [System.Collections.Generic.List[object]]::new()
$out = Invoke-PkRunspaceBatch -MaxConcurrent 1 -JobParams @{ CmdExe = $cmdExe } `
    -WorkerScript {
        param($CmdExe)
        Set-StrictMode -Version Latest   # pk:ignore
        $batch = Invoke-PkProcessBatch -Commands @(@{ FilePath = $CmdExe; Arguments = '/c exit 0' }, @{ FilePath = 'C:\no\such\program.exe' }) -MaxConcurrent 2
        $single = Invoke-PkProcessWithTimeout -FilePath $CmdExe -Arguments '/c exit 6'
        Write-PkMessage "strict worker done"
        return ("results=" + $batch.Results.Count + " exit=" + $single.ExitCode)
    } -ResultHandler { param($r) $results.Add($r) }.GetNewClosure()
Test-Assert ($out.CrashedCount -eq 0 -and $results.Count -eq 1 -and $results[0] -eq 'results=2 exit=6') ("the kit's process functions work inside a worker that runs under strict mode (" + ($results -join '') + ")")

# Loading the kit into a session that holds an older copy's compiled types
# says so clearly. Needs a fresh process with stand-in "old" types.
$staleScript = Join-Path $env:TEMP ("pk-stale-" + [guid]::NewGuid().ToString("N") + ".ps1")
[System.IO.File]::WriteAllText($staleScript, @"
Add-Type -TypeDefinition 'public static class PkConsoleCtrl { } public static class PkState { }'
try { . '$kitPath'; Write-Output 'LOADED' } catch { Write-Output ('REFUSED: ' + `$_) }
"@)
$stale = Invoke-PkProcessWithTimeout -FilePath $selfExe -Arguments ('-NoProfile -ExecutionPolicy Bypass -File "' + $staleScript + '"') -TimeoutMs 60000
[System.IO.File]::Delete($staleScript)
Test-Assert ($stale.Stdout -like '*REFUSED:*a different version of the kit*start a new one*') ("loading the kit over another version's types is refused with a clear message (" + ([string]$stale.Stdout).Trim() + ")")

# Invoke-PkRun keeps the PC from idle-sleeping only while it runs. Checked
# on this thread: SetThreadExecutionState returns the thread's previous
# state. The system-wide flag says nothing, since other programs may hold it.
if (-not ([System.Management.Automation.PSTypeName]'PkThreadStateProbe').Type) {
    Add-Type -TypeDefinition 'using System; using System.Runtime.InteropServices; public static class PkThreadStateProbe { [DllImport("kernel32.dll")] public static extern uint SetThreadExecutionState(uint f); }'
}
$esContinuous = [uint32]2147483648
$esKeepAwake  = [uint32]2147483649
Reset-Harness
$awakeDuring = Invoke-PkRun -ScriptBlock { return [PkThreadStateProbe]::SetThreadExecutionState($esKeepAwake) }.GetNewClosure()
$awakeAfter  = [PkThreadStateProbe]::SetThreadExecutionState($esContinuous)
Test-Assert ($awakeDuring -eq $esKeepAwake -and $awakeAfter -eq $esContinuous) ("Invoke-PkRun blocks idle sleep during the run and lifts it afterwards (during 0x" + ([uint32]$awakeDuring).ToString("X8") + ", after 0x" + ([uint32]$awakeAfter).ToString("X8") + ")")
$awakeOptOut = Invoke-PkRun -KeepAwake $false -ScriptBlock { return [PkThreadStateProbe]::SetThreadExecutionState($esContinuous) }.GetNewClosure()
Test-Assert ($awakeOptOut -eq $esContinuous) "-KeepAwake `$false leaves sleep alone"

# Cleanup programs can still be run while an abort is in force.
Reset-Harness
Request-PkAbort
$null = Test-PkAbortSignal
$threw = $false
try { $null = Invoke-PkProcessWithTimeout -FilePath $pingExe -Arguments '-n 3 127.0.0.1' } catch { $threw = ($_.ToString() -like '*being aborted*') }
Test-Assert $threw "while an abort is in force, the helper stops a program by default"
$cleanup = $null
try { $cleanup = Invoke-PkProcessWithTimeout -FilePath $pingExe -Arguments '-n 3 127.0.0.1' -IgnoreAbort } catch { }   # checked below: no result fails the assertion
Test-Assert ($null -ne $cleanup -and $cleanup.ExitCode -eq 0) "-IgnoreAbort lets a cleanup program run to the end during an abort"

# During an abort, no program starts, however quick; each writes a file, so a
# start would leave a trace.
$quickDir = Join-Path $env:TEMP ("pk-harness-quick-" + $PID)
$null = New-Item -ItemType Directory -Force -Path $quickDir
$quickError = $null
try { $null = Invoke-PkProcessWithTimeout -FilePath $cmdExe -Arguments ('/c echo ran> "' + $quickDir + '\abort.txt"') } catch { $quickError = [string]$_ }
Test-Assert ($quickError -like "*wasn't started because the run is being aborted*" -and -not (Test-Path -LiteralPath ($quickDir + '\abort.txt'))) ("during an abort, a quick program isn't started (" + $quickError + ")")
$quick = $null
try { $quick = Invoke-PkProcessWithTimeout -FilePath $cmdExe -Arguments ('/c echo ran> "' + $quickDir + '\ignore.txt"') -IgnoreAbort } catch { }   # checked below: no result fails the assertion
Test-Assert ($null -ne $quick -and (Test-Path -LiteralPath ($quickDir + '\ignore.txt'))) "-IgnoreAbort still runs it"
Reset-Harness
# The same in a worker, when its run is canceled rather than aborted.
$quickCts = [System.Threading.CancellationTokenSource]::new()
$quickCrash = [System.Collections.Generic.List[string]]::new()
$quickPolls = @{ Count = 0 }
$null = Invoke-PkRunspaceBatch -MaxConcurrent 1 -Cts $quickCts -AbortTimeoutSeconds 20 -JobParams (New-JobList -Jobs @(@{ Cmd = $cmdExe; Dir = $quickDir })) `
    -PollCallback { $quickPolls.Count++; if ($quickPolls.Count -eq 3) { $quickCts.Cancel() } }.GetNewClosure() `
    -JobCrashedHandler { param($e) $quickCrash.Add([string]$e.Exception.InnerException.Message) }.GetNewClosure() -WorkerScript {
        param($Cmd, $Dir)
        $waited = [System.Diagnostics.Stopwatch]::StartNew()
        while (-not (Test-PkCancelRequested) -and $waited.Elapsed.TotalSeconds -lt 15) { [System.Threading.Thread]::Sleep(20) }
        $null = Invoke-PkProcessWithTimeout -FilePath $Cmd -Arguments ('/c echo ran> "' + $Dir + '\ignored.txt"') -IgnoreAbort
        $null = Invoke-PkProcessWithTimeout -FilePath $Cmd -Arguments ('/c echo ran> "' + $Dir + '\cancel.txt"')
    }
Test-Assert ($quickCrash.Count -eq 1 -and $quickCrash[0] -like "*wasn't started because the run is being aborted*" -and -not (Test-Path -LiteralPath ($quickDir + '\cancel.txt')) -and (Test-Path -LiteralPath ($quickDir + '\ignored.txt'))) ("in a worker whose run is canceled, a quick program isn't started, except with -IgnoreAbort (" + ($quickCrash -join '; ') + ")")
$quickCts.Dispose()
Remove-Item -LiteralPath $quickDir -Recurse -Force -ErrorAction SilentlyContinue

# A job's own Group field is left alone.
Reset-Harness
$feed = @{ Given = $false }
$groupsSeen = [System.Collections.Generic.List[object]]::new()
$d = Invoke-PkProcessDispatch -MaxConcurrent 2 `
    -GroupProvider { if ($feed.Given) { return $null }; $feed.Given = $true; return 'the-group' }.GetNewClosure() `
    -JobBuilder { param($g) return @(@{ FilePath = $cmdExe; Arguments = '/c exit 0'; Group = 'mine' }, @{ FilePath = $cmdExe; Arguments = '/c exit 0' }) }.GetNewClosure() `
    -JobFinalize { param($job, $pending) $null = Complete-PkProcess -Job $job; $groupsSeen.Add($job.Group) }.GetNewClosure()
Test-Assert ($groupsSeen.Count -eq 2 -and ($groupsSeen -contains 'mine') -and ($groupsSeen -contains 'the-group')) "a job's own Group field is kept; a job without one gets the group"

# The safety check looks inside functions defined in the worker script.
$f = Test-PkWorkerSafety -WorkerScript { param($Id) function Get-Inner { return $script:cache }; $script:top = 1; return (Get-Inner) }
Test-Assert ($f.Count -eq 1 -and $f[0].Rule -eq 'ScriptVariable') "`$script: inside a function defined in the worker script is flagged (the worker's own top level still isn't)"
Write-Host ""
}

# ==============================================================================
if (Test-HarnessSection 'T' "edge cases - tokens in workers, batch result fields, aborted groups") {
Reset-Harness
# A dispatcher inside a worker, given a token of the worker's own making,
# must still stop on an abort - not run its processes to the end.
$ownTokenEngine = {
    param([string]$PingExe)
    $mineInWorker = [System.Threading.CancellationTokenSource]::new()
    $feed = @{ Given = $false }
    $d = Invoke-PkProcessDispatch -MaxConcurrent 1 -AbortTimeoutSeconds 1 -CancelToken $mineInWorker.Token `
        -GroupProvider { if ($feed.Given) { return $null }; $feed.Given = $true; return 'g' }.GetNewClosure() `
        -JobBuilder { param($g) return @(@{ FilePath = $PingExe; Arguments = '-n 30 127.0.0.1' }, @{ FilePath = $PingExe; Arguments = '-n 30 127.0.0.1' }) }.GetNewClosure() `
        -JobFinalize { param($job, $pending) $null = Complete-PkProcess -Job $job }
    return @{ Aborted = $d.Aborted; OwnCanceled = $mineInWorker.IsCancellationRequested }
}
$results = [System.Collections.Generic.List[hashtable]]::new()
$poll = @{ Count = 0 }
$sw = [System.Diagnostics.Stopwatch]::StartNew()
$out = Invoke-PkRunspaceBatch -WorkerScript $ownTokenEngine -JobParams @{ PingExe = $pingExe } -MaxConcurrent 1 -AbortTimeoutSeconds 20 `
    -ResultHandler { param($r) $results.Add($r) }.GetNewClosure() `
    -PollCallback { $poll.Count++; if ($poll.Count -eq 15) { Request-PkAbort } }.GetNewClosure()
$sw.Stop()
Test-Assert ($out.ForceStoppedCount -eq 0 -and $results.Count -eq 1 -and $results[0].Aborted) ("a dispatcher in a worker with its own -CancelToken stops on an abort (force-stopped " + $out.ForceStoppedCount + ", " + [int]$sw.Elapsed.TotalSeconds + "s)")
Test-Assert ($results.Count -eq 1 -and -not $results[0].OwnCanceled) "without canceling the worker's own token"
Test-Assert ([PkState]::SourceCount -eq 0) "and nothing is left registered"

# Every batch result has every documented field, so a strict-mode caller
# can read any of them without a "property cannot be found" error.
Reset-Harness
# Results are objects with their fields in a fixed order, so Format-Table
# shows them readably.
function Get-HarnessShape($o) { if ($o -isnot [System.Management.Automation.PSCustomObject]) { return '(not an object)' }; return ($o.PSObject.Properties.Name -join ',') }
$shapeBatch = Invoke-PkProcessBatch -Commands @(@{ FilePath = $cmdExe; Arguments = '/c exit 0' })
Test-Assert ((Get-HarnessShape $shapeBatch) -eq 'Results,Aborted,ForceKilledCount') ("a batch returns an object (" + (Get-HarnessShape $shapeBatch) + ")")
Test-Assert ((Get-HarnessShape $shapeBatch.Results[0]) -eq 'Command,ExitCode,Stdout,Stderr,StreamTimedOut,StreamError,StartError,Aborted,TimedOut,Duration,StdoutDroppedChars,StderrDroppedChars') ("each batch result is an object, fields in order (" + (Get-HarnessShape $shapeBatch.Results[0]) + ")")
$shapeOne = Invoke-PkProcessWithTimeout -FilePath $cmdExe -Arguments '/c exit 0'
Test-Assert ((Get-HarnessShape $shapeOne) -eq 'ExitCode,Stdout,Stderr,StreamTimedOut,StreamError,Duration,StdoutDroppedChars,StderrDroppedChars') ("Invoke-PkProcessWithTimeout returns an object (" + (Get-HarnessShape $shapeOne) + ")")
$shapeDispatch = Invoke-PkProcessDispatch -MaxConcurrent 1 -GroupProvider { return $null } -JobBuilder { param($g) } -JobFinalize { param($j, $p) }
Test-Assert ((Get-HarnessShape $shapeDispatch) -eq 'GroupResults,Aborted,ForceKilledCount,JobStarterFailedCount') ("the dispatcher returns an object (" + (Get-HarnessShape $shapeDispatch) + ")")
$shapeJobs = Invoke-PkRunspaceBatch -MaxConcurrent 1 -JobParams @{ Id = 1 } -WorkerScript { param($Id) }
Test-Assert ((Get-HarnessShape $shapeJobs) -eq 'ForceStoppedCount,CrashedCount,Aborted,Crashed,Errors') ("runspace jobs return an object (" + (Get-HarnessShape $shapeJobs) + ")")
$shapeFindings = Test-PkWorkerSafety -WorkerScript { param($Id) $null = [Func[int]]{ 1 } }
$shapeFinding = $shapeFindings[0]
Test-Assert ((Get-HarnessShape $shapeFinding) -eq 'Rule,Where,Line,Text') ("worker-safety findings are objects (" + (Get-HarnessShape $shapeFinding) + ")")
Test-Assert ((Get-HarnessShape (Initialize-ParallelKit)) -eq 'AbortHandler,ChildProcessJob,Version,StartMode') "Initialize-ParallelKit returns an object"

$fields = @('Command', 'ExitCode', 'Stdout', 'Stderr', 'StreamTimedOut', 'StreamError', 'StartError', 'Aborted', 'TimedOut', 'Duration')
$batch = Invoke-PkProcessBatch -MaxConcurrent 1 -Commands @(
    @{ FilePath = $cmdExe; Arguments = '/c exit 0' },
    @{ FilePath = 'C:\definitely\not\here.exe' })
$missing = foreach ($r in $batch.Results) { foreach ($k in $fields) { if ($r.PSObject.Properties.Name -notcontains $k) { $k } } }
Test-Assert ($batch.Results.Count -eq 2 -and @($missing).Count -eq 0) ("batch results for a finished and an unstartable command carry every field (missing: " + (@($missing) -join ', ') + ")")

# An abort already in force: nothing starts, every command comes back Aborted.
Reset-Harness
Request-PkAbort
$batch = Invoke-PkProcessBatch -MaxConcurrent 1 -Commands @(@{ FilePath = $cmdExe; Arguments = '/c exit 0' }, @{ FilePath = $cmdExe; Arguments = '/c exit 0' })
$missing = foreach ($r in $batch.Results) { foreach ($k in $fields) { if ($r.PSObject.Properties.Name -notcontains $k) { $k } } }
Test-Assert ($batch.Aborted -and $batch.Results.Count -eq 2 -and @($batch.Results | Where-Object { $_.Aborted }).Count -eq 2) "batch: commands an abort kept from starting come back marked Aborted"
Test-Assert (@($missing).Count -eq 0) ("and their results carry every field too (missing: " + (@($missing) -join ', ') + ")")
Reset-PkAbortState

# -TimeoutSeconds kills a program that overruns; the rest run normally.
Reset-Harness
$completed = [System.Collections.Generic.List[object]]::new()
$sw = [System.Diagnostics.Stopwatch]::StartNew()
$batch = Invoke-PkProcessBatch -MaxConcurrent 2 -TimeoutSeconds 2 -OnComplete { param($c, $r) $completed.Add($r) }.GetNewClosure() -Commands @(
    @{ FilePath = $pingExe; Arguments = '-n 30 127.0.0.1'; Name = 'slow' },
    @{ FilePath = $cmdExe; Arguments = '/c exit 0'; Name = 'fast' })
$sw.Stop()
$slow = @($batch.Results | Where-Object { $_.Command['Name'] -eq 'slow' })
$fast = @($batch.Results | Where-Object { $_.Command['Name'] -eq 'fast' })
Test-Assert ($slow.Count -eq 1 -and $slow[0].TimedOut -and $slow[0].ExitCode -ne 0 -and $sw.Elapsed.TotalSeconds -lt 15) ("batch: -TimeoutSeconds kills an overrunning program and marks it TimedOut (" + [int]$sw.Elapsed.TotalSeconds + "s)")
Test-Assert ($fast.Count -eq 1 -and -not $fast[0].TimedOut -and $fast[0].ExitCode -eq 0 -and -not $batch.Aborted) "and the others finish normally, not TimedOut"
Test-Assert ($completed.Count -eq 2) "a timed-out program still goes through -OnComplete"
# A program whose own child holds the output open: the whole tree is killed,
# so the output closes at once instead of after the 15-second stream wait.
$sw = [System.Diagnostics.Stopwatch]::StartNew()
$batch = Invoke-PkProcessBatch -MaxConcurrent 1 -TimeoutSeconds 2 -Commands @(@{ FilePath = $cmdExe; Arguments = ('/c ""' + $pingExe + '" -n 30 127.0.0.1"') })
$sw.Stop()
$r = @($batch.Results)[0]
Test-Assert ($r.TimedOut -and -not $r.StreamTimedOut -and $sw.Elapsed.TotalSeconds -lt 10) ("batch: a timeout kills the program's children too (" + [int]$sw.Elapsed.TotalSeconds + "s, StreamTimedOut=" + $r.StreamTimedOut + ")")
$j = Start-PkProcess -FilePath $cmdExe -Arguments '/c exit 0'
$null = Wait-PkProcess -Process $j.Proc -TimeoutMs 5000
Test-Assert (-not (Stop-PkProcessTree -Process $j.Proc)) "Stop-PkProcessTree reports `$false for a program that already exited"
$j.Proc.Dispose()

# Every other kill takes the children too: an Invoke-PkProcessWithTimeout
# overrun and an abort's force-stop. Each ping has its own count, to find a
# survivor by its command line.
function Get-HarnessPingCount([int]$Count) {
    return @(Get-CimInstance Win32_Process -Filter "Name = 'PING.EXE'" | Where-Object { $_.CommandLine -like ("*-n " + $Count + " 127.0.0.1*") }).Count
}
$nestedPing = { param($n) '/c ""' + $pingExe + '" -n ' + $n + ' 127.0.0.1"' }
try { $null = Invoke-PkProcessWithTimeout -FilePath $cmdExe -Arguments (& $nestedPing 41) -TimeoutMs 1500 } catch { }  # the overrun throw is expected
Test-Assert ((Get-HarnessPingCount 41) -eq 0) "Invoke-PkProcessWithTimeout: an overrun kills the program's children too"
Reset-Harness
$abortTimer = [PowerShell]::Create()
$null = $abortTimer.AddScript({ [System.Threading.Thread]::Sleep(1500); [PkConsoleCtrl]::AbortRequested = $true })
$abortTimerHandle = $abortTimer.BeginInvoke()
$batch = Invoke-PkProcessBatch -AbortTimeoutSeconds 1 -Commands @(@{ FilePath = $cmdExe; Arguments = (& $nestedPing 43) })
$null = $abortTimer.EndInvoke($abortTimerHandle); $abortTimer.Dispose()
$several = @(45, 46, 47 | ForEach-Object { Start-PkProcess -FilePath $cmdExe -Arguments (& $nestedPing $_) })
Start-Sleep -Milliseconds 500
$killedSeveral = Stop-PkProcessTree -Process @($several | ForEach-Object { $_.Proc })
Test-Assert ($killedSeveral -and (Get-HarnessPingCount 45) -eq 0 -and (Get-HarnessPingCount 46) -eq 0 -and (Get-HarnessPingCount 47) -eq 0 -and @($several | Where-Object { -not $_.Proc.HasExited }).Count -eq 0) "Stop-PkProcessTree kills several programs and their children in one call"
foreach ($j in $several) { $j.Proc.Dispose() }
# A parent and its own child in the same call: both die, and the call says
# it killed them. Section AJ covers taskkill failing for part of a tree.
$parentJob = Start-PkProcess -FilePath $cmdExe -Arguments (& $nestedPing 48)
$childProc = $null
$waitChild = [System.Diagnostics.Stopwatch]::StartNew()
while ($null -eq $childProc -and $waitChild.Elapsed.TotalSeconds -lt 5) {
    $childCim = @(Get-CimInstance Win32_Process -Filter ("ParentProcessId = " + $parentJob.Proc.Id) | Where-Object { $_.Name -eq 'PING.EXE' })
    if ($childCim.Count -gt 0) { $childProc = [System.Diagnostics.Process]::GetProcessById([int]$childCim[0].ProcessId) } else { Start-Sleep -Milliseconds 100 }
}
$killedPair = $false
if ($null -ne $childProc) { $killedPair = Stop-PkProcessTree -Process @($parentJob.Proc, $childProc) }
Test-Assert ($null -ne $childProc -and $killedPair -and $parentJob.Proc.HasExited -and $childProc.HasExited) ("Stop-PkProcessTree kills a parent and its child passed together, and says so (found child: " + ($null -ne $childProc) + ", returned: " + $killedPair + ")")
$parentJob.Proc.Dispose(); if ($null -ne $childProc) { $childProc.Dispose() }
# A large kill through taskkill (no tree jobs): it prints a line per process,
# and an unread pipe would block it until its 10 s wait gives up, leaving
# children running.
[PkChildProcessJob]::TestNoTreeJob = $true
try { $many = @(1..40 | ForEach-Object { Start-PkProcess -FilePath $cmdExe -Arguments (& $nestedPing 49) }) } finally { [PkChildProcessJob]::TestNoTreeJob = $false }
$waitMany = [System.Diagnostics.Stopwatch]::StartNew()
while ((Get-HarnessPingCount 49) -lt 40 -and $waitMany.Elapsed.TotalSeconds -lt 15) { Start-Sleep -Milliseconds 200 }
$startedMany = Get-HarnessPingCount 49
$swMany = [System.Diagnostics.Stopwatch]::StartNew()
$killedMany = Stop-PkProcessTree -Process @($many | ForEach-Object { $_.Proc })
$swMany.Stop()
$leftMany = Get-HarnessPingCount 49
Test-Assert ($startedMany -eq 40 -and $killedMany -and $leftMany -eq 0 -and $swMany.Elapsed.TotalSeconds -lt 5) ("Stop-PkProcessTree kills 40 trees in one call, quickly, with none left (started " + $startedMany + ", " + [Math]::Round($swMany.Elapsed.TotalSeconds, 1) + "s, " + $leftMany + " left)")
foreach ($j in $many) { try { if (-not $j.Proc.HasExited) { $j.Proc.Kill() } } catch { }; $j.Proc.Dispose() }  # cleanup after a failure; already-exited is fine
Get-CimInstance Win32_Process -Filter "Name = 'PING.EXE'" | Where-Object { $_.CommandLine -like '*-n 49 127.0.0.1*' } | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
Test-Assert ($batch.Aborted -and $batch.ForceKilledCount -eq 1 -and (Get-HarnessPingCount 43) -eq 0) ("dispatch: the force-stop after an abort kills the program's children too (aborted=" + $batch.Aborted + ", force-killed=" + $batch.ForceKilledCount + ")")
Reset-PkAbortState
$threw = $false
try { $null = Invoke-PkProcessBatch -Commands @(@{ FilePath = $cmdExe; Arguments = '/c exit 0' }) -TimeoutSeconds -1 } catch { $threw = ($_.ToString() -like '*-TimeoutSeconds*') }
Test-Assert $threw "a negative -TimeoutSeconds is refused"

# An aborted group still gets -GroupCompleteCallback, as the README warns; an
# abort already in force means no group is asked for at all.
Reset-Harness
$called = @{ Count = 0; SawAbort = $false }
$feed = @{ Given = $false }
$d = Invoke-PkProcessDispatch -MaxConcurrent 1 `
    -GroupProvider { if ($feed.Given) { return $null }; $feed.Given = $true; return 'g' }.GetNewClosure() `
    -JobBuilder { param($g) Request-PkAbort; return @(@{ FilePath = $cmdExe; Arguments = '/c exit 0' }) }.GetNewClosure() `
    -JobFinalize { param($job, $pending) $null = Complete-PkProcess -Job $job } `
    -GroupCompleteCallback { param($g) $called.Count++; $called.SawAbort = [bool](Test-PkCancelRequested) }.GetNewClosure()
Test-Assert ($d.Aborted -and $called.Count -eq 1 -and $called.SawAbort) "an aborted group still gets its -GroupCompleteCallback, and Test-PkCancelRequested is true inside it"
Reset-PkAbortState
Write-Host ""
}

# ==============================================================================
if (Test-HarnessSection 'U' "pressing Ctrl+C again") {
# [PkConsoleCtrl]::OnInterrupt is what the native handler calls for each Ctrl+C
# or Ctrl+Break press during a run; calling it directly is a press without
# Windows. Section V sends real console events.

# The press sequence: start the abort, skip the drain, then let it through.
Reset-Harness
[PkConsoleCtrl]::SkipDebounceMs = 0
try {
    $presses = @([PkConsoleCtrl]::OnInterrupt('Ctrl+C'), [PkConsoleCtrl]::OnInterrupt('Ctrl+C'), [PkConsoleCtrl]::OnInterrupt('Ctrl+C'))
} finally {
    [PkConsoleCtrl]::SkipDebounceMs = 1000
}
Test-Assert ($presses[0] -and $presses[1] -and -not $presses[2]) ("the 1st and 2nd presses are handled, the 3rd is passed on to PowerShell (" + ($presses -join ',') + ")")
Test-Assert ([PkConsoleCtrl]::AbortRequested -and [PkConsoleCtrl]::SkipDrain) "the 1st press starts the abort and the 2nd skips the drain"
Reset-PkAbortState
Test-Assert (-not [PkConsoleCtrl]::AbortRequested -and -not [PkConsoleCtrl]::SkipDrain -and $null -eq [PkConsoleCtrl]::PressedKey) "Reset-PkAbortState clears the presses"

# A double tap or a held key only counts once.
Reset-Harness
$null = [PkConsoleCtrl]::OnInterrupt('Ctrl+C')
$null = [PkConsoleCtrl]::OnInterrupt('Ctrl+C')
$null = [PkConsoleCtrl]::OnInterrupt('Ctrl+C')
Test-Assert ([PkConsoleCtrl]::AbortRequested -and -not [PkConsoleCtrl]::SkipDrain) "presses in quick succession count as one"

# The notice names what started the abort, and says how to skip the wait.
Reset-Harness
$null = [PkConsoleCtrl]::OnInterrupt('Ctrl+Break')
$null = Test-PkAbortSignal
$notice = @($script:messages | Where-Object { $_.Message -like '*Ctrl+Break detected*Press Ctrl+C again*' })
Test-Assert ($notice.Count -eq 1 -and (Get-PkAbortTriggerLabel) -eq 'Ctrl+Break') ("Ctrl+Break is announced as Ctrl+Break, with how to skip the wait (label: " + (Get-PkAbortTriggerLabel) + ")")
Reset-Harness
Request-PkAbort
$null = Test-PkAbortSignal
$notice = @($script:messages | Where-Object { $_.Message -like '*Abort requested*' -and $_.Message -notlike '*Ctrl+C*' })
Test-Assert ($notice.Count -eq 1 -and (Get-PkAbortTriggerLabel) -eq 'Request-PkAbort') ("an abort from code isn't announced as Ctrl+C (label: " + (Get-PkAbortTriggerLabel) + ")")
# Once an abort from code is under way, a single press skips the wait.
$null = [PkConsoleCtrl]::OnInterrupt('Ctrl+C')
Test-Assert ([PkConsoleCtrl]::SkipDrain) "a press during an abort started from code skips the drain right away"

# The force-stop notice says why.
Reset-Harness
$reasons = @((& (Get-Module ParallelKit) Get-PkForceStopReason -TimeoutSeconds 5))
$null = [PkConsoleCtrl]::OnInterrupt('Ctrl+C'); [PkConsoleCtrl]::SkipDrain = $true
$reasons += & (Get-Module ParallelKit) Get-PkForceStopReason -TimeoutSeconds 5
[PkConsoleCtrl]::IsCloseEvent = $true
$reasons += & (Get-Module ParallelKit) Get-PkForceStopReason -TimeoutSeconds 5
Test-Assert ($reasons[0] -like '*within 5s*' -and $reasons[1] -like '*pressed again*' -and $reasons[2] -like '*window is closing*') ("the force-stop notice gives the real reason (" + ($reasons -join ' | ') + ")")

# Presses from another thread while a run waits, as the native handler would.
function Start-HarnessPresses {
    $timer = [PowerShell]::Create()
    $null = $timer.AddScript({
        # 1.5s gives a slow machine time to start everything before the abort.
        [System.Threading.Thread]::Sleep(1500); $null = [PkConsoleCtrl]::OnInterrupt('Ctrl+C')
        [System.Threading.Thread]::Sleep(1800); $null = [PkConsoleCtrl]::OnInterrupt('Ctrl+C')
    })
    return @{ PS = $timer; Handle = $timer.BeginInvoke() }
}

# A batch: the second press cuts the 25s drain short, and the script carries on.
Reset-Harness
$presser = Start-HarnessPresses
$sw = [System.Diagnostics.Stopwatch]::StartNew()
$after = @{ Ran = $false }
$batch = Invoke-PkRun {
    $b = Invoke-PkProcessBatch -Commands @(1..3 | ForEach-Object { @{ FilePath = $pingExe; Arguments = '-n 15 127.0.0.1' } }) -MaxConcurrent 3 -AbortTimeoutSeconds 25
    $after.Ran = $true
    $b
}.GetNewClosure()
$sw.Stop()
$null = $presser.PS.EndInvoke($presser.Handle); $presser.PS.Dispose()
Test-Assert ($batch.Aborted -and $batch.ForceKilledCount -eq 3 -and $sw.Elapsed.TotalSeconds -lt 8 -and $after.Ran) ("batch: a second Ctrl+C force-stops running programs right away (" + [math]::Round($sw.Elapsed.TotalSeconds, 1) + "s, killed " + $batch.ForceKilledCount + "; the programs run 15s)")
Test-Assert (@($script:messages | Where-Object { $_.Message -like '*force-stopping 3 job(s) now: Ctrl+C was pressed again*' }).Count -eq 1) "and the force-stop says why"

# Runspace jobs: the same, and the workers are force-stopped.
Reset-Harness
$presser = Start-HarnessPresses
$sw = [System.Diagnostics.Stopwatch]::StartNew()
$rsOut = Invoke-PkRun {
    Invoke-PkRunspaceBatch -MaxConcurrent 3 -JobParams (New-JobList -Jobs @(@{ Id = 1 }, @{ Id = 2 }, @{ Id = 3 })) -AbortTimeoutSeconds 25 `
        -WorkerScript { param([int]$Id) for ($i = 0; $i -lt 150; $i++) { [System.Threading.Thread]::Sleep(100) }; $Id }
}.GetNewClosure()
$sw.Stop()
$null = $presser.PS.EndInvoke($presser.Handle); $presser.PS.Dispose()
Test-Assert ($rsOut.Aborted -and $rsOut.ForceStoppedCount -eq 3 -and $sw.Elapsed.TotalSeconds -lt 8) ("runspace jobs: a second Ctrl+C force-stops running workers right away (" + [math]::Round($sw.Elapsed.TotalSeconds, 1) + "s, stopped " + $rsOut.ForceStoppedCount + "; the workers run 15s)")

# After a window close, the native handler's thread is held until the whole run
# ends, not just the abort's wait: Windows ends the process once it returns.
Reset-Harness
$parked = @{ AfterDrain = $null }
$poll = @{ Count = 0 }
Invoke-PkRun {
    $null = Invoke-PkRunspaceBatch -MaxConcurrent 2 -JobParams (New-JobList -Jobs @(@{ Id = 1 }, @{ Id = 2 })) `
        -WorkerScript { param([int]$Id) for ($i = 0; $i -lt 100; $i++) { if (Test-PkCancelRequested) { break }; [System.Threading.Thread]::Sleep(50) }; $Id } `
        -PollCallback { $poll.Count++; if ($poll.Count -eq 3) { Request-PkAbort } }.GetNewClosure()
    $parked.AfterDrain = [PkConsoleCtrl]::DrainComplete.IsSet
}.GetNewClosure()
Test-Assert ($parked.AfterDrain -eq $false -and [PkConsoleCtrl]::DrainComplete.IsSet) ("the handler thread is released when the run ends, not when the drain does (set after drain: " + $parked.AfterDrain + ")")
Reset-PkAbortState
Write-Host ""
}

# ==============================================================================
if (Test-HarnessSection 'V' "real console events (Ctrl+C, Ctrl+Break, window close)") {
# Real console events, through the kit's handler: each scenario runs a child
# PowerShell in a hidden console of its own, and the events go to that console
# only. A probe handler registered after the kit's runs first; if it never saw
# the event, Windows didn't deliver it, and the scenario is skipped.

if (-not ([System.Management.Automation.PSTypeName]'PkHarnessWin').Type) {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class PkHarnessWin {
    [DllImport("user32.dll", SetLastError = true)] public static extern bool PostMessage(IntPtr h, uint msg, IntPtr w, IntPtr l);
}
'@
}

$consoleDir = Join-Path $env:TEMP ("pk-harness-console-" + $PID)
$null = New-Item -ItemType Directory -Force -Path $consoleDir
$childScript  = Join-Path $consoleDir 'child.ps1'
$senderScript = Join-Path $consoleDir 'sender.ps1'

# Logs are "<UTC ticks> <text>" lines, so times compare across processes.
[System.IO.File]::WriteAllText($childScript, @'
param([string]$KitPath, [string]$LogFile, [string]$Mode, [int]$AbortTimeoutSeconds)
Set-StrictMode -Version Latest
$global:PkChildLog = $LogFile
function global:Write-ChildLog([string]$Message) { [System.IO.File]::AppendAllText($global:PkChildLog, ([DateTime]::UtcNow.Ticks.ToString() + " " + $Message + "`r`n")) }
Write-ChildLog "started"
Add-Type -TypeDefinition @"
using System;
using System.IO;
using System.Runtime.InteropServices;
public static class PkHarnessProbe {
    public delegate bool HandlerRoutine(uint ctrlType);
    [DllImport("kernel32.dll", SetLastError = true)] public static extern bool SetConsoleCtrlHandler(HandlerRoutine handler, bool add);
    [DllImport("kernel32.dll", EntryPoint = "SetConsoleCtrlHandler", SetLastError = true)] public static extern bool SetIgnoreCtrlC(IntPtr none, bool ignore);
    [DllImport("kernel32.dll")] public static extern IntPtr GetConsoleWindow();
    private static HandlerRoutine _h;
    private static string _path;
    public static bool Register(string path) { _path = path; _h = new HandlerRoutine(H); return SetConsoleCtrlHandler(_h, true); }
    private static bool H(uint t) {
        // A lost line only makes the harness skip; a throw here would end the process.
        try { File.AppendAllText(_path, DateTime.UtcNow.Ticks.ToString() + " event " + t + "\r\n"); } catch { }   // a line the log can't take is only a missing trace
        return false;
    }
}
"@
# A process started from a tool may inherit "ignore Ctrl+C"; a user's console doesn't.
$null = [PkHarnessProbe]::SetIgnoreCtrlC([IntPtr]::Zero, $false)
$hwnd = [int64][PkHarnessProbe]::GetConsoleWindow()
. $KitPath
$null = Initialize-ParallelKit
$null = [PkHarnessProbe]::Register($LogFile + ".events")
Set-PkMessageHandler { param($Message, $Level) Write-ChildLog ("kit " + $Message) }
Write-ChildLog ("hwnd " + $hwnd)
if ($Mode -eq "run") {
    $ping = Join-Path $env:SystemRoot "System32\ping.exe"
    $feed = @{ Given = $false }
    $params = @{
        GroupProvider       = { if ($feed.Given) { return $null }; $feed.Given = $true; return "g" }.GetNewClosure()
        JobBuilder          = { param($g) return @(@{ FilePath = $ping; Arguments = "-n 60 127.0.0.1"; N = 1 }, @{ FilePath = $ping; Arguments = "-n 60 127.0.0.1"; N = 2 }) }.GetNewClosure()
        JobFinalize         = { param($job, $pending) $null = Complete-PkProcess -Job $job }
        JobAbortCleanup     = { param($job) Write-ChildLog ("cleanup " + $job["N"]) }
        MaxConcurrent       = 2
        AbortTimeoutSeconds = $AbortTimeoutSeconds
    }
    Write-ChildLog "ready"
    $r = Invoke-PkRun { Invoke-PkProcessDispatch @params }.GetNewClosure()
    Write-ChildLog ("returned Aborted=" + $r.Aborted + " ForceKilledCount=" + $r.ForceKilledCount)
}
Write-ChildLog "idle"
foreach ($i in 1..60) { Start-Sleep -Seconds 1 }
Write-ChildLog "END"
'@)

# The full version of the senders in Testing/stop-in-call (PkProbeSender) and
# Testing/ps7-native (PkPs7NativeSender), which send only one Ctrl+C.
[System.IO.File]::WriteAllText($senderScript, @'
param([int]$TargetPid, [int]$EventType, [string]$LogFile)
Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class PkHarnessSender {
    public delegate bool HandlerRoutine(uint ctrlType);
    [DllImport("kernel32.dll", SetLastError = true)] public static extern bool FreeConsole();
    [DllImport("kernel32.dll", SetLastError = true)] public static extern bool AttachConsole(uint pid);
    [DllImport("kernel32.dll", SetLastError = true)] public static extern bool SetConsoleCtrlHandler(HandlerRoutine h, bool add);
    [DllImport("kernel32.dll", SetLastError = true)] public static extern bool GenerateConsoleCtrlEvent(uint ev, uint group);
    private static HandlerRoutine _swallow = new HandlerRoutine(Swallow);
    private static bool Swallow(uint ctrlType) { return true; }
    public static string Send(uint pid, uint ev) {
        FreeConsole();
        if (!AttachConsole(pid)) { return "attach-failed " + Marshal.GetLastWin32Error(); }
        // This helper is attached to the same console, so it gets the event
        // too. A handler, not the ignore-Ctrl+C flag: that doesn't cover Ctrl+Break.
        SetConsoleCtrlHandler(_swallow, true);
        long at = DateTime.UtcNow.Ticks;
        if (!GenerateConsoleCtrlEvent(ev, 0)) { return "send-failed " + Marshal.GetLastWin32Error(); }
        System.Threading.Thread.Sleep(300);
        FreeConsole();
        return "sent " + at;
    }
}
"@
$result = [PkHarnessSender]::Send([uint32]$TargetPid, [uint32]$EventType)
[System.IO.File]::AppendAllText($LogFile, ($result + "`r`n"))
'@)

function Read-HarnessLines {
    # The child may be writing; open for reading without locking it out.
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return @() }
    try {
        $fs = [System.IO.FileStream]::new($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        try { $text = [System.IO.StreamReader]::new($fs).ReadToEnd() } finally { $fs.Dispose() }
    } catch { return @() }   # caught mid-write; the next poll reads it
    return @($text -split "`r`n" | Where-Object { $_ -ne '' })
}

function Get-HarnessLogTicks {
    # The time of the first line whose text matches, or 0.
    param([object[]]$Lines, [string]$Pattern)
    foreach ($l in $Lines) {
        $sp = $l.IndexOf(' ')
        if ($sp -gt 0 -and $l.Substring($sp + 1) -like $Pattern) { return [int64]$l.Substring(0, $sp) }
    }
    return [int64]0
}

$hostExe = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
# Events: C = Ctrl+C, B = Ctrl+Break, X = window close. At: seconds after the
# child logs 'ready' (or 'idle' with no run), or 'idle' for just after the run
# returns. An event after C or B waits for that sender to report back, plus 1.5
# s, past the kit's 1 s debounce between presses. WaitFor: what ends the
# scenario.
$scenarios = @(
    @{ Name = 'ctrlc';       Mode = 'run';   Timeout = 3;  Events = @(@{ Kind = 'C'; At = 1.5 }, @{ Kind = 'C'; At = 'idle' }); WaitFor = 'exit' }
    @{ Name = 'break';       Mode = 'run';   Timeout = 3;  Events = @(@{ Kind = 'B'; At = 1.5 });                              WaitFor = 'idle' }
    @{ Name = 'norun';       Mode = 'norun'; Timeout = 3;  Events = @(@{ Kind = 'C'; At = 0.5 });                              WaitFor = 'exit' }
    @{ Name = 'close';       Mode = 'run';   Timeout = 20; Events = @(@{ Kind = 'X'; At = 1.5 });                              WaitFor = 'exit' }
    @{ Name = 'ctrlc-close'; Mode = 'run';   Timeout = 20; Events = @(@{ Kind = 'C'; At = 1.5 }, @{ Kind = 'X'; At = 4.0 });   WaitFor = 'exit' }
    @{ Name = 'ctrlc-twice'; Mode = 'run';   Timeout = 20; Events = @(@{ Kind = 'C'; At = 1.5 }, @{ Kind = 'C'; At = 4.0 });   WaitFor = 'idle' }
)
foreach ($s in $scenarios) {
    $s.Log = Join-Path $consoleDir ($s.Name + '.log')
    $s.SendLog = Join-Path $consoleDir ($s.Name + '.send.log')
    $s.Next = 0; $s.LastEventAt = [int64]0; $s.Sent = [System.Collections.Generic.List[hashtable]]::new(); $s.Done = $false; $s.Killed = $false; $s.Skip = $null
    $childArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"' + $childScript + '"'), '-KitPath', ('"' + $kitPath + '"'), '-LogFile', ('"' + $s.Log + '"'), '-Mode', $s.Mode, '-AbortTimeoutSeconds', $s.Timeout)
    # No -NoNewWindow: the child gets a console of its own.
    $s.Child = Start-Process -FilePath $hostExe -ArgumentList $childArgs -WindowStyle Hidden -PassThru
    $s.Launched = [DateTime]::UtcNow.Ticks
}

$senders = [System.Collections.Generic.List[System.Diagnostics.Process]]::new()
$overall = [System.Diagnostics.Stopwatch]::StartNew()
try {
    while ($overall.Elapsed.TotalSeconds -lt 90 -and @($scenarios | Where-Object { -not $_.Done }).Count -gt 0) {
        $now = [DateTime]::UtcNow.Ticks
        foreach ($s in $scenarios) {
            if ($s.Done) { continue }
            $lines = @(Read-HarnessLines -Path $s.Log)
            if ((Get-HarnessLogTicks $lines 'started') -eq 0) {
                if (($now - $s.Launched) / 1e7 -gt 30) { $s.Skip = "the child PowerShell never started in a console of its own"; $s.Done = $true }
                continue
            }
            $baseLine = 'ready'
            if ($s.Mode -eq 'norun') { $baseLine = 'idle' }
            $base = Get-HarnessLogTicks $lines $baseLine
            $idle = Get-HarnessLogTicks $lines 'idle'
            if ($base -eq 0) {
                if (($now - $s.Launched) / 1e7 -gt 45 -or $s.Child.HasExited) { $s.Done = $true }   # judged below as a failure
                continue
            }
            if ($s.Next -lt $s.Events.Count) {
                $e = $s.Events[$s.Next]
                $due = $false
                if ($e.At -is [string]) { $due = ($idle -ne 0 -and ($now - $idle) / 1e7 -ge 0.5) }
                else { $due = (($now - $base) / 1e7 -ge [double]$e.At) }
                $keysIssued = @($s.Sent | Where-Object { $_.Kind -ne 'X' }).Count
                if ($due -and $keysIssued -gt 0) {
                    $reports = @(Read-HarnessLines -Path $s.SendLog)
                    if ($reports.Count -lt $keysIssued) { $due = $false }
                    else {
                        $lastReport = $reports[$reports.Count - 1]
                        if ($lastReport -like 'sent *' -and ($now - [int64]$lastReport.Substring(5)) / 1e7 -lt 1.5) { $due = $false }
                    }
                }
                if ($due -and -not $s.Child.HasExited) {
                    if ($e.Kind -eq 'X') {
                        $hwndLine = @($lines | Where-Object { $_ -like '* hwnd *' })[0]
                        $hwnd = [int64]($hwndLine.Substring($hwndLine.LastIndexOf(' ') + 1))
                        if ($hwnd -eq 0) { $s.Skip = "the child's console has no window to close"; $s.Done = $true; continue }
                        $posted = [PkHarnessWin]::PostMessage([IntPtr]$hwnd, 0x0010, [IntPtr]::Zero, [IntPtr]::Zero)   # WM_CLOSE
                        $s.Sent.Add(@{ Kind = 'X'; Ticks = [DateTime]::UtcNow.Ticks; Ok = $posted })
                    } else {
                        $evType = 0
                        if ($e.Kind -eq 'B') { $evType = 1 }
                        $sendArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"' + $senderScript + '"'), '-TargetPid', $s.Child.Id, '-EventType', $evType, '-LogFile', ('"' + $s.SendLog + '"'))
                        $senders.Add((Start-Process -FilePath $hostExe -ArgumentList $sendArgs -WindowStyle Hidden -PassThru))
                        $s.Sent.Add(@{ Kind = $e.Kind; Ticks = 0; Ok = $true })
                    }
                    $s.Next++
                    $s.LastEventAt = [DateTime]::UtcNow.Ticks
                }
            } else {
                $finished = $s.Child.HasExited
                if ($s.WaitFor -eq 'idle' -and $idle -ne 0) { $finished = $true }
                if ($finished -or ($now - $s.LastEventAt) / 1e7 -gt 12) { $s.Done = $true }
            }
        }
        [System.Threading.Thread]::Sleep(50)
    }
} finally {
    # Senders finish within a second of sending; give the last ones time to log.
    [System.Threading.Thread]::Sleep(1500)
    foreach ($p in $senders) {
        if (-not $p.WaitForExit(3000)) { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue }
    }
    foreach ($s in $scenarios) {
        if (-not $s.Child.HasExited) {
            $s.Killed = $true
            foreach ($k in @(Get-CimInstance Win32_Process -Filter ("ParentProcessId=" + $s.Child.Id))) { Stop-Process -Id $k.ProcessId -Force -ErrorAction SilentlyContinue }
            Stop-Process -Id $s.Child.Id -Force -ErrorAction SilentlyContinue
            $null = $s.Child.WaitForExit(5000)
        }
    }
}

try {
foreach ($s in $scenarios) {
    $label = "real " + $s.Name + ": "
    if ($null -ne $s.Skip) { Test-Skip ($label + $s.Skip); continue }
    $lines  = @(Read-HarnessLines -Path $s.Log)
    $events = @(Read-HarnessLines -Path ($s.Log + '.events'))
    $sends  = @(Read-HarnessLines -Path $s.SendLog)
    $baseLine = 'ready'
    if ($s.Mode -eq 'norun') { $baseLine = 'idle' }
    if ((Get-HarnessLogTicks $lines $baseLine) -eq 0) {
        Test-Assert $false ($label + "the child loaded the kit and started (log: " + (@($lines | Select-Object -Last 3) -join ' | ') + ")")
        continue
    }
    # Fill in when each Ctrl+C or Ctrl+Break was really sent, from the 'sent'
    # lines the sender processes write to their logs.
    $keySends = @($s.Sent | Where-Object { $_.Kind -ne 'X' })
    $failedSend = @($sends | Where-Object { $_ -notlike 'sent *' })
    if ($failedSend.Count -gt 0) { Test-Skip ($label + "couldn't send the console event (" + ($failedSend -join ', ') + ")"); continue }
    $sentTicks = @($sends | ForEach-Object { [int64]$_.Substring(5) } | Sort-Object)
    if ($sentTicks.Count -lt $keySends.Count) { Test-Skip ($label + "a helper that sends Ctrl+C never reported back (" + $sentTicks.Count + " of " + $keySends.Count + ")"); continue }
    for ($i = 0; $i -lt $keySends.Count; $i++) { $keySends[$i].Ticks = $sentTicks[$i] }
    if (@($s.Sent | Where-Object { -not $_.Ok }).Count -gt 0) { Test-Skip ($label + "posting WM_CLOSE to the child's console failed"); continue }
    # Only the first event says anything about the machine: a later one that
    # never arrives is what a handler holding events back looks like.
    if ($events.Count -eq 0) { Test-Skip ($label + "Windows didn't deliver the console event to the child"); continue }

    $text = @($lines | ForEach-Object { $_.Substring($_.IndexOf(' ') + 1) })
    $has = { param($p) @($text | Where-Object { $_ -like $p }).Count -gt 0 }
    $cleanups = @($text | Where-Object { $_ -like 'cleanup *' }).Count
    $returnedTicks = Get-HarnessLogTicks $lines 'returned *'
    $exitTicks = [int64]0
    if (-not $s.Killed) { $exitTicks = $s.Child.ExitTime.ToUniversalTime().Ticks }
    $lastSent = $s.Sent[$s.Sent.Count - 1].Ticks
    $exitAfter = -1.0
    if ($exitTicks -ne 0) { $exitAfter = [math]::Round(($exitTicks - $lastSent) / 1e7, 2) }

    switch ($s.Name) {
        'ctrlc' {
            Test-Assert ((& $has 'kit *Ctrl+C detected*') -and (& $has 'returned Aborted=True ForceKilledCount=2') -and $cleanups -eq 2) ($label + "Ctrl+C in a run aborts it, cleans up both programs and the script carries on (cleanups: " + $cleanups + ")")
            Test-Assert ($exitAfter -ge 0 -and $exitAfter -lt 4 -and -not (& $has 'END')) ($label + "Ctrl+C after the run has ended stops the script as usual (exited " + $exitAfter + "s after the press)")
        }
        'break' {
            Test-Assert ((& $has 'kit *Ctrl+Break detected*') -and (& $has 'returned Aborted=True ForceKilledCount=2') -and $cleanups -eq 2) ($label + "Ctrl+Break in a run aborts it like Ctrl+C (cleanups: " + $cleanups + ")")
        }
        'norun' {
            Test-Assert ($exitAfter -ge 0 -and $exitAfter -lt 4) ($label + "with no run active, Ctrl+C stops the script as usual (exited " + $exitAfter + "s after the press)")
        }
        'close' {
            Test-Assert ((& $has 'kit *Window close detected*') -and $cleanups -eq 2 -and $exitAfter -ge 0 -and $exitAfter -lt 5.5) ($label + "closing the window stops the jobs, cleans up both and the process ends (cleanups: " + $cleanups + ", exited " + $exitAfter + "s after the close)")
        }
        'ctrlc-close' {
            $closeSeen = [int64]0
            foreach ($l in $events) { if ($l -like '* event 2') { $closeSeen = [int64]$l.Substring(0, $l.IndexOf(' ')) } }
            $closeDelay = -1.0
            if ($closeSeen -ne 0) { $closeDelay = [math]::Round(($closeSeen - $lastSent) / 1e7, 2) }
            Test-Assert ($closeDelay -ge 0 -and $closeDelay -lt 1 -and $cleanups -eq 2 -and (& $has 'kit *now: the window is closing*')) ($label + "a window close after Ctrl+C gets through at once and still cleans up (close seen " + $closeDelay + "s after it was sent, cleanups: " + $cleanups + ")")
        }
        'ctrlc-twice' {
            $cutShort = -1.0
            if ($returnedTicks -ne 0) { $cutShort = [math]::Round(($returnedTicks - $lastSent) / 1e7, 2) }
            Test-Assert ((& $has 'kit *now: Ctrl+C was pressed again*') -and (& $has 'returned Aborted=True ForceKilledCount=2') -and $cutShort -ge 0 -and $cutShort -lt 3 -and (& $has 'idle')) ($label + "a second Ctrl+C skips the 20s drain and the script carries on (run returned " + $cutShort + "s after the 2nd press)")
        }
    }
}
} finally {
    Remove-Item -LiteralPath $consoleDir -Recurse -Force -ErrorAction SilentlyContinue
}
Write-Host ""
}

# ==============================================================================
if (Test-HarnessSection 'W' "relative paths and the current location") {
# Programs start in the caller's current location, which cd/Set-Location
# change but the process's working directory doesn't follow.
Reset-Harness
$here = Join-Path $env:TEMP ("pk-harness-wd-" + $PID)
$null = New-Item -ItemType Directory -Force -Path (Join-Path $here 'sub')
[System.IO.File]::WriteAllText((Join-Path $here 'pk-wd.cmd'), "@echo pk-wd ran in %CD%`r`n")
$gone = Join-Path $env:TEMP ("pk-harness-wd-gone-" + $PID)
$null = New-Item -ItemType Directory -Force -Path $gone
function Get-HarnessCd {
    # Where a program started by each entry point runs, via "cmd /c cd".
    $wd = @{}
    $wd.Batch = (Invoke-PkProcessBatch -Commands @(@{ FilePath = $cmdExe; Arguments = '/c cd' })).Results[0].Stdout.Trim()
    $wd.WithTimeout = (Invoke-PkProcessWithTimeout -FilePath $cmdExe -Arguments '/c cd').Stdout.Trim()
    $started = Start-PkProcess -FilePath $cmdExe -Arguments '/c cd'
    $null = Wait-PkProcess -Process $started['Proc'] -TimeoutMs 10000
    $wd.StartProcess = (Complete-PkProcess -Job $started -Dispose).Stdout.Trim()
    $out = @{ Text = $null }
    $feed = @{ Given = $false }
    $null = Invoke-PkProcessDispatch -MaxConcurrent 1 `
        -GroupProvider { if ($feed.Given) { return $null }; $feed.Given = $true; return 'g' }.GetNewClosure() `
        -JobBuilder { param($g) return @(@{ FilePath = $cmdExe; Arguments = '/c cd' }) }.GetNewClosure() `
        -JobFinalize { param($job, $pending) $out.Text = (Complete-PkProcess -Job $job).Stdout.Trim() }.GetNewClosure()
    $wd.Dispatch = $out.Text
    return $wd
}
Push-Location -LiteralPath $here
# %TEMP% can be an 8.3 short path (C:\Users\RUNNER~1\... on GitHub's
# runners); compare against the folder as PowerShell reports it.
$here = (Get-Location).ProviderPath
try {
    Test-Assert ([Environment]::CurrentDirectory -ne $here) ("precondition: the process's working directory isn't the test folder (" + [Environment]::CurrentDirectory + ")")
    $wd = Get-HarnessCd
    $wrong = @($wd.Keys | Where-Object { $wd[$_] -ine $here })
    Test-Assert ($wrong.Count -eq 0) ("every entry point starts programs in the current location by default (wrong: " + (@($wrong | ForEach-Object { $_ + '=' + $wd[$_] }) -join ', ') + ")")

    $relText = $null
    try { $relText = (Invoke-PkProcessWithTimeout -FilePath '.\pk-wd.cmd').Stdout.Trim() } catch { $relText = [string]$_ }
    $missingText = ''
    try { $null = Invoke-PkProcessWithTimeout -FilePath '.\no-such-tool.exe' } catch { $missingText = [string]$_ }
    Test-Assert ($missingText -like ("*'.\no-such-tool.exe' (" + (Join-Path $here 'no-such-tool.exe') + ")*")) ("a program that can't be started is named with the full path that was tried (" + $missingText + ")")
    $relBatch = (Invoke-PkProcessBatch -Commands @(@{ FilePath = '.\pk-wd.cmd' })).Results[0]
    Test-Assert ($relText -ieq ("pk-wd ran in " + $here) -and $null -eq $relBatch.StartError -and $relBatch.Stdout.Trim() -ieq ("pk-wd ran in " + $here)) ("a FilePath with a folder in it (.\pk-wd.cmd) is found relative to the current location (" + $relText + ")")

    $subText = $null
    try { $subText = (Invoke-PkProcessWithTimeout -FilePath $cmdExe -Arguments '/c cd' -WorkingDirectory 'sub').Stdout.Trim() } catch { $subText = [string]$_ }
    Test-Assert ($subText -ieq (Join-Path $here 'sub')) ("a relative WorkingDirectory is relative to the current location (" + $subText + ")")

    $null = New-PSDrive -Name PkHarnessWd -PSProvider FileSystem -Root $here -Scope Script
    try {
        Push-Location -LiteralPath 'PkHarnessWd:\'
        try { $onDrive = (Invoke-PkProcessWithTimeout -FilePath $cmdExe -Arguments '/c cd').Stdout.Trim() } finally { Pop-Location }
        $driveText = $null
        try { $driveText = (Invoke-PkProcessWithTimeout -FilePath 'PkHarnessWd:\pk-wd.cmd' -WorkingDirectory 'PkHarnessWd:\sub').Stdout.Trim() } catch { $driveText = [string]$_ }
    } finally { Remove-PSDrive -Name PkHarnessWd -Scope Script }
    Test-Assert ($onDrive -ieq $here) ("on a drive made with New-PSDrive, the program runs in the real folder behind it (" + $onDrive + ")")
    Test-Assert ($driveText -ieq ("pk-wd ran in " + (Join-Path $here 'sub'))) ("a FilePath and WorkingDirectory on a New-PSDrive drive are translated to the real folders (" + $driveText + ")")
    $homeText = $null
    try { $homeText = (Invoke-PkProcessWithTimeout -FilePath $cmdExe -Arguments '/c cd' -WorkingDirectory '~').Stdout.Trim() } catch { $homeText = [string]$_ }
    Test-Assert ($homeText -ieq (Resolve-Path -LiteralPath '~').ProviderPath) ("a WorkingDirectory of ~ is your home folder (" + $homeText + ")")

    Push-Location -LiteralPath 'HKLM:\'
    try { $fromReg = (Invoke-PkProcessWithTimeout -FilePath $cmdExe -Arguments '/c cd').Stdout.Trim() } finally { Pop-Location }
    Test-Assert ($fromReg -ieq $here) ("from a registry location, the program runs in the last file-system location (" + $fromReg + ")")

    Push-Location -LiteralPath $gone
    try {
        [System.IO.Directory]::Delete($gone, $true)   # Remove-Item refuses to delete the current location
        $fromGone = Invoke-PkProcessWithTimeout -FilePath $cmdExe -Arguments '/c cd'
        Test-Assert ($fromGone.ExitCode -eq 0 -and $fromGone.Stdout.Trim().TrimEnd('\') -ieq [Environment]::CurrentDirectory.TrimEnd('\')) ("if the current folder has been deleted, the program runs in the process's working directory instead (" + $fromGone.Stdout.Trim() + ")")
    } finally { Pop-Location }

    $explicit = Invoke-PkProcessWithTimeout -FilePath $cmdExe -Arguments '/c cd' -WorkingDirectory $env:SystemRoot
    Test-Assert ($explicit.Stdout.Trim() -ieq $env:SystemRoot) "an explicit WorkingDirectory still wins over the current location"

    # File and folder objects: on 5.1, one from Get-ChildItem casts to its bare
    # name. The current location has a folder and a program of the same names,
    # which must not be the ones used.
    $null = New-Item -ItemType Directory -Force -Path (Join-Path $here 'sub\pk-fo'), (Join-Path $here 'pk-fo')
    foreach ($foDir in (Join-Path $here 'sub'), $here) { [System.IO.File]::WriteAllText((Join-Path $foDir 'pk-fo.cmd'), "@echo %~dp0 in %CD%`r`n") }
    $foFolder = @(Get-ChildItem -LiteralPath (Join-Path $here 'sub') -Directory)[0]
    $foTool = @(Get-ChildItem -LiteralPath (Join-Path $here 'sub') -Filter 'pk-fo.cmd')[0]
    $foWant = (Join-Path $here 'sub') + '\ in ' + (Join-Path $here 'sub\pk-fo')
    $foGot = [ordered]@{}
    $foGot['Invoke-PkProcessWithTimeout'] = try { (Invoke-PkProcessWithTimeout -FilePath $foTool -WorkingDirectory $foFolder).Stdout } catch { [string]$_ }
    $foGot['Start-PkProcess'] = try {
        $started = Start-PkProcess -FilePath $foTool -WorkingDirectory $foFolder
        $null = Wait-PkProcess -Process $started['Proc'] -TimeoutMs 10000
        (Complete-PkProcess -Job $started -Dispose).Stdout
    } catch { [string]$_ }
    $r = (Invoke-PkProcessBatch -Commands @(@{ FilePath = $foTool; WorkingDirectory = $foFolder })).Results[0]
    $foGot['Invoke-PkProcessBatch'] = [string]$r.Stdout + [string]$r.StartError
    $foOut = @{ Text = 'no result' }
    $feed = @{ Given = $false }
    $null = Invoke-PkProcessDispatch -MaxConcurrent 1 `
        -GroupProvider { if ($feed.Given) { return $null }; $feed.Given = $true; return 'g' }.GetNewClosure() `
        -JobBuilder { param($g) return @(@{ FilePath = $foTool; WorkingDirectory = $foFolder }) }.GetNewClosure() `
        -JobFinalize { param($job, $pending) $foOut.Text = (Complete-PkProcess -Job $job).Stdout }.GetNewClosure()
    $foGot['Invoke-PkProcessDispatch'] = $foOut.Text
    $foWorker = [System.Collections.Generic.List[object]]::new()
    $null = Invoke-PkRunspaceBatch -MaxConcurrent 1 -JobParams @(@{ Tool = $foTool; Folder = $foFolder }) -ResultHandler { param($r) $foWorker.Add($r) }.GetNewClosure() -WorkerScript {
        param($Tool, $Folder)
        $b = (Invoke-PkProcessBatch -Commands @(@{ FilePath = $Tool; WorkingDirectory = $Folder })).Results[0]
        return ((Invoke-PkProcessWithTimeout -FilePath $Tool -WorkingDirectory $Folder).Stdout.Trim() + '|' + ([string]$b.Stdout + [string]$b.StartError).Trim())
    }
    $foGot['a worker'] = $(if ($foWorker.Count -eq 1 -and $foWorker[0] -ieq ($foWant + '|' + $foWant)) { $foWant } else { $foWorker -join '; ' })
    $foWrong = @($foGot.Keys | Where-Object { ([string]$foGot[$_]).Trim() -ine $foWant })
    Test-Assert ($foWrong.Count -eq 0) ("a FilePath and WorkingDirectory from Get-ChildItem are their full paths (wrong: " + ((@($foWrong | ForEach-Object { $_ + '=' + ([string]$foGot[$_]).Trim() })) -join ', ') + ")")
    # .Parent and GetFiles() give objects like that too, without the properties
    # Get-ChildItem adds.
    $foPlain = try { (Invoke-PkProcessWithTimeout -FilePath ([System.IO.DirectoryInfo](Join-Path $here 'sub')).GetFiles('pk-fo.cmd')[0] -WorkingDirectory (Get-Item -LiteralPath (Join-Path $here 'sub\pk-fo\..\pk-fo')).Parent).Stdout.Trim() } catch { [string]$_ }
    Test-Assert ($foPlain -ieq ((Join-Path $here 'sub') + '\ in ' + (Join-Path $here 'sub'))) ("so are ones from GetFiles() and .Parent (" + $foPlain + ")")
    # An object made from a relative path keeps the meaning of that path: its
    # FullName is relative to the process's working directory.
    $foMade = try { (Invoke-PkProcessWithTimeout -FilePath ([System.IO.FileInfo]'cmd.exe') -Arguments '/d /c cd' -WorkingDirectory ([System.IO.DirectoryInfo]'sub')).Stdout.Trim() } catch { [string]$_ }
    Test-Assert ($foMade -ieq (Join-Path $here 'sub')) ("an object made from a bare name is still looked up on PATH or in the current location (" + $foMade + ")")
    # Its dots too, though FullName has them worked out. '..' only shows the
    # difference while the two locations have different parents.
    $foDots = @(foreach ($dots in '.', '..', 'sub\..', 'sub.') {
        $asText = try { (Invoke-PkProcessWithTimeout -FilePath $cmdExe -Arguments '/d /c cd' -WorkingDirectory $dots).Stdout.Trim() } catch { [string]$_ }
        $asObject = try { (Invoke-PkProcessWithTimeout -FilePath $cmdExe -Arguments '/d /c cd' -WorkingDirectory ([System.IO.DirectoryInfo]$dots)).Stdout.Trim() } catch { [string]$_ }
        if ($asObject -ine $asText) { $dots + ' is ' + $asObject + ', not ' + $asText }
    })
    Test-Assert ($foDots.Count -eq 0 -and [Environment]::CurrentDirectory -ine $here) ("a folder object made from '.' or '..' is relative to the current location too (" + ($foDots -join '; ') + ")")
    # Repeats of a start failure are counted per program, so two missing ones of
    # the same name are two failures, each named by its path.
    Reset-Harness
    $foGone = @(foreach ($n in 'gone1', 'gone2') {
        $foDir = Join-Path $here $n
        $null = New-Item -ItemType Directory -Force -Path $foDir
        [System.IO.File]::WriteAllText((Join-Path $foDir 'pk-fo-gone.exe'), '')
        Get-ChildItem -LiteralPath $foDir
        [System.IO.File]::Delete((Join-Path $foDir 'pk-fo-gone.exe'))
    })
    $null = Invoke-PkProcessBatch -Commands @($foGone | ForEach-Object { @{ FilePath = $_ } })
    $foSaid = @($script:messages | Where-Object { $_.Message -like "*a command couldn't start*" } | ForEach-Object { $_.Message })
    Test-Assert ($foSaid.Count -eq 2 -and @($foSaid | Where-Object { $_ -like ("*'" + $here + "\gone?\pk-fo-gone.exe'*") }).Count -eq 2) ("two missing programs of the same name are reported apart (" + ($foSaid -join ' / ') + ")")
    # Not a path: refused before anything starts.
    $foBad = @(foreach ($bad in @(@{ V = @('a.exe', 'b.exe') }, @{ V = '' }, @{ V = $null })) {
        foreach ($entry in 'Start-PkProcess', 'Invoke-PkProcessWithTimeout') {
            try { $null = & $entry -FilePath $bad.V; $entry + ' took ' + ($bad.V -join '+') } catch { if ([string]$_ -notlike "*parameter 'FilePath'*") { $entry + ': ' + $_ } }
        }
    })
    Test-Assert ($foBad.Count -eq 0) ("a list, an empty string or $null as FilePath is an error naming FilePath (not: " + ($foBad -join '; ') + ")")
} finally {
    Pop-Location
    Remove-Item -LiteralPath $here, $gone -Recurse -Force -ErrorAction SilentlyContinue
}
Write-Host ""
}

# ==============================================================================
if (Test-HarnessSection 'X' "each worker job starts clean") {
# Worker runspaces are reused from job to job. Each job should start in the
# caller's location, without anything an earlier job left behind.
Reset-Harness
$workerDir = Join-Path $env:TEMP ("pk-harness-worker-" + $PID)
$null = New-Item -ItemType Directory -Force -Path $workerDir
[System.IO.File]::WriteAllText((Join-Path $workerDir 'data.txt'), 'worker-data')
$cleanWorker = {
    param([int]$Id)
    $start = [pscustomobject]@{
        Id       = $Id
        Location = (Get-Location).ProviderPath
        Leak     = (Get-Variable -Name pkHarnessLeak -ValueOnly -ErrorAction SilentlyContinue)
        EAP      = [string]$ErrorActionPreference
        Data     = (Get-Content -LiteralPath '.\data.txt' -ErrorAction SilentlyContinue)
    }
    # Everything that could carry over to the next job on the same runspace.
    Set-Location -LiteralPath $env:SystemRoot
    $pkHarnessLeak = "from job " + $Id
    $ErrorActionPreference = 'Stop'
    $start
}
Push-Location -LiteralPath $workerDir
$workerDir = (Get-Location).ProviderPath   # the long form; %TEMP% can be an 8.3 path
try {
    $seen = [System.Collections.Generic.List[object]]::new()
    $null = Invoke-PkRunspaceBatch -MaxConcurrent 1 -JobParams (New-JobList -Jobs @(@{ Id = 1 }, @{ Id = 2 }, @{ Id = 3 })) `
        -WorkerScript $cleanWorker -ResultHandler { param($r) $seen.Add($r) }.GetNewClosure()
    $badLocation = @($seen | Where-Object { $_.Location -ine $workerDir } | ForEach-Object { "job " + $_.Id + "=" + $_.Location })
    Test-Assert ($seen.Count -eq 3 -and $badLocation.Count -eq 0) ("each worker job starts in the caller's location, even after an earlier job changed folder (wrong: " + ($badLocation -join ', ') + ")")
    Test-Assert (@($seen | Where-Object { $_.Data -ne 'worker-data' }).Count -eq 0) "a relative path in a worker cmdlet is relative to the caller's location"
    $leaked = @($seen | Where-Object { $null -ne $_.Leak -or $_.EAP -ne 'Continue' } | ForEach-Object { "job " + $_.Id + ": leak=" + $_.Leak + " EAP=" + $_.EAP })
    Test-Assert ($leaked.Count -eq 0) ("variables a job sets, preference variables included, don't carry over to the next job (" + ($leaked -join '; ') + ")")

    $null = New-PSDrive -Name PkHarnessJobs -PSProvider FileSystem -Root $workerDir -Scope Script
    try {
        Push-Location -LiteralPath 'PkHarnessJobs:\'
        try {
            $onDrive = [System.Collections.Generic.List[object]]::new()
            $null = Invoke-PkRunspaceBatch -MaxConcurrent 1 -JobParams (New-JobList -Jobs @(@{ Id = 1 })) `
                -WorkerScript $cleanWorker -ResultHandler { param($r) $onDrive.Add($r) }.GetNewClosure()
        } finally { Pop-Location }
    } finally { Remove-PSDrive -Name PkHarnessJobs -Scope Script }
    Test-Assert ($onDrive.Count -eq 1 -and $onDrive[0].Location -ieq $workerDir) ("from a New-PSDrive drive, workers start in the real folder behind it (" + @($onDrive | ForEach-Object { $_.Location }) + ")")
} finally {
    Pop-Location
    Remove-Item -LiteralPath $workerDir -Recurse -Force -ErrorAction SilentlyContinue
}
Write-Host ""
}

# ==============================================================================
if (Test-HarnessSection 'Y' "output that's been dropped is freed during the run") {
# 30 programs printing ~150 KB each: output a caller drops must not stay alive
# until the run ends. Weak references show what a full GC frees; the dispatch
# loop can still hold the last few jobs.
Reset-Harness
$chatty = @(1..30 | ForEach-Object { @{ FilePath = $cmdExe; Arguments = ('/c for /l %i in (1,1,1500) do @echo ' + ('x' * 100)) } })
$batchWeak = [System.Collections.Generic.List[System.WeakReference]]::new()
$batchSeen = @{ Alive = -1; Largest = 0 }
$null = Invoke-PkProcessBatch -Commands $chatty -MaxConcurrent 4 -OnComplete {
    param($command, $result)
    if ($result.Stdout.Length -gt $batchSeen.Largest) { $batchSeen.Largest = $result.Stdout.Length }
    $batchWeak.Add([System.WeakReference]::new($result.Stdout))
    $result.Stdout = $null
    $result.Stderr = $null
    if ($batchWeak.Count -eq 30) {
        [GC]::Collect(); [GC]::WaitForPendingFinalizers(); [GC]::Collect()
        $batchSeen.Alive = @($batchWeak | Select-Object -First 29 | Where-Object { $_.IsAlive }).Count
    }
}.GetNewClosure()
Test-Assert ($batchSeen.Largest -gt 100000) ("precondition: each program printed a lot (" + $batchSeen.Largest + " chars)")
Test-Assert ($batchSeen.Alive -ge 0 -and $batchSeen.Alive -le 15) ("batch: output dropped in -OnComplete can be freed before the batch ends (" + $batchSeen.Alive + " of 29 still held)")

$feed = @{ Given = $false }
$dispatchWeak = [System.Collections.Generic.List[System.WeakReference]]::new()
$dispatchSeen = @{ Alive = -1 }
$null = Invoke-PkProcessDispatch -MaxConcurrent 4 `
    -GroupProvider { if ($feed.Given) { return $null }; $feed.Given = $true; return 'one big group' }.GetNewClosure() `
    -JobBuilder { param($g) foreach ($c in $chatty) { $c.Clone() } }.GetNewClosure() `
    -JobFinalize {
        param($job, $pending)
        $dispatchWeak.Add([System.WeakReference]::new((Complete-PkProcess -Job $job).Stdout))
        if ($dispatchWeak.Count -eq 30) {
            [GC]::Collect(); [GC]::WaitForPendingFinalizers(); [GC]::Collect()
            $dispatchSeen.Alive = @($dispatchWeak | Select-Object -First 29 | Where-Object { $_.IsAlive }).Count
        }
    }.GetNewClosure()
Test-Assert ($dispatchSeen.Alive -ge 0 -and $dispatchSeen.Alive -le 15) ("dispatcher: a finished job's output can be freed before its group ends (" + $dispatchSeen.Alive + " of 29 still held)")
Write-Host ""
}

# ==============================================================================
if (Test-HarnessSection 'Z' "the kit loads as an in-memory module") {
Reset-Harness
# Only the public functions are visible, and they come from the module.
$missingPublic = @($publicFunctions | Where-Object { -not (Get-Command -Name $_ -CommandType Function -ErrorAction SilentlyContinue) })
$visibleInternal = @('Invoke-PkProcessDispatchCore', 'Add-PkCrashedJob', 'New-PkBatchResult', 'Get-PkCallerFunction' | Where-Object { Get-Command -Name $_ -ErrorAction SilentlyContinue })
Test-Assert ($missingPublic.Count -eq 0 -and $visibleInternal.Count -eq 0 -and (Get-Command Invoke-PkRun).ModuleName -eq 'ParallelKit') ("only the public functions are visible, from module ParallelKit (missing: " + ($missingPublic -join ', ') + "; internal visible: " + ($visibleInternal -join ', ') + ")")

# A callback built without .GetNewClosure() sees the caller's variables,
# not ones of the same name inside the kit.
$results = [System.Collections.Generic.List[object]]::new()
$state = @{ Count = 0 }
$TimeoutSeconds = 99
$sawTimeout = @{ Value = $null }
$plainBatch = Invoke-PkProcessBatch -Commands @(@{ FilePath = $cmdExe; Arguments = '/c exit 0' }, @{ FilePath = $cmdExe; Arguments = '/c exit 0' }) -OnComplete {
    param($c, $r)
    $results.Add('mine')
    $state.Count++
    $sawTimeout.Value = $TimeoutSeconds
}
$foreign = @($plainBatch.Results | Where-Object { $_ -isnot [System.Management.Automation.PSCustomObject] }).Count
Test-Assert ($plainBatch.Results.Count -eq 2 -and $foreign -eq 0 -and $results.Count -eq 2 -and $state.Count -eq 2) ("a plain -OnComplete's `$results/`$state are the caller's, not the batch's (batch results " + $plainBatch.Results.Count + ", caller's " + $results.Count + "/" + $state.Count + ")")
Test-Assert ($sawTimeout.Value -eq 99) ("a plain -OnComplete reads the caller's `$TimeoutSeconds, not the batch's parameter (" + $sawTimeout.Value + ")")
Remove-Variable -Name TimeoutSeconds
$outcome = @{}
$plainJobs = Invoke-PkRunspaceBatch -MaxConcurrent 1 -JobParams (New-JobList -Jobs @(@{ Id = 1 })) -WorkerScript { param([int]$Id) @{ Id = ("job" + $Id) } } -ResultHandler { param($r) $outcome[$r.Id] = 1 }
$privateCall = @(Test-PkWorkerSafety -WorkerScript { param($N) Invoke-PkMessageHandler -Message 'x' -Level Info })
Test-Assert ($privateCall.Count -eq 1 -and $privateCall[0].Rule -eq 'MissingFunction') ("worker code calling one of the kit's private helpers is still flagged (" + (@($privateCall | ForEach-Object { $_.Rule }) -join ',') + ")")
Test-Assert ($outcome.Count -eq 1 -and @($plainJobs.PSObject.Properties).Count -eq 5) ("a plain -ResultHandler writes to the caller's `$outcome, not the kit's return value (caller's " + $outcome.Count + ")")
$ScriptBlock = 'mine'
$fromRun = Invoke-PkRun { $ScriptBlock }
Remove-Variable -Name ScriptBlock
Test-Assert ($fromRun -eq 'mine') ("Invoke-PkRun's block reads the caller's `$ScriptBlock, not Invoke-PkRun's parameter (" + $fromRun + ")")

# -SharedFunctionNames and Test-PkWorkerSafety find a script's functions even
# when it was run from a prompt, which keeps them in the script's own scope;
# that needs a fresh process.
$lookupScript = Join-Path $env:TEMP ("pk-lookup-" + [guid]::NewGuid().ToString("N") + ".ps1")
[System.IO.File]::WriteAllText($lookupScript, @"
. '$kitPath'
function Get-LookupDouble { param(`$N) 2 * `$N }
function Get-LookupState { `$script:lookupState }
`$out = [System.Collections.Generic.List[object]]::new()
`$null = Invoke-PkRunspaceBatch -MaxConcurrent 1 -JobParams @(@{ N = 3 }) -SharedFunctionNames Get-LookupDouble -WorkerScript { param(`$N) Get-LookupDouble -N `$N } -ResultHandler { param(`$r) `$out.Add(`$r) }.GetNewClosure()
Write-Output ('script fn=' + (`$out -join ','))
function Invoke-LookupOuter {
    function Get-LookupInner { param(`$N) 10 * `$N }
    `$inner = [System.Collections.Generic.List[object]]::new()
    `$null = Invoke-PkRunspaceBatch -MaxConcurrent 1 -JobParams @(@{ N = 4 }) -SharedFunctionNames Get-LookupInner -WorkerScript { param(`$N) Get-LookupInner -N `$N } -ResultHandler { param(`$r) `$inner.Add(`$r) }.GetNewClosure()
    Write-Output ('inner fn=' + (`$inner -join ','))
}
Invoke-LookupOuter
Write-Output ('unlisted=' + (@(Test-PkWorkerSafety -WorkerScript { param(`$N) Get-LookupDouble -N `$N }) | ForEach-Object { `$_.Rule }))
Write-Output ('script var=' + (@(Test-PkWorkerSafety -WorkerScript { param(`$N) Get-LookupState } -SharedFunctionNames Get-LookupState) | ForEach-Object { `$_.Rule }))
"@)
$lookup = Invoke-PkProcessWithTimeout -FilePath $selfExe -Arguments (ConvertTo-PkArgumentString @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-Command', ("& '" + $lookupScript + "'"))) -TimeoutMs 60000
[System.IO.File]::Delete($lookupScript)
$lookupOut = ([string]$lookup.Stdout + [string]$lookup.Stderr).Trim() -replace '\s+', ' '
Test-Assert ($lookupOut -match 'script fn=6' -and $lookupOut -match 'inner fn=40') ("in a script run from a prompt, -SharedFunctionNames finds the script's functions and ones defined inside a function (" + $lookupOut + ")")
Test-Assert ($lookupOut -match 'unlisted=MissingFunction' -and $lookupOut -match 'script var=ScriptVariable') "and Test-PkWorkerSafety still reads their source: unlisted ones and `$script: use are flagged"

# PowerShell skips a throw while $ErrorActionPreference is SilentlyContinue (or
# Ignore, which 5.1 doesn't take there) and no try is up the call stack. The
# kit's own must still stop the call that's refused, and callbacks still run
# under the script's preference. Needs a fresh process, since here the harness's
# preference counts.
$prefScript = Join-Path $env:TEMP ("pk-pref-" + [guid]::NewGuid().ToString("N") + ".ps1")
[System.IO.File]::WriteAllText($prefScript, ". '" + $kitPath + "'`r`n" + @'
$cmd = @{ FilePath = $env:ComSpec; Arguments = '/d /c exit 0' }
$box = @{ Got = $null }
$keep = { param($r) $box.Got = $r }
$preferences = @('SilentlyContinue')
if ($PSVersionTable.PSVersion.Major -ge 6) { $preferences += 'Ignore' }
foreach ($preference in $preferences) {
    $ErrorActionPreference = $preference
    $wentOn = @()
    $box.Got = $null
    $null = Invoke-PkRunspaceBatch -MaxConcurrent 1 -JobParams @(@{ Id = 1 }) -WorkerScript { param($Id) "ran with '$undeclared'" } -ResultHandler $keep
    if ($null -ne $box.Got) { $wentOn += 'refused worker' }
    Request-PkAbort
    $r = $null; $r = Invoke-PkProcessWithTimeout @cmd
    if ($null -ne $r) { $wentOn += 'start during an abort' }
    Reset-PkAbortState
    $r = $null; $r = Invoke-PkProcessBatch -Commands @($cmd) -MaxConcurrent 0
    if ($null -ne $r) { $wentOn += 'batch -MaxConcurrent 0' }
    $r = $null; $r = Invoke-PkProcessDispatch -MaxConcurrent 0 -GroupProvider { } -JobBuilder { } -JobFinalize { }
    if ($null -ne $r) { $wentOn += 'dispatcher -MaxConcurrent 0' }
    $r = $null; $r = Invoke-PkRunspaceBatch -MaxConcurrent 0 -JobParams @(@{ Id = 1 }) -WorkerScript { param($Id) $Id }
    if ($null -ne $r) { $wentOn += 'runspace jobs -MaxConcurrent 0' }
    $r = $null; $r = Start-PkProcess -FilePath 'pk-harness-no-such-program.exe'
    if ($null -ne $r) { $wentOn += 'missing program' }
    $r = $null; $r = Start-PkProcess @cmd -MaxOutputChars -1
    if ($null -ne $r) { $wentOn += 'Start-PkProcess' }
    $r = $null; $r = ConvertTo-PkArgumentString @("a`0b")
    if ($null -ne $r) { $wentOn += 'ConvertTo-PkArgumentString' }
    $job = Start-PkProcess @cmd
    $null = Wait-PkProcess -Process $job.Proc -TimeoutMs 10000
    $r = $null; $r = Wait-PkProcess -Process $job.Proc -TimeoutMs -1
    if ($null -ne $r) { $wentOn += 'Wait-PkProcess' }
    $r = $null; $r = Complete-PkProcess -Job $job -StreamTimeoutMs -2
    if ($null -ne $r) { $wentOn += 'Complete-PkProcess' }
    $null = Complete-PkProcess -Job $job -Dispose
    $box.Got = $null
    $null = Invoke-PkRunspaceBatch -MaxConcurrent 1 -JobParams @(@{ Preference = $preference }) -ResultHandler $keep -WorkerScript {
        param($Preference)
        $ErrorActionPreference = $Preference
        $r = Invoke-PkProcessBatch -Commands @(@{ FilePath = $env:ComSpec; Arguments = '/d /c exit 0' }) -MaxConcurrent 0
        if ($null -ne $r) { 'went on' }
    }
    if ($null -ne $box.Got) { $wentOn += 'in a worker' }
    $preference + ' went on: [' + ($wentOn -join ', ') + ']'
}
foreach ($preference in 'SilentlyContinue', 'Stop') {
    $ErrorActionPreference = $preference
    $box.Got = 'nothing'
    try { $null = Invoke-PkRunspaceBatch -MaxConcurrent 1 -JobParams @(@{ Id = 1 }) -WorkerScript { param($Id) $Id } -ResultHandler { param($r) $box.Got = 'stopped'; Write-Error 'mine'; $box.Got = 'carried on' } } catch { }
    'callback under ' + $preference + ' ' + $box.Got
}
# No try here: a .NET error in a callback stops the script only under Stop.
$ErrorActionPreference = 'Stop'
$null = Invoke-PkRunspaceBatch -MaxConcurrent 1 -JobParams @(@{ Id = 1 }) -WorkerScript { param($Id) $Id } -ResultHandler { param($r) [int]::Parse('x') }
'went past a .NET error under Stop'
'@)
$pref = Invoke-PkProcessWithTimeout -FilePath $selfExe -Arguments @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $prefScript) -TimeoutMs 60000
[System.IO.File]::Delete($prefScript)
$prefOut = ([string]$pref.Stdout + [string]$pref.Stderr).Trim() -replace '\s+', ' '
Test-Assert ($prefOut -like '*SilentlyContinue went on: `[`]*' -and $prefOut -notmatch 'went on: \[[^\]]') ("a script's `$ErrorActionPreference = 'SilentlyContinue' doesn't switch the kit's own errors off (" + $prefOut + ")")
Test-Assert ($prefOut -like '*callback under SilentlyContinue carried on*callback under Stop stopped*' -and $prefOut -notlike '*went past a .NET error*') "and callbacks still run under the script's preference"

# A module's private function can be shared, when the script that loaded
# the kit calls into that module.
$modDir = Join-Path $env:TEMP ("pk-harness-mod-" + $PID)
$null = New-Item -ItemType Directory -Force -Path $modDir
$modPath = Join-Path $modDir 'PkHarnessMod.psm1'
[System.IO.File]::WriteAllText($modPath, @'
function Get-ModPrivate { param($N) 100 + $N }
function Invoke-ModWork {
    $out = [System.Collections.Generic.List[object]]::new()
    $null = Invoke-PkRunspaceBatch -MaxConcurrent 1 -JobParams @(@{ N = 5 }) -SharedFunctionNames Get-ModPrivate -WorkerScript { param($N) Get-ModPrivate -N $N } -ResultHandler { param($r) $out.Add($r) }.GetNewClosure()
    'module private=' + ($out -join ',')
}
Export-ModuleMember -Function Invoke-ModWork
'@)
$modScript = Join-Path $modDir 'use.ps1'
[System.IO.File]::WriteAllText($modScript, ". '" + $kitPs1 + "'`r`nImport-Module '" + $modPath + "'`r`nInvoke-ModWork`r`n. '" + $kitPs1 + "'`r`n'kit modules=' + @(Get-Module -Name ParallelKit).Count`r`n")
$modRun = Invoke-PkProcessWithTimeout -FilePath $selfExe -Arguments (ConvertTo-PkArgumentString @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-Command', ("& '" + $modScript + "'"))) -TimeoutMs 60000
Remove-Item -LiteralPath $modDir -Recurse -Force -ErrorAction SilentlyContinue
$modOut = ([string]$modRun.Stdout + [string]$modRun.Stderr).Trim() -replace '\s+', ' '
Test-Assert ($modOut -match 'module private=105') ("a module's private function can be shared with workers (" + $modOut + ")")
Test-Assert ($modOut -match 'kit modules=1') "loading the kit a second time leaves one ParallelKit module, not two"

# The batch's closures only see global functions, so it can't count on its
# public ones being global: here the kit is loaded inside another module, for
# that module only.
if ($AsModule) {
    $scopeText = "Import-Module '" + (Join-Path $moduleBuilt 'ParallelKit.psd1') + "'"
} else {
    $scopeText = [System.IO.File]::ReadAllText($kitPs1)
    $scopeClose = '} | Import-Module -Global'
    Test-Assert ([regex]::Matches($scopeText, [regex]::Escape($scopeClose)).Count -eq 1) "the kit's last line is still the import this test rewrites"
    $scopeText = $scopeText.Replace($scopeClose, '} | Import-Module')
}
$scopeDir = Join-Path $env:TEMP ("pk-harness-scope-" + $PID)
$null = New-Item -ItemType Directory -Force -Path $scopeDir
$scopeModule = Join-Path $scopeDir 'PkHarnessScope.psm1'
[System.IO.File]::WriteAllText($scopeModule, $scopeText + @'

function Invoke-ScopeBatch {
    $codes = [System.Collections.Generic.List[object]]::new()
    $batch = Invoke-PkProcessBatch -Commands @(
        @{ FilePath = $env:ComSpec; Arguments = '/c exit 7' }
        @{ FilePath = 'C:\pk-harness-no-such-program.exe'; Arguments = '' }
    ) -OnComplete { param($c, $r) $codes.Add($r.ExitCode) }.GetNewClosure()
    'finished=' + ($codes -join ',') + ' results=' + $batch.Results.Count + ' starterrors=' + @($batch.Results | Where-Object { $_.StartError }).Count
}
Export-ModuleMember -Function Invoke-ScopeBatch
'@)
$scopeScript = Join-Path $scopeDir 'use.ps1'
[System.IO.File]::WriteAllText($scopeScript, "Import-Module '" + $scopeModule + "'`r`n'kit global=' + [bool](Get-ChildItem Function: | Where-Object { `$_.Name -eq 'Complete-PkProcess' })`r`ntry { Invoke-ScopeBatch } catch { 'error: ' + `$_ }`r`n")
$scopeRun = Invoke-PkProcessWithTimeout -FilePath $selfExe -Arguments (ConvertTo-PkArgumentString @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-Command', ("& '" + $scopeScript + "'"))) -TimeoutMs 60000
Remove-Item -LiteralPath $scopeDir -Recurse -Force -ErrorAction SilentlyContinue
$scopeOut = ([string]$scopeRun.Stdout + [string]$scopeRun.Stderr).Trim() -replace '\s+', ' '
Test-Assert ($scopeOut -match 'kit global=False' -and $scopeOut -match 'finished=7 results=2 starterrors=1') ("a batch runs when the kit's functions aren't global (" + $scopeOut + ")")
Test-Assert ($scopeOut -match "a command couldn't start") "and reports the command that couldn't start"
Write-Host ""
}

# ==============================================================================
if (Test-HarnessSection 'AA' "callbacks inside a worker, and drives made inside a function") {
# Inside a worker the kit's functions are plain copies, not a module, so only
# their pk-prefixed names keep them out of a closure-less callback's way.
Reset-Harness
$workerOut = [System.Collections.Generic.List[object]]::new()
$null = Invoke-PkRunspaceBatch -MaxConcurrent 1 -JobParams (New-JobList -Jobs @(@{ CmdExe = $cmdExe })) -ResultHandler { param($r) $workerOut.Add($r) }.GetNewClosure() -WorkerScript {
    param($CmdExe)
    # Every variable name visible from where this runs, up the scope chain.
    $probe = {
        $probeSeen = @{}
        for ($probeScope = 1; $probeScope -lt 40; $probeScope++) {
            try { foreach ($probeVar in (Get-Variable -Scope $probeScope -ErrorAction Stop)) { $probeSeen[$probeVar.Name] = $true } } catch { break }
        }
        ,@($probeSeen.Keys)
    }
    $baseline = & $probe
    $results = [System.Collections.Generic.List[object]]::new()
    $state = @{ Count = 0 }
    $TimeoutSeconds = 99
    $running = 'my running'
    $seenBy = @{}
    $batch = Invoke-PkProcessBatch -Commands @(@{ FilePath = $CmdExe; Arguments = '/c exit 0' }, @{ FilePath = $CmdExe; Arguments = '/c exit 0' }) -OnComplete {
        param($cbCommand, $cbResult)
        $results.Add('mine')
        $state.Count++
        $seenBy.Timeout = $TimeoutSeconds
        $seenBy.OnComplete = & $probe
    }
    $feed = @{ Given = $false }
    $null = Invoke-PkProcessDispatch -MaxConcurrent 1 `
        -GroupProvider { if ($feed.Given) { return $null }; $feed.Given = $true; $seenBy.Provider = & $probe; return 'g' } `
        -JobBuilder { param($cbGroup) $seenBy.Builder = & $probe; return @(@{ FilePath = $CmdExe; Arguments = '/c exit 0' }) } `
        -JobFinalize { param($cbJob, $cbPending) $null = Complete-PkProcess -Job $cbJob; $seenBy.Running = $running; $seenBy.Finalize = & $probe }
    # What a function's frame adds by itself, on top of what was already visible.
    $automatic = @('args', 'input', 'MyInvocation', 'PSBoundParameters', 'PSCmdlet', 'PSCommandPath', 'PSScriptRoot', 'foreach', 'switch', 'this', '_', 'cbCommand', 'cbResult', 'cbGroup', 'cbJob', 'cbPending', 'probeSeen', 'probeScope', 'probeVar')
    $extra = @{}
    foreach ($where in 'OnComplete', 'Provider', 'Builder', 'Finalize') {
        foreach ($n in $seenBy[$where]) {
            if ($baseline -notcontains $n -and $automatic -notcontains $n -and $n -notlike 'pk*' -and @('results', 'state', 'TimeoutSeconds', 'running', 'seenBy', 'batch', 'feed', 'probe', 'baseline', 'automatic', 'extra') -notcontains $n) { $extra[$n] = $true }
        }
    }
    [pscustomobject]@{
        BatchResults = $batch.Results.Count
        Foreign      = @($batch.Results | Where-Object { $_ -isnot [System.Management.Automation.PSCustomObject] }).Count
        Mine         = $results.Count
        State        = $state.Count
        Timeout      = $seenBy.Timeout
        Running      = $seenBy.Running
        Extra        = (@($extra.Keys | Sort-Object) -join ', ')
    }
}
$wr = $workerOut[0]
Test-Assert ($null -ne $wr -and $wr.BatchResults -eq 2 -and $wr.Foreign -eq 0 -and $wr.Mine -eq 2 -and $wr.State -eq 2) ("in a worker, a plain -OnComplete's `$results/`$state are the worker's, not the batch's (batch results " + $wr.BatchResults + ", worker's " + $wr.Mine + "/" + $wr.State + ")")
Test-Assert ($wr.Timeout -eq 99 -and $wr.Running -eq 'my running') ("in a worker, plain callbacks read the worker's `$TimeoutSeconds and `$running (" + $wr.Timeout + ", " + $wr.Running + ")")
Test-Assert ($wr.Extra -eq '') ("in a worker, no kit variable without the pk prefix is visible to a plain callback (found: " + $wr.Extra + ")")

# A drive made with New-PSDrive inside a function is only visible from there.
Reset-Harness
$driveDir = Join-Path $env:TEMP ("pk-harness-fndrive-" + $PID)
$null = New-Item -ItemType Directory -Force -Path (Join-Path $driveDir 'sub')
Push-Location -LiteralPath $driveDir
$driveDir = (Get-Location).ProviderPath   # the long form; %TEMP% can be an 8.3 path
Pop-Location
[System.IO.File]::WriteAllText((Join-Path $driveDir 'pk-fn.cmd'), "@echo pk-fn ran in %CD%`r`n")
function Test-HarnessFunctionDrive {
    param([string]$Root)
    $null = New-PSDrive -Name PkFnDrive -PSProvider FileSystem -Root $Root
    $sub = Join-Path $Root 'sub'
    $wrong = [System.Collections.Generic.List[string]]::new()
    $check = {
        param($what, $got)
        if (([string]$got).Trim() -ine $sub) { $wrong.Add($what + '=' + ([string]$got).Trim()) }
    }
    try { & $check 'timeout' (Invoke-PkProcessWithTimeout -FilePath $cmdExe -Arguments '/c cd' -WorkingDirectory 'PkFnDrive:\sub').Stdout } catch { $wrong.Add('timeout threw') }
    try {
        $started = Start-PkProcess -FilePath $cmdExe -Arguments '/c cd' -WorkingDirectory 'PkFnDrive:\sub'
        $null = Wait-PkProcess -Process $started['Proc'] -TimeoutMs 10000
        & $check 'start' (Complete-PkProcess -Job $started -Dispose).Stdout
    } catch { $wrong.Add('start threw') }
    $batch = Invoke-PkProcessBatch -Commands @(@{ FilePath = $cmdExe; Arguments = '/c cd'; WorkingDirectory = 'PkFnDrive:\sub' })
    & $check 'batch' $batch.Results[0].Stdout
    $inRun = Invoke-PkRun { Invoke-PkProcessBatch -Commands @(@{ FilePath = $cmdExe; Arguments = '/c cd'; WorkingDirectory = 'PkFnDrive:\sub' }) }
    & $check 'batch in Invoke-PkRun' $inRun.Results[0].Stdout
    $feed = @{ Given = $false }
    $out = @{ Text = $null }
    $null = Invoke-PkProcessDispatch -MaxConcurrent 1 `
        -GroupProvider { if ($feed.Given) { return $null }; $feed.Given = $true; return 'g' } `
        -JobBuilder { param($g) return @(@{ FilePath = $cmdExe; Arguments = '/c cd'; WorkingDirectory = 'PkFnDrive:\sub' }) } `
        -JobFinalize { param($j, $p) $out.Text = (Complete-PkProcess -Job $j).Stdout }
    & $check 'dispatch' $out.Text
    $fileText = $null
    try { $fileText = (Invoke-PkProcessWithTimeout -FilePath 'PkFnDrive:\pk-fn.cmd').Stdout.Trim() } catch { $fileText = [string]$_ }
    return [pscustomobject]@{ Wrong = ($wrong -join ', '); FileText = $fileText }
}
try { $fnDrive = Test-HarnessFunctionDrive -Root $driveDir } finally { Remove-Item -LiteralPath $driveDir -Recurse -Force -ErrorAction SilentlyContinue }
Test-Assert ($fnDrive.Wrong -eq '') ("a WorkingDirectory on a drive made inside the calling function works from every entry point (wrong: " + $fnDrive.Wrong + ")")
Test-Assert ($fnDrive.FileText -like 'pk-fn ran in *') ("and so does a FilePath on that drive (" + $fnDrive.FileText + ")")
$noDrive = $null
try { $null = Invoke-PkProcessWithTimeout -FilePath $cmdExe -Arguments '/c cd' -WorkingDirectory 'PkNoSuchDrive:\x' } catch { $noDrive = [string]$_ }
Test-Assert ($noDrive -like '*could not start*') "a drive that doesn't exist anywhere still fails with a clear start error"
# PowerShell also ends strings at curly quotes, and a drive lookup in the
# caller's session puts the path in a string: a path mustn't be able to end it.
$curly = [string][char]0x2019
$global:pkHarnessInjected = $false
try { $null = Invoke-PkProcessWithTimeout -FilePath $cmdExe -Arguments '/c cd' -WorkingDirectory ('PkNoDrive' + $curly + '); $global:pkHarnessInjected = $true; (' + $curly + ':\x') } catch { $null = $_ }   # failing to start is expected here; only the flag matters
$injected = $global:pkHarnessInjected
Remove-Variable -Name pkHarnessInjected -Scope Global
Test-Assert (-not $injected) "a path with a curly quote stays a path when it's looked up in the caller's session"

# A path with no drive (\Windows\System32) or a drive with no folder
# (C:System32) depends on PowerShell's current location, not the process's. A
# real test only when the process's folder is on another drive, as on GitHub's
# runners.
Reset-Harness
$windows = $env:SystemRoot
$noDriveDir = $windows.Substring(2) + '\System32'
$expectDir = Join-Path $windows 'System32'
$incompleteResult = @{}
Push-Location -LiteralPath $windows
try {
    foreach ($case in @(@{ Name = 'no drive'; Path = $noDriveDir }, @{ Name = 'drive with no folder'; Path = ($windows.Substring(0, 2) + 'System32') })) {
        try { $incompleteResult[$case.Name] = (Invoke-PkProcessWithTimeout -FilePath $cmdExe -Arguments '/c cd' -WorkingDirectory $case.Path).Stdout.Trim() } catch { $incompleteResult[$case.Name] = [string]$_ }
    }
    Push-Location -LiteralPath 'HKLM:\'
    try { $incompleteResult['from the registry'] = (Invoke-PkProcessWithTimeout -FilePath $cmdExe -Arguments '/c cd' -WorkingDirectory $noDriveDir).Stdout.Trim() } catch { $incompleteResult['from the registry'] = [string]$_ }
    finally { Pop-Location }
    $fileNoDrive = $null
    try { $fileNoDrive = (Invoke-PkProcessWithTimeout -FilePath ($windows.Substring(2) + '\System32\cmd.exe') -Arguments '/c exit 5').ExitCode } catch { $fileNoDrive = [string]$_ }
} finally { Pop-Location }
$wrongDirs = @($incompleteResult.Keys | Where-Object { $incompleteResult[$_] -ine $expectDir } | ForEach-Object { $_ + '=' + $incompleteResult[$_] })
Test-Assert ($wrongDirs.Count -eq 0) ("a WorkingDirectory that depends on a current drive or folder follows PowerShell's location, not the process's (wrong: " + ($wrongDirs -join ', ') + ")")
Test-Assert ($fileNoDrive -eq 5) ("and so does a FilePath with no drive (" + $fileNoDrive + ")")

# A non-terminating error in a worker that finishes during an abort's drain
# is reported, the same as one that finishes in the main loop.
Reset-Harness
$poll = @{ Count = 0 }
$softOut = [System.Collections.Generic.List[object]]::new()
$softRun = Invoke-PkRunspaceBatch -MaxConcurrent 2 -JobParams (New-JobList -Jobs @(@{ Id = 1 }, @{ Id = 2 })) -WorkerScript {
    param([int]$Id)
    for ($i = 0; $i -lt 100; $i++) { if (Test-PkCancelRequested) { break }; [System.Threading.Thread]::Sleep(50) }
    [System.Threading.Thread]::Sleep(500)
    Write-Error ("soft drain " + $Id)
    return $Id
} -PollCallback { $poll.Count++; if ($poll.Count -eq 3) { Request-PkAbort } }.GetNewClosure() -ResultHandler { param($r) $softOut.Add($r) }.GetNewClosure()
$softMessages = @($script:messages | Where-Object { $_.Level -eq 'Error' -and $_.Message -like 'Runspace error: soft drain*' }).Count
Test-Assert ($softRun.Aborted -and $softRun.CrashedCount -eq 0 -and $softOut.Count -eq 2 -and $softMessages -eq 2) ("a non-terminating error during an abort's drain is reported (messages " + $softMessages + ", results " + $softOut.Count + ")")
$softErrorsProp = $softRun.PSObject.Properties['Errors']   # read safely: strict mode throws on a missing property
$softErrorIds = @()
if ($null -ne $softErrorsProp) { $softErrorIds = @($softErrorsProp.Value | ForEach-Object { $_.Job['Id'] } | Sort-Object) }
Test-Assert (($softErrorIds -join ',') -eq '1,2') ("and lands in Errors with its job (" + ($softErrorIds -join ',') + ")")
Reset-Harness
Write-Host ""
}

# ==============================================================================
if (Test-HarnessSection 'AB' "a finished job's slot is refilled without waiting out a sleep") {

# A dispatcher that slept 50 ms between polls would need two sleeps per program
# at -MaxConcurrent 1, over 100 ms each; the test allows 90.
$bestPerProgram = [double]::MaxValue
for ($try = 0; $try -lt 3 -and $bestPerProgram -ge 90; $try++) {
    $shortCommands = foreach ($i in 1..30) { @{ FilePath = $cmdExe; Arguments = '/d /c exit 0' } }
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $shortBatch = Invoke-PkProcessBatch -Commands $shortCommands -MaxConcurrent 1
    $sw.Stop()
    $bestPerProgram = [Math]::Min($bestPerProgram, $sw.Elapsed.TotalMilliseconds / 30)
}
Test-Assert ($shortBatch.Results.Count -eq 30) "every short program has a result"
Test-Assert ($bestPerProgram -lt 90) ("short programs aren't held back by the poll (best average " + [int]$bestPerProgram + " ms each)")

# The same for runspace jobs: a 100 ms poll sleep per 20 ms worker would fail
# the 70 ms limit.
$bestPerJob = [double]::MaxValue
for ($try = 0; $try -lt 3 -and $bestPerJob -ge 70; $try++) {
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $null = Invoke-PkRunspaceBatch -MaxConcurrent 1 -JobParams (New-JobList -Jobs @(foreach ($i in 1..20) { @{ Id = $i } })) -WorkerScript {
        param([int]$Id)
        $spin = [System.Diagnostics.Stopwatch]::StartNew()
        while ($spin.ElapsedMilliseconds -lt 20) { }
    } -ResultHandler { param($r) }
    $sw.Stop()
    $bestPerJob = [Math]::Min($bestPerJob, $sw.Elapsed.TotalMilliseconds / 20)
}
Test-Assert ($bestPerJob -lt 70) ("short workers aren't held back by the poll (best average " + [int]$bestPerJob + " ms each)")

# A -JobPollCompleted that keeps saying not done after its program exits mustn't
# leave that signaled handle in the wait, or every wait ends at once and the
# loop spins. Checked while the second program still runs, then with both
# exited.
$spinState = @{ Given = $false; Polls = 0 }
$spinRun = Invoke-PkProcessDispatch -MaxConcurrent 2 `
    -GroupProvider { if ($spinState.Given) { return $null }; $spinState.Given = $true; return 'g' }.GetNewClosure() `
    -JobBuilder { param($g) @{ FilePath = $cmdExe; Arguments = '/d /c exit 0' }, @{ FilePath = $pingExe; Arguments = '-n 2 127.0.0.1' } }.GetNewClosure() `
    -JobPollCompleted { param($job) $spinState.Polls++; $job['Proc'].HasExited -and $job['Stopwatch'].Elapsed.TotalMilliseconds -gt 2000 }.GetNewClosure() `
    -JobFinalize { param($job, $q) $null = Complete-PkProcess -Job $job }
Test-Assert ($spinRun.GroupResults.Count -eq 1 -and $spinState.Polls -lt 500) ("a lagging -JobPollCompleted doesn't spin the loop (" + $spinState.Polls + " polls in 2 s)")

# 70 programs at once: more than the 62 one wait can hold.
$wideCommands = foreach ($i in 1..70) { @{ FilePath = $pingExe; Arguments = '-n 2 127.0.0.1' } }
$wide = Invoke-PkProcessBatch -Commands $wideCommands -MaxConcurrent 70
$wideOk = @($wide.Results | Where-Object { $_.ExitCode -eq 0 }).Count
Test-Assert ($wideOk -eq 70) "70 programs at once all finish ($wideOk ok)"
$wideRun = Invoke-PkRunspaceBatch -MaxConcurrent 70 -JobParams (New-JobList -Jobs @(foreach ($i in 1..70) { @{ Id = $i } })) -WorkerScript {
    param([int]$Id)
    [System.Threading.Thread]::Sleep(500)
    return $Id
} -ResultHandler { param($r) }
Test-Assert ($wideRun.Aborted -eq $false -and $wideRun.CrashedCount -eq 0) "70 runspace jobs at once all finish"

# A starter whose .Proc isn't a Process still gets waited on and finished.
$fakeState = @{ Given = $false; Finished = 0; Started = [System.Diagnostics.Stopwatch]::StartNew() }
$fakeRun = Invoke-PkProcessDispatch -MaxConcurrent 2 `
    -GroupProvider { if ($fakeState.Given) { return $null }; $fakeState.Given = $true; return 'g' }.GetNewClosure() `
    -JobBuilder { param($g) @{ Fake = 1 }, @{ FilePath = $pingExe; Arguments = '-n 2 127.0.0.1' } }.GetNewClosure() `
    -JobStarter { param($job) if ($job['Fake']) { $job['Proc'] = 'not a process' } else { $s = Start-PkProcess -FilePath $job['FilePath'] -Arguments $job['Arguments']; foreach ($k in $s.Keys) { $job[$k] = $s[$k] } }; return $job } `
    -JobPollCompleted { param($job) if ($job['Fake']) { $fakeState.Started.ElapsedMilliseconds -gt 300 } else { $job['Proc'].HasExited } }.GetNewClosure() `
    -JobFinalize { param($job, $q) $fakeState.Finished++; if (-not $job['Fake']) { $null = Complete-PkProcess -Job $job } }.GetNewClosure() `
    -JobAbortCleanup { param($job) }
Test-Assert ($fakeState.Finished -eq 2 -and $fakeRun.JobStarterFailedCount -eq 0) "a job whose .Proc isn't a process doesn't stop the wait ($($fakeState.Finished) finished)"

# Dispatchers sharing a budget take turns: one with a queue must not retake each
# slot it frees before the other has seen it free. A starts first, so every run
# of A's would come before B's first if A held on to the slot.
$turnBudget = [System.Threading.SemaphoreSlim]::new(1, 1)
$turnLog = [System.Collections.Concurrent.ConcurrentQueue[string]]::new()
$turnJobs = New-JobList -Jobs @(
    @{ Tag = 'A'; DelayMs = 0; Budget = $turnBudget; Log = $turnLog; Exe = $cmdExe },
    @{ Tag = 'B'; DelayMs = 300; Budget = $turnBudget; Log = $turnLog; Exe = $cmdExe })
$null = Invoke-PkRunspaceBatch -MaxConcurrent 2 -JobParams $turnJobs -ResultHandler { param($r) } -WorkerScript {
    param([string]$Tag, [int]$DelayMs, [System.Threading.SemaphoreSlim]$Budget, $Log, [string]$Exe)
    [System.Threading.Thread]::Sleep($DelayMs)
    $feed = @{ Given = $false }
    $null = Invoke-PkProcessDispatch -MaxConcurrent $Budget `
        -GroupProvider { if ($feed.Given) { return $null }; $feed.Given = $true; return 'g' }.GetNewClosure() `
        -JobBuilder { param($g) foreach ($i in 1..30) { @{ FilePath = $Exe; Arguments = '/d /c ping -n 1 127.0.0.1 >nul' } } }.GetNewClosure() `
        -JobFinalize { param($job, $q) $null = Complete-PkProcess -Job $job; $Log.Enqueue($Tag) }.GetNewClosure()
}
$turnOrder = -join $turnLog.ToArray()
$turnBudget.Dispose()
$turnFirstB = $turnOrder.IndexOf('B')
Test-Assert ($turnOrder.Length -eq 60 -and $turnFirstB -ge 0 -and $turnFirstB -lt 15) ("dispatchers sharing a budget take turns ($turnFirstB of A's ran before B's first: $turnOrder)")

# The same loop inside a worker, where the wait helper is a plain copy.
$workerWait = [System.Collections.Generic.List[object]]::new()
$null = Invoke-PkRunspaceBatch -MaxConcurrent 1 -JobParams (New-JobList -Jobs @(@{ CmdExe = $cmdExe })) -WorkerScript {
    param([string]$CmdExe)
    $inner = Invoke-PkProcessBatch -Commands @(@{ FilePath = $CmdExe; Arguments = '/d /c exit 0' }, @{ FilePath = $CmdExe; Arguments = '/d /c ping -n 2 127.0.0.1 >nul' }) -MaxConcurrent 2
    return @($inner.Results | Where-Object { $_.ExitCode -eq 0 }).Count
} -ResultHandler { param($r) $workerWait.Add($r) }.GetNewClosure()
Test-Assert ($workerWait.Count -eq 1 -and $workerWait[0] -eq 2) "a batch inside a worker waits and finishes (results: $($workerWait -join ','))"
Reset-Harness
Write-Host ""
}

# ==============================================================================
if (Test-HarnessSection 'AC' "the dispatcher's per-job time limit") {

function Get-LimitEntry { param($Run, [string]$Name) return ,@($Run.Log | Where-Object { $_.Name -eq $Name }) }

# -TimeoutSeconds, and a job's own key overriding it in both directions.
$limitRun = Invoke-LimitGroup -Extra @{ TimeoutSeconds = 2 } -Jobs @(
    @{ Name = 'slow'; FilePath = $cmdExe; Arguments = ('/c ""' + $pingExe + '" -n 37 127.0.0.1"') },
    @{ Name = 'fast'; FilePath = $cmdExe; Arguments = '/c exit 0' },
    @{ Name = 'optout'; FilePath = $pingExe; Arguments = '-n 4 127.0.0.1'; TimeoutSeconds = 0 },
    @{ Name = 'shorter'; FilePath = $pingExe; Arguments = '-n 30 127.0.0.1'; TimeoutSeconds = 0.5 })
$slow = Get-LimitEntry $limitRun 'slow'; $fast = Get-LimitEntry $limitRun 'fast'; $optout = Get-LimitEntry $limitRun 'optout'; $shorter = Get-LimitEntry $limitRun 'shorter'
Test-Assert ($null -eq $limitRun.Problem -and $slow.Count -eq 1 -and $slow[0].TimedOut -eq $true -and $slow[0].ExitCode -ne 0 -and $slow[0].At -ge 2 -and $slow[0].At -lt 8) ("-TimeoutSeconds kills an overrunning job, and -JobFinalize sees TimedOut (problem: " + $limitRun.Problem + ")")
Test-Assert ((Get-LimitPingCount 37) -eq 0) "and what it started is killed with it"
Test-Assert ($fast.Count -eq 1 -and $fast[0].TimedOut -eq $false -and $fast[0].ExitCode -eq 0) "a job that finishes in time has TimedOut = `$false"
Test-Assert ($optout.Count -eq 1 -and $optout[0].TimedOut -eq $false -and $optout[0].ExitCode -eq 0 -and $optout[0].At -ge 2.5) "a job's TimeoutSeconds = 0 opts out of -TimeoutSeconds"
Test-Assert ($shorter.Count -eq 1 -and $shorter[0].TimedOut -eq $true -and $shorter[0].At -lt 1.9) "a job's own TimeoutSeconds beats -TimeoutSeconds, and can be fractional"

# A job's key with no -TimeoutSeconds; a job without the key isn't limited.
$limitRun = Invoke-LimitGroup -Jobs @(
    @{ Name = 'limited'; FilePath = $pingExe; Arguments = '-n 30 127.0.0.1'; TimeoutSeconds = 1 },
    @{ Name = 'free'; FilePath = $pingExe; Arguments = '-n 3 127.0.0.1' })
$limited = Get-LimitEntry $limitRun 'limited'; $free = Get-LimitEntry $limitRun 'free'
Test-Assert ($limited.Count -eq 1 -and $limited[0].TimedOut -eq $true -and $limited[0].At -lt 5) ("a job's TimeoutSeconds works without -TimeoutSeconds (problem: " + $limitRun.Problem + ")")
Test-Assert ($free.Count -eq 1 -and $free[0].TimedOut -eq $false -and $free[0].ExitCode -eq 0) "and a job without the key runs to its end"

# Still in force while an abort waits for running jobs.
$limitCts = [System.Threading.CancellationTokenSource]::new()
$limitCts.CancelAfter(500)
$limitCleaned = [System.Collections.Generic.List[object]]::new()
$limitRun = Invoke-LimitGroup -Jobs @(@{ Name = 'drain'; FilePath = $pingExe; Arguments = '-n 30 127.0.0.1' }) -Extra @{ TimeoutSeconds = 2; CancelToken = $limitCts.Token; JobAbortCleanup = { param($job) $limitCleaned.Add($job['Name']) }.GetNewClosure() }
$drain = Get-LimitEntry $limitRun 'drain'
Test-Assert ($null -ne $limitRun.Result -and $limitRun.Result.Aborted -and $limitRun.Result.ForceKilledCount -eq 0 -and $drain.Count -eq 1 -and $drain[0].TimedOut -eq $true -and $limitCleaned.Count -eq 0 -and $limitRun.Secs -lt 10) ("a limit fires during an abort's wait, and the job is finalized (" + [int]$limitRun.Secs + "s, problem: " + $limitRun.Problem + ")")
$limitCts.Dispose()

# A starter that sets no Stopwatch is still timed.
$noWatchStarter = { param($job) $s = Start-PkProcess -FilePath $job['FilePath'] -Arguments $job['Arguments']; $job['Proc'] = $s.Proc; $job['StdoutTask'] = $s.StdoutTask; $job['StderrTask'] = $s.StderrTask; return $job }
$limitRun = Invoke-LimitGroup -Jobs @(@{ Name = 'nowatch'; FilePath = $pingExe; Arguments = '-n 30 127.0.0.1' }) -Extra @{ TimeoutSeconds = 1; JobStarter = $noWatchStarter }
$noWatch = Get-LimitEntry $limitRun 'nowatch'
Test-Assert ($noWatch.Count -eq 1 -and $noWatch[0].TimedOut -eq $true -and $noWatch[0].At -lt 5) ("a starter with no Stopwatch is still timed (problem: " + $limitRun.Problem + ")")

# A job with no real process is left to its own -JobPollCompleted.
$customClock = [System.Diagnostics.Stopwatch]::StartNew()
$limitRun = Invoke-LimitGroup -Jobs @(@{ Name = 'custom' }) -Extra @{
    TimeoutSeconds = 1
    JobStarter = { param($job) $job['Proc'] = 'not a process'; return $job }
    JobPollCompleted = { param($job) return ($customClock.Elapsed.TotalSeconds -ge 1.8) }.GetNewClosure()
}
$custom = Get-LimitEntry $limitRun 'custom'
Test-Assert ($null -eq $limitRun.Problem -and $null -ne $limitRun.Result -and $custom.Count -eq 1 -and $custom[0].TimedOut -eq $false -and $custom[0].At -ge 1.7) ("a job whose .Proc isn't a process isn't timed (problem: " + $limitRun.Problem + ")")

# A program that can't be stopped gets one try and one warning, not a taskkill
# on every pass. A Process that was never started can't be stopped or read.
Reset-Harness
$stuckClock = [System.Diagnostics.Stopwatch]::StartNew()
$limitRun = Invoke-LimitGroup -Jobs @(@{ Name = 'stuck' }) -Extra @{
    TimeoutSeconds = 0.2
    JobStarter = { param($job) $job['Proc'] = [System.Diagnostics.Process]::new(); return $job }
    JobPollCompleted = { param($job) return ($stuckClock.Elapsed.TotalSeconds -ge 1) }.GetNewClosure()
    JobFinalize = { param($job, $q) }
}
$stuckWarnings = @($script:messages | Where-Object { $_.Level -eq 'Warn' -and $_.Message -like "*couldn't be stopped*" }).Count
Test-Assert ($null -eq $limitRun.Problem -and $null -ne $limitRun.Result -and $stuckWarnings -eq 1) ("a program that can't be stopped gets one warning and the run carries on (warnings " + $stuckWarnings + ", problem: " + $limitRun.Problem + ")")
Reset-Harness

# Fractional, and under 0.5 s: not rounded to 0, which would mean no limit.
$limitRun = Invoke-LimitGroup -Extra @{ TimeoutSeconds = 0.4 } -Jobs @(@{ Name = 'fraction'; FilePath = $pingExe; Arguments = '-n 30 127.0.0.1' })
$fraction = Get-LimitEntry $limitRun 'fraction'
Test-Assert ($fraction.Count -eq 1 -and $fraction[0].TimedOut -eq $true -and $fraction[0].At -lt 5) "a fractional -TimeoutSeconds isn't rounded away"
$fractionBatch = Invoke-PkProcessBatch -TimeoutSeconds 0.4 -Commands @(@{ FilePath = $pingExe; Arguments = '-n 30 127.0.0.1' })
Test-Assert ($fractionBatch.Results[0].TimedOut -eq $true) "and neither is the batch's"

# A plain callback must read the caller's $TimeoutSeconds (1.5 here), not the
# dispatcher's parameter of that name (left at its default, 0), which would end
# the job at once.
$TimeoutSeconds = 1.5
$limitRun = Invoke-LimitGroup -Jobs @(@{ Name = 'plain'; FilePath = $cmdExe; Arguments = '/c exit 0' }) -Extra @{
    TimeoutSeconds = 30
    JobPollCompleted = { param($job) $job['Proc'].HasExited -and $job['Stopwatch'].Elapsed.TotalSeconds -ge $TimeoutSeconds }
}
Remove-Variable -Name TimeoutSeconds
$plain = Get-LimitEntry $limitRun 'plain'
Test-Assert ($plain.Count -eq 1 -and $plain[0].At -ge 1.4 -and $plain[0].At -lt 10) ("a plain -JobPollCompleted reads the caller's `$TimeoutSeconds, not the dispatcher's (finished at " + $(if ($plain.Count) { [Math]::Round($plain[0].At, 1) }) + " s)")

# A bad key fails that job's start, before anything runs.
Reset-Harness
$limitRun = Invoke-LimitGroup -Jobs @(
    @{ Name = 'word'; FilePath = $pingExe; Arguments = '-n 33 127.0.0.1'; TimeoutSeconds = 'soon' },
    @{ Name = 'minus'; FilePath = $pingExe; Arguments = '-n 33 127.0.0.1'; TimeoutSeconds = -1 },
    @{ Name = 'nan'; FilePath = $pingExe; Arguments = '-n 33 127.0.0.1'; TimeoutSeconds = 'NaN' })
$badKeyMessages = @($script:messages | Where-Object { $_.Level -eq 'Error' -and $_.Message -like "*TimeoutSeconds must be*" }).Count
Test-Assert ($null -ne $limitRun.Result -and $limitRun.Result.JobStarterFailedCount -eq 3 -and $limitRun.Log.Count -eq 0 -and $badKeyMessages -eq 3) ("a bad TimeoutSeconds key is a failed start with a clear message (messages " + $badKeyMessages + ", problem: " + $limitRun.Problem + ")")
Reset-Harness

# A retry of a timed-out job gets a fresh clock.
$limitRun = Invoke-LimitGroup -Jobs @(@{ Name = 'retry'; FilePath = $pingExe; Arguments = '-n 30 127.0.0.1'; Retry = 1 }) -Extra @{ TimeoutSeconds = 1 }
$retried = Get-LimitEntry $limitRun 'retry'
Test-Assert ($retried.Count -eq 2 -and $retried[0].TimedOut -and $retried[1].TimedOut -and ($retried[1].At - $retried[0].At) -ge 0.8) ("a retried job gets a fresh clock (" + $retried.Count + " runs, problem: " + $limitRun.Problem + ")")

$limitRun = Invoke-LimitGroup -Jobs @(@{ Name = 'x'; FilePath = $cmdExe; Arguments = '/c exit 0' }) -Extra @{ TimeoutSeconds = -1 }
Test-Assert ($null -ne $limitRun.Problem -and $limitRun.Problem -like '*-TimeoutSeconds must be*') "a negative -TimeoutSeconds is refused by the dispatcher"

# The batch: a command's own key, and a bad one still gets a result.
$keyBatch = Invoke-PkProcessBatch -MaxConcurrent 4 -TimeoutSeconds 1 -Commands @(
    @{ Name = 'own'; FilePath = $pingExe; Arguments = '-n 30 127.0.0.1'; TimeoutSeconds = 0.5 },
    @{ Name = 'optout'; FilePath = $pingExe; Arguments = '-n 3 127.0.0.1'; TimeoutSeconds = 0 },
    @{ Name = 'inherit'; FilePath = $pingExe; Arguments = '-n 30 127.0.0.1' },
    @{ Name = 'bad'; FilePath = $pingExe; Arguments = '-n 33 127.0.0.1'; TimeoutSeconds = 'soon' })
$keyResult = @{}
foreach ($r in $keyBatch.Results) { $keyResult[$r.Command['Name']] = $r }
Test-Assert ($keyBatch.Results.Count -eq 4 -and $keyResult['own'].TimedOut -and $keyResult['inherit'].TimedOut) ("batch: a command's TimeoutSeconds key and -TimeoutSeconds both fire (" + $keyBatch.Results.Count + " results)")
Test-Assert ($keyResult.ContainsKey('optout') -and -not $keyResult['optout'].TimedOut -and $keyResult['optout'].ExitCode -eq 0) "batch: a command's TimeoutSeconds = 0 opts out"
Test-Assert ($keyResult.ContainsKey('bad') -and $keyResult['bad'].StartError -like '*TimeoutSeconds must be*' -and (Get-LimitPingCount 33) -eq 0) "batch: a bad TimeoutSeconds key is that command's StartError, and it doesn't run"
Reset-Harness

# Inside a worker, where the helpers are plain copies and a plain callback sees
# the kit's frames: it must read the worker's own $TimeoutSeconds.
$limitWorker = [System.Collections.Generic.List[object]]::new()
$limitOut = Invoke-PkRunspaceBatch -MaxConcurrent 1 -JobParams (New-JobList -Jobs @(@{ PingExe = $pingExe })) -ResultHandler { param($r) $limitWorker.Add($r) }.GetNewClosure() -WorkerScript {
    param([string]$PingExe)
    $TimeoutSeconds = 99
    $seen = @{ Value = $null }
    $feed = @{ Given = $false }
    $flags = [System.Collections.Generic.List[object]]::new()
    $null = Invoke-PkProcessDispatch -MaxConcurrent 1 -TimeoutSeconds 1 `
        -GroupProvider { if ($feed.Given) { return $null }; $feed.Given = $true; return 'g' }.GetNewClosure() `
        -JobBuilder { param($g) return @(@{ FilePath = $PingExe; Arguments = '-n 30 127.0.0.1' }) }.GetNewClosure() `
        -JobPollCompleted { param($job) $seen.Value = $TimeoutSeconds; $job['Proc'].HasExited } `
        -JobFinalize { param($job, $q) $null = Complete-PkProcess -Job $job; $flags.Add($job['TimedOut']) }.GetNewClosure()
    return @{ Flags = ($flags -join ','); Seen = $seen.Value }
}
Test-Assert ($limitOut.CrashedCount -eq 0 -and $limitWorker.Count -eq 1 -and $limitWorker[0]['Flags'] -eq 'True') "a time limit works inside a worker"
Test-Assert ($limitWorker.Count -eq 1 -and $limitWorker[0]['Seen'] -eq 99) "and a plain callback there reads the worker's `$TimeoutSeconds, not the dispatcher's"
Reset-Harness
Write-Host ""
}

# ==============================================================================
if (Test-HarnessSection 'AD' "repeated start failures are reported once, with a count") {

$missing = 'pk-no-such-program.exe'
$missingCommands = @(1..5 | ForEach-Object { @{ FilePath = $missing; Arguments = "$_"; Tag = $_ } })

Reset-Harness
$completedCount = @{ N = 0 }
$collapsed = Invoke-PkProcessBatch -Commands $missingCommands -MaxConcurrent 2 -OnComplete { param($c, $r) $completedCount.N++ }.GetNewClosure()
Test-Assert (@($collapsed.Results | Where-Object { $_.StartError -like "*could not start '$missing'*" }).Count -eq 5) "every command that can't start still gets its own StartError"
Test-Assert ($completedCount.N -eq 0) "-OnComplete still skips commands that couldn't start"
Test-Assert ((Get-StartMessageCount "*$missing*") -eq 2) ("five failures of one program give two messages, the first and a summary (" + (Get-StartMessageCount "*$missing*") + ")")
Test-Assert ((Get-StartMessageCount "*4 more commands couldn't start '$missing'*") -eq 1) "the summary counts the ones it left out"
Test-Assert ((Get-StartMessageCount "*JobStarter*") -eq 0 -and (Get-StartMessageCount "*ProcessDispatch*") -eq 0) "batch messages don't name dispatcher internals"
Test-Assert (@($script:messages | Where-Object { $_.Message -like "*more command*" -and $_.Message -like "*could not start*" }).Count -eq 0) "the summary gives Windows' reason, without the per-command text"

Reset-Harness
$null = Invoke-PkProcessBatch -Commands @(@{ FilePath = $missing }) -MaxConcurrent 2
Test-Assert ((Get-StartMessageCount "*$missing*") -eq 1 -and (Get-StartMessageCount "*more command*") -eq 0) "one failure gets no summary"

Reset-Harness
$null = Invoke-PkProcessBatch -Commands @(@{ FilePath = $missing }, @{ FilePath = $missing }) -MaxConcurrent 2
Test-Assert ((Get-StartMessageCount "*1 more command couldn't start '$missing'*") -eq 1) "the summary reads right for one more"

Reset-Harness
$null = Invoke-PkProcessBatch -MaxConcurrent 2 -Commands @(
    @{ FilePath = 'pk-missing-a.exe' }, @{ FilePath = 'pk-missing-b.exe' }, @{ FilePath = 'pk-missing-a.exe' },
    @{ FilePath = 'pk-missing-b.exe' }, @{ FilePath = 'pk-missing-a.exe' }, @{ FilePath = 'pk-missing-b.exe' })
Test-Assert ((Get-StartMessageCount "*pk-missing-a.exe*") -eq 2 -and (Get-StartMessageCount "*pk-missing-b.exe*") -eq 2) "different programs are reported separately"

Reset-Harness
$null = Invoke-PkProcessBatch -Commands @(@{ FilePath = 'PK-MISSING-C.exe' }, @{ FilePath = 'pk-missing-c.EXE' }) -MaxConcurrent 2
Test-Assert ((Get-StartMessageCount "*1 more command couldn't start*") -eq 1) "a program's name is matched as Windows matches it, ignoring case"

# On 7 the text of this failure names the working directory, so it differs
# between these: repeats have to be matched on Windows' error code.
Reset-Harness
$null = Invoke-PkProcessBatch -MaxConcurrent 2 -Commands @(
    @{ FilePath = $missing; WorkingDirectory = $env:TEMP }, @{ FilePath = $missing; WorkingDirectory = $env:windir }, @{ FilePath = $missing; WorkingDirectory = $PSHOME })
Test-Assert ((Get-StartMessageCount "*$missing*") -eq 2) ("the same failure from different folders counts as a repeat (" + (Get-StartMessageCount "*$missing*") + ")")

# A different reason for the same program isn't a repeat.
Reset-Harness
$null = Invoke-PkProcessBatch -MaxConcurrent 2 -Commands @(
    @{ FilePath = $cmdExe; Arguments = '/c exit 0'; WorkingDirectory = (Join-Path $env:TEMP 'pk-no-such-folder') },
    @{ FilePath = $cmdExe; Arguments = ('/c rem ' + ('x' * 33000)) })
Test-Assert ((Get-StartMessageCount "*couldn't start*") -eq 2 -and (Get-StartMessageCount "*more command*") -eq 0) "different reasons for one program are reported separately"

Reset-Harness
$mixed = Invoke-PkProcessBatch -MaxConcurrent 2 -Commands @(
    @{ Name = 'bad'; FilePath = $cmdExe; Arguments = '/c exit 0'; WorkingDirectory = (Join-Path $env:TEMP 'pk-no-such-folder') },
    @{ Name = 'good1'; FilePath = $cmdExe; Arguments = '/c exit 0' }, @{ Name = 'good2'; FilePath = $cmdExe; Arguments = '/c exit 0' })
$mixedOk = @($mixed.Results | Where-Object { $_.ExitCode -eq 0 -and $_.Command['Name'] -like 'good*' }).Count
Test-Assert ($mixedOk -eq 2 -and @($mixed.Results | Where-Object { $_.Command['Name'] -eq 'bad' -and $_.StartError }).Count -eq 1) "a command that can't start doesn't stop the good ones"

Reset-Harness
$badKeys = Invoke-PkProcessBatch -MaxConcurrent 2 -Commands @(
    @{ FilePath = $cmdExe; Arguments = '/c exit 0'; TimeoutSeconds = 'soon' }, @{ FilePath = $cmdExe; Arguments = '/c exit 0'; TimeoutSeconds = 'soon' }, @{ FilePath = $cmdExe; Arguments = '/c exit 0'; TimeoutSeconds = 'soon' })
Test-Assert ($badKeys.Results.Count -eq 3 -and (Get-StartMessageCount "*TimeoutSeconds must be*") -eq 2 -and (Get-StartMessageCount "*2 more commands*") -eq 1) "repeats of a bad TimeoutSeconds key are collapsed too"

# The summary isn't lost when a callback stops the batch.
Reset-Harness
$thrown = $null
try {
    $null = Invoke-PkProcessBatch -MaxConcurrent 3 -OnComplete { throw 'pk-callback-stop' } -Commands @(
        @{ FilePath = $missing }, @{ FilePath = $missing }, @{ FilePath = $cmdExe; Arguments = '/c exit 0' })
} catch { $thrown = [string]$_ }
Test-Assert ((Get-StartMessageCount "*1 more command couldn't start '$missing'*") -eq 1) ("the summary still prints when -OnComplete throws (threw: " + $thrown + ")")

# Or when an abort ends the batch early.
Reset-Harness
$abortedBatch = Invoke-PkProcessBatch -MaxConcurrent 3 -AbortTimeoutSeconds 1 -OnComplete { Request-PkAbort } -Commands @(
    @{ FilePath = $missing }, @{ FilePath = $missing }, @{ FilePath = $cmdExe; Arguments = '/c exit 0' }, @{ FilePath = $pingExe; Arguments = '-n 30 127.0.0.1' })
Test-Assert ($abortedBatch.Aborted -and (Get-StartMessageCount "*1 more command couldn't start '$missing'*") -eq 1) ("the summary still prints after an abort (aborted: " + $abortedBatch.Aborted + ")")

# The dispatcher's custom starters can throw anything, so it reports each one.
Reset-Harness
$dispatchMissing = Invoke-LimitGroup -Jobs @(
    @{ Name = 'a'; FilePath = $missing }, @{ Name = 'b'; FilePath = $missing }, @{ Name = 'c'; FilePath = $missing })
Test-Assert ($dispatchMissing.Result.JobStarterFailedCount -eq 3 -and (Get-StartMessageCount "*JobStarter failed to start a job*$missing*") -eq 3) "the dispatcher still reports every failed start"

# A bad key is refused before the starter runs, so don't blame the starter.
Reset-Harness
$null = Invoke-LimitGroup -Jobs @(@{ Name = 'x'; FilePath = $cmdExe; Arguments = '/c exit 0'; TimeoutSeconds = 'soon' })
Test-Assert ((Get-StartMessageCount "*ProcessDispatch: a job couldn't start:*TimeoutSeconds must be*") -eq 1 -and (Get-StartMessageCount "*JobStarter*") -eq 0) "a bad TimeoutSeconds key on a dispatcher job doesn't blame the JobStarter"

Reset-Harness
$collapseWorker = [System.Collections.Generic.List[object]]::new()
$collapseOut = Invoke-PkRunspaceBatch -MaxConcurrent 1 -JobParams (New-JobList -Jobs @(@{ Missing = $missing })) -ResultHandler { param($r) $collapseWorker.Add($r) }.GetNewClosure() -WorkerScript {
    param([string]$Missing)
    $batch = Invoke-PkProcessBatch -Commands @(@{ FilePath = $Missing }, @{ FilePath = $Missing }, @{ FilePath = $Missing }) -MaxConcurrent 2
    return @{ Failed = @($batch.Results | Where-Object { $_.StartError }).Count }
}
Test-Assert ($collapseOut.CrashedCount -eq 0 -and $collapseWorker.Count -eq 1 -and $collapseWorker[0]['Failed'] -eq 3) "start failures are handled inside a worker too"
Test-Assert ((Get-StartMessageCount "*$missing*") -eq 2) ("and collapsed there (" + (Get-StartMessageCount "*$missing*") + " messages)")
Reset-Harness
Write-Host ""
}

# ==============================================================================
if (Test-HarnessSection 'AE' "a list in Arguments is quoted, one argument per element") {

$argvExe = Join-Path $env:TEMP ("pk-argv-" + [guid]::NewGuid().ToString("N") + ".exe")
$argvSrc = [System.IO.Path]::ChangeExtension($argvExe, '.cs')
[System.IO.File]::WriteAllText($argvSrc, 'public static class PkArgv { public static void Main(string[] args) { foreach (string a in args) { System.Console.WriteLine("[" + a + "]"); } } }')
$csc = $null
try { $csc = Invoke-PkProcessWithTimeout -FilePath $cscExe -Arguments (ConvertTo-PkArgumentString @('/nologo', ('/out:' + $argvExe), $argvSrc)) } catch { Write-Host "  csc.exe failed to run: $_" }
[System.IO.File]::Delete($argvSrc)
$compiled = ($null -ne $csc -and $csc.ExitCode -eq 0 -and [System.IO.File]::Exists($argvExe))
Test-Assert $compiled "the argument-printing test program compiles"
if ($compiled) {
    function Get-ArgvText { param($Stdout) return (@(([string]$Stdout).Split([string[]]@("`r`n"), [System.StringSplitOptions]::RemoveEmptyEntries)) -join '') }
    function Get-BatchArgvText {
        param($ArgumentValue)
        $batch = Invoke-PkProcessBatch -Commands @(@{ FilePath = $argvExe; Arguments = $ArgumentValue }) -MaxConcurrent 1
        return (Get-ArgvText $batch.Results[0].Stdout)
    }
    $spaced = @('C:\My Files\a.png', 'out.jxl')
    $spacedText = '[C:\My Files\a.png][out.jxl]'

    # All four entry points.
    $text = Get-BatchArgvText $spaced
    Test-Assert ($text -eq $spacedText) ("batch: an array is one argument per element (" + $text + ")")
    $feedArgs = @{ Given = $false }
    $gotArgs = @{ Text = $null }
    $null = Invoke-PkProcessDispatch -MaxConcurrent 1 `
        -GroupProvider { if ($feedArgs.Given) { return $null }; $feedArgs.Given = $true; return 'g' }.GetNewClosure() `
        -JobBuilder { param($g) return @(@{ FilePath = $argvExe; Arguments = $spaced }) }.GetNewClosure() `
        -JobFinalize { param($job, $q) $gotArgs.Text = (Complete-PkProcess -Job $job).Stdout }.GetNewClosure()
    $text = Get-ArgvText $gotArgs.Text
    Test-Assert ($text -eq $spacedText) ("dispatcher: an array is one argument per element (" + $text + ")")
    $text = $null
    try { $text = Get-ArgvText (Invoke-PkProcessWithTimeout -FilePath $argvExe -Arguments $spaced).Stdout } catch { $text = "threw: $_" }
    Test-Assert ($text -eq $spacedText) ("Invoke-PkProcessWithTimeout takes an array (" + $text + ")")
    $text = $null
    try {
        $started = Start-PkProcess -FilePath $argvExe -Arguments $spaced
        $null = Wait-PkProcess -Process $started['Proc'] -TimeoutMs 10000
        $text = Get-ArgvText (Complete-PkProcess -Job $started).Stdout
    } catch { $text = "threw: $_" }
    Test-Assert ($text -eq $spacedText) ("Start-PkProcess takes an array (" + $text + ")")

    # The kinds of list.
    $list = [System.Collections.Generic.List[string]]::new(); $list.Add('C:\My Files\a.png'); $list.Add('out.jxl')
    $started = Start-PkProcess -FilePath $argvExe -Arguments $list
    $null = Wait-PkProcess -Process $started['Proc'] -TimeoutMs 10000
    $text = Get-ArgvText (Complete-PkProcess -Job $started).Stdout
    Test-Assert ($text -eq $spacedText) ("a List[string] is quoted too (" + $text + ")")
    $arrayList = [System.Collections.ArrayList]::new(); $null = $arrayList.Add('two words')
    Test-Assert ((Get-BatchArgvText $arrayList) -eq '[two words]') "so is an ArrayList, even of one element"
    Test-Assert ((Get-BatchArgvText ([string[]]@('two words', 'x'))) -eq '[two words][x]') "and a [string[]]"
    Test-Assert ((Get-BatchArgvText @('two words')) -eq '[two words]') "a single-element array stays one argument"
    Test-Assert ((Get-BatchArgvText @(1, 2.5, 'x')) -eq '[1][2.5][x]') "numbers in a list become arguments"
    Test-Assert ((Get-BatchArgvText @()) -eq '') "an empty list is no arguments"
    Test-Assert ((Get-BatchArgvText $null) -eq '') "`$null is no arguments"
    Test-Assert ((Get-BatchArgvText 7) -eq '[7]') "a single number is one argument"

    # $null elements are dropped, the same from every route; '' is an argument.
    Test-Assert ((Get-BatchArgvText @('a', $null, 'b')) -eq '[a][b]') "a `$null element is dropped"
    Test-Assert ((Get-BatchArgvText @('a', '', 'b')) -eq '[a][][b]') "an empty string stays an argument"
    Test-Assert ((ConvertTo-PkArgumentString @('a', $null, 'b')) -eq 'a b') "ConvertTo-PkArgumentString drops a `$null element too"
    $withNull = @('a', $null, 'b')
    Test-Assert ((ConvertTo-PkArgumentString $withNull) -eq 'a b') "and from a variable, where binding used to turn it into `"`""
    Test-Assert ((ConvertTo-PkArgumentString $null) -eq '') "and takes `$null itself"
    Test-Assert ((ConvertTo-PkArgumentString 'two words') -eq '"two words"' -and (ConvertTo-PkArgumentString @(1, 'x y')) -eq '1 "x y"') "it still takes one string, and non-strings"

    # cmd.exe's special characters. A .bat/.cmd program runs through cmd.exe,
    # which acts on & | < > ^ outside quotes and splits batch arguments at , ;
    # so an element holding one is quoted even without a space.
    $special = @('a&b', 'a|b', 'a<b', 'a>b', 'a^b', '(x)', 'a,b', 'a;b')
    Test-Assert ((ConvertTo-PkArgumentString $special) -eq '"a&b" "a|b" "a<b" "a>b" "a^b" "(x)" "a,b" "a;b"') "an element with a cmd.exe special character is quoted"
    Test-Assert ((Get-BatchArgvText $special) -eq '[a&b][a|b][a<b][a>b][a^b][(x)][a,b][a;b]') "and an ordinary program still gets it exactly"
    Test-Assert ((ConvertTo-PkArgumentString @('a=b', '100%', 'a!b')) -eq 'a=b 100% a!b') "= % and ! are left alone"
    $batFile = Join-Path $env:TEMP ("pk-args-" + [guid]::NewGuid().ToString("N") + ".cmd")
    # set "NAME=value" keeps & | ^ literal, so this prints what cmd handed over.
    [System.IO.File]::WriteAllText($batFile, "@echo off`r`nset `"PKARG1=%~1`"`r`nset `"PKARG2=%~2`"`r`nset PKARG`r`n")
    foreach ($value in @('a&ver', 'a|b', 'a^b', 'a,b', 'a;b', '(x)')) {
        $batText = $null
        try { $batText = (Invoke-PkProcessWithTimeout -FilePath $batFile -Arguments @($value) -TimeoutMs 10000).Stdout.Trim() } catch { $batText = [string]$_ }
        Test-Assert ($batText -ceq ('PKARG1=' + $value)) ("a .cmd program gets '" + $value + "' as one argument, and nothing else runs (" + $batText + ")")
    }
    try { [System.IO.File]::Delete($batFile) } catch { }  # temp file only; best effort

    # A quote in a list element for a .bat or .cmd is written "", since with \"
    # an element like a" & <command> & " would run <command>. The batch file
    # does nothing, so only cmd.exe reading the line could create the marker.
    $injDir = Join-Path $env:TEMP ("pk-inj-" + [guid]::NewGuid().ToString("N"))
    $null = New-Item -ItemType Directory -Path $injDir
    $injMarker = Join-Path $injDir 'pk-marker.txt'
    $injBat = Join-Path $injDir 'noop.cmd'
    [System.IO.File]::WriteAllText($injBat, "@rem does nothing`r`n")
    $injPayloads = @('a" & echo x>pk-marker.txt & "', 'a"&echo x>pk-marker.txt&"', '"&echo x>pk-marker.txt', 'a\" & echo x>pk-marker.txt & \"', 'a\\" & echo x>pk-marker.txt & "', 'a"^&echo x>pk-marker.txt', 'a"""&echo x>pk-marker.txt&"""')
    $injHits = 0
    foreach ($payload in $injPayloads) {
        try { $null = Invoke-PkProcessWithTimeout -FilePath $injBat -Arguments @($payload) -WorkingDirectory $injDir -TimeoutMs 10000 } catch { Write-Host "  injection probe threw: $_" }
        if ([System.IO.File]::Exists($injMarker)) { $injHits++; [System.IO.File]::Delete($injMarker) }
    }
    Test-Assert ($injHits -eq 0) ("a quote in a list element can't make a .cmd program run another command (" + $injHits + " of " + $injPayloads.Count + " did)")
    $injUpper = Join-Path $injDir 'NOOP.BAT'
    [System.IO.File]::WriteAllText($injUpper, "@rem does nothing`r`n")
    $null = Invoke-PkProcessBatch -MaxConcurrent 1 -Commands @(@{ FilePath = $injUpper; WorkingDirectory = $injDir; Arguments = @($injPayloads[0]) })
    Test-Assert (-not [System.IO.File]::Exists($injMarker)) "the same through the batch, for a .BAT in capitals"
    # Windows drops trailing dots and spaces from a file name, so 'noop.cmd.'
    # still goes through cmd.exe.
    try { $null = Invoke-PkProcessWithTimeout -FilePath ($injBat + '.') -Arguments @($injPayloads[0]) -WorkingDirectory $injDir -TimeoutMs 10000 } catch { Write-Host "  injection probe threw: $_" }
    Test-Assert (-not [System.IO.File]::Exists($injMarker)) "and for a .cmd path written with a trailing dot"

    # And a batch file that passes %* on to a program still gets every
    # argument to it exactly: the C runtime reads "" inside quotes as one quote.
    $fwdBat = Join-Path $injDir 'fwd.cmd'
    [System.IO.File]::WriteAllText($fwdBat, ('@"' + $argvExe + '" %*' + "`r`n"))
    $fwdArgs = @('say "hi"', 'a\"b', 'C:\dir with space\', 'a" & echo x & "', '""', '"', 'a\\"b', 'a&b', 'plain')
    $text = $null
    try { $text = Get-ArgvText (Invoke-PkProcessWithTimeout -FilePath $fwdBat -Arguments $fwdArgs -TimeoutMs 10000).Stdout } catch { $text = "threw: $_" }
    $fwdExpected = (@($fwdArgs | ForEach-Object { '[' + $_ + ']' }) -join '')
    Test-Assert ($text -ceq $fwdExpected) ("a .cmd that passes %* on gets the list through exactly (" + $text + ")")

    # cmd.exe given a list gets the same quoting: the program after /c gets the
    # list exactly, and no element runs another command, under any spelling of
    # cmd.exe's name.
    $text = $null
    try { $text = Get-ArgvText (Invoke-PkProcessWithTimeout -FilePath $cmdExe -Arguments (@('/d', '/c', $argvExe) + $fwdArgs) -TimeoutMs 10000).Stdout } catch { $text = "threw: $_" }
    Test-Assert ($text -ceq $fwdExpected) ("cmd.exe /c given a list passes it on to the program exactly (" + $text + ")")
    $cmdHits = 0
    $cmdThrew = 0
    $cmdNames = @($cmdExe, 'cmd', 'CMD.EXE', ($cmdExe.ToUpperInvariant() + '.'))
    foreach ($cmdName in $cmdNames) {
        foreach ($payload in $injPayloads) {
            try { $null = Invoke-PkProcessWithTimeout -FilePath $cmdName -Arguments @('/d', '/c', 'echo', $payload) -WorkingDirectory $injDir -TimeoutMs 10000 } catch { $cmdThrew++; Write-Host "  injection probe threw: $_" }
            if ([System.IO.File]::Exists($injMarker)) { $cmdHits++; [System.IO.File]::Delete($injMarker) }
        }
    }
    Test-Assert ($cmdHits -eq 0 -and $cmdThrew -eq 0) ("a quote in a list element can't make cmd.exe /c run another command (" + $cmdHits + " of " + ($cmdNames.Count * $injPayloads.Count) + " did, " + $cmdThrew + " failed to run)")
    $cmdBatch = Invoke-PkProcessBatch -MaxConcurrent 1 -Commands @(@{ FilePath = 'cmd.exe'; WorkingDirectory = $injDir; Arguments = @('/d', '/c', 'echo', $injPayloads[0]) })
    Test-Assert (-not [System.IO.File]::Exists($injMarker) -and $cmdBatch.Results[0].ExitCode -eq 0) "the same for cmd.exe through the batch"
    # A drive-relative path (C:cmd.exe, from System32 as that drive's current
    # folder) still names cmd.exe, so it gets the same quoting.
    $sys32 = Join-Path $env:SystemRoot 'System32'
    $cmdDrive = $sys32.Substring(0, 2)
    $relHits = 0
    $relThrew = 0
    $relRan = 0
    Push-Location -LiteralPath $sys32
    try {
        foreach ($cmdName in @(($cmdDrive + 'cmd.exe'), ($cmdDrive + 'cmd'), ($cmdDrive + 'CMD.EXE.'))) {
            try {
                $relResult = Invoke-PkProcessWithTimeout -FilePath $cmdName -Arguments @('/d', '/c', 'echo', $injPayloads[0]) -WorkingDirectory $injDir -TimeoutMs 10000
                if ($relResult.ExitCode -eq 0) { $relRan++ }
            } catch { $relThrew++; Write-Host "  injection probe threw: $_" }
            if ([System.IO.File]::Exists($injMarker)) { $relHits++; [System.IO.File]::Delete($injMarker) }
        }
    } finally { Pop-Location }
    Test-Assert ($relHits -eq 0 -and $relThrew -eq 0 -and $relRan -eq 3) ("nor under a drive-relative path to cmd.exe (" + $relHits + " of 3 did, " + $relThrew + " failed to run, " + $relRan + " ran)")

    # A line break would end cmd.exe's command line and drop the rest, so it's
    # refused for a batch file, and still fine for any other program.
    $nlError = ''
    try { $null = Invoke-PkProcessWithTimeout -FilePath $fwdBat -Arguments @('a', ("b" + "`n" + "c")) -TimeoutMs 10000 } catch { $nlError = [string]$_ }
    $nlBatch = (Invoke-PkProcessBatch -MaxConcurrent 1 -Commands @(@{ FilePath = $fwdBat; Arguments = @(("b" + "`r" + "c")) })).Results[0]
    Test-Assert ($nlError -like '*element 2*line break*' -and [string]$nlBatch.StartError -like '*line break*') ("a line break in a list element for a .cmd is refused with a clear error (" + $nlError + ")")
    Test-Assert ((Get-BatchArgvText @(("b" + "`n" + "c"))) -eq ("[b" + "`n" + "c]")) "and still reaches an ordinary program"

    # A NUL would end the command line there and drop the rest, later
    # arguments included, for any program: refused before starting, in a list
    # or a string, on each way in.
    $nul = [string][char]0
    $nulList = ''
    try { $null = Invoke-PkProcessWithTimeout -FilePath $argvExe -Arguments @('a', ('before' + $nul + 'after'), 'next') -TimeoutMs 10000 } catch { $nulList = [string]$_ }
    $nulString = ''
    try { $null = Invoke-PkProcessWithTimeout -FilePath $argvExe -Arguments ('before' + $nul + 'after next') -TimeoutMs 10000 } catch { $nulString = [string]$_ }
    $nulBatch = (Invoke-PkProcessBatch -MaxConcurrent 1 -Commands @(@{ FilePath = $argvExe; Arguments = @(('before' + $nul + 'after'), 'next') }, @{ FilePath = $argvExe; Arguments = ('before' + $nul + 'after') })).Results
    $nulStart = ''
    try { $null = Start-PkProcess -FilePath $argvExe -Arguments ('x' + $nul) } catch { $nulStart = [string]$_ }
    $nulJoin = ''
    try { $null = ConvertTo-PkArgumentString @(('x' + $nul)) } catch { $nulJoin = [string]$_ }
    Test-Assert ($nulList -like '*element 2*NUL*' -and $nulString -like '*NUL*' -and $nulStart -like '*NUL*') ("a NUL in an argument is refused before the program starts, in a list or a string (list: " + $nulList + "; string: " + $nulString + "; Start-PkProcess: " + $nulStart + ")")
    Test-Assert ([string]$nulBatch[0].StartError -like '*NUL*' -and [string]$nulBatch[1].StartError -like '*NUL*') ("and is the command's StartError in a batch (" + $nulBatch[0].StartError + " | " + $nulBatch[1].StartError + ")")
    Test-Assert ($nulJoin -like '*element 1*NUL*') ("and ConvertTo-PkArgumentString refuses it too (" + $nulJoin + ")")
    try { [System.IO.Directory]::Delete($injDir, $true) } catch { }  # temp folder only; best effort

    # A string is still exactly as written.
    Test-Assert ((Get-BatchArgvText '"C:\My Files\a.png" out.jxl') -eq $spacedText) "a string is still passed exactly as written"
    # List elements are values, not pieces of a command line.
    Test-Assert ((Get-BatchArgvText @('"two words"', 'x')) -eq '["two words"][x]') "quotes already in a list element reach the program as quotes"

    # The join doesn't follow $OFS.
    $OFS = ','
    try { $text = Get-BatchArgvText $spaced } finally { Remove-Variable -Name OFS }
    Test-Assert ($text -eq $spacedText) ("`$OFS doesn't change a list (" + $text + ")")

    # A hashtable is enumerable, but it isn't a list of arguments.
    Reset-Harness
    $hashBatch = Invoke-PkProcessBatch -Commands @(@{ FilePath = $argvExe; Arguments = @{ a = 1 } }) -MaxConcurrent 1
    Test-Assert ($hashBatch.Results[0].StartError -like '*Arguments must be*' -and $null -eq $hashBatch.Results[0].ExitCode) "a hashtable in Arguments is that command's StartError"
    $thrown = $null
    try { $null = Invoke-PkProcessWithTimeout -FilePath $argvExe -Arguments @{ a = 1 } } catch { $thrown = [string]$_ }
    Test-Assert ($thrown -like '*Arguments must be*') "and a clear error from the direct functions"

    # A list inside the list is an error, not one argument.
    Reset-Harness
    $nestedBatch = Invoke-PkProcessBatch -Commands @(@{ FilePath = $argvExe; Arguments = @('a', @('b', 'c')) }) -MaxConcurrent 1
    Test-Assert ($nestedBatch.Results[0].StartError -like '*element 2 is itself a list*' -and $null -eq $nestedBatch.Results[0].ExitCode) ("a list inside an Arguments list is that command's StartError (" + $nestedBatch.Results[0].StartError + ")")
    $thrown = $null
    try { $null = ConvertTo-PkArgumentString @('a', @{ b = 1 }) } catch { $thrown = [string]$_ }
    Test-Assert ($thrown -like '*element 2 is itself a list*') "and ConvertTo-PkArgumentString refuses one too, a hashtable included"

    # File and folder objects are their full path. On 5.1 a FileInfo from
    # Get-ChildItem casts to its bare name.
    $fsDir = Join-Path $env:TEMP ("pk fs " + [guid]::NewGuid().ToString("N"))
    $null = New-Item -ItemType Directory -Force -Path $fsDir
    [System.IO.File]::WriteAllText((Join-Path $fsDir 'a b.txt'), 'x')
    $fsFile = Get-ChildItem -LiteralPath $fsDir -File
    $fsFolder = Get-Item -LiteralPath $fsDir
    $fsText = '[' + $fsFile.FullName + '][' + $fsFolder.FullName + ']'
    Test-Assert ((Get-BatchArgvText @($fsFile, $fsFolder)) -eq $fsText) ("Get-ChildItem and Get-Item objects in a list are their full paths (" + (Get-BatchArgvText @($fsFile, $fsFolder)) + ")")
    Test-Assert ((Get-BatchArgvText $fsFile) -eq ('[' + $fsFile.FullName + ']')) "and so is one on its own, quoted"
    Test-Assert ((ConvertTo-PkArgumentString @($fsFile)) -eq ('"' + $fsFile.FullName + '"')) "ConvertTo-PkArgumentString too"
    Remove-Item -LiteralPath $fsDir -Recurse -Force

    # Inside a worker, where the kit's functions are plain copies.
    Reset-Harness
    $argWorker = [System.Collections.Generic.List[object]]::new()
    $argOut = Invoke-PkRunspaceBatch -MaxConcurrent 1 -JobParams (New-JobList -Jobs @(@{ Exe = $argvExe })) -ResultHandler { param($r) $argWorker.Add($r) }.GetNewClosure() -WorkerScript {
        param([string]$Exe)
        $batch = Invoke-PkProcessBatch -Commands @(@{ FilePath = $Exe; Arguments = @('two words', 'x') }) -MaxConcurrent 1
        return @{ Stdout = $batch.Results[0].Stdout; StartError = $batch.Results[0].StartError }
    }
    Test-Assert ($argOut.CrashedCount -eq 0 -and $argWorker.Count -eq 1 -and (Get-ArgvText $argWorker[0]['Stdout']) -eq '[two words][x]') "a list works inside a worker"
    try { [System.IO.File]::Delete($argvExe) } catch { }  # temp file only; best effort
}
Reset-Harness
Write-Host ""
}

# ==============================================================================
if (Test-HarnessSection 'AF' "parameter handling: advanced functions, aliases, the safety switch") {

# Every public function is advanced, so a wrong or extra argument is an error
# rather than silently ignored.
$simpleFunctions = @($publicFunctions | Where-Object { -not (Get-Command $_).CmdletBinding })
Test-Assert ($simpleFunctions.Count -eq 0) ("every public function rejects unknown arguments (not: " + ($simpleFunctions -join ', ') + ")")
$threw = $null
try { $null = Initialize-ParallelKit -MaxConcurrent 4 } catch { $threw = [string]$_ }
Test-Assert ($threw -like '*MaxConcurrent*') "Initialize-ParallelKit -MaxConcurrent (an engine's parameter) is an error, not ignored"
$threw = $null
try { $null = Test-PkAbortSignal 'extra' } catch { $threw = [string]$_ }
Test-Assert ($null -ne $threw) "Test-PkAbortSignal refuses an argument it doesn't take"
$threw = $null
try { Reset-PkAbortState -WhatIf } catch { $threw = [string]$_ }
Test-Assert ($null -ne $threw) "Reset-PkAbortState -WhatIf is an error, not a reset"
# Still called the usual ways.
Set-PkMessageHandler { param($Message, $Level) $messageSink.Add(@{ Message = $Message; Level = $Level }) }.GetNewClosure()
Write-PkMessage 'pk-positional-handler'
Test-Assert ((Get-StartMessageCount '*pk-positional-handler*') -eq 1) "Set-PkMessageHandler still takes the handler by position"

$threw = $null
try { $null = Invoke-PkProcessBatch -Commands @(@{ FilePath = $cmdExe; Arguments = '/c exit 0' }) -MaxConcurrent 0 } catch { $threw = [string]$_ }
Test-Assert ($threw -like 'Invoke-PkProcessBatch:*') ("the batch's own -MaxConcurrent error names the batch (" + $threw + ")")

# The concurrency and abort-wait names are the same on every engine, and each
# has only the one name.
Reset-Harness
$oldNames = foreach ($engine in 'Invoke-PkProcessBatch', 'Invoke-PkProcessDispatch', 'Invoke-PkRunspaceBatch') {
    $engineParams = (Get-Command $engine).Parameters
    foreach ($name in 'MaxConcurrent', 'AbortTimeoutSeconds') {
        if (-not $engineParams.ContainsKey($name)) { $engine + ' has no -' + $name }
        elseif ($engineParams[$name].Aliases.Count -gt 0) { $engine + ' -' + $name + ' has aliases' }
    }
}
Test-Assert (@($oldNames).Count -eq 0) ("every engine takes -MaxConcurrent and -AbortTimeoutSeconds, with no aliases (" + ($oldNames -join '; ') + ")")
$threw = $null
try { $null = Invoke-PkRunspaceBatch -MaxParallel 1 -JobParams @(@{ Id = 1 }) -WorkerScript { param($Id) $Id } } catch { $threw = [string]$_ }
Test-Assert ($threw -like "*parameter name 'MaxParallel'*") ("the old name -MaxParallel is an error (" + $threw + ")")
Test-Assert ($null -eq (Get-Command Invoke-PkRunspaceJobs -ErrorAction SilentlyContinue)) "Invoke-PkRunspaceJobs, the old name of Invoke-PkRunspaceBatch, is gone"
$sameNameBatchParams = @{ Commands = @(@{ FilePath = $cmdExe; Arguments = '/c exit 3' }); MaxConcurrent = 2; AbortTimeoutSeconds = 5 }
$sameNameBatch = $null
try { $sameNameBatch = Invoke-PkProcessBatch @sameNameBatchParams } catch { Write-Host "  batch threw: $_" }
Test-Assert ($null -ne $sameNameBatch -and $sameNameBatch.Results[0].ExitCode -eq 3) "the batch takes -MaxConcurrent and -AbortTimeoutSeconds"
$sameNameRunParams = @{ WorkerScript = { param($Id) $Id * 2 }; JobParams = (New-JobList -Jobs @(@{ Id = 21 })); MaxConcurrent = 2; AbortTimeoutSeconds = 5 }
$sameNameRunResults = [System.Collections.Generic.List[object]]::new()
try { $null = Invoke-PkRunspaceBatch @sameNameRunParams -ResultHandler { param($r) $sameNameRunResults.Add($r) }.GetNewClosure() } catch { Write-Host "  runspace batch threw: $_" }
Test-Assert ($sameNameRunResults.Count -eq 1 -and $sameNameRunResults[0] -eq 42) "Invoke-PkRunspaceBatch takes -MaxConcurrent and -AbortTimeoutSeconds"
$sameNameFeed = @{ Given = $false }
$sameNameDispatch = $null
try {
    $sameNameDispatch = Invoke-PkProcessDispatch -MaxConcurrent 1 -AbortTimeoutSeconds 5 `
        -GroupProvider { if ($sameNameFeed.Given) { return $null }; $sameNameFeed.Given = $true; return 'g' }.GetNewClosure() `
        -JobBuilder { param($g) return @(@{ FilePath = $cmdExe; Arguments = '/c exit 0' }) }.GetNewClosure() `
        -JobFinalize { param($job, $q) $null = Complete-PkProcess -Job $job }
} catch { Write-Host "  dispatcher threw: $_" }
Test-Assert ($null -ne $sameNameDispatch -and $sameNameDispatch.GroupResults.Count -eq 1) "the dispatcher takes -MaxConcurrent and -AbortTimeoutSeconds"

# -CheckWorkerSafety: on unless turned off, however it's passed.
$unsafeWorker = { param($Id) $null = [Func[int]]{ 1 } }
$threw = $false
try { $null = Invoke-PkRunspaceBatch -WorkerScript $unsafeWorker -JobParams (New-JobList -Jobs @(@{ Id = 1 })) -MaxConcurrent 1 } catch { $threw = ($_.ToString() -like '*Func*') }
Test-Assert $threw "the worker-safety check is on when -CheckWorkerSafety isn't given"
$safetyOff = @{ CheckWorkerSafety = $false }
$out = $null
try { $out = Invoke-PkRunspaceBatch -WorkerScript $unsafeWorker -JobParams (New-JobList -Jobs @(@{ Id = 1 })) -MaxConcurrent 1 @safetyOff } catch { Write-Host "  splatted opt-out threw: $_" }
Test-Assert ($null -ne $out -and $out.CrashedCount -eq 0) "a splatted CheckWorkerSafety = `$false turns it off"
Reset-Harness
Write-Host ""
}

# ==============================================================================
if (Test-HarnessSection 'AG' "a stopped run leaves no programs running") {

# PowerShell stopping a script skips catch blocks and runs only finally ones.
# Each run is stopped while its programs run; each has its own ping count, to
# find its programs.
function Invoke-StoppedRun {
    # Runs $Script (given the kit's path, then $ArgumentList) in its own
    # [PowerShell], waits for $Expect pings of count $N, stops it, and
    # returns how many were running before and after the stop.
    param([scriptblock]$Script, [object[]]$ArgumentList = @(), [int]$N, [int]$Expect)
    $ps = [PowerShell]::Create()
    $null = $ps.AddScript($Script).AddArgument($kitPath)
    foreach ($a in $ArgumentList) { $null = $ps.AddArgument($a) }
    $null = $ps.BeginInvoke()
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    while ((Get-LimitPingCount $N) -lt $Expect -and $sw.Elapsed.TotalSeconds -lt 15) { Start-Sleep -Milliseconds 200 }
    $before = Get-LimitPingCount $N
    $ps.Stop()
    $sw.Restart()
    while ((Get-LimitPingCount $N) -gt 0 -and $sw.Elapsed.TotalSeconds -lt 3) { Start-Sleep -Milliseconds 200 }
    $after = Get-LimitPingCount $N
    Stop-StrayPings $N
    $ps.Dispose()
    return @{ Before = $before; After = $after }
}

$stopRun = Invoke-StoppedRun -N 41 -Expect 2 -Script {
    param($kit, $ping)
    . $kit
    Invoke-PkProcessBatch -MaxConcurrent 2 -Commands @(@{ FilePath = $ping; Arguments = '-n 41 127.0.0.1' }, @{ FilePath = $ping; Arguments = '-n 41 127.0.0.1' })
} -ArgumentList @($pingExe)
Test-Assert ($stopRun.Before -eq 2 -and $stopRun.After -eq 0) ("stopping a batch kills its running programs (" + $stopRun.Before + " running, " + $stopRun.After + " left)")

$stopBudget = [System.Threading.SemaphoreSlim]::new(2, 2)
$stopRun = Invoke-StoppedRun -N 42 -Expect 2 -Script {
    param($kit, $ping, $budget)
    . $kit
    $feed = @{ Given = $false }
    Invoke-PkProcessDispatch -MaxConcurrent $budget `
        -GroupProvider { if ($feed.Given) { return $null }; $feed.Given = $true; return 'g' }.GetNewClosure() `
        -JobBuilder { param($g) return @(@{ FilePath = $ping; Arguments = '-n 42 127.0.0.1' }, @{ FilePath = $ping; Arguments = '-n 42 127.0.0.1' }) }.GetNewClosure() `
        -JobFinalize { param($job, $q) $null = Complete-PkProcess -Job $job }
} -ArgumentList @($pingExe, $stopBudget)
Test-Assert ($stopRun.Before -eq 2 -and $stopRun.After -eq 0 -and $stopBudget.CurrentCount -eq 2) ("stopping a dispatcher kills its programs and gives back its shared slots (" + $stopRun.After + " left, " + $stopBudget.CurrentCount + " of 2 slots free)")

# Stopped while -JobStarter is still running, after it set .Proc: the job
# isn't in the running list yet.
$stopBudget = [System.Threading.SemaphoreSlim]::new(2, 2)
$stopRun = Invoke-StoppedRun -N 44 -Expect 1 -Script {
    param($kit, $ping, $budget)
    . $kit
    $feed = @{ Given = $false }
    Invoke-PkProcessDispatch -MaxConcurrent $budget `
        -GroupProvider { if ($feed.Given) { return $null }; $feed.Given = $true; return 'g' }.GetNewClosure() `
        -JobBuilder { param($g) return @(@{ FilePath = $ping; Arguments = '-n 44 127.0.0.1' }) }.GetNewClosure() `
        -JobStarter { param($job) $s = Start-PkProcess -FilePath $job['FilePath'] -Arguments $job['Arguments']; $job['Proc'] = $s.Proc; $job['StdoutTask'] = $s.StdoutTask; $job['StderrTask'] = $s.StderrTask; Start-Sleep -Seconds 60; return $job } `
        -JobFinalize { param($job, $q) $null = Complete-PkProcess -Job $job }
} -ArgumentList @($pingExe, $stopBudget)
Test-Assert ($stopRun.Before -eq 1 -and $stopRun.After -eq 0 -and $stopBudget.CurrentCount -eq 2) ("stopping a dispatcher mid-start kills that program too and gives back its slot (" + $stopRun.After + " left, " + $stopBudget.CurrentCount + " of 2 slots free)")

$stopRun = Invoke-StoppedRun -N 43 -Expect 1 -Script {
    param($kit, $ping)
    . $kit
    Invoke-PkProcessWithTimeout -FilePath $ping -Arguments '-n 43 127.0.0.1' -TimeoutMs 120000
} -ArgumentList @($pingExe)
Test-Assert ($stopRun.Before -eq 1 -and $stopRun.After -eq 0) ("stopping Invoke-PkProcessWithTimeout kills its program (" + $stopRun.Before + " running, " + $stopRun.After + " left)")

# The runspace engine force-stops a worker whose dispatcher is still waiting
# out its own abort: the worker's programs must die with it.
Reset-Harness
$stopCts = [System.Threading.CancellationTokenSource]::new()
$stopWatch = [System.Diagnostics.Stopwatch]::StartNew()
$stopPoll = { if ($stopWatch.Elapsed.TotalSeconds -ge 1 -and (Get-LimitPingCount 46) -ge 2) { $stopCts.Cancel() } elseif ($stopWatch.Elapsed.TotalSeconds -ge 15) { $stopCts.Cancel() } }.GetNewClosure()
$stopOut = $null
try {
    $stopOut = Invoke-PkRunspaceBatch -MaxConcurrent 1 -Cts $stopCts -AbortTimeoutSeconds 1 -AbortWaitMessage '' -PollCallback $stopPoll `
        -JobParams (New-JobList -Jobs @(@{ Ping = $pingExe })) `
        -WorkerScript { param($Ping) $null = Invoke-PkProcessBatch -MaxConcurrent 2 -Commands @(@{ FilePath = $Ping; Arguments = '-n 46 127.0.0.1' }, @{ FilePath = $Ping; Arguments = '-n 46 127.0.0.1' }) }
} catch { Write-Host "  force-stopped worker run threw: $_" }
$stopWatch.Restart()
while ((Get-LimitPingCount 46) -gt 0 -and $stopWatch.Elapsed.TotalSeconds -lt 8) { Start-Sleep -Milliseconds 200 }
$stopLeft = Get-LimitPingCount 46
Stop-StrayPings 46
Test-Assert ($null -ne $stopOut -and $stopOut.ForceStoppedCount -eq 1 -and $stopLeft -eq 0) ("a force-stopped worker's programs are killed (" + $stopLeft + " left)")
$stopCts.Dispose()

# Not a stop, but the same leak: a starter that started its program and then
# threw. The failed start is counted and reported; the program must not run on.
Reset-Harness
$stopBudget = [System.Threading.SemaphoreSlim]::new(2, 2)
$stopFeed = @{ Given = $false }
$stopResult = $null
try {
    $stopResult = Invoke-PkProcessDispatch -MaxConcurrent $stopBudget `
        -GroupProvider { if ($stopFeed.Given) { return $null }; $stopFeed.Given = $true; return 'g' }.GetNewClosure() `
        -JobBuilder { param($g) return @(@{ FilePath = $pingExe; Arguments = '-n 48 127.0.0.1' }) }.GetNewClosure() `
        -JobStarter { param($job) $s = Start-PkProcess -FilePath $job['FilePath'] -Arguments $job['Arguments']; $job['Proc'] = $s.Proc; throw "starter failed after starting" } `
        -JobFinalize { param($job, $q) $null = Complete-PkProcess -Job $job }
} catch { Write-Host "  throwing-starter run threw: $_" }
$stopLeft = Get-LimitPingLeft 48
Stop-StrayPings 48
Test-Assert ($null -ne $stopResult -and $stopResult.JobStarterFailedCount -eq 1 -and $stopLeft -eq 0 -and $stopBudget.CurrentCount -eq 2) ("a starter that throws after starting its program doesn't leave it running (" + $stopLeft + " left, " + $stopBudget.CurrentCount + " of 2 slots free)")

# An error out of the loop, after another job in the same pass was finalized
# and disposed: the teardown must still kill the job that's running.
Reset-Harness
$stopJobs = @(@{ Name = 'a'; FilePath = $cmdExe; Arguments = '/c exit 0' }, @{ Name = 'b'; FilePath = $cmdExe; Arguments = '/c exit 0' }, @{ Name = 'c'; FilePath = $pingExe; Arguments = '-n 47 127.0.0.1' })
$stopFeed = @{ Given = $false }
$stopReady = @{ Done = $false }
$stopProblem = $null
try {
    $null = Invoke-PkProcessDispatch -MaxConcurrent 3 `
        -GroupProvider { if ($stopFeed.Given) { return $null }; $stopFeed.Given = $true; return 'g' }.GetNewClosure() `
        -JobBuilder { param($g) return $stopJobs }.GetNewClosure() `
        -JobPollCompleted {
            param($job)
            if ($job['Name'] -eq 'c') { return $false }
            # 'a' and 'b' report done together, so both finish in one pass. The
            # flag stays set: 'a' is disposed once finalized, so it can't be
            # checked again.
            if (-not $stopReady.Done) {
                foreach ($j in $stopJobs[0..1]) { if ($null -eq $j['Proc'] -or -not $j['Proc'].HasExited) { return $false } }
                if ((Get-LimitPingCount 47) -lt 1) { return $false }
                $stopReady.Done = $true
            }
            return $true
        }.GetNewClosure() `
        -JobFinalize { param($job, $q) $null = Complete-PkProcess -Job $job; if ($job['Name'] -eq 'b') { throw "finalize failed" } }
} catch { $stopProblem = [string]$_ }
$stopLeft = Get-LimitPingLeft 47
Stop-StrayPings 47
Test-Assert ($stopProblem -like '*finalize failed*' -and $stopLeft -eq 0) ("an error after a job was finalized in the same pass still kills the running ones (" + $stopLeft + " left, problem: " + $stopProblem + ")")

# A -JobFinalize that disposes the job's process and then throws: the
# teardown's kill list then holds a disposed Process, whose HasExited and Id
# read as $null. It mustn't spoil the kill for the jobs still running.
Reset-Harness
$dispJobs = @(1..3 | ForEach-Object { @{ Name = ('p' + $_); FilePath = $cmdExe; Arguments = ('/c ""' + $pingExe + '" -n 51 127.0.0.1"') } })
$dispJobs += @{ Name = 'a'; FilePath = $cmdExe; Arguments = '/c exit 0' }
$dispFeed = @{ Given = $false }
$dispWaitStart = [System.Diagnostics.Stopwatch]::StartNew()
$dispProblem = $null
try {
    $null = Invoke-PkProcessDispatch -MaxConcurrent 4 `
        -GroupProvider { if ($dispFeed.Given) { return $null }; $dispFeed.Given = $true; return 'g' }.GetNewClosure() `
        -JobBuilder { param($g) return $dispJobs }.GetNewClosure() `
        -JobPollCompleted {
            param($job)
            # 'a' reports done once the three pings run (bounded, so a ping
            # that never starts fails the test instead of hanging it).
            if ($job['Name'] -ne 'a') { return $false }
            return ($job['Proc'].HasExited -and ((Get-LimitPingCount 51) -ge 3 -or $dispWaitStart.Elapsed.TotalSeconds -gt 15))
        }.GetNewClosure() `
        -JobFinalize { param($job, $q) $null = Complete-PkProcess -Job $job -Dispose; throw "finalize failed after dispose" }
} catch { $dispProblem = [string]$_ }
$dispLeft = Get-LimitPingLeft 51
Stop-StrayPings 51
Test-Assert ($dispProblem -like '*finalize failed after dispose*' -and $dispLeft -eq 0) ("a -JobFinalize that disposes its process and throws still has the running jobs killed (" + $dispLeft + " of 3 left, problem: " + $dispProblem + ")")

# The same directly: a disposed process in the list doesn't stop the live
# tree beside it being killed.
$dispGone = Start-PkProcess -FilePath $cmdExe -Arguments '/c exit 0'
$null = Wait-PkProcess -Process $dispGone.Proc -TimeoutMs 5000
$dispGone.Proc.Dispose()
$dispLive = Start-PkProcess -FilePath $cmdExe -Arguments ('/c ""' + $pingExe + '" -n 53 127.0.0.1"')
$dispWait = [System.Diagnostics.Stopwatch]::StartNew()
while ((Get-LimitPingCount 53) -lt 1 -and $dispWait.Elapsed.TotalSeconds -lt 5) { Start-Sleep -Milliseconds 100 }
$dispThrew = $null
$dispKilled = $false
try { $dispKilled = Stop-PkProcessTree -Process @($dispGone.Proc, $dispLive.Proc) } catch { $dispThrew = [string]$_ }
$dispLeft = Get-LimitPingLeft 53
Stop-StrayPings 53
Test-Assert ($null -eq $dispThrew -and $dispKilled -and $dispLeft -eq 0 -and $dispLive.Proc.HasExited) ("Stop-PkProcessTree kills a live tree listed beside a disposed process (" + $dispLeft + " left, returned " + $dispKilled + ", threw: " + $dispThrew + ")")
try { if (-not $dispLive.Proc.HasExited) { $dispLive.Proc.Kill() } } catch { }  # cleanup after a failure; already-exited is fine
$dispLive.Proc.Dispose()

# A -JobFinalize that throws: the job it was finalizing had finished, so the
# teardown must not call -JobAbortCleanup on it (that deletes a killed job's
# partial output), only on the job it kills. Both slots still come back.
Reset-Harness
$fcJobs = @(@{ Name = 'run'; FilePath = $cmdExe; Arguments = ('/c ""' + $pingExe + '" -n 55 127.0.0.1"') }, @{ Name = 'done'; FilePath = $cmdExe; Arguments = '/c exit 0' })
$fcFeed = @{ Given = $false }
$fcCleaned = [System.Collections.Generic.List[string]]::new()
$fcBudget = [System.Threading.SemaphoreSlim]::new(2, 2)
$fcWait = [System.Diagnostics.Stopwatch]::StartNew()
$fcProblem = $null
try {
    $null = Invoke-PkProcessDispatch -MaxConcurrent $fcBudget `
        -GroupProvider { if ($fcFeed.Given) { return $null }; $fcFeed.Given = $true; return 'g' }.GetNewClosure() `
        -JobBuilder { param($g) return $fcJobs }.GetNewClosure() `
        -JobPollCompleted {
            param($job)
            if ($job['Name'] -ne 'done') { return $false }
            return ($job['Proc'].HasExited -and ((Get-LimitPingCount 55) -ge 1 -or $fcWait.Elapsed.TotalSeconds -gt 15))
        }.GetNewClosure() `
        -JobFinalize { param($job, $q) $null = Complete-PkProcess -Job $job; throw "finalize failed" } `
        -JobAbortCleanup { param($job) $fcCleaned.Add($job['Name']) }.GetNewClosure()
} catch { $fcProblem = [string]$_ }
$fcLeft = Get-LimitPingLeft 55
Stop-StrayPings 55
Test-Assert ($fcProblem -like '*finalize failed*' -and ($fcCleaned -join ',') -eq 'run' -and $fcLeft -eq 0 -and $fcBudget.CurrentCount -eq 2) ("a -JobFinalize that throws gets no -JobAbortCleanup for its finished job, only for the killed one (cleaned: " + ($fcCleaned -join ',') + ", " + $fcLeft + " left, " + $fcBudget.CurrentCount + " of 2 slots free)")

# A -JobPollCompleted that leaks a value (ArrayList.Add returns the index)
# before its answer: only the last value counts, so the job isn't finalized
# while its program still runs.
Reset-Harness
$leakSeen = [System.Collections.ArrayList]::new()
$leakFin = @{ Count = 0; Exited = $null }
$leakFeed = @{ Given = $false }
$null = Invoke-PkProcessDispatch -MaxConcurrent 1 `
    -GroupProvider { if ($leakFeed.Given) { return $null }; $leakFeed.Given = $true; return 'g' }.GetNewClosure() `
    -JobBuilder { param($g) return @(@{ FilePath = $pingExe; Arguments = '-n 2 127.0.0.1' }) }.GetNewClosure() `
    -JobPollCompleted { param($job) $leakSeen.Add(1); $job['Proc'].HasExited }.GetNewClosure() `
    -JobFinalize { param($job, $q) $leakFin.Count++; $leakFin.Exited = $job['Proc'].HasExited; $null = Complete-PkProcess -Job $job }.GetNewClosure()
Test-Assert ($leakFin.Count -eq 1 -and $leakFin.Exited -eq $true -and $leakSeen.Count -gt 1) ("a -JobPollCompleted that leaks a value finalizes the job only once it has exited (finalized " + $leakFin.Count + "x, HasExited then: " + $leakFin.Exited + ", polled " + $leakSeen.Count + "x)")
Reset-Harness
Write-Host ""
}

# ==============================================================================
if (Test-HarnessSection 'AH' "'continue' or 'break' in a callback stays in the callback") {

# continue/break in a callback goes to the nearest loop on the stack: one of the
# kit's. Each case runs in its own process, so one that hangs fails after a time
# limit instead of hanging the suite. KEYWORD becomes the keyword; the case sets
# $kwOk and $kwDetail.
function Invoke-HarnessCaseProcess {
    # Runs a program (for the cases, a fresh PowerShell of this version), not
    # through the kit, and waits up to $TimeoutMs. On a timeout it lists its
    # children, dumps it if asked, then kills its tree by PID.
    param([string]$FilePath, [string]$Arguments, [int]$TimeoutMs, [string]$DumpPath = '')
    $psi = [System.Diagnostics.ProcessStartInfo]::new($FilePath, $Arguments)
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $p = [System.Diagnostics.Process]::Start($psi)
    $outTask = $p.StandardOutput.ReadToEndAsync()
    $errTask = $p.StandardError.ReadToEndAsync()
    $r = @{ TimedOut = $false; ExitCode = $null; Stdout = ''; Stderr = ''; Pid = $p.Id; Children = @(); Dump = ''; DumpError = ''; Gone = $true }
    if ($p.WaitForExit($TimeoutMs)) {
        $p.WaitForExit()
        $r.ExitCode = $p.ExitCode
    } else {
        $r.TimedOut = $true
        # The kill runs even if listing the children or the dump throws: the
        # harness stops on errors, and a hung case mustn't outlive it.
        try {
            try {
                $r.Children = @(Get-CimInstance Win32_Process -Filter ("ParentProcessId = " + $p.Id) -OperationTimeoutSec 30 | ForEach-Object { @{ Name = [string]$_.Name; Pid = [int]$_.ProcessId } })
            } catch { $r.Children = @(@{ Name = ("(not listed: " + $_.Exception.Message + ")"); Pid = 0 }) }
            if ($DumpPath) { $r.DumpError = Write-HarnessDump -Process $p -Path $DumpPath; if (-not $r.DumpError) { $r.Dump = $DumpPath } }
        } finally {
            $null = & taskkill.exe /PID $p.Id /T /F 2>&1
            $r.Gone = $p.WaitForExit(10000)
        }
    }
    # The pipes close once the process and anything that inherited them are gone.
    if ($outTask.Wait(5000)) { $r.Stdout = $outTask.Result }
    if ($errTask.Wait(5000)) { $r.Stderr = $errTask.Result }
    $p.Dispose()
    return $r
}
# Where a case that hangs leaves its dump.
$kwDumpDir = $harnessDumpDir
$kwWork = Join-Path $env:TEMP ("pk-harness-ah-" + $PID)
$null = [System.IO.Directory]::CreateDirectory($kwWork)

# Invoke-HarnessCaseProcess's time limit, on a case that never ends by itself: a
# .NET wait with no timeout, with a ping.exe of its own running.
$kwHangScript = Join-Path $kwWork 'hang.ps1'
[System.IO.File]::WriteAllText($kwHangScript, "`$i = [System.Diagnostics.ProcessStartInfo]::new('" + $pingExe + "', '-n 30 127.0.0.1')`r`n`$i.UseShellExecute = `$false; `$i.CreateNoWindow = `$true; `$i.RedirectStandardOutput = `$true`r`n`$c = [System.Diagnostics.Process]::Start(`$i)`r`n'started ' + `$c.Id`r`n`$null = [System.Threading.ManualResetEvent]::new(`$false).WaitOne()`r`n")
$kwSw = [System.Diagnostics.Stopwatch]::StartNew()
$kwHang = Invoke-HarnessCaseProcess -FilePath $selfExe -Arguments ('-NoProfile -ExecutionPolicy Bypass -File "' + $kwHangScript + '"') -TimeoutMs 3000
$kwHangSecs = [math]::Round($kwSw.Elapsed.TotalSeconds, 1)
$kwHangPing = @($kwHang.Children | Where-Object { $_.Name -eq 'PING.EXE' })
$kwHangLeft = @($kwHangPing | Where-Object { $null -ne (Get-Process -Id $_.Pid -ErrorAction SilentlyContinue) })
Test-Assert ($kwHang.TimedOut -and $kwHang.Gone -and $kwSw.Elapsed.TotalSeconds -lt 20 -and $kwHang.Stdout -like 'started *') ("a case that can't be stopped is cut off at its time limit, with its output so far (" + $kwHangSecs + " s, gone: " + $kwHang.Gone + ", output: " + $kwHang.Stdout.Trim() + $(if (-not $kwHang.TimedOut) { "; it ended by itself, exit code 0x" + ([int]$kwHang.ExitCode).ToString('X8') + ", stderr: " + $kwHang.Stderr.Trim() }) + ")")
Test-Assert ($kwHangPing.Count -eq 1 -and $kwHangLeft.Count -eq 0) ("its child processes are listed, and killed with it (ping listed " + $kwHangPing.Count + "x, left running " + $kwHangLeft.Count + ")")
# The dump is taken of ping.exe running past its limit: a full dump of
# PowerShell is hundreds of MB, ping's a few.
$kwDumpFile = Join-Path $kwWork 'check.dmp'
$kwDumped = Invoke-HarnessCaseProcess -FilePath $pingExe -Arguments '-n 30 127.0.0.1' -TimeoutMs 1000 -DumpPath $kwDumpFile
$kwDumpSize = if (Test-Path -LiteralPath $kwDumpFile) { (Get-Item -LiteralPath $kwDumpFile).Length } else { 0 }
Test-Assert ($kwDumped.TimedOut -and $kwDumped.Gone -and $kwDumped.Dump -eq $kwDumpFile -and $kwDumpSize -gt 100KB) ("a program over its time limit is dumped before it's killed (" + [math]::Round($kwDumpSize / 1MB, 1) + " MB, gone: " + $kwDumped.Gone + $(if ($kwDumped.DumpError) { ", " + $kwDumped.DumpError } else { '' }) + ")")
$kwPrelude = @'
$kwMessages = [System.Collections.Generic.List[string]]::new()
Set-PkMessageHandler { param($Message, $Level) $kwMessages.Add($Message) }.GetNewClosure()
$kwCount = @{ N = 0 }
$kwList = [System.Collections.Generic.List[object]]::new()
function Invoke-KwDispatch {
    param([hashtable]$Extra = @{}, [int]$Jobs = 2, [string]$FilePath = 'cmd.exe', [string]$Arguments = '/c exit 0', [int]$MaxConcurrent = 1)
    $feed = @{ Given = $false }
    $done = [System.Collections.Generic.List[object]]::new()
    $p = @{
        MaxConcurrent = $MaxConcurrent
        GroupProvider = { if ($feed.Given) { return $null }; $feed.Given = $true; 'g' }.GetNewClosure()
        JobBuilder    = { param($g) foreach ($i in 1..$Jobs) { @{ FilePath = $FilePath; Arguments = $Arguments } } }.GetNewClosure()
        JobFinalize   = { param($job, $q) $null = Complete-PkProcess -Job $job; $done.Add(1) }.GetNewClosure()
    }
    foreach ($k in $Extra.Keys) { $p[$k] = $Extra[$k] }
    $r = Invoke-PkProcessDispatch @p
    return @{ Result = $r; Done = $done.Count }
}
'@
$kwCases = [ordered]@{
    '-OnComplete (batch)' = @'
$b = Invoke-PkProcessBatch -MaxConcurrent 1 -Commands @(@{ FilePath = 'cmd.exe'; Arguments = '/c exit 0' }, @{ FilePath = 'cmd.exe'; Arguments = '/c exit 0' }, @{ FilePath = 'cmd.exe'; Arguments = '/c exit 0' }) -OnComplete { param($c, $r) $kwCount.N++; KEYWORD }
$kwOk = ($b.Results.Count -eq 3 -and $kwCount.N -eq 3); $kwDetail = "results " + $b.Results.Count + ", calls " + $kwCount.N
'@
    '-JobFinalize' = @'
$d = Invoke-KwDispatch -Extra @{ JobFinalize = { param($job, $q) $null = Complete-PkProcess -Job $job; $kwCount.N++; KEYWORD } }
$kwOk = ($kwCount.N -eq 2 -and $d.Result.GroupResults.Count -eq 1 -and $d.Result.GroupResults[0].Completed); $kwDetail = "finalized " + $kwCount.N
'@
    '-GroupCompleteCallback' = @'
$d = Invoke-KwDispatch -Extra @{ GroupCompleteCallback = { param($g) $kwCount.N++; KEYWORD } }
$kwOk = ($kwCount.N -eq 1 -and $d.Done -eq 2 -and $d.Result.GroupResults.Count -eq 1); $kwDetail = "calls " + $kwCount.N + ", done " + $d.Done
'@
    '-JobStarter' = @'
$d = Invoke-KwDispatch -Extra @{ JobStarter = { param($job) $s = Start-PkProcess -FilePath $job['FilePath'] -Arguments $job['Arguments']; $job['Proc'] = $s.Proc; $job['StdoutTask'] = $s.StdoutTask; $job['StderrTask'] = $s.StderrTask; KEYWORD } }
$kwOk = ($d.Done -eq 2 -and $d.Result.JobStarterFailedCount -eq 0); $kwDetail = "done " + $d.Done
'@
    '-JobPollCompleted' = @'
$d = Invoke-KwDispatch -FilePath 'ping.exe' -Arguments '-n 2 127.0.0.1' -MaxConcurrent 2 -Extra @{ JobPollCompleted = { param($job) if ($job['Proc'].HasExited) { return $true }; $kwCount.N++; KEYWORD } }
$kwOk = ($d.Done -eq 2 -and $kwCount.N -gt 0); $kwDetail = "done " + $d.Done + ", not-yet polls " + $kwCount.N
'@
    '-JobAbortCleanup' = @'
$cts = [System.Threading.CancellationTokenSource]::new()
$cts.CancelAfter(300)
$d = Invoke-KwDispatch -Jobs 3 -FilePath 'ping.exe' -Arguments '-n 2 127.0.0.1' -Extra @{ CancelToken = $cts.Token; AbortTimeoutSeconds = 30; JobAbortCleanup = { param($job) $kwCount.N++; KEYWORD } }
$kwOk = ($d.Result.Aborted -and $d.Done -eq 1 -and $kwCount.N -eq 2); $kwDetail = "done " + $d.Done + ", cleaned " + $kwCount.N
'@
    '-JobFinalize (abort wait)' = @'
$cts = [System.Threading.CancellationTokenSource]::new()
$cts.CancelAfter(300)
$d = Invoke-KwDispatch -Jobs 3 -FilePath 'ping.exe' -Arguments '-n 2 127.0.0.1' -Extra @{ CancelToken = $cts.Token; AbortTimeoutSeconds = 30; JobFinalize = { param($job, $q) $null = Complete-PkProcess -Job $job; $kwCount.N++; KEYWORD } }
$kwOk = ($d.Result.Aborted -and $kwCount.N -eq 1 -and $d.Result.ForceKilledCount -eq 0); $kwDetail = "finalized " + $kwCount.N + ", force-killed " + $d.Result.ForceKilledCount
'@
    '-JobPollCompleted (abort wait)' = @'
$cts = [System.Threading.CancellationTokenSource]::new()
$cts.CancelAfter(300)
$d = Invoke-KwDispatch -Jobs 3 -FilePath 'ping.exe' -Arguments '-n 2 127.0.0.1' -Extra @{ CancelToken = $cts.Token; AbortTimeoutSeconds = 30; JobPollCompleted = { param($job) if ($job['Proc'].HasExited) { return $true }; $kwCount.N++; KEYWORD } }
$kwOk = ($d.Result.Aborted -and $d.Done -eq 1 -and $d.Result.ForceKilledCount -eq 0); $kwDetail = "done " + $d.Done + ", force-killed " + $d.Result.ForceKilledCount
'@
    '-GroupReleaseCheck' = @'
$d = Invoke-KwDispatch -Jobs 0 -Extra @{ JobBuilder = { param($g) }; GroupReleaseCheck = { param($g) $kwCount.N++; if ($kwCount.N -ge 3) { return $true }; KEYWORD } }
$kwOk = ($d.Result.GroupResults.Count -eq 1 -and $kwCount.N -ge 3); $kwDetail = "checks " + $kwCount.N
'@
    '-PollCallback (dispatcher)' = @'
$d = Invoke-KwDispatch -Extra @{ PollCallback = { param($running) $kwCount.N++; KEYWORD } }
$kwOk = ($d.Done -eq 2 -and $d.Result.GroupResults.Count -eq 1); $kwDetail = "done " + $d.Done
'@
    '-GroupProvider' = @'
$d = Invoke-KwDispatch -Extra @{ GroupProvider = { $kwCount.N++; if ($kwCount.N -eq 1) { return 'g' }; KEYWORD } }
$kwOk = ($d.Done -eq 2 -and $d.Result.GroupResults.Count -eq 1); $kwDetail = "done " + $d.Done + ", provider calls " + $kwCount.N
'@
    '-JobBuilder' = @'
$d = Invoke-KwDispatch -Extra @{ JobBuilder = { param($g) @{ FilePath = 'cmd.exe'; Arguments = '/c exit 0' }; KEYWORD } }
$kwOk = ($d.Done -eq 1 -and $d.Result.GroupResults.Count -eq 1); $kwDetail = "done " + $d.Done
'@
    '-ResultHandler' = @'
$o = Invoke-PkRunspaceBatch -MaxConcurrent 1 -JobParams @(@{ Id = 1 }) -WorkerScript { param($Id) 1; 2; 3 } -ResultHandler { param($r) $kwCount.N++; KEYWORD }
$kwOk = ($kwCount.N -eq 3 -and -not $o.Aborted); $kwDetail = "results " + $kwCount.N
'@
    '-PollCallback' = @'
$o = Invoke-PkRunspaceBatch -MaxConcurrent 1 -JobParams @(@{ Id = 1 }, @{ Id = 2 }) -WorkerScript { param($Id) Start-Sleep -Milliseconds 300; $Id } -ResultHandler { param($r) $kwList.Add($r) } -PollCallback { $kwCount.N++; KEYWORD }
$kwOk = ($kwList.Count -eq 2 -and $o.ForceStoppedCount -eq 0); $kwDetail = "results " + $kwList.Count
'@
    '-NextJobProvider' = @'
$o = Invoke-PkRunspaceBatch -MaxConcurrent 1 -NextJobProvider { $kwCount.N++; if ($kwCount.N -le 3) { return @{ Id = $kwCount.N } }; KEYWORD } -WorkerScript { param($Id) $Id } -ResultHandler { param($r) $kwList.Add($r) }
$kwOk = ($kwList.Count -eq 3); $kwDetail = "results " + $kwList.Count
'@
    '-JobCrashedHandler' = @'
$o = Invoke-PkRunspaceBatch -MaxConcurrent 1 -JobParams @(@{ Id = 1 }, @{ Id = 2 }) -WorkerScript { param($Id) throw "boom" } -JobCrashedHandler { param($e) $kwCount.N++; KEYWORD }
$kwOk = ($kwCount.N -eq 2 -and $o.CrashedCount -eq 2); $kwDetail = "handler calls " + $kwCount.N + ", crashed " + $o.CrashedCount
'@
    'message handler' = @'
Set-PkMessageHandler { param($Message, $Level) $kwList.Add($Message); KEYWORD }
$b = Invoke-PkProcessBatch -MaxConcurrent 1 -Commands @(@{ FilePath = 'cmd.exe'; Arguments = '/c exit 0' }, @{ FilePath = 'pk-no-such-program.exe' }, @{ FilePath = 'pk-no-such-other.exe' }, @{ FilePath = 'cmd.exe'; Arguments = '/c exit 0' })
$kwOk = ($b.Results.Count -eq 4 -and $kwList.Count -ge 2); $kwDetail = "results " + $b.Results.Count + ", messages " + $kwList.Count
'@
}
$kwEpilogue = @'
$kwWarnings = @($kwMessages | Where-Object { $_ -like "*'continue' or 'break'*" })
[System.IO.File]::WriteAllText('RESULT', ([pscustomobject]@{ Ok = [bool]$kwOk; Detail = [string]$kwDetail; Warned = $kwWarnings.Count; Text = ($kwWarnings -join ' | ') } | ConvertTo-Json -Compress))
'@
$kwScriptPath = Join-Path $kwWork 'case.ps1'
$kwResultPath = Join-Path $kwWork 'result.json'
$kwLimitSecs = 30
foreach ($kwName in $kwCases.Keys) {
    foreach ($kwKeyword in 'continue', 'break') {
        $kwScript = ". '" + $kitPath + "'`r`n" + $kwPrelude + "`r`n" + $kwCases[$kwName].Replace('KEYWORD', $kwKeyword) + "`r`n" + $kwEpilogue.Replace('RESULT', $kwResultPath.Replace("'", "''"))
        [System.IO.File]::WriteAllText($kwScriptPath, $kwScript)
        [System.IO.File]::Delete($kwResultPath)
        $kwDump = Join-Path $kwDumpDir ("ah-" + ($kwName -replace '[^A-Za-z0-9]+', '-').Trim('-') + "-" + $kwKeyword + "-" + $PID + ".dmp")
        $kwRun = Invoke-HarnessCaseProcess -FilePath $selfExe -Arguments ('-NoProfile -ExecutionPolicy Bypass -File "' + $kwScriptPath + '"') -TimeoutMs ($kwLimitSecs * 1000) -DumpPath $kwDump
        $kwFinished = -not $kwRun.TimedOut
        $kwOut = $null
        if ($kwFinished -and (Test-Path -LiteralPath $kwResultPath)) { $kwOut = [System.IO.File]::ReadAllText($kwResultPath) | ConvertFrom-Json }
        $kwConsole = $kwRun.Stdout
        if ($kwName -eq 'message handler') {
            # Its warning can't go through the handler that broke, so it goes
            # to the console, once however many messages the handler got.
            $kwWarned = ([regex]::Matches($kwConsole, "'continue' or 'break'")).Count -eq 1
        } else {
            # The warning names the parameter and the engine it was given to.
            $kwEngine = 'ProcessDispatch'
            if ($kwName -like '*(batch)') { $kwEngine = 'Invoke-PkProcessBatch' }
            elseif ($kwName -in '-ResultHandler', '-PollCallback', '-NextJobProvider', '-JobCrashedHandler') { $kwEngine = 'Invoke-PkRunspaceBatch' }
            $kwExpected = $kwEngine + ': ' + ($kwName -split ' ')[0] + " used 'continue' or 'break'"
            $kwWarned = ($null -ne $kwOut -and $kwOut.Warned -eq 1 -and $kwOut.Text.StartsWith($kwExpected))
        }
        if ($null -ne $kwOut) { $kwDetailText = $kwOut.Detail + ", warnings " + $kwOut.Warned + ": " + $kwOut.Text }
        elseif ($kwFinished) { $kwDetailText = "no result, exit " + $kwRun.ExitCode + ": " + ($kwRun.Stderr.Trim() -replace '\s+', ' ') }
        else {
            # What it was doing when it was stopped: the programs it had
            # running (not its console's conhost), and where its dump is.
            $kwKids = @($kwRun.Children | Where-Object { $_.Name -ne 'conhost.exe' } | ForEach-Object { $_.Name + " " + $_.Pid }) -join ', '
            if (-not $kwKids) { $kwKids = 'none' }
            $kwDumpText = if ($kwRun.Dump) { "dump " + $kwRun.Dump } else { $kwRun.DumpError }
            $kwDetailText = "still running after " + $kwLimitSecs + " s, killed (gone: " + $kwRun.Gone + "); its programs: " + $kwKids + "; " + $kwDumpText
        }
        Test-Assert ($kwFinished -and $null -ne $kwOut -and $kwOut.Ok -and $kwWarned) ("'" + $kwKeyword + "' in " + $kwName + " ends only the callback, with one warning (" + $kwDetailText + ")")
    }
}
# A file there can still be held for a moment (a virus scan of the dump, say):
# a temp folder left behind isn't worth stopping the harness for.
try { Remove-Item -LiteralPath $kwWork -Recurse -Force } catch { Write-Host ("  (left " + $kwWork + ": " + $_.Exception.Message + ")") }

# Invoke-PkCallback returns what a callback returned as it was: a one-element
# array returned whole (`,@(...)`) is still that array.
Reset-Harness
$kwFeed = @{ Given = $false }
$kwShape = $null
$kwRun = Invoke-PkProcessDispatch -MaxConcurrent 1 `
    -GroupProvider { if ($kwFeed.Given) { return $null }; $kwFeed.Given = $true; return ,@('only') }.GetNewClosure() `
    -JobBuilder { param($g) return @() } `
    -GroupCompleteCallback { param($g) $kwFeed.Shape = $g.GetType().Name + ':' + @($g).Count }.GetNewClosure() `
    -JobFinalize { param($job, $q) }
$kwShape = $kwFeed['Shape']
Test-Assert ($kwShape -eq 'Object[]:1' -and $kwRun.GroupResults[0].GroupInfo -is [array]) ("a group returned whole as a one-element array stays an array (" + $kwShape + ")")

# A labeled break to the caller's own loop leaves the call: it stops there
# and kills its programs.
$kwLabeled = 'unset'
:kwOuter foreach ($kwI in 1..1) {
    $kwLabeled = Invoke-PkProcessBatch -MaxConcurrent 2 -Commands @(@{ FilePath = $cmdExe; Arguments = '/c exit 0' }, @{ FilePath = $pingExe; Arguments = '-n 35 127.0.0.1' }) -OnComplete { param($c, $r) break kwOuter }
}
$kwLeft = Get-LimitPingLeft 35
Stop-StrayPings 35
Test-Assert ($kwLabeled -eq 'unset' -and $kwLeft -eq 0) ("a labeled break out of a callback leaves the call and kills its programs (" + $kwLeft + " left)")
Reset-Harness
Write-Host ""
}

# ==============================================================================
if (Test-HarnessSection 'AI' "a worker's non-terminating errors are recorded with their job") {

Reset-Harness
$errOut = [System.Collections.Generic.List[object]]::new()
$errRun = Invoke-PkRunspaceBatch -MaxConcurrent 2 -JobParams (New-JobList -Jobs @(@{ Id = 1 }, @{ Id = 2 }, @{ Id = 3 })) -WorkerScript {
    param([int]$Id)
    if ($Id -eq 2) { Write-Error "soft two"; Write-Error "soft two again" }
    return $Id
} -ResultHandler { param($r) $errOut.Add($r) }.GetNewClosure()
$errProp = $errRun.PSObject.Properties['Errors']   # read safely: strict mode throws on a missing property
$errList = @()
if ($null -ne $errProp) { $errList = @($errProp.Value) }
$errOk = ($errList.Count -eq 2)
foreach ($e in $errList) { if ($e.Job['Id'] -ne 2 -or $e.Error -isnot [System.Management.Automation.ErrorRecord] -or ([string]$e.Error) -notlike 'soft two*') { $errOk = $false } }
Test-Assert ($errOk -and $errRun.CrashedCount -eq 0 -and $errOut.Count -eq 3) ("a worker's non-terminating errors land in Errors, each with its job and ErrorRecord (" + $errList.Count + " entries)")
$errPrinted = @($script:messages | Where-Object { $_.Level -eq 'Error' -and $_.Message -like 'Runspace error: soft two*' }).Count
Test-Assert ($errPrinted -eq 2) ("and are still printed (" + $errPrinted + ")")

# A worker that writes an error and then throws: the error it wrote is
# printed and recorded too, and the throw is a crash, not an Errors entry.
Reset-Harness
$errRun = Invoke-PkRunspaceBatch -MaxConcurrent 1 -JobParams (New-JobList -Jobs @(@{ Id = 7 })) -WorkerScript {
    param([int]$Id)
    Write-Error "soft before the crash"
    throw "hard crash"
}
$errProp = $errRun.PSObject.Properties['Errors']
$errList = @()
if ($null -ne $errProp) { $errList = @($errProp.Value) }
$errPrinted = @($script:messages | Where-Object { $_.Message -like 'Runspace error: soft before the crash*' }).Count
Test-Assert ($errRun.CrashedCount -eq 1 -and $errList.Count -eq 1 -and $errList[0].Job['Id'] -eq 7 -and ([string]$errList[0].Error) -like 'soft before the crash*' -and $errPrinted -eq 1) ("a crashed worker's earlier non-terminating error is printed and recorded (" + $errList.Count + " entries, printed " + $errPrinted + ")")

# An empty job list returns the same shape.
$errEmpty = Invoke-PkRunspaceBatch -MaxConcurrent 1 -JobParams @() -WorkerScript { param($Id) }
$errProp = $errEmpty.PSObject.Properties['Errors']
Test-Assert ($null -ne $errProp -and @($errProp.Value).Count -eq 0) "an empty run has an empty Errors list"
Reset-Harness
Write-Host ""
}

# ==============================================================================
if (Test-HarnessSection 'AJ' "a tree kill counts a program it killed, even if taskkill reports failure") {

# taskkill /T exits non-zero if any process in the tree can't be killed: here a
# child whose DACL denies PROCESS_TERMINATE (Protect-HarnessPingChild). An
# elevated taskkill may kill it anyway; the assertion's message then says the
# failure path wasn't exercised.

Reset-Harness
# Without a tree job, so the kill goes to taskkill. Section BF has the same
# protected child killed through the tree job.
[PkChildProcessJob]::TestNoTreeJob = $true
try { $tkStart = Start-PkProcess -FilePath $cmdExe -Arguments ('/c ""' + $pingExe + '" -n 7 127.0.0.1"') } finally { [PkChildProcessJob]::TestNoTreeJob = $false }
$tkChild = Protect-HarnessPingChild -Parent $tkStart.Proc
$tkKilled = Stop-PkProcessTree -Process $tkStart.Proc
$tkNote = if ($null -ne $tkChild -and -not $tkChild.HasExited) { "the protected child survived" } else { "taskkill killed the child anyway, so this run doesn't exercise the failure path" }
Test-Assert ($null -ne $tkChild -and $tkKilled -and $tkStart.Proc.HasExited) ("Stop-PkProcessTree returns `$true for a program it killed when part of its tree couldn't be (returned " + $tkKilled + "; " + $tkNote + ")")
$tkStart.Proc.Dispose()
if ($null -ne $tkChild) { $tkChild.Dispose() }

# And a job killed for its time limit has TimedOut = $true.
$tkFeed = @{ Given = $false }
$tkLog = [System.Collections.Generic.List[object]]::new()
$null = Invoke-PkProcessDispatch -MaxConcurrent 1 -TimeoutSeconds 1 `
    -GroupProvider { if ($tkFeed.Given) { return $null }; $tkFeed.Given = $true; return 'g' }.GetNewClosure() `
    -JobBuilder { param($g) return @(@{ FilePath = $cmdExe; Arguments = ('/c ""' + $pingExe + '" -n 7 127.0.0.1"') }) }.GetNewClosure() `
    -JobStarter {
        param($job)
        $s = Start-PkProcess -FilePath $job['FilePath'] -Arguments $job['Arguments']
        $job['Proc'] = $s.Proc; $job['StdoutTask'] = $s.StdoutTask; $job['StderrTask'] = $s.StderrTask; $job['Stopwatch'] = $s.Stopwatch
        $job['Child'] = Protect-HarnessPingChild -Parent $s.Proc
        return $job
    } `
    -JobFinalize { param($job, $q) $tkLog.Add(@{ TimedOut = $job['TimedOut']; Protected = ($null -ne $job['Child']) }); if ($null -ne $job['Child']) { $job['Child'].Dispose() } }.GetNewClosure()
Test-Assert ($tkLog.Count -eq 1 -and $tkLog[0].Protected -and $tkLog[0].TimedOut -eq $true) ("a job killed for its time limit has TimedOut = `$true even when part of its tree survives (" + (@($tkLog | ForEach-Object { 'TimedOut=' + $_.TimedOut + ', child protected=' + $_.Protected }) -join '; ') + ")")
Reset-Harness
Write-Host ""
}

# ==============================================================================
if (Test-HarnessSection 'AK' "3.0 parameter changes") {

# -Dispose is a switch and only -Job binds by position, so `Complete-PkProcess
# $job -Dispose $true` is an error, not $true bound to -StreamTimeoutMs as 1 ms.
Reset-Harness
$apiStarted = Start-PkProcess -FilePath $cmdExe -Arguments '/c echo pk-api'
$null = $apiStarted.Proc.WaitForExit(10000)
$threw = $null
try { $null = Complete-PkProcess -Job $apiStarted -Dispose $true } catch { $threw = [string]$_ }
Test-Assert ($threw -like "*positional parameter*'True'*") ("Complete-PkProcess -Dispose `$true is an error (" + $threw + ")")
$threw = $null
try { $null = Complete-PkProcess $apiStarted 5000 } catch { $threw = [string]$_ }
Test-Assert ($threw -like "*positional parameter*'5000'*") ("a -StreamTimeoutMs by position is an error (" + $threw + ")")
$apiDone = Complete-PkProcess $apiStarted -Dispose
Test-Assert ($apiDone.ExitCode -eq 0 -and ([string]$apiDone.Stdout).Trim() -eq 'pk-api') "Complete-PkProcess `$job -Dispose works, -Job by position"

# Write-PkMessage -Level: Info, Warn, Error, or Warning as Warn; a handler
# only ever sees those three, spelled that way. Anything else is an error.
Reset-Harness
Write-PkMessage 'pk-level-1' -Level Warning
Write-PkMessage 'pk-level-2' -Level warn
Write-PkMessage 'pk-level-3' -Level ERROR
Write-PkMessage 'pk-level-4' -Level info
$apiLevels = (@($script:messages | Where-Object { $_.Message -like 'pk-level-*' } | ForEach-Object { $_.Level }) -join ',')
Test-Assert ($apiLevels -ceq 'Warn,Warn,Error,Info') ("Write-PkMessage passes Warning on as Warn, and normalizes the case (" + $apiLevels + ")")
$threw = $null
try { Write-PkMessage 'pk-level-bad' -Level Debug } catch { $threw = [string]$_ }
Test-Assert ($threw -like '*Level*Debug*' -and (Get-StartMessageCount '*pk-level-bad*') -eq 0) ("an unknown -Level is an error (" + $threw + ")")
Reset-Harness
$null = Invoke-PkRunspaceBatch -MaxConcurrent 1 -JobParams (New-JobList -Jobs @(@{ Id = 1 })) -WorkerScript { param($Id) Write-PkMessage 'pk-level-worker' -Level Warning }
$apiLevels = (@($script:messages | Where-Object { $_.Message -eq 'pk-level-worker' } | ForEach-Object { $_.Level }) -join ',')
Test-Assert ($apiLevels -ceq 'Warn') ("and the same from a worker (" + $apiLevels + ")")

# The dispatcher's -PollCallback, and the names 4.0 removed.
Reset-Harness
$apiFeed = @{ Given = $false; Polls = 0 }
$apiParams = @{
    MaxConcurrent = 1
    GroupProvider = { if ($apiFeed.Given) { return $null }; $apiFeed.Given = $true; return 'g' }.GetNewClosure()
    JobBuilder    = { param($g) return @(@{ FilePath = $cmdExe; Arguments = '/c exit 0' }) }.GetNewClosure()
    JobFinalize   = { param($job, $q) $null = Complete-PkProcess -Job $job }
    PollCallback  = { param($running) $apiFeed.Polls++ }.GetNewClosure()
}
$apiRun = Invoke-PkProcessDispatch @apiParams
Test-Assert ($apiFeed.Polls -gt 0 -and $apiRun.GroupResults.Count -eq 1) ("the dispatcher takes -PollCallback (" + $apiFeed.Polls + " passes)")
$threw = $null
try { $null = Invoke-PkProcessDispatch -AbortPollCallback { } -MaxConcurrent 1 -GroupProvider { } -JobBuilder { } -JobFinalize { } } catch { $threw = [string]$_ }
Test-Assert ($threw -like "*parameter name 'AbortPollCallback'*") ("its old name -AbortPollCallback is an error (" + $threw + ")")
$threw = $null
try { $null = Initialize-ParallelKit -MaxConcurrentProcesses 8 } catch { $threw = [string]$_ }
Test-Assert ($threw -like "*parameter name 'MaxConcurrentProcesses'*") ("Initialize-ParallelKit -MaxConcurrentProcesses is an error (" + $threw + ")")
Reset-Harness
Write-Host ""
}

# ==============================================================================
if (Test-HarnessSection 'AL' "a job is marked done before its shared slot is released") {
# A stop between releasing a slot and marking the job done would release it
# twice. Too narrow to hit, so this reads the code: right before each
# shared-budget Release(), the job is marked done.
$slotCoreAst = & (Get-Module ParallelKit) { (Get-Command Invoke-PkProcessDispatchCore).ScriptBlock.Ast }
$slotReleases = @($slotCoreAst.FindAll({ param($a) $a -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and $a.Member.Extent.Text -eq 'Release' -and $a.Expression.Extent.Text -eq '$pkMaxConcurrent' }, $true))
$slotMarkedFirst = 0
foreach ($slotCall in $slotReleases) {
    $slotIf = $slotCall.Parent
    while ($null -ne $slotIf -and -not ($slotIf -is [System.Management.Automation.Language.IfStatementAst] -and $slotIf.Clauses[0].Item1.Extent.Text -eq '$pkIsSharedBudget')) { $slotIf = $slotIf.Parent }
    if ($null -eq $slotIf -or $slotIf.Parent -isnot [System.Management.Automation.Language.StatementBlockAst]) { continue }
    $slotSiblings = $slotIf.Parent.Statements
    $slotIndex = $slotSiblings.IndexOf($slotIf)
    if ($slotIndex -lt 1) { continue }
    $slotBefore = $slotSiblings[$slotIndex - 1].Extent.Text
    if ($slotBefore -eq '$pkJob[''SlotReleased''] = $true' -or $slotBefore -eq '$pkStarting = $null') { $slotMarkedFirst++ }
}
Test-Assert ($slotReleases.Count -gt 0 -and $slotMarkedFirst -eq $slotReleases.Count) ("every shared-slot release comes after its job is marked done (" + $slotMarkedFirst + " of " + $slotReleases.Count + ")")
Write-Host ""
}

# ==============================================================================
if (Test-HarnessSection 'AM' "a program is in the Job Object from its first instruction") {
# Windows creates the program inside the kit's Job Object, so a child it starts
# at once is in it too. The gap this closes (a child starting before its parent
# is added) can't be forced, so these check the mechanism: the start lock is
# found, grandchildren are in the job, output isn't held by another start, and
# the fallback works.
$lockKind = [PkChildProcessJob]::StartLockKind
Test-Assert ($lockKind -match '^(Monitor|Lock):s_[Cc]reateProcessLock$') ("the kit holds .NET's process-start lock on this runtime (" + $lockKind + "); if not, a new .NET changed it and the kit is back to Process.Start")

$jobInside = 0; $jobFound = 0
for ($jobBatch = 0; $jobBatch -lt 2; $jobBatch++) {
    $jobStarted = @()
    for ($i = 0; $i -lt 20; $i++) { $jobStarted += Start-PkProcess -FilePath cmd.exe -Arguments '/d /c ping -n 3 127.0.0.1 >nul' }
    foreach ($s in $jobStarted) {
        $ping = $null
        for ($t = 0; $t -lt 40 -and -not $ping; $t++) {
            $ping = Get-CimInstance Win32_Process -Filter ("ParentProcessId=" + $s['Proc'].Id + " AND Name='PING.EXE'")
            if (-not $ping) { Start-Sleep -Milliseconds 25 }
        }
        if ($ping) {
            $jobFound++
            if ([PkHarnessJobProbe]::InJob([int]@($ping)[0].ProcessId, $jobHandle) -eq $true) { $jobInside++ }
        }
    }
    foreach ($s in $jobStarted) { $null = Complete-PkProcess $s -Dispose }
}
Test-Assert ($jobFound -eq 40 -and $jobInside -eq 40) ("every cmd /c ping grandchild is in the Job Object (" + $jobInside + " of " + $jobFound + " found, 40 started)")

$jobBad = 0
for ($i = 0; $i -lt 20; $i++) { $r = Complete-PkProcess (Start-PkProcess -FilePath cmd.exe -Arguments "/d /c exit $i") -Dispose; if ($r.ExitCode -ne $i) { $jobBad++ } }
Test-Assert ($jobBad -eq 0) "a program that exits at once still reports its exit code (20 runs)"

$s = Start-PkProcess -FilePath ping.exe -Arguments '-n 30 127.0.0.1'
$jobRunning = $s['Proc'].HasExited -eq $false -and -not $s['Proc'].WaitForExit(200)
$s['Proc'].Kill(); $null = $s['Proc'].WaitForExit(5000)
Test-Assert ($jobRunning -and $s['Proc'].HasExited -and $s['StdoutTask'].Wait(5000)) "the Proc is a working Process: HasExited, WaitForExit and Kill, and the output ends after a kill"
$s['Proc'].Dispose()

$jobMsg = ''
try { $null = Start-PkProcess -FilePath 'C:\no\such\program.exe' } catch { $jobMsg = $_.ToString() }
Test-Assert ($jobMsg -like "*could not start*cannot find the file*" -and $jobMsg -notlike '*Exception calling*') ("a start error gives Windows' reason without PowerShell's method-call wrapper: " + $jobMsg)

# A plain Process.Start in another runspace, over and over, must not pick up
# the pipe ends of a program the kit is starting.
$jobFlag = [hashtable]::Synchronized(@{ Stop = $false })
$jobPs = [PowerShell]::Create()
$null = $jobPs.AddScript({
    param($flag)
    while (-not $flag.Stop) {
        $psi = [System.Diagnostics.ProcessStartInfo]::new((Join-Path $env:SystemRoot 'System32\PING.EXE'), '-n 4 127.0.0.1')
        $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
        $p = [System.Diagnostics.Process]::Start($psi); $p.Dispose()
        Start-Sleep -Milliseconds 20
    }
}).AddArgument($jobFlag)
$jobAsync = $jobPs.BeginInvoke()
Start-Sleep -Milliseconds 300
$jobLate = 0
for ($i = 0; $i -lt 40; $i++) {
    $s = Start-PkProcess -FilePath cmd.exe -Arguments '/d /c echo x'
    if (-not $s['StdoutTask'].Wait(1500)) { $jobLate++ }
    $null = Complete-PkProcess $s -Dispose
}
$jobFlag.Stop = $true
$null = $jobPs.EndInvoke($jobAsync); $jobPs.Dispose()
Test-Assert ($jobLate -eq 0) ("output isn't held open by a plain Process.Start running alongside (" + $jobLate + " of 40 late)")

[PkChildProcessJob]::TestUseProcessStart = $true
try {
    $s = Start-PkProcess -FilePath cmd.exe -Arguments '/d /c "echo fb& exit /b 5"'
    $jobFbInJob = [PkHarnessJobProbe]::InJob($s['Proc'].Id, $jobHandle)
    $r = Complete-PkProcess $s -Dispose
    Test-Assert ($r.ExitCode -eq 5 -and $r.Stdout.Trim() -eq 'fb' -and $jobFbInJob -ne $false) "without the start lock, Start-PkProcess falls back to Process.Start and still assigns the job"
} finally { [PkChildProcessJob]::TestUseProcessStart = $false }
Write-Host ""
}

# ==============================================================================
if (Test-HarnessSection 'AN' "static checks on the kit's own code") {
# Rules easy to break in one place unnoticed: copied blocks drifting apart, a
# callback called without the continue/break guard, an empty catch with no
# reason. Each check runs on the kit, then on a copy that breaks it once.
$anSource = [System.IO.File]::ReadAllText($kitSource)

function Get-HarnessCodeText {
    # Code as one line of tokens: comments, line breaks and spacing don't count.
    param([string]$Text)
    $tokens = $null; $errors = $null
    $null = [System.Management.Automation.Language.Parser]::ParseInput($Text, [ref]$tokens, [ref]$errors)
    $skip = @('Comment', 'NewLine', 'LineContinuation', 'EndOfInput')
    $kept = foreach ($token in $tokens) { if ($skip -notcontains $token.Kind.ToString()) { $token.Text } }
    return (@($kept) -join ' ')
}

function Get-HarnessCodeDifference {
    # Where two Get-HarnessCodeText strings first differ, for a failure message.
    param([string]$A, [string]$B)
    $i = 0
    while ($i -lt $A.Length -and $i -lt $B.Length -and $A[$i] -eq $B[$i]) { $i++ }
    $from = [Math]::Max(0, $i - 40)
    return ("'..." + $A.Substring($from, [Math]::Min(80, $A.Length - $from)) + "...' vs '..." + $B.Substring($from, [Math]::Min(80, $B.Length - $from)) + "...'")
}

function Get-HarnessDispatchCore {
    param([string]$Source)
    $tokens = $null; $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseInput($Source, [ref]$tokens, [ref]$errors)
    return $ast.Find({ param($a) $a -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $a.Name -eq 'Invoke-PkProcessDispatchCore' }, $true)
}

function Get-HarnessFinalizePassDrift {
    # The dispatcher's three poll/finalize passes are copies on purpose (a
    # shared function costs too much per job on 5.1). They must match, apart
    # from the final pass's missing time-limit check and each invariant
    # message's pass name.
    param([string]$Source)
    $problems = [System.Collections.Generic.List[string]]::new()
    $core = Get-HarnessDispatchCore -Source $Source
    if ($null -eq $core) { $problems.Add('Invoke-PkProcessDispatchCore not found'); return ,$problems }
    $passes = @($core.FindAll({ param($a) $a -is [System.Management.Automation.Language.ForEachStatementAst] -and $a.Condition.Extent.Text -eq '$pkRunning' -and $a.Body.Extent.Text.Contains('& $pkJobPollCompleted') }, $true))
    $names = @('main poll pass', 'graceful-wait loop', 'final pass')
    if ($passes.Count -ne 3) { $problems.Add('expected 3 passes, found ' + $passes.Count); return ,$problems }
    $timeLimit = Get-HarnessCodeText -Text 'if ($pkJob[''TimeLimit''] -gt 0) { Stop-PkTimedOutJob -Job $pkJob }'
    $messagePattern = '"ProcessDispatch: invariant violation - job''s GroupKey is not registered \(([^)]*)\)[^"]*"'
    $texts = @()
    for ($i = 0; $i -lt 3; $i++) {
        $text = Get-HarnessCodeText -Text $passes[$i].Extent.Text
        $named = [regex]::Match($text, $messagePattern)
        if (-not $named.Success -or $named.Groups[1].Value -ne $names[$i]) { $problems.Add('the ' + $names[$i] + "'s invariant message doesn't name it") }
        $text = [regex]::Replace($text, $messagePattern, '"<invariant message>"')
        $text = $text.Replace('$pkStillRunning', '$pkStillWaiting')
        $hasTimeLimit = $text.Contains($timeLimit)
        if ($i -lt 2 -and -not $hasTimeLimit) { $problems.Add('the ' + $names[$i] + ' has no time-limit check') }
        if ($i -eq 2 -and $hasTimeLimit) { $problems.Add('the final pass has a time-limit check') }
        $texts += $text.Replace($timeLimit + ' ', '')
    }
    for ($i = 1; $i -lt 3; $i++) {
        if ($texts[$i] -ne $texts[0]) { $problems.Add('the ' + $names[$i] + ' differs from the main poll pass: ' + (Get-HarnessCodeDifference -A $texts[0] -B $texts[$i])) }
    }
    return ,$problems
}

function Get-HarnessForceStopDrift {
    # The force-stop after an abort's wait and the finally block's teardown
    # run the same per-job steps, apart from one intended difference: the
    # teardown skips -JobAbortCleanup for a job whose -JobFinalize was running.
    param([string]$Source)
    $problems = [System.Collections.Generic.List[string]]::new()
    $core = Get-HarnessDispatchCore -Source $Source
    if ($null -eq $core) { $problems.Add('Invoke-PkProcessDispatchCore not found'); return ,$problems }
    $skipCondition = '-not [object]::ReferenceEquals($pkJob, $pkFinalizing)'
    $texts = @{}
    foreach ($list in '$pkRunning', '$pkTearDown') {
        $loops = @($core.FindAll({ param($a) $a -is [System.Management.Automation.Language.ForEachStatementAst] -and $a.Condition.Extent.Text -eq $list -and $a.Body.Extent.Text.Contains('$pkJobAbortCleanup') }.GetNewClosure(), $true))
        if ($loops.Count -ne 1) { $problems.Add('expected one stop loop over ' + $list + ', found ' + $loops.Count); continue }
        $loop = $loops[0]
        $steps = [System.Collections.Generic.List[string]]::new()
        $siblings = $loop.Parent.Statements
        $at = $siblings.IndexOf($loop)
        if ($at -lt 1) { $problems.Add('nothing runs before the stop loop over ' + $list + ' (expected Stop-PkJobProcess)'); continue }
        $before = $siblings[$at - 1]
        $steps.Add((Get-HarnessCodeText -Text $before.Extent.Text).Replace($list, '$LIST'))
        $skipped = $false
        foreach ($statement in $loop.Body.Statements) {
            if ($statement -is [System.Management.Automation.Language.IfStatementAst] -and $statement.Clauses[0].Item1.Extent.Text -eq $skipCondition) {
                $skipped = $true
                foreach ($inner in $statement.Clauses[0].Item2.Statements) { $steps.Add((Get-HarnessCodeText -Text $inner.Extent.Text)) }
            } else {
                $steps.Add((Get-HarnessCodeText -Text $statement.Extent.Text))
            }
        }
        if ($list -eq '$pkTearDown' -and -not $skipped) { $problems.Add("the teardown doesn't skip the job mid-finalize") }
        if ($list -eq '$pkRunning' -and $skipped) { $problems.Add('the force-stop skips the job mid-finalize') }
        $texts[$list] = ($steps -join ' ; ')
    }
    if ($texts.Count -eq 2 -and $texts['$pkRunning'] -ne $texts['$pkTearDown']) {
        $problems.Add('the teardown differs from the force-stop: ' + (Get-HarnessCodeDifference -A $texts['$pkRunning'] -B $texts['$pkTearDown']))
    }
    return ,$problems
}

function Get-HarnessUnguardedCallbacks {
    # Every call of a user callback must go through Invoke-PkCallback or its
    # inlined do { ... } while ($false) guard; $cb.Invoke() is refused. The
    # variables listed hold the kit's own helpers, not callbacks; a new helper
    # goes on the list. Returns @{ Calls; Problems }.
    param([string]$Source)
    $internal = @('$pkNewBatchResult', '$pkGetStartFailureCause', '$pkGetJobTimeLimit', '$pkGetJobOutputLimit', '$pkGetJobSwitch', '$pkStopExitedJobTree', '$pkReportStartFailure', '$pkStartProcessCore', '$pkConvertToPathText', '$pkWriteCallbackLoopWarning', '$pkWriteMessage', '$pkCompleteProcess')
    $problems = [System.Collections.Generic.List[string]]::new()
    $tokens = $null; $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseInput($Source, [ref]$tokens, [ref]$errors)
    $calls = @($ast.FindAll({ param($a) $a -is [System.Management.Automation.Language.CommandAst] -and ($a.InvocationOperator -eq 'Ampersand' -or $a.InvocationOperator -eq 'Dot') -and $a.CommandElements[0] -isnot [System.Management.Automation.Language.StringConstantExpressionAst] -and $a.CommandElements[0] -isnot [System.Management.Automation.Language.ScriptBlockExpressionAst] }, $true))
    $invokes = @($ast.FindAll({ param($a) $a -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and ($a.Member.Extent.Text -eq 'Invoke' -or $a.Member.Extent.Text -eq 'InvokeReturnAsIs') }, $true))
    foreach ($call in $invokes) { $problems.Add('line ' + $call.Extent.StartLineNumber + ' (' + $call.Extent.Text + '): call a callback with & inside the guard, not .Invoke()') }
    $checked = 0
    foreach ($call in $calls) {
        $name = $call.CommandElements[0].Extent.Text
        if ($internal -contains $name) { continue }
        if ($name -eq '$ScriptBlock') {
            $function = $call.Parent
            while ($null -ne $function -and $function -isnot [System.Management.Automation.Language.FunctionDefinitionAst]) { $function = $function.Parent }
            if ($null -ne $function -and $function.Name -eq 'Invoke-PkRun') { continue }
        }
        $checked++
        $where = 'line ' + $call.Extent.StartLineNumber + ' (' + $call.Extent.Text.Substring(0, 1) + ' ' + $name + ')'
        $loop = $call.Parent.Parent
        if ($loop -is [System.Management.Automation.Language.AssignmentStatementAst] -and $loop.Left.Extent.Text -eq '$null') { $loop = $loop.Parent }
        $loop = $loop.Parent
        if ($loop -isnot [System.Management.Automation.Language.DoWhileStatementAst] -or $loop.Condition.Extent.Text -ne '$false') { $problems.Add($where + ': not inside do { } while ($false)'); continue }
        $last = $loop.Body.Statements[$loop.Body.Statements.Count - 1]
        if ($last -isnot [System.Management.Automation.Language.AssignmentStatementAst] -or $last.Right.Extent.Text -ne '$true') { $problems.Add($where + ": the do block doesn't end by setting a flag to `$true"); continue }
        $flag = $last.Left.Extent.Text
        $flagPattern = [regex]::Escape($flag) + '(?![\w:])'
        $statement = $loop
        if ($loop.Parent -is [System.Management.Automation.Language.AssignmentStatementAst]) { $statement = $loop.Parent }
        # `$x = @(do { ... } while ($false))`, which counts the values the
        # callback output (-GroupProvider's call).
        elseif ($loop.Parent.Parent -is [System.Management.Automation.Language.ArrayExpressionAst] -and $loop.Parent.Statements.Count -eq 1 -and $loop.Parent.Parent.Parent.Parent -is [System.Management.Automation.Language.AssignmentStatementAst]) { $statement = $loop.Parent.Parent.Parent.Parent }
        $siblings = $statement.Parent.Statements
        $index = $siblings.IndexOf($statement)
        # The last statement before the call that mentions the flag resets it.
        $reset = $null
        for ($j = $index - 1; $j -ge 0 -and $null -eq $reset; $j--) {
            if ($siblings[$j].Extent.Text -match $flagPattern) { $reset = Get-HarnessCodeText -Text $siblings[$j].Extent.Text }
        }
        if ($reset -ne ($flag + ' = $false')) { $problems.Add($where + ': ' + $flag + ' is not reset to $false before the call'); continue }
        # ...and the first one after it that mentions the flag is the warning.
        $next = $null
        for ($j = $index + 1; $j -lt $siblings.Count -and $null -eq $next; $j++) {
            if ($siblings[$j].Extent.Text -match $flagPattern) { $next = $siblings[$j] }
        }
        if ($next -isnot [System.Management.Automation.Language.IfStatementAst] -or -not $next.Clauses[0].Item1.Extent.Text.StartsWith('-not ' + $flag) -or $next.Clauses[0].Item2.Extent.Text -notmatch "Write-PkCallbackLoopWarning|\`$pkWriteCallbackLoopWarning|used 'continue' or 'break'") {
            $problems.Add($where + ': not followed by the loop warning when ' + $flag + ' is still $false')
        }
    }
    return @{ Calls = $checked; Problems = $problems }
}

function Get-HarnessSilentCatches {
    # An empty catch (PowerShell, or C# in an Add-Type block) needs its reason:
    # a comment after it on the same line, or a comment line right above it.
    # Here-strings count too: their code runs as well. Returns @{ Catches; Problems }.
    param([string]$Source)
    $lines = $Source -split "`r?`n"
    $problems = [System.Collections.Generic.List[string]]::new()
    $found = 0
    for ($i = 0; $i -lt $lines.Count; $i++) {
        $after = $null
        if ($lines[$i] -match 'catch\s*(\[[^\]]*\]\s*|\([^)]*\)\s*)*\{\s*\}(.*)$') { $after = $Matches[2] }
        elseif ($lines[$i] -match 'catch\s*(\[[^\]]*\]\s*|\([^)]*\)\s*)*\{\s*$') {
            # A body on the lines below: empty if only blank lines come before its `}`.
            $k = $i + 1
            while ($k -lt $lines.Count -and $lines[$k].Trim() -eq '') { $k++ }
            if ($k -lt $lines.Count -and $lines[$k] -match '^\s*\}(.*)$') { $after = $Matches[1] }
        }
        if ($null -eq $after) { continue }
        $found++
        if ($after -match '#|//') { continue }
        if ($i -gt 0 -and $lines[$i - 1] -match '^\s*(#|//)') { continue }
        $problems.Add('line ' + ($i + 1) + ': ' + $lines[$i].Trim())
    }
    return @{ Catches = $found; Problems = $problems }
}

$anPasses = Get-HarnessFinalizePassDrift -Source $anSource
Test-Assert ($anPasses.Count -eq 0) ("the dispatcher's three finalize passes match, apart from the time limit and each message's pass name" + $(if ($anPasses.Count) { ': ' + ($anPasses -join '; ') }))
$anStops = Get-HarnessForceStopDrift -Source $anSource
Test-Assert ($anStops.Count -eq 0) ("the dispatcher's force-stop and its teardown run the same steps, apart from the mid-finalize skip" + $(if ($anStops.Count) { ': ' + ($anStops -join '; ') }))
$anGuards = Get-HarnessUnguardedCallbacks -Source $anSource
Test-Assert ($anGuards.Calls -gt 0 -and $anGuards.Problems.Count -eq 0) ("every user-callback call is guarded against continue/break (" + $anGuards.Calls + " calls)" + $(if ($anGuards.Problems.Count) { ': ' + ($anGuards.Problems -join '; ') }))
$anCatches = Get-HarnessSilentCatches -Source $anSource
Test-Assert ($anCatches.Catches -gt 0 -and $anCatches.Problems.Count -eq 0) ("every empty catch says why (" + $anCatches.Catches + " catches)" + $(if ($anCatches.Problems.Count) { ': ' + ($anCatches.Problems -join '; ') }))

# Each check on a copy broken in exactly one spot.
$anFinalMessage = 'is not registered (final pass). This should be unreachable.") -Level Error'
$anBroken = $anSource.Replace($anFinalMessage, $anFinalMessage + '; $pkOneSided = 1')
$anFound = Get-HarnessFinalizePassDrift -Source $anBroken
Test-Assert ($anBroken -ne $anSource -and $anFound.Count -eq 1 -and $anFound[0] -match '^the final pass differs') ("an edit to one finalize pass only is caught (" + ($anFound -join '; ') + ")")
$anBroken = $anSource.Replace('$pkJob[''SlotReleased''] = $true   # first, as in the force-stop above', '$pkJob[''SlotReleased''] = $false   # first, as in the force-stop above')
$anFound = Get-HarnessForceStopDrift -Source $anBroken
Test-Assert ($anBroken -ne $anSource -and $anFound.Count -eq 1 -and $anFound[0] -match '^the teardown differs') ("an edit to the teardown only is caught (" + ($anFound -join '; ') + ")")
$anBroken = $anSource.Replace('$null = do { & $pkOnComplete $pkJob[''Command''] $pkR; $pkCbDone = $true } while ($false)', '$null = & $pkOnComplete $pkJob[''Command''] $pkR; $pkCbDone = $true')
$anFound = (Get-HarnessUnguardedCallbacks -Source $anBroken).Problems
Test-Assert ($anBroken -ne $anSource -and $anFound.Count -eq 1 -and $anFound[0] -match '& \$pkOnComplete\): not inside do') ("a callback called without the guard is caught (" + ($anFound -join '; ') + ")")
$anFound = (Get-HarnessUnguardedCallbacks -Source ($anSource + "`r`nfunction Get-PkBroken { param(`$h, `$ScriptBlock) & `$h['Cb']; . `$h.Cb; & `$ScriptBlock; `$h['Cb'].Invoke() }`r`n")).Problems
Test-Assert ($anFound.Count -eq 4) ("callbacks called through an index, a property, a dot-source, or .Invoke() are caught too (" + ($anFound -join '; ') + ")")
$anFound = (Get-HarnessSilentCatches -Source ($anSource + "`r`nfunction Get-PkBroken { try { 1 } catch { } }`r`nfunction Get-PkBroken2 {`r`n    try { 1 } catch {`r`n`r`n    }`r`n}`r`n")).Problems
Test-Assert ($anFound.Count -eq 2 -and $anFound[0] -match 'Get-PkBroken' -and $anFound[1] -match 'try \{ 1 \} catch \{$') ("an empty catch with no reason is caught, on one line or several (" + ($anFound -join '; ') + ")")
Write-Host ""
}

# ==============================================================================
if (Test-HarnessSection 'AO' "output held open by a leftover child sets StreamTimedOut") {
# $heldArgs: cmd exits at once, but a ping it starts keeps the output open.
Reset-Harness
$s = Start-PkProcess -FilePath $cmdExe -Arguments $heldArgs
$null = $s['Proc'].WaitForExit(10000)
$sw = [System.Diagnostics.Stopwatch]::StartNew()
$r = Complete-PkProcess $s -StreamTimeoutMs 1000 -Dispose
$sw.Stop()
Test-Assert ($r.StreamTimedOut -and $r.ExitCode -eq 0 -and $null -eq $r.StreamError -and $sw.Elapsed.TotalSeconds -ge 0.9 -and $sw.Elapsed.TotalSeconds -lt 3) ("Complete-PkProcess sets StreamTimedOut when a leftover child holds the output past -StreamTimeoutMs (" + [math]::Round($sw.Elapsed.TotalSeconds, 1) + "s, StreamTimedOut=" + $r.StreamTimedOut + ", ExitCode=" + $r.ExitCode + ")")
$sw = [System.Diagnostics.Stopwatch]::StartNew()
$r = Invoke-PkProcessWithTimeout -FilePath $cmdExe -Arguments $heldArgs -StreamTimeoutMs 1000
$sw.Stop()
Test-Assert ($r.StreamTimedOut -and $r.ExitCode -eq 0 -and $null -eq $r.StreamError -and $sw.Elapsed.TotalSeconds -lt 3) ("so does Invoke-PkProcessWithTimeout -StreamTimeoutMs (" + [math]::Round($sw.Elapsed.TotalSeconds, 1) + "s, StreamTimedOut=" + $r.StreamTimedOut + ")")
Write-Host ""
}

# ==============================================================================
if (Test-HarnessSection 'AP' "repeated runs don't leak handles, threads or runspaces") {
# After a warm-up (thread pool, JIT), the lowest handle, thread and runspace
# count over the last 20 warm-up runs against the last 20 measured: counts swing
# by hundreds between runs, but a leak raises the floor. The runspace engine's
# handles aren't checked: they swing too far.
function Get-HarnessResourceCount {
    [System.GC]::Collect(); [System.GC]::WaitForPendingFinalizers(); [System.GC]::Collect()
    $me = [System.Diagnostics.Process]::GetCurrentProcess()
    $count = @{ Handles = $me.HandleCount; Threads = $me.Threads.Count; Runspaces = @(Get-Runspace).Count }
    $me.Dispose()
    return $count
}
function Measure-HarnessGrowth {
    param([scriptblock]$Run, [int]$Warmup, [int]$Measured)
    $floors = @{}
    foreach ($phase in 'warm-up', 'measured') {
        $runs = $Warmup
        if ($phase -eq 'measured') { $runs = $Measured }
        $floor = $null
        for ($i = 0; $i -lt $runs; $i++) {
            & $Run
            if ($i -ge $runs - 20) {
                $c = Get-HarnessResourceCount
                if ($null -eq $floor) { $floor = $c }
                else { foreach ($k in @($c.Keys)) { if ($c[$k] -lt $floor[$k]) { $floor[$k] = $c[$k] } } }
            }
        }
        $floors[$phase] = $floor
    }
    $before = $floors['warm-up']; $after = $floors['measured']
    return @{ Handles = $after.Handles - $before.Handles; Threads = $after.Threads - $before.Threads; Runspaces = $after.Runspaces - $before.Runspaces }
}
$growthCases = [ordered]@{
    'Start-PkProcess'                          = @{ Measured = 100; Run = { $s = Start-PkProcess -FilePath $cmdExe -Arguments '/d /c exit 0'; $null = Complete-PkProcess $s -Dispose } }
    'Start-PkProcess, Process.Start fallback'  = @{ Measured = 100; Fallback = $true; Run = { $s = Start-PkProcess -FilePath $cmdExe -Arguments '/d /c exit 0'; $null = Complete-PkProcess $s -Dispose } }
    'Invoke-PkProcessBatch'                    = @{ Measured = 60; Run = { $null = Invoke-PkProcessBatch -MaxConcurrent 2 -Commands @(@{ FilePath = $cmdExe; Arguments = '/d /c exit 0' }, @{ FilePath = $cmdExe; Arguments = '/d /c exit 0' }) } }
    'Invoke-PkRunspaceBatch'                    = @{ Measured = 80; SkipHandles = $true; Run = { $null = Invoke-PkRunspaceBatch -WorkerScript { param([int]$Id) $Id } -JobParams @(@{ Id = 1 }, @{ Id = 2 }) -MaxConcurrent 2 } }
}
foreach ($growthName in $growthCases.Keys) {
    $growthCase = $growthCases[$growthName]
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    if ($growthCase.ContainsKey('Fallback')) { [PkChildProcessJob]::TestUseProcessStart = $true }
    try { $growth = Measure-HarnessGrowth -Run $growthCase.Run -Warmup 40 -Measured $growthCase.Measured }
    finally { [PkChildProcessJob]::TestUseProcessStart = $false }
    $sw.Stop()
    $growthDetail = " (" + $growth.Handles + " handles, " + $growth.Threads + " threads, " + $growth.Runspaces + " runspaces; " + [math]::Round($sw.Elapsed.TotalSeconds, 1) + "s)"
    if ($growthCase.ContainsKey('SkipHandles')) {
        Test-Assert ($growth.Threads -lt 10 -and $growth.Runspaces -le 0) ($growthName + ": " + $growthCase.Measured + " more runs after a warm-up leave threads and runspaces where they were" + $growthDetail)
    } else {
        Test-Assert ($growth.Handles -lt 50 -and $growth.Threads -lt 10 -and $growth.Runspaces -le 0) ($growthName + ": " + $growthCase.Measured + " more runs after a warm-up leave handles, threads and runspaces where they were" + $growthDetail)
    }
}
Write-Host ""
}

# ==============================================================================
if (Test-HarnessSection 'AQ' "killing PowerShell outright leaves no programs running") {
# The README's "no orphans": PowerShell killed with Stop-Process -Force runs no
# cleanup, so only the Job Object can end its programs. A child PowerShell
# starts 3 pings and is killed; none may survive, on either start path.
$killScript = Join-Path $env:TEMP ("pk-hardkill-" + [guid]::NewGuid().ToString("N") + ".ps1")
[System.IO.File]::WriteAllText($killScript, @'
param([string]$Kit, [int]$Fallback)
. $Kit
# The fallback adds cmd.exe to the job just after starting it, so a child it
# starts at once could land outside (the race the default path closes): the
# long ping starts a second later there.
$pingArgs = '/d /c ping -n 61 127.0.0.1 >nul'
if ($Fallback) { [PkChildProcessJob]::TestUseProcessStart = $true; $pingArgs = '/d /c ping -n 2 127.0.0.1 >nul& ping -n 61 127.0.0.1 >nul' }
for ($i = 0; $i -lt 3; $i++) {
    $j = Start-PkProcess -FilePath cmd.exe -Arguments $pingArgs
    [Console]::Out.WriteLine($j['Proc'].Id)
}
[Console]::Out.WriteLine('READY'); [Console]::Out.Flush()
Start-Sleep -Seconds 60
'@)
try {
    foreach ($killFallback in 0, 1) {
        $killArgs = '-NoProfile -ExecutionPolicy Bypass -File "' + $killScript + '" -Kit "' + $kitPath + '" -Fallback ' + $killFallback
        $psi = [System.Diagnostics.ProcessStartInfo]::new($selfExe, $killArgs)
        $psi.UseShellExecute = $false; $psi.RedirectStandardOutput = $true; $psi.CreateNoWindow = $true
        $killHost = [System.Diagnostics.Process]::Start($psi)
        $killCmds = @()
        while ($true) {
            $lineTask = $killHost.StandardOutput.ReadLineAsync()
            if (-not $lineTask.Wait(60000)) { break }
            if ($null -eq $lineTask.Result -or $lineTask.Result -eq 'READY') { break }
            $killCmds += [int]$lineTask.Result
        }
        # Each cmd.exe's ping.exe, once it's running.
        $killPings = @()
        foreach ($c in $killCmds) {
            $p = $null
            for ($t = 0; $t -lt 160 -and -not $p; $t++) {
                $p = Get-CimInstance Win32_Process -Filter ("ParentProcessId=" + $c + " AND Name='PING.EXE' AND CommandLine LIKE '%-n 61%'")
                if (-not $p) { Start-Sleep -Milliseconds 25 }
            }
            if ($p) { $killPings += [int]@($p)[0].ProcessId }
        }
        Stop-Process -Id $killHost.Id -Force -ErrorAction SilentlyContinue   # already gone if it failed before READY: the assert below reports that
        $null = $killHost.WaitForExit(10000); $killHost.Dispose()
        $killLeft = @($killPings + $killCmds)
        for ($t = 0; $t -lt 30 -and $killLeft.Count -gt 0; $t++) {
            Start-Sleep -Milliseconds 100
            $killLeft = @($killLeft | Where-Object { Get-Process -Id $_ -ErrorAction SilentlyContinue })
        }
        foreach ($id in $killLeft) { Stop-Process -Id $id -Force -ErrorAction SilentlyContinue }
        $killPath = 'created inside the job'
        if ($killFallback) { $killPath = 'Process.Start fallback' }
        Test-Assert ($killPings.Count -eq 3 -and $killLeft.Count -eq 0) ("PowerShell killed outright takes its programs and their children with it, " + $killPath + " (" + $killPings.Count + " of 3 pings seen, " + $killLeft.Count + " still running)")
    }
} finally {
    try { [System.IO.File]::Delete($killScript) } catch { }   # temp file only; best effort
}
Write-Host ""
}

# ==============================================================================
if (Test-HarnessSection 'AR' "both start paths give the same results") {
# The in-job start re-does Process.Start's work, and Process.Start is its
# fallback: one table, run both ways, must come back the same.
$parityExe = Join-Path $env:TEMP ("pk-parity-" + [guid]::NewGuid().ToString("N") + ".exe")
$paritySrc = [System.IO.Path]::ChangeExtension($parityExe, '.cs')
[System.IO.File]::WriteAllText($paritySrc, @'
public static class PkParity {
    public static int Main(string[] args) {
        string t = "cwd=" + System.IO.Directory.GetCurrentDirectory() + "\n" + "env=" + System.Environment.GetEnvironmentVariable("PK_HARNESS_PARITY") + "\n";
        foreach (string a in args) { t += "[" + a + "]\n"; }
        t += new string(new char[] { (char)0x63, (char)0x61, (char)0x66, (char)0xE9, (char)0x20, (char)0x65E5, (char)0x672C });
        byte[] b = new System.Text.UTF8Encoding(false).GetBytes(t);
        System.IO.Stream o = System.Console.OpenStandardOutput();
        o.Write(b, 0, b.Length); o.Flush();
        System.Console.Error.Write("args=" + args.Length);
        return args.Length > 0 ? int.Parse(args[0]) : 0;
    }
}
'@)
$csc = $null
try { $csc = Invoke-PkProcessWithTimeout -FilePath $cscExe -Arguments (ConvertTo-PkArgumentString @('/nologo', ('/out:' + $parityExe), $paritySrc)) } catch { Write-Host "  csc.exe failed to run: $_" }
[System.IO.File]::Delete($paritySrc)
$compiled = ($null -ne $csc -and $csc.ExitCode -eq 0 -and [System.IO.File]::Exists($parityExe))
Test-Assert $compiled "the start-path test program compiles"
if ($compiled) {
    $parityUtf8 = 'caf' + [char]0xE9 + ' ' + [char]0x65E5 + [char]0x672C
    $parityCommands = @(
        @{ Name = 'access violation'; FilePath = $parityExe; Arguments = @('-1073741819', 'two words', 'say "hi"', 'C:\dir with space\', ''); OutputEncoding = 'utf-8' }
        @{ Name = 'largest exit code'; FilePath = $parityExe; Arguments = @('2147483647'); OutputEncoding = 'utf-8' }
        @{ Name = 'working folder'; FilePath = $parityExe; WorkingDirectory = $PSScriptRoot; OutputEncoding = 'utf-8' }
        @{ Name = 'cmd'; FilePath = $cmdExe; Arguments = '/d /c echo out& echo err 1>&2& exit /b 3' }
    )
    $parityRuns = @{}
    $env:PK_HARNESS_PARITY = 'set by the script'
    try {
        foreach ($parityPath in 'job', 'fallback') {
            [PkChildProcessJob]::TestUseProcessStart = ($parityPath -eq 'fallback')
            try { $b = Invoke-PkProcessBatch -Commands $parityCommands -MaxConcurrent 2 }
            finally { [PkChildProcessJob]::TestUseProcessStart = $false }
            $rows = @{}
            foreach ($br in $b.Results) { $rows[$br.Command['Name']] = $br }
            $parityRuns[$parityPath] = $rows
        }
    } finally { Remove-Item Env:PK_HARNESS_PARITY }
    $parityDiffs = @()
    foreach ($c in $parityCommands) {
        $a = $parityRuns['job'][$c['Name']]; $f = $parityRuns['fallback'][$c['Name']]
        if ($a.ExitCode -ne $f.ExitCode -or $a.Stdout -cne $f.Stdout -or $a.Stderr -cne $f.Stderr -or [string]$a.StartError -ne [string]$f.StartError) { $parityDiffs += $c['Name'] }
    }
    Test-Assert ($parityDiffs.Count -eq 0) ("exit code, stdout, stderr and start error are the same on both start paths" + $(if ($parityDiffs.Count) { " (differ: " + ($parityDiffs -join ', ') + ")" }))
    $job = $parityRuns['job']
    $av = $job['access violation']
    $expectedArgs = "[-1073741819]`n[two words]`n[say `"hi`"]`n[C:\dir with space\]`n[]`n"
    Test-Assert ($av.ExitCode -eq -1073741819 -and ([string]$av.Stdout).Contains("`nenv=set by the script`n" + $expectedArgs) -and ([string]$av.Stdout).EndsWith($parityUtf8) -and $av.Stderr -eq 'args=5') ("and they're right: the script's environment variable, a quoted argument list, UTF-8 output, stderr and a negative exit code (" + $av.ExitCode + ")")
    Test-Assert ($job['largest exit code'].ExitCode -eq 2147483647 -and ([string]$job['working folder'].Stdout).StartsWith('cwd=' + $PSScriptRoot + "`n") -and $job['cmd'].ExitCode -eq 3 -and ([string]$job['cmd'].Stdout).Trim() -eq 'out' -and ([string]$job['cmd'].Stderr).Trim() -eq 'err') ("the largest exit code, the working folder, and a cmd.exe command's output and exit code (" + $job['largest exit code'].ExitCode + ", " + ([string]$job['working folder'].Stdout).Split("`n")[0] + ")")
    try { [System.IO.File]::Delete($parityExe) } catch { }   # temp file only; best effort
}
Write-Host ""
}

# ==============================================================================
if (Test-HarnessSection 'AS' "a callback that throws while programs run") {
# A callback that throws: the exception comes out, every program is killed, and
# a shared budget gets its slots back. Each case throws once a long ping (-n 53)
# runs.
function Get-HarnessMarkedPings {
    return ,@(Get-CimInstance Win32_Process -Filter "Name='PING.EXE'" | Where-Object { [string]$_.CommandLine -like '* -n 53 *' })
}
$throwBudget = [System.Threading.SemaphoreSlim]::new(2, 2)
foreach ($throwName in 'PollCallback', 'GroupCompleteCallback', 'JobBuilder', 'GroupProvider', 'GroupReleaseCheck') {
    Reset-Harness
    $st = @{ Calls = 0; Thrown = $false; Long = @{ FilePath = $pingExe; Arguments = '-n 53 127.0.0.1'; TimeoutSeconds = 20 } }   # the time limit only bounds a case that never throws
    $p = @{
        MaxConcurrent = $throwBudget
        MaxQueueAhead = 2
        GroupProvider = { if ($st.Calls -ge 6) { return $null }; $st.Calls++; if ($st.Calls -eq 1) { return 'long' }; return 'quick' }.GetNewClosure()
        JobBuilder    = { param($g) if ($g -eq 'long') { return $st.Long }; return @{ FilePath = $cmdExe; Arguments = '/d /c exit 0' } }.GetNewClosure()
        JobFinalize   = { param($job, $q) $null = Complete-PkProcess -Job $job }
    }
    switch ($throwName) {
        'PollCallback' {
            $p['PollCallback'] = { param($running) if ($null -ne $st.Long['Proc'] -and -not $st.Long['Proc'].HasExited) { $st.Thrown = $true; throw 'pk-test: PollCallback' } }.GetNewClosure()
        }
        'GroupCompleteCallback' {
            $p['GroupCompleteCallback'] = { param($g) if ($null -ne $st.Long['Proc'] -and -not $st.Long['Proc'].HasExited) { $st.Thrown = $true; throw 'pk-test: GroupCompleteCallback' } }.GetNewClosure()
        }
        'JobBuilder' {
            $p['JobBuilder'] = { param($g) if ($g -eq 'long') { return $st.Long }; if ($null -ne $st.Long['Proc'] -and -not $st.Long['Proc'].HasExited) { $st.Thrown = $true; throw 'pk-test: JobBuilder' }; return @{ FilePath = $cmdExe; Arguments = '/d /c exit 0' } }.GetNewClosure()
        }
        'GroupProvider' {
            $p['GroupProvider'] = { if ($st.Calls -ge 6) { return $null }; $st.Calls++; if ($st.Calls -eq 1) { return 'long' }; if ($null -ne $st.Long['Proc'] -and -not $st.Long['Proc'].HasExited) { $st.Thrown = $true; throw 'pk-test: GroupProvider' }; return 'quick' }.GetNewClosure()
        }
        'GroupReleaseCheck' {
            $p['JobBuilder'] = { param($g) if ($g -eq 'long') { return $st.Long }; return @() }.GetNewClosure()
            $p['GroupReleaseCheck'] = { param($g) if ($null -ne $st.Long['Proc'] -and -not $st.Long['Proc'].HasExited) { $st.Thrown = $true; throw 'pk-test: GroupReleaseCheck' }; return $false }.GetNewClosure()
        }
    }
    $throwError = $null
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    try { $null = Invoke-PkProcessDispatch @p } catch { $throwError = [string]$_ }
    $sw.Stop()
    $throwLeft = Get-HarnessMarkedPings
    for ($t = 0; $t -lt 20 -and $throwLeft.Count -gt 0; $t++) { Start-Sleep -Milliseconds 100; $throwLeft = Get-HarnessMarkedPings }
    foreach ($l in $throwLeft) { Stop-Process -Id $l.ProcessId -Force -ErrorAction SilentlyContinue }
    $throwSlots = $throwBudget.CurrentCount
    if ($throwSlots -lt 2) { $null = $throwBudget.Release(2 - $throwSlots) }   # a throw can leave slots taken; put them back so the next case starts full
    Test-Assert ($st.Thrown -and $throwError -like ('*pk-test: ' + $throwName + '*') -and $throwLeft.Count -eq 0 -and $throwSlots -eq 2 -and $sw.Elapsed.TotalSeconds -lt 15) ("dispatcher: -" + $throwName + " throwing while a program runs: the exception comes out, nothing is left running, the shared budget gets its slots back (threw while running: " + $st.Thrown + ", error: " + $throwError + ", left running: " + $throwLeft.Count + ", slots: " + $throwSlots + " of 2, " + [math]::Round($sw.Elapsed.TotalSeconds, 1) + "s)")
}
$throwBudget.Dispose()

# The runspace engine: a throwing -ResultHandler, -PollCallback or
# -NextJobProvider stops the run and its workers and lets the exception out.
# Each throws once two workers run.
$rsWorker = {
    param([int]$Id, [int]$Ms, $Seen)
    $Seen[$Id] = 'started'
    $w = [System.Diagnostics.Stopwatch]::StartNew()
    while ($w.ElapsedMilliseconds -lt $Ms) { [System.Threading.Thread]::Sleep(25) }
    $Seen[$Id] = 'done'
    return $Id
}
$rsWaitRunning = {
    param($Seen)
    $w = [System.Diagnostics.Stopwatch]::StartNew()
    while (@($Seen.Values | Where-Object { $_ -eq 'started' }).Count -lt 2 -and $w.ElapsedMilliseconds -lt 3000) { Start-Sleep -Milliseconds 10 }
    return @($Seen.Values | Where-Object { $_ -eq 'started' }).Count
}
$rsBaseline = @(Get-Runspace).Count
foreach ($rsName in 'ResultHandler', 'PollCallback', 'NextJobProvider') {
    Reset-Harness
    $seen = [System.Collections.Concurrent.ConcurrentDictionary[int, string]]::new()
    $st = @{ Calls = 0; Running = -1 }
    $p = @{ WorkerScript = $rsWorker; MaxConcurrent = 3 }
    switch ($rsName) {
        'ResultHandler' {
            # Job 1 returns at once, while jobs 2 and 3 run on.
            $p['JobParams'] = @(@{ Id = 1; Ms = 0; Seen = $seen }, @{ Id = 2; Ms = 10000; Seen = $seen }, @{ Id = 3; Ms = 10000; Seen = $seen })
            $p['ResultHandler'] = { param($r) $st.Running = & $rsWaitRunning $seen; throw 'pk-test: ResultHandler' }.GetNewClosure()
        }
        'PollCallback' {
            $p['JobParams'] = @(@{ Id = 2; Ms = 10000; Seen = $seen }, @{ Id = 3; Ms = 10000; Seen = $seen })
            $p['PollCallback'] = { $st.Running = & $rsWaitRunning $seen; throw 'pk-test: PollCallback' }.GetNewClosure()
        }
        'NextJobProvider' {
            $p['NextJobProvider'] = { $st.Calls++; if ($st.Calls -le 2) { return @{ Id = $st.Calls + 1; Ms = 10000; Seen = $seen } }; $st.Running = & $rsWaitRunning $seen; throw 'pk-test: NextJobProvider' }.GetNewClosure()
        }
    }
    $rsError = $null
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    try { $null = Invoke-PkRunspaceBatch @p } catch { $rsError = [string]$_ }
    $sw.Stop()
    # The pool closes in the background once the stopped workers have ended.
    for ($t = 0; $t -lt 60 -and @(Get-Runspace).Count -gt $rsBaseline; $t++) { Start-Sleep -Milliseconds 50 }
    $rsLeft = @(Get-Runspace).Count - $rsBaseline
    Test-Assert ($rsError -like ('*pk-test: ' + $rsName + '*') -and $st.Running -eq 2 -and $rsLeft -le 0 -and $sw.Elapsed.TotalSeconds -lt 8) ("runspace jobs: -" + $rsName + " throwing while 2 workers run stops the run: the exception comes out and the workers' runspaces close (error: " + $rsError + ", workers running at the throw: " + $st.Running + ", runspaces left: " + $rsLeft + ", " + [math]::Round($sw.Elapsed.TotalSeconds, 1) + "s)")
}
Write-Host ""
}

# ==============================================================================
if (Test-HarnessSection 'AT' "a stray value next to a callback's answer") {
# A value a callback lets out before its answer (an ArrayList.Add index, say)
# reaches the kit together with the answer, as one array. Each callback below
# leaks one; the kit must still read the answer it meant.

# -GroupReleaseCheck: a value it leaks ($rcLog.Add($g)) must not release the
# group; its answer still decides. Only zero-job groups are held, and with
# -MaxQueueAhead 1 the next group is pulled only once the held one is released,
# on the third check.
Reset-Harness
$rc = @{ Given = 0; Checks = 0; PulledAfter = -1 }
$rcLog = [System.Collections.ArrayList]::new()
$rcRun = Invoke-PkProcessDispatch -MaxConcurrent 1 -MaxQueueAhead 1 `
    -GroupProvider { if ($rc.Given -ge 2) { return $null }; $rc.Given++; if ($rc.Given -eq 2) { $rc.PulledAfter = $rc.Checks }; return ('g' + $rc.Given) }.GetNewClosure() `
    -JobBuilder { param($g) return @() } `
    -JobFinalize { param($job, $pending) } `
    -GroupReleaseCheck { param($g) if ($g -ne 'g1') { return $true }; $rc.Checks++; $rcLog.Add($g); return ($rc.Checks -ge 3) }.GetNewClosure()
Test-Assert ($rc.PulledAfter -eq 3 -and $rcRun.GroupResults.Count -eq 2) ("a stray value from -GroupReleaseCheck doesn't release a held group: only its last value counts (next group pulled after check " + $rc.PulledAfter + " of 3)")

# -GroupProvider: `$log.Add('end'); return $null` reaches the dispatcher as
# @(<index>, $null). That's the end, with a warning, not one more group
# (which asked again forever). A runaway is cut off after 10 calls.
Reset-Harness
$gp = @{ Given = 0; Calls = 0 }
$gpLog = [System.Collections.ArrayList]::new()
$gpError = $null
try {
    $gpRun = Invoke-PkProcessDispatch -MaxConcurrent 1 `
        -GroupProvider { $gp.Calls++; if ($gp.Calls -gt 10) { throw 'pk-test: runaway -GroupProvider' }; if ($gp.Given -ge 2) { $gpLog.Add('end'); return $null }; $gp.Given++; return ('g' + $gp.Given) }.GetNewClosure() `
        -JobBuilder { param($g) return @{ FilePath = $cmdExe; Arguments = '/d /c exit 0' } }.GetNewClosure() `
        -JobFinalize { param($job, $pending) $null = Complete-PkProcess -Job $job }
} catch { $gpError = [string]$_ }
$gpGroups = ''
if ($null -eq $gpError) { $gpGroups = (@($gpRun.GroupResults | ForEach-Object { [string]$_.GroupInfo }) -join ',') }
$gpWarned = @($script:messages | Where-Object { $_.Message -like '*-GroupProvider*' -and $_.Level -eq 'Warn' }).Count
Test-Assert ($null -eq $gpError -and $gpGroups -eq 'g1,g2' -and $gp.Calls -eq 3 -and $gpWarned -eq 1) ("output ending in `$null from -GroupProvider ends the groups, with a warning (groups: " + $gpGroups + ", calls: " + $gp.Calls + ", warnings: " + $gpWarned + ", error: " + $gpError + ")")

# A list as one group, written as the README shows it.
Reset-Harness
$gl = @{ Given = $false }
$glSeen = [System.Collections.Generic.List[object]]::new()
$null = Invoke-PkProcessDispatch -MaxConcurrent 1 `
    -GroupProvider { if ($gl.Given) { return $null }; $gl.Given = $true; return ,@('a', 'b', 'c') }.GetNewClosure() `
    -JobBuilder { param($g) $glSeen.Add($g); return @() }.GetNewClosure() `
    -JobFinalize { param($job, $pending) }
Test-Assert ($glSeen.Count -eq 1 -and $glSeen[0] -is [array] -and ($glSeen[0] -join ',') -eq 'a,b,c' -and $script:messages.Count -eq 0) ("-GroupProvider returning ,@('a', 'b', 'c') gives one group holding the list, without a warning (" + $glSeen.Count + " group(s))")

# -GroupProvider outputting several values in one call: one group, with one
# warning. One value, $null, nothing and a list returned with a comma aren't
# warned about.
$gvCases = [ordered]@{
    'one value'                   = @{ Provider = { if ($gv.Calls++ -ge 2) { return $null }; return ('g' + $gv.Calls) }; Groups = 'g1|g2'; Count = 0 }
    '$null'                       = @{ Provider = { return $null }; Groups = ''; Count = 0 }
    'nothing'                     = @{ Provider = { }; Groups = ''; Count = 0 }
    'a list with the comma'       = @{ Provider = { if ($gv.Calls++ -ge 2) { return $null }; return ,@('a', 'b') }; Groups = '[a,b]|[a,b]'; Count = 0 }
    'a one-item list, comma'      = @{ Provider = { if ($gv.Calls++ -ge 2) { return $null }; return ,@('a') }; Groups = '[a]|[a]'; Count = 0 }
    'a stray value and the group' = @{ Provider = { if ($gv.Calls++ -ge 2) { return $null }; $gv.Log.Add('x'); return ('g' + $gv.Calls) }; Groups = '[0,g1]|[1,g2]'; Count = 2 }
    'a list without the comma'    = @{ Provider = { if ($gv.Calls++ -ge 2) { return $null }; return @('a', 'b', 'c') }; Groups = '[a,b,c]|[a,b,c]'; Count = 3 }
}
foreach ($gvName in $gvCases.Keys) {
    Reset-Harness
    $gvCase = $gvCases[$gvName]
    $gv = @{ Calls = 0; Log = [System.Collections.ArrayList]::new() }
    $gvSeen = [System.Collections.Generic.List[string]]::new()
    $null = Invoke-PkProcessDispatch -MaxConcurrent 1 -GroupProvider $gvCase.Provider.GetNewClosure() `
        -JobBuilder { param($g) if ($g -is [array]) { $gvSeen.Add('[' + ($g -join ',') + ']') } else { $gvSeen.Add([string]$g) }; return @() }.GetNewClosure() `
        -JobFinalize { param($job, $pending) }
    $gvWarnings = @($script:messages | Where-Object { $_.Level -eq 'Warn' })
    $gvText = ($gvWarnings | ForEach-Object { $_.Message }) -join ' / '
    $gvOk = (($gvSeen -join '|') -eq $gvCase.Groups)
    if ($gvCase.Count -eq 0) { $gvOk = $gvOk -and $gvWarnings.Count -eq 0 }
    else { $gvOk = $gvOk -and $gvWarnings.Count -eq 1 -and $gvText -like ('*-GroupProvider output ' + $gvCase.Count + ' values*') -and $gvText -like '*$null = ...*' -and $gvText -like '*return ,$list*' }
    Test-Assert $gvOk ("-GroupProvider giving " + $gvName + ": groups " + ($gvSeen -join '|') + ", " + $gvWarnings.Count + " warning(s)" + $(if ($gvText) { ': ' + $gvText }))
}

# A group value keeps what PowerShell added to it: a note property on a string.
Reset-Harness
$gn = @{ Given = $false; Tag = 'not seen' }
$null = Invoke-PkProcessDispatch -MaxConcurrent 1 `
    -GroupProvider { if ($gn.Given) { return $null }; $gn.Given = $true; return ('a' | Add-Member -NotePropertyName Tag -NotePropertyValue 'pk-tag' -PassThru) }.GetNewClosure() `
    -JobBuilder { param($g) $gn.Tag = [string]$g.Tag; return @() }.GetNewClosure() `
    -JobFinalize { param($job, $pending) }
Test-Assert ($gn.Tag -eq 'pk-tag') ("a group value keeps a note property PowerShell added to it (Tag: " + $gn.Tag + ")")

# -NextJobProvider: only the last value decides. Two hashtables run the
# second, with a warning about the first; a hashtable let out before
# `return $null` isn't run: the run ends, with a warning.
foreach ($njCase in 'two jobs', 'job then null') {
    Reset-Harness
    $nj = @{ Calls = 0 }
    $njRan = [System.Collections.Generic.List[int]]::new()
    $njProvider = { $nj.Calls++; if ($nj.Calls -gt 1) { return $null }; @{ Id = 1 }; return @{ Id = 2 } }.GetNewClosure()
    # A second call would give job 3; it must never come, since the first call's
    # last value, $null, ends the run.
    if ($njCase -eq 'job then null') { $njProvider = { $nj.Calls++; if ($nj.Calls -gt 2) { return $null }; if ($nj.Calls -eq 2) { return @{ Id = 3 } }; @{ Id = 1 }; return $null }.GetNewClosure() }
    $null = Invoke-PkRunspaceBatch -WorkerScript { param([int]$Id) $Id } -NextJobProvider $njProvider -MaxConcurrent 1 -ResultHandler { param($r) $njRan.Add($r) }.GetNewClosure()
    $njWarned = @($script:messages | Where-Object { $_.Message -like '*-NextJobProvider*' -and $_.Level -eq 'Warn' }).Count
    $njExpected = '2'
    if ($njCase -eq 'job then null') { $njExpected = '' }
    Test-Assert (($njRan -join ',') -eq $njExpected -and $nj.Calls -eq (2 - [int]($njCase -eq 'job then null')) -and $njWarned -eq 1) ("-NextJobProvider, " + $njCase + ": only the last value counts, the other is warned about (ran: [" + ($njRan -join ',') + "], calls: " + $nj.Calls + ", warnings: " + $njWarned + ")")
}
Write-Host ""
}

# ==============================================================================
if (Test-HarnessSection 'AU' "time limits that can't work are refused up front") {
# NaN, +Infinity and negative waits must be refused before anything starts,
# naming the command and parameter. 0 is still taken: no limit, or don't wait.
Reset-Harness
$tlJob = @{ FilePath = $cmdExe; Arguments = '/d /c exit 0' }
$tlDispatch = @{
    MaxConcurrent = 1
    GroupProvider = { return $null }
    JobBuilder    = { param($g) return @() }
    JobFinalize   = { param($job, $pending) }
}
$tlCases = [ordered]@{
    'Invoke-PkProcessBatch -TimeoutSeconds NaN'          = @{ Expect = 'Invoke-PkProcessBatch: -TimeoutSeconds'; Run = { $null = Invoke-PkProcessBatch -Commands @($tlJob) -TimeoutSeconds ([double]::NaN) } }
    'Invoke-PkProcessBatch -TimeoutSeconds Infinity'     = @{ Expect = 'Invoke-PkProcessBatch: -TimeoutSeconds'; Run = { $null = Invoke-PkProcessBatch -Commands @($tlJob) -TimeoutSeconds ([double]::PositiveInfinity) } }
    'Invoke-PkProcessDispatch -TimeoutSeconds NaN'       = @{ Expect = 'Invoke-PkProcessDispatch: -TimeoutSeconds'; Run = { $null = Invoke-PkProcessDispatch @tlDispatch -TimeoutSeconds ([double]::NaN) } }
    'Invoke-PkProcessDispatch -TimeoutSeconds Infinity'  = @{ Expect = 'Invoke-PkProcessDispatch: -TimeoutSeconds'; Run = { $null = Invoke-PkProcessDispatch @tlDispatch -TimeoutSeconds ([double]::PositiveInfinity) } }
    'Invoke-PkProcessBatch -AbortTimeoutSeconds -5'      = @{ Expect = 'Invoke-PkProcessBatch: -AbortTimeoutSeconds'; Run = { $null = Invoke-PkProcessBatch -Commands @($tlJob) -AbortTimeoutSeconds -5 } }
    'Invoke-PkProcessDispatch -AbortTimeoutSeconds -5'   = @{ Expect = 'Invoke-PkProcessDispatch: -AbortTimeoutSeconds'; Run = { $null = Invoke-PkProcessDispatch @tlDispatch -AbortTimeoutSeconds -5 } }
    'Invoke-PkRunspaceBatch -AbortTimeoutSeconds -5'      = @{ Expect = 'Invoke-PkRunspaceBatch: -AbortTimeoutSeconds'; Run = { $null = Invoke-PkRunspaceBatch -WorkerScript { param($Id) $Id } -JobParams @(@{ Id = 1 }) -MaxConcurrent 1 -AbortTimeoutSeconds -5 } }
    'Invoke-PkProcessWithTimeout -StreamTimeoutMs -1'    = @{ Expect = 'Invoke-PkProcessWithTimeout: -StreamTimeoutMs'; Run = { $null = Invoke-PkProcessWithTimeout -FilePath $cmdExe -Arguments '/d /c exit 0' -StreamTimeoutMs -1 } }
    'Complete-PkProcess -StreamTimeoutMs -1'             = @{ Expect = 'Complete-PkProcess: -StreamTimeoutMs'; Started = $true; Run = { param($s) $null = Complete-PkProcess $s -StreamTimeoutMs -1 } }
    'Wait-PkProcess -TimeoutMs -1'                       = @{ Expect = 'Wait-PkProcess: -TimeoutMs'; Started = $true; Run = { param($s) $null = Wait-PkProcess -Process $s['Proc'] -TimeoutMs -1 } }
}
foreach ($tlName in $tlCases.Keys) {
    $tlCase = $tlCases[$tlName]
    $tlError = $null
    $tlStarted = $null
    if ($tlCase.ContainsKey('Started')) { $tlStarted = Start-PkProcess -FilePath $cmdExe -Arguments '/d /c exit 0' }
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    try { & $tlCase.Run $tlStarted } catch { $tlError = $_.ToString() }
    $sw.Stop()
    if ($null -ne $tlStarted) { $null = Complete-PkProcess $tlStarted -Dispose }
    Test-Assert ($null -ne $tlError -and $tlError.StartsWith($tlCase.Expect + ' must be') -and $sw.Elapsed.TotalSeconds -lt 2) ($tlName + " is refused up front with a clear message (error: " + $tlError + ")")
}
# 0 is still taken for the waits below: don't wait at all.
$s = Start-PkProcess -FilePath $cmdExe -Arguments '/d /c exit 0'
$tlZero = $null
try {
    $null = Wait-PkProcess -Process $s['Proc'] -TimeoutMs 0
    $null = Wait-PkProcess -Process $s['Proc'] -TimeoutMs 5000
    $null = Complete-PkProcess $s -StreamTimeoutMs 0 -Dispose
    $null = Invoke-PkProcessBatch -Commands @($tlJob) -AbortTimeoutSeconds 0 -TimeoutSeconds 0
    $null = Invoke-PkRunspaceBatch -WorkerScript { param($Id) $Id } -JobParams @(@{ Id = 1 }) -MaxConcurrent 1 -AbortTimeoutSeconds 0
} catch { $tlZero = $_.ToString() }
Test-Assert ($null -eq $tlZero) ("0 is still accepted for -TimeoutMs, -StreamTimeoutMs, -AbortTimeoutSeconds and -TimeoutSeconds (error: " + $tlZero + ")")
Write-Host ""
}

# ==============================================================================
if (Test-HarnessSection 'AV' "the tree kill with many programs, or a taskkill that hangs") {
# The tree kill's core through its test parameters: a shorter argument limit
# (one taskkill line per few thousand programs), a shorter wait, and a stand-in
# taskkill that logs and can hang.
$tkKit = Get-Module ParallelKit
$tkIds = [int[]](1000000..1002999)
$tkLimit = 32000 - (Join-Path $env:SystemRoot 'System32\taskkill.exe').Length
$tkLists = $null
try { $tkLists = & $tkKit Split-PkTaskkillArgumentList -Ids $tkIds -MaxLength $tkLimit } catch { $tkLists = @() }   # assigned, not wrapped: the list stays whole, so .Count below counts command lines
$tkSeen = @{}
$tkTooLong = 0
foreach ($line in $tkLists) {
    if ($line.Length -gt $tkLimit -or -not $line.StartsWith('/T /F /PID ')) { $tkTooLong++ }
    foreach ($m in [regex]::Matches($line, '/PID (\d+)')) { $tkSeen[$m.Groups[1].Value] = 1 + [int]$tkSeen[$m.Groups[1].Value] }
}
$tkOnce = @($tkIds | Where-Object { $tkSeen[[string]$_] -eq 1 }).Count
Test-Assert ($tkLists.Count -ge 2 -and $tkTooLong -eq 0 -and $tkOnce -eq 3000 -and $tkSeen.Count -eq 3000) ("3,000 programs are split across " + $tkLists.Count + " taskkill command lines, each under the limit, every PID exactly once")

$tkExe = Join-Path $env:TEMP ("pk-faketaskkill-" + [guid]::NewGuid().ToString("N") + ".exe")
$tkSrc = [System.IO.Path]::ChangeExtension($tkExe, '.cs')
[System.IO.File]::WriteAllText($tkSrc, @'
public static class PkFakeTaskkill {
    public static int Main(string[] args) {
        string log = System.Environment.GetEnvironmentVariable("PK_FAKE_TASKKILL_LOG");
        if (!string.IsNullOrEmpty(log)) { System.IO.File.AppendAllText(log, string.Join(" ", args) + "\n"); }
        if (System.Environment.GetEnvironmentVariable("PK_FAKE_TASKKILL_MODE") == "hang") { System.Threading.Thread.Sleep(60000); }
        return 1;
    }
}
'@)
$csc = $null
try { $csc = Invoke-PkProcessWithTimeout -FilePath $cscExe -Arguments (ConvertTo-PkArgumentString @('/nologo', ('/out:' + $tkExe), $tkSrc)) } catch { Write-Host "  csc.exe failed to run: $_" }
[System.IO.File]::Delete($tkSrc)
$compiled = ($null -ne $csc -and $csc.ExitCode -eq 0 -and [System.IO.File]::Exists($tkExe))
Test-Assert $compiled "the stand-in taskkill compiles"
if ($compiled) {
    $tkLog = [System.IO.Path]::ChangeExtension($tkExe, '.log')
    $env:PK_FAKE_TASKKILL_LOG = $tkLog
    # These test the taskkill path: no tree jobs.
    [PkChildProcessJob]::TestNoTreeJob = $true
    try {
        # Five programs, an argument limit that fits two PIDs: several
        # taskkill calls, each under the limit. The stand-in fails, so the
        # fallback kills the programs.
        $tkProcs = @(1..5 | ForEach-Object { (Start-PkProcess -FilePath $pingExe -Arguments '-n 30 127.0.0.1')['Proc'] })
        $null = & $tkKit Stop-PkProcessTreeCore -Process $tkProcs -TaskkillPath $tkExe -MaxArgumentLength 30
        $tkLines = @()
        if ([System.IO.File]::Exists($tkLog)) { $tkLines = @([System.IO.File]::ReadAllLines($tkLog) | Where-Object { $_ }) }
        $tkLogged = @($tkProcs | Where-Object { $p = $_; @($tkLines | Where-Object { $_ -match ('/PID ' + $p.Id + '(\s|$)') }).Count -eq 1 }).Count
        $tkLongest = 0; foreach ($l in $tkLines) { $tkLongest = [Math]::Max($tkLongest, $l.Length) }
        $tkDead = @($tkProcs | Where-Object { $_.WaitForExit(5000) }).Count
        Test-Assert ($tkLines.Count -ge 3 -and $tkLongest -le 30 -and $tkLogged -eq 5 -and $tkDead -eq 5) ("past the argument limit the PIDs go to several taskkill calls, each under it (" + $tkLines.Count + " calls, longest " + $tkLongest + " chars, " + $tkLogged + " of 5 PIDs passed once, " + $tkDead + " of 5 killed)")
        foreach ($p in $tkProcs) { $p.Dispose() }

        # A taskkill that hangs is killed after its wait, and the fallback runs.
        $env:PK_FAKE_TASKKILL_MODE = 'hang'
        $tkProcs = @(1..2 | ForEach-Object { (Start-PkProcess -FilePath $pingExe -Arguments '-n 30 127.0.0.1')['Proc'] })
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $null = & $tkKit Stop-PkProcessTreeCore -Process $tkProcs -TaskkillWaitMs 500 -TaskkillPath $tkExe
        $sw.Stop()
        $tkHung = @(Get-CimInstance Win32_Process -Filter "Name='$([System.IO.Path]::GetFileName($tkExe))'")
        $tkDead = @($tkProcs | Where-Object { $_.WaitForExit(5000) }).Count
        Test-Assert ($tkHung.Count -eq 0 -and $tkDead -eq 2 -and $sw.Elapsed.TotalSeconds -lt 5) ("a taskkill still running after its wait is killed, and the programs are killed anyway (" + $tkHung.Count + " stand-in(s) left running, " + $tkDead + " of 2 killed, " + [math]::Round($sw.Elapsed.TotalSeconds, 1) + "s)")
        foreach ($h in $tkHung) { Stop-Process -Id $h.ProcessId -Force -ErrorAction SilentlyContinue }
        foreach ($p in $tkProcs) { $p.Dispose() }
    } finally {
        [PkChildProcessJob]::TestNoTreeJob = $false
        Remove-Item Env:PK_FAKE_TASKKILL_LOG, Env:PK_FAKE_TASKKILL_MODE -ErrorAction SilentlyContinue
        try { [System.IO.File]::Delete($tkLog) } catch { }   # temp file only; best effort
    }
    # The stand-in can take a moment to let go of its file after it's killed.
    for ($t = 0; $t -lt 20 -and [System.IO.File]::Exists($tkExe); $t++) {
        try { [System.IO.File]::Delete($tkExe) } catch { Start-Sleep -Milliseconds 100 }   # still held by the process just killed: try again
    }
}

# The real taskkill, one PID per call: each call still kills the whole tree.
# Without tree jobs, so the kill goes to taskkill.
[PkChildProcessJob]::TestNoTreeJob = $true
try { $tkStarted = @(1..3 | ForEach-Object { Start-PkProcess -FilePath $cmdExe -Arguments '/d /c ping -n 30 127.0.0.1 >nul' }) } finally { [PkChildProcessJob]::TestNoTreeJob = $false }
$tkPings = @()
foreach ($s in $tkStarted) {
    $p = $null
    for ($t = 0; $t -lt 80 -and -not $p; $t++) {
        $p = Get-CimInstance Win32_Process -Filter ("ParentProcessId=" + $s['Proc'].Id + " AND Name='PING.EXE'")
        if (-not $p) { Start-Sleep -Milliseconds 25 }
    }
    if ($p) { $tkPings += [int]@($p)[0].ProcessId }
}
$tkKilled = & $tkKit Stop-PkProcessTreeCore -Process @($tkStarted | ForEach-Object { $_['Proc'] }) -MaxArgumentLength 22
$tkLeft = $tkPings
for ($t = 0; $t -lt 30 -and $tkLeft.Count -gt 0; $t++) {
    Start-Sleep -Milliseconds 100
    $tkLeft = @($tkLeft | Where-Object { Get-Process -Id $_ -ErrorAction SilentlyContinue })
}
foreach ($id in $tkLeft) { Stop-Process -Id $id -Force -ErrorAction SilentlyContinue }
foreach ($s in $tkStarted) { $null = Complete-PkProcess $s -Dispose }
Test-Assert ($tkKilled -and $tkPings.Count -eq 3 -and $tkLeft.Count -eq 0) ("with one PID per taskkill call, every program's children are still killed (" + $tkPings.Count + " children seen, " + $tkLeft.Count + " left running)")
Write-Host ""
}

# ==============================================================================
if (Test-HarnessSection 'AW' "when a program can't be created in the Job Object") {
# A start whose setup inside the Job Object fails falls back to Process.Start,
# then adds the program to the job, with one warning; TestUseProcessStart, the
# harness's switch to that path, doesn't warn.
Reset-Harness
$fbReset = [PkChildProcessJob].GetMethod('TestResetFallbackWarning')
if ($null -ne $fbReset) { $null = $fbReset.Invoke($null, @()) }
$fbOk = @(); $fbError = $null
[PkChildProcessJob]::TestFailSetup = $true
try {
    foreach ($i in 1..2) {
        $s = Start-PkProcess -FilePath $cmdExe -Arguments '/d /c ping -n 2 127.0.0.1 >nul& exit /b 3'
        $fbInJob = [PkHarnessJobProbe]::InJob($s['Proc'].Id, $jobHandle)
        $r = Complete-PkProcess $s -Dispose
        $fbOk += ($r.ExitCode -eq 3 -and $fbInJob -ne $false)
    }
} catch { $fbError = [string]$_ } finally { [PkChildProcessJob]::TestFailSetup = $false }
Test-Assert ($null -eq $fbError -and ($fbOk -join ',') -eq 'True,True') ("a start whose setup fails falls back to Process.Start, still in the Job Object (results: " + ($fbOk -join ',') + ", error: " + $fbError + ")")
$fbWarnings = @($script:messages | Where-Object { $_.Level -eq 'Warn' -and $_.Message -like '*Process.Start*' })
Test-Assert ($fbWarnings.Count -eq 1 -and $fbWarnings[0].Message -like '*straight away*') ("and warns once, saying what it costs (" + $fbWarnings.Count + " warning(s))")
Reset-Harness
if ($null -ne $fbReset) { $null = $fbReset.Invoke($null, @()) }
[PkChildProcessJob]::TestUseProcessStart = $true
try { $null = Complete-PkProcess (Start-PkProcess -FilePath $cmdExe -Arguments '/d /c exit 0') -Dispose } finally { [PkChildProcessJob]::TestUseProcessStart = $false }
Test-Assert (@($script:messages | Where-Object { $_.Level -eq 'Warn' }).Count -eq 0) "the harness's switch to Process.Start doesn't warn"

# A program whose output readers can't be built isn't left running untracked:
# the start fails and the program is ended.
[PkChildProcessJob]::TestFailReaders = $true
$rdError = $null
try { $null = Start-PkProcess -FilePath $pingExe -Arguments '-n 59 127.0.0.1' } catch { $rdError = [string]$_ } finally { [PkChildProcessJob]::TestFailReaders = $false }
$rdLeft = @(Get-CimInstance Win32_Process -Filter "Name='PING.EXE'" | Where-Object { [string]$_.CommandLine -like '* -n 59 *' })
foreach ($l in $rdLeft) { Stop-Process -Id $l.ProcessId -Force -ErrorAction SilentlyContinue }
Test-Assert ($rdError -like '*could not start*' -and $rdLeft.Count -eq 0) ("a program whose output readers fail to build is ended and the start reported as failed (" + $rdLeft.Count + " left running, error: " + $rdError + ")")

# Nor is one whose readers can't start once it runs (no thread to be had): on
# both start paths and through the batch, whichever reader fails, the start
# fails and the program and what it started are ended. Each case's ping has its
# own -w, to find it.
$rsW = 4240
foreach ($rsPath in 'CreatedInJob', 'Process.Start', 'batch') {
    foreach ($rsAfter in 0, 1) {
        if ($rsPath -eq 'batch' -and $rsAfter -eq 0) { continue }
        $rsW++
        # On the Process.Start path a child started at once can escape the job
        # (README Limits, AddedToJob), so there the ping, found by its -w
        # number, starts a second later.
        $rsArgs = '/d /c ping -n 30 -w ' + $rsW + ' 127.0.0.1 >nul'
        $rsDelayMs = 0
        if ($rsPath -eq 'Process.Start') { $rsArgs = '/d /c ping -n 2 127.0.0.1 >nul & ping -n 30 -w ' + $rsW + ' 127.0.0.1 >nul'; $rsDelayMs = 2500 }
        $rsError = $null
        [PkChildProcessJob]::TestUseProcessStart = ($rsPath -eq 'Process.Start')
        [PkStreamReadTask]::TestFailRunAfter = $rsAfter
        [PkStreamReadTask]::TestFailRunDelayMs = $rsDelayMs
        try {
            if ($rsPath -eq 'batch') { $rsError = [string](Invoke-PkProcessBatch -Commands @(@{ FilePath = $cmdExe; Arguments = $rsArgs })).Results[0].StartError }
            else { $null = Start-PkProcess -FilePath $cmdExe -Arguments $rsArgs }
        } catch { $rsError = [string]$_ } finally { [PkStreamReadTask]::TestFailRunAfter = -1; [PkStreamReadTask]::TestFailRunDelayMs = 0; [PkChildProcessJob]::TestUseProcessStart = $false }
        $rsWait = [System.Diagnostics.Stopwatch]::StartNew()
        do {
            $rsLeft = @(Get-CimInstance Win32_Process -Filter "Name='PING.EXE' OR Name='cmd.exe'" | Where-Object { [string]$_.CommandLine -like ('*-w ' + $rsW + ' 127.0.0.1*') })
            if ($rsLeft.Count -eq 0) { break }
            Start-Sleep -Milliseconds 100
        } while ($rsWait.ElapsedMilliseconds -lt 5000)
        foreach ($l in $rsLeft) { Stop-Process -Id $l.ProcessId -Force -ErrorAction SilentlyContinue }
        Test-Assert ($rsError -like '*could not start*' -and $rsLeft.Count -eq 0) ("a program whose " + @('stdout', 'stderr')[$rsAfter] + " reader can't start is ended and the start reported as failed, " + $rsPath + " (" + $rsLeft.Count + " left running, error: " + $rsError + ")")
    }
}

# The same when the program has already exited by the time its failed start is
# undone: its tree job still ends what it left. TestFailRunDelayMs holds the
# failing Run until cmd.exe is gone.
foreach ($rxPath in 'CreatedInJob', 'Process.Start') {
    $rsW++
    $rxArgs = '/d /c start "" /b ping -n 30 -w ' + $rsW + ' 127.0.0.1 >nul'
    $rxDelayMs = 2000
    if ($rxPath -eq 'Process.Start') { $rxArgs = '/d /c ping -n 2 127.0.0.1 >nul & start "" /b ping -n 30 -w ' + $rsW + ' 127.0.0.1 >nul'; $rxDelayMs = 3500 }
    $rxError = $null
    [PkChildProcessJob]::TestUseProcessStart = ($rxPath -eq 'Process.Start')
    [PkStreamReadTask]::TestFailRunAfter = 1
    [PkStreamReadTask]::TestFailRunDelayMs = $rxDelayMs
    try { $null = Start-PkProcess -FilePath $cmdExe -Arguments $rxArgs } catch { $rxError = [string]$_ } finally { [PkStreamReadTask]::TestFailRunAfter = -1; [PkStreamReadTask]::TestFailRunDelayMs = 0; [PkChildProcessJob]::TestUseProcessStart = $false }
    $rxWait = [System.Diagnostics.Stopwatch]::StartNew()
    do {
        $rxLeft = @(Get-CimInstance Win32_Process -Filter "Name='PING.EXE'" | Where-Object { [string]$_.CommandLine -like ('*-w ' + $rsW + ' 127.0.0.1*') })
        if ($rxLeft.Count -eq 0) { break }
        Start-Sleep -Milliseconds 100
    } while ($rxWait.ElapsedMilliseconds -lt 5000)
    foreach ($l in $rxLeft) { Stop-Process -Id $l.ProcessId -Force -ErrorAction SilentlyContinue }
    Test-Assert ($rxError -like '*could not start*' -and $rxLeft.Count -eq 0) ("a program that has exited when its reader fails still has what it started ended, " + $rxPath + " (" + $rxLeft.Count + " left running, error: " + $rxError + ")")
}

# And the dispatcher's own cleanup when a -JobStarter throws after starting a
# program that has since exited.
$rsW++
$dxArgs = '/d /c start "" /b ping -n 30 -w ' + $rsW + ' 127.0.0.1 >nul'
$dxFeed = @{ Given = $false }
$dx = Invoke-PkProcessDispatch -MaxConcurrent 1 -AbortTimeoutSeconds 5 `
    -GroupProvider { if ($dxFeed.Given) { return $null }; $dxFeed.Given = $true; return 'g' }.GetNewClosure() `
    -JobBuilder { param($g) return @(@{ FilePath = $cmdExe; Arguments = $dxArgs }) }.GetNewClosure() `
    -JobStarter { param($job) $s = Start-PkProcess -FilePath $job['FilePath'] -Arguments $job['Arguments']; $job['Proc'] = $s['Proc']; $null = Wait-PkProcess -Process $s['Proc'] -TimeoutMs 10000; throw "the starter failed after starting its program" }.GetNewClosure() `
    -JobFinalize { param($job, $pending) $null = Complete-PkProcess -Job $job }
$dxWait = [System.Diagnostics.Stopwatch]::StartNew()
do {
    $dxLeft = @(Get-CimInstance Win32_Process -Filter "Name='PING.EXE'" | Where-Object { [string]$_.CommandLine -like ('*-w ' + $rsW + ' 127.0.0.1*') })
    if ($dxLeft.Count -eq 0) { break }
    Start-Sleep -Milliseconds 100
} while ($dxWait.ElapsedMilliseconds -lt 5000)
foreach ($l in $dxLeft) { Stop-Process -Id $l.ProcessId -Force -ErrorAction SilentlyContinue }
Test-Assert ($dx.JobStarterFailedCount -eq 1 -and $dxLeft.Count -eq 0) ("dispatch: a -JobStarter that throws after its program exited still has what the program started ended (" + $dxLeft.Count + " left running, " + $dx.JobStarterFailedCount + " start failure(s))")

# When what it left can't be ended (TestFailTerminate, TestNoTreeJob), the
# failure says so; the ping, found by its -w number, is left running and killed
# here.
function Get-HarnessRollbackLeft([int]$Tag) {
    # The tagged pings still running after a moment.
    Start-Sleep -Milliseconds 1000
    return ,@(Get-CimInstance Win32_Process -Filter "Name='PING.EXE'" | Where-Object { [string]$_.CommandLine -like ('*-w ' + $Tag + ' 127.0.0.1*') })
}
foreach ($rxCase in @(@{ Hook = 'TestFailTerminate'; Says = "*Windows wouldn't end its own Job Object, so what it started may still be running*" }, @{ Hook = 'TestNoTreeJob'; Says = '*has no Job Object of its own, so what it started may still be running*' })) {
    $rsW++
    $rxError = $null
    [PkChildProcessJob]::($rxCase.Hook) = $true
    [PkStreamReadTask]::TestFailRunAfter = 1
    [PkStreamReadTask]::TestFailRunDelayMs = 2000
    try { $null = Start-PkProcess -FilePath $cmdExe -Arguments ('/d /c start "" /b ping -n 30 -w ' + $rsW + ' 127.0.0.1 >nul') } catch { $rxError = [string]$_ } finally { [PkStreamReadTask]::TestFailRunAfter = -1; [PkStreamReadTask]::TestFailRunDelayMs = 0; [PkChildProcessJob]::($rxCase.Hook) = $false }
    $rxLeft = Get-HarnessRollbackLeft $rsW
    foreach ($l in $rxLeft) { Stop-Process -Id $l.ProcessId -Force -ErrorAction SilentlyContinue }
    Test-Assert ($rxError -like '*could not start*' -and $rxError -like $rxCase.Says -and $rxError -notlike '*so it was stopped*' -and $rxLeft.Count -eq 1) ("a failed start whose leftovers can't be ended says so (" + $rxCase.Hook + ": " + $rxLeft.Count + " left running, error: " + $rxError + ")")
}
# The same with the program still running: taskkill /T kills it but misses a
# child whose parent has exited (a .cmd that starts the ping and exits).
$rsW++
$rxCmd = Join-Path $env:TEMP ('pk-harness-aw-' + $PID + '.cmd')
[System.IO.File]::WriteAllText($rxCmd, "@start `"`" /b ping -n 30 -w " + $rsW + " 127.0.0.1 >nul`r`n")
$rxError = $null
[PkChildProcessJob]::TestNoTreeJob = $true
[PkStreamReadTask]::TestFailRunAfter = 1
[PkStreamReadTask]::TestFailRunDelayMs = 3000
try { $null = Start-PkProcess -FilePath $cmdExe -Arguments ('/d /c start "" /b cmd /d /c "' + $rxCmd + '" & ping -n 30 127.0.0.1 >nul') } catch { $rxError = [string]$_ } finally { [PkStreamReadTask]::TestFailRunAfter = -1; [PkStreamReadTask]::TestFailRunDelayMs = 0; [PkChildProcessJob]::TestNoTreeJob = $false; Remove-Item -LiteralPath $rxCmd -ErrorAction SilentlyContinue }
$rxLeft = Get-HarnessRollbackLeft $rsW
foreach ($l in $rxLeft) { Stop-Process -Id $l.ProcessId -Force -ErrorAction SilentlyContinue }
Test-Assert ($rxError -like '*could not start*' -and $rxError -like '*was stopped, but it has no Job Object of its own, so what it started may still be running*' -and $rxLeft.Count -eq 1) ("a failed start that kills a program with no tree job says what may still be running (" + $rxLeft.Count + " left running, error: " + $rxError + ")")
Reset-Harness
$rsW++
$dxArgs = '/d /c start "" /b ping -n 30 -w ' + $rsW + ' 127.0.0.1 >nul'
$dxFeed = @{ Given = $false }
[PkChildProcessJob]::TestFailTerminate = $true
try {
    $dx = Invoke-PkProcessDispatch -MaxConcurrent 1 -AbortTimeoutSeconds 5 `
        -GroupProvider { if ($dxFeed.Given) { return $null }; $dxFeed.Given = $true; return 'g' }.GetNewClosure() `
        -JobBuilder { param($g) return @(@{ FilePath = $cmdExe; Arguments = $dxArgs }) }.GetNewClosure() `
        -JobStarter { param($job) $s = Start-PkProcess -FilePath $job['FilePath'] -Arguments $job['Arguments']; $job['Proc'] = $s['Proc']; $null = Wait-PkProcess -Process $s['Proc'] -TimeoutMs 10000; throw "the starter failed after starting its program" }.GetNewClosure() `
        -JobFinalize { param($job, $pending) $null = Complete-PkProcess -Job $job }
} finally { [PkChildProcessJob]::TestFailTerminate = $false }
$dxLeft = Get-HarnessRollbackLeft $rsW
foreach ($l in $dxLeft) { Stop-Process -Id $l.ProcessId -Force -ErrorAction SilentlyContinue }
$dxSaid = @($script:messages | Where-Object { $_.Level -eq 'Error' } | ForEach-Object { $_.Message }) -join ' | '
Test-Assert ($dx.JobStarterFailedCount -eq 1 -and $dxSaid -like "*the starter failed after starting its program. Its program (process *) has ended, but Windows wouldn't end its own Job Object*" -and $dxLeft.Count -eq 1) ("dispatch: and so does a -JobStarter's (" + $dxLeft.Count + " left running, error: " + $dxSaid + ")")

# Initialize-ParallelKit reports the kit's version and how it starts programs.
$ipHeader = [regex]::Match([System.IO.File]::ReadAllText($kitSource), '(?m)^# Version (\d+\.\d+(?:\.\d+)?)\b').Groups[1].Value
$ipError = $null; $ip = $null; $ipAdded = $null
try {
    $ip = Initialize-ParallelKit
    [PkChildProcessJob]::TestUseProcessStart = $true
    try { $ipAdded = (Initialize-ParallelKit).StartMode } finally { [PkChildProcessJob]::TestUseProcessStart = $false }
} catch { $ipError = [string]$_ }
$ipVersion = $null; $ipMode = $null
if ($null -ne $ip -and $null -ne $ip.PSObject.Properties['Version']) { $ipVersion = [string]$ip.Version; $ipMode = $ip.StartMode }
Test-Assert ($ipHeader -ne '' -and $ipVersion -eq $ipHeader) ("Initialize-ParallelKit's Version matches the header's Version line (" + $ipVersion + " vs " + $ipHeader + ")")
Test-Assert ($ipMode -eq 'CreatedInJob' -and $ipAdded -eq 'AddedToJob') ("and its StartMode says how programs start: CreatedInJob normally, AddedToJob without the start lock (" + $ipMode + ", " + $ipAdded + ", error: " + $ipError + ")")
Write-Host ""
}

# ==============================================================================
if (Test-HarnessSection 'AX' "output held open by a leftover child is cut short, not lost") {
# The test program writes out and err, then leaves a copy of itself holding one
# of them open for 3 s, started with a handle list so it inherits only that
# pipe. Modes: stdout, stderr, partial (ends in half a UTF-8 character), split
# (a character in two writes).
$holdExe = Join-Path $env:TEMP ("pk-hold-" + [guid]::NewGuid().ToString("N") + ".exe")
$holdSrc = [System.IO.Path]::ChangeExtension($holdExe, '.cs')
[System.IO.File]::WriteAllText($holdSrc, @'
using System; using System.IO; using System.Runtime.InteropServices; using System.Text;
public static class PkHold {
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)] struct SI { public int cb; public string r, d, t; public int x, y, xs, ys, xc, yc, fill, flags; public short show, r2; public IntPtr r3, hIn, hOut, hErr; }
    [StructLayout(LayoutKind.Sequential)] struct SIEX { public SI si; public IntPtr attr; }
    [StructLayout(LayoutKind.Sequential)] struct PI { public IntPtr hp, ht; public int pid, tid; }
    [DllImport("kernel32.dll")] static extern IntPtr GetStdHandle(int n);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool InitializeProcThreadAttributeList(IntPtr l, int c, int f, ref IntPtr s);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool UpdateProcThreadAttribute(IntPtr l, uint f, IntPtr a, IntPtr v, IntPtr s, IntPtr p, IntPtr r);
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)] static extern bool CreateProcess(string app, StringBuilder cmd, IntPtr pa, IntPtr ta, bool inherit, uint flags, IntPtr env, string dir, ref SIEX si, out PI pi);
    [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr h);
    static void Write(Stream s, byte[] b) { s.Write(b, 0, b.Length); s.Flush(); }
    public static int Main(string[] args) {
        string mode = args[0];
        if (mode == "sleep") { System.Threading.Thread.Sleep(3000); return 0; }
        Stream o = Console.OpenStandardOutput(), e = Console.OpenStandardError();
        byte[] text = Encoding.ASCII.GetBytes("out");
        if (mode == "partial" || mode == "split") { text = new byte[] { 0x63, 0x61, 0x66, 0xC3 }; }
        Write(o, text);
        Write(e, Encoding.ASCII.GetBytes("err"));
        if (mode == "split") { System.Threading.Thread.Sleep(300); Write(o, new byte[] { 0xA9, 0x20, 0x6F, 0x6B }); return 0; }
        // A copy of this program sleeps 3 s holding exactly one of the two pipes:
        // a handle list limits what it inherits to that one.
        IntPtr held = GetStdHandle(mode == "stderr" ? -12 : -11);
        IntPtr size = IntPtr.Zero;
        InitializeProcThreadAttributeList(IntPtr.Zero, 1, 0, ref size);
        IntPtr list = Marshal.AllocHGlobal(size);
        InitializeProcThreadAttributeList(list, 1, 0, ref size);
        IntPtr arr = Marshal.AllocHGlobal(IntPtr.Size); Marshal.WriteIntPtr(arr, held);
        if (!UpdateProcThreadAttribute(list, 0, (IntPtr)0x20002, arr, (IntPtr)IntPtr.Size, IntPtr.Zero, IntPtr.Zero)) { return 10; }
        SIEX si = new SIEX(); si.si.cb = Marshal.SizeOf(typeof(SIEX)); si.si.flags = 0x100; si.si.hOut = held; si.si.hErr = held; si.attr = list;
        PI pi;
        string self = System.Reflection.Assembly.GetExecutingAssembly().Location;
        if (!CreateProcess(null, new StringBuilder("\"" + self + "\" sleep"), IntPtr.Zero, IntPtr.Zero, true, 0x08080000, IntPtr.Zero, null, ref si, out pi)) { return 11; }
        CloseHandle(pi.hp); CloseHandle(pi.ht);
        return 0;
    }
}
'@)
$csc = $null
try { $csc = Invoke-PkProcessWithTimeout -FilePath $cscExe -Arguments (ConvertTo-PkArgumentString @('/nologo', ('/out:' + $holdExe), $holdSrc)) } catch { Write-Host "  csc.exe failed to run: $_" }
[System.IO.File]::Delete($holdSrc)
$compiled = ($null -ne $csc -and $csc.ExitCode -eq 0 -and [System.IO.File]::Exists($holdExe))
Test-Assert $compiled "the output-holding test program compiles"
if ($compiled) {
    $holdCafe = 'caf' + [char]0xE9 + ' ok'
    foreach ($holdPath in 'created in the job', 'Process.Start fallback') {
        [PkChildProcessJob]::TestUseProcessStart = ($holdPath -eq 'Process.Start fallback')
        try {
            foreach ($holdMode in 'stdout', 'stderr') {
                $s = Start-PkProcess -FilePath $holdExe -Arguments $holdMode
                $null = $s['Proc'].WaitForExit(10000)
                $r = Complete-PkProcess $s -StreamTimeoutMs 1000
                $heldTask = $s['StdoutTask']
                if ($holdMode -eq 'stderr') { $heldTask = $s['StderrTask'] }
                $stillReading = -not $heldTask.IsCompleted
                Test-Assert ($r.StreamTimedOut -and $r.Stdout -eq 'out' -and $r.Stderr -eq 'err' -and $null -eq $r.StreamError) ($holdPath + ": with " + $holdMode + " held open past -StreamTimeoutMs, both streams keep their text (Stdout '" + $r.Stdout + "', Stderr '" + $r.Stderr + "', StreamTimedOut " + $r.StreamTimedOut + ")")
                # The read carries on until the leftover child lets go of the pipe.
                $endedLater = $heldTask.Wait(8000)
                Test-Assert ($stillReading -and $endedLater) ($holdPath + ": the held " + $holdMode + " read is still going when the result is handed over, and ends once the child lets go (" + $stillReading + ", " + $endedLater + ")")
                $s['Proc'].Dispose()
            }
            # Half a UTF-8 character at the cut: the text before it, nothing broken.
            $s = Start-PkProcess -FilePath $holdExe -Arguments 'partial' -OutputEncoding 'utf-8'
            $null = $s['Proc'].WaitForExit(10000)
            $r = Complete-PkProcess $s -StreamTimeoutMs 1000
            $null = $s['StdoutTask'].Wait(8000); $s['Proc'].Dispose()
            Test-Assert ($r.StreamTimedOut -and $r.Stdout -eq 'caf') ($holdPath + ": output cut off in the middle of a UTF-8 character keeps the whole characters before it ('" + $r.Stdout + "')")
            # A character split across two writes comes through whole.
            $r = Invoke-PkProcessWithTimeout -FilePath $holdExe -Arguments 'split' -OutputEncoding 'utf-8'
            Test-Assert ($r.Stdout -eq $holdCafe -and -not $r.StreamTimedOut) ($holdPath + ": a UTF-8 character written in two parts comes through whole ('" + $r.Stdout + "')")
        } finally { [PkChildProcessJob]::TestUseProcessStart = $false }
    }
    for ($t = 0; $t -lt 20 -and [System.IO.File]::Exists($holdExe); $t++) {
        try { [System.IO.File]::Delete($holdExe) } catch { Start-Sleep -Milliseconds 100 }   # still held by a process just ended: try again
    }
}
Write-Host ""
}

# ==============================================================================
if (Test-HarnessSection 'AY' "Duration: how long each program ran") {
# From the program's start to its exit or kill: not the time it waited for a
# slot, nor the time spent waiting for its output afterwards. The bounds are
# loose: a busy machine is slow to start programs.
Reset-Harness
function Get-HarnessDuration($r) {
    if ($null -eq $r -or $null -eq $r.PSObject.Properties['Duration']) { return 'missing' }
    if ($null -eq $r.Duration) { return $null }
    if ($r.Duration -isnot [TimeSpan]) { return 'not a TimeSpan' }
    return [math]::Round($r.Duration.TotalSeconds, 2)
}
$d = Get-HarnessDuration (Invoke-PkProcessWithTimeout -FilePath $cmdExe -Arguments '/d /c ping -n 3 127.0.0.1 >nul')
Test-Assert ($d -is [double] -and $d -ge 1.5 -and $d -le 6) ("a program that runs about 2 s has a Duration of about 2 s (" + $d + ")")

# Output held open for 3 s by a leftover child: the call takes the 1 s stream
# timeout, but the program itself ended at once.
$sw = [System.Diagnostics.Stopwatch]::StartNew()
$d = Get-HarnessDuration (Invoke-PkProcessWithTimeout -FilePath $cmdExe -Arguments $heldArgs -StreamTimeoutMs 1000)
$sw.Stop()
Test-Assert ($d -is [double] -and $d -lt 0.8 -and $sw.Elapsed.TotalSeconds -ge 0.9) ("time spent waiting for held output isn't counted (Duration " + $d + " s, call " + [math]::Round($sw.Elapsed.TotalSeconds, 1) + " s)")

# One slot, two 1 s programs: the second waited about 1 s for its turn.
$b = Invoke-PkProcessBatch -MaxConcurrent 1 -Commands @(@{ FilePath = $cmdExe; Arguments = '/d /c ping -n 2 127.0.0.1 >nul'; N = 1 }, @{ FilePath = $cmdExe; Arguments = '/d /c ping -n 2 127.0.0.1 >nul'; N = 2 })
$dq = @($b.Results | Sort-Object { $_.Command['N'] } | ForEach-Object { Get-HarnessDuration $_ })
Test-Assert ($dq.Count -eq 2 -and $dq[1] -is [double] -and $dq[1] -ge 0.5 -and $dq[1] -le 1.8) ("time waiting for a slot isn't counted (" + ($dq -join ', ') + ")")

# Killed by -TimeoutSeconds 1: about 1 s.
$b = Invoke-PkProcessBatch -TimeoutSeconds 1 -Commands @(@{ FilePath = $pingExe; Arguments = '-n 30 127.0.0.1' })
$d = Get-HarnessDuration $b.Results[0]
Test-Assert ($b.Results[0].TimedOut -and $d -is [double] -and $d -ge 0.8 -and $d -le 5) ("a program killed by its time limit has the time it ran (" + $d + ")")

# An abort: the running program is force-stopped and gets the time it ran;
# the one still waiting for a slot, and one that couldn't start, get $null.
Reset-Harness
$b = Invoke-PkProcessBatch -MaxConcurrent 2 -AbortTimeoutSeconds 0 -OnComplete { param($c, $r) if ($c['N'] -eq 1) { Request-PkAbort } } -Commands @(
    @{ FilePath = 'C:\no\such\program.exe'; N = 0 },
    @{ FilePath = $cmdExe; Arguments = '/d /c ping -n 2 127.0.0.1 >nul'; N = 1 },
    @{ FilePath = $pingExe; Arguments = '-n 30 127.0.0.1'; N = 2 },
    @{ FilePath = $pingExe; Arguments = '-n 30 127.0.0.1'; N = 3 })
Reset-PkAbortState
$byN = @{}; foreach ($r in $b.Results) { $byN[[int]$r.Command['N']] = $r }
$dStopped = Get-HarnessDuration $byN[2]; $dWaiting = Get-HarnessDuration $byN[3]; $dFailed = Get-HarnessDuration $byN[0]
Test-Assert ($byN.Count -eq 4 -and $byN[2].Aborted -and $dStopped -is [double] -and $dStopped -gt 0 -and $dStopped -le 5 -and $byN[3].Aborted -and $null -eq $dWaiting -and $null -eq $dFailed) ("an abort: the force-stopped program has the time it ran, one never started and one that couldn't start have `$null (" + $dStopped + ", " + $dWaiting + ", " + $dFailed + ")")
Write-Host ""
}

# ==============================================================================
if (Test-HarnessSection 'AZ' "programs left holding their output don't hold up a new program's") {
# Pings holding stdout and stderr, enough to take more threads than the pool's
# minimum: a new program's reads mustn't wait behind theirs. In a fresh
# PowerShell, since earlier sections raise the pool minimum.
Reset-Harness
$azScript = Join-Path $env:TEMP ("pk-heldreads-" + [guid]::NewGuid().ToString("N") + ".ps1")
[System.IO.File]::WriteAllText($azScript, @'
param([string]$Kit)
Set-StrictMode -Version Latest
. $Kit
$null = Initialize-ParallelKit
$minWorker = 0; $minIo = 0
[System.Threading.ThreadPool]::GetMinThreads([ref]$minWorker, [ref]$minIo)
$count = [int][Math]::Ceiling($minWorker / 2) + 20
$cmd = Join-Path $env:SystemRoot 'System32\cmd.exe'
$held = [System.Collections.Generic.List[hashtable]]::new()
try {
    for ($i = 0; $i -lt $count; $i++) { $held.Add((Start-PkProcess -FilePath $cmd -Arguments '/d /c start /b ping -n 91 127.0.0.1 >nul')) }
    foreach ($s in $held) { $null = $s['Proc'].WaitForExit(10000) }
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $r = Invoke-PkProcessWithTimeout -FilePath $cmd -Arguments '/d /c echo plain' -StreamTimeoutMs 5000
    $sw.Stop()
    [Console]::Out.WriteLine('RESULT|' + ([string]$r.Stdout).Trim() + '|' + $r.StreamTimedOut + '|' + [math]::Round($sw.Elapsed.TotalSeconds, 2) + '|' + $count + '|' + $minWorker)
} finally {
    # Only the pings this script's own cmds started, found by parent PID.
    $parents = @{}; foreach ($s in $held) { $parents[[int]$s['Proc'].Id] = $true }
    foreach ($p in @(Get-CimInstance Win32_Process -Filter "Name='PING.EXE'")) {
        if ($parents.ContainsKey([int]$p.ParentProcessId)) { Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue }
    }
    $tasks = [System.Collections.Generic.List[System.Threading.Tasks.Task]]::new()
    foreach ($s in $held) { $tasks.Add($s['StdoutTask']); $tasks.Add($s['StderrTask']) }
    $drained = $false
    try { $drained = [System.Threading.Tasks.Task]::WaitAll($tasks.ToArray(), 15000) } catch { $drained = $true }   # a faulted read has still ended, which is all this waits for
    [Console]::Out.WriteLine('DRAINED|' + $drained + '|' + $tasks.Count)
}
'@)
try {
    $azRun = Invoke-PkProcessWithTimeout -FilePath $selfExe -Arguments ('-NoProfile -ExecutionPolicy Bypass -File "' + $azScript + '" -Kit "' + $kitPath + '"') -TimeoutMs 120000
    $azLines = @(([string]$azRun.Stdout) -split "`r?`n")
    $azResult = @($azLines | Where-Object { $_ -like 'RESULT|*' })
    $azDrain = @($azLines | Where-Object { $_ -like 'DRAINED|*' })
    $azOk = $false; $azText = ([string]$azRun.Stdout + [string]$azRun.Stderr).Trim()
    if ($azResult.Count -eq 1) {
        $f = $azResult[0].Split('|')
        $azOk = ($f[1] -eq 'plain' -and $f[2] -eq 'False' -and [double]$f[3] -lt 2.5)
        $azText = $f[4] + " programs' output held open (pool minimum " + $f[5] + "): '" + $f[1] + "', StreamTimedOut=" + $f[2] + ", " + $f[3] + " s"
    }
    Test-Assert $azOk ("a new program still gets its output well inside its stream timeout while others' output is held open (" + $azText + ")")
    Test-Assert ($azDrain.Count -eq 1 -and $azDrain[0] -like 'DRAINED|True|*') ("once the holders are killed, all their reads end (" + ($azDrain -join '') + ")")
} finally {
    [System.IO.File]::Delete($azScript)
}
Write-Host ""
}

# ==============================================================================
if (Test-HarnessSection 'BA' "after a stream timeout, the read drains without keeping the text") {
# A held stream's read goes on to its end without keeping what arrives after the
# result was handed over, and its reader is closed at the end. On a build
# without the test-only reads, the checks fail rather than throw.
Reset-Harness
function Get-HarnessReadState($Task, [string]$Name) {
    try { return $Task.$Name } catch { return 'missing' }   # an older build has no such test-only read
}
function Stop-HarnessPingsOf([int]$ParentId) {
    foreach ($p in @(Get-CimInstance Win32_Process -Filter ("ParentProcessId=" + $ParentId + " AND Name='PING.EXE'"))) { Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue }
}
# A ping that writes a line a second, holding the output after cmd exits.
$s = Start-PkProcess -FilePath $cmdExe -Arguments '/d /c echo first& start /b ping -t 127.0.0.1'
try {
    $null = $s['Proc'].WaitForExit(10000)
    $r = Complete-PkProcess $s -StreamTimeoutMs 1500
    $baHeldAtResult = Get-HarnessReadState $s['StdoutTask'] 'TestHeldLength'
    Start-Sleep -Seconds 3
    $baHeldLater = Get-HarnessReadState $s['StdoutTask'] 'TestHeldLength'
    $baStillReading = -not $s['StdoutTask'].IsCompleted
    $baAgain = Complete-PkProcess $s -StreamTimeoutMs 0
    $baLength = ([string]$r.Stdout).Length
    Test-Assert ($baAgain.Stdout -ceq $r.Stdout) ("a second Complete-PkProcess on the same job returns the same text (" + ([string]$baAgain.Stdout).Length + " characters, first " + $baLength + ")")
    Test-Assert ($r.StreamTimedOut -and $r.Stdout -match 'first' -and $baStillReading -and $baHeldAtResult -eq $baLength -and $baHeldLater -eq $baLength) ("a program that keeps writing after the result: the buffer stays at the result's " + $baLength + " characters (at the result " + $baHeldAtResult + ", 3 s later " + $baHeldLater + ", still reading " + $baStillReading + ")")
} finally { Stop-HarnessPingsOf -ParentId $s['Proc'].Id }
$baEnded = $s['StdoutTask'].Wait(10000) -and $s['StderrTask'].Wait(10000)
$baFinal = $null; if ($baEnded) { $baFinal = $s['StdoutTask'].Result }
Test-Assert ($baEnded -and $baFinal -eq $r.Stdout -and ([string]$baFinal).Length -eq $baLength) ("once the writer is killed the read ends, and its result is the text handed over, not what came after (" + $baEnded + ", " + ([string]$baFinal).Length + " characters)")
Test-Assert ((Get-HarnessReadState $s['StdoutTask'] 'TestReaderClosed') -eq $true) "a held stream's reader is closed when the stream ends"
$s['Proc'].Dispose()

foreach ($baPath in 'created in the job', 'Process.Start fallback') {
    [PkChildProcessJob]::TestUseProcessStart = ($baPath -eq 'Process.Start fallback')
    try {
        $s = Start-PkProcess -FilePath $cmdExe -Arguments '/d /c echo out& echo err 1>&2'
        $r = Complete-PkProcess $s -Dispose
    } finally { [PkChildProcessJob]::TestUseProcessStart = $false }
    $baOut = Get-HarnessReadState $s['StdoutTask'] 'TestReaderClosed'
    $baErr = Get-HarnessReadState $s['StderrTask'] 'TestReaderClosed'
    Test-Assert ($r.Stdout -match 'out' -and $r.Stderr -match 'err' -and $baOut -eq $true -and $baErr -eq $true) ($baPath + ": both readers are closed once a program's output ends (stdout " + $baOut + ", stderr " + $baErr + ")")
}

# One read fails while the other stream is still held: the failure must be
# reported, not just the timeout. Task.WaitAll with a timeout throws only once
# every task has finished, so it can't report it.
$s = Start-PkProcess -FilePath $cmdExe -Arguments '/d /c exit 0'
$null = $s['Proc'].WaitForExit(10000)
$null = [System.Threading.Tasks.Task]::WaitAll(@($s['StdoutTask'], $s['StderrTask']), 10000)
$baFailed = [System.Threading.Tasks.TaskCompletionSource[string]]::new()
$baFailed.SetException([System.IO.IOException]::new('Test: the read failed.'))
$baHeld = [System.Threading.Tasks.TaskCompletionSource[string]]::new()
$r = Complete-PkProcess @{ Proc = $s['Proc']; StdoutTask = $baFailed.Task; StderrTask = $baHeld.Task } -StreamTimeoutMs 300 -Dispose
$baHeld.SetResult('')
Test-Assert ($r.StreamTimedOut -and $r.StreamError -match 'the read failed' -and $null -eq $r.Stdout) ("a read that failed while the other stream timed out is reported in StreamError (StreamTimedOut " + $r.StreamTimedOut + ", StreamError '" + $r.StreamError + "')")
# And when the other stream ended normally: the read's own reason, not
# WaitAll's "One or more errors occurred".
$s = Start-PkProcess -FilePath $cmdExe -Arguments '/d /c exit 0'
$null = $s['Proc'].WaitForExit(10000)
$null = [System.Threading.Tasks.Task]::WaitAll(@($s['StdoutTask'], $s['StderrTask']), 10000)
$r = Complete-PkProcess @{ Proc = $s['Proc']; StdoutTask = $baFailed.Task; StderrTask = $s['StderrTask'] } -StreamTimeoutMs 300 -Dispose
Test-Assert (-not $r.StreamTimedOut -and $r.StreamError -eq 'Test: the read failed.' -and $null -eq $r.Stdout) ("a failed read next to one that ended gives the read's own reason (StreamError '" + $r.StreamError + "')")
Write-Host ""
}

# ==============================================================================
if (Test-HarnessSection 'BB' "a job waiting for its output doesn't hold up the others") {
# Each held command's cmd exits at once and leaves a ping holding its output
# for a few seconds, well inside the stream timeout. Other jobs must be
# polled, started, timed and stopped while it waits.
Reset-Harness
try {
    # Two slots: one job waits about 6 s for its output while four 1 s
    # programs go through the other slot, finishing by about 4 s.
    $bbAt = [System.Collections.Generic.List[double]]::new()
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $bbCommands = @(New-HarnessHeldCommand -Seconds 6 -Key 'held') + @(1..4 | ForEach-Object { @{ FilePath = $cmdExe; Arguments = '/d /c ping -n 2 127.0.0.1 >nul'; Key = 'quick' } })
    $b = Invoke-PkProcessBatch -MaxConcurrent 2 -Commands $bbCommands -OnComplete { param($c, $r) if ($c['Key'] -eq 'quick') { $bbAt.Add($sw.Elapsed.TotalSeconds) } }.GetNewClosure()
    $sw.Stop()
    $bbLast = $null; if ($bbAt.Count -gt 0) { $bbLast = [math]::Round(($bbAt | Measure-Object -Maximum).Maximum, 1) }
    $bbHeld = @($b.Results | Where-Object { $_.Command['Key'] -eq 'held' -and $_.Stdout -match 'held' -and -not $_.StreamTimedOut })
    Test-Assert ($bbAt.Count -eq 4 -and $bbLast -lt 5.5 -and $bbHeld.Count -eq 1) ("batch: other programs keep running through the free slot while one waits for its output (last of 4 done at " + $bbLast + " s; the held one whole: " + ($bbHeld.Count -eq 1) + ")")

    # One job waits for its output while the other passes its time limit:
    # the limit is still enforced on time.
    $b = Invoke-PkProcessBatch -MaxConcurrent 2 -Commands @((New-HarnessHeldCommand -Seconds 6 -Key 'held'), @{ FilePath = $pingExe; Arguments = '-n 30 127.0.0.1'; TimeoutSeconds = 2; Key = 'limited' })
    $bbLimited = @($b.Results | Where-Object { $_.Command['Key'] -eq 'limited' })
    $bbKilledAt = $null; if ($bbLimited.Count -eq 1 -and $null -ne $bbLimited[0].Duration) { $bbKilledAt = [math]::Round($bbLimited[0].Duration.TotalSeconds, 1) }
    Test-Assert ($bbLimited.Count -eq 1 -and $bbLimited[0].TimedOut -and $null -ne $bbKilledAt -and $bbKilledAt -lt 3.5) ("batch: a program's 2 s time limit is enforced while another waits for its output (killed at " + $bbKilledAt + " s)")

    # An abort while a job waits for its output: acted on at once, and after
    # the abort's wait the job keeps what arrived rather than counting as
    # force-stopped (its program had finished).
    Reset-PkAbortState
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $b = Invoke-PkProcessBatch -MaxConcurrent 2 -AbortTimeoutSeconds 1 -OnComplete { param($c, $r) if ($c['Key'] -eq 'quick') { Request-PkAbort } } -Commands @((New-HarnessHeldCommand -Seconds 8 -Key 'held'), @{ FilePath = $cmdExe; Arguments = '/d /c ping -n 2 127.0.0.1 >nul'; Key = 'quick' })
    $sw.Stop()
    Reset-PkAbortState
    $bbHeld = @($b.Results | Where-Object { $_.Command['Key'] -eq 'held' })
    $bbHeldText = 'no result'
    if ($bbHeld.Count -eq 1) { $bbHeldText = "Aborted " + $bbHeld[0].Aborted + ", StreamTimedOut " + $bbHeld[0].StreamTimedOut + ", Stdout '" + ([string]$bbHeld[0].Stdout).Trim() + "'" }
    Test-Assert ($b.Aborted -and $sw.Elapsed.TotalSeconds -lt 5 -and $bbHeld.Count -eq 1 -and -not $bbHeld[0].Aborted -and $bbHeld[0].StreamTimedOut -and $bbHeld[0].Stdout -match 'held' -and $b.ForceKilledCount -eq 0) ("batch: an abort while a job waits for its output ends the run in time, and that job keeps what arrived (" + [math]::Round($sw.Elapsed.TotalSeconds, 1) + " s, " + $bbHeldText + ", force-stopped " + $b.ForceKilledCount + ")")

    # Output held past the 15 s stream timeout: the poll gives up at 15 s, and
    # Complete-PkProcess doesn't wait another 15 on top.
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $b = Invoke-PkProcessBatch -Commands @(New-HarnessHeldCommand -Seconds 25 -Key 'long')
    $sw.Stop()
    $bbLong = @($b.Results)
    Test-Assert ($bbLong.Count -eq 1 -and $bbLong[0].StreamTimedOut -and $bbLong[0].Stdout -match 'held' -and $sw.Elapsed.TotalSeconds -ge 14 -and $sw.Elapsed.TotalSeconds -lt 20) ("batch: output held past the stream timeout is given up on once, after 15 s (" + [math]::Round($sw.Elapsed.TotalSeconds, 1) + " s)")
    Stop-HarnessTaggedPings

    # The dispatcher's default poll, with Complete-PkProcess in -JobFinalize:
    # the same time-limit case.
    $bbFeed = @{ Given = $false }
    $bbJobs = @((New-HarnessHeldCommand -Seconds 6 -Key 'held'), @{ FilePath = $pingExe; Arguments = '-n 30 127.0.0.1'; TimeoutSeconds = 2; Key = 'limited' })
    $bbDone = @{}
    $null = Invoke-PkProcessDispatch -MaxConcurrent 2 `
        -GroupProvider { if ($bbFeed.Given) { return $null }; $bbFeed.Given = $true; return @{ Name = 'held' } }.GetNewClosure() `
        -JobBuilder { param($g) return $bbJobs }.GetNewClosure() `
        -JobFinalize { param($j, $q) $bbDone[$j['Key']] = @{ Result = (Complete-PkProcess -Job $j); TimedOut = $j['TimedOut'] } }.GetNewClosure()
    $bbKilledAt = $null; if ($bbDone.ContainsKey('limited') -and $null -ne $bbDone['limited'].Result.Duration) { $bbKilledAt = [math]::Round($bbDone['limited'].Result.Duration.TotalSeconds, 1) }
    $bbWhole = ($bbDone.ContainsKey('held') -and $bbDone['held'].Result.Stdout -match 'held' -and -not $bbDone['held'].Result.StreamTimedOut)
    Test-Assert ($bbDone.Count -eq 2 -and $bbDone['limited'].TimedOut -and $null -ne $bbKilledAt -and $bbKilledAt -lt 3.5 -and $bbWhole) ("dispatcher: with the default poll, a 2 s time limit is enforced while another job waits for its output (killed at " + $bbKilledAt + " s; the held one whole: " + $bbWhole + ")")
} finally {
    Stop-HarnessTaggedPings
    Reset-PkAbortState
}
Write-Host ""
}

# ==============================================================================
if (Test-HarnessSection 'BC' "up-front checks: mandatory worker parameters, a code page as a string") {
Reset-Harness
# A job that leaves out a mandatory parameter is refused before anything
# starts, like a key the worker doesn't declare.
$bcRan = [System.Collections.Generic.List[object]]::new()
$bcError = $null
try {
    $null = Invoke-PkRunspaceBatch -MaxConcurrent 2 -JobParams @(@{ Name = 'a'; Id = 1 }, @{ Id = 2 }) -WorkerScript { param([Parameter(Mandatory)][string]$Name, $Id) $Id } -ResultHandler { param($r) $bcRan.Add($r) }.GetNewClosure()
} catch { $bcError = [string]$_ }
Test-Assert ($bcError -match "job 1 doesn't supply 'Name'" -and $bcError -match 'Nothing was started' -and $bcRan.Count -eq 0) ("-JobParams: a job missing a mandatory parameter is refused before anything starts (" + $bcError + "; ran " + $bcRan.Count + ")")
# The same for a -NextJobProvider job, as it arrives.
$bcFeed = [System.Collections.Generic.Queue[hashtable]]::new(); $bcFeed.Enqueue(@{ Name = 'a' }); $bcFeed.Enqueue(@{ Other = 1 })
$bcError = $null
try {
    $null = Invoke-PkRunspaceBatch -MaxConcurrent 1 -NextJobProvider { if ($bcFeed.Count -gt 0) { return $bcFeed.Dequeue() }; return $null }.GetNewClosure() -WorkerScript { param([Parameter(Mandatory)][string]$Name, $Other) $Name }
} catch { $bcError = [string]$_ }
Test-Assert ($bcError -match "doesn't supply 'Name'") ("-NextJobProvider: a job missing a mandatory parameter is refused as it arrives (" + $bcError + ")")
# A case-sensitive hashtable's 'name' binds to $Name, so it isn't missing.
$bcJob = [hashtable]::new(); $bcJob['name'] = 'a'
$bcOut = $null; $bcError = $null
try { $bcOut = Invoke-PkRunspaceBatch -MaxConcurrent 1 -JobParams @(,$bcJob) -WorkerScript { param([Parameter(Mandatory)][string]$Name) $Name } } catch { $bcError = [string]$_ }
Test-Assert ($null -eq $bcError -and $null -ne $bcOut -and $bcOut.Errors.Count -eq 0) ("a mandatory parameter supplied in another case, in a case-sensitive hashtable, isn't counted as missing (" + $bcError + ")")
# A case-sensitive job's 'canceltoken' is its CancelToken; the caller's here is
# canceled, so the worker can tell which one it got.
$bcMine = [System.Threading.CancellationTokenSource]::new(); $bcMine.Cancel()
$bcTokenWorker = { param($Id, $CancelToken) $CancelToken.IsCancellationRequested }
$bcJob = [hashtable]::new(); $bcJob['canceltoken'] = $bcMine.Token; $bcJob['Id'] = 1
$bcSeen = [System.Collections.Generic.List[object]]::new(); $bcError = $null
try { $null = Invoke-PkRunspaceBatch -MaxConcurrent 1 -JobParams @(,$bcJob) -WorkerScript $bcTokenWorker -ResultHandler { param($r) $bcSeen.Add($r) }.GetNewClosure() } catch { $bcError = [string]$_ }
Test-Assert ($null -eq $bcError -and $bcSeen.Count -eq 1 -and $bcSeen[0] -eq $true) ("-JobParams: a case-sensitive job's 'canceltoken' reaches the worker, not the kit's token (got the caller's: " + ($bcSeen -join ',') + "; " + $bcError + ")")
$bcGiven = @{ N = 0 }
$bcSeen = [System.Collections.Generic.List[object]]::new(); $bcError = $null
try {
    $null = Invoke-PkRunspaceBatch -MaxConcurrent 1 -WorkerScript $bcTokenWorker -ResultHandler { param($r) $bcSeen.Add($r) }.GetNewClosure() -NextJobProvider {
        if ($bcGiven.N -ge 1) { return $null }
        $bcGiven.N++; $j = [hashtable]::new(); $j['canceltoken'] = $bcMine.Token; $j['Id'] = 2; return $j
    }.GetNewClosure()
} catch { $bcError = [string]$_ }
Test-Assert ($null -eq $bcError -and $bcSeen.Count -eq 1 -and $bcSeen[0] -eq $true) ("-NextJobProvider: the same (got the caller's: " + ($bcSeen -join ',') + "; " + $bcError + ")")
$bcMine.Dispose()
# Two keys differing only in case would collapse into one in the worker, the
# later silently winning: refused, naming both.
$bcJob = [hashtable]::new(); $bcJob['Id'] = 1; $bcJob['id'] = 2
$bcRan = [System.Collections.Generic.List[object]]::new(); $bcError = $null
try { $null = Invoke-PkRunspaceBatch -MaxConcurrent 2 -JobParams @(@{ Id = 0 }, $bcJob) -WorkerScript { param($Id) $Id } -ResultHandler { param($r) $bcRan.Add($r) }.GetNewClosure() } catch { $bcError = [string]$_ }
Test-Assert ($bcError -match "job 1 supplies '(Id|id)' and '(Id|id)', which differ only in case" -and $bcError -match 'Nothing was started' -and $bcRan.Count -eq 0) ("-JobParams: a case-sensitive job with 'Id' and 'id' is refused before anything starts (" + $bcError + "; ran " + $bcRan.Count + ")")
$bcGiven = @{ N = 0 }
$bcRan = [System.Collections.Generic.List[object]]::new(); $bcError = $null
try {
    $null = Invoke-PkRunspaceBatch -MaxConcurrent 1 -WorkerScript { param($Id) $Id } -ResultHandler { param($r) $bcRan.Add($r) }.GetNewClosure() -NextJobProvider {
        $bcGiven.N++
        if ($bcGiven.N -eq 1) { return @{ Id = 0 } }
        if ($bcGiven.N -eq 2) { $j = [hashtable]::new(); $j['Id'] = 1; $j['id'] = 2; return $j }
        return $null
    }.GetNewClosure()
} catch { $bcError = [string]$_ }
Test-Assert ($bcError -match "a job from -NextJobProvider supplies '(Id|id)' and '(Id|id)', which differ only in case" -and ($bcRan -join ',') -eq '0') ("-NextJobProvider: the same, refused as it arrives (" + $bcError + "; ran " + ($bcRan -join ',') + ")")
# Not refused: a mandatory CancelToken (the kit supplies it), Mandatory =
# $false, and parameter sets (which parameters are needed depends on the set).
$bcOut = Invoke-PkRunspaceBatch -MaxConcurrent 2 -JobParams @(@{ Id = 1 }) -WorkerScript { param([Parameter(Mandatory)][System.Threading.CancellationToken]$CancelToken, [Parameter(Mandatory = $false)]$Opt, $Id) $Id }
Test-Assert ($bcOut.Errors.Count -eq 0) ("a mandatory CancelToken and Mandatory = `$false aren't counted as missing (" + $bcOut.Errors.Count + " errors)")
$bcOut = Invoke-PkRunspaceBatch -MaxConcurrent 2 -JobParams @(@{ A = 1 }) -WorkerScript { param([Parameter(Mandatory, ParameterSetName = 'A')]$A, [Parameter(Mandatory, ParameterSetName = 'B')]$B) $A }
Test-Assert ($bcOut.Errors.Count -eq 0) ("a worker with parameter sets isn't refused for the other set's mandatory parameter (" + $bcOut.Errors.Count + " errors)")

# ${function:Name} as -WorkerScript, in both forms: its parameters are read,
# CancelToken is filled in, a missing mandatory one is refused, and its top
# level may use $script:.
function Get-HarnessFnWorker { param([int]$Id, $CancelToken) return ([string]$Id + ':' + ($CancelToken -is [System.Threading.CancellationToken])) }
function Get-HarnessFnWorkerInline([int]$Id, [Parameter(Mandatory)][string]$Name) { return ([string]$Id + $Name) }
$bcFnResults = [System.Collections.Generic.List[object]]::new()
$bcError = $null
try { $null = Invoke-PkRunspaceBatch -MaxConcurrent 2 -JobParams @(@{ Id = 1 }, @{ Id = 2 }) -WorkerScript ${function:Get-HarnessFnWorker} -ResultHandler { param($r) $bcFnResults.Add($r) }.GetNewClosure() } catch { $bcError = [string]$_ }
$bcFnText = (@($bcFnResults | Sort-Object) -join ',')
Test-Assert ($null -eq $bcError -and $bcFnText -eq '1:True,2:True') ("-WorkerScript `${function:Name} with a param() block: its jobs bind and CancelToken is filled in (" + $bcFnText + ", error: " + $bcError + ")")
$bcFnResults = [System.Collections.Generic.List[object]]::new()
$bcError = $null
try { $null = Invoke-PkRunspaceBatch -MaxConcurrent 2 -JobParams @(@{ Id = 1; Name = 'a' }, @{ Id = 2; Name = 'b' }) -WorkerScript ${function:Get-HarnessFnWorkerInline} -ResultHandler { param($r) $bcFnResults.Add($r) }.GetNewClosure() } catch { $bcError = [string]$_ }
$bcFnText = (@($bcFnResults | Sort-Object) -join ',')
Test-Assert ($null -eq $bcError -and $bcFnText -eq '1a,2b') ("and declared as function f(...) (" + $bcFnText + ", error: " + $bcError + ")")
$bcError = $null
try { $null = Invoke-PkRunspaceBatch -MaxConcurrent 2 -JobParams @(@{ Id = 1; Name = 'a' }, @{ Id = 2 }) -WorkerScript ${function:Get-HarnessFnWorkerInline} } catch { $bcError = [string]$_ }
Test-Assert ($bcError -match "job 1 doesn't supply 'Name'") ("and its missing mandatory parameter is refused before anything starts (" + $bcError + ")")
function Get-HarnessFnScriptVar { param($Id) $script:bcFnCount = $Id; & { $script:bcFnNested } }
function Get-HarnessFnScriptVarInline($Id) { $script:bcFnCount = $Id }
$bcFindings = Test-PkWorkerSafety -WorkerScript ${function:Get-HarnessFnScriptVar}
$bcFindings = @($bcFindings | Where-Object { $_.Rule -eq 'ScriptVariable' })
Test-Assert ($bcFindings.Count -eq 1 -and $bcFindings[0].Text -like '*bcFnNested*') ("`${function:Name}: `$script: at the function's top level isn't flagged, in a nested block it is (" + (@($bcFindings | ForEach-Object { $_.Text }) -join ' | ') + ")")
$bcFindings = Test-PkWorkerSafety -WorkerScript ${function:Get-HarnessFnScriptVarInline}
$bcFindings = @($bcFindings | Where-Object { $_.Rule -eq 'ScriptVariable' })
Test-Assert ($bcFindings.Count -eq 0) ("and the same for function f(...) (" + (@($bcFindings | ForEach-Object { $_.Text }) -join ' | ') + ")")

# A code page read from a CSV or config file is a string.
$bcResolve = { param($e) & (Get-Module ParallelKit) { param($x) try { (Resolve-PkEncoding -Encoding $x).CodePage } catch { 'refused' } } $e }
$bcCodePages = @((& $bcResolve '65001'), (& $bcResolve ' 437 '), (& $bcResolve 65001), (& $bcResolve ([long]65001)))
Test-Assert ($bcCodePages[0] -eq 65001 -and $bcCodePages[1] -eq 437 -and $bcCodePages[2] -eq 65001) ("-OutputEncoding '65001' as a string is taken as code page 65001, like the number (" + ($bcCodePages -join ', ') + ")")
Test-Assert ($bcCodePages[3] -eq 65001) ("so is 65001 as an Int64, as ConvertFrom-Json gives it on PowerShell 7 (" + $bcCodePages[3] + ")")
$bcError = $null
try { $null = Invoke-PkProcessBatch -OutputEncoding '99999999999' -Commands @(@{ FilePath = $cmdExe; Arguments = '/c exit 0' }) } catch { $bcError = [string]$_ }
Test-Assert ($bcError -like "*'99999999999' isn't an encoding*") ("a string of digits that isn't a code page is still refused (" + $bcError + ")")
$bcOk = $null
try { $bcOk = (Invoke-PkProcessWithTimeout -FilePath $cmdExe -Arguments '/d /c echo ok' -OutputEncoding '65001').Stdout } catch { $bcOk = [string]$_ }
Test-Assert ($bcOk -match '^ok') ("a program runs with -OutputEncoding '65001' ('" + ([string]$bcOk).Trim() + "')")
Write-Host ""
}

# ==============================================================================
if (Test-HarnessSection 'BD' "-StreamTimeoutMs on the batch and the dispatcher") {
# -StreamTimeoutMs sets the wait for held output in both, also when passed to
# Complete-PkProcess in -JobFinalize. Each held command (New-HarnessHeldCommand)
# leaves a ping (-w 4321) holding its output for 8 s.
Reset-Harness
function Invoke-HarnessHeldDispatch {
    param([int]$StreamTimeoutMs, $FinalizeTimeoutMs)
    $feed = @{ Given = $false }
    $got = @{}
    $jobs = @(New-HarnessHeldCommand -Seconds 8 -Key 'held')
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $null = Invoke-PkProcessDispatch -MaxConcurrent 1 -StreamTimeoutMs $StreamTimeoutMs `
        -GroupProvider { if ($feed.Given) { return $null }; $feed.Given = $true; return @{ Name = 'held' } }.GetNewClosure() `
        -JobBuilder { param($g) return $jobs }.GetNewClosure() `
        -JobFinalize {
            param($j, $q)
            if ($null -eq $FinalizeTimeoutMs) { $got.R = Complete-PkProcess -Job $j } else { $got.R = Complete-PkProcess -Job $j -StreamTimeoutMs $FinalizeTimeoutMs }
        }.GetNewClosure()
    $sw.Stop()
    return @{ Result = $got.R; Seconds = [math]::Round($sw.Elapsed.TotalSeconds, 1) }
}
try {
    $bdOut = $null; $bdError = $null
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    try { $bdOut = Invoke-PkProcessBatch -StreamTimeoutMs 1000 -Commands @(New-HarnessHeldCommand -Seconds 8 -Key 'held') } catch { $bdError = [string]$_ }
    $sw.Stop()
    $bdR = $null; if ($null -ne $bdOut) { $bdR = @($bdOut.Results)[0] }
    Test-Assert ($null -ne $bdR -and $bdR.StreamTimedOut -and $bdR.Stdout -match 'held' -and $sw.Elapsed.TotalSeconds -lt 4) ("batch -StreamTimeoutMs 1000: held output is given up on after about a second, with what arrived (" + [math]::Round($sw.Elapsed.TotalSeconds, 1) + " s" + $(if ($bdError) { ", error: " + $bdError }) + ")")
    Stop-HarnessTaggedPings

    $bdOut = $null; $bdError = $null
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    try { $bdOut = Invoke-PkProcessBatch -StreamTimeoutMs 0 -Commands @(New-HarnessHeldCommand -Seconds 8 -Key 'held') } catch { $bdError = [string]$_ }
    $sw.Stop()
    $bdR = $null; if ($null -ne $bdOut) { $bdR = @($bdOut.Results)[0] }
    Test-Assert ($null -ne $bdR -and $bdR.StreamTimedOut -and $sw.Elapsed.TotalSeconds -lt 3) ("batch -StreamTimeoutMs 0: doesn't wait for held output (" + [math]::Round($sw.Elapsed.TotalSeconds, 1) + " s" + $(if ($bdError) { ", error: " + $bdError }) + ")")
    Stop-HarnessTaggedPings

    # The dispatcher: Complete-PkProcess with no -StreamTimeoutMs of its own
    # uses the dispatcher's, so it doesn't wait again; one with its own waits
    # only the rest.
    $bdRun = $null; $bdError = $null
    try { $bdRun = Invoke-HarnessHeldDispatch -StreamTimeoutMs 1000 -FinalizeTimeoutMs $null } catch { $bdError = [string]$_ }
    Test-Assert ($null -ne $bdRun -and $bdRun.Result.StreamTimedOut -and $bdRun.Result.Stdout -match 'held' -and $bdRun.Seconds -lt 4) ("dispatcher -StreamTimeoutMs 1000: a plain Complete-PkProcess in -JobFinalize doesn't wait a second time (" + $(if ($bdRun) { [string]$bdRun.Seconds + " s" } else { $bdError }) + ")")
    Stop-HarnessTaggedPings
    $bdRun = $null; $bdError = $null
    try { $bdRun = Invoke-HarnessHeldDispatch -StreamTimeoutMs 1000 -FinalizeTimeoutMs 3000 } catch { $bdError = [string]$_ }
    Test-Assert ($null -ne $bdRun -and $bdRun.Result.StreamTimedOut -and $bdRun.Seconds -ge 2.5 -and $bdRun.Seconds -lt 6) ("dispatcher -StreamTimeoutMs 1000, Complete-PkProcess -StreamTimeoutMs 3000: waits the rest, about 3 s in all (" + $(if ($bdRun) { [string]$bdRun.Seconds + " s" } else { $bdError }) + ")")
    Stop-HarnessTaggedPings

    # A job that -JobFinalize puts back in the queue waits up to
    # -StreamTimeoutMs again, counted from its new run's exit.
    $bdFeed = @{ Given = $false }
    $bdGot = [System.Collections.Generic.List[object]]::new()
    $bdJobs = @(New-HarnessHeldCommand -Seconds 8 -Key 'again')
    $bdError = $null
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        $null = Invoke-PkProcessDispatch -MaxConcurrent 1 -StreamTimeoutMs 1000 `
            -GroupProvider { if ($bdFeed.Given) { return $null }; $bdFeed.Given = $true; return @{ Name = 'again' } }.GetNewClosure() `
            -JobBuilder { param($g) return $bdJobs }.GetNewClosure() `
            -JobFinalize { param($j, $q) $bdGot.Add((Complete-PkProcess -Job $j)); if ($bdGot.Count -eq 1) { $q.Enqueue($j) } }.GetNewClosure()
    } catch { $bdError = [string]$_ }
    $sw.Stop()
    $bdBoth = @($bdGot | Where-Object { $_.StreamTimedOut -and $_.Stdout -match 'held' }).Count
    Test-Assert ($bdGot.Count -eq 2 -and $bdBoth -eq 2 -and $sw.Elapsed.TotalSeconds -lt 5) ("dispatcher -StreamTimeoutMs 1000: a re-queued job is given up on after about a second again (" + $bdBoth + " of " + $bdGot.Count + " runs timed out with their output, " + [math]::Round($sw.Elapsed.TotalSeconds, 1) + " s" + $(if ($bdError) { ", error: " + $bdError }) + ")")
    Stop-HarnessTaggedPings

    # Inside a worker the kit is plain copied functions, not a module: the
    # dispatcher's default poll must still use the -StreamTimeoutMs it was
    # given.
    $bdRes = [System.Collections.Generic.List[object]]::new()
    $bdOut = Invoke-PkRunspaceBatch -MaxConcurrent 1 -JobParams @(@{ Cmd = $cmdExe }) -ResultHandler { param($r) $bdRes.Add($r) }.GetNewClosure() -WorkerScript {
        param($Cmd)
        $wsw = [System.Diagnostics.Stopwatch]::StartNew()
        $wb = Invoke-PkProcessBatch -StreamTimeoutMs 1000 -Commands @(@{ FilePath = $Cmd; Arguments = '/d /c echo held& start /b ping -n 9 -w 4321 127.0.0.1 >nul' })
        $wr = @($wb.Results)[0]
        [pscustomobject]@{ TimedOut = $wr.StreamTimedOut; Held = ($wr.Stdout -match 'held'); Seconds = [math]::Round($wsw.Elapsed.TotalSeconds, 1) }
    }
    $bdW = $null; if ($bdRes.Count -eq 1) { $bdW = $bdRes[0] }
    Test-Assert ($bdOut.Errors.Count -eq 0 -and $null -ne $bdW -and $bdW.TimedOut -and $bdW.Held -and $bdW.Seconds -lt 4) ("a batch inside a worker honors -StreamTimeoutMs 1000 (" + $(if ($bdW) { [string]$bdW.Seconds + " s" } else { [string]$bdOut.Errors.Count + " errors: " + (@($bdOut.Errors | ForEach-Object { [string]$_.Error }) -join '; ') }) + ")")
    Stop-HarnessTaggedPings

    # A negative value is refused before anything starts.
    $bdStarted = @{ Count = 0 }
    $bdErrors = @()
    foreach ($bdWhich in 'batch', 'dispatcher') {
        $bdError = $null
        try {
            if ($bdWhich -eq 'batch') { $null = Invoke-PkProcessBatch -StreamTimeoutMs -1 -Commands @(@{ FilePath = $cmdExe; Arguments = '/c exit 0' }) }
            else { $null = Invoke-PkProcessDispatch -MaxConcurrent 1 -StreamTimeoutMs -1 -GroupProvider { $bdStarted.Count++; return $null }.GetNewClosure() -JobBuilder { param($g) } -JobFinalize { param($j, $q) } }
        } catch { $bdError = [string]$_ }
        $bdErrors += $bdError
    }
    Test-Assert ($bdErrors[0] -like 'Invoke-PkProcessBatch: -StreamTimeoutMs must be 0 or more (got -1)*' -and $bdErrors[1] -like 'Invoke-PkProcessDispatch: -StreamTimeoutMs must be 0 or more (got -1)*' -and $bdStarted.Count -eq 0) ("-StreamTimeoutMs -1 is refused by both before anything starts (" + ($bdErrors -join ' | ') + ")")
} finally {
    Stop-HarnessTaggedPings
}
Write-Host ""
}

# ==============================================================================
if (Test-HarnessSection 'BE' "-MaxOutputChars keeps the start and the end of long output") {
# Past the cap, each stream keeps its first half and its last half, and
# StdoutDroppedChars / StderrDroppedChars count the rest. 'echo' of 20
# characters gives 22 with its CRLF.
Reset-Harness
function Get-HarnessCapRun {
    param([string]$Arguments, [int]$Cap, $Encoding = $null)
    try { return Invoke-PkProcessWithTimeout -FilePath $cmdExe -Arguments $Arguments -MaxOutputChars $Cap -OutputEncoding $Encoding } catch { return [pscustomobject]@{ Stdout = $null; Stderr = $null; StdoutDroppedChars = $null; StderrDroppedChars = $null; Error = [string]$_ } }
}
function Format-HarnessCapRun($r) {
    $e = ''; if ($r.PSObject.Properties['Error']) { $e = ', error: ' + $r.Error }
    return ("'" + ([string]$r.Stdout -replace "`r", '\r' -replace "`n", '\n') + "', dropped " + $r.StdoutDroppedChars + $e)
}
$beR = Get-HarnessCapRun -Arguments '/d /c echo 0123456789ABCDEFGHIJ' -Cap 10
Test-Assert ($beR.Stdout -ceq "01234HIJ`r`n" -and $beR.StdoutDroppedChars -eq 12) ("past -MaxOutputChars 10, the first 5 and the last 5 characters are kept, and 12 counted as dropped (" + (Format-HarnessCapRun $beR) + ")")
$beR = Get-HarnessCapRun -Arguments '/d /c echo 0123456789ABCDEFGHIJ' -Cap 22
Test-Assert ($beR.Stdout -ceq "0123456789ABCDEFGHIJ`r`n" -and $beR.StdoutDroppedChars -eq 0) ("output exactly at the cap comes back whole, nothing dropped (" + (Format-HarnessCapRun $beR) + ")")
# The largest cap costs nothing until output reaches it: the ring grows
# with the output, so this doesn't try to allocate a billion characters.
$beR = Get-HarnessCapRun -Arguments '/d /c echo 0123456789ABCDEFGHIJ' -Cap ([int]::MaxValue)
Test-Assert ($beR.Stdout -ceq "0123456789ABCDEFGHIJ`r`n" -and $beR.StdoutDroppedChars -eq 0) ("-MaxOutputChars [int]::MaxValue keeps short output whole (" + (Format-HarnessCapRun $beR) + ")")
# The Process.Start fallback reads through the same capped reader.
[PkChildProcessJob]::TestUseProcessStart = $true
try { $beR = Get-HarnessCapRun -Arguments '/d /c echo 0123456789ABCDEFGHIJ' -Cap 10 } finally { [PkChildProcessJob]::TestUseProcessStart = $false }
Test-Assert ($beR.Stdout -ceq "01234HIJ`r`n" -and $beR.StdoutDroppedChars -eq 12) ("the Process.Start fallback is capped the same way (" + (Format-HarnessCapRun $beR) + ")")
$beR = Get-HarnessCapRun -Arguments '/d /c 1>&2 echo 0123456789ABCDEFGHIJ' -Cap 10
Test-Assert ($beR.Stderr -ceq "01234HIJ`r`n" -and $beR.StderrDroppedChars -eq 12 -and $beR.StdoutDroppedChars -eq 0) ("stderr is capped the same way, on its own ('" + ([string]$beR.Stderr -replace "`r", '\r' -replace "`n", '\n') + "', dropped " + $beR.StderrDroppedChars + ")")

# A cut never splits a surrogate pair. Four emoji plus CRLF under a cap of 7:
# the head's end and the tail's start both land inside pairs.
$beEmoji = [char]::ConvertFromUtf32(0x1F600)
$beR = Get-HarnessCapRun -Arguments ('/d /u /c echo ' + $beEmoji * 4) -Cap 7 -Encoding 'unicode'
$beText = [string]$beR.Stdout
$beLone = 0
for ($i = 0; $i -lt $beText.Length; $i++) {
    if ([char]::IsHighSurrogate($beText[$i])) { if ($i + 1 -lt $beText.Length -and [char]::IsLowSurrogate($beText[$i + 1])) { $i++ } else { $beLone++ } }
    elseif ([char]::IsLowSurrogate($beText[$i])) { $beLone++ }
}
Test-Assert ($beText -ceq ($beEmoji * 2 + "`r`n") -and $beLone -eq 0 -and $beR.StdoutDroppedChars -eq 4) ("a cut inside a surrogate pair drops the whole pair, never half (" + $beText.Length + " characters kept, " + $beLone + " half pairs, dropped " + $beR.StdoutDroppedChars + ")")
# Output exactly as long as the cap is kept whole, even when the first half
# would end on half a surrogate pair: the second half takes that half and its
# place.
$beR = Get-HarnessCapRun -Arguments ('/d /u /c echo ab' + $beEmoji + 'c') -Cap 7 -Encoding 'unicode'
Test-Assert ($beR.Stdout -ceq ('ab' + $beEmoji + "c`r`n") -and $beR.StdoutDroppedChars -eq 0) ("output exactly at the cap, with a surrogate pair at the head's end, comes back whole (" + ((Format-HarnessCapRun $beR) -replace [regex]::Escape($beEmoji), '<emoji>') + ")")
$beText = foreach ($beCase in @(@{ Text = $beEmoji; Cap = 2 }, @{ Text = 'a' + $beEmoji + 'b'; Cap = 4 }, @{ Text = 'ab' + $beEmoji + 'cd'; Cap = 6 })) {
    $beTask = [PkStreamReadTask]::Run([System.IO.StringReader]::new($beCase.Text), $beCase.Cap)
    if ($beTask.Result -cne $beCase.Text -or $beTask.DroppedChars -ne 0) { ($beCase.Text -replace [regex]::Escape($beEmoji), '<emoji>') + ' cap ' + $beCase.Cap + ": kept '" + ($beTask.Result -replace [regex]::Escape($beEmoji), '<emoji>') + "', dropped " + $beTask.DroppedChars }
}
Test-Assert ($null -eq $beText) ("the same for an emoji under a cap of 2, a<emoji>b under 4 and ab<emoji>cd under 6" + $(if ($beText) { " (" + ($beText -join '; ') + ")" }))

# Long output: what's held stays within the cap while the program writes,
# and the count adds up to the whole.
$beLoop = '/d /c for /l %i in (1,1,20000) do @echo line%i'
$beWhole = $null; try { $beWhole = Invoke-PkProcessWithTimeout -FilePath $cmdExe -Arguments $beLoop -TimeoutMs 120000 } catch { }   # checked below: no result fails the assertion
$beHeldMax = 0; $beErr = $null; $beR = $null
try {
    $beJob = Start-PkProcess -FilePath $cmdExe -Arguments $beLoop -MaxOutputChars 1000
    while (-not $beJob['Proc'].HasExited) { $beHeldMax = [Math]::Max($beHeldMax, $beJob['StdoutTask'].TestHeldLength); Start-Sleep -Milliseconds 5 }
    $beR = Complete-PkProcess -Job $beJob -Dispose
} catch { $beErr = [string]$_ }
$beWholeLen = -1; if ($null -ne $beWhole) { $beWholeLen = ([string]$beWhole.Stdout).Length }
$beOk = ($null -ne $beR -and ([string]$beR.Stdout).Length -eq 1000 -and $beR.Stdout.StartsWith("line1`r`nline2`r`n") -and $beR.Stdout.EndsWith("line20000`r`n") -and ($beR.StdoutDroppedChars + 1000) -eq $beWholeLen)
Test-Assert ($beOk -and $beHeldMax -le 1000) ("20,000 lines under a 1,000-character cap: 1,000 kept, from line1 to line20000, the dropped count adds up to the uncapped " + $beWholeLen + ", and at most " + $beHeldMax + " held while it ran" + $(if ($beErr) { " (error: " + $beErr + ")" }))

# A cap bigger than one read (4,096 characters), so the ring wraps part-way
# through reads: the kept text is exactly the uncapped text's first and last
# 10,000 characters.
$beR = $null; try { $beR = Invoke-PkProcessWithTimeout -FilePath $cmdExe -Arguments $beLoop -MaxOutputChars 20000 -TimeoutMs 120000 } catch { }
$beExpect = $null; if ($null -ne $beWhole -and $beWholeLen -gt 20000) { $beExpect = $beWhole.Stdout.Substring(0, 10000) + $beWhole.Stdout.Substring($beWholeLen - 10000) }
Test-Assert ($null -ne $beR -and $null -ne $beExpect -and $beR.Stdout -ceq $beExpect -and $beR.StdoutDroppedChars -eq ($beWholeLen - 20000)) ("a 20,000-character cap keeps exactly the uncapped output's first and last 10,000 characters (" + $(if ($beR) { ([string]$beR.Stdout).Length.ToString() + " kept, dropped " + $beR.StdoutDroppedChars } else { 'no result' }) + ")")

# A stream timeout takes the start and the end of what had arrived.
try {
    $beJob = $null; $beR = $null; $beErr = $null
    try {
        $beJob = Start-PkProcess -FilePath $cmdExe -Arguments '/d /c echo 0123456789ABCDEFGHIJ& start /b ping -n 9 -w 4321 127.0.0.1 >nul' -MaxOutputChars 10
        $null = Wait-PkProcess -Process $beJob['Proc'] -TimeoutMs 10000
        $beR = Complete-PkProcess -Job $beJob -StreamTimeoutMs 500 -Dispose
    } catch { $beErr = [string]$_ }
    Test-Assert ($null -ne $beR -and $beR.StreamTimedOut -and $beR.Stdout -ceq "01234HIJ`r`n" -and $beR.StdoutDroppedChars -eq 12) ("at a stream timeout, the capped text so far is handed over, with its count (" + $(if ($beR) { (Format-HarnessCapRun $beR) + ", StreamTimedOut " + $beR.StreamTimedOut } else { $beErr }) + ")")
} finally { Stop-HarnessTaggedPings }

# The batch: -MaxOutputChars for every command, a command's own key over it
# (0 opts out), a bad key is that command's start error.
$beB = $null; $beErr = $null
try {
    $beB = Invoke-PkProcessBatch -MaxOutputChars 10 -Commands @(
        @{ FilePath = $cmdExe; Arguments = '/d /c echo 0123456789ABCDEFGHIJ'; Key = 'capped' },
        @{ FilePath = $cmdExe; Arguments = '/d /c echo 0123456789ABCDEFGHIJ'; Key = 'own'; MaxOutputChars = 4 },
        @{ FilePath = $cmdExe; Arguments = '/d /c echo 0123456789ABCDEFGHIJ'; Key = 'out'; MaxOutputChars = 0 },
        @{ FilePath = $cmdExe; Arguments = '/d /c echo x'; Key = 'bad'; MaxOutputChars = 'lots' })
} catch { $beErr = [string]$_ }
$beBy = @{}; if ($null -ne $beB) { foreach ($r in $beB.Results) { $beBy[$r.Command['Key']] = $r } }
$beText = ($beBy.Keys | Sort-Object | ForEach-Object { $_ + '=' + ([string]$beBy[$_].Stdout).Length + '/' + $beBy[$_].StdoutDroppedChars }) -join ' '
Test-Assert ($beBy.Count -eq 4 -and $beBy['capped'].Stdout -ceq "01234HIJ`r`n" -and ([string]$beBy['own'].Stdout).Length -eq 4 -and $beBy['own'].StdoutDroppedChars -eq 18 -and ([string]$beBy['out'].Stdout).Length -eq 22 -and $beBy['out'].StdoutDroppedChars -eq 0) ("batch: -MaxOutputChars caps every command, and a command's own MaxOutputChars key overrides it, 0 opting out (" + $beText + $(if ($beErr) { ", error: " + $beErr }) + ")")
Test-Assert ($beBy.ContainsKey('bad') -and $beBy['bad'].StartError -like "MaxOutputChars must be a whole number of characters*") ("batch: a bad MaxOutputChars key is that command's start error (" + $(if ($beBy.ContainsKey('bad')) { $beBy['bad'].StartError }) + ")")

# The dispatcher's default starter: the same, from -MaxOutputChars and the key.
$beFeed = @{ Given = $false }
$beGot = @{}
$beErr = $null
try {
    $null = Invoke-PkProcessDispatch -MaxConcurrent 2 -MaxOutputChars 10 `
        -GroupProvider { if ($beFeed.Given) { return $null }; $beFeed.Given = $true; return @{ Name = 'cap' } }.GetNewClosure() `
        -JobBuilder { param($g) return @(@{ FilePath = $cmdExe; Arguments = '/d /c echo 0123456789ABCDEFGHIJ'; Key = 'capped' }, @{ FilePath = $cmdExe; Arguments = '/d /c echo 0123456789ABCDEFGHIJ'; Key = 'own'; MaxOutputChars = '4' }) }.GetNewClosure() `
        -JobFinalize { param($j, $q) $beGot[$j['Key']] = Complete-PkProcess -Job $j }.GetNewClosure()
} catch { $beErr = [string]$_ }
Test-Assert ($beGot.Count -eq 2 -and $beGot['capped'].Stdout -ceq "01234HIJ`r`n" -and ([string]$beGot['own'].Stdout).Length -eq 4 -and $beGot['own'].StdoutDroppedChars -eq 18) ("dispatcher: the default starter takes -MaxOutputChars, and a job's own key (a string here) overrides it (" + (($beGot.Keys | Sort-Object | ForEach-Object { $_ + '=' + ([string]$beGot[$_].Stdout).Length }) -join ' ') + $(if ($beErr) { ", error: " + $beErr }) + ")")

# A negative cap is refused before anything starts.
$beErrors = @()
$beStarted = @{ Count = 0 }
foreach ($beWhich in 'Start-PkProcess', 'Invoke-PkProcessWithTimeout', 'Invoke-PkProcessBatch', 'Invoke-PkProcessDispatch') {
    $beErr = $null
    try {
        switch ($beWhich) {
            'Start-PkProcess' { $null = Start-PkProcess -FilePath $cmdExe -Arguments '/c exit 0' -MaxOutputChars -1 }
            'Invoke-PkProcessWithTimeout' { $null = Invoke-PkProcessWithTimeout -FilePath $cmdExe -Arguments '/c exit 0' -MaxOutputChars -1 }
            'Invoke-PkProcessBatch' { $null = Invoke-PkProcessBatch -Commands @(@{ FilePath = $cmdExe; Arguments = '/c exit 0' }) -MaxOutputChars -1 }
            'Invoke-PkProcessDispatch' { $null = Invoke-PkProcessDispatch -MaxConcurrent 1 -MaxOutputChars -1 -GroupProvider { $beStarted.Count++; return $null }.GetNewClosure() -JobBuilder { param($g) } -JobFinalize { param($j, $q) } }
        }
    } catch { $beErr = [string]$_ }
    if ($beErr -like ($beWhich + ': -MaxOutputChars must be 0 (no cap) or more (got -1)*')) { $beErrors += 'ok' } else { $beErrors += ($beWhich + ': ' + $beErr) }
}
Test-Assert (@($beErrors | Where-Object { $_ -ne 'ok' }).Count -eq 0 -and $beStarted.Count -eq 0) ("-MaxOutputChars -1 is refused by all four before anything starts (" + ($beErrors -join ' | ') + ")")
Write-Host ""
}

# ==============================================================================
if (Test-HarnessSection 'BF' "a kill reaches a child whose parent already exited") {
# The program leaves an orphaned ping (-w 4325) through an inner cmd, then pings
# itself (-w 4326). taskkill /T can't find the orphan; the program's Job Object
# can.
Reset-Harness
function Get-HarnessTagPings([string]$Tag) { return @(Get-CimInstance Win32_Process -Filter "Name='PING.EXE' AND CommandLine LIKE '%-w $Tag %'") }
function Stop-HarnessTagPings { foreach ($tag in '4325', '4326', '4327') { foreach ($p in (Get-HarnessTagPings $tag)) { Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue } } }
function Wait-HarnessTagPings([string[]]$Tags) {
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    while ($sw.Elapsed.TotalSeconds -lt 10) {
        if (@($Tags | Where-Object { @(Get-HarnessTagPings $_).Count -eq 0 }).Count -eq 0) { return $true }
        Start-Sleep -Milliseconds 100
    }
    return $false
}
$bfOrphanArgs = '/d /c ping -n 2 127.0.0.1 >nul & ' + $cmdExe + ' /d /c start /b ping -n 60 -w 4325 127.0.0.1 >nul & ping -n 60 -w 4326 127.0.0.1 >nul'
try {
    foreach ($bfMode in 'created in the job', 'Process.Start fallback') {
        [PkChildProcessJob]::TestUseProcessStart = ($bfMode -ne 'created in the job')
        try { $bfJob = Start-PkProcess -FilePath $cmdExe -Arguments $bfOrphanArgs } finally { [PkChildProcessJob]::TestUseProcessStart = $false }
        $bfUp = Wait-HarnessTagPings @('4325', '4326')
        $bfHas = [PkChildProcessJob]::TestHasTree($bfJob['Proc'])
        $bfKilled = Stop-PkProcessTree -Process $bfJob['Proc']
        # The kill keeps the tree job, so a later KillTree on it succeeds;
        # Complete-PkProcess lets go of it.
        $bfKept = [PkChildProcessJob]::TestHasTree($bfJob['Proc'])
        Start-Sleep -Milliseconds 300
        $bfOrphans = @(Get-HarnessTagPings '4325').Count; $bfOwn = @(Get-HarnessTagPings '4326').Count
        $bfAgain = [PkChildProcessJob]::KillTree($bfJob['Proc'])
        $null = Complete-PkProcess -Job $bfJob -StreamTimeoutMs 0
        $bfReleased = -not [PkChildProcessJob]::TestHasTree($bfJob['Proc'])
        $bfExited = $bfJob['Proc'].HasExited
        $bfJob['Proc'].Dispose()
        Test-Assert ($bfUp -and $bfHas -and $bfKilled -and $bfKept -and $bfAgain -and $bfReleased -and $bfExited -and $bfOrphans -eq 0 -and $bfOwn -eq 0) ($bfMode + ": Stop-PkProcessTree kills a child whose parent already exited; the tree job stays until Complete-PkProcess (both pings up: " + $bfUp + ", tree job: " + $bfHas + ", kept after the kill: " + $bfKept + ", killed again: " + $bfAgain + ", released: " + $bfReleased + ", orphans left " + $bfOrphans + ", own left " + $bfOwn + ")")
        Stop-HarnessTagPings
    }

    # The time limit: the program and its orphan go, and the orphan no
    # longer holds the job's output for the stream timeout after the kill.
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $bfB = Invoke-PkProcessBatch -TimeoutSeconds 3 -Commands @(@{ FilePath = $cmdExe; Arguments = $bfOrphanArgs })
    $sw.Stop()
    Start-Sleep -Milliseconds 300
    $bfOrphans = @(Get-HarnessTagPings '4325').Count
    Test-Assert ($bfB.Results[0].TimedOut -and $bfOrphans -eq 0 -and $sw.Elapsed.TotalSeconds -lt 8) ("batch: a time-limit kill takes the orphan too, and the job ends soon after (" + [math]::Round($sw.Elapsed.TotalSeconds, 1) + " s, orphans left " + $bfOrphans + ")")
    Stop-HarnessTagPings

    # An abort's force-stop.
    Reset-PkAbortState
    $bfB = Invoke-PkProcessBatch -MaxConcurrent 2 -AbortTimeoutSeconds 1 -OnComplete { param($c, $r) if ($c['Key'] -eq 'quick') { Request-PkAbort } } -Commands @(@{ FilePath = $cmdExe; Arguments = $bfOrphanArgs; Key = 'tree' }, @{ FilePath = $cmdExe; Arguments = '/d /c ping -n 4 127.0.0.1 >nul'; Key = 'quick' })
    Reset-PkAbortState
    Start-Sleep -Milliseconds 300
    $bfOrphans = @(Get-HarnessTagPings '4325').Count
    Test-Assert ($bfB.Aborted -and $bfB.ForceKilledCount -eq 1 -and $bfOrphans -eq 0) ("batch: an abort's force-stop takes the orphan too (force-stopped " + $bfB.ForceKilledCount + ", orphans left " + $bfOrphans + ")")
    Stop-HarnessTagPings

    # If Windows refuses to nest the tree job, the program still starts,
    # without one, and a kill goes to taskkill.
    [PkChildProcessJob]::TestRefuseTreeJob = $true
    try { $bfJob = Start-PkProcess -FilePath $cmdExe -Arguments '/d /c echo refused& ping -n 30 -w 4327 127.0.0.1 >nul' } finally { [PkChildProcessJob]::TestRefuseTreeJob = $false }
    $bfUp = Wait-HarnessTagPings @('4327')
    $bfHas = [PkChildProcessJob]::TestHasTree($bfJob['Proc'])
    $bfKilled = Stop-PkProcessTree -Process $bfJob['Proc']
    Start-Sleep -Milliseconds 300
    $bfR = Complete-PkProcess -Job $bfJob -StreamTimeoutMs 2000 -Dispose
    Test-Assert ($bfUp -and -not $bfHas -and $bfKilled -and @(Get-HarnessTagPings '4327').Count -eq 0 -and $bfR.Stdout -match 'refused') ("a start where Windows refuses the tree job runs without one, and taskkill still kills its tree (tree job: " + $bfHas + ", killed: " + $bfKilled + ", output '" + ([string]$bfR.Stdout).Trim() + "')")
    Stop-HarnessTagPings

    # A child that refuses PROCESS_TERMINATE still goes: the job is ended as a whole.
    $bfStart = Start-PkProcess -FilePath $cmdExe -Arguments ('/c ""' + $pingExe + '" -n 7 127.0.0.1"')
    $bfChild = Protect-HarnessPingChild -Parent $bfStart.Proc
    $bfKilled = Stop-PkProcessTree -Process $bfStart.Proc
    $bfGone = ($null -ne $bfChild -and $bfChild.WaitForExit(3000))
    Test-Assert ($null -ne $bfChild -and $bfKilled -and $bfGone) ("a child that refuses to be terminated is killed with its program's tree job (child found: " + ($null -ne $bfChild) + ", gone: " + $bfGone + ")")
    $null = Complete-PkProcess -Job $bfStart -StreamTimeoutMs 0 -Dispose
    if ($null -ne $bfChild) { $bfChild.Dispose() }

    # Without -KillTreeOnExit, a program that exits on its own leaves what it
    # started running, and Complete-PkProcess lets go of its tree job.
    $bfJob = Start-PkProcess -FilePath $cmdExe -Arguments '/d /c start /b ping -n 30 -w 4327 127.0.0.1 >nul'
    $null = Wait-PkProcess -Process $bfJob['Proc'] -TimeoutMs 10000
    $bfUp = Wait-HarnessTagPings @('4327')
    $null = Complete-PkProcess -Job $bfJob -StreamTimeoutMs 0
    $bfReleased = -not [PkChildProcessJob]::TestHasTree($bfJob['Proc'])
    $bfJob['Proc'].Dispose()
    Test-Assert ($bfUp -and @(Get-HarnessTagPings '4327').Count -eq 1 -and $bfReleased) ("a leftover from a program that exits on its own keeps running, and the tree job is released (leftover up: " + $bfUp + ", released: " + $bfReleased + ")")
} finally {
    [PkChildProcessJob]::TestUseProcessStart = $false
    Stop-HarnessTagPings
    Reset-PkAbortState
}
Write-Host ""
}

# ==============================================================================
if (Test-HarnessSection 'BG' "a missing Job Object, a refused program or a missing start lock is reported") {
# Each costs the cleanup of programs left running if PowerShell is killed,
# so each warns, once a session, whichever path set things up.
Reset-Harness

# The Job Object set up by a program's start, when nothing set it up first:
# in a fresh PowerShell, since this one's is set up already.
$bgInitScript = Join-Path $env:TEMP ("pk-bg-init-" + [guid]::NewGuid().ToString("N") + ".ps1")
[System.IO.File]::WriteAllText($bgInitScript, @"
. '$kitPath'
`$bgWarn = [System.Collections.Generic.List[string]]::new()
Set-PkMessageHandler { param(`$Message, `$Level) if (`$Level -eq 'Warn') { `$bgWarn.Add(`$Message) } }.GetNewClosure()
[PkChildProcessJob]::TestFailInit = `$true
`$bgExits = foreach (`$i in 1..2) { (Invoke-PkProcessWithTimeout -FilePath '$cmdExe' -Arguments '/d /c exit 4').ExitCode }
Write-Output ('EXITS=' + (`$bgExits -join ',') + ' MODE=' + [PkChildProcessJob]::StartMode + ' WARNS=' + `$bgWarn.Count)
foreach (`$w in `$bgWarn) { Write-Output ('WARN: ' + `$w) }
"@)
$bgInit = Invoke-PkProcessWithTimeout -FilePath $selfExe -Arguments ('-NoProfile -ExecutionPolicy Bypass -File "' + $bgInitScript + '"') -TimeoutMs 60000
[System.IO.File]::Delete($bgInitScript)
$bgInitOut = [string]$bgInit.Stdout
Test-Assert ($bgInitOut -like '*EXITS=4,4 MODE=NoJob WARNS=1*' -and $bgInitOut -like '*WARN: *child-process cleanup*') ("a Job Object that a program's start can't set up warns once, and programs still run (" + $bgInitOut.Trim() + ")")

# A running program Windows won't add to the Job Object, on the
# Process.Start path.
Reset-Harness
[PkChildProcessJob]::TestResetJobWarnings()
$bgExits = @()
[PkChildProcessJob]::TestUseProcessStart = $true
[PkChildProcessJob]::TestFailAssign = $true
try {
    foreach ($i in 1..2) { $bgExits += (Complete-PkProcess (Start-PkProcess -FilePath $pingExe -Arguments '-n 2 127.0.0.1') -Dispose).ExitCode }
} finally {
    [PkChildProcessJob]::TestFailAssign = $false
    [PkChildProcessJob]::TestUseProcessStart = $false
}
$bgAssign = @($script:messages | Where-Object { $_.Level -eq 'Warn' })
Test-Assert ($bgAssign.Count -eq 1 -and $bgAssign[0].Message -like "*wouldn't add a program*Win32 error 5*" -and ($bgExits -join ',') -eq '0,0') ("a running program Windows won't add to the Job Object warns once, naming the error, and still runs (" + $bgAssign.Count + " warning(s), exits " + ($bgExits -join ',') + ")")
[PkChildProcessJob]::TestResetJobWarnings()
# The reason comes from the call itself, also when the process can't be
# read at all (a disposed Process object throws on its handle).
$bgGone = Start-PkProcess -FilePath $cmdExe -Arguments '/d /c exit 0'
$null = Complete-PkProcess $bgGone -Dispose
$bgWhy = $null
$bgAssigned = [PkChildProcessJob]::Assign($bgGone['Proc'], [ref]$bgWhy)
Test-Assert (-not $bgAssigned -and -not [string]::IsNullOrEmpty($bgWhy) -and $bgWhy -notlike 'Win32 error*') ("a process that can't be read isn't added, and the reason says what was thrown (" + $bgWhy + ")")

# As if .NET's start lock weren't found, which a later .NET that moved it would
# cause.
Reset-Harness
[PkChildProcessJob]::TestResetFallbackWarning()
$bgMode = $null; $bgExits = @()
[PkChildProcessJob]::TestNoStartLock = $true
try {
    $bgMode = [PkChildProcessJob]::StartMode
    foreach ($i in 1..2) { $bgExits += (Complete-PkProcess (Start-PkProcess -FilePath $cmdExe -Arguments '/d /c exit 2') -Dispose).ExitCode }
} finally { [PkChildProcessJob]::TestNoStartLock = $false }
$bgLock = @($script:messages | Where-Object { $_.Level -eq 'Warn' })
Test-Assert ($bgMode -eq 'AddedToJob' -and $bgLock.Count -eq 1 -and $bgLock[0].Message -like "*process-start lock isn't where*" -and ($bgExits -join ',') -eq '2,2' -and [PkChildProcessJob]::StartMode -eq 'CreatedInJob') ("without .NET's start lock, StartMode is AddedToJob and the fallback warns once (" + $bgMode + ", " + $bgLock.Count + " warning(s), exits " + ($bgExits -join ',') + ")")
[PkChildProcessJob]::TestResetFallbackWarning()
Reset-Harness
Write-Host ""
}

# ==============================================================================
if (Test-HarnessSection 'BH' "each section runs on its own, and -Section picks them") {
# -Section only works while no section needs what another one defines. So:
# every variable, function and test type a section uses is its own, section
# A's (which always runs) or the top of the file's.
function Get-HarnessSectionLeaks([string]$Source) {
    # "AY uses $heldArgs" for each one that only another section defines.
    # Reads names only: whether a section sets a variable before it reads it,
    # or leans on state another left in the kit, only running it alone shows.
    $tokens = $null; $parseErrors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseInput($Source, [ref]$tokens, [ref]$parseErrors)
    $bare = { param($Variable) '$' + ($Variable.VariablePath.UserPath -replace '^(script|global|local):', '') }
    $defines = @{}; $uses = [ordered]@{}
    # The sections are inside this file's one top-level try.
    $statements = foreach ($s in $ast.EndBlock.Statements) { if ($s -is [System.Management.Automation.Language.TryStatementAst]) { $s.Body.Statements; $s.Finally } else { $s } }
    foreach ($statement in $statements) {
        # What isn't in a section counts as A.
        $id = 'A'
        if ($statement -is [System.Management.Automation.Language.IfStatementAst] -and $statement.Clauses[0].Item1.Extent.Text -match "^Test-HarnessSection '([A-Z]+)'") { $id = $Matches[1] }
        if (-not $defines.ContainsKey($id)) {
            $defines[$id] = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
            $uses[$id] = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        }
        foreach ($node in $statement.FindAll({ $true }, $true)) {
            switch ($node.GetType().Name) {
                'AssignmentStatementAst' {
                    # $x = 1, [int]$x = 1 and $x, $y = 1, 2; not $x.Key = 1.
                    # (A convert is an AttributedExpressionAst.)
                    $targets = @($node.Left)
                    if ($node.Left -is [System.Management.Automation.Language.ArrayLiteralAst]) { $targets = @($node.Left.Elements) }
                    foreach ($target in $targets) {
                        while ($target -is [System.Management.Automation.Language.AttributedExpressionAst]) { $target = $target.Child }
                        if ($target -is [System.Management.Automation.Language.VariableExpressionAst]) { $null = $defines[$id].Add((& $bare $target)) }
                    }
                }
                'ForEachStatementAst'    { $null = $defines[$id].Add((& $bare $node.Variable)) }
                'ParameterAst'           { $null = $defines[$id].Add((& $bare $node.Name)) }
                'FunctionDefinitionAst'  { $null = $defines[$id].Add(($node.Name -replace '^(global|script):', '')) }
                'VariableExpressionAst'  { $null = $uses[$id].Add((& $bare $node)) }
                'CommandAst'             { if ($node.GetCommandName()) { $null = $uses[$id].Add($node.GetCommandName()) } }
                'TypeExpressionAst'      { $null = $uses[$id].Add('[' + $node.TypeName.FullName + ']') }
            }
        }
        foreach ($m in [regex]::Matches($statement.Extent.Text, '\bclass (Pk\w+)')) { $null = $defines[$id].Add('[' + $m.Groups[1].Value + ']') }
    }
    # The kit's own types, which a test's stand-in script may define too.
    foreach ($m in [regex]::Matches([System.IO.File]::ReadAllText($kitSource), '\bclass (Pk\w+)')) { $null = $defines['A'].Add('[' + $m.Groups[1].Value + ']') }
    $elsewhere = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($id in $defines.Keys) { $elsewhere.UnionWith($defines[$id]) }
    foreach ($id in $uses.Keys) {
        foreach ($name in $uses[$id]) {
            if ($name -in '$null', '$OFS' -or -not $elsewhere.Contains($name) -or $defines[$id].Contains($name) -or $defines['A'].Contains($name)) { continue }
            $id + ' uses ' + $name
        }
    }
}
$bhSource = [System.IO.File]::ReadAllText($PSCommandPath)
$bhLeaks = @(Get-HarnessSectionLeaks $bhSource)
Test-Assert ($bhLeaks.Count -eq 0) ("no section uses another section's variables, functions or types (" + ($bhLeaks -join '; ') + ")")
Test-Assert (@($allSections | Select-Object -Unique).Count -eq $allSections.Count -and $allSections[0] -eq 'A' -and $allSections -contains 'BH') ("every section has a name of its own (" + $allSections.Count + " sections)")
# The check still sees each kind: an edited copy with one of each. Its sections
# use the placeholder SECTION, so this file's own scan doesn't take them for
# real sections.
$bhFound = @(Get-HarnessSectionLeaks ($bhSource + @'

if (SECTION 'ZY' "defines") {
$bhOnlyZy = 1
function Get-BhOnlyZy { return 1 }
$bhOnlyZyType = 'public class PkBhOnlyZy { }'
}
if (SECTION 'ZZ' "uses") {
$bhOwn = $bhOnlyZy
$bhOwn = Get-BhOnlyZy
$bhOwn = [PkBhOnlyZy]
}
'@.Replace('SECTION', 'Test-HarnessSection'))) -join '; '
Test-Assert ($bhFound -eq 'ZZ uses $bhOnlyZy; ZZ uses Get-BhOnlyZy; ZZ uses [PkBhOnlyZy]') ("the check catches a variable, a function and a type (" + $bhFound + ")")

# -Section itself, in a fresh PowerShell: the named sections and A, nothing
# else, and a last line that can't be taken for a full pass. Its temp folder
# holds what a killed run left (no process has that ID), for it to delete.
$bhTemp = Join-Path $env:TEMP 'pk-harness-bh'
$null = [System.IO.Directory]::CreateDirectory((Join-Path $bhTemp 'pk-harness-run-999999999\sub'))
[System.IO.File]::WriteAllText((Join-Path $bhTemp 'pk-harness-run-999999999\sub\left.txt'), 'left')
$bhSavedTemp = $env:TEMP; $bhSavedTmp = $env:TMP
$env:TEMP = $bhTemp; $env:TMP = $bhTemp
try {
$bhRun = Invoke-PkProcessWithTimeout -FilePath $selfExe -Arguments ('-NoProfile -ExecutionPolicy Bypass -File "' + $PSCommandPath + '" -Section l,F') -TimeoutMs 120000
$bhRan = @([regex]::Matches([string]$bhRun.Stdout, '(?m)^=== ([A-Z]+):') | ForEach-Object { $_.Groups[1].Value }) -join ','
Test-Assert ($bhRun.ExitCode -eq 0 -and $bhRan -eq 'A,F,L' -and $bhRun.Stdout -like '*SECTIONS PASSED, NOT A FULL RUN*A, L, F:*' -and $bhRun.Stdout -notlike '*ALL PASSED*') ("-Section l,F runs A, F and L, and says it isn't a full run (ran " + $bhRan + ", exit " + $bhRun.ExitCode + ")")
$bhRun = Invoke-PkProcessWithTimeout -FilePath $selfExe -Arguments ('-NoProfile -ExecutionPolicy Bypass -File "' + $PSCommandPath + '" -Section F,ZQ') -TimeoutMs 120000
Test-Assert ($bhRun.ExitCode -eq 1 -and $bhRun.Stdout -like '*No such section: ZQ.*' -and $bhRun.Stdout -notlike '*===*') ("a section that doesn't exist is refused before anything runs (exit " + $bhRun.ExitCode + ")")
} finally { $env:TEMP = $bhSavedTemp; $env:TMP = $bhSavedTmp }
$bhLeft = @(Get-ChildItem -LiteralPath $bhTemp -Force | ForEach-Object { $_.Name })
Test-Assert ($bhLeft.Count -eq 0) ("both runs deleted their temp files, and what a killed run had left (left: " + ($bhLeft -join ', ') + ")")
Remove-Item -LiteralPath $bhTemp -Recurse -Force -ErrorAction SilentlyContinue
Write-Host ""
}

# ==============================================================================
if (Test-HarnessSection 'BI' "programs get NUL as stdin, unless -InheritStdin") {
# A fresh PowerShell with a file as stdin, on each start path: a program that
# inherits it reads the next line, one that doesn't reads nothing. Each is
# time-limited.
Reset-Harness
$biScript = Join-Path $env:TEMP ("pk-bi-" + [guid]::NewGuid().ToString("N") + ".ps1")
$biInput = [System.IO.Path]::ChangeExtension($biScript, '.txt')
$biBat = [System.IO.Path]::ChangeExtension($biScript, '.cmd')
[System.IO.File]::WriteAllText($biInput, ((1..9 | ForEach-Object { 'line' + $_ }) -join "`r`n") + "`r`n")
[System.IO.File]::WriteAllText($biScript, @'
param([string]$Kit, [int]$Fallback)
$ErrorActionPreference = 'Stop'
. $Kit
[PkChildProcessJob]::TestUseProcessStart = ($Fallback -eq 1)
$read = @{ FilePath = 'cmd.exe'; Arguments = '/d /v:on /c "set L=none& set /p L=& echo [!L!]"' }
$out = @{}
function Invoke-One([string]$Name, [hashtable]$Extra) {
    try { $script:out[$Name] = ([string](Invoke-PkProcessWithTimeout @read -TimeoutMs 8000 @Extra).Stdout).Trim() } catch { $script:out[$Name] = 'ERROR ' + $_ }
}
function Invoke-Batch([string]$Name, [hashtable]$Extra, [hashtable]$Key) {
    $r = (Invoke-PkProcessBatch -Commands @($read + $Key) -TimeoutSeconds 8 @Extra).Results[0]
    $script:out[$Name] = if ($r.TimedOut) { 'TIMED OUT' } elseif ($r.StartError) { 'ERROR ' + $r.StartError } else { ([string]$r.Stdout).Trim() }
}
function Invoke-Dispatch([string]$Name, [hashtable]$Extra, [hashtable]$Key) {
    $feed = @{ Given = $false }; $got = @{ Text = 'no result' }; $job = $read + $Key
    $null = Invoke-PkProcessDispatch -MaxConcurrent 1 -TimeoutSeconds 8 @Extra `
        -GroupProvider { if ($feed.Given) { return $null }; $feed.Given = $true; return 'g' }.GetNewClosure() `
        -JobBuilder { param($g) return @($job) }.GetNewClosure() `
        -JobFinalize { param($j, $q) $got.Text = if ($j['TimedOut']) { 'TIMED OUT' } else { ([string](Complete-PkProcess $j).Stdout).Trim() } }.GetNewClosure()
    $script:out[$Name] = $got.Text
}
function Invoke-Start([string]$Name, [hashtable]$Extra) {
    $j = Start-PkProcess @read @Extra
    if (-not (Wait-PkProcess $j.Proc -TimeoutMs 8000)) { $null = Stop-PkProcessTree $j.Proc; $script:out[$Name] = 'TIMED OUT'; return }
    $script:out[$Name] = ([string](Complete-PkProcess $j -Dispose).Stdout).Trim()
}
Invoke-Start    'start' @{}
Invoke-One      'one' @{}
Invoke-Batch    'batch' @{} @{}
Invoke-Dispatch 'dispatch' @{} @{}
# timeout.exe needs a console to read from, and says so at once without one.
$sw = [System.Diagnostics.Stopwatch]::StartNew()
$t = Invoke-PkProcessWithTimeout -FilePath ([Environment]::SystemDirectory + '/timeout.exe') -Arguments '/t 6' -TimeoutMs 15000
$out['timeout'] = [string]$t.ExitCode + ' ' + ($sw.Elapsed.TotalSeconds -lt 4) + ' ' + (-not [string]::IsNullOrWhiteSpace($t.Stderr))
if ((Get-Command Start-PkProcess).Parameters.ContainsKey('InheritStdin')) {
    Invoke-Start    'start -InheritStdin' @{ InheritStdin = $true }
    Invoke-One      'one -InheritStdin' @{ InheritStdin = $true }
    Invoke-Batch    'batch -InheritStdin' @{ InheritStdin = $true } @{}
    Invoke-Batch    'batch key' @{} @{ InheritStdin = $true }
    Invoke-Batch    'batch -InheritStdin, key off' @{ InheritStdin = $true } @{ InheritStdin = $false }
    Invoke-Batch    'batch key as text' @{} @{ InheritStdin = 'True' }
    Invoke-Batch    'batch bad key' @{} @{ InheritStdin = 'maybe' }
    Invoke-Dispatch 'dispatch -InheritStdin' @{ InheritStdin = $true } @{}
    Invoke-Dispatch 'dispatch key' @{} @{ InheritStdin = $true }
    Invoke-Dispatch 'dispatch -InheritStdin, key off' @{ InheritStdin = $true } @{ InheritStdin = $false }
}
foreach ($k in $out.Keys) { '{0}={1}' -f $k, $out[$k] }
'@)
# A .cmd, since it takes cmd.exe to start PowerShell with a file as its stdin.
[System.IO.File]::WriteAllText($biBat, "@`"$selfExe`" -NoProfile -ExecutionPolicy Bypass -File `"$biScript`" -Kit `"$kitPath`" -Fallback %1 < `"$biInput`"`r`n")
try {
    foreach ($biFallback in 0, 1) {
        $biPath = @('CreatedInJob', 'Process.Start')[$biFallback]
        $biRun = Invoke-PkProcessWithTimeout -FilePath $biBat -Arguments ([string]$biFallback) -TimeoutMs 120000
        $bi = @{}
        foreach ($biLine in ([string]$biRun.Stdout -split "`r?`n")) { $biAt = $biLine.IndexOf('='); if ($biAt -gt 0) { $bi[$biLine.Substring(0, $biAt)] = $biLine.Substring($biAt + 1) } }
        foreach ($biName in 'start', 'one', 'batch', 'dispatch') {
            Test-Assert ($bi[$biName] -eq '[none]') ("a program reading stdin gets nothing and exits (" + $biName + ", " + $biPath + ": " + $bi[$biName] + ")")
        }
        Test-Assert ($bi['timeout'] -eq '1 True True') ("timeout.exe, which needs a console to read from, fails at once (" + $biPath + ": exit, quick, says why: " + $bi['timeout'] + ")")
        $biNext = 1
        foreach ($biName in 'start -InheritStdin', 'one -InheritStdin', 'batch -InheritStdin', 'batch key', 'batch key as text', 'dispatch -InheritStdin', 'dispatch key') {
            Test-Assert ($bi[$biName] -eq ('[line' + $biNext + ']')) ("it reads the script's stdin with the opt-in (" + $biName + ", " + $biPath + ": " + $bi[$biName] + ")")
            $biNext++
        }
        foreach ($biName in 'batch -InheritStdin, key off', 'dispatch -InheritStdin, key off') {
            Test-Assert ($bi[$biName] -eq '[none]') ("a key of `$false overrides -InheritStdin (" + $biName + ", " + $biPath + ": " + $bi[$biName] + ")")
        }
        Test-Assert ([string]$bi['batch bad key'] -like 'ERROR *InheritStdin must be*maybe*') ("a bad InheritStdin key is that command's StartError (" + $biPath + ": " + $bi['batch bad key'] + ")")
    }
} finally {
    foreach ($biFile in $biScript, $biInput, $biBat) { [System.IO.File]::Delete($biFile) }
}

# A UTF-8 console input code page: on .NET Framework, Process.Start writes a
# byte-order mark into a redirected stdin (5.1's fallback path only). Read back
# through findstr.
Reset-Harness
$biScript = Join-Path $env:TEMP ("pk-bi-" + [guid]::NewGuid().ToString("N") + ".ps1")
[System.IO.File]::WriteAllText($biScript, @'
param([string]$Kit)
. $Kit
$null = & chcp.com 65001
[Console]::InputEncoding = [System.Text.Encoding]::UTF8
foreach ($fallback in $false, $true) {
    [PkChildProcessJob]::TestUseProcessStart = $fallback
    $r = Invoke-PkProcessWithTimeout -FilePath findstr.exe -Arguments '/n "^"' -TimeoutMs 8000
    'READ=' + ([string]$r.Stdout).Trim().Length + ' EXIT=' + $r.ExitCode
}
'@)
try { $biRun = Invoke-PkProcessWithTimeout -FilePath $selfExe -Arguments ('-NoProfile -ExecutionPolicy Bypass -File "' + $biScript + '" -Kit "' + $kitPath + '"') -TimeoutMs 60000 } finally { [System.IO.File]::Delete($biScript) }
$biReads = @([regex]::Matches([string]$biRun.Stdout, 'READ=\d+ EXIT=\d+') | ForEach-Object { $_.Value }) -join '; '
$biWanted = @('READ=0 EXIT=1; READ=0 EXIT=1')
if ($PSVersionTable.PSVersion.Major -lt 6) { $biWanted += 'READ=0 EXIT=1; READ=5 EXIT=0' }   # findstr's "1:" prefix plus the byte-order mark's three bytes
Test-Assert ($biWanted -contains $biReads) ("stdin is empty with a UTF-8 console too, on both start paths, apart from 5.1's byte-order mark on the fallback (" + $biReads + ")")
Reset-Harness
Write-Host ""
}

# ==============================================================================
if (Test-HarnessSection 'BJ' "-KillTreeOnExit: what a program left running goes when it exits") {
# Each program leaves a ping (-w 4328) and exits with code 5 about a second in,
# by when it's in its tree job. The ping holds its output unless the test says
# otherwise.
Reset-Harness
function Get-HarnessLeftPingCount { return @(Get-CimInstance Win32_Process -Filter "Name='PING.EXE' AND CommandLine LIKE '%-w 4328 %'").Count }
function Stop-HarnessLeftPings { foreach ($p in @(Get-CimInstance Win32_Process -Filter "Name='PING.EXE' AND CommandLine LIKE '%-w 4328 %'")) { Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue } }
$bjHeld = '/d /c ping -n 2 127.0.0.1 >nul& echo before& start /b ping -n 30 -w 4328 127.0.0.1 >nul& exit 5'
# A child cmd starts with start /b holds the pipes whatever it's redirected to;
# one started with Start-Process from PowerShell doesn't get them.
$bjLoose = '-NoProfile -Command "Start-Process ping.exe -WindowStyle Hidden -ArgumentList ''-n 30 -w 4328 127.0.0.1''; Start-Sleep -Milliseconds 300; ''before''; exit 5"'
function Test-HarnessKillTree {
    # Runs $Run, which returns a result with ExitCode, Stdout and StreamTimedOut
    # (or $null), and checks it: the ping gone and the output read to its end at
    # once, or ($Left) the ping left running.
    param([string]$Name, [scriptblock]$Run, [switch]$Left, [switch]$Loose)
    $problem = ''; $r = $null
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    try { $r = & $Run } catch { $problem = ', error: ' + $_ }
    $sw.Stop()
    Start-Sleep -Milliseconds 300
    $count = Get-HarnessLeftPingCount
    Stop-HarnessLeftPings
    $code = $null; $out = $null; $timedOut = $null
    if ($null -ne $r) { $code = $r.ExitCode; $out = ([string]$r.Stdout).Trim(); $timedOut = $r.StreamTimedOut }
    $secs = [math]::Round($sw.Elapsed.TotalSeconds, 1)
    $seen = ' (pings left ' + $count + ', StreamTimedOut=' + $timedOut + ', exit ' + $code + ", output '" + $out + "', " + $secs + ' s' + $problem + ')'
    if ($Left) {
        Test-Assert ($count -eq 1 -and $code -eq 5 -and $out -eq 'before' -and $timedOut -eq (-not $Loose)) ($Name + ': what it left keeps running' + $seen)
    } else {
        Test-Assert ($count -eq 0 -and $code -eq 5 -and $out -eq 'before' -and $timedOut -eq $false -and $secs -lt 6) ($Name + ': what it left is killed, and its output ends at once' + $seen)
    }
}
function Invoke-HarnessTreeBatch([hashtable]$Extra, [hashtable]$Key, [string]$Arguments) {
    $command = @{ FilePath = $cmdExe; Arguments = $Arguments }
    foreach ($k in $Key.Keys) { $command[$k] = $Key[$k] }
    return (Invoke-PkProcessBatch -Commands @($command) @Extra).Results[0]
}
function Invoke-HarnessTreeDispatch([hashtable]$Extra, [hashtable]$Key, [string]$Arguments) {
    $feed = @{ Given = $false }; $got = @{ Result = $null }; $job = @{ FilePath = $cmdExe; Arguments = $Arguments } + $Key
    $null = Invoke-PkProcessDispatch -MaxConcurrent 1 @Extra `
        -GroupProvider { if ($feed.Given) { return $null }; $feed.Given = $true; return 'g' }.GetNewClosure() `
        -JobBuilder { param($g) return @($job) }.GetNewClosure() `
        -JobFinalize { param($j, $q) $got.Result = Complete-PkProcess $j }.GetNewClosure()
    return $got.Result
}
try {
    foreach ($bjPath in 'CreatedInJob', 'Process.Start') {
        [PkChildProcessJob]::TestUseProcessStart = ($bjPath -eq 'Process.Start')
        Test-HarnessKillTree ('Invoke-PkProcessWithTimeout, ' + $bjPath) { Invoke-PkProcessWithTimeout -FilePath $cmdExe -Arguments $bjHeld -KillTreeOnExit }
        Test-HarnessKillTree ('batch, ' + $bjPath) { Invoke-HarnessTreeBatch @{ KillTreeOnExit = $true } @{} $bjHeld }
        Test-HarnessKillTree ('dispatcher, ' + $bjPath) { Invoke-HarnessTreeDispatch @{ KillTreeOnExit = $true } @{} $bjHeld }
    }
    [PkChildProcessJob]::TestUseProcessStart = $false

    # Also when the leftover holds no output: $bjLoose's ping is started with
    # Start-Process, which inherits no pipes.
    Test-HarnessKillTree 'a leftover that holds no output, one program' { Invoke-PkProcessWithTimeout -FilePath $selfExe -Arguments $bjLoose -KillTreeOnExit }
    Test-HarnessKillTree 'a leftover that holds no output, batch' { Invoke-HarnessTreeBatch @{ KillTreeOnExit = $true } @{ FilePath = $selfExe } $bjLoose }

    # A command's own key, both ways, and off by default.
    Test-HarnessKillTree 'batch key' { Invoke-HarnessTreeBatch @{} @{ KillTreeOnExit = $true } $bjHeld }
    Test-HarnessKillTree 'dispatcher key' { Invoke-HarnessTreeDispatch @{} @{ KillTreeOnExit = $true } $bjHeld }
    Test-HarnessKillTree 'batch, key $false' { Invoke-HarnessTreeBatch @{ KillTreeOnExit = $true; StreamTimeoutMs = 500 } @{ KillTreeOnExit = $false } $bjHeld } -Left
    Test-HarnessKillTree 'dispatcher, key $false' { Invoke-HarnessTreeDispatch @{ KillTreeOnExit = $true; StreamTimeoutMs = 500 } @{ KillTreeOnExit = $false } $bjHeld } -Left
    Test-HarnessKillTree 'batch, no switch' { Invoke-HarnessTreeBatch @{ StreamTimeoutMs = 500 } @{} $bjHeld } -Left
    Test-HarnessKillTree 'one program, no switch' { Invoke-PkProcessWithTimeout -FilePath $selfExe -Arguments $bjLoose } -Left -Loose
    $bjBad = $null
    try { $bjBad = (Invoke-HarnessTreeBatch @{} @{ KillTreeOnExit = 'maybe' } '/d /c exit 0').StartError } catch { $bjBad = [string]$_ }
    Test-Assert ([string]$bjBad -like '*KillTreeOnExit must be*maybe*') ("a bad KillTreeOnExit key is that command's StartError (" + $bjBad + ")")
    $bjFeed = @{ Given = $false }; $bjStarted = @{ Count = 0 }; $bjDispatch = $null
    $script:messages.Clear()
    $bjDispatch = Invoke-PkProcessDispatch -MaxConcurrent 1 `
        -GroupProvider { if ($bjFeed.Given) { return $null }; $bjFeed.Given = $true; return 'g' }.GetNewClosure() `
        -JobBuilder { param($g) return @(@{ FilePath = $cmdExe; Arguments = '/d /c exit 0'; KillTreeOnExit = 'maybe' }) }.GetNewClosure() `
        -JobStarter { param($job) $bjStarted.Count++; $s = Start-PkProcess -FilePath $job['FilePath'] -Arguments $job['Arguments']; $job['Proc'] = $s.Proc; return $job }.GetNewClosure() `
        -JobFinalize { param($j, $q) }
    Test-Assert ($bjDispatch.JobStarterFailedCount -eq 1 -and $bjStarted.Count -eq 0 -and @($script:messages | Where-Object { $_.Message -like "*a job couldn't start: KillTreeOnExit must be*" }).Count -eq 1) ("a bad key on a dispatcher job is refused before its starter runs (failed " + $bjDispatch.JobStarterFailedCount + ", starter calls " + $bjStarted.Count + ")")

    # With a custom -JobStarter or -JobPollCompleted, -KillTreeOnExit still ends
    # the tree, through Complete-PkProcess in -JobFinalize.
    $bjStarter = { param($job) $s = Start-PkProcess -FilePath $job['FilePath'] -Arguments $job['Arguments']; foreach ($k in 'Proc', 'StdoutTask', 'StderrTask', 'Stopwatch') { $job[$k] = $s[$k] }; return $job }
    Test-HarnessKillTree 'a custom starter' { Invoke-HarnessTreeDispatch @{ KillTreeOnExit = $true; JobStarter = $bjStarter } @{} $bjHeld }
    Test-HarnessKillTree 'a custom poll' { Invoke-HarnessTreeDispatch @{ KillTreeOnExit = $true; JobPollCompleted = { param($j) return $j['Proc'].HasExited } } @{} $bjHeld }

    # A program without a tree job can't have what it left killed: it's left
    # alone, with one warning naming -KillTreeOnExit, once per session. With the
    # kit's tree job turned off or refused by Windows, through the batch, the
    # dispatcher and Invoke-PkProcessWithTimeout.
    $bjNoTree = @(
        @{ Name = 'no tree job, batch'; Hook = 'TestNoTreeJob'; Run = { Invoke-HarnessTreeBatch @{ KillTreeOnExit = $true; StreamTimeoutMs = 500 } @{} $bjHeld } }
        @{ Name = 'no tree job, dispatcher'; Hook = 'TestNoTreeJob'; Run = { Invoke-HarnessTreeDispatch @{ KillTreeOnExit = $true; StreamTimeoutMs = 500 } @{} $bjHeld } }
        @{ Name = 'tree job refused, one program'; Hook = 'TestRefuseTreeJob'; Run = { Invoke-PkProcessWithTimeout -FilePath $cmdExe -Arguments $bjHeld -KillTreeOnExit -StreamTimeoutMs 500 } }
    )
    foreach ($bjCase in $bjNoTree) {
        Reset-Harness
        [PkChildProcessJob]::TestResetJobWarnings()
        [PkChildProcessJob]::($bjCase.Hook) = $true
        try { Test-HarnessKillTree $bjCase.Name $bjCase.Run -Left } finally { [PkChildProcessJob]::($bjCase.Hook) = $false }
        $bjWarned = @($script:messages | Where-Object { $_.Level -eq 'Warn' -and $_.Message -like '*-KillTreeOnExit*' })
        Test-Assert ($script:messages.Count -eq 1 -and $bjWarned.Count -eq 1) ("and says so in one warning naming -KillTreeOnExit (" + $script:messages.Count + " message(s): " + (@($script:messages | ForEach-Object { $_.Message }) -join ' | ') + ")")
    }
    [PkChildProcessJob]::TestNoTreeJob = $true
    try { Test-HarnessKillTree 'no tree job, a second time' { Invoke-HarnessTreeBatch @{ KillTreeOnExit = $true; StreamTimeoutMs = 500 } @{} $bjHeld } -Left } finally { [PkChildProcessJob]::TestNoTreeJob = $false }
    Test-Assert (@($script:messages | Where-Object { $_.Message -like '*-KillTreeOnExit*' }).Count -eq 1) ("and only once per process (" + @($script:messages | Where-Object { $_.Message -like '*-KillTreeOnExit*' }).Count + " warning(s) after a second program)")

    # A tree job Windows won't end (TerminateJobObject fails) leaves what the
    # program started running too: one warning naming the process, once per
    # session, through the batch, the dispatcher and
    # Invoke-PkProcessWithTimeout.
    $bjFailTerminate = @(
        @{ Name = 'tree job not ended, batch'; Run = { Invoke-HarnessTreeBatch @{ KillTreeOnExit = $true; StreamTimeoutMs = 500 } @{} $bjHeld } }
        @{ Name = 'tree job not ended, dispatcher'; Run = { Invoke-HarnessTreeDispatch @{ KillTreeOnExit = $true; StreamTimeoutMs = 500 } @{} $bjHeld } }
        @{ Name = 'tree job not ended, one program'; Run = { Invoke-PkProcessWithTimeout -FilePath $cmdExe -Arguments $bjHeld -KillTreeOnExit -StreamTimeoutMs 500 } }
    )
    foreach ($bjCase in $bjFailTerminate) {
        Reset-Harness
        [PkChildProcessJob]::TestResetJobWarnings()
        [PkChildProcessJob]::TestFailTerminate = $true
        try { Test-HarnessKillTree $bjCase.Name $bjCase.Run -Left } finally { [PkChildProcessJob]::TestFailTerminate = $false }
        $bjWarned = @($script:messages | Where-Object { $_.Level -eq 'Warn' -and $_.Message -like '*-KillTreeOnExit*process *may still be running*' })
        Test-Assert ($script:messages.Count -eq 1 -and $bjWarned.Count -eq 1) ("and says so in one warning naming the process (" + $script:messages.Count + " message(s): " + (@($script:messages | ForEach-Object { $_.Message }) -join ' | ') + ")")
    }
    [PkChildProcessJob]::TestFailTerminate = $true
    try { Test-HarnessKillTree 'tree job not ended, a second time' { Invoke-HarnessTreeBatch @{ KillTreeOnExit = $true; StreamTimeoutMs = 500 } @{} $bjHeld } -Left } finally { [PkChildProcessJob]::TestFailTerminate = $false }
    Test-Assert (@($script:messages | Where-Object { $_.Message -like '*may still be running*' }).Count -eq 1) ("and only once per process (" + @($script:messages | Where-Object { $_.Message -like '*may still be running*' }).Count + " warning(s) after a second program)")

    # A program the kit kills (its time limit, Invoke-PkProcessWithTimeout's
    # limit, an abort's force-stop) has had its tree ended by that kill, so
    # -KillTreeOnExit ending it again afterwards has nothing to warn about.
    $bjKilled = @(
        @{ Name = 'a time-limit kill in a batch'; Run = { $r = (Invoke-PkProcessBatch -TimeoutSeconds 1 -KillTreeOnExit -Commands @(@{ FilePath = $pingExe; Arguments = '-n 30 -w 4329 127.0.0.1' })).Results[0]; [bool]$r.TimedOut } }
        @{ Name = "Invoke-PkProcessWithTimeout's limit"; Run = { $t = $false; try { $null = Invoke-PkProcessWithTimeout -FilePath $pingExe -Arguments '-n 30 -w 4329 127.0.0.1' -TimeoutMs 1000 -KillTreeOnExit } catch { $t = ([string]$_ -like '*killed*') }; $t } }
        @{ Name = "an abort's force-stop"; Run = { $b = Invoke-PkProcessBatch -MaxConcurrent 2 -AbortTimeoutSeconds 1 -KillTreeOnExit -OnComplete { param($c, $r) if ($c['Key'] -eq 'quick') { Request-PkAbort } } -Commands @(@{ FilePath = $pingExe; Arguments = '-n 30 -w 4329 127.0.0.1'; Key = 'long' }, @{ FilePath = $cmdExe; Arguments = '/d /c ping -n 3 127.0.0.1 >nul'; Key = 'quick' }); Reset-PkAbortState; ($b.Aborted -and $b.ForceKilledCount -eq 1) } }
    )
    foreach ($bjCase in $bjKilled) {
        Reset-Harness
        [PkChildProcessJob]::TestResetJobWarnings()
        $bjOk = & $bjCase.Run
        $bjLeft = @(Get-CimInstance Win32_Process -Filter "Name='PING.EXE' AND CommandLine LIKE '%-w 4329 %'")
        foreach ($p in $bjLeft) { Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue }
        $bjTreeWarn = @($script:messages | Where-Object { $_.Message -like '*-KillTreeOnExit*' })
        Test-Assert ($bjOk -and $bjLeft.Count -eq 0 -and $bjTreeWarn.Count -eq 0) ($bjCase.Name + " with -KillTreeOnExit kills the program and doesn't warn about its tree (as expected: " + $bjOk + ", pings left " + $bjLeft.Count + ", " + $bjTreeWarn.Count + " warning(s): " + (@($bjTreeWarn | ForEach-Object { $_.Message }) -join ' | ') + ")")
    }

    # A kill whose tree job Windows won't end (TestFailTerminate), or of a
    # program with none (TestNoTreeJob, TestRefuseTreeJob), misses a child whose
    # parent exited, and warns once; otherwise nothing is left.
    $bjOrphanCmd = Join-Path $env:TEMP ('pk-harness-bj-' + $PID + '.cmd')
    [System.IO.File]::WriteAllText($bjOrphanCmd, "@start `"`" /b ping -n 30 -w 4330 127.0.0.1 >nul`r`n")
    $bjOrphan = '/d /c start "" /b cmd /d /c "' + $bjOrphanCmd + '" & ping -n 30 127.0.0.1 >nul'
    $bjOrphanCases = @(
        @{ Name = 'a time-limit kill'; Run = { $r = Invoke-HarnessTreeDispatch @{ TimeoutSeconds = 2; StreamTimeoutMs = 500 } @{} $bjOrphan } }
        @{ Name = "an abort's force-stop"; Run = { $bjTicks = @{ N = 0 }; $r = Invoke-HarnessTreeDispatch @{ AbortTimeoutSeconds = 0; StreamTimeoutMs = 500; PollCallback = { param($x) $bjTicks.N++; if ($bjTicks.N -eq 20) { Request-PkAbort } }.GetNewClosure() } @{} $bjOrphan; Reset-PkAbortState } }
        @{ Name = "Invoke-PkProcessWithTimeout's limit"; Run = { try { $null = Invoke-PkProcessWithTimeout -FilePath $cmdExe -Arguments $bjOrphan -TimeoutMs 2000 -StreamTimeoutMs 500 } catch { } } }   # the limit throws by design; the pings and warnings are checked
    )
    try {
        foreach ($bjCase in $bjOrphanCases) {
            foreach ($bjHook in '', 'TestFailTerminate', 'TestNoTreeJob', 'TestRefuseTreeJob') {
                Reset-Harness
                [PkChildProcessJob]::TestResetJobWarnings()
                if ($bjHook) { [PkChildProcessJob]::$bjHook = $true }
                try { $null = & $bjCase.Run } finally { [PkChildProcessJob]::TestFailTerminate = $false; [PkChildProcessJob]::TestNoTreeJob = $false; [PkChildProcessJob]::TestRefuseTreeJob = $false; Reset-PkAbortState }
                Start-Sleep -Milliseconds 500
                $bjLeft = @(Get-CimInstance Win32_Process -Filter "Name='PING.EXE' AND CommandLine LIKE '%-w 4330 %'")
                foreach ($p in $bjLeft) { Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue }
                $bjWarn = @($script:messages | Where-Object { $_.Level -eq 'Warn' -and $_.Message -like "*Killing process * may have left what it started running*" })
                if ($bjHook -eq 'TestFailTerminate') {
                    Test-Assert ($bjLeft.Count -eq 1 -and $bjWarn.Count -eq 1) ($bjCase.Name + " whose tree job Windows won't end says what may still be running, once (pings left " + $bjLeft.Count + ", " + $bjWarn.Count + " warning(s))")
                } elseif ($bjHook) {
                    $bjNoTree = @($bjWarn | Where-Object { $_.Message -like '*has no Job Object of its own*' })
                    Test-Assert ($bjLeft.Count -eq 1 -and $bjWarn.Count -eq 1 -and $bjNoTree.Count -eq 1) ($bjCase.Name + " of a program with no tree job (" + $bjHook + ") says what may still be running, once (pings left " + $bjLeft.Count + ", " + $bjWarn.Count + " warning(s): " + (@($bjWarn | ForEach-Object { $_.Message }) -join ' | ') + ")")
                } else {
                    Test-Assert ($bjLeft.Count -eq 0 -and $bjWarn.Count -eq 0) ($bjCase.Name + " ends a child whose parent has exited, through the tree job (pings left " + $bjLeft.Count + ", " + $bjWarn.Count + " warning(s))")
                }
            }
        }
    } finally { Remove-Item -LiteralPath $bjOrphanCmd -ErrorAction SilentlyContinue }

    # A force-stop: the program has exited, but the caller's poll never says
    # done, so neither the poll nor Complete-PkProcess kills what it left.
    Reset-Harness
    $bjLeftAt = @{ Count = -1 }
    try {
        $null = Invoke-HarnessTreeDispatch @{ KillTreeOnExit = $true; AbortTimeoutSeconds = 1; JobPollCompleted = {
            param($j)
            if ($j['Proc'].HasExited -and $bjLeftAt.Count -lt 0) { $bjLeftAt.Count = Get-HarnessLeftPingCount; Request-PkAbort }
            return $false
        }.GetNewClosure() } @{} $bjHeld
    } catch { Write-Host ("  " + $_) }
    Reset-PkAbortState
    Start-Sleep -Milliseconds 300
    $bjNow = Get-HarnessLeftPingCount
    Test-Assert ($bjLeftAt.Count -eq 1 -and $bjNow -eq 0) ("a force-stop takes what an exited program left too (pings left before " + $bjLeftAt.Count + ", after " + $bjNow + ")")
    Stop-HarnessLeftPings

    # Inside a worker.
    Reset-Harness
    $bjWorker = [System.Collections.Generic.List[object]]::new()
    $bjOut = Invoke-PkRunspaceBatch -MaxConcurrent 1 -JobParams @{ Cmd = $cmdExe; Line = $bjHeld } -ResultHandler { param($r) $bjWorker.Add($r) }.GetNewClosure() -WorkerScript {
        param([string]$Cmd, [string]$Line)
        $one = Invoke-PkProcessWithTimeout -FilePath $Cmd -Arguments $Line -KillTreeOnExit
        $batch = (Invoke-PkProcessBatch -Commands @(@{ FilePath = $Cmd; Arguments = $Line }) -KillTreeOnExit).Results[0]
        return ([string]$one.StreamTimedOut + ' ' + $batch.StreamTimedOut)
    }
    $bjNow = Get-HarnessLeftPingCount
    Test-Assert ($bjOut.CrashedCount -eq 0 -and $bjWorker.Count -eq 1 -and $bjWorker[0] -eq 'False False' -and $bjNow -eq 0) ("it works inside a worker (crashed " + $bjOut.CrashedCount + ", StreamTimedOut " + ($bjWorker -join ',') + ", pings left " + $bjNow + ")")
} finally {
    [PkChildProcessJob]::TestUseProcessStart = $false
    Stop-HarnessLeftPings
    Reset-Harness
}
Write-Host ""
}

# ==============================================================================
if (Test-HarnessSection 'BK' "the worker-safety check looks a module up once") {
# Get-Module -ListAvailable searches all of PSModulePath on 5.1, so the check
# asks once per module. Lookups are counted with a stand-in Get-Module inside
# the kit, for a module on PSModulePath and one imported by path.
Reset-Harness
$bkRoot = Join-Path $env:TEMP ("pk-bk-" + [guid]::NewGuid().ToString("N"))
$bkTag = [guid]::NewGuid().ToString("N").Substring(0, 8)
foreach ($bkKind in 'On', 'Off') {
    $bkDir = Join-Path $bkRoot ($bkKind + '\PkBk' + $bkKind + $bkTag)
    $null = [System.IO.Directory]::CreateDirectory($bkDir)
    [System.IO.File]::WriteAllText((Join-Path $bkDir ('PkBk' + $bkKind + $bkTag + '.psm1')), ('function Get-PkBk' + $bkKind + $bkTag + ' { 1 }'))
}
$bkOldPath = $env:PSModulePath
$bkKit = Get-Module ParallelKit
$bkLookups = [System.Collections.Generic.List[string]]::new()
& $bkKit { param($log) Set-Item -Path 'Function:script:Get-Module' -Value { $log.Add(($args -join ' ')); Microsoft.PowerShell.Core\Get-Module @args }.GetNewClosure() } $bkLookups
try {
    $env:PSModulePath = (Join-Path $bkRoot 'On') + ';' + $bkOldPath
    Import-Module ('PkBkOn' + $bkTag)
    Import-Module (Join-Path $bkRoot ('Off\PkBkOff' + $bkTag + '\PkBkOff' + $bkTag + '.psm1'))
    $bkOnWorker = [scriptblock]::Create('param($Id) Get-PkBkOn' + $bkTag)
    $bkOffWorker = [scriptblock]::Create('param($Id) Get-PkBkOff' + $bkTag)

    $bkFindings = foreach ($i in 1..3) { (Test-PkWorkerSafety -WorkerScript $bkOnWorker).Count }
    $bkFirst = @($bkLookups | Where-Object { $_ -like '*-ListAvailable*' }).Count
    Test-Assert (($bkFindings -join ',') -eq '0,0,0' -and $bkFirst -eq 1) ("three checks of a worker using one module look it up once (findings " + ($bkFindings -join ',') + ", lookups " + $bkFirst + ")")
    $bkRun = foreach ($i in 1..2) { (Invoke-PkRunspaceBatch -MaxConcurrent 1 -JobParams @{ Id = 1 } -WorkerScript $bkOnWorker).CrashedCount }
    $bkSecond = @($bkLookups | Where-Object { $_ -like '*-ListAvailable*' }).Count
    Test-Assert (($bkRun -join ',') -eq '0,0' -and $bkSecond -eq 1) ("and so do the runs after them (crashes " + ($bkRun -join ',') + ", lookups " + $bkSecond + ")")

    # A module that isn't found is remembered too, until PSModulePath changes:
    # the message says to put the module there.
    $bkLookups.Clear()
    $bkFindings = foreach ($i in 1..2) { $bkFound = Test-PkWorkerSafety -WorkerScript $bkOffWorker; [string]$bkFound.Count + $bkFound[0].Rule }
    $bkFirst = @($bkLookups | Where-Object { $_ -like '*-ListAvailable*' }).Count
    Test-Assert (($bkFindings -join ',') -eq '1MissingFunction,1MissingFunction' -and $bkFirst -eq 1) ("a module a worker can't load is still found out, and looked up once (" + ($bkFindings -join ',') + ", lookups " + $bkFirst + ")")
    $env:PSModulePath = (Join-Path $bkRoot 'Off') + ';' + $env:PSModulePath
    $bkFindings = (Test-PkWorkerSafety -WorkerScript $bkOffWorker).Count
    Test-Assert ($bkFindings -eq 0) ("a module put on PSModulePath after that is looked up again (findings " + $bkFindings + ")")
} finally {
    $env:PSModulePath = $bkOldPath
    & $bkKit { Remove-Item -Path 'Function:Get-Module' }
    Remove-Module ('PkBkOn' + $bkTag), ('PkBkOff' + $bkTag) -ErrorAction SilentlyContinue
    [System.IO.Directory]::Delete($bkRoot, $true)
}
Write-Host ""
}

# ==============================================================================
if (Test-HarnessSection 'BL' "a worker that reads a variable it never declares is flagged") {
# A worker is rebuilt from its text in a runspace that starts empty, so a
# variable of the script's (or one a closure captured) reads as empty there.
Reset-Harness
function Get-HarnessUndeclared([scriptblock]$Worker, [string[]]$Shared = @()) {
    # The names the check flags, in order.
    $names = foreach ($f in (Test-PkWorkerSafety -WorkerScript $Worker -SharedFunctionNames $Shared)) {
        if ($f.Rule -ne 'UndeclaredVariable') { $f.Rule; continue }
        [regex]::Match($f.Text, 'reads \$(\S+?),').Groups[1].Value
    }
    return (@($names) -join ',')
}
# Each worker here declares or assigns all it reads.
$blClean = [ordered]@{
    'its own parameters, and ones of blocks and functions inside it' = { param($Id) function Add-One { param([int]$n, [int]$step = 1) $n + $step } $sb = { param($x) $x * $Id }; & $sb (Add-One 1) }
    'a function''s parameters written after its name' = { param($Id) function Add-Two($n) { $n + 2 }; Add-Two $Id }
    'assignments: plain, typed, an attribute, several at once, in parentheses, += and ++' = { $a = 1; [int]$b = 2; [ValidateNotNull()]$c = 3; $d, [string]$e = 4, 5; ($g) = 6; $h += 7; $i++; --$j; "$a$b$c$d$e$g$h$i$j" }
    'a variable assigned after the line that reads it' = { param($Id) if ($seen) { 'again' }; $seen = $Id }
    'foreach and for variables' = { foreach ($f in 1..2) { $f }; for ($n = 0; $n -lt 2; $n++) { $n } }
    'the common parameters that fill a variable' = { Get-Item 'x' -OutVariable ov1 -ErrorVariable +ev1 -WarningVariable 'wv1' -InformationVariable:iv1 -PipelineVariable pv1 | ForEach-Object { "$ov1$ev1$wv1$iv1$pv1" } }
    'their aliases, and a shortened name' = { Get-Item 'x' -ov ov2 -ev ev2 -wv wv2 -iv iv2 -pv pv2 -ErrorVar ev3 | ForEach-Object { "$ov2$ev2$wv2$iv2$pv2$ev3" } }
    'Set-Variable and New-Variable with a literal name' = { Set-Variable sv1 1; Set-Variable -Value 2 -Name sv2; New-Variable -Force 'nv1' 3; Set-Variable -Name sv3, sv4 -Value 1; sv sv5 1; Set-Variable -ErrorAction Stop -OutVariable sv6 sv7 1; Microsoft.PowerShell.Utility\Set-Variable sv8 1; "$sv1$sv2$nv1$sv3$sv4$sv5$sv6$sv7$sv8" }
    'Tee-Object, -SessionVariable, -ResponseHeadersVariable and -StatusCodeVariable' = { 1 | Tee-Object -Variable tee1; Invoke-RestMethod 'x' -SessionVariable se1 -ResponseHeadersVariable rh1 -StatusCodeVariable st1; "$tee1$se1$rh1$st1" }
    'Import-LocalizedData, by name and by position, and a data block' = { Import-LocalizedData -BindingVariable text1; Import-LocalizedData text2; data text3 { 'x' }; "$text1$text2$text3" }
    '[ref]' = { param($Id) $null = [int]::TryParse($Id, [ref]$number); $number }
    'automatic variables' = { param($Id) @($Id) | ForEach-Object { $_; $PSItem }; if ('a' -match 'a') { $Matches[0] }; cmd /c exit 0; $LASTEXITCODE; $args; $input; $PSBoundParameters.Count; $MyInvocation; $Error; $PID; $HOME; $Host; $PSVersionTable; $?; $^; $$; $null; $true; $false; $switch; $foreach; $this; $PSCmdlet; $OFS; $PROFILE; $Event; $EventArgs; $Sender; $EventSubscriber; $SourceIdentifier; $ExecutionContext; $PSScriptRoot; $NestedPromptLevel; $StackTrace }
    'preference variables' = { $ErrorActionPreference; $VerbosePreference; $ProgressPreference; $InformationPreference; $ConfirmPreference; $WhatIfPreference; $OutputEncoding; $PSDefaultParameterValues; $PSModuleAutoLoadingPreference }
    'automatic variables only one of 5.1 and 7 has' = { if ($IsWindows -or $IsLinux -or $IsMacOS -or $IsCoreCLR) { $PSStyle }; $PSNativeCommandUseErrorActionPreference; $PSNativeCommandArgumentPassing; $EnabledExperimentalFeatures; $ConsoleFileName; $MaximumErrorCount }
    'drive-qualified names, $global: ones and the kit''s own' = { $env:TEMP; ${function:prompt}; $variable:x; $global:shared; $PkCancelToken; $global:PkWorkerQueue }
    '$script: and $local: names the worker assigns itself' = { $script:top = 1; $script:top; $top; $local:here = 2; $here }
    'a method and a static member' = { param($Id) $Id.ToString(); [Environment]::NewLine; $h = @{}; $h.Key = 1; $h['x'] = 2; $h }
}
foreach ($blName in $blClean.Keys) {
    $blFound = Get-HarnessUndeclared $blClean[$blName]
    Test-Assert ($blFound -eq '') ("not flagged: " + $blName + " (flagged: '" + $blFound + "')")
}
# And these read something they don't.
$blFlagged = [ordered]@{
    'a plain read'                        = @('prefix', { param($Id) $prefix + $Id })
    'in a string'                         = @('prefix', { param($Id) "[$prefix$Id] $($Id)" })
    'in a nested block and a function'    = @('blOuter,blInner', { param($Id) $sb = { $blOuter }; function Get-It { $blInner }; & $sb; Get-It })
    'a splat'                             = @('options', { param($Id) Get-Item @options })
    'a member or an element of one'       = @('cfg,list,map', { param($Id) $cfg.Path; $list[0]; $map['x'] = $Id })
    'a default value'                     = @('fallback', { param($Id, $Name = $fallback) $Name })
    'each name once, at its first line'   = @('blOne,blTwo', { param($Id) $blOne; $blTwo; $blOne; $BLONE })
    'a name set by a name that isn''t literal' = @('made', { param($Id) Set-Variable -Name $Id -Value 1; $made })
    'the value given to Set-Variable, not its name' = @('val', { param($Id) Set-Variable -Name x -Value 'val'; $x; $val })
}
foreach ($blName in $blFlagged.Keys) {
    $blFound = Get-HarnessUndeclared $blFlagged[$blName][1]
    Test-Assert ($blFound -eq $blFlagged[$blName][0]) ("flagged: " + $blName + " (flagged: '" + $blFound + "', expected '" + $blFlagged[$blName][0] + "')")
}

# '# pk:ignore' accepts the line; another line's read of it is still flagged.
$blFound = Get-HarnessUndeclared ([scriptblock]::Create("param(`$Id)`n. `$env:PK_HELPER`n`$fromHelper + `$Id  # pk:ignore"))
Test-Assert ($blFound -eq '') ("'# pk:ignore' on the line accepts it (flagged: '" + $blFound + "')")
$blFound = Test-PkWorkerSafety -WorkerScript ([scriptblock]::Create("param(`$Id)`n`$fromHelper  # pk:ignore`n`$fromHelper"))
Test-Assert ($blFound.Count -eq 1 -and $blFound[0].Line -eq 3 -and $blFound[0].Where -eq 'worker script') ("but not the same name on another line (" + $blFound.Count + " finding(s))")
# Functions named in -SharedFunctionNames aren't checked for this: one reading
# its caller's variables is ordinary PowerShell.
function Get-HarnessReadsCaller { return $callersVariable }
$blFound = Get-HarnessUndeclared { param($Id) Get-HarnessReadsCaller } @('Get-HarnessReadsCaller')
Test-Assert ($blFound -eq '') ("shared functions aren't checked for it (flagged: '" + $blFound + "')")
# $script: in a nested block is flagged once, by its own rule.
$blFound = Get-HarnessUndeclared { param($Id) $sb = { $script:blNested }; & $sb }
Test-Assert ($blFound -eq 'ScriptVariable') ("`$script: in a nested block is one finding, not two ('" + $blFound + "')")

# A worker reading a caller's variable is told to pass it as a job value; one
# made with .GetNewClosure() is also told that the closure doesn't carry the
# variable into a worker.
$blPrefix = 'P'
$blPlain = { param($Id) "[$blPrefix$Id]" }
$blFound = Test-PkWorkerSafety -WorkerScript $blPlain
$blPlainText = @($blFound | ForEach-Object { $_.Text }) -join '; '
$blFound = Test-PkWorkerSafety -WorkerScript $blPlain.GetNewClosure()
$blClosureText = @($blFound | ForEach-Object { $_.Text }) -join '; '
Test-Assert ($blPlainText -like '*$blPrefix*job value*' -and $blPlainText -notlike '*GetNewClosure*') ("the message says to pass it as a job value (" + $blPlainText + ")")
Test-Assert ($blClosureText -like '*$blPrefix*GetNewClosure() doesn''t carry*job value*') ("and for a closure, that .GetNewClosure() doesn't carry variables into a worker (" + $blClosureText + ")")
$blResults = [System.Collections.Generic.List[object]]::new(); $blThrew = ''
try { $null = Invoke-PkRunspaceBatch -MaxConcurrent 1 -JobParams @{ Id = 1 } -WorkerScript $blPlain.GetNewClosure() -ResultHandler { param($r) $blResults.Add($r) }.GetNewClosure() } catch { $blThrew = [string]$_ }
Test-Assert ($blThrew -like '*worker-safety rules*$blPrefix*' -and $blResults.Count -eq 0) ("a closure worker that would lose its variable is refused before anything runs (results " + ($blResults -join ',') + ", error: " + $blThrew + ")")
$blResults.Clear()
$null = Invoke-PkRunspaceBatch -MaxConcurrent 1 -JobParams @{ Id = 1 } -WorkerScript $blPlain -CheckWorkerSafety:$false -ResultHandler { param($r) $blResults.Add($r) }.GetNewClosure()
Test-Assert ($blResults.Count -eq 1 -and $blResults[0] -eq '[1]') ("with the check off it runs, and reads it as empty (" + ($blResults -join ',') + ")")
Reset-Harness
Write-Host ""
}

# ==============================================================================
if (Test-HarnessSection 'BM' "the module made from the kit") {
# Build/New-ParallelKitModule.ps1 and what it makes, whichever way the harness
# itself loaded the kit. -AsModule runs the other sections on that module.
$bmGenerator = Join-Path $PSScriptRoot 'Build\New-ParallelKitModule.ps1'
$bmDir = Join-Path $env:TEMP ("pk-harness-bm-" + $PID)
$null = New-Item -ItemType Directory -Force -Path $bmDir
$bmText = [System.IO.File]::ReadAllText($kitPs1)
$bmVersion = [regex]::Match($bmText, '(?m)^# Version (\d+\.\d+(?:\.\d+)?)\b').Groups[1].Value
# A version folder named after the manifest's version, as Install-Module makes:
# Import-Module by name doesn't find the module in one that isn't.
$bmModuleVersion = Get-HarnessModuleVersion $bmVersion

function Get-BmBuildCommand([string]$Source, [string]$Out) {
    return @{ FilePath = $selfExe; Arguments = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $bmGenerator, '-SourcePath', $Source, '-OutputDirectory', $Out); Out = $Out }
}
function New-BmFile([string]$Name, [string]$Text) {
    $path = Join-Path $bmDir $Name
    [System.IO.File]::WriteAllText($path, $Text, [System.Text.UTF8Encoding]::new($false))
    return $path
}
$oldModulePath = $env:PSModulePath
try {

# The same bytes every time, with LF or CRLF, and only the wrapper gone.
$bmMods = Join-Path $bmDir 'mods'
$bmBuilt = Join-Path $bmMods ('ParallelKit\' + $bmModuleVersion)
$bmLf = New-BmFile 'lf.ps1' $bmText.Replace("`r`n", "`n")
$bmCrlf = New-BmFile 'crlf.ps1' $bmText.Replace("`r`n", "`n").Replace("`n", "`r`n")
$bmBuilds = Invoke-PkProcessBatch -MaxConcurrent 4 -Commands @((Get-BmBuildCommand $kitPs1 $bmBuilt), (Get-BmBuildCommand $kitPs1 (Join-Path $bmDir 'again')), (Get-BmBuildCommand $bmLf (Join-Path $bmDir 'lf')), (Get-BmBuildCommand $bmCrlf (Join-Path $bmDir 'crlf')))
$bmErrors = @($bmBuilds.Results | ForEach-Object { [string]$_.Stderr } | Where-Object { $_ }) -join '; '
$bmHashes = @($bmBuilds.Results | ForEach-Object { if ($_.ExitCode -eq 0) { (Get-FileHash -LiteralPath (Join-Path $_.Command['Out'] 'ParallelKit.psm1')).Hash + (Get-FileHash -LiteralPath (Join-Path $_.Command['Out'] 'ParallelKit.psd1')).Hash } else { 'exit ' + $_.ExitCode } })
Test-Assert ($bmHashes.Count -eq 4 -and @($bmHashes | Select-Object -Unique).Count -eq 1 -and $bmHashes[0] -notlike 'exit*') ("the module is the same every time it's built, from LF or CRLF (" + $bmErrors + ")")
$bmLeft = [System.IO.File]::ReadAllText((Join-Path $bmBuilt 'ParallelKit.psm1')).Replace("`r`n", "`n").TrimEnd("`n")
$bmWant = $bmText.Replace("`r`n", "`n").Replace("Get-Module -Name ParallelKit | Remove-Module`nNew-Module -Name ParallelKit -ErrorAction Stop -ScriptBlock {`n", '').Replace("`n} | Import-Module -Global", '').TrimEnd("`n")
Test-Assert ($bmLeft -ceq $bmWant) "it's the .ps1 without the in-memory wrapper, and nothing else changed"

# A .ps1 that doesn't look as expected is refused, with the output left alone.
$bmN = "`n"
if ($bmText.Contains("`r`n")) { $bmN = "`r`n" }
$bmRemove = 'Get-Module -Name ParallelKit | Remove-Module'
$bmOpen = 'New-Module -Name ParallelKit -ErrorAction Stop -ScriptBlock {'
$bmClose = '} | Import-Module -Global'
$bmCases = [ordered]@{
    'the Remove-Module line gone'     = $bmText.Replace($bmRemove + $bmN, '')
    'the New-Module line reworded'    = $bmText.Replace($bmOpen, 'New-Module -Name ParallelKit -ScriptBlock {')
    'the closing line reworded'       = $bmText.Replace($bmClose, '} | Import-Module')
    'code after the wrapper'          = $bmText + $bmN + 'Write-Output 1' + $bmN
    'code before the wrapper'         = $bmText.Replace($bmRemove, '$x = 1' + $bmN + $bmRemove)
    'a line inside the wrapper lines' = $bmText.Replace($bmRemove, $bmRemove + $bmN + '$x = 1')
    'the language mode check gone'    = [regex]::Replace($bmText, '(?s)if \(\$ExecutionContext\.SessionState\.LanguageMode.*?\n\}\r?\n', '')
    'a syntax error'                  = $bmText.Replace('function Set-PkMessageHandler {', 'function Set-PkMessageHandler { (')
    'an empty file'                   = ''
    'a character that isn''t ASCII'   = $bmText.Replace('# ParallelKit - parallel', ('# ParallelKit ' + [char]0x2014 + ' parallel'))
    'versions that differ'            = $bmText.Replace("`$version = [version]'" + $bmVersion + "'", "`$version = [version]'99.9'")
    'no version line'                 = $bmText.Replace('# Version ' + $bmVersion, '# V ' + $bmVersion)
    'an export that isn''t there'     = $bmText.Replace("'Set-PkMessageHandler', 'Write-PkMessage',", "'Set-PkMessageHandler', 'Write-PkMessageX',")
    'an export listed twice'          = $bmText.Replace("'Set-PkMessageHandler', 'Write-PkMessage',", "'Set-PkMessageHandler', 'Set-PkMessageHandler',")
    'an export that isn''t a name'    = $bmText.Replace("'Set-PkMessageHandler', 'Write-PkMessage',", "`$x, 'Write-PkMessage',")
    'no Export-ModuleMember'          = [regex]::Replace($bmText, '(?s)Export-ModuleMember -Function @\(.*?\)\r?\n', '')
    'an Import-Module left inside'    = $bmText.Replace('function Set-PkMessageHandler {', 'function Get-PkX { Import-Module Foo }' + $bmN + 'function Set-PkMessageHandler {')
    'a function defined twice'        = $bmText.Replace('function Set-PkMessageHandler {', 'function Write-PkMessage { }' + $bmN + 'function Set-PkMessageHandler {')
}
$bmUnchanged = @($bmCases.Keys | Where-Object { $bmCases[$_] -ceq $bmText })
Test-Assert ($bmUnchanged.Count -eq 0) ("every edit below changes the kit's text (not: " + ($bmUnchanged -join ', ') + ")")
$bmCommands = @(foreach ($name in $bmCases.Keys) {
    $out = Join-Path $bmDir ('case-' + [guid]::NewGuid().ToString('N'))
    $null = New-Item -ItemType Directory -Path $out
    [System.IO.File]::WriteAllText((Join-Path $out 'ParallelKit.psm1'), 'earlier')
    $command = Get-BmBuildCommand (New-BmFile ([System.IO.Path]::GetFileName($out) + '.ps1') $bmCases[$name]) $out
    $command['Case'] = $name
    $command
})
$bmMissed = [System.Collections.Generic.List[string]]::new()
foreach ($r in (Invoke-PkProcessBatch -MaxConcurrent 4 -Commands $bmCommands).Results) {
    $kept = [System.IO.File]::ReadAllText((Join-Path $r.Command['Out'] 'ParallelKit.psm1')) -eq 'earlier' -and -not (Test-Path -LiteralPath (Join-Path $r.Command['Out'] 'ParallelKit.psd1'))
    if ($r.ExitCode -ne 1 -or -not $kept -or [string]$r.Stderr -notlike '*nothing was written*') { $bmMissed.Add($r.Command['Case'] + ' (exit ' + $r.ExitCode + ', output kept ' + $kept + ': ' + ([string]$r.Stderr).Trim() + ')') }
}
Test-Assert ($bmMissed.Count -eq 0) ("a .ps1 that doesn't look as expected is refused with a message, writing nothing (" + $bmCases.Count + " cases; not: " + ($bmMissed -join '; ') + ")")

# The manifest.
# Test-ModuleManifest also checks the version folder is named after the
# manifest's version, and throws if it isn't.
$bmManifestError = ''
try {
    $bmManifest = Test-ModuleManifest -Path (Join-Path $bmBuilt 'ParallelKit.psd1') -ErrorAction Stop
} catch {
    $bmManifestError = [string]$_
    $bmManifest = [pscustomobject]@{ Version = $null; ExportedFunctions = @{}; PowerShellVersion = $null; Tags = @(); Author = ''; Guid = [guid]::Empty }
}
$bmExported = @($bmManifest.ExportedFunctions.Keys)
$bmDiffer = @($publicFunctions | Where-Object { $bmExported -notcontains $_ }) + @($bmExported | Where-Object { $publicFunctions -notcontains $_ })
if ($bmManifestError) { $bmDiffer = @('none read: ' + $bmManifestError) }
Test-Assert ($bmManifestError -eq '' -and $bmManifest.Version -eq [version]$bmModuleVersion -and $bmDiffer.Count -eq 0 -and $bmManifest.PowerShellVersion -eq [version]'5.1') ("its manifest is valid, with the kit's version and public functions, in a folder named after its version (" + $bmManifest.Version + "; differ: " + ($bmDiffer -join ', ') + ")")
Test-Assert (@('PSEdition_Desktop', 'PSEdition_Core', 'Windows' | Where-Object { $bmManifest.Tags -notcontains $_ }).Count -eq 0 -and $bmManifest.Author -eq 'HalRiveria' -and $bmManifest.Guid -eq [guid]'1a05c60a-cafb-4e52-98e8-dd52affd2d61') ("and its identity: GUID, author and tags (" + ($bmManifest.Tags -join ', ') + ")")
# Three parts in the manifest's version, whatever the kit's has: a folder
# named after a two-part one isn't where 5.1's Install-Module puts it.
$bmVersionCases = [ordered]@{ '9.8' = '9.8.0'; '9.8.7' = '9.8.7' }
$bmVersionCommands = @(foreach ($v in $bmVersionCases.Keys) {
    $text = $bmText.Replace('# Version ' + $bmVersion + ' ', '# Version ' + $v + ' ').Replace("`$version = [version]'" + $bmVersion + "'", "`$version = [version]'" + $v + "'")
    $command = Get-BmBuildCommand (New-BmFile ('version-' + $v + '.ps1') $text) (Join-Path $bmDir ('version-' + $v))
    $command['Kit'] = $v
    $command
})
$bmVersionsWrong = @(foreach ($r in (Invoke-PkProcessBatch -MaxConcurrent 2 -Commands $bmVersionCommands).Results) {
    $got = 'exit ' + $r.ExitCode
    if ($r.ExitCode -eq 0) { $got = [regex]::Match([System.IO.File]::ReadAllText((Join-Path $r.Command['Out'] 'ParallelKit.psd1')), "ModuleVersion\s*=\s*'([^']*)'").Groups[1].Value }
    if ($got -cne $bmVersionCases[$r.Command['Kit']]) { $r.Command['Kit'] + ' gave ' + $got }
})
Test-Assert ($bmVersionCommands.Count -eq 2 -and $bmVersionsWrong.Count -eq 0) ("the manifest's version has three parts: 9.8 is 9.8.0, 9.8.7 stays (not: " + ($bmVersionsWrong -join '; ') + ")")

# The module loaded in fresh processes, by name and by path, and used as a
# caller would: -OnComplete and -ResultHandler are closures that call the kit's
# functions.
$env:PSModulePath = $bmMods + ';' + $oldModulePath
$bmUse = @'
try {
    $tag = 'ok'
    $b = Invoke-PkProcessBatch -Commands @(@{ FilePath = $env:ComSpec; Arguments = '/c exit 7' }) -OnComplete { param($c, $r) Write-PkMessage ('closure ' + $tag) }.GetNewClosure()
    $got = [System.Collections.Generic.List[object]]::new()
    $null = Invoke-PkRunspaceBatch -MaxConcurrent 1 -JobParams @(@{ N = 3 }) -WorkerScript { param($N) (Invoke-PkProcessWithTimeout -FilePath $env:ComSpec -Arguments ('/c exit ' + $N) -TimeoutMs 20000).ExitCode } -ResultHandler { param($r) $null = Test-PkCancelRequested; $got.Add($r) }.GetNewClosure()
    'batch=' + $b.Results[0].ExitCode + ' worker=' + ($got -join ',') + ' version=' + (Initialize-ParallelKit).Version
} catch { 'threw ' + $_ }
'@
$bmByPath = "Import-Module '" + (Join-Path $bmBuilt 'ParallelKit.psd1') + "'"
$bmConsumer = Join-Path $bmDir 'PkBmConsumer'
$null = New-Item -ItemType Directory -Force -Path $bmConsumer
[System.IO.File]::WriteAllText((Join-Path $bmConsumer 'PkBmConsumer.psm1'), "function Invoke-BmConsumer {`r`n" + $bmUse + "`r`n}`r`n")
[System.IO.File]::WriteAllText((Join-Path $bmConsumer 'PkBmConsumer.psd1'), "@{ RootModule = 'PkBmConsumer.psm1'; ModuleVersion = '1.0'; GUID = '" + [guid]::NewGuid() + "'; FunctionsToExport = @('Invoke-BmConsumer'); RequiredModules = @('ParallelKit') }")
$bmScripts = [ordered]@{
    'imported by name'             = 'Import-Module ParallelKit' + "`r`n" + $bmUse
    'imported by path'             = $bmByPath + "`r`n" + $bmUse
    'not imported (auto-loaded)'   = $bmUse
    'required by another module'   = "Import-Module '" + (Join-Path $bmConsumer 'PkBmConsumer.psd1') + "'`r`nInvoke-BmConsumer"
    'imported, then -Force'        = "Import-Module ParallelKit`r`nImport-Module ParallelKit -Force`r`n" + $bmUse
    'imported, removed, imported'  = "Import-Module ParallelKit`r`nRemove-Module ParallelKit`r`nImport-Module ParallelKit`r`n" + $bmUse
    'imported, then dot-sourced'   = "Import-Module ParallelKit`r`n. '" + $kitPs1 + "'`r`n" + $bmUse
    'dot-sourced, then imported'   = ". '" + $kitPs1 + "'`r`nImport-Module ParallelKit`r`n" + $bmUse
}
$bmCommands = @(foreach ($name in $bmScripts.Keys) {
    $script = New-BmFile ('use-' + [guid]::NewGuid().ToString('N') + '.ps1') $bmScripts[$name]
    @{ FilePath = $selfExe; Arguments = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $script); Case = $name + ', -File' }
    @{ FilePath = $selfExe; Arguments = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-Command', ("& '" + $script + "'")); Case = $name + ', &' }
})
$bmMissed.Clear()
foreach ($r in (Invoke-PkProcessBatch -MaxConcurrent 4 -TimeoutSeconds 120 -Commands $bmCommands).Results) {
    $said = ([string]$r.Stdout + [string]$r.Stderr).Trim() -replace '\s+', ' '
    if ($said -notlike ('*closure ok*batch=7 worker=3 version=' + $bmVersion + '*')) { $bmMissed.Add($r.Command['Case'] + ': ' + $said) }
}
Test-Assert ($bmMissed.Count -eq 0) ("the module works however it's loaded, closures and workers included (" + $bmCommands.Count + " ways; not: " + ($bmMissed -join '; ') + ")")

# Only the public functions come out, with their help.
$bmShow = New-BmFile 'show.ps1' @'
Import-Module ParallelKit
$m = Get-Module ParallelKit
'functions=' + $m.ExportedFunctions.Count + ' others=' + ($m.ExportedVariables.Count + $m.ExportedAliases.Count + $m.ExportedCmdlets.Count) + ' private=' + [bool](Get-Command Start-PkProcessCore -ErrorAction SilentlyContinue) + ' help=' + (Get-Help Invoke-PkRun).Synopsis
'@
$bmShown = ([string](Invoke-PkProcessWithTimeout -FilePath $selfExe -Arguments @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $bmShow) -TimeoutMs 60000).Stdout).Trim() -replace '\s+', ' '
Test-Assert ($bmShown -like ('functions=' + $publicFunctions.Count + ' others=0 private=False help=Runs a block with graceful*')) ("and only its public functions come out (" + $bmShown + ")")

# A copy with other compiled types is refused, and the one loaded stays. The
# refusal doesn't stop the script by itself: only try/catch or
# $ErrorActionPreference does.
$bmOther = Join-Path $bmDir 'other'
$bmOtherText = [regex]::Replace([regex]::Replace($bmText, 'TypesVersion = \d+;', 'TypesVersion = 999;'), 'catch \{ 0 \} \}\) -ne \d+\)', 'catch { 0 } }) -ne 999)')
$bmOtherBuild = Invoke-PkProcessBatch -Commands @(Get-BmBuildCommand (New-BmFile 'other.ps1' $bmOtherText) $bmOther)
$bmStale = New-BmFile 'stale.ps1' ($bmByPath + "`r`ntry { Import-Module '" + (Join-Path $bmOther 'ParallelKit.psd1') + "'; 'loaded' } catch { 'refused ' + `$_ }`r`n" + $bmUse)
$bmStaleOut = ([string](Invoke-PkProcessWithTimeout -FilePath $selfExe -Arguments @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $bmStale) -TimeoutMs 60000).Stdout).Trim() -replace '\s+', ' '
Test-Assert ($bmOtherBuild.Results[0].ExitCode -eq 0 -and $bmStaleOut -like '*refused*a different version of the kit*batch=7 worker=3*') ("importing a copy with other compiled types is refused, and the one already loaded still works (" + $bmStaleOut + ")")

} finally {
    $env:PSModulePath = $oldModulePath
    Remove-Item -LiteralPath $bmDir -Recurse -Force -ErrorAction SilentlyContinue
}
Write-Host ""
}

# ==============================================================================
if (Test-HarnessSection 'BN' "the C# in Source/ and in ParallelKit.ps1 match") {
# Build/Update-ParallelKitCSharp.ps1's checks, on a copy of the kit and its
# sources in %TEMP%. -Compile needs the .NET SDK, so CI's C# job checks it.
$bnScript = Join-Path $PSScriptRoot 'Build\Update-ParallelKitCSharp.ps1'
$null = & $bnScript -Check 6>$null
Test-Assert ($LASTEXITCODE -eq 0) "ParallelKit.ps1's C# matches Source/*.cs (Build/Update-ParallelKitCSharp.ps1 -Check)"

$bnDir = Join-Path $env:TEMP ("pk-harness-bn-" + $PID)
try {
    $null = New-Item -ItemType Directory -Force -Path (Join-Path $bnDir 'Source')
    Copy-Item -LiteralPath $kitPs1 -Destination $bnDir
    Copy-Item -Path (Join-Path $PSScriptRoot 'Source\*.cs') -Destination (Join-Path $bnDir 'Source')
    $bnKit = Join-Path $bnDir 'ParallelKit.ps1'
    $bnCs = Join-Path $bnDir 'Source\PkConsoleQuickEdit.cs'
    $bnKitText = [System.IO.File]::ReadAllText($bnKit)
    $bnCsText = [System.IO.File]::ReadAllText($bnCs)

    # An edit to one .cs file: -Check fails, the update copies that one line
    # into its own block and nothing else, and -Check passes again.
    [System.IO.File]::WriteAllText($bnCs, $bnCsText.Replace('using System;', 'using System; // pk-harness-bn'))
    $null = & $bnScript -Root $bnDir -Check 6>$null
    $bnStale = $LASTEXITCODE
    $null = & $bnScript -Root $bnDir 6>$null
    $bnUpdated = [System.IO.File]::ReadAllText($bnKit)
    $null = & $bnScript -Root $bnDir -Check 6>$null
    $bnFresh = $LASTEXITCODE
    $bnAt = $bnKitText.IndexOf('using System;', $bnKitText.IndexOf("'PkConsoleQuickEdit'"))
    $bnExpected = $bnKitText.Substring(0, $bnAt) + 'using System; // pk-harness-bn' + $bnKitText.Substring($bnAt + 'using System;'.Length)
    Test-Assert ($bnStale -eq 1 -and $bnFresh -eq 0 -and $bnUpdated -ceq $bnExpected) ("an edited .cs file: -Check fails (exit " + $bnStale + "), the update changes only that line in its block (" + ($bnUpdated -ceq $bnExpected) + "), then -Check passes (exit " + $bnFresh + ")")

    # Refused, with a message: a line starting with '@, which would end the
    # here-string, and a block left without its file.
    [System.IO.File]::WriteAllText($bnCs, $bnCsText + "'@`r`n")
    $bnTerminator = ''
    try { $null = & $bnScript -Root $bnDir 6>$null } catch { $bnTerminator = [string]$_ }
    [System.IO.File]::WriteAllText($bnCs, $bnCsText)
    Rename-Item -LiteralPath $bnCs -NewName 'PkConsoleQuickEdit.txt'
    $bnMissing = ''
    try { $null = & $bnScript -Root $bnDir 6>$null } catch { $bnMissing = [string]$_ }
    Test-Assert ($bnTerminator -like "*line starting with '@*" -and $bnMissing -like '*has 3 Add-Type block(s) and Source has 2 .cs file(s)*' -and [System.IO.File]::ReadAllText($bnKit) -ceq $bnUpdated) ("the update refuses a line starting with '@ and a block without its file, and leaves ParallelKit.ps1 alone (" + $bnTerminator + " / " + $bnMissing + ")")
} finally {
    Remove-Item -LiteralPath $bnDir -Recurse -Force -ErrorAction SilentlyContinue
}
Write-Host ""
}

# ==============================================================================
if (Test-HarnessSection 'BO' "a program or working folder past 260 characters starts by its short name") {
# Windows won't start a program by a 260+ character path or in a 259+ folder;
# the kit retries with 8.3 short names, which exist only where the volume makes
# them, so those cases skip without.
Reset-Harness
$boPrefix = [string][char]92 + [char]92 + '?' + [char]92
$boRoot = Join-Path $env:TEMP ("pk-harness-bo-" + $PID)
$boDir = $boRoot
foreach ($c in 'a', 'b', 'c', 'd', 'e') { $boDir = Join-Path $boDir ([string]$c * 60) }
$boExe = Join-Path $boDir 'pk-bo-cmd.exe'
$boText = Join-Path $boDir 'pk-bo-text.exe'
$boMissing = Join-Path $boDir 'pk-bo-missing.exe'
# The same paths with \..\ and \.\ in them; paths long only because of those
# ($boPad goes into a folder and back out, five times); and a folder whose names
# are all short already, so its 8.3 form is no shorter.
$boDots = $boDir + '\..\' + ('e' * 60) + '\.'
$boPad = $boRoot + ('\' + ('a' * 60) + '\..') * 5
$boPlain = $boRoot + '\pkbofold' * 28
try {
    $null = [System.IO.Directory]::CreateDirectory($boPrefix + $boDir)
    [System.IO.File]::Copy($cmdExe, $boPrefix + $boExe)
    [System.IO.File]::Copy($cmdExe, (Join-Path $boRoot 'pk-bo-cmd.exe'))
    $null = [System.IO.Directory]::CreateDirectory($boPrefix + $boPlain)
    [System.IO.File]::Copy($cmdExe, $boPrefix + $boPlain + '\pkbocmd.exe')
    # Short name or not, Windows can't run this one: not a program.
    [System.IO.File]::WriteAllText($boPrefix + $boText, 'not a program')
    $boShortNames = [bool](@(& $cmdExe /d /c ('dir /x /ad "' + $boRoot + '"')) -match '\sAAAAAA~\d+\s')
    Test-Assert ($boExe.Length -ge 260 -and $boDir.Length -ge 259) ("the test program's path is " + $boExe.Length + " characters, its folder " + $boDir.Length)

    $boCommandLine = '/d /c echo %CMDCMDLINE%& exit 7'
    $boCommands = @(
        @{ Name = 'program'; FilePath = $boExe; Arguments = $boCommandLine }
        @{ Name = 'folder'; FilePath = $cmdExe; Arguments = '/d /c cd& exit 7'; WorkingDirectory = $boDir }
        @{ Name = 'both'; FilePath = $boExe; Arguments = '/d /c cd& exit 7'; WorkingDirectory = $boDir }
        @{ Name = 'missing'; FilePath = $boMissing; Arguments = '/d /c exit 7' }
        @{ Name = 'not a program'; FilePath = $boText; Arguments = '/d /c exit 7' }
        @{ Name = 'missing folder'; FilePath = $cmdExe; Arguments = '/d /c exit 7'; WorkingDirectory = (Join-Path $boDir 'pk-bo-missing') }
        @{ Name = 'dots, program'; FilePath = ($boDots + '\pk-bo-cmd.exe'); Arguments = $boCommandLine }
        @{ Name = 'dots, folder'; FilePath = $cmdExe; Arguments = '/d /c cd& exit 7'; WorkingDirectory = $boDots }
        @{ Name = 'long through dots, program'; FilePath = ($boPad + '\pk-bo-cmd.exe'); Arguments = $boCommandLine }
        @{ Name = 'long through dots, folder'; FilePath = $cmdExe; Arguments = '/d /c cd& exit 7'; WorkingDirectory = $boPad }
        @{ Name = 'long through dots, missing'; FilePath = ($boPad + '\pk-bo-missing.exe'); Arguments = '/d /c exit 7' }
        @{ Name = 'dots, no shorter name'; FilePath = ($boPlain + '\.\pkbocmd.exe'); Arguments = '/d /c exit 7' }
        @{ Name = 'only the program shortens'; FilePath = ($boPad + '\pk-bo-cmd.exe'); Arguments = '/d /c exit 7'; WorkingDirectory = $boPlain }
    )
    foreach ($boPath in 'job', 'fallback') {
        [PkChildProcessJob]::TestUseProcessStart = ($boPath -eq 'fallback')
        try { $boBatch = Invoke-PkProcessBatch -Commands $boCommands -MaxConcurrent 2 }
        finally { [PkChildProcessJob]::TestUseProcessStart = $false }
        $boRows = @{}
        foreach ($br in $boBatch.Results) { $boRows[$br.Command['Name']] = $br }
        $boLabel = $(if ($boPath -eq 'job') { 'CreatedInJob' } else { 'Process.Start' })

        if ($boShortNames) {
            # The program runs by its short name, with nothing added to its
            # command line: no long path in front of the arguments.
            $r = $boRows['program']
            $boLine = ([string]$r.Stdout).Trim()
            Test-Assert ($null -eq $r.StartError -and $r.ExitCode -eq 7 -and $boLine -match '^"[^"]*\\EEEEEE~\d\\PK-BO-~\d\.EXE" /d /c echo ') ("a program past 260 characters runs by its short name, its arguments as given, " + $boLabel + " (exit " + $r.ExitCode + ", " + $(if ($r.StartError) { $r.StartError } else { $boLine }) + ")")
            $r = $boRows['folder']
            $boCd = ([string]$r.Stdout).Trim()
            Test-Assert ($null -eq $r.StartError -and $r.ExitCode -eq 7 -and $boCd -like '*\EEEEEE~*') ("a working folder past 259 characters is used by its short name, " + $boLabel + " (exit " + $r.ExitCode + ", " + $(if ($r.StartError) { $r.StartError } else { $boCd }) + ")")
            $r = $boRows['both']
            Test-Assert ($null -eq $r.StartError -and $r.ExitCode -eq 7 -and ([string]$r.Stdout).Trim() -ceq $boCd) ("and both at once, " + $boLabel + " (exit " + $r.ExitCode + ", " + $(if ($r.StartError) { $r.StartError } else { ([string]$r.Stdout).Trim() }) + ")")
            $r = $boRows['dots, program']
            $boLine = ([string]$r.Stdout).Trim()
            Test-Assert ($null -eq $r.StartError -and $r.ExitCode -eq 7 -and $boLine -match '^"[^"]*\\EEEEEE~\d\\PK-BO-~\d\.EXE" /d /c echo ') ("so does one with \..\ and \.\ in its path, " + $boLabel + " (exit " + $r.ExitCode + ", " + $(if ($r.StartError) { $r.StartError } else { $boLine }) + ")")
            $r = $boRows['dots, folder']
            Test-Assert ($null -eq $r.StartError -and $r.ExitCode -eq 7 -and ([string]$r.Stdout).Trim() -ceq $boCd) ("and a working folder with them, " + $boLabel + " (exit " + $r.ExitCode + ", " + $(if ($r.StartError) { $r.StartError } else { ([string]$r.Stdout).Trim() }) + ")")
        } else {
            Test-Skip ("a program and a working folder past 260 characters, by their short names, " + $boLabel + ": " + $env:TEMP + "'s volume doesn't make 8.3 short names")
        }

        # Under the limit once \..\ is worked out: the start uses that path,
        # with or without short names on the volume.
        $r = $boRows['long through dots, program']
        $boLine = ([string]$r.Stdout).Trim()
        Test-Assert ($r.Command['FilePath'].Length -ge 260 -and $null -eq $r.StartError -and $r.ExitCode -eq 7 -and $boLine -like ('"' + $boRoot + '\pk-bo-cmd.exe" /d /c echo *')) ("a program whose path is past 260 characters only through \..\ runs by the path without it, " + $boLabel + " (exit " + $r.ExitCode + ", " + $(if ($r.StartError) { $r.StartError } else { $boLine }) + ")")
        $r = $boRows['long through dots, folder']
        Test-Assert ($null -eq $r.StartError -and $r.ExitCode -eq 7 -and ([string]$r.Stdout).Trim() -eq $boRoot) ("and a working folder like that, " + $boLabel + " (exit " + $r.ExitCode + ", " + $(if ($r.StartError) { $r.StartError } else { ([string]$r.Stdout).Trim() }) + ")")
        $r = $boRows['long through dots, missing']
        Test-Assert ($null -ne $r.StartError -and $r.StartError -like '*cannot find the file specified*' -and $r.StartError -notlike '*Use a shorter path*' -and $r.StartError -notlike '*too long*') ("one like that that doesn't exist is reported as not found, not as too long, " + $boLabel + " (" + $r.StartError + ")")
        $r = $boRows['dots, no shorter name']
        Test-Assert ($r.StartError -like "*The program's path is * characters: *Use a shorter path.") ("a path whose 8.3 form is still too long fails saying the length is why, " + $boLabel + " (" + $(if ($r.StartError) { $r.StartError } else { "exit " + $r.ExitCode }) + ")")
        $r = $boRows['only the program shortens']
        Test-Assert ($r.StartError -like "*The working folder's path is * characters: *Use a shorter path.") ("a working folder that's too long is named as the reason even when the program's path could be shortened, " + $boLabel + " (" + $(if ($r.StartError) { $r.StartError } else { "exit " + $r.ExitCode }) + ")")

        # No short name (the file doesn't exist), or the short name fails
        # too (not a program): the error is the first try's, for the path
        # given. Without a short name it also says the length is why.
        foreach ($boCase in @(@{ N = 'missing'; Note = "*The program's path is * characters: Windows won't start a program by a path of 260 or more*Use a shorter path." }, @{ N = 'not a program'; Note = $null }, @{ N = 'missing folder'; Note = "*The working folder's path is * characters: Windows won't start a program in a folder of 259 or more*Use a shorter path." })) {
            $r = $boRows[$boCase.N]
            $boGiven = $r.Command['FilePath']
            $boNoteRight = $(if ($null -ne $boCase.Note) { $r.StartError -like $boCase.Note } else { $r.StartError -notlike '*Use a shorter path*' })
            Test-Assert ($null -ne $r.StartError -and $r.StartError -like ("Start-PkProcess: could not start '" + $boGiven + "': *") -and $r.StartError -notlike '*\EEEEEE~*' -and $r.StartError -notlike '*PK-BO-~*' -and $boNoteRight -and $null -eq $r.ExitCode) ("a " + $boCase.N + " past 260 characters fails with the error for the path given" + $(if ($null -ne $boCase.Note) { ", saying the length is why" } else { "" }) + ", " + $boLabel + " (" + $r.StartError + ")")
        }
    }
    if ($boShortNames) {
        # The other entry points start through the same code.
        $boTimeout = $null
        $boTimeoutError = ''
        try { $boTimeout = Invoke-PkProcessWithTimeout -FilePath $boExe -Arguments '/d /c cd& exit 7' -WorkingDirectory $boDir } catch { $boTimeoutError = [string]$_ }
        Test-Assert ($null -ne $boTimeout -and $boTimeout.ExitCode -eq 7 -and ([string]$boTimeout.Stdout).Trim() -like '*\EEEEEE~*') ("Invoke-PkProcessWithTimeout too (" + $(if ($null -ne $boTimeout) { "exit " + $boTimeout.ExitCode } else { $boTimeoutError }) + ")")
    }
} finally {
    [PkChildProcessJob]::TestUseProcessStart = $false
    Remove-Item -LiteralPath $boRoot -Recurse -Force -ErrorAction SilentlyContinue
}
Write-Host ""
}

Set-PkMessageHandler -Handler $null
Reset-PkAbortState
} finally {
    $env:TEMP = $savedTemp; $env:TMP = $savedTmp; $env:PSModulePath = $savedModulePath
    # The watchdog's file is in it, and that being gone tells it the run is over.
    if (-not (Remove-HarnessTemp $harnessTemp)) { Write-Host ("(left " + $harnessTemp + ": something in it is still in use. The next run deletes it.)") }
}

Write-Host "==============================================="
$skipText = ""
if ($script:skipCount -gt 0) { $skipText = ", " + $script:skipCount + " skipped" }
if ($AsModule) { $skipText += ", as the module" }
if ($script:failCount -eq 0 -and $script:onlySections.Count -gt 0) {
    # Not "ALL PASSED": a filtered run mustn't read as a full one.
    Write-Host ("SECTIONS PASSED, NOT A FULL RUN  (" + ((@('A') + $script:onlySections | Select-Object -Unique) -join ', ') + ": " + $script:passCount + " assertions" + $skipText + ")") -ForegroundColor Yellow
} elseif ($script:failCount -eq 0) {
    Write-Host ("ALL PASSED  (" + $script:passCount + " assertions" + $skipText + ")") -ForegroundColor Green
} else {
    Write-Host ($script:failCount.ToString() + " FAILED, " + $script:passCount + " passed" + $skipText) -ForegroundColor Red
}
Write-Host "==============================================="

if ($script:failCount -gt 0) { exit 1 } else { exit 0 }
