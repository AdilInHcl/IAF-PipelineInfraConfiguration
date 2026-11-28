<#
.SYNOPSIS
    This script deletes multiple Intune Apps from the Intune App Portal.
 
.DESCRIPTION
    This script takes multiple app names as input and deletes them from Microsoft Intune using Microsoft Graph API.


.NOTES
    FileName:    IntuneAppDeletion.ps1
    Author:      Daniyal Ahmad     
#>
# Input Parameters
param (
    [parameter(Mandatory = $true)]
    [ValidateNotNullOrEmpty()]
    [string]$TenantId,

    [parameter(Mandatory = $true)]
    [ValidateNotNullOrEmpty()]
    [string]$ClientId,

    [ValidateNotNullOrEmpty()]
    [string]$AppName = $env:APP_NAME, 

    [ValidateNotNullOrEmpty()]
    [string]$IntuneAppID = $env:APP_ID, 

    [parameter(Mandatory = $true)]
    [ValidateNotNullOrEmpty()]
    [string]$UserId,

    [parameter(Mandatory = $true)]
    [ValidateNotNullOrEmpty()]
    [string]$HCL_TEST_GROUPNAME_INTERNAL, 

    [parameter(Mandatory = $true)]
    [ValidateNotNullOrEmpty()]
    [string]$HCL_TEST_GROUPID_INTERNAL,

    [parameter(Mandatory = $true)]
    [ValidateNotNullOrEmpty()]
    [string]$StorageAccountName,

    [parameter(Mandatory = $true)]
    [ValidateNotNullOrEmpty()]
    [string]$ContainerName,

    [parameter(Mandatory = $true)]
    [ValidateNotNullOrEmpty()]
    [string]$BLOBFOLDERNAME
)

# Returns Family ID 
function Get-TestCheckFlag {
    param (
        [string]$Notes = $app.notes
    )

    if ($Notes -match 'TestApp:\s*Yes') {
        return $true
    }
    
    return $false
    
}

function Fetch-GroupName {
    param (
        [parameter(Mandatory = $true)]
        [string]$appid
    )
    $assignments = Invoke-MSGraphOperation -Get -APIVersion "Beta" -Resource "deviceAppManagement/mobileApps/$($appid)/assignments"
    $assignedGroups = foreach ($assignment in $assignments) {

        # Skip assignments like All Devices / All Users
        if ($assignment.target.groupId) {

            $group = Invoke-MSGraphOperation `
                -Get `
                -APIVersion "v1.0" `
                -Resource "groups/$($assignment.target.groupId)"

            [PSCustomObject]@{
                AppName   = $app.displayName
                Intent    = $assignment.intent
                GroupName = $group.displayName
                GroupId   = $group.id
            }
        }
    }

    return $assignedGroups
}

function Send-ScriptNotificationEmail {
    param(
        [Parameter(Mandatory = $true)]$Subject,
        [Parameter(Mandatory = $true)]$Recipient,
        [Parameter(Mandatory = $true)]$CC,
        [Parameter(Mandatory = $true)]$Body,
        [Parameter(Mandatory = $true)]$TMUusername,
        [Parameter(Mandatory = $true)]$TMUpassword
    )
    #Set Variables
    $smtpServer = "tmu-cs.mail.allianz"
    $smtpFrom = "APP-CONVERSION@allianz.com"
    $messageSubject = $Subject
 
    $UserName = $TMUusername
    $Password = ConvertTo-SecureString $TMUpassword -AsPlainText -Force
 
    $credentials = New-Object System.Management.Automation.PSCredential($UserName, $Password)
 
    Send-MailMessage -SmtpServer $smtpServer -Credential $credentials -Port "587" -From $smtpFrom -To $Recipient -Cc $CC -Subject $messageSubject -Body $Body -BodyAsHtml -UseSsl -Priority High
}

function Get-BAU_TEAM_ID_JSON_CONTENT{
    param (
        [parameter(Mandatory = $true, HelpMessage = "Specify the storage account name.")]
        [ValidateNotNullOrEmpty()]
        [string]$StorageAccountName,
    
        [parameter(Mandatory = $true, HelpMessage = "Specify the storage account container name.")]
        [ValidateNotNullOrEmpty()]
        [string]$ContainerName,

        [parameter(Mandatory = $true, HelpMessage = "Specify the name of the blob.")]
        [string]$BlobNameFolder,

        [parameter(HelpMessage = "Storage account key")]
        [string]$StorageAccountAccessKey = $env:SA_SECRET
        )

        # Create storage account context using access key
        $StorageAccountContext = New-AzStorageContext -StorageAccountName $StorageAccountName -StorageAccountKey $StorageAccountAccessKey

        #fetch the latest baseline scan file in blob
        $baselineblobs = Get-AzStorageBlob -Context $StorageAccountContext -Container $ContainerName | Where-Object { $_.Name -like "$($BlobNameFolder)/*" }
        $BlobName = $baselineblobs.Name
        
        #Temp Folder Path
        $Path = "C:\Temp"
        
        if (-not(Test-Path -Path $Path -PathType "Container")) {
            Write-Host -InputObject "Attempting to create provided path: $($Path)"

            try {
                $NewPath = New-Item -Path $Path -ItemType "Container" -ErrorAction "Stop"
            }
            catch [System.Exception] {
                throw "$($MyInvocation.MyCommand): Failed to create '$($Path)' with error message: $($_.Exception.Message)"
            }
        }
    
        try {
            # Retrieve the setup installer file from storage account
            Write-Host "Downloading '$($BlobName)' in container '$($ContainerName)' from storage account: $($StorageAccountName)"
            $SetupFile = Get-AzStorageBlobContent -Context $StorageAccountContext -Container $ContainerName -Blob $BlobName -Destination $Path -Force -ErrorAction "Stop"

            $DownloadedFilePath = Join-Path -Path $BasePath -ChildPath $SetupFile.Name
            $BAU_TEAM_ID_CONTENT = Get-Content -Path $DownloadedFilePath | ConvertFrom-Json

            return $BAU_TEAM_ID_CONTENT
        }
        catch [System.Exception] {
            throw "$($MyInvocation.MyCommand): Failed to download file from '$($SetupFile.Name)' with error message: $($_.Exception.Message)"
        }
}


# Define Microsoft Graph API URLs
$tokenUrl = "https://login.microsoftonline.com/$TenantId/oauth2/v2.0/token"
$graphApiUrl = "https://graph.microsoft.com/v1.0/deviceAppManagement/mobileApps"

# Get Authentication Token
$ClientSecret = $env:CLIENT_SECRET
$body = @{
    client_id     = $ClientId
    client_secret = $ClientSecret
    scope         = "https://graph.microsoft.com/.default"
    grant_type    = "client_credentials"
}

Write-Host "Generating Authentication Token..."

# Retrieve authentication token using client secret from key vault
$AuthToken = Get-AccessToken -TenantID $TenantId -ClientID $ClientId -ClientSecret $ClientSecret -ErrorAction "Stop"

#Connect to intune
$connectMSIntune = Connect-MSIntuneGraph -TenantID $TenantID -ClientID $ClientID -ClientSecret $ClientSecret -ErrorAction "Stop"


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
        Write-Output -InputObject "Failed to fetch to inutne apps on attempt $Attempt/$MaxRetries for '$($App.IntuneAppName)': ErrMsg. Retrying in $RetryDelay seconds..."
        Start-Sleep -Seconds $RetryDelay
    }
}

if (-not $Win32AppResources) {
    throw "Failed to extract app details from Intune after $MaxRetries attempts."
}

#####################################################
# Delete App from Intune
#####################################################

try{
    $response  = Invoke-RestMethod -Method Post -Uri $tokenUrl -ContentType "application/x-www-form-urlencoded" -Body $body

    $accessToken = $response.access_token
    $headers = @{Authorization = "Bearer $accessToken"}
    Write-Host "Token Generated Successfully"

    Write-Host "============================================"

    #Check based on app name and IntuneAppID
    $app = $Win32AppResources | Where-Object { $_.displayName -eq $AppName }
    $IntuneAppIDcheck = $Win32AppResources | Where-Object { $_.id -eq $IntuneAppID }

    $result = $null

    # Validate application existence first
    if (-not $app) {
        Write-Host "Application '$AppName' was not found in Intune."
        $result = "<strong>Error:</strong> Intune App Name '$AppName' does not exist in Intune."
    }
    elseif (-not $IntuneAppIDcheck) {
        Write-Output "PS_ERROR_DESC= Error message: Intune App ID '$IntuneAppID' does not exist in Intune."
        $result = "<strong>Error:</strong> Intune App ID '$IntuneAppID' does not exist in Intune."
    }
    elseif ($app.id -ne $IntuneAppIDcheck.id) {
        Write-Output "PS_ERROR_DESC= Error message: Intune App ID is incorrect for the given Application Name. Please validate the parameters and retry."
        $result = "<strong>Error:</strong> Intune App ID is incorrect for the given Application Name. Please validate the parameters and retry."
    }
    else {
        Write-Host "Found application: $($app.displayName) (ID: $($app.id))" 
        $TestApp = Get-TestCheckFlag -Notes $app.notes

        if($TestApp){
            $GroupsAssigned = Fetch-GroupName -appid $app.id
            if(@($GroupsAssigned).Count -eq 1){
                if($GroupsAssigned.GroupName -eq $HCL_TEST_GROUPNAME_INTERNAL -and $GroupsAssigned.GroupId -eq $HCL_TEST_GROUPID_INTERNAL){

                    #Remove App From Intune
                    try{
                        #Remove the Supersedence if any
                        if($app.supersededAppCount -gt 0){
                            Remove-IntuneWin32AppSupersedence -ID $app.id -WhatIf
                        }

                        #Remove Dependencies
                        if($app.dependentAppCount -gt 0){
                            Remove-IntuneWin32AppDependency -ID $app.id -WhatIf
                        }

                        # Remove the App
                        Write-Host "Deleting Application:$AppName from Intune."
                        $deleteUrl = "$graphApiUrl/$($app.id)"
                        Invoke-RestMethod -Uri $deleteUrl -Headers $headers -Method Delete
                        Write-Host "Application '$AppName' has been removed successfully!"      
                        $result = "Success"
                    }
                    catch{
                        $result =  "<strong>Error:</strong> Application $($AppName) is not deleted. $_"
                        Write-Output "PS_ERROR_DESC= Application $($AppName) is not deleted. $_"
                    }
                }
                else{
                    $result =  "<strong>Error:</strong> Application $($AppName) is not assigned to HCL Internal Test Group. Skipping deletion!"
                    Write-Output "PS_ERROR_DESC= Application $($AppName) is not assigned to HCL Internal Test Group. Skipping deletion!"
                }
            }
            else{
                $result =  "<strong>Error:</strong> Application $($AppName) is assigned to more than one assignment groups. Skipping deletion!" 
                Write-Output "PS_ERROR_DESC= Application $($AppName) is assigned to more than one assignment groups. Skipping deletion!"
            }
        }
        else{
            $result =  "<strong>Error:</strong> Application $($AppName) is not a Test Application. Skipping deletion!" 
            Write-Output "PS_ERROR_DESC= Error message: Application $($AppName) is not a Test Application. Skipping deletion!" 
        }
        
    }

    Write-Host "============================================"

}
catch {
    Write-Output "PS_ERROR_DESC= Error message: $_ "
    $result = "<strong>Error:</strong> $_ "
}

#####################################################
# Send deletion email
#####################################################

# $BAU_TEAM_MEMBERS = Get-BAU_TEAM_ID_JSON_CONTENT -StorageAccountName $StorageAccountName -ContainerName $ContainerName -BlobNameFolder $BLOBFOLDERNAME
# $UserName = ($BAU_TEAM_MEMBERS | Where-Object { $_.'ADM ID' -eq $UserId }).Name

# #If the userid is there in the list, replace the userid with the name of the user
# if($UserName){
#     $UserId = $UserName
# }

# Load Email Template
$DeletionHtmlReportPath = Join-Path -Path $env:WORKSPACE -ChildPath "configs\EmailTemplates\DeletionEmail_Template.html"
$template = Get-Content -Path $DeletionHtmlReportPath -Raw

if ($result -eq "Success") {
    $Subject = "IAF-Application Deletion Completed for $AppName"
    $STATUS = "SUCCESS"
    $STATUS_MESSAGE = "Application deleted successfully."
    $STATUS_COLOR = "#107c10"
    $STATUS_BG = "#f3f9f1"
    $STATUS_BORDER = "#c8e6c9"
    $RESULT_DESCRIPTION = "The application has been successfully removed from Microsoft Intune and is no longer available for assignment or deployment."
}
else {
    $Subject = "IAF-Application Deletion Failed for $AppName"
    $STATUS = "FAILED"
    $STATUS_MESSAGE = "Application deletion failed."
    $STATUS_COLOR = "#d13438"
    $STATUS_BG = "#fdf3f4"
    $STATUS_BORDER = "#f3c7c9"
    $RESULT_DESCRIPTION = $result
}

# Status Banner
$status_banner = @"
<div style="background-color:$STATUS_BG;border:1px solid $STATUS_BORDER;border-radius:6px;padding:12px 16px;margin-bottom:24px;">
    <span style="color:$STATUS_COLOR;font-weight:600;">
        $STATUS_MESSAGE
    </span>
</div>
"@

# Replace placeholders in HTML template
$template = $template.Replace('{{StatusBanner}}', $status_banner)
$template = $template.Replace('{{AppName}}', $AppName)
$template = $template.Replace('{{IntuneAppId}}', $IntuneAppID)
$template = $template.Replace('{{STATUS}}', $STATUS)
$template = $template.Replace('{{UserId}}', $UserId)
$template = $template.Replace('{{DATE}}', (Get-Date).ToString('dd-MMM-yyyy HH:mm:ss'))
$template = $template.Replace('{{RESULT_DESCRIPTION}}', $RESULT_DESCRIPTION)

# Load JSON from Recipient file
$EmailjsonPath = Join-Path -Path (Join-Path -Path $env:WORKSPACE -ChildPath "configs") -ChildPath "EmailRecipients.json"

$data = Get-Content -Path $EmailjsonPath | ConvertFrom-Json

$DeletionTo = $data.DeletionEmailStatus.To
$DeletionCC = $data.DeletionEmailStatus.CC

# Send Email
Send-ScriptNotificationEmail -Subject $Subject -Recipient $DeletionTo -CC $DeletionCC -Body $template -TMUusername $env:SMTP_USERNAME -TMUpassword $env:SMTP_PASSWORD