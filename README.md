# xdr-boost (patched)

Fork of [levelsio/xdr-boost](https://github.com/levelsio/xdr-boost) with fixes from [issue #10](https://github.com/levelsio/xdr-boost/issues/10).

Free and open-source XDR brightness booster for MacBook Pro. Like [Vivid](https://www.getvivid.app/), but free.

Unlocks the full brightness of your Liquid Retina XDR display beyond the standard SDR limit. Your MacBook Pro can go up to 1600 nits — this tool lets you use it.

## Fixes included

1. **Stage Manager brightness dip** — Replaced full-screen multiply overlay with gamma table manipulation (`CGSetDisplayTransferByTable`) + a 1x1 pixel EDR keepalive window. Brightness no longer drops when switching apps in Stage Manager.
2. **Blown-out look at high boost levels** — Added `safeGammaFactor()` that maps boost levels to a safe gamma range (~1.0-1.6), preventing the washed-out appearance at 3x/4x.
3. **Infinite display-change loop** — Added display topology tracking so `handleDisplayChange` only fires on actual display changes, not on notifications caused by our own gamma writes.

## Requirements

- MacBook Pro with Liquid Retina XDR display (M1 Pro/Max or later)
- macOS 12.0+

## Install

### From release (pre-built binary)

Download `xdr-boost` from the [Releases](../../releases) page, then:

```bash
chmod +x xdr-boost
sudo cp xdr-boost /usr/local/bin/
```

### From source

```bash
git clone https://github.com/firatoezcan/xdr-boost.git
cd xdr-boost
make build
```

The binary will be at `.build/xdr-boost`.

```bash
sudo make install          # install to /usr/local/bin
make launch-agent          # start on login
```

### Uninstall

```bash
make remove-agent
sudo make uninstall
```

## Usage

```bash
# Run with menu bar icon (default 2x boost)
xdr-boost

# Run with custom boost level
xdr-boost 3.0
```

Click the **☀** icon in your menu bar to toggle and choose brightness level.

**Ctrl+Option+Cmd+V** — global toggle shortcut.

### Emergency kill

```bash
xdr-boost --kill
```

## License

MIT — see [LICENSE](LICENSE).
