using System.ComponentModel;
using System.Runtime.CompilerServices;

namespace Edzio.Desktop.ViewModels;

/// <summary>One selected file or folder in the Send list.</summary>
public sealed class SendItem : INotifyPropertyChanged
{
    private string _displayText;

    /// <summary>Creates an item. The display text is the path until <see cref="DisplayText"/> is set.</summary>
    /// <param name="path">The full path of the file or folder.</param>
    /// <param name="isFolder">True for a folder.</param>
    public SendItem(string path, bool isFolder)
    {
        Path = path;
        IsFolder = isFolder;
        _displayText = isFolder ? $"📁 {System.IO.Path.GetFileName(path)} (counting…)" : path;
    }

    /// <summary>The full path of the file or folder.</summary>
    public string Path { get; }

    /// <summary>True for a folder.</summary>
    public bool IsFolder { get; }

    /// <summary>The text of the row, for example <c>📁 Photos (12 files, 34.0 MB)</c>.</summary>
    public string DisplayText
    {
        get => _displayText;
        set
        {
            if (_displayText == value) return;
            _displayText = value;
            OnPropertyChanged();
        }
    }

    /// <inheritdoc />
    public event PropertyChangedEventHandler? PropertyChanged;

    private void OnPropertyChanged([CallerMemberName] string? name = null)
        => PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(name));
}
