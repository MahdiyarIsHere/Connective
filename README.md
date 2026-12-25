# ![Connective](packaging/icons/ConnectiveBanner.png)

Connective is a VPN and proxy client for Linux, Windows and Android. You can
compare server speeds and choose which apps and domains use the VPN.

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

Get a subscription URL or server link from your provider. On Android, you can
also use a QR code.

### Linux and Windows

Find **Servers** on the dashboard.

- For a subscription, click **+**, enter a name, paste the URL and click **Save**.
- For a single server, right-click **+**, choose **Import server link** and paste the link.

For a system-wide VPN, turn on **Enable TUN** in **Routing**. Click a server to
connect and approve the administrator prompt if it appears.

### Android

Copy your link, tap **+** and choose **Paste from clipboard**. For a QR code,
tap **+** and choose **Scan QR code**.

Tap a server to connect and approve the Android VPN request when prompted.

## License and credits

Connective is licensed under the [Apache License 2.0](LICENSE). It uses
SagerNet's sing-box ([GPLv3](packaging/LICENSE.sing-box)) and country flags
from flag-icons (MIT). See the [third-party notices](docs/THIRD_PARTY_NOTICES.md)
for full credits.
