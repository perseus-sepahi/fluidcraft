cask "fluidcraft" do
  version "1.4.1"
  sha256 "e3c094a0c7e7e93da705475db77db4fdd5a726aa4ee6ef24a4279b725d48ad38"

  url "https://github.com/perseus-sepahi/fluidcraft/releases/download/v#{version}/FluidCraft.dmg"
  name "FluidCraft"
  desc "Interface for OpenFOAM computational fluid dynamics"
  homepage "https://perseus-sepahi.github.io/software/fluidcraft/"

  livecheck do
    url :url
    strategy :github_latest
  end

  auto_updates true
  depends_on arch: :arm64
  depends_on macos: :sequoia

  app "FluidCraft.app"
  binary "#{appdir}/FluidCraft.app/Contents/Helpers/fluidcraft"

  zap trash: [
    "~/Library/Caches/com.williamsepahi.fluidcraft",
    "~/Library/HTTPStorages/com.williamsepahi.fluidcraft",
    "~/Library/Preferences/com.williamsepahi.fluidcraft.plist",
    "~/Library/WebKit/com.williamsepahi.fluidcraft",
  ]

  caveats <<~EOS
    FluidCraft solves with OpenFOAM and meshes with Gmsh, which are installed separately
    (or from FluidCraft's Settings › Tools):
      brew install gerlero/openfoam/openfoam
      brew install gmsh
  EOS
end
