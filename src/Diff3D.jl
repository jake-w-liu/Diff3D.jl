"""
    Diff3D

A differentiable three-dimensional graphics engine in Julia, mirroring the
three.js API with native automatic differentiation support.

Core subsystems:
- Math types (Vec2, Vec3, Vec4, Mat3, Mat4, Quaternion, Euler, Color3)
- Scene graph (Object3D, Scene, Group, Mesh)
- Geometries (Box, Sphere, Cylinder, Cone, Torus, Plane, ...)
- Materials (Basic, Lambert, Phong, Standard/PBR, Normal)
- Lights (Ambient, Directional, Point, Spot, Hemisphere)
- Cameras (Perspective, Orthographic)
- CPU rasterizer (z-buffer)
- Differentiable soft rasterizer (ForwardDiff compatible)
- Image loss functions (MSE, SSIM, Silhouette IoU)
- Inverse rendering optimizer (gradient descent, Adam)
"""
module Diff3D

using LinearAlgebra: norm as la_norm, dot as la_dot, cross as la_cross,
                     pinv as la_pinv
using Printf
using ForwardDiff
using PrecompileTools: @setup_workload, @compile_workload

# ========================== Math ==========================
include("math.jl")

# ========================== Scene Graph ==========================
include("scene_graph.jl")

# ========================== Cameras ==========================
include("cameras.jl")

# ========================== Geometries ==========================
include("geometries.jl")
include("geometries_extra.jl")
include("teapot_geometry.jl")
include("csg.jl")

# ========================== Materials ==========================
include("materials.jl")

# ========================== Textures ==========================
include("textures.jl")

# ========================== Lights ==========================
include("lights.jl")
include("math_extra.jl")

# ========================== Shading ==========================
include("shading.jl")

# ========================== CPU Rasterizer ==========================
include("dispatch.jl")
include("rasterizer.jl")

# ========================== Objects (instancing, sprites, skinning) ==========================
include("objects.jl")

# ========================== Raycaster ==========================
include("raycaster.jl")

# ========================== Shadow mapping ==========================
include("shadows.jl")

# ========================== Renderer extras ==========================
include("renderer_extra.jl")

# ========================== Controls / Animation / Helpers ==========================
include("controls.jl")

# ========================== Benchmark / scaling ==========================
include("benchmark.jl")

# ========================== Soft Rasterizer ==========================
include("soft_rasterizer.jl")

# ========================== Losses ==========================
include("losses.jl")

# ========================== Inverse Rendering ==========================
include("inverse.jl")
include("reverse_ad.jl")
include("differentiable.jl")

# ========================== I/O ==========================
include("io.jl")
include("web_export.jl")

# ========================== Loaders ==========================
include("loaders.jl")
include("jpeg.jl")
include("zstd.jl")
include("draco.jl")
include("basis_universal.jl")
include("loaders_extra.jl")
include("loaders_formats.jl")
include("loaders_mesh_formats.jl")
include("loaders_image_formats.jl")
include("loaders_scene_formats.jl")
include("loaders_fbx.jl")
include("loaders_usd.jl")
include("loaders_ldraw.jl")
include("loaders_vrml.jl")

# ========================== Utilities and modifiers ==========================
include("core_extra.jl")
include("utils_extra.jl")
include("modifiers.jl")

# ========================== API documentation ==========================
include("docs.jl")

# ========================== Precompile workload ==========================
include("precompile.jl")

# ========================== Exports ==========================
export
    # Math
    Vec2, Vec3, Vec4, Color3, Mat3, Mat4, Quaternion, Euler,
    dot, cross, norm, normalize, lerp, distance,
    mat4_get, mat4_multiply, mat4_transform_vec4, mat4_transform_point,
    mat4_transform_direction,
    mat4_translation, mat4_scaling, mat4_rotation_x, mat4_rotation_y, mat4_rotation_z,
    mat4_look_at, mat4_perspective, mat4_orthographic,
    mat4_inverse, mat4_transpose,
    mat4_compose, mat4_decompose, mat4_determinant,
    quat_from_euler, quat_to_mat4, quat_multiply, quat_normalize,
    quat_slerp, quat_from_unit_vectors, quat_dot, quat_from_rotation_matrix,
    quat_from_axis_angle, quat_conjugate, quat_invert, quat_angle_to,
    quat_rotate_towards, quat_rotate_vector,
    euler_from_rotation_matrix, euler_from_quaternion,
    Box3, BoundingSphere, Ray, Plane, box3_expand_by_point,
    box3_is_empty, box3_center, box3_size, box3_union, box3_intersect,
    box3_contains_point, box3_intersects_box, box3_apply_matrix4,
    plane_distance_to_point, clamp_color,
    Triangle, triangle_normal, triangle_area, triangle_centroid,
    triangle_barycentric, triangle_contains_point,
    Line3, line3_delta, line3_length, line3_center, line3_at,
    line3_closest_point, line3_closest_point_parameter,
    Spherical, spherical_to_cartesian, cartesian_to_spherical,
    Cylindrical, cylindrical_to_cartesian, cartesian_to_cylindrical,
    interpolate_linear,
    Frustum, frustum_from_matrix, frustum_contains_point,
    frustum_intersects_sphere, frustum_intersects_box,

    # Scene graph
    AbstractObject3D, Object3D, Scene, Group, Mesh, LineObject, PointsObject,
    AbstractFog, Fog, FogExp2,
    add!, remove!, traverse, collect_meshes,
    get_position, get_rotation, get_scale, get_children, get_parent,
    is_visible, compute_local_matrix, compute_world_matrix,
    compute_world_matrices,

    # Objects (§2 breadth)
    InstancedMesh, instanced_count, set_instance_matrix!, get_instance_matrix,
    set_instance_color!, get_instance_color,
    collect_instanced,
    LineSegments, LineLoop, Sprite, sprite_world_matrix,
    LOD, add_lod_level!, lod_select, lod_update!,
    Bone, Skeleton, calculate_inverses!, skeleton_matrices, SkinnedMesh,
    bind_skeleton!, apply_skinning,
    Layers, layers_set!, layers_enable!, layers_disable!, layers_toggle!,
    layers_enable_all!, layers_disable_all!, layers_test,

    # Raycaster
    Raycaster, Intersection, ray_triangle_intersect, set_from_camera!, raycast,

    # Cameras
    AbstractCamera, PerspectiveCamera, OrthographicCamera,
    StereoCamera, stereo_update!, CubeCamera, ArrayCamera,
    projection_matrix, view_matrix,
    view_matrix_from_params, projection_matrix_from_params,

    # Geometries
    BufferAttribute, BufferGeometry,
    BoxGeometry, SphereGeometry, PlaneGeometry, CylinderGeometry,
    ConeGeometry, TorusGeometry, TorusKnotGeometry, RingGeometry,
    CircleGeometry, IcosahedronGeometry,
    PolyhedronGeometry, OctahedronGeometry, TetrahedronGeometry, DodecahedronGeometry,
    ConvexGeometry, LatheGeometry, TubeGeometry, ShapeGeometry, ExtrudeGeometry, TextGeometry,
    CatmullRomCurve, catmull_rom_point, catmull_rom_points, CatmullRomCurveGeometry,
    NURBSCurve, NURBSSurface, NURBSVolume, nurbs_point,
    NURBSCurveGeometry, NURBSSurfaceGeometry, ParametricGeometry,
    TeapotGeometry,
    CapsuleGeometry,
    wireframe_geometry, edges_geometry,
    get_vertex, get_normal, get_face, compute_face_normal,
    count_triangles, merge_geometries, merge_vertices,
    set_attribute!, get_attribute, has_attribute,
    compute_line_distances!,
    compute_bounding_box, compute_bounding_sphere,
    csg_union, csg_subtract, csg_intersect, csg_evaluate, transform_geometry,

    # Materials
    AbstractMaterial,
    MeshBasicMaterial, MeshLambertMaterial, MeshPhongMaterial,
    MeshStandardMaterial, MeshNormalMaterial,
    MeshPhysicalMaterial, MeshToonMaterial, MeshMatcapMaterial, MeshDepthMaterial,
    SpriteMaterial,
    LineBasicMaterial, LineDashedMaterial, PointsMaterial, ShaderMaterial,
    material_opacity, material_transparent, is_transparent_material,
    material_depth_test, material_depth_write, material_alpha_test, material_wireframe,

    # Lights
    AbstractLight, AmbientLight, DirectionalLight, PointLight,
    SpotLight, HemisphereLight, RectAreaLight, LightProbe, collect_lights,
    ShadowMap, compute_shadow_map, shadow_visibility,

    # Shading
    shade_lambert, shade_phong, shade_pbr,
    shade_mesh_faces, shade_face, light_contribution,

    # Rasterizer
    RenderTarget, clear!, render!, render_to_rgb8, edge_function,
    material_side, render_tiled!,
    RenderCache, render_pooled!, render_msaa!,
    tone_map_reinhard, tone_map_aces, srgb_encode, linear_to_srgb, srgb_to_linear,
    downsample, render_aa,
    render_lines!, render_points!,
    EffectComposer, add_pass!, compose, tone_map, output_pass,
    grayscale_pass, reinhard_pass, aces_pass, srgb_pass,
    BenchResult, benchmark_render, build_instanced_scene, scene_triangle_count,

    # Soft rasterizer
    SoftRasterizerConfig, SoftRenderWorkspace, SoftRenderSceneWorkspace,
    soft_render, soft_render_scene,
    differentiable_render,
    sigmoid_approx, signed_distance_to_triangle,
    point_line_distance, point_segment_distance,

    # Losses
    loss_mse, loss_l1, loss_ssim, loss_silhouette_iou,

    # Controls / Animation / Helpers
    OrbitControls, MapControls, orbit_set!, orbit_save_state!, orbit_reset!,
    orbit_rotate!, orbit_zoom!, orbit_pan!,
    TrackballControls, trackball_save_state!, trackball_reset!,
    trackball_rotate!, trackball_zoom!, trackball_pan!,
    FlyControls, fly_translate!, fly_rotate!,
    PointerLockControls, pointerlock_lock!, pointerlock_unlock!, pointerlock_move!,
    DragControls, drag_start!, drag_pick_start!, drag_move!, drag_end!,
    TransformControls, transform_attach!, transform_detach!, transform_set_mode!,
    transform_set_space!, transform_set_enabled!, transform_set_axis!,
    transform_set_translation_snap!, transform_set_rotation_snap!,
    transform_set_scale_snap!, transform_apply!,
    Clock, clock_elapsed, clock_delta!,
    KeyframeTrack, NumberKeyframeTrack, MorphWeightsKeyframeTrack, AnimationClip, AnimationMixer, mixer_set_time!, mixer_update!,
    CubicSplineKeyframeTrack, CubicSplineQuaternionKeyframeTrack,
    CubicSplineMorphWeightsKeyframeTrack,
    AxesHelper, GridHelper, BoxHelper, Box3Helper, ArrowHelper, CameraHelper,
    DirectionalLightHelper, PointLightHelper,

    # Inverse rendering
    inverse_render_optimize, inverse_render_adam, numerical_gradient,
    vertex_render_fn, color_render_fn, optimize_vertices, optimize_face_colors,
    ADVar, reverse_gradient, reverse_value_gradient,

    # Textures
    Texture, DataTexture, CanvasTexture, DepthTexture, CubeTexture,
    sample_texture, sample_texture_lod, sample_cube, sample_cube_lod,
    equirectangular_to_cubemap, generate_mipmaps!,
    PMREM, generate_pmrem, sample_pmrem,
    checker_texture, grid_texture, texture_transform_uv, texture_update_matrix!,

    # I/O
    save_ppm, save_ppm_binary, render_target_to_image, test_pattern,
    save_png, save_png_rgba, save_png16, save_pdf, image_to_uint8,
    WebGLExportCase, save_webgl_html,

    # Loaders
    compute_vertex_normals!, compute_tangents!, save_stl_binary, save_stl_ascii,
    save_obj, save_ply, load_stl, load_obj,
    inflate, zlib_inflate, load_png, load_jpeg, load_ktx2, load_image,
    load_rgbe, load_hdr, TextureLoader, RGBELoader, load_exr, EXRLoader,
    AudioBufferData, audio_duration, load_wav, load_audio, AudioLoader,
    FontCommand, FontGlyph, FontData, load_font, FontLoader,
    font_glyph_shapes, font_text_shapes, font_kerning,
    SVGStyle, SVGPath, SVGDocument, load_svg, SVGLoader, svg_shapes,
    svg_geometry, points_to_stroke_geometry,
    svg_meshes, svg_strokes, svg_stroke_meshes,
    load_mtl, load_obj_groups, base64_decode, load_gltf,
    GLTFAsset, load_gltf_asset, parse_xyz, load_xyz,

    # Audit round-2 feature additions (2026-05-29)
    orbit_update!, AbstractKeyframeTrack, QuaternionKeyframeTrack, sample_track,
    interpolate_catmull_rom,
    SpotLightHelper, HemisphereLightHelper, SkeletonHelper, PlaneHelper, PolarGridHelper,
    object_layers,
    sample_texture_linear, sample_texture_auto,
    add_group!, get_groups, clear_groups!, set_draw_range!, get_draw_range,
    clear_draw_range!, apply_morph_targets,
    apply_morph_normals, apply_morph_tangents,
    render_sprites!,

    # Audit round-2 SCOPED feature completions (2026-05-29)
    IESProfile, parse_ies, ies_candela, ies_intensity,
    sample_texture_aniso,
    bloom_pass, fxaa_pass, outline_pass, ssao_pass, bokeh_pass,
    load_glb, load_glb_asset, load_ply

# ========================== Exports added in 1.2 ==========================
export
    # Lights
    light_probe_from_cube_texture,

    # Geometry
    apply_matrix4!, apply_quaternion!, rotate_geometry_x!, rotate_geometry_y!,
    rotate_geometry_z!, translate_geometry!, scale_geometry!, look_at_geometry!,
    center_geometry!, to_non_indexed, normalize_normals!, set_from_points!,
    delete_attribute!, estimate_bytes_used, merge_groups!, to_triangles_draw_mode!,
    to_creased_normals, ParametricFunctions, RoundedBoxGeometry, BoxLineGeometry,
    DecalGeometry, Curve, LineCurve, LineCurve3, QuadraticBezierCurve,
    QuadraticBezierCurve3, CubicBezierCurve, CubicBezierCurve3, EllipseCurve,
    ArcCurve, SplineCurve, CurvePath, Path, Shape, ShapePath, get_point,
    get_point_at, get_points, get_spaced_points, get_length, get_lengths,
    get_u_to_t_mapping, get_tangent, get_tangent_at, compute_frenet_frames,
    close_path!, move_to!, line_to!, quadratic_curve_to!, bezier_curve_to!,
    spline_thru!, arc!, absarc!, ellipse!, absellipse!, get_points_holes,
    extract_points, to_shapes,

    # Cameras
    CameraView, set_view_offset!, clear_view_offset!, get_film_width,
    get_film_height, get_focal_length, set_focal_length!, get_effective_fov,
    get_view_bounds, get_view_size, vec3_project, vec3_unproject,

    # Scene graph
    look_at!, rotate_on_axis!, rotate_on_world_axis!, rotate_x!, rotate_y!,
    rotate_z!, translate_on_axis!, translate_x!, translate_y!, translate_z!,
    local_to_world, world_to_local, get_world_position, get_world_quaternion,
    get_world_scale, get_world_direction, traverse_visible, traverse_ancestors,
    get_object_by_property, get_object_by_name, get_object_by_id, attach!,
    remove_from_parent!, clear_children!,

    # Math
    vec3_distance_squared, vec3_manhattan_distance, vec3_angle_to,
    vec3_project_on_vector, vec3_project_on_plane, vec3_reflect, vec3_clamp_length,
    vec3_apply_axis_angle, vec3_apply_euler, vec3_min, vec3_max, vec3_clamp,
    mat4_max_scale_on_axis, mat4_get_position, mat4_get_scale, mat4_get_column,
    mat4_set_position, mat4_make_basis, mat4_extract_basis, mat4_extract_rotation,
    mat4_make_rotation_axis, mat4_make_shear, mat3_from_mat4, mat3_determinant,
    mat3_transpose, mat3_inverse, mat3_normal_matrix, mat3_set_uv_transform,
    mat3_transform_vec3, sphere_is_empty, sphere_contains_point,
    sphere_distance_to_point, sphere_intersects_sphere, sphere_intersects_plane,
    sphere_intersects_box, sphere_clamp_point, sphere_bounding_box,
    sphere_apply_matrix4, sphere_expand_by_point, sphere_union, box3_clamp_point,
    box3_distance_to_point, box3_bounding_sphere, box3_intersects_sphere,
    box3_intersects_plane, plane_from_normal_and_coplanar_point,
    plane_from_coplanar_points, plane_normalize, plane_project_point,
    plane_coplanar_point, plane_intersect_line, plane_intersects_line,
    plane_intersects_box, plane_intersects_sphere, plane_apply_matrix4, ray_at,
    ray_closest_point_to_point, ray_distance_sq_to_point, ray_distance_to_point,
    ray_distance_sq_to_segment, ray_intersect_sphere, ray_intersects_sphere,
    ray_distance_to_plane, ray_intersect_plane, ray_intersects_plane,
    ray_intersect_box, ray_intersects_box, ray_apply_matrix4, triangle_plane,
    triangle_is_front_facing, triangle_closest_point_to_point, map_linear,
    inverse_lerp, damp, pingpong, smoothstep, smootherstep,

    # Controls / Animation
    clock_start!, clock_stop!, FrameTimer, timer_update!, timer_reset!, timer_delta,
    timer_elapsed, mixer_reset!, mixer_stop!, mixer_play!, mixer_is_running,
    mixer_is_scheduled, mixer_set_loop!, track_shift!, track_scale!, track_trim,
    track_optimize, track_validate, clip_reset_duration, clip_trim, clip_optimize,
    clip_validate, clip_find_by_name, clip_subclip, clip_from_morph_target_sequence,
    clips_from_morph_target_sequences,

    # Loaders
    load_obj_scene, save_gltf

# ========================== Exports added in 2.1 ==========================
export
    # Controls and helpers
    FirstPersonControls, first_person_look_at!, first_person_key_down!,
    first_person_key_up!, first_person_pointer_down!, first_person_pointer_move!,
    first_person_pointer_up!, first_person_update!, FlyMoveState, fly_key_down!,
    fly_key_up!, fly_pointer_down!, fly_pointer_move!, fly_pointer_up!,
    fly_pointer_cancel!, fly_update!, orbit_polar_angle, orbit_azimuthal_angle,
    orbit_distance, orbit_pointer_down!, orbit_pointer_move!, orbit_pointer_up!,
    orbit_wheel!, orbit_key_down!, orbit_key_up!, trackball_pointer_down!,
    trackball_pointer_move!, trackball_pointer_up!, trackball_pointer_cancel!,
    trackball_wheel!, trackball_key_down!, trackball_key_up!, trackball_update!,
    drag_pointer_down!, drag_pointer_move!, drag_pointer_up!, VertexNormalsHelper,
    VertexTangentsHelper, RectAreaLightHelper, ArcballControls, ArcballState,
    arcball_pointer_down!, arcball_pointer_move!, arcball_pointer_up!,
    arcball_pointer_cancel!, arcball_wheel!, arcball_animation_frame!,
    arcball_update!, arcball_set_mouse_action!, arcball_unset_mouse_action!,
    arcball_save_state!, arcball_reset!, arcball_copy_state, arcball_paste_state!,
    arcball_set_camera!, arcball_set_tb_radius!, arcball_set_gizmos_visible!,
    arcball_activate_gizmos!, arcball_dispose_grid!, arcball_resize!,

    # Animation mixing
    AnimationActionMixer, AnimationAction, clip_make_additive, mixer_clip_action,
    mixer_existing_action, mixer_stop_all_action!, action_play!, action_stop!,
    action_reset!, action_is_running, action_is_scheduled, action_start_at!,
    action_set_loop!, action_set_effective_weight!, action_effective_weight,
    action_set_effective_time_scale!, action_effective_time_scale,
    action_set_duration!, action_sync_with!, action_fade_in!, action_fade_out!,
    action_stop_fading!, action_cross_fade_from!, action_cross_fade_to!,
    action_warp!, action_stop_warping!, action_halt!, BooleanKeyframeTrack,
    StringKeyframeTrack, AbstractInterpolant, DiscreteInterpolant,
    LinearInterpolant, CubicInterpolant, QuaternionLinearInterpolant,
    BezierInterpolant, interpolant_evaluate, track_create_interpolant,
    parse_track_name, sanitize_node_name, find_node,

    # Loaders and exporters
    save_glb, load_tga, TGALoader, load_pcd, load_dds, DDSLoader, parse_vtk,
    load_vtk, VTKLoader, parse_3mf, load_3mf, ThreeMFLoader, parse_collada,
    load_collada, ColladaAsset, ColladaLoader, parse_bvh, load_bvh, BVHLoader,
    parse_3ds, load_3ds, TDSLoader, parse_md2, load_md2, MD2Loader, parse_mdd,
    load_mdd, MDDLoader, parse_pdb, load_pdb, PDBLoader, parse_vox, load_vox,
    VOXLoader, VOXMesh, vox_volume, parse_amf, load_amf, AMFLoader, parse_gcode,
    load_gcode, GCodeLoader, load_tiff, TIFFLoader, load_cube_texture,
    load_hdr_cube_texture, load_ultrahdr, UltraHDRLoader,
    meshopt_decode_vertex_buffer, meshopt_decode_index_buffer,
    meshopt_decode_index_sequence, meshopt_decode_gltf_buffer, load_ktx, KTXLoader,
    ColladaJoint, ColladaKinematics, collada_joint_value, collada_set_joint_value!,
    parse_kmz, load_kmz, KMZLoader, parse_lwo, load_lwo, LWOLoader, LWOAsset,
    parse_fbx, load_fbx, FBXLoader, FBXAsset, parse_usd, load_usd, USDLoader,
    USDZLoader, USDAsset, save_usdz, MissingTexture,

    # Scene graph, color and math
    clone, color_from_hex, color_hex, color_hex_string, color_from_hsl, color_hsl,
    color_offset_hsl, color_lerp, color_lerp_hsl, color_equals, color_from_style,
    color_from_name, color_style, color_convert_srgb_to_linear,
    color_convert_linear_to_srgb, euclidean_modulo, deg_to_rad, rad_to_deg,
    rand_int, rand_float, rand_float_spread, seeded_random, generate_uuid,
    is_power_of_two, ceil_power_of_two, floor_power_of_two, box3_from_points,
    box3_from_array, box3_from_buffer_attribute, box3_from_center_and_size,
    box3_expand_by_vector, box3_expand_by_scalar, box3_translate, box3_equals,
    box3_contains_box, box3_get_parameter, box3_intersects_triangle,
    box3_from_object, box3_expand_by_object, triangle_intersects_box,
    triangle_interpolation, frustum_intersects_object, frustum_intersects_sprite,
    mat4_rotation_from_euler, mat4_rotation_from_quaternion, mat4_scale,
    mat4_premultiply, quat_random, quat_from_proper_euler, normalize_component,
    denormalize_component, object_uuid, object_user_data, object_animations,
    get_objects_by_property,

    # Geometry and fonts
    earcut_triangulate, load_ttf, TTFLoader, compute_morphed_attributes,

    # Materials and rendering
    MaterialBlending, material_blending, MaterialState, material_state,

    # Animation events, collision and noise
    mixer_add_event_listener!, mixer_remove_event_listener!,
    mixer_has_event_listener, mixer_uncache_clip!, mixer_uncache_root!,
    mixer_uncache_action!, mixer_root, action_root, mixer_stats, Capsule,
    capsule_center, capsule_translate, capsule_intersects_box, Octree,
    octree_add_triangle!, octree_calc_box!, octree_split!, octree_build!,
    octree_clear!, octree_from_graph_node, octree_ray_triangles,
    octree_sphere_triangles, octree_box_triangles, octree_capsule_triangles,
    octree_triangle_capsule_intersect, octree_triangle_sphere_intersect,
    octree_triangle_box_intersect, octree_box_intersect, octree_sphere_intersect,
    octree_capsule_intersect, octree_ray_intersect, OctreeHelper, LightProbeHelper,
    light_probe_helper_update!, OBB, obb_from_box3, obb_size, obb_clamp_point,
    obb_contains_point, obb_intersects_box3, obb_intersects_sphere,
    obb_intersects_obb, obb_intersects_plane, obb_intersect_ray, obb_intersects_ray,
    obb_apply_matrix4, improved_noise,

    # Codecs
    zstd_decompress, save_exr,

    # Math parity
    Box2, box2_center, box2_clamp_point, box2_contains_box, box2_contains_point,
    box2_distance_to_point, box2_equals, box2_expand_by_point,
    box2_expand_by_scalar, box2_expand_by_vector, box2_from_center_and_size,
    box2_from_points, box2_get_parameter, box2_intersect, box2_intersects_box,
    box2_is_empty, box2_size, box2_translate, box2_union, box3_from_json,
    box3_to_json, color_add_scalar, color_apply_matrix3, color_convert,
    color_from_array, color_from_buffer_attribute, color_management_define!,
    color_management_definition, color_management_luminance_coefficients,
    color_management_primaries, color_management_tone_mapping_mode,
    color_management_transfer, color_sub, color_to_array, color_to_array!,
    ColorSpaceDefinition, convex_hull_contains_point, convex_hull_faces,
    convex_hull_from_object, convex_hull_intersect_ray, convex_hull_intersects_ray,
    convex_hull_vertices, ConvexHull, DEG2RAD, euler_equals, euler_from_array,
    euler_reorder, euler_to_array, from_half_float, FrustumArray,
    image_srgb_to_linear, layers_is_enabled, line3_apply_matrix4,
    line3_distance_sq_to_line3, line3_equals, line3_length_squared, Mat2,
    mat2_from_array, mat3_equals, mat3_extract_basis, mat3_from_array,
    mat3_get_column, mat3_multiply_scalar, mat3_rotate, mat3_rotation, mat3_scale,
    mat3_scaling, mat3_to_array, mat3_to_array!, mat3_transform_vec2,
    mat3_translate, mat3_translation, mat3_transpose_into_array!,
    mat4_determinant_affine, mat4_equals, mat4_from_array, mat4_from_mat3,
    mat4_look_at_rotation, mat4_make_perspective, mat4_multiply_scalar,
    mat4_to_array, mat4_to_array!, plane_distance_to_sphere, plane_equals,
    plane_from_json, plane_negate, plane_to_json, plane_translate, quat_equals,
    quat_from_array, quat_from_buffer_attribute, quat_length, quat_length_squared,
    quat_multiply_flat!, quat_slerp_flat!, quat_to_array, quat_to_array!, RAD2DEG,
    ray_equals, ray_intersect_triangle, ray_look_at, ray_recast, REVISION, sh3_add,
    sh3_add_scaled, sh3_at, sh3_basis_at, sh3_equals, sh3_from_array,
    sh3_irradiance_at, sh3_lerp, sh3_scale, sh3_to_array, sh3_to_array!,
    shape_utils_area, shape_utils_is_clockwise, shape_utils_triangulate_shape,
    sphere_equals, sphere_from_json, sphere_from_points, sphere_make_empty,
    sphere_to_json, sphere_translate, spherical_make_safe, SphericalHarmonics3,
    texture_byte_length, texture_contain!, texture_cover!, texture_fill!,
    to_half_float, triangle_equals, triangle_from_attribute_and_indices,
    triangle_from_points_and_indices, triangle_interpolated_attribute,
    vec2_add_scalar, vec2_angle, vec2_angle_to, vec2_ceil, vec2_clamp,
    vec2_clamp_length, vec2_clamp_scalar, vec2_distance_squared, vec2_divide,
    vec2_equals, vec2_floor, vec2_from_array, vec2_from_buffer_attribute,
    vec2_length_squared, vec2_manhattan_distance, vec2_manhattan_length, vec2_max,
    vec2_min, vec2_multiply, vec2_random, vec2_rotate_around, vec2_round,
    vec2_round_to_zero, vec2_set_length, vec2_sub_scalar, vec2_to_array,
    vec2_to_array!, vec3_add_scalar, vec3_apply_normal_matrix, vec3_ceil,
    vec3_clamp_scalar, vec3_divide, vec3_equals, vec3_floor, vec3_from_array,
    vec3_from_buffer_attribute, vec3_length_squared, vec3_manhattan_length,
    vec3_multiply, vec3_random, vec3_random_direction, vec3_round,
    vec3_round_to_zero, vec3_set_length, vec3_sub_scalar, vec3_to_array,
    vec3_to_array!, vec3_transform_direction, vec4_add_scalar,
    vec4_axis_angle_from_quaternion, vec4_axis_angle_from_rotation_matrix,
    vec4_ceil, vec4_clamp, vec4_clamp_length, vec4_clamp_scalar, vec4_divide,
    vec4_equals, vec4_floor, vec4_from_array, vec4_from_buffer_attribute,
    vec4_length_squared, vec4_manhattan_length, vec4_max, vec4_min, vec4_multiply,
    vec4_random, vec4_round, vec4_round_to_zero, vec4_set_length, vec4_sub_scalar,
    vec4_to_array, vec4_to_array!,

    # Modifiers, iso-surfaces, selection and inverse kinematics
    tessellate_geometry, edge_split_geometry, simplify_geometry, MarchingCubes,
    marching_cubes_add_ball!, marching_cubes_add_plane_x!,
    marching_cubes_add_plane_y!, marching_cubes_add_plane_z!,
    marching_cubes_set_cell!, marching_cubes_get_cell, marching_cubes_blur!,
    marching_cubes_reset!, marching_cubes_geometry, marching_cubes, LoftGeometry,
    SelectionBox, selection_box_select, CCDIKSolver, ccd_ik_update!, CCDIKHelper,

    # Utility addons
    Lut, lut_set_min!, lut_set_max!, lut_set_colormap!, lut_add_colormap!,
    lut_get_color, lut_image, SimplexNoise, simplex_noise, MeshSurfaceSampler,
    sampler_set_weight_attribute!, sampler_build!, sampler_sample, merge_attributes,
    interleave_attributes, deinterleave_attribute, deinterleave_geometry!,
    hilbert2d, hilbert3d, gosper, frame_corners!, traverse_generator,
    traverse_visible_generator, traverse_ancestors_generator,
    create_meshes_from_instanced_mesh, create_meshes_from_multi_material_mesh,
    create_multi_material_object, reduce_vertices, sort_instanced_mesh!, retarget!,
    retarget_clip, clone_skinned, GrannyKnot, HeartCurve, VivianiCurve, KnotCurve,
    HelixCurve, TrefoilKnot, TorusKnotCurve, CinquefoilKnot, TrefoilPolynomialKnot,
    FigureEightPolynomialKnot, DecoratedTorusKnot4a, DecoratedTorusKnot4b,
    DecoratedTorusKnot5a, DecoratedTorusKnot5c, PackedNormals, PackedPositions,
    PackedUvs, compress_normals, decode_normals, compress_positions,
    decode_positions, compress_uvs, decode_uvs, color_from_kelvin,

    # Events and updatable helpers
    EventDispatcher, add_event_listener!, remove_event_listener!,
    has_event_listener, dispatch_event!, AbstractControls, transform_pointer_down!,
    transform_pointer_up!, transform_reset!, helper_update!, helper_set_colors!,
    helper_set_direction!, helper_set_length!, helper_set_color!,

    # Core data
    attribute_count, attribute_get_component, attribute_set_component!,
    attribute_get_x, attribute_get_y, attribute_get_z, attribute_get_w,
    attribute_set_x!, attribute_set_y!, attribute_set_z!, attribute_set_w!,
    attribute_set_xy!, attribute_set_xyz!, attribute_set_xyzw!, attribute_copy_at!,
    attribute_copy_array!, attribute_apply_matrix3!, attribute_apply_matrix4!,
    attribute_apply_normal_matrix!, attribute_transform_direction!,
    Float32BufferAttribute, Float16BufferAttribute, Uint32BufferAttribute,
    Int32BufferAttribute, Uint16BufferAttribute, Int16BufferAttribute,
    Uint8BufferAttribute, Int8BufferAttribute, Uint8ClampedBufferAttribute,
    geometry_uuid, geometry_user_data, geometry_parameters, morph_target_dictionary,
    update_morph_targets!, normalize_skin_weights!, apply_bone_transform,
    skeleton_pose!, skinned_mesh_pose!, get_bone_by_name, lod_remove_level!,
    lod_current_level, shape_uuid, get_curve_lengths, curve_to_json,
    curve_from_json, texture_uuid, texture_user_data, track_value_size,
    track_to_json, track_from_json, clip_to_json, clip_from_json,

    # Animation binding
    NamedKeyframeTrack, MaterialSlot, clip_bind, AnimationObjectGroup,
    animation_group_add!, animation_group_remove!, animation_group_uncache!,
    animation_group_stats,

    # Shadow and distance materials
    ShadowMaterial, MeshDistanceMaterial,

    # LDraw and VRML loaders
    LDrawAsset, parse_ldraw, load_ldraw, LDrawLoader, VRMLAsset, parse_vrml,
    load_vrml, VRMLLoader

end # module Diff3D
