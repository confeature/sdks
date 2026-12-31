// SPDX-License-Identifier: MIT

using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Net.Security;
using System.Net.Sockets;
using System.Security.Authentication;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using System.Text;
using System.Threading;
using System.Threading.Tasks;

namespace Confeature.Client.Tests.TestUtils;

/// <summary>A request <see cref="LoopbackServer"/> received.</summary>
/// <param name="Number">Its rank on that server, from 1.</param>
/// <param name="Target">The request target exactly as sent.</param>
/// <param name="Headers">The headers, by case-insensitive name.</param>
internal sealed record LoopbackRequest(int Number, string Target, IReadOnlyDictionary<string, string> Headers);

/// <summary>The part of an answer that never ends.</summary>
internal enum LoopbackStall
{
    None,
    InHeaders,
    InBody,
}

/// <summary>What <see cref="LoopbackServer"/> answers.</summary>
/// <param name="Status">The status code.</param>
/// <param name="Headers">The headers, <c>Content-Length</c> excluded.</param>
/// <param name="Body">The body; <c>null</c> is an empty one.</param>
/// <param name="Stall">Where the answer stops coming, the connection left open.</param>
internal sealed record LoopbackReply(
    int Status,
    IReadOnlyDictionary<string, string>? Headers = null,
    byte[]? Body = null,
    LoopbackStall Stall = LoopbackStall.None)
{
    /// <summary>A redirect to <paramref name="location"/>.</summary>
    public static LoopbackReply Redirect(string location, int status = 302) =>
        new(status, new Dictionary<string, string> { ["Location"] = location });
}

/// <summary>
/// An HTTP/1.1 server on 127.0.0.1, in clear text or over TLS with its own
/// certificate, that records every request it receives.
/// </summary>
internal sealed class LoopbackServer : IDisposable
{
    private readonly TcpListener _listener = new(IPAddress.Loopback, 0);
    private readonly CancellationTokenSource _stopped = new();
    private readonly ConcurrentQueue<LoopbackRequest> _requests = new();
    private readonly Func<LoopbackRequest, LoopbackReply> _respond;
    private readonly X509Certificate2? _certificate;
    private int _received;

    public LoopbackServer(bool tls, Func<LoopbackRequest, LoopbackReply> respond)
    {
        _respond = respond;
        _certificate = tls ? CreateCertificate() : null;
        _listener.Start();
        var port = ((IPEndPoint)_listener.LocalEndpoint).Port;
        Authority = "127.0.0.1:" + port.ToString(CultureInfo.InvariantCulture);
        _ = Task.Run(AcceptLoopAsync);
    }

    /// <summary><c>http</c> or <c>https</c>.</summary>
    public string Scheme => _certificate is null ? "http" : "https";

    /// <summary>The host and port.</summary>
    public string Authority { get; }

    public string BaseUrl => Scheme + "://" + Authority;

    /// <summary>The requests received so far, oldest first.</summary>
    public IReadOnlyList<LoopbackRequest> Requests => _requests.ToList();

    /// <summary>
    /// The handler sdk-dotnet builds for its own client, made to trust this
    /// server's certificate and no other.
    /// </summary>
    public HttpClientHandler TrustedSdkHandler()
    {
        var handler = Confeature.Client.Internal.ConfigFetcher.CreateHandler();
        handler.ServerCertificateCustomValidationCallback =
            (_, sent, _, _) => sent is not null && sent.Thumbprint == _certificate?.Thumbprint;
        return handler;
    }

    public void Dispose()
    {
        _stopped.Cancel();
        _listener.Stop();
        _certificate?.Dispose();
    }

    private static X509Certificate2 CreateCertificate()
    {
        using var key = ECDsa.Create(ECCurve.NamedCurves.nistP256);
        var request = new CertificateRequest("CN=127.0.0.1", key, HashAlgorithmName.SHA256);
        var now = DateTimeOffset.UtcNow;
        using var created = request.CreateSelfSigned(now.AddDays(-1), now.AddDays(1));

        // Windows cannot serve TLS with the key as created; reloading it can.
        var pfx = created.Export(X509ContentType.Pfx);
#if NET9_0_OR_GREATER
        return X509CertificateLoader.LoadPkcs12(pfx, null);
#else
        return new X509Certificate2(pfx);
#endif
    }

    private async Task AcceptLoopAsync()
    {
        while (!_stopped.IsCancellationRequested)
        {
            TcpClient client;
            try
            {
                client = await _listener.AcceptTcpClientAsync(_stopped.Token).ConfigureAwait(false);
            }
            catch (Exception ex) when (ex is OperationCanceledException or ObjectDisposedException or SocketException)
            {
                return;
            }

            _ = Task.Run(() => ServeAsync(client));
        }
    }

    private async Task ServeAsync(TcpClient client)
    {
        using (client)
        {
            try
            {
                Stream stream = client.GetStream();
                if (_certificate is not null)
                {
                    var tls = new SslStream(stream);
                    await tls.AuthenticateAsServerAsync(_certificate).ConfigureAwait(false);
                    stream = tls;
                }

                await using (stream.ConfigureAwait(false))
                {
                    if (await ReadRequestAsync(stream).ConfigureAwait(false) is { } request)
                    {
                        _requests.Enqueue(request);
                        await WriteReplyAsync(stream, _respond(request)).ConfigureAwait(false);
                    }
                }
            }
            catch (Exception ex) when (ex is IOException or AuthenticationException or OperationCanceledException)
            {
                // The client left, or the test ended: there is nobody to answer.
            }
        }
    }

    private async Task<LoopbackRequest?> ReadRequestAsync(Stream stream)
    {
        using var reader = new StreamReader(stream, Encoding.ASCII, false, 1024, leaveOpen: true);
        var requestLine = await reader.ReadLineAsync(_stopped.Token).ConfigureAwait(false);
        if (string.IsNullOrEmpty(requestLine))
        {
            return null;
        }

        var headers = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        while (await reader.ReadLineAsync(_stopped.Token).ConfigureAwait(false) is { Length: > 0 } line)
        {
            var colon = line.IndexOf(':', StringComparison.Ordinal);
            headers[line[..colon]] = line[(colon + 1)..].Trim();
        }

        return new LoopbackRequest(Interlocked.Increment(ref _received), requestLine.Split(' ')[1], headers);
    }

    private async Task WriteReplyAsync(Stream stream, LoopbackReply reply)
    {
        var body = reply.Body ?? Array.Empty<byte>();
        var head = new StringBuilder("HTTP/1.1 ").Append(reply.Status).Append(" Answer\r\nConnection: close\r\n");
        foreach (var header in reply.Headers ?? new Dictionary<string, string>())
        {
            head.Append(header.Key).Append(": ").Append(header.Value).Append("\r\n");
        }

        head.Append("Content-Length: ").Append(body.Length).Append("\r\n\r\n");
        var answer = Encoding.ASCII.GetBytes(head.ToString()).Concat(body).ToArray();
        var sent = reply.Stall switch
        {
            LoopbackStall.InHeaders => 10,
            LoopbackStall.InBody => answer.Length - 1,
            _ => answer.Length,
        };
        await stream.WriteAsync(answer.AsMemory(0, sent), _stopped.Token).ConfigureAwait(false);
        await stream.FlushAsync(_stopped.Token).ConfigureAwait(false);
        if (reply.Stall != LoopbackStall.None)
        {
            await Task.Delay(Timeout.Infinite, _stopped.Token).ConfigureAwait(false);
        }
    }
}
