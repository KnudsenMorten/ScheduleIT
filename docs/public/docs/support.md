How to get help with ScheduleIT: start with what the portal already tells you, then open a ticket with Invardia.

## Help in the portal

- **The run log:** every run's log is in the portal (**History**, open the run). It shows what each task reported, and why a task was refused or stopped.
- **Run problem codes:** every run problem has a code with a plain explanation and the steps to take. See [Reference](reference#run-problem-codes).
- **Health:** every setup check with its state and how to fix it - the same checks Invardia support sees.
- **The audit trail:** every change, with who, when and from where (SuperAdmins, **Security > Audit**).
- **Help:** a guide to every page, a glossary, these docs, the function library and What's new.

## Invardia support

Support for ScheduleIT comes from Invardia. Every ticket has a number and one owner at Invardia, and is updated by mail and in the customer portal until it is solved. [How support works](https://invardia.com/support/how-it-works/) describes the priorities, escalation and response targets.

Open a ticket in one of two ways:

- **Mail** [support@invardia.com](mailto:support@invardia.com). Each mail opens one ticket, so send one mail per issue.
- **Portal:** sign in at [portal.invardia.com](https://portal.invardia.com) and open **Support**.

## Questions and licenses

For questions about ScheduleIT or a license, mail [info@invardia.com](mailto:info@invardia.com).

## What Invardia already sees

ScheduleIT sends Invardia an hourly health report, a short record of every job run and its setup checks, so support often sees a failing or stuck job before you write. Failed runs that are ScheduleIT's own fault reach the ScheduleIT team by themselves. Since 1.2.37 the health report also names a version that Invardia's channel offered lower than the one you run without marking it as a rollback: your installation stays where it is, and its update run no longer fails for it. Since 1.2.38 a run that fails because of Azure's own servers is named as an Azure platform error, not as a fault of your job; a run stopped by a forced update is reported as cancelled, not failed; and each run report carries a short detail of the error, with secrets masked. Since 1.2.39 a run is named as an Azure platform error only from the errors of ScheduleIT's own calls to Azure, never from a line your job printed.

## What to include

A ticket is solved fastest when it carries:

1. The run problem code, for example `sit-run-0001`, or the error code the portal showed with a refusal.
2. The job's name, what you did, what you expected and what happened.
3. A screenshot of the page, with personal data hidden.

Never send passwords, secrets or keys in a ticket.

## When support needs to look inside

Invardia's support app holds no standing admin right in your installation. At the level you choose in the Invardia portal it may read ScheduleIT's data, and it gets admin rights only for a support session you allow, for at most 8 hours. Since 1.2.36, in such a session, support may also change four settings for you - a job group's alert level, maintenance windows, holiday calendars and the number format - only within your support level, with a ticket and a reason, and every change is in your audit trail. See [Support access](security-design-support-access#settings-support-may-change).

## Customer CA certificate (firewall TLS inspection)

Since 1.2.41, when your firewall inspects TLS, Invardia support sets up your company's CA certificate together with you during onboarding, through the Support app and Set-ScheduleITCustomerTrustCa.ps1 - never self-service; there is no switch in ScheduleIT. Ask Invardia support to update it when your firewall team renews it - your admins get a mail 30, 14 and 7 days before it expires and when it has expired - and to check it when the mail *The customer CA certificate in ScheduleIT cannot be read* comes. See [Setup](setup#customer-ca-certificate-firewall-tls-inspection).
