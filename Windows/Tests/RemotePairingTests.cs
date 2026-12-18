using System.Net;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using VideoArchive;

internal static class RemotePairingTests
{
    public static async Task Run()
    {
        const string pin = "018370";
        var token = Convert.ToHexStringLower(RandomNumberGenerator.GetBytes(32));
        var accepted = 0;
        var identity = X509CertificateLoader.LoadPkcs12(RemoteTransport.MakeIdentity(), null, X509KeyStorageFlags.UserKeySet);
        var fingerprint = RemoteTransport.Hash(identity.RawData);
        using var host = new RemoteTransport(identity,
            (request, _) => Task.FromResult(request.Credential == token
                ? new RemoteReply(Name: "驗證主機") : new RemoteReply(Error: "裝置尚未配對。")),
            _ => Task.FromResult(pin),
            (presentedPin, client, _, _) =>
            {
                if (presentedPin != pin || client != "驗證操作端") throw new InvalidOperationException("Unexpected pairing proof.");
                Interlocked.Increment(ref accepted);
                return Task.FromResult(new RemoteReply(Credential: token, Name: "驗證主機"));
            },
            new IPEndPoint(IPAddress.Loopback, 0));

        try
        {
            _ = await RemoteTransport.Pair(IPAddress.Loopback, "918370", "驗證操作端", port: host.LocalPort);
            throw new Exception("Incorrect PIN was accepted.");
        }
        catch (InvalidOperationException error) when (error.Message.Contains("PIN", StringComparison.Ordinal)) { }

        var (reply, observed) = await RemoteTransport.Pair(IPAddress.Loopback, pin, "驗證操作端", port: host.LocalPort);
        if (accepted != 1 || observed != fingerprint || reply.Credential != token)
            throw new Exception("PIN-only pairing did not authenticate the Windows host.");

        var status = await RemoteTransport.Exchange(IPAddress.Loopback, observed,
            new RemoteRequest("status", Credential: reply.Credential), port: host.LocalPort);
        if (status.Name != "驗證主機") throw new Exception("The paired device could not reconnect.");
        Console.WriteLine("PASS: Windows TLS 1.3 PIN pairing, incorrect PIN rejection and authenticated reconnect.");
    }
}
