require "spec"
require "../src/wgpu"
require "./spec_helper"

# Mistakes wgpu-native answers by aborting the process (or by leaving broken
# state behind), which the object layer must report as exceptions instead.

private alias BufferUsage = LibWGPU::BufferUsage
private alias TextureUsage = LibWGPU::TextureUsage

private def with_device(& : WGPU::Device ->)
  WGPU::Instance.new do |instance|
    instance.request_adapter { |adapter| adapter.request_device { |device| yield device } }
  end
end

private def invalid_buffer(device : WGPU::Device) : Nil
  desc = LibWGPU::BufferDescriptor.new(size: 4, usage: BufferUsage::MapRead | BufferUsage::MapWrite)
  LibWGPU.buffer_release(LibWGPU.device_create_buffer(device, pointerof(desc)))
end

private def leave_error_scope(device : WGPU::Device)
  device.error_scope { return 1 }
end

describe WGPU::Buffer do
  it "refuses mapped ranges that were not mapped" do
    with_device do |device|
      buffer = device.create_buffer(32, BufferUsage::MapRead | BufferUsage::CopyDst)
      expect_raises(WGPU::ValidationError, /not mapped/) { buffer.const_mapped_range }
      expect_raises(WGPU::ValidationError, /not mapped/) { buffer.mapped_range }

      buffer.map_read(8, 16)
      buffer.const_mapped_range(8, 16).size.should eq 16
      buffer.const_mapped_range(16, 8).size.should eq 8
      expect_raises(WGPU::ValidationError, /multiple of 8/) { buffer.const_mapped_range(12, 4) }
      expect_raises(WGPU::ValidationError, /multiple of 4/) { buffer.read_mapped(8, 3) }
      {% for range in [{0, 8}, {16, 16}, {24, 4}, {8, -4}] %}
        expect_raises(WGPU::ValidationError, /outside/) { buffer.const_mapped_range({{ range[0] }}, {{ range[1] }}) }
      {% end %}

      buffer.unmap
      expect_raises(WGPU::ValidationError, /not mapped/) { buffer.const_mapped_range(8, 16) }
    end
  end

  it "checks the range of a buffer mapped at creation" do
    with_device do |device|
      buffer = device.create_buffer(16, BufferUsage::CopySrc, mapped_at_creation: true)
      buffer.write_mapped(Slice[1_u32, 2_u32], offset: 8)
      expect_raises(WGPU::ValidationError, /outside/) { buffer.write_mapped(Slice[1_u32, 2_u32], offset: 16) }
      buffer.unmap
    end
  end
end

describe "WGPU::Device error scopes" do
  it "closes the scope when the block is left early" do
    with_device do |device|
      [1].each { device.error_scope { break } }
      leave_error_scope(device).should eq 1

      # An error in a leaked scope would be swallowed there: it must reach this one.
      device.push_error_scope
      [1].each { device.error_scope { break } }
      invalid_buffer(device)
      device.pop_error_scope.should be_a WGPU::ValidationError

      expect_raises(WGPU::ValidationError) do
        [1].each { device.error_scope { invalid_buffer(device); break } }
      end
    end
  end

  it "refuses to pop a scope that was not pushed" do
    with_device do |device|
      expect_raises(WGPU::Error, /no error scope/) { device.pop_error_scope }
      device.push_error_scope
      device.pop_error_scope.should be_nil
      expect_raises(WGPU::Error, /no error scope/) { device.pop_error_scope }
    end
  end
end

private def texture(device : WGPU::Device) : WGPU::Texture
  device.create_texture(4, 4, format: LibWGPU::TextureFormat::RGBA8Unorm,
    usage: TextureUsage::RenderAttachment | TextureUsage::TextureBinding | TextureUsage::CopySrc | TextureUsage::CopyDst)
end

# Records commands using a texture, destroys it, and submits them.
private def submit_destroyed(device : WGPU::Device, texture = texture(device), & : WGPU::CommandEncoder, WGPU::Texture ->)
  encoder = device.create_command_encoder
  yield encoder, texture
  commands = encoder.finish
  texture.destroy
  expect_raises(WGPU::ValidationError, /Texture.* was destroyed/) { device.queue.submit(commands) }
end

describe "WGPU::Queue#submit" do
  it "refuses commands whose texture was destroyed" do
    with_device do |device|
      buffer = device.create_buffer(1024, BufferUsage::CopySrc | BufferUsage::CopyDst)
      submit_destroyed(device) { |encoder, texture| encoder.copy_buffer_to_texture(buffer, texture, bytes_per_row: 256) }
      submit_destroyed(device) { |encoder, texture| encoder.copy_texture_to_buffer(texture, buffer, bytes_per_row: 256) }
      submit_destroyed(device) do |encoder, texture|
        encoder.begin_render_pass([WGPU::ColorAttachment.new(texture.create_view)]) { }
      end

      resolved = texture(device)
      multisampled = device.create_texture(4, 4, format: LibWGPU::TextureFormat::RGBA8Unorm,
        usage: TextureUsage::RenderAttachment, sample_count: 4)
      submit_destroyed(device, resolved) do |encoder, target|
        encoder.begin_render_pass([WGPU::ColorAttachment.new(multisampled.create_view, resolve_target: target.create_view)]) { }
      end

      depth = device.create_texture(4, 4, format: LibWGPU::TextureFormat::Depth32Float, usage: TextureUsage::RenderAttachment)
      submit_destroyed(device, depth) do |encoder, target|
        encoder.begin_render_pass([] of WGPU::ColorAttachment, WGPU::DepthStencilAttachment.new(target.create_view)) { }
      end
    end
  end

  it "refuses commands binding a destroyed texture" do
    with_device do |device|
      shader = device.create_shader_module(<<-WGSL)
        @group(0) @binding(0) var image : texture_2d<f32>;
        @group(0) @binding(1) var<storage, read_write> output : vec4<f32>;
        @compute @workgroup_size(1) fn main() { output = textureLoad(image, vec2<u32>(0, 0), 0); }
        WGSL
      pipeline = device.create_compute_pipeline(shader)
      output = device.create_buffer(16, BufferUsage::Storage)
      bound = texture(device)
      group = device.create_bind_group(pipeline.bind_group_layout(0), {0 => bound.create_view, 1 => output})
      device.dispatch(pipeline, group, 1)
      submit_destroyed(device, bound) do |encoder, _|
        encoder.begin_compute_pass do |pass|
          pass.set_pipeline(pipeline)
          pass.set_bind_group(0, group)
          pass.dispatch_workgroups(1)
        end
      end
      expect_raises(WGPU::ValidationError, /destroyed/) { device.dispatch(pipeline, group, 1) }
    end
  end

  it "refuses the same command buffer twice" do
    with_device do |device|
      commands = device.create_command_encoder.finish
      expect_raises(WGPU::ValidationError, /given twice/) { device.queue.submit(commands, commands) }
      commands = device.create_command_encoder.finish
      expect_raises(WGPU::ValidationError, /given twice/) { device.queue.submit_for_index(commands, commands) }
      device.queue.submit(device.create_command_encoder.finish, device.create_command_encoder.finish)
    end
  end
end

describe "WGPU.create_buffer_with_data" do
  it "refuses data wgpu cannot upload" do
    with_device do |device|
      expect_raises(WGPU::ValidationError, /multiple of 4 bytes/) do
        WGPU.create_buffer_with_data(device.to_unsafe, Slice[1_u8, 2_u8, 3_u8], BufferUsage::Storage)
      end

      before = WGPU.generate_report(device.instance.to_unsafe).hub.buffers.num_allocated
      expect_raises(WGPU::ValidationError) { device.create_buffer_with_data(Slice[1_u8, 2_u8, 3_u8], BufferUsage::Storage) }
      WGPU.generate_report(device.instance.to_unsafe).hub.buffers.num_allocated.should eq before
    end
  end
end

describe "WGPU::Adapter#request_device" do
  it "takes the adapter's limits when only native ones are given" do
    WGPU::Instance.new do |instance|
      instance.request_adapter do |adapter|
        adapter.request_device(native_limits: LibWGPU::NativeLimits.new) do |device|
          device.limits.max_bind_groups.should eq adapter.limits.max_bind_groups
        end
      end
    end
  end
end
