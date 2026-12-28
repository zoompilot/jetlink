using System.Text.Json;

namespace Jetlink;

/// <summary>What the window shows, a line of JSON from the server. Its words,
/// numbers and buttons are written in JetlinkUI/WindowState.swift.</summary>
public sealed record WindowState(
  Mark Summary, string Detail, string[] Tray, bool KeepAwake, Section[] Sections, string Disk,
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

public sealed record Engine(string Title, Command[] Buttons, string? Detail = null, Mark? Badge = null, Progress? Progress = null);

public sealed record Frames(string Headroom, Mark Badge, string[] Figures, double BudgetMs, Stage[] Stages);

public sealed record Stage(string Title, string Detail, double Ms, string Text);

public sealed record Section(Model[] Models, string? Title = null);

public sealed record Model(
  string Id, string Name, string[] Tags, string Detail, Command[] Menu,
  Mark? Badge = null, Progress? Progress = null, Command? Button = null, string? Path = null);
