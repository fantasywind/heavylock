cask "heavylock" do
  version "0.3.1"
  sha256 "e9b6a2b463949bc8ff752ba86a27efb8ab4ca37b323390fdf254d64867e3bb55"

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
