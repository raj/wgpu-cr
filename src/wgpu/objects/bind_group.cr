module WGPU
  # Resources bound to a pipeline, from `Device#create_bind_group`.
  #
  # wgpu keeps the bound resources alive on the C side, so the wrappers of
  # the buffers, views and samplers may be released before the bind group.
  class BindGroup < GPUObject(LibWGPU::BindGroup)
    getter device : Device
    # Buffers bound by this group (checked by `Queue#submit`, see `CommandEncoder`).
    getter buffers : Array(Buffer)
    # Textures bound by this group, through their views (same check).
    getter textures : Array(Texture)

    # Wraps `handle`, taking ownership of one reference.
    def initialize(@device : Device, handle : LibWGPU::BindGroup, label : String? = nil,
                   @buffers : Array(Buffer) = [] of Buffer,
                   @textures : Array(Texture) = [] of Texture)
      super(handle, label)
    end

    private def release_handle : Nil
      LibWGPU.bind_group_release(@handle)
    end
  end

  # One built bind group entry plus its wgpu.h extras (for binding arrays)
  # and the handle arrays the extras point into (retained by the caller
  # for the duration of bind group creation).
  record BuiltBindGroupEntry,
    entry : LibWGPU::BindGroupEntry,
    extras : LibWGPU::BindGroupEntryExtras?,
    buffers : Array(LibWGPU::Buffer),
    samplers : Array(LibWGPU::Sampler),
    texture_views : Array(LibWGPU::TextureView)

  module Internal
    # The buffer behind a bind group resource, if any.
    def bound_buffer(resource : Buffer) : Buffer?
      resource
    end

    def bound_buffer(resource : BufferBinding) : Buffer?
      resource.buffer
    end

    def bound_buffer(resource : Sampler | TextureView) : Buffer?
      nil
    end

    # All buffers behind a bind group resource (arrays included), for the
    # submit-time mapped/destroyed check.
    def bound_buffers(resource : Buffer | BufferBinding) : Array(Buffer)
      [bound_buffer(resource).not_nil!]
    end

    def bound_buffers(resource : Array(Buffer) | Array(BufferBinding)) : Array(Buffer)
      resource.map { |r| bound_buffer(r).not_nil! }
    end

    def bound_buffers(resource : Sampler | TextureView | Array(Sampler) | Array(TextureView)) : Array(Buffer)
      [] of Buffer
    end

    # All textures behind a bind group resource (arrays included), same use.
    def bound_textures(resource : TextureView) : Array(Texture)
      [resource.texture]
    end

    def bound_textures(resource : Array(TextureView)) : Array(Texture)
      resource.map(&.texture)
    end

    def bound_textures(resource : Buffer | BufferBinding | Sampler | Array(Buffer) | Array(BufferBinding) | Array(Sampler)) : Array(Texture)
      [] of Texture
    end

    # Chained extras retained for layout entries with a binding-array
    # `count`: the extras struct must outlive the (by-value) entry, so it
    # is heap-allocated here and retained for the process lifetime (one
    # small struct per array layout entry ever built — same trade-off as
    # the timed-out callback boxes in `Internal`).
    RETAINED_LAYOUT_EXTRAS = [] of Void*

    def with_binding_array_count(entry : LibWGPU::BindGroupLayoutEntry, count : Int) : LibWGPU::BindGroupLayoutEntry
      ptr = Pointer(LibWGPU::BindGroupLayoutEntryExtras).malloc(1)
      ptr.value = LibWGPU::BindGroupLayoutEntryExtras.new(
        chain: LibWGPU::ChainedStruct.new(s_type: LibWGPU::SType::BindGroupLayoutEntryExtras),
        count: count.to_u32)
      RETAINED_LAYOUT_EXTRAS << ptr.as(Void*)
      entry.next_in_chain = ptr.as(Pointer(LibWGPU::ChainedStruct))
      entry.binding_array_size = count.to_u32
      entry
    end

    # `BuiltBindGroupEntry` for a single resource (no extras).
    def bind_group_entry_parts(binding : Int, resource : Buffer) : BuiltBindGroupEntry
      bind_group_entry_parts(binding, BufferBinding.new(resource))
    end

    def bind_group_entry_parts(binding : Int, range : BufferBinding) : BuiltBindGroupEntry
      BuiltBindGroupEntry.new(
        entry: bind_group_entry(binding, range),
        extras: nil,
        buffers: [] of LibWGPU::Buffer,
        samplers: [] of LibWGPU::Sampler,
        texture_views: [] of LibWGPU::TextureView)
    end

    def bind_group_entry_parts(binding : Int, sampler : Sampler) : BuiltBindGroupEntry
      BuiltBindGroupEntry.new(
        entry: bind_group_entry(binding, sampler),
        extras: nil,
        buffers: [] of LibWGPU::Buffer,
        samplers: [] of LibWGPU::Sampler,
        texture_views: [] of LibWGPU::TextureView)
    end

    def bind_group_entry_parts(binding : Int, view : TextureView) : BuiltBindGroupEntry
      BuiltBindGroupEntry.new(
        entry: bind_group_entry(binding, view),
        extras: nil,
        buffers: [] of LibWGPU::Buffer,
        samplers: [] of LibWGPU::Sampler,
        texture_views: [] of LibWGPU::TextureView)
    end

    # `BuiltBindGroupEntry` for a binding array of buffers. The entry's
    # primary fields stay null (wgpu-native only reads the extras then —
    # or ignores them entirely if a primary is set); every buffer is bound
    # with the entry's offset/size (whole buffer when size is 0).
    def bind_group_entry_parts(binding : Int, buffers : Array(Buffer)) : BuiltBindGroupEntry
      # Whole-buffer ranges (size 0 in the extras mapping means "whole").
      bind_group_entry_parts(binding, buffers.map { |b| BufferBinding.new(b, size: 0_u64) })
    end

    # :ditto: for buffer ranges — the C extras carry a single offset/size
    # for the whole array, so the first range's apply to every element.
    def bind_group_entry_parts(binding : Int, ranges : Array(BufferBinding)) : BuiltBindGroupEntry
      handles = ranges.map { |r| r.buffer.to_unsafe }
      first = ranges.first?
      extras = LibWGPU::BindGroupEntryExtras.new(
        chain: LibWGPU::ChainedStruct.new(s_type: LibWGPU::SType::BindGroupEntryExtras),
        buffers: handles.to_unsafe,
        buffer_count: LibC::SizeT.new(handles.size))
      BuiltBindGroupEntry.new(
        entry: LibWGPU::BindGroupEntry.new(
          binding: binding.to_u32,
          offset: first.try(&.offset) || 0_u64,
          size: first.try(&.size) || 0_u64),
        extras: extras,
        buffers: handles,
        samplers: [] of LibWGPU::Sampler,
        texture_views: [] of LibWGPU::TextureView)
    end

    def bind_group_entry_parts(binding : Int, samplers : Array(Sampler)) : BuiltBindGroupEntry
      handles = samplers.map { |s| s.to_unsafe }
      extras = LibWGPU::BindGroupEntryExtras.new(
        chain: LibWGPU::ChainedStruct.new(s_type: LibWGPU::SType::BindGroupEntryExtras),
        samplers: handles.to_unsafe,
        sampler_count: LibC::SizeT.new(handles.size))
      BuiltBindGroupEntry.new(
        entry: LibWGPU::BindGroupEntry.new(binding: binding.to_u32),
        extras: extras,
        buffers: [] of LibWGPU::Buffer,
        samplers: handles,
        texture_views: [] of LibWGPU::TextureView)
    end

    def bind_group_entry_parts(binding : Int, views : Array(TextureView)) : BuiltBindGroupEntry
      handles = views.map { |v| v.to_unsafe }
      extras = LibWGPU::BindGroupEntryExtras.new(
        chain: LibWGPU::ChainedStruct.new(s_type: LibWGPU::SType::BindGroupEntryExtras),
        texture_views: handles.to_unsafe,
        texture_view_count: LibC::SizeT.new(handles.size))
      BuiltBindGroupEntry.new(
        entry: LibWGPU::BindGroupEntry.new(binding: binding.to_u32),
        extras: extras,
        buffers: [] of LibWGPU::Buffer,
        samplers: [] of LibWGPU::Sampler,
        texture_views: handles)
    end

    # One `WGPUBindGroupEntry` per kind of bindable resource. Overloads, so a
    # Hash whose values are a union dispatches per entry at runtime, and an
    # unsupported resource type is a compile-time error.
    def bind_group_entry(binding : Int, buffer : Buffer) : LibWGPU::BindGroupEntry
      bind_group_entry(binding, BufferBinding.new(buffer))
    end

    def bind_group_entry(binding : Int, range : BufferBinding) : LibWGPU::BindGroupEntry
      LibWGPU::BindGroupEntry.new(binding: binding.to_u32, buffer: range.buffer.to_unsafe,
        offset: range.offset, size: range.size)
    end

    def bind_group_entry(binding : Int, sampler : Sampler) : LibWGPU::BindGroupEntry
      LibWGPU::BindGroupEntry.new(binding: binding.to_u32, sampler: sampler.to_unsafe)
    end

    def bind_group_entry(binding : Int, view : TextureView) : LibWGPU::BindGroupEntry
      LibWGPU::BindGroupEntry.new(binding: binding.to_u32, texture_view: view.to_unsafe)
    end
  end
end
