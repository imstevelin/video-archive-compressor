using System.Collections.Concurrent;
using System.Diagnostics;
using System.Security.Cryptography;

namespace VideoArchive;

public sealed record BatchProgress(double Fraction, TimeSpan Remaining, int Active, int Total, string Message);

public sealed class ArchiveEngine(Archive archive, ArchiveStore store, MediaTools media)
{
    private const string OwnerFile = ".video-archive-owner";
    private const string ReportFile = "媒體專案壓縮報告.json";
    private readonly object gate = new();
    private readonly RunControl control = new();
    private readonly Stopwatch elapsed = new();
    private Dictionary<Guid, (Job Job, double Weight)> workload = [];
    private readonly HashSet<string> reserved = new(ArchiveFiles.PathComparer);
    private readonly HashSet<Guid> createdRoots = [];
    private readonly Dictionary<Guid, byte[]> reportHashes = [];
    private HashSet<Guid> runJobs = [];
    private BatchTiming timing = new();
    private int active;
    private long lastProgress;
    private bool isRunning;
    public event Action<BatchProgress>? Progress;

    public bool IsPaused => control.IsPaused;
    public bool IsRunning { get { lock (gate) return isRunning; } }

    public void Recover(Project project)
    {
        if (project.MovingTo is { } move)
        {
            if (Owns(move, project.Id)) project.Output = move;
            project.MovingTo = null;
        }
        if (project.Output is not { } output || !Owns(output, project.Id)) return;

        foreach (var job in project.Jobs.Where(job => job.Receipt is { Published: false }))
        {
            var receipt = job.Receipt!;
            var final = ArchiveFiles.Resolve(output, receipt.Relative);
            var partial = Partial(final, job.Id);
            if (!File.Exists(partial) && File.Exists(final) &&
                Matches(final, receipt, CancellationToken.None).GetAwaiter().GetResult())
            {
                job.State = JobState.Completed;
                job.Receipt = receipt with { Published = true };
                job.Result = receipt.Compressed ? "已驗證並壓縮" : "已封存原檔";
            }
            else job.Receipt = null;
        }

        foreach (var job in project.Jobs.Where(job => job.State != JobState.Completed))
            CleanupJob(output, job);
    }

    public async Task Run(CancellationToken userToken, bool preserveOriginals = false)
    {
        lock (gate)
        {
            if (isRunning) throw new InvalidOperationException("已有批次正在處理");
            control.Resume();
            workload.Clear();
            runJobs.Clear();
            createdRoots.Clear();
            reportHashes.Clear();
            isRunning = true;
        }

        using var cancellation = CancellationTokenSource.CreateLinkedTokenSource(userToken);
        using var monitorCancellation = new CancellationTokenSource();
        var token = cancellation.Token;
        var sources = new ConcurrentDictionary<Job, string>();
        SourceOfflineException? offline = null;

        void Interrupt(SourceOfflineException reason)
        {
            if (Interlocked.CompareExchange(ref offline, reason, null) is null)
                cancellation.Cancel();
        }

        var monitor = MonitorSources(sources, Interrupt, monitorCancellation.Token);
        try
        {
            var work = archive.Projects.Select(project => (Project: project,
                Jobs: project.Jobs.Where(job => job.CanRun).ToArray()))
                .Where(item => item.Jobs.Length > 0).ToArray();
            runJobs = work.SelectMany(item => item.Jobs).Select(job => job.Id).ToHashSet();
            if (work.Length == 0) throw new IOException("請先勾選等待處理的檔案");
            archive.Result = null;
            reserved.Clear();
            await control.Wait(token);
            foreach (var (project, jobs) in work)
            {
                try { Recover(project); }
                catch (IOException)
                {
                    CheckSourcesAvailable(project, jobs);
                    throw;
                }
                foreach (var job in jobs.Where(job => job.State == JobState.Failed))
                {
                    job.State = JobState.Waiting;
                    job.Progress = 0;
                    job.Result = null;
                }
            }
            foreach (var (project, jobs) in work)
                foreach (var job in jobs.Where(job => job.State == JobState.Waiting))
                    CheckSource(project, job);
            var videoEncoders = work.SelectMany(item => item.Jobs
                .Where(ArchiveFormats.IsVideo)
                .Where(job => ArchiveFormats.Rule(job, item.Project.RunSettings ?? archive.Settings)?.Action != FormatAction.Copy)
                .Select(job => ArchiveFormats.VideoSettings(job, item.Project.RunSettings ?? archive.Settings).Encoder))
                .Distinct().ToArray();
            if (videoEncoders.Length > 0) await CheckEncoders(videoEncoders, token);
            foreach (var (project, jobs) in work)
            {
                var settings = project.RunSettings ?? archive.Settings;
                var parent = OutputParent(project, settings);
                ArchiveFiles.RequireLocalTree(parent);
                if (!Directory.Exists(parent)) throw new DirectoryNotFoundException($"輸出位置未連線：{parent}");
                if (archive.Projects.Concat(archive.History).Any(item => ArchiveFiles.Inside(item.Source, parent)))
                    throw new IOException($"輸出位置不得位於已加入的來源專案內：{parent}");
                if (project.Output is { } old)
                {
                    if (!Owns(old, project.Id))
                        throw new IOException($"原輸出資料夾未連線或已搬移：{old}");
                    foreach (var done in project.Jobs.Where(j => j.State == JobState.Completed && j.Receipt is not null))
                    {
                        var published = ArchiveFiles.Resolve(old, done.Receipt!.Relative);
                        ArchiveFiles.RequireLocalTree(published);
                        var info = new FileInfo(published);
                        if (!info.Exists || info.Length != done.Receipt.Bytes)
                            throw new IOException($"封存輸出遺失或容量已變更：{published}");
                    }
                }
            }
            archive.OfflineSource = null;
            store.Save(archive);
            lock (gate)
            {
                timing = new();
                foreach (var (project, jobs) in work)
                {
                    var settings = project.RunSettings ?? archive.Settings;
                    var network = ArchiveFiles.IsNetwork(project.Source) || ArchiveFiles.IsNetwork(OutputParent(project, settings));
                    var lanes = Parallelism(jobs, settings);
                    foreach (var job in jobs)
                    {
                        if (job.State == JobState.Waiting) job.Progress = 0;
                        var plan = EncodingPlan.For(job, settings);
                        var weight = plan.Work(job, settings, network);
                        workload[job.Id] = (job, weight);
                        var kind = plan.RawImage ? "raw" : plan.StillImage ? "image" : plan.Codec ?? "copy";
                        timing.Add(job, project.Id, lanes, kind, weight);
                    }
                }
            }
            active = 0;
            lock (gate)
            {
                elapsed.Reset();
                if (!control.IsPaused) elapsed.Start();
            }
            PublishProgress("正在處理封存", force: true);

            foreach (var (project, jobs) in work)
            {
                token.ThrowIfCancellationRequested();
                await control.Wait(token);
                var settings = project.RunSettings ??= archive.Settings;
                if (preserveOriginals && settings.DeleteOriginals) settings = settings with { DeleteOriginals = false };
                try { PrepareRoot(project, settings); }
                catch (IOException)
                {
                    CheckSourcesAvailable(project, jobs);
                    throw;
                }
                var output = project.Output!;
                await Parallel.ForEachAsync(jobs.Where(x => x.State == JobState.Waiting),
                    new ParallelOptions { MaxDegreeOfParallelism = Parallelism(jobs, settings), CancellationToken = token },
                    async (job, workerToken) =>
                    {
                        lock (gate) timing.Start(job, elapsed.Elapsed.TotalSeconds);
                        Interlocked.Increment(ref active);
                        try
                        {
                            sources[job] = ArchiveFiles.Resolve(project.Source, job.Relative);
                            await ProcessJob(project, output, job, settings, workerToken);
                        }
                        catch (SourceOfflineException error) { Interrupt(error); }
                        finally
                        {
                            lock (gate) timing.Finish(job, elapsed.Elapsed.TotalSeconds);
                            sources.TryRemove(job, out _);
                            Interlocked.Decrement(ref active);
                        }
                    });
                await control.Wait(token);
                UpdateProject(project);
            }

            PublishProgress("本批處理結束", force: true);
        }
        catch (Exception error) when (error is SourceOfflineException ||
            (error is OperationCanceledException && offline is not null && !userToken.IsCancellationRequested))
        {
            var pause = error as SourceOfflineException ?? offline!;
            archive.OfflineSource = pause.Message;
            foreach (var item in workload.Values.Where(item => item.Job.State == JobState.Waiting))
                item.Job.Progress = 0;
            // Keep the journal and any published receipts even when the source or its volume is absent.
            store.Save(archive);
            throw pause;
        }
        finally
        {
            monitorCancellation.Cancel();
            await monitor;
            elapsed.Stop();
            lock (gate) isRunning = false;
        }
    }

    private async Task MonitorSources(ConcurrentDictionary<Job, string> sources,
        Action<SourceOfflineException> interrupt, CancellationToken token)
    {
        using var timer = new PeriodicTimer(TimeSpan.FromSeconds(1));
        try
        {
            while (await timer.WaitForNextTickAsync(token))
            {
                foreach (var (job, path) in sources)
                {
                    if (job.State != JobState.Waiting || !SourceAvailability.IsOffline(path)) continue;
                    bool stillActive;
                    lock (gate) stillActive = job.State == JobState.Waiting && sources.ContainsKey(job);
                    if (stillActive)
                    {
                        interrupt(new SourceOfflineException(path));
                        return;
                    }
                }
            }
        }
        catch (OperationCanceledException) when (token.IsCancellationRequested) { }
    }

    public void Pause()
    {
        lock (gate)
        {
            control.Pause();
            elapsed.Stop();
            PublishProgress("已暫停", force: true);
        }
    }

    public void Resume()
    {
        lock (gate)
        {
            foreach (var project in archive.Projects.Where(p => p.RunSettings is not null))
                foreach (var job in project.Jobs.Where(x => workload.ContainsKey(x.Id) && x.State == JobState.Waiting))
                    CheckSource(project, job, verifyTimestamp: false);
            control.Resume();
            elapsed.Start();
            PublishProgress("正在處理封存", force: true);
        }
    }

    public void MarkStopped()
    {
        control.Resume();
        foreach (var project in archive.Projects.Where(p => p.Output is not null &&
            p.Jobs.Any(j => j.Enabled && j.State == JobState.Waiting)))
            if (Owns(project.Output!, project.Id)) UpdateProject(project, ArchiveState.Paused);
    }

    public async Task CancelBatch(bool deleteOutputs, CancellationToken token)
    {
        foreach (var project in archive.Projects.Where(p => p.Jobs.Any(j => runJobs.Contains(j.Id))))
        {
            if (deleteOutputs && project.Output is { } root && !Owns(root, project.Id))
                throw new IOException($"輸出資料夾未連線，無法移除本批檔案：{root}");
            foreach (var job in project.Jobs.Where(j => runJobs.Contains(j.Id)))
            {
                token.ThrowIfCancellationRequested();
                if (job.State is JobState.Waiting or JobState.Failed)
                {
                    job.State = JobState.Canceled;
                    job.Result = "已取消";
                }
                if (!deleteOutputs || job.Receipt is not { Published: true } receipt ||
                    project.Output is not { } output || job.OriginalDeleted) continue;
                var path = ArchiveFiles.Resolve(output, receipt.Relative);
                if (await Matches(path, receipt, token))
                {
                    File.Delete(path);
                    job.State = JobState.Canceled;
                    job.Receipt = null;
                    job.Result = "已取消，已移除封存輸出";
                }
            }
            if (project.Output is not null && Owns(project.Output, project.Id))
            {
                if (deleteOutputs && createdRoots.Contains(project.Id) && RemoveEmptyBatchRoot(project)) continue;
                UpdateProject(project, ArchiveState.Canceled);
            }
        }
        store.Save(archive);
    }

    private bool RemoveEmptyBatchRoot(Project project)
    {
        var root = project.Output!;
        if (project.Jobs.Any(job => job.Receipt is not null)) return false;
        foreach (var job in project.Jobs.Where(job => runJobs.Contains(job.Id)))
        {
            var dir = Path.GetDirectoryName(ArchiveFiles.Resolve(root, job.Relative));
            while (dir is not null && !ArchiveFiles.PathComparer.Equals(dir, root) && ArchiveFiles.Inside(root, dir))
            {
                ArchiveFiles.RequireLocalTree(dir);
                TryRemoveDirectory(dir);
                dir = Path.GetDirectoryName(dir);
            }
        }
        var marker = Path.Combine(root, OwnerFile);
        var report = project.Report is null ? null : ArchiveFiles.Resolve(root, project.Report);
        if (Directory.EnumerateFileSystemEntries(root).Any(path => path != marker && path != report)) return false;
        if (report is not null && File.Exists(report))
        {
            ArchiveFiles.RequireLocalTree(report);
            if (!reportHashes.TryGetValue(project.Id, out var hash) ||
                !SHA256.HashData(File.ReadAllBytes(report)).SequenceEqual(hash))
                throw new IOException($"報告已變更，保留輸出資料夾：{root}");
            File.Delete(report);
        }
        File.Delete(marker);
        try { Directory.Delete(root, recursive: false); }
        catch
        {
            using var writer = new StreamWriter(new FileStream(marker, FileMode.CreateNew));
            writer.Write(project.Id.ToString("N"));
            throw;
        }
        project.Output = project.Report = null;
        return true;
    }

    public void RelinkOutput(Project project, string selected)
    {
        var root = ArchiveFiles.Normalize(selected);
        if (!Owns(root, project.Id))
            throw new IOException("這個資料夾沒有此批次的封存識別，請選擇原本的輸出專案資料夾");
        project.Output = root;
        project.MovingTo = null;
        project.OutputParent = Path.GetDirectoryName(root);
        store.Save(archive);
    }

    private async Task CheckEncoders(IEnumerable<Encoder> selectedEncoders, CancellationToken token)
    {
        var encoders = await media.EncoderList(token);
        var names = encoders.Split('\n').Select(line => line.Split(' ', StringSplitOptions.RemoveEmptyEntries))
            .Where(fields => fields.Length >= 2).Select(fields => fields[1]).ToHashSet(StringComparer.Ordinal);
        foreach (var encoder in selectedEncoders)
        {
            var name = EncodingPlan.EncoderNames[(int)encoder];
            if (!names.Contains(name)) throw new IOException($"FFmpeg 缺少所選編碼器：{name}");
            if (!EncodingPlan.IsHardware(encoder)) continue;
            // Probe the installed GPU and driver, not merely the encoder compiled into FFmpeg.
            try
            {
                await media.Analyze(["-v", "error", "-nostdin", "-f", "lavfi", "-i", "color=s=128x128:r=24",
                    "-frames:v", "1", "-c:v", name, "-pix_fmt", "nv12", "-f", "null", "-"], token);
            }
            catch (MediaToolException error)
            {
                throw new IOException($"硬體編碼 {name} 無法啟動。請檢查顯示卡及驅動程式，或選擇軟體編碼。\n{Scanner.Abbreviate(error.Message)}", error);
            }
        }
    }

    private async Task ProcessJob(Project project, string output, Job job, Settings settings, CancellationToken token)
    {
        var plan = EncodingPlan.For(job, settings);
        var original = ArchiveFiles.Resolve(project.Source, job.Relative);
        string? stageDirectory = null;
        string? temporary = null;
        try
        {
            await control.Wait(token);
            CheckSource(project, job);
            string? fallback = null;
            if (plan.Transcodes)
            {
                var compressedRelative = ProposedCompressedName(job, plan);
                var final = ReservePath(output, compressedRelative);
                temporary = Partial(final, job.Id);
                var useStage = settings.StageNetwork && ArchiveFiles.IsNetwork(output);
                var encodeTo = temporary;
                if (useStage)
                {
                    stageDirectory = Path.Combine(store.DirectoryPath, "staging", job.Id.ToString("N"));
                    ArchiveFiles.RequireLocalTree(stageDirectory);
                    Directory.CreateDirectory(stageDirectory);
                    ArchiveFiles.RequireFreeSpace(stageDirectory, Math.Max((plan.RawImage ? job.Bytes : plan.EstimatedBytes(job, settings)) * 2, 16 * 1024 * 1024));
                    encodeTo = Path.Combine(stageDirectory, "output." + plan.Extension);
                    File.Delete(encodeTo);
                }

                try
                {
                    if (plan.RawImage)
                        await RawImageArchive.Compress(media, original, encodeTo, settings.Recipe, token, control, plan.RawDistance, plan.RawEffort);
                    else
                    {
                        if (job.Role == Role.Image) ImageArchive.CheckSource(original, plan.Codec!);
                        await media.Encode(plan.Arguments(original, encodeTo), job.Media.Duration,
                            fraction => FileProgress(job, fraction * .78), token, control, settings.LowPriority);
                    }
                    await control.Wait(token);
                    if (plan.Codec == "mjpeg") ImageArchive.PreserveJpegMetadata(original, encodeTo);
                    await plan.Validate(media, job, settings, original, encodeTo, token, control);
                    if (plan.RawImage && !RawImageArchive.MeetsSavings(job.Bytes, new FileInfo(encodeTo).Length))
                        throw new MediaToolException("容量無改善：RAW 輸出未至少縮小 5%，保留原檔封存");
                    if (new FileInfo(encodeTo).Length >= job.Bytes)
                        throw new MediaToolException("輸出容量未縮小");
                    FileProgress(job, .84);
                    string hash;
                    if (useStage)
                    {
                        var bytes = new FileInfo(encodeTo).Length;
                        ArchiveFiles.RequireFreeSpace(Path.GetDirectoryName(temporary)!, bytes);
                        var sourceHash = await Copy(encodeTo, temporary, bytes, value => FileProgress(job, .84 + value * .09), token);
                        hash = await ArchiveFiles.Hash(temporary, token, control);
                        if (hash != sourceHash) throw new IOException("NAS 回寫驗證失敗");
                    }
                    else hash = await ArchiveFiles.Hash(temporary, token, control);
                    CheckSource(project, job);
                    var receipt = new Receipt(Path.GetRelativePath(output, final), new FileInfo(temporary).Length, hash, true);
                    await Publish(project, job, temporary, final, receipt, plan.Specification, "已驗證並壓縮", token);
                    if (settings.DeleteOriginals && SourceCanBeDeleted(job)) DeleteOriginal(project, job);
                    return;
                }
                catch (Exception error) when (error is MediaToolException or EndOfStreamException)
                {
                    if (SourceAvailability.IsOffline(original)) throw new SourceOfflineException(original, error);
                    fallback = Scanner.Abbreviate(error.Message);
                    lock (gate) reserved.Remove(final);
                    File.Delete(temporary);
                    temporary = null;
                }
            }

            var copy = ReservePath(output, job.Relative);
            temporary = Partial(copy, job.Id);
            ArchiveFiles.RequireFreeSpace(Path.GetDirectoryName(copy)!, job.Bytes);
            var originalHash = await Copy(original, temporary, job.Bytes, value => FileProgress(job, value * .9), token, fromSource: true);
            if (await ArchiveFiles.Hash(temporary, token, control) != originalHash)
                throw new IOException("複製後的檔案內容與原檔不同");
            CheckSource(project, job);
            await Publish(project, job, temporary, copy,
                new Receipt(Path.GetRelativePath(output, copy), job.Bytes, originalHash, false),
                plan.RawImage ? "RAW 原檔封存，未計為壓縮成功" : plan.Specification, fallback is null ? "已封存原檔" : $"已封存原檔：{fallback}", token);
        }
        catch (OperationCanceledException) when (token.IsCancellationRequested) { throw; }
        catch (SourceOfflineException) { throw; }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or System.Text.Json.JsonException)
        {
            if (job.State != JobState.Completed && SourceAvailability.IsOffline(original))
                throw new SourceOfflineException(original, error);
            lock (gate)
            {
                if (job.State != JobState.Completed)
                {
                    job.State = JobState.Failed;
                    job.Receipt = null;
                }
                job.Result = Scanner.Abbreviate(error.Message);
                job.Specification = plan.Specification;
                project.Updated = DateTimeOffset.Now;
                store.Save(archive);
            }
        }
        finally
        {
            if (temporary is not null) TryDelete(temporary);
            if (stageDirectory is not null)
            {
                TryDelete(Path.Combine(stageDirectory, "output." + plan.Extension));
                TryRemoveDirectory(stageDirectory);
            }
            PublishProgress(Path.GetFileName(job.Relative));
        }
    }

    private async Task Publish(Project project, Job job, string temporary, string final, Receipt receipt, string plan,
        string result, CancellationToken token)
    {
        while (true)
        {
            await control.Wait(token);
            lock (gate)
            {
                if (control.IsPaused) continue;
                token.ThrowIfCancellationRequested();
                ArchiveFiles.RequireLocalTree(final);
                if (File.Exists(final) || Directory.Exists(final)) throw new IOException($"目的地已有同名檔案：{final}");
                job.Receipt = receipt;
                job.Specification = plan;
                store.Save(archive);
                File.Move(temporary, final, overwrite: false);
                job.State = JobState.Completed;
                job.Result = result;
                job.Receipt = receipt with { Published = true };
                job.Progress = 1;
                project.Updated = DateTimeOffset.Now;
                store.Save(archive);
                return;
            }
        }
    }

    private void DeleteOriginal(Project project, Job job)
    {
        try
        {
            lock (gate)
            {
                if (control.IsPaused) return;
                CheckSource(project, job);
                var source = ArchiveFiles.Resolve(project.Source, job.Relative);
                File.Delete(source);
                job.OriginalDeleted = true;
                job.Result += "；已刪除來源";
                store.Save(archive);
            }
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException)
        {
            lock (gate)
            {
                job.Result += $"；刪除來源失敗：{Scanner.Abbreviate(error.Message)}";
                store.Save(archive);
            }
        }
    }

    private static bool SourceCanBeDeleted(Job job) => job.Role is Role.Video or Role.Finished or Role.AudioMaster;

    private async Task<string> Copy(string from, string to, long bytes, Action<double> progress, CancellationToken token, bool fromSource = false)
    {
        const int bufferSize = 1024 * 1024;
        FileStream source;
        try { source = new FileStream(from, FileMode.Open, FileAccess.Read, FileShare.Read, bufferSize, useAsync: true); }
        catch (IOException error) when (fromSource && SourceAvailability.IsOfflineError(error))
        {
            throw new SourceOfflineException(from, error);
        }
        await using var input = source;
        await using var output = new FileStream(to, FileMode.CreateNew, FileAccess.Write, FileShare.None, bufferSize, useAsync: true);
        using var hash = IncrementalHash.CreateHash(HashAlgorithmName.SHA256);
        byte[] buffer = new byte[bufferSize];
        long total = 0;
        while (true)
        {
            await control.Wait(token);
            int read;
            try { read = await input.ReadAsync(buffer, token); }
            catch (IOException error) when (fromSource && SourceAvailability.IsOfflineError(error))
            {
                throw new SourceOfflineException(from, error);
            }
            if (read == 0) break;
            await output.WriteAsync(buffer.AsMemory(0, read), token);
            hash.AppendData(buffer, 0, read);
            total += read;
            progress(bytes == 0 ? 1 : (double)total / bytes);
        }
        output.Flush(flushToDisk: true);
        if (total != bytes || output.Length != bytes) throw new IOException("複製前後的檔案容量不同");
        return Convert.ToHexString(hash.GetHashAndReset());
    }

    private static async Task<bool> Matches(string path, Receipt receipt, CancellationToken token)
    {
        ArchiveFiles.RequireLocalTree(path);
        var info = new FileInfo(path);
        return info.Exists && info.Length == receipt.Bytes && await ArchiveFiles.Hash(path, token) == receipt.Sha256;
    }

    private static void CheckSourcesAvailable(Project project, IEnumerable<Job> jobs)
    {
        foreach (var job in jobs.Where(job => job.CanRun))
        {
            var path = ArchiveFiles.Resolve(project.Source, job.Relative);
            if (SourceAvailability.IsOffline(path)) throw new SourceOfflineException(path);
        }
    }

    public static void CheckSource(Project project, Job job, bool verifyTimestamp = true)
    {
        var path = ArchiveFiles.Resolve(project.Source, job.Relative);
        if (SourceAvailability.IsOffline(path)) throw new SourceOfflineException(path);
        try
        {
            ArchiveFiles.RequireLocalTree(path);
            var info = new FileInfo(path);
            if (!info.Exists && SourceAvailability.IsOffline(path)) throw new SourceOfflineException(path);
            if (info.Length != job.Bytes ||
                (verifyTimestamp && Math.Abs((info.LastWriteTimeUtc - job.SourceWriteTimeUtc).TotalSeconds) > 2))
                throw new IOException($"來源內容已變更：{path}");
        }
        catch (IOException error) when (error is not SourceOfflineException && SourceAvailability.IsOfflineError(error))
        {
            throw new SourceOfflineException(path, error);
        }
    }

    public static string OutputParent(Project project, Settings settings) => project.OutputParent ?? settings.Destination ??
        Path.GetDirectoryName(project.Source) ?? throw new IOException("磁碟根目錄的專案需要指定集中輸出位置");

    private static int Parallelism(IEnumerable<Job> jobs, Settings settings)
    {
        var videos = jobs.Where(job => ArchiveFormats.IsVideo(job) &&
            ArchiveFormats.Rule(job, settings)?.Action != FormatAction.Copy).ToArray();
        return videos.Length > 0 && videos.All(job => EncodingPlan.IsHardware(ArchiveFormats.VideoSettings(job, settings).Encoder))
            ? Math.Clamp(settings.HardwareConcurrency, 1, 4) : 1;
    }

    private static bool Owns(string directory, Guid id)
    {
        ArchiveFiles.RequireLocalTree(directory);
        var marker = Path.Combine(directory, OwnerFile);
        return File.Exists(marker) && !File.GetAttributes(marker).HasFlag(FileAttributes.ReparsePoint) &&
            File.ReadAllText(marker).Trim() == id.ToString("N");
    }

    private void PrepareRoot(Project project, Settings settings)
    {
        if (project.Output is not null)
        {
            MoveRoot(project, ArchiveState.Working);
            return;
        }
        var parent = OutputParent(project, settings);
        var draft = Path.Combine(parent, $".video-archive-{project.Id:N}");
        if (Directory.Exists(draft) && !Owns(draft, project.Id))
            throw new IOException($"輸出暫存資料夾已有其他資料：{draft}");
        if (!Directory.Exists(draft))
        {
            ArchiveFiles.RequireLocalTree(draft);
            Directory.CreateDirectory(draft);
            using var writer = new StreamWriter(new FileStream(Path.Combine(draft, OwnerFile), FileMode.CreateNew));
            writer.Write(project.Id.ToString("N"));
            createdRoots.Add(project.Id);
        }
        project.OutputParent = parent;
        project.Output = draft;
        store.Save(archive);
        MoveRoot(project, ArchiveState.Working);
    }

    private void MoveRoot(Project project, ArchiveState state)
    {
        var old = project.Output!;
        if (!Owns(old, project.Id)) throw new IOException($"輸出資料夾無法驗證：{old}");
        var parent = Path.GetDirectoryName(old)!;
        var name = SafeName(project.Name, 105);
        var suffix = state switch
        {
            ArchiveState.Working => "壓縮中", ArchiveState.Paused => "壓縮暫停",
            ArchiveState.Failed => "壓縮失敗", ArchiveState.Canceled => "壓縮取消", _ => "壓縮完成"
        };
        for (var index = 1; index < 10000; index++)
        {
            var numbered = index == 1 ? name : $"{name} ({index})";
            var target = Path.Combine(parent, $"{numbered}_{suffix}");
            if (target.Equals(old, ArchiveFiles.PathComparison)) return;
            if (Directory.Exists(target) || File.Exists(target)) continue;
            ArchiveFiles.RequireLocalTree(target);
            project.MovingTo = target;
            store.Save(archive);
            Directory.Move(old, target);
            project.Output = target;
            project.MovingTo = null;
            store.Save(archive);
            return;
        }
        throw new IOException($"無法分配專案輸出資料夾：{old}");
    }

    private void UpdateProject(Project project, ArchiveState? requested = null)
    {
        var state = requested ?? (project.Jobs.Any(x => x.Enabled && x.State == JobState.Failed) ? ArchiveState.Failed :
            project.Jobs.Any(x => x.Enabled && x.State == JobState.Waiting) ? ArchiveState.Paused : ArchiveState.Completed);
        MoveRoot(project, state);
        var root = project.Output!;
        project.Updated = DateTimeOffset.Now;
        var replaceReport = project.Report is not null;
        var report = project.Report is { } previous ? ArchiveFiles.Resolve(root, previous) : AvailablePath(root, ReportFile);
        ArchiveFiles.RequireLocalTree(report);
        ArchiveStore.WriteJson(report, new
        {
            project.Id, project.Source, project.Output, state, project.Updated, project.RunSettings,
            files = project.Jobs.Select(job => new
            {
                job.Relative, job.Role, job.Reason, job.Specification, job.State, job.Result, job.Enabled,
                inputBytes = job.Bytes, outputBytes = job.Receipt?.Bytes, output = job.Receipt?.Relative,
                originalDeleted = job.OriginalDeleted, sha256 = job.Receipt?.Sha256
            })
        }, overwrite: replaceReport);
        project.Report = Path.GetFileName(report);
        if (createdRoots.Contains(project.Id)) reportHashes[project.Id] = SHA256.HashData(File.ReadAllBytes(report));
        store.Save(archive);
    }

    private static string SafeName(string name, int length) => name.Length > length ?
        (char.IsHighSurrogate(name[length - 1]) ? name[..(length - 1)] : name[..length]) : name;

    private static string ProposedCompressedName(Job job, EncodingPlan plan)
    {
        if (plan.RawImage)
        {
            var original = Path.GetExtension(job.Relative).TrimStart('.').ToLowerInvariant();
            var token = "lossy-dng-d" + plan.Codec!["raw-dng-d".Length..];
            return Path.ChangeExtension(job.Relative, original + "-" + token + "." + plan.Extension);
        }
        if (job.Role == Role.Image) return job.Relative;
        var stem = SafeName(Path.GetFileNameWithoutExtension(job.Relative), 130);
        var ext = Path.GetExtension(job.Relative).TrimStart('.').ToLowerInvariant();
        return Path.Combine(Path.GetDirectoryName(job.Relative) ?? "", $"{stem}_{ext}_{plan.Codec}.{plan.Extension}");
    }

    private string ReservePath(string root, string relative)
    {
        lock (gate)
        {
            var candidate = AvailablePath(root, relative);
            reserved.Add(candidate);
            return candidate;
        }
    }

    private string AvailablePath(string root, string relative)
    {
        var final = ArchiveFiles.Resolve(root, relative);
        var folder = Path.GetDirectoryName(final)!;
        ArchiveFiles.RequireLocalTree(folder);
        Directory.CreateDirectory(folder);
        if (!reserved.Contains(final) && !File.Exists(final) && !Directory.Exists(final)) return final;
        var stem = SafeName(Path.GetFileNameWithoutExtension(relative), 200);
        for (var number = 2; number < 10000; number++)
        {
            var candidate = Path.Combine(folder, $"{stem} ({number}){Path.GetExtension(relative)}");
            if (!reserved.Contains(candidate) && !File.Exists(candidate) && !Directory.Exists(candidate)) return candidate;
        }
        throw new IOException($"無法分配輸出檔名：{relative}");
    }

    private static string Partial(string final, Guid id) =>
        Path.Combine(Path.GetDirectoryName(final)!, $".{id:N}.videocompressor-partial{Path.GetExtension(final)}");

    private void CleanupJob(string root, Job job)
    {
        var folder = Path.GetDirectoryName(ArchiveFiles.Resolve(root, job.Relative))!;
        ArchiveFiles.RequireLocalTree(folder);
        if (Directory.Exists(folder))
            foreach (var file in Directory.EnumerateFiles(folder, $".{job.Id:N}.videocompressor-partial*"))
                TryDelete(file);
        var stage = Path.Combine(store.DirectoryPath, "staging", job.Id.ToString("N"));
        ArchiveFiles.RequireLocalTree(stage);
        if (!Directory.Exists(stage)) return;
        foreach (var file in Directory.EnumerateFiles(stage, "output.*")) TryDelete(file);
        TryRemoveDirectory(stage);
    }

    private static void TryDelete(string path)
    {
        try { File.Delete(path); }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { }
    }

    private static void TryRemoveDirectory(string path)
    {
        try { Directory.Delete(path, recursive: false); }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { }
    }

    private void FileProgress(Job job, double fraction)
    {
        lock (gate) job.Progress = Math.Max(job.Progress, Math.Clamp(fraction, 0, .98));
        PublishProgress(Path.GetFileName(job.Relative));
    }

    private void PublishProgress(string message, bool force = false)
    {
        var now = Environment.TickCount64;
        if (!force && now - Interlocked.Read(ref lastProgress) < 200) return;
        Interlocked.Exchange(ref lastProgress, now);
        lock (gate)
        {
            if (workload.Count == 0) return;
            var total = workload.Values.Sum(x => x.Weight);
            var processed = workload.Values.Sum(x => x.Weight * (x.Job.State == JobState.Completed ? 1 :
                x.Job.State == JobState.Waiting ? x.Job.Progress : 0));
            var fraction = Math.Clamp(processed / total, 0, 1);
            var remaining = timing.Remaining(elapsed.Elapsed.TotalSeconds);
            Progress?.Invoke(new(fraction, TimeSpan.FromSeconds(Math.Clamp(remaining, 0, TimeSpan.MaxValue.TotalSeconds - 1)),
                active, workload.Count, message));
        }
    }
}
