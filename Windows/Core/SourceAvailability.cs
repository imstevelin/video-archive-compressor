namespace VideoArchive;

public sealed class SourceOfflineException(string path, Exception? cause = null) :
    IOException($"來源素材暫時無法使用：{path}", cause);

internal static class SourceAvailability
{
    // A cloud placeholder can still have a name and size while its data is absent.
    private const FileAttributes RecallOnDataAccess = (FileAttributes)0x00400000;

    public static bool IsOffline(string path)
    {
        try
        {
            var attributes = File.GetAttributes(path);
            return (attributes & (FileAttributes.Offline | RecallOnDataAccess | FileAttributes.Directory)) != 0;
        }
        catch (IOException error) { return IsOfflineError(error); }
        catch (UnauthorizedAccessException) { return false; }
    }

    public static bool IsOfflineError(IOException error)
    {
        if (error is SourceOfflineException) return true;
        if (error is FileNotFoundException or DirectoryNotFoundException) return true;
        if (!OperatingSystem.IsWindows() || (uint)error.HResult >> 16 != 0x8007) return false;

        return (error.HResult & 0xffff) switch
        {
            2 or 3 => true,                    // File/path missing
            21 or 55 or 1167 => true,           // Device not ready or disconnected
            53 or 64 or 67 or 121 or 1231 or 1232 => true, // Network path, timeout or disconnection
            362 or 388 => true,                 // Cloud provider unavailable or offline
            4350 or 4351 => true,               // Offline file or inactive remote storage
            _ => false
        };
    }
}
