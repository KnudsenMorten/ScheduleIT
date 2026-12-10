A script that anyone can edit is a script nobody can trust. Script packages are a Pro feature: a package is a versioned script or library that ScheduleIT checks, a second administrator approves, and jobs run exactly as approved.

## Create a package

On the **Packages** page you can:

- write a script in the portal;
- upload one script file (the portal writes the manifest);
- upload a whole package as a .zip;
- convert an existing script into a draft package, with what blocks it, the settings it should ask for and where it should run;
- or deliver packages from your own private GitHub repository, where developers work in branches and pull requests.

A package is managed in exactly one place - the portal, your GitHub repository, or ScheduleIT for a managed package - and a version from anywhere else is refused, so two copies can never drift apart.

### From GitHub

- Each pull request builds the changed packages and reports a broken one before the merge.
- A merge delivers them, and each becomes a new version that is checked and waits for approval.
- No secret is stored anywhere: GitHub signs in only from the repository's protected main-branch environment, and it can only drop a package into an inbox.
- The repository carries a guide for AI coding assistants with the package rules and every function a package may call.

## Automatic checks

Every saved version is checked within seconds: no PowerShell modules, no Windows PowerShell 5.1, no code built at run time, no hardcoded secrets, and the naming standard. Findings are shown line by line.

A saved version never changes. An edit is a new version. You can compare any two versions line by line, browse every file of a version, see what changed that matters for security, and see which jobs use a package.

## Two-person approval

- A second SuperAdmin approves a version, signed in with multifactor authentication. The approval is bound to that exact version's hash. The database itself refuses an approval by the person who saved the version, unless single-admin mode is on, and then every such approval is marked.
- Before approving, the dialog shows which jobs will run the version, which values it still needs, and every warning of the check, each with a tick box. Every warning must be ticked off, and the ticks are recorded with the approval.
- Approvals are never changed or deleted. Revoking or withdrawing a version takes it off every server at once.
- The **Developer** role saves versions but never approves.

## Try it before it runs

- **Dry run:** shows what a package would change before it really runs.
- **Test run:** the author may run a checked, unapproved version once, in Azure with no rights, once the rights profile without rights is set up for your installation.

## Settings and shared values

A package declares the values it needs, and you fill them in on the Packages page as a form: text, numbers, yes or no, lists, choices, a value from a shared list, connections, or a reference to a Key Vault secret. The secret itself is never stored - the job reads it when it runs. Customer values are entered once and shared by every package that uses them.

A version that still needs a value is shown as **Needs input** and never runs. Servers keep running the newest version that is ready. Every change to a value is kept.

## Libraries and the function library

- Approving a job also approves the library versions it uses at that moment, and a run uses no other. A new library version reaches a job only when the job is approved again, and the approval dialog says so.
- **Help > Function library** lists the functions a script can call, with parameters and an example to copy, plus the functions of every approved library package.

## Accepted findings

A known finding that a job keeps reporting can be accepted for that job, with who, why and until when. It is then logged as accepted instead of mailed every day, and comes back for review when the time is up.

## Isolation

Package code runs in PowerShell's ConstrainedLanguage mode; the shared functions it calls do the .NET work. Only ScheduleIT's own managed libraries run in full mode. In Azure a package runs as a separate, unprivileged user with nothing in its environment, so it can never use the runner's own identity. Every deploy and every security image update proves that in the real image before a package job moves to it.

Each run checks the package again, every file against its approved hash.
