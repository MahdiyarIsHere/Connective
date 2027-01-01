# ![Connective](packaging/icons/ConnectiveBanner.png)

Connective is a VPN and proxy client for Linux, Windows and Android. Import
servers from your provider, compare their speeds and choose which apps and
domains use the VPN. If the connection drops, automatic reconnection retries
the server you selected.

This guide covers [Connective 6.2.1](docs/RELEASE_NOTES_v6.2.1.md) on `main`.

## Download and install

Open the [latest release](https://github.com/MahdiyarIsHere/Connective/releases/latest)
and find the file for your device under **Assets**.

| Platform | What to install |
| --- | --- |
| Fedora x86_64 | Download the RPM and run `sudo dnf install ./connective-*.x86_64.rpm` from the download folder. |
| Windows 10 (1809+) or 11, x64 | Run the installer ending in `windows-x64-setup.exe`. |
| Android 8.0 or later | Install the `arm64-v8a` APK for most phones, `x86_64` for 64-bit Intel or AMD devices, or `universal` for either. |

For desktop updates, open **Settings → Updates**. On Android, use the same APK
variant each time you update.

## Connect for the first time

On a fresh install, choose **In another VPN app** to find profiles, **Connective Link** to receive them from another device, or **Start fresh**. Android keeps other apps’ files private, so export profiles or copy share links from your old app first. You can also import later in **Settings → Link devices & import**.

To use Connective Link, join the same Wi-Fi on both devices. On the sending device, open **Settings → Link devices & import → Connective Link → Send**. Scan the QR code on Android or enter the one-time code on the receiving device. Approve the transfer on the sender, then review and merge the profiles on the receiver.

Open **Servers** on the dashboard. Choose a tab based on what your provider
sent you. Switching tabs keeps your current server and connection.

> **Upgrading from [v6.1.5](https://github.com/MahdiyarIsHere/Connective/releases/tag/v6.1.5)?**
> The two tabs and searchable settings are new in 6.2. In 6.1.5, right-click
> **+** on desktop and choose **Import server link** for a single server.
> On Android, use **+ → Paste from clipboard**.

### Subscriptions

Use **Subscriptions** for a URL that your provider updates over time.

- **Linux and Windows:** Click **+**, enter a name, paste the URL and click **Save**.
- **Android:** Tap **+ → Subscription URL**, paste the URL and tap **Import**.
  You can also choose **Scan QR code**.

### Manual Servers

Use **Manual Servers** for VLESS, VMess, Trojan or Shadowsocks links. Select
**+** in that tab and choose how to import:

- **Add from clipboard** imports the links you've already copied.
- **Write/paste manually** lets you review or edit the links before you select **Import**.

For a batch, put one link on each line. The import summary shows counts for
added servers, skipped duplicates and invalid links.

### Connect

For a system-wide VPN on desktop, first turn on **Routing → Enable TUN**.
Click or tap a server to connect and approve the administrator or Android VPN
prompt if it appears.

Search and batch tests apply to the current tab. A **Test failed** result still
lets you try connecting to that server.

## Settings

Search **Settings** in English or Persian, or browse by section. Use
**Reset section** to restore just that section's defaults.

| Section | What you can change |
| --- | --- |
| Connection | Set retry intervals and limits, health checks, timeouts and disconnect notifications. |
| Link devices & import | Transfer servers and subscriptions or import from another VPN app. |
| Per-app servers | Enable TUN and assign a server to each chosen app. Reconnect to apply. Android app identification requires Android 10 or later. |
| Server testing | Choose test URLs, download sizes, concurrent tests and separate cellular limits. Retest failed servers or test after a subscription refresh. |
| DNS & networking | Set local and remote DNS, use DoH or DoT, prefer IPv4 or IPv6, and adjust the TUN stack, MTU and LAN access. |
| Subscriptions | Schedule each feed, choose direct or VPN-only refresh, remove duplicates, and pin or reorder groups. |
| Mobile (Android) | Set launch and reboot behavior, trusted Wi-Fi exceptions, the Quick Settings tile and widget server. Pause the VPN for 5, 15, 30 or 60 minutes. |
| Advanced | Save configuration profiles, adjust logging and schedule encrypted backups. |

**Test apps & websites:** Under **Server testing**, enter a public URL or choose an app to see live HTTPS hostnames while connected with TUN. A text match verifies the requested HTTPS page. Check sign-in, calls and playback in the app itself.

**Trusted Wi-Fi:** Android needs precise location permission and Location
services to read the network name. If the name is unavailable, Connective
can't apply the exception and may still auto-connect.

**Scheduled backups** run while Connective is open and catch up at the next
launch. Connective keeps the seven most recent copies. Save your backup
password somewhere safe so you can restore an exported copy on another device.

## License and credits

Connective is licensed under the [Apache License 2.0](LICENSE). It uses
SagerNet's sing-box ([GPLv3](packaging/LICENSE.sing-box)) and country flags
from flag-icons (MIT). See the [third-party notices](docs/THIRD_PARTY_NOTICES.md)
for full credits.
