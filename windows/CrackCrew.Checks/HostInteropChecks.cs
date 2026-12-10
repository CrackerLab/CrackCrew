using System.Text;
using CrackCrew.Core;

namespace CrackCrew.Checks;

/// <summary>
/// Offline checks for the Windows-host seams that the CLI fixtures force into UTF-8 and therefore
/// never exercise: PowerShell prompt escaping, non-UTF-8 child output, and the legacy-payload
/// timestamp format. `RegressionChecks.test*` covers the drivers end to end.
/// </summary>
[Checks("HostInterop")]
public static class HostInteropChecks
{
    /// HostInteropChecks.aPromptWithApostrophesSurvivesPowerShellParsing
    [Check("HostInterop: a CustomCLI prompt with apostrophes survives PowerShell parsing")]
    public static async Task PromptWithApostrophesSurvivesPowerShell()
    {
        // One case per parsing hazard: the doubled apostrophe, the embedded double quotes that go
        // through the process-argument quoting layer, and everything combined.
        foreach (var prompt in new[] { "it's here", "say \"hi\"", "mix 'and' \"both\" & 中文" })
        {
            var cmd = CLIRunner.CustomCliCommand("{{prompt}}", prompt);
            var output = new List<byte>();
            var result = await Subprocess.Run("powershell.exe",
                ["-NoLogo", "-NoProfile", "-NonInteractive", "-Command", "Write-Output " + cmd],
                data => output.AddRange(data), timeout: TimeSpan.FromSeconds(30));
            Check.Equal(0, result.Status, "powershell parses '" + prompt + "'");
            Check.Equal(prompt + Environment.NewLine, output.ToArray().LenientUtf8(),
                "the prompt round-trips through PowerShell's parser: " + prompt);
        }
    }

    /// HostInteropChecks.consoleCodepageOutputDecodesAsChinese
    [Check("HostInterop: OEM-codepage child output decodes as Chinese; UTF-8 output is untouched")]
    public static void OemCodepageOutputDecodesAsChinese()
    {
        // `中文测试` in GBK/936 — what powershell.exe writes to a pipe on a zh-CN machine.
        byte[] gbk = [0xD6, 0xD0, 0xCE, 0xC4, 0xB2, 0xE2, 0xCA, 0xD4];
        Check.Equal("中文测试", gbk.LenientUtf8(), "GBK bytes fall back to the OEM codepage");
        Check.Equal("中文测试", Encoding.UTF8.GetBytes("中文测试").LenientUtf8(), "valid UTF-8 stays UTF-8");
        Check.Equal("ok", Encoding.UTF8.GetBytes("ok").LenientUtf8(), "ASCII is untouched");
    }

    /// HostInteropChecks.legacyIso8601RepairsAreUtc
    [Check("HostInterop: legacy ISO-8601 repairs are written as true UTC")]
    public static void LegacyIso8601RepairsAreUtc()
    {
        var local = new DateTimeOffset(2026, 1, 2, 8, 0, 0, TimeSpan.FromHours(8));
        Check.Equal("2026-01-02T00:00:00Z", local.Iso8601(), "the wall clock converts to UTC before the Z");
    }
}
