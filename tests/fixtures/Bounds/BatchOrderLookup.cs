namespace BoundsLab;

public sealed class BatchOrder
{
    public decimal Total { get; }

    public BatchOrder(decimal total)
    {
        Total = total;
    }
}

/// <summary>
/// Concrete runtime-check contrast fixture (w02):
///   * Compiles cleanly even when an index equals array.Length or a slot holds null.
///   * In-range null element throws NullReferenceException on `.Total` dereference
///     (null-forgiving `!` emits zero runtime check).
///   * Index equal to array.Length throws IndexOutOfRangeException BEFORE dereferencing `.Total`.
///   * Observing an exception alone says nothing about a particular JIT machine instruction.
/// </summary>
public static class BatchOrderLookup
{
    public static decimal ReadOrderTotal(BatchOrder?[] orders, int index)
    {
        return orders[index]!.Total;
    }

    public static decimal SumValidOrders(BatchOrder[] orders)
    {
        decimal sum = 0m;
        for (int i = 0; i < orders.Length; i++)
        {
            sum += orders[i].Total;
        }

        return sum;
    }
}

/// <summary>
/// Plain domain value exposing a `.Result` property (negative case: never CA1849).
/// </summary>
public sealed class BatchAdjustmentOutcome
{
    public decimal Result { get; }

    public BatchAdjustmentOutcome(decimal result)
    {
        Result = result;
    }
}
