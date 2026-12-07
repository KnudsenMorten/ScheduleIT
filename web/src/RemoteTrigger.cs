// The app-only remote trigger (POST /api/trigger, GET /api/trigger/{host}/{rk}) is OFF by default at every install
// (owner 2026-12-05, SEC-DEVIATION-1 (b): "switch it OFF by default at every install"). Only the install setting
// SIT_REMOTE_TRIGGER=on turns it on; anything else - unset, empty, "true", "On " - keeps it off. While it is off both
// endpoints answer 404 BEFORE any token is read, so the internet entry point does not exist. Invardia designs Microsoft's
// queue pattern (send-only rights on one storage queue) to replace it; nothing is built before the owner approves that.
public static class RemoteTrigger {
    public const string Setting = "SIT_REMOTE_TRIGGER";
    public static bool Enabled(string? value) => string.Equals(value, "on", System.StringComparison.Ordinal);
    public static bool EnabledNow() => Enabled(System.Environment.GetEnvironmentVariable(Setting));
}
