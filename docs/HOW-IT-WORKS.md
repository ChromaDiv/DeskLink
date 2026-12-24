# How DeskLink works

```
      your Mac                         one SSH connection                    the other computer
┌────────────────────┐                                              ┌──────────────────────────────┐
│ DeskLink           │  clicks, keys, clipboard, microphone  ─────▶ │ desklink-stream  (Linux)     │
│  VideoToolbox      │                                              │ desklink.exe     (Windows)   │
│  Metal             │ ◀─────  video, exact pixels, pointer, sound  │ reads the screen, encodes it │
└────────────────────┘                                              └──────────────────────────────┘
```

## The connection

DeskLink runs macOS's own `/usr/bin/ssh`, so your SSH settings, keys, agent and known hosts all work as they do in Terminal. One shared connection is opened per computer, and everything else rides on it. When ssh has a question, a password or a new fingerprint, it asks DeskLink, which shows you the window.

There is nothing listening on the other computer except its SSH server. The Mac starts the helper over SSH, talks to it through its input and output, and it ends when the connection does.

## The picture

The helper finds out which parts of the screen changed, and sends them in one of two ways:

- **Video.** Moving areas become H.264: x264 on Linux (or NVENC, if an NVIDIA card offers it), and Windows' own encoder there. Your Mac decodes it in hardware.
- **Exact pixels.** Once an area holds still, it is sent again without any loss. Small changes, such as typing, skip video altogether.

The Mac keeps one picture and copies in only the rectangles each message names, then draws it with Metal.

**Nothing queues up.** The Mac confirms what it has received. When confirmations fall behind, the helper sends fewer or lighter frames rather than letting old ones pile up, so a slow moment costs smoothness, not delay.

**The pointer** isn't part of the picture. Its shape is sent once, and your Mac moves it.

## Where the picture comes from

| | How |
|---|---|
| Xorg | The X server's shared memory, with XDamage to say what changed. Input goes through XTest |
| Virtual desktops | `Xvfb`, an X server with no monitor, started by DeskLink with your desktop inside. It survives disconnecting |
| GNOME on Wayland | GNOME's own remote desktop interface, with the picture through PipeWire |
| Windows | Desktop Duplication, with input through `SendInput` |

On Windows, an SSH login has no screen, and ordinary programs can't see the sign-in screen or administrator prompts. So setup, which needs an administrator, registers a scheduled task called *DeskLink*. It runs only when an administrator connects, starts the helper on the screen's own session, and ends with the connection.

## Sound, clipboard and files

- **Sound** is Opus from Linux and plain 48 kHz samples from Windows. The microphone goes to Linux as Opus, into a virtual microphone.
- **Clipboard** text and pictures are sent when they change. Anything marked concealed or transient, as password managers do, is left out.
- **Files** go through `scp`, over the same connection.
- **A shared folder** works the other way round: your Mac runs `sftp-server` over the connection, and Linux mounts it with `sshfs`. The Mac's side runs in a macOS sandbox that can open the folder you chose and nothing else of yours. No SSH server is turned on on your Mac.

## The protocol

Every message is a 4-byte length, a 1-byte type and the content, in big-endian order. The types are described in [desklink-stream.c](../host/desklink-stream.c), which is the reference; [desklink.cs](../host/windows/desklink.cs) speaks the same one. The two sides compare a version number, and DeskLink updates the helper when it's older.

## What it measures

In a Windows 11 virtual machine on a Mac: 45 frames per second at 1920 × 1200, and 34 at 3808 × 1594, with the processor doing the encoding. Press ⌃⌥I to see yours.
