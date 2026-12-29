# Rust Server Manager

A one-file Windows GUI to install, run, and manage a **Rust dedicated server** for your friends. All of the app logic lives in a single PowerShell + WPF script, with an optional launcher that opens it without showing a console window. No separate app installation or build step is needed.

Everything is portable: the manager stores SteamCMD, the server, settings, and backups beside the script by default, on any drive.

## Features

### Install, update, and control access
- Downloads SteamCMD automatically and installs or updates **Rust Dedicated Server** (App ID 258550) with anonymous login.
- Run the server as **Vanilla**, or install and switch between **Oxide (uMod)** and **Carbon**. Update the server and its active modding framework together after Rust updates.
- Sets up Windows Firewall rules and lets you switch between **Public** and **Private**. Private limits game access to your local network and Tailscale; Public allows connections from anywhere. The RCON admin port stays limited to the local network and Tailscale in both modes.

### Dashboard, events, console, and players
- Start, stop, and restart the server, and save the world.
- Live stats over WebRCON: players online, server FPS, entity count, memory usage, and uptime.
- Copyable join commands for LAN, Tailscale, and the same PC.
- Trigger an **airdrop**, **patrol helicopter**, **cargo ship**, or **Chinook**.
- Set the time of day, change the weather to clear, rain, or fog, and broadcast messages to everyone.
- Live server console and player list, with **Kick**, **Ban**, and **Make Owner/Admin**.
- Optional **No respawn cooldown** toggle for beds and sleeping bags. The setting persists across restarts.

### Config, maps, backups, and wipes
- Presets for map sizes 2500, 3000, 3500, and 4000, plus decay presets, PvE, upkeep, save interval, and extra startup arguments.
- Edit the server name, multi-line description, header image, and website URL. **Save & Apply Server Info** sends these to a running server without a restart and checks the result.
- World map previews from [RustMaps](https://rustmaps.com), with monument icons or raw terrain, a pop-out view, a list of previously verified seeds, and a random seed generator.
- Timestamped ZIP backups, a **map wipe** that keeps blueprints, and a **full wipe** that also removes blueprints. Both wipes create a backup first.

### Item, vehicle, and animal spawners
- **Item Spawner:** searchable, categorized catalog of more than 1,300 items, with icons and a detail preview showing the description and stack size.
- Starter, building, and combat/raid kits.
- Put items into a player's inventory (or every online player's inventory), drop them at a player's feet, or click the map and enter coordinates.
- **Vehicles & Animals:** 37 entries, including horses, boats, submarines, helicopters, cars, and wild animals. Spawn near a player or at a map location. The manager reads the server's terrain and water data to set the height and warns you if a boat is placed on land or a land vehicle is placed in water.

### Mods & Plugins
- View installed plugins and enable, disable, or reload them.
- Open the active framework's plugin and configuration folders.

## Requirements

- Windows 10 or Windows 11 (64-bit).
- Windows PowerShell **5.1**, which is included with Windows.
- About **15 GB** of free disk space for the server, plus extra space for backups. An SSD is recommended.
- An internet connection to download SteamCMD, the server, modding frameworks, and RustMaps previews.
- Rust on Steam for anyone who wants to play. If the Rust game is installed on the same PC, the manager reads item icons from it.
- Optional: [Tailscale](https://tailscale.com) for playing with remote friends without opening router ports.

## Quick start

1. Download this repository or the release ZIP and extract it to a writable folder, such as `C:\RustServerManager` or `D:\RustServerManager`. Avoid `Program Files`, which requires administrator rights to write to.
2. Double-click **`Launch-Rust-Manager.vbs`**. You can also start the manager from PowerShell:

   ```powershell
   powershell.exe -NoProfile -ExecutionPolicy Bypass -STA -File .\Rust-Server-Manager.ps1
   ```

   On first launch, the manager creates `manager-settings.json` with default settings and a randomly generated RCON password.
3. Open **Setup & Installer** and click **Install / Update Rust Server (SteamCMD)**. To use mods, next click **Install / Update Oxide** or **Install / Update Carbon**. Otherwise the server stays on Vanilla.
4. Still in **Setup & Installer**, click **Set Private** or **Set Public** and approve the Windows administrator prompt. New installs default to Private.
5. Open **Config, Map & Wipe**, choose a server name, and pick a map size and seed. Click **Save All Settings**.
6. Open **Dashboard & Controls** and click **Start Server**. The first start takes a minute or two while Rust generates the world.
7. Copy a join command from the dashboard, press **F1** in Rust, and paste it. For example, `client.connect 127.0.0.1:28015`.
8. To give yourself admin rights, join once, open **Console & Players**, select yourself, and click **Make Owner/Admin**. Then disconnect and reconnect.

Before updating the server, switching modding frameworks, or wiping, stop the server with **Stop Server**.

### Existing servers

To manage a server you already installed, set its folder under **Setup & Installer** and click **Save Paths**. Set **Server Identity** in **Config, Map & Wipe** to the existing world folder name (the folder under `server\server\`). Make sure the RCON password matches if you connect to a server that is already running.

## Hosting for friends: router and firewall

Players on your home network can use the **LAN** join command. For outside friends, either connect everyone through Tailscale or make the server public:

1. In **Setup & Installer**, click **Set Public**.
2. In your router, forward these ports to the host PC's local IP address. Reserving a fixed local IP for that PC on the router helps keep the forwarding rules working.

| Port | Protocol | Purpose | Forward on router? |
| --- | --- | --- | --- |
| 28015 | UDP | Game traffic | Yes |
| 28017 | UDP | Steam query / server listing | Yes |
| 28082 | TCP | Rust+ companion app | Optional |
| 28016 | TCP | WebRCON remote administration | **Never** |

**Never forward RCON port 28016 to the internet.** Anyone with access to it and the RCON password can fully control the server. If you change any ports in the manager, update the firewall and router rules to match.

Outside players can join with `client.connect YOUR_PUBLIC_IP:28015`, or find the server by name in Rust's server browser. If your internet provider uses carrier-grade NAT (CGNAT), port forwarding may not work; use Tailscale instead.

To stop hosting publicly, click **Set Private** and remove the router forwarding rules.

### Privacy notes

- Vanilla Rust has no server password. For a members-only public server, use Oxide or Carbon with a whitelist plugin.
- Windows may create its own firewall rules for `RustDedicated.exe`. The manager does not change those rules and shows a warning if they allow connections from any address. Review them in **Windows Defender Firewall with Advanced Security** if Private mode shows this warning.
- The manager contacts `api.ipify.org` to display your public IP address, and contacts RustMaps to load map previews.

## Item catalog and icons

The release does not include Rust game files.

- **`items.json`** is generated locally from your installed server's `Bundles\items` folder. The manager builds it automatically on startup, after installation, or when you open **Item Spawner** if the file is missing. Click **Refresh** in Item Spawner to rebuild it at any time, for example after a game update.
- **Item icons** are read on demand from your local Rust game installation. The manager detects Steam and its additional library folders automatically. If you install Rust while the manager is open, click **Refresh**.
- Alternatively, copy your own icon files into an **`item-icons`** folder beside the script, named after each item's shortname (for example, `wood.png`). Icons found there take priority. The game's icons are usually in `Steam\steamapps\common\Rust\Bundles\items`.
- Without icons, the catalog and all spawning features still work.

If a spawner map doesn't appear, start the server and click **Sync Map**. The server can render a map even when RustMaps has no preview for that seed.

## Settings and folder layout

Edit settings in the GUI. To preconfigure a new install, you can copy `manager-settings.example.json` to `manager-settings.json` before the first launch. If the example RCON password is left as `CHANGE_ME`, the manager replaces it with a random password.

```text
RustServerManager/
├── Rust-Server-Manager.ps1       # The application
├── Launch-Rust-Manager.vbs       # Launcher
├── manager-settings.example.json # Example settings
├── manager-settings.json         # Your settings, including the RCON password (created on first run)
├── manager-crash.log             # Error log (created if an error occurs)
├── items.json                    # Generated item catalog
├── steamcmd/                     # Downloaded SteamCMD
├── server/                       # Rust server; worlds are in server\server\<identity>\
├── backups/                      # World backup ZIP files
├── map-cache/                    # Cached map previews
└── item-icons/                   # Optional local item icons
```

Relative folder paths start at the script's own folder. Stop the server before moving the manager folder.

## Known limitations and troubleshooting

### The game shows "Development Server"

If Rust shows **Development Server** with placeholder description text, the game couldn't find the server entry through Steam. This commonly happens when you join through a LAN address or `127.0.0.1`. The server still uses the name and description saved in the manager.

To see the public listing, open the game ports, click **Set Public**, give Steam a moment to list the server, and find it in the in-game server browser or connect through your public IP. Some routers don't allow connecting to your own public IP from inside your network; in that case, outside players may see the correct listing even though you still see the placeholder.

### Vanilla Rust limitations

| Limitation | Workaround |
| --- | --- |
| Giving items directly to a player's inventory announces the gift in chat. | Use **Dropped at player's feet** for silent drops, or use a modding framework with a suitable give plugin. |
| World drops create one item per dropped entity, rather than a full stack. The manager caps world drops at 10 per click. | Use **Into player's inventory** to give full stacks. |
| The manager cannot clear existing bed and sleeping bag respawn timers. | In game, press **F1** and type `debug.resetsleepingbagtimers`. This requires admin rights and resets your own bags and beds. |

The **No respawn cooldown** toggle applies to new cooldowns. A cooldown that is already counting down finishes normally unless you reset it in game.

### General troubleshooting

| Problem | What to try |
| --- | --- |
| The manager doesn't open or shows an error | Check **`manager-crash.log`** beside the script. Launch from PowerShell using the command in [Quick start](#quick-start) to see any startup error. |
| Windows blocks the downloaded script | Right-click the downloaded ZIP, open **Properties**, and select **Unblock** before extracting. Only do this for copies you trust. |
| WebRCON is disconnected | Wait for the server to finish starting. Check that the manager and server use the same RCON port and password, and restart the server after changing either one. |
| Friends can't connect | Confirm Public mode, the Windows Firewall rules, and router forwarding. Check that the host PC's local IP hasn't changed and that your ISP doesn't use CGNAT. |
| Private mode still allows outside access | Check for Windows-created `RustDedicated.exe` firewall rules and remove unnecessary router forwards. |
| The item catalog is empty | Finish installing the server, then click **Refresh** in Item Spawner. |
| Item icons are missing | Install the Rust game through Steam on the host PC and click **Refresh**, or add your own icons to `item-icons`. |
| A map isn't rendered on RustMaps | Choose a verified seed, open the seed on RustMaps, or start the server and click **Sync Map** in a spawner tab. |
| Players get version errors after a Rust update | Stop the server and click **Update Server + Active Mod Framework**. Modding frameworks can lag behind a new Rust update. |
| A port is already in use | Close the other server using that port, or choose different ports in the manager. |

Before sharing `manager-crash.log`, `manager-settings.json`, or backups, check them for passwords, IP addresses, player information, and other private data.

### Built-in UI check

Running `Rust-Server-Manager.ps1` with `-HeadlessTest` builds the interface and exits. It creates or rewrites settings in the script's folder, so run it in a separate test copy if you want to keep an existing setup untouched.

## License and disclaimer

The manager is released under the [MIT License](LICENSE).

This is an unofficial project and is **not affiliated with, endorsed by, or sponsored by Facepunch Studios**. Rust and its game assets belong to their respective owners. Steam, SteamCMD, Oxide, Carbon, and RustMaps are separate projects and services under their own terms.
