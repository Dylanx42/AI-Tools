using System.Reflection;

namespace WinNetworkWorkbench.Desktop;

internal static class DisplayVersion
{
    public static string Current => FromInformationalVersion(
        typeof(DisplayVersion).Assembly.GetCustomAttribute<AssemblyInformationalVersionAttribute>()?.InformationalVersion);

    // 保留预览版后缀，隐藏构建时追加的提交标识。
    internal static string FromInformationalVersion(string? value)
    {
        var version = value?.Split('+', 2)[0].Trim();
        return string.IsNullOrEmpty(version) ? "版本未知" : version;
    }
}
