<img src="docs/icon.png" width="96" alt="ClaudeCodexBar app icon">

# ClaudeCodexBar

Easy to use and simple Claude and Codex usage bar for macOS.

ClaudeCodexBar shows how much of your **weekly** Claude Code and Codex limits you've used, right in the menu bar, next to your Mac's CPU temperature and memory use. Click it to see your 5-hour session limit too. It refreshes every 5 minutes, warns you as you get close to a limit, and can keep your Mac awake with one click.

<img src="docs/menubar.png" width="266" alt="ClaudeCodexBar in the menu bar: the Claude logo with 42% and the OpenAI logo with 17%">

## Download

**[Download ClaudeCodexBar.dmg](https://github.com/raresmun/ClaudeCodexBar/releases/latest/download/ClaudeCodexBar.dmg)** (macOS 13 or later, Apple silicon and Intel)

## Install

1. Open the DMG and drag **ClaudeCodexBar** onto **Applications**.
2. Open ClaudeCodexBar. The first time, macOS says it can't verify the app, because the app isn't notarized by Apple. You only need to get past this once:
   - **macOS 15 or later:** click **Done**, go to **System Settings → Privacy & Security**, scroll down, click **Open Anyway** and confirm.
   - **macOS 13–14:** right-click the app and choose **Open**.
3. Look for the Claude and OpenAI logos in the menu bar, each with a percentage next to it, followed by the CPU temperature and the memory in use. The usage numbers appear within a few seconds.

If you don't see it, your menu bar is probably full. If your Mac has an arrow that reveals hidden menu bar items, click it, then hold ⌘ and drag ClaudeCodexBar to a visible spot. Otherwise it may be hidden behind the notch, so make room by removing other icons.

To start ClaudeCodexBar automatically when your Mac starts, click it in the menu bar and choose **Open at Login**.

## Requirements

- macOS 13 or later.
- The Claude Code (`claude`) and/or Codex (`codex`) command-line tools, installed and signed in:
  - Claude Code signed in with a Claude subscription, not an API key.
  - Codex signed in with ChatGPT, not an API key.
- ClaudeCodexBar looks for the tools in `~/.local/bin`, `/opt/homebrew/bin` and `/usr/local/bin`. If one isn't found, that side shows `–` and the menu says why.

## Using it

The menu bar shows the percentage of each weekly limit you've used. Click it for the details:

<img src="docs/dropdown.png" width="290" alt="The ClaudeCodexBar menu: a Claude card at 78% weekly with a 5-hour session at 23%, and a Codex card at 31% weekly, each with a countdown to its reset">

- a card for each tool with its logo, the weekly percentage and a countdown to the reset
- on the Claude card, the email of the account Claude desktop is on, when a `claude` login records that account (see [Two Claude accounts](#two-claude-accounts))
- a panel for the 5-hour session limit when the plan reports it
- a weekly limit for a single model, such as Fable, in its own panel when Claude reports one. The menu bar shows the overall weekly limit
- bars that go from green to yellow, orange and red as you get close to the limit
- Claude's number in Claude's orange in the menu bar, and either number in red from 90%
- a `?` after a number in the menu bar when it may be out of date, because the last check failed or the reading is over half an hour old
- a notification when a weekly or 5-hour limit passes 80% and 95%. macOS asks once whether to allow notifications, and you can change your answer in **System Settings → Notifications**
- a warning on the card if the last check failed. The bar clears the previous percentage when it has no reading for the active Desktop account
- a **Memory** card with how much memory is in use, the five apps using the most of it, and the CPU temperature
- **Refresh Now** (⌘R), **Keep Mac Awake**, **Show in Menu Bar**, **Open at Login** and **Quit** (⌘Q)

## Temperature and memory

After the two usage numbers, the menu bar shows two readings from the Mac itself, updated every 5 seconds:

- the temperature of the hottest CPU core, in °C
- the share of memory in use, next to a memory chip icon. It counts app memory, wired and compressed memory, and leaves out files the system only caches

The temperature turns red from 95° and the memory figure from 90%. The temperature needs a Mac with Apple silicon; on an Intel Mac only the memory figure appears.

Click the menu bar item for the **Memory** card. It lists the five apps using the most memory, with an app's helper processes counted toward the app. Processes that belong to macOS itself or to another user can't be read, so they aren't in the list.

To hide any of the four numbers, switch it off under **Show in Menu Bar**. With temperature and memory both hidden, ClaudeCodexBar only wakes up once a minute.

## Keep your Mac awake

Click **Keep Mac Awake** in the menu to turn it on or off. While it's on, your Mac doesn't go to sleep, the same as running `caffeinate -dimsu` in Terminal, and a small cup appears in the menu bar.

It's off whenever ClaudeCodexBar starts, and it stops by itself if ClaudeCodexBar quits. It keeps the screen on too, so it drains the battery faster when you're unplugged.

## How it works

There's no login and nothing to set up. ClaudeCodexBar doesn't use your passwords, tokens or API keys. Every 5 minutes it asks the `claude` and `codex` tools already on your Mac, and they answer using their own saved login. These are the same numbers you see with `/usage` in Claude Code and `/status` in Codex.

- **Claude:** starts `claude` in the background in its stream-JSON mode, sends a `get_usage` control request and reads `rate_limits.seven_day` (weekly) and `rate_limits.five_hour` (5-hour session).
- **Codex:** starts `codex app-server`, calls `account/rateLimits/read` and uses the limit that is 7 days (10,080 minutes) long and, when there is one, the 5-hour (300-minute) limit.

Both programs quit as soon as they've answered.

### Two Claude accounts

The Claude desktop app can be signed in to a different account than the `claude` tool. ClaudeCodexBar follows the account Claude desktop is on, so the number matches the usage view there and changes with it when you switch accounts.

- If `claude` has a login for that account, ClaudeCodexBar asks that login as described above. You get the 5-hour session, limits for single models and reset countdowns.
- Otherwise, the bar compares the account’s saved sidebar usage with its menu bar history. It shows the newer reading and its original measurement time. The sidebar can supply reset times and per-model limits even while Claude’s own menu bar history is paused. The **Checked** time at the bottom tells you when the bar last looked for updates.
- Without Claude desktop, it asks your normal `claude` login.

`claude` can keep one login per account, each in its own folder, and your normal login is the first. To add your other account, start `claude` once with a second folder and sign in there with `/login`:

```bash
CLAUDE_CONFIG_DIR=~/.claude-second claude
```

Any folder named `~/.claude-` followed by a name works. ClaudeCodexBar finds these logins by itself and runs `claude auth status` for each one to tell which account it is for. It doesn't go by the account named in `.claude.json`, which can be a different one than the login is for, likely written by Claude desktop's Code sessions.

The Claude card shows the email of the account Claude desktop is on. It takes it from a `.claude.json` that records exactly that account in that organization, and shows none rather than a guess. If the email is missing for one of your accounts, sign a `~/.claude-` folder in to that account as shown above.

## Privacy and resources

- **Uses no tokens.** A check is a status request, not a prompt. Claude Code reports $0 and zero tokens for it, and Codex never starts a conversation.
- **Sends nothing anywhere else.** ClaudeCodexBar makes no network connections itself. Only `claude` and `codex` contact Anthropic and OpenAI, as they do whenever you use them.
- **Reads local usage data.** Under `~/Library/Application Support/Claude`, the bar uses the active organization and account IDs in `config.json`, the samples in `plan-usage-history.json`, and the usage responses for that organization in `Cache/Cache_Data`. It computes the exact filenames from known usage URLs. It never searches through other cached pages or uses cookies. It also asks `claude auth status` which organization each Claude Code login is for, and reads the account, organization and email each login's `.claude.json` records, to show the Claude desktop account's email in the menu.
- **Reads the Mac's own readings.** The CPU temperature, the memory in use and, when you open the menu, the names and memory use of your running apps. None of it is stored or sent anywhere.
- **Leaves your setup alone.** The Claude check saves no session, doesn't start your hooks, plugins or MCP servers, and turns off Claude Code's update checks and telemetry for that run. Codex updates its own logs and caches, as it does every time it starts.
- **Light.** About 15 MB of memory until you first open the menu, and about 25 MB after that. Each usage check briefly runs `codex` (about 80 MB), `claude auth status` for each Claude Code login (a tenth of a second) and, unless the number comes from Claude desktop, `claude` (about 200 MB), usually for 1–3 seconds. Everything stops while the display is asleep.

## Build from source

You need Xcode or the Xcode Command Line Tools.

```bash
git clone https://github.com/raresmun/ClaudeCodexBar.git
cd ClaudeCodexBar
./build.sh
```

`build.sh` builds a universal app (Apple silicon and Intel, macOS 13 or later), installs it to `~/Applications`, starts it and creates `ClaudeCodexBar.dmg`. If ClaudeCodexBar was running and keeping your Mac awake, the new copy starts that way too. All the code is in one file, [`ClaudeCodexBar.swift`](ClaudeCodexBar.swift), and the two logos are in [`icons`](icons).

Run `./Tests/run.sh` to check Desktop account selection, cache decoding, freshness and fallback with synthetic data.

## Limitations

- It relies on a Claude Code control request that isn't a public API and on Codex's experimental app server. An update to either tool could break it. If that happens, the menu shows the error and keeps the last good number.
- If Claude Code can't reach Anthropic during a check (for example while you're offline), it answers with its last saved reading, up to an hour old, without reporting an error. The number catches up at the next check that gets through.
- Codex reports a 5-hour limit only on some plans and at some times. When it doesn't, the Codex card shows just the weekly limit.
- Without a matching CLI login, **Refresh Now** rereads the data Claude Desktop has saved. If a `?` appears, bring Claude Desktop forward and check its usage. Right-clicking Claude’s own menu bar icon also resumes its usage history. Then choose **Refresh Now** in ClaudeCodexBar.
- Claude Desktop can change its internal cache format or stop saving responses. The bar supports plain JSON, Brotli and, with the Homebrew `zstd` library installed, Zstandard. When an entry cannot be read, the bar can still use the desktop history for that organization. History has percentages only, so reset times and per-model limits may be unavailable.
- The CPU temperature comes from the Mac's sensor chip (SMC), whose sensor names aren't documented and differ between Macs. ClaudeCodexBar finds the CPU core sensors by their names when it starts. It was checked on one Mac with an M5 chip; on a Mac where it finds none, it leaves the temperature out.
- The app isn't notarized, so macOS asks you to approve it once (see [Install](#install)).

## License

MIT. See [LICENSE](LICENSE).

The Claude and OpenAI logos come from [Simple Icons](https://simpleicons.org) (CC0). Claude and its logo are trademarks of Anthropic; Codex, OpenAI and the OpenAI logo are trademarks of OpenAI. ClaudeCodexBar is not affiliated with or endorsed by either company.
