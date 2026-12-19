using System.Net;
using System.Net.NetworkInformation;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using System.Text;
using System.Text.Json;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;

namespace VideoArchive.Desktop;

internal sealed partial class MainWindow
{
    private sealed record RemoteSettings(byte[]? Identity, RemotePeer[] Peers, RemoteClient[] Clients, string? HostName = null);
    private sealed record RemoteDraft(string? Path = null, string Recipe = "balanced", string? Container = null);

    private readonly NavigationViewItem remotePage = new()
    {
        Content = "遠端操控", Icon = new FontIcon { Glyph = "\uE7F4" }
    };
    private readonly Grid remoteSurface = new() { RowSpacing = 10, ColumnSpacing = 16 };
    private readonly ListView remotePeers = new() { SelectionMode = ListViewSelectionMode.Single };
    private readonly ListView remoteFiles = new() { SelectionMode = ListViewSelectionMode.None };
    private readonly ListView remoteJobs = new() { SelectionMode = ListViewSelectionMode.None };
    private readonly TabView remoteTabs = new() { IsAddTabButtonVisible = false };
    private readonly TextBlock remoteStatus = Secondary("", 14, wrap: true);
    private readonly TextBlock remotePath = Secondary("磁碟", 14, wrap: true);
    private readonly TextBlock remoteWork = Secondary("", 14, wrap: true);
    private readonly InfoBar remoteNotice = new() { IsClosable = true, Severity = InfoBarSeverity.Warning };
    private readonly Button remotePair = new();
    private readonly Button remoteHost = new();
    private readonly Button remoteDeviceOptions = new();
    private readonly StackPanel remoteEmpty = new() { Spacing = 8, Margin = new Thickness(20, 20, 20, 0) };
    private readonly TextBlock remoteDeviceName = Text("", 20, strong: true);
    private Grid? remoteDevicePane;
    private readonly Button remoteRoots = new();
    private readonly Button remoteUp = new();
    private readonly Button remoteFilePrevious = new();
    private readonly Button remoteFileNext = new();
    private readonly Button remoteScan = new();
    private readonly Button remoteStart = new();
    private readonly Button remoteJobPrevious = new();
    private readonly Button remoteJobNext = new();
    private readonly ProgressBar remoteProgress = new() { Maximum = 1 };
    private readonly Dictionary<Guid, RemoteDraft> remoteDrafts = [];
    private readonly List<long> remotePinAttempts = [];
    private readonly DispatcherTimer remoteTimer = new() { Interval = TimeSpan.FromSeconds(2) };
    private RemoteSettings remoteSettings = new(null, [], []);
    private string? remoteSettingsError;
    private RemoteTransport? remoteListener;
    private RemoteDirectory? remoteDirectory;
    private RemoteStatus? remoteSnapshot;
    private Guid archiveRunId = Guid.NewGuid();
    private RemotePeer? remoteSelected;
    private ComboBox? remoteRecipe;
    private ComboBox? remoteFormat;
    private string remotePin = "";
    private long remotePinExpiry;
    private int remoteFilePage;
    private int remoteJobPage;
    private bool inRemote;
    private bool remoteBusy;
    private bool remoteOnline;
    private bool remotePolling;
    private bool remoteHostReady;
    private bool pollingRemoteConnections;
    private readonly Dictionary<Guid, bool> remoteConnections = [];
    private readonly Dictionary<Guid, (TextBlock Name, TextBlock Status)> remotePeerLabels = [];
    private string RemoteHostName => remoteSettings.HostName ?? Environment.MachineName;
    private bool renderingRemote;

    private string RemoteFilePath => Path.Combine(DesktopApp.WorkspaceDirectory, "remote-devices.json");
    private RemoteDraft CurrentRemoteDraft => remoteSelected is { } peer
        ? remoteDrafts.GetValueOrDefault(peer.Id) ?? new() : new();

    private void BuildRemote()
    {
        try
        {
            if (File.Exists(RemoteFilePath))
                remoteSettings = JsonSerializer.Deserialize<RemoteSettings>(File.ReadAllBytes(RemoteFilePath))
                    ?? throw new InvalidDataException();
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or JsonException)
        {
            remoteSettingsError = "無法讀取已配對裝置。請檢查應用程式資料夾的存取權限。";
        }

        Configure(remotePair, "配對裝置", "\uE710", PairRemote);
        Configure(remoteHost, "接收連線", "\uE701", ShowRemoteHosting);
        Label(remoteDeviceOptions, "裝置選項", "\uE712");
        var options = new MenuFlyout();
        var forget = new MenuFlyoutItem { Text = "忘記此裝置…" };
        forget.Click += async (_, _) => await ForgetRemote();
        options.Items.Add(forget);
        remoteDeviceOptions.Flyout = options;
        Configure(remoteRoots, "磁碟", "\uEDA2", () => BrowseRemote(null));
        Configure(remoteUp, "上一層", "\uE74A", () => BrowseRemote(remoteDirectory?.Parent));
        Configure(remoteScan, "掃描此專案資料夾", "\uE721", ScanRemote);
        Configure(remoteStart, "開始封存", "\uE768", StartRemote);
        Configure(remoteFilePrevious, "上一頁", "\uE76B", () => BrowseRemote(remoteDirectory?.Path, remoteFilePage - 1));
        Configure(remoteFileNext, "下一頁", "\uE76C", () => BrowseRemote(remoteDirectory?.Path, remoteFilePage + 1));
        Configure(remoteJobPrevious, "上一頁", "\uE76B", () => SetRemoteJobPage(remoteJobPage - 1));
        Configure(remoteJobNext, "下一頁", "\uE76C", () => SetRemoteJobPage(remoteJobPage + 1));
        remoteStart.Style = remoteScan.Style = (Style)Application.Current.Resources["AccentButtonStyle"];
        remoteRecipe = RemotePicker("方案", ["最高畫質", "平衡", "最小檔案", "主機的自訂方案"]);
        remoteFormat = RemotePicker("影片格式", ["依方案", "MP4", "MOV", "MKV"]);
        remoteRecipe.SelectionChanged += (_, _) => UpdateRemoteDraft();
        remoteFormat.SelectionChanged += (_, _) => UpdateRemoteDraft();

        remoteSurface.ColumnDefinitions.Add(new() { Width = new GridLength(165) });
        remoteSurface.ColumnDefinitions.Add(new() { Width = new GridLength(1, GridUnitType.Star) });
        remoteSurface.RowDefinitions.Add(new() { Height = GridLength.Auto });
        remoteSurface.RowDefinitions.Add(new() { Height = GridLength.Auto });
        remoteSurface.RowDefinitions.Add(new() { Height = new GridLength(1, GridUnitType.Star) });
        remotePair.Style = (Style)Application.Current.Resources["AccentButtonStyle"];
        var tools = RemoteRow(remotePair, remoteHost);
        Place(remoteSurface, tools, 0);
        Grid.SetColumnSpan(tools, 2);
        Place(remoteSurface, remoteNotice, 1);
        Grid.SetColumnSpan(remoteNotice, 2);

        var peers = RemoteListPanel(Text("已配對裝置", 14, strong: true), remotePeers, null);
        Place(remoteSurface, peers, 2);

        var selectedHeader = new Grid { ColumnSpacing = 12 };
        selectedHeader.ColumnDefinitions.Add(new() { Width = new GridLength(1, GridUnitType.Star) });
        selectedHeader.ColumnDefinitions.Add(new() { Width = GridLength.Auto });
        var identity = new StackPanel { Spacing = 4 };
        identity.Children.Add(remoteDeviceName);
        identity.Children.Add(remoteStatus);
        selectedHeader.Children.Add(identity);
        selectedHeader.Children.Add(remoteDeviceOptions);
        Grid.SetColumn(remoteDeviceOptions, 1);
        remoteDevicePane = RemoteListPanel(selectedHeader, remoteTabs, null);
        Place(remoteSurface, remoteDevicePane, 2);
        Grid.SetColumn(remoteDevicePane, 1);

        remoteEmpty.Children.Add(new FontIcon { Glyph = "\uE7F4", FontSize = 28, HorizontalAlignment = HorizontalAlignment.Left });
        remoteEmpty.Children.Add(Text("選擇裝置", 20, strong: true));
        remoteEmpty.Children.Add(Secondary("配對裝置後，即可瀏覽遠端檔案與封存工作。", 14, wrap: true));
        Place(remoteSurface, remoteEmpty, 2);
        Grid.SetColumn(remoteEmpty, 1);

        var browseHeader = new StackPanel { Spacing = 8 };
        browseHeader.Children.Add(RemoteRow(remoteRoots, remoteUp));
        browseHeader.Children.Add(remotePath);
        var browseFooter = new StackPanel { Spacing = 8 };
        browseFooter.Children.Add(RemoteRow(remoteFilePrevious, remoteFileNext));
        browseFooter.Children.Add(remoteScan);
        remoteTabs.TabItems.Add(new TabViewItem
        {
            Header = "檔案", IsClosable = false,
            Content = RemoteListPanel(browseHeader, remoteFiles, browseFooter)
        });
        var taskHeader = new StackPanel { Spacing = 8 };
        taskHeader.Children.Add(remoteWork);
        taskHeader.Children.Add(remoteProgress);
        var taskFooter = new StackPanel { Spacing = 8 };
        taskFooter.Children.Add(RemoteRow(remoteJobPrevious, remoteJobNext));
        taskFooter.Children.Add(RemoteRow(remoteRecipe, remoteFormat, remoteStart));
        remoteTabs.TabItems.Add(new TabViewItem
        {
            Header = "任務", IsClosable = false,
            Content = RemoteListPanel(taskHeader, remoteJobs, taskFooter)
        });
        remoteTabs.SelectedIndex = 0;

        remotePeers.SelectionChanged += async (_, _) =>
        {
            if (renderingRemote) return;
            var id = (remotePeers.SelectedItem as ListViewItem)?.Tag as Guid?;
            await SelectRemote(remoteSettings.Peers.FirstOrDefault(peer => peer.Id == id));
        };
        remoteTimer.Tick += async (_, _) => await Task.WhenAll(PollRemote(), PollRemoteConnections());
        Closed += (_, _) =>
        {
            remoteTimer.Stop();
            StopRemoteHost();
        };
        RenderRemotePeers();
        UpdateRemoteButtons();
    }

    private static ComboBox RemotePicker(string header, string[] items) =>
        new() { Header = header, ItemsSource = items, SelectedIndex = 0 };

    private static StackPanel RemoteRow(params UIElement[] children)
    {
        var panel = new StackPanel { Spacing = 8, Orientation = Orientation.Horizontal };
        foreach (var child in children) panel.Children.Add(child);
        return panel;
    }

    private static Grid RemoteListPanel(FrameworkElement header, FrameworkElement body, FrameworkElement? footer)
    {
        var grid = new Grid { RowSpacing = 8 };
        grid.RowDefinitions.Add(new() { Height = GridLength.Auto });
        grid.RowDefinitions.Add(new() { Height = new GridLength(1, GridUnitType.Star) });
        grid.RowDefinitions.Add(new() { Height = GridLength.Auto });
        Place(grid, header, 0);
        Place(grid, body, 1);
        if (footer is not null) Place(grid, footer, 2);
        return grid;
    }

    private void SetRemotePage(bool visible)
    {
        if (visible == inRemote) return;
        inRemote = visible;
        if (!visible) { remoteTimer.Stop(); return; }
        remoteTimer.Start();
        if (remoteSettingsError is { } error) ShowRemoteError(error);
        if (remoteSelected is null && remotePeers.Items.Count > 0) remotePeers.SelectedIndex = 0;
        else _ = PollRemote();
    }

    private void RenderRemotePeers()
    {
        renderingRemote = true;
        remotePeers.Items.Clear();
        remotePeerLabels.Clear();
        foreach (var peer in remoteSettings.Peers)
        {
            var label = new StackPanel { Spacing = 4 };
            var name = Text(peer.Name, 14, strong: true);
            var status = Secondary(RemoteConnectionLabel(peer.Id), 12);
            label.Children.Add(name);
            label.Children.Add(status);
            remotePeerLabels[peer.Id] = (name, status);
            var item = new ListViewItem { Content = label, Tag = peer.Id };
            remotePeers.Items.Add(item);
            if (remoteSelected?.Id == peer.Id) remotePeers.SelectedItem = item;
        }
        renderingRemote = false;
    }

    private async Task SelectRemote(RemotePeer? peer)
    {
        remoteSelected = peer;
        remoteDeviceName.Text = peer?.Name ?? "";
        remoteDirectory = null;
        remoteSnapshot = null;
        remoteFilePage = remoteJobPage = 0;
        remoteOnline = false;
        remoteNotice.IsOpen = false;
        remoteFiles.Items.Clear();
        remoteJobs.Items.Clear();
        remotePath.Text = "磁碟";
        remoteWork.Text = "";
        remoteProgress.Value = 0;
        remoteStatus.Text = peer is null ? "" : $"{peer.Ip}　·　連線中…";
        renderingRemote = true;
        remoteRecipe!.SelectedIndex = Array.IndexOf(RemoteRecipes, CurrentRemoteDraft.Recipe);
        remoteFormat!.SelectedIndex = Array.IndexOf(RemoteFormats, CurrentRemoteDraft.Container);
        renderingRemote = false;
        UpdateRemoteButtons();
        if (peer is null) return;
        await BrowseRemote(CurrentRemoteDraft.Path);
        await PollRemote();
    }

    private static readonly string[] RemoteRecipes = ["quality", "balanced", "small", "custom"];
    private static readonly string?[] RemoteFormats = [null, "mp4", "mov", "mkv"];

    private void UpdateRemoteDraft()
    {
        if (renderingRemote || remoteSelected is not { } peer ||
            remoteRecipe is not { SelectedIndex: >= 0 } recipe || remoteFormat is not { SelectedIndex: >= 0 } format) return;
        remoteDrafts[peer.Id] = CurrentRemoteDraft with
        {
            Recipe = RemoteRecipes[recipe.SelectedIndex], Container = RemoteFormats[format.SelectedIndex]
        };
    }

    private async Task PairRemote()
    {
        var ip = new TextBox { Header = "IP 位址", PlaceholderText = "例如 192.168.1.20", MinWidth = 310 };
        var pin = new PasswordBox { Header = "六位數 PIN", MaxLength = 6 };
        AutomationProperties.SetAutomationId(ip, "RemotePairAddress");
        AutomationProperties.SetAutomationId(pin, "RemotePairPin");
        var message = new InfoBar { Severity = InfoBarSeverity.Warning, IsClosable = false };
        var waiting = new ProgressRing { IsActive = false, Visibility = Visibility.Collapsed };
        var form = new StackPanel { Spacing = 10 };
        form.Children.Add(Secondary("在遠端裝置開啟「接收連線」，再輸入該裝置的 IP 和 PIN。", 14, wrap: true));
        form.Children.Add(ip);
        form.Children.Add(pin);
        form.Children.Add(message);
        form.Children.Add(waiting);
        var dialog = RemoteDialog("配對裝置", form, "配對", "取消");
        RemotePeer? paired = null;
        void UpdateInputs() => dialog.IsPrimaryButtonEnabled = !string.IsNullOrWhiteSpace(ip.Text) && pin.Password.Length == 6;
        ip.TextChanged += (_, _) => UpdateInputs();
        pin.PasswordChanged += (_, _) => UpdateInputs();
        UpdateInputs();
        dialog.PrimaryButtonClick += async (_, args) =>
        {
            var deferral = args.GetDeferral();
            message.IsOpen = false;
            waiting.IsActive = true;
            waiting.Visibility = Visibility.Visible;
            dialog.IsPrimaryButtonEnabled = ip.IsEnabled = pin.IsEnabled = false;
            try
            {
                if (!IPAddress.TryParse(ip.Text.Trim(), out var address))
                    throw new InvalidOperationException("請輸入遠端裝置的 IPv4 或 IPv6 位址。");
                var devices = remoteSettings.Peers;
                var (reply, hash) = await RemoteTransport.Pair(address, pin.Password, RemoteHostName,
                    fingerprint => devices.FirstOrDefault(device => device.Fingerprint == fingerprint)?.Credential);
                if (reply.Name is not { } name || reply.Credential is not { } credential)
                    throw new IOException("遠端裝置回傳了無法讀取的資料。");
                var previous = remoteSettings.Peers.FirstOrDefault(peer => peer.Fingerprint == hash);
                var device = new RemotePeer(previous?.Id ?? Guid.NewGuid(), address.ToString(),
                    name, hash, credential);
                SaveRemoteSettings(remoteSettings with
                {
                    Peers = [.. remoteSettings.Peers.Where(peer => peer.Fingerprint != hash), device]
                });
                paired = device;
            }
            catch (Exception error)
            {
                args.Cancel = true;
                message.Message = error.Message;
                message.IsOpen = true;
            }
            finally
            {
                waiting.IsActive = false;
                waiting.Visibility = Visibility.Collapsed;
                ip.IsEnabled = pin.IsEnabled = true;
                UpdateInputs();
                deferral.Complete();
            }
        };
        if (await dialog.ShowAsync() == ContentDialogResult.Primary && paired is not null)
        {
            await SelectRemote(paired);
            RenderRemotePeers();
        }
    }

    private string RemoteConnectionLabel(Guid id) => remoteConnections.TryGetValue(id, out var online)
        ? online ? "已連線" : "離線" : "檢查中…";

    private async Task PollRemoteConnections()
    {
        if (!inRemote || pollingRemoteConnections) return;
        pollingRemoteConnections = true;
        try
        {
            await Task.WhenAll(remoteSettings.Peers.Select(async peer =>
            {
                try
                {
                    var reply = await SendRemote(peer, new("status", SummaryOnly: true));
                    RecordRemoteConnection(peer, reply.Name, online: true);
                }
                catch (Exception error) when (error is IOException or InvalidOperationException or FormatException)
                {
                    RecordRemoteConnection(peer, null, online: false);
                }
            }));
        }
        finally { pollingRemoteConnections = false; }
    }

    private void RecordRemoteConnection(RemotePeer peer, string? hostName, bool online)
    {
        var current = remoteSettings.Peers.FirstOrDefault(item =>
            item.Id == peer.Id && item.Ip == peer.Ip && item.Credential == peer.Credential);
        if (current is null) return;
        remoteConnections[peer.Id] = online;
        if (remotePeerLabels.TryGetValue(peer.Id, out var row)) row.Status.Text = RemoteConnectionLabel(peer.Id);
        if (string.IsNullOrWhiteSpace(hostName) || hostName == current.Name) return;
        var renamed = current with { Name = hostName };
        try
        {
            SaveRemoteSettings(remoteSettings with
            {
                Peers = remoteSettings.Peers.Select(item => item.Id == peer.Id ? renamed : item).ToArray()
            });
            if (remotePeerLabels.TryGetValue(peer.Id, out row)) row.Name.Text = hostName;
            if (remoteSelected?.Id == peer.Id)
            {
                remoteSelected = renamed;
                remoteDeviceName.Text = hostName;
            }
        }
        catch (Exception error) { ShowRemoteError(error.Message); }
    }

    private async Task ForgetRemote()
    {
        if (remoteSelected is not { } peer ||
            await Choose("忘記裝置", $"從清單移除「{peer.Name}」？若要撤銷主機授權，請在該主機移除配對。", "忘記") != ContentDialogResult.Primary) return;
        try
        {
            SaveRemoteSettings(remoteSettings with { Peers = remoteSettings.Peers.Where(item => item.Id != peer.Id).ToArray() });
            remoteDrafts.Remove(peer.Id);
            remoteConnections.Remove(peer.Id);
            await SelectRemote(remoteSettings.Peers.FirstOrDefault());
            RenderRemotePeers();
        }
        catch (Exception error) { ShowRemoteError(error.Message); }
    }

    private async Task ShowRemoteHosting()
    {
        var toggle = new ToggleSwitch { Header = "準備接收連線", IsOn = remoteListener is not null };
        var hostName = new TextBox { Header = "主機名稱", Text = RemoteHostName, MaxLength = 80 };
        AutomationProperties.SetAutomationId(hostName, "RemoteHostName");
        var saveName = new Button { Content = "儲存名稱" };
        var confirmFirewall = new Button { Content = "已允許，開始接收" };
        var openFirewall = new Button { Content = "防火牆設定…" };
        var preparation = new StackPanel { Spacing = 8 };
        preparation.Children.Add(Secondary("請先在 Windows 防火牆允許本程式。完成後即可顯示配對 PIN。", 14, wrap: true));
        preparation.Children.Add(RemoteRow(openFirewall, confirmFirewall));
        var data = new StackPanel { Spacing = 7 };
        var pinText = Text("", 22, strong: true);
        data.Children.Add(Secondary($"IP 位址　{RemoteAddresses()}", 14, wrap: true));
        data.Children.Add(pinText);
        data.Children.Add(Secondary("PIN 每十分鐘更新。已配對的裝置可繼續連線。", 13, wrap: true));
        var allowed = new StackPanel { Spacing = 6 };
        var errorText = Secondary("", 14, wrap: true);
        var panel = new StackPanel { Spacing = 12 };
        panel.Children.Add(Secondary("已配對的裝置可以瀏覽這台主機可讀取的檔案、監看工作並啟動封存。", 14, wrap: true));
        panel.Children.Add(hostName);
        panel.Children.Add(saveName);
        panel.Children.Add(toggle);
        panel.Children.Add(preparation);
        panel.Children.Add(errorText);
        panel.Children.Add(data);
        panel.Children.Add(new ScrollViewer { MaxHeight = 135, Content = allowed });
        void Update()
        {
            data.Visibility = Show(remoteHostReady);
            preparation.Visibility = Show(remoteListener is not null && !remoteHostReady);
            saveName.IsEnabled = !string.IsNullOrWhiteSpace(hostName.Text) && hostName.Text.Trim() != RemoteHostName;
            pinText.Text = $"配對 PIN　{CurrentRemotePin()}";
            var ids = remoteSettings.Clients.Select(client => client.Id).ToArray();
            if (allowed.Tag is Guid[] previous && ids.SequenceEqual(previous)) return;
            allowed.Tag = ids;
            allowed.Children.Clear();
            foreach (var client in remoteSettings.Clients)
            {
                var revoke = new Button { Content = $"撤銷「{client.Name}」" };
                revoke.Click += (_, _) =>
                {
                    try
                    {
                        SaveRemoteSettings(remoteSettings with
                        {
                            Clients = remoteSettings.Clients.Where(item => item.Id != client.Id).ToArray()
                        });
                        Update();
                    }
                    catch (Exception error) { errorText.Text = error.Message; }
                };
                allowed.Children.Add(revoke);
            }
        }
        hostName.TextChanged += (_, _) => Update();
        saveName.Click += (_, _) =>
        {
            try
            {
                if (string.IsNullOrWhiteSpace(hostName.Text)) return;
                SaveRemoteSettings(remoteSettings with { HostName = hostName.Text.Trim() });
                errorText.Text = "";
                Update();
            }
            catch (Exception error) { errorText.Text = error.Message; }
        };
        confirmFirewall.Click += (_, _) =>
        {
            if (remoteListener is null) return;
            remoteHostReady = true;
            remotePinExpiry = 0;
            Update();
            UpdateRemoteButtons();
        };
        openFirewall.Click += (_, _) =>
        {
            try
            {
                using var settings = System.Diagnostics.Process.Start(new System.Diagnostics.ProcessStartInfo
                {
                    FileName = Path.Combine(Environment.SystemDirectory, "control.exe"),
                    Arguments = "/name Microsoft.WindowsFirewall /page pageConfigureApps",
                    UseShellExecute = true
                });
            }
            catch (Exception error) { errorText.Text = error.Message; }
        };
        var changing = false;
        toggle.Toggled += (_, _) =>
        {
            if (changing) return;
            try
            {
                if (toggle.IsOn) StartRemoteHost();
                else StopRemoteHost();
                errorText.Text = "";
            }
            catch (Exception error)
            {
                errorText.Text = error.Message;
                changing = true;
                toggle.IsOn = false;
                changing = false;
            }
            Update();
            UpdateRemoteButtons();
        };
        var timer = new DispatcherTimer { Interval = TimeSpan.FromSeconds(1) };
        timer.Tick += (_, _) => Update();
        Update();
        timer.Start();
        try { await RemoteDialog("接收遠端連線", panel, "完成").ShowAsync(); }
        finally
        {
            timer.Stop();
            if (!remoteHostReady) StopRemoteHost();
            UpdateRemoteButtons();
        }
    }

    private ContentDialog RemoteDialog(string title, FrameworkElement content, string primary, string? close = null) =>
        new()
        {
            Title = title, XamlRoot = root.XamlRoot, Content = content, PrimaryButtonText = primary,
            CloseButtonText = close ?? "", DefaultButton = ContentDialogButton.Primary
        };

    private static string RemoteAddresses()
    {
        var addresses = NetworkInterface.GetAllNetworkInterfaces()
            .Where(adapter => adapter.OperationalStatus == OperationalStatus.Up)
            .SelectMany(adapter => adapter.GetIPProperties().UnicastAddresses)
            .Select(entry => entry.Address)
            .Where(ip => ip.AddressFamily == AddressFamily.InterNetwork && !IPAddress.IsLoopback(ip))
            .Distinct().Select(ip => ip.ToString()).ToArray();
        return addresses.Length == 0 ? "127.0.0.1" : string.Join("、", addresses);
    }

    private void StartRemoteHost()
    {
        if (remoteListener is not null) return;
        if (remoteSettingsError is { } error) throw new IOException(error);
        var identity = remoteSettings.Identity;
        if (identity is null)
        {
            identity = RemoteTransport.MakeIdentity();
            SaveRemoteSettings(remoteSettings with { Identity = identity });
        }
        var certificate = X509CertificateLoader.LoadPkcs12(identity, null, X509KeyStorageFlags.UserKeySet);
        try
        {
            remoteListener = new RemoteTransport(certificate, HandleRemoteRequest,
                cancel => DispatchRemote(() => Task.FromResult(ReserveRemotePairing()), cancel),
                (pin, name, credential, cancel) => DispatchRemote(() => Task.FromResult(AuthorizeRemote(pin, name, credential)), cancel));
            remotePinExpiry = 0;
            _ = CurrentRemotePin();
        }
        catch
        {
            certificate.Dispose();
            throw;
        }
    }

    private void StopRemoteHost()
    {
        remoteListener?.Dispose();
        remoteListener = null;
        remotePin = "";
        remoteHostReady = false;
    }

    private string CurrentRemotePin()
    {
        if (!remoteHostReady) return "";
        if (Environment.TickCount64 >= remotePinExpiry)
        {
            var previous = int.TryParse(remotePin, out var value) ? value : 999999;
            var code = RandomNumberGenerator.GetInt32(999999);
            remotePin = (code >= previous ? code + 1 : code).ToString("D6");
            remotePinExpiry = Environment.TickCount64 + 600000;
        }
        return remotePin;
    }

    private void SaveRemoteSettings(RemoteSettings updated)
    {
        if (remoteSettingsError is { } error) throw new IOException(error);
        Directory.CreateDirectory(DesktopApp.WorkspaceDirectory);
        var temporary = RemoteFilePath + "." + Guid.NewGuid().ToString("N");
        try
        {
            File.WriteAllBytes(temporary, JsonSerializer.SerializeToUtf8Bytes(updated));
            File.Move(temporary, RemoteFilePath, overwrite: true);
            remoteSettings = updated;
        }
        finally { if (File.Exists(temporary)) File.Delete(temporary); }
    }

    private async Task<RemoteReply> HandleRemoteRequest(RemoteRequest request, CancellationToken cancel)
    {
        try { return await DispatchRemote(() => RespondRemote(request, cancel), cancel).ConfigureAwait(false); }
        catch (Exception error) when (error is not OperationCanceledException) { return new(Error: error.Message); }
    }

    private async Task<T> DispatchRemote<T>(Func<Task<T>> action, CancellationToken cancel)
    {
        var completion = new TaskCompletionSource<T>(TaskCreationOptions.RunContinuationsAsynchronously);
        if (!DispatcherQueue.TryEnqueue(async () =>
        {
            try
            {
                cancel.ThrowIfCancellationRequested();
                completion.TrySetResult(await action());
            }
            catch (OperationCanceledException) when (cancel.IsCancellationRequested)
            {
                completion.TrySetCanceled(cancel);
            }
            catch (Exception error) { completion.TrySetException(error); }
        })) throw new InvalidOperationException("遠端裝置正在關閉。");
        return await completion.Task.WaitAsync(cancel).ConfigureAwait(false);
    }

    private async Task<RemoteReply> RespondRemote(RemoteRequest request, CancellationToken cancel)
    {
        if (!remoteHostReady) return new(Error: "主機尚未開始接收連線。");
        if (request.Version != 1) return new(Error: "兩台裝置需要使用相容的版本。");
        if (request.Operation == "pair") return new(Error: "請將操作端更新到支援 PIN 配對的版本。");
        var hash = RemoteTransport.Hash(Encoding.UTF8.GetBytes(request.Credential ?? ""));
        if (!remoteSettings.Clients.Any(client => client.CredentialHash == hash))
            return new(Error: "此裝置尚未配對，或配對已在主機上移除。");
        var offset = request.Page ?? 0;
        if (offset is < 0 or > 100000) return new(Error: "頁碼不正確。");
        switch (request.Operation)
        {
            case "status":
                return new(Name: RemoteHostName, Status: request.SummaryOnly == true ? null : HostRemoteStatus(offset),
                    SupportsMultipleSources: true);
            case "browse":
                var listing = await Task.Run(() => BrowseHost(request.Path, offset), cancel);
                cancel.ThrowIfCancellationRequested();
                return remoteSettings.Clients.Any(client => client.CredentialHash == hash)
                    ? new(Directory: listing) : new(Error: "配對已在主機上移除。");
            case "scan":
                var paths = request.Paths ?? (request.Path is { } path ? new[] { path } : Array.Empty<string>());
                if (paths.Length is < 1 or > 16 || !CanScanRemote ||
                    paths.Any(source => string.IsNullOrEmpty(source) || !RemotePathAllowed(source) ||
                        Directory.GetParent(source) is null || !Directory.Exists(source)))
                    return new(Error: "請選擇 1 到 16 個可讀取的專案資料夾，並確認工作區沒有待處理的工作。");
                var normalized = paths.Select(ArchiveFiles.Normalize).Distinct(ArchiveFiles.PathComparer).ToArray();
                if (normalized.Any(source => normalized.Any(other =>
                        !ArchiveFiles.PathComparer.Equals(other, source) && ArchiveFiles.Inside(other, source))))
                    return new(Error: "選取的資料夾彼此重疊，請移除其中的子資料夾。");
                if (workspace.Result is not null) workspace.NewWork();
                workspace.Stage(normalized);
                _ = ScanRemoteHost(normalized);
                break;
            case "select":
                var job = archive.Projects.SelectMany(project => project.Jobs).FirstOrDefault(job => job.Id == request.JobId);
                if (!CanEditRemoteQueue || job is not { State: JobState.Waiting or JobState.Failed } ||
                    request.Selected is not bool selected)
                    return new(Error: "檔案已變更或目前無法選取。");
                var previouslyEnabled = job.Enabled;
                job.Enabled = selected;
                try { store.Save(archive); }
                catch { job.Enabled = previouslyEnabled; throw; }
                Refresh();
                break;
            case "pause":
            case "resume":
            case "cancel":
                var controls = HostTaskControls();
                if (request.RunId != controls.RunId)
                    return new(Error: "批次已變更。請確認目前的任務後再試一次。");
                if (request.Operation == "pause" && controls.CanPause) await TogglePause();
                else if (request.Operation == "resume" && controls.CanResume)
                {
                    engine.Resume();
                    UpdateButtons();
                }
                else if (request.Operation == "cancel" && controls.CanCancel && request.DeleteGenerated is bool deleteGenerated)
                    _ = CancelRemoteArchive(deleteGenerated);
                else return new(Error: "目前無法執行此操作，請確認主機的任務狀態。");
                break;
            case "clearQueue":
            case "selectQueue":
            case "requeue":
                EditRemoteQueue(request);
                if (request.Operation == "clearQueue") offset = 0;
                break;
            case "start":
                ConfigureRemoteArchive(request);
                _ = Start(retryFinished: true, remote: true);
                break;
            default:
                return new(Error: "無法辨識遠端操作。");
        }
        return new(Status: HostRemoteStatus(offset));
    }

    private string ReserveRemotePairing()
    {
        if (!remoteHostReady) throw new InvalidOperationException("主機尚未開始接收連線。");
        var now = Environment.TickCount64;
        remotePinAttempts.RemoveAll(time => now - time >= 60000);
        if (remotePinAttempts.Count >= 5)
            throw new InvalidOperationException("配對嘗試過於頻繁，請一分鐘後再試。");
        remotePinAttempts.Add(now);
        return CurrentRemotePin();
    }

    private RemoteReply AuthorizeRemote(string pin, string? clientName, string? previousCredential)
    {
        if (pin != CurrentRemotePin()) return new(Error: "PIN 碼已更新，請重新配對。");
        if (previousCredential is { Length: 64 } credential &&
            remoteSettings.Clients.Any(client => client.CredentialHash == RemoteTransport.Hash(Encoding.UTF8.GetBytes(credential))))
            return new(Credential: credential, Name: RemoteHostName);
        if (remoteSettings.Clients.Length >= 64) return new(Error: "配對裝置已達上限，請先移除不再使用的裝置。");
        var token = Convert.ToHexStringLower(RandomNumberGenerator.GetBytes(32));
        var name = clientName?.Trim();
        name = string.IsNullOrEmpty(name) ? "未命名裝置" : name[..Math.Min(name.Length, 80)];
        SaveRemoteSettings(remoteSettings with
        {
            Clients = [.. remoteSettings.Clients, new(Guid.NewGuid(), name, RemoteTransport.Hash(Encoding.UTF8.GetBytes(token)))]
        });
        return new(Credential: token, Name: RemoteHostName);
    }

    private static bool RemotePathAllowed(string path) => path.Length >= 3 && char.IsAsciiLetter(path[0]) &&
        path[1] == ':' && path[2] == '\\' && !path.Contains('\0');

    private static RemoteDirectory BrowseHost(string? path, int page)
    {
        if (path is null)
        {
            var drives = DriveInfo.GetDrives().OrderBy(drive => drive.Name).ToArray();
            return new(null, null, drives.Skip(page * 100).Take(100)
                .Select(drive => new RemoteFile(drive.RootDirectory.FullName, drive.Name, true, Volume: true)).ToArray(),
                drives.Length > (page + 1) * 100);
        }
        if (!RemotePathAllowed(path)) throw new IOException("請選擇主機上已掛載磁碟的資料夾。");
        var folder = new DirectoryInfo(path);
        var entries = folder.EnumerateFileSystemInfos()
            .Where(file => (file.Attributes & (FileAttributes.Hidden | FileAttributes.System)) == 0)
            .OrderBy(file => file.Name, StringComparer.CurrentCultureIgnoreCase).ToArray();
        return new(folder.FullName, folder.Parent?.FullName, entries.Skip(page * 100).Take(100)
            .Select(file => new RemoteFile(file.FullName, file.Name, file is DirectoryInfo,
                file is FileInfo item ? item.Length : null, new DateTimeOffset(file.LastWriteTimeUtc).ToUnixTimeSeconds())).ToArray(),
            entries.Length > (page + 1) * 100);
    }

    private bool CanScanRemote => !Busy && archive.DraftSources.Count == 0 &&
        (workspace.Result is not null || archive.Projects.Count == 0);

    private bool CanEditRemoteQueue => !Busy;
    private bool CanStartRemote => CanEditRemoteQueue && workspace.HasWaitingJobs && archive.DraftSources.Count == 0;
    private static bool CanRequeueRemote(Job job) => job.State is JobState.Failed or JobState.Canceled;

    private string RemoteQueueRevision() => RemoteTransport.Hash(Encoding.UTF8.GetBytes(string.Join("/",
        archive.DraftSources.Concat(archive.Projects.Select(project => project.Id.ToString()))
            .Concat(archive.Projects.SelectMany(project => project.Jobs)
                .Select(job => $"{job.Id}:{job.State}:{job.Enabled}")))));

    private void EditRemoteQueue(RemoteRequest request)
    {
        if (!CanEditRemoteQueue || request.Revision != RemoteQueueRevision())
            throw new InvalidOperationException("隊列已變更，或主機正在處理工作。請確認隊列後再試。");
        var jobs = archive.Projects.Where(project => request.ProjectId is null || project.Id == request.ProjectId)
            .SelectMany(project => project.Jobs);
        switch (request.Operation)
        {
            case "clearQueue":
                workspace.ClearQueue();
                selected = null;
                editingSources = false;
                search.Text = "";
                info.IsOpen = false;
                progress.Visibility = Visibility.Collapsed;
                progressLabel.Text = "";
                status.Text = "已清空工作區";
                break;
            case "selectQueue" when request.Selected is bool enabled:
                workspace.SelectQueue(jobs.Where(job => job.State is JobState.Waiting or JobState.Failed), enabled);
                break;
            case "requeue" when request.JobIds is null or { Length: <= 100 }:
                var ids = request.JobIds?.ToHashSet();
                workspace.RequeueCurrent(jobs.Where(job => CanRequeueRemote(job) && (ids is null || ids.Contains(job.Id))));
                break;
            default:
                throw new InvalidOperationException("無法辨識隊列操作。");
        }
        Refresh();
    }

    private string RemoteRevision() => RemoteTransport.Hash(Encoding.UTF8.GetBytes(string.Join("/",
        archive.Projects.Select(project => project.Id).Concat(archive.Projects.SelectMany(project => project.Jobs)
            .Where(job => job.CanRun).Select(job => job.Id)))));

    private RemoteTaskControls HostTaskControls()
    {
        var active = batch is { IsCompleted: false } && engine.IsRunning && !stopping;
        return new(archiveRunId, active && !engine.IsPaused, active && engine.IsPaused, active);
    }

    private async Task CancelRemoteArchive(bool deleteGenerated)
    {
        try { await CancelArchive(deleteGenerated); }
        catch (Exception error) { Notice("無法取消批次", error.Message, InfoBarSeverity.Error); }
    }

    private RemoteStatus HostRemoteStatus(int page)
    {
        var phase = stopping ? "正在停止" : engine.IsPaused || archive.OfflineSource is not null ? "已暫停" :
            batch is not null ? "封存中" : scanning ? "掃描中" : workspace.Result is not null ? "已結束" : "待命";
        var list = archive.Projects.SelectMany(project => project.Jobs.Select(job => (project, job))).ToArray();
        var message = info.IsOpen && info.Severity is InfoBarSeverity.Error or InfoBarSeverity.Warning
            ? info.Message : progressLabel.Text;
        var pageEntries = list.Skip(page * 100).Take(100).ToArray();
        var selectedJobs = list.Where(entry => entry.job.CanRun).ToArray();
        var queue = new RemoteQueueSummary(RemoteQueueRevision(), CanEditRemoteQueue,
            CanEditRemoteQueue && (archive.Projects.Count > 0 || archive.DraftSources.Count > 0),
            archive.Projects.Count, list.Length, selectedJobs.Length, selectedJobs.Sum(entry => entry.job.Bytes),
            list.Count(entry => CanRequeueRemote(entry.job)),
            pageEntries.Select(entry => entry.project).DistinctBy(project => project.Id).Select(project =>
            {
                var eligible = project.Jobs.Where(job => job.State is JobState.Waiting or JobState.Failed).ToArray();
                return new RemoteProjectSelection(project.Id, eligible.Length, eligible.Count(job => job.Enabled));
            }).ToArray(), selectedJobs.Any(entry => entry.project.RunSettings is not null));
        return new(phase, message, progress.Value / 100, archive.Projects.Take(16).Select(project => project.Source).ToArray(),
            pageEntries.Select(entry =>
            {
                var (project, job) = entry;
                return new RemoteJob(job.Id, job.Relative, Labels.For(job.State),
                    CanEditRemoteQueue && job.State is JobState.Waiting or JobState.Failed, job.Enabled,
                    project.Id, project.Name, Labels.For(job.Role), job.Bytes,
                    batch is not null && job.State == JobState.Waiting && job.Progress > 0 ? job.Progress : null,
                    job.Result, job.State == JobState.Failed, CanRequeueRemote(job),
                    job.Specification ?? EncodingPlan.For(job, project.RunSettings ?? archive.Settings).Specification,
                    job.Media.Width > 0 && job.Media.Height > 0 ? $"{job.Media.Width} × {job.Media.Height}" : null);
            }).ToArray(),
            list.Length > (page + 1) * 100, CanScanRemote, CanStartRemote, RemoteRevision(), HostTaskControls(), queue);
    }

    private async Task ScanRemoteHost(string[] paths)
    {
        try
        {
            await Scan();
            var empty = archive.Projects.Where(project => project.Jobs.Count == 0 && project.Output is null &&
                paths.Contains(project.Source, ArchiveFiles.PathComparer)).ToArray();
            foreach (var project in empty) workspace.ArchiveProject(project);
        }
        catch (Exception error)
        {
            Notice("無法掃描專案", error.Message, InfoBarSeverity.Error);
        }
        finally
        {
            Refresh();
        }
    }

    private void ConfigureRemoteArchive(RemoteRequest request)
    {
        if (!CanStartRemote || request.Revision != RemoteRevision())
            throw new InvalidOperationException("工作區已變更。請確認目前的檔案清單與工作狀態後再試。");
        var recipe = request.Recipe switch
        {
            "quality" => Recipe.Quality, "balanced" => Recipe.Balanced, "small" => Recipe.Small, "custom" => Recipe.Custom,
            _ => throw new InvalidOperationException("無法辨識封存方案。")
        };
        if (request.Container is not (null or "mp4" or "mov" or "mkv"))
            throw new InvalidOperationException("無法辨識影片格式。");
        var previous = archive.Settings;
        var updated = previous with { Recipe = recipe, DeleteOriginals = false, Destination = null };
        if (request.Container is { } container)
        {
            var profiles = previous.FormatProfiles is { } existing
                ? new Dictionary<Recipe, Dictionary<string, FormatRule>>(existing) : new();
            var rules = profiles.TryGetValue(recipe, out var profile)
                ? new Dictionary<string, FormatRule>(profile) : new();
            foreach (var extension in ArchiveFormats.Extensions(FormatKind.Video))
            {
                var rule = rules.GetValueOrDefault(extension) ?? new();
                var video = rule.Video ?? updated;
                rules[extension] = rule with
                {
                    Video = video with
                    {
                        Container = container, FormatProfiles = null, DeleteOriginals = false,
                        AudioCodec = container != "mkv" && video.AudioCodec == "opus" ? "aac" : video.AudioCodec
                    }
                };
            }
            profiles[recipe] = rules;
            updated = updated with { FormatProfiles = profiles };
        }
        archive.Settings = updated;
        try { store.Save(archive); }
        catch { archive.Settings = previous; throw; }
    }

    private static Task<RemoteReply> SendRemote(RemotePeer peer, RemoteRequest request) =>
        RemoteTransport.Exchange(IPAddress.Parse(peer.Ip), peer.Fingerprint, request with { Credential = peer.Credential });

    private async Task PollRemote()
    {
        if (!inRemote || remoteBusy || remotePolling || remoteSelected is not { } peer) return;
        remotePolling = true;
        var page = remoteJobPage;
        try
        {
            var reply = await SendRemote(peer, new("status", Page: page));
            if (remoteSelected?.Id != peer.Id || remoteBusy || remoteJobPage != page) return;
            RecordRemoteConnection(peer, reply.Name, online: true);
            var wasOnline = remoteOnline;
            remoteOnline = true;
            if (!wasOnline || remoteSnapshot is null || reply.Status is not { } snapshot ||
                !remoteSnapshot.Jobs.SequenceEqual(snapshot.Jobs)) RenderRemoteJobs(reply.Status);
            remoteSnapshot = reply.Status;
            RenderRemoteStatus(peer);
        }
        catch (Exception error)
        {
            if (remoteSelected?.Id != peer.Id || remoteBusy) return;
            RecordRemoteConnection(peer, null, online: false);
            remoteOnline = false;
            remoteStatus.Text = error.Message;
            RenderRemoteJobs(remoteSnapshot);
            UpdateRemoteButtons();
        }
        finally { remotePolling = false; }
    }

    private void RenderRemoteStatus(RemotePeer peer)
    {
        remoteStatus.Text = $"{peer.Ip}　·　{remoteSnapshot?.Phase}";
        remoteWork.Text = string.Join("\n", remoteSnapshot?.Sources ?? []) + "\n" + remoteSnapshot?.Message;
        remoteProgress.Value = remoteSnapshot?.Progress ?? 0;
        remoteProgress.IsIndeterminate = remoteSnapshot?.Phase == "掃描中";
        UpdateRemoteButtons();
    }

    private void RenderRemoteJobs(RemoteStatus? snapshot)
    {
        remoteJobs.Items.Clear();
        foreach (var job in snapshot?.Jobs ?? [])
        {
            var row = new Grid { ColumnSpacing = 10 };
            row.ColumnDefinitions.Add(new() { Width = new GridLength(1, GridUnitType.Star) });
            row.ColumnDefinitions.Add(new() { Width = GridLength.Auto });
            var choice = new CheckBox { Content = job.Name, IsChecked = job.Selected, IsEnabled = remoteOnline && job.Editable };
            choice.Click += async (_, _) => await RemoteAction(new("select", Page: remoteJobPage, JobId: job.Id, Selected: choice.IsChecked));
            row.Children.Add(choice);
            var state = Secondary(job.State, 12);
            row.Children.Add(state);
            Grid.SetColumn(state, 1);
            remoteJobs.Items.Add(row);
        }
    }

    private async Task BrowseRemote(string? path, int page = 0)
    {
        if (remoteSelected is not { } peer || page < 0) return;
        await UseRemote(peer, new("browse", Path: path, Page: page), reply =>
        {
            if (reply.Directory is not { } directory) return;
            remoteDirectory = directory;
            remoteFilePage = page;
            remoteDrafts[peer.Id] = CurrentRemoteDraft with { Path = directory.Path };
            remotePath.Text = directory.Path ?? "磁碟";
            remoteFiles.Items.Clear();
            foreach (var entry in directory.Entries)
            {
                if (!entry.Directory) { remoteFiles.Items.Add(Text(entry.Name, 14)); continue; }
                var open = new Button { HorizontalAlignment = HorizontalAlignment.Stretch };
                Label(open, entry.Name, "\uE8B7");
                open.Click += async (_, _) => await BrowseRemote(entry.Path);
                remoteFiles.Items.Add(open);
            }
        });
    }

    private Task SetRemoteJobPage(int page) =>
        page < 0 ? Task.CompletedTask : RemoteAction(new("status", Page: page));

    private Task ScanRemote() => remoteDirectory?.Path is { } path
        ? RemoteAction(new("scan", Path: path), showJobs: true) : Task.CompletedTask;

    private async Task StartRemote()
    {
        if (remoteSelected is not { } peer || remoteSnapshot is not { CanStart: true } snapshot) return;
        if (await Choose("開始封存", $"要在「{peer.Name}」開始封存嗎？結果會儲存在遠端裝置，並保留原檔。",
                         "開始封存") != ContentDialogResult.Primary || remoteSelected?.Id != peer.Id) return;
        var draft = CurrentRemoteDraft;
        await RemoteAction(new("start", Page: remoteJobPage, Recipe: draft.Recipe,
                               Container: draft.Container, Revision: snapshot.Revision));
    }

    private async Task RemoteAction(RemoteRequest request, bool showJobs = false)
    {
        if (remoteSelected is not { } peer) return;
        await UseRemote(peer, request, reply =>
        {
            remoteJobPage = request.Page ?? 0;
            remoteSnapshot = reply.Status;
            RenderRemoteJobs(remoteSnapshot);
            RenderRemoteStatus(peer);
            if (showJobs) remoteTabs.SelectedIndex = 1;
        });
    }

    private async Task UseRemote(RemotePeer peer, RemoteRequest request, Action<RemoteReply> apply)
    {
        if (remoteBusy) return;
        remoteBusy = true;
        remoteNotice.IsOpen = false;
        UpdateRemoteButtons();
        try
        {
            var reply = await SendRemote(peer, request);
            if (remoteSelected?.Id == peer.Id) { remoteOnline = true; apply(reply); }
        }
        catch (Exception error)
        {
            if (remoteSelected?.Id == peer.Id) ShowRemoteError(error.Message);
        }
        finally { remoteBusy = false; UpdateRemoteButtons(); }
    }

    private void ShowRemoteError(string message)
    {
        remoteNotice.Message = message;
        remoteNotice.IsOpen = true;
    }

    private void UpdateRemoteButtons()
    {
        var idle = remoteSelected is not null && !remoteBusy;
        remotePeers.IsEnabled = !remoteBusy;
        remotePair.IsEnabled = !remoteBusy;
        remoteDeviceOptions.IsEnabled = remoteRoots.IsEnabled = idle;
        if (remoteDevicePane is not null) remoteDevicePane.Visibility = Show(remoteSelected is not null);
        remoteEmpty.Visibility = Show(remoteSelected is null);
        Label(remoteHost, remoteHostReady ? "本機接收中" : "接收連線", "\uE701");
        remoteUp.IsEnabled = idle && remoteDirectory?.Path is not null;
        remoteFilePrevious.Visibility = remoteFileNext.Visibility =
            Show(remoteFilePage > 0 || remoteDirectory?.HasMore == true);
        remoteJobPrevious.Visibility = remoteJobNext.Visibility =
            Show(remoteJobPage > 0 || remoteSnapshot?.HasMore == true);
        remoteFilePrevious.IsEnabled = idle && remoteFilePage > 0;
        remoteFileNext.IsEnabled = idle && remoteDirectory?.HasMore == true;
        remoteJobPrevious.IsEnabled = idle && remoteJobPage > 0;
        remoteJobNext.IsEnabled = idle && remoteSnapshot?.HasMore == true;
        remoteScan.IsEnabled = idle && remoteOnline && remoteDirectory?.Path is not null && remoteSnapshot?.CanScan == true;
        remoteStart.IsEnabled = idle && remoteOnline && remoteSnapshot?.CanStart == true;
        remoteFiles.IsEnabled = remoteJobs.IsEnabled = idle;
    }
}
