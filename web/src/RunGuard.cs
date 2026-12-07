// NO-SILENT-ACTION-1 point 1 (framework 12.4a, owner 2026-12-04; 1.2.19): a run or stop the server's agent would refuse
// is refused HERE, at the click, with the reason and where to change it - it is never queued to be refused later.
// The agent keeps its own checks (Start-SitAgent: a paused server, already running, nothing to stop); this is the same
// rule, earlier. Pure: Program.cs passes the server's state and whether the job has a run going.
public static class RunGuard {
    public static readonly string[] Starts = ["run", "rerun", "dryrun"];
    /// a Running run counts as running (a start is refused) while its heartbeat is newer than this; the page uses the same
    /// value (/api/me runFreshMinutes -> portal-core.js runRefusal) - product review of 858ff23, M2
    public const int FreshMinutes = 10;

    /// null = the action may be queued; else the plain reason with where to change it.
    /// hostState: the hosts row's State ("" or null = a server from before the hosts table, or an Azure job).
    public static string? Refusal(string action, string jobId, string? host, string? hostState, bool running) {
        var where = string.IsNullOrEmpty(host) || host == "cloud" ? "" : $" on {host}";
        if (Starts.Contains(action)) {
            if (hostState is "Paused") return $"{jobId} cannot start: its server {host} is paused - resume it under Servers first";
            if (hostState is "Removing" or "Revoke" or "Uninstalled" or "Removed" or "Pending" or "Enrolling")
                return $"{jobId} cannot start: its server {host} is {hostState.ToLowerInvariant()} - see Servers, or move the job to an active server";
            if (running) return $"{jobId} is already running{where} - wait for it to finish, or stop it first";
        }
        if (action == "stop" && !running) return $"{jobId} is not running - there is nothing to stop";
        return null;
    }

    /// NO-SILENT-ACTION-1 point 2 (1.2.20, lane l4): the commands /api/state sends the page - every command of the last
    /// 2 hours, and every command of the last 7 days that is not Done. A command still waiting for a server that is off,
    /// and a refusal the person has not seen yet, so stay in the Commands bar after 2 hours (they left it before).
    public static string StateCommandsFilter(DateTime utcNow) {
        var inv = System.Globalization.CultureInfo.InvariantCulture;
        return $"QueuedUtc ge datetime'{utcNow.AddHours(-2).ToString("yyyy-MM-ddTHH:mm:ssZ", inv)}' or (QueuedUtc ge datetime'{utcNow.AddDays(-7).ToString("yyyy-MM-ddTHH:mm:ssZ", inv)}' and Status ne 'Done')";
    }
}
