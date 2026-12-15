module WGPU
  # No platform display connection (the zero value) for `InstanceExtras`.
  def self.native_display_handle_none : LibWGPU::NativeDisplayHandle
    LibWGPU::NativeDisplayHandle.new
  end

  # Xlib display connection for `InstanceExtras.display_handle` (needed by
  # the GLES backend presenting on X11; other backends ignore it).
  def self.native_display_handle_xlib(display : Void*, screen : Int = 0) : LibWGPU::NativeDisplayHandle
    LibWGPU::NativeDisplayHandle.new(
      type_: LibWGPU::NativeDisplayHandleType::Xlib,
      data: LibWGPU::NativeDisplayHandleData.new(
        xlib: LibWGPU::XlibDisplayHandle.new(display: display, screen: screen.to_i32)))
  end

  # XCB display connection for `InstanceExtras.display_handle`.
  def self.native_display_handle_xcb(connection : Void*, screen : Int = 0) : LibWGPU::NativeDisplayHandle
    LibWGPU::NativeDisplayHandle.new(
      type_: LibWGPU::NativeDisplayHandleType::Xcb,
      data: LibWGPU::NativeDisplayHandleData.new(
        xcb: LibWGPU::XcbDisplayHandle.new(connection: connection, screen: screen.to_i32)))
  end

  # Wayland display connection for `InstanceExtras.display_handle` (needed
  # by the GLES backend presenting on Wayland).
  def self.native_display_handle_wayland(display : Void*) : LibWGPU::NativeDisplayHandle
    LibWGPU::NativeDisplayHandle.new(
      type_: LibWGPU::NativeDisplayHandleType::Wayland,
      data: LibWGPU::NativeDisplayHandleData.new(
        wayland: LibWGPU::WaylandDisplayHandle.new(display: display)))
  end

  # Entry point of the object layer: owns a `WGPUInstance`.
  #
  #   WGPU::Instance.new do |instance|
  #     instance.request_adapter do |adapter|
  #       adapter.request_device do |device|
  #         # …
  #       end
  #     end
  #   end
  class Instance < GPUObject(LibWGPU::Instance)
    # Creates a wgpu instance. Raises `WGPU::Error` if wgpu fails. Pass
    # wgpu.h `InstanceExtras` to select backends, set validation/debug
    # flags, pick DX12/GL options or attach a display handle.
    def initialize(instance_extras : LibWGPU::InstanceExtras? = nil)
      super(WGPU.create_instance(instance_extras))
    end

    # Yields a new instance and releases it when the block exits.
    def self.new(instance_extras : LibWGPU::InstanceExtras? = nil, &)
      new(instance_extras).use { |instance| yield instance }
    end

    # Requests an adapter, blocking (pumping the event loop) until wgpu answers.
    # Raises `WGPU::Error` on failure or after `timeout`.
    def request_adapter(power_preference : LibWGPU::PowerPreference = LibWGPU::PowerPreference::HighPerformance,
                        compatible_surface : LibWGPU::Surface = Internal.null(LibWGPU::Surface),
                        timeout : Time::Span = 5.seconds) : Adapter
      Adapter.new(self, WGPU.request_adapter(handle, power_preference, compatible_surface, timeout))
    end

    # Yields an adapter and releases it when the block exits.
    def request_adapter(power_preference : LibWGPU::PowerPreference = LibWGPU::PowerPreference::HighPerformance,
                        compatible_surface : LibWGPU::Surface = Internal.null(LibWGPU::Surface),
                        timeout : Time::Span = 5.seconds, &)
      request_adapter(power_preference, compatible_surface, timeout).use { |adapter| yield adapter }
    end

    # Runs pending wgpu callbacks (those registered with `AllowProcessEvents`).
    def process_events : Nil
      LibWGPU.instance_process_events(handle)
    end

    # Every adapter this instance can see (wgpu.h `wgpuInstanceEnumerateAdapters`),
    # optionally restricted to `backends` (e.g. `LibWGPU::InstanceBackend::Vulkan`;
    # nil means all — the C zero value, `InstanceBackend::AllBackends`).
    # Unlike `#request_adapter`, no preference/surface filtering applies.
    # Each returned `Adapter` owns its handle: release them when done.
    def enumerate_adapters(backends : LibWGPU::InstanceBackend? = nil) : Array(Adapter)
      options = LibWGPU::InstanceEnumerateAdapterOptions.new
      options_ptr = Pointer(LibWGPU::InstanceEnumerateAdapterOptions).null
      if backends
        options.backends = backends
        options_ptr = pointerof(options)
      end
      count = LibWGPU.instance_enumerate_adapters(handle, options_ptr, Pointer(LibWGPU::Adapter).null)
      return [] of Adapter if count == 0
      handles = Slice(LibWGPU::Adapter).new(count.to_i) { Internal.null(LibWGPU::Adapter) }
      filled = LibWGPU.instance_enumerate_adapters(handle, options_ptr, handles.to_unsafe)
      Array.new(filled.to_i) { |i| Adapter.new(self, handles[i]) }
    end

    # NOTE: no WGSL language feature queries: `wgpuInstanceHasWGSLLanguageFeature`
    # and `wgpuInstanceGetWGSLLanguageFeatures` are `unimplemented!()` stubs
    # that abort the process in wgpu-native v29.

    private def release_handle : Nil
      LibWGPU.instance_release(@handle)
    end
  end
end
