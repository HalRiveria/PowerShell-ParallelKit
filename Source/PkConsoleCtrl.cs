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

    // Ctrl+C presses: the first starts the abort, the next skips the drain
    // (force-stops running jobs now), the one after that is let through to
    // PowerShell, which stops the script. A press within SkipDebounceMs of
    // the last counted one is a double tap or key repeat, and is ignored.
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
            // An abort is already under way (this press, Request-PkAbort or a
            // close). A press that follows a counted one too closely is ignored.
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
    public const int TypesVersion = 16;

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
