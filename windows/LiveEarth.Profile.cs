using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;

namespace LiveEarth.Profile
{
    public sealed class ProcessStats
    {
        public int ProcessId { get; set; }
        public string ImagePath { get; set; }
        public string ImageName { get; set; }
        public double UserSeconds { get; set; }
        public double KernelSeconds { get; set; }
        public double TotalCpuSeconds { get { return UserSeconds + KernelSeconds; } }
        public ulong PeakWorkingSetBytes { get; set; }
        public uint PageFaultCount { get; set; }
        public ulong ReadOperationCount { get; set; }
        public ulong WriteOperationCount { get; set; }
        public ulong OtherOperationCount { get; set; }
        public ulong ReadTransferBytes { get; set; }
        public ulong WriteTransferBytes { get; set; }
        public ulong OtherTransferBytes { get; set; }
        public bool SnapshotSucceeded { get; set; }
    }

    public sealed class JobStats
    {
        public double UserSeconds { get; set; }
        public double KernelSeconds { get; set; }
        public double TotalCpuSeconds { get { return UserSeconds + KernelSeconds; } }
        public uint PageFaultCount { get; set; }
        public ulong ReadOperationCount { get; set; }
        public ulong WriteOperationCount { get; set; }
        public ulong OtherOperationCount { get; set; }
        public ulong ReadTransferBytes { get; set; }
        public ulong WriteTransferBytes { get; set; }
        public ulong OtherTransferBytes { get; set; }
        public ulong PeakProcessMemoryBytes { get; set; }
        public ulong PeakJobMemoryBytes { get; set; }
        public uint TotalProcesses { get; set; }
        public uint ActiveProcesses { get; set; }
        public uint TotalTerminatedProcesses { get; set; }
        public ProcessStats[] Processes { get; set; }
    }

    public sealed class JobProfiler : IDisposable
    {
        private const int JobObjectAssociateCompletionPortInformation = 7;
        private const int JobObjectBasicAndIoAccountingInformation = 8;
        private const int JobObjectExtendedLimitInformation = 9;

        private const uint JOB_OBJECT_MSG_END_OF_JOB_TIME = 1;
        private const uint JOB_OBJECT_MSG_END_OF_PROCESS_TIME = 2;
        private const uint JOB_OBJECT_MSG_ACTIVE_PROCESS_LIMIT = 3;
        private const uint JOB_OBJECT_MSG_ACTIVE_PROCESS_ZERO = 4;
        private const uint JOB_OBJECT_MSG_NEW_PROCESS = 6;
        private const uint JOB_OBJECT_MSG_EXIT_PROCESS = 7;
        private const uint JOB_OBJECT_MSG_ABNORMAL_EXIT_PROCESS = 8;

        private const uint PROCESS_QUERY_INFORMATION = 0x0400;
        private const uint PROCESS_QUERY_LIMITED_INFORMATION = 0x1000;
        private const uint PROCESS_VM_READ = 0x0010;
        private const uint SYNCHRONIZE = 0x00100000;

        private const uint WAIT_TIMEOUT = 258;

        private IntPtr _job = IntPtr.Zero;
        private IntPtr _completionPort = IntPtr.Zero;
        private Thread _monitorThread;
        private volatile bool _stopping;
        private readonly object _gate = new object();
        private readonly Dictionary<int, TrackedProcess> _tracked = new Dictionary<int, TrackedProcess>();

        private JOBOBJECT_BASIC_AND_IO_ACCOUNTING_INFORMATION _baseline;
        private bool _baselineValid;

        private sealed class TrackedProcess
        {
            public int Pid;
            public IntPtr Handle;
            public string ImagePath;
            public ProcessStats FinalStats;
        }

        public JobProfiler()
        {
            _job = CreateJobObject(IntPtr.Zero, null);
            if (_job == IntPtr.Zero)
                throw new Win32Exception(Marshal.GetLastWin32Error(), "CreateJobObject failed.");

            _completionPort = CreateIoCompletionPort(new IntPtr(-1), IntPtr.Zero, UIntPtr.Zero, 1);
            if (_completionPort == IntPtr.Zero)
                throw new Win32Exception(Marshal.GetLastWin32Error(), "CreateIoCompletionPort failed.");

            JOBOBJECT_ASSOCIATE_COMPLETION_PORT assoc = new JOBOBJECT_ASSOCIATE_COMPLETION_PORT();
            assoc.CompletionKey = new IntPtr(0x4C455052); // "LEPR"
            assoc.CompletionPort = _completionPort;

            if (!SetInformationJobObject(
                    _job,
                    JobObjectAssociateCompletionPortInformation,
                    ref assoc,
                    (uint)Marshal.SizeOf(typeof(JOBOBJECT_ASSOCIATE_COMPLETION_PORT))))
            {
                throw new Win32Exception(Marshal.GetLastWin32Error(),
                    "SetInformationJobObject(JobObjectAssociateCompletionPortInformation) failed.");
            }

            _monitorThread = new Thread(MonitorLoop);
            _monitorThread.IsBackground = true;
            _monitorThread.Name = "LiveEarth Job Profiler";
            _monitorThread.Start();
        }

        public void AssignProcess(IntPtr processHandle)
        {
            if (!AssignProcessToJobObject(_job, processHandle))
                throw new Win32Exception(Marshal.GetLastWin32Error(), "AssignProcessToJobObject failed.");
        }

        public void MarkBaseline()
        {
            JOBOBJECT_BASIC_AND_IO_ACCOUNTING_INFORMATION current;
            QueryBasicAndIo(out current);
            _baseline = current;
            _baselineValid = true;
        }

        public JobStats GetStats()
        {
            // Give the completion-port monitor a very small opportunity to consume
            // the final EXIT_PROCESS notification.  The retained handles are also
            // snapshotted below, so correctness does not depend on this delay.
            Thread.Sleep(5);

            JOBOBJECT_BASIC_AND_IO_ACCOUNTING_INFORMATION current;
            QueryBasicAndIo(out current);

            JOBOBJECT_EXTENDED_LIMIT_INFORMATION extended;
            QueryExtended(out extended);

            var result = new JobStats();

            long baseUser = _baselineValid ? _baseline.BasicInfo.TotalUserTime : 0;
            long baseKernel = _baselineValid ? _baseline.BasicInfo.TotalKernelTime : 0;
            uint baseFaults = _baselineValid ? _baseline.BasicInfo.TotalPageFaultCount : 0;

            result.UserSeconds = Math.Max(0, current.BasicInfo.TotalUserTime - baseUser) / 10000000.0;
            result.KernelSeconds = Math.Max(0, current.BasicInfo.TotalKernelTime - baseKernel) / 10000000.0;
            result.PageFaultCount = current.BasicInfo.TotalPageFaultCount >= baseFaults
                ? current.BasicInfo.TotalPageFaultCount - baseFaults
                : 0;

            result.ReadOperationCount = Delta(current.IoInfo.ReadOperationCount,
                _baselineValid ? _baseline.IoInfo.ReadOperationCount : 0);
            result.WriteOperationCount = Delta(current.IoInfo.WriteOperationCount,
                _baselineValid ? _baseline.IoInfo.WriteOperationCount : 0);
            result.OtherOperationCount = Delta(current.IoInfo.OtherOperationCount,
                _baselineValid ? _baseline.IoInfo.OtherOperationCount : 0);

            result.ReadTransferBytes = Delta(current.IoInfo.ReadTransferCount,
                _baselineValid ? _baseline.IoInfo.ReadTransferCount : 0);
            result.WriteTransferBytes = Delta(current.IoInfo.WriteTransferCount,
                _baselineValid ? _baseline.IoInfo.WriteTransferCount : 0);
            result.OtherTransferBytes = Delta(current.IoInfo.OtherTransferCount,
                _baselineValid ? _baseline.IoInfo.OtherTransferCount : 0);

            result.PeakProcessMemoryBytes = ToUInt64(extended.PeakProcessMemoryUsed);
            result.PeakJobMemoryBytes = ToUInt64(extended.PeakJobMemoryUsed);
            result.TotalProcesses = current.BasicInfo.TotalProcesses;
            result.ActiveProcesses = current.BasicInfo.ActiveProcesses;
            result.TotalTerminatedProcesses = current.BasicInfo.TotalTerminatedProcesses;

            var list = new List<ProcessStats>();
            lock (_gate)
            {
                foreach (var kv in _tracked)
                {
                    var tp = kv.Value;
                    ProcessStats snapshot = tp.FinalStats;
                    if (snapshot == null)
                        snapshot = Snapshot(tp);
                    if (snapshot != null)
                        list.Add(snapshot);
                }
            }
            result.Processes = list.ToArray();
            return result;
        }

        private static ulong Delta(ulong current, ulong baseline)
        {
            return current >= baseline ? current - baseline : 0;
        }

        private static ulong ToUInt64(UIntPtr value)
        {
            return UIntPtr.Size == 8 ? value.ToUInt64() : value.ToUInt32();
        }

        private void MonitorLoop()
        {
            while (!_stopping)
            {
                uint message;
                UIntPtr completionKey;
                IntPtr overlapped;

                bool ok = GetQueuedCompletionStatus(
                    _completionPort,
                    out message,
                    out completionKey,
                    out overlapped,
                    100);

                if (!ok)
                {
                    int error = Marshal.GetLastWin32Error();
                    if (error == (int)WAIT_TIMEOUT)
                        continue;
                    if (_stopping)
                        return;
                    continue;
                }

                if (_stopping)
                    return;

                int pid = unchecked((int)overlapped.ToInt64());

                if (message == JOB_OBJECT_MSG_NEW_PROCESS)
                {
                    Track(pid);
                }
                else if (message == JOB_OBJECT_MSG_EXIT_PROCESS ||
                         message == JOB_OBJECT_MSG_ABNORMAL_EXIT_PROCESS)
                {
                    FinalizeTracked(pid);
                }
            }
        }

        private void Track(int pid)
        {
            if (pid <= 0)
                return;

            lock (_gate)
            {
                if (_tracked.ContainsKey(pid))
                    return;
            }

            IntPtr handle = OpenProcess(
                PROCESS_QUERY_INFORMATION |
                PROCESS_QUERY_LIMITED_INFORMATION |
                PROCESS_VM_READ |
                SYNCHRONIZE,
                false,
                pid);

            if (handle == IntPtr.Zero)
            {
                // Retry with the modern minimal rights.  This can help if an
                // executable does not permit VM_READ but still permits queries.
                handle = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION | SYNCHRONIZE, false, pid);
            }

            if (handle == IntPtr.Zero)
                return;

            var tracked = new TrackedProcess();
            tracked.Pid = pid;
            tracked.Handle = handle;
            tracked.ImagePath = QueryImagePath(handle);

            lock (_gate)
            {
                if (_tracked.ContainsKey(pid))
                {
                    CloseHandle(handle);
                    return;
                }
                _tracked.Add(pid, tracked);
            }
        }

        private void FinalizeTracked(int pid)
        {
            lock (_gate)
            {
                TrackedProcess tp;
                if (!_tracked.TryGetValue(pid, out tp))
                    return;
                if (tp.FinalStats == null)
                    tp.FinalStats = Snapshot(tp);
            }
        }

        private static ProcessStats Snapshot(TrackedProcess tp)
        {
            if (tp == null || tp.Handle == IntPtr.Zero)
                return null;

            var stats = new ProcessStats();
            stats.ProcessId = tp.Pid;
            stats.ImagePath = tp.ImagePath ?? "";
            stats.ImageName = String.IsNullOrEmpty(stats.ImagePath)
                ? ("pid-" + tp.Pid.ToString())
                : Path.GetFileName(stats.ImagePath);

            FILETIME create, exit, kernel, user;
            bool timesOk = GetProcessTimes(tp.Handle, out create, out exit, out kernel, out user);
            if (timesOk)
            {
                stats.UserSeconds = FileTimeToInt64(user) / 10000000.0;
                stats.KernelSeconds = FileTimeToInt64(kernel) / 10000000.0;
            }

            IO_COUNTERS io;
            bool ioOk = GetProcessIoCounters(tp.Handle, out io);
            if (ioOk)
            {
                stats.ReadOperationCount = io.ReadOperationCount;
                stats.WriteOperationCount = io.WriteOperationCount;
                stats.OtherOperationCount = io.OtherOperationCount;
                stats.ReadTransferBytes = io.ReadTransferCount;
                stats.WriteTransferBytes = io.WriteTransferCount;
                stats.OtherTransferBytes = io.OtherTransferCount;
            }

            PROCESS_MEMORY_COUNTERS memory = new PROCESS_MEMORY_COUNTERS();
            memory.cb = (uint)Marshal.SizeOf(typeof(PROCESS_MEMORY_COUNTERS));
            bool memOk = GetProcessMemoryInfo(
                tp.Handle,
                out memory,
                memory.cb);

            if (memOk)
            {
                stats.PeakWorkingSetBytes = ToUInt64(memory.PeakWorkingSetSize);
                stats.PageFaultCount = memory.PageFaultCount;
            }

            stats.SnapshotSucceeded = timesOk || ioOk || memOk;
            return stats;
        }

        private static string QueryImagePath(IntPtr handle)
        {
            var capacity = 32768;
            var sb = new StringBuilder(capacity);
            int size = capacity;
            if (QueryFullProcessImageName(handle, 0, sb, ref size))
                return sb.ToString();
            return "";
        }

        private void QueryBasicAndIo(out JOBOBJECT_BASIC_AND_IO_ACCOUNTING_INFORMATION info)
        {
            int size = Marshal.SizeOf(typeof(JOBOBJECT_BASIC_AND_IO_ACCOUNTING_INFORMATION));
            IntPtr buffer = Marshal.AllocHGlobal(size);
            try
            {
                if (!QueryInformationJobObject(
                        _job,
                        JobObjectBasicAndIoAccountingInformation,
                        buffer,
                        (uint)size,
                        IntPtr.Zero))
                {
                    throw new Win32Exception(Marshal.GetLastWin32Error(),
                        "QueryInformationJobObject(JobObjectBasicAndIoAccountingInformation) failed.");
                }
                info = (JOBOBJECT_BASIC_AND_IO_ACCOUNTING_INFORMATION)
                    Marshal.PtrToStructure(buffer, typeof(JOBOBJECT_BASIC_AND_IO_ACCOUNTING_INFORMATION));
            }
            finally
            {
                Marshal.FreeHGlobal(buffer);
            }
        }

        private void QueryExtended(out JOBOBJECT_EXTENDED_LIMIT_INFORMATION info)
        {
            int size = Marshal.SizeOf(typeof(JOBOBJECT_EXTENDED_LIMIT_INFORMATION));
            IntPtr buffer = Marshal.AllocHGlobal(size);
            try
            {
                if (!QueryInformationJobObject(
                        _job,
                        JobObjectExtendedLimitInformation,
                        buffer,
                        (uint)size,
                        IntPtr.Zero))
                {
                    throw new Win32Exception(Marshal.GetLastWin32Error(),
                        "QueryInformationJobObject(JobObjectExtendedLimitInformation) failed.");
                }
                info = (JOBOBJECT_EXTENDED_LIMIT_INFORMATION)
                    Marshal.PtrToStructure(buffer, typeof(JOBOBJECT_EXTENDED_LIMIT_INFORMATION));
            }
            finally
            {
                Marshal.FreeHGlobal(buffer);
            }
        }

        private static long FileTimeToInt64(FILETIME ft)
        {
            return ((long)ft.dwHighDateTime << 32) | ft.dwLowDateTime;
        }

        public void Dispose()
        {
            _stopping = true;

            if (_completionPort != IntPtr.Zero)
            {
                PostQueuedCompletionStatus(_completionPort, 0, UIntPtr.Zero, IntPtr.Zero);
            }

            if (_monitorThread != null && _monitorThread.IsAlive)
            {
                _monitorThread.Join(500);
            }

            lock (_gate)
            {
                foreach (var kv in _tracked)
                {
                    if (kv.Value.Handle != IntPtr.Zero)
                    {
                        CloseHandle(kv.Value.Handle);
                        kv.Value.Handle = IntPtr.Zero;
                    }
                }
                _tracked.Clear();
            }

            if (_completionPort != IntPtr.Zero)
            {
                CloseHandle(_completionPort);
                _completionPort = IntPtr.Zero;
            }

            if (_job != IntPtr.Zero)
            {
                CloseHandle(_job);
                _job = IntPtr.Zero;
            }
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct FILETIME
        {
            public uint dwLowDateTime;
            public uint dwHighDateTime;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct IO_COUNTERS
        {
            public ulong ReadOperationCount;
            public ulong WriteOperationCount;
            public ulong OtherOperationCount;
            public ulong ReadTransferCount;
            public ulong WriteTransferCount;
            public ulong OtherTransferCount;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct JOBOBJECT_BASIC_ACCOUNTING_INFORMATION
        {
            public long TotalUserTime;
            public long TotalKernelTime;
            public long ThisPeriodTotalUserTime;
            public long ThisPeriodTotalKernelTime;
            public uint TotalPageFaultCount;
            public uint TotalProcesses;
            public uint ActiveProcesses;
            public uint TotalTerminatedProcesses;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct JOBOBJECT_BASIC_AND_IO_ACCOUNTING_INFORMATION
        {
            public JOBOBJECT_BASIC_ACCOUNTING_INFORMATION BasicInfo;
            public IO_COUNTERS IoInfo;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct JOBOBJECT_ASSOCIATE_COMPLETION_PORT
        {
            public IntPtr CompletionKey;
            public IntPtr CompletionPort;
        }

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
        private struct JOBOBJECT_EXTENDED_LIMIT_INFORMATION
        {
            public JOBOBJECT_BASIC_LIMIT_INFORMATION BasicLimitInformation;
            public IO_COUNTERS IoInfo;
            public UIntPtr ProcessMemoryLimit;
            public UIntPtr JobMemoryLimit;
            public UIntPtr PeakProcessMemoryUsed;
            public UIntPtr PeakJobMemoryUsed;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct PROCESS_MEMORY_COUNTERS
        {
            public uint cb;
            public uint PageFaultCount;
            public UIntPtr PeakWorkingSetSize;
            public UIntPtr WorkingSetSize;
            public UIntPtr QuotaPeakPagedPoolUsage;
            public UIntPtr QuotaPagedPoolUsage;
            public UIntPtr QuotaPeakNonPagedPoolUsage;
            public UIntPtr QuotaNonPagedPoolUsage;
            public UIntPtr PagefileUsage;
            public UIntPtr PeakPagefileUsage;
        }

        [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
        private static extern IntPtr CreateJobObject(IntPtr lpJobAttributes, string lpName);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool AssignProcessToJobObject(IntPtr hJob, IntPtr hProcess);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool SetInformationJobObject(
            IntPtr hJob,
            int JobObjectInfoClass,
            ref JOBOBJECT_ASSOCIATE_COMPLETION_PORT lpJobObjectInfo,
            uint cbJobObjectInfoLength);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool QueryInformationJobObject(
            IntPtr hJob,
            int JobObjectInformationClass,
            IntPtr lpJobObjectInfo,
            uint cbJobObjectInfoLength,
            IntPtr lpReturnLength);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern IntPtr CreateIoCompletionPort(
            IntPtr FileHandle,
            IntPtr ExistingCompletionPort,
            UIntPtr CompletionKey,
            uint NumberOfConcurrentThreads);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool GetQueuedCompletionStatus(
            IntPtr CompletionPort,
            out uint lpNumberOfBytesTransferred,
            out UIntPtr lpCompletionKey,
            out IntPtr lpOverlapped,
            uint dwMilliseconds);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool PostQueuedCompletionStatus(
            IntPtr CompletionPort,
            uint dwNumberOfBytesTransferred,
            UIntPtr dwCompletionKey,
            IntPtr lpOverlapped);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern IntPtr OpenProcess(
            uint dwDesiredAccess,
            bool bInheritHandle,
            int dwProcessId);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool GetProcessTimes(
            IntPtr hProcess,
            out FILETIME lpCreationTime,
            out FILETIME lpExitTime,
            out FILETIME lpKernelTime,
            out FILETIME lpUserTime);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool GetProcessIoCounters(
            IntPtr hProcess,
            out IO_COUNTERS lpIoCounters);

        [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
        private static extern bool QueryFullProcessImageName(
            IntPtr hProcess,
            int dwFlags,
            StringBuilder lpExeName,
            ref int lpdwSize);

        [DllImport("psapi.dll", SetLastError = true)]
        private static extern bool GetProcessMemoryInfo(
            IntPtr Process,
            out PROCESS_MEMORY_COUNTERS ppsmemCounters,
            uint cb);

        [DllImport("kernel32.dll")]
        private static extern bool CloseHandle(IntPtr hObject);
    }
}