// The alert sender change rule (security review of 858ff23 M1; round 2 of 9834d5f N-M1; 1.2.19). Pure, used by
// POST /api/settings/alerts.
public static class AlertSender {
    /// May the sender change from <paramref name="cur"/> to <paramref name="from"/>? null = yes; else the plain reason.
    /// Always allowed: no change, the first sender of an install without one, and a change BACK to the last verified sender
    /// or to the install's own sender (one refused new sender never locks the portal out - N-M1). Any other change needs
    /// the watcher's recorded scope check to be "verified" (Mail.Send proven limited) - nothing the person ticks waives it.
    /// The watcher never sends from a sender set in the portal before its own check verified it (Select-SitAlertSender).
    public static string? ChangeRefusal(string from, string cur, string? scope, string? verifiedFrom = null, string? installFrom = null) {
        bool Same(string? a, string? b) => !string.IsNullOrEmpty(a) && !string.IsNullOrEmpty(b) && string.Equals(a, b, StringComparison.OrdinalIgnoreCase);
        if (Same(from, cur) || cur == "" || Same(from, verifiedFrom) || Same(from, installFrom)) return null;
        if (scope == "verified") return null;
        return $"the sender cannot change while ScheduleIT's mail right is not proven limited to one mailbox (the last mail check: {scope ?? "none yet"}). An Exchange admin must limit Mail.Send to ScheduleIT's mailbox (an Exchange management scope); once the watcher's check says verified, a new sender can be saved - and it is used only after the watcher has checked it too. You can always go back to {(string.IsNullOrEmpty(verifiedFrom) ? installFrom : verifiedFrom) ?? "the install's sender"}.";
    }
    /// May <paramref name="probe"/> be the mail check mailbox? null = yes; else the plain reason. Never a sender (the current,
    /// the verified, the install's or the one in use) and never an alert recipient - for a chosen probe and for the seeded
    /// install value alike (1.2.20, review E/F low: the seed went around it).
    public static string? ProbeRefusal(string probe, IEnumerable<string> senders, IEnumerable<string> recipients) =>
        senders.Any(s => string.Equals(s, probe, StringComparison.OrdinalIgnoreCase)) ? "the mail check mailbox cannot be a sender: it must be a mailbox ScheduleIT may NOT send from"
        : recipients.Any(r => string.Equals(r, probe, StringComparison.OrdinalIgnoreCase)) ? "the mail check mailbox cannot be an alert recipient - choose another mailbox of your organisation" : null;
}
