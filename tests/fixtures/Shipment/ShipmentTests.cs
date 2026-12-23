using Xunit;

namespace ShipmentLab;

public sealed class ShipmentTests
{
    [Fact]
    public void ByValueParameter_BothCallerVariablesSeeIncrementedCount_RebindingIsLocalOnly()
    {
        // Fresh setup for Case 1: two caller variables point to the same Shipment(4).
        var first = new Shipment(4);
        var alias = first;

        BatchAdjustments.AdjustByValue(first);

        // Assert BOTH caller variables explicitly (oracle: 5 and 5).
        Assert.Equal(5, first.Count);
        Assert.Equal(5, alias.Count);
        Assert.Same(first, alias);
    }

    [Fact]
    public void ByRefParameter_FirstCallerVariableRebinds_SecondAliasKeepsIncrementedShipment()
    {
        // Fresh setup for Case 2: two caller variables point to a new Shipment(4).
        var first = new Shipment(4);
        var alias = first;

        BatchAdjustments.AdjustByRef(ref first);

        // Assert BOTH caller variables explicitly (oracle: 20 and 5).
        Assert.Equal(20, first.Count);
        Assert.Equal(5, alias.Count);
        Assert.NotSame(first, alias);
    }

    [Fact]
    public void StructCopyWithMutableList_CopiesReferenceField_NotClonedList()
    {
        // Fresh setup for Case 3: struct holding a mutable List<int> field.
        var first = new ShipmentLedger(new List<int> { 4 });
        var copy = first;

        // Mutating the shared list through the copied struct is visible in BOTH variables.
        copy.Adjustments.Add(5);

        Assert.Equal(new[] { 4, 5 }, first.Adjustments);
        Assert.Equal(new[] { 4, 5 }, copy.Adjustments);
        Assert.Same(first.Adjustments, copy.Adjustments);

        // Rebinding the list field on one struct variable replaces only that struct's field slot.
        copy.Adjustments = new List<int> { 20 };

        Assert.Equal(new[] { 4, 5 }, first.Adjustments);
        Assert.Equal(new[] { 20 }, copy.Adjustments);
        Assert.NotSame(first.Adjustments, copy.Adjustments);
    }

    [Fact]
    public void EqualStartingValuesVsTwoAliases_ValueCopyIsIndependentWhileAliasesShareStorage()
    {
        // Two equal starting struct values have independent storage.
        var estimateA = new ShipmentEstimate(10);
        var estimateB = estimateA;
        estimateB.Count += 5;

        Assert.Equal(10, estimateA.Count);
        Assert.Equal(15, estimateB.Count);

        // Two class variables aliasing one Shipment share the same object storage.
        var shipmentA = new Shipment(10);
        var shipmentB = shipmentA;
        shipmentB.Count += 5;

        Assert.Equal(15, shipmentA.Count);
        Assert.Equal(15, shipmentB.Count);
        Assert.Same(shipmentA, shipmentB);
    }
}
