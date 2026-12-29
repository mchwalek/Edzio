using Microsoft.EntityFrameworkCore;

namespace Edzio.Core.Persistence;

/// <summary>
/// Creates the transfer database and upgrades a database that an older app version created.
/// </summary>
/// <remarks>
/// The app uses <see cref="Microsoft.EntityFrameworkCore.Infrastructure.DatabaseFacade.EnsureCreated"/>, not migrations.
/// <c>EnsureCreated</c> does not change a database that already has tables.
/// This class adds each column that is missing.
/// </remarks>
public static class TransferDbSchema
{
    private const string SessionsTable = "Sessions";

    // Columns that later app versions added to the Sessions table, with the SQL type for ALTER TABLE.
    private static readonly (string Name, string Definition)[] AddedSessionColumns =
    {
        (nameof(TransferSessionEntity.LastActivityAt), "INTEGER NOT NULL DEFAULT 0"),
        (nameof(TransferSessionEntity.OutputRoot), "TEXT NULL"),
    };

    /// <summary>
    /// Creates the database if it does not exist. Adds each column that the current model has and the database does not have.
    /// </summary>
    /// <param name="db">The context for the database.</param>
    /// <remarks>
    /// When this method adds <see cref="TransferSessionEntity.LastActivityAt"/>, it copies
    /// <see cref="TransferSessionEntity.CreatedAt"/> into it for each existing row.
    /// </remarks>
    public static void EnsureCreated(TransferDbContext db)
    {
        db.Database.EnsureCreated();

        var existing = GetColumnNames(db, SessionsTable);
        var addedLastActivity = false;
        foreach (var (name, definition) in AddedSessionColumns)
        {
            if (existing.Contains(name))
                continue;

            // The names come from the constant list above, not from user input.
#pragma warning disable EF1002
            db.Database.ExecuteSqlRaw($"ALTER TABLE \"{SessionsTable}\" ADD COLUMN \"{name}\" {definition}");
#pragma warning restore EF1002
            addedLastActivity |= name == nameof(TransferSessionEntity.LastActivityAt);
        }

        if (addedLastActivity)
            CopyCreatedAtToLastActivity(db);
    }

    private static HashSet<string> GetColumnNames(TransferDbContext db, string table)
    {
        var names = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        var connection = db.Database.GetDbConnection();
        db.Database.OpenConnection();
        try
        {
            using var cmd = connection.CreateCommand();
            cmd.CommandText = $"PRAGMA table_info(\"{table}\")";
            using var reader = cmd.ExecuteReader();
            var nameOrdinal = reader.GetOrdinal("name");
            while (reader.Read())
                names.Add(reader.GetString(nameOrdinal));
        }
        finally
        {
            db.Database.CloseConnection();
        }
        return names;
    }

    private static void CopyCreatedAtToLastActivity(TransferDbContext db)
    {
        foreach (var session in db.Sessions.ToList())
            session.LastActivityAt = session.CreatedAt;
        db.SaveChanges();
    }
}
