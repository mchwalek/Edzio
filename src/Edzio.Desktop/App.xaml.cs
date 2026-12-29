using Edzio.Core.Persistence;
using Edzio.Desktop.Services;
using Microsoft.Extensions.Logging;

namespace Edzio.Desktop;

public partial class App : Application
{
    private const string CleanupComponent = "Cleanup";

    public App()
    {
        InitializeComponent();
    }

    protected override Window CreateWindow(IActivationState? activationState)
    {
        var services = IPlatformApplication.Current!.Services;

        // Route SIPSorcery's internal logger to our file log
        SIPSorcery.LogFactory.Set(services.GetRequiredService<ILoggerFactory>());
        EdzioLog.Info("App", $"Edzio starting. Build: {BuildInfo.BuildTimestamp}. Log: {EdzioLog.LogPath}");

        // Create the DB schema on first run, and add the columns that a newer version needs.
        using (var scope = services.CreateScope())
        {
            var db = scope.ServiceProvider.GetRequiredService<TransferDbContext>();
            TransferDbSchema.EnsureCreated(db);
        }

        // Delete expired transfer records off the UI thread. A failure is logged and does not stop the app.
        _ = Task.Run(() => DeleteExpiredSessionsAsync(services));

        return new Window(services.GetRequiredService<AppShell>());
    }

    private static async Task DeleteExpiredSessionsAsync(IServiceProvider services)
    {
        try
        {
            using var scope = services.CreateScope();
            var repository = scope.ServiceProvider.GetRequiredService<TransferRepository>();
            var cleanup = new ExpiredSessionCleanup(repository, new EdzioComponentLogger(CleanupComponent));
            var result = await cleanup.RunAsync(ExpiredSessionCleanup.DefaultMaxInactivity);
            EdzioLog.Info(CleanupComponent,
                $"Deleted {result.SessionsDeleted} expired sessions and {result.PartFilesDeleted} .part files.");
        }
        catch (Exception ex)
        {
            EdzioLog.Error(CleanupComponent, "Expired session cleanup failed.", ex);
        }
    }
}
