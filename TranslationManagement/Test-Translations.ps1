<#
.SYNOPSIS
    Checks that the XLIFF translations of AL apps are complete and in sync with the generated g.xlf.

.DESCRIPTION
    Only the result is checked, not how it was produced (An AI agent or by hand).
    Compile the app first, so that Translations/<AppName>.g.xlf is up to date.

    Apps without a language file in Translations are skipped. When an app has one, every language
    file is checked, and each required language must have a file.
    NAB tags in a target are always reported, also in excluded apps.
    The script reads files only. It throws when issues are found, unless -WarningOnly is set.

.EXAMPLE
    ./Test-Translations.ps1 -AppFolder "C:\git\MyRepo\MyApp"

.EXAMPLE
    pwsh -File ./Test-Translations.ps1 -AppFolder . -RequiredLanguages da-DK,de-DE -WarningOnly
#>
[CmdletBinding()]
param(
    [string] $AppFolder,

    # Checks all apps in this workspace file. Used when AppFolder is empty, which it is
    # when AL-Go runs with workspaceCompilation and compiles all apps in one operation.
    [string] $WorkspaceFile,

    [string[]] $RequiredLanguages = @('da-DK'),

    # Folder names or app names of apps that have language files, but must not be checked.
    # Only NAB tags are checked in these apps.
    [string[]] $ExcludedApps = @(),

    # Maximum number of issues listed per file. All issues are counted.
    [int] $MaxIssuesPerFile = 50,

    [switch] $WarningOnly
)

$ErrorActionPreference = 'Stop'
$script:issueCount = 0
$guideUrl = 'https://github.com/NAV-Vision/NVTools/blob/main/Guides/Setup/Repo/RequireTranslations.md#troubleshooting'

function Split-List([string[]] $Values) {
    # 'pwsh -File' passes 'da-DK,de-DE' as one string.
    return @($Values | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
}

function Get-WorkspaceFolders([string] $Path) {
    $Path = (Resolve-Path -LiteralPath $Path).ProviderPath
    $workspace = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json
    foreach ($folder in $workspace.folders) {
        if ([System.IO.Path]::IsPathRooted($folder.path)) { $folder.path }
        else { Join-Path (Split-Path $Path) $folder.path }
    }
}

function Write-Issue([string] $Message) {
    if ($env:GITHUB_ACTIONS) {
        $level = 'error'
        if ($WarningOnly) { $level = 'warning' }
        $escaped = $Message.Replace('%', '%25').Replace("`r", '%0D').Replace("`n", '%0A')
        Write-Host "::${level}::$escaped"
    }
    else {
        Write-Host $Message
    }
}

function Format-Issue([string] $Problem, [string] $Fix, [string] $Where, [string] $Id) {
    # The problem is on the first line, as that is the line GitHub highlights.
    $lines = @($Problem)
    if ($Where) {
        # Object names can contain ' - ' too, so only split where a new element starts.
        $elements = 'Action|Change|Control|EnumValue|Field|Key|Method|NamedType|Property|ReportColumn|ReportDataItem|ReportLabel|View'
        $lines += "  Where: $($Where -creplace " - (?=($elements) )", ' > ')"
    }
    $lines += "  Fix:   $Fix"
    if ($Id) { $lines += "  Id:    $Id" }
    return $lines -join "`n"
}

function Add-Issue([string] $Problem, [string] $Fix) {
    $script:issueCount++
    Write-Issue (Format-Issue $Problem $Fix)
}

function Test-NabTag([string] $Text) {
    return $Text.IndexOf('[NAB:', [System.StringComparison]::OrdinalIgnoreCase) -ge 0
}

function Read-Xliff([string] $Path) {
    $fileName = Split-Path $Path -Leaf
    $xml = New-Object System.Xml.XmlDocument
    # Without this, a source or target that consists of spaces only is read as empty.
    $xml.PreserveWhitespace = $true
    $xml.Load($Path)
    $ns = New-Object System.Xml.XmlNamespaceManager($xml.NameTable)
    $ns.AddNamespace('x', 'urn:oasis:names:tc:xliff:document:1.2')
    $fileNode = $xml.SelectSingleNode('/x:xliff/x:file', $ns)
    if (-not $fileNode) { throw 'Not an XLIFF 1.2 file.' }

    $units = New-Object System.Collections.Specialized.OrderedDictionary ([System.StringComparer]::Ordinal)
    $duplicates = @()
    foreach ($node in $xml.SelectNodes('//x:trans-unit', $ns)) {
        $id = $node.GetAttribute('id')
        if ($units.Contains($id)) {
            $duplicates += $id
            continue
        }
        $source = $node.SelectSingleNode('x:source', $ns)
        $target = $node.SelectSingleNode('x:target', $ns)
        $generatorNote = $node.SelectSingleNode("x:note[@from='Xliff Generator']", $ns)

        $unit = @{
            Translate = $node.GetAttribute('translate') -ne 'no'
            MaxWidth  = $node.GetAttribute('maxwidth')
            Source    = ''
            Target    = $null
            State     = ''
            Note      = ''
        }
        if ($source) { $unit.Source = $source.InnerText }
        if ($target) {
            $unit.Target = $target.InnerText
            $unit.State = $target.GetAttribute('state')
        }
        if ($generatorNote) { $unit.Note = $generatorNote.InnerText }
        $units.Add($id, $unit)
    }

    # Every target counts here, also locked units, extra targets and duplicate ids.
    $nabIssues = @()
    foreach ($node in $xml.SelectNodes('//x:target', $ns)) {
        if (Test-NabTag $node.InnerText) {
            $unitNode = $node.SelectSingleNode('ancestor::x:trans-unit', $ns)
            $generatorNote = $unitNode.SelectSingleNode("x:note[@from='Xliff Generator']", $ns)
            $where = ''
            if ($generatorNote) { $where = $generatorNote.InnerText }
            $fix = "Check the translation and remove the tag in $fileName"
            $firstTarget = $unitNode.SelectSingleNode('x:target', $ns)
            if ($firstTarget -and $firstTarget.InnerText -and -not (Test-NabTag $firstTarget.InnerText)) {
                $fix = "Delete this extra target in $fileName, the text is already translated"
            }
            $nabIssues += Format-Issue "NAB tag in translation: '$($node.InnerText)'" $fix $where $unitNode.GetAttribute('id')
        }
    }

    return @{
        # NAB AL Tools writes '<app>.g.xlf' here, the compiler writes '<app>'.
        Original   = $fileNode.GetAttribute('original') -replace '\.g\.xlf$', ''
        Language   = $fileNode.GetAttribute('target-language')
        Units      = $units
        Duplicates = $duplicates
        NabIssues  = $nabIssues
    }
}

function Get-Placeholders([string] $Text) {
    # %1 (StrSubstNo) and #1## / @1@@ (dialog fields). The order and number of repeats may differ.
    $found = [regex]::Matches($Text, '%\d+|[#@]\d+') | ForEach-Object { $_.Value }
    return (@($found) | Sort-Object -Unique) -join ' '
}

# Returns the problem and how to fix it, or nothing when the translation is fine.
function Get-UnitIssue($Generated, $Translated, [string] $Language, [string] $FileName) {
    $source = $Generated.Source
    if ($Translated.Source -cne $source) {
        return @{
            Problem = "Source text has changed from '$($Translated.Source)' to '$source'"
            Fix     = "Update both source and target in $FileName"
        }
    }
    $target = $Translated.Target
    if ($null -eq $target) {
        return @{ Problem = "Missing $Language translation: '$source'"; Fix = "Add a target to the trans-unit in $FileName" }
    }
    if (Test-NabTag $target) { return $null } # Already reported for the file
    if ($Translated.State -eq 'new' -or $Translated.State -like 'needs-*') {
        return @{
            Problem = "Translation has the state '$($Translated.State)': '$source'"
            Fix     = "Check the translation and remove the state from the target in $FileName"
        }
    }
    if ($source.Trim() -eq '') { return $null }
    if ($target.Trim() -eq '') {
        return @{ Problem = "Empty $Language translation: '$source'"; Fix = "Write the translation in the target in $FileName" }
    }

    $expected = Get-Placeholders $source
    $actual = Get-Placeholders $target
    if ($expected -cne $actual) {
        return @{
            Problem = "Placeholders differ: source '$source' has '$expected', target '$target' has '$actual'"
            Fix     = "Use the same placeholders in the target in $FileName"
        }
    }
    if ($Generated.Note -match 'Property (OptionCaption|PromotedActionCategories)$') {
        $expectedCount = $source.Split(',').Count
        $actualCount = $target.Split(',').Count
        if ($expectedCount -ne $actualCount) {
            return @{
                Problem = "Number of options differs: source '$source' has $expectedCount, target '$target' has $actualCount"
                Fix     = "Use $expectedCount options, separated by commas, in the target in $FileName"
            }
        }
    }
    if ($Generated.MaxWidth -and $target.Length -gt [int] $Generated.MaxWidth) {
        return @{
            Problem = "Translation is too long: '$target' is $($target.Length) characters, the maximum is $($Generated.MaxWidth)"
            Fix     = "Shorten the target in $FileName"
        }
    }
    return $null
}

function Get-LanguageFileIssues($Generated, $Translated, [string] $FileName) {
    $issues = New-Object System.Collections.Generic.List[string]
    $language = $Translated.Language

    foreach ($id in $Translated.Duplicates) {
        $issues.Add((Format-Issue 'Text is in the translation file more than once' "Keep one trans-unit with this id in $FileName" $Translated.Units[$id].Note $id))
    }

    foreach ($id in $Generated.Units.Keys) {
        $unit = $Generated.Units[$id]
        if (-not $unit.Translate) { continue }
        if (-not $Translated.Units.Contains($id)) {
            $issues.Add((Format-Issue "Missing $language translation: '$($unit.Source)'" "Add a trans-unit with a $language target to $FileName" $unit.Note $id))
            continue
        }
        $issue = Get-UnitIssue $unit $Translated.Units[$id] $language $FileName
        if ($issue) { $issues.Add((Format-Issue $issue.Problem $issue.Fix $unit.Note $id)) }
    }

    foreach ($id in $Translated.Units.Keys) {
        if (-not $Generated.Units.Contains($id)) {
            $unit = $Translated.Units[$id]
            $issues.Add((Format-Issue "Text no longer exists in the app: '$($unit.Source)'" "Remove the trans-unit from $FileName" $unit.Note $id))
        }
    }

    return $issues
}

function Write-FileIssues([string] $Name, [string[]] $Issues) {
    $script:issueCount += $Issues.Count
    $Issues | Select-Object -First $MaxIssuesPerFile | ForEach-Object { Write-Issue $_ }
    if ($Issues.Count -gt $MaxIssuesPerFile) {
        Write-Issue "${Name}: $($Issues.Count - $MaxIssuesPerFile) more issues not listed"
    }
    Write-Host "${Name}: $($Issues.Count) issue(s)"
}

function Test-App([string] $AppFolder) {
    $AppFolder = (Resolve-Path -LiteralPath $AppFolder).ProviderPath
    $appJsonPath = Join-Path $AppFolder 'app.json'
    if (-not (Test-Path -LiteralPath $appJsonPath)) { throw "No app.json in $AppFolder" }
    $appJson = Get-Content -LiteralPath $appJsonPath -Raw -Encoding UTF8 | ConvertFrom-Json
    $folderName = Split-Path $AppFolder -Leaf

    $isExcluded = $ExcludedApps -contains $folderName -or $ExcludedApps -contains $appJson.name

    Write-Host "Checking translations for '$($appJson.name)'"
    $translationsFolder = Join-Path $AppFolder 'Translations'
    $xlfFiles = @()
    if (Test-Path -LiteralPath $translationsFolder) {
        $xlfFiles = @(Get-ChildItem -LiteralPath $translationsFolder -Filter '*.xlf' -File -Recurse)
    }
    $languageFiles = @($xlfFiles | Where-Object { $_.Name -notlike '*.g.xlf' })
    if ($languageFiles.Count -eq 0) {
        Write-Host "'$($appJson.name)' is skipped, it has no translation files."
        return
    }

    $generatedFiles = @($xlfFiles | Where-Object { $_.Name -like '*.g.xlf' })
    # A renamed app can leave an old g.xlf behind, so prefer the one named after the app.
    $expectedName = ($appJson.name -replace '[\\/:*?"<>|]', '') + '.g.xlf'
    $generatedFile = $generatedFiles | Where-Object { $_.Name -eq $expectedName } | Select-Object -First 1
    if (-not $generatedFile -and $generatedFiles.Count -eq 1) { $generatedFile = $generatedFiles[0] }

    # AL-Go runs in strict mode, where reading a missing property throws.
    $features = @()
    if ($appJson.PSObject.Properties['features']) { $features = @($appJson.features) }

    $generated = $null
    if ($isExcluded) {
        Write-Host "'$($appJson.name)' is excluded, only NAB tags are checked."
    }
    elseif ($features -notcontains 'TranslationFile') {
        Add-Issue "'TranslationFile' is missing in $($appJson.name)" "Add `"features`": [ `"TranslationFile`" ] to app.json"
    }
    elseif (-not $generatedFile) {
        Add-Issue "Could not find '$expectedName' in the Translations folder" 'Compile the app and run the check again'
    }
    else {
        $generated = Read-Xliff $generatedFile.FullName
    }

    $checkedLanguages = @()
    foreach ($file in $languageFiles) {
        try {
            $translated = Read-Xliff $file.FullName
        }
        catch {
            Add-Issue "$($file.Name) could not be read: $($_.Exception.Message)" 'Correct the file, so it is valid XLIFF 1.2'
            continue
        }
        $fileIssues = @($translated.NabIssues)
        if ($generated) {
            if ($translated.Original -eq $generated.Original) {
                $checkedLanguages += $translated.Language
                $fileIssues += @(Get-LanguageFileIssues $generated $translated $file.Name)
            }
            else {
                Write-Host "$($file.Name): only NAB tags are checked, it translates '$($translated.Original)'"
            }
        }
        Write-FileIssues $file.Name $fileIssues
    }

    if ($generated) {
        foreach ($language in $RequiredLanguages) {
            if ($checkedLanguages -notcontains $language) {
                Add-Issue "$($appJson.name) has no $language translation file" "Add a translation file with target-language `"$language`" to the Translations folder"
            }
        }
    }
}

$RequiredLanguages = Split-List $RequiredLanguages
$ExcludedApps = Split-List $ExcludedApps

if ($AppFolder) { $appFolders = @($AppFolder) }
elseif ($WorkspaceFile) { $appFolders = @(Get-WorkspaceFolders $WorkspaceFile) }
else { throw 'Specify AppFolder or WorkspaceFile.' }
if ($appFolders.Count -eq 0) { throw "No app folders in $WorkspaceFile" }

# All apps are checked before failing, so that every issue is listed.
$failedApps = @()
foreach ($folder in $appFolders) {
    $countBefore = $script:issueCount
    Test-App $folder
    if ($script:issueCount -gt $countBefore) {
        $failedApps += (Get-Content -LiteralPath (Join-Path $folder 'app.json') -Raw -Encoding UTF8 | ConvertFrom-Json).name
    }
}

if ($script:issueCount -eq 0) {
    $summary = "No translation issues in $($appFolders.Count) app(s)"
}
else {
    $noun = 'issues'
    if ($script:issueCount -eq 1) { $noun = 'issue' }
    $summary = "$($script:issueCount) translation $noun in $($failedApps -join ', '). See the list above. Guide: $guideUrl"
}
Write-Host $summary
if ($script:issueCount -gt 0 -and -not $WarningOnly) { throw $summary }
