require "./spec_helper"

# Specs for the remaining wgpu.h extras object wrappers: immediates,
# primitive-state extras, sampler border color, required/native limits,
# binding arrays, surface configuration extras (compile-only, see
# examples/triangle_oo.cr), and typed display handles.

private EXT_FORMAT = LibWGPU::TextureFormat::RGBA8Unorm

private EXT_TRIANGLE_WGSL = <<-W
  @vertex fn vs_main(@builtin(vertex_index) i: u32) -> @builtin(position) vec4<f32> {
    var p = array<vec2<f32>, 3>(vec2<f32>(0.0, 0.5), vec2<f32>(-0.5, -0.5), vec2<f32>(0.5, -0.5));
    return vec4<f32>(p[i], 0.0, 1.0);
  }
  @fragment fn fs_main() -> @location(0) vec4<f32> { return vec4<f32>(1.0, 0.0, 0.0, 1.0); }
  W

private def ext_target(device : WGPU::Device) : WGPU::Texture
  device.create_texture(64, 64, format: EXT_FORMAT,
    usage: LibWGPU::TextureUsage::RenderAttachment | LibWGPU::TextureUsage::CopySrc)
end

private def ext_center_pixel(device : WGPU::Device, texture : WGPU::Texture) : {Int32, Int32, Int32, Int32}
  staging = device.create_buffer(256 * 64, LibWGPU::BufferUsage::MapRead | LibWGPU::BufferUsage::CopyDst)
  encoder = device.create_command_encoder
  encoder.copy_texture_to_buffer(texture, staging, bytes_per_row: 256)
  device.queue.submit(encoder.finish)
  pixels = staging.map_read(&.dup)
  staging.release
  i = (32 * 64 + 32) * 4
  {pixels[i].to_i, pixels[i + 1].to_i, pixels[i + 2].to_i, pixels[i + 3].to_i}
end

private def ext_supported(adapter : WGPU::Adapter, *features : LibWGPU::FeatureName) : Array(LibWGPU::FeatureName)
  features.select { |f| adapter.has_feature?(f) }
end

describe "wgpu.h extras object wrappers" do
  it "builds typed native display handles" do
    none = WGPU.native_display_handle_none
    none.type_.should eq LibWGPU::NativeDisplayHandleType::None

    xlib = WGPU.native_display_handle_xlib(Pointer(Void).new(0x1234_u64), 3)
    xlib.type_.should eq LibWGPU::NativeDisplayHandleType::Xlib
    xlib.data.xlib.screen.should eq 3
    xlib.data.xlib.display.should eq Pointer(Void).new(0x1234_u64)

    xcb = WGPU.native_display_handle_xcb(Pointer(Void).new(0x55_u64), 1)
    xcb.type_.should eq LibWGPU::NativeDisplayHandleType::Xcb
    xcb.data.xcb.screen.should eq 1

    wayland = WGPU.native_display_handle_wayland(Pointer(Void).new(0x99_u64))
    wayland.type_.should eq LibWGPU::NativeDisplayHandleType::Wayland
    wayland.data.wayland.display.should eq Pointer(Void).new(0x99_u64)
  end

  it "creates immediates in compute passes" do
    WGPU::Instance.new do |instance|
      instance.request_adapter do |adapter|
        feats = ext_supported(adapter, LibWGPU::FeatureName::Immediates)
        if feats.includes?(LibWGPU::FeatureName::Immediates)
          # NB: the adapter limits must be passed through — a default
          # device zeroes max_immediate_size, and layout creation then
          # rejects any immediate block.
          adapter.request_device(required_features: feats, required_limits: adapter.limits) do |device|
            wgsl = "var<immediate> imm: f32; @group(0) @binding(0) var<storage, read_write> d: array<f32>; @compute @workgroup_size(1) fn main(@builtin(global_invocation_id) g: vec3<u32>) { d[g.x] = imm; }"
            shader = device.create_shader_module(wgsl)
            bgl = device.create_bind_group_layout([WGPU::LayoutEntry.buffer(0, LibWGPU::ShaderStage::Compute, LibWGPU::BufferBindingType::Storage)])
            layout = device.create_pipeline_layout([bgl], immediate_size: 4)
            pipeline = device.create_compute_pipeline(shader, layout: layout)
            buf = device.create_buffer_with_data(Slice[0f32], LibWGPU::BufferUsage::Storage | LibWGPU::BufferUsage::CopySrc)
            bind_group = device.create_bind_group(pipeline.bind_group_layout(0), {0 => buf})
            begin
              enc = device.create_command_encoder
              enc.begin_compute_pass do |pass|
                pass.set_pipeline(pipeline)
                pass.set_bind_group(0, bind_group)
                pass.set_immediates(Slice[42f32])
                pass.dispatch_workgroups(1)
              end
              device.queue.submit(enc.finish)
              device.read_buffer(buf).unsafe_slice_of(Float32).to_a.should eq [42.0_f32]
            ensure
              bind_group.release
              buf.release
              pipeline.release
              layout.release
              bgl.release
              shader.release
            end
          end
        end
      end
    end
  end

  it "draws wireframe with PrimitiveStateExtras and filled with conservative rasterization" do
    WGPU::Instance.new do |instance|
      instance.request_adapter do |adapter|
        feats = ext_supported(adapter, LibWGPU::FeatureName::PolygonModeLine,
          LibWGPU::FeatureName::ConservativeRasterization)
        unless feats.empty?
          adapter.request_device(required_features: feats) do |device|
            target = ext_target(device)
            shader = device.create_shader_module(EXT_TRIANGLE_WGSL)
            begin
              if feats.includes?(LibWGPU::FeatureName::PolygonModeLine)
                prim = WGPU::PrimitiveState.new(polygon_mode: LibWGPU::PolygonMode::Line)
                pipeline = device.create_render_pipeline(
                  WGPU::VertexState.new(shader, "vs_main"),
                  WGPU::FragmentState.new(shader, [WGPU::ColorTargetState.new(EXT_FORMAT)], "fs_main"),
                  primitive: prim)
                begin
                  enc = device.create_command_encoder
                  enc.begin_render_pass([WGPU::ColorAttachment.new(target.create_view, clear_value: {0.0, 0.0, 1.0, 1.0})]) do |pass|
                    pass.set_pipeline(pipeline)
                    pass.draw(3)
                  end
                  device.queue.submit(enc.finish)
                  # Line mode: the triangle interior stays at the clear color.
                  ext_center_pixel(device, target).should eq({0, 0, 255, 255})
                ensure
                  pipeline.release
                end
              end

              if feats.includes?(LibWGPU::FeatureName::ConservativeRasterization)
                prim = WGPU::PrimitiveState.new(conservative: true)
                pipeline = device.create_render_pipeline(
                  WGPU::VertexState.new(shader, "vs_main"),
                  WGPU::FragmentState.new(shader, [WGPU::ColorTargetState.new(EXT_FORMAT)], "fs_main"),
                  primitive: prim)
                begin
                  enc = device.create_command_encoder
                  enc.begin_render_pass([WGPU::ColorAttachment.new(target.create_view, clear_value: {0.0, 0.0, 1.0, 1.0})]) do |pass|
                    pass.set_pipeline(pipeline)
                    pass.draw(3)
                  end
                  device.queue.submit(enc.finish)
                  ext_center_pixel(device, target).should eq({255, 0, 0, 255})
                ensure
                  pipeline.release
                end
              end
            ensure
              shader.release
              target.release
            end
          end
        end
      end
    end
  end

  it "creates a clamp-to-border sampler with a border color" do
    WGPU::Instance.new do |instance|
      instance.request_adapter do |adapter|
        feats = ext_supported(adapter, LibWGPU::FeatureName::AddressModeClampToBorder)
        if feats.includes?(LibWGPU::FeatureName::AddressModeClampToBorder)
          adapter.request_device(required_features: feats) do |device|
            sampler = device.create_sampler(
              address_mode_u: LibWGPU::AddressMode::ClampToBorder,
              address_mode_v: LibWGPU::AddressMode::ClampToBorder,
              address_mode_w: LibWGPU::AddressMode::ClampToBorder,
              border_color: LibWGPU::SamplerBorderColor::TransparentBlack)
            sampler.release
          end
        end
      end
    end
  end

  it "applies required limits chained with native limits" do
    WGPU::Instance.new do |instance|
      instance.request_adapter do |adapter|
        limits = adapter.limits
        limits.max_bind_groups = 7_u32
        native = LibWGPU::NativeLimits.new(
          max_non_sampler_bindings: LibWGPU::LIMIT_U32_UNDEFINED,
          max_binding_array_elements_per_shader_stage: 16_u32,
          max_binding_array_sampler_elements_per_shader_stage: LibWGPU::LIMIT_U32_UNDEFINED,
          max_multiview_view_count: LibWGPU::LIMIT_U32_UNDEFINED)
        adapter.request_device(required_limits: limits, native_limits: native) do |device|
          device.limits.max_bind_groups.should eq 7_u32
        end
      end
    end
  end

  it "binds a buffer binding array through layout/bind-group extras" do
    WGPU::Instance.new do |instance|
      instance.request_adapter do |adapter|
        feats = ext_supported(adapter, LibWGPU::FeatureName::BufferBindingArray,
          LibWGPU::FeatureName::StorageResourceBindingArray)
        if feats.size == 2
          native = LibWGPU::NativeLimits.new(
            max_non_sampler_bindings: LibWGPU::LIMIT_U32_UNDEFINED,
            max_binding_array_elements_per_shader_stage: 16_u32,
            max_binding_array_sampler_elements_per_shader_stage: LibWGPU::LIMIT_U32_UNDEFINED,
            max_multiview_view_count: LibWGPU::LIMIT_U32_UNDEFINED)
          adapter.request_device(required_features: feats,
            required_limits: adapter.limits, native_limits: native) do |device|
            wgsl = <<-W
              struct Buf { value: f32 }
              @group(0) @binding(0) var<storage, read_write> buffers: binding_array<Buf, 2>;
              @compute @workgroup_size(1) fn main() { buffers[1].value = buffers[0].value + 5.0; }
              W
            shader = device.create_shader_module(wgsl)
            entry = WGPU::LayoutEntry.buffer(0, LibWGPU::ShaderStage::Compute,
              LibWGPU::BufferBindingType::Storage, count: 2)
            bgl = device.create_bind_group_layout([entry])
            layout = device.create_pipeline_layout([bgl])
            pipeline = device.create_compute_pipeline(shader, layout: layout)
            b0 = device.create_buffer_with_data(Slice[20f32], LibWGPU::BufferUsage::Storage | LibWGPU::BufferUsage::CopySrc)
            b1 = device.create_buffer_with_data(Slice[0f32], LibWGPU::BufferUsage::Storage | LibWGPU::BufferUsage::CopySrc)
            bind_group = device.create_bind_group(pipeline.bind_group_layout(0), {0 => [b0, b1]})
            begin
              device.dispatch(pipeline, bind_group, 1)
              device.read_buffer(b0).unsafe_slice_of(Float32).to_a.should eq [20.0_f32]
              # Written through buffers[1] — proves both extras took effect
              # (with the primary entry field set, wgpu-native ignores the
              # extras and this stays 0).
              device.read_buffer(b1).unsafe_slice_of(Float32).to_a.should eq [25.0_f32]
            ensure
              bind_group.release
              b0.release
              b1.release
              pipeline.release
              layout.release
              bgl.release
              shader.release
            end
          end
        end
      end
    end
  end
end
