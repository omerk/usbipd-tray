# USB/IP WSL GUI & Tray

A lightweight Windows GUI and tray utility for effortlessly managing USB devices in WSL. The full device-manager window provides a clear view of every device and its status, while the tray menu keeps common actions only a click away, without repeatedly opening an elevated PowerShell window.

It is useful for USB debuggers, UART adapters, development boards, phones, and similar hardware.

The utility is a PowerShell 5.1 WinForms application built on top of [`usbipd-win`](https://github.com/dorssel/usbipd-win). It has no build step or additional runtime dependencies.

## Features

- Manage devices from a dedicated Windows GUI or the notification-area menu
- Automatically refresh the visible device list when USB devices are plugged in or removed
- View connected devices, including their Bus ID, VID:PID, description, and status
- Attach a device to the default or a specific WSL distribution
- Enable `usbipd` auto-attach for reconnects
- Detach a device from WSL
- Stop sharing connected devices
- Perform quick per-device actions directly from the tray menu
- Start automatically when you sign in
- Request administrator approval only when sharing or unsharing requires it

## Requirements

- Windows 10 or Windows 11
- Windows PowerShell 5.1
- WSL 2 with at least one Linux distribution installed
- [`usbipd-win`](https://github.com/dorssel/usbipd-win) 5.x

Install `usbipd-win` with WinGet:

```powershell
winget install --interactive --exact dorssel.usbipd-win
```

## Installation

Download or clone this repository, then keep the two application files together:

- `UsbipdTray.ps1`
- `Launch-UsbipdTray.vbs`

No installer or compilation is required.

## Usage

Double-click **Launch-UsbipdTray.vbs**. The application starts quietly in the Windows notification area without leaving a PowerShell window open. From there, use either interface:

- **Device-manager GUI:** Double-click the tray icon to open the full device list, select a WSL distribution, and manage the selected device with the action buttons.
- The device list refreshes automatically while the manager window is visible; use **Refresh** for an immediate manual check.
- **Tray menu:** Right-click the tray icon for quick per-device actions without opening the manager window.
- Leave **(WSL default)** selected in the GUI to use your default distribution, or choose a specific distribution.
- Close the manager window to return it to the tray.
- Choose **Exit** from the tray menu to stop the application completely.

The available actions depend on the selected device:

| Action | Result |
| --- | --- |
| **Attach to WSL** | Shares the device when necessary, then attaches it to WSL. |
| **Auto-attach** | Starts a background `usbipd` watcher that attaches the device and reconnects it automatically. |
| **Detach** | Returns the device to Windows while leaving it shared for later use. |
| **Stop sharing** | Detaches and unregisters the device. |
| **Run at sign-in** | Adds or removes the utility from the current user's startup applications. |

Windows displays a UAC prompt when a device must be shared or unshared. Attaching and detaching an already shared device do not require elevation.

Auto-attach runs as a managed background process so the GUI remains responsive. Use **Stop / Detach** to stop the watcher, or exit the tray application to stop all watchers it started.

Previously shared devices are hidden while physically disconnected and reappear automatically when plugged in again.

## Troubleshooting

### No WSL distributions appear

Install a distribution and start it at least once:

```powershell
wsl --install -d Ubuntu
```

Restart the tray utility afterward.

### A device does not appear inside WSL

Confirm that its status is **Attached**, then check from the Linux shell:

```bash
lsusb
```

You can also inspect the underlying state from Windows:

```powershell
usbipd state
```

### The manager closes but the utility remains running

This is expected. Closing the window hides it in the notification area. Use **Exit** from the tray menu to terminate it.

## Implementation notes

Device discovery uses the JSON output from `usbipd state` instead of parsing the human-readable `usbipd list` table. This avoids problems caused by long device descriptions, localization, or changing column widths.

For devices reported as attached, the manager also checks `lsusb` inside WSL. This prevents a stale USB/IP connection from leaving a physically unplugged device visible as attached. If WSL or `lsusb` cannot be queried, the manager falls back to the `usbipd` state.
