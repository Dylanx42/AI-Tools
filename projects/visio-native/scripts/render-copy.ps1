# Input variables: $path, $out, $names, $seconds. Only saved, macro-free VSDX files.
if (-not $savedCopyOnly) {
    $active = $null
    try { $active = [Runtime.InteropServices.Marshal]::GetActiveObject('Visio.Application') } catch {}
    if ($null -ne $active) {
        foreach ($live in $active.Documents) {
            if ($live.FullName -ne $path) { continue }
            $null = [IO.Directory]::CreateDirectory($out)
            $results = foreach ($name in $names) {
                $page = $live.Pages.Item($name)
                $base = Join-Path $out ($name -replace '[<>:"/\\|?*]', '_')
                $null = $page.Export($base + '.png')
                $null = $page.Export($base + '.svg')
                [pscustomobject]@{Page=$name; PNG=($base+'.png'); SVG=($base+'.svg')}
            }
            $results | ConvertTo-Json -Compress
            return
        }
    }
}
$dir = Join-Path ([IO.Path]::GetTempPath()) ('visio-read-' + [guid]::NewGuid())
$null = [IO.Directory]::CreateDirectory($dir)
$copy = Join-Path $dir ((Split-Path $dir -Leaf) + '.vsdx')
$visio = $null
$worker = $null
$timedOut = $false
try {
    if ([IO.Path]::GetExtension($path) -ine '.vsdx') { throw 'Expected a saved VSDX drawing' }
    [IO.File]::Copy($path, $copy)
    [IO.File]::SetAttributes($copy, [IO.FileAttributes]::ReadOnly)
    # Validate selectors against the same snapshot that Visio will open.
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $archive = [IO.Compression.ZipFile]::OpenRead($copy)
    try {
        $part = $archive.GetEntry('visio/pages/pages.xml')
        if ($null -eq $part) { throw 'Drawing has no Visio page index' }
        $stream = $part.Open()
        try {
            $xml = [Xml.XmlDocument]::new()
            $xml.XmlResolver = $null
            $xml.Load($stream)
            $labels = foreach ($node in $xml.DocumentElement.ChildNodes) {
                if ($node.LocalName -eq 'Page') { $node.GetAttribute('Name'); $node.GetAttribute('NameU') }
            }
            foreach ($name in $names) {
                if ($name -notin $labels -and $name -notmatch '^[0-9]+$') {
                    throw "Visio page not found in saved drawing: $name"
                }
            }
        } finally { $stream.Dispose() }
    } finally { $archive.Dispose() }
    $exe = (Get-Item 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\VISIO.EXE').GetValue('')
    $visio = Start-Process -FilePath $exe -ArgumentList ('"' + $copy + '"') -WindowStyle Hidden -PassThru
    # Keep the handle for this specific launch, including during COM startup.
    $null = $visio.Handle
    $launchPid = $visio.Id
    $job = @{copy=$copy; pages=$names; owner=$visio.Id}
    [IO.File]::WriteAllText((Join-Path $dir 'job.json'), ($job | ConvertTo-Json -Compress))
    $work = {
        $ErrorActionPreference = 'Stop'
        $ProgressPreference = 'SilentlyContinue'
        $job = [IO.File]::ReadAllText((Join-Path $dir 'job.json')) | ConvertFrom-Json
        Add-Type @'
using System;
using System.Runtime.InteropServices;
using System.Runtime.InteropServices.ComTypes;
public static class DrawingWindow {
    [DllImport("ole32.dll")] static extern int GetRunningObjectTable(int reserved, out IRunningObjectTable table);
    [DllImport("ole32.dll", CharSet=CharSet.Unicode)] static extern int CreateFileMoniker(string path, out IMoniker moniker);
    [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr window, out uint pid);
    public static object FindOpen(string path) {
        IRunningObjectTable table;
        IMoniker file;
        Marshal.ThrowExceptionForHR(GetRunningObjectTable(0, out table));
        Marshal.ThrowExceptionForHR(CreateFileMoniker(path, out file));
        try {
            object doc;
            return table.GetObject(file, out doc) == 0 ? doc : null;
        } finally {
            Marshal.ReleaseComObject(file);
            Marshal.ReleaseComObject(table);
        }
    }
}
'@
        # Look up this file without activating another Visio COM server.
        $owner = Get-Process -Id $job.owner
        do {
            if ($owner.HasExited) { throw 'Private Visio exited before opening its copy' }
            $doc = [DrawingWindow]::FindOpen($job.copy)
            if ($null -eq $doc) { Start-Sleep -Milliseconds 200 }
        } until ($null -ne $doc)
        $app = $doc.Application
        [uint32]$windowsPid = 0
        $null = [DrawingWindow]::GetWindowThreadProcessId([IntPtr]([long]$app.WindowHandle32), [ref]$windowsPid)
        if ($windowsPid -ne $job.owner -or $doc.FullName -ine $job.copy) {
            throw 'Private Visio identity mismatch'
        }
        $app.Visible = $false
        $app.AlertResponse = 1
        try {
            $index = 0
            foreach ($name in $job.pages) {
                $page = $doc.Pages.Item($name)
                $index++
                foreach ($ext in 'png','svg') {
                    $null = $page.Export((Join-Path $dir ("$index.$ext")))
                }
            }
        } finally {
            # Export can dirty the private copy. The on-disk copy is read-only.
            $doc.Saved = $true
            $null = $doc.Close()
            $null = $app.Quit()
        }
    }
    $workerScript = '$dir=' + "'" + $dir.Replace("'","''") + "'" + [Environment]::NewLine +
        'try {' + [Environment]::NewLine + $work.ToString() + [Environment]::NewLine + @'
    [IO.File]::WriteAllText((Join-Path $dir 'done'), 'ok')
} catch {
    [IO.File]::WriteAllText((Join-Path $dir 'error.txt'), $_.Exception.Message)
    exit 1
}
'@
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($workerScript))
    $info = [Diagnostics.ProcessStartInfo]::new((Join-Path $PSHOME 'powershell.exe'),
        "-NoProfile -NonInteractive -STA -EncodedCommand $encoded")
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $worker = [Diagnostics.Process]::Start($info)
    if (-not $worker.WaitForExit($seconds * 1000)) { throw [TimeoutException]::new('Private Visio read timed out') }
    if ([IO.File]::Exists((Join-Path $dir 'error.txt'))) { throw ([IO.File]::ReadAllText((Join-Path $dir 'error.txt'))) }
    if ($worker.ExitCode -ne 0 -or -not [IO.File]::Exists((Join-Path $dir 'done'))) { throw 'Visio reader exited before completing export' }
    $null = [IO.Directory]::CreateDirectory($out)
    $results = @()
    $index = 0
    foreach ($name in $names) {
        $index++
        $safe = $name -replace '[<>:"/\\|?*]', '_'
        $base = Join-Path $out $safe
        foreach ($ext in 'png','svg') {
            [IO.File]::Copy((Join-Path $dir ("$index.$ext")), ($base + '.' + $ext), $true)
        }
        $results += [pscustomobject]@{Page=$name; PNG=($base+'.png'); SVG=($base+'.svg'); VisioPID=$launchPid}
    }
} catch [TimeoutException] {
    $timedOut = $true
} finally {
    foreach ($process in @($worker,$visio)) {
        if ($null -ne $process) {
            if (-not $process.WaitForExit(1500)) { $process.Kill(); $process.WaitForExit() }
            $process.Dispose()
        }
    }
    if ([IO.File]::Exists($copy)) { [IO.File]::SetAttributes($copy, [IO.FileAttributes]::Normal) }
    [IO.Directory]::Delete($dir, $true)
}
if ($timedOut) {
    [pscustomobject]@{error='Private Visio read timed out'; VisioPID=$launchPid} | ConvertTo-Json -Compress
    exit 124
}
$results | ConvertTo-Json -Compress
