param(
    [string]$ProjectPath = (Join-Path $PSScriptRoot 'VisioPeer.csproj'),
    [string]$OutputDir = (Join-Path $env:LOCALAPPDATA 'VisioBridge\peer'),
    [string]$DotnetPath = '',
    [string]$IntermediateDir = (Join-Path ([IO.Path]::GetTempPath()) 'VisioPeer-obj')
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$dotnet = $DotnetPath
if ([string]::IsNullOrWhiteSpace($dotnet) -and -not [string]::IsNullOrWhiteSpace($env:VISIO_BRIDGE_DOTNET)) {
    $dotnet = $env:VISIO_BRIDGE_DOTNET
}
if ([string]::IsNullOrWhiteSpace($dotnet) -and -not [string]::IsNullOrWhiteSpace($env:VISIO_BRIDGE_BASE)) {
    $candidate = Join-Path $env:VISIO_BRIDGE_BASE 'sdk-10.0.404\dotnet.exe'
    if ([IO.File]::Exists($candidate)) { $dotnet = $candidate }
}
if ([string]::IsNullOrWhiteSpace($dotnet)) {
    $cmd = Get-Command dotnet -ErrorAction SilentlyContinue
    if ($null -ne $cmd) { $dotnet = $cmd.Source }
}
if ([string]::IsNullOrWhiteSpace($dotnet) -or -not [IO.File]::Exists($dotnet)) {
    throw 'dotnet.exe not found; pass -DotnetPath or set VISIO_BRIDGE_DOTNET / VISIO_BRIDGE_BASE.'
}

$null = [IO.Directory]::CreateDirectory($OutputDir)
$null = [IO.Directory]::CreateDirectory($IntermediateDir)
$inter = $IntermediateDir.TrimEnd('\', '/') + '\'

$buildOut = & $dotnet build $ProjectPath -c Release -o $OutputDir "-p:BaseIntermediateOutputPath=$inter" "-p:MSBuildProjectExtensionsPath=$inter" --nologo 2>&1
if ($LASTEXITCODE -ne 0) {
    throw ($buildOut -join [Environment]::NewLine)
}

$dll = Join-Path $OutputDir 'VisioPeer.dll'
if (-not [IO.File]::Exists($dll)) {
    throw "Build completed without VisioPeer.dll at $dll"
}

[pscustomobject]@{
    BuiltDLL = $dll
    OutputDir = $OutputDir
    IntermediateDir = $inter
} | ConvertTo-Json -Compress
