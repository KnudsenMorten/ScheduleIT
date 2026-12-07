# ScheduleIT web (sit-web). Framework IMAGE-PATCH-1: build FROM sdk:10.0-noble, run FROM aspnet:10.0-noble-chiseled-extra,
# both BY DIGEST (sdk read 2026-11-23, aspnet 2026-11-26, from mcr.microsoft.com); bump them on Invardia's image-patch task. Built in ACR, never on the deploy host.
FROM mcr.microsoft.com/dotnet/sdk:10.0-noble@sha256:cf3f65c82e25016f002204a1940137934f5a368b4fa7084b6b744b08a4832eff AS build
ENV DOTNET_CLI_TELEMETRY_OPTOUT=1
WORKDIR /src
COPY src/SitWeb.csproj .
RUN dotnet restore SitWeb.csproj
COPY src/ .
RUN dotnet publish SitWeb.csproj -c Release -o /out --no-restore

FROM mcr.microsoft.com/dotnet/aspnet:10.0-noble-chiseled-extra@sha256:34effe1dcde0312696c4d45bcb8782f8b3f8dbc7b05510e4c80b3d7ba23252b6
ENV TZ=Europe/Copenhagen ASPNETCORE_ENVIRONMENT=Production SIT_WEB_PORT=8080
WORKDIR /app
COPY --from=build /out .
USER app
EXPOSE 8080
ENTRYPOINT ["dotnet", "SitWeb.dll"]
