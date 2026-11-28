#Get Catalogue Access Token
function Get-CatalogueAccessToken{
    param(
        $TenantId = $env:ARM_TENANT_ID,
        $clientId = $env:ARM_CLIENT_ID,
        $clientSecret
    )

    $tokenUrl = "https://login.microsoftonline.com/$TenantId/oauth2/v2.0/token"
    $scope        = "$($env:APP_CATALOGUE_SCOPE_ID)/.default"
    $body = @{
        grant_type    = 'client_credentials'
        client_id     = $clientId
        client_secret = $clientSecret
        scope         = $scope
    }

    $maxRetries = 3

    for($i = 1; $i -le $maxRetries; $i++){
        try{
            $response = Invoke-RestMethod -Uri $tokenUrl -Method Post -Body $body -ContentType 'application/x-www-form-urlencoded' -TimeoutSec 60
            $access_token = $response.access_token
            return $access_token
        }
        catch{
            Write-Warning "Get-CatalogueAccessToken failed. Attempt $i of $maxRetries. Error: $_"

            if($i -eq $maxRetries){
                throw
            }

            Start-Sleep -Seconds 10
        }
    }
}
#Get App Catalogue Status for a specific AppID
function Get-AppCatalogueStatus {
    param(
        [Parameter(Mandatory = $true)]
        [string]$AccessToken,
        [Parameter(Mandatory = $true)]
        [string]$AppID
    )

    $headers = @{
        "accept" = "application/json"
        "Authorization" = "Bearer $AccessToken"
    }

    # Strip "FAM" prefix if present (API expects numeric ID only)
    $numericAppID = $AppID -replace '^FAM', ''
    $uri = "$($env:APP_CATALOGUE_BASE_URL)/applications/$numericAppID"

    try {
        $appData = Invoke-RestMethod -Method Get -Uri $uri -Headers $headers -ErrorAction Stop
        return @{
            Phase = $appData.AMC_Workflow_Phase
            Status = $appData.AMC_Status
            AppID = $AppID
        }
    }
    catch {
        throw "Failed to get app status from catalogue: $($_.Exception.Message)"
    }
}
# Updates AMC_Status to 'On Hold' with a failure reason when smoke test fails.
# This is the AppCatalogueUpdate function called by PollLEResult.ps1.
function AppCatalogueUpdate {
    param(
        [Parameter(Mandatory = $true)]
        [string]$AccessToken,
        [Parameter(Mandatory = $true)]
        [string]$AppID,
        [Parameter(Mandatory = $true)]
        [string]$IntuneAppName,
        [Parameter(Mandatory = $true)]
        [string]$Reason,
        [string]$Comment = ""
    )

    if ($env:PIPELINE_TYPE -eq "TEST"){
        Write-Host "Skipping Catlogue Entry as this is a test run!!"
        return
    }

    $Default_Reason = $Reason
    $en = [char]0x2013
    $Default_Reason = $Reason
    $Reason = $Reason.Split('-')
    $Reason = $Reason -join $en

    ###########################################################
    # Headers for updating and fetching the Apps status in catlogue
    ###########################################################
    $headers_update = @{
        "accept"        = "application/json"
        "Authorization" = "Bearer $AccessToken"
        "Content-Type" = "application/json"
    }

    $headers_fetch = @{
        "accept"        = "application/json"
        "Authorization" = "Bearer $AccessToken"        
    }

    $Uri_Target_Platforms = "$($env:APP_CATALOGUE_BASE_URL)/applications/$($AppID)?fields=Target_Platforms"
    $response = Invoke-RestMethod -Method GET -Uri $Uri_Target_Platforms -Headers $headers_fetch -ErrorAction Stop

    $scopes_status = @()
    foreach ($scope in $response.Target_Platforms) {

        # Build the scope level object
        $data = [PSCustomObject]@{
            platform   = $scope
            new_status = "On Hold"
            on_hold_reason = $Reason
        }

        $scopes_status += $data
    }

    if (@($scopes_status).Count -gt 0){

        #$payloadJson = $payload | ConvertTo-Json -Depth 10
        $payload = @{ updates = $scopes_status }
        $payloadJson = ConvertTo-AsciiJson -InputObject $payload -Depth 10
        
        #URL to update workflow status.
        try{
            $uri = "$($env:APP_CATALOGUE_BASE_URL)/applications/$($AppID)/workflow"
            $status = Invoke-RestMethod -Method PATCH -Uri $uri -Headers $headers_update -Body $payloadJson -ErrorAction Stop

            #Check if the App ID has been added to the Catalogue
            if($status.results.success){
                Write-Host "[$IntuneAppName ($AppID)] -> Catalogue Update [Completed]"
            }else{
                Write-Host "[$IntuneAppName ($AppID)] -> Catalogue Update [Failed]"
            }
        }
        catch{
            Write-Output "PS_ERROR_DESC= Failed to update catalogue for AppID $AppID : $($_.Exception.Message)"
            Exit 1
        }
    }
    else{
        Write-Host "[$IntuneAppName ($AppID)] -> No Scope detected [Failed]"
    }
}
function Get-AppScopeTag{
   param(
        [parameter(Mandatory = $true)]
        [string]$IntuneAppName
    )

    try {
      #Applist.json to fetch the app folder name
        $APPLISTJSONFILENAME = "appList.json"
        $IAF_Source_BINARIESDIRECTORY = "C:\\IntuneAPPFactory\\_work\\$env:IAF_JOBNAME\\$env:IAF_BUILD\\s" 
        Write-Host "IAF Source Directory : $IAF_Source_BINARIESDIRECTORY"
        $APPLISTJSONFILEPATH = Join-Path -Path $IAF_Source_BINARIESDIRECTORY -ChildPath $APPLISTJSONFILENAME

        $APPLISTJSONFILECONTENT = (Get-Content -Path $APPLISTJSONFILEPATH | ConvertFrom-Json).Apps
        
        #============= Put inside Loop =========
        
        $AppFoldername = ($APPLISTJSONFILECONTENT | Where-Object {$_.IntuneAppName -eq $IntuneAppName}).AppFolderName

        $AppJsonPath = Join-path -Path ( Join-Path -Path $IAF_Source_BINARIESDIRECTORY -child "Apps") -ChildPath ( Join-Path -Path $AppFoldername -child "App.json")

        $AppJson = Get-Content -Path $AppJsonPath | ConvertFrom-Json

        $AppScopeTag= $AppJson.Information.ScopeTagName

        $tags = $AppScopeTag | ConvertTo-Json
        return $tags
    }
    catch {
      Write-Output "PS_ERROR_DESC= Error in while reading AO e-mail for Application from applist json in Create_TestSuite_Steps.ps1 script: $_"
      exit 1 
    }
        
}
function ConvertTo-AsciiJson {
    param([Parameter(Mandatory = $true)] $InputObject, [int]$Depth = 10)
    $json = $InputObject | ConvertTo-Json -Depth $Depth
    return [regex]::Replace($json, '[^\u0000-\u007F]', { param($m) '\u{0:x4}' -f [int][char]$m.Value })
}
Export-ModuleMember -Function Get-CatalogueAccessToken, Update-CatlogueStatus, Get-AppCatalogueStatus, Update-AppCataloguePhase, AppCatalogueUpdate, ConvertTo-AsciiJson
