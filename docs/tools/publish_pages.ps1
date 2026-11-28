# Publishes the web build folder to GitHub Pages and checks the live site afterwards (devlog items 46 and 47):
#   PackagedWeb\GitHubPages (from web_split_for_pages.py)  ->  gh-pages branch (F:\work\HCJ_push\pages)  ->  push
#   -> wait until Pages has built that commit  ->  docs\tools\check_pages_live.py --local <folder>
#
#   powershell -ExecutionPolicy Bypass -File docs\tools\publish_pages.ps1 -Message "Web build 0.24.0 (<commit>)"
#   ... -DryRun     stage and verify only; the checkout is put back as it was, nothing is committed or pushed
#
# Stops (exit code 1) before committing when:
#   - the folder has no wasm-cache.json / .nojekyll / .gitattributes, or a file of 100 000 000 bytes or more;
#   - the checkout is not on gh-pages or has uncommitted changes;
#   - any staged file is not byte for byte the folder's file (git hash-object --no-filters of the folder's file must
#     equal the blob in the index), or the staged file list differs from the folder's. That is item 46's fault
#     (core.autocrlf rewrote the engine .js), caught before it reaches the site.
# After the push it fails when Pages reports an error, does not build the commit within -TimeoutMin, or the live
# check still fails after -LiveTries tries (the CDN can lag behind the build by a minute).
# When the folder equals the branch already, nothing is committed and only the live check runs.
param(
    [string]$Source = "F:\work\HypeCubeJam\PackagedWeb\GitHubPages",
    [string]$Repo = "F:\work\HCJ_push\pages",
    [string]$Message,
    [string]$GhRepo = "mariuz/HypeCubeJam",
    [string]$Project = "F:\work\HypeCubeJam",
    [string]$UserName = "mariuz",
    [string]$UserEmail = "mariuz@users.noreply.github.com",
    [int]$TimeoutMin = 15,
    [int]$LiveTries = 3,
    [switch]$DryRun
)
$ErrorActionPreference = "Stop"

function Invoke-Git {
    # git in $Repo; throws on a non-zero exit code. Returns stdout lines.
    $out = & git -C $Repo @args
    if ($LASTEXITCODE -ne 0) { throw "git $($args -join ' ') failed (exit code $LASTEXITCODE)" }
    return $out
}

function Fail([string]$Why) {
    Write-Host "PUBLISH FAILED: $Why"
    exit 1
}

# 1. the folder
$Source = (Resolve-Path $Source).Path.TrimEnd('\')
foreach ($need in "wasm-cache.json", ".nojekyll", ".gitattributes") {
    if (-not (Test-Path -LiteralPath (Join-Path $Source $need))) { Fail "$need is missing in $Source (make the folder with web_split_for_pages.py)" }
}
$files = Get-ChildItem -LiteralPath $Source -Recurse -File -Force
$big = $files | Where-Object { $_.Length -ge 100000000 }
if ($big) { Fail ("files of 100 MB or more: " + (($big | ForEach-Object { $_.FullName }) -join ', ')) }
if (-not $DryRun -and -not $Message) { Fail "-Message is required (e.g. 'Web build 0.24.0 (<commit>)')" }

# 2. the checkout
$branch = Invoke-Git branch --show-current
if ($branch -ne "gh-pages") { Fail "$Repo is on '$branch', not gh-pages" }
$dirty = Invoke-Git status --porcelain
if ($dirty) { Fail "$Repo has uncommitted changes:`n$($dirty -join "`n")" }
$before = Invoke-Git rev-parse HEAD
Invoke-Git config core.autocrlf false | Out-Null

# 3. replace the branch's files with the folder's
Invoke-Git rm -rq --ignore-unmatch . | Out-Null
Get-ChildItem -LiteralPath $Repo -Force | Where-Object { $_.Name -ne ".git" } | Remove-Item -Recurse -Force
Get-ChildItem -LiteralPath $Source -Force | Copy-Item -Destination $Repo -Recurse -Force
Invoke-Git add -A | Out-Null

# 4. byte for byte: the index blob of every file must be the hash of the folder's raw bytes
$indexed = @{}
foreach ($line in (Invoke-Git -c core.quotepath=off ls-files -s)) {
    $meta, $path = $line -split "`t", 2
    $indexed[$path] = ($meta -split ' ')[1]
}
$rel = $files | ForEach-Object { $_.FullName.Substring($Source.Length + 1).Replace('\', '/') }
$raw = $files | ForEach-Object { $_.FullName } | & git -C $Repo hash-object --no-filters --stdin-paths
if ($LASTEXITCODE -ne 0) { throw "git hash-object failed" }
$problems = @()
for ($i = 0; $i -lt $files.Count; $i++) {
    $want = @($raw)[$i]
    $have = $indexed[$rel[$i]]
    if (-not $have) { $problems += "$($rel[$i]): not staged" }
    elseif ($have -ne $want) { $problems += "$($rel[$i]): staged blob $have, folder's bytes $want ($($files[$i].Length) bytes)" }
}
$extra = $indexed.Keys | Where-Object { $rel -notcontains $_ }
foreach ($e in $extra) { $problems += "${e}: staged but not in the folder" }
$changes = Invoke-Git diff --cached --name-status
"{0}: {1} files, {2:N1} MB; {3} staged change(s) against {4}" -f $Source, $files.Count, (($files | Measure-Object Length -Sum).Sum / 1MB), @($changes).Count, $before.Substring(0, 7)

if ($problems -or $DryRun) {
    # put the checkout back exactly as it was
    Invoke-Git reset -q --hard HEAD | Out-Null
    Invoke-Git clean -qfdx | Out-Null
    if ($problems) {
        $problems | ForEach-Object { "  NOT BYTE FOR BYTE $_" }
        Fail "$($problems.Count) staged file(s) differ from the folder; nothing was committed"
    }
    "DRY RUN OK: every staged file is byte for byte the folder's; the checkout was reset, nothing committed or pushed"
    exit 0
}

# 5. commit and push (skipped when the folder equals the branch)
if (@($changes).Count -gt 0) {
    Invoke-Git -c "user.name=$UserName" -c "user.email=$UserEmail" commit -q -m $Message | Out-Null
    $sha = Invoke-Git rev-parse HEAD
    Invoke-Git push -q origin gh-pages | Out-Null
    "pushed $($sha.Substring(0, 7)): $Message"

    # 6. wait for Pages to build that commit
    $deadline = (Get-Date).AddMinutes($TimeoutMin)
    while ($true) {
        $state = & gh api "repos/$GhRepo/pages/builds/latest" --jq '.status + " " + .commit'
        if ($LASTEXITCODE -ne 0) { $state = "unknown" }
        if ($state -eq "built $sha") { "Pages built $($sha.Substring(0, 7))"; break }
        if ($state -like "errored*") { Fail "Pages reports: $state" }
        if ((Get-Date) -gt $deadline) { Fail "Pages has not built $($sha.Substring(0, 7)) after $TimeoutMin min (last: $state)" }
        Start-Sleep -Seconds 15
    }
} else {
    Invoke-Git reset -q --hard HEAD | Out-Null
    "the folder equals gh-pages $($before.Substring(0, 7)); nothing to commit, checking the live site"
}

# 7. the live site
$check = Join-Path $Project "docs\tools\check_pages_live.py"
for ($try = 1; $try -le $LiveTries; $try++) {
    & python -I $check --local $Source
    if ($LASTEXITCODE -eq 0) { "PUBLISH OK"; exit 0 }
    if ($try -lt $LiveTries) { "live check failed (try $try of $LiveTries); again in 60 s"; Start-Sleep -Seconds 60 }
}
Fail "the live site does not match the folder (check_pages_live.py above)"
