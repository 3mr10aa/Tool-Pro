<#
    Palette declaration gate for AMR_Windows_Utility_V1.ps1.

    Why this exists: the light theme converts dark colours to light ones. A colour the palette owns resolves to a
    declared light value; a colour it does not own falls through to a generic curve that cannot tell a fill from a
    border, so every dark neutral lands on the same near-white plate. That is how a list background, a header border
    and the green install button all painted one grey, and nothing said so except a warning line in the log.

    The rule from here on: a colour literal that can reach the deck brush path must have a palette entry. This script
    is the build gate for that rule. It reads the script with the PowerShell parser (it never runs it), so it works on
    any machine, Windows or not, and it exits 1 when the rule is broken.

    Run it directly:   powershell -File Test-PaletteDeclaration.ps1
    It is also called by PUBLISH_TO_GITHUB.ps1 before a release is published.

    The BASELINE below is the set of literals that were already undeclared when this gate was added (2026-12-05, the
    A1Q fix). They are listed, not hidden, and they are the next decision: each one needs a role and a light value
    from Amr before it can leave the list. This list may only ever SHRINK. Adding a literal to it is the one thing
    this gate exists to prevent.
#>
[CmdletBinding()]
param(
    [string]$Path = (Join-Path $PSScriptRoot 'AMR_Windows_Utility_V1.ps1')
)

$ErrorActionPreference = 'Stop'

$script:BaselineUndeclared = @(
    '000000','071827','0A3A66','0B1522','0E1117','0E7490','10182A','101D30','111823','121826','121A28','122C78',
    '123A5C','141B27','14202E','14324A','157A94','16379A','163A8A','173653','18181B','18212E','182638','18283F',
    '191C21','1A2030','1A2634','1B2536','1B2A3B','1B3FA0','1D4F8A','1E4264','1F4560','1F4FB8','202B3A','202C3A',
    '22303F','2350B8','24506F','285B83','2874C7','293746','2A4468','2A5B80','2E4056','2E4A6B','2F5E85','2F63DB',
    '2F6690','2F6DB4','303846','334459','36516A','38BDF8','3A342B','3A6FE0','3F6FE0','3F7CAE','475569','4A6A8C',
    '4E5866','4E5F74','526176','55B9FF','5AADEB','5B84A8','5B8CF5','5B9BD0','7C0F0C','7F1624','7FA8C8','808A9E',
    '8194AA','8FA3B8','8FB8E8','93120F','94A3B8','9BD5FF','9CC0D8','9CC4E0','A52030','A81616','B30909','B52A38',
    'B8303F','B8CDE4','B9CFDF','C22A3C','C4E7FF','C7DDF4','C81E1E','C9D3E6','CBD5E1','CBDDEB','D5E1EE','D9DBDE',
    'DC2626','DCE8F2','E2EAF3','E3CB9B','E3E9EF','E4EBF4','E5646B','E5F1FF','E9D8B5','EAEBED','EAF1F9','EAFBFF',
    'ECF1F7','F2808A','F2CDD0','F2F5FA','F3E8D2','F4EAD5','F4F7FA','F5F9FE','F7FBFF','F87171','F8FAFC','FBBF24',
    'FFC2C6','FFD9DC','FFFFFF'
)

# The functions whose literals can end up in a deck brush. A literal written inside one of these is in scope.
$script:DeckFunctionPattern = 'Deck|Glass'
# Functions that take a colour literal and hand it to the brush or the conversion. A literal passed straight to one
# of these is in scope wherever the call sits.
$script:BrushEntryPoints = @(
    'Get-AMRDeckBrush', 'Get-AMRDeckColor', 'New-AMRDeckBrush', 'Convert-AMRDeckLightHex',
    'Convert-AMRDeckLiveBrush', 'Set-AMRDeckLiveColor', 'New-AMRGlassBrush'
)

function Get-TableKeys {
    param($Ast, [string]$Name)
    $assign = $Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.AssignmentStatementAst] }, $true) |
        Where-Object { $_.Left.Extent.Text -eq $Name } | Select-Object -First 1
    if ($null -eq $assign) { return @() }
    $right = $assign.Right
    if ($right -is [System.Management.Automation.Language.CommandExpressionAst]) { $right = $right.Expression }
    if (-not ($right -is [System.Management.Automation.Language.HashtableAst])) { return @() }
    return @($right.KeyValuePairs | ForEach-Object {
        if ($_.Item1 -is [System.Management.Automation.Language.StringConstantExpressionAst]) { $_.Item1.Value.ToUpperInvariant() }
    })
}

function Get-RgbKey {
    param([string]$Literal)
    $rgb = $Literal.Substring(1)
    if ($rgb.Length -eq 8) { $rgb = $rgb.Substring(2) }
    return $rgb.ToUpperInvariant()
}

if (-not (Test-Path -LiteralPath $Path)) {
    Write-Host ('Palette gate: the script was not found at ' + $Path) -ForegroundColor Red
    exit 1
}

$tokens = $null
$parseErrors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$tokens, [ref]$parseErrors)
if ($parseErrors.Count -gt 0) {
    Write-Host ('Palette gate: the script does not parse (' + $parseErrors.Count + ' error(s)), so it cannot be checked.') -ForegroundColor Red
    $parseErrors | Select-Object -First 5 | ForEach-Object { Write-Host ('  line ' + $_.Extent.StartLineNumber + ': ' + $_.Message) }
    exit 1
}

$declared = @{}
foreach ($table in @('$script:AMRPaletteDark', '$script:AMRPaletteLight', '$script:AMRPaletteLightFromDark')) {
    foreach ($key in (Get-TableKeys -Ast $ast -Name $table)) { $declared[$key] = $table }
}

$baseline = @{}
foreach ($key in $script:BaselineUndeclared) { $baseline[$key] = $true }

# Every colour literal that can reach the brush path, with the first place it was found.
$found = @{}
$functions = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true) |
    Where-Object { $_.Name -match $script:DeckFunctionPattern }
foreach ($function in $functions) {
    foreach ($literal in $function.FindAll({ param($n) $n -is [System.Management.Automation.Language.StringConstantExpressionAst] }, $true)) {
        if ($literal.Value -notmatch '^#[0-9A-Fa-f]{6}([0-9A-Fa-f]{2})?$') { continue }
        $key = Get-RgbKey $literal.Value
        if (-not $found.ContainsKey($key)) {
            $found[$key] = $function.Name + ' line ' + $literal.Extent.StartLineNumber
        }
    }
}
# A literal handed straight to a brush entry point, wherever that call sits.
$calls = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true)
foreach ($call in $calls) {
    $name = $call.GetCommandName()
    if ($null -eq $name -or $script:BrushEntryPoints -notcontains $name) { continue }
    foreach ($element in $call.CommandElements) {
        if (-not ($element -is [System.Management.Automation.Language.StringConstantExpressionAst])) { continue }
        if ($element.Value -notmatch '^#[0-9A-Fa-f]{6}([0-9A-Fa-f]{2})?$') { continue }
        $key = Get-RgbKey $element.Value
        if (-not $found.ContainsKey($key)) {
            $found[$key] = $name + ' line ' + $element.Extent.StartLineNumber
        }
    }
}

$violations = @()
$baselined = @()
foreach ($key in ($found.Keys | Sort-Object)) {
    if ($declared.ContainsKey($key)) { continue }
    if ($baseline.ContainsKey($key)) { $baselined += $key } else { $violations += $key }
}
$stale = @($script:BaselineUndeclared | Where-Object { $declared.ContainsKey($_) } | Sort-Object)

Write-Host ''
Write-Host 'Palette declaration gate' -ForegroundColor Cyan
Write-Host ('  script          ' + $Path)
Write-Host ('  declared roles  ' + $declared.Count + ' (dark, light, and light-from-dark tables)')
Write-Host ('  deck literals   ' + $found.Count + ' distinct colour literals can reach the brush path')
Write-Host ('  undeclared      ' + ($baselined.Count + $violations.Count) + ' (baseline ' + $script:BaselineUndeclared.Count + ')')

if ($stale.Count -gt 0) {
    Write-Host ''
    Write-Host ('These baseline entries are declared now and can be removed from the baseline: ' + ($stale -join ', ')) -ForegroundColor DarkYellow
}

if ($violations.Count -gt 0) {
    Write-Host ''
    Write-Host ('FAILED: ' + $violations.Count + ' colour literal(s) can reach the deck brush path and have no palette entry.') -ForegroundColor Red
    Write-Host 'Add each one to $script:AMRPaletteLight (and to $script:AMRPalettePlateRoles if it paints a surface), or remove the literal.' -ForegroundColor Red
    foreach ($key in $violations) {
        Write-Host ('  #' + $key + '   first used in ' + $found[$key]) -ForegroundColor Red
    }
    Write-Host ''
    exit 1
}

Write-Host ''
Write-Host 'PASSED: every colour literal reaching the deck brush path is either declared or on the baseline.' -ForegroundColor Green
exit 0
