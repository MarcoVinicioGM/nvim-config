namespace DisposalLab;

/// <summary>
/// Exact positive source fixture for CA1001 (types that own disposable fields should implement IDisposable).
/// Separate from local ownership (CA2000).
/// </summary>
public sealed class LeakingFieldBatchExporter
{
    // Positive CA1001: this concrete class creates and owns a disposable field,
    // yet implements no BCL IDisposable contract for callers to close it.
    private readonly CountingReportWriter _writer = new();

    public CountingReportWriter Writer => _writer;

    public void ExportRows(bool throwOnRowTwo)
    {
        _writer.WriteRow("row-1:field-owned");
        if (throwOnRowTwo)
        {
            throw new InvalidOperationException("Row two failed in leaking field exporter.");
        }

        _writer.WriteRow("row-2:field-owned");
    }
}

/// <summary>
/// Fixed CA1001 concrete class: owns the field and implements required BCL IDisposable.
/// </summary>
public sealed class DisposingFieldBatchExporter : IDisposable
{
    private readonly CountingReportWriter _writer = new();

    public CountingReportWriter Writer => _writer;

    public void ExportRows(bool throwOnRowTwo)
    {
        _writer.WriteRow("row-1:field-owned");
        if (throwOnRowTwo)
        {
            throw new InvalidOperationException("Row two failed in disposing field exporter.");
        }

        _writer.WriteRow("row-2:field-owned");
    }

    public void Dispose()
    {
        _writer.Dispose();
    }
}
