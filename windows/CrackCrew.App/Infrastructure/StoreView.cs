using System.ComponentModel;
using System.Windows;
using System.Windows.Controls;
using CrackCrew.Core;

namespace CrackCrew.App;

/// <summary>
/// Base class of the views that observe the orchestrator store — the `@ObservedObject var store` of
/// the SwiftUI views. `Update()` re-reads the store and refreshes the view; it runs when the control is
/// loaded and after every store change while it is on screen. Views whose `Update()` is expensive
/// override <see cref="RefreshesOn"/> to ignore the property names they do not display.
/// </summary>
public abstract class StoreView : UserControl
{
    protected StoreView(OrchestratorStore store)
    {
        Store = store;
        Loaded += (_, _) =>
        {
            Store.PropertyChanged += OnStorePropertyChanged;
            Update();
        };
        Unloaded += (_, _) => Store.PropertyChanged -= OnStorePropertyChanged;
    }

    protected OrchestratorStore Store { get; }

    /// Whether a change of the named store property needs an <see cref="Update"/>. Default: all of them.
    protected virtual bool RefreshesOn(string? propertyName) => true;

    /// Reads the store and rebuilds or refreshes the visible content.
    protected abstract void Update();

    private void OnStorePropertyChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (RefreshesOn(e.PropertyName)) Update();
    }
}

/// <summary>
/// The `@Binding` / `$state` pair: one view owns the value, another one reads and writes it.
/// </summary>
public sealed class Binding<T>(T value)
{
    public event Action? Changed;

    public T Value
    {
        get => _value;
        set
        {
            if (EqualityComparer<T>.Default.Equals(_value, value)) return;
            _value = value;
            Changed?.Invoke();
        }
    }

    private T _value = value;
}

/// <summary>
/// The `NotificationCenter.default` names of MainWindowView.swift. Posters are plain method calls;
/// the main window subscribes once. Every call is marshalled to the UI thread, like
/// `onReceive` on the main actor.
/// </summary>
public static class AppShell
{
    public static event Action? OpenWatchdogSheet;
    public static event Action? OpenSettingsSheet;
    public static event Action? OpenAddAgentSheet;
    public static event Action? ToggleGalaxyView;
    public static event Action? ToggleUsageView;
    public static event Action? ToggleOverviewInspector;
    public static event Action? OpenCheckpointPreview;

    public static void RequestOpenWatchdogSheet() => Post(OpenWatchdogSheet);
    public static void RequestOpenSettingsSheet() => Post(OpenSettingsSheet);
    public static void RequestOpenAddAgentSheet() => Post(OpenAddAgentSheet);
    public static void RequestToggleGalaxyView() => Post(ToggleGalaxyView);
    public static void RequestToggleUsageView() => Post(ToggleUsageView);
    public static void RequestToggleOverviewInspector() => Post(ToggleOverviewInspector);
    public static void RequestOpenCheckpointPreview() => Post(OpenCheckpointPreview);

    private static void Post(Action? handlers)
    {
        if (handlers is null) return;
        if (MainActor.IsCurrent) handlers();
        else Application.Current.Dispatcher.BeginInvoke(handlers);
    }
}
