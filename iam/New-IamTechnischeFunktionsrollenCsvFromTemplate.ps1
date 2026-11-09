[CmdletBinding()]
param (
    [Parameter(Mandatory = $true)]
    [ValidateScript({ Test-Path -LiteralPath $_ -PathType Leaf })]
    [string]$TemplateCsvPath,

    [Parameter(Mandatory = $true)]
    [ValidateScript({ Test-Path -LiteralPath $_ -PathType Leaf })]
    [string]$InputJsonPath,

    [Parameter(Mandatory = $true)]
    [string]$OutputCsvPath,

    [char]$Delimiter = ';'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Read the template header, supporting quoted CSV column names.
Add-Type -AssemblyName Microsoft.VisualBasic

$templatePath = (Resolve-Path -LiteralPath $TemplateCsvPath).ProviderPath
$parser = [Microsoft.VisualBasic.FileIO.TextFieldParser]::new(
    $templatePath,
    [System.Text.Encoding]::UTF8,
    $true
)

try {
    $parser.TextFieldType =
        [Microsoft.VisualBasic.FileIO.FieldType]::Delimited
    $parser.SetDelimiters([string]$Delimiter)
    $parser.HasFieldsEnclosedInQuotes = $true
    $parser.TrimWhiteSpace = $false

    if ($parser.EndOfData) {
        throw 'The template CSV is empty.'
    }

    $headers = @($parser.ReadFields())
}
finally {
    $parser.Dispose()
}

# Validate template headers.
$seenHeaders = @{}

foreach ($header in $headers) {
    if ([string]::IsNullOrWhiteSpace($header)) {
        throw 'The template CSV contains an empty header.'
    }

    if ($seenHeaders.ContainsKey($header)) {
        throw "The template CSV contains a duplicate header: '$header'."
    }

    $seenHeaders[$header] = $true
}

# Load and parse the JSON.
try {
    $json = Get-Content -LiteralPath $InputJsonPath -Raw -Encoding UTF8 |
        ConvertFrom-Json
}
catch {
    throw "Unable to read or parse JSON '$InputJsonPath': $($_.Exception.Message)"
}

# Validate the root structure.
if ($json -isnot [System.Management.Automation.PSCustomObject]) {
    throw 'The input JSON must be an object.'
}

$rootProperties = @($json.PSObject.Properties.Name)

foreach ($requiredProperty in @('DefaultValues', 'TechnischeFunktionsRollen')) {
    if ($rootProperties -notcontains $requiredProperty) {
        throw "The input JSON is missing '$requiredProperty'."
    }
}

if (
    $json.DefaultValues -isnot
    [System.Management.Automation.PSCustomObject]
) {
    throw 'DefaultValues must be a JSON object.'
}

if ($json.TechnischeFunktionsRollen -isnot [System.Array]) {
    throw 'TechnischeFunktionsRollen must be a JSON array.'
}

$roles = @($json.TechnischeFunktionsRollen)

if ($roles.Count -eq 0) {
    throw 'TechnischeFunktionsRollen contains no entries.'
}

# Build and validate all rows before writing the output.
$rows = @(
    for ($index = 0; $index -lt $roles.Count; $index++) {
        $role = $roles[$index]

        if ($role -isnot [System.Management.Automation.PSCustomObject]) {
            throw "TechnischeFunktionsRollen entry $($index + 1) must be an object."
        }

        # Copy defaults first, then override with role-specific properties.
        # Explicit empty strings, 0, false, and null override defaults.
        $merged = [ordered]@{}

        foreach ($property in $json.DefaultValues.PSObject.Properties) {
            $merged[$property.Name] = $property.Value
        }

        foreach ($property in $role.PSObject.Properties) {
            $merged[$property.Name] = $property.Value
        }

        $missingHeaders = @(
            foreach ($header in $headers) {
                if (-not $merged.Contains($header)) {
                    $header
                }
            }
        )

        if ($missingHeaders.Count -gt 0) {
            throw (
                "TechnischeFunktionsRollen entry {0}: required properties " +
                "are missing from both the entry and DefaultValues: {1}" -f
                ($index + 1), ($missingHeaders -join ', ')
            )
        }

        # Keep only template columns, in template order.
        $row = [ordered]@{}

        foreach ($header in $headers) {
            $value = $merged[$header]

            # Store nested objects and arrays as compact JSON in one CSV cell.
            if (
                $null -ne $value -and
                (
                    $value -is [System.Management.Automation.PSCustomObject] -or
                    $value -is [System.Collections.IDictionary] -or
                    $value -is [System.Array]
                )
            ) {
                $value = ConvertTo-Json -InputObject $value -Compress -Depth 100
            }

            $row[$header] = $value
        }

        [pscustomobject]$row
    }
)

$exportParam = @{
    LiteralPath = $OutputCsvPath
    Delimiter = $Delimiter
    NoTypeInformation = $true
    Encoding = "UTF8"
}

$rows | Export-Csv @exportParam

Write-Verbose "Exported $($rows.Count) row(s) to '$OutputCsvPath'."