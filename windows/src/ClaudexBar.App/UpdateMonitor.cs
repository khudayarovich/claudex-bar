using System.Diagnostics;
using Avalonia.Threading;
using ClaudexBar.Core;

namespace ClaudexBar.App;

/// <summary>Looks for a newer release about once a day and remembers the answer between launches.</summary>
internal sealed class UpdateMonitor(AppSettings settings, IHttp http) : IDisposable
{
    public static readonly string Current = typeof(UpdateMonitor).Assembly.GetName().Version?.ToString(3) ?? "";

    /// <summary>A release newer than the running app.</summary>
    public AppVersion? Available { get; private set; }
    public event Action? Changed;

    private DispatcherTimer? _timer;
    private DateTimeOffset? _lastAttempt;

    public void SetEnabled(bool on)
    {
        if (on == _timer is not null) return;
        _timer?.Stop();
        _timer = null;
        if (!on)
        {
            Offer(null);
            return;
        }
        Offer(AppVersion.Parse(settings.LatestVersion));
        _timer = new DispatcherTimer { Interval = TimeSpan.FromSeconds(20) };
        _timer.Tick += (_, _) =>
        {
            if (_timer is { } t) t.Interval = TimeSpan.FromMinutes(30);
            _ = CheckIfDueAsync();
        };
        _timer.Start();
    }

    public void OpenPage()
    {
        if (Available is not { } version) return;
        try { Process.Start(new ProcessStartInfo(UpdateCheck.Page(version)) { UseShellExecute = true })?.Dispose(); }
        catch (Exception e) when (e is System.ComponentModel.Win32Exception or InvalidOperationException) { }   // no browser set
    }

    private async Task CheckIfDueAsync()
    {
        var now = DateTimeOffset.UtcNow;
        if (!UpdateCheck.IsDue(settings.LastUpdateCheck, _lastAttempt, now)) return;
        _lastAttempt = now;
        if (await UpdateCheck.LatestAsync(http, Current) is not { } latest || _timer is null) return;
        settings.LastUpdateCheck = now;
        settings.LatestVersion = latest.ToString();
        settings.Save();
        Offer(latest);
    }

    private void Offer(AppVersion? latest)
    {
        var newer = latest is not null && AppVersion.Parse(Current) is { } current && latest.CompareTo(current) > 0 ? latest : null;
        if (newer?.ToString() == Available?.ToString()) return;
        Available = newer;
        Changed?.Invoke();
    }

    public void Dispose() => _timer?.Stop();
}
