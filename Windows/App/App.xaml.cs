using System.Security.Cryptography;
using System.Text;
using Microsoft.UI.Xaml;

namespace VideoArchive.Desktop;

public sealed partial class DesktopApp : Application
{
    private const string ApplicationMutex = @"Local\VideoArchiveCompressor.Workflow";
    private static readonly string DefaultWorkspace = Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "VideoArchiveCompressor");
    internal static string WorkspaceDirectory { get; } = ArchiveFiles.Normalize(
        Environment.GetEnvironmentVariable("VIDEO_ARCHIVE_DATA_DIR") ?? DefaultWorkspace);
    private readonly Mutex instance = new(false, WorkspaceMutex());
    private Window? window;

    private static string WorkspaceMutex()
    {
        if (ArchiveFiles.PathComparer.Equals(WorkspaceDirectory, DefaultWorkspace)) return ApplicationMutex;
        var identity = SHA256.HashData(Encoding.UTF8.GetBytes(WorkspaceDirectory.ToUpperInvariant()));
        return $"{ApplicationMutex}.{Convert.ToHexString(identity)}";
    }

    public DesktopApp()
    {
        UnhandledException += (_, args) => NativeWindows.LogStartupFailure(args.Exception);
        InitializeComponent();
    }

    protected override void OnLaunched(LaunchActivatedEventArgs args)
    {
        try
        {
            try
            {
                if (!instance.WaitOne(0))
                {
                    NativeWindows.ShowMessage("智慧影音封存壓縮器已在執行。");
                    Exit();
                    return;
                }
            }
            catch (AbandonedMutexException) { }

            window = new MainWindow();
            window.Activate();
        }
        catch (Exception error)
        {
            NativeWindows.LogStartupFailure(error);
            NativeWindows.ShowMessage("無法開啟工作區。\n" + error.Message);
            Exit();
        }
    }
}
