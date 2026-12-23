namespace DispatchLab;

/// <summary>
/// Concrete non-virtual base fee schedule used for exact CS0108 positive fixture.
/// </summary>
public class StandardFeeSchedule
{
    public List<string> CallTrace { get; } = new();

    public decimal CalculateFee(decimal amount)
    {
        CallTrace.Add("StandardFeeSchedule.CalculateFee");
        return amount * 0.10m;
    }
}

/// <summary>
/// Exact positive source fixture for CS0108:
/// Declares CalculateFee without `new` over a non-virtual base method.
/// Calls resolve statically based on the variable's declared compile-time type.
/// </summary>
public sealed class AccidentalNonVirtualHidingFeeSchedule : StandardFeeSchedule
{
    public decimal CalculateFee(decimal amount)
    {
        CallTrace.Add("AccidentalNonVirtualHidingFeeSchedule.CalculateFee");
        return amount * 0.05m;
    }
}

/// <summary>
/// Concrete virtual base fee schedule used for exact CS0114 positive fixture
/// and virtual/override vs intentional `new` negative fixtures.
/// </summary>
public class VirtualBaseFeeSchedule
{
    public List<string> CallTrace { get; } = new();

    public virtual decimal CalculateFee(decimal amount)
    {
        CallTrace.Add("VirtualBaseFeeSchedule.CalculateFee");
        return amount * 0.10m;
    }
}

/// <summary>
/// Exact positive source fixture for CS0114:
/// Hides inherited virtual CalculateFee without `override` or `new`.
/// Calls through VirtualBaseFeeSchedule run the base body; calls through derived run derived.
/// </summary>
public sealed class AccidentalVirtualHidingFeeSchedule : VirtualBaseFeeSchedule
{
    public decimal CalculateFee(decimal amount)
    {
        CallTrace.Add("AccidentalVirtualHidingFeeSchedule.CalculateFee");
        return amount * 0.04m;
    }
}

/// <summary>
/// Negative fixture for the method-only two-call drill restriction:
/// Hiding a field (not a method) must NOT trigger the two-call method dispatch drill.
/// </summary>
public class BaseRateHolder
{
    public decimal Rate = 0.10m;
}

public sealed class HiddenRateFieldHolder : BaseRateHolder
{
    public decimal Rate = 0.05m;
}
