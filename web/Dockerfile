# ScheduleIT web (sit-web). Framework IMAGE-PATCH-1: build FROM sdk:10.0-noble, run FROM aspnet:10.0-noble-chiseled-extra,
# both BY DIGEST (sdk read 2026-11-23, aspnet 2026-11-26, from mcr.microsoft.com); bump them on Invardia's image-patch task. Built in ACR, never on the deploy host.
FROM mcr.microsoft.com/dotnet/sdk:10.0-noble@sha256:aff8e56307cc2389d1b07d60a2d9512402361d445be6e24630e1edf89ae50bcd AS build
ENV DOTNET_CLI_TELEMETRY_OPTOUT=1
WORKDIR /src
COPY src/SitWeb.csproj .
RUN dotnet restore SitWeb.csproj
COPY src/ .
RUN dotnet publish SitWeb.csproj -c Release -o /out --no-restore

FROM mcr.microsoft.com/dotnet/aspnet:10.0-noble-chiseled-extra@sha256:ec3eec864c197dc642d95cb0c5439cf4c8b8b2d12a1de3d93438580f3dace63e
ENV TZ=Europe/Copenhagen ASPNETCORE_ENVIRONMENT=Production SIT_WEB_PORT=8080
WORKDIR /app
COPY --from=build /out .
USER app
EXPOSE 8080
ENTRYPOINT ["dotnet", "SitWeb.dll"]
