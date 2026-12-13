shader_type spatial;
// See-through twin of tower.gdshader, swapped in by WorldView when a block hides units (#33).
render_mode cull_back, depth_draw_opaque;
#define FADE
#include "res://render/shaders/tower.gdshaderinc"
