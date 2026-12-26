$ErrorActionPreference = 'Stop'
$exe = Resolve-Path (Join-Path $PSScriptRoot '../dist/WinUI-只读预览-win-x64/WinNetworkWorkbench.WinUI.exe')
$app = Start-Process -FilePath $exe.Path -PassThru
$deadline = [DateTime]::UtcNow.AddSeconds(45)
do {
    Start-Sleep -Milliseconds 300
    $app.Refresh()
    if ($app.HasExited) { throw "应用提前退出，退出码 $($app.ExitCode)" }
    if ([DateTime]::UtcNow -ge $deadline) { throw '等待 WinUI 主窗口超时' }
} until ($app.MainWindowTitle -eq '网络工作台 · WinUI 3')
Start-Sleep -Seconds 3
$app.Refresh()
if ($app.HasExited -or !$app.Responding) { throw '主窗口无响应' }
Write-Output "主窗口响应正常 $($app.MainWindowTitle)"
if (!$app.CloseMainWindow() -or !$app.WaitForExit(10000) -or $app.ExitCode -ne 0) {
    throw '应用未能正常退出'
}
Write-Output "正常退出 $($app.ExitCode)"
