module WGPU
  # A device's command queue, obtained from `Device#queue`.
  #
  # The queue holds no Crystal reference to its `Device` (the device caches the
  # queue, so a back-reference would form a cycle the GC never finalizes, see
  # `GPUObject`). It keeps its own reference on the C device handle instead,
  # plus the `Instance` needed to pump events while waiting.
  class Queue < GPUObject(LibWGPU::Queue)
    getter instance : Instance
    @device_handle : LibWGPU::Device

    # Same as `Device#error_checks?` (kept in sync by `Device#error_checks=`):
    # writes, reads and submits raise `WGPU::ValidationError` instead of
    # failing silently or aborting the process.
    property? error_checks : Bool

    # Gets the queue of `device` (prefer `Device#queue`, which caches it).
    def initialize(device : Device)
      @instance = device.instance
      @error_checks = device.error_checks?
      raw = LibWGPU.device_get_queue(device) # owned (+1) reference
      @device_handle = device.to_unsafe
      super(raw)
      LibWGPU.device_add_ref(@device_handle)
    end

    # Uploads `data` (any typed Slice, e.g. `Slice(Float32)` or `Bytes`) into
    # `buffer` at `offset` bytes. The buffer must have `CopyDst` usage.
    def write_buffer(buffer : Buffer, data : Slice, offset : Int = 0) : Nil
      checked do
        LibWGPU.queue_write_buffer(handle, buffer, offset.to_u64,
          data.to_unsafe.as(Void*), LibC::SizeT.new(data.bytesize))
      end
    end

    # Reads `size` bytes of `buffer` back to the CPU, blocking until the GPU
    # work submitted so far is done. `buffer` must have `CopySrc` usage.
    # Reinterpret the result with e.g. `bytes.unsafe_slice_of(Float32)`.
    def read_buffer(buffer : Buffer, size : Int = buffer.size) : Bytes
      Internal.check_submittable([buffer], "Queue#read_buffer")
      WGPU.read_buffer(@instance.to_unsafe, @device_handle, buffer.to_unsafe, size.to_u64)
    end

    # Submits command buffers for execution. They are consumed: released
    # here, so any further use raises `WGPU::Error`.
    #
    #   queue.submit(encoder.finish)
    def submit(*command_buffers : CommandBuffer) : Nil
      submit(command_buffers)
    end

    # :ditto:
    #
    # Raises `WGPU::ValidationError` (without submitting) if a buffer the
    # commands use is still mapped, if a buffer or texture was destroyed, or
    # if a command buffer is given twice: wgpu-native aborts the process on
    # these submit-time errors, error scopes cannot catch them.
    def submit(command_buffers : Enumerable(CommandBuffer)) : Nil
      cmds = command_buffers.to_a
      check_submittable(cmds, "Queue#submit")
      raw = cmds.map(&.to_unsafe)
      LibWGPU.queue_submit(handle, LibC::SizeT.new(raw.size), raw.to_unsafe)
    ensure
      cmds.try &.each(&.release)
    end

    # Submits raw command buffer handles (interop with `LibWGPU`). The caller
    # keeps ownership of them.
    def submit(command_buffers : Enumerable(LibWGPU::CommandBuffer)) : Nil
      cmds = command_buffers.to_a
      LibWGPU.queue_submit(handle, LibC::SizeT.new(cmds.size), cmds.to_unsafe)
    end

    # Like `#submit`, but returns the submission index (wgpu.h
    # `wgpuQueueSubmitForIndex`) identifying this batch: pass it to
    # `Device#poll` to wait for exactly this work.
    #
    #   index = queue.submit_for_index(encoder.finish)
    #   device.poll(wait: true, submission_index: index)
    def submit_for_index(*command_buffers : CommandBuffer) : LibWGPU::SubmissionIndex
      submit_for_index(command_buffers)
    end

    # :ditto:
    def submit_for_index(command_buffers : Enumerable(CommandBuffer)) : LibWGPU::SubmissionIndex
      cmds = command_buffers.to_a
      check_submittable(cmds, "Queue#submit_for_index")
      raw = cmds.map(&.to_unsafe)
      LibWGPU.queue_submit_for_index(handle, LibC::SizeT.new(raw.size), raw.to_unsafe)
    ensure
      cmds.try &.each(&.release)
    end

    # :ditto: (raw handles; the caller keeps ownership of them)
    def submit_for_index(command_buffers : Enumerable(LibWGPU::CommandBuffer)) : LibWGPU::SubmissionIndex
      cmds = command_buffers.to_a
      LibWGPU.queue_submit_for_index(handle, LibC::SizeT.new(cmds.size), cmds.to_unsafe)
    end

    # The queue's timestamp period in nanoseconds (wgpu.h): multiply a raw
    # timestamp-query value by this to get nanoseconds. (With the
    # automatic-timestamp-normalization instance flag it is always 1.0.)
    def timestamp_period : Float32
      LibWGPU.queue_get_timestamp_period(handle)
    end

    # The backend-native Metal command queue (`id<MTLCommandQueue>`,
    # borrowed: valid only while this queue is alive, must not be released
    # by the caller). Returns null on non-Metal backends. (In v29 the
    # wgpu-hal accessor behind it is unavailable, so this is null even on
    # Metal until upstream exposes it again.)
    def native_metal_command_queue : Pointer(Void)
      LibWGPU.queue_get_native_metal_command_queue(handle)
    end

    # Uploads `data` (any typed Slice) into `texture`. `bytes_per_row` is the
    # stride of `data` (no 256 alignment needed here, unlike buffer copies).
    # Covers the whole mip level 0 by default, starting at `origin`.
    def write_texture(texture : Texture, data : Slice, *, bytes_per_row : Int,
                      width : Int = texture.width, height : Int = texture.height,
                      depth_or_array_layers : Int = texture.depth_or_array_layers,
                      rows_per_image : Int = height, data_offset : Int = 0,
                      mip_level : Int = 0, origin : {Int, Int, Int} = {0, 0, 0},
                      aspect : LibWGPU::TextureAspect = LibWGPU::TextureAspect::All) : Nil
      dst = Internal.texel_copy_texture(texture, mip_level, origin, aspect)
      layout = Internal.texel_copy_buffer_layout(data_offset, bytes_per_row, rows_per_image)
      extent = Internal.extent(width, height, depth_or_array_layers)
      checked do
        LibWGPU.queue_write_texture(handle, pointerof(dst), data.to_unsafe.as(Void*),
          LibC::SizeT.new(data.bytesize), pointerof(layout), pointerof(extent))
      end
    end

    private def check_submittable(cmds : Array(CommandBuffer), context : String) : Nil
      cmds.each_with_index do |cmd, i|
        Internal.check_submittable(cmd.used_buffers, context)
        Internal.check_submittable(cmd.used_textures, context)
        if cmds.index! { |other| other.same?(cmd) } < i
          raise ValidationError.new("#{context}: #{cmd} is given twice, it can be submitted only once")
        end
      end
    end

    private def checked(&)
      return yield unless @error_checks
      Internal.checked(@device_handle) { yield }
    end

    private def release_handle : Nil
      LibWGPU.queue_release(@handle)
      LibWGPU.device_release(@device_handle)
    end
  end
end
