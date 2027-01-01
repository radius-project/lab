#Requires -Modules Az.Accounts, Az.Resources, Az.Aks

<#
.SYNOPSIS
    Setup Azure prerequisites for the Customer Support Agent.

.DESCRIPTION
    Creates: resource group, AKS cluster (if it doesn't exist),
    service principal, and registers required resource providers.
    Saves service principal credentials to .azure-sp.env for use by Radius.

.PARAMETER Location
    Azure region for resources. Default: westus3

.PARAMETER ResourceGroupName
    Name of the resource group. Default: customer-support-agent

.PARAMETER ClusterName
    Name of the AKS cluster. Default: customer-support-agent-aks

.PARAMETER ServicePrincipalName
    Name for a new application and service principal. Default: radius-sp

.EXAMPLE
    ./scripts/setup-azure.ps1
    ./scripts/setup-azure.ps1 -Location eastus2
    ./scripts/setup-azure.ps1 -ResourceGroupName my-rg -ClusterName my-aks
#>

[CmdletBinding()]
param(
    [string]$ResourceGroupName = 'customer-support-agent',
    [string]$Location = 'westus3',
    [string]$ClusterName = 'customer-support-agent-aks',
    [ValidateNotNullOrEmpty()]
    [string]$ServicePrincipalName = 'radius-sp'
)

$ErrorActionPreference = 'Stop'

Write-Host '==> Checking Azure PowerShell login...'
$context = Get-AzContext
if (-not $context) {
    Write-Host '    Not logged in. Opening browser for login...'
    Connect-AzAccount
    $context = Get-AzContext
}

$SubscriptionId = $context.Subscription.Id
Write-Host "Subscription: $SubscriptionId"
Write-Host "Resource Group: $ResourceGroupName"
Write-Host "Location: $Location"
Write-Host "AKS Cluster: $ClusterName"
Write-Host ''

if ((Get-AzADServicePrincipal -DisplayName $ServicePrincipalName) -or
    (Get-AzADApplication -DisplayName $ServicePrincipalName)) {
    throw "An application or service principal named '$ServicePrincipalName' already exists in this tenant. For a completed setup, continue with the existing .azure-sp.env. For a separate lab, choose a unique -ServicePrincipalName."
}

Write-Host '==> Registering resource providers...'
$providers = @(
    'Microsoft.Storage'
    'Microsoft.DBforPostgreSQL'
    'Microsoft.ContainerInstance'
    'Microsoft.OperationalInsights'
    'Microsoft.Search'
    'Microsoft.CognitiveServices'
    'Microsoft.ContainerService'
)
foreach ($provider in $providers) {
    try {
        $registration = Register-AzResourceProvider -ProviderNamespace $provider
    }
    catch {
        if ($_.Exception.HttpStatus -ne 403 -and $_.Exception.Response.StatusCode -ne 403 -and
            $_.CategoryInfo.Category -ne 'PermissionDenied' -and $_.Exception -isnot [UnauthorizedAccessException]) {
            throw
        }
        Write-Warning "Could not register ${provider}: $($_.Exception.Message) Ask a subscription administrator to verify registration."
        continue
    }

    $deadline = (Get-Date).AddMinutes(10)
    while ($registration.RegistrationState -ne 'Registered') {
        if ((Get-Date) -ge $deadline) {
            throw "Timed out waiting for $provider to register. Last state: $($registration.RegistrationState)."
        }
        Start-Sleep -Seconds 10
        $registration = Get-AzResourceProvider -ProviderNamespace $provider
    }
    Write-Host "    [OK] $provider"
}

Write-Host ''
Write-Host "==> Creating resource group '$ResourceGroupName' in '$Location'..."
New-AzResourceGroup -Name $ResourceGroupName -Location $Location -Force | Out-Null

Write-Host ''
$existingCluster = Get-AzAksCluster -ResourceGroupName $ResourceGroupName -Name $ClusterName -ErrorAction SilentlyContinue
if ($existingCluster) {
    Write-Host "==> AKS cluster '$ClusterName' already exists, getting credentials..."
    Import-AzAksCredential `
        -ResourceGroupName $ResourceGroupName `
        -Name $ClusterName `
        -Force
}
else {
    Write-Host "==> Creating AKS cluster '$ClusterName' (this takes a few minutes)..."
    $sshKey = Join-Path -Path $HOME -ChildPath '.ssh/id_rsa.pub'
    $aksParams = @{
        ResourceGroupName     = $ResourceGroupName
        Name                  = $ClusterName
        Location              = $Location
        NodeCount             = 1
        NodeVmSize            = 'Standard_D2s_v3'
        EnableManagedIdentity = $true
    }
    if (Test-Path $sshKey) {
        $aksParams['SshKeyValue'] = $sshKey
    }
    else {
        $aksParams['GenerateSshKey'] = $true
    }
    New-AzAksCluster @aksParams

    Write-Host '==> Getting AKS credentials...'
    Import-AzAksCredential `
        -ResourceGroupName $ResourceGroupName `
        -Name $ClusterName `
        -Force
}

Write-Host ''
Write-Host "==> Creating service principal '$ServicePrincipalName' with Owner role..."
$scope = "/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroupName"

$sp = New-AzADServicePrincipal `
    -DisplayName $ServicePrincipalName `
    -Role 'Owner' `
    -Scope $scope

$ClientId = $sp.AppId
$ClientSecret = $sp.PasswordCredentials.SecretText
$TenantId = $context.Tenant.Id

$envFile = '.azure-sp.env'
@"
AZURE_CLIENT_ID=$ClientId
AZURE_CLIENT_SECRET=$ClientSecret
AZURE_TENANT_ID=$TenantId
AZURE_SUBSCRIPTION_ID=$SubscriptionId
AZURE_RESOURCE_GROUP=$ResourceGroupName
"@ | Set-Content -Path $envFile -NoNewline

Write-Host ''
Write-Host "==> Service principal credentials saved to $envFile"

Write-Host ''
Write-Host '================================================'
Write-Host '  Azure setup complete!'
Write-Host '================================================'
Write-Host ''
