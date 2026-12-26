cask "heavylock" do
  version "0.6.1"
  sha256 "b523f6622a6f39fbc64e1238323b99b87cd538d0f1190de62e5d6216ebe9690e"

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
