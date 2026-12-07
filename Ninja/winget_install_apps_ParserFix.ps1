# =====================================================================================
# winget_install_apps.ps1 - parser fix for wide (CJK) characters
# Paste this whole block over the existing "function Get-UpgradablePackageIds { ... }"
# (the two helpers are new and must sit above it). Nothing else in the script changes.
#
# Changelog line to add:
#   1.1 - 12-07-2026 - Fix update-list parsing when app names contain wide (CJK) characters; columns now read by display width
# =====================================================================================

function Get-CharDisplayWidth {
    # How many console columns a character takes. winget pads its table by display width,
    # so East Asian wide/fullwidth characters count as 2 and everything else as 1.
    param([char]$Char)
    $n = [int]$Char
    if ($n -ge 0xDC00 -and $n -le 0xDFFF) { return 0 }   # low surrogate: counted with its high surrogate
    if ($n -ge 0xD800 -and $n -le 0xDBFF) { return 2 }   # high surrogate (emoji, CJK Ext B+): treat as wide
    if (($n -ge 0x1100 -and $n -le 0x115F) -or   # Hangul Jamo
        ($n -ge 0x2E80 -and $n -le 0x303E) -or   # CJK radicals, punctuation
        ($n -ge 0x3041 -and $n -le 0x33FF) -or   # Kana, CJK compatibility
        ($n -ge 0x3400 -and $n -le 0x4DBF) -or   # CJK Ext A
        ($n -ge 0x4E00 -and $n -le 0x9FFF) -or   # CJK unified ideographs
        ($n -ge 0xA000 -and $n -le 0xA4CF) -or   # Yi
        ($n -ge 0xAC00 -and $n -le 0xD7A3) -or   # Hangul syllables
        ($n -ge 0xF900 -and $n -le 0xFAFF) -or   # CJK compatibility ideographs
        ($n -ge 0xFE30 -and $n -le 0xFE4F) -or   # CJK compatibility forms
        ($n -ge 0xFF00 -and $n -le 0xFF60) -or   # Fullwidth forms
        ($n -ge 0xFFE0 -and $n -le 0xFFE6)) { return 2 }
    return 1
}

function Get-DisplayColumn {
    # Display column where character index $Index begins (or the full display width when $Index = length).
    param([string]$Line, [int]$Index)
    $col = 0
    $stop = [Math]::Min($Index, $Line.Length)
    for ($k = 0; $k -lt $stop; $k++) { $col += Get-CharDisplayWidth -Char $Line[$k] }
    return $col
}

function Get-DisplaySlice {
    # Returns the characters whose display column falls in [StartCol, EndCol).
    param([string]$Line, [int]$StartCol, [int]$EndCol)
    $sb  = New-Object System.Text.StringBuilder
    $col = 0
    foreach ($ch in $Line.ToCharArray()) {
        if ($col -ge $StartCol -and $col -lt $EndCol) { [void]$sb.Append($ch) }
        $col += Get-CharDisplayWidth -Char $ch
        if ($col -ge $EndCol) { break }
    }
    return $sb.ToString()
}

function Get-UpgradablePackageIds {
    # Reads the FIRST table printed by "winget upgrade" (the packages that can be upgraded
    # directly; the later "explicit targeting" table is ignored) and returns its Ids.
    # Column positions come from the header line, so it does not depend on the OS language.
    # Columns are measured in DISPLAY columns, not characters: winget pads each row to the
    # header by on-screen width, and wide (CJK) characters take two columns each.
    # Anything it cannot read with confidence is counted in Unparsed so the caller can fall back.
    param([string]$Text)

    # Ids look like Publisher.Package (never a pure number followed by a dot, so versions do not
    # match), or a 12-character Microsoft Store id.
    $idPattern = '^(?![0-9]+\.)(?:[A-Za-z0-9][A-Za-z0-9+_\-]*(?:\.[A-Za-z0-9+_\-]+)+|[A-Z0-9]{12})$'

    # Clean the text but KEEP blank lines (a blank line ends the first table).
    $lines = New-Object System.Collections.Generic.List[string]
    foreach ($raw in ([string]$Text -split "`r`n|`n|`r")) {
        $clean = ($raw -replace "`b", '').TrimEnd()
        if ($clean.Trim() -match '^[-\\|/]$') { continue }              # spinner
        if ($clean -match '[█░▒▓]') { continue }     # progress bar
        $lines.Add($clean)
    }

    $ids        = New-Object System.Collections.Generic.List[string]
    $tableFound = $false
    $unparsed   = 0
    $idStart    = -1
    $verStart   = -1
    $inTable    = $false

    for ($i = 0; $i -lt $lines.Count; $i++) {
        $line = [string]$lines[$i]

        if (-not $inTable) {
            if ($i -gt 0 -and $line -match '^-{8,}\s*$') {
                $header = [string]$lines[$i - 1]
                $tokens = [regex]::Matches($header, '\S+')
                if ($tokens.Count -ge 3) {
                    $idStart    = Get-DisplayColumn -Line $header -Index $tokens[1].Index   # 2nd column = Id
                    $verStart   = Get-DisplayColumn -Line $header -Index $tokens[2].Index   # 3rd column = Version
                    $inTable    = $true
                    $tableFound = $true
                }
            }
            continue
        }

        if ([string]::IsNullOrWhiteSpace($line)) { break }   # end of the first table

        $cell = ''
        if ((Get-DisplayColumn -Line $line -Index $line.Length) -gt $verStart) {
            $cell = (Get-DisplaySlice -Line $line -StartCol $idStart -EndCol $verStart).Trim()
        }

        if ($cell -match $idPattern) {
            if (-not ($ids -contains $cell)) { $ids.Add($cell) }
            continue
        }

        # Not an Id cell: either the footer ("3 upgrades available.") or other text, which ends the
        # table, or a real row whose columns are still misaligned.
        $looksLikeRow = $false
        foreach ($token in ($line -split '\s+')) {
            if ($token -match $idPattern) { $looksLikeRow = $true; break }
        }
        if ($looksLikeRow) { $unparsed++ } else { break }
    }

    return [pscustomobject]@{ TableFound = $tableFound; Ids = $ids.ToArray(); Unparsed = $unparsed }
}
