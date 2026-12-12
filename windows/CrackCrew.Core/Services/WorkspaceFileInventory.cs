using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;

namespace CrackCrew.Core;

/// <summary>
/// A snapshot of the visible files and directories under a workspace root, used to validate a
/// cached inventory before a handoff without waiting for the change monitor.
///
/// The Swift original is a struct that callers re-create and compare through `isCurrent()`; the
/// C# port is a class — the Swift value semantics are not relied upon beyond re-assignment.
/// </summary>
public sealed class WorkspaceFileInventory
{
    private readonly string _root;
    private readonly List<string> _paths;
    private readonly Dictionary<string, DirectoryStamp> _directories;
    private readonly bool _complete;

    public WorkspaceFileInventory(string root)
    {
        // WIN: entry paths are compared and stored as `/`-separated POSIX-style paths; the
        // enumeration itself runs on native separators under one normalized root spelling.
        _root = System.IO.Path.TrimEndingDirectorySeparator(System.IO.Path.GetFullPath(root));
        var complete = true;
        var directories = new Dictionary<string, DirectoryStamp>();
        var paths = new List<string>();
        if (DirectoryStamp.Of(_root) is { } stamp)
        {
            directories[_root] = stamp;
        }
        else
        {
            complete = false;
        }
        string[] invisible = ["AGENTS.md", "GEMINI.md", "CLAUDE.md"];
        Walk(_root, directories, paths, invisible, ref complete);
        _paths = paths.OrderBy(path => path, StringComparer.Ordinal).ToList();
        _directories = directories;
        _complete = complete;
    }

    public List<string> Paths => _paths;

    public int EntryCount => _paths.Count + _directories.Count;

    // Directory metadata changes when any child's name, existence or file type changes.
    // Validate synchronously so a handoff also sees edits made before FSEvents is delivered.
    public bool IsCurrent() => _complete
        && _directories.All(pair => DirectoryStamp.Of(pair.Key)?.Equals(pair.Value) == true);

    private void Walk(string directory, Dictionary<string, DirectoryStamp> directories, List<string> paths,
        string[] invisible, ref bool complete)
    {
        IEnumerable<FileSystemInfo> entries;
        try
        {
            entries = new DirectoryInfo(directory).EnumerateFileSystemInfos();
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException)
        {
            // The Swift enumerator's errorHandler keeps walking and marks the inventory incomplete.
            complete = false;
            return;
        }
        foreach (var entry in entries)
        {
            var attributes = entry.Attributes;
            if ((attributes & System.IO.FileAttributes.Hidden) != 0) continue; // skipsHiddenFiles
            if ((attributes & System.IO.FileAttributes.ReparsePoint) != 0) continue; // neither file nor directory, like the Swift resource values
            if ((attributes & System.IO.FileAttributes.Directory) != 0)
            {
                if (DirectoryStamp.Of(entry.FullName) is { } stamp)
                {
                    directories[entry.FullName] = stamp;
                }
                else
                {
                    complete = false;
                }
                Walk(entry.FullName, directories, paths, invisible, ref complete);
            }
            else if (RelativePath(entry.FullName, _root) is { } path
                     && !invisible.Contains(path) && !path.HasPrefix("."))
            {
                paths.Add(path);
            }
        }
    }

    /// <summary>
    /// `WorkspaceManager.relativePath(of:inside:)`. The WorkspaceManager port has not landed yet, so
    /// the helper lives here until it can move to its home.
    /// </summary>
    private static string? RelativePath(string file, string directory)
    {
        var prefix = directory.TrimEnd(System.IO.Path.DirectorySeparatorChar) + System.IO.Path.DirectorySeparatorChar;
        if (file.HasPrefix(prefix)) return file[prefix.Length..].Replace('\\', '/');
        var resolvedPrefix = CrackCrew.Core.Paths.RealPath(directory).TrimEnd(System.IO.Path.DirectorySeparatorChar)
            + System.IO.Path.DirectorySeparatorChar;
        var resolvedPath = CrackCrew.Core.Paths.RealPath(file);
        if (!resolvedPath.HasPrefix(resolvedPrefix)) return null;
        return resolvedPath[resolvedPrefix.Length..].Replace('\\', '/');
    }

    /// <summary>
    /// A directory's identity plus its metadata timestamps, mirroring the Darwin `stat` fields.
    ///
    /// WIN: Windows has no inode. The identity comes from the 128-bit file id and volume serial
    /// (`GetFileInformationByHandleEx(FileIdInfo)`), which change whenever the directory is deleted
    /// and recreated. The timestamps come from `FileBasicInfo` — on NTFS, `FileIdInfo` fills only
    /// the id fields and leaves its timestamps and attributes zeroed. `ChangeTime` stands in for
    /// `st_ctimespec` (it moves when a child entry changes, not when the directory is read);
    /// volumes without FileIdInfo fall back to the classic file index, or the creation time when
    /// even that is zero (FAT).
    /// </summary>
    private sealed record DirectoryStamp(ulong Device, ulong InodeLow, ulong InodeHigh,
        long ModifiedSeconds, long ModifiedNanoseconds, long ChangedSeconds, long ChangedNanoseconds)
    {
        public static DirectoryStamp? Of(string path)
        {
            using var handle = OpenDirectoryHandle(path);
            if (handle.IsInvalid) return null;
            if (!GetBasicInformationByHandle(handle, FileBasicInfoClass, out var basic, (uint)Marshal.SizeOf<BasicInfo>()))
            {
                return null;
            }
            if ((basic.Attributes & FileAttributeDirectory) == 0) return null;
            if (GetFileInformationByHandleEx(handle, FileIdInfoClass, out var idInfo, (uint)Marshal.SizeOf<FileIdInfo>()))
            {
                return new DirectoryStamp(idInfo.VolumeSerialNumber, idInfo.FileIdLow, idInfo.FileIdHigh,
                    Seconds(basic.LastWriteTime), Nanoseconds(basic.LastWriteTime),
                    Seconds(basic.ChangeTime), Nanoseconds(basic.ChangeTime));
            }
            // Fallback for volumes without FileIdInfo (FAT/exFAT).
            if (!GetFileInformationByHandle(handle, out var classic)) return null;
            var inode = ((ulong)classic.FileIndexHigh << 32) | classic.FileIndexLow;
            // WIN: FAT has no file index; the creation time replaces it (it changes on recreation).
            if (inode == 0) inode = (ulong)basic.CreationTime;
            return new DirectoryStamp(classic.VolumeSerialNumber, inode & 0xFFFFFFFF, inode >> 32,
                Seconds(basic.LastWriteTime), Nanoseconds(basic.LastWriteTime),
                Seconds(basic.ChangeTime), Nanoseconds(basic.ChangeTime));
        }

        private static long Seconds(long fileTime) => fileTime / 10_000_000;

        private static long Nanoseconds(long fileTime) => fileTime % 10_000_000 * 100;
    }

    // ---- kernel metadata probes

    private const int FileBasicInfoClass = 0; // FILE_INFO_BY_HANDLE_CLASS.FileBasicInfo
    private const int FileIdInfoClass = 18;   // FILE_INFO_BY_HANDLE_CLASS.FileIdInfo
    private const uint FileReadAttributes = 0x80;
    private const uint FileShareAll = 0x1 | 0x2 | 0x4;
    private const uint FileFlagBackupSemantics = 0x02000000;
    private const uint FileAttributeDirectory = 0x10;

    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode, EntryPoint = "CreateFileW")]
    private static extern SafeFileHandle CreateFileForMetadata(string name, uint access, uint share,
        IntPtr securityAttributes, uint disposition, uint flagsAndAttributes, IntPtr template);

    private static SafeFileHandle OpenDirectoryHandle(string path)
        => CreateFileForMetadata(path, FileReadAttributes, FileShareAll, IntPtr.Zero,
            3 /* OPEN_EXISTING */, FileFlagBackupSemantics, IntPtr.Zero);

    /// <summary>
    /// `FILE_ID_INFO` — volume serial and 128-bit id. NTFS populates only the id fields, so the
    /// timestamps and the directory attribute come from <see cref="BasicInfo"/> instead.
    /// </summary>
    [StructLayout(LayoutKind.Sequential, Pack = 4)]
    private struct FileIdInfo
    {
        public uint VolumeSerialNumber;
        public ulong FileIdLow;
        public ulong FileIdHigh;
        public long CreationTime;
        public long LastAccessTime;
        public long LastWriteTime;
        public long ChangeTime;
        public uint Attributes;
    }

    /// <summary>`FILE_BASIC_INFO` — attributes and the four timestamps, all populated by NTFS.</summary>
    [StructLayout(LayoutKind.Sequential)]
    private struct BasicInfo
    {
        public long CreationTime;
        public long LastAccessTime;
        public long LastWriteTime;
        public long ChangeTime;
        public uint Attributes;
    }

    /// <summary>`BY_HANDLE_FILE_INFORMATION`, native field order.</summary>
    [StructLayout(LayoutKind.Sequential, Pack = 4)]
    private struct ByHandleFileInformation
    {
        public uint Attributes;
        public long CreationTime;
        public long LastAccessTime;
        public long LastWriteTime;
        public uint FileSizeHigh;
        public uint FileSizeLow;
        public uint VolumeSerialNumber;
        public uint FileIndexHigh;
        public uint FileIndexLow;
    }

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetFileInformationByHandleEx(SafeFileHandle handle, int infoClass,
        out FileIdInfo info, uint bufferSize);

    [DllImport("kernel32.dll", SetLastError = true, EntryPoint = "GetFileInformationByHandleEx")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetBasicInformationByHandle(SafeFileHandle handle, int infoClass,
        out BasicInfo info, uint bufferSize);

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetFileInformationByHandle(SafeFileHandle handle, out ByHandleFileInformation info);
}
