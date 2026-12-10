#nullable enable
namespace CrackCrew.App.Properties;

// Backs the appearance preference (AppAppearanceMode). Other persisted state lives in the
// SQLite profile that WorkspaceManager owns, exactly as in the macOS build.
[global::System.Runtime.CompilerServices.CompilerGeneratedAttribute()]
internal sealed partial class Settings : global::System.Configuration.ApplicationSettingsBase
{
    private static Settings? defaultInstance;

    public static Settings Default => defaultInstance ??= ((Settings)(Synchronized(new Settings())));

    [global::System.Configuration.UserScopedSettingAttribute()]
    [global::System.Diagnostics.DebuggerNonUserCodeAttribute()]
    [global::System.Configuration.DefaultSettingValueAttribute("System")]
    public string Appearance
    {
        get => ((string)(this["Appearance"]));
        set => this["Appearance"] = value;
    }
}
