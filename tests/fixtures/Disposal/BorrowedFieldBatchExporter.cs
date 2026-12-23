namespace DisposalLab;

/// <summary>
/// Exact negative source fixture for CA1001:
/// This concrete class only borrows a caller-owned CountingReportWriter passed to its
/// constructor. Ownership stays with the caller, so this class does not dispose the field.
/// </summary>
public sealed class BorrowedFieldBatchExporter
{
    private readonly CountingReportWriter _borrowedWriter;

    public BorrowedFieldBatchExporter(CountingReportWriter borrowedWriter)
    {
        _borrowedWriter = borrowedWriter;
    }

    public void ExportRows(bool throwOnRowTwo)
    {
        _borrowedWriter.WriteRow("row-1:borrowed-field");
        if (throwOnRowTwo)
        {
            throw new InvalidOperationException("Row two failed in borrowed field exporter.");
        }

        _borrowedWriter.WriteRow("row-2:borrowed-field");
    }
}
