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
        navigation.MenuItems.Add(historyPage);
        navigation.FooterMenuItems.Add(settingsPage);
        navigation.FooterMenuItems.Add(aboutPage);
        AutomationProperties.SetAutomationId(aboutPage, "AboutNav");
        BuildAbout();
        BuildRemote();
        Place(root, navigation, 1);

        page.Margin = new Thickness(24, 22, 24, 16);
        page.RowDefinitions.Add(new() { Height = GridLength.Auto });
        page.RowDefinitions.Add(new() { Height = GridLength.Auto });
        page.RowDefinitions.Add(new() { Height = new GridLength(1, GridUnitType.Star) });
        page.RowDefinitions.Add(new() { Height = GridLength.Auto });
        var header = new StackPanel { Spacing = 5 };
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
            search.Width = e.NewSize.Width < 630 ? 164 : 226;
            // Keep tools beside the title when there is room, and below it in narrow windows.
            var compact = e.NewSize.Width < 800;
            pageHeader.RowSpacing = compact ? 12 : 0;
            Grid.SetRow(fileTools, compact ? 1 : 0);
            Grid.SetColumn(fileTools, compact ? 0 : 1);
            Grid.SetColumnSpan(fileTools, compact ? 2 : 1);
            fileTools.Width = Math.Min(480, e.NewSize.Width);
            page.Margin = new Thickness(root.ActualWidth < 850 ? 14 : 24, 22, root.ActualWidth < 850 ? 14 : 24, 16);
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
        Place(fileTools, commands, 1);

        Place(filePage, overview, 0);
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
                  <TextBlock Text="{Binding Path}" FontSize="12" Foreground="{ThemeResource TextFillColorSecondaryBrush}"
                             TextTrimming="CharacterEllipsis"/>
                </StackPanel>
              </Grid>
            </DataTemplate>
            """);
        RebuildColumns();
        Place(filePage, Card(tableArea), 1);
        detail.MaxLines = 4;
        Place(filePage, Card(detail, new Thickness(14, 10, 14, 10)), 2);
        Place(workspaceSurface, filePage, 1);
    }

    private void BuildSetup()
    {
        setup.HorizontalAlignment = HorizontalAlignment.Stretch;
        setup.Margin = new Thickness(0, 4, 0, 12);
        var picker = new StackPanel { Spacing = 12 };
        dropIcon = new FontIcon { Glyph = "\uE8F4", FontSize = 34, HorizontalAlignment = HorizontalAlignment.Center };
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

        var pending = new StackPanel { Spacing = 8 };
        pending.Children.Add(Text("已選擇的來源資料夾", 16, strong: true));
        pending.Children.Add(sourcesEmpty);
        drafts.ItemTemplate = (DataTemplate)XamlReader.Load("""
            <DataTemplate xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation">
              <Grid ColumnSpacing="10" Padding="0,3">
                <Grid.ColumnDefinitions>
                  <ColumnDefinition Width="26"/><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/>
                </Grid.ColumnDefinitions>
                <FontIcon Glyph="&#xE8B7;" FontSize="17" VerticalAlignment="Center"/>
                <StackPanel Grid.Column="1" Spacing="1">
                  <TextBlock Text="{Binding Name}" FontWeight="SemiBold" TextTrimming="CharacterEllipsis"/>
                  <TextBlock Text="{Binding Path}" FontSize="12" Foreground="{ThemeResource TextFillColorSecondaryBrush}"
                    TextTrimming="CharacterEllipsis" ToolTipService.ToolTip="{Binding Path}"/>
                </StackPanel>
                <TextBlock Grid.Column="2" Text="{Binding State}" FontSize="12" VerticalAlignment="Center"
                           Foreground="{ThemeResource TextFillColorSecondaryBrush}"/>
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
        setup.Children.Add(Card(pending, new Thickness(16, 13, 16, 13)));

        var review = new Grid { ColumnSpacing = 12 };
        review.ColumnDefinitions.Add(new() { Width = new GridLength(1, GridUnitType.Star) });
        review.ColumnDefinitions.Add(new() { Width = GridLength.Auto });
        var preview = new StackPanel { Spacing = 5 };
        preview.Children.Add(Text("掃描前摘要", 16, strong: true));
        preview.Children.Add(presetPreview);
        preview.Children.Add(destinationPreview);
        review.Children.Add(preview);
        var settings = new Button { VerticalAlignment = VerticalAlignment.Center };
        Configure(settings, "檢查設定", "\uE713", () =>
        {
            navigation.SelectedItem = settingsPage;
            return Task.CompletedTask;
        });
        review.Children.Add(settings);
        Grid.SetColumn(settings, 1);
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
        foreach (var button in new[] { retryAll, newWork, reviewFiles, stop, pause, scan, run })
            actions.Children.Add(button);
        actionArea.Children.Add(actions);
        Grid.SetRow(actions, 1);
        Grid.SetColumn(actions, 1);
        Place(page, actionArea, 3);
    }
}
