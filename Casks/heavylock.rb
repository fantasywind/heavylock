cask "heavylock" do
  version "0.3.2"
  sha256 "5d666eea49efcee0b196e222abab526feb8a425a6c60cd9742cb0f09644e1cde"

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
