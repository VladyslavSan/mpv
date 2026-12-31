# Build and run win-smoke.c against a Windows libmpv-2.dll folder using MSVC.
param(
    [Parameter(Mandatory = $true)][string]$DllDir,
    [Parameter(Mandatory = $true)][string]$MpvIncludeDir,
    [string]$Network = "soft"
)
$ErrorActionPreference = "Stop"

$work = Join-Path ([System.IO.Path]::GetTempPath()) ("vp-win-smoke-" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Force $work | Out-Null
try {
    $dll = Join-Path (Resolve-Path $DllDir) "libmpv-2.dll"
    if (-not (Test-Path $dll)) { throw "libmpv-2.dll not found in $DllDir" }

    # Generate MSVC import library mpv.lib from libmpv-2.dll exports (same as VideoPlayer build.rs).
    $exports = dumpbin.exe /nologo /exports $dll
    if ($LASTEXITCODE -ne 0) { throw "dumpbin.exe failed" }
    $def = Join-Path $work "mpv.def"
    $lines = @("LIBRARY libmpv-2.dll", "EXPORTS")
    foreach ($line in $exports) {
        if ($line -match '^\s+\d+\s+[0-9A-Fa-f]+\s+[0-9A-Fa-f]+\s+(mpv_\w+)') {
            $lines += $Matches[1]
        }
    }
    Set-Content -Path $def -Value $lines -Encoding ASCII
    $lib = Join-Path $work "mpv.lib"
    lib.exe /nologo /machine:x64 "/def:$def" "/out:$lib"
    if ($LASTEXITCODE -ne 0) { throw "lib.exe failed" }

    Copy-Item $dll $work
    $smokeC = Join-Path $PSScriptRoot "win-smoke.c"
    $exe = Join-Path $work "win-smoke.exe"
    cl.exe /nologo /O2 /I $MpvIncludeDir $smokeC "/Fe:$exe" "/Fo:$work\win-smoke.obj" /link $lib
    if ($LASTEXITCODE -ne 0) { throw "cl.exe failed" }

    $scratch = Join-Path $work "scratch"
    New-Item -ItemType Directory -Force $scratch | Out-Null
    & $exe $scratch $Network
    if ($LASTEXITCODE -ne 0) { throw "win-smoke failed ($LASTEXITCODE)" }
} finally {
    Remove-Item -Recurse -Force $work -ErrorAction SilentlyContinue
}
