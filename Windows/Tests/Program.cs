using VideoArchive;

if (args is ["--remote-desktop", var isolatedWorkspace])
{
    await RemoteDesktopFixture.Run(isolatedWorkspace);
    return;
}
await UpdateTests.Run();
if (args.Contains("--update-only", StringComparer.Ordinal)) return;
VerifyBatchTiming();
RawIntegration.VerifyEstimates();
ArchiveFormatTests.Run();
if (args.Contains("--estimate-only", StringComparer.Ordinal)) return;

if (args.Contains("--remote-pairing", StringComparer.Ordinal)) await RemotePairingTests.Run();

var tools = new MediaTools(args.ElementAtOrDefault(0), args.ElementAtOrDefault(1));
var localTemp = OperatingSystem.IsMacOS() ? "/private/tmp" : Path.GetTempPath();
var testId = Guid.NewGuid().ToString("N");
var testRoot = Environment.GetEnvironmentVariable("VIDEO_ARCHIVE_TEST_ROOT");
var temp = Path.Combine(testRoot ?? localTemp, $"Video Archive 測試 {testId}");
var stateRoot = testRoot is null ? temp : Path.Combine(localTemp, $"Video Archive state {testId}");
Directory.CreateDirectory(temp);
var token = CancellationToken.None;

try
{
    if (Environment.GetEnvironmentVariable("RUN_RAW_TESTS") == "1")
    {
        var fixture = Environment.GetEnvironmentVariable("RAW_TEST_FIXTURE") ??
            Path.Combine(AppContext.BaseDirectory, "Fixtures/synthetic-bayer.dng");
        await RawIntegration.Run(tools, fixture, temp, token);
    }
    var encoders = await tools.EncoderList(token);
    foreach (var codec in new[] { "libx265", "libx264", "libsvtav1", "libopus", "wavpack" })
        Require(encoders.Contains(codec, StringComparison.Ordinal), "Media runtime is missing " + codec);

    if (OperatingSystem.IsWindows()) Require(encoders.Contains("libwebp", StringComparison.Ordinal), "Bundled WebP encoder");

    var source = Path.Combine(temp, "共同素材", "測試專案");
    var camera = Path.Combine(source, "素材");
    Directory.CreateDirectory(camera);
    var shares = new RemoteShares([source]);
    Require(shares.Browse(null, 0).Entries.Single().Path == source, "Only shared roots are visible");
    Require(shares.Browse(camera, 0).ShareRootName == Path.GetFileName(source), "Shared name survives navigation");
    if (OperatingSystem.IsWindows())
    {
        var drive = new DriveInfo(Path.GetPathRoot(source)!);
        var label = drive.VolumeLabel.Trim();
        if (label.Length > 0)
            Require(RemoteShares.DisplayName(drive.Name) == $"{label} ({drive.Name[..2]})", "Volume label and letter");
    }
    Require(shares.Browse(source, 0).Parent is null && shares.Browse(camera, 0).ShareRoot == source, "Share boundary");
    var sibling = Directory.CreateDirectory(source + "-other").FullName;
    Require(shares.RootFor(sibling) is null && shares.RootFor(Path.Combine(source, "..")) is null, "Sibling and parent rejected");
    Directory.Delete(sibling);
    var output = Path.Combine(source, "輸出");
    var archiveRoot = Path.Combine(temp, "封存位置");
    foreach (var directory in new[] { camera, output, archiveRoot }) Directory.CreateDirectory(directory);

    var logFile = Path.Combine(camera, "相機 01.mov");
    var exportFile = Path.Combine(output, "交付.mkv");
    var wav = Path.Combine(source, "音訊.wav");
    var still = Path.Combine(source, "單張.png");
    var animation = Path.Combine(source, "動畫.gif");
    var subtitle = Path.Combine(temp, "測試.srt");
    File.WriteAllText(subtitle, "1\n00:00:00,100 --> 00:00:01,000\n測試字幕\n");
    await Create(["-f", "lavfi", "-i", "testsrc2=s=320x240:r=24:d=2", "-f", "lavfi",
        "-i", "sine=frequency=440:sample_rate=48000:duration=2", "-c:v", "libx264",
        "-crf", "5", "-pix_fmt", "yuv422p10le", "-color_range", "pc", "-color_primaries", "bt709",
        "-color_trc", "bt709", "-colorspace", "bt709", "-c:a", "pcm_s16le", logFile]);
    await Create(["-i", logFile, "-i", subtitle, "-map", "0", "-map", "1:s", "-c", "copy", exportFile]);
    await Create(["-f", "lavfi", "-i", "sine=frequency=480:sample_rate=48000:duration=2", "-c:a", "pcm_f32le", wav]);
    await Create(["-f", "lavfi", "-i", "color=c=orange:s=160x120", "-frames:v", "1", "-threads", "1", "-c:v", "png",
        "-compression_level", "0", "-update", "1", still]);
    await Create(["-f", "lavfi", "-i", "testsrc2=s=96x64:r=4:d=1", animation]);
    var sonyXml = Path.Combine(camera, "相機 01M01.XML");
    File.WriteAllText(sonyXml, "<root><Item name=\"CaptureGammaEquation\" value=\"S-Log3\"/><Item name=\"CaptureColorPrimaries\" value=\"S-Gamut3.Cine\"/></root>");
    File.WriteAllText(Path.Combine(source, "附件.docx"), "archive workflow fixture");
    File.WriteAllText(Path.Combine(source, ".hidden"), "hidden fixture");
    File.WriteAllText(Path.Combine(source, ".DS_Store"), "skipped");

    var archive = new Archive
    {
        Settings = new()
        {
            Recipe = Recipe.Quality, Container = "mkv", Destination = archiveRoot, Preset = "veryfast",
            DeleteOriginals = true, StageNetwork = true
        }
    };
    var store = new ArchiveStore(Path.Combine(stateRoot, "工作階段"));
    if (testRoot is not null)
        Console.WriteLine($"Shared test volume detected as network: {ArchiveFiles.IsNetwork(archiveRoot)}");
    var engine = new ArchiveEngine(archive, store, tools);
    var workspace = new Workspace(archive, store, engine);
    var project = await new Scanner(tools).Scan(source, null, token);
    Require(project.Jobs.Count == 8, "Scan includes attachments and hidden files");
    workspace.Add(project);
    var cameraJob = project.Jobs.Single(x => x.Role == Role.Camera);
    var exportJob = project.Jobs.Single(x => x.Role == Role.Finished);
    var wavJob = project.Jobs.Single(x => x.Role == Role.AudioMaster);
    var skipped = project.Jobs.Single(x => x.Relative == ".hidden");
    skipped.Enabled = false;
    Require(cameraJob.Reason.Contains("S-Log3") && cameraJob.Media.BitDepth == 10, "Camera roles and color probe");
    Require(EncodingPlan.For(cameraJob, archive.Settings).Options.Contains("grain"), "Camera archival recipe");
    Require(EncodingPlan.For(cameraJob, new Settings()).Options.Contains("20"), "Camera balanced CRF");
    var foreign = Path.Combine(archiveRoot, project.Name + "_壓縮完成");
    Directory.CreateDirectory(foreign);
    var sentinel = Path.Combine(foreign, "使用者檔案");
    File.WriteAllText(sentinel, "unchanged");

    await engine.Run(token);
    foreach (var job in project.Jobs)
        Console.WriteLine($"{job.Relative} | {job.State} | {job.Receipt?.Compressed} | {job.Result}");
    Require(project.Jobs.All(x => !x.Enabled || x.State == JobState.Completed), "Every selected file is archived");
    Require(cameraJob.Receipt is { Compressed: true, Published: true } && File.Exists(logFile), "Camera is compressed and source is protected");
    Require(exportJob.Receipt is { Compressed: true } subs && exportJob.OriginalDeleted && !File.Exists(exportFile) &&
        (await tools.Probe(ArchiveFiles.Resolve(project.Output!, subs.Relative), token)).SubtitleTracks == 1, "MKV subtitles and opted-in deletion");
    Require(wavJob.Receipt is { Compressed: true } && wavJob.OriginalDeleted, "Lossless 32-bit float WavPack");
    Require(project.Jobs.Single(x => x.Relative == "單張.png").Receipt is { Compressed: true }, "PNG lossless compression");
    Require(project.Jobs.Single(x => x.Relative == "動畫.gif").Receipt is { Compressed: false }, "Animated originals are preserved");
    Require(File.Exists(sentinel) && project.Output != foreign, "Existing archive directories are untouched");
    Require(File.Exists(Path.Combine(project.Output!, "媒體專案壓縮報告.json")), "Archive report");
    Require(!Directory.EnumerateFiles(project.Output!, "*videocompressor-partial*", SearchOption.AllDirectories).Any(), "No partial output after completion");

    var persisted = store.Load();
    var saved = persisted.Projects.Single();
    Require(saved.Jobs.Count(x => x.State == JobState.Completed) == 7, "Workspace receipts persist");
    var previouslyDone = saved.Jobs.Single(x => x.Role == Role.Camera);
    var savedSkip = saved.Jobs.Single(x => x.Relative == ".hidden");
    var recovered = new ArchiveEngine(persisted, store, tools);
    var resumedWorkspace = new Workspace(persisted, store, recovered);
    resumedWorkspace.ArchiveProject(saved);
    Require(store.Load().History.Count == 1, "History persists");
    var moved = Path.Combine(temp, "已搬移");
    Directory.Move(source, moved);
    await resumedWorkspace.RelinkSource(saved, moved, token);
    resumedWorkspace.Queue(saved, [savedSkip]);
    var oldHash = previouslyDone.Receipt!.Sha256;
    await recovered.Run(token);
    Require(savedSkip.State == JobState.Completed && previouslyDone.Receipt.Sha256 == oldHash, "Resume only queued jobs");
    var unrelated = Path.Combine(saved.Output!, "保留.txt");
    File.WriteAllText(unrelated, "unrelated");
    await recovered.CancelBatch(deleteOutputs: true, token);
    Require(File.Exists(Path.Combine(saved.Output!, "保留.txt")) && savedSkip.Receipt is null &&
        saved.Jobs.Single(x => x.Role == Role.AudioMaster).Receipt is not null, "Cancel removes only safe batch outputs");

    var sample = Path.Combine(temp, "取消恢復");
    Directory.CreateDirectory(sample);
    File.WriteAllText(Path.Combine(sample, "附件.txt"), "重啟測試");
    var secondWav = Path.Combine(sample, "中等.wav");
    await Create(["-f", "lavfi", "-i", "sine=frequency=640:sample_rate=44100:duration=2.25", "-c:a", "pcm_s24le", secondWav]);
    var next = await new Scanner(tools).Scan(sample, null, token);
    workspace.Add(next);
    archive.Settings = new() { Destination = archiveRoot };
    var events = new List<BatchProgress>();
    var secondEngine = new ArchiveEngine(archive, store, tools);
    secondEngine.Progress += events.Add;
    using (var cancel = new CancellationTokenSource())
    {
        secondEngine.Progress += _ => cancel.Cancel();
        try
        {
            await secondEngine.Run(cancel.Token);
            throw new Exception("Expected cancellation");
        }
        catch (OperationCanceledException) { }
    }
    Require(next.Jobs.All(x => x.State == JobState.Waiting), "Safe stop keeps waiting jobs");
    var finalEngine = new ArchiveEngine(archive, store, tools);
    await finalEngine.Run(token);
    Require(next.Jobs.All(x => x.State == JobState.Completed) && events.Count != 0, "Stopped batch restarts");
    var opus = next.Jobs.Single(x => x.Role == Role.AudioMaster);
    Require(opus.Receipt is { Compressed: true } receipt &&
        (await tools.Probe(ArchiveFiles.Resolve(next.Output!, receipt.Relative), token)).AudioCodec == "opus",
        "Balanced recipe produces a verified Opus archive");
    var queuedSource = Path.Combine(temp, "Existing remote queue");
    Directory.CreateDirectory(queuedSource);
    var queuedAudio = Path.Combine(queuedSource, "Pending.wav");
    File.Copy(secondWav, queuedAudio);
    var queuedProject = await new Scanner(tools).Scan(queuedSource, null, token);
    var queuedJob = queuedProject.Jobs.Single();
    queuedProject.RunSettings = archive.Settings with { DeleteOriginals = true };
    queuedJob.State = JobState.Failed;
    var queueArchive = new Archive { Projects = [queuedProject] };
    var queueDisk = new ArchiveStore(Path.Combine(temp, "Remote queue state"));
    var queueEngine = new ArchiveEngine(queueArchive, queueDisk, tools);
    var remoteQueue = new Workspace(queueArchive, queueDisk, queueEngine);
    remoteQueue.RequeueCurrent([queuedJob]);
    remoteQueue.SelectQueue([queuedJob], false);
    Require(!remoteQueue.HasWaitingJobs, "Remote deselect releases waiting work");
    remoteQueue.SelectQueue([queuedJob], true);
    await queueEngine.Run(token, preserveOriginals: true);
    Require(queuedJob.Receipt is { Compressed: true, Published: true } && File.Exists(queuedAudio) &&
        !queuedJob.OriginalDeleted && queuedProject.RunSettings.DeleteOriginals,
        "Remote run resumes a pinned plan and preserves original and saved settings");
    queueArchive.Result = null;
    File.WriteAllText(Path.Combine(queuedSource, "Waiting.txt"), "work to clear");
    queuedProject.Jobs.Add(new Job { Relative = "Waiting.txt", Bytes = 13 });
    Require(remoteQueue.Result is null, "Existing remote queue has pending work");
    remoteQueue.ClearQueue();
    var cleared = queueDisk.Load();
    Require(cleared.Projects.Count == 0 && cleared.History.Single().Id == queuedProject.Id &&
        File.Exists(queuedAudio) && File.Exists(ArchiveFiles.Resolve(queuedProject.Output!, queuedJob.Receipt!.Relative)),
        "Remote clear removes a pending queue while retaining originals, published output and history");
    Console.WriteLine("PASS: remote queue selection, requeue, pinned plan with original protection, and safe clear.");
    var cancelArchive = new Archive { Settings = new() { Destination = archiveRoot } };
    foreach (var name in new[] { "取消一", "取消二" })
    {
        var input = Path.Combine(temp, name);
        Directory.CreateDirectory(Path.Combine(input, "子目錄"));
        File.WriteAllText(Path.Combine(input, "子目錄", "readme.txt"), "original");
        cancelArchive.Projects.Add(await new Scanner(tools).Scan(input, null, token));
    }
    var cancelEngine = new ArchiveEngine(cancelArchive, queueDisk, tools);
    await cancelEngine.Run(token, preserveOriginals: true);
    var outputs = cancelArchive.Projects.Select(p => p.Output!).ToArray();
    Require(outputs.All(Directory.Exists), "Multi-project output created");
    await cancelEngine.CancelBatch(true, token);
    Require(cancelArchive.Projects.All(p => p.Output is null && File.Exists(Path.Combine(p.Source, "子目錄", "readme.txt"))) &&
        !outputs.Any(Directory.Exists), "Cancel removes owned roots across projects and preserves inputs");
    await VerifyWorkspaceLifecycle(temp, tools);
    await VerifyOfflineRetry(temp, tools);
    if (OperatingSystem.IsWindows())
        await VerifyProcessControl(tools);
    Console.WriteLine("PASS: mixed-media archive, validation, protected deletion, archive ownership, history, relink, cancel, recovery.");
}
finally
{
    Directory.Delete(temp, recursive: true);
    if (stateRoot != temp && Directory.Exists(stateRoot)) Directory.Delete(stateRoot, recursive: true);
}

async Task Create(string[] options) =>
    _ = await tools.Analyze(["-hide_banner", "-v", "error", "-nostdin", "-y", .. options], token);
static async Task VerifyWorkspaceLifecycle(string temp, MediaTools tools)
{
    var first = Path.Combine(temp, "Draft one");
    var nested = Path.Combine(first, "Nested");
    var second = Path.Combine(temp, "Draft two");
    var target = Path.Combine(temp, "Draft result");
    foreach (var folder in new[] { nested, second, target }) Directory.CreateDirectory(folder);
    File.WriteAllText(Path.Combine(nested, "First.txt"), "first");
    File.WriteAllText(Path.Combine(second, "Second.txt"), "second");

    var state = new Archive { Settings = new() { Destination = target } };
    var disk = new ArchiveStore(Path.Combine(temp, "Lifecycle state"));
    var initial = new Workspace(state, disk, new ArchiveEngine(state, disk, tools));
    initial.Stage([nested, second]);
    initial.Stage([first, second]);
    var resumed = disk.Load();
    Require(resumed.Projects.Count == 0 && resumed.DraftSources.Count == 2 &&
        !resumed.DraftSources.Contains(nested), "Draft selection deduplicates and persists without scanning");
    var engine = new ArchiveEngine(resumed, disk, tools);
    var workflow = new Workspace(resumed, disk, engine);
    var scans = new Scanner(tools);
    var one = await scans.Scan(first, null, CancellationToken.None);
    try
    {
        workflow.CommitScan([one]);
        throw new Exception("A partial scan should not commit.");
    }
    catch (IOException)
    {
        Require(resumed.DraftSources.Count == 2 && resumed.Projects.Count == 0, "Partial scan leaves the source queue intact");
    }
    workflow.CommitScan([one, await scans.Scan(second, null, CancellationToken.None)]);
    Require(resumed.DraftSources.Count == 0 && resumed.Projects.Count == 2 && workflow.Result is null,
        "One confirmation moves all scanned sources to review");
    await engine.Run(CancellationToken.None);
    workflow.SetResult(BatchResult.Finished);
    var finished = disk.Load();
    var nextWorkflow = new Workspace(finished, disk, new ArchiveEngine(finished, disk, tools));
    Require(nextWorkflow.Result == BatchResult.Finished, "Completion remains visible after reopening");
    nextWorkflow.NewWork();
    var newState = disk.Load();
    Require(newState.Projects.Count == 0 && newState.DraftSources.Count == 0 &&
        newState.Result is null && newState.History.Count == 2 &&
        newState.History.All(project => project.Output is { } path && Directory.Exists(path)),
        "New work clears sources and retains both history and outputs");
    nextWorkflow.ClearHistory();
    var clearedState = disk.Load();
    var clearedWorkflow = new Workspace(clearedState, disk, new ArchiveEngine(clearedState, disk, tools));
    Require(!clearedWorkflow.HistoryProjects.Any() &&
        clearedState.History.All(project => project.Output is { } path && Directory.Exists(path)),
        "Clearing history persists without removing archive outputs");
    clearedState.History[0].Updated = clearedState.History[0].Updated!.Value.AddSeconds(1);
    Require(clearedWorkflow.HistoryProjects.Single().Id == clearedState.History[0].Id,
        "A new revision becomes visible after clearing older history");
    Console.WriteLine("PASS: staged selection, scan confirmation, completion persistence, and new work/history.");
}

static async Task VerifyOfflineRetry(string temp, MediaTools tools)
{
    var root = Path.Combine(temp, "離線與重試");
    var input = Path.Combine(root, "來源");
    Directory.CreateDirectory(input);
    foreach (var name in new[] { "00-completes.txt", "01-retry.txt", "02-disconnect.txt", "03-canceled.txt" })
        File.WriteAllText(Path.Combine(input, name), name);
    var store = new ArchiveStore(Path.Combine(root, "state"));
    var project = await new Scanner(tools).Scan(input, null, CancellationToken.None);
    var archive = new Archive { Projects = [project], Result = BatchResult.Finished };
    var engine = new ArchiveEngine(archive, store, tools);
    project.Jobs[1].State = JobState.Failed;
    project.Jobs[3].State = JobState.Canceled;
    var offline = Path.Combine(input, project.Jobs[2].Relative);
    var removed = Path.Combine(root, "offline.txt");
    void Disconnect(BatchProgress progress)
    {
        if (progress.Message == "正在處理封存" && File.Exists(offline))
            File.Move(offline, removed);
    }
    engine.Progress += Disconnect;
    try
    {
        await engine.Run(CancellationToken.None);
        throw new Exception("Expected offline pause");
    }
    catch (SourceOfflineException)
    {
        Require(project.Jobs.Select(j => j.State).SequenceEqual(
            [JobState.Completed, JobState.Completed, JobState.Waiting, JobState.Canceled]),
            "Failed media retries automatically, unavailable media stays queued, canceled files stay canceled");
    }

    var restored = store.Load();
    var reopened = new ArchiveEngine(restored, store, tools);
    Require(restored.OfflineSource?.Contains("02-disconnect.txt") == true &&
        new Workspace(restored, store, reopened).Result is null, "Offline pause survives restart");
    try
    {
        await reopened.Run(CancellationToken.None);
        throw new Exception("Expected offline preflight pause");
    }
    catch (SourceOfflineException) { }
    var completedReceipt = restored.Projects[0].Jobs[0].Receipt;
    File.Move(removed, offline);
    await reopened.Run(CancellationToken.None);
    var jobs = restored.Projects[0].Jobs;
    Require(jobs[0].Receipt == completedReceipt && jobs[2].State == JobState.Completed &&
        jobs[3].State == JobState.Canceled && restored.OfflineSource is null, "Reconnect continues without redoing completed files");
    Console.WriteLine("PASS: automatic failed-file retry, offline pause during a batch, persistence, and reconnect.");
}

static async Task VerifyProcessControl(MediaTools tools)
{
    using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(20));
    var control = new RunControl();
    var heartbeat = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
    var ticks = 0;
    var encode = tools.Encode(["-v", "error", "-nostdin", "-re", "-f", "lavfi", "-i",
        "testsrc2=s=96x64:r=24:d=8", "-progress", "pipe:1", "-f", "null", "-"], 8, _ =>
    {
        Interlocked.Increment(ref ticks);
        heartbeat.TrySetResult();
    }, timeout.Token, control);
    await heartbeat.Task.WaitAsync(timeout.Token);
    control.Pause();
    await Task.Delay(250, timeout.Token);
    var before = Volatile.Read(ref ticks);
    await Task.Delay(1100, timeout.Token);
    Require(Volatile.Read(ref ticks) == before && !encode.IsCompleted, "Windows process is suspended");
    control.Resume();
    await Task.Delay(1300, timeout.Token);
    Require(Volatile.Read(ref ticks) > before, "Windows process resumes output");
    control.Pause();
    timeout.Cancel();
    try
    {
        await encode.WaitAsync(TimeSpan.FromSeconds(5));
        throw new Exception("Expected suspend-and-cancel to stop FFmpeg.");
    }
    catch (OperationCanceledException) { }
    Console.WriteLine("PASS: Windows suspend, resume and cancel of a paused FFmpeg process.");
}

static void Require(bool condition, string meaning)
{
    if (!condition) throw new Exception(meaning);
}

static void VerifyBatchTiming()
{
    var timing = new BatchTiming();
    var project = Guid.NewGuid();
    var first = new Job { Relative = "first.mov" };
    timing.Add(first, project, 1, "video", 100);
    for (int i = 1; i < 1000; i++)
        timing.Add(new Job { Relative = $"{i}.mov" }, project, 1, "video", 100);
    timing.Add(new Job { Relative = "large.zip" }, Guid.NewGuid(), 4, "copy", 500);
    timing.Start(first, 0);
    first.Progress = .01;
    Require(timing.Remaining(10) == 100499, "Startup must not distort the entire queue");
    first.Progress = .5;
    Require(Math.Abs(timing.Remaining(100) - (99950 * 105.0 / 55 + 500)) < .01,
        "Calibrate before one percent of batch, keep copy and sequential project independent");
    first.State = JobState.Completed;
    timing.Finish(first, 200);
    Require(Math.Abs(timing.Remaining(200) - (99900 * 205.0 / 105 + 500)) < .01, "Completed calibration");
}
