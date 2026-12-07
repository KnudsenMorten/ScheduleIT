// Who may do what in the portal (ADMIN-UX-1 phase 4). Pure, so web/tests can test it without a sign-in.
//  * Reader < Operator < SuperAdmin: the existing order every Gate(ctx, "<role>") uses.
//  * Developer (owner-approved 2026-12-01: "a Developer role: saves package versions, never approves"): reads like a
//    Reader, saves package versions (Gate(ctx, Roles.PackageAuthor)) and test-runs their own unapproved versions. Never
//    approves, never sets values, never runs or changes a job, never manages users.
using System.Text.Json.Nodes;

public static class Roles {
    public static readonly string[] All = ["Reader", "Developer", "Operator", "SuperAdmin"];
    // a capability, not a role: who may save a package version (and test-run their own)
    public const string PackageAuthor = "PackageAuthor";
    static int Rank(string? role) => role switch { "Reader" => 0, "Developer" => 0, "Operator" => 1, "SuperAdmin" => 2, _ => -1 };
    public static bool IsRole(string? role) => role is not null && All.Contains(role);
    // min: a role of the order (Reader, Operator, SuperAdmin) or PackageAuthor
    public static bool Allows(string? role, string min) {
        if (!IsRole(role)) return false;
        if (min == PackageAuthor || min == "Developer") return role is "Developer" or "SuperAdmin";
        var need = Rank(min);
        return need >= 0 && Rank(role) >= need;
    }

    // ---- the role store's key (SEC-DEVIATION-1 alignment, 1.2.24): the person's Entra object id ------------------------
    // roles / 'oid' / <oid, lower case>: the role, keyed by the object id; Upn is kept for display only.
    // roles / 'user' / <upn>: PENDING - a row from before 1.2.24, or a person added by address the directory does not know
    // yet. Read ONCE, at that person's first verified sign-in, to write the oid row (Program.cs RoleOf); then removed.
    public const string OidPartition = "oid";
    public const string UpnPartition = "user";
    public static bool IsOid(string? s) => Guid.TryParse(s, out var g) && g != Guid.Empty && s!.Length == 36;

    // The Users list (GET /api/roles): one entry per ROW - the oid rows, then the pending rows. A row is never hidden behind
    // another (1.2.25, review of 1.2.24 L2: a pending row left behind next to an oid row would hold a role nobody sees):
    // when two rows show the same address, each is shown and flagged Duplicate, so a SuperAdmin can see and remove the one
    // that is wrong. RowKey stays the display address (the page's key); Oid is empty and Pending true until the first sign-in.
    public static List<Dictionary<string, object?>> View(IEnumerable<Dictionary<string, object?>> oidRows, IEnumerable<Dictionary<string, object?>> pendingRows) {
        string? S(Dictionary<string, object?> r, string k) => r.TryGetValue(k, out var v) && v is not null ? Convert.ToString(v, System.Globalization.CultureInfo.InvariantCulture) : null;
        var list = new List<Dictionary<string, object?>>();
        foreach (var r in oidRows) {
            var upn = S(r, "Upn") ?? "";
            list.Add(new() { ["RowKey"] = upn, ["Upn"] = upn, ["Oid"] = S(r, "RowKey"), ["Role"] = S(r, "Role"), ["By"] = S(r, "By"), ["AtUtc"] = S(r, "AtUtc"), ["Pending"] = false });
        }
        foreach (var r in pendingRows) {
            var upn = S(r, "RowKey") ?? ""; if (upn == "") continue;
            list.Add(new() { ["RowKey"] = upn, ["Upn"] = upn, ["Oid"] = "", ["Role"] = S(r, "Role"), ["By"] = S(r, "By"), ["AtUtc"] = S(r, "AtUtc"), ["Pending"] = true });
        }
        var count = list.Where(x => (string?)x["Upn"] is { Length: > 0 }).GroupBy(x => (string)x["Upn"]!, StringComparer.OrdinalIgnoreCase).ToDictionary(g => g.Key, g => g.Count(), StringComparer.OrdinalIgnoreCase);
        foreach (var x in list) x["Duplicate"] = (string?)x["Upn"] is { Length: > 0 } u && count[u] > 1;
        return list.OrderBy(x => (string?)x["Upn"], StringComparer.OrdinalIgnoreCase).ThenBy(x => (bool)x["Pending"]!).ToList();
    }
}

// ---- the role store's logic (1.2.25): RoleOf and the add / remove of POST /api/roles, over an interface so web/tests can
// run them against a fake store. Program.cs wraps the real Store (StoreRoleRows). The behaviour is 1.2.24's, except:
//   L1  the directory is asked FIRST for the address's object id; an oid row is matched by its stored display address only
//       when the directory does not know the address (a stale display address could belong to someone else now);
//   L2  a pending row is never left behind as a hidden role: RoleOf undoes its new oid row when the pending row cannot be
//       removed (it stays pending, the next sign-in tries again); an add removes the pending row BEFORE it writes the oid
//       row; and the list shows every row (Roles.View).
public interface IRoleRows {
    Task<Dictionary<string, object?>?> Get(string partition, string key);
    Task<List<Dictionary<string, object?>>> Partition(string partition);
    Task Put(Dictionary<string, object?> row);
    Task Delete(string partition, string key);   // a row that is not there is no error
    Task<string?> DirectoryOid(string upn);       // the directory store's object id for the address; null = unknown / unreadable
}
public sealed record RoleAuditEntry(string Action, string Actor, string Target, string Text, object? Before, object? After);
public sealed record RoleChange(string? Error, string? Oid, string? RoleBefore);

public static class RoleStore {
    static Dictionary<string, object?> Row(string pk, string rk, params (string k, object? v)[] f) { var d = new Dictionary<string, object?> { ["PartitionKey"] = pk, ["RowKey"] = rk }; foreach (var (k, v) in f) d[k] = v; return d; }
    static string? S(Dictionary<string, object?>? r, string k) => r is not null && r.TryGetValue(k, out var v) && v is not null ? Convert.ToString(v, System.Globalization.CultureInfo.InvariantCulture) : null;

    // The role of a verified person: by the object id; a PENDING row (keyed by the address) is read ONCE, at the first
    // sign-in, to write the oid row, then removed (audited). The display address follows a rename (audited).
    public static async Task<string?> RoleOf(IRoleRows rows, string oid, string upn, Func<RoleAuditEntry, Task> audit, Action<string>? warn = null, DateTime? nowUtc = null) {
        if (!Roles.IsOid(oid)) return null;
        var byOid = await rows.Get(Roles.OidPartition, oid);
        if (byOid is not null) {
            var r = S(byOid, "Role");
            if (r is not null && !string.Equals(S(byOid, "Upn"), upn, StringComparison.Ordinal)) {
                var was = S(byOid, "Upn");
                byOid["Upn"] = upn; await rows.Put(byOid);
                await audit(new("role.assign", upn, $"role|{oid}", $"{upn}: the display name of object id {oid} updated (was {was ?? "-"}); role {r} unchanged", new { Upn = was }, new { Upn = upn }));
            }
            return r;
        }
        var pending = await rows.Get(Roles.UpnPartition, upn);
        var role = S(pending, "Role");
        if (role is null || !Roles.IsRole(role)) return null;
        await rows.Put(Row(Roles.OidPartition, oid, ("Role", role), ("Upn", upn), ("By", S(pending, "By") ?? ""), ("AtUtc", S(pending, "AtUtc") ?? ""), ("KeyedUtc", nowUtc ?? DateTime.UtcNow)));
        try { await rows.Delete(Roles.UpnPartition, upn); }
        catch (Exception e) {
            // L2: the pending row could not be removed - undo the oid row, so the role is never held twice (the pending row
            // stays a visible pending row; the next sign-in tries again). This request gets no role.
            try { await rows.Delete(Roles.OidPartition, oid); } catch (Exception e2) { warn?.Invoke($"roles: {upn}: the new object-id row could not be undone either ({e2.Message}) - both rows are listed as duplicates"); }
            warn?.Invoke($"roles: {upn}: the pending row could not be removed ({e.Message}) - not re-keyed now; the next sign-in tries again");
            return null;
        }
        await audit(new("role.assign", upn, $"role|{oid}", $"{upn}: role {role} re-keyed from the UPN to the Entra object id {oid} at the first sign-in", new { Key = "upn", Upn = upn, Role = role }, new { Key = "oid", Oid = oid, Upn = upn, Role = role }));
        return role;
    }

    // POST /api/roles after its checks (a valid address, a valid role or "" = remove, the edition): give or remove a role.
    // -explicitOid: the object id of the list row the change is for ('' = none: the address decides). Returns the error
    // for a 400 (nothing changed), else the object id used (null = pending) and the role before.
    public static async Task<RoleChange> Change(IRoleRows rows, string actorUpn, string actorOid, string upn, string role, string? explicitOid, Func<RoleAuditEntry, Task> audit, DateTime? nowUtc = null, bool pendingOnly = false) {
        var now = nowUtc ?? DateTime.UtcNow;
        // 1.2.26 product review M1: removing a PENDING row (the list row keyed by the address) removes that row ALONE - never
        // the person's object-id row, which is its own row in the list ("each can be removed on its own")
        if (role == "" && pendingOnly) {
            if (string.Equals(upn, actorUpn, StringComparison.OrdinalIgnoreCase)) return new("you cannot remove yourself", null, null);
            var only = await rows.Get(Roles.UpnPartition, upn);
            if (only is null) return new("no pending row for this address", null, null);
            await rows.Delete(Roles.UpnPartition, upn);
            await audit(new("role.remove", actorUpn, $"role|{upn}", $"{upn} -> (removed) - the pending row only", new { Role = S(only, "Role") }, new { Role = (string?)null, Oid = (string?)null, Pending = false }));
            return new(null, null, S(only, "Role"));
        }
        string? oid = Roles.IsOid(explicitOid) ? explicitOid!.ToLowerInvariant() : null;
        // L1: the directory FIRST; an oid row by its stored display address only when the directory does not know it
        if (oid is null) oid = (await rows.DirectoryOid(upn)) is { } d && Roles.IsOid(d) ? d.ToLowerInvariant() : null;
        var byDisplay = new List<Dictionary<string, object?>>();
        if (oid is null && !Roles.IsOid(explicitOid)) {
            byDisplay = (await rows.Partition(Roles.OidPartition)).Where(r => string.Equals(S(r, "Upn"), upn, StringComparison.OrdinalIgnoreCase) && Roles.IsOid(S(r, "RowKey"))).ToList();
            oid = byDisplay.Select(r => S(r, "RowKey")).FirstOrDefault();
        }
        var pendingRow = await rows.Get(Roles.UpnPartition, upn);
        var oidRow = oid is null ? null : byDisplay.FirstOrDefault(r => S(r, "RowKey") == oid) ?? await rows.Get(Roles.OidPartition, oid);
        var roleBefore = S(oidRow, "Role") ?? S(pendingRow, "Role");
        if (role == "") {
            // never yourself: by the object id always; by the address unless the row is named by its object id (a stale row
            // that still shows your address but holds someone else's id may be removed)
            if ((oid is not null && string.Equals(oid, actorOid, StringComparison.OrdinalIgnoreCase)) || (!Roles.IsOid(explicitOid) && string.Equals(upn, actorUpn, StringComparison.OrdinalIgnoreCase)))
                return new("you cannot remove yourself", oid, roleBefore);
            // the oid row(s): the one named or found in the directory; without either, every row that shows the address (1.2.24)
            var oidKeys = new List<string>();
            if (byDisplay.Count > 0) oidKeys.AddRange(byDisplay.Select(r => S(r, "RowKey")!));
            else if (oidRow is not null) oidKeys.Add(oid!);
            foreach (var k in oidKeys) await rows.Delete(Roles.OidPartition, k);
            // a row named by its object id is removed alone; the pending row of the address is its own row in the list
            if (pendingRow is not null && !Roles.IsOid(explicitOid)) await rows.Delete(Roles.UpnPartition, upn);
        } else if (oid is not null) {
            // L2: the pending row goes FIRST - a failure here changes nothing; a failed write after it leaves no role at all
            if (pendingRow is not null) await rows.Delete(Roles.UpnPartition, upn);
            await rows.Put(Row(Roles.OidPartition, oid, ("Role", role), ("Upn", upn), ("By", actorUpn), ("AtUtc", now)));
        } else await rows.Put(Row(Roles.UpnPartition, upn, ("Role", role), ("By", actorUpn), ("AtUtc", now)));
        await audit(new(role == "" ? "role.remove" : "role.assign", actorUpn, $"role|{oid ?? upn}", $"{upn}{(oid is null ? "" : $" (object id {oid})")} -> {(role == "" ? "(removed)" : role)}{(role != "" && oid is null ? " - pending: keyed by the object id at the first sign-in" : "")}",
            new { Role = roleBefore }, new { Role = role == "" ? null : role, Oid = oid, Pending = role != "" && oid is null }));
        return new(null, oid, roleBefore);
    }
}

// The real store behind IRoleRows (Program.cs): table 'roles'; a delete of a row that is not there is no error; the directory
// store is read only on SQL, and an unreadable one is "unknown" (logged), as in 1.2.24.
public sealed class StoreRoleRows(Store store, Action<string> warn) : IRoleRows {
    public Task<Dictionary<string, object?>?> Get(string partition, string key) => store.Get("roles", partition, key);
    public Task<List<Dictionary<string, object?>>> Partition(string partition) => store.Query("roles", $"PartitionKey eq '{partition}'");
    public Task Put(Dictionary<string, object?> row) => store.Put("roles", row);
    public async Task Delete(string partition, string key) {
        try { await store.Delete("roles", partition, key); } catch (Azure.RequestFailedException e) when (e.Status == 404) { }
    }
    public async Task<string?> DirectoryOid(string upn) {
        if (!store.IsSql) return null;
        try { return await store.DirectoryUserOid(upn); }
        catch (Microsoft.Data.SqlClient.SqlException ex) { warn($"roles: the directory store could not be read: {ex.Message}"); return null; }
    }
}

// An author-only test run of a checked, not yet approved version (owner-approved 2026-12-01: "test runs before
// approval: by the author only, in a container with no rights, never scheduled"). The twin of Test-SitTestRunRequest in
// src/ScheduleIT/ScheduleIT.Package.ps1, which the shared runner calls again before it runs anything.
public static class TestRuns {
    // null = allowed, else why not. savedBy / validationState / withdrawn: the version row; decisions: how many decisions
    // it has; manifest: its sit-package.json; previous: test runs already queued for it (not counting refused ones).
    public static string? Refusal(string upn, string? savedBy, string? validationState, bool withdrawn, int decisions, string? manifest, int previous) {
        if (withdrawn) return "the package is withdrawn";
        if (validationState != "Passed") return "only a version whose check passed can be test-run";
        if (decisions > 0) return "the version has a decision already: a test run is for a version that waits for approval";
        if (string.IsNullOrWhiteSpace(savedBy) || !string.Equals(savedBy.Trim(), upn.Trim(), StringComparison.OrdinalIgnoreCase)) return "only the person who saved this version can test-run it";
        JsonNode? m;
        try { m = JsonNode.Parse(manifest ?? ""); } catch { return "the manifest cannot be read"; }
        string S(string k) => m?[k] is JsonValue v && v.TryGetValue<string>(out var s) ? s : "";
        if (S("kind") != "job") return "only a job package can be test-run";
        var runsOn = new List<string>();
        if (m?["runsOn"] is JsonArray a) foreach (var x in a) if (x is JsonValue xv && xv.TryGetValue<string>(out var rs)) runsOn.Add(rs);
        if (!runsOn.Contains("container")) return "a test run runs in a container: the manifest must allow runsOn container";
        if (S("profile") != "none") return $"a test run has no rights: the manifest asks for profile '{S("profile")}', only 'none' can be test-run";
        if (previous >= 1) return "this version had its test run already (one per version: save a new version to test again)";
        return null;
    }
}
