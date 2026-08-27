param(
    [string]$ModelSimBin = "G:\modeltech64_2020.4\win64",
    [string]$Dataset = ""
)

$ErrorActionPreference = "Stop"
$ProjectRoot = Split-Path -Parent $PSScriptRoot
$RunRoot = Join-Path ([System.IO.Path]::GetTempPath()) (
    "lenet-modelsim-{0}" -f $PID
)

function Invoke-ModelSimTest {
    param(
        [string]$Name,
        [string[]]$Sources,
        [string]$Top,
        [string[]]$PlusArgs = @(),
        [switch]$NeedsVectors,
        [string[]]$DataFiles = @(),
        [string]$RequiredPass = "PASS"
    )

    $TestRoot = Join-Path $RunRoot $Name
    New-Item -ItemType Directory -Force -Path $TestRoot | Out-Null
    if ($NeedsVectors) {
        Copy-Item (Join-Path $PSScriptRoot "lenet_gray.hex") $TestRoot
        Copy-Item (Join-Path $PSScriptRoot "lenet_weights.hex") $TestRoot
    }
    foreach ($DataFile in $DataFiles) {
        Copy-Item (Join-Path $PSScriptRoot $DataFile) $TestRoot
    }

    Push-Location $TestRoot
    try {
        & (Join-Path $ModelSimBin "vlib.exe") work
        if ($LASTEXITCODE -ne 0) { throw "${Name}: vlib failed" }

        & (Join-Path $ModelSimBin "vlog.exe") @Sources
        if ($LASTEXITCODE -ne 0) { throw "${Name}: vlog failed" }

        $Output = & (Join-Path $ModelSimBin "vsim.exe") -c $Top @PlusArgs `
            -do "run -all; quit -f" 2>&1
        $SimExit = $LASTEXITCODE
        $Output | ForEach-Object { Write-Host $_ }
        $OutputText = $Output -join "`n"
        if ($SimExit -ne 0 -or $OutputText -match "FAIL") {
            throw "${Name}: simulation failed"
        }
        if ($OutputText -notmatch [regex]::Escape($RequiredPass)) {
            throw "${Name}: simulation ended without the required PASS marker"
        }
    }
    finally {
        Pop-Location
    }
}

New-Item -ItemType Directory -Force -Path $RunRoot | Out-Null
python (Join-Path $PSScriptRoot "generate_lenet_vectors.py")
if ($LASTEXITCODE -ne 0) { throw "LeNet vector generation failed" }
if (-not $Dataset) {
    $WorkspaceRoot = Split-Path -Parent $ProjectRoot
    $Dataset = Join-Path $WorkspaceRoot "lenet\Dataset"
}
python (Join-Path $PSScriptRoot "generate_lenet_multivector_vectors.py") $Dataset
if ($LASTEXITCODE -ne 0) { throw "LeNet multivector generation failed" }

$RgmiiSources = @(
    (Join-Path $ProjectRoot "rtl\eth_top\gmii_to_rgmii\rgmii_tx.v"),
    (Join-Path $ProjectRoot "rtl\eth_top\gmii_to_rgmii\rgmii_rx.v"),
    (Join-Path $ProjectRoot "rtl\eth_top\gmii_to_rgmii\rgmii_rx_1g.v"),
    (Join-Path $ProjectRoot "rtl\eth_top\gmii_to_rgmii\gmii_to_rgmii.v")
)

Invoke-ModelSimTest "gray" @(
    (Join-Path $ProjectRoot "rtl\image_gray_32x32.v"),
    (Join-Path $PSScriptRoot "image_gray_32x32_tb.v")
) "image_gray_32x32_tb"

Invoke-ModelSimTest "speed" @(
    (Join-Path $ProjectRoot "rtl\eth_speed_ctrl.v"),
    (Join-Path $PSScriptRoot "eth_speed_ctrl_tb.v")
) "eth_speed_ctrl_tb"

Invoke-ModelSimTest "rgmii100" ($RgmiiSources + @(
    (Join-Path $PSScriptRoot "rgmii_100m_tb.v")
)) "rgmii_100m_tb"

Invoke-ModelSimTest "rgmii1g" ($RgmiiSources + @(
    (Join-Path $PSScriptRoot "rgmii_1g_tb.v")
)) "rgmii_1g_tb"

Invoke-ModelSimTest "core" @(
    (Join-Path $ProjectRoot "rtl\lenet_accel.v"),
    (Join-Path $PSScriptRoot "lenet_accel_tb.v")
) "lenet_accel_tb" -NeedsVectors

Invoke-ModelSimTest "core_stall" @(
    (Join-Path $ProjectRoot "rtl\lenet_accel.v"),
    (Join-Path $PSScriptRoot "lenet_accel_tb.v")
) "lenet_accel_tb" -PlusArgs @("+STALL_FIFO") -NeedsVectors

Invoke-ModelSimTest "core_multivector" @(
    (Join-Path $ProjectRoot "rtl\lenet_accel.v"),
    (Join-Path $PSScriptRoot "lenet_accel_multivector_tb.v")
) "lenet_accel_multivector_tb" -DataFiles @(
    "lenet_weights.hex",
    "lenet_multivector_gray.hex",
    "lenet_multivector_expected.hex"
) -RequiredPass "PASS: all 12 multivectors"

Invoke-ModelSimTest "udp_app" @(
    (Join-Path $ProjectRoot "rtl\lenet_udp_app.v"),
    (Join-Path $PSScriptRoot "lenet_udp_app_tb.v")
) "lenet_udp_app_tb"

Write-Host "PASS: all ModelSim regressions"
