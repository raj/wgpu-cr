module WGPU
  # A logical device, obtained from `Adapter#request_device`: creates the GPU
  # resources. Keeps its `Adapter` (and so its `Instance`) alive.
  class Device < GPUObject(LibWGPU::Device)
    getter adapter : Adapter
    @queue : Queue? = nil

    # When true (the default), the `create_*` factories and the `finish` of
    # encoders run inside error scopes and raise `WGPU::ValidationError` (or
    # `OutOfMemoryError`, `InternalError`) with wgpu's message, instead of
    # returning an invalid object that makes a later `Queue#submit` abort the
    # process. Costs one event-loop round trip per checked call: turn it off
    # in a hot loop once the code is known to be correct.
    getter? error_checks : Bool = true

    # Wraps `handle`, taking ownership of one reference.
    def initialize(@adapter : Adapter, handle : LibWGPU::Device)
      super(handle)
    end

    # The instance this device comes from (through its adapter).
    def instance : Instance
      @adapter.instance
    end

    # The device's queue, created on first access and owned by the device:
    # `#release` releases it too (later use raises `WGPU::Error`).
    def queue : Queue
      @queue ||= Queue.new(self)
    end

    # Releases the device and its queue. Idempotent.
    def release : Nil
      @queue.try &.release
      super
    end

    # Info of the adapter this device was created from.
    #
    # NOTE: reads it from the `Adapter`: `wgpuDeviceGetAdapterInfo` is an
    # `unimplemented!()` stub that aborts the process in wgpu-native v29.
    def adapter_info : AdapterInfo
      @adapter.info
    end

    # The limits the device was created with.
    def limits : LibWGPU::Limits
      limits = LibWGPU::Limits.new
      status = LibWGPU.device_get_limits(handle, pointerof(limits))
      raise Error.new("device_get_limits failed") unless status.success?
      limits
    end

    # Optional features enabled on the device.
    def features : Array(LibWGPU::FeatureName)
      supported = LibWGPU::SupportedFeatures.new
      LibWGPU.device_get_features(handle, pointerof(supported))
      Internal.features(supported)
    end

    # True if `feature` is enabled on the device. This includes the
    # wgpu-native features merged into `FeatureName` from wgpu.h
    # (e.g. `LibWGPU::FeatureName::MultiDrawIndirectCount`).
    def has_feature?(feature : LibWGPU::FeatureName) : Bool
      LibWGPU.device_has_feature(handle, feature) != 0
    end

    # Polls the device (wgpu.h `wgpuDevicePoll`): with `wait: true`, blocks
    # until the queue is empty — or until `submission_index` (from
    # `Queue#submit_for_index`) completes; with `wait: false`, just reports
    # whether the queue is already empty. Returns true if empty/done.
    def poll(wait : Bool = false, submission_index : LibWGPU::SubmissionIndex? = nil) : Bool
      WGPU.device_poll(handle, wait, submission_index)
    end

    # Starts a graphics-debugger capture (wgpu.h). Returns true if the
    # capture started; pair with `#stop_graphics_debugger_capture`.
    def start_graphics_debugger_capture : Bool
      # Same Rust-bool ABI quirk as `WGPU.device_poll`: mask the garbage
      # upper bytes of the C return value.
      (LibWGPU.device_start_graphics_debugger_capture(handle) & 0xFF) != 0
    end

    # Stops a graphics-debugger capture started with
    # `#start_graphics_debugger_capture`.
    def stop_graphics_debugger_capture : Nil
      LibWGPU.device_stop_graphics_debugger_capture(handle)
    end

    # The backend-native Metal device (`id<MTLDevice>`, borrowed: valid only
    # while this device is alive, must not be released by the caller).
    # Returns null on every non-Metal backend/platform.
    def native_metal_device : Pointer(Void)
      LibWGPU.device_get_native_metal_device(handle)
    end

    # ------------------------------------------------------------------
    # Error scopes
    # ------------------------------------------------------------------

    # Scopes opened by `push_error_scope` and not popped yet.
    @error_scopes = 0

    # Starts capturing errors of `filter` type (scopes nest).
    def push_error_scope(filter : LibWGPU::ErrorFilter = LibWGPU::ErrorFilter::Validation) : Nil
      LibWGPU.device_push_error_scope(handle, filter)
      @error_scopes += 1
    end

    # Ends the innermost scope. Returns the first error captured by it (as an
    # exception, not raised), or nil. Raises `WGPU::Error` without a matching
    # `push_error_scope`: wgpu-native aborts the process then.
    def pop_error_scope : Error?
      raise Error.new("Device#pop_error_scope: no error scope to pop") if @error_scopes == 0
      @error_scopes -= 1
      Internal.pop_error_scope(handle, instance.to_unsafe)
    end

    # Runs the block inside an error scope and raises the error it captured,
    # if any (an invalid object the block returned is released first).
    # Returns the block's value. If the block raises, the captured GPU error
    # (wgpu's real cause, e.g. behind a NULL handle) wins over its exception.
    #
    #   device.error_scope { LibWGPU.device_create_buffer(device, pointerof(desc)) }
    def error_scope(filter : LibWGPU::ErrorFilter = LibWGPU::ErrorFilter::Validation, &)
      Internal.error_scope(handle, filter) { yield }
    end

    # Turns the automatic error checks on or off, for the device and its queue.
    def error_checks=(enabled : Bool) : Bool
      @queue.try &.error_checks = enabled
      @error_checks = enabled
    end

    # Runs a factory/finish inside Validation + OutOfMemory scopes when
    # `error_checks?` is on (see there).
    protected def checked(&)
      return yield unless @error_checks
      Internal.checked(handle) { yield }
    end

    # ------------------------------------------------------------------
    # Resource creation
    # ------------------------------------------------------------------

    # Allocates a GPU buffer of `size` bytes.
    #
    #   device.create_buffer(1024, LibWGPU::BufferUsage::Storage | LibWGPU::BufferUsage::CopySrc)
    def create_buffer(size : Int, usage : LibWGPU::BufferUsage,
                      label : String? = nil, mapped_at_creation : Bool = false) : Buffer
      checked do
        raw = WGPU.create_buffer(handle, size.to_u64, usage, label, mapped_at_creation)
        Buffer.new(self, raw, label, mapped: mapped_at_creation)
      end
    end

    # Yields a new buffer and releases it when the block exits.
    def create_buffer(size : Int, usage : LibWGPU::BufferUsage,
                      label : String? = nil, mapped_at_creation : Bool = false, &)
      create_buffer(size, usage, label, mapped_at_creation).use { |buffer| yield buffer }
    end

    # Compiles a WGSL source into a shader module.
    def create_shader_module(wgsl : String, label : String? = nil) : ShaderModule
      checked { ShaderModule.new(self, WGPU.create_shader_module(handle, wgsl, label), label) }
    end

    # Yields a new shader module and releases it when the block exits.
    def create_shader_module(wgsl : String, label : String? = nil, &)
      create_shader_module(wgsl, label).use { |mod| yield mod }
    end

    # Compiles a WGSL source with `runtime_checks` (wgpu.h
    # `wgpuDeviceCreateShaderModuleTrusted`): the `ShaderRuntimeChecks`
    # flags tell wgpu which safety checks the shader was verified to
    # satisfy (bounds checks, loop bounding, …); clearing a check the
    # shader actually needs is undefined behavior territory — when in
    # doubt, use `#create_shader_module`, which assumes none of them.
    def create_shader_module_trusted(wgsl : String,
                                     runtime_checks : LibWGPU::ShaderRuntimeChecks = LibWGPU::ShaderRuntimeChecks::None,
                                     label : String? = nil) : ShaderModule
      chain = LibWGPU::ChainedStruct.new(s_type: LibWGPU::SType::ShaderSourceWGSL)
      source = LibWGPU::ShaderSourceWGSL.new(chain: chain, code: Internal.string_view(wgsl))
      desc = LibWGPU::ShaderModuleDescriptor.new(
        next_in_chain: pointerof(source).as(Pointer(LibWGPU::ChainedStruct)),
        label: Internal.label_view(label),
      )
      checked do
        ShaderModule.new(self, LibWGPU.device_create_shader_module_trusted(handle, pointerof(desc), runtime_checks), label)
      end
    end

    # Yields a new shader module and releases it when the block exits.
    def create_shader_module_trusted(wgsl : String,
                                     runtime_checks : LibWGPU::ShaderRuntimeChecks = LibWGPU::ShaderRuntimeChecks::None,
                                     label : String? = nil, &)
      create_shader_module_trusted(wgsl, runtime_checks, label).use { |mod| yield mod }
    end

    # Creates a shader module directly from SPIR-V words (wgpu.h
    # `wgpuDeviceCreateShaderModuleSpirV`). `source` is the binary as
    # 32-bit words; pass a SPIR-V binary's bytes reinterpreted as words.
    # The device must have SPIR-V passthrough support enabled (a native
    # feature the C header does not expose as a `FeatureName` member yet),
    # otherwise creation fails validation.
    def create_shader_module_spirv(source : Slice(UInt32), label : String? = nil) : ShaderModule
      desc = LibWGPU::ShaderModuleDescriptorSpirV.new(
        label: Internal.label_view(label),
        source_size: source.size.to_u32,
        source: source.to_unsafe,
      )
      checked do
        ShaderModule.new(self, LibWGPU.device_create_shader_module_spir_v(handle, pointerof(desc)), label)
      end
    end

    # Yields a new shader module and releases it when the block exits.
    def create_shader_module_spirv(source : Slice(UInt32), label : String? = nil, &)
      create_shader_module_spirv(source, label).use { |mod| yield mod }
    end

    # Creates a shader module from GLSL source for `stage` (wgpu.h
    # `ShaderSourceGLSL`), with optional preprocessor `defines`. GLSL is
    # only accepted by backends that take it (e.g. GL, or SPIR-V
    # passthrough setups); elsewhere creation fails validation.
    def create_shader_module_glsl(code : String, stage : LibWGPU::ShaderStage,
                                  defines : Array({String, String}) = [] of {String, String},
                                  label : String? = nil) : ShaderModule
      chain = LibWGPU::ChainedStruct.new(s_type: LibWGPU::SType::ShaderSourceGLSL)
      defs = defines.map do |(name, value)|
        LibWGPU::ShaderDefine.new(name: Internal.string_view(name), value: Internal.string_view(value))
      end
      source = LibWGPU::ShaderSourceGLSL.new(
        chain: chain,
        stage: stage,
        code: Internal.string_view(code),
        define_count: defs.size.to_u32,
        defines: defs.to_unsafe,
      )
      desc = LibWGPU::ShaderModuleDescriptor.new(
        next_in_chain: pointerof(source).as(Pointer(LibWGPU::ChainedStruct)),
        label: Internal.label_view(label),
      )
      checked do
        ShaderModule.new(self, LibWGPU.device_create_shader_module(handle, pointerof(desc)), label)
      end
    end

    # Yields a new shader module and releases it when the block exits.
    def create_shader_module_glsl(code : String, stage : LibWGPU::ShaderStage,
                                  defines : Array({String, String}) = [] of {String, String},
                                  label : String? = nil, &)
      create_shader_module_glsl(code, stage, defines, label).use { |mod| yield mod }
    end

    # Allocates a buffer and uploads `data` (any typed Slice) into it.
    # `CopyDst` is added to `usage` (the upload needs it).
    def create_buffer_with_data(data : Slice, usage : LibWGPU::BufferUsage, label : String? = nil) : Buffer
      buffer = create_buffer(data.bytesize, usage | LibWGPU::BufferUsage::CopyDst, label)
      begin
        queue.write_buffer(buffer, data)
      rescue ex
        buffer.release
        raise ex
      end
      buffer
    end

    # Creates a texture of `width × height × depth_or_array_layers` texels.
    #
    #   device.create_texture(256, 256, format: LibWGPU::TextureFormat::RGBA8Unorm,
    #     usage: LibWGPU::TextureUsage::TextureBinding | LibWGPU::TextureUsage::CopyDst)
    def create_texture(width : Int, height : Int = 1, *,
                       format : LibWGPU::TextureFormat, usage : LibWGPU::TextureUsage,
                       depth_or_array_layers : Int = 1,
                       dimension : LibWGPU::TextureDimension = LibWGPU::TextureDimension::N2D,
                       mip_level_count : Int = 1, sample_count : Int = 1,
                       view_formats : Array(LibWGPU::TextureFormat)? = nil,
                       label : String? = nil) : Texture
      desc = LibWGPU::TextureDescriptor.new(
        label: Internal.label_view(label),
        usage: usage,
        dimension: dimension,
        size: Internal.extent(width, height, depth_or_array_layers),
        format: format,
        mip_level_count: mip_level_count.to_u32,
        sample_count: sample_count.to_u32,
      )
      if formats = view_formats
        desc.view_format_count = LibC::SizeT.new(formats.size)
        desc.view_formats = formats.to_unsafe
      end
      checked { Texture.new(self, LibWGPU.device_create_texture(handle, pointerof(desc)), label) }
    end

    # Creates a sampler. The defaults are WebGPU's: clamp to edge, nearest
    # filtering, LOD clamp 0..32, no comparison, no anisotropy. `border_color`
    # (wgpu.h extras) sets the color sampled outside the texture with the
    # `ClampToBorder` address mode (native feature `AddressModeClampToBorder`).
    def create_sampler(address_mode_u : LibWGPU::AddressMode = LibWGPU::AddressMode::ClampToEdge,
                       address_mode_v : LibWGPU::AddressMode = LibWGPU::AddressMode::ClampToEdge,
                       address_mode_w : LibWGPU::AddressMode = LibWGPU::AddressMode::ClampToEdge,
                       mag_filter : LibWGPU::FilterMode = LibWGPU::FilterMode::Nearest,
                       min_filter : LibWGPU::FilterMode = LibWGPU::FilterMode::Nearest,
                       mipmap_filter : LibWGPU::MipmapFilterMode = LibWGPU::MipmapFilterMode::Nearest,
                       lod_min_clamp : Float32 = 0.0_f32, lod_max_clamp : Float32 = 32.0_f32,
                       compare : LibWGPU::CompareFunction = LibWGPU::CompareFunction::Undefined,
                       max_anisotropy : Int = 1, label : String? = nil,
                       border_color : LibWGPU::SamplerBorderColor? = nil) : Sampler
      desc = LibWGPU::SamplerDescriptor.new(
        label: Internal.label_view(label),
        address_mode_u: address_mode_u, address_mode_v: address_mode_v, address_mode_w: address_mode_w,
        mag_filter: mag_filter, min_filter: min_filter, mipmap_filter: mipmap_filter,
        lod_min_clamp: lod_min_clamp, lod_max_clamp: lod_max_clamp,
        compare: compare, max_anisotropy: max_anisotropy.to_u16,
      )
      # wgpu.h SamplerDescriptorExtras (declared in this frame so the
      # chained struct outlives the creation call).
      extras = LibWGPU::SamplerDescriptorExtras.new
      if border_color
        extras.chain = LibWGPU::ChainedStruct.new(s_type: LibWGPU::SType::SamplerDescriptorExtras)
        extras.sampler_border_color = border_color
        desc.next_in_chain = pointerof(extras).as(Pointer(LibWGPU::ChainedStruct))
      end
      checked { Sampler.new(self, LibWGPU.device_create_sampler(handle, pointerof(desc)), label) }
    end

    # Creates a query set of `count` slots of the given `type` (occlusion,
    # timestamp, or pipeline statistics). Timestamp sets need the
    # `TimestampQuery` feature enabled on the device and
    # pipeline-statistics sets `PipelineStatisticsQuery` — creation fails
    # validation otherwise. For a pipeline-statistics set,
    # `pipeline_statistics` lists the counters to collect per query (one
    # resolved `UInt64` each); it is ignored for other types. Reading
    # results back: `CommandEncoder#resolve_query_set` into a
    # `QueryResolve` buffer, then read the buffer.
    #
    #   queries = device.create_query_set(LibWGPU::QueryType::Occlusion, 1)
    def create_query_set(type : LibWGPU::QueryType, count : Int,
                         pipeline_statistics : Array(LibWGPU::PipelineStatisticName)? = nil,
                         label : String? = nil) : QuerySet
      desc = LibWGPU::QuerySetDescriptor.new(
        label: Internal.label_view(label),
        type_: type,
        count: count.to_u32,
      )
      # wgpu.h extras, declared in this frame so they outlive the call.
      stats = pipeline_statistics || [] of LibWGPU::PipelineStatisticName
      extras = LibWGPU::QuerySetDescriptorExtras.new
      if type == LibWGPU::QueryType::PipelineStatistics
        extras.chain = LibWGPU::ChainedStruct.new(s_type: LibWGPU::SType::QuerySetDescriptorExtras)
        extras.pipeline_statistics = stats.to_unsafe
        extras.pipeline_statistic_count = LibC::SizeT.new(stats.size)
        desc.next_in_chain = pointerof(extras).as(Pointer(LibWGPU::ChainedStruct))
      end
      checked { QuerySet.new(self, LibWGPU.device_create_query_set(handle, pointerof(desc)), label) }
    end

    # Yields a new query set and releases it when the block exits.
    def create_query_set(type : LibWGPU::QueryType, count : Int,
                         pipeline_statistics : Array(LibWGPU::PipelineStatisticName)? = nil,
                         label : String? = nil, &)
      create_query_set(type, count, pipeline_statistics, label).use { |qs| yield qs }
    end

    # Creates a bind group layout from entries built with `WGPU::LayoutEntry`.
    def create_bind_group_layout(entries : Enumerable(LibWGPU::BindGroupLayoutEntry), label : String? = nil) : BindGroupLayout
      list = entries.to_a
      desc = LibWGPU::BindGroupLayoutDescriptor.new(
        label: Internal.label_view(label),
        entry_count: LibC::SizeT.new(list.size),
        entries: list.to_unsafe,
      )
      checked { BindGroupLayout.new(self, LibWGPU.device_create_bind_group_layout(handle, pointerof(desc)), label) }
    end

    # Creates a pipeline layout: bind group layout `i` is used for group `i`.
    # `immediate_size` reserves bytes of immediate data for pipelines using
    # this layout (shader `var<immediate>`, written per pass with
    # `set_immediates`); needs the `Immediates` feature on the device,
    # created with `required_limits:` carrying a sufficient
    # `max_immediate_size` (e.g. the adapter's own limits — a default
    # device zeroes it and rejects any immediate block).
    def create_pipeline_layout(bind_group_layouts : Enumerable(BindGroupLayout), label : String? = nil,
                               immediate_size : Int = 0) : PipelineLayout
      handles = bind_group_layouts.to_a.map(&.to_unsafe)
      desc = LibWGPU::PipelineLayoutDescriptor.new(
        label: Internal.label_view(label),
        bind_group_layout_count: LibC::SizeT.new(handles.size),
        bind_group_layouts: handles.to_unsafe,
        immediate_size: immediate_size.to_u32,
      )
      checked { PipelineLayout.new(self, LibWGPU.device_create_pipeline_layout(handle, pointerof(desc)), label) }
    end

    # Binds resources to `layout`, keyed by binding number. A value is a
    # `Buffer` (whole buffer), a `BufferBinding` (a range), a `Sampler` or a
    # `TextureView` — or an `Array` of one of those kinds for a binding
    # array (wgpu.h bind group extras; the layout entry then needs a
    # matching `count:`, see `LayoutEntry`). Array entries bind whole
    # buffers (or, for `BufferBinding` arrays, the first range's
    # offset/size for every element — the C extras carry a single range).
    #
    #   device.create_bind_group(pipeline.bind_group_layout(0), {0 => input, 1 => output})
    #   device.create_bind_group(layout, {0 => [buf0, buf1]}) # binding array
    def create_bind_group(layout : BindGroupLayout, entries : Hash(K, V), label : String? = nil) : BindGroup forall K, V
      built = entries.map { |binding, resource| Internal.bind_group_entry_parts(binding, resource) }
      list = built.map(&.entry)
      # Chain the extras (stable addresses once the list is complete; the
      # `built` records also retain the handle arrays they point into, and
      # everything stays in this frame until creation returns).
      extras_list = built.compact_map(&.extras)
      unless extras_list.empty?
        extras_idx = 0
        list.each_with_index do |entry, i|
          next unless built[i].extras
          entry.next_in_chain = (extras_list.to_unsafe + extras_idx).as(Pointer(LibWGPU::ChainedStruct))
          list[i] = entry
          extras_idx += 1
        end
      end
      desc = LibWGPU::BindGroupDescriptor.new(
        label: Internal.label_view(label),
        layout: layout.to_unsafe,
        entry_count: LibC::SizeT.new(list.size),
        entries: list.to_unsafe,
      )
      buffers = entries.values.flat_map { |resource| Internal.bound_buffers(resource) }
      textures = entries.values.flat_map { |resource| Internal.bound_textures(resource) }
      checked { BindGroup.new(self, LibWGPU.device_create_bind_group(handle, pointerof(desc)), label, buffers, textures) }
    end

    # Creates a compute pipeline running `entry_point` of `shader`. Without
    # `layout`, wgpu derives the layout from the shader ("auto" layout): get
    # it back with `ComputePipeline#bind_group_layout`.
    def create_compute_pipeline(shader : ShaderModule, entry_point : String = "main",
                                layout : PipelineLayout? = nil, label : String? = nil) : ComputePipeline
      raw_layout = layout ? layout.to_unsafe : Internal.null(LibWGPU::PipelineLayout)
      checked do
        raw = WGPU.create_compute_pipeline(handle, shader.to_unsafe, entry_point, raw_layout, label)
        ComputePipeline.new(self, raw, label)
      end
    end

    # Asynchronous pipeline creation, mirroring
    # `wgpuDeviceCreateComputePipelineAsync`: the pipeline is delivered
    # through the same error checking as `#create_compute_pipeline` and
    # returned directly. NOTE: in wgpu-native v29 the C async entry points
    # are `unimplemented!()` stubs that abort the process, so this wrapper
    # currently creates the pipeline synchronously (it blocks until ready,
    # exactly like `#create_compute_pipeline`) rather than calling them.
    # The signature is stable either way: when upstream implements the
    # entry points, this will switch to them without an API change.
    def create_compute_pipeline_async(shader : ShaderModule, entry_point : String = "main",
                                      layout : PipelineLayout? = nil, label : String? = nil) : ComputePipeline
      create_compute_pipeline(shader, entry_point, layout, label)
    end

    # Creates an encoder to record copies and passes (see `CommandEncoder`).
    def create_command_encoder(label : String? = nil) : CommandEncoder
      desc = LibWGPU::CommandEncoderDescriptor.new(label: Internal.label_view(label))
      CommandEncoder.new(self, LibWGPU.device_create_command_encoder(handle, pointerof(desc)), label)
    end

    # ------------------------------------------------------------------
    # Shortcuts (parity with the static WGPU.* helpers)
    # ------------------------------------------------------------------

    # Records and submits one compute pass: `pipeline` with `bind_group` at
    # group 0, `x × y × z` workgroups. Does not wait: `read_buffer` does.
    def dispatch(pipeline : ComputePipeline, bind_group : BindGroup, x : Int, y : Int = 1, z : Int = 1) : Nil
      Internal.check_submittable(bind_group.buffers, "Device#dispatch")
      Internal.check_submittable(bind_group.textures, "Device#dispatch")
      WGPU.dispatch(handle, pipeline.to_unsafe, bind_group.to_unsafe, x.to_u32, y.to_u32, z.to_u32)
    end

    # Same as `queue.write_buffer`.
    def write_buffer(buffer : Buffer, data : Slice, offset : Int = 0) : Nil
      queue.write_buffer(buffer, data, offset)
    end

    # Same as `queue.read_buffer`.
    def read_buffer(buffer : Buffer, size : Int = buffer.size) : Bytes
      queue.read_buffer(buffer, size)
    end

    private def release_handle : Nil
      LibWGPU.device_release(@handle)
    end
  end
end
