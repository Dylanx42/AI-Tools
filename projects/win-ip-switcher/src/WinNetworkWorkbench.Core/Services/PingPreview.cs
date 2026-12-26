using WinNetworkWorkbench.Core.Models;

namespace WinNetworkWorkbench.Core.Services;

public static class PingPreview
{
    public const int PageSize = 25;

    public static string DraftAfterImport(string draft, bool loopback, int rejected) =>
        loopback || rejected > 0 ? draft : "";

    public static (int Page, int Pages, PingHostItem[] Rows) GetPage(PingHostItem[] filtered, int index)
    {
        int pages = filtered.Length == 0 ? 1 : 1 + (filtered.Length - 1) / PageSize;
        int page = Math.Clamp(index, 0, pages - 1);
        int start = page * PageSize;
        int count = Math.Min(PageSize, filtered.Length - start);
        return (page, pages, filtered[start..(start + count)]);
    }
}
