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
    // the ScheduleIT app's audience (framework SECURITY-BASELINE-1 v2 point 2, lane l44b): ONLY its Application ID URI
    // api://<client id> - the bare client id is an ID token's audience. Exception (e2f00080c): when the app registration
    // issues v2 access tokens (api.requestedAccessTokenVersion = 2, SIT_ACCESS_TOKEN_VERSION = 2 set by deploy/Deploy-SitWeb.ps1)
    // an access token's aud IS the bare client id, so it is kept - and ApiBearerRefusal refuses any bearer without scp / roles.
    public static string[] AppAudiences(string appId, bool v2AccessTokens = false) => v2AccessTokens ? [$"api://{appId}", appId] : [$"api://{appId}"];
    // the app's setting as the deploy wrote it (SIT_ACCESS_TOKEN_VERSION): only the exact value "2" keeps the bare id
    public static bool V2AccessTokens(string? setting) => (setting ?? "").Trim() == "2";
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

    // SECURITY-BASELINE-1 v2 point 2 (e2f00080c): a bearer for the ScheduleIT API carries the API's scp (delegated) or roles
    // (application) claim - an ID token carries neither. Checked FIRST on the person path (VerifyAsync), whatever the audience.
    // (The enrollment proof is no bearer for this API: it is judged with the ARM audience only, which no ID token carries, and
    // EnrollRefusal refuses an ID token's shape there as well.)
    // 1.2.45 SB1-APP-CALL-WORDING (framework SECURITY-BASELINE-1 v2 at Invardia df2e6726b + 092666a72: "an application call
    // needs idtyp=app AND roles; a nonce is refused; roles alone never proves an application"): a bearer without scp passes
    // ONLY with roles AND idtyp=app - so the wording holds here by construction, not by the person check behind it (the portal
    // API accepts no application call today: PersonRefusal still needs scp user_impersonation). The portal's registration
    // asks for the idtyp optional claim on its access tokens (deploy/Deploy-SitWeb.ps1), so a real application token has it.
    // 1.2.47 A-L3 (1.2.45 review; framework SECURITY-BASELINE-1 v3 point 2: "the app itself refuses ... any bearer carrying a
    // nonce"): the nonce refusal is EXPLICIT and FIRST - before scp / roles - so a token with a nonce (an ID token) is refused
    // whatever else it carries; an access token for this API has no nonce claim.
    public const string NonceRefusal = "a nonce claim - an ID token is never a bearer for this API";
    public static string? ApiBearerRefusal(ClaimsIdentity id) {
        if (id.FindFirst("nonce") is not null) return NonceRefusal;
        var scp = (Claim(id, "scp") ?? "").Trim();
        if (scp != "") return null;
        if (!id.FindAll("roles").Any(c => !string.IsNullOrWhiteSpace(c.Value))) return "no scp or roles claim - not an access token for this API (an ID token?)";
        if ((Claim(id, "idtyp") ?? "").Trim() != "app") return "roles without idtyp=app - roles alone never prove an application token";
        return null;
    }

    // the person's access token (delegated): this tenant, scope user_impersonation, an oid. App-only tokens are refused.
    public static string? PersonRefusal(ClaimsIdentity id, string tenantId) {
        if (Claim(id, "tid") != tenantId) return "not this tenant";
        if (!(Claim(id, "scp") ?? "").Split(' ').Contains("user_impersonation")) return "not a delegated token with user_impersonation";
        if (!Guid.TryParse(Claim(id, "oid"), out _)) return "no object id (oid)";
        return null;
    }

    // an app-only token of this tenant (no scp; idtyp, when present, is app). Enrollment needs one.
    // 1.2.43 ID-TOKEN-AS-BEARER-TEST (framework SECURITY-BASELINE-1 v2 point 2): an ID token is never an app-only token - it
    // has no scp either, so without these two lines a person's ID token passed this check alone. An ID token carries a nonce
    // and no app id (appid / azp - every access token names its client); both are refused here.
    // 1.2.45 SB1-APP-CALL-WORDING: idtyp stays OPTIONAL here on purpose (unlike ApiBearerRefusal). The one caller is a server's
    // enrollment proof - its managed identity's token for Azure Resource Manager - and ARM's access tokens carry only the
    // optional claims ARM's own registration asks for; whether they carry idtyp is not proven, and requiring it unproven could
    // refuse every enrollment. A present idtyp must be 'app'; a nonce, an scp or a missing app id is refused either way.
    // A live read of a managed-identity ARM token on the internal install decides later whether it becomes required (DESIGN).
    public static string? AppOnlyRefusal(ClaimsIdentity id, string tenantId) {
        if (Claim(id, "tid") != tenantId) return "not this tenant";
        if (id.FindFirst("scp") is not null || (Claim(id, "idtyp") is { } t && t != "app")) return "not an app-only token";
        if (id.FindFirst("nonce") is not null || AppIdOf(id) == "") return "an ID token (nonce or no app id) - not an app-only access token";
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
