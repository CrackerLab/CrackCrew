using System.ComponentModel;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using CrackCrew.Core;

namespace CrackCrew.App;

/// <summary>
/// The `CommandMenu("协作")` of GlassCrewApp.swift as a menu bar. Cmd shortcuts become Ctrl ones, and
/// an item's enabled state follows the store like `.disabled(!store.canModifyData)` does.
/// </summary>
public static class AppMenu
{
    public static Menu Build(OrchestratorStore store)
    {
        var menu = new Menu { Background = Brushes.Transparent, Padding = new Thickness(8, 0, 0, 0) };
        // Hairline separators for this dropdown only — the `new Separator()` rows of popovers and
        // stack panels elsewhere keep the default look.
        menu.Resources[typeof(Separator)] = MenuSeparatorStyle();
        var collaboration = new MenuItem { Header = "协作", StaysOpenOnClick = true, Style = ViewKit.Resource<Style>("MenuHeading") };
        menu.Items.Add(collaboration);

        var newRoom = Item("新建任务群", "Ctrl+N", () => store.CreateNewRoom("新任务", seedWelcome: false));
        var watchdog = Item("定时监工设置…", "Ctrl+Shift+W", AppShell.RequestOpenWatchdogSheet);
        var addAgent = Item("添加 AI 成员…", "Ctrl+Shift+A", AppShell.RequestOpenAddAgentSheet);
        var usage = Item("用量统计与缓存命中率", "Ctrl+U", AppShell.RequestToggleUsageView);
        var galaxy = Item("记忆星图（银河 RAG）", "Ctrl+G", AppShell.RequestToggleGalaxyView);
        var overview = Item("任务摘要面板", "Ctrl+I", AppShell.RequestToggleOverviewInspector);
        var compress = Item("压缩当前对话上下文", "Ctrl+Shift+K", store.CompressCurrentRoomContext);
        var settings = Item("设置…", "Ctrl+,", AppShell.RequestOpenSettingsSheet);
        var checkpoint = Item("预览上一轮文件回退…", "Ctrl+Shift+Z", AppShell.RequestOpenCheckpointPreview);

        // `Menu("外观")` on macOS becomes three checkable rows of the 协作 menu itself: WPF submenu
        // templates kept crashing, and a flat list reads the same.
        MenuItem[] appearanceItems = [];
        foreach (var mode in Enum.GetValues<AppAppearanceMode>())
        {
            var option = new MenuItem { Header = mode.DisplayName(), IsCheckable = true, Tag = mode };
            option.Click += (_, _) => SetAppearance(mode);
            appearanceItems = [.. appearanceItems, option];
        }

        collaboration.Items.Add(newRoom);
        collaboration.Items.Add(watchdog);
        collaboration.Items.Add(addAgent);
        collaboration.Items.Add(new Separator());
        foreach (var option in appearanceItems) collaboration.Items.Add(option);
        collaboration.Items.Add(new Separator());
        collaboration.Items.Add(usage);
        collaboration.Items.Add(galaxy);
        collaboration.Items.Add(overview);
        collaboration.Items.Add(compress);
        collaboration.Items.Add(settings);
        collaboration.Items.Add(new Separator());
        collaboration.Items.Add(checkpoint);

        void Refresh()
        {
            newRoom.IsEnabled = !store.IsLoadingData && store.CanModifyData;
            watchdog.IsEnabled = addAgent.IsEnabled = compress.IsEnabled = store.CanModifyData;
            checkpoint.Visibility = store.CanUndoCurrentRoom ? Visibility.Visible : Visibility.Collapsed;
            foreach (var option in appearanceItems) option.IsChecked = Equals(option.Tag, App.LoadAppearance());
        }
        // The store is a process-lifetime object and the menu is not: without the Unloaded detach,
        // a closed window keeps the menu alive through these handlers (and a second window would
        // stack a second permanent Refresh on top).
        store.PropertyChanged += StoreChanged;
        AppAppearanceChanged += AppearanceChanged;
        menu.Unloaded += (_, _) =>
        {
            store.PropertyChanged -= StoreChanged;
            AppAppearanceChanged -= AppearanceChanged;
        };
        void StoreChanged(object? sender, PropertyChangedEventArgs e) => OnUI(Refresh);
        void AppearanceChanged(AppAppearanceMode mode) => OnUI(Refresh);
        Refresh();
        return menu;
    }

    private static MenuItem Item(string header, string gesture, Action action)
    {
        var item = new MenuItem { Header = header, InputGestureText = gesture };
        item.Click += (_, _) => action();
        return item;
    }

    /// The `Divider()` rows: a theme-aware 0.6pt hairline, scoped to the menu's own resources.
    private static Style MenuSeparatorStyle()
    {
        var line = new FrameworkElementFactory(typeof(System.Windows.Shapes.Rectangle));
        line.SetValue(System.Windows.Shapes.Rectangle.HeightProperty, 0.6);
        line.SetResourceReference(System.Windows.Shapes.Shape.FillProperty, "HairlineBrush");
        line.SetValue(FrameworkElement.MarginProperty, new Thickness(8, 4, 8, 4));
        return new Style(typeof(Separator))
        {
            // `Template` is declared on Control even though Separator is only a FrameworkElement —
            // the same setter XAML uses for implicit separator templates.
            Setters = { new Setter(Control.TemplateProperty, new ControlTemplate(typeof(Separator)) { VisualTree = line }) }
        };
    }

    private static void SetAppearance(AppAppearanceMode mode)
    {
        App.SaveAppearance(mode);
        mode.Apply();
        AppAppearanceChanged?.Invoke(mode);
    }

    /// Raised after the appearance changed, for views that cache scheme-dependent colours.
    public static event Action<AppAppearanceMode>? AppAppearanceChanged;

    /// <summary>
    /// Binds the shortcuts shown by <see cref="Build"/> on a window: WPF `InputGestureText` is a label,
    /// it does not bind the keys. The menu's own enabled rules apply to the four data-changing commands.
    /// </summary>
    public static void RegisterShortcuts(Window window, OrchestratorStore store)
    {
        Bind(window, Key.N, ModifierKeys.Control,
            () => { if (!store.IsLoadingData && store.CanModifyData) store.CreateNewRoom("新任务", seedWelcome: false); });
        Bind(window, Key.W, ModifierKeys.Control | ModifierKeys.Shift,
            () => { if (store.CanModifyData) AppShell.RequestOpenWatchdogSheet(); });
        Bind(window, Key.A, ModifierKeys.Control | ModifierKeys.Shift,
            () => { if (store.CanModifyData) AppShell.RequestOpenAddAgentSheet(); });
        Bind(window, Key.U, ModifierKeys.Control, AppShell.RequestToggleUsageView);
        Bind(window, Key.G, ModifierKeys.Control, AppShell.RequestToggleGalaxyView);
        Bind(window, Key.I, ModifierKeys.Control, AppShell.RequestToggleOverviewInspector);
        Bind(window, Key.K, ModifierKeys.Control | ModifierKeys.Shift,
            () => { if (store.CanModifyData) store.CompressCurrentRoomContext(); });
        Bind(window, Key.OemComma, ModifierKeys.Control, AppShell.RequestOpenSettingsSheet);
        Bind(window, Key.Z, ModifierKeys.Control | ModifierKeys.Shift, AppShell.RequestOpenCheckpointPreview);
    }

    private static void Bind(Window window, Key key, ModifierKeys modifiers, Action action)
    {
        var command = new RoutedCommand();
        window.CommandBindings.Add(new CommandBinding(command, (_, _) => action()));
        window.InputBindings.Add(new KeyBinding(command, key, modifiers));
    }

    /// Store events can arrive off the UI thread; every menu change is a UI-thread operation.
    public static void OnUI(Action action)
    {
        if (MainActor.IsCurrent) action();
        else Application.Current.Dispatcher.BeginInvoke(action);
    }
}

/// <summary>
/// `applicationShouldTerminate`: saving runs first, and when something could not be saved the user
/// chooses between going back ("返回重试") and quitting anyway ("仍然退出").
/// </summary>
public static class QuitGuard
{
    /// <summary>
    /// Call from the main window's `Closing` handler. The close is cancelled while the store saves;
    /// the window closes by itself once saving settled. `owner` is the window to reopen after "返回重试".
    /// </summary>
    public static async void SaveThenClose(Window window, CancelEventArgs e, OrchestratorStore store)
    {
        if (window.Tag is "saved") return;
        // A save is already in flight (the user clicked the close box again): keep cancelling until
        // it settles, then the deferred close below takes the window down.
        if (window.Tag is "saving")
        {
            e.Cancel = true;
            return;
        }
        window.Tag = "saving";
        e.Cancel = true;
        List<string> errors;
        try
        {
            errors = await store.PrepareToQuit();
        }
        catch (Exception error)
        {
            window.Tag = null;
            store.CancelQuit();
            MessageBox.Show(window, error.Message, "CrackCrew", MessageBoxButton.OK, MessageBoxImage.Error);
            return;
        }
        if (errors.Count == 0 || Prompt(window, errors) == true)
        {
            window.Tag = "saved";
            // Re-close from a fresh dispatcher turn. When PrepareToQuit completes synchronously the
            // continuation is still inside the Closing callback, and Close() there throws
            // "cannot call Close while the window is closing". Fire and forget on purpose.
            _ = window.Dispatcher.BeginInvoke(System.Windows.Threading.DispatcherPriority.Background, () => window.Close());
            return;
        }
        window.Tag = null;
        store.CancelQuit();
    }

    /// <returns>True to quit anyway, false to go back.</returns>
    private static bool Prompt(Window owner, List<string> errors)
    {
        var dialog = new Window
        {
            Owner = owner,
            Title = "部分数据尚未保存",
            WindowStyle = WindowStyle.None,
            ResizeMode = ResizeMode.NoResize,
            SizeToContent = SizeToContent.WidthAndHeight,
            WindowStartupLocation = WindowStartupLocation.CenterOwner,
            ShowInTaskbar = false,
            Background = (Brush)Application.Current.FindResource("SheetBackgroundBrush"),
            MaxWidth = 520
        };
        var goBack = new Button { Style = (Style)Application.Current.FindResource("QuietButton"), Content = "返回重试", MinWidth = 88, IsDefault = true };
        var quit = new Button { Style = (Style)Application.Current.FindResource("AccentButton"), Content = "仍然退出", MinWidth = 88 };
        var row = new StackPanel { Orientation = Orientation.Horizontal, HorizontalAlignment = HorizontalAlignment.Right };
        row.Children.Add(goBack);
        row.Children.Add(new Border { Width = 10 });
        row.Children.Add(quit);
        var panel = new StackPanel { Margin = new Thickness(24, 22, 24, 20) };
        panel.Children.Add(new TextBlock
        {
            Text = "部分数据尚未保存",
            FontSize = 15,
            FontWeight = FontWeights.SemiBold,
            Foreground = (Brush)Application.Current.FindResource("TextPrimaryBrush")
        });
        panel.Children.Add(new TextBlock
        {
            Text = string.Join("\n", errors),
            FontSize = 12.5,
            Margin = new Thickness(0, 8, 0, 18),
            TextWrapping = TextWrapping.Wrap,
            Foreground = (Brush)Application.Current.FindResource("TextSecondaryBrush")
        });
        panel.Children.Add(row);
        dialog.Content = new Border { Child = panel, BorderThickness = new Thickness(1), BorderBrush = (Brush)Application.Current.FindResource("GlassRimBrush") };
        goBack.Click += (_, _) => { dialog.DialogResult = false; dialog.Close(); };
        quit.Click += (_, _) => { dialog.DialogResult = true; dialog.Close(); };
        return dialog.ShowDialog() == true;
    }
}
