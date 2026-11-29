using System;
using System.Collections;
using System.Collections.Generic;
using System.IO;
using System.Net;
using System.Net.Http;
using System.Net.Http.Headers;
using System.Net.Sockets;
using System.Text;
using System.Threading;
using System.Threading.Tasks;

namespace OpenCodeDotbridge.CallbackV1
{
    public sealed class PolicyException : Exception
    {
        public string Code { get; private set; }
        public PolicyException(string code) : base(code) { Code = code; }
    }

    public sealed class Result
    {
        public bool ok { get; set; }
        public int status { get; set; }
        public string content { get; set; }
        public string reason { get; set; }
    }

    // Callback transport only. It never reads any OpenCode credentials.
    public static class Transport
    {
        public static bool IsPublicAddress(IPAddress value)
        {
            if (value == null) return false;
            var address = value.IsIPv4MappedToIPv6 ? value.MapToIPv4() : value;
            var bytes = address.GetAddressBytes();
            if (address.AddressFamily == AddressFamily.InterNetwork)
            {
                int a = bytes[0], b = bytes[1], c = bytes[2];
                if (a == 0 || a == 10 || a == 127 || a >= 224) return false;
                if (a == 100 && b >= 64 && b <= 127) return false;
                if (a == 169 && b == 254) return false;
                if (a == 172 && b >= 16 && b <= 31) return false;
                if (a == 192 && (b == 168 || (b == 0 && (c == 0 || c == 2)) || (b == 88 && c == 99))) return false;
                if (a == 198 && (b == 18 || b == 19 || (b == 51 && c == 100))) return false;
                if (a == 203 && b == 0 && c == 113) return false;
                return true;
            }
            if (address.AddressFamily != AddressFamily.InterNetworkV6 || address.ScopeId != 0) return false;
            if ((bytes[0] & 0xe0) != 0x20) return false; // Only global-unicast 2000::/3.
            if (bytes[0] == 0x20 && bytes[1] == 0x01 && bytes[2] <= 0x01) return false; // Special-purpose 2001::/23.
            if (bytes[0] == 0x20 && bytes[1] == 0x01 && bytes[2] == 0x0d && bytes[3] == 0xb8) return false;
            if (bytes[0] == 0x20 && bytes[1] == 0x02) return false; // 6to4 can embed non-public IPv4.
            if (bytes[0] == 0x3f && bytes[1] == 0xff && (bytes[2] & 0xf0) == 0) return false;
            return true;
        }

        public static Uri ValidateUri(string value)
        {
            Uri uri;
            if (!Uri.TryCreate(value, UriKind.Absolute, out uri) || uri.Scheme != "https" ||
                !String.IsNullOrEmpty(uri.UserInfo) || !String.IsNullOrEmpty(uri.Fragment) || String.IsNullOrEmpty(uri.Host))
                throw new PolicyException("invalid_https_callback");
            return uri;
        }

        public static async ValueTask<Stream> ConnectPinnedAsync(
            string host, int port,
            Func<string, CancellationToken, Task<IPAddress[]>> resolve,
            Func<IPAddress, int, CancellationToken, Task<Stream>> connect,
            CancellationToken cancellation)
        {
            var addresses = await resolve(host, cancellation).ConfigureAwait(false);
            if (addresses == null || addresses.Length == 0) throw new PolicyException("dns_empty");
            // Validate the whole answer before opening any socket. No second DNS lookup.
            foreach (var address in addresses)
                if (!IsPublicAddress(address)) throw new PolicyException("non_public_callback_address");
            foreach (var candidate in addresses)
            {
                cancellation.ThrowIfCancellationRequested();
                var address = candidate.IsIPv4MappedToIPv6 ? candidate.MapToIPv4() : candidate;
                try { return await connect(address, port, cancellation).ConfigureAwait(false); }
                catch (OperationCanceledException) { throw; }
                catch (SocketException) { }
                catch (IOException) { }
            }
            throw new PolicyException("callback_connect_failed");
        }

        private static async Task<Stream> OpenSocketAsync(IPAddress address, int port, CancellationToken cancellation)
        {
            var socket = new Socket(address.AddressFamily, SocketType.Stream, ProtocolType.Tcp);
            try
            {
                await socket.ConnectAsync(new IPEndPoint(address, port), cancellation).ConfigureAwait(false);
                return new NetworkStream(socket, true);
            }
            catch { socket.Dispose(); throw; }
        }

        public static SocketsHttpHandler CreateHandler()
        {
            var handler = new SocketsHttpHandler { AllowAutoRedirect = false, UseProxy = false, UseCookies = false };
            handler.ConnectCallback = (context, cancellation) => ConnectPinnedAsync(
                context.DnsEndPoint.Host, context.DnsEndPoint.Port,
                (host, token) => Dns.GetHostAddressesAsync(host, token), OpenSocketAsync, cancellation);
            // Leave SSL certificate validation and SNI untouched: HttpClient uses the original HTTPS URI.
            return handler;
        }

        public static Result Post(string url, IDictionary headers, byte[] body, int timeoutSeconds)
        {
            return PostAsync(url, headers, body, timeoutSeconds).GetAwaiter().GetResult();
        }

        private static PolicyException FindPolicyException(Exception exception)
        {
            for (var current = exception; current != null; current = current.InnerException)
            {
                var policy = current as PolicyException;
                if (policy != null) return policy;
                var aggregate = current as AggregateException;
                if (aggregate != null)
                {
                    foreach (var inner in aggregate.Flatten().InnerExceptions)
                    {
                        var nested = FindPolicyException(inner);
                        if (nested != null) return nested;
                    }
                }
            }
            return null;
        }

        private static async Task<Result> PostAsync(string url, IDictionary headers, byte[] body, int timeoutSeconds)
        {
            try
            {
                if (body == null || body.Length > 262144) throw new PolicyException("payload_too_large");
                var uri = ValidateUri(url);
                using (var cancellation = new CancellationTokenSource(TimeSpan.FromSeconds(Math.Max(1, Math.Min(60, timeoutSeconds)))))
                using (var handler = CreateHandler())
                using (var client = new HttpClient(handler))
                using (var request = new HttpRequestMessage(HttpMethod.Post, uri))
                {
                    client.Timeout = Timeout.InfiniteTimeSpan;
                    request.Content = new ByteArrayContent(body);
                    request.Content.Headers.ContentType = new MediaTypeHeaderValue("application/json");
                    var permitted = new HashSet<string>(StringComparer.OrdinalIgnoreCase) {
                        "webhook-id", "webhook-timestamp", "webhook-signature", "X-MCP-Subscription-Id"
                    };
                    if (headers == null) throw new PolicyException("invalid_webhook_headers");
                    foreach (DictionaryEntry entry in headers)
                    {
                        var name = entry.Key as string;
                        var value = entry.Value as string;
                        if (name == null || !permitted.Contains(name) || value == null || value.Contains("\r") || value.Contains("\n"))
                            throw new PolicyException("invalid_webhook_headers");
                        request.Headers.Add(name, value);
                    }
                    using (var response = await client.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, cancellation.Token).ConfigureAwait(false))
                    using (var stream = await response.Content.ReadAsStreamAsync(cancellation.Token).ConfigureAwait(false))
                    using (var output = new MemoryStream())
                    {
                        var buffer = new byte[4096];
                        int count;
                        while ((count = await stream.ReadAsync(buffer.AsMemory(0, buffer.Length), cancellation.Token).ConfigureAwait(false)) != 0)
                        {
                            if (output.Length + count > 16384) throw new PolicyException("callback_response_too_large");
                            output.Write(buffer, 0, count);
                        }
                        return new Result { ok = response.IsSuccessStatusCode, status = (int)response.StatusCode,
                            content = Encoding.UTF8.GetString(output.ToArray()), reason = "" };
                    }
                }
            }
            catch (PolicyException exception) { return new Result { ok = false, status = 0, content = "", reason = exception.Code }; }
            catch (OperationCanceledException) { return new Result { ok = false, status = 0, content = "", reason = "callback_timeout" }; }
            catch (Exception exception)
            {
                var policy = FindPolicyException(exception);
                if (policy != null) return new Result { ok = false, status = 0, content = "", reason = policy.Code };
                return new Result { ok = false, status = 0, content = "", reason = "callback_network_or_tls_failed" };
            }
        }
    }
}
