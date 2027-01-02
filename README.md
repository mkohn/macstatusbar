# macstatusbar

A small macOS menu bar app that shows CPU, GPU and memory use, plus your open GitHub pull requests and what GitHub Actions is running. The app itself is called **GPU Monitor**.

## Features

- **Menu bar:** live CPU, GPU and memory percentages and your open pull request count. You can hide any of them.
- **Dropdown:** a two-minute chart for each metric, updated every 2 seconds while it's open. CPU and GPU turn red at 80% or more. Memory follows macOS memory pressure instead: orange when it's elevated and red when it's critical.
- **Pull requests:** open ones in the repos you choose to watch, split into those waiting for your review, yours and other people's, with check, review and merge conflict status. Yours also say when they're ready to merge. Until you watch a repo, it shows yours and your review requests from every repo. The list refreshes every 2 minutes, and clicking a pull request opens it in your browser. If a refresh fails, the count in the menu bar gets a `!` to show it may be out of date.
- **GitHub Actions:** the state of the default branch in every repo you watch, with running and failed ones first. The menu bar shows how many are running, such as `RUN 2`, and nothing when there are none. Clicking a repo opens the run.
- **Notifications:** optional alerts when checks finish or a review arrives on your own pull requests, when your review is requested, when a new one opens in a repo you watch, and when a default branch there fails or recovers. Turn them on in Settings.
- **Updates:** the dropdown says when a newer release is available and links to it.
- **Start at login:** turned on the first time you open the app from an `Applications` folder. You can turn it off in Settings.

It has no third-party package dependencies and doesn't need administrator rights.

## Requirements

- macOS 14 or later
- Swift 5.9 or later to build (Xcode, or the Command Line Tools: `xcode-select --install`)
- [GitHub CLI](https://cli.github.com), for pull requests and GitHub Actions:

  ```bash
  brew install gh
  gh auth login
  ```

The app looks for `gh` in `/opt/homebrew/bin`, `/usr/local/bin` and `/opt/local/bin`.

## Build and install

```bash
git clone https://github.com/mkohn/macstatusbar.git
cd macstatusbar
./scripts/build.sh --install
```

This builds the app, replaces any copy in `/Applications`, and opens it. To build `build/GPUMonitor.app` without installing it, leave out `--install`.

The build targets the architecture of the Mac you run it on.

If the menu bar is too full to show the app, open it again from Applications to get the same controls in a window.

### Prebuilt app

Download [GPUMonitor.zip](https://github.com/mkohn/macstatusbar/releases/latest/download/GPUMonitor.zip) from the latest [release](https://github.com/mkohn/macstatusbar/releases), unzip it, and move the app to `/Applications`. It needs an Apple silicon Mac.

These builds aren't notarized, so macOS blocks a downloaded copy the first time you open it. To allow it, go to **System Settings > Privacy & Security** and choose **Open Anyway**.

The [Build workflow](.github/workflows/build.yml) also keeps a zipped build of every run for 30 days, under **Artifacts** in the [Actions tab](https://github.com/mkohn/macstatusbar/actions). You need to be signed in to GitHub to download those.

## Watching repos

Open the dropdown, choose **Settings**, and enter a repo as `owner/name` or a github.com URL. To watch every repo that belongs to a user or organization, enter `owner/*`. Your `gh` account must have access to it.

The watched repos filter everything: the lists, the count in the menu bar (your own open pull requests), and notifications.

Each list shows up to 30 pull requests, most recently updated first.

GitHub Actions covers the latest commit on each default branch. For `owner/*`, it looks at the 50 repos pushed to most recently and skips archived ones. Results of Dependabot's own update checks are left out, but they count while running.

## Development

```bash
swift test
```

Every pull request, and every push to `main`, runs the unit tests, builds the app, and scans the commit history for secrets with [gitleaks](https://github.com/gitleaks/gitleaks).

### Releasing

Push a version tag for a commit on `main`:

```bash
git tag v1.2
git push origin v1.2
```

The workflow tests and builds that commit, then publishes a release with the app attached. The app's version number comes from the tag.

## How it works

| File | Purpose |
| --- | --- |
| `App.swift` | App entry point, menu bar label, start at login |
| `SystemStats.swift` | CPU and memory readings from the kernel, GPU readings from IOKit |
| `GitHub.swift` | Pull request queries, run through `gh` |
| `Notifications.swift` | Works out what changed and sends notifications |
| `MainBranches.swift` | GitHub Actions state of default branches |
| `Updates.swift` | Checks for a newer release |
| `DropdownView.swift` | Dropdown and settings |

- **Memory** counts app, wired and compressed memory.
- **GPU** is the utilization the graphics driver reports. With more than one GPU, the busiest is shown. A dash means there is no reading.
- **GitHub access** uses your existing `gh` sign-in. The app doesn't read or store your token.

## Uninstall

1. In Settings, turn off **Start at login**.
2. Quit the app and delete `/Applications/GPUMonitor.app`.
3. Remove its preferences:

   ```bash
   defaults delete local.gpumonitor
   ```

## License

[MIT](LICENSE)
