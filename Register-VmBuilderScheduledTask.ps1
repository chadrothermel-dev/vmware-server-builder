<#
.SYNOPSIS
    Registers a Windows Scheduled Task to run Invoke-VmServerBuilder.ps1 on a schedule.

.DESCRIPTION
    Creates (or updates) a Windows Scheduled Task that polls the queue directory
    for VMware build CSV files and executes Invoke-VmServerBuilder.ps1 unattended.

.PARAMETER TaskName
    Name of the Windows Scheduled Task. Defaults to 'VMware-Server-Builder-Queue'.

.PARAMETER ScriptPath
    Full path to Invoke-VmServerBuilder.ps1. Defaults to the script in this folder.

.PARAMETER SecretName
    SecretManagement secret name containing the vCenter PSCredential.

.PARAMETER IntervalMinutes
    How often (in minutes) the task checks the queue directory. Defaults to 15.

.PARAMETER RunAsUser
    Windows account to run the task under (e.g., 'DOMAIN\svc-vmbuilder' or 'SYSTEM').
    Note: If using SecretManagement, run as the same user account that owns the SecretStore vault.

.EXAMPLE
    PS C:\> .\Register-VmBuilderScheduledTask.ps1 -SecretName 'vCenter-Automation' -IntervalMinutes 15 -WhatIf
    Previews the scheduled task registration without creating it.
#>
[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'Medium')]
param(
    [Parameter(Mandatory = $false)]
    [ValidateNotNullOrEmpty()]
    [string]$TaskName = 'VMware-Server-Builder-Queue',

    [Parameter(Mandatory = $false)]
    [ValidateNotNullOrEmpty()]
    [string]$ScriptPath = (Join-Path $PSScriptRoot 'Invoke-VmServerBuilder.ps1'),

    [Parameter(Mandatory = $false)]
    [ValidateNotNullOrEmpty()]
    [string]$SecretName = 'vCenter-Automation',

    [Parameter(Mandatory = $false)]
    [ValidateRange(1, 1440)]
    [int]$IntervalMinutes = 15,

    [Parameter(Mandatory = $false)]
    [string]$RunAsUser = "$env:USERDOMAIN\$env:USERNAME"
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if (-not (Test-Path -Path $ScriptPath)) {
    throw "Builder script not found at '$ScriptPath'."
}

$pwshExe = if (Get-Command -Name 'pwsh.exe' -ErrorAction SilentlyContinue) {
    (Get-Command -Name 'pwsh.exe').Source
} else {
    (Get-Command -Name 'powershell.exe').Source
}

$workingDir = Split-Path -Path $ScriptPath -Parent
$arguments = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$ScriptPath`" -SecretName `"$SecretName`" -Unattended"

$action = New-ScheduledTaskAction -Execute $pwshExe -Argument $arguments -WorkingDirectory $workingDir
$trigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes $IntervalMinutes)
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -MultipleInstances IgnoreNew
$principal = New-ScheduledTaskPrincipal -UserId $RunAsUser -LogonType S4U -RunLevel Highest

if ($PSCmdlet.ShouldProcess($TaskName, "Register Scheduled Task running '$ScriptPath' every $IntervalMinutes minute(s) as '$RunAsUser'")) {
    Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Settings $settings -Principal $principal -Force | Out-Null
    Write-Output "Scheduled task '$TaskName' registered successfully."
}
