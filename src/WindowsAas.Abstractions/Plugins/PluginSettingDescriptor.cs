using System.Diagnostics.CodeAnalysis;

namespace WindowsAas.Abstractions.Plugins;

/// <summary>Data type of a plugin setting; drives the input control the admin UI renders.</summary>
public enum PluginSettingType
{
  [SuppressMessage("Naming", "CA1720:Identifier contains type name",
    Justification = "Serialized as \"string\" in plugin.json; the natural name for manifest authors.")]
  String,
  Number,
  Boolean,

  /// <summary>One value out of <see cref="PluginSettingDescriptor.AllowedValues"/>.</summary>
  Enum,

  /// <summary>
  /// Sensitive value. Stored encrypted by the host and never sent back to the
  /// browser once set; an empty value on save means "keep the current secret".
  /// </summary>
  Secret,
}

/// <summary>
/// Declares one admin-configurable setting of a plugin. Part of the
/// <see cref="PluginManifest"/> (<c>plugin.json</c>) so the admin UI can render a
/// configuration form without loading the plugin assembly. Values are delivered to
/// the plugin via <see cref="IPluginContext.Configuration"/> keyed by <see cref="Key"/>.
/// </summary>
public sealed record PluginSettingDescriptor
{
  /// <summary>Configuration key the plugin reads, e.g. <c>maxRunSeconds</c>.</summary>
  public required string Key { get; init; }

  /// <summary>Human readable field label shown in the admin UI.</summary>
  public required string Label { get; init; }

  /// <summary>Optional helper text shown under the input.</summary>
  public string? Description { get; init; }

  public PluginSettingType Type { get; init; } = PluginSettingType.String;

  /// <summary>Whether a value must be provided before the configuration can be saved.</summary>
  public bool Required { get; init; }

  /// <summary>Value the host supplies when the admin has not set one.</summary>
  public string? DefaultValue { get; init; }

  /// <summary>Valid values for <see cref="PluginSettingType.Enum"/> settings.</summary>
  public IReadOnlyList<string> AllowedValues { get; init; } = [];
}
