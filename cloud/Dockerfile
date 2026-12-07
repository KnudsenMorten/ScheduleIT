# ScheduleIT cloud job image (sit-jobs). Framework IMAGE-PATCH-1: PowerShell job images build FROM
# mcr.microsoft.com/dotnet/sdk:10.0-noble BY DIGEST (ships PowerShell 7.6); never the mcr powershell images.
# Digest read 2026-11-23 from mcr.microsoft.com; bump it on Invardia's image-patch task.
FROM mcr.microsoft.com/dotnet/sdk:10.0-noble@sha256:cf3f65c82e25016f002204a1940137934f5a368b4fa7084b6b744b08a4832eff
ENV POWERSHELL_TELEMETRY_OPTOUT=1 DOTNET_CLI_TELEMETRY_OPTOUT=1 TZ=Europe/Copenhagen
WORKDIR /app
COPY src/ScheduleIT.Common /app/ScheduleIT.Common
COPY src/ScheduleIT /app/ScheduleIT
COPY cloud/runner /app/runner
# no job scripts in this image (owner 2026-11-29: "we dont keep scripts in the image"): the runner loads the released
# job code (cloud-<version>.zip, SHA-256 checked) or the run fails
COPY deploy/sit-identity-rights.json /app/sit-identity-rights.json
USER app
ENTRYPOINT ["pwsh", "-NoProfile", "-NonInteractive", "-File", "/app/runner/Invoke-SitCloudJob.ps1"]
