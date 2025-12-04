<#
.SYNOPSIS
  Listet alle Azure-VMs auf, die seit einem Stichtag erstellt wurden, ueber alle Subscriptions in einem Tenant.
  Primaer ueber Azure Resource Graph (ARG, Tabelle: resources, Feld: properties['timeCreated']),
  mit Fallback auf Activity Logs (Create/Write-Operationen, ~90 Tage Historie).
  Gibt auch die VM-Groesse (MachineType / hardwareProfile.vmSize) aus.
 
.PARAMETER TenantId
  Ziel-Tenant (GUID).
 
.PARAMETER StartDate
  Stichtag; VMs mit CreatedTime >= StartDate werden ausgegeben. Default: 2025-10-27.
 
.PARAMETER IncludeSubscriptions
  Optional: Liste von Subscription-IDs ODER -Namen, die aufgenommen werden sollen (Whitelist).
  Wenn leer, werden ALLE Subscriptions des Tenants beruecksichtigt.
 
.PARAMETER ExcludeSubscriptions
  Optional: Liste von Subscription-IDs ODER -Namen, die ausgeschlossen werden sollen (Blacklist).
 
.PARAMETER CsvPath
  Optional: Ausgabepfad der CSV. Wenn leer, wird "C:\Temp\VMs_since_yyyyMMdd.csv" genutzt.
 
.NOTES
  Erfordert: Az.Accounts, Az.Resources; fuer ARG-Pfad zusaetzlich Az.ResourceGraph.
  Activity Logs decken typischerweise nur ~90 Tage ab.
#>
 
param(
  [string]   $TenantId = '0e560cfc-3cc9-4cb9-ab5b-acaf8aaeed4d',
  [datetime] $StartDate = [datetime]'2025-10-27',
  [string[]] $IncludeSubscriptions = @(),
  [string[]] $ExcludeSubscriptions = @(),
  [string]   $CsvPath = ''
)
 
function Write-Info($msg) { Write-Host "[INFO] $msg" -ForegroundColor Cyan }
function Write-Warn($msg) { Write-Host "[WARN] $msg" -ForegroundColor Yellow }
function Write-Err ($msg) { Write-Host "[ERR ] $msg" -ForegroundColor Red }
 
function Test-ArgAvailable {
  try {
    $mod = Get-Module -ListAvailable -Name Az.ResourceGraph
    if (-not $mod) { return $false }
    Import-Module Az.ResourceGraph -ErrorAction Stop
    return $true
  } catch { return $false }
}
 
function Invoke-ArgQuery {
  param(
    [Parameter(Mandatory)] [string] $Query,
    [Parameter(Mandatory)] [string[]] $SubscriptionIds
  )
  $all = @()
  try {
    $resp = Search-AzGraph -Query $Query -Subscription $SubscriptionIds -First 1000
    if ($resp -and $resp.Data) { $all += $resp.Data }
    $token = $resp.SkipToken
    while ($token) {
      $resp = Search-AzGraph -Query $Query -Subscription $SubscriptionIds -First 1000 -SkipToken $token
      if ($resp -and $resp.Data) { $all += $resp.Data }
      $token = $resp.SkipToken
    }
  } catch {
    Write-Warn ("ARG query error: {0}" -f $_.Exception.Message)
  }
  return $all
}
 
# 0) Output path
if ([string]::IsNullOrWhiteSpace($CsvPath)) {
  $CsvPath = "C:\Temp\VMs_since_$($StartDate.ToString('yyyyMMdd')).csv"
}
$dir = Split-Path -Path $CsvPath -Parent
if (-not (Test-Path $dir)) { New-Item -Path $dir -ItemType Directory -Force | Out-Null }
 
Write-Info "TenantId: $TenantId"
Write-Info ("StartDate: {0}" -f $StartDate.ToString('u'))
Write-Info "CSV: $CsvPath"
 
# 1) Login
try {
  Connect-AzAccount -TenantId $TenantId -WarningAction SilentlyContinue | Out-Null
  Write-Info "Login successful."
} catch {
  Write-Err ("Login failed: {0}" -f $_.Exception.Message)
  exit 1
}
 
# 2) Subscriptions
try {
  $subsObj = Get-AzSubscription -TenantId $TenantId
} catch {
  Write-Err ("Cannot read subscriptions: {0}" -f $_.Exception.Message)
  exit 1
}
 
if ($IncludeSubscriptions.Count -gt 0) {
  $subsObj = $subsObj | Where-Object { ($IncludeSubscriptions -contains $_.Id) -or ($IncludeSubscriptions -contains $_.Name) }
}
if ($ExcludeSubscriptions.Count -gt 0) {
  $subsObj = $subsObj | Where-Object { -not ($ExcludeSubscriptions -contains $_.Id -or $ExcludeSubscriptions -contains $_.Name) }
}
 
if (-not $subsObj -or $subsObj.Count -eq 0) {
  Write-Warn "No subscriptions remain after filtering. Exiting."
  exit 0
}
 
$subIds = $subsObj | Select-Object -ExpandProperty Id
Write-Info ("Processing {0} subscription(s)." -f $subIds.Count)
 
# 3) ARG primary path
$argAvailable = Test-ArgAvailable
$argResults = @()
 
if ($argAvailable) {
  $startIso = $StartDate.ToString("yyyy-MM-ddTHH:mm:ssZ")
  $queryResources = @"
resources
| where type =~ 'microsoft.compute/virtualMachines'
| extend timeCreated = todatetime(properties['timeCreated']), machineType = tostring(properties['hardwareProfile']['vmSize'])
| where isnotempty(timeCreated) and timeCreated >= datetime($startIso)
| project name, subscriptionId, resourceGroup, location, timeCreated, machineType
"@
  Write-Info "ARG available. Running resources/timeCreated + machineType with pagination..."
  $argResults = Invoke-ArgQuery -Query $queryResources -SubscriptionIds $subIds
  Write-Info ("ARG returned {0} rows with timeCreated >= {1}" -f ($argResults.Count), $startIso)
} else {
  Write-Warn "Az.ResourceGraph not available. Using Activity Logs fallback."
}
 
# 4) Fallback via Activity Logs
$finalRows = @()
 
if ($argResults -and $argResults.Count -gt 0) {
  $finalRows = $argResults | ForEach-Object {
    [PSCustomObject]@{
      Name           = $_.name
      SubscriptionId = $_.subscriptionId
      ResourceGroup  = $_.resourceGroup
      Location       = $_.location
      CreatedTime    = [datetime]$_.timeCreated
      MachineType    = $_.machineType
      Source         = 'ARG'
    }
  }
} else {
  Write-Warn "ARG returned no usable CreatedTime data. Switching to Activity Logs (~90 days)."
  $allEvents = @()
 
  foreach ($sub in $subsObj) {
    try {
      Set-AzContext -SubscriptionId $sub.Id -Tenant $TenantId | Out-Null
    } catch {
      Write-Warn ("Set-AzContext failed for {0}: {1}" -f $sub.Name, $_.Exception.Message)
      continue
    }
 
    Write-Info ("Reading Activity Logs for subscription: {0} ..." -f $sub.Name)
    try {
      $ops = Get-AzActivityLog -StartTime $StartDate -EndTime (Get-Date) -WarningAction SilentlyContinue |
        Where-Object {
          $_.ResultType -eq 'Success' -and
          $_.EventTimestamp -ge $StartDate -and
          ($_.OperationNameValue -like 'Microsoft.Compute/virtualMachines/*')
        }
 
      foreach ($op in $ops) {
        $rid = $op.ResourceId
        if ([string]::IsNullOrWhiteSpace($rid)) { continue }
 
        # /subscriptions/{id}/resourceGroups/{rg}/providers/Microsoft.Compute/virtualMachines/{vm}
        $parts = $rid -split '/'
        $subId = if ($parts.Length -ge 3) { $parts[2] } else { $sub.Id }
        $rg    = if ($parts.Length -ge 5) { $parts[4] } else { $op.ResourceGroupName }
        $vm    = if ($parts.Length -ge 9) { $parts[8] } else { $null }
        if (-not $vm) { continue }
 
        $row = [PSCustomObject]@{
          Name           = $vm
          SubscriptionId = $subId
          ResourceGroup  = $rg
          Location       = $op.ResourceGroupName
          CreatedTime    = $op.EventTimestamp
          Source         = 'ActivityLog'
        }
        $allEvents += $row
      }
    } catch {
      Write-Warn ("Reading Activity Logs failed for {0}: {1}" -f $sub.Name, $_.Exception.Message)
    }
  }
 
  # earliest event per VM
  $allEvents = $allEvents |
    Group-Object -Property SubscriptionId, ResourceGroup, Name |
    ForEach-Object { $_.Group | Sort-Object CreatedTime | Select-Object -First 1 }
 
  # Enrich Location + MachineType via ARG (if available)
  if ($argAvailable -and $allEvents.Count -gt 0) {
    Write-Info "ARG enrichment for Location + MachineType..."
    $queryAllVmMeta = @"
resources
| where type =~ 'microsoft.compute/virtualMachines'
| extend machineType = tostring(properties['hardwareProfile']['vmSize'])
| project name, subscriptionId, resourceGroup, location, machineType
"@
    $vmMeta = Invoke-ArgQuery -Query $queryAllVmMeta -SubscriptionIds $subIds
 
    $index = @{}
    foreach ($m in $vmMeta) {
      $key = ("{0}|{1}|{2}" -f $m.subscriptionId.ToLower(), $m.resourceGroup.ToLower(), $m.name.ToLower())
      if (-not $index.ContainsKey($key)) {
        $index[$key] = @{
          location    = $m.location
          machineType = $m.machineType
        }
      }
    }
 
    foreach ($e in $allEvents) {
      $key = ("{0}|{1}|{2}" -f $e.SubscriptionId.ToLower(), $e.ResourceGroup.ToLower(), $e.Name.ToLower())
      if ($index.ContainsKey($key)) {
        $e.Location = $index[$key].location
        $mtVal = $index[$key].machineType
        if ($mtVal) { $e | Add-Member -NotePropertyName MachineType -NotePropertyValue $mtVal -Force }
      }
    }
  }
 
  # Build final objects (no ternary operator; use local variable)
  $finalRows = $allEvents | ForEach-Object {
    $mt = $null
    if ($_.PSObject.Properties['MachineType']) { $mt = $_.MachineType }
    [PSCustomObject]@{
      Name           = $_.Name
      SubscriptionId = $_.SubscriptionId
      ResourceGroup  = $_.ResourceGroup
      Location       = $_.Location
      CreatedTime    = $_.CreatedTime
      MachineType    = $mt
      Source         = $_.Source
    }
  }
}
 
# 5) Export
$finalRows | Sort-Object CreatedTime | Export-Csv -Path $CsvPath -NoTypeInformation -Encoding UTF8
Write-Host ""
Write-Info ("Done. Exported to {0}. Row count: {1}" -f $CsvPath, ($finalRows.Count))