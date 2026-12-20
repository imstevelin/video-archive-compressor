using System.Net;
using System.Security.Cryptography.X509Certificates;
using System.Text.Json;
using VideoArchive;

// Loopback only. No real work is dispatched by the desktop test.
internal static class RemoteDesktopFixture
{
    public static async Task Run(string workspace)
    {
        var folder = Directory.CreateDirectory(Path.Combine(workspace, "共享測試專案")).FullName;
        var shares = new RemoteShares([folder]);
        var identity = X509CertificateLoader.LoadPkcs12(RemoteTransport.MakeIdentity(), null);
        var peer = new RemotePeer(Guid.NewGuid(), "127.0.0.1", "測試工作站",
            RemoteTransport.Hash(identity.RawData), Guid.NewGuid().ToString("N") + Guid.NewGuid().ToString("N"));
        var run = Guid.NewGuid();
        var job = new RemoteJob(Guid.NewGuid(), "測試影片.mov", "等待", true, true,
            Guid.NewGuid(), "共享測試專案", "影片", 10485760);
        var jobs = new[] { job }.Concat(Enumerable.Range(1, 100)
            .Select(index => job with { Id = Guid.NewGuid(), Name = $"測試附件{index:D3}.txt", Bytes = 0 })).ToArray();
        var phase = "待命";
        var queued = false;
        var gate = new object();
        RemoteReply Reply(RemoteRequest request)
        {
            if (request.Credential != peer.Credential) return new(Error: "未配對");
            if (request.SummaryOnly == true) return new(Name: peer.Name);
            if (request.Operation == "browse") return new(Directory: shares.Browse(request.Path, request.Page ?? 0));
            lock (gate)
            {
                switch (request.Operation)
                {
                    case "scan" when request.Path == folder: queued = true; break;
                    case "start" when queued && request.Revision == "ready": phase = "封存中"; break;
                    case "pause" when request.RunId == run: phase = "已暫停"; break;
                    case "resume" when request.RunId == run: phase = "封存中"; break;
                    case "cancel" when request.RunId == run && request.DeleteGenerated == false: phase = "待命"; break;
                    case "clearQueue" when request.Revision == "current": queued = false; break;
                    case "status": break;
                    default: return new(Error: "測試要求不正確");
                }
                var idle = phase == "待命";
                var count = queued ? jobs.Length : 0;
                var page = request.Page ?? 0;
                var visible = queued ? jobs.Skip(page * 100).Take(100).Select(item => item with { Editable = idle }).ToArray() : [];
                return new(Name: peer.Name, SupportsMultipleSources: true, Status: new(phase, "", idle ? 0 : 0.42,
                    queued ? [folder] : [], visible, count > (page + 1) * 100,
                    !queued, queued && idle, "ready", new(run, phase == "封存中", phase == "已暫停", !idle),
                    new("current", idle, idle && queued, queued ? 1 : 0, count, count, queued ? 10485760 : 0, 0, [], false, queued ? 5242880 : 0), RemainingTime: idle ? null : "預估剩餘 3 分鐘"));
            }
        }
        using var listener = new RemoteTransport(identity, (request, _) => Task.FromResult(Reply(request)),
            _ => throw new IOException(), (_, _, _, _) => throw new IOException(), new IPEndPoint(IPAddress.Loopback, RemoteTransport.Port));
        var state = Path.Combine(workspace, "remote-devices.json");
        await File.WriteAllTextAsync(state + ".tmp", JsonSerializer.Serialize(new { Peers = new[] { peer }, Clients = Array.Empty<RemoteClient>() }));
        File.Move(state + ".tmp", state);
        for (var i = 0; i < 1200 && File.Exists(state); i++) await Task.Delay(100);
    }
}
