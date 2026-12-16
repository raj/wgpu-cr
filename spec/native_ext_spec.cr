require "./spec_helper"

# Specs for the wgpu-native extensions from wgpu.h (generated into
# LibWGPU alongside webgpu.h, plus the object-layer wrappers on top).
# The ABI sizes below are the C truth for the vendored v29.0.1.1 headers
# on a 64-bit target (same convention as the guesses in wgpu_spec.cr):
# if a wgpu-native bump changes a native struct, these fail loudly
# instead of corrupting arguments at runtime.

private NATIVE_EXT_FORMAT = LibWGPU::TextureFormat::RGBA8Unorm

# The backend wgpu-native offers on this platform.
{% if flag?(:darwin) %}
  private NATIVE_EXT_BACKEND      = LibWGPU::InstanceBackend::Metal
  private NATIVE_EXT_BACKEND_TYPE = LibWGPU::BackendType::Metal
{% elsif flag?(:windows) %}
  private NATIVE_EXT_BACKEND      = LibWGPU::InstanceBackend::DX12
  private NATIVE_EXT_BACKEND_TYPE = LibWGPU::BackendType::D3D12
{% else %}
  private NATIVE_EXT_BACKEND      = LibWGPU::InstanceBackend::Vulkan
  private NATIVE_EXT_BACKEND_TYPE = LibWGPU::BackendType::Vulkan
{% end %}

private NATIVE_EXT_TRIANGLE_WGSL = <<-W
  @vertex fn vs_main(@builtin(vertex_index) i: u32) -> @builtin(position) vec4<f32> {
    var p = array<vec2<f32>, 3>(vec2<f32>(0.0, 0.5), vec2<f32>(-0.5, -0.5), vec2<f32>(0.5, -0.5));
    return vec4<f32>(p[i], 0.0, 1.0);
  }
  @fragment fn fs_main() -> @location(0) vec4<f32> { return vec4<f32>(1.0, 0.0, 0.0, 1.0); }
  W

private def native_ext_render_target(device : WGPU::Device) : WGPU::Texture
  device.create_texture(64, 64, format: NATIVE_EXT_FORMAT,
    usage: LibWGPU::TextureUsage::RenderAttachment | LibWGPU::TextureUsage::CopySrc)
end

private def native_ext_read_pixels(device : WGPU::Device, texture : WGPU::Texture) : Bytes
  staging = device.create_buffer(256 * 64, LibWGPU::BufferUsage::MapRead | LibWGPU::BufferUsage::CopyDst)
  encoder = device.create_command_encoder
  encoder.copy_texture_to_buffer(texture, staging, bytes_per_row: 256)
  device.queue.submit(encoder.finish)
  staging.map_read(&.dup).tap { staging.release }
end

private def native_ext_pixel(pixels : Bytes, x : Int, y : Int) : {Int32, Int32, Int32, Int32}
  i = (y * 64 + x) * 4
  {pixels[i].to_i, pixels[i + 1].to_i, pixels[i + 2].to_i, pixels[i + 3].to_i}
end

private def native_ext_triangle_pipeline(device : WGPU::Device)
  shader = device.create_shader_module(NATIVE_EXT_TRIANGLE_WGSL)
  pipeline = device.create_render_pipeline(
    WGPU::VertexState.new(shader, "vs_main"),
    WGPU::FragmentState.new(shader, [WGPU::ColorTargetState.new(NATIVE_EXT_FORMAT)], "fs_main"))
  {shader, pipeline}
end

# An indexed pipeline (vertex positions from a buffer) for the indexed
# multi-draw variants.
private def native_ext_indexed_pipeline(device : WGPU::Device)
  wgsl = <<-W
    @vertex fn vs_main(@location(0) p: vec2<f32>) -> @builtin(position) vec4<f32> { return vec4<f32>(p, 0.0, 1.0); }
    @fragment fn fs_main() -> @location(0) vec4<f32> { return vec4<f32>(1.0, 0.0, 0.0, 1.0); }
    W
  shader = device.create_shader_module(wgsl)
  layout = WGPU::VertexBufferLayout.new(8, [WGPU::VertexAttribute.new(LibWGPU::VertexFormat::Float32x2, 0, 0)])
  pipeline = device.create_render_pipeline(
    WGPU::VertexState.new(shader, "vs_main", [layout]),
    WGPU::FragmentState.new(shader, [WGPU::ColorTargetState.new(NATIVE_EXT_FORMAT)], "fs_main"))
  vertices = device.create_buffer_with_data(
    Slice[0f32, 0.5f32, -0.5f32, -0.5f32, 0.5f32, -0.5f32], LibWGPU::BufferUsage::Vertex)
  # Padded to 8 bytes: uploads must respect the 4-byte copy alignment.
  indices = device.create_buffer_with_data(
    Slice[0u16, 1u16, 2u16, 0u16], LibWGPU::BufferUsage::Index)
  {shader, pipeline, vertices, indices}
end

describe "wgpu.h native extensions (FFI)" do
  it "merges extension enum values into the standard enums they extend" do
    # The values must be assignable where the standard type is expected:
    # SType chain headers, FeatureName feature lists, texture formats…
    LibWGPU::SType::DeviceExtras.value.should eq 0x00030001
    LibWGPU::SType::InstanceExtras.value.should eq 0x00030004
    LibWGPU::SType::SamplerDescriptorExtras.value.should eq 0x0003000B
    LibWGPU::FeatureName::Immediates.value.should eq 0x00030001
    LibWGPU::FeatureName::MultiDrawIndirectCount.value.should eq 0x00030004
    LibWGPU::FeatureName::ClearTexture.value.should eq 0x00030016
    LibWGPU::TextureFormat::NV12.value.should eq 0x00030007
    LibWGPU::TextureFormat::P010.value.should eq 0x00030008
    LibWGPU::AddressMode::ClampToBorder.value.should eq 0x00000004
    LibWGPU::QueryType::PipelineStatistics.value.should eq 0x00030000
    LibWGPU::SurfaceGetCurrentTextureStatus::Occluded.value.should eq 0x00030001
    # `Surface#current_texture` branches on this predicate (nil instead of
    # raising) when the window is occluded — see surface.cr.
    LibWGPU::SurfaceGetCurrentTextureStatus::Occluded.occluded?.should be_true
    LibWGPU::SurfaceGetCurrentTextureStatus::Timeout.occluded?.should be_false
  end

  it "exposes the native-only enums, bitflags and scalar alias" do
    LibWGPU::LogLevel::Warn.value.should eq 2
    LibWGPU::PolygonMode::Line.value.should eq 1
    LibWGPU::PipelineStatisticName::VertexShaderInvocations.value.should eq 0
    LibWGPU::NativeDisplayHandleType::Wayland.value.should eq 3

    LibWGPU::InstanceBackend::Vulkan.value.should eq 1_u64
    LibWGPU::InstanceBackend::Primary.value.should eq 45_u64 # 1<<0 | 1<<2 | 1<<3 | 1<<5
    # The C `..._All = 0` ("all backends"): Crystal autogenerates ::All as
    # the union of members, hence the AllBackends name for the zero value.
    LibWGPU::InstanceBackend::AllBackends.value.should eq 0_u64
    LibWGPU::InstanceFlag::Validation.value.should eq 2_u64
    LibWGPU::InstanceFlag::WithEnv.value.should eq(1_u64 << 27)
    LibWGPU::ShaderRuntimeChecks::BoundsChecks.value.should eq 1_u64

    sizeof(LibWGPU::SubmissionIndex).should eq 8
  end

  it "keeps the native structs' ABI sizes matching wgpu.h" do
    sizeof(LibWGPU::InstanceExtras).should eq 112
    sizeof(LibWGPU::DeviceExtras).should eq 32
    sizeof(LibWGPU::NativeLimits).should eq 32
    sizeof(LibWGPU::ShaderSourceGLSL).should eq 56
    sizeof(LibWGPU::ShaderModuleDescriptorSpirV).should eq 32
    sizeof(LibWGPU::RegistryReport).should eq 32
    sizeof(LibWGPU::HubReport).should eq 544
    sizeof(LibWGPU::GlobalReport).should eq 576
    sizeof(LibWGPU::InstanceEnumerateAdapterOptions).should eq 16
    sizeof(LibWGPU::BindGroupEntryExtras).should eq 64
    sizeof(LibWGPU::BindGroupLayoutEntryExtras).should eq 24
    sizeof(LibWGPU::QuerySetDescriptorExtras).should eq 32
    sizeof(LibWGPU::SurfaceConfigurationExtras).should eq 24
    sizeof(LibWGPU::PrimitiveStateExtras).should eq 24
    sizeof(LibWGPU::SamplerDescriptorExtras).should eq 24
    sizeof(LibWGPU::ImageSubresourceRange).should eq 20
    # Tagged union: enum (4) + padding (4) + largest variant (16).
    sizeof(LibWGPU::XlibDisplayHandle).should eq 16
    sizeof(LibWGPU::WaylandDisplayHandle).should eq 8
    sizeof(LibWGPU::NativeDisplayHandleData).should eq 16
    sizeof(LibWGPU::NativeDisplayHandle).should eq 24

    alignof(LibWGPU::InstanceExtras).should eq 8
    # The scalar alias is usable where a submission index is expected.
    idx = LibWGPU::SubmissionIndex.new(7)
    idx.should eq 7_u64
  end

  it "reports its own version (wgpuGetVersion matches the pinned release)" do
    WGPU.native_version_code.should eq 0x1D000101_u32 # v29.0.1.1, MSB-first
    WGPU.native_version_parts.should eq({29_u32, 0_u32, 1_u32, 1_u32})
  end
end

describe "wgpu.h native extensions (object layer)" do
  it "creates an instance with InstanceExtras and enumerates adapters" do
    extras = LibWGPU::InstanceExtras.new
    extras.backends = NATIVE_EXT_BACKEND
    WGPU::Instance.new(extras) do |instance|
      adapters = instance.enumerate_adapters
      begin
        adapters.size.should be >= 1
        adapters.each { |a| a.info.backend_type.should eq NATIVE_EXT_BACKEND_TYPE }
        same = instance.enumerate_adapters(NATIVE_EXT_BACKEND)
        begin
          same.size.should eq adapters.size
        ensure
          same.each { |a| a.release }
        end
      ensure
        adapters.each { |a| a.release }
      end
    end
  end

  it "answers native-feature queries through the merged FeatureName" do
    WGPU::Instance.new do |instance|
      instance.request_adapter do |adapter|
        adapter.has_feature?(LibWGPU::FeatureName::MultiDrawIndirectCount).should be_a(Bool)
        adapter.has_feature?(LibWGPU::FeatureName::Immediates).should be_a(Bool)
        adapter.request_device do |device|
          device.has_feature?(LibWGPU::FeatureName::ClearTexture).should be_a(Bool)
        end
      end
    end
  end

  it "polls, submits for index, and reads queue/report/debugger state" do
    WGPU::Instance.new do |instance|
      instance.request_adapter do |adapter|
        adapter.request_device do |device|
          device.queue.timestamp_period.should be > 0.0_f32

          encoder = device.create_command_encoder
          index = device.queue.submit_for_index(encoder.finish)
          device.poll(wait: true, submission_index: index).should be_true
          device.poll.should be_true # idle queue: empty

          report = WGPU.generate_report(instance.to_unsafe)
          report.hub.devices.num_allocated.to_i.should be >= 1

          started = device.start_graphics_debugger_capture
          started.should be_a(Bool)
          device.stop_graphics_debugger_capture if started

          # Borrowed Metal handles: a pointer on Metal, null elsewhere —
          # either way a well-typed Pointer(Void) on this platform.
          device.native_metal_device.should be_a(Pointer(Void))
          device.queue.native_metal_command_queue.should be_a(Pointer(Void))
        end
      end
    end
  end

  it "creates trusted and GLSL shader modules" do
    WGPU::Instance.new do |instance|
      instance.request_adapter do |adapter|
        adapter.request_device do |device|
          device.create_shader_module_trusted(
            "@compute @workgroup_size(1) fn main() {}",
            LibWGPU::ShaderRuntimeChecks::BoundsChecks) { |_| }

          device.create_shader_module_glsl(
            "#version 450\nlayout(local_size_x = 1) in; void main() {}",
            LibWGPU::ShaderStage::Compute) { |_| }
        end
      end
    end
  end

  it "clears a texture to zero (with the ClearTexture feature enabled)" do
    WGPU::Instance.new do |instance|
      instance.request_adapter do |adapter|
        if adapter.has_feature?(LibWGPU::FeatureName::ClearTexture)
          adapter.request_device(required_features: [LibWGPU::FeatureName::ClearTexture]) do |device|
            device.has_feature?(LibWGPU::FeatureName::ClearTexture).should be_true
            tex = device.create_texture(4, 1, format: LibWGPU::TextureFormat::RGBA8Unorm,
              usage: LibWGPU::TextureUsage::CopyDst | LibWGPU::TextureUsage::CopySrc | LibWGPU::TextureUsage::TextureBinding)
            begin
              tex.native_metal_texture.should be_a(Pointer(Void))
              device.queue.write_texture(tex, Bytes.new(16, 0xFF_u8), bytes_per_row: 16)
              encoder = device.create_command_encoder
              encoder.clear_texture(tex)
              device.queue.submit(encoder.finish)

              staging = device.create_buffer(256,
                LibWGPU::BufferUsage::CopySrc | LibWGPU::BufferUsage::CopyDst)
              begin
                enc2 = device.create_command_encoder
                enc2.copy_texture_to_buffer(tex, staging, bytes_per_row: 256, width: 4, height: 1)
                device.queue.submit(enc2.finish)
                device.read_buffer(staging, 16).to_a.should eq(Array.new(16, 0))
              ensure
                staging.release
              end
            ensure
              tex.release
            end
          end
        end
      end
    end
  end

  it "multi-draws indirectly, with a literal and a buffer-fed count" do
    WGPU::Instance.new do |instance|
      instance.request_adapter do |adapter|
        adapter.request_device do |device|
          target = native_ext_render_target(device)
          shader, pipeline = native_ext_triangle_pipeline(device)
          begin
            # One DrawIndirect entry: 3 vertices, 1 instance.
            args = device.create_buffer_with_data(
              Slice[3u32, 1u32, 0u32, 0u32], LibWGPU::BufferUsage::Indirect)
            begin
              encoder = device.create_command_encoder
              encoder.begin_render_pass([WGPU::ColorAttachment.new(target.create_view)]) do |pass|
                pass.set_pipeline(pipeline)
                pass.multi_draw_indirect(args, 1)
              end
              device.queue.submit(encoder.finish)
              pixels = native_ext_read_pixels(device, target)
              native_ext_pixel(pixels, 32, 32).should eq({255, 0, 0, 255})
            ensure
              args.release
            end

            if adapter.has_feature?(LibWGPU::FeatureName::MultiDrawIndirectCount)
              adapter.request_device(required_features: [LibWGPU::FeatureName::MultiDrawIndirectCount]) do |count_device|
                # Sized for max_count (2) entries: wgpu validates the
                # indirect range against the maximum, not the runtime count.
                args2 = count_device.create_buffer_with_data(
                  Slice[3u32, 1u32, 0u32, 0u32, 3u32, 1u32, 0u32, 0u32], LibWGPU::BufferUsage::Indirect)
                count_buffer = count_device.create_buffer_with_data(
                  Slice[1u32], LibWGPU::BufferUsage::Indirect)
                target2 = native_ext_render_target(count_device)
                begin
                  shader2, pipeline2 = native_ext_triangle_pipeline(count_device)
                  begin
                    enc = count_device.create_command_encoder
                    enc.begin_render_pass([WGPU::ColorAttachment.new(target2.create_view)]) do |pass|
                      pass.set_pipeline(pipeline2)
                      pass.multi_draw_indirect_count(args2, count_buffer, 2)
                    end
                    count_device.queue.submit(enc.finish)
                    pixels = native_ext_read_pixels(count_device, target2)
                    native_ext_pixel(pixels, 32, 32).should eq({255, 0, 0, 255})
                  ensure
                    pipeline2.release
                    shader2.release
                  end
                ensure
                  target2.release
                  args2.release
                  count_buffer.release
                end
              end
            end
          ensure
            pipeline.release
            shader.release
            target.release
          end
        end
      end
    end
  end

  it "multi-draws indexed indirectly, with a literal and a buffer-fed count" do
    WGPU::Instance.new do |instance|
      instance.request_adapter do |adapter|
        adapter.request_device do |device|
          target = native_ext_render_target(device)
          shader, pipeline, vertices, indices = native_ext_indexed_pipeline(device)
          begin
            # One DrawIndexedIndirect entry (20 bytes): 3 indices, 1 instance.
            args = device.create_buffer_with_data(
              Slice[3u32, 1u32, 0u32, 0u32, 0u32], LibWGPU::BufferUsage::Indirect)
            begin
              encoder = device.create_command_encoder
              encoder.begin_render_pass([WGPU::ColorAttachment.new(target.create_view)]) do |pass|
                pass.set_pipeline(pipeline)
                pass.set_vertex_buffer(0, vertices)
                pass.set_index_buffer(indices, LibWGPU::IndexFormat::Uint16)
                pass.multi_draw_indexed_indirect(args, 1)
              end
              device.queue.submit(encoder.finish)
              pixels = native_ext_read_pixels(device, target)
              native_ext_pixel(pixels, 32, 32).should eq({255, 0, 0, 255})
            ensure
              args.release
            end

            if adapter.has_feature?(LibWGPU::FeatureName::MultiDrawIndirectCount)
              adapter.request_device(required_features: [LibWGPU::FeatureName::MultiDrawIndirectCount]) do |count_device|
                target2 = native_ext_render_target(count_device)
                shader2, pipeline2, vertices2, indices2 = native_ext_indexed_pipeline(count_device)
                # Sized for max_count (2) entries of 20 bytes.
                args2 = count_device.create_buffer_with_data(
                  Slice[3u32, 1u32, 0u32, 0u32, 0u32, 3u32, 1u32, 0u32, 0u32, 0u32], LibWGPU::BufferUsage::Indirect)
                count_buffer = count_device.create_buffer_with_data(
                  Slice[1u32], LibWGPU::BufferUsage::Indirect)
                begin
                  enc = count_device.create_command_encoder
                  enc.begin_render_pass([WGPU::ColorAttachment.new(target2.create_view)]) do |pass|
                    pass.set_pipeline(pipeline2)
                    pass.set_vertex_buffer(0, vertices2)
                    pass.set_index_buffer(indices2, LibWGPU::IndexFormat::Uint16)
                    pass.multi_draw_indexed_indirect_count(args2, count_buffer, 2)
                  end
                  count_device.queue.submit(enc.finish)
                  pixels = native_ext_read_pixels(count_device, target2)
                  native_ext_pixel(pixels, 32, 32).should eq({255, 0, 0, 255})
                ensure
                  args2.release
                  count_buffer.release
                  vertices2.release
                  indices2.release
                  pipeline2.release
                  shader2.release
                  target2.release
                end
              end
            end
          ensure
            vertices.release
            indices.release
            pipeline.release
            shader.release
            target.release
          end
        end
      end
    end
  end
end
