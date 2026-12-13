#Requires -Version 7.2
<#
  Get-SitReleaseVersion.ps1 -- the ONE version a release carries (owner 2026-11-29: a real version number, not the commit).
  Dot-sourced by Publish-SitCloudCode.ps1, Publish-SitAgentPackage.ps1 and Deploy-SitWeb.ps1.

  The version is the repository's VERSION file: major.minor.patch, or major.minor.patch.n for an image-only patch. Every
  release bumps it (a feature release the minor, a fix the patch). The commit is recorded BESIDE it, never instead of it.

  Get-SitReleaseVersion -Repo <path> -> @{ Version; Commit; Label = '1.2.0 (c5ebaef)' }
  Assert-SitNewVersion -Version -Commit -Previous <the published latest.json, or $null>
    refuses to publish a version that is already released with OTHER code (an agent updates only when the version string
    changes, and a reused version would hide the change): bump VERSION. The same version and commit again is allowed.
    -SameImageInputs param($PrevCommit) (deploy/Deploy-SitWeb.ps1, DEPLOY-AFTER-FAILED-RING0): another commit with the same
    image inputs is the same code, allowed.
#>
function Get-SitReleaseVersion([Parameter(Mandatory)][string]$Repo) {
    $vf = Join-Path $Repo 'VERSION'
    if (-not (Test-Path -LiteralPath $vf)) { throw 'VERSION is missing' }
    $v = (Get-Content -LiteralPath $vf -TotalCount 1).Trim()
    if ($v -notmatch '^\d{1,4}\.\d{1,4}\.\d{1,5}(\.\d{1,5})?$') { throw "VERSION '$v' is not major.minor.patch[.n]" }
    # a verified release package (the installer) has no git: SIT-PACKAGE.json names the commit it was built from
    $pk = Join-Path $Repo 'SIT-PACKAGE.json'
    $c = if (-not (Test-Path -LiteralPath (Join-Path $Repo '.git')) -and (Test-Path -LiteralPath $pk)) { "$((Get-Content -LiteralPath $pk -Raw | ConvertFrom-Json).commit)".Trim() } else { "$(git -C $Repo rev-parse --short HEAD)".Trim() }
    @{ Version = $v; Commit = $c; Label = "$v ($c)" }
}
function Assert-SitNewVersion([Parameter(Mandatory)][string]$Version, [Parameter(Mandatory)][string]$Commit, $Previous, [scriptblock]$SameImageInputs) {
    if (-not $Previous) { return }
    $pv = "$($Previous.version)"; $pc = "$($Previous.commit)"
    # a short commit can grow by a character as the repository grows: the same commit when one starts with the other
    $same = $pc -and ($pc.StartsWith($Commit, [StringComparison]::OrdinalIgnoreCase) -or $Commit.StartsWith($pc, [StringComparison]::OrdinalIgnoreCase))
    # DEPLOY-AFTER-FAILED-RING0 (1.2.48): a failed ring 0 attempt deployed the portal at build commit A (version V); the next
    # build commit B of the same V is NOT other code when -SameImageInputs param($PrevCommit) says A and B have the same image
    # inputs (deploy/SitBuild.ps1 Test-SitSameImageInputs, as Test-SitImagesOnCommit's sameCode) - then it is allowed. Never
    # for a '-dirty' build or version (uncommitted changes are other code); a check that fails = other code, as before.
    if (-not $same -and $pc -and $SameImageInputs -and $Version -notmatch '-dirty$' -and $pv -notmatch '-dirty$') {
        $same = try { [bool](& $SameImageInputs $pc) } catch { $false }
    }
    # the version PART decides (1.2.0 and 1.2.0-dirty are one version): other code under it always needs a bump (review
    # 2026-11-29: a dirty publish between two clean ones must never let an offline agent keep the old 1.2.0)
    if (($pv -replace '-dirty$', '') -eq ($Version -replace '-dirty$', '') -and $pc -and -not $same) {
        throw "version $Version is already released as $pc - bump VERSION (a feature: the minor; a fix: the patch) and add its RELEASENOTES entry"
    }
    # never lower than what is live (framework PUB-8: numeric, part by part, a missing part = 0); a commit-named
    # release from before VERSION was used is not a version and is skipped
    # a '-dirty' build (-AllowDirty) compares by its version part
    if (($pv -replace '-dirty$', '') -match '^\d+(\.\d+){2,3}$' -and (Compare-SitVersion $Version $pv) -lt 0) { throw "version $Version is lower than the released $pv - never go back (PUB-8)" }
}
function Compare-SitVersion([string]$A, [string]$B) {
    # -1 / 0 / 1, numeric part by part, a missing part = 0 (so 1.2.0.1 > 1.2.0 and 1.2.1 > 1.2.0.5); a '-dirty' suffix is ignored
    $x = @(($A -replace '-dirty$', '') -split '\.' | ForEach-Object { [int]$_ }); $y = @(($B -replace '-dirty$', '') -split '\.' | ForEach-Object { [int]$_ })
    for ($i = 0; $i -lt [math]::Max($x.Count, $y.Count); $i++) {
        $p = if ($i -lt $x.Count) { $x[$i] } else { 0 }; $q = if ($i -lt $y.Count) { $y[$i] } else { 0 }
        if ($p -ne $q) { return [math]::Sign($p - $q) }
    }
    0
}
