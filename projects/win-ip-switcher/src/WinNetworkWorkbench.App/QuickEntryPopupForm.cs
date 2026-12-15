using System.Runtime.InteropServices;
using System.Text.Json;
using System.Text.Json.Nodes;
using Microsoft.Web.WebView2.WinForms;
using WinNetworkWorkbench.Core.Models;

namespace WinNetworkWorkbench.App;

public sealed class QuickEntryPopupForm : Form
{
    private const int LogicalWidth = 376;

    private readonly WorkbenchController _controller;
    private readonly WebView2 _webView;
    private readonly System.Windows.Forms.Timer _refreshTimer;
    private Action<string>? _subscriber;
    private bool _initialized;
    private bool _initializing;
    private int _logicalHeight = 440;
    private DateTime _shownAtUtc = DateTime.MinValue;
    private DateTime _lastHiddenAtUtc = DateTime.MinValue;

    public QuickEntryPopupForm(WorkbenchController controller)
    {
        _controller = controller;

        FormBorderStyle = FormBorderStyle.None;
        ShowInTaskbar = false;
        TopMost = true;
        StartPosition = FormStartPosition.Manual;
        AutoScaleMode = AutoScaleMode.None;
        Width = LogicalWidth;
        Height = _logicalHeight;

        var theme = controller.Settings.Read(d => d.Theme);
        BackColor = NativeWindowHelper.ResolveEffectiveDark(theme)
            ? Color.FromArgb(0x24, 0x23, 0x1F)
            : Color.FromArgb(0xFA, 0xF8, 0xF3);

        _webView = new WebView2
        {
            Dock = DockStyle.Fill,
            DefaultBackgroundColor = BackColor
        };
        Controls.Add(_webView);

        _refreshTimer = new System.Windows.Forms.Timer { Interval = 4000 };
        _refreshTimer.Tick += (_, _) =>
        {
            if (Visible) _ = Task.Run(() => _controller.RefreshNetworkCatalog(force: true));
        };

        Deactivate += (_, _) =>
        {
            if (!Visible) return;
            // Ignore spurious immediate deactivate caused by tray overflow flyout / main window click release
            if ((DateTime.UtcNow - _shownAtUtc).TotalMilliseconds < 350)
            {
                BeginInvoke(() =>
                {
                    if (Visible && !IsDisposed)
                    {
                        SetForegroundWindow(Handle);
                        Activate();
                    }
                });
                return;
            }
            HidePopup();
        };

        KeyPreview = true;
        KeyDown += (_, e) =>
        {
            if (e.KeyCode == Keys.Escape) HidePopup();
        };
    }

    protected override CreateParams CreateParams
    {
        get
        {
            var cp = base.CreateParams;
            cp.ClassStyle |= 0x00020000; // CS_DROPSHADOW
            return cp;
        }
    }

    public void ApplyTheme(WorkbenchTheme theme)
    {
        bool dark = NativeWindowHelper.ResolveEffectiveDark(theme);
        BackColor = dark ? Color.FromArgb(0x24, 0x23, 0x1F) : Color.FromArgb(0xFA, 0xF8, 0xF3);
        _webView.DefaultBackgroundColor = BackColor;
    }

    public async void ToggleAtTray()
    {
        if (Visible)
        {
            HidePopup();
            return;
        }

        // Prevent immediate hide->reopen bounce when user clicks tray icon to dismiss an already-open popup
        if ((DateTime.UtcNow - _lastHiddenAtUtc).TotalMilliseconds < 280)
            return;

        _shownAtUtc = DateTime.UtcNow;
        ApplyDpiSize();
        PositionNearTray();

        Show();
        NativeWindowHelper.ApplyRoundedCorners(Handle);
        BringToFront();
        SetForegroundWindow(Handle);
        Activate();

        if (!_initialized && !_initializing)
        {
            _initializing = true;
            try
            {
                await InitializeWebViewAsync();
                _initialized = true;
            }
            catch (Exception ex)
            {
                _initialized = false;
                MessageBox.Show(
                    $"初始化托盘速览失败：{ex.Message}",
                    "IP 快捷设置 · 网络工作台",
                    MessageBoxButtons.OK,
                    MessageBoxIcon.Warning);
            }
            finally
            {
                _initializing = false;
            }
        }

        if (Visible)
        {
            SetForegroundWindow(Handle);
            Activate();
            _refreshTimer.Start();
            _ = Task.Run(() => _controller.RefreshNetworkCatalog(force: true));
        }
    }

    public void HidePopup()
    {
        _refreshTimer.Stop();
        if (Visible)
        {
            _lastHiddenAtUtc = DateTime.UtcNow;
            Hide();
        }
    }

    private void ApplyDpiSize()
    {
        double scale = (DeviceDpi > 0 ? DeviceDpi : 96) / 96.0;
        int w = (int)Math.Round(LogicalWidth * scale);
        int h = (int)Math.Round(Math.Clamp(_logicalHeight, 240, 720) * scale);
        if (Width != w || Height != h)
        {
            Size = new Size(w, h);
        }
    }

    private void PositionNearTray()
    {
        var cursor = Cursor.Position;
        var screen = Screen.FromPoint(cursor);
        var wa = screen.WorkingArea;

        int x = Math.Clamp(cursor.X - Width / 2, wa.Left + 8, wa.Right - Width - 8);
        int y = wa.Bottom - Height - 10;
        if (y < wa.Top + 8) y = wa.Top + 8;

        // If triggered away from the taskbar (e.g. global hotkey or main-window button), anchor bottom-right
        if (cursor.Y < wa.Bottom - 140)
        {
            x = wa.Right - Width - 12;
            y = wa.Bottom - Height - 12;
        }

        Location = new Point(x, y);
    }

    private async Task InitializeWebViewAsync()
    {
        await WebViewAssetHost.InitializeAsync(
            _webView,
            _controller.Settings.StorageDirectory,
            "quick.html",
            beforeNavigate: core =>
            {
                core.WebMessageReceived += async (_, e) =>
                {
                    var raw = e.WebMessageAsJson;
                    string payload = raw.StartsWith('"') && raw.EndsWith('"')
                        ? JsonSerializer.Deserialize<string>(raw) ?? raw
                        : raw;

                    try
                    {
                        var node = JsonNode.Parse(payload)?.AsObject();
                        var method = node?["method"]?.GetValue<string>();
                        if (method == "quick.resize")
                        {
                            int h = Math.Clamp(node?["params"]?["height"]?.GetValue<int>() ?? 440, 240, 720);
                            if (Math.Abs(_logicalHeight - h) > 2)
                            {
                                _logicalHeight = h;
                                ApplyDpiSize();
                                PositionNearTray();
                            }
                            return;
                        }
                        if (method == "quick.close")
                        {
                            HidePopup();
                            return;
                        }
                    }
                    catch { }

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

    protected override void Dispose(bool disposing)
    {
        if (disposing)
        {
            _refreshTimer.Stop();
            _refreshTimer.Dispose();
            if (_subscriber is not null) _controller.Unsubscribe(_subscriber);
        }
        base.Dispose(disposing);
    }

    [DllImport("user32.dll")]
    private static extern bool SetForegroundWindow(IntPtr hWnd);
}
