// Which servers run an agent too old for a job-list shape (review 1.2.16 H1). Pure, so web/tests can test it.
// An agent reads and validates the WHOLE job list; one older than the release that brought a shape refuses the whole
// list when it meets that shape. So the portal refuses such an edit while any server with a heartbeat in the last 7 days
// reports an older AgentVersion. The twin of Get-SitOldAgents / Test-SitScheduleDepthEdit in
// src/ScheduleIT/ScheduleIT.Cloud.ps1, which the agent applies again before it changes the list.
using System.Text.Json.Nodes;

public static class AgentVersions {
    // the first agent that knows wait-for (policy.after), finish by (policy.sla), named calendars, repeating windows,
    // catch-up mode and set-rules (ADMIN-UX-1 phase 5) - and the shared-runner shape (cloud-add, phase 3)
    public const string ScheduleDepthMin = "1.2.16";
    public const string SharedRunnerMin = "1.2.16";
    public static readonly TimeSpan Recent = TimeSpan.FromDays(7);

    // true when the version is a.b[.c[.d]] and at least min
    public static bool AtLeast(string? version, string min) {
        var v = (version ?? "").Trim();
        return System.Text.RegularExpressions.Regex.IsMatch(v, @"^\d+(\.\d+){1,3}$") && Version.Parse(v) >= Version.Parse(min);
    }

    // the servers seen in the last 7 days whose agent is older than min (or reports no version), sorted
    public static List<string> Older(IEnumerable<(string name, string? version, DateTimeOffset? heartbeat)> agents, string min, DateTimeOffset now) =>
        agents.Where(a => a.heartbeat is { } hb && now - hb <= Recent && !AtLeast(a.version, min))
              .Select(a => a.name.ToLowerInvariant()).Where(n => n != "").Distinct().OrderBy(n => n, StringComparer.Ordinal).ToList();

    // what in this edit needs ScheduleDepthMin on every server, or null (removing a setting never does)
    public static string? ScheduleDepthUse(JsonNode? edit) {
        var op = edit?["op"] is JsonValue o && o.TryGetValue<string>(out var s) ? s : "";
        switch (op) {
            case "set-policy": {
                var p = edit?["policy"] as JsonObject;
                if (p is null) return null;
                if (p["after"] is JsonArray { Count: > 0 }) return "Wait for";
                if (p["sla"] is JsonObject) return "Finish by";
                if (p["calendar"]?["name"] is JsonValue n && n.TryGetValue<string>(out var cn) && cn.Trim() != "") return "A named calendar";
                return null;
            }
            case "set-maintenance": {
                var w = edit?["window"] as JsonObject;
                if (w is null) return null;   // removing a window (removeId)
                if (w["repeat"] is JsonObject) return "A repeating maintenance window";
                if (w["mode"] is JsonValue m && m.TryGetValue<string>(out var mode) && mode == "catchup") return "Catch-up mode";
                return null;
            }
            case "set-rules": return "Schedule rules (named calendars, recipients per group)";
            default: return null;
        }
    }

    // the refusal a person reads
    public static string Refusal(string what, string min, IEnumerable<string> old) =>
        $"{what} needs every server on ScheduleIT {min} or newer; update {string.Join(", ", old)} first (an older server would refuse the whole job list)";
}
