namespace Edzio.Core.Persistence;

public enum TransferDirection { Send, Receive }
public enum TransferStatus { InProgress, Completed, Failed }

public class TransferSessionEntity
{
    public string SessionId { get; set; } = "";
    public string PeerName { get; set; } = "";
    public TransferDirection Direction { get; set; }
    public string ManifestJson { get; set; } = "";
    public TransferStatus Status { get; set; }
    public DateTimeOffset CreatedAt { get; set; } = DateTimeOffset.UtcNow;

    /// <summary>
    /// The time of the last write to this session or to its received chunks.
    /// The session expires when this time is older than the retention period.
    /// </summary>
    public DateTimeOffset LastActivityAt { get; set; }

    /// <summary>
    /// The full path of the folder that a receive writes its files to.
    /// The value is <c>null</c> for a send, and for a session that was saved before this column existed.
    /// </summary>
    public string? OutputRoot { get; set; }

    public ICollection<ReceivedChunkEntity> ReceivedChunks { get; set; } = new List<ReceivedChunkEntity>();
}
