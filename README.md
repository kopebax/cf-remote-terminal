# CF Remote Terminal

[![License: MIT](https://img.shields.io/badge/license-MIT-blue)](LICENSE)
![Backend: Haskell](https://img.shields.io/badge/backend-Haskell-5e5086?logo=haskell&logoColor=white)
![Runs on Cloudflare's free plan](https://img.shields.io/badge/Cloudflare-free%20plan-f38020?logo=cloudflare&logoColor=white)

**A free, working terminal in your browser, through Cloudflare.** Open the tmux sessions of your own Linux computer from anywhere: no open ports, no VPN client and no server to rent.

![A tmux session open in the browser](docs/terminal.webp)

- **Sessions survive.** They live in tmux on your computer. Close the tab or lose the network, and everything keeps running.
- **The same session everywhere.** Start `tmux` at your desk and continue on a phone, or keep both open at once.
- **Manage tmux without shortcuts.** Create, rename, search, detach and close sessions. Switch windows with tabs, and split, zoom and close panes with buttons.
- **Made for phones too.** A row of extra keys gives you Esc, Tab, Ctrl, arrows and the tmux prefix.
- **Private.** Cloudflare Access signs you in, and the backend verifies the signature of that sign-in itself.

<details>
<summary>More screenshots</summary>

| | |
|---|---|
| ![Start page](docs/welcome.webp) | ![List of sessions](docs/sessions.webp) |
| ![Dark theme](docs/terminal-dark.webp) | ![On a phone](docs/phone.webp) |

</details>

## Quick start

You need a domain on Cloudflare, and x86_64 Linux with `tmux` and `cloudflared`. There is nothing to compile. Replace the `example.com` names with your own.

**In the Cloudflare dashboard:**

1. **Access:** create one self-hosted application for `console.example.com` and `terminal-api.example.com` that allows only you. Copy its AUD tag.
2. **Worker:** paste [`worker.js`](worker.js) into a new Worker, add the variable `BACKEND_URL` = `https://terminal-api.example.com` and the custom domain `console.example.com`.
3. **Tunnel:** create a tunnel, run the connector command it shows on your computer, and point `terminal-api.example.com` to `http://127.0.0.1:8787`.

**On your computer:**

```bash
curl -fsSL https://github.com/kopebax/cf-remote-terminal/releases/latest/download/cf-remote-terminal-linux-x86_64.tar.gz | tar xz
cd cf-remote-terminal
install -Dm755 cf-remote-terminal ~/.local/bin/cf-remote-terminal
install -Dm600 config.example.json ~/.config/cf-remote-terminal/config.json
install -Dm644 cf-remote-terminal.service ~/.config/systemd/user/cf-remote-terminal.service

nano ~/.config/cf-remote-terminal/config.json    # team domain, AUD tag, page address
~/.local/bin/cf-remote-terminal check
systemctl --user enable --now cf-remote-terminal
```

Open `https://console.example.com`, sign in and start a session. Each step is explained in [Setup in detail](#setup-in-detail).

## What it costs

Nothing beyond a domain. The project uses three Cloudflare services, each within its free plan:

| Service | Used for | Free plan |
|---|---|---|
| Workers | Serving the page | 100,000 requests a day; opening the page takes about five |
| Tunnel | Reaching your computer without open ports | Included |
| Zero Trust Access | Signing in | Up to 50 users |

You need a domain that uses Cloudflare's DNS. Terminal traffic does not pass through the Worker, so it does not use up its requests.

## How it works

```mermaid
flowchart LR
    B[Browser] -->|page| W["Worker<br>console.example.com"]
    B <-->|WebSocket| T["Tunnel<br>terminal-api.example.com"]
    T <--> H["Haskell backend<br>127.0.0.1:8787"]
    H <--> M["tmux sessions"]
```

Cloudflare Access protects both hostnames. The Worker is one file, `worker.js`, that contains the whole page. The backend is one Haskell program: for each browser tab it runs a normal tmux client in a pseudo-terminal and passes its input and output through.

## Setup in detail

You need a domain on Cloudflare, and Linux with systemd, `tmux`, `cloudflared` and `setsid` (part of util-linux). The ready-made program is for x86_64 with glibc 2.31 or newer (Debian 11, Ubuntu 20.04 and later) and libgmp, which nearly every distribution installs by default; on other machines [build it](#development).

The examples use `console.example.com` for the page and `terminal-api.example.com` for the backend.

### 1. Protect both hostnames with Access

In the Cloudflare Zero Trust dashboard, create **one** self-hosted Access application that covers both hostnames, with a policy that allows only you. Do this first, so that nothing is ever reachable without signing in.

Note the application's **AUD tag** and your **team domain**, such as `myteam.cloudflareaccess.com`.

### 2. Deploy the Worker

Create a Worker in **Workers & Pages**, choose **Edit code**, replace everything with the contents of [`worker.js`](worker.js) and deploy. Then add `console.example.com` as its custom domain.

Optionally, in the Worker's settings, add a plain-text variable `BACKEND_URL` with the value `https://terminal-api.example.com`. The page then connects by itself on every device.

### 3. Create the Tunnel

Create a Cloudflare Tunnel, install its connector on your computer with the command the dashboard shows, and add a public hostname:

| Hostname | Service |
|---|---|
| `terminal-api.example.com` | `http://127.0.0.1:8787` |

### 4. Install the backend

```bash
curl -fsSL https://github.com/kopebax/cf-remote-terminal/releases/latest/download/cf-remote-terminal-linux-x86_64.tar.gz | tar xz
cd cf-remote-terminal
install -Dm755 cf-remote-terminal ~/.local/bin/cf-remote-terminal
install -Dm600 config.example.json ~/.config/cf-remote-terminal/config.json
install -Dm644 cf-remote-terminal.service ~/.config/systemd/user/cf-remote-terminal.service
```

Edit `~/.config/cf-remote-terminal/config.json`, then check it. This also confirms that tmux is installed and that the Access signing keys can be downloaded:

```bash
~/.local/bin/cf-remote-terminal check
```

Run it as a service of your user:

```bash
systemctl --user enable --now cf-remote-terminal
loginctl enable-linger    # keep it running while you are logged out
```

To update later, download the new release, replace only the program and restart the service. If the release changes `worker.js`, paste it into the Worker again.

### 5. Connect

Open `https://console.example.com`. If you set `BACKEND_URL`, the page connects right away. Otherwise enter `https://terminal-api.example.com` and select **Connect**; the browser remembers the address and connects by itself next time.

## Configuration

| Key | Default | Meaning |
|---|---|---|
| `accessTeamDomain` | required | Your Access team domain |
| `accessAudience` | required | AUD tag of the Access application |
| `allowedOrigins` | required | Addresses of the page, such as `["https://console.example.com"]` |
| `directory` | `~` | Where new sessions start |
| `command` | your shell | What new sessions run |
| `mouse` | `true` | Turn on tmux mouse mode in sessions created from the browser, so that the wheel scrolls |
| `port` | `8787` | Local port, always on `127.0.0.1` |

## Using it

- **Detach** leaves the session running. **Close** (the cross in the list) ends it and everything in it.
- The tabs above the terminal are tmux windows. Select the active one to rename it. The buttons on the right split the pane, move to the next one, zoom it and close it. New windows and panes start in the same directory.
- The **full screen** button next to Detach leaves only the terminal, edge to edge. The browser remembers the choice.
- The green dot marks sessions that are open somewhere.
- Sessions started outside the browser keep your own tmux settings. If the wheel does not scroll in them, add `set -g mouse on` to `~/.tmux.conf`.
- With mouse mode on, hold Shift (Option on a Mac) to select text in the browser.
- When a session is open on two screens of different sizes, tmux fits it to the one used last.

## Security

Whoever your Access policy lets in can run anything your Linux user can. Keep the policy narrow and require a second factor.

- The backend listens on `127.0.0.1` only. Do not publish its port in any other way.
- Every request needs a valid Access token. The backend checks its RS256 signature against your team's keys, and its issuer, audience and expiry.
- WebSocket connections are accepted only from `allowedOrigins`.
- An open connection is not cut when the Access session expires. Restart the backend to drop all connections; the sessions keep running.
- xterm.js is loaded from jsDelivr with pinned versions and integrity hashes.

## Troubleshooting

**The page says the backend did not accept the connection.** Open `https://terminal-api.example.com` in a new tab. It should ask you to sign in and then say that you are signed in.

- Cloudflare shows error 502 or 1033: the backend or `cloudflared` is not running.
- "Cloudflare Access sign-in required": the hostname is not covered by the Access application, or `accessTeamDomain` or `accessAudience` is wrong. The reason is in `journalctl --user -u cf-remote-terminal`.
- You are signed in but the page still cannot connect: `allowedOrigins` does not match the address of the page exactly.

**Sessions from my desktop are missing.** The backend uses the default tmux socket of the user it runs as. Sessions of other users, or started with `tmux -L` or `-S`, are not listed.

## Development

Building needs GHC 9.6 and Cabal; [GHCup](https://www.haskell.org/ghcup/) installs both. To build and install from source:

```bash
git clone https://github.com/kopebax/cf-remote-terminal.git
cd cf-remote-terminal
cabal update
cabal install exe:cf-remote-terminal --installdir="$HOME/.local/bin" --install-method=copy --overwrite-policy=always
```

The page is in `frontend/`. After changing it, rebuild `worker.js`; a test checks that the two match. The tests need tmux and use a separate tmux server.

```bash
cabal run cf-remote-terminal -- bundle
cabal test
```

`scripts/build-release.sh` builds the release archive in Docker.

## License

[MIT](LICENSE). The page includes the DM Sans font under the [SIL Open Font License](frontend/dm-sans-LICENSE.txt).
