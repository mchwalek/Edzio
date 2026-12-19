using Edzio.SignalingServer;
using Edzio.SignalingServer.Hubs;
using Edzio.SignalingServer.Services;
using Microsoft.Extensions.DependencyInjection.Extensions;

var builder = WebApplication.CreateBuilder(args);
var port = ServerPortResolver.Resolve(Environment.GetEnvironmentVariable("PORT"));
builder.WebHost.UseUrls($"http://0.0.0.0:{port}");
builder.Services.AddSignalR();
builder.Services.AddSingleton<IPairingCodeService, PairingCodeService>();
builder.Services.AddOptions<PairingRateLimitOptions>()
    .Bind(builder.Configuration.GetSection(PairingRateLimitOptions.SectionName))
    .Validate(
        o => o.MaxWrongAttempts > 0 && o.Window > TimeSpan.Zero,
        $"{PairingRateLimitOptions.SectionName}: MaxWrongAttempts and Window must be greater than zero.")
    .ValidateOnStart();
builder.Services.TryAddSingleton(TimeProvider.System);
builder.Services.AddSingleton<IJoinAttemptLimiter, JoinAttemptLimiter>();

var app = builder.Build();

app.MapHub<SignalingHub>("/signaling");
app.MapGet("/health", () => "ok");

app.Run();

public partial class Program { }
