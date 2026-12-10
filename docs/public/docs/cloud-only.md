Many scheduled jobs never touch a local disk or an on-premises system: they read Microsoft Graph, check Intune, report on Azure or send a mail. Those jobs need no server. ScheduleIT runs fully in Azure, and servers are optional.

## What runs in Azure

Everything ScheduleIT needs to run lives in your Azure subscription, with no server and no virtual machine of your own:

- the portal, in Azure Container Apps;
- the database, in Azure SQL;
- the update job, the alert job, the command job, the image patch job and the support job, as Azure Container Apps jobs;
- the package runners that run your jobs in Azure (Pro).

None of these needs an enrolled server, and none of them runs on one.

## Jobs in Azure

A job in Azure runs an approved script package on a shared runner for its rights profile: no rights, Microsoft Graph read, Intune read, Azure read, or mail from one mailbox. Each runner has its own managed identity with only the rights of its profile, and the package runs as an unprivileged user that cannot use that identity. See [Where jobs run](features-where-jobs-run#in-azure-pro).

Jobs in Azure run without any server. They use every schedule type, run now and stop, run options and alerts, and their runs are in the same history as server runs. They are not counted against the server limit of your edition.

Jobs in Azure are a Pro feature. In the Community edition, jobs run on your own Windows servers.

## When you need a server

Enroll a Windows server only for work that needs one:

- a local disk or a file share;
- Active Directory, through a group managed service account;
- an on-premises system that Azure cannot reach;
- a program or script type that runs only on Windows.

A server joins with its own Azure VM or Azure Arc managed identity, and connects out only. See [Where jobs run](features-where-jobs-run#on-your-windows-servers).

## Good to know

Get Started lists **your first server** as one of its steps. If you run only in Azure, some setup steps and health checks in this version can still show a missing server. If one stays open on an installation without servers, Invardia support helps you.
