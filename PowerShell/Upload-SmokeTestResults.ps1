<#
.SYNOPSIS
    Uploads the smoke test results to WPS Catalogue

.DESCRIPTION
     Uploads the smoke test results to WPS Catalogue

.NOTES
    FileName: Upload-SmokeTestResults.ps1
    Author: Daniyal Ahmad
    Version: 1.0
#>
Import-Module "$($env:WORKSPACE)/Scripts/UpdateCatalogue.psm1"

function Get-AttachmentsList{
    param(
        [Parameter(Mandatory = $true)]
        [string]$AccessToken,

        [string]$AppID # Incase info required for one App based on AppID
    )

    $headers = @{
        "accept"        = "application/json"
        "Authorization" = "Bearer $AccessToken"        
    }
    try{
        $URL = "https://wps-appcatalogue.allianz.com/api/v1/applications/${AppID}/attachments"
        $response = Invoke-RestMethod -Method GET -Uri $URL -Headers $headers        
        return $response
    }
    catch{
        Write-Host "Failed to Fetch the attachment list for appid (${AppID}). Error: $_"
        return "Failed"
    }
}

# WPS Catalogue Access token
$AccessToken = Get-CatalogueAccessToken -clientSecret $env:CLIENT_SECRET

#MARK: Smoke Test Results consolidated file path
$IAF_BUILD_TAG = "$($env:IAF_JOBNAME)_$($env:IAF_BUILD)"
$ScanFolder = Join-Path -path $env:LEScanFolder -ChildPath $IAF_BUILD_TAG
$TestResult_Final_Data_FilePath = Join-Path -Path $ScanFolder -ChildPath $env:LESmokeTestResultFile

if(Test-Path $TestResult_Final_Data_FilePath){
    $SmokeTestResultContent = (Get-Content -Path $TestResult_Final_Data_FilePath -Raw | ConvertFrom-Json).Apps
}

Write-Host "------------- Uploading Smoke test reports to WPS Catalogue ---------------"
foreach($entry in $SmokeTestResultContent){
   Write-Host "[ $($entry.AppID) ]"
   $TestReportPath = $entry.TestReportPath
    if($TestReportPath -and (Test-Path $TestReportPath)){
        try{
            $FileNameConvention = "IAF_SmokeTest_$($entry.AppID)_$($entry.FamilyID)$($entry.IntuneAppName)_$($entry.AppSetupVersion)"
            $Attachment = Get-AttachmentsList -AccessToken $AccessToken -AppID $entry.AppID
            $CurrentDate = Get-Date -Format "ddMMMyyyy"

            $Available  = @($Attachment.attachments | Where-Object {$_.file_name -like "$($FileNameConvention)_*" }).file_name
            if(@($Available).Count -eq 0){
                $FileName = "IAF_SmokeTest_$($entry.AppID)_$($entry.FamilyID)$($entry.IntuneAppName)_$($entry.AppSetupVersion)_$($CurrentDate)_v1.pdf"
            }
            else{
                $MaxVersion = ($Available | ForEach-Object {
                    if ($_ -match '_v(\d+)\.pdf$') {
                        [int]$Matches[1]
                    }
                } | Measure-Object -Maximum).Maximum

                $FileName = "IAF_SmokeTest_$($entry.AppID)_$($entry.FamilyID)$($entry.IntuneAppName)_$($entry.AppSetupVersion)_$($CurrentDate)_v$($MaxVersion + 1).pdf"
            }

            $DestinationFile = Join-Path (Split-Path $TestReportPath -Parent) $FileName
            Copy-Item -Path $TestReportPath -Destination $DestinationFile
            $upload = Add-CatalogueAttachment -AccessToken $AccessToken -AppID $entry.AppID -FilePath $DestinationFile
            Write-Host "[Upload Success] : $DestinationFile"
        }
        catch{
            Write-Host "[Upload Failed] : $TestReportPath"
            Write-Host "Failed to upload file to WPS catalogue !!"
        }
    }
    else{
        Write-Host "[Upload Skipping] Path Not Found for $($entry.AppID)"
    
    }   
    
    Write-Host "------------------------------------------"
}