# CO2 Bar

A macOS menu bar app that shows the current CO₂ level from a Honeycomb board, e.g. **● 1024 ppm**.

It shows each new reading within a few seconds of it reaching Honeycomb.

- **Green:** below 750 ppm.
- **Amber:** 750 to 1000 ppm.
- **Red:** above 1000 ppm. Open a window.
- **Grey:** the newest reading is more than 5 minutes old.

## Requirements

- macOS 13 or later.
- A Honeycomb account that can see a board with a CO₂ query. For example, a board name like "CO2 (ppm)" with a query on a column like `co2_ppm`.
- The link to that board. Ask your team for it. The app keeps it in your Keychain, not in this repo.
- The Xcode Command Line Tools (`swiftc`). The app is built on your Mac, so you need no Apple developer account and get no Gatekeeper warnings.

## Install with an agent

Replace `<BOARD_URL>` with the link to your Honeycomb board. Then give the prompt to Claude Code or another coding agent:

```text
Install the CO2 Bar menu bar app from https://github.com/zunkelty/co2bar on this Mac. Use this Honeycomb board: <BOARD_URL>

1. If ~/co2bar exists, run `git -C ~/co2bar pull`. If not, run `git clone https://github.com/zunkelty/co2bar.git ~/co2bar`.
2. Run `~/co2bar/build.sh install "<BOARD_URL>"`. This builds the app, copies it to ~/Applications/CO2Bar.app, saves the board in the Keychain and starts the app.
3. Tell me that a Honeycomb sign-in tab opens in my browser and that I must approve it. Wait until `security find-generic-password -s com.github.zunkelty.co2bar -a honeycomb-mcp` succeeds. That means the sign-in is done.
4. Tell me to check that the menu bar shows a CO₂ value in ppm. Tell me to click it and turn on "Launch at Login".

If a step fails, show me the error and stop.
```

## Install by hand

```sh
git clone https://github.com/zunkelty/co2bar.git ~/co2bar
~/co2bar/build.sh install "<BOARD_URL>"
```

1. If you leave out the board link, paste it in the window that opens, and click **Save**.
2. Approve the Honeycomb sign-in in your browser.
3. Click the value in the menu bar and turn on **Launch at Login**.

To update, run `git -C ~/co2bar pull && ~/co2bar/build.sh install`. After an update, macOS can ask once if CO2 Bar can use its Keychain items. Click **Always Allow**.

To use a different board, click **Change Board…** in the menu, or run `~/co2bar/build.sh install "<BOARD_URL>"` again.

## Slack status (optional)

CO2 Bar can update your Slack status with the live reading across the three tiers:

- **Below 750 ppm:** 🌿 `CO₂ <ppm> ppm`
- **750 to 1000 ppm:** 🫠 `CO₂ <ppm> ppm`
- **Above 1000 ppm:** 💀 `CO₂ <ppm> ppm`

Statuses expire automatically after 15 minutes (refreshed while readings are fresh), and any custom or calendar status you already have set is left untouched.

To set it up:

1. Open [api.slack.com/apps](https://api.slack.com/apps) → **Create New App** → **From a manifest**, pick your workspace, and paste:
   ```yaml
   display_information:
     name: CO2 Bar
   oauth_config:
     scopes:
       user:
         - users.profile:read
         - users.profile:write
   settings:
     org_deploy_enabled: false
     socket_mode_enabled: false
     token_rotation_enabled: false
   ```
2. Click **Install to Workspace** and copy the **User OAuth Token** (`xoxp-…`).
3. Click CO2 Bar in the menu bar → **Connect Slack…** and paste the token. It is stored in your Keychain. Use **Sync Slack Status** in the menu to pause or resume anytime.

## Uninstall

1. In the menu, turn off **Launch at Login** and click **Sign Out of Honeycomb**.
2. Quit the app.
3. Run these commands:

```sh
security delete-generic-password -s com.github.zunkelty.co2bar -a board
rm -rf ~/Applications/CO2Bar.app ~/co2bar
```

## How it works

1. The board link gives the Honeycomb region, environment and board ID.
2. The app signs in to the Honeycomb MCP server for that region (`mcp.honeycomb.io` or `mcp.eu1.honeycomb.io`) with OAuth in your browser. It does not need an API key.
3. It finds the first query on the board with "CO2" in its name, and gets the dataset and the CO₂ column from that query.
4. It uses the `run_query` tool to get that column's values from the last 10 minutes, and it shows the newest one. From the gaps between readings it knows when the next one is due. It then polls every 3 seconds until the new reading arrives, for at most 25 seconds, and every 15 seconds after that.

The app saves the board link, the sign-in token, the dataset and the column in your Keychain.
