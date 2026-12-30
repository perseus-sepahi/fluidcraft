cask "fluidcraft" do
  version "1.4.2"
  sha256 "c472b26531ad6981840d0446941b53d9f0cc1913a6775b8f8e1390441d5c9752"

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
