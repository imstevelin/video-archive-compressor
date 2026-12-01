using System.Diagnostics;
using System.Net.Http;
using System.Reflection;
using System.Text.Json;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Windows.Security.Credentials;

namespace VideoArchive.Desktop;

internal sealed partial class MainWindow
{
    private readonly NavigationViewItem aboutPage = new() { Content = "關於", Icon = new SymbolIcon(Symbol.Help) };
    private readonly Border aboutSurface = new();
    private bool inAbout;
    private readonly TextBlock updateStatus = Secondary("檢查 GitHub 上的最新正式版本。", 14, wrap: true);
    private readonly ProgressBar updateProgress = new() { Minimum = 0, Maximum = 100, Visibility = Visibility.Collapsed };
    private readonly Button checkUpdate = new() { Content = "檢查版本更新" };
    private readonly Button installUpdate = new() { Content = "下載並安裝…", Visibility = Visibility.Collapsed };
    private readonly Button cancelUpdate = new() { Content = "取消下載", Visibility = Visibility.Collapsed };
    private readonly DispatcherTimer updateTimer = new() { Interval = TimeSpan.FromHours(1) };
    private UpdatePreferences updatePreferences = new();
    private ReleaseUpdate? availableUpdate;
    private bool updateBusy;
    private CancellationTokenSource? updateCancel;
    private static string CurrentVersion => typeof(MainWindow).Assembly.GetCustomAttribute<AssemblyInformationalVersionAttribute>()?
        .InformationalVersion.Split('+')[0] ?? "0.0.0";
    private string UpdateSettingsPath => Path.Combine(DesktopApp.WorkspaceDirectory, "updates.json");
    private const string CredentialResource = "VideoArchiveCompressor.GitHubUpdates";

    private void BuildAbout()
    {
        try
        {
            if (File.Exists(UpdateSettingsPath))
                updatePreferences = JsonSerializer.Deserialize<UpdatePreferences>(File.ReadAllText(UpdateSettingsPath)) ?? new();
        }
        catch (Exception error) { updateStatus.Text = "無法讀取更新設定：" + error.Message; }
        var form = new StackPanel { Spacing = 16, MaxWidth = 720, HorizontalAlignment = HorizontalAlignment.Left };
        form.Children.Add(Text("影片歸檔壓縮器", 24, strong: true));
        form.Children.Add(Secondary("版本 " + CurrentVersion, 14));
        form.Children.Add(Text("將影片、音訊與 RAW 相片壓縮封存，保留專案資料夾結構與附件，並驗證輸出，協助節省儲存空間。", 15, wrap: true));
        form.Children.Add(Text("作者：林久翔", 15));
        form.Children.Add(new HyperlinkButton { Content = "imstevelin@gmail.com", NavigateUri = new Uri("mailto:imstevelin@gmail.com"), Padding = new Thickness(0) });
        form.Children.Add(new HyperlinkButton { Content = ReleaseUpdater.ProjectUrl, NavigateUri = new Uri(ReleaseUpdater.ProjectUrl), Padding = new Thickness(0) });
        form.Children.Add(Text("版本更新", 18, strong: true));
        var automatic = new CheckBox { Content = "自動檢查版本更新", IsChecked = updatePreferences.Automatic };
        AutomationProperties.SetAutomationId(automatic, "AutoCheckUpdates");
        automatic.Click += (_, _) =>
        {
            var old = updatePreferences.Automatic;
            updatePreferences.Automatic = automatic.IsChecked == true;
            try { SaveUpdatePreferences(); }
            catch (Exception error) { updatePreferences.Automatic = old; automatic.IsChecked = old; updateStatus.Text = error.Message; }
            if (updatePreferences.Automatic) _ = CheckUpdates(manual: false);
        };
        form.Children.Add(automatic);
        form.Children.Add(Secondary("每天至多自動檢查一次正式 Release。安裝前會詢問；封存設定與工作紀錄會保留。", 13, wrap: true));
        var buttons = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        buttons.Children.Add(checkUpdate); buttons.Children.Add(installUpdate); buttons.Children.Add(cancelUpdate);
        form.Children.Add(buttons); form.Children.Add(updateProgress); form.Children.Add(updateStatus);
        AutomationProperties.SetAutomationId(checkUpdate, "CheckUpdates");
        AutomationProperties.SetAutomationId(updateStatus, "UpdateStatus");
        checkUpdate.Click += async (_, _) => await CheckUpdates(manual: true);
        installUpdate.Click += async (_, _) => await ConsentToUpdate();
        cancelUpdate.Click += (_, _) => updateCancel?.Cancel();
        var credentials = new StackPanel { Spacing = 10 };
        credentials.Children.Add(Secondary("私人專案需要具備此儲存庫 Contents 唯讀權限的 GitHub 權杖，儲存在 Windows 認證管理員。公開專案可留空。", 13, wrap: true));
        var password = new PasswordBox { Header = "GitHub 存取權杖" };
        credentials.Children.Add(password);
        var credentialButtons = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        var save = new Button { Content = "儲存權杖" };
        var removeToken = new Button { Content = "移除權杖" };
        save.Click += (_, _) =>
        {
            if (updateBusy || string.IsNullOrWhiteSpace(password.Password)) return;
            try
            {
                new PasswordVault().Add(new PasswordCredential(CredentialResource, "github", password.Password.Trim()));
                password.Password = ""; updateStatus.Text = "GitHub 權杖已存入 Windows 認證管理員。";
            }
            catch (Exception error) { updateStatus.Text = "無法儲存權杖：" + error.Message; }
        };
        removeToken.Click += (_, _) =>
        {
            if (updateBusy) return;
            try
            {
                var vault = new PasswordVault();
                foreach (var item in vault.RetrieveAll().Where(x => x.Resource == CredentialResource)) vault.Remove(item);
                updateStatus.Text = "已移除 GitHub 權杖。";
            }
            catch (Exception error) { updateStatus.Text = "無法移除權杖：" + error.Message; }
        };
        credentialButtons.Children.Add(save); credentialButtons.Children.Add(removeToken); credentials.Children.Add(credentialButtons);
        form.Children.Add(new Expander { Header = "私人 GitHub 專案存取設定", Content = credentials, HorizontalAlignment = HorizontalAlignment.Stretch });
        aboutSurface.Child = new ScrollViewer { Content = form, VerticalScrollBarVisibility = ScrollBarVisibility.Auto };
        root.Loaded += (_, _) => { updateTimer.Start(); _ = CheckUpdates(manual: false); };
        updateTimer.Tick += (_, _) => { _ = CheckUpdates(manual: false); };
        Closed += (_, _) => { updateTimer.Stop(); updateCancel?.Cancel(); };
    }

    private void SaveUpdatePreferences()
    {
        Directory.CreateDirectory(DesktopApp.WorkspaceDirectory);
        var stage = UpdateSettingsPath + "." + Guid.NewGuid().ToString("N");
        try { File.WriteAllText(stage, JsonSerializer.Serialize(updatePreferences)); File.Move(stage, UpdateSettingsPath, true); }
        finally { if (File.Exists(stage)) File.Delete(stage); }
    }
    private static string? UpdateToken()
    {
        var vault = new PasswordVault();
        var item = vault.RetrieveAll().FirstOrDefault(x => x.Resource == CredentialResource && x.UserName == "github");
        if (item is null) return null;
        item.RetrievePassword(); return item.Password;
    }
    private static HttpClient UpdateClient() => new(new HttpClientHandler { AllowAutoRedirect = false }) { Timeout = TimeSpan.FromMinutes(30) };
    private void UpdateControls()
    {
        checkUpdate.IsEnabled = installUpdate.IsEnabled = !updateBusy;
        installUpdate.Visibility = Show(availableUpdate is not null);
        // Keep archive actions disabled only while downloading/installing, not during a routine check.
        Refresh();
    }
    private async Task CheckUpdates(bool manual)
    {
        if (updateBusy || (!manual && (!updatePreferences.Automatic || DateTimeOffset.UtcNow - updatePreferences.LastCheck < TimeSpan.FromDays(1)))) return;
        updateBusy = true; updateStatus.Text = "正在檢查 GitHub Release…"; UpdateControls();
        try
        {
            using var client = UpdateClient();
            using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(45));
            availableUpdate = await new ReleaseUpdater(client).Check(CurrentVersion,
                WindowsUpdateInstaller.IsMsiInstall ? ReleaseUpdater.WindowsInstaller : ReleaseUpdater.WindowsPortable, UpdateToken(), timeout.Token);
            updatePreferences.LastCheck = DateTimeOffset.UtcNow; SaveUpdatePreferences();
            updateStatus.Text = availableUpdate is null ? $"目前已是最新正式版本（{CurrentVersion}）。" : $"發現新版本 {availableUpdate.Version}。";
        }
        catch (Exception error)
        {
            updateStatus.Text = "檢查失敗：" + error.Message;
            if (!manual) { updatePreferences.LastCheck = DateTimeOffset.UtcNow; try { SaveUpdatePreferences(); } catch (Exception saveError) when (saveError is IOException or UnauthorizedAccessException) { } }
        }
        finally { updateBusy = false; UpdateControls(); }
        if (availableUpdate is not null) await ConsentToUpdate();
    }
    private async Task ConsentToUpdate()
    {
        if (availableUpdate is null || updateBusy) return;
        try
        {
            var release = availableUpdate;
            var notes = release.Notes.Length > 2500 ? release.Notes[..2500] : release.Notes;
            var choice = await Choose("發現新版本 " + release.Version,
                notes + "\n\n同意後將下載、驗證安裝檔，關閉並重新開啟軟體。請先停止工作。", "下載並安裝");
            if (choice != ContentDialogResult.Primary) return;
            if (Busy) { updateStatus.Text = "請先完成或停止目前工作，再安裝更新。"; return; }
            updateBusy = true;
            updateCancel = new();
            cancelUpdate.Visibility = updateProgress.Visibility = Visibility.Visible;
            UpdateControls();
            var work = Path.Combine(Path.GetTempPath(), "ArchiveUpdate-" + Guid.NewGuid().ToString("N"));
            Directory.CreateDirectory(work);
            var handedOff = false;
            try
            {
                var file = Path.Combine(work, WindowsUpdateInstaller.IsMsiInstall ? "update.msi" : "update.zip");
                updateStatus.Text = "正在下載 " + release.Version + "…";
                using var client = UpdateClient();
                await new ReleaseUpdater(client).Download(release, file, UpdateToken(),
                    new Progress<double>(x => updateProgress.Value = x * 100), updateCancel.Token);
                updateStatus.Text = "正在驗證並準備安裝…";
                var script = await Task.Run(() => WindowsUpdateInstaller.Prepare(file, work, release.Version), updateCancel.Token);
                updateCancel.Token.ThrowIfCancellationRequested();
                if (ArchiveBusy) throw new IOException("目前有工作正在執行，請在工作結束後重試。");
                store.Save(archive);
                WindowsUpdateInstaller.Launch(script);
                handedOff = true;
                closeReady = true;
                Close();
                Application.Current.Exit();
            }
            finally { if (!handedOff) {
                    try {
                        var marker = Path.Combine(work, "staged-path.txt");
                        if (File.Exists(marker) && Directory.Exists(File.ReadAllText(marker))) Directory.Delete(File.ReadAllText(marker), true);
                        Directory.Delete(work, true);
                    } catch (Exception error) when (error is IOException or UnauthorizedAccessException) { }
                } }
        }
        catch (OperationCanceledException) { updateStatus.Text = "已取消下載更新。"; }
        catch (Exception error) { updateStatus.Text = "更新失敗：" + error.Message; }
        finally
        {
            updateBusy = false; updateCancel?.Dispose(); updateCancel = null;
            cancelUpdate.Visibility = updateProgress.Visibility = Visibility.Collapsed; UpdateControls();
        }
    }
    private sealed class UpdatePreferences
    {
        public bool Automatic { get; set; } = true;
        public DateTimeOffset LastCheck { get; set; }
    }
}
