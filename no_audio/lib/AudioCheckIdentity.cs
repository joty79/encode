using System;
using System.ComponentModel;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using Microsoft.Win32.SafeHandles;

namespace Encode
{
    // Keep an in-memory stamp only for silent files. No open handles while
    // waiting for the user, and no filename or content index on disk.
    public sealed class AudioCheckIdentity
    {
        [StructLayout(LayoutKind.Sequential)]
        private struct FileId { public ulong Volume, Low, High; }

        [StructLayout(LayoutKind.Sequential)]
        private struct BasicInfo
        {
            public long Created, Accessed, Written, Changed;
            public FileAttributes Attributes;
        }

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool GetFileInformationByHandleEx(SafeFileHandle file, int kind, out FileId info, int size);
        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool GetFileInformationByHandleEx(SafeFileHandle file, int kind, out BasicInfo info, int size);
        [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
        private static extern SafeFileHandle CreateFileW(string path, uint access, FileShare share,
            IntPtr security, FileMode mode, uint flags, IntPtr template);
        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool SetFileInformationByHandle(SafeFileHandle file, int kind, byte[] info, int size);

        private readonly FileId id;
        private readonly BasicInfo times;
        private readonly long length;

        public AudioCheckIdentity(SafeFileHandle file)
        {
            const int FileIdInfo = 18, FileBasicInfo = 0;
            if (!GetFileInformationByHandleEx(file, FileIdInfo, out id, Marshal.SizeOf<FileId>()) ||
                !GetFileInformationByHandleEx(file, FileBasicInfo, out times, Marshal.SizeOf<BasicInfo>()))
                throw new Win32Exception(Marshal.GetLastWin32Error());
            if ((id.Low | id.High) == 0 || times.Changed == 0 ||
                (times.Attributes & (FileAttributes.Directory | FileAttributes.ReparsePoint)) != 0)
                throw new IOException("Cannot verify a regular source file.");
            length = RandomAccess.GetLength(file);
        }

        public void Move(string source, string destination)
        {
            // Deny replacement or writes from the final identity check through
            // rename. Never fall back to a second path lookup for the source.
            const uint ReadAndDelete = 0x80010000, OpenReparsePoint = 0x00200000;
            using var file = CreateFileW(source, ReadAndDelete, FileShare.Read, IntPtr.Zero,
                FileMode.Open, OpenReparsePoint, IntPtr.Zero);
            if (file.IsInvalid) throw new Win32Exception(Marshal.GetLastWin32Error());
            var current = new AudioCheckIdentity(file);
            if (!id.Equals(current.id) || length != current.length ||
                times.Created != current.times.Created || times.Written != current.times.Written ||
                times.Changed != current.times.Changed)
                throw new IOException("Source changed since the audio check. Scan again.");

            var folder = Directory.CreateDirectory(Path.GetDirectoryName(destination));
            if ((folder.Attributes & FileAttributes.ReparsePoint) != 0)
                throw new IOException("The output folder is a link.");
            // FILE_RENAME_INFO has a zero ReplaceIfExists flag, a pointer-aligned
            // null RootDirectory, then the length in bytes and the UTF-16 name.
            const int FileRenameInfo = 3;
            int lengthOffset = 2 * IntPtr.Size;
            byte[] name = Encoding.Unicode.GetBytes(destination);
            byte[] info = new byte[lengthOffset + sizeof(int) + name.Length + 2];
            BitConverter.GetBytes(name.Length).CopyTo(info, lengthOffset);
            name.CopyTo(info, lengthOffset + sizeof(int));
            if (!SetFileInformationByHandle(file, FileRenameInfo, info, info.Length))
                throw new Win32Exception(Marshal.GetLastWin32Error());
        }
    }
}
