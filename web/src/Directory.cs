// The portal's people search (framework PEOPLE-SEARCH-1 §12.4d, owner 2026-12-04 "PIM's way"; 1.2.21). The portal makes NO
// Graph call and holds no Graph permission: GET /api/directory/people searches ScheduleIT's OWN table sit.directory_principals
// (a contains-match on name / UPN / mail; sit_web: SELECT only), which the ENGINE fills - caj-sit-commands as id-sit-commands
// (src/ScheduleIT/ScheduleIT.Directory.ps1). When the store holds less than a page for the typed name, ONE validated request
// row goes to sit.directory_lookups (sit_web: INSERT only, through RequestSql) and the bare wake-up starts the engine; the
// page says "looking this up - about a minute" and asks again. No store = 503 directory-unavailable, never an empty
// "nobody". Pure over its calls (the store, the wake-up) so web/tests/DirectoryTests.cs drives every branch.
// Reference: PIM tools/pim-manager/Open-PimManager.ps1 Invoke-PimManagerDirectorySearch + PIM-DirectoryPrincipals.ps1.
using System.Text.RegularExpressions;

public static class DirectorySearch {
    public const int Top = 25;                       // one page; Search asks for Top + 1 to know "more match"
    public const int FreshSeconds = 120;             // a key answered in the last 2 minutes is not asked again
    public const int CapPerMinute = 30;              // new requests a minute in the store
    public const int CapPerRequester = 10;           // ... per person
    public const int CapPerProcess = 20;             // ... per portal process (RateWindow)
    public const double AnsweredMinutes = 10;        // a done / not found / not granted answer this young is not asked again
    public const string PendingText = "Looking this up in the directory - about a minute. The list fills in by itself.";
    public const string NotGrantedText = "ScheduleIT may not read the directory yet (the directory read permission is not granted) - the people ScheduleIT knows are shown, and a sign-in address can be typed.";
    public const string RateText = "Too many directory lookups this minute - the people ScheduleIT knows are shown; ask again in a minute.";

    // THE QUEUE CONTRACT - the same as Test-SitDirectoryLookupKey (the engine checks it again): kind user -> upn | mail | id |
    // prefix; group -> id | prefix. The key normalised to lower case (Graph's startswith / eq ignore case).
    public static readonly IReadOnlyDictionary<string, string[]> Kinds = new Dictionary<string, string[]> {
        ["user"] = ["upn", "mail", "id", "prefix"], ["group"] = ["id", "prefix"] };
    public sealed record Key(bool Ok, string Kind, string KeyType, string Value, string Reason);
    static readonly Regex AddressRx = new(@"^[A-Za-z0-9._%+'#!$&*=?^{}|~-]{1,64}@[A-Za-z0-9.-]{1,253}\.[A-Za-z]{2,}$");
    static readonly Regex GuidRx = new("^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$");
    static readonly Regex PrefixRx = new(@"^[\p{L}\p{M}\p{N} ._@'&()-]+$");
    public static Key Validate(string? kind, string? keyType, string? key) {
        string k = (kind ?? "").Trim().ToLowerInvariant(), t = (keyType ?? "").Trim().ToLowerInvariant(), v = (key ?? "").Trim();
        Key No(string why) => new(false, k, t, v, why);
        if (!Kinds.TryGetValue(k, out var types)) return No($"'{k}' is not a lookup kind (user, group)");
        if (!types.Contains(t)) return No($"a {k} is looked up by {string.Join(", ", types)} - not '{t}'");
        if (v.Length > 120) return No("the lookup key is longer than 120 characters");
        if (v.Any(c => c < 0x20 || c == 0x7F)) return No("the lookup key carries a control character");
        switch (t) {
            case "upn" or "mail": if (!AddressRx.IsMatch(v)) return No($"'{v}' is not a name@domain address"); break;
            case "id": if (!GuidRx.IsMatch(v)) return No($"'{v}' is not an object id (GUID)"); break;
            case "prefix":
                if (v.Length is < 2 or > 64) return No("a name search takes 2 to 64 characters");
                if (!PrefixRx.IsMatch(v)) return No("a name search takes letters, digits, spaces and . _ @ ' & ( ) - only");
                break;
        }
        return new(true, k, t, v.ToLowerInvariant(), "");
    }

    // '%<text>%' for T-SQL LIKE with [ ] % _ escaped (the text itself is a parameter; this is about the wildcards only)
    public static string LikePattern(string text) => "%" + Regex.Replace(text.Trim(), @"([\[\]%_])", "[$1]") + "%";

    // ONE batch (sit_web: SELECT + INSERT on sit.directory_lookups): reuse a pending request, skip a key answered in the last
    // @fresh seconds, refuse over the rate caps, else insert. One row { Id, Outcome = deduped | answered | rate-limited | queued }.
    // tests/ScheduleIT.Directory.Tests.ps1 runs THIS text against the runner's SQL Server as a member of sit_web.
    public const string RequestSql = """
SET NOCOUNT ON; SET XACT_ABORT ON;
BEGIN TRAN;
DECLARE @id bigint = NULL, @outcome nvarchar(20) = NULL;
SELECT TOP (1) @id = Id FROM sit.directory_lookups WITH (UPDLOCK, HOLDLOCK)
 WHERE Kind = @k AND KeyType = @t AND KeyValue = @v AND Status = N'pending' ORDER BY Id DESC;
IF @id IS NOT NULL SET @outcome = N'deduped';
IF @outcome IS NULL
BEGIN
    SELECT TOP (1) @id = Id FROM sit.directory_lookups
     WHERE Kind = @k AND KeyType = @t AND KeyValue = @v AND Status IN (N'done', N'notfound', N'notgranted') AND DoneUtc > DATEADD(SECOND, -CAST(@fresh AS int), SYSUTCDATETIME()) ORDER BY Id DESC;
    IF @id IS NOT NULL SET @outcome = N'answered';
END
IF @outcome IS NULL
BEGIN
    IF (SELECT COUNT(*) FROM sit.directory_lookups WHERE RequestedUtc > DATEADD(SECOND, -60, SYSUTCDATETIME())) >= @capAll
       OR (SELECT COUNT(*) FROM sit.directory_lookups WHERE RequestedBy = @by AND RequestedUtc > DATEADD(SECOND, -60, SYSUTCDATETIME())) >= @capBy
        SET @outcome = N'rate-limited';
    ELSE
    BEGIN
        INSERT INTO sit.directory_lookups (Kind, KeyType, KeyValue, RequestedBy) VALUES (@k, @t, @v, @by);
        SET @id = SCOPE_IDENTITY(); SET @outcome = N'queued';
    END
END
COMMIT;
SELECT @id AS Id, @outcome AS Outcome;
""";

    public sealed record Person(string Name, string Upn, string Mail);
    public sealed record LookupState(string Status, double AgeMinutes, string Detail);
    public sealed record Answer(int Status, object Body);

    /// The search, as GET /api/directory/people answers it. search(term, n): the stored people (n = Top + 1); state(term): the
    /// newest request for this prefix or null; request(term, requester): the RequestSql outcome; processSlot(): one of the
    /// process's 20 a minute; wake(): the bare wake-up of caj-sit-commands. hasStore = false (no SQL store) -> 503.
    public static async Task<Answer> Search(string? term, string requester, bool hasStore,
        Func<string, int, Task<List<Person>>> search, Func<string, Task<LookupState?>> state,
        Func<string, string, Task<string>> request, Func<bool> processSlot, Func<Task> wake) {
        var key = Validate("user", "prefix", term);
        if (!key.Ok) return new(400, new { error = key.Reason, code = "q" });
        if (!hasStore) return Unavailable("this installation does not use ScheduleIT's database");
        List<Person> rows;
        try { rows = await search(key.Value, Top + 1); }
        catch (Exception e) { return Unavailable(e.Message.Split('\n')[0]); }
        var truncated = rows.Count > Top;
        var pending = false; var note = "";
        if (!truncated) {
            LookupState? st = null; try { st = await state(key.Value); } catch (Exception) { st = null; }
            if (st?.Status == "pending") pending = true;
            else if (st is { Status: "notgranted" } && st.AgeMinutes <= AnsweredMinutes) note = NotGrantedText;
            else if (!(st is { Status: "done" or "notfound" } && st.AgeMinutes <= AnsweredMinutes)) {
                if (!processSlot()) note = RateText;
                else {
                    string outcome; try { outcome = await request(key.Value, requester); } catch (Exception) { outcome = "error"; }
                    if (outcome is "queued" or "deduped") { pending = true; if (outcome == "queued") await wake(); }
                    else if (outcome == "rate-limited") note = RateText;
                    else if (outcome != "answered") note = "The directory lookup could not be asked - the people ScheduleIT knows are shown.";
                }
            }
        }
        if (pending) note = PendingText;
        var page = rows.Take(Top).Select(p => new { name = p.Name, upn = p.Upn, mail = p.Mail }).ToList();
        return new(200, new { query = key.Value, people = page, count = page.Count, truncated, lookupPending = pending, note });
    }
    static Answer Unavailable(string why) => new(503, new { error = $"the directory could not be searched: {why}", code = "directory-unavailable", hint = "This is NOT \"nobody found\" - the search did not run." });
}

/// A sliding one-minute window: at most max takes per period (the per-process cap of the directory lookups). Thread-safe.
public sealed class RateWindow(int max, TimeSpan period) {
    readonly Queue<DateTime> taken = new();
    public bool TryTake(DateTime nowUtc) {
        lock (taken) {
            while (taken.Count > 0 && nowUtc - taken.Peek() >= period) taken.Dequeue();
            if (taken.Count >= max) return false;
            taken.Enqueue(nowUtc); return true;
        }
    }
}
