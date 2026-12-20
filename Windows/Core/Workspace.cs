namespace VideoArchive;

public sealed class Workspace(Archive archive, ArchiveStore store, ArchiveEngine engine)
{
    public BatchResult? Result => archive.Result ?? InferResult();
    public bool HasWaitingJobs => archive.Projects.Any(p => p.Jobs.Any(j => j.CanRun));

    public void Stage(IEnumerable<string> paths)
    {
        if (Result is not null) throw new InvalidOperationException("請先開啟新工作");
        var added = archive.DraftSources.Concat(paths.Select(ArchiveFiles.Normalize))
            .Distinct(ArchiveFiles.PathComparer).ToArray();
        var roots = added.Where(path => !added.Any(other => !ArchiveFiles.PathComparer.Equals(other, path) &&
            ArchiveFiles.Inside(other, path)) &&
            !archive.Projects.Any(project => ArchiveFiles.Inside(project.Source, path))).ToList();
        foreach (var root in roots) ValidateSource(root);
        var previous = archive.DraftSources;
        archive.DraftSources = roots;
        Save(() => archive.DraftSources = previous);
    }

    public void RemoveDraft(string? path)
    {
        var previous = archive.DraftSources;
        archive.DraftSources = path is null ? [] : previous.Where(x => !ArchiveFiles.PathComparer.Equals(x, path)).ToList();
        Save(() => archive.DraftSources = previous);
    }

    public void CommitScan(IReadOnlyList<Project> scanned)
    {
        if (!archive.DraftSources.ToHashSet(ArchiveFiles.PathComparer).SetEquals(scanned.Select(p => p.Source)) ||
            archive.DraftSources.Count != scanned.Count)
            throw new IOException("來源清單已變更，請重新確認");
        var previousProjects = archive.Projects;
        var previousDraft = archive.DraftSources;
        var combined = new List<Project>(previousProjects);
        foreach (var project in scanned) AddTo(combined, project);
        archive.Projects = combined;
        archive.DraftSources = [];
        Save(() =>
        {
            archive.Projects = previousProjects;
            archive.DraftSources = previousDraft;
        });
    }

    public void Add(Project project)
    {
        var previous = archive.Projects;
        var next = new List<Project>(previous);
        AddTo(next, project);
        archive.Projects = next;
        Save(() => archive.Projects = previous);
    }

    private void AddTo(List<Project> projects, Project project)
    {
        if (projects.Any(x => ArchiveFiles.Inside(x.Source, project.Source)))
            throw new IOException("該來源已加入，或已被目前專案涵蓋");
        ValidateSource(project.Source);
        projects.RemoveAll(x => ArchiveFiles.Inside(project.Source, x.Source));
        projects.Add(project);
    }

    private void ValidateSource(string path)
    {
        if (archive.Projects.Any(project => project.Output is not null &&
            !ArchiveFiles.PathComparer.Equals(path, project.Source) && ArchiveFiles.Inside(path, project.Source)))
            throw new IOException("子資料夾已有封存進度，請分開保留專案");
        if (archive.Projects.Concat(archive.History).Any(x => x.Output is not null && ArchiveFiles.Inside(path, x.Output)))
            throw new IOException("選取的來源包含本工具已建立的封存資料夾");
    }

    public void ArchiveProject(Project project)
    {
        var previousProjects = archive.Projects;
        var previousHistory = archive.History;
        archive.Projects = previousProjects.Where(p => p != project).ToList();
        archive.History = HasRecord(project) ? [project, .. previousHistory.Where(p => p.Id != project.Id)] : previousHistory;
        Save(() =>
        {
            archive.Projects = previousProjects;
            archive.History = previousHistory;
        });
    }

    public void SetResult(BatchResult result)
    {
        var previous = archive.Result;
        var previousOfflineSource = archive.OfflineSource;
        archive.Result = result;
        archive.OfflineSource = null;
        Save(() =>
        {
            archive.Result = previous;
            archive.OfflineSource = previousOfflineSource;
        });
    }

    public IEnumerable<Project> HistoryProjects => archive.History
        .Concat(archive.Projects.Where(p => p.Updated is not null))
        .DistinctBy(p => p.Id)
        .Where(p => p.HiddenHistoryRevision != (p.Updated ?? DateTimeOffset.MinValue));

    // Keep ownership records for output validation even when the history view is cleared.
    public void ClearHistory()
    {
        var records = HistoryProjects.Select(p => (Project: p, Before: p.HiddenHistoryRevision)).ToArray();
        foreach (var (project, _) in records)
            project.HiddenHistoryRevision = project.Updated ?? DateTimeOffset.MinValue;
        Save(() =>
        {
            foreach (var (project, before) in records) project.HiddenHistoryRevision = before;
        });
    }

    public void NewWork()
    {
        if (Result is null) throw new InvalidOperationException("目前工作還沒有結束");
        ClearQueue();
    }

    public void ClearQueue()
    {
        var previousProjects = archive.Projects;
        var previousHistory = archive.History;
        var previousDraft = archive.DraftSources;
        var previousResult = archive.Result;
        var previousOfflineSource = archive.OfflineSource;
        archive.History = previousProjects.Where(HasRecord).Concat(previousHistory).DistinctBy(p => p.Id).ToList();
        archive.Projects = [];
        archive.DraftSources = [];
        archive.Result = null;
        archive.OfflineSource = null;
        Save(() =>
        {
            archive.Projects = previousProjects;
            archive.History = previousHistory;
            archive.DraftSources = previousDraft;
            archive.Result = previousResult;
            archive.OfflineSource = previousOfflineSource;
        });
    }

    private BatchResult? InferResult()
    {
        if (archive.OfflineSource is not null ||
            archive.Projects.Any(p => p.Jobs.Any(job => job.Enabled && job.State == JobState.Waiting)) ||
            !archive.Projects.Any(HasRecord)) return null;
        return archive.Projects.Any(p => p.Jobs.Any(job => job.State == JobState.Canceled)) ?
            BatchResult.Canceled : BatchResult.Finished;
    }

    private static bool HasRecord(Project project) => project.Updated is not null || project.Output is not null ||
        project.Jobs.Any(job => job.State != JobState.Waiting);

    private void Save(Action rollback)
    {
        try { store.Save(archive); }
        catch { rollback(); throw; }
    }

    public void Queue(Project project, IEnumerable<Job> items)
    {
        var retry = items.Where(x => x.State != JobState.Completed).Distinct().ToArray();
        if (retry.Length == 0) throw new IOException("請選取可加入隊列的項目");
        if (!archive.Projects.Contains(project) && Result is not null) NewWork();
        if (!archive.Projects.Contains(project))
        {
            if (archive.Projects.Any(other => ArchiveFiles.Inside(other.Source, project.Source) ||
                ArchiveFiles.Inside(project.Source, other.Source)))
                throw new IOException("工作區已存在重疊的專案");
            var selected = retry.Select(x => x.Id).ToHashSet();
            foreach (var job in project.Jobs.Where(job => job.State != JobState.Completed))
                job.Enabled = selected.Contains(job.Id);
            archive.History.Remove(project);
            archive.Projects.Add(project);
        }
        RequeueCurrent(retry);
    }

    public void SelectQueue(IEnumerable<Job> items, bool selected)
    {
        var previous = items.Select(job => (Job: job, Enabled: job.Enabled)).ToArray();
        foreach (var item in previous) item.Job.Enabled = selected;
        Save(() =>
        {
            foreach (var item in previous) item.Job.Enabled = item.Enabled;
        });
    }

    public void RequeueCurrent(IEnumerable<Job> items)
    {
        var previous = items.Select(job => (Job: job, job.State, job.Enabled, job.Progress, job.Receipt, job.Result)).ToArray();
        if (previous.Length == 0) throw new IOException("沒有可重新加入隊列的檔案。");
        var result = archive.Result;
        foreach (var item in previous) ResetForQueue(item.Job);
        archive.Result = null;
        Save(() =>
        {
            archive.Result = result;
            foreach (var item in previous)
                (item.Job.State, item.Job.Enabled, item.Job.Progress, item.Job.Receipt, item.Job.Result) =
                    (item.State, item.Enabled, item.Progress, item.Receipt, item.Result);
        });
    }

    private static void ResetForQueue(Job job)
    {
        job.State = JobState.Waiting;
        job.Enabled = true;
        job.Progress = 0;
        job.Receipt = null;
        job.Result = null;
    }

    public async Task RelinkSource(Project project, string selected, CancellationToken token)
    {
        var root = ArchiveFiles.Normalize(selected);
        var jobs = project.Jobs.Where(x => x.State != JobState.Completed).ToArray();
        if (jobs.Length == 0) throw new IOException("此專案沒有待處理檔案");
        var candidate = await Task.Run(() => ResolveSource(project, jobs, root, token), token);
        if (archive.Projects.Any(other => other != project && (ArchiveFiles.Inside(other.Source, candidate) ||
            ArchiveFiles.Inside(candidate, other.Source))))
            throw new IOException("新的來源與工作區專案重疊");
        if (candidate == project.Source) return;
        if (project.Output is not null && ArchiveFiles.Inside(candidate, project.Output))
            throw new IOException("新來源包含既有封存資料夾");
        foreach (var job in jobs)
        {
            var path = ArchiveFiles.Resolve(candidate, job.Relative);
            ArchiveFiles.RequireLocalTree(path);
            var info = new FileInfo(path);
            if (!info.Exists || info.Length != job.Bytes) throw new IOException($"來源檔變更：{path}");
        }

        project.Source = candidate;
        foreach (var job in jobs)
            job.SourceWriteTimeUtc = File.GetLastWriteTimeUtc(ArchiveFiles.Resolve(candidate, job.Relative));
        store.Save(archive);
    }

    public void RelinkOutput(Project project, string folder) => engine.RelinkOutput(project, folder);

    private static string ResolveSource(Project project, Job[] jobs, string selected, CancellationToken token)
    {
        ArchiveFiles.RequireLocalTree(selected);
        bool Matches(string candidate) => jobs.All(job =>
        {
            token.ThrowIfCancellationRequested();
            var path = ArchiveFiles.Resolve(candidate, job.Relative);
            ArchiveFiles.RequireLocalTree(path);
            var file = new FileInfo(path);
            return file.Exists && file.Length == job.Bytes;
        });

        if (Matches(selected)) return selected;
        var oldRoot = Path.GetPathRoot(project.Source);
        if (oldRoot is not null && !oldRoot.Equals(project.Source, ArchiveFiles.PathComparison))
        {
            var sameStructure = ArchiveFiles.Resolve(selected, Path.GetRelativePath(oldRoot, project.Source));
            if (Matches(sameStructure)) return sameStructure;
        }

        var anchor = jobs.MaxBy(job => job.Bytes)!;
        var anchorName = Path.GetFileName(anchor.Relative);
        var segments = anchor.Relative.Split(Path.DirectorySeparatorChar);
        var matches = new HashSet<string>(ArchiveFiles.PathComparer);
        var scanned = 0;
        foreach (var path in ArchiveFiles.Enumerate(selected, token))
        {
            if (++scanned > 100_000) throw new IOException("搜尋範圍過大，請選擇靠近來源媒體的資料夾");
            if (!Path.GetFileName(path).Equals(anchorName, ArchiveFiles.PathComparison) || new FileInfo(path).Length != anchor.Bytes)
                continue;
            string? candidate = path;
            foreach (var _ in segments)
                if (candidate is not null) candidate = Path.GetDirectoryName(candidate);
            if (candidate is null || !ArchiveFiles.Inside(selected, candidate) || !Matches(candidate)) continue;
            matches.Add(candidate);
            if (matches.Count > 1) throw new IOException("有多個符合的資料夾，請直接選取正確的專案");
        }
        return matches.SingleOrDefault() ?? throw new IOException("找不到所有相對路徑與容量均相符的專案");
    }
}
