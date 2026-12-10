Every part of ScheduleIT signs in as its own identity. None of them has a password or a client secret, and each holds only the rights its work needs, on the narrowest scope that works. Each one also has its own user in the database, made from its Entra identity, with its own database role.

## Runtime identities

| Identity | What it does | Its rights, in plain words |
|---|---|---|
| **The portal** | The web portal people sign in to | Reads the job list, runs, servers and logs. Writes commands, roles, servers and audit rows. Puts "run" and "stop" requests on one queue. No Microsoft Graph permission, and no right on its own web app. |
| **The update job** | Applies signed releases, keeps servers' access in step, keeps the database audit and run limits, applies the portal availability setting, gets the license | Writes releases into your own storage (never deletes them). Gives a newly enrolled server its storage access - an Azure condition lets it grant only those two data roles, only to service identities, never to itself. Reads and stores only its own three secrets in your Key Vault: the license, the install key and the license request token. Container Apps Contributor on the portal app only. A custom role on the SQL server for the audit setting only - never the firewall or the sign-in settings. Its own jobs' run limits. A send-only right on the package runners' queues and the image patch queue. Since 1.2.33, for the daily check of ScheduleIT's own rights only: Reader on ScheduleIT's resource group, and the Microsoft Graph application permissions Application.Read.All and GroupMember.Read.All - read only, but TENANT-WIDE: they read every app registration and every group membership in your tenant. They are granted at the next installer run. |
| **The alert job** | Sends the alert mails, the daily checks and the health report to Invardia | Reads the job data and writes alerts. Sends mail only from the one alert mailbox, limited by Exchange RBAC for Applications. Reads the install key for the health report. |
| **The command job** | Carries out run now and stop for jobs in Azure, collects package deliveries, answers people searches | Starts and stops ScheduleIT's jobs in Azure. Sends work to the package runners' queues. With the directory read permission for people search (User.ReadBasic.All: id, name and address only), it looks up people by name; without it, the people ScheduleIT knows still work. |
| **The image patch job** | Applies security image updates inside your installation | Builds images in your own registry and swaps the image of ScheduleIT's own jobs and portal - never the support job. Container Apps Jobs Contributor on its own job only, used only to update its own image after the signed release is verified. Takes its wake-up off its own queue. In the database it may only add rows to the Security release timeline. No Key Vault, Microsoft Graph or storage data right. |
| **The support job** | Opens and closes a support session you allow | Runs only ScheduleIT's signed support procedures in the database. Reads its own queue. No Key Vault, Microsoft Graph or control-plane right. |
| **The package runners (Pro)** | Run approved packages in Azure, one per rights profile | Only the rights of their profile: none; Microsoft Graph read (users, group members, devices, organization); Intune read; Reader on the resource groups you choose; or mail from one mailbox you choose. The package itself runs as an unprivileged user that cannot use the runner's identity. |
| **Each server** | Runs the agent and the jobs on that server | Its own Azure VM or Azure Arc managed identity. Writes its own run logs and results, reads releases and its configuration. Cannot change releases or configuration. |

Every identity's right is granted from one rights list that ships with each release, and read back after it is granted. A new right is added to that list first.

## Your own accounts

| Account | What it needs, and for how long |
|---|---|
| **The person who installs** | Owner of the subscription, or Contributor and User Access Administrator; in Microsoft Entra ID an Application Administrator and a Privileged Role Administrator (or a Global Administrator). The install's own Azure roles on the vault and the release storage are recorded before they are made, removed at the end of the install, and read back. See [Setup](setup#prerequisites). |
| **The SQL admin group** | Your own security group is the database's Microsoft Entra administrator - never a person or the Invardia support app. The person who installs through the browser becomes a member. |
| **Group managed service accounts** | Jobs on a server can run as a gMSA for Active Directory work. The server checks the account before a job may use it; ScheduleIT never grants "Log on as a batch job" itself. |
| **The alert mailbox** | A shared mailbox that ScheduleIT sends from. An Exchange administrator limits ScheduleIT's mail right to it. |

## The Invardia support app

The Invardia support app holds read access to the database and a send right on one support queue, at the level you choose. It gets admin rights only during a support session you allow, for at most 8 hours. See [Support access](security-design-support-access).

## The sign-in app

The portal's sign-in app registration is single tenant and has no secret. After the install, its owner is the update job's identity. When Invardia installs for you, the support app is removed as owner of the app registration and of the enterprise app, and both are read back. When you install yourself, you stay an owner.

## Connecting the same way everywhere

Every part and every job connects the same way: a managed identity, or a certificate, over REST and .NET. No passwords, no secrets in scripts, and no PowerShell modules. The one place the Azure CLI runs is the **Azure CLI** task type you choose for your own job, signed in as the server's own identity.
