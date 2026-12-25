# Connective 6.1.5

## What's fixed

- Linux retries a transient “no route to host” error once during TUN setup, keeping the selected server and kill switch in place.
- Linux skips the administrator prompt for tunnel cleanup when the system has already removed the interface, including during logout and reboot.
- Quitting the desktop app stops connection verification immediately so cleanup can begin.
- Cancelling a desktop connection no longer records a failed attempt against the server. Cleanup failures still appear in Logs.
- Desktop Logs group repeated DNS and connection errors into summaries and keep the first example and fatal diagnostics visible.
- Desktop and Android update checks now use Connective’s new GitHub address directly.
- On Linux, `connective --version` and `connectived --version` print the version and exit without opening a window or reading your profile.
