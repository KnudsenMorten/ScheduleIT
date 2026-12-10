One installer builds the whole ScheduleIT environment in your own Azure subscription. It takes two lines, needs no license to start, and every step is safe to run again.

## Prerequisites

### Azure rights

The person who runs the installer needs, on the subscription:

- **Owner**, or
- **Contributor** and **User Access Administrator**.

The installer gives ScheduleIT's identities their Azure roles, so it needs a role that may grant roles.

### Entra rights

In Microsoft Entra ID, the same person needs:

- **Application Administrator** (or Cloud Application Administrator), for the portal's sign-in app registration;
- **Privileged Role Administrator**, for the Microsoft Graph roles of the job identities;
- or a **Global Administrator**, which covers both.

If a right is missing, the installer stops at that step and names the role that has it.

### Your machine

- PowerShell 7 on Windows. No PowerShell modules: the installer uses REST and .NET only.
- Your browser, to sign in.
- Outbound HTTPS to: invardia.com (the signed release), login.microsoftonline.com, management.azure.com, graph.microsoft.com, your storage account, your Key Vault and your SQL server in Azure, and mcr.microsoft.com (the base images, built in your own registry).

## Install: two lines

Line 1 downloads the installer. Line 2 runs it with your tenant id and subscription id:

```powershell
Invoke-WebRequest https://invardia.com/support/sit/Install-ScheduleIT.ps1 -OutFile Install-ScheduleIT.ps1
pwsh -NoProfile -ExecutionPolicy Bypass -File .\Install-ScheduleIT.ps1 -TenantId <tenant id> -SubscriptionId <subscription id>
```

Every other setting has a default. Add a parameter only when you want something else, for example:

```powershell
pwsh -NoProfile -ExecutionPolicy Bypass -File .\Install-ScheduleIT.ps1 -TenantId <tenant id> -SubscriptionId <subscription id> -Location swedencentral -PortalAdmins admin@contoso.com
```

| Parameter | Default | What it sets |
|---|---|---|
| `-ResourceGroup` | `rg-sit` | The resource group, created when it is not there |
| `-Location` | `westeurope` | The region of the portal, the jobs, storage, registry and Key Vault |
| `-SqlLocation` | the same as `-Location` | The region of the SQL database |
| `-Edition` | `Pro` | `Pro`, `Trial` (Pro with the free 60-day trial license - see [Start a 60-day trial](trial)) or `Community` (free, no license - see [Community edition](community-scripts)) |
| `-UpdateRing` | the ring on record for your tenant, else `3` | Your update ring: 3 gets each release last, 0-2 earlier. Community takes ring 2 or 3 |
| `-PortalAdmins` | you | Who may sign in as SuperAdmin; several as one comma-separated value |
| `-AlertFrom` | none | The shared mailbox ScheduleIT sends alerts from |
| `-AlertTo` | the portal admins | Who gets the alert mails |
| `-MailScopeProbe` | none | One mailbox of your organization that ScheduleIT may not send from; the daily mail check uses it |
| `-WebAppAlwaysOn` | off: on demand | Keep the portal running around the clock; only the first value |
| `-NameToken` | from tenant, subscription and resource group | The token in the globally unique Azure names; only when a name is taken elsewhere in Azure |
| `-InstallName` | generated | The installation's name, kept as a tag on its resources |
| `-WorkFolder` | a folder in your temp folder | Where the verified release is unpacked while the install runs |
| `-InstallsFolder` | a ScheduleIT folder in your local application data | Where the installation's settings are kept between runs |

You can set the alert mailbox, the recipients and the mail check mailbox later in the portal too.

## What the installer does

1. **Signs you in** through your browser, never with a device code.
2. **Takes the signed release** of your update ring: Pro and the trial from Invardia's install package, signed in as you; Community anonymously from Invardia's signed Community channel, as the signed public release. It checks the signature with Invardia's update key built into the installer, then the download's SHA-256 and size. Nothing in the release is used before both checks pass. Since 1.2.37 the installer reads the release in both the current and the coming package layout and unpacks it more strictly: a mixed or broken package is refused in plain words, and no file is unpacked outside its folder.
3. **Checks the regions** before anything is created (below).
4. **Builds the environment** from inside the verified release: the resource group, storage, a container registry, a Key Vault, managed identities, a Log Analytics workspace and a Container Apps environment; Azure SQL with Microsoft Entra sign-in only; the job identities' Microsoft Graph roles; the portal and its sign-in app registration with no secret; ScheduleIT's jobs in Azure, the image patch job included.
5. **Closes what it opened** for the identity that ran it - its install-time Azure roles - and reads each back.
6. **Writes a report** with the addresses, what was created with every right, the result with times, and the next steps. It prints the report's path, also when it stopped.
7. **Ends with the licence state**, read the way the installation itself reads it: "Deployed. Licensed (valid)." when its licence is valid (for example when you run the installer again), "Deployed. Waiting for its licence to be assigned at Invardia." while no licence is assigned yet. A trial waiting for its licence ends with "Deployed. Waiting for its 60-day trial licence from Invardia."; Community, which needs no license, says that its updates come from the signed Community channel.

When Invardia is busy (it answers HTTP 429 or 503), the installer waits the time Invardia names (Retry-After, at most 2 minutes each time, 3 attempts) before it asks you to run the two lines again later.

Your computer reaches the database only during the install: a temporary firewall rule for your one public address is added, and removed at the end of the step, also when the step fails.

### Region check

Before it creates anything, the installer checks:

- that the Azure resource providers ScheduleIT needs are registered in the subscription - one that is not is registered, said and waited for;
- that Azure Container Apps is offered in your region;
- that Azure SQL is available in the database region for your subscription.

A failure stops the install with plain words that name both regions, the setting to change and another region to try. Nothing is created and nothing is moved. An Azure Policy that refuses a resource is named too.

### Names that cannot clash

Names that must be unique across all of Azure - storage, Key Vault, registry and SQL server - carry a 12-character token made from your tenant, subscription and resource group. If a name is still taken, the installer says so and how to choose another token.

### Running the install again

Run the same two lines again after a stop, or to change a setting. Every step is safe to repeat, and your settings are kept between runs. A run without `-Edition` keeps the edition the installation has, and a run without `-UpdateRing` takes the ring Invardia has on record for your tenant, so running the install again never moves an installation to another ring. The install report says where the ring came from. Since 1.2.39 running the installer again no longer stops when your installation already runs a newer version than its ring offers: it says so and goes on. A busy Invardia, or a release it cannot read or that is held, still stops it, in plain words. Some releases bring a new right or job that only the installer can grant; What's new says so when it applies. 1.2.33 is one: run the installer again so the update job gets the read rights of its daily rights check - Reader on ScheduleIT's resource group, and the Microsoft Graph application permissions Application.Read.All and GroupMember.Read.All, which read the whole tenant's app registrations and group memberships - and the status report its read-only database statistics procedure. Until then the check reports what it cannot read as unknown; it never fails a run. Since 1.2.38 that check runs on every update run, every 15 minutes, instead of once a day, with the same read-only rights - no new right. Since 1.2.39 the check stops after 2 minutes at most and keeps the last result, so it never holds up the rest of the update run. On 1.2.33 itself that installer run stopped at "Deploying the security image patch job" (a read-only right was counted as a right on that job); from 1.2.34 it completes. Since 1.2.35, when the installer stops on a right it must not find, it names the exact assignment to remove. Since 1.2.37 the installer also reports, as a warning, any Azure role of ScheduleIT's own identities that its rights list does not name. It never removes such a role. Since 1.2.38 the installer also turns on background statistics updates for the database and reads the setting back; a busy database gives a warning, never a stopped install, and the next installer run sets it. An installation gets this setting with its next installer run; the update job already keeps out-of-date statistics fresh by itself, with the rights it already holds. Since 1.2.39 the installer also sets up one approved database procedure that refreshes the out-of-date statistics of every ScheduleIT table, sampled and bounded in time, and lets only the update job and the command job run it. Until your next installer run the refresh is skipped with one warning; a run never fails for it.

## Who installs

- **You**, signed in through your browser. You become a member of the database's admin group and stay an owner of ScheduleIT's sign-in app.
- **Invardia, for you**, through the Invardia support app of your tenant. The installer accepts only the support app recorded for your environment. Every change it makes is in your audit log; its install-time rights are closed at the end and read back, and it is removed as owner of ScheduleIT's sign-in app. Since 1.2.36 Invardia's own installations are set up and updated the same way, through the support app like a customer's installation: no standing admin identity, one database admin path through the database admin group, and every temporary right opened for a run and closed and read back at its end. The install report is handed to Invardia when the install ends. Only where you gave the support app User Access Administrator at a management group or the tenant root can Invardia add `-SupportGrantsSubscription`: the support app then holds Contributor on the subscription for that one run only, removed at the end (also when the install stops), read back and listed in the install report.

Either way, your own security group is the database's Microsoft Entra administrator.

## After the install: Get Started

1. **The license.** The installation asks Invardia for its license by itself. Once Invardia approves it, the installation gets its license and install key, and its Pro features start; from then on it checks once a day that its license is still the newest. Until then it works with the Community features and the portal says it waits for its license. A trial gets its trial license the same way. A Community installation needs no license and skips this step.
2. **Sign in.** Open the portal address from the report and sign in as a portal admin.
3. **Get Started.** The first item in the menu walks through the rest, one step at a time: administrators (two SuperAdmins), alert mail, your first server, portal availability, rights for jobs in Azure, the license and support access. A step is done when the setting is in place.
4. **Support access.** Choose your support level in the Invardia portal. An installation you install yourself starts at none. See [Support access](security-design-support-access).

While a required step is open, your alert recipients get one reminder mail a day with a button to the step.

### The portal on demand or around the clock

By default the portal runs on demand: it starts when someone opens it - the first page after a quiet period takes some seconds - and costs nothing while nobody uses it. Choose 24x7 in the installer (`-WebAppAlwaysOn`, the first value only) or in the portal under **Settings > Web app**, which decides from then on. A change in the portal takes effect within about 15 minutes.

### Alert mail

ScheduleIT sends its mail from one shared mailbox. An Exchange administrator first limits ScheduleIT's right to send to that one mailbox; ScheduleIT checks that limit every day. Without an alert mailbox, ScheduleIT still runs its checks and reports to Invardia, and Get Started shows alert mail as an open step.

### Customer CA certificate (firewall TLS inspection)

Since 1.2.41, opt-in and off by default. When your firewall inspects TLS, Invardia support sets up your company's CA certificate together with you during onboarding, through the Support app and Set-ScheduleITCustomerTrustCa.ps1 - never self-service. ScheduleIT then trusts your company's root and intermediate CA certificates (public certificates only, never a key) for its own outbound calls.

- **Only with Invardia support:** Set up and changed only by Invardia support together with you (Set-ScheduleITCustomerTrustCa.ps1). There is no switch in ScheduleIT. The setup script checks the file before anything is written - CA certificates only, no key, none expired, no weak key or old signature, at most 10 certificates - and a refusal names the certificate and the reason; then nothing is written. -WhatIf shows the plan first, every step is read back, and only -Remove takes it off.
- **Shown read-only in the portal:** ScheduleIT shows the certificate and its expiry under Settings > Web app, in the card Customer CA certificate (firewall TLS inspection): on or off, each certificate's subject, its SHA-256 thumbprint and when it expires, and its alerts. The card has no switch. Until the update job has checked the certificate, the card says: Not read yet: the update check records it.
- **Mails before it expires:** Customer CA certificate needs attention - Your company's CA certificate for the firewall expires in 30, 14 or 7 days, has expired, is not on every app and job, or cannot be read. Your admins get a mail 30, 14 and 7 days before a certificate expires (*A customer CA certificate in ScheduleIT expires in 30 days or less*, then 14, then 7) and when it has expired (*A customer CA certificate in ScheduleIT has expired*); each says: Get the renewed CA certificate from your firewall team and ask Invardia support to update it in ScheduleIT. A mail also comes when the certificate is not on every part (*The customer CA certificate is not on every part of ScheduleIT*) or when part of the stored file cannot be used (*Part of the customer CA certificate in ScheduleIT cannot be used*).
- **A mail when it cannot be read:** your admins get one mail each time this starts, *The customer CA certificate in ScheduleIT cannot be read*: ScheduleIT could not read your company's CA certificate on its last check, so it kept the current setup unchanged. Ask Invardia support to check it.
- **Kept on image updates and installer runs:** Image updates keep the certificate: it lives outside the image. Running the installer again keeps it too, and neither ever takes it off; only Invardia support removes it, together with you.
- **Switched off through support, or deleted by hand:** Invardia support switches it off together with you (Set-ScheduleITCustomerTrustCa.ps1 -Remove): the setup script takes the certificate off every app and job, marks the removal in your installation's Key Vault and removes the Key Vault reads, and ScheduleIT then shows the certificate as off. Since 1.2.42, if the secret customer-trust-ca is deleted from the Key Vault outside the setup script, ScheduleIT's update check also takes the certificate off every app and job that still carries it, so they keep starting; it removes no right. Until no app or job carries it any more and no Key Vault read right for it is left, ScheduleIT shows the certificate as cannot be read and your admins get the mail *The customer CA certificate in ScheduleIT cannot be read*: ask Invardia support to finish the removal with you.
- **One Key Vault read, on one secret, only while it is set:** the certificate file is kept as one secret, customer-trust-ca, in your installation's own Key Vault. Each ScheduleIT job that reads it holds one right for it - Key Vault Secrets User on that one secret, never on the vault - and only while the certificate is set: the setup script grants it, and -Remove takes it off again. The portal holds no Key Vault right; the update job gives it the checked certificate. Invardia sees only the certificates' SHA-256 thumbprints and expiry dates in the health report, never the certificate file.
- **Hosts your firewall must not decrypt:** Your company's CA certificate is set up in ScheduleIT, so your firewall may inspect ScheduleIT's own traffic. These hosts must still be allowed outbound and must NOT be decrypted (inspected): Azure platform traffic (image pulls and builds) and Microsoft sign-in. That is `mcr.microsoft.com` and `*.data.mcr.microsoft.com`, your installation's own container registry and its regional data endpoint, `api.nuget.org` for image builds, the image build agents' Azure service tags AzureKeyVault, Storage, EventHub, AzureActiveDirectory and AzureMonitor (ports 443 and 12000), and `login.microsoftonline.com`. Every other ScheduleIT host must still be allowed outbound (it may be inspected): from your installation's Azure Container Apps environment: invardia.com, your storage account's blob, table and queue endpoints, your Key Vault, your SQL server, graph.microsoft.com, management.azure.com. The setup script prints both lists.
- **Windows servers:** the on-site agent uses the Windows certificate store. It only checks that the certificate is in the computer's trusted root store and says so; you import it there.

## Remove it

ScheduleIT lives in its own resource group. To remove it:

1. Remove each server in the portal (**Servers**).
2. Delete the resource group. The Key Vault stays soft-deleted for 90 days.
3. Delete the app registration ScheduleIT created for the portal's sign-in.
4. Remove the Microsoft Graph role assignments from the job identities, if any are left.
