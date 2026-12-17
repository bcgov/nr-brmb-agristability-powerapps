param(
  [Parameter(Mandatory = $true)]
  [ValidateSet('dev', 'test', 'prod')]
  [string]$Stage,

  [Parameter(Mandatory = $false)]
  [string]$ConfigPath = '.\scripts\powerapps-deploy.config.json',

  [Parameter(Mandatory = $false)]
  [switch]$SkipBuild,

  [Parameter(Mandatory = $false)]
  [switch]$PreserveSchemas
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# PowerShell resolves external commands via PATHEXT. If the launching shell
# dropped it (or left it without .EXE), every pa/node/npm lookup fails with
# confusing errors like "The variable '$LASTEXITCODE' cannot be retrieved".
if ([string]::IsNullOrWhiteSpace($env:PATHEXT) -or $env:PATHEXT -notmatch '(?i)\.EXE') {
  $env:PATHEXT = '.COM;.EXE;.BAT;.CMD;.VBS;.VBE;.JS;.JSE;.WSF;.WSH;.MSC'
  Write-Host "  PATHEXT was missing or broken; restored default for this session." -ForegroundColor Yellow
}

function Invoke-CheckedCommand {
  param(
    [Parameter(Mandatory = $true)]
    [string]$FilePath,

    [Parameter(Mandatory = $false)]
    [string[]]$Arguments = @(),

    [Parameter(Mandatory = $true)]
    [string]$Description
  )

  Write-Host "`n==> $Description" -ForegroundColor Cyan
  Write-Host "    $FilePath $($Arguments -join ' ')" -ForegroundColor DarkGray

  & $FilePath @Arguments
  if ($LASTEXITCODE -ne 0) {
    throw "Command failed with exit code ${LASTEXITCODE}: $FilePath $($Arguments -join ' ')"
  }
}

function Invoke-CapturedCommand {
  param(
    [Parameter(Mandatory = $true)]
    [string]$FilePath,

    [Parameter(Mandatory = $false)]
    [string[]]$Arguments = @(),

    [Parameter(Mandatory = $true)]
    [string]$Description
  )

  Write-Host "`n==> $Description" -ForegroundColor Cyan
  Write-Host "    $FilePath $($Arguments -join ' ')" -ForegroundColor DarkGray

  $output = & $FilePath @Arguments 2>&1
  if ($LASTEXITCODE -ne 0) {
    throw "Command failed with exit code ${LASTEXITCODE}: $FilePath $($Arguments -join ' ')"
  }

  return $output
}

function Assert-PaCliReady {
  $hasPaCommand = $null -ne (Get-Command 'pa' -ErrorAction SilentlyContinue)
  if ($hasPaCommand) {
    return
  }

  throw @"
The deployment script now requires the modern Power Apps CLI only.
Install it and ensure `pa` is on PATH, then rerun deployment.
"@
}

function Resolve-PaAppArguments {
  param(
    [Parameter(Mandatory = $true)]
    [string[]]$AppArguments
  )

  # Some pa app subcommands (for example add data-source and push) do not
  # accept --environment-id. Environment targeting is provided by
  # PA_CLI_ENVIRONMENT_ID, which is set per stage by this script.
  $hasNonInteractive = $false
  foreach ($arg in $AppArguments) {
    if ($arg -eq '--non-interactive') {
      $hasNonInteractive = $true
      break
    }
  }

  if (-not $hasNonInteractive) {
    return $AppArguments + @('--non-interactive')
  }

  return $AppArguments
}

function Invoke-CheckedPowerAppsAppCommand {
  param(
    [Parameter(Mandatory = $true)]
    [string[]]$AppArguments,

    [Parameter(Mandatory = $true)]
    [string[]]$LegacyArguments,

    [Parameter(Mandatory = $true)]
    [string]$Description
  )

  Assert-PaCliReady
  $resolvedArguments = Resolve-PaAppArguments -AppArguments $AppArguments
  Invoke-CheckedCommand -FilePath 'pa' -Arguments (@('app') + $resolvedArguments) -Description $Description
}

function Invoke-CapturedPowerAppsAppCommand {
  param(
    [Parameter(Mandatory = $true)]
    [string[]]$AppArguments,

    [Parameter(Mandatory = $true)]
    [string[]]$LegacyArguments,

    [Parameter(Mandatory = $true)]
    [string]$Description,

    [Parameter(Mandatory = $false)]
    [switch]$FallbackToLegacyOnError
  )

  Assert-PaCliReady
  $resolvedArguments = Resolve-PaAppArguments -AppArguments $AppArguments
  return Invoke-CapturedCommand -FilePath 'pa' -Arguments (@('app') + $resolvedArguments) -Description $Description
}

function Invoke-AppInitSafe {
  param(
    [Parameter(Mandatory = $true)]
    [string]$AppName,

    [Parameter(Mandatory = $true)]
    [string]$EnvironmentId,

    [Parameter(Mandatory = $true)]
    [string]$PowerConfigPath
  )

  Assert-PaCliReady
  $usePa = $true
  $filePath = 'pa'
  $arguments = @('app', 'init', '--display-name', $AppName, '--environment-id', $EnvironmentId)
  $description = 'Initialize app for target environment'

  Write-Host "`n==> $description" -ForegroundColor Cyan
  Write-Host "    $filePath $($arguments -join ' ')" -ForegroundColor DarkGray

  $previousErrorActionPreference = $ErrorActionPreference
  try {
    $ErrorActionPreference = 'Continue'
    $output = & $filePath @arguments 2>&1
    $exitCode = $LASTEXITCODE
  }
  finally {
    $ErrorActionPreference = $previousErrorActionPreference
  }

  if ($output) {
    $output | ForEach-Object { Write-Host $_ }
  }

  if ($exitCode -eq 0) {
    return
  }

  $outputText = if ($output -is [System.Array]) {
    [string]::Join("`n", @($output | ForEach-Object { [string]$_ }))
  }
  else {
    [string]$output
  }

  $initArtifactExists = Test-Path -LiteralPath $PowerConfigPath
  if ($initArtifactExists) {
    try {
      $cfg = Get-Content -LiteralPath $PowerConfigPath -Raw | ConvertFrom-Json
      $envFromConfig = [string]$cfg.environmentId
      if ([string]::IsNullOrWhiteSpace($envFromConfig)) {
        $initArtifactExists = $false
      }
    }
    catch {
      $initArtifactExists = $false
    }
  }

  $looksLikeKnownNodeCrash = $outputText -match 'Assertion failed:.*UV_HANDLE_CLOSING' -or $outputText -match 'Exception Type:\s*System\.InvalidOperationException'
  $showsInitSuccess = $outputText -match 'Created power\.config\.json'

  if (-not $usePa -and $initArtifactExists -and $showsInitSuccess -and $looksLikeKnownNodeCrash) {
    Write-Host "  Warning: legacy init reported a known post-success process crash, but power.config.json was created. Continuing." -ForegroundColor Yellow
    return
  }

  throw "Command failed with exit code ${exitCode}: $filePath $($arguments -join ' ')"
}

function Invoke-PacOrgSelectSafe {
  param(
    [Parameter(Mandatory = $true)]
    [string]$EnvironmentId
  )

  Write-Host "`n==> Select target environment in PAC auth context" -ForegroundColor Cyan
  Write-Host "    pac org select --environment $EnvironmentId" -ForegroundColor DarkGray

  $previousErrorActionPreference = $ErrorActionPreference
  try {
    $ErrorActionPreference = 'Continue'
    $output = & 'pac' @('org', 'select', '--environment', $EnvironmentId) 2>&1
    $exitCode = $LASTEXITCODE
  }
  finally {
    $ErrorActionPreference = $previousErrorActionPreference
  }

  $text = if ($output -is [System.Array]) {
    [string]::Join("`n", @($output | ForEach-Object { [string]$_ }))
  }
  else {
    [string]$output
  }

  $isKnownPacCrashAfterConnect = ($text -match 'Connected to\.\.\.') -and (
    ($text -match 'non-recoverable error') -or
    ($text -match 'Exception Type:\s*System\.InvalidOperationException')
  )

  if ($isKnownPacCrashAfterConnect) {
    Write-Host "  Warning: pac org select reported a known PAC internal error after successful connection. Continuing with current context." -ForegroundColor Yellow
    return
  }

  if ($output) {
    $output | ForEach-Object { Write-Host $_ }
  }

  if ($exitCode -eq 0) {
    return
  }

  throw "Command failed with exit code ${exitCode}: pac org select --environment $EnvironmentId"
}

function Set-PaEnvironmentContext {
  param(
    [Parameter(Mandatory = $true)]
    [string]$EnvironmentId
  )

  $env:PA_CLI_ENVIRONMENT_ID = $EnvironmentId
  Write-Host "  Set PA_CLI_ENVIRONMENT_ID=$EnvironmentId for pa app commands." -ForegroundColor DarkGray
}

function Get-RequiredProperty {
  param(
    [Parameter(Mandatory = $true)]
    [psobject]$Object,

    [Parameter(Mandatory = $true)]
    [string]$Name
  )

  $value = $Object.$Name
  if ([string]::IsNullOrWhiteSpace([string]$value)) {
    throw "Missing required config property '$Name'."
  }

  return [string]$value
}

function Assert-NotPlaceholder {
  param(
    [Parameter(Mandatory = $true)]
    [string]$Value,

    [Parameter(Mandatory = $true)]
    [string]$Name
  )

  if ($Value -match '^replace-with-') {
    throw "Config property '$Name' still has a placeholder value: '$Value'"
  }
}

function Test-HasProperty {
  param(
    [Parameter(Mandatory = $true)]
    [object]$Object,

    [Parameter(Mandatory = $true)]
    [string]$PropertyName
  )

  if ($null -eq $Object) {
    return $false
  }

  return $null -ne ($Object | Get-Member -Name $PropertyName -MemberType NoteProperty, Property, AliasProperty -ErrorAction SilentlyContinue)
}

function Get-ReminderTemplateGuidMap {
  param(
    [Parameter(Mandatory = $true)]
    [psobject]$TargetConfig
  )

  $resolved = [ordered]@{
    nonPenalty = ''
    finalDeadline = ''
    lateFinalDeadline = ''
  }

  if ((Test-HasProperty -Object $TargetConfig -PropertyName 'reminderTemplateGuids') -and $null -ne $TargetConfig.reminderTemplateGuids) {
    foreach ($name in @('nonPenalty', 'finalDeadline', 'lateFinalDeadline')) {
      $value = [string]$TargetConfig.reminderTemplateGuids.$name
      if (-not [string]::IsNullOrWhiteSpace($value)) {
        $resolved[$name] = $value.Trim()
      }
    }
  }

  try {
    $listOutput = Invoke-CapturedPowerAppsAppCommand `
      -AppArguments @('list-environment-variables', '--json') `
      -LegacyArguments @('power-apps', 'list-environment-variables', '--json', '--no-color', '--non-interactive') `
      -Description 'List environment variables for reminder templates' `
      -FallbackToLegacyOnError
    if ($listOutput -is [System.Array]) {
      $raw = [string]::Join("`n", @($listOutput | ForEach-Object { [string]$_ }))
    }
    else {
      $raw = [string]$listOutput
    }
    $raw = $raw -replace '\x1b\[[0-9;?]*[A-Za-z]', ''

    $jsonStart = $raw.IndexOf('[')
    $jsonEnd = $raw.LastIndexOf(']')
    if ($jsonStart -lt 0 -or $jsonEnd -lt $jsonStart) {
      throw 'Could not parse environment variable list JSON output.'
    }

    $parsedRows = $raw.Substring($jsonStart, $jsonEnd - $jsonStart + 1) | ConvertFrom-Json
    $rows = @(foreach ($row in $parsedRows) { $row })
    $schemaToKey = @{
      'vsi_ENDeadlineReminderEmailTemplate' = 'nonPenalty'
      'vsi_ENFeeFinalDeadlineReminderTemplate' = 'finalDeadline'
      'vsi_LateENFeeFinalDeadlineReminderTemplate' = 'lateFinalDeadline'
    }

    foreach ($row in $rows) {
      $schemaName = [string]$row.schemaname
      if (-not $schemaToKey.ContainsKey($schemaName)) {
        continue
      }

      $valueRows = @($row.environmentvariabledefinition_environmentvariablevalue)
      if ($valueRows.Count -eq 0) {
        continue
      }

      $templateGuid = [string]$valueRows[0].value
      if ([string]::IsNullOrWhiteSpace($templateGuid)) {
        continue
      }

      $resolved[$schemaToKey[$schemaName]] = $templateGuid.Trim()
    }
  }
  catch {
    Write-Host "  Warning: Could not auto-load reminder template GUIDs from environment variables. Using configured fallback values." -ForegroundColor Yellow
    Write-Host "           $([string]$_.Exception.Message)" -ForegroundColor DarkGray
  }

  return [PSCustomObject]$resolved
}

function Get-DataSourceNameVariants {
  param(
    [Parameter(Mandatory = $true)]
    [string]$Name
  )

  if ([string]::IsNullOrWhiteSpace($Name)) {
    return @()
  }

  $variants = New-Object 'System.Collections.Generic.List[string]'

  $trimmed = $Name.Trim()
  $variants.Add($trimmed)

  $withoutShared = $trimmed
  if ($withoutShared.StartsWith('shared_')) {
    $withoutShared = $withoutShared.Substring(7)
  }

  $variants.Add($withoutShared)
  $variants.Add(($withoutShared -replace '-', '_'))

  $hyphenated = $withoutShared -replace '_', '-'
  $variants.Add($hyphenated)
  $variants.Add("shared_$hyphenated")

  $seen = @{}
  $deduped = New-Object 'System.Collections.Generic.List[string]'
  foreach ($value in $variants) {
    if ([string]::IsNullOrWhiteSpace($value)) {
      continue
    }

    $key = $value.ToLowerInvariant()
    if (-not $seen.ContainsKey($key)) {
      $seen[$key] = $true
      $deduped.Add($value)
    }
  }

  return @($deduped)
}

function Patch-UserqueriesSharingApis {
  <#
  .SYNOPSIS
    Re-injects the GrantAccess/RevokeAccess/RetrieveSharedPrincipalsAndAccess API
    definitions into the userqueries entry of dataSourcesInfo after pac regenerates it.
  #>
  param(
    [Parameter(Mandatory = $true)]
    [string]$FilePath
  )

  if (-not (Test-Path -LiteralPath $FilePath)) {
    Write-Host "  Skipping patch - file not found: $FilePath" -ForegroundColor Yellow
    return
  }

  $content = [System.IO.File]::ReadAllText($FilePath)

  # Already patched - nothing to do
  if ($content -match '"GrantAccess"') {
    Write-Host "  Already patched: $FilePath" -ForegroundColor DarkGray
    return
  }

  $sharingApis = @'
{
      "GrantAccess": {
        "path": "api/data/v9.2/GrantAccess",
        "method": "POST",
        "parameters": [
          { "name": "Target", "in": "body", "required": true, "type": "object" },
          { "name": "PrincipalAccess", "in": "body", "required": true, "type": "object" }
        ]
      },
      "RevokeAccess": {
        "path": "api/data/v9.2/RevokeAccess",
        "method": "POST",
        "parameters": [
          { "name": "Target", "in": "body", "required": true, "type": "object" },
          { "name": "Revokee", "in": "body", "required": true, "type": "object" }
        ]
      },
      "RetrieveSharedPrincipalsAndAccess": {
        "path": "api/data/v9.2/RetrieveSharedPrincipalsAndAccess(Target=@p1)?@p1={Target}",
        "method": "GET",
        "parameters": [
          { "name": "Target", "in": "path", "required": true, "type": "string" }
        ]
      }
    }
'@

  # Replace "apis": {} inside the userqueries block using string index to avoid
  # scriptblock delegate issues in PowerShell 5.1
  $userqueriesIdx = $content.IndexOf('"userqueries"')
  if ($userqueriesIdx -lt 0) {
    Write-Host "  Warning: 'userqueries' entry not found in $FilePath - manual patch may be needed." -ForegroundColor Yellow
    return
  }

  $emptyApisMarker = '"apis": {}'
  $emptyApisIdx = $content.IndexOf($emptyApisMarker, $userqueriesIdx)
  if ($emptyApisIdx -lt 0) {
    # Also try with a space inside braces in case pac formats it differently
    $emptyApisMarker = '"apis": { }'
    $emptyApisIdx = $content.IndexOf($emptyApisMarker, $userqueriesIdx)
  }
  if ($emptyApisIdx -lt 0) {
    Write-Host "  Warning: userqueries 'apis' pattern not found in $FilePath - manual patch may be needed." -ForegroundColor Yellow
    return
  }
  Write-Host "  Found empty apis at index $emptyApisIdx, injecting..." -ForegroundColor DarkGray

  $patched = $content.Substring(0, $emptyApisIdx) + '"apis": ' + $sharingApis + $content.Substring($emptyApisIdx + $emptyApisMarker.Length)

  [System.IO.File]::WriteAllText($FilePath, $patched, [System.Text.Encoding]::UTF8)
  Write-Host "  Patched: $FilePath" -ForegroundColor Green
}

function Ensure-FlowDataSourceEntries {
  param(
    [Parameter(Mandatory = $true)]
    [string]$FilePath,

    [Parameter(Mandatory = $true)]
    [string[]]$DataSourceNames
  )

  if (-not (Test-Path -LiteralPath $FilePath)) {
    throw "Required file '$FilePath' was not found while validating flow datasource entries."
  }

  $content = [System.IO.File]::ReadAllText($FilePath)
  $missing = New-Object 'System.Collections.Generic.List[string]'

  foreach ($name in $DataSourceNames) {
    if ([string]::IsNullOrWhiteSpace([string]$name)) {
      continue
    }

    $escaped = [regex]::Escape([string]$name)
    if ($content -notmatch '"' + $escaped + '"\s*:\s*\{') {
      $missing.Add([string]$name)
    }
  }

  if ($missing.Count -eq 0) {
    Write-Host "  Flow datasource entries already present: $FilePath" -ForegroundColor DarkGray
    return
  }

  $entryTemplate = @'
  "{0}": {
    "tableId": "",
    "version": "",
    "primaryKey": "",
    "dataSourceType": "Connector",
    "apis": {
      "Run": {
        "path": "/{connectionId}/triggers/manual/run",
        "method": "POST",
        "parameters": [
          {
            "name": "connectionId",
            "in": "path",
            "required": true,
            "type": "string"
          },
          {
            "name": "input",
            "in": "body",
            "required": true,
            "type": "object"
          },
          {
            "name": "api-version",
            "in": "query",
            "required": true,
            "type": "string"
          }
        ],
        "responseInfo": {
          "200": {
            "type": "object"
          },
          "default": {
            "type": "object"
          }
        }
      }
    }
  },
'@

  $entryText = ''
  foreach ($name in $missing) {
    $entryText += [string]::Format($entryTemplate, $name)
  }

  $officeUsersMarker = '  "office365users": {'
  if ($content.Contains($officeUsersMarker)) {
    $content = $content.Replace($officeUsersMarker, $entryText + $officeUsersMarker)
  }
  else {
    $closingMarker = "`n};"
    $closingIndex = $content.LastIndexOf($closingMarker)
    if ($closingIndex -lt 0) {
      throw "Could not locate insertion point in '$FilePath' while injecting missing flow datasource entries."
    }

    $content = $content.Substring(0, $closingIndex) + "`n" + $entryText + $content.Substring($closingIndex)
  }

  [System.IO.File]::WriteAllText($FilePath, $content, [System.Text.Encoding]::UTF8)
  Write-Host "  Injected missing flow datasource entries ($($missing -join ', ')) into $FilePath" -ForegroundColor Green
}

function Ensure-DataverseDataSourceEntry {
  param(
    [Parameter(Mandatory = $true)]
    [string]$FilePath,
    [Parameter(Mandatory = $true)]
    [string]$Name,
    [Parameter(Mandatory = $true)]
    [string]$PrimaryKey
  )

  if (-not (Test-Path -LiteralPath $FilePath)) { return }

  $content = [System.IO.File]::ReadAllText($FilePath)
  $escaped = [regex]::Escape($Name)
  if ($content -match '"' + $escaped + '"\s*:\s*\{') {
    Write-Host "  Dataverse datasource '$Name' already present in $FilePath" -ForegroundColor DarkGray
    return
  }

  $entry = @"
  "$Name": {
    "tableId": "",
    "version": "",
    "primaryKey": "$PrimaryKey",
    "dataSourceType": "Dataverse",
    "apis": {}
  },
"@

  $marker = '  "audits": {'
  if ($content.Contains($marker)) {
    $content = $content.Replace($marker, $entry + $marker)
  } else {
    $closingIndex = $content.LastIndexOf("`n};")
    if ($closingIndex -ge 0) {
      $content = $content.Substring(0, $closingIndex) + "`n" + $entry + $content.Substring($closingIndex)
    }
  }

  [System.IO.File]::WriteAllText($FilePath, $content, [System.Text.Encoding]::UTF8)
  Write-Host "  Injected Dataverse datasource entry '$Name' into $FilePath" -ForegroundColor Green
}


$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$powerConfigPath = Join-Path $repoRoot 'power.config.json'

if (-not (Test-Path -LiteralPath $ConfigPath)) {
  throw "Config file not found at '$ConfigPath'."
}

$config = Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json
$appName = Get-RequiredProperty -Object $config -Name 'appName'

$target = $config.environments.$Stage
if ($null -eq $target) {
  throw "Environment '$Stage' is not defined in '$ConfigPath'."
}

$environmentId = Get-RequiredProperty -Object $target -Name 'environmentId'
Assert-NotPlaceholder -Value $environmentId -Name "$Stage.environmentId"

Set-PaEnvironmentContext -EnvironmentId $environmentId

$dataverseInstanceUrl = $null
if (Test-HasProperty -Object $target -PropertyName 'dataverseInstanceUrl') {
  $dataverseInstanceUrl = [string]$target.dataverseInstanceUrl
  if (-not [string]::IsNullOrWhiteSpace($dataverseInstanceUrl) -and $dataverseInstanceUrl -match '^replace-with-') {
    Assert-NotPlaceholder -Value $dataverseInstanceUrl -Name "$Stage.dataverseInstanceUrl"
  }
}

$targetAppId = $null
if ((Test-HasProperty -Object $target -PropertyName 'appId') -and -not [string]::IsNullOrWhiteSpace([string]$target.appId)) {
  $targetAppId = [string]$target.appId
  Assert-NotPlaceholder -Value $targetAppId -Name "$Stage.appId"
}

if ($null -eq $target.dataSources -or $target.dataSources.Count -eq 0) {
  throw "No dataSources configured for '$Stage' in '$ConfigPath'."
}

Write-Host "Starting post-deploy setup for stage '$Stage'." -ForegroundColor Green
Write-Host "App Name: $appName" -ForegroundColor Green
Write-Host "Environment: $environmentId" -ForegroundColor Green

if ($Stage -eq 'prod' -and $SkipBuild.IsPresent) {
  throw "-SkipBuild is not allowed for prod deployments. Run without -SkipBuild to ensure the pushed bundle is rebuilt against the current normalized power.config.json."
}

if ($PreserveSchemas) {
  Write-Host "  Mode: Update existing environment (preserving local schemas)" -ForegroundColor Yellow
} else {
  Write-Host "  Mode: Initialize new environment (full setup with Power Apps CLI init)" -ForegroundColor Yellow
}

if ($PreserveSchemas) {
  if (Test-Path -LiteralPath $powerConfigPath) {
    $existingPowerConfig = Get-Content -LiteralPath $powerConfigPath -Raw | ConvertFrom-Json
    if (-not [string]::IsNullOrWhiteSpace([string]$existingPowerConfig.environmentId) -and [string]$existingPowerConfig.environmentId -ne $environmentId) {
      throw "PreserveSchemas mode keeps the current bound environment. Current power.config.json environmentId is '$($existingPowerConfig.environmentId)', but stage '$Stage' expects '$environmentId'. Run without -PreserveSchemas to switch environments."
    }
  }
}

Write-Host "Skipping pac org select; using PA_CLI_ENVIRONMENT_ID for pa app command targeting." -ForegroundColor DarkGray

if (-not $PreserveSchemas) {
  if (Test-Path -LiteralPath $powerConfigPath) {
    Write-Host "Existing power.config.json detected. Removing it before app init..." -ForegroundColor Yellow
    Remove-Item -LiteralPath $powerConfigPath -Force
  }

  Invoke-AppInitSafe -AppName $appName -EnvironmentId $environmentId -PowerConfigPath $powerConfigPath
  
  if ($null -ne $targetAppId) {
    if (Test-Path -LiteralPath $powerConfigPath) {
      $powerConfig = Get-Content -LiteralPath $powerConfigPath -Raw | ConvertFrom-Json
      $powerConfig.appId = $targetAppId
      $powerConfig | ConvertTo-Json -Depth 100 | Set-Content -LiteralPath $powerConfigPath
      Write-Host "Configured power.config.json to push to existing app '$targetAppId'." -ForegroundColor Green
    }
  }
  
  Write-Host "`nRestoring schema files from git..." -ForegroundColor Cyan
  & git checkout -- .power/schemas 2>$null
  if ($LASTEXITCODE -eq 0) {
    Write-Host "Schema files restored from git." -ForegroundColor Green
  } else {
    Write-Host "  (Note: If schemas are missing, run 'git checkout -- .power/schemas' manually)" -ForegroundColor Yellow
  }
}

# Generate src/constants/deployEnvConfig.ts with environment-specific values for the AppSwitcher.
# Canvas app IDs are stored in powerapps-deploy.config.json under each environment's canvasAppIds.
Write-Host "`n==> Generate deployEnvConfig.ts for '$Stage' environment" -ForegroundColor Cyan
$tenantIdValue = ''
if ((Test-HasProperty -Object $config -PropertyName 'tenantId') -and -not [string]::IsNullOrWhiteSpace([string]$config.tenantId)) {
  $tenantIdValue = [string]$config.tenantId
}
$canvasAppIdsJson = '{}'
if ((Test-HasProperty -Object $target -PropertyName 'canvasAppIds') -and $null -ne $target.canvasAppIds) {
  $canvasAppIdsJson = $target.canvasAppIds | ConvertTo-Json -Compress
}

# Try to auto-discover canvas app IDs via Get-AdminPowerApp (Microsoft.PowerApps.Administration.PowerShell).
# Falls back to the configured values above if the module is unavailable or an app is not found.
if ((Test-HasProperty -Object $config -PropertyName 'canvasAppNames') -and $null -ne $config.canvasAppNames) {
  $getAdminCmd = Get-Command Get-AdminPowerApp -ErrorAction SilentlyContinue
  if ($null -ne $getAdminCmd) {
    Write-Host "  Discovering canvas app IDs via Get-AdminPowerApp..." -ForegroundColor DarkGray
    try {
      $resolvedIds = @{}
      # Start from any already-configured non-placeholder values
      if ((Test-HasProperty -Object $target -PropertyName 'canvasAppIds') -and $null -ne $target.canvasAppIds) {
        foreach ($p in $target.canvasAppIds.PSObject.Properties) {
          $resolvedIds[$p.Name] = [string]$p.Value
        }
      }
      foreach ($p in $config.canvasAppNames.PSObject.Properties) {
        $key         = $p.Name
        $displayName = [string]$p.Value
        $appName = (Get-AdminPowerApp | Where-Object { $_.DisplayName -like "*$displayName*" -and $_.EnvironmentName -eq $environmentId } | Select-Object -First 1).AppName
        if (-not [string]::IsNullOrWhiteSpace($appName)) {
          $resolvedIds[$key] = [string]$appName
          Write-Host "  Found '$displayName': $appName" -ForegroundColor Green
        } else {
          Write-Host "  '$displayName' not found in '$Stage' - using configured fallback" -ForegroundColor Yellow
        }
      }
      $canvasAppIdsJson = if ($resolvedIds.Count -gt 0) { $resolvedIds | ConvertTo-Json -Compress } else { '{}' }
    } catch {
      Write-Host "  Get-AdminPowerApp failed: $_ - using configured canvas app IDs" -ForegroundColor Yellow
    }
  } else {
    Write-Host "  Get-AdminPowerApp not available (install Microsoft.PowerApps.Administration.PowerShell for auto-discovery)" -ForegroundColor DarkGray
  }
}

# Warn about any remaining placeholder canvas app IDs
$warnIds = if ($canvasAppIdsJson -ne '{}') { $canvasAppIdsJson | ConvertFrom-Json } else { $null }
if ($null -ne $warnIds) {
  $warnIds.PSObject.Properties | Where-Object { [string]$_.Value -match '^replace-with-' } | ForEach-Object {
    Write-Host "  Warning: canvas app '$($_.Name)' has a placeholder ID - app switcher link will be inactive" -ForegroundColor Yellow
  }
}
$appIconsJson = '{}'
if ((Test-HasProperty -Object $target -PropertyName 'appIcons') -and $null -ne $target.appIcons) {
  $appIconsJson = $target.appIcons | ConvertTo-Json -Compress
}
$reminderTemplateGuidsJson = '{}'
$resolvedReminderTemplateGuids = Get-ReminderTemplateGuidMap -TargetConfig $target
$reminderTemplateGuidsJson = $resolvedReminderTemplateGuids | ConvertTo-Json -Compress
Write-Host "  Reminder templates resolved (deploy config output):" -ForegroundColor DarkGray
Write-Host "    nonPenalty:      $(if ([string]::IsNullOrWhiteSpace([string]$resolvedReminderTemplateGuids.nonPenalty)) { '(missing)' } else { '(configured)' })" -ForegroundColor DarkGray
Write-Host "    finalDeadline:   $(if ([string]::IsNullOrWhiteSpace([string]$resolvedReminderTemplateGuids.finalDeadline)) { '(missing)' } else { '(configured)' })" -ForegroundColor DarkGray
Write-Host "    lateFinalDeadline: $(if ([string]::IsNullOrWhiteSpace([string]$resolvedReminderTemplateGuids.lateFinalDeadline)) { '(missing)' } else { '(configured)' })" -ForegroundColor DarkGray

$missingReminderTemplateKinds = New-Object 'System.Collections.Generic.List[string]'
foreach ($kind in @('nonPenalty', 'finalDeadline', 'lateFinalDeadline')) {
  $resolvedValue = [string]$resolvedReminderTemplateGuids.$kind
  if ([string]::IsNullOrWhiteSpace($resolvedValue) -or $resolvedValue -match '^replace-with-') {
    $missingReminderTemplateKinds.Add($kind)
  }
}

if ($missingReminderTemplateKinds.Count -gt 0) {
  throw "Reminder template GUIDs were not resolved for stage '$Stage' (missing: $($missingReminderTemplateKinds -join ', ')). Ensure Dataverse environment variable values exist for vsi_ENDeadlineReminderEmailTemplate, vsi_ENFeeFinalDeadlineReminderTemplate, and vsi_LateENFeeFinalDeadlineReminderTemplate, or set environments.$Stage.reminderTemplateGuids in scripts/powerapps-deploy.config.json. Deployment stopped before build and push."
}
$modelAppsJson = '[]'
if ((Test-HasProperty -Object $target -PropertyName 'modelApps') -and $null -ne $target.modelApps) {
  $modelAppsJson = $target.modelApps | ConvertTo-Json -Compress
}

# The FARMS connector apiId differs per environment; expose the stage's value so
# the runtime binds the correct connection reference instead of hardcoded names.
$farmsApiIdValue = ''
foreach ($dataSource in $target.dataSources) {
  $dsApiId = [string]$dataSource.apiId
  if ($dsApiId.ToLowerInvariant().Contains('farms')) {
    $farmsApiIdValue = $dsApiId
    break
  }
}
if ([string]::IsNullOrWhiteSpace($farmsApiIdValue)) {
  throw "No FARMS data source apiId found for stage '$Stage' in '$ConfigPath'. Deployment stopped before build and push."
}

$deployEnvConfigPath = Join-Path $repoRoot 'src\constants\deployEnvConfig.ts'
$deployEnvConfigContent = @"
// Auto-generated by scripts/post-deploy-powerapps.ps1 - do not edit manually.
// Run the deploy script to regenerate for the target environment.
export const DEPLOY_ENV = {
  environmentId: '$environmentId',
  tenantId: '$tenantIdValue',
  farmsApiId: '$farmsApiIdValue',
  modelApps: $modelAppsJson,
  canvasAppIds: $canvasAppIdsJson,
  appIcons: $appIconsJson,
  reminderTemplateGuids: $reminderTemplateGuidsJson,
} as const;
"@
Set-Content -LiteralPath $deployEnvConfigPath -Value $deployEnvConfigContent -Encoding UTF8
Write-Host "  Generated deployEnvConfig.ts (environmentId: $environmentId)" -ForegroundColor Green

foreach ($dataSource in $target.dataSources) {
  $apiId = Get-RequiredProperty -Object $dataSource -Name 'apiId'

  # connectionId is optional — datasources using '-a dataverse' don't require one
  $connectionId = $null
  if ((Test-HasProperty -Object $dataSource -PropertyName 'connectionId') -and -not [string]::IsNullOrWhiteSpace([string]$dataSource.connectionId)) {
    $connectionId = [string]$dataSource.connectionId
  }

  if (-not [string]::IsNullOrWhiteSpace($connectionId)) {
    if ($connectionId -match '^replace-with-') {
      if ($PreserveSchemas) {
        Write-Host "Skipping data source '$apiId' because connectionId is still a placeholder in preserve mode." -ForegroundColor Yellow
        continue
      }

      Assert-NotPlaceholder -Value $connectionId -Name "$Stage.$apiId.connectionId"
    }
  }

  # connectionRef is optional; when supplied we prefer it over connectionId.
  $connectionRef = $null
  if ((Test-HasProperty -Object $dataSource -PropertyName 'connectionRef') -and -not [string]::IsNullOrWhiteSpace([string]$dataSource.connectionRef)) {
    $connectionRef = [string]$dataSource.connectionRef
    if ($connectionRef -match '^replace-with-') {
      if ($PreserveSchemas) {
        Write-Host "Skipping data source '$apiId' because connectionRef is still a placeholder in preserve mode." -ForegroundColor Yellow
        continue
      }

      Assert-NotPlaceholder -Value $connectionRef -Name "$Stage.$apiId.connectionRef"
    }
  }

  $appArgs = @('add', 'data-source', '--connector', $apiId)
  $legacyArgs = @('power-apps', 'add-data-source', '--non-interactive', '--api-id', $apiId)
  if (-not [string]::IsNullOrWhiteSpace($connectionRef)) {
    $appArgs += @('--connection-ref', $connectionRef)
    $legacyArgs += @('--connection-id', $connectionRef)
  }
  elseif (-not [string]::IsNullOrWhiteSpace($connectionId)) {
    $appArgs += @('--connection-id', $connectionId)
    $legacyArgs += @('--connection-id', $connectionId)
  }

  if ((Test-HasProperty -Object $dataSource -PropertyName 'table') -and -not [string]::IsNullOrWhiteSpace([string]$dataSource.table)) {
    $appArgs += @('--table', [string]$dataSource.table)
    $legacyArgs += @('--resource-name', [string]$dataSource.table)
  }

  if ((Test-HasProperty -Object $dataSource -PropertyName 'dataset') -and -not [string]::IsNullOrWhiteSpace([string]$dataSource.dataset)) {
    $appArgs += @('--dataset', [string]$dataSource.dataset)
    $legacyArgs += @('--dataset', [string]$dataSource.dataset)
  }

  Invoke-CheckedPowerAppsAppCommand -AppArguments $appArgs -LegacyArguments $legacyArgs -Description "Add data source '$apiId'"
}

# Patch dataSourcesInfo files to restore sharing APIs wiped by pac regeneration
Write-Host "`n==> Patch userqueries sharing APIs in dataSourcesInfo" -ForegroundColor Cyan
$dataSourcesInfoDir = Join-Path $repoRoot '.power\schemas\appschemas'
Patch-UserqueriesSharingApis -FilePath (Join-Path $dataSourcesInfoDir 'dataSourcesInfo.ts')
Patch-UserqueriesSharingApis -FilePath (Join-Path $dataSourcesInfoDir 'dataSourcesInfo.js')

# Inject Dataverse table mappings into databaseReferences after PAC creates default.cds
if ($null -ne $config.dataverseTableMappings -and (Test-Path -LiteralPath $powerConfigPath)) {
  $powerConfig = Get-Content -LiteralPath $powerConfigPath -Raw | ConvertFrom-Json
  $hasDbRefs = Test-HasProperty -Object $powerConfig -PropertyName 'databaseReferences'
  if (-not $hasDbRefs -or $null -eq $powerConfig.databaseReferences) {
    $powerConfig | Add-Member -NotePropertyName 'databaseReferences' -NotePropertyValue ([PSCustomObject]@{}) -Force
  }

  $hasDefaultCds = Test-HasProperty -Object $powerConfig.databaseReferences -PropertyName 'default.cds'
  if (-not $hasDefaultCds -or $null -eq $powerConfig.databaseReferences.'default.cds') {
    $instanceUrlValue = ''
    if (-not [string]::IsNullOrWhiteSpace($dataverseInstanceUrl)) {
      $instanceUrlValue = $dataverseInstanceUrl
    }

    $defaultCds = [PSCustomObject]@{
      state                   = 'Configured'
      instanceUrl             = $instanceUrlValue
      webApiVersion           = 'v9.0'
      dataSources             = [PSCustomObject]@{}
      version                 = 'v9.0'
      environmentVariableName = ''
    }
    $powerConfig.databaseReferences | Add-Member -NotePropertyName 'default.cds' -NotePropertyValue $defaultCds -Force
  }

  $cds = $powerConfig.databaseReferences.'default.cds'
  if (-not (Test-HasProperty -Object $cds -PropertyName 'dataSources') -or $null -eq $cds.dataSources) {
    $cds | Add-Member -NotePropertyName 'dataSources' -NotePropertyValue ([PSCustomObject]@{}) -Force
  }

  if ((-not (Test-HasProperty -Object $cds -PropertyName 'instanceUrl')) -or [string]::IsNullOrWhiteSpace([string]$cds.instanceUrl)) {
    if (-not [string]::IsNullOrWhiteSpace($dataverseInstanceUrl)) {
      $cds | Add-Member -NotePropertyName 'instanceUrl' -NotePropertyValue $dataverseInstanceUrl -Force
    }
  }

  $mappingNames = @($config.dataverseTableMappings | Get-Member -MemberType NoteProperty | Select-Object -ExpandProperty Name)
  foreach ($mappingName in $mappingNames) {
    $mappingValue = $config.dataverseTableMappings.$mappingName
    $cds.dataSources | Add-Member -NotePropertyName $mappingName -NotePropertyValue $mappingValue -Force
  }

  $powerConfig | ConvertTo-Json -Depth 100 | Set-Content -LiteralPath $powerConfigPath
  Write-Host "Injected $($mappingNames.Count) Dataverse table mapping(s) into power.config.json." -ForegroundColor Green
}

# Normalize FARMS connection-reference datasource keys so runtime lookups succeed across naming variants.
if (Test-Path -LiteralPath $powerConfigPath) {
  $powerConfig = Get-Content -LiteralPath $powerConfigPath -Raw | ConvertFrom-Json

  if ((Test-HasProperty -Object $powerConfig -PropertyName 'connectionReferences') -and $null -ne $powerConfig.connectionReferences) {
    $updatedFarmsRefs = 0
    $connectionRefNames = @($powerConfig.connectionReferences | Get-Member -MemberType NoteProperty | Select-Object -ExpandProperty Name)

    foreach ($refName in $connectionRefNames) {
      $ref = $powerConfig.connectionReferences.$refName
      if ($null -eq $ref) {
        continue
      }

      $idValue = ''
      if (Test-HasProperty -Object $ref -PropertyName 'id') {
        $idValue = [string]$ref.id
      }

      if (-not $idValue.ToLowerInvariant().Contains('farms')) {
        continue
      }

      $allNames = New-Object 'System.Collections.Generic.List[string]'

      if ((Test-HasProperty -Object $ref -PropertyName 'dataSources') -and $null -ne $ref.dataSources) {
        foreach ($dataSourceName in @($ref.dataSources)) {
          foreach ($variant in (Get-DataSourceNameVariants -Name ([string]$dataSourceName))) {
            $allNames.Add($variant)
          }
        }
      }

      if (-not [string]::IsNullOrWhiteSpace($idValue)) {
        $apiName = $idValue.Split('/')[-1]
        foreach ($variant in (Get-DataSourceNameVariants -Name $apiName)) {
          $allNames.Add($variant)
        }
      }

      $seen = @{}
      $dedupedNames = New-Object 'System.Collections.Generic.List[string]'
      foreach ($name in $allNames) {
        if ([string]::IsNullOrWhiteSpace($name)) {
          continue
        }

        $key = $name.ToLowerInvariant()
        if (-not $seen.ContainsKey($key)) {
          $seen[$key] = $true
          $dedupedNames.Add($name)
        }
      }

      if ($dedupedNames.Count -gt 0) {
        $ref.dataSources = @($dedupedNames)
        $updatedFarmsRefs++
      }
    }

    if ($updatedFarmsRefs -gt 0) {
      $powerConfig | ConvertTo-Json -Depth 100 | Set-Content -LiteralPath $powerConfigPath
      Write-Host "Normalized FARMS datasource keys on $updatedFarmsRefs connection reference(s)." -ForegroundColor Green
    }
  }
}

# Add flow connection references using the current environment's workflow IDs.
if ($null -ne $config.flowReferences -and $config.flowReferences.Count -gt 0) {
  $flowListOutput = Invoke-CapturedPowerAppsAppCommand `
    -AppArguments @('list-flows', '--json') `
    -LegacyArguments @('power-apps', 'list-flows', '--non-interactive', '--json', '--no-color') `
    -Description 'List invokable flows in current environment' `
    -FallbackToLegacyOnError
  if ($flowListOutput -is [System.Array]) {
    $flowListText = [string]::Join("`n", @($flowListOutput | ForEach-Object { [string]$_ }))
  }
  else {
    $flowListText = [string]$flowListOutput
  }
  # Strip ANSI/VT escape sequences emitted by CLI spinners so JSON extraction remains stable.
  $flowListText = $flowListText -replace '\x1b\[[0-9;?]*[a-zA-Z]', ''

  $jsonStart = $flowListText.IndexOf('[')
  $jsonEnd = $flowListText.LastIndexOf(']')
  if ($jsonStart -lt 0 -or $jsonEnd -lt $jsonStart) {
    throw "Could not parse the flow list returned for the '$Stage' environment. Deployment stopped before push."
  }

  $availableFlows = @(foreach ($f in ($flowListText.Substring($jsonStart, $jsonEnd - $jsonStart + 1) | ConvertFrom-Json)) { $f })

  foreach ($flowRef in $config.flowReferences) {
    if (-not (Test-HasProperty -Object $flowRef -PropertyName 'workflowDisplayName')) {
      throw "Flow reference '$($flowRef.dataSources[0])' is missing workflowDisplayName in '$ConfigPath'."
    }

    $workflowDisplayName = [string]$flowRef.workflowDisplayName
    $flowMatches = @($availableFlows | Where-Object { [string]$_.name -eq $workflowDisplayName })

    if ($flowMatches.Count -ne 1) {
      throw "Required flow '$workflowDisplayName' was not found exactly once in the '$Stage' environment. Deployment stopped before push."
    }

    $flow = $flowMatches[0]
    if ([string]::IsNullOrWhiteSpace([string]$flow.workflowId)) {
      throw "Required flow '$workflowDisplayName' has no workflowId in the '$Stage' environment. Deployment stopped before push."
    }

    if ([int]$flow.statecode -ne 1) {
      throw "Required flow '$workflowDisplayName' is not active in the '$Stage' environment (statecode: $($flow.statecode)). Deployment stopped before push."
    }

    $addFlowOutput = Invoke-CapturedPowerAppsAppCommand `
      -AppArguments @('add', 'flow', '--flow-id', [string]$flow.workflowId) `
      -LegacyArguments @('power-apps', 'add-flow', '--non-interactive', '--flow-id', [string]$flow.workflowId) `
      -Description "Add flow '$workflowDisplayName'"
    $addFlowText = ($addFlowOutput | Out-String)
    if ($addFlowText -match 'Failed to add flow' -or $addFlowText -match 'Unable to retrieve connection') {
      throw "add flow reported a failure for '$workflowDisplayName'. Ensure all dependent connections (e.g. SharePoint, Word Online) are added as data sources before running this script.`n$addFlowText"
    }
  }

  $boundPowerConfig = Get-Content -LiteralPath $powerConfigPath -Raw | ConvertFrom-Json
  $boundFlowNames = @(
    $boundPowerConfig.connectionReferences.PSObject.Properties |
      ForEach-Object {
        $wd = $_.Value.PSObject.Properties['workflowDetails']
        if ($null -ne $wd) { [string]$wd.Value.workflowDisplayName }
      } |
      Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
  )

  foreach ($flowRef in $config.flowReferences) {
    $requiredFlowName = [string]$flowRef.workflowDisplayName
    if ($boundFlowNames -notcontains $requiredFlowName) {
      throw "Required flow '$requiredFlowName' was not written to power.config.json. Deployment stopped before build and push."
    }
  }

  $requiredFlowDataSourceNames = New-Object 'System.Collections.Generic.List[string]'
  foreach ($flowRef in $config.flowReferences) {
    if (-not (Test-HasProperty -Object $flowRef -PropertyName 'dataSources') -or $null -eq $flowRef.dataSources) {
      continue
    }

    foreach ($dataSourceName in @($flowRef.dataSources)) {
      $nameText = [string]$dataSourceName
      if ([string]::IsNullOrWhiteSpace($nameText)) {
        continue
      }

      if ($requiredFlowDataSourceNames -notcontains $nameText) {
        $requiredFlowDataSourceNames.Add($nameText)
      }
    }
  }

  $dataSourcesInfoTsPath = Join-Path $repoRoot '.power\schemas\appschemas\dataSourcesInfo.ts'
  $dataSourcesInfoJsPath = Join-Path $repoRoot '.power\schemas\appschemas\dataSourcesInfo.js'

  Ensure-FlowDataSourceEntries -FilePath $dataSourcesInfoTsPath -DataSourceNames @($requiredFlowDataSourceNames)
  Ensure-FlowDataSourceEntries -FilePath $dataSourcesInfoJsPath -DataSourceNames @($requiredFlowDataSourceNames)

  # Ensure Dataverse datasource entries that may be wiped by pac regeneration
  foreach ($path in @($dataSourcesInfoTsPath, $dataSourcesInfoJsPath)) {
    Ensure-DataverseDataSourceEntry -FilePath $path -Name 'asyncoperations' -PrimaryKey 'asyncoperationid'
  }

  foreach ($path in @($dataSourcesInfoTsPath, $dataSourcesInfoJsPath)) {
    $text = Get-Content -LiteralPath $path -Raw
    foreach ($name in @($requiredFlowDataSourceNames)) {
      $escaped = [regex]::Escape([string]$name)
      if ($text -notmatch '"' + $escaped + '"\s*:\s*\{') {
        throw "Required flow datasource '$name' was not found in $path after patching. Deployment stopped before build and push."
      }
    }
  }

  Write-Host "Verified all $($config.flowReferences.Count) required flow connection references in power.config.json." -ForegroundColor Green
}

if (-not $SkipBuild.IsPresent) {
  # Vite resolves .js before .ts, so a stale dataSourcesInfo.js would ship old
  # datasource keys (e.g. another environment's FARMS connector) in the bundle.
  # pac only regenerates the .ts, so mirror it into the .js before building.
  $dsInfoTsPath = Join-Path $dataSourcesInfoDir 'dataSourcesInfo.ts'
  $dsInfoJsPath = Join-Path $dataSourcesInfoDir 'dataSourcesInfo.js'
  if (Test-Path -LiteralPath $dsInfoTsPath) {
    Copy-Item -LiteralPath $dsInfoTsPath -Destination $dsInfoJsPath -Force
    Write-Host "`nSynced dataSourcesInfo.js from dataSourcesInfo.ts for the bundler." -ForegroundColor Green
  }

  # Re-patch here in case add flow or any earlier step wiped the schemas
  Write-Host "`n==> Re-patch userqueries sharing APIs (pre-build safety check)" -ForegroundColor Cyan
  Patch-UserqueriesSharingApis -FilePath (Join-Path $dataSourcesInfoDir 'dataSourcesInfo.ts')
  Patch-UserqueriesSharingApis -FilePath (Join-Path $dataSourcesInfoDir 'dataSourcesInfo.js')

  Invoke-CheckedCommand -FilePath 'npm.cmd' -Arguments @('run', 'build') -Description 'Build app'
}

Invoke-CheckedPowerAppsAppCommand `
  -AppArguments @('push') `
  -LegacyArguments @('power-apps', 'push', '--non-interactive') `
  -Description 'Push app with Power Apps CLI'

Write-Host "`nPost-deploy setup completed successfully for '$Stage'." -ForegroundColor Green

