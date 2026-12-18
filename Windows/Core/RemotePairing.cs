using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;

namespace VideoArchive;

internal sealed class RemotePairing : IDisposable
{
    private const string Library = "archive_pairing";
    private IntPtr session;
    public byte[] Message { get; } = new byte[33];

    public RemotePairing(string pin, bool server)
    {
        if (pin.Length != 6 || !pin.All(char.IsAsciiDigit))
            throw new InvalidOperationException("請輸入六位數 PIN 碼。");
        try { session = Start(server ? (byte)1 : (byte)0, Encoding.ASCII.GetBytes(pin), Message); }
        catch (DllNotFoundException error)
        {
            throw new InvalidOperationException("缺少配對元件。請確認使用完整的應用程式。", error);
        }
        if (session == IntPtr.Zero) throw new InvalidOperationException("無法開始配對。");
    }

    public (byte[] Client, byte[] Server) Finish(byte[] message, string fingerprint)
    {
        if (session == IntPtr.Zero || message.Length != 33 || fingerprint.Length != 64)
            throw new InvalidDataException("配對資料格式不正確。");
        var handle = session;
        session = IntPtr.Zero;
        var buffer = new byte[64];
        if (FinishNative(handle, message, Encoding.ASCII.GetBytes(fingerprint), buffer) != 1)
            throw new InvalidDataException("無法驗證配對資料。");
        var proofs = (buffer[..32], buffer[32..]);
        CryptographicOperations.ZeroMemory(buffer);
        return proofs;
    }

    public void Dispose()
    {
        if (session == IntPtr.Zero) return;
        Drop(session);
        session = IntPtr.Zero;
    }

    [DefaultDllImportSearchPaths(DllImportSearchPath.AssemblyDirectory | DllImportSearchPath.SafeDirectories)]
    [DllImport(Library, EntryPoint = "archive_pair_start", CallingConvention = CallingConvention.Cdecl)]
    private static extern IntPtr Start(byte server, byte[] pin, [Out] byte[] message);

    [DefaultDllImportSearchPaths(DllImportSearchPath.AssemblyDirectory | DllImportSearchPath.SafeDirectories)]
    [DllImport(Library, EntryPoint = "archive_pair_finish", CallingConvention = CallingConvention.Cdecl)]
    private static extern byte FinishNative(IntPtr session, byte[] message, byte[] fingerprint, [Out] byte[] proofs);

    [DefaultDllImportSearchPaths(DllImportSearchPath.AssemblyDirectory | DllImportSearchPath.SafeDirectories)]
    [DllImport(Library, EntryPoint = "archive_pair_drop", CallingConvention = CallingConvention.Cdecl)]
    private static extern void Drop(IntPtr session);
}
