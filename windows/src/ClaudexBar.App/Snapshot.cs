using Avalonia;
using Avalonia.Controls;
using Avalonia.Media;
using Avalonia.Media.Imaging;
using ClaudexBar.Core;

namespace ClaudexBar.App;

/// <summary>Renders island states to PNG offscreen for visual verification (`--snapshot dir`).</summary>
internal static class SnapshotRenderer
{
    public static void Run(string dir)
    {
        Directory.CreateDirectory(dir);
        var now = DateTimeOffset.UtcNow;
        (string Name, string Scenario, IslandMode Mode, PeekEvent? Peek)[] cases =
        [
            ("collapsed-idle", "idle", IslandMode.Collapsed, null),
            ("collapsed-mixed", "mixed", IslandMode.Collapsed, null),
            ("collapsed-all-lit", "all-lit", IslandMode.Collapsed, null),
            ("peek-approval", "attention", IslandMode.Peek,
                new PeekEvent("a", PeekKind.Attention, Provider.Claude, LampColor.Red, "Claude · api-server", "needs approval — Bash", null, now)),
            ("peek-usage-codex", "mixed", IslandMode.Peek,
                new PeekEvent("u", PeekKind.Usage, Provider.Codex, LampColor.Yellow, "Codex 5h: 20% left", "usage is high · resets 14:05", null, now)),
            ("peek-forecast", "forecast", IslandMode.Peek,
                new PeekEvent("f", PeekKind.Forecast, Provider.Claude, LampColor.Yellow, "Claude 5h runs out around 15:40", "at this pace", null, now)),
            ("expanded-old-usage", "old", IslandMode.Expanded, null),
            ("expanded-sign-in", "sign-in", IslandMode.Expanded, null),
            ("expanded-forecast", "forecast", IslandMode.Expanded, null),
            ("expanded-mixed", "mixed", IslandMode.Expanded, null),
            ("expanded-limits", "limits", IslandMode.Expanded, null),
            ("expanded-extras", "extras", IslandMode.Expanded, null),
            ("expanded-all-lit", "all-lit", IslandMode.Expanded, null),
            ("expanded-idle", "idle", IslandMode.Expanded, null),
        ];
        foreach (var c in cases)
        {
            var vm = new IslandViewModel();
            vm.Apply(new SessionSnapshot(now, DemoScenarios.Sessions(c.Scenario, now)));
            vm.Apply(DemoScenarios.Usage(c.Scenario, now));
            if (c.Scenario == "forecast") vm.SetUpdate(new AppVersion(0, 4, 0));
            var window = new IslandWindow(vm, new AppSettings(), new IslandActions(_ => { }, () => { }, () => { }, () => { }, _ => { }, () => { }),
                reduceMotion: true, snapshot: true);
            if (c.Peek is { } p) window.Enqueue([p]);
            else if (c.Mode == IslandMode.Expanded) window.Present(IslandMode.Expanded, pinned: true);
            var root = (Control)window.Content!;
            window.Content = null;
            var size = new Size(double.IsNaN(window.Width) ? Metrics.CollapsedWidth : window.Width, double.IsNaN(window.Height) ? Metrics.Band : window.Height);
            var frame = new Border
            {
                Width = size.Width + 80, Height = size.Height + 24,
                Background = new LinearGradientBrush
                {
                    StartPoint = new RelativePoint(0, 0, RelativeUnit.Relative), EndPoint = new RelativePoint(1, 1, RelativeUnit.Relative),
                    GradientStops = { new GradientStop(Color.FromRgb(0x5C, 0x6B, 0x8F), 0), new GradientStop(Color.FromRgb(0x9E, 0x85, 0x9E), 1) },
                },
                Child = new Panel
                {
                    Children =
                    {
                        new Border { Height = Metrics.Band + 1, VerticalAlignment = Avalonia.Layout.VerticalAlignment.Top, Background = new SolidColorBrush(Color.FromArgb(70, 255, 255, 255)) },
                        new Border { Width = size.Width, Height = size.Height, VerticalAlignment = Avalonia.Layout.VerticalAlignment.Top, Child = root },
                    },
                },
            };
            // Host offscreen in a real window so control templates (buttons) are applied.
            var host = new Window
            {
                SystemDecorations = SystemDecorations.None, ShowInTaskbar = false, ShowActivated = false,
                Width = frame.Width, Height = frame.Height, Position = new PixelPoint(-30000, -30000), Content = frame,
            };
            host.Show();
            host.UpdateLayout();
            var px = new PixelSize((int)(frame.Width * 2), (int)(frame.Height * 2));
            using var bitmap = new RenderTargetBitmap(px, new Vector(192, 192));
            bitmap.Render(frame);
            bitmap.Save(Path.Combine(dir, c.Name + ".png"));
            host.Close();
            window.Close();
        }
        Settings(dir, now);
        Console.WriteLine($"SNAPSHOTS {cases.Length + 1} written to {dir}");
    }

    /// <summary>The whole settings window at once, however long it is.</summary>
    private static void Settings(string dir, DateTimeOffset now)
    {
        var vm = new IslandViewModel();
        vm.Apply(DemoScenarios.Usage("sign-in", now));
        var settings = new AppSettings();
        using var updates = new UpdateMonitor(settings, new LiveHttp());
        using var signIns = new SignInMonitor();
        var window = new SettingsWindow(settings, updates, vm, signIns, () => { })
        {
            SystemDecorations = SystemDecorations.None, ShowInTaskbar = false, ShowActivated = false, Position = new PixelPoint(-30000, -30000),
        };
        window.Show();
        window.UpdateLayout();
        var panel = (Panel)((ScrollViewer)window.Content!).Content!;
        panel.Background = new SolidColorBrush(Color.FromRgb(0x20, 0x20, 0x20));   // the text is white
        var size = panel.Bounds.Size;
        using var bitmap = new RenderTargetBitmap(new PixelSize((int)(size.Width * 2), (int)(size.Height * 2)), new Vector(192, 192));
        bitmap.Render(panel);
        bitmap.Save(Path.Combine(dir, "settings.png"));
        window.Close();
    }
}
