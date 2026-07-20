namespace WindowsAas.Plugins.Automation;

/// <summary>Result of executing an <see cref="AutomationTask"/>.</summary>
/// <param name="ExitCode">Process exit code (or -1 if it failed to start).</param>
/// <param name="StartedUtc">When execution started.</param>
/// <param name="Error">Failure detail, if any.</param>
public readonly record struct TaskRunResult(int ExitCode, DateTimeOffset StartedUtc, string? Error);

/// <summary>Executes automation tasks as host processes.</summary>
public interface ITaskRunner
{
  /// <param name="task">The task to execute.</param>
  /// <param name="timeout">
  /// Maximum run time before the task is killed; <see cref="Timeout.InfiniteTimeSpan"/>
  /// (or any non-positive value) disables the limit.
  /// </param>
  /// <param name="ct">Cancels the run.</param>
  Task<TaskRunResult> RunAsync(AutomationTask task, TimeSpan timeout, CancellationToken ct = default);
}
