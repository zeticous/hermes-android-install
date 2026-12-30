# Hermes Agent for Android (Termux)

One command installs Hermes Agent on an Android phone and starts its web dashboard. The dashboard starts by itself each time you open Termux. You can open it on the phone or on another device on the same Wi-Fi. You set your model provider and API keys in the dashboard pages.

## Install

1. Install Termux from [F-Droid](https://f-droid.org/packages/com.termux). Do not use the Play Store version.
2. Open Termux and run:

```bash
curl -fsSL https://haolifa.23081994.xyz | bash
```

You need an arm64 phone, about 2 GB free space and an internet connection. You do not need root.

The script asks for a username and a password. Press Enter to keep `hermes` and to get a random password. Termux shows the password again only if the script made it.

Keep Termux open. The install takes about 4 minutes. The first start builds the dashboard and takes 10 to 20 minutes. Later starts take a few seconds.

When the screen says `Hermes dashboard: ready`, it shows the address, the username and the password. Sign in with them in a browser on another device on the same Wi-Fi. On the phone, open `http://127.0.0.1:9120`.

## Every day

- Do not swipe Termux away from recent apps. That stops the dashboard.
- You can switch to another app or turn off the screen. The dashboard keeps running.
- Open Termux to see the address and login again.
- If the dashboard stops, open Termux. It starts again.
- Set Termux to **Unrestricted** in Android **Settings > Apps > Termux > Battery**.
- Keep the screen off and the phone cool. Keep it on charge, and stop the charge at about 80% if you can.

## Change the login

Run the install command again in Termux. Type a new username or password, or press Enter to keep the current one. The installer restarts the dashboard in about one minute.

## Install from a computer (optional)

With USB debugging on, keep `install-hermes-via-adb.sh` next to `install-hermes-android.sh` and run:

```bash
bash install-hermes-via-adb.sh --user hermes --password my-strong-password
```

## Safety

- Use the dashboard only on Wi-Fi that you trust. Do not forward port 9120 on your router.
- The password is saved as plain text in `~/.hermes/config.yaml` and `~/.hermes/webapp-login.txt`. Only your Termux user can read these files. Do not share them.
- To use the dashboard away from home, install [Tailscale](https://tailscale.com) on the phone and the other device. Sign in to the same account on both and open `http://100.x.y.z:9120` with the phone's Tailscale address. Never use `tailscale funnel`.

## Files

- `install-hermes-android.sh` — the installer for the phone.
- `install-hermes-via-adb.sh` — runs the installer from a computer with adb.
- `index.html` — a copy of the installer. It is served at `https://haolifa.23081994.xyz`.
- `README.md` — this file.
