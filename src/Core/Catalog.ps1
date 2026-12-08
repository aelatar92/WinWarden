<#
    Core/Catalog.ps1 : loads, validates and queries the declarative catalog.

    Catalog files (Catalog/tweaks/*.json) look like:
    {
      "Category": "Privacy", "Title": "Privacy & Telemetry", "Icon": "", "Order": 10,
      "Items": [ { "Id": "...", "Kind": "Tweak|Repair|Tool", "Risk": "Safe|Moderate|Advanced", ... } ]
    }
#>

$script:WinWardenKinds = @('Tweak', 'Repair', 'Tool')
$script:WinWardenRisks = @('Safe', 'Moderate', 'Advanced')
# Values Get-WinWardenUnsupportedReason (Common.ps1) understands; anything else would be silently ignored.
$script:WinWardenRequirements = @('Laptop', 'Desktop', 'NPU', 'Win11', 'Win10', 'Enterprise', 'NotHome', 'Firefox', 'Chrome', 'Brave', 'WiFi', 'Defender', 'Unmanaged', 'AdapterPowerOption')
$script:WinWardenActionTypes = @('Registry', 'Service', 'Task', 'Feature', 'FirewallRule', 'FirewallGroup', 'Dns', 'Exec', 'AppxRemove', 'File', 'FirewallRuleState')
$script:WinWardenCatalog = $null

function Get-WinWardenCatalogHash {
    <#
        SHA-256 over every catalog resource, in a stable order. The build stamps it into WinWarden.ps1 and
        Preflight compares the two: this catches a damaged or partly edited file, not a deliberate change
        (whoever edits the catalog can edit the stamped value too). It is not a signature.
    #>
    $sha = [Security.Cryptography.SHA256]::Create()
    $sb = New-Object Text.StringBuilder
    foreach ($r in (Get-WinWardenResourceList -Prefix 'Catalog/tweaks/') + (Get-WinWardenResourceList -Prefix 'Catalog/lists/')) {
        $text = (Get-WinWardenResource -RelativePath $r) -replace "`r`n", "`n"
        [void]$sb.Append($r).Append("`n").Append($text)
    }
    $bytes = $sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($sb.ToString()))
    return ([BitConverter]::ToString($bytes) -replace '-', '')
}

function Test-WinWardenCatalogItem {
    <# Returns a list of validation problems for a single item (empty when valid). #>
    param([Parameter(Mandatory)]$Item, [string]$Source)
    $errs = New-Object System.Collections.Generic.List[string]
    $id = if ($Item.Id) { $Item.Id } else { '<no id>' }
    foreach ($f in 'Id', 'Title', 'Description', 'Kind', 'Risk') {
        if (-not $Item.$f) { $errs.Add("$Source/${id}: missing '$f'") }
    }
    if ($Item.Kind -and $Item.Kind -notin $script:WinWardenKinds) { $errs.Add("$Source/${id}: invalid Kind '$($Item.Kind)'") }
    if ($Item.Risk -and $Item.Risk -notin $script:WinWardenRisks) { $errs.Add("$Source/${id}: invalid Risk '$($Item.Risk)'") }
    foreach ($r in @($Item.Requires)) { if ($r -and $r -notin $script:WinWardenRequirements) { $errs.Add("$Source/${id}: unknown Requires '$r'") } }
    foreach ($b in 'MinBuild', 'MaxBuild') { if ($null -ne $Item.$b -and -not ([string]$Item.$b -match '^\d{5}$')) { $errs.Add("$Source/${id}: $b must be a Windows build number") } }
    # Every change the user can make must say what it costs (CLAUDE.md 7.5): Tweaks always, Repairs above Safe.
    $warn = @(@($Item.Warnings) | Where-Object { $_ -is [string] -and $_.Trim() })
    if (($Item.Kind -eq 'Tweak' -or ($Item.Kind -eq 'Repair' -and $Item.Risk -ne 'Safe')) -and $warn.Count -eq 0) { $errs.Add("$Source/${id}: needs at least one entry in Warnings") }
    if ($Item.Kind -eq 'Tweak') {
        if (-not $Item.Actions -or @($Item.Actions).Count -eq 0) { $errs.Add("$Source/${id}: a Tweak needs Actions") }
        foreach ($a in @($Item.Actions)) {
            if ($a.Type -notin $script:WinWardenActionTypes) { $errs.Add("$Source/${id}: unknown action type '$($a.Type)'"); continue }
            switch ($a.Type) {
                'Registry' {
                    if (-not $a.Path -or -not $a.Name) { $errs.Add("$Source/${id}: Registry action needs Path and Name") }
                    if (-not $a.Delete -and $null -eq $a.Value) { $errs.Add("$Source/${id}: Registry action needs Value or Delete") }
                    # Revert without a snapshot needs a fallback: policy values default to "not set"; every other
                    # value states its Windows default, or Keep when no default is safe (CLAUDE.md 7.2).
                    if ($a.Default) {
                        # Value may be 0, so it counts when present; Delete and Keep count only when true.
                        $k = @(@('Value', 'Delete', 'Keep') | Where-Object { if ($_ -eq 'Value') { $null -ne $a.Default.PSObject.Properties['Value'] } else { $a.Default.$_ -eq $true } })
                        if ($k.Count -ne 1) { $errs.Add("$Source/${id}: Registry Default of $($a.Name) needs exactly one of Value, Delete or Keep") }
                    } elseif ($a.Path -notmatch '\\Policies\\') { $errs.Add("$Source/${id}: Registry value $($a.Name) outside \Policies\ needs a Default") }
                }
                'Service' { if (-not $a.Name -or -not $a.StartupType) { $errs.Add("$Source/${id}: Service action needs Name and StartupType") } }
                'Task' { if (-not $a.TaskName -or -not $a.State) { $errs.Add("$Source/${id}: Task action needs TaskName and State") } }
                'Feature' { if (-not $a.FeatureName -or -not $a.State) { $errs.Add("$Source/${id}: Feature action needs FeatureName and State") } }
                'Exec' { if (-not $a.Apply -or -not $a.Revert) { $errs.Add("$Source/${id}: Exec action needs Apply and Revert") } }
                'File' { if (-not $a.Path -or $null -eq $a.Content) { $errs.Add("$Source/${id}: File action needs Path and Content") } }
            }
        }
    }
    elseif ($Item.Kind -in 'Repair', 'Tool') {
        if (-not $Item.Handler) { $errs.Add("$Source/${id}: $($Item.Kind) needs a Handler") }
    }
    return , $errs
}

function Import-WinWardenCatalog {
    <#
        Loads every catalog file, validates it and annotates each item with:
          Category, CategoryTitle, Supported (bool), UnsupportedReason, Reversible (bool)
        Throws when validation fails, so a broken catalog never reaches the engine.
    #>
    param([switch]$Force)
    if ($script:WinWardenCatalog -and -not $Force) { return $script:WinWardenCatalog }

    $categories = New-Object System.Collections.Generic.List[object]
    $items = New-Object System.Collections.Generic.List[object]
    $problems = New-Object System.Collections.Generic.List[string]
    $seen = @{}

    # Files are named '<order>-<name>.json'; load them in numeric order so items keep the category order.
    foreach ($res in (Get-WinWardenResourceList -Prefix 'Catalog/tweaks/' | Sort-Object { [int](([IO.Path]::GetFileName($_)) -replace '-.*$', '') })) {
        try { $doc = (Get-WinWardenResource -RelativePath $res) | ConvertFrom-Json }
        catch { $problems.Add("${res}: invalid JSON - $($_.Exception.Message)"); continue }
        $categories.Add([pscustomobject]@{ Category = $doc.Category; Title = $doc.Title; Icon = $doc.Icon; Order = [int]$doc.Order; Groups = @($doc.Groups) })
        foreach ($it in @($doc.Items)) {
            foreach ($p in (Test-WinWardenCatalogItem -Item $it -Source $res)) { $problems.Add($p) }
            if ($it.Id) {
                if ($seen.ContainsKey($it.Id)) { $problems.Add("${res}: duplicate Id '$($it.Id)' (also in $($seen[$it.Id]))") }
                $seen[$it.Id] = $res
            }
            $reason = Test-WinWardenBuildSupported -Item $it
            $reversible = $true
            if ($it.Kind -ne 'Tweak') { $reversible = $false }
            elseif (@($it.Actions | Where-Object { $_.Type -eq 'AppxRemove' }).Count -gt 0) { $reversible = $false }
            $it | Add-Member -NotePropertyName Category -NotePropertyValue $doc.Category -Force
            $it | Add-Member -NotePropertyName CategoryTitle -NotePropertyValue $doc.Title -Force
            $it | Add-Member -NotePropertyName Supported -NotePropertyValue ($null -eq $reason) -Force
            $it | Add-Member -NotePropertyName UnsupportedReason -NotePropertyValue $reason -Force
            $it | Add-Member -NotePropertyName Reversible -NotePropertyValue $reversible -Force
            if (-not $it.PSObject.Properties['Group']) { $it | Add-Member -NotePropertyName Group -NotePropertyValue 'General' -Force }
            $items.Add($it)
        }
    }
    if ($problems.Count -gt 0) {
        throw ("Catalog validation failed:`n - " + ($problems -join "`n - "))
    }

    $profiles = @()
    try { $profiles = @((Get-WinWardenResource -RelativePath 'Catalog/lists/profiles.json' | ConvertFrom-Json).Profiles) }
    catch { Write-WinWardenLog -Component 'Catalog' -Level WARN -Message "Profiles could not be loaded (profiles.json): $($_.Exception.Message). Only individual items can be selected." }

    $script:WinWardenCatalog = [pscustomobject]@{
        Categories = @($categories.ToArray() | Sort-Object Order)
        Items      = $items.ToArray()
        ById       = @{}
        Profiles   = $profiles
    }
    foreach ($i in $items) { $script:WinWardenCatalog.ById[$i.Id] = $i }
    return $script:WinWardenCatalog
}

function Get-WinWardenItem {
    <# Query helper: by id list, category, kind, risk. Unknown ids throw. #>
    param([string[]]$Id, [string]$Category, [string]$Kind, [string]$Group, [switch]$SupportedOnly)
    $cat = Import-WinWardenCatalog
    if ($Id) {
        $out = foreach ($i in $Id) {
            if (-not $cat.ById.ContainsKey($i)) { throw (New-WinWardenUsageError "Unknown catalog id: $i (see -List)") }
            $cat.ById[$i]
        }
        return @($out)
    }
    $q = $cat.Items
    if ($Category) { $q = $q | Where-Object { $_.Category -eq $Category } }
    if ($Kind) { $q = $q | Where-Object { $_.Kind -eq $Kind } }
    if ($Group) { $q = $q | Where-Object { $_.Group -eq $Group } }
    if ($SupportedOnly) { $q = $q | Where-Object { $_.Supported } }
    return @($q)
}

function Resolve-WinWardenProfile {
    <#
        Turns a profile name into a list of tweak ids.
        Profile fields: IncludeRecommended (bool), MaxRisk, Categories[], Add[], Remove[].
    #>
    param([Parameter(Mandatory)][string]$Name)
    $cat = Import-WinWardenCatalog
    $p = $cat.Profiles | Where-Object { $_.Name -eq $Name } | Select-Object -First 1
    if (-not $p) { throw (New-WinWardenUsageError "Unknown profile '$Name'. Available: $(($cat.Profiles.Name) -join ', ')") }
    $maxRisk = [array]::IndexOf($script:WinWardenRisks, $(if ($p.MaxRisk) { $p.MaxRisk } else { 'Safe' }))
    $ids = New-Object System.Collections.Generic.List[string]
    foreach ($i in $cat.Items) {
        if ($i.Kind -ne 'Tweak' -or -not $i.Supported) { continue }
        if ($p.Categories -and $i.Category -notin @($p.Categories)) { continue }
        if ([array]::IndexOf($script:WinWardenRisks, $i.Risk) -gt $maxRisk) { continue }
        if ($p.IncludeRecommended -and $i.Recommended) { $ids.Add($i.Id) }
    }
    foreach ($a in @($p.Add)) { if ($a -and $cat.ById.ContainsKey($a) -and $cat.ById[$a].Supported -and -not $ids.Contains($a)) { $ids.Add($a) } }
    foreach ($r in @($p.Remove)) { if ($r) { [void]$ids.Remove($r) } }
    return @($ids)
}

function Export-WinWardenConfig {
    <# Saves a selection to a portable JSON config file. #>
    param([Parameter(Mandatory)][string[]]$Id, [Parameter(Mandatory)][string]$Path, [hashtable]$Options = @{})
    $cfg = [ordered]@{
        WinWarden   = $script:WinWardenVersion
        Created = (Get-Date).ToString('o')
        Items   = @($Id)
        Options = $Options
    }
    Save-WinWardenJson -InputObject $cfg -Path $Path
    Write-WinWardenLog -Component 'Config' -Level OK -Message "Configuration exported to $Path ($(@($Id).Count) items)."
}

function Import-WinWardenConfig {
    <# Reads a config file; returns @{ Items = ids; Options = hashtable; Skipped = unknown ids }. #>
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw (New-WinWardenUsageError "Config file not found: $Path") }
    try { $cfg = Read-WinWardenJson -Path $Path }
    catch { throw (New-WinWardenUsageError "Config file is not valid JSON: $Path ($($_.Exception.Message.Trim()))") }
    if (-not $cfg.Items) { throw (New-WinWardenUsageError "Config file has no 'Items' list: $Path") }
    $cat = Import-WinWardenCatalog
    $ok = @(); $skipped = @()
    foreach ($i in @($cfg.Items)) { if ($cat.ById.ContainsKey($i)) { $ok += $i } else { $skipped += $i } }
    if ($skipped) { Write-WinWardenLog -Component 'Config' -Level WARN -Message "Config lists ids this version does not know: $($skipped -join ', ')" }
    $opts = @{}
    if ($cfg.Options) { foreach ($p in $cfg.Options.PSObject.Properties) { $opts[$p.Name] = $p.Value } }
    return @{ Items = $ok; Options = $opts; Skipped = $skipped }
}
