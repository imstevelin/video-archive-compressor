using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;

namespace VideoArchive.Desktop;

internal sealed partial class MainWindow
{
    private readonly StackPanel historySummary = new() { Spacing = 4, Margin = new Thickness(0, 0, 0, 10) };
    private readonly StackPanel historyActions = new()
    {
        Orientation = Orientation.Horizontal, Spacing = 8, HorizontalAlignment = HorizontalAlignment.Right
    };
    private readonly ListView historyProjects = new() { MaxHeight = 190, SelectionMode = ListViewSelectionMode.Single };
    private readonly Button clearHistory = new();
    private bool renderingHistory;
    private bool newestFirst = true;
    private Guid? selectedHistoryId;

    private static Grid HistoryColumns(params string[] values)
    {
        var grid = new Grid { ColumnSpacing = 8 };
        double[] weights = [2.4, 1.6, 0.65, 1, 1];
        for (var i = 0; i < values.Length; i++)
        {
            grid.ColumnDefinitions.Add(new() { Width = new GridLength(weights[i], GridUnitType.Star) });
            var cell = RemoteCell(values[i]);
            if (i >= 2) cell.TextAlignment = TextAlignment.Right;
            Grid.SetColumn(cell, i);
            grid.Children.Add(cell);
        }
        return grid;
    }

    private StackPanel BuildHistory()
    {
        var order = new Button { Content = "最新完成 ↓" };
        order.Click += (_, _) =>
        {
            newestFirst = !newestFirst;
            order.Content = newestFirst ? "最新完成 ↓" : "最早完成 ↑";
            Refresh();
        };
        Configure(clearHistory, "清除紀錄…", "\uE74D", async () =>
        {
            if (Busy || await Choose("清除所有轉碼紀錄？", "包含搜尋範圍外的紀錄。來源、封存輸出與工作區不受影響。",
                    "清除所有紀錄") != ContentDialogResult.Primary || Busy) return;
            workspace.ClearHistory();
            selectedHistoryId = null;
            Refresh();
        });
        historyActions.Children.Add(order);
        historyActions.Children.Add(clearHistory);
        historySummary.Children.Add(Surface(HistoryColumns("專案", "完成時間", "檔案", "原始容量", "封存容量"),
            new Thickness(16, 6, 16, 6)));
        historySummary.Children.Add(historyProjects);
        var menu = new MenuFlyout();
        var output = new MenuFlyoutItem { Text = "開啟輸出" };
        output.Click += async (_, _) => await Guard(() =>
        {
            if (selected?.Output is { } path) NativeWindows.Reveal(path);
            return Task.CompletedTask;
        });
        var reconnect = new MenuFlyoutItem { Text = "重新連接來源…" };
        reconnect.Click += async (_, _) => await Guard(Relink);
        var restore = new MenuFlyoutItem { Text = "重新連接輸出…" };
        restore.Click += async (_, _) => await Guard(RelinkOutput);
        menu.Items.Add(output);
        menu.Items.Add(reconnect);
        menu.Items.Add(restore);
        menu.Opening += (_, _) =>
        {
            output.IsEnabled = showOutput.IsEnabled;
            reconnect.IsEnabled = relink.IsEnabled;
            restore.IsEnabled = relinkOutput.IsEnabled;
        };
        historyProjects.ContextFlyout = menu;
        historyProjects.SelectionChanged += (_, _) =>
        {
            if (renderingHistory || historyProjects.SelectedItem is not ListViewItem { Tag: Guid id }) return;
            selectedHistoryId = id;
            RefreshRows(rebuildHistory: false);
        };
        historyProjects.RightTapped += (_, e) =>
        {
            for (var element = e.OriginalSource as DependencyObject; element is not null && element != historyProjects;
                 element = Microsoft.UI.Xaml.Media.VisualTreeHelper.GetParent(element))
            {
                if (element is not ListViewItem item) continue;
                historyProjects.SelectedItem = item;
                break;
            }
        };
        return historySummary;
    }

    private IEnumerable<Project> HistorySelection(bool rebuild)
    {
        if (!rebuild && historyProjects.SelectedItem is ListViewItem { Tag: Guid id })
            return workspace.HistoryProjects.Where(p => p.Id == id);
        var projects = workspace.HistoryProjects.Where(p => Match(p.Name) || Match(p.Source) ||
            (p.Output is not null && Match(p.Output)) || p.Jobs.Any(j => Match(j.Relative)));
        var ordered = (newestFirst ? projects.OrderByDescending(p => p.Updated) :
            projects.OrderBy(p => p.Updated)).ToArray();
        var current = ordered.FirstOrDefault(p => p.Id == selectedHistoryId) ?? ordered.FirstOrDefault();
        renderingHistory = true;
        try
        {
            historyProjects.Items.Clear();
            foreach (var project in ordered)
            {
                var bytes = project.Jobs.Sum(j => j.Receipt?.Bytes ?? 0);
                var item = new ListViewItem
                {
                    Tag = project.Id, HorizontalContentAlignment = HorizontalAlignment.Stretch,
                    Content = HistoryColumns(project.Name, project.Updated?.ToLocalTime().ToString("g") ?? "—",
                        project.Jobs.Count.ToString("N0"), FormatSize(project.Jobs.Sum(j => j.Bytes)), FormatSize(bytes))
                };
                AutomationProperties.SetName(item, $"歷史專案 {project.Name}");
                historyProjects.Items.Add(item);
                if (project == current) historyProjects.SelectedItem = item;
            }
        }
        finally { renderingHistory = false; }
        return current is null ? Array.Empty<Project>() : new[] { current };
    }
}
