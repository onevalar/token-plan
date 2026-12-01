using System.Net;
using System.Net.Http.Headers;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;

namespace TokenPlan.Core;

public record AntigravityOAuthPollResult(string Status, string? AccountId = null, string? Email = null, string? Label = null, string? Error = null);

public sealed class AntigravityOAuthSession : IDisposable
{
    const string ClientId = "1071006060591-tmhssin2h21lcre235vtolojh4g403ep.apps.googleusercontent.com";
    const string ClientSecret = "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";
    static readonly string Scopes = string.Join(" ", new[]
    {
        "https://www.googleapis.com/auth/cloud-platform",
        "https://www.googleapis.com/auth/userinfo.email",
        "https://www.googleapis.com/auth/userinfo.profile",
        "https://www.googleapis.com/auth/cclog",
        "https://www.googleapis.com/auth/experimentsandconfigs"
    });

    readonly object sync = new();
    readonly HttpClient http;
    readonly AntigravityAccountsStore store;
    readonly Func<CancellationToken, Task>? beforeSave;
    string? activeId;
    CancellationTokenSource? activeCts;
    TcpListener? activeListener;
    AntigravityOAuthPollResult activeResult = new("pending");
    public int CompletedGeneration { get; private set; }
    public string? LastCompletedGoogleId { get; private set; }
    public string? LastCompletedLabel { get; private set; }

    public AntigravityOAuthSession(AntigravityAccountsStore store, HttpClient? http = null, Func<CancellationToken, Task>? beforeSave = null)
    {
        this.store = store;
        this.http = http ?? new HttpClient { Timeout = TimeSpan.FromSeconds(15) };
        this.beforeSave = beforeSave;
    }

    public (string SessionId, string AuthUrl) Start(string label, string? expectedGoogleId)
    {
        CancelCurrent();
        var listener = new TcpListener(IPAddress.Loopback, 0);
        listener.Start(4);
        var port = ((IPEndPoint)listener.LocalEndpoint).Port;
        var sessionId = Guid.NewGuid().ToString("N");
        var state = Convert.ToHexString(RandomNumberGenerator.GetBytes(16)).ToLowerInvariant();
        var verifier = Base64Url(RandomNumberGenerator.GetBytes(32));
        var challenge = Base64Url(SHA256.HashData(Encoding.ASCII.GetBytes(verifier)));
        var redirectUri = $"http://127.0.0.1:{port}/auth/callback";
        var authUrl = "https://accounts.google.com/o/oauth2/v2/auth?" + string.Join("&", new[]
        {
            "client_id=" + Uri.EscapeDataString(ClientId),
            "redirect_uri=" + Uri.EscapeDataString(redirectUri),
            "response_type=code",
            "scope=" + Uri.EscapeDataString(Scopes),
            "access_type=offline",
            "prompt=" + Uri.EscapeDataString("select_account consent"),
            "state=" + Uri.EscapeDataString(state),
            "code_challenge=" + Uri.EscapeDataString(challenge),
            "code_challenge_method=S256"
        });
        var cts = new CancellationTokenSource(TimeSpan.FromMinutes(5));
        lock (sync)
        {
            activeId = sessionId;
            activeCts = cts;
            activeListener = listener;
            activeResult = new("pending");
        }
        _ = RunAsync(sessionId, listener, redirectUri, state, verifier, label.Trim(), expectedGoogleId, cts.Token);
        return (sessionId, authUrl);
    }

    public AntigravityOAuthPollResult Poll(string sessionId)
    {
        lock (sync)
        {
            if (activeId != sessionId) return new("failed", Error: "Sign-in session expired. Start sign-in again.");
            return activeResult;
        }
    }

    public void Cancel(string sessionId)
    {
        lock (sync)
        {
            if (activeId != sessionId) return;
        }
        CancelCurrent();
    }

    public void CancelCurrent()
    {
        CancellationTokenSource? cts;
        TcpListener? listener;
        lock (sync)
        {
            activeId = null;
            cts = activeCts; activeCts = null;
            listener = activeListener; activeListener = null;
        }
        try { listener?.Stop(); } catch { }
        try { cts?.Cancel(); cts?.Dispose(); } catch { }
    }

    async Task RunAsync(string sessionId, TcpListener listener, string redirectUri, string expectedState, string verifier, string label, string? expectedGoogleId, CancellationToken cancellation)
    {
        string? code = null;
        try
        {
            using var reg = cancellation.Register(() => { try { listener.Stop(); } catch { } });
            while (!cancellation.IsCancellationRequested)
            {
                using var client = await listener.AcceptTcpClientAsync(cancellation);
                using var stream = client.GetStream();
                var buffer = new byte[8192];
                var read = await stream.ReadAsync(buffer, cancellation);
                if (read <= 0) continue;
                var firstLine = Encoding.UTF8.GetString(buffer, 0, read).Split("\r\n")[0];
                var parts = firstLine.Split(' ');
                if (parts.Length < 2 || !Uri.TryCreate("http://127.0.0.1" + parts[1], UriKind.Absolute, out var uri))
                {
                    await ReplyHtml(stream, "400 Bad Request", "Invalid callback", "Please return to TokenPlan and try again.");
                    SetResult(sessionId, new("failed", Error: "Could not verify the browser sign-in callback. Try again."));
                    return;
                }
                if (uri.AbsolutePath != "/auth/callback")
                {
                    await ReplyHtml(stream, "404 Not Found", "Not Found", "");
                    continue;
                }
                var query = ParseQuery(uri.Query);
                if (query.GetValueOrDefault("state") != expectedState)
                {
                    await ReplyHtml(stream, "400 Bad Request", "Sign-in could not be verified", "Please return to TokenPlan and start sign-in again.");
                    SetResult(sessionId, new("failed", Error: "Could not verify the browser sign-in callback. Try again."));
                    return;
                }
                if (query.ContainsKey("error"))
                {
                    await ReplyHtml(stream, "200 OK", "Sign-in canceled", "You can close this tab and return to TokenPlan.");
                    SetResult(sessionId, new("failed", Error: "Google sign-in was canceled in the browser."));
                    return;
                }
                if (!query.TryGetValue("code", out code) || string.IsNullOrWhiteSpace(code))
                {
                    await ReplyHtml(stream, "400 Bad Request", "Missing authorization code", "Please return to TokenPlan and try signing in again.");
                    SetResult(sessionId, new("failed", Error: "Could not verify the browser sign-in callback. Try again."));
                    return;
                }
                await ReplyHtml(stream, "200 OK", "Google account connected", "Authorization is complete. You can close this tab and return to TokenPlan.");
                break;
            }
        }
        catch (Exception)
        {
            SetResult(sessionId, new("failed", Error: "Sign-in was canceled or timed out."));
            return;
        }
        finally { try { listener.Stop(); } catch { } }

        if (code == null) return;
        try
        {
            using var tokenRequest = new HttpRequestMessage(HttpMethod.Post, "https://oauth2.googleapis.com/token")
            {
                Content = new FormUrlEncodedContent(new Dictionary<string, string>
                {
                    ["client_id"] = ClientId,
                    ["client_secret"] = ClientSecret,
                    ["code"] = code,
                    ["redirect_uri"] = redirectUri,
                    ["code_verifier"] = verifier,
                    ["grant_type"] = "authorization_code"
                })
            };
            using var tokenResponse = await http.SendAsync(tokenRequest, cancellation);
            if (!tokenResponse.IsSuccessStatusCode)
            {
                SetResult(sessionId, new("failed", Error: (int)tokenResponse.StatusCode is >= 400 and < 500 ? "Google authorization expired before completion. Sign in again." : "Could not reach Google to finish signing in. Check your network and try again."));
                return;
            }
            using var tokenDoc = JsonDocument.Parse(await tokenResponse.Content.ReadAsStringAsync(cancellation));
            var access = UsageParser.String(tokenDoc.RootElement, "access_token");
            var refresh = UsageParser.String(tokenDoc.RootElement, "refresh_token");
            var expiresIn = tokenDoc.RootElement.TryGetProperty("expires_in", out var exp) && exp.TryGetDouble(out var sec) && double.IsFinite(sec) ? Math.Clamp(sec, 60, 86400) : 3600;
            if (string.IsNullOrWhiteSpace(access)) { SetResult(sessionId, new("failed", Error: "Could not reach Google to finish signing in. Check your network and try again.")); return; }

            using var infoRequest = new HttpRequestMessage(HttpMethod.Get, "https://www.googleapis.com/oauth2/v2/userinfo");
            infoRequest.Headers.Authorization = new AuthenticationHeaderValue("Bearer", access);
            using var infoResponse = await http.SendAsync(infoRequest, cancellation);
            if (!infoResponse.IsSuccessStatusCode) { SetResult(sessionId, new("failed", Error: "Signed in, but could not verify the Google account address. Try again.")); return; }
            using var infoDoc = JsonDocument.Parse(await infoResponse.Content.ReadAsStringAsync(cancellation));
            var email = UsageParser.String(infoDoc.RootElement, "email")?.Trim().ToLowerInvariant();
            if (string.IsNullOrWhiteSpace(email)) { SetResult(sessionId, new("failed", Error: "Signed in, but could not verify the Google account address. Try again.")); return; }
            var googleId = UsageParser.String(infoDoc.RootElement, "id")?.Trim() ?? email;

            if (expectedGoogleId != null && googleId != expectedGoogleId)
            {
                SetResult(sessionId, new("failed", Error: "Signed in to a different Google account. Choose the matching Google account and try again."));
                return;
            }

            var finalRefresh = refresh ?? store.Load(googleId)?.RefreshToken;
            if (string.IsNullOrWhiteSpace(finalRefresh))
            {
                SetResult(sessionId, new("failed", Error: "Google did not return a refresh credential. Sign in again and grant offline access."));
                return;
            }

            if (beforeSave != null) await beforeSave(cancellation);
            store.Upsert(new AntigravitySavedAccount(googleId, email, finalRefresh, access, DateTimeOffset.UtcNow.AddSeconds(expiresIn)));
            lock (sync)
            {
                if (activeId != sessionId) return;
                CompletedGeneration++;
                LastCompletedGoogleId = googleId;
                LastCompletedLabel = label;
                activeResult = new("completed", AccountId: googleId, Email: email, Label: label);
            }
        }
        catch (Exception)
        {
            SetResult(sessionId, new("failed", Error: "Could not reach Google to finish signing in. Check your network and try again."));
        }
    }

    void SetResult(string sessionId, AntigravityOAuthPollResult result)
    {
        lock (sync) { if (activeId == sessionId) activeResult = result; }
    }

    static Dictionary<string, string> ParseQuery(string query)
    {
        var map = new Dictionary<string, string>(StringComparer.Ordinal);
        foreach (var pair in query.TrimStart('?').Split('&', StringSplitOptions.RemoveEmptyEntries))
        {
            var idx = pair.IndexOf('=');
            if (idx > 0) map[Uri.UnescapeDataString(pair[..idx])] = Uri.UnescapeDataString(pair[(idx + 1)..]);
        }
        return map;
    }

    static async Task ReplyHtml(NetworkStream stream, string status, string title, string detail)
    {
        var html = $"<!doctype html><html lang=\"en\"><head><meta charset=\"utf-8\"><title>TokenPlan</title><style>body{{font-family:system-ui,sans-serif;display:flex;align-items:center;justify-content:center;min-height:100vh;margin:0;background:#fafafa;color:#18181b}}@media(prefers-color-scheme:dark){{body{{background:#141416;color:#f4f4f5}}}}.card{{max-width:400px;padding:28px 32px;border-radius:14px;border:1px solid rgba(128,128,128,.2);text-align:center}}h1{{font-size:18px;margin:0 0 8px}}p{{font-size:14px;opacity:.75;margin:0}}</style></head><body><div class=\"card\"><h1>{WebUtility.HtmlEncode(title)}</h1><p>{WebUtility.HtmlEncode(detail)}</p></div></body></html>";
        var body = Encoding.UTF8.GetBytes(html);
        var header = Encoding.ASCII.GetBytes($"HTTP/1.1 {status}\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: {body.Length}\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n");
        await stream.WriteAsync(header);
        await stream.WriteAsync(body);
    }

    static string Base64Url(byte[] bytes) => Convert.ToBase64String(bytes).TrimEnd('=').Replace('+', '-').Replace('/', '_');

    public void Dispose() => CancelCurrent();
}
