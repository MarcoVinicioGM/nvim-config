namespace ShipmentLab;

public sealed class Shipment
{
    public int Count { get; set; }

    public Shipment(int count)
    {
        Count = count;
    }
}

public static class BatchAdjustments
{
    public static void AdjustByValue(Shipment shipment)
    {
        shipment.Count += 1;
        shipment = new Shipment(20);
    }

    public static void AdjustByRef(ref Shipment shipment)
    {
        shipment.Count += 1;
        shipment = new Shipment(20);
    }
}

public struct ShipmentLedger
{
    public List<int> Adjustments;

    public ShipmentLedger(List<int> adjustments)
    {
        Adjustments = adjustments;
    }
}

public struct ShipmentEstimate
{
    public int Count;

    public ShipmentEstimate(int count)
    {
        Count = count;
    }
}
