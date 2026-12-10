An update channel is a path straight into every installation, so it must only ever carry what Invardia signed. ScheduleIT takes a release only when its signature, its hash and its order check out, and applies security image updates inside your own installation without stopping a running job.

## How an update reaches you

1. Invardia signs each release for each update ring.
2. Your installation's update job asks Invardia for the newest release of its ring, every 15 minutes, with its own install key. Since 1.2.38, when Invardia answers that it is busy, the update job waits and tries again - at most three attempts and one bounded wait per run - on every call it makes to Invardia: the release check, the release package and the license. If Invardia stays busy, the run reports that it is waiting and the next run tries again; it never fails for it. Since 1.2.39, when Invardia stays busy for more than 2 hours in a row (8 update runs), the update job raises an alert line; the run itself is still not failed.
3. It checks the release's signature against Invardia's update key, which is built into ScheduleIT, then the archive's SHA-256 and size.
4. It checks the order: the release must be newer than the one it applied. An older or replayed release is refused. A rollback is a new signed release that names an older version. Since 1.2.36 an older version is installed only when Invardia's signed release is marked as a rollback. Without that mark it is refused, recorded in the audit trail, and the update run fails - never a quiet step back. A version that cannot be compared with the installed one is refused the same way. A marked rollback is named as one in the audit trail and the update log. Since 1.2.37 such a refusal no longer fails the update run: when the offered version is lower than the one you run and is not marked as a rollback - or its version cannot be read, or a ring change would step it back - your installation stays where it is and reports it. The update run succeeds, the status report names the offered version as available, and the audit trail records the refusal once per offered version.
5. It applies the release. ScheduleIT's jobs in Azure and the agents on your servers check the signature again before they take their part. Since 1.2.37 every part that reads a release package - the update job, the cloud jobs, the server agents, the security image update job and the installers - reads it in both the current and the coming plain-folder layout, decided by what the signed package holds and only after the signature check. A mixed or broken package is refused in plain words, and no file is unpacked outside its folder.

A Community installation asks Invardia's signed Community channel instead, anonymously: no install key, no license and no tenant id. Its releases are checked the same way. The installer, the server installer and the update job build the Community parts from Invardia's signed public release only after these checks.

After an update, the portal says what changed, and **Help > What's new** lists every release.

## Update rings

| Ring | Who |
|---|---|
| 0, 1 and 2 | Installations that take each release earlier |
| 3 | Installations that take each release last (the default) |

You choose the ring at install with `-UpdateRing`. Without it the installer takes the ring Invardia has on record for your tenant, and ring 3 only when nothing is on record, so running the installer again never moves an installation to another ring. A Community installation takes ring 2 or 3. After that, Invardia's record of your installation decides the ring; if Invardia has no ring on record, your installation keeps its own. The portal header shows the ring in use. A release reaches the earlier rings first; Invardia releases it to rings 2 and 3 once the earlier rings run it.

## Security image updates

ScheduleIT runs on Microsoft's .NET base images. When Microsoft patches a base image, Invardia releases a security image update on your ring. Since 1.2.37 every security image update is named by Microsoft's image, its .NET version and Microsoft's release date - for example Microsoft's dotnet/sdk:10.0-noble with .NET 10.0.16, released 2026-12-08 - in What's new, the release notes, the update job's lines, the audit trail and the Security page; never by a ScheduleIT version number.

- Your update job wakes your installation's own image patch job with the signed update.
- The image patch job checks Invardia's signature first, and acts only on a signed update newer than the last one it applied.
- It first brings its own image to the signed release, built in your own registry. It then reads its own job definition back - its trigger, identity and time limit - and if anything other than the image changed, it puts the definition back as it was and says so. The previous image stays in your registry as a fallback. For this it holds one more right, on its own job only. Since 1.2.37 it does so by changing only the image of its own job, the same small change it makes to your other jobs, so it needs no further right; a change that does not read back is put back. In the same change it restores the 7-day run limit of the jobs it updates, with no automatic retry.
- It rebuilds ScheduleIT's images in your own registry on exactly the base images the update names, plus the newest Ubuntu security updates. The application inside is the same tested release.
- Since 1.2.33 every job image ScheduleIT builds - at install, at a release and in the image patch job's own rebuild - takes Ubuntu's latest security updates during the build, and the image is checked to start. The portal image is a minimal Microsoft image without a package manager and is built as before. Since 1.2.40 the security image update job waits for the registry's OS check of each image until the check ends. A check still running is decided on the job's next check, at most three times; then it is reported as an error. An image whose Microsoft base moved goes ahead meanwhile; only the image whose check is still running waits. Your installation gets this with its next security image update or installer run.
- It swaps only the image. A running job keeps its image and is never stopped.
- It proves the portal and the next runs of ScheduleIT's own jobs on the new image. If they do not prove it, it puts the previous images back and says so.
- After a proven update only the images in use stay in your registry. Before it deletes anything it says, per repository, how many images there are, how many stay and how many go.
- Since 1.2.33, after every build only the images that run and the new one stay in your registry; older images are deleted and the registry is read back. Nothing is deleted while a security image update is still being proven, and an image younger than a day is never deleted. Since 1.2.35 the clean-up also runs when exactly one image is to be deleted, and its report counts the images kept because they are less than a day old. Since 1.2.36 the clean-up reads every list safely, also when there is exactly one image, tag or reference, and the whole clean-up is tested end to end under strict checks. Since 1.2.38 the clean-up also removes an old image that is locked: it unlocks it first, only in ScheduleIT's own repositories, and never an image that runs or is kept. Its report says, per repository, how many images it found, kept and deleted.
- Once a day the update job proves the Microsoft base image of every part by comparing the image's layers with Microsoft's, also for images built before 1.2.33, without a rebuild and without a new right. The status report names it.
- Every step is in the audit trail and on the **Security > Release timeline** page.

The support job is never changed by an image update; its image moves with the next install run.

Every change ScheduleIT makes to its own jobs and the portal in Azure Container Apps - deploys, the update job and the image patch job - uses Azure's API version 2025-01-01, which keeps the managed identity of a queue trigger. A change at an older version is refused before it is sent, and a deploy reads each queue trigger back. Since 1.2.31 the image patch job also brings its own image to the signed release with each security image update; before that, it got such a fix only when the installer ran again.

## Update now and forced updates

- **Update now:** Invardia can ask your installation to look for its release at once, instead of at the next check.
- **Forced update:** for an urgent fix, Invardia can force the update of your ring. A forced update never installs over a running job: it stops the running runs of your jobs in Azure, checks that they stopped, and tries again on the next check if one still runs - at most 4 times. Jobs on your servers are never touched. It never installs anything outside your ring. Since 1.2.38 a run stopped by a forced update is reported as cancelled - a warning, not a failure.
- The result - updated, or not updated and why - is reported to Invardia.

## Server agents

The agent on each server updates itself from a signed package: it checks the signature and the SHA-256, refuses an older package, and never updates itself across a major version. A new server's installer checks the same signature.

## Running the installer again

Some releases bring a new right or a new job, which only the installer can grant. The release notes and **What's new** say so when it applies. Run the same two install lines again: every step is safe to repeat. See [Setup](setup#running-the-install-again).

## Customer CA certificate (firewall TLS inspection)

When Invardia support has set up your company's CA certificate for a firewall that inspects TLS (since 1.2.41), image updates keep the certificate: it lives outside the image. The security image update job, the update job and a run of the installer keep it on every part they change and never take it off; when ScheduleIT cannot read it, it keeps the current setup unchanged and mails your admins. Only Invardia support removes it, together with you; that removal is marked in your installation's Key Vault, so ScheduleIT shows the certificate as off. Since 1.2.42, if the secret is deleted from the Key Vault outside the setup script, the update check takes the certificate off every part that still carries it, so they keep starting, and removes no right; it shows the certificate as cannot be read until no part carries it and no Key Vault read right for it is left. See [Setup](setup#customer-ca-certificate-firewall-tls-inspection).

## The license

- The license is a signed document. ScheduleIT checks Invardia's signature before it reads anything in it, against a list of licensing keys built into the product, separate from the update key.
- A license works only in the tenant it names; ScheduleIT compares it with the real tenant of its own sign-in.
- A Pro installation gets its license by itself once Invardia approves it, and stores it in your own Key Vault. Nothing is pasted.
- A renewed, re-issued or upgraded license is picked up by itself: the update job asks again when Invardia has replaced the license, in the last 30 days before it ends and during its grace period. It checks the new license exactly like the first one and keeps its install key. Since 1.2.39 a stored time to try the license or its renewal again is never more than 24 hours ahead, and the capped time is saved, so a license check never waits longer than a day.
- Once a day an installation with a license asks Invardia, with proof that it holds the license, whether it is still the newest. When it is, nothing is stored and only the time of the check is recorded; a replaced license is picked up within a day.
- After a license ends, Pro keeps working through a grace period of 30 days, unless the license names another period. After that the installation works with the Community features, and nothing that runs is stopped.
- A passing error while reading the license never turns a Pro installation into Community: the last known state stays.

See [Platform and editions](features-platform#license).
