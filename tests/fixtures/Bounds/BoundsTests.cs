using Xunit;

namespace BoundsLab;

public sealed class BoundsTests
{
    [Fact]
    public void InRangeNullElement_FailsOnDereferenceWithNullReferenceException()
    {
        BatchOrder?[] orders = { new BatchOrder(12m), null, new BatchOrder(30m) };

        // Index 1 is within [0, 3), so indexing succeeds and `.Total` throws NullReferenceException.
        Assert.Throws<NullReferenceException>(() => BatchOrderLookup.ReadOrderTotal(orders, 1));
    }

    [Fact]
    public void IndexEqualToLength_FailsOnRangeCheckWithIndexOutOfRangeException()
    {
        BatchOrder?[] orders = { new BatchOrder(12m), null, new BatchOrder(30m) };

        // Index == orders.Length fails array range checking BEFORE any member dereference,
        // even though the project builds cleanly.
        Assert.Throws<IndexOutOfRangeException>(() => BatchOrderLookup.ReadOrderTotal(orders, orders.Length));
    }

    [Fact]
    public void NegativeIndex_FailsOnRangeCheckWithIndexOutOfRangeException()
    {
        BatchOrder?[] orders = { new BatchOrder(12m), new BatchOrder(18m) };

        Assert.Throws<IndexOutOfRangeException>(() => BatchOrderLookup.ReadOrderTotal(orders, -1));
    }

    [Fact]
    public void ValidInRangeLoop_ComputesExactSumWithoutThrowing()
    {
        BatchOrder[] orders = { new BatchOrder(12m), new BatchOrder(18m), new BatchOrder(30m) };

        Assert.Equal(60m, BatchOrderLookup.SumValidOrders(orders));
    }

    [Fact]
    public void CustomResultProperty_ReturnsPlainDecimalValue()
    {
        var outcome = new BatchAdjustmentOutcome(42m);
        Assert.Equal(42m, outcome.Result);
    }
}
