import std/[os, strutils]

## XDG Base Directory paths for kairos (user-level application).
##
## Config: ~/.config/kairos          (XDG_CONFIG_HOME)
## Data:   ~/.local/share/kairos     (XDG_DATA_HOME)
## State:  ~/.local/state/kairos     (XDG_STATE_HOME, logs)
## Plugin user files: ~/.config/kairos/plugins/<plugin>/

const AppName = "kairos"

proc configDir*(): string =
  ## ~/.config/kairos (or $XDG_CONFIG_HOME/kairos)
  result = getConfigDir() / AppName

proc dataDir*(): string =
  ## ~/.local/share/kairos (or $XDG_DATA_HOME/kairos)
  result = getDataDir() / AppName

proc stateDir*(): string =
  ## ~/.local/state/kairos (or $XDG_STATE_HOME/kairos)
  let base =
    if getEnv("XDG_STATE_HOME").len > 0: getEnv("XDG_STATE_HOME")
    else: getHomeDir() / ".local" / "state"
  result = base / AppName

proc pluginsConfigDir*(): string =
  ## ~/.config/kairos/plugins: one folder per plugin with its user files
  configDir() / "plugins"