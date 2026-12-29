using Edzio.Core.Transfer;
using FluentAssertions;
using Xunit;

namespace Edzio.Core.Tests.Transfer;

public class PathComparisonTests
{
    [Fact]
    public void ComparerAndComparison_FollowTheLocalOs()
    {
        bool ignoreCase = OperatingSystem.IsWindows() || OperatingSystem.IsMacOS();

        PathComparison.Comparer.Equals("Photos", "photos").Should().Be(ignoreCase);
        string.Equals("Photos", "photos", PathComparison.Comparison).Should().Be(ignoreCase);
        PathComparison.Comparer.Equals("Photos", "Photos").Should().BeTrue();
    }
}
