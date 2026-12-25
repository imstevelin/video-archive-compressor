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
    private sealed record RemoteSettings(byte[]? Identity, RemotePeer[] Peers, RemoteClient[] Clients, string? HostName = null, Guid? LastPeer = null);
    private sealed record RemoteDraft(string? Path = null, string Recipe = "balanced", string? Container = null);

    private readonly NavigationViewItem remotePage = new()
    {
        Content = "遠端操控", Icon = new FontIcon { Glyph = "\uE7F4" }
    };
    private readonly Grid remoteSurface = new();
    private readonly ListView remotePeers = new() { SelectionMode = ListViewSelectionMode.Single };
    private readonly ListView remoteFiles = new() { SelectionMode = ListViewSelectionMode.Extended };
    private readonly ListView remoteJobs = new() { SelectionMode = ListViewSelectionMode.None };
    private readonly Grid remoteContent = new();
    private readonly StackPanel remoteConnection = new()
    {
        Spacing = 10, MaxWidth = 400, HorizontalAlignment = HorizontalAlignment.Center,
        VerticalAlignment = VerticalAlignment.Center
    };
    private readonly TextBlock remoteConnectionTitle = Text("", 20, strong: true);
    private readonly TextBlock remoteConnectionHelp = Secondary("", 14, wrap: true);
    private readonly TextBlock remoteStatus = Secondary("", 14, wrap: true);
    private readonly TextBlock remoteWork = Secondary("", 14, wrap: true);
    private readonly InfoBar remoteNotice = new() { IsClosable = true, Severity = InfoBarSeverity.Warning };
    private readonly StackPanel remoteTools = new()
    {
        Orientation = Orientation.Horizontal, Spacing = 10, VerticalAlignment = VerticalAlignment.Center
    };
    private readonly Button remotePair = new();
    private readonly Button remoteHost = new();
    private readonly StackPanel remoteEmpty = new() { Spacing = 8, Margin = new Thickness(20, 20, 20, 0) };


    private readonly Button remoteUp = new();
    private readonly Button remoteScan = new();
    private readonly Button remoteStart = new();
    private readonly ProgressBar remoteProgress = new() { Maximum = 100, MinHeight = 8 };
    private readonly Dictionary<Guid, RemoteDraft> remoteDrafts = [];
    private readonly List<long> remotePinAttempts = [];
    private readonly DispatcherTimer remoteTimer = new() { Interval = TimeSpan.FromSeconds(2) };
    private RemoteSettings remoteSettings = new(null, [], []);
    private string? remoteSettingsError;
    private RemoteShares? remoteShares;
    private Guid? remoteShareSession;
    private RemoteTransport? remoteListener;
    private RemoteDirectory? remoteDirectory;
    private RemoteStatus? remoteSnapshot;
    private Guid archiveRunId = Guid.NewGuid();
    private RemotePeer? remoteSelected;
    private ComboBox? remoteRecipe;
    private ComboBox? remoteFormat;
    private string remotePin = "";
    private long remotePinExpiry;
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

        Configure(remoteUp, "上一層", "\uE74A", () => BrowseRemote(remoteDirectory?.Parent));
        Configure(remoteScan, "掃描資料夾", "\uE721", ScanRemote);
        Configure(remoteStart, "開始封存", "\uE768", StartRemote);
        remoteStart.Style = remoteScan.Style = (Style)Application.Current.Resources["AccentButtonStyle"];
        remoteRecipe = RemotePicker("方案", ["最高畫質", "平衡", "最小檔案", "主機的自訂方案"]);
        remoteFormat = RemotePicker("影片格式", ["依方案", "MP4", "MOV", "MKV"]);
        remoteRecipe.SelectionChanged += (_, _) => UpdateRemoteDraft();
        remoteFormat.SelectionChanged += (_, _) => UpdateRemoteDraft();

        remoteSurface.RowDefinitions.Add(new() { Height = GridLength.Auto });
        remoteSurface.RowDefinitions.Add(new() { Height = GridLength.Auto });
        remoteSurface.RowDefinitions.Add(new() { Height = new GridLength(1, GridUnitType.Star) });
        remoteStatus.MaxWidth = 190;
        remoteStatus.MaxLines = 2;
        remoteStatus.VerticalAlignment = VerticalAlignment.Center;
        remoteTools.Children.Add(remoteStatus);
        remoteTools.Children.Add(remoteHost);
        remoteTools.Children.Add(remotePair);
        Place(pageHeader, remoteTools, 0);
        Grid.SetColumn(remoteTools, 1);
        Place(remoteSurface, remoteNotice, 1);
        peerPane.Children.Add(Secondary("已配對裝置", 13));
        peerPane.Children.Add(remotePeers);
        remotePeers.CanReorderItems = true;
        remotePeers.AllowDrop = true;
        remotePeers.CanDragItems = true;
        remotePeers.DragItemsCompleted += (_, _) =>
        {
            var order = remotePeers.Items.Cast<ListViewItem>().Select(item => (Guid)item.Tag).ToArray();
            if (order.Length != remoteSettings.Peers.Length || order.Distinct().Count() != order.Length) return;
            try
            {
                var byId = remoteSettings.Peers.ToDictionary(peer => peer.Id);
                SaveRemoteSettings(remoteSettings with { Peers = order.Select(id => byId[id]).ToArray() });
            }
            catch (Exception error) { RenderRemotePeers(); ShowRemoteError(error.Message); }
        };

        Place(remoteSurface, remoteContent, 2);
        remoteEmpty.HorizontalAlignment = HorizontalAlignment.Center;
        remoteEmpty.VerticalAlignment = VerticalAlignment.Center;
        remoteEmpty.MaxWidth = 480;
        var welcome = new StackPanel { Spacing = 12 };
        welcome.Children.Add(new FontIcon { Glyph = "\uE7F4", FontSize = 46, Style = (Style)Application.Current.Resources["ArchiveAccentIcon"] });
        var title = Text("配對第一台裝置", 20, strong: true);
        title.TextAlignment = TextAlignment.Center;
        welcome.Children.Add(title);
        var prompt = Secondary("在另一台裝置開啟「接收連線」，再輸入該裝置的 IP 和六位數 PIN。", 14, wrap: true);
        prompt.TextAlignment = TextAlignment.Center;
        welcome.Children.Add(prompt);
        var pair = new Button { Style = (Style)Application.Current.Resources["AccentButtonStyle"], HorizontalAlignment = HorizontalAlignment.Center };
        Configure(pair, "配對裝置", "\uE710", PairRemote);
        welcome.Children.Add(pair);
        remoteEmpty.Children.Add(Card(welcome, new Thickness(32)));
        Place(remoteSurface, remoteEmpty, 2);

        remoteConnection.Children.Add(new FontIcon { Glyph = "\uE839", FontSize = 38 });
        remoteConnectionTitle.TextAlignment = remoteConnectionHelp.TextAlignment = TextAlignment.Center;
        remoteConnection.Children.Add(remoteConnectionTitle);
        remoteConnection.Children.Add(remoteConnectionHelp);
        remoteContent.Children.Add(remoteConnection);
        BuildRemoteWorkspace();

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
        if (remoteSelected is null && remotePeers.Items.Count > 0)
            remotePeers.SelectedIndex = Math.Max(0, Array.FindIndex(remoteSettings.Peers, p => p.Id == remoteSettings.LastPeer));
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
            var options = new Button { Padding = new Thickness(5), VerticalAlignment = VerticalAlignment.Center };
            CompactRemote(options, "裝置選項", "\uE712");
            var forget = new MenuFlyoutItem { Text = "忘記此裝置…" };
            forget.Click += async (_, _) => await ForgetRemote(peer);
            options.Flyout = new MenuFlyout { Items = { forget } };
            var symbol = new FontIcon { Glyph = "\uE7F4", FontSize = 18, HorizontalAlignment = HorizontalAlignment.Left };
            label.Margin = new Thickness(26, 0, 0, 0);
            name.TextTrimming = TextTrimming.CharacterEllipsis;
            var row = RemoteBar(new Grid { Children = { symbol, label } }, options);
            var item = new ListViewItem { Content = row, Tag = peer.Id, HorizontalContentAlignment = HorizontalAlignment.Stretch };
            remotePeers.Items.Add(item);
            if (remoteSelected?.Id == peer.Id) remotePeers.SelectedItem = item;
        }
        renderingRemote = false;
    }

    private async Task SelectRemote(RemotePeer? peer)
    {
        remoteSelected = peer;
        pageDescription.Text = peer?.Name ?? "";
        pageDescription.Visibility = Show(inRemote && peer is not null);
        if (peer is not null && remoteSettings.LastPeer != peer.Id)
        {
            try { SaveRemoteSettings(remoteSettings with { LastPeer = peer.Id }); }
            catch (Exception error) { ShowRemoteError(error.Message); }
        }
        remoteDirectory = null;
        remoteSnapshot = null;
        remoteOnline = false;
        remoteNotice.IsOpen = false;
        remoteFiles.Items.Clear();
        remoteRows.Clear();
        remoteJobs.Items.Clear();

        collapsedRemote.Clear();
        remoteBack.Clear();
        remoteForward.Clear();
        remoteLocations.Clear();
        remoteTrail.ItemsSource = null;
        remoteEmptyFolder.Visibility = Visibility.Collapsed;
        choosingRemote = false;
        remoteGeneration++;
        remoteListingRequested = false;
        remoteMulti = false;
        remoteShareSession = null;
        remoteWork.Text = "";
        remoteDetail.Text = "";
        remoteProgress.Value = 0;
        remoteStatus.Text = peer is null ? "" : peer.Ip;
        remoteConnectionTitle.Text = "正在連線…";
        remoteConnectionHelp.Text = "";
        renderingRemote = true;
        remoteRecipe!.SelectedIndex = Array.IndexOf(RemoteRecipes, CurrentRemoteDraft.Recipe);
        remoteFormat!.SelectedIndex = Array.IndexOf(RemoteFormats, CurrentRemoteDraft.Container);
        renderingRemote = false;
        UpdateRemoteButtons();
        if (peer is null) return;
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
        remoteGeneration++;
        remoteEstimate.Text = "正在更新預估容量…";
        _ = PollRemote();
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
                pageDescription.Text = hostName;
            }
        }
        catch (Exception error) { ShowRemoteError(error.Message); }
    }

    private async Task ForgetRemote(RemotePeer peer)
    {
        if (await Choose("忘記裝置", $"從清單移除「{peer.Name}」？若要撤銷主機授權，請在該主機移除配對。", "忘記") != ContentDialogResult.Primary) return;
        try
        {
            SaveRemoteSettings(remoteSettings with { Peers = remoteSettings.Peers.Where(item => item.Id != peer.Id).ToArray() });
            remoteDrafts.Remove(peer.Id);
            remoteConnections.Remove(peer.Id);
            if (remoteSelected?.Id == peer.Id) await SelectRemote(remoteSettings.Peers.FirstOrDefault());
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
        var confirmFirewall = new Button { Content = "已允許，開始接收",
            Style = (Style)Application.Current.Resources["AccentButtonStyle"] };
        var openFirewall = new Button { Content = "防火牆設定…" };
        var preparation = new StackPanel { Spacing = 8 };
        preparation.Children.Add(Secondary("請先在 Windows 防火牆允許本程式。完成後即可顯示配對 PIN。", 14, wrap: true));
        preparation.Children.Add(RemoteRow(openFirewall, confirmFirewall));
        var data = new StackPanel { Spacing = 7 };
        var pinText = Text("", 28, strong: true);
        pinText.CharacterSpacing = 80;
        pinText.IsTextSelectionEnabled = true;
        data.Children.Add(Secondary($"IP 位址　{RemoteAddresses()}", 14, wrap: true));
        data.Children.Add(pinText);
        data.Children.Add(Secondary("PIN 每十分鐘更新。已配對的裝置可繼續連線。", 13, wrap: true));
        var pairingInfo = Card(data, new Thickness(12));
        var allowed = new StackPanel { Spacing = 6 };
        var errorText = Secondary("", 14, wrap: true);
        var panel = new StackPanel { Spacing = 12 };
        panel.Children.Add(Secondary("已配對裝置只能瀏覽共享資料夾及其子資料夾。停止接收後可重新選擇。", 14, wrap: true));
        saveName.VerticalAlignment = VerticalAlignment.Bottom;
        saveName.VerticalAlignment = VerticalAlignment.Bottom;
        panel.Children.Add(RemoteBar(hostName, saveName));
        var shares = remoteShares;
        var chooseFolders = new Button { Content = "選擇共享資料夾…" };
        var folderNames = new StackPanel { Spacing = 4 };
        RemoteShares? displayed = null;
        bool? locked = null;
        chooseFolders.Click += async (_, _) =>
        {
            try
            {
                var chosen = await NativeWindows.PickFolders(this, "共享");
                if (chosen.Length > 0) shares = new RemoteShares((shares?.Folders ?? []).Concat(chosen));
                errorText.Text = "";
            }
            catch (Exception error) { errorText.Text = error.Message; }
            Update();
        };
        var sharing = new StackPanel { Spacing = 6 };
        sharing.Children.Add(RemoteBar(Text("共享資料夾", 14, strong: true), chooseFolders));
        sharing.Children.Add(new ScrollViewer { Content = folderNames, MaxHeight = 156 });
        panel.Children.Add(Card(sharing, new Thickness(12)));
        panel.Children.Add(toggle);
        panel.Children.Add(preparation);
        panel.Children.Add(errorText);
        panel.Children.Add(pairingInfo);
        panel.Children.Add(Text("已授權裝置", 14, strong: true));
        panel.Children.Add(new ScrollViewer { MaxHeight = 120, Content = allowed });
        void Update()
        {
            chooseFolders.IsEnabled = remoteListener is null;
            chooseFolders.Content = shares is null ? "選擇共享資料夾…" : "加入共享資料夾…";
            if (displayed != shares || locked != (remoteListener is not null))
            {
                displayed = shares;
                locked = remoteListener is not null;
                folderNames.Children.Clear();
                if (shares is null) folderNames.Children.Add(Secondary("尚未加入資料夾或磁碟", 13));
                foreach (var path in shares?.Folders ?? [])
                {
                    var title = RemoteShares.DisplayName(path);
                    var detail = Secondary(path, 12, wrap: true);
                    detail.IsTextSelectionEnabled = true;
                    var labels = new StackPanel { Spacing = 2, Children = { detail } };
                    if (title.Length > 0) labels.Children.Insert(0, Text(title, 14, strong: true));
                    var remove = new Button { IsEnabled = remoteListener is null };
                    CompactRemote(remove, "移除共享路徑 " + path, "\uE738");
                    remove.Click += (_, _) =>
                    {
                        if (remoteListener is not null || shares is null) return;
                        try
                        {
                            var rest = shares.Folders.Where(x => x != path).ToArray();
                            shares = rest.Length == 0 ? null : new RemoteShares(rest);
                            errorText.Text = "";
                        }
                        catch (Exception error) { errorText.Text = error.Message; }
                        Update();
                    };
                    var icon = new FontIcon { Glyph = title.Length == 0 ? "\uEDA2" : "\uE8B7", FontSize = 18 };
                    var row = RemoteBar(labels, remove);
                    row.ColumnDefinitions.Insert(0, new() { Width = GridLength.Auto });
                    Grid.SetColumn(labels, 1);
                    Grid.SetColumn(remove, 2);
                    row.Children.Add(icon);
                    folderNames.Children.Add(Card(row, new Thickness(8)));
                }
            }
            toggle.IsEnabled = shares is not null;
            pairingInfo.Visibility = Show(remoteHostReady);
            preparation.Visibility = Show(remoteListener is not null && !remoteHostReady);
            saveName.IsEnabled = !string.IsNullOrWhiteSpace(hostName.Text) && hostName.Text.Trim() != RemoteHostName;
            pinText.Text = $"配對 PIN　{CurrentRemotePin()}";
            var ids = remoteSettings.Clients.Select(client => client.Id).ToArray();
            if (allowed.Tag is Guid[] previous && ids.SequenceEqual(previous)) return;
            allowed.Tag = ids;
            allowed.Children.Clear();
            if (ids.Length == 0) allowed.Children.Add(Secondary("尚未授權任何裝置", 13));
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
                if (toggle.IsOn && shares is not null) StartRemoteHost(shares);
                else { StopRemoteHost(); shares = null; }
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

    private void StartRemoteHost(RemoteShares shares)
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
            remoteShares = shares;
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
        remoteShares = null;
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
        if (remoteShares is not { } shares) return new(Error: "尚未共享資料夾。");
        if (request.Operation != "browse" && !(request.Operation == "status" && request.SummaryOnly == true) &&
            archive.DraftSources.Concat(archive.Projects.Select(p => p.Source)).Any(path => shares.RootFor(path) is null))
        {
            const string warning = "主機工作區含未共享的來源，請先在主機完成或清空工作。";
            if (request.Operation != "status") return new(Error: warning);
            return new(Name: RemoteHostName, Status: new("待命", warning, 0, [], [], false, false, false, ""), ShareSession: shares.Session);
        }
        switch (request.Operation)
        {
            case "status":
                return new(Name: RemoteHostName, Status: request.SummaryOnly == true ? null : HostRemoteStatus(offset, request),
                    SupportsMultipleSources: true, ShareSession: shares.Session);
            case "browse":
                var listing = await Task.Run(() => shares.Browse(request.Path, offset), cancel);
                cancel.ThrowIfCancellationRequested();
                return remoteShares == shares && remoteSettings.Clients.Any(client => client.CredentialHash == hash)
                    ? new(Directory: listing) : new(Error: "配對已在主機上移除。");
            case "scan":
                var paths = request.Paths ?? (request.Path is { } path ? new[] { path } : Array.Empty<string>());
                if (paths.Length is < 1 or > 16 || !CanScanRemote ||
                    paths.Any(source => string.IsNullOrEmpty(source) || shares.RootFor(source) is null ||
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
        return new(Status: HostRemoteStatus(offset, request));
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

    private RemoteStatus HostRemoteStatus(int page, RemoteRequest request)
    {
        if (scanning) return new("掃描中", progressLabel.Text, 0, [], [], false, false, false, "");
        var preview = request.Recipe is null ? archive.Settings : RemotePreview(request);
        var phase = stopping ? "正在停止" : engine.IsPaused || archive.OfflineSource is not null ? "已暫停" :
            batch is not null ? "封存中" : workspace.Result is not null ? "已結束" : "待命";
        var list = archive.Projects.SelectMany(project => project.Jobs.Select(job => (project, job))).ToArray();
        var message = batch is not null ? status.Text : info.IsOpen && info.Severity is InfoBarSeverity.Error or InfoBarSeverity.Warning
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
            }).ToArray(), selectedJobs.Any(entry => entry.project.RunSettings is not null),
            !CanEditRemoteQueue ? null : selectedJobs.Sum(entry =>
            {
                var settings = entry.project.RunSettings ?? preview;
                return EncodingPlan.For(entry.job, settings).EstimatedBytes(entry.job, settings);
            }));
        return new(phase, message, progress.Value / 100, archive.Projects.Take(16).Select(project => project.Source).ToArray(),
            pageEntries.Select(entry =>
            {
                var (project, job) = entry;
                return new RemoteJob(job.Id, job.Relative, Labels.For(job.State),
                    CanEditRemoteQueue && job.State is JobState.Waiting or JobState.Failed, job.Enabled,
                    project.Id, project.Name, Labels.For(job.Role), job.Bytes,
                    batch is not null && job.State == JobState.Waiting && job.Progress > 0 ? job.Progress : null,
                    job.Result, job.State == JobState.Failed, CanRequeueRemote(job),
                    job.Specification ?? EncodingPlan.For(job, project.RunSettings ?? preview).Specification,
                    job.Media.Width > 0 && job.Media.Height > 0 ? $"{job.Media.Width} × {job.Media.Height}" : null);
            }).ToArray(),
            list.Length > (page + 1) * 100, CanScanRemote, CanStartRemote, RemoteRevision(), HostTaskControls(), queue,
            phase == "封存中" ? batchRemainingTime : null);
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
        var previous = archive.Settings;
        archive.Settings = RemotePreview(request);
        try { store.Save(archive); }
        catch { archive.Settings = previous; throw; }
    }

    private Settings RemotePreview(RemoteRequest request)
    {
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
        return updated;
    }

    private static Task<RemoteReply> SendRemote(RemotePeer peer, RemoteRequest request) =>
        RemoteTransport.Exchange(IPAddress.Parse(peer.Ip), peer.Fingerprint, request with { Credential = peer.Credential });

    // Fetch bounded transport pages automatically, including when connected to an older host.
    private static async Task<RemoteReply> SendCompleteRemote(RemotePeer peer, RemoteRequest request, Func<bool> isCurrent)
    {
        var first = await SendRemote(peer, request);
        if (first.Directory is { HasMore: true } directory)
        {
            var entries = directory.Entries.ToDictionary(entry => entry.Path);
            for (var page = 1; ; page++)
            {
                if (!isCurrent()) throw new OperationCanceledException();
                var reply = await SendRemote(peer, request with { Page = page });
                if (reply.ShareSession != first.ShareSession || reply.Directory is not { } part ||
                    part.Path != directory.Path || part.Entries.Length == 0 ||
                    part.Entries.Any(entry => !entries.TryAdd(entry.Path, entry)))
                    throw new IOException("資料夾內容已變更，請重新載入。");
                if (!part.HasMore) break;
            }
            return first with { Directory = directory with { Entries = entries.Values.ToArray(), HasMore = false } };
        }
        if (first.Status is { HasMore: true, Phase: not "掃描中" } status)
        {
            var jobs = status.Jobs.ToDictionary(job => job.Id);
            for (var page = 1; ; page++)
            {
                if (!isCurrent()) throw new OperationCanceledException();
                // Mutating commands are sent once. Read only status for the remaining jobs.
                var reply = await SendRemote(peer, new("status", Page: page, Recipe: request.Recipe, Container: request.Container));
                if (reply.Status is not { } part || !status.Sources.SequenceEqual(part.Sources) ||
                    status.Queue?.Jobs != part.Queue?.Jobs || part.Jobs.Length == 0 ||
                    part.Jobs.Any(job => !jobs.TryAdd(job.Id, job)))
                    throw new IOException("工作序列已變更，正在等候重新整理。");
                if (!part.HasMore) break;
            }
            return first with { Status = status with { Jobs = jobs.Values.ToArray(), HasMore = false } };
        }
        return first;
    }

    private async Task PollRemote()
    {
        if (!inRemote || remoteBusy || remotePolling || remoteSelected is not { } peer) return;
        remotePolling = true;
        var generation = remoteGeneration;
        try
        {
            var reply = await SendCompleteRemote(peer, PreviewRequest(new("status")),
                () => generation == remoteGeneration && inRemote);
            if (remoteSelected?.Id != peer.Id || remoteBusy || remoteGeneration != generation) return;
            remoteMulti = reply.SupportsMultipleSources == true;
            if (remoteShareSession != reply.ShareSession)
            {
                remoteShareSession = reply.ShareSession;
                remoteDrafts[peer.Id] = CurrentRemoteDraft with { Path = null };
                remoteListingRequested = choosingRemote = false;
                remoteBack.Clear();
                remoteForward.Clear();
                remoteFiles.Items.Clear();
                remoteLocations.Clear();
                remoteTrail.ItemsSource = null;
                remoteEmptyFolder.Visibility = Visibility.Collapsed;

                remoteDirectory = null;
            }
            RecordRemoteConnection(peer, reply.Name, online: true);
            var wasOnline = remoteOnline;
            remoteOnline = true;
            if (!wasOnline || remoteSnapshot is null || reply.Status is not { } snapshot ||
                !remoteSnapshot.Jobs.SequenceEqual(snapshot.Jobs))
            {
                if (!wasOnline || !UpdateRunningRows(reply.Status)) RenderRemoteJobs(reply.Status);
            }
            remoteSnapshot = reply.Status;
            RenderRemoteStatus(peer);
            if (!ShowingRemoteQueue && !remoteListingRequested)
            {
                remoteListingRequested = true;
                await BrowseRemote(CurrentRemoteDraft.Path);
                if (remoteDirectory is null && CurrentRemoteDraft.Path is not null && remoteSelected?.Id == peer.Id)
                    await BrowseRemote(null);
            }
        }
        catch (Exception error)
        {
            if (remoteSelected?.Id != peer.Id || remoteBusy || generation != remoteGeneration) return;
            RecordRemoteConnection(peer, null, online: false);
            remoteOnline = false;
            remoteStatus.Text = $"{peer.Ip}　·　離線";
            remoteConnectionTitle.Text = "無法讀取工作區";
            remoteConnectionHelp.Text = error.Message + " 請確認主機已開啟接收連線。連線恢復後會自動重試。";
            RenderRemoteJobs(remoteSnapshot);
            UpdateRemoteButtons();
        }
        finally { remotePolling = false; }
    }

    private void RenderRemoteStatus(RemotePeer peer)
    {
        remoteStatus.Text = $"{peer.Ip}　·　{remoteSnapshot?.Phase}";
        if (remoteSnapshot?.CanScan != true || !HasRemoteQueue) choosingRemote = false;
        RenderRemoteSummary();
        UpdateRemoteButtons();
    }

    private async Task StartRemote()
    {
        if (remoteSelected is not { } peer || remoteSnapshot is not { CanStart: true } snapshot) return;
        if (await Choose("開始封存", $"要在「{peer.Name}」開始封存嗎？結果會儲存在遠端裝置，並保留原檔。",
                         "確認開始") != ContentDialogResult.Primary || remoteSelected?.Id != peer.Id) return;
        var draft = CurrentRemoteDraft;
        await RemoteAction(new("start", Recipe: draft.Recipe,
                               Container: draft.Container, Revision: snapshot.Revision));
    }

    private async Task RemoteAction(RemoteRequest request)
    {
        if (remoteSelected is not { } peer) return;
        await UseRemote(peer, PreviewRequest(request), reply =>
        {
            if (request.Operation is "scan" or "clearQueue")
            {
                choosingRemote = false;
                remoteDirectory = null;
                remoteFiles.Items.Clear();
                remoteListingRequested = false;
            }
            remoteSnapshot = reply.Status;
            RenderRemoteJobs(remoteSnapshot);
            RenderRemoteStatus(peer);
        });
        if (remoteSelected?.Id == peer.Id && !ShowingRemoteQueue && !remoteListingRequested)
            await PollRemote();
    }

    private async Task UseRemote(RemotePeer peer, RemoteRequest request, Action<RemoteReply> apply)
    {
        if (remoteBusy) return;
        remoteGeneration++;
        remoteBusy = true;
        remoteNotice.IsOpen = false;
        UpdateRemoteButtons();
        try
        {
            var reply = await SendCompleteRemote(peer, request, () => inRemote && remoteSelected?.Id == peer.Id);
            if (remoteSelected?.Id == peer.Id) { remoteOnline = true; apply(reply); }
        }
        catch (OperationCanceledException) when (!inRemote || remoteSelected?.Id != peer.Id) { }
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
        remotePair.Visibility = Show(remoteSettings.Peers.Length > 0);
        remoteContent.Visibility = Show(remoteSelected is not null);
        remoteConnection.Visibility = Show(remoteSnapshot is null);
        remoteEmpty.Visibility = Show(remoteSelected is null);
        Label(remoteHost, remoteHostReady ? "本機接收中" : "接收連線", "\uE701");
        remoteUp.IsEnabled = idle && remoteDirectory?.Path is not null;
        UpdateRemoteWorkspace(idle && remoteOnline);
        remoteStart.IsEnabled = idle && remoteOnline && remoteSnapshot?.CanStart == true;
        remoteFiles.IsEnabled = remoteJobs.IsEnabled = idle && remoteOnline;
    }
}
