// ScheduleIT web (ca-sit-web). Framework SECURE-WEB-1:
//  * Microsoft's built-in sign-in (Container Apps authConfig) stands in front: unauthenticated traffic never reaches this code.
//  * This code still VERIFIES the user's access token itself on every API call (signature, issuer = the tenant,
//    audience = this app, delegated scope, expiry) - never the unsigned X-MS-CLIENT-PRINCIPAL header.
//  * Access = ScheduleIT's OWN role store (table 'roles', keyed by the verified Entra object id since 1.2.24; RoleOf):
//    SuperAdmin | Operator | Developer | Reader
//    (web/src/Roles.cs: a Developer reads like a Reader and saves package versions; never approves - ADMIN-UX-1 phase 4).
//  * The web identity (id-sit-web, internet-facing) holds only: read of the job list, runs, logs, agents, audit; insert
//    into 'commands'; the 'roles' table; sending a bare wake-up to the ONE storage queue 'sit-commands' (no Azure Resource
//    Manager right at all - it cannot start a job itself). It NEVER writes the job list: every change is a command the server's agent validates
//    with the same rules as the CLI and applies (or rejects) - commands name jobs and structured edits, never a command line.
using System.Security.Claims;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.RegularExpressions;
using Azure;
using Azure.Data.Tables;
using Azure.Identity;
using Azure.Storage.Blobs;
using Azure.Storage.Blobs.Models;
using Microsoft.IdentityModel.Protocols;
using Microsoft.IdentityModel.Protocols.OpenIdConnect;
using Microsoft.IdentityModel.Tokens;

var builder = WebApplication.CreateBuilder(args);
builder.WebHost.UseUrls($"http://0.0.0.0:{Environment.GetEnvironmentVariable("SIT_WEB_PORT") ?? "8080"}");
var app = builder.Build();

string Env(string n) => Environment.GetEnvironmentVariable(n) ?? throw new InvalidOperationException($"missing env {n}");
var account = Env("SIT_STORAGE");
var tenantId = Env("SIT_TENANT_ID");
var appId = Env("SIT_APP_ID");
// SECURITY-BASELINE-1 v2 point 2 (lane l44b): the app registration's api.requestedAccessTokenVersion as the deploy read it;
// only "2" (v2 access tokens, aud = the bare client id) keeps the bare id among the audiences - unset / 1 = api://<id> only
var v2AccessTokens = TokenCheck.V2AccessTokens(Environment.GetEnvironmentVariable("SIT_ACCESS_TOKEN_VERSION"));
var cred = new ManagedIdentityCredential(ManagedIdentityId.FromUserAssignedClientId(Env("AZURE_CLIENT_ID")));
var store = new Store(account, cred);   // SIT_SQL -> Azure SQL (owner 2026-11-19 "sql now"), else Storage
// the role store behind RoleOf / POST /api/roles (web/src/Roles.cs RoleStore; declared before anything that can sign in)
var roleRows = new StoreRoleRows(store, msg => app.Logger.LogWarning("{Message}", msg));
var blobs = store.Blobs;                 // logs + releases stay in Storage
var tz = TimeZoneInfo.FindSystemTimeZoneById("Europe/Copenhagen");
var oidc = new ConfigurationManager<OpenIdConnectConfiguration>(
    $"https://login.microsoftonline.com/{tenantId}/v2.0/.well-known/openid-configuration",
    new OpenIdConnectConfigurationRetriever(), new HttpDocumentRetriever { RequireHttps = true });
var jsonOpts = new JsonSerializerOptions { PropertyNamingPolicy = null };
var auditCounter = new AuditCounter();   // audit rows not written (AUDIT-1.3: never fails the action, never silent - shown on Health)
var idRx = new Regex("^[a-z0-9][a-z0-9-]{1,62}$");
// roles: Reader < Operator < SuperAdmin, plus Developer (phase 4) - the rules are in web/src/Roles.cs (Roles.Allows)
// cloud Run now / Stop: after queuing the command rows, a bare WAKE-UP on the storage queue 'sit-commands' starts the
// event-triggered caj-sit-commands within seconds (owner/Invardia 2026-11-24, option B'). The portal's only right there is
// Storage Queue Data Message Sender on that ONE queue; the message carries no command (the job reads and validates the rows).
// A failed wake-up loses nothing: the updater (every 15 min) carries out whatever is still queued.
var http = new HttpClient { Timeout = TimeSpan.FromSeconds(10) };
async Task WakeCommands() {
    try {
        var tok = await cred.GetTokenAsync(new Azure.Core.TokenRequestContext(["https://storage.azure.com/.default"]), default);
        using var req = new HttpRequestMessage(HttpMethod.Post, $"https://{account}.queue.core.windows.net/sit-commands/messages");
        req.Headers.Authorization = new System.Net.Http.Headers.AuthenticationHeaderValue("Bearer", tok.Token);
        req.Headers.Add("x-ms-version", "2021-12-02");
        req.Content = new StringContent("<QueueMessage><MessageText>wake</MessageText></QueueMessage>", System.Text.Encoding.UTF8, "application/xml");
        using var r = await http.SendAsync(req);
        if (!r.IsSuccessStatusCode) app.Logger.LogWarning("commands wake-up: HTTP {Status} - the updater carries the command out within 15 min", (int)r.StatusCode);
    } catch (Exception ex) { app.Logger.LogWarning("commands wake-up failed: {Message} - the updater carries the command out within 15 min", ex.Message); }
}

// ---- security headers on everything -------------------------------------------------------------------------------
app.Use(async (ctx, next) => {
    var h = ctx.Response.Headers;
    h["Referrer-Policy"] = "same-origin";   // built-in auth refuses a cookie POST without a Referer (403.60)
    h["X-Content-Type-Options"] = "nosniff";
    h["X-Frame-Options"] = "DENY";
    h["Content-Security-Policy"] = "default-src 'self'; img-src 'self' data:; style-src 'self' 'unsafe-inline'; script-src 'self'; connect-src 'self'; frame-ancestors 'none'";
    await next();
});
app.MapGet("/healthz", () => Results.Text("ok"));
app.UseDefaultFiles();
// the Help area's documents and What's new cards need a ScheduleIT role, like every /api read (review 2026-11-30: a person
// removed on the Users page may keep the enterprise-app assignment)
app.Use(async (ctx, next) => {
    // the path as the static-file provider reads it (leading slashes stripped, any case), so //docs/... is gated too
    var sp = (ctx.Request.Path.Value ?? "").TrimStart('/');
    if (sp.StartsWith("docs", StringComparison.OrdinalIgnoreCase) || sp.StartsWith("whats-new", StringComparison.OrdinalIgnoreCase)) {
        if (await Gate(ctx, "Reader") is null) return;
    }
    await next();
});
// .md = the product docs the Help area renders (copied in at deploy); served as text, never run
var types = new Microsoft.AspNetCore.StaticFiles.FileExtensionContentTypeProvider(); types.Mappings[".md"] = "text/plain; charset=utf-8";
// no browser cache for the GUI files: a normal reload always gets the deployed version (they are small)
app.UseStaticFiles(new StaticFileOptions { ContentTypeProvider = types, OnPrepareResponse = c => { c.Context.Response.Headers.CacheControl = "no-cache, must-revalidate"; } });
// the deployed release (set by deploy/Deploy-SitWeb.ps1); the GUI shows it and tells the user when a newer one is out
var release = new { version = Environment.GetEnvironmentVariable("SIT_VERSION") ?? "dev", commit = Environment.GetEnvironmentVariable("SIT_COMMIT") ?? "", releasedUtc =Environment.GetEnvironmentVariable("SIT_RELEASED_UTC") ?? "",
    notes = (Environment.GetEnvironmentVariable("SIT_RELEASE_NOTES") ?? "").Split('|', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries) };

// ---- identity from the VERIFIED access token ----------------------------------------------------------------------
// Microsoft's library judges it (web/src/TokenCheck.cs; the 1.2.24 alignment of SEC-DEVIATION-1). One naming a key the
// cached set does not hold makes the NEXT request read Entra's keys again (key rollover). The reason is logged, never sent.
async Task<System.Security.Claims.ClaimsIdentity?> CheckToken(string? tok, IEnumerable<string> audiences, string what, CancellationToken ct) => (await CheckTokenWhy(tok, audiences, what, ct)).id;
// the same, with the refusal's reason (the enrollment audit row records it, 1.2.26); never sent to the caller
async Task<(System.Security.Claims.ClaimsIdentity? id, string? why)> CheckTokenWhy(string? tok, IEnumerable<string> audiences, string what, CancellationToken ct) {
    if (string.IsNullOrEmpty(tok)) return (null, "no token was sent");
    var cfg = await oidc.GetConfigurationAsync(ct);
    var r = await TokenCheck.ValidateAsync(tok, TokenCheck.Parameters(tenantId, audiences, cfg.SigningKeys, TimeSpan.FromMinutes(2)));
    if (r.KeyNotFound) oidc.RequestRefresh();
    if (r.Identity is null) app.Logger.LogInformation("{What}: token refused by Microsoft.IdentityModel - {Reason}", what, r.Reason);
    return (r.Identity, r.Identity is null ? $"refused by Microsoft.IdentityModel: {r.Reason}" : null);
}
async Task<(string upn, string name, string oid, bool mfa)?> VerifyAsync(HttpContext ctx) {
    string? tok = ctx.Request.Headers["X-MS-TOKEN-AAD-ACCESS-TOKEN"].FirstOrDefault();
    var authz = ctx.Request.Headers.Authorization.FirstOrDefault();
    if (authz?.StartsWith("Bearer ", StringComparison.OrdinalIgnoreCase) == true) tok = authz[7..];
    var id = await CheckToken(tok, TokenCheck.AppAudiences(appId, v2AccessTokens), "sign-in", ctx.RequestAborted);
    if (id is null) return null;
    // SECURITY-BASELINE-1 v2 point 2: a bearer without the API's scp / roles (an ID token) is refused before anything else
    if (TokenCheck.ApiBearerRefusal(id) is { } nb) { app.Logger.LogInformation("sign-in: token refused - {Reason}", nb); return null; }
    // delegated only (app-only tokens refused), this tenant, an oid - the role store's key
    if (TokenCheck.PersonRefusal(id, tenantId) is { } why) { app.Logger.LogInformation("sign-in: token refused - {Reason}", why); return null; }
    string? C(string t) => TokenCheck.Claim(id, t);
    var upn = (C("upn") ?? C("preferred_username") ?? C("unique_name") ?? "").ToLowerInvariant();
    if (upn == "") return null;
    // MFA: the sign-in the token came from used a second factor (Entras amr claim) - required to approve a package
    var mfa = id.FindAll("amr").Any(c => c.Value == "mfa");
    return (upn, C("name") ?? upn, C("oid")!.ToLowerInvariant(), mfa);
}
// THE ROLE STORE IS KEYED BY THE PERSON'S ENTRA OBJECT ID (oid; SEC-DEVIATION-1 alignment 1.2.24): a UPN can be renamed or
// given to someone else, the oid cannot. Rows: roles / PartitionKey 'oid' / RowKey <oid> { Role, Upn (display only), By,
// AtUtc }. A row from before 1.2.24, or a person added by address whom the directory does not know yet, is PENDING:
// PartitionKey 'user' / RowKey <upn>. Its UPN is read ONCE - at that person's first verified sign-in - to write the oid row,
// and the UPN row is removed (audited role.assign, "re-keyed"). After that the UPN is never a key again.
// The logic is web/src/Roles.cs RoleStore (1.2.25: tested over a fake store in web/tests/RolesTests.cs).
Task RoleAudit(RoleAuditEntry a) => Audit(a.Action, a.Actor, a.Target, a.Text, before: a.Before, after: a.After);
Task<string?> RoleOf(string oid, string upn) => RoleStore.RoleOf(roleRows, oid, upn, RoleAudit, msg => app.Logger.LogWarning("{Message}", msg));
// Gate: verified identity + minimum role. Returns the user or writes 401/403.
async Task<(string upn, string name, string role, bool mfa, string oid)?> Gate(HttpContext ctx, string min) {
    var id = await VerifyAsync(ctx);
    if (id is null) { ctx.Response.StatusCode = 401; await ctx.Response.WriteAsJsonAsync(new { error = "reauth" }); return null; }
    var role = await RoleOf(id.Value.oid, id.Value.upn);
    if (role is null || !Roles.Allows(role, min)) {
        ctx.Response.StatusCode = 403; await ctx.Response.WriteAsJsonAsync(new { error = "forbidden", upn = id.Value.upn, role }); return null;
    }
    return (id.Value.upn, id.Value.name, role, id.Value.mfa, id.Value.oid);
}

// ---- helpers ------------------------------------------------------------------------------------------------------
async Task<JsonNode> JobList() {
    return JsonNode.Parse(await store.Config("jobs.json"))!;
}
Task<List<Dictionary<string, object?>>> Query(string table, string filter, int max = 5000) => store.Query(table, filter, max);
Dictionary<string, object?> Row(string pk, string rk, params (string k, object? v)[] f) { var d = new Dictionary<string, object?> { ["PartitionKey"] = pk, ["RowKey"] = rk }; foreach (var (k, v) in f) d[k] = v; return d; }
// runs NEWEST day first, so a cap drops the OLDEST runs (2026-11-19: oldest-first + the 1-minute updater filled the 5000
// cap before tonight's runs, and the board showed them as Planned). The updater's own runs only when asked for by job.
async Task<List<Dictionary<string, object?>>> RunsNewestFirst(int daysBack, string extra, int max, bool withUpdater) {
    var list = new List<Dictionary<string, object?>>();
    for (var d = 0; d <= daysBack && list.Count < max; d++) {
        var f = $"PartitionKey eq '{LocalDay(d)}'" + (withUpdater ? "" : " and JobId ne 'sit-updater' and JobId ne 'sit-commands'") + extra;
        list.AddRange(await Query("runs", f, max - list.Count));
    }
    return list;
}
string LocalDay(int daysBack) => TimeZoneInfo.ConvertTimeFromUtc(DateTime.UtcNow, tz).Date.AddDays(-daysBack).ToString("yyyyMMdd");
string Esc(string s) => s.Replace("'", "''");

// ---- read API -----------------------------------------------------------------------------------------------------
// ENV-NAME-MASTER (framework 8.14): Invardia's name for this environment, as the updater keeps it (releases/environment.json;
// read at most every 5 minutes); until it exists, the install's own name (SIT_ENVIRONMENT). Never a key: shown only.
string envNameCache = ""; DateTime envNameAt = DateTime.MinValue;
async Task<string> EnvironmentName() {
    if (DateTime.UtcNow - envNameAt < TimeSpan.FromMinutes(5) && envNameCache != "") return envNameCache;
    var name = "";
    try {
        var bc = blobs.GetBlobContainerClient("releases").GetBlobClient("environment.json");
        if ((await bc.ExistsAsync()).Value) name = JsonNode.Parse((await bc.DownloadContentAsync()).Value.Content.ToString())?["name"]?.GetValue<string>() ?? "";
    } catch { }
    if (name == "") name = Environment.GetEnvironmentVariable("SIT_ENVIRONMENT") ?? "";
    envNameCache = name; envNameAt = DateTime.UtcNow;
    return name;
}

// RING-AUTHORITY-1 point 4(d): the header shows the ring the updater EFFECTIVELY updates from (releases/ring-state.json:
// Invardia's record, or the own ring as its fallback; read at most every 5 minutes); until it exists, the install's own
// ring (SIT_RING). Shown only.
int? ringCache = null; DateTime ringAt = DateTime.MinValue;
async Task<int?> EffectiveRing() {
    if (DateTime.UtcNow - ringAt < TimeSpan.FromMinutes(5) && ringCache is not null) return ringCache;
    int? ring = null;
    try {
        var bc = blobs.GetBlobContainerClient("releases").GetBlobClient("ring-state.json");
        if ((await bc.ExistsAsync()).Value) {
            var r = JsonNode.Parse((await bc.DownloadContentAsync()).Value.Content.ToString())?["ring"];
            if (r is not null && int.TryParse(r.ToString(), out var n) && n is >= 0 and <= 3) ring = n;
        }
    } catch { }
    ring ??= int.TryParse(Environment.GetEnvironmentVariable("SIT_RING"), out var rg) ? rg : (int?)null;
    ringCache = ring; ringAt = DateTime.UtcNow;
    return ring;
}

app.MapGet("/api/me", async (HttpContext ctx) => {
    var id = await VerifyAsync(ctx);
    if (id is null) return Results.Json(new { error = "reauth" }, statusCode: 401);
    // environment + ring: the header's ENVIRONMENT group (BRAND-2.2); the ring the updater follows (RING-AUTHORITY-1)
    return Results.Json(new { id.Value.upn, id.Value.name, id.Value.oid, role = await RoleOf(id.Value.oid, id.Value.upn), tenantId, account, release,
        runFreshMinutes = RunGuard.FreshMinutes,   // NO-SILENT-ACTION-1: the page applies the server's run rule (product review M2)
        environment = await EnvironmentName(), ring = await EffectiveRing() });
});

app.MapGet("/api/state", async (HttpContext ctx) => {
    if (await Gate(ctx, "Reader") is null) return Results.Empty;
    var list = await JobList();
    var runs = await RunsNewestFirst(2, "", 5000, false);
    var agents = await Query("agents", "PartitionKey eq 'agent'");
    var cmds = await Query("commands", RunGuard.StateCommandsFilter(DateTime.UtcNow), 1000);   // NO-SILENT-ACTION-1 (1.2.20 lane l4)
    return Results.Json(new { list, runs, agents, commands = cmds, serverUtc = DateTime.UtcNow.ToString("o"), release }, jsonOpts);
});

app.MapGet("/api/runs", async (HttpContext ctx, string? job, int? days, string? status) => {
    if (await Gate(ctx, "Reader") is null) return Results.Empty;
    var f = "";
    if (!string.IsNullOrEmpty(job)) { if (!idRx.IsMatch(job)) return Results.BadRequest(); f += $" and JobId eq '{Esc(job)}'"; }
    if (!string.IsNullOrEmpty(status)) { if (!Regex.IsMatch(status, "^[A-Za-z]+$")) return Results.BadRequest(); f += $" and Status eq '{status}'"; }
    return Results.Json(await RunsNewestFirst(Math.Clamp(days ?? 7, 0, 400), f, 3000, !string.IsNullOrEmpty(job)), jsonOpts);
});

app.MapGet("/api/log", async (HttpContext ctx, string pk, string rk, long? offset) => {
    if (await Gate(ctx, "Reader") is null) return Results.Empty;
    if (!Regex.IsMatch(pk, "^\\d{8}$") || !Regex.IsMatch(rk, "^[0-9]{8}-[0-9]{6}-[a-z0-9-]+$")) return Results.BadRequest();
    var run = await store.Get("runs", pk, rk);
    if (run is null) return Results.NotFound();
    var blob = blobs.GetBlobContainerClient("logs").GetBlobClient(Store.Str(run, "LogBlob"));
    long off = Math.Max(0, offset ?? 0); string text = "";
    try {
        var props = await blob.GetPropertiesAsync();
        if (props.Value.ContentLength > off) {
            var r = await blob.DownloadContentAsync(new BlobDownloadOptions { Range = new HttpRange(off, Math.Min(props.Value.ContentLength - off, 8 * 1024 * 1024)) });
            text = r.Value.Content.ToString(); off += r.Value.Content.ToMemory().Length;
        }
    } catch (RequestFailedException e) when (e.Status == 404) { }
    return Results.Json(new { text, offset = off, run }, jsonOpts);
});

// health: the watcher's setup checks (alerts/uplink/setup - the SAME list it sends Invardia), the database size, the agents
app.MapGet("/api/health", async (HttpContext ctx) => {
    if (await Gate(ctx, "Reader") is null) return Results.Empty;
    var row = await store.Get("alerts", "uplink", "setup");
    object? steps = null; string? at = null;
    if (Store.Str(row, "Steps") is { } js) { steps = JsonNode.Parse(js); at = Store.Str(row, "AtUtc"); }
    object? db = null;
    try { if (await store.Size() is { } sz) db = new { usedMb = sz.usedMb, maxMb = sz.maxMb }; } catch { }
    string? latest = null;
    try { latest = JsonNode.Parse((await blobs.GetBlobContainerClient("releases").GetBlobClient("latest.json").DownloadContentAsync()).Value.Content.ToString())?["version"]?.GetValue<string>(); } catch { }
    // onDemand: the server is an on-demand test server (its HOSTS row's flag, set by a SuperAdmin): offline is not silent
    var onDemand = (await Query("hosts", "PartitionKey eq 'host'")).Where(h => Store.Str(h, "OnDemand") is "True" or "true").Select(h => (Store.Str(h, "RowKey") ?? "").ToLowerInvariant()).ToHashSet();
    var agents = (await Query("agents", "PartitionKey eq 'agent'")).Select(a => new { name = Store.Str(a, "RowKey"), version = Store.Str(a, "AgentVersion") ?? Store.Str(a, "Version"), heartbeatUtc = Store.Str(a, "HeartbeatUtc"),
        onDemand = onDemand.Contains((Store.Str(a, "RowKey") ?? "").ToLowerInvariant()) });
    // ALERT-MAIL-1 point 4 (1.2.22): the alert view - every open alert, mailed or only recorded (a lower alert level filters
    // the mail, never the record), and those that cleared in the last 7 days. The watcher keeps them (alerts, PartitionKey open).
    var cut = DateTime.UtcNow.AddDays(-7);
    var openAlerts = (await Query("alerts", "PartitionKey eq 'open'", 500))
        .Where(a => Store.Str(a, "State") is not ("resolved" or "closed") || (Store.Date(a, "ResolvedUtc") is { } ru && ru >= cut))
        .Select(a => new { key = Store.Str(a, "RowKey"), kind = Store.Str(a, "Kind"), subject = Store.Str(a, "Subject"), jobId = Store.Str(a, "JobId"), level = Store.Str(a, "Class"),
            state = Store.Str(a, "State"), count = Store.Int(a, "Count"), firstUtc = Store.Date(a, "FirstUtc")?.ToString("o"), lastSeenUtc = Store.Date(a, "LastSeenUtc")?.ToString("o"),
            lastMailUtc = Store.Date(a, "LastMailUtc")?.ToString("o"), resolvedUtc = Store.Date(a, "ResolvedUtc")?.ToString("o") })
        .OrderBy(a => a.state is "resolved" or "closed").ThenByDescending(a => a.lastSeenUtc).ToList();
    return Results.Json(new { steps, checkedAt = at, database = db, agentVersion = latest, agents, auditWriteFailures = auditCounter.Failures, alerts = openAlerts }, jsonOpts);
});

// the Security image release overview (framework SEC-RELEASE-TIMELINE-1): only recorded step times, never guessed
app.MapGet("/api/security-releases", async (HttpContext ctx) => {
    if (await Gate(ctx, "Reader") is null) return Results.Empty;
    return Results.Json(await store.SecurityReleases(), jsonOpts);
});
// the Security page's "Base images" card (ADMIN-UX-1 point 7): the state deploy/Deploy-SitWeb.ps1 read from Microsoft's
// registry at deploy time (SIT_BASE_IMAGES); read-only, no outbound call from the portal
app.MapGet("/api/base-images", async (HttpContext ctx) => {
    if (await Gate(ctx, "Reader") is null) return Results.Empty;
    JsonNode? images = null;
    try { if (Environment.GetEnvironmentVariable("SIT_BASE_IMAGES") is { Length: > 0 } bi) images = JsonNode.Parse(bi); } catch { }
    return Results.Json(new { images }, jsonOpts);
});

// ADMIN-UX-1 phase 3: the shared Azure runner's rights profiles for New job and the package approval screen - name, the
// rights in plain language, size, whether its runner is deployed, and the cost rate when one is configured. Set by
// deploy/Deploy-SitWeb.ps1 from deploy/sit-identity-rights.json (SIT_RIGHTS_PROFILES); read-only, no outbound call.
JsonNode? RightsProfiles() {
    try { if (Environment.GetEnvironmentVariable("SIT_RIGHTS_PROFILES") is { Length: > 0 } rp) return JsonNode.Parse(rp); } catch { }
    return null;
}
app.MapGet("/api/rights-profiles", async (HttpContext ctx) => {
    if (await Gate(ctx, "Reader") is null) return Results.Empty;
    var rp = RightsProfiles();
    return Results.Json(new { profiles = rp?["profiles"] ?? new JsonArray(), rate = rp?["rate"] }, jsonOpts);
});
// ---- EDITIONS-1: the edition (web/src/Edition.cs) ----------------------------------------------------------------------
// caj-sit-updater verifies the signed licence (pinned licensing keys, the real tenant) and publishes the result as
// releases/edition.json; read here at most once a minute, and only when a gate could refuse. No summary = not known yet:
// nothing is refused (review 1.2.17, high). A read that fails keeps the last one read (none yet = not known yet) - never
// "Community" because of a network error.
JsonNode? editionSummary = null; var editionReadUtc = DateTime.MinValue;
async Task<Edition.State> EditionNow() {
    if (DateTime.UtcNow - editionReadUtc > TimeSpan.FromSeconds(60)) {
        try {
            var bc = blobs.GetBlobContainerClient("releases").GetBlobClient("edition.json");
            editionSummary = (await bc.ExistsAsync()).Value ? JsonNode.Parse((await bc.DownloadContentAsync()).Value.Content.ToString()) : null;
            editionReadUtc = DateTime.UtcNow;
        } catch (Exception ex) when (ex is RequestFailedException or JsonException) {
            app.Logger.LogWarning("edition: releases/edition.json could not be read: {Message} - the last summary read is used", ex.Message);
        }
    }
    return Edition.FromSummary(editionSummary, DateTime.UtcNow);
}
// a Pro action on Community: the plain text and the error code the portal and the CLI recognise
IResult Upgrade(string why) => Results.Json(new { error = why, code = Edition.UpgradeCode }, statusCode: 403);
// the enrolled servers (Edition.CountServers): Azure jobs are never counted
async Task<int> ServerCount(string except = "") {
    var hosts = (await Query("hosts", "PartitionKey eq 'host'")).Select(r => (Store.Str(r, "RowKey") ?? "", Store.Str(r, "State")));
    var agents = (await Query("agents", "PartitionKey eq 'agent'")).Select(a => Store.Str(a, "RowKey") ?? "");
    return Edition.CountServers(hosts, agents, except);
}
// the header and Settings: edition, validity, the server count against the licence's limit, and which features this edition has
// (no licence id, customer name or tenant: customer-facing)
app.MapGet("/api/edition", async (HttpContext ctx) => {
    if (await Gate(ctx, "Reader") is null) return Results.Empty;
    var st = await EditionNow();
    var use = Edition.ServerUse(st, await ServerCount());
    return Results.Json(new { edition = st.Name, status = st.Status, unreadable = st.Unreadable, waiting = st.Waiting, pro = st.Pro, inGrace = st.InGrace, lapsed = st.Lapsed, reason = st.Reason, sku = st.Sku,
        validFrom = st.ValidFrom, validTo = st.ValidTo, graceUntil = st.GraceUntil, limitProblem = st.LimitProblem, checkedUtc = st.CheckedUtc,
        servers = new { used = use.used, limit = use.limit, percent = use.percent, state = use.state },
        features = Edition.Features.Keys.ToDictionary(k => k, k => Edition.Has(st, k)) }, jsonOpts);
});

// cloud-add is applied by any server's agent (no script to pin: the package is approved): the same routing as every
// list-wide edit (ADMIN-UX-1 phase 2) - the active server with the freshest heartbeat, never a name written into the code
async Task<string?> AnyActiveAgent() => (await ActiveHosts()).FirstOrDefault();
// NO-SILENT-ACTION-1 (RunGuard): each server's state (hosts) and the jobs with a run going - a Running run whose
// heartbeat is under 10 minutes old blocks a start (a run whose agent died is not "running" for ever); ANY Running run allows a
// Stop (a quiet task may not beat for a while - a Stop is never refused while a run row says Running)
async Task<(Dictionary<string, string> hostState, HashSet<string> running, HashSet<string> runningAny)> RunGuardFacts() {
    var hs = (await Query("hosts", "PartitionKey eq 'host'")).ToDictionary(r => (Store.Str(r, "RowKey") ?? "").ToLowerInvariant(), r => Store.Str(r, "State") ?? "");
    var rows = await RunsNewestFirst(1, " and Status eq 'Running'", 1000, true);
    var run = rows.Where(r => Store.Date(r, "HeartbeatUtc") is { } hb && DateTimeOffset.UtcNow - hb < TimeSpan.FromMinutes(RunGuard.FreshMinutes)).Select(r => Store.Str(r, "JobId") ?? "").ToHashSet();
    return (hs, run, rows.Select(r => Store.Str(r, "JobId") ?? "").ToHashSet());
}

// ---- the Audit view (framework AUDIT-1.3 / 1.4; 1.2.21) ----------------------------------------------------------------
// SuperAdmin only (the contract: Admin and above read the whole trail, 403 below). Newest first, paged here; free text over
// actor / action / target / outcome / change, a category (the action's domain), an outcome, a time window (last N months,
// 0 = all, or from / to dates), sortable columns, and a before -> after change summary per row. The CSV export and the
// evidence print read the WHOLE filtered result and are audited themselves (audit.export).
const int auditWindowMax = 100000;
async Task<(AuditLog.Query q, DateTime? from, DateTime? to, List<Dictionary<string, object?>> all, int total, List<Dictionary<string, object?>> page)> AuditRead(HttpContext ctx) {
    var qs = ctx.Request.Query;
    string? P(string k) => qs.TryGetValue(k, out var v) && v.Count > 0 && !string.IsNullOrWhiteSpace(v[0]) ? v[0]!.Trim() : null;
    // BRAND-2.10 inputs (1.2.21 review J3): the page converts the person's local From / To days to UTC instants; a bare
    // date is a UTC day (AuditLog.ParseBound)
    var months = int.TryParse(P("months"), out var m) ? Math.Clamp(m, 0, 120) : 1;
    var from = AuditLog.ParseBound(P("from"), false) ?? (months == 0 ? null : DateTime.UtcNow.AddMonths(-months));
    var to = AuditLog.ParseBound(P("to"), true);   // the "to" day counts whole
    var q = new AuditLog.Query(P("q") is { } qq && qq.Length > 200 ? qq[..200] : P("q"), P("category"), P("outcome"), P("sort") ?? "TsUtc", P("dir") != "asc",
        int.TryParse(P("page"), out var pg) ? pg : 1, int.TryParse(P("size"), out var sz) ? sz : 100);
    var rows = (await store.AuditWindow(from, to, auditWindowMax)).Select(AuditLog.Normalize);
    var (page, total, all) = AuditLog.Filter(rows, q);
    return (q, from, to, all, total, page);
}
app.MapGet("/api/audit", async (HttpContext ctx) => {
    if (await Gate(ctx, "SuperAdmin") is null) return Results.Empty;
    var r = await AuditRead(ctx);
    return Results.Json(new { rows = r.page, total = r.total, page = Math.Max(1, r.q.Page), size = Math.Clamp(r.q.Size, 1, 500), fromUtc = r.from?.ToString("o"), toUtc = r.to?.ToString("o"),
        categories = AuditLog.Actions.Select(AuditLog.Category).Distinct(), outcomes = AuditLog.Outcomes }, jsonOpts);
});
// format csv: a file of the whole filtered result; format print: the same rows as JSON for the print page, with who
// printed it and when. Both are written to the audit first (what was exported, the filter, the row count).
app.MapGet("/api/audit/export", async (HttpContext ctx, string? format) => {
    var u = await Gate(ctx, "SuperAdmin"); if (u is null) return Results.Empty;
    var print = format == "print";
    var r = await AuditRead(ctx);
    var filter = new { r.q.Q, r.q.Category, r.q.Outcome, fromUtc = r.from?.ToString("o"), toUtc = r.to?.ToString("o"), sort = r.q.Sort, dir = r.q.Desc ? "desc" : "asc" };
    await Audit("audit.export", u.Value.upn, "audit|sit.audit", $"audit trail {(print ? "printed as evidence" : "exported as CSV")}: {r.total} row(s)", after: new { format = print ? "print" : "csv", rows = r.total, filter });
    if (print) return Results.Json(new { rows = r.all, total = r.total, filter, printedBy = u.Value.upn, printedUtc = DateTime.UtcNow.ToString("o") }, jsonOpts);
    return Results.File(System.Text.Encoding.UTF8.GetPreamble().Concat(System.Text.Encoding.UTF8.GetBytes(AuditLog.Csv(r.all))).ToArray(), "text/csv; charset=utf-8", $"scheduleit-audit-{DateTime.UtcNow:yyyyMMdd-HHmm}.csv");
});

// ---- commands (the only way the web changes anything) --------------------------------------------------------------
// dryrun (phase 4): a run of a package that supports it, where every change is only recorded. A server agent or cloud
// worker that does not know it refuses it as an unknown action - it never becomes a real run.
string[] runActions = ["run", "stop", "rerun", "dryrun"];
string[] editOps = ["enable", "disable", "set-schedule", "clone", "remove", "rehash", "task-set", "set-props", "add", "task-add", "set-policy",
    "move", "task-remove", "task-move", "runas-add", "runas-verify", "runas-remove", "set-maintenance", "cloud-add"];
// the servers that take commands, freshest heartbeat first: a hosts row Active, or a server whose agent reports and that
// has no hosts row (a server installed before the hosts table) - never a name written into the code (ADMIN-UX-1 phase 2)
async Task<List<string>> ActiveHosts() {
    var rows = await Query("hosts", "PartitionKey eq 'host'");
    var state = rows.ToDictionary(r => (Store.Str(r, "RowKey") ?? "").ToLowerInvariant(), r => Store.Str(r, "State") ?? "");
    var beats = (await Query("agents", "PartitionKey eq 'agent'")).Select(a => (name: (Store.Str(a, "RowKey") ?? "").ToLowerInvariant(), hb: Store.Date(a, "HeartbeatUtc") ?? DateTimeOffset.MinValue)).ToList();
    var names = state.Where(kv => kv.Value == "Active").Select(kv => kv.Key).Union(beats.Where(b => !state.ContainsKey(b.name)).Select(b => b.name)).Where(n => n != "").Distinct();
    return names.OrderByDescending(n => beats.Where(b => b.name == n).Select(b => b.hb).DefaultIfEmpty(DateTimeOffset.MinValue).Max()).ThenBy(n => n).ToList();
}
// a server whose agent reports Capabilities knows the phase-2 edits (move, run-as accounts); an older agent would refuse them
async Task<string?> NeedsNewAgent(string h, string what) {
    var a = await store.Get("agents", "agent", h);
    return string.IsNullOrEmpty(Store.Str(a, "Capabilities")) ? $"{what} needs a newer agent on {h}: it updates itself within 30 minutes of a release - try again then" : null;
}
// review 1.2.16 H1: ONE check for every job-list shape an older agent would refuse the WHOLE list for (the phase-5
// scheduling depth, cloud-add): refused while any server seen in the last 7 days reports an older AgentVersion
// (web/src/AgentVersions.cs; the agent applies the same rule again, Assert-SitAgentsForEdit)
async Task<string?> NeedsAgentsAt(string min, string what) {
    var rows = await Query("agents", "PartitionKey eq 'agent'");
    var old = AgentVersions.Older(rows.Select(a => (Store.Str(a, "RowKey") ?? "", Store.Str(a, "AgentVersion") ?? Store.Str(a, "Version"), Store.Date(a, "HeartbeatUtc"))), min, DateTimeOffset.UtcNow);
    return old.Count > 0 ? AgentVersions.Refusal(what, min, old) : null;
}
var runAsRx = new Regex(@"^[A-Za-z0-9.-]+\\[A-Za-z0-9._-]+\$$");
var hostRx = new Regex("^[a-z0-9][a-z0-9-]{0,62}$");   // a server's computer name (also the hosts endpoints below)
app.MapPost("/api/commands", async (HttpContext ctx) => {
    var u = await Gate(ctx, "Operator"); if (u is null) return Results.Empty;
    var body = await JsonNode.ParseAsync(ctx.Request.Body);
    var action = body?["action"]?.GetValue<string>() ?? "";
    var reason = (body?["reason"]?.GetValue<string>() ?? "").Trim();
    if (reason.Length > 300) reason = reason[..300];
    var ids = body?["jobIds"]?.AsArray().Select(x => x!.GetValue<string>()).ToList() ?? [];
    var opName = action == "edit" ? body?["edit"]?["op"]?.GetValue<string>() ?? "" : "";
    // AUDIT-1: one request id for this click, on every command row it queues and on its command.queue audit row; the agent
    // or worker that applies a command writes its own row with the same CorrelationId
    var requestId = Guid.NewGuid().ToString("N");
    async Task AuditQueued(IEnumerable<string> keys, string target, string details, string outcome = "ok", string? error = null) =>
        await Audit("command.queue", u.Value.upn, target, details, reason: reason == "" ? null : reason, outcome: outcome, error: error,
            after: new { action, op = opName == "" ? null : opName, commands = keys.ToArray() }, correlationId: requestId);
    // review 1.2.16 H1: wait-for, finish by, a named calendar, a repeating window, catch-up and set-rules only once every
    // server runs an agent that knows them - an older one refuses the WHOLE job list (removing a setting is always fine)
    if (action == "edit" && AgentVersions.ScheduleDepthUse(body?["edit"]) is { } depth && await NeedsAgentsAt(AgentVersions.ScheduleDepthMin, depth) is { } tooOld)
        return Results.BadRequest(new { error = tooOld });
    // maintenance windows belong to the whole list, not to a job: one command, applied by the first active server's agent
    // (newest heartbeat, never a name in the code) ... and so do the schedule rules (named calendars, recipients per
    // group; ADMIN-UX-1 phase 5) - same routing, SuperAdmin only
    if (opName is "set-maintenance" or "set-rules") {
        if (opName == "set-rules" && u.Value.role != "SuperAdmin") return Results.Json(new { error = "SuperAdmin only" }, statusCode: 403);
        var mp = body!["edit"]!.ToJsonString(); if (mp.Length > (opName == "set-rules" ? 8000 : 2000)) return Results.BadRequest(new { error = "edit too large" });
        // EDITIONS-1: repeating / catch-up windows, named calendars and recipients per group are Pro (one-off windows are not)
        if (Edition.EditFeatures(opName, body!["edit"] as JsonObject, null).Count > 0 && Edition.EditRefusal(await EditionNow(), opName, body!["edit"] as JsonObject, null) is { } mpw) return Upgrade(mpw);
        var mh = (await ActiveHosts()).FirstOrDefault();
        if (mh is null) return Results.BadRequest(new { error = "no active server to apply the change - add or resume a server first" });
        var mrk = DateTime.UtcNow.ToString("yyyyMMddHHmmssfff") + "-" + Guid.NewGuid().ToString("N")[..6];
        await store.Put("commands", Row(mh, mrk, ("Action", "edit"), ("JobId", ""), ("Payload", mp), ("RequestedBy", $"{u.Value.upn} (web)"), ("Reason", reason), ("Status", "Queued"), ("QueuedUtc", DateTime.UtcNow), ("RequestId", requestId)), insertOnly: true);
        await AuditQueued([$"{mh}|{mrk}"], "joblist|jobs.json", $"{opName} queued for the agent of {mh}");
        return Results.Json(new { queued = new[] { $"{mh}|{mrk}" } });
    }
    // a server's run-as accounts (SuperAdmin: an account decides what a job may reach): queued to THAT server, which keeps
    // the list and verifies the account itself; no job is named
    if (opName is "runas-add" or "runas-verify" or "runas-remove") {
        if (u.Value.role != "SuperAdmin") return Results.Json(new { error = "SuperAdmin only" }, statusCode: 403);
        var rh = (body!["edit"]!["host"]?.GetValue<string>() ?? "").ToLowerInvariant();
        var acctName = body!["edit"]!["account"]?.GetValue<string>() ?? "";
        if (!hostRx.IsMatch(rh)) return Results.BadRequest(new { error = "host" });
        if (!runAsRx.IsMatch(acctName)) return Results.BadRequest(new { error = "account: a gMSA name, DOMAIN\\name$" });
        var rhs = Store.Str(await store.Get("hosts", "host", rh), "State");
        if (!(rhs is "Active" or "Paused" || (rhs is null && await store.Get("agents", "agent", rh) is not null))) return Results.BadRequest(new { error = $"server {rh} is not an active ScheduleIT server" });
        if (await NeedsNewAgent(rh, "Run-as accounts") is { } old) return Results.BadRequest(new { error = old });
        var rp = new JsonObject { ["op"] = opName, ["account"] = acctName }.ToJsonString();
        var rrk = DateTime.UtcNow.ToString("yyyyMMddHHmmssfff") + "-" + Guid.NewGuid().ToString("N")[..6];
        await store.Put("commands", Row(rh, rrk, ("Action", "edit"), ("JobId", ""), ("Payload", rp), ("RequestedBy", $"{u.Value.upn} (web)"), ("Reason", reason), ("Status", "Queued"), ("QueuedUtc", DateTime.UtcNow), ("RequestId", requestId)), insertOnly: true);
        await AuditQueued([$"{rh}|{rrk}"], $"runas|{rh}/{acctName}", $"{opName} {acctName} queued for {rh}");
        return Results.Json(new { queued = new[] { $"{rh}|{rrk}" } });
    }
    if (ids.Count == 0 || ids.Count > 200 || ids.Any(i => !idRx.IsMatch(i))) return Results.BadRequest(new { error = "jobIds" });
    var list = await JobList();
    var jobs = list["jobs"]!.AsArray().Select(j => j!).ToDictionary(j => j["id"]!.GetValue<string>());
    var isAdd = opName == "add";
    if (isAdd) {   // a NEW job: the id must be free; the agent checks the script path (allowed roots) and pins its hash
        if (u.Value.role != "SuperAdmin") return Results.Json(new { error = "SuperAdmin only" }, statusCode: 403);
        if (ids.Count != 1 || jobs.ContainsKey(ids[0])) return Results.BadRequest(new { error = "new job id exists" });
        jobs[ids[0]] = JsonNode.Parse("{\"runner\":\"local\"}")!;
    }
    // ADMIN-UX-1 phase 3: a new job on the SHARED Azure runner (edit cloud-add) - SuperAdmin, like add; a known profile whose
    // runner is deployed; saved by the freshest active server's agent (no script to pin there: the package is approved)
    if (action == "edit" && body?["edit"]?["op"]?.GetValue<string>() == "cloud-add") {
        if (u.Value.role != "SuperAdmin") return Results.Json(new { error = "SuperAdmin only" }, statusCode: 403);
        if (ids.Count != 1 || jobs.ContainsKey(ids[0])) return Results.BadRequest(new { error = "new job id exists" });
        var prof = body?["edit"]?["profile"]?.GetValue<string>() ?? "";
        var known = RightsProfiles()?["profiles"]?.AsArray().FirstOrDefault(x => x?["name"]?.GetValue<string>() == prof);
        if (known is null) return Results.BadRequest(new { error = $"rights profile '{prof}' does not exist" });
        if (known["deployed"]?.GetValue<bool>() != true) return Results.BadRequest(new { error = $"rights profile '{prof}' is not set up in Azure yet" });
        // the same check as the agent's (Invoke-SitCloudAdd): an older server would refuse the whole job list (review 1.2.16 H1)
        if (await NeedsAgentsAt(AgentVersions.SharedRunnerMin, "An Azure job") is { } oldAz) return Results.BadRequest(new { error = oldAz });
        var ah = await AnyActiveAgent();
        if (ah is null) return Results.BadRequest(new { error = "no ScheduleIT server is online to save the job - try again when one is" });
        jobs[ids[0]] = new JsonObject { ["host"] = ah, ["runner"] = "cloud" };
    }
    if (ids.Any(i => !jobs.ContainsKey(i))) return Results.BadRequest(new { error = "unknown job" });
    var who = $"{u.Value.upn} (web)";
    var created = new List<string>();
    string NewKey() => DateTime.UtcNow.ToString("yyyyMMddHHmmssfff") + "-" + Guid.NewGuid().ToString("N")[..6];
    var active = await ActiveHosts();
    if (isAdd || opName == "move") {   // a new job lands on, and a moved job goes to, the server the person picked
        var h = (body?["edit"]?["host"]?.GetValue<string>() ?? "").ToLowerInvariant();
        if (!hostRx.IsMatch(h)) return Results.BadRequest(new { error = "choose the server" });
        if (!active.Contains(h)) return Results.BadRequest(new { error = $"server {h} is not an active ScheduleIT server" });
        if (opName == "move") {
            if (u.Value.role != "SuperAdmin") return Results.Json(new { error = "SuperAdmin only" }, statusCode: 403);
            if (ids.Any(i => jobs[i]["runner"]?.GetValue<string>() != "local")) return Results.BadRequest(new { error = "only a job on a server can move to a server" });
            if (await NeedsNewAgent(h, "Moving a job") is { } old) return Results.BadRequest(new { error = old });
            var ra = body?["edit"]?["runAs"]?.GetValue<string>() ?? "SYSTEM";
            if (ra != "SYSTEM" && !runAsRx.IsMatch(ra)) return Results.BadRequest(new { error = "runAs: SYSTEM or a gMSA, DOMAIN\\name$" });
        }
        foreach (var i in ids) jobs[i] = JsonNode.Parse(jobs[i]!.ToJsonString())!;   // a copy: routing only, the list is never written here
        foreach (var i in ids) jobs[i]!["host"] = h;   // the agent of THAT server applies it (it pins the scripts there)
    }
    var fallbackHost = active.FirstOrDefault() ?? "";   // a job with no server (a cloud job's list edit): the first active server
    // EDITIONS-1: run now / rerun / stop of any job is in every edition (a job keeps running after a lapse); run with
    // options and a dry run need Pro
    var runPro = runActions.Contains(action) ? Edition.RunFeatures(action, body?["parameters"] is JsonObject gp && gp.Count > 0) : new List<string>();
    if (runPro.Count > 0 && Edition.Gates(await EditionNow())) return Upgrade(Edition.UpgradeMessage(runPro));
    var refusedRuns = new List<string>();
    if (runActions.Contains(action)) {
        // NO-SILENT-ACTION-1 (1.2.19): what the agent would refuse is refused here, with the reason (web/src/RunGuard.cs)
        var guard = await RunGuardFacts();
        foreach (var id in ids) {
            var j = jobs[id];
            // cloud jobs: queued to partition 'cloud' and started by caj-sit-updater (the web itself holds no Azure right)
            var host = j["runner"]?.GetValue<string>() == "cloud" ? "cloud" : (j["host"]?.GetValue<string>() ?? fallbackHost).ToLowerInvariant();
            if (host == "") return Results.BadRequest(new { error = $"{id} has no server" });
            if (RunGuard.Refusal(action, id, host, guard.hostState.GetValueOrDefault(host), (action == "stop" ? guard.runningAny : guard.running).Contains(id)) is { } why) { refusedRuns.Add(why); continue; }
            // run with options: only parameters the job DECLARES, only allowed values / matching its pattern (checked again by the runner)
            string? paramJson = null;
            if (action is "run" or "dryrun" && body?["parameters"] is JsonObject given && given.Count > 0) {
                var decl = j["policy"]?["params"]?.AsArray().Where(x => x is not null).ToDictionary(x => x!["name"]!.GetValue<string>(), x => x!) ?? [];
                foreach (var kv in given) {
                    if (!decl.TryGetValue(kv.Key, out var d)) return Results.BadRequest(new { error = $"{id} has no parameter '{kv.Key}'" });
                    var v = kv.Value?.GetValue<string>() ?? "";
                    var vals = d["values"]?.AsArray().Select(x => x!.ToString()).ToList();
                    var pat = d["pattern"]?.GetValue<string>();
                    if (Regex.IsMatch(v, "[\\r\\n\\x00`\"']") || (vals is { Count: > 0 } && !vals.Contains(v)) || (pat is not null && !Regex.IsMatch(v, $"^(?:{pat})$", RegexOptions.None, TimeSpan.FromSeconds(1))))
                        return Results.BadRequest(new { error = $"{id}: '{v}' is not an allowed value for {kv.Key}" });
                }
                paramJson = given.ToJsonString();
            }
            var rk = NewKey();
            await store.Put("commands", Row(host, rk, ("Action", action), ("JobId", id), ("RequestedBy", who), ("Reason", reason), ("Status", "Queued"), ("QueuedUtc", DateTime.UtcNow), ("Params", paramJson), ("RequestId", requestId)), insertOnly: true);
            created.Add($"{host}|{rk}");
        }
        if (created.Any(c => c.StartsWith("cloud|"))) await WakeCommands();   // one wake-up for all of them
        // every job refused: nothing was queued - say why, at the click; some refused: the others are queued and the
        // refused ones are named in the answer (the page shows them)
        if (created.Count == 0 && refusedRuns.Count > 0) {
            await AuditQueued([], $"job|{string.Join(",", ids)}", $"{action} refused", "refused", string.Join(" · ", refusedRuns));
            return Results.Json(new { error = string.Join(" · ", refusedRuns), code = "refused" }, statusCode: 409);
        }
    } else if (action == "edit") {
        var edit = body?["edit"]?.AsObject();
        var op = edit?["op"]?.GetValue<string>() ?? "";
        if (!editOps.Contains(op)) return Results.BadRequest(new { error = "op" });
        // remove / reorder tasks change what runs: SuperAdmin, as a new task (ADMIN-UX-1 phase 2)
        if (op is "remove" or "rehash" or "task-remove" or "task-move" && u.Value.role != "SuperAdmin") return Results.Json(new { error = "SuperAdmin only" }, statusCode: 403);
        // task-remove / task-move are phase-2 edits: the job's server must report Capabilities, like a move (review 1.2.16 H1 d)
        if (op is "task-remove" or "task-move")
            foreach (var th in ids.Select(i => (jobs[i]!["host"]?.GetValue<string>() ?? "").ToLowerInvariant()).Where(x => x != "").Distinct())
                if (await NeedsNewAgent(th, "Removing or reordering a task") is { } oldT) return Results.BadRequest(new { error = oldT });
        // a new job in Azure (ADMIN-UX-1 phase 3): SuperAdmin, like add (also checked where it is routed, above)
        if (op == "cloud-add" && u.Value.role != "SuperAdmin") return Results.Json(new { error = "SuperAdmin only" }, statusCode: 403);
        // a new script path or task pins a script's SHA-256 - the same trust as Re-approve, so SuperAdmin only (review 1.2.15
        // round 2: an Operator could re-pin a changed script through task-set). Arguments / continue-on-error stay Operator.
        if ((op == "task-add" || (op == "task-set" && (edit?["script"] is not null || edit?["type"] is not null))) && u.Value.role != "SuperAdmin")
            return Results.Json(new { error = "SuperAdmin only: a task's script, type or a new task" }, statusCode: 403);
        var payload = edit!.ToJsonString();
        if (payload.Length > 8000) return Results.BadRequest(new { error = "edit too large" });
        // EDITIONS-1: a NEW or changed Pro setting on Community (the agent checks the whole list again before it saves)
        // the edition is read only when the edit adds or changes a Pro setting (review 1.2.17 M1)
        var edPro = ids.SelectMany(jid => Edition.EditFeatures(op, edit, isAdd || op == "cloud-add" ? null : jobs[jid])).Distinct().ToList();
        if (edPro.Count > 0 && Edition.Gates(await EditionNow())) return Upgrade(Edition.UpgradeMessage(edPro));
        // an edit is applied by the agent of each job's server (it pins script hashes there): one command per server; a
        // move goes to the TARGET server (set above), a cloud job's list edit to the first active server
        if (ids.Any(i => (jobs[i]!["host"]?.GetValue<string>() ?? fallbackHost) == "")) return Results.BadRequest(new { error = "no active server to apply the change - add or resume a server first" });
        foreach (var grp in ids.GroupBy(i => (jobs[i]!["host"]?.GetValue<string>() ?? fallbackHost).ToLowerInvariant())) {
            var rk = NewKey();
            await store.Put("commands", Row(grp.Key, rk, ("Action", "edit"), ("JobId", string.Join(",", grp)), ("Payload", payload), ("RequestedBy", who), ("Reason", reason), ("Status", "Queued"), ("QueuedUtc", DateTime.UtcNow), ("RequestId", requestId)), insertOnly: true);
            created.Add($"{grp.Key}|{rk}");
        }
    } else return Results.BadRequest(new { error = "action" });
    await AuditQueued(created, $"job|{string.Join(",", ids)}", $"{(action == "edit" ? opName : action)} queued for {string.Join(", ", ids)}{(refusedRuns.Count > 0 ? $" ({refusedRuns.Count} refused: {string.Join(" · ", refusedRuns)})" : "")}");
    return Results.Json(new { queued = created, refused = refusedRuns });
});

// History's "never became a run" rows (NO-SILENT-ACTION-1 point 2; product review of 858ff23, L4): the run, stop and
// test-run commands of the chosen period that were refused, failed or are still waiting - also older than the 2 hours
// /api/state returns - so a refused Run now stays visible in History for everyone
app.MapGet("/api/commands/notrun", async (HttpContext ctx, int? days, string? job) => {
    if (await Gate(ctx, "Reader") is null) return Results.Empty;
    if (!string.IsNullOrEmpty(job) && !idRx.IsMatch(job)) return Results.BadRequest();
    var since = DateTime.UtcNow.AddDays(-Math.Clamp(days ?? 7, 1, 90));
    var rows = await Query("commands", $"QueuedUtc ge datetime'{since:yyyy-MM-ddTHH:mm:ssZ}' and Status ne 'Done'", 2000);
    return Results.Json(rows.Where(c => Store.Str(c, "Action") is "run" or "rerun" or "dryrun" or "stop" or "test-run" && (string.IsNullOrEmpty(job) || Store.Str(c, "JobId") == job)), jsonOpts);
});
app.MapGet("/api/commands", async (HttpContext ctx, string keys) => {
    if (await Gate(ctx, "Reader") is null) return Results.Empty;
    var outp = new List<Dictionary<string, object?>>();
    foreach (var k in keys.Split(',').Take(200)) {
        var p = k.Split('|'); if (p.Length != 2 || !Regex.IsMatch(p[0], "^[a-z0-9-]+$") || !Regex.IsMatch(p[1], "^[0-9]{17}-[0-9a-f]{6}$")) continue;
        var e = await store.Get("commands", p[0], p[1]);
        if (e is not null) outp.Add(e);
    }
    return Results.Json(outp, jsonOpts);
});

// ---- servers (hosts): add / pause / resume / remove -----------------------------------------------------------------
// The web never grants access: 'Add' only creates a pending row + a one-time code (stored as a SHA-256 hash). The
// installer on the new server (an admin signed in as SuperAdmin) enrolls the server's OWN managed identity with that
// code; caj-sit-updater (no internet) then grants that identity exactly the 'host' data rights. Remove is the reverse.
string Sha(string s) => Convert.ToHexString(System.Security.Cryptography.SHA256.HashData(System.Text.Encoding.UTF8.GetBytes(s)));
// the portal's ONE audit writer (framework AUDIT-1): an action from the closed list (web/src/AuditLog.cs), the verified
// person as the actor, source web. A failed write never fails the action it records (the
// change is made): it is logged as an error and counted on Health (auditWriteFailures), never swallowed.
async Task Audit(string action, string who, string target, string details, string? reason = null, string outcome = "ok", object? before = null, object? after = null,
    string? correlationId = null, string source = "web", string? error = null) {
    try { await store.Put("audit", AuditLog.Row(action, who, source, target, details, DateTime.UtcNow, reason, outcome, error, before, after, correlationId), insertOnly: true); }
    catch (Exception ex) { auditCounter.Fail(); app.Logger.LogError("AUDIT ROW NOT WRITTEN ({Action} {Target}): {Message}", action, target, ex.Message); }
}

// WEBAPP-ONDEMAND-1 (framework, owner 2026-11-29): the portal on demand (the default) or 24x7. The portal shows the setting
// applied (SIT_WEBAPP_ALWAYSON) and records a SuperAdmin's new choice in sit.settings + the audit; it has no right to change
// its own Container App: the updater applies the choice on its next run, within ~15 min (WEBAPP-ALWAYSON-APPLY-1).
// when a saved choice takes effect (1.2.21 review K1): the updater applies it on its next run once it has its right on the
// web app; an install from before 1.2.21 gets that right only when the installer runs again
const string WebAppAppliesAt = "within about 15 minutes, once the update job has its right on the web app (an installation from before 1.2.21: run the installer again)";
// The updater's last result (1.2.21 review K1): releases/webapp-state.json, non-secret, written by caj-sit-updater on every
// run - the card shows "not granted yet" (an install from before 1.2.21 whose update job has no right on the web app until
// the installer runs again) or a failed apply in plain words. Null = not recorded yet. Shown only.
async Task<object?> WebAppApplyState() {
    try {
        var bc = blobs.GetBlobContainerClient("releases").GetBlobClient("webapp-state.json");
        if (!(await bc.ExistsAsync()).Value) return null;
        var j = JsonNode.Parse((await bc.DownloadContentAsync()).Value.Content.ToString());
        var st = j?["state"]?.GetValue<string>() ?? "";
        if (st is not ("none" or "keep" or "applied" or "failed" or "not-granted")) return null;
        return new { state = st, message = j?["message"]?.GetValue<string>() ?? "", atUtc = j?["atUtc"]?.GetValue<string>() ?? "" };
    } catch { return null; }
}
app.MapGet("/api/settings/webapp", async (HttpContext ctx) => {
    var u = await Gate(ctx, "Reader"); if (u is null) return Results.Empty;
    var chosen = await WebAppChoice(u.Value.role == "SuperAdmin");   // only a SuperAdmin's read writes the first value
    return Results.Json(new { alwaysOn = Environment.GetEnvironmentVariable("SIT_WEBAPP_ALWAYSON") == "true", chosen = chosen is { } ch ? ch.value == "true" : (bool?)null, appliesAt = WebAppAppliesAt, applyState = await WebAppApplyState() }, jsonOpts);
});
app.MapPost("/api/settings/webapp", async (HttpContext ctx) => {
    var u = await Gate(ctx, "SuperAdmin"); if (u is null) return Results.Empty;
    var b = await JsonNode.ParseAsync(ctx.Request.Body);
    if (b?["alwaysOn"] is not JsonValue waJson || !waJson.TryGetValue<bool>(out var wantOn)) return Results.BadRequest(new { error = "alwaysOn: true (24x7) or false (on demand)" });
    if (!store.IsSql) return Results.BadRequest(new { error = "this setting needs the SQL store" });
    // its own row only the portal may write (sit.settings), audited
    var waBefore = (await store.Setting("WebAppAlwaysOn"))?.value;
    await store.SetSetting("WebAppAlwaysOn", wantOn ? "true" : "false", u.Value.upn);
    // AUDIT-1.1 (1.2.21 review K3): the save's correlation id comes from the STORED row (its SetUtc read back), the same id
    // the updater puts on the webapp.apply row it writes for this choice (Get-SitSettingCorrelation)
    var waStored = await store.Setting("WebAppAlwaysOn");
    await Audit("setting.update", u.Value.upn, "setting|WebAppAlwaysOn", $"WebAppAlwaysOn {(wantOn ? "true (24x7)" : "false (on demand)")} - applied by the updater within about 15 minutes", before: waBefore is null ? null : new { WebAppAlwaysOn = waBefore }, after: new { WebAppAlwaysOn = wantOn ? "true" : "false" },
        correlationId: waStored is { } wst ? AuditLog.SettingCorrelation("WebAppAlwaysOn", wst.setUtc) : null);
    return Results.Json(new { saved = wantOn, appliesAt = WebAppAppliesAt }, jsonOpts);
});
// CUSTOMER-TRUST-LAYER-1 v4 point 7 (owner 2026-12-09: "no gui option, but info and alerts should be shown in gui"; lane
// l40a): the customer trust layer READ ONLY - on / off, each CA certificate's subject, SHA-256 thumbprint and expiry, and
// its alerts (web/src/TrustLayer.cs). No write endpoint and no switch: only Invardia support sets it
// (support/Set-ScheduleITCustomerTrustCa.ps1). From the updater's releases/trust-state.json (never the PEM).
app.MapGet("/api/settings/trustlayer", async (HttpContext ctx) => {
    var u = await Gate(ctx, "Reader"); if (u is null) return Results.Empty;
    JsonNode? rec = null;
    try {
        var bc = blobs.GetBlobContainerClient("releases").GetBlobClient(TrustLayer.StateBlob);
        if ((await bc.ExistsAsync()).Value) rec = JsonNode.Parse((await bc.DownloadContentAsync()).Value.Content.ToString());
    } catch { rec = null; }   // not readable = "not known" on the card, never "off"
    return Results.Json(TrustLayer.View(rec, DateTime.UtcNow), jsonOpts);
});
// BRAND-2.6 (1.2.21, lane l5): the install's Number format default (sit.settings NumberFormatDefault) - what everyone who has
// not chosen their own format sees. Every role reads it (the page formats with it); a SuperAdmin sets it (Settings > Web
// app), audited, the answer read back from the store. Its own endpoint, as every portal setting has (one value, one check).
app.MapGet("/api/settings/numberformat", async (HttpContext ctx) => {
    if (await Gate(ctx, "Reader") is null) return Results.Empty;
    var v = store.IsSql ? (await store.Setting(NumberFormat.Setting))?.value : null;
    return Results.Json(new { value = NumberFormat.Stored(v), choices = NumberFormat.Choices }, jsonOpts);
});
app.MapPost("/api/settings/numberformat", async (HttpContext ctx) => {
    var u = await Gate(ctx, "SuperAdmin"); if (u is null) return Results.Empty;
    if (!store.IsSql) return Results.BadRequest(new { error = "this installation cannot keep this setting yet: it needs ScheduleIT's database, which it does not use", code = "no-sql" });
    var b = await JsonNode.ParseAsync(ctx.Request.Body);
    if (NumberFormat.Choice(b?["value"] is JsonValue nv && nv.TryGetValue<string>(out var ns) ? ns : null) is not { } want)
        return Results.BadRequest(new { error = $"the number format: one of {string.Join(", ", NumberFormat.Choices)}", code = "value" });
    // a database the update has not reached yet refuses the new name (CK_settings_Name): said so, never a silent 500
    var nfBefore = (await store.Setting(NumberFormat.Setting))?.value;
    try { await store.SetSetting(NumberFormat.Setting, want, u.Value.upn); }
    catch (Microsoft.Data.SqlClient.SqlException e) when (e.Number == 547) { return Results.Json(new { error = "the database does not know this setting yet: the update adds it within about 15 minutes - try again then", code = "schema" }, statusCode: 409); }
    await Audit("setting.update", u.Value.upn, $"setting|{NumberFormat.Setting}", $"{NumberFormat.Setting} {want}", before: nfBefore is null ? null : new Dictionary<string, string> { [NumberFormat.Setting] = nfBefore }, after: new Dictionary<string, string> { [NumberFormat.Setting] = want });
    return Results.Json(new { value = NumberFormat.Stored((await store.Setting(NumberFormat.Setting))?.value) }, jsonOpts);   // read back
});
// ALERT-MAIL-1 point 3 (1.2.22): the alert level (sit.settings AlertLevel) - Critical only / Standard (the default) /
// Everything, per install and optionally per job group. Every role reads it (the card shows it); a SuperAdmin sets it
// (Settings > Mail & notifications > Alert level), checked (web/src/AlertLevel.cs), audited, the answer read back from the
// store. The watcher reads it with its SELECT on its next cycle (every 5 minutes). Its own endpoint, as every portal setting has.
app.MapGet("/api/settings/alertlevel", async (HttpContext ctx) => {
    if (await Gate(ctx, "Reader") is null) return Results.Empty;
    var (lv, grp) = AlertLevel.Parse(store.IsSql ? (await store.Setting(AlertLevel.Setting))?.value : null);
    return Results.Json(new { level = lv, groups = grp, levels = AlertLevel.Levels }, jsonOpts);
});
app.MapPost("/api/settings/alertlevel", async (HttpContext ctx) => {
    var u = await Gate(ctx, "SuperAdmin"); if (u is null) return Results.Empty;
    if (!store.IsSql) return Results.BadRequest(new { error = "this installation cannot keep this setting yet: it needs ScheduleIT's database, which it does not use", code = "no-sql" });
    var b = await JsonNode.ParseAsync(ctx.Request.Body);
    var want = b?["level"] is JsonValue lvJson && lvJson.TryGetValue<string>(out var lvs) ? lvs : null;
    var groups = new Dictionary<string, string?>();
    if (b?["groups"] is JsonObject go) foreach (var (g, v) in go) groups[g] = v is JsonValue gv && gv.TryGetValue<string>(out var gs) ? gs : null;
    else if (b?["groups"] is not null) return Results.BadRequest(new { error = "groups: an object of job group -> level", code = "value" });
    var (value, err) = AlertLevel.Format(want, groups);
    if (value is null) return Results.BadRequest(new { error = err, code = "value" });
    // a database the update has not reached yet refuses the new name (CK_settings_Name): said so, never a silent 500
    var alBefore = (await store.Setting(AlertLevel.Setting))?.value;
    try { await store.SetSetting(AlertLevel.Setting, value, u.Value.upn); }
    catch (Microsoft.Data.SqlClient.SqlException e) when (e.Number == 547) { return Results.Json(new { error = "the database does not know this setting yet: the update adds it within about 15 minutes - try again then", code = "schema" }, statusCode: 409); }
    await Audit("setting.update", u.Value.upn, $"setting|{AlertLevel.Setting}", $"{AlertLevel.Setting} {value} - the watcher applies it on its next run (within 5 minutes)", before: alBefore is null ? null : new Dictionary<string, string> { [AlertLevel.Setting] = alBefore }, after: new Dictionary<string, string> { [AlertLevel.Setting] = value });
    var (stLevel, stGroups) = AlertLevel.Parse((await store.Setting(AlertLevel.Setting))?.value);   // read back
    return Results.Json(new { level = stLevel, groups = stGroups, levels = AlertLevel.Levels }, jsonOpts);
});

app.MapGet("/api/hosts", async (HttpContext ctx) => {
    if (await Gate(ctx, "Reader") is null) return Results.Empty;
    var rows = await Query("hosts", "PartitionKey eq 'host'");
    foreach (var r in rows) { r.Remove("CodeHash"); }
    return Results.Json(rows, jsonOpts);
});

app.MapPost("/api/hosts", async (HttpContext ctx) => {
    var u = await Gate(ctx, "SuperAdmin"); if (u is null) return Results.Empty;
    var b = await JsonNode.ParseAsync(ctx.Request.Body);
    var name = (b?["name"]?.GetValue<string>() ?? "").Trim().ToLowerInvariant();
    if (!hostRx.IsMatch(name)) return Results.BadRequest(new { error = "server name: the computer name (letters, digits, -)" });
    var cur = await store.Get("hosts", "host", name);
    if (Store.Str(cur, "State") is "Active" or "Paused" or "Enrolling") return Results.BadRequest(new { error = $"{name} is already {Store.Str(cur, "State")}" });
    // EDITIONS-1: one more server than the Pro licence includes is refused here (and again at enrolment); Azure jobs are not counted
    if (Edition.EnrolRefusal(await EditionNow(), await ServerCount(name)) is { } srw) return Upgrade(srw);
    // the folders jobs on the server may run scripts from (ADMIN-UX-1 phase 2): local absolute paths, passed to the installer
    // as ONE comma-separated -AllowedRoots value (shown in a command, so no quote, $, %, ; or other shell character)
    var roots = (b?["allowedRoots"]?.GetValue<string>() ?? "").Split(new[] { ',', ';', '\n', '\r' }, StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries).Select(r => r.TrimEnd('\\')).Distinct(StringComparer.OrdinalIgnoreCase).ToList();
    if (roots.Count > 10 || roots.Any(r => !Regex.IsMatch(r, @"^[A-Za-z]:\\[A-Za-z0-9 _().\\-]{1,200}$") || r.Contains("..")))
        return Results.BadRequest(new { error = "script folders: up to 10 local folders such as C:\\ScheduleIT\\Jobs (letters, digits, space, _ - . ( ) only)" });
    var code = Convert.ToBase64String(System.Security.Cryptography.RandomNumberGenerator.GetBytes(24)).Replace('+', 'A').Replace('/', 'B').TrimEnd('=');
    await store.Put("hosts", Row("host", name, ("State", "Pending"), ("CodeHash", Sha(code)), ("CodeExpiresUtc", DateTime.UtcNow.AddMinutes(60)),
        ("AddedBy", u.Value.upn), ("AddedUtc", DateTime.UtcNow), ("ChangedBy", u.Value.upn), ("ChangedUtc", DateTime.UtcNow), ("AllowedRoots", string.Join("; ", roots))));
    await Audit("host.add", u.Value.upn, $"host|{name}", $"{name}: enrollment code issued (60 min){(roots.Count > 0 ? ", script folders " + string.Join("; ", roots) : "")}", before: cur is null ? null : new { State = Store.Str(cur, "State") }, after: new { State = "Pending", AllowedRoots = roots });
    var portal = $"https://{ctx.Request.Host}";
    var rootsArg = roots.Count > 0 ? $" -AllowedRoots \"{string.Join(",", roots)}\"" : "";
    return Results.Json(new { name, code, expiresUtc = DateTime.UtcNow.AddMinutes(60).ToString("o"),
        installer = "/install/Install-SitAgent.ps1", allowedRoots = roots,
        command = $"pwsh -NoProfile -ExecutionPolicy Bypass -File .\\Install-SitAgent.ps1 -Portal {portal} -Name {name} -Code {code}{rootsArg}" });
});

app.MapPost("/api/hosts/{name}/{action}", async (HttpContext ctx, string name, string action) => {
    var min = action is "pause" or "resume" ? "Operator" : "SuperAdmin";
    var u = await Gate(ctx, min); if (u is null) return Results.Empty;
    name = name.ToLowerInvariant(); if (!hostRx.IsMatch(name)) return Results.BadRequest();
    var e = await store.Get("hosts", "host", name);
    if (e is null) return Results.NotFound(new { error = "unknown server" });
    var st = Store.Str(e, "State");
    // an on-demand TEST server (SuperAdmin, audited): a flag on its hosts row, never the agent's own channel (a
    // channel-based exemption would let a dead production canary hide). Offline, it is not counted as silent.
    if (action is "ondemand" or "always-on") {
        var on = action == "ondemand";
        var was = Store.Str(e, "OnDemand") is "True" or "true";
        if (was == on) return Results.Json(new { name, onDemand = on });
        e["OnDemand"] = on; e["ChangedBy"] = u.Value.upn; e["ChangedUtc"] = DateTime.UtcNow;
        await store.Put("hosts", e);
        await Audit(on ? "host.ondemand" : "host.alwayson", u.Value.upn, $"host|{name}", $"{name}: {(on ? "an on-demand test server - offline until needed, not counted as silent" : "always on - silent when it stops reporting")}", before: new { OnDemand = was }, after: new { OnDemand = on });
        return Results.Json(new { name, onDemand = on });
    }
    string next;
    switch (action) {
        case "pause": if (st != "Active") return Results.BadRequest(new { error = $"{name} is {st}" }); next = "Paused"; break;
        case "resume": if (st != "Paused") return Results.BadRequest(new { error = $"{name} is {st}" }); next = "Active"; break;
        case "remove": case "force-remove": {
            var list = await JobList();
            var jobsHere = list["jobs"]!.AsArray().Where(j => (j?["host"]?.GetValue<string>() ?? "").ToLowerInvariant() == name).Select(j => j!["id"]!.GetValue<string>()).ToList();
            if (jobsHere.Count > 0) return Results.BadRequest(new { error = $"{jobsHere.Count} job(s) still run on {name} - move or delete them first: {string.Join(", ", jobsHere.Take(8))}" });
            // remove: the agent cleans the server first (-> Uninstalled), then the updater revokes; force-remove: revoke now (server gone)
            next = action == "remove" && st is "Active" or "Paused" ? "Removing" : "Revoke"; break; }
        default: return Results.BadRequest();
    }
    e["State"] = next; e["ChangedBy"] = u.Value.upn; e["ChangedUtc"] = DateTime.UtcNow;
    await store.Put("hosts", e);
    await Audit(action switch { "pause" => "host.pause", "resume" => "host.resume", "remove" => "host.remove", _ => "host.forceremove" }, u.Value.upn, $"host|{name}", $"{name}: {st} -> {next}", before: new { State = st }, after: new { State = next });
    return Results.Json(new { name, state = next });
});

// enrollment: called by the installer ON the new server (an admin signed in as SuperAdmin) with the one-time code and
// the server's OWN managed identity (proved by a token for that identity, verified here: oid + tid).
app.MapPost("/api/hosts/enroll", async (HttpContext ctx) => {
    var u = await Gate(ctx, "SuperAdmin"); if (u is null) return Results.Empty;
    var b = await JsonNode.ParseAsync(ctx.Request.Body);
    var name = (b?["name"]?.GetValue<string>() ?? "").ToLowerInvariant();
    var code = b?["code"]?.GetValue<string>() ?? "";
    var miToken = b?["identityToken"]?.GetValue<string>() ?? "";
    var kind = b?["kind"]?.GetValue<string>() ?? "";
    if (!hostRx.IsMatch(name) || kind is not ("vm" or "arc")) return Results.BadRequest(new { error = "name/kind" });
    var e = await store.Get("hosts", "host", name);
    if (e is null || Store.Str(e, "State") != "Pending") return Results.BadRequest(new { error = "no pending enrollment for this server - use Agents > Add server first" });
    // EDITIONS-1: server N+1 is refused at enrolment with the limit and how to add a pack; enrolled servers never stop
    if (Edition.EnrolRefusal(await EditionNow(), await ServerCount(name)) is { } enw) return Upgrade(enw);
    if (Store.Date(e, "CodeExpiresUtc") is not { } exp || exp < DateTimeOffset.UtcNow) return Results.BadRequest(new { error = "the enrollment code has expired - create a new one" });
    if (!System.Security.Cryptography.CryptographicOperations.FixedTimeEquals(System.Text.Encoding.UTF8.GetBytes(Sha(code)), System.Text.Encoding.UTF8.GetBytes(Store.Str(e, "CodeHash") ?? "")))
        return Results.BadRequest(new { error = "wrong enrollment code" });
    // the identity proof: a token the server's managed identity obtained for Azure Resource Manager (Invardia's ruling
    // 2026-12-05, option a: the ARM audience stays), judged by Microsoft's library (web/src/TokenCheck.cs), then app-only,
    // this tenant, never a user. The answer names no exception: the reason is logged and audited here.
    // (Next, after 1.2.24, as PIM and EPS: the admin picks the VM / Arc machine and its identity is read from Azure.)
    var (mi, tokWhy) = await CheckTokenWhy(miToken, TokenCheck.ArmAudiences, $"enroll {name}", ctx.RequestAborted);
    var miWhy = mi is null ? (tokWhy ?? "refused by Microsoft.IdentityModel") : TokenCheck.EnrollRefusal(mi, tenantId);
    if (mi is null || miWhy is not null) {
        app.Logger.LogWarning("enroll {Name}: the managed-identity proof is not valid - {Reason}", name, miWhy);
        // the audit row records the REASON (DESIGN "Security"; 1.2.24 review LOW, 1.2.26) - the caller gets the fixed text only
        await Audit("host.enroll", u.Value.upn, $"host|{name}", $"{name}: the server's managed-identity proof was refused", reason: TokenCheck.AuditReason(miWhy), outcome: "refused", error: "identity proof not valid");
        return Results.BadRequest(new { error = TokenCheck.EnrollRefusedText, code = "identity-proof" });
    }
    var oid = TokenCheck.Claim(mi, "oid")!.ToLowerInvariant();
    var miAppId = TokenCheck.AppIdOf(mi);   // its database user is created from the app id (sit.usp_SetHostUser)
    var pendingRow = new Dictionary<string, object?>(e);   // EDITIONS-1: to put back if the count after the write is over the limit
    e["State"] = "Enrolling"; e["PrincipalId"] = oid; e["AppId"] = miAppId; e["Kind"] = kind; e["CodeHash"] = ""; e["EnrolledBy"] = u.Value.upn; e["EnrolledUtc"] = DateTime.UtcNow;
    e["ChangedBy"] = u.Value.upn; e["ChangedUtc"] = DateTime.UtcNow;
    await store.Put("hosts", e);
    // EDITIONS-1 (review 1.2.17, low: race-safe): count the OTHER servers again after the write. Two enrolments at the
    // same moment both see the other and both step back (each tries again); never one server over the licence's limit.
    // Only this row is put back (Pending, its code still valid); no other server is touched.
    if (Edition.EnrolRefusal(await EditionNow(), await ServerCount(name)) is { } enr) { await store.Put("hosts", pendingRow); return Upgrade(enr); }
    await Audit("host.enroll", u.Value.upn, $"host|{name}", $"{name}: {kind} managed identity {oid} - access is granted by caj-sit-updater", before: new { State = "Pending" }, after: new { State = "Enrolling", Kind = kind, PrincipalId = oid });
    return Results.Json(new { name, state = "Enrolling", storageAccount = account, principalId = oid, sql = Environment.GetEnvironmentVariable("SIT_SQL") ?? "" });
});

// the agent package for the installer (the same SHA-256-checked release every agent updates from; nothing is signed)
// ?channel=canary: the canary's release (latest-canary.json) when there is one, so a new canary installs a channel-aware
// agent at once (review 2026-11-29: the stable package of an older release would never read the canary pointer)
app.MapGet("/api/agent/package", async (HttpContext ctx, string? channel) => {
    if (await Gate(ctx, "SuperAdmin") is null) return Results.Empty;
    var rel = blobs.GetBlobContainerClient("releases");
    var ptr = "latest.json";
    if (channel == "canary" && (await rel.GetBlobClient("latest-canary.json").ExistsAsync()).Value) ptr = "latest-canary.json";
    var latest = JsonNode.Parse((await rel.GetBlobClient(ptr).DownloadContentAsync()).Value.Content.ToString())!;
    // an Invardia-signed release (SIT-PRO-CHANNEL, review 2026-11-29): the SIGNED ARCHIVE goes out with its signed manifest
    // in the headers, and the installer (1.1.4+) checks the signature with its own pinned key and takes the agent from
    // inside - never the pointer's unsigned file + sha256. An older installer finds no X-Sit-Sha256 and stops (fails closed).
    if (latest["signed"] is JsonObject sg && latest["archive"]?.GetValue<string>() is string arch && System.Text.RegularExpressions.Regex.IsMatch(arch, @"^scheduleit-\d+(\.\d+){2,3}\.zip$")) {
        ctx.Response.Headers["X-Sit-Version"] = latest["version"]!.GetValue<string>();
        ctx.Response.Headers["X-Sit-Format"] = "signed";
        ctx.Response.Headers["X-Sit-Manifest"] = sg["manifestB64"]!.GetValue<string>();
        ctx.Response.Headers["X-Sit-Signature"] = sg["signature"]!.GetValue<string>();
        ctx.Response.Headers["X-Sit-Key-Id"] = sg["keyId"]!.GetValue<string>();
        var sa = await rel.GetBlobClient(arch).OpenReadAsync();
        return Results.Stream(sa, "application/zip", arch);
    }
    var file = latest["file"]!.GetValue<string>();
    ctx.Response.Headers["X-Sit-Version"] = latest["version"]!.GetValue<string>();
    ctx.Response.Headers["X-Sit-Sha256"] = latest["sha256"]!.GetValue<string>();
    var s = await rel.GetBlobClient(file).OpenReadAsync();
    return Results.Stream(s, "application/zip", file);
});

// ---- script packages (part 2d) -------------------------------------------------------------------------------------
// Readers see packages; a SuperAdmin saves a version (editor, one script, or a zip) and decides on one. The database
// refuses what breaks a rule (immutable versions, append-only approvals, never the saver, MFA, the saved hash); the
// portal shows that refusal as is. After a save the background worker is woken to validate it.
IResult RuleOrThrow(Microsoft.Data.SqlClient.SqlException e) => Store.IsRule(e) ? Results.BadRequest(new { error = e.Message }) : throw e;
// Opening the Packages page wakes the worker (at most every 30 s), so versions pushed to the package repo on GitHub are
// collected from the inbox when someone looks (Invardia 2026-11-28: no wake right for GitHub). The existing bare wake-up.
long lastPackagesWake = 0;
app.MapGet("/api/packages", async (HttpContext ctx, int? nowake) => {
    if (await Gate(ctx, "Reader") is null) return Results.Empty;
    if (!store.IsSql) return Results.Json(new { error = "script packages need the SQL store" }, statusCode: 501);
    // ?nowake=1: a plain read (the header's Pending count polls it) - only OPENING Packages wakes the commands job
    // (review 2026-12-01, medium: a header poll every 2 min must never start caj-sit-commands ~720 times a day)
    var now = Environment.TickCount64; var last = Interlocked.Read(ref lastPackagesWake);
    if (nowake != 1 && now - last > 30_000 && Interlocked.CompareExchange(ref lastPackagesWake, now, last) == last) await WakeCommands();
    return Results.Json(new { versions = await store.PackageVersions(), singleAdmin = await store.SingleAdminMode(), values = await store.PackageValues(), needs = await store.PackageNeeds() }, jsonOpts);
});
// part 4: a value for a package variable, a shared Customer.* value, or a shared list (Enum.*). SuperAdmin: values decide
// what a job runs against. A secretRef is a Key Vault REFERENCE { vault, name } (the database refuses anything else).
// After a change the worker re-checks every approved version ("needs input" -> Ready).
string[] valueTypes = ["string", "int", "bool", "list", "choice", "enum", "connection", "secretRef", "enumList"];
app.MapPost("/api/packages/values", async (HttpContext ctx) => {
    var u = await Gate(ctx, "SuperAdmin"); if (u is null) return Results.Empty;
    if (!Edition.Has(await EditionNow(), "packages")) return Upgrade(Edition.UpgradeMessage(["packages"]));   // EDITIONS-1
    var b = await JsonNode.ParseAsync(ctx.Request.Body);
    var scope = b?["scope"]?.GetValue<string>() ?? ""; var name = b?["name"]?.GetValue<string>() ?? ""; var type = b?["type"]?.GetValue<string>() ?? "";
    if (!(scope is "#customer" or "#enum" || Packages.IdRx.IsMatch(scope))) return Results.BadRequest(new { error = "scope" });
    if (!Regex.IsMatch(name, "^[A-Z][A-Za-z0-9]*(\\.[A-Z][A-Za-z0-9]*)*$")) return Results.BadRequest(new { error = "name: PascalCase Area.Name" });
    if (!valueTypes.Contains(type)) return Results.BadRequest(new { error = "type" });
    var v = b?["value"];
    var json = v is null ? null : v.ToJsonString();
    if (json is { Length: > 8000 }) return Results.BadRequest(new { error = "the value is too large" });
    try { await store.SetPackageValue(scope, name, type, json, u.Value.upn); } catch (Microsoft.Data.SqlClient.SqlException e) { return RuleOrThrow(e); }
    // the value itself is never in the trail (it may be a customer detail); a secretRef is only a reference, shown as such
    await Audit(json is null ? "package.value.clear" : "package.value.set", u.Value.upn, $"package-value|{scope}/{name}", $"{scope}/{name} ({type}) {(json is null ? "cleared" : type == "secretRef" ? "-> reference " + json : "set")}", after: new { scope, name, type });
    await WakeCommands();
    return Results.Json(new { scope, name, type });
});
app.MapGet("/api/packages/{id}/{version}", async (HttpContext ctx, string id, string version) => {
    if (await Gate(ctx, "Reader") is null) return Results.Empty;
    if (!Packages.IdRx.IsMatch(id) || !Packages.VersionRx.IsMatch(version)) return Results.BadRequest();
    var v = await store.PackageVersion(id, version);
    if (v is null) return Results.NotFound();
    return Results.Json(new { version = v.Value.row, files = Packages.Files(v.Value.content), decisions = await store.PackageDecisions(id, version) }, jsonOpts);
});
app.MapPost("/api/packages", async (HttpContext ctx) => {
    // a SuperAdmin or a Developer (phase 4) saves a version; only a SuperAdmin approves it (and never the saver)
    var u = await Gate(ctx, Roles.PackageAuthor); if (u is null) return Results.Empty;
    if (!Edition.Has(await EditionNow(), "packages")) return Upgrade(Edition.UpgradeMessage(["packages"]));   // EDITIONS-1
    if (!store.IsSql) return Results.Json(new { error = "script packages need the SQL store" }, statusCode: 501);
    if (ctx.Request.ContentLength is > 16 * 1024 * 1024) return Results.BadRequest(new { error = "the package is larger than 10 MB" });
    Packages.Built built;
    try {
        var b = await JsonNode.ParseAsync(ctx.Request.Body);
        if (b?["zipBase64"]?.GetValue<string>() is { } z) built = Packages.FromZip(Convert.FromBase64String(z));
        else {
            var m = b?["manifest"] as JsonObject ?? throw new InvalidDataException("the manifest is missing");
            var files = (b?["files"] as JsonArray ?? []).Select(f => (f?["path"]?.GetValue<string>() ?? "", f?["text"]?.GetValue<string>() ?? "")).ToList();
            built = Packages.Build(m, files);
        }
    } catch (Exception e) when (e is InvalidDataException or FormatException or JsonException or InvalidOperationException) { return Results.BadRequest(new { error = e.Message }); }
    try { await store.SavePackageVersion(built, u.Value.upn); }
    catch (Microsoft.Data.SqlClient.SqlException e) when (e.Number is 2627 or 2601) { return Results.BadRequest(new { error = $"{built.Id} {built.Version} is already saved - a saved version never changes: save a new version" }); }
    catch (Microsoft.Data.SqlClient.SqlException e) { return RuleOrThrow(e); }
    await Audit("package.save", u.Value.upn, $"package|{built.Id}@{built.Version}", $"{built.Id} {built.Version} ({built.Kind}) hash {built.PackageHash[..12]}", after: new { id = built.Id, version = built.Version, kind = built.Kind, packageHash = built.PackageHash, state = "Pending" });
    await WakeCommands();   // caj-sit-commands validates it within seconds
    return Results.Json(new { id = built.Id, version = built.Version, packageHash = built.PackageHash, state = "Pending" });
});
app.MapPost("/api/packages/{id}/{version}/decision", async (HttpContext ctx, string id, string version) => {
    var u = await Gate(ctx, "SuperAdmin"); if (u is null) return Results.Empty;
    if (!Packages.IdRx.IsMatch(id) || !Packages.VersionRx.IsMatch(version)) return Results.BadRequest();
    var b = await JsonNode.ParseAsync(ctx.Request.Body);
    var decision = b?["decision"]?.GetValue<string>() ?? "";
    var hash = b?["packageHash"]?.GetValue<string>() ?? "";
    var reason = (b?["reason"]?.GetValue<string>() ?? "").Trim(); if (reason.Length > 400) reason = reason[..400];
    var single = b?["singleAdmin"]?.GetValue<bool>() == true;
    if (decision is not ("Approved" or "Rejected" or "Revoked") || !Regex.IsMatch(hash, "^[0-9a-f]{64}$")) return Results.BadRequest(new { error = "decision / packageHash" });
    // EDITIONS-1: approving a version is Pro; rejecting or revoking one is a security action and is never gated
    if (decision == "Approved" && !Edition.Has(await EditionNow(), "packages")) return Upgrade(Edition.UpgradeMessage(["packages"]));
    if (decision == "Approved" && !u.Value.mfa) return Results.Json(new { error = "approving needs a sign-in with MFA - sign out and in again with your second factor" }, statusCode: 403);
    // single-admin approval only for a package without rights (review 1.2.16; the database refuses it too)
    if (decision == "Approved" && single && await store.PackageVersion(id, version) is { } sv && Packages.SingleAdminRefusal(Store.Str(sv.row, "Manifest")) is { } noSingle)
        return Results.BadRequest(new { error = noSingle });
    // the warnings the approver ticked (the guided approval): only { Rule, File, Line } per item; the database checks that
    // every warning of the version is in it
    string? ack = null;
    if (decision == "Approved" && b?["acknowledged"] is JsonArray aa) {
        if (aa.Count > 5000) return Results.BadRequest(new { error = "too many acknowledged warnings" });
        if (aa.Any(x => x is not JsonObject)) return Results.BadRequest(new { error = "acknowledged: a list of { Rule, File, Line }" });
        static string S(JsonNode? n) => n is JsonValue v && v.TryGetValue<string>(out var s) ? (s.Length > 400 ? s[..400] : s) : "";
        static int I(JsonNode? n) => n is JsonValue v && v.TryGetValue<int>(out var i) ? i : 0;
        var clean = new JsonArray(aa.Select(x => (JsonNode)new JsonObject { ["Rule"] = S(x?["Rule"]), ["File"] = S(x?["File"]), ["Line"] = I(x?["Line"]) }).ToArray());
        ack = clean.ToJsonString();
    }
    long aid;
    try { aid = await store.AddPackageDecision(id, version, hash, decision, u.Value.upn, u.Value.mfa, single, reason == "" ? null : reason, ack); }
    catch (Microsoft.Data.SqlClient.SqlException e) { return RuleOrThrow(e); }
    await Audit(decision switch { "Approved" => "package.approve", "Rejected" => "package.reject", _ => "package.revoke" }, u.Value.upn, $"package|{id}@{version}", $"{id} {version} hash {hash[..12]}{(single ? " (single-admin mode)" : "")}", reason: reason,
        after: new { decision, packageHash = hash, singleAdmin = single, mfa = u.Value.mfa, approvalId = aid }, correlationId: $"approval|{aid}");
    await WakeCommands();   // the worker records what the approved version still needs
    return Results.Json(new { approvalId = aid, decision });
});
app.MapPost("/api/packages/{id}/withdraw", async (HttpContext ctx, string id) => {
    var u = await Gate(ctx, "SuperAdmin"); if (u is null) return Results.Empty;
    if (!Packages.IdRx.IsMatch(id)) return Results.BadRequest();
    int n;
    try { n = await store.WithdrawPackage(id, u.Value.upn); } catch (Microsoft.Data.SqlClient.SqlException e) { return RuleOrThrow(e); }
    if (n == 0) return Results.BadRequest(new { error = $"{id} is unknown or already withdrawn" });
    await Audit("package.withdraw", u.Value.upn, $"package|{id}", $"{id} withdrawn - off every server, never undone", before: new { Withdrawn = false }, after: new { Withdrawn = true });
    return Results.Json(new { id, withdrawn = true });
});

// ---- ADMIN-UX-1 phase 4: from a script to a schedule -----------------------------------------------------------------
// The author-only test run (owner-approved 2026-12-01): the person who saved a checked version that waits for approval
// may start ONE run of it, only on the shared runner without rights (profile none), never scheduled. The portal queues a
// 'test-run' command in partition 'cloud'; the shared runner checks it again (Test-SitTestRunRequest) before it runs
// anything, and a worker that does not know the action refuses it.
app.MapPost("/api/packages/{id}/{version}/test-run", async (HttpContext ctx, string id, string version) => {
    var u = await Gate(ctx, Roles.PackageAuthor); if (u is null) return Results.Empty;
    if (!Edition.Has(await EditionNow(), "packages")) return Upgrade(Edition.UpgradeMessage(["packages"]));   // EDITIONS-1
    if (!store.IsSql) return Results.Json(new { error = "script packages need the SQL store" }, statusCode: 501);
    if (!Packages.IdRx.IsMatch(id) || !Packages.VersionRx.IsMatch(version)) return Results.BadRequest();
    var v = await store.PackageVersion(id, version);
    if (v is null) return Results.NotFound();
    var meta = (await store.PackageVersions(id)).FirstOrDefault(x => Store.Str(x, "Version") == version);
    var withdrawn = Store.Str(meta, "Withdrawn") is "True" or "true" or "1";
    var decisions = (await store.PackageDecisions(id, version)).Count;
    var key = $"{id}@{version}";
    var previous = (await Query("commands", $"PartitionKey eq 'cloud' and Action eq 'test-run' and TestKey eq '{Esc(key)}'", 50)).Count(c => Store.Str(c, "Status") != "Rejected");
    var why = TestRuns.Refusal(u.Value.upn, Store.Str(v.Value.row, "SavedBy"), Store.Str(v.Value.row, "ValidationState"), withdrawn, decisions, Store.Str(v.Value.row, "Manifest"), previous);
    if (why is not null) return Results.BadRequest(new { error = why });
    var payload = new JsonObject { ["test"] = true, ["package"] = id, ["version"] = version, ["profile"] = "none", ["requestedBy"] = u.Value.upn }.ToJsonString();
    var rk = DateTime.UtcNow.ToString("yyyyMMddHHmmssfff") + "-" + Guid.NewGuid().ToString("N")[..6];
    await store.Put("commands", Row("cloud", rk, ("Action", "test-run"), ("JobId", ""), ("TestKey", key), ("Payload", payload), ("RequestedBy", $"{u.Value.upn} (web)"), ("Reason", "author test run"), ("Status", "Queued"), ("QueuedUtc", DateTime.UtcNow)), insertOnly: true);
    await Audit("package.testrun", u.Value.upn, $"package|{id}@{version}", $"{id} {version}: queued on the runner without rights (profile none)", reason: "author test run", after: new { command = $"cloud|{rk}", profile = "none" }, correlationId: $"cloud|{rk}");
    await WakeCommands();
    return Results.Json(new { queued = new[] { $"cloud|{rk}" } });
});
// "Convert a script": the portal analyses an uploaded script (and its function files) into a DRAFT - blocks, proposed
// variables, placement and rewrite suggestions (web/src/Convert.cs, the twin of tools/ConvertTo-SitPackage.ps1). Nothing
// is saved here: "Accept and save as a new version" is the ordinary POST /api/packages (Pending, checked, two people).
app.MapPost("/api/packages/convert", async (HttpContext ctx) => {
    var u = await Gate(ctx, Roles.PackageAuthor); if (u is null) return Results.Empty;
    if (!Edition.Has(await EditionNow(), "packages")) return Upgrade(Edition.UpgradeMessage(["packages"]));   // EDITIONS-1
    if (ctx.Request.ContentLength is > 4 * 1024 * 1024) return Results.BadRequest(new { error = "the scripts are larger than 3 MB" });
    try {
        var b = await JsonNode.ParseAsync(ctx.Request.Body);
        var files = (b?["files"] as JsonArray ?? []).Select(f => (f?["path"]?.GetValue<string>() ?? "", f?["text"]?.GetValue<string>() ?? "")).ToList();
        // or ONE zip of a script and its function files: only its .ps1 / .psm1 entries are read, in memory
        if (b?["zipBase64"]?.GetValue<string>() is { } z) {
            var zb = Convert.FromBase64String(z); if (zb.Length > 3 * 1024 * 1024) throw new InvalidDataException("the zip is larger than 3 MB");
            using var zip = new System.IO.Compression.ZipArchive(new MemoryStream(zb, false), System.IO.Compression.ZipArchiveMode.Read);
            foreach (var e in zip.Entries.Where(x => Regex.IsMatch(x.FullName, @"\.(ps1|psm1)$", RegexOptions.IgnoreCase)).Take(50)) {
                if (e.Length > 1024 * 1024) throw new InvalidDataException($"{e.Name} is larger than 1 MB");
                using var r = new StreamReader(e.Open(), new System.Text.UTF8Encoding(false, false)); files.Add((e.FullName, r.ReadToEnd()));
            }
        }
        // the shared values that exist (Customer.* / Enum.*): a proposed variable reuses such a name
        var known = store.IsSql ? (await store.PackageValues()).Select(r => Store.Str(r, "Name") ?? "").Where(n => n != "").ToList() : new List<string>();
        return Results.Json(ScriptConvert.Analyse(files, b?["id"]?.GetValue<string>(), known), jsonOpts);
    } catch (Exception e) when (e is InvalidDataException or JsonException or InvalidOperationException or FormatException) { return Results.BadRequest(new { error = e.Message }); }
});

// ---- Invardia's ruling 2026-12-04 (1.2.19): the alert mail settings, the support state; people by name (1.2.20) --------
// (2) The alert sender and the standard recipients are portal settings (sit.settings AlertFrom / AlertTo; the Alerts page
// and Get Started write the SAME rows through this endpoint). The watcher reads them every run (SELECT only) and records
// what it used in alerts/uplink/mailcfg, with the install's values (-AlertFrom / -AlertTo). The install's value is only the
// first one: when the portal has no row yet, the install's value is written once (by the portal, the only writer, and only
// on a SuperAdmin's call - security review of 858ff23, L3), never over a portal choice.
// The sender stays the mailbox Exchange's management scope allows (security review of 858ff23, M1): a CHANGED sender is
// refused unless the watcher's recorded scope self-check says "verified" (Mail.Send proven limited to one mailbox) - no
// checkbox waives it. Even then the watcher checks the new sender at once and sends from it only once verified (it keeps
// the last verified sender, or sends nothing, until then; Select-SitAlertSender). The first sender of an install without
// one is taken the same way: never used before the watcher verified it.
// the seed's two writes: the setting row (SetBy = the install's first value; INSERT only, never over a row) and its audit
// row, Who = the portal (seed) - the audit row only after this call's own insert (1.2.20, review E/F low)
Task<bool> SeedSet(string key, string value) => store.InsertSettingIfMissing(key, value, "install (first value)");
// (AUDIT-1, 1.2.21: action setting.seed, actor Seed.Who, the install's value as the After; Seed.Once passes the key)
async Task SeedAudit(string key, string value) =>
    await Audit("setting.seed", Seed.Who, $"setting|{key}", Seed.What(key), after: new Dictionary<string, string> { [key] = value });
// WEBAPP-ALWAYSON-APPLY-1 (Invardia's ruling 2026-12-05): ONE stored setting, sit.settings WebAppAlwaysOn. The installer's
// -WebAppAlwaysOn (SIT_WEBAPP_ALWAYSON_SEED, set by the deploy) is only its FIRST value: written once, insert-only and
// audited, when no row exists, on a SuperAdmin's read; never over a portal choice. The updater applies the row.
async Task<(string value, DateTime setUtc)?> WebAppChoice(bool seed) {
    if (!store.IsSql) return null;
    var ch = await store.Setting("WebAppAlwaysOn");
    var first = Environment.GetEnvironmentVariable("SIT_WEBAPP_ALWAYSON_SEED") ?? "";
    // the one seed path (SeedSet = Store.InsertSettingIfMissing): a row written meanwhile (a SuperAdmin's choice) wins - no
    // seed and no audit row then
    if (seed && ch is null && (first is "true" or "false")) {
        await Seed.Once("WebAppAlwaysOn", first, () => store.Setting("WebAppAlwaysOn"), SeedSet, SeedAudit);
        ch = await store.Setting("WebAppAlwaysOn");   // read back: the seed, or the row that was there first
    }
    return ch;
}
var mailRx = new Regex(@"^[A-Za-z0-9._%+'-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$");   // L1: a plain address only
async Task<(string from, List<string> to, string source, string installFrom, string scope, string scopeFrom, string used, string status)> AlertMail(bool seed) {
    var cfg = await store.Get("alerts", "uplink", "mailcfg");
    string installFrom = Store.Str(cfg, "InstallFrom") ?? "", installTo = Store.Str(cfg, "InstallTo") ?? "";
    var ms = await store.Get("alerts", "uplink", "mailscope");
    var scope = Store.Str(ms, "State") ?? "not-verified";
    // the last VERIFIED sender: its own record (only a verified check writes it - round 2 of 9834d5f, N-M1); before 1.2.19
    // a verified mailscope record, made for the install's sender
    var scopeFrom = Store.Str(await store.Get("alerts", "uplink", "mailverified"), "From") ?? (scope == "verified" ? Store.Str(ms, "From") ?? installFrom : "");
    string used = Store.Str(cfg, "Used") ?? "", status = Store.Str(cfg, "Status") ?? "";
    if (!store.IsSql) return (Store.Str(cfg, "From") ?? "", (Store.Str(cfg, "To") ?? "").Split(',', StringSplitOptions.RemoveEmptyEntries).ToList(), "install", installFrom, scope, scopeFrom, used, status);
    var f = await store.Setting("AlertFrom"); var t = await store.Setting("AlertTo");
    if (seed && f is null && t is null && installFrom != "") {   // the first value, once - each write audited (web/src/Seed.cs)
        if (await Seed.Once("AlertFrom", installFrom, () => store.Setting("AlertFrom"), SeedSet, SeedAudit)) f = (installFrom, DateTime.UtcNow);
        if (await Seed.Once("AlertTo", installTo, () => store.Setting("AlertTo"), SeedSet, SeedAudit)) t = (installTo, DateTime.UtcNow);
    }
    return (f?.value ?? installFrom, (t?.value ?? installTo).Split(new[] { ',', ';' }, StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries).ToList(),
        f is null && t is null ? "install" : "portal", installFrom, scope, scopeFrom, used, status);
}
// The scope check's probe mailbox (Invardia 2026-12-05): ONE store, sit.settings MailScopeProbe - Get Started and the Alert
// mail card write it through POST /api/settings/mailprobe; the deploy's -MailScopeProbe is only the first value (the
// watcher reports it in mailcfg InstallProbe, and a SuperAdmin's read writes it once when the portal has no row). Never
// the sender (the current, the verified or the install's one) and never a recipient.
async Task<(string probe, string installProbe)> MailProbe(bool seed) {
    var installProbe = Store.Str(await store.Get("alerts", "uplink", "mailcfg"), "InstallProbe") ?? "";
    if (!store.IsSql) return (installProbe, installProbe);
    var p = await store.Setting("MailScopeProbe");
    if (seed && p is null && installProbe != "") {
        // the seeded probe meets the rule a chosen one meets (1.2.20, review E/F low): a sender or a recipient is NOT seeded -
        // else every Alerts save would be refused until someone changed it
        var am = await AlertMail(false);
        if (await Seed.Once("MailScopeProbe", installProbe, () => store.Setting("MailScopeProbe"), SeedSet, SeedAudit,
                v => ProbeRefusal(v, new[] { am.from, am.scopeFrom, am.installFrom, am.used }, am.to))) return (installProbe, installProbe);
    }
    return (p?.value ?? "", installProbe);
}
static string? ProbeRefusal(string probe, IEnumerable<string> senders, IEnumerable<string> recipients) => AlertSender.ProbeRefusal(probe, senders, recipients);
app.MapPost("/api/settings/mailprobe", async (HttpContext ctx) => {
    var u = await Gate(ctx, "SuperAdmin"); if (u is null) return Results.Empty;
    if (!store.IsSql) return Results.BadRequest(new { error = "this installation cannot keep this setting yet: it needs ScheduleIT's database, which it does not use", code = "no-sql" });
    var b = await JsonNode.ParseAsync(ctx.Request.Body);
    var probe = (b?["probe"] is JsonValue pv && pv.TryGetValue<string>(out var ps) ? ps : "").Trim().ToLowerInvariant();
    if (!mailRx.IsMatch(probe)) return Results.BadRequest(new { error = "the mail check mailbox: a mailbox address of your organisation, e.g. mailcheck@company.com", code = "probe" });
    var m = await AlertMail(true);
    if (ProbeRefusal(probe, new[] { m.from, m.scopeFrom, m.installFrom, m.used }, m.to) is { } why) return Results.BadRequest(new { error = why, code = "probe" });
    var probeBefore = (await store.Setting("MailScopeProbe"))?.value;
    await store.SetSetting("MailScopeProbe", probe, u.Value.upn);
    await Audit("setting.update", u.Value.upn, "setting|MailScopeProbe", $"MailScopeProbe {probe}", before: probeBefore is null ? null : new { MailScopeProbe = probeBefore }, after: new { MailScopeProbe = probe });
    return Results.Json(new { probe = (await MailProbe(false)).probe, appliesAt = "the watcher's next run checks the sender with it (within 5 minutes)" }, jsonOpts);   // read back
});
app.MapGet("/api/settings/alerts", async (HttpContext ctx) => {
    var u = await Gate(ctx, "Reader"); if (u is null) return Results.Empty;
    var m = await AlertMail(u.Value.role == "SuperAdmin");   // L3: only a SuperAdmin's read writes the first value
    var mp = await MailProbe(u.Value.role == "SuperAdmin");
    return Results.Json(new { from = m.from, to = m.to, source = m.source, installFrom = m.installFrom, mailScope = m.scope, scopeFrom = m.scopeFrom, used = m.used, status = m.status, probe = mp.probe, installProbe = mp.installProbe, appliesAt = "the watcher's next run (within 5 minutes)" }, jsonOpts);
});
app.MapPost("/api/settings/alerts", async (HttpContext ctx) => {
    var u = await Gate(ctx, "SuperAdmin"); if (u is null) return Results.Empty;
    if (!store.IsSql) return Results.BadRequest(new { error = "this installation cannot keep the alert mail settings yet: they need ScheduleIT's database, which it does not use", code = "no-sql" });
    var b = await JsonNode.ParseAsync(ctx.Request.Body);
    var from = (b?["from"] is JsonValue fv && fv.TryGetValue<string>(out var fs) ? fs : "").Trim().ToLowerInvariant();
    var to = (b?["to"] as JsonArray ?? []).Select(x => (x is JsonValue jv && jv.TryGetValue<string>(out var s) ? s : "").Trim().ToLowerInvariant()).Where(x => x != "").Distinct().ToList();
    if (!mailRx.IsMatch(from)) return Results.BadRequest(new { error = "the sender: the shared mailbox's address, e.g. alerts@company.com", code = "from" });
    if (to.Count == 0 || to.Count > 20 || to.Any(x => !mailRx.IsMatch(x))) return Results.BadRequest(new { error = "the recipients: 1 to 20 mail addresses", code = "to" });
    if (to.Contains(from)) return Results.BadRequest(new { error = "the sender mailbox cannot also be a recipient: its mail would never be read", code = "to" });
    var joined = string.Join(",", to); if (joined.Length > 400) return Results.BadRequest(new { error = "the recipients are too long together (at most 400 characters) - use a group address", code = "to" });
    var cur = await AlertMail(true);
    if ((await MailProbe(true)).probe is { Length: > 0 } curProbe && ProbeRefusal(curProbe, new[] { from }, to) is not null)
        return Results.BadRequest(new { error = $"{curProbe} is the mail check mailbox: it can be neither the sender nor a recipient - choose another one there first", code = "probe" });
    if (AlertSender.ChangeRefusal(from, cur.from, cur.scope, cur.scopeFrom, cur.installFrom) is { } why) return Results.Json(new { error = why, code = "mailscope" }, statusCode: 409);
    await store.SetSetting("AlertFrom", from, u.Value.upn);
    await store.SetSetting("AlertTo", joined, u.Value.upn);
    var changed = !string.Equals(from, cur.from, StringComparison.OrdinalIgnoreCase);
    await Audit("setting.update", u.Value.upn, "setting|AlertFrom+AlertTo", $"alert mail from {from} to {joined}{(changed ? $" (sender changed from {(cur.from == "" ? "none" : cur.from)}; used once the watcher's mail check verifies it)" : "")}",
        before: new { AlertFrom = cur.from, AlertTo = string.Join(",", cur.to) }, after: new { AlertFrom = from, AlertTo = joined });
    var back = await AlertMail(false);   // read back from the store
    return Results.Json(new { from = back.from, to = back.to, source = back.source, senderPending = changed, appliesAt = changed ? "the watcher's next run, once its mail check has verified the new sender (until then alerts come from the last verified sender)" : "the watcher's next run (within 5 minutes)" }, jsonOpts);
});
// (3) The support level (SUPPORT-ACCESS-1): the updater publishes releases/support-state.json (non-secret: the level, a
// session open or not, until when) after it applied Invardia's answer; read here at most once a minute. No new right.
JsonNode? supportState = null; var supportReadUtc = DateTime.MinValue;
async Task<(string? level, string? until)> SupportNow(bool fresh = false) {   // fresh: read the store now (SETTING-OFF-BAR-1)
    if (fresh || DateTime.UtcNow - supportReadUtc > TimeSpan.FromSeconds(60)) {
        try {
            var bc = blobs.GetBlobContainerClient("releases").GetBlobClient("support-state.json");
            supportState = (await bc.ExistsAsync()).Value ? JsonNode.Parse((await bc.DownloadContentAsync()).Value.Content.ToString()) : null;
            supportReadUtc = DateTime.UtcNow;
        } catch (Exception ex) when (ex is RequestFailedException or JsonException) { app.Logger.LogWarning("support state: {Message}", ex.Message); }
    }
    string? S(string k) => supportState?[k] is JsonValue v && v.TryGetValue<string>(out var s) ? s : null;
    var level = S("level"); if (level is not ("none" or "read" or "troubleshoot" or "setup")) level = null;
    var open = supportState?["sessionOpen"] is JsonValue o && o.TryGetValue<bool>(out var ob) && ob;
    return (level, open ? S("until") ?? "" : null);
}
// (1) People by name (framework PEOPLE-SEARCH-1 §12.4d, owner 2026-12-04 "PIM's way"; 1.2.21 - replaces the 1.2.19
// on-behalf-of search): the portal makes NO Graph call and holds no Graph permission. It searches ScheduleIT's own table
// sit.directory_principals, which the engine (caj-sit-commands) fills; a name the store does not hold a page of becomes
// ONE validated lookup request plus the bare wake-up (web/src/Directory.cs). No store = 503 directory-unavailable.
// Reader-gated, like every read; the rates: 30 new requests a minute in the store, 10 per person, 20 per portal process.
var directoryRate = new RateWindow(DirectorySearch.CapPerProcess, TimeSpan.FromMinutes(1));
app.MapGet("/api/directory/people", async (HttpContext ctx, string? q) => {
    var u = await Gate(ctx, "Reader"); if (u is null) return Results.Empty;
    var a = await DirectorySearch.Search(q, u.Value.upn, store.IsSql,
        (t, n) => store.DirectoryPeople(t, n), t => store.DirectoryLookupState("user", "prefix", t),
        (t, by) => store.AddDirectoryLookup("user", "prefix", t, by), () => directoryRate.TryTake(DateTime.UtcNow), WakeCommands);
    return Results.Json(a.Body, jsonOpts, statusCode: a.Status);
});

// ---- Get Started (framework WIZARD-1 + PENDING-1; 1.2.19) ------------------------------------------------------------
// The steps and whether each is done, computed from the data on every read (web/src/GetStarted.cs), and the menu badge
// (required steps open). Every role reads it (a Reader sees the steps read-only); only counts and states, never the names
// of the SuperAdmins. Each step SAVES through its normal page's endpoint (roles, commands set-rules, hosts, the portal's
// availability) - this endpoint writes nothing.
app.MapGet("/api/getstarted", async (HttpContext ctx) => {
    var gu = await Gate(ctx, "Reader"); if (gu is null) return Results.Empty;
    var supers = (await RoleView()).Count(r => Store.Str(r, "Role") == "SuperAdmin");
    var single = false;
    if (store.IsSql) { try { single = await store.SingleAdminMode(); } catch (Microsoft.Data.SqlClient.SqlException) { } }
    // the alert sender: the health check's own result (the watcher knows the sender mailbox; the portal does not)
    string? mailState = null, mailDetail = null;
    try {
        if (Store.Str(await store.Get("alerts", "uplink", "setup"), "Steps") is { } js && JsonNode.Parse(js) is JsonArray arr
            && arr.FirstOrDefault(x => x?["key"]?.GetValue<string>() == "mail-sender") is JsonObject ms) {
            mailState = ms["state"]?.GetValue<string>(); mailDetail = ms["detail"]?.GetValue<string>();
        }
    } catch (Exception ex) when (ex is JsonException or InvalidOperationException) { }
    var runners = RightsProfiles()?["profiles"] is JsonArray pa ? pa.Count(x => x?["deployed"] is JsonValue dv && dv.TryGetValue<bool>(out var on) && on) : 0;
    var sup = await SupportNow();
    var facts = new GetStarted.Facts(supers, single, mailState, mailDetail, (await ActiveHosts()).Count, runners,
        // availability is done once someone CHOSE it (the sit.settings row), never by the default alone (product review)
        // (the installer's value counts once the portal seeded it - on a SuperAdmin's read only, WEBAPP-ALWAYSON-APPLY-1)
        (await WebAppChoice(gu.Value.role == "SuperAdmin")) is { } waCh ? waCh.value == "true" : (bool?)null, await EditionNow(), sup.level, sup.until, (await MailProbe(false)).probe);
    var steps = GetStarted.Steps(facts);
    // the watcher's daily mail (MAIL-2 point 8) needs the open required steps, and only the portal may read the roles:
    // published in sit.settings GetStartedOpen (Invardia's ruling 2026-12-04; the watcher may only read it), when it changed -
    // on a SuperAdmin's read only (security review of 858ff23, L3: a Reader's GET never writes)
    if (store.IsSql && gu.Value.role == "SuperAdmin") {
        // "req:<keys>;opt:<keys>" - the ONE rule for every step, the watcher only reads it (product review of 858ff23, M4 + M5)
        var open = $"req:{string.Join(",", steps.Where(s => s.Required && s.Done != true).Select(s => s.Key))};opt:{string.Join(",", steps.Where(s => !s.Required && s.Done != true).Select(s => s.Key))}";
        // also once a day when unchanged: the watcher trusts the list only while it is fresh (7 days)
        try { var gso = await store.Setting("GetStartedOpen"); if (gso?.value != open || DateTime.UtcNow - gso.Value.setUtc > TimeSpan.FromDays(1)) await store.SetSetting("GetStartedOpen", open, "portal (Get Started)"); }
        catch (Microsoft.Data.SqlClient.SqlException ex) { app.Logger.LogWarning("get started: the open steps could not be published: {Message}", ex.Message); }
    }
    return Results.Json(new {
        steps = steps.Select(s => new { key = s.Key, title = s.Title, sentence = s.Sentence, required = s.Required, done = s.Done, state = s.State, save = s.Save }),
        done = steps.Count(s => s.Done == true), total = steps.Count, openRequired = GetStarted.OpenRequired(steps) }, jsonOpts);
});

// ---- SETTING-OFF-BAR-1 (framework, owner 2026-12-07: "it is important that all pages show if a setting is off") -------
// The states of the settings the portal's pages depend on, READ FROM THE STORE - at most 10 seconds old (1.2.31 review L4:
// ONE computed answer is kept for 10 s, the same for every caller - nothing per user is in it - so repeated calls cannot drive
// load; a setting turned on shows on the next page load after those 10 s at the latest). The page's ONE bar
// (wwwroot/setting-off.js) holds the mapping page -> settings -> text and decides what is "off"; this only reads. Read-only,
// Reader-gated like every settings read (the gate runs before the cache); counts and states only - never an address, a role
// holder's name or a secret. The maintenance windows come as stored (a repeating window is checked by the page's own window
// rule, the agent's), the jobs' quiet hours / digest only for active jobs.
var settingsOffCache = new System.Collections.Concurrent.ConcurrentDictionary<int, (DateTime At, object Body)>();
var settingsOffOne = new System.Threading.SemaphoreSlim(1, 1);   // one computation at a time; the others take its answer
var settingsOffFor = TimeSpan.FromSeconds(10);
app.MapGet("/api/settings/off", async (HttpContext ctx) => {
    if (await Gate(ctx, "Reader") is null) return Results.Empty;
    if (settingsOffCache.TryGetValue(0, out var hit) && DateTime.UtcNow - hit.At < settingsOffFor) return Results.Json(hit.Body, jsonOpts);
    await settingsOffOne.WaitAsync();
    try {
    if (settingsOffCache.TryGetValue(0, out hit) && DateTime.UtcNow - hit.At < settingsOffFor) return Results.Json(hit.Body, jsonOpts);
    var m = await AlertMail(false);
    string? senderState = null;
    try {
        if (Store.Str(await store.Get("alerts", "uplink", "setup"), "Steps") is { } js && JsonNode.Parse(js) is JsonArray arr
            && arr.FirstOrDefault(x => x?["key"]?.GetValue<string>() == "mail-sender") is JsonObject ms) senderState = ms["state"]?.GetValue<string>();
    } catch (Exception ex) when (ex is JsonException or InvalidOperationException) { }
    var (level, _) = AlertLevel.Parse(store.IsSql ? (await store.Setting(AlertLevel.Setting))?.value : null);
    var single = false; int? supers = null;
    if (store.IsSql) { try { single = await store.SingleAdminMode(); } catch (Microsoft.Data.SqlClient.SqlException) { } }
    try { supers = (await RoleView()).Count(r => Store.Str(r, "Role") == "SuperAdmin"); } catch (Exception ex) when (ex is RequestFailedException or Microsoft.Data.SqlClient.SqlException) { }
    var sup = await SupportNow(fresh: true);
    var runners = RightsProfiles()?["profiles"] is JsonArray pa ? pa.Count(x => x?["deployed"] is JsonValue dv && dv.TryGetValue<bool>(out var on) && on) : 0;
    var ed = await EditionNow();
    var onDemand = (await Query("hosts", "PartitionKey eq 'host'"))
        .Where(h => Store.Str(h, "OnDemand") is "True" or "true" && Store.Str(h, "State") is not ("Removing" or "Revoke" or "Uninstalled" or "Removed"))
        .Select(h => (Store.Str(h, "RowKey") ?? "").ToLowerInvariant()).Where(n => n != "").OrderBy(n => n).ToList();
    var list = await JobList();
    var jobAlerts = (list["jobs"] as JsonArray ?? []).OfType<JsonObject>()
        .Where(j => j["enabled"] is JsonValue ev && ev.TryGetValue<bool>(out var en) && en)
        .Select(j => (j, a: j["policy"]?["alerts"] as JsonObject))
        .Where(t => t.a is not null && ((t.a["digestOnly"] is JsonValue dg && dg.TryGetValue<bool>(out var d) && d)
            || (t.a["quietFrom"]?.ToString() is { Length: > 0 } && t.a["quietTo"]?.ToString() is { Length: > 0 })))
        .Select(t => new { id = t.j["id"]?.ToString(), name = t.j["name"]?.ToString(), quietFrom = t.a!["quietFrom"]?.ToString(), quietTo = t.a!["quietTo"]?.ToString(),
            digestOnly = t.a!["digestOnly"] is JsonValue dg2 && dg2.TryGetValue<bool>(out var d2) && d2 })
        .ToList();
    var answer = new {
        alertMail = new { sender = m.from != "", recipients = m.to.Count, senderState },
        alertLevel = level, mailProbeSet = store.IsSql ? (await MailProbe(false)).probe != "" : (bool?)null,
        superAdmins = supers, singleAdmin = single, supportLevel = sup.level,
        runnersDeployed = runners, cloudJobs = Edition.Has(ed, "cloud-jobs"),
        onDemandServers = onDemand, maintenance = list["rules"]?["maintenance"] ?? new JsonArray(), jobAlerts,
        readUtc = DateTime.UtcNow.ToString("o") };
    settingsOffCache[0] = (DateTime.UtcNow, answer);
    return Results.Json(answer, jsonOpts);
    } finally { settingsOffOne.Release(); }
});

// ---- roles (SuperAdmin) -------------------------------------------------------------------------------------------
// The role store is keyed by the Entra object id (1.2.24; RoleOf above). The list shows each person once, by address.
async Task<List<Dictionary<string, object?>>> RoleView() =>
    Roles.View(await Query("roles", $"PartitionKey eq '{Roles.OidPartition}'"), await Query("roles", $"PartitionKey eq '{Roles.UpnPartition}'"));
app.MapGet("/api/roles", async (HttpContext ctx) => {
    if (await Gate(ctx, "SuperAdmin") is null) return Results.Empty;
    return Results.Json(await RoleView(), jsonOpts);
});
app.MapPost("/api/roles", async (HttpContext ctx) => {
    var u = await Gate(ctx, "SuperAdmin"); if (u is null) return Results.Empty;
    var b = await JsonNode.ParseAsync(ctx.Request.Body);
    var upn = (b?["upn"]?.GetValue<string>() ?? "").Trim().ToLowerInvariant();
    var role = b?["role"]?.GetValue<string>() ?? "";
    if (!Regex.IsMatch(upn, "^[a-z0-9._%+'-]+@[a-z0-9.-]+\\.[a-z]{2,}$")) return Results.BadRequest(new { error = "upn" });
    if (role != "" && !Roles.IsRole(role)) return Results.BadRequest(new { error = "role" });
    // the list row's object id (1.2.25: a remove names the exact row; '' = a pending row or the address decides)
    var rowOid = (b?["oid"]?.GetValue<string>() ?? "").Trim();
    if (rowOid != "" && !Roles.IsOid(rowOid)) return Results.BadRequest(new { error = "oid" });
    // EDITIONS-1: GIVING the Developer role is Pro (it is part of packages); existing Developers keep it after a lapse,
    // and removing it is always allowed. The edition is read only for this role.
    if (role != "" && Edition.RoleFeatures(role).Count > 0 && Edition.RoleRefusal(await EditionNow(), role) is { } rlw) return Upgrade(rlw);
    // the object id: the row named, else the directory store (the engine's Graph read) FIRST, else an oid row that shows the
    // address; none = PENDING (keyed by the address until the first sign-in) - web/src/Roles.cs RoleStore.Change
    // a remove of a PENDING list row ("row":"pending") removes that row alone (1.2.26 product review M1)
    var pendingOnly = rowOid == "" && (b?["row"]?.GetValue<string>() ?? "") == "pending";
    var ch = await RoleStore.Change(roleRows, u.Value.upn, u.Value.oid, upn, role, rowOid, a => Audit(a.Action, a.Actor, a.Target, a.Text, before: a.Before, after: a.After), pendingOnly: pendingOnly);   // every change audited (AUDIT-1)
    return ch.Error is { } err ? Results.BadRequest(new { error = err }) : Results.Ok();
});

app.Run();
