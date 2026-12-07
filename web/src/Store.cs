// ScheduleIT web data access (owner 2026-11-19: "sql now"). ONE switch, the same as the PowerShell side: SIT_SQL =
// "<server>.database.windows.net/<database>" -> Azure SQL as the web's own managed identity (Entra-only, role sit_web);
// unset -> Azure Storage tables + the config container, as before. Rows are plain dictionaries; times are ISO-8601 UTC
// strings either way (the GUI parses them). Filters are the same OData subset the PowerShell store translates.
using System.Data;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;
using Azure.Core;
using Azure.Data.Tables;
using Azure.Storage.Blobs;
using Microsoft.Data.SqlClient;

public sealed class Store {
    static readonly string[] Tables = ["runs", "commands", "audit", "agents", "alerts", "roles", "hosts"];
    readonly string? sql; readonly TokenCredential cred; readonly TableServiceClient tables; readonly BlobServiceClient blobs;
    public bool IsSql => sql is not null;
    public Store(string account, TokenCredential cred) {
        this.cred = cred;
        sql = Environment.GetEnvironmentVariable("SIT_SQL") is { Length: > 0 } s ? s : null;
        tables = new TableServiceClient(new Uri($"https://{account}.table.core.windows.net"), cred);
        blobs = new BlobServiceClient(new Uri($"https://{account}.blob.core.windows.net"), cred);
    }
    public BlobServiceClient Blobs => blobs;   // logs + releases stay in Storage

    static string T(string table) => Tables.Contains(table) ? table : throw new ArgumentException($"unknown table {table}");

    async Task<SqlConnection> Open() {
        var p = sql!.Split('/', 2);
        var c = new SqlConnection($"Server=tcp:{p[0]},1433;Database={p[1]};Encrypt=True;TrustServerCertificate=False;Connection Timeout=30");
        c.AccessToken = (await cred.GetTokenAsync(new TokenRequestContext(["https://database.windows.net/.default"]), default)).Token;
        await c.OpenAsync();
        return c;
    }
    static readonly int[] Transient = [-2, 53, 233, 4060, 4221, 10053, 10054, 10060, 10928, 10929, 40143, 40197, 40501, 40613, 42108, 42109, 49918, 49919, 49920];
    async Task<T> Sql<T>(Func<SqlConnection, Task<T>> work) {
        for (var attempt = 1; ; attempt++) {
            try { await using var c = await Open(); return await work(c); }
            catch (SqlException e) when (attempt < 5 && Transient.Contains(e.Number)) { await Task.Delay(TimeSpan.FromSeconds(Math.Min(30, Math.Pow(2, attempt)))); }
        }
    }

    // ---- rows ----------------------------------------------------------------------------------------------------
    static Dictionary<string, object?> FromJson(string json, DateTime? ts) {
        var d = new Dictionary<string, object?>();
        using var doc = JsonDocument.Parse(json);
        foreach (var p in doc.RootElement.EnumerateObject())
            d[p.Name] = p.Value.ValueKind switch {
                JsonValueKind.String => p.Value.GetString(), JsonValueKind.True => true, JsonValueKind.False => false, JsonValueKind.Null => null,
                JsonValueKind.Number => p.Value.TryGetInt64(out var l) ? l : p.Value.GetDouble(), _ => p.Value.GetRawText() };
        return d;
    }
    static Dictionary<string, object?> FromTable(TableEntity e) {
        var d = new Dictionary<string, object?>();
        foreach (var kv in e) { if (kv.Key is "odata.etag" or "Timestamp") continue; d[kv.Key] = kv.Value is DateTimeOffset dto ? dto.UtcDateTime.ToString("o") : kv.Value; }
        return d;
    }
    static string ToJson(Dictionary<string, object?> row) {
        var o = new Dictionary<string, object?>();
        foreach (var kv in row) { if (kv.Value is null) continue; o[kv.Key] = kv.Value is DateTime dt ? dt.ToUniversalTime().ToString("o") : kv.Value is DateTimeOffset dto ? dto.UtcDateTime.ToString("o") : kv.Value; }
        return JsonSerializer.Serialize(o);
    }
    static TableEntity ToTable(Dictionary<string, object?> row) {
        var e = new TableEntity((string)row["PartitionKey"]!, (string)row["RowKey"]!);
        foreach (var kv in row) if (kv.Key is not ("PartitionKey" or "RowKey") && kv.Value is not null) e[kv.Key] = kv.Value is DateTime dt ? new DateTimeOffset(dt.ToUniversalTime()) : kv.Value;
        return e;
    }
    public static string? Str(Dictionary<string, object?>? r, string k) => r is not null && r.TryGetValue(k, out var v) && v is not null ? Convert.ToString(v, System.Globalization.CultureInfo.InvariantCulture) : null;
    public static DateTimeOffset? Date(Dictionary<string, object?>? r, string k) => Str(r, k) is { } s && DateTimeOffset.TryParse(s, System.Globalization.CultureInfo.InvariantCulture, System.Globalization.DateTimeStyles.AssumeUniversal, out var d) ? d : null;
    public static int? Int(Dictionary<string, object?>? r, string k) => Str(r, k) is { } s && int.TryParse(s, out var i) ? i : null;

    // ---- the OData subset -> parameterised T-SQL (same rules as ConvertTo-SitSqlWhere) ------------------------------
    static readonly Regex Tok = new(@"\G\s*(?:(?<lp>\()|(?<rp>\))|(?<dt>datetime'(?<dtv>[^']*)')|(?<str>'(?<strv>(?:[^']|'')*)')|(?<num>-?\d+(?:\.\d+)?)(?![\w'])|(?<word>[A-Za-z_][A-Za-z0-9_]*))");
    static readonly Dictionary<string, string> Ops = new() { ["eq"] = "=", ["ne"] = "<>", ["gt"] = ">", ["ge"] = ">=", ["lt"] = "<", ["le"] = "<=" };
    public static (string where, List<SqlParameter> ps) Where(string? filter) {
        var ps = new List<SqlParameter>();
        if (string.IsNullOrWhiteSpace(filter)) return ("1=1", ps);
        var toks = new List<(string k, string v)>(); var pos = 0;
        while (pos < filter.Length) {
            if (filter[pos..].Trim() == "") break;
            var m = Tok.Match(filter, pos); if (!m.Success) throw new ArgumentException($"filter not understood at: {filter[pos..]}");
            pos += m.Length;
            toks.Add(m.Groups["lp"].Success ? ("(", "") : m.Groups["rp"].Success ? (")", "") : m.Groups["dt"].Success ? ("dt", m.Groups["dtv"].Value)
                : m.Groups["str"].Success ? ("str", m.Groups["strv"].Value.Replace("''", "'")) : m.Groups["num"].Success ? ("num", m.Groups["num"].Value) : ("word", m.Groups["word"].Value));
        }
        var sb = new StringBuilder();
        for (var i = 0; i < toks.Count; i++) {
            var t = toks[i];
            if (t.k is "(" or ")") { sb.Append($" {t.k} "); continue; }
            if (t.k == "word" && t.v is "and" or "or" or "not") { sb.Append($" {t.v.ToUpperInvariant()} "); continue; }
            if (t.k != "word" || i + 2 >= toks.Count || toks[i + 1].k != "word" || !Ops.TryGetValue(toks[i + 1].v, out var op)) throw new ArgumentException($"filter not understood near '{t.v}'");
            var prop = t.v; var lit = toks[i + 2]; i += 2;
            if (!Regex.IsMatch(prop, "^[A-Za-z_][A-Za-z0-9_]{0,63}$")) throw new ArgumentException("bad property");
            var col = prop is "PartitionKey" or "RowKey" or "Timestamp" ? $"[{prop}]" : $"JSON_VALUE(Doc, '$.\"{prop}\"')";
            var pn = $"@f{ps.Count}";
            switch (lit.k) {
                case "dt": ps.Add(new SqlParameter(pn, SqlDbType.DateTime2) { Value = DateTime.Parse(lit.v, System.Globalization.CultureInfo.InvariantCulture, System.Globalization.DateTimeStyles.AdjustToUniversal | System.Globalization.DateTimeStyles.AssumeUniversal) });
                    sb.Append($"{(col == "[Timestamp]" ? col : $"TRY_CONVERT(datetime2, {col}, 127)")} {op} {pn}"); break;
                case "str": ps.Add(new SqlParameter(pn, SqlDbType.NVarChar, -1) { Value = lit.v }); sb.Append($"{col} {op} {pn}"); break;
                case "num": ps.Add(new SqlParameter(pn, SqlDbType.NVarChar, -1) { Value = lit.v }); sb.Append($"TRY_CONVERT(float, {col}) {op} TRY_CONVERT(float, {pn})"); break;
                case "word" when lit.v is "true" or "false": ps.Add(new SqlParameter(pn, SqlDbType.NVarChar, -1) { Value = lit.v }); sb.Append($"{col} {op} {pn}"); break;
                default: throw new ArgumentException("bad literal in filter");
            }
        }
        return (sb.ToString().Trim(), ps);
    }

    // ---- operations ----------------------------------------------------------------------------------------------
    public async Task<List<Dictionary<string, object?>>> Query(string table, string filter, int max = 5000) {
        var list = new List<Dictionary<string, object?>>();
        if (!IsSql) { await foreach (var e in tables.GetTableClient(table).QueryAsync<TableEntity>(filter)) { list.Add(FromTable(e)); if (list.Count >= max) break; } return list; }
        var (w, ps) = Where(filter);
        return await Sql(async c => {
            await using var cmd = new SqlCommand($"SELECT TOP ({max}) Doc FROM sit.[{T(table)}] WHERE {w} ORDER BY PartitionKey, RowKey", c) { CommandTimeout = 120 };
            cmd.Parameters.AddRange(ps.Select(p => (SqlParameter)((ICloneable)p).Clone()).ToArray());
            await using var rd = await cmd.ExecuteReaderAsync();
            var l = new List<Dictionary<string, object?>>();
            while (await rd.ReadAsync()) l.Add(FromJson(rd.GetString(0), null));
            return l;
        });
    }
    public async Task<Dictionary<string, object?>?> Get(string table, string pk, string rk) {
        if (!IsSql) { var r = await tables.GetTableClient(table).GetEntityIfExistsAsync<TableEntity>(pk, rk); return r.HasValue ? FromTable(r.Value!) : null; }
        return await Sql(async c => {
            await using var cmd = new SqlCommand($"SELECT Doc FROM sit.[{T(table)}] WHERE PartitionKey = @pk AND RowKey = @rk", c);
            cmd.Parameters.AddWithValue("@pk", pk); cmd.Parameters.AddWithValue("@rk", rk);
            return await cmd.ExecuteScalarAsync() is string s ? FromJson(s, null) : null;
        });
    }
    // insert (fails if it exists) or upsert (replace)
    public async Task Put(string table, Dictionary<string, object?> row, bool insertOnly = false) {
        if (table == "audit") insertOnly = true;   // the audit trail is append-only (framework AUDIT-1.3): never the update path
        if (!IsSql) { var t = tables.GetTableClient(table); if (insertOnly) await t.AddEntityAsync(ToTable(row)); else await t.UpsertEntityAsync(ToTable(row), TableUpdateMode.Replace); return; }
        var q = insertOnly ? $"INSERT sit.[{T(table)}] (PartitionKey, RowKey, Doc) VALUES (@pk, @rk, @doc)"
            : $"BEGIN TRY INSERT sit.[{T(table)}] (PartitionKey, RowKey, Doc) VALUES (@pk, @rk, @doc); END TRY BEGIN CATCH IF ERROR_NUMBER() NOT IN (2627, 2601) THROW; UPDATE sit.[{T(table)}] SET Doc = @doc, [Timestamp] = SYSUTCDATETIME() WHERE PartitionKey = @pk AND RowKey = @rk; END CATCH";   // insert first: append-only tables have no UPDATE right
        await Sql(async c => {
            await using var cmd = new SqlCommand(q, c);
            cmd.Parameters.AddWithValue("@pk", (string)row["PartitionKey"]!); cmd.Parameters.AddWithValue("@rk", (string)row["RowKey"]!);
            cmd.Parameters.Add(new SqlParameter("@doc", SqlDbType.NVarChar, -1) { Value = ToJson(row) });
            return await cmd.ExecuteNonQueryAsync();
        });
    }
    public async Task Delete(string table, string pk, string rk) {
        if (table == "audit") throw new InvalidOperationException("the audit trail is append-only: a row is never removed (AUDIT-1.3)");
        if (!IsSql) { await tables.GetTableClient(table).DeleteEntityAsync(pk, rk); return; }
        await Sql(async c => { await using var cmd = new SqlCommand($"DELETE sit.[{T(table)}] WHERE PartitionKey = @pk AND RowKey = @rk", c); cmd.Parameters.AddWithValue("@pk", pk); cmd.Parameters.AddWithValue("@rk", rk); return await cmd.ExecuteNonQueryAsync(); });
    }
    public async Task<string> Config(string name) {
        if (!IsSql) return (await blobs.GetBlobContainerClient("config").GetBlobClient(name).DownloadContentAsync()).Value.Content.ToString();
        return await Sql(async c => {
            await using var cmd = new SqlCommand("SELECT Content FROM sit.config WHERE Name = @n", c); cmd.Parameters.AddWithValue("@n", name);
            return await cmd.ExecuteScalarAsync() as string ?? throw new InvalidOperationException($"config {name} not found");
        });
    }
    // ---- script packages (part 2d; SQL only - the rules are the database's triggers) ---------------------------------
    // a refusal by one of those triggers (THROW 50100-50199) is the person's mistake, shown as is; anything else is a fault
    public static bool IsRule(SqlException e) => e.Number is >= 50100 and < 50200;
    static Dictionary<string, object?> Read(SqlDataReader rd) {
        var d = new Dictionary<string, object?>();
        for (var i = 0; i < rd.FieldCount; i++) d[rd.GetName(i)] = rd.IsDBNull(i) ? null : rd.GetValue(i) is DateTime dt ? DateTime.SpecifyKind(dt, DateTimeKind.Utc).ToString("o") : rd.GetValue(i) is string s ? s.TrimEnd() : rd.GetValue(i);
        return d;
    }
    public Task<List<Dictionary<string, object?>>> PackageVersions(string? id = null) {
        if (!IsSql) throw new InvalidOperationException("script packages need the SQL store");
        return Sql(async c => {
            await using var cmd = new SqlCommand(@"SELECT v.PackageId, v.Version, p.Kind, p.Source, p.Withdrawn, p.WithdrawnBy, p.WithdrawnUtc, v.PackageHash, v.ManifestSha256, v.ContentSha256,
                    v.SavedBy, v.SavedUtc, v.ValidationState, v.ValidationRuleSet, v.ValidationFindings, v.ValidatedUtc, DATALENGTH(v.Content) AS Size,
                    JSON_QUERY(v.Manifest, '$.uses') AS Uses,
                    JSON_QUERY(v.Manifest, '$.runsOn') AS RunsOn, JSON_VALUE(v.Manifest, '$.profile') AS Profile, JSON_VALUE(v.Manifest, '$.limits.timeoutMinutes') AS LimitMinutes,
                    a.Decision, a.DecidedBy, a.DecidedUtc, a.SingleAdmin, a.Reason
                FROM sit.package_versions v JOIN sit.packages p ON p.PackageId = v.PackageId
                OUTER APPLY (SELECT TOP (1) x.Decision, x.DecidedBy, x.DecidedUtc, x.SingleAdmin, x.Reason FROM sit.package_approvals x WHERE x.PackageId = v.PackageId AND x.Version = v.Version ORDER BY x.ApprovalId DESC) a
                WHERE (@id IS NULL OR v.PackageId = @id) ORDER BY v.PackageId, v.SavedUtc DESC", c);
            cmd.Parameters.Add(new SqlParameter("@id", SqlDbType.NVarChar, 100) { Value = (object?)id ?? DBNull.Value });
            await using var rd = await cmd.ExecuteReaderAsync();
            var l = new List<Dictionary<string, object?>>(); while (await rd.ReadAsync()) l.Add(Read(rd)); return l;
        });
    }
    public Task<(Dictionary<string, object?> row, byte[] content)?> PackageVersion(string id, string version) {
        return Sql<(Dictionary<string, object?>, byte[])?>(async c => {
            await using var cmd = new SqlCommand("SELECT v.PackageId, v.Version, v.Manifest, v.PackageHash, v.ManifestSha256, v.ContentSha256, v.SavedBy, v.ValidationState, v.ValidationFindings, v.Content FROM sit.package_versions v WHERE v.PackageId = @id AND v.Version = @v", c);
            cmd.Parameters.AddWithValue("@id", id); cmd.Parameters.AddWithValue("@v", version);
            await using var rd = await cmd.ExecuteReaderAsync();
            if (!await rd.ReadAsync()) return null;
            var content = (byte[])rd["Content"]; var row = Read(rd); row.Remove("Content");
            return (row, content);
        });
    }
    public Task<List<Dictionary<string, object?>>> PackageDecisions(string id, string version) {
        return Sql(async c => {
            await using var cmd = new SqlCommand("SELECT ApprovalId, Decision, DecidedBy, DecidedUtc, Mfa, SingleAdmin, Reason, PackageHash FROM sit.package_approvals WHERE PackageId = @id AND Version = @v ORDER BY ApprovalId", c);
            cmd.Parameters.AddWithValue("@id", id); cmd.Parameters.AddWithValue("@v", version);
            await using var rd = await cmd.ExecuteReaderAsync();
            var l = new List<Dictionary<string, object?>>(); while (await rd.ReadAsync()) l.Add(Read(rd)); return l;
        });
    }
    public Task<int> SavePackageVersion(Packages.Built b, string savedBy) {
        return Sql(async c => {
            // the package row: the SAME text as $script:SitPackageRowSql in src/ScheduleIT/ScheduleIT.Package.ps1 - the portal
            // saves only portal packages, and a package managed in GitHub (or a vendor package) is refused with its reason
            await using var cmd = new SqlCommand(@"SET XACT_ABORT ON; BEGIN TRAN;
                IF NOT EXISTS (SELECT 1 FROM sit.packages WITH (UPDLOCK, HOLDLOCK) WHERE PackageId = @id)
                    INSERT sit.packages (PackageId, Kind, CreatedBy, Source) VALUES (@id, @kind, @by, @src);
                ELSE UPDATE sit.packages SET Source = @src WHERE PackageId = @id AND Source IS NULL;
                IF EXISTS (SELECT 1 FROM sit.packages WHERE PackageId = @id AND Kind <> @kind) THROW 50151, N'the package exists with another kind', 1;
                DECLARE @have nvarchar(10) = (SELECT Source FROM sit.packages WHERE PackageId = @id);
                IF @have <> @src
                BEGIN
                    DECLARE @msg nvarchar(400) = CASE @have
                        WHEN N'github' THEN N'this package is managed in GitHub: change it in the package repo (the portal shows it read-only)'
                        WHEN N'vendor' THEN N'this package is a ScheduleIT managed package: it changes only with its release - save your own copy under a new id'
                        ELSE N'this package is managed in the portal, not in the package repo: give the repo''s package another id' END;
                    THROW 50152, @msg, 1;
                END
                INSERT sit.package_versions (PackageId, Version, Manifest, ManifestSha256, PackageHash, Content, SavedBy) VALUES (@id, @ver, @man, @mh, @ph, @c, @by);
                COMMIT;", c);
            cmd.Parameters.AddWithValue("@id", b.Id); cmd.Parameters.AddWithValue("@ver", b.Version); cmd.Parameters.AddWithValue("@kind", b.Kind); cmd.Parameters.AddWithValue("@src", "portal");
            cmd.Parameters.Add(new SqlParameter("@man", SqlDbType.NVarChar, -1) { Value = b.Manifest });
            cmd.Parameters.AddWithValue("@mh", b.ManifestSha256); cmd.Parameters.AddWithValue("@ph", b.PackageHash);
            cmd.Parameters.Add(new SqlParameter("@c", SqlDbType.VarBinary, -1) { Value = b.Zip });
            cmd.Parameters.AddWithValue("@by", savedBy);
            return await cmd.ExecuteNonQueryAsync();
        });
    }
    public Task<long> AddPackageDecision(string id, string version, string hash, string decision, string by, bool mfa, bool singleAdmin, string? reason, string? acknowledged = null) {
        return Sql(async c => {
            // acknowledged: the warnings the approver ticked (JSON); the database refuses an approval that leaves one out
            await using var cmd = new SqlCommand(@"DECLARE @o TABLE (ApprovalId bigint);
                INSERT sit.package_approvals (PackageId, Version, PackageHash, Decision, DecidedBy, Mfa, SingleAdmin, Reason, Acknowledged) OUTPUT inserted.ApprovalId INTO @o
                VALUES (@id, @v, @h, @d, @by, @mfa, @sa, @why, @ack); SELECT ApprovalId FROM @o;", c);
            cmd.Parameters.Add(new SqlParameter("@ack", SqlDbType.NVarChar, -1) { Value = (object?)acknowledged ?? DBNull.Value });
            cmd.Parameters.AddWithValue("@id", id); cmd.Parameters.AddWithValue("@v", version); cmd.Parameters.AddWithValue("@h", hash); cmd.Parameters.AddWithValue("@d", decision);
            cmd.Parameters.AddWithValue("@by", by); cmd.Parameters.AddWithValue("@mfa", mfa); cmd.Parameters.AddWithValue("@sa", singleAdmin);
            cmd.Parameters.Add(new SqlParameter("@why", SqlDbType.NVarChar, 400) { Value = (object?)reason ?? DBNull.Value });
            return (long)(await cmd.ExecuteScalarAsync())!;
        });
    }
    public Task<int> WithdrawPackage(string id, string by) {
        return Sql(async c => {
            await using var cmd = new SqlCommand("UPDATE sit.packages SET Withdrawn = 1, WithdrawnBy = @by, WithdrawnUtc = SYSUTCDATETIME() WHERE PackageId = @id AND Withdrawn = 0", c);
            cmd.Parameters.AddWithValue("@id", id); cmd.Parameters.AddWithValue("@by", by);
            return await cmd.ExecuteNonQueryAsync();
        });
    }
    // part 4: values (Scope, Name) and the worker's "needs input" verdicts
    public Task<List<Dictionary<string, object?>>> PackageValues() => Sql(async c => {
        await using var cmd = new SqlCommand("SELECT Scope, Name, Type, Value, UpdatedBy, UpdatedUtc FROM sit.package_values ORDER BY Scope, Name", c);
        await using var rd = await cmd.ExecuteReaderAsync(); var l = new List<Dictionary<string, object?>>(); while (await rd.ReadAsync()) l.Add(Read(rd)); return l; });
    // the Security image release overview (SEC-RELEASE-TIMELINE-1): caj-sit-imagepatch's recorded steps, newest first.
    // Never Detail: the page is for every signed-in role, and nothing an attacker could use is shown (review 2026-11-29)
    public Task<List<Dictionary<string, object?>>> SecurityReleases() => Sql(async c => {
        await using var cmd = new SqlCommand("SELECT TOP (2000) Id, TaskId, Step, AtUtc, RecordedUtc FROM sit.security_releases ORDER BY Id DESC", c);
        await using var rd = await cmd.ExecuteReaderAsync(); var l = new List<Dictionary<string, object?>>(); while (await rd.ReadAsync()) l.Add(Read(rd)); return l; });
    public Task<List<Dictionary<string, object?>>> PackageNeeds() => Sql(async c => {
        await using var cmd = new SqlCommand("SELECT PackageId, Version, Missing, CheckedUtc FROM sit.package_needs", c);
        await using var rd = await cmd.ExecuteReaderAsync(); var l = new List<Dictionary<string, object?>>(); while (await rd.ReadAsync()) l.Add(Read(rd)); return l; });
    public Task<int> SetPackageValue(string scope, string name, string type, string? valueJson, string by) => Sql(async c => {
        await using var cmd = new SqlCommand(@"UPDATE sit.package_values SET Type = @t, Value = @v, UpdatedBy = @by, UpdatedUtc = SYSUTCDATETIME() WHERE Scope = @s AND Name = @n;
            IF @@ROWCOUNT = 0 INSERT sit.package_values (Scope, Name, Type, Value, UpdatedBy) VALUES (@s, @n, @t, @v, @by);", c);
        cmd.Parameters.AddWithValue("@s", scope); cmd.Parameters.AddWithValue("@n", name); cmd.Parameters.AddWithValue("@t", type);
        cmd.Parameters.Add(new SqlParameter("@v", SqlDbType.NVarChar, -1) { Value = (object?)valueJson ?? DBNull.Value }); cmd.Parameters.AddWithValue("@by", by);
        return await cmd.ExecuteNonQueryAsync(); });
    // the portal's own settings (sit.settings: only sit_web writes them; security review of bf02d4f)
    public async Task<(string value, DateTime setUtc)?> Setting(string name) {
        if (!IsSql) return null;
        return await Sql(async c => {
            await using var cmd = new SqlCommand("SELECT Value, SetUtc FROM sit.settings WHERE Name = @n", c); cmd.Parameters.AddWithValue("@n", name);
            await using var r = await cmd.ExecuteReaderAsync();
            return await r.ReadAsync() ? ((string, DateTime)?)(r.GetString(0), r.GetDateTime(1)) : null;
        });
    }
    public Task<int> SetSetting(string name, string value, string by) => Sql(async c => {
        await using var cmd = new SqlCommand("UPDATE sit.settings SET Value = @v, SetBy = @by, SetUtc = SYSUTCDATETIME() WHERE Name = @n; IF @@ROWCOUNT = 0 INSERT sit.settings (Name, Value, SetBy) VALUES (@n, @v, @by);", c);
        cmd.Parameters.AddWithValue("@n", name); cmd.Parameters.AddWithValue("@v", value); cmd.Parameters.AddWithValue("@by", by);
        return await cmd.ExecuteNonQueryAsync(); });
    // the install's first value (web/src/Seed.cs): INSERT only, never over a row (1.2.20, review E/F low) - true = this call
    // inserted it. The key-range lock makes two first loads at once wait for each other; a duplicate key that still slips
    // through is "a row was there" (false), never a 500.
    public Task<bool> InsertSettingIfMissing(string name, string value, string by) => Sql(async c => {
        await using var cmd = new SqlCommand("INSERT sit.settings (Name, Value, SetBy) SELECT @n, @v, @by WHERE NOT EXISTS (SELECT 1 FROM sit.settings WITH (UPDLOCK, HOLDLOCK) WHERE Name = @n);", c);
        cmd.Parameters.AddWithValue("@n", name); cmd.Parameters.AddWithValue("@v", value); cmd.Parameters.AddWithValue("@by", by);
        try { return await cmd.ExecuteNonQueryAsync() == 1; }
        catch (SqlException e) when (e.Number is 2627 or 2601) { return false; }
    });
    // ---- the directory store (framework PEOPLE-SEARCH-1, 1.2.21; web/src/Directory.cs): SELECT on the people the engine
    // stored, SELECT + INSERT of lookup requests - never Graph, never an answer (the table's trigger refuses one)
    public Task<List<DirectorySearch.Person>> DirectoryPeople(string term, int n) => Sql(async c => {
        await using var cmd = new SqlCommand(@"SELECT TOP (@n) DisplayName, UserPrincipalName, Mail FROM sit.directory_principals
            WHERE Kind = N'user' AND (DisplayName LIKE @t OR UserPrincipalName LIKE @t OR Mail LIKE @t) ORDER BY DisplayName, ObjectId", c);
        cmd.Parameters.AddWithValue("@n", n); cmd.Parameters.Add(new SqlParameter("@t", SqlDbType.NVarChar, 400) { Value = DirectorySearch.LikePattern(term) });
        await using var rd = await cmd.ExecuteReaderAsync(); var l = new List<DirectorySearch.Person>();
        while (await rd.ReadAsync()) {
            string S(int i) => rd.IsDBNull(i) ? "" : rd.GetString(i);
            var upn = S(1).ToLowerInvariant(); var mail = S(2).ToLowerInvariant();
            if (upn != "" || mail != "") l.Add(new(S(0), upn, mail));
        }
        return l; });
    // the object id the directory store holds for a user's UPN (the role store's key, 1.2.24); null when not known
    public Task<string?> DirectoryUserOid(string upn) => Sql<string?>(async c => {
        await using var cmd = new SqlCommand("SELECT TOP (2) ObjectId FROM sit.directory_principals WHERE Kind = N'user' AND UserPrincipalName = @u", c);
        cmd.Parameters.Add(new SqlParameter("@u", SqlDbType.NVarChar, 400) { Value = upn });
        await using var rd = await cmd.ExecuteReaderAsync(); var l = new List<string>();
        while (await rd.ReadAsync()) if (!rd.IsDBNull(0)) l.Add(rd.GetString(0).ToLowerInvariant());
        return l.Count == 1 && Roles.IsOid(l[0]) ? l[0] : null; });   // two rows for one UPN: not trusted, the person stays pending
    public Task<DirectorySearch.LookupState?> DirectoryLookupState(string kind, string keyType, string key) => Sql<DirectorySearch.LookupState?>(async c => {
        await using var cmd = new SqlCommand(@"SELECT TOP (1) Status, DATEDIFF(SECOND, COALESCE(DoneUtc, RequestedUtc), SYSUTCDATETIME()) / 60.0 AS AgeMin, Detail
            FROM sit.directory_lookups WHERE Kind = @k AND KeyType = @t AND KeyValue = @v ORDER BY Id DESC", c);
        cmd.Parameters.AddWithValue("@k", kind); cmd.Parameters.AddWithValue("@t", keyType); cmd.Parameters.AddWithValue("@v", key);
        await using var rd = await cmd.ExecuteReaderAsync();
        return await rd.ReadAsync() ? new DirectorySearch.LookupState(rd.GetString(0), Convert.ToDouble(rd.GetValue(1)), rd.IsDBNull(2) ? "" : rd.GetString(2)) : null; });
    public Task<string> AddDirectoryLookup(string kind, string keyType, string key, string by) => Sql(async c => {
        await using var cmd = new SqlCommand(DirectorySearch.RequestSql, c);
        cmd.Parameters.AddWithValue("@k", kind); cmd.Parameters.AddWithValue("@t", keyType); cmd.Parameters.AddWithValue("@v", key);
        cmd.Parameters.Add(new SqlParameter("@by", SqlDbType.NVarChar, 200) { Value = by.Length > 200 ? by[..200] : by });
        cmd.Parameters.AddWithValue("@fresh", DirectorySearch.FreshSeconds); cmd.Parameters.AddWithValue("@capAll", DirectorySearch.CapPerMinute); cmd.Parameters.AddWithValue("@capBy", DirectorySearch.CapPerRequester);
        await using var rd = await cmd.ExecuteReaderAsync();
        return await rd.ReadAsync() && !rd.IsDBNull(1) ? rd.GetString(1) : "error"; });

    public Task<bool> SingleAdminMode() {
        return Sql(async c => {
            await using var cmd = new SqlCommand("SELECT CASE WHEN EXISTS (SELECT 1 FROM sit.config WHERE Name = N'packages-single-admin' AND LTRIM(RTRIM(Content)) = N'true') THEN 1 ELSE 0 END", c);
            return (int)(await cmd.ExecuteScalarAsync())! == 1;
        });
    }

    // the audit trail of a time window (framework AUDIT-1.4), newest first: each row with the store's own Id and TsUtc (the
    // SQL store; the table store has neither, so its rows carry the writer's AtUtc). The Audit view filters, sorts and pages
    // it in web/src/AuditLog.cs. fromUtc null = all; at most max rows.
    public async Task<List<Dictionary<string, object?>>> AuditWindow(DateTime? fromUtc, DateTime? toUtc, int max) {
        if (!IsSql) {
            var f = fromUtc is { } fu ? $"PartitionKey ge '{fu:yyyyMM}'" : "";
            return await Query("audit", f, max);
        }
        // before the updater applied the 1.2.20 schema (no Id column yet) the rows are read without it (Id 0)
        try { return await AuditWindowSql(fromUtc, toUtc, max, "Id"); }
        catch (SqlException e) when (e.Number == 207) { return await AuditWindowSql(fromUtc, toUtc, max, "CAST(0 AS bigint)"); }
    }
    Task<List<Dictionary<string, object?>>> AuditWindowSql(DateTime? fromUtc, DateTime? toUtc, int max, string idCol) {
        return Sql(async c => {
            await using var cmd = new SqlCommand($"SELECT TOP ({max}) {idCol} AS Id, [Timestamp], Doc FROM sit.audit WHERE (@f IS NULL OR [Timestamp] >= @f) AND (@t IS NULL OR [Timestamp] < @t) ORDER BY [Timestamp] DESC, 1 DESC", c) { CommandTimeout = 120 };
            cmd.Parameters.Add(new SqlParameter("@f", SqlDbType.DateTime2) { Value = (object?)fromUtc ?? DBNull.Value });
            cmd.Parameters.Add(new SqlParameter("@t", SqlDbType.DateTime2) { Value = (object?)toUtc ?? DBNull.Value });
            await using var rd = await cmd.ExecuteReaderAsync();
            var l = new List<Dictionary<string, object?>>();
            while (await rd.ReadAsync()) {
                var d = FromJson(rd.GetString(2), null);
                d["Id"] = rd.IsDBNull(0) ? null : rd.GetInt64(0);   // NULL: a row from before 1.2.21
                d["TsUtc"] = DateTime.SpecifyKind(rd.GetDateTime(1), DateTimeKind.Utc).ToString("o");
                l.Add(d);
            }
            return l;
        });
    }

    // the database size for the health view / Invardia heartbeat
    public async Task<(long usedMb, long maxMb)?> Size() {
        if (!IsSql) return null;
        return await Sql<(long, long)?>(async c => {
            await using var cmd = new SqlCommand("SELECT CAST(SUM(CAST(FILEPROPERTY(name, 'SpaceUsed') AS bigint)) * 8 / 1024 AS bigint), CAST(DATABASEPROPERTYEX(DB_NAME(), 'MaxSizeInBytes') AS bigint) / 1048576 FROM sys.database_files WHERE type = 0", c);
            await using var rd = await cmd.ExecuteReaderAsync();
            return await rd.ReadAsync() ? (rd.GetInt64(0), rd.GetInt64(1)) : null;
        });
    }
}
