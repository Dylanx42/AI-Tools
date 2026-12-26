#requires -Version 5.1
# GitHub 生成的临时脚本可能是无 BOM 的 UTF-8。中文用例由本文件以 UTF-8 BOM 提供。
[CmdletBinding()]
param([Parameter(Mandatory)][ValidateSet('Inputs','Page','Timing')][string]$Case)
$ErrorActionPreference = 'Stop'

if ($Case -eq 'Inputs') {
    $smoke = './tests/smoke-winui.ps1'
    $id = [Guid]::NewGuid().ToString('N')
    try {
        & $smoke -BuildId "$id/../app"
        throw '未拒绝非法构建编号。'
    } catch [System.Management.Automation.ParameterBindingException] { }

    # 仅在本次 CI 的新目录内创建合成文件和指向同级目录的联接，不使用真实应用。
    $dist = (New-Item -ItemType Directory -Path 'dist').FullName
    $run = (New-Item -ItemType Directory -Path "$dist/winui-x64-$id").FullName
    $target = New-Item -ItemType Directory -Path "$run/fixture"
    $null = New-Item -ItemType Junction -Path "$run/app" -Target $target.FullName
    try {
        & $smoke -BuildId $id
        throw '未拒绝联接目录。'
    } catch [System.IO.InvalidDataException] { }

    $id = [Guid]::NewGuid().ToString('N')
    $app = (New-Item -ItemType Directory -Path "$dist/winui-x64-$id/app").FullName
    foreach ($extension in 'exe', 'dll') {
        $null = New-Item -ItemType File -Path "$app/WinNetworkWorkbench.WinUI.$extension"
    }
    try {
        & $smoke -BuildId $id
        throw '未拒绝空产物。'
    } catch [System.IO.InvalidDataException] { }

    # 即使文件非空，也应在读取程序集和启动进程之前拒绝直接调用。
    $id = [Guid]::NewGuid().ToString('N')
    $app = (New-Item -ItemType Directory -Path "$dist/winui-x64-$id/app").FullName
    foreach ($extension in 'exe', 'dll') {
        $null = New-Item -ItemType File -Path "$app/WinNetworkWorkbench.WinUI.$extension" -Value 'fixture'
    }
    try {
        & $smoke -BuildId $id
        throw '未拒绝手动指定已有构建编号。'
    } catch [System.UnauthorizedAccessException] {
        if ($_.Exception.Message -notlike '*build-winui.ps1 -SmokeTest*') { throw }
    }
}

if ($Case -eq 'Page') {
    # 只提取脚本自身的判定函数，不调用启动逻辑。
    $ast = (Get-Command ./tests/smoke-winui.ps1).ScriptBlock.Ast
    $check = $ast.Find({
        param($node)
        $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Test-SmokeNetworkPage'
    }, $false).Body.GetScriptBlock()
    $notice = @{ Current = @{ Name = '演示模式 · 全部为合成数据，不访问网络或保存设置'; IsOffscreen = $false } }
    $page = @{ Current = @{ AutomationId = 'Heading'; Name = '网络概览'; IsOffscreen = $false } }
    $summary = '1 / 2 个接口已连接     ·     网络配置只读     ·     示例数据'
    $data = @{ Current = @{ Name = $summary; IsOffscreen = $false } }
    if (!(& $check -Texts @($notice, $page, $data))) { throw '完整合成页被拒绝。' }
    if (& $check -Texts @($page, $data)) { throw '缺少演示提示仍通过。' }
    if (& $check -Texts @($notice, $page)) { throw '缺少数据仍通过。' }
    foreach ($count in '1 / 1', '0 / 2', '2 / 2', '1 / 20', '11 / 2') {
        $data.Current.Name = $summary.Replace('1 / 2', $count)
        if (& $check -Texts @($notice, $page, $data)) { throw "错误接口数 $count 仍通过。" }
    }
    $data.Current.Name = $summary.Replace('示例数据', '12:00:00 更新')
    if (& $check -Texts @($notice, $page, $data)) { throw '普通模式的摘要仍通过。' }
    $data.Current.Name = $summary
    $data.Current.IsOffscreen = $true
    if (& $check -Texts @($notice, $page, $data)) { throw '摘要不可见仍通过。' }
    $data.Current.IsOffscreen = $false
    $notice.Current.IsOffscreen = $true
    if (& $check -Texts @($notice, $page, $data)) { throw '演示提示不可见仍通过。' }
    $notice.Current.IsOffscreen = $false
    $page.Current.AutomationId = 'Navigation'
    if (& $check -Texts @($notice, $page, $data)) { throw '侧栏同名文本被误判为标题。' }
    $page.Current.AutomationId = 'Heading'
    $page.Current.Name = '路径追踪'
    if (& $check -Texts @($notice, $page, $data)) { throw '目标页面错误仍通过。' }
}

if ($Case -eq 'Timing') {
    $ast = (Get-Command ./tests/smoke-winui.ps1).ScriptBlock.Ast
    $wait = $ast.Find({
        param($node)
        $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Wait-SmokeNetworkPage'
    }, $false).Body.GetScriptBlock()
    # 每次刷新推进一秒。只运行等待循环，不访问桌面或启动进程。
    $stub = [pscustomobject]@{
        MainWindowHandle = [IntPtr]42
        MainWindowTitle = '网络工作台 · WinUI 3'
        Responding = $true
        HasExited = $false
        Elapsed = [TimeSpan]::Zero
        ReadDelay = [TimeSpan]::Zero
        ReadyAt = 3
    }
    $stub | Add-Member -MemberType ScriptMethod -Name Refresh -Value {
        $this.Elapsed = $this.Elapsed.Add([TimeSpan]::FromSeconds(1))
    }
    function Test-SmokeWindow {
        param($App, $Handle)
        $App.Elapsed = $App.Elapsed.Add($App.ReadDelay)
        return $App.Elapsed.TotalSeconds -ge $App.ReadyAt
    }
    $handle = & $wait -App $stub -Timer $stub
    if ($handle -ne $stub.MainWindowHandle -or $stub.Elapsed.TotalSeconds -ne 3) {
        throw '未等到第三秒页面就绪。'
    }
    # 第 44 秒开始读取，返回时已到时限。迟到的成功与持续缺失都应超时。
    $stub.ReadDelay = [TimeSpan]::FromSeconds(1)
    foreach ($readyAt in 45, 60) {
        $stub.Elapsed = [TimeSpan]::FromSeconds(42)
        $stub.ReadyAt = $readyAt
        try {
            $null = & $wait -App $stub -Timer $stub
            throw '超过总等待时限仍通过。'
        } catch [System.TimeoutException] { }
    }
}
