# UI Automation helpers that drive the Edzio desktop app.
# Windows PowerShell 5.1. The host and the guest VM import this module.
# The module can run from a scheduled task with no console: it never reads
# input and it returns data as objects.
#
# Facts found on the host (Windows 11 26100, Windows App SDK 1.8, 2026-12-19):
# - The main window is a top-level UIA Window, class WinUIDesktopWin32WindowClass,
#   with an empty Name.
# - The Shell back button has AutomationId NavigationViewBackButton. It is in the
#   tree only when a page other than Home shows.
# - Shell removes the earlier page from the UIA tree. The module still prefers
#   the element with IsOffscreen false when an AutomationId occurs more than once.
# - A MAUI control with IsVisible=false is absent from the UIA tree.
# - SendConnectingIndicator and ReceiveConnectingIndicator are MAUI layouts.
#   The page layouts had no UIA element: their children showed directly below
#   the ScrollViewer pane. A probe did not see the indicators, because signaling
#   connected before the page opened. Expect them to be absent. Do not wait on
#   these ids.
# - The file-open dialog (class #32770) runs in PickerHost.exe, not in the app
#   process. UIA shows it as a descendant of the app window. Its Win32 controls
#   have no UIA patterns from this client, so the module uses window messages.

Set-StrictMode -Version 2.0

Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes

if (-not ('EdzioUia.NativeMethods' -as [type])) {
    Add-Type -Namespace EdzioUia -Name NativeMethods -MemberDefinition @'
[DllImport("user32.dll", CharSet = CharSet.Unicode)]
public static extern IntPtr SendMessage(IntPtr hWnd, uint msg, IntPtr wParam, string lParam);
[DllImport("user32.dll")]
public static extern bool PostMessage(IntPtr hWnd, uint msg, IntPtr wParam, IntPtr lParam);
[DllImport("user32.dll")]
public static extern bool IsWindow(IntPtr hWnd);
'@
}

$script:PollMs = 250
$script:WM_SETTEXT = 0x000C
$script:BM_CLICK = 0x00F5
$script:PairingCodePattern = '^[A-HJ-NP-Z2-9]{6}$'

$A = [System.Windows.Automation.AutomationElement]
$Scope = [System.Windows.Automation.TreeScope]

function New-PropertyCondition {
    param($Property, $Value)
    New-Object System.Windows.Automation.PropertyCondition($Property, $Value)
}

function Find-UiaElement {
    # Returns the element with the AutomationId, or $null.
    # When there are many, returns the first one that is not offscreen.
    param($Root, [string]$AutomationId)
    $all = $Root.FindAll($Scope::Descendants, (New-PropertyCondition $A::AutomationIdProperty $AutomationId))
    if ($all.Count -eq 0) { return $null }
    foreach ($element in $all) {
        try {
            if (-not $element.Current.IsOffscreen) { return $element }
        }
        catch {
            # The element went away. Try the next one.
        }
    }
    return $all[0]
}

function Get-ElementText {
    param($Element)
    $pattern = $null
    if ($Element.TryGetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern, [ref]$pattern)) {
        return [string]$pattern.Current.Value
    }
    return [string]$Element.Current.Name
}

function Get-OptionalText {
    # Returns the text of the element, or $null when it is not in the tree.
    param($Root, [string]$AutomationId)
    $element = Find-UiaElement -Root $Root -AutomationId $AutomationId
    if ($null -eq $element) { return $null }
    try { return Get-ElementText -Element $element } catch { return $null }
}

function Get-ConnectionStatusSuffix {
    param($Root)
    $text = Get-OptionalText -Root $Root -AutomationId 'ConnectionStatusMessage'
    if ([string]::IsNullOrEmpty($text)) { return '' }
    return (' ConnectionStatusMessage: "{0}".' -f $text)
}

function Wait-UiaElement {
    <#
    .SYNOPSIS
    Waits until an element with the AutomationId is in the UIA tree, and returns it.
    .DESCRIPTION
    A MAUI control with IsVisible=false is absent from the UIA tree. When this
    function returns an element, the control is visible. When an id occurs more
    than once, the function returns an element that is not offscreen.
    Throws when the time runs out.
    .EXAMPLE
    $button = Wait-UiaElement -Root $window -AutomationId HomeReceiveButton
    #>
    [CmdletBinding()]
    [OutputType([System.Windows.Automation.AutomationElement])]
    param(
        [Parameter(Mandatory = $true)][System.Windows.Automation.AutomationElement]$Root,
        [Parameter(Mandatory = $true)][string]$AutomationId,
        [int]$TimeoutSec = 30
    )
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    while ($true) {
        $element = Find-UiaElement -Root $Root -AutomationId $AutomationId
        if ($null -ne $element) { return $element }
        if ($watch.Elapsed.TotalSeconds -ge $TimeoutSec) {
            throw ('Timed out after {0} s waiting for UIA element "{1}".' -f $TimeoutSec, $AutomationId)
        }
        Start-Sleep -Milliseconds $script:PollMs
    }
}

function Test-UiaElement {
    <#
    .SYNOPSIS
    Returns $true when an element with the AutomationId is in the UIA tree now.
    .DESCRIPTION
    The function does not wait. $false means "not visible", not an error.
    .EXAMPLE
    if (Test-UiaElement -Root $window -AutomationId SendCompleteLabel) { 'done' }
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory = $true)][System.Windows.Automation.AutomationElement]$Root,
        [Parameter(Mandatory = $true)][string]$AutomationId
    )
    return ($null -ne (Find-UiaElement -Root $Root -AutomationId $AutomationId))
}

function Invoke-UiaButton {
    <#
    .SYNOPSIS
    Waits until the button is in the tree and enabled, then clicks it.
    .DESCRIPTION
    The function uses InvokePattern. Throws when the time runs out.
    .EXAMPLE
    Invoke-UiaButton -Root $window -AutomationId SendNowButton -TimeoutSec 60
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][System.Windows.Automation.AutomationElement]$Root,
        [Parameter(Mandatory = $true)][string]$AutomationId,
        [int]$TimeoutSec = 30
    )
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    while ($true) {
        $element = Find-UiaElement -Root $Root -AutomationId $AutomationId
        if ($null -ne $element) {
            $enabled = $false
            try { $enabled = $element.Current.IsEnabled } catch { $enabled = $false }
            if ($enabled) {
                $element.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
                return
            }
        }
        if ($watch.Elapsed.TotalSeconds -ge $TimeoutSec) {
            $state = 'absent'
            if ($null -ne $element) { $state = 'disabled' }
            throw ('Timed out after {0} s waiting for button "{1}" to be enabled (it is {2}).{3}' -f $TimeoutSec, $AutomationId, $state, (Get-ConnectionStatusSuffix -Root $Root))
        }
        Start-Sleep -Milliseconds $script:PollMs
    }
}

function Set-UiaText {
    <#
    .SYNOPSIS
    Sets the text of an entry through ValuePattern.
    .EXAMPLE
    Set-UiaText -Root $window -AutomationId SendPairingCodeEntry -Text ABC234
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][System.Windows.Automation.AutomationElement]$Root,
        [Parameter(Mandatory = $true)][string]$AutomationId,
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Text,
        [int]$TimeoutSec = 30
    )
    $element = Wait-UiaElement -Root $Root -AutomationId $AutomationId -TimeoutSec $TimeoutSec
    $element.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).SetValue($Text)
}

function Get-UiaText {
    <#
    .SYNOPSIS
    Returns the text of an element.
    .DESCRIPTION
    Returns ValuePattern.Current.Value when the element supports it (entries).
    Else returns Current.Name (labels). Waits until the element is in the tree.
    .EXAMPLE
    Get-UiaText -Root $window -AutomationId SendStatusLabel
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)][System.Windows.Automation.AutomationElement]$Root,
        [Parameter(Mandatory = $true)][string]$AutomationId,
        [int]$TimeoutSec = 30
    )
    $element = Wait-UiaElement -Root $Root -AutomationId $AutomationId -TimeoutSec $TimeoutSec
    return (Get-ElementText -Element $element)
}

function Get-UiaListItemCount {
    <#
    .SYNOPSIS
    Returns the number of list items in a list (CollectionView).
    .DESCRIPTION
    With -ExpectedCount, the function waits until the count is equal, or until
    the time runs out. Then it returns the last count. It does not throw on a
    different count.
    .EXAMPLE
    Get-UiaListItemCount -Root $window -AutomationId SendSelectedFilesList -ExpectedCount 4
    #>
    [CmdletBinding()]
    [OutputType([int])]
    param(
        [Parameter(Mandatory = $true)][System.Windows.Automation.AutomationElement]$Root,
        [Parameter(Mandatory = $true)][string]$AutomationId,
        [int]$ExpectedCount = -1,
        [int]$TimeoutSec = 10
    )
    $list = Wait-UiaElement -Root $Root -AutomationId $AutomationId -TimeoutSec $TimeoutSec
    $condition = New-PropertyCondition $A::ControlTypeProperty ([System.Windows.Automation.ControlType]::ListItem)
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    while ($true) {
        $count = $list.FindAll($Scope::Children, $condition).Count
        if ($ExpectedCount -lt 0 -or $count -eq $ExpectedCount -or $watch.Elapsed.TotalSeconds -ge $TimeoutSec) {
            return $count
        }
        Start-Sleep -Milliseconds $script:PollMs
    }
}

function Get-EdzioWindow {
    <#
    .SYNOPSIS
    Returns the top-level UIA window of the process.
    .DESCRIPTION
    Throws when the time runs out. A timeout can mean that this shell does not
    run in the interactive desktop session of the app.
    .EXAMPLE
    $window = Get-EdzioWindow -ProcessId $process.Id
    #>
    [CmdletBinding()]
    [OutputType([System.Windows.Automation.AutomationElement])]
    param(
        [Parameter(Mandatory = $true)][int]$ProcessId,
        [int]$TimeoutSec = 60
    )
    $condition = New-Object System.Windows.Automation.AndCondition(
        (New-PropertyCondition $A::ProcessIdProperty $ProcessId),
        (New-PropertyCondition $A::ControlTypeProperty ([System.Windows.Automation.ControlType]::Window)))
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    while ($true) {
        $window = $A::RootElement.FindFirst($Scope::Children, $condition)
        if ($null -ne $window) { return $window }
        if ($watch.Elapsed.TotalSeconds -ge $TimeoutSec) {
            throw ('Timed out after {0} s waiting for the main window of process {1}.' -f $TimeoutSec, $ProcessId)
        }
        Start-Sleep -Milliseconds $script:PollMs
    }
}

function Get-EdzioProcessPath {
    param($Process)
    try { return $Process.Path } catch { return $null }
}

function Test-SamePath {
    param([string]$Left, [string]$Right)
    if ([string]::IsNullOrEmpty($Left) -or [string]::IsNullOrEmpty($Right)) { return $false }
    return [string]::Equals([System.IO.Path]::GetFullPath($Left), [System.IO.Path]::GetFullPath($Right), [System.StringComparison]::OrdinalIgnoreCase)
}

function Stop-EdzioApp {
    <#
    .SYNOPSIS
    Stops each Edzio.Desktop process whose path is ExePath.
    .DESCRIPTION
    The function does not touch an Edzio.Desktop process that runs from a
    different path. It waits up to 15 s for each process to exit.
    .EXAMPLE
    Stop-EdzioApp -ExePath "$env:LOCALAPPDATA\EdzioHarness\app\Edzio.Desktop.exe"
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$ExePath
    )
    foreach ($process in @(Get-Process -Name 'Edzio.Desktop' -ErrorAction SilentlyContinue)) {
        if (Test-SamePath (Get-EdzioProcessPath $process) $ExePath) {
            Stop-Process -Id $process.Id -Force -ErrorAction SilentlyContinue
            if (-not $process.WaitForExit(15000)) {
                throw ('Process {0} did not exit within 15 s.' -f $process.Id)
            }
        }
    }
}

function Start-EdzioApp {
    <#
    .SYNOPSIS
    Starts the app at ExePath and waits for its main window in UIA.
    .DESCRIPTION
    Throws when an Edzio.Desktop process runs from a different path (for
    example the user's own copy). Stops an earlier instance from ExePath first.
    Returns the process. The Home page shows when the function returns.
    .EXAMPLE
    $process = Start-EdzioApp -ExePath C:\build\Edzio.Desktop.exe
    #>
    [CmdletBinding()]
    [OutputType([System.Diagnostics.Process])]
    param(
        [Parameter(Mandatory = $true)][string]$ExePath,
        [int]$TimeoutSec = 60
    )
    if (-not (Test-Path -LiteralPath $ExePath -PathType Leaf)) {
        throw ('The app exe does not exist: {0}' -f $ExePath)
    }
    $fullPath = [System.IO.Path]::GetFullPath($ExePath)

    foreach ($process in @(Get-Process -Name 'Edzio.Desktop' -ErrorAction SilentlyContinue)) {
        $path = Get-EdzioProcessPath $process
        if (-not (Test-SamePath $path $fullPath)) {
            throw ('Another Edzio.Desktop (process {0}, path "{1}") runs. Close it and try again. The harness does not stop it.' -f $process.Id, $path)
        }
    }
    Stop-EdzioApp -ExePath $fullPath

    $process = Start-Process -FilePath $fullPath -WorkingDirectory (Split-Path -Parent $fullPath) -PassThru
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    $window = Get-EdzioWindow -ProcessId $process.Id -TimeoutSec $TimeoutSec
    $left = [Math]::Max(1, $TimeoutSec - [int]$watch.Elapsed.TotalSeconds)
    Wait-UiaElement -Root $window -AutomationId 'HomeReceiveButton' -TimeoutSec $left | Out-Null
    return $process
}

function Invoke-EdzioBack {
    <#
    .SYNOPSIS
    Clicks the Shell back button (AutomationId NavigationViewBackButton).
    .EXAMPLE
    Invoke-EdzioBack -Window $window
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][System.Windows.Automation.AutomationElement]$Window,
        [int]$TimeoutSec = 15
    )
    Invoke-UiaButton -Root $Window -AutomationId 'NavigationViewBackButton' -TimeoutSec $TimeoutSec
}

function Find-OpenDialog {
    param([int]$ProcessId)
    $dialogClass = New-PropertyCondition $A::ClassNameProperty '#32770'
    # In-process dialog: a top-level window of the app process.
    $own = New-Object System.Windows.Automation.AndCondition($dialogClass, (New-PropertyCondition $A::ProcessIdProperty $ProcessId))
    $dialog = $A::RootElement.FindFirst($Scope::Children, $own)
    if ($null -ne $dialog) { return $dialog }
    # PickerHost.exe dialog: UIA shows it below the app window that owns it.
    $windows = $A::RootElement.FindAll($Scope::Children, (New-PropertyCondition $A::ProcessIdProperty $ProcessId))
    foreach ($window in $windows) {
        $dialog = $window.FindFirst($Scope::Descendants, $dialogClass)
        if ($null -ne $dialog) { return $dialog }
    }
    return $null
}

function Select-FilesInOpenDialog {
    <#
    .SYNOPSIS
    Selects files in the open file dialog of the app and clicks Open.
    .DESCRIPTION
    Optional: the native picker can crash the app; harness Done-when runs do not use it.

    The function finds the dialog (class #32770) of the process. It looks at the
    top-level windows of the process and below the app window (the dialog runs in
    PickerHost.exe on Windows 11). It writes the full paths, each in quotes, to the
    file name edit (AutomationId 1148) and clicks Open (AutomationId 1). Then it
    waits for the dialog to close.

    The plan first set the folder and then the names. On the host, Open on a
    folder followed by Open on a name crashed the app (combase.dll 0x80004005).
    Full paths in one step did not crash it.
    The function uses WM_SETTEXT and BM_CLICK, because the dialog controls have
    no UIA patterns from this client.
    .EXAMPLE
    Select-FilesInOpenDialog -ProcessId $process.Id -Folder C:\Temp\send -FileNames $names
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][int]$ProcessId,
        [Parameter(Mandatory = $true)][string]$Folder,
        [Parameter(Mandatory = $true)][string[]]$FileNames,
        [int]$TimeoutSec = 30
    )
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    $dialog = $null
    while ($null -eq $dialog) {
        $dialog = Find-OpenDialog -ProcessId $ProcessId
        if ($null -ne $dialog) { break }
        if ($watch.Elapsed.TotalSeconds -ge $TimeoutSec) {
            throw ('Timed out after {0} s waiting for the open file dialog (class #32770) of process {1}.' -f $TimeoutSec, $ProcessId)
        }
        Start-Sleep -Milliseconds $script:PollMs
    }

    $editCondition = New-Object System.Windows.Automation.AndCondition(
        (New-PropertyCondition $A::AutomationIdProperty '1148'),
        (New-PropertyCondition $A::ClassNameProperty 'Edit'))
    $openCondition = New-Object System.Windows.Automation.AndCondition(
        (New-PropertyCondition $A::AutomationIdProperty '1'),
        (New-PropertyCondition $A::ClassNameProperty 'Button'))
    $edit = $null
    $open = $null
    while ($null -eq $edit -or $null -eq $open) {
        $edit = $dialog.FindFirst($Scope::Descendants, $editCondition)
        $open = $dialog.FindFirst($Scope::Children, $openCondition)
        if ($null -ne $edit -and $null -ne $open) { break }
        if ($watch.Elapsed.TotalSeconds -ge $TimeoutSec) {
            throw ('Timed out after {0} s waiting for the file name edit (1148) and the Open button (1) in the dialog.' -f $TimeoutSec)
        }
        Start-Sleep -Milliseconds $script:PollMs
    }

    $dialogHandle = [IntPtr]$dialog.Current.NativeWindowHandle
    $editHandle = [IntPtr]$edit.Current.NativeWindowHandle
    $openHandle = [IntPtr]$open.Current.NativeWindowHandle

    $quoted = @($FileNames | ForEach-Object { '"' + (Join-Path $Folder $_) + '"' })
    [EdzioUia.NativeMethods]::SendMessage($editHandle, $script:WM_SETTEXT, [IntPtr]::Zero, ($quoted -join ' ')) | Out-Null
    [EdzioUia.NativeMethods]::PostMessage($openHandle, $script:BM_CLICK, [IntPtr]::Zero, [IntPtr]::Zero) | Out-Null

    while ([EdzioUia.NativeMethods]::IsWindow($dialogHandle)) {
        if ($watch.Elapsed.TotalSeconds -ge $TimeoutSec) {
            throw ('Timed out after {0} s waiting for the open file dialog to close.' -f $TimeoutSec)
        }
        Start-Sleep -Milliseconds $script:PollMs
    }
}

function Get-EdzioDownloadLocation {
    <#
    .SYNOPSIS
    Returns the download folder from the Settings page.
    .DESCRIPTION
    Starts and ends on the Home page. Clicks HomeSettingsButton, reads
    SettingsDownloadLocationEntry, and clicks the back button
    (NavigationViewBackButton).
    .EXAMPLE
    $downloads = Get-EdzioDownloadLocation -Window $window
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)][System.Windows.Automation.AutomationElement]$Window,
        [int]$TimeoutSec = 30
    )
    Invoke-UiaButton -Root $Window -AutomationId 'HomeSettingsButton' -TimeoutSec $TimeoutSec
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    $location = ''
    while ([string]::IsNullOrWhiteSpace($location)) {
        $location = Get-OptionalText -Root $Window -AutomationId 'SettingsDownloadLocationEntry'
        if (-not [string]::IsNullOrWhiteSpace($location)) { break }
        if ($watch.Elapsed.TotalSeconds -ge $TimeoutSec) {
            throw ('Timed out after {0} s waiting for a value in "SettingsDownloadLocationEntry".' -f $TimeoutSec)
        }
        Start-Sleep -Milliseconds $script:PollMs
    }
    Invoke-EdzioBack -Window $Window -TimeoutSec $TimeoutSec
    Wait-UiaElement -Root $Window -AutomationId 'HomeReceiveButton' -TimeoutSec $TimeoutSec | Out-Null
    return $location
}

function Start-EdzioReceive {
    <#
    .SYNOPSIS
    Opens the Receive page and returns the pairing code.
    .DESCRIPTION
    Clicks HomeReceiveButton and waits until ReceivePairingCodeLabel shows a
    6-character code. Throws at once when a status label starts with "Error:".
    The code needs the signaling server.
    .EXAMPLE
    $code = Start-EdzioReceive -Window $window
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)][System.Windows.Automation.AutomationElement]$Window,
        [int]$TimeoutSec = 120
    )
    Invoke-UiaButton -Root $Window -AutomationId 'HomeReceiveButton'
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    while ($true) {
        $code = Get-OptionalText -Root $Window -AutomationId 'ReceivePairingCodeLabel'
        if ($null -ne $code) {
            $code = $code.Trim()
            if ($code -cmatch $script:PairingCodePattern) { return $code }
        }
        foreach ($id in @('ReceiveInitialStatusLabel', 'ReceiveCodeStatusLabel')) {
            $status = Get-OptionalText -Root $Window -AutomationId $id
            if ($null -ne $status -and $status.StartsWith('Error:')) {
                throw ('The Receive page shows an error in "{0}": "{1}".{2}' -f $id, $status, (Get-ConnectionStatusSuffix -Root $Window))
            }
        }
        if ($watch.Elapsed.TotalSeconds -ge $TimeoutSec) {
            throw ('Timed out after {0} s waiting for a pairing code in "ReceivePairingCodeLabel" (last text "{1}").{2}' -f $TimeoutSec, $code, (Get-ConnectionStatusSuffix -Root $Window))
        }
        Start-Sleep -Milliseconds $script:PollMs
    }
}

function Wait-EdzioReceiveComplete {
    <#
    .SYNOPSIS
    Waits until the Receive page shows "Transfer Complete!".
    .DESCRIPTION
    Returns when ReceiveCompleteLabel is in the tree. Throws at once when
    ReceiveProgressStatusLabel or ReceiveInitialStatusLabel starts with "Error:"
    or is "Transfer cancelled.".
    .EXAMPLE
    Wait-EdzioReceiveComplete -Window $window -TimeoutSec 300
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][System.Windows.Automation.AutomationElement]$Window,
        [int]$TimeoutSec = 180
    )
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    while ($true) {
        if (Test-UiaElement -Root $Window -AutomationId 'ReceiveCompleteLabel') { return }
        foreach ($id in @('ReceiveProgressStatusLabel', 'ReceiveInitialStatusLabel')) {
            $status = Get-OptionalText -Root $Window -AutomationId $id
            if ($null -ne $status -and ($status.StartsWith('Error:') -or $status -eq 'Transfer cancelled.')) {
                throw ('The receive failed. "{0}" shows "{1}".' -f $id, $status)
            }
        }
        if ($watch.Elapsed.TotalSeconds -ge $TimeoutSec) {
            throw ('Timed out after {0} s waiting for "ReceiveCompleteLabel" (last status "{1}").' -f $TimeoutSec, (Get-OptionalText -Root $Window -AutomationId 'ReceiveProgressStatusLabel'))
        }
        Start-Sleep -Milliseconds $script:PollMs
    }
}

function Start-EdzioSend {
    <#
    .SYNOPSIS
    Opens the Send page, picks files, enters the code and clicks Send Now.
    .DESCRIPTION
    Optional: the native picker can crash the app; harness Done-when runs do not use it.

    Starts on the Home page. Clicks HomeSendButton and SendPickFilesButton,
    selects the files with Select-FilesInOpenDialog and checks that
    SendSelectedFilesList shows one item for each file. Then it sets
    SendPairingCodeEntry, waits until SendNowButton is enabled (the signaling
    connection is up) and clicks it.
    .EXAMPLE
    Start-EdzioSend -ProcessId $process.Id -Window $window -Folder C:\Temp\send -FileNames $names -Code ABC234
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][int]$ProcessId,
        [Parameter(Mandatory = $true)][System.Windows.Automation.AutomationElement]$Window,
        [Parameter(Mandatory = $true)][string]$Folder,
        [Parameter(Mandatory = $true)][string[]]$FileNames,
        [Parameter(Mandatory = $true)][string]$Code,
        [int]$TimeoutSec = 120
    )
    Invoke-UiaButton -Root $Window -AutomationId 'HomeSendButton'
    Invoke-UiaButton -Root $Window -AutomationId 'SendPickFilesButton'
    Select-FilesInOpenDialog -ProcessId $ProcessId -Folder $Folder -FileNames $FileNames
    $count = Get-UiaListItemCount -Root $Window -AutomationId 'SendSelectedFilesList' -ExpectedCount $FileNames.Count
    if ($count -ne $FileNames.Count) {
        throw ('"SendSelectedFilesList" shows {0} items, expected {1}.' -f $count, $FileNames.Count)
    }
    Set-UiaText -Root $Window -AutomationId 'SendPairingCodeEntry' -Text $Code
    Invoke-UiaButton -Root $Window -AutomationId 'SendNowButton' -TimeoutSec $TimeoutSec
}

function Wait-EdzioSendComplete {
    <#
    .SYNOPSIS
    Waits until the Send page shows "Transfer complete!".
    .DESCRIPTION
    Returns when SendCompleteLabel is in the tree. Throws at once when
    SendStatusLabel starts with "Error:", "Invalid or expired code" or
    "Could not connect".
    .EXAMPLE
    Wait-EdzioSendComplete -Window $window -TimeoutSec 300
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][System.Windows.Automation.AutomationElement]$Window,
        [int]$TimeoutSec = 180
    )
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    while ($true) {
        if (Test-UiaElement -Root $Window -AutomationId 'SendCompleteLabel') { return }
        $status = Get-OptionalText -Root $Window -AutomationId 'SendStatusLabel'
        if ($null -ne $status) {
            foreach ($prefix in @('Error:', 'Invalid or expired code', 'Could not connect')) {
                if ($status.StartsWith($prefix)) {
                    throw ('The send failed. "SendStatusLabel" shows "{0}".' -f $status)
                }
            }
        }
        if ($watch.Elapsed.TotalSeconds -ge $TimeoutSec) {
            throw ('Timed out after {0} s waiting for "SendCompleteLabel" (last status "{1}").' -f $TimeoutSec, $status)
        }
        Start-Sleep -Milliseconds $script:PollMs
    }
}

Export-ModuleMember -Function @(
    'Start-EdzioApp',
    'Stop-EdzioApp',
    'Get-EdzioWindow',
    'Wait-UiaElement',
    'Test-UiaElement',
    'Invoke-UiaButton',
    'Set-UiaText',
    'Get-UiaText',
    'Get-UiaListItemCount',
    'Invoke-EdzioBack',
    'Select-FilesInOpenDialog',
    'Get-EdzioDownloadLocation',
    'Start-EdzioReceive',
    'Wait-EdzioReceiveComplete',
    'Start-EdzioSend',
    'Wait-EdzioSendComplete'
)
