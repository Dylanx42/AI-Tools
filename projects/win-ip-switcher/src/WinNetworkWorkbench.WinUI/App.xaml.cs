using Microsoft.UI.Xaml;

namespace WinNetworkWorkbench.Desktop;

public partial class App : Application
{
    private MainWindow? _window;
    private Mutex? _instance;
    private readonly int? _smokePage = SmokePreview.ParsePage(Environment.GetCommandLineArgs());
    public App()
    {
        UnhandledException += (_, args) => LogStartupFailure(args.Exception);
        try { InitializeComponent(); }
        catch (Exception ex) { LogStartupFailure(ex); throw; }
    }

    private void LogStartupFailure(Exception exception)
    {
        if (_smokePage.HasValue) return;
        System.Diagnostics.Debug.WriteLine(exception switch
        {
            UnauthorizedAccessException => "工作台异常：访问受限",
            IOException => "工作台异常：读写失败",
            _ => "工作台异常：应用错误"
        });
    }

    protected override void OnLaunched(LaunchActivatedEventArgs args)
    {
        if (_smokePage == SmokePreview.InvalidPage)
        {
            Environment.ExitCode = 2;
            Exit();
            return;
        }
        if (_smokePage is int page)
        {
            _window = new MainWindow(page);
            _window.Activate();
            return;
        }
        _instance = new Mutex(true, @"Local\WinNetworkWorkbench_WinUI3", out var first);
        if (!first)
        {
            _instance.Dispose();
            DesktopTray.ShowExisting();
            Exit();
            return;
        }
        try { _window = new MainWindow(); }
        catch (Exception ex) { LogStartupFailure(ex); throw; }
        _window.Closed += (_, _) => _instance.Dispose();
        _window.Activate();
    }
}
