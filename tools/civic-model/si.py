import os
HERE = os.path.dirname(os.path.abspath(__file__))   # files live next to this script
import bpy, bmesh, mathutils, math
from mathutils import Vector
bpy.ops.wm.open_mainfile(filepath=os.path.join(HERE, "civic_import.blend"))
sc = bpy.context.scene

# --- drop the showroom (floor, walls) -----------------------------------
for o in list(bpy.data.objects):
    if o.type=='MESH' and any(s.material and s.material.name.startswith(("Scen","diban")) for s in o.material_slots):
        bpy.data.objects.remove(o)

def deselect():
    for o in sc.objects: o.select_set(False)

# --- rear badges: split Object_109 by region ------------------------------
o = bpy.data.objects["Object_109"]
bm = bmesh.new(); bm.from_mesh(o.data)
def region(v):
    p = o.matrix_world @ v.co
    if p.z < 0.9: return "turbo"
    if abs(p.y) < 0.2: return "h"
    return "chinese" if p.y < 0 else "civic"
civic_bm = bmesh.new(); civic_bm.from_mesh(o.data)
# keep only the H in Object_109; make a separate CIVIC object
bmesh.ops.delete(bm, geom=[v for v in bm.verts if region(v) != "h"], context='VERTS')
bm.to_mesh(o.data); bm.free(); o.name = "badge_rear_H"
civic_me = o.data.copy()
cb = bmesh.new(); cb.from_mesh(civic_bm and o.data.copy() or civic_me)
src = bmesh.new()
tmp = bpy.data.meshes.new("tmp")
civic_bm.to_mesh(tmp); civic_bm.free()
src.from_mesh(tmp)
bmesh.ops.delete(src, geom=[v for v in src.verts if not ((o.matrix_world @ v.co).z > 0.9 and (o.matrix_world @ v.co).y > 0.2)], context='VERTS')
# mirror CIVIC to the left side of the trunk (world y -> -y), fixing the winding
mw = o.matrix_world.copy()
for v in src.verts:
    w = mw @ v.co; w.y = -w.y; v.co = w
bmesh.ops.reverse_faces(src, faces=src.faces)
# that mirrored the letters too; flip them back within the badge, keeping it
# fitted to the trunk's slope on this side (x = a + k*y, fitted to the badge)
import numpy as np
yy = np.array([v.co.y for v in src.verts]); xx = np.array([v.co.x for v in src.verts])
k = float(np.polyfit(yy, xx, 1)[0]); c = float((yy.min() + yy.max()) / 2)
for v in src.verts:
    d = v.co.y - c
    v.co.y = c - d; v.co.x -= 2 * k * d
bmesh.ops.reverse_faces(src, faces=src.faces)
civic = bpy.data.objects.new("badge_rear_CIVIC", bpy.data.meshes.new("badge_rear_CIVIC"))
src.to_mesh(civic.data); src.free()
civic.matrix_world = mathutils.Matrix.Identity(4)
for m in o.data.materials: civic.data.materials.append(m)
sc.collection.objects.link(civic)
# the 240 TURBO backing plate
bpy.data.objects.remove(bpy.data.objects["Object_87"])

# --- materials -------------------------------------------------------------
def mat(name, color, metal, rough, coat=0.0):
    m = bpy.data.materials.new(name); m.use_nodes = True
    b = m.node_tree.nodes["Principled BSDF"]
    b.inputs["Base Color"].default_value = (*color, 1)
    b.inputs["Metallic"].default_value = metal
    b.inputs["Roughness"].default_value = rough
    if "Coat Weight" in b.inputs: b.inputs["Coat Weight"].default_value = coat
    return m
red = mat("si_badge_red", (0.55, 0.01, 0.015), 0.3, 0.25, 1.0)
chrome = bpy.data.materials["logo_metal"]
gloss_black = mat("si_spoiler_black", (0.012, 0.012, 0.013), 0.0, 0.18, 1.0)

# --- Si badge: italic red letters on a chrome outline ---------------------
def si_badge(name, width):
    def text(body, extrude, offset):
        cu = bpy.data.curves.new(name+"_t", 'FONT')
        cu.body = "Si"; cu.shear = 0.32; cu.extrude = extrude; cu.offset = offset
        cu.align_x = 'CENTER'; cu.align_y = 'CENTER'
        ob = bpy.data.objects.new(name+"_t", cu); sc.collection.objects.link(ob)
        deselect(); ob.select_set(True); bpy.context.view_layer.objects.active = ob
        bpy.ops.object.convert(target='MESH')
        return bpy.context.view_layer.objects.active
    outline = text("Si", 0.010, 0.035); outline.data.materials.append(chrome)
    face = text("Si", 0.018, 0.0); face.data.materials.append(red)
    face.location.z = 0.012
    deselect(); outline.select_set(True); face.select_set(True); bpy.context.view_layer.objects.active = face
    bpy.ops.object.join()
    b = bpy.context.view_layer.objects.active; b.name = name
    bpy.ops.object.transform_apply(location=True, rotation=True, scale=True)
    w = max(v.co.x for v in b.data.vertices) - min(v.co.x for v in b.data.vertices)
    s = width / w
    b.scale = (s, s, s); bpy.ops.object.transform_apply(scale=True)
    return b

def place(b, origin, direction, right):
    """Shoot a ray at the car and sit the badge flat on whatever it hits."""
    dg = bpy.context.evaluated_depsgraph_get()
    hit, loc, nrm, _, ob, _ = sc.ray_cast(dg, Vector(origin), Vector(direction).normalized())
    assert hit, origin
    n = nrm.normalized()
    if n.dot(Vector(direction)) > 0: n = -n
    x = (Vector(right) - n * Vector(right).dot(n)).normalized()
    y = n.cross(x)
    b.matrix_world = mathutils.Matrix((
        (x.x, y.x, n.x, 0), (x.y, y.y, n.y, 0), (x.z, y.z, n.z, 0), (0, 0, 0, 1))) 
    b.location = loc + n * 0.001
    print("PLACED", b.name, "on", ob.name, tuple(round(c, 3) for c in loc))

# --- licence plates: rear is its own mesh; front is part of the headlight mesh
bpy.data.objects.remove(bpy.data.objects["Object_91"])
hl = bpy.data.objects["Object_191"]
hb = bmesh.new(); hb.from_mesh(hl.data)
plate = [v for v in hb.verts if (lambda p: p.x < -2.3 and abs(p.y) < 0.28 and 0.42 < p.z < 0.62)(hl.matrix_world @ v.co)]
print("FRONT PLATE verts removed", len(plate))
bmesh.ops.delete(hb, geom=plate, context='VERTS'); hb.to_mesh(hl.data); hb.free()

def remove_parts(name, test):
    """Delete the loose parts of a mesh whose bounding box passes test(mn, mx)."""
    ob = bpy.data.objects[name]; b = bmesh.new(); b.from_mesh(ob.data); b.verts.ensure_lookup_table()
    seen = set(); doomed = []
    for v in b.verts:
        if v.index in seen: continue
        comp = []; stack = [v]; seen.add(v.index)
        while stack:
            x = stack.pop(); comp.append(x)
            for e in x.link_edges:
                w = e.other_vert(x)
                if w.index not in seen: seen.add(w.index); stack.append(w)
        pts = [ob.matrix_world @ c.co for c in comp]
        mn = [min(p[i] for p in pts) for i in range(3)]; mx = [max(p[i] for p in pts) for i in range(3)]
        if test(mn, mx): doomed += comp
    print("REMOVED", name, len(doomed), "verts")
    bmesh.ops.delete(b, geom=doomed, context='VERTS'); b.to_mesh(ob.data); b.free()

# front plate bracket: the frame in front of the lower grille
remove_parts("Object_125", lambda mn, mx: mn[1] > -0.3 and mx[1] < 0.3 and mn[2] > 0.40 and mx[2] < 0.64 and mx[0] < -2.45)
remove_parts("Object_155", lambda mn, mx: mn[1] > -0.26 and mx[1] < 0.26 and mn[2] > 0.40 and mx[2] < 0.60 and mn[0] < -2.445)

# --- spoiler: the model's own trunk lip (Object_99), in gloss black ----------
lip = bpy.data.objects["Object_99"]
lip.name = "spoiler"
lip.material_slots[0].link = 'OBJECT'      # own material; car_balck_plastic is shared
lip.material_slots[0].material = gloss_black

bpy.ops.wm.save_as_mainfile(filepath=os.path.join(HERE, "civic_si.blend"))
