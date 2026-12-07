// "Convert a script" in the portal (ADMIN-UX-1 phase 4, owner-approved 2026-12-01). The C# twin of the convert rules in
// tools/ConvertTo-SitPackage.ps1 (the CLI's engine, which parses with the PowerShell AST); this one reads the text line
// by line, so it is a little less exact - the draft is checked by the package validator anyway once it is saved.
// Pure: texts in, a DRAFT out. Nothing is stored here; "Accept and save as a new version" is the ordinary package save.
// Both engines are tested on tests/fixtures/convert (web/tests/ConvertTests.cs and tests/ScheduleIT.Convert.Tests.ps1).
using System.Text;
using System.Text.Json.Nodes;
using System.Text.RegularExpressions;

public static class ScriptConvert {
    // the PowerShell module families by noun prefix - the SAME table as $SitModuleFamilies in
    // src/ScheduleIT/ScheduleIT.Package.ps1 (tests/ScheduleIT.Convert.Tests.ps1 compares them)
    public static readonly (string name, string[] prefixes, string to, bool retired)[] Families = [
        ("Microsoft.Graph", new[] { "Mg" }, "Microsoft Graph REST (Invoke-SitGraph)", false),
        ("Az", new[] { "Az" }, "Azure Resource Manager REST (Invoke-SitRest)", false),
        ("ExchangeOnlineManagement", new[] { "EXO", "Mailbox", "DistributionGroup", "TransportRule", "MailContact", "MailUser", "UnifiedGroup", "RecipientPermission", "InboxRule", "CalendarProcessing", "ExchangeOnline" }, "Graph where it exists; an Exchange admin task with no REST API stays a legacy job", false),
        ("PnP.PowerShell", new[] { "PnP" }, "Microsoft Graph / SharePoint REST", false),
        ("MicrosoftTeams", new[] { "Team", "CsTeam", "Cs", "MicrosoftTeams" }, "Microsoft Graph REST", false),
        ("AzureAD", new[] { "AzureAD" }, "Microsoft Graph REST (AzureAD is retired)", true),
        ("MSOnline", new[] { "Msol" }, "Microsoft Graph REST (MSOnline is retired)", true),
        ("ActiveDirectory", new[] { "AD" }, "LDAP through .NET (System.DirectoryServices) on a domain-joined server", false),
        ("SqlServer", new[] { "Sqlcmd", "SqlDatabase", "SqlInstance" }, "Microsoft.Data.SqlClient through .NET", false),
        ("ImportExcel", new[] { "Excel" }, "CSV, or the .xlsx writer in ScheduleIT.Common", false),
        ("MicrosoftPowerBIMgmt", new[] { "PowerBI" }, "Power BI REST", false),
    ];
    static readonly (string noun, string path)[] MgPaths = [
        ("UserMemberOf", "/users/{id}/memberOf"), ("UserManager", "/users/{id}/manager"), ("UserLicenseDetail", "/users/{id}/licenseDetails"),
        ("UserMail", "/users/{id}/sendMail"), ("User", "/users"),
        ("GroupMember", "/groups/{id}/members"), ("GroupOwner", "/groups/{id}/owners"), ("Group", "/groups"),
        ("DeviceManagementManagedDevice", "/deviceManagement/managedDevices"), ("DeviceManagementDeviceConfiguration", "/deviceManagement/deviceConfigurations"),
        ("DeviceManagementDeviceCompliancePolicy", "/deviceManagement/deviceCompliancePolicies"),
        ("Device", "/devices"), ("Application", "/applications"), ("ServicePrincipal", "/servicePrincipals"),
        ("AuditLogSignIn", "/auditLogs/signIns"), ("AuditLogDirectoryAudit", "/auditLogs/directoryAudits"),
        ("Organization", "/organization"), ("Domain", "/domains"), ("SubscribedSku", "/subscribedSkus"),
        ("RiskyUser", "/identityProtection/riskyUsers"), ("Team", "/teams"), ("Site", "/sites"),
    ];
    static readonly Dictionary<string, string> MgVerbs = new() { ["Get"] = "GET", ["New"] = "POST", ["Update"] = "PATCH", ["Set"] = "PATCH", ["Remove"] = "DELETE", ["Send"] = "POST", ["Add"] = "POST" };
    static readonly string[] ChangeVerbs = ["New", "Set", "Add", "Remove", "Update", "Enable", "Disable", "Clear", "Reset", "Rename", "Move", "Copy", "Start", "Stop",
        "Restart", "Grant", "Revoke", "Install", "Uninstall", "Publish", "Send", "Invoke", "Lock", "Unlock", "Block", "Unblock", "Suspend", "Resume", "Restore", "Confirm"];
    static readonly Regex SignIn = new(@"\bConnect-(MgGraph|AzAccount|ExchangeOnline|PnPOnline|MicrosoftTeams|AzureAD|MsolService|IPPSSession)\b");
    static readonly Regex Credential = new(@"\b(Get-Credential|Import-Clixml|Export-Clixml|ConvertTo-SecureString|ConvertFrom-SecureString|Get-StoredCredential|Get-Secret)\b|PSCredential", RegexOptions.IgnoreCase);
    static readonly Regex CommandRx = new(@"(?<![\w$.\\-])([A-Z][a-z]+)-([A-Za-z][A-Za-z0-9]*)\b");
    static readonly Regex GlobalRx = new(@"\$global:([A-Za-z_][A-Za-z0-9_]*)", RegexOptions.IgnoreCase);
    static readonly Regex StrRx = new(@"'([^'\r\n]*)'|""([^""$`\r\n]*)""");
    static readonly Regex GuidRx = new("^[0-9a-fA-F]{8}-([0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$");
    static readonly Regex MailRx = new(@"^[A-Za-z0-9._%+'-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$");
    static readonly Regex PathRx = new(@"^([A-Za-z]:\\|\\\\[^\\]+\\)");
    static readonly Regex HostRx = new(@"https?://([a-z0-9.-]+\.[a-z]{2,})", RegexOptions.IgnoreCase);
    static readonly Regex SecretRx = new(@"(?i)-----BEGIN [A-Z ]*PRIVATE KEY-----|\b(client_?secret)\b['""]?\s*[=:]\s*['""][^'""\s]{12,}|(\$\w*|\b)(password|passwd|pwd)['""]?\s*[=:]\s*['""](?!https?://)[^'""\s]{6,}['""]|\b(password|pwd)\s*=\s*[^;'""\s]{4,}\s*;|AccountKey=[A-Za-z0-9+/=]{40,}|\beyJ[A-Za-z0-9_-]{10,}\.eyJ[A-Za-z0-9_-]{10,}\.");
    static readonly string[] Automatic = ["_", "args", "input", "this", "true", "false", "null", "PSItem", "PSScriptRoot", "PSCommandPath", "MyInvocation", "PSBoundParameters", "Error", "LASTEXITCODE", "Matches", "PSVersionTable", "HOME", "PWD", "Host", "ExecutionContext"];

    sealed class Edit { public int Line, Start, End; public string Text = "", Rule = ""; }
    sealed class Var { public string Name = "", Type = "string"; public List<string> From = []; }

    public static string FamilyOf(string command) {
        var m = Regex.Match(command, "^[A-Za-z]+-(.+)$"); if (!m.Success) return "";
        var noun = m.Groups[1].Value;
        foreach (var f in Families) foreach (var p in f.prefixes) if (Regex.IsMatch(noun, "^" + Regex.Escape(p) + "([A-Z]|$)")) return f.name;
        return "";
    }
    public static string Pascal(string s) {
        var parts = Regex.Split(s, "[^A-Za-z0-9]+").Where(p => p != "").Select(p => char.ToUpperInvariant(p[0]) + p[1..]);
        var r = Regex.Replace(string.Concat(parts), "^[0-9]+", "");
        return r == "" ? "Value" : r;
    }
    public static string? CustomerName(string hint, string value = "") {
        if (Regex.IsMatch(hint, "(?i)tenant_?id$|^tenant$|tenantguid|directoryid")) return "Customer.TenantId";
        if (Regex.IsMatch(hint, "(?i)subscription")) return "Customer.SubscriptionId";
        if (Regex.IsMatch(hint, "(?i)tenant_?(domain|name)|^domain$|defaultdomain") || Regex.IsMatch(value, "(?i)\\.onmicrosoft\\.com$")) return "Customer.TenantDomain";
        return null;
    }
    public static string VariableName(string name, string area, IReadOnlyList<string> known) {
        var n = Regex.Replace(name, "^(?i:global|script):", "");
        if (CustomerName(n) is { } c) return c;
        var k = known.FirstOrDefault(x => x.Split('.').Last().Equals(Pascal(n), StringComparison.OrdinalIgnoreCase));
        if (k is not null) return k;
        var segs = n.Split('_', StringSplitOptions.RemoveEmptyEntries);
        if (segs.Length >= 2) return Pascal(segs[0]) + "." + Pascal(string.Join("_", segs[1..]));
        return area + "." + Pascal(n);
    }

    // the Graph cmdlet call starting at col (its text up to the end of the call) as Invoke-SitGraph, or null
    public static string? MgRewrite(string call) {
        var m = Regex.Match(call, @"^([A-Z][a-z]+)-Mg(Beta)?([A-Za-z]+)((?:\s+-\w+(?::?\s*(?:\$[\w:.]+|\([^()]*\)|'[^']*'|""[^""]*""))?)*)\s*$");
        if (!m.Success || !MgVerbs.TryGetValue(m.Groups[1].Value, out var method)) return null;
        var verb = m.Groups[1].Value; var beta = m.Groups[2].Success && m.Groups[2].Value != ""; var noun = m.Groups[3].Value;
        var tmpl = MgPaths.FirstOrDefault(x => x.noun == noun).path; if (tmpl is null) return null;
        string? id = null, body = null;
        foreach (Match a in Regex.Matches(m.Groups[4].Value, @"-(\w+)(?::?\s*(\$[\w:.]+|\([^()]*\)|'[^']*'|""[^""]*""))?")) {
            var pn = a.Groups[1].Value; var pv = a.Groups[2].Success ? a.Groups[2].Value : null;
            if (Regex.IsMatch(pn, @"^\w*Id$")) { if (pv is not null && id is null) id = pv; }
            else if (pn == "BodyParameter") body = pv;
            else if (pn is not ("All" or "ErrorAction" or "WarningAction")) return null;   // -Filter, -Property, -Top ...: a person decides
        }
        string? idText = id is null ? null : Regex.IsMatch(id, @"^'([^'$]*)'$|^""([^""$]*)""$") ? id[1..^1] : $"$({id})";
        var path = tmpl;
        if (tmpl.Contains("{id}")) { if (idText is null) return null; path = tmpl.Replace("{id}", idText); }
        else if (idText is not null && verb != "New") path = $"{tmpl}/{idText}";
        var coll = verb == "Get" && ((tmpl.Contains("{id}/") && !tmpl.EndsWith("/manager")) || (!tmpl.Contains("{id}") && idText is null));
        return $"Invoke-SitGraph{(method != "GET" ? " -Method " + method : "")} -Path \"{path}\"{(body is not null ? " -Body " + body : "")}{(coll ? " -All" : "")}{(beta ? " -Beta" : "")}";
    }

    // the end of a command call that starts at `start` on the line: the first unquoted | ; ) } or the end of the line
    static int CallEnd(string line, int start) {
        char q = '\0'; var depth = 0;
        for (var i = start; i < line.Length; i++) {
            var ch = line[i];
            if (q != '\0') { if (ch == q) q = '\0'; continue; }
            if (ch is '\'' or '"') { q = ch; continue; }
            if (ch == '(') depth++;
            else if (ch == ')') { if (depth == 0) return i; depth--; }
            else if ((ch is '|' or ';' or '}') && depth == 0) return i;
            else if (ch == '#' && depth == 0 && i > 0 && char.IsWhiteSpace(line[i - 1])) return i;
        }
        return line.Length;
    }

    public static JsonObject Analyse(IReadOnlyList<(string path, string text)> input, string? id, IReadOnlyList<string> known) {
        var files = input.Where(f => Regex.IsMatch(f.path, @"\.(ps1|psm1)$", RegexOptions.IgnoreCase))
            .Select(f => (path: Regex.Replace(Regex.Replace(f.path.Replace('\\', '/'), "^.*/", ""), @"\.psm1$", ".ps1", RegexOptions.IgnoreCase), text: f.text.Replace("\r\n", "\n")))
            .ToList();
        if (files.Count == 0) throw new InvalidDataException("give a .ps1 (or .psm1) file to convert");
        if (files.Count > 50) throw new InvalidDataException("at most 50 files");
        if (files.Any(f => f.text.Length > 1024 * 1024)) throw new InvalidDataException("a file is larger than 1 MB");
        if (files.Select(f => f.path.ToLowerInvariant()).Distinct().Count() != files.Count) throw new InvalidDataException("two files have the same name");
        var entry = files.FirstOrDefault(f => HasTopLevelCode(f.text));
        if (entry.path is null) entry = files[0];
        id ??= "";
        if (!Packages.IdRx.IsMatch(id)) id = Regex.Replace(Regex.Replace(Regex.Replace(entry.path[..^4], "([a-z0-9])([A-Z])", "$1-$2"), "[^A-Za-z0-9-]", "-"), "-+", "-").ToLowerInvariant().Trim('-');
        if (!Packages.IdRx.IsMatch(id)) id = "converted-script";

        var blocks = new JsonArray(); var vars = new Dictionary<string, Var>(); var rewrites = new JsonArray(); var outFiles = new JsonArray();
        var sig = new Dictionary<string, bool> { ["ad"] = false, ["share"] = false, ["localPath"] = false, ["graph"] = false, ["intune"] = false, ["mail"] = false, ["azure"] = false, ["exchange"] = false, ["writes"] = false };
        var hosts = new SortedSet<string>(StringComparer.Ordinal);
        void Block(string kind, string file, int line, string text, string sev = "block") => blocks.Add(new JsonObject { ["kind"] = kind, ["file"] = file, ["line"] = line, ["text"] = text, ["severity"] = sev });
        void AddVar(string name, string type, string from) { if (!vars.TryGetValue(name, out var v)) vars[name] = v = new Var { Name = name, Type = type }; if (!v.From.Contains(from)) v.From.Add(from); }

        foreach (var (path, text) in files) {
            var lines = text.Split('\n');
            var edits = new List<Edit>();
            var inBlockComment = false;
            if (Regex.IsMatch(text, @"(?im)^\s*#requires\s+-version\s+[1-5](\.|\s|$)")) Block("ps51", path, 0, "requires Windows PowerShell 5.1: a package is pwsh 7 (the draft asks for 7.2)", "rewrite");
            if (Regex.IsMatch(text, @"(?im)^\s*#requires\s+.*-modules?\b")) Block("module", path, 0, "#Requires -Modules: a package loads no module (the line is dropped in the draft)", "rewrite");
            for (var i = 0; i < lines.Length; i++) {
                var raw = lines[i]; var ln = i + 1;
                // comments: a <# ... #> block and a whole-line # comment are skipped
                if (inBlockComment) { if (raw.Contains("#>")) inBlockComment = false; continue; }
                var t = raw.TrimStart();
                if (t.StartsWith("<#")) { if (!t.Contains("#>")) inBlockComment = true; continue; }
                if (t.StartsWith("#")) continue;
                var secretLine = SecretRx.IsMatch(raw);
                if (secretLine) Block("secret", path, ln, "looks like a hardcoded secret - use a secretRef variable (Key Vault)");
                foreach (Match h in HostRx.Matches(raw)) hosts.Add(h.Groups[1].Value.ToLowerInvariant());
                if (Regex.IsMatch(raw, @"(?i)graph\.microsoft\.com")) { if (Regex.IsMatch(raw, "(?i)/sendMail")) sig["mail"] = true; else sig["graph"] = true; if (Regex.IsMatch(raw, "(?i)deviceManagement")) sig["intune"] = true; }
                if (Regex.IsMatch(raw, @"(?i)management\.azure\.com")) sig["azure"] = true;
                if (Regex.IsMatch(raw, @"(?i)LDAP://|GC://|\[adsi(searcher)?\]|System\.DirectoryServices")) sig["ad"] = true;
                if (Credential.IsMatch(raw)) Block("credential", path, ln, $"{Credential.Match(raw).Value}: a stored or typed credential - use the job's identity, or a secretRef variable (Key Vault)");
                if (Regex.IsMatch(raw, @"(?i)\b(Invoke-Expression|iex|Add-Type)\b")) Block("invoke-expression", path, ln, "Invoke-Expression / Add-Type: runs or compiles text as code - not in a package");
                if (Regex.IsMatch(raw, @"(?i)\bpowershell(\.exe)?\s")) Block("ps51", path, ln, "starts Windows PowerShell 5.1");
                // the module sign-ins: the whole line goes when it is the sign-in alone
                var si = SignIn.Match(raw);
                if (si.Success) {
                    var fam = si.Groups[1].Value; if (fam is "ExchangeOnline" or "IPPSSession") sig["exchange"] = true; else if (fam == "AzAccount") sig["azure"] = true; else sig["graph"] = true;
                    if (Regex.IsMatch(t, @"^(\$null\s*=\s*|\[void\]\s*)?Connect-")) { edits.Add(new Edit { Line = i, Start = raw.Length - t.Length, End = raw.Length, Text = $"# Connect-{fam} dropped: ScheduleIT signs in with the job's own identity", Rule = "sign-in dropped" }); continue; }
                    Block("module", path, ln, $"Connect-{fam}: ScheduleIT signs in with the job's identity - remove it", "rewrite");
                }
                // a module import goes (a package loads no module; ScheduleIT.Common is already loaded)
                var im = Regex.Match(t, @"^Import-Module\s+(?:-Name\s+)?['""]?([\w.]+)");
                if (im.Success && im.Groups[1].Value != "ScheduleIT.Common") { edits.Add(new Edit { Line = i, Start = raw.Length - t.Length, End = raw.Length, Text = $"# Import-Module {im.Groups[1].Value} dropped: a package loads no module", Rule = "module import dropped" }); continue; }
                foreach (Match c in CommandRx.Matches(raw)) {
                    var name = c.Value; var verb = c.Groups[1].Value;
                    if (SignIn.IsMatch(name)) continue;
                    if (name is "Invoke-RestMethod" or "Invoke-WebRequest") {
                        if (Regex.IsMatch(raw[c.Index..], @"(?i)-Method\s+['""]?(Post|Patch|Put|Delete)")) sig["writes"] = true;
                        edits.Add(new Edit { Line = i, Start = c.Index, End = c.Index + c.Length, Text = "Invoke-SitRest", Rule = "web call -> Invoke-SitRest (drop an Authorization header: it signs in itself)" }); continue;
                    }
                    if (name == "Send-MailMessage") { sig["mail"] = true; Block("module", path, ln, "Send-MailMessage (SMTP): use Send-SitMail (Graph, the mail-send profile)", "rewrite"); continue; }
                    var f = FamilyOf(name); if (f == "") continue;
                    var famRow = Families.First(x => x.name == f);
                    switch (f) {
                        case "ExchangeOnlineManagement": sig["exchange"] = true; Block("exchange", path, ln, $"{name}: Exchange Online has no REST API for it - this job stays a legacy job (a pwsh task on a server)"); break;
                        case "ActiveDirectory": sig["ad"] = true; Block("module", path, ln, $"{name} is an ActiveDirectory command - use LDAP through .NET (System.DirectoryServices) on a domain-joined server, run as a gMSA", "rewrite"); break;
                        case "Az": sig["azure"] = true; if (ChangeVerbs.Contains(verb)) sig["writes"] = true; Block("module", path, ln, $"{name} is an Az command - use Azure Resource Manager REST (Invoke-SitRest)", "rewrite"); break;
                        case "Microsoft.Graph": {
                            if (Regex.IsMatch(name, "^Send-Mg(Beta)?UserMail$")) sig["mail"] = true; else { sig["graph"] = true; if (ChangeVerbs.Contains(verb)) sig["writes"] = true; }
                            if (Regex.IsMatch(name, "-Mg(Beta)?DeviceManagement")) sig["intune"] = true;
                            var end = CallEnd(raw, c.Index);
                            var call = raw[c.Index..end].TrimEnd();
                            var rw = MgRewrite(GlobalRx.Replace(call, g => $"(Get-SitVariable -Name {VariableName(g.Groups[1].Value, "Job", known)})"));
                            if (rw is not null) edits.Add(new Edit { Line = i, Start = c.Index, End = c.Index + call.Length, Text = rw, Rule = "Graph cmdlet -> Invoke-SitGraph" });
                            else Block("module", path, ln, $"{name} is a Microsoft Graph command with no automatic rewrite - call Invoke-SitGraph with its REST path", "rewrite");
                            break; }
                        default: Block("module", path, ln, $"{name} is a {f} command - use {famRow.to}", famRow.retired ? "block" : "rewrite"); break;
                    }
                }
                // $global: settings
                foreach (Match g in GlobalRx.Matches(raw)) {
                    var n = g.Groups[1].Value;
                    if (Automatic.Contains(n, StringComparer.OrdinalIgnoreCase) || n.EndsWith("Preference", StringComparison.OrdinalIgnoreCase)) continue;
                    var vn = VariableName(n, "Job", known);
                    var isSecret = Regex.IsMatch(n, "(?i)secret|password|passwd|pwd|apikey|api_key|token|thumbprint|cert|credential|connectionstring|sas");
                    AddVar(vn, isSecret ? "secretRef" : "string", "$global:" + n);
                    if (Regex.IsMatch(raw[(g.Index + g.Length)..], @"^\s*=(?!=)")) { Block("global", path, ln, $"$global:{n} is assigned here: a package keeps its state in its own variables (the value comes from {vn})", "rewrite"); continue; }
                    var inString = raw[..g.Index].Count(ch => ch == '"') % 2 == 1;
                    edits.Add(new Edit { Line = i, Start = g.Index, End = g.Index + g.Length, Text = inString ? $"$(Get-SitVariable -Name {vn})" : $"(Get-SitVariable -Name {vn})", Rule = "$global: setting -> Get-SitVariable" });
                }
                // hard-coded ids, mailboxes, domains and paths
                if (secretLine) continue;
                foreach (Match s in StrRx.Matches(raw)) {
                    var val = s.Groups[1].Success && s.Value.StartsWith('\'') ? s.Groups[1].Value : s.Groups[2].Value;
                    var left = raw[..s.Index];
                    if (Regex.IsMatch(left, @"(^|[;{(@]\s*|\s)$") && Regex.IsMatch(raw[(s.Index + s.Length)..], @"^\s*=(?!=)") ) continue;   // a hashtable key ('k' = ...)
                    var hint = Regex.Match(left, @"\$(?:global:|script:)?(\w+)\s*=\s*$") is { Success: true } a1 ? a1.Groups[1].Value
                        : Regex.Match(left, @"-(\w+)\s*:?\s*$") is { Success: true } a2 ? a2.Groups[1].Value
                        : Regex.Match(left, @"(\w+)\s*=\s*$") is { Success: true } a3 ? a3.Groups[1].Value : "";
                    string? name = null;
                    if (GuidRx.IsMatch(val)) { name = CustomerName(hint); if (name is null && hint != "") name = VariableName(hint, "Job", known); }
                    else if (Regex.IsMatch(val, @"(?i)\.onmicrosoft\.com$")) name = "Customer.TenantDomain";
                    else if (MailRx.IsMatch(val)) { name = hint != "" ? VariableName(hint, "Mail", known) : "Mail.Address"; if (!Regex.IsMatch(name, @"^(Mail|Customer)\.")) name = "Mail." + name.Split('.').Last(); }
                    else if (PathRx.IsMatch(val)) { if (val.StartsWith(@"\\")) sig["share"] = true; else sig["localPath"] = true; name = hint != "" ? "Paths." + Pascal(hint) : "Paths.Folder"; }
                    if (name is null || !Regex.IsMatch(name, @"^[A-Z][A-Za-z0-9]*(\.[A-Z][A-Za-z0-9]*)+$")) continue;
                    AddVar(name, "string", $"a hard-coded value ({(hint != "" ? "-" + hint + " / $" + hint : "line " + ln)})");
                    edits.Add(new Edit { Line = i, Start = s.Index, End = s.Index + s.Length, Text = $"(Get-SitVariable -Name {name})", Rule = "hard-coded value -> Get-SitVariable" });
                }
            }
            // apply the edits per line: the widest first, an overlapping one skipped, then right to left
            var outLines = (string[])lines.Clone();
            foreach (var grp in edits.GroupBy(e => e.Line)) {
                var taken = new List<Edit>();
                foreach (var e in grp.OrderByDescending(e => e.End - e.Start)) if (!taken.Any(x => e.Start < x.End && e.End > x.Start)) taken.Add(e);
                var l = lines[grp.Key];
                foreach (var e in taken.OrderByDescending(e => e.Start)) l = l[..e.Start] + e.Text + l[e.End..];
                outLines[grp.Key] = l;
                var hide = SecretRx.IsMatch(lines[grp.Key]);
                foreach (var e in taken.OrderBy(e => e.Start))
                    rewrites.Add(new JsonObject { ["file"] = path, ["line"] = grp.Key + 1, ["rule"] = e.Rule, ["before"] = hide ? "(hidden: this line holds a secret)" : lines[grp.Key][e.Start..e.End], ["after"] = e.Text });
            }
            var draft = string.Join('\n', outLines);
            draft = Regex.Replace(draft, @"(?im)^([ \t]*)#requires[ \t]+-version[ \t]+[1-5](\.\d+)*[ \t]*$", "$1#Requires -Version 7.2");
            draft = Regex.Replace(draft, @"(?im)^[ \t]*#requires[ \t]+.*-modules?\b.*$", "# (#Requires -Modules dropped: a package loads no module)");
            if (!Regex.IsMatch(draft, @"(?im)^[ \t]*#requires[ \t]+-version")) draft = "#Requires -Version 7.2\n" + draft;
            outFiles.Add(new JsonObject { ["path"] = path, ["text"] = draft });
        }

        var place = Placement(sig);
        var variables = new JsonArray();
        foreach (var v in vars.Values) {
            var d = "Converted from " + string.Join(", ", v.From); if (d.Length > 300) d = d[..297] + "...";
            variables.Add(v.Name.StartsWith("Customer.") ? new JsonObject { ["name"] = v.Name, ["shared"] = true, ["description"] = d }
                : new JsonObject { ["name"] = v.Name, ["type"] = v.Type, ["required"] = true, ["description"] = d });
        }
        var manifest = new JsonObject { ["id"] = id, ["version"] = "1.0.0", ["kind"] = "job", ["entry"] = entry.path, ["runsOn"] = new JsonArray(place.runsOn.Select(x => (JsonNode)x).ToArray()),
            ["limits"] = new JsonObject { ["timeoutMinutes"] = 60, ["concurrency"] = "skip" }, ["variables"] = variables };
        if (place.profile is not null) manifest["profile"] = place.profile;
        if (place.hostRequires.Length > 0) manifest["hostRequires"] = new JsonArray(place.hostRequires.Select(x => (JsonNode)x).ToArray());
        var eg = hosts.Where(h => h != "login.microsoftonline.com").ToArray();
        if (eg.Length > 0) manifest["egress"] = new JsonArray(eg.Select(x => (JsonNode)x).ToArray());
        var result = new JsonObject {
            ["id"] = id, ["entry"] = entry.path, ["legacy"] = place.legacy, ["blocks"] = blocks, ["variables"] = variables.DeepClone(),
            ["placement"] = new JsonObject { ["legacy"] = place.legacy, ["runsOn"] = new JsonArray(place.runsOn.Select(x => (JsonNode)x).ToArray()), ["profile"] = place.profile,
                ["hostRequires"] = new JsonArray(place.hostRequires.Select(x => (JsonNode)x).ToArray()), ["runAs"] = place.runAs, ["why"] = new JsonArray(place.why.Select(x => (JsonNode)x).ToArray()) },
            ["rewrites"] = rewrites, ["manifest"] = manifest,
        };
        outFiles.Add(new JsonObject { ["path"] = "CONVERT.md", ["text"] = Markdown(result) });
        result["files"] = outFiles;
        return result;
    }

    static bool HasTopLevelCode(string text) {
        var depth = 0; var inBlock = false;
        foreach (var raw in text.Split('\n')) {
            var t = raw.Trim();
            if (inBlock) { if (t.Contains("#>")) inBlock = false; continue; }
            if (t.StartsWith("<#")) { if (!t.Contains("#>")) inBlock = true; continue; }
            if (depth == 0 && t != "" && !t.StartsWith("#") && !Regex.IsMatch(t, @"^(function|filter)\s|^\[|^param\s*\(|^[{}()]") ) return true;
            foreach (var ch in t) { if (ch == '{') depth++; else if (ch == '}') depth = Math.Max(0, depth - 1); }
        }
        return false;
    }

    static string[] A(params string[] x) => x;
    public static (bool legacy, string[] runsOn, string? profile, string[] hostRequires, string? runAs, string[] why) Placement(IReadOnlyDictionary<string, bool> s) {
        bool G(string k) => s.TryGetValue(k, out var v) && v;
        if (G("exchange")) return (true, A("server"), null, A(), "SYSTEM", A("Exchange Online cmdlets have no REST API: the job stays a legacy job (a pwsh task on a server); only the parts without Exchange can become a package"));
        if (G("ad") || G("share")) {
            var w = new List<string>(); if (G("ad")) w.Add("it reads or changes Active Directory (LDAP)"); if (G("share")) w.Add("it uses a file share");
            w.Add("so it runs on a domain-joined server, as a gMSA that holds exactly those rights");
            return (false, A("server"), null, A("domain-joined"), "gMSA", w.ToArray());
        }
        if (G("localPath")) return (false, A("server"), null, A(), "SYSTEM", A("it uses a folder on the server itself (a drive path), so it runs on that server"));
        var cloud = new[] { "graph", "intune", "mail", "azure" }.Count(G);
        if (G("azure") && cloud > 1) return (false, A("server"), null, A(), "SYSTEM", A("it calls both Azure and Microsoft Graph: no one read-only rights profile covers both - run it on a server with its managed identity, or split it into two packages"));
        var p = G("azure") ? "azure-reader" : G("intune") ? "intune-read" : G("graph") ? "graph-read" : G("mail") ? "mail-send" : "none";
        var why = new List<string>();
        if (G("mail") && p != "mail-send") why.Add("it also sends mail: that is the mail-send profile (one mailbox) - split the mail part into its own package, or run it on a server");
        why.Add(p switch {
            "none" => "it needs no rights at all: the shared runner without rights", "graph-read" => "it only reads Microsoft Graph: the shared runner with graph-read",
            "intune-read" => "it reads Intune: the shared runner with intune-read", "azure-reader" => "it only reads Azure: the shared runner with azure-reader",
            _ => "it sends mail: the shared runner with mail-send (one mailbox)" });
        if (G("writes")) why.Add("it CHANGES things: the read-only profiles do not allow that - a write profile is approved script by script, or run it on a server");
        return (false, A("container"), p, A(), null, why.ToArray());
    }

    static string Markdown(JsonObject r) {
        var sb = new StringBuilder();
        sb.Append($"# Conversion of {r["entry"]} -> package {r["id"]}\n\n");
        sb.Append("A DRAFT made by ScheduleIT's convert rules. It is not a version yet: saved, it is checked and needs the approval of a second person like any other version.\n\n");
        if (r["legacy"]?.GetValue<bool>() == true) sb.Append("**This job stays a legacy job.** Exchange Online cmdlets have no REST API; run it as a pwsh task on a server. Convert only the parts without Exchange.\n\n");
        sb.Append("## What blocks it\n");
        var bl = r["blocks"]!.AsArray(); if (bl.Count == 0) sb.Append("- nothing\n");
        foreach (var b in bl) sb.Append($"- [{b!["severity"]}] {b["file"]}{((int)b["line"]! > 0 ? ":" + b["line"] : "")} - {b["text"]}\n");
        sb.Append("\n## Variables (set their values on the Packages page after the approval)\n");
        var vs = r["variables"]!.AsArray(); if (vs.Count == 0) sb.Append("- none\n");
        foreach (var v in vs) sb.Append($"- `{v!["name"]}`{(v["shared"] is not null ? " (shared customer value)" : $" ({v["type"]})")} - {v["description"]}\n");
        var p = r["placement"]!;
        sb.Append("\n## Where it runs\n");
        sb.Append($"- runs on: {string.Join(", ", p["runsOn"]!.AsArray().Select(x => x!.ToString()))}{(p["profile"] is not null ? "; rights profile: " + p["profile"] : "")}{(p["hostRequires"]!.AsArray().Count > 0 ? "; needs: " + string.Join(", ", p["hostRequires"]!.AsArray().Select(x => x!.ToString())) : "")}{(p["runAs"] is not null ? "; run as: " + p["runAs"] : "")}\n");
        foreach (var w in p["why"]!.AsArray()) sb.Append($"- {w}\n");
        sb.Append("\n## Rewrites made in the draft\n");
        var rw = r["rewrites"]!.AsArray(); if (rw.Count == 0) sb.Append("- none\n");
        foreach (var x in rw) sb.Append($"### {x!["file"]}:{x["line"]} - {x["rule"]}\n```diff\n- {x["before"]}\n+ {x["after"]}\n```\n");
        return sb.ToString();
    }
}
