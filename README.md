# Space Hunter

**A simple disk cleaner for everyday computers, and for people who build with AI agents.**
Free, for Windows, Mac and Linux. No account, no tracking.

### [⬇ Download the latest version](https://github.com/knox-101/space-hunter/releases/latest)

![Space Hunter on Windows](docs/screenshots/windows-main.png)

## Who it's for

**You just want your space back.** Open it and press **Clean**. Temp files, browser caches and other leftovers that
rebuild are already ticked for you.

**You build with AI agents.** Claude Code, Codex, Cowork and similar tools quietly fill your disk while you work. See
their old chats, workspaces, downloaded models and virtual machines, each with its size, and pick what goes.

![Old AI chats, listed by name](docs/screenshots/windows-item-panel.png)

## How it works

| Section | What's in it | |
|---|---|---|
| **Quick clean** | Leftovers that rebuild by themselves | Ticked for you |
| **Big caches & history** | Big downloads you can get again, and old history | You choose |
| **Deep clean** | Old AI chats, old downloads, folders you add | Check first: may include your work |

Click any item to see what it is, what you'd lose and the files inside. The **Storage map** shows what fills the rest
of your disk, folder by folder.

## Your work is safe

- Nothing is cleaned until you confirm.
- Anything that may be your work stays until you tick it, then goes to the **Recycle Bin / Trash** unless you choose
  otherwise.
- Files in use are skipped. Documents, Desktop, Pictures and folders you protect are never cleaned.
- It works offline. It only goes online to check GitHub for a new version.

## Install

| | Download | Needs |
|---|---|---|
| **Windows** | `SpaceHunter.exe` | Windows 10 or 11 |
| **Mac** | `SpaceHunter-mac.zip` | macOS 11 or newer |
| **Linux** | `SpaceHunter-x86_64.AppImage`, or `nix run github:knox-101/space-hunter` | 64-bit Intel or AMD |

After that, updates are one click inside the app.

<details>
<summary><b>First time on a Mac</b></summary>

1. Unzip `SpaceHunter-mac.zip` and drag **Space Hunter** into **Applications**.
2. Open it. macOS refuses the first time, because the app isn't from the App Store.
3. Go to **System Settings → Privacy & Security** (macOS 11 and 12: **System Preferences → Security & Privacy**) and
   click **Open Anyway**.

</details>

## Learn more

- [Everything it can clean, and how it decides](docs/advanced.md)
- [Command line and building from source](docs/advanced.md#command-line-windows)
- [Add an app to the cleanup list](CONTRIBUTING.md), no code needed
- [What's new](CHANGELOG.md) · [Report a security problem](SECURITY.md)

## Licence

Free software under the [GNU GPL v3 or later](LICENSE): use, study, share and change it; shared changes stay under
the same licence. Copyright (c) 2026 Blesson Reji (knox-101). Fonts: SIL Open Font License, see
[`THIRD-PARTY-NOTICES.md`](THIRD-PARTY-NOTICES.md).
