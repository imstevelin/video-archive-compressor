using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;

namespace VideoArchive.Desktop;

internal sealed partial class MainWindow
{
    private readonly ContentControl remoteBrowser = RemotePane(), remoteQueue = RemotePane();
    private static ContentControl RemotePane() => new()
    {
        HorizontalContentAlignment = HorizontalAlignment.Stretch, VerticalContentAlignment = VerticalAlignment.Stretch
    };
    private readonly HashSet<Guid> collapsedRemote = [];
    private readonly BreadcrumbBar remoteTrail = new();
    private readonly List<(string Name, string? Path)> remoteLocations = [];
    private readonly TextBlock remoteEmptyFolder = Secondary("", 14, wrap: true);
    private readonly Stack<string?> remoteBack = new(), remoteForward = new();
    private readonly Button backRemote = new(), forwardRemote = new(), nextRemote = new(), returnRemote = new();
    private readonly Button pauseRemote = new(), resumeRemote = new(), cancelRemote = new(), clearRemote = new();
    private readonly Button retryRemote = new(), settingsRemote = new(), allRemote = new(), noneRemote = new();
    private readonly TextBlock remoteEstimate = Secondary("", 13, wrap: true);
    private readonly TextBlock remoteHint = Secondary("", 13, wrap: true);
    private readonly TextBlock remoteDetail = Secondary("", 13, wrap: true);
    private bool choosingRemote, remoteMulti, remoteListingRequested;
    private int remoteGeneration, fileSortColumn, jobSortColumn;
    private bool fileDescending, jobDescending;

    private bool HasRemoteQueue => remoteSnapshot is { } s &&
        (s.Jobs.Length > 0 || s.Queue?.Jobs > 0 || s.HasMore ||
         s.Phase is "掃描中" or "封存中" or "正在停止" or "已暫停" or "重新連結中" ||
         !s.CanScan && (s.Sources.Length > 0 || s.Queue?.CanClear == true));
    private bool ShowingRemoteQueue => HasRemoteQueue && !choosingRemote;

    private RemoteRequest PreviewRequest(RemoteRequest request) => request.Operation == "start" ? request :
        request with { Recipe = CurrentRemoteDraft.Recipe, Container = CurrentRemoteDraft.Container };

    private static Grid RemoteBar(FrameworkElement left, FrameworkElement right)
    {
        var grid = new Grid { ColumnSpacing = 8 };
        grid.ColumnDefinitions.Add(new() { Width = new GridLength(1, GridUnitType.Star) });
        grid.ColumnDefinitions.Add(new() { Width = GridLength.Auto });
        grid.Children.Add(left);
        grid.Children.Add(right);
        Grid.SetColumn(right, 1);
        return grid;
    }

    private static Grid RemoteColumns(params FrameworkElement[] cells)
    {
        var grid = new Grid { ColumnSpacing = 8 };
        for (var i = 0; i < cells.Length; ++i)
        {
            grid.ColumnDefinitions.Add(new() { Width = new GridLength(i == 0 ? 3 : i == 3 ? 1.45 : 1, GridUnitType.Star) });
            Grid.SetColumn(cells[i], i);
            grid.Children.Add(cells[i]);
        }
        return grid;
    }

    private Grid RemoteColumnHeader(bool jobs)
    {
        var names = jobs ? new[] { "名稱", "類型", "容量", "狀態" } : new[] { "名稱", "大小", "種類", "修改日期" };
        var buttons = names.Select(name => new Button { Content = name, HorizontalAlignment = HorizontalAlignment.Stretch,
            HorizontalContentAlignment = HorizontalAlignment.Left, Padding = new Thickness(0, 3, 0, 3), FontSize = 12,
            Style = (Style)Application.Current.Resources["SubtleButtonStyle"] }).ToArray();
        if (jobs) buttons[0].Margin = new Thickness(34, 0, 0, 0);
        buttons[jobs ? 2 : 1].HorizontalContentAlignment = HorizontalAlignment.Right;
        foreach (var button in buttons)
        {
            button.Click += (_, _) =>
            {
                var column = Array.IndexOf(buttons, button);
                if (jobs)
                {
                    jobDescending = jobSortColumn == column && !jobDescending;
                    jobSortColumn = column;
                    RenderRemoteJobs(remoteSnapshot);
                }
                else
                {
                    fileDescending = fileSortColumn == column && !fileDescending;
                    fileSortColumn = column;
                    RenderRemoteFiles();
                }
                for (var i = 0; i < names.Length; i++)
                    buttons[i].Content = names[i] + (i != column ? "" : (jobs ? jobDescending : fileDescending) ? " ↓" : " ↑");
            };
        }
        return RemoteColumns(buttons);
    }

    private static void CompactRemote(Button button, string title, string glyph)
    {
        button.Content = new FontIcon { Glyph = glyph, FontSize = 15 };
        AutomationProperties.SetName(button, title);
        ToolTipService.SetToolTip(button, title);
    }

    private void BuildRemoteWorkspace()
    {
        Configure(backRemote, "返回", "\uE72B", () => TravelRemote(true));
        Configure(forwardRemote, "前進", "\uE72A", () => TravelRemote(false));
        var refresh = new Button();
        Configure(refresh, "重新載入", "\uE72C", () => BrowseRemote(remoteDirectory?.Path));
        CompactRemote(backRemote, "返回", "\uE72B");
        CompactRemote(forwardRemote, "前進", "\uE72A");
        CompactRemote(refresh, "重新載入", "\uE72C");
        CompactRemote(remoteUp, "上一層", "\uE74A");

        returnRemote.Content = "返回佇列";
        returnRemote.Click += (_, _) => { choosingRemote = false; UpdateRemoteButtons(); };
        var browse = new StackPanel { Spacing = 8 };
        remoteTrail.ItemClicked += async (_, args) =>
        {
            if (args.Index >= 0 && args.Index < remoteLocations.Count - 1)
                await BrowseRemote(remoteLocations[args.Index].Path);
        };
        var travel = RemoteRow(backRemote, forwardRemote, remoteUp);
        var pathBar = new Grid { ColumnSpacing = 12, Margin = new Thickness(20, 0, 20, 0) };
        pathBar.ColumnDefinitions.Add(new() { Width = GridLength.Auto });
        pathBar.ColumnDefinitions.Add(new() { Width = new GridLength(1, GridUnitType.Star) });
        pathBar.ColumnDefinitions.Add(new() { Width = GridLength.Auto });
        pathBar.Children.Add(travel);
        remoteTrail.VerticalAlignment = VerticalAlignment.Center;
        Grid.SetColumn(remoteTrail, 1);
        pathBar.Children.Add(remoteTrail);
        var right = RemoteRow(returnRemote, refresh);
        Grid.SetColumn(right, 2);
        pathBar.Children.Add(right);
        browse.Children.Add(pathBar);
        browse.Children.Add(Surface(RemoteColumnHeader(false), new Thickness(16, 1, 16, 1)));
        remoteHint.VerticalAlignment = VerticalAlignment.Center;
        var footer = RemoteBar(remoteHint, remoteScan);
        remoteEmptyFolder.HorizontalAlignment = HorizontalAlignment.Center;
        remoteEmptyFolder.VerticalAlignment = VerticalAlignment.Center;
        remoteEmptyFolder.IsHitTestVisible = false;
        var list = new Grid { Children = { remoteFiles, remoteEmptyFolder } };
        remoteBrowser.Content = RemoteListPanel(browse, Surface(list), Surface(footer, new Thickness(20, 10, 20, 10)));
        remoteFiles.SelectionChanged += (_, _) => UpdateRemoteWorkspace(!remoteBusy && remoteOnline);

        Configure(nextRemote, "選擇下一個專案", "\uE8F4", async () =>
        {
            choosingRemote = true;
            UpdateRemoteButtons();
            await BrowseRemote(CurrentRemoteDraft.Path);
            if (remoteDirectory is null) await BrowseRemote(null);
        });
        CompactRemote(nextRemote, "選擇下一個專案", "\uE8F4");
        CompactRemote(settingsRemote, "封存設定", "\uE713");
        settingsRemote.Flyout = new Flyout { Content = new StackPanel
        {
            Spacing = 12, Children = { Text("封存設定", 17, strong: true), remoteRecipe!, remoteFormat! }
        }};
        Configure(clearRemote, "清空佇列", "\uE711", ClearRemoteQueue);
        CompactRemote(clearRemote, "清空佇列", "\uE711");
        Configure(pauseRemote, "暫停", "\uE769", () => RunRemoteCommand("pause"));
        Configure(resumeRemote, "繼續", "\uE768", () => RunRemoteCommand("resume"));
        Configure(cancelRemote, "取消批次", "\uE71A", CancelRemoteBatch);
        Configure(retryRemote, "重新加入佇列", "\uE777", () => EditRemote("requeue"));
        Configure(allRemote, "選取全部", "\uE73A", () => EditRemote("selectQueue", true));
        Configure(noneRemote, "取消全選", "\uE739", () => EditRemote("selectQueue", false));
        remoteWork.MaxLines = 4;
        AutomationProperties.SetAutomationId(remoteProgress, "RemoteTotalProgress");
        remoteDetail.MaxLines = 3;
        var tasks = new StackPanel { Spacing = 8, Margin = new Thickness(16, 0, 16, 0) };
        tasks.Children.Add(RemoteBar(RemoteRow(nextRemote, settingsRemote, clearRemote),
            RemoteRow(cancelRemote, pauseRemote, resumeRemote, remoteStart)));
        remoteWork.VerticalAlignment = VerticalAlignment.Center;
        tasks.Children.Add(RemoteBar(remoteWork, RemoteRow(noneRemote, allRemote, retryRemote)));
        tasks.Children.Add(RemoteBar(remoteProgress, RemoteRow(remotePercentage, remoteRemaining)));
        tasks.Children.Add(remoteScanning);
        tasks.Children.Add(RemoteColumnHeader(true));
        AutomationProperties.SetAutomationId(remoteEstimate, "RemoteEstimate");
        var summary = new StackPanel { Spacing = 6 };
        summary.Children.Add(remoteDetail);
        remoteDetail.Visibility = Visibility.Collapsed;
        remoteEstimate.VerticalAlignment = remoteSavings.VerticalAlignment = VerticalAlignment.Center;
        remoteSavings.Foreground = new Microsoft.UI.Xaml.Media.SolidColorBrush(Microsoft.UI.Colors.SeaGreen);
        summary.Children.Add(RemoteBar(remoteEstimate, remoteSavings));
        remoteQueue.Content = RemoteListPanel(tasks, Surface(remoteJobs), Surface(summary, new Thickness(20, 10, 20, 10)));
        remoteContent.Children.Add(remoteBrowser);
        remoteContent.Children.Add(remoteQueue);
    }

    private static string RemoteKind(RemoteFile f) => f.Directory ? "資料夾" :
        Path.GetExtension(f.Name).TrimStart('.').ToUpperInvariant() + " 檔案";

    private static TextBlock RemoteCell(string value)
    {
        var label = Text(value, 13);
        label.TextTrimming = TextTrimming.CharacterEllipsis;
        label.VerticalAlignment = VerticalAlignment.Center;
        ToolTipService.SetToolTip(label, value);
        return label;
    }

    private static TextBlock RemoteSize(long? bytes)
    {
        var label = RemoteCell(bytes is long value ? FormatSize(value) : "—");
        label.TextAlignment = TextAlignment.Right;
        return label;
    }

    private void RenderRemoteFiles()
    {
        var selectedPaths = remoteFiles.SelectedItems.OfType<ListViewItem>().Select(x => x.Tag).ToHashSet();
        remoteFiles.Items.Clear();
        if (remoteDirectory is not { } directory) return;
        remoteEmptyFolder.Text = directory.Path is null ? "尚無共享資料夾" : "此資料夾沒有可顯示的項目";
        remoteEmptyFolder.Visibility = Show(!directory.Entries.Any());
        var ordered = directory.Entries.OrderBy<RemoteFile, object?>(f => fileSortColumn switch
        {
            1 => f.Bytes, 2 => RemoteKind(f), 3 => f.ModifiedAt, _ => f.Name
        });
        foreach (var file in fileDescending ? ordered.Reverse() : ordered)
        {
            var date = file.ModifiedAt is double seconds ? DateTimeOffset.FromUnixTimeSeconds((long)seconds).LocalDateTime.ToString("g") : "—";
            var title = RemoteCell(file.Name);
            title.Margin = new Thickness(26, 0, 0, 0);
            var icon = new FontIcon { Glyph = file.Directory ? "\uE8B7" : FileGlyph(file.Name), FontSize = 16, HorizontalAlignment = HorizontalAlignment.Left };
            if (file.Directory) icon.Style = (Style)Application.Current.Resources["ArchiveAccentIcon"];
            var row = RemoteColumns(new Grid { Children = { icon, title } },
                RemoteSize(file.Bytes), RemoteCell(RemoteKind(file)), RemoteCell(date));
            var item = new ListViewItem { Tag = file, Content = row, HorizontalContentAlignment = HorizontalAlignment.Stretch };
            AutomationProperties.SetName(item, file.Name);
            if (file.Directory) item.DoubleTapped += async (_, _) => await BrowseRemote(file.Path);
            remoteFiles.Items.Add(item);
            if (selectedPaths.Contains(file)) remoteFiles.SelectedItems.Add(item);
        }
    }

    private Task TravelRemote(bool back)
    {
        var stack = back ? remoteBack : remoteForward;
        return stack.Count == 0 ? Task.CompletedTask : BrowseRemote(stack.Peek(), travel: back ? -1 : 1);
    }

    private async Task BrowseRemote(string? path, int travel = 0)
    {
        if (remoteSelected is not { } peer) return;
        await UseRemote(peer, new("browse", Path: path), reply =>
        {
            if (reply.Directory is not { } directory) return;
            if (remoteDirectory is { } old && directory.Path != old.Path)
            {
                if (travel < 0) remoteBack.Pop();
                if (travel > 0) remoteForward.Pop();
                if (travel == 0) remoteForward.Clear();
                (travel < 0 ? remoteForward : remoteBack).Push(old.Path);
            }
            remoteDirectory = directory;
            remoteDrafts[peer.Id] = CurrentRemoteDraft with { Path = directory.Path };
            remoteLocations.Clear();
            AddRemoteCrumb("共享資料夾", null);
            if (directory.Path is { } current)
            {
                var rootPath = directory.ShareRoot ?? current;
                AddRemoteCrumb(directory.ShareRootName ?? Path.GetFileName(rootPath), rootPath);
                if (current.StartsWith(rootPath, StringComparison.Ordinal))
                {
                    var separator = current.StartsWith('/') ? '/' : '\\';
                    foreach (var part in current[rootPath.Length..].Split(separator, StringSplitOptions.RemoveEmptyEntries))
                    {
                        rootPath = rootPath.TrimEnd(separator) + separator + part;
                        AddRemoteCrumb(part, rootPath);
                    }
                }
            }
            remoteTrail.ItemsSource = remoteLocations.Select(item => item.Name).ToArray();
            RenderRemoteFiles();
        });
    }

    private void AddRemoteCrumb(string name, string? path)
    {
        remoteLocations.Add((string.IsNullOrEmpty(name) ? path ?? "共享資料夾" : name, path));
    }

    private string[] RemoteScanPaths() => remoteFiles.SelectedItems.Count == 0
        ? remoteDirectory?.Path is { } current ? [current] : []
        : remoteFiles.SelectedItems.OfType<ListViewItem>().Select(item => item.Tag).OfType<RemoteFile>()
            .Where(f => f.Directory).Select(f => f.Path).ToArray();

    private Task ScanRemote()
    {
        var paths = RemoteScanPaths();
        return paths.Length is < 1 or > 16 || paths.Length > 1 && !remoteMulti ? Task.CompletedTask :
            RemoteAction(new("scan", Path: paths[0], Paths: paths.Length > 1 ? paths : null));
    }

    private void RenderRemoteSummary()
    {
        var s = remoteSnapshot;
        var q = s?.Queue;
        var title = s?.Phase switch { "待命" => "準備封存", "已結束" => q?.Retryable > 0 ? "已完成，但有項目需要處理" : "封存完成", _ => s?.Phase };
        remoteWork.Text = title + (q is null ? "" : $"　{q.Projects} 個專案 · {q.Jobs} 個檔案") +
            (string.IsNullOrWhiteSpace(s?.Message) ? "" : "\n" + s.Message);
        remoteProgress.Visibility = Show(s?.Phase is "封存中" or "已暫停" or "掃描中" or "正在停止");
        remoteProgress.Value = Math.Clamp(s?.Progress ?? 0, 0, 1) * 100;
        remotePercentage.Visibility = Show(s?.Phase is "封存中" or "已暫停" or "正在停止");
        remotePercentage.Text = $"{remoteProgress.Value:F0}%";
        remoteRemaining.Text = s?.RemainingTime ?? "";
        remoteRemaining.Visibility = Show(s?.Phase == "封存中" && !string.IsNullOrWhiteSpace(remoteRemaining.Text));
        remoteScanning.Visibility = Show(remoteScanning.IsActive = s?.Phase == "掃描中");
        remoteSavings.Text = q?.EstimatedBytes is long estimate && estimate < q.SelectedBytes
            ? $"約節省 {FormatSize(q.SelectedBytes - estimate)}" : "";
        remoteSavings.Visibility = Show(q?.CanEdit == true && remoteSavings.Text.Length > 0);
        remoteProgress.IsIndeterminate = s is { Phase: "掃描中", Progress: <= 0 };
        remoteEstimate.Text = q is null ? "" : $"已選取 {q.Selected} 個　{FormatSize(q.SelectedBytes)}" +
            (q.EstimatedBytes is long bytes ? $" → 約 {FormatSize(bytes)}" : "") +
            (q.UsesSavedSettings ? "　沿用原批次設定" : "");
    }

    private readonly TextBlock remoteSavings = Text("", 13, strong: true);
    private readonly TextBlock remoteRemaining = Secondary("", 13);
    private readonly TextBlock remotePercentage = Text("", 13, strong: true);
    private readonly ProgressRing remoteScanning = new() { Width = 32, Height = 32, IsActive = false };
    private readonly Dictionary<Guid, Action<RemoteJob>> remoteRows = [];

    private bool UpdateRunningRows(RemoteStatus? next)
    {
        if (remoteSnapshot is not { } old || next is null || old.Phase != next.Phase ||
            next.Phase is not ("封存中" or "已暫停") ||
            old.Jobs.Length != next.Jobs.Length) return false;
        for (int i = 0; i < next.Jobs.Length; i++)
        {
            var before = old.Jobs[i];
            var after = next.Jobs[i];
            if (before.Id != after.Id || before.ProjectId != after.ProjectId ||
                (jobSortColumn == 3 && before.State != after.State) || before.Name != after.Name || before.Selected != after.Selected ||
                before.Editable != after.Editable) return false;
        }
        foreach (var job in next.Jobs)
            if (remoteRows.TryGetValue(job.Id, out var update)) update(job);
        return true;
    }

    private void RenderRemoteJobs(RemoteStatus? snapshot)
    {
        remoteRows.Clear();
        remoteDetail.Visibility = Visibility.Collapsed;
        remoteJobs.Items.Clear();
        remoteDetail.Text = "";
        foreach (var group in (snapshot?.Jobs ?? []).GroupBy(job => job.ProjectId))
        {
            var project = snapshot?.Queue?.ProjectSelections.FirstOrDefault(x => x.Id == group.Key);
            var name = group.First().ProjectName;
            if (name is not null && group.Key is Guid id)
            {
                var folded = collapsedRemote.Contains(id);
                var fold = new Button { Style = (Style)Application.Current.Resources["SubtleButtonStyle"],
                    Padding = new Thickness(4), MinWidth = 0, Width = 26, Height = 28 };
                CompactRemote(fold, (folded ? "展開 " : "收合 ") + name, folded ? "\uE76C" : "\uE70D");
                fold.Click += (_, _) =>
                {
                    if (!collapsedRemote.Remove(id)) collapsedRemote.Add(id);
                    RenderRemoteJobs(remoteSnapshot);
                };
                var folder = new FontIcon { Glyph = "\uE8B7", FontSize = 16,
                    Style = (Style)Application.Current.Resources["ArchiveAccentIcon"] };
                var caption = Text(name, 13, strong: true);
                caption.VerticalAlignment = VerticalAlignment.Center;
                ToolTipService.SetToolTip(caption, name);
                var projectRow = new Grid { ColumnSpacing = 8 };
                projectRow.ColumnDefinitions.Add(new() { Width = GridLength.Auto });
                projectRow.ColumnDefinitions.Add(new() { Width = GridLength.Auto });
                projectRow.ColumnDefinitions.Add(new() { Width = new GridLength(1, GridUnitType.Star) });
                projectRow.Children.Add(fold);
                Grid.SetColumn(folder, 1);
                projectRow.Children.Add(folder);
                FrameworkElement label = caption;
                if (project is { Editable: > 0 } && snapshot?.Queue?.CanEdit == true)
                {
                    var check = new CheckBox { Content = caption, IsChecked = project.Selected == project.Editable, MinHeight = 28 };
                    check.Click += async (_, _) => await EditRemote("selectQueue", check.IsChecked, id);
                    label = check;
                }
                Grid.SetColumn(label, 2);
                projectRow.Children.Add(label);
                remoteJobs.Items.Add(projectRow);
                if (folded) continue;
            }
            else if (name is not null) remoteJobs.Items.Add(Text(name, 13, strong: true));
            var ordered = group.OrderBy<RemoteJob, object?>(job => jobSortColumn switch
            {
                1 => job.Kind, 2 => job.Bytes, 3 => job.State, _ => job.Name
            });
            foreach (var job in jobDescending ? ordered.Reverse() : ordered)
            {
                var choice = new CheckBox { IsChecked = job.Selected, IsEnabled = job.Editable, MinWidth = 30, Width = 30 };
                AutomationProperties.SetName(choice, job.Name);
                choice.Click += async (_, _) => await RemoteAction(new("select", JobId: job.Id, Selected: choice.IsChecked));
                var file = RemoteCell(Path.GetFileName(job.Name));
                file.Margin = new Thickness(74, 0, 0, 0);
                var symbol = new FontIcon { Glyph = FileGlyph(job.Name), FontSize = 15, HorizontalAlignment = HorizontalAlignment.Left,
                    Margin = new Thickness(50, 0, 0, 0) };
                var state = RemoteCell("");
                var row = RemoteColumns(new Grid { Children = { file, choice, symbol } }, RemoteCell(job.Kind ?? "—"),
                    RemoteSize(job.Bytes), state);
                var item = new ListViewItem { Content = row, HorizontalContentAlignment = HorizontalAlignment.Stretch };
                var current = job;
                void UpdateState(RemoteJob value)
                {
                    current = value;
                    var label = value.Progress is double fraction ? $"{value.State} {fraction:P0}" : value.State;
                    if (state.Text == label) return;
                    state.Text = label;
                    ToolTipService.SetToolTip(state, label);
                }
                remoteRows[job.Id] = UpdateState;
                UpdateState(job);
                item.Tapped += (_, _) =>
                {
                    remoteDetail.Visibility = Visibility.Visible;
                    remoteDetail.Text = string.Join("  ·  ",
                        new[] { current.Name, current.Detail, current.Specification, current.Message }.Where(x => !string.IsNullOrWhiteSpace(x)));
                };
                if (job.Retryable == true && snapshot?.Queue?.CanEdit == true)
                {
                    var retry = new MenuFlyoutItem { Text = "重新加入佇列" };
                    retry.Click += async (_, _) => await EditRemote("requeue", jobs: [job.Id]);
                    item.ContextFlyout = new MenuFlyout { Items = { retry } };
                }
                remoteJobs.Items.Add(item);
            }
        }
    }

    private Task EditRemote(string operation, bool? selected = null, Guid? project = null, Guid[]? jobs = null) =>
        RemoteAction(new(operation, Revision: remoteSnapshot?.Queue?.Revision,
            Selected: selected, ProjectId: project, JobIds: jobs));

    private Task RunRemoteCommand(string operation) => RemoteAction(new(operation,
        RunId: remoteSnapshot?.Controls?.RunId));

    private async Task ClearRemoteQueue()
    {
        if (remoteSelected is not { } peer || remoteSnapshot?.Queue is not { CanClear: true } q) return;
        if (await Choose($"清空「{peer.Name}」的工作區？", "原始檔案、已完成輸出及封存紀錄會保留。", "確認清空")
            == ContentDialogResult.Primary && remoteSelected?.Id == peer.Id)
            await RemoteAction(new("clearQueue", Revision: q.Revision));
    }

    private async Task CancelRemoteBatch()
    {
        if (remoteSelected is not { } peer || remoteSnapshot?.Controls is not { } controls) return;
        var result = await Choose($"取消「{peer.Name}」上的批次？", "請選擇如何處理本批已完成的輸出。",
            "保留已完成輸出", "移除本批輸出");
        if (result == ContentDialogResult.None || remoteSelected?.Id != peer.Id) return;
        if (!controls.CanCancel && controls.CanPause)
        {
            await RemoteAction(new("pause", RunId: controls.RunId));
            if (remoteSnapshot?.Controls is not { CanCancel: true } paused || paused.RunId != controls.RunId) return;
        }
        await RemoteAction(new("cancel", RunId: controls.RunId,
            DeleteGenerated: result == ContentDialogResult.Secondary));
    }

    private void UpdateRemoteWorkspace(bool ready)
    {
        remoteBrowser.Visibility = Show(remoteSnapshot is not null && !ShowingRemoteQueue);
        remoteQueue.Visibility = Show(ShowingRemoteQueue);
        remoteBrowser.IsEnabled = remoteQueue.IsEnabled = ready;
        backRemote.IsEnabled = remoteBack.Count > 0;
        forwardRemote.IsEnabled = remoteForward.Count > 0;
        returnRemote.Visibility = Show(choosingRemote);
        var paths = RemoteScanPaths();
        var s = remoteSnapshot;
        var q = s?.Queue;
        var c = s?.Controls;
        remoteHint.Text = s?.CanScan == false ? s.Message :
            paths.Length > 16 ? "一次最多選取 16 個資料夾" :
            paths.Length > 1 && !remoteMulti ? "請更新主機以支援多選掃描" :
            remoteFiles.SelectedItems.Count == 0 ? remoteDirectory?.Path is null ? "雙擊開啟資料夾，按住 Ctrl 可多選" : "將掃描目前資料夾" :
            paths.Length == 0 ? "請選取資料夾" : $"將掃描所選的 {paths.Length} 個資料夾";
        Label(remoteScan, paths.Length > 1 ? $"掃描 {paths.Length} 個資料夾" : "掃描資料夾", "\uE721");
        remoteScan.IsEnabled = ready && paths.Length is > 0 and <= 16 && (remoteMulti || paths.Length == 1) && s?.CanScan == true;
        nextRemote.Visibility = Show(s?.CanScan == true);
        settingsRemote.IsEnabled = q?.CanEdit != false;
        clearRemote.Visibility = Show(q?.CanClear == true);
        retryRemote.Visibility = Show(q is { CanEdit: true, Retryable: > 0 });
        allRemote.Visibility = noneRemote.Visibility = Show(q is { CanEdit: true, Jobs: > 0 });
        noneRemote.IsEnabled = q?.Selected > 0;
        pauseRemote.Visibility = Show(c?.CanPause == true);
        resumeRemote.Visibility = Show(c?.CanResume == true);
        cancelRemote.Visibility = Show(c?.CanCancel == true || c?.CanPause == true);
        remoteStart.Visibility = Show(c?.CanPause != true && c?.CanResume != true && c?.CanCancel != true &&
            s?.Phase is not ("掃描中" or "正在停止"));
        remoteEstimate.Visibility = Show(q?.CanEdit == true);
    }
}
