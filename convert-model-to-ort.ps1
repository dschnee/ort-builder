param(
    [Parameter(Mandatory = $true, Position = 0)]
    [string]$ModelPath,                 # e.g. C:\path\to\decoder_vae_iaf_kicks_v1.onnx

    [Parameter(Position = 1)]
    [string]$OutputDir = "./model",     # outputs go here (model.h, model.c, model.ort, model*.config)

    [string]$ExplicitOrtPath            # optional: exact .ort path if you already know it
)

$ErrorActionPreference = "Stop"

function Get-OrtPath {
    param(
        [string]$ModelPath,
        [datetime]$SinceTime
    )

    if ($ExplicitOrtPath) {
        return (Resolve-Path -LiteralPath $ExplicitOrtPath -ErrorAction Stop).Path
    }

    $resolvedIn = Resolve-Path -LiteralPath $ModelPath -ErrorAction Stop
    $fullIn     = $resolvedIn.Path
    $dir        = Split-Path -Path $fullIn -Parent
    $stem       = [System.IO.Path]::GetFileNameWithoutExtension($fullIn)

    $candidate1 = Join-Path $dir "$stem.with_runtime_opt.ort"
    $candidate2 = Join-Path $dir "$stem.ort"

    if (Test-Path -LiteralPath $candidate1) { return (Resolve-Path -LiteralPath $candidate1).Path }
    if (Test-Path -LiteralPath $candidate2) { return (Resolve-Path -LiteralPath $candidate2).Path }

    $latest = Get-ChildItem -LiteralPath $dir -Filter *.ort -Recurse -ErrorAction SilentlyContinue |
              Where-Object { $_.LastWriteTime -ge $SinceTime } |
              Sort-Object LastWriteTime -Descending |
              Select-Object -First 1
    if ($latest) { return $latest.FullName }

    throw "Could not locate a .ort output for '$ModelPath'."
}

function Copy-Configs {
    param(
        [string]$ModelPath,
        [datetime]$SinceTime,
        [string]$DestDir
    )
    $fullIn = (Resolve-Path -LiteralPath $ModelPath).Path
    $dir    = Split-Path -Path $fullIn -Parent
    $stem   = [System.IO.Path]::GetFileNameWithoutExtension($fullIn)

    $cfg1 = Join-Path $dir "$stem.required_operators_and_types.config"
    $cfg2 = Join-Path $dir "$stem.required_operators_and_types.with_runtime_opt.config"

    $found = @()

    if (Test-Path -LiteralPath $cfg1) { $found += (Resolve-Path -LiteralPath $cfg1).Path }
    if (Test-Path -LiteralPath $cfg2) { $found += (Resolve-Path -LiteralPath $cfg2).Path }

    # Fallback: pick the newest matching configs created since the run started (covers temp/subdir cases)
    if ($found.Count -eq 0) {
        $cands = Get-ChildItem -LiteralPath $dir -Recurse -ErrorAction SilentlyContinue `
                 -Include *.required_operators_and_types.config, *.required_operators_and_types.with_runtime_opt.config |
                 Where-Object { $_.LastWriteTime -ge $SinceTime } |
                 Sort-Object LastWriteTime -Descending
        $found = $cands.FullName
    }

    if ($found.Count -eq 0) {
        Write-Warning "No required_operators_and_types config files found."
        return
    }

    foreach ($src in $found) {
        $name = [System.IO.Path]::GetFileName($src)
        $destName = if ($name -like "*.with_runtime_opt.config") {
            "model.required_operators_and_types.with_runtime_opt.config"
        } else {
            "model.required_operators_and_types.config"
        }
        Copy-Item -LiteralPath $src -Destination (Join-Path $DestDir $destName) -Force
        Write-Host "Copied config: $destName"
    }
}

# --- Run ---
$start = Get-Date

# 1) Convert ONNX -> ORT
python -m onnxruntime.tools.convert_onnx_models_to_ort --enable_type_reduction -- `
    "$ModelPath"

# 2) Find the produced .ort
$ortPath = Get-OrtPath -ModelPath $ModelPath -SinceTime $start
Write-Host "Using ORT file: $ortPath"

# 3) Recreate output dir
if (Test-Path -LiteralPath $OutputDir) {
    Remove-Item -LiteralPath $OutputDir -Recurse -Force
}
New-Item -ItemType Directory -Path $OutputDir | Out-Null

# 4) Normalize .ort filename to preserve identifiers based on original model name
$baseName   = [System.IO.Path]::GetFileNameWithoutExtension((Resolve-Path -LiteralPath $ModelPath).Path)  # e.g. decoder_vae_iaf_kicks_v1
$identOrt   = Join-Path $OutputDir "$baseName.ort"   # input to bin2c -> controls identifiers
Copy-Item -LiteralPath $ortPath -Destination $identOrt -Force

# 5) Run bin2c to produce model.h / model.c (filenames), keeping identifiers from input name
$bin2cOutStem = Join-Path $OutputDir "model"         # -> model.h and model.c
python -m bin2c -o "$bin2cOutStem" "$identOrt"

Write-Host "Generated:"
Write-Host "  $($bin2cOutStem).h"
Write-Host "  $($bin2cOutStem).c"
Write-Host "C identifiers are derived from: $($identOrt | Split-Path -Leaf)"

# 6) Copy/standardize config files into ./model/ with 'model...' names
Copy-Configs -ModelPath $ModelPath -SinceTime $start -DestDir $OutputDir

Write-Host "All done. Output directory: $(Resolve-Path -LiteralPath $OutputDir).Path"
