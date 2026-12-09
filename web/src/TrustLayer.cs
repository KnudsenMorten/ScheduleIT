// Framework CUSTOMER-TRUST-LAYER-1 v4 point 7 (owner 2026-12-09: "no gui option, but info and alerts should be shown in gui.
// we must also get warnings when the cert expire"; lane l40a, target 1.2.41). The portal SHOWS the customer trust layer READ
// ONLY: on / off, each CA certificate's subject, SHA-256 thumbprint and expiry, and its alerts. There is NO switch: only
// Invardia support sets it, with the customer, through the Support app and support/Set-ScheduleITCustomerTrustCa.ps1. The
// source is the updater's record releases/trust-state.json (never the PEM). Every word the card shows is the framework's
// shared text set (v4 "Text set", CT-GUI-*), word for word - the same strings as src/ScheduleIT.Common/ScheduleIT.CustomerTrust.ps1
// (web/tests/TrustLayerTests.cs keeps them equal). Pure.
using System.Globalization;
using System.Linq;
using System.Text.Json.Nodes;
using System.Text.RegularExpressions;

public static class TrustLayer {
    public const string StateBlob = "trust-state.json";
    public static readonly int[] Stages = [7, 14, 30];
    public const int MaxAgeHours = 24;

    // the shared words (placeholders filled by Text)
    public static readonly Dictionary<string, string> Texts = new() {
        ["CT-GUI-TITLE"] = "Customer CA certificate (firewall TLS inspection)",
        ["CT-GUI-ON"] = "On.",
        ["CT-GUI-OFF"] = "Off: no customer CA certificate is set.",
        ["CT-GUI-PARTIAL"] = "Set, but not mounted on every app and job.",
        ["CT-GUI-NOTMOUNTED"] = "Set but not mounted on: {names}",
        ["CT-GUI-INVALID"] = "{n} part(s) of the stored certificate file could not be used.",
        ["CT-GUI-NOTREAD"] = "Not read yet: the update check records it.",
        ["CT-GUI-COL-CERT"] = "Certificate",
        ["CT-GUI-COL-THUMB"] = "SHA-256 thumbprint",
        ["CT-GUI-COL-EXPIRES"] = "Expires",
        ["CT-GUI-COL-EXPIRED"] = "(expired)",
        ["CT-GUI-COL-DAYS"] = "({days} days left)",
        ["CT-GUI-SUPPORT"] = "Set up and changed only by Invardia support together with you ({cmdlet}). There is no switch in {product}.",
        ["CT-GUI-ALERT-EXPIRED"] = "Expired {date}",
        ["CT-GUI-ALERT-EXPIRING"] = "Expires in {days} days or less",
    };
    public static string Text(string id, params (string key, string value)[] values) {
        var t = Texts[id].Replace("{product}", "ScheduleIT").Replace("{PRODUCT}", "SCHEDULEIT")
            .Replace("{cmdlet}", "Set-ScheduleITCustomerTrustCa.ps1").Replace("{where}", "Settings > Web app");
        foreach (var (k, v) in values) t = t.Replace("{" + k + "}", v);
        return t;
    }

    static string Str(JsonNode? n) { try { return n is JsonValue v && v.TryGetValue<string>(out var s) ? s : ""; } catch { return ""; } }
    static bool Bool(JsonNode? n) { try { return n is JsonValue v && v.TryGetValue<bool>(out var b) && b; } catch { return false; } }
    static int Int(JsonNode? n) { try { return n is JsonValue v && v.TryGetValue<int>(out var i) ? i : 0; } catch { return 0; } }
    static DateTime? Utc(string s) => DateTime.TryParse(s, CultureInfo.InvariantCulture, DateTimeStyles.AdjustToUniversal | DateTimeStyles.AssumeUniversal, out var d) ? d : null;

    // the expiry stage at nowUtc: "expired", "7", "14", "30" (days or fewer left) or "" (more than 30 days / not a time)
    public static string Stage(string? notAfter, DateTime nowUtc) {
        if (Utc(notAfter ?? "") is not { } na) return "";
        var days = (na - nowUtc).TotalDays;
        if (days <= 0) return "expired";
        foreach (var s in Stages) if (days <= s) return s.ToString(CultureInfo.InvariantCulture);
        return "";
    }

    // the card: state "unknown" (no record, one not known, older than 24 h or ahead) | "off" | "on" | "unreadable" (v4 point 6:
    // the install cannot read its layer - the update job changed nothing, Invardia support is told through the heartbeat)
    public static object View(JsonNode? rec, DateTime nowUtc) {
        var read = Str(rec?["readUtc"]);
        var support = Text("CT-GUI-SUPPORT");
        var fresh = rec is not null && Bool(rec["known"]) && Utc(read) is { } ru && (nowUtc - ru).TotalHours <= MaxAgeHours && (ru - nowUtc).TotalMinutes <= 10;
        var none = Array.Empty<object>();
        if (!fresh) return new { state = "unknown", now = Text("CT-GUI-NOTREAD"), readUtc = read, certs = none, alerts = none, columns = Columns(), support };
        if (Str(rec!["state"]) == "unreadable")
            return new { state = "unreadable", now = Str(rec["reason"]), readUtc = read, certs = none, alerts = none, columns = Columns(), support };
        if (!Bool(rec["enabled"])) return new { state = "off", now = Text("CT-GUI-OFF"), readUtc = read, certs = none, alerts = none, columns = Columns(), support };
        var certs = new List<object>(); var alerts = new List<object>();
        var nm = (rec["notMounted"] as JsonArray ?? new JsonArray()).Select(Str).Where(s => s != "").Take(40).ToArray();
        if (nm.Length > 0) alerts.Add(new { severity = "red", text = Text("CT-GUI-NOTMOUNTED", ("names", string.Join(", ", nm))) });
        var ib = Math.Clamp(Int(rec["invalidBlocks"]), 0, 100);
        if (ib > 0) alerts.Add(new { severity = "red", text = Text("CT-GUI-INVALID", ("n", ib.ToString(CultureInfo.InvariantCulture))) });
        foreach (var c in (rec["certs"] as JsonArray ?? new JsonArray()).OfType<JsonObject>().Take(10)) {
            var tp = Str(c["thumbprint"]); if (!Regex.IsMatch(tp, "^[0-9a-f]{64}$")) continue;
            var na = Str(c["notAfter"]); var st = Stage(na, nowUtc);
            var date = Utc(na) is { } d ? d.ToString("yyyy-MM-dd", CultureInfo.InvariantCulture) : na;
            var after = st == "expired" ? Text("CT-GUI-COL-EXPIRED") : st != "" ? Text("CT-GUI-COL-DAYS", ("days", st)) : "";
            certs.Add(new { subject = Str(c["subject"]), thumbprint = tp, expires = after == "" ? date : $"{date} {after}", stage = st });
            if (st == "expired") alerts.Add(new { severity = "red", text = $"{Str(c["subject"])}: {Text("CT-GUI-ALERT-EXPIRED", ("date", date))}" });
            else if (st != "") alerts.Add(new { severity = "amber", text = $"{Str(c["subject"])}: {Text("CT-GUI-ALERT-EXPIRING", ("days", st))}" });
        }
        return new { state = "on", now = Text(nm.Length > 0 ? "CT-GUI-PARTIAL" : "CT-GUI-ON"), readUtc = read, certs, alerts, columns = Columns(), support };
    }
    static string[] Columns() => [Text("CT-GUI-COL-CERT"), Text("CT-GUI-COL-THUMB"), Text("CT-GUI-COL-EXPIRES")];
}
