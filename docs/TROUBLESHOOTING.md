# Troubleshooting

## macOS won't open DeskLink

DeskLink isn't notarized yet. Try to open it once, then go to **System Settings ▸ Privacy & Security**, scroll down and choose **Open Anyway**.

## It can't connect

First try the same thing in Terminal: `ssh you@computer`. If that fails too, the cause is the connection and not DeskLink.

| Message | What to do |
|---|---|
| *There is no computer called …* | Check the spelling, or use its IP address. Is your VPN on? |
| *Couldn't connect to …* | Is the computer awake, and its SSH server running? On Linux: `systemctl status ssh`. On Windows: *OpenSSH SSH Server* in Services. Check its firewall allows port 22 |
| The password isn't accepted | On Windows, use your account's password, not its PIN, and the name of your folder in `C:\Users`. On Linux servers, passwords may be turned off: use a key |
| *The identity of … has changed* | If you reinstalled the computer, run the command in the message. If you didn't, stop: something may be intercepting the connection |

## Setup stops

- **Linux, "needs a password for sudo":** press *Finish in Terminal* and type your password there.
- **Linux without `apt`** (Fedora, Arch and others) isn't supported yet.
- **Windows, "Sign in as an administrator":** edit the computer and use an administrator account.
- **Windows, compiling failed or a file is blocked:** antivirus may be holding `C:\ProgramData\DeskLink`. Look in its history. You can read [the source](../host/windows/desklink.cs) it compiles.

## The main screen isn't there, or can't be shown

- **"Uses a Wayland desktop other than GNOME":** choose an Xorg session on its login screen, or start a virtual desktop.
- **Nobody is signed in on Linux:** the sign-in screen isn't shown. Start a virtual desktop.
- **A server with no monitor** has no main screen. That's what virtual desktops are for.

## It pauses every few seconds

Press ⌃⌥I and watch the delay.

- **It jumps for about half a second, regularly, on a long-distance link:** see whether the server uses BBR, with `sysctl net.ipv4.tcp_congestion_control`. BBR slows down on purpose every ten seconds or so to measure the line. `cubic` doesn't, and DeskLink is smoother with it. This affects everything on the server, so change it only on one that's yours.
- **It jumps at random:** usually Wi-Fi. Try a cable, or stand nearer.
- **The delay is fine but the picture stops:** the computer is busy or out of memory. Look with `free -h` and `top`, and end virtual desktops you don't use.

## It's slow

Choose a smaller **Remote resolution**, turn off **Use every Retina pixel**, and lower **Quality**. In that order: size costs the most.

## The text is blurry

Turn on **Exact pixels when the picture is still**. In **Fit**, scaling softens text: choose **Match window** or **Actual**.

## There's no sound

- Turn on *Play the remote computer's sound here* in the Sound controls, and check the volume on both sides.
- **Linux:** run `pactl info` there. If it fails, there's no sound server; install `pipewire-pulse` or `pulseaudio`.
- **The microphone isn't heard:** allow DeskLink in **System Settings ▸ Privacy & Security ▸ Microphone**, and choose *DeskLink-Microphone* in the program there.

## Copy and paste doesn't work

Check **Share the clipboard** in the Keyboard controls. Passwords copied from a password manager are left out on purpose. On a login screen, use **Type the Clipboard as Keys** (⌃⌥V).

## A key does the wrong thing

- ⌘ is sent as Ctrl. Turn off **⌘ works as Ctrl** to send it as Super (the Windows key).
- If ⌘Tab switches programs on your Mac, turn on *Also ⌘Tab, ⌘Space and other Mac ones*. macOS asks for the Accessibility permission.

## The shared folder is empty, or says "Permission denied"

Stop sharing and choose the folder again, and let DeskLink use it if macOS asks. If it still fails, run `ls ~/DeskLink` on the Linux computer and include what it says in your report.

## Still stuck?

[Open an issue](https://github.com/ChromaDiv/DeskLink/issues) with your macOS version, the other computer's system and desktop, and what happened. Remove names and addresses you'd rather not publish.
