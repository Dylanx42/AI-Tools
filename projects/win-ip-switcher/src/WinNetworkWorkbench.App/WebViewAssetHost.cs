using System.Reflection;
using Microsoft.Web.WebView2.Core;
using Microsoft.Web.WebView2.WinForms;

namespace WinNetworkWorkbench.App;

public static class WebViewAssetHost
{
    public const string VirtualOrigin = "https://workbench.local";

    private static Task<CoreWebView2Environment>? _sharedEnvTask;
    private static readonly object EnvLock = new();

    public static Task<CoreWebView2Environment> GetSharedEnvironmentAsync(string storageDirectory)
    {
        lock (EnvLock)
        {
            if (_sharedEnvTask is null)
            {
                var userData = Path.Combine(storageDirectory, "WebView2Data");
                Directory.CreateDirectory(userData);
                _sharedEnvTask = CoreWebView2Environment.CreateAsync(userDataFolder: userData);
            }
            return _sharedEnvTask;
        }
    }

    public static async Task InitializeAsync(
        WebView2 webView,
        string storageDirectory,
        string entryPage,
        Action<CoreWebView2>? beforeNavigate = null)
    {
        var env = await GetSharedEnvironmentAsync(storageDirectory);
        await webView.EnsureCoreWebView2Async(env);

        var core = webView.CoreWebView2;
        core.Settings.AreDefaultContextMenusEnabled = false;
        core.Settings.IsStatusBarEnabled = false;
        core.Settings.AreDevToolsEnabled = true; // helpful for local diagnostics, hidden unless F12
        core.Settings.IsZoomControlEnabled = false;

        core.AddWebResourceRequestedFilter($"{VirtualOrigin}/*", CoreWebView2WebResourceContext.All);
        core.WebResourceRequested += (_, e) =>
        {
            if (!Uri.TryCreate(e.Request.Uri, UriKind.Absolute, out var uri)) return;
            var fileName = uri.AbsolutePath.TrimStart('/');
            if (string.IsNullOrEmpty(fileName)) fileName = entryPage;

            var asm = Assembly.GetExecutingAssembly();
            var resName = $"WebAssets.{fileName}";
            var stream = asm.GetManifestResourceStream(resName);
            if (stream is null)
            {
                e.Response = core.Environment.CreateWebResourceResponse(Stream.Null, 404, "Not Found", "Content-Type: text/plain");
                return;
            }

            string contentType = Path.GetExtension(fileName).ToLowerInvariant() switch
            {
                ".html" => "text/html; charset=utf-8",
                ".css" => "text/css; charset=utf-8",
                ".js" => "application/javascript; charset=utf-8",
                ".png" => "image/png",
                ".svg" => "image/svg+xml",
                ".json" => "application/json; charset=utf-8",
                _ => "application/octet-stream"
            };

            string headers = $"Content-Type: {contentType}\r\nCache-Control: no-cache";
            e.Response = core.Environment.CreateWebResourceResponse(stream, 200, "OK", headers);
        };

        beforeNavigate?.Invoke(core);
        core.Navigate($"{VirtualOrigin}/{entryPage}");
    }
}
