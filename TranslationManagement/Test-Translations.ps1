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

function Add-Issue([string] $File, [string] $Message) {
    $script:issueCount++
    Write-Issue "${File}: $Message"
}

function Test-NabTag([string] $Text) {
    return $Text.IndexOf('[NAB:', [System.StringComparison]::OrdinalIgnoreCase) -ge 0
}

function Read-Xliff([string] $Path) {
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
            $id = $node.SelectSingleNode('ancestor::x:trans-unit/@id', $ns).Value
            $nabIssues += "[$id] target contains a NAB tag: '$($node.InnerText)'"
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

function Get-UnitIssue($Generated, $Translated) {
    if ($Translated.Source -cne $Generated.Source) {
        return "source differs from g.xlf, which now says '$($Generated.Source)'"
    }
    $target = $Translated.Target
    if ($null -eq $target) { return 'target is missing' }
    if (Test-NabTag $target) { return $null } # Already reported for the file
    if ($Translated.State -eq 'new' -or $Translated.State -like 'needs-*') {
        return "target state is '$($Translated.State)'"
    }
    if ($Generated.Source.Trim() -eq '') { return $null }
    if ($target.Trim() -eq '') { return 'target is empty' }

    $expected = Get-Placeholders $Generated.Source
    $actual = Get-Placeholders $target
    if ($expected -cne $actual) {
        return "placeholders differ: source has '$expected', target has '$actual'"
    }
    if ($Generated.Note -match 'Property (OptionCaption|PromotedActionCategories)$') {
        $expectedCount = $Generated.Source.Split(',').Count
        $actualCount = $target.Split(',').Count
        if ($expectedCount -ne $actualCount) {
            return "source has $expectedCount options, target has ${actualCount}: '$target'"
        }
    }
    if ($Generated.MaxWidth -and $target.Length -gt [int] $Generated.MaxWidth) {
        return "target is $($target.Length) characters, maxwidth is $($Generated.MaxWidth)"
    }
    return $null
}

function Get-LanguageFileIssues($Generated, $Translated) {
    $issues = New-Object System.Collections.Generic.List[string]

    foreach ($id in $Translated.Duplicates) { $issues.Add("[$id] id occurs more than once") }

    foreach ($id in $Generated.Units.Keys) {
        $unit = $Generated.Units[$id]
        if (-not $unit.Translate) { continue }
        $where = "[$id] $($unit.Note)"
        if (-not $Translated.Units.Contains($id)) {
            $issues.Add("$where - not translated, source '$($unit.Source)'")
            continue
        }
        $problem = Get-UnitIssue $unit $Translated.Units[$id]
        if ($problem) { $issues.Add("$where - $problem") }
    }

    foreach ($id in $Translated.Units.Keys) {
        if (-not $Generated.Units.Contains($id)) {
            $issues.Add("[$id] is no longer in g.xlf and must be removed")
        }
    }

    return $issues
}

function Write-FileIssues([string] $Name, [string[]] $Issues) {
    $script:issueCount += $Issues.Count
    $Issues | Select-Object -First $MaxIssuesPerFile | ForEach-Object { Write-Issue "${Name}: $_" }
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

    $generated = $null
    if ($isExcluded) {
        Write-Host "'$($appJson.name)' is excluded, only NAB tags are checked."
    }
    elseif (@($appJson.features) -notcontains 'TranslationFile') {
        Add-Issue $appJson.name "'TranslationFile' is missing in features in app.json"
    }
    elseif (-not $generatedFile) {
        Add-Issue $appJson.name "Could not find '$expectedName' in Translations. Compile the app first."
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
            Add-Issue $file.Name "could not be read: $($_.Exception.Message)"
            continue
        }
        $fileIssues = @($translated.NabIssues)
        if ($generated) {
            if ($translated.Original -eq $generated.Original) {
                $checkedLanguages += $translated.Language
                $fileIssues += @(Get-LanguageFileIssues $generated $translated)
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
                Add-Issue $appJson.name "No translation file for required language $language"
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
foreach ($folder in $appFolders) { Test-App $folder }

$summary = "$($script:issueCount) translation issue(s) in $($appFolders.Count) app(s)"
Write-Host $summary
if ($script:issueCount -gt 0 -and -not $WarningOnly) { throw $summary }
