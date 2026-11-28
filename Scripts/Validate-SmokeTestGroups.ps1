<#
.SYNOPSIS
    This script updates the  assignment for the published application based on the Smoke Test groups available.

.DESCRIPTION
    This script updates the  assignment for the published application based on the Smoke Test groups available.

.EXAMPLE
    .\Validate-SmokeTestGroups.ps1

.NOTES
    FileName:    Validate-SmokeTestGroups.ps1
    Author:      Daniyal Ahmad
    Created:     2025-07-31

    Version history:
    1.0.0 - (2025-07-31) Script created
#>
[CmdletBinding(SupportsShouldProcess = $true)]
param (
    [parameter(Mandatory = $true)]
    [ValidateNotNullOrEmpty()]
    [string]$TenantID,

    [parameter(Mandatory = $true)]
    [ValidateNotNullOrEmpty()]
    [string]$ClientID,

    [ValidateNotNullOrEmpty()]
    [string]$ClientSecret = $env:CLIENT_SECRET
)

Import-Module "$($env:WORKSPACE)/Scripts/UpdateCatalogue.psm1"

function Get-AppsInfo{
    param(
        [Parameter(Mandatory = $true)]
        [string]$AccessToken,
        [Parameter(Mandatory = $true)]
        [string]$AppID
    )
    try{
        $headers = @{
            "accept"        = "application/json"
            "Authorization" = "Bearer $AccessToken"        
        }

        #URL to fetch all the applications from catalogue
        $base_uri = "$($env:APP_CATALOGUE_BASE_URL)/applications/$($AppID)"
        $result = Invoke-RestMethod -Method GET -Uri $base_uri -Headers $headers
        return $result
    }
    catch{
        Write-Host "Failed to Fetch the Apps. Error: $_"
        return "Failed"
    }
}

#Check if the group exists in the Adminitrative unit
function Get-GroupinAU {
    param(
        [string]$adminUnitID
    )
    try{
        #Fetch All groups under the AU
        $members1 = Get-MgDirectoryAdministrativeUnitMemberAsGroup -AdministrativeUnitId $adminUnitID -All
        return $members1
    }
    catch{
        Write-Host "Failed to fetch group details from $adminUnitObj.Id" 
        exit 1
    }
} 

#Create LE Test Group in AU
function Create-LETest_group{
    param(
        [Parameter(Mandatory = $true)]
        $AppName,
        [Parameter(Mandatory = $true)]
        $adminUnitID
    )

    try{
        #Check if the group exists
        $GroupName = $env:ENTRA_GROUP_PREFIX + $AppName

        # Create the group if it doesn't exist
        $params = @{
            "@odata.type" = "#microsoft.graph.group"
            description = $GroupName
            displayName = $GroupName
            mailEnabled = $false
            mailNickname = $GroupName
            securityEnabled = $true
        }
 
        $NewGroupInfo = New-MgDirectoryAdministrativeUnitMember -AdministrativeUnitId $adminUnitID -BodyParameter $params
        Write-Host "Success: Group '$GroupName' created."

        return @{
            Name = $NewGroupInfo.AdditionalProperties.displayName
            Id = $NewGroupInfo.id
        }
    }
    catch{
        Write-Host "Failed: Group '$GroupName' creation."
    
    }
 

}

#Get Catalogue token for WPS catalogue
$token = Get-CatalogueAccessToken -clientSecret $ClientSecret # Created token for catalogue entry

#Setup Connection with MSintune(MGGraph)
$secretKey = ConvertTo-SecureString $ClientSecret -AsPlainText -Force
$Credential = New-Object System.Management.Automation.PSCredential ($ClientID, $secretKey)

# Connect to MSIntune
$msgraph_connection = Connect-MgGraph -TenantId $TenantID -Credential $Credential

# Connect by creating an instance to Administarative Units using object ID
$adminUnitObj = Get-MgDirectoryAdministrativeUnit -AdministrativeUnitId $env:AU_OBJECT_ID
$groupinAU = Get-GroupinAU -adminUnitID $adminUnitObj.id

# Construct path for AppsPublishList.json file created in previous stage
$AppsPublishListFileName = "AppsPublishList.json"
$AppsPublishListFilePath = Join-Path -Path (Join-Path -Path $env:BUILD_ARTIFACTSTAGINGDIRECTORY -ChildPath "AppsPublishList") -ChildPath $AppsPublishListFileName
$AppsPublishList = Get-Content -Path $AppsPublishListFilePath | ConvertFrom-Json 

#Fetch the smoke test group details from App.Json for each App to be published
Write-Host "Fetching the Smoke Test Device Groups.."

try{
    #Set the assignment group ID to the App.json for each App
    foreach ($App in $AppsPublishList){
        Write-Host "[Fetching Group details for : $($App.IntuneAppName)]"
        $AppPublishPath = $App.AppPublishFolderPath
        $AppsAssignFilePath = Join-Path -Path $AppPublishPath -ChildPath "App.json" #inside Publish
        $AppJson = Get-Content -Path $AppsAssignFilePath | ConvertFrom-Json
        $AppID = Get-AppID -AppName $App.IntuneAppName

        #Fetch the Test group name
        $SMOKE_TEST_GROUP_NAME_CATALOGUE = (Get-AppsInfo -AccessToken $token -AppID $AppID).IAF_LETest_Entra_Group
        $SMOKE_TEST_GROUP_NAME_FILE = ($AppJson.Assignment | Where-Object {$_.Type -eq "Group" -and $_.Groupdescription -eq "Test Groups for IAF LE Smoke testing"}).GroupName

        #Set Group Name from catalogue or App.json
        $SMOKE_TEST_GROUP_NAME = if (![string]::IsNullOrWhiteSpace($SMOKE_TEST_GROUP_NAME_CATALOGUE)) { $SMOKE_TEST_GROUP_NAME_CATALOGUE } elseif (![string]::IsNullOrWhiteSpace($SMOKE_TEST_GROUP_NAME_FILE)) { $SMOKE_TEST_GROUP_NAME_FILE } else { $null }

        # Check whether the group exists in the AU
        $ExistingGroup = $null

        if (![string]::IsNullOrWhiteSpace($SMOKE_TEST_GROUP_NAME)) {
            $ExistingGroup = $groupinAU | Where-Object {$_.displayName -eq $SMOKE_TEST_GROUP_NAME}
        }

        # Before creating, check if the group name to be created (PREFIX + AppName) already exists in the AU
        if (!$ExistingGroup) {
            $ExpectedGroupName = $env:ENTRA_GROUP_PREFIX + $App.IntuneAppName
            $ExistingGroup = @($groupinAU | Where-Object {$_.displayName -eq $ExpectedGroupName})

            if ($ExistingGroup.Count -gt 1) {
                Write-Host "Multiple groups named '$ExpectedGroupName' found in AU ($($ExistingGroup.id -join ', ')). Resolve manually."
            }
            elseif ($ExistingGroup.Count -eq 1) {
                Write-Host "Group '$ExpectedGroupName' already exists in AU [$($ExistingGroup[0].id)]. Skipping creation."
                $ExistingGroup = $ExistingGroup[0]
            }
            else {
                $ExistingGroup = $null
            }
        }

        # Create group only if no matching group was found in AU by catalogue/App.json name or by PREFIX + AppName
        if (!$ExistingGroup) {

            Write-Host "LE Test group missing. Creating new group..."

            $LETestGroup = Create-LETest_group -AppName $App.IntuneAppName -adminUnitID $adminUnitObj.id
            $SMOKE_TEST_GROUP_NAME = $LETestGroup.Name
            $SMOKE_TEST_GROUP_ID   = $LETestGroup.Id
        }
        else {
            Write-Host "LE Test group already exists."
            $SMOKE_TEST_GROUP_NAME = $ExistingGroup.displayName
            $SMOKE_TEST_GROUP_ID   = $ExistingGroup.id
        }
        
        # Update the catalogue for the test groups
        Update-CatalogueforLETest_Group -AccessToken $token -AppID $AppID -IAF_LE_TEST_GROUP_NAME $SMOKE_TEST_GROUP_NAME -IAF_LE_TEST_GROUP_ID $SMOKE_TEST_GROUP_ID

        #Update the AppJSON
        $AppJson_LE_Assignment = $AppJson.Assignment | Where-Object {$_.Type -eq "Group" -and $_.Groupdescription -eq "Test Groups for IAF LE Smoke testing"}
        $AppJson_LE_Assignment.GroupName = $SMOKE_TEST_GROUP_NAME
        $AppJson_LE_Assignment.GroupID = $SMOKE_TEST_GROUP_ID

        #Updating the AssignList with Device Group Name
        $App | Add-Member -MemberType NoteProperty -Name "DeviceGroupName" -Value $SMOKE_TEST_GROUP_NAME -Force
        $App | Add-Member -MemberType NoteProperty -Name "DeviceGroupID" -Value $SMOKE_TEST_GROUP_ID -Force

        # Convert back to JSON with formatting and save it
        Write-Host "Updating the Assignment details in  $AppsAssignFilePath"
        $AppJson | ConvertTo-Json -Depth 10 | Set-Content $AppsAssignFilePath

        #Update the App.json in BUILD_SOURCESDIRECTORY
        $AppFolderName = Split-Path -Path $AppPublishPath -Leaf
        $AppSourceFilePath = Join-Path -Path (Join-Path -Path $env:BUILD_SOURCESDIRECTORY -ChildPath "Apps\$AppFolderName") -ChildPath "App.json"
        if (Test-Path -Path $AppSourceFilePath) {
            $AppSourceJson = Get-Content -Path $AppSourceFilePath | ConvertFrom-Json
            $AppSource_LE_Assignment = $AppSourceJson.Assignment | Where-Object {$_.Type -eq "Group" -and $_.Groupdescription -eq "Test Groups for IAF LE Smoke testing"}
            if ($AppSource_LE_Assignment) {
                $AppSource_LE_Assignment.GroupName = $SMOKE_TEST_GROUP_NAME
                $AppSource_LE_Assignment.GroupID = $SMOKE_TEST_GROUP_ID
                Write-Host "Updating the Assignment details in  $AppSourceFilePath"
                $AppSourceJson | ConvertTo-Json -Depth 10 | Set-Content $AppSourceFilePath
            }
            else {
                Write-Host "No LE Smoke test assignment found in $AppSourceFilePath"
            }
        }
        else {
            Write-Host "App.json not found in sources: $AppSourceFilePath"
        }

        Write-Host "[Smoke Test Group validation completed for $($App.IntuneAppName)]"
    }
    # Save the updated JSON back to the file
    Write-Host "Updated the AppPublishList.json with the Smoke test groups for each app!"
    $AppsPublishList | ConvertTo-Json -Depth 10 | Set-Content $AppsPublishListFilePath    
}
catch{
    Write-Host "Aborting Pipeline. Error: $_"
    exit 1
}