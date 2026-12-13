shader_type spatial;
// See-through twin of kit_night.gdshader, swapped in by WorldView when a block hides units (#16, #33).
render_mode cull_back, depth_draw_opaque;
#define FADE
#include "res://render/kit/kit_night.gdshaderinc"
