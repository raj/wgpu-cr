# A real surface without a window: only Metal can make one (from a bare CAMetalLayer).
# On Linux the windowed examples cover the surface path in CI.
{% skip_file unless flag?(:darwin) %}

require "spec"
require "../src/wgpu"
require "./spec_helper"

@[Link(framework: "QuartzCore")]
@[Link("objc")]
lib LibObjCSpec
  fun objc_getClass(name : LibC::Char*) : Void*
  fun sel_registerName(name : LibC::Char*) : Void*
  fun objc_msgSend(receiver : Void*, selector : Void*) : Void*
end

private def with_surface(& : WGPU::Surface, WGPU::Device, LibWGPU::TextureFormat ->)
  layer = LibObjCSpec.objc_msgSend(LibObjCSpec.objc_getClass("CAMetalLayer"), LibObjCSpec.sel_registerName("new"))
  WGPU::Instance.new do |instance|
    surface = instance.create_surface(metal_layer: layer)
    instance.request_adapter(surface).use do |adapter|
      adapter.request_device do |device|
        surface.use { yield surface, device, surface.capabilities(adapter).formats.first }
      end
    end
  end
end

describe WGPU::Surface do
  it "refuses configurations the surface does not support" do
    with_surface do |surface, device, format|
      expect_raises(WGPU::ValidationError, /invalid size 0x64/) { surface.configure(device, format, 0, 64) }
      expect_raises(WGPU::ValidationError, /invalid size/) { surface.configure(device, format, 64, 1_000_000) }
      expect_raises(WGPU::ValidationError, /format R8Unorm/) do
        surface.configure(device, LibWGPU::TextureFormat::R8Unorm, 64, 64)
      end
      expect_raises(WGPU::ValidationError, /present mode FifoRelaxed/) do
        surface.configure(device, format, 64, 64, present_mode: LibWGPU::PresentMode::FifoRelaxed)
      end
      expect_raises(WGPU::ValidationError, /alpha mode Inherit/) do
        surface.configure(device, format, 64, 64, alpha_mode: LibWGPU::CompositeAlphaMode::Inherit)
      end
      expect_raises(WGPU::ValidationError, /view format R8Unorm/) do
        surface.configure(device, format, 64, 64, view_formats: [LibWGPU::TextureFormat::R8Unorm])
      end

      surface.configure(device, LibWGPU::TextureFormat::BGRA8Unorm, 64, 64,
        view_formats: [LibWGPU::TextureFormat::BGRA8UnormSrgb])
    end
  end

  it "refuses to acquire or reconfigure while a texture is acquired" do
    with_surface do |surface, device, format|
      surface.configure(device, format, 64, 64)
      texture = surface.current_texture.not_nil!
      expect_raises(WGPU::ValidationError, /presented or released/) { surface.configure(device, format, 32, 32) }
      expect_raises(WGPU::ValidationError, /presented or released/) { surface.current_texture }

      # Presenting gives it back, even before the wrapper is released…
      surface.present
      surface.configure(device, format, 32, 32)
      texture.release

      # … so does releasing it, or unconfiguring the surface.
      surface.current_texture.not_nil!.release
      surface.configure(device, format, 16, 16)
      surface.current_texture.not_nil!
      surface.unconfigure
      surface.configure(device, format, 8, 8)
      surface.current_texture.not_nil!.width.should eq 8
    end
  end

  it "accepts textures released late" do
    with_surface do |surface, device, format|
      surface.configure(device, format, 64, 64)
      old = surface.current_texture.not_nil!
      surface.present
      current = surface.current_texture.not_nil!
      old.release # must not give `current` back
      current.create_view.release
      surface.present
      surface.release
      current.release
    end
  end
end
