using System.Globalization;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace VideoArchive.Desktop;

internal sealed partial class MainWindow
{
    private void BuildFormatEditor(Settings current, Recipe editRecipe, FormatKind kind, string extension, string query)
    {
        var rule = current.FormatProfiles?.GetValueOrDefault(editRecipe)?.GetValueOrDefault(extension) ?? new();
        var video = rule.Video ?? new Settings();
        var form = SettingsForm();
        var back = SettingsBack($"{RecipeNames[(int)editRecipe]}的格式規則");
        form.Children.Add(back);
        form.Children.Add(Text($"{SourceFormat(extension)} 的封存規則", 20, strong: true));
        form.Children.Add(Secondary($"{RecipeNames[(int)editRecipe]} · {FormatKinds[(int)kind]}來源", 14));
        var copyOnly = IsCopyOnly(kind, extension);
        var jpeg = IsJpeg(extension);

        var overview = new StackPanel { Spacing = 8 };
        overview.Children.Add(Text("輸出結果", 16, strong: true));
        var headline = Text("", 14, wrap: true);
        var mapping = FormatMapping(SourceFormat(extension), headline);
        var detail = Secondary("", 13, wrap: true);
        var change = Secondary("", 13, wrap: true);
        var validation = new InfoBar { Severity = InfoBarSeverity.Warning, IsClosable = false, Title = "請調整這組設定" };
        overview.Children.Add(mapping);
        overview.Children.Add(detail);
        overview.Children.Add(change);
        ComboBox? action = null;
        Button? resetFormat = null;
        if (!copyOnly)
        {
            var choices = kind == FormatKind.Audio ? new[] { "依音訊類型自動處理", "原樣複製", "重新編碼" }
                : ["依下方設定壓縮", "原樣複製"];
            var actionIndex = kind != FormatKind.Audio && rule.Action == FormatAction.Encode ? 0 : (int)rule.Action;
            action = AddChoice(overview, $"如何封存 {SourceFormat(extension)}", actionIndex, choices);
            resetFormat = new Button { Content = "恢復此格式全部預設…" };
            overview.Children.Add(resetFormat);
        }
        overview.Children.Add(validation);
        form.Children.Add(Card(overview, new Thickness(14)));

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
            media.Children.Add(Text("音訊品質", 16, strong: true));
            standalone = AddChoice(media, "輸出格式", rule.Audio is { } codec ? (int)codec + 1 : 0,
                editRecipe == Recipe.Quality ? "預設 · WavPack 無損" : "預設 · Opus", "WavPack 無損", "Opus");
            opus = AddNumber(media, "Opus 位元率（kbps，空白使用預設）", rule.OpusBitrate);
            audioMetadata = AddChoice(media, "保留中繼資料", rule.AudioMetadata is { } keep ? (keep ? 1 : 2) : 0,
                "依方案預設", "開啟", "關閉");
            media.Children.Add(Secondary("WavPack 保留可驗證的聲音樣本。Opus 較省空間，位元率越高通常會保留更多細節。", 13, wrap: true));
        }
        else if (kind == FormatKind.Photo && !copyOnly)
        {
            media.Children.Add(Text("照片品質", 16, strong: true));
            if (jpeg) imageQuality = AddNumber(media, "JPEG 品質指數（2–31，越小畫質越高）", rule.ImageQuality);
            else imageEffort = AddNumber(media, extension == "png" ? "PNG 無損壓縮等級（0–9）" : "WebP 無損壓縮等級（0–6）", rule.ImageEffort);
        }
        else if (kind == FormatKind.Raw)
        {
            media.Children.Add(Text("RAW 畫質", 16, strong: true));
            rawDistance = new TextBox { Header = "畫質損失（JPEG XL Distance，0.1–25）",
                PlaceholderText = $"預設 · {RawImageArchive.Distance(editRecipe)}",
                Text = rule.RawDistance?.ToString(CultureInfo.CurrentCulture) ?? "" };
            media.Children.Add(rawDistance);
            AddReset(media, rawDistance, (string)rawDistance.Header, () => rawDistance.Text = "");
            media.Children.Add(Secondary("數字越小，保留的細節越多。DNG 需要相容的後製軟體。", 13, wrap: true));
            var rawAdvanced = new StackPanel { Spacing = 8 };
            rawEffort = AddNumber(rawAdvanced, "編碼力度（Effort，1–9）", rule.RawEffort, placeholder: "預設 · 7");
            rawAdvanced.Children.Add(Secondary("較高的力度通常更慢，畫質損失由上方數值控制。", 13, wrap: true));
            media.Children.Add(SettingsExpander("編碼速度與壓縮效率", rawAdvanced));
        }
        if (media.Children.Count > 0) form.Children.Add(Card(media, new Thickness(16)));

        var basic = new StackPanel { Spacing = 9 };
        basic.Children.Add(Text("常用設定", 16, strong: true));
        var advanced = new StackPanel { Spacing = 9 };
        var audioAndTracks = new StackPanel { Spacing = 9 };
        var encoder = AddChoice(basic, "影片編碼", (int)video.Encoder, "HEVC · x265（CPU）", "H.264 · x264（CPU）",
            "AV1 · SVT-AV1（CPU）", "HEVC · NVIDIA NVENC", "HEVC · Intel Quick Sync", "HEVC · AMD AMF");
        var containers = new[] { "mp4", "mov", "mkv" };
        var container = AddChoice(basic, "輸出副檔名", Array.IndexOf(containers, video.Container), "MP4 · 通用播放（預設）", "MOV · 影音剪輯", "MKV · 保留字幕軌");
        var speeds = new string?[] { null, "slow", "medium", "fast", "veryfast" };
        var preset = AddChoice(advanced, "軟體編碼速度", Array.IndexOf(speeds, video.Preset),
            "智慧方案預設", "慢速", "平衡", "快速", "極快");
        var quality = AddNumber(advanced, "目標畫質（CRF／硬體品質）", video.Crf);
        var rateMode = AddChoice(advanced, "控制檔案大小的方式", video.AverageBitrate.HasValue ? 1 : 0,
            "維持目標畫質（預設）", "指定平均位元率");
        advanced.Children.Add(Secondary("同一編碼器的畫質數字越低，通常越能保留細節。留空便採用方案預設。", 13, wrap: true));
        var size = new[] { (0, 0), (1920, 1080), (3840, 2160), (1280, 720) };
        var sizeIndex = video.LongEdge.HasValue ? Array.IndexOf(size, (video.LongEdge.Value, video.ShortEdge ?? 0)) : -1;
        var resolution = AddChoice(basic, "畫面尺寸上限", video.LongEdge.HasValue ? (sizeIndex >= 0 ? sizeIndex + 1 : 5) : 0,
            editRecipe == Recipe.Quality ? "預設 · 原始解析度" : "預設 · 最高 1920 × 1080", "原始解析度", "1920 × 1080", "3840 × 2160", "1280 × 720", "自訂長邊／短邊");
        var maxLong = AddNumber(basic, "長邊（像素）", video.LongEdge is > 0 ? video.LongEdge : 1920, 1920);
        var maxShort = AddNumber(basic, "短邊（像素）", video.ShortEdge is > 0 ? video.ShortEdge : 1080, 1080);
        var average = AddNumber(advanced, "平均影片位元率（kbps）", video.AverageBitrate);
        var peak = AddNumber(advanced, "最高影片位元率（kbps，選填）", video.PeakBitrate);
        var rates = new[] { "", "24000/1001", "24", "25", "30000/1001", "30", "50", "60000/1001", "60" };
        var rate = AddChoice(advanced, "每秒影格數", Array.IndexOf(rates, video.FrameRate),
            "來源時間戳／VFR", "23.976 fps", "24 fps", "25 fps", "29.97 fps", "30 fps", "50 fps", "59.94 fps", "60 fps");
        var pixels = new[] { "", "yuv420p", "yuv420p10le", "yuv422p10le" };
        var pixel = AddChoice(advanced, "色彩取樣與位深", Array.IndexOf(pixels, video.PixelFormat),
            "自動保留位深", "4:2:0 · 8-bit", "4:2:0 · 10-bit", "4:2:2 · 10-bit");
        var audioValues = new[] { "aac", "libopus", "copy" };
        var audio = AddChoice(audioAndTracks, "影片中的音訊編碼", Array.IndexOf(audioValues, video.AudioCodec), "AAC", "Opus", "原樣複製");
        var audioBitrate = AddNumber(audioAndTracks, "每軌音訊位元率（kbps）", video.AudioBitrate);
        var deinterlace = AddSwitch(advanced, "強制去交錯", video.Deinterlace);
        var metadata = AddSwitch(audioAndTracks, "保留中繼資料", video.Metadata, defaultValue: true);
        var chapters = AddSwitch(audioAndTracks, "保留章節", video.Chapters, defaultValue: true);
        var subtitles = AddSwitch(audioAndTracks, "保留 MKV 字幕", video.Subtitles, defaultValue: true);
        var fast = AddSwitch(audioAndTracks, "最佳化網路播放", video.FastStart);
        var subtitleHint = Secondary("需要保留字幕軌時，請在常用設定選擇 MKV。", 13, wrap: true);
        audioAndTracks.Children.Add(subtitleHint);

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
            basic.Children.Add(Secondary("HEVC 通常節省更多空間。需要支援較舊的播放器時，可選 H.264。", 13, wrap: true));
            videoSections.Children.Add(Card(basic, new Thickness(14)));
            videoSections.Children.Add(SettingsExpander("畫質、速度與影格", advanced));
            videoSections.Children.Add(SettingsExpander("影片中的音訊、字幕與資料", audioAndTracks));
            videoSections.Children.Add(SettingsExpander("曝光、色彩與銳利度", effects));
            form.Children.Add(videoSections);
        }

        var (alert, save) = ShowSettingsForm(form);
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
            var target = rateMode.SelectedIndex == 1 ? ReadNumber(average, 100, 500_000) : null;
            var maximum = rateMode.SelectedIndex == 1 ? ReadNumber(peak, 100, 500_000) : null;
            if (rateMode.SelectedIndex == 1 && target is null)
                throw new IOException("使用指定位元率時，請輸入平均影片位元率（kbps）。");
            if (maximum is not null && (target is null || maximum < target))
                throw new IOException("最高位元率需搭配平均位元率，且須大於或等於平均值。");

            return new Settings
            {
                Encoder = selectedEncoder, Container = containers[container.SelectedIndex], Preset = speeds[preset.SelectedIndex],
                Crf = rateMode.SelectedIndex == 0 ? ReadNumber(quality, 0, selectedEncoder == Encoder.Av1 ? 63 : 51) : video.Crf, LongEdge = limits.Item1, ShortEdge = limits.Item2,
                AverageBitrate = target, PeakBitrate = maximum, FrameRate = rates[rate.SelectedIndex], PixelFormat = pixels[pixel.SelectedIndex],
                AudioCodec = audioValues[audio.SelectedIndex],
                AudioBitrate = audio.SelectedIndex == 2 ? video.AudioBitrate : ReadNumber(audioBitrate, 32, 512),
                Deinterlace = deinterlace.IsOn, Metadata = metadata.IsOn, Chapters = chapters.IsOn, Subtitles = subtitles.IsOn,
                FastStart = fast.IsOn, Effects = new FrameEffects
                {
                    Enabled = enableEffects.IsOn, Exposure = exposure.Value, Contrast = contrast.Value,
                    Saturation = saturation.Value, Blur = blur.Value, Sharpen = sharpen.Value
                }
            };
        }

        Settings Capture(bool clearFormat = false)
        {
            var profiles = current.FormatProfiles is { } existing ? new Dictionary<Recipe, Dictionary<string, FormatRule>>(existing) : [];
            var rules = profiles.TryGetValue(editRecipe, out var old) ? new Dictionary<string, FormatRule>(old) : [];
            if (clearFormat) rules.Remove(extension);
            else if (action is not null)
            {
                var selectedAction = (FormatAction)action.SelectedIndex;
                var updated = rule with { Action = selectedAction == FormatAction.Standard && kind != FormatKind.Audio
                    && rule.Action == FormatAction.Encode ? rule.Action : selectedAction };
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

            return current with { FormatProfiles = profiles };
        }

        var factoryProfiles = current.FormatProfiles is { } savedProfiles ? new Dictionary<Recipe, Dictionary<string, FormatRule>>(savedProfiles) : [];
        factoryProfiles.Remove(editRecipe);
        var factory = PreviewRule(current with { FormatProfiles = factoryProfiles }, editRecipe, kind, extension);
        void UpdateFields()
        {
            var hardware = EncodingPlan.IsHardware((Encoder)encoder.SelectedIndex);
            preset.IsEnabled = !hardware;
            SetControlVisibility(quality, rateMode.SelectedIndex == 0);
            SetControlVisibility(average, rateMode.SelectedIndex == 1);
            SetControlVisibility(peak, rateMode.SelectedIndex == 1);
            SetControlVisibility(maxLong, resolution.SelectedIndex == 5);
            SetControlVisibility(maxShort, resolution.SelectedIndex == 5);
            SetControlVisibility(audioBitrate, audio.SelectedIndex != 2);
            SetControlVisibility(subtitles, container.SelectedIndex == 2);
            SetControlVisibility(fast, container.SelectedIndex != 2);
            subtitleHint.Visibility = Show(container.SelectedIndex != 2);
            var keep = action?.SelectedIndex == (int)FormatAction.Copy;
            var canReencodeAudio = kind != FormatKind.Audio || ArchiveFormats.IsMasterAudioExtension(extension)
                || action?.SelectedIndex == (int)FormatAction.Encode;
            videoSections.Visibility = Show(!keep);
            media.Visibility = Show(!keep && canReencodeAudio);
            if (standalone is not null && opus is not null)
            {
                var usesWavPack = standalone.SelectedIndex == (int)StandaloneCodec.WavPack + 1
                    || (standalone.SelectedIndex == 0 && editRecipe == Recipe.Quality);
                SetControlVisibility(opus, !usesWavPack);
            }

            try
            {
                var draft = Capture();
                var result = PreviewRule(draft, editRecipe, kind, extension);
                headline.Text = result.Headline;
                detail.Text = !keep && !canReencodeAudio
                    ? "這類已壓縮的音訊會直接複製。若仍想縮小容量，可選「重新編碼」。"
                    : result.Detail;
                change.Text = result.Headline == factory.Headline ? "" : $"方案預設　{factory.Headline}";
                change.Visibility = Show(change.Text.Length > 0);
                validation.IsOpen = false;
                if (resetFormat is not null)
                    resetFormat.IsEnabled = draft.FormatProfiles?.GetValueOrDefault(editRecipe)?.ContainsKey(extension) == true;
            }
            catch (IOException error)
            {
                headline.Text = "設定需要修正";
                detail.Text = factory.Headline;
                change.Visibility = Visibility.Collapsed;
                validation.Message = error.Message;
                validation.IsOpen = true;
                if (resetFormat is not null) resetFormat.IsEnabled = true;
            }
        }

        foreach (var picker in new[] { encoder, container, resolution, audio, preset, rateMode, rate, pixel, action, standalone, audioMetadata })
            if (picker is not null) picker.SelectionChanged += (_, _) => UpdateFields();
        foreach (var number in new[] { quality, maxLong, maxShort, average, peak, audioBitrate, opus, imageQuality, imageEffort, rawDistance, rawEffort })
            if (number is not null) number.TextChanged += (_, _) => UpdateFields();
        foreach (var toggle in new[] { deinterlace, metadata, chapters, subtitles, fast, enableEffects })
            toggle.Toggled += (_, _) => UpdateFields();
        foreach (var slider in new[] { exposure, contrast, saturation, blur, sharpen })
            slider.ValueChanged += (_, _) => UpdateFields();
        UpdateFields();

        back.Click += (_, _) =>
        {
            try { BuildFormatLibrary(Capture(), editRecipe, kind, query); }
            catch (IOException error) { SettingsError(alert, error); }
        };
        if (resetFormat is not null)
            resetFormat.Click += async (_, _) =>
            {
                if (await ConfirmSettingsReset($"恢復 {FormatTitle(extension)} 的規則？",
                    "儲存後，這個格式的所有參數會回到方案的原始設定。"))
                    BuildFormatEditor(Capture(clearFormat: true), editRecipe, kind, extension, query);
            };

        save.Click += (_, _) =>
        {
            try { PersistSettings(Capture(), alert); }
            catch (IOException error) { SettingsError(alert, error); }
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
            Content = new FontIcon { Glyph = "\uE72C", FontSize = 13 },
            VerticalAlignment = VerticalAlignment.Bottom, MinWidth = 30, Padding = new Thickness(6),
            Background = new Microsoft.UI.Xaml.Media.SolidColorBrush(Microsoft.UI.Colors.Transparent),
            BorderThickness = new Thickness(0)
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
        AddReset(panel, combo, label, () => combo.SelectedIndex = 0);
        return combo;
    }

    private static TextBox AddNumber(Panel panel, string label, int? value, int? defaultValue = null, string placeholder = "留空使用預設")
    {
        var field = new TextBox
        {
            Header = label, Text = value?.ToString(CultureInfo.InvariantCulture) ?? "", PlaceholderText = placeholder,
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
