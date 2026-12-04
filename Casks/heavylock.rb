cask "heavylock" do
  version "0.2.1"
  sha256 "3f02b06b4ebd9ca6877b4b621f7d3c61e47ff7d09d5d2f56f88eb42220f64c29"

  url "https://github.com/fantasywind/heavylock/releases/download/v#{version}/HeavyLock-#{version}.zip"
  name "HeavyLock"
  desc "Machine-wide queue for heavy commands, with a menu bar monitor"
  homepage "https://github.com/fantasywind/heavylock"

  auto_updates true
  depends_on macos: ">= :ventura"

  app "HeavyLock.app"
  binary "#{appdir}/HeavyLock.app/Contents/Resources/bin/heavy"

  uninstall quit: "io.github.fantasywind.heavylock"

  zap trash: [
    "~/.config/heavylock",
    "~/.local/state/heavylock",
  ]
end
