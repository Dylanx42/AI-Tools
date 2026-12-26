#requires -Version 5.1
[CmdletBinding(PositionalBinding = $false)]
param(
    [Parameter(Mandatory)]
    [ValidatePattern('\A[0-9a-f]{32}\z')]
    [string]$BuildId
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# 只接受构建编号，不接收可执行文件路径、任意命令行或进程号。
$root = [IO.Directory]::GetParent($PSScriptRoot).FullName
$dist = Join-Path $root 'dist'
$run = Join-Path $dist "winui-x64-$BuildId"
$output = Join-Path $run 'app'
foreach ($path in @($root, $dist, $run, $output)) {
    $item = Get-Item -LiteralPath $path -Force
    if (!$item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw [IO.InvalidDataException]::new("拒绝使用链接或非目录路径 $path")
    }
}
$exe = Join-Path $output 'WinNetworkWorkbench.WinUI.exe'
$assembly = Join-Path $output 'WinNetworkWorkbench.WinUI.dll'
foreach ($path in @($exe, $assembly)) {
    $item = Get-Item -LiteralPath $path -Force
    if ($item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -or $item.Length -eq 0) {
        throw [IO.InvalidDataException]::new("冒烟目标无效 $path")
    }
}

# 构建脚本每次新建目录并在发布成功后直接调用本脚本。阻止误用旧编号，
# 调用路径和下方的兼容性检查都不能鉴别产物真伪，构建目录必须可信。
$builder = Join-Path $root 'build-winui.ps1'
if (![string]::Equals($MyInvocation.PSCommandPath, $builder, [StringComparison]::OrdinalIgnoreCase)) {
    throw [UnauthorizedAccessException]::new('请通过 build-winui.ps1 -SmokeTest 测试本次新构建。')
}

# 旧预览会忽略参数并进入正常启动流程。先检查托管程序集中的 UTF-16 参数常量。
$bytes = [IO.File]::ReadAllBytes($assembly)
$raw = [Text.Encoding]::ASCII.GetString($bytes)
foreach ($flag in @('--smoke-test', '--smoke-page=')) {
    $literal = [Text.Encoding]::ASCII.GetString([Text.Encoding]::Unicode.GetBytes($flag))
    if (!$raw.Contains($literal)) { throw "未找到合成冒烟参数 $flag，拒绝启动。" }
}

# 启动前加载 UI 自动化依赖。演示窗口标题只用于定位，仍需核对页面内容。
Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes

function Test-SmokeNetworkPage {
    param($Texts)

    $notice = $heading = $sample = $false
    foreach ($element in $Texts) {
        $info = $element.Current
        if ($info.IsOffscreen) { continue }
        if ($info.Name -like '演示模式 · 全部为合成数据*') { $notice = $true }
        if ($info.AutomationId -eq 'Heading' -and $info.Name -eq '网络概览') { $heading = $true }
        # 与 ExitSummary 的整行文案一致，允许 UI 自动化合并排版空格。
        if ($info.Name -cmatch '\A1\s+/\s+2\s+个接口已连接\s+·\s+网络配置只读\s+·\s+示例数据\z') {
            $sample = $true
        }
    }
    return $notice -and $heading -and $sample
}

function Test-SmokeWindow {
    param($App, $Handle)

    try {
        $rootElement = [Windows.Automation.AutomationElement]::FromHandle($Handle)
        if ($null -eq $rootElement) { return $false }
        if ($rootElement.Current.ProcessId -ne $App.Id) {
            throw '无法确认自动化窗口属于本次进程。'
        }
        $textOnly = [Windows.Automation.PropertyCondition]::new(
            [Windows.Automation.AutomationElement]::ControlTypeProperty, [Windows.Automation.ControlType]::Text)
        $texts = $rootElement.FindAll([Windows.Automation.TreeScope]::Descendants, $textOnly)
        return (Test-SmokeNetworkPage -Texts $texts)
    }
    catch [Windows.Automation.ElementNotAvailableException] {
        # 初始化时控件可能被重建，下一轮重新获取整棵控件树。
        return $false
    }
}

function Wait-SmokeNetworkPage {
    param($App, $Timer)

    $timeoutSeconds = 45
    $window = [IntPtr]::Zero
    while ($Timer.Elapsed.TotalSeconds -lt $timeoutSeconds) {
        $App.Refresh()
        if ($App.HasExited) { throw "应用提前退出，退出码 $($App.ExitCode)" }

        $handle = $App.MainWindowHandle
        if ($handle -ne [IntPtr]::Zero -and $App.MainWindowTitle -eq '网络工作台 · WinUI 3') {
            if ($window -eq $handle) {
                if (!$App.Responding) { throw '主窗口无响应。' }
                if ($Timer.Elapsed.TotalSeconds -ge $timeoutSeconds) { break }
                if ((Test-SmokeWindow -App $App -Handle $handle) -and $Timer.Elapsed.TotalSeconds -lt $timeoutSeconds) {
                    return $handle
                }
            }
            $window = $handle
        }
        else { $window = [IntPtr]::Zero }
        Start-Sleep -Milliseconds 250
    }
    throw [TimeoutException]::new("$timeoutSeconds 秒内未在本次主窗口中确认演示提示、网络概览标题和 1 / 2 合成网络摘要。")
}

$start = [Diagnostics.ProcessStartInfo]::new()
$start.UseShellExecute = $false
$start.FileName = $exe
$start.WorkingDirectory = $output
$start.Arguments = '--smoke-test --smoke-page=network'

# 始终持有本次启动返回的进程对象，不按名称、标题或 PID 重新查找。
$app = [Diagnostics.Process]::Start($start)
if ($null -eq $app) { throw '未取得本次启动的进程。' }
try {
    $window = Wait-SmokeNetworkPage -App $app -Timer ([Diagnostics.Stopwatch]::StartNew())

    if (!$app.CloseMainWindow() -or !$app.WaitForExit(10000)) { throw '主窗口未能正常关闭。' }
    if ($app.ExitCode -ne 0) { throw "应用退出码异常 $($app.ExitCode)" }
    Write-Output "已确认合成模式网络概览和示例数据，窗口句柄 $window，退出码 0。"
}
finally {
    try {
        if (!$app.HasExited) {
            try { $app.Kill() }
            catch [InvalidOperationException] { if (!$app.HasExited) { throw } }
            if (!$app.WaitForExit(5000)) { throw '本次启动的进程未在规定时间内退出。' }
        }
    }
    finally { $app.Dispose() }
}
