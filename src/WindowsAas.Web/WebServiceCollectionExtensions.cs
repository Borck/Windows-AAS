using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.DependencyInjection.Extensions;
using MudBlazor.Services;
using WindowsAas.Web.Logging;

namespace WindowsAas.Web;

/// <summary>DI helpers for the admin web UI.</summary>
public static class WebServiceCollectionExtensions
{
  /// <summary>
  /// Registers MudBlazor, the interactive-server Razor components, and the shared
  /// <see cref="LogStore"/> used by the log viewer.
  /// </summary>
  public static IServiceCollection AddWindowsAasWebUi(this IServiceCollection services)
  {
    services.AddMudServices();
    services.AddRazorComponents().AddInteractiveServerComponents();
    // TryAdd: the host registers its own instance first (the one its log sink fills);
    // a second registration here would shadow it and leave the log viewer empty.
    services.TryAddSingleton<LogStore>();
    return services;
  }
}
