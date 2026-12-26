using System.Collections.Concurrent;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;

namespace WinNetworkWorkbench.Core.Native;

public enum ProcessOutcome
{
    Completed,
    TimedOut,
    Cancelled
}

public sealed record ProcessRunResult(
    ProcessOutcome Outcome,
    int ExitCode,
    string Stdout,
    string Stderr,
    bool StdoutTruncated,
    bool StderrTruncated);

/// <summary>
/// Manages child processes with zero shell usage, bounded async pipe draining,
/// and a Windows Job Object (KILL_ON_JOB_CLOSE) to prevent orphaned children.
/// </summary>
public sealed class ProcessRegistry : IDisposable
{
    public static ProcessRegistry Shared { get; } = new();

    private readonly ConcurrentDictionary<int, Process> _active = new();
    private readonly IntPtr _jobHandle;

    private ProcessRegistry()
    {
        _jobHandle = CreateKillOnCloseJob();
    }

    public int ActiveCount => _active.Count;

    public void Register(Process process)
    {
        try
        {
            _active[process.Id] = process;
            if (_jobHandle != IntPtr.Zero)
            {
                AssignProcessToJobObject(_jobHandle, process.Handle);
            }
        }
        catch
        {
            // Process may already have exited or be in a nested job on older OS
        }
    }

    public void Unregister(int pid) => _active.TryRemove(pid, out _);

    public void TerminateAll()
    {
        foreach (var kv in _active.ToArray())
        {
            try
            {
                if (!kv.Value.HasExited)
                {
                    kv.Value.Kill(entireProcessTree: true);
                }
            }
            catch
            {
                // Best effort
            }
            finally
            {
                _active.TryRemove(kv.Key, out _);
            }
        }
    }

    public void Dispose()
    {
        TerminateAll();
        if (_jobHandle != IntPtr.Zero)
        {
            CloseHandle(_jobHandle);
        }
    }

    private static IntPtr CreateKillOnCloseJob()
    {
        var hJob = CreateJobObjectW(IntPtr.Zero, null);
        if (hJob == IntPtr.Zero) return IntPtr.Zero;

        var info = new JOBOBJECT_EXTENDED_LIMIT_INFORMATION
        {
            BasicLimitInformation = new JOBOBJECT_BASIC_LIMIT_INFORMATION
            {
                LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
            }
        };

        int len = Marshal.SizeOf<JOBOBJECT_EXTENDED_LIMIT_INFORMATION>();
        IntPtr ptr = Marshal.AllocHGlobal(len);
        try
        {
            Marshal.StructureToPtr(info, ptr, false);
            if (!SetInformationJobObject(hJob, JobObjectExtendedLimitInformation, ptr, (uint)len))
            {
                CloseHandle(hJob);
                return IntPtr.Zero;
            }
            return hJob;
        }
        finally
        {
            Marshal.FreeHGlobal(ptr);
        }
    }

    private const int JobObjectExtendedLimitInformation = 9;
    private const uint JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE = 0x00002000;

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern IntPtr CreateJobObjectW(IntPtr lpJobAttributes, string? lpName);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool SetInformationJobObject(IntPtr hJob, int infoType, IntPtr lpJobObjectInfo, uint cbJobObjectInfoLength);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool AssignProcessToJobObject(IntPtr hJob, IntPtr hProcess);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool CloseHandle(IntPtr hObject);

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
        public ulong ReadOperationCount;
        public ulong WriteOperationCount;
        public ulong OtherOperationCount;
        public ulong ReadTransferCount;
        public ulong WriteTransferCount;
        public ulong OtherTransferCount;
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
}

public static class SafeProcessRunner
{
    public const int DefaultMaxStreamBytes = 8 * 1024 * 1024;
    public const int MaxLineCallbackLength = 64 * 1024;

    public static async Task<ProcessRunResult> RunAsync(
        string executablePath,
        IReadOnlyList<string> arguments,
        TimeSpan timeout,
        CancellationToken ct = default,
        Action<string>? onStdoutLine = null,
        int maxStreamBytes = DefaultMaxStreamBytes,
        Encoding? outputEncoding = null)
    {
        if (string.IsNullOrWhiteSpace(executablePath) || executablePath.IndexOf('\0') >= 0)
            throw new ArgumentException("可执行文件路径无效。", nameof(executablePath));

        if (!File.Exists(executablePath))
            throw new FileNotFoundException("找不到目标可执行文件。", executablePath);

        foreach (var arg in arguments)
        {
            if (arg.IndexOf('\0') >= 0)
                throw new ArgumentException("进程参数包含非法 NUL 字节。", nameof(arguments));
        }

        var psi = new ProcessStartInfo
        {
            FileName = executablePath,
            UseShellExecute = false,
            CreateNoWindow = true,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            RedirectStandardInput = false,
            StandardOutputEncoding = outputEncoding ?? Encoding.UTF8,
            StandardErrorEncoding = outputEncoding ?? Encoding.UTF8
        };

        foreach (var arg in arguments)
        {
            psi.ArgumentList.Add(arg);
        }

        using var proc = new Process { StartInfo = psi };
        if (!proc.Start())
            throw new InvalidOperationException($"无法启动进程：{executablePath}");

        int pid = proc.Id;
        ProcessRegistry.Shared.Register(proc);

        using var timeoutCts = new CancellationTokenSource(timeout);
        using var linkedCts = CancellationTokenSource.CreateLinkedTokenSource(ct, timeoutCts.Token);

        var stdoutTask = ReadBoundedStreamAsync(proc.StandardOutput, maxStreamBytes, onStdoutLine);
        var stderrTask = ReadBoundedStreamAsync(proc.StandardError, maxStreamBytes, null);

        var outcome = ProcessOutcome.Completed;
        try
        {
            await proc.WaitForExitAsync(linkedCts.Token);
        }
        catch (OperationCanceledException)
        {
            outcome = ct.IsCancellationRequested ? ProcessOutcome.Cancelled : ProcessOutcome.TimedOut;
            try
            {
                if (!proc.HasExited)
                    proc.Kill(entireProcessTree: true);
            }
            catch
            {
                // Ignore if already exited
            }

            try
            {
                using var killWait = new CancellationTokenSource(TimeSpan.FromMilliseconds(800));
                await proc.WaitForExitAsync(killWait.Token);
            }
            catch
            {
                // Best effort
            }
        }
        finally
        {
            ProcessRegistry.Shared.Unregister(pid);
        }

        // Drain bounded streams briefly after exit
        var (stdout, outTrunc) = await AwaitDrainAsync(stdoutTask);
        var (stderr, errTrunc) = await AwaitDrainAsync(stderrTask);
        int exitCode = proc.HasExited ? proc.ExitCode : -1;

        return new ProcessRunResult(outcome, exitCode, stdout, stderr, outTrunc, errTrunc);
    }

    private static async Task<(string Text, bool Truncated)> AwaitDrainAsync(Task<(string, bool)> task)
    {
        var completed = await Task.WhenAny(task, Task.Delay(400));
        if (completed == task) return await task;
        return ("", true);
    }

    private static async Task<(string Text, bool Truncated)> ReadBoundedStreamAsync(
        StreamReader reader,
        int maxBytes,
        Action<string>? onLine)
    {
        var sb = new StringBuilder();
        var lineBuf = new StringBuilder();
        var charBuf = new char[4096];
        int approxBytes = 0;
        bool truncated = false;

        try
        {
            while (true)
            {
                int read = await reader.ReadAsync(charBuf, 0, charBuf.Length);
                if (read <= 0) break;

                for (int i = 0; i < read; i++)
                {
                    char c = charBuf[i];
                    if (c == '\r') continue;

                    if (!truncated)
                    {
                        approxBytes += c < 128 ? 1 : 3;
                        if (approxBytes <= maxBytes)
                            sb.Append(c);
                        else
                            truncated = true;
                    }

                    if (onLine is not null)
                    {
                        if (c == '\n')
                        {
                            onLine(lineBuf.ToString());
                            lineBuf.Clear();
                        }
                        else if (lineBuf.Length < MaxLineCallbackLength)
                        {
                            lineBuf.Append(c);
                        }
                    }
                }
            }

            if (onLine is not null && lineBuf.Length > 0)
            {
                onLine(lineBuf.ToString());
            }
        }
        catch
        {
            // Pipe closed on kill
        }

        return (sb.ToString(), truncated);
    }
}
