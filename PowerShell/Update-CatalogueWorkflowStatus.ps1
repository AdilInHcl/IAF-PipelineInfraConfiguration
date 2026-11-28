[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [string]$username = $env:APP_CATALOGUE_USERNAME,
    [string]$password = $env:APP_CATALOGUE_SECRET,
    
    [ValidateNotNullOrEmpty()]
    [string]$TMUusername = $env:SMTP_USERNAME,

    [ValidateNotNullOrEmpty()]
    [string]$TMUpassword = $env:SMTP_PASSWORD
)
Import-Module "$($env:WORKSPACE)/Scripts/UpdateCatalogue.psm1"

#Send Emails to catalogue entry
function Send-ScriptNotificationEmail {
    param(
        [Parameter(Mandatory = $true)]$Subject,
        [Parameter(Mandatory = $true)]$Recipient,
        [Parameter(Mandatory = $true)]$CC,
        [Parameter(Mandatory = $true)]$TMUusername,
        [Parameter(Mandatory = $true)]$TMUpassword
    )
    #Set Variables
    $smtpServer = "tmu-cs.mail.allianz"
    $smtpFrom = "extern.iaftu01_non-personal-identity@allianz.com"
    $timestamp = (Get-Date).ToString("yyyy-MM-dd")  # Add timestamp to subject
    $messageSubject = $Subject
    $Body = " "

    $UserName = $TMUusername
    $Password = ConvertTo-SecureString $TMUpassword -AsPlainText -Force
 
    $credentials = New-Object System.Management.Automation.PSCredential($UserName, $Password)
 
    Send-MailMessage -SmtpServer $smtpServer -Credential $credentials -Port "587" -From $smtpFrom -To $Recipient -Cc $CC -Subject $messageSubject -Body $Body -BodyAsHtml -UseSsl -Priority High
}

###################################################
#Update Ctalogue using API
###################################################
try{
    #Fetch the json file where all the information regarding IAT VM is present
    $Email = $false
    
    #Fetch the json file where all the information regarding VM is present
    $LEVMCreationFileName = $env:Input_File_name
    $LEVMCreationDataFilePath = Join-Path -Path $env:BUILD_BINARIESDIRECTORY -ChildPath $LEVMCreationFileName
    $LEVMCreationData = Get-Content -Path $LEVMCreationDataFilePath| ConvertFrom-Json

    # Apps that need AO testing
    $PassedApps = $LEVMCreationData.Apps | Where-Object {$_.CrowdstrikeScan -eq "Pass" -and $_.QualysScan -in @("Pass", "Running") -and $_.WDACScan -eq "Pass" -and $_.SmokeTest -eq "Pass"}
    $AOApps = $PassedApps | Where-Object {$_.Testing_Required -eq "AOT"}
    $IATApps = $PassedApps | Where-Object {$_.Testing_Required -eq "IAT"}

    #Fetch access token from catalogue status
    $token = Get-CatalogueAccessToken -clientSecret $env:CLIENT_SECRET

    # Update the ctalogue for the Apps that need AO testing
    if($AOApps){
        foreach ($entry in $AOApps){
            Write-Host "Updating Catalogue for AO Apps."
            Update-CatlogueWorkflowStatus -AccessToken $token -App $entry -ValidatePhase "AO Testing"
            $Email = $true
        }
    }else{
        Write-Host "No Apps marked for AO Testing."
    }

    # Update the ctalogue for the Apps that need AO testing
    if($IATApps){
        foreach ($entry in $IATApps){
            Write-Host "Updating Catalogue for IAT Apps."
            Update-CatlogueWorkflowStatus -AccessToken $token -App $entry -ValidatePhase "IAT Testing"
            $Email = $true
        }
    }else{
        Write-Host "No Apps marked for IAT Testing."
    }

}
catch{
    Write-Output "PS_ERROR_DESC= Catalogue update failed."
    exit 1
}