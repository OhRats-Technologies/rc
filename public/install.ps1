param(
  [switch]$ValidateFunctionsOnly
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# RC installer (Lean binary releases): downloads the single `rc.exe`
# for Windows from the latest GitHub release, verifies it against the
# release SHA256SUMS, and installs it under %LOCALAPPDATA%\OhRats\RC.
# Server mode is the same binary: `rc.exe serve [PORT]`.
if ($ValidateFunctionsOnly) { return }

$Api = if ($env:RC_RELEASE_API) { $env:RC_RELEASE_API } else { 'https://api.github.com/repos/OhRats-Technologies/rc/releases/latest' }
$Root = if ($env:LOCALAPPDATA) { Join-Path $env:LOCALAPPDATA 'OhRats\RC' } else {
  throw 'LOCALAPPDATA is required'
}
$Bin = if ($env:RC_INSTALL_BIN_DIR) { $env:RC_INSTALL_BIN_DIR } else { Join-Path $Root 'bin' }
$Asset = 'rc-windows-amd64.tar.gz'

if ($Api -notlike 'https://*') { throw "release API must be https: $Api" }

$Temp = Join-Path ([IO.Path]::GetTempPath()) ("rc-install-" + [guid]::NewGuid())
New-Item -ItemType Directory -Path $Temp -Force | Out-Null
try {
  $headers = @{ 'User-Agent' = 'rc-installer'; 'Accept' = 'application/vnd.github+json' }
  $release = Invoke-RestMethod -Uri $Api -Headers $headers
  $assetEntry = $release.assets | Where-Object { $_.name -eq $Asset } | Select-Object -First 1
  $sumsEntry = $release.assets | Where-Object { $_.name -eq 'SHA256SUMS' } | Select-Object -First 1
  if ($null -eq $assetEntry) { throw "release asset $Asset not found" }
  if ($null -eq $sumsEntry) { throw 'release SHA256SUMS not found' }
  foreach ($url in @($assetEntry.browser_download_url, $sumsEntry.browser_download_url)) {
    if ($url -notlike 'https://github.com/OhRats-Technologies/rc/releases/download/*') {
      throw "refusing non-release download URL: $url"
    }
  }

  $assetPath = Join-Path $Temp $Asset
  $sumsPath = Join-Path $Temp 'SHA256SUMS'
  Invoke-WebRequest -Uri $assetEntry.browser_download_url -OutFile $assetPath
  Invoke-WebRequest -Uri $sumsEntry.browser_download_url -OutFile $sumsPath

  $expected = $null
  foreach ($line in (Get-Content $sumsPath)) {
    $parts = $line -split '\s+', 2
    if ($parts.Count -eq 2 -and $parts[1].Trim() -eq $Asset) { $expected = $parts[0].ToLowerInvariant() }
  }
  if (-not $expected) { throw "no checksum entry for $Asset" }
  $actual = (Get-FileHash -Path $assetPath -Algorithm SHA256).Hash.ToLowerInvariant()
  if ($actual -ne $expected) { throw "checksum mismatch for $Asset" }

  New-Item -ItemType Directory -Path $Bin -Force | Out-Null
  tar -xzf $assetPath -C $Temp
  $staged = Join-Path $Temp 'rc.exe'
  if (-not (Test-Path $staged)) { throw 'archive does not contain rc.exe' }

  $dest = Join-Path $Bin 'rc.exe'
  if (Test-Path $dest) { Copy-Item $dest "$dest.bak" -Force }
  Copy-Item $staged "$dest.tmp" -Force
  Move-Item "$dest.tmp" $dest -Force

  & $dest version | Out-Null
  if ($LASTEXITCODE -ne 0) { throw 'installed binary failed self-test' }
  Write-Host "installed $dest"
  Write-Host 'server:  rc.exe serve [PORT]'
} finally {
  Remove-Item $Temp -Recurse -Force -ErrorAction SilentlyContinue
}
