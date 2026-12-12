using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Interop;
using System.Windows.Media;

namespace CrackCrew.App;

/// <summary>
/// Desktop blur behind a window — the WPF stand-in for `NSVisualEffectView(.behindWindow)` and the
/// macOS 26 `glassEffect`. Setting <see cref="SetEnabled"/> to true turns on the system acrylic
/// (blurred desktop with a tint) for the whole window; the sidebar and the floating controls lay
/// their translucent surfaces on top of it. The call is undocumented and not guaranteed to take:
/// Windows 11 accepts it and then draws nothing, which is why a window using it must still carry an
/// opaque theme background — anything left transparent shows white where the effect did not apply.
/// </summary>
public static class AcrylicWindow
{
    public static readonly DependencyProperty EnabledProperty = DependencyProperty.RegisterAttached(
        "Enabled", typeof(bool), typeof(AcrylicWindow), new PropertyMetadata(false, OnEnabledChanged));

    public static readonly DependencyProperty TintProperty = DependencyProperty.RegisterAttached(
        "Tint", typeof(Color), typeof(AcrylicWindow), new PropertyMetadata(Color.FromArgb(0xB0, 0x20, 0x20, 0x22), OnTintChanged));

    public static bool GetEnabled(DependencyObject target) => (bool)target.GetValue(EnabledProperty);

    public static void SetEnabled(DependencyObject target, bool value) => target.SetValue(EnabledProperty, value);

    public static Color GetTint(DependencyObject target) => (Color)target.GetValue(TintProperty);

    public static void SetTint(DependencyObject target, Color value) => target.SetValue(TintProperty, value);

    /// True once the composition call has succeeded for a window on this machine.
    public static bool IsSupported { get; private set; }

    private static readonly HashSet<nint> _hooked = [];

    private static void OnEnabledChanged(DependencyObject target, DependencyPropertyChangedEventArgs args)
    {
        if (target is not Window window) return;
        if ((bool)args.NewValue)
        {
            if (window.IsInitialized) Apply(window);
            else window.SourceInitialized += (_, _) => Apply(window);
        }
        else
        {
            Apply(window, state: 0);
        }
    }

    private static void OnTintChanged(DependencyObject target, DependencyPropertyChangedEventArgs args)
    {
        if (target is Window window && GetEnabled(window) && window.IsInitialized) Apply(window);
    }

    private static void Apply(Window window, int state = 4 /* ACCENT_ENABLE_ACRYLICBLURBEHINDWINDOW */)
    {
        var handle = new WindowInteropHelper(window).EnsureHandle();
        var tint = GetTint(window);
        // The API takes the gradient colour as 0xAABBGGRR.
        var gradient = (tint.A << 24) | (tint.B << 16) | (tint.G << 8) | tint.R;

        var policy = new AccentPolicy { AccentState = state, AccentFlags = 2, GradientColor = gradient, AnimationId = 0 };
        var policyPointer = Marshal.AllocHGlobal(Marshal.SizeOf<AccentPolicy>());
        var dataPointer = Marshal.AllocHGlobal(Marshal.SizeOf<WindowCompositionAttributeData>());
        try
        {
            Marshal.StructureToPtr(policy, policyPointer, false);
            var data = new WindowCompositionAttributeData
            {
                Attribute = 0x19 /* WCA_ACCENT_POLICY */,
                Data = policyPointer,
                SizeOfData = Marshal.SizeOf<AccentPolicy>()
            };
            Marshal.StructureToPtr(data, dataPointer, false);
            if (SetWindowCompositionAttribute(handle, dataPointer))
            {
                if (state != 0) IsSupported = true;
                // Apply runs again on every WM_ENTERSIZEMOVE/WM_EXITSIZEMOVE (the hook re-applies the
                // plain blur and then the acrylic), so the hook must be registered once per window.
                if (!_hooked.Contains(handle))
                {
                    HwndSource.FromHwnd(handle)?.AddHook(WindowProc);
                    _hooked.Add(handle);
                }
            }
        }
        finally
        {
            Marshal.FreeHGlobal(policyPointer);
            Marshal.FreeHGlobal(dataPointer);
        }
    }

    private static nint WindowProc(nint hwnd, int message, nint parameter, nint lane, ref bool handled)
    {
        // Acrylic smears while a window is being moved or sized on some builds; fall back to the
        // plain blur for the duration and restore acrylic afterwards.
        switch (message)
        {
            case 0x0231 /* WM_ENTERSIZEMOVE */:
                foreach (Window window in Application.Current.Windows)
                {
                    if (window is not null && GetEnabled(window)) Apply(window, 3 /* ACCENT_ENABLE_BLURBEHIND */);
                }
                break;
            case 0x0232 /* WM_EXITSIZEMOVE */:
                foreach (Window other in Application.Current.Windows)
                {
                    if (GetEnabled(other)) Apply(other);
                }
                break;
        }
        handled = false;
        return 0;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct AccentPolicy
    {
        public int AccentState;
        public int AccentFlags;
        public int GradientColor;
        public int AnimationId;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct WindowCompositionAttributeData
    {
        public int Attribute;
        public nint Data;
        public int SizeOfData;
    }

    [DllImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool SetWindowCompositionAttribute(nint window, nint data);
}
