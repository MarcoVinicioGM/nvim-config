namespace DisposalLab;

/// <summary>
/// Exact positive source fixture for CA2000 (local resource ownership) and
/// the deterministic disposal contrast on normal vs throwing exits.
/// </summary>
public static class OwnedExportWriter
{
    /// <summary>
    /// Positive CA2000 case: locally creates a CountingReportWriter without `using`.
    /// When row two throws, leaving scope does NOT close the writer deterministically.
    /// </summary>
    public static CountingReportWriter ExportThrowingWithoutUsing(bool throwOnRowTwo)
    {
        var writer = new CountingReportWriter();
        writer.WriteRow("row-1:order-101");
        if (throwOnRowTwo)
        {
            throw new InvalidOperationException("Row two failed validation.");
        }

        writer.WriteRow("row-2:order-102");
        writer.Dispose();
        return writer;
    }

    /// <summary>
    /// Positive CA2000 contrast with captured observer: demonstrates DisposeCount stays 0
    /// on exception exit when Dispose() sits only on the happy path.
    /// </summary>
    public static void RunWithoutUsingCapturingWriter(bool throwOnRowTwo, out CountingReportWriter observed)
    {
        var writer = new CountingReportWriter();
        observed = writer;

        writer.WriteRow("row-1:order-101");
        if (throwOnRowTwo)
        {
            throw new InvalidOperationException("Row two failed validation.");
        }

        writer.WriteRow("row-2:order-102");
        writer.Dispose();
    }

    /// <summary>
    /// Fixed deterministic local ownership using `using` (lowers to try/finally).
    /// Disposes the owned writer on BOTH normal return and row-two throw.
    /// </summary>
    public static void RunOwnedWithUsing(bool throwOnRowTwo, out CountingReportWriter observed)
    {
        using var writer = new CountingReportWriter();
        observed = writer;

        writer.WriteRow("row-1:order-101");
        if (throwOnRowTwo)
        {
            throw new InvalidOperationException("Row two failed validation.");
        }

        writer.WriteRow("row-2:order-102");
    }
}
