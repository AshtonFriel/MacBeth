// tools/reshade/bridge.cpp
//
// Standalone ReShade FX effect compiler for MacBeth (Stage R1A).
//
//   ReShade FX (.fx)  ->  crosire/reshade ReShadeFX front/back end (SPIR-V)
//                     ->  Khronos SPIRV-Cross (CompilerMSL)
//                     ->  Metal Shading Language source + Metal binding slots
//
// The public surface is the pure C ABI declared in macos/FNVReShadeBridge.h.
// Everything else in this translation unit is hidden (compiled with
// -fvisibility=hidden, see tools/reshade/CMakeLists.txt).

#include "FNVReShadeBridge.h"

// ReShadeFX (crosire/reshade, source/effect_*.cpp)
#include "effect_preprocessor.hpp"
#include "effect_parser.hpp"
#include "effect_codegen.hpp"
#include "effect_module.hpp"

// SPIRV-Cross
#include "spirv_msl.hpp"
#include "spirv_common.hpp"

#include <algorithm>
#include <cmath>
#include <cstdarg>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <exception>
#include <filesystem>
#include <memory>
#include <string>
#include <string_view>
#include <unordered_set>
#include <utility>
#include <vector>

#if defined(__GNUC__) || defined(__clang__)
#define FNV_RESHADE_EXPORT extern "C" __attribute__((visibility("default")))
#else
#define FNV_RESHADE_EXPORT extern "C"
#endif

namespace {

// ===========================================================================
// Minimal, dependency-free JSON writer
// ===========================================================================

class json_writer
{
public:
	const std::string &str() const { return _out; }

	void boolean(bool v) { _out += v ? "true" : "false"; }

	void integer(long long v)
	{
		char buffer[32];
		const int n = std::snprintf(buffer, sizeof(buffer), "%lld", v);
		_out.append(buffer, n > 0 ? static_cast<size_t>(n) : 0u);
	}

	void unsigned_integer(unsigned long long v)
	{
		char buffer[32];
		const int n = std::snprintf(buffer, sizeof(buffer), "%llu", v);
		_out.append(buffer, n > 0 ? static_cast<size_t>(n) : 0u);
	}

	// Finite floats only; NaN/Inf are not representable in JSON and are
	// emitted as 0 so the document always stays strictly valid.
	void real(float v)
	{
		if (!std::isfinite(v))
		{
			_out += '0';
			return;
		}
		char buffer[64];
		const int n = std::snprintf(buffer, sizeof(buffer), "%.9g", static_cast<double>(v));
		if (n <= 0)
			_out += '0';
		else
			_out.append(buffer, static_cast<size_t>(n));
	}

	void string(std::string_view v)
	{
		_out += '"';
		for (const char c : v)
		{
			const unsigned char uc = static_cast<unsigned char>(c);
			switch (c)
			{
			case '"':  _out += "\\\""; break;
			case '\\': _out += "\\\\"; break;
			case '\b': _out += "\\b";  break;
			case '\f': _out += "\\f";  break;
			case '\n': _out += "\\n";  break;
			case '\r': _out += "\\r";  break;
			case '\t': _out += "\\t";  break;
			default:
				if (uc < 0x20)
				{
					char buffer[8];
					const int n = std::snprintf(buffer, sizeof(buffer), "\\u%04x", uc);
					if (n > 0)
						_out.append(buffer, static_cast<size_t>(n));
				}
				else
				{
					_out += c;
				}
				break;
			}
		}
		_out += '"';
	}

	void key(std::string_view k) { string(k); _out += ':'; }
	void begin_object() { _out += '{'; }
	void end_object() { _out += '}'; }
	void begin_array() { _out += '['; }
	void end_array() { _out += ']'; }
	void comma() { _out += ','; }

private:
	std::string _out;
};

// ===========================================================================
// Small helpers
// ===========================================================================

void append_message(std::string &target, const std::string &message)
{
	if (message.empty())
		return;
	if (!target.empty() && target.back() != '\n')
		target += '\n';
	target += message;
	if (target.back() != '\n')
		target += '\n';
}

std::string format_string(const char *fmt, ...)
{
	char buffer[512];
	va_list args;
	va_start(args, fmt);
	vsnprintf(buffer, sizeof(buffer), fmt, args);
	va_end(args);
	return std::string(buffer);
}

const char *texture_format_name(reshadefx::texture_format format)
{
	using fmt = reshadefx::texture_format;
	switch (format)
	{
	case fmt::r8:       return "r8";
	case fmt::r16f:     return "r16f";
	case fmt::r16:      return "r16";
	case fmt::r32f:     return "r32f";
	case fmt::r32u:     return "r32u";
	case fmt::r32i:     return "r32i";
	case fmt::rg8:      return "rg8";
	case fmt::rg16f:    return "rg16f";
	case fmt::rg16:     return "rg16";
	case fmt::rg32f:    return "rg32f";
	case fmt::rgba8:    return "rgba8";
	case fmt::rgba16f:  return "rgba16f";
	case fmt::rgba16:   return "rgba16";
	case fmt::rgba32f:  return "rgba32f";
	case fmt::rgba32u:  return "rgba32u";
	case fmt::rgba32i:  return "rgba32i";
	case fmt::rgb10a2:  return "rgb10a2";
	case fmt::rg11b10f: return "rg11b10f";
	case fmt::unknown:
	default:            return "unknown";
	}
}

const char *texture_type_name(reshadefx::texture_type type)
{
	using t = reshadefx::texture_type;
	switch (type)
	{
	case t::texture_1d: return "1d";
	case t::texture_3d: return "3d";
	case t::texture_2d:
	default:            return "2d";
	}
}

const char *address_mode_name(reshadefx::texture_address_mode mode)
{
	using m = reshadefx::texture_address_mode;
	switch (mode)
	{
	case m::wrap:   return "wrap";
	case m::mirror: return "mirror";
	case m::clamp:  return "clamp";
	case m::border: return "border";
	default:        return "clamp";
	}
}

const char *filter_mode_name(reshadefx::filter_mode mode)
{
	using f = reshadefx::filter_mode;
	switch (mode)
	{
	case f::min_mag_mip_point:              return "min_mag_mip_point";
	case f::min_mag_point_mip_linear:       return "min_mag_point_mip_linear";
	case f::min_point_mag_linear_mip_point: return "min_point_mag_linear_mip_point";
	case f::min_point_mag_mip_linear:       return "min_point_mag_mip_linear";
	case f::min_linear_mag_mip_point:       return "min_linear_mag_mip_point";
	case f::min_linear_mag_point_mip_linear:return "min_linear_mag_point_mip_linear";
	case f::min_mag_linear_mip_point:       return "min_mag_linear_mip_point";
	case f::min_mag_mip_linear:
	default:                                return "min_mag_mip_linear";
	}
}

const char *blend_op_name(reshadefx::blend_op op)
{
	using o = reshadefx::blend_op;
	switch (op)
	{
	case o::add:              return "add";
	case o::subtract:         return "subtract";
	case o::reverse_subtract: return "reverse_subtract";
	case o::min:              return "min";
	case o::max:              return "max";
	default:                  return "add";
	}
}

const char *blend_factor_name(reshadefx::blend_factor factor)
{
	using b = reshadefx::blend_factor;
	switch (factor)
	{
	case b::zero:                   return "zero";
	case b::one:                    return "one";
	case b::source_color:           return "source_color";
	case b::one_minus_source_color: return "one_minus_source_color";
	case b::dest_color:             return "dest_color";
	case b::one_minus_dest_color:   return "one_minus_dest_color";
	case b::source_alpha:           return "source_alpha";
	case b::one_minus_source_alpha: return "one_minus_source_alpha";
	case b::dest_alpha:             return "dest_alpha";
	case b::one_minus_dest_alpha:   return "one_minus_dest_alpha";
	default:                        return "zero";
	}
}

const char *primitive_topology_name(reshadefx::primitive_topology topology)
{
	using p = reshadefx::primitive_topology;
	switch (topology)
	{
	case p::point_list:     return "point_list";
	case p::line_list:      return "line_list";
	case p::line_strip:     return "line_strip";
	case p::triangle_list:  return "triangle_list";
	case p::triangle_strip: return "triangle_strip";
	default:                return "triangle_list";
	}
}

const char *uniform_type_name(const reshadefx::type &t)
{
	using dt = reshadefx::type;
	switch (t.base)
	{
	case dt::t_bool:                      return "bool";
	case dt::t_int:
	case dt::t_min16int:                  return "int";
	case dt::t_uint:
	case dt::t_min16uint:                 return "uint";
	case dt::t_float:
	case dt::t_min16float:
	default:                              return "float";
	}
}

bool annotation_is_string(const reshadefx::annotation &ann)
{
	return ann.type.base == reshadefx::type::t_string;
}

bool constant_is_declared_as_vector(const reshadefx::type &t)
{
	const size_t rows = t.rows == 0 ? 1u : t.rows;
	const size_t cols = t.cols == 0 ? 1u : t.cols;
	return (rows * cols) > 1;
}

void write_constant_scalar(json_writer &json, reshadefx::type::datatype base, const reshadefx::constant &value, unsigned index)
{
	switch (base)
	{
	case reshadefx::type::t_bool:
		json.boolean(value.as_uint[index] != 0);
		break;
	case reshadefx::type::t_int:
	case reshadefx::type::t_min16int:
		json.integer(value.as_int[index]);
		break;
	case reshadefx::type::t_uint:
	case reshadefx::type::t_min16uint:
		json.unsigned_integer(value.as_uint[index]);
		break;
	default:
		json.real(value.as_float[index]);
		break;
	}
}

// Emits either a bare JSON number (scalar types) or a flat JSON array of
// numbers (vector/matrix types).
void write_constant_value(json_writer &json, const reshadefx::type &t, const reshadefx::constant &value)
{
	const unsigned rows = t.rows == 0 ? 1u : t.rows;
	const unsigned cols = t.cols == 0 ? 1u : t.cols;

	if (!constant_is_declared_as_vector(t))
	{
		write_constant_scalar(json, t.base, value, 0);
		return;
	}

	json.begin_array();
	bool first = true;
	for (unsigned col = 0; col < cols; ++col)
	{
		for (unsigned row = 0; row < rows; ++row)
		{
			const unsigned index = col * rows + row;
			if (index >= 16)
				continue;
			if (!first)
				json.comma();
			first = false;
			write_constant_scalar(json, t.base, value, index);
		}
	}
	json.end_array();
}

// Emits {"name": value, ...} for a list of annotations.
void write_annotations(json_writer &json, const std::vector<reshadefx::annotation> &annotations)
{
	json.begin_object();
	bool first = true;
	for (const reshadefx::annotation &ann : annotations)
	{
		if (!first)
			json.comma();
		first = false;

		json.key(ann.name);

		if (annotation_is_string(ann))
			json.string(ann.value.string_data);
		else if (ann.type.is_numeric() || ann.type.base == reshadefx::type::t_bool)
			write_constant_value(json, ann.type, ann.value);
		else
			json.string(ann.value.string_data);
	}
	json.end_object();
}

// ===========================================================================
// SPIR-V -> Metal resource mapping
// ===========================================================================

struct metal_sampler_binding
{
	std::string name;                                  // ReShadeFX sampler unique name
	std::string texture_name;                          // ReShadeFX texture unique name
	uint32_t binding = 0;                              // SPIR-V binding decoration
	int32_t texture_slot = -1;                         // Metal [[texture(n)]]
	int32_t sampler_slot = -1;                         // Metal [[sampler(n)]]
};

struct metal_shader
{
	std::string name;                                  // SPIR-V/Metal entry point (e.g. "E__PS")
	std::string msl_entry;                             // Cleansed Metal entry point (e.g. "E_PS")
	std::string stage;                                 // "vertex" | "fragment" | "compute"
	std::string msl;
	int32_t uniform_buffer_slot = -1;
	std::vector<metal_sampler_binding> samplers;
};

// Maps the SPIR-V binding decoration of a sampler back to the ReShadeFX module
// sampler, using the sampler binding list of the pass that owns the entry point
// (the SPIR-V generator rewrites bindings per entry point, so the pass table is
// the authoritative mapping).
struct sampler_binding_source
{
	uint32_t entry_point_binding = 0;
	size_t sampler_index = 0;
};

std::vector<sampler_binding_source> collect_pass_sampler_bindings(
	const reshadefx::effect_module &module, const std::string &entry_point_name)
{
	std::vector<sampler_binding_source> result;
	for (const reshadefx::technique &tech : module.techniques)
	{
		for (const reshadefx::pass &pass : tech.passes)
		{
			if (pass.vs_entry_point != entry_point_name && pass.ps_entry_point != entry_point_name &&
				pass.cs_entry_point != entry_point_name)
				continue;

			for (const reshadefx::sampler_binding &binding : pass.sampler_bindings)
			{
				sampler_binding_source source;
				source.entry_point_binding = binding.entry_point_binding;
				source.sampler_index = binding.index;
				const bool duplicate = std::any_of(result.begin(), result.end(),
					[&source](const sampler_binding_source &existing) {
						return existing.entry_point_binding == source.entry_point_binding;
					});
				if (!duplicate)
					result.push_back(source);
			}
		}
	}
	return result;
}

// Compiles a single ReShadeFX entry point to MSL.
bool compile_entry_point(
	reshadefx::codegen &codegen,
	const reshadefx::effect_module &module,
	const std::string &entry_name,
	reshadefx::shader_type stage_type,
	metal_shader &shader,
	std::string &errors)
{
	// 1) Ask ReShadeFX for the SPIR-V blob of this single entry point.
	std::string spirv_blob, assembly, assemble_errors;
	if (!codegen.assemble_code_for_entry_point(entry_name, spirv_blob, assembly, assemble_errors))
	{
		append_message(errors, "ReShadeFX: failed to assemble SPIR-V for entry point '" + entry_name + "'");
		append_message(errors, assemble_errors);
		return false;
	}

	if (spirv_blob.empty() || (spirv_blob.size() % 4) != 0)
	{
		append_message(errors, "ReShadeFX: empty or misaligned SPIR-V for entry point '" + entry_name + "'");
		return false;
	}

	std::vector<uint32_t> spirv(spirv_blob.size() / 4);
	std::memcpy(spirv.data(), spirv_blob.data(), spirv_blob.size());

	// 2) Execution model.
	spv::ExecutionModel model = spv::ExecutionModelFragment;
	switch (stage_type)
	{
	case reshadefx::shader_type::vertex:
		model = spv::ExecutionModelVertex;
		shader.stage = "vertex";
		break;
	case reshadefx::shader_type::pixel:
		model = spv::ExecutionModelFragment;
		shader.stage = "fragment";
		break;
	case reshadefx::shader_type::compute:
		// Compute shaders need a completely different Metal dispatch path; they
		// are reported (not silently dropped) so the caller can decide.
		append_message(errors, "ReShadeFX: compute shader entry point '" + entry_name +
			"' is not supported by the native ReShade Metal path yet (skipped)");
		return false;
	default:
		append_message(errors, "ReShadeFX: unsupported entry point type for '" + entry_name + "'");
		return false;
	}

	const std::vector<sampler_binding_source> pass_bindings =
		collect_pass_sampler_bindings(module, entry_name);

	try
	{
		spirv_cross::CompilerMSL compiler(std::move(spirv));
		compiler.set_entry_point(entry_name, model);

		spirv_cross::CompilerMSL::Options options;
		options.set_msl_version(2, 3);
		options.platform = spirv_cross::CompilerMSL::Options::macOS;
		// Metal NDC is +Y up, which matches ReShade FX / D3D9 clip space, so the
		// Y axis must NOT be flipped.
		options.pad_fragment_output_components = true;
		options.enable_decoration_binding = true;
		compiler.set_msl_options(options);

		spirv_cross::CompilerGLSL::Options common = compiler.get_common_options();
		common.vertex.flip_vert_y = false;
		// ReShade FX always emits D3D-style [0, 1] clip space depth, which is what
		// Metal expects, so no clip-space fixup either.
		common.vertex.fixup_clipspace = false;
		common.vertex.support_nonzero_base_instance = true;
		compiler.set_common_options(common);

		const spirv_cross::ShaderResources resources = compiler.get_shader_resources();

		const auto read_u32 = [&compiler](uint32_t id, spv::Decoration decoration) {
			return compiler.has_decoration(id, decoration) ? compiler.get_decoration(id, decoration) : 0u;
		};

		// Only resources actually referenced by this entry point may consume a
		// Metal slot. ReShadeFX emits a module-wide set of sampler variables and
		// rewrites their binding decorations per entry point; samplers this entry
		// point does not use keep stale decorations, and those can collide with
		// the rewritten ones. Filtering by the active interface keeps slot
		// assignment deterministic and collision-free.
		const std::unordered_set<spirv_cross::VariableID> active_variables =
			compiler.get_active_interface_variables();
		const auto is_active = [&active_variables](const spirv_cross::Resource &res) {
			return active_variables.count(res.id) != 0;
		};

		// One plan entry per SPIR-V resource variable.
		//   binding      original SPIR-V binding decoration (the ReShadeFX pass
		//                sampler binding index, which is what callers bind with)
		//   key          unique value installed as the new binding decoration and
		//                used as the MSL remap key (CompilerMSL looks remaps up by
		//                stage + descriptor set + binding decoration)
		//   *_slot       dense Metal slot for [[texture(n)]] / [[sampler(n)]]
		struct resource_plan
		{
			uint32_t id = 0;
			uint32_t binding = 0;
			uint32_t desc_set = 0;
			uint32_t key = 0;
			uint32_t texture_slot = 0;
			uint32_t sampler_slot = 0;
			bool has_texture = false;
			bool has_sampler = false;

			bool operator<(const resource_plan &other) const
			{
				if (binding != other.binding)
					return binding < other.binding;
				return id < other.id;
			}
		};

		// 3) Deterministic Metal slot assignment:
		//    * textures   -> texture(0..N-1) in SPIR-V binding order
		//    * samplers   -> sampler(0..M-1) in SPIR-V binding order
		//    * $Globals   -> buffer(0)
		std::vector<resource_plan> plans;

		const auto add_plan = [&](const spirv_cross::Resource &res, bool has_texture, bool has_sampler) {
			if (!is_active(res))
				return;
			resource_plan plan;
			plan.id = res.id;
			plan.binding = read_u32(res.id, spv::DecorationBinding);
			plan.desc_set = read_u32(res.id, spv::DecorationDescriptorSet);
			plan.has_texture = has_texture;
			plan.has_sampler = has_sampler;
			plans.push_back(plan);
		};

		// Combined image samplers own both a texture and a sampler slot.
		for (const spirv_cross::Resource &res : resources.sampled_images)
			add_plan(res, /*has_texture=*/true, /*has_sampler=*/true);
		for (const spirv_cross::Resource &res : resources.separate_images)
			add_plan(res, /*has_texture=*/true, /*has_sampler=*/false);
		for (const spirv_cross::Resource &res : resources.separate_samplers)
			add_plan(res, /*has_texture=*/false, /*has_sampler=*/true);

		std::sort(plans.begin(), plans.end());

		uint32_t next_texture_slot = 0;
		uint32_t next_sampler_slot = 0;
		for (size_t i = 0; i < plans.size(); ++i)
		{
			plans[i].key = static_cast<uint32_t>(i);
			if (plans[i].has_texture)
				plans[i].texture_slot = next_texture_slot++;
			if (plans[i].has_sampler)
				plans[i].sampler_slot = next_sampler_slot++;
		}

		// Install the rewrite and register the matching MSL remap.
		for (const resource_plan &plan : plans)
		{
			compiler.set_decoration(plan.id, spv::DecorationBinding, plan.key);

			spirv_cross::MSLResourceBinding rb;
			rb.stage = model;
			rb.desc_set = plan.desc_set;
			rb.binding = plan.key;
			rb.msl_texture = plan.texture_slot;
			rb.msl_sampler = plan.sampler_slot;
			compiler.add_msl_resource_binding(rb);
		}

		// $Globals uniform buffer -> buffer(0). The decoration is rewritten to
		// binding 0 as well so it matches the remap entry exactly.
		shader.uniform_buffer_slot = -1;
		for (const spirv_cross::Resource &res : resources.uniform_buffers)
		{
			if (!is_active(res))
				continue;

			compiler.set_decoration(res.id, spv::DecorationDescriptorSet, 0u);
			compiler.set_decoration(res.id, spv::DecorationBinding, 0u);

			spirv_cross::MSLResourceBinding rb;
			rb.stage = model;
			rb.desc_set = 0;
			rb.binding = 0;
			rb.msl_buffer = 0;
			compiler.add_msl_resource_binding(rb);

			shader.uniform_buffer_slot = 0;
		}

		// 4) Compile to MSL.
		shader.msl = compiler.compile();
		shader.msl_entry = compiler.get_cleansed_entry_point_name(entry_name, model);

		// 5) Read back the Metal slots the compiler actually assigned (combined
		//    image samplers expose the sampler half through the secondary query).
		for (const resource_plan &plan : plans)
		{
			const uint32_t texture_slot = compiler.get_automatic_msl_resource_binding(plan.id);
			const uint32_t sampler_slot = compiler.get_automatic_msl_resource_binding_secondary(plan.id);
			if (texture_slot == ~0u && sampler_slot == ~0u)
				continue; // resource is not referenced by the compiled entry point

			metal_sampler_binding out;
			// Report the original SPIR-V binding: that is the ReShadeFX pass sampler
			// binding index the runtime binds textures/samplers against.
			out.binding = plan.binding;
			out.texture_slot = plan.has_texture && texture_slot != ~0u
				? static_cast<int32_t>(texture_slot) : -1;
			out.sampler_slot = plan.has_sampler && sampler_slot != ~0u
				? static_cast<int32_t>(sampler_slot) : -1;

			// Map the binding back to the ReShadeFX sampler via the pass binding table.
			for (const sampler_binding_source &source : pass_bindings)
			{
				if (source.entry_point_binding != plan.binding)
					continue;
				if (source.sampler_index >= module.samplers.size())
					continue;
				const reshadefx::sampler &fx_sampler = module.samplers[source.sampler_index];
				out.name = fx_sampler.unique_name;
				out.texture_name = fx_sampler.texture_name;
				break;
			}
			if (out.name.empty() && plan.binding < module.samplers.size())
			{
				// Lenient fallback: module sampler at the same index.
				out.name = module.samplers[plan.binding].unique_name;
				out.texture_name = module.samplers[plan.binding].texture_name;
			}
			if (out.name.empty())
				out.name = format_string("binding_%u", plan.binding);

			shader.samplers.push_back(std::move(out));
		}

		std::sort(shader.samplers.begin(), shader.samplers.end(),
			[](const metal_sampler_binding &a, const metal_sampler_binding &b) {
				if (a.texture_slot != b.texture_slot)
					return a.texture_slot < b.texture_slot;
				return a.sampler_slot < b.sampler_slot;
			});

		return true;
	}
	catch (const spirv_cross::CompilerError &e)
	{
		append_message(errors, std::string("SPIRV-Cross: ") + e.what() + " (entry point '" + entry_name + "')");
		return false;
	}
	catch (const std::exception &e)
	{
		append_message(errors, "SPIRV-Cross: unexpected error for entry point '" + entry_name + "': " + e.what());
		return false;
	}
	catch (...)
	{
		append_message(errors, "SPIRV-Cross: unknown error for entry point '" + entry_name + "'");
		return false;
	}
}

// ===========================================================================
// JSON serialization of a compiled effect module
// ===========================================================================

void write_shaders(json_writer &json, const std::vector<metal_shader> &shaders)
{
	json.begin_array();
	for (size_t i = 0; i < shaders.size(); ++i)
	{
		const metal_shader &shader = shaders[i];
		if (i != 0)
			json.comma();

		json.begin_object();
		json.key("name");                json.string(shader.name);       json.comma();
		json.key("msl_entry");           json.string(shader.msl_entry);  json.comma();
		json.key("stage");               json.string(shader.stage);      json.comma();
		json.key("uniform_buffer_slot"); json.integer(shader.uniform_buffer_slot); json.comma();
		json.key("msl");                 json.string(shader.msl);        json.comma();

		json.key("samplers");
		json.begin_array();
		for (size_t j = 0; j < shader.samplers.size(); ++j)
		{
			const metal_sampler_binding &b = shader.samplers[j];
			if (j != 0)
				json.comma();
			json.begin_object();
			json.key("name");         json.string(b.name);              json.comma();
			json.key("texture_name"); json.string(b.texture_name);      json.comma();
			json.key("binding");      json.unsigned_integer(b.binding); json.comma();
			json.key("texture_slot"); json.integer(b.texture_slot);     json.comma();
			json.key("sampler_slot"); json.integer(b.sampler_slot);
			json.end_object();
		}
		json.end_array();

		json.end_object();
	}
	json.end_array();
}

void write_textures(json_writer &json, const reshadefx::effect_module &module)
{
	json.begin_array();
	for (size_t i = 0; i < module.textures.size(); ++i)
	{
		const reshadefx::texture &tex = module.textures[i];
		if (i != 0)
			json.comma();

		json.begin_object();
		json.key("unique_name");    json.string(tex.unique_name);              json.comma();
		json.key("name");           json.string(tex.name);                     json.comma();
		json.key("semantic");       json.string(tex.semantic);                 json.comma();
		json.key("width");          json.unsigned_integer(tex.width);          json.comma();
		json.key("height");         json.unsigned_integer(tex.height);         json.comma();
		json.key("depth");          json.unsigned_integer(tex.depth);          json.comma();
		json.key("levels");         json.unsigned_integer(tex.levels);         json.comma();
		json.key("type");           json.string(texture_type_name(tex.type));   json.comma();
		json.key("format");         json.string(texture_format_name(tex.format)); json.comma();
		json.key("render_target");  json.boolean(tex.render_target);           json.comma();
		json.key("storage_access"); json.boolean(tex.storage_access);          json.comma();
		json.key("annotations");    write_annotations(json, tex.annotations);
		json.end_object();
	}
	json.end_array();
}

void write_samplers(json_writer &json, const reshadefx::effect_module &module)
{
	json.begin_array();
	for (size_t i = 0; i < module.samplers.size(); ++i)
	{
		const reshadefx::sampler &smp = module.samplers[i];
		if (i != 0)
			json.comma();

		json.begin_object();
		json.key("unique_name");  json.string(smp.unique_name);                      json.comma();
		json.key("name");         json.string(smp.name);                             json.comma();
		json.key("texture_name"); json.string(smp.texture_name);                     json.comma();
		json.key("binding");      json.unsigned_integer(static_cast<unsigned long long>(i)); json.comma();
		json.key("address_u");    json.string(address_mode_name(smp.address_u));     json.comma();
		json.key("address_v");    json.string(address_mode_name(smp.address_v));     json.comma();
		json.key("address_w");    json.string(address_mode_name(smp.address_w));     json.comma();
		json.key("filter");       json.string(filter_mode_name(smp.filter));         json.comma();
		json.key("srgb_texture"); json.boolean(smp.srgb);                            json.comma();
		json.key("min_lod");      json.real(smp.min_lod);                            json.comma();
		json.key("max_lod");      json.real(smp.max_lod);                            json.comma();
		json.key("lod_bias");     json.real(smp.lod_bias);                           json.comma();
		json.key("annotations");  write_annotations(json, smp.annotations);
		json.end_object();
	}
	json.end_array();
}

// Emits the initializer as one flat JSON array of scalar numbers, in
// ReShadeFX constant order (column-major for matrices, element order for
// arrays). The number of values is rows * cols * array_length.
void write_uniform_values(json_writer &json, const reshadefx::uniform &uni)
{
	const unsigned rows = uni.type.rows == 0 ? 1u : uni.type.rows;
	const unsigned cols = uni.type.cols == 0 ? 1u : uni.type.cols;
	const size_t per_element = static_cast<size_t>(rows) * cols;
	const size_t element_count = uni.type.is_array() ? uni.type.array_length : 1u;

	const reshadefx::constant zero = {};

	json.begin_array();
	bool first = true;
	for (size_t a = 0; a < element_count; ++a)
	{
		const reshadefx::constant &value =
			!uni.has_initializer_value ? zero
			: (uni.type.is_array() && a < uni.initializer_value.array_data.size()
				? uni.initializer_value.array_data[a]
				: uni.initializer_value);

		for (size_t c = 0; c < per_element; ++c)
		{
			if (!first)
				json.comma();
			first = false;
			write_constant_scalar(json, uni.type.base, value, static_cast<unsigned>(c));
		}
	}
	json.end_array();
}

void write_uniforms(json_writer &json, const reshadefx::effect_module &module)
{
	json.begin_array();
	for (size_t i = 0; i < module.uniforms.size(); ++i)
	{
		const reshadefx::uniform &uni = module.uniforms[i];
		if (i != 0)
			json.comma();

		json.begin_object();
		json.key("name");          json.string(uni.unique_name);                                json.comma();
		json.key("type");          json.string(uniform_type_name(uni.type));                    json.comma();
		json.key("rows");          json.unsigned_integer(uni.type.rows);                        json.comma();
		json.key("cols");          json.unsigned_integer(uni.type.cols);                        json.comma();
		json.key("array_length");  json.unsigned_integer(uni.type.is_array() ? uni.type.array_length : 1u); json.comma();
		json.key("offset");        json.unsigned_integer(uni.offset);                           json.comma();
		json.key("size");          json.unsigned_integer(uni.size);                             json.comma();
		json.key("has_default");   json.boolean(uni.has_initializer_value);                     json.comma();
		json.key("default");       write_uniform_values(json, uni);                             json.comma();
		json.key("annotations");   write_annotations(json, uni.annotations);
		json.end_object();
	}
	json.end_array();
}

void write_techniques(json_writer &json, const reshadefx::effect_module &module)
{
	json.begin_array();
	for (size_t i = 0; i < module.techniques.size(); ++i)
	{
		const reshadefx::technique &tech = module.techniques[i];
		if (i != 0)
			json.comma();

		json.begin_object();
		json.key("name");        json.string(tech.name);        json.comma();
		json.key("annotations"); write_annotations(json, tech.annotations); json.comma();

		json.key("passes");
		json.begin_array();
		for (size_t p = 0; p < tech.passes.size(); ++p)
		{
			const reshadefx::pass &pass = tech.passes[p];
			if (p != 0)
				json.comma();

			json.begin_object();
			json.key("name");     json.string(pass.name);          json.comma();
			json.key("vs_entry"); json.string(pass.vs_entry_point); json.comma();
			json.key("ps_entry"); json.string(pass.ps_entry_point); json.comma();
			json.key("cs_entry"); json.string(pass.cs_entry_point); json.comma();

			json.key("render_targets");
			json.begin_array();
			bool first_target = true;
			for (const std::string &target : pass.render_target_names)
			{
				if (target.empty())
					continue;
				if (!first_target)
					json.comma();
				first_target = false;
				json.string(target);
			}
			json.end_array();
			json.comma();

			json.key("clear_render_targets"); json.boolean(pass.clear_render_targets); json.comma();
			json.key("generate_mipmaps");     json.boolean(pass.generate_mipmaps);     json.comma();
			json.key("srgb_write_enable");    json.boolean(pass.srgb_write_enable);    json.comma();
			json.key("primitive_topology");   json.string(primitive_topology_name(pass.topology)); json.comma();
			json.key("num_vertices");         json.unsigned_integer(pass.num_vertices);   json.comma();
			json.key("viewport_width");       json.unsigned_integer(pass.viewport_width); json.comma();
			json.key("viewport_height");      json.unsigned_integer(pass.viewport_height); json.comma();
			json.key("viewport_dispatch_z");  json.unsigned_integer(pass.viewport_dispatch_z); json.comma();

			json.key("blend_enable");
			json.begin_array();
			for (size_t k = 0; k < 8; ++k)
			{
				if (k != 0)
					json.comma();
				json.boolean(pass.blend_enable[k]);
			}
			json.end_array();
			json.comma();

			const auto write_blend_ops = [&json](const char *name, const reshadefx::blend_op *values) {
				json.key(name);
				json.begin_array();
				for (size_t k = 0; k < 8; ++k)
				{
					if (k != 0)
						json.comma();
					json.string(blend_op_name(values[k]));
				}
				json.end_array();
				json.comma();
			};
			const auto write_blend_factors = [&json](const char *name, const reshadefx::blend_factor *values) {
				json.key(name);
				json.begin_array();
				for (size_t k = 0; k < 8; ++k)
				{
					if (k != 0)
						json.comma();
					json.string(blend_factor_name(values[k]));
				}
				json.end_array();
				json.comma();
			};

			write_blend_ops("blend_op", pass.color_blend_op);
			write_blend_ops("blend_op_alpha", pass.alpha_blend_op);
			write_blend_factors("src_blend", pass.source_color_blend_factor);
			write_blend_factors("dest_blend", pass.dest_color_blend_factor);
			write_blend_factors("src_blend_alpha", pass.source_alpha_blend_factor);
			write_blend_factors("dest_blend_alpha", pass.dest_alpha_blend_factor);

			json.key("render_target_write_mask");
			json.begin_array();
			for (size_t k = 0; k < 8; ++k)
			{
				if (k != 0)
					json.comma();
				json.unsigned_integer(pass.render_target_write_mask[k]);
			}
			json.end_array();
			json.comma();

			json.key("stencil_enable");          json.boolean(pass.stencil_enable);            json.comma();
			json.key("stencil_read_mask");       json.unsigned_integer(pass.stencil_read_mask); json.comma();
			json.key("stencil_write_mask");      json.unsigned_integer(pass.stencil_write_mask); json.comma();
			json.key("stencil_reference_value"); json.unsigned_integer(pass.stencil_reference_value);
			json.end_object();
		}
		json.end_array();

		json.end_object();
	}
	json.end_array();
}

void write_module_json(
	json_writer &json,
	const reshadefx::effect_module &module,
	const std::vector<metal_shader> &shaders)
{
	json.begin_object();

	json.key("total_uniform_size"); json.unsigned_integer(module.total_uniform_size); json.comma();
	json.key("entry_point_count");  json.unsigned_integer(static_cast<unsigned long long>(module.entry_points.size())); json.comma();
	json.key("shaders");     write_shaders(json, shaders);    json.comma();
	json.key("textures");    write_textures(json, module);    json.comma();
	json.key("samplers");    write_samplers(json, module);    json.comma();
	json.key("uniforms");    write_uniforms(json, module);    json.comma();
	json.key("techniques");  write_techniques(json, module);

	json.end_object();
}

// ===========================================================================
// Result allocation helpers
// ===========================================================================

char *duplicate_string(const std::string &s)
{
	char *const buffer = static_cast<char *>(std::malloc(s.size() + 1));
	if (buffer == nullptr)
		return nullptr;
	if (!s.empty())
		std::memcpy(buffer, s.data(), s.size());
	buffer[s.size()] = '\0';
	return buffer;
}

FNVReShadeCompileResult *make_result(bool ok, const std::string &json, const std::string &errors)
{
	FNVReShadeCompileResult *const result =
		static_cast<FNVReShadeCompileResult *>(std::calloc(1, sizeof(FNVReShadeCompileResult)));
	if (result == nullptr)
		return nullptr;

	result->ok = ok ? 1 : 0;
	result->errors = duplicate_string(errors);
	if (result->errors == nullptr)
	{
		std::free(result);
		return nullptr;
	}

	result->json = json.empty() ? nullptr : duplicate_string(json);
	if (!json.empty() && result->json == nullptr)
	{
		std::free(result->errors);
		std::free(result);
		return nullptr;
	}

	return result;
}

FNVReShadeCompileResult *failure_result(const std::string &errors)
{
	return make_result(false, std::string(), errors);
}

} // namespace

// ===========================================================================
// Public C ABI
// ===========================================================================

FNV_RESHADE_EXPORT int fnv_reshade_bridge_version(void)
{
	// ABI v3: adds the Depth tab and depth callbacks to the overlay
	// (FNVReShadeOverlayDepthInfo, on_set_depth_*). ABI v2 added the overlay
	// (fnv_reshade_overlay_* in macos/FNVReShadeBridge.h).
	return 3;
}

FNV_RESHADE_EXPORT FNVReShadeCompileResult *fnv_reshade_compile_fx(
	const char *fx_path,
	const char *const *include_dirs, int include_dir_count,
	const char *const *macro_names, const char *const *macro_values, int macro_count)
{
	std::string errors;

	if (fx_path == nullptr || fx_path[0] == '\0')
		return failure_result("fnv_reshade_compile_fx: fx_path is null or empty");

	try
	{
		namespace fs = std::filesystem;

		const fs::path fx_file = fs::u8path(fx_path);

		std::error_code exists_ec;
		if (!fs::exists(fx_file, exists_ec) || !fs::is_regular_file(fx_file, exists_ec))
			return failure_result("ReShadeFX: could not open effect file '" + fx_file.u8string() + "'");

		// --- Preprocessor -----------------------------------------------------
		reshadefx::preprocessor preprocessor;

		// Caller-provided macros are registered first, so the ReShade default
		// macros below never override an explicit caller override (the
		// preprocessor keeps the first definition of a name).
		if (macro_count > 0 && macro_names != nullptr && macro_values != nullptr)
		{
			for (int i = 0; i < macro_count; ++i)
			{
				if (macro_names[i] == nullptr || macro_names[i][0] == '\0')
					continue;
				const char *const value = macro_values[i] != nullptr ? macro_values[i] : "1";
				preprocessor.add_macro_definition(macro_names[i], value);
			}
		}

		const auto define_default = [&preprocessor](const char *name, const char *value) {
			// add_macro_definition() keeps an existing definition, so this is a
			// "define if not already defined by the caller" helper.
			preprocessor.add_macro_definition(name, value);
		};
		define_default("__RESHADE__", "60800");
		define_default("__RESHADE_VERSION_MAJOR__", "6");
		define_default("__RESHADE_VERSION_MINOR__", "8");
		define_default("__RESHADE_VERSION_REVISION__", "0");
		define_default("__RESHADE_PERFORMANCE_MODE__", "0");
		// __RENDERER__ 0x20000 selects ReShade's Vulkan-style (SPIR-V) semantics.
		define_default("__RENDERER__", "0x20000");
		define_default("__VULKAN__", "1");
		define_default("BUFFER_WIDTH", "1920");
		define_default("BUFFER_HEIGHT", "1080");
		define_default("BUFFER_RCP_WIDTH", "(1.0 / 1920.0)");
		define_default("BUFFER_RCP_HEIGHT", "(1.0 / 1080.0)");
		define_default("BUFFER_COLOR_BIT_DEPTH", "8");
		define_default("BUFFER_COLOR_SPACE", "1");

		// Include search paths: caller directories first, then the directory of
		// the effect file (so sibling .fxh files resolve relative to the FX).
		if (include_dir_count > 0 && include_dirs != nullptr)
		{
			for (int i = 0; i < include_dir_count; ++i)
			{
				if (include_dirs[i] == nullptr || include_dirs[i][0] == '\0')
					continue;
				std::error_code ec;
				const fs::path dir = fs::u8path(include_dirs[i]);
				if (fs::is_directory(dir, ec))
					preprocessor.add_include_path(dir);
			}
		}
		{
			std::error_code ec;
			const fs::path parent = fx_file.parent_path();
			if (!parent.empty() && fs::is_directory(parent, ec))
				preprocessor.add_include_path(parent);
		}

		const bool preprocessed = preprocessor.append_file(fx_file);
		append_message(errors, preprocessor.errors());

		if (!preprocessed || preprocessor.output().empty())
		{
			if (errors.empty())
				errors = "ReShadeFX: preprocessing produced no output";
			return failure_result(errors);
		}

		// --- Parser + SPIR-V codegen -----------------------------------------
		std::unique_ptr<reshadefx::codegen> codegen(
			reshadefx::create_codegen_spirv(
				/*vulkan_semantics=*/true,
				/*debug_info=*/false,
				/*uniforms_to_spec_constants=*/false,
				/*enable_16bit_types=*/false,
				/*flip_vert_y=*/false));

		if (codegen == nullptr)
		{
			append_message(errors, "ReShadeFX: failed to create the SPIR-V code generator");
			return failure_result(errors);
		}

		reshadefx::parser parser;
		std::string preprocessed_source = preprocessor.output();
		const bool parsed = parser.parse(std::move(preprocessed_source), codegen.get());
		append_message(errors, parser.errors());

		if (!parsed)
		{
			if (errors.empty())
				errors = "ReShadeFX: parsing failed";
			return failure_result(errors);
		}

		const reshadefx::effect_module &module = codegen->module();

		// --- SPIR-V -> MSL ----------------------------------------------------
		std::vector<metal_shader> shaders;
		shaders.reserve(module.entry_points.size());

		for (const std::pair<std::string, reshadefx::shader_type> &entry : module.entry_points)
		{
			metal_shader shader;
			shader.name = entry.first;
			if (!compile_entry_point(*codegen, module, entry.first, entry.second, shader, errors))
				continue;
			shaders.push_back(std::move(shader));
		}

		json_writer json;
		write_module_json(json, module, shaders);

		FNVReShadeCompileResult *const result = make_result(true, json.str(), errors);
		if (result == nullptr)
			return failure_result("fnv_reshade_compile_fx: out of memory");
		return result;
	}
	catch (const std::exception &e)
	{
		append_message(errors, std::string("fnv_reshade_compile_fx: unexpected exception: ") + e.what());
		return failure_result(errors);
	}
	catch (...)
	{
		append_message(errors, "fnv_reshade_compile_fx: unknown exception");
		return failure_result(errors);
	}
}

FNV_RESHADE_EXPORT void fnv_reshade_free_result(FNVReShadeCompileResult *res)
{
	if (res == nullptr)
		return;
	std::free(res->json);
	std::free(res->errors);
	std::free(res);
}
