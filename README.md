# GameStub

[简体中文](.github/README_zh-CN.md)

## Introduction
GameStub is a Swift program that enables macOS Game Mode for Java games such as Minecraft.

## Use

### Point a launcher at GameStub (recommended)

Install the app (registers it with LaunchServices, required for launching reliably):

```bash
make install   # builds and copies to /Applications/GameStub.app
```

Then configure the executable to proxy, either with the GUI or a config file.

**GUI:** double-click `GameStub.app`, set the target executable path (jaw or any other binary), hit **Save**. The **Test launch** button runs the full proxy pipeline live against the configured target so you can diagnose failures end to end.

**Config file:** GameStub reads `~/Library/Application Support/GameStub/config.json` on every invocation:

```json
{
  "targetExecutable": "/Library/Java/JavaVirtualMachines/temurin-25.jdk/Contents/Home/bin/java"
}
```

The config file is optional. If you'd rather pass the executable on the command line, that still works (backward compatible):

```bash
/path/to/GameStub.app/Contents/MacOS/launcher /path/to/java -jar game.jar
```

### With a launcher (Prism, MultiMC, etc.)

Replace the game executable with:

```bash
/Applications/GameStub.app/Contents/MacOS/launcher
```

GameStub runs in **config mode** whenever the first argument isn't an existing
executable: it reads the target from the config file and passes all remaining
arguments through to it. So with `targetExecutable` configured, your launcher's
normal JVM arguments (memory, classpath, etc.) still reach `java` unchanged.

## How it works
- `launcher`: starts `holder` and is invoked by the launcher side.
- `holder` (`runner` in `--holder` mode): starts and manages `runner`, and sends live logs, exit codes, and other data to `launcher` through a Unix Domain Socket.
- `runner`: starts the game and makes the game process inherit its Game App identity.

### Startup flow
```mermaid
sequenceDiagram
    participant L as launcher
    participant H as holder
    participant R as runner
    participant J as java

    activate L
    L->>L: Create a UDS and start listening
    L->>H: Start holder via NSWorkspace.openApplication
    activate H
    H->>L: Connect to UDS
    H->>R: Start runner
    activate R
    R->>R: Call NSApplication.shared.run() to make runner recognized by the system as a Game App
    R->>J: execv replaces the process with java
    Note over R,J: The game inherits the Game App identity
    deactivate R
    activate J

    loop While the game is running
        J-->>H: Write to stdout/stderr
        H-->>L: Forward logs
        L->>L: Parse and print
    end
    
    J-->>H: Game exits
    deactivate J
    H->>L: Return the exit code through UDS
    H->>H: Exit
    deactivate H
    L->>L: Exit with that code
    deactivate L
```

<details>
<summary>
Key implementation notes
</summary>

#### 1. Why use `NSWorkspace.openApplication` to start `holder`?
When Game Mode is active, macOS reduces the performance of background apps. If `GameStub` is a child process of another app, such as a launcher, both it and the game process may be throttled.<br>
Starting `holder` via `NSWorkspace.openApplication` lets it escape the launcher process tree and avoids being affected by that throttling.

#### 2. Why can `NSApplication.shared.run()` make `runner` be recognized as a Game App?
Because `runner` already has App Bundle identity and a Game category declaration, `NSApplication.shared.run()` only puts it into AppKit runtime mode, allowing the system to recognize it as a Game App.
</details>

## System Requirements
macOS 14.0+ (Apple Silicon)<br>
This is also the system requirement for Game Mode.

## Installation

### Build from source (using `make`)
```bash
git clone https://github.com/M1noa/GameStub.git && cd GameStub
make
```

The build artifact is located at `dist/GameStub.app`.

For a dev build that's not installed to `/Applications`, register it so
LaunchServices can launch it (a launch may otherwise silently no-op):

```bash
make register
```