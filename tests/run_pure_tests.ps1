# Pure-logic tests for the detectors. They have no Flixel/OpenFL dependency, so compile them
# against a clean class path in TEMP (source/import.hx would otherwise pull in the game libs).
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$tmp = Join-Path ([System.IO.Path]::GetTempPath()) 'kathy-compat-pure-tests'
if (Test-Path $tmp) { Remove-Item -Recurse -Force $tmp }
$pkg = Join-Path $tmp 'psychlua\compat'
New-Item -ItemType Directory -Force -Path $pkg | Out-Null
foreach ($f in 'CompatDetect.hx','CompatData.hx','BarMath.hx') {
    Copy-Item (Join-Path $root "source\psychlua\compat\$f") (Join-Path $pkg $f)
}
Push-Location $root
try {
    haxe -cp $tmp -cp tests -main TestCompatDetect --interp
    exit $LASTEXITCODE
} finally { Pop-Location }
