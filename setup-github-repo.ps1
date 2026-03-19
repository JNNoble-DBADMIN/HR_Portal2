param(
    [Parameter(Mandatory = $true)]
    [string]$RepoName,

    [string]$GitHubOwner = "",

    [ValidateSet("private","public","internal")]
    [string]$Visibility = "private",

    [string]$LocalRoot = "C:\GitRepos",

    [string]$DefaultBranch = "production-copy-main",

    [int]$PreProductionApprovals = 1,

    [int]$GoldenCopyApprovals = 2,

    [switch]$CreateCodeOwners,

    [string[]]$CodeOwners = @(),

    [switch]$CreatePullRequestTemplate,

    [switch]$RestrictPreProductionPushes,

    [switch]$RestrictGoldenCopyPushes
)

$ErrorActionPreference = "Stop"

function Write-Step {
    param([string]$Message)
    Write-Host ""
    Write-Host "==== $Message ====" -ForegroundColor Cyan
}

function Write-Info {
    param([string]$Message)
    Write-Host "[INFO] $Message" -ForegroundColor Yellow
}

function Write-Ok {
    param([string]$Message)
    Write-Host "[OK] $Message" -ForegroundColor Green
}

function Require-Command {
    param([string]$CommandName)

    if (-not (Get-Command $CommandName -ErrorAction SilentlyContinue)) {
        throw "Required command not found: $CommandName"
    }
}

function Invoke-Exe {
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [Parameter(Mandatory = $true)][string[]]$Arguments,
        [switch]$AllowFailure
    )

    Write-Host ">> $FilePath $($Arguments -join ' ')" -ForegroundColor DarkGray
    & $FilePath @Arguments
    $exit = $LASTEXITCODE

    if (-not $AllowFailure -and $exit -ne 0) {
        throw "Command failed with exit code $exit : $FilePath $($Arguments -join ' ')"
    }

    return $exit
}

function Invoke-GhJson {
    param(
        [Parameter(Mandatory = $true)][string[]]$Arguments
    )

    $output = & gh @Arguments 2>&1
    $exit = $LASTEXITCODE

    if ($exit -ne 0) {
        throw "gh command failed: gh $($Arguments -join ' ')`n$output"
    }

    if (-not [string]::IsNullOrWhiteSpace(($output | Out-String))) {
        return ($output | Out-String | ConvertFrom-Json)
    }

    return $null
}

function Ensure-GitHubAuth {
    Write-Step "Checking GitHub CLI authentication"
    & gh auth status 2>$null | Out-Null
    if ($LASTEXITCODE -ne 0) {
        throw "GitHub CLI is not authenticated. Run: gh auth login"
    }
    Write-Ok "GitHub CLI is authenticated"
}

function Get-AuthenticatedUserLogin {
    $user = Invoke-GhJson -Arguments @("api","user")
    return $user.login
}

function Test-GitRepoExists {
    param([string]$OwnerRepo)

    & gh repo view $OwnerRepo 1>$null 2>$null
    return ($LASTEXITCODE -eq 0)
}

function Ensure-Directory {
    param([string]$Path)

    if (-not (Test-Path $Path)) {
        New-Item -Path $Path -ItemType Directory -Force | Out-Null
    }
}

function Initialize-LocalRepo {
    param([string]$Path)

    Write-Step "Preparing local repository"
    Ensure-Directory -Path $Path
    Set-Location $Path

    if (-not (Test-Path (Join-Path $Path ".git"))) {
        Invoke-Exe -FilePath "git" -Arguments @("init")
        Write-Ok "Initialized local Git repository"
    }
    else {
        Write-Info "Local Git repository already exists"
    }
}

function Ensure-StarterFiles {
    param(
        [string]$RepoPath,
        [string]$RepoName,
        [bool]$CreateCodeOwners,
        [string[]]$CodeOwners,
        [bool]$CreatePRTemplate
    )

    Write-Step "Creating starter files"

    $readmePath = Join-Path $RepoPath "README.md"
    if (-not (Test-Path $readmePath)) {
        @"
# $RepoName

Repository initialized automatically.

## Branches
- for-deployment
- pre-production
- production-copy-main
- golden-copy
"@ | Set-Content -Path $readmePath -Encoding UTF8
        Write-Ok "Created README.md"
    }

    $gitignorePath = Join-Path $RepoPath ".gitignore"
    if (-not (Test-Path $gitignorePath)) {
        @"
# Visual Studio
.vs/
bin/
obj/
*.user
*.suo

# Logs
*.log

# Node
node_modules/

# OS
Thumbs.db
.DS_Store
"@ | Set-Content -Path $gitignorePath -Encoding UTF8
        Write-Ok "Created .gitignore"
    }

    if ($CreateCodeOwners) {
        $githubDir = Join-Path $RepoPath ".github"
        Ensure-Directory -Path $githubDir

        $codeOwnersPath = Join-Path $githubDir "CODEOWNERS"

        if ($CodeOwners.Count -eq 0) {
            @"
# Example:
# * @yourusername
"@ | Set-Content -Path $codeOwnersPath -Encoding UTF8
            Write-Info "Created CODEOWNERS with placeholder content"
        }
        else {
            $ownersLine = "* " + ($CodeOwners -join " ")
            $ownersLine | Set-Content -Path $codeOwnersPath -Encoding UTF8
            Write-Ok "Created CODEOWNERS"
        }
    }

    if ($CreatePRTemplate) {
        $githubDir = Join-Path $RepoPath ".github"
        Ensure-Directory -Path $githubDir

        $prTemplatePath = Join-Path $githubDir "pull_request_template.md"
        if (-not (Test-Path $prTemplatePath)) {
            @"
## Summary
Describe the change.

## Type of change
- [ ] Bug fix
- [ ] New feature
- [ ] Refactor
- [ ] Configuration change

## Validation
- [ ] Tested locally
- [ ] Ready for review

## Target branch
- [ ] for-deployment
- [ ] pre-production
- [ ] production-copy-main
- [ ] golden-copy
"@ | Set-Content -Path $prTemplatePath -Encoding UTF8
            Write-Ok "Created pull_request_template.md"
        }
    }
}

function Ensure-InitialCommit {
    param([string]$RepoPath)

    Write-Step "Creating initial commit"
    Set-Location $RepoPath

    Invoke-Exe -FilePath "git" -Arguments @("add",".")
    & git diff --cached --quiet
    $hasStagedChanges = ($LASTEXITCODE -ne 0)

    if ($hasStagedChanges) {
        Invoke-Exe -FilePath "git" -Arguments @("commit","-m","Initial commit")
        Write-Ok "Initial commit created"
    }
    else {
        Write-Info "No new changes to commit"
    }
}

function Ensure-DefaultLocalBranch {
    param(
        [string]$RepoPath,
        [string]$BranchName
    )

    Write-Step "Setting default local branch to '$BranchName'"
    Set-Location $RepoPath
    Invoke-Exe -FilePath "git" -Arguments @("branch","-M",$BranchName)
    Write-Ok "Default local branch set to '$BranchName'"
}

function Ensure-RemoteRepo {
    param(
        [string]$RepoPath,
        [string]$OwnerRepo,
        [string]$Visibility
    )

    Write-Step "Ensuring GitHub repository exists"
    Set-Location $RepoPath

    $repoExists = Test-GitRepoExists -OwnerRepo $OwnerRepo

    if (-not $repoExists) {
        Invoke-Exe -FilePath "gh" -Arguments @(
            "repo","create",$OwnerRepo,
            "--$Visibility",
            "--source",".",
            "--remote","origin",
            "--push"
        )
        Write-Ok "GitHub repository created: $OwnerRepo"
    }
    else {
        Write-Info "GitHub repository already exists: $OwnerRepo"

        $remotes = (& git remote) 2>$null
        if ($remotes -notcontains "origin") {
            $remoteUrl = "https://github.com/$OwnerRepo.git"
            Invoke-Exe -FilePath "git" -Arguments @("remote","add","origin",$remoteUrl)
            Write-Ok "Added origin remote"
        }

        Invoke-Exe -FilePath "git" -Arguments @("push","-u","origin","HEAD")
        Write-Ok "Pushed current branch to origin"
    }
}

function Ensure-BranchPushed {
    param(
        [string]$RepoPath,
        [string]$BranchName
    )

    Set-Location $RepoPath
    Invoke-Exe -FilePath "git" -Arguments @("checkout","-B",$BranchName)
    Invoke-Exe -FilePath "git" -Arguments @("push","-u","origin",$BranchName)
    Write-Ok "Branch pushed: $BranchName"
}

function Set-DefaultBranchRemote {
    param(
        [string]$OwnerRepo,
        [string]$DefaultBranch
    )

    Write-Step "Setting repository default branch to '$DefaultBranch'"
    Invoke-Exe -FilePath "gh" -Arguments @("repo","edit",$OwnerRepo,"--default-branch",$DefaultBranch)
    Write-Ok "Default branch updated on GitHub"
}

function Set-BranchProtection {
    param(
        [string]$OwnerRepo,
        [string]$BranchName,
        [int]$RequiredApprovals,
        [bool]$RequireCodeOwners,
        [bool]$RestrictPushes
    )

    Write-Step "Applying protection to branch '$BranchName'"

    $protectionBody = @{
        required_status_checks = $null
        enforce_admins = $true
        required_pull_request_reviews = @{
            dismissal_restrictions = @{}
            dismiss_stale_reviews = $true
            require_code_owner_reviews = $RequireCodeOwners
            required_approving_review_count = $RequiredApprovals
            require_last_push_approval = $false
        }
        restrictions = if ($RestrictPushes) { @{ users = @(); teams = @(); apps = @() } } else { $null }
        required_linear_history = $false
        allow_force_pushes = $false
        allow_deletions = $false
        block_creations = $false
        required_conversation_resolution = $true
        lock_branch = $false
        allow_fork_syncing = $false
    } | ConvertTo-Json -Depth 20

    $tempFile = Join-Path $env:TEMP ("gh-protection-" + [guid]::NewGuid().ToString() + ".json")
    $protectionBody | Set-Content -Path $tempFile -Encoding UTF8

    try {
        Invoke-Exe -FilePath "gh" -Arguments @(
            "api",
            "--method","PUT",
            "-H","Accept: application/vnd.github+json",
            "repos/$OwnerRepo/branches/$([uri]::EscapeDataString($BranchName))/protection",
            "--input",$tempFile
        )
        Write-Ok "Protection applied to '$BranchName'"
    }
    finally {
        if (Test-Path $tempFile) {
            Remove-Item $tempFile -Force -ErrorAction SilentlyContinue
        }
    }
}

try {
    Write-Step "Validating prerequisites"
    Require-Command -CommandName "git"
    Require-Command -CommandName "gh"
    Write-Ok "git and gh are available"

    Ensure-GitHubAuth

    if ([string]::IsNullOrWhiteSpace($GitHubOwner)) {
        $GitHubOwner = Get-AuthenticatedUserLogin
        Write-Info "GitHub owner not supplied. Using authenticated account: $GitHubOwner"
    }

    $OwnerRepo = "$GitHubOwner/$RepoName"
    $RepoPath = Join-Path $LocalRoot $RepoName

    Initialize-LocalRepo -Path $RepoPath

    Ensure-StarterFiles `
        -RepoPath $RepoPath `
        -RepoName $RepoName `
        -CreateCodeOwners $CreateCodeOwners.IsPresent `
        -CodeOwners $CodeOwners `
        -CreatePRTemplate $CreatePullRequestTemplate.IsPresent

    Ensure-InitialCommit -RepoPath $RepoPath
    Ensure-DefaultLocalBranch -RepoPath $RepoPath -BranchName $DefaultBranch

    Ensure-RemoteRepo -RepoPath $RepoPath -OwnerRepo $OwnerRepo -Visibility $Visibility

    Write-Step "Creating and pushing required branches"
    $branches = @(
        "for-deployment",
        "pre-production",
        "production-copy-main",
        "golden-copy"
    )

    foreach ($branch in $branches) {
        Ensure-BranchPushed -RepoPath $RepoPath -BranchName $branch
    }

    Set-DefaultBranchRemote -OwnerRepo $OwnerRepo -DefaultBranch $DefaultBranch

    Set-BranchProtection `
        -OwnerRepo $OwnerRepo `
        -BranchName "pre-production" `
        -RequiredApprovals $PreProductionApprovals `
        -RequireCodeOwners $CreateCodeOwners.IsPresent `
        -RestrictPushes $RestrictPreProductionPushes.IsPresent

    Set-BranchProtection `
        -OwnerRepo $OwnerRepo `
        -BranchName "golden-copy" `
        -RequiredApprovals $GoldenCopyApprovals `
        -RequireCodeOwners $CreateCodeOwners.IsPresent `
        -RestrictPushes $RestrictGoldenCopyPushes.IsPresent

    Write-Step "Returning to default branch"
    Set-Location $RepoPath
    Invoke-Exe -FilePath "git" -Arguments @("checkout",$DefaultBranch)

    Write-Host ""
    Write-Host "Repository setup completed successfully." -ForegroundColor Green
    Write-Host "Local path : $RepoPath" -ForegroundColor Green
    Write-Host "GitHub URL : https://github.com/$OwnerRepo" -ForegroundColor Green
}
catch {
    Write-Host ""
    Write-Host "ERROR: $($_.Exception.Message)" -ForegroundColor Red
    exit 1
}