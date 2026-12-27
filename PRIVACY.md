# SheepTerm Privacy Policy

_Last updated: 27 December 2026_

SheepTerm is a terminal app for macOS, Windows and Linux: SSH, serial, Telnet,
local shells, file transfer, web tabs and remote desktops. It is made by one
developer and has no analytics and no advertising. Everything works without an
account, except Sync, which you turn on yourself.

## What stays on your computer

Hosts, groups, snippets, settings, session logs, command history and AI chats
are stored on your own computer: on a Mac in your Application Support folder
(session logs in the folder you choose). Passwords are stored in your macOS
Keychain, or on Windows and Linux in an encrypted vault. None of this is sent
to the developer.

## Sync with Google (optional, off by default)

If you choose **Sign in with Google** in Settings → Sync, SheepTerm:

- asks Google for access to **its own hidden app folder in your Google Drive**
  (`drive.appdata`), and for your **email address and basic profile** (name
  and picture, to show which account is signed in). It cannot see, read or
  change any other file in your Drive;
- stores your hosts, groups, snippets, settings and saved passwords in that
  folder **encrypted on your computer before upload** (AES-256-GCM), with a
  key that only your sync passphrase can unlock. Google stores the encrypted
  file; the developer never receives it and could not read it;
- keeps the Google sign-in token and the vault key in your Mac's Keychain
  (on Windows and Linux in the encrypted vault).

Your sync passphrase never leaves your computer. If you forget it, the synced
data cannot be recovered by anyone; you can reset sync and upload again from a
computer that still has your data.

**Sign out** in Settings → Sync revokes SheepTerm's access to your Google
account. To delete the synced data, use **Reset Sync** before signing out, or
remove SheepTerm under *Manage apps* in your Google Drive settings
(drive.google.com → Settings → Manage apps → SheepTerm → Delete hidden app data).

SheepTerm's use of information received from Google APIs adheres to the
[Google API Services User Data Policy](https://developers.google.com/terms/api-services-user-data-policy),
including the Limited Use requirements.

## Share links (optional)

When you share hosts with a link, SheepTerm asks Google for one more
permission (`drive.file`: only files SheepTerm itself creates) and puts an
**encrypted** file in a "SheepTerm Shares" folder in your own Drive. Anyone who
has the link can download that file; without its key it is unreadable. Your
saved logins are part of it only if you choose to include them.

## AI panel (optional)

The AI panel runs an AI command-line tool that you installed yourself on your
computer. Only what you type or choose to attach is passed to that tool, which
sends it to its own provider under your account and that provider's terms.

## Network connections the app makes

- to the devices, web pages and desktops you connect to or ping;
- to GitHub, to check for and download updates (can be turned off in
  Settings), and to open a share link;
- to Google (accounts.google.com, oauth2.googleapis.com, www.googleapis.com,
  openidconnect.googleapis.com, drive.usercontent.google.com), after you sign
  in to Sync, or share or open a link;
- to Google's search suggestions, while you type a search in a web tab's
  address field. Private addresses and the names of your hosts are not sent.

## Contact

Questions: open an issue at https://github.com/bestonehxh/SheepTerm/issues
(it is public: write no passwords or addresses there), or use
https://sheepterm.com/report/
