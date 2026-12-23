namespace DispatchLab;

/// <summary>
/// Exact negative source fixtures for CS0108 and CS0114:
///   1. OverrideFeeSchedule uses `override` on a `virtual` base method (polymorphic dispatch; zero warnings).
///   2. IntentionalNewFeeSchedule uses explicit `new` (legal intentional hiding; zero CS0108/CS0114 warnings;
///      manual comparison only).
/// Zero custom interfaces: concrete fee schedules only.
/// </summary>
public sealed class OverrideFeeSchedule : VirtualBaseFeeSchedule
{
    public override decimal CalculateFee(decimal amount)
    {
        CallTrace.Add("OverrideFeeSchedule.CalculateFee");
        return amount * 0.04m;
    }
}

public sealed class IntentionalNewFeeSchedule : VirtualBaseFeeSchedule
{
    public new decimal CalculateFee(decimal amount)
    {
        CallTrace.Add("IntentionalNewFeeSchedule.CalculateFee");
        return amount * 0.04m;
    }
}
