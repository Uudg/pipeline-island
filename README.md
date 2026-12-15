# Pipeline Island

GitLab CI pipelines, live in the macOS notch.

![Pipeline Island in the notch](docs/media/demo-notch.gif)

The island shows up when a pipeline starts, tracks it stage by stage, and
disappears when it's done. Hover for the full breakdown, click to open the run
in GitLab.

On a display without a notch it sits under the menu bar instead, as a pill:

![Pipeline Island on an external display](docs/media/demo.gif)

macOS 14+, Swift 6, no third-party dependencies.

## Install

```bash
brew install --cask Uudg/tap/pipeline-island
```

Or from source:

```bash
git clone https://github.com/Uudg/pipeline-island
cd pipeline-island
make signing-identity   # once, stops repeated keychain prompts (not with sudo)
make app
open .build/debug/PipelineIsland.app
```

Both routes build locally with Swift 6. Install the Command Line Tools with
`xcode-select --install` or use Xcode. On Macs where the macOS 27 Command
Line Tools lack the SwiftUI macro plugin, the Makefile selects the installed
macOS 26 SDK when available. If neither is usable, select a full Xcode installation.

## Connect to GitLab

1. Open Settings from the menu bar. On first launch the app opens it for you.
2. Enter **API Host** first. Use `https://gitlab.com` or your server's HTTPS
   origin, including its port if needed. Leave **Web Host** blank unless your
   browser uses a separate address. Omit paths, queries and fragments.
3. Choose **Create token…**, grant `read_api`, paste the token, then select
   **Verify and Save**. The app keeps monitoring the previous account until
   the new server accepts the token.

Each API origin has its own Keychain entry. To switch back, enter the server
and choose **Use Saved Token**. Changing API Host clears any pasted token
and Web Host draft. Switching accounts clears the project and author filters.

**Upgrading from an older build?** Earlier tokens have no server information.
Check API Host, then choose **Old token → Import old token…** and confirm the
server. This verifies the credential, stores it for that server and removes
the old entries. Use **Delete old token…** to discard unassigned credentials.
**Remove token…** removes the current server's credential only.

There's no binary to download, and that's deliberate. Signing an app for
distribution needs a paid Apple Developer ID, and without one a downloaded build
just gets blocked by Gatekeeper with "is damaged and can't be opened".
Something you compiled yourself is never quarantined, so the problem doesn't
arise.

## Updating

```bash
brew upgrade --cask pipeline-island
```

The app checks GitHub once a day and puts an "Update available" entry in the
menu when there's a newer release. It never downloads or installs anything
itself — Homebrew does that.

## Settings

**Which projects** lets you watch all memberships, your namespace, selected
organizations and their subgroups, or individual projects. Search by path
and check the projects you want. An empty selection hides all runs.

Hover to see stages and jobs. Scroll through long lists and click a run to
open it. The menu bar also lists every active or recently finished run.

**Whose runs** — everyone's, or only pipelines you triggered. Being in a
company's GitLab group doesn't mean you want every colleague's push in your
menu bar.

**Which display** — the options are labelled with your actual monitors.

**Haptics** — a tap when something starts, passes, or fails. Needs a Force Touch
trackpad.

**Launch at login** — registers with macOS via `SMAppService`. It shows up in
System Settings → General → Login Items, and turning it off there wins: the
app reads the system state rather than its own preference.

## Development

```bash
make run          # build and launch
make test         # offline Swift Testing suite
make demo         # fake pipelines: no network, no keychain, no CI minutes
make demo-notch   # same, with a simulated notch (useful lid-closed)
make spikes-offline  # geometry checks without GitLab
make spikes       # live checks with explicit host and token, see docs/spikes.md
```

`make demo` exists because a real pipeline takes ~100 seconds and burns CI
minutes. The demo loops a passing run, a failing run, and three at once, so any
visual state is a few seconds away.

`spike/` holds small standalone programs that check assumptions against the real
API. They're there because a few obvious-looking designs turned out to be wrong
— querying pipelines through merge requests misses anything triggered by a push,
"my projects" isn't the same as "projects without a group", and the island was
sitting 425pt off-centre on a MacBook. Each spike now guards one of those.

To inspect the release build with synthetic data, run `make CONFIG=release app`.
The executable inside the app supports `--verify-ui`, `--snapshot-settings`,
`--snapshot-busy`, `--snapshot-fail` and `--snapshot-notch`. Pass an output PNG
path after each snapshot option. The plain `--snapshot` command uses live data.

For a release, update both bundle version fields in `Resources/Info.plist`.
On a clean main branch, run `./scripts/release.sh --check 1.0.1` with the
intended version. Publishing requires the checked commit to be on origin/main.
The release script without `--check` pushes a tag and updates the Homebrew tap.

More detail in [`docs/`](docs/).

## Licence

MIT
