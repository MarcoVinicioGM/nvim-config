namespace FixtureLab;

public sealed class Shipment
{
    public int Count { get; set; }
}

public static class Example
{
    public static void Rebind(Shipment item)
    {
        item.Count += 1;
        item = new Shipment { Count = 20 };
    }
}
