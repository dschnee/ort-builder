param(
  [string]$OnnxConfig,
  [ValidateSet('Debug','Release','RelWithDebInfo','MinSizeRel')]
  [string]$BuildType = 'MinSizeRel',
  [switch]$PreferWithRuntimeOpt
)

$ErrorActionPreference = 'Stop'
if ($PSVersionTable.PSVersion.Major -ge 7) { $PSStyle.OutputRendering = 'Host' }

function Find-File {
  param([string]$Path, [string]$ErrMsg)
  if (-not (Test-Path -LiteralPath $Path)) { throw $ErrMsg }
  (Resolve-Path -LiteralPath $Path).Path
}

# --- Script root (PS5-safe) ---
if ($PSScriptRoot) { $ScriptRoot = $PSScriptRoot }
else {
  $ScriptPath = $PSCommandPath; if (-not $ScriptPath) { $ScriptPath = $MyInvocation.MyCommand.Path }
  $ScriptRoot = Split-Path -Path (Resolve-Path -LiteralPath $ScriptPath).Path -Parent
}
Set-Location $ScriptRoot
Write-Host "[INFO] Repo root: $ScriptRoot"

# --- Pick ONNX config from .\model\ by default ---
if (-not $OnnxConfig) {
  $cfgBase = Join-Path $ScriptRoot 'model'
  $cfgStd  = Join-Path $cfgBase 'model.required_operators_and_types.config'
  $cfgOpt  = Join-Path $cfgBase 'model.required_operators_and_types.with_runtime_opt.config'
  if ($PreferWithRuntimeOpt -and (Test-Path -LiteralPath $cfgOpt)) {
    $OnnxConfig = $cfgOpt
  } elseif (Test-Path -LiteralPath $cfgStd) {
    $OnnxConfig = $cfgStd
  } elseif (Test-Path -LiteralPath $cfgOpt) {
    $OnnxConfig = $cfgOpt
  } else {
    throw "[ERROR] No config found in .\model\ (expected model.required_operators_and_types*.config)."
  }
}
$OnnxConfig = (Resolve-Path -LiteralPath $OnnxConfig).Path
Write-Host "[INFO] Using config: $OnnxConfig"
Write-Host "[INFO] Build type:  $BuildType"

# --- Output dir ---
$outDir = Join-Path $ScriptRoot "libs\win-x86_64\$BuildType"
if (-not (Test-Path -LiteralPath $outDir)) { New-Item -ItemType Directory -Path $outDir | Out-Null }

# --- Find Visual Studio (vswhere if available; else scan) ---
function Get-VSInstall {
  $vswhere1 = "$Env:ProgramFiles(x86)\Microsoft Visual Studio\Installer\vswhere.exe"
  $vswhere2 = "$Env:ProgramFiles\Microsoft Visual Studio\Installer\vswhere.exe"
  foreach ($v in @($vswhere1,$vswhere2)) {
    if (Test-Path -LiteralPath $v) {
      $path  = & $v -latest -format value -property installationPath 2>$null
      $line  = & $v -latest -format value -property catalog_productLine 2>$null
      $year  = & $v -latest -format value -property catalog_productLineVersion 2>$null
      if ($path) { return @{ Path=$path; Line=$line -replace 'Dev',''; Year=$year } }
    }
  }
  if ($env:VSINSTALLDIR) { return @{ Path=$env:VSINSTALLDIR.TrimEnd('\'); Line='Visual Studio'; Year='' } }
  $roots = @("$Env:ProgramFiles\Microsoft Visual Studio", "$Env:ProgramFiles(x86)\Microsoft Visual Studio") |
           Where-Object { $_ -and (Test-Path $_) }
  $cands = @()
  foreach ($root in $roots) {
    Get-ChildItem -Path $root -Directory -ErrorAction SilentlyContinue | ForEach-Object {
      $verDir = $_.FullName
      Get-ChildItem -Path $verDir -Directory -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -in 'Community','Professional','Enterprise','BuildTools' } |
        ForEach-Object {
          $inst = $_.FullName
          $lib = Get-ChildItem -Path (Join-Path $inst 'VC\Tools\MSVC') -Directory -ErrorAction SilentlyContinue |
                 Sort-Object Name -Descending |
                 ForEach-Object {
                   $p = Join-Path $_.FullName 'bin\Hostx64\x64\lib.exe'
                   if (Test-Path $p) { return $p }
                 }
          if ($lib) { $cands += @{ Path=$inst; Lib=$lib; Version=(Split-Path $verDir -Leaf) } }
        }
    }
  }
  if ($cands.Count -gt 0) {
    $best = $cands | Sort-Object Version -Descending | Select-Object -First 1
    return @{ Path=$best.Path; Line='Visual Studio'; Year=$best.Version }
  }
  throw "[ERROR] Visual Studio not found. Install VS 2022 Desktop C++ workload."
}
$vs = Get-VSInstall
$vsPath = $vs.Path
$vsLine = $vs.Line
$vsYear = $vs.Year
Write-Host "[INFO] VS: $vsLine $vsYear @ $vsPath"

# --- CMake generator from VS year ---
switch -Regex ($vsYear) {
  '2022' { $cmakeGenerator = 'Visual Studio 17 2022'; break }
  '2019' { $cmakeGenerator = 'Visual Studio 16 2019'; break }
  default { $cmakeGenerator = 'Visual Studio 17 2022' }
}
Write-Host "[INFO] CMake generator: $cmakeGenerator"

# --- Pin, cache, and EXTRACT Eigen locally ---
$EigenCommit = 'e7248b26a1ed53fa030c5c459f7ea095dfd276ac'
$CacheDir = Join-Path $ScriptRoot 'third_party_cache'
if (-not (Test-Path -LiteralPath $CacheDir)) { New-Item -ItemType Directory -Path $CacheDir | Out-Null }
$EigenZip = Join-Path $CacheDir "eigen-$EigenCommit.zip"
if (-not (Test-Path -LiteralPath $EigenZip)) {
  Write-Host "[INFO] Caching Eigen archive locally..."
  $uri = "https://gitlab.com/libeigen/eigen/-/archive/$EigenCommit/eigen-$EigenCommit.zip"
  Invoke-WebRequest -Uri $uri -OutFile $EigenZip -UseBasicParsing
}
$sha1 = (Get-FileHash -Path $EigenZip -Algorithm SHA1).Hash
if (-not $sha1) { throw "[ERROR] Could not compute SHA1 of $EigenZip" }
$EigenFileUri = [System.Uri]::new((Resolve-Path -LiteralPath $EigenZip).Path).AbsoluteUri
Write-Host "[INFO] Using local Eigen: $EigenFileUri"
Write-Host "[INFO] Eigen SHA1:       $sha1"

# Extract Eigen so FetchContent uses local source dir
Add-Type -AssemblyName System.IO.Compression.FileSystem
$EigenSrcDir = Join-Path $CacheDir "eigen-$EigenCommit-src"
if (Test-Path -LiteralPath $EigenSrcDir) {
  Write-Host "[INFO] Clearing existing Eigen source dir $EigenSrcDir"
  Remove-Item -LiteralPath $EigenSrcDir -Recurse -Force
}
Write-Host "[INFO] Extracting Eigen to $EigenSrcDir"
[System.IO.Compression.ZipFile]::ExtractToDirectory((Resolve-Path -LiteralPath $EigenZip).Path, $EigenSrcDir)

# IMPORTANT: point to the inner folder (e.g., eigen-e7248b26a1.../)
$eigenInner = Get-ChildItem -Path $EigenSrcDir -Directory | Select-Object -First 1
$EigenSrc = if ($eigenInner) { $eigenInner.FullName } else { $EigenSrcDir }
Write-Host "[INFO] Eigen source dir: $EigenSrc"

# --- Pin, cache, and EXTRACT ONNX locally (use a tag that works with your ORT) ---
$OnnxTag   = 'v1.18.0'   # change if your ORT requires a different ONNX
$OnnxZipUrl = "https://github.com/onnx/onnx/archive/refs/tags/$OnnxTag.zip"
$OnnxZip    = Join-Path $CacheDir "onnx-$OnnxTag.zip"
$OnnxSrcDir = Join-Path $CacheDir "onnx-$OnnxTag-src"

if (-not (Test-Path -LiteralPath $OnnxZip)) {
  Write-Host "[INFO] Caching ONNX $OnnxTag archive locally..."
  Invoke-WebRequest -Uri $OnnxZipUrl -OutFile $OnnxZip -UseBasicParsing
}

# Extract ONNX (fresh each time to avoid half-extracted zips)
if (Test-Path -LiteralPath $OnnxSrcDir) {
  Write-Host "[INFO] Clearing existing ONNX source dir $OnnxSrcDir"
  Remove-Item -LiteralPath $OnnxSrcDir -Recurse -Force
}
Write-Host "[INFO] Extracting ONNX $OnnxTag to $OnnxSrcDir"
[System.IO.Compression.ZipFile]::ExtractToDirectory((Resolve-Path -LiteralPath $OnnxZip).Path, $OnnxSrcDir)
# The GitHub zip extracts to onnx-$OnnxTag; point to that inner folder
$inner = Get-ChildItem -Path $OnnxSrcDir -Directory | Select-Object -First 1
$OnnxSrc = if ($inner) { $inner.FullName } else { $OnnxSrcDir }
Write-Host "[INFO] ONNX source dir: $OnnxSrc"


# --- Clean prior Eigen fetch so overrides take effect ---
$bt = $BuildType
$depsRoot = Join-Path $ScriptRoot "onnxruntime\build\Windows\$bt\_deps"
$eigenDirs = @(
  (Join-Path $depsRoot 'eigen-subbuild'),
  (Join-Path $depsRoot 'eigen-src'),
  (Join-Path $depsRoot 'eigen-build')
)
foreach ($d in $eigenDirs) {
  if (Test-Path -LiteralPath $d) {
    Write-Host "[INFO] Removing stale $d"
    Remove-Item -LiteralPath $d -Recurse -Force
  }
}

# Clean prior ONNX fetch so our overrides take effect
$onnxDirs = @(
  (Join-Path $depsRoot 'onnx-subbuild'),
  (Join-Path $depsRoot 'onnx-src'),
  (Join-Path $depsRoot 'onnx-build')
)
foreach ($d in $onnxDirs) {
  if (Test-Path -LiteralPath $d) {
    Write-Host "[INFO] Removing stale $d"
    Remove-Item -LiteralPath $d -Recurse -Force
  }
}

# Clean CMake cache for this build type so test targets don't linger
$cmakeBuildRoot = Join-Path $ScriptRoot "onnxruntime\build\Windows\$BuildType"
$toNuke = @(
  (Join-Path $cmakeBuildRoot 'CMakeCache.txt'),
  (Join-Path $cmakeBuildRoot 'CMakeFiles')
)
foreach ($p in $toNuke) {
  if (Test-Path -LiteralPath $p) {
    Write-Host "[INFO] Removing $p"
    Remove-Item -LiteralPath $p -Recurse -Force
  }
}

# --- ORT build.bat (configure+build) ---
$ortRoot  = Join-Path $ScriptRoot 'onnxruntime'
$buildBat = Find-File -Path (Join-Path $ortRoot 'build.bat') -ErrMsg "[ERROR] onnxruntime\build.bat not found."

$args = @(
  "--config=$BuildType",
  "--cmake_generator=`"$cmakeGenerator`"",
  "--parallel",
  "--minimal_build",
  "--disable_ml_ops","--disable_rtti",
  "--include_ops_by_config","$OnnxConfig",
  "--enable_reduced_operator_type_support",
  "--enable_msvc_static_runtime",
  "--skip_tests",

  # 🔒 absolutely disable all test/runner/bench targets
  "--cmake_extra_defines","onnxruntime_BUILD_UNIT_TESTS=OFF",
  "--cmake_extra_defines","onnxruntime_BUILD_TESTS=OFF",
  "--cmake_extra_defines","onnxruntime_ENABLE_TASK_RUNNER=OFF",
  "--cmake_extra_defines","onnxruntime_BUILD_BENCHMARKS=OFF",

  # Policy floor
  "--cmake_extra_defines","CMAKE_POLICY_VERSION_MINIMUM=3.5",

  # Force modern C++ and correct __cplusplus reporting in MSVC
  "--cmake_extra_defines","CMAKE_CXX_STANDARD=17",
  "--cmake_extra_defines","CMAKE_CXX_STANDARD_REQUIRED=ON",
  "--cmake_extra_defines","CMAKE_CXX_EXTENSIONS=OFF",

  # Global/init flags
  "--cmake_extra_defines","CMAKE_CXX_FLAGS_INIT=/std:c++17 /Zc:__cplusplus /permissive-",
  "--cmake_extra_defines","CMAKE_CXX_FLAGS=/std:c++17 /Zc:__cplusplus /permissive-",

  # Per-config overrides (VS generator emits these separately)
  "--cmake_extra_defines","CMAKE_CXX_FLAGS_DEBUG=/std:c++17 /Zc:__cplusplus /permissive-",
  "--cmake_extra_defines","CMAKE_CXX_FLAGS_RELEASE=/std:c++17 /Zc:__cplusplus /permissive-",
  "--cmake_extra_defines","CMAKE_CXX_FLAGS_RELWITHDEBINFO=/std:c++17 /Zc:__cplusplus /permissive-",
  "--cmake_extra_defines","CMAKE_CXX_FLAGS_MINSIZEREL=/std:c++17 /Zc:__cplusplus /permissive-",

  # Use local Eigen & ONNX sources
  "--cmake_extra_defines","FETCHCONTENT_SOURCE_DIR_EIGEN=$EigenSrc",
  "--cmake_extra_defines","FETCHCONTENT_SOURCE_DIR_eigen=$EigenSrc",
  "--cmake_extra_defines","FETCHCONTENT_SOURCE_DIR_ONNX=$OnnxSrc",
  "--cmake_extra_defines","FETCHCONTENT_SOURCE_DIR_onnx=$OnnxSrc",

  # (Optional safety net: harmless if unused)
  "--cmake_extra_defines","EIGEN_URL=$EigenFileUri",
  "--cmake_extra_defines","EIGEN_URL_HASH=SHA1=$sha1",
  "--cmake_extra_defines","eigen_URL=$EigenFileUri",
  "--cmake_extra_defines","eigen_URL_HASH=SHA1=$sha1"
)

Write-Host "[INFO] Running onnxruntime\build.bat ..."
$env:CL = "/std:c++17 /Zc:__cplusplus /permissive- $env:CL"
& $buildBat @args
if ($LASTEXITCODE -ne 0) { throw "[ERROR] onnxruntime\build.bat failed with exit code $LASTEXITCODE." }

# --- Find lib.exe in VS and merge libs ---
function Get-LibExePath {
  param([string]$VsInstall)
  $cand = Get-ChildItem -Path (Join-Path $VsInstall 'VC\Tools\MSVC') -Directory -ErrorAction SilentlyContinue |
          Sort-Object Name -Descending |
          ForEach-Object {
            $p = Join-Path $_.FullName 'bin\Hostx64\x64\lib.exe'
            if (Test-Path -LiteralPath $p) { return $p }
          }
  if (-not $cand) { throw "[ERROR] Could not locate lib.exe under $VsInstall\VC\Tools\MSVC\*\bin\Hostx64\x64" }
  $cand
}
$libExe = Get-LibExePath -VsInstall $vsPath
Write-Host "[INFO] lib.exe: $libExe"

$wd  = Join-Path $ortRoot "build\Windows\$BuildType"
$libOut = Join-Path $outDir 'onnxruntime.lib'
$libs = @(
  Join-Path $wd "$BuildType\$BuildType\onnx.lib",
  Join-Path $wd "$BuildType\$BuildType\onnx_proto.lib",
  Join-Path $wd "$BuildType\$BuildType\onnxruntime_graph.lib",
  Join-Path $wd "$BuildType\$BuildType\onnxruntime_mlas.lib",
  Join-Path $wd "$BuildType\$BuildType\onnxruntime_optimizer.lib",
  Join-Path $wd "$BuildType\$BuildType\onnxruntime_providers.lib",
  Join-Path $wd "$BuildType\$BuildType\onnxruntime_common.lib",
  Join-Path $wd "$BuildType\$BuildType\onnxruntime_session.lib",
  Join-Path $wd "$BuildType\$BuildType\onnxruntime_flatbuffers.lib",
  Join-Path $wd "$BuildType\$BuildType\onnxruntime_test_utils.lib",
  Join-Path $wd "$BuildType\$BuildType\onnxruntime_framework.lib",
  Join-Path $wd "$BuildType\$BuildType\onnxruntime_util.lib",
  Join-Path $wd "$BuildType\$BuildType\onnx_test_data_proto.lib",
  Join-Path $wd "$BuildType\$BuildType\onnx_test_runner_common.lib",
  Join-Path $wd "_deps\re2-build\$BuildType\re2.lib",
  Join-Path $wd "_deps\protobuf-build\$BuildType\$(if ($BuildType -eq 'Debug') {'libprotobuf-lited.lib'} else {'libprotobuf-lite.lib'})",
  Join-Path $wd "_deps\abseil_cpp-build\absl\hash\$BuildType\absl_hash.lib",
  Join-Path $wd "_deps\abseil_cpp-build\absl\hash\$BuildType\absl_city.lib",
  Join-Path $wd "_deps\abseil_cpp-build\absl\hash\$BuildType\absl_low_level_hash.lib",
  Join-Path $wd "_deps\abseil_cpp-build\absl\base\$BuildType\absl_throw_delegate.lib",
  Join-Path $wd "_deps\abseil_cpp-build\absl\base\$BuildType\absl_raw_logging_internal.lib",
  Join-Path $wd "_deps\abseil_cpp-build\absl\container\$BuildType\absl_raw_hash_set.lib"
)
$missing = @()
$libArgs = @("/OUT:$libOut")
foreach ($p in $libs) {
  if (Test-Path -LiteralPath $p) { $libArgs += $p } else { $missing += $p }
}
if ($missing.Count -gt 0) {
  Write-Warning "Some libs not found; continuing with existing ones:"
  $missing | ForEach-Object { Write-Warning "  $_" }
}
Write-Host "[INFO] Creating $libOut"
& $libExe @libArgs
if ($LASTEXITCODE -ne 0) { throw "[ERROR] lib.exe failed with exit code $LASTEXITCODE." }

Write-Host "`n[SUCCESS] Combined library at $libOut"
