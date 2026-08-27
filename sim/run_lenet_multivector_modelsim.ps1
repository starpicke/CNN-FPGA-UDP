param(
    [string]$Dataset = "",
    [string]$ModelSimBin = "G:\modeltech64_2020.4\win64"
)

$ErrorActionPreference = "Stop"
$ProjectRoot = Split-Path -Parent $PSScriptRoot
if (-not $Dataset) {
    $WorkspaceRoot = Split-Path -Parent $ProjectRoot
    $Dataset = Join-Path $WorkspaceRoot "lenet\Dataset"
}

python (Join-Path $PSScriptRoot "generate_lenet_multivector_vectors.py") $Dataset
if ($LASTEXITCODE -ne 0) { throw "multivector generation failed" }

$RunRoot = Join-Path ([System.IO.Path]::GetTempPath()) (
    "lenet-multivector-modelsim-{0}" -f $PID
)
New-Item -ItemType Directory -Force -Path $RunRoot | Out-Null
Copy-Item (Join-Path $PSScriptRoot "lenet_weights.hex") $RunRoot
Copy-Item (Join-Path $PSScriptRoot "lenet_multivector_gray.hex") $RunRoot
Copy-Item (Join-Path $PSScriptRoot "lenet_multivector_expected.hex") $RunRoot

Push-Location $RunRoot
try {
    & (Join-Path $ModelSimBin "vlib.exe") work
    if ($LASTEXITCODE -ne 0) { throw "vlib failed" }

    & (Join-Path $ModelSimBin "vlog.exe") `
        (Join-Path $ProjectRoot "rtl\lenet_accel.v") `
        (Join-Path $PSScriptRoot "lenet_accel_multivector_tb.v")
    if ($LASTEXITCODE -ne 0) { throw "vlog failed" }

    $Output = & (Join-Path $ModelSimBin "vsim.exe") -c `
        lenet_accel_multivector_tb -do "run -all; quit -f" 2>&1
    $Output | ForEach-Object { Write-Host $_ }
    $OutputText = $Output -join [Environment]::NewLine
    if ($LASTEXITCODE -ne 0 -or $OutputText -match "FAIL") {
        throw "multivector simulation failed"
    }
    if ($OutputText -notmatch "PASS: all 12 multivectors") {
        throw "multivector simulation ended without its final PASS marker"
    }
}
finally {
    Pop-Location
}
