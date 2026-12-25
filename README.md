<img src="logo.svg" width="96" alt="ferry" />

# ferry

Edit a repo on another machine from the Neovim on your own computer. Typing never waits for the
network; reading, saving and tools run on the other machine.

```lua
{ "Nikhil-Paleti/ferry", cmd = "Ferry" }
```

- `:Ferry` picks a repo, or a machine from your ssh config
- `:Ferry host path` opens a repo, folder or file
- `:Ferry diff` compares your text with the file on the other machine

Needs Neovim 0.13 on both sides, and ssh with keys (or a shared connection that is already open).
Tests: `sh tests/par.sh`
