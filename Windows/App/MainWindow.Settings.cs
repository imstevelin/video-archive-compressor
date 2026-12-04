using System.Globalization;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace VideoArchive.Desktop;

internal sealed partial class MainWindow
{
    private static readonly string[] RecipeNames = ["最高畫質", "平衡（建議）", "最小檔案", "自訂"];

    private void BuildSettings(Settings? draft = null, Recipe? editing = null, FormatKind kind = FormatKind.Video,
        string? extension = null)
    {
        var current = draft ?? SettingsEditorDraft(archive.Settings);
        var editRecipe = editing ?? current.Recipe;
        var formats = ArchiveFormats.Extensions(kind);
        extension ??= kind == FormatKind.Video ? "mp4" : formats[0];
        var rule = current.FormatProfiles?.GetValueOrDefault(editRecipe)?.GetValueOrDefault(extension) ?? new();
        var video = rule.Video ?? new Settings();
        var form = new StackPanel { Spacing = 12, Margin = new Thickness(0, 0, 2, 12) };
        var recipeSection = new StackPanel { Spacing = 10 };
        var recipe = AddChoice(recipeSection, "工作區使用的方案", (int)current.Recipe, RecipeNames);
        var edit = AddChoice(recipeSection, "編輯方案", (int)editRecipe, RecipeNames);
        var resetRecipe = new Button { Content = $"將{RecipeNames[(int)editRecipe]}恢復為預設" };
        recipeSection.Children.Add(resetRecipe);
        if (editRecipe == Recipe.Custom)
            recipeSection.Children.Add(Secondary("自訂方案以平衡設定為起點。每種副檔名可獨立調整。", 13, wrap: true));
        form.Children.Add(Card(recipeSection, new Thickness(16)));

        var formatSection = new StackPanel { Spacing = 10 };
        var group = AddChoice(formatSection, "類型", (int)kind, "影片", "音訊", "照片", "RAW", "附件與側錄");
        var format = AddChoice(formatSection, "副檔名", Array.IndexOf(formats, extension),
            formats.Select(ext => ext.Length == 0 ? "其他附件" : ext.ToUpperInvariant()).ToArray());
        var jpeg = extension is "jpg" or "jpeg" or "jpe" or "jfif";
        var copyOnly = kind == FormatKind.Copy || (kind == FormatKind.Photo && !jpeg && extension is not ("png" or "webp"));
        ComboBox? action = null;
        Button? resetFormat = null;
        if (copyOnly)
            formatSection.Children.Add(Secondary("處理方式：保留原檔", 13));
        else
        {
            action = AddChoice(formatSection, "處理方式", (int)rule.Action, "依方案預設", "保留原檔", "使用下列轉存設定");
            resetFormat = new Button { Content = "恢復此格式預設" };
            formatSection.Children.Add(resetFormat);
        }
        form.Children.Add(Card(formatSection, new Thickness(16)));

        var media = new StackPanel { Spacing = 10 };
        ComboBox? standalone = null;
        ComboBox? audioMetadata = null;
        TextBox? opus = null;
        TextBox? imageQuality = null;
        TextBox? imageEffort = null;
        TextBox? rawDistance = null;
        TextBox? rawEffort = null;
        if (kind == FormatKind.Audio)
        {
            standalone = AddChoice(media, "獨立音訊輸出", rule.Audio is { } codec ? (int)codec + 1 : 0,
                "依方案預設", "WavPack 無損", "Opus");
            opus = AddNumber(media, "Opus 位元率（kbps，空白使用預設）", rule.OpusBitrate);
            audioMetadata = AddChoice(media, "保留中繼資料", rule.AudioMetadata is { } keep ? (keep ? 1 : 2) : 0,
                "依方案預設", "開啟", "關閉");
            media.Children.Add(Secondary("已壓縮音訊預設保留原檔。若要重新編碼，請選「使用下列轉存設定」。", 13, wrap: true));
        }
        else if (kind == FormatKind.Photo && !copyOnly)
        {
            if (jpeg) imageQuality = AddNumber(media, "JPEG 品質指數（2–31，越小畫質越高）", rule.ImageQuality);
            else imageEffort = AddNumber(media, extension == "png" ? "PNG 無損壓縮等級（0–9）" : "WebP 無損壓縮等級（0–6）", rule.ImageEffort);
        }
        else if (kind == FormatKind.Raw)
        {
            rawDistance = new TextBox { Header = "JPEG XL Distance（0.1–25，越小畫質越高）",
                Text = rule.RawDistance?.ToString(CultureInfo.CurrentCulture) ?? "" };
            media.Children.Add(rawDistance);
            AddReset(media, rawDistance, (string)rawDistance.Header, () => rawDistance.Text = "");
            rawEffort = AddNumber(media, "JPEG XL Effort（1–9）", rule.RawEffort);
            media.Children.Add(Secondary("至少縮小 5% 才採用 DNG。原始 RAW 會保留。", 13, wrap: true));
        }
        if (media.Children.Count > 0) form.Children.Add(Card(media, new Thickness(16)));

        string? destination = current.Destination;
        var outputSection = new StackPanel { Spacing = 10 };
        var destinationLabel = Secondary(destination ?? "原專案旁", 13, wrap: true);
        outputSection.Children.Add(Text("輸出位置", 16, strong: true));
        outputSection.Children.Add(destinationLabel);
        var destinationButtons = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        var choose = new Button { Content = "選擇集中輸出位置" };
        choose.Click += async (_, _) => await Guard(async () =>
        {
            var picked = await NativeWindows.PickFolder(this, "指定輸出位置");
            if (picked is null) return;
            destination = picked;
            destinationLabel.Text = picked;
        });
        var alongside = new Button { Content = "原專案旁" };
        alongside.Click += (_, _) => { destination = null; destinationLabel.Text = "原專案旁"; };
        destinationButtons.Children.Add(choose);
        destinationButtons.Children.Add(alongside);
        outputSection.Children.Add(destinationButtons);
        form.Children.Add(Card(outputSection, new Thickness(16)));

        var advanced = new StackPanel { Spacing = 11, Padding = new Thickness(0, 10, 0, 0) };
        var encoder = AddChoice(advanced, "影片編碼器", (int)video.Encoder, "HEVC · x265（CPU）", "H.264 · x264（CPU）",
            "AV1 · SVT-AV1（CPU）", "HEVC · NVIDIA NVENC", "HEVC · Intel Quick Sync", "HEVC · AMD AMF");
        var containers = new[] { "mp4", "mov", "mkv" };
        var container = AddChoice(advanced, "封裝格式", Array.IndexOf(containers, video.Container), "MP4", "MOV", "MKV");
        var speeds = new string?[] { null, "slow", "medium", "fast", "veryfast" };
        var preset = AddChoice(advanced, "軟體編碼速度", Array.IndexOf(speeds, video.Preset),
            "智慧方案預設", "慢速", "平衡", "快速", "極快");
        var quality = AddNumber(advanced, "CRF／硬體品質（空白使用智慧方案）", video.Crf);
        var size = new[] { (0, 0), (1920, 1080), (3840, 2160), (1280, 720) };
        var sizeIndex = video.LongEdge.HasValue ? Array.IndexOf(size, (video.LongEdge.Value, video.ShortEdge ?? 0)) : -1;
        var resolution = AddChoice(advanced, "輸出解析度上限", video.LongEdge.HasValue ? (sizeIndex >= 0 ? sizeIndex + 1 : 5) : 0,
            "智慧方案預設", "原始解析度", "1920 × 1080", "3840 × 2160", "1280 × 720", "自訂長邊／短邊");
        var maxLong = AddNumber(advanced, "自訂長邊", video.LongEdge is > 0 ? video.LongEdge : 1920, 1920);
        var maxShort = AddNumber(advanced, "自訂短邊", video.ShortEdge is > 0 ? video.ShortEdge : 1080, 1080);
        var average = AddNumber(advanced, "平均影片位元率 kbps（空白使用品質模式）", video.AverageBitrate);
        var peak = AddNumber(advanced, "最高影片位元率 kbps（選填）", video.PeakBitrate);
        var rates = new[] { "", "24000/1001", "24", "25", "30000/1001", "30", "50", "60000/1001", "60" };
        var rate = AddChoice(advanced, "影格率", Array.IndexOf(rates, video.FrameRate),
            "來源時間戳／VFR", "23.976 fps", "24 fps", "25 fps", "29.97 fps", "30 fps", "50 fps", "59.94 fps", "60 fps");
        var pixels = new[] { "", "yuv420p", "yuv420p10le", "yuv422p10le" };
        var pixel = AddChoice(advanced, "像素格式", Array.IndexOf(pixels, video.PixelFormat),
            "自動保留位深", "4:2:0 · 8-bit", "4:2:0 · 10-bit", "4:2:2 · 10-bit");
        var audioValues = new[] { "aac", "libopus", "copy" };
        var audio = AddChoice(advanced, "內嵌音訊", Array.IndexOf(audioValues, video.AudioCodec), "AAC", "Opus", "原樣複製");
        var audioBitrate = AddNumber(advanced, "內嵌音訊位元率 kbps（空白使用智慧方案）", video.AudioBitrate);
        var global = new StackPanel { Spacing = 8 };
        var parallel = AddChoice(global, "硬體平行處理檔案數", Math.Clamp(current.HardwareConcurrency - 1, 0, 3),
            "1 個", "2 個", "3 個", "4 個");
        var deinterlace = AddSwitch(advanced, "強制去交錯（bwdif）", video.Deinterlace);
        var protection = new StackPanel { Spacing = 2, Padding = new Thickness(0, 6, 0, 0) };
        var metadata = AddSwitch(protection, "保留中繼資料", video.Metadata, defaultValue: true);
        var chapters = AddSwitch(protection, "保留章節", video.Chapters, defaultValue: true);
        var subtitles = AddSwitch(protection, "保留 MKV 字幕", video.Subtitles, defaultValue: true);
        var fast = AddSwitch(protection, "最佳化網路播放（MP4／MOV）", video.FastStart);
        var priority = AddSwitch(global, "降低編碼程序優先權", current.LowPriority);
        var stage = AddSwitch(global, "NAS 本機暫存後回寫", current.StageNetwork);
        var delete = AddSwitch(global, "驗證後刪除合格原檔", current.DeleteOriginals);

        var effects = new StackPanel { Spacing = 11, Padding = new Thickness(0, 10, 0, 0) };
        var enableEffects = AddSwitch(effects, "套用畫面調整", video.Effects.Enabled);
        var exposure = AddSlider(effects, "曝光", -5, 5, video.Effects.Exposure);
        var contrast = AddSlider(effects, "對比", 0, 3, video.Effects.Contrast, 1);
        var saturation = AddSlider(effects, "飽和度", 0, 3, video.Effects.Saturation, 1);
        var blur = AddSlider(effects, "模糊", 0, 10, video.Effects.Blur);
        var sharpen = AddSlider(effects, "銳化", 0, 3, video.Effects.Sharpen);
        void ToggleEffects()
        {
            foreach (var slider in new[] { exposure, contrast, saturation, blur, sharpen })
                slider.IsEnabled = enableEffects.IsOn;
        }
        enableEffects.Toggled += (_, _) => ToggleEffects();
        ToggleEffects();
        var videoSections = new StackPanel { Spacing = 10 };
        if (kind == FormatKind.Video)
        {
            videoSections.Children.Add(Card(advanced, new Thickness(16)));
            videoSections.Children.Add(Card(protection, new Thickness(16)));
            videoSections.Children.Add(new Expander
            {
                Header = "畫面調整", Content = effects, HorizontalAlignment = HorizontalAlignment.Stretch,
                HorizontalContentAlignment = HorizontalAlignment.Stretch
            });
            form.Children.Add(videoSections);
        }
        form.Children.Add(new Expander
        {
            Header = "系統資源與檔案安全", Content = global, HorizontalAlignment = HorizontalAlignment.Stretch,
            HorizontalContentAlignment = HorizontalAlignment.Stretch
        });

        if (archive.Projects.Any(project => project.RunSettings is not null))
            form.Children.Add(Text("已有封存進度的專案會沿用該次批次設定。", 12, wrap: true));

        void UpdateFields()
        {
            var hardware = EncodingPlan.IsHardware((Encoder)encoder.SelectedIndex);
            preset.IsEnabled = !hardware;
            SetControlVisibility(maxLong, resolution.SelectedIndex == 5);
            SetControlVisibility(maxShort, resolution.SelectedIndex == 5);
            audioBitrate.IsEnabled = audio.SelectedIndex != 2;
            subtitles.IsEnabled = container.SelectedIndex == 2;
            fast.IsEnabled = container.SelectedIndex != 2;
            var showParameters = action?.SelectedIndex != (int)FormatAction.Copy;
            videoSections.Visibility = Show(showParameters);
            media.Visibility = Show(showParameters);
            if (standalone is not null && opus is not null)
                opus.IsEnabled = standalone.SelectedIndex != (int)StandaloneCodec.WavPack + 1;
        }
        foreach (var choice in new[] { encoder, resolution, container, audio }) choice.SelectionChanged += (_, _) => UpdateFields();
        if (action is not null) action.SelectionChanged += (_, _) => UpdateFields();
        if (standalone is not null) standalone.SelectionChanged += (_, _) => UpdateFields();
        UpdateFields();

        var panel = new Grid { RowSpacing = 10 };
        panel.RowDefinitions.Add(new() { Height = new GridLength(1, GridUnitType.Star) });
        panel.RowDefinitions.Add(new() { Height = GridLength.Auto });
        var scroll = new ScrollViewer { Content = form, VerticalScrollBarVisibility = ScrollBarVisibility.Auto };
        Place(panel, scroll, 0);
        var footer = new StackPanel { Spacing = 8 };
        var alert = new InfoBar { IsClosable = true };
        footer.Children.Add(alert);
        var actions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8, HorizontalAlignment = HorizontalAlignment.Right };
        var reset = new Button { Content = "還原未儲存變更" };
        reset.Click += (_, _) => BuildSettings();
        actions.Children.Add(reset);
        var save = new Button
        {
            Content = "儲存設定", Style = (Style)Application.Current.Resources["AccentButtonStyle"]
        };
        actions.Children.Add(save);
        footer.Children.Add(actions);
        Place(panel, footer, 1);
        settingsSurface.Child = panel;
        Settings ReadVideo()
        {
            var selectedEncoder = (Encoder)encoder.SelectedIndex;
            var limits = resolution.SelectedIndex switch
            {
                0 => ((int?)null, (int?)null),
                5 => (ReadNumber(maxLong, 16, 16384), ReadNumber(maxShort, 16, 16384)),
                _ => ((int?)size[resolution.SelectedIndex - 1].Item1, (int?)size[resolution.SelectedIndex - 1].Item2)
            };
            if (resolution.SelectedIndex == 5 && (limits.Item1 is null || limits.Item2 is null ||
                limits.Item1 < limits.Item2 || limits.Item1 % 2 != 0 || limits.Item2 % 2 != 0))
                throw new IOException("自訂解析度需輸入偶數，且長邊須大於或等於短邊。");
            if (pixel.SelectedIndex == 3 && selectedEncoder is not (Encoder.X265 or Encoder.X264))
                throw new IOException("4:2:2 10-bit 請搭配 x265 或 x264。");
            if (selectedEncoder == Encoder.Av1 && container.SelectedIndex == 1)
                throw new IOException("AV1 請搭配 MP4 或 MKV。");
            if (audio.SelectedIndex == 1 && container.SelectedIndex != 2)
                throw new IOException("Opus 內嵌音訊請搭配 MKV。");
            var target = ReadNumber(average, 100, 500_000);
            var maximum = ReadNumber(peak, 100, 500_000);
            if (maximum is not null && (target is null || maximum < target))
                throw new IOException("最高位元率需搭配平均位元率，且須大於或等於平均值。");

            return new Settings
            {
                Encoder = selectedEncoder, Container = containers[container.SelectedIndex], Preset = speeds[preset.SelectedIndex],
                Crf = ReadNumber(quality, 0, selectedEncoder == Encoder.Av1 ? 63 : 51), LongEdge = limits.Item1, ShortEdge = limits.Item2,
                AverageBitrate = target, PeakBitrate = maximum, FrameRate = rates[rate.SelectedIndex], PixelFormat = pixels[pixel.SelectedIndex],
                AudioCodec = audioValues[audio.SelectedIndex], AudioBitrate = ReadNumber(audioBitrate, 32, 512),
                Deinterlace = deinterlace.IsOn, Metadata = metadata.IsOn, Chapters = chapters.IsOn, Subtitles = subtitles.IsOn,
                FastStart = fast.IsOn, Effects = new FrameEffects
                {
                    Enabled = enableEffects.IsOn, Exposure = exposure.Value, Contrast = contrast.Value,
                    Saturation = saturation.Value, Blur = blur.Value, Sharpen = sharpen.Value
                }
            };
        }

        Settings Capture(bool clearFormat = false, bool clearRecipe = false)
        {
            var profiles = current.FormatProfiles is { } existing ? new Dictionary<Recipe, Dictionary<string, FormatRule>>(existing) : [];
            var rules = profiles.TryGetValue(editRecipe, out var old) ? new Dictionary<string, FormatRule>(old) : [];
            if (clearRecipe) profiles.Remove(editRecipe);
            else
            {
                if (clearFormat) rules.Remove(extension);
                else if (action is not null)
                {
                    var selectedAction = (FormatAction)action.SelectedIndex;
                    var updated = rule with { Action = selectedAction };
                    if (selectedAction != FormatAction.Copy)
                    {
                        switch (kind)
                        {
                            case FormatKind.Video:
                                var selectedVideo = ReadVideo();
                                updated = updated with { Video = selectedVideo == new Settings() ? null : selectedVideo };
                                break;
                            case FormatKind.Audio:
                                updated = updated with
                                {
                                    Audio = standalone!.SelectedIndex == 0 ? null : (StandaloneCodec)(standalone.SelectedIndex - 1),
                                    OpusBitrate = ReadNumber(opus!, 16, 256),
                                    AudioMetadata = audioMetadata!.SelectedIndex == 0 ? null : audioMetadata.SelectedIndex == 1
                                };
                                break;
                            case FormatKind.Photo:
                                updated = updated with
                                {
                                    ImageQuality = imageQuality is null ? null : ReadNumber(imageQuality, 2, 31),
                                    ImageEffort = imageEffort is null ? null : ReadNumber(imageEffort, 0, extension == "png" ? 9 : 6)
                                };
                                break;
                            case FormatKind.Raw:
                                updated = updated with
                                {
                                    RawDistance = ReadDecimal(rawDistance!, 0.1, 25),
                                    RawEffort = ReadNumber(rawEffort!, 1, 9)
                                };
                                break;
                        }
                    }
                    if (updated == new FormatRule()) rules.Remove(extension);
                    else rules[extension] = updated;
                }
                if (rules.Count == 0) profiles.Remove(editRecipe);
                else profiles[editRecipe] = rules;
            }

            return current with
            {
                Recipe = (Recipe)recipe.SelectedIndex, Destination = destination, FormatProfiles = profiles,
                HardwareConcurrency = parallel.SelectedIndex + 1, LowPriority = priority.IsOn,
                StageNetwork = stage.IsOn, DeleteOriginals = delete.IsOn
            };
        }

        void ShowSettingsError(Exception error)
        {
            alert.Severity = InfoBarSeverity.Error;
            alert.Title = "請檢查設定";
            alert.Message = error.Message;
            alert.IsOpen = true;
        }

        var restoringSelection = false;
        void SwitchEditor(ComboBox selector, int previous, Recipe nextRecipe, FormatKind nextKind, string? nextFormat)
        {
            if (restoringSelection || selector.SelectedIndex < 0) return;
            try { BuildSettings(Capture(), nextRecipe, nextKind, nextFormat); }
            catch (IOException error)
            {
                restoringSelection = true;
                selector.SelectedIndex = previous;
                restoringSelection = false;
                ShowSettingsError(error);
            }
        }
        edit.SelectionChanged += (_, _) => SwitchEditor(edit, (int)editRecipe, (Recipe)edit.SelectedIndex, kind, extension);
        group.SelectionChanged += (_, _) => SwitchEditor(group, (int)kind, editRecipe, (FormatKind)group.SelectedIndex, null);
        format.SelectionChanged += (_, _) =>
        {
            if (format.SelectedIndex >= 0)
                SwitchEditor(format, Array.IndexOf(formats, extension), editRecipe, kind, formats[format.SelectedIndex]);
        };
        if (resetFormat is not null)
            resetFormat.Click += (_, _) => BuildSettings(Capture(clearFormat: true), editRecipe, kind, extension);
        resetRecipe.Click += (_, _) => BuildSettings(Capture(clearRecipe: true), editRecipe, kind, extension);

        save.Click += (_, _) =>
        {
            if (Busy) return;
            try
            {
                var updated = Capture();
                var saved = archive.Settings;
                archive.Settings = updated;
                try { store.Save(archive); }
                catch { archive.Settings = saved; throw; }
                current = updated;
                alert.Severity = InfoBarSeverity.Success;
                alert.Title = "設定已儲存";
                alert.Message = "";
                alert.IsOpen = true;
            }
            catch (Exception error) { ShowSettingsError(error); }
        };
    }

    private static Settings SettingsEditorDraft(Settings settings)
    {
        if (settings.FormatProfiles is not null) return settings;
        var video = settings with
        {
            Recipe = Recipe.Balanced, Destination = null, HardwareConcurrency = 1,
            LowPriority = false, StageNetwork = false, DeleteOriginals = false
        };
        var profiles = new Dictionary<Recipe, Dictionary<string, FormatRule>>();
        var rules = new Dictionary<string, FormatRule>();
        if (video != new Settings())
            foreach (var ext in ArchiveFormats.Extensions(FormatKind.Video))
                rules[ext] = new FormatRule { Video = video };
        if (!settings.Metadata)
            foreach (var ext in ArchiveFormats.Extensions(FormatKind.Audio))
                rules[ext] = new FormatRule { AudioMetadata = false };
        if (rules.Count > 0) profiles[settings.Recipe] = rules;
        return new Settings
        {
            Recipe = settings.Recipe, Destination = settings.Destination, FormatProfiles = profiles,
            HardwareConcurrency = settings.HardwareConcurrency, LowPriority = settings.LowPriority,
            StageNetwork = settings.StageNetwork, DeleteOriginals = settings.DeleteOriginals
        };
    }

    private static void SetControlVisibility(FrameworkElement control, bool visible)
    {
        if (control.Parent is Grid row) row.Visibility = Show(visible);
    }

    private static void AddReset(Panel panel, FrameworkElement control, string label, Action reset)
    {
        panel.Children.Remove(control);
        var row = new Grid { ColumnSpacing = 8 };
        row.ColumnDefinitions.Add(new() { Width = new GridLength(1, GridUnitType.Star) });
        row.ColumnDefinitions.Add(new() { Width = GridLength.Auto });
        row.Children.Add(control);
        var button = new Button
        {
            Content = new SymbolIcon(Symbol.Refresh), VerticalAlignment = VerticalAlignment.Bottom
        };
        var caption = $"恢復「{label}」預設";
        ToolTipService.SetToolTip(button, caption);
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(button, caption);
        button.Click += (_, _) => reset();
        Grid.SetColumn(button, 1);
        row.Children.Add(button);
        panel.Children.Add(row);
    }

    private static ComboBox AddChoice(Panel panel, string label, int selected, params string[] choices)
    {
        var combo = new ComboBox
        {
            Header = label, ItemsSource = choices, SelectedIndex = Math.Max(0, selected),
            HorizontalAlignment = HorizontalAlignment.Stretch
        };
        panel.Children.Add(combo);
        if (label is not ("工作區使用的方案" or "編輯方案" or "類型" or "副檔名"))
            AddReset(panel, combo, label, () => combo.SelectedIndex = 0);
        return combo;
    }

    private static TextBox AddNumber(Panel panel, string label, int? value, int? defaultValue = null)
    {
        var field = new TextBox
        {
            Header = label, Text = value?.ToString(CultureInfo.InvariantCulture) ?? "",
            InputScope = new Microsoft.UI.Xaml.Input.InputScope
            {
                Names = { new Microsoft.UI.Xaml.Input.InputScopeName(Microsoft.UI.Xaml.Input.InputScopeNameValue.Number) }
            }
        };
        panel.Children.Add(field);
        AddReset(panel, field, label, () => field.Text = defaultValue?.ToString(CultureInfo.InvariantCulture) ?? "");
        return field;
    }

    private static ToggleSwitch AddSwitch(Panel panel, string label, bool enabled, bool defaultValue = false)
    {
        var toggle = new ToggleSwitch { Header = label, IsOn = enabled };
        panel.Children.Add(toggle);
        AddReset(panel, toggle, label, () => toggle.IsOn = defaultValue);
        return toggle;
    }

    private static Slider AddSlider(Panel panel, string label, double minimum, double maximum, double value, double defaultValue = 0)
    {
        var slider = new Slider { Minimum = minimum, Maximum = maximum, Value = value, StepFrequency = .1 };
        void Update() => slider.Header = $"{label}　{slider.Value:0.0}";
        slider.ValueChanged += (_, _) => Update();
        Update();
        panel.Children.Add(slider);
        AddReset(panel, slider, label, () => slider.Value = defaultValue);
        return slider;
    }

    private static double? ReadDecimal(TextBox field, double minimum, double maximum)
    {
        if (string.IsNullOrWhiteSpace(field.Text)) return null;
        if (double.TryParse(field.Text, NumberStyles.AllowDecimalPoint, CultureInfo.CurrentCulture, out var value) &&
            value >= minimum && value <= maximum) return value;
        throw new IOException($"{field.Header}須介於 {minimum} 和 {maximum}。");
    }

    private static int? ReadNumber(TextBox field, int minimum, int maximum)
    {
        if (string.IsNullOrWhiteSpace(field.Text)) return null;
        if (int.TryParse(field.Text, NumberStyles.Integer, CultureInfo.InvariantCulture, out var value) &&
            value >= minimum && value <= maximum) return value;
        throw new IOException($"{field.Header}須介於 {minimum:N0} 和 {maximum:N0}。");
    }
}
