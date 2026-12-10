require "log"

module PlaceOS::Api
  # Target triples of the Alpine (musl) platforms drivers are built for
  TARGET_TRIPLES = {
    "amd64" => "x86_64-alpine-linux-musl",
    "arm64" => "aarch64-alpine-linux-musl",
  }

  # Architectures every build produces: this host's natively, plus any other
  # platform with a sysroot to cross-compile against (see docker/cross-sysroot.sh)
  class_getter build_arches : Array(String) do
    arches = [arch]
    TARGET_TRIPLES.each_key do |other|
      next if other == arch
      if cross_target(other)
        arches << other
      else
        Log.warn { "no sysroot at #{CrossTarget.sysroot_path(other)}, #{other} drivers will not be built" }
      end
    end
    arches
  end

  # How to cross-compile for `target_arch`, nil if it's this host's
  # architecture or there's no sysroot for it
  def self.cross_target(target_arch : String) : CrossTarget?
    return if target_arch == arch
    CrossTarget.for?(target_arch)
  end

  # Links a Crystal `--cross-compile` object with clang + lld, against a
  # sysroot of the target platform's static libraries
  struct CrossTarget
    # lld, kept off the PATH so native builds continue to use the default linker
    # (crystal switches to lld whenever it finds `ld.lld`)
    LINKER = File.join(CROSS_SYSROOT_PATH, "bin/ld.lld")

    getter arch : String
    getter triple : String
    getter sysroot : String
    # holds the target's crtbegin/crtend objects, libgcc and libgcc_eh
    getter gcc_dir : String

    def self.sysroot_path(target_arch : String) : String
      triple = TARGET_TRIPLES[target_arch]
      File.join(CROSS_SYSROOT_PATH, triple.partition('-').first)
    end

    def self.for?(target_arch : String) : CrossTarget?
      triple = TARGET_TRIPLES[target_arch]?
      return unless triple
      sysroot = sysroot_path(target_arch)
      gcc_dir = Dir.glob(File.join(sysroot, "usr/lib/gcc", triple, "*")).first?
      return unless gcc_dir
      return unless File::Info.executable?(LINKER)
      new(target_arch, triple, sysroot, gcc_dir)
    end

    def initialize(@arch, @triple, @sysroot, @gcc_dir)
    end

    # Crystal prints a link command for the host's `cc`. Run it through clang
    # for the target instead, dropping the host's crystal library path (it
    # holds the native libgc.a; the sysroot provides the target's).
    def link_command(cc_command : String) : String
      args = cc_command.lchop("cc ")
      HOST_LIBRARY_PATHS.each do |lib_path|
        args = args.gsub(/(^|\s)-L#{Regex.escape(lib_path)}(?=\s|$)/, "")
      end

      {
        "clang",
        "--no-default-config",
        "--target=#{triple}",
        "--sysroot=#{sysroot}",
        "-fuse-ld=lld",
        "--ld-path=#{LINKER}",
        "--rtlib=libgcc",
        "-B#{gcc_dir}",
        "-L#{gcc_dir}",
        "-Wno-unused-command-line-argument",
        args,
      }.join(' ')
    end

    # The link command calls `pkg-config` for some libraries, it must resolve
    # them in the sysroot
    def link_env : Hash(String, String)
      {
        "PKG_CONFIG_SYSROOT_DIR" => sysroot,
        "PKG_CONFIG_LIBDIR"      => File.join(sysroot, "usr/lib/pkgconfig"),
        "PKG_CONFIG_PATH"        => "",
      }
    end

    # Library paths crystal adds to every link command
    HOST_LIBRARY_PATHS = begin
      output = IO::Memory.new
      status = Process.run("crystal", {"env", "CRYSTAL_LIBRARY_PATH"}, output: output)
      status.success? ? output.to_s.strip.split(':').reject(&.empty?) : [] of String
    rescue
      [] of String
    end
  end
end
