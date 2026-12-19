using WinNetworkWorkbench.Core.Models;

namespace WinNetworkWorkbench.Core.Services;

public static class PingPreview
{
    public const int PageSize = 25;

    public static string DraftAfterImport(string draft, bool loopback, int rejected) =>
        loopback || rejected > 0 ? draft : "";

    public static (int Page, int Pages, PingHostItem[] Rows) GetPage(PingHostItem[] filtered, int index)
    {
        int pages = Math.Max(1, (filtered.Length + PageSize - 1) / PageSize);
        int page = Math.Clamp(index, 0, pages - 1);
        return (page, pages, filtered.Skip(page * PageSize).Take(PageSize).ToArray());
    }
}
