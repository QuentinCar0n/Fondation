using System.Diagnostics;
using System.Net;
using System.Runtime.InteropServices;
using uniffi.fondation_client_core;

namespace Fondation.App.Platform;

/// <summary>The TCP ports programs listen on, and which program started which.</summary>
internal static class OpenPorts
{
    private const int Inet = 2, Inet6 = 23, ListenersWithPid = 3;

    public static (List<PortListener> Listeners, List<ProcessParent> Parents) Read()
    {
        var names = new Dictionary<uint, string>();
        var parents = Parents(names);
        var found = new List<PortListener>();
        foreach (var family in new[] { Inet, Inet6 }) Add(family, found, names);
        return (found, parents);
    }

    private static void Add(int family, List<PortListener> into, Dictionary<uint, string> names)
    {
        var size = 0;
        _ = GetExtendedTcpTable(0, ref size, false, family, ListenersWithPid, 0);
        if (size == 0) return;
        // A port may open meanwhile.
        size += 4096;
        var table = Marshal.AllocHGlobal(size);
        try
        {
            if (GetExtendedTcpTable(table, ref size, false, family, ListenersWithPid, 0) != 0) return;
            // MIB_TCPROW_OWNER_PID: state, address, port, remote address, remote port, process. The one of IPv6: address (16),
            // scope, port, remote address (16), scope, port, state, process.
            var (row, port, pid, bytes) = family == Inet ? (24, 8, 20, 4) : (56, 20, 52, 16);
            var address = family == Inet ? 4 : 0;
            for (var i = 0; i < Marshal.ReadInt32(table); i++)
            {
                var at = table + 4 + i * row;
                var host = new byte[bytes];
                Marshal.Copy(at + address, host, 0, bytes);
                var ip = new IPAddress(host);
                // The port is written the way of the network, in the two low bytes.
                var number = (ushort)((Marshal.ReadByte(at + port) << 8) | Marshal.ReadByte(at + port + 1));
                var process = (uint)Marshal.ReadInt32(at + pid);
                into.Add(new(process, names.GetValueOrDefault(process) ?? "", family == Inet ? ip.ToString() : $"[{ip}]", number));
            }
        }
        finally { Marshal.FreeHGlobal(table); }
    }

    private static List<ProcessParent> Parents(Dictionary<uint, string> names)
    {
        var list = new List<ProcessParent>();
        // TH32CS_SNAPPROCESS.
        var all = CreateToolhelp32Snapshot(2, 0);
        if (all == -1) return list;
        try
        {
            var entry = new Entry { Size = (uint)Marshal.SizeOf<Entry>() };
            for (var more = Process32First(all, ref entry); more; more = Process32Next(all, ref entry))
            {
                names[entry.Id] = Path.GetFileNameWithoutExtension(entry.File);
                list.Add(new(entry.Id, entry.Parent));
            }
        }
        finally { CloseHandle(all); }
        return list;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct Entry
    {
        public uint Size, Usage, Id;
        public nint Heap;
        public uint Module, Threads, Parent;
        public int Priority;
        public uint Flags;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 260)] public string File;
    }

    [DllImport("iphlpapi.dll")]
    private static extern int GetExtendedTcpTable(nint table, ref int size, [MarshalAs(UnmanagedType.Bool)] bool sorted, int family, int what, int reserved);

    [DllImport("kernel32.dll")]
    private static extern nint CreateToolhelp32Snapshot(uint flags, uint process);

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, EntryPoint = "Process32FirstW")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool Process32First(nint all, ref Entry entry);

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, EntryPoint = "Process32NextW")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool Process32Next(nint all, ref Entry entry);

    [DllImport("kernel32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool CloseHandle(nint handle);
}

/// <summary>How busy this PC is (MachineLoadProbe). The processors are measured between two calls.</summary>
internal sealed class LoadProbe
{
    private (long Idle, long All)? last;

    public MachineLoad Read()
    {
        double? cpu = null;
        if (GetSystemTimes(out var idle, out var kernel, out var user))
        {
            // The time of the kernel holds the idle one.
            var all = kernel + user;
            if (last is { } l && all > l.All) cpu = Math.Clamp(1 - (double)(idle - l.Idle) / (all - l.All), 0, 1);
            last = (idle, all);
        }
        var memory = new MemoryStatus { Length = (uint)Marshal.SizeOf<MemoryStatus>() };
        _ = GlobalMemoryStatusEx(ref memory);
        ulong free = 0, total = 0;
        try
        {
            var disk = new DriveInfo(Path.GetPathRoot(Environment.SystemDirectory) ?? "C:\\");
            (free, total) = ((ulong)disk.AvailableFreeSpace, (ulong)disk.TotalSize);
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { }
        return new(cpu, (uint)Environment.ProcessorCount, memory.Total - memory.Free, memory.Total, free, total);
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct MemoryStatus
    {
        public uint Length, Load;
        public ulong Total, Free, PageTotal, PageFree, VirtualTotal, VirtualFree, Extended;
    }

    [DllImport("kernel32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetSystemTimes(out long idle, out long kernel, out long user);

    [DllImport("kernel32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GlobalMemoryStatusEx(ref MemoryStatus status);
}
