class Dscope < Formula
  desc "Find what is eating your disk space"
  homepage "https://github.com/dankinsoid/diskscope"
  version "1.0.3"
  sha256 "fc7d188181a4b5b67da96017d68af07a65125e49c747708329faabe00c461a0a"
  license "MIT"

  url "https://github.com/dankinsoid/diskscope/releases/download/v#{version}/dscope-#{version}-macos.tar.gz"

  depends_on macos: :sonoma

  def install
    # Homebrew unpacks the tarball and enters its single top-level directory,
    # so the files are already at hand without the versioned prefix.
    bin.install "dscope"
    prefix.install "skills"
  end

  test do
    assert_match version.to_s, shell_output("#{bin}/dscope --version")
    system bin/"dscope", "scan", testpath, "--json"
  end
end
