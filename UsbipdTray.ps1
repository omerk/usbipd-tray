#requires -version 5.1

param(
    [switch]$StartHidden
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

[System.Windows.Forms.Application]::EnableVisualStyles()

$script:AppName = 'USB/IP WSL Manager'
$script:Usbipd = $null
$script:Devices = @()
$script:Busy = $false
$script:SelectedRowIndex = -1
$script:ApplyingGridSelection = $false
$script:AutoAttachProcesses = @{}
$script:AttachGracePeriods = @{}

$createdNew = $false
$mutex = New-Object System.Threading.Mutex($true, 'Local\UsbipdWslTray', [ref]$createdNew)
if (-not $createdNew) {
    [System.Windows.Forms.MessageBox]::Show(
        "$script:AppName is already running in the notification area.",
        $script:AppName,
        [System.Windows.Forms.MessageBoxButtons]::OK,
        [System.Windows.Forms.MessageBoxIcon]::Information
    ) | Out-Null
    return
}

function Find-Usbipd {
    $command = Get-Command 'usbipd.exe' -ErrorAction SilentlyContinue
    if (-not $command) { $command = Get-Command 'usbipd' -ErrorAction SilentlyContinue }
    if ($command) { return $command.Source }
    return $null
}

function Invoke-Usbipd {
    param([Parameter(Mandatory = $true)][string[]]$Arguments)

    if (-not $script:Usbipd) { throw 'usbipd-win is not installed or is not available on PATH.' }
    # usbipd writes informational messages to stderr. With the script-wide
    # ErrorActionPreference of Stop, Windows PowerShell 5.1 otherwise promotes
    # the first of those messages to an exception even when usbipd succeeds.
    $previousErrorActionPreference = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $output = (& $script:Usbipd @Arguments 2>&1 | ForEach-Object { $_.ToString() }) -join [Environment]::NewLine
        $exitCode = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $previousErrorActionPreference
    }

    if ($exitCode -ne 0) {
        $message = $output.Trim()
        if (-not $message) { $message = "usbipd exited with code $exitCode." }
        throw $message
    }
    return $output.Trim()
}

function Invoke-UsbipdElevated {
    param([Parameter(Mandatory = $true)][string[]]$Arguments)

    if (-not $script:Usbipd) { throw 'usbipd-win is not installed or is not available on PATH.' }
    $quoted = foreach ($argument in $Arguments) {
        if ($argument -match '[\s"]') { '"' + $argument.Replace('"', '\"') + '"' } else { $argument }
    }

    try {
        $process = Start-Process -FilePath $script:Usbipd -ArgumentList ($quoted -join ' ') -Verb RunAs -WindowStyle Hidden -Wait -PassThru
    } catch [System.ComponentModel.Win32Exception] {
        throw 'Administrator approval was cancelled. Sharing and unsharing USB devices requires elevation.'
    }

    if ($process.ExitCode -ne 0) {
        throw "The elevated usbipd command failed with exit code $($process.ExitCode)."
    }
}

function Get-HardwareId {
    param([string]$InstanceId)
    if ($InstanceId -match '(?i)VID_([0-9A-F]{4})&PID_([0-9A-F]{4})') {
        return ($Matches[1] + ':' + $Matches[2]).ToLowerInvariant()
    }
    return ''
}

function Get-DeviceStatus {
    param($Device)
    if ($Device.ClientIPAddress) { return 'Attached' }
    if ($Device.PersistedGuid) { return 'Shared' }
    return 'Not shared'
}

function Start-AttachGracePeriod {
    param($Device)
    if (-not $Device) { return }
    $script:AttachGracePeriods[[string]$Device.InstanceId] = [DateTime]::UtcNow.AddSeconds(10)
}

function Test-AttachGracePeriod {
    param($Device)
    if (-not $Device) { return $false }

    $key = [string]$Device.InstanceId
    if (-not $script:AttachGracePeriods.ContainsKey($key)) { return $false }
    if ([DateTime]::UtcNow -lt $script:AttachGracePeriods[$key]) { return $true }

    $script:AttachGracePeriods.Remove($key)
    return $false
}

function Stop-AttachGracePeriod {
    param($Device)
    if ($Device) { $script:AttachGracePeriods.Remove([string]$Device.InstanceId) }
}

function Test-DeviceAutoAttach {
    param($Device)
    if (-not $Device) { return $false }

    $key = [string]$Device.InstanceId
    if (-not $script:AutoAttachProcesses.ContainsKey($key)) { return $false }
    $process = $script:AutoAttachProcesses[$key]
    if (-not $process.HasExited) { return $true }

    $process.Dispose()
    $script:AutoAttachProcesses.Remove($key)
    return $false
}

function Start-DeviceAutoAttach {
    param($Device, [string[]]$Arguments)

    if (Test-DeviceAutoAttach $Device) {
        throw "Auto-attach is already running for $($Device.BusId)."
    }

    $quoted = foreach ($argument in $Arguments) {
        if ($argument -match '[\s"]') { '"' + $argument.Replace('"', '\"') + '"' } else { $argument }
    }
    $startInfo = New-Object System.Diagnostics.ProcessStartInfo
    $startInfo.FileName = $script:Usbipd
    $startInfo.Arguments = $quoted -join ' '
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true

    $process = New-Object System.Diagnostics.Process
    $process.StartInfo = $startInfo
    if (-not $process.Start()) {
        $process.Dispose()
        throw 'Failed to start the usbipd auto-attach watcher.'
    }
    if ($process.WaitForExit(300)) {
        $exitCode = $process.ExitCode
        $process.Dispose()
        throw "usbipd auto-attach exited with code $exitCode."
    }

    $script:AutoAttachProcesses[[string]$Device.InstanceId] = $process
}

function Stop-DeviceAutoAttach {
    param($Device)
    if (-not $Device) { return }

    $key = [string]$Device.InstanceId
    if (-not $script:AutoAttachProcesses.ContainsKey($key)) { return }
    $process = $script:AutoAttachProcesses[$key]
    try {
        if (-not $process.HasExited) {
            $process.Kill()
            [void]$process.WaitForExit(2000)
        }
    } finally {
        $process.Dispose()
        $script:AutoAttachProcesses.Remove($key)
    }
}

function Update-AutoAttachProcesses {
    foreach ($key in @($script:AutoAttachProcesses.Keys)) {
        $process = $script:AutoAttachProcesses[$key]
        if ($process.HasExited) {
            $exitCode = $process.ExitCode
            $process.Dispose()
            $script:AutoAttachProcesses.Remove($key)
            $statusLabel.Text = "Auto-attach stopped with exit code $exitCode."
        }
    }
}

function Stop-AllAutoAttachProcesses {
    foreach ($key in @($script:AutoAttachProcesses.Keys)) {
        $device = [pscustomobject]@{ InstanceId = $key }
        Stop-DeviceAutoAttach $device
    }
}

function Get-WslUsbHardwareIds {
    $arguments = @('--exec', 'lsusb')
    $distro = Get-SelectedDistro
    if ($distro) { $arguments = @('--distribution', $distro) + $arguments }

    $previousErrorActionPreference = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $lines = @(& wsl.exe @arguments 2>$null)
        $exitCode = $LASTEXITCODE
    } catch {
        return [pscustomobject]@{ Succeeded = $false; HardwareIds = @() }
    } finally {
        $ErrorActionPreference = $previousErrorActionPreference
    }

    if ($exitCode -ne 0) {
        return [pscustomobject]@{ Succeeded = $false; HardwareIds = @() }
    }

    $hardwareIds = foreach ($line in $lines) {
        if ([string]$line -match '(?i)\bID\s+([0-9A-F]{4}:[0-9A-F]{4})\b') {
            $Matches[1].ToLowerInvariant()
        }
    }
    return [pscustomobject]@{ Succeeded = $true; HardwareIds = @($hardwareIds) }
}

function Get-Devices {
    $json = Invoke-Usbipd @('state')
    $state = $json | ConvertFrom-Json
    $presentDevices = @($state.Devices) | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_.BusId) }

    # usbipd can briefly retain a stale Attached connection after a physical
    # unplug. Reconcile attached rows with what the WSL USB stack actually sees.
    $wslUsb = $null
    if (@($presentDevices | Where-Object { $_.ClientIPAddress }).Count -gt 0) {
        $wslUsb = Get-WslUsbHardwareIds
    }
    $wslHardwareIdCounts = @{}
    if ($wslUsb -and $wslUsb.Succeeded) {
        foreach ($hardwareId in @($wslUsb.HardwareIds)) {
            $wslHardwareIdCounts[$hardwareId] = 1 + [int]$wslHardwareIdCounts[$hardwareId]
        }
    }

    # usbipd state also returns remembered shared devices after they have been
    # unplugged. A missing BusId means the device is not physically present.
    $devices = foreach ($device in $presentDevices) {
        $hardwareId = Get-HardwareId ([string]$device.InstanceId)
        if ($device.ClientIPAddress -and $wslUsb -and $wslUsb.Succeeded) {
            if ([int]$wslHardwareIdCounts[$hardwareId] -gt 0) {
                $wslHardwareIdCounts[$hardwareId] = [int]$wslHardwareIdCounts[$hardwareId] - 1
                Stop-AttachGracePeriod $device
            } elseif (-not (Test-AttachGracePeriod $device)) {
                continue
            }
        }

        [pscustomobject]@{
            BusId           = [string]$device.BusId
            InstanceId      = [string]$device.InstanceId
            HardwareId      = $hardwareId
            Description     = [string]$device.Description
            Status          = Get-DeviceStatus $device
            ClientIPAddress = $device.ClientIPAddress
            PersistedGuid   = $device.PersistedGuid
            IsForced        = [bool]$device.IsForced
        }
    }
    return @($devices | Sort-Object BusId)
}

function Get-DeviceStateFingerprint {
    param([object[]]$Devices)

    return [string](@($Devices | Select-Object BusId, InstanceId, Description, Status, ClientIPAddress, PersistedGuid, IsForced) |
        ConvertTo-Json -Compress -Depth 3)
}

function Get-WslDistributions {
    try {
        $lines = & wsl.exe --list --quiet 2>$null
        return @($lines | ForEach-Object { ([string]$_).Replace([char]0, '').Trim() } | Where-Object { $_ })
    } catch {
        return @()
    }
}

function Show-ErrorMessage {
    param([string]$Message)
    [System.Windows.Forms.MessageBox]::Show(
        $Message,
        $script:AppName,
        [System.Windows.Forms.MessageBoxButtons]::OK,
        [System.Windows.Forms.MessageBoxIcon]::Error
    ) | Out-Null
}

function Set-Busy {
    param([bool]$Value, [string]$Text = '')
    $script:Busy = $Value
    $form.UseWaitCursor = $Value
    $statusLabel.Text = if ($Text) { $Text } elseif ($Value) { 'Working...' } else { 'Ready' }
    [System.Windows.Forms.Application]::DoEvents()
}

function Refresh-Devices {
    param([switch]$Quiet)

    if ($script:Busy) { return }
    try {
        if (-not $Quiet) { Set-Busy $true 'Refreshing devices...' }
        $devices = @(Get-Devices)
        if ($Quiet -and
            (Get-DeviceStateFingerprint $devices) -eq (Get-DeviceStateFingerprint $script:Devices)) {
            $statusLabel.Text = "$($script:Devices.Count) connected device(s)"
            return
        }

        $script:Devices = $devices
        $previousInstanceId = $null
        $selectedDevice = Get-SelectedDevice
        if ($selectedDevice) { $previousInstanceId = $selectedDevice.InstanceId }

        $script:ApplyingGridSelection = $true
        $script:SelectedRowIndex = -1
        $grid.Rows.Clear()
        foreach ($device in $script:Devices) {
            $index = $grid.Rows.Add($device.BusId, $device.HardwareId, $device.Description, $device.Status)
            $row = $grid.Rows[$index]
            $row.Tag = $device
            if ($device.Status -eq 'Attached') {
                $row.Cells[3].Style.ForeColor = [System.Drawing.Color]::SeaGreen
            } elseif ($device.Status -eq 'Shared') {
                $row.Cells[3].Style.ForeColor = [System.Drawing.Color]::DarkOrange
            } else {
                $row.Cells[3].Style.ForeColor = [System.Drawing.Color]::DimGray
            }
        }
        $script:ApplyingGridSelection = $false

        $rowToSelect = -1
        if ($previousInstanceId) {
            for ($i = 0; $i -lt $grid.Rows.Count; $i++) {
                if ($grid.Rows[$i].Tag.InstanceId -eq $previousInstanceId) {
                    $rowToSelect = $i
                    break
                }
            }
        }
        if ($rowToSelect -lt 0 -and $grid.Rows.Count -gt 0) { $rowToSelect = 0 }
        Select-GridRow $rowToSelect

        $statusLabel.Text = "$($script:Devices.Count) connected device(s)"
        Update-Buttons
    } catch {
        $statusLabel.Text = if ($Quiet) { 'Automatic refresh failed' } else { 'Refresh failed' }
        if (-not $Quiet) { Show-ErrorMessage $_.Exception.Message }
    } finally {
        $script:ApplyingGridSelection = $false
        $script:Busy = $false
        $form.UseWaitCursor = $false
    }
}

function Get-SelectedDevice {
    if ($script:SelectedRowIndex -lt 0 -or $script:SelectedRowIndex -ge $grid.Rows.Count) { return $null }
    return $grid.Rows[$script:SelectedRowIndex].Tag
}

function Get-SelectedDistro {
    if ($distroCombo.SelectedIndex -le 0) { return $null }
    return [string]$distroCombo.SelectedItem
}

function Update-Buttons {
    $device = Get-SelectedDevice
    $hasDevice = $null -ne $device
    $hasBusId = $hasDevice -and -not [string]::IsNullOrWhiteSpace([string]$device.BusId)
    $autoAttachActive = $hasDevice -and (Test-DeviceAutoAttach $device)
    $attachButton.Enabled = $hasBusId -and $device.Status -ne 'Attached' -and -not $autoAttachActive
    $autoAttachButton.Enabled = $hasBusId -and $device.Status -ne 'Attached' -and -not $autoAttachActive
    $detachButton.Enabled = $hasDevice -and ($device.Status -eq 'Attached' -or $autoAttachActive)
    $detachButton.Text = if ($autoAttachActive) { 'Stop / Detach' } else { 'Detach' }
    $unshareButton.Enabled = $hasDevice -and $device.Status -ne 'Not shared'
}

function Attach-Device {
    param($Device, [bool]$AutoAttach = $false)
    if (-not $Device) { return }
    if ([string]::IsNullOrWhiteSpace([string]$Device.BusId)) {
        Show-ErrorMessage 'This remembered device is not currently connected. Plug it in before attaching it to WSL.'
        return
    }
    $autoAttachStarted = $false
    try {
        Set-Busy $true "Preparing $($Device.BusId)..."
        if ($Device.Status -eq 'Not shared') {
            Invoke-UsbipdElevated @('bind', '--busid', $Device.BusId)
        }

        $arguments = @('attach', '--wsl')
        $distro = Get-SelectedDistro
        if ($distro) { $arguments += $distro }
        if ($AutoAttach) { $arguments += '--auto-attach' }
        $arguments += @('--busid', $Device.BusId)
        Set-Busy $true "Attaching $($Device.BusId) to WSL..."
        if ($AutoAttach) {
            Start-DeviceAutoAttach $Device $arguments
            $autoAttachStarted = $true
        } else {
            Invoke-Usbipd $arguments | Out-Null
        }
        Start-AttachGracePeriod $Device
    } catch {
        Show-ErrorMessage $_.Exception.Message
    } finally {
        $script:Busy = $false
        $form.UseWaitCursor = $false
        Refresh-Devices
    }
    if ($autoAttachStarted) {
        $statusLabel.Text = "Auto-attach is running for $($Device.BusId)."
        Update-Buttons
    }
}

function Detach-Device {
    param($Device)
    if (-not $Device) { return }
    try {
        Set-Busy $true "Detaching $($Device.BusId)..."
        Stop-AttachGracePeriod $Device
        Stop-DeviceAutoAttach $Device
        if ($Device.Status -eq 'Attached') {
            Invoke-Usbipd @('detach', '--busid', $Device.BusId) | Out-Null
        }
    } catch {
        Show-ErrorMessage $_.Exception.Message
    } finally {
        $script:Busy = $false
        $form.UseWaitCursor = $false
        Refresh-Devices
    }
}

function Unshare-Device {
    param($Device)
    if (-not $Device) { return }
    try {
        $deviceLabel = if ($Device.BusId) { $Device.BusId } else { $Device.HardwareId }
        Set-Busy $true "Stopping sharing for $deviceLabel..."
        Stop-AttachGracePeriod $Device
        Stop-DeviceAutoAttach $Device
        if ($Device.BusId) {
            Invoke-UsbipdElevated @('unbind', '--busid', $Device.BusId)
        } elseif ($Device.PersistedGuid) {
            Invoke-UsbipdElevated @('unbind', '--guid', ([string]$Device.PersistedGuid))
        } else {
            throw 'The selected device has neither a Bus ID nor a persisted sharing ID.'
        }
    } catch {
        Show-ErrorMessage $_.Exception.Message
    } finally {
        $script:Busy = $false
        $form.UseWaitCursor = $false
        Refresh-Devices
    }
}

function Show-MainWindow {
    if (-not $form.Visible) { $form.Show() }
    if ($form.WindowState -eq [System.Windows.Forms.FormWindowState]::Minimized) {
        $form.WindowState = [System.Windows.Forms.FormWindowState]::Normal
    }
    $form.Activate()
    Refresh-Devices
}

function Set-RunAtStartup {
    param([bool]$Enabled)
    $runKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
    if ($Enabled) {
        $launcher = Join-Path $PSScriptRoot 'Launch-UsbipdTray.vbs'
        Set-ItemProperty -Path $runKey -Name 'UsbipdWslTray' -Value ('wscript.exe "' + $launcher + '"')
    } else {
        Remove-ItemProperty -Path $runKey -Name 'UsbipdWslTray' -ErrorAction SilentlyContinue
    }
}

$script:Usbipd = Find-Usbipd

$form = New-Object System.Windows.Forms.Form
$form.Text = $script:AppName
$form.Size = New-Object System.Drawing.Size(850, 490)
$form.MinimumSize = New-Object System.Drawing.Size(680, 380)
$form.StartPosition = 'CenterScreen'
$form.Icon = [System.Drawing.SystemIcons]::Application

$topPanel = New-Object System.Windows.Forms.Panel
$topPanel.Dock = 'Top'
$topPanel.Height = 58
$topPanel.Padding = New-Object System.Windows.Forms.Padding(12, 10, 12, 8)

$distroLabel = New-Object System.Windows.Forms.Label
$distroLabel.Text = 'WSL distribution:'
$distroLabel.AutoSize = $true
$distroLabel.Location = New-Object System.Drawing.Point(12, 19)

$distroCombo = New-Object System.Windows.Forms.ComboBox
$distroCombo.DropDownStyle = 'DropDownList'
$distroCombo.Width = 230
$distroCombo.Location = New-Object System.Drawing.Point(120, 15)
[void]$distroCombo.Items.Add('(WSL default)')
foreach ($distro in Get-WslDistributions) { [void]$distroCombo.Items.Add($distro) }
$distroCombo.SelectedIndex = 0

$refreshButton = New-Object System.Windows.Forms.Button
$refreshButton.Text = 'Refresh'
$refreshButton.Width = 90
$refreshButton.Height = 27
$refreshButton.Location = New-Object System.Drawing.Point(732, 14)

$topPanel.Controls.AddRange(@($distroLabel, $distroCombo, $refreshButton))
$topPanel.Add_Resize({
    $refreshButton.Location = New-Object System.Drawing.Point(
        ($topPanel.ClientSize.Width - $refreshButton.Width - 12),
        14
    )
})

$grid = New-Object System.Windows.Forms.DataGridView
$grid.Dock = 'Fill'
$grid.ReadOnly = $true
$grid.MultiSelect = $false
$grid.SelectionMode = 'FullRowSelect'
$grid.EditMode = 'EditProgrammatically'
$grid.AllowUserToAddRows = $false
$grid.AllowUserToDeleteRows = $false
$grid.AllowUserToResizeRows = $false
$grid.AutoGenerateColumns = $false
$grid.RowHeadersVisible = $false
$grid.BackgroundColor = [System.Drawing.SystemColors]::Window
$grid.BorderStyle = 'Fixed3D'
$grid.DefaultCellStyle.SelectionBackColor = [System.Drawing.SystemColors]::Highlight
$grid.DefaultCellStyle.SelectionForeColor = [System.Drawing.SystemColors]::HighlightText
$grid.RowsDefaultCellStyle.SelectionBackColor = [System.Drawing.SystemColors]::Highlight
$grid.RowsDefaultCellStyle.SelectionForeColor = [System.Drawing.SystemColors]::HighlightText
$grid.AlternatingRowsDefaultCellStyle.BackColor = [System.Drawing.Color]::FromArgb(248, 248, 248)
$grid.AlternatingRowsDefaultCellStyle.SelectionBackColor = [System.Drawing.SystemColors]::Highlight
$grid.AlternatingRowsDefaultCellStyle.SelectionForeColor = [System.Drawing.SystemColors]::HighlightText

# DataGridView's built-in buffering is protected, but enabling it prevents a
# visible flash when the old and new selected rows are repainted.
$doubleBufferedProperty = $grid.GetType().GetProperty(
    'DoubleBuffered',
    [System.Reflection.BindingFlags]::Instance -bor [System.Reflection.BindingFlags]::NonPublic
)
if ($doubleBufferedProperty) { $doubleBufferedProperty.SetValue($grid, $true, $null) }

$busColumn = New-Object System.Windows.Forms.DataGridViewTextBoxColumn
$busColumn.HeaderText = 'Bus ID'
$busColumn.Width = 65
$hardwareColumn = New-Object System.Windows.Forms.DataGridViewTextBoxColumn
$hardwareColumn.HeaderText = 'VID:PID'
$hardwareColumn.Width = 90
$deviceColumn = New-Object System.Windows.Forms.DataGridViewTextBoxColumn
$deviceColumn.HeaderText = 'Device'
$deviceColumn.AutoSizeMode = 'Fill'
$statusColumn = New-Object System.Windows.Forms.DataGridViewTextBoxColumn
$statusColumn.HeaderText = 'Status'
$statusColumn.Width = 100
[void]$grid.Columns.Add($busColumn)
[void]$grid.Columns.Add($hardwareColumn)
[void]$grid.Columns.Add($deviceColumn)
[void]$grid.Columns.Add($statusColumn)

$bottomPanel = New-Object System.Windows.Forms.Panel
$bottomPanel.Dock = 'Bottom'
$bottomPanel.Height = 78
$bottomPanel.Padding = New-Object System.Windows.Forms.Padding(12, 9, 12, 7)

$attachButton = New-Object System.Windows.Forms.Button
$attachButton.Text = 'Attach to WSL'
$attachButton.Size = New-Object System.Drawing.Size(115, 30)
$attachButton.Location = New-Object System.Drawing.Point(12, 9)

$autoAttachButton = New-Object System.Windows.Forms.Button
$autoAttachButton.Text = 'Auto-attach'
$autoAttachButton.Size = New-Object System.Drawing.Size(105, 30)
$autoAttachButton.Location = New-Object System.Drawing.Point(133, 9)

$detachButton = New-Object System.Windows.Forms.Button
$detachButton.Text = 'Detach'
$detachButton.Size = New-Object System.Drawing.Size(90, 30)
$detachButton.Location = New-Object System.Drawing.Point(244, 9)

$unshareButton = New-Object System.Windows.Forms.Button
$unshareButton.Text = 'Stop sharing'
$unshareButton.Size = New-Object System.Drawing.Size(105, 30)
$unshareButton.Location = New-Object System.Drawing.Point(340, 9)

$statusLabel = New-Object System.Windows.Forms.Label
$statusLabel.Text = 'Ready'
$statusLabel.AutoSize = $true
$statusLabel.Location = New-Object System.Drawing.Point(12, 50)
$statusLabel.ForeColor = [System.Drawing.Color]::DimGray

$bottomPanel.Controls.AddRange(@($attachButton, $autoAttachButton, $detachButton, $unshareButton, $statusLabel))

$form.Controls.Add($grid)
$form.Controls.Add($bottomPanel)
$form.Controls.Add($topPanel)

$trayMenu = New-Object System.Windows.Forms.ContextMenuStrip
$notifyIcon = New-Object System.Windows.Forms.NotifyIcon
$notifyIcon.Text = $script:AppName
$notifyIcon.Icon = [System.Drawing.SystemIcons]::Application
$notifyIcon.ContextMenuStrip = $trayMenu
$notifyIcon.Visible = $true

$refreshTimer = New-Object System.Windows.Forms.Timer
$refreshTimer.Interval = 2000
$refreshTimer.Add_Tick({
    Update-AutoAttachProcesses
    if ($form.Visible -and -not $script:Busy) { Refresh-Devices -Quiet }
})
$refreshTimer.Start()

function Select-GridRow {
    param([int]$RowIndex)
    if ($RowIndex -lt 0 -or $RowIndex -ge $grid.Rows.Count) {
        Set-GridSelectionState -1
        return
    }

    $script:ApplyingGridSelection = $true
    try {
        $grid.ClearSelection()
        if (-not $grid.CurrentCell -or $grid.CurrentCell.RowIndex -ne $RowIndex) {
            $grid.CurrentCell = $grid.Rows[$RowIndex].Cells[0]
        }
        $grid.Rows[$RowIndex].Selected = $true
    } finally {
        $script:ApplyingGridSelection = $false
    }
    Set-GridSelectionState $RowIndex
}

function Set-GridSelectionState {
    param([int]$RowIndex)
    $previousRowIndex = $script:SelectedRowIndex
    if ($previousRowIndex -eq $RowIndex) {
        Update-Buttons
        return
    }
    $script:SelectedRowIndex = $RowIndex
    Update-GridSelectionAppearance $previousRowIndex $RowIndex
    Update-Buttons
}

function Update-GridSelectionAppearance {
    param([int]$PreviousRowIndex, [int]$CurrentRowIndex)

    $rowsToUpdate = @($PreviousRowIndex, $CurrentRowIndex) |
        Where-Object { $_ -ge 0 -and $_ -lt $grid.Rows.Count } |
        Select-Object -Unique

    foreach ($rowIndex in $rowsToUpdate) {
        $row = $grid.Rows[$rowIndex]
        $isSelected = $rowIndex -eq $script:SelectedRowIndex
        $backColor = if ($isSelected) {
            [System.Drawing.SystemColors]::Highlight
        } elseif (($rowIndex % 2) -eq 1) {
            [System.Drawing.Color]::FromArgb(248, 248, 248)
        } else {
            [System.Drawing.SystemColors]::Window
        }
        $foreColor = if ($isSelected) {
            [System.Drawing.SystemColors]::HighlightText
        } else {
            [System.Drawing.SystemColors]::ControlText
        }

        foreach ($cell in $row.Cells) {
            $cell.Style.BackColor = $backColor
            $cell.Style.SelectionBackColor = $backColor
            $cell.Style.ForeColor = $foreColor
            $cell.Style.SelectionForeColor = $foreColor
        }

        if (-not $isSelected) {
            if ($row.Tag.Status -eq 'Attached') {
                $row.Cells[3].Style.ForeColor = [System.Drawing.Color]::SeaGreen
                $row.Cells[3].Style.SelectionForeColor = [System.Drawing.Color]::SeaGreen
            } elseif ($row.Tag.Status -eq 'Shared') {
                $row.Cells[3].Style.ForeColor = [System.Drawing.Color]::DarkOrange
                $row.Cells[3].Style.SelectionForeColor = [System.Drawing.Color]::DarkOrange
            } else {
                $row.Cells[3].Style.ForeColor = [System.Drawing.Color]::DimGray
                $row.Cells[3].Style.SelectionForeColor = [System.Drawing.Color]::DimGray
            }
        }
        $grid.InvalidateRow($rowIndex)
    }
}

$refreshButton.Add_Click({ Refresh-Devices })
$grid.Add_SelectionChanged({ Update-Buttons })
$grid.Add_CellClick({
    param($sender, $eventArgs)
    if ($eventArgs.RowIndex -ge 0) {
        Set-GridSelectionState $eventArgs.RowIndex
    }
})
$grid.Add_CurrentCellChanged({
    if (-not $script:ApplyingGridSelection -and $grid.CurrentCell) {
        Set-GridSelectionState $grid.CurrentCell.RowIndex
    }
})
$grid.Add_CellDoubleClick({
    param($sender, $eventArgs)
    if ($eventArgs.RowIndex -ge 0) {
        Set-GridSelectionState $eventArgs.RowIndex
        Attach-Device (Get-SelectedDevice) $false
    }
})
$attachButton.Add_Click({ Attach-Device (Get-SelectedDevice) $false })
$autoAttachButton.Add_Click({ Attach-Device (Get-SelectedDevice) $true })
$detachButton.Add_Click({ Detach-Device (Get-SelectedDevice) })
$unshareButton.Add_Click({ Unshare-Device (Get-SelectedDevice) })
$notifyIcon.Add_DoubleClick({ Show-MainWindow })

$trayMenu.Add_Opening({
    param($sender, $eventArgs)
    $eventArgs.Cancel = $true
    if ($script:Busy) { return }
    try {
        $script:Devices = @(Get-Devices)
        $trayMenu.Items.Clear()

        $openItem = $trayMenu.Items.Add('Open USB/IP Manager')
        $openItem.Font = New-Object System.Drawing.Font($openItem.Font, [System.Drawing.FontStyle]::Bold)
        $openItem.Add_Click({ Show-MainWindow })
        [void]$trayMenu.Items.Add('-')

        if ($script:Devices.Count -eq 0) {
            $emptyItem = $trayMenu.Items.Add('No USB devices found')
            $emptyItem.Enabled = $false
        } else {
            foreach ($device in $script:Devices) {
                $caption = "$($device.BusId)  $($device.Description)  [$($device.Status)]"
                $deviceItem = New-Object System.Windows.Forms.ToolStripMenuItem($caption)
                $capturedDevice = $device
                if ($device.Status -eq 'Attached') {
                    $actionItem = $deviceItem.DropDownItems.Add('Detach from WSL')
                    $actionItem.Add_Click({ Detach-Device $capturedDevice }.GetNewClosure())
                } elseif ($device.BusId) {
                    $autoAttachActive = Test-DeviceAutoAttach $device
                    $actionItem = $deviceItem.DropDownItems.Add('Attach to WSL')
                    $actionItem.Enabled = -not $autoAttachActive
                    $actionItem.Add_Click({ Attach-Device $capturedDevice $false }.GetNewClosure())
                    $autoItem = $deviceItem.DropDownItems.Add('Auto-attach to WSL')
                    $autoItem.Enabled = -not $autoAttachActive
                    $autoItem.Add_Click({ Attach-Device $capturedDevice $true }.GetNewClosure())
                }
                if ($device.Status -ne 'Not shared') {
                    [void]$deviceItem.DropDownItems.Add('-')
                    $stopItem = $deviceItem.DropDownItems.Add('Stop sharing')
                    $stopItem.Add_Click({ Unshare-Device $capturedDevice }.GetNewClosure())
                }
                [void]$trayMenu.Items.Add($deviceItem)
            }
        }

        [void]$trayMenu.Items.Add('-')
        $startupItem = New-Object System.Windows.Forms.ToolStripMenuItem('Run at sign-in')
        $startupItem.CheckOnClick = $true
        $startupItem.Checked = $null -ne (Get-ItemProperty -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run' -Name 'UsbipdWslTray' -ErrorAction SilentlyContinue)
        $startupItem.Add_Click({
            try { Set-RunAtStartup $startupItem.Checked } catch { Show-ErrorMessage $_.Exception.Message }
        })
        [void]$trayMenu.Items.Add($startupItem)
        $exitItem = $trayMenu.Items.Add('Exit')
        $exitItem.Add_Click({
            $notifyIcon.Visible = $false
            $form.Tag = 'Exit'
            $form.Close()
        })
        $eventArgs.Cancel = $false
    } catch {
        Show-ErrorMessage $_.Exception.Message
    }
})

$form.Add_FormClosing({
    param($sender, $eventArgs)
    if ($form.Tag -ne 'Exit') {
        $eventArgs.Cancel = $true
        $form.Hide()
        $notifyIcon.ShowBalloonTip(1500, $script:AppName, 'Still running in the notification area.', [System.Windows.Forms.ToolTipIcon]::Info)
    }
})

$form.Add_Shown({ Refresh-Devices })

try {
    if (-not $script:Usbipd) {
        Show-ErrorMessage 'usbipd-win was not found. Install it with: winget install usbipd'
    }
    if ($StartHidden) {
        $form.ShowInTaskbar = $false
        $form.WindowState = [System.Windows.Forms.FormWindowState]::Minimized
        $form.Add_Shown({ $form.Hide(); $form.ShowInTaskbar = $true })
    }
    [System.Windows.Forms.Application]::Run($form)
} finally {
    $refreshTimer.Stop()
    $refreshTimer.Dispose()
    Stop-AllAutoAttachProcesses
    $notifyIcon.Visible = $false
    $notifyIcon.Dispose()
    $form.Dispose()
    if ($createdNew) { $mutex.ReleaseMutex() }
    $mutex.Dispose()
}
