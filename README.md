# sleepguard

Keep a MacBook awake with the lid closed for exactly as long as a terminal window is open.

`sleepguard` is a small macOS command-line tool. Start it with `sudo` in a terminal window,
close the lid, and the Mac keeps running: builds finish, CLI coding agents in `tmux` keep
working, SSH sessions stay reachable. Press Ctrl+C or close the window, and the Mac's sleep
setting goes back to exactly what it was before.

```text
14:02:11  SleepDisabled=1 (was 0). Safe to close the lid. Floor 20%. Battery 64%, discharging. Ctrl+C to stop.
14:40:27  battery 59%, discharging
···{o,o}···· guarding · 57% 🔋 discharging · 1h12m
```

## Why it exists

macOS has two kinds of sleep:

- **Idle sleep** comes after a period of inactivity. `caffeinate` and other power assertions
  hold it off.
- **Lid-close sleep** comes when you close the lid, and power assertions don't stop it.
  Apple's supported way around it, closed-display mode, needs an external display, power and
  an external keyboard or mouse.

Without an external display, the one switch left is the undocumented kernel flag
`SleepDisabled`, set with `sudo pmset -a disablesleep 1`. Setting it by hand works, but the
flag is easy to get wrong:

- It is **global**: it affects the whole Mac, not one process or one login session.
- It is **sticky**: nothing turns it off when your job is done. Forget it, and the Mac keeps
  running in your bag with the lid closed, draining the battery and getting warm.
- It is **undocumented**: a write has to be checked, not trusted.

`sleepguard` gives the flag a lifetime: on while its window is open, back to its old value
when the window closes.

## Features

### Every write is checked

- It sets `SleepDisabled=1`, then reads it back from both places that count: the kernel
  (`IOPMrootDomain`) and the saved power setting as `cfprefsd` holds it, which is what
  `pmset -g` shows. `Safe to close the lid` is printed only once both read 1.
- If the flag doesn't take, it says what it read
  (`SleepDisabled did not turn on (kernel=1, saved=0)`), puts the old value back and exits 1.
  It never prints a success it hasn't verified.
- Nothing is parsed from command output. The battery comes from IOPowerSources; the flag and
  the lid come from the I/O Kit registry and CFPreferences.

### It puts back what it found

- The flag's value is captured before anything changes, and that value is restored, not a
  hard-coded `0`. If something else had already set the flag to 1, it stays 1.
- Every stop signal restores the flag: Ctrl+C, closing the window, `kill`, Ctrl+Z, and the
  rest of the list (`SIGHUP`, `SIGINT`, `SIGQUIT`, `SIGTERM`, `SIGTSTP`, `SIGUSR1`, `SIGUSR2`,
  `SIGALRM`, `SIGXCPU`, `SIGVTALRM`, `SIGPROF`, `SIGABRT`). Crash signals such as `SIGSEGV`
  are left alone on purpose, so a crash stays a crash; the next start recovers from it.
- Signals are handled the moment they arrive, not at the next periodic check.
- Each restore is verified by reading back, with up to three attempts. If they all fail, it
  prints the command that fixes it and exits 1.
- A second Ctrl+C, or the window closing during the restore, can't cut the restore short:
  `pmset` runs in its own process group and ignores the stop signals. Cleanup runs exactly
  once, even when stops overlap.

### It stops at the battery floor

- On battery, it stops itself at **20%** and restores the flag.
- Charging, charged and finishing charge are safe: no floor applies then. Every other state
  is not: on battery, unknown, and "AC attached, not charging", because a weak charger under
  load can still drain the battery.
- At 25% or less in an unsafe state, the owl turns red and the log says when it will stop.
- When it stops at the floor with the lid closed, and the flag is back at 0, it also puts the
  Mac to sleep (`pmset sleepnow`). The lid was closed in the past, so clearing the flag alone
  could leave the Mac awake and draining. If it can't read the lid, it says so and leaves the
  Mac as it is.
- It refuses to start at or below the floor unless the battery is charging.

### It recovers after a crash

- While it runs, it holds a lock on `/var/db/sleepguard.state`, which records its pid and the
  original flag value.
- If a run dies without cleaning up (`kill -9`, a crash, a kernel panic, a power cut), the
  next start finds the record unlocked. If the flag is still 1, it takes the original value
  from the record instead of the leftover 1, and restores that when it stops:
  `previous run (pid 812) did not exit cleanly, will restore SleepDisabled=0 on exit`. If the
  flag is already back at 0, say because you cleared it by hand, it stays 0.
- Only one instance runs at a time. A second one refuses with `already running (pid N)`.
- When it refuses to start and finds the flag stuck at 1, it warns you and prints the command
  that clears it.

### It keeps watch

- Every 60 seconds it reads the battery and the flag.
- If something else changes `SleepDisabled` while it runs, it logs a warning once
  (`WARNING: SleepDisabled=0 was changed externally, the Mac may sleep`) and the owl shows it.
  It doesn't set the flag again itself, and it logs when the flag is back to 1.
- Started inside `tmux` or `screen`, it tells you that closing the window will **not** stop it,
  and how to stop it instead. It finds the multiplexer by walking its parent processes,
  because `sudo` removes `$TMUX` from the environment.

### It reads at a glance

A one-line animated owl at the bottom of the window shows the state, the battery and how long
it has been guarding:

| Owl | Mood | When |
|---|---|---|
| `{o,o}`, blinking | calm, green | the battery is charging, charged or finishing charge |
| `·{o,o}······`, pacing | patrol, yellow | any other state, above 25% |
| `\{O,O}/`, flapping | alarm, red | any other state, at 25% or less; the line adds `stops at 20%` |
| `{x,x}` | lost, blinking red | the flag is no longer 1, so the Mac may sleep |
| `{-,-} zZ` | asleep | the final line, once it has stopped |

Plugged in is not the same as charging: a Mac on AC power that isn't charging reports "AC
attached, not charging", so its owl patrols instead of resting.

- The log is timestamped and records events only: the start, battery state changes, every
  10% step, the warning zone, flag changes, the stop reason and the restore. When there is no
  owl (output to a pipe or a file, or `TERM` unset or `dumb`), an hourly heartbeat line
  stands in for it.
- On a terminal, every launch first clears the window and its scrollback, so the window shows
  only the current run. That includes a launch that refuses to start, such as one without
  `sudo`. Pipes and files get no escape sequences.
- A frozen terminal can't stall it. If the window stops taking output (Ctrl+S, a hung
  terminal app), owl frames are dropped and log lines wait in a small buffer, while battery
  checks and stops go on as usual.

### It stays small

- No GUI, menu bar item or notifications.
- No LaunchDaemon or background service: it lives exactly as long as its window.
- No configuration files: the constants live in
  [`Settings.swift`](Sources/SleepguardCore/Settings.swift).
- No network access, and no dependencies beyond macOS itself and `/usr/bin/pmset`.
- No `NOPASSWD` sudoers rule. The whole program runs as root instead of calling `sudo` when
  it needs to: a `sudo` timestamp expires after a few minutes, so a restore that had to call
  `sudo` could stop at a password prompt hours later, with the lid closed.

## Requirements

- A MacBook with macOS 26 or later. Built and tested on Apple Silicon.
- Xcode 26 or later (Swift 6.2 or later) to build it; checked with Xcode 27.2. The binary
  needs nothing else: the Swift runtime ships with macOS.
- An administrator account, for `sudo`.

## Install

Clone the repository, then build it as yourself, not with `sudo` (a root build leaves
root-owned files in `.build`):

```bash
make build
```

That runs `swift build -c release` and leaves the binary in `.build/release/sleepguard`. You
can run it from there, but you run it as root and `.build` belongs to you: anything running
as you could swap the binary before you start it. Copying it into a directory that only root
can write to closes that gap:

```bash
sudo mkdir -p /usr/local/bin
sudo install -m 755 .build/release/sleepguard /usr/local/bin/
```

`ls -ld /usr/local/bin` should show `root` as the owner. If it doesn't (on an Intel Mac with
Homebrew it belongs to you), use another directory that only root can write to. Start the
installed copy by its full path, `sudo /usr/local/bin/sleepguard`, so that `sudo` can't pick
up another `sleepguard` from earlier in your `PATH`, such as from a Homebrew directory you
own.

## Usage

Start it in a terminal window of its own:

```bash
sudo .build/release/sleepguard
```

`make run` builds first, then does the same. An installed copy runs with
`sudo /usr/local/bin/sleepguard`. Wait for `Safe to close the lid`, then close the lid. To
stop it, press Ctrl+C or close the window. Either way, the flag goes back to what it was.

Run it in a plain terminal window, not inside `tmux`: your long jobs can live in `tmux`, but
sleepguard should stop when its window closes. If you do start it in `tmux` or `screen`, it
reminds you that closing the window won't stop it. Stop it with Ctrl+C in its pane, or with
`sudo kill <pid>`.

A run stopped with Ctrl+C:

```text
14:02:11  SleepDisabled=1 (was 0). Safe to close the lid. Floor 20%. Battery 64%, discharging. Ctrl+C to stop.
14:40:27  battery 59%, discharging
16:15:03  received SIGINT (Ctrl+C), exiting
16:15:03  restored: SleepDisabled=0
{-,-} zZ  restored SleepDisabled=0
```

A run that reached the battery floor with the lid closed:

```text
18:12:40  battery 29%, discharging
18:37:41  battery 25%, will stop at 20%
19:05:42  battery 20% (discharging) <= 20%, exiting
19:05:42  restored: SleepDisabled=0
19:05:42  lid is closed, putting the Mac to sleep
{-,-} zZ  restored SleepDisabled=0
```

### Exit codes

| Code | Meaning |
|---|---|
| 0 | Stopped cleanly, by a stop signal or at the battery floor, with the flag restored or never touched |
| 1 | Refused to start, hit an error, could not restore the flag, or stopped while a dead run's flag was still stuck at 1 |

A stop signal that arrives in the first instant, before sleepguard starts handling signals,
has its usual effect: Ctrl+C ends it with status 130, and Ctrl+Z suspends it. Nothing has
been changed by then.

## How it works

On start, sleepguard:

1. Refuses to run unless it is root.
2. Notes a `tmux` or `screen` ancestor.
3. Reads the flag from the kernel and from the saved setting, and refuses if they disagree.
4. Reads the battery, and refuses at or below the floor unless the battery is charging.
5. Starts handling stop signals.
6. Locks the state file. It refuses if another instance holds the lock, and takes over the
   record of a run that died.
7. Runs `pmset -a disablesleep 1`, and waits up to a second for both reads to show 1.
8. Prints the armed line and starts the owl.

The power setting is not touched before step 7, and a refusal before then exits 1 without
changing it. While it runs, one event loop handles the owl's ticks, the checks every 60
seconds and the stop signals, one at a time. When it stops, it restores the original value
(verified, up to three attempts), clears its state file record, prints the final line and, at
the battery floor with the lid closed and the flag back at 0, puts the Mac to sleep.

## When something goes wrong

- **Is the flag set?** `pmset -g | grep SleepDisabled` shows `1` while sleepguard runs.
- **To clear it by hand:** `sudo pmset -a disablesleep 0`.
- **After `kill -9`, a crash or a power cut,** the flag may still be 1. Start sleepguard again
  and stop it: it recovers the original value from its state file and restores it. Or clear
  the flag by hand.
- **`kill -STOP`** can't be caught: sleepguard stays suspended, with the flag at 1, until it
  gets `SIGCONT`.
- **The cursor is gone** after a `kill -9`: `tput cnorm` brings it back.
- **`state file is corrupt`:** check `pmset -g`, then delete `/var/db/sleepguard.state`.
  Never delete it while sleepguard is running.
- **`SleepDisabled is inconsistent`:** the kernel and the saved setting disagree. Run the fix
  printed with it, `sudo pmset -a disablesleep 0`.

## Things to know

- The flag is global. While sleepguard runs, closing the lid doesn't put this Mac to sleep,
  whoever is logged in.
- Only the stop at the battery floor puts a lid-closed Mac to sleep. Stop sleepguard any
  other way while the lid is closed (`sudo kill` over SSH, or an error), and the flag goes
  back but the Mac may stay awake. `sudo pmset sleepnow` puts it to sleep.
- A MacBook working hard with its lid closed gets warm. sleepguard doesn't watch the
  temperature, so don't leave it running a heavy job inside a bag.
- `SleepDisabled` is undocumented, and a macOS update could change how it behaves. That is why
  sleepguard verifies every write, and why you use it at your own risk.

## Development

`make` on its own lists the targets:

| Target | What it does |
|---|---|
| `make build` | Release build |
| `make run` | Build, then start the binary under `sudo` |
| `make test` | All tests, about 40 s |
| `make test-fast` | Every test except the process tests |
| `make lint` | `swift format lint --strict`; warnings are errors |
| `make format` | Rewrite the sources in the project's format |
| `make check` | Build, test and lint: what must pass before a change is done |
| `make clean` | Remove the build products |

Run `make` as yourself. The targets refuse to run as root; `run` calls `sudo` itself. The
package builds with warnings as errors.

The tests use Swift Testing:

- **Unit tests** drive the guard through a fake power system, a capturing output and an
  injected clock.
- **Process tests** run the real binary the way a terminal does. The test hook
  `SLEEPGUARD_TEST_DIR` swaps in a file-backed power system and a mock `pmset` in a scratch
  folder, so the tests can send real signals, close pipes, freeze a pseudo-terminal and
  `kill -9` the guard without touching the real power settings. The hook is refused when
  running as root.
- **Smoke tests** read the real battery, flag and lid, and compare them with `pmset` and
  `ioreg`. They only read.

### Project layout

```text
Sources/SleepguardCore/   the guard: lifecycle, power-system access, state file, terminal output, owl
Sources/sleepguard/       main.swift: process setup and wiring
Tests/SleepguardTests/    unit, process and smoke tests
Makefile                  build, run, test, lint, format
```
