<#
.SYNOPSIS
    Win32 unbuffered raw physical disk reader (read-only, page-aligned DMA buffer).
#>
if (-not ('HddTriageRawReader' -as [type])) {
    Add-Type -TypeDefinition @"
using System;
using System.Diagnostics;
using System.Runtime.InteropServices;

public sealed class HddTriageRawReader : IDisposable {
    private const uint GENERIC_READ = 0x80000000;
    private const uint FILE_SHARE_READ = 0x00000001;
    private const uint FILE_SHARE_WRITE = 0x00000002;
    private const uint OPEN_EXISTING = 3;
    private const uint FILE_FLAG_NO_BUFFERING = 0x20000000;

    private const uint MEM_COMMIT = 0x1000;
    private const uint MEM_RESERVE = 0x2000;
    private const uint MEM_RELEASE = 0x8000;
    private const uint PAGE_READWRITE = 0x04;

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern IntPtr CreateFileW(
        string lpFileName,
        uint dwDesiredAccess,
        uint dwShareMode,
        IntPtr lpSecurityAttributes,
        uint dwCreationDisposition,
        uint dwFlagsAndAttributes,
        IntPtr hTemplateFile);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool SetFilePointerEx(
        IntPtr hFile,
        long liDistanceToMove,
        out long lpNewFilePointer,
        uint dwMoveMethod);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool ReadFile(
        IntPtr hFile,
        IntPtr lpBuffer,
        uint nNumberOfBytesToRead,
        out uint lpNumberOfBytesRead,
        IntPtr lpOverlapped);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool CloseHandle(IntPtr hObject);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern IntPtr VirtualAlloc(
        IntPtr lpAddress,
        UIntPtr dwSize,
        uint flAllocationType,
        uint flProtect);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool VirtualFree(
        IntPtr lpAddress,
        UIntPtr dwSize,
        uint dwFreeType);

    private IntPtr _handle = new IntPtr(-1);
    private IntPtr _buffer = IntPtr.Zero;

    public HddTriageRawReader(uint blockSizeBytes) {
        _buffer = VirtualAlloc(IntPtr.Zero, (UIntPtr)blockSizeBytes, MEM_COMMIT | MEM_RESERVE, PAGE_READWRITE);
        if (_buffer == IntPtr.Zero) {
            throw new InvalidOperationException("VirtualAlloc failed with Win32 error " + Marshal.GetLastWin32Error());
        }
    }

    public void OpenReadOnly(int diskNumber) {
        CloseDisk();
        string path = @"\\.\PhysicalDrive" + diskNumber;
        _handle = CreateFileW(
            path,
            GENERIC_READ,
            FILE_SHARE_READ | FILE_SHARE_WRITE,
            IntPtr.Zero,
            OPEN_EXISTING,
            FILE_FLAG_NO_BUFFERING,
            IntPtr.Zero);
        if (_handle == new IntPtr(-1)) {
            int err = Marshal.GetLastWin32Error();
            throw new InvalidOperationException("Failed to open " + path + " read-only (Win32 Error " + err + ").");
        }
    }

    public bool ReadBlock(long byteOffset, uint bytesToRead, out double elapsedMs, out int win32Error) {
        long newPos;
        if (!SetFilePointerEx(_handle, byteOffset, out newPos, 0)) {
            win32Error = Marshal.GetLastWin32Error();
            elapsedMs = 0;
            return false;
        }
        Stopwatch sw = Stopwatch.StartNew();
        uint bytesRead;
        bool ok = ReadFile(_handle, _buffer, bytesToRead, out bytesRead, IntPtr.Zero);
        sw.Stop();
        elapsedMs = sw.Elapsed.TotalMilliseconds;
        if (!ok) {
            win32Error = Marshal.GetLastWin32Error();
            return false;
        }
        if (bytesRead != bytesToRead) {
            win32Error = -2;
            return false;
        }
        win32Error = 0;
        return true;
    }

    public void CloseDisk() {
        if (_handle != new IntPtr(-1) && _handle != IntPtr.Zero) {
            CloseHandle(_handle);
            _handle = new IntPtr(-1);
        }
    }

    public void Dispose() {
        CloseDisk();
        if (_buffer != IntPtr.Zero) {
            VirtualFree(_buffer, UIntPtr.Zero, MEM_RELEASE);
            _buffer = IntPtr.Zero;
        }
    }
}
"@
}
