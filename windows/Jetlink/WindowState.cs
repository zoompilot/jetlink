using System.Text.Json;

namespace Jetlink;

/// <summary>What the window shows, a line of JSON from the server. Its words,
/// numbers and buttons are written in JetlinkUI/WindowState.swift.</summary>
public sealed record WindowState(
  Mark Summary, string Detail, string[] Tray, bool KeepAwake, Benchmark Benchmark, Section[] Sections, string Disk,
  string? Warning = null, string? Error = null, string? Runtime = null, Engine? Engine = null,
  Frames? Frames = null, string? Placeholder = null, Mark? ListWarning = null)
{
  public static readonly JsonSerializerOptions Json = new(JsonSerializerDefaults.Web);

  /// <summary>What the server says before it starts, for while there is none.</summary>
  public static readonly WindowState Stopped = JsonSerializer.Deserialize<WindowState>(
    typeof(WindowState).Assembly.GetManifestResourceStream("stopped.json")!, Json)!;

  public static WindowState Parse(string json) => JsonSerializer.Deserialize<WindowState>(json, Json)!;
}

/// <summary>A few words with an icon. Tone: neutral, info, good, warning or bad.</summary>
public sealed record Mark(string Text, string Tone, string? Help = null);

/// <summary>A button. Send goes to the server, once Confirm is answered.</summary>
public sealed record Command(string Title, string Send, string? Help = null, Question? Confirm = null);

public sealed record Question(string Title, string Message, string Button);

/// <summary>Frac is null while there is nothing to go by.</summary>
public sealed record Progress(string Text, double? Frac = null);

public sealed record Engine(string Title, string? Detail = null, Mark? Badge = null, Progress? Progress = null, Command? Button = null);

public sealed record Frames(string Headroom, Mark Badge, string Figures, double BudgetMs, Stage[] Stages);

public sealed record Stage(string Title, string Detail, double Ms, string Text);

/// <summary>Buttons start a run, which Blocker is in the way of. Progress, Figures
/// and Cancel are of the run under way.</summary>
public sealed record Benchmark(
  string Model, Command[] Buttons, Fact[] Figures,
  string? Blocker = null, Progress? Progress = null, Command? Cancel = null, string? Failure = null, Result? Result = null);

public sealed record Fact(string Title, string Text);

public sealed record Result(
  string Title, Mark Verdict, string Detail, Fact[] Figures, Fact[] Facts, Interval[] Intervals, string Report);

/// <summary>Ten seconds of a run, with a Badge when they were not fast enough.</summary>
public sealed record Interval(string Time, string Text, Mark? Badge = null);

public sealed record Section(Model[] Models, string? Title = null);

public sealed record Model(
  string Name, string[] Tags, string Detail, Command[] Menu,
  Mark? Badge = null, Progress? Progress = null, Command? Button = null, string? Path = null);
