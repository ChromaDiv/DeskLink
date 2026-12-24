# Building DeskLink

## What you need

- macOS 14 or later
- Swift 5.9 or later: Xcode, or just the command-line tools (`xcode-select --install`)

The Mac app is a Swift package with no dependencies. The parts for Linux and Windows are sent as source and compiled on the computer itself, so you don't build them on the Mac.

## Build and run

```sh
git clone https://github.com/ChromaDiv/DeskLink.git
cd DeskLink/mac
./build-app.sh
open build/DeskLink.app
```

`build-app.sh` builds a release binary, runs the self-test, puts together `build/DeskLink.app` with the Linux and Windows sources inside, and signs it ad hoc so it runs on your Mac.

- `./build-app.sh --zip` builds for Apple silicon and Intel, and makes `build/DeskLink-mac.zip`, the file attached to each release.
- `SIGN="Apple Development: …" ./build-app.sh` signs with your own certificate. Ad-hoc signatures change with every build, so without one macOS asks again for the Keychain and the microphone after you rebuild.
- `./dev-install.sh` builds, quits a running DeskLink, and replaces the one in Applications.

## Tests

| Command | Checks |
|---|---|
| `mac/build/DeskLink.app/Contents/MacOS/DeskLink --selftest` | Messages, sound, settings, addresses, quoting, and that a shared folder is confined |
| `~/.local/share/desklink/desklink-stream --selftest` (on Linux) | Encoding, tiles and flow control. Setup runs it too |
| `python3 test-client.py :20 play` (on Linux) | A virtual desktop from end to end |
| `python3 host/test-wayland.py` (on a Linux **test machine**) | A GNOME Wayland main screen from end to end |
| `python3 host/test-windows.py -- <ssh arguments> <pc>` (on the Mac) | A Windows **test PC** from end to end: picture, colours, clicks, keys, clipboard, sound, resolution |

The last two take over the screen they test: use a virtual machine, not a computer someone is working on. For a Linux computer, `host/deploy.sh <computer>` copies and installs the host side without the app.

## The code

| File | What's in it |
|---|---|
| **`mac/Sources/DeskLink/`** | |
| `main.swift` | App delegate and menus |
| `Home.swift` | The list of computers, adding one, setting it up, choosing a desktop, finding computers |
| `SSH.swift` | Everything that runs `ssh` or `scp`, the Keychain, and the password question |
| `Session.swift` | One open desktop: its connection, messages, reconnecting, clipboard, screenshots |
| `SessionWindow.swift` | The window and its title bar controls |
| `RemoteView.swift` | Drawing, mouse, trackpad and keyboard |
| `Canvas.swift`, `Decoder.swift` | The Metal picture, and H.264 decoding |
| `Media.swift` | Sound, microphone and recording |
| `Files.swift` | Files both ways, and the shared folder |
| `Store.swift`, `Theme.swift`, `Wire.swift` | Saved computers, the look, and message helpers |
| **`host/`** | |
| `desklink` | Linux: finds, starts and ends desktops (Python) |
| `desklink-stream.c` | Linux: streams one display, and documents the protocol at the top |
| `wayland.c` | Its source for GNOME on Wayland |
| `install.sh` | Installs missing packages and compiles the streamer |
| `windows/desklink.cs`, `windows/install.ps1` | The whole Windows side, and its setup |

Views use `@Local` instead of `@State`: the `@State` macro needs a compiler plugin that ships with Xcode but not with the command-line tools.

If you change a message between the two sides, raise `VERSION` in `desklink`, `desklink-stream.c` and `desklink.cs`, and `hostVersion` in `Home.swift`. DeskLink then updates older computers when it next opens them.

## The icon

`design/artwork.svg` is the artwork alone: macOS adds its own background. `design/make-icons.sh` makes `mac/AppIcon.icns` from it. `design/DeskLink.icon` is the same artwork as an Icon Composer document, used for the pictures in these docs.
