// The audit trail (framework AUDIT-1, 1.2.21): the portal's ONE writer shape and the Audit view's reading rules. Pure, so
// web/tests can test it without a store.
//  * Row(): one row in the AUDIT-1 shape - Action from the CLOSED list, Actor, ActorSource, Target, Details (the readable
//    sentence), Reason, Outcome (+ Error), BeforeJson / AfterJson (JSON text, secrets removed), CorrelationId, WhatIf. The
//    database checks every new row against the SAME lists (deploy/sql/001-schema.sql, sit.TR_audit_insert) and sets its
//    time (TsUtc) and Id; PowerShell has the third copy (Write-SitAudit). tests/ScheduleIT.Audit.Tests.ps1 compares them.
//  * Normalize(): a row as the Audit view shows it - a row written before 1.2.21 (Who / What / Details, no Action) is read
//    as legacy.event with its old words kept, never rewritten in the store (the trail is append-only).
//  * Filter() / Csv() / Change(): the view's search, category, outcome, time window, sort and paging; the CSV export of the
//    WHOLE filtered result (formula-safe); the before -> after summary.
using System.Globalization;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.RegularExpressions;

public static class AuditLog {
    public static readonly string[] Actions = [
        "audit.export", "audit.retention",
        "command.queue",
        "host.add", "host.pause", "host.resume", "host.remove", "host.forceremove", "host.ondemand", "host.alwayson", "host.enroll", "host.grant", "host.revoke",
        "job.trigger", "job.edit", "job.cloudtrigger", "job.seed", "job.rehash", "job.runlimit",
        "runas.add", "runas.verify", "runas.remove",
        "package.save", "package.approve", "package.reject", "package.revoke", "package.withdraw", "package.testrun", "package.value.set", "package.value.clear",
        "package.inbox.save", "package.inbox.refuse",
        "role.assign", "role.remove",
        "setting.update", "setting.seed", "webapp.apply", "sqlaudit.apply",
        "release.apply", "release.hold", "release.force.start", "release.force.end",
        "imagepatch.request", "imagepatch.released", "imagepatch.rolledback", "imagepatch.failed", "imagepatch.gaveup", "imagepatch.skip", "imagepatch.notinstalled", "image.prune", "imageprune.switch",
        "licence.request", "licence.reject", "licence.install", "installkey.claim",
        "support.open", "support.close", "support.close.unrecorded", "support.close.sessions", "support.refused", "support.request.open", "support.request.close", "support.setting",
        "run.interrupted",
        "legacy.event",
    ];
    // the framework's web / api / job / engine / setup, plus cli (ScheduleIT's admin command line)
    public static readonly string[] Sources = ["web", "api", "job", "engine", "setup", "cli"];
    public static readonly string[] Outcomes = ["ok", "error", "refused", "held"];
    public const string Legacy = "legacy.event";
    public static readonly string[] Columns = ["Id", "TsUtc", "Action", "Actor", "ActorSource", "Target", "Details", "Reason", "Outcome", "Error", "CorrelationId", "WhatIf", "BeforeJson", "AfterJson"];

    // ---- secrets never reach the trail ------------------------------------------------------------------------------
    static readonly Regex SecretKey = new("(secret|token|password|passwd|credential|codehash|^code$|apikey|privatekey|installkey)", RegexOptions.IgnoreCase);
    public static string Hide(string? s) => s is null ? "" : Regex.Replace(Regex.Replace(Regex.Replace(s,
        @"(?i)bearer\s+[A-Za-z0-9._~+/=-]+", "Bearer (removed)"),
        @"eyJ[A-Za-z0-9_-]{5,}\.[A-Za-z0-9_-]{5,}\.[A-Za-z0-9_-]*", "(token removed)"),
        @"(?i)\b(sig|code|client_secret|password)=[^&\s""]+", "$1=(removed)");
    static JsonNode? HideNode(JsonNode? n) {
        switch (n) {
            case JsonObject o: {
                var r = new JsonObject();
                foreach (var kv in o) r[kv.Key] = SecretKey.IsMatch(kv.Key) ? JsonValue.Create("(removed)") : HideNode(kv.Value?.DeepClone());
                return r;
            }
            case JsonArray a: return new JsonArray(a.Select(x => HideNode(x?.DeepClone())).ToArray());
            case JsonValue v when v.TryGetValue<string>(out var s): return JsonValue.Create(Hide(s));
            default: return n?.DeepClone();
        }
    }
    // a state as JSON text: an object (anonymous, dictionary, JsonNode) or JSON text; plain text becomes { "value": ... }
    public static string? Json(object? v) {
        if (v is null) return null;
        JsonNode? n;
        if (v is string s) { try { n = JsonNode.Parse(s); } catch (JsonException) { n = new JsonObject { ["value"] = s }; } }
        else if (v is JsonNode jn) n = jn.DeepClone();
        else n = JsonSerializer.SerializeToNode(v);
        return HideNode(n)?.ToJsonString();
    }
    static string Cut(string s, int n) => s.Length > n ? s[..n] : s;

    /// AUDIT-1.1 (1.2.21 review K3): the ONE correlation id of a portal setting's save - setting|Name|SetUtc to the second +
    /// Z, from the STORED row's SetUtc. The updater builds the same id from the same row (Get-SitSettingCorrelation) for the
    /// change it applies for that save, so the request and the change share one id.
    public static string SettingCorrelation(string name, DateTime setUtc) =>
        $"setting|{name}|{setUtc.ToString("yyyy-MM-dd'T'HH:mm:ss", CultureInfo.InvariantCulture)}Z";

    /// BRAND-2.10 inputs (1.2.21 review J3): a From / To bound of the Audit view. The page sends the person's LOCAL day
    /// already converted to a UTC instant (ISO 8601 with Z or an offset) - taken as it is. A bare yyyy-MM-dd (an older page
    /// or a direct call) is a UTC day: From = its 00:00, To = the next day's 00:00 (the day counts whole). Else null.
    public static DateTime? ParseBound(string? s, bool end) {
        if (string.IsNullOrWhiteSpace(s)) return null;
        s = s.Trim();
        if (DateTime.TryParseExact(s, "yyyy-MM-dd", CultureInfo.InvariantCulture, DateTimeStyles.AssumeUniversal | DateTimeStyles.AdjustToUniversal, out var d))
            return end ? d.AddDays(1) : d;
        if (s.Length > 10 && (s.EndsWith("Z", StringComparison.OrdinalIgnoreCase) || Regex.IsMatch(s, @"[+-]\d{2}:\d{2}$")) &&
            DateTimeOffset.TryParse(s, CultureInfo.InvariantCulture, DateTimeStyles.AssumeUniversal, out var o))
            return o.UtcDateTime;
        return null;
    }

    /// One audit row in the AUDIT-1 shape. Throws ArgumentException on a value outside the closed lists, or no actor / target.
    public static Dictionary<string, object?> Row(string action, string actor, string source, string target, string details, DateTime nowUtc,
        string? reason = null, string outcome = "ok", string? error = null, object? before = null, object? after = null, string? correlationId = null, bool whatIf = false) {
        if (!Actions.Contains(action)) throw new ArgumentException($"audit: '{action}' is not in ScheduleIT's closed audit action list");
        if (!Sources.Contains(source)) throw new ArgumentException($"audit: actor source '{source}' is not one of {string.Join(", ", Sources)}");
        if (!Outcomes.Contains(outcome)) throw new ArgumentException($"audit: outcome '{outcome}' is not one of {string.Join(", ", Outcomes)}");
        if (string.IsNullOrWhiteSpace(actor)) throw new ArgumentException("audit: every row names its actor");
        if (string.IsNullOrWhiteSpace(target)) throw new ArgumentException("audit: every row names its target");
        var d = new Dictionary<string, object?> {
            ["PartitionKey"] = nowUtc.ToString("yyyyMM", CultureInfo.InvariantCulture),
            ["RowKey"] = (long.MaxValue - nowUtc.Ticks).ToString("d19", CultureInfo.InvariantCulture) + "-" + Guid.NewGuid().ToString("N")[..6],
            ["Action"] = action, ["Actor"] = Cut(actor.Trim(), 200), ["ActorSource"] = source, ["Target"] = Cut(Hide(target.Trim()), 400),
            ["Outcome"] = outcome, ["WhatIf"] = whatIf, ["AtUtc"] = nowUtc,
        };
        if (!string.IsNullOrEmpty(details)) d["Details"] = Cut(Hide(details), 2000);
        if (!string.IsNullOrEmpty(reason)) d["Reason"] = Cut(Hide(reason), 400);
        if (!string.IsNullOrEmpty(error)) d["Error"] = Cut(Hide(error), 2000);
        if (Json(before) is { } b) d["BeforeJson"] = b;
        if (Json(after) is { } a) d["AfterJson"] = a;
        if (!string.IsNullOrEmpty(correlationId)) d["CorrelationId"] = Cut(correlationId, 100);
        return d;
    }

    static string? S(Dictionary<string, object?> r, string k) => r.TryGetValue(k, out var v) && v is not null ? Convert.ToString(v, CultureInfo.InvariantCulture) : null;

    /// A stored row as the Audit view shows it. A row from before 1.2.21 (no Action) is legacy.event: its Who becomes the
    /// actor (the " (web)" suffix becomes the source), What + Details the readable sentence, VersionBefore / After the change.
    public static Dictionary<string, object?> Normalize(Dictionary<string, object?> r) {
        var o = new Dictionary<string, object?>();
        var action = S(r, "Action");
        var legacy = action is null || !Actions.Contains(action);
        // the support procedures before 1.2.21 wrote a lower-case "action" from the same names
        if (legacy && S(r, "action") is { } la && Actions.Contains(la)) { action = la; }
        else if (legacy) action = Legacy;
        var who = S(r, "Actor") ?? S(r, "Who") ?? S(r, "openedBy") ?? S(r, "by") ?? "";
        var src = S(r, "ActorSource");
        if (src is null) {
            if (Regex.IsMatch(who, @"\s\(web\)$")) { src = "web"; who = Regex.Replace(who, @"\s\(web\)$", ""); }
            else if (who.StartsWith("remote:", StringComparison.Ordinal)) src = "api";
            else if (who.StartsWith("caj-sit-", StringComparison.Ordinal) || S(r, "action") is not null) src = "job";
            else if (who.StartsWith("cutover:", StringComparison.Ordinal) || who.StartsWith("break-glass", StringComparison.Ordinal)) src = "setup";
            else src = "";
        }
        var details = S(r, "Details");
        if (S(r, "Action") is null && S(r, "What") is { } what) details = details is { Length: > 0 } ? $"{what}: {details}" : what;
        else if (S(r, "Action") is null && details is null) details = S(r, "what") ?? S(r, "result") ?? S(r, "how");
        o["Id"] = r.TryGetValue("Id", out var id) ? id : null;
        o["TsUtc"] = S(r, "TsUtc") ?? S(r, "AtUtc") ?? S(r, "atUtc");
        o["Action"] = action; o["Actor"] = who; o["ActorSource"] = src;
        o["Target"] = S(r, "Target") ?? "";
        o["Details"] = details ?? "";
        o["Reason"] = S(r, "Reason") ?? S(r, "reason") ?? "";
        o["Outcome"] = S(r, "Outcome") ?? "ok";
        o["Error"] = S(r, "Error") ?? "";
        o["CorrelationId"] = S(r, "CorrelationId") ?? "";
        o["WhatIf"] = S(r, "WhatIf") is "True" or "true" or "1";
        o["BeforeJson"] = S(r, "BeforeJson") ?? (S(r, "VersionBefore") is { Length: > 0 } vb ? new JsonObject { ["versionId"] = vb }.ToJsonString() : null);
        o["AfterJson"] = S(r, "AfterJson") ?? (S(r, "VersionAfter") is { Length: > 0 } va ? new JsonObject { ["versionId"] = va }.ToJsonString() : null);
        o["Legacy"] = S(r, "Action") is null;
        o["Change"] = Change(o["BeforeJson"] as string, o["AfterJson"] as string);
        return o;
    }
    public static string Category(string? action) => (action ?? "").Split('.')[0];

    /// "key: before -> after" for every top-level key that differs (a short summary; the JSON stays in the row).
    public static string Change(string? beforeJson, string? afterJson) {
        JsonObject? Obj(string? j) { if (string.IsNullOrEmpty(j)) return null; try { return JsonNode.Parse(j) as JsonObject; } catch (JsonException) { return null; } }
        var b = Obj(beforeJson); var a = Obj(afterJson);
        if (b is null && a is null) return "";
        string V(JsonNode? n) => n is null ? "-" : n is JsonValue v && v.TryGetValue<string>(out var s) ? s : n.ToJsonString();
        var keys = (b?.Select(k => k.Key) ?? Enumerable.Empty<string>()).Concat(a?.Select(k => k.Key) ?? Enumerable.Empty<string>()).Distinct().ToList();
        var parts = new List<string>();
        foreach (var k in keys) {
            var bv = V(b?[k]); var av = V(a?[k]);
            if (b is null) parts.Add($"{k}: {av}");
            else if (a is null) parts.Add($"{k}: {bv} -> -");
            else if (bv != av) parts.Add($"{k}: {bv} -> {av}");
        }
        var t = string.Join("; ", parts);
        return t.Length > 300 ? t[..300] + "…" : t;
    }

    public sealed record Query(string? Q, string? Category, string? Outcome, string Sort = "TsUtc", bool Desc = true, int Page = 1, int Size = 100);
    public static readonly string[] SortColumns = ["TsUtc", "Action", "Actor", "Target", "Outcome", "Id"];

    /// The view's filter (free text over actor / action / target / outcome / details / change / reason), category (the action's
    /// domain), outcome, sort and paging, over normalized rows. Returns the page and the filtered total.
    public static (List<Dictionary<string, object?>> page, int total, List<Dictionary<string, object?>> all) Filter(IEnumerable<Dictionary<string, object?>> rows, Query q) {
        var text = (q.Q ?? "").Trim();
        var list = rows.Where(r =>
            (string.IsNullOrEmpty(q.Category) || Category(S(r, "Action")) == q.Category) &&
            (string.IsNullOrEmpty(q.Outcome) || S(r, "Outcome") == q.Outcome) &&
            (text == "" || new[] { "Actor", "Action", "Target", "Outcome", "Details", "Change", "Reason", "Error", "CorrelationId" }.Any(k => (S(r, k) ?? "").Contains(text, StringComparison.OrdinalIgnoreCase)))).ToList();
        var col = SortColumns.Contains(q.Sort) ? q.Sort : "TsUtc";
        Func<Dictionary<string, object?>, string> key = col == "Id" ? r => (S(r, "Id") ?? "0").PadLeft(20, '0') : r => S(r, col) ?? "";
        list = (q.Desc ? list.OrderByDescending(key, StringComparer.OrdinalIgnoreCase) : list.OrderBy(key, StringComparer.OrdinalIgnoreCase)).ToList();
        var size = Math.Clamp(q.Size, 1, 500); var page = Math.Max(1, q.Page);
        return (list.Skip((page - 1) * size).Take(size).ToList(), list.Count, list);
    }

    /// CSV of the given rows (the whole filtered result). A cell that a spreadsheet would run as a formula (= + - @, tab, CR)
    /// is prefixed with ' (CSV injection).
    public static string Csv(IEnumerable<Dictionary<string, object?>> rows) {
        static string Cell(string? v) {
            v ??= "";
            if (v.Length > 0 && "=+-@\t\r".Contains(v[0])) v = "'" + v;
            return v.IndexOfAny([',', '"', '\n', '\r']) >= 0 ? "\"" + v.Replace("\"", "\"\"") + "\"" : v;
        }
        var sb = new StringBuilder();
        sb.Append(string.Join(",", Columns)).Append("\r\n");
        foreach (var r in rows) sb.Append(string.Join(",", Columns.Select(c => Cell(S(r, c))))).Append("\r\n");
        return sb.ToString();
    }
}

// a failed audit write never fails the action it records (AUDIT-1.3), but it is never silent: counted and shown on Health
public sealed class AuditCounter {
    int n;
    public int Failures => Volatile.Read(ref n);
    public void Fail() => Interlocked.Increment(ref n);
}
