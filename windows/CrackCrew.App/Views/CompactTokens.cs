using System.Globalization;

namespace CrackCrew.App.Views;

/// <summary>
/// `UsageDashboardView.formatCompactTokens` — "1234" → "1.2K", "1234567" → "1.23M". The message
/// bubble tooltip and the live telemetry label read it from the usage dashboard view in Swift; the
/// dashboard view is ported by another agent, so the shared formatting lives here.
/// </summary>
public static class CompactTokens
{
    public static string Format(int n)
    {
        if (n >= 1_000_000) return string.Format(CultureInfo.InvariantCulture, "{0:0.00}M", n / 1_000_000.0);
        if (n >= 1_000) return string.Format(CultureInfo.InvariantCulture, "{0:0.0}K", n / 1_000.0);
        return n.ToString(CultureInfo.InvariantCulture);
    }
}
