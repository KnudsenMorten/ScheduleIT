# ScheduleIT cloud job image (sit-jobs). Framework IMAGE-PATCH-1: PowerShell job images build FROM
# mcr.microsoft.com/dotnet/sdk:10.0-noble BY DIGEST (ships PowerShell 7.6); never the mcr powershell images.
# Digest read 2026-11-23 from mcr.microsoft.com; bump it on Invardia's image-patch task.
FROM mcr.microsoft.com/dotnet/sdk:10.0-noble@sha256:aff8e56307cc2389d1b07d60a2d9512402361d445be6e24630e1edf89ae50bcd
# OS security updates at build (Invardia rule 2026-12-08, all products): every build takes Ubuntu's pending updates
# (apt-get upgrade only, no package is added), so the image carries noble-security's fixes before Microsoft's base does.
# 1.2.32.1: Defender High on the util-linux family (bsdutils libblkid1 libmount1 libsmartcols1 libuuid1 mount util-linux),
# CVE-2026-76642, fixed in 2.39.3-9ubuntu6.7 (noble-security): the guard fails the build below that version. The build
# then proves pwsh starts. The guard can go when Microsoft's base ships the fix; the upgrade stays (the rule).
# CVE-2026-128145 (1.2.46, Invardia 2026-12-10 from EPS's fix): Microsoft.Bcl.Cryptography 10.0.2 ships only in the SDK's
# unused developer tools (DotnetTools: dotnet-user-jwts ...) - removed in this RUN, and the build fails if any copy of
# the DLL is left in the merged filesystem (the base layer keeps its bytes; a per-layer scan would need a flattened image).
RUN set -eu \
 && apt-get update \
 && DEBIAN_FRONTEND=noninteractive apt-get upgrade -y --no-install-recommends -o Dpkg::Options::=--force-confold \
 && apt-get clean \
 && rm -rf /var/lib/apt/lists/* \
 && rm -rf /usr/share/dotnet/sdk/*/DotnetTools \
 && if [ -n "$(find / -xdev -name 'Microsoft.Bcl.Cryptography*.dll' -print -quit)" ]; then find / -xdev -name 'Microsoft.Bcl.Cryptography*.dll' >&2; echo 'Microsoft.Bcl.Cryptography is still in the image (CVE-2026-128145)' >&2; exit 1; fi \
 && for p in bsdutils libblkid1 libmount1 libsmartcols1 libuuid1 mount util-linux; do \
      v="$(dpkg-query -W -f='${Version}' "$p" 2>/dev/null || true)"; \
      if [ -n "$v" ] && ! dpkg --compare-versions "$v" ge 2.39.3-9ubuntu6.7; then echo "$p $v is below 2.39.3-9ubuntu6.7" >&2; exit 1; fi; \
    done \
 && pwsh -NoProfile -NonInteractive -Command 'if ($PSVersionTable.PSVersion.Major -lt 7) { exit 1 }; "pwsh $($PSVersionTable.PSVersion)"'
ENV POWERSHELL_TELEMETRY_OPTOUT=1 DOTNET_CLI_TELEMETRY_OPTOUT=1 TZ=Europe/Copenhagen
WORKDIR /app
COPY src/ScheduleIT.Common /app/ScheduleIT.Common
COPY src/ScheduleIT /app/ScheduleIT
COPY cloud/runner /app/runner
# no job scripts in this image (owner 2026-11-29: "we dont keep scripts in the image"): the runner loads the released
# job code (cloud-<version>.zip, SHA-256 checked) or the run fails
COPY deploy/sit-identity-rights.json /app/sit-identity-rights.json
# the build proves the entry point can start: the module loads and the runner script parses
RUN pwsh -NoProfile -NonInteractive -Command 'Import-Module /app/ScheduleIT.Common/ScheduleIT.Common.psm1; $e = $null; $null = [System.Management.Automation.Language.Parser]::ParseFile("/app/runner/Invoke-SitCloudJob.ps1", [ref]$null, [ref]$e); if ($e) { $e | ForEach-Object { "$_" }; exit 1 }'
USER app
ENTRYPOINT ["pwsh", "-NoProfile", "-NonInteractive", "-File", "/app/runner/Invoke-SitCloudJob.ps1"]
