cask "heavylock" do
  version "0.1.0"
  sha256 "5a54d6767951f0f74fa74c2a2ffcaacc4e280972c47e90585617d5fc3e25714d"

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
