using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.Json.Serialization;
using Jetlink;
using Microsoft.VisualStudio.TestTools.UnitTesting;

[assembly: DoNotParallelize]

[TestClass]
[System.Runtime.Versioning.SupportedOSPlatform("windows")]
public class Tests
{
  private static string[] Demos => Directory.GetFiles(Path.Combine(AppContext.BaseDirectory, "Demo"));

  /// <summary>The Swift tests write the demos and check them, so both sides agree on every name.</summary>
  [TestMethod]
  public void EveryFieldTheServerSendsIsRead()
  {
    var strict = new JsonSerializerOptions(WindowState.Json)
    {
      UnmappedMemberHandling = JsonUnmappedMemberHandling.Disallow,
      RespectRequiredConstructorParameters = true,
      RespectNullableAnnotations = true,
    };
    Assert.IsTrue(Demos.Length >= 9);
    foreach (var demo in Demos)
    {
      var state = JsonSerializer.Deserialize<WindowState>(File.ReadAllText(demo), strict);
      Assert.IsNotNull(state, demo);
    }
  }

  [TestMethod]
  public async Task AServerIsShownToldAndStopped()
  {
    var server = Fake("while ($null -ne ($line = [Console]::In.ReadLine())) { [Console]::Error.WriteLine(\"told $line\") }; exit 0");
    var told = false;
    server.Logged += () => told |= server.Lines.Last().EndsWith("told use ref:4444");
    server.Start();
    await Until(() => server.State.Summary.Text == "Comma connected");
    Assert.IsTrue(server.Running);
    server.Send("use ref:4444");
    await Until(() => told);
    await server.Stop();
    Assert.IsFalse(server.Running);
    Assert.AreEqual("Stopped", server.State.Summary.Text);
  }

  [TestMethod]
  public async Task AServerThatCannotServeLeavesItsReason()
  {
    var server = Fake("exit 1");
    server.Start();
    await Until(() => !server.Running);
    Assert.AreEqual("Comma connected", server.State.Summary.Text);
  }

  [TestMethod]
  public async Task AServerThatDiesStartsAgain()
  {
    var server = Fake("exit 3");
    var (served, restarting) = (0, false);
    server.Changed += () =>
    {
      if (server.State.Summary.Text == "Comma connected") served++;
      restarting |= server.State.Summary.Text == "Restarting…";
    };
    server.Start();
    await Until(() => served > 1);
    Assert.IsTrue(restarting);
    await server.Stop();
  }

  /// <summary>As the PC starts, the graphics driver may come after the service.</summary>
  [TestMethod]
  public async Task AServiceTriesAgainWhenItCannotServe()
  {
    var server = Fake("exit 1", keepTrying: true);
    server.Start();
    await Until(() => server.Lines.Count(line => line.Contains("cannot serve yet")) > 1);
    Assert.IsTrue(server.Running);
    Assert.AreEqual("Comma connected", server.State.Summary.Text);
    await server.Stop();
    Assert.IsFalse(server.Running);
  }

  [TestMethod]
  public async Task AWindowComesAndGoesAndTheServiceServesOn()
  {
    var (pipe, stop) = ($"jl{Environment.ProcessId}", new CancellationTokenSource());
    var server = Fake("[Console]::Error.WriteLine('up'); while ($null -ne ($line = [Console]::In.ReadLine())) { [Console]::Error.WriteLine(\"told $line\") }; exit 0");
    var host = new ServiceHost(server, pipe);
    var loop = new OneThread();
    var service = Task.Run(() => loop.Run(() => host.Run(stop.Token)));

    var first = new ServiceClient(pipe);
    first.Start();
    await Until(() => first.State.Summary.Text == "Comma connected" && first.Running && Has(first, "up"));
    first.Send("use ref:4444");
    await Until(() => Has(first, "told use ref:4444"));
    await first.Close();

    // The next window gets what came before it.
    var second = new ServiceClient(pipe);
    second.Start();
    await Until(() => second.State.Summary.Text == "Comma connected" && Has(second, "told use ref:4444"));
    // Two at a time, as with two users signed in.
    var third = new ServiceClient(pipe);
    third.Start();
    await Until(() => third.Running);

    second.Send(@"import \\elsewhere\share\model.onnx");
    await Until(() => Has(second, @"Not adding \\elsewhere\share\model.onnx"));
    second.Send(@"import C:\model.onnx");
    await Until(() => Has(second, @"told import C:\model.onnx"));
    Assert.IsFalse(Has(second, @"told import \\elsewhere"));

    await second.Stop();
    await Until(() => !second.Running && !third.Running);
    third.Start();
    await Until(() => second.Running && third.Running);

    loop.Post(_ => server.Restart(), null);
    await Until(() => second.Lines.Count(line => line.EndsWith(" up")) == 3);

    stop.Cancel();
    await service.WaitAsync(TimeSpan.FromSeconds(30));
    Assert.IsFalse(server.Running);
    await Until(() => second.State.Summary.Text == "Service not running");
    await second.Close();
    await third.Close();

    static bool Has(ServiceClient window, string end) => window.Lines.Any(line => line.Contains(end));
  }

  [TestMethod]
  public void ALogThatGrowsIsPutAside()
  {
    var folder = Directory.CreateTempSubdirectory("jetlink").FullName;
    var file = Path.Combine(folder, "jetlink.log");
    var server = new ServerProcess("none", "", file);
    var line = new string('x', 1_000_000);
    for (var i = 0; i < 6; i++) server.Log(line);
    Assert.IsTrue(new FileInfo(file + ".old").Length > 5_000_000);
    Assert.IsTrue(new FileInfo(file).Length < 5_000_000);
  }

  /// <summary>A server that shows driving.json, then runs `script`.</summary>
  private static ServerProcess Fake(string script, bool keepTrying = false)
  {
    var folder = Directory.CreateTempSubdirectory("jetlink").FullName;
    var window = Path.Combine(folder, "window.json");
    File.WriteAllText(window, JsonNode.Parse(File.ReadAllText(Demos.First(demo => demo.EndsWith("driving.json"))))!.ToJsonString());
    var file = Path.Combine(folder, "fake.ps1");
    File.WriteAllText(file, $"[Console]::Out.WriteLine([IO.File]::ReadAllText('{window}'))\n{script}\n");
    return new("powershell", $"-NoProfile -ExecutionPolicy Bypass -File \"{file}\"", Path.Combine(folder, "logs", "jetlink.log"), keepTrying);
  }

  private static async Task Until(Func<bool> condition)
  {
    for (var tries = 0; !condition(); tries++)
    {
      Assert.IsTrue(tries < 600, "waited 30 seconds");
      await Task.Delay(50);
    }
  }
}
