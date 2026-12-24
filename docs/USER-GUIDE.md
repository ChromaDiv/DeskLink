# DeskLink user guide

- [What you need](#what-you-need)
- [Prepare the other computer](#prepare-the-other-computer)
- [Add it to DeskLink](#add-it-to-desklink)
- [Choose a desktop](#choose-a-desktop)
- [The controls](#the-controls)
- [Keyboard shortcuts](#keyboard-shortcuts)
- [Files](#files)
- [Reaching a computer away from home](#reaching-a-computer-away-from-home)
- [Keep it fast](#keep-it-fast)
- [Remove DeskLink](#remove-desklink)

## What you need

- **A Mac** with macOS 14 or later, Apple silicon or Intel.
- **A computer to reach,** with an SSH server you can sign in to:
  - Ubuntu or Debian. Any desktop on Xorg works, and GNOME on Wayland too. It doesn't need a desktop at all: DeskLink can install a light one.
  - 64-bit Windows 10 or 11, and an administrator account on it.

Install DeskLink as the [README](../README.md#install) describes.

## Prepare the other computer

### Ubuntu and Debian

```sh
sudo apt install openssh-server
```

That's all. If you can already run `ssh you@computer`, you're ready.

### Windows

1. Open **Settings ▸ System ▸ Optional features**, choose **View features** (or *Add a feature*), and add **OpenSSH Server**.
2. Open **Services**, find **OpenSSH SSH Server**, set *Startup type* to **Automatic** and press **Start**.
3. Know the name and password of an account that is an administrator. With a Microsoft account, the name is the one of your folder in `C:\Users`, and the password is the Microsoft account's, not the PIN.

## Add it to DeskLink

Press **Add Computer** (⌘N). DeskLink suggests computers it finds in your SSH settings, on Tailscale and on your network; pick one, or type the address yourself.

| Field | What to enter |
|---|---|
| Name | Anything you like |
| Address | A name or IP address, or a name from `~/.ssh/config` |
| Port | 22, unless you changed it |
| User | Your user name there. Leave it empty to use your SSH settings |
| Sign in with | Your password or usual SSH keys, or one key file |
| Go straight to the last desktop | Skips the list of desktops next time |

**The first connection** shows the computer's fingerprint and asks whether to trust it, the same question `ssh` asks. If a password is needed, DeskLink asks for it and keeps it in your Keychain only if you tick **Remember in Keychain**.

**Set Up** then installs DeskLink's small helper on that computer:

- *Linux:* a folder in your home, `~/.local/share/desklink`, plus any packages that are missing. If `sudo` needs a password, DeskLink opens Terminal so you can type it there.
- *Windows:* a program in `C:\ProgramData\DeskLink` and a scheduled task that runs only while you connect. Nothing is downloaded.

Nothing keeps running afterwards and no port is opened. The **•••** menu on each card has *Choose a Desktop…*, *Open Terminal*, *Wake* (Wake-on-LAN, for a sleeping computer on the same network), *Edit…* and *Remove…*.

## Choose a desktop

<img src="images/choose.png" width="640" alt="The list of desktops on a computer called Studio, with New virtual desktop at the top">

- **Main screen** is what you'd see sitting in front of the computer. If it's locked, DeskLink asks before unlocking it, because that also shows the desktop on its own monitor.
- **New virtual desktop** (Linux) is a screen of its own, in any size. It keeps running when you disconnect or close your Mac. Type a command in *Only one program* to open just that program.
- **End…** closes a virtual desktop and every program on it. Save your work first. Each one uses memory while it runs, so end the ones you've finished with.

Several desktops can be open at once, as windows or as tabs of one window.

## The controls

They're in the window's title bar, from left to right.

### Display

<img src="images/display.png" width="520" alt="The Display controls">

- **Match window:** the remote desktop changes its resolution to fit the window. For virtual desktops, and for main screens that can change size.
- **Fit:** the whole desktop, scaled to the window. **Actual:** one remote pixel per point; move to an edge to see more.
- **Use every Retina pixel:** four times the pixels and smaller text, on a Retina display.
- **Remote resolution:** a list of sizes, or type your own from 320 × 200 to 5120 × 2880. *Fit Window to It* makes the window the same size.
- **Monitor:** which one to show, when there are several.
- **Quality:** left uses less of your connection, right looks better in motion. *Exact pixels when the picture is still* makes everything that isn't moving perfect.
- **Up to** 15, 30, 60 or 120 frames per second. **Speed** limits how much of your connection is used, from 2 to 40 Mbit/s; *Automatic* finds out for itself.

### Keyboard and mouse

- **⌘ works as Ctrl,** so ⌘C, ⌘V and ⌘Z do what they do on your Mac.
- **Send ⌘ shortcuts to the remote desktop,** and optionally ⌘Tab and ⌘Space as well.
- **Send keys:** Ctrl Alt Del, Super, Alt Tab, Alt F4, Ctrl Alt T and Print. Windows doesn't let any program but its own send Ctrl Alt Del.
- **Type the Clipboard as Keys** for places that don't accept a paste, such as login screens.
- **Share the clipboard:** text and pictures, both ways. What a password manager marks as private isn't sent.
- **Watch only:** nothing you click or type is sent.

### Sound

Play the remote computer's sound here. On Linux, you can also use your Mac's microphone there: programs see it as *DeskLink-Microphone*.

### Files, Screenshot, Record, Full screen

Files has [its own section](#files). Screenshots are saved to **Pictures ▸ DeskLink** and recordings to **Movies ▸ DeskLink**.

### More

Open a terminal on that computer, lock its desktop, lock it whenever you disconnect, or disconnect.

## Keyboard shortcuts

Shortcuts with ⌃⌥ always belong to DeskLink and are never sent.

| Shortcut | Does |
|---|---|
| ⌘N | Add a computer |
| ⌃⌥0 | Show your computers |
| ⌃⌥F | Full screen |
| ⌃⌥M | Minimize |
| ⌃⌥S | Screenshot |
| ⌃⌥R | Start or stop recording |
| ⌃⌥O | Files |
| ⌃⌥V | Type the clipboard as keys |
| ⌃⌥⌫ | Send Ctrl Alt Del |
| ⌃⌥I | Show speed and delay |
| ⌃⌥D | Disconnect |

## Files

<img src="images/files.png" width="520" alt="The Files window">

- **To send,** drop files or folders on the remote desktop, and they land in its Downloads folder. Or open **Files**, go to a folder, and drop them there or press *Send Files…*.
- **To fetch,** select something in Files and press **Get**. It's saved in your Mac's Downloads.
- **To share a folder of your Mac** (Linux), press **Choose…** at the bottom of Files. It appears there as `~/DeskLink/<folder name>`. The remote computer can read and change what's in that folder, and nothing else on your Mac. It stops when you press *Stop Sharing* or disconnect.

## Reaching a computer away from home

DeskLink needs only an address your Mac can reach with SSH. It doesn't need Tailscale, and has no relay of its own.

| Where the computer is | What to do |
|---|---|
| On the same network | Use its name or IP address |
| A server with a public address | Use that address, and sign in with an SSH key rather than a password |
| Behind a home or office router | Use a VPN: [Tailscale](https://tailscale.com) and WireGuard both work well |

Forwarding a port on your router to a home computer's SSH also works, but the whole internet can then try passwords on it. If you must, allow only SSH keys.

## Keep it fast

- Press ⌃⌥I to see frames per second, speed and delay. High delay is the connection; low frames per second with low delay is usually the computer's processor.
- On a slow processor, choose a smaller resolution first, then a lower quality. *Use every Retina pixel* is the most expensive setting.
- On a slow line, drag Quality to the left or choose 30 fps.
- Use a cable, or 5 GHz Wi-Fi, at both ends if you can.

## Remove DeskLink

Drag DeskLink from Applications to the Trash. On the other computer:

**Linux:** end your virtual desktops, then

```sh
rm -rf ~/.local/share/desklink ~/.local/state/desklink
```

The packages stay. DeskLink used `gcc`, `xvfb`, `xclip`, `sshfs`, the `-dev` libraries in [install.sh](../host/install.sh), and Xfce if there was no desktop.

**Windows,** in PowerShell as administrator:

```powershell
Unregister-ScheduledTask DeskLink -Confirm:$false
Remove-Item -Recurse "$env:ProgramData\DeskLink"
```
