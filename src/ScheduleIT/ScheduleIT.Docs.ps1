# ScheduleIT docs check (framework DOCS-1.7, owner 2026-11-20: "we must be able to trust the docs 100% every day" /
# "both make sure it exist, but also validate the accuraccy of the content, the solution must do this daily").
# Dot-sourced by ScheduleIT.psm1. Test-SitDocs -Root <a ScheduleIT tree> returns the gaps (strings); none = the docs
# match the code. Used by the test gate (every commit) and by the watcher once a day over the RELEASED tree.
function Test-SitFullTree {
    # a tree with the vendor's design docs (the vendor's repository), not a release package: a release package carries
    # no DESIGN / REQUIREMENTS / TESTS (security review H1), so the docs check runs on the vendor side - the release
    # gate's Docs suite, on every commit - and not on a released tree
    param([Parameter(Mandatory)][string]$Root)
    (Test-Path -LiteralPath (Join-Path $Root 'docs/DESIGN.md')) -and (Test-Path -LiteralPath (Join-Path $Root 'docs/REQUIREMENTS.md'))
}
function Test-SitFeaturesVersion {
    <# Does docs/FEATURES.md name VERSION as the live product version? (pure) A three-part version: its "Product version
       live: <v>" line names exactly it. RELEASE-TOOL-CHECK-ANSWER (d), 1.2.37: an IMAGE UPDATE (four parts, <base>.N) never
       touches FEATURES (its live line exceeds Invardia's 1000-character imageDiff line cap and is not an image-only file
       kind), so VERSION may be AHEAD of the live line: the line names the same base (or an earlier image update of it) -
       never another base, never a later version. #>
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Version, [AllowEmptyString()][AllowNull()][string]$FeaturesText)
    $v = "$Version".Trim()
    if (-not $v) { return $false }
    if ("$FeaturesText" -match "Product version live: $([regex]::Escape($v))(?![0-9.]*\d)") { return $true }
    if ($v -notmatch '^(\d+\.\d+\.\d+)\.(\d+)$') { return $false }
    $base = $Matches[1]; $n = [long]$Matches[2]
    foreach ($m in [regex]::Matches("$FeaturesText", 'Product version live: (\d+\.\d+\.\d+)(?:\.(\d+))?')) {
        if ($m.Groups[1].Value -ne $base) { continue }
        if (-not $m.Groups[2].Success -or [long]$m.Groups[2].Value -le $n) { return $true }
    }
    $false
}
function Test-SitDocs {
    param([Parameter(Mandatory)][string]$Root)
    $gaps = [System.Collections.Generic.List[string]]::new()
    $docs = @(Get-ChildItem (Join-Path $Root 'docs') -Filter *.md -ErrorAction SilentlyContinue) + @(Get-Item (Join-Path $Root 'README.md') -ErrorAction SilentlyContinue) | Where-Object { $_ }
    if (-not $docs) { return @('no docs found') }
    $files = @(Get-ChildItem $Root -Recurse -File -ErrorAction SilentlyContinue | Where-Object { $_.FullName -notmatch '[\\/](\.git|node_modules|bin|obj|internal)[\\/]' })
    $rel = @{}; foreach ($f in $files) { $rel[([IO.Path]::GetRelativePath($Root, $f.FullName) -replace '\\', '/')] = $true }
    $names = @{}; foreach ($f in $files) { $names[$f.Name.ToLowerInvariant()] = $true }
    $code = ($files | Where-Object Extension -in '.ps1', '.psm1' | ForEach-Object { Get-Content $_.FullName -Raw }) -join "`n"
    $funcs = @{}; foreach ($m in [regex]::Matches($code, '(?im)^\s*function\s+([A-Za-z]+-[A-Za-z0-9]+)')) { $funcs[$m.Groups[1].Value.ToLowerInvariant()] = $true }
    foreach ($d in $docs) {
        $txt = Get-Content $d.FullName -Raw; $dn = $d.Name
        # 0. broken markup: a doubled backtick (an escaping slip) renders wrong
        foreach ($m in [regex]::Matches($txt, '(?<!`)``(?!`)[^`\r\n]+``(?!`)')) { $gaps.Add("${dn}: doubled backticks around $($m.Value)") }
        # 1. repo paths in `code` spans exist
        # a planned item (◻) may name what does not exist yet; files other sessions own (C:\BACKUP) are not in this tree
        $txt = (($txt -split "`n") | Where-Object { $_ -notmatch '◻' }) -join "`n"
        foreach ($m in [regex]::Matches($txt, '`([^`\s]+)`')) {
            $v = $m.Groups[1].Value.Trim().TrimEnd('.', ',', ')', ':')
            if ($v -match '^(src|cloud|deploy|tools|support|tests|docs|web|jobs)/[A-Za-z0-9_./-]+$' -and $v -notmatch '[<>*]') {
                $p = $v.TrimEnd('/')
                if (-not $rel.ContainsKey($p) -and -not ($rel.Keys | Where-Object { $_.StartsWith("$p/") } | Select-Object -First 1)) { $gaps.Add("${dn}: names $v, which does not exist") }
            }
            # 2. a script / module named on its own exists somewhere
            elseif ($v -match '^[A-Za-z][A-Za-z0-9.-]+\.(ps1|psm1|psd1|json|sql)$' -and -not $names.ContainsKey($v.ToLowerInvariant()) -and $v -notmatch '^(agent|jobs|latest|cloud-latest|store|azure-base|backup-|_backup-)') { $gaps.Add("${dn}: names $v, which is not in the tree") }
            # 3. a ScheduleIT function named exists
            elseif ($v -match '^([A-Z][a-z]+-Sit[A-Za-z0-9]+)$' -and -not $funcs.ContainsKey($v.ToLowerInvariant())) { $gaps.Add("${dn}: names function $v, which does not exist") }
        }
    }
    # 4. TESTS.md lists exactly the suites that exist (a ◻ row may name a suite still to write)
    $tm = Join-Path $Root 'docs/TESTS.md'
    if (Test-Path $tm) {
        $tt = Get-Content $tm -Raw
        foreach ($t in @($rel.Keys | Where-Object { $_ -match '^tests/[^/]+\.Tests\.ps1$' })) { if ($tt -notmatch [regex]::Escape($t)) { $gaps.Add("TESTS.md: does not list $t") } }
        foreach ($m in [regex]::Matches($tt, '(?m)^\|\s*`(tests/[^`]+)`[^\n]*\|\s*✅')) { if (-not $rel.ContainsKey($m.Groups[1].Value)) { $gaps.Add("TESTS.md: lists $($m.Groups[1].Value) as live, which does not exist") } }
    }
    # 5. every portal page is described in FEATURES
    $idx = Join-Path $Root 'web/src/wwwroot/index.html'; $fe = Join-Path $Root 'docs/FEATURES.md'
    if ((Test-Path $idx) -and (Test-Path $fe)) {
        $ft = Get-Content $fe -Raw
        foreach ($m in [regex]::Matches((Get-Content $idx -Raw), '<a data-view="[a-z]+"[^>]*>([^<]+)</a>')) { $tab = $m.Groups[1].Value.Trim(); if ($ft -notmatch "(?i)\b$([regex]::Escape($tab))\b") { $gaps.Add("FEATURES.md: the portal page '$tab' is not described") } }
    }
    # 6. every published script: its .doc.json exists, has the script's version and EXACTLY the script's parameters
    foreach ($s in @(Get-ChildItem (Join-Path $Root 'support') -Filter *.ps1 -ErrorAction SilentlyContinue)) {
        $dj = [IO.Path]::ChangeExtension($s.FullName, '.doc.json')
        if (-not (Test-Path $dj)) { $gaps.Add("support/$($s.Name): no $([IO.Path]::GetFileName($dj))"); continue }
        $doc = Get-Content $dj -Raw | ConvertFrom-Json
        $sv = if ((Get-Content $s.FullName -TotalCount 5) -join "`n" -match '# Version:\s*([0-9.]+)') { $Matches[1] } else { '' }
        if ($doc.version -ne $sv) { $gaps.Add("support/$($s.Name): doc.json says version $($doc.version), the script $sv") }
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($s.FullName, [ref]$null, [ref]$null)
        $real = @($ast.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath })
        if ($doc.PSObject.Properties['parameters']) {
            $said = @($doc.parameters | ForEach-Object { $_.name } | Where-Object { $_ -notmatch '^\(' })
            foreach ($p in $real) { if ($p -notin $said) { $gaps.Add("support/$($s.Name): parameter -$p is not documented") } }
            foreach ($p in $said) { if ($p -notin $real) { $gaps.Add("support/$($s.Name): documents -$p, which the script does not have") } }
        }
    }
    # 7. the product version the docs name is the real one
    $vf = Join-Path $Root 'VERSION'
    if ((Test-Path $vf) -and (Test-Path $fe)) { $v = (Get-Content $vf -TotalCount 1).Trim(); if (-not (Test-SitFeaturesVersion -Version $v -FeaturesText (Get-Content $fe -Raw))) { $gaps.Add("FEATURES.md: does not name the product version $v") } }
    # 8. REQUIREMENTS holds only what is NOT delivered
    $rq = Join-Path $Root 'docs/REQUIREMENTS.md'
    if (Test-Path $rq) { foreach ($m in [regex]::Matches((Get-Content $rq -Raw), '(?m)^- ✅.*$')) { $gaps.Add("REQUIREMENTS.md: a delivered item belongs in FEATURES: $($m.Value.Substring(0, [math]::Min(80, $m.Value.Length)))") } }
    $gaps.ToArray()
}
