<#
Smoke test for Codebase Time Machine.

Usage (from the project root, in PowerShell):
  .\scripts\smoke-test.ps1                                              # app running locally on port 8081
  .\scripts\smoke-test.ps1 -Base http://localhost:8080 -Public          # container started in public mode
  .\scripts\smoke-test.ps1 -Base https://YOUR-URL -Public -RateLimit    # deployed site, including the rate-limit check

Notes:
  - Uses about 3 AI calls (roughly 10K tokens). The first call after a restart is the slowest.
  - -RateLimit sends many repeat questions (served from the cache, so they cost no tokens) until the
    per-visitor limit answers 429. That locks your address out for an hour: restart the app to reset.
  - Some checks are specific to spring-petclinic. Use -Repo to test another indexed repo.
#>
param(
    [string]$Base = "http://localhost:8081",
    [string]$Repo = "spring-petclinic",
    [switch]$Public,
    [switch]$RateLimit
)

[Console]::OutputEncoding = [Text.Encoding]::UTF8
$script:fails = 0
$script:total = 0

function Call([string]$method, [string]$path, [string]$body = "", [int]$timeout = 300) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $p = @{ Uri = "$Base$path"; Method = $method; UseBasicParsing = $true; TimeoutSec = $timeout }
    if ($method -eq "POST") { $p.Body = $body; $p.ContentType = "application/json" }
    try {
        $r = Invoke-WebRequest @p
        $text = [Text.Encoding]::UTF8.GetString($r.RawContentStream.ToArray())
        return @{ Status = [int]$r.StatusCode; Text = $text; Ms = [int]$sw.ElapsedMilliseconds }
    } catch {
        $code = 0
        if ($_.Exception.Response) { $code = [int]$_.Exception.Response.StatusCode }
        return @{ Status = $code; Text = $_.Exception.Message; Ms = [int]$sw.ElapsedMilliseconds }
    }
}

function Json([string]$text) {
    try { return ($text | ConvertFrom-Json) } catch { return $null }
}

function Check([string]$name, [bool]$ok, [string]$detail = "") {
    $script:total++
    if ($ok) {
        Write-Host "PASS  $name" -ForegroundColor Green
    } else {
        Write-Host "FAIL  $name  $detail" -ForegroundColor Red
        $script:fails++
    }
}

$isPetclinic = ($Repo -eq "spring-petclinic")
$ownerFile = "src/main/java/org/springframework/samples/petclinic/owner/OwnerController.java"
Write-Host "Testing $Base (repo: $Repo, public mode: $($Public.IsPresent))" -ForegroundColor Cyan
Write-Host ""

# ---------- basic reads (no AI calls) ----------
$h = Call "GET" "/health"
Check "health returns ok" ($h.Status -eq 200 -and $h.Text.Trim() -eq "ok") "status $($h.Status)"

$r = Call "GET" "/repos"
Check "repos lists $Repo" ($r.Status -eq 200 -and $r.Text -match [regex]::Escape($Repo)) "status $($r.Status)"

$t = Call "GET" "/tree?repo=$Repo"
Check "tree returns a project map" ($t.Status -eq 200 -and $t.Text -match "Project map of") "status $($t.Status)"

$esc = [uri]::EscapeDataString("where is a new owner saved")
$s = Call "GET" "/search?repo=$Repo&q=$esc&mode=hybrid&k=5"
Check "hybrid search returns hits" ($s.Status -eq 200 -and $s.Text -match '"filePath"') "status $($s.Status)"

$f = Call "GET" "/file?repo=$Repo&path=pom.xml"
Check "file viewer serves an indexed file" ($f.Status -eq 200 -and $f.Text.Length -gt 100) "status $($f.Status)"

$tr = Call "GET" "/file?repo=$Repo&path=../../pom.xml"
Check "path traversal is rejected" ($tr.Status -eq 404 -or $tr.Status -eq 400) "status $($tr.Status)"

$bad = Call "GET" "/tree?repo=..%2F..%2Fetc"
Check "invalid repo name is rejected" ($bad.Status -eq 400 -or $bad.Status -eq 404) "status $($bad.Status)"

if ($isPetclinic) {
    $bl = Call "GET" "/blame?repo=$Repo&file=$ownerFile&line=80"
    Check "blame links a chunk to commits" ($bl.Status -eq 200 -and $bl.Text -match '"hash"') "status $($bl.Status)"

    $cm = Call "GET" "/commit?repo=$Repo&hash=2fe9613"
    Check "commit details are served" ($cm.Status -eq 200 -and $cm.Text -match '"message"') "status $($cm.Status)"
}

# CORS: a website that is not on the allowed list must not get an allow header.
$corsHeader = $null
try {
    $o = Invoke-WebRequest "$Base/repos" -Headers @{ Origin = "https://not-allowed.example" } -UseBasicParsing
    $corsHeader = $o.Headers["Access-Control-Allow-Origin"]
} catch { $corsHeader = $null }
Check "CORS does not allow an unknown website" (-not $corsHeader) "header was '$corsHeader'"

# ---------- AI calls ----------
$q = @{ repo = $Repo; question = "Where is a new owner saved, and why was it written this way?" } | ConvertTo-Json
$a = Call "POST" "/ask-full" $q
$aj = Json $a.Text
Check "ask-full answers with verified citations" ($a.Status -eq 200 -and $aj -and $aj.codeCitations.Count -ge 1 -and $aj.rejectedCitations -eq 0) "status $($a.Status)"
Write-Host "      ($($a.Ms) ms)"
if ($isPetclinic -and $aj) {
    Check "the right chunk was retrieved" ($aj.sources -contains "${ownerFile}:77-87") "sources: $($aj.sources -join ', ')"
}

$hq = @{ repo = $Repo; question = "What changed most recently, and why?"; mode = "recent" } | ConvertTo-Json
$hr = Call "POST" "/ask-history" $hq
$hj = Json $hr.Text
Check "ask-history answers from commits" ($hr.Status -eq 200 -and $hj -and $hj.answer.Length -gt 20) "status $($hr.Status)"
Write-Host "      ($($hr.Ms) ms)"

$nq = @{ repo = $Repo; question = "How does the Stripe payment integration work?" } | ConvertTo-Json
$nr = Call "POST" "/ask-full" $nq
$nj = Json $nr.Text
Check "an unrelated question gets no invented citations" ($nr.Status -eq 200 -and $nj -and $nj.codeCitations.Count -eq 0) "status $($nr.Status)"
Write-Host "      ($($nr.Ms) ms)"

# ---------- public mode ----------
if ($Public) {
    Write-Host ""
    Write-Host "Public mode checks" -ForegroundColor Cyan

    $c = Call "GET" "/config"
    Check "config says public mode" ($c.Status -eq 200 -and $c.Text -match '"publicMode":true') "status $($c.Status): $($c.Text)"
    Check "answers carry no debugRaw field" ($a.Text -notmatch "debugRaw")

    $blocked = @(
        @("POST", "/index"), @("POST", "/index-history"), @("POST", "/index-blame"),
        @("POST", "/index-summaries"), @("POST", "/index-overview"), @("POST", "/ask"),
        @("GET", "/verify?repo=$Repo"), @("GET", "/eval/cases?repo=$Repo")
    )
    foreach ($b in $blocked) {
        $body = ""
        if ($b[0] -eq "POST") { $body = "{}" }
        $x = Call $b[0] $b[1] $body
        Check "blocked in public mode: $($b[0]) $($b[1])" ($x.Status -eq 403) "status $($x.Status)"
    }
}

# ---------- rate limit (optional) ----------
if ($Public -and $RateLimit) {
    Write-Host ""
    Write-Host "Rate limit check (repeat questions come from the cache)" -ForegroundColor Cyan
    $limited = $false
    $sent = 0
    while (-not $limited -and $sent -lt 40) {
        $z = Call "POST" "/ask-full" $q
        $sent++
        if ($z.Status -eq 429) { $limited = $true }
    }
    Check "visitor limit answers 429 after repeated questions" $limited "no 429 after $sent requests"
    if ($limited) { Write-Host "      429 on request $sent after the checks above (restart the app to reset the counter)" }
}

Write-Host ""
if ($script:fails -eq 0) {
    Write-Host "All $($script:total) checks passed." -ForegroundColor Green
} else {
    Write-Host "$($script:fails) of $($script:total) checks FAILED." -ForegroundColor Red
}
exit $script:failsgit rm --cached ctm.dump
                  Add-Content .gitignore "`n*.dump`n*.patch`nenv.yaml"
                  git add .gitignore
                  git commit -m "Stop tracking the database dump"
                  git push
                  git log --oneline -- ctm.dump