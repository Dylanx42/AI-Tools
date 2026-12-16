using Microsoft.UI.Xaml;

namespace WinNetworkWorkbench.Desktop;

public partial class App : Application
{
    private MainWindow? _window;
    private Mutex? _instance;
    public App()
    {
        UnhandledException += (_, args) => LogStartupFailure(args.Exception);
        try { InitializeComponent(); }
        catch (Exception ex) { LogStartupFailure(ex); throw; }
    }

    private static void LogStartupFailure(Exception exception)
    {
        try
        {
            var folder = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
                "WinIPSwitcher.WinUI");
            Directory.CreateDirectory(folder);
            File.WriteAllText(Path.Combine(folder, "startup-error.log"), exception.ToString());
        }
        catch (IOException) { }
        catch (UnauthorizedAccessException) { }
    }

    protected override void OnLaunched(LaunchActivatedEventArgs args)
    {
        _instance = new Mutex(true, @"Local\WinNetworkWorkbench_WinUI3", out var first);
        if (!first)
        {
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
