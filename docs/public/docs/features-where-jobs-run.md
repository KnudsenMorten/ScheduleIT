Some work needs a server: a local disk, Active Directory, an on-premises system. Other work only talks to Microsoft 365, Azure or an API and needs no server at all. ScheduleIT runs each job where it belongs.

## On your Windows servers

A small agent runs on each server you enroll. It reads the job list, keeps the server's Windows Task Scheduler entries in step with it, starts and stops runs when asked, and sends each run's log and result. Task Scheduler is only the timer.

- **Run types:** PowerShell 7, Windows PowerShell 5.1, Python, Azure CLI (signed in as the server's own identity), batch files and programs.
- **Run as:** the system account, or a group managed service account (gMSA) for work in Active Directory. No password is stored for either.
- **Time limit:** a run that passes its time limit is stopped together with every process it started.
- **Only approved scripts:** a task runs a script only from the folders the server allows, and only while the script matches its approved fingerprint. See [Approval and audit](security-design-approval-audit).
- **Outbound only:** the agent connects out to your Azure resources. Nothing connects in to the server.

### Add a server

1. In the portal, open **Servers** and choose **Add server**. The portal shows a one-time code and the install command, with a Copy button.
2. On the server, run the command. The server proves who it is with its own Azure VM or Azure Arc managed identity - no password.
3. The server appears in the portal and starts reporting.

If the proof is refused, the portal says what to check next, and the reason is kept in the audit trail. You can pause a server (every schedule and run now on it stops, nothing is deleted), resume it or remove it. Agents update themselves from a signed package.

### Run-as accounts

Each server has its own page with its run-as accounts, script folders and jobs. To add a gMSA, the page shows the exact steps for the domain controller and the server. The server then checks the account (password retrieval and "Log on as a batch job") before any job may use it. ScheduleIT never grants that right itself.

## In Azure (Pro)

A job can run an approved script package in Azure instead of on a server. It runs in a shared runner for its **rights profile**, set up once for your installation:

| Rights profile | What the package may do |
|---|---|
| None | No rights to Microsoft Graph, Azure or Exchange |
| Microsoft Graph read | Read users, group members, devices and the organization |
| Intune read | Read Intune devices, configuration, apps and service settings |
| Azure read | Read the Azure resource groups you choose |
| Mail from one mailbox | Send mail from the one mailbox you choose |

The profiles start read-only and are shown in plain words, with an estimate of the monthly runs and minutes. The approval screen shows what a package will run with.

- The package runs as a separate, unprivileged user with nothing in its environment, so it can never use the runner's own identity.
- Run now and Stop from the portal act within about a minute.
- Every schedule type works for jobs in Azure, and run options reach the package.
- Every run records the ScheduleIT version that ran it, as runs on your servers do.
- Jobs in Azure are not counted against the server limit of your edition.

## Start a job from another system

ScheduleIT offers no app-only entry point for other systems. The unused remote trigger - its addresses, its setting and its sign-in role - was removed in 1.2.31. The portal accepts only a person's sign-in and a server's one-time enrollment, so a job starts on its schedule, or when a signed-in person starts it from the portal or with ScheduleIT.ps1. A replacement based on a queue comes only after its own security review.
