<#
.SYNOPSIS
    This script is responsible for changing the filter of QS group IAT testing.
 
.DESCRIPTION
    This script is responsible for changing the filter of QS group IAT testing.

.NOTES
    FileName:    QsGroupUpdateFilter.ps1
    Author:      Daniyal Ahmad   
    Created:     11-Nov-2026
#>
[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [string]$WPSAppID  = $env:WPSAppID,
    [string]$clientSecret = $env:clientSecret,
    [string]$tenantId = $env:ARM_TENANT_ID,
    [string]$clientId = $env:ARM_CLIENT_ID
) 

Import-Module "$($env:WORKSPACE)/Scripts/UpdateCatalogue.psm1"

#Get the Filter GUID from Intune
function Get-IntuneFilterId {
      [CmdletBinding()]
      param(
          [Parameter(Mandatory, ValueFromPipeline)]
          [string]$FilterName
      )

      
    $uri = "https://graph.microsoft.com/beta/deviceManagement/assignmentFilters"
    $filters = @()

    # Handle paging
    do {
        $response = Invoke-MgGraphRequest -Method GET -Uri $uri
        $filters += $response.value
        $uri = $response.'@odata.nextLink'
    } while ($uri)

    $match = if (@($filters).Count -gt 0) {
        $filters | Where-Object { $_.displayName -eq $FilterName }
    } else {
        Write-Output "Failed to fetch filter details from intune."
        return $false
    }

    if (-not $match) {
        Write-Warning "No filter found with name '$FilterName'."
        return $false
    }

    $result = $match | ForEach-Object {
        [PSCustomObject]@{
            Name     = $_.displayName
            Id       = $_.id
            Platform = $_.platform
        }
    }

    return $result
  }

######################################
#MARK: Connect to MgGraph
######################################
try{
    # Convert the client secret to a secure string
    $secretKey = ConvertTo-SecureString $clientSecret -AsPlainText -Force

    # Create a PSCredential object for authentication
    $Credential = New-Object System.Management.Automation.PSCredential ($clientId, $secretKey)

    # Connect to Microsoft Graph API using the provided credentials and tenant ID
    Connect-MgGraph -TenantId $tenantId -Credential $Credential
    Write-Host "Successfully logged in to the Azure Tenant"
}
catch{
    Write-Output "Failed to connect to Intune. $_"
    exit 1
}

######################################
#MARK: Filter ID mapping
######################################
$FilterMap = [PSCustomObject]@{
     "Cloud AVC" = "AVC - All TEST Virtual PCs"
     "AMC GEN2" = "ALL AMC Devices"
     "Both" = "All-AMC and AVC-Dedicated"
}

#########################################################
#MARK: Fetch All the application data from WPS Catalogue
#########################################################
$token = Get-CatalogueAccessToken -clientSecret $env:clientSecret
# ========== Filtered Apps for Automated trigger ========
if ($($env:OnDemandTrigger) -eq "ALL"){
    try{
        $Apps = Get-AppsInfo -AccessToken $token

        #Filter Out the Apps in "AO Testing" and "InProgress"
        $FilteredApps = $Apps | Where-Object `
                                { ($_.IAF_Pipeline -in @('WingetApp','EvergreeApp','CustomApp')) -and
                                 (($_.AVCC_Workflow_Phase -eq "AO Testing" -and $_.AVCC_Status -eq "In Progress") -or ($_.AMC_Workflow_Phase -eq "AO Testing" -and $_.AMC_Status -eq "In Progress"))
                                }
    }
    catch{
        Write-Output "Failed to connect and fetch data from WPS Catalogue. $_"
        exit 1
    }
}
# ========== Filtered Apps for Manual trigger ========
elseif($($env:OnDemandTrigger) -eq "MANUAL"){
    $FilteredApps = @()
    $WPSAppID = $WPSAppID -split ","
    foreach($entry in $WPSAppID){
        $FilteredApps += Get-AppsInfo -AccessToken $token -AppID $entry
    }
}

#########################################################
#MARK: Check for Apps that require filter change
#########################################################
$AppsFilterChange = @()

$SkippedApps = @()

foreach ($App in $FilteredApps){
    if ($App.application_intune_id -and $App.application_intune_name){


        ################################################
        #MARK: Set the Filter ID based on Scope tags
        ################################################
        if (("Cloud AVC" -in $App.Target_Platforms) -and ("AMC GEN2" -in $App.Target_Platforms)){
            $FilterID = Get-IntuneFilterId -FilterName $FilterMap.Both
        }
        elseif (($App.Target_Platforms -eq "Cloud AVC")){
            $FilterID = Get-IntuneFilterId -FilterName $FilterMap.'Cloud AVC'
        }
        elseif (($App.Target_Platforms -eq "AMC GEN2")){
            $FilterID = Get-IntuneFilterId -FilterName $FilterMap.'AMC GEN2'
        }

        # Create a list of Apps to be processed
        $AppObj = [PSCustomObject]@{
            AppID = $App.AppID
            IntuneAppName  = $App.application_intune_name
            IntuneObjectId = $App.application_intune_id
            TargetPlatform = $App.Target_Platforms
            Filter = $FilterID
            amcavcc_test_entra_groups = $App.amcavcc_test_entra_groups
            amcavcc_test_entra_groups_entra_id = $App.amcavcc_test_entra_groups_entra_id
        }

        #Add to the list
        $AppsFilterChange += $AppObj

    }
    else{
        $SkippedApps += [PSCustomObject]@{ AppID = $App.AppID; AppName = $App.application_name }
    }

}

#########################################################
#MARK: Console summary
#########################################################
$ListTitle = if ($env:OnDemandTrigger -eq "MANUAL") { "Apps requested (OnDemand Trigger)" } else { "Apps with IAT testing completed and ready for AO testing" }
Write-Host ""
Write-Host "=================================================================="
Write-Host " $ListTitle : $(@($FilteredApps).Count)"
Write-Host " Ready for filter change : $(@($AppsFilterChange).Count)   |   Skipped (no Intune Object ID) : $(@($SkippedApps).Count)"
Write-Host "=================================================================="
if (@($AppsFilterChange).Count -gt 0) {
    Write-Host "Ready for filter change:"
    ($AppsFilterChange |
        Select-Object AppID, IntuneAppName,
            @{ Name = 'TargetPlatform'; Expression = { @($_.TargetPlatform) -join ', ' } },
            @{ Name = 'Filter'; Expression = { if ($_.Filter) { $_.Filter.Name } else { '<not found>' } } } |
        Format-Table -AutoSize -Wrap | Out-String -Width 250).TrimEnd() | Write-Host
}
if (@($SkippedApps).Count -gt 0) {
    Write-Host ""
    Write-Host "Skipped (no Intune Object ID):"
    ($SkippedApps | Format-Table -AutoSize | Out-String -Width 250).TrimEnd() | Write-Host
}

#########################################################
#MARK: Output file
#########################################################
$OutFileBasePath = "C:\Temp\$($env:JOB_NAME)"
if(-not (Test-Path $OutFileBasePath)){New-Item -Path $OutFileBasePath -ItemType "Directory"}
$OutFilename = "IAT_FILTER_CHANGE_PAYLOAD_$($env:BUILD_NUMBER).json"
$OutFilePath = Join-Path -Path $OutFileBasePath -ChildPath $OutFilename

#Save the file
if(@($AppsFilterChange).Count -gt 0){
    $AppsFilterChange = $AppsFilterChange | ConvertTo-Json -Depth 10
    Out-File -InputObject $AppsFilterChange -FilePath $OutFilePath
}
else{
    Write-Host "No Apps detected for filter change."
    exit 0
}