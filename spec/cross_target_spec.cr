require "spec"
require "../src/constants"
require "../src/placeos-build-api/cross_target"

module PlaceOS::Api
  describe CrossTarget do
    target = CrossTarget.new("arm64", "aarch64-alpine-linux-musl", "/opt/sysroot/aarch64", "/opt/sysroot/aarch64/usr/lib/gcc/aarch64-alpine-linux-musl/15.2.0")

    it "links with clang against the target sysroot" do
      command = target.link_command("cc /tmp/driver.o -o /tmp/driver -rdynamic -static -lgc")
      command.should start_with("clang --no-default-config --target=aarch64-alpine-linux-musl --sysroot=/opt/sysroot/aarch64 -fuse-ld=lld")
      command.should end_with(" /tmp/driver.o -o /tmp/driver -rdynamic -static -lgc")
    end

    it "drops the host's crystal library path" do
      host_paths = CrossTarget::HOST_LIBRARY_PATHS
      next if host_paths.empty?
      command = target.link_command("cc /tmp/driver.o -o /tmp/driver -L#{host_paths.first} -lgc")
      command.should_not contain(" -L#{host_paths.first} ")
      command.should end_with(" /tmp/driver.o -o /tmp/driver -lgc")
    end

    it "resolves pkg-config in the sysroot" do
      target.link_env["PKG_CONFIG_SYSROOT_DIR"].should eq "/opt/sysroot/aarch64"
      target.link_env["PKG_CONFIG_LIBDIR"].should eq "/opt/sysroot/aarch64/usr/lib/pkgconfig"
    end

    it "only cross-compiles for other architectures" do
      Api.cross_target(Api.arch).should be_nil
    end
  end
end
