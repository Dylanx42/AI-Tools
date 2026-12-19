$ErrorActionPreference = "Stop"

function Resolve-Dotnet {
  $cmd = Get-Command dotnet -ErrorAction SilentlyContinue
  if ($cmd) { return $cmd.Source }
  $local = Join-Path $env:LOCALAPPDATA "Microsoft\dotnet\dotnet.exe"
  if (Test-Path $local) { return $local }
  throw "未找到 dotnet 8 SDK。"
}

$dotnet = Resolve-Dotnet
$root = Split-Path -Parent $MyInvocation.MyCommand.Path

Write-Host "==> 1/2 运行离线 xUnit 单元测试与回归套件..." -ForegroundColor Cyan
& $dotnet test (Join-Path $root "tests\WinNetworkWorkbench.Tests\WinNetworkWorkbench.Tests.csproj") --nologo --verbosity normal
if ($LASTEXITCODE -ne 0) { throw "单元测试失败 (exit $LASTEXITCODE)" }

Write-Host "`n==> 2/2 构建应用并执行 --self-check 本机只读自检..." -ForegroundColor Cyan
& $dotnet build (Join-Path $root "src\WinNetworkWorkbench.App\WinNetworkWorkbench.App.csproj") --nologo
if ($LASTEXITCODE -ne 0) { throw "应用构建失败 (exit $LASTEXITCODE)" }

$dll = Join-Path $root "src\WinNetworkWorkbench.App\bin\Debug\net8.0-windows\WinNetworkWorkbench.dll"
$env:DOTNET_ROOT = Split-Path -Parent $dotnet
& $dotnet exec $dll --self-check
if ($LASTEXITCODE -ne 0) { throw "自检失败 (exit $LASTEXITCODE)" }

Write-Host "`n全部测试与自检通过！" -ForegroundColor Green
