using System.Security.Cryptography;
using System.Text;
using System.Text.Json;

namespace TokenPlan.Core;

public record AntigravitySavedAccount(string GoogleId, string Email, string RefreshToken, string? AccessToken = null, DateTimeOffset? ExpiresAt = null);

public sealed class AntigravityAccountsStore
{
    readonly string file;
    readonly object sync = new();

    public AntigravityAccountsStore(string? directory = null)
    {
        var folder = directory ?? Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "TokenPlan", "credentials");
        file = Path.Combine(folder, "antigravity-accounts.json");
    }

    public IReadOnlyList<AntigravitySavedAccount> LoadAll()
    {
        lock (sync)
        {
            if (!File.Exists(file)) return Array.Empty<AntigravitySavedAccount>();
            if (new FileInfo(file).Length > 512 * 1024) return Array.Empty<AntigravitySavedAccount>();
            try
            {
                var bytes = File.ReadAllBytes(file);
                if (bytes.AsSpan().StartsWith("TPK1"u8)) bytes = WindowsCredentialProtection.Transform(bytes[4..], protect: false);
                var list = JsonSerializer.Deserialize<AntigravitySavedAccount[]>(bytes) ?? Array.Empty<AntigravitySavedAccount>();
                return list.Where(a => !string.IsNullOrWhiteSpace(a.GoogleId) && !string.IsNullOrWhiteSpace(a.RefreshToken)).ToArray();
            }
            catch
            {
                return Array.Empty<AntigravitySavedAccount>();
            }
        }
    }

    public AntigravitySavedAccount? Load(string googleId) => LoadAll().FirstOrDefault(a => a.GoogleId == googleId);

    public void Upsert(AntigravitySavedAccount entry)
    {
        if (string.IsNullOrWhiteSpace(entry.GoogleId) || string.IsNullOrWhiteSpace(entry.RefreshToken))
            throw new InvalidDataException("Invalid Antigravity account credential");
        lock (sync)
        {
            var current = LoadAll().ToList();
            var normalized = entry with { GoogleId = entry.GoogleId.Trim(), Email = entry.Email.Trim().ToLowerInvariant(), RefreshToken = entry.RefreshToken.Trim() };
            var index = current.FindIndex(a => a.GoogleId == normalized.GoogleId);
            if (index >= 0) current[index] = normalized;
            else current.Add(normalized);
            WriteAll(current);
        }
    }

    public void Remove(string googleId)
    {
        lock (sync)
        {
            var current = LoadAll();
            var next = current.Where(a => a.GoogleId != googleId).ToArray();
            if (next.Length == current.Count) return;
            if (next.Length == 0)
            {
                if (File.Exists(file)) File.Delete(file);
                return;
            }
            WriteAll(next);
        }
    }

    void WriteAll(IReadOnlyList<AntigravitySavedAccount> accounts)
    {
        var dir = Path.GetDirectoryName(file)!;
        Directory.CreateDirectory(dir);
        if (!OperatingSystem.IsWindows()) File.SetUnixFileMode(dir, UnixFileMode.UserRead | UnixFileMode.UserWrite | UnixFileMode.UserExecute);
        var temporary = file + "." + Guid.NewGuid().ToString("N") + ".tmp";
        try
        {
            var options = new FileStreamOptions { Mode = FileMode.CreateNew, Access = FileAccess.Write };
            if (!OperatingSystem.IsWindows()) options.UnixCreateMode = UnixFileMode.UserRead | UnixFileMode.UserWrite;
            using (var stream = new FileStream(temporary, options))
            {
                var bytes = JsonSerializer.SerializeToUtf8Bytes(accounts);
                try
                {
                    if (OperatingSystem.IsWindows()) { stream.Write("TPK1"u8); stream.Write(WindowsCredentialProtection.Transform(bytes, protect: true)); }
                    else stream.Write(bytes);
                }
                finally { CryptographicOperations.ZeroMemory(bytes); }
            }
            File.Move(temporary, file, true);
        }
        finally { if (File.Exists(temporary)) File.Delete(temporary); }
    }
}
