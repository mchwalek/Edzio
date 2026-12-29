# Send whole folders from the Send page (#14)

## Intent

The design promises folder sharing without zipping. Today the Send page picks files only, and a dropped folder is ignored. A user should be able to pick or drop a folder and the receiver should get the same tree.

## Decisions (owner)

1. The Send list shows one row per selected item. A folder row reads `📁 Photos (12 files, 34 MB)`. A new "Pick Folder" button sits next to "Pick Files".
2. One send can mix files and folders. Both pickers and drag-and-drop add to the selection. They no longer replace it.
3. Empty subfolders are kept. The manifest gets an optional `Directories` list.
4. A name collision at the receiver keeps today's behavior: the tree merges into an existing folder and same-named files are overwritten. Renaming to `Photos (2)` is a follow-up issue.

## What exists

- `FileEntry.RelativePath` already carries forward-slash relative paths, and `TransferManifestBuilder` already walks folders (`Photos/2024/a.jpg`). The receiver already creates subfolders. Nested folders need no wire change.
- The sender reads every file from the parent of the first selected item (`SendViewModel`, `TransferRunner`). Items from different parent folders fail.
- The receiver combines manifest paths with the download folder without checks (`ChunkEngine.GetFinalFilePath`). A manifest path such as `../../x` or `C:/x` writes outside the download folder.

## Approaches considered

- **Per-file source paths (chosen).** The builder returns the manifest plus the full source path of each file. The sender reads from those paths. This fixes mixing items from different parents and keeps local paths off the wire.
- **Common root folder.** Compute the longest common parent of all items. It breaks for items on different drives, and it changes relative paths on the wire.
- **Zip the folder.** The design rules this out.

## Design

### Wire format

`TransferManifest` gets a required fourth member, `Directories`: the forward-slash relative path of every folder in the sent trees, the top folder included. It is an empty list for a files-only send. Wire compatibility with older versions is not needed until the end of Phase 1, so the field is not optional. No message type changes.

### Sender (Core)

- `TransferManifestBuilder.BuildSourceAsync(sessionId, paths)` returns a `TransferSource`: the manifest plus the local path of each file and folder.
- The builder rejects a selection in which two items get the same relative path, compared case-insensitively. Examples: two folders named `Photos`, or a file `Photos` and a folder `Photos`. It throws `TransferException` before any connection opens.
- `TransferSession.SendAsync` and `ChunkEngine.ReadChunksAsync` take a `TransferSource`. The old `sourceRoot` overloads are gone. Tests use `TransferSource.InFolder(root, manifest)`.

### Receiver (Core)

- `TransferSource` owns the path rules as constructor invariants, so no instance can hold an unsafe path. A path is safe when it is not empty and `Path.IsPathRooted` is false. No segment can be empty, `.` or `..`, or contain a character from `Path.GetInvalidFileNameChars`. On Windows, two rules have no framework API: a segment must not end in a dot or a space, because Windows trims those, and it must not be a device name (`CON`, `NUL`, `COM1` and the rest). `TransferSource.InFolder` also checks with `Path.GetRelativePath` that each resolved path stays under the download folder.
- `TransferSession.ReceiveAsync` calls `TransferSource.InFolder(outputRoot, manifest)` right after it reads the manifest, before it touches the disk or the database. On failure it sends an Error message to the sender and throws `TransferException`.
- `ChunkEngine.OpenPartStream` and `FinalizeFile` take the `TransferSource` and use its resolved paths.
- The receiver creates each `Directories` entry before it opens the `.part` files.

### Resume

Resume already works per session ID: the receiver lists the chunks it has, and the sender skips them. Folders change nothing here. A Core test interrupts a nested-folder transfer and resumes it with the same session ID, then checks that the sender skips the chunks the receiver has. The desktop app still makes a new session ID for each send, so a manual retry does not resume. That is unchanged and out of scope.

### Desktop

- `SendViewModel` keeps the selection as items (path, is-folder, display text) and adds `PickFolderCommand`, which uses the registered `IFolderPicker`, and `ClearCommand`. The new controls have AutomationIds `SendPickFolderButton` and `SendClearButton`.
- The drop handler accepts `StorageFolder` items too.
- Both send paths use `BuildSourceAsync` and the new `SendAsync` overload.

### CLI and harness

- The CLI sends with `TransferSource`.
- `Invoke-TransferTest.ps1` gets `-SendFolder <name>`. The scenario sends the flat files and that folder in one send, compares the file hashes of the whole tree, and checks that every source folder, empty ones too, exists at the receiver.
- `Invoke-RoundTrip.ps1` adds a nested test folder with an empty subfolder to every leg (LAN and WebRTC, both directions).
- The UI smoke suite picks a folder with the real folder picker on the host, and its UI transfer sends files plus the nested folder.

## Non-goals

- Renaming on collision (follow-up issue).
- Resume across manual retries in the desktop app.
- #28, #20, #15 and #16.
