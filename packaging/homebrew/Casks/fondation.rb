# Homebrew cask for the Fondation macOS app.
# version and sha256 are rewritten by scripts/release/update-homebrew.sh; copy this file to the
# tap repository (QuentinCar0n/homebrew-fondation).
cask "fondation" do
  version "0.1.0"
  sha256 "0000000000000000000000000000000000000000000000000000000000000000"

  url "https://github.com/QuentinCar0n/fondation/releases/download/v#{version}/Fondation-#{version}.dmg"
  name "Fondation"
  desc "Native macOS app for the Fondation coding agent control plane"
  homepage "https://github.com/QuentinCar0n/fondation"

  livecheck do
    url :url
    strategy :github_latest
  end

  # The app updates itself with Sparkle.
  auto_updates true
  depends_on macos: ">= :sequoia"

  app "Fondation.app"

  zap trash: [
    "~/Library/Application Support/Fondation",
    "~/Library/Caches/com.ultra.fondation.mac",
    "~/Library/HTTPStorages/com.ultra.fondation.mac",
    "~/Library/Preferences/com.ultra.fondation.mac.plist",
  ]
end
