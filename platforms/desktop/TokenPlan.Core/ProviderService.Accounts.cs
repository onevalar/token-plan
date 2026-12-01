namespace TokenPlan.Core;
public sealed partial class ProviderService
{
    string? accountIdentityHint;
    public Func<ProviderResult, bool> IsAccountRemoved { get; set; } = _ => false;
    readonly System.Collections.Concurrent.ConcurrentDictionary<string, ProviderService> accountServices = new();
    public async Task<IReadOnlyList<ProviderResult>> RefreshAdditionalAccounts(string family, CancellationToken cancellation, string? primaryAntigravityIdentity = null)
    {
        if (family == "antigravity")
        {
            var saved = AntigravityAccounts.LoadAll();
            var extras = new List<ProviderResult>();
            foreach (var account in saved)
            {
                if (account.GoogleId == primaryAntigravityIdentity) continue;
                var refreshed = await RefreshSavedAntigravityAccount(account, primarySlot: false, cancellation);
                if (IsAccountRemoved(refreshed)) continue;
                extras.Add(refreshed with { Name = "Antigravity · " + account.Email });
            }
            return extras;
        }
        if (family is not ("claude" or "codex")) return Array.Empty<ProviderResult>();
        var home = userHome;
        var sources = AccountHomes.Discover(family, home, family == "claude" ? claudeHome : codexHome);
        var output = new List<ProviderResult>();
        var seen = new HashSet<string>(StringComparer.Ordinal);
        var primaryIdentity = family == "claude" ? ClaudeAccountMetadata.Read(claudeHome, userHome)?.Identity : null;
        foreach (var source in sources)
        {
            var metadata = family == "claude" && source.AuthFile == null ? ClaudeAccountMetadata.Read(source.Home, userHome) : null;
            if (metadata != null && (metadata.Identity == primaryIdentity && !source.Registered || !seen.Add(metadata.Identity))) continue;
            var key = family + "\0" + (source.AuthFile ?? source.Home);
            if (!accountServices.TryGetValue(key, out var service))
            {
                service = new(family == "codex" ? source.Home : codexHome, family == "claude" ? source.Home : claudeHome, handler: accountHandler, log: log, keys: Keys, userHome: userHome, alternateAuthFile: source.AuthFile, encodedAuth: source.Encoded, requestTimeout: http.Timeout, allowAuthRefresh: allowAuthRefresh && source.CanRefresh);
                accountServices[key] = service;
                service.RestoreCooldowns(ExportCooldowns());
            }
            service.accountIdentityHint = source.Identity;
            service.IsAccountRemoved = IsAccountRemoved;
            var result = await service.Refresh(family, cancellation);
            if (IsAccountRemoved(result)) continue;
            output.Add(result with { Name = ProviderCatalog.Get(family).Name + " · " + source.Label, AccountKey = family + ":" + Fingerprint(result.AccountIdentity ?? key), LoginDirectory = source.AuthFile == null && result.AccountIdentity != null ? Path.GetFullPath(source.Home) : null, AccountEmail = result.AccountEmail ?? (source.Encoded ? source.Label : null) });
        }
        return output.DistinctBy(r => r.CredentialFingerprint ?? r.Name).ToArray();
    }
}
