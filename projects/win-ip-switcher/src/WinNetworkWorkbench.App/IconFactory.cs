using System.Drawing.Drawing2D;
using System.Reflection;
using System.Runtime.InteropServices;
using WinNetworkWorkbench.Core.Models;

namespace WinNetworkWorkbench.App;

public static class IconFactory
{
    private static readonly byte[]? OriginalPngBytes = LoadOriginalPngBytes();

    public static Icon CreateWindowIcon(WorkbenchIconKind kind, int size = 64)
    {
        using var bmp = RenderBitmap(kind, size, badgeColor: null);
        return BitmapToIcon(bmp);
    }

    public static Icon CreateTrayIcon(WorkbenchIconKind kind, bool hasAbnormal, bool hasUnread)
    {
        Color? badge = hasAbnormal
            ? Color.FromArgb(187, 57, 43)   // failure red
            : hasUnread
                ? Color.FromArgb(158, 74, 51) // terracotta accent
                : null;
        using var bmp = RenderBitmap(kind, 32, badge);
        return BitmapToIcon(bmp);
    }

    private static Bitmap RenderBitmap(WorkbenchIconKind kind, int size, Color? badgeColor)
    {
        var bmp = new Bitmap(size, size);
        using var g = Graphics.FromImage(bmp);
        g.SmoothingMode = SmoothingMode.AntiAlias;
        g.InterpolationMode = InterpolationMode.HighQualityBicubic;
        g.PixelOffsetMode = PixelOffsetMode.HighQuality;
        g.Clear(Color.Transparent);

        if (kind == WorkbenchIconKind.Original && OriginalPngBytes is not null)
        {
            using var ms = new MemoryStream(OriginalPngBytes);
            using var img = Image.FromStream(ms);
            g.DrawImage(img, new Rectangle(0, 0, size, size));
        }
        else
        {
            var bg = kind switch
            {
                WorkbenchIconKind.Pulse => Color.FromArgb(0xC5, 0x61, 0x40),
                WorkbenchIconKind.Network => Color.FromArgb(0x32, 0x5B, 0xCF),
                WorkbenchIconKind.Radio => Color.FromArgb(0x12, 0x7B, 0x70),
                WorkbenchIconKind.Compass => Color.FromArgb(0x74, 0x4C, 0xC0),
                WorkbenchIconKind.Lightning => Color.FromArgb(0xD4, 0x74, 0x15),
                _ => Color.FromArgb(0x9E, 0x4A, 0x33)
            };

            float scale64 = size / 64f;
            using var bgPath = RoundedRect(new RectangleF(1f * scale64, 1f * scale64, 62f * scale64, 62f * scale64), 16f * scale64);
            using var bgBrush = new SolidBrush(bg);
            g.FillPath(bgBrush, bgPath);

            float inset = 11f * scale64;
            float glyphScale = (size - 2f * inset) / 24f;
            g.TranslateTransform(inset, inset);
            g.ScaleTransform(glyphScale, glyphScale);

            using var pen = new Pen(Color.White, 2.15f)
            {
                StartCap = LineCap.Round,
                EndCap = LineCap.Round,
                LineJoin = LineJoin.Round
            };
            DrawGlyph(g, pen, kind);
            g.ResetTransform();
        }

        if (badgeColor is Color dot)
        {
            float d = Math.Max(8f, size * 0.34f);
            float x = size - d - 1f;
            float y = 1f;
            using var halo = new SolidBrush(Color.White);
            using var fill = new SolidBrush(dot);
            g.FillEllipse(halo, x - 1.2f, y - 1.2f, d + 2.4f, d + 2.4f);
            g.FillEllipse(fill, x, y, d, d);
        }

        return bmp;
    }

    private static void DrawGlyph(Graphics g, Pen pen, WorkbenchIconKind kind)
    {
        switch (kind)
        {
            case WorkbenchIconKind.Original:
            case WorkbenchIconKind.Network:
                foreach (var (x, y) in new[] { (9f, 2f), (2f, 16f), (16f, 16f) })
                {
                    using var r = RoundedRect(new RectangleF(x, y, 6f, 6f), 1.2f);
                    g.DrawPath(pen, r);
                }
                g.DrawLines(pen, [new PointF(5, 16), new PointF(5, 12), new PointF(19, 12), new PointF(19, 16)]);
                g.DrawLine(pen, new PointF(12, 8), new PointF(12, 12));
                break;

            case WorkbenchIconKind.Pulse:
                g.DrawLines(pen, [
                    new PointF(2, 12), new PointF(6, 12), new PointF(9, 2.5f),
                    new PointF(15, 21.5f), new PointF(18, 12), new PointF(22, 12)
                ]);
                break;

            case WorkbenchIconKind.Radio:
                g.DrawEllipse(pen, 10f, 10f, 4f, 4f);
                foreach (float r in new[] { 6f, 10f })
                {
                    g.DrawArc(pen, 12f - r, 12f - r, r * 2f, r * 2f, -45f, 90f);
                    g.DrawArc(pen, 12f - r, 12f - r, r * 2f, r * 2f, 135f, 90f);
                }
                break;

            case WorkbenchIconKind.Compass:
                g.DrawEllipse(pen, 2f, 2f, 20f, 20f);
                g.DrawPolygon(pen, [
                    new PointF(16.2f, 7.8f), new PointF(14.1f, 14.1f),
                    new PointF(7.8f, 16.2f), new PointF(9.9f, 9.9f)
                ]);
                break;

            case WorkbenchIconKind.Lightning:
                g.DrawPolygon(pen, [
                    new PointF(13.5f, 2.5f), new PointF(3.5f, 14f), new PointF(11.5f, 14f),
                    new PointF(10.5f, 21.5f), new PointF(20.5f, 10f), new PointF(12.5f, 10f)
                ]);
                break;
        }
    }

    private static GraphicsPath RoundedRect(RectangleF bounds, float radius)
    {
        float d = radius * 2f;
        var path = new GraphicsPath();
        path.AddArc(bounds.X, bounds.Y, d, d, 180, 90);
        path.AddArc(bounds.Right - d, bounds.Y, d, d, 270, 90);
        path.AddArc(bounds.Right - d, bounds.Bottom - d, d, d, 0, 90);
        path.AddArc(bounds.X, bounds.Bottom - d, d, d, 90, 90);
        path.CloseFigure();
        return path;
    }

    private static Icon BitmapToIcon(Bitmap bmp)
    {
        IntPtr hIcon = bmp.GetHicon();
        try
        {
            using var temp = Icon.FromHandle(hIcon);
            return (Icon)temp.Clone();
        }
        finally
        {
            DestroyIcon(hIcon);
        }
    }

    private static byte[]? LoadOriginalPngBytes()
    {
        try
        {
            var asm = Assembly.GetExecutingAssembly();
            using var stream = asm.GetManifestResourceStream("WebAssets.original-icon.png");
            if (stream is null) return null;
            using var ms = new MemoryStream();
            stream.CopyTo(ms);
            return ms.ToArray();
        }
        catch
        {
            return null;
        }
    }

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool DestroyIcon(IntPtr hIcon);
}
