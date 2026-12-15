require "./spec_helper"

# Specs for query sets (occlusion/timestamp/pipeline-statistics), the
# async pipeline-creation wrappers, and shader compilation info.

private QSET_FORMAT = LibWGPU::TextureFormat::RGBA8Unorm

private QSET_TRIANGLE_WGSL = <<-W
  @vertex fn vs_main(@builtin(vertex_index) i: u32) -> @builtin(position) vec4<f32> {
    var p = array<vec2<f32>, 3>(vec2<f32>(0.0, 0.5), vec2<f32>(-0.5, -0.5), vec2<f32>(0.5, -0.5));
    return vec4<f32>(p[i], 0.0, 1.0);
  }
  @fragment fn fs_main() -> @location(0) vec4<f32> { return vec4<f32>(1.0, 0.0, 0.0, 1.0); }
  W

private def qset_render_target(device : WGPU::Device) : WGPU::Texture
  device.create_texture(64, 64, format: QSET_FORMAT,
    usage: LibWGPU::TextureUsage::RenderAttachment | LibWGPU::TextureUsage::CopySrc)
end

private def qset_read_pixels(device : WGPU::Device, texture : WGPU::Texture) : Bytes
  staging = device.create_buffer(256 * 64, LibWGPU::BufferUsage::MapRead | LibWGPU::BufferUsage::CopyDst)
  encoder = device.create_command_encoder
  encoder.copy_texture_to_buffer(texture, staging, bytes_per_row: 256)
  device.queue.submit(encoder.finish)
  staging.map_read(&.dup).tap { staging.release }
end

private def qset_pixel(pixels : Bytes, x : Int, y : Int) : {Int32, Int32, Int32, Int32}
  i = (y * 64 + x) * 4
  {pixels[i].to_i, pixels[i + 1].to_i, pixels[i + 2].to_i, pixels[i + 3].to_i}
end

# A resolve destination drained back to Crystal UInt64s. QueryResolve is
# what the WebGPU spec asks for; CopyDst is also required in practice by
# wgpu-native/Vulkan (without it the submission never completes).
private def qset_resolve_buffer(device : WGPU::Device, bytes : Int) : WGPU::Buffer
  device.create_buffer(bytes, LibWGPU::BufferUsage::QueryResolve | LibWGPU::BufferUsage::CopyDst | LibWGPU::BufferUsage::CopySrc)
end

private def qset_supported(adapter : WGPU::Adapter, *features : LibWGPU::FeatureName) : Array(LibWGPU::FeatureName)
  features.select { |f| adapter.has_feature?(f) }
end

describe "WGPU query sets" do
  it "creates sets of every type and reports type/count" do
    WGPU::Instance.new do |instance|
      instance.request_adapter do |adapter|
        adapter.request_device do |device|
          device.create_query_set(LibWGPU::QueryType::Occlusion, 2, label: "occ") do |qs|
            qs.type.should eq LibWGPU::QueryType::Occlusion
            qs.count.should eq 2_u32
            qs.label.should eq "occ"
          end

          # Block form released the set.
          ref = nil
          device.create_query_set(LibWGPU::QueryType::Occlusion, 1) { |qs| ref = qs }
          ref.not_nil!.released?.should be_true

          expect_raises(WGPU::ValidationError) do
            device.create_query_set(LibWGPU::QueryType::Occlusion, 0)
          end
        end

        # Timestamp/pipeline-statistics sets need their feature enabled
        # on the device at creation time.
        if adapter.has_feature?(LibWGPU::FeatureName::TimestampQuery)
          adapter.request_device(required_features: [LibWGPU::FeatureName::TimestampQuery]) do |device|
            device.create_query_set(LibWGPU::QueryType::Timestamp, 3) do |qs|
              qs.type.should eq LibWGPU::QueryType::Timestamp
              qs.count.should eq 3_u32
            end
          end
        end

        if adapter.has_feature?(LibWGPU::FeatureName::PipelineStatisticsQuery)
          adapter.request_device(required_features: [LibWGPU::FeatureName::PipelineStatisticsQuery]) do |device|
            stats = [LibWGPU::PipelineStatisticName::VertexShaderInvocations,
                     LibWGPU::PipelineStatisticName::FragmentShaderInvocations]
            device.create_query_set(LibWGPU::QueryType::PipelineStatistics, 1, pipeline_statistics: stats) do |qs|
              qs.type.should eq LibWGPU::QueryType::PipelineStatistics
              qs.count.should eq 1_u32
            end
          end
        end
      end
    end
  end

  it "encodes an occlusion pass and a resolve (completion hangs on lavapipe, see README)" do
    WGPU::Instance.new do |instance|
      instance.request_adapter do |adapter|
        adapter.request_device do |device|
          target = qset_render_target(device)
          shader = device.create_shader_module(QSET_TRIANGLE_WGSL)
          pipeline = device.create_render_pipeline(
            WGPU::VertexState.new(shader, "vs_main"),
            WGPU::FragmentState.new(shader, [WGPU::ColorTargetState.new(QSET_FORMAT)], "fs_main"))
          qs = device.create_query_set(LibWGPU::QueryType::Occlusion, 1)
          destination = qset_resolve_buffer(device, 8)
          begin
            encoder = device.create_command_encoder
            encoder.begin_render_pass([WGPU::ColorAttachment.new(target.create_view)],
              occlusion_query_set: qs) do |pass|
              pass.set_pipeline(pipeline)
              pass.draw(3)
            end
            encoder.resolve_query_set(qs, destination)
            # No submit: on Mesa lavapipe the submission containing an
            # occlusion query never completes (device poll/readback hang,
            # verified locally) — encoding/finish is what our plumbing
            # controls, so that is what is asserted here.
            cmd = encoder.finish
            cmd.release
          ensure
            destination.release
            qs.release
            pipeline.release
            shader.release
            target.release
          end
        end
      end
    end
  end

  it "measures timestamps at the encoder and at pass boundaries" do
    WGPU::Instance.new do |instance|
      instance.request_adapter do |adapter|
        feats = qset_supported(adapter, LibWGPU::FeatureName::TimestampQuery,
          LibWGPU::FeatureName::TimestampQueryInsideEncoders,
          LibWGPU::FeatureName::TimestampQueryInsidePasses)
        if feats.includes?(LibWGPU::FeatureName::TimestampQuery)
          adapter.request_device(required_features: feats) do |device|
            period = device.queue.timestamp_period
            period.should be > 0.0_f32

            if feats.includes?(LibWGPU::FeatureName::TimestampQueryInsideEncoders)
              qs = device.create_query_set(LibWGPU::QueryType::Timestamp, 2)
              buf = qset_resolve_buffer(device, 16)
              begin
                enc = device.create_command_encoder
                enc.write_timestamp(qs, 0)
                enc.write_timestamp(qs, 1)
                enc.resolve_query_set(qs, buf)
                idx = device.queue.submit_for_index(enc.finish)
                device.poll(wait: true, submission_index: idx).should be_true
                vals = device.read_buffer(buf, 16).unsafe_slice_of(UInt64).to_a
                vals[1].should be >= vals[0]
                ((vals[1] - vals[0]).to_f64 * period).should be < 60e9
              ensure
                qs.release
                buf.release
              end
            end

            if feats.includes?(LibWGPU::FeatureName::TimestampQueryInsidePasses)
              qs = device.create_query_set(LibWGPU::QueryType::Timestamp, 2)
              buf = qset_resolve_buffer(device, 16)
              shader = device.create_shader_module("@compute @workgroup_size(1) fn main() {}")
              pipe = device.create_compute_pipeline(shader)
              begin
                enc = device.create_command_encoder
                tw = WGPU::TimestampWrites.new(qs, beginning_index: 0_u32, end_index: 1_u32)
                enc.begin_compute_pass(timestamp_writes: tw) do |pass|
                  pass.set_pipeline(pipe)
                  pass.dispatch_workgroups(1000)
                end
                enc.resolve_query_set(qs, buf)
                idx = device.queue.submit_for_index(enc.finish)
                device.poll(wait: true, submission_index: idx).should be_true
                vals = device.read_buffer(buf, 16).unsafe_slice_of(UInt64).to_a
                vals[1].should be >= vals[0]
              ensure
                qs.release
                buf.release
                pipe.release
                shader.release
              end
            end
          end
        end
      end
    end
  end

  it "collects pipeline statistics around a draw" do
    WGPU::Instance.new do |instance|
      instance.request_adapter do |adapter|
        feats = qset_supported(adapter, LibWGPU::FeatureName::PipelineStatisticsQuery)
        if feats.includes?(LibWGPU::FeatureName::PipelineStatisticsQuery)
          adapter.request_device(required_features: feats) do |device|
            target = qset_render_target(device)
            shader = device.create_shader_module(QSET_TRIANGLE_WGSL)
            pipeline = device.create_render_pipeline(
              WGPU::VertexState.new(shader, "vs_main"),
              WGPU::FragmentState.new(shader, [WGPU::ColorTargetState.new(QSET_FORMAT)], "fs_main"))
            stats = [LibWGPU::PipelineStatisticName::VertexShaderInvocations,
                     LibWGPU::PipelineStatisticName::FragmentShaderInvocations]
            qs = device.create_query_set(LibWGPU::QueryType::PipelineStatistics, 1, pipeline_statistics: stats)
            buf = qset_resolve_buffer(device, 16)
            begin
              enc = device.create_command_encoder
              enc.begin_render_pass([WGPU::ColorAttachment.new(target.create_view)]) do |pass|
                pass.set_pipeline(pipeline)
                pass.begin_pipeline_statistics_query(qs, 0)
                pass.draw(3)
                pass.end_pipeline_statistics_query
              end
              enc.resolve_query_set(qs, buf)
              idx = device.queue.submit_for_index(enc.finish)
              device.poll(wait: true, submission_index: idx).should be_true
              vals = device.read_buffer(buf, 16).unsafe_slice_of(UInt64).to_a
              vals[0].should eq 3_u64 # one invocation per triangle vertex
              vals[1].should be > 0_u64
            ensure
              qs.release
              buf.release
              pipeline.release
              shader.release
              target.release
            end
          end
        end
      end
    end
  end
end

describe "async pipeline creation" do
  it "creates a working compute pipeline through the async wrapper" do
    WGPU::Instance.new do |instance|
      instance.request_adapter do |adapter|
        adapter.request_device do |device|
          wgsl = <<-W
            @group(0) @binding(0) var<storage, read_write> d: array<f32>;
            @compute @workgroup_size(1) fn main(@builtin(global_invocation_id) g: vec3<u32>) { d[g.x] = d[g.x] * 2.0; }
            W
          shader = device.create_shader_module(wgsl)
          pipeline = device.create_compute_pipeline_async(shader)
          begin
            input = Slice[21f32]
            buf = device.create_buffer_with_data(input, LibWGPU::BufferUsage::Storage | LibWGPU::BufferUsage::CopySrc)
            bind_group = device.create_bind_group(pipeline.bind_group_layout(0), {0 => buf})
            begin
              device.dispatch(pipeline, bind_group, 1)
              device.read_buffer(buf).unsafe_slice_of(Float32).to_a.should eq [42.0_f32]
            ensure
              bind_group.release
              buf.release
            end
          ensure
            pipeline.release
            shader.release
          end
        end
      end
    end
  end

  it "creates a working render pipeline through the async wrapper" do
    WGPU::Instance.new do |instance|
      instance.request_adapter do |adapter|
        adapter.request_device do |device|
          target = qset_render_target(device)
          shader = device.create_shader_module(QSET_TRIANGLE_WGSL)
          pipeline = device.create_render_pipeline_async(
            WGPU::VertexState.new(shader, "vs_main"),
            WGPU::FragmentState.new(shader, [WGPU::ColorTargetState.new(QSET_FORMAT)], "fs_main"))
          begin
            encoder = device.create_command_encoder
            encoder.begin_render_pass([WGPU::ColorAttachment.new(target.create_view)]) do |pass|
              pass.set_pipeline(pipeline)
              pass.draw(3)
            end
            device.queue.submit(encoder.finish)
            qset_pixel(qset_read_pixels(device, target), 32, 32).should eq({255, 0, 0, 255})
          ensure
            pipeline.release
            shader.release
            target.release
          end
        end
      end
    end
  end
end

describe "shader compilation info" do
  it "raises a clear error rather than calling the v29 stub (which aborts)" do
    WGPU::Instance.new do |instance|
      instance.request_adapter do |adapter|
        adapter.request_device do |device|
          device.create_shader_module("@compute @workgroup_size(1) fn main() {}") do |shader|
            expect_raises(WGPU::Error, /unimplemented stub/) { shader.compilation_info }
          end

          # Creation-time validation still surfaces shader errors, with
          # wgpu's message — the available substitute in v29.
          expect_raises(WGPU::ValidationError, /expected/) do
            device.create_shader_module("fn main( {")
          end
        end
      end
    end
  end
end
