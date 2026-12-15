@{
    ModuleVersion      = '1.0.0'
    GUID               = 'ef1cfbb2-c75e-4a6f-b818-58d2da4af31c'
    Author             = 'xce35b4'
    CompanyName        = 'Atruvia AG'
    Copyright          = '(c) Atruvia AG 2026. All rights reserved.'
    Description        = 'Engine for multi-tenant Azure APIs (Graph/ARM) with batching, retries, paging, circuit breaking and Storage-Table-based service principal selection.'

    PowerShellVersion  = '7.2'

    RootModule         = 'AzureApiEngine.dll'

    CmdletsToExport = @(
        'New-AzureApiEngine',
        'Register-AzureApiTenant',
        'Start-AzureApiEngine',
        'Stop-AzureApiEngine',
        'Remove-AzureApiEngine',
        'Add-AzureApiRequest',
        'Wait-AzureApiResult',
        'Invoke-AzureApiRequest',
        'Get-AzureApiEngineStatus',
        'Get-AzureApiResult',
        'Resolve-AzureTenantId',
        'Set-AzureApiLogging',
        'Connect-AzureApiEngine',
        'Get-AzureApiServicePrincipal'
    )

    FunctionsToExport  = @()
    
    AliasesToExport    = @()
    VariablesToExport  = @()

    RequiredAssemblies = @(
        'Microsoft.Identity.Client.dll'
    )

    TypesToProcess   = @(
        'AzureApiEngine.Types.ps1xml'
    )

    FormatsToProcess = @(
        'AzureApiEngine.format.ps1xml'
    )

    PrivateData = @{
        PSData = @{
            Tags       = @('Azure', 'PowerShell', 'Graph', 'ARM', 'PS7', 'Rest', 'API')
        }
    }
}