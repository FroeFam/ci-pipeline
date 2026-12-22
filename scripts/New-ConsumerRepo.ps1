<#
.SYNOPSIS
    Onboards an existing FroeFam repository onto the shared ci-pipeline.

.DESCRIPTION
    Writes the seven caller workflows into a local clone, seeds
    .github/semver-rules.md, .github/review-prompt.md, .github/CODEOWNERS and
    .github/dependabot.yml when they are absent, and applies the GitHub side:
    pipeline labels (copied from FroeFam/TalkingPointsSummary), repository
    settings, Actions workflow permissions, fork approval policy and the Actions
    policy that allows pull_request_target for Classify PR (public repos
    only), security features (Dependabot alerts and security updates; secret
    scanning, push protection, private vulnerability reporting and CodeQL
    default setup on public repos only), the "Main" ruleset from ruleset-main.json (no bypass actors on
    private repos) and membership of every selected-visibility org secret,
    Dependabot secret and variable (DOCKER_* secrets only for -Registry
    dockerhub).

    -TrunkBranch (default main) is the branch the pipeline runs on. It must be
    the repository's default branch.

    Idempotent: every item is read first and only changed when it differs.
    The script NEVER commits, pushes or deletes anything. It never reads or
    prints a secret value (only names).

.EXAMPLE
    ./scripts/New-ConsumerRepo.ps1 -Repo MyService -Language dotnet -Registry ghcr `
        -Solution MyService.slnx -UnitTestProject tests/MyService.Tests/MyService.Tests.csproj `
        -Images '[{"name":"myservice","dockerfile":"Dockerfile","context":".","platforms":["linux/amd64"],"title":"MyService"}]' -WhatIf

.EXAMPLE
    ./scripts/New-ConsumerRepo.ps1 -Repo my-py-service -Language python -Registry dockerhub `
        -ImageNamespace drache42 -PythonVersion 3.14 -PythonMatrix '["3.13","3.14"]' `
        -IntegrationPlatforms '["linux/amd64","linux/arm64"]' `
        -Images '[{"name":"my-py-service","dockerfile":"docker/Dockerfile","context":".","platforms":["linux/amd64","linux/arm64"],"title":"My Py Service"}]'

.EXAMPLE
    ./scripts/New-ConsumerRepo.ps1 -Repo my-uv-tool -Language python -Registry ghcr `
        -PackageManager uv -PythonVersion 3.12 -PythonMatrix '["3.12","3.13","3.14"]' `
        -FormatCommand 'uv run --locked ruff format --check .' -TypecheckCommand 'uv run --locked mypy' `
        -Images '[{"name":"my-uv-tool","dockerfile":"Dockerfile","context":".","platforms":["linux/amd64","linux/arm64"],"title":"My uv Tool"}]'

.EXAMPLE
    ./scripts/New-ConsumerRepo.ps1 -Repo my-java-service -Language java -Registry ghcr -TrunkBranch trunk `
        -Images '[{"name":"my-java-service","dockerfile":"Dockerfile","context":".","platforms":["linux/amd64","linux/arm64"],"title":"My Java Service","build-args":["RELEASE=prod"]}]' -WhatIf
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $Repo,
    [Parameter(Mandatory)] [ValidateSet('dotnet', 'python', 'java')] [string] $Language,
    [Parameter(Mandatory)] [ValidateSet('ghcr', 'dockerhub')] [string] $Registry,
    [Parameter(Mandatory)] [string] $Images,
    [string] $Solution = '',
    [string] $UnitTestProject = '',
    [string] $IntegrationTestProject = '',
    # Dotnet only. SDK version written to a seeded global.json and used to hold
    # Dependabot on that .NET major (default 10.0.100). Keep it a feature-band
    # floor (x.y.100): Docker builds that COPY global.json fail when the
    # sdk:<major>.0 image is older than the pinned version.
    [string] $DotnetSdkVersion = '10.0.100',
    # Java only. JDK version (default 21).
    [string] $JavaVersion = '',
    # Branch the pipeline runs on; must be the repository's default branch.
    [string] $TrunkBranch = 'main',
    [string] $PythonVersion = '',
    [string] $PythonMatrix = '',
    [string] $ImageNamespace = '',
    # Version of the first release when no v* tag exists; empty keeps the
    # release workflow default (1.0.0). Use for example 0.1.0 for a new project.
    [string] $InitialVersion = '',
    [string] $IntegrationPlatforms = '',
    # Python only. poetry (default, commit poetry.lock) or uv (commit uv.lock).
    [ValidateSet('poetry', 'uv')] [string] $PackageManager = 'poetry',
    # Python only. Empty lint means the pipeline default ruff check for the
    # package manager; empty format and type check commands skip those steps.
    [string] $LintCommand = '',
    [string] $FormatCommand = '',
    [string] $TypecheckCommand = '',
    # Optional review-model input for pr.yml. Consumers omit it (pipeline
    # default). The sandboxes pass the expression form
    # '${{ vars.SANDBOX_REVIEW_MODEL || ''claude-haiku-4-5'' }}'.
    [string] $ReviewModel = '',
    [string] $Path = '',
    [switch] $WhatIf
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$OutputEncoding = [System.Text.Encoding]::UTF8

$Owner = 'FroeFam'
$LabelSource = 'FroeFam/TalkingPointsSummary'
$PipelineLabels = @('semver: major', 'semver: minor', 'semver: patch', 'semver: unknown', 'skip-release')
$PipelineRoot = Split-Path -Parent $PSScriptRoot
$TemplateDir = Join-Path $PipelineRoot 'templates'
$RulesetFile = Join-Path $PipelineRoot 'ruleset-main.json'
if (-not $Path) { $Path = Join-Path 'D:\Code' $Repo }

$script:Actions = [System.Collections.Generic.List[object]]::new()
function Add-Result([string] $Area, [string] $Item, [string] $Result) {
    $script:Actions.Add([pscustomobject]@{ Area = $Area; Item = $Item; Result = $Result })
    Write-Host ('[{0}] {1}: {2}' -f $Area, $Item, $Result)
}
function Get-ChangeWord([string] $Verb) { if ($WhatIf) { "would $Verb" } else { $Verb } }

# ---------------------------------------------------------------------------
# gh helper: returns stdout text; throws on failure unless the HTTP status is
# listed in -Allow (then returns $null).
# ---------------------------------------------------------------------------
function Invoke-Gh {
    param([Parameter(Mandatory)] [string[]] $Arguments, [int[]] $Allow = @())
    $out = & gh @Arguments 2>&1
    $code = $LASTEXITCODE
    $global:LASTEXITCODE = 0
    $text = (@($out | ForEach-Object { "$_" }) -join "`n")
    if ($code -ne 0) {
        foreach ($s in $Allow) { if ($text -match "HTTP $s") { return $null } }
        throw "gh $($Arguments -join ' ') failed (exit $code): $text"
    }
    return $text
}
function Invoke-GhJson {
    param([Parameter(Mandatory)] [string[]] $Arguments, [int[]] $Allow = @())
    $t = Invoke-Gh -Arguments $Arguments -Allow $Allow
    if ($null -eq $t -or $t.Trim() -eq '') { return $null }
    return ($t | ConvertFrom-Json -NoEnumerate)
}
function Invoke-GhWithBody {
    param([Parameter(Mandatory)] [string] $Method, [Parameter(Mandatory)] [string] $Endpoint, [Parameter(Mandatory)] $Body)
    $tmp = [System.IO.Path]::GetTempFileName()
    try {
        [System.IO.File]::WriteAllText($tmp, ($Body | ConvertTo-Json -Depth 20 -Compress), [System.Text.UTF8Encoding]::new($false))
        Invoke-Gh -Arguments @('api', '-X', $Method, $Endpoint, '--input', $tmp) | Out-Null
    } finally { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
}

# Desired-is-subset-of-actual comparison (server responses carry extra fields).
function Test-Subset($Desired, $Actual) {
    if ($Desired -is [array]) {
        if ($Actual -isnot [array] -or $Actual.Count -ne $Desired.Count) { return $false }
        for ($i = 0; $i -lt $Desired.Count; $i++) { if (-not (Test-Subset $Desired[$i] $Actual[$i])) { return $false } }
        return $true
    }
    if ($Desired -is [System.Management.Automation.PSCustomObject]) {
        if ($Actual -isnot [System.Management.Automation.PSCustomObject]) { return $false }
        foreach ($p in $Desired.PSObject.Properties) {
            $a = $Actual.PSObject.Properties[$p.Name]
            if ($null -eq $a) { return $false }
            if (-not (Test-Subset $p.Value $a.Value)) { return $false }
        }
        return $true
    }
    return ("$Desired" -ceq "$Actual")
}

function ConvertTo-CompactJson([string] $Name, [string] $Json) {
    try { $v = $Json | ConvertFrom-Json -NoEnumerate } catch { throw "-$Name is not valid JSON: $Json" }
    return (ConvertTo-Json -InputObject $v -Depth 20 -Compress)
}

function Test-Ascii([string] $Text) { return ($Text -cmatch '^[\x00-\x7F]*$') }

# ---------------------------------------------------------------------------
# 1. Validate inputs
# ---------------------------------------------------------------------------
# The branch is written into workflow YAML, so allow only plain names (no glob
# or negation characters, which branch filters would interpret).
if ($TrunkBranch -cnotmatch '\A[A-Za-z0-9_][A-Za-z0-9._/-]*\z' -or $TrunkBranch -match '\.\.|//|[./]$|\.lock$') {
    throw "-TrunkBranch '$TrunkBranch' is not a supported branch name (letters, digits, . _ / - only)."
}
if ($JavaVersion -and $Language -ne 'java') { throw '-JavaVersion is only valid with -Language java.' }
if ($Language -eq 'java') {
    if (-not $JavaVersion) { $JavaVersion = '21' }
    if ($JavaVersion -cnotmatch '\A\d+(\.\d+){0,2}\z') { throw "-JavaVersion must be a version number such as 21 (got '$JavaVersion')." }
    if ($Solution -or $UnitTestProject -or $IntegrationTestProject -or $PythonVersion -or $PythonMatrix -or $IntegrationPlatforms -or $LintCommand -or $FormatCommand -or $TypecheckCommand -or $PackageManager -ne 'poetry') {
        throw '-Language java does not accept .NET or Python parameters.'
    }
} elseif ($Language -eq 'dotnet') {
    if (-not $Solution -or -not $UnitTestProject) { throw '-Language dotnet requires -Solution and -UnitTestProject.' }
    if ($DotnetSdkVersion -notmatch '^\d+\.\d+\.\d+$') { throw "-DotnetSdkVersion must be MAJOR.MINOR.PATCH (got '$DotnetSdkVersion')." }
    if ($PythonVersion -or $PythonMatrix -or $IntegrationPlatforms -or $LintCommand -or $FormatCommand -or $TypecheckCommand -or $PackageManager -ne 'poetry') {
        throw '-PythonVersion, -PythonMatrix, -IntegrationPlatforms, -PackageManager, -LintCommand, -FormatCommand and -TypecheckCommand are only valid with -Language python.'
    }
} else {
    if (-not $PythonVersion -or -not $PythonMatrix) { throw '-Language python requires -PythonVersion and -PythonMatrix.' }
    if ($Solution -or $UnitTestProject -or $IntegrationTestProject) { throw '-Solution, -UnitTestProject and -IntegrationTestProject are only valid with -Language dotnet.' }
    $PythonMatrix = ConvertTo-CompactJson 'PythonMatrix' $PythonMatrix
    if ($IntegrationPlatforms) { $IntegrationPlatforms = ConvertTo-CompactJson 'IntegrationPlatforms' $IntegrationPlatforms }
}
if ($Registry -eq 'dockerhub' -and -not $ImageNamespace) { throw '-Registry dockerhub requires -ImageNamespace.' }
if ($InitialVersion -and $InitialVersion -notmatch '^\d+\.\d+\.\d+$') { throw "-InitialVersion must be MAJOR.MINOR.PATCH (got '$InitialVersion')." }

$Images = ConvertTo-CompactJson 'Images' $Images
$imageList = @($Images | ConvertFrom-Json -NoEnumerate)
if ($imageList.Count -eq 1 -and $imageList[0] -is [array]) { $imageList = @($imageList[0]) }
if ($imageList.Count -eq 0) { throw '-Images must be a non-empty JSON array.' }
foreach ($img in $imageList) {
    foreach ($k in 'name', 'dockerfile', 'context', 'platforms', 'title') {
        if ($null -eq $img.PSObject.Properties[$k]) { throw "Every -Images entry needs '$k' ($($img | ConvertTo-Json -Compress))." }
    }
    if (@($img.platforms).Count -eq 0) { throw "Image '$($img.name)' has no platforms." }
    if ($null -ne $img.PSObject.Properties['build-args']) {
        foreach ($buildArg in @($img.'build-args')) {
            if ($buildArg -isnot [string] -or $buildArg -cnotmatch '\A[A-Za-z_][A-Za-z0-9_]*=[^\r\n"]*\z') {
                throw "Image '$($img.name)': each build-args entry must be a NAME=value string without quotes or line breaks."
            }
            if (($buildArg -split '=', 2)[0] -cin 'VERSION', 'COMMIT_SHA') {
                throw "Image '$($img.name)': build-args must not set VERSION or COMMIT_SHA."
            }
        }
    }
}

# Quote the branch only where YAML would otherwise read it as a non-string, so
# the generated callers of existing consumers stay byte-identical.
$trunkYaml = if ($TrunkBranch -match '\A(true|false|null|yes|no|on|off|y|n)\z' -or $TrunkBranch -match '\A[0-9._]') { "'$TrunkBranch'" } else { $TrunkBranch }

$values = [ordered]@{
    Repo                   = $Repo
    TrunkBranch            = $trunkYaml
    JavaVersion            = $JavaVersion
    Solution               = $Solution
    UnitTestProject        = $UnitTestProject
    IntegrationTestProject = $IntegrationTestProject
    PythonVersion          = $PythonVersion
    PythonMatrix           = $PythonMatrix
    IntegrationPlatforms   = $IntegrationPlatforms
    Registry               = $Registry
    ImageNamespace         = $ImageNamespace
    InitialVersion         = $InitialVersion
    Images                 = $Images
    ReviewModel            = $ReviewModel
    # Written only when it differs from the pipeline default, so re-running
    # the script on an existing poetry consumer leaves its callers unchanged.
    PackageManagerInput    = $(if ($PackageManager -eq 'poetry') { '' } else { $PackageManager })
    LintCommand            = $LintCommand
    FormatCommand          = $FormatCommand
    TypecheckCommand       = $TypecheckCommand
    LanguageIdioms         = @{ dotnet = 'C# / .NET'; python = 'Python'; java = 'Java' }[$Language]
}
foreach ($k in $values.Keys) {
    if (-not (Test-Ascii $values[$k])) { throw "-$k contains non-ASCII characters." }
}
foreach ($k in 'PythonVersion', 'PythonMatrix', 'IntegrationPlatforms', 'Images', 'LintCommand', 'FormatCommand', 'TypecheckCommand') {
    if ($values[$k].Contains("'")) { throw "-$k must not contain a single quote (it is written inside a single-quoted YAML scalar)." }
}

# ---------------------------------------------------------------------------
# 2. Validate gh auth, repository and local clone
# ---------------------------------------------------------------------------
& gh auth status *> $null
if ($LASTEXITCODE -ne 0) { throw 'gh is not authenticated. Run gh auth login first.' }
$global:LASTEXITCODE = 0

$repoInfo = Invoke-GhJson -Arguments @('api', "repos/$Owner/$Repo") -Allow 404
if ($null -eq $repoInfo) { throw "Repository $Owner/$Repo does not exist (create or transfer it first)." }
if ($repoInfo.full_name -ne "$Owner/$Repo") { throw "repos/$Owner/$Repo resolves to $($repoInfo.full_name) (renamed or transferred); use the current name." }
$isPrivate = [bool] $repoInfo.private
$repoId = $repoInfo.id
# The "Main" ruleset (~DEFAULT_BRANCH) and the workflow_run and
# pull_request_target callers all act on the default branch.
if ($repoInfo.default_branch -cne $TrunkBranch) {
    throw "-TrunkBranch '$TrunkBranch' is not the default branch of $Owner/$Repo (which is '$($repoInfo.default_branch)'). Change the default branch or pass -TrunkBranch."
}

if (-not (Test-Path -LiteralPath (Join-Path $Path '.git'))) { throw "Local clone not found at $Path (pass -Path)." }
$origin = (& git -C $Path remote get-url origin 2>$null)
$global:LASTEXITCODE = 0
if ("$origin" -notmatch [regex]::Escape("$Owner/$Repo")) { Write-Warning "origin of $Path is '$origin', expected $Owner/$Repo." }

Write-Host ("Target: {0}/{1} ({2}, id {3}), clone {4}{5}" -f $Owner, $Repo, $(if ($isPrivate) { 'private' } else { 'public' }), $repoId, $Path, $(if ($WhatIf) { ' [WhatIf]' } else { '' }))

# ---------------------------------------------------------------------------
# 3. Local files
# ---------------------------------------------------------------------------
function Expand-Template([string] $Name) {
    $raw = [System.IO.File]::ReadAllText((Join-Path $TemplateDir $Name))
    $out = [System.Collections.Generic.List[string]]::new()
    foreach ($line in ($raw -replace "`r`n", "`n").TrimEnd("`n").Split("`n")) {
        $tokens = [regex]::Matches($line, '\{\{\??([A-Za-z]+)\}\}') | ForEach-Object { $_.Groups[1].Value }
        $drop = $false
        foreach ($t in $tokens) {
            if (-not $values.Contains($t)) { throw "Template $Name uses unknown token {{$t}}." }
            if ([string]::IsNullOrEmpty($values[$t])) { $drop = $true }
        }
        if ($drop) { continue }
        $line = [regex]::Replace($line, '\{\{\?[A-Za-z]+\}\}', '')
        $line = [regex]::Replace($line, '\{\{([A-Za-z]+)\}\}', { param($m) $values[$m.Groups[1].Value] })
        $out.Add($line)
    }
    return (($out -join "`n") + "`n")
}

function Write-RepoFile([string] $RelPath, [string] $Content, [switch] $SeedOnly) {
    $full = Join-Path $Path $RelPath
    if (-not (Test-Ascii $Content)) { throw "Generated $RelPath is not ASCII." }
    if (Test-Path -LiteralPath $full) {
        $existing = ([System.IO.File]::ReadAllText($full)) -replace "`r`n", "`n"
        if ($existing -ceq $Content) { Add-Result 'file' $RelPath 'no change'; return }
        if ($SeedOnly) { Add-Result 'file' $RelPath 'exists (differs from seed), left unchanged'; return }
        if (-not $WhatIf) { [System.IO.File]::WriteAllText($full, $Content, [System.Text.UTF8Encoding]::new($false)) }
        Add-Result 'file' $RelPath (Get-ChangeWord 'update')
        return
    }
    if (-not $WhatIf) {
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $full) | Out-Null
        [System.IO.File]::WriteAllText($full, $Content, [System.Text.UTF8Encoding]::new($false))
    }
    Add-Result 'file' $RelPath (Get-ChangeWord 'create')
}

$callers = [ordered]@{
    'pr.yml'               = "pr.$Language.yml"
    'classify-pr.yml'      = 'classify-pr.yml'
    'label-gate.yml'       = 'label-gate.yml'
    'automerge.yml'        = 'automerge.yml'
    'main.yml'             = "main.$Language.yml"
    'claude-comments.yml'  = 'claude-comments.yml'
    'ci-failure-alert.yml' = 'ci-failure-alert.yml'
}
foreach ($c in $callers.Keys) { Write-RepoFile ".github/workflows/$c" (Expand-Template $callers[$c]) }

Write-RepoFile '.github/semver-rules.md' (Expand-Template 'semver-rules.md') -SeedOnly
Write-RepoFile '.github/review-prompt.md' (Expand-Template 'review-prompt.md') -SeedOnly
Write-RepoFile '.github/CODEOWNERS' (Expand-Template 'CODEOWNERS') -SeedOnly

# dependabot.yml: language ecosystem (nuget, pip for poetry, uv), docker per Dockerfile directory that
# exists in the clone, github-actions; weekly with non-major groups (TPS/WoL form).
#
# dotnet repos also get ignore rules that hold Dependabot on the .NET major the
# repo targets (SDK/runtime images and the packages that track the .NET major),
# and a global.json so local, CI and Docker builds share one SDK major. A .NET
# major upgrade is a deliberate migration, not a Dependabot PR.
$dotnetMajor = ($DotnetSdkVersion -split '\.')[0]
$nextDotnetMajor = [int]$dotnetMajor + 1
function Get-DependabotBlock([string] $Ecosystem, [string] $Directory, [string] $Group, [string[]] $Extra = @()) {
    @(
        "  - package-ecosystem: $Ecosystem"
        "    directory: $Directory"
        '    schedule:'
        '      interval: weekly'
        "    target-branch: $trunkYaml"
        '    groups:'
        "      $Group-non-major:"
        '        update-types:'
        '          - minor'
        '          - patch'
        $Extra
    ) -join "`n"
}
function Get-DotnetIgnore([string] $Comment, [string[]] $Names, [string] $Versions) {
    @(
        "    # $Comment"
        '    ignore:'
        foreach ($n in $Names) {
            "      - dependency-name: ""$n"""
            "        versions: [""$Versions""]"
        }
    )
}
$nugetIgnore = @()
$dockerIgnore = @()
if ($Language -eq 'dotnet') {
    $nugetIgnore = Get-DotnetIgnore ("Packages whose major version tracks the .NET major. Hold at $dotnetMajor.x until a deliberate .NET $nextDotnetMajor migration (TargetFramework, global.json, Dockerfile images), then remove. Add EF Core, Npgsql and similar packages here if the repo uses them.") `
        @('Microsoft.AspNetCore.*', 'Microsoft.Extensions.*', 'Microsoft.EntityFrameworkCore*') ">=$nextDotnetMajor"
    $dockerIgnore = Get-DotnetIgnore ("Keep the SDK and runtime images on .NET $dotnetMajor. Both name forms are listed so either way Dependabot reports an image is matched.") `
        @('dotnet/sdk', 'dotnet/aspnet', 'mcr.microsoft.com/dotnet/sdk', 'mcr.microsoft.com/dotnet/aspnet') ">=$nextDotnetMajor"
    $globalJson = "{`n  `"sdk`": {`n    `"version`": `"$DotnetSdkVersion`",`n    `"rollForward`": `"latestFeature`",`n    `"allowPrerelease`": false`n  }`n}`n"
    Write-RepoFile 'global.json' $globalJson -SeedOnly
    foreach ($img in $imageList) {
        $df = Join-Path $Path ($img.dockerfile -replace '\\', '/')
        if ((Test-Path -LiteralPath $df) -and -not (Select-String -LiteralPath $df -Pattern 'global\.json' -Quiet)) {
            Write-Warning "$($img.dockerfile) does not COPY global.json, so Docker builds ignore the SDK pin. Add it next to the Directory.Build.props COPY."
        }
    }
}
# java repos hold the JDK of their images, for the same reason: a new Java
# version is a deliberate migration. In maven:<maven>-eclipse-temurin-<jdk> tags
# Dependabot treats the JDK as a build number, so no version range or update type
# can hold it and the whole image is ignored.
if ($Language -eq 'java') {
    $javaParts = $JavaVersion -split '\.'
    $javaMajor = [int]$(if ($javaParts[0] -eq '1' -and $javaParts.Count -gt 1) { $javaParts[1] } else { $javaParts[0] })
    $dockerIgnore = @(
        "    # Keep the images on Java $javaMajor until a deliberate migration (java-version in the"
        '    # workflows, the pom.xml release and the Dockerfile images). The maven image is'
        '    # ignored entirely because its tags carry the Java version as a suffix.'
        '    ignore:'
        '      - dependency-name: "maven"'
        foreach ($n in 'eclipse-temurin', 'amazoncorretto') {
            "      - dependency-name: ""$n"""
            "        versions: ["">=$($javaMajor + 1)""]"
        }
    )
}
$blocks = [System.Collections.Generic.List[string]]::new()
if ($Language -eq 'dotnet') { $blocks.Add((Get-DependabotBlock 'nuget' '/' 'nuget' $nugetIgnore)) }
elseif ($Language -eq 'java') { $blocks.Add((Get-DependabotBlock 'maven' '/' 'maven')) }
elseif ($PackageManager -eq 'uv') { $blocks.Add((Get-DependabotBlock 'uv' '/' 'uv')) }
else { $blocks.Add((Get-DependabotBlock 'pip' '/' 'pip')) }
$dockerDirs = @($imageList | Where-Object { Test-Path -LiteralPath (Join-Path $Path $_.dockerfile) } |
        ForEach-Object { $d = (Split-Path -Parent ($_.dockerfile -replace '\\', '/')) -replace '\\', '/'; if ($d) { "/$d" } else { '/' } } |
        Select-Object -Unique)
foreach ($d in $dockerDirs) { $blocks.Add((Get-DependabotBlock 'docker' $d 'docker' $dockerIgnore)) }
$blocks.Add((Get-DependabotBlock 'github-actions' '/' 'actions'))
$dependabot = "version: 2`nupdates:`n" + ($blocks -join "`n`n") + "`n"
Write-RepoFile '.github/dependabot.yml' $dependabot -SeedOnly
# An existing file is never rewritten, so point out entries (for example ones
# inherited from an upstream fork) that would not target the trunk.
$dependabotFile = Join-Path $Path '.github/dependabot.yml'
if (Test-Path -LiteralPath $dependabotFile) {
    $existingText = [System.IO.File]::ReadAllText($dependabotFile)
    $entries = [regex]::Matches($existingText, '(?m)^\s*(?:-\s*)?package-ecosystem:').Count
    $targets = @([regex]::Matches($existingText, '(?m)^\s*(?:-\s*)?target-branch:\s*["'']?([^"''\s#]+)') | ForEach-Object { $_.Groups[1].Value })
    # Without target-branch Dependabot uses the default branch, which is the trunk.
    if ($entries -gt 0 -and @($targets | Where-Object { $_ -cne $TrunkBranch }).Count -gt 0) {
        Write-Warning ".github/dependabot.yml already exists and has a target-branch other than $TrunkBranch. Edit it by hand."
    }
}

# ---------------------------------------------------------------------------
# 4. Labels (copied from TPS, descriptions made ASCII)
# ---------------------------------------------------------------------------
$srcLabels = @(Invoke-GhJson -Arguments @('api', "repos/$LabelSource/labels?per_page=100"))
if ($srcLabels.Count -eq 1 -and $srcLabels[0] -is [array]) { $srcLabels = @($srcLabels[0]) }
$dstLabels = @(Invoke-GhJson -Arguments @('api', "repos/$Owner/$Repo/labels?per_page=100"))
if ($dstLabels.Count -eq 1 -and $dstLabels[0] -is [array]) { $dstLabels = @($dstLabels[0]) }
foreach ($ln in $PipelineLabels) {
    $src = $srcLabels | Where-Object name -CEQ $ln | Select-Object -First 1
    if (-not $src) { throw "Label '$ln' not found in $LabelSource." }
    $desc = ("$($src.description)" -replace [char]0x2014, '--' -replace [char]0x2013, '-') -replace '[^\x00-\x7F]', ''
    $color = "$($src.color)".ToLowerInvariant()
    $dst = $dstLabels | Where-Object name -CEQ $ln | Select-Object -First 1
    if (-not $dst) {
        if (-not $WhatIf) { Invoke-Gh -Arguments @('api', '-X', 'POST', "repos/$Owner/$Repo/labels", '-f', "name=$ln", '-f', "color=$color", '-f', "description=$desc") | Out-Null }
        Add-Result 'label' $ln (Get-ChangeWord 'create')
    } elseif ("$($dst.color)".ToLowerInvariant() -ne $color -or "$($dst.description)" -cne $desc) {
        if (-not $WhatIf) { Invoke-Gh -Arguments @('api', '-X', 'PATCH', "repos/$Owner/$Repo/labels/$([uri]::EscapeDataString($ln))", '-f', "color=$color", '-f', "description=$desc") | Out-Null }
        Add-Result 'label' $ln (Get-ChangeWord 'update')
    } else { Add-Result 'label' $ln 'no change' }
}

# ---------------------------------------------------------------------------
# 5. Repository settings, workflow permissions, fork and Actions policies
# ---------------------------------------------------------------------------
$desiredSettings = [ordered]@{ allow_auto_merge = $true; delete_branch_on_merge = $false; allow_merge_commit = $true; allow_squash_merge = $true; allow_rebase_merge = $true; has_wiki = $false }
$diff = @($desiredSettings.Keys | Where-Object { [bool] $repoInfo.$_ -ne $desiredSettings[$_] })
if ($diff.Count -eq 0) { Add-Result 'settings' 'repository' 'no change' } else {
    if (-not $WhatIf) {
        $ghArgs = @('api', '-X', 'PATCH', "repos/$Owner/$Repo")
        foreach ($k in $diff) { $ghArgs += @('-F', "$k=$($desiredSettings[$k].ToString().ToLowerInvariant())") }
        Invoke-Gh -Arguments $ghArgs | Out-Null
    }
    Add-Result 'settings' "repository ($($diff -join ', '))" (Get-ChangeWord 'update')
}

$wf = Invoke-GhJson -Arguments @('api', "repos/$Owner/$Repo/actions/permissions/workflow")
if ($wf.default_workflow_permissions -eq 'read') { Add-Result 'settings' 'default workflow permissions read' 'no change' } else {
    if (-not $WhatIf) { Invoke-Gh -Arguments @('api', '-X', 'PUT', "repos/$Owner/$Repo/actions/permissions/workflow", '-f', 'default_workflow_permissions=read') | Out-Null }
    Add-Result 'settings' 'default workflow permissions read' (Get-ChangeWord 'update')
}

if ($isPrivate) { Add-Result 'settings' 'fork approval policy' 'skipped (private repository)' } else {
    $fp = Invoke-GhJson -Arguments @('api', "repos/$Owner/$Repo/actions/permissions/fork-pr-contributor-approval")
    if ($fp.approval_policy -eq 'all_external_contributors') { Add-Result 'settings' 'fork approval policy all_external_contributors' 'no change' } else {
        if (-not $WhatIf) { Invoke-Gh -Arguments @('api', '-X', 'PUT', "repos/$Owner/$Repo/actions/permissions/fork-pr-contributor-approval", '-f', 'approval_policy=all_external_contributors') | Out-Null }
        Add-Result 'settings' "fork approval policy all_external_contributors (was $($fp.approval_policy))" (Get-ChangeWord 'update')
    }
}

# GitHub blocks pull_request_target in public repositories unless an Actions
# policy allows it, and classify-pr.yml needs that event. The policy is scoped
# to that one workflow file.
if ($isPrivate) { Add-Result 'settings' 'Actions policy for Classify PR' 'skipped (private repository)' } else {
    $policy = [pscustomobject]@{
        name        = 'Allow pull_request_target for Classify PR'
        enforcement = 'active'
        conditions  = [pscustomobject]@{ workflow_path = [pscustomobject]@{ include = @('.github/workflows/classify-pr.yml'); exclude = @() } }
        rules       = @([pscustomobject]@{ type = 'restrict_action_events'; parameters = [pscustomobject]@{ allowed_events = @('pull_request_target') } })
    }
    $policies = "repos/$Owner/$Repo/actions/policies"
    $found = @((Invoke-GhJson -Arguments @('api', "$($policies)?per_page=100")).policies | Where-Object name -CEQ $policy.name)
    if ($found.Count -gt 1) { throw "More than one Actions policy named '$($policy.name)' exists; resolve manually." }
    if ($found.Count -eq 0) {
        if (-not $WhatIf) { Invoke-GhWithBody -Method POST -Endpoint $policies -Body $policy }
        Add-Result 'settings' 'Actions policy for Classify PR' (Get-ChangeWord 'create')
    } else {
        $id = $found[0].id
        $current = Invoke-GhJson -Arguments @('api', "$policies/$id")
        if (Test-Subset $policy $current) { Add-Result 'settings' "Actions policy for Classify PR (id $id)" 'no change' } else {
            if (-not $WhatIf) { Invoke-GhWithBody -Method PUT -Endpoint "$policies/$id" -Body $policy }
            Add-Result 'settings' "Actions policy for Classify PR (id $id)" (Get-ChangeWord 'update')
        }
    }
}

# ---------------------------------------------------------------------------
# 5b. Security features: Dependabot alerts and security updates everywhere;
# secret scanning, push protection, private vulnerability reporting and
# CodeQL default setup on public repositories only (private repositories
# need paid GitHub Advanced Security for those).
# ---------------------------------------------------------------------------
# GET vulnerability-alerts answers 204 when enabled and 404 when disabled.
if ($null -ne (Invoke-Gh -Arguments @('api', "repos/$Owner/$Repo/vulnerability-alerts") -Allow 404)) { Add-Result 'security' 'Dependabot alerts' 'no change' } else {
    if (-not $WhatIf) { Invoke-Gh -Arguments @('api', '-X', 'PUT', "repos/$Owner/$Repo/vulnerability-alerts") | Out-Null }
    Add-Result 'security' 'Dependabot alerts' (Get-ChangeWord 'enable')
}

$asf = Invoke-GhJson -Arguments @('api', "repos/$Owner/$Repo/automated-security-fixes") -Allow 404
if ($null -ne $asf -and $asf.enabled) { Add-Result 'security' 'Dependabot security updates' 'no change' } else {
    if (-not $WhatIf) { Invoke-Gh -Arguments @('api', '-X', 'PUT', "repos/$Owner/$Repo/automated-security-fixes") | Out-Null }
    Add-Result 'security' 'Dependabot security updates' (Get-ChangeWord 'enable')
}

if ($isPrivate) { Add-Result 'security' 'secret scanning, push protection, vulnerability reporting, CodeQL' 'skipped (private repository)' } else {
    function Get-SecurityStatus([string] $Name) {
        $sa = $repoInfo.PSObject.Properties['security_and_analysis']
        if ($null -eq $sa -or $null -eq $sa.Value) { return '' }
        $p = $sa.Value.PSObject.Properties[$Name]
        if ($null -eq $p) { return '' }
        return "$($p.Value.status)"
    }
    $scanning = [ordered]@{}
    foreach ($k in 'secret_scanning', 'secret_scanning_push_protection') {
        if ((Get-SecurityStatus $k) -ne 'enabled') { $scanning[$k] = @{ status = 'enabled' } }
    }
    if ($scanning.Count -eq 0) { Add-Result 'security' 'secret scanning and push protection' 'no change' } else {
        if (-not $WhatIf) { Invoke-GhWithBody -Method PATCH -Endpoint "repos/$Owner/$Repo" -Body @{ security_and_analysis = $scanning } }
        Add-Result 'security' "secret scanning ($($scanning.Keys -join ', '))" (Get-ChangeWord 'enable')
    }

    $pvr = Invoke-GhJson -Arguments @('api', "repos/$Owner/$Repo/private-vulnerability-reporting")
    if ($pvr.enabled) { Add-Result 'security' 'private vulnerability reporting' 'no change' } else {
        if (-not $WhatIf) { Invoke-Gh -Arguments @('api', '-X', 'PUT', "repos/$Owner/$Repo/private-vulnerability-reporting") | Out-Null }
        Add-Result 'security' 'private vulnerability reporting' (Get-ChangeWord 'enable')
    }

    $codeql = Invoke-GhJson -Arguments @('api', "repos/$Owner/$Repo/code-scanning/default-setup")
    if ($codeql.state -eq 'configured') { Add-Result 'security' 'CodeQL default setup' 'no change' } else {
        if (-not $WhatIf) { Invoke-Gh -Arguments @('api', '-X', 'PATCH', "repos/$Owner/$Repo/code-scanning/default-setup", '-f', 'state=configured', '-f', 'query_suite=default') | Out-Null }
        Add-Result 'security' 'CodeQL default setup' (Get-ChangeWord 'enable')
    }
}

# ---------------------------------------------------------------------------
# 6. Ruleset "Main"
# ---------------------------------------------------------------------------
$ruleset = [System.IO.File]::ReadAllText($RulesetFile) | ConvertFrom-Json
if ($isPrivate) { $ruleset.bypass_actors = [object[]] @() }
$existingSets = @(Invoke-GhJson -Arguments @('api', "repos/$Owner/$Repo/rulesets?per_page=100"))
if ($existingSets.Count -eq 1 -and $existingSets[0] -is [array]) { $existingSets = @($existingSets[0]) }
$match = @($existingSets | Where-Object { $_.source_type -eq 'Repository' -and $_.name -ieq $ruleset.name })
if ($match.Count -gt 1) { throw "More than one repository ruleset named '$($ruleset.name)' (case-insensitive) exists; resolve manually." }
if ($match.Count -eq 0) {
    if (-not $WhatIf) { Invoke-GhWithBody -Method POST -Endpoint "repos/$Owner/$Repo/rulesets" -Body $ruleset }
    Add-Result 'ruleset' $ruleset.name (Get-ChangeWord 'create')
} else {
    $id = $match[0].id
    $current = Invoke-GhJson -Arguments @('api', "repos/$Owner/$Repo/rulesets/$id")
    if (Test-Subset $ruleset $current) { Add-Result 'ruleset' "$($ruleset.name) (id $id)" 'no change' } else {
        if (-not $WhatIf) { Invoke-GhWithBody -Method PUT -Endpoint "repos/$Owner/$Repo/rulesets/$id" -Body $ruleset }
        Add-Result 'ruleset' "$($ruleset.name) (id $id)" (Get-ChangeWord 'update')
    }
}
$others = @($existingSets | Where-Object { $_.source_type -eq 'Repository' -and $_.name -ine $ruleset.name })
foreach ($o in $others) { Write-Warning "Other repository ruleset '$($o.name)' (id $($o.id)) exists; review it manually (this script never deletes)." }

# ---------------------------------------------------------------------------
# 7. Org secrets and variables (names only; values are never read)
# ---------------------------------------------------------------------------
function Add-OrgScope([string] $Kind, [string] $ListEndpoint, [string] $Property, [string] $ItemBase) {
    $resp = Invoke-GhJson -Arguments @('api', "$($ListEndpoint)?per_page=100")
    foreach ($s in @($resp.$Property)) {
        $n = $s.name
        if ($n -like 'DOCKER_*' -and $Registry -ne 'dockerhub') { Add-Result $Kind $n 'skipped (registry is not dockerhub)'; continue }
        if ($s.visibility -ne 'selected') { Add-Result $Kind $n "skipped (visibility $($s.visibility))"; continue }
        $repos = Invoke-GhJson -Arguments @('api', "$ItemBase/$n/repositories?per_page=100")
        if (@($repos.repositories | Where-Object id -EQ $repoId).Count -gt 0) { Add-Result $Kind $n 'no change'; continue }
        if (-not $WhatIf) { Invoke-Gh -Arguments @('api', '-X', 'PUT', "$ItemBase/$n/repositories/$repoId") | Out-Null }
        Add-Result $Kind $n (Get-ChangeWord 'add repository')
    }
}
Add-OrgScope 'actions secret' "orgs/$Owner/actions/secrets" 'secrets' "orgs/$Owner/actions/secrets"
Add-OrgScope 'dependabot secret' "orgs/$Owner/dependabot/secrets" 'secrets' "orgs/$Owner/dependabot/secrets"
Add-OrgScope 'variable' "orgs/$Owner/actions/variables" 'variables' "orgs/$Owner/actions/variables"

# ---------------------------------------------------------------------------
# 8. Summary and next steps
# ---------------------------------------------------------------------------
$changed = @($script:Actions | Where-Object { $_.Result -match '^(would )?(create|update|add repository)' })
Write-Host ''
Write-Host ('Summary for {0}/{1}{2}: {3} item(s) checked, {4} {5}.' -f $Owner, $Repo, $(if ($WhatIf) { ' [WhatIf]' } else { '' }), $script:Actions.Count, $changed.Count, $(if ($WhatIf) { 'would change' } else { 'changed' }))
$script:Actions | Format-Table -AutoSize | Out-String -Width 200 | Write-Host
if ($changed.Count -eq 0) { Write-Host 'No change: the repository already matches the pipeline configuration.' }

Write-Host @"
Next steps (this script never commits or pushes):
  1. Review the local changes in $Path (git status; git diff) and edit the
     .github/semver-rules.md and .github/review-prompt.md seeds for the project.
  2. Commit the callers on a branch, push it and open the cutover PR to $TrunkBranch.
  3. On a repository's FIRST pipeline PR, Classify PR cannot run yet (it needs
     classify-pr.yml on $TrunkBranch), so add the semver label manually through REST:
       gh api -X POST repos/$Owner/$Repo/issues/<n>/labels -f 'labels[]=semver: <level>'
  4. If a failing label-gate check keeps the PR blocked after the labels are
     corrected, re-run the failed Label Gate run
     (gh run rerun <id> --failed) and wait for mergeStateStatus CLEAN
     (gh pr view <n> -R $Owner/$Repo --json mergeStateStatus). gh run rerun
     reuses the workflow SHA of the original run, so push a new commit after
     changing workflow files instead.
  5. Merge with gh pr merge <n> --merge; the Main Pipeline then publishes images
     and, when a merged PR exists since the last tag, cuts a release.
"@
