using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;

using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Markup;
using Windows.ApplicationModel.DataTransfer;
using Windows.Storage;

namespace VideoArchive.Desktop;

internal sealed partial class MainWindow
{
    private readonly Button setupSettings = new(), stopSetup = new();

    private static Border Surface(UIElement child, Thickness? padding = null) => new()
    {
        Child = child, Padding = padding ?? new Thickness(0),
        Style = (Style)Application.Current.Resources["ArchiveTableStyle"]
    };

    private TitleBar BuildLayout()
    {
        ExtendsContentIntoTitleBar = true;
        var titleBar = new TitleBar
        {
            Title = Title, Height = 44,
            IconSource = new BitmapIconSource { UriSource = new Uri(Path.Combine(AppContext.BaseDirectory, "App.ico")), ShowAsMonochrome = false }
        };
        root.RowDefinitions.Add(new() { Height = GridLength.Auto });
        root.RowDefinitions.Add(new() { Height = new GridLength(1, GridUnitType.Star) });
        Place(root, titleBar, 0);

        AutomationProperties.SetAutomationId(workspacePage, "WorkspaceNav");
        AutomationProperties.SetAutomationId(historyPage, "HistoryNav");
        AutomationProperties.SetAutomationId(settingsPage, "SettingsNav");
        AutomationProperties.SetAutomationId(heading, "PageTitle");
        AutomationProperties.SetAutomationId(completionTitle, "CompletionTitle");
        navigation.MenuItems.Add(workspacePage);
        AutomationProperties.SetAutomationId(remotePage, "RemoteNav");
        navigation.MenuItems.Add(remotePage);
        navigation.MenuItems.Add(settingsPage);
        navigation.MenuItems.Add(historyPage);
        navigation.MenuItems.Add(aboutPage);
        var context = new StackPanel { Margin = new Thickness(12, 8, 12, 14) };
        context.Children.Add(sourcePane);
        context.Children.Add(peerPane);
        navigation.PaneFooter = context;
        AutomationProperties.SetAutomationId(context, "ContextSidebar");
        navigation.PaneDisplayMode = NavigationViewPaneDisplayMode.Left;
        navigation.IsPaneOpen = true;
        navigation.PaneOpened += (_, _) => context.Visibility = Visibility.Visible;
        navigation.PaneClosed += (_, _) => context.Visibility = Visibility.Collapsed;
        navigation.Loaded += (_, _) => context.Visibility = Show(navigation.IsPaneOpen);
        root.SizeChanged += (_, e) =>
        {
            var mode = e.NewSize.Width < 900 ? NavigationViewPaneDisplayMode.LeftCompact : NavigationViewPaneDisplayMode.Left;
            if (navigation.PaneDisplayMode != mode)
            {
                navigation.PaneDisplayMode = mode;
                navigation.IsPaneOpen = mode == NavigationViewPaneDisplayMode.Left;
            }
            context.Height = Math.Max(150, e.NewSize.Height - 352);
            drafts.MaxHeight = Math.Max(64, context.Height - 94);
            remotePeers.MaxHeight = context.Height - 36;
        };
        AutomationProperties.SetAutomationId(aboutPage, "AboutNav");
        BuildAbout();
        BuildRemote();
        Place(root, navigation, 1);

        pageHeader.Margin = new Thickness(20, 10, 20, 10);
        pageHeader.MinHeight = 36;
        settingsSurface.Padding = new Thickness(20, 4, 20, 16);
        actionArea.Margin = new Thickness(20, 10, 20, 14);
        info.Margin = new Thickness(16, 0, 16, 8);
        page.RowDefinitions.Add(new() { Height = GridLength.Auto });
        page.RowDefinitions.Add(new() { Height = GridLength.Auto });
        page.RowDefinitions.Add(new() { Height = new GridLength(1, GridUnitType.Star) });
        page.RowDefinitions.Add(new() { Height = GridLength.Auto });
        var header = new StackPanel { Spacing = 2, VerticalAlignment = VerticalAlignment.Center };
        AutomationProperties.SetHeadingLevel(heading, AutomationHeadingLevel.Level1);
        header.Children.Add(heading);
        header.Children.Add(pageDescription);
        pageHeader.ColumnDefinitions.Add(new() { Width = new GridLength(1, GridUnitType.Star) });
        pageHeader.ColumnDefinitions.Add(new() { Width = GridLength.Auto });
        pageHeader.RowDefinitions.Add(new() { Height = GridLength.Auto });
        pageHeader.RowDefinitions.Add(new() { Height = GridLength.Auto });
        Place(pageHeader, header, 0);
        Place(pageHeader, fileTools, 0);
        Grid.SetColumn(fileTools, 1);
        Place(page, pageHeader, 0);
        Place(page, info, 1);
        Place(page, workspaceSurface, 2);
        Place(page, settingsSurface, 2);
        Grid.SetRowSpan(settingsSurface, 2);
        Place(page, remoteSurface, 2);
        Grid.SetRowSpan(remoteSurface, 2);
        Place(page, aboutSurface, 2);
        Grid.SetRowSpan(aboutSurface, 2);

        workspaceSurface.RowDefinitions.Add(new() { Height = GridLength.Auto });
        workspaceSurface.RowDefinitions.Add(new() { Height = new GridLength(1, GridUnitType.Star) });
        BuildFiles();
        BuildSetup();
        BuildActions();

        navigation.Content = new Border
        {
            Style = (Style)Application.Current.Resources["ArchiveSurfaceStyle"], Child = page
        };
        page.SizeChanged += (_, e) =>
        {
            search.Width = e.NewSize.Width < 630 ? 150 : 208;
            // Keep tools beside the title when there is room, and below it in narrow windows.
            var compact = e.NewSize.Width < 640;
            pageHeader.RowSpacing = compact ? 12 : 0;
            Grid.SetRow(fileTools, compact ? 1 : 0);
            Grid.SetColumn(fileTools, compact ? 0 : 1);
            Grid.SetColumnSpan(fileTools, compact ? 2 : 1);
            fileTools.Width = Math.Max(0, Math.Min(480, e.NewSize.Width - 40));
        };
        return titleBar;
    }

    private void BuildFiles()
    {
        for (var row = 0; row < 3; row++)
            filePage.RowDefinitions.Add(new()
            {
                Height = row == 1 ? new GridLength(1, GridUnitType.Star) : GridLength.Auto
            });
        fileTools.RowDefinitions.Add(new() { Height = GridLength.Auto });
        search.HorizontalAlignment = HorizontalAlignment.Right;
        AutomationProperties.SetName(search, "搜尋專案或檔案");
        var tools = new Grid { ColumnSpacing = 12 };
        tools.ColumnDefinitions.Add(new() { Width = GridLength.Auto });
        tools.ColumnDefinitions.Add(new() { Width = new GridLength(1, GridUnitType.Star) });
        returnToSetup.VerticalAlignment = VerticalAlignment.Center;
        tools.Children.Add(returnToSetup);
        Grid.SetColumn(search, 1);
        tools.Children.Add(search);
        Place(fileTools, tools, 0);

        commands.PrimaryCommands.Add(showOutput);
        commands.PrimaryCommands.Add(retry);
        commands.SecondaryCommands.Add(relink);
        commands.SecondaryCommands.Add(relinkOutput);
        commands.SecondaryCommands.Add(remove);
        commands.DefaultLabelPosition = CommandBarDefaultLabelPosition.Collapsed;
        commands.Width = 132;
        commands.HorizontalAlignment = HorizontalAlignment.Right;
        commands.VerticalAlignment = VerticalAlignment.Center;
        tools.ColumnDefinitions.Add(new() { Width = GridLength.Auto });
        Grid.SetColumn(commands, 2);
        tools.Children.Add(commands);
        historyActions.HorizontalAlignment = HorizontalAlignment.Left;
        tools.Children.Add(historyActions);

        queueCommands.Children.Add(stop);
        queueCommands.Children.Add(pause);
        queueCommands.Children.Add(run);
        overview.VerticalAlignment = VerticalAlignment.Center;
        var toolbar = RemoteBar(overview, queueCommands);
        toolbar.Margin = new Thickness(20, 0, 20, 10);
        var top = new StackPanel();
        top.Children.Add(BuildHistory());
        top.Children.Add(toolbar);
        Place(filePage, top, 0);
        tableArea.RowDefinitions.Add(new() { Height = GridLength.Auto });
        tableArea.RowDefinitions.Add(new() { Height = new GridLength(1, GridUnitType.Star) });
        var header = new Grid { Margin = new Thickness(14, 4, 14, 4) };
        header.ColumnDefinitions.Add(new() { Width = new GridLength(38) });
        header.ColumnDefinitions.Add(new() { Width = new GridLength(1, GridUnitType.Star) });
        header.ColumnDefinitions.Add(new() { Width = GridLength.Auto });
        select.MinWidth = 0;
        select.HorizontalAlignment = HorizontalAlignment.Left;
        AutomationProperties.SetName(select, "勾選顯示的檔案");
        header.Children.Add(select);
        var name = HeaderButton("檔案名稱", "name");
        name.HorizontalAlignment = HorizontalAlignment.Left;
        header.Children.Add(name);
        Grid.SetColumn(name, 1);
        header.Children.Add(tableHeader);
        Grid.SetColumn(tableHeader, 2);
        Place(tableArea, header, 0);
        Place(tableArea, jobs, 1);
        Place(tableArea, empty, 1);
        empty.Children.Add(new FontIcon { Glyph = "\uE8B7", FontSize = 34, HorizontalAlignment = HorizontalAlignment.Center });
        emptyTitle.TextAlignment = TextAlignment.Center;
        emptyDescription.TextAlignment = TextAlignment.Center;
        empty.Children.Add(emptyTitle);
        empty.Children.Add(emptyDescription);
        jobs.Padding = new Thickness(6, 0, 6, 6);
        jobs.ItemContainerStyle = (Style)XamlReader.Load("""
            <Style xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" TargetType="ListViewItem">
              <Setter Property="HorizontalContentAlignment" Value="Stretch"/>
              <Setter Property="MinHeight" Value="44"/>
              <Setter Property="Padding" Value="8,0"/>
              <Setter Property="CornerRadius" Value="5"/>
            </Style>
            """);
        AutomationProperties.SetName(jobs, "所有專案檔案");
        projectTemplate = (DataTemplate)XamlReader.Load("""
            <DataTemplate xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation">
              <Grid Margin="0,4,0,1" Padding="9,6" CornerRadius="4" ColumnSpacing="10"
                    Background="{ThemeResource ControlFillColorSecondaryBrush}">
                <Grid.ColumnDefinitions><ColumnDefinition Width="18"/><ColumnDefinition Width="*"/></Grid.ColumnDefinitions>
                <FontIcon Glyph="&#xE8B7;" FontSize="16" VerticalAlignment="Center"/>
                <StackPanel Grid.Column="1" Spacing="2">
                  <TextBlock Text="{Binding Title}" FontWeight="SemiBold" TextTrimming="CharacterEllipsis"/>
                  <TextBlock Text="{Binding State}" FontSize="12" Foreground="{ThemeResource TextFillColorSecondaryBrush}"
                             TextTrimming="CharacterEllipsis"/>
                </StackPanel>
              </Grid>
            </DataTemplate>
            """);
        RebuildColumns();
        Place(filePage, Surface(tableArea), 1);
        detail.MaxLines = 4;
        Place(filePage, Surface(detail, new Thickness(20, 10, 20, 10)), 2);
        Place(workspaceSurface, filePage, 1);
    }

    private void BuildSetup()
    {
        setup.HorizontalAlignment = HorizontalAlignment.Stretch;
        setup.MaxWidth = 820;
        setup.Spacing = 20;
        setup.Margin = new Thickness(28, 12, 28, 16);
        var picker = new StackPanel { Spacing = 12 };
        dropIcon = new FontIcon { Glyph = "\uE8F4", FontSize = 34, HorizontalAlignment = HorizontalAlignment.Center };
        dropIcon.FontSize = 46;
        dropIcon.Style = (Style)Application.Current.Resources["ArchiveAccentIcon"];
        picker.Children.Add(dropIcon);
        var title = Text("加入封存專案", 24, strong: true, wrap: true);
        title.TextAlignment = TextAlignment.Center;
        picker.Children.Add(title);
        var prompt = Secondary("選取一個或多個資料夾，或從檔案總管拖曳到這裡。", 14, wrap: true);
        prompt.TextAlignment = TextAlignment.Center;
        picker.Children.Add(prompt);
        sourceCount.TextAlignment = TextAlignment.Center;
        picker.Children.Add(sourceCount);
        add.HorizontalAlignment = HorizontalAlignment.Center;
        picker.Children.Add(add);

        var drop = Card(picker, new Thickness(24, 26, 24, 26));
        dropCard = drop;
        drop.AllowDrop = true;
        drop.DragOver += (_, e) =>
        {
            if (Busy || !e.DataView.Contains(StandardDataFormats.StorageItems)) return;
            e.AcceptedOperation = DataPackageOperation.Copy;
            e.DragUIOverride.Caption = "加入待掃描來源";
            e.Handled = true;
        };
        drop.Drop += async (_, e) =>
        {
            if (Busy || !e.DataView.Contains(StandardDataFormats.StorageItems)) return;
            var deferral = e.GetDeferral();
            try
            {
                await Guard(async () =>
                {
                    var paths = (await e.DataView.GetStorageItemsAsync()).OfType<StorageFolder>()
                        .Select(folder => folder.Path).Where(path => !string.IsNullOrEmpty(path)).ToArray();
                    if (paths.Length == 0) throw new IOException("請拖曳專案資料夾");
                    StageSources(paths);
                });
            }
            finally { deferral.Complete(); }
        };
        setup.Children.Add(drop);

        var pending = sourcePane;
        pending.Children.Add(Text("來源", 13, strong: true));
        pending.Children.Add(sourcesEmpty);
        drafts.ItemTemplate = (DataTemplate)XamlReader.Load("""
            <DataTemplate xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation">
              <Grid ColumnSpacing="10" Padding="0,3">
                <Grid.ColumnDefinitions>
                  <ColumnDefinition Width="22"/><ColumnDefinition Width="*"/>
                </Grid.ColumnDefinitions>
                <FontIcon Glyph="&#xE8B7;" FontSize="17" VerticalAlignment="Center"/>
                <StackPanel Grid.Column="1" Spacing="1">
                  <TextBlock Text="{Binding Name}" FontWeight="SemiBold" TextTrimming="CharacterEllipsis"/>
                  <TextBlock Text="{Binding State}" FontSize="12" Foreground="{ThemeResource TextFillColorSecondaryBrush}"
                    TextTrimming="CharacterEllipsis" ToolTipService.ToolTip="{Binding Path}"/>
                </StackPanel>
              </Grid>
            </DataTemplate>
            """);
        drafts.ItemContainerStyle = (Style)XamlReader.Load("""
            <Style xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" TargetType="ListViewItem">
              <Setter Property="HorizontalContentAlignment" Value="Stretch"/>
              <Setter Property="MinHeight" Value="44"/>
            </Style>
            """);
        AutomationProperties.SetName(drafts, "已選擇的來源資料夾");
        pending.Children.Add(drafts);
        var buttons = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        buttons.Children.Add(removeDraft);
        buttons.Children.Add(clearDrafts);
        pending.Children.Add(buttons);
        CompactRemote(removeDraft, "移除所選來源", "\uE738");
        CompactRemote(clearDrafts, "清空待掃描清單", "\uE894");
        var sidebarAdd = new Button();
        Configure(sidebarAdd, "加入資料夾", "\uE710", AddSource);
        sidebarAdd.SetBinding(Button.IsEnabledProperty, new Microsoft.UI.Xaml.Data.Binding
        {
            Source = add, Path = new PropertyPath("IsEnabled"), Mode = Microsoft.UI.Xaml.Data.BindingMode.OneWay
        });
        buttons.Children.Insert(0, sidebarAdd);

        var review = new Grid { ColumnSpacing = 12 };
        review.ColumnDefinitions.Add(new() { Width = new GridLength(1, GridUnitType.Star) });
        review.ColumnDefinitions.Add(new() { Width = GridLength.Auto });
        var preview = new StackPanel { Spacing = 5 };
        preview.Children.Add(Text("掃描前摘要", 16, strong: true));
        preview.Children.Add(Secondary("封存方案", 12));
        preview.Children.Add(presetPreview);
        review.Children.Add(preview);
        Configure(setupSettings, "檢查設定", "\uE713", () =>
        {
            navigation.SelectedItem = settingsPage;
            return Task.CompletedTask;
        });
        var destination = new StackPanel { Spacing = 5, VerticalAlignment = VerticalAlignment.Center };
        destination.Children.Add(Text("輸出位置", 14, strong: true));
        destination.Children.Add(destinationPreview);
        review.ColumnDefinitions[1].Width = new GridLength(1, GridUnitType.Star);
        review.Children.Add(destination);
        Grid.SetColumn(destination, 1);
        Configure(stopSetup, "停止掃描", "\uE71A", Cancel);
        setup.Children.Add(Card(review, new Thickness(16)));
        // Fix the horizontal extent to the page viewport at every DPI and navigation width.
        setupScroll = new ScrollViewer
        {
            Content = setup, VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
            HorizontalScrollMode = ScrollMode.Disabled, HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled,
            HorizontalContentAlignment = HorizontalAlignment.Stretch
        };
        Place(workspaceSurface, setupScroll, 1);
    }

    private void BuildActions()
    {
        actionArea.ColumnDefinitions.Add(new() { Width = new GridLength(1, GridUnitType.Star) });
        actionArea.ColumnDefinitions.Add(new() { Width = GridLength.Auto });
        actionArea.RowDefinitions.Add(new() { Height = GridLength.Auto });
        actionArea.RowDefinitions.Add(new() { Height = GridLength.Auto });
        actionArea.RowSpacing = 8;

        var feedback = new StackPanel { Spacing = 6 };
        AutomationProperties.SetLiveSetting(status, AutomationLiveSetting.Polite);
        feedback.Children.Add(status);
        feedback.Children.Add(progress);
        feedback.Children.Add(progressLabel);
        activityCard = Card(feedback, new Thickness(14, 11, 14, 11));
        actionArea.Children.Add(activityCard);
        Grid.SetColumnSpan(activityCard, 2);

        var resultInfo = new StackPanel { Spacing = 4 };
        resultInfo.Children.Add(completionTitle);
        resultInfo.Children.Add(completionMetrics);
        var result = new Grid { ColumnSpacing = 12 };
        result.ColumnDefinitions.Add(new() { Width = GridLength.Auto });
        result.ColumnDefinitions.Add(new() { Width = new GridLength(1, GridUnitType.Star) });
        result.Children.Add(completionIcon);
        result.Children.Add(resultInfo);
        Grid.SetColumn(resultInfo, 1);
        completionCard = Card(result, new Thickness(14, 11, 14, 11));
        completionCard.Margin = new Thickness(0, 0, 0, 14);
        Place(workspaceSurface, completionCard, 0);

        summary.VerticalAlignment = VerticalAlignment.Center;
        summary.Children.Add(workSummary);
        actionArea.Children.Add(summary);
        Grid.SetRow(summary, 1);
        var actions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8, HorizontalAlignment = HorizontalAlignment.Right };
        foreach (var button in new[] { retryAll, newWork, reviewFiles, setupSettings, scan, stopSetup })
            actions.Children.Add(button);
        actionArea.Children.Add(actions);
        Grid.SetRow(actions, 1);
        Grid.SetColumn(actions, 1);
        Place(page, actionArea, 3);
    }
}
