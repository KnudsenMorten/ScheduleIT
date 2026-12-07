// EDITIONS-1 (owner 2026-12-01 via Invardia: "Community + Pro as recommended"; framework 12.6 / 12.6a): the portal's twin of
// src/ScheduleIT/ScheduleIT.Edition.ps1. The PowerShell file holds the ONE feature table; Features below must equal it
// (web/tests/EditionTests.cs reads the lines between its BEGIN / END markers - the drift test).
//  * The edition comes from releases/edition.json, which caj-sit-updater publishes after it verified the signed licence
//    (pinned licensing keys, the real tenant). FromSummary recomputes the status from the dates, so it expires on time.
//  * The portal refuses a Pro ACTION on Community with a plain text and the error code "upgrade" (403). The agent makes the
//    exact before / after check of the job list (Test-SitEditionChange); the portal's check here is the first, per edit.
//  * Lapse: nothing is deleted and nothing that runs is stopped; only NEW or changed Pro settings and Pro actions are refused.
using System.Globalization;
using System.Text.Json;
using System.Text.Json.Nodes;

public static class Edition {
    public const string UpgradeCode = "upgrade";
    public const string UpgradeText = "Available in ScheduleIT Pro";
    // owner 2026-12-01: "Limit Community to a few servers" -> "2 servers"; a Pro licence includes 5 + packs of 10
    public const int CommunityServers = 2;
    public const int ProIncludedServers = 5;

    // feature -> "all" (Community and Pro) | "pro". Twin of $script:SitFeatures (drift test).
    public static readonly IReadOnlyDictionary<string, string> Features = new Dictionary<string, string> {
        ["jobs"] = "all", ["run-control"] = "all", ["retries-chains"] = "all", ["today-history"] = "all", ["health"] = "all",
        ["maintenance-once"] = "all", ["alerts-basic"] = "all", ["servers"] = "all", ["runas-gmsa"] = "all", ["roles-audit"] = "all",
        ["security"] = "all",
        ["packages"] = "pro", ["cloud-jobs"] = "pro", ["remote-trigger"] = "pro", ["advanced-scheduling"] = "pro",
        ["advanced-alerting"] = "pro", ["run-options"] = "pro",
    };
    static readonly Dictionary<string, string> Names = new() {
        ["packages"] = "script packages", ["cloud-jobs"] = "Azure jobs", ["remote-trigger"] = "the remote trigger",
        ["advanced-scheduling"] = "advanced scheduling", ["advanced-alerting"] = "advanced alerting", ["run-options"] = "run with options",
    };

    public sealed record State(string Name, string Status, bool Pro, bool InGrace, bool Lapsed, string Reason, string Sku, string LicenceId,
        string? ValidFrom, string? ValidTo, string? GraceUntil, int? ServerLimit, string LimitProblem, string? CheckedUtc, bool Known = true) {
        /// N1 (review 1.2.17 round 2): the licence could not be read and no edition was published before. Not Pro and known,
        /// so it gates exactly like Community (Gates); the portal says Pro features are paused until it can be read.
        public bool Unreadable => string.Equals(Status, "Unreadable", StringComparison.OrdinalIgnoreCase);
        /// INSTALL-1 (owner 2026-12-01): a Pro install with its key but no licence yet - gates like Community, labelled waiting.
        public bool Waiting => string.Equals(Status, "WaitingForLicence", StringComparison.OrdinalIgnoreCase);
    }

    public static readonly State Community = new("community", "Missing", false, false, false, "no licence: the Community edition", "", "", null, null, null, null, "", null);
    // NO summary = not known yet: nothing is refused (review 1.2.17, high: a Pro install never runs as Community while the
    // updater has not published). Only a summary that SAYS Community, or whose dates have lapsed, gates.
    public static readonly State Unknown = new("unknown", "Unknown", false, false, false, "the edition has not been published yet - nothing is refused", "", "", null, null, null, null, "", null, Known: false);
    /// Can a gate refuse anything? Only a KNOWN state that is not Pro.
    public static bool Gates(State s) => s.Known && !s.Pro;

    static string? S(JsonNode? n, string k) => n is JsonObject o && o[k] is JsonValue v ? (v.TryGetValue<string>(out var s) ? s : v.ToJsonString().Trim('"')) : null;
    static DateTime? Day(string? v) => DateTime.TryParseExact(v, "yyyy-MM-dd", CultureInfo.InvariantCulture, DateTimeStyles.AssumeUniversal | DateTimeStyles.AdjustToUniversal, out var d) ? d.Date : null;

    /// The effective edition from the published summary. No summary = not known yet (Unknown).
    public static State FromSummary(JsonNode? s, DateTime nowUtc) {
        if (s is not JsonObject) return Unknown;
        var status = S(s, "status") ?? "Missing";
        if (status is "Valid" or "Grace" or "NotYetValid" or "Expired") {
            var from = Day(S(s, "validFrom")); var to = Day(S(s, "validTo")); var gu = Day(S(s, "graceUntil")); var today = nowUtc.ToUniversalTime().Date;
            status = from is null || to is null || gu is null ? "Invalid" : today < from ? "NotYetValid" : today <= to ? "Valid" : today <= gu ? "Grace" : "Expired";
        }
        var pro = status is "Valid" or "Grace";
        int? limit = null;
        if (pro && s["serverLimit"] is JsonValue lv && lv.TryGetValue<int>(out var li) && li >= 1) limit = li;
        var lapsed = !pro && (status == "Expired" || !string.IsNullOrEmpty(S(s, "lastProUtc")));
        return new State(pro ? "pro" : "community", status, pro, status == "Grace", lapsed, S(s, "reason") ?? "", S(s, "sku") ?? "", S(s, "licenceId") ?? "",
            S(s, "validFrom"), S(s, "validTo"), S(s, "graceUntil"), limit, S(s, "limitProblem") ?? "", S(s, "checkedUtc"));
    }

    public static bool Has(State s, string feature) {
        if (!Features.TryGetValue(feature, out var ed)) throw new ArgumentException($"unknown feature '{feature}'");
        return ed == "all" || !Gates(s);
    }

    public static string UpgradeMessage(IEnumerable<string> features, string what = "") {
        var n = string.Join(", ", features.Distinct().Select(f => Names.TryGetValue(f, out var x) ? x : f));
        return $"{UpgradeText}: {n}{(what != "" ? $" ({what})" : "")}. This install runs ScheduleIT Community - a ScheduleIT Pro licence adds it. Nothing that already runs is changed.";
    }

    /// A run a person or an application starts: run now of any job is in every edition; run with options, a dry run, a
    /// test run and the remote trigger need Pro.
    public static string? RunRefusal(State s, string action, bool hasParams, bool remote) {
        var f = RunFeatures(action, hasParams, remote);
        return f.Count > 0 && Gates(s) ? UpgradeMessage(f) : null;
    }
    /// The Pro features a run would use - pure, so the caller reads the edition only when this is not empty (review 1.2.17
    /// M1: never for stop or a plain run now).
    public static List<string> RunFeatures(string action, bool hasParams, bool remote) {
        var f = new List<string>();
        if (action == "dryrun" || hasParams) f.Add("run-options");
        if (action == "test-run") f.Add("packages");
        if (remote) f.Add("remote-trigger");
        return f;
    }

    /// One value as text whatever the key order (twin of ConvertTo-SitCanonicalJson, for comparing old and new).
    public static string Canonical(JsonNode? n) => n switch {
        null => "null",
        JsonObject o => "{" + string.Join(",", o.OrderBy(kv => kv.Key, StringComparer.Ordinal).Select(kv => JsonSerializer.Serialize(kv.Key) + ":" + Canonical(kv.Value))) + "}",
        JsonArray a => "[" + string.Join(",", a.Select(Canonical)) + "]",
        _ => n.ToJsonString(),
    };
    static bool Empty(JsonNode? n) => n is null || (n is JsonArray a && a.Count == 0) || (n is JsonValue v && v.TryGetValue<string>(out var s) && s == "");
    static bool NotDefaultFactor(JsonNode? n) => n is JsonValue v && (v.TryGetValue<double>(out var d) ? d != 3 : (v.TryGetValue<string>(out var s) && s != "" && s != "3"));

    /// The Pro features one job uses (what Clone would copy).
    public static HashSet<string> JobFeatures(JsonNode? job) {
        var f = new HashSet<string>();
        if (job is not JsonObject j) return f;
        if (S(j, "runner") == "cloud") f.Add("cloud-jobs");
        if (j["tasks"] is JsonArray ts && ts.Any(t => S(t, "type") == "package")) f.Add("packages");
        // the trigger list is not counted: the trigger is off (1.2.23) and a clone never copies a job's trigger list (ScheduleIT.psm1
        // clone), so a clone's refusal never names - or sells - the remote trigger (1.2.23 review LOW)
        var p = j["policy"] as JsonObject;
        if (p is not null) {
            if (!Empty(p["after"]) || !string.IsNullOrEmpty(S(p["sla"], "finishBy")) || !string.IsNullOrEmpty(S(p["calendar"], "name"))) f.Add("advanced-scheduling");
            if (!Empty(p["params"])) f.Add("run-options");
            var al = p["alerts"];
            if (!string.IsNullOrEmpty(S(al, "quietFrom")) || !string.IsNullOrEmpty(S(al, "quietTo")) || al?["digestOnly"] is JsonValue dv && dv.TryGetValue<bool>(out var dob) && dob || NotDefaultFactor(al?["durationFactor"])) f.Add("advanced-alerting");
        }
        return f;
    }

    /// The portal's first check of a job-list edit on Community: the Pro features the edit ADDS or CHANGES compared with the
    /// job as it is now. null = allowed. (The agent makes the exact check over the whole list before it saves.)
    public static string? EditRefusal(State s, string op, JsonObject? edit, JsonNode? currentJob) {
        var f = EditFeatures(op, edit, currentJob);
        return f.Count > 0 && Gates(s) ? UpgradeMessage(f) : null;
    }
    /// The Pro features an edit ADDS or CHANGES (pure): the caller reads the edition only when this is not empty.
    public static List<string> EditFeatures(string op, JsonObject? edit, JsonNode? currentJob) {
        var f = new List<string>();
        if (edit is null) return f;
        var cur = currentJob as JsonObject;
        switch (op) {
            case "cloud-add": f.Add("cloud-jobs"); break;
            case "add": case "task-add": if (S(edit, "type") == "package") f.Add("packages"); break;
            case "clone": f.AddRange(JobFeatures(cur)); break;
            case "set-triggers": {
                var have = (cur?["triggers"] as JsonArray ?? []).Select(t => (S(t, "principalId") ?? "").ToLowerInvariant()).ToHashSet();
                if ((edit["triggers"] as JsonArray ?? []).Any(t => !have.Contains((S(t, "principalId") ?? "").ToLowerInvariant()))) f.Add("remote-trigger");
                break; }
            case "set-policy": {
                var np = edit["policy"] as JsonObject; var cp = cur?["policy"] as JsonObject;
                if (np is null) break;
                bool Changed(string k) => np.ContainsKey(k) && np[k] is not null && Canonical(np[k]) != Canonical(cp?[k]);
                if (Changed("after") && !Empty(np["after"])) f.Add("advanced-scheduling");
                if (Changed("sla") && !string.IsNullOrEmpty(S(np["sla"], "finishBy")) && S(np["sla"], "finishBy") != S(cp?["sla"], "finishBy")) f.Add("advanced-scheduling");
                if (Changed("calendar") && !string.IsNullOrEmpty(S(np["calendar"], "name")) && S(np["calendar"], "name") != S(cp?["calendar"], "name")) f.Add("advanced-scheduling");
                if (Changed("params") && !Empty(np["params"])) f.Add("run-options");
                if (Changed("alerts")) {
                    var na = np["alerts"]; var ca = cp?["alerts"];
                    var quiet = $"{S(na, "quietFrom")}-{S(na, "quietTo")}"; var quietWas = $"{S(ca, "quietFrom")}-{S(ca, "quietTo")}";
                    var dig = na?["digestOnly"] is JsonValue d1 && d1.TryGetValue<bool>(out var b1) && b1; var digWas = ca?["digestOnly"] is JsonValue d2 && d2.TryGetValue<bool>(out var b2) && b2;
                    var fac = NotDefaultFactor(na?["durationFactor"]) && Canonical(na?["durationFactor"]) != Canonical(ca?["durationFactor"]);
                    if ((quiet != "-" && quiet != quietWas) || (dig && !digWas) || fac) f.Add("advanced-alerting");
                }
                break; }
            case "set-maintenance": {
                var w = edit["window"] as JsonObject;
                if (w is not null && (w["repeat"] is not null || S(w, "mode") == "catchup")) f.Add("advanced-scheduling");
                break; }
            case "set-rules": {
                if (edit["calendars"] is JsonObject cals && cals.Any(kv => kv.Value is not null)) f.Add("advanced-scheduling");
                if (edit["alertingGroups"] is JsonObject gs && gs.Any(kv => kv.Value?["to"] is JsonArray to && to.Count > 0)) f.Add("advanced-alerting");
                break; }
        }
        return f;
    }

    /// Giving someone the Developer role is Pro (the owner's split lists it with packages); taking it away, or any other
    /// role, never is. Pure; the caller reads the edition only for the Developer role.
    public static List<string> RoleFeatures(string role) => role == "Developer" ? ["packages"] : [];
    public static string? RoleRefusal(State s, string role) {
        var f = RoleFeatures(role);
        return f.Count > 0 && Gates(s) ? UpgradeMessage(f, "the Developer role") : null;
    }

    /// The enrolled servers: hosts rows Active, Paused or Enrolling, plus a server whose agent reports without a hosts row.
    /// Pending (a code not used yet), Removing, Removed and Azure jobs do not count.
    public static int CountServers(IEnumerable<(string name, string? state)> hosts, IEnumerable<string> agents, string except = "") {
        var rows = new Dictionary<string, string?>(StringComparer.OrdinalIgnoreCase);
        foreach (var (n, st) in hosts) if (!string.IsNullOrEmpty(n)) rows[n.ToLowerInvariant()] = st;
        var names = rows.Where(kv => kv.Value is "Active" or "Paused" or "Enrolling").Select(kv => kv.Key)
            .Concat(agents.Where(a => !string.IsNullOrEmpty(a)).Select(a => a.ToLowerInvariant()).Where(a => !rows.ContainsKey(a)));
        return names.Where(n => !n.Equals(except, StringComparison.OrdinalIgnoreCase)).Distinct().Count();
    }

    /// May one MORE server be enrolled? null = yes. Only a new server is refused; enrolled servers and their jobs never stop.
    public static string? EnrolRefusal(State s, int enrolled) {
        if (!s.Known) return null;   // not known yet: nothing is refused
        // Community (and a lapsed, unreadable or waiting install): 2 servers; servers 3+ already enrolled keep running
        if (!s.Pro) return enrolled < CommunityServers ? null
            : $"ScheduleIT Community includes {CommunityServers} servers; a Pro licence includes {ProIncludedServers}. {enrolled} are enrolled, so a new server is not added until there are fewer than {CommunityServers} or the install has its Pro licence. Servers already enrolled keep running.";
        if (s.LimitProblem != "") return $"A new server cannot be added: {s.LimitProblem}. Your servers keep running; ask Invardia to correct the licence.";
        if (s.ServerLimit is not int lim || enrolled < lim) return null;
        return $"Your ScheduleIT Pro licence includes {lim} server(s), and {enrolled} are enrolled. Add a pack of 10 servers to your licence at Invardia, or remove a server first. Servers already enrolled keep running.";
    }

    /// used / limit / percent / state: none (no limit) | ok | warn (from 90 %) | at | over.
    public static (int used, int? limit, int? percent, string state) ServerUse(State s, int enrolled) {
        int? limit = !s.Known ? null : !s.Pro ? CommunityServers : s.ServerLimit;
        if (limit is not int lim) return (enrolled, null, null, "none");
        var pct = (int)Math.Floor(100.0 * enrolled / lim);
        return (enrolled, lim, pct, enrolled > lim ? "over" : enrolled == lim ? "at" : pct >= 90 ? "warn" : "ok");
    }
}
