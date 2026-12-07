// BRAND-2.6 (1.2.21, lane l5): the install's Number format default - what every person sees who has not chosen their own
// format in the status bar. Stored in sit.settings NumberFormatDefault (written only by the portal, SuperAdmin, audited).
// The choices are the portal's (web/src/wwwroot/portal-core.js NUMBER_FORMATS, SecurityInsight's list); the test
// web/tests/SettingsPageTests.cs keeps both lists equal. "auto" = the browser's language.
public static class NumberFormat {
    public const string Setting = "NumberFormatDefault";
    public const string Auto = "auto";
    public static readonly string[] Choices = ["auto", "da-DK", "en-US", "en-GB", "de-DE", "sv-SE", "nb-NO"];

    /// A valid choice in its canonical spelling (any case), else null.
    public static string? Choice(string? value) =>
        string.IsNullOrWhiteSpace(value) ? null : Choices.FirstOrDefault(c => c.Equals(value.Trim(), StringComparison.OrdinalIgnoreCase));

    /// What a stored value means: a valid choice, else (nothing stored, or a value from elsewhere) automatic.
    public static string Stored(string? value) => Choice(value) ?? Auto;
}
