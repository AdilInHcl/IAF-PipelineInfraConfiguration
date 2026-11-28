<#
.SYNOPSIS
    This script is responsible for changing the filter of QS group IAT testing.
 
.DESCRIPTION
    This script is responsible for changing the filter of QS group IAT testing.

.NOTES
    FileName:    QsGroupUpdateFilter.ps1
    Author:      Daniyal Ahmad   
    Created:     17-Nov-2026
#>


[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [string]$clientSecret = $env:clientSecret,
    [string]$tenantId = $env:ARM_TENANT_ID,
    [string]$clientId = $env:ARM_CLIENT_ID
) 

#Fetch the applications from Intune
function Get-IntuneApplications{

    
    #Fetching Intune App Data
    $MaxRetries  = 5
    $RetryDelay  = 30
    $Attempt     = 0
    $Win32AppResources    = $null
    while ($Attempt -lt $MaxRetries -and $null -eq $Win32AppResources) {
        $Attempt++
        try {
            $Win32AppResources = Invoke-MSGraphOperation -Get -APIVersion "Beta" -Resource "deviceAppManagement/mobileApps?`$filter=isof('microsoft.graph.win32LobApp')"
        }
        catch {
            Write-Output "$_"
            Write-Output -InputObject "Failed to fetch to inutne apps on attempt $Attempt/$MaxRetries : ErrMsg. Retrying in $RetryDelay seconds..."
            Start-Sleep -Seconds $RetryDelay
        }
    }

    if (-not $Win32AppResources) {
        throw "Failed to extract app details from Intune after $MaxRetries attempts."
    }

    return $Win32AppResources

}

#######################################
#MARK: CONNECT TO MS INTUNE GRAPH
#######################################
try {
    $AuthToken = Connect-MSGraphRequest -TenantID $tenantId -ClientID $clientId -ClientSecret $clientSecret -ErrorAction Stop
    Write-Output "Connected to Intune Graph successfully."
}
catch {
    Write-Output "PS_ERROR_DESC= Failed to connect to Intune Graph: $($_.Exception.Message)"
    exit 1
}


#######################################
#MARK: FETCH All INTUNE APPS
#######################################
#$IntuneApps = Get-IntuneApplications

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

############################################
#MARK: LOAD PAYLOAD JSON FROM PREVIOUS STAGE
############################################
$FileBasePath = "C:\Temp\$($env:JOB_NAME)"
$Filename = "IAT_FILTER_CHANGE_PAYLOAD_$($env:BUILD_NUMBER).json"
$FilePath = Join-Path -Path $FileBasePath -ChildPath $Filename

if(-not (Test-Path $FilePath)){
    Write-Output "Failed: $FilePath not found !!"
    exit 1
}

$IATPayloadContent = Get-Content -Raw -Path $FilePath | ConvertFrom-Json

# Records the outcome per app so the summary at the end can group them (FilterChange keeps its existing values)
function Set-FilterResult($App, [string]$Status, [string]$Reason) {
    $App | Add-Member -NotePropertyName "FilterChange" -NotePropertyValue $Status -Force
    $App | Add-Member -NotePropertyName "FilterChangeReason" -NotePropertyValue $Reason -Force
}

foreach($App in $IATPayloadContent){
    
    if(($App.amcavcc_test_entra_groups) -and ($App.amcavcc_test_entra_groups_entra_id)){
        
        if ($App.amcavcc_test_entra_groups -like "$($env:AOIAT_ENTRA_GROUP_PREFIX)*") {

            # Find the assignment for the group
            $Assignments = Invoke-MgGraphRequest -Method GET -Uri "https://graph.microsoft.com/beta/deviceAppManagement/mobileApps/$($App.IntuneObjectId)/assignments"
            #$MatchedId = $Assignments | Where-Object {$_.Id -like "$($App.amcavcc_test_entra_groups_entra_id)*"}
            $MatchedId = $Assignments.value | Where-Object {$_.target.groupId -eq $App.amcavcc_test_entra_groups_entra_id}

            if($MatchedId){
                if(-not ($MatchedId.target.deviceAndAppManagementAssignmentFilterId -eq $App.Filter.Id)){
                    #create input params for the update 
                    $params = @{
                        target = @{
                            "@odata.type" = "#microsoft.graph.groupAssignmentTarget"
                            groupId = $App.amcavcc_test_entra_groups_entra_id
                            deviceAndAppManagementAssignmentFilterId = $App.Filter.Id
                            deviceAndAppManagementAssignmentFilterType = "include"
                        }
                    }

                    ######################################
                    #MARK: Update the Filter 
                    ######################################
                    try{
                        Update-MgDeviceAppManagementMobileAppAssignment `
                            -MobileAppId $App.IntuneObjectId `
                            -MobileAppAssignmentId $MatchedId.id `
                            -BodyParameter $params
    
                            Set-FilterResult $App "Success" "Filter changed"
                    }
                    catch{
                        Write-Host "[$($App.AppID) | $($App.IntuneAppName)] Failed to change filter on [$($App.amcavcc_test_entra_groups)] to $($App.Filter.Name): $_"
                        Set-FilterResult $App "Failed" "Intune update error: $($_.Exception.Message)"
                    }
                }
                else{
                    Set-FilterResult $App "Already Assigned" "Filter already assigned"
                }
            }
            else{
                Set-FilterResult $App "Failed" "Entra group not assigned to app in Intune"
            }
        }
        else{
            Set-FilterResult $App "Failed" "Entra group name does not start with '$($env:AOIAT_ENTRA_GROUP_PREFIX)'"
        }
    }
    else{
        Set-FilterResult $App "Failed" "Test Entra group not found in WPS App Catalogue"
    }

}

###################################################
#MARK: Console summary (grouped, fixed order)
###################################################
$Results = @($IATPayloadContent)
$Sections = @(
    @{ Title = "1. Filter changed successfully";                       Match = { $_.FilterChange -eq "Success" } },
    @{ Title = "2. Filter already assigned (no change needed)";        Match = { $_.FilterChange -eq "Already Assigned" } },
    @{ Title = "3. Failed - Intune update error";                      Match = { $_.FilterChangeReason -like "Intune update error*" } },
    @{ Title = "4. Failed - Entra group not assigned to app in Intune"; Match = { $_.FilterChangeReason -eq "Entra group not assigned to app in Intune" } },
    @{ Title = "5. Failed - Entra group name does not start with '$($env:AOIAT_ENTRA_GROUP_PREFIX)'"; Match = { $_.FilterChangeReason -like "Entra group name does not start*" } },
    @{ Title = "6. Failed - Test Entra group not found in WPS App Catalogue"; Match = { $_.FilterChangeReason -eq "Test Entra group not found in WPS App Catalogue" } }
)

Write-Host ""
Write-Host "=================================================================="
Write-Host " FILTER CHANGE SUMMARY   Total: $($Results.Count)"
Write-Host "   Success: $(@($Results | Where-Object { $_.FilterChange -eq 'Success' }).Count)   |   Already assigned: $(@($Results | Where-Object { $_.FilterChange -eq 'Already Assigned' }).Count)   |   Failed: $(@($Results | Where-Object { $_.FilterChange -eq 'Failed' }).Count)"
Write-Host "=================================================================="
foreach ($Section in $Sections) {
    $Rows = @($Results | Where-Object $Section.Match | Sort-Object { [int]$_.AppID })
    Write-Host ""
    Write-Host "$($Section.Title) : $($Rows.Count)"
    if ($Rows.Count -gt 0) {
        ($Rows | Select-Object AppID, IntuneAppName,
                    @{ Name = 'TestEntraGroup'; Expression = { if ($_.amcavcc_test_entra_groups) { $_.amcavcc_test_entra_groups } else { '-' } } },
                    @{ Name = 'Filter'; Expression = { $_.Filter.Name } } |
            Format-Table -AutoSize | Out-String -Width 250).TrimEnd() | Write-Host
    }
}
$Unclassified = @($Results | Where-Object { -not $_.FilterChange })
if ($Unclassified.Count -gt 0) {
    Write-Host "Not processed (no result recorded) : $($Unclassified.Count)"
    ($Unclassified | Select-Object AppID, IntuneAppName | Format-Table -AutoSize | Out-String -Width 250).TrimEnd() | Write-Host
}

###################################################
#Update the payload file with Filter change status
###################################################
if(@($IATPayloadContent).Count -gt 0){
    $AppsFilterChange = $IATPayloadContent | ConvertTo-Json -Depth 10
    Out-File -InputObject $AppsFilterChange -FilePath $FilePath
}

###################################################
#Check if all filter changes were Successful
###################################################
$FailedAssignments = $IATPayloadContent | Where-Object {$_.FilterChange -eq "Failed"}
if(@($FailedAssignments).Count -eq @($IATPayloadContent).Count){
    Write-Output "PS_ERROR_DESC= Failed to change filters for all apps."
    exit 1
}