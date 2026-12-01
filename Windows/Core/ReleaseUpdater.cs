using System.Net;
using System.Net.Http.Headers;
using System.Security.Cryptography;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Text.RegularExpressions;

namespace VideoArchive;

public sealed record ReleaseAsset(long Id, string Name, long Size, string Digest, string State);
public sealed record ReleaseUpdate(string Version, string Notes, ReleaseAsset Asset);

public sealed class ReleaseUpdater(HttpClient client)
{
    public const string Repository = "imstevelin/video-archive-compressor";
    public const string ProjectUrl = "https://github.com/" + Repository;
    public const string MacAsset = "VideoArchiveCompressor-macOS-arm64.zip";
    public const string WindowsInstaller = "VideoArchiveCompressor-Windows-x64.msi";
    public const string WindowsPortable = "VideoArchiveCompressor-Windows-x64.zip";
    private const string Api = "https://api.github.com/repos/" + Repository;

    public static Version ParseVersion(string text)
    {
        var value = text.StartsWith('v') ? text[1..] : text;
        if (!Regex.IsMatch(value, @"^\d+\.\d+\.\d+$") || !Version.TryParse(value, out var version))
            throw new InvalidDataException("Release 版本格式不正確。");
        return version;
    }

    public static ReleaseUpdate? ParseRelease(string json, string installed, string assetName)
    {
        var release = JsonSerializer.Deserialize<Release>(json, new JsonSerializerOptions { PropertyNameCaseInsensitive = true }) ?? throw new InvalidDataException("Release 資料不完整。");
        if (release.Draft || release.Prerelease) return null;
        if (ParseVersion(release.Tag) <= ParseVersion(installed)) return null;
        var matches = release.Assets.Where(x => x.Name == assetName).ToArray();
        if (matches.Length != 1) throw new InvalidDataException("新版本尚未提供本平台的完整安裝檔，請稍後再試。");
        var asset = matches[0];
        if (asset.Id <= 0 || asset.Size is <= 0 or > 4L * 1024 * 1024 * 1024 || asset.State != "uploaded" ||
            !Regex.IsMatch(asset.Digest ?? "", "^sha256:[a-fA-F0-9]{64}$"))
            throw new InvalidDataException("安裝檔缺少有效的大小或 SHA-256，已停止更新。");
        return new(release.Tag.TrimStart('v'), release.Body ?? "", asset);
    }

    public async Task<ReleaseUpdate?> Check(string installed, string assetName, string? token, CancellationToken cancel)
    {
        using var request = Request(Api + "/releases/latest", token, false);
        using var response = await client.SendAsync(request, cancel);
        EnsureSuccess(response);
        return ParseRelease(await response.Content.ReadAsStringAsync(cancel), installed, assetName);
    }

    public async Task Download(ReleaseUpdate update, string destination, string? token,
        IProgress<double>? progress, CancellationToken cancel)
    {
        // The API URL is constructed from the fixed repository and numeric ID, never from release text.
        var uri = new Uri(Api + "/releases/assets/" + update.Asset.Id);
        var created = false;
        try
        {
            HttpResponseMessage? response = null;
            try
            {
                for (var redirect = 0; redirect < 6; redirect++)
                {
                    using var request = Request(uri.AbsoluteUri, uri.Host == "api.github.com" ? token : null, true);
                    response = await client.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, cancel);
                    if ((int)response.StatusCode is not (301 or 302 or 303 or 307 or 308)) break;
                    var next = response.Headers.Location ?? throw new InvalidDataException("下載重新導向無效。");
                    uri = next.IsAbsoluteUri ? next : new Uri(uri, next);
                    response.Dispose(); response = null;
                    if (uri.Scheme != "https" || !(uri.Host is "github.com" or "api.github.com" or
                        "release-assets.githubusercontent.com" or "objects.githubusercontent.com"))
                        throw new InvalidDataException("下載位置不屬於 GitHub，已停止更新。");
                }
                if (response is null) throw new InvalidDataException("下載重新導向次數過多。");
                EnsureSuccess(response);
                await using var input = await response.Content.ReadAsStreamAsync(cancel);
                await using var output = new FileStream(destination, FileMode.CreateNew, FileAccess.Write, FileShare.None, 1024 * 1024, true);
                created = true;
                using var hash = IncrementalHash.CreateHash(HashAlgorithmName.SHA256);
                var buffer = new byte[1024 * 1024];
                long total = 0;
                int count;
                while ((count = await input.ReadAsync(buffer, cancel)) > 0)
                {
                    total += count;
                    if (total > update.Asset.Size) throw new InvalidDataException("安裝檔大小不符。");
                    hash.AppendData(buffer, 0, count);
                    await output.WriteAsync(buffer.AsMemory(0, count), cancel);
                    progress?.Report((double)total / update.Asset.Size);
                }
                var actual = Convert.ToHexString(hash.GetHashAndReset());
                if (total != update.Asset.Size || !actual.Equals(update.Asset.Digest[7..], StringComparison.OrdinalIgnoreCase))
                    throw new InvalidDataException("安裝檔 SHA-256 或大小不符，已停止安裝。");
            }
            finally { response?.Dispose(); }
        }
        catch { if (created && File.Exists(destination)) File.Delete(destination); throw; }
    }

    private static HttpRequestMessage Request(string url, string? token, bool binary)
    {
        var request = new HttpRequestMessage(HttpMethod.Get, url);
        request.Headers.UserAgent.ParseAdd("VideoArchiveCompressor-Updater/1.0");
        request.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue(binary ? "application/octet-stream" : "application/vnd.github+json"));
        request.Headers.Add("X-GitHub-Api-Version", "2026-03-10");
        if (!string.IsNullOrWhiteSpace(token)) request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", token.Trim());
        return request;
    }

    private static void EnsureSuccess(HttpResponseMessage response)
    {
        if (response.StatusCode is HttpStatusCode.Unauthorized or HttpStatusCode.NotFound)
            throw new HttpRequestException("無法讀取 Release。私人專案請在「關於」設定具備此專案 Contents 唯讀權限的 GitHub 權杖，或確認已有正式版本。");
        if (response.StatusCode == HttpStatusCode.Forbidden || (int)response.StatusCode == 429)
            throw new HttpRequestException("GitHub 拒絕存取或已達查詢上限，請確認權杖權限或稍後再試。");
        response.EnsureSuccessStatusCode();
    }

    private sealed record Release(
        [property: JsonPropertyName("tag_name")] string Tag,
        [property: JsonPropertyName("draft")] bool Draft,
        [property: JsonPropertyName("prerelease")] bool Prerelease,
        [property: JsonPropertyName("body")] string? Body,
        [property: JsonPropertyName("assets")] ReleaseAsset[] Assets);
}
