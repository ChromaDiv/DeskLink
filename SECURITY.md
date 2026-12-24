# Security and privacy

DeskLink gives you full control of another computer, so it's worth being clear about how it does that and who else could.

## Where your data goes

**Only to the computers you add,** inside an SSH connection made by macOS's own `ssh`. DeskLink has no servers, relay, accounts, analytics or tracking, and doesn't check for updates.

## Who can connect

Whoever can sign in to the other computer with SSH, and nobody else. DeskLink adds no password or port of its own. So:

- Prefer SSH keys to passwords, and a VPN to a port open to the internet.
- The first time, compare the fingerprint DeskLink shows with the one on the computer. If it changes later, DeskLink refuses to connect.

## Passwords

DeskLink keeps a password only if you tick *Remember in Keychain*, and then only in your Mac's Keychain. It is given to `ssh` and to nothing else. Removing a computer deletes its saved password.

## On the other computer

- **Linux:** the helper lives in your home folder and runs as you. `sudo` is used only to install missing packages. Virtual desktops accept connections only from your own user there.
- **Windows:** setup needs an administrator, because showing the sign-in screen and administrator prompts takes system rights. The program is in a folder only administrators can change, and its scheduled task can be started only by administrators. **Anyone who can sign in there with SSH as an administrator can see and control the screen,** as they already could by other means.
- An unlocked main screen is also visible on its own monitor to anyone nearby. DeskLink asks before unlocking one, and can lock it when you disconnect.

## On your Mac

- **The clipboard** is shared with the computer you're connected to while *Share the clipboard* is on. Entries marked concealed or transient, as password managers do, aren't sent.
- **A shared folder** can be read and changed by the remote computer until you stop sharing. The process that serves it runs in a sandbox that keeps the rest of your files out of reach.
- **Permissions:** the microphone, only if you use it there, and Accessibility, only if you send ⌘Tab and other Mac shortcuts.
- The picture on each computer's card is a small image of its last desktop, kept on your Mac.

## The app itself

The download is built from this repository's source. It isn't notarized by Apple yet, which is why the first launch needs *Open Anyway*. If you'd rather not trust a download, [build it yourself](docs/BUILDING.md).

## Reporting a vulnerability

Please don't open a public issue for security problems. Use GitHub's **private vulnerability reporting** on this repository (the *Security* tab ▸ *Report a vulnerability*). We'll reply as soon as we can and credit you in the fix, unless you'd rather not be named.
