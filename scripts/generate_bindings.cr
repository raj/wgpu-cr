# Crystal FFI bindings generator for wgpu-native.
#
# Reads the C headers `vendor/wgpu-native/include/webgpu/webgpu.h` (the
# standard WebGPU C API) and `wgpu.h` (the wgpu-native extensions on top of
# it) — the ABI source of truth — and emits `src/wgpu/native.cr` containing
# `lib LibWGPU`. Extension enums whose values extend a standard enum
# (native features in `FeatureName`, native `SType`s in `SType`, …) are
# merged into that enum, because that is how the C API consumes them.
#
# Usage : crystal run scripts/generate_bindings.cr
#         (or: shards run wgpu-gen)
#
# The header is regular and machine-generated: we don't need a real C
# preprocessor. We strip comments + attribute macros, then parse each
# construct with a regular expression.

ROOT       = File.expand_path("..", __DIR__)
HEADER     = File.join(ROOT, "vendor", "wgpu-native", "include", "webgpu", "webgpu.h")
EXT_HEADER = File.join(ROOT, "vendor", "wgpu-native", "include", "webgpu", "wgpu.h")
OUT        = File.join(ROOT, "src", "wgpu", "native.cr")
VERSION    = (v = File.join(ROOT, "vendor", "wgpu-native", "VERSION")) && File.exists?(v) ? File.read(v).strip : "unknown"

abort "Header not found: #{HEADER}\nRun scripts/download_wgpu.sh first" unless File.exists?(HEADER)
abort "Header not found: #{EXT_HEADER}\nRun scripts/download_wgpu.sh first" unless File.exists?(EXT_HEADER)

# Crystal keywords that are forbidden as field identifiers.
KEYWORDS = %w[
  abstract alias as begin break case class def do else elsif end ensure enum
  extend false for fun if in include is_a lib macro module next nil of out
  pointerof private protected require rescue return select self sizeof struct
  super then true type typeof uninitialized union unless until verbatim when
  while with yield offsetof annotation asm instance_sizeof
].to_set

# Primitive C types -> Crystal types.
BASE_TYPES = {
  "void"     => "Void",
  "char"     => "LibC::Char",
  "float"    => "Float32",
  "double"   => "Float64",
  "uint8_t"  => "UInt8",
  "uint16_t" => "UInt16",
  "uint32_t" => "UInt32",
  "uint64_t" => "UInt64",
  "int8_t"   => "Int8",
  "int16_t"  => "Int16",
  "int32_t"  => "Int32",
  "int64_t"  => "Int64",
  "size_t"   => "LibC::SizeT",
  "int"      => "LibC::Int",
}

# --- Cleanup ----------------------------------------------------------------

# Both headers are cleaned the same way and concatenated (standard API
# first, extensions second); the scans below then run once over the pair,
# deduplicating anything declared in both.
src = [HEADER, EXT_HEADER].map do |header|
  s = File.read(header)
  # Block comments then line comments.
  s = s.gsub(/\/\*.*?\*\//m, " ")
  s = s.gsub(/\/\/[^\n]*/, " ")
  # Preprocessor conditionals/includes (but keep #define: the constants
  # scan needs it). Otherwise `#endif` right before the first function of
  # wgpu.h leaks into that function's return type.
  s = s.gsub(/^\s*#\s*(?:include|ifdef|ifndef|else|elif|endif)\b[^\n]*/m, " ")
  # Attribute macros and qualifiers with no effect on the Crystal ABI.
  %w[WGPU_NULLABLE WGPU_OBJECT_ATTRIBUTE WGPU_ENUM_ATTRIBUTE WGPU_STRUCTURE_ATTRIBUTE
    WGPU_FUNCTION_ATTRIBUTE WGPU_EXPORT].each do |m|
    s = s.gsub(/\b#{m}\b/, " ")
  end
  s
end.join("\n")

# --- Helpers ----------------------------------------------------------------

# camelCase / PascalCase -> snake_case (handles acronyms: GPUDevice -> gpu_device).
def snake(s : String) : String
  s.gsub(/([A-Z]+)([A-Z][a-z])/, "\\1_\\2")
    .gsub(/([a-z0-9])([A-Z])/, "\\1_\\2")
    .downcase
end

# Crystal type name from a C name (strips the WGPU prefix).
def type_name(c : String) : String
  n = c.lchop("WGPU")
  case n
  when "Bool"  then "CBool" # alias defined inside the lib (WGPUBool = uint32_t)
  when "Flags" then "Flags"
  when "Proc"  then "ProcFn" # avoid clashing with Crystal's ::Proc
  else              n
  end
end

# Maps a C type (already stripped of comments) to the Crystal type.
def map_type(raw : String) : String
  t = raw.strip
  t = t.gsub(/\bconst\b/, " ").gsub(/\bstruct\b/, " ").gsub(/\benum\b/, " ")
  stars = t.count('*')
  t = t.delete('*').strip.gsub(/\s+/, " ")

  base =
    if BASE_TYPES.has_key?(t)
      BASE_TYPES[t]
    elsif t.starts_with?("WGPU")
      type_name(t)
    elsif t.empty?
      "Void"
    else
      # unknown type: pass it through as-is (will be flagged at compile time).
      t
    end

  # `void*` becomes Pointer(Void); otherwise we stack the pointers.
  stars.times { base = "Pointer(#{base})" }
  base
end

# Safe Crystal field identifier.
def field_name(c : String) : String
  n = snake(c)
  n = "_#{n}" if n =~ /^[0-9]/
  n = "#{n}_" if KEYWORDS.includes?(n)
  n
end

# Valid Crystal enum member (constants cannot start with a digit).
def enum_member(name : String) : String
  name =~ /^[0-9]/ ? "N#{name}" : name
end

# wgpu.h enums that extend a standard webgpu.h enum: their values are
# consumed through the standard type (a `WGPUChainedStruct.sType`,
# `requiredFeatures`, a texture format, …), so they merge into it instead
# of becoming a separate Crystal enum a caller would have to cast from.
MERGED_ENUMS = {
  "WGPUNativeSType"                          => "WGPUSType",
  "WGPUNativeFeature"                        => "WGPUFeatureName",
  "WGPUNativeTextureFormat"                  => "WGPUTextureFormat",
  "WGPUNativeAddressMode"                    => "WGPUAddressMode",
  "WGPUNativeQueryType"                      => "WGPUQueryType",
  "WGPUNativeSurfaceGetCurrentTextureStatus" => "WGPUSurfaceGetCurrentTextureStatus",
}

# Some extension values are named after the type they extend rather than
# after their own enum type (`WGPUSType_DeviceExtras`, not
# `WGPUNativeSType_DeviceExtras`).
ENUM_ENTRY_PREFIXES = {
  "WGPUNativeSType"                          => "WGPUSType",
  "WGPUNativeSurfaceGetCurrentTextureStatus" => "WGPUSurfaceGetCurrentTextureStatus",
}

# Crystal name of an enum entry `WGPU..._Member` of C enum `cname`.
def enum_entry_name(cname : String, entry : String) : String
  [cname, ENUM_ENTRY_PREFIXES[cname]?].compact.each do |prefix|
    return enum_member(entry.lchop("#{prefix}_")) if entry.starts_with?("#{prefix}_")
  end
  # Fallback (e.g. a lone `..._Force32`): the trailing component.
  enum_member(entry.split('_').last)
end

# --- Collection -------------------------------------------------------------

handles = [] of String           # opaque type names
aliases = [] of {String, String} # scalar typedefs (WGPUSubmissionIndex = uint64_t, …)
enums = [] of {String, Array({String, String})}
flags = [] of {String, Array({String, String})}
callbacks = [] of {String, String, String} # name, raw params, raw return
structs = [] of {String, Array({String, String})}
unions = [] of {String, Array({String, String})}
funcs = [] of {String, String, String, String} # crystal_name, c_name, params, ret
constants = [] of {String, String}

# Constants: #define WGPU_NAME (VALUE)
src.scan(/#define\s+WGPU_([A-Z0-9_]+)\s+\(([^)]+)\)/) do |m|
  name = m[1]
  val = m[2].strip
  next if name.ends_with?("_ATTRIBUTE") || name == "NULLABLE"
  cry_val = case val
            when "UINT32_C(1)" then "1_u32"
            when "UINT32_C(0)" then "0_u32"
            when "UINT32_MAX"  then "UInt32::MAX"
            when "UINT64_MAX"  then "UInt64::MAX"
            when "SIZE_MAX"    then "LibC::SizeT::MAX"
            when "NAN"         then "Float32::NAN"
            else                    nil
            end
  constants << {name, cry_val} if cry_val && constants.none? { |(n, _)| n == name }
end

# Opaque handles: typedef struct XImpl* WGPUX;
src.scan(/typedef\s+struct\s+\w+Impl\s*\*\s*(WGPU\w+)\s*;/) do |m|
  h = type_name(m[1])
  handles << h unless handles.includes?(h)
end

# Scalar typedefs: typedef <int-ish> WGPUName; (e.g. WGPUSubmissionIndex).
# WGPUFlags / WGPUBool are already emitted as the manual Flags / CBool
# aliases, and the WGPUFlags bitflag typedefs are handled below.
src.scan(/typedef\s+(?:u?int\d+_t|size_t)\s+(WGPU\w+)\s*;/) do |m|
  aname = type_name(m[1])
  next if %w[Flags CBool Bool].includes?(aname)
  base = m[0].split.last(2).first # the primitive, before the typedef name
  aliases << {aname, BASE_TYPES[base]} if BASE_TYPES.has_key?(base) && aliases.none? { |(n, _)| n == aname }
end

# Enums: typedef enum WGPUName { ... } WGPUName;
# Entries are parsed by their full C name, not by an assumed `<Enum>_` prefix:
# extension values are often named after the standard enum they extend
# (see ENUM_ENTRY_PREFIXES). Extension enums listed in MERGED_ENUMS fold
# into their standard counterpart instead of emitting a separate enum.
src.scan(/typedef\s+enum\s+(WGPU\w+)\s*\{(.*?)\}\s*WGPU\w+\s*;/m) do |m|
  cname = m[1]
  target = MERGED_ENUMS[cname]? || cname
  tname = type_name(target)
  existing = enums.find { |(n, _)| n == tname }
  entries = existing ? existing[1] : [] of {String, String}
  m[2].scan(/(WGPU\w+)\s*=\s*(0x[0-9A-Fa-f]+|\d+)/) do |e|
    member = enum_entry_name(cname, e[1])
    entries << {member, e[2]} unless entries.any? { |(n, _)| n == member }
  end
  enums << {tname, entries} unless existing
end

# Bitflags: typedef WGPUFlags WGPUName; + static const WGPUName WGPUName_X = <expr>;
# The value is kept as written: webgpu.h uses hex literals, while wgpu.h
# writes shifts (`1 << 24`) and unions of them (`(1 << 0) | (1 << 2)`) —
# both are valid Crystal expressions in an enum.
src.scan(/typedef\s+WGPUFlags\s+(WGPU\w+)\s*;/) do |m|
  cname = m[1]
  tname = type_name(cname)
  existing = flags.find { |(n, _)| n == tname }
  entries = existing ? existing[1] : [] of {String, String}
  src.scan(/static\s+const\s+#{Regex.escape(cname)}\s+#{Regex.escape(cname)}_(\w+)\s*=\s*([^;]+);/) do |e|
    # Crystal's @[Flags] autogenerates `All` (the union of every member),
    # so the C `..._All = 0` ("all backends", the zero value) becomes
    # `AllBackends`; `::All` must not be passed where the C 0 is meant.
    member = e[1] == "All" ? "AllBackends" : enum_member(e[1])
    val = e[2].gsub(/\s+/, " ").strip
    entries << {member, val} unless entries.any? { |(n, _)| n == member }
  end
  flags << {tname, entries} unless existing
end

# Callbacks: typedef RET (*WGPUName)(PARAMS);
# We skip the `WGPUProc*` typedefs (Dawn-style dispatch table, unused here).
src.scan(/typedef\s+([\w\s]+?\**)\s*\(\s*\*\s*(WGPU\w+)\s*\)\s*\((.*?)\)\s*;/m) do |m|
  next if m[2].starts_with?("WGPUProc")
  cname = type_name(m[2])
  callbacks << {cname, m[3], m[1]} unless callbacks.any? { |(n, _, _)| n == cname }
end

# Structs: typedef struct WGPUName { FIELDS } WGPUName;
src.scan(/typedef\s+struct\s+(WGPU\w+)\s*\{(.*?)\}\s*WGPU\w+\s*;/m) do |m|
  cname = m[1]
  tname = type_name(cname)
  next if structs.any? { |(n, _)| n == tname }
  body = m[2]

  # Anonymous nested union (only WGPUNativeDisplayHandle.data in wgpu.h):
  # lift it into a named Crystal union `<Struct><Field>` and leave a plain
  # field of that (fictitious C) type behind, so the flat split below —
  # and the C layout — stay intact.
  body = body.gsub(/union\s*\{(.*?)\}\s*(\w+)\s*;/m) do |whole|
    um = whole.match(/union\s*\{(.*?)\}\s*(\w+)\s*;/m).not_nil!
    members = [] of {String, String}
    um[1].split(';').each do |raw|
      decl = raw.strip.gsub(/\s+/, " ")
      next if decl.empty?
      if md = decl.match(/^(.*?)(\w+)$/)
        members << {field_name(md[2]), map_type(md[1])}
      end
    end
    uname = "#{tname}#{um[2].capitalize}"
    unions << {uname, members} unless unions.any? { |(n, _)| n == uname }
    " WGPU#{uname} #{um[2]}; "
  end

  fields = [] of {String, String}
  body.split(';').each do |raw|
    decl = raw.strip.gsub(/\s+/, " ")
    next if decl.empty?
    # decl = "<type tokens...> <name>" (no arrays: verified against headers)
    if md = decl.match(/^(.*?)(\w+)$/)
      type_part = md[1]
      name_part = md[2]
      fields << {field_name(name_part), map_type(type_part)}
    end
  end
  structs << {tname, fields}
end

# Functions: RET wgpuName(PARAMS);
# `\s*` before the name, not `\s+`: wgpu.h writes `void *wgpuDeviceGet...`.
# But the name must not be glued to a word character either (`_wgpu_MAKE_...`
# macro invocations in the headers would otherwise match).
src.scan(/(?<![\w*])([\w\s]+?\**)(?<![\w_])\s*(wgpu\w+)\s*\((.*?)\)\s*;/m) do |m|
  ret = m[1]
  cname = m[2]
  params = m[3]
  next if funcs.any? { |(_, cn, _, _)| cn == cname }
  cryname = snake(cname.lchop("wgpu"))
  cryname = "#{cryname}_" if KEYWORDS.includes?(cryname)
  funcs << {cryname, cname, params, ret}
end

# Splits a C parameter list at top-level commas and maps each type.
def map_params(raw : String) : String
  raw = raw.strip
  return "" if raw.empty? || raw == "void"
  parts = [] of String
  raw.split(',').each do |p|
    p = p.strip
    next if p.empty?
    # keep only the type: "TYPE name" -> drop the trailing identifier
    if md = p.match(/^(.*?)(\w+)$/m)
      type_part = md[1].strip
      type_part = p if type_part.empty? # e.g. "void"
      parts << map_type(type_part)
    else
      parts << map_type(p)
    end
  end
  parts.join(", ")
end

# --- Emission ---------------------------------------------------------------

io = String::Builder.new
io << <<-HEADER
# ====================================================================
# GENERATED by scripts/generate_bindings.cr — DO NOT EDIT.
# Source: wgpu-native #{VERSION} (webgpu.h + wgpu.h)
# Regenerate: crystal run scripts/generate_bindings.cr
# ====================================================================
require "./link"

lib LibWGPU
  alias CBool = UInt32
  alias Bool  = CBool # backward compatibility alias
  alias Flags = UInt64
  alias ProcFn = -> Void

HEADER

aliases.each do |aname, atype|
  io << "  alias #{aname} = #{atype}\n"
end
io << "\n" unless aliases.empty?

io << "  # --- Constants ---\n"
constants.each do |cname, cval|
  io << "  #{cname} = #{cval}\n"
end
io << "\n"

io << "  # --- Opaque handles ---\n"
handles.sort.each { |h| io << "  type #{h} = Void*\n" }
io << "\n"

io << "  # --- Enums ---\n"
enums.each do |name, entries|
  io << "  enum #{name}\n"
  entries.each { |mname, val| io << "    #{mname} = #{val}\n" }
  io << "  end\n\n"
end

io << "  # --- Bitflags (WGPUFlags = UInt64) ---\n"
flags.each do |name, entries|
  io << "  @[Flags]\n"
  io << "  enum #{name} : UInt64\n"
  entries.each { |mname, val| io << "    #{mname} = #{val}\n" }
  io << "  end\n\n"
end

io << "  # --- Callbacks ---\n"
callbacks.each do |name, params, ret|
  mp = map_params(params)
  rt = map_type(ret)
  rt_part = rt == "Void" ? "Void" : rt
  io << "  alias #{name} = (#{mp}) -> #{rt_part}\n"
end
io << "\n"

unless unions.empty?
  io << "  # --- Unions (anonymous nested unions, lifted) ---\n"
  unions.each do |name, fields|
    io << "  union #{name}\n"
    fields.each { |fname, ftype| io << "    #{fname} : #{ftype}\n" }
    io << "  end\n\n"
  end
end

io << "  # --- Structs ---\n"
structs.each do |name, fields|
  if fields.empty?
    io << "  struct #{name}\n    _unused : UInt8\n  end\n\n"
  else
    io << "  struct #{name}\n"
    fields.each { |fname, ftype| io << "    #{fname} : #{ftype}\n" }
    io << "  end\n\n"
  end
end

io << "  # --- Functions ---\n"
funcs.each do |cryname, cname, params, ret|
  mp = map_params(params)
  rt = map_type(ret)
  io << "  fun #{cryname} = #{cname}(#{mp}) : #{rt}\n"
end

io << "end\n"

Dir.mkdir_p(File.dirname(OUT))
File.write(OUT, io.to_s)
Process.run("crystal", ["tool", "format", OUT])

puts "Generated #{OUT}"
puts "  constants: #{constants.size}"
puts "  handles:   #{handles.size}"
puts "  aliases:   #{aliases.size}"
puts "  enums:     #{enums.size}"
puts "  bitflags:  #{flags.size}"
puts "  callbacks: #{callbacks.size}"
puts "  unions:    #{unions.size}"
puts "  structs:   #{structs.size}"
puts "  functions: #{funcs.size}"
