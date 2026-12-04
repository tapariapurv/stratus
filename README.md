# Stratus

A menu bar app that keeps chosen cloud folders **Keep Downloaded** or **Cloud Only**.
Works with iCloud Drive and every macOS File Provider drive in `~/Library/CloudStorage`
(Google Drive, Dropbox, OneDrive, Box, pCloud, and others). It never deletes files.

## Download

Get `Stratus.dmg` from the [latest release](https://github.com/tapariapurv/stratus/releases/latest), open it and drag Stratus to Applications.
It is not notarized, so the first time right-click Stratus, choose Open, then Open again.

## Build

`./build.sh`, then open `Stratus.app`. Requires macOS 13+ and Xcode command line tools.

To release: `git tag v1.1 && git push origin v1.1`. GitHub Actions builds `Stratus.dmg` and publishes the release.

Original code written from scratch. It copies no code, assets, icons or name from Cloudy
(© Stephen Robles) and isn't affiliated with Cloudy, Apple, Google, Dropbox, Microsoft or Box.
Product names are used only to describe compatibility.
