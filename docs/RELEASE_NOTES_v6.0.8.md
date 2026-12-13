# Connective v6.0.8 — dashboard UI fixes

## What's fixed

- Quick Switch fastest-server suggestion cards are deleted entirely, the app never suggests a server, selection is manual only
- Sidebar no longer expands on hover, it expands only via its small toggle button and the choice persists
- Traffic chart stays inside its card at narrow widths, labels and lines no longer clip out
- Dashboard customization is usable: real wider/narrower/move/hide buttons, changes apply immediately and persist, with reset

## Installation

```bash
sudo rpm -Uvh connective-6.0.8-*.fc44.x86_64.rpm
```

Or update from inside the app once installed (Settings → UPDATES).
Windows: download `Connective-6.0.8-windows-x64-setup.exe` from the release.

## Known limitations

- Android remains a prototype with no signed release APK published with releases
- Routing changes take effect on the next reconnect
