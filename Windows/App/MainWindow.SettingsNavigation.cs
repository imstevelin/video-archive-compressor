using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;

namespace VideoArchive.Desktop;

internal sealed partial class MainWindow
{
    private static readonly string[] RecipeNames = ["最高畫質", "平衡（建議）", "最小檔案", "自訂"];
    private static readonly string[] RecipeDescriptions =
    [
        "優先保留畫面細節。預設保留影片原始解析度，音訊母檔使用無損壓縮。",
        "適合一般結案封存。預設影片最高 1080p，音訊母檔轉為 Opus 96 kbps。",
        "優先節省空間。預設影片最高 1080p、壓縮較強，音訊母檔轉為 Opus 64 kbps。",
        "適合有固定交付規格的專案。以平衡方案為起點，可為每種來源格式指定輸出。"
    ];
    private static readonly string[] FormatKinds = ["影片", "音訊", "照片", "RAW", "附件與側錄"];

    private void BuildSettings(Settings? draft = null, bool showSaved = false)
    {
        var current = draft ?? SettingsEditorDraft(archive.Settings);
        var form = SettingsForm();
        form.Children.Add(Text("封存方案", 20, strong: true));
        form.Children.Add(Secondary("點選方案，再儲存以套用到工作區。用「編輯規則」指定各種來源檔案的輸出。", 14, wrap: true));

        var recipes = new StackPanel { Spacing = 4 };
        form.Children.Add(Card(recipes, new Thickness(8)));
        foreach (var option in Enum.GetValues<Recipe>())
        {
            var row = new Grid { ColumnSpacing = 10 };
            row.ColumnDefinitions.Add(new() { Width = new GridLength(1, GridUnitType.Star) });
            row.ColumnDefinitions.Add(new() { Width = GridLength.Auto });

            var selected = option == current.Recipe;
            var description = new StackPanel { Spacing = 4 };
            description.Children.Add(Text(RecipeNames[(int)option], 16, strong: true));
            if (option == archive.Settings.Recipe)
                description.Children.Add(Text("工作區使用中", 12, strong: true));
            else if (selected)
                description.Children.Add(Text("儲存後套用到工作區", 12, strong: true));
            description.Children.Add(Secondary(RecipeDescriptions[(int)option], 13, wrap: true));
            var count = current.FormatProfiles?.GetValueOrDefault(option)?.Count ?? 0;
            if (count > 0) description.Children.Add(Secondary($"已調整 {count} 種格式", 12));

            var selection = new Grid { ColumnSpacing = 11 };
            selection.ColumnDefinitions.Add(new() { Width = new GridLength(22) });
            selection.ColumnDefinitions.Add(new() { Width = new GridLength(1, GridUnitType.Star) });
            var marker = new FontIcon { Glyph = selected ? "\uE73E" : "\uECCA", FontSize = 16,
                VerticalAlignment = VerticalAlignment.Top };
            if (selected) marker.Style = (Style)Application.Current.Resources["ArchiveAccentIcon"];
            marker.Margin = new Thickness(0, 2, 0, 0);
            selection.Children.Add(marker);
            Grid.SetColumn(description, 1);
            selection.Children.Add(description);
            var use = new Button
            {
                Content = selection, HorizontalAlignment = HorizontalAlignment.Stretch,
                HorizontalContentAlignment = HorizontalAlignment.Stretch,
                Background = new Microsoft.UI.Xaml.Media.SolidColorBrush(Microsoft.UI.Colors.Transparent),
                BorderThickness = new Thickness(0), Padding = new Thickness(10, 8, 4, 8)
            };
            AutomationProperties.SetName(use, $"選用{RecipeNames[(int)option]}");
            use.Click += (_, _) =>
            {
                if (!selected) BuildSettings(current with { Recipe = option });
            };
            row.Children.Add(use);

            var rules = new HyperlinkButton { Content = "編輯規則  ›", VerticalAlignment = VerticalAlignment.Center };
            AutomationProperties.SetName(rules, $"編輯{RecipeNames[(int)option]}的格式規則");
            rules.Click += (_, _) => BuildFormatLibrary(current, option);
            Grid.SetColumn(rules, 1);
            row.Children.Add(rules);
            recipes.Children.Add(row);
        }

        var output = new HyperlinkButton { Content = "輸出位置、原檔與效能  ›" };
        output.Click += (_, _) => BuildOutputSettings(current);
        form.Children.Add(Card(output, new Thickness(10)));
        if (archive.Projects.Any(project => project.RunSettings is not null))
            form.Children.Add(Secondary("已開始封存的專案會沿用開始時的方案與規則。", 13, wrap: true));
        var (alert, save) = ShowSettingsForm(form);
        if (showSaved) ShowSavedSettings(alert);
        save.Click += (_, _) =>
        {
            if (PersistSettings(current, alert)) BuildSettings(current, showSaved: true);
        };
    }

    private void BuildFormatLibrary(Settings draft, Recipe recipe, FormatKind kind = FormatKind.Video, string query = "")
    {
        var form = SettingsForm();
        form.Children.Add(SettingsBack("封存設定", () => BuildSettings(draft)));
        form.Children.Add(Text(RecipeNames[(int)recipe], 20, strong: true));
        form.Children.Add(Secondary(recipe == draft.Recipe
            ? "點選一列即可調整該來源格式的封存結果。"
            : $"正在編輯此方案的規則。工作區使用「{RecipeNames[(int)archive.Settings.Recipe]}」。", 14, wrap: true));

        var tabs = new RadioButtons
        {
            Header = "來源類型", ItemsSource = FormatKinds, MaxColumns = 5, SelectedIndex = (int)kind
        };
        form.Children.Add(tabs);
        var search = new TextBox { PlaceholderText = "搜尋來源副檔名，例如 .MOV", Text = query };
        AutomationProperties.SetName(search, "搜尋來源副檔名");
        form.Children.Add(search);
        var rows = new StackPanel { Spacing = 6 };
        form.Children.Add(rows);
        var rules = draft.FormatProfiles?.GetValueOrDefault(recipe);
        void ShowFormats()
        {
            rows.Children.Clear();
            var term = search.Text.Trim().Trim('.');
            var matches = ArchiveFormats.Extensions(kind).Where(ext =>
                FormatTitle(ext).Contains(term, StringComparison.CurrentCultureIgnoreCase)).ToArray();
            if (matches.Length == 0)
                rows.Children.Add(Secondary("這個類型沒有符合的格式。", 14));
            else
            {
                var headings = FormatMapping("來源格式", Secondary("封存結果", 13), heading: true);
                headings.Margin = new Thickness(12, 0, 12, 4);
                rows.Children.Add(headings);
            }
            foreach (var ext in matches)
            {
                var result = PreviewRule(draft, recipe, kind, ext);
                var line = FormatMapping(SourceFormat(ext), Text(result.Headline, 14, wrap: true));
                line.ColumnDefinitions.Add(new() { Width = GridLength.Auto });
                var tail = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
                if (rules?.ContainsKey(ext) == true) tail.Children.Add(Secondary("已調整", 12));
                tail.Children.Add(new FontIcon { Glyph = "\uE76C", FontSize = 11 });
                Grid.SetColumn(tail, 3);
                line.Children.Add(tail);
                var open = new Button { Content = line, HorizontalAlignment = HorizontalAlignment.Stretch,
                    HorizontalContentAlignment = HorizontalAlignment.Stretch };
                AutomationProperties.SetName(open, $"{SourceFormat(ext)}，封存結果：{result.Headline}");
                open.Click += (_, _) => BuildFormatEditor(draft, recipe, kind, ext, search.Text);
                rows.Children.Add(open);
            }
        }
        tabs.SelectionChanged += (_, _) =>
        {
            if (tabs.SelectedIndex < 0 || tabs.SelectedIndex == (int)kind) return;
            kind = (FormatKind)tabs.SelectedIndex;
            if (search.Text.Length == 0) ShowFormats();
            else search.Text = "";
        };
        search.TextChanged += (_, _) => ShowFormats();
        ShowFormats();

        if (rules?.Count > 0)
        {
            var reset = new Button { Content = "恢復此方案的所有規則…" };
            reset.Click += async (_, _) =>
            {
                if (!await ConfirmSettingsReset($"恢復「{RecipeNames[(int)recipe]}」的所有規則？",
                    "儲存後，這個方案下已調整的格式會回到原始設定。")) return;
                var profiles = new Dictionary<Recipe, Dictionary<string, FormatRule>>(draft.FormatProfiles!);
                profiles.Remove(recipe);
                BuildFormatLibrary(draft with { FormatProfiles = profiles }, recipe, kind, search.Text);
            };
            form.Children.Add(reset);
        }
        var (alert, save) = ShowSettingsForm(form);
        save.Click += (_, _) => PersistSettings(draft, alert);
    }

    private void BuildOutputSettings(Settings draft)
    {
        var form = SettingsForm();
        var back = SettingsBack("封存設定");
        form.Children.Add(back);
        form.Children.Add(Text("輸出位置與原檔", 20, strong: true));
        form.Children.Add(Secondary("這些設定會套用到工作區的所有方案。", 14));

        string? destination = draft.Destination;
        var output = new StackPanel { Spacing = 10 };
        var destinationLabel = Secondary(destination ?? "原專案旁", 14, wrap: true);
        output.Children.Add(Text("封存結果放在哪裡", 16, strong: true));
        output.Children.Add(destinationLabel);
        var folderActions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        var choose = new Button { Content = "選擇集中輸出資料夾…" };
        choose.Click += async (_, _) => await Guard(async () =>
        {
            var picked = await NativeWindows.PickFolder(this, "指定輸出位置");
            if (picked is null) return;
            destination = picked;
            destinationLabel.Text = picked;
        });
        var alongside = new Button { Content = "放在原專案旁" };
        alongside.Click += (_, _) => { destination = null; destinationLabel.Text = "原專案旁"; };
        folderActions.Children.Add(choose);
        folderActions.Children.Add(alongside);
        output.Children.Add(folderActions);
        form.Children.Add(Card(output, new Thickness(14)));

        var originals = new StackPanel { Spacing = 6 };
        originals.Children.Add(Text("原始檔案", 16, strong: true));
        var delete = AddSwitch(originals, "驗證成功後刪除符合條件的原檔", draft.DeleteOriginals);
        originals.Children.Add(Secondary("建議保留原檔。啟用刪除後，開始封存前會再次確認。相機母檔與 RAW 仍保留。", 13, wrap: true));
        form.Children.Add(Card(originals, new Thickness(14)));

        var performance = new StackPanel { Spacing = 8 };
        var parallel = AddChoice(performance, "硬體編碼同時處理的檔案數", Math.Clamp(draft.HardwareConcurrency - 1, 0, 3),
            "1 個", "2 個", "3 個", "4 個");
        var priority = AddSwitch(performance, "降低編碼程序優先權", draft.LowPriority);
        var stage = AddSwitch(performance, "網路磁碟輸出先寫到本機，再回寫", draft.StageNetwork);
        form.Children.Add(SettingsExpander("硬體效能與網路磁碟", performance));

        Settings Capture() => draft with
        {
            Destination = destination, HardwareConcurrency = parallel.SelectedIndex + 1,
            LowPriority = priority.IsOn, StageNetwork = stage.IsOn, DeleteOriginals = delete.IsOn
        };
        var (alert, save) = ShowSettingsForm(form);
        back.Click += (_, _) => BuildSettings(Capture());
        save.Click += (_, _) => PersistSettings(Capture(), alert);
    }

    private static StackPanel SettingsForm() => new() { Spacing = 14, MaxWidth = 880, Margin = new Thickness(0, 0, 8, 12) };

    private static Button SettingsBack(string label, Action? goBack = null)
    {
        var content = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        content.Children.Add(new FontIcon { Glyph = "\uE72B", FontSize = 12 });
        content.Children.Add(Text(label, 14));
        var back = new Button { Content = content };
        AutomationProperties.SetName(back, $"返回{label}");
        if (goBack is not null) back.Click += (_, _) => goBack();
        return back;
    }

    private static Expander SettingsExpander(string title, Panel content) => new()
    {
        Header = title, Content = content, HorizontalAlignment = HorizontalAlignment.Stretch,
        HorizontalContentAlignment = HorizontalAlignment.Stretch
    };

    private (InfoBar Alert, Button Save) ShowSettingsForm(Panel form)
    {
        var panel = new Grid { RowSpacing = 10 };
        panel.RowDefinitions.Add(new() { Height = new GridLength(1, GridUnitType.Star) });
        panel.RowDefinitions.Add(new() { Height = GridLength.Auto });
        Place(panel, new ScrollViewer { Content = form, HorizontalContentAlignment = HorizontalAlignment.Stretch, VerticalScrollBarVisibility = ScrollBarVisibility.Auto }, 0);
        var footer = new StackPanel { Spacing = 8 };
        var alert = new InfoBar { IsClosable = true };
        footer.Children.Add(alert);
        var actions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8, HorizontalAlignment = HorizontalAlignment.Right };
        var reset = new Button { Content = "還原未儲存變更" };
        reset.Click += (_, _) => BuildSettings();
        actions.Children.Add(reset);
        var save = new Button { Content = "儲存設定", Style = (Style)Application.Current.Resources["AccentButtonStyle"] };
        actions.Children.Add(save);
        footer.Children.Add(actions);
        Place(panel, footer, 1);
        settingsSurface.Child = panel;
        return (alert, save);
    }

    private bool PersistSettings(Settings updated, InfoBar alert)
    {
        if (Busy) return false;
        var previous = archive.Settings;
        archive.Settings = updated;
        try { store.Save(archive); }
        catch (Exception error)
        {
            archive.Settings = previous;
            SettingsError(alert, error);
            return false;
        }
        ShowSavedSettings(alert);
        return true;
    }

    private static void ShowSavedSettings(InfoBar alert)
    {
        alert.Severity = InfoBarSeverity.Success;
        alert.Title = "設定已儲存";
        alert.Message = "";
        alert.IsOpen = true;
    }

    private static void SettingsError(InfoBar alert, Exception error)
    {
        alert.Severity = InfoBarSeverity.Error;
        alert.Title = "請檢查設定";
        alert.Message = error.Message;
        alert.IsOpen = true;
    }

    private async Task<bool> ConfirmSettingsReset(string title, string message)
    {
        var dialog = new ContentDialog
        {
            XamlRoot = settingsSurface.XamlRoot, Title = title, Content = message,
            PrimaryButtonText = "恢復預設", CloseButtonText = "取消", DefaultButton = ContentDialogButton.Close
        };
        return await dialog.ShowAsync() == ContentDialogResult.Primary;
    }

    private static Grid FormatMapping(string source, TextBlock output, bool heading = false)
    {
        var line = new Grid { ColumnSpacing = 10 };
        line.ColumnDefinitions.Add(new() { Width = new GridLength(94) });
        line.ColumnDefinitions.Add(new() { Width = new GridLength(18) });
        line.ColumnDefinitions.Add(new() { Width = new GridLength(1, GridUnitType.Star) });
        line.Children.Add(heading ? Secondary(source, 13) : Text(source, 14, strong: true));
        if (!heading)
        {
            var arrow = new FontIcon { Glyph = "\uE72A", FontSize = 12 };
            Grid.SetColumn(arrow, 1);
            line.Children.Add(arrow);
        }
        Grid.SetColumn(output, 2);
        line.Children.Add(output);
        return line;
    }

    private static string SourceFormat(string extension) => extension.Length == 0 ? "其他附件" : "." + extension.ToUpperInvariant();

    private static string FormatTitle(string extension) => extension.Length == 0 ? "其他附件" : extension.ToUpperInvariant();

    private static bool IsJpeg(string extension) => extension is "jpg" or "jpeg" or "jpe" or "jfif";
    private static bool IsCopyOnly(FormatKind kind, string extension) =>
        kind == FormatKind.Copy || (kind == FormatKind.Photo && !IsJpeg(extension) && extension is not ("png" or "webp"));

    private static (string Headline, string Detail) PreviewRule(Settings draft, Recipe recipe, FormatKind kind, string extension)
    {
        var role = kind switch
        {
            FormatKind.Video => Role.Video,
            FormatKind.Audio => ArchiveFormats.IsMasterAudioExtension(extension) ? Role.AudioMaster : Role.CompressedAudio,
            FormatKind.Photo or FormatKind.Raw => Role.Image,
            _ => Role.Attachment
        };
        var settings = draft with { Recipe = recipe };
        var job = new Job { Relative = $"preview.{extension}", Role = role };
        var plan = EncodingPlan.For(job, settings);
        if (!plan.Transcodes)
            return ("原樣複製", "封存資料夾會保留此檔案原本的格式和內容。");
        if (role == Role.Video)
        {
            var codec = plan.Codec switch { "hevc" => "HEVC", "h264" => "H.264", _ => "AV1" };
            var size = plan.LongEdge > 0 ? $"最高 {plan.LongEdge} × {plan.ShortEdge}" : "原始解析度";
            return ($"{plan.Extension.ToUpperInvariant()} · {codec} · {size}",
                "依來源比例縮放。相機母檔可能套用不同畫質設定，縮不小或無法驗證時會保留原檔。");
        }
        if (plan.RawImage)
            return ("DNG · 有損 JPEG XL", "保留原解析度與 RAW 後製能力。新檔至少要縮小 5%，原始 RAW 會保留。");
        if (plan.StillImage)
            return ($"{extension.ToUpperInvariant()} · 原格式壓縮", "動畫、多頁或無法安全壓縮的照片會原樣複製。");
        return ($"{plan.Extension.ToUpperInvariant()} · {plan.Name}", "縮不小或未通過驗證的音訊會保留原檔。");
    }
}
