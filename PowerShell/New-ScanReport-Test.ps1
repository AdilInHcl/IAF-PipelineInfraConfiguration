<#
.SYNOPSIS
    TEST script - builds one PDF scan report per app (Smoke, WDAC, Crowdstrike, Qualys,
    Continuous/Upgrade, Dependency) and saves it to $env:BUILD_BINARIESDIRECTORY.
    Does NOT send e-mail and does NOT modify Send-FinalEmail-Notification.ps1.

.NOTES
    Uses the same environment variables / result files as Send-FinalEmail-Notification.ps1.
    PDF engine: headless Microsoft Edge / Chrome (HTML -> PDF). If neither is found, falls
    back to a built-in pure-PowerShell plain-text PDF writer (no dependencies).
#>
param(
    [string]$OutputDirectory = $env:BUILD_BINARIESDIRECTORY,
    [ValidateSet('Auto', 'Browser', 'Text')]
    [string]$Engine = 'Auto'
)

$ErrorActionPreference = 'Stop'
Import-Module "$($env:WORKSPACE)/Scripts/UpdateCatalogue.psm1"
# ---------------------------------------------------------------- helpers
function Get-SafeFileName([string]$Name) {
    return ($Name -replace '[\\/:*?"<>|\s]+', '_').Trim('_')
}

function Read-JsonFile([string]$Path) {
    if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path $Path)) { return $null }
    return Get-Content -Path $Path -Raw | ConvertFrom-Json
}

function New-Row($Test, $Shortcut, $Status, $Detail) {
    [pscustomobject]@{
        Test     = $Test
        Shortcut = if ($Shortcut) { $Shortcut } else { 'NA' }
        Status   = if ($Status) { [string]$Status } else { 'Skipped' }
        Detail   = if ($Detail) { [string]$Detail } else { 'NA' }
    }
}

function Get-SmokeRows($SmokeData, $App) {
    $rows = @()
    if (-not $SmokeData) { return @(New-Row 'App Smoke Test' 'NA' 'Skipped' 'No smoke test result found') }
    foreach ($item in @($SmokeData.ActionsResult)) {
        $detail = 'NA'
        if ($item.ActionStatus -eq 'Failed') {
            $detail = "Login State: $($SmokeData.LoginState)"
            if ($SmokeData.LoginState -eq 'failed' -or $item.EventApplicationFailureType -in 'accountCapacityExceeded', 'launcherCapacityExceeded', 'loginFailure') {
                $detail += "; Login Failure: $($SmokeData.EventConnectionTitle) - $($SmokeData.EventConnectionDescription)"
            }
            elseif ($item.EventApplicationFailureType -eq 'applicationFailure') {
                $detail += "; Failure: $($item.EventApplicationFailureTitle) - $($item.ApplicationFailureReason)"
            }
        }
        $status = if ($item.ActionStatus -eq 'Passed') { 'Pass' } else { $item.ActionStatus }
        $rows += New-Row 'App Smoke Test' $item.shortcutName $status $detail
    }
    if ($rows.Count -eq 0) { $rows += New-Row 'App Smoke Test' 'NA' $SmokeData.OverAllResult 'No shortcut results' }
    return $rows
}

function Get-WdacRow($App) {
    $file = $null
    if ((-not [string]::IsNullOrWhiteSpace($env:WDACScanResultFolder)) -and (Test-Path $env:WDACScanResultFolder)) {
        $file = Join-Path $env:WDACScanResultFolder "$($env:IAF_JOBNAME)_$($env:IAF_BUILD)_WDAC_Result.json"
    }
    $data = Read-JsonFile $file
    $cur = if ($data) { $data.Apps | Where-Object { $_.IntuneAppName -eq $App.IntuneAppName } }
    if ($cur) { return New-Row 'Application Control Allowlist Check' 'NA' $cur.WDACScanResult $cur.Description }
    return New-Row 'Application Control Allowlist Check' 'NA' $(if ($App.WDACScan) { $App.WDACScan } else { 'Skipped' }) 'NA'
}

function Get-QualysRow($App) {
    $status = $App.QualysScan
    $detail = 'NA'
    if ($status -eq 'Failed') {
        try {
            $st = Read-JsonFile (Join-Path $env:QualysScanResult 'QualysScanDeviceStatus.json')
            $dev = $st.Apps | Where-Object { $_.DeviceName -eq $App.DeviceName }
            $detail = "$(@($dev.vulninfo).Count) vulnerabilities detected"
        } catch { $detail = 'Vulnerabilities detected (count unavailable)' }
    }
    return New-Row 'Qualys Scan' 'NA' $status $detail
}

function Get-CrowdstrikeRow($App) {
    $status = $App.CrowdstrikeScan
    if ($null -eq $status -and $App.InstallationCheck -ne 'Failed') {
        return New-Row 'Crowdstrike Scan' 'NA' 'Failed' 'Crowdstrike scan was not completed in time'
    }
    $detail = if ($status -eq 'Failed') { 'Malware file found' } else { 'NA' }
    return New-Row 'Crowdstrike Scan' 'NA' $status $detail
}

function Get-ContinuousRow($App) {
    $name = $App.IntuneAppName
    if ((-not [string]::IsNullOrWhiteSpace($env:ContinuousTestResultPath)) -and (Test-Path $env:ContinuousTestResultPath)) {
        $data = Read-JsonFile (Join-Path $env:ContinuousTestResultPath "$($env:IAF_JOBNAME)_$($env:IAF_BUILD)_ContinuousTestResult.json")
        $t51 = ($data.Apps | Where-Object { $_.IntuneAppName -eq $name }).TestDetail |
            Where-Object { $_.ContinuousTestName -like '*T5.1 continuous testing*' }
        if ($t51) {
            $pass = $t51 | Where-Object { $_.Upgrade -eq 'Pass' } | Select-Object -First 1
            $fail = $t51 | Where-Object { $_.Upgrade -eq 'Failed' } | Select-Object -First 1
            $skip = $t51 | Where-Object { $_.Upgrade -eq 'Skipped' } | Select-Object -First 1
            if ($pass) { return New-Row 'App Upgrade Check' 'NA' 'Pass' 'NA' }
            if ($fail) { return New-Row 'App Upgrade Check' 'NA' 'Failed' $fail.Description }
            if ($skip) { return New-Row 'App Upgrade Check' 'NA' 'Skipped' $skip.Description }
        }
        return New-Row 'App Upgrade Check' 'NA' 'Skipped' "App '$name' is not included in any continuous test yet."
    }
    return New-Row 'App Upgrade Check' 'NA' 'Skipped' 'Continuous test skipped (no result path / early pipeline exit).'
}

# ---------------------------------------------------------------- PDF: browser engine
function Find-Browser {
    $cands = @(
        "${env:ProgramFiles(x86)}\Microsoft\Edge\Application\msedge.exe",
        "$env:ProgramFiles\Microsoft\Edge\Application\msedge.exe",
        "$env:ProgramFiles\Google\Chrome\Application\chrome.exe",
        "${env:ProgramFiles(x86)}\Google\Chrome\Application\chrome.exe"
    )
    return $cands | Where-Object { $_ -and (Test-Path $_) } | Select-Object -First 1
}

function ConvertTo-ReportHtml($Report) {
    $enc = { param($s) [System.Net.WebUtility]::HtmlEncode([string]$s) }
    $cls = { param($s) switch -Regex ($s) { '^(Failed|Fail)$' { 'fail' } '^(Pass|Passed|Completed|Success)$' { 'pass' } default { 'skip' } } }

    # HTML layout, CSS and the Allianz logo live in ReportTemplate.html (next to this script)
    $tplPath = Join-Path -Path $env:WORKSPACE -ChildPath "configs\EmailTemplates\ReportTemplate.html"
    if (-not (Test-Path $tplPath)) { throw "HTML template not found: $tplPath" }
    $html = Get-Content -Path $tplPath -Raw -Encoding UTF8

    $nPass = @($Report.Rows | Where-Object { (& $cls $_.Status) -eq 'pass' }).Count
    $nFail = @($Report.Rows | Where-Object { (& $cls $_.Status) -eq 'fail' }).Count
    $nSkip = @($Report.Rows | Where-Object { (& $cls $_.Status) -eq 'skip' }).Count
    $nTotal = @($Report.Rows).Count
    $bannerText = if ($Report.Overall -eq 'Passed') { 'ALL SECURITY CHECKS PASSED' } else { 'ONE OR MORE SECURITY CHECKS FAILED' }

    $rows = New-Object System.Text.StringBuilder
    foreach ($r in $Report.Rows) {
        $c = & $cls $r.Status
        [void]$rows.AppendLine("<tr class='r-$c'><td class='t'>$(& $enc $r.Test)</td><td>$(& $enc $r.Shortcut)</td><td><span class='pill $c'>$(& $enc $r.Status.ToUpper())</span></td><td>$(& $enc $r.Detail)</td></tr>")
    }

    $depHtml = ''
    if ($Report.Dependencies.Count -gt 0) {
        $d2 = New-Object System.Text.StringBuilder
        [void]$d2.AppendLine("<h2>Dependency Validation</h2><table class='data'><tr><th>Intune App Name</th><th>Dependency App Name</th><th style='width:12%'>Status</th><th>Reason</th></tr>")
        foreach ($d in $Report.Dependencies) {
            $c = & $cls $d.Status
            [void]$d2.AppendLine("<tr class='r-$c'><td>$(& $enc $d.Parent)</td><td>$(& $enc $d.Child)</td><td><span class='pill $c'>$(& $enc $d.Status.ToUpper())</span></td><td>$(& $enc $d.Reason)</td></tr>")
        }
        [void]$d2.AppendLine('</table>')
        $depHtml = $d2.ToString()
    }

    $map = [ordered]@{
        BANNER_TEXT = $bannerText; OVERALL = (& $enc $Report.Overall)
        APP_NAME = (& $enc $Report.AppName); APP_ID = (& $enc $Report.AppID)
        APP_VERSION = (& $enc $Report.AppVersion); BUILD_TAG = (& $enc $Report.BuildTag)
        GENERATED = (& $enc $Report.Generated)
        N_TOTAL = $nTotal; N_PASS = $nPass; N_FAIL = $nFail; N_SKIP = $nSkip
        TEST_ROWS = $rows.ToString(); DEPENDENCY_SECTION = $depHtml
    }
    foreach ($k in $map.Keys) { $html = $html.Replace("{{$k}}", [string]$map[$k]) }
    return $html
}

function Write-PdfWithBrowser($Report, [string]$PdfPath, [string]$Browser) {
    $tmp = Join-Path ([IO.Path]::GetTempPath()) ("scanrpt_" + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $tmp | Out-Null
    try {
        $htmlPath = Join-Path $tmp 'report.html'
        [IO.File]::WriteAllText($htmlPath, (ConvertTo-ReportHtml $Report), (New-Object Text.UTF8Encoding($false)))
        $browserArgs = @('--headless', '--disable-gpu', '--no-sandbox', '--no-pdf-header-footer',
            "--user-data-dir=`"$(Join-Path $tmp 'profile')`"", "--print-to-pdf=`"$PdfPath`"",
            "`"file:///$($htmlPath -replace '\\','/')`"")
        $p = Start-Process -FilePath $Browser -ArgumentList $browserArgs -Wait -PassThru -WindowStyle Hidden
        if (-not (Test-Path $PdfPath)) { throw "Browser exited ($($p.ExitCode)) without creating PDF." }
    }
    finally { Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue }
}

# ---------------------------------------------------------------- PDF: pure PowerShell fallback
function Write-PdfPlainText($Report, [string]$PdfPath) {
    $width = 96
    $lines = New-Object System.Collections.Generic.List[string]
    $wrap = {
        param([string]$text, [string]$indent)
        $text = ($text -replace '\s+', ' ').Trim()
        $avail = $width - $indent.Length
        if ($text.Length -eq 0) { return @($indent) }
        $out = @()
        while ($text.Length -gt $avail) {
            $cut = $text.LastIndexOf(' ', $avail - 1)
            if ($cut -lt 1) { $cut = $avail }
            $out += $indent + $text.Substring(0, $cut).TrimEnd()
            $text = $text.Substring($cut).TrimStart()
        }
        $out + ($indent + $text)
    }
    $lines.Add('IAF SECURITY SCAN REPORT'); $lines.Add(('=' * $width))
    foreach ($kv in @(('Application', $Report.AppName), ('Version', $Report.AppVersion), ('App ID', $Report.AppID),
            ('IAF Build', $Report.BuildTag), ('Generated', $Report.Generated), ('Overall Result', $Report.Overall))) {
        foreach ($l in (& $wrap ("{0,-15}: {1}" -f $kv[0], $kv[1]) '')) { $lines.Add($l) }
    }
    $lines.Add(''); $lines.Add('TEST RESULTS'); $lines.Add(('-' * $width))
    foreach ($r in $Report.Rows) {
        $head = "[{0}] {1}" -f $r.Status.ToUpper(), $r.Test
        if ($r.Shortcut -ne 'NA') { $head += " - $($r.Shortcut)" }
        foreach ($l in (& $wrap $head '')) { $lines.Add($l) }
        foreach ($l in (& $wrap "Details: $($r.Detail)" '    ')) { $lines.Add($l) }
        $lines.Add('')
    }
    if ($Report.Dependencies.Count -gt 0) {
        $lines.Add('DEPENDENCIES'); $lines.Add(('-' * $width))
        foreach ($d in $Report.Dependencies) {
            foreach ($l in (& $wrap "[$($d.Status.ToUpper())] $($d.Parent) -> $($d.Child)" '')) { $lines.Add($l) }
            foreach ($l in (& $wrap "Reason: $($d.Reason)" '    ')) { $lines.Add($l) }
        }
    }

    # paginate (Letter, Courier 9pt, 12pt leading)
    $perPage = 58
    $pages = @()
    for ($i = 0; $i -lt $lines.Count; $i += $perPage) {
        $pages += , @($lines.GetRange($i, [Math]::Min($perPage, $lines.Count - $i)))
    }
    $latin1 = [Text.Encoding]::GetEncoding(28591)
    $objs = New-Object System.Collections.Generic.List[string]
    # 1 catalog, 2 pages, 3 font, then page/content pairs
    $objs.Add('<< /Type /Catalog /Pages 2 0 R >>')
    $kids = (0..($pages.Count - 1) | ForEach-Object { "$(4 + 2 * $_) 0 R" }) -join ' '
    $objs.Add("<< /Type /Pages /Kids [$kids] /Count $($pages.Count) >>")
    $objs.Add('<< /Type /Font /Subtype /Type1 /BaseFont /Courier >>')
    foreach ($pg in $pages) {
        $n = $objs.Count + 1
        $objs.Add("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 3 0 R >> >> /Contents $($n + 1) 0 R >>")
        $sb = New-Object System.Text.StringBuilder
        [void]$sb.Append("BT /F1 9 Tf 12 TL 40 752 Td`n")
        foreach ($l in $pg) {
            $safe = ($l -replace '[^\x20-\x7E]', '?') -replace '([\\()])', '\$1'
            [void]$sb.Append("($safe) Tj T*`n")
        }
        [void]$sb.Append('ET')
        $objs.Add("<< /Length $($sb.Length) >>`nstream`n$($sb.ToString())`nendstream")
    }
    $ms = New-Object IO.MemoryStream
    $write = { param([string]$s) $b = $latin1.GetBytes($s); $ms.Write($b, 0, $b.Length) }
    & $write "%PDF-1.4`n"
    $offsets = @()
    for ($i = 0; $i -lt $objs.Count; $i++) {
        $offsets += $ms.Position
        & $write "$($i + 1) 0 obj`n$($objs[$i])`nendobj`n"
    }
    $xref = $ms.Position
    & $write "xref`n0 $($objs.Count + 1)`n0000000000 65535 f `n"
    foreach ($o in $offsets) { & $write ("{0:D10} 00000 n `n" -f $o) }
    & $write "trailer`n<< /Size $($objs.Count + 1) /Root 1 0 R >>`nstartxref`n$xref`n%%EOF"
    [IO.File]::WriteAllBytes($PdfPath, $ms.ToArray())
}

# ---------------------------------------------------------------- main
try {
    $IAF_BUILD_TAG = "$($env:IAF_JOBNAME)_$($env:IAF_BUILD)"
    $IAF_BUILD_BINARIESDIRECTORY = "C:\IntuneAPPFactory\_work\$env:IAF_JOBNAME\$env:IAF_BUILD\b"
    $IAF_BUILD_SOURCESDIRECTORY = "C:\IntuneAPPFactory\_work\$env:IAF_JOBNAME\$env:IAF_BUILD\s"

    # WPS Catalogue Access token
    $AccessToken = Get-CatalogueAccessToken -clientSecret $env:CLIENT_SECRET

    if ([string]::IsNullOrWhiteSpace($OutputDirectory)) { $OutputDirectory = $IAF_BUILD_BINARIESDIRECTORY }
    if (-not (Test-Path $OutputDirectory)) { New-Item -ItemType Directory -Path $OutputDirectory -Force | Out-Null }
    Write-Host "Report output directory: $OutputDirectory"

    $appListFile = Join-Path $IAF_BUILD_BINARIESDIRECTORY "LEVMCreationData_$($env:IAF_JOBNAME)_$($env:IAF_BUILD).json"
    $appList = Read-JsonFile $appListFile
    if (-not $appList) { throw "App list file not found: $appListFile" }

    $smokeFile = Join-Path (Join-Path $env:LEScanFolder $IAF_BUILD_TAG) $env:LESmokeTestResultFile
    $smokeData = Read-JsonFile $smokeFile

    $depLog = Read-JsonFile (Join-Path (Join-Path $IAF_BUILD_SOURCESDIRECTORY 'configs') 'DependencyLogStatus.json')

    $browser = if ($Engine -ne 'Text') { Find-Browser } else { $null }
    if ($Engine -eq 'Browser' -and -not $browser) { throw 'Engine=Browser requested but Edge/Chrome not found.' }
    Write-Host ("PDF engine: " + $(if ($browser) { "Browser ($browser)" } else { 'Built-in text writer' }))

    $generated = @()
    foreach ($app in $appList.Apps) {
        $smoke = $smokeData.Apps | Where-Object { $_.IntuneAppName -eq $app.IntuneAppName }

        if ($app.InstallationCheck -eq 'Failed') {
            $rows = @(
                (New-Row 'App Smoke Test' 'NA' 'Skipped' 'App installation failed on smoke test VM'),
                (New-Row 'Application Control Allowlist Check' 'NA' 'Skipped' 'App installation failed on smoke test VM'),
                (New-Row 'Qualys Scan' 'NA' 'Skipped' 'App installation failed on smoke test VM'),
                (New-Row 'Crowdstrike Scan' 'NA' 'Skipped' 'App installation failed on smoke test VM'),
                (New-Row 'App Upgrade Check' 'NA' 'Skipped' 'App installation failed on smoke test VM')
            )
            $overall = 'Failed'
        }
        else {
            $rows = @(Get-SmokeRows $smoke $app) + (Get-WdacRow $app) + (Get-QualysRow $app) + (Get-CrowdstrikeRow $app) + (Get-ContinuousRow $app)
            $overall = if ((@($rows | Where-Object { $_.Status -eq 'Failed' }).Count -gt 0) -or ($smoke.OverAllResult -eq 'Failed')) { 'Failed' } else { 'Passed' }
        }

        $deps = @()
        foreach ($d in @($depLog | Where-Object { $_.ParentAppName -eq $app.IntuneAppName })) {
            foreach ($c in $d.ChildApps) {
                if ($null -eq $c.Status) { continue }
                $deps += [pscustomobject]@{
                    Parent = $d.ParentAppName; Child = $c.DisplayName
                    Status = if ($c.Status -eq 'Success') { 'Success' } else { 'Failed' }
                    Reason = if ($c.Status -eq 'Success') { 'NA' } else { [string]$c.Reason }
                }
            }
        }

        $report = [pscustomobject]@{
            AppName = $app.IntuneAppName; AppVersion = $app.AppSetupVersion; AppID = $app.AppID
            BuildTag = $IAF_BUILD_TAG; Generated = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
            Overall = $overall; Rows = $rows; Dependencies = $deps
        }
        #IAF_TestResult_<AppID>_<FAM ID><App Name>_<App Version>_<Date>.PDF
        $CurrentDate = Get-Date -Format "ddMMMyyyy"
        $pdfPath = Join-Path $OutputDirectory ("IAF_TestResult_{0}_{1}{2}_{3}_{4}.pdf" -f (Get-SafeFileName $app.AppID), (Get-SafeFileName $app.FamilyID), (Get-SafeFileName $app.IntuneAppName), (Get-SafeFileName $app.AppSetupVersion), (Get-SafeFileName $CurrentDate))
        if (Test-Path $pdfPath) { Remove-Item $pdfPath -Force }

        if ($browser) {
            try { Write-PdfWithBrowser $report $pdfPath $browser }
            catch { Write-Host "Browser PDF failed ($($_.Exception.Message)); using text writer."; Write-PdfPlainText $report $pdfPath }
        }
        else { Write-PdfPlainText $report $pdfPath }

        Write-Host "[$($app.AppID)] Report created: $pdfPath ($overall)"
        
        #Upload to catalogue
        $upload = Add-CatalogueAttachment -AccessToken $AccessToken -AppID $app.AppID -FilePath $pdfPath
        Write-Host "Catalogue upload Success."
        $generated += $pdfPath
    }

    Write-Host "Done. $($generated.Count) report(s) generated."
}
catch {
    Write-Host "PS_ERROR_DESC= Runtime error occurred while creating scan report. Exception: $($_.Exception.Message)"
    exit 1
}