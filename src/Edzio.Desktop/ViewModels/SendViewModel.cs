using System.Collections.ObjectModel;
using System.Windows.Input;
using CommunityToolkit.Maui.Storage;
using Edzio.Core.Discovery;
using Edzio.Core.Lan;
using Edzio.Core.Persistence;
using Edzio.Core.Signaling;
using Edzio.Core.Transfer;
using Edzio.Core.WebRtc;
using Edzio.Desktop.Services;
using Microsoft.Extensions.Logging;
using SIPSorcery.Net;

namespace Edzio.Desktop.ViewModels;

[QueryProperty(nameof(LocalPeerId), "localPeerId")]
public class SendViewModel : BaseViewModel, ITransferProgress
{
    private readonly ISignalingClient _signaling;
    private readonly SignalingConnectionManager _connectionManager;
    private readonly TransferRepository _repo;
    private readonly SettingsViewModel _settings;
    private readonly ILogger<WebRtcChannel> _webRtcLogger;
    private readonly ILocalDiscovery _discovery;

    private readonly IFolderPicker _folderPicker;

    /// <summary>The selected files and folders, one row for each item.</summary>
    public ObservableCollection<SendItem> SelectedItems { get; } = new();

    private List<string> SelectedPaths => SelectedItems.Select(i => i.Path).ToList();

    private string _pairingCode = "";
    private string _statusMessage = "Select files or a folder to send.";
    private double _progressValue = 0;
    private bool _showProgress = false;
    private bool _isComplete = false;
    private string _speedText = "—";
    private string _remainingText = "calculating…";
    private string _transferredText = "";
    private bool _isConnectionReady;
    private bool _isWaitingForConnection = true;

    /// <summary>
    /// The receiver's pairing code. Uppercased live as it is set, so the
    /// bound Entry always displays uppercase regardless of how the user typed it.
    /// </summary>
    public string PairingCode
    {
        get => _pairingCode;
        set => SetProperty(ref _pairingCode, value?.ToUpperInvariant() ?? string.Empty);
    }

    public string StatusMessage { get => _statusMessage; private set => SetProperty(ref _statusMessage, value); }
    public double ProgressValue { get => _progressValue; private set => SetProperty(ref _progressValue, value); }
    public bool ShowProgress { get => _showProgress; private set => SetProperty(ref _showProgress, value); }
    public bool IsComplete { get => _isComplete; private set => SetProperty(ref _isComplete, value); }

    public bool IsConnectionReady
    {
        get => _isConnectionReady;
        private set { SetProperty(ref _isConnectionReady, value); ((Command)SendCommand).ChangeCanExecute(); }
    }

    public bool IsWaitingForConnection { get => _isWaitingForConnection; private set => SetProperty(ref _isWaitingForConnection, value); }

    /// <summary>Current smoothed transfer rate, formatted for display (e.g. "2.4 MB/s").</summary>
    public string SpeedText { get => _speedText; private set => SetProperty(ref _speedText, value); }

    /// <summary>Estimated time remaining, formatted for display (e.g. "1:32 remaining").</summary>
    public string RemainingText { get => _remainingText; private set => SetProperty(ref _remainingText, value); }

    /// <summary>Bytes sent so far vs. total, formatted for display (e.g. "12.3 MB / 45.0 MB").</summary>
    public string TransferredText { get => _transferredText; private set => SetProperty(ref _transferredText, value); }

    private string? _localPeerId;

    /// <summary>Instance id of a nearby peer selected from the Home page, set via navigation query string.</summary>
    public string? LocalPeerId
    {
        get => _localPeerId;
        set
        {
            _localPeerId = value;
            ((Command)SendCommand).ChangeCanExecute();
            IsLocalPeerSend = !string.IsNullOrEmpty(value);
        }
    }

    private bool _isLocalPeerSend;

    /// <summary>True when sending directly to a nearby peer (no pairing code needed); the pairing-code input is hidden in this mode.</summary>
    public bool IsLocalPeerSend { get => _isLocalPeerSend; private set => SetProperty(ref _isLocalPeerSend, value); }

    public ICommand PickFilesCommand { get; }

    /// <summary>Opens the folder picker and adds the picked folder to the selection.</summary>
    public ICommand PickFolderCommand { get; }

    /// <summary>Removes all items from the selection.</summary>
    public ICommand ClearCommand { get; }

    public ICommand SendCommand { get; }

    public SendViewModel(ISignalingClient signaling, SignalingConnectionManager connectionManager,
        TransferRepository repo, SettingsViewModel settings, ILogger<WebRtcChannel> webRtcLogger, ILocalDiscovery discovery,
        IFolderPicker folderPicker)
    {
        _folderPicker = folderPicker;
        PickFolderCommand = new Command(async () => await PickFolderAsync());
        ClearCommand = new Command(ClearSelection, () => SelectedItems.Count > 0);
        _signaling = signaling;
        _connectionManager = connectionManager;
        _repo = repo;
        _settings = settings;
        _webRtcLogger = webRtcLogger;
        _discovery = discovery;
        Title = "Send";
        PickFilesCommand = new Command(async () => await PickFilesAsync());
        SendCommand = new Command(async () => await SendAsync(),
            () => SelectedItems.Count > 0 && !IsBusy && (IsConnectionReady || !string.IsNullOrEmpty(LocalPeerId)));

        ApplyConnectionState(connectionManager.State);
        connectionManager.StateChanged += (_, state) =>
            MainThread.BeginInvokeOnMainThread(() => ApplyConnectionState(state));
    }

    private void ApplyConnectionState(ConnectionManagerState state)
    {
        IsConnectionReady = state == ConnectionManagerState.Connected;
        IsWaitingForConnection = !IsConnectionReady;
    }

    private async Task PickFilesAsync()
    {
        var result = await FilePicker.PickMultipleAsync();
        if (result is null) return;
        AddPaths(result.Select(f => f.FullPath));
    }

    private async Task PickFolderAsync()
    {
        try
        {
            var result = await _folderPicker.PickAsync();
            if (result.IsSuccessful)
                AddPaths(new[] { result.Folder.Path });
        }
        catch (Exception ex)
        {
            EdzioLog.Warn("SendVM", $"Folder picker failed: {ex.Message}");
        }
    }

    private void ClearSelection()
    {
        SelectedItems.Clear();
        IsComplete = false;
        StatusMessage = "Select files or a folder to send.";
        RefreshSelectionCommands();
    }

    private void RefreshSelectionCommands()
    {
        ((Command)SendCommand).ChangeCanExecute();
        ((Command)ClearCommand).ChangeCanExecute();
    }

    /// <summary>
    /// Adds files and folders to the current selection and skips paths that are
    /// already in it (compared with <see cref="PathComparison.Comparison"/>). The file
    /// picker, the folder picker and drag-and-drop all use this method. A folder row
    /// gets its file count and size from a background thread.
    /// </summary>
    public void AddPaths(IEnumerable<string> paths)
    {
        var added = false;
        foreach (var path in paths)
        {
            if (string.IsNullOrWhiteSpace(path)) continue;
            if (SelectedItems.Any(i => string.Equals(i.Path, path, PathComparison.Comparison))) continue;
            var item = new SendItem(path, Directory.Exists(path));
            SelectedItems.Add(item);
            added = true;

            // The row shows the folder path now. DescribeFolderAsync counts the files on a
            // thread-pool thread, then sets the row text on the UI thread. It catches and logs
            // all exceptions, so the task never fails and the call does not wait for it.
            // The count is only for the row text. Send builds the manifest again from the disk.
            if (item.IsFolder)
                _ = DescribeFolderAsync(item);
        }

        if (added)
            RefreshSelectionCommands();
    }

    private static async Task DescribeFolderAsync(SendItem item)
    {
        try
        {
            var text = await Task.Run(() => SendItemText.Describe(item.Path));
            MainThread.BeginInvokeOnMainThread(() => item.DisplayText = text);
        }
        catch (Exception ex)
        {
            EdzioLog.Warn("SendVM", $"Cannot read folder {item.Path}: {ex.Message}");
        }
    }

    private async Task SendAsync()
    {
        try
        {
            if (!string.IsNullOrEmpty(LocalPeerId)) { await SendToLocalPeerAsync(); return; }

            IsBusy = true;
            ShowProgress = true;
            StatusMessage = "Building transfer manifest...";

            var sessionId = Guid.NewGuid().ToString();
            EdzioLog.Info("SendVM", $"Building manifest for {SelectedItems.Count} item(s)");
            var source = await TransferManifestBuilder.BuildSourceAsync(sessionId, SelectedPaths);
            var manifest = source.Manifest;
            EdzioLog.Info("SendVM",
                $"Manifest built: {manifest.Files.Count} file(s), {manifest.Directories.Count} folder(s), {manifest.TotalBytes:N0} bytes");

            StatusMessage = "Waiting for connection...";
            EdzioLog.Info("SendVM", "Waiting for signaling connection...");
            await _connectionManager.WaitForConnectedAsync();
            EdzioLog.Info("SendVM", "Signaling connection ready");

            // PairingCode is already uppercased live by the property setter above;
            // ToUpperInvariant() here is a harmless defensive no-op in case the
            // value is ever set some other way that bypasses the setter's normalization.
            var code = PairingCode.Trim().ToUpperInvariant();
            EdzioLog.Info("SendVM", $"Joining as sender with code: {code}");
            var joined = await _signaling.JoinAsSenderAsync(code);
            if (!joined)
            {
                EdzioLog.Warn("SendVM", "JoinAsSender returned false — invalid or expired code");
                StatusMessage = "Invalid or expired code. Please try again.";
                IsBusy = false;
                return;
            }
            EdzioLog.Info("SendVM", "JoinAsSender succeeded — receiver is connected");

            StatusMessage = "Establishing direct connection...";
            var rtcConfig = new RTCConfiguration
            {
                iceServers = new List<RTCIceServer> { new() { urls = "stun:stun.l.google.com:19302" } }
            };
            if (!string.IsNullOrEmpty(_settings.TurnServerUrl))
                rtcConfig.iceServers.Add(new RTCIceServer
                {
                    urls = _settings.TurnServerUrl,
                    username = _settings.TurnUsername,
                    credential = _settings.TurnCredential
                });

            EdzioLog.Info("SendVM", "Negotiating transfer channel (LAN-direct first, WebRTC fallback)...");
            await using var channel = await TransferChannelNegotiator.ConnectAsSenderAsync(
                rtcConfig, _signaling, _webRtcLogger);
            EdzioLog.Info("SendVM", $"Channel established: {channel.GetType().Name}");

            await TransferSession.SendAsync(source, channel, _repo, CreateThrottledProgress());
            IsComplete = true;
            ShowProgress = false;
            StatusMessage = "Sent successfully!";
        }
        catch (Exception ex)
        {
            EdzioLog.Error("SendVM", "Send failed", ex);
            StatusMessage = $"Error: {ex.Message}";
        }
        finally
        {
            IsBusy = false;
        }
    }

    private async Task SendToLocalPeerAsync()
    {
        var peer = _discovery.DiscoveredPeers.FirstOrDefault(p => p.InstanceId == LocalPeerId);
        if (peer is null) { StatusMessage = "That device is no longer nearby. Please try again."; IsBusy = false; return; }

        try
        {
            IsBusy = true; ShowProgress = true; StatusMessage = "Building transfer manifest...";
            var sessionId = Guid.NewGuid().ToString();
            var source = await TransferManifestBuilder.BuildSourceAsync(sessionId, SelectedPaths);
            var manifest = source.Manifest;

            StatusMessage = $"Connecting to {peer.DisplayName}...";
            var advertisement = new LanEndpointAdvertisement(peer.IpAddresses, peer.Port, peer.TokenBase64, peer.CertSha256Hex);
            await using var channel = await LanDirect.TryConnectAsync(advertisement, TimeSpan.FromSeconds(3));
            if (channel is null) { StatusMessage = $"Could not connect to {peer.DisplayName}."; IsBusy = false; ShowProgress = false; return; }

            StatusMessage = $"Waiting for {peer.DisplayName} to accept...";
            var offer = new TransferOffer(Environment.MachineName,
                manifest.Files.Select(f => new TransferOfferFile(f.RelativePath, f.SizeBytes)).ToArray());
            await InstantSendHandshake.SendOfferAsync(channel, offer);
            var accepted = await InstantSendHandshake.ReceiveResponseAsync(channel);
            if (!accepted) { StatusMessage = $"{peer.DisplayName} declined the transfer."; IsBusy = false; ShowProgress = false; return; }

            await TransferSession.SendAsync(source, channel, _repo, CreateThrottledProgress());
            IsComplete = true; ShowProgress = false; StatusMessage = "Sent successfully!";
        }
        catch (Exception ex) { EdzioLog.Error("SendVM", "Local peer send failed", ex); StatusMessage = $"Error: {ex.Message}"; }
        finally { IsBusy = false; }
    }

    private ThrottledProgress<TransferProgress> CreateThrottledProgress()
    {
        var rateTracker = new TransferRateTracker();
        var progress = new Progress<TransferProgress>(p =>
        {
            ProgressValue = p.Percentage / 100.0;
            StatusMessage = $"Sending... {p.Percentage:F0}%";
            var snapshot = rateTracker.Sample(p.BytesSent, p.TotalBytes, DateTimeOffset.UtcNow);
            SpeedText = ByteFormatter.FormatRate(snapshot.BytesPerSecond);
            RemainingText = snapshot.EtaSeconds is { } eta ? $"{ByteFormatter.FormatDuration(eta)} remaining" : "calculating…";
            TransferredText = $"{ByteFormatter.Format(p.BytesSent)} / {ByteFormatter.Format(p.TotalBytes)}";
        });
        return new ThrottledProgress<TransferProgress>(progress, TimeSpan.FromMilliseconds(500), p => p.BytesSent >= p.TotalBytes);
    }
}
