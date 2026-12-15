module WGPU
  # Automatic timestamp writes at the boundaries of a pass: `beginning_index`
  # is written when the pass starts, `end_index` when it ends (each may be
  # left undefined (`QUERY_SET_INDEX_UNDEFINED`) to skip that boundary).
  # The referenced set must be a timestamp query set on the same device,
  # with the `TimestampQuery` feature enabled.
  record TimestampWrites,
    query_set : QuerySet,
    beginning_index : UInt32 = LibWGPU::QUERY_SET_INDEX_UNDEFINED,
    end_index : UInt32 = LibWGPU::QUERY_SET_INDEX_UNDEFINED

  # A set of query slots (`LibWGPU::QueryType`: occlusion, timestamp, or —
  # with the native pipeline-statistics feature — pipeline statistics),
  # created by `Device#create_query_set`. Keeps its `Device` alive.
  #
  # Results are read back by resolving the set into a buffer with
  # `CommandEncoder#resolve_query_set` (destination needs `QueryResolve`
  # usage — and `CopyDst` with wgpu-native/Vulkan), then reading that
  # buffer: one `UInt64` per (query, statistic).
  class QuerySet < GPUObject(LibWGPU::QuerySet)
    getter device : Device

    # Wraps `handle`, taking ownership of one reference.
    def initialize(@device : Device, handle : LibWGPU::QuerySet, label : String? = nil)
      super(handle, label)
    end

    # The type this set was created with.
    def type : LibWGPU::QueryType
      LibWGPU.query_set_get_type(handle)
    end

    # Number of query slots in the set.
    def count : UInt32
      LibWGPU.query_set_get_count(handle)
    end

    private def release_handle : Nil
      LibWGPU.query_set_release(@handle)
    end
  end

  module Internal
    def pass_timestamp_writes(writes : TimestampWrites) : LibWGPU::PassTimestampWrites
      LibWGPU::PassTimestampWrites.new(
        query_set: writes.query_set.to_unsafe,
        beginning_of_pass_write_index: writes.beginning_index,
        end_of_pass_write_index: writes.end_index,
      )
    end
  end
end
