using Microsoft.Web.WebView2.WinForms;
using WinNetworkWorkbench.Core.Models;

namespace WinNetworkWorkbench.App;

public sealed class WorkbenchHostForm : Form
{
    private readonly WorkbenchController _controller;
    private readonly WebView2 _webView;
    private readonly Action _toggleQuickEntry;
    private readonly Action _requestQuit;
    private bool _allowClose;
    private bool _fullscreen;
    private FormWindowState _prevWindowState = FormWindowState.Normal;
    private FormBorderStyle _prevBorderStyle = FormBorderStyle.Sizable;
    private Action<string>? _subscriber;

    public WorkbenchHostForm(
        WorkbenchController controller,
        Action toggleQuickEntry,
        Action requestQuit)
    {
        _controller = controller;
        _toggleQuickEntry = toggleQuickEntry;
        _requestQuit = requestQuit;

        Text = "IP 快捷设置 · 网络工作台";
        Size = new Size(1080, 720);
        MinimumSize = new Size(676, 520);
        StartPosition = FormStartPosition.CenterScreen;
        KeyPreview = true;

        var theme = controller.Settings.Read(d => d.Theme);
        var icon = controller.Settings.Read(d => d.Icon);
        BackColor = NativeWindowHelper.ResolveEffectiveDark(theme)
            ? Color.FromArgb(0x24, 0x23, 0x1F)
            : Color.FromArgb(0xFA, 0xF8, 0xF3);
        Icon = IconFactory.CreateWindowIcon(icon);

        _webView = new WebView2
        {
            Dock = DockStyle.Fill,
            DefaultBackgroundColor = BackColor
        };
        Controls.Add(_webView);

        Load += async (_, _) =>
        {
            NativeWindowHelper.ApplyTitleBarTheme(Handle, controller.Settings.Read(d => d.Theme));
            await InitializeWebViewAsync();
        };

        FormClosing += (_, e) =>
        {
            if (!_allowClose && e.CloseReason == CloseReason.UserClosing)
            {
                e.Cancel = true;
                Hide();
            }
        };
    }

    public void AllowCloseAndDispose()
    {
        _allowClose = true;
        if (_subscriber is not null) _controller.Unsubscribe(_subscriber);
        Close();
    }

    public void ApplyTheme(WorkbenchTheme theme)
    {
        bool dark = NativeWindowHelper.ResolveEffectiveDark(theme);
        BackColor = dark ? Color.FromArgb(0x24, 0x23, 0x1F) : Color.FromArgb(0xFA, 0xF8, 0xF3);
        _webView.DefaultBackgroundColor = BackColor;
        if (IsHandleCreated) NativeWindowHelper.ApplyTitleBarTheme(Handle, theme);
    }

    public void ApplyIcon(WorkbenchIconKind iconKind)
    {
        var old = Icon;
        Icon = IconFactory.CreateWindowIcon(iconKind);
        old?.Dispose();
    }

    public void BringToFrontAndSelect(int tabIndex, string? pingFilter = null)
    {
        if (!Visible) Show();
        if (WindowState == FormWindowState.Minimized) WindowState = FormWindowState.Normal;
        Activate();
        _controller.NotifyTabSwitchFromHost(tabIndex, pingFilter);
    }

    protected override bool ProcessCmdKey(ref Message msg, Keys keyData)
    {
        switch (keyData)
        {
            case Keys.Control | Keys.D1: _controller.NotifyTabSwitchFromHost(0); return true;
            case Keys.Control | Keys.D2: _controller.NotifyTabSwitchFromHost(1); return true;
            case Keys.Control | Keys.D3: _controller.NotifyTabSwitchFromHost(2); return true;
            case Keys.Control | Keys.D4: _controller.NotifyTabSwitchFromHost(3); return true;
            case Keys.Control | Keys.D5: _controller.NotifyTabSwitchFromHost(4); return true;
            case Keys.Control | Keys.Shift | Keys.I: _toggleQuickEntry(); return true;
            case Keys.Control | Keys.Q: _requestQuit(); return true;
            case Keys.F11: ToggleFullscreen(); return true;
        }
        return base.ProcessCmdKey(ref msg, keyData);
    }

    private void ToggleFullscreen()
    {
        if (!_fullscreen)
        {
            _prevWindowState = WindowState;
            _prevBorderStyle = FormBorderStyle;
            FormBorderStyle = FormBorderStyle.None;
            WindowState = FormWindowState.Maximized;
            _fullscreen = true;
        }
        else
        {
            FormBorderStyle = _prevBorderStyle;
            WindowState = _prevWindowState;
            _fullscreen = false;
        }
    }

    private async Task InitializeWebViewAsync()
    {
        await WebViewAssetHost.InitializeAsync(
            _webView,
            _controller.Settings.StorageDirectory,
            "index.html",
            beforeNavigate: core =>
            {
                core.WebMessageReceived += async (_, e) =>
                {
                    var raw = e.WebMessageAsJson;
                    string payload = raw;
                    if (raw.StartsWith('"') && raw.EndsWith('"'))
                    {
                        payload = System.Text.Json.JsonSerializer.Deserialize<string>(raw) ?? raw;
                    }
                    var response = await _controller.HandleRpcAsync(payload);
                    PostToWeb(response);
                };

                _subscriber = PostToWeb;
                _controller.Subscribe(_subscriber);
            });
    }

    private void PostToWeb(string json)
    {
        if (IsDisposed || !IsHandleCreated) return;
        if (InvokeRequired)
        {
            BeginInvoke(() => PostToWeb(json));
            return;
        }
        try
        {
            _webView.CoreWebView2?.PostWebMessageAsJson(json);
        }
        catch { }
    }
}
