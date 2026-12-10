The portal is the one door to every job. ScheduleIT uses Microsoft's sign-in and Microsoft's token library for that door, and its own roles behind it.

## Microsoft's built-in sign-in

The portal runs in Azure Container Apps with Microsoft's built-in sign-in for Microsoft Entra ID in front. A request without a valid sign-in never reaches ScheduleIT's code. The portal's app registration is single tenant and has no client secret.

## Every token checked again

Behind the built-in sign-in, ScheduleIT checks every token again with Microsoft's own token library, the same way as Invardia's other products: a signed token, a key Microsoft Entra ID publishes, your tenant, ScheduleIT's own app, and an expiry. The header the platform adds is never trusted on its own. A refused token never gets an error text back; the reason is written to the portal's log.

A server's proof of identity, when it is added, is checked with the same library: a token of your tenant, for an application, never for a person.

## What each person may do

| Role | What it allows |
|---|---|
| **Reader** | Sees jobs, runs, servers and packages. Not the audit trail. |
| **Operator** | Also runs, stops and changes jobs. |
| **Developer** (Pro) | Saves package versions. Never approves. |
| **SuperAdmin** | Also manages servers, users and settings, approves packages, removes jobs, and sees the audit trail. |

A SuperAdmin gives roles on the **Users** page. Type part of a name or address and pick the person, or type the sign-in address of someone new. You cannot remove your own SuperAdmin role.

Approving a package version needs a sign-in with multifactor authentication.

## People kept by their Entra object id

ScheduleIT keeps each person's role under the person's Microsoft Entra object id, which never changes, instead of the sign-in address, which can be renamed or given to someone else. The address is still shown.

- When you add a person, ScheduleIT first asks your directory who holds the address, so an old address never gives someone else a role.
- Someone added by an address ScheduleIT does not know yet shows as "not signed in yet" until the first sign-in, and is then moved to the object id. The move is in the audit trail.
- The Users list shows every entry. Two entries with the same address are marked "duplicate", and each can be removed on its own.

## Finding people

The portal searches ScheduleIT's own list of people. A name it does not know yet is looked up in your directory by a background job and appears in about a minute; the portal itself never calls your directory. The lookup needs the basic-profile read permission for that job. Without it, the picker says so, and people ScheduleIT knows or a typed sign-in address still work.

## The command line and developers

- The `scheduleit` admin commands sign in as you and need a ScheduleIT role.
- `scheduleit package push` signs a developer in through the browser, never with a device code.
