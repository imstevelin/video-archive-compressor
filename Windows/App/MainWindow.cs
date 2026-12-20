using System.ComponentModel;
using Microsoft.UI;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Markup;
using Microsoft.UI.Xaml.Media;

namespace VideoArchive.Desktop;

internal sealed partial class MainWindow : Window
{
    private readonly ArchiveStore store;
    private readonly Archive archive;
    private readonly ArchiveEngine engine;
    private readonly Workspace workspace;
    private readonly Scanner scanner;
    private readonly Grid root = new();
    private readonly NavigationView navigation = new()
    {
        PaneDisplayMode = NavigationViewPaneDisplayMode.Auto, IsBackButtonVisible = NavigationViewBackButtonVisible.Collapsed,
        IsSettingsVisible = false, AlwaysShowHeader = false, OpenPaneLength = 246, CompactModeThresholdWidth = 680,
        ExpandedModeThresholdWidth = 960
    };
    private readonly NavigationViewItem workspacePage = new() { Content = "工作區", Icon = new FontIcon { Glyph = "\uE8FD" } };
    private readonly NavigationViewItem historyPage = new() { Content = "轉碼紀錄", Icon = new FontIcon { Glyph = "\uE81C" } };
    private readonly NavigationViewItem settingsPage = new() { Content = "封存設定", Icon = new SymbolIcon(Symbol.Setting) };
    private readonly StackPanel sourcePane = new() { Spacing = 8 };
    private readonly StackPanel peerPane = new() { Spacing = 8 };
    private readonly StackPanel queueCommands = new() { Orientation = Orientation.Horizontal, Spacing = 8 };
    private readonly Grid page = new() { RowSpacing = 0 };
    private readonly Grid pageHeader = new() { ColumnSpacing = 24 };
    private readonly Grid fileTools = new() { HorizontalAlignment = HorizontalAlignment.Right, VerticalAlignment = VerticalAlignment.Center };
    private readonly ListView jobs = new() { SelectionMode = ListViewSelectionMode.Extended };
    private readonly ListView drafts = new() { SelectionMode = ListViewSelectionMode.Single, MaxHeight = 198 };
    private readonly AutoSuggestBox search = new() { PlaceholderText = "搜尋專案或檔案", VerticalAlignment = VerticalAlignment.Center, QueryIcon = new SymbolIcon(Symbol.Find) };
    private readonly TextBlock heading = Text("工作區", 32, strong: true);
    private readonly TextBlock pageDescription = Secondary("", 14, wrap: true);
    private readonly TextBlock overview = Secondary("", 13, wrap: true);
    private readonly TextBlock detail = Secondary("", 13, wrap: true);
    private readonly TextBlock status = Text("", 14, strong: true);
    private readonly TextBlock progressLabel = Secondary("", 13, wrap: true);
    private readonly ProgressBar progress = new() { Minimum = 0, Maximum = 100 };
    private readonly InfoBar info = new() { IsClosable = true };
    private readonly StackPanel tableHeader = new() { Orientation = Orientation.Horizontal };
    private readonly Grid tableArea = new();
    private readonly Grid filePage = new() { RowSpacing = 0 };
    private readonly Grid workspaceSurface = new();
    private readonly Border settingsSurface = new();
    private readonly CommandBar commands = new() { DefaultLabelPosition = CommandBarDefaultLabelPosition.Collapsed, IsDynamicOverflowEnabled = true };
    private readonly Button run = new();
    private readonly Button pause = new();
    private readonly Button stop = new();
    private readonly Button newWork = new();
    private readonly Button retryAll = new();
    private readonly Button add = new();
    private readonly Button scan = new();
    private readonly Button removeDraft = new();
    private readonly Button clearDrafts = new();
    private readonly TextBlock workSummary = Secondary("", 13, wrap: true);
    private readonly AppBarButton retry = new();
    private readonly AppBarButton remove = new();
    private readonly AppBarButton relink = new();
    private readonly AppBarButton relinkOutput = new();
    private readonly AppBarButton showOutput = new();
    private readonly CheckBox select = new();
    private readonly TextBlock emptyTitle = Text("", 22, strong: true);
    private readonly TextBlock emptyDescription = Secondary("", 13, wrap: true);
    private readonly StackPanel empty = new()
    {
        MaxWidth = 390, Spacing = 12, VerticalAlignment = VerticalAlignment.Center, HorizontalAlignment = HorizontalAlignment.Center,
        Margin = new Thickness(18)
    };
    private readonly StackPanel setup = new() { Spacing = 14 };
    private readonly TextBlock sourcesEmpty = Secondary("尚未選擇來源資料夾", 13, wrap: true);
    private readonly StackPanel summary = new() { Spacing = 5 };
    private readonly Grid actionArea = new() { ColumnSpacing = 12 };
    private readonly TextBlock sourceCount = Secondary("", 14, wrap: true);
    private readonly TextBlock presetPreview = Text("", 14, strong: true, wrap: true);
    private readonly TextBlock destinationPreview = Secondary("", 13, wrap: true);
    private readonly TextBlock completionTitle = Text("", 21, strong: true, wrap: true);
    private readonly TextBlock completionMetrics = Secondary("", 14, wrap: true);
    private readonly FontIcon completionIcon = new() { FontSize = 22, VerticalAlignment = VerticalAlignment.Top };
    private Border? completionCard;
    private Border? dropCard;
    private FontIcon? dropIcon;
    private Border? activityCard;
    private ScrollViewer? setupScroll;
    private DataTemplate? projectTemplate;
    private bool scanning;
    private bool finishedView;
    private bool inSettings;
    private CancellationTokenSource? batchCancel;
    private Task? batch;
    private CancellationTokenSource? pendingOperation;
    private Project? selected;
    private bool history;
    private bool refreshing;
    private bool closing;
    private bool stopping;
    private bool closeReady;
    private readonly HashSet<Guid> collapsedProjects = [];
    private readonly Dictionary<string, Button> sortHeaders = [];
    private string sortColumn = "name";
    private bool ascending = true;
    private IReadOnlyList<JobRow> shown = [];
    private DateTime lastRefresh;
    private readonly Dictionary<string, int> widths = new() { ["role"] = 122, ["size"] = 104, ["state"] = 108 };

    public MainWindow()
    {
        store = new(DesktopApp.WorkspaceDirectory);
        archive = store.Load();
        var media = new MediaTools();
        scanner = new(media);
        engine = new(archive, store, media);
        workspace = new(archive, store, engine);
        Title = "媒體專案壓縮工具";
        NativeWindows.PositionWindow(this);
        var icon = Path.Combine(AppContext.BaseDirectory, "App.ico");
        if (File.Exists(icon)) AppWindow.SetIcon(icon);
        SystemBackdrop = new MicaBackdrop();
        AppWindow.Closing += OnClosing;

        Configure(add, "加入資料夾", "\uE8F4", AddSource);
        Configure(scan, "開始掃描", "\uE721", Scan);
        Configure(run, "開始封存", "\uE768", Start);
        Configure(pause, "暫停", "\uE769", TogglePause);
        Configure(stop, "取消封存", "\uE71A", Cancel);
        Configure(newWork, "新工作", "\uE710", NewWork);
        Configure(retryAll, "重試失敗檔案", "\uE72C", RetryAll);
        Configure(removeDraft, "移除所選來源", "\uE738", async () =>
        {
            if (drafts.SelectedItem is not DraftRow source) return;
            if (source.Project is { } project) await RemoveProject(project);
            else
            {
                workspace.RemoveDraft(source.Path);
                Refresh();
            }
        });
        Configure(clearDrafts, "清空待掃描清單", "\uE894", () =>
        {
            workspace.RemoveDraft(null);
            Refresh();
            return Task.CompletedTask;
        });
        foreach (var accent in new[] { add, scan, run, newWork })
            accent.Style = (Style)Application.Current.Resources["AccentButtonStyle"];

        ConfigureCommand(retry, "重新加入隊列", "\uE72C", Retry);
        ConfigureCommand(remove, "移出工作區", "\uE738", RemoveProject);
        ConfigureCommand(relink, "重新連接來源", "\uE71B", Relink);
        ConfigureCommand(relinkOutput, "重新連接輸出", "\uE8B7", RelinkOutput);
        ConfigureCommand(showOutput, "開啟輸出", "\uE8A7", () =>
        {
            if (selected?.Output is { } path) NativeWindows.Reveal(path);
            return Task.CompletedTask;
        });

        var titleBar = BuildLayout();
        Content = root;
        SetTitleBar(titleBar);
        WireEvents();
        SetPage(false);

        engine.Progress += value => DispatcherQueue.TryEnqueue(() => ProgressChanged(value));
        _ = Initialize();
    }

    private async Task Initialize()
    {
        firstLoad = true;
        Refresh();
        try
        {
            await Task.Run(() =>
            {
                foreach (var project in archive.Projects.Concat(archive.History)) engine.Recover(project);
                if (archive.Projects.Any(p => p.Output is not null)) engine.MarkStopped();
                store.Save(archive);
            });
            if (archive.OfflineSource is { } blockedSource)
            {
                status.Text = "素材離線，封存已暫停";
                ShowOfflineSource(blockedSource);
            }
            else if (archive.Projects.Any(p => p.Output is not null && p.Jobs.Any(x => x.Enabled && x.State == JobState.Waiting)))
                Notice("已載入上次工作階段", "按「開始封存」即可繼續等待中的檔案。", InfoBarSeverity.Informational);
        }
        catch (Exception error)
        {
            Notice("無法恢復上次工作階段", error.Message, InfoBarSeverity.Warning);
        }
        finally
        {
            firstLoad = false;
            Refresh();
        }
    }

    private bool firstLoad;

    private void WireEvents()
    {
        navigation.SelectionChanged += (_, args) =>
        {
            if (args.SelectedItem is NavigationViewItem item) NavigateTo(item);
        };
        drafts.SelectionChanged += (_, _) => UpdateButtons();
        jobs.SelectionChanged += (_, _) =>
        {
            if (refreshing) return;
            selected = ProjectFor(jobs.SelectedItem);
            UpdateDetail();
        };
        jobs.RightTapped += (_, e) =>
        {
            // Keep an existing multiselection when opening its context menu.
            for (var element = e.OriginalSource as DependencyObject; element is not null;
                element = VisualTreeHelper.GetParent(element))
            {
                if (element is not ListViewItem container) continue;
                var item = jobs.ItemFromContainer(container);
                if (item is not null && !jobs.SelectedItems.Contains(item)) jobs.SelectedItem = item;
                break;
            }
            UpdateDetail();
        };
        search.TextChanged += (_, _) =>
        {
            if (refreshing) return;
            collapsedProjects.Clear();
            Refresh();
        };
        select.Click += (_, _) =>
        {
            if (Busy || history || workspace.Result is not null) return;
            var value = select.IsChecked == true;
            foreach (var row in shown.Where(row => row.CanSelect)) row.Job.Enabled = value;
            store.Save(archive);
            foreach (var row in shown) row.Changed();
            UpdateOverview();
            UpdateButtons();
        };
        var menu = new MenuFlyout();
        var retryItem = new MenuFlyoutItem { Text = "重新加入隊列" };
        retryItem.Click += async (_, _) => await Guard(Retry);
        var revealSource = new MenuFlyoutItem { Text = "在檔案總管顯示" };
        revealSource.Click += async (_, _) => await Guard(() =>
        {
            if (jobs.SelectedItem is JobRow row)
            {
                var path = row.Job.Receipt is { Published: true } done && row.Project.Output is { } output
                    ? ArchiveFiles.Resolve(output, done.Relative) : ArchiveFiles.Resolve(row.Project.Source, row.Job.Relative);
                NativeWindows.Reveal(path);
            }
            else if (jobs.SelectedItem is ProjectRow group)
                NativeWindows.Reveal(group.Project.Output ?? group.Project.Source);
            return Task.CompletedTask;
        });
        menu.Items.Add(retryItem);
        menu.Items.Add(revealSource);
        menu.Opening += (_, _) => retryItem.IsEnabled = retry.IsEnabled;
        jobs.ContextFlyout = menu;
    }

    private Button HeaderButton(string title, string column)
    {
        var button = new Button { Content = title, Padding = new Thickness(0, 4, 0, 4), FontSize = 12 };
        sortHeaders[column] = button;
        button.Tag = title;
        button.Content = title + (sortColumn == column ? ascending ? " ↑" : " ↓" : "");
        button.Background = new SolidColorBrush(Colors.Transparent);
        button.BorderThickness = new Thickness(0);
        button.Click += (_, _) =>
        {
            ascending = sortColumn == column ? !ascending : column != "size";
            sortColumn = column;
            foreach (var (key, header) in sortHeaders)
                header.Content = $"{header.Tag}" + (key == column ? ascending ? " ↑" : " ↓" : "");
            RefreshRows(rebuildHistory: false);
        };
        AutomationProperties.SetName(button, $"依{title}排序");
        return button;
    }

    private void RebuildColumns()
    {
        tableHeader.Children.Clear();
        foreach (var (id, label) in new[] { ("role", "類型"), ("size", "來源容量"), ("state", "狀態") })
        {
            var cell = new Grid { Width = widths[id] };
            var button = HeaderButton(label, id);
            button.HorizontalAlignment = id == "size" ? HorizontalAlignment.Right : HorizontalAlignment.Left;
            if (id == "size") button.Margin = new Thickness(0, 0, 16, 0);
            cell.Children.Add(button);
            var resize = new Border { Width = 10, Background = new SolidColorBrush(Colors.Transparent), HorizontalAlignment = HorizontalAlignment.Right };
            ToolTipService.SetToolTip(resize, "拖曳調整欄寬");
            double origin = 0;
            int before = widths[id];
            resize.PointerPressed += (_, e) =>
            {
                origin = e.GetCurrentPoint(root).Position.X;
                before = widths[id];
                resize.CapturePointer(e.Pointer);
                e.Handled = true;
            };
            resize.PointerMoved += (_, e) =>
            {
                if (!resize.PointerCaptures.Any()) return;
                cell.Width = Math.Clamp(before + e.GetCurrentPoint(root).Position.X - origin, 74, 270);
            };
            resize.PointerReleased += (_, e) =>
            {
                if (!resize.PointerCaptures.Any()) return;
                widths[id] = (int)cell.Width;
                resize.ReleasePointerCapture(e.Pointer);
                RebuildColumns();
            };
            cell.Children.Add(resize);
            tableHeader.Children.Add(cell);
        }
        var jobTemplate = (DataTemplate)XamlReader.Load($$"""
            <DataTemplate xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
                xmlns:automation="using:Microsoft.UI.Xaml.Automation">
              <Grid MinHeight="32">
                <Grid.ColumnDefinitions>
                  <ColumnDefinition Width="34"/><ColumnDefinition Width="*"/>
                  <ColumnDefinition Width="{{widths["role"]}}"/><ColumnDefinition Width="{{widths["size"]}}"/>
                  <ColumnDefinition Width="{{widths["state"]}}"/>
                </Grid.ColumnDefinitions>
                <CheckBox Grid.Column="0" MinWidth="0" MinHeight="28" VerticalAlignment="Center" IsChecked="{Binding Enabled, Mode=TwoWay}"
                    IsEnabled="{Binding CanSelect}" Visibility="{Binding CheckVisibility}"
                    automation:AutomationProperties.Name="{Binding DisplayName}"/>
                <Grid Grid.Column="1" Margin="16,0,10,0" ToolTipService.ToolTip="{Binding DisplayName}">
                  <Grid.ColumnDefinitions><ColumnDefinition Width="24"/><ColumnDefinition Width="*"/></Grid.ColumnDefinitions>
                  <FontIcon Glyph="{Binding Symbol}" FontSize="15" HorizontalAlignment="Left"
                      Foreground="{ThemeResource TextFillColorSecondaryBrush}"/>
                  <TextBlock Grid.Column="1" FontSize="13" VerticalAlignment="Center" Text="{Binding DisplayName}" TextTrimming="CharacterEllipsis"/>
                </Grid>
                <TextBlock Grid.Column="2" Margin="0,0,6,0" FontSize="13" VerticalAlignment="Center"
                    Foreground="{ThemeResource TextFillColorSecondaryBrush}" Text="{Binding Type}" TextTrimming="CharacterEllipsis" ToolTipService.ToolTip="{Binding Type}"/>
                <TextBlock Grid.Column="3" Margin="0,0,16,0" TextAlignment="Right" FontSize="13" VerticalAlignment="Center"
                    Text="{Binding Size}" TextTrimming="CharacterEllipsis"/>
                <TextBlock Grid.Column="4" FontSize="13" VerticalAlignment="Center" Text="{Binding State}" TextTrimming="CharacterEllipsis"/>
              </Grid>
            </DataTemplate>
            """);
        jobs.ItemTemplateSelector = new FileRowTemplateSelector(projectTemplate!, jobTemplate);
    }

    private static Border Card(UIElement content, Thickness? padding = null) => new()
    {
        Style = (Style)Application.Current.Resources["ArchiveCardStyle"],
        Padding = padding ?? new Thickness(0), Child = content
    };

    private static TextBlock Secondary(string text, double size, bool wrap = false)
    {
        var label = Text(text, size, wrap: wrap);
        label.Style = (Style)Application.Current.Resources["ArchiveSecondaryTextStyle"];
        return label;
    }

    private static TextBlock Text(string text, double size, bool strong = false, bool wrap = false) => new()
    {
        Text = text, FontSize = size,
        FontWeight = strong ? Microsoft.UI.Text.FontWeights.SemiBold : Microsoft.UI.Text.FontWeights.Normal,
        TextWrapping = wrap ? TextWrapping.Wrap : TextWrapping.NoWrap,
        TextTrimming = TextTrimming.CharacterEllipsis
    };

    private static void Place(Grid grid, FrameworkElement element, int row)
    {
        grid.Children.Add(element);
        Grid.SetRow(element, row);
    }

    private void Configure(Button button, string title, string icon, Func<Task> operation)
    {
        Label(button, title, icon);
        button.Click += async (_, _) => await Guard(operation);
    }

    private void ConfigureCommand(AppBarButton button, string title, string icon, Func<Task> operation)
    {
        button.Label = title;
        button.Icon = new FontIcon { Glyph = icon };
        button.Click += async (_, _) => await Guard(operation);
    }

    private static void Label(Button button, string title, string icon)
    {
        var item = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 7 };
        item.Children.Add(new FontIcon { Glyph = icon, FontSize = 14 });
        item.Children.Add(Text(title, 13));
        button.Content = item;
        AutomationProperties.SetName(button, title);
    }

    private async Task Guard(Func<Task> operation)
    {
        try { await operation(); }
        catch (OperationCanceledException) { }
        catch (Exception error) { Notice("操作未完成", error.Message, InfoBarSeverity.Error); }
    }

    private void Notice(string title, string message, InfoBarSeverity severity)
    {
        info.Title = title;
        info.Message = Scanner.Abbreviate(message);
        info.Severity = severity;
        info.IsOpen = true;
    }

    private bool Busy => ArchiveBusy || updateCancel is not null;
    private bool ArchiveBusy => batch is not null || pendingOperation is not null || firstLoad || stopping;

    public sealed record DraftRow(string Name, string Path, string State, Project? Project);
    private sealed class FoldCommand(Action toggle) : System.Windows.Input.ICommand
    {
        public event EventHandler? CanExecuteChanged { add { } remove { } }
        public bool CanExecute(object? parameter) => true;
        public void Execute(object? parameter) => toggle();
    }

    public sealed record ProjectRow(Project Project, string Title, string Path, bool Collapsed, System.Windows.Input.ICommand Toggle)
    {
        public string Chevron => Collapsed ? "\uE76C" : "\uE70D";
        public string ActionLabel => (Collapsed ? "展開 " : "收合 ") + Project.Name;
    }

    private static string FileGlyph(string name) => Path.GetExtension(name).ToLowerInvariant() switch
    {
        ".mov" or ".mp4" or ".mkv" or ".avi" or ".mxf" or ".webm" => "\uE714",
        ".wav" or ".mp3" or ".m4a" or ".flac" or ".aiff" or ".opus" => "\uE8D6",
        ".jpg" or ".jpeg" or ".png" or ".heic" or ".dng" or ".arw" or ".cr3" or ".nef" or ".webp" => "\uEB9F",
        _ => "\uE8A5"
    };

    private sealed class FileRowTemplateSelector(DataTemplate project, DataTemplate file) : DataTemplateSelector
    {
        protected override DataTemplate SelectTemplateCore(object item) =>
            item is ProjectRow ? project : file;

        protected override DataTemplate SelectTemplateCore(object item, DependencyObject container) =>
            SelectTemplateCore(item);
    }

    public sealed class JobRow(Project project, Job job, MainWindow window) : INotifyPropertyChanged
    {
        public Project Project { get; } = project;
        public Job Job { get; } = job;
        public string DisplayName => Job.Relative;
        public string Symbol => Job.Role switch
        {
            Role.Camera or Role.Finished or Role.Video => "\uE714",
            Role.AudioMaster or Role.CompressedAudio => "\uE8D6",
            Role.Image => "\uEB9F",
            _ => FileGlyph(Job.Relative)
        };
        public string Type => Labels.For(Job.Role);
        public string Size => FormatSize(Job.Bytes);
        public string State => Job.State == JobState.Waiting && Job.Progress > 0 ? $"{Job.Progress:P0}" :
            !Job.Enabled && Job.State == JobState.Waiting ? "未勾選" : Labels.For(Job.State);
        public bool CanSelect => !window.Busy && !window.history && !window.finishedView && Job.State == JobState.Waiting;
        public Visibility CheckVisibility => window.history || window.finishedView ? Visibility.Collapsed : Visibility.Visible;
        public bool Enabled
        {
            get => Job.Enabled;
            set
            {
                if (!CanSelect || value == Job.Enabled) return;
                Job.Enabled = value;
                Changed();
                window.SaveSelection();
            }
        }
        public event PropertyChangedEventHandler? PropertyChanged;
        public void Changed() => PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(string.Empty));
    }
}
