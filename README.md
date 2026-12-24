<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/icon-dark.png">
    <img src="docs/images/icon-light.png" width="112" alt="DeskLink icon">
  </picture>
</p>

<h1 align="center">DeskLink</h1>

<p align="center">
  <strong>Your Linux or Windows desktop, in a window on your Mac.</strong><br>
  Fast, sharp and over plain SSH, with sound, files and a clipboard that work both ways.<br>
  A free, open-source alternative to NoMachine for people who use a Mac.
</p>

<p align="center">
  <a href="https://github.com/ChromaDiv/DeskLink/releases/latest"><img alt="Latest release" src="https://img.shields.io/github/v/release/ChromaDiv/DeskLink?style=flat-square&label=release&color=FF7A45"></a>
  <img alt="macOS 14 or later" src="https://img.shields.io/badge/macOS-14%2B-22252C?style=flat-square&logo=apple">
  <img alt="Opens Ubuntu, Debian and Windows" src="https://img.shields.io/badge/opens-Ubuntu%20%7C%20Debian%20%7C%20Windows-22252C?style=flat-square">
  <a href="LICENSE"><img alt="MIT license" src="https://img.shields.io/badge/license-MIT-22252C?style=flat-square"></a>
</p>

<p align="center">
  <a href="https://github.com/ChromaDiv/DeskLink/releases/latest"><b>Download</b></a> ·
  <a href="docs/USER-GUIDE.md">User guide</a> ·
  <a href="docs/HOW-IT-WORKS.md">How it works</a> ·
  <a href="docs/TROUBLESHOOTING.md">Troubleshooting</a> ·
  <a href="docs/BUILDING.md">Build from source</a> ·
  <a href="https://mymaclab.com/desklink/">Website</a>
</p>

<p align="center">
  <img src="docs/images/hero.png" width="860" alt="An Ubuntu desktop in a DeskLink window on a Mac: a file manager, a code editor and a terminal, with DeskLink's controls in the title bar">
</p>

---

## Why DeskLink

If you can reach a computer with SSH, you can use its desktop. There is no account to make, no service left listening on the other computer and no new port to open.

- **Sharp.** Movement is sent as H.264 video. Whatever holds still is sent again as exact pixels, so text is never left smeared.
- **Quick to the hand.** The pointer is drawn by your Mac, so it moves without waiting for the network.
- **Private.** Everything travels inside your own SSH connection, from your Mac to your computer, with nobody in between.

## What it can open

| | Ubuntu, Debian | Windows 10, 11 |
|---|---|---|
| The main screen | ✓ Xorg, and GNOME on Wayland | ✓ with the lock and sign-in screens and administrator prompts |
| Virtual desktops that keep running after you disconnect | ✓ | – |
| Just one program, without a desktop | ✓ | – |
| Sound from the remote computer | ✓ | ✓ |
| Your microphone there | ✓ | – |
| Clipboard, text and pictures | ✓ | ✓ |
| Files both ways | ✓ | ✓ |
| A folder of your Mac, mounted there | ✓ | – |

DeskLink is new. It has been used with Ubuntu 24.04 on a server, and tested with GNOME in virtual machines. Windows has been tested only in a virtual machine with Windows 11 on ARM: not yet on Windows 10, an Intel or AMD PC, or with several monitors. [Tell us how it goes](https://github.com/ChromaDiv/DeskLink/issues).

## Features

### Any size you like

<img src="docs/images/display.png" width="420" align="right" alt="The Display controls: match the window, fit or actual size, the remote resolution, quality and speed">

- **Match window:** a virtual desktop changes its resolution as you resize the window.
- **Fit** or **Actual** for screens with a size of their own, a list of common sizes, or type one in, up to 5120 × 2880.
- **Full screen, tabs,** and a choice of monitor when there are several.
- **Quality** from faster to sharper, up to 120 fps, with a speed limit if you share the line.

<br clear="right">

### Desktops that wait for you

<img src="docs/images/choose.png" width="420" align="right" alt="Choosing a desktop on a computer called Studio: start a new virtual desktop, or open one that is already running">

Start a virtual desktop on a server with no screen at all, close your Mac, and find everything as you left it. If the connection drops, DeskLink reconnects by itself.

<br clear="right">

### Files, both ways

<img src="docs/images/files.png" width="380" align="right" alt="The Files window: folders and files on the remote computer, Send Files, Get, and sharing a folder of this Mac">

- **Drop files on the desktop** and they land in its Downloads folder.
- **Browse and fetch** what's on the other computer.
- **Share one folder of your Mac** with a Linux desktop. It appears there as a normal folder, and the rest of your Mac stays out of reach.

<br clear="right">

### And the rest

- **⌘ works as Ctrl,** so ⌘C and ⌘V do what your hands expect. Send Ctrl Alt Del, Super or Alt Tab with a click.
- **Screenshots and recordings** of the remote desktop.
- **Watch only,** lock on disconnect, Wake-on-LAN, and a terminal one click away.
- **Finds computers** from your SSH settings, Tailscale and your network.

## Install

1. Download **DeskLink-mac.zip** from the [latest release](https://github.com/ChromaDiv/DeskLink/releases/latest) and unzip it.
2. Drag **DeskLink** into Applications and open it.
3. DeskLink isn't notarized by Apple yet, so macOS stops it the first time. Open **System Settings ▸ Privacy & Security**, scroll down and choose **Open Anyway**.

**On the computer you want to reach,** turn on its SSH server:

- **Ubuntu, Debian:** `sudo apt install openssh-server`
- **Windows:** Settings ▸ System ▸ Optional features ▸ add **OpenSSH Server**, then start *OpenSSH SSH Server* in Services.

Then choose **Add Computer** in DeskLink and open it. The first time, press **Set Up**: DeskLink installs what it needs there by itself. The [user guide](docs/USER-GUIDE.md) has every step.

## Away from home

DeskLink reaches whatever your Mac's SSH can reach: a computer on your network, a server, or one on a VPN such as [Tailscale](https://tailscale.com) or WireGuard. It has no relay of its own, so a computer behind a home router needs one of those. Please don't open a Windows or home SSH login to the whole internet; a VPN is safer and just as fast.

## Privacy

DeskLink has no servers, accounts, analytics or tracking. It talks only to the computers you add. Passwords are kept in your Mac's Keychain, and only if you tick *Remember*. More in [Security and privacy](SECURITY.md).

## Not there yet

- Notarized download, and updates from inside the app
- Main screens on Wayland desktops other than GNOME (virtual desktops work)
- Virtual desktops, the microphone and a shared folder on Windows, and Ctrl+Alt+Del there
- Video encoding on Windows graphics cards and with VAAPI on Linux (NVENC is tried, but untested)
- USB devices and printers

## Credits

Free and open source, from [MyMacLab](https://mymaclab.com) by ChromaDiv. On Linux it is built on X.Org, PipeWire, FFmpeg's libavcodec, Opus and SSHFS, installed from your distribution. NoMachine is a trademark of its owner; DeskLink is not connected with it.

Released under the [MIT license](LICENSE).
