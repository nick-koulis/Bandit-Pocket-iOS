# Bandit Pocket — iPhone app for the TomTom Bandit

Bandit Pocket is a free, independent iPhone app for the TomTom Bandit action camera. Connect to the camera over Wi-Fi for live view, stream saved recordings with audio, or download the original MP4. The public beta is available on GitHub as an IPA for installation with AltStore Classic.

## Download and install

1. [Download BanditPocket.ipa](https://github.com/nick-koulis/Bandit-Pocket-iOS/releases/download/v0.1.0-beta.1/BanditPocket.ipa) and save it to Files. Requires iOS 17 or later and a TomTom Bandit with camera API v2.
2. Follow the [AltStore Classic setup for Windows](https://faq.altstore.io/altstore-classic/how-to-install-altstore-windows) or [macOS](https://faq.altstore.io/altstore-classic/how-to-install-altstore-macos).
3. With AltServer running and the unlocked iPhone connected by USB or on the same local network, open **AltStore → My Apps → +** and select the IPA. For a free Apple Account, refresh the installation in AltStore every seven days.
4. Join the camera’s Wi-Fi. In Bandit Pocket, tap **Connect to Bandit** and allow Local Network access. Open **Recordings** to stream a saved clip. Choose **Full video** to download and play the original.

Only one device can use the live viewfinder at a time. The Live tab stops the stream when you leave it or put the app in the background.

See the [beta release and installation notes](https://github.com/nick-koulis/Bandit-Pocket-iOS/releases/tag/v0.1.0-beta.1). For problems, [open an issue](https://github.com/nick-koulis/Bandit-Pocket-iOS/issues) with your iOS version, camera firmware if known, and steps to reproduce.

## Frequently asked questions

**Can I still use my TomTom Bandit with an iPhone?** Yes. Bandit Pocket requires iOS 17 or later and a TomTom Bandit that supports camera API v2. It connects directly to the camera’s Wi-Fi.

**Can I watch recordings without downloading the whole file?** Yes. Open **Recordings** to stream the preview with sound. Tap **Full video** to download and play the original.

**Is Bandit Pocket on the App Store?** The current public beta is distributed through [GitHub Releases](https://github.com/nick-koulis/Bandit-Pocket-iOS/releases/tag/v0.1.0-beta.1) and installed with AltStore Classic.

## Build from source

- **GitHub Actions:** Select **Actions → Build iPhone viewer → Run workflow**. After it succeeds, download the **BanditPocket-unsigned** artifact and extract its IPA.
- **Xcode:** Open `BanditPocket.xcodeproj`, choose your team under **Signing & Capabilities**, set a unique bundle identifier, and select your connected iPhone. Press **Run**.

The app uses the protocols documented in [TomTom’s BanditCameraKit-iOS](https://github.com/tomtom-international/BanditCameraKit-iOS).
