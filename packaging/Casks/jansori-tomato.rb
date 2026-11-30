# Reference copy of the live cask in https://github.com/han-hyeonmin/homebrew-tap.
# Replace the placeholder sha256 with the published release asset digest after CI completes.
cask "jansori-tomato" do
  version "0.1.13"
  sha256 "d0556fb3b671730a0988089c7fdd9e077ad7dd380a65d1cc4aedd16073508010"
  url "https://github.com/han-hyeonmin/jansori-tomato/releases/download/v#{version}/JansoriTomato-#{version}.zip"
  name "Jansori Tomato"
  desc "Menu bar Pomodoro timer with watching eyes that nag you to focus"
  homepage "https://github.com/han-hyeonmin/jansori-tomato"
  livecheck do
    url :url
    strategy :github_latest
  end
  depends_on macos: :ventura
  app "Jansori Tomato.app"
  # The app is ad-hoc signed but not notarized yet, so macOS quarantines it.
  # Clear the flag on install so it opens without the Gatekeeper "damaged" error.
  postflight_steps do
    if_path_exists "{{appdir}}/Jansori Tomato.app" do
      run "/usr/bin/xattr",
          args: ["-dr", "com.apple.quarantine", "{{appdir}}/Jansori Tomato.app"]
    end
  end
  zap trash: "~/Library/Preferences/com.hanhyeonmin.jansoritomato.plist"
end
