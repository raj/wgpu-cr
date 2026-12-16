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
