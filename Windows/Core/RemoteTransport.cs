using System.Buffers.Binary;
using System.Net;
using System.Net.Security;
using System.Net.Sockets;
using System.Security.Authentication;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace VideoArchive;

public sealed record RemoteRequest(string Operation, int Version = 1, string Credential = "", string? Name = null,
    string? Path = null, int? Page = null, [property: JsonPropertyName("jobID")] Guid? JobId = null, bool? Selected = null,
    string? Recipe = null, string? Container = null, string? Revision = null);

public sealed record RemoteReply(string? Error = null, string? Credential = null, string? Name = null,
    RemoteDirectory? Directory = null, RemoteStatus? Status = null);

public sealed record RemoteDirectory(string? Path, string? Parent, RemoteFile[] Entries, bool HasMore);
public sealed record RemoteFile(string Path, string Name, bool Directory);

public sealed record RemoteStatus(string Phase, string Message, double Progress, string[] Sources, RemoteJob[] Jobs,
    bool HasMore, bool CanScan, bool CanStart, string Revision);
public sealed record RemoteJob(Guid Id, string Name, string State, bool Editable, bool Selected);
public sealed record RemotePeer(Guid Id, string Ip, string Name, string Fingerprint, string Credential);
public sealed record RemoteClient(Guid Id, string Name, string CredentialHash);

public sealed class RemoteTransport : IDisposable
{
    public const int Port = 47826;
    private const int FrameLimit = 512 * 1024;
    private static readonly JsonSerializerOptions Json = new(JsonSerializerDefaults.Web);
    private readonly TcpListener listener = new(IPAddress.IPv6Any, Port);
    private readonly CancellationTokenSource shutdown = new();
    private readonly X509Certificate2 certificate;
    private readonly Func<RemoteRequest, CancellationToken, Task<RemoteReply>> respond;
    private int active;

    public RemoteTransport(X509Certificate2 certificate, Func<RemoteRequest, CancellationToken, Task<RemoteReply>> respond)
    {
        this.certificate = certificate;
        this.respond = respond;
        try
        {
            listener.Server.DualMode = true;
            listener.Start(24);
        }
        catch
        {
            listener.Stop();
            shutdown.Dispose();
            throw;
        }
        _ = Accept(shutdown.Token);
    }

    public static byte[] MakeIdentity()
    {
        using var key = ECDsa.Create(ECCurve.NamedCurves.nistP256);
        var request = new CertificateRequest("CN=Media Archive Remote", key, HashAlgorithmName.SHA256);
        using var identity = request.CreateSelfSigned(DateTimeOffset.UtcNow.AddDays(-1), DateTimeOffset.UtcNow.AddYears(10));
        return identity.Export(X509ContentType.Pfx);
    }

    public static string Hash(ReadOnlySpan<byte> bytes) => Convert.ToHexStringLower(SHA256.HashData(bytes));

    public static async Task<RemoteReply> Exchange(IPAddress ip, string fingerprint, RemoteRequest request,
        CancellationToken cancel = default)
    {
        using var timeout = CancellationTokenSource.CreateLinkedTokenSource(cancel);
        timeout.CancelAfter(TimeSpan.FromSeconds(10));
        var token = timeout.Token;
        RemoteReply reply;
        try
        {
            using var client = new TcpClient(ip.AddressFamily);
            await client.ConnectAsync(ip, Port, token).ConfigureAwait(false);
            await using var stream = new SslStream(client.GetStream(), leaveInnerStreamOpen: false,
                (_, cert, _, _) => cert is not null && Hash(cert.GetRawCertData()) == fingerprint);
            await stream.AuthenticateAsClientAsync(new SslClientAuthenticationOptions
            {
                TargetHost = ip.ToString(),
                EnabledSslProtocols = SslProtocols.Tls13
            }, token).ConfigureAwait(false);
            await Send(stream, request, token).ConfigureAwait(false);
            reply = await Read<RemoteReply>(stream, token).ConfigureAwait(false);
        }
        catch (Exception error) when (error is IOException or SocketException or AuthenticationException or OperationCanceledException or JsonException)
        {
            cancel.ThrowIfCancellationRequested();
            throw new IOException("無法連線。請確認 IP、主機指紋及遠端裝置的連線設定。", error);
        }
        if (reply.Error is { } message) throw new InvalidOperationException(message);
        return reply;
    }

    private async Task Accept(CancellationToken cancel)
    {
        try
        {
            while (!cancel.IsCancellationRequested)
            {
                var client = await listener.AcceptTcpClientAsync(cancel).ConfigureAwait(false);
                if (Interlocked.Increment(ref active) <= 24) _ = Process(client, cancel);
                else
                {
                    client.Dispose();
                    Interlocked.Decrement(ref active);
                }
            }
        }
        catch (OperationCanceledException) when (cancel.IsCancellationRequested) { }
        catch (SocketException) when (cancel.IsCancellationRequested) { }
        catch (ObjectDisposedException) when (cancel.IsCancellationRequested) { }
        finally { certificate.Dispose(); }
    }

    private async Task Process(TcpClient client, CancellationToken cancel)
    {
        using var ownedClient = client;
        using var timeout = CancellationTokenSource.CreateLinkedTokenSource(cancel);
        timeout.CancelAfter(TimeSpan.FromSeconds(10));
        var token = timeout.Token;
        try
        {
            await using var stream = new SslStream(client.GetStream());
            await stream.AuthenticateAsServerAsync(new SslServerAuthenticationOptions
            {
                ServerCertificate = certificate,
                EnabledSslProtocols = SslProtocols.Tls13
            }, token).ConfigureAwait(false);
            var request = await Read<RemoteRequest>(stream, token).ConfigureAwait(false);
            var reply = await respond(request, token).ConfigureAwait(false);
            await Send(stream, reply, token).ConfigureAwait(false);
        }
        catch (Exception error) when (error is IOException or SocketException or AuthenticationException
            or OperationCanceledException or JsonException or ObjectDisposedException)
        {
            // A malformed, closed or timed-out connection affects only this request.
        }
        finally { Interlocked.Decrement(ref active); }
    }

    private static async Task<T> Read<T>(Stream stream, CancellationToken cancel)
    {
        var header = new byte[4];
        await stream.ReadExactlyAsync(header, cancel).ConfigureAwait(false);
        var length = BinaryPrimitives.ReadInt32BigEndian(header);
        if (length is < 1 or > FrameLimit) throw new InvalidDataException("遠端資料長度不正確。");
        var bytes = new byte[length];
        await stream.ReadExactlyAsync(bytes, cancel).ConfigureAwait(false);
        return JsonSerializer.Deserialize<T>(bytes, Json) ?? throw new InvalidDataException("遠端資料格式不正確。");
    }

    private static async Task Send<T>(Stream stream, T value, CancellationToken cancel)
    {
        var bytes = JsonSerializer.SerializeToUtf8Bytes(value, Json);
        if (bytes.Length > FrameLimit) throw new InvalidDataException("遠端資料長度不正確。");
        var header = new byte[4];
        BinaryPrimitives.WriteInt32BigEndian(header, bytes.Length);
        await stream.WriteAsync(header, cancel).ConfigureAwait(false);
        await stream.WriteAsync(bytes, cancel).ConfigureAwait(false);
    }

    public void Dispose()
    {
        shutdown.Cancel();
        listener.Stop();
        shutdown.Dispose();
    }
}
