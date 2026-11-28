<#
.SYNOPSIS
    This script is responsible for copying App onboarded files from GitHub Repository to the Evergreen Latest version and Jenkins work folder.
 
.DESCRIPTION
     This script is responsible for copying App onboarded files from GitHub Repository to the Evergreen Latest version and Jenkins work folder.

.NOTES
    FileName:    Sync-OnboardedApps.ps1
    Author:      Daniyal Ahmad/ Adil Ansari
    Contact:     
    Created:     
#>

#Input Parameters for repo and owner of the github
[CmdletBinding(SupportsShouldProcess = $true)]
param (

    [ValidateNotNullOrEmpty()]
    [string]$github_owner = $env:GITHUB_OWNER_APPPACKAGING,

    [parameter(Mandatory = $true)]
    [ValidateNotNullOrEmpty()]
    [string]$repository,
 
    [ValidateNotNullOrEmpty()]
    [string]$githubtoken = $env:GIT_PAT_PSW
)

Import-Module "$($env:WORKSPACE)/Scripts/UpdateCatalogue.psm1"

#Set Up Variables
$Headers = @{"Authorization" = "Bearer $githubtoken"}
$Root_Path =  $env:BUILD_SOURCESDIRECTORY
$local_path = "$Root_Path\Apps_temp"
$appList_path = "$Root_Path\appList.json"

# Ensure local folder exists
if (-not (Test-Path $local_path)) {
    New-Item -ItemType Directory -Path $local_path | Out-Null
}

# -------------------------------------
#MARK: Download Apps Folder from Github
# -------------------------------------
Write-Host "Syncing the Apps Data from: $github_owner/$repository"
try {
    
    git clone --branch $env:GITHUB_ONBOARDING_REPO_BRANCH --single-branch "https://$($githubtoken):x-oauth-basic@github.developer.allianz.io/$github_owner/$repository.git" $local_path 2>$null

    $AppsunzippedFolder = Join-path -Path $local_path -ChildPath "Apps"
    #$ApplistjsonPath = Join-path -Path $local_path -ChildPath "appListOld.json"

    #Copy-Item -Path $ApplistjsonPath -Destination $env:BUILD_SOURCESDIRECTORY -Recurse -Force #Move the applist.json
    Copy-Item -Path $AppsunzippedFolder -Destination $env:BUILD_SOURCESDIRECTORY -Recurse -Force #Move the Apps folder to build source directory

    Remove-Item -Path $local_path -Recurse -Force
    }
catch{
    Write-Output "PS_ERROR_DESC= $_"
    exit 1
    }

# --------------------------------------------------------------
# MARK: Create an upgrade applist.json based on the WPS Catlogue
# --------------------------------------------------------------
#########################################################
#Fetch All the application data from WPS Catalogue
#########################################################
try {
    Write-Host "Connecting to WPS Catalogue..."
    $token = Get-CatalogueAccessToken -clientSecret $env:CLIENT_SECRET

    Write-Host "Extracting information for all applications..."
    $Apps = Get-AppsInfo -AccessToken $token

    Write-Host "Total Apps: $(@($Apps).Count)"
    # ========== Filtered Apps for E2E trigger ========
    $FilteredApps = $Apps | Where-Object `
                            {   ($_.IAF_Pipeline -in @('WingetApp','EvergreenApp','CustomApp')) -and
                                (($_.AVCC_Workflow_Phase -eq "Production" -and $_.AVCC_Status -eq "Complete") -or ($_.AMC_Workflow_Phase -eq "Production" -and $_.AMC_Status -eq "Complete")) -and
                                (![string]::IsNullOrWhiteSpace($_.IAF_App_Name))
                            }
    #$FilteredApps | Select-Object appid, family_id, application_name,IAF_App_Name
    $LatestApps = $FilteredApps |
                    Group-Object family_id |
                    ForEach-Object {
                        $_.Group |
                        Sort-Object {[int]$_.appid} -Descending |
                        Select-Object -First 1
                    }

    Write-Host "Total Apps detected for upgrade after filtering: $(@($LatestApps).Count)" 
    #$LatestApps | Select-Object appid, family_id, application_name,IAF_App_Name

}
catch{
    Write-Output "PS_ERROR_DESC= Failed to connect and fetch data from WPS Catalogue. $_"
    exit 1
}

######################################
#Create JSON payload for IAF
######################################
try {
    if ($LatestApps) {

        $apps = @()
        $SkippedApps = @()

        foreach ($Apps_Info in $LatestApps) {

            # Mandatory fields validation
            $MandatoryFields = @{
                IntuneAppName             = $Apps_Info.IAF_App_Name
                IntuneAppNamingConvention = $Apps_Info.IAF_IntuneAppNamingConvention
                AppPublisher              = $Apps_Info.Publisher
                AppID                     = $Apps_Info.IAF_Source_ID
                AppFolderName             = $Apps_Info.IAF_App_Name
            }

            $MissingFields = $MandatoryFields.GetEnumerator() | Where-Object {
                [string]::IsNullOrWhiteSpace($_.Value)
            } | Select-Object -ExpandProperty Key

            if ($MissingFields) {

                $SkippedApps += [PSCustomObject]@{
                    AppID         = $Apps_Info.IAF_Source_ID
                    AppName       = $Apps_Info.IAF_App_Name
                    MissingFields = $MissingFields
                }

                Write-Warning "Skipping App [$($Apps_Info.IAF_Source_ID)] - Missing mandatory fields: $($MissingFields -join ', ')"
                continue
            }

            # Build the applist payload object
            $dataload = [PSCustomObject]@{
                IntuneAppName             = $Apps_Info.IAF_App_Name
                IntuneAppNamingConvention = $Apps_Info.IAF_IntuneAppNamingConvention
                AppPublisher              = $Apps_Info.Publisher
                AppID                     = $Apps_Info.IAF_Source_ID
                AppFolderName             = $Apps_Info.IAF_App_Name
                InstallerType             = $Apps_Info.IAF_Installer_Type
                FamilyId                  = $Apps_Info.family_id
            }

            # Set CommandLine based on App Source (Winget or Evergreen)
            if ($Apps_Info.IAF_Pipeline -eq "WingetApp") {

                $dataload | Add-Member -MemberType NoteProperty -Name "AppSource" -Value "Winget"
                $dataload | Add-Member -MemberType NoteProperty -Name "Commandline" -Value $Apps_Info.IAF_Command_Line

            }
            elseif ($Apps_Info.IAF_Pipeline -in @("EvergreenApp", "CustomApp")) {

                $dataload | Add-Member -MemberType NoteProperty -Name "AppSource" -Value "Evergreen"

                # Check if filters present for the Evergreen app
                if ($Apps_Info.IAF_Command_Line) {

                    $FilterObject = @{}
                    $Apps_Info.IAF_Command_Line -split ";" | ForEach-Object {

                        $Key, $Value = $_ -split ":", 2

                        if (-not [string]::IsNullOrWhiteSpace($Key)) {
                            $FilterObject[$Key.Trim()] = $Value.Trim()
                        }
                    }

                    if ($FilterObject.Count -gt 0) {
                        $dataload | Add-Member -MemberType NoteProperty -Name "FilterOptions" -Value @([PSCustomObject]$FilterObject)
                    }
                }
            }
            else {

                $dataload | Add-Member -MemberType NoteProperty -Name "AppSource" -Value $Apps_Info.IAF_Pipeline

            }

            #Check for AppDependency
            if ($Apps_Info.Software_dependency) {
                $dataload | Add-Member -MemberType NoteProperty -Name "AppDependency" -Value "Yes"

            }

            $apps += $dataload
        }

        # Valid Apps JSON
        $ResultObject = @{
            Apps = $apps
        }

        $JsonOutput = $ResultObject | ConvertTo-Json -Depth 10

        $AppJsonFilePath = Join-Path `
            -Path $env:BUILD_SOURCESDIRECTORY `
            -ChildPath "appList.json"

        $JsonOutput | Out-File `
            -FilePath $AppJsonFilePath `
            -Encoding UTF8

        # Skipped Apps JSON
        if ($SkippedApps.Count -gt 0) {

            $SkippedAppsObject = @{
                Apps = $SkippedApps
            }

            $SkippedAppsJson = $SkippedAppsObject | ConvertTo-Json -Depth 10

            $SkippedAppsJsonPath = Join-Path `
                -Path $env:BUILD_SOURCESDIRECTORY `
                -ChildPath "skippedAppList.json"

            $SkippedAppsJson | Out-File `
                -FilePath $SkippedAppsJsonPath `
                -Encoding UTF8

            Write-Warning "Skipped app list written to $SkippedAppsJsonPath"
        }

        Write-Host ""
        Write-Host "appList.json placed inside $($env:BUILD_SOURCESDIRECTORY)" 
        Write-Host "Valid Apps Processed : $($apps.Count)" 
        Write-Host "Skipped Apps        : $($SkippedApps.Count)"
    }
    else {
        Write-Output "PS_ERROR_DESC= No Apps detected for upgrade request."
        exit 1
    }
}
catch {
    Write-Output "PS_ERROR_DESC= Failed to generate appList.json. $($_.Exception.Message)"
    exit 1
}