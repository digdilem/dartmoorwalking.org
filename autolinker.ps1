param (
    [string]$OutputDirectory = (Join-Path $PSScriptRoot "public"),
    [string]$MappingFile = (Join-Path $PSScriptRoot "autolinks.txt")
)

if (-not (Test-Path -LiteralPath $OutputDirectory -PathType Container)) {
    throw "HTML output directory not found: $OutputDirectory"
}

if (-not (Test-Path -LiteralPath $MappingFile -PathType Leaf)) {
    throw "Autolink mapping file not found: $MappingFile"
}

$rules = @()
$knownTexts = @{}
foreach ($line in [System.IO.File]::ReadAllLines($MappingFile, [System.Text.Encoding]::UTF8)) {
    $trimmedLine = $line.Trim()
    if (-not $trimmedLine -or $trimmedLine.StartsWith("#")) {
        continue
    }

    $separator = $trimmedLine.IndexOf("|")
    if ($separator -lt 1) {
        throw "Invalid autolink mapping; expected 'text | URL': $line"
    }

    $text = $trimmedLine.Substring(0, $separator).Trim()
    $url = $trimmedLine.Substring($separator + 1).Trim()
    if (-not $text -or $url -notmatch '^(https?://|/)') {
        throw "Invalid autolink mapping; text must be non-empty and URL must be http(s) or site-relative: $line"
    }
    if ($knownTexts.ContainsKey($text)) {
        throw "Duplicate autolink text (matching is case-insensitive): $text"
    }

    $knownTexts[$text] = $true
    $rules += [pscustomobject]@{
        Text = $text
        Url = $url
    }
}

if ($rules.Count -eq 0) {
    Write-Host "No autolink mappings found."
    return
}

function Add-AutoLinksToText {
    param (
        [string]$Text,
        [object[]]$Rules,
        [hashtable]$UsedRules,
        [ref]$LinksAdded
    )

    $result = [System.Text.StringBuilder]::new()
    $position = 0

    while ($position -lt $Text.Length) {
        $nextIndex = -1
        $nextRule = $null

        foreach ($rule in $Rules) {
            if ($UsedRules.ContainsKey($rule.Text)) {
                continue
            }

            $candidateIndex = $Text.IndexOf(
                $rule.Text,
                $position,
                [System.StringComparison]::OrdinalIgnoreCase
            )
            if ($candidateIndex -ge 0 -and (
                $nextIndex -lt 0 -or
                $candidateIndex -lt $nextIndex -or
                ($candidateIndex -eq $nextIndex -and $rule.Text.Length -gt $nextRule.Text.Length)
            )) {
                $nextIndex = $candidateIndex
                $nextRule = $rule
            }
        }

        if ($nextIndex -lt 0) {
            [void]$result.Append($Text.Substring($position))
            break
        }

        [void]$result.Append($Text.Substring($position, $nextIndex - $position))
        $matchedText = $Text.Substring($nextIndex, $nextRule.Text.Length)
        $encodedUrl = [System.Net.WebUtility]::HtmlEncode($nextRule.Url)
        [void]$result.Append('<a class="link" href="')
        [void]$result.Append($encodedUrl)
        [void]$result.Append('">')
        [void]$result.Append($matchedText)
        [void]$result.Append('</a>')

        $UsedRules[$nextRule.Text] = $true
        $LinksAdded.Value++
        $position = $nextIndex + $nextRule.Text.Length
    }

    return $result.ToString()
}

function Find-HtmlTagEnd {
    param (
        [string]$Html,
        [int]$StartIndex
    )

    $quote = [char]0
    for ($index = $StartIndex + 1; $index -lt $Html.Length; $index++) {
        $character = $Html[$index]
        if ($quote -ne [char]0) {
            if ($character -eq $quote) {
                $quote = [char]0
            }
        }
        elseif ($character -eq '"' -or $character -eq "'") {
            $quote = $character
        }
        elseif ($character -eq '>') {
            return $index
        }
    }

    return -1
}

function Add-AutoLinksToHtml {
    param (
        [string]$Html,
        [object[]]$Rules,
        [ref]$LinksAdded
    )

    $output = [System.Text.StringBuilder]::new($Html.Length)
    $tagStack = [System.Collections.Generic.List[string]]::new()
    $articleContentDepth = 0
    $position = 0
    $excludedTextTags = @("a", "code", "pre", "script", "style", "textarea", "noscript", "svg")
    $voidTags = @("area", "base", "br", "col", "embed", "hr", "img", "input", "link", "meta", "param", "source", "track", "wbr")
    $usedRules = @{}

    while ($position -lt $Html.Length) {
        if ($tagStack.Contains("script") -or $tagStack.Contains("style")) {
            $rawTag = if ($tagStack.Contains("script")) { "script" } else { "style" }
            $closingTagIndex = $Html.IndexOf("</$rawTag", $position, [System.StringComparison]::OrdinalIgnoreCase)
            if ($closingTagIndex -lt 0) {
                [void]$output.Append($Html.Substring($position))
                break
            }
            [void]$output.Append($Html.Substring($position, $closingTagIndex - $position))
            $position = $closingTagIndex
        }

        $tagStart = $Html.IndexOf('<', $position)
        if ($tagStart -lt 0) {
            $text = $Html.Substring($position)
            if ($articleContentDepth -gt 0 -and -not ($excludedTextTags | Where-Object { $tagStack.Contains($_) })) {
                [void]$output.Append((Add-AutoLinksToText -Text $text -Rules $Rules -UsedRules $usedRules -LinksAdded $LinksAdded))
            }
            else {
                [void]$output.Append($text)
            }
            break
        }

        if ($tagStart -gt $position) {
            $text = $Html.Substring($position, $tagStart - $position)
            if ($articleContentDepth -gt 0 -and -not ($excludedTextTags | Where-Object { $tagStack.Contains($_) })) {
                [void]$output.Append((Add-AutoLinksToText -Text $text -Rules $Rules -UsedRules $usedRules -LinksAdded $LinksAdded))
            }
            else {
                [void]$output.Append($text)
            }
        }

        if ($Html.Substring($tagStart).StartsWith("<!--")) {
            $commentEnd = $Html.IndexOf("-->", $tagStart, [System.StringComparison]::Ordinal)
            if ($commentEnd -lt 0) {
                [void]$output.Append($Html.Substring($tagStart))
                break
            }
            $commentLength = $commentEnd + 3 - $tagStart
            [void]$output.Append($Html.Substring($tagStart, $commentLength))
            $position = $tagStart + $commentLength
            continue
        }

        $tagEnd = Find-HtmlTagEnd -Html $Html -StartIndex $tagStart
        if ($tagEnd -lt 0) {
            [void]$output.Append($Html.Substring($tagStart))
            break
        }

        $tag = $Html.Substring($tagStart, $tagEnd - $tagStart + 1)
        [void]$output.Append($tag)
        $position = $tagEnd + 1

        if ($tag -match '^</\s*([a-zA-Z][\w:-]*)') {
            $tagName = $matches[1].ToLowerInvariant()
            if ($tagName -eq "section" -and $articleContentDepth -gt 0) {
                $articleContentDepth--
            }
            for ($stackIndex = $tagStack.Count - 1; $stackIndex -ge 0; $stackIndex--) {
                if ($tagStack[$stackIndex] -eq $tagName) {
                    for ($removeIndex = $tagStack.Count - 1; $removeIndex -ge $stackIndex; $removeIndex--) {
                        $tagStack.RemoveAt($removeIndex)
                    }
                    break
                }
            }
            continue
        }

        if ($tag -match '^<\s*([a-zA-Z][\w:-]*)') {
            $tagName = $matches[1].ToLowerInvariant()
            $classValue = ""
            $classMatch = [regex]::Match($tag, '(?i)(?:^|\s)class\s*=\s*(?:"([^"]*)"|''([^'']*)''|([^\s>]+))')
            if ($classMatch.Success) {
                $classValue = $classMatch.Groups[1].Value
                if (-not $classValue) { $classValue = $classMatch.Groups[2].Value }
                if (-not $classValue) { $classValue = $classMatch.Groups[3].Value }
            }

            $isArticleContent = $tagName -eq "section" -and ($classValue -split '\s+') -contains "article-content"
            if ($isArticleContent) {
                $articleContentDepth++
            }
            elseif ($tagName -eq "section" -and $articleContentDepth -gt 0) {
                $articleContentDepth++
            }

            if ($tag -notmatch '/\s*>$' -and $tagName -notin $voidTags) {
                $tagStack.Add($tagName)
            }
        }
    }

    return $output.ToString()
}

$processedFiles = 0
$linksAdded = 0
$encoding = [System.Text.UTF8Encoding]::new($false)
Get-ChildItem -LiteralPath $OutputDirectory -Filter "*.html" -File -Recurse | ForEach-Object {
    $path = $_.FullName
    $html = [System.IO.File]::ReadAllText($path, [System.Text.Encoding]::UTF8)
    $pageLinksAdded = 0
    $updatedHtml = Add-AutoLinksToHtml -Html $html -Rules $rules -LinksAdded ([ref]$pageLinksAdded)

    if ($updatedHtml -cne $html) {
        [System.IO.File]::WriteAllText($path, $updatedHtml, $encoding)
        $processedFiles++
        $linksAdded += $pageLinksAdded
    }
}

Write-Host "Autolinking complete: $linksAdded links added across $processedFiles HTML files."
