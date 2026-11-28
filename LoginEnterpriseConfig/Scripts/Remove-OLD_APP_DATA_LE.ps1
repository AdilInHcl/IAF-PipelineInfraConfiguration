<#
.SYNOPSIS
    This script checks for any stale entries crated during last run of smoke test from LE if there are any.

.DESCRIPTION
    This script deleted the account-group, test suites and application infor from LE console

.NOTES
    FileName:    Remove-OLD_APP_DATA_LE.ps1
    Author:      Daniyal Ahmad
    Created:     2026-09-23
#>
function Get_LE_Applications_Details {
    param (
        $AuthToken = $env:LE_Config_Token,
        [Parameter(Mandatory = $true)]
        [string]$URL,

        $Type
    )

    $headers = @{
        Authorization = "Bearer $AuthToken"
    }

    try {
        $response = Invoke-RestMethod `
            -Uri $URL `
            -Method Get `
            -Headers $headers `
            -ContentType "application/json"

        Write-Host "$($Type) entries Found: $(@($response.items).Count)"
        return $response.items
    }
    catch {
        Write-Output "PS_ERROR_DESC= Error fetching applications: $_"
    }
}
function Delete_LE_Items_By_Id {
    param (
        [Parameter(Mandatory = $true)]
        [string]$APIURL,          # Base URL of your API (without ID)
       
        $authToken = $env:LE_Config_Token,       # Bearer token for authorization
       
        [Parameter(Mandatory = $true)]
        [string]$itemIds            # ID of the application to delete
    )
 
    # Set the headers for authorization
    $headers = @{
        Authorization = "Bearer $AuthToken"
    }
 
    # Construct the full URL including the App ID
    foreach($id in $itemIds){
        $deleteUrl = "$APIURL" + $id
        try {
            # Invoke the DELETE method
            $response = Invoke-RestMethod -Uri $deleteUrl -Method Delete -Headers $headers -ContentType "application/json"
 
            # Output success message
            Write-Host "LE Item having ID $id deleted successfully."
            return "Deleted"
        }
        catch {
             Write-Host "Failed to delete the LE Item with id: $id"
             Write-Output "PS_ERROR_DESC= An error occurred while calling the $deleteUrl : $_"
             return "Failed"
             
        }
    }
    
    
}

$LE_Test_Apps_Path = Join-Path -Path $env:LEConfigJsonPath -ChildPath $env:LE_VM_inputFileName
$LE_Test_Apps = Get-Content -Path $LE_Test_Apps_Path | ConvertFrom-Json

Write-Host "Check if old entries available for the below applications in LE Console:"
Write-Host $LE_Test_Apps.Apps.IntuneAppName -Separator ', '
Write-Host "---------------------------------------------------"

$baseString = "T_51_ST"
$ApiBaseUrl = $env:LE_API_Base_Url

foreach($app in $LE_Test_Apps.Apps){
    
    $appname = $app.IntuneAppName
    $AppId = $app.AppID
    Write-Host "[$appname ($AppId)]"

    $APIURL_testssuites = "https://avc-le-cloud.srv.allianz/publicApi/v7/tests?orderBy=name&direction=asc&filter=$($baseString)_Suite_$($appname)&includeTotalCount=true&testType=applicationTest&include=none"
    $test_suite_info = Get_LE_Applications_Details  -URL $APIURL_testssuites -Type "Test Suite"
    # MARK: Delete test Suites 
    if($test_suite_info.id){
        Write-Host "Test Suite ID: $($test_suite_info.id)"
        $BASEAPIURL = $ApiBaseUrl + "tests/"
        try{
            Delete_LE_Items_By_Id -APIURL $BASEAPIURL  -itemIds $test_suite_info.id
        }
        catch{
            Write-Host "Deletion Failed (Test Suite ID)"
        }
        
    }

    $APIURL_applications = "https://avc-le-cloud.srv.allianz/publicApi/v8-preview/applications?orderBy=name&direction=asc&filter=$($baseString)_$($appname)&includeTotalCount=true"
    $application_info = Get_LE_Applications_Details  -URL $APIURL_applications -Type "Application"
    # MARK: Delete Application based on ID 
    if($application_info){
        Write-Host "Application ID: $($application_info.id)"
        $BASEAPIURL = $ApiBaseUrl + "applications/"
        try{
            Delete_LE_Items_By_Id -APIURL $BASEAPIURL  -itemIds $application_info.id
        }
        catch{
            Write-Host "Deletion Failed (Application ID)"
        }
    }

    $APIURL_groups = "https://avc-le-cloud.srv.allianz/publicApi/v8-preview/account-groups?orderBy=name&direction=asc&includeTotalCount=true&filter=$($baseString)_AccGrp_$($appname)"
    $group_info = Get_LE_Applications_Details  -URL $APIURL_groups -Type "Application group"
    # MARK: Delete application group 
    if($group_info){
        Write-Host "Account Group ID: $($group_info.groupId)"
        $BASEAPIURL = $ApiBaseUrl + "account-groups/"
        try{
            Delete_LE_Items_By_Id -APIURL $BASEAPIURL  -itemIds $group_info.groupId
        }
        catch{
            Write-Host "Deletion Failed (Account Group ID)"
        }
    }
    Write-Host "---------------------------------------------------"

    
}