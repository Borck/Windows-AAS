using Microsoft.Extensions.DependencyInjection;
using Shouldly;
using WindowsAas.Web;
using WindowsAas.Web.Logging;
using Xunit;

namespace WindowsAas.Tests;

public class WebServiceRegistrationTests
{
  [Fact]
  public void AddWindowsAasWebUi_keeps_the_log_store_the_host_registered_first()
  {
    var hostStore = new LogStore();
    var services = new ServiceCollection();
    services.AddSingleton(hostStore);

    services.AddWindowsAasWebUi();

    using var provider = services.BuildServiceProvider();
    provider.GetRequiredService<LogStore>().ShouldBeSameAs(hostStore);
  }
}
