cask "heavylock" do
  version "0.5.0"
  sha256 "7953e085ace9bad12be0c229feea7b0d920cfb4108abdf18b4f512d94eec9dc3"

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
