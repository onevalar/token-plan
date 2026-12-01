using System.Net.Http.Headers;
using System.Text;
using System.Text.Json;
namespace TokenPlan.Core;
public sealed partial class ProviderService
{
    readonly Dictionary<string, (string Token, DateTimeOffset Expiry)> antigravityTokens = new();
    readonly Dictionary<string, (string GoogleId, string Email)> antigravityIdentities = new();
    async Task<ProviderResult> RefreshAntigravity(CancellationToken cancellation)
    {
        var saved = AntigravityAccounts.LoadAll();
        if (saved.Count > 0)
        {
            try { return await RefreshAntigravityCloud(cancellation, resolveIdentity: true); }
            catch (ProviderFailure) when (saved.Count > 0)
            {
                return await RefreshSavedAntigravityAccount(saved[0], primarySlot: true, cancellation);
            }
        }
        var local = await RefreshAntigravityLocal(cancellation);
        if (local?.Snapshot?.Windows.Any(w => w.Label == "Argon Weekly") == true) return local;
        try { return await RefreshAntigravityCloud(cancellation, resolveIdentity: false); }
        catch (Exception e) when (local != null && e is ProviderFailure or SystemCredentialException or IOException or JsonException or HttpRequestException or InvalidDataException)
        {
            log("antigravity", "CLI quota unavailable; retaining local language-server quota.");
            return local;
        }
    }
    public async Task SnapshotAntigravitySystemLogin(CancellationToken cancellation)
    {
        try
        {
            var raw = await credentialReader("gemini", "antigravity", cancellation);
            if (raw == null) return;
            var login = AntigravityUsage.ParseLogin(raw);
            if (string.IsNullOrWhiteSpace(login.RefreshToken)) return;
            var fingerprint = Fingerprint(login.RefreshToken);
            var access = login.AccessToken;
            DateTimeOffset? expiry = login.ExpiresAt;
            if (string.IsNullOrWhiteSpace(access) || expiry < DateTimeOffset.UtcNow.AddSeconds(60))
            {
                var renewed = await RenewAntigravityToken(login.RefreshToken, "antigravity" + fingerprint, cancellation);
                access = renewed.Token; expiry = renewed.Expiry;
            }
            var identity = await ResolveAntigravityIdentity(fingerprint, access!, cancellation);
            if (identity != null) AntigravityAccounts.Upsert(new(identity.Value.GoogleId, identity.Value.Email, login.RefreshToken, access, expiry));
        }
        catch { }
    }
    async Task<ProviderResult> RefreshAntigravityCloud(CancellationToken cancellation, bool resolveIdentity = false)
    {
        string? raw;
        try { raw = await credentialReader("gemini", "antigravity", cancellation); }
        catch (SystemCredentialException e) { throw new ProviderFailure(e.Message); }
        catch (IOException) { throw new ProviderFailure("System credentials could not be read. Open Antigravity and refresh, or check your login keyring."); }
        if (raw == null) throw new ProviderFailure("Sign in with Antigravity, then refresh.");
        var login = AntigravityUsage.ParseLogin(raw);
        var fingerprint = Fingerprint(login.RefreshToken ?? login.AccessToken!); attemptIdentities["antigravity"] = fingerprint; var cooldown = "antigravity" + fingerprint; CheckCooldown(cooldown);
        var access = login.AccessToken;
        if (antigravityTokens.TryGetValue(fingerprint, out var cached) && cached.Expiry > DateTimeOffset.UtcNow.AddSeconds(60)) access = cached.Token;
        else if (string.IsNullOrWhiteSpace(access) || login.ExpiresAt < DateTimeOffset.UtcNow.AddSeconds(60)) access = (await RenewAntigravityToken(login.RefreshToken, cooldown, cancellation)).Token;
        var snapshot = await FetchAntigravityQuotaWithToken(() => access!, async () => { access = (await RenewAntigravityToken(login.RefreshToken, cooldown, cancellation)).Token; return access; }, cooldown, cancellation);
        (string GoogleId, string Email)? identity = null;
        if (resolveIdentity && !string.IsNullOrWhiteSpace(access))
        {
            identity = await ResolveAntigravityIdentity(fingerprint, access, cancellation);
            if (identity != null && !string.IsNullOrWhiteSpace(login.RefreshToken))
                AntigravityAccounts.Upsert(new(identity.Value.GoogleId, identity.Value.Email, login.RefreshToken, access, antigravityTokens.TryGetValue(fingerprint, out var c) ? c.Expiry : login.ExpiresAt));
        }
        return new("antigravity", "Antigravity", snapshot, null, fingerprint, AccountEmail: identity?.Email, AccountIdentity: identity?.GoogleId);
    }
    internal async Task<ProviderResult> RefreshSavedAntigravityAccount(AntigravitySavedAccount account, bool primarySlot, CancellationToken cancellation)
    {
        var fingerprint = Fingerprint(account.RefreshToken);
        var cooldown = "antigravity" + fingerprint;
        var key = primarySlot ? null : "antigravity:" + Fingerprint(account.GoogleId)[..16].ToLowerInvariant();
        try
        {
            CheckCooldown(cooldown);
            var access = account.AccessToken;
            if (string.IsNullOrWhiteSpace(access) || !(account.ExpiresAt > DateTimeOffset.UtcNow.AddSeconds(60)))
            {
                var renewed = await RenewAntigravityToken(account.RefreshToken, cooldown, cancellation);
                access = renewed.Token;
                AntigravityAccounts.Upsert(account with { AccessToken = renewed.Token, ExpiresAt = renewed.Expiry });
            }
            var snapshot = await FetchAntigravityQuotaWithToken(() => access!, async () =>
            {
                var renewed = await RenewAntigravityToken(account.RefreshToken, cooldown, cancellation);
                access = renewed.Token;
                AntigravityAccounts.Upsert(account with { AccessToken = renewed.Token, ExpiresAt = renewed.Expiry });
                return access;
            }, cooldown, cancellation);
            return new("antigravity", "Antigravity", snapshot, null, fingerprint, AccountKey: key, AccountEmail: account.Email, AccountIdentity: account.GoogleId);
        }
        catch (ProviderFailure e)
        {
            var message = e.Message.Contains("Sign in") || e.Message.Contains("expired") ? "Google sign-in expired for this Antigravity account. Sign in again to refresh." : e.Message;
            return new("antigravity", "Antigravity", null, message, fingerprint, AccountKey: key, AccountEmail: account.Email, AccountIdentity: account.GoogleId);
        }
        catch (HttpRequestException e)
        {
            return new("antigravity", "Antigravity", null, NetworkError(e), fingerprint, AccountKey: key, AccountEmail: account.Email, AccountIdentity: account.GoogleId);
        }
        catch (Exception)
        {
            return new("antigravity", "Antigravity", null, "Antigravity usage is temporarily unavailable. Try again shortly.", fingerprint, AccountKey: key, AccountEmail: account.Email, AccountIdentity: account.GoogleId);
        }
    }
    async Task<(string Token, DateTimeOffset Expiry)> RenewAntigravityToken(string? refreshToken, string cooldown, CancellationToken cancellation)
    {
        if (string.IsNullOrWhiteSpace(refreshToken)) throw new ProviderFailure("Sign in with Antigravity, then refresh.");
        using var request = new HttpRequestMessage(HttpMethod.Post, "https://oauth2.googleapis.com/token");
        // Installed-app client values also shipped by the Mac implementation; not user credentials.
        request.Content = new FormUrlEncodedContent(new Dictionary<string, string> { ["client_id"] = "1071006060591-tmhssin2h21lcre235vtolojh4g403ep.apps.googleusercontent.com", ["client_secret"] = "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", ["refresh_token"] = refreshToken, ["grant_type"] = "refresh_token" });
        using var payload = JsonDocument.Parse(await Fetch(request, cooldown, cancellation));
        var token = UsageParser.String(payload.RootElement, "access_token");
        if (string.IsNullOrWhiteSpace(token)) throw new InvalidDataException();
        var lifetime = payload.RootElement.TryGetProperty("expires_in", out var expires) && expires.TryGetDouble(out var seconds) && double.IsFinite(seconds) ? Math.Clamp(seconds, 0, 86400) : 3600;
        var expiry = DateTimeOffset.UtcNow.AddSeconds(lifetime);
        var fp = Fingerprint(refreshToken);
        antigravityTokens[fp] = (token, expiry);
        return (token, expiry);
    }
    async Task<UsageSnapshot> FetchAntigravityQuotaWithToken(Func<string> getAccess, Func<Task<string>> renew, string cooldown, CancellationToken cancellation)
    {
        async Task<string> Call(string path, string body, CancellationToken? metadataToken = null)
        {
            using var request = new HttpRequestMessage(HttpMethod.Post, "https://daily-cloudcode-pa.googleapis.com/v1internal:" + path);
            request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", getAccess());
            request.Headers.TryAddWithoutValidation("User-Agent", "antigravity/cli/1.3.6");
            request.Content = new StringContent(body, Encoding.UTF8, "application/json");
            return await Fetch(request, metadataToken.HasValue ? cooldown + ":metadata" : cooldown, metadataToken ?? cancellation);
        }
        string summary;
        try { summary = await Call("retrieveUserQuotaSummary", "{}"); }
        catch (ProviderFailure e) when (e.Message == "Your session has expired. Sign in with the CLI again.") { await renew(); summary = await Call("retrieveUserQuotaSummary", "{}"); }
        var snapshot = AntigravityUsage.Parse(summary, DateTimeOffset.UtcNow);
        using var metadataDeadline = OptionalMetadataDeadline(cancellation);
        try
        {
            using var profile = JsonDocument.Parse(await Call("loadCodeAssist", "{}", metadataDeadline.Token));
            var root = profile.RootElement;
            snapshot = snapshot with { Plan = UsageParser.String(KeyUsageParser.Field(root, "paidTier"), "name") ?? UsageParser.String(KeyUsageParser.Field(root, "currentTier"), "name") };
        }
        catch (OperationCanceledException) when (!cancellation.IsCancellationRequested) { log("antigravity", "Account plan timed out; keeping quota."); }
        catch (Exception e) when (e is ProviderFailure or JsonException or HttpRequestException or InvalidDataException) { log("antigravity", "Plan name could not be fetched; quota is available."); }
        return snapshot;
    }
    async Task<(string GoogleId, string Email)?> ResolveAntigravityIdentity(string fingerprint, string accessToken, CancellationToken cancellation)
    {
        if (antigravityIdentities.TryGetValue(fingerprint, out var cached)) return cached;
        var saved = AntigravityAccounts.LoadAll().FirstOrDefault(a => Fingerprint(a.RefreshToken) == fingerprint);
        if (saved != null) { var entry = (saved.GoogleId, saved.Email); antigravityIdentities[fingerprint] = entry; return entry; }
        using var deadline = OptionalMetadataDeadline(cancellation);
        try
        {
            using var request = new HttpRequestMessage(HttpMethod.Get, "https://www.googleapis.com/oauth2/v2/userinfo");
            request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", accessToken);
            using var doc = JsonDocument.Parse(await Fetch(request, "antigravity" + fingerprint + ":userinfo", deadline.Token));
            var email = UsageParser.String(doc.RootElement, "email")?.Trim().ToLowerInvariant();
            if (string.IsNullOrWhiteSpace(email)) return null;
            var id = UsageParser.String(doc.RootElement, "id")?.Trim() ?? email;
            var entry = (id, email);
            antigravityIdentities[fingerprint] = entry;
            return entry;
        }
        catch { return null; }
    }
}
