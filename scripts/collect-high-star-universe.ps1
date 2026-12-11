param(
    [Parameter(Mandatory = $true)]
    [string]$OutputDir,
    [int]$MinStars = 10000,
    [int]$MaxStars = 1000000,
    [int]$ThrottleSeconds = 7,
    [string]$GhPath = 'gh',
    [string]$Fixture
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
if ($MinStars -lt 1 -or $MaxStars -lt $MinStars -or $ThrottleSeconds -lt 0) {
    throw 'Use a positive ordered star range and a nonnegative throttle.'
}
$fixtureRepos = if ($Fixture) {
    $inputRows = Get-Content -LiteralPath $Fixture -Raw | ConvertFrom-Json -NoEnumerate
    if (-not ($inputRows -is [array])) { throw 'The fixture must be a JSON array.' }
    @($inputRows | Where-Object { -not $_.fork -and -not $_.private })
}
else {
    [void](Get-Command $GhPath -ErrorAction Stop)
    $null
}

New-Item -ItemType Directory -Force -Path $OutputDir | Out-Null
$logPath = Join-Path $OutputDir 'collector.log'
$progressPath = Join-Path $OutputDir 'progress.json'
$manifestPath = Join-Path $OutputDir 'query_manifest.json'
$universePath = Join-Path $OutputDir 'high_star_universe.json'

$script:RequestCount = 0
$script:LastRequestAt = [DateTimeOffset]::MinValue
$script:StartedAt = [DateTimeOffset]::UtcNow
$script:Manifest = New-Object System.Collections.Generic.List[object]
$script:Repos = @{}

function Write-Log {
    param([string]$Message)
    $line = '{0} {1}' -f ([DateTimeOffset]::UtcNow.ToString('o')), $Message
    [System.IO.File]::AppendAllText($logPath, $line + [Environment]::NewLine, [System.Text.UTF8Encoding]::new($false))
}

function Write-Progress {
    param([string]$Phase, [string]$Current)
    $payload = [ordered]@{
        phase = $Phase
        current = $Current
        started_at = $script:StartedAt.ToString('o')
        updated_at = [DateTimeOffset]::UtcNow.ToString('o')
        request_count = $script:RequestCount
        unique_repository_count = $script:Repos.Count
        leaf_bucket_count = $script:Manifest.Count
    }
    $json = $payload | ConvertTo-Json -Depth 5
    [System.IO.File]::WriteAllText($progressPath, $json, [System.Text.UTF8Encoding]::new($false))
}

function Wait-Throttle {
    $elapsed = ([DateTimeOffset]::UtcNow - $script:LastRequestAt).TotalSeconds
    if ($script:LastRequestAt -ne [DateTimeOffset]::MinValue -and $elapsed -lt $ThrottleSeconds) {
        Start-Sleep -Milliseconds ([int](($ThrottleSeconds - $elapsed) * 1000) + 100)
    }
}

function Invoke-GitHubSearch {
    param([string]$Query, [int]$Page = 1, [int]$PerPage = 1)

    if ($Fixture) {
        $script:RequestCount++
        if ($Query -match 'stars:(\d+)\.\.(\d+)') {
            $low = [int]$Matches[1]
            $high = [int]$Matches[2]
            $matching = @($fixtureRepos | Where-Object { $_.stargazers_count -ge $low -and $_.stargazers_count -le $high })
        }
        elseif ($Query -match 'stars:>(\d+)') {
            $high = [int]$Matches[1]
            $matching = @($fixtureRepos | Where-Object { $_.stargazers_count -gt $high })
        }
        else { throw 'Unsupported fixture query.' }
        $pageRows = @($matching | Sort-Object @{Expression='stargazers_count'; Descending=$true}, full_name |
            Select-Object -Skip (($Page - 1) * $PerPage) -First $PerPage)
        return [pscustomobject]@{total_count = $matching.Count; incomplete_results = $false; items = $pageRows}
    }

    $encoded = [Uri]::EscapeDataString($Query)
    $uri = 'https://api.github.com/search/repositories?q={0}&sort=stars&order=desc&per_page={1}&page={2}' -f $encoded, $PerPage, $Page
    Wait-Throttle
    $script:LastRequestAt = [DateTimeOffset]::UtcNow
    $script:RequestCount++
    $response = & (Join-Path $PSScriptRoot 'get-github-public-json.ps1') -Uri $uri -GhPath $GhPath
    Write-Log ('request_ok query={0} page={1}' -f $Query,$Page)
    return $response
}

function Get-BucketLeaves {
    param([int]$Low, [int]$High)

    $query = 'is:public stars:{0}..{1} fork:false' -f $Low, $High
    Write-Progress -Phase 'counting' -Current $query
    $response = Invoke-GitHubSearch -Query $query -PerPage 1
    $total = [int]$response.total_count
    $incomplete = [bool]$response.incomplete_results
    Write-Log ('bucket_count low={0} high={1} total={2} incomplete={3}' -f $Low, $High, $total, $incomplete)

    if ($incomplete) {
        throw ('GitHub returned incomplete_results for {0}' -f $query)
    }
    if ($total -le 1000) {
        return ,([pscustomobject]@{ low = $Low; high = $High; total = $total })
    }
    if ($Low -ge $High) {
        throw ('Exact star value exceeds GitHub 1000-result cap: {0}' -f $Low)
    }

    $mid = $Low + [int][Math]::Floor(($High - $Low) / 2)
    $left = @(Get-BucketLeaves -Low $Low -High $mid)
    $right = @(Get-BucketLeaves -Low ($mid + 1) -High $High)
    return @($left + $right)
}

function Normalize-Repository {
    param($Repo, [int]$BucketLow, [int]$BucketHigh)

    if ($Repo.private -or $Repo.fork -or -not $Repo.node_id -or -not $Repo.full_name) {
        throw 'Search response contained an ineligible or unidentified repository.'
    }
    if ($Repo.stargazers_count -lt $BucketLow -or $Repo.stargazers_count -gt $BucketHigh) {
        throw 'Search response contained a repository outside the star range. Rerun the collection.'
    }

    return [ordered]@{
        node_id = [string]$Repo.node_id
        full_name = [string]$Repo.full_name
        repository_url = [string]$Repo.html_url
        language = [string]$Repo.language
        stars = [int]$Repo.stargazers_count
        forks = [int]$Repo.forks_count
        license_spdx = [string]$Repo.license.spdx_id
        archived = [bool]$Repo.archived
    }
}

Write-Log ('collector_start min={0} max={1} scope=public_nonfork_including_archived' -f $MinStars, $MaxStars)
Write-Progress -Phase 'starting' -Current ''

$leaves = @(Get-BucketLeaves -Low $MinStars -High $MaxStars | Sort-Object low)
foreach ($leaf in $leaves) {
    $query = 'is:public stars:{0}..{1} fork:false' -f $leaf.low, $leaf.high
    $leafSucceeded = $false
    for ($leafAttempt = 1; $leafAttempt -le 3 -and -not $leafSucceeded; $leafAttempt++) {
        $countResponse = Invoke-GitHubSearch -Query $query -PerPage 1
        if ([bool]$countResponse.incomplete_results) { throw ('GitHub returned incomplete_results for {0}' -f $query) }
        $stableTotal = [int]$countResponse.total_count
        if ($stableTotal -gt 1000) { throw ('Leaf grew beyond GitHub 1000-result cap: {0}' -f $query) }
        $pages = if ($stableTotal -eq 0) { 0 } else { [int][Math]::Ceiling($stableTotal / 100.0) }
        $entry = [pscustomobject][ordered]@{
            low = $leaf.low
            high = $leaf.high
            total_count = $stableTotal
            page_count = $pages
            retrieved_rows = 0
            unique_rows_after_merge = 0
            incomplete_results = $false
            total_count_drift = $false
            collection_attempt = $leafAttempt
            query = $query
        }
        $leafRepos = @{}

        for ($page = 1; $page -le $pages; $page++) {
            Write-Progress -Phase 'retrieving' -Current ('{0} attempt {1} page {2}/{3}' -f $query, $leafAttempt, $page, $pages)
            $response = Invoke-GitHubSearch -Query $query -Page $page -PerPage 100
            if ([bool]$response.incomplete_results) { throw ('GitHub returned incomplete_results for {0} page {1}' -f $query, $page) }
            if ([int]$response.total_count -ne $stableTotal) { $entry.total_count_drift = $true }
            foreach ($repo in @($response.items)) {
                $normalized = Normalize-Repository -Repo $repo -BucketLow $leaf.low -BucketHigh $leaf.high
                $leafRepos[[string]$normalized.node_id] = $normalized
                $entry.retrieved_rows++
            }
        }
        $entry.unique_rows_after_merge = $leafRepos.Count
        $leafSucceeded = (-not $entry.total_count_drift) -and ($entry.retrieved_rows -eq $stableTotal) -and ($entry.unique_rows_after_merge -eq $stableTotal)
        if ($leafSucceeded) {
            foreach ($nodeId in $leafRepos.Keys) { $script:Repos[$nodeId] = $leafRepos[$nodeId] }
            $script:Manifest.Add($entry)
            Write-Log ('leaf_stable query={0} attempt={1} total={2}' -f $query, $leafAttempt, $stableTotal)
        }
        else {
            Write-Log ('leaf_retry query={0} attempt={1} total={2} retrieved={3} unique={4} drift={5}' -f $query, $leafAttempt, $stableTotal, $entry.retrieved_rows, $entry.unique_rows_after_merge, $entry.total_count_drift)
            if ($leafAttempt -eq 3) { throw ('Leaf failed to stabilize after 3 attempts: {0}' -f $query) }
            if (-not $Fixture) { Start-Sleep -Seconds 10 }
        }
    }
    $manifestJson = $script:Manifest | ConvertTo-Json -Depth 10
    [System.IO.File]::WriteAllText($manifestPath, $manifestJson, [System.Text.UTF8Encoding]::new($false))
}

$repos = @($script:Repos.Values | Sort-Object @{Expression='stars';Descending=$true}, full_name)
$universeJson = ConvertTo-Json -InputObject $repos -Depth 20
[System.IO.File]::WriteAllText($universePath, $universeJson, [System.Text.UTF8Encoding]::new($false))

$manifestJson = $script:Manifest | ConvertTo-Json -Depth 10
[System.IO.File]::WriteAllText($manifestPath, $manifestJson, [System.Text.UTF8Encoding]::new($false))

$upperQuery = 'is:public stars:>{0} fork:false' -f $MaxStars
$upperResponse = Invoke-GitHubSearch -Query $upperQuery -PerPage 1
$upperCount = [int]$upperResponse.total_count
$upperIncomplete = [bool]$upperResponse.incomplete_results

$summary = [ordered]@{
    baseline_started_at = $script:StartedAt.ToString('o')
    baseline_completed_at = [DateTimeOffset]::UtcNow.ToString('o')
    minimum_stars = $MinStars
    maximum_stars = $MaxStars
    repository_scope = 'public_nonfork_including_archived'
    input_kind = if ($Fixture) { 'fixture' } else { 'github_api' }
    request_count = $script:RequestCount
    leaf_bucket_count = $script:Manifest.Count
    reported_total_sum = [int](($script:Manifest | Measure-Object -Property total_count -Sum).Sum)
    retrieved_row_sum = [int](($script:Manifest | Measure-Object -Property retrieved_rows -Sum).Sum)
    unique_repository_count = $repos.Count
    all_incomplete_results_false = -not ($script:Manifest.incomplete_results -contains $true)
    all_leaf_unique_counts_match = -not (@($script:Manifest | Where-Object { $_.unique_rows_after_merge -ne $_.total_count }).Count -gt 0)
    all_leaf_counts_stable = -not ($script:Manifest.total_count_drift -contains $true)
    repositories_above_upper_bound = $upperCount
    upper_bound_incomplete_results = $upperIncomplete
    baseline_complete = (
        ($script:Manifest.incomplete_results -notcontains $true) -and
        ($script:Manifest.total_count_drift -notcontains $true) -and
        (-not $upperIncomplete) -and
        ($upperCount -eq 0) -and
        ($repos.Count -ge 1) -and
        ($repos.Count -eq [int](($script:Manifest | Measure-Object -Property total_count -Sum).Sum)) -and
        ($repos.Count -eq [int](($script:Manifest | Measure-Object -Property retrieved_rows -Sum).Sum)) -and
        (-not (@($script:Manifest | Where-Object { $_.unique_rows_after_merge -ne $_.total_count }).Count -gt 0))
    )
}
$summaryJson = $summary | ConvertTo-Json -Depth 10
[System.IO.File]::WriteAllText((Join-Path $OutputDir 'summary.json'), $summaryJson, [System.Text.UTF8Encoding]::new($false))
Write-Progress -Phase 'complete' -Current $universePath
Write-Log ('collector_complete unique={0} requests={1}' -f $repos.Count, $script:RequestCount)
Write-Output $summaryJson
