# Product-profile and seed-only config helpers, split out of json-merge.ps1 (which dot-sources this file).
# Dot-sourced module; not an entry point.

# ConvertFrom-Json silently keeps the last duplicate; never normalize ambiguous
# profile data into an apparently valid config while merging unrelated settings.
function Assert-UniqueConfigKeys {
    param([System.Text.Json.JsonElement]$Element)
    if ($Element.ValueKind -ne [System.Text.Json.JsonValueKind]::Object) {
        throw 'product_profile: expected a JSON object.'
    }
    $keys = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($entry in $Element.EnumerateObject()) {
        if (-not $keys.Add($entry.Name)) { throw 'product_profile: duplicate key.' }
    }
}

function ConvertTo-CleanProfileJson {
    <# Comment-free, trailing-comma-free compact text of one parsed element: the schema check refuses anything else. #>
    param([System.Text.Json.JsonElement]$Element)
    $stream = [System.IO.MemoryStream]::new()
    try {
        $writer = [System.Text.Json.Utf8JsonWriter]::new($stream)
        try { $Element.WriteTo($writer); $writer.Flush() } finally { $writer.Dispose() }
        return [System.Text.Encoding]::UTF8.GetString($stream.ToArray())
    }
    finally { $stream.Dispose() }
}

function New-LenientJsonOptions {
    <# The one lenient reading of client JSON: comments and trailing commas are accepted. #>
    $lenient = [System.Text.Json.JsonDocumentOptions]::new()
    $lenient.CommentHandling = [System.Text.Json.JsonCommentHandling]::Skip
    $lenient.AllowTrailingCommas = $true
    return $lenient
}

function Get-JsonFailureLocation {
    <# ', line N, position M' of a parse failure, or '' when the exception carries none. Never any text of the file. #>
    param([System.Exception]$Exception)
    $failure = $Exception
    while ($failure.InnerException -and $failure -isnot [System.Text.Json.JsonException]) { $failure = $failure.InnerException }
    if ($failure -is [System.Text.Json.JsonException] -and $null -ne $failure.LineNumber) {
        return ", line $([long]$failure.LineNumber + 1), position $([long]$failure.BytePositionInLine + 1)"
    }
    return ''
}

function Get-ProductProfileJson {
    <# Comments and trailing commas in the client config are accepted. A config that cannot be read is refused with its
       display name and the line and position only, never a value of the file. #>
    param([string]$ConfigJson, [string]$DisplayName = 'client config')
    $normalize = $false
    try { $document = [System.Text.Json.JsonDocument]::Parse($ConfigJson) }
    catch {
        $normalize = $true
        try { $document = [System.Text.Json.JsonDocument]::Parse($ConfigJson, (New-LenientJsonOptions)) }
        catch { throw "product_profile: invalid repository configuration. ($DisplayName$(Get-JsonFailureLocation $_.Exception))" }
    }
    try {
        if ($document.RootElement.ValueKind -ne [System.Text.Json.JsonValueKind]::Object) {
            throw "product_profile: invalid repository configuration. ($DisplayName`: not a JSON object)"
        }
        Assert-UniqueConfigKeys $document.RootElement
        foreach ($entry in $document.RootElement.EnumerateObject()) {
            if ($entry.Name -ine 'product_profile') { continue }
            if ($entry.Name -cne 'product_profile') { throw 'product_profile: invalid key casing.' }
            Assert-UniqueConfigKeys $entry.Value
            if ($normalize) { return ConvertTo-CleanProfileJson $entry.Value }
            return $entry.Value.GetRawText()
        }
    }
    finally { $document.Dispose() }
}

function Resolve-BoundProductProfile {
    param([string]$ProfileJson, [string]$ExpectedRepository, [string]$SchemaPath)

    if ([string]::IsNullOrWhiteSpace($ExpectedRepository)) {
        throw 'product_profile: expected repository is required.'
    }
    try {
        # The schema text parameter is supported across PowerShell 7.x.
        $schema = Get-Content -LiteralPath $SchemaPath -Raw -Encoding UTF8
        $valid = Test-Json -Json $ProfileJson -Schema $schema -ErrorAction Stop
    }
    catch { throw 'product_profile: schema validation failed.' }
    if (-not $valid) { throw 'product_profile: schema validation failed.' }
    $profile = ConvertFrom-Json -InputObject $ProfileJson
    if (-not [string]::Equals($profile.repository, $ExpectedRepository, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'product_profile: repository mismatch.'
    }
    return $profile
}

function ConvertTo-JsonWithOwnedProductProfile {
    param([pscustomobject]$Config, [string]$OwnedProfileJson)

    # Keep the older PowerShell 7 runtime contract; WriteRawValue is not
    # available on every supported .NET runtime. Encode keys and other values
    # normally and retain only the already parsed, validated JSON fragment.
    $entries = foreach ($prop in $Config.PSObject.Properties) {
        $jsonKey = ConvertTo-Json -InputObject ([string]$prop.Name) -Compress
        $jsonValue = if ($prop.Name -ceq 'product_profile') {
            $OwnedProfileJson
        } else {
            ConvertTo-Json -InputObject $prop.Value -Depth 100 -Compress
        }
        "  ${jsonKey}: $jsonValue"
    }
    return "{`n$($entries -join ",`n")`n}"
}

function Get-SeedOnlyConfigKeys {
    param([object]$Distribution, [string]$RelativePath)
    $keys = @()
    foreach ($entry in @($Distribution.seedOnlyConfigKeys)) {
        if ($entry -and [string]$entry.path -ieq $RelativePath) { $keys += @($entry.keys) }
    }
    return ,@($keys)
}
