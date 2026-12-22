# Runs the onboarding script with -WhatIf and a stand-in gh, plus the image
# planning step of release.yml. No network and no GitHub changes.

BeforeAll {
    $script:Root = Split-Path -Parent $PSScriptRoot
    $script:Script = Join-Path $PSScriptRoot 'New-ConsumerRepo.ps1'
    $script:Image = '[{"name":"app","dockerfile":"Dockerfile","context":".","platforms":["linux/amd64","linux/arm64"],"title":"App","build-args":["RELEASE=prod"]}]'

    # Runs the script in-process with a fake gh. Without -WhatIf the generated
    # files are written; every GitHub write call is only recorded by the fake.
    function Invoke-Onboarding {
        param([hashtable]$Parameters, [string]$DefaultBranch = 'main', [switch]$Write, [switch]$CaptureHost)

        $clone = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Force -Path (Join-Path $clone '.git') | Out-Null
        Set-Content -Path (Join-Path $clone 'Dockerfile') -Value 'FROM scratch'

        $global:FakeDefaultBranch = $DefaultBranch
        function global:gh {
            $line = $args -join ' '
            $global:LASTEXITCODE = 0
            if ($line -eq 'auth status') { return }
            if ($line -match '^api repos/FroeFam/Sample$') {
                return (@{ full_name = 'FroeFam/Sample'; private = $true; id = 1; default_branch = $global:FakeDefaultBranch
                        allow_auto_merge = $true; delete_branch_on_merge = $false; allow_merge_commit = $true; allow_squash_merge = $true; allow_rebase_merge = $true; has_wiki = $false } | ConvertTo-Json -Compress)
            }
            if ($line -match 'TalkingPointsSummary/labels') {
                return (ConvertTo-Json -Compress -InputObject @('semver: major', 'semver: minor', 'semver: patch', 'semver: unknown', 'skip-release' |
                            ForEach-Object { @{ name = $_; color = 'ffffff'; description = 'd' } }))
            }
            if ($line -match 'labels\?|rulesets\?') { return '[]' }
            if ($line -match 'orgs/') { return '{"secrets":[],"variables":[]}' }
            if ($line -match 'permissions/workflow') { return '{"default_workflow_permissions":"read"}' }
            if ($line -match 'automated-security-fixes') { return '{"enabled":true}' }
            return '{}'
        }
        function global:git { $global:LASTEXITCODE = 0; 'https://github.com/FroeFam/Sample.git' }
        try {
            $output = & $script:Script -Repo Sample -Registry ghcr -Path $clone -WhatIf:(-not $Write) @Parameters -WarningAction SilentlyContinue 6>&1
        } finally {
            Remove-Item Function:\gh, Function:\git
        }
        if ($CaptureHost) { return @($output | ForEach-Object { "$_" }) }
        return $clone
    }
    function Read-Caller([string]$Clone, [string]$Name) {
        Get-Content -Raw -Path (Join-Path $Clone ".github/$Name")
    }
}

Describe 'New-ConsumerRepo java' {
    BeforeAll {
        $script:Clone = Invoke-Onboarding -Write -DefaultBranch 'trunk' -Parameters @{ Language = 'java'; Images = $script:Image; TrunkBranch = 'trunk' }
    }
    It 'writes java callers that trigger on the trunk' {
        foreach ($f in 'workflows/pr.yml', 'workflows/main.yml') {
            $t = Read-Caller $script:Clone $f
            $t | Should -Match 'language: java'
            $t | Should -Match "java-version: '21'"
            $t | Should -Match 'branches:\n      - trunk\n'
            $t | Should -Not -Match '\{\{[?A-Za-z]'
        }
        Read-Caller $script:Clone 'workflows/automerge.yml' | Should -Match 'branches:\n      - trunk\n'
    }
    It 'keeps the build args in main.yml' {
        Read-Caller $script:Clone 'workflows/main.yml' | Should -Match '"build-args":\["RELEASE=prod"\]'
    }
    It 'seeds maven, docker and github-actions against the trunk' {
        $d = Read-Caller $script:Clone 'dependabot.yml'
        foreach ($e in 'maven', 'docker', 'github-actions') { $d | Should -Match "package-ecosystem: $e\n" }
        ([regex]::Matches($d, 'target-branch: trunk')).Count | Should -Be 3
        Read-Caller $script:Clone 'review-prompt.md' | Should -Match 'Java idioms'
    }
    It 'holds the Java version of the docker images' {
        $d = Read-Caller $script:Clone 'dependabot.yml'
        $docker = [regex]::Match($d, '(?s)package-ecosystem: docker\n.*?(?=\n\n|\z)').Value
        $docker | Should -Match 'dependency-name: "maven"\n      - dependency-name: "eclipse-temurin"\n        versions: \[">=22"\]'
        ([regex]::Matches($d, '(?m)^    ignore:')).Count | Should -Be 1
    }
    It 'holds the version passed as -JavaVersion <Version>' -ForEach @(
        @{ Version = '25'; Next = '26' }
        @{ Version = '1.8'; Next = '9' }
    ) {
        $c = Invoke-Onboarding -Write -Parameters @{ Language = 'java'; Images = $script:Image; JavaVersion = $Version }
        Read-Caller $c 'dependabot.yml' | Should -Match "versions: \["">=$Next""\]"
    }
    It 'seeds no global.json' {
        Join-Path $script:Clone 'global.json' | Should -Not -Exist
    }
}

Describe 'New-ConsumerRepo validation' {
    It 'defaults the trunk to main and leaves it unquoted' {
        $c = Invoke-Onboarding -Write -Parameters @{ Language = 'java'; Images = $script:Image }
        Read-Caller $c 'workflows/main.yml' | Should -Match 'branches:\n      - main\n'
    }
    It 'quotes a branch name YAML would not read as a string' {
        $c = Invoke-Onboarding -Write -DefaultBranch '2.0' -Parameters @{ Language = 'java'; Images = $script:Image; TrunkBranch = '2.0' }
        Read-Caller $c 'workflows/main.yml' | Should -Match "- '2\.0'"
    }
    It 'rejects a trunk that is not the default branch' {
        { Invoke-Onboarding -Parameters @{ Language = 'java'; Images = $script:Image; TrunkBranch = 'trunk' } } | Should -Throw '*not the default branch*'
    }
    It 'rejects the branch name <_>' -ForEach @('a b', 'release/*', '!main', 'a..b', "x'y", 'end/') {
        { Invoke-Onboarding -Parameters @{ Language = 'java'; Images = $script:Image; TrunkBranch = $_ } } | Should -Throw '*not a supported branch name*'
    }
    It 'rejects other-language parameters for java' {
        { Invoke-Onboarding -Parameters @{ Language = 'java'; Images = $script:Image; PythonVersion = '3.14' } } | Should -Throw '*does not accept*'
    }
    It 'rejects reserved or malformed build args <_>' -ForEach @('VERSION=1', 'COMMIT_SHA=x', 'NOVALUE', 'A="b"') {
        $img = ConvertTo-Json -Compress -Depth 5 -InputObject @(@{ name = 'a'; dockerfile = 'Dockerfile'; context = '.'; platforms = @('linux/amd64'); title = 'A'; 'build-args' = @($_) })
        { Invoke-Onboarding -Parameters @{ Language = 'java'; Images = $img } } | Should -Throw '*build-args*'
    }
}

Describe 'New-ConsumerRepo messages' {
    It 'names the trunk in the next steps and leaves no stand-ins behind' {
        $p = @{ Language = 'java'; Images = $script:Image; TrunkBranch = 'trunk' }
        $out = Invoke-Onboarding -DefaultBranch 'trunk' -Parameters $p -CaptureHost
        ($out -join "`n") | Should -Match 'open the cutover PR to trunk\.'
        Get-Command gh, git -CommandType Function -ErrorAction SilentlyContinue | Should -BeNullOrEmpty
    }
}

Describe 'release.yml image plan' {
    BeforeAll {
        # The run block of the "Plan image builds" step, taken from the workflow itself.
        $lines = (Get-Content -Raw (Join-Path $script:Root '.github/workflows/release.yml')) -replace "`r`n", "`n" -split "`n"
        $start = ($lines | Select-String -SimpleMatch 'name: Plan image builds').LineNumber
        while ($lines[$start] -notmatch '^\s+run: \|$') { $start++ }
        $body = for ($i = $start + 1; $i -lt $lines.Count -and ($lines[$i] -eq '' -or $lines[$i] -match '^ {10}'); $i++) { $lines[$i] -replace '^ {10}', '' }
        $script:Plan = [scriptblock]::Create($body -join "`n")

        function Invoke-Plan([string]$Images) {
            $env:IMAGES = $Images; $env:REGISTRY = 'ghcr'; $env:NAMESPACE = ''; $env:OWNER = 'FroeFam'
            $env:GITHUB_OUTPUT = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
            & $script:Plan 6>$null
            $line = Get-Content $env:GITHUB_OUTPUT | Where-Object { $_ -like 'matrix=*' }
            ($line.Substring(7) | ConvertFrom-Json).include
        }
        $script:Saved = $env:GITHUB_OUTPUT
    }
    AfterAll { $env:GITHUB_OUTPUT = $script:Saved }

    It 'passes extra build args as one line each' {
        $m = @(Invoke-Plan '[{"name":"a","dockerfile":"Dockerfile","context":".","platforms":["linux/amd64","linux/arm64"],"title":"A","build-args":["RELEASE=prod","X=a b"]}]')
        $m.Count | Should -Be 2
        $m[0].build_args | Should -Be "RELEASE=prod`nX=a b"
    }
    It 'gives an entry without build args an empty string' {
        (Invoke-Plan '[{"name":"a","dockerfile":"Dockerfile","context":".","platforms":["linux/amd64"],"title":"A"}]').build_args | Should -Be ''
    }
    It 'rejects <_>' -ForEach @('"VERSION=9"', '"A=1\nVERSION=9"', '5') {
        { Invoke-Plan "[{""name"":""a"",""dockerfile"":""Dockerfile"",""context"":""."",""platforms"":[""linux/amd64""],""title"":""A"",""build-args"":[$_]}]" } | Should -Throw '*build-args*'
    }
}
