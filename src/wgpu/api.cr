require "log"

# wgpu-native logging (`LibWGPU::LogLevel`, `LogCallback`,
# `set_log_callback`/`set_log_level`) comes from the generated binding:
# the generator now parses wgpu.h too, so nothing is declared by hand here.

module WGPU
  # Error raised by the helpers when a wgpu request fails.
  class Error < Exception
  end

  # A WebGPU validation error (invalid descriptor, WGSL compile error, wrong
  # usage flags…), raised by the object layer with wgpu's message.
  class ValidationError < Error
  end

  # wgpu could not allocate GPU memory for the operation.
  class OutOfMemoryError < Error
  end

  # An internal error of wgpu or of the driver.
  class InternalError < Error
  end

  Log = ::Log.for("wgpu")

  # Non-capturing callback (a valid C function pointer) forwarding wgpu-native's log
  # to the standard Crystal Log. Held in a constant so the GC never frees it while the C side holds it.
  WGPU_LOG_CALLBACK = ->(level : LibWGPU::LogLevel, message : LibWGPU::StringView, _ud : Void*) do
    msg = WGPU.view_to_s(message)
    case level
    when LibWGPU::LogLevel::Error then Log.error { msg }
    when LibWGPU::LogLevel::Warn  then Log.warn { msg }
    when LibWGPU::LogLevel::Info  then Log.info { msg }
    when LibWGPU::LogLevel::Debug then Log.debug { msg }
    when LibWGPU::LogLevel::Trace then Log.trace { msg }
    else                               Log.info { msg }
    end
    nil
  end

  # Forwards wgpu-native's internal log to Crystal's Log (STDERR by default) at (and above) `level`.
  # The internal log carries the real cause behind terse "Validation Error" messages.
  def self.set_log_stderr(level : LibWGPU::LogLevel = LibWGPU::LogLevel::Warn) : Nil
    LibWGPU.set_log_callback(WGPU_LOG_CALLBACK, Pointer(Void).null)
    LibWGPU.set_log_level(level)
  end

  # Default device-lost callback installed by `request_device`, logging the
  # reason via Log. Non-capturing (a valid C function pointer), held in a
  # constant so the GC never frees it while the C side holds it.
  WGPU_DEVICE_LOST_CALLBACK = ->(_device : LibWGPU::Device*, reason : LibWGPU::DeviceLostReason, message : LibWGPU::StringView, _u1 : Void*, _u2 : Void*) do
    Log.error { "device lost (#{reason}): #{WGPU.view_to_s(message)}" }
    nil
  end

  # Default uncaptured-error callback installed by `request_device`, logging
  # validation / out-of-memory / internal errors via Log. Without it the
  # zeroed descriptor default delivers uncaptured errors nowhere, so they
  # vanish silently. Same non-capturing rules as above.
  WGPU_UNCAPTURED_ERROR_CALLBACK = ->(_device : LibWGPU::Device*, type : LibWGPU::ErrorType, message : LibWGPU::StringView, _u1 : Void*, _u2 : Void*) do
    Log.error { "uncaptured error (#{type}): #{WGPU.view_to_s(message)}" }
    nil
  end

  # Null (opaque pointer) handle of the given type.
  #   WGPU.null(LibWGPU::PipelineLayout)
  # The lib's `type X = Void*` typedefs don't expose `.null`, hence this helper.
  def self.null(t : T.class) : T forall T
    Internal.null(t)
  end

  # ------------------------------------------------------------------
  # StringView: the C API replaces `char const *` with { data, length }.
  # Implemented in `WGPU::Internal` (internal.cr).
  # ------------------------------------------------------------------

  # Builds a `WGPUStringView` pointing into `str`.
  #
  # WARNING: the view does not copy — `str` must stay alive (not collected by
  # the GC) for as long as the C side reads the view. Keep a reference on the
  # Crystal side.
  def self.string_view(str : String) : LibWGPU::StringView
    Internal.string_view(str)
  end

  # Canonical NULL StringView ({NULL, WGPU_STRLEN}) per webgpu.h.
  def self.null_string_view : LibWGPU::StringView
    Internal.null_string_view
  end

  # Empty view with 0 length — used for optional labels.
  def self.empty_string_view : LibWGPU::StringView
    Internal.empty_string_view
  end

  # Converts a `WGPUStringView` returned by the C side into a Crystal String.
  # Named `view_to_s` (not `to_s`) so it does not shadow the reserved module
  # `to_s` — overriding that would give `WGPU.to_s` a foreign signature.
  # Handles both explicit-length views and null-terminated views (WGPU_STRLEN / SIZE_MAX).
  def self.view_to_s(view : LibWGPU::StringView) : String
    Internal.view_to_s(view)
  end

  # ------------------------------------------------------------------
  # Feature queries
  #
  # The raw `*_has_feature` funs in native.cr return `LibWGPU::CBool` (UInt32).
  # In Crystal EVERY integer is truthy — even `0_u32` — so writing
  #   if LibWGPU.device_has_feature(device, feature)
  # is ALWAYS taken, silently, regardless of the real answer. These thin helpers
  # convert the C boolean to a genuine Crystal `Bool` via `!= 0` so they behave
  # correctly in conditionals.
  # ------------------------------------------------------------------

  # True if the wgpu-native instance layer supports `feature`.
  # NOTE: In wgpu-native v29, `wgpuHasInstanceFeature` is an unimplemented stub in Rust that panics.
  def self.has_instance_feature?(feature : LibWGPU::InstanceFeatureName) : Bool
    LibWGPU.has_instance_feature(feature) != 0
  end

  # True if `adapter` supports `feature`.
  def self.adapter_has_feature?(adapter : LibWGPU::Adapter, feature : LibWGPU::FeatureName) : Bool
    LibWGPU.adapter_has_feature(adapter, feature) != 0
  end

  # True if `device` supports `feature`.
  def self.device_has_feature?(device : LibWGPU::Device, feature : LibWGPU::FeatureName) : Bool
    LibWGPU.device_has_feature(device, feature) != 0
  end

  # True if `instance` supports the given WGSL language `feature`.
  # NOTE: In wgpu-native v29, `wgpuInstanceHasWGSLLanguageFeature` is an unimplemented stub in Rust that panics
  # (aborting the process).
  def self.instance_has_wgsl_language_feature?(instance : LibWGPU::Instance, feature : LibWGPU::WGSLLanguageFeatureName) : Bool
    LibWGPU.instance_has_wgsl_language_feature(instance, feature) != 0
  end

  # ------------------------------------------------------------------
  # wgpu-native extensions (wgpu.h)
  # ------------------------------------------------------------------

  # Raw `wgpuGetVersion` code: the first four numeric components of the
  # wgpu-native version packed MSB-first, one byte each
  # ("v29.0.1.1" -> 0x1D000101). Prefer the `NATIVE_VERSION` constant for
  # display; this is the value the C library itself reports.
  def self.native_version_code : UInt32
    LibWGPU.get_version
  end

  # `native_version_code` decoded into its four components
  # ({major, minor, patch, build}).
  def self.native_version_parts : Tuple(UInt32, UInt32, UInt32, UInt32)
    code = native_version_code
    {(code >> 24) & 0xFF, (code >> 16) & 0xFF, (code >> 8) & 0xFF, code & 0xFF}
  end

  # Polls `device` (wgpu.h `wgpuDevicePoll`): with `wait: true`, blocks until
  # the queue is empty (or until `submission_index`, as returned by
  # `Queue#submit_for_index`, has completed); with `wait: false`, just
  # reports whether the queue is already empty. Returns true if empty/done.
  #
  # ABI quirk: wgpu-native implements this returning a Rust `bool`, so only
  # the low byte of the C `WGPUBool` return is meaningful (the upper bytes
  # are garbage) — hence the `& 0xFF` mask below, verified against v29.
  def self.device_poll(device : LibWGPU::Device, wait : Bool,
                       submission_index : LibWGPU::SubmissionIndex? = nil) : Bool
    idx : LibWGPU::SubmissionIndex = 0_u64
    index_ptr : Pointer(LibWGPU::SubmissionIndex) = Pointer(LibWGPU::SubmissionIndex).null
    if submission_index
      idx = submission_index.not_nil!
      index_ptr = pointerof(idx)
    end
    (LibWGPU.device_poll(device, wait ? 1_u32 : 0_u32, index_ptr) & 0xFF) != 0
  end

  # Snapshot of the instance's resource registries (`wgpuGenerateReport`):
  # live/kept/released counts per resource type — handy in leak debugging.
  def self.generate_report(instance : LibWGPU::Instance) : LibWGPU::GlobalReport
    report = LibWGPU::GlobalReport.new
    LibWGPU.generate_report(instance, pointerof(report))
    report
  end

  # ------------------------------------------------------------------
  # Instance
  # ------------------------------------------------------------------

  # Creates an instance, optionally with wgpu.h `InstanceExtras` chained in
  # (backend selection, validation flags, DX12/GL options, display handle).
  # The chain header of `instance_extras` is (re)stamped here; it is read
  # synchronously during creation, so the caller's copy need not outlive
  # this call beyond it.
  def self.create_instance(instance_extras : LibWGPU::InstanceExtras? = nil) : LibWGPU::Instance
    inst = if extras = instance_extras
             extras.chain = LibWGPU::ChainedStruct.new(
               next_: Pointer(LibWGPU::ChainedStruct).null,
               s_type: LibWGPU::SType::InstanceExtras)
             desc = LibWGPU::InstanceDescriptor.new(
               next_in_chain: pointerof(extras).as(Pointer(LibWGPU::ChainedStruct)))
             LibWGPU.create_instance(pointerof(desc))
           else
             LibWGPU.create_instance(nil)
           end
    raise Error.new("wgpuCreateInstance returned NULL") if inst.null?
    inst
  end

  # Yields an instance and guarantees release upon block exit.
  def self.create_instance(& : LibWGPU::Instance ->)
    inst = create_instance
    begin
      yield inst
    ensure
      LibWGPU.instance_release(inst)
    end
  end

  # ------------------------------------------------------------------
  # Adapter request (asynchronous in C, exposed synchronously here).
  #
  # The callback is deliberately *non-capturing*: a Crystal closure cannot be
  # passed to C. The result flows through `userdata1`, a pointer to a struct
  # that stays alive on the stack during the call.
  # ------------------------------------------------------------------

  private struct AdapterResult
    property handle : LibWGPU::Adapter = Pointer(Void).null.unsafe_as(LibWGPU::Adapter)
    property status : LibWGPU::RequestAdapterStatus = LibWGPU::RequestAdapterStatus::Error
    property message : String = ""
    property done : Bool = false
  end

  def self.request_adapter(instance : LibWGPU::Instance,
                           power_preference : LibWGPU::PowerPreference = LibWGPU::PowerPreference::HighPerformance,
                           compatible_surface : LibWGPU::Surface = WGPU.null(LibWGPU::Surface),
                           timeout : Time::Span = 5.seconds) : LibWGPU::Adapter
    # Box the result on the heap: the C side keeps this pointer as `userdata1`
    # and may fire the callback after a timeout has already unwound this frame,
    # so it must not point at the stack (see `Internal.wait_until` / PENDING_TIMEOUT_RESULTS).
    result = Pointer(AdapterResult).malloc(1)
    result.value = AdapterResult.new

    options = LibWGPU::RequestAdapterOptions.new
    options.power_preference = power_preference
    options.compatible_surface = compatible_surface unless compatible_surface.null?

    callback = ->(status : LibWGPU::RequestAdapterStatus, adapter : LibWGPU::Adapter, message : LibWGPU::StringView, u1 : Void*, _u2 : Void*) do
      r = u1.as(Pointer(AdapterResult))
      r.value.handle = adapter
      r.value.status = status
      r.value.message = WGPU.view_to_s(message)
      r.value.done = true
      nil
    end

    info = LibWGPU::RequestAdapterCallbackInfo.new
    info.mode = LibWGPU::CallbackMode::AllowProcessEvents
    info.callback = callback
    info.userdata1 = result.as(Void*)

    LibWGPU.instance_request_adapter(instance, pointerof(options), info)
    Internal.wait_until(instance, result.as(Void*), timeout) { result.value.done }

    unless result.value.status.success?
      raise Error.new("request_adapter failed: #{result.value.status} #{result.value.message}")
    end
    result.value.handle
  end

  # Yields an adapter and guarantees release upon block exit.
  def self.request_adapter(instance : LibWGPU::Instance,
                           power_preference : LibWGPU::PowerPreference = LibWGPU::PowerPreference::HighPerformance,
                           compatible_surface : LibWGPU::Surface = WGPU.null(LibWGPU::Surface),
                           timeout : Time::Span = 5.seconds,
                           & : LibWGPU::Adapter ->)
    adapter = request_adapter(instance, power_preference, compatible_surface, timeout)
    begin
      yield adapter
    ensure
      LibWGPU.adapter_release(adapter)
    end
  end

  # ------------------------------------------------------------------
  # Device request
  # ------------------------------------------------------------------

  private struct DeviceResult
    property handle : LibWGPU::Device = Pointer(Void).null.unsafe_as(LibWGPU::Device)
    property status : LibWGPU::RequestDeviceStatus = LibWGPU::RequestDeviceStatus::Error
    property message : String = ""
    property done : Bool = false
  end

  def self.request_device(instance : LibWGPU::Instance, adapter : LibWGPU::Adapter,
                          device_lost_callback : LibWGPU::DeviceLostCallback? = nil,
                          uncaptured_error_callback : LibWGPU::UncapturedErrorCallback? = nil,
                          timeout : Time::Span = 5.seconds,
                          trace_path : String? = nil,
                          required_features : Enumerable(LibWGPU::FeatureName) = [] of LibWGPU::FeatureName,
                          required_limits : LibWGPU::Limits? = nil,
                          native_limits : LibWGPU::NativeLimits? = nil) : LibWGPU::Device
    # Box on the heap — see `request_adapter` / `Internal.wait_until` for why the
    # callback's `userdata1` must outlive a timed-out stack frame.
    result = Pointer(DeviceResult).malloc(1)
    result.value = DeviceResult.new

    descriptor = LibWGPU::DeviceDescriptor.new

    # wgpu.h DeviceExtras: record every API call to a trace directory for
    # later replay/debugging. The struct lives in this frame for the whole
    # request (declared unconditionally, chained only when asked).
    extras = LibWGPU::DeviceExtras.new
    if trace_path
      extras.chain = LibWGPU::ChainedStruct.new(
        next_: Pointer(LibWGPU::ChainedStruct).null,
        s_type: LibWGPU::SType::DeviceExtras)
      extras.trace_path = string_view(trace_path)
      descriptor.next_in_chain = pointerof(extras).as(Pointer(LibWGPU::ChainedStruct))
    end

    # Optional features to enable on the device — standard `FeatureName`
    # values and the wgpu-native ones merged into the same enum from
    # wgpu.h (e.g. `MultiDrawIndirectCount`, `ClearTexture`). Requesting
    # an unsupported feature fails the request.
    features = required_features.to_a
    unless features.empty?
      descriptor.required_feature_count = LibC::SizeT.new(features.size)
      descriptor.required_features = features.to_unsafe
    end

    # Optional required limits, with wgpu.h `NativeLimits` chained onto
    # them (e.g. `max_binding_array_elements_per_shader_stage`, which the
    # adapter limits often leave at 0 on Vulkan). `required_limits` is
    # typically a copy of `Adapter#limits` with fields lowered/raised; given
    # `native_limits` alone, it is the adapter's (a zeroed struct would ask
    # for a device without any resource, which wgpu refuses). Both structs
    # live in this frame for the call.
    limits = required_limits || LibWGPU::Limits.new
    if native_limits && !required_limits
      status = LibWGPU.adapter_get_limits(adapter, pointerof(limits))
      raise Error.new("adapter_get_limits failed") unless status.success?
    end
    native = native_limits || LibWGPU::NativeLimits.new
    if required_limits || native_limits
      if native_limits
        native.chain = LibWGPU::ChainedStruct.new(s_type: LibWGPU::SType::NativeLimits)
        limits.next_in_chain = pointerof(native).as(Pointer(LibWGPU::ChainedStruct))
      end
      descriptor.required_limits = pointerof(limits)
    end

    # Default error plumbing: wgpu-native only delivers uncaptured errors and
    # device-loss through these callbacks, and the zeroed default ("no
    # callback") drops them on the floor. Route both to STDERR/Log. Note: the
    # uncaptured-error info has no `mode` field in webgpu.h — it fires
    # synchronously at the offending call, so no CallbackMode applies to it.
    descriptor.device_lost_callback_info = LibWGPU::DeviceLostCallbackInfo.new(
      mode: LibWGPU::CallbackMode::AllowProcessEvents,
      callback: device_lost_callback || WGPU_DEVICE_LOST_CALLBACK,
    )
    descriptor.uncaptured_error_callback_info = LibWGPU::UncapturedErrorCallbackInfo.new(
      callback: uncaptured_error_callback || WGPU_UNCAPTURED_ERROR_CALLBACK,
    )

    callback = ->(status : LibWGPU::RequestDeviceStatus, device : LibWGPU::Device, message : LibWGPU::StringView, u1 : Void*, _u2 : Void*) do
      r = u1.as(Pointer(DeviceResult))
      r.value.handle = device
      r.value.status = status
      r.value.message = WGPU.view_to_s(message)
      r.value.done = true
      nil
    end

    info = LibWGPU::RequestDeviceCallbackInfo.new
    info.mode = LibWGPU::CallbackMode::AllowProcessEvents
    info.callback = callback
    info.userdata1 = result.as(Void*)

    LibWGPU.adapter_request_device(adapter, pointerof(descriptor), info)
    Internal.wait_until(instance, result.as(Void*), timeout) { result.value.done }

    unless result.value.status.success?
      raise Error.new("request_device failed: #{result.value.status} #{result.value.message}")
    end
    result.value.handle
  end

  # Yields a device and guarantees release upon block exit.
  def self.request_device(instance : LibWGPU::Instance, adapter : LibWGPU::Adapter,
                          device_lost_callback : LibWGPU::DeviceLostCallback? = nil,
                          uncaptured_error_callback : LibWGPU::UncapturedErrorCallback? = nil,
                          timeout : Time::Span = 5.seconds,
                          trace_path : String? = nil,
                          required_features : Enumerable(LibWGPU::FeatureName) = [] of LibWGPU::FeatureName,
                          required_limits : LibWGPU::Limits? = nil,
                          native_limits : LibWGPU::NativeLimits? = nil,
                          & : LibWGPU::Device ->)
    device = request_device(instance, adapter, device_lost_callback, uncaptured_error_callback, timeout, trace_path, required_features, required_limits, native_limits)
    begin
      yield device
    ensure
      LibWGPU.device_release(device)
    end
  end

  # ------------------------------------------------------------------
  # Buffer mapping (for reading) — synchronous.
  # ------------------------------------------------------------------

  def self.map_buffer_read(instance : LibWGPU::Instance, buffer : LibWGPU::Buffer, size : UInt64, offset : UInt64 = 0_u64,
                           timeout : Time::Span = 5.seconds)
    Internal.map_buffer(instance, buffer, LibWGPU::MapMode::Read, offset, size, timeout)
  end

  # Boxed callback results retained after a timed-out wait — see
  # `Internal::PENDING_TIMEOUT_RESULTS`. Same objects, kept here for
  # backward compatibility.
  PENDING_TIMEOUT_MUTEX   = Internal::PENDING_TIMEOUT_MUTEX
  PENDING_TIMEOUT_RESULTS = Internal::PENDING_TIMEOUT_RESULTS

  # ==================================================================
  # Teardown helpers
  #
  # Each wgpu handle type is a distinct `*_release` FFI call, and the handles are
  # all `Void*` typedefs — so a single "detect the type and release it" method is
  # impossible (Crystal collapses the typedefs to `Void*` and can neither overload
  # nor branch on them). Instead these group the handles that a render pass always
  # produces together, releasing each with its correct function in dependency order.
  # ==================================================================

  # Releases the transient handles of one render pass: the submitted command
  # buffer, then the pass encoder, then the command encoder. Pass them in that
  # order (their types are all `Void*`, so the order is the contract).
  def self.release_pass(command_buffer : LibWGPU::CommandBuffer,
                        pass : LibWGPU::RenderPassEncoder,
                        encoder : LibWGPU::CommandEncoder) : Nil
    LibWGPU.command_buffer_release(command_buffer) unless command_buffer.null?
    LibWGPU.render_pass_encoder_release(pass) unless pass.null?
    LibWGPU.command_encoder_release(encoder) unless encoder.null?
  end

  # Releases a surface frame's view and its backing surface texture (after
  # `surface_present`).
  def self.release_surface(view : LibWGPU::TextureView, texture : LibWGPU::Texture) : Nil
    LibWGPU.texture_view_release(view) unless view.null?
    LibWGPU.texture_release(texture) unless texture.null?
  end

  # ==================================================================
  # Compute
  #
  # High-level helpers over the raw compute FFI in `native.cr`. They cover the
  # usual GPGPU chain: shader -> buffers -> pipeline (auto layout) -> bind group
  # -> dispatch -> readback.
  #
  # GC note: `WGPU.string_view` does not copy, so every `String` passed here
  # (WGSL source, entry point, labels) must stay alive for the duration of the
  # call. They do — each is a method argument, alive until the wgpu call that
  # consumes it returns, and wgpu copies the bytes at creation time.
  # ==================================================================

  # Compiles a WGSL source into a shader module.
  def self.create_shader_module(device : LibWGPU::Device, wgsl : String, label : String? = nil) : LibWGPU::ShaderModule
    # Build the inner structs whole (never `x.chain.s_type = ...`): a lib-struct
    # getter returns a copy, so nested field assignment would be silently lost.
    chain = LibWGPU::ChainedStruct.new(s_type: LibWGPU::SType::ShaderSourceWGSL)
    source = LibWGPU::ShaderSourceWGSL.new(chain: chain, code: string_view(wgsl))

    desc = LibWGPU::ShaderModuleDescriptor.new(
      next_in_chain: pointerof(source).as(Pointer(LibWGPU::ChainedStruct)),
      label: Internal.label_view(label),
    )

    mod = LibWGPU.device_create_shader_module(device, pointerof(desc))
    raise Error.new("device_create_shader_module returned NULL") if mod.null?
    mod
  end

  # Yields a shader module and guarantees release upon block exit.
  def self.create_shader_module(device : LibWGPU::Device, wgsl : String, label : String? = nil, & : LibWGPU::ShaderModule ->)
    mod = create_shader_module(device, wgsl, label)
    begin
      yield mod
    ensure
      LibWGPU.shader_module_release(mod)
    end
  end

  # Allocates a GPU buffer of `size` bytes with the given usage flags.
  #
  #   WGPU.create_buffer(device, 1024_u64, LibWGPU::BufferUsage::Storage | LibWGPU::BufferUsage::CopySrc)
  def self.create_buffer(device : LibWGPU::Device, size : UInt64, usage : LibWGPU::BufferUsage,
                         label : String? = nil, mapped_at_creation : Bool = false) : LibWGPU::Buffer
    desc = LibWGPU::BufferDescriptor.new(
      label: Internal.label_view(label),
      usage: usage,
      size: size,
      mapped_at_creation: (mapped_at_creation ? 1_u32 : 0_u32),
    )
    buffer = LibWGPU.device_create_buffer(device, pointerof(desc))
    raise Error.new("device_create_buffer returned NULL") if buffer.null?
    buffer
  end

  # Yields a buffer and guarantees release upon block exit.
  def self.create_buffer(device : LibWGPU::Device, size : UInt64, usage : LibWGPU::BufferUsage,
                         label : String? = nil, mapped_at_creation : Bool = false, & : LibWGPU::Buffer ->)
    buffer = create_buffer(device, size, usage, label, mapped_at_creation)
    begin
      yield buffer
    ensure
      LibWGPU.buffer_release(buffer)
    end
  end

  # Allocates a buffer and uploads `data` into it in one step. `CopyDst` is
  # OR-ed into the usage automatically (required by the upload). The data
  # must be a multiple of 4 bytes long, like every buffer upload: raises
  # `WGPU::ValidationError` otherwise.
  #
  #   data = Slice(Float32).new(256) { |i| i.to_f32 }
  #   buf  = WGPU.create_buffer_with_data(device, data, LibWGPU::BufferUsage::Storage)
  def self.create_buffer_with_data(device : LibWGPU::Device, data : Slice, usage : LibWGPU::BufferUsage,
                                   label : String? = nil) : LibWGPU::Buffer
    size = data.bytesize.to_u64
    unless size % 4 == 0
      raise ValidationError.new("create_buffer_with_data: the data must be a multiple of 4 bytes long, not #{size}")
    end
    buffer = create_buffer(device, size, usage | LibWGPU::BufferUsage::CopyDst, label)
    begin
      write_buffer(device, buffer, data)
    rescue ex
      LibWGPU.buffer_release(buffer)
      raise ex
    end
    buffer
  end

  # Yields a buffer with uploaded data and guarantees release upon block exit.
  def self.create_buffer_with_data(device : LibWGPU::Device, data : Slice, usage : LibWGPU::BufferUsage,
                                   label : String? = nil, & : LibWGPU::Buffer ->)
    buffer = create_buffer_with_data(device, data, usage, label)
    begin
      yield buffer
    ensure
      LibWGPU.buffer_release(buffer)
    end
  end

  # Uploads `data` (any typed Slice, e.g. `Slice(Float32)` or `Bytes`) into an
  # existing buffer at `offset` bytes. The buffer must have `CopyDst` usage.
  def self.write_buffer(device : LibWGPU::Device, buffer : LibWGPU::Buffer, data : Slice, offset : UInt64 = 0_u64) : Nil
    queue = LibWGPU.device_get_queue(device)
    raise Error.new("device_get_queue returned NULL") if queue.null?
    begin
      LibWGPU.queue_write_buffer(queue, buffer, offset, data.to_unsafe.as(Pointer(Void)), LibC::SizeT.new(data.bytesize))
    ensure
      LibWGPU.queue_release(queue) # device_get_queue returns an owned (ref-counted) handle
    end
  end

  # Creates a compute pipeline from a shader module and entry point.
  #
  # With the default `layout` (NULL) wgpu derives the bind group layouts from
  # the shader ("auto" layout) — grab them back with `compute_bind_group_layout`.
  def self.create_compute_pipeline(device : LibWGPU::Device, mod : LibWGPU::ShaderModule,
                                   entry_point : String = "main",
                                   layout : LibWGPU::PipelineLayout = WGPU.null(LibWGPU::PipelineLayout),
                                   label : String? = nil) : LibWGPU::ComputePipeline
    state = LibWGPU::ComputeState.new(module_: mod, entry_point: string_view(entry_point))
    desc = LibWGPU::ComputePipelineDescriptor.new(
      label: Internal.label_view(label),
      layout: layout,
      compute: state,
    )
    pipeline = LibWGPU.device_create_compute_pipeline(device, pointerof(desc))
    raise Error.new("device_create_compute_pipeline returned NULL") if pipeline.null?
    pipeline
  end

  # Yields a compute pipeline and guarantees release upon block exit.
  def self.create_compute_pipeline(device : LibWGPU::Device, mod : LibWGPU::ShaderModule,
                                   entry_point : String = "main",
                                   layout : LibWGPU::PipelineLayout = WGPU.null(LibWGPU::PipelineLayout),
                                   label : String? = nil, & : LibWGPU::ComputePipeline ->)
    pipeline = create_compute_pipeline(device, mod, entry_point, layout, label)
    begin
      yield pipeline
    ensure
      LibWGPU.compute_pipeline_release(pipeline)
    end
  end

  # `create_compute_pipeline` through the async API shape. NOTE: the C
  # entry point `wgpuDeviceCreateComputePipelineAsync` is an
  # `unimplemented!()` stub in wgpu-native v29 (calling it aborts), so this
  # delegates to the synchronous creation above and blocks until ready.
  def self.create_compute_pipeline_async(device : LibWGPU::Device, mod : LibWGPU::ShaderModule,
                                         entry_point : String = "main",
                                         layout : LibWGPU::PipelineLayout = WGPU.null(LibWGPU::PipelineLayout),
                                         label : String? = nil) : LibWGPU::ComputePipeline
    create_compute_pipeline(device, mod, entry_point, layout, label)
  end

  # Returns the auto-derived bind group layout of a compute pipeline for `group`.
  def self.compute_bind_group_layout(pipeline : LibWGPU::ComputePipeline, group : UInt32 = 0_u32) : LibWGPU::BindGroupLayout
    layout = LibWGPU.compute_pipeline_get_bind_group_layout(pipeline, group)
    raise Error.new("compute_pipeline_get_bind_group_layout returned NULL") if layout.null?
    layout
  end

  # Yields the auto-derived bind group layout and guarantees release upon block exit.
  def self.compute_bind_group_layout(pipeline : LibWGPU::ComputePipeline, group : UInt32 = 0_u32, & : LibWGPU::BindGroupLayout ->)
    layout = compute_bind_group_layout(pipeline, group)
    begin
      yield layout
    ensure
      LibWGPU.bind_group_layout_release(layout)
    end
  end

  # Binds buffers to a layout. Each entry is `{binding, buffer, size_in_bytes}`
  # (offset 0, whole binding). Pass the buffer's own size for `size_in_bytes`.
  #
  #   bg = WGPU.create_bind_group(device, layout, [
  #     {0_u32, input_buf,  in_size},
  #     {1_u32, output_buf, out_size},
  #   ])
  def self.create_bind_group(device : LibWGPU::Device, layout : LibWGPU::BindGroupLayout,
                             buffers : Array(Tuple(UInt32, LibWGPU::Buffer, UInt64)),
                             label : String? = nil) : LibWGPU::BindGroup
    entries = buffers.map do |(binding, buffer, size)|
      LibWGPU::BindGroupEntry.new(binding: binding, buffer: buffer, offset: 0_u64, size: size)
    end

    desc = LibWGPU::BindGroupDescriptor.new(
      label: Internal.label_view(label),
      layout: layout,
      entry_count: LibC::SizeT.new(entries.size),
      entries: entries.to_unsafe,
    )
    bind_group = LibWGPU.device_create_bind_group(device, pointerof(desc))
    raise Error.new("device_create_bind_group returned NULL") if bind_group.null?
    bind_group
  end

  # Yields a bind group and guarantees release upon block exit.
  def self.create_bind_group(device : LibWGPU::Device, layout : LibWGPU::BindGroupLayout,
                             buffers : Array(Tuple(UInt32, LibWGPU::Buffer, UInt64)),
                             label : String? = nil, & : LibWGPU::BindGroup ->)
    bind_group = create_bind_group(device, layout, buffers, label)
    begin
      yield bind_group
    ensure
      LibWGPU.bind_group_release(bind_group)
    end
  end

  # Records and submits a single compute pass: set pipeline + bind group (at
  # group 0), dispatch `(x, y, z)` workgroups, submit to the queue.
  #
  # This does NOT wait for completion. Use `read_buffer` (which maps, and so
  # blocks until the submitted work is done) to read results back.
  def self.dispatch(device : LibWGPU::Device, pipeline : LibWGPU::ComputePipeline, bind_group : LibWGPU::BindGroup,
                    workgroups_x : UInt32, workgroups_y : UInt32 = 1_u32, workgroups_z : UInt32 = 1_u32) : Nil
    queue = LibWGPU.device_get_queue(device)
    raise Error.new("device_get_queue returned NULL") if queue.null?

    # Track the transient encoder/pass so `ensure` can release them even if a
    # raise fires mid-record; both start NULL and are released only once created.
    encoder = WGPU.null(LibWGPU::CommandEncoder)
    pass = WGPU.null(LibWGPU::ComputePassEncoder)
    cmd = WGPU.null(LibWGPU::CommandBuffer)
    begin
      # Check the encoding before submitting: wgpu-native aborts the process
      # when an invalid command buffer is submitted. Raises WGPU::ValidationError
      # instead (handles are assigned inside so `ensure` releases them anyway).
      Internal.checked(device) do
        enc_desc = LibWGPU::CommandEncoderDescriptor.new(label: empty_string_view)
        encoder = LibWGPU.device_create_command_encoder(device, pointerof(enc_desc))
        raise Error.new("device_create_command_encoder returned NULL") if encoder.null?

        pass_desc = LibWGPU::ComputePassDescriptor.new(label: empty_string_view)
        pass = LibWGPU.command_encoder_begin_compute_pass(encoder, pointerof(pass_desc))
        raise Error.new("command_encoder_begin_compute_pass returned NULL") if pass.null?

        LibWGPU.compute_pass_encoder_set_pipeline(pass, pipeline)
        LibWGPU.compute_pass_encoder_set_bind_group(pass, 0_u32, bind_group, LibC::SizeT.new(0), Pointer(UInt32).null)
        LibWGPU.compute_pass_encoder_dispatch_workgroups(pass, workgroups_x, workgroups_y, workgroups_z)
        LibWGPU.compute_pass_encoder_end(pass)

        cmd_desc = LibWGPU::CommandBufferDescriptor.new(label: empty_string_view)
        cmd = LibWGPU.command_encoder_finish(encoder, pointerof(cmd_desc))
        raise Error.new("command_encoder_finish returned NULL") if cmd.null?
      end

      LibWGPU.queue_submit(queue, LibC::SizeT.new(1), pointerof(cmd))
    ensure
      LibWGPU.command_buffer_release(cmd) unless cmd.null?
      LibWGPU.compute_pass_encoder_release(pass) unless pass.null?
      LibWGPU.command_encoder_release(encoder) unless encoder.null?
      LibWGPU.queue_release(queue) # device_get_queue returns an owned (ref-counted) handle
    end
  end

  # Reads `size` bytes back from a GPU buffer into a `Bytes` on the CPU.
  #
  # Copies `source` into a transient MapRead staging buffer, submits, then
  # blocks (via `map_buffer_read`) until the copy completes. `source` must have
  # `CopySrc` usage. Reinterpret the result with e.g. `bytes.unsafe_slice_of(Float32)`.
  def self.read_buffer(instance : LibWGPU::Instance, device : LibWGPU::Device,
                       source : LibWGPU::Buffer, size : UInt64) : Bytes
    staging = create_buffer(device, size,
      LibWGPU::BufferUsage::MapRead | LibWGPU::BufferUsage::CopyDst, "wgpu-cr readback")

    # `staging` must be released even if mapping or read-back raises. `mapped`
    # tracks whether the buffer got mapped, so `ensure` only unmaps a mapped one.
    mapped = false
    begin
      queue = LibWGPU.device_get_queue(device)
      raise Error.new("device_get_queue returned NULL") if queue.null?
      begin
        enc_desc = LibWGPU::CommandEncoderDescriptor.new(label: empty_string_view)
        encoder = LibWGPU.device_create_command_encoder(device, pointerof(enc_desc))
        raise Error.new("device_create_command_encoder returned NULL") if encoder.null?
        begin
          # Check the copy before submitting (see `dispatch`).
          cmd = WGPU.null(LibWGPU::CommandBuffer)
          begin
            Internal.checked(device) do
              LibWGPU.command_encoder_copy_buffer_to_buffer(encoder, source, 0_u64, staging, 0_u64, size)
              cmd_desc = LibWGPU::CommandBufferDescriptor.new(label: empty_string_view)
              cmd = LibWGPU.command_encoder_finish(encoder, pointerof(cmd_desc))
            end
          rescue ex
            LibWGPU.command_buffer_release(cmd) unless cmd.null?
            raise ex
          end
          raise Error.new("command_encoder_finish returned NULL") if cmd.null?
          begin
            LibWGPU.queue_submit(queue, LibC::SizeT.new(1), pointerof(cmd))
          ensure
            LibWGPU.command_buffer_release(cmd)
          end
        ensure
          LibWGPU.command_encoder_release(encoder)
        end
      ensure
        LibWGPU.queue_release(queue) # device_get_queue returns an owned (ref-counted) handle
      end

      map_buffer_read(instance, staging, size)
      mapped = true

      ptr = LibWGPU.buffer_get_const_mapped_range(staging, LibC::SizeT.new(0), LibC::SizeT.new(size))
      raise Error.new("buffer_get_const_mapped_range returned NULL") if ptr.null?

      bytes = Bytes.new(size)
      bytes.copy_from(ptr.as(UInt8*), size)
      bytes
    ensure
      LibWGPU.buffer_unmap(staging) if mapped
      LibWGPU.buffer_release(staging)
    end
  end
end
