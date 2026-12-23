namespace DisposalLab;

/// <summary>
/// Concrete disposable writer implementing only the required BCL IDisposable contract.
/// Tracks deterministic Dispose() calls and written rows for observable testing.
/// </summary>
public sealed class CountingReportWriter : IDisposable
{
    private readonly List<string> _rows = new();

    public int DisposeCount { get; private set; }
    public bool IsDisposed => DisposeCount > 0;
    public IReadOnlyList<string> Rows => _rows;

    public void WriteRow(string row)
    {
        if (IsDisposed)
        {
            throw new ObjectDisposedException(nameof(CountingReportWriter));
        }

        _rows.Add(row);
    }

    public void Dispose()
    {
        DisposeCount += 1;
    }
}
