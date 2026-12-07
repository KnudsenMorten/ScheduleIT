// Script packages in the portal (part 2d). The portal saves a version and records decisions; the RULES are in the
// database (deploy/sql/001-schema.sql triggers) and the validation runs in caj-sit-commands. The hashes here must be the
// PowerShell twin's exactly (Get-SitPackageHash / Get-SitFileSha256): both are tested against
// tests/fixtures/package-hash-vectors.json.
using System.IO.Compression;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.RegularExpressions;

public static class Packages {
    public static readonly Regex IdRx = new("^[a-z0-9][a-z0-9-]{1,62}$");
    public static readonly Regex VersionRx = new(@"^(0|[1-9]\d{0,5})\.(0|[1-9]\d{0,5})\.(0|[1-9]\d{0,5})$");
    static readonly Regex PathRx = new("^[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)*$");
    static readonly string[] FileTypes = [".ps1", ".json", ".txt", ".csv", ".md"];
    public const int MaxFiles = 200, MaxFileBytes = 1024 * 1024, MaxZipBytes = 10 * 1024 * 1024;

    // review 1.2.16 (Invardia): single-admin approval only for a package that asks for no rights (profile none or none
    // given); null = allowed, else why not. The database refuses it too (TR_package_approvals_insert, 50144).
    public static string? SingleAdminRefusal(string? manifest) {
        var profile = ManifestProfile(manifest);
        if (profile is null) return "the manifest's rights profile cannot be read (the key 'profile' in lower case, with one name as text), so a second admin approves it";
        return profile == "none" ? null : $"single-admin approval is only for a package without rights: this one asks for the rights profile '{profile}', so a second admin approves it";
    }

    // the rights profile a manifest asks for, read STRICTLY - the same rule as Get-SitManifestProfile and the approval
    // trigger (50144): only the root key "profile" in exactly that case, and only a string; no such key in any case = "none";
    // null = unreadable (a key "Profile", a list, an object, a number, two keys, not a JSON object). Review 1.2.16: a
    // case-insensitive or list-unwrapping reader elsewhere must never see a profile this reader calls "none".
    public static string? ManifestProfile(string? manifest) {
        try {
            using var doc = JsonDocument.Parse(manifest ?? "");
            if (doc.RootElement.ValueKind != JsonValueKind.Object) return null;
            var props = doc.RootElement.EnumerateObject().Where(p => string.Equals(p.Name, "profile", StringComparison.OrdinalIgnoreCase)).ToList();
            if (props.Count == 0) return "none";
            if (props.Count != 1 || props[0].Name != "profile" || props[0].Value.ValueKind != JsonValueKind.String) return null;
            return props[0].Value.GetString();
        } catch (JsonException) { return null; }
    }
    public static string Sha256(byte[] b) => Convert.ToHexString(SHA256.HashData(b)).ToLowerInvariant();

    // canonical form: System.Text.Json, keys sorted ordinally at every level, strings re-encoded by JsonEncodedText,
    // numbers / true / false / null as written; a key twice (also in another case) has no hash
    public static string PackageHash(string manifest) {
        using var doc = JsonDocument.Parse(manifest, new JsonDocumentOptions { MaxDepth = 64 });
        var sb = new StringBuilder();
        void Write(JsonElement e) {
            switch (e.ValueKind) {
                case JsonValueKind.Object: {
                    var props = e.EnumerateObject().ToList();
                    var names = props.Select(p => p.Name).ToArray(); Array.Sort(names, StringComparer.Ordinal);
                    if (names.Distinct(StringComparer.OrdinalIgnoreCase).Count() != names.Length) throw new InvalidDataException("the manifest has a key twice (keys must differ, also in case)");
                    sb.Append('{'); var first = true;
                    foreach (var n in names) {
                        if (!first) sb.Append(','); first = false;
                        sb.Append('"').Append(JsonEncodedText.Encode(n).Value).Append("\":");
                        Write(props.First(p => p.Name == n).Value);
                    }
                    sb.Append('}'); break; }
                case JsonValueKind.Array: {
                    sb.Append('['); var first = true;
                    foreach (var x in e.EnumerateArray()) { if (!first) sb.Append(','); first = false; Write(x); }
                    sb.Append(']'); break; }
                case JsonValueKind.String: sb.Append('"').Append(JsonEncodedText.Encode(e.GetString()!).Value).Append('"'); break;
                default: sb.Append(e.GetRawText()); break;
            }
        }
        Write(doc.RootElement);
        return Sha256(Encoding.UTF8.GetBytes(sb.ToString()));
    }

    public sealed record Built(byte[] Zip, string Manifest, string PackageHash, string ManifestSha256, string Id, string Version, string Kind);

    // the editor / single-script path: the person's manifest fields + the files as text; the portal writes the files list
    // (every file's SHA-256) and the zip. Text is stored as UTF-8 without a BOM, line ends as given.
    public static Built Build(JsonObject manifest, IReadOnlyList<(string path, string text)> files) {
        if (files.Count == 0 || files.Count > MaxFiles) throw new InvalidDataException($"a package has 1-{MaxFiles} files");
        var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        var list = new JsonArray();
        var bytes = new List<(string path, byte[] b)>();
        foreach (var (path, text) in files) {
            if (!PathRx.IsMatch(path) || Regex.IsMatch(path, @"(^|/)\.\.?(/|$)")) throw new InvalidDataException($"file path '{Short(path)}' must be relative, inside the package, no '..'");
            if (path.Equals("sit-package.json", StringComparison.OrdinalIgnoreCase)) throw new InvalidDataException("sit-package.json is written by the portal");
            if (!FileTypes.Contains(Path.GetExtension(path).ToLowerInvariant())) throw new InvalidDataException($"'{Short(path)}': only {string.Join(' ', FileTypes)} files");
            if (!seen.Add(path)) throw new InvalidDataException($"'{Short(path)}' is listed twice (names compared without case)");
            var b = new UTF8Encoding(false).GetBytes(text.StartsWith('﻿') ? text[1..] : text);
            if (b.Length > MaxFileBytes) throw new InvalidDataException($"'{Short(path)}' is larger than 1 MB");
            bytes.Add((path, b));
            list.Add(new JsonObject { ["path"] = path, ["sha256"] = Sha256(b) });
        }
        var m = (JsonObject)manifest.DeepClone();
        m["files"] = list;
        var mtext = m.ToJsonString(new JsonSerializerOptions { WriteIndented = true });
        var mb = new UTF8Encoding(false).GetBytes(mtext);
        using var ms = new MemoryStream();
        using (var zip = new ZipArchive(ms, ZipArchiveMode.Create, true)) {
            void Add(string name, byte[] b) { var e = zip.CreateEntry(name, CompressionLevel.Optimal); using var s = e.Open(); s.Write(b); }
            Add("sit-package.json", mb);
            foreach (var (p, b) in bytes) Add(p, b);
        }
        return FromZip(ms.ToArray());
    }

    // the upload path (and the end of Build): read the ONE root sit-package.json from the zip in memory, the same rules
    // as the PowerShell store (Get-SitZipManifestBytes): UTF-8 without a BOM, at most 1 MB
    public static Built FromZip(byte[] zipBytes) {
        if (zipBytes.Length > MaxZipBytes) throw new InvalidDataException("the package is larger than 10 MB");
        byte[] mb;
        try {
            using var zip = new ZipArchive(new MemoryStream(zipBytes, false), ZipArchiveMode.Read);
            var e = zip.Entries.Where(x => x.FullName == "sit-package.json").ToList();
            if (e.Count != 1) throw new InvalidDataException("the zip must hold exactly one sit-package.json at its root");
            if (e[0].Length > 1024 * 1024) throw new InvalidDataException("sit-package.json is larger than 1 MB");
            using var s = e[0].Open(); using var o = new MemoryStream(); s.CopyTo(o); mb = o.ToArray();
        } catch (InvalidDataException) { throw; } catch (Exception) { throw new InvalidDataException("the content is not a zip"); }
        if (mb.Length >= 3 && mb[0] == 0xEF && mb[1] == 0xBB && mb[2] == 0xBF) throw new InvalidDataException("sit-package.json must be UTF-8 without a BOM");
        string text;
        try { text = new UTF8Encoding(false, true).GetString(mb); } catch { throw new InvalidDataException("sit-package.json is not valid UTF-8"); }
        JsonNode? m;
        try { m = JsonNode.Parse(text); } catch { throw new InvalidDataException("the manifest is not valid JSON"); }
        string S(string k) => m?[k] is JsonValue v && v.TryGetValue<string>(out var s) ? s : "";
        var id = S("id"); var ver = S("version"); var kind = S("kind");
        if (!IdRx.IsMatch(id)) throw new InvalidDataException("package id must be 2-63 lower-case letters, digits or dashes");
        if (!VersionRx.IsMatch(ver)) throw new InvalidDataException("version must be major.minor.patch");
        if (kind is not ("job" or "library")) throw new InvalidDataException("kind must be 'job' or 'library'");
        return new Built(zipBytes, text, PackageHash(text), Sha256(mb), id, ver, kind);
    }

    // the files of a saved version for viewing / diff: text files only, each at most 1 MB, at most 200
    public static List<object> Files(byte[] zipBytes) {
        var outp = new List<object>();
        using var zip = new ZipArchive(new MemoryStream(zipBytes, false), ZipArchiveMode.Read);
        foreach (var e in zip.Entries.Take(MaxFiles)) {
            if (e.FullName.EndsWith('/')) continue;
            var ok = (FileTypes.Contains(Path.GetExtension(e.FullName).ToLowerInvariant()) || e.FullName == "sit-package.json") && e.Length <= MaxFileBytes;
            string? text = null;
            if (ok) { using var s = e.Open(); using var r = new StreamReader(s, new UTF8Encoding(false, false)); text = r.ReadToEnd(); }
            outp.Add(new { path = e.FullName, size = e.Length, text });
        }
        return outp;
    }

    static string Short(string s) => s.Length > 60 ? s[..60] + "..." : s;
}
