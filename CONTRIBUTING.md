# Contributing to DeskLink

Thanks for helping. Bug reports, ideas and pull requests are all welcome. Reports from real Windows PCs, and from Linux desktops other than Ubuntu's, help the most right now.

## Reporting a bug

[Open an issue](https://github.com/ChromaDiv/DeskLink/issues) with:

- your Mac model and macOS version,
- the other computer's system and desktop (for example *Ubuntu 24.04, GNOME on Wayland*),
- whether it was the main screen or a virtual desktop,
- what you did, what you expected, and what happened,
- the speed and delay (⌃⌥I), if it was slow.

Please remove names, addresses and anything private from screenshots.

## Pull requests

1. [Build the app](docs/BUILDING.md) and make sure `./build-app.sh` passes its self-test.
2. Keep changes focused: one fix or feature per pull request.
3. If you change a message between the two sides, change it on the Mac, Linux and Windows, and raise the version as the building guide says.
4. Say what you tested, and on which systems. The end-to-end tests take over the screen, so run them on a test machine.

## Style

- Match the code around you. The Mac app has no dependencies beyond macOS, and the Windows side none beyond Windows; please keep it that way unless there's a strong reason.
- Views use the `@Local` property wrapper instead of `@State`, so the app also builds with only the command-line tools.
- Never open a port or leave a service running on the other computer.
- Comment *why*, not *what*.
- Write user-facing text plainly: say what happens, in the user's words.

By contributing, you agree your work is released under the [MIT license](LICENSE).
