
<# 
.SYNOPSIS
  Listet alle Azure-VMs auf, die seit einem Stichtag erstellt wurden, über alle Subscriptions in einem Tenant.
  Primär über Azure Resource Graph (ARG, Tabelle: resources, Feld: properties['timeCreated']),
  mit Fallback auf Activity Logs (Create/Write-Operationen, ~90 Tage Historie).

.PARAMETER TenantId
  Ziel-Tenant (GUID).

.PARAMETER StartDate
  Stichtag; VMs mit CreatedTime >= StartDate werden ausgegeben. Default: 2025-10-27.

.PARAMETER IncludeSubscriptions
  Optional: Liste von Subscription-IDs ODER -Namen, die aufgenommen werden sollen (Whitelist).
  Wenn leer, werden ALLE Subscriptions des Tenants berücksichtigt.

.PARAMETER ExcludeSubscriptions
  Optional: Liste von Subscription-IDs ODER -Namen, die ausgeschlossen werden sollen (Blacklist).

.PARAMETER CsvPath
  Optional: Ausgabepfad der CSV. Wenn leer, wird "C:\Temp\VMs_since_yyyyMMdd.csv" genutzt.

.NOTES
  Erfordert: Az.Accounts, Az.Resources; für ARG-Pfad zusätzlich Az.ResourceGraph.
  Activity Logs decken typischerweise nur ~90 Tage ab.
#>

param(
  [string]   $TenantId = '0e560cfc-3cc9-4cb9-ab5b-acaf8aaeed4d',
  [datetime] $StartDate = [datetime]'2025-10-27',
  [string[]] $IncludeSubscriptions = @(),   # akzeptiert Namen oder IDs
  [string[]] $ExcludeSubscriptions = @(),
  [string]   $CsvPath = ''
)

# ---------------------------
# Helper: sicheres Schreiben
function Write-Info($msg) { Write-Host "[INFO] $msg" -ForegroundColor Cyan }
function Write-Warn($msg) { Write-Host "[WARN] $msg" -ForegroundColor Yellow }
function Write-Err ($msg) { Write-Host "[ERR ] $msg" -ForegroundColor Red }

# ---------------------------
# Helper: Prüfe & lade Az.ResourceGraph
function Test-ArgAvailable {
  try {
    $mod = Get-Module -ListAvailable -Name Az.ResourceGraph
    if (-not $mod) { return $false }
    Import-Module Az.ResourceGraph -ErrorAction Stop
    return $true
  }
  catch {
    return $false
  }
}

# ---------------------------
# Helper: Resource Graph Query mit Pagination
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
  }
  catch {
    Write-Warn "ARG-Query hat einen Fehler gemeldet: $($_.Exception.Message)"
  }
  return $all
}

# ---------------------------
# 0) Zielpfad festlegen
if ([string]::IsNullOrWhiteSpace($CsvPath)) {
  $CsvPath = "C:\Temp\VMs_since_$($StartDate.ToString('yyyyMMdd')).csv"
}
# Temp-Ordner sicherstellen
$dir = Split-Path -Path $CsvPath -Parent
if (-not (Test-Path $dir)) { New-Item -Path $dir -ItemType Directory -Force | Out-Null }

Write-Info "TenantId: $TenantId"
Write-Info "StartDate: $($StartDate.ToString('u'))"
Write-Info "CSV: $CsvPath"

# ---------------------------
# 1) Anmelden im Ziel-Tenant
try {
  Connect-AzAccount -TenantId $TenantId -WarningAction SilentlyContinue | Out-Null
  Write-Info "Erfolgreich am Tenant angemeldet."
}
catch {
  Write-Err "Anmeldung fehlgeschlagen: $($_.Exception.Message)"
  exit 1
}

# ---------------------------
# 2) Subscriptions holen & filtern
try {
  $subsObj = Get-AzSubscription -TenantId $TenantId
}
catch {
  Write-Err "Konnte Subscriptions nicht lesen: $($_.Exception.Message)"
  exit 1
}

if ($IncludeSubscriptions.Count -gt 0) {
  $subsObj = $subsObj | Where-Object { ($IncludeSubscriptions -contains $_.Id) -or ($IncludeSubscriptions -contains $_.Name) }
}
if ($ExcludeSubscriptions.Count -gt 0) {
  $subsObj = $subsObj | Where-Object { -not ($ExcludeSubscriptions -contains $_.Id -or $ExcludeSubscriptions -contains $_.Name) }
}

if (-not $subsObj -or $subsObj.Count -eq 0) {
  Write-Warn "Keine Subscriptions nach Filterung vorhanden. Beende."
  exit 0
}

$subIds = $subsObj | Select-Object -ExpandProperty Id
Write-Info ("Verarbeite {0} Subscription(s)." -f $subIds.Count)

# ---------------------------
# 3) Primärpfad: Azure Resource Graph (resources -> properties['timeCreated'])
$argAvailable = Test-ArgAvailable
$argResults = @()

if ($argAvailable) {
  $startIso = $StartDate.ToString("yyyy-MM-ddTHH:mm:ssZ")
  $queryResources = @"
resources
| where type =~ 'microsoft.compute/virtualMachines'
| extend timeCreated = todatetime(properties['timeCreated'])
| where isnotempty(timeCreated) and timeCreated >= datetime($startIso)
| project name, subscriptionId, resourceGroup, location, timeCreated
"@
  Write-Info "ARG verfügbar. Starte Abfrage (resources/timeCreated) mit Pagination…"
  $argResults = Invoke-ArgQuery -Query $queryResources -SubscriptionIds $subIds
  Write-Info ("ARG lieferte {0} Treffer mit timeCreated >= {1}" -f ($argResults.Count), $startIso)
}
else {
  Write-Warn "Az.ResourceGraph ist nicht vorhanden. Überspringe ARG und nutze Activity Logs."
}

# ---------------------------
# 4) Fallback: Activity Logs (nur wenn ARG keine Daten liefert)
$finalRows = @()

if ($argResults -and $argResults.Count -gt 0) {
  # In CSV-Objekte transformieren
  $finalRows = $argResults | ForEach-Object {
    [PSCustomObject]@{
      Name           = $_.name
      SubscriptionId = $_.subscriptionId
      ResourceGroup  = $_.resourceGroup
      Location       = $_.location
      CreatedTime    = [datetime]$_.timeCreated
      Source         = 'ARG'
    }
  }
}
else {
  Write-Warn "ARG liefert keine verwertbaren CreatedTime-Daten. Schalte auf Activity Logs um… (Zeitraum ~90 Tage)"
  $allEvents = @()

  foreach ($sub in $subsObj) {
    try {
      Set-AzContext -SubscriptionId $sub.Id -Tenant $TenantId | Out-Null
    }
    catch {
      Write-Warn "Set-AzContext für $($sub.Name) fehlgeschlagen: $($_.Exception.Message)"
      continue
    }

    Write-Info "Lese Activity Logs für Subscription: $($sub.Name)…"
    try {
      # Filter auf erfolgreiche VM-Create/Write-Operationen im Zeitfenster
      $ops = Get-AzActivityLog -StartTime $StartDate -EndTime (Get-Date) -WarningAction SilentlyContinue |
        Where-Object {
          $_.ResultType -eq 'Success' -and
          $_.EventTimestamp -ge $StartDate -and
          ($_.OperationNameValue -like 'Microsoft.Compute/virtualMachines/*')
        }

      foreach ($op in $ops) {
        $rid = $op.ResourceId
        if ([string]::IsNullOrWhiteSpace($rid)) { continue }

        # Resource ID parsen: /subscriptions/{id}/resourceGroups/{rg}/providers/Microsoft.Compute/virtualMachines/{vm}
        $parts = $rid -split '/'
        # sichere Indizes:
        $subId = if ($parts.Length -ge 3) { $parts[2] } else { $sub.Id }
        $rg    = if ($parts.Length -ge 5) { $parts[4] } else { $op.ResourceGroupName }
        $vm    = if ($parts.Length -ge 9) { $parts[8] } else { $null }
        if (-not $vm) { continue }

        $allEvents += [PSCustomObject]@{
          Name           = $vm
          SubscriptionId = $subId
          ResourceGroup  = $rg
          Location       = $op.ResourceGroupName  # Platzhalter: echte Location ermitteln wir gleich (falls möglich)
          CreatedTime    = $op.EventTimestamp
          Source         = 'ActivityLog'
          ResourceId     = $rid
        }
      }
    }
    catch {
      Write-Warn "Activity Logs für $($sub.Name) konnten nicht vollständig gelesen werden: $($_.Exception.Message)"
    }
  }

  # Duplikate konsolidieren (gleiche VM über mehrere Write-Events) -> frühestes Event pro VM/Subscription/RG
  $allEvents = $allEvents |
    Group-Object -Property SubscriptionId, ResourceGroup, Name |
    ForEach-Object {
      $_.Group | Sort-Object CreatedTime | Select-Object -First 1
    }

  # Optionales Enrichment der Location via ARG (falls ARG verfügbar)
  if ($argAvailable -and $allEvents.Count -gt 0) {
    Write-Info "Anreicherung der Location für ActivityLog-Ergebnisse via ARG…"
    $queryAllVmMeta = @"
resources
| where type =~ 'microsoft.compute/virtualMachines'
| project name, subscriptionId, resourceGroup, location
"@
    $vmMeta = Invoke-ArgQuery -Query $queryAllVmMeta -SubscriptionIds $subIds

    # Hashtable für schnellen Lookup
    $index = @{}
    foreach ($m in $vmMeta) {
      $key = ("{0}|{1}|{2}" -f $m.subscriptionId.ToLower(), $m.resourceGroup.ToLower(), $m.name.ToLower())
      if (-not $index.ContainsKey($key)) { $index[$key] = $m.location }
    }

    foreach ($e in $allEvents) {
      $key = ("{0}|{1}|{2}" -f $e.SubscriptionId.ToLower(), $e.ResourceGroup.ToLower(), $e.Name.ToLower())
      if ($index.ContainsKey($key)) { $e.Location = $index[$key] }
    }
  }

  $finalRows = $allEvents | Select-Object Name, SubscriptionId, ResourceGroup, Location, CreatedTime, Source
}

# ---------------------------
# 5) Export
$finalRows | Sort-Object CreatedTime | Export-Csv -Path $CsvPath -NoTypeInformation -Encoding UTF8
Write-Host ""
Write-Info ("Fertig. Exportiert nach {0}. Anzahl Datensätze: {1}" -f $CsvPath, ($finalRows.Count))
# ---------------------------
