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

// Reads one of a program's output streams to its end, in chunks, so what has
// arrived can be taken at any time (Snapshot): something the program started
// can hold the stream open long after it exits. The first snapshot taken
// before the end is the stream's text from then on, and the task's result;
// without one, the result is the whole text. The read goes on to the end
// either way, dropping what it no longer needs, so nothing that writes to the
// stream blocks on a full pipe. The reader is closed there.
//
// No text ends in half a character: the decoder carries one split across two
// reads over to the next, and a snapshot leaves out a surrogate pair's first
// half whose second hasn't arrived. With a cap (maxChars), only the first half
// and the last half of a longer stream are kept, never split inside a pair,
// and DroppedChars counts the rest.
//
// Each read has a thread of its own (LongRunning), not a pool thread: it
// blocks until every holder of the stream's write end has let go (at the
// latest when PowerShell exits: they're in the Job Object). Leftover programs
// holding their output would otherwise use up the pool, and a new program's
// reads would wait for it to grow and hit their stream timeout.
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
        // The cap's tail: the last chars read, a ring once it's full. It
        // grows with the output, so a cap costs nothing until output reaches
        // it. _tailCap is 0 with no cap. A head that turns away a pair's
        // first half gives the tail its slot, before the tail is allocated,
        // so output that fits the cap is kept whole.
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

    // Harness only: n >= 0 makes the Run after the next n throw, as one whose
    // thread can't be created would; -1, the default, is off. With
    // TestFailRunDelayMs above 0, that Run waits that long before throwing, so
    // a program that ends at once has exited by then.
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

// A Windows Job Object with KILL_ON_JOB_CLOSE: every child process assigned
// to it dies when this process exits for ANY reason, force-kill included.
// Each program the kit starts also gets a job of its own (its tree job),
// nested in that one, so the program and everything it started can be
// killed at once (KillTree), including a child whose parent has already
// exited, which taskkill /T can't find.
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

    // Harness only: start programs without a tree job, to test the taskkill
    // path; or have TryStart's first CreateProcess, with the tree job, count
    // as refused, to test its retry without one. TestFailTerminate makes
    // KillTree's TerminateJobObject count as refused, leaving the tree running.
    public static bool TestNoTreeJob = false;
    public static bool TestRefuseTreeJob = false;
    public static bool TestFailTerminate = false;

    private static void AddTree(Process process, IntPtr treeJob)
    {
        try { _treeJobs.Add(process, new TreeJob(treeJob)); }
        catch (ArgumentException) { CloseHandle(treeJob); }   // already has one: a second Assign of the same Process
    }

    // Kills every process in the program's tree job. False if it has none,
    // or Windows refused: Stop-PkProcessTree then uses taskkill. The job stays open
    // until ReleaseTree (Complete-PkProcess, or the kit's own kill paths) or
    // garbage collection, so a second KillTree, as -KillTreeOnExit makes
    // after a time-limit kill or a force-stop, ends an empty job and succeeds.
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

    // Never throws: a failed assignment only loses the force-kill cleanup
    // for that one process. Once it's in the kit's job, it also gets a tree
    // job (Windows nests it); without one, a kill uses taskkill. reason says
    // why it failed ("Win32 error 5", or what was thrown), null when it
    // worked. Per call: LastError is shared, and another thread's start can
    // change it before the caller reads it.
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
    //
    // Process.Start can only be followed by Assign, so a program that starts a
    // child straight away (cmd /c tool.exe) can do so before it's in the job,
    // and that child survives a force-kill. TryStart has Windows put the
    // program in the job as it creates it (PROC_THREAD_ATTRIBUTE_JOB_LIST,
    // Windows 10 / Server 2016+), so its children join too.
    //
    // Everything else copies Process.Start with UseShellExecute = false:
    // command line, Windows' own search for a bare name, CREATE_NO_WINDOW,
    // redirected stdout/stderr, and the default encoding. stdin is NUL, or
    // PowerShell's own as Process.Start passes it.
    //
    // The pipe ends the child writes to must be inheritable while it's
    // created, and a plain Process.Start elsewhere in PowerShell inherits
    // every inheritable handle: it would hold our output open until it exits.
    // .NET's own start lock keeps those apart, so TryStart takes it (found by
    // reflection) and returns null, for Process.Start plus Assign, when it
    // isn't there in a form it knows. The handle list keeps our child from
    // inheriting anyone else's handles.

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

    // .NET's process-start lock: a plain object (5.1, 7.6) is held with
    // Monitor; a System.Threading.Lock (where newer .NET is moving its locks)
    // through its own Enter/Exit, by reflection since 5.1 has no such type.
    // Monitor on a Lock wouldn't keep out its Enter, hence the type check.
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

    // How programs start here, for Initialize-ParallelKit: "CreatedInJob"
    // (TryStart), "AddedToJob" (Process.Start, then the job: no usable start
    // lock, or the harness switch), or "NoJob" (the job couldn't be set up,
    // so nothing is cleaned up on a kill). A single start can still fall back
    // from CreatedInJob when its setup fails; that warns.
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
    // The same, once each, for a Job Object that couldn't be set up when
    // first needed, for a running program Windows wouldn't add to it, for
    // -KillTreeOnExit on a program without a tree job, and for a tree job
    // Windows wouldn't end (after a kill, or for -KillTreeOnExit).
    private static int _initWarned = 0, _assignWarned = 0, _noTreeWarned = 0, _killTreeWarned = 0;
    public static bool ClaimInitWarning() { return Interlocked.Exchange(ref _initWarned, 1) == 0; }
    public static bool ClaimAssignWarning() { return Interlocked.Exchange(ref _assignWarned, 1) == 0; }
    public static bool ClaimNoTreeWarning() { return Interlocked.Exchange(ref _noTreeWarned, 1) == 0; }
    public static bool ClaimKillTreeWarning() { return Interlocked.Exchange(ref _killTreeWarned, 1) == 0; }
    public static void TestResetJobWarnings() { Interlocked.Exchange(ref _initWarned, 0); Interlocked.Exchange(ref _assignWarned, 0); Interlocked.Exchange(ref _noTreeWarned, 0); Interlocked.Exchange(ref _killTreeWarned, 0); }

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern uint GetShortPathName(string lpszLongPath, StringBuilder lpszShortPath, uint cchBuffer);

    // The 8.3 short form of a full path, or null when it has none that differs:
    // the path doesn't exist, isn't rooted, or the volume doesn't make short
    // names. Asked with the \\?\ prefix, which works past 260 characters on
    // both runtimes (without it, PowerShell 7 fails there); the answer comes
    // back without it, since CreateProcess refuses a prefixed program path.
    public static string GetShortPath(string path)
    {
        if (string.IsNullOrEmpty(path)) { return null; }
        // .NET Framework throws here on characters like " and |; it's asked
        // after a start has failed, and mustn't replace that error.
        try { if (!Path.IsPathRooted(path)) { return null; } }
        catch (ArgumentException) { return null; }
        string full = path.Replace('/', '\\');
        if (!full.StartsWith(@"\\?\", StringComparison.Ordinal))
        {
            if (full.StartsWith(@"\\", StringComparison.Ordinal)) { full = @"\\?\UNC\" + full.Substring(2); }
            else if (full.Length > 1 && full[1] == ':' && full.Length > 2 && full[2] == '\\') { full = @"\\?\" + full; }
            else { return null; }   // \folder or C:folder: relative to a current drive or folder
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
        if (string.Equals(s, path, StringComparison.OrdinalIgnoreCase)) { return null; }
        return s;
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

    // Starts the program in the job, or returns null when it can't do that
    // safely: the caller then uses Process.Start and Assign. fallbackReason
    // says why, for the caller's one-time warning; it stays null where no
    // warning is due (no job, which has its own; the harness switch). Throws
    // Win32Exception when Windows refuses to create the program, as
    // Process.Start does. encoding null: the console's output code page.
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

                    // NUL, so a program that reads its input gets the end of it
                    // at once. Or, asked for, PowerShell's own as Process.Start
                    // passes it: listed only if inheritable, the only case the
                    // child could use it.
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
                    // Once more without the tree job, in case that's what Windows
                    // refused (nesting it): the program still starts, and a kill
                    // then uses taskkill. A program that can't start at all fails
                    // again, with its own error.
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
