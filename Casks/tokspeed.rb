cask "tokspeed" do
  version "0.1.0"
  # Placeholder before the first tagged GitHub Release.
  # On tagged releases, update version and .dmg SHA256 via:
  #   bash scripts/package-release.sh --version <semver> --update-cask
  sha256 :no_check

  url "https://github.com/thinkofuture/TokSpeed/releases/download/v#{version}/TokSpeed-#{version}-universal.dmg"
  name "TokSpeed"
  desc "Local macOS menu bar monitor for AI token speed and token usage"
  homepage "https://github.com/thinkofuture/TokSpeed"

  depends_on macos: ">= :ventura"

  app "TokSpeed.app"
  binary "#{appdir}/TokSpeed.app/Contents/MacOS/TokSpeed", target: "tokspeed"

  zap trash: [
    "~/Library/Application Support/TokSpeed",
    "~/Library/Preferences/io.github.thinkofuture.tokspeed.plist",
  ]

  caveats <<~EOS
    TokSpeed reads local logs and databases only — no API key, no uploads, and no network requests.
    If this release is ad-hoc signed (not notarized with an Apple Developer ID), macOS Gatekeeper
    may block first launch. Clear the quarantine attribute with:
      xattr -dr com.apple.quarantine /Applications/TokSpeed.app
  EOS
end
