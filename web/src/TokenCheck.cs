// SEC-DEVIATION-1 alignment (Invardia 2026-12-05, 1.2.24) + framework SECURE-WEB-1 "the app KEEPS token verification, but
// via MICROSOFT'S LIBRARY (Microsoft.IdentityModel.JsonWebTokens JsonWebTokenHandler + ConfigurationManager on Entra's
// OpenID metadata)". The ONE place the portal checks an Entra token: the person's access token (VerifyAsync), the remote
// trigger's app-only token (VerifyAppAsync) and a server's managed-identity proof at enrollment. The signature, algorithm,
// issuer, audience and lifetime are judged by Microsoft's JsonWebTokenHandler.ValidateTokenAsync - the same parameters as
// PIM's Invoke-PimTokenValidation (RS256 only, a signed token, the token's kid must name a key of the set, an expiry
// required). ScheduleIT adds only the AUTHORIZATION facts afterwards (tenant id, delegated scope, app-only, role, oid).
// Pure apart from the handler, so web/tests can prove it with a throwaway key.
using System.Security.Claims;
using Microsoft.IdentityModel.JsonWebTokens;
using Microsoft.IdentityModel.Tokens;

public static class TokenCheck {
    // the issuers of THIS tenant (v1 and v2 tokens)
    public static string[] Issuers(string tenantId) => [$"https://sts.windows.net/{tenantId}/", $"https://login.microsoftonline.com/{tenantId}/v2.0"];
    // the ScheduleIT app's audience (its Application ID URI and its client id)
    public static string[] AppAudiences(string appId) => [$"api://{appId}", appId];
    // a server's enrollment proof: its managed identity's token for Azure Resource Manager (Invardia's ruling 2026-12-05,
    // option a: the ARM audience stays until the VM / Arc pick replaces the token)
    public static readonly string[] ArmAudiences = ["https://management.azure.com", "https://management.azure.com/", "https://management.core.windows.net/"];

    public static TokenValidationParameters Parameters(string tenantId, IEnumerable<string> audiences, IEnumerable<SecurityKey> keys, TimeSpan clockSkew) => new() {
        ValidIssuers = Issuers(tenantId), ValidateIssuer = true,
        ValidAudiences = audiences.ToArray(), ValidateAudience = true,
        IssuerSigningKeys = keys, ValidateIssuerSigningKey = true, RequireSignedTokens = true,
        // the token's kid must name a key of the set (Entra always sends one): never "try every key"
        TryAllIssuerSigningKeys = false,
        ValidAlgorithms = ["RS256"],
        RequireExpirationTime = true, ValidateLifetime = true, ClockSkew = clockSkew,
    };

    // The verdict: the verified claims, or null with the reason (logged by the caller, never sent to the client).
    // keyNotFound: the token names a key the cached set does not hold (Entra rolled its keys) - the caller refreshes the
    // OpenID configuration so the next request has the new set.
    public sealed record Result(ClaimsIdentity? Identity, string Reason, bool KeyNotFound);

    public static async Task<Result> ValidateAsync(string? token, TokenValidationParameters p) {
        if (string.IsNullOrWhiteSpace(token)) return new(null, "no token", false);
        try {
            var r = await new JsonWebTokenHandler { MapInboundClaims = false }.ValidateTokenAsync(token, p);
            if (r.IsValid && r.ClaimsIdentity is { } id) return new(id, "valid", false);
            return new(null, r.Exception is { } ex ? $"{ex.GetType().Name}: {ex.Message}" : "not valid", r.Exception is SecurityTokenSignatureKeyNotFoundException);
        } catch (Exception ex) { return new(null, $"{ex.GetType().Name}: {ex.Message}", false); }
    }

    public static string? Claim(ClaimsIdentity id, string type) => id.FindFirst(type)?.Value;

    // the person's access token (delegated): this tenant, scope user_impersonation, an oid. App-only tokens are refused.
    public static string? PersonRefusal(ClaimsIdentity id, string tenantId) {
        if (Claim(id, "tid") != tenantId) return "not this tenant";
        if (!(Claim(id, "scp") ?? "").Split(' ').Contains("user_impersonation")) return "not a delegated token with user_impersonation";
        if (!Guid.TryParse(Claim(id, "oid"), out _)) return "no object id (oid)";
        return null;
    }

    // an app-only token of this tenant (no scp; idtyp, when present, is app). The trigger and enrollment both need one.
    public static string? AppOnlyRefusal(ClaimsIdentity id, string tenantId) {
        if (Claim(id, "tid") != tenantId) return "not this tenant";
        if (id.FindFirst("scp") is not null || (Claim(id, "idtyp") is { } t && t != "app")) return "not an app-only token";
        if (!Guid.TryParse(Claim(id, "oid"), out _)) return "no object id (oid)";
        return null;
    }

    // the app's client id in a v1 (appid) or v2 (azp) token
    public static string AppIdOf(ClaimsIdentity id) => Claim(id, "appid") ?? Claim(id, "azp") ?? "";

    // a server's managed-identity proof at enrollment (1.2.24): judged with the ARM audience (ArmAudiences), then app-only
    // (never a user), of this tenant, carrying NO app role, with an app id
    public static string? EnrollRefusal(ClaimsIdentity id, string tenantId) {
        if (AppOnlyRefusal(id, tenantId) is { } why) return why;
        if (id.FindFirst("roles") is not null) return "the token carries an app role - not a server's own proof";
        if (AppIdOf(id) == "") return "no app id";
        return null;
    }

    // what the person enrolling a server reads when its proof is refused (fixed: never the exception text; 1.2.24 review LOW,
    // 1.2.26: the second step names the likely cause of a repeated refusal)
    public const string EnrollRefusedText = "the server's managed-identity proof is not valid - run Install-SitAgent.ps1 again on the server; if it fails again, check that the server's identity belongs to this tenant";
    // the refusal reason as the audit row keeps it: one line, at most 300 characters (the token itself is never in it)
    public static string AuditReason(string? why) {
        var s = System.Text.RegularExpressions.Regex.Replace(why ?? "unknown", @"\s+", " ").Trim();
        return s.Length > 300 ? s[..300] + "..." : s;
    }
}
