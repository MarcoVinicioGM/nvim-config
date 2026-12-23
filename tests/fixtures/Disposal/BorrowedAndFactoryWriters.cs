namespace DisposalLab;

/// <summary>
/// Exact negative fixtures for CA2000:
///   1. Borrowed writer parameter (caller owns disposal; callee must NOT close it).
///   2. Transferred ownership factory (returns newly created writer to caller).
///   3. Existing block `using (...)` (IDE0063 style-only preference, NOT a resource leak).
///   4. Custom domain `.Result` property (NOT Task.Result / CA1849).
/// </summary>
public static class BorrowedAndFactoryWriters
{
    /// <summary>
    /// Negative CA2000 case (borrowed collaborator): caller created the writer and still
    /// needs it open to append a footer row after this method returns.
    /// </summary>
    public static void WriteBatchRowsToBorrowedWriter(CountingReportWriter borrowedWriter, bool throwOnRowTwo)
    {
        borrowedWriter.WriteRow("row-1:order-201");
        if (throwOnRowTwo)
        {
            throw new InvalidOperationException("Row two failed validation.");
        }

        borrowedWriter.WriteRow("row-2:order-202");
    }

    /// <summary>
    /// Anti-pattern contrast: prematurely disposing a borrowed writer breaks the caller.
    /// </summary>
    public static void IncorrectlyDisposeBorrowedWriter(CountingReportWriter borrowedWriter)
    {
        borrowedWriter.WriteRow("row-1:order-201");
        borrowedWriter.Dispose();
    }

    /// <summary>
    /// Negative CA2000 case (transferred ownership): factory transfers ownership to caller.
    /// Must NOT be guessed as an undisposed local leak.
    /// </summary>
    public static CountingReportWriter CreateReportWriterForCaller()
    {
        var writer = new CountingReportWriter();
        writer.WriteRow("header:batch-export");
        return writer;
    }

    /// <summary>
    /// Negative IDE0063 style-only case: classic block `using (...)` already disposes
    /// deterministically on both normal and throwing exits. Must NOT alias to CA2000.
    /// </summary>
    public static void WriteWithClassicBlockUsing(bool throwOnRowTwo, out CountingReportWriter observed)
    {
        using (var writer = new CountingReportWriter())
        {
            observed = writer;
            writer.WriteRow("row-1:order-301");
            if (throwOnRowTwo)
            {
                throw new InvalidOperationException("Row two failed validation.");
            }

            writer.WriteRow("row-2:order-302");
        }
    }
}

/// <summary>
/// Negative custom `.Result` fixture: plain synchronous domain property named `Result`.
/// Must NEVER manufacture CA1849 or any sync-over-async diagnostic.
/// </summary>
public sealed class OrderValidationCheck
{
    public string Result { get; }

    public OrderValidationCheck(string result)
    {
        Result = result;
    }

    public static string ReadValidationSummary(OrderValidationCheck check)
    {
        return check.Result;
    }
}
