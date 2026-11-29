namespace OpenCodeDotbridge.CallbackV1
{
    public static class Smoke
    {
        public static string[] Run()
        {
            var passed = new System.Collections.Generic.List<string>();
            foreach (var text in new[] { "0.0.0.0", "10.0.0.1", "127.0.0.1", "169.254.1.1", "172.16.1.1", "192.168.1.1", "100.64.0.1", "192.0.2.1", "198.18.0.1", "198.51.100.1", "203.0.113.1", "224.0.0.1", "255.255.255.255", "::1", "::ffff:127.0.0.1", "fc00::1", "fe80::1", "2001:db8::1", "2002:7f00:1::", "3fff::1" })
                if (Transport.IsPublicAddress(System.Net.IPAddress.Parse(text))) throw new System.Exception("Non-public address accepted");
            passed.Add("20 non-public/special/mapped address cases rejected");
            foreach (var text in new[] { "1.1.1.1", "8.8.8.8", "2606:4700:4700::1111" })
                if (!Transport.IsPublicAddress(System.Net.IPAddress.Parse(text))) throw new System.Exception("Public address rejected");
            passed.Add("Public IPv4/IPv6 validator cases accepted without network");
            foreach (var text in new[] { "http://callback.example/", "https://user:pass@callback.example/", "https://callback.example/#fragment" })
            {
                bool rejected = false;
                try { Transport.ValidateUri(text); } catch (PolicyException) { rejected = true; }
                if (!rejected) throw new System.Exception("Unsafe callback URI accepted");
            }
            passed.Add("Scheme, userinfo, and fragment rejected");
            int dnsCalls = 0, connects = 0;
            System.Net.IPAddress connected = null;
            var stream = Transport.ConnectPinnedAsync("callback.example", 443,
                (host, token) => { dnsCalls++; return System.Threading.Tasks.Task.FromResult(new[] { System.Net.IPAddress.Parse("1.1.1.1") }); },
                (address, port, token) => { connects++; connected = address; return System.Threading.Tasks.Task.FromResult<System.IO.Stream>(new System.IO.MemoryStream()); },
                System.Threading.CancellationToken.None).GetAwaiter().GetResult();
            stream.Dispose();
            if (dnsCalls != 1 || connects != 1 || connected.ToString() != "1.1.1.1") throw new System.Exception("Connection was not pinned to the validated result");
            passed.Add("Injected connection receives resolved IP once; no second DNS lookup");
            connects = 0;
            bool privateRejected = false;
            try
            {
                Transport.ConnectPinnedAsync("callback.example", 443,
                    (host, token) => System.Threading.Tasks.Task.FromResult(new[] { System.Net.IPAddress.Parse("1.1.1.1"), System.Net.IPAddress.Parse("127.0.0.1") }),
                    (address, port, token) => { connects++; return System.Threading.Tasks.Task.FromResult<System.IO.Stream>(new System.IO.MemoryStream()); },
                    System.Threading.CancellationToken.None).GetAwaiter().GetResult();
            }
            catch (PolicyException) { privateRejected = true; }
            if (!privateRejected || connects != 0) throw new System.Exception("Mixed public/private answer reached a socket");
            passed.Add("Mixed DNS answer rejected before any connect");
            using (var handler = Transport.CreateHandler())
            {
                if (handler.AllowAutoRedirect || handler.UseProxy || handler.UseCookies || handler.ConnectCallback == null || handler.SslOptions.RemoteCertificateValidationCallback != null)
                    throw new System.Exception("Handler weakened transport or certificate policy");
            }
            passed.Add("Redirects/proxies/cookies off; default TLS validation remains intact");
            var tooLarge = Transport.Post("https://callback.example/", new System.Collections.Hashtable(), new byte[262145], 1);
            if (tooLarge.ok || tooLarge.reason != "payload_too_large") throw new System.Exception("Payload guard failed");
            passed.Add("Oversized payload rejected before network");
            return passed.ToArray();
        }
    }
}
