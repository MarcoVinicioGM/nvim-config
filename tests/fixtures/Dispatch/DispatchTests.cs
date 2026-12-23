using Xunit;

namespace DispatchLab;

public sealed class DispatchTests
{
    [Fact]
    public void Cs0108AccidentalHiding_DispatchesByDeclaredVariableType()
    {
        var derivedVar = new AccidentalNonVirtualHidingFeeSchedule();
        StandardFeeSchedule baseVar = derivedVar;

        var baseResult = baseVar.CalculateFee(100m);
        var derivedResult = derivedVar.CalculateFee(100m);

        Assert.Same(baseVar, derivedVar);
        Assert.Equal(10m, baseResult);
        Assert.Equal(5m, derivedResult);
        Assert.Equal(
            new[]
            {
                "StandardFeeSchedule.CalculateFee",
                "AccidentalNonVirtualHidingFeeSchedule.CalculateFee",
            },
            derivedVar.CallTrace);
    }

    [Fact]
    public void Cs0114AccidentalHidingOfVirtual_DispatchesByDeclaredVariableType()
    {
        var derivedVar = new AccidentalVirtualHidingFeeSchedule();
        VirtualBaseFeeSchedule baseVar = derivedVar;

        var baseResult = baseVar.CalculateFee(100m);
        var derivedResult = derivedVar.CalculateFee(100m);

        Assert.Same(baseVar, derivedVar);
        Assert.Equal(10m, baseResult);
        Assert.Equal(4m, derivedResult);
        Assert.Equal(
            new[]
            {
                "VirtualBaseFeeSchedule.CalculateFee",
                "AccidentalVirtualHidingFeeSchedule.CalculateFee",
            },
            derivedVar.CallTrace);
    }

    [Fact]
    public void VirtualOverride_BothDeclaredTypesDispatchToDerivedBody()
    {
        var derivedVar = new OverrideFeeSchedule();
        VirtualBaseFeeSchedule baseVar = derivedVar;

        var baseResult = baseVar.CalculateFee(100m);
        var derivedResult = derivedVar.CalculateFee(100m);

        Assert.Same(baseVar, derivedVar);
        Assert.Equal(4m, baseResult);
        Assert.Equal(4m, derivedResult);
        Assert.Equal(
            new[]
            {
                "OverrideFeeSchedule.CalculateFee",
                "OverrideFeeSchedule.CalculateFee",
            },
            derivedVar.CallTrace);
    }

    [Fact]
    public void IntentionalNewHiding_CompilesCleanlyAndStillBindsToDeclaredType()
    {
        var derivedVar = new IntentionalNewFeeSchedule();
        VirtualBaseFeeSchedule baseVar = derivedVar;

        var baseResult = baseVar.CalculateFee(100m);
        var derivedResult = derivedVar.CalculateFee(100m);

        Assert.Same(baseVar, derivedVar);
        Assert.Equal(10m, baseResult);
        Assert.Equal(4m, derivedResult);
        Assert.Equal(
            new[]
            {
                "VirtualBaseFeeSchedule.CalculateFee",
                "IntentionalNewFeeSchedule.CalculateFee",
            },
            derivedVar.CallTrace);
    }
}
