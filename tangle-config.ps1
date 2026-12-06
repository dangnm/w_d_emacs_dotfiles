<#
.SYNOPSIS
  Tangle config.org (this repo) into Doom's config.el on Windows.

.DESCRIPTION
  Finds the Doom private folder and the newest Emacs install automatically,
  backs up the existing config.el to config.el.bak, then runs
  org-babel-tangle-file in batch mode. Restart Emacs afterwards.

  Run from anywhere:
    powershell -NoProfile -ExecutionPolicy Bypass -File H:\w_d_emacs_dotfiles\tangle-config.ps1

.PARAMETER DoomDir
  Doom private folder. Default: $env:DOOMDIR, then ~/.config/doom, then ~/.doom.d.

.PARAMETER Emacs
  Full path to emacs.exe. Default: the newest GNU Emacs found on PATH or under
  H:\Program Files\Emacs or C:\Program Files\Emacs.
#>
param(
    [string]$DoomDir,
    [string]$Emacs
)

$ErrorActionPreference = 'Stop'

# The config.org that sits next to this script
$orgFile = Join-Path $PSScriptRoot 'config.org'
if (-not (Test-Path -LiteralPath $orgFile)) {
    throw "config.org not found next to this script: $orgFile"
}

# Doom private folder, in the same order Doom uses
if (-not $DoomDir) {
    if ($env:DOOMDIR -and (Test-Path -LiteralPath $env:DOOMDIR)) {
        $DoomDir = $env:DOOMDIR
    } elseif (Test-Path -LiteralPath (Join-Path $HOME '.config\doom')) {
        $DoomDir = Join-Path $HOME '.config\doom'
    } elseif (Test-Path -LiteralPath (Join-Path $HOME '.doom.d')) {
        $DoomDir = Join-Path $HOME '.doom.d'
    } else {
        throw 'No Doom private folder found. Pass -DoomDir <path>.'
    }
}
$elFile = Join-Path $DoomDir 'config.el'

# Emacs executable: the newest version found
function Get-EmacsVersion([string]$exe) {
    $line = (& $exe --version 2>$null | Select-Object -First 1)
    if ($line -match 'GNU Emacs (\d+(\.\d+)*)') { return [version]$Matches[1] }
    return $null
}

if (-not $Emacs) {
    $candidates = New-Object System.Collections.Generic.List[string]
    $cmd = Get-Command emacs.exe -ErrorAction SilentlyContinue
    if ($cmd) { $candidates.Add($cmd.Source) }
    foreach ($root in 'H:\Program Files\Emacs', 'C:\Program Files\Emacs') {
        if (Test-Path -LiteralPath $root) {
            Get-ChildItem -LiteralPath $root -Directory -Filter 'emacs-*' -ErrorAction SilentlyContinue | ForEach-Object {
                $exe = Join-Path $_.FullName 'bin\emacs.exe'
                if (Test-Path -LiteralPath $exe) { $candidates.Add($exe) }
            }
        }
    }
    $best = $null
    $bestVer = $null
    foreach ($c in ($candidates | Select-Object -Unique)) {
        $v = Get-EmacsVersion $c
        if ($v -and (-not $bestVer -or $v -gt $bestVer)) { $best = $c; $bestVer = $v }
    }
    if (-not $best) { throw 'emacs.exe not found. Pass -Emacs <path>.' }
    $Emacs = $best
}

$emacsVer = Get-EmacsVersion $Emacs
if (-not $emacsVer) { throw "Not a usable Emacs executable: $Emacs" }

Write-Host "Emacs   : $Emacs (GNU Emacs $emacsVer)"
Write-Host "Source  : $orgFile"
Write-Host "Target  : $elFile"

# Back up the current config.el
if (Test-Path -LiteralPath $elFile) {
    Copy-Item -LiteralPath $elFile -Destination "$elFile.bak" -Force
    Write-Host "Backup  : $elFile.bak"
}

# Elisp needs forward slashes in string literals
$orgElisp = (Resolve-Path -LiteralPath $orgFile).ProviderPath -replace '\\', '/'
$elElisp = [IO.Path]::GetFullPath($elFile) -replace '\\', '/'

$lispFile = Join-Path $env:TEMP "tangle-config-$PID.el"
$lisp = "(require 'org)`n(org-babel-tangle-file `"$orgElisp`" `"$elElisp`" `"emacs-lisp`")`n"
[IO.File]::WriteAllText($lispFile, $lisp, (New-Object System.Text.UTF8Encoding($false)))

$prevPref = $ErrorActionPreference
$ErrorActionPreference = 'Continue'   # Emacs writes warnings to stderr; don't treat them as errors
try {
    $output = & $Emacs -Q --batch -l $lispFile 2>&1
    $code = $LASTEXITCODE
} finally {
    $ErrorActionPreference = $prevPref
    Remove-Item -LiteralPath $lispFile -ErrorAction SilentlyContinue
}

if ($code -ne 0) {
    $output | Select-Object -Last 15 | ForEach-Object { Write-Host $_ }
    throw "Tangle failed (exit code $code)."
}

$summary = $output | Where-Object { $_ -match 'Tangled \d+ code block' } | Select-Object -Last 1
if ($summary) { Write-Host $summary }
Write-Host ("Wrote   : {0} ({1} bytes). Restart Emacs to load it." -f $elFile, (Get-Item -LiteralPath $elFile).Length)
