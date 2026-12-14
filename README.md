<div align="center">
  <img src="docs/sunroof-icon.png" width="112" height="112" alt="Sunroof app icon">
  <h1>Sunroof</h1>
  <p><strong>Your Windows desktop, one swipe away.</strong></p>
  <p>A native macOS app that puts your Sunshine PC in its own full-screen Space.</p>
  <p><a href="#get-started">Get started</a> · <a href="#using-sunroof">Using Sunroof</a> · <a href="#display-settings">Display settings</a></p>
</div>

## Why Sunroof?

Keep your Mac as your main workspace and your PC a trackpad swipe away. Sunroof gives a paired [Sunshine](https://github.com/LizardByte/Sunshine) host its own macOS Space, with a menu bar shortcut to jump straight there.

- **Come and go freely.** A quick swipe away keeps the stream alive. After a minute away, Sunroof disconnects and keeps the last frame visible while it reconnects.
- **Use familiar input.** Paste plain text from your Mac with <kbd>⌘</kbd><kbd>V</kbd>, use the macOS pointer, and use Command for Windows Control shortcuts.
- **Fill the screen.** Request a stream sized to your Mac’s Retina display, or stretch the host’s existing resolution to fill the Space.
- **Pair once.** Sunroof uses the first paired host it finds in Moonlight’s macOS preferences and resumes an existing session or starts **Desktop**.

## Get started

1. Run [Sunshine](https://github.com/LizardByte/Sunshine) on your PC with the **Desktop** app available.
2. Pair with that PC in [Moonlight for macOS](https://moonlight-stream.org/) and launch **Desktop** once.
3. Install and open Sunroof. Allow local network access if macOS prompts you.
4. Swipe between Spaces with the trackpad or press <kbd>Control</kbd> + <kbd>←</kbd> / <kbd>→</kbd>. You can also choose **Show Remote Desktop** from the Sunroof menu bar icon.

### Build from source

You’ll need macOS 15 or later, the Xcode Command Line Tools, Git, and Homebrew.

```sh
brew install cmake openssl@3 opus
git clone https://github.com/jhead/sunroof.git
cd sunroof
./scripts/build.sh
mkdir -p ~/Applications
ditto build/Sunroof.app ~/Applications/Sunroof.app
open ~/Applications/Sunroof.app
```

The script fetches a pinned Moonlight streaming core and produces an ad-hoc-signed app targeting the Mac’s current major macOS version. If you already have Sunroof running, quit it from the menu before replacing it.

### GitHub Actions builds

When signed builds are available, the [macOS workflow](https://github.com/jhead/sunroof/actions/workflows/macos.yml) lists separate downloads for Apple Silicon (`arm64`) and Intel (`x86_64`). Download the artifact for your Mac, open the DMG, and drag Sunroof to **Applications**. These builds support macOS 15 and later.

## Using Sunroof

| Feature | How it works |
| --- | --- |
| **Switch Spaces** | Leaving the remote Space mutes audio and releases held keys and buttons. A brief trip back resumes the same stream. Disconnecting leaves the host application running. |
| **Idle and sleep** | Sunroof suspends the stream when the Mac sleeps, the display sleeps, the screen locks, or the user switches. It also suspends after five minutes without input in the remote Space. Turn off **Pause After 5 Minutes Idle** for watching video or reading. |
| **Clipboard** | <kbd>⌘</kbd><kbd>V</kbd> types plain text from your Mac clipboard. After copying or cutting with the keyboard on the PC, it uses the PC clipboard until you copy something new on the Mac. <kbd>Control</kbd><kbd>V</kbd> always uses the PC clipboard. |
| **Pointer** | **Use Mac Pointer** sends absolute coordinates within the video. Turn it off for the host’s cursor shapes. If Sunshine draws a second cursor, press <kbd>Control</kbd><kbd>Option</kbd><kbd>Shift</kbd><kbd>N</kbd> to toggle its captured cursor. |
| **Open at Login** | Sunroof registers itself on first launch. Change the setting in the menu bar or check it from the executable with `--login-status`. |

## Display settings

**Match Mac Display** requests the full-screen content area in physical pixels, accounting for Retina scaling and the camera area. H.264 is capped at 4096 pixels on the longer edge. Sunroof preserves the stream’s aspect ratio and keeps the pointer aligned with the video.

If you see black bars, Sunshine can be encoding the requested resolution while Windows is using a differently shaped desktop. In Sunshine’s **Configuration → Audio/Video → Display Device Configuration**, select **Verify display is active** or **Ensure display is active**, set the resolution to **Automatic**, and apply the settings between sessions. The Windows display must offer the requested mode. A custom resolution or virtual display can help on a host with a fixed-aspect monitor. [Sunshine display configuration](https://docs.lizardbyte.dev/projects/sunshine/v2026.914.233613/md_docs_2configuration.html#dd_resolution_option)

For a fixed host resolution, choose **Display Mode → Stretch Host Desktop to Fill**. Sunroof uses Moonlight’s saved stream resolution and stretches it, keeping the entire desktop and its pointer targets accessible.

## Under the hood

Sunroof uses one AppKit window, native H.264 playback with AVFoundation, and Opus audio through Core Audio. Moonlight’s pairing identity stays in memory, and Sunroof verifies the host’s certificate on every connection. The app bundle includes third-party notices in `Contents/Resources/Licenses`.

## License

Sunroof is licensed under [GPLv3](LICENSE). See [NOTICE](NOTICE) for third-party components. Each published DMG artifact includes the corresponding source archive with the exact Sunroof revision, dependencies, licenses, and build scripts. To build from that archive, extract it and run `./scripts/build-release.sh` with CMake and the Xcode Command Line Tools installed.
