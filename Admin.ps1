# Define the username and the group
$User = "PA"
$Group = "Administrators"

try {
    # Check if the user exists on the local machine
    if (Get-LocalUser -Name $User -ErrorAction SilentlyContinue) {
        
        # Add the user to the local Administrators group
        Add-LocalGroupMember -Group $Group -Member $User -ErrorAction Stop
        Write-Host "Success: User '$User' has been added to the '$Group' group." -ForegroundColor Green
    } 
    else {
        Write-Warning "User '$User' does not exist on this machine."
    }
} 
catch {
    # Check if the error is because the user is already a member
    if ($_.Exception.Message -match "is already a member") {
        Write-Host "Note: User '$User' is already a member of '$Group'." -ForegroundColor Cyan
    } 
    else {
        Write-Error "An unexpected error occurred: $($_.Exception.Message)"
    }
}