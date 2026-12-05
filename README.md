<p align="center">
  <img src="docs/assets/banner.png" alt="Kairos — the opportune moment, in your chat" width="100%">
</p>

<h1 align="center">Kairos</h1>

<p align="center">
  <b>The opportune moment, in your chat.</b><br>
  A self-hosted <b>Twitch chat bot</b> written in <b>Nim</b> — economy, mini-games, an LLM-run quest system, stocks and trophies.
</p>

<p align="center">
  <a href="https://dilidin2.github.io/kairos/">🌐 Website &amp; command reference</a>
  ·
  <a href="https://github.com/dilidin2/kairos">GitHub</a>
</p>

---

Kairos is a single Nim binary. Clone it, drop in your Twitch client ID, run it, and it joins your chat. No cloud, no account, no subscription — it lives on your machine and only talks to the Twitch API.

It's built as a **plugin** system: each feature is a small folder you can keep, drop, or extend. What ships in the box is a full set of systems that already play well together:

| System | What it does |
| --- | --- |
| 🪙 **Economy** | A per-viewer coin balance. Earn, spend, and pay each other out. |
| 🎰 **Games** | 8-ball, slots, coin flips and betting — small gambles with small stakes. |
| 🧭 **Quests** | An LLM directs live quests to opt-in viewers, written in character. |
| 📈 **Stocks** | A virtual market with prices, trends and portfolios you can trade in chat. |
| 🏆 **Trophies** | One-time unlocks and streaks, so coming back feels like progress. |
| 🎭 **Fun** | Roasts, jokes, truths and dares — quick, spicy chat energy. |
| ❓ **Quiz** | Trivia rounds the whole chat can answer together. |
| 💬 **Quotes** | Fill-in-the-blank phrase games and races to complete the line. |
| 🌫️ **Vanish** | Let a moderator sweep a user's messages off the live, dramatically. |

See the [website](https://dilidin2.github.io/kairos/) for the full command reference.

## Requirements

- Nim >= 2.0.0
- `ws` (installed via nimble)
- *(optional)* any OpenAI-compatible LLM server for the quest system

## Installation

```bash
nimble install
```

> **Note:** `nimble install` does not run code-generation steps (Nimble 2.x has no pre-build hooks). It needs `generated/plugins_agg.nim` to exist, which is created by `nimble build` (see below). On a fresh clone, or after adding/removing plugins, run `nimble build` first.

## Configuration

Kairos follows the **XDG Base Directory** spec (`XDG_*_HOME` overrides respected):

| Path | Contents |
| --- | --- |
| `~/.config/kairos/` | `bot_config.json`, `messages.json`, `plugins/<name>/` (per-plugin JSON files) |
| `~/.local/share/kairos/` | OAuth tokens, trophies, attempts, plugin state |
| `~/.local/state/kairos/` | daily log files |

On first run, the `.example` templates shipped in the repo (`config/` and `commands/<plugin>/`) are copied to the matching files under `~/.config/kairos/` — edit those. The token files (`bot_token.json`, `broadcaster_token.json` under `~/.local/share/kairos/`) are created automatically after Twitch OAuth. The per-plugin `config.json` files have the "enabled" key on true by default; set it to false to disable a plugin.

Set the `TwitchClientId` in `src/kairosbot/config/config.nim` if you plan on forking and using your client id.

To enable the LLM-driven quest system, point the `llm_server` config block at any OpenAI-compatible endpoint (`base_url`, `model`, `api_key`) and set `quest_system.enabled` to `true`.

## Usage

**First run (broadcaster authentication):**
```bash
./kairos
```

**Run with a dedicated bot account (log off twitch from your broadcaster account and log in with a secondary account to let it chat instead of your main account):**
```bash
./kairos --bot
```

## Build

```bash
nimble build
```

This generates `generated/plugins_agg.nim` (from `commands/*/main.nim`) and then compiles in release mode.

**After adding/removing every plugin you need to build again** (and re-run `nimble install` if the bot is installed).

## Test

```bash
nimble test
```

## License

MIT
