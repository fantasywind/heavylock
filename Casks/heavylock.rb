cask "heavylock" do
  version "0.6.2"
  sha256 "ce06e20869ed7d3b0de8e888201152861589d3a311252f10c88bde3c9ff79713"

  url "https://github.com/fantasywind/heavylock/releases/download/v#{version}/HeavyLock-#{version}.zip"
  name "HeavyLock"
  desc "Machine-wide queue for heavy commands, with a menu bar monitor"
  homepage "https://github.com/fantasywind/heavylock"

  auto_updates true
  depends_on macos: :ventura

  app "HeavyLock.app"
  binary "#{appdir}/HeavyLock.app/Contents/Resources/bin/heavy"
  binary "#{appdir}/HeavyLock.app/Contents/MacOS/heavyd"

  uninstall quit: "io.github.fantasywind.heavylock"

  zap trash: [
    "~/.config/heavylock",
    "~/.local/state/heavylock",
    "~/Library/LaunchAgents/io.github.fantasywind.heavylock.heavyd.plist",
  ]
end
