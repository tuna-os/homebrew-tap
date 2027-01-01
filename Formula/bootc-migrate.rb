class BootcMigrate < Formula
  desc "Migrate package hosts to bootc and re-base bootc systems"
  homepage "https://github.com/tuna-os/escape-hatch"
  url "https://github.com/tuna-os/escape-hatch/releases/download/bootc-migrate-v0.7.0/bootc-migrate-x86_64-unknown-linux-gnu.tar.gz"
  sha256 "a6b7e1cb91204e411200cf3ed544900f0755dbe06e9c96ae84ea5ecb6f4dd7f0"
  license any_of: ["MIT", "Apache-2.0"]

  # x86_64 Linux is the default download; the on_linux/on_arm block below
  # overrides it for aarch64. bootc-migrate reads Linux boot and container
  # state and ships Linux release assets only.
  depends_on :linux

  on_linux do
    on_arm do
      url "https://github.com/tuna-os/escape-hatch/releases/download/bootc-migrate-v0.7.0/bootc-migrate-aarch64-unknown-linux-gnu.tar.gz"
      sha256 "9362c5b3cd32365e045ba51ab3c112acd431329b0a6b741c79f4f644d8041e0d"
    end
  end

  def install
    bin.install "bootc-migrate", "bootc-rebase"
  end

  test do
    assert_match "In-place migration utility", shell_output("#{bin}/bootc-migrate --help")
    assert_match "Re-base a bootc system", shell_output("#{bin}/bootc-rebase --help")
  end
end
