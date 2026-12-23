using Xunit;

namespace DisposalLab;

public sealed class DisposalTests
{
    [Fact]
    public void OwnedLocalWithoutUsing_ThrowsOnRowTwo_LeavesWriterUndisposed()
    {
        CountingReportWriter? writer = null;

        Assert.Throws<InvalidOperationException>(() =>
            OwnedExportWriter.RunWithoutUsingCapturingWriter(throwOnRowTwo: true, out writer));

        Assert.NotNull(writer);
        Assert.Equal(0, writer!.DisposeCount);
        Assert.False(writer.IsDisposed);
        Assert.Equal(new[] { "row-1:order-101" }, writer.Rows);
    }

    [Fact]
    public void OwnedLocalWithUsing_DisposesDeterministicallyOnBothNormalAndThrowingExits()
    {
        OwnedExportWriter.RunOwnedWithUsing(throwOnRowTwo: false, out var normalWriter);
        Assert.Equal(1, normalWriter.DisposeCount);
        Assert.Equal(new[] { "row-1:order-101", "row-2:order-102" }, normalWriter.Rows);

        CountingReportWriter? throwingWriter = null;
        Assert.Throws<InvalidOperationException>(() =>
            OwnedExportWriter.RunOwnedWithUsing(throwOnRowTwo: true, out throwingWriter));

        Assert.NotNull(throwingWriter);
        Assert.Equal(1, throwingWriter!.DisposeCount);
        Assert.True(throwingWriter.IsDisposed);
    }

    [Fact]
    public void BorrowedWriter_StaysOpenForCallerFooter_ThenDisposesAtCallerScopeExit()
    {
        CountingReportWriter observed;
        using (var callerWriter = new CountingReportWriter())
        {
            observed = callerWriter;
            BorrowedAndFactoryWriters.WriteBatchRowsToBorrowedWriter(callerWriter, throwOnRowTwo: false);

            // Callee did NOT dispose the borrowed writer.
            Assert.Equal(0, callerWriter.DisposeCount);

            // Caller can still write a footer row safely.
            callerWriter.WriteRow("footer:summary");
        }

        Assert.Equal(1, observed.DisposeCount);
        Assert.Equal(new[] { "row-1:order-201", "row-2:order-202", "footer:summary" }, observed.Rows);
    }

    [Fact]
    public void IncorrectlyDisposingBorrowedWriter_BreaksCallerFooterWrite()
    {
        using var callerWriter = new CountingReportWriter();
        BorrowedAndFactoryWriters.IncorrectlyDisposeBorrowedWriter(callerWriter);

        Assert.Equal(1, callerWriter.DisposeCount);
        Assert.Throws<ObjectDisposedException>(() => callerWriter.WriteRow("footer:summary"));
    }

    [Fact]
    public void FactoryTransferredOwnership_ReturnsOpenWriterOwnedByCaller()
    {
        CountingReportWriter observed;
        using (var writer = BorrowedAndFactoryWriters.CreateReportWriterForCaller())
        {
            observed = writer;
            Assert.Equal(0, writer.DisposeCount);
            writer.WriteRow("row-1:caller-owned");
        }

        Assert.Equal(1, observed.DisposeCount);
        Assert.Equal(new[] { "header:batch-export", "row-1:caller-owned" }, observed.Rows);
    }

    [Fact]
    public void ClassicBlockUsing_StyleOnlyCase_AlreadyDisposesOnThrow()
    {
        CountingReportWriter? writer = null;
        Assert.Throws<InvalidOperationException>(() =>
            BorrowedAndFactoryWriters.WriteWithClassicBlockUsing(throwOnRowTwo: true, out writer));

        Assert.NotNull(writer);
        Assert.Equal(1, writer!.DisposeCount);
    }

    [Fact]
    public void OwnedFieldExporter_ContrastBetweenMissingAndImplementedIDisposable()
    {
        // Positive CA1001: leaking exporter provides no deterministic disposal hook.
        var leaking = new LeakingFieldBatchExporter();
        Assert.Throws<InvalidOperationException>(() => leaking.ExportRows(throwOnRowTwo: true));
        Assert.Equal(0, leaking.Writer.DisposeCount);

        // Fixed CA1001: owning concrete class implements BCL IDisposable and closes on throw.
        CountingReportWriter? ownedWriter = null;
        Assert.Throws<InvalidOperationException>(() =>
        {
            using var disposing = new DisposingFieldBatchExporter();
            ownedWriter = disposing.Writer;
            disposing.ExportRows(throwOnRowTwo: true);
        });
        Assert.NotNull(ownedWriter);
        Assert.Equal(1, ownedWriter!.DisposeCount);
    }

    [Fact]
    public void BorrowedFieldExporter_LeavesLifetimeToCallerEvenOnThrow()
    {
        CountingReportWriter? observed = null;
        Assert.Throws<InvalidOperationException>(() =>
        {
            using var callerWriter = new CountingReportWriter();
            observed = callerWriter;
            var exporter = new BorrowedFieldBatchExporter(callerWriter);
            try
            {
                exporter.ExportRows(throwOnRowTwo: true);
            }
            finally
            {
                // Still open while inside caller's using scope so caller can append error trailer.
                Assert.Equal(0, callerWriter.DisposeCount);
                callerWriter.WriteRow("trailer:aborted");
            }
        });

        Assert.NotNull(observed);
        Assert.Equal(1, observed!.DisposeCount);
        Assert.Equal(new[] { "row-1:borrowed-field", "trailer:aborted" }, observed.Rows);
    }

    [Fact]
    public void CustomResultProperty_IsPlainDomainValueNotTaskBlocking()
    {
        var check = new OrderValidationCheck("approved");
        Assert.Equal("approved", OrderValidationCheck.ReadValidationSummary(check));
    }
}
