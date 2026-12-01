using System.Net;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using VideoArchive;

internal static class UpdateTests
{
    private static void Require(bool test, string message) { if (!test) throw new Exception(message); }
    private static string Payload(string version = "v1.10.0", string? digest = null, string? name = null, bool draft = false, bool prerelease = false) =>
        JsonSerializer.Serialize(new { tag_name = version, draft, prerelease, body = "更新內容", assets = new[] {
            new { id = 42, name = name ?? ReleaseUpdater.WindowsInstaller, size = 3, digest = digest ?? "sha256:" + new string('a', 64), state = "uploaded" } } });
    private static void Reject(Action action, string message)
    {
        try { action(); } catch (Exception e) when (e is InvalidDataException or JsonException) { return; }
        throw new Exception(message);
    }
    public static async Task Run()
    {
        Require(ReleaseUpdater.ParseRelease(Payload(), "1.9.9", ReleaseUpdater.WindowsInstaller)?.Version == "1.10.0", "Numeric version comparison");
        Require(ReleaseUpdater.ParseRelease(Payload(), "1.10.0", ReleaseUpdater.WindowsInstaller) is null, "No same-version update");
        Require(ReleaseUpdater.ParseRelease(Payload(), "2.0.0", ReleaseUpdater.WindowsInstaller) is null, "No downgrade");
        Require(ReleaseUpdater.ParseRelease(Payload(draft: true), "1.0.0", ReleaseUpdater.WindowsInstaller) is null, "Ignore drafts");
        Require(ReleaseUpdater.ParseRelease(Payload(prerelease: true), "1.0.0", ReleaseUpdater.WindowsInstaller) is null, "Ignore prereleases");
        Reject(() => ReleaseUpdater.ParseRelease(Payload(digest: ""), "1.0.0", ReleaseUpdater.WindowsInstaller), "Require digest");
        Reject(() => ReleaseUpdater.ParseRelease(Payload(), "1.0.0", ReleaseUpdater.WindowsPortable), "Require correct platform/package");
        foreach (var bad in new[] { "1.2", "1.2.3.4", "-1.2.3", "１.2.3", "1.2.2147483648", "1.7.1-beta" })
            Reject(() => ReleaseUpdater.ParseVersion(bad), "Reject malformed version");
        var data = Encoding.UTF8.GetBytes("abc");
        var digest = "sha256:" + Convert.ToHexString(SHA256.HashData(data)).ToLowerInvariant();
        var update = ReleaseUpdater.ParseRelease(Payload(digest: digest), "1.0.0", ReleaseUpdater.WindowsInstaller)!;
        var folder = Path.Combine(Path.GetTempPath(), "update-tests-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(folder);
        try
        {
            var handler = new Handler(data);
            using var client = new HttpClient(handler);
            var updater = new ReleaseUpdater(client);
            var file = Path.Combine(folder, "update.msi");
            await updater.Download(update, file, "test-secret", null, CancellationToken.None);
            Require(File.ReadAllBytes(file).SequenceEqual(data), "Verified download saved");
            Require(handler.ApiAuthenticated && handler.RedirectAnonymous, "Token sent only to GitHub API");
            try { await updater.Download(update, file, "test-secret", null, CancellationToken.None); throw new Exception("Must refuse overwrite"); }
            catch (IOException) { Require(File.ReadAllBytes(file).SequenceEqual(data), "Pre-existing files preserved"); }
            File.Delete(file);
            handler.Bytes = Encoding.UTF8.GetBytes("abd");
            try { await updater.Download(update, file, "test-secret", null, CancellationToken.None); throw new Exception("Must reject corrupt bytes"); }
            catch (InvalidDataException) { Require(!File.Exists(file), "Partial/corrupt download cleaned"); }
            handler.Redirect = "https://attacker.example/update.msi";
            try { await updater.Download(update, file, "test-secret", null, CancellationToken.None); throw new Exception("Must reject foreign redirect"); }
            catch (InvalidDataException) { Require(!File.Exists(file), "Foreign redirect not downloaded"); }
            handler.Status = HttpStatusCode.NotFound;
            try { await updater.Check("1.0.0", ReleaseUpdater.WindowsInstaller, null, CancellationToken.None); throw new Exception("Missing release must not be reported as current"); }
            catch (HttpRequestException e) { Require(e.Message.Contains("公開的 GitHub Release"), "Helpful public Release error"); }
        }
        finally { Directory.Delete(folder, true); }
        if (Environment.GetEnvironmentVariable("RUN_UPDATE_NETWORK_TESTS") == "1")
        {
            using var liveClient = new HttpClient(new HttpClientHandler { AllowAutoRedirect = false }) { Timeout = TimeSpan.FromMinutes(10) };
            var liveUpdater = new ReleaseUpdater(liveClient);
            var liveToken = Environment.GetEnvironmentVariable("UPDATE_TEST_GITHUB_TOKEN");
            var release = await liveUpdater.Check("0.0.0", ReleaseUpdater.WindowsInstaller, liveToken, CancellationToken.None)
                ?? throw new Exception("Expected published Windows installer");
            var liveFile = Path.Combine(Path.GetTempPath(), "update-network-" + Guid.NewGuid().ToString("N") + ".msi");
            try { await liveUpdater.Download(release, liveFile, liveToken, null, CancellationToken.None); }
            finally { if (File.Exists(liveFile)) File.Delete(liveFile); }
            Console.WriteLine("PASS updates: live GitHub Release API, Windows MSI download and SHA-256 verification");
        }
        Console.WriteLine("PASS updates: numeric versions, stable releases, asset selection, SHA-256, corruption cleanup, existing file protection, missing Release errors and credential-safe redirects");
    }
    private sealed class Handler(byte[] bytes) : HttpMessageHandler
    {
        internal byte[] Bytes = bytes;
        internal string Redirect = "https://release-assets.githubusercontent.com/test-download";
        internal HttpStatusCode Status = HttpStatusCode.OK;
        internal bool ApiAuthenticated;
        internal bool RedirectAnonymous;
        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancel)
        {
            if (Status != HttpStatusCode.OK) return Task.FromResult(new HttpResponseMessage(Status));
            if (request.RequestUri!.Host == "api.github.com")
            {
                ApiAuthenticated = request.Headers.Authorization?.Parameter == "test-secret";
                var response = new HttpResponseMessage(HttpStatusCode.Redirect);
                response.Headers.Location = new Uri(Redirect);
                return Task.FromResult(response);
            }
            RedirectAnonymous = request.Headers.Authorization is null;
            return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK) { Content = new ByteArrayContent(Bytes) });
        }
    }
}
