$ErrorActionPreference = 'Stop'
$project = Join-Path $PSScriptRoot 'src/WinNetworkWorkbench.WinUI/WinNetworkWorkbench.WinUI.csproj'
$output = Join-Path $PSScriptRoot 'dist/WinUI-只读预览-win-x64'
$artifacts = Join-Path $PSScriptRoot 'obj/winui-single'
dotnet publish $project -c Release --artifacts-path $artifacts -o $output `
    -p:PublishSingleFile=true -p:IncludeAllContentForSelfExtract=true -p:EnableCompressionInSingleFile=true `
    -p:DebugType=none -p:DebugSymbols=false
if ($LASTEXITCODE -ne 0) { throw 'WinUI 发布失败' }
$exe = Join-Path $output 'WinNetworkWorkbench.WinUI.exe'
if (!(Test-Path -LiteralPath $exe) -or @(Get-ChildItem $output -Force).Count -ne 1) { throw '请检查发布目录，应只有一个 EXE' }
Get-FileHash $exe -Algorithm SHA256
