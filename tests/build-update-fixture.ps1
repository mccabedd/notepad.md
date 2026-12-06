# Builds a TEST copy of notepad.md that reads update fixtures (cargo feature update-fixture), with a
# temporary version, in an isolated copy of the sources. The repository, its version numbers and the
# distribution exe in src-tauri\target are never touched.
#
#   powershell -ExecutionPolicy Bypass -File tests\build-update-fixture.ps1 -Version 2.1.7 -Out F:\nmd-fixture\A
#   powershell -ExecutionPolicy Bypass -File tests\build-update-fixture.ps1 -Version 2.1.8 -Out F:\nmd-fixture\B
#
# Output: <Out>\notepad.md.exe. Test builds are for update tests only: never distribute them.
param(
    [Parameter(Mandatory)][string]$Version,
    [Parameter(Mandatory)][string]$Out,
    [string]$Work = 'F:\nmd-fixture-build', # the isolated source copy
    [string]$TargetDir = 'F:\nmd-fixture-target' # its own cargo target folder
)
$ErrorActionPreference = 'Stop'
if ($Version -notmatch '^\d+\.\d+\.\d+$') { throw "Version must be X.Y.Z" }
$repo = Split-Path $PSScriptRoot -Parent
$cargo = (Get-Command cargo -ErrorAction SilentlyContinue).Source
if (-not $cargo) { $cargo = "$env:USERPROFILE\.cargo\bin\cargo.exe" }

# Fresh copy of what the build reads (sources, UI, icons, lock file); no target, no git.
if (Test-Path $Work) {
    if ((Get-Item $Work).Attributes -band [IO.FileAttributes]::ReparsePoint) { throw "$Work is a link" }
    Remove-Item $Work -Recurse -Force
}
New-Item -ItemType Directory -Force "$Work\src-tauri", "$Work\ui" | Out-Null
robocopy "$repo\src-tauri" "$Work\src-tauri" /E /XD target gen /XJ /NFL /NDL /NJH /NJS /NP | Out-Null
if ($LASTEXITCODE -ge 8) { throw "copy of src-tauri failed ($LASTEXITCODE)" }
robocopy "$repo\ui" "$Work\ui" /E /XJ /NFL /NDL /NJH /NJS /NP | Out-Null
if ($LASTEXITCODE -ge 8) { throw "copy of ui failed ($LASTEXITCODE)" }

# The temporary version, in the copy only.
$cargoToml = "$Work\src-tauri\Cargo.toml"
$t = [IO.File]::ReadAllText($cargoToml)
$t2 = [regex]::Replace($t, '(?m)^version = "[^"]+"', "version = `"$Version`"", 1)
if ($t2 -eq $t -and $t -notmatch "(?m)^version = `"$Version`"") { throw "version not found in Cargo.toml" }
[IO.File]::WriteAllText($cargoToml, $t2)
$conf = "$Work\src-tauri\tauri.conf.json"
$c = [IO.File]::ReadAllText($conf)
$c = [regex]::Replace($c, '"version":\s*"[^"]+"', "`"version`": `"$Version`"", 1)
[IO.File]::WriteAllText($conf, $c)

Push-Location "$Work\src-tauri"
try {
    $env:CARGO_TARGET_DIR = $TargetDir
    & $cargo build --release --features update-fixture
    if ($LASTEXITCODE) { throw "cargo build failed ($LASTEXITCODE)" }
} finally {
    Remove-Item Env:CARGO_TARGET_DIR -ErrorAction SilentlyContinue
    Pop-Location
}
New-Item -ItemType Directory -Force $Out | Out-Null
Copy-Item "$TargetDir\release\notepad-md.exe" "$Out\notepad.md.exe" -Force
"Test build v$Version (update-fixture): $Out\notepad.md.exe"
"SHA-256: $((Get-FileHash "$Out\notepad.md.exe" -Algorithm SHA256).Hash)"
