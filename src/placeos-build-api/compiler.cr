require "./utils"
require "./run_from"
require "./cross_target"

module PlaceOS::Api
  def self.compiler
    Compiler::INSTANCE
  end

  private class Compiler
    INSTANCE = new
    Log      = ::Log.for(self)

    # Linker flags for compiled driver binaries, tuned to produce fully
    # symbolized stack traces on static-musl Alpine builds.
    #
    #   -no-pie / -Wl,-no-pie
    #     Build a non-PIE binary. Modern toolchains (gcc 15 on Alpine) often
    #     default to producing static-PIE binaries, which load at a random
    #     base address. On static musl, `dl_iterate_phdr` doesn't reliably
    #     report that base, so Crystal's DWARF self-decoder ends up adding
    #     the wrong (or zero) base to DWARF's low_pc/high_pc ranges and
    #     every `decode_function_name(pc)` lookup misses -> "???".
    #     Building non-PIE puts code at fixed absolute addresses that match
    #     DWARF's recorded addresses exactly, sidestepping the issue.
    #
    #   -Wl,--eh-frame-hdr
    #     Builds the .eh_frame_hdr section so the unwinder can find frame
    #     descriptors via a binary-searchable index.
    #
    #   -lunwind  (followed by -llzma)
    #     Place libunwind ahead of the toolchain's default unwinder
    #     (libgcc_eh) so Crystal's `LibUnwind._Unwind_Backtrace` resolves
    #     to nongnu libunwind, which actually works on static musl. Without
    #     this, libgcc_eh's unwinder is used and produces "???" for every
    #     frame on static Alpine builds (crystal-lang/crystal#4276).
    #
    #     Alpine's libunwind 1.8.1 is built with liblzma support (for
    #     decoding compressed minidebuginfo) and the unwind path pulls in
    #     ELF helper objects that reference `lzma_*`. So we link -llzma
    #     after -lunwind to satisfy those.
    #
    #   -rdynamic / -Wl,--export-dynamic
    #     Adds all symbols (not just used ones) to the dynamic symbol
    #     table. On a static binary, `dladdr` walks this table to map an
    #     IP back to a function name. Without it, even a working unwinder
    #     yields IPs that can't be named.
    #
    #   -Wl,--build-id
    #     Embeds a build-id so the binary's own DWARF lookup (used by
    #     Crystal when the :debug flag is set) can locate the right
    #     debug section.
    DRIVER_LINK_FLAGS = "-no-pie -Wl,-no-pie " \
                        "-Wl,--eh-frame-hdr -Wl,--build-id " \
                        "-rdynamic -Wl,--export-dynamic " \
                        "-lunwind -llzma"

    # The output of a build: a binary per architecture, in `path`
    record Build, path : String, binaries : Hash(String, String) do
      def binary_path(arch : String) : String
        File.join(path, binaries[arch])
      end
    end

    private getter compile_lock = Mutex.new
    private getter compiling = Hash(String, Array(Channel(Nil))).new

    private def initialize
    end

    # Builds the driver for every architecture in `Api.build_arches`, natively
    # for this host and cross-compiled for the other.
    def compile(repository : String, branch : String, source_file : String, commit : String? = nil,
                username : String? = nil, password : String? = nil) : Build
      if (hash = commit) && hash.starts_with?(RECOMPILE_PREFIX)
        commit = hash.lchop(RECOMPILE_PREFIX)
      end

      Api.with_repository(repository, branch, source_file, commit, username, password) do |repo_path|
        _compile(repo_path.path, source_file, (commit || repo_path.commit.hash))
      end
    rescue e : GitRepository::Error
      Log.error { e }
      raise Api::Error::Unauthorized.new(e.message || "")
    rescue ex
      unless ex.is_a?(Api::Error)
        Log.error { ex }
        raise Api::Error.new(ex.message || "")
      end
      raise ex
    end

    private def _compile(repository_path : Path, driver_file : String, commit : String) : Build
      path = repository_path.to_s
      install_shards(path)
      build_script = File.join(path, "src/build.cr")
      raise Api::Error::CompileError.new("Driver file '#{driver_file}' not found") unless File.exists?(File.join(path, driver_file))

      comp_path = File.tempname
      Dir.mkdir_p(comp_path)
      begin
        # every build produces all architectures, so concurrent requests for
        # the same driver and commit wait on each other whatever their arch
        wait_for_compilation(Api.executable_name(driver_file, "build", commit)) do
          binaries = Api.build_arches.to_h do |arch|
            binary = Api.executable_name(driver_file, arch, commit)
            ::Log.with_context(driver: driver_file, arch: arch, commit: commit) do
              build_driver(path, build_script, driver_file, arch, File.join(comp_path, binary))
            end
            {arch, binary}
          end
          Build.new(comp_path, binaries)
        end
      rescue ex
        FileUtils.rm_r(comp_path) rescue nil
        raise ex
      end
    end

    private def build_driver(path : String, build_script : String, driver_file : String, arch : String, binary_path : String) : Nil
      cross = Api.cross_target(arch)
      start = Time.utc
      Log.info { "compiling #{driver_file} for #{arch}#{" (cross-compiled)" if cross}" }

      # Build for clear, fully-symbolized stack traces:
      #   --debug                    emit DWARF debug info
      #   --frame-pointers always    keep frame pointers (no -fomit-frame-pointer at any opt level)
      #   -O1                        light optimization; preserves frames so backtraces don't collapse to "???"
      #                              (--release is intentionally avoided: it enables -O3 + --single-module
      #                               which inlines aggressively and destroys backtrace fidelity)
      # See DRIVER_LINK_FLAGS for the rationale behind the linker flags.
      args = [
        "build",
        "--debug",
        "--error-trace",
        "--no-color",
        "--static",
        "-O1",
        "--frame-pointers", "always",
        "--link-flags", DRIVER_LINK_FLAGS,
        "-o", binary_path,
        build_script,
      ]
      # Cross-compiling emits `<binary_path>.o` and prints the link command
      args.concat({"--cross-compile", "--target", cross.triple}) if cross

      result = RunFrom.run_from(path, "crystal", args, env: {"COMPILE_DRIVER" => driver_file})
      check_build(result, arch)

      if cross
        link = result.output.to_s.lines.reverse_each.find(&.starts_with?("cc "))
        raise Api::Error::CompileError.new("No link command in #{arch} cross-compile output:\n#{result.output}") unless link
        result = RunFrom.run_from(path, "/bin/sh", {"-c", cross.link_command(link)}, env: cross.link_env)
        check_build(result, arch)
      end

      Log.info { "compiling #{driver_file} for #{arch} took #{(Time.utc - start).total_seconds}s" }
    end

    private def check_build(result : RunFrom::Result, arch : String) : Nil
      return if result.status.success?
      output = result.output.to_s
      Log.debug { "#{arch} build failed with #{output}" }
      raise Api::Error::CompileError.new(output)
    end

    private def install_shards(repository_path : String)
      Log.info { "Checking shards" }
      result = RunFrom.run_from(repository_path, "shards", {"--no-color", "check", "--ignore-crystal-version", "--production"})
      output = result.output.to_s
      return if result.status.success? || output.includes?("Dependencies are satisfied")

      # Otherwise install shards
      result = with_shards_cache_lock do
        Log.info { "Installing shards" }
        RunFrom.run_from(repository_path, "shards", {"--no-color", "install", "--ignore-crystal-version", "--production"})
      end
      raise Api::Error::CompileError.new(result.output.to_s) unless result.status.success?
    end

    # The shards cache (git mirrors of every dependency) is shared by all
    # builds. Concurrent `shards install` runs race on it: two installs cloning
    # the same new dependency fail with "destination path ... already exists",
    # and an install can read a mirror that another is still fetching.
    #
    # An exclusive `flock` on a file in the cache serializes installs across
    # fibers, threads and worker processes (`-w`), and is released by the
    # kernel if the holder dies. Each call opens its own file descriptor,
    # which `flock` requires to exclude callers within the same process too.
    # Only the install is serialized, compilation still runs in parallel.
    private def with_shards_cache_lock(&)
      cache = shards_cache_path
      Dir.mkdir_p(cache)
      File.open(File.join(cache, ".placeos-build.lock"), "a") do |lock|
        Log.debug { "waiting for shards cache lock" }
        lock.flock_exclusive { yield }
      end
    end

    # Mirrors how shards resolves its cache directory
    private def shards_cache_path : String
      ENV["SHARDS_CACHE_PATH"]?.presence ||
        ENV["XDG_CACHE_HOME"]?.presence.try { |cache| File.join(cache, "shards") } ||
        File.join(Path.home, ".cache", "shards")
    end

    private def wait_for_compilation(executable : String, &)
      block_compilation(executable)
      yield
    ensure
      unblock_compilation(executable)
    end

    # Blocks if compilation for the executable is in progress
    private def block_compilation(executable : String)
      channel = nil
      compile_lock.synchronize do
        if compiling.has_key? executable
          channel = Channel(Nil).new
          compiling[executable] << channel
        else
          compiling[executable] = [] of Channel(Nil)
        end
      end

      if channel
        channel.receive?
        block_compilation(executable)
      end
    end

    private def unblock_compilation(executable : String)
      compile_lock.synchronize do
        if waiting = compiling.delete(executable)
          waiting.each &.send(nil)
        end
      end
    end
  end
end
