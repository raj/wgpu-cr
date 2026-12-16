{% skip_file if flag?(:windows) %}
require "spec"
require "file_utils"
require "compress/zip"

# scripts/download_wgpu.sh, run in a copy of the repository (in a directory with
# awkward characters), with a fake curl that "downloads" a made-up archive.
private class Sandbox
  getter dir : String

  def self.open(&)
    sandbox = new
    begin
      yield sandbox
    ensure
      FileUtils.rm_rf(sandbox.dir)
    end
  end

  def initialize
    @dir = File.realpath(File.tempname("wgpu it's").tap { |path| Dir.mkdir(path) })
    {"bin", "repo/scripts", "repo/vendor/wgpu-native"}.each { |path| Dir.mkdir_p(path(path)) }
    FileUtils.cp(File.expand_path("../scripts/download_wgpu.sh", __DIR__), path("repo/scripts/download_wgpu.sh"))
    File.write(path("repo/vendor/wgpu-native/VERSION"), "installed before")
    File.open(path("asset.zip"), "w") do |file|
      Compress::Zip::Writer.open(file) do |zip|
        zip.add("lib/libwgpu_native.dylib", "")
        zip.add("lib/libwgpu_native.so", "")
        zip.add("include/webgpu/webgpu.h", "")
      end
    end
    File.write(path("bin/curl"), <<-'SH')
      #!/bin/sh
      while [ "$1" != -o ]; do shift; done
      cp "$(dirname "$0")/../asset.zip" "$2"
      SH
    File.chmod(path("bin/curl"), 0o755)
  end

  def path(relative : String) : String
    File.join(@dir, relative)
  end

  def download(os : String, version : String? = nil) : {Bool, String}
    output = IO::Memory.new
    status = Process.run("bash", [path("repo/scripts/download_wgpu.sh")], output: output, error: output, env: {
      "PATH" => "#{path("bin")}:#{ENV["PATH"]}", "WGPU_NATIVE_OS" => os, "WGPU_NATIVE_ARCH" => "x86_64",
      "WGPU_NATIVE_VERSION" => version, "WGPU_NATIVE_BUILD" => nil, "WGPU_LIB_DIR" => nil, "WGPU_LDFLAGS" => nil,
    })
    {status.success?, output.to_s}
  end

  # The arguments the linker gets from the generated link.cr.
  def linker_arguments : Array(String)
    source = File.read(path("repo/src/wgpu/link.cr"))
    literal = source[/@\[Link\(ldflags: "(.*)"\)\]/, 1]
    flags = literal.gsub(/\\(.)/) { $1 }
    output = IO::Memory.new
    Process.run("printf '%s\\n' #{flags}", shell: true, output: output)
    output.to_s.lines
  end
end

describe "scripts/download_wgpu.sh" do
  it "refuses an archive of the pinned version with another SHA-256" do
    Sandbox.open do |sandbox|
      ok, output = sandbox.download("linux")
      ok.should be_false
      output.should contain("SHA-256")
      File.read(sandbox.path("repo/vendor/wgpu-native/VERSION")).should eq "installed before"
      File.exists?(sandbox.path("repo/src/wgpu/link.cr")).should be_false
    end
  end

  it "warns that another version is not verified" do
    Sandbox.open do |sandbox|
      ok, output = sandbox.download("linux", "v1.2.3.4")
      fail output unless ok
      output.should contain("NOT verified")
      File.read(sandbox.path("repo/vendor/wgpu-native/VERSION")).should eq "v1.2.3.4"
    end
  end

  it "links the library by its path, not by a name any -L could resolve" do
    Sandbox.open do |sandbox|
      {"linux" => "so", "macos" => "dylib"}.each do |os, extension|
        ok, output = sandbox.download(os, "v1.2.3.4")
        fail output unless ok
        lib_dir = sandbox.path("repo/vendor/wgpu-native/lib")
        arguments = sandbox.linker_arguments.reject("-fuse-ld=/usr/bin/ld")
        arguments.should eq ["#{lib_dir}/libwgpu_native.#{extension}", "-Wl,-rpath,#{lib_dir}"]
      end
    end
  end
end
