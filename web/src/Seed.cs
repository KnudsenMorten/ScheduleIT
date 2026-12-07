// The install's first value of a portal setting (AlertFrom, AlertTo, MailScopeProbe; 1.2.19): written ONCE, when the
// portal has no row yet, by a SuperAdmin's page load - and that write is audited like any other (Invardia 2026-12-05:
// "setting <Key> <- install first value", Who = the portal (seed)). Never over a portal choice. Pure over its calls.
// The write is INSERT-only (1.2.20, review E/F low): two first loads at once race to one insert - the loser writes nothing,
// so there is no primary-key error and exactly one audit row. A value the portal would refuse is never seeded.
// Since 1.2.21 the audit row is in the framework AUDIT-1 shape: action setting.seed, actor Who, target setting|<Key>,
// What(key) as its sentence and the install's value as the After (Program.cs SeedAudit).
public static class Seed {
    public const string Who = "the portal (seed)";
    public static string What(string key) => $"setting {key} <- install first value";
    /// get: the setting's current row (null = none); insert: the store's insert-only write (true = this call inserted the
    /// row, false = a row was there already); audit(key, value): the audit row, written only after this call's own insert.
    /// refused: the same rule a chosen value meets (null = allowed); a refused install value is not seeded.
    /// Returns true when it wrote (exactly one setting row and one audit row), false when there was nothing to do.
    public static async Task<bool> Once(string key, string installValue, Func<Task<(string value, DateTime setUtc)?>> get,
        Func<string, string, Task<bool>> insert, Func<string, string, Task> audit, Func<string, string?>? refused = null) {
        if (string.IsNullOrWhiteSpace(installValue) || await get() is not null) return false;
        if (refused?.Invoke(installValue) is not null) return false;
        if (!await insert(key, installValue)) return false;
        await audit(key, installValue);
        return true;
    }
}
