// Get Started (framework WIZARD-1 + PENDING-1; Invardia approved the ScheduleIT step list 2026-12-04; 1.2.19).
// The ONE list of setup steps the portal's Get Started page shows, and whether each is done - computed from the data on
// every read, never a stored tick. Pure: Program.cs (GET /api/getstarted) reads the facts and passes them in.
//  * Each step that can be changed writes through the SAME save as its normal page (Save below names the endpoint; the
//    test web/tests/GetStartedTests.cs proves the page and the wizard call the same one). A step with Save "" is read-only.
//  * The menu badge is the count of REQUIRED steps that are not done (OpenRequired).
public static class GetStarted {
    /// What the steps are computed from. Null = not known to the portal (shown as "not known yet", never as done).
    public sealed record Facts(
        int SuperAdmins,                // people with the SuperAdmin role (table roles)
        bool SingleAdmin,               // one-person package approval switched on (config packages-single-admin)
        string? MailSenderState,        // the health check's alert-sender state: ok | unknown | missing; null = not checked yet
        string? MailSenderDetail,
        int ActiveServers,              // servers that take jobs (the same list commands are routed to)
        int RunnersDeployed,            // rights profiles whose shared Azure runner is set up
        bool? AlwaysOn,                 // the portal's availability as CHOSEN (sit.settings): false = on demand, true = 24x7; null = nobody chose yet
        Edition.State Edition,
        string? SupportLevel,           // none | read | troubleshoot | setup (releases/support-state.json, the updater); null = not known
        string? SupportUntil = null,    // a support session is open (until when); null = none
        string? MailProbe = null);      // the mail check mailbox (sit.settings MailScopeProbe); null / "" = not set

    /// One step. Done: true / false, or null when the portal cannot tell (shown, never counted as done).
    public sealed record Step(string Key, string Title, string Sentence, bool Required, bool? Done, string State, string Save);

    // the steps in order: key, title, the one sentence, and the save it shares with its normal page ("" = read-only)
    public static readonly IReadOnlyList<(string Key, string Title, string Sentence, string Save)> Plan = [
        ("admins", "Administrators", "Give at least two people the SuperAdmin role: a second person approves script packages, and nobody is locked out when one person is away.", "/api/roles"),
        ("alerts", "Alerts", "ScheduleIT mails an alert when a job fails or is late. Choose the mailbox it sends from and who gets the alerts, and who else hears about each group of jobs.", "/api/settings/alerts"),
        ("mailprobe", "Mail check mailbox", "Name one mailbox of your organisation that ScheduleIT may NOT send from: the mail check tries it to prove ScheduleIT can send only from its own mailbox.", "/api/settings/mailprobe"),
        ("server", "Your first server", "Install the ScheduleIT agent on a Windows server so that jobs can run there. Jobs that run only in Azure do not need a server.", "/api/hosts"),
        ("availability", "Portal availability", "Choose whether this portal starts when someone opens it (on demand) or runs all the time (24x7).", "/api/settings/webapp"),
        ("profiles", "Rights for Azure jobs", "A job that runs in Azure uses a rights profile that decides what it may reach. See which profiles are set up for you.", ""),
        ("licence", "Licence", "Your edition and how long the licence is valid. Invardia assigns the licence, and it arrives by itself.", ""),
        ("support", "Support access", "How much Invardia's support may do in your installation, and where you change it.", ""),
    ];

    public static bool AdminsDone(Facts f) => f.SuperAdmins >= 2 || (f.SuperAdmins >= 1 && f.SingleAdmin);
    /// A sender mailbox is set (ok = alerts were sent; unknown = set, nothing sent yet). Missing or not checked = open.
    public static bool? AlertsDone(Facts f) => f.MailSenderState switch { null => null, "ok" or "unknown" => true, _ => false };
    /// The first server is required unless the install has a shared Azure runner (an Azure-only install may skip it).
    public static bool ServerRequired(Facts f) => f.RunnersDeployed == 0;
    public static bool LicenceDone(Edition.State e) => e.Known && !e.Waiting && !e.Unreadable && !e.Lapsed;

    public static List<Step> Steps(Facts f) {
        var p = Plan.ToDictionary(x => x.Key);
        Step S(string k, bool req, bool? done, string state) => new(k, p[k].Title, p[k].Sentence, req, done, state, p[k].Save);
        var e = f.Edition;
        return [
            S("admins", true, AdminsDone(f), $"{f.SuperAdmins} {(f.SuperAdmins == 1 ? "person has" : "people have")} the SuperAdmin role{(f.SingleAdmin ? "; one-person approval is switched on" : "")}"),
            S("alerts", true, AlertsDone(f), f.MailSenderState switch {
                null => "Not checked yet: the health check looks every few minutes",
                "ok" => $"Alerts are sent ({f.MailSenderDetail})",
                "unknown" => "A sender mailbox is set; no alert has been needed yet",
                _ => $"Alerts cannot be sent: {f.MailSenderDetail}" }),
            S("mailprobe", false, !string.IsNullOrWhiteSpace(f.MailProbe), string.IsNullOrWhiteSpace(f.MailProbe)
                ? "Not set: the mail check cannot prove that ScheduleIT sends only from its own mailbox, and a new sender cannot be saved"
                : $"Set: {f.MailProbe}"),
            S("server", ServerRequired(f), f.ActiveServers >= 1, f.ActiveServers switch {
                0 => ServerRequired(f) ? "No server is active yet" : "No server yet - your jobs can run in Azure",
                1 => "1 server is active",
                var n => $"{n} servers are active" }),
            S("availability", false, f.AlwaysOn is not null, f.AlwaysOn switch { null => "Not chosen yet: on demand, the default - done once someone saves a choice", true => "24x7", false => "On demand" }),
            S("profiles", false, f.RunnersDeployed > 0, f.RunnersDeployed switch {
                0 => "None set up yet: jobs run on your servers",
                1 => "1 profile is set up",
                var n => $"{n} profiles are set up" }),
            S("licence", false, LicenceDone(e),
                !e.Known ? "Not known yet" : e.Waiting ? "Pro, waiting for its licence" : e.Unreadable ? "The licence could not be read"
                : e.Pro ? $"Pro{(e.InGrace ? ", in grace" : "")}, valid to {e.ValidTo}" : e.Lapsed ? "Community: the Pro licence has ended" : "Community: no licence needed"),
            S("support", false, f.SupportLevel is null ? null : true, f.SupportLevel switch {
                null => "Not known yet: ScheduleIT reports it once Invardia has answered",
                "none" => "None: Invardia's support has no access",
                "read" => "Read: Invardia's support may read",
                "troubleshoot" => "Troubleshoot: Invardia's support may read, and act during a support session you allow",
                "setup" => "Setup: Invardia's support may also set things up during a support session you allow",
                var x => x } + (f.SupportUntil is null ? "" : $"; a support session is open{(f.SupportUntil == "" ? "" : $" until {f.SupportUntil}")}")),
        ];
    }

    /// The menu badge (PENDING-1): required steps that are not done. A step the portal cannot tell counts as open.
    public static int OpenRequired(IEnumerable<Step> steps) => steps.Count(s => s.Required && s.Done != true);
}
