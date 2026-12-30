import os
HERE = os.path.dirname(os.path.abspath(__file__))   # files live next to this script
import bpy, mathutils
bpy.ops.wm.open_mainfile(filepath=os.path.join(HERE, "civic_si.blend"))
sc = bpy.context.scene
names = {"Dummy001_7": "door_lf", "Dummy002_16": "door_lr", "Dummy003_24": "door_rf", "Dummy004_33": "door_rr", "Dummy005_41": "trunk"}
for old, new in names.items(): bpy.data.objects[old].name = new
# the moved CIVIC badge rides on the trunk lid
civ = bpy.data.objects["badge_rear_CIVIC"]; mw = civ.matrix_world.copy()
civ.parent = bpy.data.objects["trunk"]; civ.matrix_world = mw
# footwell light markers (the app puts its LED lights here)
for name, loc in {"footwell_lf": (-0.72, -0.42, 0.40), "footwell_rf": (-0.72, 0.42, 0.40),
                  "footwell_lr": (0.50, -0.42, 0.40), "footwell_rr": (0.50, 0.42, 0.40)}.items():
    e = bpy.data.objects.new(name, None); e.location = loc; sc.collection.objects.link(e)
# reduce polygons: collapse-decimate every sizeable mesh (shared meshes once,
# so instanced parts like the wheels stay instanced); small parts are left alone
import sys
RATIO = float(sys.argv[sys.argv.index("--ratio") + 1]) if "--ratio" in sys.argv else 0.3
done = {}
dg = bpy.context.evaluated_depsgraph_get()
for o in list(bpy.data.objects):
    if o.type != 'MESH' or o.data.name in done: continue
    me = o.data
    tri = sum(len(p.vertices) - 2 for p in me.polygons)
    if tri < (300 if '--reflection' in sys.argv else 1500): done[me.name] = me; continue
    mod = o.modifiers.new("dec", 'DECIMATE'); mod.decimate_type = 'COLLAPSE'; mod.ratio = RATIO
    mod.use_collapse_triangulate = False
    dg = bpy.context.evaluated_depsgraph_get()
    new = bpy.data.meshes.new_from_object(o.evaluated_get(dg), preserve_all_data_layers=True, depsgraph=dg)
    o.modifiers.remove(mod)
    for u in bpy.data.objects:
        if u.type == 'MESH' and u.data == me: u.data = new
    done[me.name] = new; done[new.name] = new
# ---- remove what the app's camera can never see -------------------------
# Rays from every face to the app camera (a few nearby positions, for margin),
# to its mirror image under the floor (that's what the reflection shows), with
# the driver-side doors shut and open. Glass doesn't block. Faces no ray
# reaches, plus a one-face margin, are deleted.
import bmesh, math
from mathutils import Vector, Matrix
from mathutils.bvhtree import BVHTree
CULL = "--no-cull" not in sys.argv
# "--reflection": the light model for the floor reflection (see CarView)
REFL = "--reflection" in sys.argv
meshes = [o for o in bpy.data.objects if o.type == 'MESH']
lo = Vector((min((o.matrix_world @ Vector(c)).x for o in meshes for c in o.bound_box),
             min((o.matrix_world @ Vector(c)).y for o in meshes for c in o.bound_box),
             min((o.matrix_world @ Vector(c)).z for o in meshes for c in o.bound_box)))
hi = Vector((max((o.matrix_world @ Vector(c)).x for o in meshes for c in o.bound_box),
             max((o.matrix_world @ Vector(c)).y for o in meshes for c in o.bound_box),
             max((o.matrix_world @ Vector(c)).z for o in meshes for c in o.bound_box)))
center = (lo + hi) / 2
front, left, up = Vector((-1, 0, 0)), Vector((0, -1, 0)), Vector((0, 0, 1))
offset = left * 6.6 + front * 5.6 + up * 4.4          # CarView's camera
cams = []
for az in (-14, 0, 14):
    for el in (-6, 0, 6):
        d = Matrix.Rotation(math.radians(az), 3, 'Z') @ offset
        horiz = Vector((d.x, d.y, 0)).normalized()
        d = Matrix.Rotation(math.radians(el), 3, horiz.cross(up)) @ d
        e = center + d
        mirrored = Vector((e.x, e.y, 2 * lo.z - e.z))
        cams += [e, mirrored]   # same for the reflection: mirror-only culling cut visible parts
GLASS = {m.name for m in bpy.data.materials if getattr(m, 'blend_method', '') == 'BLEND'}

def is_glass(o, poly):
    if not o.material_slots: return False
    m = o.material_slots[min(poly.material_index, len(o.material_slots) - 1)].material
    return m is not None and m.name in GLASS

visible = {}   # mesh name -> set of face indices
def pass_once():
    bpy.context.view_layer.update()
    verts, polys, owner = [], [], []
    for o in meshes:
        mw = o.matrix_world; base = len(verts)
        verts += [mw @ v.co for v in o.data.vertices]
        for p in o.data.polygons:
            if not is_glass(o, p):
                polys.append([base + i for i in p.vertices])
    tree = BVHTree.FromPolygons(verts, polys, epsilon=0.0)
    for o in meshes:
        mw = o.matrix_world; seen = visible.setdefault(o.data.name, set())
        for p in o.data.polygons:
            if p.index in seen: continue
            pts = [mw @ o.data.vertices[i].co for i in p.vertices]
            c = sum(pts, Vector()) / len(pts)
            samples = [c] + [v.lerp(c, 0.15) for v in pts]
            hit = False
            for cam in cams:
                for q in samples:
                    d = cam - q; dist = d.length; d /= dist
                    if tree.ray_cast(q + d * 0.003, d, dist)[0] is None:
                        hit = True; break
                if hit: break
            if hit: seen.add(p.index)

if CULL:
    pass_once()
    # driver side open: swing each door 58 degrees outwards about its hinge (origin)
    saved = {}
    for name in ("door_lf", "door_lr"):
        dr = bpy.data.objects[name]
        saved[name] = dr.matrix_world.copy()
        pts = [ch.matrix_world @ Vector(c) for ch in [dr] + list(dr.children_recursive) if ch.type == 'MESH' for c in ch.bound_box]
        arm = sum(pts, Vector()) / len(pts) - dr.matrix_world.translation
        a = math.radians(58)
        sign = 1 if (Matrix.Rotation(a, 3, 'Z') @ arm).y < (Matrix.Rotation(-a, 3, 'Z') @ arm).y else -1   # outwards = -Y
        t = dr.matrix_world.translation.copy()
        dr.matrix_world = Matrix.Translation(t) @ Matrix.Rotation(sign * a, 4, 'Z') @ Matrix.Translation(-t) @ dr.matrix_world
    pass_once()
    for name, m in saved.items(): bpy.data.objects[name].matrix_world = m
    bpy.context.view_layer.update()
    before = sum(len(m.polygons) for m in {o.data for o in meshes})
    # the passenger-side doors are never culled: they're seen through the
    # cabin at angles the rays above don't sample well
    def in_group(ob, names):
        a = ob
        while a is not None:
            if a.name in names: return True
            a = a.parent
        return False
    whole = {o.data.name for o in meshes if in_group(o, ("door_rf", "door_rr"))}
    for me in {o.data for o in meshes}:
        if me.name in whole: continue
        keep = visible.get(me.name, set())
        bm = bmesh.new(); bm.from_mesh(me); bm.faces.ensure_lookup_table()
        keep_f = {bm.faces[i] for i in keep}
        for f in list(keep_f):                       # one-face margin
            for v in f.verts: keep_f.update(v.link_faces)
        bmesh.ops.delete(bm, geom=[f for f in bm.faces if f not in keep_f], context='FACES')
        bmesh.ops.delete(bm, geom=[v for v in bm.verts if not v.link_faces], context='VERTS')   # no loose vertices
        bm.to_mesh(me); bm.free()
    after = sum(len(m.polygons) for m in {o.data for o in meshes})
    print("CULL faces", before, "->", after)

# ---- fewer draw calls: one mesh for the body, one per door, one for the trunk
GROUPS = ("door_lf", "door_lr", "door_rf", "door_rr", "trunk")
def group_of(ob):
    a = ob
    while a is not None:
        if a.name in GROUPS: return a.name
        a = a.parent
    return "body"
by_group = {}
for ob in [o for o in bpy.data.objects if o.type == 'MESH']:
    # anything see-through stays exactly as it came: RealityKit draws it wrong
    # once it's merged or its attributes are touched
    if any(sl.material and sl.material.name in GLASS for sl in ob.material_slots): continue
    by_group.setdefault(group_of(ob), []).append(ob)
for g, obs in by_group.items():
    # put object-linked materials (the black spoiler) on the mesh before joining
    for ob in obs:
        if ob.data.users > 1: ob.data = ob.data.copy()
        # one UV set, same name everywhere, so joining doesn't spread UVs over several sets
        uvs = ob.data.uv_layers
        if len(uvs):
            keep = uvs.active_render if uvs.active_render else uvs[0]
            for u in [u for u in uvs if u.name != keep.name]: uvs.remove(u)
            uvs[0].name = "UVMap"
        for a in [a for a in ob.data.color_attributes]: ob.data.color_attributes.remove(a)
        for slot in ob.material_slots:
            if slot.link == 'OBJECT':
                m = slot.material; slot.link = 'DATA'; slot.material = m
    if len(obs) < 2: continue
    active = obs[0]
    with bpy.context.temp_override(active_object=active, object=active,
                                   selected_objects=obs, selected_editable_objects=obs):
        bpy.ops.object.join()
    active.name = g + "_mesh"
    print("JOINED", g, len(obs))

# ---- textures: 512 px is plenty at phone size
for img in bpy.data.images:
    size = 128 if "--reflection" in sys.argv else 512   # the reflection is faint
    if img.size[0] > size:
        img.scale(size, size); img.pack()

# drop anything not used any more (showroom textures etc.)
bpy.ops.outliner.orphans_purge(do_local_ids=True, do_linked_ids=True, do_recursive=True)
tris = sum(len(p.vertices) - 2 for o in bpy.data.objects if o.type == 'MESH' for p in o.data.polygons)
print("TRIS", tris, "IMAGES", len(bpy.data.images), sum(i.size[0]*i.size[1] for i in bpy.data.images))
if REFL and "--bands" in sys.argv:
    # Horizontal bands, so the app can fade the reflection with distance from
    # the floor (band0 touches the floor, the last band holds the roof).
    BANDS = 5
    zmax = hi.z
    for ob in [o for o in bpy.data.objects if o.type == 'MESH']:
        mw = ob.matrix_world
        bm0 = bmesh.new(); bm0.from_mesh(ob.data); bm0.faces.ensure_lookup_table()
        band_of = [min(BANDS - 1, int(max(0.0, (mw @ f.calc_center_median()).z - lo.z) / (zmax - lo.z) * BANDS))
                   for f in bm0.faces]
        bm0.free()
        used = sorted(set(band_of))
        for k in used:
            part = ob.copy(); part.data = ob.data.copy(); part.name = f"{ob.name}_band{k}"; part.data.name = part.name   # the USD prim RealityKit names the entity after
            for c in ob.users_collection: c.objects.link(part)
            bm = bmesh.new(); bm.from_mesh(part.data); bm.faces.ensure_lookup_table()
            bmesh.ops.delete(bm, geom=[f for i, f in enumerate(bm.faces) if band_of[i] != k], context='FACES')
            bmesh.ops.delete(bm, geom=[v for v in bm.verts if not v.link_faces], context='VERTS')   # no loose vertices
            bm.to_mesh(part.data); bm.free()
        for ch in list(ob.children):          # keep children attached to the parent
            mwc = ch.matrix_world.copy(); ch.parent = ob.parent; ch.matrix_world = mwc
        bpy.data.objects.remove(ob)
    tris = sum(len(p.vertices) - 2 for o in bpy.data.objects if o.type == 'MESH' for p in o.data.polygons)
    print("REFLECTION TRIS", tris, "MESHES", sum(1 for o in bpy.data.objects if o.type == 'MESH'))
elif not REFL:
    bpy.ops.wm.save_as_mainfile(filepath=os.path.join(HERE, "civic_app.blend"))
OUT = "CivicReflection.usdz" if REFL else "Civic.usdz"
bpy.ops.wm.usd_export(filepath=os.path.join(HERE, OUT), export_materials=True,
                      export_textures_mode='NEW', convert_orientation=True,
                      export_global_forward_selection='NEGATIVE_Z', export_global_up_selection='Y')
