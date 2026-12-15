module WGPU
  # One diagnostic from `ShaderModule#compilation_info`: a compiler
  # error/warning/info with its source position (1-based line/column as
  # reported by the shader compiler; `offset`/`length` are source spans).
  record CompilationMessage,
    message : String,
    kind : LibWGPU::CompilationMessageType,
    line_num : UInt64,
    line_pos : UInt64,
    offset : UInt64,
    length : UInt64

  # The diagnostics of a shader module, from `ShaderModule#compilation_info`.
  record CompilationInfo, messages : Array(CompilationMessage)

  # A compiled shader, created by `Device#create_shader_module`. Keeps its
  # `Device` alive.
  class ShaderModule < GPUObject(LibWGPU::ShaderModule)
    getter device : Device

    # Wraps `handle`, taking ownership of one reference.
    def initialize(@device : Device, handle : LibWGPU::ShaderModule, label : String? = nil)
      super(handle, label)
    end

    # Compilation diagnostics for this module (errors, warnings, infos
    # with source positions), in the standard WebGPU shape.
    #
    # NOTE (wgpu-native v29): the C entry point behind this
    # (`wgpuShaderModuleGetCompilationInfo`) is an `unimplemented!()` stub
    # that aborts the process, so this currently raises `WGPU::Error`
    # instead of calling it. Shader errors are already surfaced at
    # creation: `Device#create_shader_module` runs inside error scopes
    # and raises `WGPU::ValidationError` carrying wgpu's message.
    def compilation_info : CompilationInfo
      raise Error.new(
        "shader compilation info is unavailable: wgpuShaderModuleGetCompilationInfo " \
        "is an unimplemented stub in wgpu-native v29 (calling it would abort); " \
        "shader errors are raised at creation by Device#create_shader_module")
    end

    private def release_handle : Nil
      LibWGPU.shader_module_release(@handle)
    end
  end
end
