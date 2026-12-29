# Homebrew formula for the fondationd daemon and CLI.
# Generated values (version, sha256) are rewritten by scripts/release/update-homebrew.sh from the
# SHA256SUMS of a release; copy this file to the tap repository (QuentinCar0n/homebrew-fondation).
class Fondation < Formula
  desc "Local control plane daemon and CLI for coding agents"
  homepage "https://github.com/QuentinCar0n/fondation"
  version "0.1.0"
  license :cannot_represent

  on_macos do
    url "https://github.com/QuentinCar0n/fondation/releases/download/v#{version}/fondationd-macos-universal.tar.gz"
    sha256 "0000000000000000000000000000000000000000000000000000000000000000"
  end

  on_linux do
    on_intel do
      url "https://github.com/QuentinCar0n/fondation/releases/download/v#{version}/fondationd-linux-x86_64.tar.gz"
      sha256 "0000000000000000000000000000000000000000000000000000000000000000"
    end
    on_arm do
      url "https://github.com/QuentinCar0n/fondation/releases/download/v#{version}/fondationd-linux-aarch64.tar.gz"
      sha256 "0000000000000000000000000000000000000000000000000000000000000000"
    end
  end

  def install
    bin.install "fondationd"
  end

  service do
    run [opt_bin/"fondationd", "up"]
    keep_alive true
    log_path var/"log/fondationd.log"
    error_log_path var/"log/fondationd.log"
  end

  def caveats
    <<~EOS
      Updates come from Homebrew: brew upgrade fondation
      (fondationd update is disabled for Homebrew installs).
    EOS
  end

  test do
    assert_match version.to_s, shell_output("#{bin}/fondationd --version")
  end
end
