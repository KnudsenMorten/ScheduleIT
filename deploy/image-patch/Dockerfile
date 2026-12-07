# The image of caj-sit-imagepatch (sit-imagepatch). Framework IMAGE-PATCH-1: FROM dotnet/sdk:10.0-noble BY DIGEST (the
# same digest as cloud/Dockerfile; pwsh 7.6, tar). Built by deploy/Deploy-SitImagePatchJob.ps1 in ACR, never on a workstation;
# the context holds only ScheduleIT.Common, the entry and VERSION, never the repository.
FROM mcr.microsoft.com/dotnet/sdk:10.0-noble@sha256:cf3f65c82e25016f002204a1940137934f5a368b4fa7084b6b744b08a4832eff
ENV POWERSHELL_TELEMETRY_OPTOUT=1 DOTNET_CLI_TELEMETRY_OPTOUT=1
WORKDIR /app
COPY ScheduleIT.Common /app/ScheduleIT.Common
COPY Invoke-SitImagePatch.ps1 /app/Invoke-SitImagePatch.ps1
# the code version this job runs (1.2.31 review L1): its self-update refuses a signed release that is not newer
COPY VERSION /app/VERSION
USER app
ENTRYPOINT ["pwsh", "-NoProfile", "-NonInteractive", "-File", "/app/Invoke-SitImagePatch.ps1"]
