// Framework ALERT-MAIL-1 point 3 (owner 2026-12-05: "alerting level in settings", "so cust can choose"; 1.2.22): how much
// alert mail the install gets. Stored in sit.settings AlertLevel (written only by the portal, SuperAdmin, audited; the
// watcher reads it with its SELECT) as "<level>[;<group>=<level>...]", e.g. "standard;BACKUP=critical". The SAME format and
// rules as src/ScheduleIT/ScheduleIT.Alerts.ps1 (ConvertFrom- / ConvertTo-SitAlertLevelSetting); tests on both sides.
//   critical    Critical only: failed, timed-out, refused or blocked runs, a run that died, the agent down, a run result
//               that never arrived, security, a guard that held data
//   standard    the default: also missed and late runs, findings and the daily digest
//   everything  also warnings, such as a run that took much longer than usual
// Critical alerts go out at every level. A lower level filters the MAILS only: every alert is still recorded.
using System.Text.RegularExpressions;

public static class AlertLevel {
    public const string Setting = "AlertLevel";
    public const string Default = "standard";
    public static readonly string[] Levels = ["critical", "standard", "everything"];
    static readonly Regex GroupRx = new(@"^[A-Za-z0-9][A-Za-z0-9 _.-]{0,39}$");

    /// A valid level in its canonical spelling (any case), else null.
    public static string? Level(string? value) =>
        string.IsNullOrWhiteSpace(value) ? null : Levels.FirstOrDefault(l => l.Equals(value.Trim(), StringComparison.OrdinalIgnoreCase));

    /// The stored text -> (level, group levels). Nothing stored, or text that cannot be read = standard, no groups; a group
    /// entry that cannot be read is left out, never guessed.
    public static (string level, SortedDictionary<string, string> groups) Parse(string? value) {
        var groups = new SortedDictionary<string, string>(StringComparer.Ordinal);
        var parts = (value ?? "").Split(';', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries);
        var level = parts.Length > 0 && !parts[0].Contains('=') && Level(parts[0]) is { } l ? l : Default;
        foreach (var p in parts) {
            var i = p.IndexOf('='); if (i <= 0) continue;
            var g = p[..i].Trim(); var gl = Level(p[(i + 1)..]);
            if (GroupRx.IsMatch(g) && gl is not null) groups[g] = gl;
        }
        return (level, groups);
    }

    /// (level, group levels) -> the text to store, or the reason it is refused (Error). A group at the install's own level
    /// is left out: it adds nothing.
    public static (string? value, string? error) Format(string? level, IDictionary<string, string?>? groups) {
        var l = Level(level);
        if (l is null) return (null, $"the alert level: one of {string.Join(", ", Levels)}");
        var parts = new List<string> { l };
        foreach (var (g0, v) in (groups ?? new Dictionary<string, string?>()).OrderBy(x => x.Key, StringComparer.Ordinal)) {
            var g = (g0 ?? "").Trim();
            if (!GroupRx.IsMatch(g)) return (null, $"the group name '{g}': 1-40 letters, digits, space . _ -");
            var gl = Level(v);
            if (gl is null) return (null, $"the alert level of group '{g}': one of {string.Join(", ", Levels)}");
            if (gl != l) parts.Add($"{g}={gl}");
        }
        var s = string.Join(";", parts);
        return s.Length > 400 ? (null, "too many group levels: the setting holds at most 400 characters") : (s, null);
    }
}
