using Avalonia.Threading;
using ClaudexBar.Core;

namespace ClaudexBar.App;

/// <summary>Runs the tools' own sign-ins, one per tool at a time, and says how they went.</summary>
internal sealed class SignInMonitor : IDisposable
{
    private readonly Dictionary<Provider, CancellationTokenSource> _running = [];
    private readonly Dictionary<Provider, string> _failures = [];

    /// <summary>A sign-in began or ended. Raised on the UI thread, like <see cref="SignedIn"/>.</summary>
    public event Action? Changed;
    public event Action<Provider>? SignedIn;
    /// <summary>The tool's sign-in; replaced in demos.</summary>
    public Func<Provider, CancellationToken, Task<SignInOutcome>> Run { get; set; } = (p, cancel) => SignIn.RunAsync(p, cancel);

    public bool IsWaiting(Provider p) => _running.ContainsKey(p);
    public string? Failure(Provider p) => _failures.GetValueOrDefault(p);

    public void Start(Provider p)
    {
        if (IsWaiting(p)) return;
        var cancel = _running[p] = new CancellationTokenSource();
        _failures.Remove(p);
        Changed?.Invoke();
        _ = Task.Run(async () =>
        {
            var outcome = await Run(p, cancel.Token).ConfigureAwait(false);
            Dispatcher.UIThread.Post(() => Finish(p, outcome));
        });
    }

    public void Cancel(Provider p) { if (_running.TryGetValue(p, out var c)) c.Cancel(); }

    private void Finish(Provider p, SignInOutcome outcome)
    {
        _running.Remove(p);
        string? failure = outcome switch
        {
            SignInOutcome.TimedOut => "The sign-in took too long. Try again.",
            SignInOutcome.NotInstalled => $"{p.ToolName()} isn't installed on this PC.",
            SignInOutcome.Failed => $"{p.ToolName()} couldn't sign in. Try again.",
            _ => null,
        };
        if (failure is not null) _failures[p] = failure;
        Changed?.Invoke();
        if (outcome == SignInOutcome.SignedIn) SignedIn?.Invoke(p);
    }

    public void Dispose() { foreach (var c in _running.Values) c.Cancel(); }
}
