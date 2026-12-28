using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.Json.Serialization;
using Jetlink;
using Microsoft.VisualStudio.TestTools.UnitTesting;

[assembly: DoNotParallelize]

[TestClass]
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
    Assert.IsTrue(Demos.Length >= 7);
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

  /// <summary>A server that shows driving.json, then runs `script`.</summary>
  private static ServerProcess Fake(string script)
  {
    var folder = Directory.CreateTempSubdirectory("jetlink").FullName;
    var window = Path.Combine(folder, "window.json");
    File.WriteAllText(window, JsonNode.Parse(File.ReadAllText(Demos.First(demo => demo.EndsWith("driving.json"))))!.ToJsonString());
    var file = Path.Combine(folder, "fake.ps1");
    File.WriteAllText(file, $"[Console]::Out.WriteLine([IO.File]::ReadAllText('{window}'))\n{script}\n");
    return new("powershell", $"-NoProfile -ExecutionPolicy Bypass -File \"{file}\"", Path.Combine(folder, "logs", "jetlink.log"));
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
