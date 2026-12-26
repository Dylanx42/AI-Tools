#requires -Version 5.1
[CmdletBinding(PositionalBinding = $false)]
param(
    [switch]$RunTests,
    [switch]$SmokeTest
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT -or ![Environment]::Is64BitProcess) {
    throw '请在 Windows x64 上使用 64 位 PowerShell 构建。'
}

# 测试、编译中间文件和应用产物使用同一个新建目录，不复用以往构建。
$dist = Join-Path $PSScriptRoot 'dist'
foreach ($path in @($PSScriptRoot, $dist)) {
    if ($path -eq $dist -and !(Test-Path -LiteralPath $path)) {
        $null = New-Item -ItemType Directory -Path $path
    }
    $item = Get-Item -LiteralPath $path -Force
    if (!$item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw "拒绝使用链接或非目录路径 $path"
    }
}

$buildId = [Guid]::NewGuid().ToString('N')
$run = Join-Path $dist "winui-x64-$buildId"
$null = New-Item -ItemType Directory -Path $run
$output = Join-Path $run 'app'
$project = Join-Path $PSScriptRoot 'src/WinNetworkWorkbench.WinUI/WinNetworkWorkbench.WinUI.csproj'
$tests = Join-Path $PSScriptRoot 'tests/WinNetworkWorkbench.Tests/WinNetworkWorkbench.Tests.csproj'

Push-Location -LiteralPath $PSScriptRoot
try {
    if ($RunTests) {
        dotnet test $tests -c Release --artifacts-path (Join-Path $run 'test-build') --results-directory (Join-Path $run 'results') --verbosity minimal -- RunConfiguration.TreatNoTestsAsError=true
        if ($LASTEXITCODE -ne 0) { throw "xUnit 测试失败，退出码 $LASTEXITCODE" }
    }

    # 保留 PRI、XAML 和本机运行库，整个 app 目录可一起移动。
    dotnet publish $project -c Release -r win-x64 --self-contained true --artifacts-path (Join-Path $run 'build') -o $output --verbosity quiet
    if ($LASTEXITCODE -ne 0) { throw "WinUI 构建失败，退出码 $LASTEXITCODE" }
}
finally {
    Pop-Location
}

foreach ($name in @(
    'WinNetworkWorkbench.WinUI.exe', 'WinNetworkWorkbench.WinUI.dll', 'WinNetworkWorkbench.WinUI.pri',
    'Microsoft.UI.Xaml.dll', 'coreclr.dll', 'Workbench.ico'
)) {
    $file = Get-Item -LiteralPath (Join-Path $output $name) -Force
    if ($file.PSIsContainer -or ($file.Attributes -band [IO.FileAttributes]::ReparsePoint) -or $file.Length -eq 0) {
        throw "构建产物无效 $name"
    }
}

Write-Host "构建编号 $buildId"
Write-Host "自包含目录 $output"
Get-FileHash -LiteralPath (Join-Path $output 'WinNetworkWorkbench.WinUI.exe') -Algorithm SHA256

if ($SmokeTest) {
    & (Join-Path $PSScriptRoot 'tests/smoke-winui.ps1') -BuildId $buildId
}
