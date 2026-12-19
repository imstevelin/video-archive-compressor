using System.Diagnostics;
using System.Runtime.InteropServices;
using Microsoft.UI.Xaml;

namespace VideoArchive.Desktop;

internal static class NativeWindows
{
    public static void ShowMessage(string message) => MessageBox(IntPtr.Zero, message, "媒體專案壓縮工具", 0x30);

    public static void LogStartupFailure(Exception error)
    {
        if (Environment.GetEnvironmentVariable("VIDEO_ARCHIVE_DATA_DIR") is not { } path) return;
        try { File.WriteAllText(Path.Combine(path, "startup-error.txt"), error.ToString()); }
        catch (Exception ioError) when (ioError is IOException or UnauthorizedAccessException) { }
    }

    public static void Reveal(string path)
    {
        if (Directory.Exists(path))
        {
            Process.Start(new ProcessStartInfo(path) { UseShellExecute = true });
            return;
        }
        if (!File.Exists(path)) throw new IOException($"檔案或資料夾尚未連線：{path}");
        var start = new ProcessStartInfo("explorer.exe") { UseShellExecute = false };
        start.ArgumentList.Add("/select," + path);
        Process.Start(start);
    }

    public static async Task<string?> PickFolder(Window window, string label)
    {
        var picker = new Microsoft.Windows.Storage.Pickers.FolderPicker(window.AppWindow.Id)
        {
            CommitButtonText = label
        };
        return (await picker.PickSingleFolderAsync())?.Path;
    }

    public static async Task<string[]> PickFolders(Window window, string prompt = "加入來源")
    {
        var picker = new Microsoft.Windows.Storage.Pickers.FolderPicker(window.AppWindow.Id)
        {
            CommitButtonText = prompt
        };
        return (await picker.PickMultipleFoldersAsync())?.Select(x => x.Path).ToArray() ?? [];
    }

    public static void PositionWindow(Window window)
    {
        var handle = WinRT.Interop.WindowNative.GetWindowHandle(window);
        var dpi = Math.Max(96, GetDpiForWindow(handle));
        var area = Microsoft.UI.Windowing.DisplayArea.GetFromWindowId(window.AppWindow.Id,
            Microsoft.UI.Windowing.DisplayAreaFallback.Nearest).WorkArea;
        var width = Math.Min(area.Width, (int)(1210 * dpi / 96));
        var height = Math.Min(area.Height, (int)(790 * dpi / 96));
        window.AppWindow.MoveAndResize(new Windows.Graphics.RectInt32(
            area.X + (area.Width - width) / 2, area.Y + (area.Height - height) / 2, width, height));
    }

    private static ITaskbarList3? taskbar;

    public static void SetProgress(Window window, double? fraction, bool paused)
    {
        try
        {
            if (taskbar is null)
            {
                var type = Type.GetTypeFromCLSID(new Guid("56FDF344-FD6D-11d0-958A-006097C9A090"), throwOnError: true)!;
                taskbar = (ITaskbarList3)Activator.CreateInstance(type)!;
                taskbar.HrInit();
            }
            var handle = WinRT.Interop.WindowNative.GetWindowHandle(window);
            taskbar.SetProgressState(handle, fraction is null ? 0u : paused ? 8u : 2u);
            if (fraction is double percent) taskbar.SetProgressValue(handle, (ulong)(percent * 10_000), 10_000);
        }
        catch (COMException) { }
    }

    [ComImport, Guid("EA1AFB91-9E28-4B86-90E9-9E9F8A5EEFAF"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface ITaskbarList3
    {
        void HrInit();
        void AddTab(IntPtr handle);
        void DeleteTab(IntPtr handle);
        void ActivateTab(IntPtr handle);
        void SetActiveAlt(IntPtr handle);
        void MarkFullscreenWindow(IntPtr handle, [MarshalAs(UnmanagedType.Bool)] bool fullscreen);
        void SetProgressValue(IntPtr handle, ulong completed, ulong total);
        void SetProgressState(IntPtr handle, uint flags);
    }

    [DllImport("user32.dll")] private static extern uint GetDpiForWindow(IntPtr handle);

    [DllImport("user32.dll", EntryPoint = "MessageBoxW", CharSet = CharSet.Unicode)]
    private static extern int MessageBox(IntPtr handle, string text, string caption, uint type);
}
