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
#   If all copies are offscreen, it takes the first one. That copy can belong to
#   an earlier page.
# - A MAUI control with IsVisible=false is absent from the UIA tree.
# - SendConnectingIndicator and ReceiveConnectingIndicator are MAUI layouts.
#   The page layouts had no UIA element: their children showed directly below
#   the ScrollViewer pane. A probe did not see the indicators, because signaling
#   connected before the page opened. Expect them to be absent. Do not wait on
#   these ids.
# - The file-open dialog (class #32770) runs in PickerHost.exe, not in the app
#   process. UIA shows it as a descendant of the app window. Its Win32 controls
#   have no UIA patterns from this client, so the module uses window messages.
# - The app can crash after the file picker closes (bug #28). Every wait checks
#   that the app process still runs.

Set-StrictMode -Version 2.0

Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes

if (-not ('EdzioUia.Win32' -as [type])) {
    Add-Type -Namespace EdzioUia -Name Win32 -MemberDefinition @'
[DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
public static extern IntPtr SendMessageTimeout(IntPtr hWnd, uint msg, IntPtr wParam, string lParam, uint flags, uint timeoutMs, out IntPtr result);
[DllImport("user32.dll", SetLastError = true)]
public static extern bool PostMessage(IntPtr hWnd, uint msg, IntPtr wParam, IntPtr lParam);
[DllImport("user32.dll")]
public static extern bool IsWindow(IntPtr hWnd);
'@
}

$script:PollMs = 250
$script:WM_SETTEXT = 0x000C
$script:BM_CLICK = 0x00F5
$script:SMTO_ABORTIFHUNG = 0x0002
$script:MessageTimeoutMs = 5000
$script:PairingCodePattern = '^[A-HJ-NP-Z2-9]{6}$'
$script:PickerCrashText = 'app exited after the file picker (see #28)'

$A = [System.Windows.Automation.AutomationElement]
$Scope = [System.Windows.Automation.TreeScope]

function New-PropertyCondition {
    param($Property, $Value)
    New-Object System.Windows.Automation.PropertyCondition($Property, $Value)
}

function Test-ProcessRunning {
    param([int]$ProcessId)
    $process = Get-Process -Id $ProcessId -ErrorAction SilentlyContinue
    return ($null -ne $process -and -not $process.HasExited)
}

function Assert-AppRunning {
    # Throws "app exited (pid N)" when the process does not run.
    param([int]$ProcessId)
    if (-not (Test-ProcessRunning -ProcessId $ProcessId)) {
        throw ('app exited (pid {0})' -f $ProcessId)
    }
}

function Get-RootProcessId {
    # Returns the process id of the root element.
    # A dead element gives an empty process id. Process 0 is the Idle process,
    # so an id of 0 or less is an error.
    param($Root)
    $id = 0
    try { $id = [int]$Root.Current.ProcessId } catch { $id = 0 }
    if ($id -le 0) { throw 'app exited (the app window went away)' }
    return $id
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
    $text = $null
    try { $text = Get-OptionalText -Root $Root -AutomationId 'ConnectionStatusMessage' } catch { $text = $null }
    if ([string]::IsNullOrEmpty($text)) { return '' }
    return (' ConnectionStatusMessage: "{0}".' -f $text)
}

function Invoke-WaitLoop {
    # Runs $Step every poll interval until it returns a value other than $null.
    # Throws "app exited (pid N)" when the app process stops.
    # Throws $TimeoutMessage (a script block) when the time runs out.
    param(
        [int]$ProcessId,
        [int]$TimeoutSec,
        [scriptblock]$Step,
        [scriptblock]$TimeoutMessage
    )
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    while ($true) {
        Assert-AppRunning -ProcessId $ProcessId
        $value = $null
        try {
            $value = & $Step
        }
        catch {
            # A UIA call on a dead window throws. Report the exit instead.
            Assert-AppRunning -ProcessId $ProcessId
            throw
        }
        if ($null -ne $value) { return $value }
        if ($watch.Elapsed.TotalSeconds -ge $TimeoutSec) {
            throw (& $TimeoutMessage)
        }
        Start-Sleep -Milliseconds $script:PollMs
    }
}

function Wait-UiaElement {
    <#
    .SYNOPSIS
    Waits until an element with the AutomationId is in the UIA tree, and returns it.
    .DESCRIPTION
    A MAUI control with IsVisible=false is absent from the UIA tree. When this
    function returns an element, the control is visible. When an id occurs more
    than once, the function returns an element that is not offscreen.
    Throws when the time runs out, and throws "app exited (pid N)" when the app
    process stops.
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
    $appPid = Get-RootProcessId $Root
    return Invoke-WaitLoop -ProcessId $appPid -TimeoutSec $TimeoutSec -Step {
        Find-UiaElement -Root $Root -AutomationId $AutomationId
    } -TimeoutMessage {
        'Timed out after {0} s waiting for UIA element "{1}".' -f $TimeoutSec, $AutomationId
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
    The function uses InvokePattern. Throws when the time runs out, and throws
    "app exited (pid N)" when the app process stops.
    .EXAMPLE
    Invoke-UiaButton -Root $window -AutomationId SendNowButton -TimeoutSec 60
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][System.Windows.Automation.AutomationElement]$Root,
        [Parameter(Mandatory = $true)][string]$AutomationId,
        [int]$TimeoutSec = 30
    )
    $appPid = Get-RootProcessId $Root
    $state = @{ Value = 'absent' }
    $button = Invoke-WaitLoop -ProcessId $appPid -TimeoutSec $TimeoutSec -Step {
        $element = Find-UiaElement -Root $Root -AutomationId $AutomationId
        if ($null -eq $element) { return $null }
        $state.Value = 'disabled'
        $enabled = $false
        try { $enabled = $element.Current.IsEnabled } catch { $enabled = $false }
        if ($enabled) { return $element }
        return $null
    } -TimeoutMessage {
        'Timed out after {0} s waiting for button "{1}" to be enabled (it is {2}).{3}' -f $TimeoutSec, $AutomationId, $state.Value, (Get-ConnectionStatusSuffix -Root $Root)
    }
    $button.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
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
    different count. It throws "app exited (pid N)" when the app process stops.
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
    $appPid = Get-RootProcessId $Root
    $list = Wait-UiaElement -Root $Root -AutomationId $AutomationId -TimeoutSec $TimeoutSec
    $condition = New-PropertyCondition $A::ControlTypeProperty ([System.Windows.Automation.ControlType]::ListItem)
    # The step returns the last count when the time runs out, so the loop
    # never throws its timeout message. Names differ from the loop's own
    # variables, because script blocks see the caller's variables.
    $countState = @{ Count = 0; Clock = [System.Diagnostics.Stopwatch]::StartNew(); Limit = $TimeoutSec }
    $count = Invoke-WaitLoop -ProcessId $appPid -TimeoutSec ($TimeoutSec + 5) -Step {
        $countState.Count = $list.FindAll($Scope::Children, $condition).Count
        if ($ExpectedCount -lt 0 -or $countState.Count -eq $ExpectedCount -or $countState.Clock.Elapsed.TotalSeconds -ge $countState.Limit) {
            return $countState.Count
        }
        return $null
    } -TimeoutMessage { 'Timed out counting list items.' }
    return [int]$count
}

function Get-EdzioWindow {
    <#
    .SYNOPSIS
    Returns the top-level UIA window of the process.
    .DESCRIPTION
    Throws when the time runs out. A timeout can mean that this shell does not
    run in the interactive desktop session of the app. Throws "app exited
    (pid N)" when the process stops.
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
    return Invoke-WaitLoop -ProcessId $ProcessId -TimeoutSec $TimeoutSec -Step {
        $A::RootElement.FindFirst($Scope::Children, $condition)
    } -TimeoutMessage {
        'Timed out after {0} s waiting for the main window of process {1}.' -f $TimeoutSec, $ProcessId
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
    # Dialog in the app process (possible on Windows 10): a top-level window.
    $own = New-Object System.Windows.Automation.AndCondition($dialogClass, (New-PropertyCondition $A::ProcessIdProperty $ProcessId))
    $dialog = $A::RootElement.FindFirst($Scope::Children, $own)
    if ($null -ne $dialog) { return $dialog }
    # PickerHost.exe dialog (Windows 11): UIA shows it below the app window.
    $windows = $A::RootElement.FindAll($Scope::Children, (New-PropertyCondition $A::ProcessIdProperty $ProcessId))
    foreach ($window in $windows) {
        $dialog = $window.FindFirst($Scope::Descendants, $dialogClass)
        if ($null -ne $dialog) { return $dialog }
    }
    return $null
}

function Get-NonZeroHandle {
    # Returns the window handle of the element. A handle of 0 is an error.
    param($Element, [string]$What)
    $handle = [IntPtr]$Element.Current.NativeWindowHandle
    if ($handle -eq [IntPtr]::Zero) {
        throw ('The {0} has no window handle (0). The module cannot drive it.' -f $What)
    }
    return $handle
}

function Select-FilesInOpenDialog {
    <#
    .SYNOPSIS
    Selects files in the open file dialog of the app and clicks Open.
    .DESCRIPTION
    The function finds the dialog (class #32770) of the process. It looks at the
    top-level windows of the process (a dialog in the app process, possible on
    Windows 10) and below the app window (the dialog runs in PickerHost.exe on
    Windows 11). It writes the full paths, each in quotes, to the file name edit
    (AutomationId 1148) and clicks Open (AutomationId 1). Then it waits until the
    dialog closes and checks that the app still runs.

    Do not set the folder first and then the names: on the host, that sequence
    crashed the app 3 times out of 3 (bug #28). Full paths in one step did not.
    The function uses WM_SETTEXT (SendMessageTimeout) and BM_CLICK, because the
    dialog controls have no UIA patterns from this client.

    Throws "app exited after the file picker (see #28)" when the app process
    stops after the click on Open.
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
    $dialog = Invoke-WaitLoop -ProcessId $ProcessId -TimeoutSec $TimeoutSec -Step {
        Find-OpenDialog -ProcessId $ProcessId
    } -TimeoutMessage {
        'Timed out after {0} s waiting for the open file dialog (class #32770) of process {1}.' -f $TimeoutSec, $ProcessId
    }

    $editCondition = New-Object System.Windows.Automation.AndCondition(
        (New-PropertyCondition $A::AutomationIdProperty '1148'),
        (New-PropertyCondition $A::ClassNameProperty 'Edit'))
    $openCondition = New-Object System.Windows.Automation.AndCondition(
        (New-PropertyCondition $A::AutomationIdProperty '1'),
        (New-PropertyCondition $A::ClassNameProperty 'Button'))
    $left = [Math]::Max(1, $TimeoutSec - [int]$watch.Elapsed.TotalSeconds)
    $controls = Invoke-WaitLoop -ProcessId $ProcessId -TimeoutSec $left -Step {
        $edit = $dialog.FindFirst($Scope::Descendants, $editCondition)
        $open = $dialog.FindFirst($Scope::Children, $openCondition)
        if ($null -eq $open) { $open = $dialog.FindFirst($Scope::Descendants, $openCondition) }
        if ($null -ne $edit -and $null -ne $open) { return @{ Edit = $edit; Open = $open } }
        return $null
    } -TimeoutMessage {
        'Timed out after {0} s waiting for the file name edit (1148) and the Open button (1) in the dialog.' -f $TimeoutSec
    }

    $dialogHandle = Get-NonZeroHandle $dialog 'open file dialog'
    $editHandle = Get-NonZeroHandle $controls.Edit 'file name edit (1148)'
    $openHandle = Get-NonZeroHandle $controls.Open 'Open button (1)'

    $quoted = @($FileNames | ForEach-Object { '"' + (Join-Path $Folder $_) + '"' })
    $result = [IntPtr]::Zero
    $sent = [EdzioUia.Win32]::SendMessageTimeout($editHandle, $script:WM_SETTEXT, [IntPtr]::Zero, ($quoted -join ' '),
        $script:SMTO_ABORTIFHUNG, $script:MessageTimeoutMs, [ref]$result)
    if ($sent -eq [IntPtr]::Zero -or $result -eq [IntPtr]::Zero) {
        throw ('WM_SETTEXT to the file name edit failed or timed out after {0} ms.' -f $script:MessageTimeoutMs)
    }
    if (-not [EdzioUia.Win32]::PostMessage($openHandle, $script:BM_CLICK, [IntPtr]::Zero, [IntPtr]::Zero)) {
        throw 'BM_CLICK to the Open button failed.'
    }

    # From here on, an app exit is the picker crash (bug #28).
    $left = [Math]::Max(1, $TimeoutSec - [int]$watch.Elapsed.TotalSeconds)
    try {
        Invoke-WaitLoop -ProcessId $ProcessId -TimeoutSec $left -Step {
            if ([EdzioUia.Win32]::IsWindow($dialogHandle)) { return $null }
            if ($null -ne (Find-OpenDialog -ProcessId $ProcessId)) { return $null }
            return $true
        } -TimeoutMessage {
            'Timed out after {0} s waiting for the open file dialog to close.' -f $TimeoutSec
        } | Out-Null
    }
    catch {
        if (-not (Test-ProcessRunning -ProcessId $ProcessId)) { throw $script:PickerCrashText }
        throw
    }
    if (-not (Test-ProcessRunning -ProcessId $ProcessId)) { throw $script:PickerCrashText }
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
    $location = Wait-UiaNonEmptyText -Root $Window -AutomationId 'SettingsDownloadLocationEntry' -TimeoutSec $TimeoutSec
    Invoke-EdzioBack -Window $Window -TimeoutSec $TimeoutSec
    Wait-UiaElement -Root $Window -AutomationId 'HomeReceiveButton' -TimeoutSec $TimeoutSec | Out-Null
    return $location
}

function Wait-UiaNonEmptyText {
    # Waits until the element has text that is not empty, and returns the text.
    param($Root, [string]$AutomationId, [int]$TimeoutSec)
    $appPid = Get-RootProcessId $Root
    return Invoke-WaitLoop -ProcessId $appPid -TimeoutSec $TimeoutSec -Step {
        $text = Get-OptionalText -Root $Root -AutomationId $AutomationId
        if ([string]::IsNullOrWhiteSpace($text)) { return $null }
        return $text
    } -TimeoutMessage {
        'Timed out after {0} s waiting for text in "{1}".' -f $TimeoutSec, $AutomationId
    }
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
    $appPid = Get-RootProcessId $Window
    Invoke-UiaButton -Root $Window -AutomationId 'HomeReceiveButton' -TimeoutSec $TimeoutSec
    $last = @{ Code = '' }
    return Invoke-WaitLoop -ProcessId $appPid -TimeoutSec $TimeoutSec -Step {
        $code = Get-OptionalText -Root $Window -AutomationId 'ReceivePairingCodeLabel'
        if ($null -ne $code) {
            $last.Code = $code.Trim()
            if ($last.Code -cmatch $script:PairingCodePattern) { return $last.Code }
        }
        foreach ($id in @('ReceiveInitialStatusLabel', 'ReceiveCodeStatusLabel')) {
            $status = Get-OptionalText -Root $Window -AutomationId $id
            if ($null -ne $status -and $status.StartsWith('Error:')) {
                throw ('The Receive page shows an error in "{0}": "{1}".{2}' -f $id, $status, (Get-ConnectionStatusSuffix -Root $Window))
            }
        }
        return $null
    } -TimeoutMessage {
        'Timed out after {0} s waiting for a pairing code in "ReceivePairingCodeLabel" (last text "{1}").{2}' -f $TimeoutSec, $last.Code, (Get-ConnectionStatusSuffix -Root $Window)
    }
}

function Wait-EdzioReceiveComplete {
    <#
    .SYNOPSIS
    Waits until the Receive page shows "Transfer Complete!".
    .DESCRIPTION
    Returns when ReceiveCompleteLabel is in the tree. Throws at once when
    ReceiveProgressStatusLabel, ReceiveCodeStatusLabel or
    ReceiveInitialStatusLabel starts with "Error:" or is "Transfer cancelled.".
    .EXAMPLE
    Wait-EdzioReceiveComplete -Window $window -TimeoutSec 300
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][System.Windows.Automation.AutomationElement]$Window,
        [int]$TimeoutSec = 180
    )
    $appPid = Get-RootProcessId $Window
    Invoke-WaitLoop -ProcessId $appPid -TimeoutSec $TimeoutSec -Step {
        if (Test-UiaElement -Root $Window -AutomationId 'ReceiveCompleteLabel') { return $true }
        foreach ($id in @('ReceiveProgressStatusLabel', 'ReceiveCodeStatusLabel', 'ReceiveInitialStatusLabel')) {
            $status = Get-OptionalText -Root $Window -AutomationId $id
            if ($null -ne $status -and ($status.StartsWith('Error:') -or $status -eq 'Transfer cancelled.')) {
                throw ('The receive failed. "{0}" shows "{1}".' -f $id, $status)
            }
        }
        return $null
    } -TimeoutMessage {
        'Timed out after {0} s waiting for "ReceiveCompleteLabel" (last status "{1}").' -f $TimeoutSec, (Get-OptionalText -Root $Window -AutomationId 'ReceiveProgressStatusLabel')
    } | Out-Null
}

function Start-EdzioSend {
    <#
    .SYNOPSIS
    Opens the Send page, picks files, enters the code and clicks Send Now.
    .DESCRIPTION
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
    Invoke-UiaButton -Root $Window -AutomationId 'HomeSendButton' -TimeoutSec $TimeoutSec
    Invoke-UiaButton -Root $Window -AutomationId 'SendPickFilesButton' -TimeoutSec $TimeoutSec
    Select-FilesInOpenDialog -ProcessId $ProcessId -Folder $Folder -FileNames $FileNames -TimeoutSec $TimeoutSec
    $count = Get-UiaListItemCount -Root $Window -AutomationId 'SendSelectedFilesList' -ExpectedCount $FileNames.Count -TimeoutSec $TimeoutSec
    if ($count -ne $FileNames.Count) {
        throw ('"SendSelectedFilesList" shows {0} items, expected {1}.' -f $count, $FileNames.Count)
    }
    Set-UiaText -Root $Window -AutomationId 'SendPairingCodeEntry' -Text $Code -TimeoutSec $TimeoutSec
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
    $appPid = Get-RootProcessId $Window
    $last = @{ Status = '' }
    Invoke-WaitLoop -ProcessId $appPid -TimeoutSec $TimeoutSec -Step {
        if (Test-UiaElement -Root $Window -AutomationId 'SendCompleteLabel') { return $true }
        $status = Get-OptionalText -Root $Window -AutomationId 'SendStatusLabel'
        if ($null -ne $status) {
            $last.Status = $status
            foreach ($prefix in @('Error:', 'Invalid or expired code', 'Could not connect')) {
                if ($status.StartsWith($prefix)) {
                    throw ('The send failed. "SendStatusLabel" shows "{0}".' -f $status)
                }
            }
        }
        return $null
    } -TimeoutMessage {
        'Timed out after {0} s waiting for "SendCompleteLabel" (last status "{1}").' -f $TimeoutSec, $last.Status
    } | Out-Null
}

function Invoke-EdzioPageSmoke {
    <#
    .SYNOPSIS
    Checks each page of the app and returns one result for each check.
    .DESCRIPTION
    Starts on the Home page. Runs these checks in this order:
    Home: the Send, Receive and Settings buttons are present.
    Settings: the download location is an existing folder, the signaling URL
    and the build info are not empty, and the back button returns to Home.
    Send: the Send page opens, the real file picker adds all files to
    SendSelectedFilesList, and the back button returns to Home.
    Receive: the Receive page shows a 6-character pairing code.

    Each check catches its own error. After the app process exits, every later
    check fails with "app not running". The function does not throw for a
    failed check. Each result has Page, Check, Ok and Detail.
    .EXAMPLE
    $results = @(Invoke-EdzioPageSmoke -Process $process -Window $window -Folder C:\Temp\send -FileNames $names)
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject[]])]
    param(
        [Parameter(Mandatory = $true)][System.Diagnostics.Process]$Process,
        [Parameter(Mandatory = $true)][System.Windows.Automation.AutomationElement]$Window,
        [Parameter(Mandatory = $true)][string]$Folder,
        [Parameter(Mandatory = $true)][string[]]$FileNames,
        [int]$TimeoutSec = 120
    )
    $results = New-Object System.Collections.Generic.List[object]
    $appPid = $Process.Id
    $short = [Math]::Min(30, $TimeoutSec)

    # Runs one check. $Body returns the detail text, or throws on failure.
    $run = {
        param([string]$Page, [string]$Check, [scriptblock]$Body, [string]$CrashText)
        if (-not (Test-ProcessRunning -ProcessId $appPid)) {
            $results.Add([pscustomobject]@{ Page = $Page; Check = $Check; Ok = $false; Detail = 'app not running' })
            return
        }
        try {
            $detail = [string](& $Body)
            $results.Add([pscustomobject]@{ Page = $Page; Check = $Check; Ok = $true; Detail = $detail })
        }
        catch {
            $message = $_.Exception.Message
            if (-not (Test-ProcessRunning -ProcessId $appPid)) {
                if ($CrashText) { $message = $CrashText } else { $message = ('app exited (pid {0})' -f $appPid) }
            }
            $results.Add([pscustomobject]@{ Page = $Page; Check = $Check; Ok = $false; Detail = $message })
        }
    }

    # Goes back to Home when an earlier check left another page open.
    $toHome = {
        if (-not (Test-ProcessRunning -ProcessId $appPid)) { return }
        try {
            for ($i = 0; $i -lt 3; $i++) {
                if (Test-UiaElement -Root $Window -AutomationId 'HomeReceiveButton') { return }
                if (Test-UiaElement -Root $Window -AutomationId 'NavigationViewBackButton') {
                    Invoke-EdzioBack -Window $Window -TimeoutSec 5
                }
                Start-Sleep -Milliseconds 500
            }
        }
        catch {
            # The next check reports the problem.
        }
    }

    # Home.
    foreach ($id in @('HomeSendButton', 'HomeReceiveButton', 'HomeSettingsButton')) {
        & $run 'Home' ($id + ' present') {
            Wait-UiaElement -Root $Window -AutomationId $id -TimeoutSec $short | Out-Null
            'present'
        }
    }

    # Settings.
    & $run 'Settings' 'download location is an existing folder' {
        Invoke-UiaButton -Root $Window -AutomationId 'HomeSettingsButton' -TimeoutSec $short
        $location = Wait-UiaNonEmptyText -Root $Window -AutomationId 'SettingsDownloadLocationEntry' -TimeoutSec $short
        if (-not (Test-Path -LiteralPath $location -PathType Container)) {
            throw ('The download location "{0}" is not an existing folder.' -f $location)
        }
        $location
    }
    & $run 'Settings' 'signaling URL not empty' {
        Wait-UiaNonEmptyText -Root $Window -AutomationId 'SettingsSignalingUrlEntry' -TimeoutSec $short
    }
    & $run 'Settings' 'build info not empty' {
        Wait-UiaNonEmptyText -Root $Window -AutomationId 'SettingsBuildInfoLabel' -TimeoutSec $short
    }
    & $run 'Settings' 'back to Home' {
        Invoke-EdzioBack -Window $Window -TimeoutSec $short
        Wait-UiaElement -Root $Window -AutomationId 'HomeReceiveButton' -TimeoutSec $short | Out-Null
        'Home shows'
    }
    & $toHome

    # Send.
    & $run 'Send' 'Send page opens' {
        Invoke-UiaButton -Root $Window -AutomationId 'HomeSendButton' -TimeoutSec $short
        Wait-UiaElement -Root $Window -AutomationId 'SendPickFilesButton' -TimeoutSec $short | Out-Null
        'SendPickFilesButton present'
    }
    & $run 'Send' ('picker adds {0} files' -f $FileNames.Count) {
        Invoke-UiaButton -Root $Window -AutomationId 'SendPickFilesButton' -TimeoutSec $short
        Select-FilesInOpenDialog -ProcessId $appPid -Folder $Folder -FileNames $FileNames -TimeoutSec $short
        $count = Get-UiaListItemCount -Root $Window -AutomationId 'SendSelectedFilesList' -ExpectedCount $FileNames.Count -TimeoutSec 10
        if ($count -ne $FileNames.Count) {
            throw ('"SendSelectedFilesList" shows {0} items, expected {1}.' -f $count, $FileNames.Count)
        }
        '{0} of {1} items in SendSelectedFilesList' -f $count, $FileNames.Count
    } $script:PickerCrashText
    & $run 'Send' 'back to Home' {
        Invoke-EdzioBack -Window $Window -TimeoutSec $short
        Wait-UiaElement -Root $Window -AutomationId 'HomeReceiveButton' -TimeoutSec $short | Out-Null
        'Home shows'
    } $script:PickerCrashText
    & $toHome

    # Receive.
    & $run 'Receive' 'pairing code shows' {
        $code = Start-EdzioReceive -Window $Window -TimeoutSec $TimeoutSec
        'code ' + $code
    }

    return $results.ToArray()
}

function Save-EdzioCrashEvidence {
    <#
    .SYNOPSIS
    Saves the crash evidence for Edzio.Desktop.exe to a new folder and returns its path.
    .DESCRIPTION
    Writes the Application event log entries (providers Application Error,
    Windows Error Reporting and .NET Runtime) that name Edzio.Desktop since
    Since to events.txt. Copies the Report.wer file of each AppCrash_Edzio.Desktop*
    folder that changed since Since, from ReportArchive and ReportQueue under
    %LOCALAPPDATA% and %ProgramData% (Microsoft\Windows\WER). It does not delete
    or move the original evidence.
    With -WaitSec, the function first waits up to that time for a WER report,
    because Windows writes it some seconds after the crash.
    .EXAMPLE
    $path = Save-EdzioCrashEvidence -Since $start -OutDir C:\Temp\run1 -WaitSec 30
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)][datetime]$Since,
        [Parameter(Mandatory = $true)][string]$OutDir,
        [int]$WaitSec = 0,
        [string[]]$WerRoot = @(
            (Join-Path $env:LOCALAPPDATA 'Microsoft\Windows\WER\ReportArchive'),
            (Join-Path $env:LOCALAPPDATA 'Microsoft\Windows\WER\ReportQueue'),
            (Join-Path $env:ProgramData 'Microsoft\Windows\WER\ReportArchive'),
            (Join-Path $env:ProgramData 'Microsoft\Windows\WER\ReportQueue'))
    )
    $findReports = {
        $found = New-Object System.Collections.Generic.List[object]
        foreach ($root in $WerRoot) {
            if (-not (Test-Path -LiteralPath $root)) { continue }
            foreach ($dir in @(Get-ChildItem -LiteralPath $root -Directory -Filter 'AppCrash_Edzio.Desktop*' -ErrorAction SilentlyContinue)) {
                $report = Join-Path $dir.FullName 'Report.wer'
                if (-not (Test-Path -LiteralPath $report)) { continue }
                $item = Get-Item -LiteralPath $report -ErrorAction SilentlyContinue
                if ($null -ne $item -and ($item.LastWriteTime -ge $Since -or $dir.LastWriteTime -ge $Since)) {
                    $found.Add([pscustomobject]@{ Folder = $dir.FullName; Name = $dir.Name; Report = $report })
                }
            }
        }
        return , $found.ToArray()
    }

    $reports = & $findReports
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    while ($reports.Count -eq 0 -and $watch.Elapsed.TotalSeconds -lt $WaitSec) {
        Start-Sleep -Seconds 1
        $reports = & $findReports
    }

    $target = Join-Path $OutDir ('crash-evidence-' + (Get-Date).ToString('yyyyMMdd-HHmmss'))
    New-Item -ItemType Directory -Path $target -Force | Out-Null

    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add(('Edzio.Desktop crash evidence since {0:yyyy-MM-dd HH:mm:ss}' -f $Since))
    $events = @(Get-WinEvent -FilterHashtable @{
            LogName      = 'Application'
            ProviderName = @('Application Error', 'Windows Error Reporting', '.NET Runtime')
            StartTime    = $Since
        } -ErrorAction SilentlyContinue | Where-Object { $_.Message -match 'Edzio\.Desktop' })
    if ($events.Count -eq 0) {
        $lines.Add('No matching Application event log entries.')
    }
    foreach ($event in $events) {
        $lines.Add('----')
        $lines.Add(('{0:yyyy-MM-dd HH:mm:ss} | {1} | id {2}' -f $event.TimeCreated, $event.ProviderName, $event.Id))
        $lines.Add([string]$event.Message)
    }
    $lines.Add('----')
    $lines.Add('WER report folders:')
    if ($reports.Count -eq 0) { $lines.Add('none found') }
    foreach ($report in $reports) {
        $lines.Add($report.Folder)
        $copy = Join-Path $target $report.Name
        New-Item -ItemType Directory -Path $copy -Force | Out-Null
        Copy-Item -LiteralPath $report.Report -Destination $copy -ErrorAction SilentlyContinue
    }
    [System.IO.File]::WriteAllLines((Join-Path $target 'events.txt'), $lines.ToArray(), (New-Object System.Text.UTF8Encoding($true)))
    return $target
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
    'Wait-EdzioSendComplete',
    'Invoke-EdzioPageSmoke',
    'Save-EdzioCrashEvidence'
)
