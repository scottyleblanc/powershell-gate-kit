#Requires -Version 7.6
<#
.SYNOPSIS
    Helpers shared by Invoke-Gate.ps1 and the other scripts in Scripts\.

.DESCRIPTION
    Reads and checks gate.config.psd1 (rules CF-001 to CF-005), resolves the paths it
    names, runs PSScriptAnalyzer with the kit's settings and rules, reads the analyzer
    baseline (AN-001), matches changed paths against config paths, works out the next
    release version (VR-003), and builds the agent instruction file (AG-001).

.NOTES
    **Invocation:** lib helper — dot-sourced by the scripts in Scripts\. Defines
    functions only; running it does nothing else.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# The config keys and their defaults. A key missing from a repository's config takes
# the default; a key not listed here fails CF-003.
$script:GateConfigDefault = [ordered]@{
    SchemaVersion   = 1
    Checks          = [ordered]@{ Review = $true; Version = $false; Unit = $false; Evidence = $false; Package = $false; Instructions = $false; Files = $false }
    Analyzer        = [ordered]@{ Paths = @(); Exclude = @('*.Tests.ps1'); ExcludeRules = @(); ExcludeRulesByPath = @{}; Baseline = '' }
    StaticTests     = ''
    Gitleaks        = ''
    GitleaksIgnore  = ''
    MessagePatterns = ''
    CommitEmails    = @()
    Permissions     = ''
    Review          = [ordered]@{ Record = 'Review/LastReview.json'; Exempt = @() }
    Version         = [ordered]@{ Manifest = ''; Changelog = ''; NotesFiles = @(); TagPrefix = 'v'; PackageInputs = @(); FromCommits = $false; Unreleased = $false }
    Unit            = [ordered]@{ Script = '' }
    Evidence        = [ordered]@{ Script = ''; Record = 'Evidence/LastRun.json'; Paths = @() }
    Package         = [ordered]@{ Manifest = ''; Build = '' }
    Instructions    = [ordered]@{ Output = 'AGENTS.md'; Title = 'Agent instructions'; Sources = @() }
    Files           = [ordered]@{ Exclude = @() }
    Quick           = @('GK03')
}

# The checks -Quick may skip. The config, tool, secret and permission checks always run.
$script:GateQuickAllowed = @('GK03', 'GK04', 'GK09', 'GK14', 'GK15')

function Get-GateRepoRoot {
    <#
    .SYNOPSIS
        Returns the root of the git checkout that holds a folder.
    .DESCRIPTION
        Asks git for the top level of the working tree that holds the folder.
    .PARAMETER Path
        A folder inside the checkout.
    .EXAMPLE
        $repoRoot = Get-GateRepoRoot -Path (Get-Location).Path
    .OUTPUTS
        System.String. The root, as a full path. Throws when the folder is not in a
        git checkout.
    .NOTES
        Needs git on the PATH (GK02 checks for it).
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$Path
    )

    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'

    $root = @(& git -C $Path rev-parse --show-toplevel 2>$null) | Select-Object -First 1
    if ($LASTEXITCODE -ne 0 -or -not $root) { throw "[Get-GateRepoRoot] '$Path' is not inside a git checkout." }
    [System.IO.Path]::GetFullPath($root)
}

function Resolve-GatePath {
    <#
    .SYNOPSIS
        Turns a config path into a full path under the repository root (rule CF-004).
    .DESCRIPTION
        Rejects an absolute path, a drive letter, a '\' separator and a '..' segment,
        then joins the '/' separated segments under the root.
    .PARAMETER RepoRoot
        The repository root.
    .PARAMETER RelativePath
        A path from gate.config.psd1: relative, '/' separated, with no '..' segment.
    .EXAMPLE
        $baseline = Resolve-GatePath -RepoRoot $repoRoot -RelativePath 'Gate/analyzer-baseline.psd1'
    .OUTPUTS
        System.String. The full path. Throws when the path is absolute or leaves the
        repository.
    .NOTES
        Does not check that the path exists; Import-GateConfig does that where a rule
        needs it.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$RepoRoot,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$RelativePath
    )

    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'

    if ([System.IO.Path]::IsPathRooted($RelativePath) -or $RelativePath -match '^[A-Za-z]:' -or $RelativePath.Contains('\')) {
        throw "[Resolve-GatePath] '$RelativePath' must be relative to the repository root and use / separators (CF-004)."
    }
    $parts = @($RelativePath.Split('/') | Where-Object { $PSItem -and $PSItem -ne '.' })
    if ($parts -contains '..' -or $parts.Count -eq 0) {
        throw "[Resolve-GatePath] '$RelativePath' must name a path inside the repository (CF-004)."
    }
    if ($parts.Count -eq 1) { return Join-Path -Path $RepoRoot -ChildPath $parts[0] }
    Join-Path -Path $RepoRoot -ChildPath $parts[0] -AdditionalChildPath $parts[1..($parts.Count - 1)]
}

function Import-GateConfig {
    <#
    .SYNOPSIS
        Reads gate.config.psd1 from the repository root, or from Gate/ under it, and
        checks it (rules CF-001 to CF-005).
    .DESCRIPTION
        Reads the copy at the root, else the one at Gate/gate.config.psd1 (DEC-018).
        Starts from the defaults, overlays the keys the file sets, and lists every
        problem found: no copy or a copy in both places, an unreadable file, an unknown
        key, a value of the wrong shape, and a path that is absolute, leaves the
        repository or does not exist. Paths in the file are relative to the repository
        root wherever the file sits. A copy in Gate/ moves the default review and
        evidence records to Gate/Review/LastReview.json and Gate/Evidence/LastRun.json;
        a Record the file sets still wins.
    .PARAMETER RepoRoot
        The repository root.
    .EXAMPLE
        $read = Import-GateConfig -RepoRoot $repoRoot
        if ($read.Problems.Count -gt 0) { $read.Problems }
    .OUTPUTS
        PSCustomObject with Config (an ordered hashtable with every default filled in)
        and Problems (a string array; empty when the config is valid).
    .NOTES
        Reads the file with Import-PowerShellDataFile, so no code in it runs.
    #>
    [CmdletBinding()]
    [OutputType([PSCustomObject])]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$RepoRoot
    )

    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'

    $problems = [System.Collections.Generic.List[string]]::new()
    $config   = [ordered]@{}
    foreach ($key in $script:GateConfigDefault.Keys) {
        $value = $script:GateConfigDefault[$key]
        $config[$key] = if ($value -is [System.Collections.IDictionary]) { [ordered]@{} + $value } else { $value }
    }

    $atRoot = Join-Path -Path $RepoRoot -ChildPath 'gate.config.psd1'
    $inGate = Join-Path -Path $RepoRoot -ChildPath 'Gate' -AdditionalChildPath 'gate.config.psd1'
    $found  = @($atRoot, $inGate | Where-Object { Test-Path -LiteralPath $PSItem -PathType Leaf })
    if ($found.Count -eq 0) {
        $problems.Add('gate.config.psd1 is not at the repository root or in Gate/ (CF-001)')
        return [PSCustomObject]@{ Config = $config; Problems = @($problems) }
    }
    if ($found.Count -gt 1) {
        $problems.Add('gate.config.psd1 is both at the repository root and in Gate/; keep one (CF-001)')
        return [PSCustomObject]@{ Config = $config; Problems = @($problems) }
    }
    $file = $found[0]

    # see Docs/decisions.md DEC-023
    if ($file -eq $inGate) {
        $config.Review.Record   = 'Gate/Review/LastReview.json'
        $config.Evidence.Record = 'Gate/Evidence/LastRun.json'
    }

    # Import-PowerShellDataFile accepts only data: no command or expression runs.
    $read = $null
    try {
        $read = Import-PowerShellDataFile -LiteralPath $file
    }
    catch {
        $problems.Add("gate.config.psd1 is not a valid data file: $($PSItem.Exception.Message) (CF-001)")
        return [PSCustomObject]@{ Config = $config; Problems = @($problems) }
    }

    foreach ($key in $read.Keys) {
        if (-not $config.Contains($key)) {
            $problems.Add("gate.config.psd1: unknown key '$key' (CF-003)")
            continue
        }
        $default = $script:GateConfigDefault[$key]
        if ($default -is [System.Collections.IDictionary]) {
            if ($read[$key] -isnot [System.Collections.IDictionary]) {
                $problems.Add("gate.config.psd1: '$key' must be a hashtable (CF-003)")
                continue
            }
            foreach ($inner in $read[$key].Keys) {
                if (-not $default.Contains($inner)) { $problems.Add("gate.config.psd1: unknown key '$key.$inner' (CF-003)") }
                else { $config[$key][$inner] = $read[$key][$inner] }
            }
        }
        else {
            $config[$key] = $read[$key]
        }
    }

    if ($config.SchemaVersion -ne 1) { $problems.Add("gate.config.psd1: SchemaVersion must be 1 (CF-002)") }

    foreach ($name in @($config.Checks.Keys)) {
        if ($config.Checks[$name] -isnot [bool]) { $problems.Add("gate.config.psd1: Checks.$name must be `$true or `$false (CF-003)") }
    }

    # CommitEmails: regular expressions an author or committer address must match (CM-002).
    foreach ($pattern in @($config.CommitEmails)) {
        if ($pattern -isnot [string] -or -not $pattern) {
            $problems.Add('gate.config.psd1: CommitEmails must list non-empty strings (CF-003)')
            continue
        }
        try { $null = [regex]::new($pattern) }
        catch { $problems.Add("gate.config.psd1: CommitEmails entry '$pattern' is not a valid regular expression (CF-003)") }
    }

    foreach ($id in @($config.Quick)) {
        if ($id -notin $script:GateQuickAllowed) {
            $problems.Add("gate.config.psd1: Quick may list only $($script:GateQuickAllowed -join ', '); '$id' always runs (CF-003)")
        }
    }

    # Every path is relative and inside the repository (CF-004); a file the config names
    # must exist, except the review record, which a branch adds later.
    $mustExist = [System.Collections.Generic.List[object]]::new()
    foreach ($path in @($config.Analyzer.Paths)) { $mustExist.Add(@('Analyzer.Paths', $path, 'Container')) }

    # Analyzer.ExcludeRulesByPath maps a folder to the rule names not reported under it.
    $byPath = $config.Analyzer.ExcludeRulesByPath
    if ($byPath -isnot [System.Collections.IDictionary]) {
        $problems.Add("gate.config.psd1: 'Analyzer.ExcludeRulesByPath' must be a hashtable of folder = rule names (CF-003)")
        $config.Analyzer.ExcludeRulesByPath = @{}
    }
    else {
        foreach ($folder in @($byPath.Keys)) {
            $mustExist.Add(@('Analyzer.ExcludeRulesByPath', [string]$folder, 'Container'))
            $rules = @($byPath[$folder])
            if ($rules.Count -eq 0 -or @($rules | Where-Object { $PSItem -isnot [string] -or -not $PSItem }).Count -gt 0) {
                $problems.Add("gate.config.psd1: Analyzer.ExcludeRulesByPath '$folder' must list one or more rule names (CF-003)")
            }
        }
    }
    # The leading commas keep each triple whole: @() would flatten them otherwise.
    $optionalPaths = @(
        , @('Analyzer.Baseline', $config.Analyzer.Baseline, 'Leaf')
        , @('StaticTests', $config.StaticTests, 'Container')
        , @('Gitleaks', $config.Gitleaks, 'Leaf')
        , @('GitleaksIgnore', $config.GitleaksIgnore, 'Leaf')
        , @('MessagePatterns', $config.MessagePatterns, 'Leaf')
        , @('Permissions', $config.Permissions, 'Leaf')
    )
    foreach ($pair in $optionalPaths) {
        if ($pair[1]) { $mustExist.Add($pair) }
    }
    if ($config.Checks.Version) {
        $versionFiles = @(
            , @('Version.Manifest', $config.Version.Manifest, 'Leaf')
            , @('Version.Changelog', $config.Version.Changelog, 'Leaf')
        )
        foreach ($pair in $versionFiles) {
            if (-not $pair[1]) { $problems.Add("gate.config.psd1: Checks.Version is on, so $($pair[0]) must name a file (CF-005)") }
            else { $mustExist.Add($pair) }
        }
        foreach ($path in @($config.Version.NotesFiles)) { $mustExist.Add(@('Version.NotesFiles', $path, 'Leaf')) }
        if ($config.Version.TagPrefix -notmatch '^[A-Za-z0-9._-]*$') { $problems.Add('gate.config.psd1: Version.TagPrefix may hold only letters, digits, ., _ and - (CF-005)') }
        if ($config.Version.FromCommits -isnot [bool]) { $problems.Add('gate.config.psd1: Version.FromCommits must be $true or $false (CF-003)') }
        if ($config.Version.Unreleased -isnot [bool]) { $problems.Add('gate.config.psd1: Version.Unreleased must be $true or $false (CF-003)') }
        elseif ($config.Version.Unreleased -and $config.Version.FromCommits -eq $true) {
            $problems.Add('gate.config.psd1: Version.Unreleased and Version.FromCommits cannot both be on: one leaves a version under [Unreleased] until it is tagged, the other gives every release its heading as it merges (CF-003)')
        }
    }
    if ($config.Checks.Unit) {
        if (-not $config.Unit.Script) { $problems.Add('gate.config.psd1: Checks.Unit is on, so Unit.Script must name a script (CF-005)') }
        else { $mustExist.Add(@('Unit.Script', $config.Unit.Script, 'Leaf')) }
    }
    if ($config.Checks.Review -and -not $config.Review.Record) {
        $problems.Add('gate.config.psd1: Checks.Review is on, so Review.Record must name a file (CF-005)')
    }
    # The evidence record, like the review record, is added by a branch later.
    $resolveOnly = [System.Collections.Generic.List[string]]::new()
    if ($config.Checks.Evidence) {
        if (-not $config.Evidence.Script) { $problems.Add('gate.config.psd1: Checks.Evidence is on, so Evidence.Script must name a script (CF-005)') }
        else { $mustExist.Add(@('Evidence.Script', $config.Evidence.Script, 'Leaf')) }
        if (-not $config.Evidence.Record) { $problems.Add('gate.config.psd1: Checks.Evidence is on, so Evidence.Record must name a file (CF-005)') }
        else { $resolveOnly.Add([string]$config.Evidence.Record) }
        if (@($config.Evidence.Paths | Where-Object { $PSItem }).Count -eq 0) { $problems.Add('gate.config.psd1: Checks.Evidence is on, so Evidence.Paths must list one or more paths (CF-005)') }
        foreach ($path in @($config.Evidence.Paths)) { if ($path) { $resolveOnly.Add([string]$path) } }
    }
    if ($config.Checks.Package) {
        # A manifest that a build script writes need not exist until the build runs.
        if (-not $config.Package.Manifest) { $problems.Add('gate.config.psd1: Checks.Package is on, so Package.Manifest must name the module manifest (CF-005)') }
        elseif ($config.Package.Build) { $resolveOnly.Add([string]$config.Package.Manifest) }
        else { $mustExist.Add(@('Package.Manifest', $config.Package.Manifest, 'Leaf')) }
        if ($config.Package.Manifest -and -not ([string]$config.Package.Manifest).EndsWith('.psd1')) { $problems.Add('gate.config.psd1: Package.Manifest must name a .psd1 file (CF-005)') }
        if ($config.Package.Build) { $mustExist.Add(@('Package.Build', $config.Package.Build, 'Leaf')) }
    }
    if ($config.Checks.Instructions) {
        if (@($config.Instructions.Sources | Where-Object { $PSItem }).Count -eq 0) { $problems.Add('gate.config.psd1: Checks.Instructions is on, so Instructions.Sources must list one or more files (CF-005)') }
        foreach ($path in @($config.Instructions.Sources)) { $mustExist.Add(@('Instructions.Sources', $path, 'Leaf')) }
        if (-not $config.Instructions.Output) { $problems.Add('gate.config.psd1: Checks.Instructions is on, so Instructions.Output must name a file (CF-005)') }
        else { $resolveOnly.Add([string]$config.Instructions.Output) }
        if ($config.Instructions.Title -isnot [string] -or -not $config.Instructions.Title) { $problems.Add('gate.config.psd1: Instructions.Title must be a non-empty string (CF-005)') }
    }
    if ($config.Checks.Files) {
        foreach ($path in @($config.Files.Exclude)) { if ($path) { $resolveOnly.Add([string]$path) } }
    }

    foreach ($entry in $mustExist) {
        try {
            $full = Resolve-GatePath -RepoRoot $RepoRoot -RelativePath ([string]$entry[1])
            if (-not (Test-Path -LiteralPath $full -PathType $entry[2])) {
                $kind = if ($entry[2] -eq 'Leaf') { 'file' } else { 'folder' }
                $problems.Add("gate.config.psd1: $($entry[0]) names '$($entry[1])', which is not a $kind in the repository (CF-004)")
            }
        }
        catch {
            $problems.Add("gate.config.psd1: $($entry[0]): $($PSItem.Exception.Message -replace '^\[Resolve-GatePath\] ', '')")
        }
    }
    foreach ($path in @($config.Review.Exempt) + @($config.Review.Record) + @($config.Version.PackageInputs) + @($resolveOnly)) {
        if (-not $path) { continue }
        try { $null = Resolve-GatePath -RepoRoot $RepoRoot -RelativePath ([string]$path) }
        catch { $problems.Add("gate.config.psd1: $($PSItem.Exception.Message -replace '^\[Resolve-GatePath\] ', '')") }
    }

    [PSCustomObject]@{ Config = $config; Problems = @($problems) }
}

function Invoke-GateAnalyzer {
    <#
    .SYNOPSIS
        Runs PSScriptAnalyzer over the folders the config names, with the kit's
        settings and custom rules.
    .DESCRIPTION
        Analyzes every .ps1, .psm1 and .psd1 file under Analyzer.Paths except those
        matching Analyzer.Exclude. A finding from a rule that
        Analyzer.ExcludeRulesByPath lists for a folder is dropped for files under it.
    .PARAMETER RepoRoot
        The repository root.
    .PARAMETER KitRoot
        The kit's root folder (the parent of Scripts\).
    .PARAMETER Config
        The config returned by Import-GateConfig.
    .PARAMETER Path
        Repository-relative paths, '/' separated. When given, only the files under
        Analyzer.Paths that it names are analyzed (DEC-027); an empty list analyzes
        none. Omitted, every file is analyzed.
    .EXAMPLE
        $analysis = Invoke-GateAnalyzer -RepoRoot $repoRoot -KitRoot $kitRoot -Config $read.Config
    .EXAMPLE
        $analysis = Invoke-GateAnalyzer -RepoRoot $repoRoot -KitRoot $kitRoot -Config $config -Path $changed.Paths
    .OUTPUTS
        PSCustomObject with FileCount (the files analyzed), TotalCount (the files under
        Analyzer.Paths), Paths (the files analyzed, relative and '/' separated) and
        Findings; each finding has Path, Line, Rule and Message.
    .NOTES
        Tries a file again when PSScriptAnalyzer throws while it loads the custom
        rules, up to three times.
    #>
    [CmdletBinding()]
    [OutputType([PSCustomObject])]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$RepoRoot,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$KitRoot,

        [Parameter(Mandatory)]
        [ValidateNotNull()]
        [System.Collections.IDictionary]$Config,

        [Parameter()]
        [AllowEmptyCollection()]
        [string[]]$Path
    )

    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'

    $settingsFile = Join-Path -Path $KitRoot -ChildPath 'Analyzer' -AdditionalChildPath 'AnalyzerSettings.psd1'
    $kitSettings  = Import-PowerShellDataFile -LiteralPath $settingsFile
    $settings = @{
        Severity            = [string[]]$kitSettings.Severity
        IncludeDefaultRules = $true
        ExcludeRules        = [string[]]@(@($kitSettings.ExcludeRules) + @($Config.Analyzer.ExcludeRules) | Where-Object { $PSItem } | Select-Object -Unique)
        CustomRulePath      = [string](Join-Path -Path $KitRoot -ChildPath 'Analyzer' -AdditionalChildPath 'Rules', '*.psm1')
    }

    $folders = @($Config.Analyzer.Paths | ForEach-Object { Resolve-GatePath -RepoRoot $RepoRoot -RelativePath $PSItem })
    $files   = @()
    if ($folders.Count -gt 0) {
        $files = @(Get-ChildItem -LiteralPath $folders -Include '*.ps1', '*.psm1', '*.psd1' -Recurse -File | Where-Object {
                $name = $PSItem.Name
                @($Config.Analyzer.Exclude | Where-Object { $name -like $PSItem }).Count -eq 0
            } | Sort-Object -Property FullName -Unique)
    }
    $totalCount = $files.Count

    # DEC-027: with -Path, only the named files. Compared without case, as git and the
    # file system may spell a path differently on Windows.
    if ($PSBoundParameters.ContainsKey('Path')) {
        $wanted = [System.Collections.Generic.HashSet[string]]::new([string[]]@($Path | Where-Object { $PSItem }), [System.StringComparer]::OrdinalIgnoreCase)
        $files  = @($files | Where-Object { $wanted.Contains([System.IO.Path]::GetRelativePath($RepoRoot, $PSItem.FullName).Replace('\', '/')) })
    }
    $relativePaths = @($files | ForEach-Object { [System.IO.Path]::GetRelativePath($RepoRoot, $PSItem.FullName).Replace('\', '/') })

    # Folder prefixes ('scripts/') and the rules not reported under each. A prefix is
    # text compared with a relative path, not a path, so it is not built with Join-Path.
    $byPath = @(foreach ($folder in @($Config.Analyzer.ExcludeRulesByPath.Keys)) {
            [PSCustomObject]@{ Prefix = '{0}/' -f ([string]$folder).Trim('/'); Rules = [string[]]@($Config.Analyzer.ExcludeRulesByPath[$folder]) }
        })

    $findings = @(foreach ($file in $files) {
            # PSScriptAnalyzer 1.25.0 sometimes throws while it loads the custom rule
            # modules ("more than one dynamic module in each dynamic assembly", or a null
            # reference); the same file then passes on the next call. A throw is not a
            # finding, so the file is tried again, up to three times; a third throw
            # stops the analysis and the check fails.
            $records = $null
            for ($attempt = 1; $null -eq $records; $attempt++) {
                try {
                    $records = @(Invoke-ScriptAnalyzer -Path $file.FullName -Settings $settings)
                }
                catch {
                    if ($attempt -ge 3) {
                        $relativeFile = [System.IO.Path]::GetRelativePath($RepoRoot, $file.FullName).Replace('\', '/')
                        throw "[Invoke-GateAnalyzer] PSScriptAnalyzer failed 3 times on ${relativeFile}: $($PSItem.Exception.Message)"
                    }
                }
            }
            foreach ($record in $records) {
                $relative = [System.IO.Path]::GetRelativePath($RepoRoot, $record.ScriptPath).Replace('\', '/')
                $skip     = @($byPath | Where-Object { $relative.StartsWith($PSItem.Prefix, [System.StringComparison]::OrdinalIgnoreCase) -and $PSItem.Rules -contains $record.RuleName })
                if ($skip.Count -gt 0) { continue }
                [PSCustomObject]@{
                    Path    = $relative
                    Line    = $record.Line
                    Rule    = $record.RuleName
                    Message = $record.Message
                }
            }
        })

    [PSCustomObject]@{ FileCount = $files.Count; TotalCount = $totalCount; Paths = $relativePaths; Findings = $findings }
}

function Compare-AnalyzerBaseline {
    <#
    .SYNOPSIS
        Splits analyzer findings into those the baseline holds and new ones (rule
        AN-001).
    .DESCRIPTION
        The baseline counts findings per file and rule, so it survives line moves.
        Findings for a file and rule beyond the baseline's count are new; when a file
        and rule have more findings than the baseline allows, every finding of that
        pair is listed, because which one is new cannot be told apart.
    .PARAMETER Findings
        The findings from Invoke-GateAnalyzer.
    .PARAMETER BaselineFile
        The baseline file, or an empty string for none.
    .PARAMETER Scope
        The files that were analyzed, repository-relative and '/' separated. When
        given, baseline entries for other files are left out, so a file that was not
        analyzed is not reported as shrinkable (DEC-027). Omitted, every entry counts.
    .EXAMPLE
        $compared = Compare-AnalyzerBaseline -Findings $analysis.Findings -BaselineFile $baselinePath
    .EXAMPLE
        $compared = Compare-AnalyzerBaseline -Findings $analysis.Findings -BaselineFile $baselinePath -Scope $analysis.Paths
    .OUTPUTS
        PSCustomObject with New (findings that fail), Held (the count the baseline
        holds) and Shrinkable (file and rule pairs with fewer findings than the
        baseline allows).
    .NOTES
        Update-AnalyzerBaseline.ps1 writes the baseline file this reads.
    #>
    [CmdletBinding()]
    [OutputType([PSCustomObject])]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]]$Findings,

        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string]$BaselineFile,

        [Parameter()]
        [AllowEmptyCollection()]
        [string[]]$Scope
    )

    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'

    $inScope = $null
    if ($PSBoundParameters.ContainsKey('Scope')) {
        $inScope = [System.Collections.Generic.HashSet[string]]::new([string[]]@($Scope | Where-Object { $PSItem }), [System.StringComparer]::OrdinalIgnoreCase)
    }

    $allowed = @{}
    if ($BaselineFile) {
        foreach ($entry in @((Import-PowerShellDataFile -LiteralPath $BaselineFile).Findings)) {
            if ($null -ne $inScope -and -not $inScope.Contains([string]$entry.Path)) { continue }
            $allowed["$($entry.Path)|$($entry.Rule)"] = [int]$entry.Count
        }
    }

    $new        = [System.Collections.Generic.List[object]]::new()
    $held       = 0
    $shrinkable = [System.Collections.Generic.List[string]]::new()
    $groups     = @($Findings | Group-Object -Property { "$($PSItem.Path)|$($PSItem.Rule)" })
    foreach ($group in $groups) {
        $limit = if ($allowed.ContainsKey($group.Name)) { $allowed[$group.Name] } else { 0 }
        if ($group.Count -gt $limit) { foreach ($finding in $group.Group) { $new.Add($finding) } }
        else { $held += $group.Count }
    }
    foreach ($key in $allowed.Keys) {
        $found = @($groups | Where-Object { $PSItem.Name -eq $key })
        $count = if ($found.Count -gt 0) { $found[0].Count } else { 0 }
        if ($count -lt $allowed[$key]) { $shrinkable.Add($key) }
    }

    [PSCustomObject]@{ New = @($new); Held = $held; Shrinkable = @($shrinkable) }
}

function Select-GateChangedPath {
    <#
    .SYNOPSIS
        Returns the changed paths that a list of config paths covers.
    .DESCRIPTION
        A path is covered when it equals an input, or starts with an input that ends
        in /.
    .PARAMETER Changed
        Repository-relative paths, as git diff --name-only prints them.
    .PARAMETER Inputs
        Config paths: a file, or a folder ending in / that covers everything under it.
    .EXAMPLE
        $touched = @(Select-GateChangedPath -Changed $changed -Inputs $config.Version.PackageInputs)
    .OUTPUTS
        System.String. Each changed path that an input covers.
    .NOTES
        Used by GK09 (package inputs), GK12 (evidence paths) and GK15 (excluded files).
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [string[]]$Changed,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [string[]]$Inputs
    )

    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'

    foreach ($path in @($Changed | Where-Object { $PSItem })) {
        $covered = @($Inputs | Where-Object { $PSItem -and ($path -eq $PSItem -or ($PSItem.EndsWith('/') -and $path.StartsWith($PSItem))) })
        if ($covered.Count -gt 0) { $path }
    }
}

function Get-GateChangedPath {
    <#
    .SYNOPSIS
        Lists the files a local change touches, for GK03 with -Changed (DEC-027).
    .DESCRIPTION
        With a base, returns every path that differs between the merge base of HEAD
        and the base, and the working tree, staged and unstaged changes included:
        exactly what the branch changes, so a merge of the base into the branch or a
        subtree merge adds only the paths it brings. Without a base, returns every
        path that a commit not yet on a remote changed, a merge listed against its
        first parent only, and every staged or unstaged change against HEAD. Both add
        every untracked file git does not ignore. A path deleted from the working tree
        is still listed; the analyzer finds no file for it.
    .PARAMETER Git
        The git executable.
    .PARAMETER RepoRoot
        The repository root.
    .PARAMETER Base
        The branch a pull request merges into, as a git revision, or an empty string.
    .EXAMPLE
        $changed = Get-GateChangedPath -Git $git.Source -RepoRoot $repoRoot -Base $Base
    .OUTPUTS
        PSCustomObject with Paths (repository-relative, '/' separated, unique) and
        Problem: $null, or why the list cannot be trusted. When Problem is set, Paths
        is empty and the caller analyzes every file.
    .NOTES
        Fails closed: any git error sets Problem.
    #>
    [CmdletBinding()]
    [OutputType([PSCustomObject])]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$Git,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$RepoRoot,

        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string]$Base
    )

    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'

    $common = @('-C', $RepoRoot, '-c', 'core.quotepath=false')

    $null = & $Git @common rev-parse --verify --quiet 'HEAD^{commit}' 2>$null
    if ($LASTEXITCODE -ne 0) { return [PSCustomObject]@{ Paths = @(); Problem = 'no commits yet' } }

    $mergeBase = $null
    if ($Base) {
        $mergeBase = @(& $Git @common merge-base HEAD $Base 2>$null) | Select-Object -First 1
        if ($LASTEXITCODE -ne 0 -or -not $mergeBase) {
            return [PSCustomObject]@{ Paths = @(); Problem = "no merge base between HEAD and $Base" }
        }
    }
    $lists = if ($Base) {
        @(
            , @('diff', '--name-only', [string]$mergeBase)
            , @('ls-files', '--others', '--exclude-standard')
        )
    }
    else {
        @(
            , @('log', '--diff-merges=first-parent', '--name-only', '--format=', 'HEAD', '--not', '--remotes')
            , @('diff', '--name-only', 'HEAD')
            , @('ls-files', '--others', '--exclude-standard')
        )
    }
    $paths = [System.Collections.Generic.List[string]]::new()
    foreach ($list in $lists) {
        $out = @(& $Git @common @list 2>$null)
        if ($LASTEXITCODE -ne 0) { return [PSCustomObject]@{ Paths = @(); Problem = 'git could not list the changed files' } }
        foreach ($line in $out) { if (-not [string]::IsNullOrWhiteSpace("$line")) { $paths.Add("$line") } }
    }

    [PSCustomObject]@{ Paths = @($paths | Sort-Object -Unique); Problem = $null }
}

function Get-GateNextVersion {
    <#
    .SYNOPSIS
        Works out the version the commits since the latest tag call for (rule VR-003).
    .DESCRIPTION
        Finds the highest MAJOR.MINOR.PATCH tag with the prefix that HEAD contains, reads
        every commit since it, merges left out, and takes the largest bump any of them
        calls for, by its Conventional Commits type:
          - a 'type!:' subject or a 'BREAKING CHANGE:' footer: major, or minor while the
            major number is 0
          - feat: minor
          - fix or sec: patch
          - any other type, or a subject that is not Conventional Commits: no release
        With no tag yet, the first release is 0.1.0.
    .PARAMETER RepoRoot
        The repository root.
    .PARAMETER TagPrefix
        The text before the version in a release tag, such as 'v'.
    .EXAMPLE
        $next = Get-GateNextVersion -RepoRoot $repoRoot -TagPrefix 'v'
        if (-not $next.Problem) { $next.Next }
    .OUTPUTS
        PSCustomObject with Latest (the latest tag's version, or '' when there is none),
        Next (the version the commits call for), Bump (none, patch, minor or major),
        Commits (how many commits were read) and Problem ('' unless git failed, in which
        case Next is '').
    .NOTES
        Needs git on the PATH and at least one commit. Fails closed: when git cannot
        list the tags or the commits, Problem says so and Next is empty.
    #>
    [CmdletBinding()]
    [OutputType([PSCustomObject])]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$RepoRoot,

        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string]$TagPrefix
    )

    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'

    $result = [ordered]@{ Latest = ''; Next = ''; Bump = 'none'; Commits = 0; Problem = '' }

    $tagOut = @(& git -C $RepoRoot tag --list "$TagPrefix*" --merged HEAD 2>$null)
    if ($LASTEXITCODE -ne 0) {
        $result.Problem = 'git could not list the tags HEAD contains (VR-003)'
        return [PSCustomObject]$result
    }
    $pattern = "^$([regex]::Escape($TagPrefix))(\d+\.\d+\.\d+)$"
    $latest  = @($tagOut | ForEach-Object { if ($PSItem -match $pattern) { [version]$Matches[1] } }) | Sort-Object -Descending | Select-Object -First 1

    $separator = '--gate-commit-end--'
    $range     = if ($null -ne $latest) { "$TagPrefix$latest..HEAD" } else { 'HEAD' }
    $logOut    = @(& git -C $RepoRoot log --no-merges "--format=%B%n$separator" $range 2>$null)
    if ($LASTEXITCODE -ne 0) {
        $result.Problem = 'git could not list the commits since the latest tag (VR-003)'
        return [PSCustomObject]$result
    }

    $messages = @(($logOut -join "`n") -split [regex]::Escape($separator) | ForEach-Object { $PSItem.Trim() } | Where-Object { $PSItem })
    $rank     = 0
    foreach ($message in $messages) {
        $subject = ($message -split "`n", 2)[0]
        $parsed  = [regex]::Match($subject, '^(?<type>[a-z]+)(\([^)]*\))?(?<bang>!)?: \S')
        if (-not $parsed.Success) { continue }
        $type     = $parsed.Groups['type'].Value
        $breaking = $parsed.Groups['bang'].Success -or [regex]::IsMatch($message, '(?m)^BREAKING[ -]CHANGE: ')
        $level    = if ($breaking) { 3 }
        elseif ($type -eq 'feat') { 2 }
        elseif ($type -in @('fix', 'sec')) { 1 }
        else { 0 }
        if ($level -gt $rank) { $rank = $level }
    }

    $result.Commits = $messages.Count
    $result.Bump    = @('none', 'patch', 'minor', 'major')[$rank]
    if ($null -eq $latest) {
        $result.Next = '0.1.0'
        return [PSCustomObject]$result
    }
    $result.Latest = "$latest"
    $result.Next   = switch ($rank) {
        0 { "$latest" }
        1 { "$($latest.Major).$($latest.Minor).$($latest.Build + 1)" }
        2 { "$($latest.Major).$($latest.Minor + 1).0" }
        3 { if ($latest.Major -eq 0) { "0.$($latest.Minor + 1).0" } else { "$($latest.Major + 1).0.0" } }
    }
    [PSCustomObject]$result
}

function Get-GateAgentInstruction {
    <#
    .SYNOPSIS
        Builds the agent instruction file from the files Instructions.Sources lists
        (rule AG-001).
    .DESCRIPTION
        Joins the source files in the listed order under a generated header. Each
        file's first-level title becomes a second-level heading followed by a Source
        line, and its other headings move down one level. A relative link is rewritten
        to resolve from the repository root, where the output file sits. Text inside
        code fences is carried unchanged.
    .PARAMETER RepoRoot
        The repository root.
    .PARAMETER KitPath
        The kit's folder relative to the repository root, as './tools/gate', or '.'
        when the repository is the kit itself.
    .PARAMETER Config
        The config from Import-GateConfig.
    .EXAMPLE
        $text = Get-GateAgentInstruction -RepoRoot $repoRoot -KitPath './tools/gate' -Config $read.Config
    .OUTPUTS
        System.String. The file's text, with LF line endings and a final newline.
        Throws when a source file has no first-level title or an unclosed code fence.
    .NOTES
        Export-AgentInstruction.ps1 writes the result; GK14 compares it with the
        committed file.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('Measure-AN006PathWithJoinPath', '', Justification = 'A Markdown link target is joined with / on every platform; it is a URL, not a file system path.')]
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$RepoRoot,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$KitPath,

        [Parameter(Mandatory)]
        [ValidateNotNull()]
        [System.Collections.IDictionary]$Config
    )

    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'

    $out = [System.Collections.Generic.List[string]]::new()
    $out.Add("# $($Config.Instructions.Title)")
    $out.Add('')
    $out.Add("Generated by ``$KitPath/Scripts/Export-AgentInstruction.ps1`` from the files listed")
    $out.Add('under `Instructions.Sources` in `gate.config.psd1`. Do not edit it by hand: change')
    $out.Add('a source file, then run the script again. Gate check GK14 fails when this file does')
    $out.Add('not match its sources.')
    $out.Add('')
    $out.Add('## Checking your work')
    $out.Add('')
    $out.Add("Run ``pwsh -NoProfile -File $KitPath/Scripts/Invoke-Gate.ps1`` before you report a")
    $out.Add('change as done. A change is done only when every check passes.')

    foreach ($source in @($Config.Instructions.Sources)) {
        $full  = Resolve-GatePath -RepoRoot $RepoRoot -RelativePath $source
        $lines = @(([System.IO.File]::ReadAllText($full) -replace "`r`n", "`n").TrimEnd() -split "`n")
        # The folder the source sits in, as path segments from the root.
        $folder = @($source.Split('/') | Where-Object { $PSItem -and $PSItem -ne '.' })
        $folder = if ($folder.Count -gt 1) { @($folder[0..($folder.Count - 2)]) } else { @() }

        $rewrite = {
            param([System.Text.RegularExpressions.Match]$Match)
            $target = $Match.Groups[1].Value
            # Absolute URLs, mail links, anchors and rooted paths stay as they are.
            if ($target -match '^([A-Za-z][A-Za-z0-9+.-]*:|#|/)') { return $Match.Value }
            $fragment = ''
            $hash = $target.IndexOf('#')
            if ($hash -ge 0) { $fragment = $target.Substring($hash); $target = $target.Substring(0, $hash) }
            $stack = [System.Collections.Generic.List[string]]::new()
            foreach ($segment in @($folder) + @($target.Split('/'))) {
                if (-not $segment -or $segment -eq '.') { continue }
                if ($segment -eq '..') {
                    # A link that climbs above the root is left for review to catch.
                    if ($stack.Count -eq 0) { return $Match.Value }
                    $stack.RemoveAt($stack.Count - 1)
                }
                else { $stack.Add($segment) }
            }
            ']({0}{1})' -f ($stack -join '/'), $fragment
        }

        $inFence = $false
        $seenH1  = $false
        $out.Add('')
        foreach ($line in $lines) {
            if ($line -match '^\s*```') {
                $inFence = -not $inFence
                $out.Add($line)
                continue
            }
            if ($inFence) {
                $out.Add($line)
                continue
            }
            if (-not $seenH1 -and $line -match '^# (.+)$') {
                $seenH1 = $true
                $out.Add("## $($Matches[1])")
                $out.Add('')
                $out.Add("Source: ``$source``.")
                continue
            }
            if ($line -match '^#{1,5} ') { $line = "#$line" }
            $out.Add([regex]::Replace($line, '\]\(([^)\s]+)\)', $rewrite))
        }
        if (-not $seenH1) { throw "[Get-GateAgentInstruction] '$source' has no first-level title (AG-001)." }
        if ($inFence) { throw "[Get-GateAgentInstruction] '$source' has an unclosed code fence (AG-001)." }
    }

    ($out -join "`n") + "`n"
}
