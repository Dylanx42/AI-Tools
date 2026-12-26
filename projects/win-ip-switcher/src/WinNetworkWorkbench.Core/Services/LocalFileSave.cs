using System.ComponentModel;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;

namespace WinNetworkWorkbench.Core.Services;

public static class Win32Path
{
    // 原生创建与重命名均需显式传入长路径前缀。
    public static string ForNativeFile(string path)
    {
        var full = Path.GetFullPath(path);
        if (full.Length < 260 || full.StartsWith(@"\\?\", StringComparison.Ordinal)
            || full.StartsWith(@"\\.\", StringComparison.Ordinal))
            return full;
        return full.StartsWith(@"\\", StringComparison.Ordinal)
            ? @"\\?\UNC\" + full[2..] : @"\\?\" + full;
    }
}

internal static class LocalFileSave
{
    internal static void RejectLink(string path)
    {
        if ((File.GetAttributes(path) & FileAttributes.ReparsePoint) != 0)
            throw new IOException("保存路径不能是重解析点。");
    }

    private static bool ExistsWithoutLink(string path)
    {
        try { RejectLink(path); return true; }
        catch (FileNotFoundException) { return false; }
    }

    internal static void Save(string path, byte[]? original, byte[] next, string label, Action? beforeCommit,
        Action? afterStageCheck = null)
    {
        var directory = Path.GetDirectoryName(path)!;
        RejectLink(directory);
        var lockPath = path + ".lock";
        ExistsWithoutLink(lockPath);
        using var gate = File.Open(lockPath, FileMode.OpenOrCreate, FileAccess.ReadWrite, FileShare.None);
        var tmp = $"{path}.{Guid.NewGuid():N}.tmp";
        FileId? pending = null;
        try
        {
            FileId previous;
            using (var stream = File.Open(tmp, FileMode.CreateNew, FileAccess.ReadWrite, FileShare.None))
            {
                pending = Identify(stream.SafeFileHandle);
                stream.Write(next);
                stream.Flush(flushToDisk: true);
                previous = CheckOriginal(path, original, label);
            }

            // 测试回调：旧文件已比对，旧文件和暂存文件均已关闭。
            beforeCommit?.Invoke();
            var expectedId = pending.Value;
            try
            {
                RejectLink(directory);
                RejectLink(tmp);
                using var staged = File.Open(tmp, FileMode.Open, FileAccess.Read, FileShare.None);
                if (Identify(staged.SafeFileHandle) != expectedId || !Matches(staged, next))
                    throw new IOException("暂存文件的身份或内容已变化。");
            }
            catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or System.Security.SecurityException)
            {
                pending = null; // 无法确认归属，保留现场。
                throw new InvalidOperationException(
                    $"{label}保存冲突，无法确认暂存文件 {Path.GetFileName(tmp)}，未提交。请核对后重新加载。", ex);
            }

            // 按路径提交仍有竞态。测试可在关句柄后模拟调包，两种提交都必须复核落盘结果。
            afterStageCheck?.Invoke();
            RejectLink(directory);
            RejectLink(tmp);
            string? backup = null;
            if (original is null)
                File.Move(tmp, path); // 首次创建不覆盖抢先落盘的文件。
            else
            {
                RejectLink(path);
                backup = $"{path}.{Guid.NewGuid():N}.bak";
                if (ExistsWithoutLink(backup)) throw new IOException("备份文件名已被占用。");
                File.Replace(tmp, path, backup);
            }
            pending = null;

            // .lock 不能约束外部编辑器。核对实际换入、换出的两份文件，不回滚覆盖后续写入。
            try
            {
                RejectLink(path);
                using var current = File.Open(path, FileMode.Open, FileAccess.Read, FileShare.Read);
                if (Identify(current.SafeFileHandle) != expectedId || !Matches(current, next) ||
                    (backup is not null && !TryRemoveVerified(backup, previous, original!)))
                    throw new IOException("无法确认提交后的文件或原件。");
            }
            catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or System.Security.SecurityException)
            {
                var files = Path.GetFileName(path);
                if (backup is not null) files += $" 和同目录备份 {Path.GetFileName(backup)}";
                throw new InvalidOperationException($"{label}保存冲突，请核对 {files} 后重新加载。", ex);
            }
        }
        catch (Exception ex) when (pending is { } id)
        {
            if (!TryRemoveVerified(tmp, id, next))
                throw new IOException($"{label}保存失败，无法核实或清理暂存文件 {Path.GetFileName(tmp)}。{ex.Message}", ex);
            throw;
        }
    }

    private static FileId CheckOriginal(string path, byte[]? original, string label)
    {
        if (!ExistsWithoutLink(path))
        {
            if (original is null) return default;
        }
        else if (original is not null)
        {
            using var stream = File.Open(path, FileMode.Open, FileAccess.Read, FileShare.Read);
            if (Matches(stream, original)) return Identify(stream.SafeFileHandle);
        }
        throw new InvalidOperationException($"{label}已被其他操作更改，请重新加载后再编辑。");
    }

    private static bool Matches(FileStream stream, byte[] expected)
    {
        if (stream.Length != expected.Length) return false;
        Span<byte> buffer = stackalloc byte[4096];
        ReadOnlySpan<byte> remaining = expected;
        while (!remaining.IsEmpty)
        {
            var block = buffer[..Math.Min(buffer.Length, remaining.Length)];
            stream.ReadExactly(block);
            if (!block.SequenceEqual(remaining[..block.Length])) return false;
            remaining = remaining[block.Length..];
        }
        return stream.ReadByte() == -1;
    }

    private static bool TryRemoveVerified(string path, FileId id, byte[] expected)
    {
        try
        {
            RejectLink(Path.GetDirectoryName(path)!);
            RejectLink(path);
            if (!OperatingSystem.IsWindows())
            {
                using var file = File.Open(path, FileMode.Open, FileAccess.Read, FileShare.None);
                if (!Matches(file, expected)) return false;
                File.Delete(path);
                return true;
            }

            // 独占打开且不跟随重解析点。核验与标记删除共用同一句柄，避免先关闭再按路径误删。
            const uint readAndDelete = 0x80000000 | 0x00010000;
            const uint openExisting = 3, openReparsePoint = 0x00200000;
            var nativePath = Win32Path.ForNativeFile(path);
            using var handle = CreateFileW(nativePath, readAndDelete, 0, IntPtr.Zero, openExisting, openReparsePoint, IntPtr.Zero);
            if (handle.IsInvalid || Identify(handle) != id) return false;
            using var stream = new FileStream(handle, FileAccess.Read);
            if (!Matches(stream, expected)) return false;
            int delete = 1;
            return SetFileInformationByHandle(handle, 4 /* FileDispositionInfo */, ref delete, sizeof(int));
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or System.Security.SecurityException)
        {
            return false;
        }
    }

    private readonly record struct FileId(uint Volume, uint High, uint Low);

    private static FileId Identify(SafeFileHandle handle)
    {
        if (!OperatingSystem.IsWindows()) return default;
        if (!GetFileInformationByHandle(handle, out var info))
            throw new IOException("无法核实文件身份。", new Win32Exception(Marshal.GetLastWin32Error()));
        if ((info.Attributes & (FileAttributes.ReparsePoint | FileAttributes.Directory)) != 0 || info.Links != 1)
            throw new IOException("不能替换链接或目录。");
        return new(info.Volume, info.IndexHigh, info.IndexLow);
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct ByHandleFileInformation
    {
        public FileAttributes Attributes;
        public System.Runtime.InteropServices.ComTypes.FILETIME Creation, Access, Write;
        public uint Volume, SizeHigh, SizeLow, Links, IndexHigh, IndexLow;
    }

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
    private static extern SafeFileHandle CreateFileW(string path, uint access, uint share, IntPtr security,
        uint creation, uint flags, IntPtr template);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool GetFileInformationByHandle(SafeFileHandle handle, out ByHandleFileInformation info);

    [DllImport("kernel32.dll")]
    private static extern bool SetFileInformationByHandle(SafeFileHandle handle, int kind, ref int value, uint size);
}
