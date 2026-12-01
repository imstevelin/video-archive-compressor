using System.Globalization;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace VideoArchive.Desktop;

internal sealed partial class MainWindow
{
    private void BuildSettings()
    {
        var current = archive.Settings;
        var form = new StackPanel { Spacing = 12, Margin = new Thickness(0, 0, 2, 12) };
        var recipeSection = new StackPanel { Spacing = 10 };
        var recipe = AddChoice(recipeSection, "智慧方案", (int)current.Recipe,
            "智慧最無損（高畫質）", "智慧中等壓縮", "智慧極致壓縮");
        var recipeHelp = Secondary("", 13, wrap: true);
        recipeSection.Children.Add(recipeHelp);
        form.Children.Add(Card(recipeSection, new Thickness(16)));
        void DescribeRecipe() => recipeHelp.Text = recipe.SelectedIndex switch
        {
            0 => "保留原解析度，使用 WavPack 無損封存音訊。影片使用高畫質有損編碼；RAW 相片轉輕度有損 DNG（distance 0.2，保留 RAW 後製能力，至少縮小 5%）。",
            2 => "限制至最高 1080p，使用 Opus 64 kbps 封存音訊；RAW 相片轉較強有損 DNG（distance 1.0，保留 RAW 後製能力，至少縮小 5%）。",
            _ => "限制至最高 1080p，使用 Opus 96 kbps 封存音訊；RAW 相片轉有損 DNG（distance 0.5，保留 RAW 後製能力，至少縮小 5%）。"
        };
        recipe.SelectionChanged += (_, _) => DescribeRecipe();
        DescribeRecipe();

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
        var encoder = AddChoice(advanced, "影片編碼器", (int)current.Encoder, "HEVC · x265（CPU）", "H.264 · x264（CPU）",
            "AV1 · SVT-AV1（CPU）", "HEVC · NVIDIA NVENC", "HEVC · Intel Quick Sync", "HEVC · AMD AMF");
        var containers = new[] { "mp4", "mov", "mkv" };
        var container = AddChoice(advanced, "封裝格式", Array.IndexOf(containers, current.Container), "MP4", "MOV", "MKV");
        var speeds = new string?[] { null, "slow", "medium", "fast", "veryfast" };
        var preset = AddChoice(advanced, "軟體編碼速度", Array.IndexOf(speeds, current.Preset),
            "智慧方案預設", "慢速", "平衡", "快速", "極快");
        var quality = AddNumber(advanced, "CRF／硬體品質（空白使用智慧方案）", current.Crf);
        var size = new[] { (0, 0), (1920, 1080), (3840, 2160), (1280, 720) };
        var sizeIndex = current.LongEdge.HasValue ? Array.IndexOf(size, (current.LongEdge.Value, current.ShortEdge ?? 0)) : -1;
        var resolution = AddChoice(advanced, "輸出解析度上限", current.LongEdge.HasValue ? (sizeIndex >= 0 ? sizeIndex + 1 : 5) : 0,
            "智慧方案預設", "原始解析度", "1920 × 1080", "3840 × 2160", "1280 × 720", "自訂長邊／短邊");
        var maxLong = AddNumber(advanced, "自訂長邊", current.LongEdge is > 0 ? current.LongEdge : 1920);
        var maxShort = AddNumber(advanced, "自訂短邊", current.ShortEdge is > 0 ? current.ShortEdge : 1080);
        var average = AddNumber(advanced, "平均影片位元率 kbps（空白使用品質模式）", current.AverageBitrate);
        var peak = AddNumber(advanced, "最高影片位元率 kbps（選填）", current.PeakBitrate);
        var rates = new[] { "", "24000/1001", "24", "25", "30000/1001", "30", "50", "60000/1001", "60" };
        var rate = AddChoice(advanced, "影格率", Array.IndexOf(rates, current.FrameRate),
            "來源時間戳／VFR", "23.976 fps", "24 fps", "25 fps", "29.97 fps", "30 fps", "50 fps", "59.94 fps", "60 fps");
        var pixels = new[] { "", "yuv420p", "yuv420p10le", "yuv422p10le" };
        var pixel = AddChoice(advanced, "像素格式", Array.IndexOf(pixels, current.PixelFormat),
            "自動保留位深", "4:2:0 · 8-bit", "4:2:0 · 10-bit", "4:2:2 · 10-bit");
        var audioValues = new[] { "aac", "libopus", "copy" };
        var audio = AddChoice(advanced, "內嵌音訊", Array.IndexOf(audioValues, current.AudioCodec), "AAC", "Opus", "原樣複製");
        var audioBitrate = AddNumber(advanced, "內嵌音訊位元率 kbps（空白使用智慧方案）", current.AudioBitrate);
        var parallel = AddChoice(advanced, "硬體平行處理檔案數", Math.Clamp(current.HardwareConcurrency - 1, 0, 3),
            "1 個", "2 個", "3 個", "4 個");
        var deinterlace = AddSwitch(advanced, "強制去交錯（bwdif）", current.Deinterlace);
        var protection = new StackPanel { Spacing = 2, Padding = new Thickness(0, 6, 0, 0) };
        var metadata = AddSwitch(protection, "保留中繼資料", current.Metadata);
        var chapters = AddSwitch(protection, "保留章節", current.Chapters);
        var subtitles = AddSwitch(protection, "保留 MKV 字幕", current.Subtitles);
        var fast = AddSwitch(protection, "最佳化網路播放（MP4／MOV）", current.FastStart);
        var priority = AddSwitch(protection, "降低編碼程序優先權", current.LowPriority);
        var stage = AddSwitch(protection, "NAS 本機暫存後回寫", current.StageNetwork);
        var delete = AddSwitch(protection, "驗證後刪除合格原檔", current.DeleteOriginals);
        form.Children.Add(new Expander
        {
            Header = "進階編碼", Content = advanced, HorizontalAlignment = HorizontalAlignment.Stretch,
            HorizontalContentAlignment = HorizontalAlignment.Stretch
        });

        form.Children.Add(new Expander
        {
            Header = "檔案安全與輸出選項", Content = protection, HorizontalAlignment = HorizontalAlignment.Stretch,
            HorizontalContentAlignment = HorizontalAlignment.Stretch
        });
        var effects = new StackPanel { Spacing = 11, Padding = new Thickness(0, 10, 0, 0) };
        var enableEffects = AddSwitch(effects, "套用畫面調整", current.Effects.Enabled);
        var exposure = AddSlider(effects, "曝光", -5, 5, current.Effects.Exposure);
        var contrast = AddSlider(effects, "對比", 0, 3, current.Effects.Contrast);
        var saturation = AddSlider(effects, "飽和度", 0, 3, current.Effects.Saturation);
        var blur = AddSlider(effects, "模糊", 0, 10, current.Effects.Blur);
        var sharpen = AddSlider(effects, "銳化", 0, 3, current.Effects.Sharpen);
        void ToggleEffects()
        {
            foreach (var slider in new[] { exposure, contrast, saturation, blur, sharpen })
                slider.IsEnabled = enableEffects.IsOn;
        }
        enableEffects.Toggled += (_, _) => ToggleEffects();
        ToggleEffects();
        form.Children.Add(new Expander
        {
            Header = "畫面調整", Content = effects, HorizontalAlignment = HorizontalAlignment.Stretch,
            HorizontalContentAlignment = HorizontalAlignment.Stretch
        });

        if (archive.Projects.Any(project => project.RunSettings is not null))
            form.Children.Add(Text("已有封存進度的專案會沿用該次批次設定。", 12, wrap: true));

        void UpdateFields()
        {
            var hardware = EncodingPlan.IsHardware((Encoder)encoder.SelectedIndex);
            preset.IsEnabled = !hardware;
            parallel.IsEnabled = hardware;
            maxLong.Visibility = maxShort.Visibility = resolution.SelectedIndex == 5 ? Visibility.Visible : Visibility.Collapsed;
            audioBitrate.IsEnabled = audio.SelectedIndex != 2;
            subtitles.IsEnabled = container.SelectedIndex == 2;
            fast.IsEnabled = container.SelectedIndex != 2;
        }
        foreach (var choice in new[] { encoder, resolution, container, audio }) choice.SelectionChanged += (_, _) => UpdateFields();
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
        save.Click += (_, _) =>
        {
            if (Busy) return;
            try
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
                var maximumQuality = selectedEncoder == Encoder.Av1 ? 63 : 51;
                var updated = new Settings
                {
                    Recipe = (Recipe)recipe.SelectedIndex, Encoder = selectedEncoder, Destination = destination,
                    Container = containers[container.SelectedIndex], Preset = speeds[preset.SelectedIndex],
                    Crf = ReadNumber(quality, 0, maximumQuality), LongEdge = limits.Item1, ShortEdge = limits.Item2,
                    AverageBitrate = ReadNumber(average, 100, 500_000), PeakBitrate = ReadNumber(peak, 100, 500_000),
                    FrameRate = rates[rate.SelectedIndex], PixelFormat = pixels[pixel.SelectedIndex], AudioCodec = audioValues[audio.SelectedIndex],
                    AudioBitrate = ReadNumber(audioBitrate, 32, 512), HardwareConcurrency = parallel.SelectedIndex + 1,
                    Deinterlace = deinterlace.IsOn, Metadata = metadata.IsOn, Chapters = chapters.IsOn, Subtitles = subtitles.IsOn,
                    FastStart = fast.IsOn, LowPriority = priority.IsOn, StageNetwork = stage.IsOn, DeleteOriginals = delete.IsOn,
                    Effects = new FrameEffects
                    {
                        Enabled = enableEffects.IsOn, Exposure = exposure.Value, Contrast = contrast.Value,
                        Saturation = saturation.Value, Blur = blur.Value, Sharpen = sharpen.Value
                    }
                };
                archive.Settings = updated;
                try { store.Save(archive); }
                catch { archive.Settings = current; throw; }
                current = updated;
                alert.Severity = InfoBarSeverity.Success;
                alert.Title = "設定已儲存";
                alert.Message = "";
                alert.IsOpen = true;
            }
            catch (Exception error)
            {
                alert.Severity = InfoBarSeverity.Error;
                alert.Title = "請檢查設定";
                alert.Message = error.Message;
                alert.IsOpen = true;
            }
        };
    }

    private static ComboBox AddChoice(Panel panel, string label, int selected, params string[] choices)
    {
        var combo = new ComboBox
        {
            Header = label, ItemsSource = choices, SelectedIndex = Math.Max(0, selected),
            HorizontalAlignment = HorizontalAlignment.Stretch
        };
        panel.Children.Add(combo);
        return combo;
    }

    private static TextBox AddNumber(Panel panel, string label, int? value)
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
        return field;
    }

    private static ToggleSwitch AddSwitch(Panel panel, string label, bool enabled)
    {
        var toggle = new ToggleSwitch { Header = label, IsOn = enabled };
        panel.Children.Add(toggle);
        return toggle;
    }

    private static Slider AddSlider(Panel panel, string label, double minimum, double maximum, double value)
    {
        var slider = new Slider { Minimum = minimum, Maximum = maximum, Value = value, StepFrequency = .1 };
        void Update() => slider.Header = $"{label}　{slider.Value:0.0}";
        slider.ValueChanged += (_, _) => Update();
        Update();
        panel.Children.Add(slider);
        return slider;
    }

    private static int? ReadNumber(TextBox field, int minimum, int maximum)
    {
        if (string.IsNullOrWhiteSpace(field.Text)) return null;
        if (int.TryParse(field.Text, NumberStyles.Integer, CultureInfo.InvariantCulture, out var value) &&
            value >= minimum && value <= maximum) return value;
        throw new IOException($"{field.Header}須介於 {minimum:N0} 和 {maximum:N0}。");
    }
}
