# Expire transfer records after 7 days of inactivity (issue #16)

## Why

The design spec (`2026-06-26-edzio-design.md`, Resume Protocol) says sessions expire after 7 days of inactivity and their SQLite rows are deleted. `TransferRepository.DeleteExpiredSessionsAsync` exists, but nothing calls it, so `transfers.db` only grows. A failed or cancelled receive also leaves `<name>.part` files in the download folder, and nothing removes them.

## Goals

- On startup the desktop app deletes every session whose last activity is more than 7 days old, with its received-chunk rows.
- For each deleted receive session that did not complete, the app deletes its `.part` files.
- The cleanup runs off the UI thread. A failure is logged and never stops the app.
- A session that a transfer uses now, or used in the last 7 days, stays.

## Non-goals

- No periodic cleanup while the app runs. One run per launch is enough for a 7-day window.
- No setting for the retention period.
- No deletion of folders that a partial folder transfer created. They can hold user files.
- No change to the CLI. It uses a new temporary database for each run.

## What "inactivity" means

The spec says "inactivity", so the age counts from the last activity, not from `CreatedAt`. A new column `LastActivityAt` gets the current time when the repository saves a session, marks chunks received, or changes the status. A resumed transfer marks chunks, so its session stays fresh.

## Approaches

1. **Last-activity column plus stored output folder (chosen).** Add `LastActivityAt` and `OutputRoot` to the session row. Receive passes its output folder to `SaveSessionAsync`. Cleanup finds the `.part` files from the stored folder and the stored manifest. Cost: a schema change for existing databases, and a one-argument change in `TransferSession.ReceiveAsync`.
2. **Keep `CreatedAt`, guess the folder from Settings.** No schema change. But a session that is resumed on day 8 would be deleted during use, and a changed download folder would leave `.part` files behind or match a file that belongs to someone else. This breaks the spec and the done-when.
3. **Switch to EF Core migrations.** The clean long-term answer, but existing databases have no migration history, so `Migrate()` would try to create tables that exist. It also adds a design-time package. Too large for this issue.

## Design

- `TransferSessionEntity` gets `LastActivityAt` (stored as UTC ticks, an INTEGER, so SQLite can compare it in SQL) and `OutputRoot` (nullable text).
- `TransferDbSchema.EnsureCreated(TransferDbContext)` replaces the bare `EnsureCreated()` call in `App.xaml.cs`. It creates the database, adds a missing column with `ALTER TABLE`, and copies `CreatedAt` into `LastActivityAt` for old rows.
- `TransferRepository` takes an optional `TimeProvider`. Every write sets `LastActivityAt`. `DeleteExpiredSessionsAsync(maxAge)` selects and deletes the expired sessions and their chunk rows in one immediate SQLite transaction, then returns the deleted rows.
- `ExpiredSessionCleanup.RunAsync` calls the repository, then deletes `.part` files of the deleted, incomplete receive sessions. It skips a path that a remaining incomplete receive session also uses (a retry of the same files gets a new session ID but the same `.part` path), and a path that is not inside the stored output folder. It logs each file it cannot delete and continues.
- `App.CreateWindow` starts the cleanup with `Task.Run` after the schema check and logs the result.

## Tests

- An 8-day-old session is gone and a 6-day-old one stays (`FakeTimeProvider`).
- A session created 8 days ago with chunk activity 2 days ago stays.
- Chunk rows of a deleted session are gone.
- A database with the old schema gets the new columns and keeps its rows.
- Cleanup deletes the `.part` files of an expired incomplete receive, keeps them for a completed or send session, keeps a `.part` path that a live session shares, and ignores a manifest path outside the output folder.
- A locked `.part` file is logged and the cleanup continues.

## Rulings

- Inactivity means last activity (spec wording). Old rows start with `LastActivityAt = CreatedAt`, so nothing expires earlier than the old rule allowed.
- Rows without `OutputRoot` (written before this change) lose their rows but keep any `.part` files. Guessing the folder can delete the wrong file.
- The cleanup runs once at startup. A receive can only start after a user action in the window, so it cannot overlap the cleanup in practice. The delete and the expiry check share one transaction, so a transfer that writes during the cleanup keeps its session.
