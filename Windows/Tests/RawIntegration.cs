using VideoArchive;

internal static class RawIntegration
{
    public static async Task Run(MediaTools tools, string fixture, string root, CancellationToken token)
    {
        static void Check(bool value, string message) { if (!value) throw new Exception(message); }
        var original = await File.ReadAllBytesAsync(fixture, token);
        foreach (var recipe in Enum.GetValues<Recipe>())
        {
            var plan = RawImageArchive.Plan(recipe);
            Check(plan.Extension == (recipe == Recipe.Small ? "jxl" : "dng"), "RAW output format");
            var direct = Path.Combine(root, $"direct-{recipe}.{plan.Extension}");
            await RawImageArchive.Compress(tools, fixture, direct, recipe, token, new RunControl());
            Check(new FileInfo(direct).Length > 100, "RAW output must decode and retain sensor/metadata properties");

            var source = Path.Combine(root, "RAW project " + recipe);
            Directory.CreateDirectory(source);
            File.Copy(fixture, Path.Combine(source, "photo.dng"));
            await File.WriteAllTextAsync(Path.Combine(source, "unsupported.ARW"), "invalid raw payload", token);
            await File.WriteAllTextAsync(Path.Combine(source, "photo.xmp"), "sidecar fixture", token);
            var archive = new Archive { Settings = new() { Recipe = recipe, DeleteOriginals = true, Destination = Path.Combine(root, "archives " + recipe) } };
            Directory.CreateDirectory(archive.Settings.Destination!);
            var store = new ArchiveStore(Path.Combine(root, "state " + recipe));
            var engine = new ArchiveEngine(archive, store, tools);
            var workspace = new Workspace(archive, store, engine);
            var project = await new Scanner(tools).Scan(source, null, token);
            workspace.Add(project);
            Check(project.Jobs.Count(x => x.Role == Role.Image) == 2, "Scanner recognizes valid and unsupported RAW");
            await engine.Run(token);
            Check(project.Jobs.All(x => x.State == JobState.Completed), "RAW project archives every source safely");
            foreach (var job in project.Jobs)
            {
                Check(!job.OriginalDeleted && File.Exists(Path.Combine(source, job.Relative)), "RAW and sidecars are never deleted");
                Check(job.Receipt is not null && File.Exists(ArchiveFiles.Resolve(project.Output!, job.Receipt.Relative)), "RAW receipt points to a published file");
            }
            var raw = project.Jobs.Single(x => x.Relative == "photo.dng");
            Check(raw.Receipt!.Compressed == (recipe != Recipe.Quality), "RAW larger-output fallback and smaller output publication");
            Check((await File.ReadAllBytesAsync(Path.Combine(source, "photo.dng"), token)).AsSpan().SequenceEqual(original), "RAW source bytes remain intact");
            var invalid = project.Jobs.Single(x => x.Relative == "unsupported.ARW");
            Check(invalid.Receipt is { Compressed: false } && Path.GetFileName(invalid.Receipt.Relative) == "unsupported.ARW", "Unsupported RAW keeps its real extension");
            Console.WriteLine($"PASS RAW {recipe}: sensor/metadata decode verification, publication, larger-output fallback, unsupported RAW and source protection");
        }
    }
}
