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

# Read the template's headers, including quoted CSV column names.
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

# Load a single JSON object or an array of objects.
try {
    $json = Get-Content -LiteralPath $InputJsonPath -Raw -Encoding UTF8 |
        ConvertFrom-Json
}
catch {
    throw "Unable to read or parse JSON '$InputJsonPath': $($_.Exception.Message)"
}

$entries = @($json)

if ($entries.Count -eq 0) {
    throw 'The input JSON contains no entries.'
}

# Validate all entries before writing any output.
$rows = @(
    for ($index = 0; $index -lt $entries.Count; $index++) {
        $entry = $entries[$index]

        if ($entry -isnot [System.Management.Automation.PSCustomObject]) {
            throw "JSON entry $($index + 1) must be an object."
        }

        $propertyNames = @($entry.PSObject.Properties.Name)
        $missingHeaders = @(
            $headers | Where-Object { $propertyNames -notcontains $_ }
        )

        if ($missingHeaders.Count -gt 0) {
            throw (
                "JSON entry {0} is missing required properties: {1}" -f
                ($index + 1), ($missingHeaders -join ', ')
            )
        }

        $row = [ordered]@{}

        foreach ($header in $headers) {
            $value = $entry.PSObject.Properties[$header].Value

            # Preserve nested objects/arrays as compact JSON in a CSV cell.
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

$rows | Export-Csv `
    -LiteralPath $OutputCsvPath `
    -Delimiter $Delimiter `
    -NoTypeInformation `
    -Encoding UTF8

Write-Verbose "Exported $($rows.Count) row(s) to '$OutputCsvPath'."