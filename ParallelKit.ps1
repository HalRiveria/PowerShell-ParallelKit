# ParallelKit - parallel runspace jobs, bounded external-process dispatch, and
# graceful Ctrl+C/window-close handling for Windows PowerShell 5.1 and
# PowerShell 7.
#
# Version 4.3 - https://github.com/HalRiveria/PowerShell-ParallelKit
# (Initialize-ParallelKit reports the version too: change both together. The
# module's manifest takes it from here.)
# Copyright (c) 2026 HalRiveria. MIT License: keep this notice with any copy;
# the full text is in LICENSE in the repository.
#
# Use:   . "<path>\ParallelKit.ps1"     (the .ps1: dot-source it; it loads as an in-memory module)
#   or:  Import-Module ParallelKit       (the module made from it)
# Read README.md first: its two worker-code rules are what keep this from
# hanging or crashing.
#
# Works under Set-StrictMode: read job hashtables as $job['Name'], never
# $job.Name, which throws there for a key that isn't set. State lives in the
# static [PkState] class, not $script: variables: a kit function called from a
# .GetNewClosure() block can find its $script: scope empty.

# Add-Type needs FullLanguage: say so, rather than fail on Add-Type's error.
if ($ExecutionContext.SessionState.LanguageMode -ne 'FullLanguage') {
    throw ("ParallelKit: this PowerShell session runs in " + $ExecutionContext.SessionState.LanguageMode + " mode, but the kit needs FullLanguage " +
        "(it compiles C# with Add-Type). This is usually set by AppLocker or Windows Defender Application Control policy. " +
        "Ask whoever manages the machine to allow this script, or run it where that policy doesn't apply.")
}

# Loaded as an in-memory module, so the kit's own variables and helpers stay out
# of your session. New-Module's -ErrorAction Stop makes a throw in here stop the
# script that loads the kit; Build/New-ParallelKitModule.ps1 leaves this wrapper
# out.
Get-Module -Name ParallelKit | Remove-Module
New-Module -Name ParallelKit -ErrorAction Stop -ScriptBlock {

# ==============================================================================
#  Native types (guarded so the kit can be loaded more than once)
# ==============================================================================
# The C# below is copied from Source/<Type>.cs by
# Build/Update-ParallelKitCSharp.ps1: edit it there, then run that script.

if (-not ([System.Management.Automation.PSTypeName]'PkConsoleCtrl').Type) {
    Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Threading;

public static class PkConsoleCtrl
{
    public delegate bool HandlerRoutine(uint ctrlType);

    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool SetConsoleCtrlHandler(HandlerRoutine handler, bool add);

    // Set by the handler (or Request-PkAbort); polled by PowerShell code.
    public static volatile bool AbortRequested = false;
    public static volatile bool IsCloseEvent   = false;   // true = window close/logoff/shutdown, false = Ctrl+C

    // The handler only acts while a run is active.
    public static volatile bool RunActive = false;

    // On a window close, logoff or shutdown the handler parks on this until
    // the run ends, since the process dies as soon as the handler returns.
    // Ctrl+C never parks.
    public static readonly ManualResetEventSlim DrainComplete = new ManualResetEventSlim(false);
    public static int DrainWaitMs = 65000;

    // Ctrl+C presses: the first starts the abort, the second skips the wait for
    // running work (force-stops it now), the third goes to PowerShell, which
    // stops the script. A press within SkipDebounceMs of the last counted one
    // is ignored.
    public static volatile bool SkipDrain = false;
    public static volatile string PressedKey = null;   // "Ctrl+C" / "Ctrl+Break" once a press started the abort
    public static int SkipDebounceMs = 1000;
    private static long _lastPressTimestamp = 0;
    private static readonly object _pressLock = new object();

    private static HandlerRoutine _handler;   // strong ref so the GC can't collect it
    public static bool LastRegisterSucceeded = false;

    public static void Register()
    {
        // SetConsoleCtrlHandler is additive - drop the previous delegate
        // first so a second Register() can't leave an unrooted one behind.
        if (_handler != null) { SetConsoleCtrlHandler(_handler, false); }
        _handler = new HandlerRoutine(Handler);
        LastRegisterSucceeded = SetConsoleCtrlHandler(_handler, true);
    }

    private static bool Handler(uint ctrlType)
    {
        // 0=CTRL_C, 1=CTRL_BREAK, 2=CTRL_CLOSE, 5=CTRL_LOGOFF, 6=CTRL_SHUTDOWN
        if (!RunActive) { return false; }
        if (ctrlType == 0 || ctrlType == 1)
        {
            // Never park here: Windows delivers one console event at a time, so
            // a parked Ctrl+C would hold back the next press and a window close.
            return OnInterrupt(ctrlType == 1 ? "Ctrl+Break" : "Ctrl+C");
        }
        if (ctrlType == 2 || ctrlType == 5 || ctrlType == 6)
        {
            // IsCloseEvent BEFORE AbortRequested: a poller that sees
            // AbortRequested must already see the right IsCloseEvent.
            IsCloseEvent   = true;
            AbortRequested = true;
            DrainComplete.Wait(DrainWaitMs);
            return true;   // suppress the default OS action
        }
        return false;
    }

    // One Ctrl+C/Ctrl+Break press during a run. Public so tests can press it.
    // true = handled here; false = let PowerShell's own Ctrl+C stop the script.
    public static bool OnInterrupt(string key)
    {
        lock (_pressLock)
        {
            long now = System.Diagnostics.Stopwatch.GetTimestamp();
            if (!AbortRequested)
            {
                PressedKey = key;
                _lastPressTimestamp = now;
                AbortRequested = true;
                return true;
            }
            // An abort is already under way (an earlier press, Request-PkAbort
            // or a window close). A press too soon after the last counted one
            // is ignored.
            if (_lastPressTimestamp != 0)
            {
                double sinceLastMs = (now - _lastPressTimestamp) * 1000.0 / System.Diagnostics.Stopwatch.Frequency;
                if (sinceLastMs < SkipDebounceMs) { return true; }
            }
            _lastPressTimestamp = now;
            if (!SkipDrain) { SkipDrain = true; return true; }
            return false;
        }
    }

    public static void ResetPresses()
    {
        lock (_pressLock)
        {
            SkipDrain = false;
            PressedKey = null;
            _lastPressTimestamp = 0;
        }
    }
}

// Keeps the PC from idle-sleeping while a run is going. Per-thread: lifted
// by the same thread that set it, and dropped by Windows if the process ends.
public static class PkSleepBlock
{
    [DllImport("kernel32.dll")]
    private static extern uint SetThreadExecutionState(uint esFlags);
    public static bool Block()   { return SetThreadExecutionState(0x80000000u | 0x00000001u) != 0; }
    public static bool Unblock() { return SetThreadExecutionState(0x80000000u) != 0; }
}

// Main-thread bookkeeping. Static on purpose, not $script: variables: a
// function called from a .GetNewClosure() block can see an empty $script:
// scope.
public static class PkState
{
    public static bool AbortLatched = false;
    public static bool CloseAbort   = false;
    public static object MessageHandler = null;   // a PowerShell scriptblock, or null for the default

    // A session keeps the types it compiled first. Bump this, and the check
    // after the type definitions in ParallelKit.ps1, once in a release that
    // changes any of the kit's C#.
    public const int TypesVersion = 17;

    // Locked: Register-/Unregister-PkCancellationSource are callable from
    // worker runspaces, and List<T> is not safe for concurrent writers.
    private static readonly List<CancellationTokenSource> _sources = new List<CancellationTokenSource>();
    private static readonly object _sourcesLock = new object();

    public static void AddSource(CancellationTokenSource cts) { lock (_sourcesLock) { _sources.Add(cts); } }
    public static bool RemoveSource(CancellationTokenSource cts) { lock (_sourcesLock) { return _sources.Remove(cts); } }
    public static CancellationTokenSource[] SnapshotSources() { lock (_sourcesLock) { return _sources.ToArray(); } }
    public static int SourceCount { get { lock (_sourcesLock) { return _sources.Count; } } }

    // Get-PkCommandKind's answers for this session: whether Get-Module finds a
    // module by name, under "<PSModulePath>|<name>".
    public static readonly System.Collections.Concurrent.ConcurrentDictionary<string, bool> ModuleFound =
        new System.Collections.Concurrent.ConcurrentDictionary<string, bool>(StringComparer.OrdinalIgnoreCase);

    // Get-PkPredefinedVariable's answer for this session.
    public static HashSet<string> PredefinedVariables = null;
}
'@ -Language CSharp
}

if (-not ([System.Management.Automation.PSTypeName]'PkConsoleQuickEdit').Type) {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

// Console QuickEdit mode freezes the whole process while the user has text
// selected. Invoke-PkRun turns it off for the length of a run.
public static class PkConsoleQuickEdit
{
    private const int STD_INPUT_HANDLE = -10;
    private const uint ENABLE_QUICK_EDIT_MODE = 0x0040;
    private const uint ENABLE_EXTENDED_FLAGS  = 0x0080;

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern IntPtr GetStdHandle(int nStdHandle);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool GetConsoleMode(IntPtr hConsoleHandle, out uint lpMode);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool SetConsoleMode(IntPtr hConsoleHandle, uint dwMode);

    // 1 = on, 0 = off, -1 = can't tell (no real console).
    public static int GetEnabled()
    {
        IntPtr handle = GetStdHandle(STD_INPUT_HANDLE);
        if (handle == IntPtr.Zero || handle == new IntPtr(-1)) { return -1; }
        uint mode;
        if (!GetConsoleMode(handle, out mode)) { return -1; }
        return (mode & ENABLE_QUICK_EDIT_MODE) != 0 ? 1 : 0;
    }

    public static bool SetEnabled(bool enabled)
    {
        IntPtr handle = GetStdHandle(STD_INPUT_HANDLE);
        if (handle == IntPtr.Zero || handle == new IntPtr(-1)) { return false; }
        uint mode;
        if (!GetConsoleMode(handle, out mode)) { return false; }
        if (enabled) { mode |= ENABLE_QUICK_EDIT_MODE; } else { mode &= ~ENABLE_QUICK_EDIT_MODE; }
        mode |= ENABLE_EXTENDED_FLAGS;
        return SetConsoleMode(handle, mode);
    }
}
'@ -Language CSharp
}

if (-not ([System.Management.Automation.PSTypeName]'PkChildProcessJob').Type) {
    Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
using System.Runtime.CompilerServices;
using Microsoft.Win32.SafeHandles;

public sealed class PkStartedProcess
{
    public Process Process;
    public StreamReader Stdout;
    public StreamReader Stderr;
}

// Reads an output stream to its end on a thread of its own, so what has
// arrived can be taken at any time (Snapshot) while a leftover child holds it.
public sealed class PkStreamReadTask : Task<string>
{
    private sealed class Buffer
    {
        private readonly TextReader _reader;
        // Null once the text is kept: at a snapshot or at the end of the
        // stream, whichever comes first. The builder goes then, so the text
        // isn't held twice. With a cap, it holds the head (the first half).
        private StringBuilder _text = new StringBuilder();
        private string _kept;
        private readonly object _gate = new object();
        public volatile bool ReaderClosed;
        // The cap's tail: the last chars read, a ring once full, grown with the
        // output. _tailCap is 0 with no cap; it grows by one when the head
        // hands it the first half of a surrogate pair it can't keep.
        private readonly int _headCap;
        private int _tailCap;
        private bool _headFull;
        private char[] _tail;
        private int _tailStart, _tailCount;
        private long _total, _dropped;
        public Buffer(TextReader reader, int maxChars)
        {
            _reader = reader;
            if (maxChars > 0) { _headCap = maxChars / 2; _tailCap = maxChars - _headCap; }
        }
        public string Pump()
        {
            try
            {
                char[] chunk = new char[4096];
                int n;
                while ((n = _reader.Read(chunk, 0, chunk.Length)) > 0)
                {
                    lock (_gate) { if (_text != null) { Append(chunk, n); } }
                }
                return Keep(false);
            }
            finally
            {
                // Closes the pipe now rather than at the next garbage collection.
                try { _reader.Dispose(); ReaderClosed = true; }
                catch (Exception) { }   // a close that fails must not hide the read's own result or error
            }
        }
        // Under _gate.
        private void Append(char[] chunk, int n)
        {
            _total += n;
            if (_tailCap == 0) { _text.Append(chunk, 0, n); return; }
            int i = 0;
            if (!_headFull)
            {
                int take = Math.Min(_headCap - _text.Length, n);
                if (take == _headCap - _text.Length)
                {
                    _headFull = true;
                    // The head never ends on the first half of a surrogate
                    // pair: that half goes to the tail, and its slot too.
                    if (take > 0 && Char.IsHighSurrogate(chunk[take - 1])) { take--; _tailCap++; }
                }
                _text.Append(chunk, 0, take);
                i = take;
            }
            if (i < n) { AppendTail(chunk, i, n - i); }
        }
        // Under _gate. Until the ring is full it's filled in order from 0;
        // after, _tailStart is the oldest char.
        private void AppendTail(char[] src, int offset, int count)
        {
            if (_tailCount < _tailCap)
            {
                int take = Math.Min(_tailCap - _tailCount, count);
                int need = _tailCount + take;
                if (_tail == null || _tail.Length < need)
                {
                    long size = _tail == null ? 4096 : _tail.Length;
                    while (size < need) { size *= 2; }
                    Array.Resize(ref _tail, (int)Math.Min(size, _tailCap));
                }
                Array.Copy(src, offset, _tail, _tailCount, take);
                _tailCount += take; offset += take; count -= take;
            }
            if (count == 0) { return; }
            if (count >= _tailCap)
            {
                Array.Copy(src, offset + count - _tailCap, _tail, 0, _tailCap);
                _tailStart = 0;
                return;
            }
            int first = Math.Min(count, _tailCap - _tailStart);
            Array.Copy(src, offset, _tail, _tailStart, first);
            Array.Copy(src, offset + first, _tail, 0, count - first);
            _tailStart = (_tailStart + count) % _tailCap;
        }
        // Locked: the reader may be appending while Complete-PkProcess takes
        // it. A snapshot (the stream still open) leaves out a last char that
        // is the first half of a pair whose second half hasn't been read.
        public string Keep(bool snapshot)
        {
            lock (_gate)
            {
                if (_text != null)
                {
                    if (_tailCount > 0)
                    {
                        int skip = 0;
                        // Once the ring has wrapped, it can start on the second half of a pair.
                        if (_total > _text.Length + _tailCount && Char.IsLowSurrogate(_tail[_tailStart])) { skip = 1; }
                        for (int k = skip; k < _tailCount; k++) { _text.Append(_tail[(_tailStart + k) % _tailCap]); }
                        _tail = null; _tailCount = 0;
                    }
                    if (snapshot && _text.Length > 0 && Char.IsHighSurrogate(_text[_text.Length - 1])) { _text.Length--; }
                    _kept = _text.ToString();
                    _dropped = _total - _kept.Length;
                    _text = null;
                }
                return _kept;
            }
        }
        public int HeldLength { get { lock (_gate) { return _text != null ? _text.Length + _tailCount : _kept.Length; } } }
        public long DroppedChars { get { lock (_gate) { return _dropped; } } }
    }

    private readonly Buffer _buffer;
    private PkStreamReadTask(Buffer buffer) : base(new Func<string>(buffer.Pump), TaskCreationOptions.LongRunning) { _buffer = buffer; }

    // Harness only: n >= 0 lets n more Runs succeed, then makes the next throw
    // (0: the next one), as if its thread couldn't start; -1 is off.
    // TestFailRunDelayMs waits that long first.
    public static int TestFailRunAfter = -1;
    public static int TestFailRunDelayMs = 0;

    // maxChars: 0 for no cap.
    public static PkStreamReadTask Run(TextReader reader, int maxChars)
    {
        if (TestFailRunAfter >= 0 && Interlocked.Decrement(ref TestFailRunAfter) < 0)
        {
            if (TestFailRunDelayMs > 0) { Thread.Sleep(TestFailRunDelayMs); }
            throw new InvalidOperationException("Harness: a reader thread that can't start (TestFailRunAfter).");
        }
        PkStreamReadTask task = new PkStreamReadTask(new Buffer(reader, maxChars));
        task.Start(TaskScheduler.Default);
        return task;
    }

    // The text that has arrived so far, kept as the stream's text from then
    // on; all of it if the stream has already ended.
    public string Snapshot() { return _buffer.Keep(true); }

    // How many characters the cap left out of the kept text: 0 with no cap,
    // and until the text is kept (the end of the stream or a snapshot).
    public long DroppedChars { get { return _buffer.DroppedChars; } }

    // Test-only reads: how many characters the buffer holds, and whether the
    // reader has been closed.
    public int TestHeldLength { get { return _buffer.HeldLength; } }
    public bool TestReaderClosed { get { return _buffer.ReaderClosed; } }
}

// A Job Object with KILL_ON_JOB_CLOSE: everything in it dies when this process
// exits, force-kill included. Each program also gets a nested tree job, so
// KillTree ends it and everything it started, orphans included.
public static class PkChildProcessJob
{
    private const int JobObjectExtendedLimitInformation = 9;
    private const uint JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE = 0x2000;

    [StructLayout(LayoutKind.Sequential)]
    private struct JOBOBJECT_BASIC_LIMIT_INFORMATION
    {
        public long PerProcessUserTimeLimit;
        public long PerJobUserTimeLimit;
        public uint LimitFlags;
        public UIntPtr MinimumWorkingSetSize;
        public UIntPtr MaximumWorkingSetSize;
        public uint ActiveProcessLimit;
        public UIntPtr Affinity;
        public uint PriorityClass;
        public uint SchedulingClass;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct IO_COUNTERS
    {
        public ulong ReadOperationCount, WriteOperationCount, OtherOperationCount;
        public ulong ReadTransferCount, WriteTransferCount, OtherTransferCount;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct JOBOBJECT_EXTENDED_LIMIT_INFORMATION
    {
        public JOBOBJECT_BASIC_LIMIT_INFORMATION BasicLimitInformation;
        public IO_COUNTERS IoInfo;
        public UIntPtr ProcessMemoryLimit;
        public UIntPtr JobMemoryLimit;
        public UIntPtr PeakProcessMemoryUsed;
        public UIntPtr PeakJobMemoryUsed;
    }

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern IntPtr CreateJobObject(IntPtr lpJobAttributes, string lpName);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool SetInformationJobObject(IntPtr hJob, int infoClass, IntPtr lpInfo, uint cbInfoLength);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool AssignProcessToJobObject(IntPtr hJob, IntPtr hProcess);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool CloseHandle(IntPtr hObject);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool TerminateJobObject(IntPtr hJob, uint uExitCode);

    // A program's tree job, closed by ReleaseTree or, failing that, when its
    // Process object is collected. Without KILL_ON_JOB_CLOSE: closing it
    // leaves whatever is still running in the kit's job.
    private sealed class TreeJob : SafeHandleZeroOrMinusOneIsInvalid
    {
        public TreeJob(IntPtr h) : base(true) { SetHandle(h); }
        protected override bool ReleaseHandle() { return CloseHandle(handle); }
    }
    private static readonly ConditionalWeakTable<Process, TreeJob> _treeJobs = new ConditionalWeakTable<Process, TreeJob>();

    // Harness only: start without a tree job, have TryStart's first try with it
    // count as refused, or have KillTree's TerminateJobObject count as refused.
    public static bool TestNoTreeJob = false;
    public static bool TestRefuseTreeJob = false;
    public static bool TestFailTerminate = false;

    private static void AddTree(Process process, IntPtr treeJob)
    {
        try { _treeJobs.Add(process, new TreeJob(treeJob)); }
        catch (ArgumentException) { CloseHandle(treeJob); }   // already has one: a second Assign of the same Process
    }

    // Ends every process in the program's tree job; false with no tree job or
    // on a refusal. The job stays open until ReleaseTree, so a second KillTree
    // ends an empty job and succeeds.
    public static bool KillTree(Process process)
    {
        if (process == null) { return false; }
        TreeJob j;
        if (!_treeJobs.TryGetValue(process, out j)) { return false; }
        bool added = false, ended = false;
        try
        {
            j.DangerousAddRef(ref added);
            ended = !TestFailTerminate && TerminateJobObject(j.DangerousGetHandle(), 1);
        }
        catch (ObjectDisposedException) { return false; }   // released meanwhile: as if it had none
        finally { if (added) { j.DangerousRelease(); } }
        return ended;
    }

    // Closes the program's tree job: KillTree can't reach its tree after this.
    public static void ReleaseTree(Process process)
    {
        if (process == null) { return; }
        TreeJob j;
        if (_treeJobs.TryGetValue(process, out j)) { _treeJobs.Remove(process); j.Dispose(); }
    }

    // Whether the program has a tree job, which KillTree needs.
    public static bool HasTree(Process process)
    {
        TreeJob j;
        return process != null && _treeJobs.TryGetValue(process, out j);
    }

    // Harness only: the same as HasTree.
    public static bool TestHasTree(Process process) { return HasTree(process); }

    // Never closed: Windows closes it when this process exits, and that is
    // what kills the children.
    private static IntPtr _job = IntPtr.Zero;
    private static readonly object _lock = new object();

    public static bool IsInitialized { get { return _job != IntPtr.Zero; } }
    public static int LastError { get; private set; }

    // Harness only: make Initialize, or Assign, fail as if Windows refused
    // (error 5), to test their warnings.
    public static bool TestFailInit = false;
    public static bool TestFailAssign = false;

    public static bool Initialize()
    {
        lock (_lock)
        {
            if (_job != IntPtr.Zero) { return true; }
            if (TestFailInit) { LastError = 5; return false; }
            IntPtr job = CreateJobObject(IntPtr.Zero, null);
            if (job == IntPtr.Zero) { LastError = Marshal.GetLastWin32Error(); return false; }

            JOBOBJECT_EXTENDED_LIMIT_INFORMATION info = new JOBOBJECT_EXTENDED_LIMIT_INFORMATION();
            info.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
            int size = Marshal.SizeOf(typeof(JOBOBJECT_EXTENDED_LIMIT_INFORMATION));
            IntPtr buffer = Marshal.AllocHGlobal(size);
            try
            {
                Marshal.StructureToPtr(info, buffer, false);
                if (!SetInformationJobObject(job, JobObjectExtendedLimitInformation, buffer, (uint)size))
                {
                    LastError = Marshal.GetLastWin32Error();
                    CloseHandle(job);
                    return false;
                }
            }
            finally { Marshal.FreeHGlobal(buffer); }
            _job = job;
            return true;
        }
    }

    // Never throws: a failed assignment only loses cleanup for that process. A
    // program in the kit's job gets a nested tree job too. reason is why it
    // failed, null when it worked (LastError is shared across threads).
    public static bool Assign(System.Diagnostics.Process process, out string reason)
    {
        reason = null;
        if (_job == IntPtr.Zero || process == null) { reason = "no Job Object"; return false; }
        if (TestFailAssign) { LastError = 5; reason = "Win32 error 5"; return false; }
        try
        {
            if (!AssignProcessToJobObject(_job, process.Handle))
            {
                int e = Marshal.GetLastWin32Error();
                LastError = e;
                reason = "Win32 error " + e;
                return false;
            }
            if (!TestNoTreeJob)
            {
                IntPtr treeJob = CreateJobObject(IntPtr.Zero, null);
                if (treeJob != IntPtr.Zero)
                {
                    if (AssignProcessToJobObject(treeJob, process.Handle)) { AddTree(process, treeJob); } else { CloseHandle(treeJob); }
                }
            }
            return true;
        }
        catch (Exception ex) { reason = ex.Message; return false; }   // a process whose handle can't be read: say what was thrown
    }

    // ---- Starting a program inside the job from its first instruction ----
    // Process.Start then Assign lets an immediate child escape the job, so
    // TryStart creates the program in it, holding .NET's start lock.

    private const uint CREATE_SUSPENDED = 0x4;
    private const uint CREATE_UNICODE_ENVIRONMENT = 0x400;
    private const uint EXTENDED_STARTUPINFO_PRESENT = 0x80000;
    private const uint CREATE_NO_WINDOW = 0x08000000;
    private const int STARTF_USESTDHANDLES = 0x100;
    private const int STD_INPUT_HANDLE = -10;
    private const uint HANDLE_FLAG_INHERIT = 1;
    private const uint GENERIC_READ = 0x80000000;
    private const uint FILE_SHARE_READ_WRITE = 3;
    private const uint OPEN_EXISTING = 3;
    private static readonly IntPtr PROC_THREAD_ATTRIBUTE_HANDLE_LIST = (IntPtr)0x20002;
    private static readonly IntPtr PROC_THREAD_ATTRIBUTE_JOB_LIST = (IntPtr)0x2000D;

    [StructLayout(LayoutKind.Sequential)]
    private struct STARTUPINFO
    {
        public int cb;
        public IntPtr lpReserved, lpDesktop, lpTitle;
        public int dwX, dwY, dwXSize, dwYSize, dwXCountChars, dwYCountChars, dwFillAttribute, dwFlags;
        public short wShowWindow, cbReserved2;
        public IntPtr lpReserved2, hStdInput, hStdOutput, hStdError;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct STARTUPINFOEX
    {
        public STARTUPINFO StartupInfo;
        public IntPtr lpAttributeList;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct PROCESS_INFORMATION
    {
        public IntPtr hProcess, hThread;
        public int dwProcessId, dwThreadId;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct SECURITY_ATTRIBUTES
    {
        public int nLength;
        public IntPtr lpSecurityDescriptor;
        public int bInheritHandle;
    }

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool CreateProcess(string lpApplicationName, StringBuilder lpCommandLine,
        IntPtr lpProcessAttributes, IntPtr lpThreadAttributes, bool bInheritHandles, uint dwCreationFlags,
        IntPtr lpEnvironment, string lpCurrentDirectory, ref STARTUPINFOEX lpStartupInfo,
        out PROCESS_INFORMATION lpProcessInformation);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool CreatePipe(out IntPtr hReadPipe, out IntPtr hWritePipe, ref SECURITY_ATTRIBUTES lpPipeAttributes, int nSize);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool SetHandleInformation(IntPtr hObject, uint dwMask, uint dwFlags);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool GetHandleInformation(IntPtr hObject, out uint lpdwFlags);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern IntPtr GetStdHandle(int nStdHandle);

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern IntPtr CreateFile(string lpFileName, uint dwDesiredAccess, uint dwShareMode,
        ref SECURITY_ATTRIBUTES lpSecurityAttributes, uint dwCreationDisposition, uint dwFlagsAndAttributes, IntPtr hTemplateFile);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool InitializeProcThreadAttributeList(IntPtr lpAttributeList, int dwAttributeCount, int dwFlags, ref IntPtr lpSize);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool UpdateProcThreadAttribute(IntPtr lpAttributeList, uint dwFlags, IntPtr Attribute,
        IntPtr lpValue, IntPtr cbSize, IntPtr lpPreviousValue, IntPtr lpReturnSize);

    [DllImport("kernel32.dll")]
    private static extern void DeleteProcThreadAttributeList(IntPtr lpAttributeList);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern uint ResumeThread(IntPtr hThread);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool TerminateProcess(IntPtr hProcess, uint uExitCode);

    [DllImport("kernel32.dll")]
    private static extern uint GetConsoleOutputCP();

    // .NET's process-start lock: a plain object (in Windows PowerShell 5.1's
    // .NET Framework and PowerShell 7.6's .NET) through Monitor; a
    // System.Threading.Lock, where newer .NET moves its locks, through its own
    // Enter/Exit, by reflection since 5.1 has no such type.
    private sealed class StartLock
    {
        public readonly string Kind;
        private readonly object _obj;
        private readonly MethodInfo _enter, _exit;

        private StartLock(string kind, object obj, MethodInfo enter, MethodInfo exit)
        {
            Kind = kind; _obj = obj; _enter = enter; _exit = exit;
        }

        public static StartLock From(object candidate, string fieldName)
        {
            if (candidate == null) { return null; }
            Type t = candidate.GetType();
            if (t == typeof(object)) { return new StartLock("Monitor:" + fieldName, candidate, null, null); }
            if (t.FullName == "System.Threading.Lock")
            {
                BindingFlags bf = BindingFlags.Public | BindingFlags.Instance;
                MethodInfo enter = t.GetMethod("Enter", bf, null, Type.EmptyTypes, null);
                MethodInfo exit = t.GetMethod("Exit", bf, null, Type.EmptyTypes, null);
                if (enter != null && exit != null && enter.ReturnType == typeof(void) && exit.ReturnType == typeof(void))
                {
                    return new StartLock("Lock:" + fieldName, candidate, enter, exit);
                }
            }
            return null;
        }

        public void Enter()
        {
            if (_enter == null) { Monitor.Enter(_obj); return; }
            try { _enter.Invoke(_obj, null); }
            catch (TargetInvocationException e) { throw e.InnerException; }
        }

        public void Exit()
        {
            if (_exit == null) { Monitor.Exit(_obj); return; }
            try { _exit.Invoke(_obj, null); }
            catch (TargetInvocationException e) { throw e.InnerException; }
        }
    }

    private static StartLock _startLock;
    private static bool _startLockLooked;

    // Harness only: act as if .NET's start lock weren't found, to test the
    // warning a .NET that moved it would bring.
    public static bool TestNoStartLock = false;

    private static StartLock GetStartLock()
    {
        lock (_lock)
        {
            if (TestNoStartLock) { return null; }
            if (_startLockLooked) { return _startLock; }
            _startLockLooked = true;
            // .NET Framework: s_CreateProcessLock. .NET (Core) on Windows: s_createProcessLock.
            string[] names = new string[] { "s_CreateProcessLock", "s_createProcessLock" };
            foreach (string n in names)
            {
                try
                {
                    FieldInfo f = typeof(Process).GetField(n, BindingFlags.NonPublic | BindingFlags.Static);
                    if (f == null) { continue; }
                    StartLock l = StartLock.From(f.GetValue(null), n);
                    if (l != null) { _startLock = l; break; }
                }
                catch { }   // reflection refused or the field changed: try the next name, else Process.Start
            }
            return _startLock;
        }
    }

    // The start's two attributes: the handles the child inherits and its
    // jobs. 0, or the Win32 error (the list is then left uninitialized).
    private static int SetStartAttributes(IntPtr attrList, IntPtr attrSize, IntPtr handleArr, int handleCount, IntPtr jobArr, int jobCount)
    {
        IntPtr size = attrSize;
        if (!InitializeProcThreadAttributeList(attrList, 2, 0, ref size)) { return Marshal.GetLastWin32Error(); }
        if (UpdateProcThreadAttribute(attrList, 0, PROC_THREAD_ATTRIBUTE_HANDLE_LIST, handleArr, (IntPtr)(IntPtr.Size * handleCount), IntPtr.Zero, IntPtr.Zero)
            && UpdateProcThreadAttribute(attrList, 0, PROC_THREAD_ATTRIBUTE_JOB_LIST, jobArr, (IntPtr)(IntPtr.Size * jobCount), IntPtr.Zero, IntPtr.Zero))
        {
            return 0;
        }
        int e = Marshal.GetLastWin32Error();
        DeleteProcThreadAttributeList(attrList);
        return e;
    }

    // How TryStart holds .NET's start lock ("Monitor:<field>" or
    // "Lock:<field>"), or null when it can't and the kit uses Process.Start.
    public static string StartLockKind { get { StartLock l = GetStartLock(); return l == null ? null : l.Kind; } }

    // Harness only: makes TryStart return null, to test the Process.Start path.
    public static bool TestUseProcessStart = false;
    // Harness only: make a start's setup fail, or building its output readers.
    public static bool TestFailSetup = false;
    public static bool TestFailReaders = false;

    // How programs start, for Initialize-ParallelKit: CreatedInJob (TryStart),
    // AddedToJob (Process.Start, then the job) or NoJob (no cleanup on a kill).
    // One start can still fall back, with a warning.
    public static string StartMode
    {
        get
        {
            if (_job == IntPtr.Zero) { return "NoJob"; }
            if (TestUseProcessStart || GetStartLock() == null) { return "AddedToJob"; }
            return "CreatedInJob";
        }
    }

    // The fallback warning is shown once per process: true for the first caller.
    private static int _fallbackWarned = 0;
    public static bool ClaimFallbackWarning() { return Interlocked.Exchange(ref _fallbackWarned, 1) == 0; }
    public static void TestResetFallbackWarning() { Interlocked.Exchange(ref _fallbackWarned, 0); }
    // The same, once each: no Job Object, a program Windows wouldn't add to it,
    // -KillTreeOnExit without a tree job, and a tree job Windows wouldn't end.
    private static int _initWarned = 0, _assignWarned = 0, _noTreeWarned = 0, _killTreeWarned = 0;
    public static bool ClaimInitWarning() { return Interlocked.Exchange(ref _initWarned, 1) == 0; }
    public static bool ClaimAssignWarning() { return Interlocked.Exchange(ref _assignWarned, 1) == 0; }
    public static bool ClaimNoTreeWarning() { return Interlocked.Exchange(ref _noTreeWarned, 1) == 0; }
    public static bool ClaimKillTreeWarning() { return Interlocked.Exchange(ref _killTreeWarned, 1) == 0; }
    public static void TestResetJobWarnings() { Interlocked.Exchange(ref _initWarned, 0); Interlocked.Exchange(ref _assignWarned, 0); Interlocked.Exchange(ref _noTreeWarned, 0); Interlocked.Exchange(ref _killTreeWarned, 0); }

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern uint GetShortPathName(string lpszLongPath, StringBuilder lpszShortPath, uint cchBuffer);

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern uint GetFullPathName(string lpFileName, uint nBufferLength, StringBuilder lpBuffer, IntPtr lpFilePart);

    // A full path in a form shorter than limit characters: without its . and ..
    // parts if that's enough, else its 8.3 short form; null if neither is. The
    // short form is asked for with the \\?\ prefix (needed past 260 characters
    // on PowerShell 7) and returned without it, since CreateProcess refuses a
    // prefixed program path.
    public static string GetShortPath(string path, int limit)
    {
        if (string.IsNullOrEmpty(path)) { return null; }
        // .NET Framework throws here on characters like " and |; it's asked
        // after a start has failed, and mustn't replace that error.
        try { if (!Path.IsPathRooted(path)) { return null; } }
        catch (ArgumentException) { return null; }
        string full = path.Replace('/', '\\');
        if (!full.StartsWith(@"\\?\", StringComparison.Ordinal))
        {
            bool unc = full.StartsWith(@"\\", StringComparison.Ordinal);
            if (!unc && !(full.Length > 2 && full[1] == ':' && full[2] == '\\')) { return null; }   // \folder or C:folder: relative to a current drive or folder
            // \\?\ turns off the handling of . and .., so they go first.
            StringBuilder fb = new StringBuilder(full.Length + 1);
            uint f = GetFullPathName(full, (uint)fb.Capacity, fb, IntPtr.Zero);
            if (f > 0 && f < fb.Capacity)
            {
                string collapsed = fb.ToString();
                if (collapsed.Length < limit) { return collapsed; }
                full = collapsed;
            }
            full = unc ? @"\\?\UNC\" + full.Substring(2) : @"\\?\" + full;
        }
        StringBuilder sb = new StringBuilder(full.Length + 1);
        uint n = GetShortPathName(full, sb, (uint)sb.Capacity);
        if (n == 0) { return null; }
        if (n > sb.Capacity)
        {
            sb = new StringBuilder((int)n);
            n = GetShortPathName(full, sb, (uint)sb.Capacity);
            if (n == 0 || n > sb.Capacity) { return null; }
        }
        string s = sb.ToString();
        if (s.StartsWith(@"\\?\UNC\", StringComparison.Ordinal)) { s = @"\\" + s.Substring(8); }
        else if (s.StartsWith(@"\\?\", StringComparison.Ordinal)) { s = s.Substring(4); }
        return s.Length < limit ? s : null;
    }

    private static StringBuilder BuildCommandLine(string fileName, string arguments)
    {
        // As Process.Start builds it: the program quoted unless it already is.
        StringBuilder sb = new StringBuilder();
        string f = fileName.Trim();
        bool quoted = f.Length > 1 && f.StartsWith("\"", StringComparison.Ordinal) && f.EndsWith("\"", StringComparison.Ordinal);
        if (!quoted) { sb.Append('"'); }
        sb.Append(f);
        if (!quoted) { sb.Append('"'); }
        if (!String.IsNullOrEmpty(arguments)) { sb.Append(' '); sb.Append(arguments); }
        return sb;
    }

    private static void CreateOutputPipe(out IntPtr read, out IntPtr write)
    {
        SECURITY_ATTRIBUTES sa = new SECURITY_ATTRIBUTES();
        sa.nLength = Marshal.SizeOf(typeof(SECURITY_ATTRIBUTES));
        sa.bInheritHandle = 1;
        if (!CreatePipe(out read, out write, ref sa, 0)) { throw new Win32Exception(Marshal.GetLastWin32Error()); }
        if (!SetHandleInformation(read, HANDLE_FLAG_INHERIT, 0))
        {
            int e = Marshal.GetLastWin32Error();
            CloseHandle(read); CloseHandle(write);
            read = IntPtr.Zero; write = IntPtr.Zero;
            throw new Win32Exception(e);
        }
    }

    private static IntPtr OpenNulForRead()
    {
        SECURITY_ATTRIBUTES sa = new SECURITY_ATTRIBUTES();
        sa.nLength = Marshal.SizeOf(typeof(SECURITY_ATTRIBUTES));
        sa.bInheritHandle = 1;
        IntPtr nul = CreateFile("NUL", GENERIC_READ, FILE_SHARE_READ_WRITE, ref sa, OPEN_EXISTING, 0, IntPtr.Zero);
        if (nul == new IntPtr(-1)) { throw new Win32Exception(Marshal.GetLastWin32Error()); }
        return nul;
    }

    // Starts the program in the job, or returns null (with fallbackReason) for
    // Process.Start and Assign. Throws as Process.Start does.
    public static PkStartedProcess TryStart(string fileName, string arguments, string workingDirectory, Encoding encoding, bool inheritStdin, out string fallbackReason)
    {
        fallbackReason = null;
        if (TestUseProcessStart || _job == IntPtr.Zero) { return null; }
        StartLock startLock = GetStartLock();
        if (startLock == null) { fallbackReason = ".NET's process-start lock isn't where the kit expects it on this .NET version"; return null; }
        if (encoding == null)
        {
            try { encoding = Encoding.GetEncoding((int)GetConsoleOutputCP()); }
            catch { encoding = Console.OutputEncoding; }   // a code page this runtime can't decode: what PowerShell itself uses
        }
        StringBuilder commandLine = BuildCommandLine(fileName, arguments);

        IntPtr outRead = IntPtr.Zero, outWrite = IntPtr.Zero, errRead = IntPtr.Zero, errWrite = IntPtr.Zero;
        IntPtr attrList = IntPtr.Zero, handleArr = IntPtr.Zero, jobArr = IntPtr.Zero, treeJob = IntPtr.Zero;
        IntPtr attrSize = IntPtr.Zero;
        int handleCount = 0, jobCount = 0;
        bool attrReady = false, created = false, setupFailed = false;
        IntPtr stdin = IntPtr.Zero, nul = IntPtr.Zero;
        PROCESS_INFORMATION pi = new PROCESS_INFORMATION();

        startLock.Enter();
        try
        {
            try
            {
                // Setup: a failure here falls back to Process.Start and Assign
                // instead of failing the start. Only CreateProcess itself,
                // below, reports that the program couldn't start.
                try
                {
                    CreateOutputPipe(out outRead, out outWrite);
                    CreateOutputPipe(out errRead, out errWrite);

                    // NUL, so a program reading its input gets the end at once;
                    // or, asked for, PowerShell's own, listed only if
                    // inheritable.
                    bool stdinInherit = true;
                    if (inheritStdin)
                    {
                        stdin = GetStdHandle(STD_INPUT_HANDLE);
                        uint hflags;
                        stdinInherit = stdin != IntPtr.Zero && stdin != new IntPtr(-1)
                            && GetHandleInformation(stdin, out hflags) && (hflags & HANDLE_FLAG_INHERIT) != 0;
                    }
                    else
                    {
                        nul = OpenNulForRead();
                        stdin = nul;
                    }
                    handleCount = stdinInherit ? 3 : 2;
                    handleArr = Marshal.AllocHGlobal(IntPtr.Size * handleCount);
                    Marshal.WriteIntPtr(handleArr, 0, outWrite);
                    Marshal.WriteIntPtr(handleArr, IntPtr.Size, errWrite);
                    if (stdinInherit) { Marshal.WriteIntPtr(handleArr, 2 * IntPtr.Size, stdin); }
                    // The kit's job, then the program's tree job, which Windows
                    // nests in it. No tree job if it can't be made: a kill
                    // then uses taskkill.
                    if (!TestNoTreeJob) { treeJob = CreateJobObject(IntPtr.Zero, null); }
                    jobCount = treeJob != IntPtr.Zero ? 2 : 1;
                    jobArr = Marshal.AllocHGlobal(IntPtr.Size * 2);
                    Marshal.WriteIntPtr(jobArr, _job);
                    if (jobCount == 2) { Marshal.WriteIntPtr(jobArr, IntPtr.Size, treeJob); }

                    InitializeProcThreadAttributeList(IntPtr.Zero, 2, 0, ref attrSize);   // fails by design: returns the size
                    attrList = Marshal.AllocHGlobal(attrSize);
                    int attrError = SetStartAttributes(attrList, attrSize, handleArr, handleCount, jobArr, jobCount);
                    if (attrError != 0) { throw new Win32Exception(attrError); }
                    attrReady = true;
                    if (TestFailSetup) { throw new Win32Exception(5); }
                }
                catch (Win32Exception e)
                {
                    setupFailed = true;
                    fallbackReason = "setting up a start inside the Job Object failed (" + e.Message + ")";
                }
                if (setupFailed) { return null; }   // the finally blocks below clean up and release the lock

                STARTUPINFOEX si = new STARTUPINFOEX();
                si.StartupInfo.cb = Marshal.SizeOf(typeof(STARTUPINFOEX));
                si.StartupInfo.dwFlags = STARTF_USESTDHANDLES;
                si.StartupInfo.hStdInput = stdin;
                si.StartupInfo.hStdOutput = outWrite;
                si.StartupInfo.hStdError = errWrite;
                si.lpAttributeList = attrList;

                // Suspended only until the Process object below has its handle:
                // the program is in the job already, so nothing can escape.
                uint flags = CREATE_NO_WINDOW | CREATE_SUSPENDED | EXTENDED_STARTUPINFO_PRESENT | CREATE_UNICODE_ENVIRONMENT;
                string dir = String.IsNullOrEmpty(workingDirectory) ? null : workingDirectory;
                bool started = !TestRefuseTreeJob || jobCount == 1;
                if (started) { started = CreateProcess(null, commandLine, IntPtr.Zero, IntPtr.Zero, true, flags, IntPtr.Zero, dir, ref si, out pi); }
                if (!started && jobCount == 2)
                {
                    // Once more without the tree job, in case nesting it is
                    // what Windows refused; a program that can't start fails
                    // again with its own error.
                    DeleteProcThreadAttributeList(attrList); attrReady = false;
                    CloseHandle(treeJob); treeJob = IntPtr.Zero; jobCount = 1;
                    int retryError = SetStartAttributes(attrList, attrSize, handleArr, handleCount, jobArr, jobCount);
                    if (retryError != 0) { throw new Win32Exception(retryError); }
                    attrReady = true;
                    started = CreateProcess(null, commandLine, IntPtr.Zero, IntPtr.Zero, true, flags, IntPtr.Zero, dir, ref si, out pi);
                }
                if (!started) { throw new Win32Exception(Marshal.GetLastWin32Error()); }
                created = true;
            }
            finally
            {
                if (attrReady) { DeleteProcThreadAttributeList(attrList); }
                if (attrList != IntPtr.Zero) { Marshal.FreeHGlobal(attrList); }
                if (handleArr != IntPtr.Zero) { Marshal.FreeHGlobal(handleArr); }
                if (jobArr != IntPtr.Zero) { Marshal.FreeHGlobal(jobArr); }
                // The child has its own copies; ours must go, or reading its
                // output never reaches the end.
                if (outWrite != IntPtr.Zero) { CloseHandle(outWrite); }
                if (errWrite != IntPtr.Zero) { CloseHandle(errWrite); }
                if (nul != IntPtr.Zero) { CloseHandle(nul); }
                if (!created)
                {
                    if (outRead != IntPtr.Zero) { CloseHandle(outRead); }
                    if (errRead != IntPtr.Zero) { CloseHandle(errRead); }
                    if (treeJob != IntPtr.Zero) { CloseHandle(treeJob); treeJob = IntPtr.Zero; }
                }
            }
        }
        finally { startLock.Exit(); }

        // Everything up to the resume is guarded, the output readers included:
        // if any step fails, the program (still suspended) is ended and every
        // handle released, so nothing is left running untracked.
        Process proc = null;
        SafeFileHandle outSafe = null, errSafe = null;
        StreamReader stdoutReader = null, stderrReader = null;
        try
        {
            proc = Process.GetProcessById(pi.dwProcessId);
            IntPtr opened = proc.Handle;   // taken while it's suspended, so ExitCode stays readable however fast it exits
            outSafe = new SafeFileHandle(outRead, true);
            errSafe = new SafeFileHandle(errRead, true);
            if (TestFailReaders) { throw new IOException("Test: building the output readers failed."); }
            stdoutReader = new StreamReader(new FileStream(outSafe, FileAccess.Read, 4096, false), encoding, true, 4096);
            stderrReader = new StreamReader(new FileStream(errSafe, FileAccess.Read, 4096, false), encoding, true, 4096);
            if (ResumeThread(pi.hThread) == 0xFFFFFFFF) { throw new Win32Exception(Marshal.GetLastWin32Error()); }
        }
        catch
        {
            TerminateProcess(pi.hProcess, 1);
            // A reader owns its handle; a SafeFileHandle not yet in a reader
            // owns its own; before either, the raw handle is closed directly.
            if (stdoutReader != null) { stdoutReader.Dispose(); }
            if (outSafe != null) { outSafe.Dispose(); } else { CloseHandle(outRead); }
            if (stderrReader != null) { stderrReader.Dispose(); }
            if (errSafe != null) { errSafe.Dispose(); } else { CloseHandle(errRead); }
            CloseHandle(pi.hThread); CloseHandle(pi.hProcess);
            if (treeJob != IntPtr.Zero) { CloseHandle(treeJob); }
            if (proc != null) { proc.Dispose(); }
            throw;
        }
        if (treeJob != IntPtr.Zero) { AddTree(proc, treeJob); }
        CloseHandle(pi.hThread);
        CloseHandle(pi.hProcess);

        PkStartedProcess r = new PkStartedProcess();
        r.Process = proc;
        r.Stdout = stdoutReader;
        r.Stderr = stderrReader;
        return r;
    }
}
'@ -Language CSharp
}

# Another version's compiled types stay loaded: say so rather than fail later.
# Keep in step with [PkState]::TypesVersion.
if ((& { try { [PkState]::TypesVersion } catch { 0 } }) -ne 17) {
    throw "ParallelKit: this PowerShell session already loaded a different version of the kit, and its compiled parts can't be swapped out. Close this window and start a new one."
}

# Set in a worker by Invoke-PkRunspaceBatch, null elsewhere: how kit
# functions tell where they run. Defined here for strict mode.
if (-not (Test-Path -LiteralPath 'Variable:\global:PkWorkerQueue')) { $global:PkWorkerQueue = $null }
if (-not (Test-Path -LiteralPath 'Variable:\global:PkCancelToken')) { $global:PkCancelToken = $null }

# ==============================================================================
#  Messages
# ==============================================================================

function Set-PkMessageHandler {
    # .SYNOPSIS
    # Sends every message the kit writes to your own scriptblock.
    # .DESCRIPTION
    # The handler gets ($Message, $Level), where Level is Info, Warn or Error, and
    # always runs on the main thread, including for messages from worker code. If it
    # throws, the message is shown on the console instead and the run carries on.
    # Leave it early with return: continue and break end it too, but warn once.
    # Throws in worker code; call it on the main thread.
    # .PARAMETER Handler
    # { param($Message, $Level) ... }, or $null to go back to the default (console).
    # .EXAMPLE
    # Set-PkMessageHandler { param($Message, $Level) Add-Content run.log "$Level $Message" }
    [CmdletBinding()]
    param([scriptblock]$Handler)
    if ($ErrorActionPreference -in @('SilentlyContinue', 'Ignore') -and -not $PSBoundParameters.ContainsKey('ErrorAction')) { $ErrorActionPreference = 'Continue' }   # see Start-PkProcess
    # A worker's scriptblock belongs to its runspace: the main thread running
    # it can hang or crash.
    if ($null -ne $global:PkWorkerQueue) {
        throw "Set-PkMessageHandler: this is worker code, and the handler can only be set on the main thread, which runs it. Set it before starting the workers; Write-PkMessage in a worker already goes to it."
    }
    [PkState]::MessageHandler = $Handler
}

function Invoke-PkMessageHandler {
    # Main thread only.
    param([string]$Message, [string]$Level = 'Info')
    $handler = [PkState]::MessageHandler
    if ($null -ne $handler) {
        try {
            # Invoke-PkCallback's do/while, inlined. Its warning goes straight
            # to the console, not through the handler that just misbehaved; once
            # per handler.
            $handlerDone = $false
            do { $null = & $handler $Message $Level; $handlerDone = $true } while ($false)
            if (-not $handlerDone -and $null -eq $handler.PSObject.Properties['PkLoopWarned']) {
                $handler.PSObject.Properties.Add([psnoteproperty]::new('PkLoopWarned', $true))
                Write-Host "[ParallelKit] the message handler used 'continue' or 'break'. PowerShell sends those to the nearest loop, which here is one of the kit's, so the kit stopped the handler there instead. Use 'return' to leave it early." -ForegroundColor Yellow
            }
            return
        } catch {
            # A failing handler (a locked log file, say) mustn't stop the run:
            # show this message on the console instead.
            Write-Host ("[ParallelKit] message handler failed (" + $_ + ") - showing the message here instead:") -ForegroundColor Yellow
        }
    }
    $color = switch ($Level) { 'Error' { 'Red' } 'Warn' { 'Yellow' } default { $null } }
    if ($color) { Write-Host $Message -ForegroundColor $color } else { Write-Host $Message }
}

function Write-PkMessage {
    # .SYNOPSIS
    # Writes a message through the kit's message handler. Safe to call from worker code.
    # .DESCRIPTION
    # In a worker runspace the message is queued and the main thread delivers it; on
    # the main thread it goes straight to the handler (see Set-PkMessageHandler).
    # .PARAMETER Message
    # The text.
    # .PARAMETER Level
    # Info (the default), Warn or Error. Warning also works and is passed on as
    # Warn. Anything else is an error.
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string]$Message,
        [ValidateSet('Info', 'Warn', 'Error', 'Warning')]
        [string]$Level = 'Info'
    )
    # Handlers only ever see Info, Warn or Error, spelled that way:
    # ValidateSet ignores case. Done before a worker queues it.
    switch ($Level) {
        'Error' { $Level = 'Error' }
        'Info'  { $Level = 'Info' }
        default { $Level = 'Warn' }
    }
    if ($null -ne $global:PkWorkerQueue) {
        $global:PkWorkerQueue.Enqueue(@{ Message = $Message; Level = $Level })
        return
    }
    Invoke-PkMessageHandler -Message $Message -Level $Level
}

function Receive-PkWorkerMessage {
    # Main thread only: deliver everything workers have queued so far.
    param([System.Collections.Concurrent.ConcurrentQueue[object]]$Queue)
    $item = $null
    while ($Queue.TryDequeue([ref]$item)) {
        Invoke-PkMessageHandler -Message $item.Message -Level $item.Level
    }
}

function Invoke-PkCallback {
    # Calls a caller's callback. A continue or break in it would jump to the
    # nearest loop on the call stack, one of the kit's; the do/while catches it,
    # so it ends only the callback. Inlined where a callback runs per job or per
    # result, since the call is costly on 5.1. Variables are pk-prefixed: in a
    # worker, a callback without .GetNewClosure() can read this function's
    # variables by name.
    param(
        [Parameter(Mandatory)][scriptblock]$PkCallback,
        [object[]]$PkArgs = @(),
        [Parameter(Mandatory)][string]$PkName,
        [hashtable]$PkContext
    )
    $pkCompleted = $false
    $pkOutput = do { & $PkCallback @PkArgs; $pkCompleted = $true } while ($false)
    if (-not $pkCompleted) { Write-PkCallbackLoopWarning -PkName $PkName -PkContext $PkContext }
    # The comma keeps a collection returned whole (`return ,$list`) one value.
    if ($null -ne $pkOutput) { return ,$pkOutput }
}

function Write-PkCallbackLoopWarning {
    # Warns once per -PkName in a run that a callback used continue/break.
    # -PkContext is the run's @{ Prefix; Warned }.
    param([string]$PkName, [hashtable]$PkContext)
    $pkWarned = $PkContext['Warned']
    if ($pkWarned.ContainsKey($PkName)) { return }
    $pkWarned[$PkName] = $true
    Write-PkMessage ([string]$PkContext['Prefix'] + $PkName + " used 'continue' or 'break' outside a loop of its own. PowerShell sends those to the nearest loop, which here is one of the kit's, so the kit stopped the callback there instead. Use 'return' to leave a callback early.") -Level Warn
}

# ==============================================================================
#  Abort handling
# ==============================================================================

function Register-PkAbortHandler {
    [PkConsoleCtrl]::Register()
    if (-not [PkConsoleCtrl]::LastRegisterSucceeded) {
        Invoke-PkMessageHandler -Level Warn -Message "[WARNING] Could not register the Ctrl+C/window-close handler - aborting a run may not drain gracefully (Ctrl+C will use the OS default action instead)."
    }
    return [PkConsoleCtrl]::LastRegisterSucceeded
}

function Initialize-PkChildProcessJob {
    # -Once: warn only on the first failure this session, since every start that
    # finds no Job Object retries the setup. Write-PkMessage, because a start
    # can run in a worker.
    param([switch]$Once)
    if ([PkChildProcessJob]::Initialize()) { return $true }
    if (-not $Once -or [PkChildProcessJob]::ClaimInitWarning()) {
        Write-PkMessage -Level Warn -Message ("[WARNING] Could not set up child-process cleanup (Win32 error " + [PkChildProcessJob]::LastError + ") - if this window is force-closed mid-run, a running child process may be left behind and need ending in Task Manager.")
    }
    return $false
}

function Initialize-ParallelKit {
    # .SYNOPSIS
    # Sets up Ctrl+C handling and child-process cleanup up front. Optional.
    # .DESCRIPTION
    # The engines set up what they need on first use anyway. Safe to call more than
    # once. A failed Ctrl+C handler or child-process cleanup also prints a warning.
    # .OUTPUTS
    # An object with AbortHandler and ChildProcessJob, each $true if that part
    # worked; Version, the kit's version; and StartMode, how the kit starts
    # programs here: CreatedInJob (inside the Job Object, so anything they start
    # is in it too), AddedToJob (started, then added to it just after), or NoJob
    # (no cleanup if PowerShell is killed). A program whose start can't be set up
    # in the job falls back to AddedToJob, with a warning.
    [CmdletBinding()]
    param()
    $handlerOk = Register-PkAbortHandler
    $jobOk     = Initialize-PkChildProcessJob
    # Keep in step with the Version line in this file's header; the harness
    # checks they match.
    $version = [version]'4.3'
    return [pscustomobject][ordered]@{ AbortHandler = $handlerOk; ChildProcessJob = $jobOk; Version = $version; StartMode = [PkChildProcessJob]::StartMode }
}

function Register-PkCancellationSource {
    # .SYNOPSIS
    # Adds your own CancellationTokenSource to the set an abort cancels.
    # .DESCRIPTION
    # Every registered source is canceled the moment an abort is detected. If an
    # abort is still in force when you register (see Reset-PkAbortState), the source
    # is canceled right away. A -Cts passed to Invoke-PkRunspaceBatch is
    # registered for you. Remove it with Unregister-PkCancellationSource when done.
    # .PARAMETER Cts
    # The source to cancel on an abort.

    # Canceled at once while an old abort is in force: otherwise a later run
    # would start while its workers, seeing the old flag, did nothing.
    param([Parameter(Mandatory)][System.Threading.CancellationTokenSource]$Cts)
    [PkState]::AddSource($Cts)
    if ([PkState]::AbortLatched) {
        try { $Cts.Cancel() } catch { }   # an already-disposed source has nothing left to cancel
    }
}

function Unregister-PkCancellationSource {
    # .SYNOPSIS
    # Removes a source added with Register-PkCancellationSource.
    # .PARAMETER Cts
    # The source to remove.
    param([Parameter(Mandatory)][System.Threading.CancellationTokenSource]$Cts)
    $null = [PkState]::RemoveSource($Cts)
}

function Reset-PkAbortState {
    # .SYNOPSIS
    # Clears a finished abort so the engines run again.
    # .DESCRIPTION
    # An abort stays in force until this is called: until then every engine returns
    # right away with Aborted = $true. Invoke-PkRun calls it at the start of each
    # run, so you only need it to call an engine again outside Invoke-PkRun after an
    # abort.

    # Deliberately leaves RunActive alone: that belongs to Invoke-PkRun, and
    # clearing it here would disarm a run that calls this part-way through.
    [CmdletBinding()]
    param()
    [PkState]::AbortLatched = $false
    [PkState]::CloseAbort   = $false
    [PkConsoleCtrl]::AbortRequested = $false
    [PkConsoleCtrl]::IsCloseEvent   = $false
    [PkConsoleCtrl]::ResetPresses()
    [PkConsoleCtrl]::DrainComplete.Reset()
}

function Request-PkAbort {
    # .SYNOPSIS
    # Starts an abort from code, the same as the user pressing Ctrl+C.
    [CmdletBinding()]
    param()
    [PkConsoleCtrl]::AbortRequested = $true
}

function Test-PkAbortSignal {
    # .SYNOPSIS
    # Returns $true once an abort (Ctrl+C, window close, Request-PkAbort) is under way.
    # .DESCRIPTION
    # Inside Invoke-PkRun, Ctrl+C only raises a flag. A long step of your own there
    # should check this now and then and stop when it's true. On the main thread, the
    # first call after an abort also cancels every registered source and announces
    # the abort. Worker code should use Test-PkCancelRequested instead.
    # .OUTPUTS
    # [bool]
    [CmdletBinding()]
    param()
    if ($null -ne $global:PkWorkerQueue) {
        return [PkConsoleCtrl]::AbortRequested
    }

    if ([PkConsoleCtrl]::AbortRequested -and -not [PkState]::AbortLatched) {
        [PkState]::AbortLatched = $true
        [PkState]::CloseAbort   = [PkConsoleCtrl]::IsCloseEvent
        foreach ($cts in [PkState]::SnapshotSources()) {
            try { $cts.Cancel() } catch { }   # an already-disposed source has nothing left to cancel
        }
        $pressedKey = [PkConsoleCtrl]::PressedKey
        $abortMessage = if ([PkState]::CloseAbort) {
            # A window close doesn't wait for running work: Windows ends the
            # process within seconds.
            "[ABORT] Window close detected - stopping current jobs now..."
        } elseif ($null -ne $pressedKey) {
            "[ABORT] " + $pressedKey + " detected - finishing current jobs, please wait... Press Ctrl+C again to stop them now."
        } elseif ([PkConsoleCtrl]::RunActive) {
            "[ABORT] Abort requested - finishing current jobs, please wait... Press Ctrl+C to stop them now."
        } else {
            "[ABORT] Abort requested - finishing current jobs, please wait..."
        }
        Invoke-PkMessageHandler -Message $abortMessage -Level Warn
    }
    return [PkState]::AbortLatched
}

function Test-PkCancelRequested {
    # .SYNOPSIS
    # For worker code: returns $true once this run is being canceled or aborted.
    # .DESCRIPTION
    # Check it before any step that can't be undone (deleting a source file, say)
    # and skip the step if it's true: a worker that was force-stopped isn't killed,
    # and can carry on once its current .NET call returns.
    # .OUTPUTS
    # [bool]
    [CmdletBinding()]
    [OutputType([bool])]
    param()
    if ($null -ne $global:PkCancelToken -and $global:PkCancelToken.IsCancellationRequested) { return $true }
    return [PkConsoleCtrl]::AbortRequested
}

function Get-PkAbortTriggerLabel {
    # .SYNOPSIS
    # Says what started the abort: "Ctrl+C", "Ctrl+Break", "window close (X button)",
    # or "Request-PkAbort" for an abort started from code.
    # .OUTPUTS
    # [string]
    [CmdletBinding()]
    [OutputType([string])]
    param()
    if ([PkState]::CloseAbort) { return "window close (X button)" }
    $pressedKey = [PkConsoleCtrl]::PressedKey
    if ($null -ne $pressedKey) { return $pressedKey }
    return "Request-PkAbort"
}

function Get-PkForceStopReason {
    # Why an abort is force-stopping jobs, for the engines' force-stop notice.
    param([int]$TimeoutSeconds)
    if ([PkConsoleCtrl]::IsCloseEvent) { return " now: the window is closing" }
    if ([PkConsoleCtrl]::SkipDrain)    { return " now: Ctrl+C was pressed again" }
    return (" that did not finish within " + $TimeoutSeconds + "s")
}

function Complete-PkAbortDrain {
    # Sets DrainComplete, releasing the native console handler's thread that
    # waits on it after a window close. Idempotent; safe on a run that was never
    # aborted.
    try { [PkConsoleCtrl]::DrainComplete.Set() } catch { }   # nothing useful to do if the event itself is broken
}

function Invoke-PkRun {
    # .SYNOPSIS
    # Runs a block with graceful Ctrl+C: the kit's engines wind their work down
    # instead of the script being killed.
    # .DESCRIPTION
    # Inside the block, Ctrl+C no longer kills anything by itself. It raises a flag
    # the kit's engines watch: no new work starts, running work gets time to finish,
    # and whatever is left is then stopped. A long step of your own in here must
    # check Test-PkAbortSignal now and then and stop when it's true, or Ctrl+C will
    # seem to do nothing until that step ends. Pressing Ctrl+C again, or closing the
    # window, skips the wait; a third press stops the script as Ctrl+C normally does,
    # and the kit's engines still kill the programs they started.
    #
    # For the length of the run it also keeps the PC from idle-sleeping and turns off
    # the console's QuickEdit mode. Whatever the block outputs is passed through.
    # .PARAMETER ScriptBlock
    # The work to run.
    # .PARAMETER DisableQuickEdit
    # Turn QuickEdit off during the run (default $true). With it on, one stray click
    # starts a selection and freezes the script at its next console write.
    # .PARAMETER KeepAwake
    # Stop the PC idle-sleeping during the run (default $true). The display can
    # still turn off.
    # .EXAMPLE
    # $batch = Invoke-PkRun { Invoke-PkProcessBatch -Commands $commands -MaxConcurrent 6 }
    param(
        [Parameter(Mandatory)]
        [scriptblock]$ScriptBlock,
        [bool]$DisableQuickEdit = $true,
        [bool]$KeepAwake = $true
    )
    # Already in a run: re-arming would wipe the outer run's abort state, and
    # disarming would leave the rest of it unprotected.
    if ([PkConsoleCtrl]::RunActive) {
        & $ScriptBlock
        return
    }
    if (-not [PkConsoleCtrl]::LastRegisterSucceeded) { $null = Register-PkAbortHandler }
    if (-not [PkChildProcessJob]::IsInitialized)     { $null = Initialize-PkChildProcessJob }
    Reset-PkAbortState
    [PkConsoleCtrl]::RunActive = $true
    $quickEditWasOn = ([PkConsoleQuickEdit]::GetEnabled() -eq 1)
    if ($DisableQuickEdit -and $quickEditWasOn) { $null = [PkConsoleQuickEdit]::SetEnabled($false) }
    if ($KeepAwake) { $null = [PkSleepBlock]::Block() }
    try {
        & $ScriptBlock
    } finally {
        if ($KeepAwake) { $null = [PkSleepBlock]::Unblock() }
        if ($DisableQuickEdit -and $quickEditWasOn) { $null = [PkConsoleQuickEdit]::SetEnabled($true) }
        [PkConsoleCtrl]::RunActive = $false
        Complete-PkAbortDrain
    }
}

# ==============================================================================
#  External processes (safe inside workers)
# ==============================================================================

function ConvertTo-PkArgumentString {
    # .SYNOPSIS
    # Joins a list of arguments into one command line, quoted so the program gets
    # exactly that list back.
    # .DESCRIPTION
    # An argument with a space, tab, newline or quote is wrapped in quotes, its
    # quotes become \", and backslashes are doubled where they come before a quote.
    # These are the C runtime's rules, which most Windows programs use; cmd.exe
    # parses its own way. An argument with one of & | < > ^ ( ) , ; is quoted
    # too, so a .bat or .cmd program, which runs through cmd.exe, gets it as one
    # argument instead of cmd acting on it. The kit's -Arguments and Arguments
    # values do this themselves when given a list, and for cmd.exe or a
    # batch-file program they also write a quote as "" instead of \", which
    # cmd.exe can't be tricked by. This function's own output uses \": for
    # those, give the kit the list instead. Not covered for those programs
    # either way: cmd expands %NAME% inside quotes (and, with delayed expansion
    # on, !NAME!, dropping a ^ from an argument that holds a !), and splits
    # batch arguments at = (left unquoted, since some programs read NAME=value
    # themselves).
    # .PARAMETER Arguments
    # The arguments, in order. A $null one is left out; an empty string is passed
    # as "". A file or folder object (from Get-ChildItem or Get-Item) is its full
    # path. An element that is itself a list (or a hashtable) is an error: put
    # each argument in the outer list.
    # .OUTPUTS
    # [string]
    # .EXAMPLE
    # ConvertTo-PkArgumentString @('C:\My Files\a.png', '-o', 'C:\out\a.jxl')
    #
    # Returns: "C:\My Files\a.png" -o C:\out\a.jxl

    # .NET Framework's ProcessStartInfo has no ArgumentList, hence this.
    param(
        [Parameter(Mandatory, Position = 0)]
        [AllowNull()]
        [AllowEmptyCollection()]
        [AllowEmptyString()]
        # Not [string[]]: binding an array held in a variable to that turns a
        # $null element into '' before it can be left out.
        [object[]]$Arguments
    )
    if ($ErrorActionPreference -in @('SilentlyContinue', 'Ignore') -and -not $PSBoundParameters.ContainsKey('ErrorAction')) { $ErrorActionPreference = 'Continue' }   # see Start-PkProcess
    return (ConvertTo-PkArgumentStringCore -Arguments $Arguments)
}

function ConvertTo-PkArgumentStringCore {
    # ConvertTo-PkArgumentString's body. -ForBatchFile writes a quote as ""
    # (cmd.exe counts every quote, so \" lets an argument run a second command).
    # A line break is refused: it ends cmd.exe's command line.
    param(
        [AllowNull()]
        [AllowEmptyCollection()]
        [object[]]$Arguments,
        [switch]$ForBatchFile
    )
    $parts = [System.Collections.Generic.List[string]]::new()
    $position = 0
    foreach ($item in $Arguments) {
        $position++
        if ($null -eq $item) { continue }
        # A [string] cast would join a nested list with $OFS into one argument.
        if ($item -isnot [string] -and $item -is [System.Collections.IEnumerable]) {
            throw ("Arguments must be one string or a list of arguments, but element " + $position + " is itself a list (" + $item.GetType().Name + "). Put each argument in the outer list.")
        }
        # On 5.1 a FileInfo from Get-ChildItem casts to its bare name.
        if ($item -is [System.IO.FileSystemInfo]) { $arg = $item.FullName } else { $arg = [string]$item }
        if ($ForBatchFile -and $arg.IndexOfAny([char[]]@("`r", "`n")) -ge 0) {
            throw ("Arguments element " + $position + " contains a line break, which can't be passed to cmd.exe or a .bat or .cmd program: cmd.exe would end the command line there and drop the rest. Pass it another way (a file, an environment variable).")
        }
        # Windows reads a command line up to its first NUL, for any program.
        # Start-PkProcessCore checks a string -Arguments the same way.
        if ($arg.IndexOf([char]0) -ge 0) {
            throw ("Arguments element " + $position + " contains a NUL character, which can't be passed on a command line: Windows would end the command line there and drop the rest, later arguments included. Pass it another way (a file, an environment variable).")
        }
        # The C runtime only needs whitespace and quotes quoted; cmd.exe also
        # acts on & | < > ^ ( ) and splits batch arguments at , ; Quoting those
        # is harmless to other programs.
        if ($arg.Length -gt 0 -and $arg.IndexOfAny([char[]]@(' ', "`t", "`n", "`v", '"', '&', '|', '<', '>', '^', '(', ')', ',', ';')) -lt 0) {
            $parts.Add($arg)
            continue
        }
        $sb = [System.Text.StringBuilder]::new()
        $null = $sb.Append('"')
        $backslashes = 0
        foreach ($ch in $arg.ToCharArray()) {
            if ($ch -eq '\') { $backslashes++; continue }
            if ($ch -eq '"') {
                # Each backslash before a quote is doubled, then the quote
                # escaped: \" normally, "" for a batch file (see above).
                if ($ForBatchFile) {
                    $null = $sb.Append('\', 2 * $backslashes)
                    $null = $sb.Append('""')
                } else {
                    $null = $sb.Append('\', 2 * $backslashes + 1)
                    $null = $sb.Append('"')
                }
            } else {
                if ($backslashes -gt 0) { $null = $sb.Append('\', $backslashes) }
                $null = $sb.Append($ch)
            }
            $backslashes = 0
        }
        # Trailing backslashes are doubled so they don't escape the closing quote.
        if ($backslashes -gt 0) { $null = $sb.Append('\', 2 * $backslashes) }
        $null = $sb.Append('"')
        $parts.Add($sb.ToString())
    }
    return ($parts -join ' ')
}

function Resolve-PkArgumentList {
    # -Arguments -> the command line: a string as written, a list quoted per
    # element, a file object as its path. -FilePath picks batch-file quoting for
    # cmd.exe, .bat and .cmd.
    param($Arguments, [string]$FilePath = '')
    if ($null -eq $Arguments) { return '' }
    if ($Arguments -is [string]) { return $Arguments }
    if ($Arguments -is [System.Collections.IDictionary]) {
        throw ("Arguments must be one string or a list of arguments (got a " + $Arguments.GetType().Name + ").")
    }
    if ($Arguments -is [System.Collections.IEnumerable] -or $Arguments -is [System.IO.FileSystemInfo]) {
        # Windows drops trailing dots and spaces, so 'run.cmd.' runs through
        # cmd.exe too; cmd.exe itself, even drive-relative (C:cmd.exe), reads
        # its command line the same way.
        $exeName = $FilePath.Trim().Trim('"').TrimEnd(' ', '.')
        $forBatchFile = ($exeName -match '\.(bat|cmd)$' -or $exeName -match '(^|[\\/:])cmd(\.exe)?$')
        return (ConvertTo-PkArgumentStringCore -Arguments @($Arguments) -ForBatchFile:$forBatchFile)
    }
    return [string]$Arguments
}

function Resolve-PkEncoding {
    # -OutputEncoding (an Encoding, a code page, possibly as digits, or a name)
    # -> an Encoding, or $null for not set.
    param($Encoding)
    if ($null -eq $Encoding -or ($Encoding -is [string] -and $Encoding -eq '')) { return $null }
    if ($Encoding -is [System.Text.Encoding]) { return $Encoding }
    # .NET Framework doesn't know the name 'utf8'; no BOM either way, since
    # this only decodes.
    if ($Encoding -is [string] -and $Encoding -in @('utf8', 'utf-8')) { return [System.Text.UTF8Encoding]::new($false) }
    # Any whole number, too: ConvertFrom-Json on PowerShell 7 gives an Int64.
    $codePage = 0
    $digits = ([string]$Encoding).Trim()
    if ($digits -match '^[0-9]+$' -and [int]::TryParse($digits, [ref]$codePage)) { $Encoding = $codePage }
    try {
        if ($Encoding -is [int]) { return [System.Text.Encoding]::GetEncoding([int]$Encoding) }
        return [System.Text.Encoding]::GetEncoding([string]$Encoding)
    } catch {
        throw ("OutputEncoding '" + $Encoding + "' isn't an encoding .NET knows. Use a name like 'utf-8' or 'windows-1252', or a code page number like 65001.")
    }
}

function Resolve-PkFileSystemPath {
    # A PowerShell path -> one Windows can use: relative to the current
    # location, or on a PS drive. A path that isn't a file-system one to
    # PowerShell is taken relative to $Here, the last file-system location.
    param([string]$Path, [string]$Here, [System.Management.Automation.SessionState]$CallerState)
    # Only a complete path goes straight through. \tools and C:tools depend on
    # a current drive and folder, which are PowerShell's here, not the process's.
    if ($Path -match '^([A-Za-z]:[\\/]|[\\/]{2})') { return $Path }
    $lookupFailed = $false
    try {
        $provider = $null
        $drive = $null
        $resolved = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path, [ref]$provider, [ref]$drive)
        if ($provider.Name -eq 'FileSystem') { return $resolved }
    } catch { $lookupFailed = $true }
    # A drive only the caller's function can see (New-PSDrive inside it): ask
    # again from there, as Get-PkCallerFunction does.
    if ($lookupFailed -and $null -ne $CallerState) {
        $q = [string][char]39
        $text = @'
& {
    $pkProvider = $null
    $pkDrive = $null
    try {
        $pkResolved = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath(__PATH__, [ref]$pkProvider, [ref]$pkDrive)
        if ($pkProvider.Name -eq 'FileSystem') { $pkResolved }
    } catch { }   # a path the caller's scope can't read either falls back below
}
'@
        $text = $text.Replace('__PATH__', $q + [System.Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent($Path) + $q)
        $hit = @($ExecutionContext.InvokeCommand.InvokeScript($CallerState, [scriptblock]::Create($text), @()))
        if ($hit.Count -gt 0) { return [string]$hit[0] }
    }
    # \tools while the current location is HKLM:, say: the root of that last
    # file-system location's drive, not the process's.
    if ($Path -match '^[\\/]') { return [System.IO.Path]::Combine([System.IO.Path]::GetPathRoot($Here), $Path.TrimStart('\', '/')) }
    # Not a path PowerShell can read (an unknown drive, say): this folder is the best guess.
    return [System.IO.Path]::Combine($Here, $Path)
}

function ConvertTo-PkPathText {
    # A FilePath or WorkingDirectory given as a file or folder object -> its
    # path; anything else as it is. On 5.1 an object from Get-ChildItem,
    # GetFiles() or .Parent casts to its bare name, so that takes its full path
    # instead. One made from a relative path ([IO.FileInfo]'a.exe') stays
    # relative: its FullName is based on the process's working directory.
    param($Path)
    if ($Path -isnot [System.IO.FileSystemInfo]) { return $Path }
    $text = [string]$Path
    if ($text -match '[\\/:]') { return $text }
    if ($null -ne $Path.PSObject.Properties['PSPath'] -or $Path.FullName -ne [System.IO.Path]::GetFullPath($text)) { return $Path.FullName }
    return $text
}

function Start-PkProcess {
    # .SYNOPSIS
    # Starts one program hidden, with its output captured in the background.
    # .DESCRIPTION
    # The output is read as it arrives, so a chatty program can't stall on a full
    # pipe. The program is tied to the script and dies if the script is killed.
    # Pass what this returns to Wait-PkProcess and Complete-PkProcess. Throws if the
    # program can't be started.
    # .PARAMETER FilePath
    # The program to run. A path with a folder in it is read as PowerShell reads
    # paths: .\tool.exe and bin\tool.exe are relative to your current location, and
    # drives like Data:\ or ~ work. A bare name (tool.exe) is found the way Windows
    # finds programs, mostly on PATH. Only an .exe is found without its extension:
    # write a .cmd wrapper out in full (npm.cmd). A file object (from
    # Get-ChildItem or Get-Item) is its full path.
    # .PARAMETER Arguments
    # Its command line: one string, passed exactly as written, or a list, each
    # element one argument, quoted for you (see ConvertTo-PkArgumentString).
    # .PARAMETER WorkingDirectory
    # Where to run it. Default: your current location. Read as PowerShell reads
    # paths, so a relative path is relative to your current location, and drives
    # like Data:\ or ~ work. A folder object is its full path.
    # .PARAMETER OutputEncoding
    # How to decode its output: a name like 'utf-8', a code page number (65001
    # or '65001'), or a [System.Text.Encoding]. Default: the console's code page.
    # .PARAMETER MaxOutputChars
    # Keep at most this many characters of each output stream (default 0, no
    # cap): past it, the first half and the last half, and the result's
    # StdoutDroppedChars and StderrDroppedChars say how many were left out.
    # The rest is still read, so the program never stalls on a full pipe.
    # .PARAMETER InheritStdin
    # Give the program PowerShell's own stdin. Without it, the program's input
    # is empty: one that reads it gets the end of it at once.
    # .OUTPUTS
    # A hashtable @{ Proc; StdoutTask; StderrTask; Stopwatch }. Proc is the
    # program's Process. Read its output from StdoutTask and StderrTask: Proc's
    # own StandardOutput, StandardError and StartInfo are usually not set.
    param(
        # Not [string], nor -WorkingDirectory: see ConvertTo-PkPathText.
        [Parameter(Mandatory)]
        $FilePath,
        $Arguments = "",
        $WorkingDirectory = "",
        $OutputEncoding = $null,
        [int]$MaxOutputChars = 0,
        [switch]$InheritStdin
    )
    # PowerShell skips a throw under SilentlyContinue when no try is up the call
    # stack, so what the kit refuses would go ahead. Every public function that
    # can throw does this. Not for the whole module, which would also hide a
    # caller's Stop from errors in their callbacks.
    if ($ErrorActionPreference -in @('SilentlyContinue', 'Ignore') -and -not $PSBoundParameters.ContainsKey('ErrorAction')) { $ErrorActionPreference = 'Continue' }
    # Invoke-PkProcessWithTimeout, Invoke-PkProcessBatch and Invoke-PkProcessDispatch
    # make the same check, naming themselves: keep the four in step.
    if ($MaxOutputChars -lt 0) { throw ("Start-PkProcess: -MaxOutputChars must be 0 (no cap) or more (got " + $MaxOutputChars + "). It's how many characters of each output stream to keep.") }
    return (Start-PkProcessCore -FilePath (ConvertTo-PkPathText $FilePath) -Arguments $Arguments -WorkingDirectory (ConvertTo-PkPathText $WorkingDirectory) -OutputEncoding $OutputEncoding -MaxOutputChars $MaxOutputChars -InheritStdin:$InheritStdin -CallerState $PSCmdlet.SessionState)
}

function Start-PkProcessCore {
    # Start-PkProcess's body. -CallerState: the public function's caller's
    # session, for paths only visible from there.
    param(
        [Parameter(Mandatory)]
        [string]$FilePath,
        $Arguments = "",
        [string]$WorkingDirectory = "",
        $OutputEncoding = $null,
        [int]$MaxOutputChars = 0,
        [switch]$InheritStdin,
        [System.Management.Automation.SessionState]$CallerState
    )
    $encoding = Resolve-PkEncoding -Encoding $OutputEncoding
    $commandLine = Resolve-PkArgumentList -Arguments $Arguments -FilePath $FilePath
    # A list with a NUL is refused element by element in
    # ConvertTo-PkArgumentStringCore; this catches a string.
    if ($commandLine.IndexOf([char]0) -ge 0) {
        throw "Arguments contains a NUL character, which can't be passed on a command line: Windows would end the command line there and drop the rest. Pass it another way (a file, an environment variable)."
    }
    # For a caller who never ran Initialize-ParallelKit. No-ops once done;
    # a failure warns once, as Initialize-ParallelKit would.
    if (-not [PkChildProcessJob]::IsInitialized) { $null = Initialize-PkChildProcessJob -Once }

    $psi = [System.Diagnostics.ProcessStartInfo]::new()
    $psi.FileName               = $FilePath
    $psi.Arguments              = $commandLine
    $psi.UseShellExecute        = $false
    if ($null -ne $encoding) {
        $psi.StandardOutputEncoding = $encoding
        $psi.StandardErrorEncoding  = $encoding
    }
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError  = $true
    # Without -InheritStdin, stdin is a pipe closed right after the start, so
    # the program reads end-of-input at once. On .NET Framework with a UTF-8
    # console, Process.Start has already written a byte-order mark into it, and
    # nothing stops that.
    $psi.RedirectStandardInput  = -not $InheritStdin
    $psi.CreateNoWindow         = $true

    # Relative paths mean your current location (the last file-system one if
    # that's HKLM:), not the process's working directory, which Set-Location
    # never changes.
    $here = $ExecutionContext.SessionState.Path.CurrentFileSystemLocation.ProviderPath
    if (-not [System.IO.Directory]::Exists($here)) { $here = $null }

    # In a try/catch: a .NET call that throws doesn't reliably stop the script,
    # and a $null process would be polled forever. The path handling throws on
    # characters Windows doesn't allow.
    $started = $null
    $lengthNote = ""
    try {
        if ($WorkingDirectory) {
            if ($null -ne $here) { $WorkingDirectory = Resolve-PkFileSystemPath -Path $WorkingDirectory -Here $here -CallerState $CallerState }
            $psi.WorkingDirectory = $WorkingDirectory
        } elseif ($null -ne $here) {
            $psi.WorkingDirectory = $here
        }
        # Only a path with a folder or drive in it: a bare name is left to
        # Windows' own search, which looks on PATH.
        if ($null -ne $here -and ($FilePath.Contains('\') -or $FilePath.Contains('/') -or $FilePath.Contains(':'))) {
            $psi.FileName = Resolve-PkFileSystemPath -Path $FilePath -Here $here -CallerState $CallerState
        }
        # In the job from its first instruction where possible; otherwise
        # Process.Start, then the job (a child started at once can miss it).
        $fallbackReason = $null
        $firstError = $null
        while ($true) {
            try {
                $started = [PkChildProcessJob]::TryStart($psi.FileName, $psi.Arguments, $psi.WorkingDirectory, $encoding, $InheritStdin, [ref]$fallbackReason)
                if ($null -eq $started) {
                    # Once per session: every later start falls back the same
                    # way, at the same cost.
                    if ($null -ne $fallbackReason -and [PkChildProcessJob]::ClaimFallbackWarning()) {
                        Write-PkMessage ("[WARNING] Starting programs with Process.Start and adding them to the Job Object just after, because " + $fallbackReason + ". A child a program starts straight away (cmd /c tool.exe) can escape the cleanup if PowerShell is killed outright. Shown once.") -Level Warn
                    }
                    $proc = [System.Diagnostics.Process]::Start($psi)
                    if (-not $InheritStdin) {
                        try { $proc.StandardInput.Close() } catch { }   # nothing is written, so a failed close is a pipe whose program has already gone
                    }
                }
                break
            } catch {
                if ($null -ne $firstError) {
                    # The retry with shorter paths failed too: put the paths back
                    # and throw the first error.
                    $psi.FileName = $longFile
                    $psi.WorkingDirectory = $longDir
                    throw $firstError
                }
                $firstError = $_
                # Windows won't start a program by a path of 260+ characters or
                # in a folder of 259+, even with long paths on. Try once more
                # without their . and .. parts, or with the 8.3 short names,
                # where the volume has them.
                $longFile = $psi.FileName
                $longDir = $psi.WorkingDirectory
                $shortFile = $null
                $shortDir = $null
                $fileTooLong = $false
                $dirTooLong = $false
                if ($longFile.Length -ge 260) { $shortFile = [PkChildProcessJob]::GetShortPath($longFile, 260); $fileTooLong = $null -eq $shortFile }
                if ($longDir.Length -ge 259) { $shortDir = [PkChildProcessJob]::GetShortPath($longDir, 259); $dirTooLong = $null -eq $shortDir }
                if ($fileTooLong -or $dirTooLong -or ($null -eq $shortFile -and $null -eq $shortDir)) {
                    # Windows' own error doesn't say the length is why.
                    if ($fileTooLong) { $lengthNote = "The program's path is " + $longFile.Length + " characters: Windows won't start a program by a path of 260 or more, and the kit found no 8.3 short name to try instead. Use a shorter path." }
                    elseif ($dirTooLong) { $lengthNote = "The working folder's path is " + $longDir.Length + " characters: Windows won't start a program in a folder of 259 or more, and the kit found no 8.3 short name to try instead. Use a shorter path." }
                    throw
                }
                if ($null -ne $shortFile) { $psi.FileName = $shortFile }
                if ($null -ne $shortDir) { $psi.WorkingDirectory = $shortDir }
            }
        }
    } catch {
        $tried = ""
        if ($psi.FileName -ne $FilePath) { $tried = " (" + $psi.FileName + ")" }
        # Windows' reason, without PowerShell's "Exception calling <method>" wrapper.
        $reason = [string]$_
        if ($_.Exception -is [System.Management.Automation.MethodInvocationException] -and $null -ne $_.Exception.InnerException) { $reason = $_.Exception.InnerException.Message }
        if ($lengthNote) { $reason = $reason.TrimEnd('.') + ". " + $lengthNote }
        # The original goes along as the inner exception:
        # Get-PkStartFailureCause reads Windows' error code from it.
        throw [System.Management.Automation.RuntimeException]::new("Start-PkProcess: could not start '" + $FilePath + "'" + $tried + ": " + $reason, $_.Exception)
    }
    # The output is read in chunks (PkStreamReadTask), so Complete-PkProcess
    # can keep what arrived when a stream times out.
    if ($null -ne $started) {
        $proc = $started.Process
        $stdout = $started.Stdout
        $stderr = $started.Stderr
    } else {
        # Assign fails with error 5 for a program that has already exited, which
        # is harmless: only a running one outside the Job Object is worth a
        # warning. With no Job Object at all, the setup has warned already.
        $assignWhy = $null
        if (-not [PkChildProcessJob]::Assign($proc, [ref]$assignWhy) -and [PkChildProcessJob]::IsInitialized -and -not $proc.HasExited -and [PkChildProcessJob]::ClaimAssignWarning()) {
            Write-PkMessage ("[WARNING] Windows wouldn't add a program to the kit's Job Object (process " + $proc.Id + ", " + $psi.FileName + ": " + $assignWhy + "). It isn't cleaned up if PowerShell is killed outright, and killing it reaches what it started only through taskkill. Shown once.") -Level Warn
        }
        $stdout = $proc.StandardOutput
        $stderr = $proc.StandardError
    }
    # If a reader can't start, nothing would read the output or hold the
    # program: end it and what it started, and fail the start.
    $stdoutTask = $null
    try {
        $stdoutTask = [PkStreamReadTask]::Run($stdout, $MaxOutputChars)
        $stderrTask = [PkStreamReadTask]::Run($stderr, $MaxOutputChars)
    } catch {
        $reason = [string]$_
        if ($_.Exception -is [System.Management.Automation.MethodInvocationException] -and $null -ne $_.Exception.InnerException) { $reason = $_.Exception.InnerException.Message }
        $treeNote = Stop-PkFailedStartTree -Process $proc
        # A reader whose task started ends when the pipe closes with the
        # program; one that didn't start is closed here.
        if ($null -eq $stdoutTask) { try { $stdout.Dispose() } catch { } }   # closing an unread pipe: nothing to report if it fails
        try { $stderr.Dispose() } catch { }   # the same
        $failure = "Start-PkProcess: could not start '" + $FilePath + "': its output couldn't be read (" + $reason + "), so it was stopped."
        if ($treeNote) { $failure = "Start-PkProcess: could not start '" + $FilePath + "': its output couldn't be read (" + $reason + "). " + $treeNote }
        throw [System.Management.Automation.RuntimeException]::new($failure, $_.Exception)
    }
    # Invoke-PkProcessDispatch's default starter and Invoke-PkProcessBatch's
    # starter copy these four keys onto their jobs: a new key goes in all three.
    return @{
        Proc       = $proc
        StdoutTask = $stdoutTask
        StderrTask = $stderrTask
        Stopwatch  = [System.Diagnostics.Stopwatch]::StartNew()
    }
}

function Stop-PkProcessTree {
    # .SYNOPSIS
    # Kills one or more programs and every program they started.
    # .DESCRIPTION
    # A program the kit started is killed through its own Job Object, with
    # everything it started, even a child whose parent has already exited, so
    # none is left running and holding its output open. Any other program, one
    # without such a job (StartMode NoJob, or Windows refused it), or one
    # Windows won't end that way goes to taskkill /T, which misses a child
    # whose parent has exited, in as few calls as Windows' command-line limit
    # allows; if taskkill can't start, fails, or is still running after 10
    # seconds (it's killed then), each program is killed directly.
    # .PARAMETER Process
    # The program(s), such as the Proc that Start-PkProcess returns.
    # .OUTPUTS
    # [bool] For one program, $true if this call killed it, even if part of its
    # tree couldn't be killed, and $false if it had already exited. For several,
    # $true if this call killed any of them.
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [System.Diagnostics.Process[]]$Process
    )
    return Stop-PkProcessTreeCore -Process $Process
}

function Stop-PkProcessTreeCore {
    # Stop-PkProcessTree's body. The other parameters are the harness's: a
    # stand-in taskkill, a shorter wait, a shorter argument-list limit.
    param(
        [AllowEmptyCollection()]
        [System.Diagnostics.Process[]]$Process,
        [string]$TaskkillPath = (Join-Path $env:SystemRoot 'System32\taskkill.exe'),
        [int]$TaskkillWaitMs = 10000,
        [int]$MaxArgumentLength = 0
    )
    $alive = [System.Collections.Generic.List[System.Diagnostics.Process]]::new()
    # A disposed Process reads $null for HasExited and Id (no throw), and an
    # empty /PID fails taskkill for the whole list, so it's left out.
    foreach ($p in $Process) { if ($null -ne $p -and $p.HasExited -eq $false -and $null -ne $p.Id) { $alive.Add($p) } }
    if ($alive.Count -eq 0) { return $false }
    $killed = $false
    # A tree job ends the program and everything it started, an orphaned child
    # included; taskkill /T, which finds children only through their parent, is
    # for the rest.
    $viaTaskkill = [System.Collections.Generic.List[System.Diagnostics.Process]]::new()
    foreach ($p in $alive) { if ([PkChildProcessJob]::KillTree($p)) { $killed = $true } else { $viaTaskkill.Add($p) } }
    # One command line for every PID passes Windows' 32,767-character limit at
    # roughly 2,500 programs: as many taskkill calls as it takes.
    if ($MaxArgumentLength -le 0) { $MaxArgumentLength = 32000 - $TaskkillPath.Length }
    $ids = [int[]]@(foreach ($p in $viaTaskkill) { $p.Id })
    foreach ($taskkillArgs in $(if ($ids.Count -gt 0) { Split-PkTaskkillArgumentList -Ids $ids -MaxLength $MaxArgumentLength })) {
        $psi = [System.Diagnostics.ProcessStartInfo]::new($TaskkillPath, $taskkillArgs)
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        try {
            $taskkill = [System.Diagnostics.Process]::Start($psi)
            try {
                # Read both pipes while taskkill runs: it prints a line per
                # process it kills, and on a large kill a full pipe blocks it.
                $taskkillOut = $taskkill.StandardOutput.ReadToEndAsync()
                $taskkillErr = $taskkill.StandardError.ReadToEndAsync()
                if ($taskkill.WaitForExit($TaskkillWaitMs)) {
                    if ($taskkill.ExitCode -eq 0) { $killed = $true }
                    try { $null = [System.Threading.Tasks.Task]::WaitAll(@($taskkillOut, $taskkillErr), 2000) } catch { }  # the reads only keep the pipes drained; their text isn't used
                } else {
                    # Still running after its wait (hung, or held up by security
                    # software): killed, so it isn't left outside the Job
                    # Object. The fallback below kills the programs.
                    try { $taskkill.Kill(); $null = $taskkill.WaitForExit(2000) } catch { }  # it exited between the wait and the kill
                }
            } finally { $taskkill.Dispose() }
        } catch { }  # taskkill missing or blocked: the fallback below still kills each process itself
    }
    # taskkill fails if any process in a tree couldn't be killed, even when it
    # killed the program, so a listed process now gone counts as killed.
    # Stop-PkProgramTree reads the result.
    if (-not $killed) {
        foreach ($p in $alive) { if ($p.HasExited) { $killed = $true; break } }
    }
    foreach ($p in $alive) {
        if (-not $p.HasExited) {
            try { $p.Kill(); $killed = $true } catch { }  # it exited between the check and the kill
        }
    }
    if ($killed) {
        foreach ($p in $alive) {
            try { $null = $p.WaitForExit(5000) } catch { }  # disposed by its owner meanwhile; one failed wait mustn't skip the others
        }
    }
    return $killed
}

function Split-PkTaskkillArgumentList {
    # taskkill argument lists ('/T /F /PID 1 /PID 2 ...') for these PIDs, as few
    # as fit in MaxLength characters each.
    param([int[]]$Ids, [int]$MaxLength)
    $lists = [System.Collections.Generic.List[string]]::new()
    $current = [System.Text.StringBuilder]::new('/T /F')
    $count = 0
    foreach ($id in $Ids) {
        $part = ' /PID ' + $id
        if ($count -gt 0 -and $current.Length + $part.Length -gt $MaxLength) {
            $lists.Add($current.ToString())
            $null = $current.Clear().Append('/T /F')
            $count = 0
        }
        $null = $current.Append($part)
        $count++
    }
    if ($count -gt 0) { $lists.Add($current.ToString()) }
    return ,$lists
}

function Stop-PkJobProcess {
    # Kills every running job's program in one Stop-PkProcessTree call (one
    # taskkill at most), then ends each killed program's tree job once more and
    # warns, with -Why, if Windows won't or the program has none; then
    # -KillTreeOnExit's leftovers. Used by the dispatcher's force-stop and
    # Invoke-PkProcessWithTimeout's cleanup.
    param([System.Collections.Generic.List[hashtable]]$Jobs, [string]$Why = 'a force-stop')
    $procs = foreach ($job in $Jobs) { if ($job['Proc'] -is [System.Diagnostics.Process]) { $job['Proc'] } }
    $running = @(foreach ($p in $procs) { if ($p.HasExited -eq $false) { $p } })
    $killed = $false
    try { $killed = Stop-PkProcessTree -Process @($procs) } catch { }  # best effort; each job is still waited on and disposed after
    # Each killed program's tree job again, as Stop-PkProgramTree does after a
    # kill: a second KillTree fails only if Windows won't end it. A killed
    # program with no tree job may have left a child whose parent had exited.
    foreach ($p in $running) {
        try {
            if (-not [PkChildProcessJob]::HasTree($p)) { if ($killed -and $p.HasExited) { Write-PkKillTreeWarning -ProcessId $p.Id -Why $Why -NoTree } }
            elseif (-not [PkChildProcessJob]::KillTree($p)) { Write-PkKillTreeWarning -ProcessId $p.Id -Why $Why }
        } catch { }  # best effort, as above
    }
    foreach ($job in $Jobs) { if ($job['KillTree']) { try { Stop-PkExitedJobTree -Job $job } catch { } } }  # best effort, as above
    # The kills are done: release each tree job's handle now rather than at
    # garbage collection, since KillTree leaves it open and these jobs won't
    # reach Complete-PkProcess, which would release it.
    foreach ($job in $Jobs) { if ($job['Proc'] -is [System.Diagnostics.Process]) { try { [PkChildProcessJob]::ReleaseTree($job['Proc']) } catch { } } }  # nothing to report
}

function Get-PkJobTimeLimit {
    # A job's time limit in seconds: its TimeoutSeconds key, else the default; 0
    # = none. Throws on a bad key, by the same rule as the engines'
    # -TimeoutSeconds.
    param([hashtable]$Job, [double]$DefaultTimeoutSeconds = 0)
    $value = $Job['TimeoutSeconds']
    if ($null -eq $value) { return $DefaultTimeoutSeconds }
    $limit = 0.0
    $parsed = [double]::TryParse([string]$value, [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$limit)
    if (-not $parsed -or [double]::IsNaN($limit) -or [double]::IsInfinity($limit) -or $limit -lt 0) {
        throw ("TimeoutSeconds must be a number of seconds, 0 (no limit) or more (got '" + $value + "').")
    }
    return $limit
}

function Get-PkJobOutputLimit {
    # A job's output cap: its MaxOutputChars key, else the default; 0 = none.
    # Throws on a bad key.
    param([hashtable]$Job, [int]$DefaultMaxOutputChars = 0)
    $value = $Job['MaxOutputChars']
    if ($null -eq $value) { return $DefaultMaxOutputChars }
    $cap = [long]0
    $parsed = [long]::TryParse(([string]$value).Trim(), [System.Globalization.NumberStyles]::None, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$cap)
    if (-not $parsed -or $cap -gt [int]::MaxValue) {
        throw ("MaxOutputChars must be a whole number of characters, 0 (no cap) or more (got '" + $value + "').")
    }
    return [int]$cap
}

function Get-PkJobSwitch {
    # A job's own $true/$false key (InheritStdin, KillTreeOnExit), else the
    # engine's switch. Text like 'True' is taken; a number isn't.
    param([hashtable]$Job, [string]$Key, [bool]$Default = $false)
    $value = $Job[$Key]
    if ($null -eq $value) { return $Default }
    $on = $false
    if (-not [bool]::TryParse([string]$value, [ref]$on)) { throw ($Key + " must be `$true or `$false (got '" + $value + "').") }
    return $on
}

function Stop-PkTimedOutJob {
    # Kills a dispatcher job's program tree once it passes its TimeLimit, and
    # sets TimedOut. Only a real Process is timed.
    param([hashtable]$Job)
    $proc = $Job['Proc']
    $clock = $Job['Stopwatch']
    if ($proc -isnot [System.Diagnostics.Process] -or $clock -isnot [System.Diagnostics.Stopwatch]) { return }
    if ($proc.HasExited -or $clock.Elapsed.TotalSeconds -lt $Job['TimeLimit']) { return }
    # TimedOut only if this call killed it: one that exited right at the
    # deadline didn't time out. TimeLimit is set to 0 first, so there's one
    # attempt, not one per dispatcher pass.
    $Job['TimeLimit'] = 0
    $stopped = Stop-PkProgramTree -Process $proc
    if ($stopped -eq 'Killed' -or $stopped -eq 'Refused' -or $stopped -eq 'KilledNoTree') {
        $Job['TimedOut'] = $true
        if ($stopped -ne 'Killed') { Write-PkKillTreeWarning -ProcessId $proc.Id -Why 'its time limit' -NoTree:($stopped -eq 'KilledNoTree') }
    } elseif ($stopped -eq 'NotKilled' -or $stopped -eq 'Unknown') {
        Write-PkMessage ("ProcessDispatch: a job passed its time limit, but its program (process " + $proc.Id + ") couldn't be stopped. It holds its slot until it exits.") -Level Warn
    }
}

function Stop-PkProgramTree {
    # Ends one program (Stop-PkProcessTree), checks its tree job after a kill,
    # and with -Leftovers ends what an exited one left. Returns Killed,
    # NotKilled, Unknown (state unreadable), Exited, or Refused / NoTree /
    # KilledNoTree when what it started may still be running. The force-stop
    # kills in one batch instead, and Stop-PkJobProcess repeats this post-kill
    # check.
    param([Parameter(Mandatory)][System.Diagnostics.Process]$Process, [switch]$Leftovers)
    # A Process never started, or disposed, reads $null here (no throw): it
    # can't be read or killed by its handle. Its tree job still works.
    if ($null -eq $Process.HasExited) {
        if ($Leftovers -and [PkChildProcessJob]::KillTree($Process)) { return 'Exited' }
        return 'Unknown'
    }
    $killed = $false
    if ($Process.HasExited -eq $false) {
        $killed = Stop-PkProcessTree -Process $Process
        if (-not $killed -and -not $Process.HasExited) { return 'NotKilled' }
    }
    $done = 'Exited'
    if ($killed) { $done = 'Killed' }
    if (-not $killed -and -not $Leftovers) { return $done }
    # The tree job even after a kill: if Windows wouldn't end it, taskkill /T
    # can miss an orphaned child. A second KillTree ends an empty job, so it
    # fails only on a refusal, which has no fallback.
    if ([PkChildProcessJob]::HasTree($Process)) {
        if ([PkChildProcessJob]::KillTree($Process)) { return $done }
        return 'Refused'
    }
    # Without a tree job, the kill (taskkill /T, or the program alone if
    # taskkill failed) misses at least a child whose parent had exited; what a
    # program that had exited left can't be reached at all.
    if ($killed) { return 'KilledNoTree' }
    return 'NoTree'
}

function Stop-PkFailedStartTree {
    # A failed start's rollback: ends the program and what it started, releases
    # its tree job and handle, and returns '' or a sentence for the failure
    # report on what may still be running.
    param([Parameter(Mandatory)][System.Diagnostics.Process]$Process)
    # Process.Id reads $null once the Process is disposed (a custom -JobStarter
    # may have done that): the sentence then names no process.
    $id = $Process.Id
    $stopped = 'Exited'
    try { $stopped = Stop-PkProgramTree -Process $Process -Leftovers } catch { }   # best effort: the failed start is what's reported
    try { [PkChildProcessJob]::ReleaseTree($Process) } catch { }   # its tree job's handle, now rather than at garbage collection
    try { $Process.Dispose() } catch { }   # the same, for the process handle
    $name = 'The program'
    if ($null -ne $id) { $name = 'Its program (process ' + $id + ')' }
    switch ($stopped) {
        'NotKilled' { return ($name + " couldn't be stopped and is still running.") }
        'Unknown'   { return ($name + "'s state couldn't be read (its Process object was disposed), so it and what it started may still be running.") }
        'Refused'   { return ($name + " has ended, but Windows wouldn't end its own Job Object, so what it started may still be running. That ends when PowerShell does.") }
        'NoTree'    { return ($name + " had ended, and it has no Job Object of its own, so what it started may still be running.") }
        'KilledNoTree' { return ($name + " was stopped, but it has no Job Object of its own, so what it started may still be running.") }
    }
    return ''
}

function Write-PkKillTreeWarning {
    # A kill whose tree job Windows wouldn't end, or (-NoTree) of a program
    # with none. Each once per session, shared with -KillTreeOnExit's warning
    # for the same cause (Stop-PkExitedJobTree).
    param([int]$ProcessId, [string]$Why, [switch]$NoTree)
    if ($NoTree) {
        if (-not [PkChildProcessJob]::ClaimNoTreeWarning()) { return }
        Write-PkMessage ("[WARNING] Killing process " + $ProcessId + " (" + $Why + ") may have left what it started running: the program has no Job Object of its own, so killing it can miss what it started, such as a child whose parent has already exited. Shown once.") -Level Warn
        return
    }
    if (-not [PkChildProcessJob]::ClaimKillTreeWarning()) { return }
    Write-PkMessage ("[WARNING] Killing process " + $ProcessId + " (" + $Why + ") may have left what it started running: Windows wouldn't end the program's own Job Object. It still ends when PowerShell does. Shown once.") -Level Warn
}

function Stop-PkExitedJobTree {
    # -KillTreeOnExit: once a job's program has exited, ends what it left
    # running. No tree job, or one Windows won't end, warns once per session,
    # shared with Write-PkKillTreeWarning's warning for the same cause.
    # KillTree is cleared first, so each job gets one attempt, though the
    # dispatcher's poll calls this every pass.
    param([hashtable]$Job)
    $proc = $Job['Proc']
    if ($proc -isnot [System.Diagnostics.Process] -or $proc.HasExited -ne $true) { return }
    $Job['KillTree'] = $false
    $stopped = Stop-PkProgramTree -Process $proc -Leftovers
    if ($stopped -eq 'NoTree' -and [PkChildProcessJob]::ClaimNoTreeWarning()) {
        Write-PkMessage ("[WARNING] -KillTreeOnExit can't stop what process " + $proc.Id + " left running: the program has no Job Object of its own (Windows refused one, the kit has no Job Object, or the kit didn't start it), so anything it started is left running. Shown once.") -Level Warn
    } elseif ($stopped -eq 'Refused' -and [PkChildProcessJob]::ClaimKillTreeWarning()) {
        Write-PkMessage ("[WARNING] -KillTreeOnExit couldn't stop what process " + $proc.Id + " left running: Windows wouldn't end the program's own Job Object, so anything it started may still be running. It still ends when PowerShell does. Shown once.") -Level Warn
    }
}

function Wait-PkProcess {
    # .SYNOPSIS
    # Waits for a program to exit, with a timeout that can't overrun.
    # .DESCRIPTION
    # Waits on the process handle itself. Process.WaitForExit(int) also waits for
    # redirected output and can hang well past its own timeout.
    # .PARAMETER Process
    # The program, such as the Proc that Start-PkProcess returns.
    # .PARAMETER TimeoutMs
    # How long to wait, in milliseconds; 0 or more, and 0 just checks.
    # .OUTPUTS
    # [bool] $true if it exited in time.
    param(
        [Parameter(Mandatory)]
        [System.Diagnostics.Process]$Process,
        [Parameter(Mandatory)]
        [int]$TimeoutMs
    )
    if ($ErrorActionPreference -in @('SilentlyContinue', 'Ignore') -and -not $PSBoundParameters.ContainsKey('ErrorAction')) { $ErrorActionPreference = 'Continue' }   # see Start-PkProcess
    # -1 would wait until the program exits, forever if it never does.
    if ($TimeoutMs -lt 0) { throw ("Wait-PkProcess: -TimeoutMs must be 0 or more (got " + $TimeoutMs + "). It's how long to wait, in milliseconds; 0 just checks.") }
    # A WaitHandle borrows the process handle, as in Wait-PkRunningJob; its own
    # handle goes back before Dispose, so Dispose doesn't close the process's.
    $waitHandle = [System.Threading.ManualResetEvent]::new($false)
    $origHandle = $waitHandle.SafeWaitHandle
    $waitHandle.SafeWaitHandle = [Microsoft.Win32.SafeHandles.SafeWaitHandle]::new($Process.Handle, $false)
    try {
        return $waitHandle.WaitOne($TimeoutMs)
    } finally {
        $waitHandle.SafeWaitHandle = $origHandle
        $waitHandle.Dispose()
    }
}

function Wait-PkRunningJob {
    # The dispatch loop's pause: until a running program exits, the token is
    # canceled, or TimeoutMs passes. Exited programs aren't waited on: a
    # -JobPollCompleted that still says not done would leave a signaled handle
    # that ends every wait at once. WaitAny takes 63 handles on an STA thread,
    # so at most 62 programs plus the token.
    param(
        [System.Collections.Generic.List[hashtable]]$Jobs,
        [System.Threading.CancellationToken]$CancelToken,
        [int]$TimeoutMs
    )
    $waits = [System.Collections.Generic.List[System.Threading.WaitHandle]]::new()
    $origHandles = [System.Collections.Generic.List[object]]::new()
    try {
        foreach ($job in $Jobs) {
            if ($waits.Count -ge 62) { break }
            $proc = $job['Proc']
            if ($proc -isnot [System.Diagnostics.Process] -or $proc.HasExited) { continue }
            $procHandle = $proc.Handle
            $waitHandle = [System.Threading.ManualResetEvent]::new($false)
            $origHandle = $waitHandle.SafeWaitHandle
            $waitHandle.SafeWaitHandle = [Microsoft.Win32.SafeHandles.SafeWaitHandle]::new($procHandle, $false)
            $waits.Add($waitHandle)
            $origHandles.Add($origHandle)
        }
        if ($waits.Count -gt 0) {
            $waits.Add($CancelToken.WaitHandle)
            $null = [System.Threading.WaitHandle]::WaitAny($waits.ToArray(), $TimeoutMs)
            return
        }
    } catch {
        # A process that can't be waited on (one a custom -JobStarter made, say)
        # is left to -JobPollCompleted; here it only means sleeping.
    } finally {
        for ($i = 0; $i -lt $origHandles.Count; $i++) {
            $waits[$i].SafeWaitHandle = $origHandles[$i]
            $waits[$i].Dispose()
        }
    }
    [System.Threading.Thread]::Sleep($TimeoutMs)
}

function Get-PkProcessDuration {
    # How long a program ran, start to exit or kill; $null if it isn't a
    # Process, hasn't exited, or was disposed (Dispose loses the times).
    param($Process)
    if ($Process -isnot [System.Diagnostics.Process]) { return $null }
    try {
        if ($Process.HasExited -ne $true) { return $null }
        return ($Process.ExitTime - $Process.StartTime)
    } catch { return $null }   # times not readable: no duration, rather than a throw inside -JobFinalize
}

function Complete-PkProcess {
    # .SYNOPSIS
    # Collects the exit code and output of a program that has exited.
    # .DESCRIPTION
    # A program that exited can still have its output held open by a program it
    # started, so reading the output is time-limited too; StreamTimedOut says when
    # that limit was hit. The stream it gave up on comes back with what arrived
    # before then: cut short, not lost. Its read carries on in the background
    # until that program lets go of it (it's killed with PowerShell at the
    # latest), dropping what arrives after: the text handed over is that
    # stream's text from then on, and calling this again on the same job
    # returns the same. A stream whose read failed comes back $null, with the
    # reason in StreamError, even if the other stream timed out.
    # .PARAMETER Job
    # What Start-PkProcess returned, or a dispatcher job with the same keys.
    # .PARAMETER StreamTimeoutMs
    # How long to wait for the output after the program exits,
    # in milliseconds (default 15000); 0 or more, and 0 doesn't wait. On a job
    # the dispatcher's default -JobPollCompleted has already waited on, only
    # what's left of it after that wait. Not given there, it's the
    # dispatcher's own -StreamTimeoutMs, so nothing is left.
    # .PARAMETER Dispose
    # Dispose the process object afterwards.
    # .OUTPUTS
    # An object with ExitCode, Stdout, Stderr, StreamTimedOut, StreamError,
    # Duration (how long the program ran, from its start to its exit or kill),
    # and StdoutDroppedChars and StderrDroppedChars (how many characters
    # Start-PkProcess's -MaxOutputChars left out of each; 0 with no cap).

    # Only -Job by position: otherwise `-Dispose $true` would bind $true to
    # -StreamTimeoutMs (1 ms) and cut the output off without an error.
    [CmdletBinding(PositionalBinding = $false)]
    param(
        [Parameter(Mandatory, Position = 0)]
        [hashtable]$Job,
        # The same 15000 default as Invoke-PkProcessWithTimeout,
        # Invoke-PkProcessDispatch and Invoke-PkProcessBatch: keep the four in
        # step.
        [int]$StreamTimeoutMs = 15000,
        [switch]$Dispose
    )
    if ($ErrorActionPreference -in @('SilentlyContinue', 'Ignore') -and -not $PSBoundParameters.ContainsKey('ErrorAction')) { $ErrorActionPreference = 'Continue' }   # see Start-PkProcess
    # -1 would wait as long as a leftover child holds the output.
    # Invoke-PkProcessWithTimeout checks it before starting its program.
    if ($StreamTimeoutMs -lt 0) {
        throw ("Complete-PkProcess: -StreamTimeoutMs must be 0 or more (got " + $StreamTimeoutMs + "). It's how long to wait for the output after the program exits, in milliseconds; 0 doesn't wait.")
    }
    $result = [ordered]@{ ExitCode = $null; Stdout = $null; Stderr = $null; StreamTimedOut = $false; StreamError = $null; Duration = $null
                          StdoutDroppedChars = [long]0; StderrDroppedChars = [long]0 }
    # -KillTreeOnExit before waiting for the output: what the program left
    # running can hold its pipes open. The dispatcher's default poll may have
    # done it already.
    if ($Job['KillTree']) { Stop-PkExitedJobTree -Job $Job }
    # A custom starter's job may have no read tasks, and a read can fail:
    # neither throws, since a throw in -JobFinalize stops the dispatcher.
    $tasks = [System.Collections.Generic.List[System.Threading.Tasks.Task]]::new()
    if ($null -ne $Job['StdoutTask']) { $tasks.Add($Job['StdoutTask']) }
    if ($null -ne $Job['StderrTask']) { $tasks.Add($Job['StderrTask']) }
    # After the dispatcher's default poll, only what's left of the wait
    # (OutputWait, OutputWaitMs). Once an abort's wait is over (OutputWaitOver),
    # at most 250 ms.
    $limitMs = $StreamTimeoutMs
    if ($Job['OutputWait'] -is [System.Diagnostics.Stopwatch]) {
        if (-not $PSBoundParameters.ContainsKey('StreamTimeoutMs') -and $Job['OutputWaitMs'] -is [int]) { $limitMs = $Job['OutputWaitMs'] }
        $waitMs = [int][Math]::Max(0, $limitMs - $Job['OutputWait'].ElapsedMilliseconds)
    } else {
        $waitMs = $limitMs
    }
    if ($Job['OutputWaitOver']) { $waitMs = [Math]::Min($waitMs, 250) }
    if ($tasks.Count -gt 0) {
        try {
            if (-not [System.Threading.Tasks.Task]::WaitAll($tasks.ToArray(), $waitMs)) { $result.StreamTimedOut = $true }
        } catch {
            $result.StreamError = [string]$_.Exception.Message
        }
        # The failed read's own reason, read from each task: WaitAll throws only
        # once both have finished.
        foreach ($task in $tasks) {
            if ($task.IsFaulted) { $result.StreamError = [string]$task.Exception.GetBaseException().Message; break }
        }
    }
    # A stream still open at the timeout gives what arrived before it; its read
    # goes on in the background, and Snapshot keeps the text it returns.
    $ranToCompletion = [System.Threading.Tasks.TaskStatus]::RanToCompletion
    foreach ($stream in 'Stdout', 'Stderr') {
        $task = $Job[$stream + 'Task']
        if ($null -eq $task) { continue }
        if ($task.Status -eq $ranToCompletion) { $result[$stream] = $task.Result }
        elseif (-not $task.IsCompleted -and $task -is [PkStreamReadTask]) { $result[$stream] = $task.Snapshot() }
        # Read DroppedChars after taking the text: the count is fixed once the
        # text is.
        if ($task -is [PkStreamReadTask]) { $result[$stream + 'DroppedChars'] = $task.DroppedChars }
    }
    $result.ExitCode = $Job['Proc'].ExitCode
    # The program's run time, not the output's: read before Dispose, which loses
    # the process times.
    $result.Duration = Get-PkProcessDuration -Process $Job['Proc']
    # The program has exited: its tree job's handle can go. Anything it left
    # running stays in the kit's job.
    if ($Job['Proc'] -is [System.Diagnostics.Process]) { [PkChildProcessJob]::ReleaseTree($Job['Proc']) }
    if ($Dispose) { $Job['Proc'].Dispose() }
    return [pscustomobject]$result
}

function Invoke-PkProcessWithTimeout {
    # .SYNOPSIS
    # Runs one program to completion, with a hard time limit.
    # .DESCRIPTION
    # Throws if the program had to be killed: because it ran past -TimeoutMs, or
    # because the run was aborted or canceled while it was going. Anything the
    # program started is killed with it. During an abort or cancel it throws
    # without starting the program.
    # .PARAMETER FilePath
    # The program to run, as for Start-PkProcess.
    # .PARAMETER Arguments
    # Its command line: one string, passed exactly as written, or a list, each
    # element one argument, quoted for you (see ConvertTo-PkArgumentString).
    # .PARAMETER TimeoutMs
    # The time limit in milliseconds (default 60000), at least 1.
    # .PARAMETER StreamTimeoutMs
    # How long to wait for the output after the program exits,
    # in milliseconds (default 15000); 0 or more, and 0 doesn't wait.
    # .PARAMETER WorkingDirectory
    # Where to run it, as for Start-PkProcess. Default: your current location.
    # .PARAMETER OutputEncoding
    # How to decode its output, as for Start-PkProcess.
    # .PARAMETER MaxOutputChars
    # Keep at most this many characters of each output stream, as for
    # Start-PkProcess (default 0, no cap).
    # .PARAMETER InheritStdin
    # Give the program PowerShell's own stdin, as for Start-PkProcess. Without
    # it, the program's input is empty.
    # .PARAMETER KillTreeOnExit
    # When the program exits, kill whatever it started that's still running, so
    # nothing it left behind holds its output open. Only for a program Windows
    # gave a Job Object of its own, the normal case; for one without, it warns
    # once per session.
    # .PARAMETER IgnoreAbort
    # Start and keep going during an abort, for a cleanup or restore step that has
    # to run because of it.
    # .OUTPUTS
    # Complete-PkProcess's object: ExitCode, Stdout, Stderr, StreamTimedOut,
    # StreamError, Duration (how long the program ran, from its start to its
    # exit or kill), StdoutDroppedChars and StderrDroppedChars.
    # .EXAMPLE
    # $r = Invoke-PkProcessWithTimeout -FilePath git.exe -Arguments 'rev-parse HEAD' -TimeoutMs 10000
    param(
        # Not [string], nor -WorkingDirectory: see ConvertTo-PkPathText.
        [Parameter(Mandatory)]
        $FilePath,
        $Arguments = "",
        [int]$TimeoutMs = 60000,
        # The same 15000 default as Complete-PkProcess, Invoke-PkProcessDispatch
        # and Invoke-PkProcessBatch: keep the four in step.
        [int]$StreamTimeoutMs = 15000,
        $WorkingDirectory = "",
        $OutputEncoding = $null,
        [int]$MaxOutputChars = 0,
        [switch]$InheritStdin,
        [switch]$KillTreeOnExit,
        [switch]$IgnoreAbort
    )
    if ($ErrorActionPreference -in @('SilentlyContinue', 'Ignore') -and -not $PSBoundParameters.ContainsKey('ErrorAction')) { $ErrorActionPreference = 'Continue' }   # see Start-PkProcess
    # Checked before starting anything: 0 or less would kill the program at once.
    if ($TimeoutMs -lt 1) { throw ("Invoke-PkProcessWithTimeout: -TimeoutMs must be at least 1 (got " + $TimeoutMs + "). It's the program's time limit in milliseconds.") }
    # Complete-PkProcess makes the same check, but only after the program has run.
    if ($StreamTimeoutMs -lt 0) { throw ("Invoke-PkProcessWithTimeout: -StreamTimeoutMs must be 0 or more (got " + $StreamTimeoutMs + "). It's how long to wait for the output after the program exits, in milliseconds; 0 doesn't wait.") }
    # Start-PkProcess, Invoke-PkProcessBatch and Invoke-PkProcessDispatch make the
    # same check: keep the four in step.
    if ($MaxOutputChars -lt 0) { throw ("Invoke-PkProcessWithTimeout: -MaxOutputChars must be 0 (no cap) or more (got " + $MaxOutputChars + "). It's how many characters of each output stream to keep.") }
    $FilePath = ConvertTo-PkPathText $FilePath
    # Here as well as in the loop, which only looks after its first wait: a
    # quick program would have run to the end by then.
    if (-not $IgnoreAbort -and ((Test-PkAbortSignal) -or (Test-PkCancelRequested))) { throw ("'" + $FilePath + "' wasn't started because the run is being aborted") }
    $job = Start-PkProcessCore -FilePath $FilePath -Arguments $Arguments -WorkingDirectory (ConvertTo-PkPathText $WorkingDirectory) -OutputEncoding $OutputEncoding -MaxOutputChars $MaxOutputChars -InheritStdin:$InheritStdin -CallerState $PSCmdlet.SessionState
    $job['KillTree'] = $KillTreeOnExit.IsPresent
    try {
        # Short slices, so an abort or cancel is noticed within a moment.
        $waited  = [System.Diagnostics.Stopwatch]::StartNew()
        $exited  = $false
        $stopWhy = $null
        while (-not $exited) {
            $remainingMs = $TimeoutMs - $waited.ElapsedMilliseconds
            if ($remainingMs -le 0) { $stopWhy = ("did not exit within " + $TimeoutMs + "ms"); break }
            $exited = Wait-PkProcess -Process $job['Proc'] -TimeoutMs ([Math]::Min(200, $remainingMs))
            if (-not $exited -and -not $IgnoreAbort -and ((Test-PkAbortSignal) -or (Test-PkCancelRequested))) { $stopWhy = "was stopped because the run is being aborted"; break }
        }
        if (-not $exited) {
            $stopped = 'Killed'
            try { $stopped = Stop-PkProgramTree -Process $job['Proc'] } catch { }   # best effort - the throw below still reports why
            if ($stopped -eq 'Refused' -or $stopped -eq 'KilledNoTree') { Write-PkKillTreeWarning -ProcessId $job['Proc'].Id -Why $(if ($remainingMs -le 0) { 'its time limit' } else { 'an abort' }) -NoTree:($stopped -eq 'KilledNoTree') }
            # Let the reads finish (the kill closes their pipes) before the
            # process is disposed. Bounded.
            try { $null = [System.Threading.Tasks.Task]::WaitAll(@($job['StdoutTask'], $job['StderrTask']), 500) } catch { }   # a read error doesn't matter: the throw below reports the kill
            if ($stopped -eq 'NotKilled' -or $stopped -eq 'Unknown') { throw ("'" + $FilePath + "' " + $stopWhy + ", and couldn't be killed: process " + $job['Proc'].Id + " may still be running") }
            throw ("'" + $FilePath + "' " + $stopWhy + " - killed")
        }
        return Complete-PkProcess -Job $job -StreamTimeoutMs $StreamTimeoutMs
    } finally {
        # Before the Process is disposed: kill the program if it's still running
        # (only when PowerShell is stopping the script, which skips catch
        # blocks), end -KillTreeOnExit's leftovers, and release the tree job's
        # handle.
        $stopJobs = [System.Collections.Generic.List[hashtable]]::new(); $stopJobs.Add($job)
        Stop-PkJobProcess -Jobs $stopJobs -Why 'a stopped script'
        $job['Proc'].Dispose()
    }
}

# ==============================================================================
#  Process dispatch - run many external processes, a bounded number at a time
# ==============================================================================

function Invoke-PkProcessDispatch {
    # .SYNOPSIS
    # Runs external programs grouped by unit of work (a folder, a batch), a limited
    # number at a time, with a callback when each group is done.
    # .DESCRIPTION
    # Groups are pulled one at a time from -GroupProvider; -JobBuilder turns each
    # into job hashtables; jobs run up to -MaxConcurrent at once across all groups;
    # -GroupCompleteCallback fires when a group's last job finishes. Apart from the
    # return values described below, anything your callbacks output is discarded.
    # Leave a callback early with return: continue and break end it too, but warn.
    #
    # The dispatcher keeps its own state on each job hashtable. Don't use these keys
    # for anything else: GroupKey, SlotReleased, Proc, StdoutTask, StderrTask,
    # Stopwatch, TimeLimit, TimedOut, KillTree, StartFailureReported, OutputWait,
    # OutputWaitOver, OutputWaitMs. It also sets Group to the job's group, unless
    # the job already has a Group of its own. The default starter reads FilePath,
    # Arguments (a string as written, or a list quoted one argument per element),
    # WorkingDirectory, OutputEncoding, MaxOutputChars and InheritStdin from the
    # job. A job's TimeoutSeconds key overrides -TimeoutSeconds, and its
    # MaxOutputChars, InheritStdin and KillTreeOnExit keys the parameters of the
    # same names.
    # .PARAMETER GroupProvider
    # { } returning the next group, or $null when there are no more, and
    # outputting nothing else. Return a list as one group with a comma:
    # return ,@('a', 'b'). Several values output in one call are taken
    # together as one group, with a warning. Output ending in $null is taken
    # as the end, with a warning, so a list group can't end in $null.
    # .PARAMETER JobBuilder
    # { param($group) } returning the group's job hashtable(s), or @() for none.
    # .PARAMETER JobStarter
    # { param($job) } that starts the job and returns it with .Proc set. Default:
    # Start-PkProcess on the job's FilePath and Arguments.
    # .PARAMETER JobPollCompleted
    # { param($job) } returning $true once the job is finished. Only its last
    # output value counts. Default: once the program has exited and its output
    # has been read, or -StreamTimeoutMs after the exit if a program it started
    # holds the output open (the job keeps its slot meanwhile), so
    # Complete-PkProcess in -JobFinalize doesn't wait and the other jobs carry on.
    # .PARAMETER JobFinalize
    # { param($job, $pendingQueue) } called once per finished job; collect its
    # result with Complete-PkProcess. Enqueue new job hashtables onto $pendingQueue
    # to retry or add follow-up work in the same group.
    # .PARAMETER JobAbortCleanup
    # { param($job) } for a job an abort killed or kept from starting, to remove its
    # partial output.
    # .PARAMETER GroupCompleteCallback
    # { param($group) } when a group's last job finishes. Also called for a group an
    # abort cut short, so check Test-PkCancelRequested before anything irreversible.
    # .PARAMETER MaxConcurrent
    # How many programs run at once: an int, or a SemaphoreSlim shared by several
    # dispatchers that must stay under one combined limit.
    # .PARAMETER PollCallback
    # { param($runningJobs) } run on every loop pass, with the jobs currently running.
    # .PARAMETER CancelToken
    # Stops the dispatcher when canceled. An abort stops it either way, without
    # canceling this token.
    # .PARAMETER AbortTimeoutSeconds
    # How long an abort waits for running jobs before force-stopping them
    # (default 60). A force-stopped program is killed along with anything it
    # started.
    # .PARAMETER MaxQueueAhead
    # How many groups to pull ahead of the ones running (default 3).
    # .PARAMETER GroupReleaseCheck
    # { param($group) } returning $true to release a zero-job group's queue-ahead
    # slot; until then it holds the slot. Runs on every loop pass, so keep it cheap.
    # Only its last output value counts.
    # .PARAMETER TimeoutSeconds
    # Kill a job's program, and anything it started, still running after this long
    # (default 0, no limit). A job's own TimeoutSeconds key overrides it, and 0 there
    # opts the job out. The killed job still goes through -JobFinalize, with
    # $job['TimedOut'] = $true. A job whose .Proc isn't a process isn't timed.
    # .PARAMETER StreamTimeoutMs
    # How long the default -JobPollCompleted waits for a job's output after its
    # program exits, in milliseconds (default 15000); 0 or more, and 0 doesn't
    # wait. Complete-PkProcess in -JobFinalize uses it too, unless given its own.
    # .PARAMETER MaxOutputChars
    # For the default starter: keep at most this many characters of each job's
    # output streams, as for Start-PkProcess (default 0, no cap). A job's own
    # MaxOutputChars key overrides it, and 0 there opts the job out.
    # .PARAMETER InheritStdin
    # For the default starter: give each job's program PowerShell's own stdin,
    # as for Start-PkProcess. Without it, its input is empty. A job's own
    # InheritStdin key overrides it either way.
    # .PARAMETER KillTreeOnExit
    # When a job's program exits, kill whatever it started that's still running,
    # so nothing it left behind holds its output open. Only for a program Windows
    # gave a Job Object of its own, the normal case; for one without, it warns
    # once per session. A job's own KillTreeOnExit key overrides it either
    # way. The default -JobPollCompleted does it; with
    # your own, Complete-PkProcess does, so it needs -JobFinalize to call that.
    # .OUTPUTS
    # An object with GroupResults, Aborted, ForceKilledCount and
    # JobStarterFailedCount. Each group result has GroupInfo (the group), Completed
    # and Aborted. JobStarterFailedCount is how many job starts failed, retries
    # included; a job that couldn't start skips JobFinalize and JobAbortCleanup,
    # and its group still completes without it.
    param(
        [Parameter(Mandatory)]
        [scriptblock]$GroupProvider,
        [Parameter(Mandatory)]
        [scriptblock]$JobBuilder,
        [scriptblock]$JobStarter = $null,
        [scriptblock]$JobPollCompleted = $null,
        [Parameter(Mandatory)]
        [scriptblock]$JobFinalize,
        [scriptblock]$JobAbortCleanup = $null,
        [scriptblock]$GroupCompleteCallback = $null,
        [Parameter(Mandatory)]
        $MaxConcurrent,
        [scriptblock]$PollCallback = $null,
        [System.Threading.CancellationToken]$CancelToken,
        [int]$AbortTimeoutSeconds = 60,
        [int]$MaxQueueAhead = 3,
        [scriptblock]$GroupReleaseCheck = $null,
        [double]$TimeoutSeconds = 0,
        # The same 15000 default as Complete-PkProcess,
        # Invoke-PkProcessWithTimeout and Invoke-PkProcessBatch: keep the four
        # in step.
        [int]$StreamTimeoutMs = 15000,
        [int]$MaxOutputChars = 0,
        [switch]$InheritStdin,
        [switch]$KillTreeOnExit
    )
    # Variables are pk-prefixed, parameters included: in a worker the kit is
    # plain copied functions, not a module, so a callback without
    # .GetNewClosure() can read this function's variables by name. The same in
    # Add-PkDispatchGroupJob, Invoke-PkProcessDispatchCore and
    # Invoke-PkProcessBatch.
    $pkGroupProvider = $GroupProvider
    $pkJobBuilder = $JobBuilder
    $pkJobStarter = $JobStarter
    $pkJobPollCompleted = $JobPollCompleted
    $pkJobFinalize = $JobFinalize
    $pkJobAbortCleanup = $JobAbortCleanup
    $pkGroupCompleteCallback = $GroupCompleteCallback
    $pkMaxConcurrent = $MaxConcurrent
    $pkPollCallback = $PollCallback
    $pkCancelToken = $CancelToken
    $pkAbortTimeoutSeconds = $AbortTimeoutSeconds
    $pkMaxQueueAhead = $MaxQueueAhead
    $pkGroupReleaseCheck = $GroupReleaseCheck
    $pkTimeoutSeconds = $TimeoutSeconds
    $pkStreamTimeoutMs = $StreamTimeoutMs
    $pkMaxOutputChars = $MaxOutputChars
    $pkInheritStdin = $InheritStdin.IsPresent
    $pkKillTreeOnExit = $KillTreeOnExit.IsPresent
    Remove-Variable -Name GroupProvider, JobBuilder, JobStarter, JobPollCompleted, JobFinalize, JobAbortCleanup, GroupCompleteCallback, MaxConcurrent, PollCallback, CancelToken, AbortTimeoutSeconds, MaxQueueAhead, GroupReleaseCheck, TimeoutSeconds, StreamTimeoutMs, MaxOutputChars, InheritStdin, KillTreeOnExit -Scope Local

    # See Start-PkProcess. For these checks only: in a worker, callbacks see
    # this function's variables.
    $pkPreference = $ErrorActionPreference
    if ($ErrorActionPreference -in @('SilentlyContinue', 'Ignore') -and -not $PSBoundParameters.ContainsKey('ErrorAction')) { $ErrorActionPreference = 'Continue' }
    # 0 or less would never start a job (or pull a group) and spin forever.
    if ($pkMaxConcurrent -isnot [System.Threading.SemaphoreSlim]) {
        $pkMaxConcurrentInt = 0
        if (-not [int]::TryParse([string]$pkMaxConcurrent, [ref]$pkMaxConcurrentInt) -or $pkMaxConcurrentInt -lt 1) {
            throw ("Invoke-PkProcessDispatch: -MaxConcurrent must be a whole number of at least 1, or a SemaphoreSlim (got '" + $pkMaxConcurrent + "').")
        }
        $pkMaxConcurrent = $pkMaxConcurrentInt
    }
    if ($pkMaxQueueAhead -lt 1) { throw "Invoke-PkProcessDispatch: -MaxQueueAhead must be at least 1." }
    # The same checks as Invoke-PkProcessBatch's (keep the two in step), and
    # -MaxOutputChars as Start-PkProcess's. NaN and +Infinity pass `-lt 0` and
    # would mean no limit.
    if ([double]::IsNaN($pkTimeoutSeconds) -or [double]::IsInfinity($pkTimeoutSeconds) -or $pkTimeoutSeconds -lt 0) {
        throw ("Invoke-PkProcessDispatch: -TimeoutSeconds must be a number of seconds, 0 (no limit) or more (got " + $pkTimeoutSeconds + ").")
    }
    if ($pkAbortTimeoutSeconds -lt 0) {
        throw ("Invoke-PkProcessDispatch: -AbortTimeoutSeconds must be 0 or more (got " + $pkAbortTimeoutSeconds + "). It's how long an abort waits for running jobs before force-stopping them; 0 doesn't wait.")
    }
    if ($pkStreamTimeoutMs -lt 0) {
        throw ("Invoke-PkProcessDispatch: -StreamTimeoutMs must be 0 or more (got " + $pkStreamTimeoutMs + "). It's how long to wait for a job's output after its program exits, in milliseconds; 0 doesn't wait.")
    }
    if ($pkMaxOutputChars -lt 0) {
        throw ("Invoke-PkProcessDispatch: -MaxOutputChars must be 0 (no cap) or more (got " + $pkMaxOutputChars + "). It's how many characters of each job's output streams to keep.")
    }
    $ErrorActionPreference = $pkPreference

    if ($null -eq $pkJobStarter) {
        $pkCallerState = $PSCmdlet.SessionState
        $pkJobStarter = {
            param($pkJob)
            $pkStarted = Start-PkProcessCore -CallerState $pkCallerState -FilePath (ConvertTo-PkPathText $pkJob['FilePath']) -Arguments $pkJob['Arguments'] -WorkingDirectory ([string](ConvertTo-PkPathText $pkJob['WorkingDirectory'])) -OutputEncoding $pkJob['OutputEncoding'] -MaxOutputChars (Get-PkJobOutputLimit -Job $pkJob -DefaultMaxOutputChars $pkMaxOutputChars) -InheritStdin:(Get-PkJobSwitch -Job $pkJob -Key 'InheritStdin' -Default $pkInheritStdin)
            # Start-PkProcessCore's four keys; Invoke-PkProcessBatch's starter
            # copies them too: a new key goes in all three places.
            $pkJob['Proc'] = $pkStarted.Proc; $pkJob['StdoutTask'] = $pkStarted.StdoutTask; $pkJob['StderrTask'] = $pkStarted.StderrTask
            $pkJob['Stopwatch'] = $pkStarted.Stopwatch
            return $pkJob
        }
    }
    # The default poll reads $pkJob['Proc'], so a started job must have one.
    $pkRequireProc = ($null -eq $pkJobPollCompleted)
    if ($null -eq $pkJobPollCompleted) {
        # The closure below can't see the module's private functions.
        $pkStopExitedJobTree = ${function:Stop-PkExitedJobTree}
        # Done once the program has exited and its output is read, so
        # Complete-PkProcess in -JobFinalize doesn't stall the loop. If
        # something the program left running holds the output open, the job
        # keeps its slot up to -StreamTimeoutMs (timed by its OutputWait and
        # OutputWaitMs keys).
        $pkJobPollCompleted = {
            param($pkJob)
            if (-not $pkJob['Proc'].HasExited) { return $false }
            if ($pkJob['KillTree']) { & $pkStopExitedJobTree -Job $pkJob }
            $pkOut = $pkJob['StdoutTask']; $pkErr = $pkJob['StderrTask']
            if (($pkOut -isnot [System.Threading.Tasks.Task] -or $pkOut.IsCompleted) -and ($pkErr -isnot [System.Threading.Tasks.Task] -or $pkErr.IsCompleted)) { return $true }
            if ($pkJob['OutputWaitOver']) { return $true }
            if ($pkJob['OutputWait'] -isnot [System.Diagnostics.Stopwatch]) { $pkJob['OutputWaitMs'] = $pkStreamTimeoutMs; $pkJob['OutputWait'] = [System.Diagnostics.Stopwatch]::StartNew() }
            return ($pkJob['OutputWait'].ElapsedMilliseconds -ge $pkJob['OutputWaitMs'])
        }.GetNewClosure()
    }
    if ($null -eq $pkJobAbortCleanup)       { $pkJobAbortCleanup       = { } }
    if ($null -eq $pkGroupCompleteCallback) { $pkGroupCompleteCallback = { } }

    # Token: the caller's; else (in a worker) the run's own; else a fresh one
    # registered so an abort cancels it.
    $pkOwnCts = $null
    if (-not $PSBoundParameters.ContainsKey('CancelToken')) {
        if ($null -ne $global:PkCancelToken) {
            $pkCancelToken = $global:PkCancelToken
        } else {
            $pkOwnCts = [System.Threading.CancellationTokenSource]::new()
            Register-PkCancellationSource -Cts $pkOwnCts
            $pkCancelToken = $pkOwnCts.Token
        }
    } else {
        # Nothing cancels the caller's token on Ctrl+C: run on a linked source
        # an abort does cancel (and, in a worker, the run's token).
        $pkLinkTokens = [System.Collections.Generic.List[System.Threading.CancellationToken]]::new()
        $pkLinkTokens.Add($pkCancelToken)
        if ($null -ne $global:PkCancelToken) { $pkLinkTokens.Add($global:PkCancelToken) }
        $pkOwnCts = [System.Threading.CancellationTokenSource]::CreateLinkedTokenSource($pkLinkTokens.ToArray())
        Register-PkCancellationSource -Cts $pkOwnCts
        $pkCancelToken = $pkOwnCts.Token
    }

    try {
        return Invoke-PkProcessDispatchCore -GroupProvider $pkGroupProvider -JobBuilder $pkJobBuilder -JobStarter $pkJobStarter `
            -JobPollCompleted $pkJobPollCompleted -JobFinalize $pkJobFinalize -JobAbortCleanup $pkJobAbortCleanup `
            -GroupCompleteCallback $pkGroupCompleteCallback -MaxConcurrent $pkMaxConcurrent -PollCallback $pkPollCallback `
            -CancelToken $pkCancelToken -AbortTimeoutSeconds $pkAbortTimeoutSeconds -MaxQueueAhead $pkMaxQueueAhead `
            -GroupReleaseCheck $pkGroupReleaseCheck -RequireProc $pkRequireProc -TimeoutSeconds $pkTimeoutSeconds `
            -KillTreeOnExit $pkKillTreeOnExit
    } finally {
        if ($null -ne $pkOwnCts) {
            Unregister-PkCancellationSource -Cts $pkOwnCts
            $pkOwnCts.Dispose()
        }
    }
}

function Add-PkDispatchGroupJob {
    # Builds one group's jobs, tags and queues them; returns how many. A
    # function of its own so the job list goes with the call instead of keeping
    # finished jobs' output alive in the loop's frame.
    param(
        [Parameter(Mandatory)][scriptblock]$JobBuilder,
        $GroupInfo,
        [Parameter(Mandatory)][object]$GroupKey,
        [Parameter(Mandatory)][System.Collections.Generic.Queue[hashtable]]$Pending,
        [hashtable]$CallbackContext
    )
    # Variables are pk-prefixed, parameters included: in a worker the kit is
    # plain copied functions, not a module, so a callback without
    # .GetNewClosure() can read this function's variables by name. The same in
    # Invoke-PkProcessDispatch, Invoke-PkProcessDispatchCore and
    # Invoke-PkProcessBatch.
    $pkJobBuilder = $JobBuilder
    $pkGroupInfo = $GroupInfo
    $pkGroupKey = $GroupKey
    $pkPending = $Pending
    $pkCallbackContext = $CallbackContext
    Remove-Variable -Name JobBuilder, GroupInfo, GroupKey, Pending, CallbackContext -Scope Local
    $pkRawJobs = Invoke-PkCallback -PkCallback $pkJobBuilder -PkArgs @(,$pkGroupInfo) -PkName '-JobBuilder' -PkContext $pkCallbackContext
    # Assigned in each branch, not as `$x = if ... else ...`: captured that way,
    # a single hashtable is enumerated into its key/value pairs.
    if ($null -eq $pkRawJobs) { $pkRawJobList = @() } else { $pkRawJobList = @($pkRawJobs) }
    # Keep only real job hashtables: a builder that lets a stray
    # value escape (a HashSet.Add's True, say) must not crash the run.
    $pkJobs = [System.Collections.Generic.List[hashtable]]::new()
    foreach ($pkRawJob in $pkRawJobList) { if ($pkRawJob -is [hashtable]) { $pkJobs.Add($pkRawJob) } }
    if ($pkJobs.Count -ne $pkRawJobList.Count) {
        Write-PkMessage ("ProcessDispatch: -JobBuilder returned " + ($pkRawJobList.Count - $pkJobs.Count) + " value(s) that are not job hashtables - ignored. Each job must be a hashtable.") -Level Warn
    }
    foreach ($pkJ in $pkJobs) {
        $pkJ['GroupKey'] = $pkGroupKey
        if (-not $pkJ.ContainsKey('Group')) { $pkJ['Group'] = $pkGroupInfo }   # leave a job's own 'Group' field alone
        $pkPending.Enqueue($pkJ)
    }
    return $pkJobs.Count
}

function Invoke-PkProcessDispatchCore {
    # The dispatch loop itself. Call Invoke-PkProcessDispatch, not this.
    param(
        [scriptblock]$GroupProvider,
        [scriptblock]$JobBuilder,
        [scriptblock]$JobStarter,
        [scriptblock]$JobPollCompleted,
        [scriptblock]$JobFinalize,
        [scriptblock]$JobAbortCleanup,
        [scriptblock]$GroupCompleteCallback,
        $MaxConcurrent,
        [scriptblock]$PollCallback,
        [System.Threading.CancellationToken]$CancelToken,
        [int]$AbortTimeoutSeconds,
        [int]$MaxQueueAhead,
        [scriptblock]$GroupReleaseCheck,
        [bool]$RequireProc = $false,
        [double]$TimeoutSeconds = 0,
        [bool]$KillTreeOnExit = $false
    )
    # Variables are pk-prefixed, parameters included: in a worker the kit is
    # plain copied functions, not a module, so a callback without
    # .GetNewClosure() can read this function's variables by name. The same in
    # Add-PkDispatchGroupJob, Invoke-PkProcessDispatch and
    # Invoke-PkProcessBatch.
    $pkGroupProvider = $GroupProvider
    $pkJobBuilder = $JobBuilder
    $pkJobStarter = $JobStarter
    $pkJobPollCompleted = $JobPollCompleted
    $pkJobFinalize = $JobFinalize
    $pkJobAbortCleanup = $JobAbortCleanup
    $pkGroupCompleteCallback = $GroupCompleteCallback
    $pkMaxConcurrent = $MaxConcurrent
    $pkPollCallback = $PollCallback
    $pkCancelToken = $CancelToken
    $pkAbortTimeoutSeconds = $AbortTimeoutSeconds
    $pkMaxQueueAhead = $MaxQueueAhead
    $pkGroupReleaseCheck = $GroupReleaseCheck
    $pkRequireProc = $RequireProc
    $pkTimeoutSeconds = $TimeoutSeconds
    $pkKillTreeOnExit = $KillTreeOnExit
    Remove-Variable -Name GroupProvider, JobBuilder, JobStarter, JobPollCompleted, JobFinalize, JobAbortCleanup, GroupCompleteCallback, MaxConcurrent, PollCallback, CancelToken, AbortTimeoutSeconds, MaxQueueAhead, GroupReleaseCheck, RequireProc, TimeoutSeconds, KillTreeOnExit -Scope Local

    $pkIsSharedBudget = ($pkMaxConcurrent -is [System.Threading.SemaphoreSlim])

    $pkGroupStates      = [System.Collections.Generic.Dictionary[object,hashtable]]::new()
    $pkGroupResults     = [System.Collections.Generic.List[object]]::new()
    $pkActiveGroupCount = 0
    $pkProviderExhausted = $false
    $pkHeldGroups       = [System.Collections.Generic.List[object]]::new()

    $pkPending = [System.Collections.Generic.Queue[hashtable]]::new()
    $pkRunning = [System.Collections.Generic.List[hashtable]]::new()

    $pkDispatchResult = [ordered]@{
        GroupResults          = $pkGroupResults
        Aborted               = $false
        ForceKilledCount      = 0
        JobStarterFailedCount = 0
    }

    # The job -JobStarter is working on: not in $pkRunning yet, but it may
    # already have a program and a shared slot.
    $pkStarting = $null
    # The job -JobFinalize is on: if it throws, the teardown gives back the slot
    # but skips -JobAbortCleanup, which is for jobs it kills.
    $pkFinalizing = $null
    # Invoke-PkCallback's -PkContext: callbacks that used continue/break are
    # warned about once each, under this prefix.
    $pkCallbackContext = @{ Prefix = 'ProcessDispatch: '; Warned = @{} }
    # -GroupProvider outputting several values in one call is warned about
    # once per run.
    $pkProviderWarned = $false
    # The teardown is in a finally, since a stop (Ctrl+C outside Invoke-PkRun, a
    # force-stopped worker) skips catch blocks; this flag says the loop ended
    # normally, so the finally has nothing to tear down.
    $pkLoopDone = $false
    try {
    while ((-not $pkCancelToken.IsCancellationRequested) -and `
           (-not $pkProviderExhausted -or $pkActiveGroupCount -gt 0 -or $pkPending.Count -gt 0 -or $pkRunning.Count -gt 0)) {

        # The abort flag, before asking for more: an abort raises it, and
        # Test-PkAbortSignal cancels the token. A field read is cheaper than the
        # call.
        if ([PkConsoleCtrl]::AbortRequested) { $null = Test-PkAbortSignal }

        for ($pkH = $pkHeldGroups.Count - 1; $pkH -ge 0; $pkH--) {
            $pkReleased = Invoke-PkCallback -PkCallback $pkGroupReleaseCheck -PkArgs @(,$pkHeldGroups[$pkH]) -PkName '-GroupReleaseCheck' -PkContext $pkCallbackContext
            # Only the check's last value counts, as with -JobPollCompleted: a
            # value it leaks first (an ArrayList.Add index) would release the group.
            if ($pkReleased -is [object[]]) { $pkReleased = $pkReleased[-1] }
            if ([bool]$pkReleased) {
                $pkHeldGroups.RemoveAt($pkH)
                $pkActiveGroupCount--
            }
        }

        # The flag per group too, so an abort from a group callback asks for no
        # more groups this pass.
        while ((-not $pkProviderExhausted) -and $pkActiveGroupCount -lt $pkMaxQueueAhead -and (-not $pkCancelToken.IsCancellationRequested) -and (-not [PkConsoleCtrl]::AbortRequested)) {
            # Invoke-PkCallback inlined, to count the values the provider
            # outputs: @() collects each one as output, and `return ,@('a',
            # 'b')` counts as one value.
            $pkCbDone = $false
            $pkProvided = @(do { & $pkGroupProvider; $pkCbDone = $true } while ($false))
            if (-not $pkCbDone) { Write-PkCallbackLoopWarning -PkName '-GroupProvider' -PkContext $pkCallbackContext }
            # One value is the group itself; several become one array, the
            # group, with a warning once per run.
            $pkGroupInfo = $null
            if ($pkProvided.Count -eq 1) { $pkGroupInfo = $pkProvided[0] }
            elseif ($pkProvided.Count -gt 1) {
                $pkGroupInfo = $pkProvided
                # Output ending in $null has its own warning, below.
                if (-not $pkProviderWarned -and $null -ne $pkProvided[-1]) {
                    $pkProviderWarned = $true
                    Write-PkMessage ("ProcessDispatch: -GroupProvider output " + $pkProvided.Count + " values in one call, taken together as one group. Output one value per call: `$null = ... discards a value you don't want (an ArrayList.Add index), and return ,`$list returns a list as one group. Shown once per run.") -Level Warn
                }
            }
            # Output ending in $null is the end: a leaked value before `return
            # $null` arrives as @(<index>, $null), and asking again would never
            # stop. So a list group can't end in $null.
            if ($pkGroupInfo -is [object[]] -and $pkGroupInfo.Count -gt 0 -and $null -eq $pkGroupInfo[-1]) {
                Write-PkMessage ("ProcessDispatch: -GroupProvider output " + ($pkGroupInfo.Count - 1) + " other value(s) along with `$null, taken as no more groups. Output only the group, or `$null alone to end (`$null = ... discards a value you don't want).") -Level Warn
                $pkGroupInfo = $null
            }
            if ($null -eq $pkGroupInfo) { $pkProviderExhausted = $true; break }
            # A fresh key per group, not the group value: two groups that
            # compare equal (the same folder name) mustn't share a job count.
            $pkGroupKey = [object]::new()
            $pkJobCount = Add-PkDispatchGroupJob -JobBuilder $pkJobBuilder -GroupInfo $pkGroupInfo -GroupKey $pkGroupKey -Pending $pkPending -CallbackContext $pkCallbackContext
            $pkState = @{ GroupInfo = $pkGroupInfo; Outstanding = $pkJobCount; Completed = $false }
            $pkGroupStates[$pkGroupKey] = $pkState
            $pkActiveGroupCount++
            if ($pkState.Outstanding -le 0) {
                $null = Invoke-PkCallback -PkCallback $pkGroupCompleteCallback -PkArgs @(,$pkGroupInfo) -PkName '-GroupCompleteCallback' -PkContext $pkCallbackContext
                $pkState.Completed = $true
                if ($null -ne $pkGroupReleaseCheck) { $pkHeldGroups.Add($pkGroupInfo) } else { $pkActiveGroupCount-- }
                $pkGroupResults.Add([pscustomobject][ordered]@{ GroupInfo = $pkGroupInfo; Completed = $true; Aborted = $false })
            }
        }

        # Main thread: this is what notices an abort and cancels the token.
        # Worker: just reads the flag; the main thread cancels the token.
        $null = Test-PkAbortSignal
        # This and the per-job callbacks below inline Invoke-PkCallback.
        if ($pkPollCallback) {
            $pkCbDone = $false
            $null = do { & $pkPollCallback @($pkRunning); $pkCbDone = $true } while ($false)
            if (-not $pkCbDone) { Write-PkCallbackLoopWarning -PkName '-PollCallback' -PkContext $pkCallbackContext }
            # And again, so an abort it raised starts nothing on this pass.
            if ([PkConsoleCtrl]::AbortRequested) { $null = Test-PkAbortSignal }
        }

        # The flag per job too, so a Ctrl+C or a -JobStarter's abort starts no
        # more this pass; before the shared budget's Wait(0), which takes a
        # slot.
        while ($pkPending.Count -gt 0 -and (-not $pkCancelToken.IsCancellationRequested) -and (-not [PkConsoleCtrl]::AbortRequested) -and `
               $(if ($pkIsSharedBudget) { $pkMaxConcurrent.Wait(0) } else { $pkRunning.Count -lt $pkMaxConcurrent })) {
            $pkJob = $pkPending.Dequeue()
            try {
                # The running job is always the caller's own object; a hashtable
                # the starter outputs has its fields folded in. A re-queued job
                # still has its disposed process: cleared first. SlotReleased is
                # $true on one, and $false on a clone made in -JobFinalize; only
                # a job that never started has none.
                if ($null -ne $pkJob['SlotReleased']) {
                    $pkJob['Proc'] = $null; $pkJob['StdoutTask'] = $null; $pkJob['StderrTask'] = $null; $pkJob['Stopwatch'] = $null
                    $pkJob['OutputWait'] = $null; $pkJob['OutputWaitOver'] = $null; $pkJob['OutputWaitMs'] = $null
                }
                $pkJob['SlotReleased'] = $false
                $pkStarting = $pkJob
                # The job's own TimeoutSeconds and KillTreeOnExit keys are
                # checked before the start, so a bad one never leaves a program
                # running.
                $pkStartFailureText = "ProcessDispatch: a job couldn't start: "
                $pkJob['TimeLimit'] = Get-PkJobTimeLimit -Job $pkJob -DefaultTimeoutSeconds $pkTimeoutSeconds
                # The null test saves the call, which runs per job.
                $pkJob['KillTree'] = $pkKillTreeOnExit
                if ($null -ne $pkJob['KillTreeOnExit']) { $pkJob['KillTree'] = Get-PkJobSwitch -Job $pkJob -Key 'KillTreeOnExit' }
                $pkStartFailureText = "ProcessDispatch: JobStarter failed to start a job: "
                $pkCbDone = $false
                $pkStartedRaw = do { & $pkJobStarter $pkJob; $pkCbDone = $true } while ($false)
                if (-not $pkCbDone) { Write-PkCallbackLoopWarning -PkName '-JobStarter' -PkContext $pkCallbackContext }
                foreach ($pkItem in @($pkStartedRaw)) {
                    if ($pkItem -isnot [hashtable] -or [object]::ReferenceEquals($pkItem, $pkJob)) { continue }
                    foreach ($pkItemKey in @($pkItem.get_Keys())) {   # not .Keys: that's the entry, if it has one by that name
                        if ($null -eq $pkJob[$pkItemKey]) { $pkJob[$pkItemKey] = $pkItem[$pkItemKey] }
                    }
                }
                if ($pkRequireProc -and $null -eq $pkJob['Proc']) {
                    throw "JobStarter did not set the job's .Proc (set .Proc on the job and return it, or supply -JobPollCompleted)."
                }
                $pkJob['TimedOut'] = $false
                if ($pkJob['TimeLimit'] -gt 0 -and $null -eq $pkJob['Stopwatch']) { $pkJob['Stopwatch'] = [System.Diagnostics.Stopwatch]::StartNew() }
                $pkRunning.Add($pkJob)
                $pkStarting = $null
            } catch {
                # Release before reporting, since this job isn't in $pkRunning;
                # its program, if started, is killed first. $pkStarting is
                # cleared first, so the teardown can't release the slot again.
                $pkTreeNote = ''
                if ($pkJob['Proc'] -is [System.Diagnostics.Process]) { $pkTreeNote = Stop-PkFailedStartTree -Process $pkJob['Proc'] }
                $pkStarting = $null
                if ($pkIsSharedBudget) { $null = $pkMaxConcurrent.Release() }
                # Invoke-PkProcessBatch sets StartFailureReported on its jobs
                # and reports their start failures itself.
                if (-not $pkJob['StartFailureReported']) {
                    $pkFailure = $pkStartFailureText + $_
                    if ($pkTreeNote) { $pkFailure = $pkFailure.TrimEnd().TrimEnd('.') + '. ' + $pkTreeNote }
                    Write-PkMessage $pkFailure -Level Error
                }
                $pkDispatchResult.JobStarterFailedCount++
                $pkKey = $pkJob['GroupKey']
                if ($pkGroupStates.ContainsKey($pkKey)) {
                    $pkState = $pkGroupStates[$pkKey]
                    $pkState.Outstanding--
                    if ($pkState.Outstanding -le 0 -and -not $pkState.Completed) {
                        $null = Invoke-PkCallback -PkCallback $pkGroupCompleteCallback -PkArgs @(,$pkState.GroupInfo) -PkName '-GroupCompleteCallback' -PkContext $pkCallbackContext
                        $pkState.Completed = $true
                        $pkActiveGroupCount--
                        $pkGroupResults.Add([pscustomobject][ordered]@{ GroupInfo = $pkState.GroupInfo; Completed = $true; Aborted = $false })
                    }
                } else {
                    Write-PkMessage ("ProcessDispatch: invariant violation - job's GroupKey is not registered (JobStarter failure path). This should be unreachable; the dispatch loop may now hang.") -Level Error
                }
            }
        }

        # ---- BLOCK: main dispatch loop's poll pass ----
        # The same as the graceful-wait loop and the final pass below: keep all
        # three in sync.
        $pkStillRunning = [System.Collections.Generic.List[hashtable]]::new()
        foreach ($pkJob in $pkRunning) {
            if ($pkJob['TimeLimit'] -gt 0) { Stop-PkTimedOutJob -Job $pkJob }
            $pkCbDone = $false
            $pkPolled = do { & $pkJobPollCompleted $pkJob; $pkCbDone = $true } while ($false)
            if (-not $pkCbDone) { Write-PkCallbackLoopWarning -PkName '-JobPollCompleted' -PkContext $pkCallbackContext }
            # Only the poll's last value counts: a value it leaks first (an
            # ArrayList.Add index, say) would make a running job look done.
            if ($pkPolled -is [object[]]) { $pkPolled = $pkPolled[-1] }
            if ($pkPolled) {
                $pkPendingBefore = $pkPending.Count
                $pkCbDone = $false
                $pkFinalizing = $pkJob
                $null = do { & $pkJobFinalize $pkJob $pkPending; $pkCbDone = $true } while ($false)
                $pkFinalizing = $null
                if (-not $pkCbDone) { Write-PkCallbackLoopWarning -PkName '-JobFinalize' -PkContext $pkCallbackContext }
                # Marked done first: a stop after the Release or Dispose would
                # otherwise release the slot again.
                $pkJob['SlotReleased'] = $true
                if ($pkIsSharedBudget) { $null = $pkMaxConcurrent.Release() }
                try { if ($pkJob['Proc']) { $pkJob['Proc'].Dispose() } } catch { }   # a failed Dispose can't affect the result already taken
                # What JobFinalize queued joins its group here; only when the
                # queue grew, since walking it is slow.
                if ($pkPending.Count -gt $pkPendingBefore) {
                    $pkQueuedIndex = 0
                    foreach ($pkQueued in $pkPending) {
                        if ($pkQueuedIndex -ge $pkPendingBefore) {
                            if ($null -eq $pkQueued['GroupKey']) { $pkQueued['GroupKey'] = $pkJob['GroupKey']; if (-not $pkQueued.ContainsKey('Group')) { $pkQueued['Group'] = $pkJob['Group'] } }
                            if ($pkGroupStates.ContainsKey($pkQueued['GroupKey'])) { $pkGroupStates[$pkQueued['GroupKey']].Outstanding++ }
                        }
                        $pkQueuedIndex++
                    }
                }
                if ($null -ne $pkJob['GroupKey']) {
                    $pkKey = $pkJob['GroupKey']
                    if ($pkGroupStates.ContainsKey($pkKey)) {
                        $pkState = $pkGroupStates[$pkKey]
                        $pkState.Outstanding--
                        if ($pkState.Outstanding -le 0 -and -not $pkState.Completed) {
                            $null = Invoke-PkCallback -PkCallback $pkGroupCompleteCallback -PkArgs @(,$pkState.GroupInfo) -PkName '-GroupCompleteCallback' -PkContext $pkCallbackContext
                            $pkState.Completed = $true
                            $pkActiveGroupCount--
                            $pkGroupResults.Add([pscustomobject][ordered]@{ GroupInfo = $pkState.GroupInfo; Completed = $true; Aborted = $false })
                        }
                    } else {
                        Write-PkMessage ("ProcessDispatch: invariant violation - job's GroupKey is not registered (main poll pass). This should be unreachable; the dispatch loop may now hang.") -Level Error
                    }
                }
            } else {
                $pkStillRunning.Add($pkJob)
            }
        }
        # A freed slot is refilled at once, except with a shared budget (a
        # SemaphoreSlim other dispatchers also use), where they look every 50 ms
        # and refilling at once would starve them. The 50 ms cap is how soon an
        # abort or another dispatcher's freed slot is noticed.
        $pkAnyFinished = ($pkStillRunning.Count -lt $pkRunning.Count)
        $pkRunning = $pkStillRunning

        if ($pkIsSharedBudget -or -not $pkAnyFinished) { Wait-PkRunningJob -Jobs $pkRunning -CancelToken $pkCancelToken -TimeoutMs 50 }
    }

    if ($pkCancelToken.IsCancellationRequested -and $pkRunning.Count -gt 0) {
        $pkAbortDeadline = [System.Diagnostics.Stopwatch]::StartNew()
        while ($pkRunning.Count -gt 0 -and -not [PkConsoleCtrl]::IsCloseEvent -and -not [PkConsoleCtrl]::SkipDrain -and $pkAbortDeadline.Elapsed.TotalSeconds -lt $pkAbortTimeoutSeconds) {
            # ---- BLOCK: graceful-wait loop ---- (keep in sync with the
            # main poll pass above and the final pass below)
            $pkStillWaiting = [System.Collections.Generic.List[hashtable]]::new()
            foreach ($pkJob in $pkRunning) {
                if ($pkJob['TimeLimit'] -gt 0) { Stop-PkTimedOutJob -Job $pkJob }
                $pkCbDone = $false
                $pkPolled = do { & $pkJobPollCompleted $pkJob; $pkCbDone = $true } while ($false)
                if (-not $pkCbDone) { Write-PkCallbackLoopWarning -PkName '-JobPollCompleted' -PkContext $pkCallbackContext }
                if ($pkPolled -is [object[]]) { $pkPolled = $pkPolled[-1] }   # only the last value counts: see the main poll pass
                if ($pkPolled) {
                    $pkPendingBefore = $pkPending.Count
                    $pkCbDone = $false
                    $pkFinalizing = $pkJob
                    $null = do { & $pkJobFinalize $pkJob $pkPending; $pkCbDone = $true } while ($false)
                    $pkFinalizing = $null
                    if (-not $pkCbDone) { Write-PkCallbackLoopWarning -PkName '-JobFinalize' -PkContext $pkCallbackContext }
                    $pkJob['SlotReleased'] = $true   # first: see the main poll pass
                    if ($pkIsSharedBudget) { $null = $pkMaxConcurrent.Release() }
                    try { if ($pkJob['Proc']) { $pkJob['Proc'].Dispose() } } catch { }   # a failed Dispose can't affect the result already taken
                    # What JobFinalize queued joins its group here; only when
                    # the queue grew, since walking it is slow.
                    if ($pkPending.Count -gt $pkPendingBefore) {
                        $pkQueuedIndex = 0
                        foreach ($pkQueued in $pkPending) {
                            if ($pkQueuedIndex -ge $pkPendingBefore) {
                                if ($null -eq $pkQueued['GroupKey']) { $pkQueued['GroupKey'] = $pkJob['GroupKey']; if (-not $pkQueued.ContainsKey('Group')) { $pkQueued['Group'] = $pkJob['Group'] } }
                                if ($pkGroupStates.ContainsKey($pkQueued['GroupKey'])) { $pkGroupStates[$pkQueued['GroupKey']].Outstanding++ }
                            }
                            $pkQueuedIndex++
                        }
                    }
                    if ($null -ne $pkJob['GroupKey']) {
                        $pkKey = $pkJob['GroupKey']
                        if ($pkGroupStates.ContainsKey($pkKey)) {
                            $pkState = $pkGroupStates[$pkKey]
                            $pkState.Outstanding--
                            if ($pkState.Outstanding -le 0 -and -not $pkState.Completed) {
                                $null = Invoke-PkCallback -PkCallback $pkGroupCompleteCallback -PkArgs @(,$pkState.GroupInfo) -PkName '-GroupCompleteCallback' -PkContext $pkCallbackContext
                                $pkState.Completed = $true
                                $pkActiveGroupCount--
                                $pkGroupResults.Add([pscustomobject][ordered]@{ GroupInfo = $pkState.GroupInfo; Completed = $true; Aborted = $false })
                            }
                        } else {
                            Write-PkMessage ("ProcessDispatch: invariant violation - job's GroupKey is not registered (graceful-wait loop). This should be unreachable.") -Level Error
                        }
                    }
                } else {
                    $pkStillWaiting.Add($pkJob)
                }
            }
            $pkRunning = $pkStillWaiting
            if ($pkRunning.Count -gt 0) { [System.Threading.Thread]::Sleep(250) }
        }

        # A finished job mustn't count as force-stopped. The same steps as the
        # two blocks above, without the time-limit check.
        if ($pkRunning.Count -gt 0) {
            # The wait is over: a job only waiting for its output takes what has
            # arrived instead of being force-stopped.
            foreach ($pkJob in $pkRunning) { $pkJob['OutputWaitOver'] = $true }
            $pkStillWaiting = [System.Collections.Generic.List[hashtable]]::new()
            foreach ($pkJob in $pkRunning) {
                $pkCbDone = $false
                $pkPolled = do { & $pkJobPollCompleted $pkJob; $pkCbDone = $true } while ($false)
                if (-not $pkCbDone) { Write-PkCallbackLoopWarning -PkName '-JobPollCompleted' -PkContext $pkCallbackContext }
                if ($pkPolled -is [object[]]) { $pkPolled = $pkPolled[-1] }   # only the last value counts: see the main poll pass
                if ($pkPolled) {
                    $pkPendingBefore = $pkPending.Count
                    $pkCbDone = $false
                    $pkFinalizing = $pkJob
                    $null = do { & $pkJobFinalize $pkJob $pkPending; $pkCbDone = $true } while ($false)
                    $pkFinalizing = $null
                    if (-not $pkCbDone) { Write-PkCallbackLoopWarning -PkName '-JobFinalize' -PkContext $pkCallbackContext }
                    $pkJob['SlotReleased'] = $true   # first: see the main poll pass
                    if ($pkIsSharedBudget) { $null = $pkMaxConcurrent.Release() }
                    try { if ($pkJob['Proc']) { $pkJob['Proc'].Dispose() } } catch { }   # a failed Dispose can't affect the result already taken
                    # What JobFinalize queued joins its group here; only when
                    # the queue grew, since walking it is slow.
                    if ($pkPending.Count -gt $pkPendingBefore) {
                        $pkQueuedIndex = 0
                        foreach ($pkQueued in $pkPending) {
                            if ($pkQueuedIndex -ge $pkPendingBefore) {
                                if ($null -eq $pkQueued['GroupKey']) { $pkQueued['GroupKey'] = $pkJob['GroupKey']; if (-not $pkQueued.ContainsKey('Group')) { $pkQueued['Group'] = $pkJob['Group'] } }
                                if ($pkGroupStates.ContainsKey($pkQueued['GroupKey'])) { $pkGroupStates[$pkQueued['GroupKey']].Outstanding++ }
                            }
                            $pkQueuedIndex++
                        }
                    }
                    if ($null -ne $pkJob['GroupKey']) {
                        $pkKey = $pkJob['GroupKey']
                        if ($pkGroupStates.ContainsKey($pkKey)) {
                            $pkState = $pkGroupStates[$pkKey]
                            $pkState.Outstanding--
                            if ($pkState.Outstanding -le 0 -and -not $pkState.Completed) {
                                $null = Invoke-PkCallback -PkCallback $pkGroupCompleteCallback -PkArgs @(,$pkState.GroupInfo) -PkName '-GroupCompleteCallback' -PkContext $pkCallbackContext
                                $pkState.Completed = $true
                                $pkActiveGroupCount--
                                $pkGroupResults.Add([pscustomobject][ordered]@{ GroupInfo = $pkState.GroupInfo; Completed = $true; Aborted = $false })
                            }
                        } else {
                            Write-PkMessage ("ProcessDispatch: invariant violation - job's GroupKey is not registered (final pass). This should be unreachable.") -Level Error
                        }
                    }
                } else {
                    $pkStillWaiting.Add($pkJob)
                }
            }
            $pkRunning = $pkStillWaiting
        }

        # Same per-job steps as the teardown in the finally below; keep the two in step.
        if ($pkRunning.Count -gt 0) {
            $pkDispatchResult.ForceKilledCount = $pkRunning.Count
            Write-PkMessage ("ProcessDispatch: force-stopping " + $pkRunning.Count + " job(s)" + (Get-PkForceStopReason -TimeoutSeconds $pkAbortTimeoutSeconds) + ".") -Level Warn
            Stop-PkJobProcess -Jobs $pkRunning
            foreach ($pkJob in $pkRunning) {
                try { if ($pkJob['Proc']) { $null = $pkJob['Proc'].WaitForExit(5000) } } catch { }   # a custom starter's .Proc may not be a Process; the kill above already ran
                try { $null = Invoke-PkCallback -PkCallback $pkJobAbortCleanup -PkArgs @(,$pkJob) -PkName '-JobAbortCleanup' -PkContext $pkCallbackContext } catch { }   # one job's failed cleanup mustn't skip the others'
                $pkJob['SlotReleased'] = $true   # first: see the main poll pass
                if ($pkIsSharedBudget) { try { $null = $pkMaxConcurrent.Release() } catch { } }   # best effort: one failed release mustn't stop the other jobs' cleanup
                try { if ($pkJob['Proc']) { $pkJob['Proc'].Dispose() } } catch { }   # the job is over either way
            }
        }
    }
    $pkLoopDone = $true
    } finally {
        if (-not $pkLoopDone) {
            # Best-effort teardown after an error or a stop. Jobs with
            # SlotReleased are done already. The same per-job steps as the
            # force-stop above: keep the two in step.
            $pkTearDown = [System.Collections.Generic.List[hashtable]]::new()
            foreach ($pkJob in $pkRunning) { if (-not $pkJob['SlotReleased']) { $pkTearDown.Add($pkJob) } }
            if ($null -ne $pkStarting -and -not $pkTearDown.Contains($pkStarting)) { $pkTearDown.Add($pkStarting) }
            Stop-PkJobProcess -Jobs $pkTearDown
            foreach ($pkJob in $pkTearDown) {
                try { if ($pkJob['Proc']) { $null = $pkJob['Proc'].WaitForExit(5000) } } catch { }   # a custom starter's .Proc may not be a Process; the kill above already ran
                if (-not [object]::ReferenceEquals($pkJob, $pkFinalizing)) {
                    try { $null = Invoke-PkCallback -PkCallback $pkJobAbortCleanup -PkArgs @(,$pkJob) -PkName '-JobAbortCleanup' -PkContext $pkCallbackContext } catch { }   # one job's failed cleanup mustn't skip the others'
                }
                $pkJob['SlotReleased'] = $true   # first, as in the force-stop above
                if ($pkIsSharedBudget) { try { $null = $pkMaxConcurrent.Release() } catch { } }   # best effort: one failed release mustn't stop the other jobs' cleanup
                try { if ($pkJob['Proc']) { $pkJob['Proc'].Dispose() } } catch { }   # the job is over either way
            }
        }
    }

    # Jobs never started (cancellation only): clean them up and count them off,
    # or their group is never reported.
    if ($pkPending.Count -gt 0) {
        foreach ($pkJob in $pkPending) {
            try { $null = Invoke-PkCallback -PkCallback $pkJobAbortCleanup -PkArgs @(,$pkJob) -PkName '-JobAbortCleanup' -PkContext $pkCallbackContext } catch { }   # one job's failed cleanup mustn't skip the others'
            $pkKey = $pkJob['GroupKey']
            if ($pkGroupStates.ContainsKey($pkKey)) { $pkGroupStates[$pkKey].Outstanding-- }
        }
        $pkPending.Clear()
    }

    $pkDispatchResult.Aborted = $pkCancelToken.IsCancellationRequested
    foreach ($pkState in $pkGroupStates.Values) {
        if (-not $pkState.Completed) {
            # An aborted group still gets -GroupCompleteCallback, where the
            # caller can count the jobs that finished. A throw there is
            # swallowed, so the other groups still get theirs.
            try { $null = Invoke-PkCallback -PkCallback $pkGroupCompleteCallback -PkArgs @(,$pkState.GroupInfo) -PkName '-GroupCompleteCallback' -PkContext $pkCallbackContext } catch { }
            $pkState.Completed = $true
            $pkGroupResults.Add([pscustomobject][ordered]@{ GroupInfo = $pkState.GroupInfo; Completed = $false; Aborted = $true })
        }
    }

    return [pscustomobject]$pkDispatchResult
}

function New-PkBatchResult {
    # One batch result, the same shape however the command ended: ran
    # (-Completed), couldn't start (-StartError) or was stopped by an abort
    # (-Aborted, with -Process for its run time).
    param(
        [hashtable]$Command,
        $Completed = $null,
        [string]$StartError = $null,
        [switch]$Aborted,
        [bool]$TimedOut = $false,
        $Process = $null
    )
    $r = [ordered]@{ Command = $Command; ExitCode = $null; Stdout = $null; Stderr = $null; StreamTimedOut = $false; StreamError = $null
                     StartError = $null; Aborted = [bool]$Aborted; TimedOut = $TimedOut; Duration = $null
                     StdoutDroppedChars = [long]0; StderrDroppedChars = [long]0 }
    if ($null -ne $Completed) {
        $r.ExitCode = $Completed.ExitCode; $r.Stdout = $Completed.Stdout; $r.Stderr = $Completed.Stderr
        $r.StreamTimedOut = $Completed.StreamTimedOut; $r.StreamError = $Completed.StreamError; $r.Duration = $Completed.Duration
        $r.StdoutDroppedChars = $Completed.StdoutDroppedChars; $r.StderrDroppedChars = $Completed.StderrDroppedChars
    } elseif ($null -ne $Process) {
        $r.Duration = Get-PkProcessDuration -Process $Process
    }
    if ($StartError) { $r.StartError = $StartError }
    return [pscustomobject]$r
}

function Get-PkStartFailureCause {
    # Why a command couldn't start, for telling repeats apart: Windows' text for
    # the error code, since on 7 the exception's text varies by working
    # directory.
    param([Parameter(Mandatory)][System.Management.Automation.ErrorRecord]$StartError)
    $innermost = $StartError.Exception
    for ($e = $StartError.Exception; $null -ne $e; $e = $e.InnerException) {
        if ($e -is [System.ComponentModel.Win32Exception]) {
            return [System.ComponentModel.Win32Exception]::new($e.NativeErrorCode).Message.TrimEnd('.')
        }
        $innermost = $e
    }
    # The innermost message: an outer one can name the process.
    return $innermost.Message
}

function Invoke-PkProcessBatch {
    # .SYNOPSIS
    # Runs a list of external programs, a limited number at a time, and returns
    # each one's exit code and output.
    # .DESCRIPTION
    # Each command is a hashtable: @{ FilePath = ...; Arguments = ... } plus,
    # optionally, WorkingDirectory, OutputEncoding (overrides -OutputEncoding),
    # TimeoutSeconds, MaxOutputChars, InheritStdin and KillTreeOnExit (which
    # override the parameters of the same names) and any keys of your own, which
    # come back on the result's Command. Inside Invoke-PkRun, Ctrl+C
    # lets running programs finish (up to -AbortTimeoutSeconds) and starts no new
    # ones; a second Ctrl+C kills them right away. Every command is tried, and one
    # that can't start gets a StartError on its result. Repeats of the same failure
    # for the same program are reported once, with a count at the end.
    # .PARAMETER Commands
    # The command hashtables. $null or empty returns no results.
    # .PARAMETER MaxConcurrent
    # How many programs run at once (default 4).
    # .PARAMETER OnComplete
    # { param($command, $result) } run on the main thread as each program finishes.
    # Not called for one that couldn't start or was stopped by an abort.
    # .PARAMETER AbortTimeoutSeconds
    # How long an abort waits for running programs before killing them (default 60).
    # .PARAMETER TimeoutSeconds
    # Kill a program still running after this long (default 0, no limit). Its
    # result has TimedOut = $true.
    # .PARAMETER OutputEncoding
    # How to decode every program's output: a name like 'utf-8', a code page number
    # (65001 or '65001'), or a [System.Text.Encoding]. Default: the console's code page.
    # .PARAMETER StreamTimeoutMs
    # How long to wait for a program's output after it exits, in milliseconds
    # (default 15000); 0 or more, and 0 doesn't wait. Past it, the result has
    # StreamTimedOut = $true and the output that arrived.
    # .PARAMETER MaxOutputChars
    # Keep at most this many characters of each program's output streams, as
    # for Start-PkProcess (default 0, no cap). A command's own MaxOutputChars
    # key overrides it, and 0 there opts the command out.
    # .PARAMETER InheritStdin
    # Give each program PowerShell's own stdin, as for Start-PkProcess. Without
    # it, its input is empty. A command's own InheritStdin key overrides it
    # either way.
    # .PARAMETER KillTreeOnExit
    # When a program exits, kill whatever it started that's still running, so
    # nothing it left behind holds its output open. Only for a program Windows
    # gave a Job Object of its own, the normal case; for one without, it warns
    # once per session. A command's own KillTreeOnExit key overrides it
    # either way.
    # .OUTPUTS
    # An object with Results, Aborted and ForceKilledCount. Each result has Command,
    # ExitCode, Stdout, Stderr, StreamTimedOut, StreamError, StartError, Aborted,
    # TimedOut, Duration, StdoutDroppedChars and StderrDroppedChars, in the order
    # the programs finished.
    # .EXAMPLE
    # $commands = foreach ($f in Get-ChildItem *.png) { @{ FilePath = 'cjxl.exe'; Arguments = @($f.FullName, "$($f.FullName).jxl") } }
    # $batch = Invoke-PkRun { Invoke-PkProcessBatch -Commands $commands -MaxConcurrent 6 }
    # $batch.Results | Format-Table ExitCode, Aborted, TimedOut
    param(
        [Parameter(Mandatory)]
        [AllowNull()]
        [AllowEmptyCollection()]
        [hashtable[]]$Commands,
        [int]$MaxConcurrent = 4,
        [scriptblock]$OnComplete = $null,
        [int]$AbortTimeoutSeconds = 60,
        [double]$TimeoutSeconds = 0,
        $OutputEncoding = $null,
        # The same 15000 default as Complete-PkProcess,
        # Invoke-PkProcessWithTimeout and Invoke-PkProcessDispatch: keep the
        # four in step.
        [int]$StreamTimeoutMs = 15000,
        [int]$MaxOutputChars = 0,
        [switch]$InheritStdin,
        [switch]$KillTreeOnExit
    )
    # Variables are pk-prefixed, parameters included: in a worker the kit is
    # plain copied functions, not a module, so a callback without
    # .GetNewClosure() can read this function's variables by name. The same in
    # Add-PkDispatchGroupJob, Invoke-PkProcessDispatch and
    # Invoke-PkProcessDispatchCore.
    $pkCommands = $Commands
    $pkMaxConcurrent = $MaxConcurrent
    $pkOnComplete = $OnComplete
    $pkAbortTimeoutSeconds = $AbortTimeoutSeconds
    $pkTimeoutSeconds = $TimeoutSeconds
    $pkOutputEncoding = $OutputEncoding
    $pkStreamTimeoutMs = $StreamTimeoutMs
    $pkMaxOutputChars = $MaxOutputChars
    $pkInheritStdin = $InheritStdin.IsPresent
    $pkKillTreeOnExit = $KillTreeOnExit.IsPresent
    Remove-Variable -Name Commands, MaxConcurrent, OnComplete, AbortTimeoutSeconds, TimeoutSeconds, OutputEncoding, StreamTimeoutMs, MaxOutputChars, InheritStdin, KillTreeOnExit -Scope Local

    # See Start-PkProcess. For these checks only: in a worker, callbacks see
    # this function's variables.
    $pkPreference = $ErrorActionPreference
    if ($ErrorActionPreference -in @('SilentlyContinue', 'Ignore') -and -not $PSBoundParameters.ContainsKey('ErrorAction')) { $ErrorActionPreference = 'Continue' }
    # Checked once here, so a bad name fails the call instead of every command.
    $null = Resolve-PkEncoding -Encoding $pkOutputEncoding
    # The same checks as Invoke-PkProcessDispatch's, naming the batch: keep the
    # two in step.
    if ($pkMaxConcurrent -lt 1) { throw ("Invoke-PkProcessBatch: -MaxConcurrent must be at least 1 (got " + $pkMaxConcurrent + ").") }
    if ([double]::IsNaN($pkTimeoutSeconds) -or [double]::IsInfinity($pkTimeoutSeconds) -or $pkTimeoutSeconds -lt 0) {
        throw ("Invoke-PkProcessBatch: -TimeoutSeconds must be a number of seconds, 0 (no limit) or more (got " + $pkTimeoutSeconds + ").")
    }
    if ($pkAbortTimeoutSeconds -lt 0) {
        throw ("Invoke-PkProcessBatch: -AbortTimeoutSeconds must be 0 or more (got " + $pkAbortTimeoutSeconds + "). It's how long an abort waits for running programs before force-stopping them; 0 doesn't wait.")
    }
    if ($pkStreamTimeoutMs -lt 0) {
        throw ("Invoke-PkProcessBatch: -StreamTimeoutMs must be 0 or more (got " + $pkStreamTimeoutMs + "). It's how long to wait for a program's output after it exits, in milliseconds; 0 doesn't wait.")
    }
    if ($pkMaxOutputChars -lt 0) {
        throw ("Invoke-PkProcessBatch: -MaxOutputChars must be 0 (no cap) or more (got " + $pkMaxOutputChars + "). It's how many characters of each program's output streams to keep.")
    }
    $ErrorActionPreference = $pkPreference

    $pkResults = [System.Collections.Generic.List[object]]::new()
    $pkState   = @{ Given = $false }
    # A .GetNewClosure() block can only call global functions, and the kit's
    # aren't global when it's imported into another module, so the closures take
    # these along, public ones included.
    $pkNewBatchResult = ${function:New-PkBatchResult}
    $pkStartProcessCore = ${function:Start-PkProcessCore}
    $pkConvertToPathText = ${function:ConvertTo-PkPathText}
    $pkGetJobTimeLimit = ${function:Get-PkJobTimeLimit}
    $pkGetJobOutputLimit = ${function:Get-PkJobOutputLimit}
    $pkGetJobSwitch = ${function:Get-PkJobSwitch}
    $pkGetStartFailureCause = ${function:Get-PkStartFailureCause}
    $pkWriteCallbackLoopWarning = ${function:Write-PkCallbackLoopWarning}
    $pkWriteMessage = ${function:Write-PkMessage}
    $pkCompleteProcess = ${function:Complete-PkProcess}
    # Invoke-PkCallback's -PkContext: callbacks that used continue/break are
    # warned about once each, under this prefix.
    $pkCallbackContext = @{ Prefix = 'Invoke-PkProcessBatch: '; Warned = @{} }
    $pkCallerState = $PSCmdlet.SessionState
    $pkStartFailures = [System.Collections.Specialized.OrderedDictionary]::new([System.StringComparer]::OrdinalIgnoreCase)

    # The first failure for a program and cause goes out in full; the rest only
    # add to the count that's reported after the dispatch.
    $pkReportStartFailure = {
        param($pkCommand, $pkError)
        $pkResults.Add((& $pkNewBatchResult -Command $pkCommand -StartError ([string]$pkError)))
        $pkFilePath = [string](& $pkConvertToPathText $pkCommand['FilePath'])
        $pkCause = & $pkGetStartFailureCause -StartError $pkError
        $pkFailureKey = $pkFilePath + '|' + $pkCause
        if ($pkStartFailures.Contains($pkFailureKey)) {
            $pkStartFailures[$pkFailureKey].More++
            return
        }
        $pkStartFailures[$pkFailureKey] = @{ FilePath = $pkFilePath; Cause = $pkCause; More = 0 }
        & $pkWriteMessage ("Invoke-PkProcessBatch: a command couldn't start: " + $pkError) -Level Error
    }.GetNewClosure()

    $pkGroupProvider = {
        if ($pkState.Given) { return $null }
        $pkState.Given = $true
        return @{ Name = 'batch' }
    }.GetNewClosure()

    $pkJobBuilder = {
        $pkJobs = [System.Collections.Generic.List[hashtable]]::new()
        foreach ($pkC in $pkCommands) {
            if ($null -eq $pkC) { continue }
            $pkEncoding = $pkOutputEncoding
            if ($pkC.ContainsKey('OutputEncoding')) { $pkEncoding = $pkC['OutputEncoding'] }
            # Here, not left to the dispatcher: a job it refuses never reaches the
            # starter below, so the command would get no result.
            try {
                $null = & $pkGetJobTimeLimit -Job $pkC
                $pkCap = & $pkGetJobOutputLimit -Job $pkC -DefaultMaxOutputChars $pkMaxOutputChars
                $pkStdin = & $pkGetJobSwitch -Job $pkC -Key 'InheritStdin' -Default $pkInheritStdin
                $pkKillTree = & $pkGetJobSwitch -Job $pkC -Key 'KillTreeOnExit' -Default $pkKillTreeOnExit
            } catch {
                & $pkReportStartFailure $pkC $_
                continue
            }
            $pkJobs.Add(@{ FilePath = (& $pkConvertToPathText $pkC['FilePath']); Arguments = $pkC['Arguments']; WorkingDirectory = [string](& $pkConvertToPathText $pkC['WorkingDirectory']); OutputEncoding = $pkEncoding; TimeoutSeconds = $pkC['TimeoutSeconds']; MaxOutputChars = $pkCap; InheritStdin = $pkStdin; KillTreeOnExit = $pkKillTree; Command = $pkC })
        }
        return $pkJobs
    }.GetNewClosure()

    $pkJobStarter = {
        param($pkJob)
        try {
            $pkStarted = & $pkStartProcessCore -CallerState $pkCallerState -FilePath $pkJob['FilePath'] -Arguments $pkJob['Arguments'] -WorkingDirectory $pkJob['WorkingDirectory'] -OutputEncoding $pkJob['OutputEncoding'] -MaxOutputChars $pkJob['MaxOutputChars'] -InheritStdin:$pkJob['InheritStdin']
        } catch {
            $pkJob['StartFailureReported'] = $true
            & $pkReportStartFailure $pkJob['Command'] $_
            throw
        }
        # Start-PkProcessCore's four keys; Invoke-PkProcessDispatch's default
        # starter copies them too: a new key goes in all three places.
        $pkJob['Proc'] = $pkStarted.Proc; $pkJob['StdoutTask'] = $pkStarted.StdoutTask; $pkJob['StderrTask'] = $pkStarted.StderrTask
        $pkJob['Stopwatch'] = $pkStarted.Stopwatch
        return $pkJob
    }.GetNewClosure()

    $pkJobFinalize = {
        param($pkJob)
        $pkR = & $pkNewBatchResult -Command $pkJob['Command'] -Completed (& $pkCompleteProcess -Job $pkJob) -TimedOut ([bool]$pkJob['TimedOut'])
        $pkResults.Add($pkR)
        if ($null -ne $pkOnComplete) {
            # Invoke-PkCallback, inlined: this runs per command.
            $pkCbDone = $false
            $null = do { & $pkOnComplete $pkJob['Command'] $pkR; $pkCbDone = $true } while ($false)
            if (-not $pkCbDone) { & $pkWriteCallbackLoopWarning -PkName '-OnComplete' -PkContext $pkCallbackContext }
        }
    }.GetNewClosure()

    $pkJobAbortCleanup = {
        param($pkJob)
        # Called after a force-stop's kill and before the program is disposed,
        # so a started program's run time can still be read.
        $pkResults.Add((& $pkNewBatchResult -Command $pkJob['Command'] -Aborted -Process $pkJob['Proc']))
    }.GetNewClosure()

    $pkDispatchParams = @{
        GroupProvider = $pkGroupProvider; JobBuilder = $pkJobBuilder; JobStarter = $pkJobStarter
        JobFinalize = $pkJobFinalize; JobAbortCleanup = $pkJobAbortCleanup; MaxConcurrent = $pkMaxConcurrent
        AbortTimeoutSeconds = $pkAbortTimeoutSeconds; MaxQueueAhead = 1; TimeoutSeconds = $pkTimeoutSeconds
        StreamTimeoutMs = $pkStreamTimeoutMs
    }
    try {
        $pkDispatch = Invoke-PkProcessDispatch @pkDispatchParams
    } finally {
        foreach ($pkFailure in $pkStartFailures.Values) {
            if ($pkFailure.More -eq 0) { continue }
            $pkCommandWord = if ($pkFailure.More -eq 1) { 'command' } else { 'commands' }
            Write-PkMessage ("Invoke-PkProcessBatch: " + $pkFailure.More + " more " + $pkCommandWord + " couldn't start '" + $pkFailure.FilePath + "' (" + $pkFailure.Cause + ").") -Level Error
        }
    }
    # An abort already in force stops the dispatcher before it asks for the
    # batch's one group, so no command reached it: each was kept from starting.
    if (-not $pkState.Given) {
        foreach ($pkC in $pkCommands) {
            if ($null -ne $pkC) { $pkResults.Add((& $pkNewBatchResult -Command $pkC -Aborted)) }
        }
    }

    return [pscustomobject][ordered]@{ Results = $pkResults; Aborted = $pkDispatch.Aborted; ForceKilledCount = $pkDispatch.ForceKilledCount }
}

# ==============================================================================
#  Runspace jobs - run PowerShell worker scripts in parallel
# ==============================================================================

function Get-PkWorkerSafeFunctionName {
    # Kit functions every worker runspace gets automatically.
    return @('Write-PkMessage', 'Test-PkAbortSignal', 'Test-PkCancelRequested', 'Initialize-PkChildProcessJob', 'Stop-PkProcessTree', 'Stop-PkProcessTreeCore', 'Split-PkTaskkillArgumentList', 'Stop-PkJobProcess', 'Get-PkProcessDuration', 'Resolve-PkEncoding',
             'Start-PkProcess', 'Wait-PkProcess', 'Wait-PkRunningJob', 'Complete-PkProcess', 'Invoke-PkProcessWithTimeout',
             'Invoke-PkProcessDispatch', 'Invoke-PkProcessDispatchCore', 'Invoke-PkProcessBatch',
             'Register-PkCancellationSource', 'Unregister-PkCancellationSource', 'New-PkBatchResult', 'Get-PkJobOutputLimit', 'Get-PkJobSwitch', 'Stop-PkExitedJobTree', 'Stop-PkProgramTree', 'Stop-PkFailedStartTree', 'Write-PkKillTreeWarning', 'ConvertTo-PkArgumentString', 'Get-PkForceStopReason', 'Resolve-PkFileSystemPath', 'ConvertTo-PkPathText', 'Add-PkDispatchGroupJob', 'Start-PkProcessCore', 'Get-PkJobTimeLimit', 'Stop-PkTimedOutJob', 'Get-PkStartFailureCause', 'Resolve-PkArgumentList', 'Invoke-PkCallback', 'Write-PkCallbackLoopWarning', 'ConvertTo-PkArgumentStringCore')
}

function Get-PkHandlerParamCount {
    # How many parameters a callback declares, or -1 with no param() block.
    # Invoke-PkRunspaceBatch reads a -WorkerScript the same way.
    param([Parameter(Mandatory)][scriptblock]$Callback)
    $ast = $Callback.Ast
    if ($ast -is [System.Management.Automation.Language.FunctionDefinitionAst]) {
        if ($null -ne $ast.Parameters) { return $ast.Parameters.Count }   # function f($a, $b)
        $ast = $ast.Body
    }
    if ($null -eq $ast.ParamBlock) { return -1 }
    return $ast.ParamBlock.Parameters.Count
}

function Add-PkCrashedJob {
    # A worker threw: count it, record it with its job, announce it, and tell
    # -JobCrashedHandler. Shared by the main loop and the abort drain.
    param(
        [Parameter(Mandatory)][System.Collections.Specialized.OrderedDictionary]$PkOutcome,
        [hashtable]$PkJob,
        [Parameter(Mandatory)][System.Management.Automation.ErrorRecord]$PkError,
        [scriptblock]$PkHandler,
        [string]$PkWhen = "",
        [hashtable]$PkCallbackContext
    )
    $PkOutcome.CrashedCount++
    $PkOutcome.Crashed.Add([pscustomobject][ordered]@{ Job = $PkJob; Error = $PkError })
    Invoke-PkMessageHandler -Level Error -Message ("Error collecting runspace result" + $PkWhen + ": " + $PkError)
    if ($null -eq $PkHandler) { return }
    try {
        # The job only goes to a handler with room for it: a one-parameter
        # advanced function would throw on a second argument.
        $pkParamCount = Get-PkHandlerParamCount -Callback $PkHandler
        $pkHandlerArgs = @($PkError, $PkJob)
        if ($pkParamCount -ne -1 -and $pkParamCount -lt 2) { $pkHandlerArgs = @(,$PkError) }
        $null = Invoke-PkCallback -PkCallback $PkHandler -PkArgs $pkHandlerArgs -PkName '-JobCrashedHandler' -PkContext $PkCallbackContext
    } catch {
        # Reported, not rethrown: a broken crash handler mustn't take the other workers down.
        Invoke-PkMessageHandler -Level Error -Message ("-JobCrashedHandler threw: " + $_)
    }
}

function Add-PkJobError {
    # Prints a finished worker's non-terminating errors and records each with
    # its job; for a crashed one, the errors before the crash. Shared by the
    # main loop and the abort drain.
    param(
        [Parameter(Mandatory)][System.Collections.Specialized.OrderedDictionary]$PkOutcome,
        [hashtable]$PkJob,
        $PkErrors
    )
    if ($null -eq $PkErrors) { return }
    foreach ($pkError in $PkErrors) {
        $PkOutcome.Errors.Add([pscustomobject][ordered]@{ Job = $PkJob; Error = $pkError })
        Invoke-PkMessageHandler -Message ("Runspace error: " + $pkError.ToString()) -Level Error
    }
}

function Receive-PkCompletedHandle {
    # The abort drain's collection pass, as Invoke-PkRunspaceBatch's main loop
    # does it. Returns the workers still running.
    param(
        [System.Collections.Generic.List[hashtable]]$Handles,
        [scriptblock]$ResultHandler,
        [System.Collections.Specialized.OrderedDictionary]$Outcome,
        [scriptblock]$JobCrashedHandler,
        [hashtable]$CallbackContext
    )
    $stillActive = [System.Collections.Generic.List[hashtable]]::new()
    foreach ($h in $Handles) {
        if ($h.Handle.IsCompleted) {
            $pkWorkerOutput = $null
            $pkCrash = $null
            try {
                try { $pkWorkerOutput = $h.PS.EndInvoke($h.Handle) } catch { $pkCrash = $_ }
                # Same as Invoke-PkRunspaceBatch's main loop: its errors, then the
                # crash, in the order they happened.
                Add-PkJobError -PkOutcome $Outcome -PkJob $h['Job'] -PkErrors $h.PS.Streams.Error
                if ($null -ne $pkCrash) {
                    Add-PkCrashedJob -PkOutcome $Outcome -PkJob $h['Job'] -PkError $pkCrash -PkHandler $JobCrashedHandler -PkWhen " during abort drain" -PkCallbackContext $CallbackContext
                }
            } finally {
                $h.PS.Dispose()
            }
            if ($null -ne $pkWorkerOutput) {
                foreach ($r in $pkWorkerOutput) {
                    # Invoke-PkCallback, inlined: this runs per result.
                    $pkCbDone = $false
                    $null = do { & $ResultHandler $r; $pkCbDone = $true } while ($false)
                    if (-not $pkCbDone) { Write-PkCallbackLoopWarning -PkName '-ResultHandler' -PkContext $CallbackContext }
                }
            }
        } else {
            $stillActive.Add($h)
        }
    }
    return ,$stillActive
}

function Invoke-PkGracefulDrain {
    # After an abort: give running workers $TimeoutSeconds, collect what they
    # return, force-stop the rest. After a window close, the native console
    # handler's thread stays held until Invoke-PkRun ends, since Windows ends
    # the process once it returns.
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [System.Collections.Generic.List[hashtable]]$Handles,
        [scriptblock]$ResultHandler,
        [System.Collections.Concurrent.ConcurrentQueue[object]]$MessageQueue,
        [int]$TimeoutSeconds = 60,
        [string]$AbortWaitMessage,
        [Parameter(Mandatory)][System.Collections.Specialized.OrderedDictionary]$Outcome,
        [scriptblock]$JobCrashedHandler,
        [hashtable]$CallbackContext
    )

    if ($Handles.Count -eq 0) {
        return @{ ForceStoppedCount = 0 }
    }

    if (-not $PSBoundParameters.ContainsKey('AbortWaitMessage')) {
        $AbortWaitMessage = "[ABORT] Waiting for current jobs to finish (up to " + $TimeoutSeconds + "s)..."
    }

    $localHandles  = $Handles
    $abortDeadline = [System.Diagnostics.Stopwatch]::StartNew()
    $forceStoppedCount = 0

    if ($AbortWaitMessage -ne "") { Invoke-PkMessageHandler -Message $AbortWaitMessage -Level Warn }

    while ($localHandles.Count -gt 0 -and -not [PkConsoleCtrl]::IsCloseEvent -and -not [PkConsoleCtrl]::SkipDrain -and $abortDeadline.Elapsed.TotalSeconds -lt $TimeoutSeconds) {
        $localHandles = Receive-PkCompletedHandle -Handles $localHandles -ResultHandler $ResultHandler -Outcome $Outcome -JobCrashedHandler $JobCrashedHandler -CallbackContext $CallbackContext
        Receive-PkWorkerMessage -Queue $MessageQueue
        if ($localHandles.Count -gt 0) { [System.Threading.Thread]::Sleep(250) }
    }

    # One final pass before declaring anything force-stopped.
    if ($localHandles.Count -gt 0) {
        $localHandles = Receive-PkCompletedHandle -Handles $localHandles -ResultHandler $ResultHandler -Outcome $Outcome -JobCrashedHandler $JobCrashedHandler -CallbackContext $CallbackContext
        Receive-PkWorkerMessage -Queue $MessageQueue
    }

    if ($localHandles.Count -gt 0) {
        $forceStoppedCount = $localHandles.Count
        Invoke-PkMessageHandler -Level Error -Message ("[ABORT] Force-stopping " + $forceStoppedCount + " job(s)" + (Get-PkForceStopReason -TimeoutSeconds $TimeoutSeconds) + ".")
        foreach ($h in $localHandles) {
            # BeginStop, not Stop: Stop() blocks until the pipeline
            # actually unwinds, and a worker stuck in a .NET call never does.
            try { $null = $h.PS.BeginStop($null, $null) } catch { }   # one worker that can't be asked to stop mustn't keep the rest from being asked
        }
    }

    Receive-PkWorkerMessage -Queue $MessageQueue

    return @{ ForceStoppedCount = $forceStoppedCount }
}

function Invoke-PkRunspaceBatch {
    # .SYNOPSIS
    # Runs a PowerShell scriptblock once per job, a limited number at a time, each in
    # its own runspace.
    # .DESCRIPTION
    # Each job hashtable's keys become the worker's parameters. A worker runspace
    # starts empty apart from cmdlets, installed modules and the kit's own worker
    # functions, so name every function of yours it calls in -SharedFunctionNames.
    # Each job starts in your current location, in a fresh scope: a folder change
    # or a variable from an earlier job doesn't carry over.
    # Only an error that stops the worker (throw, -ErrorAction Stop) counts as a
    # crash; a non-terminating one is printed, recorded in Errors, and the job's
    # output still counts.
    # The worker code is checked against the worker rules (see the README)
    # before anything starts, and each job's values before that job starts;
    # code or values that break them are refused.
    # .PARAMETER WorkerScript
    # A scriptblock with a param() block declaring every job key. If it declares
    # $CancelToken, it gets the run's cancellation token.
    # .PARAMETER JobParams
    # A list or array of job hashtables, or a single one. Use this or
    # -NextJobProvider. Checked before anything starts: a key the worker
    # doesn't declare, or a mandatory parameter a job leaves out, is an error.
    # .PARAMETER NextJobProvider
    # { } returning the next job hashtable, or $null when there are no more. Runs on
    # the main thread, so jobs can be produced lazily. Only its last value counts:
    # $null ends the run, otherwise the last hashtable is the job; anything else
    # it outputs is ignored, with a warning.
    # .PARAMETER SharedFunctionNames
    # Your functions the worker calls.
    # .PARAMETER MaxConcurrent
    # How many workers run at once.
    # .PARAMETER Cts
    # Your own CancellationTokenSource for the run; an abort cancels it too.
    # So does any exit that leaves workers running (one of your callbacks
    # throwing, say), so a worker that checks Test-PkCancelRequested is told.
    # .PARAMETER ResultHandler
    # { param($result) } on the main thread, once per object a worker returns.
    # .PARAMETER PollCallback
    # { } on the main thread, every loop pass (for progress and the like).
    # .PARAMETER JobCrashedHandler
    # { param($errorRecord, $job) } on the main thread when a worker throws, also
    # during an abort's drain. $job is the job hashtable that crashed; leave it out
    # of param() if you don't need it. The worker's own error is
    # $errorRecord.Exception.InnerException. If the handler throws, that's reported
    # as a message and the run carries on.
    # .PARAMETER AbortTimeoutSeconds
    # How long an abort waits for running workers before force-stopping them
    # (default 60).
    # .PARAMETER AbortWaitMessage
    # The message shown while an abort waits; '' for none.
    # .PARAMETER CheckWorkerSafety
    # Check the worker code and job values before starting. On unless you pass
    # -CheckWorkerSafety:$false, whatever Get-Help says the default is.
    # .OUTPUTS
    # An object with ForceStoppedCount (workers an abort stopped waiting for;
    # one stuck in a .NET call keeps running), CrashedCount, Aborted, Crashed
    # (one @{ Job; Error } entry per worker that threw) and Errors (one
    # @{ Job; Error } entry per non-terminating error a worker wrote).
    # .EXAMPLE
    # Invoke-PkRunspaceBatch -MaxConcurrent 4 -JobParams @(@{ Id = 1 }, @{ Id = 2 }) -WorkerScript { param($Id) $Id * 2 } -ResultHandler { param($r) Write-Host $r }
    param(
        [Parameter(Mandatory)]
        [scriptblock]$WorkerScript,
        $JobParams = $null,
        [scriptblock]$NextJobProvider = $null,
        [string[]]$SharedFunctionNames = @(),
        [Parameter(Mandatory)]
        [int]$MaxConcurrent,
        [System.Threading.CancellationTokenSource]$Cts = $null,
        [scriptblock]$ResultHandler = $null,
        [scriptblock]$PollCallback = $null,
        [scriptblock]$JobCrashedHandler = $null,
        [int]$AbortTimeoutSeconds = 60,
        [string]$AbortWaitMessage,
        [switch]$CheckWorkerSafety
    )
    if ($ErrorActionPreference -in @('SilentlyContinue', 'Ignore') -and -not $PSBoundParameters.ContainsKey('ErrorAction')) { $ErrorActionPreference = 'Continue' }   # see Start-PkProcess
    # Not passed means on: a switch can't default to on without a lint warning.
    $checkSafety = (-not $PSBoundParameters.ContainsKey('CheckWorkerSafety')) -or $CheckWorkerSafety.IsPresent

    if ($null -eq $JobParams -and $null -eq $NextJobProvider) {
        throw "Invoke-PkRunspaceBatch: must supply either -JobParams or -NextJobProvider."
    }
    if ($null -ne $JobParams -and $null -ne $NextJobProvider) {
        throw "Invoke-PkRunspaceBatch: supply only one of -JobParams or -NextJobProvider, not both."
    }
    if ($MaxConcurrent -lt 1) { throw ("Invoke-PkRunspaceBatch: -MaxConcurrent must be at least 1 (got " + $MaxConcurrent + ").") }
    if ($AbortTimeoutSeconds -lt 0) {
        throw ("Invoke-PkRunspaceBatch: -AbortTimeoutSeconds must be 0 or more (got " + $AbortTimeoutSeconds + "). It's how long an abort waits for running workers before force-stopping them; 0 doesn't wait.")
    }

    # A List, an array or a single hashtable: a one-job list built with
    # foreach collapses to a bare hashtable.
    if ($null -ne $JobParams) {
        $normalizedJobs = [System.Collections.Generic.List[hashtable]]::new()
        if ($JobParams -is [hashtable]) {
            $normalizedJobs.Add($JobParams)
        } else {
            foreach ($jobEntry in $JobParams) {
                if ($jobEntry -isnot [hashtable]) {
                    throw ("Invoke-PkRunspaceBatch: -JobParams entry " + $normalizedJobs.Count + " is not a hashtable. Each job must be a hashtable of the worker's parameters.")
                }
                $normalizedJobs.Add($jobEntry)
            }
        }
        $JobParams = $normalizedJobs
    }

    $outcome = [ordered]@{ ForceStoppedCount = 0; CrashedCount = 0; Aborted = $false; Crashed = [System.Collections.Generic.List[object]]::new(); Errors = [System.Collections.Generic.List[object]]::new() }
    if ($null -ne $JobParams -and $JobParams.Count -eq 0) { return [pscustomobject]$outcome }

    if ($checkSafety) {
        $safetyFindings = Test-PkWorkerSafetyCore -WorkerScript $WorkerScript -SharedFunctionNames $SharedFunctionNames -SessionState $PSCmdlet.SessionState
        if ($safetyFindings.Count -gt 0) {
            $safetyLines = foreach ($f in $safetyFindings) { "  " + $f.Text }
            throw ("Invoke-PkRunspaceBatch: worker code breaks the worker-safety rules (see README.md):`r`n" + ($safetyLines -join "`r`n"))
        }
    }

    if ($null -eq $ResultHandler) { $ResultHandler = { } }

    # Passing a parameter the worker doesn't declare fails the whole invoke
    # with an unhelpful binding error.
    $declaredParams = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    # A missing mandatory one would fail that job in binding after others
    # started. Not checked with parameter sets, nor for CancelToken, which is
    # filled in.
    $mandatoryParams = [System.Collections.Generic.List[string]]::new()
    $hasParameterSets = $false
    # ${function:Name}'s Ast is the function: its parameters are in f($a) or its
    # body's param() block.
    $workerAst = $WorkerScript.Ast
    $workerParamList = $null
    if ($workerAst -is [System.Management.Automation.Language.FunctionDefinitionAst]) {
        if ($null -ne $workerAst.Parameters) { $workerParamList = $workerAst.Parameters }
        $workerAst = $workerAst.Body
    }
    if ($null -eq $workerParamList -and $null -ne $workerAst.ParamBlock) { $workerParamList = $workerAst.ParamBlock.Parameters }
    if ($null -ne $workerParamList) {
        foreach ($workerParam in $workerParamList) {
            $null = $declaredParams.Add($workerParam.Name.VariablePath.UserPath)
            $isMandatory = $false
            foreach ($paramAttr in $workerParam.Attributes) {
                if ($paramAttr -isnot [System.Management.Automation.Language.AttributeAst]) { continue }
                if ($paramAttr.TypeName.GetReflectionAttributeType() -ne [System.Management.Automation.ParameterAttribute]) { continue }
                foreach ($namedArg in $paramAttr.NamedArguments) {
                    if ($namedArg.ArgumentName -eq 'ParameterSetName') { $hasParameterSets = $true }
                    if ($namedArg.ArgumentName -ne 'Mandatory') { continue }
                    $mandatoryValue = $true
                    if (-not $namedArg.ExpressionOmitted) {
                        try { $mandatoryValue = [bool]$namedArg.Argument.SafeGetValue() } catch { $mandatoryValue = $false }   # not a constant: left to binding
                    }
                    if ($mandatoryValue) { $isMandatory = $true }
                }
            }
            $workerParamName = $workerParam.Name.VariablePath.UserPath
            if ($isMandatory -and $workerParamName -ne 'CancelToken') { $mandatoryParams.Add($workerParamName) }
        }
    }
    if ($hasParameterSets) { $mandatoryParams.Clear() }

    # A fixed list can be checked before a single worker starts.
    if ($null -ne $JobParams) {
        for ($jobIndex = 0; $jobIndex -lt $JobParams.Count; $jobIndex++) {
            $caseKeys = Get-PkCaseDuplicateJobKey -Job $JobParams[$jobIndex]
            if ($null -ne $caseKeys) {
                throw ("Invoke-PkRunspaceBatch: job " + $jobIndex + " supplies " + $caseKeys + ", which differ only in case. Parameter names don't, so the worker would get only one of them. Keep one. Nothing was started.")
            }
            # .get_Keys(), here and below: on a job with an entry named Keys,
            # .Keys is that entry.
            foreach ($key in $JobParams[$jobIndex].get_Keys()) {
                if (-not $declaredParams.Contains([string]$key)) {
                    throw ("Invoke-PkRunspaceBatch: job " + $jobIndex + " supplies '" + $key + "', but -WorkerScript's param() block doesn't declare it. Nothing was started.")
                }
            }
            # -contains, not ContainsKey: case-insensitive like binding, even
            # for a case-sensitive [hashtable]::new() job.
            foreach ($mandatoryParam in $mandatoryParams) {
                if (@($JobParams[$jobIndex].get_Keys()) -notcontains $mandatoryParam) {
                    throw ("Invoke-PkRunspaceBatch: job " + $jobIndex + " doesn't supply '" + $mandatoryParam + "', which -WorkerScript's param() block makes mandatory. Nothing was started.")
                }
            }
            if ($checkSafety) {
                $sbKey = Get-PkScriptBlockJobKey -Job $JobParams[$jobIndex]
                if ($null -ne $sbKey) { throw ((Get-PkScriptBlockJobMessage -Job ("job " + $jobIndex) -Key $sbKey) + " Nothing was started.") }
            }
        }
    }

    $fixedListIndex = 0
    $ownCts         = $null
    $registeredCallerCts = $false
    $messageQueue   = $null
    $pool           = $null
    $handles        = [System.Collections.Generic.List[hashtable]]::new()
    $scanExhausted  = $false
    # Invoke-PkCallback's -PkContext: callbacks that used continue/break are
    # warned about once each, under this prefix.
    $pkCallbackContext = @{ Prefix = 'Invoke-PkRunspaceBatch: '; Warned = @{} }

    try {
        if ($null -eq $Cts) {
            $ownCts = [System.Threading.CancellationTokenSource]::new()
            Register-PkCancellationSource -Cts $ownCts
            $Cts = $ownCts
        } else {
            # The caller's own source: register it for the length of this
            # run so Ctrl+C cancels it too.
            Register-PkCancellationSource -Cts $Cts
            $registeredCallerCts = $true
        }
        $messageQueue = [System.Collections.Concurrent.ConcurrentQueue[object]]::new()

        $iss = [System.Management.Automation.Runspaces.InitialSessionState]::CreateDefault()
        $allShared = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        foreach ($n in (Get-PkWorkerSafeFunctionName)) { $null = $allShared.Add($n) }
        foreach ($n in $SharedFunctionNames)            { $null = $allShared.Add($n) }
        # The kit's worker functions come from this module, yours from where you
        # called this.
        $kitWorkerNames = [System.Collections.Generic.HashSet[string]]::new([string[]]@(Get-PkWorkerSafeFunctionName), [System.StringComparer]::OrdinalIgnoreCase)
        $callerFns = Get-PkCallerFunction -SessionState $PSCmdlet.SessionState -Name @($allShared | Where-Object { -not $kitWorkerNames.Contains($_) })
        foreach ($sharedFn in $allShared) {
            $fnInfo = $null
            if ($kitWorkerNames.Contains($sharedFn)) { $fnInfo = Get-Item -LiteralPath ("Function:\" + $sharedFn) -ErrorAction SilentlyContinue }
            else { $fnInfo = $callerFns[$sharedFn] }
            if ($null -eq $fnInfo) {
                throw ("Invoke-PkRunspaceBatch: -SharedFunctionNames entry '" + $sharedFn + "' does not resolve to a defined function - check for a typo, or that the file defining it was dot-sourced before this call.")
            }
            $iss.Commands.Add([System.Management.Automation.Runspaces.SessionStateFunctionEntry]::new($sharedFn, $fnInfo.Definition))
        }
        # Global variables in every worker runspace: how kit functions know
        # they're in a worker, and where they find the run's token.
        $iss.Variables.Add([System.Management.Automation.Runspaces.SessionStateVariableEntry]::new('PkWorkerQueue', $messageQueue, 'ParallelKit worker message queue'))
        $iss.Variables.Add([System.Management.Automation.Runspaces.SessionStateVariableEntry]::new('PkCancelToken', $Cts.Token, 'ParallelKit run cancellation token'))

        $pool = [RunspaceFactory]::CreateRunspacePool(1, $MaxConcurrent, $iss, $Host)
        $pool.Open()

        # Each job starts in the caller's current location: the real folder,
        # since a New-PSDrive drive doesn't exist in the worker.
        $workerLocation = $ExecutionContext.SessionState.Path.CurrentFileSystemLocation.ProviderPath
        # Each job moves to that folder, then runs the worker in its own scope.
        # One script, sharing the worker's first line so error line numbers
        # match: with a separate Set-Location statement first, a pool runspace's
        # pipeline never completes.
        $jobScript = 'param([string]$PkJobLocation, [hashtable]$PkJobValues) if ($PkJobLocation) { Set-Location -LiteralPath $PkJobLocation -ErrorAction SilentlyContinue }; & {' +
            $WorkerScript.ToString() + "`n} @PkJobValues"

        while ((-not $scanExhausted -or $handles.Count -gt 0) -and -not $Cts.Token.IsCancellationRequested) {

            # The abort flag before launching, and per job: an abort raises it,
            # and Test-PkAbortSignal cancels the token. A field read is cheaper
            # than the call.
            if ([PkConsoleCtrl]::AbortRequested) { $null = Test-PkAbortSignal }
            while (-not $scanExhausted -and $handles.Count -lt $MaxConcurrent -and -not $Cts.Token.IsCancellationRequested -and -not [PkConsoleCtrl]::AbortRequested) {
                if ($null -ne $JobParams) {
                    if ($fixedListIndex -lt $JobParams.Count) {
                        $nextJob = $JobParams[$fixedListIndex]
                        $fixedListIndex++
                    } else {
                        $nextJob = $null
                    }
                } else {
                    # The last value decides: $null ends the run, else the last
                    # hashtable is the job. Anything else it output is ignored,
                    # with a warning.
                    $nextRaw = Invoke-PkCallback -PkCallback $NextJobProvider -PkName '-NextJobProvider' -PkContext $pkCallbackContext
                    $nextJob = $null
                    $rawItems = @($nextRaw)   # empty when it output nothing: the end
                    $jobIndex = -1
                    if ($rawItems.Count -gt 0 -and $null -ne $rawItems[-1]) {
                        for ($rawIndex = $rawItems.Count - 1; $rawIndex -ge 0 -and $jobIndex -lt 0; $rawIndex--) {
                            if ($rawItems[$rawIndex] -is [hashtable]) { $jobIndex = $rawIndex }
                        }
                    }
                    if ($jobIndex -ge 0) { $nextJob = $rawItems[$jobIndex] }
                    $strayCount = 0
                    for ($rawIndex = 0; $rawIndex -lt $rawItems.Count; $rawIndex++) {
                        if ($rawIndex -ne $jobIndex -and $null -ne $rawItems[$rawIndex]) { $strayCount++ }
                    }
                    if ($strayCount -gt 0) {
                        Invoke-PkMessageHandler -Level Warn -Message ("Invoke-PkRunspaceBatch: -NextJobProvider output " + $strayCount + " value(s) besides its job hashtable or `$null - ignored. Output only the next job, or `$null when there are no more (`$null = ... discards a value you don't want).")
                    }
                }
                if ($null -eq $nextJob) { $scanExhausted = $true; break }

                foreach ($key in $nextJob.get_Keys()) {
                    if (-not $declaredParams.Contains([string]$key)) {
                        throw ("Invoke-PkRunspaceBatch: a job supplies '" + $key + "', but -WorkerScript's param() block doesn't declare it.")
                    }
                }
                foreach ($mandatoryParam in $mandatoryParams) {
                    if (@($nextJob.get_Keys()) -notcontains $mandatoryParam) {   # case-insensitive, as for -JobParams above
                        throw ("Invoke-PkRunspaceBatch: a job from -NextJobProvider doesn't supply '" + $mandatoryParam + "', which -WorkerScript's param() block makes mandatory.")
                    }
                }
                if ($checkSafety -and $null -eq $JobParams) {
                    $sbKey = Get-PkScriptBlockJobKey -Job $nextJob
                    if ($null -ne $sbKey) { throw (Get-PkScriptBlockJobMessage -Job "a job from -NextJobProvider" -Key $sbKey) }
                }

                $jobValues = @{}
                foreach ($key in $nextJob.get_Keys()) { $jobValues[$key] = $nextJob[$key] }
                # $jobValues is case-insensitive: fewer keys means a
                # case-sensitive job had two differing only in case.
                if ($jobValues.get_Count() -ne $nextJob.get_Count()) {
                    throw ("Invoke-PkRunspaceBatch: a job from -NextJobProvider supplies " + (Get-PkCaseDuplicateJobKey -Job $nextJob) + ", which differ only in case. Parameter names don't, so the worker would get only one of them. Keep one.")
                }
                # And read here, not on the job, so a case-sensitive job's
                # 'canceltoken' counts as its own.
                if ($declaredParams.Contains('CancelToken') -and -not $jobValues.ContainsKey('CancelToken')) {
                    $jobValues['CancelToken'] = $Cts.Token
                }
                $ps = [PowerShell]::Create()
                $ps.RunspacePool = $pool
                $jobLocation = ""
                if ([System.IO.Directory]::Exists($workerLocation)) { $jobLocation = $workerLocation }
                # A local scope too, so variables a job sets (preference
                # variables included) don't carry over to the next job.
                $null = $ps.AddScript($jobScript, $true).AddParameter('PkJobLocation', $jobLocation).AddParameter('PkJobValues', $jobValues)
                $handles.Add(@{ PS = $ps; Handle = $ps.BeginInvoke(); Job = $nextJob })
            }

            $null = Test-PkAbortSignal
            Receive-PkWorkerMessage -Queue $messageQueue
            if ($null -ne $PollCallback) { $null = Invoke-PkCallback -PkCallback $PollCallback -PkName '-PollCallback' -PkContext $pkCallbackContext }

            $stillPending = [System.Collections.Generic.List[hashtable]]::new()
            foreach ($h in $handles) {
                if ($h.Handle.IsCompleted) {
                    $pkWorkerOutput = $null
                    $pkCrash = $null
                    try {
                        try { $pkWorkerOutput = $h.PS.EndInvoke($h.Handle) } catch { $pkCrash = $_ }
                        # Same as Receive-PkCompletedHandle: its errors, then
                        # the crash, in the order they happened.
                        Add-PkJobError -PkOutcome $outcome -PkJob $h['Job'] -PkErrors $h.PS.Streams.Error
                        if ($null -ne $pkCrash) {
                            # The worker itself threw - there is no result, so
                            # -ResultHandler is never called for this job.
                            Add-PkCrashedJob -PkOutcome $outcome -PkJob $h['Job'] -PkError $pkCrash -PkHandler $JobCrashedHandler -PkCallbackContext $pkCallbackContext
                        }
                    } finally {
                        $h.PS.Dispose()
                    }
                    if ($null -ne $pkWorkerOutput) {
                        foreach ($r in $pkWorkerOutput) {
                            # Invoke-PkCallback, inlined: this runs per result.
                            $pkCbDone = $false
                            $null = do { & $ResultHandler $r; $pkCbDone = $true } while ($false)
                            if (-not $pkCbDone) { Write-PkCallbackLoopWarning -PkName '-ResultHandler' -PkContext $pkCallbackContext }
                        }
                    }
                } else {
                    $stillPending.Add($h)
                }
            }
            $handles = $stillPending
            if ($handles.Count -gt 0 -and ($scanExhausted -or $handles.Count -ge $MaxConcurrent)) {
                # Until a worker finishes or the token is canceled; at most 100
                # ms, to keep worker messages and the abort flag moving. WaitAny
                # takes 63 handles on an STA thread: at most 62 workers plus the
                # token.
                $workerWaits = [System.Collections.Generic.List[System.Threading.WaitHandle]]::new()
                foreach ($h in $handles) {
                    if ($workerWaits.Count -ge 62) { break }
                    $workerWaits.Add($h.Handle.AsyncWaitHandle)
                }
                $workerWaits.Add($Cts.Token.WaitHandle)
                $null = [System.Threading.WaitHandle]::WaitAny($workerWaits.ToArray(), 100)
            }
        }

        if ($Cts.Token.IsCancellationRequested) {
            $drainArgs = @{ Handles = $handles; ResultHandler = $ResultHandler; MessageQueue = $messageQueue; TimeoutSeconds = $AbortTimeoutSeconds; Outcome = $outcome; JobCrashedHandler = $JobCrashedHandler; CallbackContext = $pkCallbackContext }
            if ($PSBoundParameters.ContainsKey('AbortWaitMessage')) { $drainArgs.AbortWaitMessage = $AbortWaitMessage }
            $drainResult = Invoke-PkGracefulDrain @drainArgs
            $outcome.ForceStoppedCount = $drainResult.ForceStoppedCount
            $outcome.Aborted = $true
        }

        Receive-PkWorkerMessage -Queue $messageQueue
        if ($null -ne $PollCallback) { $null = Invoke-PkCallback -PkCallback $PollCallback -PkName '-PollCallback' -PkContext $pkCallbackContext }
    } finally {
        # Best-effort teardown; whatever exception is already in flight is the one to surface.
        $stillRunning = $false
        foreach ($h in $handles) {
            try {
                if (-not $h.Handle.IsCompleted) { $stillRunning = $true; $null = $h.PS.BeginStop($null, $null) }
            } catch { }   # one worker that can't be asked to stop mustn't keep the rest from being asked
        }
        if ($null -ne $pool) {
            # A worker stuck in a .NET call can't be stopped, and Dispose()
            # would wait for it, so close in the background.
            if ($stillRunning) {
                # An abandoned worker can run on once its call returns: cancel
                # the token so one that checks Test-PkCancelRequested is told,
                # even on a non-abort exit.
                try { $Cts.Cancel() } catch { }   # already disposed by its owner: nothing left to tell
                try { $null = $pool.BeginClose($null, $null) } catch { }   # teardown only; the exception in flight, if any, is the one to surface
            }
            else               { try { $pool.Dispose() } catch { } }   # teardown only; the exception in flight, if any, is the one to surface
        }
        if ($null -ne $messageQueue) { try { Receive-PkWorkerMessage -Queue $messageQueue } catch { } }   # last messages are best effort; the exception in flight, if any, is the one to surface
        if ($null -ne $ownCts) {
            Unregister-PkCancellationSource -Cts $ownCts
            # An abandoned worker may still read its token's WaitHandle, which
            # fails on a disposed source: that one is left to the GC.
            if (-not $stillRunning) { $ownCts.Dispose() }
        }
        if ($registeredCallerCts) { Unregister-PkCancellationSource -Cts $Cts }
    }

    return [pscustomobject]$outcome
}

# ==============================================================================
#  Worker-safety check (see README.md, "The two rules")
# ==============================================================================

function Get-PkCallerFunction {
    # Looks function names up in the caller's session state from its current
    # scope, inside & { } with the names as literals. Returns name ->
    # FunctionInfo; -FollowAlias follows an alias to its function.
    param(
        [Parameter(Mandatory)][System.Management.Automation.SessionState]$SessionState,
        [string[]]$Name,
        [switch]$FollowAlias
    )
    $found = @{}
    $names = @($Name | Where-Object { -not [string]::IsNullOrEmpty($_) })
    if ($names.Count -eq 0) { return $found }
    $q = [string][char]39
    $quoted = foreach ($n in $names) { $q + [System.Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent($n) + $q }
    $follow = '$false'
    if ($FollowAlias) { $follow = '$true' }
    $text = @'
& {
    foreach ($pkName in @(__NAMES__)) {
        $pkCmd = $pkName
        if (__FOLLOW__) {
            $pkHops = 0
            $pkAlias = Get-Item -LiteralPath ('Alias:' + $pkCmd) -ErrorAction SilentlyContinue
            while ($null -ne $pkAlias -and $pkHops -lt 5) {
                $pkCmd = $pkAlias.Definition
                $pkAlias = Get-Item -LiteralPath ('Alias:' + $pkCmd) -ErrorAction SilentlyContinue
                $pkHops++
            }
        }
        $pkFn = Get-Item -LiteralPath ('Function:' + $pkCmd) -ErrorAction SilentlyContinue
        if ($null -ne $pkFn) { [pscustomobject]@{ Name = $pkName; Fn = $pkFn } }
    }
}
'@
    $text = $text.Replace('__NAMES__', ($quoted -join ', ')).Replace('__FOLLOW__', $follow)
    $lookup = [scriptblock]::Create($text)
    foreach ($hit in $ExecutionContext.InvokeCommand.InvokeScript($SessionState, $lookup, @())) {
        $found[[string]$hit.Name] = $hit.Fn
    }
    return $found
}

function Get-PkCommandKind {
    # What a worker needs to run a command the caller's session resolves to $Fn:
    # 'Function' (yours, must be shared), 'UnloadableModuleFunction' (from a
    # module a worker can't autoload) or 'Other'. The names are resolved through
    # the Alias: and Function: drives, since Get-Command searches every module
    # for a name it can't find.
    param([System.Management.Automation.FunctionInfo]$Fn)
    if ($null -eq $Fn) { return 'Other' }
    if ([string]::IsNullOrEmpty($Fn.ModuleName)) { return 'Function' }
    # The kit's own: a worker gets only the worker-safe ones, so the rest count
    # as your functions.
    if ($Fn.ModuleName -eq 'ParallelKit') { return 'Function' }
    if (Test-PkModuleFound -Name $Fn.ModuleName) { return 'Other' }
    return 'UnloadableModuleFunction'
}

function Test-PkModuleFound {
    # Whether a worker can load a module by its name, as calling one of its
    # functions does. Cached per session (a lookup is slow on 5.1), keyed by
    # PSModulePath.
    param([string]$Name)
    $key = $env:PSModulePath + '|' + $Name
    $found = $false
    if (-not [PkState]::ModuleFound.TryGetValue($key, [ref]$found)) {
        $found = ($null -ne (Get-Module -ListAvailable -Name $Name -ErrorAction SilentlyContinue | Select-Object -First 1))
        [PkState]::ModuleFound[$key] = $found
    }
    return $found
}

function Get-PkCallerModuleFunction {
    # The Module\Function names among $Name that are functions of a module loaded
    # in the caller's session: name -> its Module and Function parts. The rest,
    # paths like tools\a.exe included, are left out.
    param(
        [Parameter(Mandatory)][System.Management.Automation.SessionState]$SessionState,
        [string[]]$Name
    )
    $hits = @{}
    foreach ($n in $Name) {
        if ($n -notmatch '^([^\\/:*?\[\]]+)\\([^\\/:*?\[\]]+)$') { continue }
        $moduleName = $Matches[1]
        $functionName = $Matches[2]
        $text = "Get-Module -Name '" + [System.Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent($moduleName) + "'"
        foreach ($module in $ExecutionContext.InvokeCommand.InvokeScript($SessionState, [scriptblock]::Create($text), @())) {
            if ($module.ExportedFunctions.ContainsKey($functionName)) { $hits[$n] = @{ Module = $moduleName; Function = $functionName } }
        }
    }
    return $hits
}

function Get-PkCaseDuplicateJobKey {
    # Two keys differing only in case, as "'Id' and 'id'", else $null. They'd
    # collapse into one in the worker's case-insensitive copy.
    param([Parameter(Mandatory)][hashtable]$Job)
    $seen = @{}
    foreach ($key in $Job.get_Keys()) {   # not .Keys: see Invoke-PkRunspaceBatch
        $name = [string]$key
        if ($seen.ContainsKey($name)) { return ("'" + $seen[$name] + "' and '" + $name + "'") }
        $seen[$name] = $name
    }
    return $null
}

function Get-PkScriptBlockJobKey {
    # The first job key holding a scriptblock, up to three levels down, else
    # $null. Run in a worker, a scriptblock executes against the main thread's
    # session state, which can corrupt it or hang.
    param([Parameter(Mandatory)][hashtable]$Job)
    foreach ($key in $Job.get_Keys()) {   # not .Keys: see Invoke-PkRunspaceBatch
        if (Test-PkHoldsScriptBlock -Value $Job[$key] -Depth 3) { return [string]$key }
    }
    return $null
}

function Test-PkHoldsScriptBlock {
    # Get-PkScriptBlockJobKey's walk. Leaves are checked inline, and a
    # collection of value types or strings isn't walked.
    param($Value, [int]$Depth)
    if ($null -eq $Value) { return $false }
    if ($Value -is [scriptblock]) { return $true }
    if ($Depth -le 0) { return $false }
    $type = $Value.GetType()
    if ($Value -is [System.Collections.IDictionary]) {
        # Not .Values: that's the entry, if it has one by that name.
        try { $items = $Value.get_Values() } catch { return $false }   # a dictionary type that hides Values can't be walked
    } elseif ($Value -is [System.Collections.IList]) {
        $items = $Value
    } elseif ($type.FullName -eq 'System.Management.Automation.PSCustomObject') {
        $items = foreach ($p in $Value.PSObject.Properties) { if ($p -is [System.Management.Automation.PSNoteProperty]) { $p.Value } }
    } else {
        return $false
    }
    $elementType = $null
    if ($type.IsArray) { $elementType = $type.GetElementType() }
    elseif ($type.IsGenericType) { $genericArgs = $type.GetGenericArguments(); $elementType = $genericArgs[$genericArgs.Length - 1] }
    if ($null -ne $elementType -and ($elementType.IsValueType -or $elementType -eq [string])) { return $false }
    try {
        foreach ($inner in $items) {
            if ($null -eq $inner -or $inner -is [string] -or $inner -is [System.ValueType]) { continue }
            if ($inner -is [scriptblock]) { return $true }
            if ($Depth -gt 1 -and (Test-PkHoldsScriptBlock -Value $inner -Depth ($Depth - 1))) { return $true }
        }
    } catch {
        # A collection other threads are changing can't be enumerated safely:
        # skip it (such sinks hold results, not code).
        return $false
    }
    return $false
}

function Get-PkScriptBlockJobMessage {
    # Shared by the fixed-list and -NextJobProvider checks in Invoke-PkRunspaceBatch.
    param([string]$Job, [string]$Key)
    return ("Invoke-PkRunspaceBatch: " + $Job + " passes a scriptblock in '" + $Key + "'. A scriptblock made on the main thread and run in a worker can corrupt, crash or hang the run. " +
        "Pass its text instead (`$sb.ToString()) and rebuild it in the worker with [scriptblock]::Create(`$text), or pass -CheckWorkerSafety:`$false to skip this check.")
}

function Get-PkPredefinedVariable {
    # The names a worker can read without declaring them. Read once per session.
    $known = [PkState]::PredefinedVariables
    if ($null -ne $known) { return ,$known }
    $known = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $ps = [PowerShell]::Create()
    try {
        $null = $ps.AddScript('Get-ChildItem Variable: | ForEach-Object { $_.Name }')
        foreach ($name in $ps.EndInvoke($ps.BeginInvoke())) { $null = $known.Add([string]$name) }
    } finally { $ps.Dispose() }
    # PowerShell makes these only where they mean something, so a fresh runspace
    # has none.
    foreach ($name in '_', 'PSItem', 'Matches', 'LASTEXITCODE', 'this', 'PSCmdlet', 'foreach', 'switch', 'OFS', 'PROFILE',
        'Event', 'EventArgs', 'EventSubscriber', 'Sender', 'SourceIdentifier', 'PSSenderInfo', 'PSDebugContext', 'PSLogUserData', 'PSModuleAutoLoadingPreference') { $null = $known.Add($name) }
    # Automatic or preference variables that exist on only one of 5.1 and 7, so
    # a worker written for both can test for them.
    foreach ($name in 'IsWindows', 'IsLinux', 'IsMacOS', 'IsCoreCLR', 'PSStyle', 'EnabledExperimentalFeatures', 'PSNativeCommandArgumentPassing', 'PSNativeCommandUseErrorActionPreference',
        'ConsoleFileName', 'MaximumAliasCount', 'MaximumDriveCount', 'MaximumErrorCount', 'MaximumFunctionCount', 'MaximumVariableCount') { $null = $known.Add($name) }
    $null = $known.Add('PkWorkerQueue'); $null = $known.Add('PkCancelToken')
    [PkState]::PredefinedVariables = $known
    return ,$known
}

function Get-PkCommandVariable {
    # The variables a command assigns by name, where the name is written out:
    # -OutVariable x and the like, Set-Variable x, Import-LocalizedData x.
    param([System.Management.Automation.Language.CommandAst]$Command)
    $fillers = @('OutVariable', 'ErrorVariable', 'WarningVariable', 'InformationVariable', 'PipelineVariable',
        'SessionVariable', 'ResponseHeadersVariable', 'StatusCodeVariable', 'BindingVariable', 'Variable')
    $fillerAliases = @('ov', 'ev', 'wv', 'iv', 'pv', 'rhv', 'sv')
    # Without a module prefix (Microsoft.PowerShell.Utility\Set-Variable).
    $namesFirst = ([string]$Command.GetCommandName() -replace '^.*\\', '') -in @('Set-Variable', 'New-Variable', 'sv', 'nv', 'set', 'Import-LocalizedData')
    # Those commands' other parameters that take a value, so it isn't read as
    # the name.
    $takesValue = @('Value', 'Description', 'Option', 'Scope', 'Visibility', 'Include', 'Exclude', 'FileName', 'BaseDirectory', 'UICulture', 'SupportedCommand',
        'ErrorAction', 'WarningAction', 'InformationAction', 'ProgressAction', 'OutBuffer', 'ea', 'wa', 'infa', 'proga', 'ob')
    $expect = ''            # what the next bare element is: a parameter's 'name', its 'value', or '' for neither
    $positionalDone = $false
    foreach ($element in ($Command.CommandElements | Select-Object -Skip 1)) {
        $value = $element
        if ($element -is [System.Management.Automation.Language.CommandParameterAst]) {
            $parameter = $element.ParameterName
            $kind = ''
            # Shortened names too (-ErrorVar), as PowerShell takes them.
            if ($parameter -in $fillerAliases -or ($parameter.Length -ge 4 -and @($fillers -like ($parameter + '*')).Count -gt 0)) { $kind = 'name' }
            elseif ($namesFirst -and 'Name' -like ($parameter + '*')) { $kind = 'name'; $positionalDone = $true }
            elseif (@($takesValue -like ($parameter + '*')).Count -gt 0) { $kind = 'value' }
            $expect = ''
            if ($null -eq $element.Argument) { $expect = $kind; continue }
            $value = $element.Argument
        } else {
            $kind = $expect
            $expect = ''
            if ($kind -eq '' -and $namesFirst -and -not $positionalDone) { $kind = 'name'; $positionalDone = $true }
        }
        if ($kind -ne 'name') { continue }
        $items = @($value)
        if ($value -is [System.Management.Automation.Language.ArrayLiteralAst]) { $items = @($value.Elements) }
        foreach ($item in $items) {
            if ($item -is [System.Management.Automation.Language.StringConstantExpressionAst]) { $item.Value.TrimStart('+') -replace '^(global|script|local|private):', '' }
        }
    }
}

function Get-PkUndeclaredVariable {
    # The variables a worker reads but never declares or assigns (order
    # ignored), as VariableExpressionAsts. $global: and drive-qualified ones are
    # left out.
    param([System.Management.Automation.Language.Ast]$Ast)
    $declared = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $reads = [System.Collections.Generic.List[object]]::new()
    $targets = [System.Collections.Generic.Stack[object]]::new()
    foreach ($node in $Ast.FindAll({ $true }, $true)) {
        switch ($node.GetType().Name) {
            'VariableExpressionAst'   { $reads.Add($node) }
            'ParameterAst'            { $targets.Push($node.Name) }
            'AssignmentStatementAst'  { $targets.Push($node.Left) }
            'ForEachStatementAst'     { $targets.Push($node.Variable) }
            'DataStatementAst'        { if ($node.Variable) { $null = $declared.Add($node.Variable) } }
            'UnaryExpressionAst'      { if ([string]$node.TokenKind -match '^(Prefix|Postfix)?(PlusPlus|MinusMinus)$') { $targets.Push($node.Child) } }
            'ConvertExpressionAst'    { if ($node.Type.TypeName.FullName -eq 'ref') { $targets.Push($node.Child) } }
            'CommandAst'              { foreach ($name in (Get-PkCommandVariable -Command $node)) { $null = $declared.Add($name) } }
        }
        # An assignment's target, unwrapped: [int]$x, ($x) and $x, $y. Not
        # $x.Key or $x[0], which read $x.
        while ($targets.Count -gt 0) {
            $target = $targets.Pop()
            if ($target -is [System.Management.Automation.Language.VariableExpressionAst]) { $null = $declared.Add(($target.VariablePath.UserPath -replace '^(global|script|local|private|variable):', '')) }
            elseif ($target -is [System.Management.Automation.Language.AttributedExpressionAst]) { $targets.Push($target.Child) }   # [int]$x too: a convert is one of these
            elseif ($target -is [System.Management.Automation.Language.ArrayLiteralAst]) { foreach ($element in $target.Elements) { $targets.Push($element) } }
            elseif ($target -is [System.Management.Automation.Language.CommandExpressionAst]) { $targets.Push($target.Expression) }
            elseif ($target -is [System.Management.Automation.Language.PipelineAst] -and $target.PipelineElements.Count -eq 1) { $targets.Push($target.PipelineElements[0]) }
            elseif ($target -is [System.Management.Automation.Language.ParenExpressionAst]) { $targets.Push($target.Pipeline) }
        }
    }
    $predefined = Get-PkPredefinedVariable
    foreach ($read in $reads) {
        $path = $read.VariablePath
        if ($path.IsDriveQualified -or $path.IsGlobal -or $path.UserPath -like 'variable:*') { continue }   # PowerShell doesn't count Variable: as a drive there
        $name = $path.UserPath -replace '^(script|local|private):', ''
        if (-not $declared.Contains($name) -and -not $predefined.Contains($name)) { $read }
    }
}

function Get-PkUnwrappedExpression {
    # What's left of an expression without the parentheses, [scriptblock] casts
    # and .GetNewClosure() calls around it, for finding a scriptblock inside.
    param($Ast)
    while ($true) {
        if ($Ast -is [System.Management.Automation.Language.ParenExpressionAst]) { $Ast = $Ast.Pipeline; continue }
        if ($Ast -is [System.Management.Automation.Language.PipelineAst] -and $Ast.PipelineElements.Count -eq 1) { $Ast = $Ast.PipelineElements[0]; continue }
        if ($Ast -is [System.Management.Automation.Language.CommandExpressionAst]) { $Ast = $Ast.Expression; continue }
        if ($Ast -is [System.Management.Automation.Language.ConvertExpressionAst] -and $Ast.Type.TypeName.Name -match '^(System\.Management\.Automation\.)?scriptblock$') { $Ast = $Ast.Child; continue }
        if ($Ast -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and [string]$Ast.Member.Extent.Text -eq 'GetNewClosure') { $Ast = $Ast.Expression; continue }
        return $Ast
    }
}

function Get-PkPassedScriptBlock {
    # What an argument passes to .NET, if it's a scriptblock or a variable in
    # $Variables (names assigned one), as text for a message; else $null.
    param($Ast, [System.Collections.Generic.HashSet[string]]$Variables)
    $Ast = Get-PkUnwrappedExpression -Ast $Ast
    if ($Ast -is [System.Management.Automation.Language.ScriptBlockExpressionAst]) { return 'a scriptblock' }
    if ($Ast -is [System.Management.Automation.Language.VariableExpressionAst] -and $Variables.Contains($Ast.VariablePath.UserPath)) {
        return ("the scriptblock in `$" + $Ast.VariablePath.UserPath)
    }
    return $null
}

function Get-PkNewObjectArgument {
    # The expressions a New-Object call may pass to a constructor, one per
    # element of its argument list. An element that's a list itself isn't
    # opened: the constructor gets it whole. -Property's value isn't one.
    param([System.Management.Automation.Language.CommandAst]$Command)
    $isProperty = $false
    foreach ($element in ($Command.CommandElements | Select-Object -Skip 1)) {
        $value = $element
        if ($element -is [System.Management.Automation.Language.CommandParameterAst]) {
            $isProperty = 'Property' -like ($element.ParameterName + '*')
            if ($null -eq $element.Argument) { continue }
            $value = $element.Argument
        }
        if ($isProperty) { $isProperty = $false; continue }
        # @(a, b), @(a; b) and @(@(a, b)) are all the list a, b.
        $left = [System.Collections.Generic.Stack[object]]::new()
        $left.Push($value)
        while ($left.Count -gt 0) {
            $ast = Get-PkUnwrappedExpression -Ast $left.Pop()
            if ($ast -is [System.Management.Automation.Language.ArrayExpressionAst]) { foreach ($item in $ast.SubExpression.Statements) { $left.Push($item) } }
            elseif ($ast -is [System.Management.Automation.Language.ArrayLiteralAst]) { $ast.Elements }
            else { $ast }
        }
    }
}

function Test-PkWorkerSafety {
    # .SYNOPSIS
    # Checks worker code against the worker rules without running it.
    # .DESCRIPTION
    # Invoke-PkRunspaceBatch runs this check itself; call it directly from your own
    # tests. Each finding has a Rule:
    #   MissingFunction  the worker calls a function of yours that isn't shared,
    #                    or one by its module's name (MyModule\Get-Thing) when a
    #                    worker can't load that module by name
    #   SharedFilter     a filter is shared: in a worker it would run once, after
    #                    its input, instead of once per item
    #   ScriptVariable   a shared function, or a nested block or function in the
    #                    worker, uses $script:
    #   DelegateCast     a scriptblock is cast to a .NET delegate, or passed into
    #                    a .NET method or constructor (New-Object's included) that
    #                    turns it into one
    #   UndeclaredVariable  the worker reads a variable it never declares or
    #                    assigns: your script's variables, and what
    #                    .GetNewClosure() captured, don't reach a worker
    # Put "# pk:ignore" on a line to accept a finding there. Commands run through a
    # variable (& $cmd) aren't seen. Variables count as assigned wherever in the
    # worker that happens, and $global: ones aren't checked. When the code runs
    # Import-Module or dot-sources a file, calls to modules' functions aren't
    # flagged, since it may have loaded them.
    # .PARAMETER WorkerScript
    # The worker scriptblock.
    # .PARAMETER SharedFunctionNames
    # The functions you'd pass to -SharedFunctionNames.
    # .OUTPUTS
    # A list of findings (empty when clean), each an object with Rule, Where, Line
    # and Text.

    # Scriptblocks handed to a worker as job values are refused separately,
    # by Invoke-PkRunspaceBatch (see Get-PkScriptBlockJobKey).
    param(
        [Parameter(Mandatory)]
        [scriptblock]$WorkerScript,
        [string[]]$SharedFunctionNames = @()
    )
    # Your functions are looked up where you called this from.
    return ,(Test-PkWorkerSafetyCore -WorkerScript $WorkerScript -SharedFunctionNames $SharedFunctionNames -SessionState $PSCmdlet.SessionState)
}

function Test-PkWorkerSafetyCore {
    # Test-PkWorkerSafety's body. -SessionState is the caller's, for finding
    # their functions (Invoke-PkRunspaceBatch passes its own caller's).
    param(
        [Parameter(Mandatory)][scriptblock]$WorkerScript,
        [string[]]$SharedFunctionNames = @(),
        [Parameter(Mandatory)][System.Management.Automation.SessionState]$SessionState
    )

    $findings = [System.Collections.Generic.List[object]]::new()
    $kitNames = [System.Collections.Generic.HashSet[string]]::new([string[]]@(Get-PkWorkerSafeFunctionName), [System.StringComparer]::OrdinalIgnoreCase)
    $listed   = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($n in $kitNames)            { $null = $listed.Add($n) }
    foreach ($n in $SharedFunctionNames) { $null = $listed.Add($n) }

    # What to check: the worker body, plus every shared function of yours.
    $targets = [System.Collections.Generic.List[hashtable]]::new()
    $targets.Add(@{ Where = 'worker script'; Ast = $WorkerScript.Ast; IsWorkerBody = $true })
    $callerFns = Get-PkCallerFunction -SessionState $SessionState -Name @($SharedFunctionNames | Where-Object { -not $kitNames.Contains($_) })
    foreach ($n in $SharedFunctionNames) {
        if ($kitNames.Contains($n)) { continue }
        $fn = $callerFns[$n]
        if ($null -eq $fn) {
            $findings.Add([pscustomobject][ordered]@{ Rule = 'MissingFunction'; Where = '-SharedFunctionNames'; Line = 0; Text = ("-SharedFunctionNames lists '" + $n + "', which is not a defined function") })
            continue
        }
        $fnAst = $fn.ScriptBlock.Ast
        $targets.Add(@{ Where = ("function " + $n); Ast = $fnAst; IsWorkerBody = $false })
        # Workers get a function's text, not that it's a filter. One with its own
        # process { } block works as a function too.
        if ($fnAst -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $fnAst.IsFilter -and $null -ne $fnAst.Body.ProcessBlock -and $fnAst.Body.ProcessBlock.Unnamed -and $fnAst.Extent.StartScriptPosition.Line -notmatch '#\s*pk:ignore') {
            $findings.Add([pscustomobject][ordered]@{ Rule = 'SharedFilter'; Where = '-SharedFunctionNames'; Line = $fnAst.Extent.StartLineNumber
                             Text = ("-SharedFunctionNames lists '" + $n + "', which is a filter: in a worker it would run once, after its input, instead of once per item - write it as a function with a process { } block") })
        }
    }

    # Every command name the code calls, resolved in the caller's session in
    # one lookup rather than one per name.
    $cmdNames = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    # Code that imports a module, or dot-sources a file that may, can call what
    # that module exports: such calls aren't flagged then.
    $loadsModules = $false
    foreach ($t in $targets) {
        foreach ($c in $t.Ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true)) {
            $cmdName = $c.GetCommandName()
            if ($cmdName) { $null = $cmdNames.Add($cmdName) }
            if ($c.InvocationOperator -eq [System.Management.Automation.Language.TokenKind]::Dot -or ([string]$cmdName -replace '^.*\\', '') -in @('Import-Module', 'ipmo', 'New-Module', 'nmo')) { $loadsModules = $true }
        }
    }
    $resolvedFns = Get-PkCallerFunction -SessionState $SessionState -Name @($cmdNames) -FollowAlias
    $moduleFns = Get-PkCallerModuleFunction -SessionState $SessionState -Name @($cmdNames)
    $kindCache = @{}
    foreach ($t in $targets) {
        $ast = $t.Ast

        foreach ($c in $ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true)) {
            $cmdName = $c.GetCommandName()
            if (-not $cmdName) { continue }
            if ($c.Extent.StartScriptPosition.Line -match '#\s*pk:ignore') { continue }
            # MyModule\Get-Thing: sharing Get-Thing doesn't help, since a worker
            # still looks for the module.
            $moduleFn = $moduleFns[$cmdName]
            if ($null -ne $moduleFn) {
                if ($loadsModules -or (Test-PkModuleFound -Name $moduleFn.Module)) { continue }
                $remedy = "put the module on `$env:PSModulePath, or list '" + $moduleFn.Function + "' in -SharedFunctionNames and call it without the module's name"
                if ($listed.Contains($moduleFn.Function)) { $remedy = "call it without the module's name: '" + $moduleFn.Function + "'" }
                $findings.Add([pscustomobject][ordered]@{ Rule = 'MissingFunction'; Where = $t.Where; Line = $c.Extent.StartLineNumber
                                 Text = ($t.Where + " (line " + $c.Extent.StartLineNumber + ") calls '" + $cmdName + "', but a worker can't load the module '" + $moduleFn.Module + "' by name - " + $remedy) })
                continue
            }
            if (-not $kindCache.ContainsKey($cmdName)) {
                $fnForKind = $resolvedFns[$cmdName]
                if ($null -eq $fnForKind) {
                    # One of the kit's private helpers: invisible to the caller,
                    # but a worker can't run it unless it's worker-safe either.
                    $ownFn = Get-Item -LiteralPath ('Function:' + $cmdName) -ErrorAction SilentlyContinue
                    if ($null -ne $ownFn -and $ownFn.ModuleName -eq 'ParallelKit') { $fnForKind = $ownFn }
                }
                $kindCache[$cmdName] = Get-PkCommandKind -Fn $fnForKind
            }
            $kind = $kindCache[$cmdName]
            if ($kind -eq 'Function' -and -not $listed.Contains($cmdName)) {
                $findings.Add([pscustomobject][ordered]@{ Rule = 'MissingFunction'; Where = $t.Where; Line = $c.Extent.StartLineNumber
                                 Text = ($t.Where + " (line " + $c.Extent.StartLineNumber + ") calls '" + $cmdName + "', which is not in -SharedFunctionNames") })
            } elseif ($kind -eq 'UnloadableModuleFunction' -and -not $loadsModules -and -not $listed.Contains($cmdName)) {
                $findings.Add([pscustomobject][ordered]@{ Rule = 'MissingFunction'; Where = $t.Where; Line = $c.Extent.StartLineNumber
                                 Text = ($t.Where + " (line " + $c.Extent.StartLineNumber + ") calls '" + $cmdName + "', from a module a worker can't load by name (imported by path?) - put the module on `$env:PSModulePath, or list the function in -SharedFunctionNames") })
            }
        }

        # $script: - anywhere in a shared function; only inside NESTED
        # scriptblocks of the worker body (its own top level is fine).
        $scriptVarScopes = [System.Collections.Generic.List[object]]::new()
        if ($t.IsWorkerBody) {
            foreach ($nested in $ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.ScriptBlockExpressionAst] }, $true)) { $scriptVarScopes.Add($nested) }
            # A function defined inside the worker is like a shared one: called
            # from a closure, its $script: can read as empty. The worker itself,
            # given as ${function:Name}, isn't one of these.
            foreach ($innerFn in $ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true)) {
                if (-not [object]::ReferenceEquals($innerFn, $ast)) { $scriptVarScopes.Add($innerFn.Body) }
            }
        } else {
            $scriptVarScopes.Add($ast)
        }
        $seenRefs = [System.Collections.Generic.HashSet[int]]::new()
        foreach ($scopeAst in $scriptVarScopes) {
            foreach ($ref in $scopeAst.FindAll({ param($node) $node -is [System.Management.Automation.Language.VariableExpressionAst] -and $node.VariablePath.IsScript }, $true)) {
                if (-not $seenRefs.Add($ref.Extent.StartOffset)) { continue }
                if ($ref.Extent.StartScriptPosition.Line -match '#\s*pk:ignore') { continue }
                $findings.Add([pscustomobject][ordered]@{ Rule = 'ScriptVariable'; Where = $t.Where; Line = $ref.Extent.StartLineNumber
                                 Text = ($t.Where + " (line " + $ref.Extent.StartLineNumber + ") uses `$" + $ref.VariablePath.UserPath + " - it can silently read as empty in a worker") })
            }
        }

        # Not shared functions. Each name once, at its first line without
        # pk:ignore.
        if ($t.IsWorkerBody) {
            $closureNote = ""
            if ($null -ne $WorkerScript.Module -and $WorkerScript.Module.Name -like '__DynamicModule_*') { $closureNote = ".GetNewClosure() doesn't carry variables into a worker: " }
            $seenNames = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
            foreach ($ref in (Get-PkUndeclaredVariable -Ast $ast)) {
                if ($seenRefs.Contains($ref.Extent.StartOffset)) { continue }
                if ($ref.Extent.StartScriptPosition.Line -match '#\s*pk:ignore') { continue }
                if (-not $seenNames.Add($ref.VariablePath.UserPath)) { continue }
                $findings.Add([pscustomobject][ordered]@{ Rule = 'UndeclaredVariable'; Where = $t.Where; Line = $ref.Extent.StartLineNumber
                                 Text = ($t.Where + " (line " + $ref.Extent.StartLineNumber + ") reads `$" + $ref.VariablePath.UserPath + ", which it never declares or assigns, so it's empty in a worker - " + $closureNote + "pass it as a job value, or add '# pk:ignore' if something the worker runs sets it") })
            }
        }

        foreach ($cv in $ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.ConvertExpressionAst] }, $true)) {
            if ($cv.Type.TypeName.Name -notmatch '^(System\.)?(Func|Action|Predicate|Comparison|Converter)(\[|`|$)') { continue }
            if ($cv.Extent.StartScriptPosition.Line -match '#\s*pk:ignore') { continue }
            $findings.Add([pscustomobject][ordered]@{ Rule = 'DelegateCast'; Where = $t.Where; Line = $cv.Extent.StartLineNumber
                             Text = ($t.Where + " (line " + $cv.Extent.StartLineNumber + ") casts a scriptblock to the delegate [" + $cv.Type.TypeName.Name + "] - this can hang or crash a worker") })
        }

        # A scriptblock, or a variable assigned one anywhere here (matched by
        # name, not by tracking data flow), passed to a .NET method or
        # constructor becomes a delegate. Storage methods (Add, Enqueue, ...)
        # make no delegate and aren't flagged.
        $storageMethods = @('Add', 'AddRange', 'Insert', 'Enqueue', 'Push', 'TryAdd', 'Contains', 'Remove', 'IndexOf', 'set_Item')
        $scriptBlockVars = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        foreach ($assign in $ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.AssignmentStatementAst] }, $true)) {
            $target = $assign.Left
            if ($target -is [System.Management.Automation.Language.ConvertExpressionAst]) { $target = $target.Child }
            if ($target -isnot [System.Management.Automation.Language.VariableExpressionAst]) { continue }
            $rhs = Get-PkUnwrappedExpression -Ast $assign.Right
            if ($rhs -is [System.Management.Automation.Language.ScriptBlockExpressionAst]) { $null = $scriptBlockVars.Add($target.VariablePath.UserPath) }
        }
        foreach ($call in $ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.InvokeMemberExpressionAst] }, $true)) {
            if ($null -eq $call.Arguments) { continue }
            $memberName = [string]$call.Member.Extent.Text
            if ($memberName -in @('ForEach', 'Where')) { continue }
            if ($memberName -in $storageMethods) { continue }
            $passed = $null
            foreach ($argument in $call.Arguments) {
                $found = Get-PkPassedScriptBlock -Ast $argument -Variables $scriptBlockVars
                if ($null -ne $found) { $passed = $found }
            }
            if ($null -eq $passed) { continue }
            if ($call.Extent.StartScriptPosition.Line -match '#\s*pk:ignore') { continue }
            $findings.Add([pscustomobject][ordered]@{ Rule = 'DelegateCast'; Where = $t.Where; Line = $call.Extent.StartLineNumber
                             Text = ($t.Where + " (line " + $call.Extent.StartLineNumber + ") passes " + $passed + " to ." + $memberName + "() - .NET turns it into a delegate, which can hang or crash a worker (add '# pk:ignore' if this method really takes a scriptblock)") })
        }
        # New-Object passes its arguments to a constructor, like ::new() above.
        foreach ($c in $ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true)) {
            if (([string]$c.GetCommandName() -replace '^.*\\', '') -ne 'New-Object') { continue }
            $passed = $null
            foreach ($argument in (Get-PkNewObjectArgument -Command $c)) {
                $found = Get-PkPassedScriptBlock -Ast $argument -Variables $scriptBlockVars
                if ($null -ne $found) { $passed = $found }
            }
            if ($null -eq $passed) { continue }
            if ($c.Extent.StartScriptPosition.Line -match '#\s*pk:ignore') { continue }
            $findings.Add([pscustomobject][ordered]@{ Rule = 'DelegateCast'; Where = $t.Where; Line = $c.Extent.StartLineNumber
                             Text = ($t.Where + " (line " + $c.Extent.StartLineNumber + ") passes " + $passed + " to New-Object - .NET turns it into a delegate, which can hang or crash a worker (add '# pk:ignore' if this type really takes a scriptblock)") })
        }
    }

    return ,$findings
}

# ==============================================================================
#  Public functions (the ones README.md documents)
# ==============================================================================

# Dot-sourcing imports these globally, so callbacks can call them. Keep in step
# with the harness's $publicFunctions; the module's manifest is made from this
# list.
Export-ModuleMember -Function @(
    'Set-PkMessageHandler', 'Write-PkMessage', 'Initialize-ParallelKit', 'Register-PkCancellationSource',
    'Unregister-PkCancellationSource', 'Reset-PkAbortState', 'Request-PkAbort', 'Test-PkAbortSignal', 'Test-PkCancelRequested',
    'Get-PkAbortTriggerLabel', 'Invoke-PkRun', 'ConvertTo-PkArgumentString', 'Start-PkProcess', 'Stop-PkProcessTree',
    'Wait-PkProcess', 'Complete-PkProcess', 'Invoke-PkProcessWithTimeout', 'Invoke-PkProcessDispatch', 'Invoke-PkProcessBatch',
    'Invoke-PkRunspaceBatch', 'Test-PkWorkerSafety')

} | Import-Module -Global
