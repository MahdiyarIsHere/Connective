# Connective v6.0.7 — manual-only connects

Fix release for the 6.0.6 regression where the app said connected
while nothing loaded and kept switching to another server every
minute. The whole auto-switch and best-server system is removed.

## What's fixed

- AUTO mode is gone everywhere and the app connects to exactly the server you picked and never switches on its own
- The degraded and switching-server states are removed so a health failure shows as an error on your chosen server instead of hopping to an imaginary one
- The core process no longer dies right after connect returns which was the root cause of the fake connected state in 6.0.6
- With no server picked the app now says select a server first and sends nothing instead of inventing a target
- Old AUTO selections heal to no selection on upgrade so nothing connects behind your back

## Installation

```bash
sudo rpm -Uvh connective-6.0.7-*.fc44.x86_64.rpm
```

Or update from inside the app once installed (Settings → UPDATES).
Windows: download `Connective-6.0.7-windows-x64-setup.exe` from the release.

## Known limitations

- Android remains a prototype with no signed release APK published with releases
- Routing changes take effect on the next reconnect
