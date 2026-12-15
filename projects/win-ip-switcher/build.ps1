param(
  [switch]$FrameworkDependent,
  [switch]$SingleFile,
  [switch]$PortableZip,
  [string]$Version = "2.5.0-beta.1",
  [string]$Configuration = "Release"
)

$ErrorActionPreference = "Stop"

function Resolve-Dotnet {
  $cmd = Get-Command dotnet -ErrorAction SilentlyContinue
  if ($cmd) { return $cmd.Source }
  $local = Join-Path $env:LOCALAPPDATA "Microsoft\dotnet\dotnet.exe"
  if (Test-Path $local) { return $local }
  throw "未找到 dotnet 8 SDK，请先安装 .NET 8 SDK。"
}

$dotnet = Resolve-Dotnet
$root = Split-Path -Parent $MyInvocation.MyCommand.Path
$dist = if ($PortableZip) { Join-Path $root "dist\portable" } else { Join-Path $root "dist\WinNetworkWorkbench" }
if ($PortableZip -and (Test-Path $dist)) { Remove-Item $dist -Recurse -Force }

Write-Host "==> 正在构建并发布 Windows 网络工作台 ($Configuration)..." -ForegroundColor Cyan
$pubArgs = @(
  "publish",
  (Join-Path $root "src\WinNetworkWorkbench.App\WinNetworkWorkbench.App.csproj"),
  "-c", $Configuration,
  "-r", "win-x64",
  "-o", $dist,
  "--nologo"
)

if ($FrameworkDependent) {
  $pubArgs += @("--self-contained", "false")
} else {
  $pubArgs += @("--self-contained", "true")
}
if ($SingleFile -or $PortableZip) {
  $pubArgs += @(
    "-p:PublishSingleFile=true",
    "-p:IncludeNativeLibrariesForSelfExtract=true",
    "-p:EnableCompressionInSingleFile=true",
    "-p:DebugType=none",
    "-p:DebugSymbols=false"
  )
}

& $dotnet @pubArgs
if ($LASTEXITCODE -ne 0) { throw "发布失败 (exit $LASTEXITCODE)" }

$exe = Join-Path $dist "WinNetworkWorkbench.exe"
Write-Host "==> 运行发布版只读自检 (--self-check)..." -ForegroundColor Cyan
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$OutputEncoding = [System.Text.Encoding]::UTF8
$selfCheckOutput = & $exe --self-check | Out-String
$code = $LASTEXITCODE
Write-Host $selfCheckOutput.TrimEnd()
if ($code -ne 0) { throw "自检失败 (exit $code)" }

if ($PortableZip) {
  Get-ChildItem -Path $dist -Filter "*.xml" -ErrorAction SilentlyContinue | Remove-Item -Force
  Copy-Item (Join-Path $root "README.md") (Join-Path $dist "README.md") -Force
  $zipName = "WinNetworkWorkbench-$Version-win-x64-portable.zip"
  $zipPath = Join-Path $root "dist\$zipName"
  if (Test-Path $zipPath) { Remove-Item $zipPath -Force }
  Compress-Archive -Path "$dist\*" -DestinationPath $zipPath -CompressionLevel Optimal
  $hash = (Get-FileHash -Path $zipPath -Algorithm SHA256).Hash.ToLowerInvariant()
  $shaPath = "$zipPath.sha256"
  "$hash  $zipName" | Set-Content -Path $shaPath -Encoding ascii
  $sizeMb = [math]::Round((Get-Item $zipPath).Length / 1MB, 2)
  Write-Host "`n免安装便携包已生成：$zipPath ($sizeMb MB)" -ForegroundColor Green
  Write-Host "SHA256 ($shaPath): $hash" -ForegroundColor Green
} else {
  Write-Host "`n构建完成！可直接双击运行：$exe" -ForegroundColor Green
}
