using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace VideoArchive.Desktop;

internal sealed partial class MainWindow
{
    private bool ShowsSetup => !inRemote && !history && !inSettings && !inAbout && workspace.Result is null && batch is null &&
        (archive.DraftSources.Count > 0 || archive.Projects.Count == 0);

    private void SetPage(bool showHistory)
    {
        var target = showHistory ? historyPage : workspacePage;
        if (Equals(navigation.SelectedItem, target)) NavigateTo(target);
        else navigation.SelectedItem = target;
    }

    private void NavigateTo(NavigationViewItem item)
    {
        var nextHistory = item == historyPage;
        var nextSettings = item == settingsPage;
        if (history != nextHistory) collapsedProjects.Clear();
        if (history != nextHistory || inSettings != nextSettings)
        {
            selected = null;
            refreshing = true;
            search.Text = "";
            refreshing = false;
        }
        inAbout = item == aboutPage;
        SetRemotePage(item == remotePage);
        history = nextHistory;
        inSettings = nextSettings;
        if (inSettings && settingsSurface.Child is null) BuildSettings();
        Refresh();
    }

    private void RefreshLayout()
    {
        var showSetup = ShowsSetup;
        var result = history || inSettings || inAbout ? null : workspace.Result;
        finishedView = result is not null;
        heading.Text = inRemote ? "遠端操控" : inAbout ? "關於" : inSettings ? "封存設定" : history ? "轉碼紀錄" : showSetup ? "準備封存" :
            result is not null ? "工作結果" : "工作區";
        pageDescription.Visibility = Show(inRemote && remoteSelected is not null);
        sourcePane.Visibility = Show(!inRemote && !inSettings && !inAbout && !history);
        peerPane.Visibility = Show(inRemote);
        setupSettings.Visibility = Show(showSetup);
        setupSettings.IsEnabled = !Busy;
        queueCommands.Visibility = Show(!history && !showSetup);
        historySummary.Visibility = Show(history);
        commands.Visibility = Show(!history);
        historyActions.Visibility = Show(history);
        workspaceSurface.Visibility = Show(!inRemote && !inSettings && !inAbout);
        remoteTools.Visibility = remoteSurface.Visibility = Show(inRemote);
        heading.FontSize = 20;
        settingsSurface.Visibility = Show(inSettings);
        aboutSurface.Visibility = Show(inAbout);
        setupScroll!.Visibility = Show(showSetup);
        filePage.Visibility = Show(!showSetup);
        fileTools.Visibility = Show(!inRemote && !inSettings && !inAbout && !showSetup);
        actionArea.Visibility = Show(!inRemote && !history && !inSettings && !inAbout);
        activityCard!.Visibility = Show(batch is not null || pendingOperation is not null || stopping || archive.OfflineSource is not null);
        completionCard!.Visibility = Show(result is not null && !Busy);
        select.Visibility = Show(!history && result is null);
        if (!inRemote && !history && !inSettings && !inAbout)
        {
            var draftCount = archive.DraftSources.Count;
            var currentDraft = (drafts.SelectedItem as DraftRow)?.Path;
            var sources = archive.Projects.Select(project => new DraftRow(
                    project.Name, project.Source, $"已掃描 · {project.Jobs.Count:N0} 個檔案", project))
                .Concat(archive.DraftSources.Select(path => new DraftRow(
                    Path.GetFileName(path) is { Length: > 0 } name ? name : path, path, "待掃描", null))).ToArray();
            drafts.ItemsSource = sources;
            drafts.SelectedItem = sources.FirstOrDefault(row => ArchiveFiles.PathComparer.Equals(row.Path, currentDraft ?? selected?.Source));
            drafts.Visibility = Show(sources.Length > 0);
            sourcesEmpty.Visibility = Show(sources.Length == 0);
            dropIcon!.Visibility = Visibility.Visible;
            dropCard!.Padding = new Thickness(24, 32, 24, 32);
            sourceCount.Text = sources.Length == 0 ? "" : $"{archive.Projects.Count:N0} 個已掃描 · {draftCount:N0} 個待掃描";
            sourceCount.Visibility = Show(sources.Length > 0);
            presetPreview.Text = archive.Settings.Recipe switch
            {
                Recipe.Quality => "最高畫質", Recipe.Small => "最小檔案", Recipe.Custom => "自訂", _ => "平衡（建議）"
            };
            destinationPreview.Text = archive.Settings.Destination ?? "原專案旁";
        }
        if (result is not null) ShowCompletion(result.Value);
    }

    private void ShowCompletion(BatchResult result)
    {
        var all = archive.Projects.SelectMany(p => p.Jobs).ToArray();
        var complete = all.Where(j => j.State == JobState.Completed).ToArray();
        var failed = all.Count(j => j.State == JobState.Failed);
        var canceled = all.Count(j => j.State == JobState.Canceled);
        completionTitle.Text = result == BatchResult.Canceled ? "本批封存已取消" :
            failed > 0 ? "封存結束，部分檔案需要重試" : "封存完成";
        completionIcon.Glyph = result == BatchResult.Canceled ? "\uE711" : failed > 0 ? "\uE7BA" : "\uE930";
        var bytes = complete.Sum(j => j.Receipt?.Bytes ?? 0);
        var savings = complete.Where(j => j.Receipt is not null).Sum(j => Math.Max(0, j.Bytes - j.Receipt!.Bytes));
        var counts = new List<string> { $"{complete.Length:N0} 個完成" };
        if (failed > 0) counts.Add($"{failed:N0} 個失敗");
        if (canceled > 0) counts.Add($"{canceled:N0} 個取消");
        var skipped = all.Count(j => !j.Enabled && j.State == JobState.Waiting);
        if (skipped > 0) counts.Add($"{skipped:N0} 個略過");
        if (complete.Length > 0) counts.Add($"輸出 {FormatSize(bytes)}");
        if (savings > 0) counts.Add($"節省 {FormatSize(savings)}");
        completionMetrics.Text = string.Join("　·　", counts);
    }

    private static Visibility Show(bool visible) => visible ? Visibility.Visible : Visibility.Collapsed;

    private void Refresh()
    {
        RefreshLayout();
        RefreshRows();
    }

    private static Project? ProjectFor(object? row) => row switch
    {
        JobRow file => file.Project,
        ProjectRow group => group.Project,
        _ => null
    };

    private void RefreshRows(bool rebuildHistory = true)
    {
        var selectedFiles = jobs.SelectedItems.OfType<JobRow>().Select(row => row.Job.Id).ToHashSet();
        var selectedGroups = jobs.SelectedItems.OfType<ProjectRow>().Select(row => row.Project.Id).ToHashSet();
        var projects = history ? HistorySelection(rebuildHistory) : archive.Projects;
        var rows = new List<object>();
        var files = new List<JobRow>();
        foreach (var project in projects)
        {
            var matchesProject = Match(project.Name) || Match(project.Source) ||
                (project.Output is not null && Match(project.Output));
            var filtered = (matchesProject ? project.Jobs : project.Jobs.Where(job => Match(job.Relative))).ToArray();
            if (filtered.Length == 0) continue;
            var collapsed = collapsedProjects.Contains(project.Id);
            rows.Add(new ProjectRow(project, $"{project.Name}　·　{filtered.Length:N0} 個檔案", project.Source,
                collapsed, new FoldCommand(() =>
                {
                    if (!collapsedProjects.Remove(project.Id)) collapsedProjects.Add(project.Id);
                    RefreshRows(rebuildHistory: false);
                })));
            if (collapsed) continue;
            var projectFiles = SortJobs(filtered).Select(job => new JobRow(project, job, this)).ToArray();
            rows.AddRange(projectFiles);
            files.AddRange(projectFiles);
        }

        shown = files;
        refreshing = true;
        jobs.ItemsSource = rows;
        foreach (var row in rows)
            if (row is JobRow file && selectedFiles.Contains(file.Job.Id) ||
                row is ProjectRow group && selectedGroups.Contains(group.Project.Id))
                jobs.SelectedItems.Add(row);
        selected = ProjectFor(jobs.SelectedItem) ?? (history ? projects.FirstOrDefault() : null);
        refreshing = false;
        empty.Visibility = Show(rows.Count == 0);
        emptyTitle.Text = search.Text.Length > 0 ? "沒有符合的結果" : history ? "目前沒有轉碼紀錄" : "尚未列出檔案";
        emptyDescription.Text = search.Text.Length > 0 ? "試試專案名稱、檔名或路徑的一部分。" :
            history ? "完成或取消過的封存批次會顯示在這裡。" : "確認來源資料夾是否包含可封存的檔案。";
        UpdateOverview();
        UpdateDetail();
    }

    private IEnumerable<Job> SortJobs(IEnumerable<Job> files) => sortColumn switch
    {
        "role" => ascending ? files.OrderBy(x => x.Role) : files.OrderByDescending(x => x.Role),
        "size" => ascending ? files.OrderBy(x => x.Bytes) : files.OrderByDescending(x => x.Bytes),
        "state" => ascending ? files.OrderBy(x => x.State) : files.OrderByDescending(x => x.State),
        _ => ascending ? files.OrderBy(x => x.Relative, StringComparer.CurrentCultureIgnoreCase) :
            files.OrderByDescending(x => x.Relative, StringComparer.CurrentCultureIgnoreCase)
    };

    private bool Match(string value) => value.Contains(search.Text.Trim(), StringComparison.CurrentCultureIgnoreCase);

    private void SaveSelection()
    {
        try { store.Save(archive); }
        catch (Exception error) { Notice("無法儲存勾選狀態", error.Message, InfoBarSeverity.Error); }
        UpdateOverview();
        UpdateButtons();
    }

    private void UpdateOverview()
    {
        var all = shown;
        var counts = all.GroupBy(x => x.Job.Role).OrderBy(x => x.Key)
            .Select(x => $"{x.Count():N0} 個{Labels.For(x.Key)}");
        var filtering = !string.IsNullOrWhiteSpace(search.Text);
        var size = "";
        if (history || (finishedView && filtering))
        {
            var done = all.Where(x => x.Job.State == JobState.Completed).ToArray();
            var outputBytes = done.Sum(x => x.Job.Receipt?.Bytes ?? 0);
            size = $"{done.Length:N0} 個完成　·　{FormatSize(outputBytes)}";
        }
        else if (filtering)
        {
            var chosenCount = all.Count(x => x.Job.CanRun);
            size = $"符合搜尋 {all.Count:N0} 個　·　其中 {chosenCount:N0} 個待封存";
        }
        ToolTipService.SetToolTip(workSummary, "RAW 待處理容量依樣本估算：最高畫質約保留 55%、標準 35%、最佳容量 18%。無法處理或未達 5% 縮減時保留原檔；完成後顯示實際輸出容量。");
        overview.Text = (size.Length == 0 ? "" : size + "　｜　") + string.Join("　", counts);
        overview.Visibility = Show(all.Count > 0);
        if (!inRemote && !history && !inSettings && !inAbout)
        {
            if (ShowsSetup) workSummary.Text = "掃描會列出檔案並判斷類型。";
            else if (workspace.Result is null && batch is null)
            {
                var batchFiles = archive.Projects.SelectMany(p => p.Jobs
                    .Where(j => j.CanRun)
                    .Select(j => (Job: j, Settings: p.RunSettings ?? archive.Settings))).ToArray();
                var projectCount = archive.Projects.Count(p => p.Jobs.Any(j => j.CanRun));
                workSummary.Text = $"全部來源 · {projectCount:N0} 個專案 · 已選 {batchFiles.Length:N0} 個檔案";
                if (batchFiles.Length > 0)
                    workSummary.Text += $"　{FormatSize(batchFiles.Sum(x => x.Job.Bytes))} → 約 {FormatSize(batchFiles.Sum(x => EncodingPlan.For(x.Job, x.Settings).EstimatedBytes(x.Job, x.Settings)))}";
            }
            else workSummary.Text = "";
        }
        select.IsThreeState = true;
        var available = shown.Where(row => row.CanSelect).ToArray();
        select.IsChecked = available.Length == 0 || available.All(x => !x.Job.Enabled) ? false :
            available.All(x => x.Job.Enabled) ? true : null;
        select.IsThreeState = false;
    }

    private void UpdateDetail()
    {
        var focused = jobs.SelectedItems.OfType<JobRow>().ToArray();
        if (focused.Length == 0) detail.Text = selected is { } group
            ? group.Output is { } target ? $"來源　{group.Source}\n輸出　{target}" : $"來源　{group.Source}"
            : "選取專案或檔案以檢視路徑與處理結果。";
        else if (focused.Length > 1)
            detail.Text = $"{focused.Length:N0} 個檔案　·　{FormatSize(focused.Sum(x => x.Job.Bytes))}";
        else
        {
            var row = focused[0];
            var job = row.Job;
            var path = ArchiveFiles.Resolve(row.Project.Source, job.Relative);
            var plan = job.Specification ?? EncodingPlan.For(job, row.Project.RunSettings ?? archive.Settings).Specification;
            var output = row.Project.Output is { } root && job.Receipt is { Published: true } receipt ?
                $"\n輸出　{ArchiveFiles.Resolve(root, receipt.Relative)}　·　{FormatSize(receipt.Bytes)}" : "";
            detail.Text = $"{path}\n{job.Reason}　·　{plan}{(job.Result is null ? "" : $"\n{job.Result}")}{output}";
        }
        UpdateButtons();
    }

    private void UpdateButtons()
    {
        var canEdit = !Busy;
        clearHistory.IsEnabled = canEdit && workspace.HistoryProjects.Any();
        var hasProject = selected is not null;
        var result = workspace.Result;
        var showSetup = ShowsSetup;
        var workPage = !inRemote && !history && !inSettings && !inAbout;
        settingsPage.IsEnabled = canEdit;
        add.IsEnabled = canEdit && result is null;
        scan.Visibility = Show(workPage && showSetup && !scanning && !Busy);
        scan.IsEnabled = canEdit && archive.DraftSources.Count > 0;
        removeDraft.IsEnabled = canEdit && result is null && drafts.SelectedItem is DraftRow;
        removeDraft.Visibility = Show(drafts.SelectedItem is DraftRow && result is null);
        run.Visibility = Show(workPage && !showSetup && result is null && batch is null && !stopping);
        run.IsEnabled = canEdit && workPage && !showSetup && result is null && workspace.HasWaitingJobs;
        Label(run, archive.OfflineSource is not null || archive.Projects.Any(p => p.Output is not null && p.Jobs.Any(j => j.CanRun)) ?
            "繼續封存" : "開始封存", "\uE768");
        pause.IsEnabled = batch is not null && !stopping;
        pause.Visibility = Show(workPage && pause.IsEnabled);
        stop.IsEnabled = !stopping && (batch is not null || pendingOperation is not null);
        stop.Visibility = Show(workPage && !showSetup && stop.IsEnabled);
        stopSetup.Visibility = Show(workPage && showSetup && stop.IsEnabled);
        Label(stop, scanning ? "停止掃描" : pendingOperation is not null ? "停止作業" : "取消封存", "\uE71A");
        select.IsEnabled = canEdit && workPage && result is null && shown.Any(x => x.CanSelect);
        retry.IsEnabled = canEdit && hasProject && RetrySelection().Any();
        showOutput.IsEnabled = selected?.Output is not null;
        remove.IsEnabled = canEdit && workPage && result is null && hasProject;
        remove.Visibility = Show(!history && result is null);
        relink.IsEnabled = (canEdit || (engine.IsPaused && !stopping && !history)) &&
            selected?.Jobs.Any(x => x.State != JobState.Completed) == true;
        relinkOutput.IsEnabled = canEdit && selected?.Output is not null;
        newWork.Visibility = Show(workPage && result is not null);
        newWork.IsEnabled = canEdit;
        retryAll.Visibility = Show(workPage && result is not null && archive.Projects.Any(p =>
            p.Jobs.Any(j => j.State is JobState.Failed or JobState.Canceled)));
        retryAll.IsEnabled = canEdit;
        Label(pause, engine.IsPaused ? "繼續" : "暫停", engine.IsPaused ? "\uE768" : "\uE769");
    }

    private async Task AddSource()
    {
        var choices = await NativeWindows.PickFolders(this);
        if (choices.Length > 0) StageSources(choices);
    }

    private void StageSources(string[] paths)
    {
        if (Busy) return;
        workspace.Stage(paths);
        info.IsOpen = false;
        Refresh();
    }

    private async Task Scan()
    {
        if (Busy || archive.DraftSources.Count == 0) return;
        using var operation = new CancellationTokenSource();
        var directories = archive.DraftSources.ToArray();
        pendingOperation = operation;
        scanning = true;
        status.Text = "正在掃描與分類專案檔案";
        progressLabel.Text = "";
        progress.Visibility = Visibility.Visible;
        progress.IsIndeterminate = true;
        info.IsOpen = false;
        Refresh();
        try
        {
            var scanned = new List<Project>();
            for (var index = 0; index < directories.Length; index++)
            {
                var path = directories[index];
                var label = $"{index + 1}/{directories.Length}　{Path.GetFileName(path)}";
                progressLabel.Text = label;
                var lastCount = 0;
                var project = await Task.Run(() => scanner.Scan(path, count =>
                {
                    if (count - Volatile.Read(ref lastCount) < 32) return;
                    Volatile.Write(ref lastCount, count);
                    DispatcherQueue.TryEnqueue(() =>
                    {
                        if (pendingOperation == operation && !operation.IsCancellationRequested)
                            progressLabel.Text = $"{label}　·　已讀取 {count:N0} 個檔案";
                    });
                }, operation.Token), operation.Token);
                scanned.Add(project);
            }
            operation.Token.ThrowIfCancellationRequested();
            workspace.CommitScan(scanned);
            if (!history && !inSettings && !inAbout) selected = scanned.FirstOrDefault(p => p.Jobs.Count > 0) ?? scanned.FirstOrDefault();
            if (scanned.All(p => p.Jobs.Count == 0))
                Notice("找不到可封存的檔案", "請在側邊欄的「來源」加入其他資料夾。", InfoBarSeverity.Informational);
        }
        finally
        {
            pendingOperation = null;
            scanning = false;
            progress.IsIndeterminate = false;
            Refresh();
        }
    }

    private Task NewWork()
    {
        if (Busy) return Task.CompletedTask;
        workspace.NewWork();
        selected = null;
        search.Text = "";
        info.IsOpen = false;
        settingsSurface.Child = null;
        SetPage(false);
        return Task.CompletedTask;
    }

    private Task RetryAll()
    {
        if (Busy) return Task.CompletedTask;
        if (workspace.Result == BatchResult.Finished && archive.Projects.Any(p => p.Jobs.Any(j => j.CanRun && j.State == JobState.Failed)))
            return Start(retryFinished: true);
        foreach (var project in archive.Projects)
        {
            var failed = project.Jobs.Where(j => j.State is JobState.Failed or JobState.Canceled).ToArray();
            if (failed.Length > 0) workspace.Queue(project, failed);
        }
        SetPage(false);
        return Task.CompletedTask;
    }

    private Task RemoveProject() => selected is { } project ? RemoveProject(project) : Task.CompletedTask;

    private async Task RemoveProject(Project project)
    {
        if (project.Jobs.Any(j => j.Enabled && j.State == JobState.Waiting) &&
            await Choose("移出工作區", "此專案有等待中的檔案。已產生的結果會保留，可從轉碼紀錄重新加入。", "移出") != ContentDialogResult.Primary) return;
        workspace.ArchiveProject(project);
        selected = null;
        Refresh();
    }

    private async Task Relink()
    {
        if (selected is not { } project) return;
        var pick = await NativeWindows.PickFolder(this, "重新連接來源");
        if (pick is null) return;
        if (batch is not null) await StopRunning();
        using var operation = new CancellationTokenSource();
        pendingOperation = operation;
        status.Text = "正在重新連接來源";
        progressLabel.Text = "";
        progress.Visibility = Visibility.Visible;
        progress.IsIndeterminate = true;
        Refresh();
        try
        {
            await workspace.RelinkSource(project, pick, operation.Token);
            status.Text = "已重新連接來源";
            if (history)
            {
                var candidates = RetrySelection().Where(item => item.Project == project).Select(item => item.Job).ToArray();
                if (candidates.Length > 0 && await Choose("加入工作區", "要將選取的檔案加入等待隊列嗎？", "加入隊列") == ContentDialogResult.Primary)
                {
                    workspace.Queue(project, candidates);
                    SetPage(false);
                    selected = project;
                }
            }
        }
        finally
        {
            pendingOperation = null;
            progress.IsIndeterminate = false;
            Refresh();
        }
    }

    private async Task RelinkOutput()
    {
        if (selected is not { } project) return;
        var pick = await NativeWindows.PickFolder(this, "選擇原有封存資料夾");
        if (pick is null) return;
        workspace.RelinkOutput(project, pick);
        status.Text = "已重新連接輸出";
        Refresh();
    }

    private IEnumerable<(Project Project, Job Job)> RetrySelection()
    {
        var files = jobs.SelectedItems.OfType<JobRow>().ToArray();
        if (files.Length > 0)
            return files.Where(row => Retryable(row.Job)).Select(row => (row.Project, row.Job));
        return jobs.SelectedItems.OfType<ProjectRow>().SelectMany(row => row.Project.Jobs
            .Where(x => x.State is JobState.Failed or JobState.Canceled || (history && Retryable(x)))
            .Select(job => (row.Project, job)));
    }

    private static bool Retryable(Job job) => job.State is JobState.Failed or JobState.Canceled ||
        (job.State == JobState.Waiting && !job.Enabled);

    private Task Retry()
    {
        if (Busy) return Task.CompletedTask;
        var candidates = RetrySelection().ToArray();
        if (candidates.Length == 0) return Task.CompletedTask;
        foreach (var group in candidates.GroupBy(item => item.Project))
            workspace.Queue(group.Key, group.Select(item => item.Job));
        search.Text = "";
        SetPage(false);
        status.Text = $"已加入 {candidates.Length:N0} 個檔案，等待開始";
        Refresh();
        return Task.CompletedTask;
    }

    private Task Start() => Start(retryFinished: false);

    private async Task Start(bool retryFinished, bool remote = false)
    {
        if (Busy || (!remote && ShowsSetup) || (!retryFinished && workspace.Result is not null) || !workspace.HasWaitingJobs) return;
        var willDelete = archive.Projects.Any(p => (p.RunSettings ?? archive.Settings).DeleteOriginals &&
            p.Jobs.Any(j => j.CanRun));
        if (!remote && willDelete && await Choose("確認本批次刪除原檔",
            "只有通過驗證且成功縮小的合格檔案才會刪除來源。網路磁碟上的刪除可能無法復原。",
            "開始並允許刪除") != ContentDialogResult.Primary) return;

        using var cancellation = new CancellationTokenSource();
        batchCancel = cancellation;
        info.IsOpen = false;
        status.Text = "正在檢查來源與編碼器";
        progress.Visibility = Visibility.Visible;
        progress.IsIndeterminate = false;
        batchRemainingTime = null;
        progress.Value = 0;
        progressLabel.Text = "";
        var running = Task.Run(() => engine.Run(cancellation.Token, preserveOriginals: remote));
        archiveRunId = Guid.NewGuid();
        batch = running;
        Refresh();
        try
        {
            await running;
            if (!stopping) workspace.SetResult(BatchResult.Finished);
        }
        catch (OperationCanceledException) when (cancellation.IsCancellationRequested) { }
        catch (SourceOfflineException error)
        {
            status.Text = "素材離線，封存已暫停";
            progressLabel.Text = "";
            ShowOfflineSource(error.Message);
        }
        catch (Exception error)
        {
            status.Text = "封存已停止";
            Notice("無法完成封存", error.Message, InfoBarSeverity.Error);
        }
        finally
        {
            if (batch == running) batch = null;
            if (batchCancel == cancellation) batchCancel = null;
            if (!stopping)
            {
                if (archive.OfflineSource is not null) NativeWindows.SetProgress(this, progress.Value / 100, paused: true);
                else NativeWindows.SetProgress(this, null, paused: false);
                Refresh();
            }
        }
    }

    private void ShowOfflineSource(string message) =>
        Notice("素材離線，封存已暫停", $"{message}。請重新連線、下載雲端原檔，或重新連結來源，再按「繼續封存」。",
            InfoBarSeverity.Warning);

    private Task TogglePause()
    {
        if (batch is null) return Task.CompletedTask;
        if (engine.IsPaused)
        {
            try { engine.Resume(); }
            catch (SourceOfflineException error)
            {
                ShowOfflineSource(error.Message);
                return Task.CompletedTask;
            }
        }
        else engine.Pause();
        UpdateButtons();
        return Task.CompletedTask;
    }

    private async Task StopRunning()
    {
        if (batch is not { } running || stopping) return;
        stopping = true;
        status.Text = "正在安全停止";
        RefreshLayout();
        UpdateButtons();
        try
        {
            batchCancel?.Cancel();
            try { await running; }
            catch (OperationCanceledException) { }
            catch (Exception error) { Notice("批次停止", error.Message, InfoBarSeverity.Warning); }
            await Task.Run(engine.MarkStopped);
            status.Text = "已安全停止，待處理檔案可繼續";
        }
        finally
        {
            stopping = false;
            NativeWindows.SetProgress(this, null, paused: false);
            Refresh();
        }
    }

    private async Task Cancel()
    {
        if (pendingOperation is { } operation)
        {
            operation.Cancel();
            status.Text = "已停止目前作業";
            return;
        }
        if (batch is null) return;
        var runToCancel = batch;
        var choice = await Choose("取消批次",
            "選擇保留已完成的輸出，或移除仍與封存紀錄相符、且原始檔仍保留的本批輸出。",
            "保留已完成輸出", "移除本批輸出");
        if (choice == ContentDialogResult.None || batch != runToCancel) return;
        await CancelArchive(choice == ContentDialogResult.Secondary);
    }

    private async Task CancelArchive(bool deleteGenerated)
    {
        if (batch is null || stopping) return;
        // Keep workspace controls locked from the stop request through cleanup.
        var running = batch;
        stopping = true;
        Refresh();
        try
        {
            batchCancel?.Cancel();
            try { await running; }
            catch (OperationCanceledException) { }
            catch (Exception error) { Notice("批次停止", error.Message, InfoBarSeverity.Warning); }
            await Task.Run(engine.MarkStopped);
            await Task.Run(() => engine.CancelBatch(deleteGenerated, CancellationToken.None));
            workspace.SetResult(BatchResult.Canceled);
            status.Text = "批次已取消";
            NativeWindows.SetProgress(this, null, paused: false);
            progress.Visibility = Visibility.Collapsed;
            progressLabel.Text = "";
        }
        finally
        {
            stopping = false;
            Refresh();
        }
    }

    private async void OnClosing(AppWindow sender, AppWindowClosingEventArgs args)
    {
        if (closeReady || (!Busy && batch is null)) return;
        args.Cancel = true;
        if (closing) return;
        closing = true;
        try
        {
            pendingOperation?.Cancel();
            await StopRunning();
            while (pendingOperation is not null || firstLoad || stopping) await Task.Delay(50);
            closeReady = true;
            Close();
        }
        catch (Exception error)
        {
            closing = false;
            Notice("無法安全關閉", error.Message, InfoBarSeverity.Error);
        }
    }

    private string? batchRemainingTime;

    private void ProgressChanged(BatchProgress update)
    {
        if (batch is null || stopping) return;
        progress.Value = update.Fraction * 100;
        progress.Visibility = Visibility.Visible;
        var left = update.Remaining.TotalHours >= 1 ? $"{(int)update.Remaining.TotalHours} 小時 {update.Remaining.Minutes} 分" :
            $"{update.Remaining.Minutes} 分 {update.Remaining.Seconds} 秒";
        batchRemainingTime = $"預估剩餘 {left}";
        progressLabel.Text = engine.IsPaused ? $"{update.Fraction:P0}　·　已暫停" :
            $"{update.Fraction:P0}　·　{batchRemainingTime}　·　{update.Active} 個處理中";
        status.Text = update.Message;
        NativeWindows.SetProgress(this, update.Fraction, engine.IsPaused);
        if ((DateTime.UtcNow - lastRefresh).TotalSeconds < 1) return;
        lastRefresh = DateTime.UtcNow;
        foreach (var row in shown) row.Changed();
        UpdateDetail();
    }

    private Task<ContentDialogResult> Choose(string title, string text, string primary, string? secondary = null) =>
        new ContentDialog
        {
            XamlRoot = root.XamlRoot, Title = title, Content = Text(text, 14, wrap: true),
            PrimaryButtonText = primary, SecondaryButtonText = secondary ?? "", CloseButtonText = "返回",
            DefaultButton = ContentDialogButton.Close
        }.ShowAsync().AsTask();

    private static string FormatSize(long bytes) => bytes switch
    {
        < 1024 => $"{bytes:N0} B",
        < 1024L * 1024 => $"{bytes / 1024.0:N1} KB",
        < 1024L * 1024 * 1024 => $"{bytes / 1_048_576.0:N1} MB",
        _ => $"{bytes / 1_073_741_824.0:N2} GB"
    };
}
